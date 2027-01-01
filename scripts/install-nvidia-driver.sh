#!/usr/bin/env bash
# Install a chosen NVIDIA driver on TrueNAS by swapping the stock nvidia.raw
# sysext for one built on this host for the driver you pick.
#
# Three ways to choose a driver:
#
#   sudo ./install-nvidia-driver.sh                     # detect card, recommend, confirm
#   sudo ./install-nvidia-driver.sh --branch=legacy-580 # last branch for a card series
#   sudo ./install-nvidia-driver.sh --driver=595.71.05  # an exact open driver version
#   sudo ./install-nvidia-driver.sh --custom-run=PATH   # a patched / hand-supplied .run
#
# What it does (every path):
#   - Resolves the target driver version + kernel-module flavor (open for
#     Turing+, proprietary for the legacy branches).
#   - Builds nvidia.raw on THIS host inside a transient ubuntu:24.04 docker
#     container (NVIDIA's EULA prohibits us redistributing the proprietary
#     userspace, so nothing is downloaded pre-built — you accept NVIDIA's EULA
#     when the .run installer runs with --silent). Cached for re-installs.
#   - Swaps TrueNAS's stock nvidia.raw with the freshly built one (brief
#     /usr r/w via a zfs readonly toggle), keeping nvidia-original.raw as a
#     backup so you can always get back to stock.
#   - Registers a TrueNAS PREINIT entry that restores the custom nvidia.raw
#     after a TrueNAS update wipes /usr, and flags a kernel bump.
#   - **Reboot required** — live-swapping the driver leaves stale kernel
#     modules in memory; nvidia-smi reports a driver/library mismatch until
#     you reboot.
#
# This repo is the driver-swap owner. To also run MIG, install
# nvidia-mig-support in its DEFAULT mode afterwards (it layers on top of
# whatever driver is present — do NOT use its --with-driver path alongside
# this one).
#
# Driver versions come from catalog/driver-catalog.json (refreshed daily by
# CI). `--list` prints it. The catalog also maps your card's chip family to a
# recommended branch for the interactive default.
#
# Flags:
#   --branch=NAME         latest | legacy-580 | legacy-470
#                         (resolves to the catalog's pinned version for that branch).
#                         Fermi/Tesla (390.x/340.x) are not branches — they don't
#                         build unpatched; use --custom-run/--run-url with a patched .run.
#   --driver=X.Y.Z        an exact NVIDIA driver version (need not be in the catalog)
#   --custom-run=PATH     a local NVIDIA .run installer (patched/vGPU/etc). Filename
#                         must be NVIDIA-Linux-x86_64-<X.Y.Z>[-no-compat32].run
#   --run-url=URL         download an NVIDIA .run from URL and install it — a beta
#                         or any non-catalog version. Same filename rule as
#                         --custom-run. Not tracked or smoke-tested.
#   --release=TAG         pin a published release (TAG form: v<N>): source the
#                         install tooling + catalog from that release's assets
#                         instead of main. Releases are tooling+catalog
#                         snapshots — they do NOT pin a driver; pick the driver
#                         with --branch/--driver as usual. With no --release the
#                         newest release a hardware test approved for this box's
#                         TrueNAS train is used, and the install stops if there
#                         is none (get.sh, the one-liner, picks it the same way).
#   --kmod=open|proprietary
#                         kernel-module flavor. Auto-derived from the branch/version
#                         if omitted (open for Turing+, proprietary for legacy). When
#                         run interactively without this flag, the picker offers the
#                         choice for drivers that ship both (515+).
#   --driver-sysext=PATH  install a pre-built nvidia.raw (skips the on-host build)
#   --rebuild             ignore any cached nvidia.raw and rebuild from scratch
#   --list                print the driver catalog and exit
#   --catalog=PATH        use a local catalog file instead of the bundled/remote one
#   --pool=NAME           ZFS pool for persistent storage (/mnt/NAME/.config/nvidia-gpu)
#   --persist-path=PATH   exact persist dir (must be /mnt/<pool>/.config/nvidia-gpu)
#   --skip-backup-check   don't refuse if the nvidia-original.raw backup is missing,
#                         or stale because an older TrueNAS with another kernel made it
#                         (at your own risk — you may be unable to recover stock later)
#   --yes                 assume "yes" to confirmations (non-interactive)
#   --force               bypass kmod/architecture safety refusals and best-effort
#                         branch confirmation
#   --check               read-only probe of an existing install; exits 1 on failure
#   --dry-run             validate + resolve, but skip every mutation (logs
#                         `[dry-run] would: ...`). Mutually exclusive with --check.
#   -h, --help            show this help and exit
#
# Pool selection priority: --persist-path > --pool > existing config dir >
# only data pool > interactive prompt (multi-pool) > error (no tty + ambiguous).

set -euo pipefail

REPO="truenas-community-sysexts/nvidia-driver-support"
SYSEXT_DIR="/usr/share/truenas/sysext-extensions"
LIVE_NVIDIA="${SYSEXT_DIR}/nvidia.raw"
RAW_BASE="https://raw.githubusercontent.com/${REPO}/main"

BRANCH=""
DRIVER_VER=""
CUSTOM_RUN=""
RUN_URL=""            # --run-url=URL; downloaded then treated like --custom-run
KMOD_TYPE=""          # empty = auto-derive
DRIVER_SRC=""
RELEASE_TAG=""        # --release=TAG (v<N>); empty = newest release approved for this train
RESOLVED_TAG=""       # set by resolve_release_for_install (release used for sourcing)
RELEASE_DL_BASE=""    # release asset download base URL when a release is in use
REBUILD=false
LIST_MODE=false
CATALOG_PATH=""
POOL_NAME=""
PERSIST_PATH=""
SKIP_BACKUP_CHECK=false
ASSUME_YES=false
FORCE=false
CHECK_MODE=false
DRY_RUN=false
INTERACTIVE_PICK=false   # set true when the interactive numbered picker runs

for arg in "$@"; do
    case "$arg" in
        --branch=*) BRANCH="${arg#*=}" ;;
        --driver=*) DRIVER_VER="${arg#*=}" ;;
        --custom-run=*) CUSTOM_RUN="${arg#*=}" ;;
        --run-url=*) RUN_URL="${arg#*=}" ;;
        --release=*) RELEASE_TAG="${arg#*=}" ;;
        --kmod=*) KMOD_TYPE="${arg#*=}" ;;
        --driver-sysext=*) DRIVER_SRC="${arg#*=}" ;;
        --rebuild) REBUILD=true ;;
        --list) LIST_MODE=true ;;
        --catalog=*) CATALOG_PATH="${arg#*=}" ;;
        --pool=*) POOL_NAME="${arg#*=}" ;;
        --persist-path=*) PERSIST_PATH="${arg#*=}" ;;
        --skip-backup-check) SKIP_BACKUP_CHECK=true ;;
        --yes|-y) ASSUME_YES=true ;;
        --force) FORCE=true ;;
        --check) CHECK_MODE=true ;;
        --dry-run) DRY_RUN=true ;;
        -h|--help) awk 'NR==1{next} /^#/{sub(/^# ?/,"");print;next} {exit}' "$0"; exit 0 ;;
        *) echo "Unknown arg: $arg" >&2; exit 2 ;;
    esac
done

# --- Mutually-exclusive / shape validation ---
if $CHECK_MODE && $DRY_RUN; then
    echo "ERROR: --check and --dry-run are mutually exclusive" >&2; exit 2
fi
_src_count=0
[ -n "$BRANCH" ] && _src_count=$((_src_count+1))
[ -n "$DRIVER_VER" ] && _src_count=$((_src_count+1))
[ -n "$CUSTOM_RUN" ] && _src_count=$((_src_count+1))
[ -n "$RUN_URL" ] && _src_count=$((_src_count+1))
if [ "$_src_count" -gt 1 ]; then
    echo "ERROR: pick at most one of --branch / --driver / --custom-run / --run-url" >&2; exit 2
fi
if [ -n "$DRIVER_SRC" ] && { [ -n "$CUSTOM_RUN" ] || [ -n "$RUN_URL" ] || [ -n "$DRIVER_VER" ] || [ -n "$BRANCH" ]; }; then
    echo "ERROR: --driver-sysext installs a pre-built .raw; it can't combine with a driver selector" >&2; exit 2
fi
if [ -n "$KMOD_TYPE" ]; then
    case "$KMOD_TYPE" in
        open|proprietary) ;;
        *) echo "ERROR: --kmod must be 'open' or 'proprietary' (got: $KMOD_TYPE)" >&2; exit 2 ;;
    esac
fi

# ─────────────────────────────────────────────────────────────────────────
# Logging / dry-run helpers (mirror install-mig-sysext.sh)
# ─────────────────────────────────────────────────────────────────────────
if_real() {
    if $DRY_RUN; then printf '[dry-run] would: %s\n' "$*" >&2; else "$@"; fi
}

ELAPSED=0
CAPTURED_OUT=""
run_with_elapsed_capture() {
    local label="$1"; shift
    local start outfile ticker_pid rc
    start=$(date +%s)
    outfile=$(mktemp)
    (
        while sleep 1; do
            printf "\r%s... %ds" "$label" "$(($(date +%s) - start))"
        done
    ) &
    ticker_pid=$!
    "$@" >"$outfile" 2>&1
    rc=$?
    kill "$ticker_pid" 2>/dev/null
    wait "$ticker_pid" 2>/dev/null
    ELAPSED=$(($(date +%s) - start))
    CAPTURED_OUT=$(cat "$outfile")
    rm -f "$outfile"
    printf "\r%80s\r" ""
    return $rc
}

# ─────────────────────────────────────────────────────────────────────────
# Version / tag parsing helpers
# ─────────────────────────────────────────────────────────────────────────
# BEGIN approved-release (a verbatim copy lives in get.sh and in
# scripts/install-nvidia-driver.sh, each a self-contained curl|bash script;
# tests/test_release_selection.py fails CI when the copies differ)

# TrueNAS version of this box, read from the middleware. Retried: midclt can
# be briefly unavailable right after boot.
detect_truenas_version() {
    local v i
    for i in 1 2 3; do
        v=$(midclt call system.info 2>/dev/null | python3 -c '
import sys, json
try:
    print(json.load(sys.stdin)["version"])
except Exception:
    pass' 2>/dev/null) || true
        if [ -n "$v" ]; then printf '%s\n' "$v"; return 0; fi
        [ "$i" -lt 3 ] && sleep 1
    done
    return 1
}

# Train key of a TrueNAS version: the major version from 26 on (27.0.0-RC.1
# and 27.1.2 are both train 27), major.minor before that (25.10.7 is 25.10,
# 25.04.2.6 is 25.04). Fails on anything else.
truenas_train_key() {
    local v="$1" major minor
    major="${v%%.*}"
    case "$major" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$major" -ge 26 ]; then
        printf '%s\n' "$major"
        return 0
    fi
    case "$v" in *.*) ;; *) return 1 ;; esac
    minor="${v#*.}"
    minor="${minor%%[!0-9]*}"
    [ -n "$minor" ] || return 1
    printf '%s.%s\n' "$major" "$minor"
}

