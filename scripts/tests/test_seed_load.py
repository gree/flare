"""Unit tests of seed-load's section summarizer and report (no cluster)."""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import seed_load_report as rep  # noqa: E402
import seed_load_summarize as summ  # noqa: E402

T0 = 1800000000


def line(t, text):
    return "%s.500000000Z 2026 NTC %s" % (time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)), text)


def leg(method, receiver_lines, attached=(0, 1)):
    return {"leg": method + "-external", "path": "external", "method": method, "receivers": ["standby"],
            "load_start": T0, "trigger": T0 + 330, "caught_up": T0 + 520,
            "master_before": "m", "master_after": "m", "attached_before": attached[0], "attached_after": attached[1],
            "lines": [{"src": "standby", "line": l} for l in receiver_lines], "samples": [], "loads": []}


AUTO = [line(T0 + 340, "partition 0: seed: master serves the concurrent WAL (checkpoint 1, 2 bytes)"),
        line(T0 + 340, "snapshot bootstrap: receiving 3 files (seq=1, source master_id=x)"),
        line(T0 + 500, "snapshot received into [/d]: 2 bytes, checkpoint sequence 1"),
        line(T0 + 510, "partition 0: the spool is replayed: cursor 5; the follower takes over")]
OFF = [line(T0 + 340, "partition 0: seed: seed_concurrent_wal = off: the classic serial seed"),
       line(T0 + 340, "snapshot bootstrap: receiving 3 files (seq=1, source master_id=x)"),
       line(T0 + 500, "snapshot received into [/d]: 2 bytes, checkpoint sequence 1")]


class Report(unittest.TestCase):
    def test_bounds(self):
        b = rep.bounds(leg("auto", AUTO))
        self.assertEqual(b, [T0 + 30, T0 + 330, T0 + 340.5, T0 + 500.5, T0 + 520, T0 + 820])

    def test_earlier_lines_are_not_the_seed(self):
        old = [line(T0 + 10, "snapshot bootstrap: receiving 1 files")]
        self.assertEqual(rep.bounds(leg("auto", old + AUTO))[2], T0 + 340.5)

    def test_auto_and_off_are_measurements(self):
        self.assertEqual(rep.problems(leg("auto", AUTO)), [])
        self.assertEqual(rep.problems(leg("off", OFF, attached=(0, 0))), [])

    def test_serial_fallback_is_not_counted(self):
        fell = AUTO + [line(T0 + 341, "partition 0: seed: the source's serve ended: back to the classic serial seed")]
        self.assertTrue(any("serial fallback" in p for p in rep.problems(leg("auto", fell))))
        self.assertTrue(any("concurrent WAL" in p for p in rep.problems(leg("auto", OFF, attached=(0, 0)))))
        self.assertTrue(rep.problems(leg("off", AUTO)))

    def test_short_transfer_and_missing_event(self):
        short = AUTO[:2] + [line(T0 + 350, "snapshot received into [/d]")] + AUTO[3:]
        self.assertTrue(any("< 60 s" in p for p in rep.problems(leg("auto", short))))
        self.assertEqual(rep.problems(leg("auto", AUTO[:2])), ["standby: no transfer end line"])


def counters(t, pod, role):
    """One counter sample: every cumulative counter grows by a fixed step per second."""
    s = {"t": t, "pod": pod, "role": role, "working_set_b": 100 * 1048576}
    for r in rep.RESOURCES:
        if r[2] is rep.rate and r[1] == role:
            s[r[3]] = (t - T0) * 1000
    return s


def sampled(l, step=1.0, drop=lambda t, pod: False):
    """`l` with counter samples of the master, a writer and the runner every `step` s over the whole leg."""
    l["samples"] = []
    t = T0 + 0.25
    while t < T0 + 830:
        for pod, role in (("m", "master"), ("w", "writer"), ("runner", "runner")):
            if not drop(t, pod):
                l["samples"].append(counters(t, pod, role))
        t += step
    return l


def loads():
    """One writer pod's partial of every section: not rejected."""
    return [[{"load": "x", "workers": 1, "sets": 1, "gets": 0, "hits": 0, "misses": 0, "span_s": 10.0, "total": 1, "errors": 0, "error_kinds": {}, "first_error_wall_us": None,
              "last_error_wall_us": None, "hist": {}, "max_ms": 1.0, "over_100ms": 0, "over_2s": 0, "slowest": []}
             for _ in rep.SECTIONS]]


def short_catchup():
    """A catch-up of 11.5 s: [T0 + 500.5, T0 + 512]."""
    l = leg("off", OFF, attached=(0, 0))
    l["caught_up"] = T0 + 512
    return l


