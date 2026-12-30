#!/usr/bin/env python3
"""Summarise one load of the E2E suite seed-load BY TIME SECTION.

Runs INSIDE a load-writer pod, next to perf_summarize.py (whose log reader and histogram it uses):

    python3 seed_load_summarize.py NAME[,NAME...] DIR B0,B1,...,Bn

B0..Bn are wall-clock microseconds, not decreasing: section i is [Bi, Bi+1). A request belongs to the section
in which it was SENT. Prints a JSON list of n partials in perf_summarize's shape (perf_summarize.merge adds the
pods'). A log that perf_summarize rejects is rejected here too (exit 2).
"""
import glob
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import perf_summarize as ps  # noqa: E402


def section_of(t, bounds):
    for i in range(len(bounds) - 1):
        if bounds[i] <= t < bounds[i + 1]:
            return i
    return None


def summarize(name, d, bounds):
    paths = []
    for one in name.split(","):
        paths += sorted(glob.glob(os.path.join(d, "lw-%s-[0-9]*.log" % one)))
    if not paths:
        raise ValueError("no log of load %s in %s" % (name, d))
    out = []
    for i in range(len(bounds) - 1):
        out.append({"load": name, "workers": len(paths), "total": 0, "sets": 0, "gets": 0, "hits": 0, "misses": 0,
                    "errors": 0, "error_kinds": {}, "first_error_wall_us": None, "last_error_wall_us": None,
                    "span_s": (bounds[i + 1] - bounds[i]) / 1e6, "max_ms": 0.0, "over_100ms": 0, "over_2s": 0,
                    "slowest": [], "hist": {}})
    for path in paths:
        for reply, t0, _t1, m0, m1, _v in ps.read_worker(path)[2]:
            i = section_of(t0, bounds)
            if i is None:
                continue
            s = out[i]
            us = m1 - m0
            ms = us / 1000.0
            s["total"] += 1
            b = str(ps.bucket_of(us))
            s["hist"][b] = s["hist"].get(b, 0) + 1
            s["max_ms"] = max(s["max_ms"], round(ms, 3))
            if reply == "STORED":
                s["sets"] += 1
            elif reply in ("HIT", "MISS"):
                s["gets"] += 1
                s["hits" if reply == "HIT" else "misses"] += 1
            else:
                k = reply.split(":")[0]
                s["errors"] += 1
                s["error_kinds"][k] = s["error_kinds"].get(k, 0) + 1
                f, l = s["first_error_wall_us"], s["last_error_wall_us"]
                s["first_error_wall_us"] = t0 if f is None else min(f, t0)
                s["last_error_wall_us"] = t0 if l is None else max(l, t0)
            if ms > 100:
                s["over_100ms"] += 1
                s["slowest"].append({"ms": round(ms, 1), "wall_us": t0, "reply": reply})
            if ms > 2000:
                s["over_2s"] += 1
    for s in out:
        s["slowest"] = sorted(s["slowest"], key=lambda x: -x["ms"])[:20]
    return out


def main(argv):
    if len(argv) != 4:
        sys.stderr.write("usage: seed_load_summarize.py NAMES DIR B0,B1,...\n")
        return 64
    try:
        out = summarize(argv[1], argv[2], [int(x) for x in argv[3].split(",")])
    except (ValueError, OSError) as e:
        print(json.dumps({"load": argv[1], "rejected": str(e)}))
        return 2
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
