#!/usr/bin/env python3
"""Local flarei + master + a NEW slave: does a rebuild converge under a sustained write rate?

Scaled load test for the rebuild pipeline (checkpoint, CRC + send pass under
rocksdb-snapshot-bwlimit, receiver ingest/open, key scans, WAL catch-up, the
switch to Active). It fills a RocksDB master with --fill-gb of data, keeps
writing to it at --rate sets/s, then adds an empty slave and records the
timeline until the slave is Active (or the rebuild fails / times out).

  rebuild_converge_local.py --bin SRC_DIR --work DIR [--fill-gb 30] [--rate 750]
        [--value-bytes 650] [--snapshot-bwlimit 51200] [--wal-ttl 86400]
        [--wal-size-mb 10240] [--base DIR] [--timeout 7200] [--extra 'k = v' ...]

SRC_DIR holds flarei/flarei and flared/flared (a build tree's src, or an
install prefix laid out the same way). --base reuses a master data directory
that an earlier run filled (a copy is made; the fill is skipped).
Everything lands under --work: logs, a samples.csv (once per --sample
seconds), summary.json. Prints one line per sample and a verdict; exit 0 = the
slave became Active without a purged-history failure.
"""
import argparse
import csv
import fcntl
import glob
import json
import multiprocessing
import os
import re
import shutil
import signal
import socket
import stat
import subprocess
import sys
import threading
import time


SENTINEL = ".rebuild_converge_local"


class UnsafeDirectory(Exception):
    pass


def marker_text(real):
    return "rebuild_converge_local.py work directory v1\npath=%s\n" % real


def marker_mismatch(real):
    """None when REAL holds this harness's marker for REAL, else the reason."""
    m = os.path.join(real, SENTINEL)
    try:
        st = os.lstat(m)
    except FileNotFoundError:
        return "no %s" % SENTINEL
    except OSError as e:
        return "%s cannot be read: %s" % (SENTINEL, e)
    if not stat.S_ISREG(st.st_mode):
        return "%s is not a regular file" % SENTINEL
    want = marker_text(real)
    if st.st_size != len(want.encode()):
        return "%s has another content" % SENTINEL
    try:
        fd = os.open(m, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd, "rb") as f:
            got = f.read(len(want.encode()) + 1)
    except OSError as e:
        return "%s cannot be read: %s" % (SENTINEL, e)
    if got != want.encode():
        return "%s has another content" % SENTINEL
    return None


def check_owned_dir(path, what):
    """Return the real path of PATH if this harness may empty it; raise UnsafeDirectory otherwise.

    No side effect. PATH may be emptied only when it does not exist, is an empty
    directory, or is one this harness made: it holds SENTINEL as a regular file
    (not a symlink) whose content is exactly marker_text(real path of PATH). A
    marker of any other form, a copy moved from another path, or one that cannot
    be read is refused. A symlink, a file, a non-empty foreign directory, the
    root, the home directory, or a directory that contains the current
    directory or this script is refused, so a mistyped --work or --keep-base
    cannot remove /build or someone's data.
    """
    if os.path.islink(path):
        raise UnsafeDirectory("%s %s is a symlink; give the real directory" % (what, path))
    real = os.path.realpath(path)
    protected = {"/", os.path.realpath(os.path.expanduser("~"))}
    if real in protected:
        raise UnsafeDirectory("%s %s is %s" % (what, path, real))
    for inside in (os.getcwd(), os.path.dirname(os.path.realpath(__file__))):
        if inside == real or inside.startswith(real.rstrip("/") + "/"):
            raise UnsafeDirectory("%s %s contains %s" % (what, path, inside))
    if os.path.lexists(real):
        if not os.path.isdir(real):
            raise UnsafeDirectory("%s %s is not a directory" % (what, path))
        if os.listdir(real):
            why = marker_mismatch(real)
            if why:
                raise UnsafeDirectory("%s %s is not empty and was not made by this harness (%s); "
                                      "remove it yourself or choose a new directory" % (what, path, why))
    return real


def lock_path(real):
    parent, base = os.path.split(real.rstrip("/"))
    return os.path.join(parent, ".%s%s.lock" % (base, SENTINEL))


