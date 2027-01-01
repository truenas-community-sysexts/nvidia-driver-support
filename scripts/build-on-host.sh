#!/usr/bin/env bash
# Build nvidia.raw on the TrueNAS host inside a transient docker container.
#
# Wraps scripts/build-nvidia-sysext.sh so it can run on a TrueNAS host (which
# has docker for Apps but no build toolchain). The .raw produced never leaves
# the user's machine — this repo no longer ships nvidia.raw on releases (NVIDIA
# EULA §2.7 prohibits redistributing the proprietary userspace). The user
# accepts NVIDIA's EULA when build-nvidia-sysext.sh invokes the .run installer
# with --silent.
#
# Usage:
#   sudo scripts/build-on-host.sh \
#        --nvidia-version=595.58.03 \
#        --truenas-version=25.10.3.1 \
#        [--truenas-codename=Goldeye] \
#        [--kernel-module-type=open|proprietary] \
#        [--run-file=/path/to/NVIDIA-Linux-x86_64-VER-no-compat32.run] \
#        [--cache-dir=/mnt/<pool>/.config/nvidia-gpu/cache] \
#        [--scripts-dir=/path/to/scripts] \
#        --out=/path/to/nvidia.raw
#
# Caches between runs (in --cache-dir, defaults to /var/cache/nvidia-build):
#   truenas-<version>.update    — ~1.5 GB, per TrueNAS version
#   NVIDIA-Linux-x86_64-*.run   — ~400 MB, per driver version
#   These survive across rebuilds; deleting the cache dir is safe.
#
# Output:
#   <--out>           — nvidia.raw built for the running kernel
#   <--out>.sha256
#
# Docker daemon: starts it if stopped, tracks original state, restores on exit.
# Image: pulls ubuntu:24.04 once; subsequent runs reuse.

set -euo pipefail

NVIDIA_VERSION=""
TRUENAS_VERSION=""
TRUENAS_CODENAME=""
KERNEL_MODULE_TYPE="open"
RUN_FILE_OVERRIDE=""
CACHE_DIR="/var/cache/nvidia-build"
SCRIPTS_DIR=""
OUT_FILE=""
LOG_DIR=""
DOCKER_IMAGE="ubuntu:24.04"

for arg in "$@"; do
    case "$arg" in
        --nvidia-version=*)     NVIDIA_VERSION="${arg#*=}" ;;
        --truenas-version=*)    TRUENAS_VERSION="${arg#*=}" ;;
        --truenas-codename=*)   TRUENAS_CODENAME="${arg#*=}" ;;
        --kernel-module-type=*) KERNEL_MODULE_TYPE="${arg#*=}" ;;
        --run-file=*)           RUN_FILE_OVERRIDE="${arg#*=}" ;;
        --cache-dir=*)          CACHE_DIR="${arg#*=}" ;;
        --scripts-dir=*)        SCRIPTS_DIR="${arg#*=}" ;;
        --out=*)                OUT_FILE="${arg#*=}" ;;
        --log-dir=*)            LOG_DIR="${arg#*=}" ;;
        --docker-image=*)       DOCKER_IMAGE="${arg#*=}" ;;
        -h|--help)
            sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "ERROR: unknown arg: $arg" >&2; exit 2 ;;
    esac
done

[ "$(id -u)" = "0" ] || { echo "ERROR: must run as root (docker socket access)" >&2; exit 1; }
[ -n "$NVIDIA_VERSION" ]  || { echo "ERROR: --nvidia-version=X.Y.Z required" >&2; exit 1; }
[ -n "$TRUENAS_VERSION" ] || { echo "ERROR: --truenas-version=X.Y.Z required" >&2; exit 1; }
[ -n "$OUT_FILE" ]        || { echo "ERROR: --out=PATH required" >&2; exit 1; }

# Resolve SCRIPTS_DIR to where build-nvidia-sysext.sh lives. Default: same
# directory as this script. Allows curl|bash callers to point at a checkout
# without env trickery.
if [ -z "$SCRIPTS_DIR" ]; then
    SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
