"""deploy/backup-scripts: flare-backup-run retries refused/timed-out connections
(bounded, protocol errors fail at once); flare-wal-upload does not ask for a base
while a backup Job is active. Stubs stand in for nc, kubectl, aws and ncat."""

import os
import shutil
import subprocess
import tempfile
import unittest

DIR = os.path.join(os.path.dirname(__file__), "..", "..", "deploy", "backup-scripts")
RUN = os.path.join(DIR, "flare-backup-run")
UPLOAD = os.path.join(DIR, "flare-wal-upload")

NODE = "NODE flare-0.x 12121 0 0 0\r\n"

# nc stub: the first $NC_FAILS calls (counted in $STUBDIR/n) exit 1 as a refused
# connection does; then it answers per request line.
NC = """#!/bin/sh
n=$(cat "$STUBDIR/n" 2>/dev/null || echo 0); n=$((n + 1)); echo $n > "$STUBDIR/n"
cat > "$STUBDIR/line"
[ "$n" -le "${NC_FAILS:-0}" ] && { echo "Ncat: Connection refused." >&2; exit 1; }
case "$(cat "$STUBDIR/line")" in
  node*) printf 'NODE flare-0.x 12121 0 0 0\\r\\nEND\\r\\n' ;;
  backup*) echo "${BACKUP_REPLY:-OK}" ;;
esac
"""


class Base(unittest.TestCase):
    def setUp(self):
        self.t = tempfile.mkdtemp()
        self.bin = os.path.join(self.t, "bin")
        os.makedirs(self.bin)
        self.env = dict(os.environ, STUBDIR=self.t, PATH=self.bin + ":" + os.environ["PATH"],
                        CLUSTER="c", NAMESPACE="ns", FLARE_PORT="1", OPERATOR_SVC="op",
                        OPERATOR_PORT="2", BUCKET="s3://b", BACKUP_ROLE="master")

    def tearDown(self):
        shutil.rmtree(self.t)

    def stub(self, name, body):
        p = os.path.join(self.bin, name)
        with open(p, "w") as f:
            f.write("#!/bin/sh\n" + body)
        os.chmod(p, 0o755)

    def count(self, name="n"):
        try:
            return int(open(os.path.join(self.t, name)).read())
        except OSError:
            return 0


class BackupRunRetry(Base):
    def setUp(self):
        super().setUp()
        with open(os.path.join(self.bin, "nc"), "w") as f:
            f.write(NC)
        os.chmod(os.path.join(self.bin, "nc"), 0o755)
        self.stub("sleep", 'echo "$1" >> "$STUBDIR/sleeps"')
        self.env["SLEEP"] = "sleep"
        self.stub("kubectl", "exit 1")
        self.stub("aws", "exit 1")

    def run_it(self, **kw):
        env = dict(self.env, **{k: str(v) for k, v in kw.items()})
        return subprocess.run(["sh", RUN], env=env, capture_output=True, text=True, timeout=30)

    def sleeps(self):
        try:
            return [int(x) for x in open(os.path.join(self.t, "sleeps")).read().split()]
        except OSError:
            return []

    def test_refused_then_connected(self):
        # the operator refuses twice, then answers; the checkpoint op is then
        # reached (and its protocol error fails the run, no more retries)
        r = self.run_it(NC_FAILS=2, BACKUP_REPLY="ERROR no")
        self.assertIn("checkpoint FAILED on flare-0", r.stdout)
        self.assertEqual(self.sleeps(), [1, 2])
        self.assertEqual(self.count(), 4)  # 2 refused + node sync + backup

    def test_protocol_error_is_not_retried(self):
        r = self.run_it(BACKUP_REPLY="ERROR busy")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.sleeps(), [])
        self.assertEqual(self.count(), 2)

    def test_bounded(self):
        r = self.run_it(NC_FAILS=1000)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("operator not reachable", r.stdout)
        self.assertEqual(sum(self.sleeps()), 60)
        self.assertEqual(self.sleeps(), [1, 2, 4, 8, 16, 29])


class WalUploadOverlap(Base):
    def run_it(self, jobs, secs=3, get_fails=False):
        self.stub("nc", f"cat >/dev/null; printf '{NODE.replace(chr(13), chr(92) + 'r').replace(chr(10), chr(92) + 'n')}'")
        self.stub("ncat", "sleep 30")
        self.stub("aws", "exit 1")
        self.stub("kubectl",
                  'case "$1" in get) [ -n "$GET_FAILS" ] && exit 1; printf "%s" "$JOBS";; create) echo "$*" >> "$STUBDIR/created";; esac')
        env = dict(self.env, JOBS=jobs, WAL_DIR=os.path.join(self.t, "wal"), INTERVAL="1",
                   REBASE_MIN_INTERVAL="600", BACKUP_CRONJOB="c-backup",
                   GET_FAILS="1" if get_fails else "")
        r = subprocess.run(["timeout", "-s", "TERM", str(secs), "sh", UPLOAD], env=env,
                           capture_output=True, text=True, timeout=30)
        return r

    def created(self):
        try:
            return open(os.path.join(self.t, "created")).read().splitlines()
        except OSError:
            return []

    def test_active_job_blocks_base_request(self):
        r = self.run_it("c-backup-29000000\n")
        self.assertEqual(self.created(), [])
        self.assertIn("backup job still running", r.stderr)
        # not stamped: the request is made as soon as the Job is gone
        self.assertFalse(os.path.exists(os.path.join(self.t, "wal", "rebase-at")))

    def test_requested_job_blocks_too(self):
        self.run_it("c-backup-wal-1796000000\n")
        self.assertEqual(self.created(), [])

    def test_unrelated_job_does_not_block(self):
        self.run_it("other-backup-1\n")
        self.assertEqual(len(self.created()), 1)

    def test_unlistable_jobs_do_not_ask(self):
        # fail closed: an unknown Job state must not start a second base run
        r = self.run_it("", get_fails=True)
        self.assertEqual(self.created(), [])
        self.assertIn("could not list backup jobs", r.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.t, "wal", "rebase-at")))

    def test_no_active_job_asks_once(self):
        self.run_it("")
        self.assertEqual(len(self.created()), 1)  # rate limited afterwards


if __name__ == "__main__":
    unittest.main()
