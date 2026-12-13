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


class ForgedMarker(unittest.TestCase):
    """A marker that is not this harness's marker for this directory never makes a directory deletable,
    through either path (--work and --keep-base), and the directory is left as it was."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = os.path.realpath(self.tmp.name)

    def tearDown(self):
        for dirpath, dirnames, _ in os.walk(self.root):
            for d in dirnames:
                os.chmod(os.path.join(dirpath, d), 0o755)
        self.tmp.cleanup()

    def victim(self, name):
        d = os.path.join(self.root, name)
        os.makedirs(d)
        with open(os.path.join(d, "data"), "w") as f:
            f.write("keep me")
        return d

    def forge_any_content(self, d):
        with open(os.path.join(d, h.SENTINEL), "w") as f:
            f.write("anything\n")

    def forge_other_path(self, d):
        # a genuine marker made for another directory (e.g. copied with cp -a)
        with open(os.path.join(d, h.SENTINEL), "w") as f:
            f.write(h.marker_text(os.path.join(self.root, "elsewhere")))

    def forge_longer(self, d):
        with open(os.path.join(d, h.SENTINEL), "w") as f:
            f.write(h.marker_text(d) + "x")

    def forge_symlink(self, d):
        real = os.path.join(self.root, "real-marker")
        with open(real, "w") as f:
            f.write(h.marker_text(d))
        os.symlink(real, os.path.join(d, h.SENTINEL))

    def forge_directory(self, d):
        os.makedirs(os.path.join(d, h.SENTINEL))

    def forge_unreadable(self, d):
        m = os.path.join(d, h.SENTINEL)
        with open(m, "w") as f:
            f.write(h.marker_text(d))
        os.chmod(m, 0)

    FORGERIES = ("forge_any_content", "forge_other_path", "forge_longer", "forge_symlink",
                 "forge_directory", "forge_unreadable")

    def check(self, flag):
        for name in self.FORGERIES:
            with self.subTest(forgery=name, flag=flag):
                if name == "forge_unreadable" and os.geteuid() == 0:
                    continue  # root reads a mode-0 file
                d = self.victim("%s-%s" % (flag.strip("-"), name))
                getattr(self, name)(d)
                with self.assertRaises(h.UnsafeDirectory):
                    h.reset_owned_dir(d, flag)
                if flag == "--work":
                    r = run("--work", d, cwd=self.root)
                else:
                    r = run("--work", os.path.join(self.root, "w-" + name), "--keep-base", d, cwd=self.root)
                self.assertNotEqual(r.returncode, 0)
                self.assertIn("refusing to delete", r.stderr)
                self.assertTrue(os.path.isfile(os.path.join(d, "data")))

    def test_work_rejects_forged_markers(self):
        self.check("--work")

    def test_keep_base_rejects_forged_markers(self):
        self.check("--keep-base")

    def test_own_marker_is_accepted_and_rewritten(self):
        d = os.path.join(self.root, "own")
        h.reset_owned_dir(d, "--keep-base")
        with open(os.path.join(d, h.SENTINEL)) as f:
            self.assertEqual(f.read(), h.marker_text(d))
        with open(os.path.join(d, "x"), "w") as f:
            f.write("x")
        h.reset_owned_dir(d, "--keep-base")
        self.assertEqual(os.listdir(d), [h.SENTINEL])


class NoSideEffectBeforeChecks(unittest.TestCase):
    """A refused run deletes nothing: both paths and their overlap are checked before either is emptied,
    and a directory in use by another run (locked) is refused."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = os.path.realpath(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def owned_with_data(self, name):
        d = os.path.join(self.root, name)
        h.reset_owned_dir(d, "--work")
        with open(os.path.join(d, "result.csv"), "w") as f:
            f.write("an earlier run's data")
        return d

    def assert_kept(self, d):
        self.assertTrue(os.path.isfile(os.path.join(d, "result.csv")))

    def test_foreign_keep_base_leaves_owned_work_intact(self):
        w = self.owned_with_data("w")
        kb = os.path.join(self.root, "kb")
        os.makedirs(kb)
        with open(os.path.join(kb, "data"), "w") as f:
            f.write("keep me")
        r = run("--work", w, "--keep-base", kb, cwd=self.root)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("refusing to delete", r.stderr)
        self.assert_kept(w)
        self.assertTrue(os.path.isfile(os.path.join(kb, "data")))

    def test_overlap_leaves_owned_work_intact(self):
        w = self.owned_with_data("w")
        r = run("--work", w, "--keep-base", os.path.join(w, "kb"), cwd=self.root)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("overlap", r.stderr)
        self.assert_kept(w)

    def test_keep_base_as_parent_of_work_is_refused_and_kept(self):
        w = self.owned_with_data("w")
        open(os.path.join(self.root, h.SENTINEL), "w").close()
        r = run("--work", w, "--keep-base", self.root, cwd=self.root)
        self.assertNotEqual(r.returncode, 0)
        self.assert_kept(w)

    def test_symlinked_keep_base_leaves_owned_work_intact(self):
        w = self.owned_with_data("w")
        target = self.owned_with_data("target")
        link = os.path.join(self.root, "link")
        os.symlink(target, link)
        r = run("--work", w, "--keep-base", link, cwd=self.root)
        self.assertNotEqual(r.returncode, 0)
        self.assert_kept(w)
        self.assert_kept(target)

    def test_directory_in_use_is_refused_and_kept(self):
        w = self.owned_with_data("w")
        fd = h.lock_owned_dir(os.path.realpath(w), "--work")  # stands for a running harness
        try:
            r = run("--work", w, cwd=self.root)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("in use", r.stderr)
            self.assert_kept(w)
            r = run("--work", os.path.join(self.root, "other"), "--keep-base", w, cwd=self.root)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("in use", r.stderr)
            self.assert_kept(w)
        finally:
            os.close(fd)

    def test_lock_is_released_when_the_holder_ends(self):
        w = self.owned_with_data("w")
        h.reset_owned_dir(w, "--work")  # takes and releases the lock
        fd = h.lock_owned_dir(os.path.realpath(w), "--work")
        os.close(fd)
        self.assertEqual(h.reset_owned_dir(w, "--work"), os.path.realpath(w))


if __name__ == "__main__":
    unittest.main()
