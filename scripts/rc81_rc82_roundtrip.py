#!/usr/bin/env python3
"""rc81 <-> rc82 flared on ONE data dir (rollback compatibility).

  rc81_rc82_roundtrip.py --rc81 BIN_DIR --rc82 BIN_DIR [--work DIR]

BIN_DIR holds flared and flarei. The same data dir is opened in turn by each binary; every
hand-over is a clean stop (SIGTERM) or a kill -9. After every start the item count (STAT
curr_items), `dump` and a `get` of every expected key must equal the model kept here, and the
rc81-visible key set (what rc81 would list) must hold no rc82 bookkeeping key.
Two user keys named like rc81-era internal rows (__flare_count_record, __flare_repl_handover_done)
are set by rc81 and must stay visible and unchanged through every rc82 stop (clean or kill). Exit 0 = all held.
"""
import argparse, os, shutil, signal, socket, subprocess, sys, time

IP, MP = 22400, 22401
# rc81 reserved neither name: a user may hold a value under it. Set by rc81 in step 0; every later
# step, rc82 included, must keep it visible (get, dump, count) and unchanged.
USER_KEYS = {"__flare_count_record": "1 1 user-owned-count-record",
             "__flare_repl_handover_done": "v1 user-owned committed"}


def rpc(port, cmd, until=("END\r\n", "OK\r\n", "ERROR", "STORED\r\n", "DELETED\r\n", "NOT_FOUND\r\n"), timeout=10.0):
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    s.sendall((cmd + "\r\n").encode())
    buf = b""
    end = time.time() + timeout
    while time.time() < end:
        try:
            d = s.recv(1 << 20)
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


def stats():
    d = {}
    for line in rpc(MP, "stats", until=("END\r\n",)).splitlines():
        p = line.split()
        if len(p) >= 3 and p[0] == "STAT":
            d[p[1]] = p[2]
    return d


def conf(work):
    return f"""data-dir = {work}/node
index-servers = 127.0.0.1:{IP}
log-facility = local1
max-connection = 256
mutex-slot = 32
proxy-concurrency = 2
server-name = 127.0.0.1
server-port = {MP}
storage-type = rocksdb
thread-pool-size = 16
rocksdb-block-cache-size-mb = 64
rocksdb-wal-ttl-seconds = 600
rocksdb-wal-size-limit-mb = 64
cluster-replication = false
"""


