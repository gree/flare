#!/usr/bin/env python3
"""Real flared binaries against a DB that has the durable-count marker family.

docs/design-durable-key-count.md 5.7.5 / Q11 (option A). E10 measured the
refusal on COPIED open paths; this starts the real processes:

  OLD  = a flared from before the marker handling (the open path of every
         tag, rc67..HEAD: list the families, keep default + flare_repl_meta)
  NEW  = a flared of stage S1 (opens the marker family, enforces the capability
         it records, never emits)

  durable_count_flared_regression.py --old BIN_DIR --new BIN_DIR [--work DIR]

BIN_DIR holds flared and flarei (a nix `bin/`, or an autotools src tree is NOT
accepted: pass the directory with the two executables). Steps:

  1  NEW serves, 20 keys are written, NEW stops cleanly
  2  `flared --count-marker-create DIR 1`  (offline, the S2 procedure's first step)
  3  OLD starts on the marker DB -> REFUSES (`Column families not opened`), the
     directory is byte-identical afterwards (every non-LOG file, name and hash)
  4  NEW starts on it -> serves all 20 keys, `STAT count_cap 2`, curr_items 20
  5  NEW's read-only probe (`--dump-checkpoint`) of the marker DB works
  6  a marker that records capability 3 (above NEW's 2): NEW REFUSES to start (fail closed) and
     its read-only probe refuses; the directory is unchanged
  7  `flared --count-purge DIR` on a cap-1 marker: verified, marker dropped,
     COUNT_PURGE_VERIFIED written; OLD now starts and serves all 20 keys

Exit 0 = every step held. Prints one line per step.
"""
import argparse
import hashlib
import os
import shutil
import signal
import socket
import subprocess
import sys
import time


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
    out = rpc(port, "stats", until=("END\r\n",))
    d = {}
    for line in out.splitlines():
        p = line.split()
        if len(p) >= 3 and p[0] == "STAT":
            d[p[1]] = p[2]
    return d


def dir_digest(path):
    """name -> sha256 of every file under path, the info LOG files excluded (appended by any open)."""
    out = {}
    for root, _, files in os.walk(path):
        for f in files:
            if f.startswith("LOG"):
                continue
            p = os.path.join(root, f)
            h = hashlib.sha256()
            with open(p, "rb") as fh:
                for chunk in iter(lambda: fh.read(1 << 20), b""):
                    h.update(chunk)
            out[os.path.relpath(p, path)] = h.hexdigest()
    return out


