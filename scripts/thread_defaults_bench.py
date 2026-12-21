#!/usr/bin/env python3
"""Local measurement of flared's thread-pool-size / proxy-concurrency / mutex-slot.

One flarei + one master + two slaves (RocksDB, a few hundred MB), a paced
(open loop: latency is taken from the scheduled send time) set/get mix of 1:3
with a share of 6 KB values, spread over the three nodes like a load balancer
would.  For one configuration it prints one JSON line: client p50/p99/max of
sets and gets, the master's proxy_write_* counters (in flight, held, dropped),
the replicas' lag in sequence numbers, and the CPU time and peak RSS of the
three flared processes.

  thread_defaults_bench.py --bin DIR --work DIR --rate 900 --secs 60 \
      --tps 5 --pconc 2 --mslot 64 [--reqs-per-conn 0] [--golden DIR]
"""
import argparse, asyncio, json, multiprocessing, os, random, shutil, signal, socket, subprocess, sys, time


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


def proc_cpu_rss(pid):
    """(cpu seconds, rss kB, hwm kB)"""
    with open(f"/proc/{pid}/stat") as f:
        p = f.read().rsplit(")", 1)[1].split()
    tick = os.sysconf("SC_CLK_TCK")
    cpu = (int(p[11]) + int(p[12])) / tick
    rss = hwm = 0
    with open(f"/proc/{pid}/status") as f:
        for l in f:
            if l.startswith("VmRSS:"):
                rss = int(l.split()[1])
            elif l.startswith("VmHWM:"):
                hwm = int(l.split()[1])
    return cpu, rss, hwm


POOL = os.urandom(1 << 20)


def value(k, big):
    n = 6144 if big else 1024
    o = (k * 7919) % ((1 << 20) - n)
    return POOL[o:o + n]


async def worker(ports, nkeys, rate, secs, conns, rpc_per_conn, seed, out):
    rnd = random.Random(seed)
    sem_total = int(rate * secs)
    t0 = time.monotonic() + 0.5
    # pre-draw a Poisson arrival schedule
    t = 0.0
    sched = []
    while len(sched) < sem_total:
        t += rnd.expovariate(rate)
        sched.append(t)
    q = asyncio.Queue()
    for i, st in enumerate(sched):
        q.put_nowait((t0 + st, i))
    res = []  # (kind, latency_ms, ok)

    async def conn_loop(ci):
        port = ports[ci % len(ports)]
        r = w = None
        used = 0
        while True:
            try:
                when, i = q.get_nowait()
            except asyncio.QueueEmpty:
                break
            now = time.monotonic()
            if when > now:
                await asyncio.sleep(when - now)
            k = rnd.randrange(nkeys)
            is_set = rnd.random() < 0.25
            big = rnd.random() < 0.10
            try:
                if r is None:
                    r, w = await asyncio.open_connection("127.0.0.1", port)
                    used = 0
                if is_set:
                    v = value(k, big)
                    w.write(b"set k%d 0 0 %d\r\n%s\r\n" % (k, len(v), v))
                    await w.drain()
                    line = await asyncio.wait_for(r.readline(), 30)
                    ok = line == b"STORED\r\n"
                else:
                    w.write(b"get k%d\r\n" % k)
                    await w.drain()
                    ok = True
                    while True:
                        line = await asyncio.wait_for(r.readline(), 30)
                        if line.startswith(b"VALUE"):
                            n = int(line.split()[3])
                            await asyncio.wait_for(r.readexactly(n + 2), 30)
                        elif line == b"END\r\n":
                            break
                        else:
                            ok = False
                            break
                lat = (time.monotonic() - when) * 1000
                res.append(("set" if is_set else "get", lat, ok))
            except Exception:
                res.append(("set" if is_set else "get", (time.monotonic() - when) * 1000, False))
                try:
                    w.close()
                except Exception:
                    pass
                r = w = None
                continue
            used += 1
            if rpc_per_conn and used >= rpc_per_conn:
                w.close()
                r = w = None
        if w is not None:
            w.close()

    await asyncio.gather(*[conn_loop(c) for c in range(conns)])
    out.put(res)


def worker_main(*a):
    asyncio.run(worker(*a))


