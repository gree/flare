"""Tests of the perf-compare diagnosis records: the writer's send record merged by scripts/perf_summarize.py,
the samplers' output (scripts/perf_host_sample.py) and the report of scripts/perf_diag.py."""
import contextlib
import importlib.util
import io
import json
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPTS = os.path.dirname(HERE)


def load_module(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(SCRIPTS, name + ".py"))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


ps = load_module("perf_summarize")
pd = load_module("perf_diag")
hs = load_module("perf_host_sample")

T0 = 1_800_000_000  # a bucket boundary (divisible by 30)


def write_worker(d, name, w, recs):
    """recs: [(reply, t0_s, latency_ms)]"""
    with open(os.path.join(d, "lw-%s-%d.log" % (name, w)), "w") as f:
        f.write("START %d 0\n" % (T0 * 10**6))
        for n, (reply, t, ms) in enumerate(recs, 1):
            t0 = int(t * 1e6)
            f.write("%d %d k v %s %d %d 1.2.3.4 %d %d 0 0 0\n" % (w, n, reply, t0, t0 + int(ms * 1000), t0, t0 + int(ms * 1000)))
        f.write("END %d %d 0\n" % (len(recs), (T0 + 60) * 10**6))


def write_sched(d, name, wbase, workers, buckets, rate=100.0):
    with open(os.path.join(d, "lw-%s-sched-%d.json" % (name, wbase)), "w") as f:
        json.dump({"bucket_s": 30, "rate_per_worker": rate, "workers": workers, "buckets": buckets}, f)


