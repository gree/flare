#!/usr/bin/env python3
"""Summarise the logs of one E2E load (the writer in flare_operator/FlareOperator/E2E/LoadWriter.lean).

Runs INSIDE the load-writer pod (python 3.12, standard library only), next to the logs:

    python3 perf_summarize.py NAME[,NAME...] [DIR]

reads DIR/lw-NAME-<worker>.log (DIR defaults to /tmp), one file per worker; several names (loads running
together, e.g. one per partition service) are summarised as ONE load:
`START wall_us mono_us`, one record per request
`worker n key value reply t0_us t1_us peer m0_us m1_us rd_us cd_us lport`, `END n wall_us mono_us`,
and prints ONE JSON object, a PARTIAL: the counters (requests, sets, gets, hits, misses, errors by kind, the
requests over 100 ms and over 2 s), the exact maximum latency (ms, reply time minus send time on the monotonic
clock), the slowest requests and a latency histogram (buckets of 1 % relative width). The load of one E2E phase
runs in several writer pods; `merge()` adds their partials into the load's figures (p50 / p99 / p99.9 within 1 %
of the exact nearest-rank value, max exact). `perf_compare.py` does it when it reads a result. A log without its END marker, with a gap in the sequence, or a line that does not parse is
REJECTED (exit 2, an error object): an unobserved load is never read as "no error".

A request is an error when its reply is not STORED (set), HIT or MISS (get). Nothing is retried by the writer,
so every failure a client would see is in the log.
"""
import glob
import json
import math
import os
import sys

BUCKET = 1.01  # relative width of a histogram bucket

OK_REPLIES = ("STORED", "HIT", "MISS")


def read_worker(path):
    """(start_mono, end_mono, records) of one worker's log; raises ValueError when it is not trustworthy."""
    with open(path) as f:
        lines = [l for l in f.read().split("\n") if l.strip()]
    if len(lines) < 2:
        raise ValueError("%s: no START/END markers" % path)
    first = lines[0].split()
    last = lines[-1].split()
    if len(first) != 3 or first[0] != "START":
        raise ValueError("%s: no START marker" % path)
    if len(last) != 4 or last[0] != "END":
        raise ValueError("%s: no END marker (the worker was not confirmed stopped)" % path)
    recs = []
    for i, l in enumerate(lines[1:-1], 1):
        f = l.split()
        if len(f) != 13:
            raise ValueError("%s: line %d does not parse" % (path, i))
        try:
            n, reply = int(f[1]), f[4]
            t0, t1, m0, m1 = int(f[5]), int(f[6]), int(f[8]), int(f[9])
        except ValueError:
            raise ValueError("%s: line %d does not parse" % (path, i))
        if n != i:
            raise ValueError("%s: line %d carries sequence %d (a gap, repeat or reorder)" % (path, i, n))
        recs.append((reply, t0, t1, m0, m1, f[3]))
    if int(last[1]) != len(recs):
        raise ValueError("%s: the END marker says %s records, the log has %d" % (path, last[1], len(recs)))
    return int(first[2]), int(last[3]), recs


def bucket_of(us):
    return int(math.log(max(us, 1)) / math.log(BUCKET))


def bucket_ms(b):
    """The upper edge of bucket b, in ms."""
    return BUCKET ** (b + 1) / 1000.0


def hist_percentile(hist, total, p, max_ms):
    """Nearest-rank p-th percentile from a histogram {bucket: count}, never above the exact maximum."""
    if total == 0:
        return 0.0
    rank = max(1, math.ceil(p / 100.0 * total))
    seen = 0
    for b in sorted(hist):
        seen += hist[b]
        if seen >= rank:
            return min(bucket_ms(b), max_ms)
    return max_ms


