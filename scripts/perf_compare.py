#!/usr/bin/env python3
"""Compare two E2E perf-compare results (the previous release and the candidate) and give verdicts.

    perf_compare.py PREVIOUS.json CANDIDATE.json [--md FILE] [--json FILE] [thresholds]
    perf_compare.py --table RESULT.json              # one result as a Markdown table (no verdicts)

The results are written by the E2E suite `perf-compare` (flare_operator/FlareOperator/E2E/Tests/PerfCompare.lean),
one per image set, from the same kind cluster shape, config and load:

    {"schema": 1, "image_set": "previous"|"candidate", "flared_image": ..., "operator_image": ..., "sha": ...,
     "phases": [{"name": "steady", "kind": "load"|"ops"|"long", "secs": 600, "loads": [<perf_summarize.py output>, ...],
                 "rounds": [{"round": 0, "expected": [pod, ...], "sampled": [pod, ...],
                             "failed": [{"pod": .., "round": 0, "metric": "sample", "error": ..}]}],
                 "samples": [{"pod": ..., "round": 0, "t": epoch, "cpu_usec": .., "working_set_b": .., ...}],
                 "events": [{"t": epoch, "what": ...}]}]}

Verdicts (each threshold is a flag; the defaults are the release rule, spec "release conditions 2"):
  latency   p99 is not worse by more than --p99-pct (20 %) unless the difference is within --p99-abs-ms (1 ms)
  stalls    no NEW multi-second stall: the candidate has no request over --stall-ms (2000) that the previous
            run did not also have (more of them than the previous run's count)
  errors    the candidate's error rate is not higher than the previous one's by more than --err-abs (0.001 = 0.1 %)
  ops       during a planned operation (kind "ops") every request is within --ops-max-ms (2000);
            the requests over 100 ms are counted and reported
  resource  CPU, working set, page cache, threads, fds, data dir: not higher by more than --resource-pct (20 %)
            (each with a small absolute floor, so a tiny value is not judged by its percentage)
  growth    no monotonic growth over the long phase (kind "long"): a metric that rises steadily
            (Spearman rank correlation with time >= --growth-rho (0.9)) and ends more than --growth-pct (10 %)
            above where it started in the candidate is a FAIL, unless the previous run grew too (WARN: not new)
Fail closed: per phase every expected pod must have a sample with every required metric in every round; a gap
makes that phase's resource checks INCOMPLETE (a FAIL row), never a pass on a partial sum. A result without "rounds"
is still readable (the expected pods are those seen in any round).
The exit status is 1 when any verdict is FAIL, 2 for unusable input, else 0. WARN and INFO never fail.
"""
import argparse
import json
import math
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import perf_summarize  # noqa: E402  (merges the partial summaries of the pods a load ran in)

PASS, WARN, FAIL, INFO = "PASS", "WARN", "FAIL", "INFO"

# metric key in a sample -> (label, unit divisor, unit, absolute floor in the sample's unit)
RESOURCES = [
    ("working_set_b", "working set", 1048576.0, "MiB", 16 * 1048576),
    ("page_cache_b", "page cache", 1048576.0, "MiB", 16 * 1048576),
    ("threads", "threads", 1.0, "", 4),
    ("fds", "fds", 1.0, "", 16),
    ("data_kb", "data dir", 1024.0, "MiB", 1024),
]
GROWTH_METRICS = [("working_set_b", "working set"), ("threads", "threads"), ("fds", "fds"), ("data_kb", "data dir")]
CPU_FLOOR_CORES = 0.05
# every sample must carry these; a null (the sampler could not read it) is a gap, not a zero
REQUIRED_METRICS = ["cpu_usec", "working_set_b", "page_cache_b", "threads", "fds", "data_kb"]


# ---------------------------------------------------------------- aggregation

def _num(x):
    return isinstance(x, (int, float)) and not isinstance(x, bool)