# Every page of the repo's releases, appended to $1 as one JSON array per
# page. Only a full page can have more behind it; anything else (short page,
# API error object) ends the loop, and the selection reports API errors.
fetch_release_pages() {
    local out="$1" page=1 page_json page_len
    : > "$out"
    while :; do
        page_json=$(curl -sS --max-time 30 "https://api.github.com/repos/${REPO}/releases?per_page=100&page=${page}") \
            || { echo "ERROR: Failed to query GitHub releases" >&2; return 1; }
        printf '%s\n' "$page_json" >> "$out"
        page_len=$(printf '%s' "$page_json" | python3 -c "
import sys, json
try:
    doc = json.load(sys.stdin)
except Exception:
    print(0)
else:
    print(len(doc) if isinstance(doc, list) else 0)
")
        [ "$page_len" -eq 100 ] || break
        page=$((page + 1))
    done
}

# Newest release approved for train $2 on a box running TrueNAS $1, chosen
# from the release pages in $3. Prints its tag; explains on stderr and fails
# when there is none.
select_approved_release() {
    # On stdin, not in -c: sudo's log_subcmds (on in TrueNAS 24.10 to 25.10)
    # kills any command with an argument of 4096 bytes or more.
    VERSION="$1" TRAIN="$2" REPO="$REPO" RELEASES_FILE="$3" python3 - <<'PY'
# BEGIN release-selection (extracted verbatim by tests/test_release_selection.py;
# no line may be exactly PY, which would end the heredoc)
import sys, json, os, re
# RELEASES_FILE holds one JSON array per fetched API page, concatenated.
decoder = json.JSONDecoder()
with open(os.environ['RELEASES_FILE'], encoding='utf-8') as f:
    text = f.read()
data = []
pos = 0
while pos < len(text):
    if text[pos].isspace():
        pos += 1
        continue
    try:
        doc, pos = decoder.raw_decode(text, pos)
    except ValueError:
        print('Failed to parse GitHub API response', file=sys.stderr)
        sys.exit(1)
    if isinstance(doc, dict) and 'message' in doc:
        msg = doc['message']
        if 'rate limit' in msg.lower():
            print('GitHub API rate limit exceeded (60 requests/hour for unauthenticated calls).', file=sys.stderr)
            print('Wait a few minutes and try again.', file=sys.stderr)
        else:
            print(f'GitHub API error: {msg}', file=sys.stderr)
        sys.exit(1)
    elif isinstance(doc, list):
        data.extend(doc)
    else:
        print('Failed to parse GitHub API response', file=sys.stderr)
        sys.exit(1)
if not text.strip():
    print('Failed to parse GitHub API response', file=sys.stderr)
    sys.exit(1)
version = os.environ['VERSION']
train = os.environ['TRAIN']
repo = os.environ.get('REPO', '')
def preview_release(release):
    # This repo's v<N> tags carry no BETA/RC marker (one release serves every
    # train), so this never fires here; it keeps the approval gate below the
    # same expression as in the per-kernel repos (coral, hailo, memryx).
    tu = release.get('tag_name', '').upper()
    return ('-BETA' in tu) or ('-RC' in tu)
# Approval gate. promote.yml writes one verified-train line into the notes
# for each train whose hardware test signed the release off. A release with a
# line for this train is approved here; lines for other trains only are not.
# A full release with no line at all predates per-train sign-off and is
# grandfathered for every train. Nothing else qualifies: there is no fallback
# to an unverified build, on stable or preview boxes.
vt_re = re.compile(r'^[ \t]*<!--\s*verified-train:\s*([^\s>]+?)\s*-->', re.M)
def verified_trains(release):
    return set(vt_re.findall(release.get('body') or ''))
def approved(release):
    trains = verified_trains(release)
    if trains:
        return train in trains
    return not release.get('prerelease') and not preview_release(release)
def published(release):
    return release.get('published_at') or release.get('created_at') or ''
candidates = [r for r in data
              if not r.get('draft')
              and approved(r)]
if not candidates:
    print(f'No release is approved for TrueNAS train {train} yet (this box runs {version}).', file=sys.stderr)
    print('A hardware test on a train approves a release for that train only, and nothing', file=sys.stderr)
    print('unapproved is installed.', file=sys.stderr)
    pending = sorted([r for r in data if not r.get('draft')], key=published, reverse=True)
    if pending:
        print('Newest releases waiting for a hardware test on this train:', file=sys.stderr)
        for r in pending[:5]:
            t = r.get('tag_name', '?')
            mark = ' (prerelease)' if r.get('prerelease') else ''
            print(f'  {t}{mark}', file=sys.stderr)
    # Both labels: the label follows the train's channel in tracked-versions.json,
    # not the box's version (a 27 RC box is on the stable 27 train).
    print('Open hardware tests (each issue title names its train):', file=sys.stderr)
    print(f'  https://github.com/{repo}/issues?q=is%3Aissue+is%3Aopen+label%3Ahardware-test%2Cpreview-hardware-test', file=sys.stderr)
    sys.exit(1)
candidates.sort(key=published, reverse=True)
print(candidates[0]['tag_name'], end='')
# END release-selection
PY
}

# The release to use on this box when none is pinned with --release: the
# newest one approved for its train. Prints the tag.
approved_release_tag() {
    local version train pages tag
    version=$(detect_truenas_version) || {
        echo "ERROR: could not read the TrueNAS version (midclt call system.info)." >&2
        echo "       Run this as root on TrueNAS, or pin a release with --release=TAG." >&2
        return 1
    }
    train=$(truenas_train_key "$version") || {
        echo "ERROR: cannot derive a TrueNAS train from version '${version}'" >&2
        return 1
    }
    pages=$(mktemp) || return 1
    if fetch_release_pages "$pages" && tag=$(select_approved_release "$version" "$train" "$pages"); then
        rm -f "$pages"
        echo "TrueNAS ${version} (train ${train}): newest approved release is ${tag}" >&2
        printf '%s\n' "$tag"
        return 0
    fi
    rm -f "$pages"
    return 1
}
# END approved-release

resolve_truenas_codename() {
    case "$1" in
        25.*) echo "Goldeye" ;;
        *)    echo "" ;;
    esac
}

# Decide which release (if any) supplies the install tooling + catalog. Sets
# globals RESOLVED_TAG and RELEASE_DL_BASE. Explicit --release is trusted
# verbatim; otherwise use the newest release a hardware test approved for this
# box's TrueNAS train, and stop when there is none (never an unapproved
# release, and never main). A full local checkout needs no release (helpers
# are local). Releases don't pin a driver: this only governs where the
# scripts + catalog come from.
resolve_release_for_install() {
    if [ -n "$RELEASE_TAG" ]; then
        RESOLVED_TAG="$RELEASE_TAG"
    elif [ -n "${SCRIPT_DIR:-}" ] && [ -f "${SCRIPT_DIR}/build-nvidia-sysext.sh" ]; then
        return 0
    else
        RESOLVED_TAG=$(approved_release_tag) || exit 1
    fi
    RELEASE_DL_BASE="https://github.com/${REPO}/releases/download/${RESOLVED_TAG}"
    echo "Release: ${RESOLVED_TAG} (sourcing install tooling + catalog from its assets)" >&2
}

# Download one of the resolved release's (flat) assets to $2. No fallback to
# main: main's copy is not the one a hardware test approved.
fetch_release_asset() {
    local asset="$1" dest="$2"
    [ -n "$RELEASE_DL_BASE" ] \
        || { echo "ERROR: no release resolved to fetch '${asset}' from" >&2; return 1; }
    curl -fsSL --retry 3 -o "$dest" "${RELEASE_DL_BASE}/${asset}" \
        || { echo "ERROR: '${asset}' could not be downloaded from release ${RESOLVED_TAG}" >&2; return 1; }
}

# Driver version out of an NVIDIA .run filename. Accepts both the no-compat32
# variant and the plain .run (the latter for --run-url / arbitrary downloads).
# VER is X.Y.Z (modern) or X.Y (older legacy, e.g. 390.157).
parse_nvidia_version_from_run_file() {
    basename "$1" \
        | sed -nE 's/^NVIDIA-Linux-x86_64-([0-9]+\.[0-9]+(\.[0-9]+)?)(-no-compat32)?\.run$/\1/p'
}

read_raw_driver_version() {
    [ -f "$1" ] || return 0
    unsquashfs -l "$1" 2>/dev/null \
        | grep -oE 'libnvidia-ml\.so\.[0-9]+\.[0-9]+\.[0-9]+' \
        | head -1 | sed 's/^libnvidia-ml\.so\.//' || true
}

read_raw_kernel_version() {
    [ -f "$1" ] || return 0
    unsquashfs -l "$1" 2>/dev/null \
        | sed -nE 's|.*usr/lib/modules/([^/[:space:]]+)$|\1|p' \
        | sort -u | head -1
}

cache_valid_for_target() {
    local target_drv="$1"
    local cached="${PERSIST_DIR}/nvidia.raw"
    [ -f "$cached" ] || return 1
    local cached_drv cached_kver running_kver
    cached_drv=$(read_raw_driver_version "$cached")
    cached_kver=$(read_raw_kernel_version "$cached")
    running_kver=$(uname -r)
    [ -n "$cached_drv" ] && [ "$cached_drv" = "$target_drv" ] || return 1
    [ -n "$cached_kver" ] && [ "$cached_kver" = "$running_kver" ] || return 1
    return 0
}

# ─────────────────────────────────────────────────────────────────────────
# Stock-backup freshness. Duplicated verbatim in install-nvidia-driver.sh,
# uninstall-nvidia-driver.sh and recover-stock-nvidia.sh (each stays a
# self-contained curl|bash artifact); keep the copies in sync.
#
# nvidia-original.raw holds the stock driver of the TrueNAS version it was
# made on. After a TrueNAS update that changed the kernel, its modules are for
# the old kernel, and restoring it would put a driver on the system that
# cannot load. It is usable only if it ships modules for the running kernel.
# ─────────────────────────────────────────────────────────────────────────

# Kernel versions a sysext image ships modules for (usr/lib/modules/<kver>/),
# space-separated. Empty when it ships none or cannot be read.
raw_module_kernels() {
    unsquashfs -l "$1" 'usr/lib/modules/*' 2>/dev/null \
        | sed -nE 's|^[^/]*/usr/lib/modules/([^/]+)/.*|\1|p' \
        | sort -u | paste -sd ' ' - || true
}

# Why a stock nvidia.raw can't be restored on this system; prints nothing
# when it can. "missing", or "stale:<kernels it has modules for>".
stock_backup_problem() {
    local raw="$1" kvers
    [ -f "$raw" ] || { echo "missing"; return 0; }
    kvers=$(raw_module_kernels "$raw")
    case " ${kvers} " in
        *" $(uname -r) "*) ;;
        *) echo "stale:${kvers:-none found}" ;;
    esac
}

# ─────────────────────────────────────────────────────────────────────────
# Catalog loading + queries (python3 — already a hard dependency)
# ─────────────────────────────────────────────────────────────────────────
CATALOG_JSON=""
load_catalog() {
    # Priority: --catalog=PATH > local checkout copy > the resolved release's
    # catalog > main's (only --list without a release gets that far).
    local candidate
    if [ -n "$CATALOG_PATH" ]; then
        [ -f "$CATALOG_PATH" ] || { echo "ERROR: --catalog not found: $CATALOG_PATH" >&2; exit 1; }
        CATALOG_JSON=$(cat "$CATALOG_PATH")
    elif [ -n "${SCRIPT_DIR:-}" ] && [ -f "${SCRIPT_DIR}/../catalog/driver-catalog.json" ]; then
        candidate="${SCRIPT_DIR}/../catalog/driver-catalog.json"
        CATALOG_JSON=$(cat "$candidate")
    elif [ -n "$RELEASE_DL_BASE" ]; then
        # The release's own catalog, never main's: tooling and catalog come
        # from the same approved release.
        CATALOG_JSON=$(curl -fsSL --retry 3 --max-time 30 "${RELEASE_DL_BASE}/driver-catalog.json") \
            || { echo "ERROR: could not fetch driver-catalog.json from release ${RESOLVED_TAG}" >&2; exit 1; }
    else
        CATALOG_JSON=$(curl -fsSL --retry 3 --max-time 30 "${RAW_BASE}/catalog/driver-catalog.json") \
            || { echo "ERROR: could not fetch driver catalog from ${RAW_BASE}/catalog/driver-catalog.json" >&2; exit 1; }
    fi
    # Validate it parses.
    printf '%s' "$CATALOG_JSON" | python3 -c 'import sys,json; json.load(sys.stdin)' 2>/dev/null \
        || { echo "ERROR: driver catalog is not valid JSON" >&2; exit 1; }
}

