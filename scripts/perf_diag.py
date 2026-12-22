#!/usr/bin/env python3
"""The diagnosis report of perf-compare results: what the runner, the writers and the flared pods did DURING each
phase, to tell a saturated load generator or runner from a slow flared.

    python3 perf_diag.py perf-X.json [perf-Y.json ...]      Markdown on stdout, one section per result

Reads the records the suite adds to every phase (see PerfCompare.lean):
  runner     scripts/perf_host_sample.py: CPU jiffies (all / per CPU) and PSI of the machine hosting the kind nodes
  pods_fast  scripts/perf_pod_fast.sh: per flared pod the cgroup CPU and throttling counters, flared cmd_get / cmd_set
             and connection counters, own_role (a pod restarted by the phase has samples from the restart only)
  loads      the writers' summaries: "send" (offered / planned / sent / skipped, schedule lag, peak in flight) and
             "timeline" (per 30 s: requests, over 2 s, TIMEOUT, errors, and the send record)
A result without a record says so ("no data"): nothing is read as zero. With two results, a table of the peak
figures side by side follows.
"""
import importlib.util
import json
import os
import sys

PSI_RES = ("cpu", "memory", "io")


def deltas(samples, key, tkey="t"):
    """[(t_mid, dt, dvalue)] over consecutive samples where both carry `key`; an interval where the counter went
    down (a restart) is dropped."""
    out = []
    prev = None
    for s in samples:
        v = s.get(key)
        if v is None:
            prev = None
            continue
        if prev is not None and v >= prev[1] and s[tkey] > prev[0]:
            out.append(((s[tkey] + prev[0]) / 2, s[tkey] - prev[0], v - prev[1]))
        prev = (s[tkey], v)
    return out


def pct(xs, q):
    xs = sorted(xs)
    if not xs:
        return None
    return xs[min(len(xs) - 1, int(q / 100.0 * len(xs)))]


def runner_figures(phase):
    """Utilisation (%) of the machine and its busiest CPU, and the PSI stall (% of time, from the total counters)."""
    rs = [r for r in phase.get("runner", []) if isinstance(r, dict)]
    if len(rs) < 2:
        return None
    util = []
    for a, b in zip(rs, rs[1:]):
        if a.get("cpu") and b.get("cpu") and b["cpu"][1] > a["cpu"][1]:
            util.append(100.0 * (b["cpu"][0] - a["cpu"][0]) / (b["cpu"][1] - a["cpu"][1]))
    percpu = []
    first, last = rs[0], rs[-1]
    if first.get("cpus") and last.get("cpus") and len(first["cpus"]) == len(last["cpus"]):
        for x, y in zip(first["cpus"], last["cpus"]):
            percpu.append(100.0 * (y[0] - x[0]) / max(1, y[1] - x[1]))
    steal = None
    if first.get("steal") is not None and last.get("steal") is not None and first.get("cpu") and last.get("cpu"):
        steal = 100.0 * (last["steal"] - first["steal"]) / max(1, last["cpu"][1] - first["cpu"][1])
    psi = {}
    dur = max(1e-9, last["t"] - first["t"])
    for res in PSI_RES:
        for kind in ("some", "full"):
            g = lambda r: (((r.get("psi") or {}).get(res) or {}).get(kind) or {})
            if g(first).get("total") is None or g(last).get("total") is None:
                psi[(res, kind)] = None
                continue
            avgs = [g(r)["avg10"] for r in rs if g(r).get("avg10") is not None]
            psi[(res, kind)] = {"stall_pct": 100.0 * (g(last)["total"] - g(first)["total"]) / 1e6 / dur,
                                "avg10_max": max(avgs) if avgs else None, "avg10_mean": sum(avgs) / len(avgs) if avgs else None}
    return {"samples": len(rs), "util_mean": sum(util) / len(util) if util else None, "util_max": max(util) if util else None,
            "util_p95": pct(util, 95), "percpu": percpu, "steal_pct": steal, "psi": psi}