def lock_owned_dir(real, what):
    """Take an exclusive lock for REAL for the life of this process (a sibling lock
    file, since REAL itself is deleted and remade); refuse if another run holds it."""
    fd = os.open(lock_path(real), os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        raise UnsafeDirectory("%s %s is in use by another run (lock %s)" % (what, real, lock_path(real)))
    return fd


def empty_owned_dir(real, what):
    """Empty REAL (already checked and locked) and mark it as ours. Re-checks under the lock."""
    check_owned_dir(real, what)
    if os.path.lexists(real):
        shutil.rmtree(real)
    os.makedirs(real)
    with open(os.path.join(real, SENTINEL), "w") as f:
        f.write(marker_text(real))
    return real


def claim_dirs(dirs):
    """DIRS = [(path, what), ...]. Check every path and their overlap before any side
    effect, lock them all, then empty them. Returns (real paths, lock fds)."""
    reals = [check_owned_dir(p, w) for p, w in dirs]
    for x in range(len(reals)):
        for y in range(x + 1, len(reals)):
            a, b = reals[x], reals[y]
            if a == b or a.startswith(b + "/") or b.startswith(a + "/"):
                raise UnsafeDirectory("%s %s and %s %s overlap" % (dirs[x][1], dirs[x][0], dirs[y][1], dirs[y][0]))
    fds = []
    try:
        for r, (_, w) in zip(reals, dirs):
            fds.append(lock_owned_dir(r, w))
        for r, (_, w) in zip(reals, dirs):
            empty_owned_dir(r, w)
    except BaseException:
        for fd in fds:
            os.close(fd)
        raise
    return reals, fds


def reset_owned_dir(path, what):
    """Check, lock and empty one directory (kept for callers of a single path); the lock is released on return."""
    reals, fds = claim_dirs([(path, what)])
    for fd in fds:
        os.close(fd)
    return reals[0]


def rpc(port, cmd, until=("END\r\n", "OK\r\n", "ERROR", "STORED\r\n"), timeout=5.0):
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    s.sendall((cmd + "\r\n").encode())
    buf = b""
    deadline = time.time() + timeout
    while time.time() < deadline:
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
    try:
        out = rpc(port, "stats", until=("END\r\n",))
    except Exception:
        return {}
    d = {}
    for line in out.splitlines():
        p = line.split()
        if len(p) >= 3 and p[0] == "STAT":
            d[p[1]] = p[2]
    return d


def wait_for(fn, what, timeout=120, step=0.5):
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


def dir_bytes(path, pats=None):
    tot = 0
    for root, _, files in os.walk(path):
        for f in files:
            if pats and not any(re.search(p, os.path.join(root, f)) for p in pats):
                continue
            try:
                tot += os.lstat(os.path.join(root, f)).st_size
            except OSError:
                pass
    return tot


def rss_hwm_kb(pid):
    cur = hwm = 0
    try:
        for line in open("/proc/%d/status" % pid):
            if line.startswith("VmRSS:"):
                cur = int(line.split()[1])
            elif line.startswith("VmHWM:"):
                hwm = int(line.split()[1])
    except OSError:
        pass
    return cur, hwm


def _values(nbytes):
    # incompressible pool: the copy's size on disk must be what the key count says
    return [os.urandom(nbytes) for _ in range(256)]


def _fill_worker(args):
    port, wid, count, nbytes, depth = args
    pool = _values(nbytes)
    s = socket.create_connection(("127.0.0.1", port))
    s.settimeout(120)
    i = 0
    hdr = b" 0 0 " + str(nbytes).encode() + b"\r\n"
    while i < count:
        n = min(depth, count - i)
        out = []
        for j in range(n):
            k = ("fill-%d-%09d" % (wid, i + j)).encode()
            out.append(b"set " + k + hdr + pool[(i + j) & 255] + b"\r\n")
        s.sendall(b"".join(out))
        need = n * len(b"STORED\r\n")
        got = b""
        while len(got) < need:
            d = s.recv(65536)
            if not d:
                raise RuntimeError("fill: connection closed")
            got += d
        if got != b"STORED\r\n" * n:
            raise RuntimeError("fill: unexpected reply")
        i += n
    s.close()
    return count


def _rate_worker(args):
    port, wid, rate, nbytes, stop_at, counter = args
    pool = _values(nbytes)
    s = socket.create_connection(("127.0.0.1", port))
    s.settimeout(60)
    hdr = b" 0 0 " + str(nbytes).encode() + b"\r\n"
    t0 = time.time()
    i = 0
    while time.time() < stop_at.value:
        due = int((time.time() - t0) * rate)
        while i < due:
            k = ("live-%d-%09d" % (wid, i)).encode()
            s.sendall(b"set " + k + hdr + pool[i & 255] + b"\r\n")
            r = b""
            while not r.endswith(b"\r\n"):
                r += s.recv(64)
            i += 1
            with counter.get_lock():
                counter.value += 1
        time.sleep(0.002)
    s.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--fill-gb", type=float, default=30.0)
    ap.add_argument("--rate", type=int, default=750)
    ap.add_argument("--value-bytes", type=int, default=650)
    ap.add_argument("--snapshot-bwlimit", type=int, default=51200)
    ap.add_argument("--wal-ttl", type=int, default=86400)
    ap.add_argument("--wal-size-mb", type=int, default=10240)
    ap.add_argument("--base", default="")
    ap.add_argument("--base-port", type=int, default=22300)
    ap.add_argument("--writers", type=int, default=4)
    ap.add_argument("--fillers", type=int, default=8)
    ap.add_argument("--sample", type=int, default=10)
    ap.add_argument("--timeout", type=int, default=7200)
    ap.add_argument("--extra", action="append", default=[])
    ap.add_argument("--keep-base", default="", help="after the fill, keep a copy of the master directory in DIR/master (reuse it with --base DIR/master); DIR must be new, empty, or made by this harness, and apart from --work")
    a = ap.parse_args()

    try:
        dirs = [(a.work, "--work")] + ([(a.keep_base, "--keep-base")] if a.keep_base else [])
        reals, _locks = claim_dirs(dirs)  # held until exit
        work = reals[0]
        if a.keep_base:
            keep_base = reals[1]
    except UnsafeDirectory as e:
        sys.exit("refusing to delete: %s" % e)
    ip, mp, sp = a.base_port, a.base_port + 1, a.base_port + 2
    procs = {}

    def start(name, binary, conf, keep_dir=False):
        d = os.path.join(work, name)
        os.makedirs(d, exist_ok=True)
        cf = os.path.join(d, name + ".conf")
        with open(cf, "w") as f:
            f.write(conf.replace("@DIR@", d))
        log = open(os.path.join(d, "stderr.log"), "a")
        p = subprocess.Popen([binary, "-f", cf, "-s"], stdout=log, stderr=log)
        procs[name] = p
        return p

    def stop(name):
        p = procs.pop(name, None)
        if p:
            p.send_signal(signal.SIGTERM)
            try:
                p.wait(timeout=600)
            except Exception:
                p.kill()

    def cleanup():
        for n in list(procs):
            try:
                procs[n].send_signal(signal.SIGTERM)
            except Exception:
                pass
        for n in list(procs):
            try:
                procs[n].wait(timeout=60)
            except Exception:
                procs[n].kill()

    def node_conf(port):
        return f"""data-dir = @DIR@
index-servers = 127.0.0.1:{ip}
log-facility = local1
max-connection = 512
mutex-slot = 32
proxy-concurrency = 2
server-name = 127.0.0.1
server-port = {port}
storage-type = rocksdb
thread-pool-size = 16
rocksdb-block-cache-size-mb = 512
rocksdb-wal-ttl-seconds = {a.wal_ttl}
rocksdb-wal-size-limit-mb = {a.wal_size_mb}
rocksdb-snapshot-bwlimit = {a.snapshot_bwlimit}
repl-identity-forward = true
rocksdb-rebuild-reserve-bytes = 1073741824
repl-follow-enabled = true
cluster-replication = false
""" + "".join(x + "\n" for x in a.extra)

    summary = {"args": vars(a)}
    try:
        start("flarei", os.path.join(a.bin, "flarei/flarei"), f"""data-dir = @DIR@
log-facility = local0
max-connection = 256
monitor-threshold = 3
monitor-interval = 1
server-name = 127.0.0.1
server-port = {ip}
thread-pool-size = 8
""")
        wait_for(lambda: rpc(ip, "stats", until=("END\r\n",)), "flarei")

        mdir = os.path.join(work, "master")
        if a.base:
            t0 = time.time()
            subprocess.check_call(["cp", "-a", "--reflink=auto", a.base, mdir])
            print("# master directory copied from %s in %.0fs" % (a.base, time.time() - t0), flush=True)
        start("master", os.path.join(a.bin, "flared/flared"), node_conf(mp))
        wait_for(lambda: stats(mp), "master", timeout=3600)
        rpc(ip, f"node role 127.0.0.1 {mp} master 1 0", until=("OK\r\n", "ERROR"))
        time.sleep(3)

        if not a.base:
            per = int(a.fill_gb * 1e9 / (a.value_bytes + 40) / a.fillers)
            t0 = time.time()
            print("# fill: %d keys x %d workers, ~%.1f GB" % (per, a.fillers, a.fill_gb), flush=True)
            with multiprocessing.Pool(a.fillers) as pool:
                res = pool.map_async(_fill_worker, [(mp, w, per, a.value_bytes, 200) for w in range(a.fillers)])
                while not res.ready():
                    res.wait(30)
                    print("# fill: %.0fs, master dir %.1f GB" % (time.time() - t0, dir_bytes(mdir) / 1e9), flush=True)
                res.get()
            summary["fill_seconds"] = time.time() - t0
            print("# fill done in %.0fs" % summary["fill_seconds"], flush=True)
            if a.keep_base:
                # a clean stop makes the copy reusable (--base) with no WAL tail
                stop("master")
                # keep_base is ours (checked before the fill); the copy goes inside it
                kdir = os.path.join(keep_base, "master")
                subprocess.check_call(["cp", "-a", "--reflink=auto", mdir, kdir])
                print("# master directory kept at %s (pass it as --base)" % kdir, flush=True)
                start("master", os.path.join(a.bin, "flared/flared"), node_conf(mp))
                wait_for(lambda: stats(mp), "master restart", timeout=3600)
                rpc(ip, f"node role 127.0.0.1 {mp} master 1 0", until=("OK\r\n", "ERROR"))
                time.sleep(3)

        # sustained writes, then the new copy
        t_end = multiprocessing.Value("d", time.time() + a.timeout + 3600)
        counter = multiprocessing.Value("q", 0)
        wps = [multiprocessing.Process(target=_rate_worker, args=((mp, w, a.rate / float(a.writers), a.value_bytes, t_end, counter),))
               for w in range(a.writers)]
        for p in wps:
            p.start()
        time.sleep(5)
        m0 = stats(mp)
        master_pid = procs["master"].pid
        seq0 = int(m0.get("rocksdb_latest_sequence_number", 0) or 0)
        wal0 = dir_bytes(mdir, [r"\.log$"])
        print("# master before the rebuild: seq=%d items=%s data=%.1f GB wal files=%.0f MB" % (
            seq0, m0.get("curr_items"), dir_bytes(mdir) / 1e9, wal0 / 1e6), flush=True)

        sdir = os.path.join(work, "slave")
        t_add = time.time()
        start("slave", os.path.join(a.bin, "flared/flared"), node_conf(sp))
        wait_for(lambda: stats(sp), "slave", timeout=600)
        rpc(ip, f"node role 127.0.0.1 {sp} slave 1 0", until=("OK\r\n", "ERROR"))
        summary["slave_added_at"] = t_add

        markers = [
            ("rebuild_may_start", "slave", r"staged rebuild may start"),
            ("checkpoint_created", "master", r"snapshot checkpoint created"),
            ("receiving", "slave", r"snapshot bootstrap: receiving"),
            ("streamed", "master", r"snapshot streamed to peer"),
            ("received", "slave", r"snapshot received into"),
            ("staging_opened", "slave", r"staging copy opened"),
            ("staging_adopted", "slave", r"staging copy .* follows master_id"),
            ("caught_up_l1", "slave", r"staging copy caught up to the fixed target"),
            ("verified", "slave", r"staging copy .* verified"),
            ("switch_done", "slave", r"staged rebuild DONE"),
            ("abandoned", "slave", r"staged rebuild ABANDONED"),
            ("purged", "slave", r"lsn_purged|purged history"),
            ("blocked", "slave", r"rebuild_blocked"),
        ]
        seen = {}
        logpos = {"master": 0, "slave": 0}
        scans = []   # (time, text) of the key-scan lines on the slave

        def scan_logs():
            for who in ("master", "slave"):
                try:
                    with open(os.path.join(work, who, "stderr.log"), errors="replace") as f:
                        f.seek(logpos[who])
                        new = f.read()
                        logpos[who] = f.tell()
                except OSError:
                    continue
                now = time.time()
                for line in new.splitlines():
                    for name, w, pat in markers:
                        if w == who and name not in seen and re.search(pat, line):
                            seen[name] = (now - t_add, line.strip())
                    if who == "slave" and "curr_items seeded" in line:
                        scans.append((now - t_add, line.strip()))

        def slave_active():
            out = rpc(ip, "stats nodes", until=("END\r\n",))
            return ("STAT 127.0.0.1:%d:state active" % sp) in out and ("STAT 127.0.0.1:%d:role slave" % sp) in out

        wal_peak = 0
        rss_peak = 0
        rows = []
        outcome = "timeout"
        csvf = open(os.path.join(work, "samples.csv"), "w", newline="")
        cw = csv.writer(csvf)
        cw.writerow(["t_s", "sent_total", "master_seq", "master_wal_mb", "master_rss_mb", "master_hwm_mb", "slave_dir_gb", "slave_seq", "slave_repl_lsn"])
        last_sent = 0
        while time.time() - t_add < a.timeout:
            time.sleep(a.sample)
            scan_logs()
            t = time.time() - t_add
            m, s = stats(mp), stats(sp)
            wal = dir_bytes(mdir, [r"\.log$"])
            cur, hwm = rss_hwm_kb(master_pid)
            wal_peak = max(wal_peak, wal)
            rss_peak = max(rss_peak, hwm)
            with counter.get_lock():
                sent = counter.value
            row = [round(t), sent, m.get("rocksdb_latest_sequence_number", ""), round(wal / 1e6), round(cur / 1024), round(hwm / 1024),
                   round(dir_bytes(sdir) / 1e9, 2), s.get("rocksdb_latest_sequence_number", ""), s.get("rocksdb_repl_last_lsn", "")]
            cw.writerow(row)
            csvf.flush()
            print("t=%5ds sent=%d master_seq=%s wal=%dMB rss=%dMB(hwm %d) slave_dir=%sGB slave_seq=%s slave_lsn=%s" % tuple(row), flush=True)
            if "abandoned" in seen or "purged" in seen or "blocked" in seen:
                outcome = "failed"
                break
            try:
                if slave_active():
                    outcome = "active"
                    break
            except Exception:
                pass
        scan_logs()
        t_active = time.time() - t_add
        m, s = stats(mp), stats(sp)
        with counter.get_lock():
            sent = counter.value
        summary.update({
            "outcome": outcome,
            "seconds_to_outcome": t_active,
            "writes_sent_during": sent,
            "write_rate_observed": sent / max(t_active, 1),
            "master_seq_before": seq0,
            "master_seq_end": int(m.get("rocksdb_latest_sequence_number", 0) or 0),
            "master_wal_peak_mb": wal_peak / 1e6,
            "master_wal_end_mb": dir_bytes(mdir, [r"\.log$"]) / 1e6,
            "master_rss_hwm_mb": rss_peak / 1024,
            "master_data_gb": dir_bytes(mdir) / 1e9,
            "slave_data_gb": dir_bytes(sdir) / 1e9,
            "markers_s": {k: v[0] for k, v in seen.items()},
            "marker_lines": {k: v[1] for k, v in seen.items()},
            "key_scans": scans,
            "slave_items": s.get("curr_items"),
            "master_items": m.get("curr_items"),
        })
        t_end.value = 0
        for p in wps:
            p.join(timeout=30)
        with open(os.path.join(work, "summary.json"), "w") as f:
            json.dump(summary, f, indent=1)
        print("# summary: " + json.dumps({k: v for k, v in summary.items() if k not in ("args", "marker_lines")}), flush=True)
        print("# verdict: %s" % ("PASS" if outcome == "active" else "FAIL (" + outcome + ")"), flush=True)
        return 0 if outcome == "active" else 1
    finally:
        cleanup()


if __name__ == "__main__":
    sys.exit(main())