# Resolve a branch name to its concrete driver version (handles the
# "latest" branch's "track":"open_latest[0]" indirection).
catalog_branch_version() {
    printf '%s' "$CATALOG_JSON" | BR="$1" python3 -c '
import sys, json, os, re
c = json.load(sys.stdin); br = os.environ["BR"]
b = c.get("branches", {}).get(br)
if not b: sys.exit(0)
if "version" in b:
    print(b["version"], end=""); sys.exit(0)
t = b.get("track", "")
m = re.match(r"open_latest\[(\d+)\]$", t)
if m:
    lst = c.get("open_latest", [])
    i = int(m.group(1))
    if i < len(lst): print(lst[i], end="")
'
}

catalog_branch_field() {
    # $1=branch $2=field(kmod|support|note)
    printf '%s' "$CATALOG_JSON" | BR="$1" FLD="$2" python3 -c '
import sys, json, os
c = json.load(sys.stdin)
b = c.get("branches", {}).get(os.environ["BR"], {})
print(b.get(os.environ["FLD"], ""), end="")
'
}

catalog_branch_names() {
    printf '%s' "$CATALOG_JSON" | python3 -c '
import sys, json
c = json.load(sys.stdin)
for k in c.get("branches", {}): print(k)
'
}

catalog_open_latest() {
    printf '%s' "$CATALOG_JSON" | python3 -c '
import sys, json
c = json.load(sys.stdin)
for v in c.get("open_latest", []): print(v)
'
}

# Map an NVIDIA chip codename (e.g. GP107) to a recommended branch via
# chip_map, longest-prefix first. Echoes the branch name or nothing.
catalog_chip_branch() {
    printf '%s' "$CATALOG_JSON" | CODE="$1" python3 -c '
import sys, json, os
c = json.load(sys.stdin)
code = os.environ["CODE"].upper()
cm = c.get("chip_map", {})
for L in (3, 2, 1):
    if len(code) >= L and code[:L] in cm:
        print(cm[code[:L]], end=""); break
'
}

# Default kernel-module flavor for a driver version when nothing else
# decides it: proprietary below 515 (no open variant), open at/above.
auto_kmod_for_version() {
    local major="${1%%.*}"
    if [ "$major" -ge 515 ] 2>/dev/null; then echo "open"; else echo "proprietary"; fi
}

# ─────────────────────────────────────────────────────────────────────────
# GPU detection — chip codename + recommended branch from lspci
# ─────────────────────────────────────────────────────────────────────────
DETECTED_CODENAME=""
DETECTED_NAME=""
DETECTED_BRANCH=""
DETECTED_DEVICE_ID=""
DETECTED_UNCLASSIFIED=false
DETECTED_LEGACY_UNSUPPORTED=false   # Fermi/Tesla: recognized, but no catalog branch
# Detect an installed NVIDIA GPU and recommend a branch.
#
# Presence comes from /sys (vendor 0x10de + display class 0x03xx), so it works
# even when lspci is absent. A chip codename — needed for a precise branch via
# chip_map — is best-effort from lspci: a card newer than the host's PCI ID
# database prints as "NVIDIA Corporation Device <id>" with NO codename (e.g. a
# Blackwell 10de:2bb1 on an older pci.ids). In that "present but unclassified"
# case we default to the latest OPEN driver, which is correct for anything
# newer than the database (Turing and up). Returns 0 if any NVIDIA display GPU
# is present (classified or not), 1 only if none is found.
detect_gpu() {
    local d v cls dev=""
    for d in /sys/bus/pci/devices/*; do
        [ -r "$d/vendor" ] && [ -r "$d/class" ] || continue
        v=$(cat "$d/vendor" 2>/dev/null) || continue
        [ "$v" = "0x10de" ] || continue
        cls=$(cat "$d/class" 2>/dev/null)
        case "$cls" in 0x03*) dev="$d"; break ;; esac   # 0300 VGA / 0302 3D
    done
    [ -n "$dev" ] || return 1
    DETECTED_DEVICE_ID=$(cat "$dev/device" 2>/dev/null | sed 's/^0x//')

    # Best-effort codename + marketing name from lspci (when present and the
    # chip is in the local PCI ID database).
    if command -v lspci >/dev/null 2>&1; then
        local line
        line=$(lspci -nn -d 10de: 2>/dev/null | grep -iE 'VGA|3D|Display' | head -1)
        [ -n "$line" ] || line=$(lspci -nn -d 10de: 2>/dev/null | head -1)
        DETECTED_CODENAME=$(printf '%s' "$line" \
            | sed -nE 's/.*NVIDIA Corporation ([A-Z]{1,2}[0-9]+[A-Z]?).*/\1/p')
        DETECTED_NAME=$(printf '%s' "$line" \
            | grep -oE '\[[^]]+\]' | grep -E '[A-Za-z]' | grep -viE '10de:' | head -1 | tr -d '[]')
    fi
    [ -n "$DETECTED_NAME" ] || DETECTED_NAME="NVIDIA GPU [10de:${DETECTED_DEVICE_ID}]"

    [ -n "$DETECTED_CODENAME" ] && DETECTED_BRANCH=$(catalog_chip_branch "$DETECTED_CODENAME")
    if [ -z "$DETECTED_BRANCH" ]; then
        case "$DETECTED_CODENAME" in
            GF*|G8*|G9*|GT2*)
                # Fermi/Tesla (G8x/G9x/GT2xx): recognized, but no longer a
                # catalog branch — those drivers don't cross-compile against
                # modern kernels unpatched. No recommendation; the user must
                # bring a patched .run via --custom-run / --run-url.
                DETECTED_LEGACY_UNSUPPORTED=true ;;
            *)
                # Present but unclassifiable (newer than the PCI DB) → newest open.
                DETECTED_BRANCH="latest"
                DETECTED_UNCLASSIFIED=true ;;
        esac
    fi
    return 0
}

# ─────────────────────────────────────────────────────────────────────────
# --list
# ─────────────────────────────────────────────────────────────────────────
# The catalog body: open drivers (all open-module) + legacy branches with a
# MODULES column. Used by --list (print_catalog) to show the full matrix and
# the open/proprietary flavor. The interactive picker renders its own numbered
# menu (run_interactive_picker), so no "recommended" marking is needed here.
print_catalog_body() {
    echo "Open drivers (Turing and newer — open kernel modules):"
    printf "  %-12s %-11s %s\n" "VERSION" "MODULES" "SELECT"
    local v first=true
    while IFS= read -r v; do
        [ -z "$v" ] && continue
        if $first; then
            printf "  %-12s %-11s %s\n" "$v" "open" "--branch=latest"
            first=false
        else
            printf "  %-12s %-11s %s\n" "$v" "open" "--driver=$v"
        fi
    done < <(catalog_open_latest)
    echo ""
    echo "Legacy branches (last driver for a card series TrueNAS dropped):"
    printf "  %-14s %-12s %-12s %s\n" "BRANCH" "VERSION" "MODULES" "SUPPORT"
    local b ver kmod sup
    while IFS= read -r b; do
        [ "$b" = "latest" ] && continue
        ver=$(catalog_branch_version "$b")
        kmod=$(catalog_branch_field "$b" kmod)
        sup=$(catalog_branch_field "$b" support)
        printf "  %-14s %-12s %-12s %s\n" "$b" "${ver:-?}" "$kmod" "$sup"
    done < <(catalog_branch_names)
}

# Interactive numbered picker. Builds a menu from the catalog (open trains
# newest-per-major, then legacy branches), preselects the card-detected
# recommendation, and reads one choice. Sets SELECTED_BRANCH or TARGET_NV_VER
# in caller scope. $1 = recommended branch (may be empty if no card detected).
# A pure integer is a menu index; an X.Y[.Z] string is an exact version; any
# other word is accepted as a branch name (back-compat with the old prompt).
run_interactive_picker() {
    local rec="${1:-}"
    local -a m_label m_ver m_kmod m_branch m_note
    local v first=true major def_idx="" i=0 n mark

    # Open trains (open_latest is newest-per-major). First entry is branch "latest".
    while IFS= read -r v; do
        [ -z "$v" ] && continue
        if $first; then
            m_label+=("latest"); m_ver+=("$v"); m_kmod+=("open"); m_branch+=("latest"); m_note+=("")
            first=false
        else
            major="${v%%.*}"
            m_label+=("train ${major}"); m_ver+=("$v"); m_kmod+=("open"); m_branch+=(""); m_note+=("")
        fi
    done < <(catalog_open_latest)

    # Legacy branches.
    local b ver kmod sup
    while IFS= read -r b; do
        [ "$b" = "latest" ] && continue
        ver=$(catalog_branch_version "$b")
        kmod=$(catalog_branch_field "$b" kmod)
        sup=$(catalog_branch_field "$b" support)
        m_label+=("$b"); m_ver+=("$ver"); m_kmod+=("$kmod"); m_branch+=("$b")
        if [ "$sup" = "best-effort" ]; then m_note+=("best-effort, needs patched .run"); else m_note+=(""); fi
    done < <(catalog_branch_names)

    n="${#m_label[@]}"
    echo ""
    echo "Choose a driver:"
    for ((i=0; i<n; i++)); do
        mark="${m_note[$i]}"
        if [ -n "$rec" ] && [ "${m_branch[$i]}" = "$rec" ]; then
            def_idx="$((i+1))"
            mark="recommended${mark:+ · $mark}"
        fi
        printf "  %2d) %-12s %-11s %-12s %s\n" \
            "$((i+1))" "${m_label[$i]}" "${m_ver[$i]}" "${m_kmod[$i]}" "$mark"
    done
    echo "  (or type an exact X.Y.Z version)"

    local prompt reply
    if [ -n "$def_idx" ]; then prompt="Selection [${def_idx}] (press Enter for the recommended default): "
    else prompt="Selection (number or X.Y.Z): "; fi
    printf "%s" "$prompt"
    read -r reply </dev/tty || true
    [ -z "$reply" ] && reply="$def_idx"
    [ -n "$reply" ] || { echo "ERROR: no selection and no recommendation to default to." >&2; exit 1; }

    if grep -qE '^[0-9]+$' <<< "$reply"; then
        if [ "$reply" -lt 1 ] || [ "$reply" -gt "$n" ]; then
            echo "ERROR: selection out of range: $reply (1-$n)" >&2; exit 1
        fi
        i="$((reply-1))"
        if [ -n "${m_branch[$i]}" ]; then SELECTED_BRANCH="${m_branch[$i]}"
        else TARGET_NV_VER="${m_ver[$i]}"; SELECTED_BRANCH=""; fi
    elif grep -qE '^[0-9]+\.[0-9]+(\.[0-9]+)?$' <<< "$reply"; then
        TARGET_NV_VER="$reply"; SELECTED_BRANCH=""
    else
        SELECTED_BRANCH="$reply"
    fi
}

