#!/usr/bin/env bash
# Exercise the stock-backup and download-resume guards without a TrueNAS box.
# Run in CI (lint.yml) and safe to run locally; needs squashfs-tools
# (mksquashfs + unsquashfs).
#
# The guards are functions inside self-contained curl|bash scripts, so this
# lifts each one out of the script text, checks that the duplicated copies
# are identical, and runs them against real squashfs images with a faked
# `uname -r`. Exits non-zero if any case fails.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
S="${ROOT}/scripts"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

for cmd in mksquashfs unsquashfs; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: $cmd not found (install squashfs-tools)" >&2; exit 1; }
done

FAILS=0
pass() { echo "ok   - $*"; }
fail() { echo "FAIL - $*"; FAILS=$((FAILS+1)); }
expect() {   # $1=case $2=expected $3=actual
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi
}

# Print one top-level function definition (from "name() {" to the first "}"
# at column 0) out of a script.
fn_src() {
    awk -v f="$2" 'index($0, f "() {") == 1 {p=1} p {print} p && /^}/ {exit}' "$1"
}

# ── The shared helpers are identical in every script that carries them ──
for fn in raw_module_kernels stock_backup_problem; do
    ref="$(fn_src "$S/install-nvidia-driver.sh" "$fn")"
    if [ -z "$ref" ]; then fail "$fn not found in install-nvidia-driver.sh"; continue; fi
    for f in uninstall-nvidia-driver.sh recover-stock-nvidia.sh; do
        if [ "$(fn_src "$S/$f" "$fn")" = "$ref" ]; then
            pass "$fn in $f matches install-nvidia-driver.sh"
        else
            fail "$fn in $f differs from install-nvidia-driver.sh"
        fi
    done
done

if [ "$(fn_src "$S/nvidia-preinit-driver.sh" raw_module_kernels)" = "$(fn_src "$S/install-nvidia-driver.sh" raw_module_kernels)" ]; then
    pass "raw_module_kernels in nvidia-preinit-driver.sh matches install-nvidia-driver.sh"
else
    fail "raw_module_kernels in nvidia-preinit-driver.sh differs from install-nvidia-driver.sh"
fi

# The .update URL helpers are identical in the builder and the recovery script.
for fn in build_update_filename build_update_url; do
    ref="$(fn_src "$S/build-nvidia-sysext.sh" "$fn")"
    if [ -z "$ref" ]; then fail "$fn not found in build-nvidia-sysext.sh"; continue; fi
    if [ "$(fn_src "$S/recover-stock-nvidia.sh" "$fn")" = "$ref" ]; then
        pass "$fn in recover-stock-nvidia.sh matches build-nvidia-sysext.sh"
    else
        fail "$fn in recover-stock-nvidia.sh differs from build-nvidia-sysext.sh"
    fi
done

# Without unsquashfs, stock_backup_problem reports any backup as "stale:none
# found", so every script that uses it stops first when unsquashfs is missing.
for f in install-nvidia-driver.sh uninstall-nvidia-driver.sh recover-stock-nvidia.sh; do
    if grep -q 'command -v unsquashfs' "$S/$f"; then
        pass "$f checks for unsquashfs"
    else
        fail "$f never checks for unsquashfs"
    fi
done

# The registered-PREINIT lookup is identical in the installer and uninstaller.
ref="$(fn_src "$S/install-nvidia-driver.sh" registered_persist_dir)"
if [ -n "$ref" ] && [ "$(fn_src "$S/uninstall-nvidia-driver.sh" registered_persist_dir)" = "$ref" ]; then
    pass "registered_persist_dir in uninstall-nvidia-driver.sh matches install-nvidia-driver.sh"
else
    fail "registered_persist_dir missing or different in uninstall-nvidia-driver.sh"
fi

eval "$(fn_src "$S/install-nvidia-driver.sh" raw_module_kernels)"
eval "$(fn_src "$S/install-nvidia-driver.sh" stock_backup_problem)"
eval "$(fn_src "$S/recover-stock-nvidia.sh" prepare_download_resume)"

# The helpers only ever call `uname -r`.
RUNNING="6.18.42-production+truenas"
OLD="6.12.33-production+truenas"
uname() { echo "$RUNNING"; }