class Resources(unittest.TestCase):
    def test_short_catchup_is_measured_with_one_second_samples(self):
        got = rep.evaluate(sampled(short_catchup()))
        self.assertEqual(got["unmeasured"], [])
        self.assertAlmostEqual(got["sections"][3]["resources"]["master CPU cores"], 0.001)

    def test_coarse_samples_do_not_measure_a_short_catchup(self):
        got = rep.evaluate(sampled(short_catchup(), step=10))
        self.assertTrue(any(u.startswith("catchup: master CPU cores") for u in got["unmeasured"]), got["unmeasured"])
        self.assertIsNone(got["sections"][3]["resources"]["master CPU cores"])

    def test_dropped_samples_are_reported(self):
        lost = lambda t, pod: pod == "m" and T0 + 500 < t < T0 + 512
        got = rep.evaluate(sampled(short_catchup(), drop=lost))
        self.assertTrue(any(u.startswith("catchup:") and "master io stall" in u for u in got["unmeasured"]))
        self.assertFalse(any("node disk" in u for u in got["unmeasured"]))
        self.assertIsNone(got["sections"][3]["resources"]["master working set max MB"])

    def test_samples_that_stop_inside_a_section_do_not_measure_it(self):
        got = rep.evaluate(sampled(short_catchup(), drop=lambda t, pod: pod == "runner" and t > T0 + 700))
        self.assertTrue(any(u.startswith("after: node disk read MB/s") for u in got["unmeasured"]))

    def test_one_missing_writer_pod_is_not_a_partial_sum(self):
        l = sampled(short_catchup())
        l["samples"].append(counters(T0 + 40, "w2", "writer"))
        self.assertTrue(any("writers throttled" in u for u in rep.evaluate(l)["unmeasured"]))

    def test_sub_second_prepare_does_not_fail_the_leg(self):
        # trigger T0 + 330, transfer start T0 + 330.4: no sample pair inside prepare
        l = sampled(leg("off", [OFF[0], line(T0 + 330, OFF[1].split(" NTC ")[1]), OFF[2]], attached=(0, 0)), step=2)
        got = rep.evaluate(l)
        self.assertLess(got["sections"][1]["secs"], 1)
        self.assertIsNone(got["sections"][1]["resources"]["master CPU cores"])
        self.assertEqual(got["unmeasured"], [])

    def test_unmeasured_leg_is_listed_and_is_no_baseline(self):
        with tempfile.TemporaryDirectory() as d:
            for method, lines, att, step in (("off", OFF, (0, 0), 10), ("auto", AUTO, (0, 1), 1)):
                l = sampled(leg(method, lines, attached=att), step=step)
                l["caught_up"] = T0 + 512
                l["loads"] = loads()
                with open(os.path.join(d, method + "-external.leg.json"), "w") as f:
                    json.dump(l, f)
            rep.report(d)
            with open(os.path.join(d, "seed-load.md")) as f:
                md = f.read()
            self.assertIn("未計測", md)
            self.assertIn("off (incomplete)", md)
            self.assertNotIn("| x", md)


class Format(unittest.TestCase):
    def test_small_stall_is_not_zero(self):
        l = sampled(short_catchup())
        l["loads"] = loads()
        got = rep.evaluate(l)
        for s in got["sections"]:
            s["resources"]["master io stall ms/s"] = 0.01 if s["name"] == "transfer" else 0.0
            s["resources"]["master pin max s"] = 0.0
        got["sections"][0]["resources"]["master io stall ms/s"] = 12.3456
        row = [l for l in rep.markdown([got]).splitlines() if l.startswith("| master io stall ms/s")][0]
        self.assertEqual([c.strip() for c in row.split("|")[2:-1]], ["12.3", "0", "0.010", "0", "0"])

    def test_stall_is_in_ms_per_s(self):
        l = sampled(short_catchup())
        for s in l["samples"]:
            if s["role"] == "master":
                s["io_some_us"] = (s["t"] - T0) * 20000  # 20 ms of stall per second
        got = rep.evaluate(l)
        self.assertAlmostEqual(got["sections"][2]["resources"]["master io stall ms/s"], 20.0)

    def test_pin_is_explained(self):
        md = rep.markdown([])
        self.assertIn("serve pin の観測値", md)
        self.assertIn("0 は「pin が無い」ことを示さない", md)