def by_pod(samples):
    pods = {}
    for s in samples:
        pods.setdefault(s.get("pod", "?"), []).append(s)
    for v in pods.values():
        v.sort(key=lambda s: (s.get("round", 0), s.get("t", 0)))
    return pods


def sample_gaps(phase):
    """What is missing from the phase's resource samples, as a list of detail strings (empty = complete).
    The expected pods come from the suite's per-round records ("rounds": expected / sampled / failed). A result
    without them is a gap by itself: the expected pods would have to be guessed from the samples, and a pod missing
    in every round would then not be expected at all, so its absence would pass as a smaller sum. A pod absent from a
    round, a sample that lacks a required metric, a failed sample the suite recorded, or no samples at all is a gap:
    the sums over the pods would be too small, so the phase's resource checks must not run on them."""
    samples = [s for s in phase.get("samples", []) if isinstance(s, dict)]
    recs = phase.get("rounds")
    expected = {}  # round -> set of pods
    failed = []
    if isinstance(recs, list) and recs:
        for r in recs:
            if not isinstance(r, dict):
                continue
            rn = r.get("round", 0)
            exp = r.get("expected")
            expected[rn] = set(exp) if isinstance(exp, list) else set()
            if not expected[rn]:
                failed.append("round %s: no expected pod recorded" % rn)
            for f in r.get("failed") or []:
                if isinstance(f, dict):
                    failed.append("sample of %s in round %s failed (%s): %s" % (
                        f.get("pod", "?"), f.get("round", rn), f.get("metric", "?"), str(f.get("error", ""))[:100]))
    if not samples:
        return ["no resource samples"]
    if not expected:
        return ["no per-round records (rounds): the expected pods are unknown, so a pod missing in every round cannot be found"]
    out = []
    have = {}  # (pod, round) -> [samples]
    for s in samples:
        have.setdefault((s.get("pod", "?"), s.get("round", 0)), []).append(s)
    rounds = sorted(expected)
    nr = len(rounds)
    pods = sorted(set().union(*expected.values()))
    for pod in pods:
        miss = [rn for rn in rounds if pod in expected[rn] and (pod, rn) not in have]
        if miss:
            out.append("pod %s missing in %d of %d rounds" % (pod, len(miss), nr))
        for key in REQUIRED_METRICS:
            bad = [rn for rn in rounds if (pod, rn) in have and not any(_num(x.get(key)) for x in have[(pod, rn)])]
            if bad:
                out.append("pod %s metric %s missing in %d of %d rounds" % (pod, key, len(bad), nr))
    # a sample from a pod that was not expected in its round is not counted as complete either way
    for (pod, rn) in have:
        if rn in expected and pod not in expected[rn]:
            out.append("pod %s sampled in round %s but not expected" % (pod, rn))
    return out + failed


def phase_resources(phase):
    """The phase's resource figures, summed over the pods: cpu_cores (mean), working_set_b / page_cache_b (mean
    over the phase's samples), threads / fds (the largest seen), data_kb (the last), and the queue gauges (largest).
    A figure no sample carries is None."""
    pods = by_pod(phase.get("samples", []))
    out = {"cpu_cores": None, "working_set_b": None, "page_cache_b": None, "threads": None, "fds": None,
           "data_kb": None, "thread_queue_max": None, "proxy_in_flight_max": None, "pods": len(pods)}
    if not pods:
        return out

    def total(fn):
        vals = [fn(v) for v in pods.values()]
        vals = [x for x in vals if x is not None]
        return sum(vals) if vals else None

    def series(v, key):
        return [s[key] for s in v if _num(s.get(key))]

    def cpu(v):
        # cores over the intervals between consecutive samples; an interval where the counter went down (the
        # container restarted, its cgroup counter began again) is left out instead of counted as negative time
        pts = sorted((s["t"], s["cpu_usec"]) for s in v if _num(s.get("t")) and _num(s.get("cpu_usec")))
        used, span = 0.0, 0.0
        for (t0, c0), (t1, c1) in zip(pts, pts[1:]):
            if t1 > t0 and c1 >= c0:
                used += c1 - c0
                span += t1 - t0
        if span <= 0:
            return None
        return used / 1e6 / span

    def mean(v, key):
        xs = series(v, key)
        return sum(xs) / len(xs) if xs else None

    def largest(v, key):
        xs = series(v, key)
        return max(xs) if xs else None

    def last(v, key):
        xs = series(v, key)
        return xs[-1] if xs else None

    out["cpu_cores"] = total(cpu)
    out["working_set_b"] = total(lambda v: mean(v, "working_set_b"))
    out["page_cache_b"] = total(lambda v: mean(v, "page_cache_b"))
    out["threads"] = total(lambda v: largest(v, "threads"))
    out["fds"] = total(lambda v: largest(v, "fds"))
    out["data_kb"] = total(lambda v: last(v, "data_kb"))
    for key, name in (("thread_queue", "thread_queue_max"), ("proxy_in_flight", "proxy_in_flight_max")):
        xs = [largest(v, key) for v in pods.values()]
        xs = [x for x in xs if x is not None]
        out[name] = max(xs) if xs else None
    return out