# A minimal stock-like nvidia.raw with kernel modules for each kernel given.
mkraw() {
    local out="$1" tree k
    shift
    tree="$(mktemp -d "${TMP}/tree.XXXXXX")"
    mkdir -p "${tree}/usr/bin" "${tree}/usr/lib/extension-release.d"
    : > "${tree}/usr/bin/nvidia-smi"
    : > "${tree}/usr/lib/extension-release.d/extension-release.nvidia"
    for k in "$@"; do
        mkdir -p "${tree}/usr/lib/modules/${k}/video"
        : > "${tree}/usr/lib/modules/${k}/video/nvidia.ko"
        : > "${tree}/usr/lib/modules/${k}/modules.dep"
    done
    mksquashfs "$tree" "$out" -noappend -all-root >/dev/null
}

# ── Stock backup: fresh / stale / missing ──
mkraw "$TMP/fresh.raw" "$RUNNING"
mkraw "$TMP/stale.raw" "$OLD"
mkraw "$TMP/both.raw" "$OLD" "$RUNNING"
mkraw "$TMP/debug-only.raw" "6.18.42-debug+truenas"
mkraw "$TMP/lookalike.raw" "${RUNNING}2"
mkraw "$TMP/no-modules.raw"
echo "not a squashfs image" > "$TMP/garbage.raw"

expect "fresh backup (modules for the running kernel) is usable" \
    "" "$(stock_backup_problem "$TMP/fresh.raw")"
expect "stale backup (modules for the old kernel) is refused" \
    "stale:${OLD}" "$(stock_backup_problem "$TMP/stale.raw")"
expect "missing backup is reported as missing" \
    "missing" "$(stock_backup_problem "$TMP/does-not-exist.raw")"
expect "backup with modules for several kernels incl. the running one is usable" \
    "" "$(stock_backup_problem "$TMP/both.raw")"
expect "backup for another flavor of the same kernel version is stale" \
    "stale:6.18.42-debug+truenas" "$(stock_backup_problem "$TMP/debug-only.raw")"
expect "a kernel name that only starts with the running one does not match" \
    "stale:${RUNNING}2" "$(stock_backup_problem "$TMP/lookalike.raw")"
expect "backup with no kernel modules is stale" \
    "stale:none found" "$(stock_backup_problem "$TMP/no-modules.raw")"
expect "unreadable backup is stale" \
    "stale:none found" "$(stock_backup_problem "$TMP/garbage.raw")"
expect "raw_module_kernels lists every kernel, space-separated" \
    "${OLD} ${RUNNING}" "$(raw_module_kernels "$TMP/both.raw")"

# ── PREINIT after a TrueNAS update: restore the custom driver or keep stock ──
eval "$(fn_src "$S/nvidia-preinit-driver.sh" live_fits_custom_does_not)"
keep() { if live_fits_custom_does_not "$1" "$2"; then echo keep; else echo restore; fi; }
expect "new kernel, custom built for the old one: keep the stock driver" \
    "keep" "$(keep "$TMP/fresh.raw" "$TMP/stale.raw")"
expect "same kernel: restore the custom driver" \
    "restore" "$(keep "$TMP/fresh.raw" "$TMP/both.raw")"
expect "neither fits the running kernel: restore" \
    "restore" "$(keep "$TMP/debug-only.raw" "$TMP/stale.raw")"
expect "unreadable custom image: restore as before" \
    "restore" "$(keep "$TMP/fresh.raw" "$TMP/garbage.raw")"
expect "missing live image: restore" \
    "restore" "$(keep "$TMP/does-not-exist.raw" "$TMP/stale.raw")"

