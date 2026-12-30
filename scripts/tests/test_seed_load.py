"""Unit tests of seed-load's section summarizer and report (no cluster)."""
import json
import os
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
            l["samples"] = [{"t": T0 + t, "pod": "m", "role": "master", "cpu_usec": c} for t, c in ((40, 0), (50, 5000000))]
            with open(os.path.join(d, "auto-external.leg.json"), "w") as f:
                json.dump(l, f)
            got = rep.report(d)[0]
            self.assertEqual(got["problems"], [])
            self.assertEqual(got["sections"][0]["resources"]["master CPU cores"], 0.5)
            self.assertIsNone(got["sections"][1]["load"]["p99_ms"])
            with open(os.path.join(d, "seed-load.md")) as f:
                self.assertIn("| external | auto | transfer |", f.read())


if __name__ == "__main__":
    unittest.main()