def pod_figures(phase):
    """Per flared pod: role, CPU (cores, mean / max over the short intervals), the CFS throttling of the phase
    and the requests it received per second (cmd_get + cmd_set deltas; mean / max)."""
    out = []
    for p in phase.get("pods_fast", []):
        ss = [s for s in p.get("samples", []) if isinstance(s, dict)]
        for s in ss:
            s["t"] = s["t_ms"] / 1000.0
        if len(ss) < 2:
            out.append({"pod": p.get("pod"), "n": len(ss), "error": p.get("error", "fewer than 2 samples")})
            continue
        cpu = [d / 1e6 / dt for _, dt, d in deltas(ss, "cpu_usec")]
        for s in ss:
            s["cmds"] = None if s.get("cmd_get") is None or s.get("cmd_set") is None else s["cmd_get"] + s["cmd_set"]
        reqs = [d / dt for _, dt, d in deltas(ss, "cmds")]
        sets = [d / dt for _, dt, d in deltas(ss, "cmd_set")]
        thr = {}
        for k in ("nr_periods", "nr_throttled", "throttled_usec"):
            ds = deltas(ss, k)
            thr[k] = sum(d for _, _, d in ds) if ds else None
        # the throttled intervals: how many 5 s intervals had any throttling
        nt = deltas(ss, "nr_throttled")
        roles = sorted({s.get("role") for s in ss if s.get("role") not in (None, "-")})
        out.append({"pod": p.get("pod"), "n": len(ss), "roles": roles, "last_role": ss[-1].get("role"),
                    "cpu_mean": sum(cpu) / len(cpu) if cpu else None, "cpu_max": max(cpu) if cpu else None,
                    "req_mean": sum(reqs) / len(reqs) if reqs else None, "req_max": max(reqs) if reqs else None,
                    "set_mean": sum(sets) / len(sets) if sets else None, "throttle": thr,
                    "throttled_intervals": sum(1 for _, _, d in nt if d > 0), "intervals": len(nt)})
    # the measured master of a partition: the pod that took the sets (replicas take none of the clients')
    ok = [o for o in out if o.get("set_mean") is not None]
    top = sorted(ok, key=lambda o: -o["set_mean"])
    for o in ok:
        o["receives_sets"] = o["set_mean"] > 1.0
    return out


