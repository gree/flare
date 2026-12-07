"""cluster.externalFollower reaches the FlareCluster spec.externalFollower,
is absent by default, a bad peer fails the render, and the alert rules render
next to it."""
import pathlib
import shutil
import subprocess
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
CHART = str(ROOT / "helm/flare-operator")

BASE = ["operator.enabled=true", "cluster.enabled=true"]


@unittest.skipUnless(shutil.which("helm"), "helm is required")
class ExternalFollowerCrTest(unittest.TestCase):
    def render(self, *settings, show="templates/flare-cluster.yaml"):
        args = ["helm", "template", "ef", CHART, "--show-only", show]
        for s in BASE + list(settings):
            args.extend(["--set", s])
        return subprocess.run(args, text=True, capture_output=True)

    def spec(self, *settings):
        proc = self.render(*settings)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        docs = [d for d in yaml.safe_load_all(proc.stdout) if d and d.get("kind") == "FlareCluster"]
        self.assertEqual(len(docs), 1)
        return docs[0]["spec"]

    def test_absent_by_default(self):
        self.assertNotIn("externalFollower", self.spec())

    def test_values_reach_the_spec(self):
        spec = self.spec(
            "cluster.externalFollower.peers={10.0.0.5,10.0.1.7}",
            "cluster.externalFollower.maxFollowers=2",
            "cluster.externalFollower.snapshotBwlimitKbps=51200",
        )
        self.assertEqual(spec["externalFollower"], {
            "peers": ["10.0.0.5", "10.0.1.7"],
            "maxFollowers": 2,
            "snapshotBwlimitKbps": 51200,
        })

    def test_empty_peers_kept(self):
        # --set cannot express an empty list, so use a values file
        import tempfile
        with tempfile.NamedTemporaryFile("w", suffix=".yaml") as f:
            f.write("cluster:\n  externalFollower:\n    peers: []\n")
            f.flush()
            proc = subprocess.run(
                ["helm", "template", "ef", CHART, "--show-only", "templates/flare-cluster.yaml",
                 "--set", "operator.enabled=true", "--set", "cluster.enabled=true", "-f", f.name],
                text=True, capture_output=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        doc = next(d for d in yaml.safe_load_all(proc.stdout) if d and d.get("kind") == "FlareCluster")
        self.assertEqual(doc["spec"]["externalFollower"]["peers"], [])

    def test_bad_peer_fails_render(self):
        for bad in ["10.0.0.5:12121", "10.0.0.256", "host.example", "10.0.0.0/24", "::1"]:
            with self.subTest(peer=bad):
                proc = self.render(f"cluster.externalFollower.peers={{{bad}}}")
                self.assertNotEqual(proc.returncode, 0)
                self.assertIn("not an IPv4 address", proc.stderr)

    def test_renders_with_alert_rules(self):
        settings = [
            "cluster.externalFollower.peers={10.0.0.5}",
            "monitoring.prometheusRule.enabled=true",
            "monitoring.prometheusRule.externalFollower.enabled=true",
        ]
        self.assertEqual(self.render(*settings).returncode, 0)
        proc = self.render(*settings, show="templates/prometheusrule.yaml")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("FlareExternalFollowerLagging", proc.stdout)

    def test_crd_peers_unique_without_unique_items(self):
        # The API server refuses uniqueItems in a CRD schema (quadratic cost):
        # the whole CRD would fail to apply. Uniqueness is a set list type.
        proc = self.render(show="templates/crds.yaml")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertNotIn("uniqueItems", proc.stdout)
        crd = next(d for d in yaml.safe_load_all(proc.stdout)
                   if d and d.get("kind") == "CustomResourceDefinition"
                   and d["metadata"]["name"] == "flareclusters.flare.gree.net")
        peers = (crd["spec"]["versions"][0]["schema"]["openAPIV3Schema"]
                 ["properties"]["spec"]["properties"]["externalFollower"]["properties"]["peers"])
        self.assertEqual(peers.get("x-kubernetes-list-type"), "set")


if __name__ == "__main__":
    unittest.main()
