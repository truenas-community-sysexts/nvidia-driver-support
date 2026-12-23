#!/usr/bin/env bash
# Recover the stock TrueNAS nvidia.raw of the running TrueNAS version and
# stage it as nvidia-original.raw, or restore it in place. Run as root on
# TrueNAS.
#
# Takes the first source that works:
#   1. the running boot environment's usr@pristine snapshot, which TrueNAS
#      takes right after an install or update (no download);
#   2. truenas-<version>.update in <persist>/cache, left there by an on-host
#      build, if it still matches its recorded .sha256;
#   3. the official .update (~2 GB), downloaded into a working dir on the
#      pool (not tmpfs).
# From a .update it peels the two-level squashfs to extract
#   /usr/share/truenas/sysext-extensions/nvidia.raw
#
# Usage:
#   sudo ./recover-stock-nvidia.sh                  # stage as nvidia-original.raw
#   sudo ./recover-stock-nvidia.sh --install        # also install over the current nvidia.raw
#   sudo ./recover-stock-nvidia.sh --download       # skip sources 1 and 2
#   sudo ./recover-stock-nvidia.sh --version=25.10.3.1   # another version's .update (skips 1)
#   sudo ./recover-stock-nvidia.sh --update-file=/path/to/preloaded.update
#   sudo ./recover-stock-nvidia.sh --keep-workdir   # leave the ~2 GB download in place
#   sudo ./recover-stock-nvidia.sh --pool=fast      # explicit pool (auto-detects + prompts otherwise)
#   sudo ./recover-stock-nvidia.sh --persist-path=/mnt/fast/.config/nvidia-gpu

set -euo pipefail

VERSION=""
UPDATE_FILE=""
DO_INSTALL=false
FORCE_DOWNLOAD=false
KEEP_WORKDIR=false
POOL_NAME=""
PERSIST_PATH=""

for arg in "$@"; do
    case "$arg" in
        --version=*) VERSION="${arg#*=}" ;;
        --update-file=*) UPDATE_FILE="${arg#*=}" ;;
        --install) DO_INSTALL=true ;;
        --download) FORCE_DOWNLOAD=true ;;
        --keep-workdir) KEEP_WORKDIR=true ;;
        --pool=*) POOL_NAME="${arg#*=}" ;;
        --persist-path=*) PERSIST_PATH="${arg#*=}" ;;
        -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $arg" >&2; exit 2 ;;
    esac
done

if [ "$(id -u 2>/dev/null)" != "0" ]; then
    echo "ERROR: must run as root" >&2
    exit 1
fi
command -v unsquashfs >/dev/null 2>&1 || { echo "ERROR: unsquashfs not found (squashfs-tools)" >&2; exit 1; }

# Track mutations so the trap can undo them if we die mid-install (failure
# under set -e, or a SIGTERM/SIGINT). Without this, an abort between
# readonly=off and readonly=on leaves /usr writable until reboot, and an abort
# after the docker toggle leaves nvidia stuck off, both until manually fixed.
USR_WAS_WRITABLE=0
USR_DATASET=""
DOCKER_NVIDIA_DISABLED=0
PRISTINE_MNT=""
BACKUP_TMP=""

unmount_pristine() {
    [ -n "$PRISTINE_MNT" ] || return 0
    umount "$PRISTINE_MNT" 2>/dev/null || true
    rmdir "$PRISTINE_MNT" 2>/dev/null || true
    PRISTINE_MNT=""
}

restore_state() {
    if [ "$USR_WAS_WRITABLE" = "1" ] && [ -n "$USR_DATASET" ]; then
        zfs set readonly=on "$USR_DATASET" 2>/dev/null || true
        USR_WAS_WRITABLE=0
    fi
    if [ "$DOCKER_NVIDIA_DISABLED" = "1" ]; then
        midclt call -j docker.update '{"nvidia": true}' >/dev/null 2>&1 || true
        DOCKER_NVIDIA_DISABLED=0
    fi
    unmount_pristine
    if [ -n "$BACKUP_TMP" ]; then
        rm -f "$BACKUP_TMP"
        BACKUP_TMP=""
    fi
}
trap restore_state EXIT INT TERM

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