def summarizer():
    """scripts/perf_summarize.py (next to this file)."""
    spec = importlib.util.spec_from_file_location(
        "perf_summarize", os.path.join(os.path.dirname(os.path.abspath(__file__)), "perf_summarize.py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def load_figures(phase):
    """The writers of the phase merged: offered / planned / sent, lag, in flight, and the timeline per 30 s."""
    loads = [l for l in phase.get("loads", []) if isinstance(l, dict) and "rejected" not in l]
    if not loads:
        return None
    # the suite records each writer pod's partial (perf_summarize.py's summarize: "series", "schedule", no
    # "send" / "timeline" / "timeouts"): merge them as perf_summarize.py does, the phase's writers as one load
    if all("send" not in l and "hist" in l for l in loads):
        loads = [summarizer().merge(loads)]
    sends = [l.get("send") for l in loads]
    tl = {}
    for l in loads:
        for r in l.get("timeline", []):
            m = tl.setdefault(r["t"], {"requests": 0, "over_2s": 0, "timeouts": 0, "errors": 0, "planned": 0, "sent": 0,
                                       "skipped": 0, "lag_w": 0.0, "lag_max_ms": 0.0, "inflight_max": 0, "sched": True})
            for k in ("requests", "over_2s", "timeouts", "errors"):
                m[k] += r.get(k, 0)
            if "planned" in r:
                m["planned"] += r["planned"]
                m["sent"] += r["sent"]
                m["skipped"] += r["skipped"]
                m["lag_w"] += r["lag_mean_ms"] * r["sent"]
                m["lag_max_ms"] = max(m["lag_max_ms"], r["lag_max_ms"])
                m["inflight_max"] += r["inflight_max"]
            else:
                m["sched"] = False
    total = sum(l.get("total", 0) for l in loads)
    span = max([l.get("span_s", 0) for l in loads] or [0])
    fig = {"total": total, "span_s": span, "rate": total / span if span else None,
           "over_2s": sum(l.get("over_2s", 0) for l in loads), "timeouts": sum(l.get("timeouts", 0) for l in loads),
           "errors": sum(l.get("errors", 0) for l in loads),
           "p99_ms": max([l.get("p99_ms", 0) for l in loads] or [0]), "timeline": [dict(t=t, **v) for t, v in sorted(tl.items())]}
    if all(sends):
        fig["offered_per_s"] = sum(s["offered_per_s"] for s in sends)
        fig["planned_slots"] = sum(s["planned_slots"] for s in sends)
        fig["sent"] = sum(s["sent"] for s in sends)
        fig["skipped"] = sum(s["skipped"] for s in sends)
        fig["lag_mean_ms"] = sum(s["lag_mean_ms"] * s["sent"] for s in sends) / max(1, fig["sent"])
        fig["lag_max_ms"] = max(s["lag_max_ms"] for s in sends)
        fig["inflight_max"] = sum(s["inflight_max"] for s in sends)
    return fig


def f(x, nd=1, none="no data"):
    return none if x is None else ("%.*f" % (nd, x))


def phase_report(ph):
    lines = ["### phase %s (%s s)" % (ph.get("name"), ph.get("secs")), ""]
    lf = load_figures(ph)
    if lf is None:
        lines += ["writers: no data", ""]
    else:
        lines.append("**writers**: %d requests in %.0f s = %s/s" % (lf["total"], lf["span_s"], f(lf["rate"])))
        if "sent" in lf:
            lines.append("offered %s/s; planned slots %d, sent %d (%.1f %% of the plan), skipped %d; schedule lag mean %s ms, max %s ms; "
                         "peak in flight (sum of the writer pods' peaks) %d" % (
                             lf["offered_per_s"], lf["planned_slots"], lf["sent"], 100.0 * lf["sent"] / max(1, lf["planned_slots"]),
                             lf["skipped"], f(lf["lag_mean_ms"], 2), f(lf["lag_max_ms"], 0), lf["inflight_max"]))
        else:
            lines.append("send record (planned / sent / lag / in flight): no data")
        lines.append("over 2 s: %d (%.3f %%), TIMEOUT: %d (%.3f %%), errors %d, p99 %s ms" % (
            lf["over_2s"], 100.0 * lf["over_2s"] / max(1, lf["total"]), lf["timeouts"], 100.0 * lf["timeouts"] / max(1, lf["total"]),
            lf["errors"], f(lf["p99_ms"], 1)))
        lines.append("")
        lines.append("per 30 s (UTC epoch of the bucket start):")
        lines.append("")
        lines.append("| t | requests | over 2 s | rate | TIMEOUT | rate | planned | sent | skipped | lag mean ms | lag max ms | in flight |")
        lines.append("|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|")
        for r in lf["timeline"]:
            sc = r["sched"]
            lines.append("| %d | %d | %d | %.2f %% | %d | %.2f %% | %s | %s | %s | %s | %s | %s |" % (
                r["t"], r["requests"], r["over_2s"], 100.0 * r["over_2s"] / max(1, r["requests"]), r["timeouts"],
                100.0 * r["timeouts"] / max(1, r["requests"]),
                r["planned"] if sc else "n/a", r["sent"] if sc else "n/a", r["skipped"] if sc else "n/a",
                f(r["lag_w"] / max(1, r["sent"]), 2) if sc else "n/a", f(r["lag_max_ms"], 0) if sc else "n/a",
                r["inflight_max"] if sc else "n/a"))
        lines.append("")
    rf = runner_figures(ph)
    if rf is None:
        lines += ["**runner**: no data", ""]
    else:
        lines.append("**runner** (%d samples): CPU mean %s %%, p95 %s %%, max %s %%; busiest CPU mean %s %%; steal %s %%" % (
            rf["samples"], f(rf["util_mean"]), f(rf["util_p95"]), f(rf["util_max"]), f(max(rf["percpu"]) if rf["percpu"] else None),
            f(rf["steal_pct"], 2)))
        if rf["percpu"]:
            lines.append("per CPU mean %%: %s" % ", ".join("%.0f" % x for x in rf["percpu"]))
        lines += ["", "| PSI | stall % of time | avg10 mean | avg10 max |", "|--|--:|--:|--:|"]
        for (res, kind), v in sorted(rf["psi"].items()):
            if v is None:
                lines.append("| %s %s | no data | | |" % (res, kind))
            else:
                lines.append("| %s %s | %s | %s | %s |" % (res, kind, f(v["stall_pct"], 2), f(v["avg10_mean"], 2), f(v["avg10_max"], 2)))
        lines.append("")
    pf = pod_figures(ph)
    if not pf:
        lines += ["**flared pods**: no data", ""]
    else:
        lines += ["**flared pods** (short-interval samples; the master is the pod that takes the sets):", "",
                  "| pod | role seen | samples | CPU mean | CPU max | req/s mean | req/s max | sets/s | nr_periods | nr_throttled | throttled ms | throttled intervals |",
                  "|--|--|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|"]
        for o in pf:
            if "error" in o:
                lines.append("| %s | | %d | %s | | | | | | | | |" % (o["pod"], o["n"], o["error"]))
                continue
            t = o["throttle"]
            lines.append("| %s%s | %s | %d | %s | %s | %s | %s | %s | %s | %s | %s | %d/%d |" % (
                o["pod"], " **(master measured)**" if o.get("receives_sets") else "", "/".join(o["roles"]) or "?", o["n"],
                f(o["cpu_mean"], 2), f(o["cpu_max"], 2), f(o["req_mean"], 0), f(o["req_max"], 0), f(o["set_mean"], 0),
                t["nr_periods"] if t["nr_periods"] is not None else "no data",
                t["nr_throttled"] if t["nr_throttled"] is not None else "no data",
                f(t["throttled_usec"] / 1000.0 if t["throttled_usec"] is not None else None, 0),
                o["throttled_intervals"], o["intervals"]))
        lines.append("")
    return lines


def key_figures(ph):
    """The figures the two results are compared by, for one phase."""
    lf = load_figures(ph) or {}
    rf = runner_figures(ph) or {}
    pf = [o for o in pod_figures(ph) if "error" not in o]
    masters = [o for o in pf if o.get("receives_sets")]
    return {
        "achieved/s": lf.get("rate"), "offered/s": lf.get("offered_per_s"),
        "sent % of plan": 100.0 * lf["sent"] / max(1, lf["planned_slots"]) if "sent" in lf else None,
        "lag mean ms": lf.get("lag_mean_ms"), "lag max ms": lf.get("lag_max_ms"), "in flight": lf.get("inflight_max"),
        "over 2 s %": 100.0 * lf["over_2s"] / max(1, lf["total"]) if lf else None,
        "TIMEOUT %": 100.0 * lf["timeouts"] / max(1, lf["total"]) if lf else None,
        "runner CPU mean %": rf.get("util_mean"), "runner CPU p95 %": rf.get("util_p95"),
        "runner cpu some %": (rf.get("psi", {}).get(("cpu", "some")) or {}).get("stall_pct"),
        "runner mem some %": (rf.get("psi", {}).get(("memory", "some")) or {}).get("stall_pct"),
        "runner io some %": (rf.get("psi", {}).get(("io", "some")) or {}).get("stall_pct"),
        "master req/s": sum(o["req_mean"] for o in masters if o["req_mean"] is not None) / len(masters) if masters else None,
        "master CPU mean": sum(o["cpu_mean"] for o in masters if o["cpu_mean"] is not None) / len(masters) if masters else None,
        "flared nr_throttled": sum(o["throttle"]["nr_throttled"] or 0 for o in pf) if pf else None,
    }


def report(path):
    with open(path) as fh:
        res = json.load(fh)
    lines = ["## %s (image set %s, flared %s)" % (path.split("/")[-1], res.get("image_set"), res.get("flared_image")), ""]
    iso = res.get("config", {}).get("isolation")
    lines += ["isolation: %s" % (json.dumps(iso) if iso else "not recorded (a result from before the diagnosis records)"), ""]
    for ph in res.get("phases", []):
        lines += phase_report(ph)
    return res, lines


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: perf_diag.py perf-X.json [perf-Y.json ...]\n")
        return 64
    results = []
    out = []
    for p in argv[1:]:
        res, lines = report(p)
        results.append(res)
        out += lines
    if len(results) == 2:
        out += ["## side by side (%s | %s)" % (results[0].get("image_set"), results[1].get("image_set")), ""]
        for name in sorted({ph.get("name") for r in results for ph in r.get("phases", [])}):
            figs = []
            for r in results:
                ph = next((p for p in r.get("phases", []) if p.get("name") == name), None)
                figs.append(key_figures(ph) if ph else {})
            out += ["### %s" % name, "", "| figure | %s | %s |" % (results[0].get("image_set"), results[1].get("image_set")), "|--|--:|--:|"]
            for k in figs[0] or figs[1]:
                nd = 4 if k.endswith("%") and "runner" not in k else 2  # 92 TIMEOUTs of 1.4 M are 0.0066 %
                out.append("| %s | %s | %s |" % (k, f(figs[0].get(k), nd), f(figs[1].get(k), nd)))
            out.append("")
    print("\n".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
