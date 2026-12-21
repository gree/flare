"""Tests of scripts/perf_compare.py (verdicts on two perf-compare results) and scripts/perf_summarize.py."""
import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPTS = os.path.dirname(HERE)


def load_module(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(SCRIPTS, name + ".py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


pc = load_module("perf_compare")
ps = load_module("perf_summarize")


def load_summary(**kw):
    d = {"total": 100000, "errors": 0, "error_kinds": {}, "p50_ms": 0.9, "p99_ms": 3.0, "p999_ms": 9.0, "max_ms": 40.0,
         "over_100ms": 2, "over_2s": 0}
    d.update(kw)
    return d


def samples(rounds=12, pods=("a", "b"), ws=200e6, ws_step=0.0, thr=30, cpu_rate=0.2, data=100000, data_step=0, t0=1000):
    out = []
    for r in range(rounds):
        for p in pods:
            out.append({"pod": p, "round": r, "t": t0 + r * 30, "cpu_usec": int(cpu_rate * 1e6 * r * 30),
                        "working_set_b": ws + ws_step * r, "page_cache_b": 50e6, "threads": thr, "fds": 40,
                        "data_kb": data + data_step * r, "thread_queue": 1, "proxy_in_flight": 2, "conns": 10,
                        "conf": CONF, "somaxconn": 4096, "nofile": 65536, "follow_enabled": 1, "follow_state": "following"})
    return out


CONF = "repl-identity-forward=true;repl-follow-enabled=true;repl-follow-poll-interval-usec=200000;max-connection=8192;back-log=8192;"


def with_sample(res, **kv):
    """res with kv set in every resource sample (a copy)."""
    import copy
    r = copy.deepcopy(res)
    for p in r["phases"]:
        for x in p["samples"]:
            x.update(kv)
    return r


def phase(name="steady", kind="load", load=None, **sk):
    sm = samples(**sk)
    return {"name": name, "kind": kind, "secs": 600, "load": load or load_summary(), "samples": sm,
            "rounds": rounds_for(sm, sk.get("pods", ("a", "b")))}


def result(*phases, image_set="candidate"):
    return {"schema": 1, "image_set": image_set, "flared_image": "f:" + image_set, "operator_image": "o:" + image_set,
            "sha": "abc", "phases": list(phases)}


def run(prev, cand, *argv):
    a = pc.parser().parse_args(["p", "c"] + list(argv))
    return pc.verdicts(prev, cand, a)


def verdict_of(rows, phase_name, check_prefix):
    got = [r["verdict"] for r in rows if r["phase"] == phase_name and r["check"].startswith(check_prefix)]
    assert len(got) == 1, (phase_name, check_prefix, got)
    return got[0]


class Conditions(unittest.TestCase):
    def test_same_settings_pass(self):
        r = run(result(phase(), image_set="previous"), result(phase()))
        for check in ("settings", "somaxconn", "WAL follow enabled"):
            self.assertEqual(verdict_of(r, pc.COND_PHASE, check), pc.PASS)

    def test_follow_only_in_the_candidate_is_not_comparable(self):
        prev = with_sample(result(phase(), image_set="previous"), conf=CONF.replace("follow-enabled=true", "follow-enabled=-"),
                           follow_enabled=0)
        r = run(prev, result(phase()))
        self.assertEqual(verdict_of(r, pc.COND_PHASE, "settings"), pc.FAIL)
        self.assertEqual(verdict_of(r, pc.COND_PHASE, "WAL follow enabled"), pc.FAIL)
        self.assertIn("Not comparable", pc.render_compare(prev, result(phase()), r))

    def test_unrecorded_settings_are_not_comparable(self):
        old = with_sample(result(phase(), image_set="previous"), conf=None, somaxconn=None, follow_enabled=None)
        r = run(old, result(phase()))
        for check in ("settings", "somaxconn", "WAL follow enabled"):
            self.assertEqual(verdict_of(r, pc.COND_PHASE, check), pc.FAIL)

    def test_the_fixture_conf_is_the_expected_one(self):
        self.assertEqual(CONF, pc.EXPECTED_CONF)

    def test_the_same_line_missing_in_both_runs_is_not_comparable(self):
        miss = CONF.replace("max-connection=8192", "max-connection=-")
        r = run(with_sample(result(phase(), image_set="previous"), conf=miss), with_sample(result(phase()), conf=miss))
        self.assertEqual(verdict_of(r, pc.COND_PHASE, "settings"), pc.FAIL)

    def test_the_same_wrong_value_in_both_runs_is_not_comparable(self):
        wrong = CONF.replace("back-log=8192", "back-log=30")
        r = run(with_sample(result(phase(), image_set="previous"), conf=wrong), with_sample(result(phase()), conf=wrong))
        self.assertEqual(verdict_of(r, pc.COND_PHASE, "settings"), pc.FAIL)

    def test_a_setting_that_changes_during_a_run_is_not_comparable(self):
        cand = result(phase(), phase(name="ops-reload", kind="ops"))
        cand["phases"][1]["samples"][0]["conf"] = CONF.replace("max-connection=8192", "max-connection=128")
        r = run(result(phase(), phase(name="ops-reload", kind="ops"), image_set="previous"), cand)
        self.assertEqual(verdict_of(r, pc.COND_PHASE, "settings"), pc.FAIL)


class Latency(unittest.TestCase):
    def test_equal_results_pass(self):
        r = run(result(phase(), image_set="previous"), result(phase()))
        self.assertEqual([x for x in r if x["verdict"] == pc.FAIL], [])

    def test_p99_worse_by_more_than_20_percent_fails(self):
        r = run(result(phase(load=load_summary(p99_ms=10.0))), result(phase(load=load_summary(p99_ms=12.5))))
        self.assertEqual(verdict_of(r, "steady", "p99 latency"), pc.FAIL)

    def test_p99_within_20_percent_passes(self):
        r = run(result(phase(load=load_summary(p99_ms=10.0))), result(phase(load=load_summary(p99_ms=11.9))))
        self.assertEqual(verdict_of(r, "steady", "p99 latency"), pc.PASS)

    def test_p99_small_values_are_judged_by_the_absolute_floor(self):
        # 0.5 -> 1.2 ms is +140 % but within 1 ms
        r = run(result(phase(load=load_summary(p99_ms=0.5))), result(phase(load=load_summary(p99_ms=1.2))))
        self.assertEqual(verdict_of(r, "steady", "p99 latency"), pc.PASS)
        r = run(result(phase(load=load_summary(p99_ms=0.5))), result(phase(load=load_summary(p99_ms=1.6))))
        self.assertEqual(verdict_of(r, "steady", "p99 latency"), pc.FAIL)

    def test_threshold_flags(self):
        r = run(result(phase(load=load_summary(p99_ms=10.0))), result(phase(load=load_summary(p99_ms=12.5))), "--p99-pct", "30")
        self.assertEqual(verdict_of(r, "steady", "p99 latency"), pc.PASS)


class Stalls(unittest.TestCase):
    def test_new_multi_second_stall_fails(self):
        r = run(result(phase()), result(phase(load=load_summary(max_ms=3500.0, over_2s=1))))
        self.assertEqual(verdict_of(r, "steady", "multi-second"), pc.FAIL)

    def test_stall_in_both_runs_is_a_warning(self):
        both = load_summary(max_ms=3500.0, over_2s=1)
        r = run(result(phase(load=both)), result(phase(load=both)))
        self.assertEqual(verdict_of(r, "steady", "multi-second"), pc.WARN)

    def test_more_stalls_than_before_fail(self):
        r = run(result(phase(load=load_summary(max_ms=3000.0, over_2s=1))), result(phase(load=load_summary(max_ms=3000.0, over_2s=4))))
        self.assertEqual(verdict_of(r, "steady", "multi-second"), pc.FAIL)


class Operations(unittest.TestCase):
    def test_request_over_2s_during_an_operation_fails_whatever_the_previous_run_did(self):
        slow = load_summary(max_ms=2500.0, over_2s=1)
        r = run(result(phase("ops-restart", "ops", load=slow)), result(phase("ops-restart", "ops", load=slow)))
        self.assertEqual(verdict_of(r, "ops-restart", "every request"), pc.FAIL)

    def test_operation_within_2s_passes_and_counts_over_100ms(self):
        r = run(result(phase("ops-restart", "ops")), result(phase("ops-restart", "ops", load=load_summary(max_ms=1900.0, over_100ms=37))))
        self.assertEqual(verdict_of(r, "ops-restart", "every request"), pc.PASS)
        row = [x for x in r if x["check"] == "requests over 100 ms"][0]
        self.assertEqual(row["candidate"], 37)

    def test_a_load_phase_is_not_held_to_the_operation_rule(self):
        r = run(result(phase()), result(phase(load=load_summary(max_ms=1900.0))))
        self.assertEqual([x for x in r if x["check"].startswith("every request")], [])


class Errors(unittest.TestCase):
    def test_new_errors_fail(self):
        r = run(result(phase()), result(phase(load=load_summary(errors=500, error_kinds={"TIMEOUT": 500}))))
        self.assertEqual(verdict_of(r, "steady", "error rate"), pc.FAIL)

    def test_a_few_errors_are_a_warning(self):
        r = run(result(phase()), result(phase(load=load_summary(errors=3, error_kinds={"CONNERR": 3}))))
        self.assertEqual(verdict_of(r, "steady", "error rate"), pc.WARN)


class Resources(unittest.TestCase):
    def test_working_set_up_30_percent_fails(self):
        r = run(result(phase(ws=200e6)), result(phase(ws=260e6)))
        self.assertEqual(verdict_of(r, "steady", "working set"), pc.FAIL)

    def test_working_set_up_10_percent_passes(self):
        r = run(result(phase(ws=200e6)), result(phase(ws=220e6)))
        self.assertEqual(verdict_of(r, "steady", "working set"), pc.PASS)

    def test_cpu_up_more_than_20_percent_fails(self):
        r = run(result(phase(cpu_rate=0.2)), result(phase(cpu_rate=0.3)))
        self.assertEqual(verdict_of(r, "steady", "cpu"), pc.FAIL)

    def test_tiny_cpu_is_not_judged_by_its_percentage(self):
        r = run(result(phase(cpu_rate=0.01)), result(phase(cpu_rate=0.02)))
        self.assertEqual(verdict_of(r, "steady", "cpu"), pc.PASS)

    def test_threads_up(self):
        r = run(result(phase(thr=30)), result(phase(thr=50)))
        self.assertEqual(verdict_of(r, "steady", "threads"), pc.FAIL)

    def test_unreadable_resource_is_a_warning_not_a_pass(self):
        cand = phase()
        for s in cand["samples"]:
            s["threads"] = None
        r = run(result(phase()), result(cand))
        self.assertEqual(verdict_of(r, "steady", "threads"), pc.WARN)

    def test_cpu_is_summed_over_the_pods(self):
        res = pc.phase_resources(phase(cpu_rate=0.2, pods=("a", "b", "c")))
        self.assertAlmostEqual(res["cpu_cores"], 0.6, places=3)

    def test_cpu_counter_reset_by_a_restart_is_left_out(self):
        # one pod's cgroup counter starts again mid-phase (the container restarted): the interval across the
        # reset is left out, the rest still counts; never a negative CPU
        ph = phase(cpu_rate=0.2, pods=("a",))
        samples = sorted((s for s in ph["samples"] if s["pod"] == "a"), key=lambda s: s["t"])
        mid = len(samples) // 2
        base = samples[mid]["cpu_usec"]
        for s in samples[mid:]:
            s["cpu_usec"] -= base
        res = pc.phase_resources(ph)
        self.assertIsNotNone(res["cpu_cores"])
        self.assertGreater(res["cpu_cores"], 0)
        self.assertAlmostEqual(res["cpu_cores"], 0.2, places=2)



def rounds_for(sm, expected):
    """The suite's per-round records for samples `sm` and the pods `expected` in every round."""
    nums = sorted({s["round"] for s in sm})
    return [{"round": r, "expected": list(expected), "sampled": sorted({s["pod"] for s in sm if s["round"] == r}), "failed": []}
            for r in nums]


class FailClosed(unittest.TestCase):
    def cand_with(self, mutate, with_rounds=True):
        ph = phase()
        if not with_rounds:
            del ph["rounds"]
        mutate(ph)
        return ph

    def check_incomplete(self, ph, needle):
        r = run(result(phase()), result(ph))
        self.assertEqual(verdict_of(r, "steady", "resource samples"), pc.FAIL)
        row = [x for x in r if x["check"] == "resource samples"][0]
        self.assertIn("INCOMPLETE", row["detail"])
        self.assertIn(needle, row["detail"])
        # no resource figure is judged from the partial sums, and nothing can pass on them
        self.assertEqual(verdict_of(r, "steady", "working set"), pc.WARN)
        self.assertEqual(verdict_of(r, "steady", "cpu"), pc.WARN)
        return r

    def test_complete_data_with_round_records_is_unchanged(self):
        ph = self.cand_with(lambda p: None)
        r = run(result(phase()), result(ph))
        self.assertEqual([x for x in r if x["verdict"] == pc.FAIL], [])
        self.assertEqual([x for x in r if x["check"] == "resource samples"], [])

    def test_a_pod_missing_in_one_round_fails(self):
        def m(p):
            p["samples"] = [s for s in p["samples"] if not (s["pod"] == "b" and s["round"] == 5)]
        self.check_incomplete(self.cand_with(m), "pod b missing in 1 of 12 rounds")

    def test_a_pod_missing_in_one_round_fails_without_round_records(self):
        def m(p):
            p["samples"] = [s for s in p["samples"] if not (s["pod"] == "b" and s["round"] == 5)]
        self.check_incomplete(self.cand_with(m, with_rounds=False), "no per-round records")

    def test_complete_samples_without_round_records_fail(self):
        # every sample present, but nothing says which pods were expected: not judged
        self.check_incomplete(self.cand_with(lambda p: None, with_rounds=False), "no per-round records")

    def test_a_pod_missing_in_every_round_fails_without_round_records(self):
        # the counterexample of the review of 6a5e8b54: pod b absent from every round of a result with no round
        # records; guessing the expected pods from the samples would expect only a, and the half sum would pass
        def m(p):
            p["samples"] = [s for s in p["samples"] if s["pod"] != "b"]
        r = self.check_incomplete(self.cand_with(m, with_rounds=False), "no per-round records")
        self.assertEqual([x for x in r if x["verdict"] == pc.PASS and x["check"].startswith(("cpu", "working set"))], [])

    def test_a_pod_missing_in_every_round_fails_with_round_records(self):
        def m(p):
            p["samples"] = [s for s in p["samples"] if s["pod"] != "b"]
        self.check_incomplete(self.cand_with(m), "pod b missing in 12 of 12 rounds")

    def test_a_missing_pod_cannot_make_the_candidate_look_smaller(self):
        # the candidate's working set doubled, but the pod that carries it is missing in some rounds
        def m(p):
            for s in p["samples"]:
                s["working_set_b"] *= 2
            p["samples"] = [s for s in p["samples"] if not (s["pod"] == "b" and s["round"] % 2)]
        r = run(result(phase()), result(self.cand_with(m)))
        self.assertEqual(verdict_of(r, "steady", "resource samples"), pc.FAIL)
        self.assertNotIn(pc.PASS, [x["verdict"] for x in r if x["check"].startswith("working set")])

    def test_a_missing_metric_fails(self):
        def m(p):
            for s in p["samples"]:
                if s["pod"] == "a" and s["round"] == 3:
                    s["fds"] = None
            # a key that is absent altogether counts as well
            del [s for s in p["samples"] if s["pod"] == "b" and s["round"] == 4][0]["page_cache_b"]
        r = self.check_incomplete(self.cand_with(m), "pod a metric fds missing in 1 of 12 rounds")
        self.assertIn("pod b metric page_cache_b missing in 1 of 12 rounds", [x for x in r if x["check"] == "resource samples"][0]["detail"])

    def test_a_missing_cpu_counter_fails(self):
        def m(p):
            for s in p["samples"]:
                if s["pod"] == "a":
                    s["cpu_usec"] = None
        self.check_incomplete(self.cand_with(m), "pod a metric cpu_usec missing in 12 of 12 rounds")

    def test_a_failed_sample_recorded_by_the_suite_fails(self):
        def m(p):
            p["rounds"][2]["failed"] = [{"pod": "b", "round": 2, "metric": "sample", "error": "exec timed out"}]
            p["samples"] = [s for s in p["samples"] if not (s["pod"] == "b" and s["round"] == 2)]
        self.check_incomplete(self.cand_with(m), "exec timed out")

    def test_the_previous_result_is_held_to_the_same_rule(self):
        prev = phase()
        prev["samples"] = [s for s in prev["samples"] if not (s["pod"] == "a" and s["round"] == 0)]
        r = run(result(prev, image_set="previous"), result(phase()))
        self.assertEqual(verdict_of(r, "steady", "resource samples"), pc.FAIL)
        self.assertIn("previous: pod a missing in 1 of 12 rounds", [x for x in r if x["check"] == "resource samples"][0]["detail"])

    def test_no_samples_at_all_fails(self):
        def m(p):
            p["samples"] = []
        self.check_incomplete(self.cand_with(m, with_rounds=False), "no resource samples")

    def test_an_incomplete_long_phase_does_not_judge_growth(self):
        cand = phase(kind="long", rounds=20)
        cand["samples"] = [s for s in cand["samples"] if not (s["pod"] == "a" and s["round"] == 7)]
        r = run(result(phase(kind="long", rounds=20)), result(cand))
        self.assertEqual(verdict_of(r, "steady", "resource samples"), pc.FAIL)
        self.assertEqual([x for x in r if x["check"].startswith("growth")], [])

    def test_the_exit_status_is_1(self):
        cand = phase()
        cand["samples"] = [s for s in cand["samples"] if not (s["pod"] == "b" and s["round"] == 5)]
        with tempfile.TemporaryDirectory() as d:
            pp, cp = os.path.join(d, "p.json"), os.path.join(d, "c.json")
            with open(pp, "w") as f:
                json.dump(result(phase(), image_set="previous"), f)
            with open(cp, "w") as f:
                json.dump(result(cand), f)
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(pc.main([pp, cp]), 1)
            self.assertIn("INCOMPLETE", out.getvalue())


class Growth(unittest.TestCase):
    def test_steady_series_do_not_grow(self):
        r = run(result(phase("long", "long")), result(phase("long", "long")))
        self.assertEqual(verdict_of(r, "long", "growth: working set"), pc.PASS)

    def test_monotonic_growth_in_the_candidate_only_fails(self):
        r = run(result(phase("long", "long")), result(phase("long", "long", ws_step=10e6)))
        self.assertEqual(verdict_of(r, "long", "growth: working set"), pc.FAIL)

    def test_growth_in_both_runs_is_a_warning(self):
        r = run(result(phase("long", "long", ws_step=10e6)), result(phase("long", "long", ws_step=10e6)))
        self.assertEqual(verdict_of(r, "long", "growth: working set"), pc.WARN)

    def test_noise_is_not_growth(self):
        cand = phase("long", "long")
        for i, s in enumerate(cand["samples"]):
            s["working_set_b"] = 200e6 + (7e6 if (s["round"] % 2) else -7e6)
        r = run(result(phase("long", "long")), result(cand))
        self.assertEqual(verdict_of(r, "long", "growth: working set"), pc.PASS)

    def test_too_few_rounds_are_not_judged(self):
        r = run(result(phase("long", "long", rounds=4)), result(phase("long", "long", rounds=4)))
        self.assertEqual(verdict_of(r, "long", "growth: working set"), pc.WARN)

    def test_growth_is_only_judged_in_the_long_phase(self):
        r = run(result(phase("steady")), result(phase("steady", ws_step=10e6)))
        self.assertEqual([x for x in r if x["check"].startswith("growth")], [])

    def test_spearman(self):
        self.assertAlmostEqual(pc.spearman([1, 2, 3, 4, 5]), 1.0)
        self.assertAlmostEqual(pc.spearman([5, 4, 3, 2, 1]), -1.0)
        self.assertAlmostEqual(pc.spearman([3, 3, 3, 3]), 0.0)


class Inputs(unittest.TestCase):
    def test_a_rejected_load_log_is_a_failure(self):
        r = run(result(phase()), result(phase(load={"load": "x", "rejected": "no END marker"})))
        self.assertEqual(verdict_of(r, "steady", "load log"), pc.FAIL)

    def test_a_phase_missing_from_the_previous_result_is_a_warning(self):
        r = run(result(phase()), result(phase(), phase("peak")))
        self.assertEqual(verdict_of(r, "peak", "phase"), pc.WARN)

    def write(self, d, name, obj):
        p = os.path.join(d, name)
        with open(p, "w") as f:
            json.dump(obj, f)
        return p

    def test_main_exit_status_and_outputs(self):
        with tempfile.TemporaryDirectory() as d:
            prev = self.write(d, "prev.json", result(phase(), image_set="previous"))
            good = self.write(d, "good.json", result(phase()))
            bad = self.write(d, "bad.json", result(phase(load=load_summary(p99_ms=30.0))))
            md = os.path.join(d, "out.md")
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(pc.main([prev, good, "--md", md]), 0)
            self.assertIn("**Verdict: PASS**", out.getvalue())
            self.assertTrue(os.path.exists(md))
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(pc.main([prev, bad, "--json", os.path.join(d, "o.json")]), 1)
            self.assertIn("**Verdict: FAIL**", out.getvalue())
            with open(os.path.join(d, "o.json")) as f:
                self.assertGreater(json.load(f)["failed"], 0)

    def test_unusable_input_exits_2(self):
        with tempfile.TemporaryDirectory() as d:
            junk = os.path.join(d, "junk.json")
            with open(junk, "w") as f:
                f.write("{}")
            with contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as e:
                    pc.main([junk, junk])
            self.assertEqual(e.exception.code, 2)

    def test_table_mode(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "r.json")
            with open(p, "w") as f:
                json.dump(result(phase()), f)
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(pc.main(["--table", p]), 0)
            self.assertIn("| steady |", out.getvalue())


class Summarize(unittest.TestCase):
    def log(self, d, name, w, recs, end=True, n_end=None):
        lines = ["START 1000000 5000000"]
        for i, (reply, ms) in enumerate(recs, 1):
            m0 = 5000000 + i * 1000
            lines.append("%d %d k%d s100 %s 1 2 10.0.0.1 %d %d 0 0 4000" % (w, i, i, reply, m0, m0 + int(ms * 1000)))
        if end:
            lines.append("END %d 9000000 9000000" % (len(recs) if n_end is None else n_end))
        with open(os.path.join(d, "lw-%s-%d.log" % (name, w)), "w") as f:
            f.write("\n".join(lines) + "\n")

    def test_percentiles_errors_and_misses(self):
        with tempfile.TemporaryDirectory() as d:
            recs = [("STORED", 1.0)] * 40 + [("HIT", 1.0)] * 50 + [("MISS", 2.0)] * 5 + [("TIMEOUT", 3000.0)] * 2 + [("HIT", 150.0)] * 3
            self.log(d, "x", 0, recs)
            s = ps.summarize("x", d)
        self.assertEqual(s["total"], 100)
        self.assertEqual(s["errors"], 2)
        self.assertEqual(s["error_kinds"], {"TIMEOUT": 2})
        self.assertEqual((s["sets"], s["gets"], s["hits"], s["misses"]), (40, 58, 53, 5))
        self.assertEqual(s["over_100ms"], 5)
        self.assertEqual(s["over_2s"], 2)
        self.assertEqual(s["max_ms"], 3000.0)
        m = ps.merge([s])
        self.assertAlmostEqual(m["p50_ms"], 1.0, delta=0.02)
        self.assertEqual(m["p99_ms"], 3000.0)
        self.assertEqual(m["max_ms"], 3000.0)

    def test_merged_percentiles_follow_the_pooled_requests(self):
        with tempfile.TemporaryDirectory() as d:
            self.log(d, "a", 0, [("STORED", 1.0)] * 90)
            self.log(d, "b", 1, [("HIT", 50.0)] * 10)
            m = ps.merge([ps.summarize("a", d), ps.summarize("b", d)])
        self.assertEqual(m["total"], 100)
        self.assertAlmostEqual(m["p50_ms"], 1.0, delta=0.02)
        self.assertAlmostEqual(m["p99_ms"], 50.0, delta=0.5)
        self.assertEqual(m["pods"], 2)

    def test_a_rejected_partial_rejects_the_merge(self):
        with tempfile.TemporaryDirectory() as d:
            self.log(d, "a", 0, [("STORED", 1.0)] * 3)
            m = ps.merge([ps.summarize("a", d), {"load": "b", "rejected": "no END marker"}])
        self.assertIn("no END marker", m["rejected"])

    def test_perf_compare_reads_partials(self):
        with tempfile.TemporaryDirectory() as d:
            self.log(d, "a", 0, [("STORED", 1.0)] * 10)
            ph = {"name": "steady", "kind": "load", "secs": 60, "loads": [ps.summarize("a", d)], "samples": []}
            p = os.path.join(d, "r.json")
            with open(p, "w") as f:
                json.dump({"phases": [ph]}, f)
            r = pc.load(p)
        self.assertEqual(r["phases"][0]["load"]["total"], 10)

    def test_several_names_are_one_load(self):
        with tempfile.TemporaryDirectory() as d:
            self.log(d, "a", 0, [("STORED", 1.0)] * 10)
            self.log(d, "b", 5, [("HIT", 1.0)] * 10)
            self.assertEqual(ps.summarize("a,b", d)["total"], 20)

    def test_a_log_without_its_end_marker_is_rejected(self):
        with tempfile.TemporaryDirectory() as d:
            self.log(d, "x", 0, [("STORED", 1.0)] * 5, end=False)
            with self.assertRaises(ValueError):
                ps.summarize("x", d)

    def test_a_wrong_record_count_is_rejected(self):
        with tempfile.TemporaryDirectory() as d:
            self.log(d, "x", 0, [("STORED", 1.0)] * 5, n_end=6)
            with self.assertRaises(ValueError):
                ps.summarize("x", d)

    def test_no_log_is_rejected_by_the_command_line(self):
        with tempfile.TemporaryDirectory() as d:
            r = subprocess.run([sys.executable, "-I", os.path.join(SCRIPTS, "perf_summarize.py"), "nothing", d],
                               capture_output=True, text=True)
            self.assertEqual(r.returncode, 2)
            self.assertIn("rejected", json.loads(r.stdout))


if __name__ == "__main__":
    unittest.main()