# Checksum from a sidecar URL: the 64-hex digest in its first field. Fails on
# transport errors and on non-hash content (soft-404 pages), so an HTML error
# body is never taken for a checksum. Same as build-nvidia-sysext.sh.
fetch_expected_sha() {
    local sha
    sha="$(curl -fsSL --retry 3 --max-time 60 "$1" | awk '{print $1; exit}')" || return 1
    [[ "$sha" =~ ^[0-9a-fA-F]{64}$ ]] || return 1
    printf '%s\n' "$sha" | tr '[:upper:]' '[:lower:]'
}

# Resume a partial download only if it is the same file. A leftover from an
# interrupted run for another TrueNAS version would otherwise be resumed:
# curl appends this version's bytes to it, or, when the leftover is at least
# as long, treats it as complete; either way the OLD version's stock driver
# gets extracted. The source URL is recorded next to the download, and a
# partial with a different URL (or none, from before this record existed) is
# discarded.
prepare_download_resume() {
    local file="$1" url="$2"
    if [ -e "$file" ] && [ "$(cat "${file}.url" 2>/dev/null)" != "$url" ]; then
        echo "Discarding ${file}: it is not a download of ${url}"
        rm -f "$file"
    fi
    printf '%s\n' "$url" > "${file}.url"
}

# Dataset of the zfs filesystem mounted at /usr, the running boot
# environment's usr. Read from the mount table: `zfs list /usr` fails while a
# sysext is merged over /usr, and other boot environments' usr datasets have
# the same mountpoint property.
usr_dataset() {
    awk '$2 == "/usr" && $3 == "zfs" {print $1; exit}' /proc/self/mounts
}

# The @pristine snapshot TrueNAS takes of a boot environment's usr dataset
# right after an install or update, before anything can change it. A cloned
# boot environment has none of its own, so follow its origin back.
pristine_snapshot() {
    local ds origin hops=0
    ds="$(usr_dataset)"
    while [ -n "$ds" ] && [ "$hops" -lt 8 ]; do
        if zfs list -H -t snapshot -o name "${ds}@pristine" >/dev/null 2>&1; then
            printf '%s@pristine\n' "$ds"
            return 0
        fi
        origin="$(zfs get -H -o value origin "$ds" 2>/dev/null)" || return 1
        case "$origin" in ''|-) return 1 ;; esac
        ds="${origin%@*}"
        hops=$((hops + 1))
    done
    return 1
}

# Source 1: mount the pristine snapshot read-only and point STOCK at its
# nvidia.raw. It stays mounted until exit, for --install.
stock_from_pristine() {
    local snap
    snap="$(pristine_snapshot)" || { echo "No usr@pristine snapshot found for the running boot environment."; return 1; }
    PRISTINE_MNT="$(mktemp -d /tmp/nvidia-pristine.XXXXXX)"
    if ! mount -t zfs -o ro "$snap" "$PRISTINE_MNT"; then
        echo "Could not mount ${snap}."
        rmdir "$PRISTINE_MNT" 2>/dev/null || true
        PRISTINE_MNT=""
        return 1
    fi
    if [ ! -f "${PRISTINE_MNT}/share/truenas/sysext-extensions/nvidia.raw" ]; then
        echo "${snap} has no share/truenas/sysext-extensions/nvidia.raw."
        unmount_pristine
        return 1
    fi
    STOCK="${PRISTINE_MNT}/share/truenas/sysext-extensions/nvidia.raw"
    SOURCE="$snap"
    echo "Using ${snap}: no download needed."
}

# Source 2: the .update an on-host build cached for this version, if it still
# matches the checksum recorded when it was downloaded.
cached_update() {
    local file="${PERSIST}/cache/truenas-${VERSION}.update" expected actual
    [ -f "$file" ] || return 1
    if [ ! -f "${file}.sha256" ]; then
        echo "Not using ${file}: it has no recorded .sha256 to check it against."
        return 1
    fi
    expected="$(awk '{print $1; exit}' "${file}.sha256")"
    echo "Checking ${file} against its recorded SHA256..."
    actual="$(sha256sum "$file" | awk '{print $1}')"
    if [ "$actual" != "$expected" ]; then
        echo "Not using ${file}: it does not match its recorded SHA256."
        return 1
    fi
    UPDATE_FILE="$file"
    echo "Using cached ${file}: no download needed."
}

