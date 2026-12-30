#!/usr/bin/env python3
"""The sections, the validity and the tables of the E2E suite seed-load.

    seed_load_report.py bounds LEG.json    -> "B0,B1,B2,B3,B4,B5" (wall µs) on stdout; exit 2 with the reason when
                                             the seed's events are not all there
    seed_load_report.py report DIR         -> DIR/seed-load.json and DIR/seed-load.md from DIR/*.leg.json

A leg (one seed under load) is written by the suite:
  {"leg", "method": "auto"|"off", "path": "in-cluster"|"external"|"c3", "receivers": ["replica"|"standby"],
   "load_start", "trigger" (epoch s), "lines": [{"src": receiver, "line": "<kubectl --timestamps line>"}],
   "caught_up": epoch s | null (external standby at the master's position), "master_before", "master_after",
   "attached_before", "attached_after" (the master's seed_reader_attached_total),
   "samples": [{"pod", "role", ...seed_load_sample.sh}], "loads": [[partial per section] per writer pod]}

SECTIONS  before = [load start + 30 s, trigger); prepare = [trigger, first transfer start); transfer = [first
transfer start, last transfer end) by the receivers' "snapshot bootstrap: receiving" / "snapshot received into";
catchup = [transfer end, seed done) ("staged rebuild DONE" in the replica; the standby at the master's
position); after = [done, done + 300 s). A leg that was not the seed it claims to be (serial fallback in an
`auto` leg, a transfer too short, ...) is listed with its reasons and left out of the comparison.
"""
import calendar
import glob
import json
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import perf_summarize as ps  # noqa: E402

SECTIONS = ["before", "prepare", "transfer", "catchup", "after"]
WARMUP_S = 30
AFTER_S = 300
MIN_TRANSFER_S = 60

START = "snapshot bootstrap: receiving"
END = "snapshot received into"
REBUILD_DONE = "staged rebuild DONE"
CONCURRENT = "serves the concurrent WAL"
REPLAYED = {"replica": "staging copy replayed from the spool", "standby": "the spool is replayed"}
OFF = "concurrent-wal = off"
OFF_STANDBY = "seed_concurrent_wal = off"
FALLBACK = ("serial seed", "serial rebuild", "the concurrent seed ends", "the concurrent seed is given up")


def stamp(line):
    """Epoch seconds of a `kubectl logs --timestamps` line."""
    m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?Z ", line)
    if not m:
        return None
    return calendar.timegm(time.strptime(m.group(1), "%Y-%m-%dT%H:%M:%S")) + float(m.group(2) or 0)


def times(leg, src, needle):
    """Distinct times of the receiver's lines that contain `needle`, at or after the trigger."""
    got = set()
    for e in leg["lines"]:
        if e["src"] == src and needle in e["line"]:
            t = stamp(e["line"])
            if t is not None and t >= leg["trigger"] - 1:
                got.add(t)
    return sorted(got)


def bounds(leg):
    """[B0..B5] in epoch seconds; ValueError names the missing event."""
    starts, ends, dones = [], [], []
    for r in leg["receivers"]:
        s, e = times(leg, r, START), times(leg, r, END)
        if not s:
            raise ValueError("%s: no transfer start line" % r)
        if not e:
            raise ValueError("%s: no transfer end line" % r)
        starts.append(s[0])
        ends.append(e[-1])
        if r == "replica":
            d = times(leg, r, REBUILD_DONE)
            if not d:
                raise ValueError("replica: no `%s`" % REBUILD_DONE)
            dones.append(d[-1])
        else:
            if leg.get("caught_up") is None:
                raise ValueError("standby: it was never seen at the master's position after the seed")
            dones.append(leg["caught_up"])
    b = [leg["load_start"] + WARMUP_S, leg["trigger"], min(starts), max(ends), max(dones)]
    b.append(b[4] + AFTER_S)
    # the log clock and the trigger's second-resolution clock may cross by a fraction
    for i in range(1, len(b)):
        b[i] = max(b[i], b[i - 1])
    return b


