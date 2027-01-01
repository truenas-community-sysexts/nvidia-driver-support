#!/usr/bin/env bash
# TrueNAS PREINIT for the custom-driver sysext path.
#
# Two responsibilities:
#   1. Survive TrueNAS updates. /usr gets replaced on update, which wipes
#      our custom nvidia.raw and restores stock. Compare SHAs between live
#      and persistent backup; if they differ, put the custom one back, unless
#      it was built for another kernel and the live driver fits this one.
#   2. Detect kernel-version mismatch. TrueNAS updates often bump the
#      kernel; our bundled nvidia.ko targets a specific kernel and will
#      simply not load against a different one. Surface the mismatch
#      loudly in syslog with the rebuild command so the user doesn't end
#      up debugging "nvidia-smi reports no devices" via strace.
#
# Docker does NOT wait for this script: TrueNAS starts it on its system.ready
# event, which can come while PREINIT entries still run. Unmerging the sysext
# takes /usr/bin/nvidia-container-runtime away for a moment, Docker's default
# runtime on a box with GPU support enabled; containers that start in that
# moment fail and stay down. The stock kernel module is loaded by then as
# well, and the custom userspace does not work with it until a reboot.
#
# So while the live driver fits the running kernel it stays merged for this
# boot. The custom image only replaces the file on disk (stage mode below),
# and the next boot merges it.
#
# This is the only PREINIT this repo registers — it owns the custom driver
# swap. If nvidia-mig-support is also installed (MIG layered on top of this
# driver), it registers its OWN separate PREINIT for the MIG service. The
# two have no ordering dependency.
#
# Registered via midclt initshutdownscript by install-nvidia-driver.sh.
# Logs to both stdout (visible via journalctl -u <init-shutdown-script>)
# and syslog tagged `nvidia-preinit-driver` (journalctl -b -t nvidia-preinit-driver
# for boot-scoped filtering).
#
# Never exits non-zero — must not block boot. All errors are logged and
# the script continues. The kernel-mismatch and SHA-restore branches
# print clear remediation hints.

set -uo pipefail

log() {
    echo "[nvidia-preinit-driver] $*"
    logger -t nvidia-preinit-driver "$*" 2>/dev/null || true
}

REPO="truenas-community-sysexts/nvidia-driver-support"
SYSEXT_DIR="/usr/share/truenas/sysext-extensions"
LIVE_NVIDIA="${SYSEXT_DIR}/nvidia.raw"

# Track /usr writable state for the trap. Without this, a SIGTERM
# between `zfs set readonly=off` and the matching readonly=on would
# leave /usr writable until the next reboot.
USR_WAS_WRITABLE=0
USR_DATASET=""
STAGE_TMP=""

restore_usr_readonly() {
    if [ -n "$STAGE_TMP" ]; then rm -f "$STAGE_TMP"; STAGE_TMP=""; fi
    if [ "$USR_WAS_WRITABLE" = "1" ] && [ -n "$USR_DATASET" ]; then
        zfs set readonly=on "$USR_DATASET" 2>/dev/null || true
        USR_WAS_WRITABLE=0
    fi
}
trap restore_usr_readonly EXIT INT TERM

# Kernel versions a sysext image ships modules for (usr/lib/modules/<kver>/),
# space-separated. Empty when it ships none or cannot be read. A verbatim copy
# of the function in install-nvidia-driver.sh; test-stock-backup-guards.sh
# checks they match.
raw_module_kernels() {
    unsquashfs -l "$1" 'usr/lib/modules/*' 2>/dev/null \
        | sed -nE 's|^[^/]*/usr/lib/modules/([^/]+)/.*|\1|p' \
        | sort -u | paste -sd ' ' - || true
}

# True when the live image ($1) has modules for the running kernel and the
# custom one ($2) only has modules for others: a TrueNAS update changed the
# kernel. The stock driver works on this boot and the custom one cannot.
# An image that cannot be read never counts, so the restore goes ahead.
live_fits_custom_does_not() {
    local kver live custom
    kver=$(uname -r)
    live=$(raw_module_kernels "$1")
    custom=$(raw_module_kernels "$2")
    [ -n "$custom" ] || return 1
    case " ${custom} " in *" ${kver} "*) return 1 ;; esac
    case " ${live} " in *" ${kver} "*) return 0 ;; esac
    return 1
}