RUNNING_VERSION=$(cat /etc/version 2>/dev/null | tr -d '[:space:]' || true)
[ -n "$VERSION" ] || VERSION="$RUNNING_VERSION"
[ -n "$VERSION" ] || { echo "ERROR: cannot determine TrueNAS version, pass --version=X.Y.Z" >&2; exit 1; }

# BEGIN update-url (a verbatim copy lives in build-nvidia-sysext.sh;
# .github/scripts/test-stock-backup-guards.sh fails CI when the copies differ)

# File name of a TrueNAS version's .update: TrueNAS-SCALE-<v>.update up to
# 25.x, TrueNAS-<v>.update from 26 on.
build_update_filename() {
    local major="${1%%.*}"
    case "$major" in ''|*[!0-9]*) major=0 ;; esac
    if [ "$major" -ge 26 ]; then
        printf 'TrueNAS-%s.update\n' "$1"
    else
        printf 'TrueNAS-SCALE-%s.update\n' "$1"
    fi
}

# Download URL of a TrueNAS version's .update. Up to 25.x it is on
# download.truenas.com under the train codename ($2). A 26-or-later BETA/RC is
# on update-public.sys.truenas.net in a directory named for its major version
# and stage: TrueNAS-26-BETA/ for 26.0.0-BETA.3, TrueNAS-27-RC/ for
# 27.0.0-RC.1 (TrueNAS 26 was renamed 27 at RC.1). A 26-or-later release
# with no BETA/RC suffix is in the major's own directory: TrueNAS-27/ for 27.0.1.
build_update_url() {
    local version="$1" codename="$2" major stage fname
    fname="$(build_update_filename "$version")"
    major="${version%%.*}"
    case "$major" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$major" -ge 26 ]; then
        case "$version" in
            *-BETA.*) stage=-BETA ;;
            *-RC.*)   stage=-RC ;;
            *)        stage= ;;
        esac
        printf 'https://update-public.sys.truenas.net/TrueNAS-%s%s/%s\n' \
            "$major" "$stage" "$fname"
        return 0
    fi
    [ -n "$codename" ] || return 1
    printf 'https://download.truenas.com/TrueNAS-SCALE-%s/%s/%s?download=1\n' \
        "$codename" "$version" "$fname"
}
# END update-url

case "$VERSION" in
    25.*) CODENAME="Goldeye" ;;
    *)    CODENAME="" ;;
esac
# No known download location only matters if it comes to a download.
URL=""
if [ -z "$UPDATE_FILE" ]; then
    URL="$(build_update_url "$VERSION" "$CODENAME")" || URL=""
fi