def total_series(phase, key):
    """The sum over the pods of `key` at each sampling round, in time order (rounds missing a pod are skipped)."""
    pods = by_pod(phase.get("samples", []))
    if not pods:
        return []
    rounds = {}
    for p, v in pods.items():
        for s in v:
            if _num(s.get(key)):
                rounds.setdefault(s.get("round", 0), {})[p] = s[key]
    return [sum(d.values()) for _, d in sorted(rounds.items()) if len(d) == len(pods)]


def spearman(ys):
    """Spearman rank correlation of the series with time (ties get their mean rank)."""
    n = len(ys)
    if n < 3:
        return 0.0
    order = sorted(range(n), key=lambda i: ys[i])
    ranks = [0.0] * n
    i = 0
    while i < n:
        j = i
        while j + 1 < n and ys[order[j + 1]] == ys[order[i]]:
            j += 1
        for k in range(i, j + 1):
            ranks[order[k]] = (i + j) / 2.0 + 1
        i = j + 1
    mx = (n + 1) / 2.0
    num = sum((ranks[t] - mx) * ((t + 1) - mx) for t in range(n))
    den = math.sqrt(sum((r - mx) ** 2 for r in ranks) * sum(((t + 1) - mx) ** 2 for t in range(n)))
    return num / den if den else 0.0


