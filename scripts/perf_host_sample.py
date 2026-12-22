#!/usr/bin/env python3
"""Sample the CPU use and the pressure stall information (PSI) of the machine this runs on (E2E suite perf-compare).

    python3 -I perf_host_sample.py INTERVAL_SECS OUT_FILE STOP_FILE MAX_SECS

The E2E harness runs it on the machine that hosts the kind nodes (the CI runner): the nodes' containers share its
kernel, so /proc/stat and /proc/pressure show what the load generators and flared compete for. Every INTERVAL_SECS
it appends ONE JSON object to OUT_FILE:

    {"t": epoch seconds (float),
     "cpu":  [busy, total],            jiffies since boot, all CPUs (busy = total - idle - iowait)
     "steal": jiffies stolen by the hypervisor (null when the kernel does not report it),
     "cpus": [[busy, total], ...],     the same per CPU, in CPU order
     "psi":  {"cpu": {"some": {"avg10": f, "total": us}, "full": {...} | null}, "memory": {...}, "io": {...}}}

A value that cannot be read is null (never 0): a runner without /proc/pressure has "psi": null. The deltas
(utilisation, stall time per second) are computed by perf_diag.py from consecutive samples. It stops when STOP_FILE
exists or after MAX_SECS (so a harness that dies does not leave it running).
"""
import json
import os
import sys
import time


def read_stat(text):
    cpu = None
    steal = None
    cpus = []
    for line in text.split("\n"):
        f = line.split()
        if not f or not f[0].startswith("cpu"):
            continue
        v = [int(x) for x in f[1:]]
        v += [0] * (8 - len(v))
        total = sum(v[:8])  # user nice system idle iowait irq softirq steal (guest is inside user)
        busy = total - v[3] - v[4]
        if f[0] == "cpu":
            cpu = [busy, total]
            steal = v[7]
        else:
            cpus.append([busy, total])
    return cpu, steal, cpus


def read_pressure(path):
    """{"some": {"avg10", "total"}, "full": {...} | None} of one /proc/pressure file, None when unreadable."""
    try:
        with open(path) as fh:
            text = fh.read()
    except OSError:
        return None
    out = {"some": None, "full": None}
    for line in text.split("\n"):
        f = line.split()
        if not f or f[0] not in out:
            continue
        kv = dict(x.split("=", 1) for x in f[1:] if "=" in x)
        try:
            out[f[0]] = {"avg10": float(kv["avg10"]), "total": int(kv["total"])}
        except (KeyError, ValueError):
            pass
    return out


def sample(stat_path="/proc/stat", psi_dir="/proc/pressure"):
    try:
        with open(stat_path) as fh:
            cpu, steal, cpus = read_stat(fh.read())
    except OSError:
        cpu, steal, cpus = None, None, []
    psi = {r: read_pressure(os.path.join(psi_dir, r)) for r in ("cpu", "memory", "io")}
    if all(v is None for v in psi.values()):
        psi = None
    return {"t": round(time.time(), 3), "cpu": cpu, "steal": steal, "cpus": cpus, "psi": psi}


def main(argv):
    if len(argv) != 5:
        sys.stderr.write("usage: perf_host_sample.py INTERVAL_SECS OUT_FILE STOP_FILE MAX_SECS\n")
        return 64
    interval, out, stop, limit = float(argv[1]), argv[2], argv[3], float(argv[4])
    end = time.monotonic() + limit
    nxt = time.monotonic()
    with open(out, "a", buffering=1) as fh:
        while not os.path.exists(stop) and time.monotonic() < end:
            fh.write(json.dumps(sample()) + "\n")
            nxt += interval
            d = nxt - time.monotonic()
            if d > 0:
                time.sleep(min(d, interval))
            else:
                nxt = time.monotonic()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