# --- Resolve persistent storage location ---
# resolve_persist_dir is duplicated verbatim across install-nvidia-driver.sh,
# uninstall-nvidia-driver.sh, and recover-stock-nvidia.sh. Inline (rather than
# sourced from a sibling file) so each script remains a self-contained
# curl|bash artifact. Keep these copies in sync when changing the function.
resolve_persist_dir() {
    PERSIST_DIR=""
    local d p
    local -a existing=() pools=() choices=()
    local header n i

    if [ -n "${PERSIST_PATH:-}" ]; then
        PERSIST_DIR="$PERSIST_PATH"
        return 0
    fi
    if [ -n "${POOL_NAME:-}" ]; then
        PERSIST_DIR="/mnt/${POOL_NAME}/.config/nvidia-gpu"
        return 0
    fi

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
        PERSIST_DIR="${existing[0]}"
        echo "Using existing nvidia-gpu config: $PERSIST_DIR"
        return 0
    fi
    if [ "${#existing[@]}" -eq 0 ] && [ "${#pools[@]}" -eq 1 ]; then
        PERSIST_DIR="/mnt/${pools[0]}/.config/nvidia-gpu"
        echo "Auto-selected pool: ${pools[0]} → $PERSIST_DIR"
        return 0
    fi

    if [ "${#existing[@]}" -gt 1 ]; then
        header="Found existing nvidia-gpu configs on multiple pools:"
        choices=("${existing[@]}")
    else
        header="No existing nvidia-gpu config. Multiple data pools available:"
        for p in "${pools[@]}"; do
            choices+=("/mnt/${p}/.config/nvidia-gpu")
        done
    fi

    # /dev/tty the device node almost always exists; the real question is
    # whether THIS process can open it. CI runners and daemons can't.
    # `: < /dev/tty` forces an open() call and fails fast if no controlling
    # terminal is attached.
    if ! { : </dev/tty; } 2>/dev/null; then
        echo "ERROR: $header" >&2
        echo "       No controlling terminal for prompt. Pass --pool=NAME or --persist-path=PATH." >&2
        return 1
    fi

    echo "$header"
    for i in "${!choices[@]}"; do
        echo "  [$((i+1))] ${choices[$i]}"
    done
    while true; do
        printf "Pick one (1-%d): " "${#choices[@]}"
        read -r n </dev/tty || return 1
        if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#choices[@]}" ]; then
            PERSIST_DIR="${choices[$((n-1))]}"
            echo "Selected: $PERSIST_DIR"
            return 0
        fi
        echo "  Invalid. Enter 1-${#choices[@]}."
    done
}
# Validate --persist-path shape: the boot-time PREINIT (nvidia-preinit-driver.sh)
# only scans /mnt/*/.config/nvidia-gpu, so any other location silently breaks
# persistence after a reboot or TrueNAS update. Refuse early. --pool resolves
# to this shape automatically.
if [ -n "$PERSIST_PATH" ]; then
    PERSIST_PATH_REAL=$(realpath -m "$PERSIST_PATH" 2>/dev/null || echo "$PERSIST_PATH")
    if [[ ! "$PERSIST_PATH_REAL" =~ ^/mnt/[^/]+/\.config/nvidia-gpu/?$ ]]; then
        echo "ERROR: --persist-path must be /mnt/<pool>/.config/nvidia-gpu (got: ${PERSIST_PATH})" >&2
        echo "  The boot-time PREINIT script only scans /mnt/*/.config/nvidia-gpu," >&2
        echo "  so any other location silently breaks persistence after a reboot or update." >&2
        echo "  Pass --pool=<name> instead (it resolves to /mnt/<name>/.config/nvidia-gpu)." >&2
        exit 2
    fi
fi
resolve_persist_dir || exit 1

PERSIST="$PERSIST_DIR"
WORK="${PERSIST}/recovery"
SYSEXT_DIR="/usr/share/truenas/sysext-extensions"

echo "=== Recover stock nvidia.raw ==="
echo "Version:  ${VERSION}${CODENAME:+ ($CODENAME)}"
echo "Persist:  $PERSIST"
echo "Workdir:  $WORK"
echo ""

mkdir -p "$WORK" "$PERSIST"

# --- 1. Find a source that needs no download ---
# Only for the running version: the pristine snapshot holds that one, and
# --version, --update-file and --download each ask for something else.
STOCK=""
SOURCE=""
if [ -z "$UPDATE_FILE" ] && ! $FORCE_DOWNLOAD; then
    if [ "$VERSION" != "$RUNNING_VERSION" ] || ! stock_from_pristine; then
        cached_update || true
    fi
fi

