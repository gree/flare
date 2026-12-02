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
        self.assertEqual(rules["FlareExternalFollowerLagging"]["for"], "10m")
        self.assertIn("> 300", rules["FlareExternalFollowerNoContact"]["expr"])
        self.assertIn("[10m]", rules["FlareExternalFollowerReseeded"]["expr"])
        # the existing rules are untouched
        self.assertIn("FlareMasterMissing", rules)

    def test_thresholds_from_values(self):
        rules = self.rules(
            "monitoring.prometheusRule.externalFollower.enabled=true",
            "monitoring.prometheusRule.externalFollower.lagLsn=7",
            "monitoring.prometheusRule.externalFollower.lagFor=3m",
            "monitoring.prometheusRule.externalFollower.noContactSeconds=60",
            "monitoring.prometheusRule.externalFollower.eventWindow=30m")
        self.assertIn("> 7", rules["FlareExternalFollowerLagging"]["expr"])
        self.assertEqual(rules["FlareExternalFollowerLagging"]["for"], "3m")
        self.assertIn("> 60", rules["FlareExternalFollowerNoContact"]["expr"])
        self.assertIn("[30m]", rules["FlareExternalFollowerRefused"]["expr"])


if __name__ == "__main__":
    unittest.main()
