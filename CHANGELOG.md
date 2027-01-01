# Changelog

All notable changes to `nvidia-driver-support` are documented here.

## [Unreleased]

### Fixed

- On-host builds run the generated container script from a unique cache file instead of a command argument, avoiding sudo's argument-size limit as the script grows. The file is removed after the build and on handled interrupts, while preserving Docker-state restoration and build failures.

### Changed

- **GitHub's "Latest" is the newest release signed off on any train** (#126). A release
  already became a full release on its first approval, on any train, but Latest only followed
  releases approved for a stable train, so a newer release signed off on the TrueNAS 27 RC sat
  below an older Latest. `promote.yml` now picks Latest by run number, so a late sign-off of an
  older release never moves it backwards. Nothing selects by Latest; what a box installs is
  unchanged.
- **TrueNAS 27 is a stable train.** Its train in `tracked-versions.json` is now "TrueNAS 27"
  with channel `stable`, so a release opens a regular `hardware-test` issue for 27 instead of a
  `preview-hardware-test` one titled "TrueNAS 27 RC". The preview label and title stay for the
  next major's betas.
- **CI builds the driver against every TrueNAS train.** `build-sysext.yml` took one pinned
  TrueNAS version (25.10.4, never bumped) and never built against TrueNAS 27's kernel. Each
  train in `tracked-versions.json` now has a `smoke` version (25.10.9 and 27.0.1), replacing the
  `truenas` block, and the matrix is train by driver variant: 18 builds on a release, job names
  like `build 27 open-620`. A PR that touches the build runs every variant on the first train
  and three on the others (newest open, proprietary 580, patched 470). The `truenas_version`
  dispatch input still builds one version. Release notes list each train's smoke version. The
  build's output check reads the image listing from a here-string instead of piping it into
  `grep` under pipefail, which could fail a good build the way #132 did.
- **Releases are approved per TrueNAS train, and nothing unapproved is installed.** The new
  one-liner is `curl -fsSL .../main/get.sh | sudo bash` (uninstall: `... | sudo bash -s --
  --uninstall`). It derives the train from the TrueNAS version (the major from 26 on, so every
  27.x including RCs is `27`; major.minor before that, e.g. `25.10`), picks the newest release
  approved for that train, and runs that release's installer with `--release=<tag>` (or its
  uninstaller), so the tooling and catalog come from the same release. Approved means the
  release notes carry `<!-- verified-train: <train> -->`, or it is a full release with no such
  marker (every release from before this change, so v79 stays the release on every train
  until a newer one is approved). With nothing approved for the train it stops and links the
  open hardware tests. `install-nvidia-driver.sh` run on its own applies the same rule instead
  of taking GitHub's Latest, and no longer falls back to `main` for its helpers or catalog.
  `--release=TAG` still pins any release.
- **One hardware-test issue per train.** `release.yml` opens an issue per train in
  `tracked-versions.json` (`hardware-test` for TrueNAS 25.10, `preview-hardware-test` for the
  TrueNAS 26 beta), each naming its train in the title and body. Closing one as completed
  approves the release for that train only (`promote.yml` adds the marker); the first approval
  also turns the pre-release into a full release and appends the changelog. GitHub's "Latest"
  now follows the newest release approved for a stable train and is cosmetic. Issues from
  before this change (no train marker) promote exactly as before. Superseded: TrueNAS 27 is a
  stable train with a `hardware-test` issue, and Latest is the newest release signed off on any
  train (see the top of this file).
- **`release.yml` no longer has the `mark_latest` input.** A full release without markers is
  approved for every train, so publishing one straight to Latest would reach every box
  untested. Every release now starts as a pre-release.