if [ -z "$STOCK" ]; then
    # --- 2. Get the .update file ---
    if [ -n "$UPDATE_FILE" ]; then
        [ -f "$UPDATE_FILE" ] || { echo "ERROR: $UPDATE_FILE not found" >&2; exit 1; }
        echo "Using update file: $UPDATE_FILE"
    else
        [ -n "$URL" ] || {
            echo "ERROR: no known download location for the TrueNAS ${VERSION} .update; pass --update-file=PATH" >&2
            exit 1
        }
        UPDATE_FILE="${WORK}/truenas.update"
        # Checksum sidecar next to the .update (any ?download=1 query goes after
        # the .sha256 suffix), fetched before the ~2 GB download so a problem
        # fails fast. As in build-nvidia-sysext.sh, only a definitive 404 (no
        # sidecar published) downgrades to a warning.
        SHA_URL="${URL%%\?*}.sha256"
        case "$URL" in *\?*) SHA_URL="${SHA_URL}?${URL#*\?}" ;; esac
        SHA_STATUS="$(curl -sL -o /dev/null --retry 3 --max-time 30 -w '%{http_code}' "$SHA_URL" || true)"
        EXPECTED_SHA=""
        if [ "$SHA_STATUS" = "404" ]; then
            echo "WARN: no .sha256 published at ${SHA_URL}; the download will not be verified" >&2
        else
            EXPECTED_SHA="$(fetch_expected_sha "$SHA_URL")" \
                || { echo "ERROR: failed to fetch the .update checksum: ${SHA_URL} (HTTP ${SHA_STATUS})" >&2; exit 1; }
        fi
        prepare_download_resume "$UPDATE_FILE" "$URL"
        if [ -s "$UPDATE_FILE" ]; then
            echo "Resuming/using existing download at ${UPDATE_FILE}"
        fi
        echo "Downloading ${URL}"
        curl -fL --retry 3 --continue-at - -o "$UPDATE_FILE" "$URL"
        if [ -n "$EXPECTED_SHA" ]; then
            ACTUAL_SHA="$(sha256sum "$UPDATE_FILE" | awk '{print $1}')"
            if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
                rm -f "$UPDATE_FILE" "${UPDATE_FILE}.url"
                echo "ERROR: ${UPDATE_FILE} failed SHA256 verification (expected ${EXPECTED_SHA}, got ${ACTUAL_SHA})." >&2
                echo "       Discarded it; re-run to download it again." >&2
                exit 1
            fi
            echo "SHA256 verified against ${SHA_URL}"
        fi
    fi
    ls -lh "$UPDATE_FILE"

    # --- 3. Peel outer squashfs to get rootfs.squashfs ---
    OUTER_DIR="${WORK}/outer"
    rm -rf "$OUTER_DIR"
    echo ""
    echo "Extracting rootfs.squashfs from .update..."
    unsquashfs -f -d "$OUTER_DIR" "$UPDATE_FILE" rootfs.squashfs

    INNER="${OUTER_DIR}/rootfs.squashfs"
    [ -f "$INNER" ] || { echo "ERROR: rootfs.squashfs not found inside .update" >&2; exit 1; }
    ls -lh "$INNER"

    # --- 4. Peel inner squashfs to get the stock nvidia.raw ---
    INNER_DIR="${WORK}/rootfs"
    rm -rf "$INNER_DIR"
    echo ""
    echo "Extracting usr/share/truenas/sysext-extensions/nvidia.raw from rootfs.squashfs..."
    unsquashfs -f -d "$INNER_DIR" "$INNER" usr/share/truenas/sysext-extensions/nvidia.raw

    STOCK="${INNER_DIR}/usr/share/truenas/sysext-extensions/nvidia.raw"
    [ -f "$STOCK" ] || { echo "ERROR: stock nvidia.raw not found inside rootfs.squashfs" >&2; exit 1; }
    SOURCE="$UPDATE_FILE"
fi

# Never stage or install a stock driver for another kernel (--version or
# --update-file for a different TrueNAS release): it cannot load here, and
# staging it would replace a usable nvidia-original.raw with a stale one.
STOCK_PROBLEM=$(stock_backup_problem "$STOCK")
if [ -n "$STOCK_PROBLEM" ]; then
    cat >&2 <<EOF