# Prompt for the kernel-module flavor when the .run ships both (515+). $1 =
# driver version, $2 = recommended default (open|proprietary). Echoes the
# chosen flavor on stdout; all UI goes to stderr so $(prompt_kmod ...) captures
# only the answer. An unrecognized reply keeps the recommended default.
prompt_kmod() {
    local ver="$1" def="$2" reply def_num reason
    if [ "$def" = "open" ]; then def_num=1; reason="recommended for Turing and newer"
    else def_num=2; reason="recommended for this card"; fi
    {
        echo ""
        echo "Driver ${ver} ships both module flavors:"
        if [ "$def" = "open" ]; then
            echo "  1) open         <- ${reason}"
            echo "  2) proprietary"
        else
            echo "  1) open"
            echo "  2) proprietary  <- ${reason}"
        fi
        printf "Modules [%d] (press Enter for the recommended default): " "$def_num"
    } >&2
    read -r reply </dev/tty || true
    [ -z "$reply" ] && reply="$def_num"
    case "$reply" in
        1|open)        echo "open" ;;
        2|proprietary) echo "proprietary" ;;
        *)             echo "$def" ;;
    esac
}

print_catalog() {
    echo "=== NVIDIA driver catalog ==="
    echo ""
    print_catalog_body
    echo ""
    echo "  modules: open = Turing+ (auto-derived); proprietary = legacy branches."
    echo "           override with --kmod=open|proprietary"
    echo "  supported   = builds against TrueNAS's current kernel"
    echo "  best-effort = won't cross-compile unpatched; bring --custom-run=PATH"
    echo ""
    echo "Install examples:"
    echo "  sudo install-nvidia-driver.sh --branch=legacy-580"
    echo "  sudo install-nvidia-driver.sh --driver=$(catalog_open_latest | head -1)"
    echo "  sudo install-nvidia-driver.sh --custom-run=/path/to/patched.run"
}

# Directory of the registered nvidia-preinit-driver.sh: the persist dir of
# the current install. Empty when none is registered. A verbatim copy lives
# in uninstall-nvidia-driver.sh; test-stock-backup-guards.sh checks they match.
registered_persist_dir() {
    command -v midclt >/dev/null 2>&1 || return 0
    midclt call initshutdownscript.query 2>/dev/null | python3 -c "
import sys, json, os
try:
    for s in json.load(sys.stdin):
        cmd = (s.get('command') or '').split()
        if cmd and cmd[0].endswith('/nvidia-preinit-driver.sh'):
            print(os.path.dirname(cmd[0])); break
except Exception:
    pass" 2>/dev/null || true
}