def problems(leg):
    """Why this leg is not a measurement of its method ([] = it is)."""
    out = []
    try:
        bounds(leg)
    except ValueError as e:
        return [str(e)]
    spans = []
    for r in leg["receivers"]:
        s, e = times(leg, r, START), times(leg, r, END)
        spans.append((s[0], e[-1]))
        if len(s) != 1:
            out.append("%s: %d transfer attempts" % (r, len(s)))
        if e[-1] - s[0] < MIN_TRANSFER_S:
            out.append("%s: the transfer took %.0f s (< %d s)" % (r, e[-1] - s[0], MIN_TRANSFER_S))
        fell = [w for w in FALLBACK if times(leg, r, w)]
        if leg["method"] == "auto":
            if not times(leg, r, CONCURRENT):
                out.append("%s: the master did not serve the concurrent WAL" % r)
            if fell:
                out.append("%s: serial fallback or the concurrent seed ended (%s)" % (r, ", ".join(fell)))
            if not times(leg, r, REPLAYED[r]):
                out.append("%s: no spool replay" % r)
        else:
            if not (times(leg, r, OFF) or times(leg, r, OFF_STANDBY)):
                out.append("%s: no `concurrent-wal = off` line" % r)
            if times(leg, r, CONCURRENT):
                out.append("%s: a concurrent seed ran in an `off` leg" % r)
    a, b = leg.get("attached_before"), leg.get("attached_after")
    if a is None or b is None:
        out.append("the master's seed_reader_attached_total was not read")
    elif leg["method"] == "auto" and b - a < len(leg["receivers"]):
        out.append("the master saw %d attached reader(s), expected %d" % (b - a, len(leg["receivers"])))
    elif leg["method"] == "off" and b != a:
        out.append("the master saw an attached reader in an `off` leg")
    if len(spans) == 2 and min(s[1] for s in spans) <= max(s[0] for s in spans):
        out.append("the two serves did not overlap")
    if leg.get("master_before") != leg.get("master_after"):
        out.append("the master of partition 0 changed: %s -> %s" % (leg.get("master_before"), leg.get("master_after")))
    return out


def load_rows(leg):
    rows = []
    for i in range(len(SECTIONS)):
        parts = [pod[i] for pod in leg.get("loads", []) if i < len(pod)]
        m = ps.merge(parts) if parts else {"rejected": "no load partial"}
        if "rejected" not in m:
            span = parts[0]["span_s"]
            m["secs"] = round(span, 1)
            m["rate_per_s"] = round(m["total"] / span, 1) if span > 0 else None
            if m["total"] == 0:
                for k in ("p50_ms", "p99_ms", "p999_ms", "max_ms"):
                    m[k] = None
            m.pop("slowest", None)
        rows.append(m)
    return rows


def series(leg, role, b0, b1):
    by_pod = {}
    for s in leg.get("samples", []):
        if s.get("role") == role and b0 <= s["t"] < b1:
            by_pod.setdefault(s["pod"], []).append(s)
    return [sorted(v, key=lambda s: s["t"]) for v in by_pod.values()]


def rate(leg, role, key, b0, b1, scale):
    """Sum over the role's pods of (increase of a cumulative counter / elapsed) / scale."""
    total, seen = 0.0, False
    for pod in series(leg, role, b0, b1):
        pts = [(s["t"], s[key]) for s in pod if s.get(key) is not None]
        if len(pts) > 1 and pts[-1][0] > pts[0][0]:
            d = pts[-1][1] - pts[0][1]
            if d >= 0:      # a restarted container starts from 0: not a rate
                total += d / (pts[-1][0] - pts[0][0]) / scale
                seen = True
    return round(total, 2) if seen else None


def peak(leg, role, key, b0, b1, scale):
    v = [s[key] for pod in series(leg, role, b0, b1) for s in pod if s.get(key) is not None]
    return round(max(v) / scale, 2) if v else None


MB = 1048576.0
# name -> (role, how, key, scale)
RESOURCES = [
    ("master CPU cores", "master", rate, "cpu_usec", 1e6),
    ("master throttled s/s", "master", rate, "throttled_usec", 1e6),
    ("master working set max MB", "master", peak, "working_set_b", MB),
    ("master mem stall s/s", "master", rate, "mem_some_us", 1e6),
    ("master read MB/s (flared)", "master", rate, "proc_rbytes", MB),
    ("master write MB/s (flared)", "master", rate, "proc_wbytes", MB),
    ("master read MB/s (cgroup)", "master", rate, "cg_rbytes", MB),
    ("master write MB/s (cgroup)", "master", rate, "cg_wbytes", MB),
    ("master io stall s/s", "master", rate, "io_some_us", 1e6),
    ("node disk read MB/s", "runner", rate, "disk_rbytes", MB),
    ("node disk write MB/s", "runner", rate, "disk_wbytes", MB),
    ("node disk read wait ms/s", "runner", rate, "disk_read_ms", 1),
    ("node disk write wait ms/s", "runner", rate, "disk_write_ms", 1),
    ("master pin max s", "master", peak, "pin_s", 1),
    ("master data dir max MB", "master", peak, "data_kb", 1024),
    ("replica spool max MB", "replica", peak, "spool_kb", 1024),
    ("standby spool max MB", "standby", peak, "spool_kb", 1024),
    ("runner CPU stall s/s", "runner", rate, "cpu_some_us", 1e6),
    ("runner mem stall s/s", "runner", rate, "mem_some_us", 1e6),
    ("writers throttled s/s", "writer", rate, "throttled_usec", 1e6),
]


