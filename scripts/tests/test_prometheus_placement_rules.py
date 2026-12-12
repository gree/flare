"""The placement alerts of the chart's PrometheusRule (design copy placement 5,
8.8; D2, D4, D6): the exact expressions, and `promtool test rules` over the rows
of the design's table. The critical alert fires for a partition whose every copy
is on ONE value of a declared domain (hostname in any mode, a hard zone) that the
operator did not resolve, never for a partition with an unknown seat. The
promtool run needs promtool on PATH (the CI step installs it); without it only
the expression checks run."""
import json
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
P = "flare_operator_placement_"

LOST = (
    '( flare_operator_placement_unresolved{domain="node"} == 1 or '
    'flare_operator_placement_unresolved{domain!="node", mode="hard"} == 1 ) '
    "and on (cluster, partition, domain) flare_operator_placement_partition_distinct_domains < 2 "
    "and on (cluster, partition, domain) flare_operator_placement_partition_seats >= 2 "
    "and on (cluster, partition, domain) flare_operator_placement_partition_unknown_seats == 0"
)
UNKNOWN = (
    "flare_operator_placement_partition_unknown_seats > 1 or "
    "( flare_operator_placement_partition_unknown_seats > 0 and on (cluster, partition, domain) "
    "flare_operator_placement_partition_seats >= 1 )"
)


def norm(expr):
    return " ".join(expr.split())


def render_rules():
    proc = subprocess.run(
        ["helm", "template", "pl", str(ROOT / "helm/flare-operator"),
         "--set", "operator.enabled=true", "--set", "monitoring.prometheusRule.enabled=true"],
        text=True, capture_output=True)
    if proc.returncode != 0:
        raise RuntimeError(proc.stderr)
    for d in yaml.safe_load_all(proc.stdout):
        if d and d.get("kind") == "PrometheusRule":
            return {r["alert"]: r for g in d["spec"]["groups"] for r in g["rules"] if "alert" in r}
    raise RuntimeError("no PrometheusRule rendered")


def s(name, labels, values):
    lab = ",".join(f'{k}="{v}"' for k, v in labels.items())
    return {"series": f"{P}{name}{{{lab}}}", "values": values}


def part(p, seats=None, unknown=0, distinct=None, domain="node", cluster="c1"):
    """the three per-partition series of one partition (a series with no value is left out)"""
    out = []
    base = {"cluster": cluster, "partition": str(p), "domain": domain}
    if seats is not None:
        out.append(s("partition_seats", base, seats))
    if isinstance(unknown, int):
        unknown = f"{unknown}x40"
    out.append(s("partition_unknown_seats", base, unknown))
    if distinct is not None:
        out.append(s("partition_distinct_domains", base, distinct))
    return out


def unresolved(p, mode="soft", reason="NoValidPlacement", domain="node", values="1x30", cluster="c1"):
    return s("unresolved", {"cluster": cluster, "partition": str(p), "domain": domain,
                            "mode": mode, "reason": reason}, values)


def firing(p, mode="soft", reason="NoValidPlacement", domain="node", cluster="c1"):
    return {"severity": "critical", "cluster": cluster, "partition": str(p), "domain": domain,
            "mode": mode, "reason": reason}