def growth(ys, rho_min, pct_min, floor):
    """(grows, rho, rise_pct, rise_abs): the series rises steadily and ends above where it started. The start and
    the end are the means of the first and the last quarter of the samples."""
    n = len(ys)
    if n < 8:
        return False, 0.0, 0.0, 0.0
    q = max(1, n // 4)
    a = sum(ys[:q]) / q
    b = sum(ys[-q:]) / q
    rho = spearman(ys)
    rise = b - a
    pct = (rise / a * 100.0) if a > 0 else (100.0 if rise > 0 else 0.0)
    return (rho >= rho_min and pct > pct_min and rise > floor), rho, pct, rise


# -------------------------------------------------------------------- verdicts

def pick(result, name):
    for p in result.get("phases", []):
        if p.get("name") == name:
            return p
    return None


def worse(prev, cand, pct, floor):
    """The candidate is worse by more than pct % AND by more than the absolute floor."""
    return cand > prev * (1 + pct / 100.0) and (cand - prev) > floor


def fmt(x, nd=1):
    return "n/a" if x is None else ("%.*f" % (nd, x))


COND_PHASE = "conditions"
# The settings both image sets boot with (perfConf in E2E/Tests/PerfCompare.lean), as perf_sample.sh records
# them. Checked by value: the releases' compiled defaults differ, so a line missing in both runs is no match.
EXPECTED_CONF = ("repl-identity-forward=true;repl-follow-enabled=true;repl-follow-poll-interval-usec=200000;"
                 "max-connection=8192;back-log=8192;")


def conditions(result):
    """The settings every resource sample of a result saw, per key: the set of values (None for a sample
    that did not record or could not read it)."""
    seen = {k: set() for k in ("conf", "somaxconn", "follow_enabled", "follow_state", "nofile")}
    for p in result.get("phases", []):
        for x in p.get("samples", []):
            for k in seen:
                seen[k].add(x.get(k))
    return seen


def condition_rows(prev, cand, add):
    """The two runs compare code only when both booted the same settings and kept them through every phase
    (start, the master's re-creation, the reload): one recorded value per run, the same in both, none
    unknown. Anything else is a FAIL row: the comparison is not valid."""
    cp, cc = conditions(prev), conditions(cand)

    def show(vals):
        return ", ".join(sorted("unknown" if v is None else str(v) for v in vals)) or "no samples"

    pv, cv = cp["conf"], cc["conf"]
    ok = pv == {EXPECTED_CONF} and cv == {EXPECTED_CONF}
    add(COND_PHASE, "settings (extra.conf)", show(pv), show(cv), PASS if ok else FAIL,
        "the expected lines in every sample of both runs" if ok else
        "not comparable: expected %s in every sample (a line missing, another value, unknown or changed)" % EXPECTED_CONF)
    pv, cv = cp["somaxconn"], cc["somaxconn"]
    ok = len(pv) == 1 and pv == cv and None not in pv
    add(COND_PHASE, "somaxconn", show(pv), show(cv), PASS if ok else FAIL,
        "the same in every sample of both runs" if ok else "not comparable: unknown, changed during a run, or different")
    pv, cv = cp["follow_enabled"], cc["follow_enabled"]
    ok = pv == {1} and cv == {1}
    add(COND_PHASE, "WAL follow enabled (stats)", show(pv), show(cv), PASS if ok else FAIL,
        "on in every sample of both runs" if ok else "not comparable: off or unknown in a sample")
    add(COND_PHASE, "WAL follow state (stats)", show(cp["follow_state"]), show(cc["follow_state"]), INFO)
    add(COND_PHASE, "open-file limit (soft)", show(cp["nofile"]), show(cc["nofile"]), INFO)


def verdicts(prev, cand, a):
    """A list of rows (phase, check, previous, candidate, verdict, detail)."""
    rows = []

    def add(phase, check, pv, cv, verdict, detail=""):
        rows.append({"phase": phase, "check": check, "previous": pv, "candidate": cv, "verdict": verdict, "detail": detail})

    condition_rows(prev, cand, add)

    for cp in cand.get("phases", []):
        name = cp.get("name")
        kind = cp.get("kind", "load")
        pp = pick(prev, name)
        if pp is None:
            add(name, "phase", "missing", "present", WARN, "the previous result has no such phase")
            continue
        pl, cl = pp.get("load") or {}, cp.get("load") or {}
        if "rejected" in pl or "rejected" in cl or not pl or not cl:
            add(name, "load log", "rejected" if (not pl or "rejected" in pl) else "ok",
                "rejected" if (not cl or "rejected" in cl) else "ok", FAIL,
                "a load log that is missing or failed its integrity check is UNOBSERVED, not a pass: %s" % (pl.get("rejected") or cl.get("rejected") or "no summary"))
            continue
        # latency
        p99p, p99c = pl.get("p99_ms", 0.0), cl.get("p99_ms", 0.0)
        add(name, "p99 latency (ms)", p99p, p99c, FAIL if worse(p99p, p99c, a.p99_pct, a.p99_abs_ms) else PASS,
            "limit: +%g %% unless within %g ms" % (a.p99_pct, a.p99_abs_ms))
        add(name, "p50 latency (ms)", pl.get("p50_ms"), cl.get("p50_ms"), INFO)
        add(name, "p99.9 latency (ms)", pl.get("p999_ms"), cl.get("p999_ms"), INFO)
        add(name, "max latency (ms)", pl.get("max_ms"), cl.get("max_ms"), INFO)
        # stalls
        stall_c = cl.get("over_2s", 0) if cl.get("max_ms", 0) > a.stall_ms else 0
        stall_p = pl.get("over_2s", 0) if pl.get("max_ms", 0) > a.stall_ms else 0
        if stall_c > stall_p:
            add(name, "multi-second stalls", stall_p, stall_c, FAIL, "requests over %g ms: new in the candidate" % a.stall_ms)
        elif stall_c > 0:
            add(name, "multi-second stalls", stall_p, stall_c, WARN, "requests over %g ms in both runs (not new)" % a.stall_ms)
        else:
            add(name, "multi-second stalls", stall_p, stall_c, PASS, "no request over %g ms" % a.stall_ms)
        add(name, "requests over 100 ms", pl.get("over_100ms"), cl.get("over_100ms"), INFO,
            "of %s / %s requests" % (pl.get("total"), cl.get("total")))
        # errors
        rp = pl.get("errors", 0) / max(1, pl.get("total", 0))
        rc = cl.get("errors", 0) / max(1, cl.get("total", 0))
        add(name, "error rate", "%d (%.4f%%)" % (pl.get("errors", 0), rp * 100), "%d (%.4f%%)" % (cl.get("errors", 0), rc * 100),
            FAIL if rc > rp + a.err_abs else (WARN if cl.get("errors", 0) > 0 else PASS),
            "kinds: %s / %s" % (pl.get("error_kinds") or {}, cl.get("error_kinds") or {}))
        # planned operations
        if kind == "ops":
            mx = cl.get("max_ms", 0)
            add(name, "every request <= %g ms" % a.ops_max_ms, pl.get("max_ms"), mx, FAIL if mx > a.ops_max_ms else PASS,
                "%d request(s) over 100 ms (previous %s)" % (cl.get("over_100ms", 0), pl.get("over_100ms")))
        # resources: fail closed when a sample is missing (no partial sums)
        gaps = [("previous", g) for g in sample_gaps(pp)] + [("candidate", g) for g in sample_gaps(cp)]
        if gaps:
            add(name, "resource samples", "incomplete" if any(w == "previous" for w, _ in gaps) else "complete",
                "incomplete" if any(w == "candidate" for w, _ in gaps) else "complete", FAIL,
                "INCOMPLETE, resource and growth checks not judged: " + "; ".join("%s: %s" % g for g in gaps[:6]) +
                ("; ... %d more" % (len(gaps) - 6) if len(gaps) > 6 else ""))
            # no figure is computed from the partial samples; the rows stay (not judged) so the table keeps its shape
            add(name, "cpu (cores)", "n/a", "n/a", WARN, "unreadable: not judged (samples incomplete)")
            for key, label, div, unit, floor in RESOURCES:
                add(name, "%s%s" % (label, " (%s)" % unit if unit else ""), "n/a", "n/a", WARN,
                    "unreadable: not judged (samples incomplete)")
            continue
        pr, cr = phase_resources(pp), phase_resources(cp)
        if pr["cpu_cores"] is None or cr["cpu_cores"] is None:
            add(name, "cpu (cores)", fmt(pr["cpu_cores"], 2), fmt(cr["cpu_cores"], 2), WARN, "unreadable: not judged")
        else:
            add(name, "cpu (cores)", fmt(pr["cpu_cores"], 2), fmt(cr["cpu_cores"], 2),
                FAIL if worse(pr["cpu_cores"], cr["cpu_cores"], a.resource_pct, CPU_FLOOR_CORES) else PASS,
                "limit: +%g %%" % a.resource_pct)
        for key, label, div, unit, floor in RESOURCES:
            pv, cv = pr[key], cr[key]
            if pv is None or cv is None:
                add(name, label, fmt(pv / div if pv is not None else None), fmt(cv / div if cv is not None else None), WARN,
                    "unreadable: not judged")
                continue
            add(name, "%s%s" % (label, " (%s)" % unit if unit else ""), fmt(pv / div), fmt(cv / div),
                FAIL if worse(pv, cv, a.resource_pct, floor) else PASS, "limit: +%g %%" % a.resource_pct)
        add(name, "thread queue, largest", pr["thread_queue_max"], cr["thread_queue_max"], INFO)
        add(name, "proxy in flight, largest", pr["proxy_in_flight_max"], cr["proxy_in_flight_max"], INFO)
        # growth over the long phase
        if kind == "long":
            for key, label in GROWTH_METRICS:
                floor = dict((k, f) for k, _, _, _, f in RESOURCES).get(key, 0)
                sp, sc = total_series(pp, key), total_series(cp, key)
                if len(sc) < 8 or len(sp) < 8:
                    add(name, "growth: %s" % label, "%d samples" % len(sp), "%d samples" % len(sc), WARN,
                        "fewer than 8 sampling rounds: growth not judged")
                    continue
                gp = growth(sp, a.growth_rho, a.growth_pct, floor)
                gc = growth(sc, a.growth_rho, a.growth_pct, floor)
                detail = "rho %.2f, rise %.1f %% (previous: rho %.2f, rise %.1f %%)" % (gc[1], gc[2], gp[1], gp[2])
                if gc[0] and not gp[0]:
                    add(name, "growth: %s" % label, "steady", "GROWS", FAIL, detail)
                elif gc[0]:
                    add(name, "growth: %s" % label, "grows", "grows", WARN, "grows in both runs (not new): " + detail)
                else:
                    add(name, "growth: %s" % label, "grows" if gp[0] else "steady", "steady", PASS, detail)
    return rows


# ------------------------------------------------------------------- rendering

def md_escape(x):
    return str(x).replace("|", "\\|")


def render_compare(prev, cand, rows):
    fails = [r for r in rows if r["verdict"] == FAIL]
    warns = [r for r in rows if r["verdict"] == WARN]
    out = ["# Performance comparison: previous release vs candidate", ""]
    for label, r in (("previous", prev), ("candidate", cand)):
        out.append("- %s: flared `%s`, operator `%s`, sha `%s`" % (label, r.get("flared_image", "?"), r.get("operator_image", "?"), r.get("sha", "?")))
    out += ["", "**Verdict: %s** (%d FAIL, %d WARN)" % ("FAIL" if fails else "PASS", len(fails), len(warns)), ""]
    if any(r["phase"] == COND_PHASE and r["verdict"] == FAIL for r in rows):
        out += ["**Not comparable**: the two runs did not boot (or keep) the same settings; see \"%s\"." % COND_PHASE, ""]
    phase = None
    for r in rows:
        if r["phase"] != phase:
            phase = r["phase"]
            out += ["", "## %s" % phase, "", "| check | previous | candidate | verdict | detail |", "|---|---:|---:|---|---|"]
        out.append("| %s | %s | %s | %s | %s |" % tuple(md_escape(x) for x in (r["check"], r["previous"], r["candidate"], r["verdict"], r["detail"])))
    return "\n".join(out) + "\n"


def render_table(res):
    out = ["# Performance result: %s" % res.get("image_set", "?"), "",
           "- flared `%s`, operator `%s`, sha `%s`" % (res.get("flared_image", "?"), res.get("operator_image", "?"), res.get("sha", "?")), "",
           "| phase | secs | requests | errors | p50 ms | p99 ms | p99.9 ms | max ms | >100 ms | >2 s | cpu cores | working set MiB | page cache MiB | threads | fds | data MiB |",
           "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|"]
    for p in res.get("phases", []):
        l = p.get("load") or {}
        r = phase_resources(p)
        mib = lambda v: fmt(v / 1048576.0 if v is not None else None)
        out.append("| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |" % (
            p.get("name"), p.get("secs", ""), l.get("total", "n/a"), l.get("errors", "n/a"), l.get("p50_ms", "n/a"), l.get("p99_ms", "n/a"),
            l.get("p999_ms", "n/a"), l.get("max_ms", "n/a"), l.get("over_100ms", "n/a"), l.get("over_2s", "n/a"), fmt(r["cpu_cores"], 2),
            mib(r["working_set_b"]), mib(r["page_cache_b"]), fmt(r["threads"], 0), fmt(r["fds"], 0),
            fmt(r["data_kb"] / 1024.0 if r["data_kb"] is not None else None)))
        if "rejected" in l:
            out.append("|  | rejected: %s |||||||||||||||" % md_escape(l["rejected"]))
    return "\n".join(out) + "\n"


# ------------------------------------------------------------------------ main

def load(path):
    try:
        with open(path) as f:
            r = json.load(f)
    except (OSError, ValueError) as e:
        sys.stderr.write("perf_compare: cannot read %s: %s\n" % (path, e))
        sys.exit(2)
    if not isinstance(r, dict) or not isinstance(r.get("phases"), list) or not r["phases"]:
        sys.stderr.write("perf_compare: %s is not a perf-compare result (no phases)\n" % path)
        sys.exit(2)
    for p in r["phases"]:
        # the suite writes the partial summaries of the writer pods ("loads"); the phase's figures are their merge
        if "load" not in p and isinstance(p.get("loads"), list):
            p["load"] = perf_summarize.merge(p["loads"])
    return r


def parser():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("files", nargs="+", help="PREVIOUS.json CANDIDATE.json (or RESULT.json with --table)")
    ap.add_argument("--table", action="store_true", help="print one result as a Markdown table, no verdicts")
    ap.add_argument("--md", help="write the comparison as Markdown to this file")
    ap.add_argument("--json", help="write the verdict rows as JSON to this file")
    ap.add_argument("--p99-pct", type=float, default=20.0, help="p99 may be worse by this many percent (20)")
    ap.add_argument("--p99-abs-ms", type=float, default=1.0, help="... unless the difference is within this many ms (1)")
    ap.add_argument("--stall-ms", type=float, default=2000.0, help="a request longer than this is a multi-second stall (2000)")
    ap.add_argument("--ops-max-ms", type=float, default=2000.0, help="during a planned operation every request is within this (2000)")
    ap.add_argument("--resource-pct", type=float, default=20.0, help="resources may be higher by this many percent (20)")
    ap.add_argument("--err-abs", type=float, default=0.001, help="the error rate may be higher by this fraction (0.001)")
    ap.add_argument("--growth-rho", type=float, default=0.9, help="rank correlation with time that counts as steady growth (0.9)")
    ap.add_argument("--growth-pct", type=float, default=10.0, help="rise over the long phase that counts as growth, percent (10)")
    return ap


def main(argv=None):
    a = parser().parse_args(argv)
    if a.table:
        if len(a.files) != 1:
            sys.stderr.write("perf_compare: --table takes one result\n")
            return 2
        sys.stdout.write(render_table(load(a.files[0])))
        return 0
    if len(a.files) != 2:
        sys.stderr.write("perf_compare: give PREVIOUS.json and CANDIDATE.json\n")
        return 2
    prev, cand = load(a.files[0]), load(a.files[1])
    rows = verdicts(prev, cand, a)
    md = render_compare(prev, cand, rows)
    sys.stdout.write(md)
    if a.md:
        with open(a.md, "w") as f:
            f.write(md)
    if a.json:
        with open(a.json, "w") as f:
            json.dump({"previous": prev.get("flared_image"), "candidate": cand.get("flared_image"), "rows": rows,
                       "failed": sum(1 for r in rows if r["verdict"] == FAIL)}, f, indent=1)
    return 1 if any(r["verdict"] == FAIL for r in rows) else 0


if __name__ == "__main__":
    sys.exit(main())
