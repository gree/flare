"""Declared failure domains (design copy placement 2.1): cluster.zoneSpread and
cluster.hostnameSpread render BOTH the pods' topologySpreadConstraints and the
FlareCluster's spec.placement.failureDomains from one helper; an invalid value
fails the render; cluster.minDomains (D3) is off by default and hard only."""
import itertools
import pathlib
import shutil
import subprocess
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
BASE = ["cluster.enabled=true", "cluster.name=pl", "clusterName=pl", "namespace=pl"]
HOST = "kubernetes.io/hostname"
ZONE = "topology.kubernetes.io/zone"
MODES = {"": "off", "soft": "soft", "hard": "hard"}
WHEN = {"soft": "ScheduleAnyway", "hard": "DoNotSchedule"}


@unittest.skipUnless(shutil.which("helm"), "helm is required")
class PlacementDomainsTest(unittest.TestCase):
    def render(self, *settings, check=True):
        args = ["helm", "template", "pl", str(ROOT / "helm/flare-operator")]
        for s in BASE + list(settings):
            args.extend(["--set-string", s] if s.startswith("cluster.zoneSpread") or s.startswith("cluster.hostnameSpread") else ["--set", s])
        proc = subprocess.run(args, text=True, capture_output=True)
        if check and proc.returncode != 0:
            self.fail(proc.stderr)
        return proc

    def docs(self, proc):
        return [d for d in yaml.safe_load_all(proc.stdout) if d]

    def parts(self, proc):
        docs = self.docs(proc)
        cr = next(d for d in docs if d["kind"] == "FlareCluster")
        sts = next(d for d in docs if d["kind"] == "StatefulSet" and d["metadata"]["name"] == "pl-nodes")
        return cr, sts["spec"]["template"]["spec"].get("topologySpreadConstraints", [])

    def test_matrix(self):
        for zone, host in itertools.product(MODES, MODES):
            with self.subTest(zone=zone, host=host):
                cr, tsc = self.parts(self.render(f"cluster.zoneSpread={zone}", f"cluster.hostnameSpread={host}"))
                declared = {d["key"]: d["mode"] for d in cr["spec"]["placement"]["failureDomains"]}
                self.assertEqual(declared, {HOST: MODES[host], ZONE: MODES[zone]})
                self.assertEqual(len(declared), 2)
                # a constraint exists iff the mode is not off, DoNotSchedule iff hard
                got = {c["topologyKey"]: c["whenUnsatisfiable"] for c in tsc}
                want = {k: WHEN[m] for k, m in declared.items() if m != "off"}
                self.assertEqual(got, want)

    def test_crd_mode_enum_is_strings(self):
        # An unquoted `off` in the CRD is YAML 1.1 boolean false, so the API server
        # rejected the rendered `mode: "off"` (CI 48992227351).
        docs = self.docs(self.render("crds.install=true"))
        crd = next(d for d in docs if d["kind"] == "CustomResourceDefinition" and d["spec"]["names"]["kind"] == "FlareCluster")
        for ver in crd["spec"]["versions"]:
            fd = ver["schema"]["openAPIV3Schema"]["properties"]["spec"]["properties"]["placement"]["properties"]["failureDomains"]
            self.assertEqual(fd["items"]["properties"]["mode"]["enum"], ["off", "soft", "hard"])

    def test_defaults_are_soft_soft(self):
        cr, tsc = self.parts(self.render())
        self.assertEqual(
            cr["spec"]["placement"]["failureDomains"],
            [{"key": HOST, "mode": "soft"}, {"key": ZONE, "mode": "soft"}],
        )
        # the order the template always had: zone, hostname
        self.assertEqual([c["topologyKey"] for c in tsc], [ZONE, HOST])

    def test_invalid_value_fails_the_render(self):
        for key in ("zoneSpread", "hostnameSpread"):
            for bad in ("Hard", "none", "true", "enforce"):
                with self.subTest(key=key, bad=bad):
                    proc = self.render(f"cluster.{key}={bad}", check=False)
                    self.assertNotEqual(proc.returncode, 0)
                    self.assertIn(f"cluster.{key}", proc.stderr)

    def test_min_domains_default_off(self):
        _, tsc = self.parts(self.render("cluster.hostnameSpread=hard"))
        self.assertTrue(all("minDomains" not in c for c in tsc))

    def test_min_domains_with_hard(self):
        _, tsc = self.parts(self.render("cluster.hostnameSpread=hard", "cluster.minDomains=3"))
        host = next(c for c in tsc if c["topologyKey"] == HOST)
        self.assertEqual(host["minDomains"], 3)
        self.assertEqual(host["whenUnsatisfiable"], "DoNotSchedule")
        zone = next(c for c in tsc if c["topologyKey"] == ZONE)
        self.assertNotIn("minDomains", zone)

    def test_min_domains_with_soft_or_off_fails(self):
        for host in ("soft", ""):
            with self.subTest(host=host):
                proc = self.render(f"cluster.hostnameSpread={host}", "cluster.minDomains=3", check=False)
                self.assertNotEqual(proc.returncode, 0)
                self.assertIn("minDomains", proc.stderr)

    def test_min_domains_must_be_positive(self):
        proc = self.render("cluster.hostnameSpread=hard", "cluster.minDomains=-1", check=False)
        self.assertNotEqual(proc.returncode, 0)


if __name__ == "__main__":
    unittest.main()