def pct(v, p):
    if not v:
        return None
    v = sorted(v)
    return round(v[min(len(v) - 1, int(len(v) * p))], 2)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--golden", default="")
    ap.add_argument("--keys", type=int, default=250000)
    ap.add_argument("--rate", type=int, default=900)       # total commands/s over the 3 nodes
    ap.add_argument("--secs", type=int, default=60)
    ap.add_argument("--conns", type=int, default=96)       # client connections in all
    ap.add_argument("--procs", type=int, default=3)
    ap.add_argument("--reqs-per-conn", type=int, default=0)  # 0: persistent; N: reconnect after N requests
    ap.add_argument("--tps", type=int, default=5)
    ap.add_argument("--pconc", type=int, default=2)
    ap.add_argument("--mslot", type=int, default=64)
    ap.add_argument("--base-port", type=int, default=24100)
    ap.add_argument("--name", default="run")
    ap.add_argument("--prep", type=int, default=0)         # load, stop, leave work as the golden copy
    ap.add_argument("--reload-tps", type=int, default=0)   # SIGHUP the nodes halfway with this thread-pool-size
    a = ap.parse_args()

    work = os.path.abspath(a.work)
    shutil.rmtree(work, ignore_errors=True)
    if a.golden:
        subprocess.check_call(["cp", "-a", "--reflink=auto", os.path.abspath(a.golden), work])
        shutil.rmtree(os.path.join(work, "flarei"), ignore_errors=True)
    else:
        os.makedirs(work)
    ip, mp, s1, s2 = a.base_port, a.base_port + 1, a.base_port + 2, a.base_port + 3
    procs = {}

    def start(name, binary, conf):
        d = os.path.join(work, name)
        os.makedirs(d, exist_ok=True)
        cf = os.path.join(d, name + ".conf")
        open(cf, "w").write(conf.replace("@DIR@", d))
        log = open(os.path.join(d, "stderr.log"), "a")
        procs[name] = subprocess.Popen([binary, "-f", cf, "-s"], stdout=log, stderr=log)
        return cf

    def cleanup():
        for p in procs.values():
            try:
                p.send_signal(signal.SIGTERM)
            except Exception:
                pass
        for p in procs.values():
            try:
                p.wait(timeout=60)
            except Exception:
                p.kill()

    def nodeconf(port):
        return f"""data-dir = @DIR@
index-servers = 127.0.0.1:{ip}
log-facility = local1
max-connection = 1024
mutex-slot = {a.mslot}
proxy-concurrency = {a.pconc}
server-name = 127.0.0.1
server-port = {port}
storage-type = rocksdb
thread-pool-size = {a.tps}
rocksdb-block-cache-size-mb = 128
rocksdb-wal-ttl-seconds = 600
rocksdb-wal-size-limit-mb = 4096
repl-follow-enabled = true
cluster-replication = false
"""

    result = {"name": a.name, "rate": a.rate, "tps": a.tps, "pconc": a.pconc, "mslot": a.mslot,
              "reqs_per_conn": a.reqs_per_conn, "secs": a.secs}
    try:
        start("flarei", os.path.join(a.bin, "flarei"), f"""data-dir = @DIR@
log-facility = local0
max-connection = 1024
monitor-threshold = 3
monitor-interval = 1
server-name = 127.0.0.1
server-port = {ip}
thread-pool-size = 8
""")
        wait_for(lambda: rpc(ip, "stats", until=("END\r\n",)), "flarei")
        fl = os.path.join(a.bin, "flared")
        start("M", fl, nodeconf(mp))
        wait_for(lambda: stats(mp), "M")
        rpc(ip, f"node role 127.0.0.1 {mp} master 1 0", until=("OK\r\n", "ERROR"))
        time.sleep(2)
        for n, p in (("S1", s1), ("S2", s2)):
            start(n, fl, nodeconf(p))
            wait_for(lambda p=p: stats(p), n)
            rpc(ip, f"node role 127.0.0.1 {p} slave 1 0", until=("OK\r\n", "ERROR"))
            rpc(ip, f"node state 127.0.0.1 {p} active", until=("OK\r\n", "ERROR"))

        def all_active():
            o = rpc(ip, "stats nodes", until=("END\r\n",))
            return all(f"STAT 127.0.0.1:{p}:state active" in o for p in (mp, s1, s2))

        wait_for(all_active, "nodes active", timeout=900)

        if not a.golden:
            # load: 10% of the keys are 6 KB
            s = socket.create_connection(("127.0.0.1", mp))
            s.settimeout(120)
            i = 0
            while i < a.keys:
                n = min(200, a.keys - i)
                buf = b"".join(b"set k%d 0 0 %d\r\n%s\r\n" % (i + j, len(value(i + j, (i + j) % 10 == 0)),
                               value(i + j, (i + j) % 10 == 0)) for j in range(n))
                s.sendall(buf)
                got, r = 0, b""
                while got < n:
                    r += s.recv(65536)
                    got = r.count(b"STORED\r\n")
                i += n
            s.close()

        def lag():
            m = stats(mp)
            seq = int(m["rocksdb_latest_sequence_number"])
            # the replicas are filled by the proxy forwards: their sequence number trails the master's
            return max(seq - int(stats(s1)["rocksdb_latest_sequence_number"]),
                       seq - int(stats(s2)["rocksdb_latest_sequence_number"]))

        if a.prep:
            # a replica that joined during the load can miss a few forwards: stop the cluster and
            # give both replicas the master's data, so every run starts from three equal copies
            time.sleep(15)
            cleanup()
            for n in ("S1", "S2"):
                shutil.rmtree(os.path.join(work, n, "flare.rocksdb"), ignore_errors=True)
                subprocess.check_call(["cp", "-a", "--reflink=auto", os.path.join(work, "M", "flare.rocksdb"),
                                       os.path.join(work, n, "flare.rocksdb")])
            print("# prep done")
            return
        wait_for(lambda: lag() <= 20, "replicas caught up", timeout=1800, step=2)
        time.sleep(3)

        pids = {n: p.pid for n, p in procs.items() if n != "flarei"}
        c0 = {n: proc_cpu_rss(pid) for n, pid in pids.items()}
        st0 = stats(mp)
        out = multiprocessing.Queue()
        ports = [mp, s1, s2]
        per = a.rate / a.procs
        ws = [multiprocessing.Process(target=worker_main, args=(ports, a.keys, per, a.secs, a.conns // a.procs,
                                                               a.reqs_per_conn, 1000 + i, out)) for i in range(a.procs)]
        t_start = time.time()
        [w.start() for w in ws]
        lagmax, inflight_max, samples = 0, 0, []
        reloaded = False
        while any(w.is_alive() for w in ws) and (time.time() - t_start) < a.secs + 60:
            time.sleep(1)
            if a.reload_tps and not reloaded and time.time() - t_start > a.secs / 2:
                for n in ("M", "S1", "S2"):
                    cf = os.path.join(work, n, n + ".conf")
                    txt = open(cf).read().replace(f"thread-pool-size = {a.tps}", f"thread-pool-size = {a.reload_tps}")
                    open(cf, "w").write(txt)
                    procs[n].send_signal(signal.SIGHUP)
                reloaded = True
            try:
                m = stats(mp)
                inflight_max = max(inflight_max, int(m.get("proxy_write_in_flight", 0)))
                lagmax = max(lagmax, lag())
            except Exception:
                pass
            samples.append(time.time())
        res = []
        for _ in ws:
            res.extend(out.get(timeout=60))
        [w.join() for w in ws]
        st1 = stats(mp)
        c1 = {n: proc_cpu_rss(pid) for n, pid in pids.items()}
        for kind in ("set", "get"):
            v = [l for k, l, ok in res if k == kind and ok]
            result[kind] = {"n": len(v), "p50": pct(v, .5), "p99": pct(v, .99), "p999": pct(v, .999),
                            "max": round(max(v), 1) if v else None}
        result["errors"] = sum(1 for k, l, ok in res if not ok)
        result["sent"] = len(res)
        result["lag_max_seq"] = lagmax
        result["proxy_write_in_flight_max"] = inflight_max
        for key in ("proxy_write_dropped", "proxy_write_held", "proxy_write_in_flight", "curr_connections",
                    "total_connections", "threads"):
            if key in st1:
                result["M_" + key] = st1[key]
        for k in st1:
            if k.startswith("proxy_write") and k not in result.get("M_keys", []):
                result.setdefault("M_proxy", {})[k] = st1[k]
        result["cpu_s"] = {n: round(c1[n][0] - c0[n][0], 1) for n in c1}
        result["rss_mb"] = {n: round(c1[n][1] / 1024) for n in c1}
        result["hwm_mb"] = {n: round(c1[n][2] / 1024) for n in c1}
        print(json.dumps(result))
    finally:
        cleanup()


if __name__ == "__main__":
    main()