ERROR: the stock nvidia.raw from ${SOURCE} is not for this kernel.
       It has kernel modules for: ${STOCK_PROBLEM#stale:}
       This system runs kernel:   $(uname -r)
       Leaving ${PERSIST}/nvidia-original.raw untouched and installing
       nothing: that driver cannot load on this kernel. If you passed
       --version or --update-file, run without them to fetch the stock
       driver of the running TrueNAS version (read from /etc/version).
EOF
    # Same cleanup as a successful run: the download and the extraction are
    # of no use for this kernel.
    $KEEP_WORKDIR || rm -rf "$WORK"
    exit 1
fi

echo ""
echo "=== Stock nvidia.raw recovered ==="
ls -lh "$STOCK"
STOCK_SHA=$(sha256sum "$STOCK" | awk '{print $1}')
STOCK_SIZE=$(stat -c '%s' "$STOCK")
echo "SHA256: $STOCK_SHA"
echo "Size:   $STOCK_SIZE bytes"

# Sanity bounds — observed: TrueNAS 25.10.x stock nvidia.raw is ~400 MB
# (570.172.08 driver + libs + nvidia-container-toolkit). Warn outside a
# generous range that catches truncated downloads or wildly different content.
if [ "$STOCK_SIZE" -lt 100000000 ]; then
    echo "WARN: stock nvidia.raw is suspiciously small (${STOCK_SIZE} bytes); verify before installing"
elif [ "$STOCK_SIZE" -gt 700000000 ]; then
    echo "WARN: stock nvidia.raw is unexpectedly large (${STOCK_SIZE} bytes); verify before installing"
fi

# --- 5. Stage as nvidia-original.raw for `install-nvidia-driver.sh` ---
#       (and for uninstall-nvidia-driver.sh to restore from later) ---
# Through a temporary copy, so a failed or short copy never replaces a
# usable backup. The exit trap removes the copy if the run stops before
# the mv (full pool, Ctrl-C).
BACKUP_TMP="${PERSIST}/nvidia-original.raw.tmp"
cp "$STOCK" "$BACKUP_TMP"
if [ "$(sha256sum "$BACKUP_TMP" | awk '{print $1}')" != "$STOCK_SHA" ] \
    || [ -n "$(stock_backup_problem "$BACKUP_TMP")" ]; then
    echo "ERROR: the copy of ${STOCK} in ${PERSIST} does not match it; ${PERSIST}/nvidia-original.raw left untouched." >&2
    exit 1
fi
mv -f "$BACKUP_TMP" "${PERSIST}/nvidia-original.raw"
BACKUP_TMP=""
echo ""
echo "Staged: ${PERSIST}/nvidia-original.raw (from ${SOURCE})"

# --- 6. Optionally install over the live nvidia.raw ---
if $DO_INSTALL; then
    CURRENT_SHA=$(sha256sum "${SYSEXT_DIR}/nvidia.raw" 2>/dev/null | awk '{print $1}' || echo "")
    if [ "$CURRENT_SHA" = "$STOCK_SHA" ]; then
        echo ""
        echo "Live nvidia.raw already matches stock — no install needed."
    else
        echo ""
        echo "=== Installing stock nvidia.raw over current ==="
        echo "Stopping Docker so the GPU is free..."
        midclt call -j docker.update '{"nvidia": false}' >/dev/null
        DOCKER_NVIDIA_DISABLED=1

        echo "Unmerging sysext..."
        systemd-sysext unmerge

        USR_DATASET=$(zfs list -H -o name /usr)
        if [ -z "$USR_DATASET" ]; then
            echo "ERROR: could not determine the ZFS dataset for /usr" >&2
            exit 1
        fi
        echo "Setting ${USR_DATASET} writable..."
        zfs set readonly=off "${USR_DATASET}"
        USR_WAS_WRITABLE=1

        # Backup current (custom) as .bak in case we need it later
        if [ ! -f "${SYSEXT_DIR}/nvidia.raw.bak" ]; then
            cp "${SYSEXT_DIR}/nvidia.raw" "${SYSEXT_DIR}/nvidia.raw.bak"
            echo "Backed up current (custom) to nvidia.raw.bak"
        fi
        cp "$STOCK" "${SYSEXT_DIR}/nvidia.raw"

        echo "Restoring ${USR_DATASET} readonly..."
        zfs set readonly=on "${USR_DATASET}"
        USR_WAS_WRITABLE=0

        echo "Ensuring /etc/extensions/nvidia.raw symlink..."
        mkdir -p /etc/extensions
        ln -sf "${SYSEXT_DIR}/nvidia.raw" /etc/extensions/nvidia.raw

        echo "Re-merging sysext..."
        # refresh, not merge: tolerates /usr having been re-merged meanwhile.
        systemd-sysext refresh
        systemctl daemon-reload

        echo "Re-enabling NVIDIA in Docker..."
        midclt call -j docker.update '{"nvidia": true}' >/dev/null
        DOCKER_NVIDIA_DISABLED=0

        sleep 3
        DRIVER=$(/usr/bin/nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null || echo "unknown")
        echo "Active driver version after install: $DRIVER"
    fi
fi

# --- 7. Cleanup workdir ---
if $KEEP_WORKDIR; then
    echo ""
    echo "Workdir preserved at $WORK ($(du -sh "$WORK" | cut -f1))"
else
    rm -rf "$WORK"
    echo ""
    echo "Cleaned up workdir."
fi

echo ""
echo "=== Done ==="
if ! $DO_INSTALL; then
    echo "Re-run with --install to actually swap the live nvidia.raw back to stock."
fi
