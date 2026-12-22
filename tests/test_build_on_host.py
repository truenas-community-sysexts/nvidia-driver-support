"""Run the host build wrapper with isolated Docker and systemctl stand-ins."""
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/build-on-host.sh'
SOURCE = SCRIPT.read_text()
DOCKER = r'''
import json, os, pathlib, subprocess, sys, time
root = pathlib.Path(os.environ['FIXTURE'])
args = sys.argv[1:]
mode = os.environ.get('MODE', '')
with (root / 'docker-calls').open('a') as f:
    f.write(json.dumps(args) + '\n')
if args[0] == 'info':
    sys.exit(0 if (root / 'running').exists() else 1)
if args[:2] == ['image', 'inspect']:
    sys.exit(1 if mode == 'pull' else 0)
if args[0] == 'pull':
    sys.exit(1)
assert args[0] == 'run', args
assert max(len(a.encode()) for a in args) < 2048
assert args[-2] == 'bash' and args[-1].startswith('/work/cache/build-inner.')
mounts = {}
for i, arg in enumerate(args):
    if arg == '-v':
        host, guest, *flags = args[i + 1].split(':')
        mounts[guest] = host
script = pathlib.Path(mounts['/work/cache']) / pathlib.Path(args[-1]).name
assert script.stat().st_mode & 0o777 == 0o700
content = script.read_text()
assert content not in os.environ.values()
subprocess.run(['bash', '-n', str(script)], check=True)
(root / 'inner-content').write_text(content)
(root / 'inner-path').write_text(str(script))
if mode == 'wait':
    (root / 'ready').write_text(str(os.getpid()))
    time.sleep(60)
if mode not in ('missing', 'docker-fail'):
    out = pathlib.Path(mounts['/work/out'])
    (out / 'nvidia.raw').write_text('fixture artifact')
    (out / 'nvidia.raw.sha256').write_text('fixture hash')
if mode == 'docker-fail':
    sys.exit(23)
'''
SYSTEMCTL = r'''
import os, pathlib, sys
root = pathlib.Path(os.environ['FIXTURE'])
with (root / 'systemctl-calls').open('a') as f:
    f.write(' '.join(sys.argv[1:]) + '\n')
assert sys.argv[2:] == ['docker']
if sys.argv[1] == 'start':
    (root / 'running').touch()
elif sys.argv[1] == 'stop':
    (root / 'running').unlink(missing_ok=True)
else:
    raise AssertionError(sys.argv)
'''