log_rebuild_hint() {
    log "ERROR: TrueNAS was likely updated to a new kernel. Rebuild nvidia.raw against $(uname -r):"
    log "ERROR:   curl -fsSL https://raw.githubusercontent.com/${REPO}/main/get.sh | sudo bash -s -- --rebuild"
    log "ERROR:   (the one-liner detects the new TrueNAS version and rebuilds the driver sysext on this host)"
    # Faster path if the build helpers are already staged from a prior install.
    if [ -n "${PERSIST_DIR:-}" ] && [ -x "${PERSIST_DIR}/scripts/build-on-host.sh" ]; then
        log "ERROR: Or rebuild directly (skip the install-script round-trip):"
        log "ERROR:   sudo ${PERSIST_DIR}/scripts/build-on-host.sh --help"
    fi
}

# True when the image ($1) has modules for the running kernel.
fits_running_kernel() {
    case " $(raw_module_kernels "$1") " in *" $(uname -r) "*) return 0 ;; esac
    return 1
}

# Stage mode: replace the live nvidia.raw on disk without unmerging anything.
# While a sysext is merged, /usr is a read-only overlay on top of the ZFS
# dataset, so this runs in its own mount namespace, takes the overlay off
# there, and writes to the dataset below. The rename leaves the image that is
# merged on the host untouched. The next boot merges the new file.
stage_custom() {
    local src="$1" i
    if [ -z "$src" ] || [ ! -f "$src" ]; then
        log "ERROR: stage: no custom nvidia.raw at '${src}'"
        return 1
    fi
    for i in 1 2 3 4 5; do
        [ "$(findmnt -n -o FSTYPE /usr 2>/dev/null | tail -1)" = "overlay" ] || break
        umount -l /usr || break
    done
    if [ "$(findmnt -n -o FSTYPE /usr 2>/dev/null | tail -1)" != "zfs" ]; then
        log "ERROR: stage: /usr is not the ZFS dataset here (after ${i} tries); custom driver not put in place"
        return 1
    fi
    USR_DATASET=$(findmnt -n -o SOURCE /usr | tail -1)
    if ! zfs set readonly=off "$USR_DATASET"; then
        log "ERROR: stage: failed to set $USR_DATASET writable; custom driver not put in place"
        return 1
    fi
    USR_WAS_WRITABLE=1
    STAGE_TMP="${LIVE_NVIDIA}.stage"
    if cp "$src" "$STAGE_TMP" && cmp -s "$src" "$STAGE_TMP" && mv -f "$STAGE_TMP" "$LIVE_NVIDIA"; then
        STAGE_TMP=""
        restore_usr_readonly
        log "WARN: custom driver is in place; REBOOT to switch to it (the TrueNAS stock driver runs until then)"
        return 0
    fi
    log "ERROR: stage: failed to write $LIVE_NVIDIA; the stock driver stays"
    return 1
}

if [ "${1:-}" = "--stage" ]; then
    stage_custom "${2:-}" || true
    exit 0
fi

# Run stage mode after every other PREINIT entry: some of them refresh the
# merged sysexts, which would pick the custom driver up on this boot. Those
# entries run inside ix-preinit.service, and a unit queued now with After= on
# it starts once they are all done.
queue_stage() {
    systemd-run --quiet --collect --no-block --unit=nvidia-driver-stage \
        -p Type=oneshot -p After=ix-preinit.service -p PrivateMounts=yes \
        /bin/bash "$(readlink -f "$0")" --stage "$1"
}

# BEGIN docker-wait (the same block is in the PREINIT script of every sysext in
# this org; keep the copies identical)
#
# TrueNAS starts Docker while PREINIT entries still run. Merging a sysext takes
# the files of all merged sysexts away for a moment, the NVIDIA runtime's too,
# and a container that starts in that moment fails and stays down. This drop-in
# makes docker.service wait until the PREINIT entries are done.
#
# The wait is capped at 60 seconds, then Docker starts regardless: nothing else
# limits how long ix-preinit.service may run, so do not order Docker after it.
# /run is empty again after a reboot, so nothing is left behind.
hold_docker_for_preinit() {
    local dir=/run/systemd/system/docker.service.d
    local conf="$dir/10-wait-for-preinit.conf"
    [ -f "$conf" ] && return 0
    if mkdir -p "$dir" 2>/dev/null && cat > "$conf.tmp" <<'EOF' && mv -f "$conf.tmp" "$conf" && systemctl daemon-reload; then
# Written at boot by the truenas-community-sysexts PREINIT scripts.
[Service]
ExecStartPre=-/usr/bin/timeout 60 /bin/sh -c 'while [ "$$(systemctl is-active ix-preinit.service)" = activating ]; do sleep 0.2; done'
EOF
        return 0
    fi
    log "WARNING: could not make Docker wait for PREINIT; a container may fail to start on this boot"
}
# END docker-wait