fi
[ -f "${SCRIPTS_DIR}/build-nvidia-sysext.sh" ] \
    || { echo "ERROR: build-nvidia-sysext.sh not found at ${SCRIPTS_DIR}/" >&2; exit 1; }

# Resolve OUT_FILE to absolute so docker bind-mount can target its parent.
OUT_DIR="$(dirname "$OUT_FILE")"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
OUT_NAME="$(basename "$OUT_FILE")"
OUT_FILE="${OUT_DIR}/${OUT_NAME}"

# Persistent build logs. Default next to the persist root (the parent of the
# build output dir, e.g. /mnt/<pool>/.config/nvidia-gpu/logs); the installer
# passes --log-dir explicitly. Each run writes build-<ts>.log (full console)
# and, on completion, nvidia-installer-<ts>.log (lifted out of the container).
LOG_DIR="${LOG_DIR:-$(dirname "$OUT_DIR")/logs}"
mkdir -p "$LOG_DIR" 2>/dev/null || true
LOG_TS="$(date +%Y%m%d-%H%M%S)"
BUILD_LOG="${LOG_DIR}/build-${LOG_TS}.log"

info()   { echo "[build-on-host] $*"; }
warn()   { echo "[build-on-host] WARN: $*" >&2; }
die()    { echo "[build-on-host] FATAL: $*" >&2; exit 1; }
banner() { printf "\n==========================================================\n  %s\n==========================================================\n\n" "$*"; }

# Keep only the newest 3 of each log family so the dir can't grow unbounded.
prune_logs() {
    local prefix
    for prefix in build nvidia-installer; do
        find "$LOG_DIR" -maxdepth 1 -type f -name "${prefix}-*.log" -printf '%T@ %p\n' 2>/dev/null \
            | sort -rn | tail -n +4 | cut -d' ' -f2- \
            | while IFS= read -r f; do [ -n "$f" ] && rm -f "$f"; done
    done
}

command -v docker >/dev/null 2>&1 \
    || die "docker not found in PATH — TrueNAS Apps requires it; if you've never enabled Apps, install it or run the build elsewhere"

# ─────────────────────────────────────────────────────────────────────────
# Docker daemon: start if stopped, remember to restore on exit.
# TrueNAS Apps users already have it running; headless-no-Apps users have
# it installed but not started. Least-surprise: leave it in whatever state
# we found it.
# ─────────────────────────────────────────────────────────────────────────
DOCKER_WAS_RUNNING=true
if ! docker info >/dev/null 2>&1; then
    DOCKER_WAS_RUNNING=false
    info "docker daemon not running; starting it for the build"
    systemctl start docker 2>/dev/null || die "failed to start docker"
    # Poll for readiness; docker info exit 0 = up
    for _ in $(seq 1 30); do
        docker info >/dev/null 2>&1 && break
        sleep 1
    done
    docker info >/dev/null 2>&1 || die "docker did not become ready within 30s"
fi

INNER_FILE=""
remove_inner_script() {
    if [ -n "$INNER_FILE" ]; then
        rm -f -- "$INNER_FILE" || { warn "could not remove inner build script: $INNER_FILE"; return 1; }
        INNER_FILE=""
    fi
}

restore_docker_state() {
    # Signal traps pass an explicit code (130/143) so a signal never exits 0.
    local rc=${1:-$?}
    # Handle INT/TERM explicitly with the same run-once handler: disarm + exit
    # so it runs exactly once, and ignore further signals while restoring.
    trap '' INT TERM
    trap - EXIT
    if ! remove_inner_script; then
        [ "$rc" -ne 0 ] || rc=1
    fi
    if ! $DOCKER_WAS_RUNNING; then
        info "stopping docker daemon (was stopped before this build)"
        systemctl stop docker 2>/dev/null || warn "failed to stop docker"
    fi
    exit "$rc"
}
trap restore_docker_state EXIT
trap 'restore_docker_state 130' INT
trap 'restore_docker_state 143' TERM