# ─────────────────────────────────────────────────────────────────────────
# Persist-dir resolution (verbatim copy — keep in sync with siblings)
# ─────────────────────────────────────────────────────────────────────────
resolve_persist_dir() {
    PERSIST_DIR=""
    local d p
    local -a existing=() pools=() choices=()
    local header n i

    if [ -n "${PERSIST_PATH:-}" ]; then PERSIST_DIR="$PERSIST_PATH"; return 0; fi
    if [ -n "${POOL_NAME:-}" ]; then PERSIST_DIR="/mnt/${POOL_NAME}/.config/nvidia-gpu"; return 0; fi

    for d in /mnt/*/.config/nvidia-gpu; do
        [ -d "$d" ] && existing+=("$d")
    done
    while IFS= read -r p; do
        [ -n "$p" ] && [ "$p" != "boot-pool" ] && pools+=("$p")
    done < <(zpool list -H -o name 2>/dev/null)

    if [ "${#pools[@]}" -eq 0 ]; then
        echo "ERROR: no data pool found (only boot-pool). Pass --pool=NAME or --persist-path=PATH." >&2
        return 1
    fi
    if [ "${#existing[@]}" -eq 1 ]; then
        PERSIST_DIR="${existing[0]}"; echo "Using existing nvidia-gpu config: $PERSIST_DIR"; return 0
    fi
    if [ "${#existing[@]}" -eq 0 ] && [ "${#pools[@]}" -eq 1 ]; then
        PERSIST_DIR="/mnt/${pools[0]}/.config/nvidia-gpu"; echo "Auto-selected pool: ${pools[0]} → $PERSIST_DIR"; return 0
    fi
    if [ "${#existing[@]}" -gt 1 ]; then
        header="Found existing nvidia-gpu configs on multiple pools:"; choices=("${existing[@]}")
    else
        header="No existing nvidia-gpu config. Multiple data pools available:"
        for p in "${pools[@]}"; do choices+=("/mnt/${p}/.config/nvidia-gpu"); done
    fi
    if ! { : </dev/tty; } 2>/dev/null; then
        echo "ERROR: $header" >&2
        echo "       No controlling terminal for prompt. Pass --pool=NAME or --persist-path=PATH." >&2
        return 1
    fi
    echo "$header"
    for i in "${!choices[@]}"; do echo "  [$((i+1))] ${choices[$i]}"; done
    while true; do
        printf "Pick one (1-%d): " "${#choices[@]}"
        read -r n </dev/tty || return 1
        if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#choices[@]}" ]; then
            PERSIST_DIR="${choices[$((n-1))]}"; echo "Selected: $PERSIST_DIR"; return 0
        fi
        echo "  Invalid. Enter 1-${#choices[@]}."
    done
}

# ─────────────────────────────────────────────────────────────────────────
# Stage build + management helpers into PERSIST_DIR/scripts so the user can
# rebuild / uninstall without re-running the curl one-liner.
# ─────────────────────────────────────────────────────────────────────────
stage_build_helpers() {
    local stage_dir="${PERSIST_DIR}/scripts"
    if_real mkdir -p "$stage_dir"
    local f
    for f in build-on-host.sh build-nvidia-sysext.sh uninstall-nvidia-driver.sh recover-stock-nvidia.sh; do
        if [ -n "${SCRIPT_DIR:-}" ] && [ -f "${SCRIPT_DIR}/${f}" ]; then
            if_real cp "${SCRIPT_DIR}/${f}" "${stage_dir}/${f}"
        else
            if $DRY_RUN; then
                echo "[dry-run] would: fetch ${f} from release ${RESOLVED_TAG:-<none>} to ${stage_dir}/${f}" >&2
            else
                fetch_release_asset "${f}" "${stage_dir}/${f}" \
                    || { echo "ERROR: failed to download helper: $f" >&2; return 1; }
            fi
        fi
        if_real chmod 0755 "${stage_dir}/${f}"
    done
    printf '%s\n' "$stage_dir"
}

build_driver_sysext_on_host() {
    local nvidia_ver="$1" truenas_ver="$2" stage_dir="$3"
    local codename out_dir built_raw
    codename=$(resolve_truenas_codename "$truenas_ver")
    out_dir="${PERSIST_DIR}/build"
    if_real mkdir -p "$out_dir"
    built_raw="${out_dir}/nvidia.raw"

    local args=(
        --nvidia-version="$nvidia_ver"
        --truenas-version="$truenas_ver"
        --kernel-module-type="$KMOD_TYPE"
        --cache-dir="${PERSIST_DIR}/cache"
        --scripts-dir="$stage_dir"
        --out="$built_raw"
        --log-dir="${PERSIST_DIR}/logs"
    )
    [ -n "$codename" ] && args+=(--truenas-codename="$codename")
    [ -n "$CUSTOM_RUN" ] && args+=(--run-file="$CUSTOM_RUN")

    if $DRY_RUN; then
        echo "[dry-run] would: ${stage_dir}/build-on-host.sh ${args[*]}" >&2
        echo "[dry-run] would: produce $built_raw" >&2
        printf '%s\n' "$built_raw"
        return 0
    fi
    "${stage_dir}/build-on-host.sh" "${args[@]}" >&2 \
        || { echo "ERROR: build-on-host.sh failed" >&2; return 1; }
    [ -f "$built_raw" ] \
        || { echo "ERROR: build-on-host claimed success but $built_raw is missing" >&2; return 1; }
    printf '%s\n' "$built_raw"
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-}")" 2>/dev/null && pwd || true)"

# ─────────────────────────────────────────────────────────────────────────
# Read-only check mode (driver-only)
# ─────────────────────────────────────────────────────────────────────────
do_check() {
    local pass=0 warn=0 fail=0
    local -a status_lines=() hint_lines=()
    record_pass() { status_lines+=("  [OK] $1"); pass=$((pass+1)); }
    record_warn() { status_lines+=("  [--] $1"); warn=$((warn+1)); [ -n "${2:-}" ] && hint_lines+=("       → $2"); }
    record_fail() { status_lines+=("  [!!] $1"); fail=$((fail+1)); [ -n "${2:-}" ] && hint_lines+=("       → $2"); }

    echo "=== install-nvidia-driver status ==="
    echo ""

    # awk reads all of its input: an early-exiting grep -q would SIGPIPE
    # the command, and pipefail would turn a match into a failure.
    if systemd-sysext list 2>/dev/null | awk '$1 == "nvidia" {f = 1} END {exit !f}'; then
        record_pass "Sysext 'nvidia' merged into /usr"
    else
        record_fail "Sysext 'nvidia' not merged" "the driver sysext isn't active — re-run install"
    fi

    local sysext_drv="" runtime_drv=""
    if command -v unsquashfs >/dev/null 2>&1 && [ -f "$LIVE_NVIDIA" ]; then
        sysext_drv=$(read_raw_driver_version "$LIVE_NVIDIA")
    fi
    if command -v nvidia-smi >/dev/null 2>&1; then
        runtime_drv=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1 | tr -d '[:space:]' || true)
    fi
    # nvidia-smi prints its errors on stdout ("Failed to initialize NVML:
    # Driver/library version mismatch"), so only a version number counts.
    [[ "$runtime_drv" =~ ^[0-9]+(\.[0-9]+)+$ ]] || runtime_drv=""
    # The kernel module that is actually loaded; it stays the previous
    # driver's until the reboot after an install.
    local loaded_drv=""
    loaded_drv=$(cat /sys/module/nvidia/version 2>/dev/null || true)
    if [ -n "$sysext_drv" ] && [ -n "$runtime_drv" ]; then
        if [ "$sysext_drv" = "$runtime_drv" ]; then
            record_pass "Driver versions match: sysext=${sysext_drv}, runtime=${runtime_drv}"
        elif [ "$runtime_drv" = "$loaded_drv" ] \
            && [[ " $(raw_module_kernels "$LIVE_NVIDIA") " == *" $(uname -r) "* ]]; then
            # First boot after a TrueNAS update: PREINIT put the custom driver
            # in place on disk and left the stock one running.
            record_warn "Reboot pending: ${sysext_drv} is in place, ${runtime_drv} still runs" \
                "reboot to switch to ${sysext_drv}"
        else
            record_fail "Driver mismatch: sysext=${sysext_drv} but runtime=${runtime_drv}" \
                "reboot to load the new kernel module from the sysext"
        fi
    elif [ -n "$sysext_drv" ] && [ -n "$loaded_drv" ] && [ "$sysext_drv" != "$loaded_drv" ]; then
        # The new userspace meets the old module. That clears at the reboot
        # only if the sysext ships modules for this kernel; after a TrueNAS
        # update that changed the kernel it does not, and only a rebuild helps.
        local kver
        kver=$(uname -r)
        if [[ " $(raw_module_kernels "$LIVE_NVIDIA") " == *" ${kver} "* ]]; then
            record_warn "Reboot pending: sysext=${sysext_drv}, loaded kernel module=${loaded_drv}" \
                "reboot to load the new kernel module from the sysext (nvidia-smi fails until then)"
        else
            record_fail "Sysext driver ${sysext_drv} has no kernel modules for ${kver} (loaded module: ${loaded_drv})" \
                "TrueNAS changed the kernel; rebuild the driver: curl -fsSL ${RAW_BASE}/get.sh | sudo bash -s -- --rebuild"
        fi
    elif [ -n "$sysext_drv" ]; then
        record_warn "Sysext driver=${sysext_drv}; could not query nvidia-smi" \
            "no GPU detected or driver not loaded — reboot may be required"
    else
        record_warn "Could not read sysext driver version" "unsquashfs missing or sysext unreadable"
    fi

    if lsmod 2>/dev/null | awk '$1 == "nvidia" {f = 1} END {exit !f}'; then
        record_pass "Kernel module 'nvidia' loaded"
    else
        record_fail "Kernel module 'nvidia' not loaded" \
            "reboot — a fresh install can't load a new module while the old one is in use"
    fi

    if [ -n "${PERSIST_DIR:-}" ] && [ -d "${PERSIST_DIR}" ]; then
        record_pass "Persistent config at ${PERSIST_DIR}"
    else
        record_fail "No persistent config under /mnt/*/.config/nvidia-gpu/" \
            "re-run install with --pool=NAME or --persist-path=PATH"
    fi
    if [ -n "${PERSIST_DIR:-}" ] && [ -f "${PERSIST_DIR}/nvidia.raw" ]; then
        record_pass "Custom-driver backup ${PERSIST_DIR}/nvidia.raw present"
        # After a TrueNAS update that changed the kernel, PREINIT leaves the
        # stock driver active, and every check above passes on that one.
        local custom_kernels
        custom_kernels=$(raw_module_kernels "${PERSIST_DIR}/nvidia.raw")
        if [ -n "$custom_kernels" ] && [[ " ${custom_kernels} " != *" $(uname -r) "* ]]; then
            record_fail "Custom driver was built for kernel ${custom_kernels}, not the running $(uname -r)" \
                "TrueNAS changed the kernel; rebuild the driver: curl -fsSL ${RAW_BASE}/get.sh | sudo bash -s -- --rebuild"
        fi
    elif [ -n "${PERSIST_DIR:-}" ]; then
        record_fail "Custom-driver backup ${PERSIST_DIR}/nvidia.raw missing" "re-run install"
    fi
    local d
    local -a other_raws=()
    for d in /mnt/*/.config/nvidia-gpu; do
        [ -f "${d}/nvidia.raw" ] && [ "$d" != "${PERSIST_DIR%/}" ] && other_raws+=("${d}/nvidia.raw")
    done
    if [ "${#other_raws[@]}" -gt 0 ]; then
        record_warn "Custom nvidia.raw on other pools, not used by PREINIT: ${other_raws[*]}" \
            "delete the ones left over from an earlier install"
    fi
    if [ -n "${PERSIST_DIR:-}" ] && [ -f "${PERSIST_DIR}/nvidia-original.raw" ]; then
        local backup_problem
        backup_problem=$(stock_backup_problem "${PERSIST_DIR}/nvidia-original.raw")
        if [ -z "$backup_problem" ]; then
            record_pass "Stock backup ${PERSIST_DIR}/nvidia-original.raw present (kernel $(uname -r))"
        else
            record_warn "Stock backup ${PERSIST_DIR}/nvidia-original.raw is stale (kernel modules for: ${backup_problem#stale:}; running: $(uname -r))" \
                "refresh the stale stock backup (usually from this boot environment's pristine snapshot, with no download): curl -fsSL ${RAW_BASE}/scripts/recover-stock-nvidia.sh | sudo bash"
        fi
    elif [ -n "${PERSIST_DIR:-}" ]; then
        record_warn "No stock backup ${PERSIST_DIR}/nvidia-original.raw" \
            "you may be unable to recover stock — run recover-stock-nvidia.sh"
    fi
    if [ -n "${PERSIST_DIR:-}" ] && [ -x "${PERSIST_DIR}/nvidia-preinit-driver.sh" ]; then
        record_pass "PREINIT helper staged + executable"
    elif [ -n "${PERSIST_DIR:-}" ]; then
        record_fail "PREINIT helper missing in ${PERSIST_DIR}" "re-run install"
    fi

    if command -v midclt >/dev/null 2>&1; then
        local entry when enabled
        entry=$(midclt call initshutdownscript.query 2>/dev/null | python3 -c "
import sys, json
try:
    for s in json.load(sys.stdin):
        h = (s.get('command') or '') + ' ' + (s.get('script') or '')
        if 'nvidia-preinit-driver' in h:
            print(f\"{s.get('when','?')}|{s.get('enabled','?')}\"); break
except Exception:
    pass" 2>/dev/null || true)
        if [ -z "$entry" ]; then
            record_fail "No PREINIT entry registered for nvidia-preinit-driver" "re-run install"
        else
            IFS='|' read -r when enabled <<<"$entry"
            if [ "$when" = "PREINIT" ] && [ "$enabled" = "True" ]; then
                record_pass "PREINIT 'nvidia-preinit-driver' registered (PREINIT, enabled)"
            else
                record_warn "PREINIT entry state: when=${when}, enabled=${enabled}" "re-run install to normalize"
            fi
        fi
    else
        record_warn "midclt not available — skipping middleware check" "this script must run on TrueNAS SCALE"
    fi

    echo "Checks: ${pass} pass, ${warn} warn, ${fail} fail"
    echo ""
    printf '%s\n' "${status_lines[@]}"
    if [ "${#hint_lines[@]}" -gt 0 ]; then echo ""; printf '%s\n' "${hint_lines[@]}"; fi
    [ "$fail" -eq 0 ]
}

# ─────────────────────────────────────────────────────────────────────────
# Entry: --list / --check short-circuits
# ─────────────────────────────────────────────────────────────────────────
if $LIST_MODE; then
    # A pinned release (get.sh always pins one) lists its own catalog.
    [ -z "$RELEASE_TAG" ] || resolve_release_for_install
    load_catalog
    print_catalog
    exit 0
fi

[ "$(id -u 2>/dev/null)" = "0" ] || { echo "ERROR: must run as root" >&2; exit 1; }
command -v unsquashfs >/dev/null 2>&1 || { echo "ERROR: unsquashfs not found (squashfs-tools)" >&2; exit 1; }

if $CHECK_MODE; then
    # Check the install PREINIT runs from, without prompting; the usual
    # lookup only when nothing is registered or a pool was named.
    PERSIST_DIR=""
    [ -n "${PERSIST_PATH}${POOL_NAME}" ] || PERSIST_DIR="$(registered_persist_dir)"
    [ -n "$PERSIST_DIR" ] || resolve_persist_dir 2>/dev/null || PERSIST_DIR=""
    do_check
    exit $?
fi

# ─────────────────────────────────────────────────────────────────────────
# Resolve target driver version + kernel-module flavor.
# Precedence: --driver-sysext (skip) > --custom-run > --driver > --branch >
#             interactive (detect card → recommend).
# ─────────────────────────────────────────────────────────────────────────
TARGET_NV_VER=""
SELECTED_BRANCH=""

# Decide which release supplies the tooling + catalog (sets RESOLVED_TAG /
# RELEASE_DL_BASE). Releases are tooling+catalog snapshots — they don't pin a
# driver — so this only governs where the scripts + catalog come from; driver
# selection stays card-detect / --branch / --driver / --custom-run.
resolve_release_for_install

# --run-url: fetch an arbitrary NVIDIA .run (a beta, or any version hosted
# anywhere) and treat it exactly like --custom-run from here on. Not tracked or
# smoke-tested — an explicit user escape hatch for installing anything.
if [ -n "$RUN_URL" ]; then
    _run_base=$(basename "${RUN_URL%%\?*}")
    case "$_run_base" in
        NVIDIA-Linux-x86_64-*.run) ;;
        *) echo "ERROR: --run-url must point to an NVIDIA-Linux-x86_64-<X.Y.Z>[-no-compat32].run (got '$_run_base')" >&2; exit 2 ;;
    esac
    _run_dir=$(mktemp -d "${TMPDIR:-/tmp}/nvidia-run.XXXXXX")
    CUSTOM_RUN="${_run_dir}/${_run_base}"
    if $DRY_RUN; then
        echo "[dry-run] would: curl -fL -o ${CUSTOM_RUN} ${RUN_URL}"
        : > "$CUSTOM_RUN"   # placeholder so version-parse + the file check proceed
    else
        echo "Downloading custom .run from ${RUN_URL} ..."
        curl -fL --retry 3 -o "$CUSTOM_RUN" "$RUN_URL" \
            || { echo "ERROR: failed to download --run-url: $RUN_URL" >&2; exit 1; }
        # Best-effort: NVIDIA's servers publish a .sha256sum sidecar; arbitrary
        # hosts may not, and the flag stays usable there (with a warning).
        # The hex guard keeps a soft-404 HTML page from reading as a mismatch.
        _sha_url="${RUN_URL%%\?*}.sha256sum"
        case "$RUN_URL" in *\?*) _sha_url="${_sha_url}?${RUN_URL#*\?}" ;; esac
        _expected=$(curl -fsSL --retry 3 --max-time 30 "$_sha_url" \
            | awk '{print $1; exit}' | tr '[:upper:]' '[:lower:]') || _expected=""
        if [[ "$_expected" =~ ^[0-9a-f]{64}$ ]]; then
            _actual=$(sha256sum "$CUSTOM_RUN" | awk '{print $1}')
            [ "$_expected" = "$_actual" ] || {
                echo "ERROR: SHA256 mismatch for --run-url download: expected ${_expected}, got ${_actual}" >&2
                exit 1
            }
            echo "SHA256 verified against ${_sha_url}"
            # Recorded next to the file so the build cache chain (rebuilds of
            # this version via build-on-host) re-verifies instead of trusting.
            printf '%s  %s\n' "$_expected" "$_run_base" > "${CUSTOM_RUN}.sha256"
        else
            echo "WARNING: no usable checksum sidecar at ${_sha_url}; proceeding unverified" >&2
        fi
    fi
fi

if [ -z "$DRIVER_SRC" ]; then
    load_catalog

    if [ -n "$CUSTOM_RUN" ]; then
        [ -f "$CUSTOM_RUN" ] || { echo "ERROR: --custom-run not found: $CUSTOM_RUN" >&2; exit 1; }
        TARGET_NV_VER=$(parse_nvidia_version_from_run_file "$CUSTOM_RUN")
        [ -n "$TARGET_NV_VER" ] || {
            echo "ERROR: cannot parse version from .run filename '$CUSTOM_RUN'" >&2
            echo "       Expected: NVIDIA-Linux-x86_64-<X.Y.Z>[-no-compat32].run" >&2
            exit 1
        }
        echo "Custom .run: $TARGET_NV_VER ($(basename "$CUSTOM_RUN"))"

    elif [ -n "$DRIVER_VER" ]; then
        grep -qE '^[0-9]+\.[0-9]+(\.[0-9]+)?$' <<< "$DRIVER_VER" \
            || { echo "ERROR: --driver must be X.Y.Z or X.Y (got: $DRIVER_VER)" >&2; exit 1; }
        TARGET_NV_VER="$DRIVER_VER"
        echo "Target driver (explicit): $TARGET_NV_VER"

    elif [ -n "$BRANCH" ]; then
        SELECTED_BRANCH="$BRANCH"

    else
        # Interactive: detect card, recommend a branch.
        echo "Detecting NVIDIA GPU..."
        if detect_gpu; then
            if $DETECTED_LEGACY_UNSUPPORTED; then
                echo "  Found: ${DETECTED_NAME:-$DETECTED_CODENAME} (chip ${DETECTED_CODENAME})"
                echo "  This is a Fermi/Tesla-era card. Its last driver (390.x / 340.x) does NOT"
                echo "  cross-compile against TrueNAS's modern kernel, so there's no catalog branch."
                echo "  To use it, supply a patched installer:  --custom-run=PATH  or  --run-url=URL"
                echo "  (see docs/legacy-cards.md). No driver is recommended automatically."
            elif $DETECTED_UNCLASSIFIED; then
                echo "  Found: ${DETECTED_NAME} (10de:${DETECTED_DEVICE_ID})"
                echo "  This chip isn't in the system's PCI ID database (it's newer than the DB),"
                echo "  so defaulting to the latest OPEN driver — correct for Turing and newer."
                echo "  If this is a pre-Turing card (Kepler/Maxwell/Pascal/Volta), pick a legacy branch below."
            else
                echo "  Found: ${DETECTED_NAME:-$DETECTED_CODENAME} (chip ${DETECTED_CODENAME})"
            fi
            [ -n "$DETECTED_BRANCH" ] && echo "  Recommended: --branch=${DETECTED_BRANCH}"
            SELECTED_BRANCH="$DETECTED_BRANCH"
        else
            echo "  No NVIDIA GPU detected (no 0x10de display device under /sys)."
        fi
        if { : </dev/tty; } 2>/dev/null; then
            INTERACTIVE_PICK=true
            run_interactive_picker "$SELECTED_BRANCH"
        elif [ -z "$SELECTED_BRANCH" ]; then
            echo "ERROR: no card detected and no controlling terminal to prompt." >&2
            echo "       Pass --branch=NAME or --driver=X.Y.Z (see --list)." >&2
            exit 1
        fi
        # No tty but a card was detected: proceed with the recommended branch.
    fi

    # If a branch was selected (flag or interactive), resolve it now.
    if [ -n "$SELECTED_BRANCH" ] && [ -z "$TARGET_NV_VER" ]; then
        TARGET_NV_VER=$(catalog_branch_version "$SELECTED_BRANCH")
        [ -n "$TARGET_NV_VER" ] || {
            echo "ERROR: unknown branch '$SELECTED_BRANCH'. Run --list for valid branches." >&2
            exit 1
        }
        echo "Branch '$SELECTED_BRANCH' → driver $TARGET_NV_VER"

        # best-effort branches: confirm before the long build.
        sup=$(catalog_branch_field "$SELECTED_BRANCH" support)
        if [ "$sup" = "best-effort" ]; then
            echo ""
            echo "WARNING: '$SELECTED_BRANCH' (driver $TARGET_NV_VER) is BEST-EFFORT."
            echo "  This branch does not cross-compile against TrueNAS's current kernel"
            echo "  without patches. The on-host build will very likely fail unless you"
            echo "  supply a patched installer:  --custom-run=/path/to/patched.run"
            echo "  See docs/legacy-cards.md."
            echo ""
            if ! $FORCE && ! $ASSUME_YES; then
                if { : </dev/tty; } 2>/dev/null; then
                    printf "Continue anyway? [y/N]: "; read -r yn </dev/tty || yn=""
                    case "$yn" in [Yy]*) ;; *) echo "Aborted."; exit 1 ;; esac
                else
                    echo "ERROR: refusing best-effort branch non-interactively. Pass --yes or --force." >&2
                    exit 1
                fi
            fi
        fi
    fi

    # ── Derive kernel-module flavor ──
    # --kmod wins. Otherwise compute the recommended default (branch kmod, else
    # version-based). In the interactive picker, when the .run ships both
    # flavors (515+), offer the choice with that default preselected; legacy
    # branches are proprietary-only so there's nothing to ask.
    if [ -z "$KMOD_TYPE" ]; then
        _default_kmod=""
        if [ -n "$SELECTED_BRANCH" ]; then
            _default_kmod=$(catalog_branch_field "$SELECTED_BRANCH" kmod)
        fi
        [ -n "$_default_kmod" ] || _default_kmod=$(auto_kmod_for_version "$TARGET_NV_VER")

        _kmajor="${TARGET_NV_VER%%.*}"
        if $INTERACTIVE_PICK && [ "$_kmajor" -ge 515 ] 2>/dev/null \
               && { : </dev/tty; } 2>/dev/null; then
            KMOD_TYPE=$(prompt_kmod "$TARGET_NV_VER" "$_default_kmod")
        else
            KMOD_TYPE="$_default_kmod"
        fi
    fi
    echo "Kernel modules: $KMOD_TYPE"

    # ── Safety: open modules need Turing+ and a 515+ driver ──
    _major="${TARGET_NV_VER%%.*}"
    if [ "$KMOD_TYPE" = "open" ] && [ "$_major" -lt 515 ] 2>/dev/null; then
        echo "ERROR: open kernel modules don't exist before driver 515 (got $TARGET_NV_VER)." >&2
        echo "       Use --kmod=proprietary (the build forces this for legacy branches)." >&2
        $FORCE || exit 1
    fi
    if [ "$KMOD_TYPE" = "open" ] && [ -n "$DETECTED_CODENAME" ]; then
        case "$DETECTED_CODENAME" in
            GK*|GM*|GP*|GV*|GF*|G8*|G9*|GT2*)
                echo "ERROR: detected ${DETECTED_CODENAME} predates Turing — open modules are unsupported on it." >&2
                echo "       Use --kmod=proprietary, or --force to override." >&2
                $FORCE || exit 1 ;;
        esac
    fi
fi

# ─────────────────────────────────────────────────────────────────────────
# Resolve persist dir + ensure it exists
# ─────────────────────────────────────────────────────────────────────────
if [ -n "$PERSIST_PATH" ]; then
    PERSIST_PATH_REAL=$(realpath -m "$PERSIST_PATH" 2>/dev/null || echo "$PERSIST_PATH")
    if [[ ! "$PERSIST_PATH_REAL" =~ ^/mnt/[^/]+/\.config/nvidia-gpu/?$ ]]; then
        echo "ERROR: --persist-path must be /mnt/<pool>/.config/nvidia-gpu (got: ${PERSIST_PATH})" >&2
        echo "  The boot-time PREINIT only scans /mnt/*/.config/nvidia-gpu," >&2
        echo "  so any other location silently breaks persistence after a reboot/update." >&2
        exit 2
    fi
fi
resolve_persist_dir || exit 1
if_real mkdir -p "$PERSIST_DIR"

# ─────────────────────────────────────────────────────────────────────────
# Stock-backup pre-flight — needed so we can always revert to stock. Applies
# to every swap, including --driver-sysext (the source of the .raw doesn't
# change the fact that we're replacing the live stock driver).
# ─────────────────────────────────────────────────────────────────────────
if ! $SKIP_BACKUP_CHECK; then
    if [ ! -f "${PERSIST_DIR}/nvidia-original.raw" ]; then
        cat >&2 <<EOF
ERROR: ${PERSIST_DIR}/nvidia-original.raw not found.
       Refusing to swap nvidia.raw without a stock backup on hand.
       Run scripts/recover-stock-nvidia.sh first. It copies the stock
       nvidia.raw from this boot environment's pristine snapshot, with no
       download, and falls back to the official TrueNAS .update. Or pass
       --skip-backup-check if you accept the risk.
EOF
        exit 1
    fi
fi
# A stale backup (made before a TrueNAS update that changed the kernel) is as
# useless for getting back to stock as a missing one, and every restore path
# refuses it, so it gets the same refusal and the same override.
BACKUP_PROBLEM=$(stock_backup_problem "${PERSIST_DIR}/nvidia-original.raw")
if [ "${BACKUP_PROBLEM%%:*}" = "stale" ]; then
    if $SKIP_BACKUP_CHECK; then
        echo "WARN: ${PERSIST_DIR}/nvidia-original.raw is stale (kernel modules for: ${BACKUP_PROBLEM#stale:}; running: $(uname -r))." >&2
        echo "      Continuing because of --skip-backup-check; it cannot restore stock on this kernel until you refresh it with recover-stock-nvidia.sh." >&2
    else
        cat >&2 <<EOF
ERROR: ${PERSIST_DIR}/nvidia-original.raw is stale.
       It has kernel modules for: ${BACKUP_PROBLEM#stale:}
       This system runs kernel:   $(uname -r)
       It holds the stock driver of the TrueNAS version it was made on, so
       it cannot restore stock on this one. Refusing to swap nvidia.raw
       without a usable stock backup. Refresh it first (it usually copies
       the stock driver from this boot environment's pristine snapshot,
       with no download, and overwrites the stale backup):
         curl -fsSL ${RAW_BASE}/scripts/recover-stock-nvidia.sh | sudo bash
       Or pass --skip-backup-check if you accept the risk.
EOF
        exit 1
    fi
fi

# ─────────────────────────────────────────────────────────────────────────
# Acquire nvidia.raw: --driver-sysext > cached reuse > build on host.
# ─────────────────────────────────────────────────────────────────────────
if [ -n "$DRIVER_SRC" ]; then
    echo "Using pre-built driver sysext: $DRIVER_SRC (--driver-sysext; skipping build)"
else
    TARGET_TN_VER=$(detect_truenas_version || true)
    [ -n "$TARGET_TN_VER" ] || { echo "ERROR: cannot determine TrueNAS version for the build" >&2; exit 1; }
    echo "TrueNAS version: $TARGET_TN_VER"

    if ! $REBUILD && cache_valid_for_target "$TARGET_NV_VER"; then
        DRIVER_SRC="${PERSIST_DIR}/nvidia.raw"
        echo "Reusing cached driver sysext (driver=$TARGET_NV_VER, kernel=$(uname -r))"
        echo "  (pass --rebuild to force a fresh build)"
    else
        if $REBUILD; then
            echo "--rebuild given; ignoring any cached nvidia.raw"
        else
            echo "No valid cached nvidia.raw for driver=$TARGET_NV_VER + kernel=$(uname -r); building on host"
            echo "(first run takes ≈ 8 min; cached for subsequent installs)"
        fi
        STAGED_SCRIPTS_DIR=$(stage_build_helpers) || { echo "ERROR: failed to stage build helpers" >&2; exit 1; }
        DRIVER_SRC=$(build_driver_sysext_on_host "$TARGET_NV_VER" "$TARGET_TN_VER" "$STAGED_SCRIPTS_DIR") || exit 1
        echo "Built driver sysext: $DRIVER_SRC"
    fi
fi

if ! $DRY_RUN && [ ! -f "$DRIVER_SRC" ]; then
    echo "ERROR: driver sysext source not found: $DRIVER_SRC" >&2
    exit 1
fi

# ─────────────────────────────────────────────────────────────────────────
# /usr readonly tracking + cleanup trap
# ─────────────────────────────────────────────────────────────────────────
USR_WAS_WRITABLE=0
USR_DATASET=""
DRIVER_TMP=""
PREINIT_DRY_TMP=""

# GPU-release rollback state (mirrors install-mig-sysext.sh's hardened drain).
# The install frees the GPU before the swap — stops GPU-bound apps and toggles
# docker's nvidia runtime off. On a CLEAN finish we restore both (there's no
# post-reboot configure-mig here to do it, unlike the MIG flow). On an ABORT we
# roll them back so an interrupted install never leaves apps down / GPU off.
DOCKER_NVIDIA_DISABLED=0     # 1 once we toggled docker.nvidia off
DOCKER_NVIDIA_PRIOR=""       # docker.config.nvidia value captured before we touched it
SWAP_STARTED=0               # 1 once the sysext unmerge / driver swap has begun
STOPPED_APPS=""              # newline list of apps we successfully app.stop'd
STOPPING_APP=""              # app currently mid app.stop (set before, cleared after)
RESTART_FAILED_APPS=""       # newline list of apps whose app.start failed (stay stopped)
DOCKER_NVIDIA_RESTORE_FAILED=0   # 1 if putting docker.config.nvidia back failed

# Restore the docker nvidia toggle to its captured prior value. No-op if we
# never disabled it. Default to true if we somehow never read the prior value.
restore_docker_nvidia() {
    [ "$DOCKER_NVIDIA_DISABLED" = "1" ] || return 0
    local want="${DOCKER_NVIDIA_PRIOR:-true}"
    if midclt call -j docker.update "{\"nvidia\": ${want}}" >/dev/null 2>&1; then
        echo "  Restored docker.config.nvidia=${want}" >&2
    else
        echo "  WARN: could not restore docker.config.nvidia (set it manually)" >&2
        DOCKER_NVIDIA_RESTORE_FAILED=1
    fi
    DOCKER_NVIDIA_DISABLED=0
}

# Restart every app we stopped (STOPPED_APPS) plus any app caught mid-stop
# (STOPPING_APP). Must run AFTER restore_docker_nvidia — TrueNAS won't start a
# container while the nvidia toggle is off. Apps that fail to start are kept
# in RESTART_FAILED_APPS: TrueNAS does not start a stopped app at boot, so the
# final message lists them for the user to start after the reboot.
restart_stopped_apps() {
    local app
    while IFS= read -r app; do
        [ -n "$app" ] || continue
        if midclt call -j app.start "$app" >/dev/null 2>&1; then
            echo "  Restarted $app" >&2
        else
            echo "  WARN: could not restart $app; start it from the Apps UI" >&2
            RESTART_FAILED_APPS+="$app"$'\n'
        fi
    done <<< "$(printf '%s\n%s\n' "$STOPPED_APPS" "$STOPPING_APP")"
}

cleanup_tmp() {
    # Signal traps pass an explicit code (130/143): $? would be the status of
    # whatever command the signal interrupted, often 0, which would skip the
    # rollback below and exit 0.
    local rc=${1:-$?}
    # Disarm before doing anything: a trapped INT/TERM runs this handler and
    # then the EXIT trap runs it a second time, re-firing the non-idempotent
    # app restart below (app.start on already-running apps -> bogus "could not
    # restart" warnings + a doubled rollback banner). Disarming makes it run
    # exactly once; the exit "$rc" at the end also stops the script resuming
    # into the driver swap after a Ctrl-C, so an abort actually aborts.
    # INT/TERM are ignored (not reset to default) so a second Ctrl-C cannot
    # kill the rollback halfway and leave apps stopped.
    trap '' INT TERM
    trap - EXIT
    # Always put /usr back read-only if we left it writable.
    if [ "$USR_WAS_WRITABLE" = "1" ] && [ -n "$USR_DATASET" ]; then
        zfs set readonly=on "$USR_DATASET" 2>/dev/null || true
        USR_WAS_WRITABLE=0
    fi
    [ -n "${DRIVER_TMP:-}" ] && rm -f "$DRIVER_TMP"
    [ -n "${PREINIT_DRY_TMP:-}" ] && rm -f "$PREINIT_DRY_TMP"

    # Abnormal exit only — the clean-success path restores the GPU release
    # itself (in order, with its own messaging). Dry-run never sets the flags.
    if [ "$rc" -ne 0 ]; then
        if [ "$SWAP_STARTED" = "0" ]; then
            # Pre-swap: the stock/old driver is still intact and merged, so a
            # full rollback is safe. Toggle FIRST (apps won't start while off),
            # then restart everything we stopped.
            if [ "$DOCKER_NVIDIA_DISABLED" = "1" ] || [ -n "${STOPPED_APPS}${STOPPING_APP}" ]; then
                echo "" >&2
                echo "Install aborted before the driver swap — rolling back the GPU release..." >&2
                restore_docker_nvidia
                restart_stopped_apps
                STOPPED_APPS=""; STOPPING_APP=""   # clear after acting (matches the flag-reset idiom)
            fi
        else
            # Post-swap: the live driver may be half-swapped. Do NOT restart
            # apps onto it or re-enable the toggle; point at recovery instead.
            echo "" >&2
            echo "Install aborted AFTER the driver swap began — NOT restarting apps onto a" >&2
            echo "possibly half-swapped driver. Recover the stock driver first:" >&2
            if [ -x "${PERSIST_DIR:-}/scripts/recover-stock-nvidia.sh" ]; then
                echo "  sudo ${PERSIST_DIR}/scripts/recover-stock-nvidia.sh --install && sudo reboot" >&2
            else
                echo "  re-run the installer, or restore ${LIVE_NVIDIA}.bak, then reboot" >&2
            fi
            if [ -n "${STOPPED_APPS}${STOPPING_APP}" ]; then
                echo "  Apps left stopped (start them after recovery):" >&2
                printf '%s\n%s\n' "$STOPPED_APPS" "$STOPPING_APP" | sed '/^$/d;s/^/    /' >&2
            fi
        fi
    fi
    exit "$rc"
}
trap cleanup_tmp EXIT
trap 'cleanup_tmp 130' INT
trap 'cleanup_tmp 143' TERM

# ─────────────────────────────────────────────────────────────────────────
# Sanity-check the driver sysext contents.
# ─────────────────────────────────────────────────────────────────────────
if ! $DRY_RUN || [ -f "$DRIVER_SRC" ]; then
    if ! DRIVER_LISTING=$(unsquashfs -l "$DRIVER_SRC" 2>/dev/null); then
        echo "ERROR: unsquashfs -l failed on $DRIVER_SRC" >&2; exit 1
    fi
    # A here-string, not a pipe: the listing runs to thousands of lines, and
    # under pipefail an early grep exit can reject a good image (#132).
    if ! grep -q 'extension-release.nvidia$' <<< "$DRIVER_LISTING"; then
        echo "ERROR: $DRIVER_SRC missing extension-release.nvidia" >&2; exit 1
    fi
    NEW_DRIVER_VER=$(printf '%s\n' "$DRIVER_LISTING" \
        | grep -oE 'libnvidia-ml\.so\.[0-9]+\.[0-9]+\.[0-9]+' | head -1 | sed 's/^libnvidia-ml\.so\.//' || true)
    echo "Driver sysext version: ${NEW_DRIVER_VER:-unknown}"
fi

echo ""
echo "=== Install plan ==="
echo "Persist dir:    $PERSIST_DIR"
echo "Driver sysext:  $DRIVER_SRC"
echo "Kernel modules: ${KMOD_TYPE:-(pre-built sysext)}"
echo "Reboot:         REQUIRED after install"
echo ""

# Copy the built/supplied raw to persistent storage so TrueNAS updates can be
# survived by the PREINIT.
if [ "$DRIVER_SRC" -ef "${PERSIST_DIR}/nvidia.raw" ] 2>/dev/null; then
    $DRY_RUN || echo "Driver sysext already at ${PERSIST_DIR}/nvidia.raw (cache-reuse); skipping copy"
else
    if_real cp "$DRIVER_SRC" "${PERSIST_DIR}/nvidia.raw"
    $DRY_RUN || echo "Copied driver sysext to ${PERSIST_DIR}/nvidia.raw"
fi

# Stage the PREINIT helper BEFORE any /usr mutation so a failed fetch aborts early.
PREINIT_LOCAL="${PERSIST_DIR}/nvidia-preinit-driver.sh"
if $DRY_RUN; then
    PREINIT_DRY_TMP=$(mktemp -t nvidia-preinit-driver.XXXXXX.sh)
    PREINIT_STAGE="$PREINIT_DRY_TMP"
else
    PREINIT_STAGE="$PREINIT_LOCAL"
fi
if [ -n "${SCRIPT_DIR:-}" ] && [ -f "${SCRIPT_DIR}/nvidia-preinit-driver.sh" ]; then
    cp "${SCRIPT_DIR}/nvidia-preinit-driver.sh" "$PREINIT_STAGE"
    echo "Staged PREINIT helper from local checkout"
else
    echo "Staging PREINIT helper from release ${RESOLVED_TAG:-<none>}"
    fetch_release_asset "nvidia-preinit-driver.sh" "$PREINIT_STAGE" \
        || { echo "ERROR: failed to download PREINIT helper — aborting BEFORE system changes" >&2; exit 1; }
fi
if $DRY_RUN; then
    [ -s "$PREINIT_STAGE" ] || { echo "ERROR: PREINIT helper downloaded empty" >&2; exit 1; }
    echo "[dry-run] would: install staged preinit to ${PREINIT_LOCAL} (chmod 0755)"
else
    chmod 0755 "$PREINIT_LOCAL"
    echo "Staged: $PREINIT_LOCAL"
fi

# ─────────────────────────────────────────────────────────────────────────
# Free the GPU so the swap is clean: stop GPU-bound apps, then toggle the
# docker nvidia runtime off. (Mirrors install-mig-sysext.sh's drain block.)
# ─────────────────────────────────────────────────────────────────────────
echo ""
echo "Stopping GPU-bound apps to free the GPU..."
if $DRY_RUN; then
    echo "[dry-run] would: stop apps with use_gpu=true, then docker.update '{\"nvidia\": false}', wait for drain"
elif [ -x /usr/bin/nvidia-smi ]; then
    VALID_UUIDS=$(/usr/bin/nvidia-smi -L 2>/dev/null \
        | sed -nE 's/.*\(UUID:[[:space:]]*((GPU|MIG)-[^)]+)\).*/\1/p' || true)
    ALL_APPS=$(midclt call app.query 2>/dev/null | python3 -c "
import sys, json
try:
    for a in json.load(sys.stdin):
        n = a.get('name', ''); s = a.get('state', '')
        if n: print(f'{n}|{s}')
except Exception:
    pass" 2>/dev/null || true)
    GPU_APPS_INFO=""
    if [ -n "$ALL_APPS" ]; then
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            app="${line%|*}"; state="${line#*|}"
            config_json=$(midclt call app.config "$app" 2>/dev/null || true)
            is_gpu=$(printf '%s' "$config_json" | VALID_UUIDS="$VALID_UUIDS" python3 -c "
import sys, json, os
valid = set(os.environ.get('VALID_UUIDS', '').split())
try:
    d = json.load(sys.stdin)
    gpus = (d.get('resources', {}) or {}).get('gpus', {}) or {}
    sel = gpus.get('nvidia_gpu_selection', {}) or {}
    for slot, cfg in sel.items():
        if isinstance(cfg, dict):
            uuid = (cfg.get('uuid') or '').strip()
            if cfg.get('use_gpu') is True and uuid and uuid in valid:
                print('y'); break
except Exception:
    pass" 2>/dev/null || true)
            [ "$is_gpu" = "y" ] && GPU_APPS_INFO+="$app|$state"$'\n'
        done <<<"$ALL_APPS"
    fi
    if [ -z "$GPU_APPS_INFO" ]; then
        echo "  No GPU-bound apps found"
    else
        echo "  GPU-bound apps (will be stopped):"
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            IFS='|' read -r gapp gstate <<<"$line"; echo "    $gapp (state=$gstate)"
        done <<<"$GPU_APPS_INFO"
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            IFS='|' read -r app state <<<"$line"
            if [ "$state" != "RUNNING" ]; then echo "  $app: state=$state — no container to stop"; continue; fi
            # Mark in-flight before the blocking call so an abort mid-stop still
            # restarts it on rollback; record only on success (a cleanly-failed
            # stop left the app up, so it needs no restart).
            STOPPING_APP="$app"
            if run_with_elapsed_capture "  Stopping $app" midclt call -j app.stop "$app"; then
                echo "  Stopping $app... OK (${ELAPSED}s)"
                STOPPED_APPS+="$app"$'\n'
            else
                echo "  Stopping $app... WARN (${ELAPSED}s): $CAPTURED_OUT"
            fi
            STOPPING_APP=""
        done <<<"$GPU_APPS_INFO"
    fi
    echo "  Disabling nvidia toolkit for docker (belt-and-suspenders)..."
    DOCKER_NVIDIA_PRIOR=$(midclt call docker.config 2>/dev/null \
        | python3 -c "import sys,json; print('true' if json.load(sys.stdin).get('nvidia') else 'false')" 2>/dev/null || echo true)
    midclt call -j docker.update '{"nvidia": false}' >/dev/null \
        && DOCKER_NVIDIA_DISABLED=1 \
        || echo "  WARN: docker.update returned an error — middleware may be flapping"
    printf "  Waiting for GPU compute clients to release... 0s/30s"
    for attempt in $(seq 1 10); do
        # nvidia-smi can exit non-zero for benign reasons (MIG enabled, or a
        # transient driver/library version mismatch) while still printing the
        # compute-app rows. Under `set -o pipefail` that non-zero exit must NOT
        # turn into a second value: the old `... | wc -l || echo 0` appended "0"
        # after wc had already printed the count, yielding N="<count>\n0" — which
        # then aborted the install on `[ "$N" -eq 0 ]` (integer expression
        # expected). Count the digit-bearing (PID) lines and tolerate a non-zero
        # pipeline exit so N is always a single integer.
        N=$(/usr/bin/nvidia-smi --query-compute-apps=pid --format=csv,noheader 2>/dev/null | grep -c '[0-9]' || true)
        N=${N:-0}
        if [ "${N:-0}" -eq 0 ]; then printf "\r  GPU compute clients released                              \n"; break; fi
        # Fixed-width field clears the longer "0s/30s" placeholder line above;
        # a bare \r redraw would leave its tail ("...se... 0s/30s") on screen.
        printf "\r  %-52s" "Waiting for $N GPU process(es)... $((attempt * 3))s/30s"; sleep 3
    done
    if [ "${N:-0}" -gt 0 ]; then
        echo ""
        echo "  WARN: $N GPU process(es) still attached after 30s — continuing anyway (reboot clears stale state)."
    fi
else
    echo "  nvidia-smi missing; toggling docker.nvidia=false only (no drain check)"
    DOCKER_NVIDIA_PRIOR=$(midclt call docker.config 2>/dev/null \
        | python3 -c "import sys,json; print('true' if json.load(sys.stdin).get('nvidia') else 'false')" 2>/dev/null || echo true)
    midclt call -j docker.update '{"nvidia": false}' >/dev/null \
        && DOCKER_NVIDIA_DISABLED=1 \
        || echo "  WARN: docker.update returned an error"
fi

# ─────────────────────────────────────────────────────────────────────────
# Swap nvidia.raw on read-only /usr.
# ─────────────────────────────────────────────────────────────────────────
echo "Unmerging sysext..."
# Past this point the live driver is being replaced — an abort can no longer
# safely restart apps onto it (see cleanup_tmp's post-swap branch).
$DRY_RUN || SWAP_STARTED=1
if_real systemd-sysext unmerge

USR_DATASET=$(zfs list -H -o name /usr 2>/dev/null)
if ! $DRY_RUN && [ -z "$USR_DATASET" ]; then
    echo "ERROR: could not determine the ZFS dataset for /usr; aborting before driver swap" >&2
    exit 1
fi
echo "Setting ${USR_DATASET:-<usr>} writable..."
if_real zfs set readonly=off "$USR_DATASET"
$DRY_RUN || USR_WAS_WRITABLE=1

if $DRY_RUN; then
    echo "[dry-run] would: cp ${LIVE_NVIDIA} ${LIVE_NVIDIA}.bak (unless .bak already present)"
elif [ ! -f "${LIVE_NVIDIA}.bak" ]; then
    cp "$LIVE_NVIDIA" "${LIVE_NVIDIA}.bak" 2>/dev/null \
        && echo "Backed up current to ${LIVE_NVIDIA}.bak" || echo "WARN: could not back up to .bak"
fi
if_real cp "$DRIVER_SRC" "$LIVE_NVIDIA"
$DRY_RUN || echo "Installed custom nvidia.raw at $LIVE_NVIDIA"
if_real zfs set readonly=on "$USR_DATASET"
$DRY_RUN || USR_WAS_WRITABLE=0

echo "Ensuring /etc/extensions/nvidia.raw symlink..."
if_real mkdir -p /etc/extensions
if_real ln -sf "$LIVE_NVIDIA" /etc/extensions/nvidia.raw

echo "Re-merging sysext..."
# refresh, not merge: docker.update runs TrueNAS's nvidia handler, which does
# its own `systemd-sysext refresh`. -j above waits for that job, and refresh
# stays correct even if something else merged /usr in the meantime (a plain
# merge then fails with "Hierarchy '/usr' is already merged" and aborts the
# install after the driver swap).
if_real systemd-sysext refresh
if_real systemctl daemon-reload

# ─────────────────────────────────────────────────────────────────────────
# Register the driver PREINIT (restore custom nvidia.raw after a TrueNAS
# update + kernel-mismatch detection). Idempotent register-or-update.
# ─────────────────────────────────────────────────────────────────────────
echo ""
echo "Registering PREINIT entry..."
register_preinit() {
    local match_token="$1" cmd="$2" comment="$3" timeout="$4"
    local existing_id json
    export MATCH_TOKEN="$match_token"
    existing_id=$(midclt call initshutdownscript.query 2>/dev/null | python3 -c "
import sys, json, os
tok = os.environ['MATCH_TOKEN']
try:
    for s in json.load(sys.stdin):
        h = (s.get('command') or '') + ' ' + (s.get('script') or '')
        if tok in h: print(s['id'], end=''); break
except Exception:
    pass" 2>/dev/null)
    json="{\"type\": \"COMMAND\", \"command\": \"${cmd}\", \"when\": \"PREINIT\", \"enabled\": true, \"timeout\": ${timeout}, \"comment\": \"${comment}\"}"
    if $DRY_RUN; then
        if [ -n "$existing_id" ]; then echo "[dry-run] would: midclt call initshutdownscript.update ${existing_id} '${json}'"
        else echo "[dry-run] would: midclt call initshutdownscript.create '${json}'"; fi
    elif [ -n "$existing_id" ]; then
        echo "  Updating existing entry (id ${existing_id})"
        midclt call initshutdownscript.update "$existing_id" "$json" >/dev/null || echo "  WARN: PREINIT update failed"
    else
        echo "  Creating entry: ${cmd}"
        midclt call initshutdownscript.create "$json" >/dev/null || echo "  WARN: PREINIT create failed"
    fi
}
register_preinit "nvidia-preinit-driver" \
    "${PERSIST_DIR}/nvidia-preinit-driver.sh" \
    "Custom NVIDIA driver restore + kernel-mismatch detection" \
    180

# ─────────────────────────────────────────────────────────────────────────
# Done.
# ─────────────────────────────────────────────────────────────────────────
if $DRY_RUN; then
    echo ""
    echo "=== Dry-run complete; no system changes applied ==="
    echo "Re-run without --dry-run to apply."
    exit 0
fi

echo ""
echo "=== Verification ==="
systemd-sysext status || true
echo ""
OK=true
if [ -x /usr/bin/nvidia-smi ]; then
    echo "OK:   /usr/bin/nvidia-smi present (running driver still old until reboot)"
else
    echo "FAIL: /usr/bin/nvidia-smi not available — nvidia sysext may not be merged"
    OK=false
fi

echo ""
if $OK; then
    # Restore the GPU release we did before the swap: re-enable the docker
    # nvidia toggle (to its prior value) and restart the apps we stopped. Order
    # matters — the toggle must be back on before app.start, or TrueNAS no-ops
    # the start. There's no post-reboot configure-mig here to do this, so the
    # installer owns it. When a working driver was replaced, the new userspace
    # meets the old loaded kernel module until the reboot, so these restarts
    # (and docker itself) can fail; the message below says what to expect.
    if [ "$DOCKER_NVIDIA_DISABLED" = "1" ] || [ -n "$STOPPED_APPS" ]; then
        echo "Restoring GPU access (docker nvidia toggle + stopped apps)..."
        restore_docker_nvidia
        restart_stopped_apps
        echo ""
    fi
    INSTALLED_VER="${NEW_DRIVER_VER:-${TARGET_NV_VER:-unknown}}"
    # The module the running kernel has loaded. The swap only replaces files;
    # the old module stays loaded (in use) until the reboot.
    LOADED_KMOD_VER=$(cat /sys/module/nvidia/version 2>/dev/null || true)
    echo "=== Driver install complete: REBOOT REQUIRED ==="
    echo ""
    if [ -n "$LOADED_KMOD_VER" ] && [ "$LOADED_KMOD_VER" != "$INSTALLED_VER" ]; then
        cat <<EOF
Installed driver ${INSTALLED_VER}, but the loaded kernel module is still the
previous driver's (${LOADED_KMOD_VER}). The new module loads at the next boot.
Until you reboot, the new userspace does not work with the old module:

  - nvidia-smi fails with "Driver/library version mismatch".
  - GPU apps cannot use the GPU, and the whole TrueNAS Apps service can fail
    to start, not just GPU apps: the Apps page shows "Failed to start docker
    for Applications" and 'systemctl status docker' shows start-limit-hit.

All of this clears after the reboot.
EOF
    else
        echo "Installed driver ${INSTALLED_VER}. Its kernel module loads at the next boot."
    fi
    if [ -n "$RESTART_FAILED_APPS" ]; then
        echo ""
        echo "These GPU apps were stopped for the swap and could not be restarted."
        echo "They stay stopped after the reboot; start each one from the Apps UI, or:"
        printf '%s' "$RESTART_FAILED_APPS" | sed '/^$/d;s/^/  sudo midclt call -j app.start /'
    fi
    if [ "$DOCKER_NVIDIA_RESTORE_FAILED" = "1" ]; then
        echo ""
        echo "The docker NVIDIA setting could not be set back. After the reboot, run:"
        echo "  sudo midclt call -j docker.update '{\"nvidia\": ${DOCKER_NVIDIA_PRIOR:-true}}'"
    fi
    cat <<EOF

The PREINIT restores this driver after any future TrueNAS update.

Run: sudo reboot

After reboot, confirm:
  sudo nvidia-smi --query-gpu=driver_version --format=csv,noheader

To revert to stock later:
  sudo ${PERSIST_DIR}/scripts/uninstall-nvidia-driver.sh
EOF
else
    echo "=== Install completed with errors — see FAIL lines above ==="
    exit 1
fi
