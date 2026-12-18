# The driver catalog

[`catalog/driver-catalog.json`](../catalog/driver-catalog.json) is the data the picker reads:
which versions exist, which one each card series wants, and how to map a detected GPU to a
branch. CI refreshes it daily on `main` with no manual upkeep. The installer reads the copy
attached to the release it runs from, so a refresh reaches `--list`, `--branch=latest`, and the
card-detected recommendation on a box once a release that carries it is approved for the box's
train.

## Format

```jsonc
{
  "open_latest_count": 5,
  "open_latest": ["595.80", "590.48.01", "..."],   // newest per major, capped at N, <= latest.txt
  "branches": {
    "latest":     { "track": "open_latest[0]", "kmod": "open", "support": "supported" },
    "legacy-580": { "version": "580.159.04", "kmod": "proprietary",
                    "chips": ["GM","GP","GV"], "support": "supported" },
    "legacy-470": { "version": "470.256.02", "kmod": "proprietary",
                    "chips": ["GK"], "support": "supported" }
  },
  "chip_map": { "GK":"legacy-470", "GP":"legacy-580", "TU":"latest", "...": "..." }
}
```

- **`open_latest`** — the newest open-module-capable (major ≥ 515) driver **per distinct
  major/train**, newest first, capped at `open_latest_count`, and **never above NVIDIA's
  blessed production latest** (`latest.txt`) — so betas / not-yet-promoted versions are
  excluded, and every entry ships a real `-no-compat32.run`. `--branch=latest` resolves to
  `open_latest[0]`. (Install anything outside the list — incl. betas — with `--driver=X.Y.Z`
  or `--run-url=URL`.)
- **`branches`** — one entry per selectable branch. `version` is a fixed pin (legacy) or
  `track` points into `open_latest`. `kmod` is the default module flavor; `support` is
  `supported` (CI-smoke-tested, builds on the current kernel) or `best-effort`
  (needs a patched `.run`).
- **`chip_map`** — NVIDIA chip prefix → branch. The picker tries the longest prefix first,
  so a more specific multi-letter prefix wins over a shorter one that would also match. Only
  branches defined in `branches` may appear here (the validator enforces it). Fermi/Tesla
  (`GF`/`G8`/`G9`/`GT2`) are intentionally absent — those have no buildable branch; a detected
  such card gets no recommendation and must use `--custom-run` / `--run-url`.

## Daily refresh

[`.github/workflows/check-drivers.yml`](../.github/workflows/check-drivers.yml) runs
[`refresh-catalog.py`](../.github/scripts/refresh-catalog.py) every morning:

1. Scrape the autoindex at `https://download.nvidia.com/XFree86/Linux-x86_64/` for every
   `X.Y.Z` / `X.Y` version directory, and read `latest.txt` (NVIDIA's blessed production latest).
2. Recompute `open_latest` — newest open-capable version **per major**, capped at N, **never
   above `latest.txt`**, each verified to ship a `-no-compat32.run` — and each legacy branch's
   `version` (newest release matching that branch's major; NVIDIA still ships occasional
   security updates to legacy branches). The ceiling never drops below the committed
   `open_latest[0]`: some CDN edges serve a stale `latest.txt`, and an older value is logged
   and ignored. If `latest.txt` can't be fetched, `open_latest` is left as it is.
3. Everything else — `chip_map`, `kmod`, `support`, notes — is **preserved verbatim**.
4. Commit `catalog/driver-catalog.json` if it changed.
5. After a commit, dispatch `release.yml` with a summary of the changes. That cuts a
   pre-release and opens the hardware-test issues (see
   [architecture.md](architecture.md#releases--cadence)).

Run it manually from the repo root:

```bash
python3 .github/scripts/refresh-catalog.py          # rewrite if stale
python3 .github/scripts/refresh-catalog.py --check   # exit 1 if a refresh would change it
```

## Editing by hand

You **can** hand-edit `chip_map`, `kmod`, `support`, notes, and `open_latest_count` — those
survive the refresh. Don't hand-pin `open_latest` or a legacy `version`; the daily job
overwrites them. To add a new selectable branch (say a future `legacy-XXX`), add the branch
object **and** its `chips` to `chip_map`, then run `validate-catalog.sh`.

## Validation

[`.github/scripts/validate-catalog.sh`](../.github/scripts/validate-catalog.sh) (run in
`lint.yml`) asserts: required top-level keys, `open_latest` non-empty and well-formed,
every branch has `version`-or-`track` + valid `kmod` + valid `support`, and every
`chip_map` value references a defined branch.
