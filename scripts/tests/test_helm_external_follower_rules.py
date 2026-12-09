"""The external WAL standby follower alerts render only when
monitoring.prometheusRule.externalFollower.enabled is set, and take their
thresholds from the values."""
import pathlib
import shutil
import subprocess
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]

BASE = [
    "operator.enabled=true",
    "monitoring.prometheusRule.enabled=true",
]

ALERTS = {
    "FlareExternalFollowerLagging",
    "FlareExternalFollowerNoContact",
    "FlareExternalFollowerNeverContacted",
    "FlareExternalFollowerReseeded",
    "FlareExternalFollowerLsnPurged",
    "FlareExternalFollowerRefused",
}


@unittest.skipUnless(shutil.which("helm"), "helm is required")
class ExternalFollowerRulesTest(unittest.TestCase):
    def rules(self, *settings):
        args = ["helm", "template", "ef", str(ROOT / "helm/flare-operator"),
                "--show-only", "templates/prometheusrule.yaml"]
        for setting in BASE + list(settings):
            args.extend(["--set", setting])
        proc = subprocess.run(args, text=True, capture_output=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        doc = yaml.safe_load(proc.stdout)
        return {r["alert"]: r for g in doc["spec"]["groups"] for r in g["rules"] if "alert" in r}

    def test_off_by_default(self):
        self.assertFalse(ALERTS & set(self.rules()))

    def test_enabled_renders_all_alerts(self):
        rules = self.rules("monitoring.prometheusRule.externalFollower.enabled=true")
        self.assertTrue(ALERTS <= set(rules))
        self.assertIn("flare_node_external_follower_lag_lsn > 100000", rules["FlareExternalFollowerLagging"]["expr"])
        self.assertIn("flare_node_external_follower_ever_contacted == 1", rules["FlareExternalFollowerLagging"]["expr"])
        self.assertEqual(rules["FlareExternalFollowerLagging"]["for"], "10m")
        self.assertIn("> 300", rules["FlareExternalFollowerNoContact"]["expr"])
        self.assertIn("[10m]", rules["FlareExternalFollowerReseeded"]["expr"])
        # a contacted peer that went quiet, and a configured peer never heard from
        no_contact = rules["FlareExternalFollowerNoContact"]["expr"]
        self.assertIn("flare_node_external_follower_ever_contacted == 1", no_contact)
        never = rules["FlareExternalFollowerNeverContacted"]
        self.assertIn("flare_node_external_follower_ever_contacted == 0", never["expr"])
        self.assertIn("flare_node_external_follower_last_contact_age_seconds > 600", never["expr"])
        self.assertEqual(never["for"], "5m")
        self.assertEqual(never["labels"]["severity"], "critical")
        # the existing rules are untouched
        self.assertIn("FlareMasterMissing", rules)

    def test_every_alert_is_limited_to_the_master(self):
        rules = self.rules("monitoring.prometheusRule.externalFollower.enabled=true")
        for name in ALERTS:
            expr = rules[name]["expr"]
            self.assertIn("and ignoring(partition, follower) flare_node_external_follower_master == 1", expr, name)
            # the master condition applies to the whole expression, not to its last operand
            self.assertTrue(expr.startswith("(") and ") and ignoring(" in expr, name)

    def test_retire_limit_alert_is_critical_and_not_limited_to_the_master(self):
        # the node that retires is the one that is no longer master: its series would be hidden by a master condition
        rules = self.rules("monitoring.prometheusRule.externalFollower.enabled=true")
        rule = rules["FlareExternalFollowerRetireLimit"]
        self.assertIn("flare_node_external_follower_retire_limit_exceeded_total[10m]", rule["expr"])
        self.assertNotIn("flare_node_external_follower_master", rule["expr"])
        self.assertEqual(rule["labels"]["severity"], "critical")
        self.assertNotIn("for", rule)
        rules = self.rules("monitoring.prometheusRule.externalFollower.enabled=true",
                           "monitoring.prometheusRule.externalFollower.eventWindow=30m")
        self.assertIn("[30m]", rules["FlareExternalFollowerRetireLimit"]["expr"])
        self.assertNotIn("FlareExternalFollowerRetireLimit", self.rules())

    def test_thresholds_from_values(self):
        rules = self.rules(
            "monitoring.prometheusRule.externalFollower.enabled=true",
            "monitoring.prometheusRule.externalFollower.lagLsn=7",
            "monitoring.prometheusRule.externalFollower.lagFor=3m",
            "monitoring.prometheusRule.externalFollower.noContactSeconds=60",
            "monitoring.prometheusRule.externalFollower.neverContactedSeconds=120",
            "monitoring.prometheusRule.externalFollower.neverContactedFor=2m",
            "monitoring.prometheusRule.externalFollower.eventWindow=30m")
        self.assertIn("> 120", rules["FlareExternalFollowerNeverContacted"]["expr"])
        self.assertEqual(rules["FlareExternalFollowerNeverContacted"]["for"], "2m")
        self.assertIn("> 7", rules["FlareExternalFollowerLagging"]["expr"])
        self.assertEqual(rules["FlareExternalFollowerLagging"]["for"], "3m")
        self.assertIn("> 60", rules["FlareExternalFollowerNoContact"]["expr"])
        self.assertIn("[30m]", rules["FlareExternalFollowerRefused"]["expr"])


if __name__ == "__main__":
    unittest.main()
