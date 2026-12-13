#!/usr/bin/env python3
"""Unit tests for the delete guard of rebuild_converge_local.py (both paths: --work and --keep-base).

  python3 test/experiments/test_rebuild_converge_local.py
"""
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, HERE)
import rebuild_converge_local as h  # noqa: E402

SCRIPT = os.path.join(HERE, "rebuild_converge_local.py")


def run(*args, cwd):
    # --bin is never used: the guard runs before anything starts (a refused run exits non-zero first)
    return subprocess.run([sys.executable, SCRIPT, "--bin", "/nonexistent", *args],
                          cwd=cwd, capture_output=True, text=True, timeout=60)


class ResetOwnedDir(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = os.path.realpath(self.tmp.name)
        self.cwd = os.path.join(self.root, "cwd")
        os.makedirs(self.cwd)
        self.old = os.getcwd()
        os.chdir(self.cwd)

    def tearDown(self):
        os.chdir(self.old)
        self.tmp.cleanup()

    def foreign(self, name):
        d = os.path.join(self.root, name)
        os.makedirs(os.path.join(d, "sub"))
        with open(os.path.join(d, "sub", "data"), "w") as f:
            f.write("keep me")
        return d

    def test_new_directory_is_made_and_marked(self):
        d = os.path.join(self.root, "new")
        self.assertEqual(h.reset_owned_dir(d, "--work"), d)
        self.assertEqual(os.listdir(d), [h.SENTINEL])

    def test_own_directory_is_emptied(self):
        d = os.path.join(self.root, "own")
        h.reset_owned_dir(d, "--work")
        with open(os.path.join(d, "old.log"), "w") as f:
            f.write("x")
        h.reset_owned_dir(d, "--work")
        self.assertEqual(os.listdir(d), [h.SENTINEL])

    def test_empty_directory_is_taken(self):
        d = os.path.join(self.root, "empty")
        os.makedirs(d)
        h.reset_owned_dir(d, "--keep-base")
        self.assertEqual(os.listdir(d), [h.SENTINEL])

    def test_foreign_directory_is_refused_and_kept(self):
        d = self.foreign("foreign")
        with self.assertRaises(h.UnsafeDirectory):
            h.reset_owned_dir(d, "--work")
        self.assertTrue(os.path.isfile(os.path.join(d, "sub", "data")))

    def test_symlink_is_refused_and_target_kept(self):
        d = self.foreign("target")
        link = os.path.join(self.root, "link")
        os.symlink(d, link)
        with self.assertRaises(h.UnsafeDirectory):
            h.reset_owned_dir(link, "--work")
        self.assertTrue(os.path.isfile(os.path.join(d, "sub", "data")))

    def test_symlinked_parent_resolves_to_the_real_directory(self):
        d = self.foreign("realparent")
        alias = os.path.join(self.root, "alias")
        os.symlink(d, alias)
        with self.assertRaises(h.UnsafeDirectory):
            h.reset_owned_dir(os.path.join(alias, "sub"), "--work")
        self.assertTrue(os.path.isfile(os.path.join(d, "sub", "data")))

    def test_file_is_refused(self):
        f = os.path.join(self.root, "file")
        open(f, "w").close()
        with self.assertRaises(h.UnsafeDirectory):
            h.reset_owned_dir(f, "--work")
        self.assertTrue(os.path.isfile(f))

    def test_ancestor_of_cwd_is_refused_even_when_marked(self):
        open(os.path.join(self.root, h.SENTINEL), "w").close()
        with self.assertRaises(h.UnsafeDirectory):
            h.reset_owned_dir(self.root, "--work")
        self.assertTrue(os.path.isdir(self.cwd))

    def test_root_and_home_are_refused(self):
        for p in ("/", os.path.expanduser("~")):
            with self.assertRaises(h.UnsafeDirectory):
                h.reset_owned_dir(p, "--work")


class CommandLine(unittest.TestCase):
    """Both delete paths through main(): a refused directory exits non-zero and is left as it was."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = os.path.realpath(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def foreign(self, name):
        d = os.path.join(self.root, name)
        os.makedirs(d)
        with open(os.path.join(d, "data"), "w") as f:
            f.write("keep me")
        return d

    def test_work_foreign_is_refused(self):
        d = self.foreign("w")
        r = run("--work", d, cwd=self.root)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("refusing to delete", r.stderr)
        self.assertTrue(os.path.isfile(os.path.join(d, "data")))

    def test_keep_base_foreign_is_refused_before_work_is_used(self):
        d = self.foreign("kb")
        w = os.path.join(self.root, "w")
        r = run("--work", w, "--keep-base", d, cwd=self.root)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("refusing to delete", r.stderr)
        self.assertTrue(os.path.isfile(os.path.join(d, "data")))

    def test_keep_base_overlapping_work_is_refused(self):
        w = os.path.join(self.root, "w")
        r = run("--work", w, "--keep-base", os.path.join(w, "kb"), cwd=self.root)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("overlap", r.stderr)


if __name__ == "__main__":
    unittest.main()