- **A stale stock backup is no longer restored.** `nvidia-original.raw` holds the stock driver
  of the TrueNAS version it was made on; after an update that changed the kernel (seen on
  hardware: a backup with `6.12.33-production+truenas` modules on a box running
  `6.18.42-production+truenas`), restoring it would put a driver on the system that cannot
  load. A backup now counts only if it has modules for the running kernel. The installer
  refuses a stale backup exactly as it refuses a missing one (same `--skip-backup-check`
  override), `--check` warns with the refresh command, the uninstaller refuses to restore it
  (with `--skip-backup-check` it uninstalls without restoring stock, as with no backup), and
  `recover-stock-nvidia.sh` never stages or installs a stock driver for another kernel. Refresh
  a stale backup by running `recover-stock-nvidia.sh` without flags.
- **`recover-stock-nvidia.sh` no longer resumes another version's download.** It resumed any
  leftover `recovery/truenas.update` with `curl --continue-at -`, so a partial from an
  interrupted run on an older TrueNAS could be extended with the new version's bytes, or taken
  as complete, and the old version's stock driver extracted. The download URL is now recorded
  next to the file and a partial with a different (or no) record is discarded; the download is
  also checked against the `.sha256` sidecar TrueNAS publishes, as `build-nvidia-sysext.sh`
  does.
- **Python bytecode is no longer committed.** `tests/__pycache__/*.pyc` was tracked and nothing
  ignored it, so running the tests left changes that `git add -A` picked up. `.gitignore`
  now lists `__pycache__/`, and the tracked files are removed.
