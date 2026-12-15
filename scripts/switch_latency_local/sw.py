#!/usr/bin/env python3
"""Local switch-latency harness: flarei + master A + slave B (RocksDB, on disk).

Closed loop of reads+writes, one NEW connection per request to a random node
(the LB stand-in), per-request latency to CSV, across a master switch and N
seconds after it.

  sw.py run --name NAME --work DIR --keys N --vbytes V --block-mb M \
        --snap-kbps K --read-slave-weight W --pre S --post S [--threads T]
"""
import argparse, os, random, shutil, signal, socket, subprocess, sys, threading, time, json

BIN = "/nix/store/5j7hx02lfqqrp9h02ql82anhxrarq68s-flare-rocksdb/bin"


def rpc(port, cmd, until=("END\r\n", "OK\r\n", "ERROR", "STORED\r\n"), timeout=5.0):
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    s.sendall((cmd + "\r\n").encode())
    buf = b""
    dl = time.time() + timeout
    while time.time() < dl:
        try:
            d = s.recv(65536)
        except socket.timeout:
            break
        if not d:
            break
        buf += d
        t = buf.decode(errors="replace")
        if any(t.endswith(u) or (u == "ERROR" and u in t) for u in until):
            break
    s.close()
    return buf.decode(errors="replace")


def stats(port):
    out = rpc(port, "stats", until=("END\r\n",))
    d = {}
    for line in out.splitlines():
        p = line.split()
        if len(p) >= 3 and p[0] == "STAT":
            d[p[1]] = p[2]
    return d


def wait_for(fn, what, timeout=600, step=0.5):
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            v = fn()
            if v:
                return v
        except Exception:
            pass
        time.sleep(step)
    raise SystemExit("timeout waiting for " + what)


def evict(path):
    """drop the page cache of every file below path (posix_fadvise DONTNEED)"""
    n = 0
    for root, _, files in os.walk(path):
        for f in files:
            try:
                fd = os.open(os.path.join(root, f), os.O_RDONLY)
                try:
                    os.fsync(fd) if False else None
                    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
                    n += 1
                finally:
                    os.close(fd)
            except OSError:
                pass
    return n


