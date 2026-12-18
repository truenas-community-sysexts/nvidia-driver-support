"""Render the hardware-test issues release.yml opens and check them.

The github-script body of the issue step is extracted verbatim and run under
node with a stub GitHub client, from the repo root, so it reads the real
catalog and tracked-versions.json. The issues are procedures a human follows
by hand, so these checks pin what their commands depend on: the markers
promote.yml parses, flags get.sh and the installer accept, and the
per-train duplicate check."""
import json
import os
import re
import tempfile
import unittest
from pathlib import Path

from workflow_script import OWNER, REPO, ROOT, run_script, step_script

RELEASE_YML = ROOT / ".github" / "workflows" / "release.yml"
CHECK_DRIVERS_YML = ROOT / ".github" / "workflows" / "check-drivers.yml"
GET_SH = ROOT / "get.sh"
INSTALL_SH = ROOT / "scripts" / "install-nvidia-driver.sh"
STEP = "Open hardware-test issues, one per train (prerelease gate)"

HARNESS = """
const state = JSON.parse(require('fs').readFileSync(0, 'utf8'));
const out = { labels: [], issues: [] };
console.log = (...a) => process.stderr.write(a.join(' ') + '\\n');
const github = { rest: { issues: {
  createLabel: async (args) => { out.labels.push(args);
    if ((state.existingLabels || []).includes(args.name)) {
      throw Object.assign(new Error('exists'), { status: 422 }); } },
  listForRepo: async ({ labels }) => ({ data: (state.open || [])
    .filter((i) => i.labels.includes(labels)) }),
  create: async (args) => { out.issues.push(args); },
} } };
const context = { repo: { owner: 'truenas-community-sysexts', repo: 'nvidia-driver-support' } };
(async () => {
%s
})().then(() => process.stdout.write(JSON.stringify(out)),
          (e) => { process.stderr.write(String(e && e.stack || e)); process.exit(1); });
"""


def render(run="80", change="", open_issues=(), existing_labels=(), trains=None):
    """trains replaces the tracked list, for a channel no real train has."""
    env = dict(os.environ, RUN_NUMBER=run, CHANGE_SUMMARY=change)
    script = step_script("release.yml", STEP)
    state = {"open": list(open_issues), "existingLabels": list(existing_labels)}
    if trains is None:
        return run_script(HARNESS, script, state, env=env)
    path = "'.github/tracked-versions.json'"
    assert script.count(path) == 1, "the step no longer reads tracked-versions.json once"
    with tempfile.TemporaryDirectory() as tmp:
        tracked = Path(tmp) / "tracked-versions.json"
        tracked.write_text(json.dumps({"trains": trains}))
        return run_script(HARNESS, script.replace(path, json.dumps(str(tracked))),
                          state, env=env)


PREVIEW_TRAINS = [{"key": "27", "name": "TrueNAS 27", "channel": "stable"},
                  {"key": "28", "name": "TrueNAS 28 BETA", "channel": "preview"}]


def open_issue(title, body="", labels=("hardware-test",), number=7):
    return {"number": number, "title": title, "body": body, "labels": list(labels)}


def code_lines(body):
    out, inside = [], False
    for ln in body.splitlines():
        if ln.startswith("```"):
            inside = not inside
            continue
        if inside:
            out.append(ln)
    return out


def accepted_flags():
    flags = set()
    for path in (GET_SH, INSTALL_SH):
        flags |= set(re.findall(r"^\s+(--[a-z-]+=?)\*?\)", path.read_text(), re.M))
        flags |= set(re.findall(r"^\s+-h\|(--[a-z-]+)\)", path.read_text(), re.M))
    return flags


def drivers():
    catalog = json.loads((ROOT / "catalog" / "driver-catalog.json").read_text())
    legacy = sorted((b["version"] for b in catalog["branches"].values() if b.get("version")),
                    key=lambda v: [int(x) for x in v.split(".")], reverse=True)
    return f"NVIDIA driver {catalog['open_latest'][0]} (also {', '.join(legacy)})"