# (name, input series, [(eval_time, alert, [expected label sets])])
CASES = [
    ("positive: 2 seats both on A, hostname soft (D4)",
     part(0, "2x30", 0, "1x30") + [unresolved(0, "soft")],
     [("4m", "FlarePlacementRedundancyLost", []), ("6m", "FlarePlacementRedundancyLost", [firing(0, "soft")])]),
    ("positive: 2 seats both on A, hostname hard",
     part(0, "2x30", 0, "1x30") + [unresolved(0, "hard")],
     [("6m", "FlarePlacementRedundancyLost", [firing(0, "hard")])]),
    ("positive: 3 seats all on A (replicas 2)",
     part(0, "3x30", 0, "1x30") + [unresolved(0, "soft", "LocalOptimum")],
     [("6m", "FlarePlacementRedundancyLost", [firing(0, "soft", "LocalOptimum")])]),
    ("positive: 3 seats on A for partition 0 while partition 1 is fine: only partition 0 fires",
     part(0, "3x30", 0, "1x30") + part(1, "3x30", 0, "3x30") + [unresolved(0, "soft")],
     [("6m", "FlarePlacementRedundancyLost", [firing(0, "soft")])]),
    ("positive: zone hard, every copy in one zone",
     part(0, "3x30", 0, "1x30", domain="zone") + [unresolved(0, "hard", "NoValidPlacement", "zone")],
     [("6m", "FlarePlacementRedundancyLost", [firing(0, "hard", "NoValidPlacement", "zone")])]),
    ("negative: zone soft never pages, even with every copy in one zone",
     part(0, "3x30", 0, "1x30", domain="zone") + [unresolved(0, "soft", "LocalOptimum", "zone")],
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("negative: single-copy partition on A (1 seat)",
     part(0, "1x30", 0, "1x30") + [unresolved(0, "soft")],
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("negative: empty partition (no seat series at all)",
     part(0, None, 0, None),
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("negative: single-copy partition on A and a healthy 3-copy partition (A, B, C)",
     part(0, "1x30", 0, "1x30") + part(1, "3x30", 0, "3x30") + [unresolved(1, "soft")],
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("negative: 3 seats on A, A, B (r = 2) is a warning class, not critical",
     part(0, "3x30", 0, "2x30") + [unresolved(0, "soft", "LocalOptimum")],
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("negative: 2 seats, A and a Pending pod (1 located, 1 unknown)",
     part(0, "1x30", 1, "1x30") + [unresolved(0, "soft")],
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("negative (D6): 3 seats, two located on A, one unlabelled: even with an unresolved series the critical is suppressed",
     part(0, "2x30", 1, "1x30") + [unresolved(0, "soft", "LocalOptimum")],
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("D6: the label arrives (unknown 1 -> 0 at 10m) and the seats resolve to A, A, A: fires after the for",
     part(0, "2x30", "1x9 0x21", "1x30") + [unresolved(0, "soft", "LocalOptimum", values="_x9 1x21")]
     + [s("partition_seats", {"cluster": "c1", "partition": "0", "domain": "node"}, "2x9 3x21")],
     [("12m", "FlarePlacementRedundancyLost", []), ("16m", "FlarePlacementRedundancyLost", [firing(0, "soft", "LocalOptimum")])]),
    ("D6: the label arrives and the seats resolve to A, A, B: never critical",
     part(0, "2x9 3x21", "1x9 0x21", "1x9 2x21") + [unresolved(0, "soft", "LocalOptimum", values="1x30")],
     [("20m", "FlarePlacementRedundancyLost", [])]),
    ("negative: one of 3 seats Down, the other two on A and B",
     part(0, "2x30", 0, "2x30"),
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("negative: raw violation, no unresolved series (a plan is running / not yet judged)",
     part(0, "2x30", 0, "1x30"),
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("negative: an unresolved series for a partition that is not a violation",
     part(0, "3x30", 0, "3x30") + [unresolved(0, "soft", "LocalOptimum")],
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("negative: the violation clears before the for elapses",
     part(0, "2x30", 0, "1x3 2x27") + [unresolved(0, "soft", values="1x3 _x27")],
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("D2: Halted (a move timed out), every copy on one node: fires, reason Halted",
     part(0, "2x30", 0, "1x30") + [unresolved(0, "soft", "Halted")],
     [("4m", "FlarePlacementRedundancyLost", []), ("6m", "FlarePlacementRedundancyLost", [firing(0, "soft", "Halted")])]),
    ("D2: BoundExceeded while the rebalance is paused, every copy on one node: fires",
     part(0, "2x30", 0, "1x30") + [unresolved(0, "soft", "BoundExceeded")],
     [("6m", "FlarePlacementRedundancyLost", [firing(0, "soft", "BoundExceeded")])]),
    ("D2: a violation under a running plan (no unresolved series for 8 minutes) does not page; it pages 5 minutes after the plan gave up",
     part(0, "2x30", 0, "1x30") + [unresolved(0, "soft", "LocalOptimum", values="_x8 1x22")],
     [("8m", "FlarePlacementRedundancyLost", []), ("12m", "FlarePlacementRedundancyLost", []),
      ("14m", "FlarePlacementRedundancyLost", [firing(0, "soft", "LocalOptimum")])]),
    ("D2: the plan fixed it (distinct 1 -> 2) before the for elapsed: nothing fires",
     part(0, "2x30", 0, "1x3 2x27") + [unresolved(0, "soft", "LocalOptimum", values="1x3 _x27")],
     [("10m", "FlarePlacementRedundancyLost", [])]),
    ("hostname off emits no series: nothing fires",
     [], [("10m", "FlarePlacementRedundancyLost", [])]),
]


def rb(state, values, cluster="c1"):
    return s("rebalance_state", {"cluster": cluster, "state": state}, values)


def rb_labels(cluster="c1"):
    return {"severity": "warning", "cluster": cluster, "state": "Unresolved"}


# the rebalance's own stop: a ticket after 30 minutes, never the page
REBALANCE_CASES = [
    ("RebalanceUnresolved: Unresolved for 30m fires the warning, and not the critical",
     [rb("Unresolved", "1x40"), rb("Idle", "0x40")],
     [("29m", "FlarePlacementRebalanceUnresolved", []), ("32m", "FlarePlacementRebalanceUnresolved", [rb_labels()]),
      ("32m", "FlarePlacementRedundancyLost", [])]),
    ("RebalanceUnresolved: Executing / Waiting / Paused / Planned never fire it",
     [rb("Executing", "1x40"), rb("Unresolved", "0x40")],
     [("35m", "FlarePlacementRebalanceUnresolved", [])]),
    ("RebalanceUnresolved: a stop that clears before 30m does not fire",
     [rb("Unresolved", "1x20 0x20")],
     [("35m", "FlarePlacementRebalanceUnresolved", [])]),
]


def unknown_labels(p, domain="node", cluster="c1"):
    return {"severity": "warning", "cluster": cluster, "partition": str(p), "domain": domain}


UNKNOWN_CASES = [
    ("RedundancyUnknown: 1 located + 1 unknown fires after 15m",
     part(0, "1x40", 1, "1x40"),
     [("14m", "FlarePlacementRedundancyUnknown", []), ("16m", "FlarePlacementRedundancyUnknown", [unknown_labels(0)])]),
    ("RedundancyUnknown: 2 located + 1 unknown fires (D6) and the critical does not",
     part(0, "2x40", 1, "1x40") + [unresolved(0, "soft", "LocalOptimum")],
     [("16m", "FlarePlacementRedundancyUnknown", [unknown_labels(0)]), ("16m", "FlarePlacementRedundancyLost", [])]),
    ("RedundancyUnknown: 2 unknown and nothing located fires (no seats series)",
     part(0, None, 2, None),
     [("16m", "FlarePlacementRedundancyUnknown", [unknown_labels(0)])]),
    ("RedundancyUnknown: one seat only, unknown (nothing else to compare): silent",
     part(0, None, 1, None),
     [("20m", "FlarePlacementRedundancyUnknown", [])]),
    ("RedundancyUnknown: clears when the label arrives",
     part(0, "2x40", "1x16 0x24", "1x40"),
     [("15m", "FlarePlacementRedundancyUnknown", [unknown_labels(0)]), ("20m", "FlarePlacementRedundancyUnknown", [])]),
    ("RedundancyUnknown: fully located partitions never raise it",
     part(0, "3x40", 0, "3x40"),
     [("20m", "FlarePlacementRedundancyUnknown", [])]),
    ("DomainUnknown: pods on nodes without the label fire after 15m",
     [s("domain_unknown_pods", {"cluster": "c1", "domain": "zone"}, "1x40")],
     [("14m", "FlarePlacementDomainUnknown", []),
      ("16m", "FlarePlacementDomainUnknown", [{"severity": "warning", "cluster": "c1", "domain": "zone"}])]),
    ("DomainUnknown: zero is silent",
     [s("domain_unknown_pods", {"cluster": "c1", "domain": "zone"}, "0x40")],
     [("20m", "FlarePlacementDomainUnknown", [])]),
    ("NotSpread: a hard domain's unresolved violation is a warning after 30m too",
     [unresolved(0, "hard", "NoValidPlacement", "zone", values="1x60")],
     [("29m", "FlarePlacementNotSpread", []),
      ("31m", "FlarePlacementNotSpread", [{"severity": "warning", "cluster": "c1"}])]),
    ("NotSpread: a soft unresolved series alone does not raise it",
     [unresolved(0, "soft", "LocalOptimum", "zone", values="1x60")],
     [("40m", "FlarePlacementNotSpread", [])]),
]


def expand(template, labels):
    return re.sub(r"\{\{\s*\$labels\.(\w+)\s*\}\}", lambda m: labels.get(m.group(1), ""), template)


@unittest.skipUnless(shutil.which("helm"), "helm is required")
class PlacementRulesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rules = render_rules()

    def test_exact_expressions(self):
        self.assertEqual(norm(self.rules["FlarePlacementRedundancyLost"]["expr"]), LOST)
        self.assertEqual(self.rules["FlarePlacementRedundancyLost"]["for"], "5m")
        self.assertEqual(self.rules["FlarePlacementRedundancyLost"]["labels"]["severity"], "critical")
        self.assertEqual(norm(self.rules["FlarePlacementRedundancyUnknown"]["expr"]), UNKNOWN)
        self.assertEqual(self.rules["FlarePlacementRedundancyUnknown"]["for"], "15m")
        self.assertEqual(self.rules["FlarePlacementRedundancyUnknown"]["labels"]["severity"], "warning")
        self.assertEqual(self.rules["FlarePlacementRebalanceUnresolved"]["for"], "30m")
        self.assertEqual(self.rules["FlarePlacementRebalanceUnresolved"]["labels"]["severity"], "warning")
        self.assertEqual(self.rules["FlarePlacementDomainUnknown"]["for"], "15m")
        self.assertEqual(self.rules["FlarePlacementDomainUnknown"]["expr"].strip(),
                         "flare_operator_placement_domain_unknown_pods > 0")

    def test_critical_requires_no_unknown_seat_and_two_seats(self):
        e = norm(self.rules["FlarePlacementRedundancyLost"]["expr"])
        self.assertIn("partition_unknown_seats == 0", e)
        self.assertIn("partition_seats >= 2", e)
        self.assertIn("partition_distinct_domains < 2", e)

    def test_hostname_pages_in_any_mode_and_zone_only_hard(self):
        e = norm(self.rules["FlarePlacementRedundancyLost"]["expr"])
        # node: no mode selector (D4); every other domain: mode="hard"
        self.assertIn('flare_operator_placement_unresolved{domain="node"} == 1', e)
        self.assertIn('flare_operator_placement_unresolved{domain!="node", mode="hard"} == 1', e)

    @unittest.skipUnless(shutil.which("promtool"), "promtool is required")
    def test_promtool_rows(self):
        wanted = {"FlarePlacementRedundancyLost", "FlarePlacementRedundancyUnknown",
                  "FlarePlacementDomainUnknown", "FlarePlacementNotSpread",
                  "FlarePlacementRebalanceUnresolved"}
        with tempfile.TemporaryDirectory() as tmp:
            tmp = pathlib.Path(tmp)
            group = {"groups": [{"name": "placement", "rules": [
                {k: v for k, v in self.rules[a].items()} for a in sorted(wanted)]}]}
            (tmp / "rules.yaml").write_text(yaml.safe_dump(group))
            tests = []
            for name, series, checks in CASES + UNKNOWN_CASES + REBALANCE_CASES:
                alert_tests = []
                for eval_time, alert, expected in checks:
                    exp = []
                    for labels in expected:
                        ann = {k: expand(v, labels) for k, v in self.rules[alert]["annotations"].items()}
                        exp.append({"exp_labels": labels, "exp_annotations": ann})
                    alert_tests.append({"eval_time": eval_time, "alertname": alert, "exp_alerts": exp})
                tests.append({"interval": "1m", "name": name,
                              "input_series": series, "alert_rule_test": alert_tests})
            (tmp / "tests.yaml").write_text(yaml.safe_dump(
                {"rule_files": ["rules.yaml"], "evaluation_interval": "1m", "tests": tests}))
            proc = subprocess.run(["promtool", "test", "rules", str(tmp / "tests.yaml")],
                                  text=True, capture_output=True, cwd=tmp)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)


if __name__ == "__main__":
    unittest.main()