def summarize(name, d="/tmp"):
    paths = []
    for one in name.split(","):
        paths += sorted(glob.glob(os.path.join(d, "lw-%s-[0-9]*.log" % one)))
    if not paths:
        raise ValueError("no log of load %s in %s" % (name, d))
    workers = [read_worker(p) for p in paths]
    start = min(w[0] for w in workers)
    stop = max(w[1] for w in workers)
    hist = {}
    kinds = {}
    sets = gets = hits = misses = over100 = over2s = total = 0
    max_ms = 0.0
    first_err = last_err = None
    slow = []
    for _, _, recs in workers:
        for reply, t0, t1, m0, m1, vsize in recs:
            us = m1 - m0
            ms = us / 1000.0
            total += 1
            b = bucket_of(us)
            hist[b] = hist.get(b, 0) + 1
            max_ms = max(max_ms, ms)
            if reply == "STORED":
                sets += 1
            elif reply == "HIT":
                gets += 1
                hits += 1
            elif reply == "MISS":
                gets += 1
                misses += 1
            else:
                k = reply.split(":")[0]
                kinds[k] = kinds.get(k, 0) + 1
                first_err = t0 if first_err is None else min(first_err, t0)
                last_err = t0 if last_err is None else max(last_err, t0)
            if ms > 100:
                over100 += 1
                slow.append((ms, t0, reply))
            if ms > 2000:
                over2s += 1
    slow.sort(reverse=True)
    return {
        "load": name,
        "workers": len(workers),
        "total": total,
        "sets": sets,
        "gets": gets,
        "hits": hits,
        "misses": misses,
        "errors": total - sets - gets,
        "error_kinds": kinds,
        "first_error_wall_us": first_err,
        "last_error_wall_us": last_err,
        "span_s": round(max(1, stop - start) / 1e6, 1),
        "max_ms": round(max_ms, 3),
        "over_100ms": over100,
        "over_2s": over2s,
        "slowest": [{"ms": round(ms, 1), "wall_us": t0, "reply": r} for ms, t0, r in slow[:20]],
        "hist": {str(b): c for b, c in sorted(hist.items())},
    }


def merge(partials):
    """The figures of one load from the partials of the pods it ran in. A rejected partial rejects the load."""
    rejected = [p["rejected"] for p in partials if "rejected" in p]
    if rejected or not partials:
        return {"load": ",".join(str(p.get("load")) for p in partials), "rejected": "; ".join(rejected) or "no partial"}
    hist = {}
    kinds = {}
    for p in partials:
        for b, c in p["hist"].items():
            hist[int(b)] = hist.get(int(b), 0) + c
        for k, c in p["error_kinds"].items():
            kinds[k] = kinds.get(k, 0) + c
    total = sum(p["total"] for p in partials)
    span = max(p["span_s"] for p in partials)
    max_ms = max(p["max_ms"] for p in partials)
    errs = [p["first_error_wall_us"] for p in partials if p["first_error_wall_us"] is not None]
    errl = [p["last_error_wall_us"] for p in partials if p["last_error_wall_us"] is not None]
    slow = sorted((s for p in partials for s in p["slowest"]), key=lambda s: -s["ms"])[:20]
    return {
        "load": ",".join(str(p["load"]) for p in partials),
        "pods": len(partials),
        "workers": sum(p["workers"] for p in partials),
        "total": total,
        "sets": sum(p["sets"] for p in partials),
        "gets": sum(p["gets"] for p in partials),
        "hits": sum(p["hits"] for p in partials),
        "misses": sum(p["misses"] for p in partials),
        "errors": sum(p["errors"] for p in partials),
        "error_kinds": kinds,
        "first_error_wall_us": min(errs) if errs else None,
        "last_error_wall_us": max(errl) if errl else None,
        "span_s": span,
        "rate_per_s": round(total / max(span, 1.0), 1),
        "p50_ms": round(hist_percentile(hist, total, 50, max_ms), 3),
        "p99_ms": round(hist_percentile(hist, total, 99, max_ms), 3),
        "p999_ms": round(hist_percentile(hist, total, 99.9, max_ms), 3),
        "max_ms": max_ms,
        "over_100ms": sum(p["over_100ms"] for p in partials),
        "over_2s": sum(p["over_2s"] for p in partials),
        "slowest": slow,
    }


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: perf_summarize.py NAME [DIR]\n")
        return 64
    try:
        out = summarize(argv[1], argv[2] if len(argv) > 2 else "/tmp")
    except (ValueError, OSError) as e:
        print(json.dumps({"load": argv[1], "rejected": str(e)}))
        return 2
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