class PerTrain(unittest.TestCase):
    def setUp(self):
        self.out = render()
        self.by_train = {re.search(r"<!-- train: (\S+) -->", i["body"]).group(1): i
                         for i in self.out["issues"]}

    def test_one_issue_per_tracked_train(self):
        tracked = json.loads((ROOT / ".github" / "tracked-versions.json").read_text())
        self.assertEqual(sorted(self.by_train), sorted(t["key"] for t in tracked["trains"]))

    def test_titles_name_the_train(self):
        self.assertEqual(self.by_train["25.10"]["title"],
                         f"Hardware test: {drivers()} | any NVIDIA GPU, TrueNAS 25.10 | installer v80")
        self.assertEqual(self.by_train["27"]["title"],
                         f"Hardware test: {drivers()} | any NVIDIA GPU, TrueNAS 27 | installer v80")

    def test_labels_follow_the_channel(self):
        self.assertEqual(self.by_train["25.10"]["labels"], ["hardware-test"])
        self.assertEqual(self.by_train["27"]["labels"], ["hardware-test"])
        self.assertEqual([l["name"] for l in self.out["labels"]], ["hardware-test"])

    def test_existing_labels_are_fine(self):
        out = render(existing_labels=["hardware-test"])
        self.assertEqual(len(out["issues"]), 2)

    def test_markers_promote_yml_parses(self):
        for key, iss in self.by_train.items():
            body = iss["body"]
            self.assertIn("<!-- release-tag: v80 -->", body.splitlines())
            self.assertIn(f"<!-- train: {key} -->", body.splitlines())
            # promote.yml's regexes, verbatim.
            self.assertEqual(re.search(r"<!--\s*release-tag:\s*(\S+?)\s*-->", body).group(1), "v80")
            self.assertEqual(re.search(r"<!--\s*train:\s*(\S+?)\s*-->", body).group(1), key)

    def test_body_tells_the_tester_which_train(self):
        body = self.by_train["27"]["body"]
        self.assertIn("approves it for **TrueNAS 27** boxes only", body)
        self.assertIn("on a TrueNAS 27 box", body)
        self.assertIn("TrueNAS 25.10 has its own issue for this release", body)
        self.assertIn("cat /etc/version                       # starts with 27.", body)
        self.assertIn("`verified-train: 27`", body)

    def test_install_commands_pin_this_release_via_get_sh(self):
        for iss in self.out["issues"]:
            lines = code_lines(iss["body"])
            self.assertIn(f"I=https://raw.githubusercontent.com/{OWNER}/{REPO}/main/get.sh", lines)
            runs = [ln for ln in lines if ln.startswith('curl -fsSL "$I"')]
            self.assertEqual(len(runs), 4)
            for ln in runs:
                self.assertIn("--release=v80", ln)

    def test_every_flag_in_the_procedure_exists(self):
        flags = accepted_flags()
        for iss in self.out["issues"]:
            for ln in code_lines(iss["body"]):
                if 'curl -fsSL "$I"' not in ln:
                    continue
                cmd = ln.split("#")[0].split("bash -s --", 1)[1]
                for f in re.findall(r"(--[a-z-]+=?)", cmd):
                    self.assertIn(f, flags, ln)

    def test_change_summary_is_included(self):
        out = render(change="- open latest 595.99.02 -> 600.1")
        for iss in out["issues"]:
            self.assertIn("### What changed\n- open latest 595.99.02 -> 600.1", iss["body"])


class PreviewTrain(unittest.TestCase):
    # No tracked train is a preview today; the next major's beta will be.
    def setUp(self):
        self.out = render(trains=PREVIEW_TRAINS)
        self.by_train = {re.search(r"<!-- train: (\S+) -->", i["body"]).group(1): i
                         for i in self.out["issues"]}

    def test_preview_train_gets_its_own_title_and_label(self):
        self.assertEqual(self.by_train["28"]["title"],
                         f"Preview hardware test: {drivers()} | any NVIDIA GPU, TrueNAS 28 BETA | installer v80")
        self.assertEqual(self.by_train["28"]["labels"], ["preview-hardware-test"])
        self.assertEqual(self.by_train["27"]["labels"], ["hardware-test"])
        self.assertEqual(sorted(l["name"] for l in self.out["labels"]),
                         ["hardware-test", "preview-hardware-test"])


class DuplicateCheck(unittest.TestCase):
    def trains_created(self, *open_issues, trains=None):
        out = render(open_issues=open_issues, trains=trains)
        return sorted(re.search(r"<!-- train: (\S+) -->", i["body"]).group(1)
                      for i in out["issues"])

    def test_open_issue_for_tag_and_train_by_markers(self):
        body = "<!-- release-tag: v80 -->\n<!-- train: 25.10 -->\n"
        self.assertEqual(self.trains_created(open_issue("renamed", body)), ["27"])

    def test_open_issue_for_tag_and_train_by_title(self):
        title = "Hardware test: x | any NVIDIA GPU, TrueNAS 27 | installer v80"
        self.assertEqual(self.trains_created(open_issue(title)), ["25.10"])

    def test_open_preview_issue_by_title(self):
        title = "Preview hardware test: x | any NVIDIA GPU, TrueNAS 28 BETA | installer v80"
        self.assertEqual(self.trains_created(
            open_issue(title, labels=("preview-hardware-test",)), trains=PREVIEW_TRAINS), ["27"])

    def test_old_single_issue_covers_every_train(self):
        title = ("Hardware test: NVIDIA driver 595.99.02 (also 580.178.04, 470.256.02) | "
                 "any NVIDIA GPU, TrueNAS 25.10+ or 26 beta | installer v80")
        self.assertEqual(self.trains_created(
            open_issue(title, "<!-- release-tag: v80 -->\n")), [])
        self.assertEqual(self.trains_created(
            open_issue("Hardware test: NVIDIA driver installer v80")), [])

    def test_other_train_or_tag_does_not_block(self):
        self.assertEqual(self.trains_created(
            open_issue("x", "<!-- release-tag: v80 -->\n<!-- train: 24.04 -->\n"),
            open_issue("Hardware test: NVIDIA driver installer v8", number=8),
            open_issue("y", "<!-- release-tag: v79 -->\n<!-- train: 25.10 -->\n", number=9)),
            ["25.10", "27"])


class PublishGate(unittest.TestCase):
    def test_no_publish_straight_to_latest(self):
        # A full release with no verified-train marker is approved for every
        # train, so nothing may publish one: every release starts as a
        # prerelease, and callers pass no mark_latest.
        self.assertNotIn("mark_latest", RELEASE_YML.read_text())
        self.assertNotIn("make_latest", RELEASE_YML.read_text())
        self.assertNotIn("mark_latest", CHECK_DRIVERS_YML.read_text())
        self.assertIn('-F draft=false -F prerelease=true', RELEASE_YML.read_text())


if __name__ == "__main__":
    unittest.main()
