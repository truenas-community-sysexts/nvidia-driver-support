#!/usr/bin/env bash
# Validate that .github/tracked-versions.json has the shape the CI machinery
# assumes: build-sysext.yml, release.yml and promote.yml read the `trains`
# list.
#
# Run locally:
#   .github/scripts/validate-tracked-versions.sh
# Exits non-zero with a `::error::` annotation on any shape violation.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
FILE="${REPO_ROOT}/.github/tracked-versions.json"

if [ ! -f "$FILE" ]; then
  echo "::error title=tracked-versions::file not found: ${FILE}" >&2
  exit 1
fi

python3 - "$FILE" <<'PY'
import json
import re
import sys

path = sys.argv[1]

def fail(msg):
    print(f"::error title=tracked-versions::{msg}", file=sys.stderr)
    sys.exit(1)

try:
    with open(path) as f:
        data = json.load(f)
except json.JSONDecodeError as e:
    fail(f"invalid JSON in {path}: {e}")

if not isinstance(data, dict):
    fail("top-level value must be an object")

# Supported trains: one hardware-test issue each per release (release.yml),
# promote.yml writes `verified-train: <key>` when one closes as completed,
# and build-sysext.yml builds against each one's smoke version.
trains = data.get("trains")
if not isinstance(trains, list) or not trains:
    fail("'trains' missing or not a non-empty list")
keys, names = set(), set()
for i, t in enumerate(trains):
    where = f"trains[{i}]"
    if not isinstance(t, dict):
        fail(f"{where} is not an object")
    key = t.get("key")
    # Shape only. That each key is one get.sh's truenas_train_key can
    # produce is tested against the shell function itself
    # (tests/test_release_selection.py), so the rule lives in one place.
    if not isinstance(key, str) or not re.match(r"^\d+(\.\d+)?$", key):
        fail(f"{where}.key missing or malformed (got {key!r}); expected e.g. 25.10 or 26")
    if key in keys:
        fail(f"{where}.key {key!r} is listed twice")
    keys.add(key)
    name = t.get("name")
    if not isinstance(name, str) or not name.strip():
        fail(f"{where}.name missing or empty (got {name!r}); expected e.g. 'TrueNAS 25.10'")
    if name in names:
        fail(f"{where}.name {name!r} is listed twice (issue titles and the duplicate check use it)")
    names.add(name)
    channel = t.get("channel")
    if channel not in ("stable", "preview"):
        fail(f"{where}.channel must be 'stable' or 'preview' (got {channel!r})")
    # A TrueNAS release build-nvidia-sysext.sh can download. Its train key
    # is tested against get.sh's function (tests/test_release_selection.py).
    smoke = t.get("smoke")
    if not isinstance(smoke, str) or not re.match(r"^\d+(\.\d+){1,4}(-(BETA|RC)\.\d+)?$", smoke):
        fail(f"{where}.smoke missing or malformed (got {smoke!r}); expected e.g. 25.10.9 or 28.0.0-BETA.1")

summary = ", ".join(f"{t['key']} ({t['channel']}, smoke {t['smoke']})" for t in trains)
print(f"tracked-versions OK: trains {summary}")
PY
