"""The automatic placement rebalance's caps (design copy placement 8.6): the
operator Deployment gets one FLARE_PLACEMENT_REBALANCE_* variable per
`placement.*` value, with the conservative defaults, and an override reaches the
variable; the CRD declares status.placementPlan."""
import pathlib
import shutil
import subprocess
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]

DEFAULTS = {
    "FLARE_PLACEMENT_REBALANCE_MIN_COPIES": "2",
    "FLARE_PLACEMENT_REBALANCE_MAX_MOVES": "8",
    "FLARE_PLACEMENT_REBALANCE_STABLE_PASSES": "5",
    "FLARE_PLACEMENT_REBALANCE_STABLE_SECONDS": "300",
    "FLARE_PLACEMENT_REBALANCE_NOTICE_SECONDS": "300",
    "FLARE_PLACEMENT_REBALANCE_COOLDOWN_SECONDS": "600",
    "FLARE_PLACEMENT_REBALANCE_MOVE_TIMEOUT_SECONDS": "1800",
    "FLARE_PLACEMENT_REBALANCE_HALT_BACKOFF_SECONDS": "3600",
    "FLARE_PLACEMENT_REBALANCE_MAX_DISCARDS": "3",
    "FLARE_PLACEMENT_REBALANCE_RESOLVE_BOUND_SECONDS": "1800",
}


@unittest.skipUnless(shutil.which("helm"), "helm is required")
class PlacementRebalanceTest(unittest.TestCase):
    def render(self, *settings):
        args = ["helm", "template", "pl", str(ROOT / "helm/flare-operator")]
        for s in settings:
            args.extend(["--set", s])
        proc = subprocess.run(args, text=True, capture_output=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return [d for d in yaml.safe_load_all(proc.stdout) if d]

    def env(self, *settings):
        dep = next(d for d in self.render(*settings)
                   if d["kind"] == "Deployment" and "operator" in d["metadata"]["name"])
        c = dep["spec"]["template"]["spec"]["containers"][0]
        return {e["name"]: e.get("value") for e in c["env"]}

    def test_defaults(self):
        env = self.env()
        for k, v in DEFAULTS.items():
            self.assertEqual(env.get(k), v, k)

    def test_override_reaches_the_variable(self):
        env = self.env("placement.maxMoves=3", "placement.cooldownSeconds=60",
                       "placement.resolveBoundSeconds=900", "placement.rebalanceMinCopies=3")
        self.assertEqual(env["FLARE_PLACEMENT_REBALANCE_MAX_MOVES"], "3")
        self.assertEqual(env["FLARE_PLACEMENT_REBALANCE_COOLDOWN_SECONDS"], "60")
        self.assertEqual(env["FLARE_PLACEMENT_REBALANCE_RESOLVE_BOUND_SECONDS"], "900")
        self.assertEqual(env["FLARE_PLACEMENT_REBALANCE_MIN_COPIES"], "3")
        self.assertEqual(env["FLARE_PLACEMENT_REBALANCE_NOTICE_SECONDS"], "300")

    def test_crd_declares_the_plan_status(self):
        crd = next(d for d in self.render()
                   if d["kind"] == "CustomResourceDefinition" and d["spec"]["names"]["kind"] == "FlareCluster")
        status = crd["spec"]["versions"][0]["schema"]["openAPIV3Schema"]["properties"]["status"]["properties"]
        self.assertIn("placementPlan", status)


if __name__ == "__main__":
    unittest.main()
