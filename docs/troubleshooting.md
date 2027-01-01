# Troubleshooting

Run `sudo install-nvidia-driver.sh --check` first. It reports sysext merge state, kernel
module load, sysext-vs-runtime driver version match, the stock backup, and the PREINIT entry.

## `No release is approved for TrueNAS train <train> yet`

`get.sh` (and `install-nvidia-driver.sh` run without `--release`) only installs a release that a
hardware test approved for this box's TrueNAS train: the train is the major version from 26 on
(every 27.x, RCs included) and major.minor before that (25.10). No release is approved for
this train yet, so it stopped rather than install something untested. The message lists the
newest releases still waiting and links the open hardware-test issues; each issue title names
its train. Testing one on this train and closing it as completed approves that release here.
To install a specific release anyway, pin it (at your own risk):

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/nvidia-driver-support/main/get.sh \
  | sudo bash -s -- --release=vN
```

## `nvidia-smi: Driver/library version mismatch` right after install

Expected: **you haven't rebooted yet**. The swap replaced the userspace libs but the old
kernel module is still loaded. `sudo reboot`, then `nvidia-smi` should report the new
version.

Until that reboot the whole Apps service can fail to start as well, not just GPU apps: the
Apps page shows "Failed to start docker for Applications" and `systemctl status docker` shows
`start-limit-hit`. That also clears after the reboot. GPU apps the installer stopped but could
not restart (`WARN: could not restart <app>`) stay stopped after the reboot; the install's
final message lists them. Start each one from the Apps UI or with
`sudo midclt call -j app.start <app>`.

## `nvidia-smi: NVIDIA-SMI couldn't find any device` after a TrueNAS update

The update bumped the kernel and the bundled `nvidia.ko` no longer matches. Newer releases
leave the TrueNAS stock driver active in this case, so `nvidia-smi` works but shows the stock
version, and `--check` fails with "Custom driver was built for kernel ...". With older ones the
custom driver is put back anyway, `nvidia-smi` fails, and containers can stay down with
`nvidia-container-runtime: no such file or directory`; start those again from the Apps UI. Check:

```bash
sudo journalctl -b -t nvidia-preinit-driver
```