class SummarizeTimeline(unittest.TestCase):
    def test_series_and_schedule(self):
        with tempfile.TemporaryDirectory() as d:
            write_worker(d, "a", 0, [("STORED", T0 + 1, 5), ("TIMEOUT", T0 + 2, 30000), ("HIT", T0 + 31, 2500), ("MISS", T0 + 32, 1)])
            write_sched(d, "a", 0, 1, {str(T0 // 30): [2, 4000, 3000, 1, 1], str(T0 // 30 + 1): [2, 0, 0, 0, 2]})
            p = ps.summarize("a", d)
            self.assertEqual(p["series"][str(T0 // 30)], [2, 1, 1, 1, 1])
            self.assertEqual(p["series"][str(T0 // 30 + 1)], [2, 1, 1, 0, 0])
            m = ps.merge([p])
            self.assertEqual(m["timeouts"], 1)
            self.assertEqual(m["send"]["planned_slots"], 5)
            self.assertEqual(m["send"]["skipped"], 1)
            self.assertEqual(m["send"]["inflight_max"], 2)
            self.assertEqual(m["send"]["lag_max_ms"], 3.0)
            first = m["timeline"][0]
            self.assertEqual((first["requests"], first["over_2s"], first["timeouts"], first["planned"]), (2, 1, 1, 3))

    def test_missing_schedule_is_no_data_not_zero(self):
        with tempfile.TemporaryDirectory() as d:
            write_worker(d, "a", 0, [("STORED", T0 + 1, 5)])
            p = ps.summarize("a", d)
            self.assertIsNone(p["schedule"])
            m = ps.merge([p])
            self.assertIsNone(m["send"])
            self.assertNotIn("planned", m["timeline"][0])

    def test_diag_merges_the_partials_the_suite_records(self):
        # the suite stores each writer pod's partial (summarize), not the merged load: perf_diag merges them
        with tempfile.TemporaryDirectory() as d:
            write_worker(d, "a", 0, [("STORED", T0 + 1, 5), ("TIMEOUT", T0 + 2, 30000)])
            write_sched(d, "a", 0, 1, {str(T0 // 30): [2, 4000, 3000, 1, 1]})
            p0 = ps.summarize("a", d)
        with tempfile.TemporaryDirectory() as d:
            write_worker(d, "a", 1, [("HIT", T0 + 3, 2500)])
            write_sched(d, "a", 1, 1, {str(T0 // 30): [1, 0, 0, 0, 1]})
            p1 = ps.summarize("a", d)
        lf = pd.load_figures({"name": "peak", "loads": [p0, p1]})
        self.assertEqual(lf["timeouts"], 1)
        self.assertEqual(lf["over_2s"], 2)
        self.assertEqual((lf["offered_per_s"], lf["sent"], lf["skipped"]), (200.0, 3, 1))
        self.assertEqual(lf["timeline"][0]["planned"], 4)

    def test_schedule_of_fewer_workers_than_logs_is_no_data(self):
        with tempfile.TemporaryDirectory() as d:
            write_worker(d, "a", 0, [("STORED", T0 + 1, 5)])
            write_worker(d, "a", 1, [("STORED", T0 + 1, 5)])
            write_sched(d, "a", 0, 1, {str(T0 // 30): [1, 0, 0, 0, 1]})
            self.assertIsNone(ps.summarize("a", d)["schedule"])


class HostSample(unittest.TestCase):
    def test_stat_and_pressure(self):
        stat = "cpu  100 0 50 800 10 0 5 20 0 0\ncpu0 60 0 20 400 5 0 2 10 0 0\ncpu1 40 0 30 400 5 0 3 10 0 0\nintr 1\n"
        cpu, steal, cpus = hs.read_stat(stat)
        self.assertEqual(cpu, [100 + 50 + 5 + 20, 985])
        self.assertEqual(steal, 20)
        self.assertEqual(len(cpus), 2)
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "cpu"), "w") as f:
                f.write("some avg10=1.50 avg60=0.00 avg300=0.00 total=1234\n")
            r = hs.read_pressure(os.path.join(d, "cpu"))
            self.assertEqual(r["some"], {"avg10": 1.5, "total": 1234})
            self.assertIsNone(r["full"])  # a kernel without cpu full: no data, not zero
            self.assertIsNone(hs.read_pressure(os.path.join(d, "missing")))
            s = hs.sample(os.path.join(d, "nostat"), d)
            self.assertIsNone(s["cpu"])
            self.assertEqual(s["psi"]["cpu"]["some"]["total"], 1234)
            self.assertIsNone(s["psi"]["io"])


def host(t, busy, total, psi_total):
    return {"t": t, "cpu": [busy, total], "steal": 0, "cpus": [[busy // 2, total // 2], [busy - busy // 2, total - total // 2]],
            "psi": {"cpu": {"some": {"avg10": 40.0, "total": psi_total}, "full": None},
                    "memory": {"some": {"avg10": 0.0, "total": 0}, "full": {"avg10": 0.0, "total": 0}}, "io": None}}


def pod(name, role, cpu_step_us, sets_step, throttled_step):
    ss = []
    for i in range(5):
        ss.append({"t_ms": (T0 + 5 * i) * 1000, "cpu_usec": i * cpu_step_us, "nr_periods": i * 50, "nr_throttled": i * throttled_step,
                   "throttled_usec": i * throttled_step * 1000, "cmd_get": i * 3 * sets_step, "cmd_set": i * sets_step,
                   "total_conns": i, "conns": 1, "role": role})
    return {"pod": name, "samples": ss}


class Report(unittest.TestCase):
    def phase(self, throttled):
        return {"name": "peak", "secs": 20,
                "runner": [host(T0 + 5 * i, 400 * i, 500 * i, 1_000_000 * i) for i in range(5)],
                "pods_fast": [pod("m-0", "master", 2_000_000, 1000, throttled), pod("r-1", "slave", 300_000, 0, 0)],
                "loads": [{"total": 8000, "span_s": 20, "over_2s": 40, "timeouts": 10, "errors": 10, "p99_ms": 12.0,
                           "send": {"offered_per_s": 900.0, "planned_slots": 9000, "sent": 8000, "skipped": 1000, "lag_mean_ms": 2.5,
                                    "lag_max_ms": 40.0, "inflight_max": 7},
                           "timeline": [{"t": T0, "requests": 8000, "over_2s": 40, "timeouts": 10, "errors": 10, "planned": 9000, "sent": 8000,
                                         "skipped": 1000, "lag_mean_ms": 2.5, "lag_max_ms": 40.0, "inflight_max": 7}]}]}

    def test_figures(self):
        ph = self.phase(0)
        rf = pd.runner_figures(ph)
        self.assertAlmostEqual(rf["util_mean"], 80.0)
        self.assertAlmostEqual(rf["psi"][("cpu", "some")]["stall_pct"], 20.0)  # 1 s of stall per 5 s
        self.assertIsNone(rf["psi"][("io", "some")])  # unreadable: no data
        pods = {o["pod"]: o for o in pd.pod_figures(ph)}
        self.assertAlmostEqual(pods["m-0"]["cpu_mean"], 0.4)
        self.assertAlmostEqual(pods["m-0"]["req_mean"], 800.0)
        self.assertTrue(pods["m-0"]["receives_sets"])
        self.assertFalse(pods["r-1"]["receives_sets"])
        self.assertEqual(pods["m-0"]["throttle"]["nr_throttled"], 0)
        lf = pd.load_figures(ph)
        self.assertEqual(lf["sent"], 8000)

    def test_throttling_counted(self):
        pods = {o["pod"]: o for o in pd.pod_figures(self.phase(7))}
        self.assertEqual(pods["m-0"]["throttle"]["nr_throttled"], 28)
        self.assertEqual(pods["m-0"]["throttled_intervals"], 4)

    def test_report_and_no_data(self):
        with tempfile.TemporaryDirectory() as d:
            res = {"image_set": "candidate", "flared_image": "x", "config": {}, "phases": [self.phase(0), {"name": "steady", "secs": 5}]}
            p = os.path.join(d, "perf-candidate.json")
            with open(p, "w") as f:
                json.dump(res, f)
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                self.assertEqual(pd.main(["perf_diag.py", p, p]), 0)
            out = buf.getvalue()
            self.assertIn("(master measured)", out)
            self.assertIn("writers: no data", out)
            self.assertIn("**runner**: no data", out)
            self.assertIn("| io some | no data", out)
            self.assertIn("side by side", out)


if __name__ == "__main__":
    unittest.main()