- **The post-install message says what to expect until the reboot.** When a working driver
  is replaced, its kernel module stays loaded until the reboot: `nvidia-smi` fails with a
  driver/library mismatch and the whole Apps service can fail to start, not just GPU apps. The
  final message now says so (only when the loaded module is the previous driver's), lists the
  GPU apps it stopped but could not restart (those stay stopped after the reboot) with the
  command to start each, and says when the docker nvidia toggle could not be restored.
- **Daily catalog refresh no longer flip-flops the latest open driver.** NVIDIA's
  `latest.txt` is served through Akamai, and different edges held stale copies (595.58.03,
  595.84, 595.91.07, 595.99.02), so each day's run could see a different "latest", rewrite
  `open_latest`, and cut a new prerelease plus hardware-test issue (v41 to v77 were almost all
  these flips). `refresh-catalog.py` now never lets the production ceiling drop below the one
  already committed; a stale edge is logged and ignored, while a genuinely newer production
  version still moves the catalog forward.
- **`cleanup_tmp` no longer fires twice on Ctrl-C / SIGTERM.** The trap caught `EXIT INT TERM`
  but the handler never disarmed or exited, so a signal ran it once via INT/TERM and then again
  via EXIT. The second pass called `app.start` on already-running apps (bogus "could not restart,
  start it from the Apps UI" warnings) and printed the rollback banner twice. Worse, after the
  INT handler returned the script resumed into the driver swap, so a Ctrl-C during the GPU-drain
  wait did not actually abort. Fixed by disarming at the top of the handler and `exit "$rc"` at
  the bottom, plus clearing `STOPPED_APPS`/`STOPPING_APP` after the rollback to match the
  flag-reset idiom used in the sibling scripts. INT/TERM pass explicit exit codes (130/143) so a
  signal delivered only to the script (`kill <pid>`) cannot skip the rollback and exit 0, and
  further signals are ignored while the rollback runs so a second Ctrl-C cannot cut it short.
- **`build-on-host.sh` handles INT/TERM explicitly** with the same run-once handler and
  130/143 exit codes (bash already ran its `EXIT` trap on a signal, so docker was restored; this
  makes the behavior explicit and consistent).
- **Install no longer aborts mid-swap with "Hierarchy '/usr' is already merged".** The
  installer toggled `docker.config.nvidia` with `midclt call docker.update` but without `-j`,
  so it did not wait for the job. That job runs TrueNAS's nvidia handler (its own
  `systemd-sysext refresh`, then a docker restart), which landed inside the installer's
  unmerge/merge window; the installer's plain `merge` then failed and the install aborted after
  the driver swap, leaving the docker nvidia toggle off. Seen on hardware on TrueNAS
  26.0.0-BETA.3; the 25.10 middleware has the same job shape. Every `docker.update` in
  `install-nvidia-driver.sh`, `recover-stock-nvidia.sh` and `uninstall-nvidia-driver.sh` now
  uses `-j` (as the uninstaller's disable call already did), and the post-swap re-merge uses
  `systemd-sysext refresh`, which is correct whether or not `/usr` was re-merged meanwhile.
- **`install-nvidia-driver.sh` now restores the GPU release it does before the swap.** To
  free the GPU the install stops GPU-bound apps (`app.stop`) and toggles `docker.config.nvidia`
  off, but it never turned them back on, so after the swap + reboot apps came back with the
  nvidia toggle stuck off (no GPU) and any stopped apps left down. Ported the hardened
  drain/rollback pattern from `nvidia-mig-support` (PRs #55/#63/#65):
  - **Clean finish:** re-enable the docker nvidia toggle (to its *captured prior value*, not a
    hardcoded `true`) and restart the apps that were stopped, in that order (TrueNAS won't start
    a container while the toggle is off). Apps recover after the required reboot.
  - **Abort before the swap:** roll the whole GPU release back (toggle first, then restart the
    stopped apps, including one caught mid-`app.stop`), so an interrupted install leaves the box
    as it was found.
  - **Abort after the swap began:** do NOT restart apps onto a half-swapped driver; print a
    `recover-stock-nvidia.sh` recovery banner and list the apps left stopped.
  - Phase-gated by a `SWAP_STARTED` flag; fully inert under `--dry-run`. `uninstall-nvidia-driver.sh`
    and `recover-stock-nvidia.sh` already had the `restore_state` trap, so no change there.

- **Downloads are SHA256-verified** (previously fetched blind). `build-nvidia-sysext.sh`
  checks the TrueNAS `.update` against the `.sha256` sidecar download.truenas.com publishes
  next to it, and a fresh NVIDIA `.run` against NVIDIA's `.run.sha256sum`; sidecars are
  fetched before the multi-GB transfers, mismatches are fatal, and only a definitive 404
  (versions NVIDIA never published a sidecar for, e.g. 470.129.06) downgrades to a warning.
  `--run-url` verifies when the host publishes a sidecar and warns otherwise. A hex guard
  keeps proxy soft-404 pages from reading as checksums, and verified downloads record their
  hash so cached reuse re-verifies instead of trusting (truncation/bit-rot fails the build).
- **`build-on-host.sh` cache bridge repaired.** Cached and `--run-file` runs were staged at
  a fixed `/tmp/nvidia_build/` path the build script no longer reads (its work dirs moved
  under a per-run mktemp root), so a patched custom `.run` was silently replaced by a stock
  download and the `.run` cache never backfilled. The build script now takes `--run-file=`
  (mirroring `--update-file`) and bridges through root-owned `/var/cache/nvidia-sysext-stage`
  (0700, no world-writable `/tmp` paths trusted or executed as root). Backfill copies only
  genuinely fresh downloads instead of rewriting multi-GB cache entries every build.
- **Kepler (`legacy-470`) builds work from the install one-liner again** (#92). The 470 build
  patches the driver with the community `nvidia-470xx-linux-mainline` set, a git submodule
  under `third_party/`. The one-liner and `--release` stage only the scripts, and
  `build-on-host.sh` never mounted `third_party/` into the build container, so every on-host
  470 build failed with "470 patch set missing"; CI passed only because it checked out
  submodules. `build-nvidia-sysext.sh` now downloads the patch set from upstream at the pinned
  commit (`PATCH_470XX_COMMIT`) when there is no local copy, on the user's host at build time
  (upstream publishes no license, so this repo does not ship the patches itself).
  `build-on-host.sh` mounts a host copy when one sits next to the scripts (a clone with
  submodules, or `/mnt/<pool>/.config/nvidia-gpu/third_party/`). CI's `legacy-470` smoke
  build now checks out without submodules, so it takes the same download path, and lint
  fails if the pin and the submodule commit differ.
- **The stock backup normally needs no download.** `recover-stock-nvidia.sh` now takes the
  stock `nvidia.raw` from the first of: the running boot environment's `usr@pristine` snapshot
  (taken by TrueNAS right after an install or update, following the origin of a cloned boot
  environment), a `truenas-<version>.update` an on-host build left in `<persist>/cache` if it
  still matches its recorded `.sha256`, and the official `.update` download (about 2 GB).
  `--download` forces the download. The new backup is written to `nvidia-original.raw.tmp`,
  checked against the source's SHA256 and the running kernel, then moved into place, so a
  failed copy never replaces a usable backup; a run that stops first removes the temporary
  file. The installer's and uninstaller's refusal
  messages and the `--check` hint say so.

### Added

- **Catalog refreshes say what changed** (#32). `refresh-catalog.py` writes the added and
  dropped open drivers and the legacy-branch bumps to `--summary-file`. `check-drivers.yml` puts
  them in the commit body and the run summary and passes them to `release.yml` as the
  `change_summary` input, which adds a "What changed" section to the release notes and the
  hardware-test issue (left out when the input is empty, as in a manual tooling release).
- **Persistent build logs.** The on-host build runs in a `--rm` container, so a failed
  cross-compile used to take its `/var/log/nvidia-installer.log` with it, leaving nothing to
  diagnose. Now each build writes two timestamped files to `/mnt/<pool>/.config/nvidia-gpu/logs/`:
  `build-<ts>.log` (the full container console, via `tee`) and `nvidia-installer-<ts>.log`
  (lifted out of the container on success *and* failure). Kept to the newest 3 of each; removed
  by uninstall; printed in the build output and on failure so issue reports can attach them. In
  CI the installer log also rides along in the build output dir.
- Initial release. Driver-only NVIDIA sysext for TrueNAS, forked from the on-host
  build pipeline in [`nvidia-mig-support`](https://github.com/truenas-community-sysexts/nvidia-mig-support).
- **Driver catalog + card-aware picker** (`install-nvidia-driver.sh`): detects the GPU via
  `/sys` (vendor `0x10de` + display class), names the chip via `lspci` when the host's PCI
  database knows it, and recommends a branch. A card newer than that database (e.g. a
  just-released Blackwell) is treated as Turing+ → latest/open. Selectors: `--branch`
  (legacy-580/470 / latest), `--driver=X.Y.Z`, `--custom-run=PATH`, `--run-url=URL`,
  `--release=v<N>`; plus `--list`, `--check`, `--dry-run`, `--kmod`. `--list` and the
  interactive picker show the full open-train matrix and each branch's module flavor.
  Run with no selector, the picker is a **numbered menu** (card-detected row
  preselected, so usually just press Enter), and for drivers that ship both kernel-module
  flavors (515+) it follows up with an open-vs-proprietary prompt defaulted to the
  card's recommendation. `--kmod` still overrides non-interactively.
- **Legacy-branch support**: 470.x (Kepler) builds against modern (6.x) kernels via the
  vendored [`nvidia-470xx-linux-mainline`](https://github.com/joanbm/nvidia-470xx-linux-mainline)
  patch set (git submodule under `third_party/`); 580.x (Maxwell/Pascal/Volta) supported.
  Fermi (390.x) and Tesla gen 1-2 (340.x) are **not** catalog branches: they don't build
  against 6.x kernels unpatched; a detected such card gets no recommendation and must use a
  patched `.run` via `--custom-run` / `--run-url`.
- **Branch-aware installer flags** in `build-nvidia-sysext.sh`: every non-essential flag is
  gated on the installer advertising it in `--advanced-options` (pre-515 legacy installers
  reject `--kernel-module-type`, `--no-rebuild-initramfs`, etc.); forces proprietary where no
  open path exists.
- **Auto-kmod**: open for Turing+, proprietary for legacy; refuses open on pre-Turing cards.
- **Catalog** (`catalog/driver-catalog.json`): `open_latest` is the newest open driver per
  major/train, capped at `open_latest_count` and **never above NVIDIA's `latest.txt`** (so
  betas / not-yet-promoted versions are excluded), each verified to ship a `-no-compat32.run`.
  Refreshed daily by `check-drivers.yml` + `refresh-catalog.py`. Betas / arbitrary versions
  still install via `--driver` / `--run-url`.
- **CI smoke** (`build-sysext.yml`): builds the newest open trains in both open and
  proprietary flavors + the 580 branch + the patched 470, with a concurrency guard.
- **Releases** (`release.yml`): versioned "NVIDIA driver installer `v<N>`" snapshots carrying
  the MIT tooling + catalog (never `nvidia.raw`, because of NVIDIA's EULA; the driver is built on the
  user's host). Zero-input manual dispatch. Superseded: `release.yml` takes an optional
  `change_summary` input, which `check-drivers.yml` fills in when it dispatches a release (see
  the top of this file).
- Ported `build-on-host.sh`, `nvidia-preinit-driver.sh`, `recover-stock-nvidia.sh`, and a
  driver-only `uninstall-nvidia-driver.sh`; the uninstaller is also bundled on `PATH` inside
  the sysext (`/usr/bin/uninstall-nvidia-driver`).
- Shares `/mnt/<pool>/.config/nvidia-gpu/` with `nvidia-mig-support`; documented as the
  driver-swap owner so MIG layers on top in its default mode.

### Fixed

- **Docker waits for the boot scripts, for at most 60 seconds**
  (truenas-community-sysexts/.github#26). TrueNAS starts Docker while PREINIT
  scripts still run. Merging a sysext at boot takes the files of all merged
  sysexts away for a moment, and a container that starts just then can fail
  ("no such file or directory") and stay down. The PREINIT script now makes
  `docker.service` wait until all PREINIT scripts are done. After 60 seconds
  Docker starts regardless, so a stuck script cannot keep apps down.
- **`recover-stock-nvidia.sh` stops when `unsquashfs` is missing.** Without it the stock-backup
  check read every backup as `stale:none found`. The installer and uninstaller already checked;
  recovery now does too, with the installer's message.
- **The release picker stays well under sudo's argument limit.** TrueNAS 24.10 to 25.10 turn on
  sudo's `log_subcmds`, and the sudo they ship kills any command with an argument of 4096 bytes
  or more (`sudo: argv[2] mismatch`). The picker in `get.sh` and `install-nvidia-driver.sh` went
  to `python3 -c` as one argument 28 bytes under that limit. It now runs as `python3 -` from a
  quoted heredoc and reads the release pages from the file named by `RELEASES_FILE`. A test holds
  every inline `-c` program in the scripts under 2048 bytes.
- **The "Open hardware tests" link finds the issues on every box.** With no approved release,
  `get.sh` and the installer linked `preview-hardware-test` issues when the box ran a BETA or RC
  version. A 27 RC box is on the stable 27 train, whose issues carry `hardware-test`, so the link
  showed nothing. It now matches both labels on every box.
- **Release notes no longer print `?` for 390.x and 340.x.** They looked up `legacy-390` and
  `legacy-340` in the catalog, which has no such branches. The notes now say those cards have no
  catalog branch and need a patched `.run`, with a link to `docs/legacy-cards.md`.
- **`--check` reports a pending reboot as a warning, not a driver mismatch** (#124). Right
  after an install, `nvidia-smi` prints "Failed to initialize NVML: Driver/library version
  mismatch" on stdout, and `--check` took that text as the runtime driver version and failed.
  Only a version number now counts. Otherwise `--check` compares the sysext with the loaded
  module (`/sys/module/nvidia/version`): if the sysext has modules for the running kernel it
  warns that a reboot is pending; if not (a TrueNAS update changed the kernel) it fails and
  points at `--rebuild`.
- **TrueNAS 27 RC boxes can build the driver and refresh the stock backup** (#117). TrueNAS 26
  was renamed 27 at 27.0.0-RC.1, and `build-nvidia-sysext.sh` and `recover-stock-nvidia.sh`
  matched only `26.*` and a fixed `TrueNAS-26-BETA` download directory. From 26 on, a BETA or RC
  `.update` now comes from `update-public.sys.truenas.net/TrueNAS-<major>-<BETA|RC>/`. The
  preview train became 27, so releases opened a 27 hardware test instead of one for the retired
  26 beta train.
- **The driver builds on TrueNAS 27 releases.** `build_update_url` had no download location for
  a 26-or-later version without a `-BETA.` or `-RC.` suffix, so on 27.0.0 and 27.0.1 the on-host
  build stopped with "Cannot build .update URL" and `recover-stock-nvidia.sh` with "no known
  download location". Those releases are on `update-public.sys.truenas.net` under
  `TrueNAS-<major>/` (for example `TrueNAS-27/TrueNAS-27.0.1.update`, with its `.sha256`), and
  both scripts now use that.
- **The installer's other `grep -q` checks no longer run in a pipeline under pipefail.** The
  same SIGPIPE race as #132 (shellcheck SC2337) affected six more checks. The one that mattered
  most is the final image check, which piped the whole `unsquashfs -l` listing of `nvidia.raw`
  into `grep -q` and could reject a good image. `--check`'s sysext and kernel-module checks now
  match in `awk`; the others read a here-string.
- **The installer-flag probe no longer drops advertised flags under SIGPIPE.**
  `select_installer_flags` tested the `--advanced-options` output with `printf | grep -q` under
  `set -o pipefail`; when `grep -q` exits early, `printf` can get SIGPIPE and the pipeline fails,
  so a flag the installer does advertise was omitted. On a busy host this dropped
  `--skip-module-load`, and the build then failed with `Kernel module load error: Operation not
  permitted` (#132). The probe now uses a shell substring match.
- **Apps no longer stay down after a TrueNAS update that changed the kernel.** On the first boot
  after such an update, PREINIT put the custom driver back even though it could not load on the
  new kernel. The swap unmerges the sysext for a moment, and with it
  `/usr/bin/nvidia-container-runtime`; Docker does not wait for PREINIT, so containers starting
  just then failed with "no such file or directory" and stayed down (seen going from 27.0.0-RC.1
  to 27.0.1). PREINIT now leaves the stock driver active when the custom one has no modules for
  the running kernel and the stock one does, so GPU apps keep working on it until the rebuild.
  `--check` fails and points at `--rebuild` in that state.
- **Apps no longer stay down after a TrueNAS update that kept the kernel** (#164). PREINIT still
  swapped the custom driver in on the first boot, with the same short gap as above. The stock
  kernel module was already loaded, so the GPU needed a second reboot anyway. PREINIT now leaves
  the stock driver running for that boot and replaces the image on disk without unmerging
  anything; the next reboot switches to the custom driver. `--check` warns "Reboot pending".
- **An install on one pool no longer gets undone by an older one on another.** PREINIT took
  the first `/mnt/*/.config/nvidia-gpu/nvidia.raw` it found, so after a reinstall to pool B,
  pool A's older `nvidia.raw` was restored over it after every TrueNAS update. PREINIT now
  restores the `nvidia.raw` in its own directory (the persist dir the installer registered it
  from) and logs any other pool's copy as ignored; the `/mnt` glob is used only when the script
  runs from outside a persist dir. `--check` checks the registered install without prompting
  and warns about leftover copies on other pools. The uninstaller uses the registered install
  instead of the first config directory, which could be one with no driver in it, and notes
  leftover copies it did not touch.