class Harness:
    def __init__(self, work, old, new):
        self.work = os.path.abspath(work)
        self.old, self.new = old, new
        self.procs = []
        self.ip, self.mp = 22300, 22301
        self.results = []

    def say(self, ok, what):
        self.results.append(ok)
        print(("PASS " if ok else "FAIL ") + what, flush=True)

    def conf(self, name):
        return f"""data-dir = {self.work}/{name}
index-servers = 127.0.0.1:{self.ip}
log-facility = local1
max-connection = 256
mutex-slot = 32
proxy-concurrency = 2
server-name = 127.0.0.1
server-port = {self.mp}
storage-type = rocksdb
thread-pool-size = 16
rocksdb-block-cache-size-mb = 64
rocksdb-wal-ttl-seconds = 600
rocksdb-wal-size-limit-mb = 64
repl-identity-forward = true
rocksdb-rebuild-reserve-bytes = 268435456
cluster-replication = false
"""

    def start_flarei(self):
        d = f"{self.work}/flarei"
        os.makedirs(d, exist_ok=True)
        cf = f"{d}/flarei.conf"
        with open(cf, "w") as f:
            f.write(f"""data-dir = {d}
log-facility = local0
max-connection = 256
monitor-threshold = 3
monitor-interval = 1
server-name = 127.0.0.1
server-port = {self.ip}
thread-pool-size = 8
""")
        log = open(f"{d}/stderr.log", "w")
        p = subprocess.Popen([os.path.join(self.new, "flarei"), "-f", cf, "-s"], stdout=log, stderr=log)
        self.procs.append(p)
        self.wait(lambda: rpc(self.ip, "stats", until=("END\r\n",)), "flarei")

    def wait(self, fn, what, timeout=60, step=0.3):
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

    def flared(self, which, name, tag):
        """start a flared; returns (proc, logpath)"""
        d = f"{self.work}/{name}"
        os.makedirs(d, exist_ok=True)
        cf = f"{d}/flared.{tag}.conf"
        with open(cf, "w") as f:
            f.write(self.conf(name))
        logp = f"{d}/stderr.{tag}.log"
        log = open(logp, "w")
        p = subprocess.Popen([os.path.join(which, "flared"), "-f", cf, "-s"], stdout=log, stderr=log)
        self.procs.append(p)
        return p, logp

    def serve(self, which, name, tag):
        p, logp = self.flared(which, name, tag)
        try:
            self.wait(lambda: p.poll() is not None or stats(self.mp), "flared " + tag, timeout=90)
        except SystemExit:
            pass
        return p, logp

    def stop(self, p):
        if p.poll() is None:
            p.send_signal(signal.SIGTERM)
            try:
                p.wait(timeout=60)
            except Exception:
                p.kill()

    def log(self, logp):
        return open(logp, errors="replace").read()

    def cleanup(self):
        for p in self.procs:
            if p.poll() is None:
                try:
                    p.send_signal(signal.SIGTERM)
                    p.wait(timeout=20)
                except Exception:
                    p.kill()

    def offline(self, which, *args):
        r = subprocess.run([os.path.join(which, "flared"), *args], text=True, capture_output=True, timeout=300)
        return r.returncode, r.stdout, r.stderr


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--old", required=True)
    ap.add_argument("--new", required=True)
    ap.add_argument("--work", default="/tmp/durable_count_flared_regression")
    a = ap.parse_args()
    h = Harness(a.work, a.old, a.new)
    shutil.rmtree(h.work, ignore_errors=True)
    os.makedirs(h.work)
    data = f"{h.work}/node"
    db = f"{data}/flare.rocksdb"
    try:
        h.start_flarei()
        # 1: NEW serves, 20 keys, clean stop
        p, logp = h.serve(a.new, "node", "new1")
        h.say(p.poll() is None, "1 NEW flared starts on a fresh data dir")
        rpc(h.ip, f"node role 127.0.0.1 {h.mp} master 1 0", until=("OK\r\n", "ERROR"))
        time.sleep(2)
        for i in range(20):
            r = rpc(h.mp, f"set key{i} 0 0 5\r\nvalue", until=("STORED\r\n", "ERROR"))
            if "STORED" not in r:
                break
        st = stats(h.mp)
        h.say(st.get("curr_items") == "20", f"1 20 keys written (curr_items={st.get('curr_items')})")
        h.say(st.get("count_cap") == "2", f"1 NEW reports STAT count_cap {st.get('count_cap')}")
        h.stop(p)
        # 2: the marker
        rc, out, err = h.offline(a.new, "--count-marker-create", data, "1")
        h.say(rc == 0 and "ok" in out, f"2 flared --count-marker-create exit {rc}: {out.strip()} {err.strip()[:200]}")
        before = dir_digest(db)
        # 3: OLD refuses, byte-identical
        po, lo = h.serve(a.old, "node", "old1")
        refused = po.poll() is not None
        text = h.log(lo)
        h.say(refused and "__flare_count_v1" in text,
              f"3 OLD flared refuses the marker DB (exited={refused}, names the family={'__flare_count_v1' in text})")
        h.stop(po)
        after = dir_digest(db)
        h.say(before == after, "3 the directory is byte-identical after the refused open (%d files)" % len(before))
        # 4: NEW serves it
        pn, ln = h.serve(a.new, "node", "new2")
        ok = pn.poll() is None
        st = stats(h.mp) if ok else {}
        h.say(ok and st.get("curr_items") == "20" and st.get("count_cap") == "2",
              f"4 NEW serves the marker DB (curr_items={st.get('curr_items')}, count_cap={st.get('count_cap')})")
        got = rpc(h.mp, "get key7", until=("END\r\n",)) if ok else ""
        h.say("value" in got, "4 NEW reads a key from the marker DB")
        h.stop(pn)
        # 5: read-only probe of NEW
        rc, out, err = h.offline(a.new, "--dump-checkpoint", db)
        h.say(rc == 0 and "key7" in out, f"5 NEW --dump-checkpoint reads the marker DB (exit {rc})")
        # 6: a marker above NEW's capability (3)
        shutil.rmtree(db + ".cap2", ignore_errors=True)
        shutil.copytree(db, db + ".cap2")
        # raise the recorded capability through the offline tool (re-creates the row)
        rc, out, err = h.offline(a.new, "--count-marker-create", data, "3")
        h.say(rc == 0, f"6 marker recording capability 3 written (exit {rc})")
        before2 = dir_digest(db)
        p2, l2 = h.serve(a.new, "node", "new3")
        h.say(p2.poll() is not None and "requires count_cap 3" in h.log(l2),
              "6 NEW refuses a marker that needs capability 3 (fail closed)")
        h.stop(p2)
        h.say(before2 == dir_digest(db), "6 the directory is unchanged after that refusal")
        rc, out, err = h.offline(a.new, "--dump-checkpoint", db)
        h.say(rc != 0, f"6 the read-only probe refuses it too (exit {rc})")
        # 7: purge -> proof -> drop; OLD opens
        shutil.rmtree(db)
        shutil.move(db + ".cap2", db)           # the cap-1 marker DB again
        rc, out, err = h.offline(a.new, "--count-purge", data)
        h.say(rc == 0 and "verified" in out and "marker=dropped" in out, f"7 purge proof verified (exit {rc}): {out.strip()[:200]}")
        h.say(os.path.exists(os.path.join(data, "COUNT_PURGE_VERIFIED")), "7 COUNT_PURGE_VERIFIED written")
        po2, lo2 = h.serve(a.old, "node", "old2")
        ok = po2.poll() is None
        st = stats(h.mp) if ok else {}
        h.say(ok and st.get("curr_items") == "20", f"7 OLD opens the purged DB and serves 20 keys (curr_items={st.get('curr_items')})")
        h.stop(po2)
    finally:
        h.cleanup()
    ok = all(h.results) and h.results
    print("# verdict: %s (%d checks)" % ("PASS" if ok else "FAIL", len(h.results)))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