log "Starting (boot: $(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown))"

# The installer registers this script from the persist dir it installed to
# ($1), so that directory holds the custom nvidia.raw. Another pool can hold
# an older one from an earlier install; restoring that would undo the newer
# install after every update. The /mnt glob is only for a copy run from
# outside a persist dir. Sets PERSIST_DIR, PERSIST_NVIDIA (empty when there
# is none) and IGNORED (every other pool's nvidia.raw).
select_persist_nvidia() {
    local self_dir="$1" f
    PERSIST_DIR=""
    PERSIST_NVIDIA=""
    IGNORED=()
    if [[ "$self_dir" =~ ^/mnt/[^/]+/\.config/nvidia-gpu$ ]]; then
        PERSIST_DIR="$self_dir"
        [ -f "${PERSIST_DIR}/nvidia.raw" ] && PERSIST_NVIDIA="${PERSIST_DIR}/nvidia.raw"
    else
        for f in /mnt/*/.config/nvidia-gpu/nvidia.raw; do
            [ -f "$f" ] && PERSIST_NVIDIA="$f" && PERSIST_DIR="${f%/nvidia.raw}" && break
        done
    fi
    for f in /mnt/*/.config/nvidia-gpu/nvidia.raw; do
        [ -f "$f" ] && [ "$f" != "$PERSIST_NVIDIA" ] && IGNORED+=("$f")
    done
    return 0
}

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
select_persist_nvidia "$SELF_DIR"
if [ "$PERSIST_DIR" != "$SELF_DIR" ]; then
    log "Not run from /mnt/<pool>/.config/nvidia-gpu (${SELF_DIR:-unknown}); looked for a custom nvidia.raw on every pool"
fi
if [ "${#IGNORED[@]}" -gt 0 ]; then
    log "WARN: ignoring custom nvidia.raw on other pools (delete the ones you no longer use): ${IGNORED[*]}"
fi

if [ -n "$PERSIST_NVIDIA" ]; then
    hold_docker_for_preinit
fi

# ── Phase 1: restore-from-backup if live differs from persistent ─────────
KEPT_LIVE=false
if [ -z "$PERSIST_NVIDIA" ]; then
    log "No persistent custom nvidia.raw found${PERSIST_DIR:+ in ${PERSIST_DIR}}; nothing to restore"
else
    log "Persistent custom: $PERSIST_NVIDIA"
    PERSIST_SHA=$(sha256sum "$PERSIST_NVIDIA" 2>/dev/null | awk '{print $1}')
    LIVE_SHA=""
    [ -f "$LIVE_NVIDIA" ] && LIVE_SHA=$(sha256sum "$LIVE_NVIDIA" 2>/dev/null | awk '{print $1}')

    # Empty-SHA defensive: if either hash failed to compute, treat as
    # mismatch and reinstall rather than treating two empty strings as
    # equal (which is what the bare equality check would do).
    NEED_RESTORE=true
    if [ -z "$PERSIST_SHA" ] || [ -z "$LIVE_SHA" ]; then
        log "WARNING: failed to read sha256 (live='${LIVE_SHA}', persist='${PERSIST_SHA}'); restoring defensively"
    elif [ "$LIVE_SHA" = "$PERSIST_SHA" ]; then
        log "Live nvidia.raw matches persistent custom; no restore needed"
        NEED_RESTORE=false
    elif live_fits_custom_does_not "$LIVE_NVIDIA" "$PERSIST_NVIDIA"; then
        NEED_RESTORE=false
        KEPT_LIVE=true
    elif fits_running_kernel "$LIVE_NVIDIA" && fits_running_kernel "$PERSIST_NVIDIA"; then
        NEED_RESTORE=false
        log "Live nvidia.raw differs from custom (likely after TrueNAS update); it stays active for this boot"
        if queue_stage "$PERSIST_NVIDIA"; then
            log "Queued: the custom driver goes in place once the other PREINIT entries are done"
        else
            log "ERROR: could not queue nvidia-driver-stage.service; the stock driver stays active"
        fi
    else
        log "Live nvidia.raw differs from custom (likely after TrueNAS update); restoring"
        log "  live SHA:    $LIVE_SHA"
        log "  persist SHA: $PERSIST_SHA"
    fi

    if $NEED_RESTORE; then
        systemd-sysext unmerge 2>/dev/null || true

        USR_DATASET=$(zfs list -H -o name /usr 2>/dev/null)
        if [ -n "$USR_DATASET" ]; then
            if zfs set readonly=off "$USR_DATASET" 2>/dev/null; then
                USR_WAS_WRITABLE=1
                if cp "$PERSIST_NVIDIA" "$LIVE_NVIDIA"; then
                    log "Restored custom nvidia.raw"
                else
                    log "ERROR: failed to copy custom nvidia.raw"
                fi
                zfs set readonly=on "$USR_DATASET" 2>/dev/null \
                    || log "WARN: failed to restore /usr readonly"
                USR_WAS_WRITABLE=0
            else
                log "ERROR: failed to set $USR_DATASET writable; cannot restore"
            fi
        else
            log "WARN: could not resolve /usr dataset; cannot restore"
        fi

        mkdir -p /etc/extensions
        ln -sf "$LIVE_NVIDIA" /etc/extensions/nvidia.raw
        systemd-sysext merge 2>/dev/null || log "WARN: sysext merge failed"
        systemctl daemon-reload 2>/dev/null || true
    fi