class Counters(unittest.TestCase):
    @unittest.skipUnless(shutil.which("awk") and os.path.exists("/proc/diskstats"), "needs awk and /proc")
    def test_the_sampler_keeps_the_wall_clock_with_a_date_without_nanoseconds(self):
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "seed_load_counters.sh")
        with tempfile.TemporaryDirectory() as d:
            fake = os.path.join(d, "date")                   # busybox prints no %N
            with open(fake, "w") as f:
                f.write("#!/bin/sh\nexec %s +%%s\n" % shutil.which("date"))
            os.chmod(fake, 0o755)
            stop = os.path.join(d, "stop")
            p = subprocess.Popen(["sh", script, "", "", stop], stdout=subprocess.PIPE, text=True,
                                 env=dict(os.environ, PATH=d + os.pathsep + os.environ["PATH"]))
            time.sleep(1.6)
            open(stop, "w").close()
            rows = [json.loads(l) for l in p.communicate(timeout=10)[0].splitlines()]
        self.assertGreaterEqual(len(rows), 2)
        self.assertLess(abs(rows[-1]["t"] - time.time()), 5)
        self.assertTrue(0.3 < rows[1]["t"] - rows[0]["t"] < 1.5, rows)

    @unittest.skipUnless(shutil.which("awk") and os.path.exists("/proc/diskstats"), "needs awk and /proc")
    def test_the_sampler_prints_a_line_per_sample_until_stopped(self):
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "seed_load_counters.sh")
        with tempfile.TemporaryDirectory() as d:
            for name, text in (("cpu.stat", "usage_usec 12\nnr_throttled 0\nthrottled_usec 3\n"),
                               ("memory.current", "1000\n"), ("memory.stat", "inactive_file 400\n"),
                               ("io.pressure", "some avg10=0.00 total=7\nfull avg10=0.00 total=5\n"),
                               ("io.stat", "8:0 rbytes=10 wbytes=20\n8:16 rbytes=1 wbytes=2\n")):
                with open(os.path.join(d, name), "w") as f:
                    f.write(text)
            stop = os.path.join(d, "stop")
            p = subprocess.Popen(["sh", script, "1", "/x", stop], stdout=subprocess.PIPE, text=True,
                                 env=dict(os.environ, SEED_LOAD_CGROUP=d))
            time.sleep(1.6)
            open(stop, "w").close()
            rows = [json.loads(l) for l in p.communicate(timeout=10)[0].splitlines()]
        self.assertGreaterEqual(len(rows), 2)
        got = rows[0]
        self.assertEqual([got[k] for k in ("cpu_usec", "throttled_usec", "working_set_b", "io_some_us", "io_full_us",
                                           "cg_rbytes", "cg_wbytes")], [12, 3, 600, 7, 5, 11, 22])
        self.assertIsNone(got["mem_some_us"])     # a flared never gets the machine's figure
        self.assertGreater(rows[-1]["sampler_usec"], 0)
        self.assertLess(abs(got["t"] - time.time()), 30)
        for r in rep.RESOURCES:
            if r[2] is not rep.gauge:
                self.assertIn(r[3], got)


class Summarize(unittest.TestCase):
    def test_sections_merge_and_report(self):
        with tempfile.TemporaryDirectory() as d:
            recs = [(T0 + 40, 1000, "STORED"), (T0 + 400, 2500000, "TIMEOUT"), (T0 + 600, 3000, "HIT")]
            with open(os.path.join(d, "lw-x-p0-0.log"), "w") as f:
                f.write("START %d 0\n" % (T0 * 1000000))
                for n, (t, us, reply) in enumerate(recs, 1):
                    f.write("0 %d k v %s %d %d ip 0 %d 0 0 1\n" % (n, reply, t * 1000000, t * 1000000 + us, us))
                f.write("END 3 %d 0\n" % ((T0 + 900) * 1000000))
            l = leg("auto", AUTO)
            parts = summ.summarize("x-p0", d, [int(x * 1e6) for x in rep.bounds(l)])
            self.assertEqual([p["total"] for p in parts], [1, 0, 1, 0, 1])
            self.assertEqual(parts[2]["over_2s"], 1)
            self.assertEqual(parts[2]["error_kinds"], {"TIMEOUT": 1})
            l["loads"] = [parts]
            l["counters"] = [{"t": T0 + t, "pod": "m", "role": "master", "cpu_usec": t * 500000} for t in range(31, 330)]
            with open(os.path.join(d, "auto-external.leg.json"), "w") as f:
                json.dump(l, f)
            got = rep.report(d)[0]
            self.assertEqual(got["problems"], [])
            self.assertTrue(got["unmeasured"])
            self.assertEqual(got["sections"][0]["resources"]["master CPU cores"], 0.5)
            self.assertIsNone(got["sections"][1]["load"]["p99_ms"])
            with open(os.path.join(d, "seed-load.md")) as f:
                self.assertIn("| external | auto (incomplete) | transfer |", f.read())


if __name__ == "__main__":
    unittest.main()