def evaluate(leg):
    res = {"leg": leg["leg"], "path": leg["path"], "method": leg["method"], "problems": problems(leg)}
    try:
        b = bounds(leg)
    except ValueError:
        res["sections"] = []
        return res
    loads = load_rows(leg)
    res["sections"] = [
        {"name": n, "start": b[i], "secs": round(b[i + 1] - b[i], 1), "load": loads[i],
         "resources": {r[0]: r[2](leg, r[1], r[3], b[i], b[i + 1], r[4]) for r in RESOURCES}}
        for i, n in enumerate(SECTIONS)]
    for s in res["sections"]:
        if s["load"].get("rejected"):
            res["problems"].append("%s: load rejected: %s" % (s["name"], s["load"]["rejected"]))
    return res


def fmt(v):
    return "-" if v is None else ("%.1f" % v if isinstance(v, float) else str(v))


def markdown(legs):
    out = ["# seed-load: client latency and master resources while a seed runs", "",
           "No pass/fail threshold: numbers only. `off` (serial seed) is the baseline. A section shorter than the "
           "sampling interval has no resource values (-). Disk `node` values are of the whole runner.", ""]
    bad = [l for l in legs if l["problems"]]
    if bad:
        out += ["## Legs that are NOT a measurement (left out of the comparison)", ""]
        out += ["- %s (%s, %s): %s" % (l["leg"], l["path"], l["method"], "; ".join(l["problems"])) for l in bad]
        out += [""]
    good = [l for l in legs if not l["problems"]]
    base = {l["path"]: l for l in good if l["method"] == "off"}
    out += ["## Client requests", "",
            "| path | method | section | s | requests | /s | p50 ms | p99 ms | p99 vs off | p99.9 ms | max ms | >100 ms | >2 s | errors |",
            "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for l in good:
        for i, s in enumerate(l["sections"]):
            d = s["load"]
            ratio = None
            off = base.get(l["path"])
            if off is not None and l["method"] != "off":
                o = off["sections"][i]["load"].get("p99_ms")
                if o and d.get("p99_ms") is not None:
                    ratio = "x%.2f" % (d["p99_ms"] / o)
            kinds = ",".join("%s=%d" % kv for kv in sorted(d.get("error_kinds", {}).items()))
            row = [l["path"], l["method"], s["name"], s["secs"], d.get("total"), d.get("rate_per_s"), d.get("p50_ms"),
                   d.get("p99_ms"), ratio, d.get("p999_ms"), d.get("max_ms"), d.get("over_100ms"), d.get("over_2s"),
                   "%s%s" % (d.get("errors"), " (%s)" % kinds if kinds else "")]
            out.append("| " + " | ".join(fmt(x) for x in row) + " |")
    for l in good:
        out += ["", "## Resources: %s, %s" % (l["path"], l["method"]), "",
                "| value | " + " | ".join(SECTIONS) + " |", "|---|" + "---|" * len(SECTIONS)]
        for r in RESOURCES:
            out.append("| %s | %s |" % (r[0], " | ".join(fmt(s["resources"][r[0]]) for s in l["sections"])))
    return "\n".join(out) + "\n"


def report(d):
    legs = []
    for p in sorted(glob.glob(os.path.join(d, "*.leg.json"))):
        with open(p) as f:
            legs.append(evaluate(json.load(f)))
    with open(os.path.join(d, "seed-load.json"), "w") as f:
        json.dump({"schema": 1, "sha": os.environ.get("GITHUB_SHA", "local"), "legs": legs}, f, indent=1)
    with open(os.path.join(d, "seed-load.md"), "w") as f:
        f.write(markdown(legs))
    return legs


def main(argv):
    if len(argv) != 3 or argv[1] not in ("bounds", "report"):
        sys.stderr.write("usage: seed_load_report.py bounds LEG.json | report DIR\n")
        return 64
    if argv[1] == "report":
        for l in report(argv[2]):
            print("%s: %s" % (l["leg"], "; ".join(l["problems"]) or "ok"))
        return 0
    with open(argv[2]) as f:
        leg = json.load(f)
    try:
        print(",".join(str(int(x * 1e6)) for x in bounds(leg)))
    except ValueError as e:
        print(str(e))
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