def cached_bytes(path):
    """resident page-cache bytes of the files below path (mincore via fincore)"""
    try:
        out = subprocess.run(["fincore", "-b", "-n", "-r", path], capture_output=True, text=True).stdout
        return out
    except Exception:
        return ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--keys", type=int, default=2000000)
    ap.add_argument("--vbytes", type=int, default=1000)
    ap.add_argument("--block-mb", type=int, default=64)
    ap.add_argument("--snap-kbps", type=int, default=32768)
    ap.add_argument("--read-slave-weight", type=int, default=0)  # balance of the slave while it is the slave
    ap.add_argument("--pre", type=int, default=60)
    ap.add_argument("--post", type=int, default=300)
    ap.add_argument("--threads", type=int, default=16)
    ap.add_argument("--read-pct", type=int, default=90)
    ap.add_argument("--hot-pct", type=float, default=5.0)   # share of keys that is hot
    ap.add_argument("--hot-read", type=float, default=0.9)  # share of reads on the hot keys
    ap.add_argument("--base-port", type=int, default=23100)
    ap.add_argument("--golden", default="")  # directory of a loaded pair to copy (skip the load)
    ap.add_argument("--prep", type=int, default=0)  # load, stop, leave the work dir as a golden copy
    ap.add_argument("--out", required=True)
    ap.add_argument("--evict-successor", type=int, default=1)
    ap.add_argument("--warm", type=int, default=60)
    ap.add_argument("--flared", default="")  # flared binary (default: BIN/flared)
    ap.add_argument("--prewarm", type=int, default=0)  # 1: `prewarm start` on the successor before the switch, waited for
    ap.add_argument("--prewarm-mb", type=int, default=0)  # budget (0 = flared's default: the block cache size)
    ap.add_argument("--prewarm-kbps", type=int, default=0)  # rate (0 = flared's default 51200)
    ap.add_argument("--prewarm-bound", type=int, default=60)  # the operator's bound on the wait, s
    ap.add_argument("--no-restart", type=int, default=0)  # leave the old master down: the new master's own reads only (no rebuild)
    ap.add_argument("--evict-all", type=int, default=0)  # keep the page cache of both data dirs empty (cache << data)
    a = ap.parse_args()

    work = os.path.abspath(a.work)
    shutil.rmtree(work, ignore_errors=True)
    if a.golden:
        subprocess.check_call(["cp", "-a", "--reflink=always", os.path.abspath(a.golden), work])
        shutil.rmtree(os.path.join(work, "flarei"), ignore_errors=True)
        for n in ("A", "B"):
            try:
                os.remove(os.path.join(work, n, "stderr.log"))
            except OSError:
                pass
    else:
        os.makedirs(work)
    ip, ap_, bp = a.base_port, a.base_port + 1, a.base_port + 2
    procs = {}
    meta = {"args": vars(a)}

    def start(name, binary, conf):
        d = os.path.join(work, name)
        os.makedirs(d, exist_ok=True)
        cf = os.path.join(d, name + ".conf")
        open(cf, "w").write(conf.replace("@DIR@", d))
        log = open(os.path.join(d, "stderr.log"), "a")
        p = subprocess.Popen([binary, "-f", cf, "-s"], stdout=log, stderr=log)
        procs[name] = p
        return p

    def cleanup():
        for p in procs.values():
            try:
                p.send_signal(signal.SIGTERM)
            except Exception:
                pass
        for p in procs.values():
            try:
                p.wait(timeout=30)
            except Exception:
                p.kill()

    def nodeconf(port):
        return f"""data-dir = @DIR@
index-servers = 127.0.0.1:{ip}
log-facility = local1
max-connection = 1024
mutex-slot = 32
proxy-concurrency = 8
server-name = 127.0.0.1
server-port = {port}
storage-type = rocksdb
thread-pool-size = 32
rocksdb-block-cache-size-mb = {a.block_mb}
rocksdb-wal-ttl-seconds = 600
rocksdb-wal-size-limit-mb = 4096
rocksdb-snapshot-bwlimit = {a.snap_kbps}
repl-identity-forward = true
rocksdb-rebuild-reserve-bytes = 268435456
repl-follow-enabled = true
cluster-replication = false
"""

    t_origin = [None]
    try:
        start("flarei", os.path.join(BIN, "flarei"), f"""data-dir = @DIR@
log-facility = local0
max-connection = 1024
monitor-threshold = 3
monitor-interval = 1
server-name = 127.0.0.1
server-port = {ip}
thread-pool-size = 8
""")
        wait_for(lambda: rpc(ip, "stats", until=("END\r\n",)), "flarei")
        flared_bin = a.flared or os.path.join(BIN, "flared")
        start("A", flared_bin, nodeconf(ap_))
        wait_for(lambda: stats(ap_), "A")
        if True:
            rpc(ip, f"node role 127.0.0.1 {ap_} master 1 0", until=("OK\r\n", "ERROR"))
        time.sleep(2)
        start("B", flared_bin, nodeconf(bp))
        wait_for(lambda: stats(bp), "B")
        if True:
            rpc(ip, f"node role 127.0.0.1 {bp} slave 1 0", until=("OK\r\n", "ERROR"))

        def nodes_out():
            return rpc(ip, "stats nodes", until=("END\r\n",))

        def b_active():
            o = nodes_out()
            return (f"STAT 127.0.0.1:{bp}:state active" in o) and (f"STAT 127.0.0.1:{bp}:role slave" in o)

        wait_for(b_active, "B active", timeout=900)
        print("# pair up", flush=True)
        if a.golden:
            nkeys0 = a.keys

        # ---- load ----
        pool = os.urandom(1 << 20)
        def mkval(k):
            o = (k * 7919) % ((1 << 20) - a.vbytes)
            return pool[o:o + a.vbytes]
        per = a.keys // 16
        done = [0]
        lk = threading.Lock()

        def loader(w):
            s = socket.create_connection(("127.0.0.1", ap_))
            s.settimeout(120)
            i = 0
            while i < per:
                n = min(200, per - i)
                buf = b"".join(b"set k%d 0 0 %d\r\n%s\r\n" % (w * per + i + j, a.vbytes, mkval(w * per + i + j)) for j in range(n))
                s.sendall(buf)
                got = 0
                r = b""
                while got < n:
                    r += s.recv(65536)
                    got = r.count(b"STORED\r\n")
                i += n
                with lk:
                    done[0] += n
            s.close()

        t0 = time.time()
        nkeys = per * 16
        if not a.golden:
            ths = [threading.Thread(target=loader, args=(w,)) for w in range(16)]
            [t.start() for t in ths]
            while any(t.is_alive() for t in ths):
                time.sleep(10)
                print(f"# load {done[0]}/{per*16} ({time.time()-t0:.0f}s)", flush=True)
            [t.join() for t in ths]
        meta["keys"] = nkeys
        meta["load_s"] = time.time() - t0

        def lag():
            m, s = stats(ap_), stats(bp)
            return int(m["rocksdb_latest_sequence_number"]) - int(s["rocksdb_repl_last_lsn"])

        wait_for(lambda: lag() <= 0, "B caught up", timeout=1800, step=2)
        if a.prep:
            time.sleep(5)
            print("# prep done", flush=True)
            return
        # flush so the data is in SSTs on both
        time.sleep(5)
        meta["du_A_GB"] = int(subprocess.run(["du", "-sb", os.path.join(work, "A")], capture_output=True, text=True).stdout.split()[0]) / 1e9
        print("# loaded", nkeys, "keys; A dir GB", meta["du_A_GB"], flush=True)

        # slave read weight
        if a.read_slave_weight > 0:
            r = rpc(ip, f"node role 127.0.0.1 {bp} slave {a.read_slave_weight} 0", until=("OK\r\n", "ERROR"))
            print("# slave weight:", r.strip(), flush=True)
            time.sleep(2)

        # ---- load generator ----
        recs = []            # (t_rel_start, latency_ms, kind, node, ok)
        reclock = threading.Lock()
        stop = threading.Event()
        hot_n = max(1, int(nkeys * a.hot_pct / 100.0))
        # hot keys: spread over the keyspace (stride) so they are not one contiguous block
        stride = max(1, nkeys // hot_n)

        def pick_key(rng):
            if rng.random() < a.hot_read:
                return (rng.randrange(hot_n) * stride) % nkeys
            return rng.randrange(nkeys)

        ports = [ap_, bp]
        origin = [None]

        def worker(wid):
            rng = random.Random(1234 + wid)
            local = []
            while not stop.is_set():
                port = rng.choice(ports)
                k = pick_key(rng)
                isread = rng.randrange(100) < a.read_pct
                ts = time.time()
                ok = 1
                try:
                    s = socket.create_connection(("127.0.0.1", port), timeout=5)
                    s.settimeout(30)
                    if isread:
                        s.sendall(b"get k%d\r\n" % k)
                        buf = b""
                        while not buf.endswith(b"END\r\n"):
                            d = s.recv(65536)
                            if not d:
                                ok = 0
                                break
                            buf += d
                    else:
                        s.sendall(b"set k%d 0 0 %d\r\n%s\r\n" % (k, a.vbytes, mkval(k)))
                        buf = b""
                        while not buf.endswith(b"\r\n"):
                            d = s.recv(64)
                            if not d:
                                ok = 0
                                break
                            buf += d
                        if buf != b"STORED\r\n":
                            ok = 0
                    s.close()
                except Exception:
                    ok = 0
                te = time.time()
                local.append((ts, (te - ts) * 1000.0, 0 if isread else 1, port, ok))
                if len(local) >= 2000:
                    with reclock:
                        recs.extend(local)
                    local = []
            with reclock:
                recs.extend(local)

        origin[0] = time.time()
        iolog = []
        def iosampler():
            while not stop.is_set():
                row = [time.time() - origin[0]]
                for n in ("A", "B"):
                    try:
                        d = {}
                        for l in open("/proc/%d/io" % procs[n].pid):
                            k, v = l.split(":")
                            d[k] = int(v)
                        row += [d["read_bytes"], d["write_bytes"], d["rchar"]]
                    except Exception:
                        row += [-1, -1, -1]
                iolog.append(row)
                time.sleep(1)
        threading.Thread(target=iosampler, daemon=True).start()
        def evictor():
            while not stop.is_set():
                evict(os.path.join(work, "A")); evict(os.path.join(work, "B"))
                time.sleep(0.5)
        if a.evict_all:
            threading.Thread(target=evictor, daemon=True).start()
        # evict B (successor) caches; A stays as is, then warm A with the workload
        ths = [threading.Thread(target=worker, args=(w,)) for w in range(a.threads)]
        [t.start() for t in ths]
        print(f"# warm {a.warm}s", flush=True)
        time.sleep(a.warm)
        if a.evict_successor and a.read_slave_weight == 0:
            n = evict(os.path.join(work, "B"))
            print("# evicted page cache of B files:", n, flush=True)
        t_pre_end = time.time() + a.pre
        print(f"# pre {a.pre}s", flush=True)
        time.sleep(a.pre)

        def finish():
            with open(a.out + ".io.csv", "w") as f:
                f.write("t,A_read_bytes,A_write_bytes,A_rchar,B_read_bytes,B_write_bytes,B_rchar\n")
                for r in iolog:
                    f.write(",".join(str(x) if not isinstance(x, float) else "%.1f" % x for x in r) + "\n")
            try:
                meta["statsA"] = stats(ap_)
            except Exception:
                meta["statsA"] = {}
            meta["statsB"] = stats(bp)
            # log lines of interest
            for n in ("A", "B"):
                try:
                    txt = open(os.path.join(work, n, "stderr.log"), errors="replace").read()
                except Exception:
                    txt = ""
                meta["log_" + n] = [l for l in txt.splitlines() if any(k in l for k in (
                    "snapshot", "staged", "reconstruction", "bwlimit", "switch")) ][-40:]
            with open(a.out + ".csv", "w") as f:
                f.write("t,lat_ms,write,port,ok\n")
                for (ts, lat, w, port, ok) in sorted(recs):
                    f.write("%.4f,%.3f,%d,%d,%d\n" % (ts - origin[0], lat, w, port, ok))
            json.dump(meta, open(a.out + ".json", "w"), indent=1, default=str)
            print("# done; records", len(recs), flush=True)

        # ---- successor prewarm (what the operator does before V1 of a planned handover) ----
        if a.prewarm:
            def pw_stats():
                o = rpc(bp, "prewarm status", until=("END\r\n", "ERROR"))
                return {l.split()[1]: l.split()[2] for l in o.splitlines() if l.startswith("STAT prewarm_")}
            tp = time.time()
            o = rpc(bp, "prewarm start %d %d %d" % (a.prewarm_mb, a.prewarm_bound * 1000, a.prewarm_kbps), until=("END\r\n", "ERROR"))
            print("# prewarm start:", o.replace("\r\n", " | "), flush=True)
            st = {}
            while time.time() - tp < a.prewarm_bound:
                st = pw_stats()
                if st.get("prewarm_state") in ("done", "aborted"):
                    break
                time.sleep(0.5)
            if st.get("prewarm_state") not in ("done", "aborted"):
                rpc(bp, "prewarm cancel", until=("END\r\n", "ERROR"))
                st = pw_stats()
                st["timed_out"] = "1"
            meta["prewarm"] = st
            meta["prewarm_wait_s"] = time.time() - tp
            print("# prewarm took %.1f s: %s" % (meta["prewarm_wait_s"], st), flush=True)

        # ---- switch: A down -> B master; then A comes back as slave (rebuild from B) ----
        sw0 = time.time()
        # planned switch: SIGTERM the master (flared tells flarei: node shutdown -> B promoted),
        # restart it, register it as slave: it rebuilds from the new master
        procs["A"].send_signal(signal.SIGTERM)
        procs["A"].wait(timeout=120)
        meta["a_stop_s"] = time.time() - sw0
        def b_master():
            o = nodes_out()
            return f"STAT 127.0.0.1:{bp}:role master" in o and f"STAT 127.0.0.1:{bp}:state active" in o
        wait_for(b_master, "B master", timeout=120, step=0.1)
        meta["b_master_s"] = time.time() - sw0
        print("# B master after %.2f s (A stopped after %.2f s)" % (meta["b_master_s"], meta["a_stop_s"]), flush=True)
        if a.no_restart:
            ports[:] = [bp]		# the load goes to the new master only; A stays down (no rebuild reads on B)
            meta["a_up_s"] = None
            meta["switch_t"] = sw0 - origin[0]
            tend = time.time() + a.post
            while time.time() < tend:
                time.sleep(1)
            stop.set()
            [t.join() for t in ths]
            finish()
            return
        start("A", flared_bin, nodeconf(ap_))
        wait_for(lambda: stats(ap_), "A restarted", timeout=300, step=0.5)
        meta["a_up_s"] = time.time() - sw0
        wait_for(lambda: f"STAT 127.0.0.1:{ap_}:state active" in nodes_out(), "A proxy active", timeout=120, step=0.2)
        r1 = rpc(ip, f"node role 127.0.0.1 {ap_} slave 1 0", until=("OK\r\n", "ERROR"))
        print("# A re-registered as slave:", r1.strip(), "t=%.1f" % (time.time() - sw0), flush=True)
        meta["switch_t"] = sw0 - origin[0]
        # follow the state
        events = []
        last = None
        tend = time.time() + a.post
        rebuild_done = None
        while time.time() < tend:
            o = nodes_out()
            sa = [l.split(" ", 2)[2] for l in o.splitlines() if l.startswith(f"STAT 127.0.0.1:{ap_}:") and (":role" in l or ":state" in l)]
            sb = [l.split(" ", 2)[2] for l in o.splitlines() if l.startswith(f"STAT 127.0.0.1:{bp}:") and (":role" in l or ":state" in l)]
            cur = (tuple(sa), tuple(sb))
            if cur != last:
                events.append((time.time() - origin[0], cur))
                print("# t=%.1f A=%s B=%s" % (time.time() - origin[0], sa, sb), flush=True)
                last = cur
            time.sleep(1)
        stop.set()
        [t.join() for t in ths]
        meta["events"] = events
        finish()
    finally:
        cleanup()


if __name__ == "__main__":
    main()