# ─────────────────────────────────────────────────────────────────────────
# Cache setup. Update + run files survive between runs.
# ─────────────────────────────────────────────────────────────────────────
mkdir -p "$CACHE_DIR" || die "could not create cache dir: $CACHE_DIR"
UPDATE_CACHE="${CACHE_DIR}/truenas-${TRUENAS_VERSION}.update"
RUN_BASENAME="NVIDIA-Linux-x86_64-${NVIDIA_VERSION}-no-compat32.run"
RUN_CACHE="${CACHE_DIR}/${RUN_BASENAME}"

# If user passed --run-file, stage it into cache under the canonical name
# so the build script's Phase 3 "already present, skipping download" branch
# fires inside the container. cp -L follows symlinks.
if [ -n "$RUN_FILE_OVERRIDE" ]; then
    [ -f "$RUN_FILE_OVERRIDE" ] || die "--run-file not found: $RUN_FILE_OVERRIDE"
    if [ "$(readlink -f "$RUN_FILE_OVERRIDE")" != "$(readlink -f "$RUN_CACHE" 2>/dev/null || echo)" ]; then
        info "staging --run-file → ${RUN_CACHE}"
        cp -L "$RUN_FILE_OVERRIDE" "$RUN_CACHE"
        chmod +x "$RUN_CACHE"
        # Carry a sibling recorded hash along (a verified --run-url download
        # writes one); otherwise drop any stale hash so a custom run is not
        # judged against a previous download's.
        if [ -f "${RUN_FILE_OVERRIDE}.sha256" ]; then
            cp -L "${RUN_FILE_OVERRIDE}.sha256" "${RUN_CACHE}.sha256"
        else
            rm -f "${RUN_CACHE}.sha256"
        fi
    fi
fi

# ─────────────────────────────────────────────────────────────────────────
# Pull the build image if not present.
# ─────────────────────────────────────────────────────────────────────────
if ! docker image inspect "$DOCKER_IMAGE" >/dev/null 2>&1; then
    banner "Pulling $DOCKER_IMAGE (one-time, ~80 MB compressed)"
    docker pull "$DOCKER_IMAGE" || die "failed to pull $DOCKER_IMAGE"
fi

# ─────────────────────────────────────────────────────────────────────────
# Run the build in a transient container.
#
# Layout inside the container:
#   /work/scripts     ← repo scripts (read-only)
#   /work/cache       ← persistent cache (truenas.update + .run file)
#   /work/out         ← output dir (we copy nvidia.raw out)
#   /work/third_party ← host 470 patch set, when there is one (read-only;
#                       see THIRD_PARTY_DIR below)
#
# build-nvidia-sysext.sh works in a per-run mktemp dir but bridges the two
# large downloads through its fixed STAGE_DIR (/var/cache/nvidia-sysext-stage,
# container-ephemeral, gone on --rm). We bridge:
#   /work/cache/truenas-<ver>.update  →  STAGE_DIR/truenas.update (--update-file=)
#   /work/cache/NVIDIA-Linux-...run   →  --run-file= (staged into STAGE_DIR by
#                                        the build script; skips Phase 3 download)
# plus the recorded .sha256 files next to each, so the build script
# re-verifies cached payloads instead of trusting them.
# ─────────────────────────────────────────────────────────────────────────
STAGE_IN="/var/cache/nvidia-sysext-stage"

# Build-time deps for the script's Phase 4 cross-compile and squashfs ops.
# These are not on a fresh ubuntu:24.04; ~250 MB of packages, ~2 min the
# first time per container. Pre-baking a base image is a future optimization.
APT_INSTALL='apt-get update -qq && apt-get install -y --no-install-recommends \
    build-essential gcc-14 squashfs-tools kmod xz-utils \
    bison flex libelf-dev bc rsync libssl-dev pkg-config \
    pciutils gnupg ca-certificates wget curl'