Look for the `ERROR: kernel-version mismatch` line, which names the running kernel and the
kernel the sysext bundles modules for.
The same update leaves the stock backup stale, so refresh it first (see
[`nvidia-original.raw is stale`](#nvidia-originalraw-is-stale)); the installer refuses a stale
one. Then rebuild against the new kernel:

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/nvidia-driver-support/main/get.sh \
  | sudo bash -s -- --rebuild
```

## The on-host build fails for a Fermi/Tesla card (390.x / 340.x)

Fermi (`GF`) and Tesla gen 1-2 (`G8x`/`G9x`/`GT2xx`) cards have no catalog branch: their
stock 390.x/340.x installers don't compile against TrueNAS's 6.x kernel. A detected such
card gets no recommendation. To use one, supply a patched installer:

```bash
sudo install-nvidia-driver.sh --custom-run=/path/to/NVIDIA-Linux-x86_64-<VER>-no-compat32.run
```

See [legacy-cards.md](legacy-cards.md#making-a-best-effort-card-work-patched-run). For
`legacy-470` / `legacy-580` a build failure is unexpected. Re-run with the build output
visible and check whether NVIDIA changed the `.run` (the CI smoke build catches most of
these first).

## `Failed to download the 470 patch set`

A `legacy-470` (Kepler) build patches the driver with the community
[`nvidia-470xx-linux-mainline`](https://github.com/joanbm/nvidia-470xx-linux-mainline) set,
which it downloads from GitHub at the commit pinned as `PATCH_470XX_COMMIT` in
`build-nvidia-sysext.sh`. If the host can't reach GitHub (or you want to try a newer patch
set), place a copy of that repository next to the staged scripts and re-run the install; the
build then uses it instead of downloading:

```
/mnt/<pool>/.config/nvidia-gpu/third_party/nvidia-470xx-linux-mainline/extract_and_patch
/mnt/<pool>/.config/nvidia-gpu/third_party/nvidia-470xx-linux-mainline/patches/...
```

## `open kernel modules don't exist before driver 515` / `predates Turing`

You asked for `--kmod=open` on a card or driver that has no open-module path
(Maxwell/Pascal/Volta/older). Use `--kmod=proprietary` (the default for legacy branches),
or `--force` if you really mean to try.

## `refusing to swap nvidia.raw without a stock backup`

Create the backup once before your first install:

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/nvidia-driver-support/main/scripts/recover-stock-nvidia.sh | sudo bash
```

This saves the stock `nvidia.raw` of the running TrueNAS version as
`/mnt/<pool>/.config/nvidia-gpu/nvidia-original.raw`. It copies it from the `usr@pristine`
snapshot TrueNAS takes of each boot environment right after an install or update, so there is
normally no download. Without that snapshot it uses a `.update` an earlier on-host build
cached, if it still matches its recorded checksum, and otherwise downloads the official
`.update` (about 2 GB). `--download` skips straight to the download. Or `--skip-backup-check`
to proceed without a backup (you won't be able to revert to stock cleanly).

## `nvidia-original.raw is stale`

The stock backup holds the stock driver of the TrueNAS version it was made on. After a TrueNAS
update that changed the kernel, its kernel modules are for the old kernel, so restoring it
would put a driver on the system that cannot load. The installer and the uninstaller refuse a
stale backup, `recover-stock-nvidia.sh` never writes one, and `--check` warns about it.

Refresh it. Run without flags, `recover-stock-nvidia.sh` takes the stock driver of the
running TrueNAS version (from `/etc/version`), from the same sources as above, and overwrites
the stale backup:

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/nvidia-driver-support/main/scripts/recover-stock-nvidia.sh | sudo bash
```

To check a backup by hand (`0` means it has no modules for the running kernel):

```bash
unsquashfs -l /mnt/*/.config/nvidia-gpu/nvidia-original.raw 'usr/lib/modules/*' | grep -c "/$(uname -r)/"
```

`--skip-backup-check` overrides the refusal. The uninstaller then leaves the live driver in
place instead of restoring the stale backup, as it does when there is no backup.

## `docker not found` during the build

The on-host build runs inside a docker container. TrueNAS Apps users have docker already; if
you've never enabled Apps, enable it once (or run the build on another machine and install
the result with `--driver-sysext=/path/to/nvidia.raw`).

## Multi-pool host: "Multiple data pools available"

Pin the persist location:

```bash
sudo install-nvidia-driver.sh --pool=tank
# or
sudo install-nvidia-driver.sh --persist-path=/mnt/tank/.config/nvidia-gpu
```

After moving the install to another pool, the old pool still holds the earlier `nvidia.raw`.
PREINIT only restores the one next to it, so the old copy does nothing, but `--check` and the
PREINIT log name it until you delete it:

```bash
sudo rm /mnt/<old-pool>/.config/nvidia-gpu/nvidia.raw
```

## Reverting everything

```bash
sudo /mnt/<pool>/.config/nvidia-gpu/scripts/uninstall-nvidia-driver.sh   # reboot after
```

Restores stock `nvidia.raw` from `nvidia-original.raw`, deregisters the PREINIT, and cleans
build artifacts (keeps the stock backup). Reboot required so the stock kernel module reloads.

## GPU not detected by the picker

The picker finds the card under `/sys` (vendor `0x10de`, display class), so it works without
`lspci`; `lspci` only supplies the chip name. A card the host's PCI database doesn't name (a
chip newer than the database) is treated as Turing or newer and defaults to the `latest` open
driver, as the [README](../README.md#how-a-card-maps-to-a-driver) says. If it is actually a
pre-Turing card, pick a legacy branch in the menu or pass `--branch=NAME`.

The install only stops with `no card detected and no controlling terminal to prompt` when it
finds no NVIDIA display device under `/sys` (or a Fermi/Tesla card) and has no terminal to show
the menu on. Find your chip prefix manually with `lspci -nn -d 10de:` and pass `--branch=NAME`
or `--driver=X.Y.Z` (see [legacy-cards.md](legacy-cards.md#finding-your-chip-prefix-manually)).

## An app is down after a reboot: `no such file or directory`

`sudo docker inspect <container> --format '{{.State.Error}}'` names a file under `/usr`, often
one of NVIDIA's. The container started while a boot script was merging a sysext, which takes the
files of all merged sysexts away for a moment. Start it again from the Apps UI or with
`sudo docker start <container>`.

Current releases make Docker wait for the boot scripts, for at most 60 seconds. Every installed
sysext from this org does this for all of them, so one up-to-date sysext is enough, as long as
its boot script runs before Docker starts. To see whether Docker waited on this boot:

```bash
systemctl show docker.service -p ExecStartPre   # names ix-preinit.service
```
