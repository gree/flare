"""cluster.countGate / cluster.durableCount reach the FlareCluster spec (S1 of the
durable live-key count, docs/design-durable-key-count.md 5.7), are absent by
default, and a request to turn the count on without the gate's inputs fails the
render. The CRD carries the spec fields and status.countFloor, and every image
Dockerfile of the repo carries the count_cap label of the binary."""
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
CHART = str(ROOT / "helm/flare-operator")
D1 = "sha256:" + "a" * 64
D2 = "sha256:" + "b" * 64

GOOD = {
    "cluster": {
        "countGate": {
            "rollbackImage": "ghcr.io/gree/flare-node-rocksdb@" + D2,
            "images": [{"digest": D1, "cap": 1}, {"digest": D2, "cap": 1}],
            "consumers": [{"name": "wal-standby", "owner": "ops", "how": "replication stream", "cap": 1,
                           "evidence": "hello count_cap=1", "toleratesMerge": True}],
            "inventoryRev": 2,
            "inventoryAcceptedRev": 2,
        },
        "durableCount": {"enabled": True},
    }
}


def render(values, show="templates/flare-cluster.yaml"):
    with tempfile.NamedTemporaryFile("w", suffix=".yaml") as f:
        yaml.safe_dump(values, f)
        f.flush()
        return subprocess.run(
            ["helm", "template", "cg", CHART, "--show-only", show, "--set", "operator.enabled=true",
             "--set", "cluster.enabled=true", "-f", f.name],
            text=True, capture_output=True)


def with_(**gate):
    import copy
    v = copy.deepcopy(GOOD)
    for k, val in gate.items():
        if val is None:
            v["cluster"]["countGate"].pop(k, None)
        else:
            v["cluster"]["countGate"][k] = val
    return v


@unittest.skipUnless(shutil.which("helm"), "helm is required")
class CountGateChartTest(unittest.TestCase):
    def spec(self, values):
        proc = render(values)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        docs = [d for d in yaml.safe_load_all(proc.stdout) if d and d.get("kind") == "FlareCluster"]
        self.assertEqual(len(docs), 1)
        return docs[0]["spec"]

    def test_absent_by_default(self):
        spec = self.spec({})
        self.assertNotIn("countGate", spec)
        self.assertNotIn("durableCount", spec)

    def test_inputs_reach_the_spec(self):
        spec = self.spec(GOOD)
        self.assertEqual(spec["durableCount"], {"enabled": True})
        self.assertEqual(spec["countGate"]["rollbackImage"], GOOD["cluster"]["countGate"]["rollbackImage"])
        self.assertEqual(spec["countGate"]["images"], [{"digest": D1, "cap": 1}, {"digest": D2, "cap": 1}])
        self.assertEqual(spec["countGate"]["inventoryRev"], 2)

    def test_gate_inputs_without_a_request_are_fine(self):
        v = with_()
        del v["cluster"]["durableCount"]
        spec = self.spec(v)
        self.assertIn("countGate", spec)
        self.assertNotIn("durableCount", spec)

    def test_a_tag_is_not_a_digest(self):
        proc = render(with_(images=[{"digest": "v1.2.3", "cap": 1}]))
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("not a sha256 digest", proc.stderr)

    def test_request_without_rollback_image_fails(self):
        proc = render(with_(rollbackImage=None))
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("rollbackImage", proc.stderr)

    def test_request_without_digest_table_fails(self):
        proc = render(with_(images=None))
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("countGate.images", proc.stderr)

    def test_request_with_unaccepted_inventory_fails(self):
        for rev, accepted in ((2, 1), (0, 0), (2, None)):
            proc = render(with_(inventoryRev=rev, inventoryAcceptedRev=accepted))
            self.assertNotEqual(proc.returncode, 0, (rev, accepted))
            self.assertIn("inventory", proc.stderr)

    def test_request_without_the_block_fails(self):
        proc = render({"cluster": {"durableCount": {"enabled": True}}})
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("countGate", proc.stderr)

    def test_disabled_request_needs_nothing(self):
        spec = self.spec({"cluster": {"durableCount": {"enabled": False}}})
        self.assertEqual(spec["durableCount"], {"enabled": False})

    def test_crd_carries_the_spec_fields_and_the_status(self):
        proc = subprocess.run(["helm", "template", "cg", CHART, "--show-only", "templates/crds.yaml",
                               "--set", "crds.install=true"], text=True, capture_output=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        crd = next(d for d in yaml.safe_load_all(proc.stdout) if d and d["metadata"]["name"] == "flareclusters.flare.gree.net")
        schema = crd["spec"]["versions"][0]["schema"]["openAPIV3Schema"]["properties"]
        spec = schema["spec"]["properties"]
        self.assertIn("durableCount", spec)
        gate = spec["countGate"]["properties"]
        for k in ("rollbackImage", "images", "consumers", "inventoryRev", "inventoryAcceptedRev", "maxAgeSec"):
            self.assertIn(k, gate)
        self.assertEqual(gate["images"]["items"]["properties"]["digest"]["pattern"], "^sha256:[0-9a-f]{64}$")
        self.assertIn("countFloor", schema["status"]["properties"])


class ImageLabelTest(unittest.TestCase):
    """The label every image carries is the count_cap of THIS source tree."""

    def cap(self):
        text = (ROOT / "src/lib/count_cap.h").read_text()
        return re.search(r"kCountCap\s*=\s*(\d+);", text).group(1)

    def test_every_shipped_dockerfile_carries_the_label(self):
        cap = self.cap()
        shipped = ["Dockerfile.backup", "Dockerfile.flare-node", "Dockerfile.flare-node-rocksdb",
                   "Dockerfile.flare-standby-jammy", "Dockerfile.tools", "Dockerfile.operator",
                   "Dockerfile.operator.ci"]
        for name in shipped:
            text = (ROOT / name).read_text()
            labels = re.findall(r'^LABEL flare\.io/count-cap="(\d+)"$', text, re.M)
            self.assertEqual(labels, [cap], name)
            # in the FINAL stage (after the last FROM)
            self.assertGreater(text.index("LABEL flare.io/count-cap"), text.rindex("\nFROM "), name)

    def test_the_label_name_is_the_one_the_node_reports(self):
        text = (ROOT / "src/lib/count_cap.h").read_text()
        self.assertIn('kCountCapLabel = "flare.io/count-cap"', text)


if __name__ == "__main__":
    unittest.main()
