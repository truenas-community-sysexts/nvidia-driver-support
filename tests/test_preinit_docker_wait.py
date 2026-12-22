"""The PREINIT script makes Docker wait for the PREINIT entries, with a cap.

The block between the BEGIN/END docker-wait markers is the same in every
sysext repo. These tests run it with its paths moved to a temp directory.
"""
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = next((ROOT / "scripts").glob("*preinit*.sh"))
TEXT = SCRIPT.read_text()
BLOCK = re.search(r"^# BEGIN docker-wait.*?^# END docker-wait$", TEXT, re.S | re.M).group(0)


class DockerWait(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.conf = self.tmp / "run/docker.service.d/10-wait-for-preinit.conf"
        self.stub("systemctl", 'echo "$*" >> "%s/calls"' % self.tmp)

    def stub(self, name, body):
        p = self.bin / name
        p.write_text("#!/bin/sh\n%s\n" % body)
        p.chmod(0o755)

    def run_block(self):
        block = BLOCK.replace("/run/systemd/system", str(self.tmp / "run"))
        env = dict(os.environ, PATH="%s:%s" % (self.bin, os.environ["PATH"]))
        return subprocess.run(
            ["bash", "-c", 'set -euo pipefail\nlog() { echo "$*"; }\n%s\nhold_docker_for_preinit\necho reached' % block],
            env=env, capture_output=True, text=True, timeout=20)

    def calls(self):
        f = self.tmp / "calls"
        return f.read_text().splitlines() if f.exists() else []

    def test_writes_the_drop_in_and_reloads_once(self):
        for _ in range(2):  # a second sysext's PREINIT finds it in place
            r = self.run_block()
            self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "reached\n", ""))
        self.assertEqual(self.calls(), ["daemon-reload"])
        lines = [l for l in self.conf.read_text().splitlines() if l and not l.startswith("#")]
        self.assertEqual(lines[0], "[Service]")
        self.assertEqual(len(lines), 2)
        self.assertEqual(os.listdir(self.conf.parent), [self.conf.name])

    def test_docker_always_starts_in_the_end(self):
        self.run_block()
        line = self.conf.read_text().splitlines()[-1]
        # "-": a wait that times out or fails does not stop docker.service.
        self.assertTrue(line.startswith("ExecStartPre=-/usr/bin/timeout 60 /bin/sh -c '"), line)
        # An ordering or a requirement on the unit would have no time limit.
        self.assertNotRegex(self.conf.read_text(), r"(?m)^(After|Requires|Wants|BindsTo)=")

    def test_a_failed_write_does_not_stop_the_script(self):
        (self.tmp / "run").write_text("a file, so mkdir fails")
        r = self.run_block()
        self.assertEqual(r.returncode, 0)
        self.assertIn("WARNING", r.stdout)
        self.assertTrue(r.stdout.endswith("reached\n"))

    @unittest.skipUnless(shutil.which("timeout"), "needs coreutils timeout")
    def test_the_wait_ends_with_preinit_or_at_the_cap(self):
        self.run_block()
        cmd = self.conf.read_text().splitlines()[-1].split("=-", 1)[1]
        cmd = cmd.replace("$$", "$").replace("/usr/bin/timeout 60", "timeout 1")
        env = dict(os.environ, PATH="%s:%s" % (self.bin, os.environ["PATH"]))
        for state, rc in (("active", 0), ("failed", 0), ("inactive", 0), ("activating", 124)):
            with self.subTest(state=state):
                self.stub("systemctl", "echo %s" % state)
                self.assertEqual(subprocess.run(["bash", "-c", cmd], env=env, timeout=10).returncode, rc)

    def test_called_before_the_sysexts_are_touched(self):
        code = "\n".join(l for l in TEXT.split("# END docker-wait", 1)[1].splitlines()
                         if not l.lstrip().startswith("#"))
        call = re.search(r"^\s*hold_docker_for_preinit$", code, re.M)
        self.assertIsNotNone(call)
        touch = re.search(r"^\s*(if ! )?systemd-sysext (refresh|merge|unmerge)", code, re.M)
        self.assertLess(call.start(), touch.start())


if __name__ == "__main__":
    unittest.main()
