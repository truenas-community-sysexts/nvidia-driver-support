"""Run build-sysext.yml's matrix step and check which builds it plans.

The Python heredoc of the "Build the version matrix" step is extracted
verbatim and run from the repo root, so it reads the real catalog and
tracked-versions.json."""
import json
import os
import subprocess
import textwrap
import unittest

from test_release_selection import train_key
from workflow_script import ROOT

WORKFLOW = ROOT / ".github" / "workflows" / "build-sysext.yml"
TRACKED = json.loads((ROOT / ".github" / "tracked-versions.json").read_text())


def matrix_script():
    lines = WORKFLOW.read_text().splitlines()
    step = lines.index("      - name: Build the version matrix")
    start = next(i for i in range(step, len(lines))
                 if lines[i].strip().startswith("python3 - <<'PY'"))
    end = next(i for i in range(start, len(lines)) if lines[i].strip() == "PY")
    return textwrap.dedent("\n".join(lines[start + 1:end]))


def plan(event="workflow_dispatch", nvidia="", truenas="", kmod=""):
    env = dict(os.environ, GITHUB_EVENT_NAME=event,
               OV_NVIDIA=nvidia, OV_TRUENAS=truenas, OV_KMOD=kmod)
    p = subprocess.run(["python3", "-"], input=matrix_script(), capture_output=True,
                       text=True, cwd=ROOT, env=env)
    if p.returncode != 0:
        raise AssertionError(p.stderr)
    line = next(ln for ln in p.stdout.splitlines() if ln.startswith("matrix="))
    return json.loads(line[len("matrix="):])["include"]


def by_train(entries):
    out = {}
    for e in entries:
        out.setdefault(e["train"], []).append(e)
    return out


class Matrix(unittest.TestCase):
    def test_release_builds_every_driver_on_every_train(self):
        trains = by_train(plan())
        self.assertEqual(list(trains), [t["key"] for t in TRACKED["trains"]])
        labels = [e["label"] for e in trains[TRACKED["trains"][0]["key"]]]
        self.assertIn("legacy-470", labels)
        for t in TRACKED["trains"]:
            entries = trains[t["key"]]
            self.assertEqual([e["label"] for e in entries], labels)
            self.assertEqual({e["truenas"] for e in entries}, {t["smoke"]})

    def test_pull_request_builds_a_subset_after_the_first_train(self):
        full = by_train(plan())
        pr = by_train(plan(event="pull_request"))
        first, *rest = [t["key"] for t in TRACKED["trains"]]
        self.assertEqual(pr[first], full[first])
        newest_open = full[first][0]["label"]
        self.assertTrue(newest_open.startswith("open-"), newest_open)
        for key in rest:
            self.assertEqual([e["label"] for e in pr[key]],
                             [newest_open, "prop-580", "legacy-470"])

    def test_truenas_override_builds_one_version(self):
        for version, key in (("27.0.0", "27"), ("25.10.3", "25.10")):
            entries = plan(truenas=version)
            self.assertEqual({(e["train"], e["truenas"]) for e in entries}, {(key, version)})
            self.assertEqual(len(entries), len(by_train(plan())[TRACKED["trains"][0]["key"]]))

    def test_nvidia_override_builds_that_driver_on_every_train(self):
        entries = plan(nvidia="580.1.2", kmod="proprietary")
        self.assertEqual([(e["train"], e["nvidia"], e["kmod"]) for e in entries],
                         [(t["key"], "580.1.2", "proprietary") for t in TRACKED["trains"]])

    def test_train_key_matches_get_sh(self):
        script = matrix_script()
        fn = script[script.index("def train_key"):script.index("if os.environ.get(\"OV_TRUENAS\")")]
        scope = {}
        exec("import re\n" + fn, scope)
        for v in ("25.10.9", "25.04.2.6", "26.0.0-BETA.3", "27.0.1", "28.1.0"):
            self.assertEqual(scope["train_key"](v), train_key(v), v)


if __name__ == "__main__":
    unittest.main()
