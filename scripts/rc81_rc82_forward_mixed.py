#!/usr/bin/env python3
"""rc81 <-> rc82 node-to-node write forwards between two real flared (one master, one slave).

  rc81_rc82_forward_mixed.py --rc81 BIN_DIR --rc82 BIN_DIR [--work DIR]

BIN_DIR holds flared and flarei. rc82 marks every forward it sends as pre (a client write passed on
to the master) or post (a master's change sent on to a replica) with a first token of the proxy
list ("<~pre@node,node>set ..."); rc81 does not know the mark. For each pairing (master, slave)
= (rc81, rc82), (rc82, rc81), (rc82, rc82), (rc81, rc81) every command is sent to the SLAVE (so it
is forwarded pre to the master, applied there, and sent post to the slave) and the result must be
the same as for rc81 alone: every command answers as it should, the value is on the master and on
the slave. Exit 0 = all held.
"""
import argparse, os, shutil, signal, socket, subprocess, sys, time

IP = 22500
MP, SP = 22501, 22502


def rpc(port, cmd, until=("END\r\n", "OK\r\n", "ERROR", "STORED\r\n", "DELETED\r\n", "NOT_FOUND\r\n", "TOUCHED\r\n", "EXISTS\r\n", "\r\n"), timeout=10.0):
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


def wait(fn, timeout=120):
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


def node_conf(d, port, rel):
    extra = "rocksdb-rebuild-reserve-bytes = 268435456\n"
    return f"""data-dir = {d}
index-servers = 127.0.0.1:{IP}
log-facility = local1
max-connection = 256
mutex-slot = 32
proxy-concurrency = 2
server-name = 127.0.0.1
server-port = {port}
storage-type = rocksdb
thread-pool-size = 16
rocksdb-block-cache-size-mb = 64
cluster-replication = false
""" + extra


class Pair:
    def __init__(self, a, work, master, slave):
        self.a, self.work, self.master, self.slave = a, work, master, slave
        self.procs, self.fails = [], 0

    def say(self, ok, what):
        self.fails += 0 if ok else 1
        print(("PASS " if ok else "FAIL ") + what, flush=True)

    def spawn(self, binary, name, conf_text, args):
        d = f"{self.work}/{name}"
        os.makedirs(d, exist_ok=True)
        open(f"{d}/{name}.conf", "w").write(conf_text.replace("@DIR@", d))
        log = open(f"{d}/stderr.log", "w")
        p = subprocess.Popen([binary, "-f", f"{d}/{name}.conf", "-s"] + args, stdout=log, stderr=log)
        self.procs.append(p)
        return p

    def up(self):
        d = f"{self.work}/flarei"
        self.spawn(os.path.join(self.a.rc82, "flarei"), "flarei",
                   f"data-dir = @DIR@\nlog-facility = local0\nmax-connection = 256\nmonitor-threshold = 3\nmonitor-interval = 1\nserver-name = 127.0.0.1\nserver-port = {IP}\nthread-pool-size = 8\n", [])
        wait(lambda: rpc(IP, "stats", until=("END\r\n",)))
        for rel, port, role, name in ((self.master, MP, "master", "master"), (self.slave, SP, "slave", "slave")):
            binary = os.path.join(self.a.rc81 if rel == "rc81" else self.a.rc82, "flared")
            self.spawn(binary, name, node_conf(f"{self.work}/{name}", port, rel), [])
            wait(lambda: rpc(port, "stats", until=("END\r\n",)))
            rpc(IP, f"node role 127.0.0.1 {port} {role} 1 0", until=("OK\r\n", "ERROR"))
            time.sleep(2)

        def ready():
            out = rpc(IP, "stats nodes", until=("END\r\n",))
            return ("STAT 127.0.0.1:%d:state active" % SP) in out and ("STAT 127.0.0.1:%d:role slave" % SP) in out
        ok = wait(ready, 120)
        self.say(bool(ok), "pair up: master=%s slave=%s" % (self.master, self.slave))
        time.sleep(3)
        return bool(ok)

    def down(self):
        for p in self.procs:
            if p.poll() is None:
                p.send_signal(signal.SIGTERM)
        for p in self.procs:
            try:
                p.wait(timeout=30)
            except Exception:
                p.kill()

    def items(self, port):
        for line in rpc(port, "stats", until=("END\r\n",)).splitlines():
            p = line.split()
            if len(p) >= 3 and p[1] == "curr_items":
                return int(p[2])
        return -1

    def run(self):
        label = "%s->%s" % (self.master, self.slave)
        if not self.up():
            return
        # (command sent to the slave, expected answer prefix) — each forwarded pre to the master
        steps = [
            ("set k1 0 0 3\r\nabc", "STORED"),
            ("add k2 0 0 3\r\nabc", "STORED"),
            ("add k2 0 0 3\r\nxyz", "NOT_STORED"),
            ("replace k2 0 0 3\r\nxyz", "STORED"),
            ("append k2 0 0 2\r\n12", "STORED"),
            ("prepend k2 0 0 2\r\n00", "STORED"),
            ("set n 0 0 2\r\n10", "STORED"),
            ("incr n 5", "15"),
            ("decr n 3", "12"),
            ("touch k1 0", "TOUCHED"),
            ("delete k2", "DELETED"),
        ]
        for cmd, want in steps:
            r = rpc(SP, cmd)
            self.say(r.startswith(want), "%s via the slave: %r -> %r (want %s)" % (label, cmd.split("\r\n")[0], r.strip()[:60], want))
        g = rpc(SP, "gets k1", until=("END\r\n",))
        cas = g.split("\r\n")[0].split()[-1] if g.startswith("VALUE") else "0"
        r = rpc(SP, "cas k1 0 0 3 %s\r\nnew" % cas)
        self.say(r.startswith("STORED"), "%s via the slave: cas -> %r" % (label, r.strip()[:60]))
        r = rpc(SP, "gat k1 0", until=("END\r\n", "NOT_FOUND\r\n"))
        self.say("new" in r, "%s via the slave: gat -> %r" % (label, r.strip()[:60]))
        time.sleep(3)
        for port, who in ((MP, "master"), (SP, "slave")):
            self.say("new" in rpc(port, "get k1", until=("END\r\n",)), "%s: k1 holds the cas value on the %s" % (label, who))
            self.say("12" in rpc(port, "get n", until=("END\r\n",)), "%s: n holds the incr/decr result on the %s" % (label, who))
            self.say("VALUE k2" not in rpc(port, "get k2", until=("END\r\n",)), "%s: k2 is deleted on the %s" % (label, who))
        mi, si = self.items(MP), self.items(SP)
        self.say(mi == si and mi == 2, "%s: curr_items master %d slave %d (want 2 and 2)" % (label, mi, si))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rc81", required=True)
    ap.add_argument("--rc82", required=True)
    ap.add_argument("--work", default="/tmp/rc81_rc82_forward_mixed")
    a = ap.parse_args()
    shutil.rmtree(a.work, ignore_errors=True)
    fails = 0
    for i, (m, s) in enumerate((("rc81", "rc82"), ("rc82", "rc81"), ("rc82", "rc82"), ("rc81", "rc81"))):
        pr = Pair(a, f"{a.work}/{i}", m, s)
        try:
            pr.run()
        finally:
            pr.down()
        fails += pr.fails
        time.sleep(3)
    print("FAILURES: %d" % fails)
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