# Build the inner command. Stages cache → expected build paths before
# invoking the build script.
BUILD_ARGS=(
    --nvidia-version="$NVIDIA_VERSION"
    --truenas-version="$TRUENAS_VERSION"
    --kernel-module-type="$KERNEL_MODULE_TYPE"
    --out=/work/out
)
[ -n "$TRUENAS_CODENAME" ] && BUILD_ARGS+=(--truenas-codename="$TRUENAS_CODENAME")

INNER_SCRIPT=$(cat <<EOF
set -euo pipefail
${APT_INSTALL}

# Stage cached TrueNAS .update if present (build script's --update-file=
# skips its own download phase), plus its recorded checksum so the build
# script re-verifies the cached copy.
mkdir -p ${STAGE_IN}
chmod 0700 ${STAGE_IN}
EXTRA_ARGS=()
if [ -f /work/cache/$(basename "$UPDATE_CACHE") ]; then
    cp /work/cache/$(basename "$UPDATE_CACHE") ${STAGE_IN}/truenas.update
    if [ -f /work/cache/$(basename "$UPDATE_CACHE").sha256 ]; then
        cp /work/cache/$(basename "$UPDATE_CACHE").sha256 ${STAGE_IN}/truenas.update.sha256
    fi
    EXTRA_ARGS+=(--update-file=${STAGE_IN}/truenas.update)
fi

# Hand the cached NVIDIA .run to the build script's --run-file staging; it
# picks up the sibling .sha256 and re-verifies recorded hashes itself.
if [ -f /work/cache/${RUN_BASENAME} ]; then
    EXTRA_ARGS+=(--run-file=/work/cache/${RUN_BASENAME})
fi

/work/scripts/build-nvidia-sysext.sh "\${EXTRA_ARGS[@]}" \\
    --nvidia-version=${NVIDIA_VERSION} \\
    --truenas-version=${TRUENAS_VERSION} \\
    --kernel-module-type=${KERNEL_MODULE_TYPE}${TRUENAS_CODENAME:+ \\
    --truenas-codename=${TRUENAS_CODENAME}} \\
    --out=/work/out

# Backfill only genuinely fresh downloads (never rewrite the multi-GB cache
# entries the build just read), checksum sidecars first so an interrupted
# payload copy fails the next re-verification instead of passing silently.
if [ ! -f /work/cache/$(basename "$UPDATE_CACHE") ] && [ -f ${STAGE_IN}/truenas.update ]; then
    if [ -f ${STAGE_IN}/truenas.update.sha256 ]; then
        cp ${STAGE_IN}/truenas.update.sha256 /work/cache/$(basename "$UPDATE_CACHE").sha256
    fi
    cp ${STAGE_IN}/truenas.update /work/cache/$(basename "$UPDATE_CACHE")
fi
if [ ! -f /work/cache/${RUN_BASENAME} ] && [ -f ${STAGE_IN}/${RUN_BASENAME} ]; then
    if [ -f ${STAGE_IN}/${RUN_BASENAME}.sha256 ]; then
        cp ${STAGE_IN}/${RUN_BASENAME}.sha256 /work/cache/${RUN_BASENAME}.sha256
    fi
    cp ${STAGE_IN}/${RUN_BASENAME} /work/cache/${RUN_BASENAME}
fi
EOF
)

INNER_FILE=$(mktemp "${CACHE_DIR}/build-inner.XXXXXX") || die "could not create inner build script"
builtin printf '%s\n' "$INNER_SCRIPT" >"$INNER_FILE" || die "could not write inner build script"
chmod 0700 "$INNER_FILE" || die "could not secure inner build script"