fi

# ── Phase 2: kernel-version mismatch detection ────────────────────────────
# nvidia.ko is built against a specific kernel. After a TrueNAS update
# bumps the kernel, our bundled module silently won't load and the user
# is left with "nvidia-smi: NVIDIA-SMI couldn't find any device" with no
# obvious cause. Surface the mismatch with a clear pointer to rebuild the
# sysext for the new kernel (re-run the install one-liner, or the staged
# build-on-host.sh with --rebuild) — the build is always done on-host.
#
# Module loading is normally driven by udev when the GPU PCI device is
# probed — we don't insmod here. We only verify the file exists for the
# running kernel.
#
# Path-finding strategy: search anywhere under /usr/lib/modules/<kver>/
# rather than hard-coding the subdir. On TrueNAS the merged custom sysext
# lands nvidia.ko at .../video/nvidia.ko (not .../updates/dkms/nvidia.ko
# like the build-script staging would suggest — depmod / installer
# normalize the layout on merge). Also tolerant of compressed modules
# (nvidia.ko.zst / .xz / .gz) for future kernels.
RUNNING_KVER=$(uname -r)
RUNNING_KO_DIR="/usr/lib/modules/${RUNNING_KVER}"
RUNNING_KO=""
if [ -d "$RUNNING_KO_DIR" ]; then
    RUNNING_KO=$(find "$RUNNING_KO_DIR" -name 'nvidia.ko*' -type f -print 2>/dev/null | head -1)
fi
if $KEPT_LIVE; then
    log "ERROR: kernel-version mismatch: running ${RUNNING_KVER} but the custom nvidia.raw has modules for $(raw_module_kernels "$PERSIST_NVIDIA")"
    log "ERROR: Not restored; the TrueNAS stock driver stays active, so GPU apps keep working on it until the rebuild"
    log_rebuild_hint
elif [ -n "$RUNNING_KO" ]; then
    log "Kernel-module path matches running kernel ${RUNNING_KVER} (${RUNNING_KO})"
else
    # Scan /usr/lib/modules/ for any nvidia.ko in a different kernel
    # directory — that's almost certainly the version the sysext was
    # built for.
    SYSEXT_KVER=""
    for d in /usr/lib/modules/*/; do
        [ -d "$d" ] || continue
        name=${d%/}
        name=${name##*/}
        [ "$name" = "$RUNNING_KVER" ] && continue
        if [ -n "$(find "$d" -name 'nvidia.ko*' -type f -print 2>/dev/null | head -1)" ]; then
            SYSEXT_KVER="$name"
            break
        fi
    done
    if [ -n "$SYSEXT_KVER" ]; then
        log "ERROR: kernel-version mismatch — running ${RUNNING_KVER} but sysext bundles modules for ${SYSEXT_KVER}"
        log_rebuild_hint
    else
        log "WARNING: nvidia.ko not found anywhere under ${RUNNING_KO_DIR}/ and no other kernel-version directory has one either"
        log "WARNING: the sysext may not be merged, or the build is broken — check 'systemd-sysext status'"
    fi
fi

log "Done"
exit 0