class H:
    def __init__(self, a):
        self.a, self.work = a, os.path.abspath(a.work)
        self.procs, self.model, self.fails, self.n = [], {}, 0, 0

    def say(self, ok, what):
        self.fails += 0 if ok else 1
        print(("PASS " if ok else "FAIL ") + what, flush=True)

    def wait(self, fn, what, timeout=120):
        t0 = time.time()
        while time.time() - t0 < timeout:
            try:
                v = fn()
                if v:
                    return v
            except Exception:
                pass
            time.sleep(0.3)
        return None

    def flarei(self):
        d = f"{self.work}/flarei"
        os.makedirs(d, exist_ok=True)
        open(f"{d}/flarei.conf", "w").write(f"data-dir = {d}\nlog-facility = local0\nmax-connection = 256\nmonitor-threshold = 3\nmonitor-interval = 1\nserver-name = 127.0.0.1\nserver-port = {IP}\nthread-pool-size = 8\n")
        log = open(f"{d}/stderr.log", "w")
        p = subprocess.Popen([os.path.join(self.a.rc82, "flarei"), "-f", f"{d}/flarei.conf", "-s"], stdout=log, stderr=log)
        self.procs.append(p)
        self.wait(lambda: rpc(IP, "stats", until=("END\r\n",)), "flarei")

    def start(self, which, label):
        self.n += 1
        os.makedirs(f"{self.work}/node", exist_ok=True)
        cf = f"{self.work}/node/flared.conf"
        open(cf, "w").write(conf(self.work))
        logp = f"{self.work}/stderr.{self.n}.{label}.log"
        log = open(logp, "w")
        p = subprocess.Popen([os.path.join(which, "flared"), "-f", cf, "-s"], stdout=log, stderr=log)
        self.procs.append(p)
        ok = self.wait(lambda: p.poll() is not None or stats(), label)
        if p.poll() is not None:
            self.say(False, f"{label}: flared exited at start (see {logp})")
            return None
        rpc(IP, f"node role 127.0.0.1 {MP} master 1 0", until=("OK\r\n", "ERROR"))
        time.sleep(2)
        return p

    def stop(self, p, kill):
        if kill:
            p.kill()
        else:
            p.send_signal(signal.SIGTERM)
        try:
            p.wait(timeout=90)
        except Exception:
            p.kill()
            p.wait()
        if kill:
            # flarei must see the node go down before the same node can register again
            time.sleep(12)

    def write(self, tag):
        if tag == "s0":
            for k, v in USER_KEYS.items():
                r = rpc(MP, f"set {k} 0 0 {len(v)}\r\n{v}", until=("STORED\r\n", "ERROR"))
                if "STORED" in r:
                    self.model[k] = v
                self.say("STORED" in r, f"rc81 set of the user key {k}")
        for i in range(30):
            k = f"{tag}-k{i}"
            v = (f"{tag}-v{i}-" * (i + 1)) if i % 5 else ("B" * 70000)
            r = rpc(MP, f"set {k} 0 0 {len(v)}\r\n{v}", until=("STORED\r\n", "ERROR"))
            if "STORED" in r:
                self.model[k] = v
        for k in [k for k in list(self.model) if k.endswith("-k3")][:2]:
            if "DELETED" in rpc(MP, f"delete {k}"):
                del self.model[k]

    def dump(self):
        out = rpc(MP, "dump", until=("END\r\n",), timeout=30)
        keys = set()
        for line in out.splitlines():
            if line.startswith("VALUE "):
                keys.add(line.split()[1])
        return keys

    def check(self, label):
        st = stats()
        ci = st.get("curr_items")
        self.say(ci == str(len(self.model)), f"{label}: curr_items {ci} == {len(self.model)}")
        dk = self.dump()
        self.say(dk == set(self.model), f"{label}: dump has {len(dk)} keys, model {len(self.model)}")
        bad = 0
        for k, v in self.model.items():
            r = rpc(MP, f"get {k}", until=("END\r\n",))
            if v not in r:
                bad += 1
        self.say(bad == 0, f"{label}: get of {len(self.model)} keys, {bad} wrong")
        self.say(not any((k.startswith("__flare") and k not in USER_KEYS) or k.startswith("\x01") for k in dk), f"{label}: no bookkeeping key in the dump")
        self.say(all(k in dk for k in USER_KEYS), f"{label}: both user keys with an rc81-era internal name are in the dump")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rc81", required=True)
    ap.add_argument("--rc82", required=True)
    ap.add_argument("--work", default="/tmp/rc81_rc82_roundtrip")
    a = ap.parse_args()
    h = H(a)
    shutil.rmtree(h.work, ignore_errors=True)
    os.makedirs(h.work)
    # (binary, how it ends): every adjacent pair is one hand-over between the two releases
    plan = [("rc81", "clean"), ("rc82", "clean"), ("rc81", "kill"), ("rc82", "kill"), ("rc82", "clean"),
            ("rc81", "clean"), ("rc82", "kill"), ("rc81", "kill"), ("rc82", "clean"), ("rc81", "clean")]
    try:
        h.flarei()
        for i, (rel, how) in enumerate(plan):
            label = f"step{i} {rel}"
            p = h.start(a.rc81 if rel == "rc81" else a.rc82, label)
            if p is None:
                break
            if i > 0:
                h.check(label + " after " + plan[i - 1][0] + "/" + plan[i - 1][1])
            h.write(f"s{i}")
            h.check(label + " after writes")
            h.stop(p, how == "kill")
    finally:
        for p in h.procs:
            if p.poll() is None:
                p.kill()
    print("FAILURES: %d" % h.fails)
    sys.exit(1 if h.fails else 0)


if __name__ == "__main__":
    main()