# The 470 legacy build patches the driver source with the
# nvidia-470xx-linux-mainline set, which build-nvidia-sysext.sh looks for at
# ../third_party relative to itself. Mount a host copy when there is one next
# to the scripts dir: a git checkout with submodules initialized, or a copy
# placed there by hand (for the installer's staged scripts that is
# /mnt/<pool>/.config/nvidia-gpu/third_party/nvidia-470xx-linux-mainline).
# Without one, build-nvidia-sysext.sh downloads the pinned upstream commit.
THIRD_PARTY_DIR="$(dirname "$SCRIPTS_DIR")/third_party"
EXTRA_MOUNTS=()
if [ "${NVIDIA_VERSION%%.*}" = "470" ] \
   && [ -f "${THIRD_PARTY_DIR}/nvidia-470xx-linux-mainline/extract_and_patch" ]; then
    EXTRA_MOUNTS+=(-v "${THIRD_PARTY_DIR}:/work/third_party:ro")
fi

banner "Building nvidia.raw inside $DOCKER_IMAGE (≈ 8 min on first run)"
info "  NVIDIA driver  : $NVIDIA_VERSION ($KERNEL_MODULE_TYPE)"
info "  TrueNAS version: $TRUENAS_VERSION${TRUENAS_CODENAME:+ ($TRUENAS_CODENAME)}"
info "  Cache dir      : $CACHE_DIR"
info "  Output         : $OUT_FILE"

info "  Build log      : $BUILD_LOG"
if [ "${#EXTRA_MOUNTS[@]}" -gt 0 ]; then
    info "  470 patch set  : ${THIRD_PARTY_DIR}/nvidia-470xx-linux-mainline (host copy)"
fi

# Tee the whole container console to the persistent build log. PIPESTATUS[0]
# (not $?) is docker's exit — $? would be tee's. Captured with set +e so the
# log relocation + prune below run on failure too, before we die.
set +e
# Keep the generated script out of argv for affected sudo log_subcmds hosts.
docker run --rm \
    -v "${SCRIPTS_DIR}:/work/scripts:ro" \
    -v "${CACHE_DIR}:/work/cache" \
    -v "${OUT_DIR}:/work/out" \
    "${EXTRA_MOUNTS[@]}" \
    -e DEBIAN_FRONTEND=noninteractive \
    "$DOCKER_IMAGE" \
    bash "/work/cache/$(basename "$INNER_FILE")" 2>&1 | tee "$BUILD_LOG"
BUILD_RC=${PIPESTATUS[0]}
set -e
if ! remove_inner_script; then
    [ "$BUILD_RC" -ne 0 ] || BUILD_RC=1
fi

# build-nvidia-sysext.sh dropped the installer log into the bind-mounted out
# dir (survives --rm). Move it into logs/ with a matching timestamp, whether
# the build passed or failed.
if [ -f "${OUT_DIR}/nvidia-installer.log" ]; then
    mv -f "${OUT_DIR}/nvidia-installer.log" "${LOG_DIR}/nvidia-installer-${LOG_TS}.log" 2>/dev/null \
        && info "  Installer log  : ${LOG_DIR}/nvidia-installer-${LOG_TS}.log" || true
fi
prune_logs

if [ "$BUILD_RC" -ne 0 ]; then
    die "container build failed — see output above, or the saved logs in ${LOG_DIR} (build-${LOG_TS}.log)"
fi

[ -f "${OUT_DIR}/nvidia.raw" ] \
    || die "build claimed success but ${OUT_DIR}/nvidia.raw is missing"

# Rename to user-requested filename if it differs from the default.
if [ "$OUT_NAME" != "nvidia.raw" ]; then
    mv "${OUT_DIR}/nvidia.raw" "$OUT_FILE"
    [ -f "${OUT_DIR}/nvidia.raw.sha256" ] \
        && mv "${OUT_DIR}/nvidia.raw.sha256" "${OUT_FILE}.sha256"
fi

banner "Build complete"
info "  Output : $OUT_FILE ($(du -h "$OUT_FILE" | cut -f1))"
[ -f "${OUT_FILE}.sha256" ] && info "  SHA256 : $(cut -d' ' -f1 "${OUT_FILE}.sha256")"