@unittest.skipUnless(sys.platform.startswith('linux'), 'host wrapper uses GNU/Linux utilities')
class BuildOnHost(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        for name in ('bin', 'cache', 'out', 'logs', 'scripts'):
            (self.root / name).mkdir()
        self.script = self.root / 'build-on-host.sh'
        self.script.write_text(SOURCE)
        (self.root / 'scripts/build-nvidia-sysext.sh').touch()
        (self.root / 'cache/keep.update').write_text('cached download')
        self.stub('docker', DOCKER)
        self.stub('systemctl', SYSTEMCTL)
        self.stub('id', 'print(0)\n')
        self.env = dict(os.environ, PATH=str(self.root / 'bin') + ':' + os.environ['PATH'],
                        FIXTURE=str(self.root), MODE='')
        self.args = ['bash', str(self.script), '--nvidia-version=620.1',
                     '--truenas-version=25.10.8', '--scripts-dir=' + str(self.root / 'scripts'),
                     '--cache-dir=' + str(self.root / 'cache'),
                     '--log-dir=' + str(self.root / 'logs'),
                     '--out=' + str(self.root / 'out/nvidia.raw')]

    def stub(self, name, body):
        file = self.root / 'bin' / name
        file.write_text('#!' + sys.executable + '\n' + body)
        file.chmod(0o755)

    def run_build(self, mode='', running=True, extra=()):
        self.env['MODE'] = mode
        if running:
            (self.root / 'running').touch()
        result = subprocess.run(self.args + list(extra), env=self.env, capture_output=True,
                                text=True, timeout=15)
        self.assertEqual((self.root / 'running').exists(), running, result.stderr)
        self.assertEqual((self.root / 'cache/keep.update').read_text(), 'cached download')
        self.assertEqual(list((self.root / 'cache').glob('build-inner.*')), [], result.stderr)
        return result

    def test_build_variants_and_daemon_state(self):
        for version, module, codename, running in [
                ('620.1', 'open', '', True), ('620.1', 'proprietary', 'Goldeye', False),
                ('470.256.02', 'proprietary', '', True)]:
            with self.subTest(version=version, module=module):
                (self.root / 'running').unlink(missing_ok=True)
                third = self.root / 'third_party/nvidia-470xx-linux-mainline'
                third.mkdir(parents=True, exist_ok=True)
                (third / 'extract_and_patch').touch()
                p = self.run_build(running=running, extra=[
                    '--nvidia-version=' + version, '--kernel-module-type=' + module,
                    '--truenas-codename=' + codename])
                self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
                content = (self.root / 'inner-content').read_text()
                self.assertIn('--nvidia-version=' + version, content)
                self.assertIn('--kernel-module-type=' + module, content)
                self.assertEqual('--truenas-codename=' in content, bool(codename))
                self.assertIn('"${EXTRA_ARGS[@]}"', content)
                self.assertIn('truenas-25.10.8.update.sha256', content)
                calls = [json.loads(x) for x in (self.root / 'docker-calls').read_text().splitlines()]
                mount = str(self.root / 'third_party') + ':/work/third_party:ro'
                self.assertEqual(mount in calls[-1], version.startswith('470'))

    def test_large_generated_script(self):
        self.script.write_text(SOURCE.replace('set -euo pipefail\n${APT_INSTALL}',
                                             'set -euo pipefail\n# ' + 'x' * 10000 + '\n${APT_INSTALL}'))
        p = self.run_build()
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertGreater(len((self.root / 'inner-content').read_bytes()), 10000)

    def test_build_and_early_failures_restore_stopped_daemon(self):
        for mode in ('docker-fail', 'missing', 'pull'):
            with self.subTest(mode=mode):
                (self.root / 'out/nvidia.raw').unlink(missing_ok=True)
                p = self.run_build(mode=mode, running=False)
                self.assertNotEqual(p.returncode, 0)
                self.assertIn('FATAL', p.stderr)

    def test_file_preparation_failures_do_not_run_docker(self):
        for command, body in [
                ('mktemp', 'import sys; sys.exit(1)'),
                ('mktemp', "print('/dev/full')"),
                ('chmod', 'import sys; sys.exit(1)')]:
            with self.subTest(command=command, body=body):
                self.stub(command, body)
                # /dev/full is the intentional write failure; never remove it.
                real_rm = shutil.which('rm')
                self.stub('rm', 'import os, sys\n'
                          'if "/dev/full" in sys.argv: sys.exit(0)\n'
                          f'os.execv({real_rm!r}, [{real_rm!r}] + sys.argv[1:])\n')
                calls = self.root / 'docker-calls'
                calls.unlink(missing_ok=True)
                p = self.run_build(running=False)
                self.assertNotEqual(p.returncode, 0)
                self.assertFalse(any(json.loads(x)[0] == 'run' for x in calls.read_text().splitlines()))
                (self.root / 'bin' / command).unlink()

    def test_cleanup_failure_still_restores_daemon(self):
        real_rm = shutil.which('rm')
        self.stub('rm', 'import os, sys\n'
                  'if any("build-inner." in x for x in sys.argv): sys.exit(1)\n'
                  f'os.execv({real_rm!r}, [{real_rm!r}] + sys.argv[1:])\n')
        p = subprocess.run(self.args, env=self.env, capture_output=True, text=True, timeout=15)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn('could not remove inner build script', p.stderr)
        self.assertFalse((self.root / 'running').exists())

    def test_signals_clean_file_and_restore_daemon(self):
        for sig in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(signal=sig):
                ready = self.root / 'ready'
                ready.unlink(missing_ok=True)
                self.env['MODE'] = 'wait'
                p = subprocess.Popen(self.args, env=self.env, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, text=True, start_new_session=True)
                try:
                    deadline = time.monotonic() + 5
                    while not ready.exists() and time.monotonic() < deadline:
                        time.sleep(.02)
                    self.assertTrue(ready.exists())
                    os.killpg(p.pid, sig)
                    _, stderr = p.communicate(timeout=5)
                    self.assertEqual(p.returncode, 128 + sig, stderr)
                    self.assertFalse((self.root / 'running').exists())
                    self.assertEqual(list((self.root / 'cache').glob('build-inner.*')), [])
                finally:
                    if p.poll() is None:
                        os.killpg(p.pid, signal.SIGKILL)
                        p.communicate()


if __name__ == '__main__':
    unittest.main()
