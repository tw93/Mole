# Synchronization

Mole CLI (Linux) re-implements Mole's product values and safety contracts for Linux; it imports no code from other branches. This file records what was carried over, what is intentionally different, and what is still pending, for two relationships:

- Mole CLI (macOS) (`main`) and Mole CLI (Linux) (`linux`)
- Mole CLI (Windows) (`windows`) and Mole CLI (Linux) (`linux`)

Each row names the source (branch, commit or entry), the Linux status (`Pending`, `Implemented`, `Intentional difference` or `Not applicable`) with a reason, and the verification. Only a published `V*-linux` release proves `Released`.

## 2027-01-02: Analyze live scans

| Contract | Source | Status | Verification |
|---|---|---|---|
| Analyze applies ready child results together before building the next view | Mole CLI (macOS) `624283be` (#2862) | Implemented in `cmd/analyze/update.go`. Mole CLI (Linux) handles up to 32 events per update, leaving time for keys and ticks. | `TestLiveScanBatchesReadyChildren` and `TestLiveScanYieldsWithQueuedChildren`. |

## 2026-12-30: Analyze cursor and filters, Status memory and disk readings

| Contract | Source | Status | Verification |
|---|---|---|---|
| The Analyze cursor stays on its path across the rescan after a delete or Back and across the overview's last size, and Back to the overview keeps the sizes measured meanwhile | Mole CLI (macOS) `68f4a571` (#2773) | Implemented in `cmd/analyze/{model,update}.go`, with one addition | `cmd/analyze/rescan_cursor_test.go` and the three `TestGoBackToOverview*Meanwhile` cases. The Linux overview has no `ensureVisibleOverviewSelection`, so its final sort moves a cursor off a row measured as empty, which the view hides (`TestOverviewFinalSortLeavesARowMeasuredEmpty`). |
| Analyze filters match composed and decomposed accents | Mole CLI (macOS) `1d3c4803` (#2775) | Implemented in `filterText`, without the sibling path cache | Linux keeps the bytes of a name copied from a Mac. A saved listing holds 30 rows and Top Files 20, so each path is folded directly. `TestFiltersMatchComposedAndDecomposedAccents`. |
| The memory pressure diagnosis names the largest memory user among all processes | Mole CLI (macOS) `1634b745` (#2772) | Implemented in `topMemoryProcess` | It looked only at the five busiest by CPU. `TestMemoryDiagnosisNamesAnIdleProcess`. The other parts of #2772 handle `pmset` and `system_profiler`: Not applicable. |
| One-shot `mo status --json` reports disk I/O | Mole CLI (macOS) `73106872` (#2788) | Implemented in `NewCollector`, with the 100 ms minimum interval of #2716, since the first dashboard frame can follow the baseline by a few milliseconds | `TestCollectReportsDiskIOSinceStartup`, `TestDiskIORatesUseMinimumInterval`, `TestNewCollectorSurvivesDiskCounterPanic`. During a direct write on Debian 12 x86_64 the old build printed 0 and the new one 2.2 to 2.5 GB/s. |
| GPU and fan readings stay live between full refreshes in `mo status --watch` | Mole CLI (macOS) `26db4831` (I-303) | Pending | Temperatures, fans and GPU use refresh every 30 seconds here (`slowRefreshInterval`). Before reading them each second, measure on a real laptop what a pass over hwmon and DRM costs, and whether it wakes a suspended GPU. |

All new cases ran on Debian 12 x86_64 as a normal user; each fails when the condition it covers is removed.

## 2026-12-27: uv's cache folder from a project's settings (released in V0.12.0-linux on 2026-12-27)

| Contract | Source | Status | Verification |
|---|---|---|---|
| `uv cache prune` never runs on a folder a project's `uv.toml` names | Mole CLI (Linux), found in review | Implemented in `clean_uv_cache` (`bin/clean.sh`) | uv reads `cache-dir` from the folder it runs in, and prune deletes everything there that is not uv's: with uv 0.12.23 a project's photos went. Both commands now run from `/`, the prune names the folder, and a folder holding anything that is not uv's is left alone (uv 0.14 refuses only one without its `CACHEDIR.TAG`). Locked by the `uv.toml` case in `tests/clean.bats`. |
| The same in Mole CLI (macOS) `clean_uv_cache` in `lib/clean/dev.sh` and Mole CLI (Windows) `Clear-UvCache` in `lib/clean/dev.ps1` | Mole CLI (Linux) | Implemented there: Mole CLI (macOS) `f5c4eb91` (I-293), Mole CLI (Windows) `e080a095` (I-49) | Both now run uv from `/` or the drive root without a project config, and prune a configured folder only when it holds nothing but uv's own entries. |
| `pnpm store prune` | Mole CLI (macOS) `clean_pnpm_stores` | Implemented, with an intentional difference | It gets an empty cache folder, because pnpm 12 also drops metadata and expired `pnpx` packages that a server may run from, and it is skipped on filesystems where pnpm clones files. |

## 2026-12-11: CLI end-of-options handling

| Contract | Source | Status | Verification |
|---|---|---|---|
| Arguments after `--` reach Analyze and Uninstall as literal operands | Mole CLI (macOS), I-209 and `a09130e5` | Implemented in `mole` and `bin/uninstall.sh` | Both fixture regressions fail before the fix and pass after it on `594fa511`. The same changed files passed all 66 cases in `tests/uninstall.bats` on Debian 12 ARM64 from `64a8d700`. The ARM64 analyzer also found a file inside a literal `--debug` directory with global debugging on and off. |

## History JSON and parser completion

Mole CLI (Linux) renders malformed UTF-8 bytes in legacy log fields as replacement characters, following Mole CLI (macOS) `history_json_escape`. `bin/history.sh` requires both parser stages to finish before printing either report. `tests/history.bats` covers strict UTF-8 decoding, unchanged stored bytes, and failures after each stage has produced output.

## Status hardware capacity

Mole CLI (Linux) implements the capacity recovery in Mole CLI (macOS) `9bc16619` and Mole CLI (Windows) `391e6f90` (CLI-SYNC-42). In `cmd/status`, the header follows live RAM and the displayed root filesystem while machine identity stays cached for ten minutes. `TestCollectFullFillsHardwareAndCachesIt` covers resizing, missing samples and the fallback for a filtered root.

## Status watch lifetime

As in Mole CLI (macOS) `7c9ec450`, Mole CLI (Linux) keeps the launcher's PID for `mo status --watch`. The Linux launcher still uses `bin/status.sh` to check for the binary. `tests/status.bats` checks that terminating that PID closes the stream with and without `--debug`.

## Status argument validation

Mole CLI (Linux) implements Mole CLI (macOS) #2350 in `cmd/status/main.go`. `TestParseArgsRejectsBadInvocations` covers unexpected positional arguments and options that would otherwise be skipped. [Native Linux verification](https://github.com/Yuxin-Qiao/Mole/actions/runs/48923381044)

## Analyze parent sizes after a refresh

Mole CLI (Linux) implements the behavior proposed for Mole CLI (macOS) in #2815. Refreshing a folder invalidates its parents' totals even when their modification times stay the same. `TestManualRefreshUpdatesParentSize` covers Back and the session cache. `TestInvalidateCacheTreeDropsChildSnapshotsInOneSave` covers the on-disk entries.

## Analyze overview percentages

Implemented in Mole CLI (Linux) following Mole CLI (macOS) `d6707e12` (#2694). The `mo analyze` percentages use the JSON total so that a row inside User Cache stays visible without adding its bytes twice. `TestOverviewPercentagesCountCoveredRowsOnce` passed on Debian 12 arm64 with Home at 60.0% of the total, up from 54.5%.

## Analyze Trash confirmation (released in V0.12.0-linux)

Mole CLI (Linux) reserves space for the wrapped confirmation and filter in both lists, following Mole CLI (macOS) `6f3d862c` (#2708). `TestDeleteConfirmationFitsShortTerminal` checks the selected row, prompt and scroll position after cancellation. `TestResizeDuringDeleteConfirmation` checks that Enter waits when the prompt itself cannot fit.

Mole CLI (Linux) wraps the target by terminal cells and keeps the keys together when they fit, as in Mole CLI (Windows) `7f8a8b4e`. `TestDeleteConfirmationKeepsFilename` covers the right-edge hyphen fixed in Mole CLI (macOS) `d80af06c` (#2722).

## Analyze Trash failure feedback

The wrapped Trash failure and audit warning feedback from Mole CLI (macOS) tw93/Mole#2330 is implemented in Mole CLI (Linux) `cmd/analyze/view.go`. This supersedes the earlier pending note for that change. `TestDeleteFailurePartialAndAuditWarningRenderInViews` covers total failure, partial success and an audit log warning. [Linux verification](https://github.com/Yuxin-Qiao/Mole/actions/runs/48922422439)

## Intentional differences

| Contract | Status | Reason |
| --- | --- | --- |
| Shared bash core (`lib/core/file_ops.sh`) | Intentional difference | Re-implemented for GNU tools; the macOS core pins BSD `/usr/bin/stat`, whose `-f` means something else under GNU coreutils (maintainer 2026-11-01). |
| Privileged Trash staging under `/Library` | Not applicable | Linux Mole never deletes or moves arbitrary paths as root; root cleanup runs only through distribution commands. |
| Finder, TCC, LaunchServices, APFS clone handling | Not applicable | macOS-only mechanisms. |

## Implemented on `linux` (2026-11-01, released in V0.1.0-linux on 2026-11-02)

Released: tag `V0.1.0-linux` on `417e4c2d`, x86_64 and aarch64 archives with `SHA256SUMS.txt`, installed from the public `install.sh` into a fresh home on the Omarchy VM and `mo update` reporting 0.1.0 as latest. Shipped with the Flatpak inventory, uninstall and unused-runtime paths verified only against a fake `flatpak` (the maintainer accepted this, 2026-11-02); on 2026-11-02 they were run against real flatpak 1.14 on Ubuntu 24.04 by `.github/workflows/real-tools.yml` (see the clean row).

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| Trash by default, operations.log row per change, dry-run lists exactly what runs | `main` `docs/SECURITY_DESIGN.md` | Implemented | `internal/xdgtrash` + `bin/trash-go`, `lib/core/delete.sh`; Go tests and a real fixture uninstall on the Omarchy VM, incl. a broken-helper red run. Caches in Clean's allowlist are removed directly (see `AGENTS.md`). |
| Running-owner check before every cache deletion | `main` `lib/core/file_ops.sh` | Implemented | Owner process names per rule in `lib/clean/rules.sh` (Flatpak app caches ask `flatpak ps`); an unrunnable probe counts as running. `tests/clean.bats`, red-run on the VM. |
| Exact-evidence uninstall leftovers, no vendor wildcards | `main` `AGENTS.md` | Implemented | `lib/uninstall/inventory.sh` (package id, desktop ids, and a `StartupWMClass` only one launcher declares); data rows unchecked by default. `tests/uninstall.bats`, red-run on the VM. |
| Main menu, colors, icons, key bindings, paginated multi-select | `main` `mole`, `lib/core/ui.sh`, `lib/ui/menu_paginated.sh` | Implemented | Menu copied as is; frame captured on the VM. |
| Developer cache list | `main` `lib/clean/dev.sh` | Implemented | Mapped to each tool's Linux cache folder in `lib/clean/rules.sh`; macOS-only apps and download stores without a cache folder have no row. |
| analyze and status TUIs | `main` `cmd/analyze`, `cmd/status` | Implemented | Forked and ported (mountinfo, GNU `du --exclude`, sysfs, PSI health); 245 and 209 tests pass on the VM. |
| optimize: task catalog, one outcome per task, dry run, summary block | `main` `bin/optimize.sh`, `lib/optimize/outcomes.sh` | Implemented | `bin/optimize.sh`, `lib/optimize/tasks.sh` with Linux tasks (fontconfig, launcher index, browser SQLite VACUUM after an integrity check, failed units, broken launchers and autostart, pacman orphans and lock, TRIM, power-manager conflicts); no sudo. `tests/optimize.bats`, each guard red-run on the VM; real run on the Omarchy VM. Unused Flatpak runtimes belong to clean (see its row). |
| sudo asked once, before work, on Mole's own prompt line | `main` `bin/clean.sh` `prompt_for_system_clean`, `lib/core/sudo.sh` | Implemented | `mole_sudo_ready` / `mole_sudo_end` in `lib/core/common.sh`: sudo still reads the password, Touch ID has no Linux counterpart. `tests/clean.bats`, password flows on the devbox. |
| clean: browser profile caches, Electron app caches and logs, developer caches, AI agent old versions, editor `.obsolete` extensions | `main` `lib/clean/user.sh`, `lib/clean/app_caches.sh`, `lib/clean/dev.sh` | Implemented | For `.obsolete`, `mole_select_obsolete_extensions` follows `_mole_obsolete_extension_keys` on `main` (ff84153d) by requiring a top-level boolean true. Without Python 3 the Linux selector keeps every extension. Verified by the complete-object case in `tests/clean.bats`. `lib/clean/rules.sh` with owners per rule; not ported: Spotify (offline music), Zoom and podman tmp (layout unconfirmed), ms-playwright and Gradle `caches`/`daemon` (Mac whitelists them), copilot CLI, curl/wget (Steam shadercache was added in 0.2.0, below). `paccache -ruk0` waits for the maintainer. |
| clean: JetBrains, Deno, uv, Bazel narrowed; dry run sizes only what a real run removes | `main` `lib/core/base.sh` JetBrains protection, `lib/clean/user.sh` DENO_DIR, `lib/clean/dev.sh` `uv cache prune` | Implemented | `tests/clean.bats`, each guard red-run on the VM. |
| clean `--whitelist` | `main` `bin/clean.sh`, `lib/core/base.sh` | Intentional difference | Linux stores rule labels as well as paths, because one label covers many profile folders; a path also keeps a single child of a rule, so `~/.npm/_cacache/*` works as on Mac. |
| clean: unused Flatpak runtimes, core dump and container reports | `main` `lib/clean/system.sh`, `lib/clean/dev.sh` Docker row | Implemented | Only the user installation is cleaned; the system one is reported with its command when it holds runtimes, and uninstall removes system and custom installations through sudo. Verified against real flatpak by `.github/workflows/real-tools.yml` (2026-11-02, Ubuntu 24.04): `mo uninstall --list` finds a user app, uninstall removes it through flatpak and keeps `~/.var/app/<id>` data (then listed as an orphan), its cache is cleaned, and `mo clean` freed 2.11 GB of unused runtime (4.2 MB left). The same job runs Snap's `hello-world`: its cache is found, skipped while a process runs in the snap's `snap.hello-world.*.scope`, and cleaned afterwards. Off a terminal flatpak answers its own prompt with "n", so the job adds `-y` through a PATH shim. |
| uninstall: running check for long and wrapped process names, key drain, user units stopped, launcher index refresh, profiles held back, last used, deeper leftovers, `--list` JSON, back to list | `main` `bin/uninstall.sh`, `lib/uninstall/batch.sh`, `review.sh` | Implemented | `tests/uninstall*.bats`; key drain also checked in tmux. |
| optimize: more browser DBs, Thunderbird, broken start commands, root-owned files, icon cache | `main` `lib/optimize/tasks.sh` SQLite, login items | Implemented | Cookies and Login Data never opened. |
| analyze: mount rule, noatime-aware unused label, Flatpak/Steam/Podman/journal/core dump rows | `main` `cmd/analyze` | Implemented | Go tests with fake mountinfo (btrfs Omarchy layout, sshfs, overlay, separate ext4 `/home`). |
| status: power draw, zram, CPU clock, P/E cores, peripheral batteries, per-card NVIDIA, sleeping dGPU left asleep, Intel busy | `main` `cmd/status` | Implemented | Peripherals also shown on the Power card (Mac: JSON only). |
| update: `--force`, prerelease skip, installed-copy guard, menu notice | `main` `mole` update notice, `bin/update` | Implemented | Versions compare by their X.Y.Z core, so a prerelease updates to its stable release and a broken VERSION is repaired; no downgrade, `--force` included; the notice shows only in the installed tree. `--nightly` implemented 2026-11-04 from source like `main`, with a Mole-owned Go toolchain when the user has none (AGENTS.md, Install); Mole CLI (Windows) already updates from its branch head, so it needs no flag; `completion` and `history` left out (maintainer 2026-11-01). |

## Implemented on `linux` for 0.11.0: Fedora and Fedora Atomic (tw93/Mole#2658, maintainer 2026-12-23; released in V0.11.0-linux on 2026-12-23)

Mole CLI (macOS) and Mole CLI (Windows) have no counterpart; every row is Linux only.

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| uninstall: dnf apps, and packages layered with rpm-ostree | Mole's apt path | Implemented, Linux only | `sudo dnf remove` with dnf's own prompt; `sudo rpm-ostree uninstall`, logged `STAGED` until the restart. `tests/uninstall.bats`; real removals on Fedora 45 (dnf5) and Fedora CoreOS 45, the latter checked again after a reboot. |
| clean: rpm-ostree's repository metadata, dnf's per-user cache | none | Implemented, Linux only | `sudo rpm-ostree cleanup --base --repomd`; both deployments stayed on Fedora CoreOS 45. Packages dnf kept are only reported. `tests/clean.bats`. |
| optimize: unneeded packages, `.rpmnew` merges, a system waiting for a restart | apt's reports | Implemented, Linux only | Report only. `tests/optimize.bats`; real runs on both systems. |

## Implemented on `linux` for 0.4.0: Debian and Ubuntu (maintainer 2026-11-02; released in V0.4.0-linux on 2026-11-04)

Mole CLI (macOS) and Mole CLI (Windows) have no counterpart; every row is Linux only. Learned from ubuntu-cleaner, mostly what not to do (study ledger in `docs/oss-research.md`). Real tools on 2026-11-02, `real-tools.yml` run 41404562979 on Ubuntu 24.04 (`c65db7c4`): a local two-revision snap was reported as `sudo snap remove mole-probe --revision=x1` and kept, `--yes` refused it while `~/snap/mole-probe` held a file and removed it once empty; xterm was listed, removed through apt and then reported as an `rc` package; optimize also found the runner's own unneeded LLDB libraries, `apport-core-dump-handler` left as `rc` and `/etc/ca-certificates.conf.dpkg-old`.

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| clean: apt package files that can no longer be downloaded | ubuntu-cleaner `aptcache_plugin` (it deletes the files as root; refused) | Implemented, Linux only | `sudo apt-get autoclean` as a sudo item, counted from `apt-get -s autoclean`, skipped while apt, dpkg or unattended-upgrade runs or that cannot be told. `tests/clean.bats`; real run on the devbox (Debian 12) removed a stale `.deb`. |
| clean: Snap's previous revisions reported, never removed | none | Implemented, Linux only | They are what `snap revert` uses, like the second version paccache keeps. `tests/clean.bats`; real snap in `real-tools.yml`. |
| optimize: `apt-get -s autoremove`, `rc` packages, `.dpkg-*` and `.ucf-*` merges | ubuntu-cleaner `autoremoval_plugin`, `packageconfigs_plugin` (both remove; Mole reports) | Implemented, Linux only | `lib/optimize/tasks.sh`, report only. `tests/optimize.bats`; real run on the devbox after uninstalling xterm reported its `rc` configuration and the unneeded `xbitmaps`. |
| uninstall: apt and Snap apps | Mole's pacman path | Implemented, Linux only | `apt-mark showmanual` packages owning a launcher, `sudo apt-get remove` with apt's own prompt, dependents named first; snaps with a launcher, `sudo snap remove`. `tests/uninstall.bats`; tmux run on the devbox removed xterm through Mole's password line and apt's `[Y/n]`; real snap and apt in `real-tools.yml`. |

## Implemented on `linux` for 0.3.0 (aligned with Mole CLI (Windows), maintainer 2026-11-02; released in V0.3.0-linux on 2026-11-02)

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| `mo purge` with `--dry-run`, `--paths`, `--yes` | `main` `bin/purge.sh`, `lib/clean/project.sh`, `purge_shared.sh`; `windows` `bin/purge.ps1` | Implemented | `lib/purge/scan.sh`, `bin/purge.sh`, sink `mole_remove_artifact`. Stricter than Mac: every target needs its tool's project file beside it (Mac accepts the name below a project). `build`, `dist`, `coverage`, `vendor`, `bin`, `obj` and `_build` only inside a git repository, and a `.git` git cannot read keeps the folder. Same as Mac: 7-day activity, authored-content probe (`.git`, keypairs, git-tracked files), the node_modules lockfile and install-record rule, recent rows unselected. Busy check covers every target, by cwd, exe, path arguments and `VIRTUAL_ENV` in `/proc`, inside the project or exactly at a project folder above it (monorepos). Not ported: cloud-storage roots, dataless folders (macOS only), `__pycache__`. `tests/purge.bats` (17), tmux run on the devbox, independent review in three rounds (22 findings, 20 fixed, 2 kept as known gaps). |
| `mo history`, `--json`, `--limit N` | `main` `bin/history.sh`; `windows` `bin/history.ps1` (CLI-SYNC-13) | Implemented | `bin/history.sh` reads `operations.log` with one awk pass; rows now carry `run=<id>` and always end in one parenthesis-free `(detail)` (`-` when none), as on Windows; rows from 0.1.0 and 0.2.0 without either are grouped while the command stays the same. JSON keeps `logs`, `limit`, `sessions` and `operations`; action buckets are removed, trashed, skipped, failed, other. Invalid arguments exit 1 (Mac), not 2 (Windows). `tests/history.bats`. |
| GPU shader caches opt-in, `mo clean --gpu-shaders` | `windows` `bin/clean.ps1` (CLI-SYNC-15) | Implemented | Mesa, NVIDIA, Steam shadercache (native and Flatpak) and Lutris shaders moved to `mole_gpu_shader_rules`, section "GPU shaders", skipped without the flag; browser shader caches stay in the default clean. `tests/clean.bats` Steam and Lutris cases fail against 0.2.0. |
| `--debug` session log, install source in `mo --version` | `windows` CLI-SYNC-11, `main` `lib/core/log.sh` | Implemented | `$XDG_STATE_HOME/mole/mole_debug_session.log`, cleared per run, a header without user or machine names, the path printed at the end; `Install: Release`, `Source (<commit>)` or `Manual`. `tests/history.bats`. |

## Implemented on `linux` for 0.2.0 (released in V0.2.0-linux on 2026-11-02)

Released: tag `V0.2.0-linux` on `30e358d7`, x86_64 and aarch64 archives with `SHA256SUMS.txt` (the release workflow installed each for a fresh user); `mo update` on the Omarchy VM moved its 0.1.0 install to 0.2.0 after verifying the archive. A manual fresh install from the public `install.sh` was cut off when the ThinkPad dropped off the network, then rerun on 2026-11-02 through a UU Remote port mapping: the public script (byte-identical to the branch) verified and installed the release archive into an empty home with `--archive`/`--sums`, and `--version`, `clean --dry-run`, `uninstall --list`, `optimize --dry-run`, `status --json`, `update` and `remove --yes` all exited 0. The VM's own download of the asset from github.com was reset twice on that network while the API answered, so the archive came from this Mac.

Learned from xdg-ninja, pacutils `pacreport`, rebuild-detector, lostfiles, cleansys, Spruce, Cleanr and Omarchy's own update script (study ledger in `docs/oss-research.md`). Every row was tested on the Omarchy VM (ext4). btrfs and snapper were also run for real on 2026-11-02 in a throwaway VM with Omarchy's layout and snapper config: the clean row, the freed total, the uninstall line, the analyze note, the status allocation (matching `btrfs fi df`) and a separate `@pkg` (no note) all behaved as designed. Snap and real GPU fdinfo are still verified only against fixtures.

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| Space held by btrfs snapshots is not reported as freed | Omarchy `bin/omarchy-update` (prune before the snapshot) | Implemented, Linux only | `lib/core/snapshots.sh`; paccache bytes on a snapshotted root leave the freed total, uninstall adds one line, analyze says snapshots exist when `/.snapshots` cannot be listed. bats and Go tests, 11 red runs. Mole CLI (macOS): Not applicable (APFS local snapshots are its own row). |
| New cache rules: sccache, Steam shadercache (native and Flatpak), WebKitGTK, Thunderbird cache2, Telegram cache, Heroic, gnome-software, Lutris shaders and installer, Wine installers, Snap app caches | `main` `lib/clean/app_caches.sh` (Steam, Telegram), cleansys, Spruce | Implemented | `lib/clean/rules.sh`, new `snap:<name>` owner in `bin/clean.sh`; inside a Flatpak or Snap cache, Spotify's offline music and model stores stay; 22 red runs plus review fixes. Playwright and Cypress stay out, matching the macOS protection (tw93/Mole#1400). |
| Uninstall leftovers from xdg-ninja's catalog, hand reviewed | xdg-ninja `ebf481a` (MIT, `THIRD-PARTY-NOTICES.md`) | Implemented, Linux only | 74 exact paths in `mole_app_xdg_ninja_paths` after an independent review removed five credential stores; claims and holdback apply; `tests/uninstall.bats`, red runs. Mole CLI (macOS) has its own bundle-id catalog. |
| optimize reports: pending `.pacnew`, AUR rebuilds, unowned files, broken home links | pacutils `pacreport`, rebuild-detector (ISC, approach only), lostfiles (exclusions as negative fixtures) | Implemented, Linux only | `lib/optimize/tasks.sh`, report only, no sudo; 0.05 to 0.8 s each on the VM. |
| status: apps grouped by cgroup, per-process GPU memory, btrfs allocation | Mole Mac groups processes by app | Implemented | `cmd/status`; Go tests with fixture `/proc` and `/sys`; 5.6 ms per process sample on the VM. Mole CLI (macOS) lists plain processes: Intentional difference. |
| analyze delete progress | `main` analyze | Not applicable | Every delete is one rename into the Trash, and cross-device moves are refused, so there is no slow path to show. |

## Implemented on `linux` after 0.5.0 (released in V0.6.0-linux on 2026-11-10)

From a 2026-11-09 review of `main` and `windows` fixes against this branch. Each row's regression failed on the previous code.

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| A stored timestamp in the future reads as expired in the analyze overview and scan caches | `main` `1493ee17` (`stampWithin`) | Implemented | Ported as is; `cmd/analyze/cache_clock_test.go`. |
| `mo status` shortens names by display width | `main` `c70d4731` (#1917) | Implemented | `shorten` counts terminal cells (`ansi.StringWidth`, `ansi.Truncate`); the rune cut already kept characters whole, but a CJK name took twice its budget. `TestShorten`. |
| A disk is critical only at 90% used with under 30 GB free | `main` `e694d6d3` (`diskIsCritical`, the Mole Mac and Mole for Windows rule) | Implemented | The health message and the diagnosis line use it; the score's percentage curve is unchanged. `TestDiskCriticalNeedsNinetyPercentAndUnderThirtyGBFree`. The battery cycle change in the same commit is not ported: it follows Apple's rated 1000 cycles, which Linux laptops do not share. |
| Puppeteer's browser installs are not a cache | `main` `4cd5be26` (drops its "Puppeteer browser cache" row and protects `~/.cache/puppeteer`) | Implemented | The `Puppeteer browsers` rule is gone, like ms-playwright and Cypress (`docs/oss-research.md`); `tests/clean.bats` keeps a Puppeteer browser through `clean_user_rules`, and no rule root may be one of these installs. |
| Held-back data stays unselected when it is a Flatpak orphan; game libraries, virtual machines and model stores are held back | `main` `.claude/rules/uninstall.md` (`--with-data` keeps game libraries and CrossOver/Whisky bottles unselected) | Implemented, Linux only | An orphan whose folder `mole_leftover_holdback` names is listed in the data review unselected, and `remove_packages` takes only selected app rows; Flatpak Steam and Bottles, GNOME Boxes and the AGENTS.md model stores join the list; the dry run and the prompt count only apps that will go. `tests/uninstall.bats`. |
| Open and mapped files of other processes keep a project busy, and an unfinished listing fails closed | `main` `157296a6`, `windows` `659bc206`, Mole Mac `32c2b1a71` | Implemented | `/proc/<pid>/fd` and `/proc/<pid>/maps` read in one pass under `MOLE_PURGE_PROBE_TIMEOUT`, `tests/purge.bats`; mapped case red without the maps read and unfinished case red without the end mark, on devbox. |
| `mo clean` stops when the shell may not write, named by the refusal, and a full disk still cleans | `main` `refuse_cleanup_without_write_access` | Implemented | Checks `~/.cache` and `~/.local/share`, stopping when every one that exists refuses, the same rule as `main`; `tests/clean.bats`. |
| Menu search matches every word in any order | `main` `1de902bf` | Implemented | `tests/menu_search_pty.py` through `tests/purge.bats`. |
| Finder metadata timestamps in `mo purge` | Mole CLI (macOS) [#2158](https://github.com/tw93/Mole/pull/2158), issue #2157 | Implemented | `lib/purge/scan.sh` excludes regular `.DS_Store` files from post-install and activity timestamp evidence. `tests/purge.bats` covers package edits, tracked files and directory activity. |
| Analyze keeps the tail of long names on narrow terminals | `main` `60a64902` | Implemented | `TestNarrowRowsKeepTheTailOfLongSiblingNames`. |
| An analyze overview row outlasts the per-folder `du` limit, `--json` keeps it, and quitting ends a running `du` | `main` `d44c9f5f` (#1956) | Implemented | `cmd/analyze/overview_timeout_test.go`, run on devbox after removing the source's `darwin` build tag. |
| Sudo gate: typed password characters never skip and never reach the shell | `main` AGENTS.md Critical Safety Rules (the Space-skip cases in `tests/clean_core.bats`) | Implemented (released in V0.6.0-linux) | An ordinary key drops what was typed and goes to sudo's prompt as Enter does; Space and q drop what follows them. Before, the second key printed Skipped and the rest of the password reached the shell. `tests/clean_sudo_gate_pty.py`, red on the previous code. |
| Test path seams cannot redirect cleanup in a real run | `main` `2ed8427b` (`mole_test_path_override`) | Implemented, by another route (released in V0.6.0-linux) | The seven locations that pick what uninstall offers, what clean removes or what runs under sudo are globals set at load, never read from the environment; this branch has no test-mode variable to guard with. `tests/uninstall.bats`. |
| Virtual machines, game bottles and local-only chat stores stay unselected with `--with-data` | `main` `5cbe27b7` (UTM, VirtualBuddy) | Implemented (released in V0.6.0-linux) | Native `gnome-boxes` and `bottles`, Signal, Element, Session and Jami (native and Flatpak) and Flatpak Viber join `mole_leftover_holdback`. `tests/uninstall.bats`. |
| Byte sizes step up a unit when rounding reaches it | `main` `2335f055` (#1914) | Implemented (released in V0.6.0-linux) | `BytesSI`, and here also `BytesBinShort`, `BytesBinCompact` and analyze's `formatNumber`; `internal/units/bytes_test.go`. |
| Analyze measures names by grapheme width | `main` `8098ac2c` | Implemented (released in V0.6.0-linux) | `ansi.StringWidth`, `Truncate` and `TruncateLeft` replace the rune table; a wide grapheme at the cut no longer overshoots the column by one cell, which `main`'s `truncateMiddle` still can. `TestUnicodeColumnsPreserveGraphemes`. |
| Status shows resize guidance when the dashboard cannot fit | `main` `275036d6` (#1904) | Implemented (released in V0.6.0-linux) | Height-driven, so the PSI, zram and btrfs rows count: 22 rows at width 120, 35 at width 80. `cmd/status/short_height_test.go`. |
| `mo history` stays fast near the log's rotation size | `main` `0afbb83c` (awk condenser) | Implemented, by another route (released in V0.6.0-linux) | The parser here was already awk; the cost was appending every record to Bash arrays. `history_keep_newest` passes on only the newest `--limit` sessions and operations. Devbox, 5 MB log of 47,740 lines: 1.8 s to 0.1 s (text), 1.8 s to 0.15 s (`--json`); output byte-identical to the previous code at limits 1, 5, 20 and 200. |

## Implemented on `linux` after 0.6.0 (released in V0.7.0-linux on 2026-11-18)

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| A network or disk rate just under a precision step prints as the next one (`1.0 MB/s`, `10 MB/s`), not `1.00` or `10.0` | `main` `397ee6ef` (#1981) | Implemented | `formatRate` and `formatRateCompact` were the same code as `main` before the fix; ported as is with its tests (`TestFormatRate`, `TestFormatRateCompact`), run on the devbox from a `GOOS=linux` test binary. |
| The old-Downloads overview total skips a share or FUSE mount that is itself a child of Downloads; local disks and btrfs subvolumes are still measured | `main` #1992 (`getDirectorySizeFromDuSkippingImmediateChild`, `measureOldDownloads`) | Implemented (`997e44d2`) | `TestOldDownloadsSkipsAForeignMountChild`, red with the skip disabled; `go test ./...` on the devbox as user `mole`. The Home row's per-child du already skipped a mounted child at the time; it now runs one du over Home (row below). Overview cache schema 12. |
| Home overview counts a file hard-linked across its children, or between Home and a child, once; only the immediate `~/.cache` stays out and nested `.cache` folders are still counted | `main` #2014, reported for Linux in #2013 | Implemented | Mole CLI (macOS) passes every child to one `du -c`, but uutils du 0.2.2 (Ubuntu 25.10's default) counts each operand's links separately (3072 KiB for one 1 MiB file under three operands, measured on the devbox), so Linux runs one `du` over Home with the literal `~/.cache` path excluded, the way foreign mounts already are; the bounded Go fallback shares the scan's identity set. `TestHomeOverviewCountsHardlinksAcrossChildrenOnce` reads 6291456 B on the old code under GNU du 9.1 and uutils du 0.2.2 and passes on the new one with both; `go test ./...` on the devbox as user `mole`. Overview cache schema 13. A home path holding `*?[]\` relies on du honoring escaped `--exclude` patterns, which uutils does not, so there `~/.cache` would still be counted. |
| The analyze cursor reaches every rendered row | `main` #1996 | Not applicable | Linux renders every overview row; no row is hidden when empty, so no skip loop exists to step over it. |
| Per-item size probe and optimize task timeouts skip one item or task instead of cancelling the run | `main` #1998, #2004 | Not applicable | Linux re-implements both: Clean sizes through its own rules, and `lib/optimize/tasks.sh` reports a 124 per task (`opt_outcome unavailable`) without propagating it. |
| `install.sh --latest`, and so `mo update`, finds a Linux release that sits early on a full releases page | #1984 (Linux only) | Implemented | awk read on after the first match while `grep` was still writing a 1.6 MB page, so SIGPIPE plus `pipefail` dropped the tag and 0.4.0 to 0.6.0 reported no release. awk now reads the whole page; the Go toolchain lookup's `grep \| head -1` took the same shape. `tests/install.bats` (`a Linux release early on a full releases page is still found (#1984)`), red on the old line on the devbox. Mole CLI (macOS) reads `/releases/latest`, one release and one match, and Mole CLI (Windows) parses the JSON in PowerShell, so neither has the pipe: Not applicable. Installed 0.6.0 and older keep the old `install.sh`, which a reinstall of 0.6.0 brings back, so they need the plain installer once after the next release, or Nightly. |

## Implemented on `linux` after 0.7.0 (released in V0.7.1-linux on 2026-11-21)

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| Analyze refuses moving a session socket folder in the temp directory, or anything inside it: `tmux-<uid>`, a hand-started ssh-agent's `ssh-` folder (10 or 12 alphanumerics), `.X11-unix` and `.ICE-unix` directly under `/tmp` or a sane `$TMPDIR`; `/tmp` itself is refused as an exact path | `main` `90b3e1a8` (Mole Mac I-289) | Implemented in the same commit | `TestAnalyzeDeleteRefusesSessionSocketFoldersInTmp`, `TestAnalyzeDeleteRefusesAHandStartedAgentFolderInTMPDIR`, `TestAnalyzeDeleteIgnoresATMPDIRThatIsHome`, `TestAnalyzeDeleteKeepsWalkingPastATMPDIRInsideASocketFolder` and `TestAnalyzeDeleteRefusesSessionSocketFoldersThroughALinkToTmp`, run on Debian 12 as a non-root user; the refusal cases fail on the previous guard, and `go test ./...` passes. The names are Linux's own: no launchd folder, and the ICE folder is added. |
| Analyze oplog size formatter steps 999,999 B up to `1.0MB` and 999,950,000 B up to `1.00GB` instead of `1000KB` / `1000.0MB` | `main` `c4a99749` (#2036, I-85) | Implemented in the same commit | `TestLogSizeTextMatchesShellBytesToHuman` in `cmd/analyze/oplog_test.go`; new boundary cases failed on the previous `logSizeText` and pass with `go test ./cmd/analyze`. |

## Implemented on `linux` after 0.7.1 (released in V0.8.0-linux on 2026-11-27)

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| Analyze refuses moving any socket in the temp directory and any direct child folder of it that holds one, read by type with `lstat` and a no-follow listing capped at 4096 entries: a database server's `.s.PGSQL.5432`, an agent folder whatever its name. Only a direct child's own entries are read, so zellij's `zellij-<uid>` folder, whose sockets sit one level lower, is not covered. A link to a socket folder is refused with its target by `validateTrashTarget`, and an unreadable folder falls back to the name rule | `main` `c5e77a50` (Mole Mac I-308 sync) | Implemented | `TestAnalyzeDeleteRefusesAnySocketInTmpAndAFolderHoldingOne` in `cmd/analyze/delete_test.go`, built with `GOOS=linux` and run on the devbox as user `mole` (2026-11-22): the four refusals fail on the previous `delete.go` and pass now, and the whole analyze package passes. The fixture's outside folder sits beside the package because `t.TempDir` is under `/tmp` on Linux |
| `mo clean` keeps `~/.aws/cli/cache`: it holds the temporary credentials of assumed roles and SSO sessions, and removing it signs the user out | `main` `8a60a52c` (Mole Mac default-tick sync) | Implemented | The `AWS CLI cache` rule is gone from `lib/clean/rules.sh`; `whitelist keys: the rule label set is pinned` in `tests/clean.bats` fails on the previous rule table and passes now, on the devbox as user `mole` (2026-11-22) |
| Kubectl discovery and HTTP caches can be rebuilt. Credential plugin entries under the same cache directory must survive cleanup. | `main` `7f5df332` (#2097) | Implemented | Both roots keep the existing `kubectl cache` whitelist label and process guards. The kubectl regression in `tests/clean.bats` failed on the old rule and passed with the two narrower roots as a non-root user on Ubuntu 26.04.1 LTS. |
| `get_display_width` classifies code points instead of guessing from the byte count: wide East Asian and emoji 2; combining, bidi and format marks 0; ZWJ, skin tone, flag and VS16 clusters 2, with the zero and wide ranges generated from `ansi.StringWidth` in the Go TUIs. Uninstall, purge and the paginated menu's search field use it. Names keep their invisible marks (no strip on this branch: Linux terminals draw U+200E with no width, unlike Terminal.app) | `main` `1733ec58` (decide 1122-22) | Implemented | The same 49-name table as `main` in `tests/uninstall.bats`, under `C` and `C.UTF-8`, fails 33 names on the previous function; on the devbox a sweep of 17,682 code points differs from `ansi.StringWidth` only on 162 conjoining Hangul jamo and halfwidth sound marks, as on `main`; shellcheck, `make build` and all 264 bats pass. Released in V0.8.0-linux. |
| Analyze refuses the head folders of the home (the XDG base directories, `~/.local`, `~/.var/app` and the xdg-user-dirs folders, localized names read from `user-dirs.dirs`) and keeps what is inside them deletable | `main` `d3d162a9`, `windows` `8e82beb5` | Implemented in source, released in V0.8.0-linux | `TestAnalyzeDeleteRefusesHeadFoldersButNotTheirContents` and `TestAnalyzeDeleteRefusesACustomXDGConfigHome` in `cmd/analyze/delete_test.go` fail 13 times on the previous code and pass now; `go test ./...`, `go vet`, `make build` and all 266 bats pass on the devbox as user `mole` (2026-11-27) |
| `mo clean` keeps the Oh My Zsh `completions` folder an open zsh autoloads from | `main` `b6b1af96` (tw93/Mole#2110) | Implemented in source (`2ac61947`), released in V0.8.0-linux | The `except:completions` selector; the new case in `tests/clean.bats` fails on the previous rule and passes now, all 266 bats on the devbox (2026-11-27) |
| `mo clean` keeps `~/.sonar/ssl` (the SonarScanner truststore and keystore) | `main` `61789ea8` (tw93/Mole#2117) | Implemented by another route | The `SonarQube cache` rule has always rooted at `$HOME/.sonar/cache` (`lib/clean/rules.sh`), so nothing changed here (checked 2026-11-27) |
| `mo clean` runs `go clean -modcache` for the Go module cache, as both other CLIs clean it | `main` `lib/clean/dev.sh` `clean_dev_go`; `windows` `Clear-GoCaches` | Implemented in source (`4481bbdb`), released in V0.8.0-linux | New `tool:go` selector: only when GOMODCACHE is the first GOPATH entry's `pkg/mod` in the home, owned by the user, reached through no link, with no mount or whitelist entry inside, `GOTOOLCHAIN=local`, skipped while `go` or `gopls` runs; a partial removal still logs; a GOMODCACHE moved elsewhere is left alone (stricter than `main`, which accepts a custom root after its own checks). The new case fails on the previous code; 268 bats, `go test ./...` and ShellCheck pass on the devbox (2026-11-27). The owner command also runs with `GOFLAGS=-modcacherw`: Go applies GOFLAGS to `go clean`, so an exported or `go env -w` saved `-fuzzcache` or `-cache` emptied a cache the rule never checked, and an empty value does not override a saved one; `go: a GOFLAGS saved with go env -w cannot widen go clean -modcache` runs the real `go` and fails with the flag unset or empty, 270 bats on the devbox (2026-11-27). Mole CLI (macOS) pins the same value in `clean_go_cache_bound`; Mole CLI (Windows) pins the same value in `Clear-GoCaches` (released in `V1.47.0-windows`) |
| rbenv download cache, the legacy `~/.composer/cache` and six Expo caches | `main` `lib/clean/dev.sh` (`~/.rbenv/cache`, `~/.composer/cache`, `~/.expo/*-cache` and `expo-go`) | Implemented in source (`4481bbdb`), released in V0.8.0-linux | Same home paths on Linux; Expo's iOS simulator cache is Mac-only and left out. Not ported: `~/.vite/cache` and `~/.grafana/cache` (no known Linux writer), SwiftPM (its Linux path differs and is unverified on a real install), podman `storage/tmp` (layout unconfirmed) |
| `mo analyze` Esc clears a multi-selection before it clears the filter, leaves Top Files or goes back | `main` `295dc1d0` (tw93/Mole#2122) | Implemented in source, released in V0.8.0-linux | Same three footers read `Esc Clear` while items are selected. `TestEscClearsSelectionBeforeLeavingTopFiles` and `TestEscClearsSelectionBeforeFilterInDirectoryView` pass on the devbox with `go test ./...` and fail on the previous `update.go` (2026-11-27) |
| `mo analyze --json` overview `total_size` counts a row once when another measured row already holds it | `main` `7b8693b7` (tw93/Mole#2137) | Implemented in source, released in V0.9.0-linux | Here the total added every insight row (Steam, Flatpak, the Hugging Face cache, Docker under `/var`) on top of Home, User Cache and `/var`. `overviewTotalSize` leaves out a row inside another measured row, except where that measurement skips it: Home leaves out `~/.cache`, and du leaves out foreign mounts, looked up under the real folder when the parent is a link. `TestOverviewJSONTotalCountsCoveredRowsOnce` and `TestOverviewJSONTotalKeepsAShareBelowALinkedHome` pass on the devbox with the whole `cmd/analyze` test binary (2026-11-28) |
| The Old Downloads (90d+) overview row never takes a whole-folder size from a cache | `main` `ae26d9da` (tw93/Mole#2128) | Implemented in source, released in V0.9.0-linux | Same reuse here: browsing Downloads or the overview prefetch stored the whole folder, and the row then showed recent files too. The row is now always measured fresh and left out of the prefetch. `TestOldDownloadsOverviewIgnoresWholeDirectoryCache` and `TestOverviewPrefetchSkipsOldDownloads` pass on the devbox with the whole `cmd/analyze` test binary and fail there with the path check stubbed out (2026-11-28). Follow-up (2026-12-02, same change on `main`): the measured 90-day size had been stored under the whole-folder key the row skips, so every return to the overview walked Downloads again; it now has its own in-memory map, which deletions inside Downloads clear (`TestOldDownloadsSizeSurvivesReturnToOverview`). |
| `mo purge --paths` names a default folder that exists and no listed folder covers | `main` `788ae17b` (tw93/Mole#2135) | Implemented in source, released in V0.9.0-linux | With a config the defaults are not scanned; each existing default no listed folder equals or contains gets one grey line ending `, not in your config` under the list (maintainer 2026-11-28). `mo purge --paths names a default folder that exists and no listed folder covers` and `mo purge --paths adds no note while the folders are found automatically` in `tests/purge.bats`, 29 of 29 on the devbox with shellcheck clean |
| `bytes_to_human` prints `1.0MB` for 999,500 B and up and `1.00GB` for 999,950,000 B and up, not `1000KB` / `1000.0MB` | `main` `b90c7fe8` | Implemented in source, released in V0.9.0-linux | The same check as `main` and as `logSizeText` here; the new case in `tests/delete.bats` fails on the previous function. |

## Analyze cache directory hints

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| A generic `CACHEDIR.TAG` alone does not mark a folder cleanable | [Mole CLI (macOS) PR #2153](https://github.com/tw93/Mole/pull/2153), checked at `8bed5509` | Implemented in Mole CLI (Linux) source (`6ba5d4d5`, #2162), released in V0.9.0-linux | `isCleanableDir` retains build-directory names and Cargo and SwiftPM tags. The backup-tag regression fails at `5727040` and passes with this change. The full Analyze package and JSON comparison passed on Debian arm64. |

## Old Downloads hardlink accounting

Mole CLI (Linux) counts visible, aged hardlinks directly in Downloads once per inode in `cmd/analyze/insights.go`. Mole CLI (macOS) has the same accounting contract. `TestOldDownloadsCountsHardlinksOnce` compares the directory listing with the overview scan used by both the TUI and JSON. [Linux verification](https://github.com/Yuxin-Qiao/Mole/actions/runs/48922422439)

For a file linked both directly in Downloads and inside an old folder, Mole CLI (Linux) keeps the loose file's size and lets GNU `du` skip its other links. `TestOldDownloadsCountsLooseAndNestedHardlinkOnce` covers the case proposed for Mole CLI (macOS) in #2797.

## Analyze viewport on terminal resize

The resize behavior in Mole CLI (macOS) #2340 is implemented in Mole CLI (Linux) in `cmd/analyze/update.go`. `TestResizeKeepsSelectedFileOnScreen` covers the directory and Top Files views. [Native Linux verification](https://github.com/Yuxin-Qiao/Mole/actions/runs/48923381044)

## Analyze directory cache identity

Mole CLI (Linux) and Mole CLI (macOS) verify the directory device and inode before reusing a saved listing. Authoritative hits also require an exact mtime match. Replacement directories are refused by the current, stale and progress-estimate readers. `TestDirectoryCacheRejectsReplacement` covers same-mtime and older replacements and the cached navigation paths. [Linux validation](https://github.com/Yuxin-Qiao/Mole/actions/runs/48926391382)

## Status Trash accounting

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| Partial Trash sizes carry the existing approximation flag | [Mole CLI (macOS) #2213](https://github.com/tw93/Mole/pull/2213), `a57d66ed` | Implemented in source (`704ff34f`, #2221), released in V0.9.0-linux | XDG Trash keeps its readable subtotal. `TestScanTrashSizeReportsIncompleteRead` failed against `185d8650` and passed with the fix as an unprivileged Linux arm64 user. |

## Pre-release audit parity (2026-12-05)

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| Analyze never caches subtrees holding shared hardlinked files (cache schema 14) | Mole CLI (macOS) `e20f61f6` (#2224) | Implemented in source, released in V0.9.0-linux | `fileSizeAttribution` + `hasSharedFiles` in `cmd/analyze/{cache,model,live_scan,scanner}.go`; `TestDirectoryJSONDeduplicatesHardlinksAcrossRepeatedScans`. |
| Directory scans count files inside folded directories in `total_files` | Mole CLI (macOS) `8394de6c` (#2331) | Implemented in source, released in V0.10.0-linux | Keep GNU du for allocated bytes and count eligible names in the same folded subtree. `TestFoldedDirectoryFileCountKeepsDUSize` covers JSON and the live scanner, including hard links and snapshot exclusions. Directory cache schema 16. |
| Flatpak/Snap app-cache sweeps keep `coursier` and `pdm` | Mole CLI (macOS) `0a15b40a` (#2234), `423ccaea` (#2237) | Implemented in source, released in V0.9.0-linux | `mole_app_cache_name_kind` keeps `coursier` and `pdm`; `tests/delete.bats`. |
| `mo purge` ignores top-level `.vite`, `.vite-temp`, `.vitest-cache` inside `node_modules` | Mole CLI (macOS) `6ed84009` (#2197) | Implemented in source, released in V0.9.0-linux | `mole_purge_node_modules_kept` in `lib/purge/scan.sh`; `tests/purge.bats`. |
| Subtle UI gray uses ANSI faint (`\033[0;2m`) and Analyze reserves trailing hint space on 90-121 col terminals | Mole CLI (macOS) `3cb437b7` (#2218), `2dc31d04` | Implemented in source, released in V0.9.0-linux | `lib/core/base.sh`, `cmd/analyze/{constants,view}.go`; `TestDirectoryViewShowsHintsOnMediumWidth`. |
| `install.sh` refuses symlinked `$DATA_HOME/appfiles` or `mole.json` before copying `appfiles.json` | Pre-release audit (Linux) | Implemented in source, released in V0.9.0-linux | `install.sh` `! -L` guards. |
| TypeScript cache waits for running Electron editors, Zed, and `tsserver`/`vtsls`; custom `CARGO_HOME` requires `registry/index`; `mo purge` skips home-root sync folders; `mole_is_protected_path` guards Chromium extension state | Mole Mac `9854d6bc9`, `d34e86182`; Mole for Windows `1c5856c6`, `a4f494af` | Implemented in source, released in V0.9.0-linux | `lib/clean/rules.sh`, `lib/purge/scan.sh`, `lib/core/delete.sh`; `tests/{clean,purge,delete}.bats`. |

## Post-0.9.0 CLI parity (2026-12-11)

| Contract | Source | Status | Verification |
| --- | --- | --- | --- |
| `mo analyze` clears multi-selection on navigation/view switch and restricts Delete/Enter to visible rows | Mole CLI (macOS) `7bb20848` (#2302) | Implemented in source (`2a6da462`, PR #2365), released in V0.10.0-linux | `cmd/analyze/update.go`; `TestGoBackClearsSelectionAndPreventsSilentChildDelete`, `TestSwitchToOverviewModeClearsSelection`, `TestLeavingLargeFilesClearsLargeMultiSelected`, `TestDeleteConfirmPrunesStaleSelectionAndRequiresVisibleTarget` (`cmd/analyze/selection_navigation_test.go`). The wrapped partial and audit-warning views (`d84167c0`) are implemented in `899e88ef`, released in V0.10.0-linux (see Analyze Trash failure feedback). |
| `mo history` reads `operations.log.1` before `operations.log` across 5 MB log rotations | Mole CLI (macOS) `5c2b5a74` (#2282) | Implemented in source (`5e6f758f`, PR #2367), released in V0.10.0-linux | `bin/history.sh`; `history reads the rows the 5 MB rotation moved to operations.log.1` and `history names an unreadable operations.log.1 instead of skipping it` in `tests/history.bats`. |
| `mo analyze --json` and `mo status --json` write a JSON object on PTYs that do not answer color queries | Mole CLI (macOS) [#2377](https://github.com/tw93/Mole/pull/2377) | Implemented in source, released in V0.10.0-linux | Both tests in `tests/tui_json_pty.bats` fail on the Bubble Tea v1 startup query and pass with v2 on Debian 12 aarch64. |
| Analyze keeps Home and `.gvfs`-filtered overview measurements separate from full directory totals | Mole CLI (macOS) PRs #2304 and #2371 | Implemented in source, released in V0.10.0-linux | `TestFilteredOverviewKeepsItsSizeAfterFullBrowse` and `TestFullHomeBrowseDoesNotUseFilteredCacheSnapshot` cover live browsing, warm directory caches, and the JSON overview on Debian 13 arm64. The #2391 candidate uses the regular User Cache directory result, keeping file counts, hardlink attribution and Top Files. `TestHomeBrowseUsesFullScanDespiteOverviewSnapshot` covers live and JSON scans. |
| The Old Downloads (90d+) row sizes a loose sparse file by its allocated blocks, not its logical length | Mole CLI (macOS) `7cf82968` (#2332) | Implemented in source (`e1a0f9fc`), released in V0.10.0-linux | `measureOldDownloads` in `cmd/analyze/insights.go` uses `getActualFileSize`; `TestOldDownloadsOverviewCountsAllocatedBytesOfSparseFiles` covers JSON and TUI measurement. |
| A failed directory scan or refresh leaves no row, filter, selection or cache entry of another listing actionable, and shows the wrapped scan failure | Mole CLI (macOS) `55aa7776` (#2329) and `bcc19c65` (#2340) | Implemented in source (`baff4dfb`), released in V0.10.0-linux | `cmd/analyze/update.go`, `view.go`; `TestFailedDirectoryScanDropsStaleRows` checks the directory and Top Files views, `TestFailedRescanInvalidatesListing` manual and post-Trash refreshes. |
| Private audit logs and rotation | Mole CLI (macOS) `3adae42c` (#2305) | Implemented in source for permissions and symlinks, released in V0.11.0-linux. Bash and Analyze create private logs and restrict older writable files. Bash rotates `operations.log` to `operations.log.1` at 5 MB. Analyze rotates its default `deletions.log` to `deletions.log.1` at the same limit. A custom `MOLE_DELETE_LOG` stays append-only. History reads only the operations logs. | `tests/history.bats` covers creation, appends and rotation. `TestAnalyzeAuditKeepsLogsPrivate` and `TestAnalyzeAuditRefusesSymlinks` cover both Analyze logs. `TestAnalyzeAuditRotatesDeletionLog` covers the boundary and replacement of the previous backup. |
| An inherited `noclobber` (`SHELLOPTS=noclobber`, or `set -C` from `BASH_ENV`) cannot make scratch rewrites fail | Mole CLI (macOS) `7ce08e5d` (`set +C` in `lib/core/base.sh` and `install.sh`) | Implemented in source, released in V0.11.0-linux: `lib/core/base.sh` and the standalone `install.sh` clear `noclobber` at startup | `tests/update.bats` checks the menu notice cache with `set -C` from `BASH_ENV` and the nightly build of all three helpers with `SHELLOPTS=noclobber`. |

## Analyze failed refreshes

The Mole CLI (macOS) fix in tw93/Mole#2340 also applies to Mole CLI (Linux). Implemented in `cmd/analyze/update.go`. `TestFailedRescanInvalidatesListing` covers manual and post-Trash refreshes in both directory views. [Linux verification](https://github.com/Yuxin-Qiao/Mole/actions/runs/48922422439)


## 2026-12-12 Status network sampling

Mole CLI (Linux) and Mole CLI (macOS) use each interface's previous counter and sample time together in `cmd/status/metrics_network.go`. `TestNetworkRatesUseEachInterfacesLastSample` distinguishes a successful poll omitting one interface, an entirely failed poll, and a counter reset. The Linux fix was released in V0.11.0-linux.

On 2026-12-19, `TestNetworkRatesAcrossLongWatchIntervals` reproduced the same expiry of consecutive samples on Linux `c8692bbc` and macOS branch `e9aa6e20`. Both fixes keep a baseline across consecutive slow polls and expire it after an interface goes missing. The Linux CLI retained the interface on the first 61-second watch tick. Windows uses a separate counter implementation without this expiry.

Mole CLI (macOS) [#2716](https://github.com/tw93/Mole/pull/2716) sets a 100 ms minimum for disk rate intervals. In Mole CLI (Linux), `cmd/status/metrics.go` timestamps each disk and network poll as it starts, preserving the existing network minimum; disk rates gained the same minimum on 2026-12-30. `TestFullCollectionTimesIOAfterCPUSample` checks that both polls are timed after the CPU sample. Released in V0.12.0-linux.

## 2026-12-12 Analyze overview snapshots

Mole CLI (Linux) implements the cross-process cache contract from Mole CLI (macOS) [#2398](https://github.com/tw93/Mole/pull/2398) in `cmd/analyze/cache.go`. `TestOverviewSnapshotAcrossProcesses` verifies that a warm reader, a writer and an invalidation all preserve another process's refresh and removal. Mole CLI (Windows) has no shared overview JSON store.

Mole CLI (Linux) also follows Mole CLI (macOS) [#2406](https://github.com/tw93/Mole/pull/2406) in taking the file lock before the in-process mutex. `TestOverviewReadWhileWriterWaitsForFileLock` checks that a reader gets the last complete snapshot while the writer waits and the new value after it finishes.

## pnpm installs in purge

Mole CLI (Linux) implements Mole CLI (macOS) [#2828](https://github.com/tw93/Mole/pull/2828) in `mole_purge_node_modules_kept`: the lockfile, workspace state and shims pnpm writes after `.modules.yaml` are not edits. It is stricter than `main` in `.bin`: only an executable script with a line that starts a program under `"$basedir` with `"$@"` counts as a shim, so other files the user put there keep the folder. `node_modules ignores the files pnpm writes after its install record (#2827)` in `tests/purge.bats` covers both sides.

## Status proxy credentials

Mole CLI (Linux) implements the credential part of Mole CLI (macOS) [#2577](https://github.com/tw93/Mole/pull/2577) in `cmd/status/metrics_network.go`. When an unescaped `%` or `[` in the password makes `url.Parse` reject a proxy variable, `mo status --json` now reports only the host, as on `main`, instead of the whole value. `TestCollectProxyFromEnvNeverLeaksCredentialsOnParseFailure` fails on the previous code. The IPv6 part of #2577 is Not applicable: it is for hosts read from `scutil --proxy`, and nothing here calls `joinHostPort`.