# The whole PREINIT script, with its paths moved under TMP and every command
# that would touch the system recorded instead of run.
run_preinit() {   # $1=live image $2=custom image; prints the recorded calls
    local r="$TMP/root"
    rm -rf "$r"
    mkdir -p "$r/bin" "$r/live" "$r/mnt/tank/.config/nvidia-gpu" "$r/etc" "$r/modules"
    cp "$1" "$r/live/nvidia.raw"
    cp "$2" "$r/mnt/tank/.config/nvidia-gpu/nvidia.raw"
    printf '#!/bin/sh\necho "%s"\n' "$RUNNING" > "$r/bin/uname"
    printf '#!/bin/sh\necho "zfs $*" >> "%s/calls"\necho pool/usr\n' "$r" > "$r/bin/zfs"
    printf '#!/bin/sh\necho "systemd-sysext $*" >> "%s/calls"\n' "$r" > "$r/bin/systemd-sysext"
    # systemd-run records its call; a second script plays the queued unit.
    printf '#!/bin/sh\necho "systemd-run $*" >> "%s/calls"\nexit ${FAKE_QUEUE_RC:-0}\n' "$r" > "$r/bin/systemd-run"
    # /usr: a ZFS dataset with the merged-sysext overlay on top until umount.
    : > "$r/overlay"
    printf '#!/bin/sh\ncase "$*" in *SOURCE*) echo pool/usr;; *) echo zfs; [ -e "%s/overlay" ] && echo overlay;; esac\nexit 0\n' "$r" > "$r/bin/findmnt"
    printf '#!/bin/sh\necho "umount $*" >> "%s/calls"\n[ -n "${FAKE_UMOUNT_FAIL:-}" ] && exit 1\nrm -f "%s/overlay"\n' "$r" "$r" > "$r/bin/umount"
    printf '#!/bin/sh\nexit 0\n' | tee "$r/bin/systemctl" > "$r/bin/logger"
    chmod +x "$r"/bin/*
    : > "$r/calls"
    sed -e "s|/usr/share/truenas/sysext-extensions|$r/live|" -e "s|/mnt/|$r/mnt/|g" \
        -e "s|/etc/extensions|$r/etc/extensions|g" \
        -e "s|/run/systemd/system|$r/run|g" \
        -e "s|\"/usr/lib/modules/|\"$r/modules/|" -e "s|in /usr/lib/modules/|in $r/modules/|" \
        "$S/nvidia-preinit-driver.sh" > "$r/preinit.sh"
    PATH="$r/bin:$PATH" bash "$r/preinit.sh" > "$r/log"
}
run_preinit "$TMP/fresh.raw" "$TMP/stale.raw"
expect "PREINIT on a new kernel never touches the merged sysext or /usr" \
    "" "$(cat "$TMP/root/calls")"
expect "PREINIT on a new kernel leaves the live driver as it was" \
    "same" "$(cmp -s "$TMP/fresh.raw" "$TMP/root/live/nvidia.raw" && echo same || echo changed)"
expect "PREINIT on a new kernel logs the rebuild command" \
    "1" "$(grep -c -- 'ERROR:.*get.sh | sudo bash -s -- --rebuild' "$TMP/root/log")"

# Same kernel: nothing changes during PREINIT, the swap is queued for after it.
live_is() { if cmp -s "$1" "$TMP/root/live/nvidia.raw"; then echo same; else echo changed; fi; }
run_stage() {
    : > "$TMP/root/calls"
    PATH="$TMP/root/bin:$PATH" bash "$TMP/root/preinit.sh" --stage "$TMP/root/mnt/tank/.config/nvidia-gpu/nvidia.raw" > "$TMP/root/log"
}
run_preinit "$TMP/fresh.raw" "$TMP/both.raw"
expect "PREINIT on the same kernel leaves the live driver merged" \
    "same" "$(live_is "$TMP/fresh.raw")"
expect "PREINIT on the same kernel only queues the stage unit" \
    "1|0" "$(grep -c '^systemd-run .*After=ix-preinit.service.* --stage ' "$TMP/root/calls")|$(grep -vc '^systemd-run ' "$TMP/root/calls")"
run_stage
expect "stage puts the custom driver in place" "same" "$(live_is "$TMP/both.raw")"
expect "stage never unmerges, and /usr is read-only again" \
    "umount -l /usr;zfs set readonly=off pool/usr;zfs set readonly=on pool/usr;" "$(tr '\n' ';' < "$TMP/root/calls")"
expect "stage asks for a reboot" "1" "$(grep -c 'WARN:.*REBOOT' "$TMP/root/log")"

run_preinit "$TMP/fresh.raw" "$TMP/both.raw"
FAKE_UMOUNT_FAIL=1 run_stage
expect "stage writes nothing while the overlay is still on /usr" \
    "same|umount -l /usr;" "$(live_is "$TMP/fresh.raw")|$(tr '\n' ';' < "$TMP/root/calls")"

FAKE_QUEUE_RC=1 run_preinit "$TMP/fresh.raw" "$TMP/both.raw"
expect "a stage unit that cannot be queued is logged, stock stays" \
    "same|1" "$(live_is "$TMP/fresh.raw")|$(grep -c 'ERROR: could not queue' "$TMP/root/log")"

run_preinit "$TMP/stale.raw" "$TMP/both.raw"
expect "a live driver that does not fit the kernel is replaced right away" \
    "same|1" "$(live_is "$TMP/both.raw")|$(grep -c '^systemd-sysext merge' "$TMP/root/calls")"
run_preinit "$TMP/both.raw" "$TMP/both.raw"
expect "nothing to do when the custom driver is already live" "" "$(cat "$TMP/root/calls")"

# ── Several pools: the registered install wins ──
eval "$(fn_src "$S/install-nvidia-driver.sh" registered_persist_dir)"
MIDCLT_JSON=""
midclt() { printf '%s\n' "$MIDCLT_JSON"; }
MIDCLT_JSON='[{"id": 1, "command": "/mnt/other/script.sh"}, {"id": 2, "type": "COMMAND", "command": "/mnt/tank/.config/nvidia-gpu/nvidia-preinit-driver.sh", "script": null}]'
expect "the registered PREINIT names the persist dir" \
    "/mnt/tank/.config/nvidia-gpu" "$(registered_persist_dir)"
MIDCLT_JSON='[{"id": 1, "command": "/mnt/tank/.config/nvidia-mig/nvidia-mig-preinit.sh"}]'
expect "no driver PREINIT registered: no dir" "" "$(registered_persist_dir)"
MIDCLT_JSON='not json'
expect "unreadable middleware answer: no dir" "" "$(registered_persist_dir)"
unset -f midclt

# PREINIT's selection runs against a fake /mnt: the function text is
# rewritten to look there.
M="$TMP/mnt"
eval "$(fn_src "$S/nvidia-preinit-driver.sh" select_persist_nvidia | sed "s|/mnt/|${M}/|g")"
mkdir -p "$M/alpha/.config/nvidia-gpu" "$M/beta/.config/nvidia-gpu" "$M/gamma/.config/nvidia-gpu"
: > "$M/alpha/.config/nvidia-gpu/nvidia.raw"
: > "$M/beta/.config/nvidia-gpu/nvidia.raw"

select_persist_nvidia "$M/beta/.config/nvidia-gpu"
expect "PREINIT restores from its own pool, not the first one with a driver" \
    "$M/beta/.config/nvidia-gpu/nvidia.raw|$M/alpha/.config/nvidia-gpu/nvidia.raw" \
    "${PERSIST_NVIDIA}|${IGNORED[*]}"
select_persist_nvidia "$M/gamma/.config/nvidia-gpu"
expect "its own pool without nvidia.raw: restore nothing, never another pool's" \
    "$M/gamma/.config/nvidia-gpu||$M/alpha/.config/nvidia-gpu/nvidia.raw $M/beta/.config/nvidia-gpu/nvidia.raw" \
    "${PERSIST_DIR}|${PERSIST_NVIDIA}|${IGNORED[*]}"
select_persist_nvidia "/root"
expect "run from outside a persist dir: the first pool with a driver" \
    "$M/alpha/.config/nvidia-gpu|$M/alpha/.config/nvidia-gpu/nvidia.raw|$M/beta/.config/nvidia-gpu/nvidia.raw" \
    "${PERSIST_DIR}|${PERSIST_NVIDIA}|${IGNORED[*]}"
rm "$M/alpha/.config/nvidia-gpu/nvidia.raw"
select_persist_nvidia "$M/beta/.config/nvidia-gpu"
expect "one pool: nothing ignored" "0" "${#IGNORED[@]}"

# ── .update download URLs: the channel directory follows the version ──
eval "$(fn_src "$S/build-nvidia-sysext.sh" build_update_filename)"
eval "$(fn_src "$S/build-nvidia-sysext.sh" build_update_url)"
expect "25.x is on download.truenas.com under its codename" \
    "https://download.truenas.com/TrueNAS-SCALE-Goldeye/25.10.7/TrueNAS-SCALE-25.10.7.update?download=1" \
    "$(build_update_url 25.10.7 Goldeye)"
expect "25.x without a codename has no URL" \
    "fail" "$(build_update_url 25.10.7 '' || echo fail)"
expect "a 26 beta is in TrueNAS-26-BETA" \
    "https://update-public.sys.truenas.net/TrueNAS-26-BETA/TrueNAS-26.0.0-BETA.3.update" \
    "$(build_update_url 26.0.0-BETA.3 '')"
expect "a 27 RC is in TrueNAS-27-RC" \
    "https://update-public.sys.truenas.net/TrueNAS-27-RC/TrueNAS-27.0.0-RC.1.update" \
    "$(build_update_url 27.0.0-RC.1 '')"
expect "a later major's beta is in its own channel" \
    "https://update-public.sys.truenas.net/TrueNAS-28-BETA/TrueNAS-28.0.0-BETA.1.update" \
    "$(build_update_url 28.0.0-BETA.1 '')"
expect "27.0.0 is in TrueNAS-27" \
    "https://update-public.sys.truenas.net/TrueNAS-27/TrueNAS-27.0.0.update" \
    "$(build_update_url 27.0.0 '')"
expect "27.0.1 is in TrueNAS-27" \
    "https://update-public.sys.truenas.net/TrueNAS-27/TrueNAS-27.0.1.update" \
    "$(build_update_url 27.0.1 '')"
expect "an unparseable version has no URL" \
    "fail" "$(build_update_url garbage Goldeye || echo fail)"
expect "file name drops SCALE from 26 on" \
    "TrueNAS-27.0.0-RC.1.update|TrueNAS-SCALE-25.10.7.update" \
    "$(build_update_filename 27.0.0-RC.1)|$(build_update_filename 25.10.7)"

# ── recover-stock-nvidia.sh: resume only a partial of the same URL ──
URL_NEW="https://update-public.sys.truenas.net/TrueNAS-27-RC/TrueNAS-27.0.0-RC.1.update"
URL_OLD="https://download.truenas.com/TrueNAS-SCALE-Goldeye/25.10.1/TrueNAS-SCALE-25.10.1.update?download=1"
W="$TMP/recovery"
mkdir -p "$W"

rm -f "$W"/truenas.update*
prepare_download_resume "$W/truenas.update" "$URL_NEW" >/dev/null
expect "no partial: nothing to resume, URL recorded" \
    "absent|${URL_NEW}" "$([ -e "$W/truenas.update" ] && echo present || echo absent)|$(cat "$W/truenas.update.url")"

echo "partial bytes" > "$W/truenas.update"
printf '%s\n' "$URL_NEW" > "$W/truenas.update.url"
prepare_download_resume "$W/truenas.update" "$URL_NEW" >/dev/null
expect "partial of the same version is kept for resume" \
    "partial bytes|${URL_NEW}" "$(cat "$W/truenas.update")|$(cat "$W/truenas.update.url")"

echo "old version bytes" > "$W/truenas.update"
printf '%s\n' "$URL_OLD" > "$W/truenas.update.url"
out="$(prepare_download_resume "$W/truenas.update" "$URL_NEW")"
expect "partial of another version is discarded and the new URL recorded" \
    "absent|${URL_NEW}" "$([ -e "$W/truenas.update" ] && echo present || echo absent)|$(cat "$W/truenas.update.url")"
case "$out" in
    "Discarding ${W}/truenas.update: it is not a download of ${URL_NEW}") pass "discard is announced" ;;
    *) fail "discard message: got '$out'" ;;
esac

echo "legacy leftover" > "$W/truenas.update"
rm -f "$W/truenas.update.url"
prepare_download_resume "$W/truenas.update" "$URL_NEW" >/dev/null
expect "partial with no recorded URL (from before the record existed) is discarded" \
    "absent|${URL_NEW}" "$([ -e "$W/truenas.update" ] && echo present || echo absent)|$(cat "$W/truenas.update.url")"

# ── recover-stock-nvidia.sh: sources that need no download ──
for fn in usr_dataset pristine_snapshot unmount_pristine stock_from_pristine cached_update; do
    eval "$(fn_src "$S/recover-stock-nvidia.sh" "$fn")"
done

# Boot environments: 25.10.9 has its own @pristine; "clone" was cloned from
# it and has none; "orphan" has neither a snapshot nor an origin.
zfs() {
    local last="${!#}"
    case "$1" in
        list) case "$last" in boot-pool/ROOT/25.10.9/usr@pristine) return 0 ;; *) return 1 ;; esac ;;
        get) case "$last" in
                 boot-pool/ROOT/clone/usr) echo "boot-pool/ROOT/25.10.9/usr@2026-12-01" ;;
                 *) echo "-" ;;
             esac ;;
    esac
}
USR_DS=""
usr_dataset() { printf '%s\n' "$USR_DS"; }

USR_DS="boot-pool/ROOT/25.10.9/usr"
expect "a boot environment's own pristine snapshot is used" \
    "boot-pool/ROOT/25.10.9/usr@pristine" "$(pristine_snapshot)"
USR_DS="boot-pool/ROOT/clone/usr"
expect "a cloned boot environment uses the pristine snapshot of its origin" \
    "boot-pool/ROOT/25.10.9/usr@pristine" "$(pristine_snapshot)"
USR_DS="boot-pool/ROOT/orphan/usr"
expect "no pristine snapshot and no origin: no snapshot" \
    "fail" "$(pristine_snapshot || echo fail)"
USR_DS=""
expect "no zfs dataset at /usr: no snapshot" \
    "fail" "$(pristine_snapshot || echo fail)"

# The snapshot's content stands in for the mount: its root is the usr dataset.
PRISTINE_RAW="$TMP/fresh.raw"
MOUNT_ARGS=""
mount() {   # mount -t zfs -o ro SNAP DIR
    MOUNT_ARGS="$1 $2 $3 $4 $5"
    [ -n "$PRISTINE_RAW" ] || return 1
    mkdir -p "$6/share/truenas/sysext-extensions"
    cp "$PRISTINE_RAW" "$6/share/truenas/sysext-extensions/nvidia.raw"
}
umount() { rm -rf "${1:?}/share"; }

USR_DS="boot-pool/ROOT/25.10.9/usr"
STOCK="" SOURCE=""
stock_from_pristine >/dev/null
expect "the pristine snapshot gives the stock nvidia.raw and names its source" \
    "${PRISTINE_MNT}/share/truenas/sysext-extensions/nvidia.raw|boot-pool/ROOT/25.10.9/usr@pristine|" \
    "${STOCK}|${SOURCE}|$(stock_backup_problem "$STOCK")"
expect "the snapshot is mounted read-only" \
    "-t zfs -o ro boot-pool/ROOT/25.10.9/usr@pristine" "$MOUNT_ARGS"
MNT="$PRISTINE_MNT"
unmount_pristine
expect "the snapshot mount is removed afterwards" \
    "gone|" "$([ -e "$MNT" ] && echo present || echo gone)|${PRISTINE_MNT}"

PRISTINE_RAW=""
STOCK="" SOURCE=""
stock_from_pristine >/dev/null || true
expect "a snapshot that cannot be mounted is skipped and leaves nothing behind" \
    "||" "${STOCK}|${SOURCE}|${PRISTINE_MNT}"
USR_DS=""
expect "no snapshot: the next source is tried" \
    "fail" "$(stock_from_pristine >/dev/null || echo fail)"

# A cached .update counts only while it matches its recorded checksum.
# try_cache reports the result and the UPDATE_FILE cached_update left, from
# the same shell that ran it.
try_cache() {
    UPDATE_FILE=""
    if cached_update >/dev/null; then echo "ok|${UPDATE_FILE}"; else echo "fail|${UPDATE_FILE}"; fi
}
PERSIST="$TMP/persist"
VERSION="27.0.1"
CACHED="${PERSIST}/cache/truenas-${VERSION}.update"
mkdir -p "${PERSIST}/cache"
echo "update bytes" > "$CACHED"
expect "a cached .update with no recorded checksum is not used" "fail|" "$(try_cache)"
printf '%s  %s\n' "$(sha256sum "$CACHED" | awk '{print $1}')" "$(basename "$CACHED")" > "${CACHED}.sha256"
expect "a cached .update that matches its checksum is used" "ok|${CACHED}" "$(try_cache)"
echo "corrupted" > "$CACHED"
expect "a cached .update that no longer matches its checksum is not used" "fail|" "$(try_cache)"
VERSION="27.0.0"
expect "another version's cached .update is not used" "fail|" "$(try_cache)"

# A run that stops between the copy and the mv leaves no temporary backup.
eval "$(fn_src "$S/recover-stock-nvidia.sh" restore_state)"
PRISTINE_MNT=""
BACKUP_TMP="${PERSIST}/nvidia-original.raw.tmp"
echo "partial copy" > "$BACKUP_TMP"
USR_WAS_WRITABLE=0 DOCKER_NVIDIA_DISABLED=0 restore_state
expect "the exit trap removes a partial nvidia-original.raw.tmp" \
    "absent|" "$([ -e "${PERSIST}/nvidia-original.raw.tmp" ] && echo present || echo absent)|${BACKUP_TMP}"

echo ""
if [ "$FAILS" -gt 0 ]; then
    echo "${FAILS} case(s) failed"
    exit 1
fi
echo "all cases passed"
