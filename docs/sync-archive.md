# Product synchronization archive

Closed dated sections moved verbatim from [SYNC.md](../SYNC.md) on 2026-12-08, in their original order: every destination was released, implemented in a released tag, not applicable or an intentional difference. Do not edit rows here; to reopen one, copy it back into SYNC.md.

## 2026-10-23 System-service signal identity

Released (V1.63.0): `lib/optimize/tasks.sh` refreshes NotificationCenter through its current-user launchd service and mDNSResponder through the allowlisted label in its fixed system plist. Neither operation falls back to matching a process name. The two-CLI queue remains owned by the Windows branch record; its Optimize has no corresponding host restart. The private app-owned record tracks the app comparison separately. Old-source refusal/target tests fail as expected, all 141 targeted Optimize tests and the complete local check/test workflows pass. The public V1.63.0 source and isolated script update were verified on 2026-10-24; no live system-service restart was performed.

Follow-up on 2026-11-05 (#1867): when macOS 27 refuses the launchd signal, Mole CLI (macOS) retries once as the `_mdnsresponder` account with `killall -u _mdnsresponder`. Mole Mac, Mole for Windows and Mole CLI (Windows) have no DNS cache refresh: Not applicable.

## 2026-10-25 Existing CLI capability follow-up

Frozen sources: Mole CLI (macOS) `ba96efe8` on `main`, Mole CLI (Windows) `973c6e1d` on `windows`; both matched their tracking refs after fetch. App-owned comparisons retain their private source and test receipts. This batch changes existing cleanup, uninstall, optimization and status behavior, with no new command, flag, setting or background service. The two-CLI queue remains owned by the Windows branch record. Implementation commits are `797a484c` (uninstall) and `52c5a7fa` (cleanup/purge). `scripts/test.sh` reports all tests passed, `scripts/check.sh --no-format` passes, and the Go tests and `make build` pass.

Clean uses one reclaim estimate for ordinary and bulk candidates: allocated file blocks, internal hardlinks once, and APFS private bytes for uncompressed files where available. Sparse logical lengths, external hardlinks and fully shared clone blocks no longer inflate that estimate. Symlinks are not followed; directory metadata is excluded, compressed/unsupported private-size probes fall back to allocated bytes, and separate candidates do not claim each other's hardlinks. Real file fixtures in `tests/file_ops_size.bats` cover the boundaries. This does not change Analyze's separate occupancy semantics or establish actual filesystem free-space gains after a Trash move.

Named Application Support cache rows now reuse the process guard before sizing and at each sink. Purge keeps its seven-day activity threshold but requires a manifest, matching lockfile and installation record, retains dependency files newer than that record and live/unknown projects, and resolves Git without invoking an unconfigured Apple developer-tool shim. Game-library rows remain selectable in uninstall but do not start selected with `--with-data`.

Analyze retains its existing explorer, live scans and safe deletion. GUI growth history, treemaps and MFT scanning are Intentional differences in this batch: the CLI cache is a bounded navigation cache, and changing hardlink/clone attribution between walks is not proof of growth. A future history feature needs a separately specified baseline and stable attribution contract. Status stays a compact read-only dashboard; no extra sensors, daemon or app control surface is added. Source changes and local regression tests are not a released package or destructive third-party app acceptance.

Source follow-up verified before push on 2026-10-25: `9c33da94` repeats named/shared cache owner guards at the final removal boundary while preserving original path identity and outer exclusions, and checks purge activity before the final node-project protection probe. `fda12f48` isolates Bats and the test runner’s module-loading/install probes in runner-owned temp trees, normalizes the runner root physically and clears inherited temp memo values; it does not change production temp cleanup or remove existing temp residue. `e53abe03` stops inferring Healthy from low battery cycles when capacity is unknown, preserving known cycle warnings and separately reported system health. The complete `scripts/test.sh` finished with exit 0 and its own All tests passed summary; format/no-format checks and `make build` passed. Old-source regressions failed before the fixes. These are source/test receipts, not a released package or destructive app acceptance. The Windows owner records its parallel source follow-up (`87f26494`, `ebc7e23a`, `c0945edc`) separately.

## 2026-10-28 Simulator per-device data

Implemented in source (Mole CLI (macOS), frozen at `d438a87c` on `main`): `clean_xcode_tools` now also removes, by whole directory, a shut-down simulator's MobileAsset downloads, unified-log stores, `Library/Caches` and the lock-screen poster store, matching Mole Mac's existing per-device cleanup. Before this, the CLI took only `data/tmp` inside a device, so a Mac holding 26 idle simulators kept tens of gigabytes Mole Mac would list. A leaf is listed only when non-empty, on a device whose `device.plist` reads shut down, with no link between the device folder and the leaf; the whole batch still waits while any simulator tool or booted device is active, and each leaf rereads its device before removal. Old-source runs of the two new tests fail; local check and test receipts are in the commit. Mole CLI (Windows) and Mole for Windows: Not applicable (no iOS simulators). Released in V1.66.0 (2026-10-30): the seven release assets passed checksum and attestation checks against `1a31e13c`, and a script install of V1.65.0 self-updated to 1.66.0; Homebrew core is pending upstream merge of Homebrew/homebrew-core#322217.

Source-only safety follow-up on 2026-10-30 (`f8950db2`): simulator metadata is read as one complete XML snapshot, failed reads retain the device and signals cancel before later devices. The complete local macOS suite passes. This repair is not included in the V1.66.0 receipt above.

## 2026-10-29 JavaScript and Python tool caches

Implemented in source (Mole CLI (macOS), `main`): `clean_dev_npm` keeps `~/.npm/_npx` in the default and custom npm caches because running npx commands load packages from it (#1870, `f954e2fd`); `~/Library/Caches/pnpm/dlx*` is hard-safety whitelisted while pnpm metadata is still cleaned by name (`c32c7274`); a failed or timed-out `bun pm cache rm` keeps the cache, and when uv or bun itself is unusable its default cache is removed directly only after a process probe confirms no `uv`/`uvx` or `bun` runs (`cf2482c5`). Old-source runs of the new tests fail; local receipts are in the commits. Released in V1.66.0 (2026-10-30): the seven release assets passed checksum and attestation checks against `1a31e13c`, and a script install of V1.65.0 self-updated to 1.66.0; Homebrew core is pending upstream merge of Homebrew/homebrew-core#322217.

- Mole Mac: it already guards running npx packages at its own sink; the private app-owned record owns the detailed comparison.
- Mole CLI (Windows): npx, pnpm dlx and uv are Not applicable, because `lib/clean/dev.ps1:Clear-NpmCache` only runs `npm cache clean --force` (which leaves `_npx`) and `pnpm store prune`, and there is no uv cleanup. Bun is Implemented in source (`3d2db78f`), released in V1.40.0-windows: `Clear-NpmCache` uses Bun's confirmed root and owner command, checks `bun.exe`/`bunx.exe` before mutation, and retains failed or unknown targets. Direct removal of the default cache is limited to an unavailable/unusable Bun with a confirmed idle owner. The existing [CLI-SYNC-17](https://github.com/tw93/Mole/blob/windows/SYNC.md) owns verification and delivery.

## 2026-11-01 Yarn Berry dependency retention

Source-only repair of `21d44166` (included in V1.67.0): `clean_dev_npm` no longer automatically removes `~/.yarn/berry/cache`, whose archives Plug'n'Play projects load as installed dependencies. The existing clean-only shared protection also retains the root and descendants with default or custom whitelist files. Yarn Classic remains eligible, explicit uninstall keeps its separate reviewed-data policy, and saved Berry whitelist patterns remain custom entries after its unused menu row is removed. Producer and real-sink regressions fail on the old code; this is not a package release.

Mole CLI (macOS): Implemented in source (`e59e7d60`), released in V1.68.0. Mole CLI (Windows): Implemented in source, owned by the [Windows branch synchronization record](https://github.com/tw93/Mole/blob/windows/SYNC.md); its platform-specific dependency roots are protected at the shared clean sink. Mole for Windows: Implemented by its existing review-only boundary. Mole Mac: Implemented by its existing review-only dependency boundary, verified against the current consumer. No private catalog or app implementation is transferred to this public record.

## 2026-10-31 Mole CLI (macOS) clean output and temp-root listing

Source: Mole CLI (macOS) `main` (this entry's commits). `prune_stale_mole_tmpdir_leftovers` now lists the Darwin temp root once, as one tagged `find` whose names never return to a command line, and leaves `mole.prune-stamp` there after a complete pass so the next listing waits a day (`mo --version` 1.89s to 0.15s on a root of 126,196 entries). The candidate rules are unchanged. The clean output changes (owner-command rows count measured bytes, 0B rows hidden, review rows link their label and state one fact, two-line summary) are CLI presentation only. Released in V1.67.0 (2026-10-31): the seven release assets passed checksum and attestation checks against `1e8b53e1`, and a script install of V1.66.0 self-updated to 1.67.0; Homebrew core is pending upstream merge of Homebrew/homebrew-core#322465.

- Not applicable (checked 2026-10-31 against Mole Mac `main`): `TemporaryRootLeftoverPolicy` holds the same candidate contract (`.claude/rules/core.md`), but Mole Mac lists the root only inside a Clean scan the user started (`CacheScanner.temporaryRootLeftoverItems`, async under `metadataWalkTimeout`), not at every launch, so it never paid the per-command cost the stamp removes; a once-a-day stamp there would hide leftovers from a scan the user asked for. The stamp name matches neither candidate pattern, so the current Mole Mac policy leaves it alone.
- Not applicable: the clean row wording and summary box; Mole Mac renders its own UI.

## 2026-11-01 Release highlights after `mo update`

Released (V1.68.0; Mole CLI (macOS), `main`): a successful stable `mo update`, through the installer or Homebrew, prints up to four changelog titles of the installed version from its GitHub release and the release link; nightly installs, non-terminal output and failed lookups print nothing, and the update's exit status is unchanged (`lib/core/common.sh` `mole_print_release_highlights`, `tests/update.bats`). Released in V1.68.0.

- Mole Mac: Not applicable. Sparkle shows each version's notes before installing and the in-app What's New card lists them after.
- Mole CLI (Windows): Implemented in source (`884eedc0`), released in V1.41.0-windows: after a pull that changes `VERSION`, `mo update` prints the published `V<version>-windows` release's changelog titles and link.

## 2026-11-04 Byte sizes that round up to the next unit

Released (V1.69.0; Mole CLI (macOS), `main`, `2335f055`, tw93/Mole#1914): `units.BytesSI` picked the unit before rounding to one decimal, so `mo analyze` printed 999,999 B as "1000.0 kB" where Finder shows 1 MB; a value that rounds to 1000.0 now moves up one unit (`internal/units/bytes.go`, `TestBytesSI`). Released in V1.69.0.

- Mole Mac: Not applicable. Sizes go through Foundation's `ByteCountFormatter`, which picks the unit after rounding.
- Mole CLI (Windows): Implemented (`f07253a7`).
- Mole for Windows: Implemented (`912e4c50`).

## 2026-11-04 APFS snapshots from other backup apps

Released (V1.69.0; Mole CLI (macOS), `main`, `a08c6885`, tw93/Mole#1916): Synology Active Backup, Carbon Copy Cloner and similar tools leave APFS snapshots on the data volume that pin deleted files like Time Machine ones, and Mole counted only `com.apple.TimeMachine.<date>` names and probed only with Time Machine configured. `mo clean` now prints a read-only `APFS snapshots` row (count plus owner prefix) from `tmutil listlocalsnapshots /` whether or not Time Machine is set up, through `mole_local_snapshot_rows` in `lib/clean/snapshots.sh`; `mo analyze` counts the same names. Apple's other `com.apple.*` snapshots stay out, and nothing is sized or deleted. Released in V1.69.0.

- Mole Mac: Implemented (`11ad35c68`). One read-only row names the owners, with no size and no delete; `PurgeableSpaceManager.snapshotCount` and `tmutil deletelocalsnapshots /` stay Time Machine's alone.
- Mole CLI (Windows): Not applicable. Windows has no APFS snapshots; Volume Shadow Copies are a different mechanism and are not in scope.
- Mole for Windows: Not applicable, for the same reason.

## 2026-11-05 Caches/Google left to its own rows

Source: a 2026-10-28 support bundle from a Mac with only Mole CLI (macOS) 1.64.0: `~/Library/Caches/Google` failed on seven clean runs while Chrome and Google Drive ran. The generic "User app cache" sweep took the whole folder, Chrome's live HTTP cache included, past the Chrome row that waits for Chrome to quit.

Implemented in source (Mole CLI (macOS), `main`, `d2341ba9`, shipped in `V1.70.0`): the sweep skips `Caches/Google`; `clean_browsers` cleans `Caches/Google/Chrome` after Chrome quits and Android Studio keeps its own row. Locked by `clean_user_essentials leaves Caches/Google to the Chrome and Android Studio rows`, red on the old code.

- Mole Mac: Already implemented (`coveredCachePrefixes` lists `Google`, so the generic scan never offers the folder).
- Mole CLI (Windows): Not applicable (macOS path).
- Mole for Windows: Not applicable (macOS path).

## 2026-11-05 Stored timestamps in the future

Source: Mole Mac fixed a freshness window that read a stamp from the future (the system clock was set back) as fresh, so a stale answer lasted until the clock caught up. The rule is `0 <= age < window`: a negative age reads as expired.

Released (V1.70.0; Mole CLI (macOS), `main`, `1493ee17`): the temp-root prune stamp (`prune_stale_mole_tmpdir_leftovers` used `find -mmin -N`, which matches a future mtime, so the daily pass was skipped), the Homebrew cleanup throttle (`brew_cleanup_ran_recently`), the pkgutil receipt cache (`lib/core/pkg_receipts.sh`), the uninstall metadata refresh TTL (the awk in `bin/uninstall.sh:_scan_finalize_index`) and the Analyze overview and scan caches (`cmd/analyze/cache.go`, through `stampWithin`) now treat a negative age as expired. Already guarded and unchanged: `check_for_updates` (`now >= checked`), the installed-apps cache in `lib/clean/apps.sh` (`age -ge 0`), the Status collector timers (in-process `time.Now()` values carry a monotonic reading). Age checks that decide whether to delete or list an old item keep a future-dated one, the safe direction, and are unchanged; so is the uninstall metadata lock, because stealing a live lock after a small clock step back is worse than waiting out its four-second retry. Bats cases in `tests/user_file_ops.bats`, `tests/clean_system_maintenance.bats` and `tests/uninstall_scan_bash32.bats` and Go cases in `cmd/analyze/cache_clock_test.go` fail on the previous code. Released in V1.70.0.

- Mole Mac: Implemented there first (2026-11-05).
- Mole CLI (Windows): Implemented in source for the installed-app inventory cache (`SYNC.md` on `windows`); its update-notice state was already guarded.
- Mole for Windows: Implemented there in the same pass (2026-11-05), through one shared window helper and a source gate.

## 2026-11-06 T3 Code worktrees and preview caches

Source: contributor PRs #1924 and #1925. T3 Code keeps agent checkouts in `~/.t3/worktrees` and a Chromium profile per preview browser under `~/Library/Application Support/t3code-v2` (`T3 Code (Alpha)` is the profile older builds left behind); both names match the T3 Code source (`resolveUserDataPath`, `PREVIEW_PARTITION_PREFIX`).

Implemented in source (Mole CLI (macOS), `main`, shipped in `V1.70.0`): `433fde60` adds `~/.t3/worktrees` to `MOLE_PURGE_DEFAULT_SEARCH_PATHS`, so `mo purge`, the `mo clean` project-cache sweep and the report-only "AI agent worktrees" row reach it; the worktrees themselves and the rest of `~/.t3` stay out. `b0dc6fef` adds `clean_t3code_desktop_caches`, which takes only `Cache` and `Code Cache` under `Partitions/t3code-preview-*` of those two profiles while no T3 Code app runs. Verified 2026-11-06 on the test Mac with T3 Code 0.1.7: running, a real-mode call removed nothing; quit, it removed the two leaves' contents, every other profile file hashed the same, and the app rebuilt them on relaunch; a real `git worktree` under `~/.t3/worktrees` lost only its ignored, week-old `target/` to `mo purge`, its tracked files stayed, and `mo clean` showed the 1.15GB report row.

- Mole Mac: Implemented in source (2026-11-06): project artifacts inside `~/.t3/worktrees` and the same two preview cache leaves, withheld while T3 Code runs. The app-owned record owns the comparison.
- Mole CLI (Windows): Implemented for the preview caches (`6088c9e3`, read in a VM on 2026-11-07). `.t3\worktrees` is not a `mo purge` root.
- Mole for Windows: Implemented for the preview caches (`4f2dddb9`). It has no project artifact surface, so the worktrees are Not applicable.

## 2026-11-06 Docker on a local engine only, and running Electron caches

Source: issue #1922 and a Docker Desktop 4.98 run on the test Mac. Every Docker query in Mole CLI (macOS) now reads the endpoint first (`mole_docker_endpoint_is_local`, `docker context inspect`, which never dials the engine) and skips a remote or unknown one; `mo clean` prunes BuildKit cache unused for 7 days and dangling images through Docker itself, only on a local engine that already answers; the Large files row drops types and reclaimable figures under 1MB. Separately, the generic Application Support sweep cleared Code Cache and GPUCache of running Electron apps (Docker Desktop, VS Code, T3 Code); it now skips a folder whose `SingletonLock` names a live pid.

Implemented in source (Mole CLI (macOS), `main`, shipped in `V1.70.0`): `4075102a` (Docker, I-38) and `8abe329d` (Application Support, I-39). Verified 2026-11-06 on the test Mac: stopped engine, no prune row and the 1.62GB Docker Desktop data row; running engine, the prune row and the shortened storage row, and Application Support down from 27.3MB to 16.2MB as Docker Desktop's caches stayed; `remote-tcp` and `remote-ssh` contexts, no engine query, the local data row, 17s instead of 25s.

- Mole Mac: Not applicable for the endpoint gate and the daemon prune, since it never runs `docker` and a CLI owner command does not transfer by itself. Implemented in source (2026-11-06) for the running-app check: folders named `Code`, `Docker Desktop` and `t3code-v2` already answered to their running apps, and an Application Support folder that matches no running app is now held while the process its `SingletonLock` names is alive. The app-owned record owns the comparison.
- Mole CLI (Windows): Not applicable. It never runs `docker`: `Clear-DockerCaches` keeps the build cache, and the running-app check is `Clear-MoleAppCache`'s named owners.
- Mole for Windows: Not applicable. It never runs `docker`; its one Docker row is Docker Desktop's log folder, and every cache rule names its owner process.

## 2026-11-08 Purge configuration that cannot be read

Source: PR #1947. `mo purge` stops with a cause and a next action when `purge_paths` exists but cannot be read, is a broken link or link loop, or is a directory, instead of treating it as missing and replacing the user's scope with discovered roots.

Released (Mole CLI (macOS), `V1.70.0`): `ae5a6eb5` and `57f2f633`, merged in `7efe3e40`; `402ef6f5` keeps the shell error out of `mo clean`.

- Mole CLI (Windows): Released in `V1.43.0-windows`, recorded in its `SYNC.md`. It never rewrote the file; it silently scanned the default paths.
- Mole CLI (Linux): Implemented before this entry and Released in `V0.5.0-linux`. `lib/purge/scan.sh` already returns a refusal for an unreadable file.
- Mole Mac: Not applicable. It has no purge paths file.
- Mole for Windows: Not applicable. It has no purge paths file.

## 2026-11-09 Orphan data age reads the files inside

Source: Mole CLI (macOS) `is_bundle_orphaned` and `orphan_cleanup_candidate_still_eligible`. Orphaned caches, logs and saved state now need every entry inside to be past the 30-day age, at discovery and at the final sink, not only the directory. The 30-day value itself did not change.

- Mole Mac: Intentional difference. Its orphan rows have their own scanner and quiet period, start unchecked and go to the Trash.
- Mole for Windows, Mole CLI (Windows): Not applicable. Neither has this directory-age check.

## 2026-11-09 Claude VM leftover evidence

Source: Mole CLI (macOS) `is_claude_vm_bundle_orphaned` and `clean_orphaned_app_data`. The orphan check now accepts only a `*.bundle` directly under `Application Support/Claude/vm_bundles`, and its 7-day age walks every entry inside the bundle, at discovery and at the final sink, not only the directory.

- Mole Mac: Not applicable. It protects `vm_bundles` and does not offer this row, on purpose.
- Mole for Windows, Mole CLI (Windows): Not applicable. Neither checkout's code has this cleanup.

## 2026-11-07 Purge editor commands

Source: PR #1940. `mo purge --paths` now runs an `EDITOR` that holds arguments, such as `code --wait`, and returns the editor's failure instead of reporting success.

Implemented in source (Mole CLI (macOS), `main`): `4917abd1`, merged in `2cc4f227`, released in V1.70.0.

- Mole CLI (Windows): Not applicable. `bin/purge.ps1` opens `notepad.exe` directly and never reads `EDITOR`.
- Mole Mac: Not applicable. It has no purge paths editor and never reads `EDITOR`.
- Mole for Windows: Not applicable. It has no purge paths editor and never reads `EDITOR`.

## 2026-11-09 Buzz models in the user cache sweep

Source: a 2026-11-09 review of model stores under `~/Library/Caches`. Buzz keeps downloaded Whisper models in platformdirs' cache folder, `~/Library/Caches/Buzz/models` on macOS (its FAQ names the folder; `BUZZ_MODEL_ROOT` overrides it), next to the plugins the user installed and their presentation CSS. The generic "User app cache" sweep removed the whole folder, the same shape as the llama.cpp store (`3b0f94df`).

Implemented in source (Mole CLI (macOS), `67975fdc`, #1950), released in V1.71.0: `~/Library/Caches/Buzz` joins `SAFETY_WHITELIST_PATTERNS`, so it holds under a custom whitelist too. Locked by `the user cache sweep keeps Buzz models and plugins even with a custom whitelist`, red on the old code.

- Mole CLI (Windows): Not applicable. No generic `%LOCALAPPDATA%` sweep reaches Buzz's cache folder.
- Mole CLI (Linux): Not applicable. Clean removes only allowlisted caches; an unknown `~/.cache` folder is listed, never selected.
- Mole Mac: Implemented, `6c379a32c`: both block lists, the shape of llama.cpp.
- Mole for Windows: Not applicable. Clean lists catalog rules and enumerates no `%LOCALAPPDATA%` folders; no Buzz or Puppeteer row exists.

## 2026-11-09 Puppeteer browser installs

Source: the same 2026-11-09 review. Puppeteer installs the browser it launches into `~/.cache/puppeteer` and runs it from there; `clean_browsers` removed it as "Puppeteer browser cache" since `5a8d7666` (V1.23.2), the shape of ms-playwright, Camoufox and Cypress (#1400, #1941, #1945).

Implemented in source (Mole CLI (macOS), `4cd5be26`), released in V1.71.0: the row is gone and `should_protect_path` keeps the folder and its children. Locked by `should_protect_path applies high-risk cleanup denylist` and `clean_browsers calls expected cache paths`, both red on the old code.

- Mole CLI (Linux): Same rule in `lib/clean/rules.sh` (`Puppeteer browsers`); removed by #1949 on `linux`.
- Mole CLI (Windows): Not applicable. It has no Puppeteer row.
- Mole Mac: Implemented. Its path guard and whitelist already keep `~/.cache/puppeteer`.
- Mole for Windows: Not applicable. No Puppeteer row exists in its catalog.

## 2026-11-09 Clean write refusal and protected containers

| Change | Destinations | Evidence and next check |
| --- | --- | --- |
| `mo clean` stops with a refusal when every folder it checks refuses a write, instead of ending on "Cleanup complete" with nothing removed; any other failure carries on, above all a full disk | Implemented (Mole CLI (macOS), `bab30aa8`); Implemented (Mole CLI (Windows), `3cd63f92`, with its previews fixed in `16eaba98`); Not applicable (Mole Mac, Mole for Windows: desktop apps with their own failure rows) | `tests/clean_core.bats`, incident I-53. |
| An uninstall keeps a `Containers/<id>` or `Group Containers/<id>` folder holding an entry System Integrity Protection guards, so it never reaches the Trash, where it would fail every Empty Trash; asked only with Full Disk Access and only of the container's own folder | Implemented (Mole CLI (macOS), `f316ef8a`); Implemented (Mole Mac record); Not applicable (Mole for Windows, Mole CLI (Windows): no sandbox containers) | `tests/uninstall_remove_file_list.bats`, real probes of `/System/Library/Sandbox` and an ordinary tree. |

## 2026-11-12 Analyze head folders and CloudStorage

| Change | Destinations | Evidence and next check |
| --- | --- | --- |
| `mo analyze` refuses to move `~/Library`, Documents, Desktop, Downloads, Pictures, Movies, Music and every direct child of `~/Library` or `/Library`, compared by case and file identity; what is inside stays deletable | Implemented (Mole CLI (macOS), `d3d162a9`); Implemented (Mole Mac: the source rule); Implemented (Mole CLI (Windows) and Mole for Windows: the same rule on Windows folders) | `TestAnalyzeDeleteRefusesHeadFoldersButNotTheirContents`, failing on the previous code; an independent review probed slashes, case, the Data firmlink, a linked Library and an empty HOME. |
| The overview skips `~/Library/CloudStorage` like `Mobile Documents`, and the overview cache schema moves to 11 | Implemented (Mole CLI (macOS), `d3d162a9`); Implemented (Mole Mac: the source); Not applicable (Mole CLI (Windows), Mole for Windows: they read the recall attributes) | `TestOverviewSkipsCloudOnlyFolderRoots`. Drilling into `~/Library` still walks CloudStorage, as it walks Mobile Documents. |

## 2026-11-12 Rounded rates and counts

| Change | Destinations | Evidence and next check |
| --- | --- | --- |
| `mo status` picks the precision of a network or disk rate from the rounded value, so 0.996 and 9.97 MB/s read `1.0 MB/s` and `10 MB/s`, not `1.00` and `10.0` (#1981) | Implemented (Mole CLI (macOS), `397ee6ef`); Implemented (Mole CLI (Windows), `cfab29df`, CLI-SYNC-22); Implemented (Mole CLI (Linux), `0cd36a36`); Not applicable (Mole Mac and Mole for Windows: `NetworkMetrics.staysBelowNextUnit` and `StatusFormat.NetworkRate` already round first) | `TestFormatRate`, `TestFormatRateCompact` on each CLI. |
| `mo analyze` shows 999,950 items and up as `1.0M`, not `1000.0k` (#1976) | Implemented (Mole CLI (macOS), `6a688120`); Implemented (Mole CLI (Windows), `cfab29df`, CLI-SYNC-22); Implemented (Mole CLI (Linux): it already stepped up); Not applicable (Mole Mac and Mole for Windows: no item-count label of this form) | `TestFormatNumber`. |

## 2026-11-12 Colima VM data in Large files

| Change | Destinations | Evidence and next check |
| --- | --- | --- |
| `mo clean`'s Large files review reports `~/.colima/_lima` as "Colima VM data" beside the Lima row, report-only like it (#1970) | Implemented (Mole CLI (macOS), `5066e7fd`); Implemented (Mole Mac: `SystemDataCatalog` already names Colima's embedded Lima); Not applicable (Mole CLI (Windows), Mole CLI (Linux): no Large files review; Mole for Windows: no Colima on Windows) | `large files measures each row once, at most four at a time, and prints them in order`, `large files queues every fixed review row for early measurement`, both red without the row. Orphaned Lima data disks stay a separate design. |

## 2026-11-12 Analyze stops at mount points

| Change | Destinations | Evidence and next check |
| --- | --- | --- |
| `mo analyze` no longer descends into a volume mounted below the scanned path, like `du -x`: the mount point stays a browsable 0-byte row and opening it scans that volume (#1979, #1980) | Implemented (Mole CLI (macOS), `f8c2fd3b`); Implemented (Mole Mac: Analyze's size walk never crosses `st_dev`, `analyze.md`); Not applicable (Mole CLI (Windows): `isLinkEntry` lists name-surrogate reparse points, volume mount folders included, without following them; Mole for Windows: `FileIdExtdDirectoryInfo` reads the same reparse points as links; Mole CLI (Linux): outside this model) | `TestScanPathConcurrentStopsAtMountPoints`, `TestLiveScanStopsAtMountPoints`, `TestFinishLiveScanKeepsMountRows`, `TestSpotlightLargeFilesStopAtMountPoints` and siblings. On macOS 26.7 `/Users`, `/Applications` and `/System/Library` share the root's `st_dev`, so `mo analyze /` keeps them. |

## 2026-11-12 Sandbox cache listing is bounded

| Change | Destinations | Evidence and next check |
| --- | --- | --- |
| `mo clean` lists each sandbox container's caches through `find` under the real timeout wrapper and the section deadline; a listing that fails or times out drops its partial candidates and the scan moves on, and the container sweeps take their own section budget (#1973, #1974) | Implemented (Mole CLI (macOS), `2dd073d2`); Not applicable (Mole Mac: `sandboxedAppCachePairs` reads each container's `Caches` with one in-process `contentsOfDirectory`, only with Full Disk Access, with no glob or per-entry probe, and sizes run under the bounded size probes; Mole CLI (Windows), Mole for Windows: no sandbox containers, only named `Packages` paths; Mole CLI (Linux): outside this model) | `failed container enumerations discard partial candidates and continue (#1973)`, `a blocked container listing is stopped by the real timeout wrapper (#1973)`, full CI on the PR head. |

## 2026-11-12 Analyze keeps every Spotlight result

| Change | Destinations | Evidence and next check |
| --- | --- | --- |
| `mo analyze`'s Spotlight large-file query kept only its last result line, since `strings.Lines` left the newline on each path; every line is now trimmed, so Spotlight's list can replace the walk's when it finds more (#1986) | Implemented (Mole CLI (macOS), `5487a011`); Not applicable (Mole Mac: `LargestFilesFinder` splits `mdfind` output on newlines, which drops them; Mole CLI (Windows), Mole for Windows: no Spotlight; Mole CLI (Linux): outside this model) | `TestSpotlightKeepsEveryOutputLine`, red on the old loop; `TestSpotlightLargeFilesStopAtMountPoints` now sends both candidates through one query. |

## 2026-11-12 CloudStorage project caches past provider temp folders

| Change | Destinations | Evidence and next check |
| --- | --- | --- |
| `mo clean`'s project-cache scan prunes `.tmp` folders, so an unreadable Google Drive `.tmp` no longer makes BSD `find` exit 1 and discard every match from `~/Library/CloudStorage`; other traversal errors still discard the root (#1988, #1990) | Implemented (Mole CLI (macOS), `601471d7`); Not applicable (Mole Mac: `enumerateProjectArtifacts` lists each directory with `contentsOfDirectory` and skips an unreadable one, so one blocked folder never drops the root; Mole CLI (Windows), Mole for Windows: no CloudStorage project-cache scan; Mole CLI (Linux): outside this model) | `scan_project_cache_root prunes provider temp folders but keeps readable CloudStorage projects (#1988)` and `scan_project_cache_root still discards results for other unreadable CloudStorage folders (#1988)`, on real BSD `find` with a mode-000 folder, plus full CI on the PR head. |

## 2026-11-14 Nightly commit lookup on large responses

Source-only fix for Mole CLI (macOS), `fc4316b0`: `get_latest_commit_from_github` parses the complete commit JSON with `plutil`, so an early-closing pipe cannot discard the top-level SHA when the response includes many file objects. API-only and explicit lookups pass the new 300-file regression without using the Git fallback. The complete local runner passes in a fresh shared worktree; this is not a package release.

| Product | Status | Current consumer |
| --- | --- | --- |
| Mole CLI (macOS) | Implemented in source (`fc4316b0`), released in V1.73.0 | `lib/manage/update.sh:get_latest_commit_from_github`, `tests/update.bats` (`nightly commit lookup keeps the SHA from a large GitHub response`). |
| Mole CLI (Linux) | Intentional difference | `install.sh:latest_commit` at `d68d06b0` requests `application/vnd.github.sha` and validates the raw SHA; it has no JSON file-list pipeline to repair. Source reviewed, not a Linux runtime test. |
| Mole CLI (Windows) | Not applicable | `bin/update.ps1` at `2c6e8e99` updates source with Git; its stable update metadata in `lib/core/update_check.ps1` uses `Invoke-RestMethod`, not this Nightly commit parser. Source reviewed, not a Windows runtime test. |

## 2026-11-19 Clean reports its state through OSC 7501

Source: Mole CLI (macOS), `5bf0d49f` (#2041, a contributor PR, with #2040). `mo clean` writes `ESC ] 7501 ; state=<working|blocked|done|idle|error> : app=mole ST` to stderr only while stderr is a terminal (`lib/core/ui.sh:mole_report_program_status`): working at start, blocked while the sudo and Full Disk Access prompts wait, done on success, idle on Esc, Ctrl-C or SIGTERM, error on any other exit, once per run behind the existing `CLEANUP_DONE` guard. Terminals that do not know the sequence ignore it. CI on the merged head passed every job; locally the new PTY test passed and `tests/dev_extended.bats` failed only where `main` already fails on this Mac's Xcode state. This is a source change, not a verified package release.

| Product | Status | Consumer and evidence |
| --- | --- | --- |
| Mole CLI (macOS) | Implemented in source (`5bf0d49f`), released in V1.74.0 | `bin/clean.sh` (`main`, `cleanup`, `prompt_for_system_clean`), `lib/clean/caches.sh:check_tcc_permissions`, `lib/clean/dev.sh:_xcode_ensure_sudo_session`; `tests/clean_program_status_pty.py` through `tests/clean_core.bats`. |
| Mole CLI (Windows) | Not applicable for now | No generally available Windows terminal reads OSC 7501 (Windows Terminal and conhost `OscActionCodes`, WezTerm's OSC parser); recorded with sources in the `windows` branch `SYNC.md`. Reopen when a shipping Windows terminal reads it. |
| Mole CLI (Linux) | Not applicable | Outside the four-product model; the `linux` branch follows only the two CLIs' safety and correctness fixes, and this is neither. |
| Mole Mac | Not applicable | A GUI app with no terminal to report to. |
| Mole for Windows | Not applicable | A GUI app with no terminal to report to. |

2026-11-22 follow-up (#2072, maintainer chose menu idle and command working): the main menu reports `idle` once when it starts waiting and `clear` when it is left by Q, Ctrl-C, help or version; its update and Touch ID entries report `working`; and `run_mole_command` reports `working` once stdin, stdout and stderr are terminals and no JSON, watch, help, version or list flag sent it to a plain `exec`, so every interactive command names Mole for its whole run. A terminal drops a `working` record when the process exits, so commands send no clear; `mo clean` keeps its finer states. Locked by `main menu and interactive commands report Mole through OSC 7501 (#2072)` in `tests/cli.bats` (`tests/program_status_pty.py`), red on the previous router. The rows above still hold for the other products.

## 2026-11-21 Owner-command log rows and HOME shown as ~

Source: Mole CLI (macOS). `760a523b` (#2058, closes #2056) appends a `REMOVED ... (owner command)` row after each successful real `gh`, `go clean`, `xcrun simctl delete unavailable`, `tart prune` and `brew cleanup`, as `clean_tool_cache` and Docker prune already did, and nothing in a dry run. `7ea26eac` (#2059) shows HOME as `~` only at a path boundary through `mole_tilde_path`, in every command, with a source gate against the string-prefix form.

| Product | Status | Consumer and evidence |
| --- | --- | --- |
| Mole CLI (macOS) | Implemented in source (`760a523b`, `7ea26eac`), released in V1.74.0 | `lib/clean/dev.sh`, `lib/clean/user.sh:clean_tart_caches`, `lib/clean/brew.sh`; `lib/core/base.sh:mole_tilde_path` and its callers. |
| Mole CLI (Linux) | Implemented | Source reading on 2026-11-21: every owner command already logs (`bin/clean.sh`: uv cache prune, flatpak uninstall --unused, paccache, journalctl vacuum, apt-get autoclean), and `lib/core/base.sh:mole_display_path` already compares at the `$HOME/` boundary; `35b95573` adds the empty and trailing-slash HOME guard that `mole_tilde_path` gained, with its case in `tests/delete.bats` (devbox, 263 of 263). |
| Mole CLI (Windows) | Implemented | `lib/clean/dev.ps1:Invoke-MoleOwnerCacheCleanup` writes an `OWNER` row after each successful owner command; the other `Invoke-MoleOwnerProcess` calls only read a path or a version. `bin/purge.ps1` shows `~` only for the profile folder itself or a path below `$env:USERPROFILE\`. |
| Mole Mac | Not applicable | Homebrew old versions come from `brew cleanup --dry-run` and the app removes them itself through its own operations log; it runs none of these owner commands to delete. HOME display is the app's own UI. |
| Mole for Windows | Not applicable | A GUI app; its comparison runs through Mole CLI (Windows) and Mole Mac. |

## 2026-11-21 Analyze oplog size step-up (#2036)

Source: Mole CLI (macOS) `c4a99749` (#2036, Incident I-85). `cmd/analyze/oplog.go:logSizeText` steps `999,999` bytes up to `1.0MB` and `999,950,000` bytes up to `1.00GB`, matching `bytes_to_human`.

| Product | Status | Consumer and evidence |
| --- | --- | --- |
| Mole CLI (macOS) | Implemented in source (`c4a99749`), released in V1.74.0 | `cmd/analyze/oplog.go:logSizeText`, `TestLogSizeTextMatchesShellBytesToHuman`. |
| Mole CLI (Linux) | Implemented in source (`0aded965`), released in V0.7.1-linux | `cmd/analyze/oplog.go:logSizeText` and `TestLogSizeTextMatchesShellBytesToHuman` on `linux`, synced to match `main`. |
| Mole CLI (Windows) | Not applicable | `cmd/analyze/oplog.go` receives pre-formatted size strings from `internal/units` (already fixed by `#1914`). |
| Mole Mac | Not applicable | Uses Foundation's `ByteCountFormatter`. |
| Mole for Windows | Not applicable | No Go analyze oplog formatter. |

## 2026-11-21 Optimize memory finding and diagnosis families

Source: Mole CLI (macOS) `3ee2fcbe`. The memory finding now follows the kernel pressure level (`kern.memorystatus_vm_pressure_level` warning or critical, free memory under 15% only when the level is unreadable) instead of swap use, and prints one line under the System line with same-name processes summed; Performance diagnosis no longer reports WindowServer or CoreSimulator disk-image daemons. `9dcee33c` keeps the section and position whole in the clean spinner label.

| Product | Status | Consumer and evidence |
| --- | --- | --- |
| Mole CLI (macOS) | Implemented in source (`3ee2fcbe`, `9dcee33c`), released in V1.74.0 | `lib/optimize/diagnostics.sh:opt_diag_memory_pressure`, `bin/optimize.sh`; the memory cases in `tests/optimize_perf_diagnosis.bats`, red on the previous diagnostics. |
| Mole CLI (Linux) | Intentional difference | Source reading on 2026-11-21: `bin/optimize.sh:show_diagnosis` already judges memory from `/proc/pressure/memory` (PSI), never swap, and has no WindowServer or CoreSimulator families; its spinner labels are its own. |
| Mole CLI (Windows) | Not applicable | No optimize performance diagnosis; memory pressure lives in `cmd/status`. |
| Mole Mac | Not applicable | Memory already follows the kernel level: `OptimizeInspector.shouldPurgeMemory` reads `memory_pressure -Q` for warn or critical, not swap. `OptimizeInspector.busyProcessFamilies` lists WindowServer and CoreSimulator disk images, but nothing reads it: `git log -S` shows it was added in 3c4e20b7f (1.0.0) with no consumer then or since, so the Optimize page never showed any family (checked 2026-11-21 against a09fdacd3). Dropping the two families changes nothing a user sees; the unread computation (a `ps` call on every snapshot) was then removed in mole-mac 03661bbbd with the maintainer's yes. |
| Mole for Windows | Not applicable | Same as Mole CLI (Windows). |

## 2026-11-22 Caches/mbx left to its own eviction

Source: a 2026-11-22 storage review on the maintainer's Mac. `mo clean --dry-run` listed `~/Library/Caches/mbx` as one 5.13GB "User app cache" row, while Mole Mac has protected that root since its 2026-10-27 storage sweep: it holds cargo shims, scheduler leases and the live `target` folders checkouts link into, and mbx evicts to its own size budget.

| Product | Status | Consumer and evidence |
| --- | --- | --- |
| Mole CLI (macOS) | Implemented in source (`ed66e0fc`, 2026-11-22), released in V1.75.0 | `lib/clean/user.sh:clean_user_essentials` skips `Caches/mbx` next to `Caches/Google`. Locked by `clean_user_essentials leaves the mbx build cache root to its own eviction` in `tests/clean_user_core.bats`, red on the old code. |
| Mole CLI (Linux) | Not applicable | No `~/Library/Caches` sweep. |
| Mole CLI (Windows) | Not applicable | macOS path. |
| Mole Mac | Already implemented | `CacheModels.swift` lists `Library/Caches/mbx` among the protected prefixes. |
| Mole for Windows | Not applicable | macOS path. |

## 2026-11-27 SonarScanner SSL stores, Oh My Zsh completions, Homebrew cache root, Windows owner-cache Int32

Source: Mole CLI (macOS) `61789ea8` (#2118 for #2117) and `b6b1af96` (#2110); Mole CLI (Windows) `42070c03` (#2116 for #2115).

| Row | Status | Consumer and evidence |
| --- | --- | --- |
| `~/.sonar` keeps `ssl/` | Implemented in source (`61789ea8`), released in V1.75.0 | `lib/clean/dev.sh:clean_dev_cicd` now cleans only `~/.sonar/cache`. Mole CLI (Linux) already roots its `SonarQube cache` rule at `$HOME/.sonar/cache`. Mole Mac and Mole CLI (Windows) have no `.sonar` target (searched 2026-11-27): Not applicable. |
| Oh My Zsh keeps `completions/` | Implemented in source (`b6b1af96`; Mole CLI (Linux) `2ac61947`), released in V1.75.0 and V0.8.0-linux | macOS `clean_dev_shell` skips `completions`; the Linux rule uses a new `except:completions` selector, red on the old rule and all 266 bats green on the devbox. Mole Mac and Mole CLI (Windows) have no Oh My Zsh target: Not applicable. |
| Generic sweep skips `Caches/Homebrew` | Implemented in source (`b6b1af96`), released in V1.75.0 | `lib/clean/user.sh:clean_user_essentials` skips the root beside Google and mbx; `brew cleanup` keeps handling downloads. Mole Mac already offers only `Homebrew/downloads` (`CacheScanner.swift`, `coveredCacheExactNames`). Mole CLI (Linux) has no Homebrew rule; Windows: Not applicable. |
| Owner cache delta above 2 GiB on Windows PowerShell 5.1 | Implemented in Mole CLI (Windows) source (`42070c03`), released in V1.47.0-windows | `lib/clean/dev.ps1:Invoke-MoleOwnerCacheCleanup` uses `[Math]::Max(0L, ...)`; the new Pester case passed with 1011 others on Windows PowerShell 5.1.26100 in CI. A PowerShell overload choice: Not applicable to the shell CLIs and the C# app. |

## 2026-11-27 Old Downloads overview cache

| Product | Status | Consumer and evidence |
| --- | --- | --- |
| Mole CLI (macOS) | Implemented | `ae26d9da` (#2128) keeps the 90-day row out of the whole-folder caches and generic prefetch. `TestOldDownloadsOverviewIgnoresWholeDirectoryCache` covers a warm JSON result and both TUI cache tiers. Follow-up 2026-12-02: the measured 90-day size went into `overviewSizeCache` under the Downloads key the row skips, so every return to the overview walked Downloads again and the whole-folder size was overwritten; it now has its own in-memory map (`TestOldDownloadsSizeSurvivesReturnToOverview`, red on the previous `update.go`). |
| Mole CLI (Linux) | Implemented | `29c0a384` on `linux` ports `ae26d9da`: the row is measured fresh and left out of the prefetch. `TestOldDownloadsOverviewIgnoresWholeDirectoryCache` and `TestOverviewPrefetchSkipsOldDownloads` pass on the devbox and fail there with the path check stubbed out (2026-11-28). The 2026-12-02 follow-up is on `linux` as `50494e39` and `68f36bc8`, green in its `test.yml` on arch and aarch64. Released in V0.9.0-linux. |
| Mole CLI (Windows) | Implemented | At `ed71050f`, `cmd/analyze/update.go` keeps a full folder scan out of `overviewSizeCache`, and `cmd/analyze/overview.go` measures the 90-day subset separately. Verified in source. The 2026-12-02 follow-up is Not applicable: the 90-day size is the only value stored under that key there, so it is reused. |

## 2026-11-29 By-name uninstall matching

| Change | Destinations | Evidence and next check |
| --- | --- | --- |
| `mo uninstall <words>` takes apps whose name holds the joined words before matching each word, and drops blank words (I-130) | Implemented (Mole CLI (macOS), `c837c0b1`); Not applicable (Mole Mac: `SoftwareSearchMatcher` already requires every word to hit one app, and search only filters, the user ticks each app; Mole CLI (Windows): `Test-AppNameMatchesSearch` in `bin/uninstall.ps1` already requires every word; Mole CLI (Linux): no by-name uninstall) | Both tests in `tests/uninstall.bats` fail on the previous code. No next check. |

## 2026-12-05 Pre-release audit sync (all three CLIs)

| Change | Destinations | Evidence and next check |
| --- | --- | --- |
| Keep Coursier JDK/sbt cache (`0a15b40a`, #2234) and PDM installed packages/plugins (`423ccaea`, #2237) out of generic cache sweeps | Implemented (Mole CLI (macOS), `0a15b40a`, `423ccaea`); Implemented (Mole CLI (Linux), `2dbfea3e`, PR #2244); Not applicable (Mole CLI (Windows): explicit cache allowlist does not sweep generic app caches) | Verified on macOS (`tests/clean_user_core.bats`, `tests/clean_dev_caches.bats`) and Linux CI. |
| Analyze 80-col fit, scroll margin (`78b8b998`), PageUp/PageDown (`d5896315`), ANSI faint subtle gray (`3cb437b7`), and medium-width hint reservation (`2dc31d04`) | Implemented (Mole CLI (macOS), `d5896315`, `78b8b998`, `3cb437b7`, `2dc31d04`); Implemented (Mole CLI (Linux), `f43fbf34`, `2dbfea3e` PR #2244); Implemented (Mole CLI (Windows), `b91c62b1`, `d8d5638f` PR #2243) | Verified with `go test ./cmd/analyze/...` on macOS and native CI on Linux/Windows. |
| Pin `GOTOOLCHAIN=local` (`d374dc56`) and Bun 1.4 temp `package.json` (`72210bf8`) | Implemented (Mole CLI (macOS), `d374dc56`, `72210bf8`); Implemented (Mole CLI (Windows), `d8d5638f` PR #2243); Not applicable (Mole CLI (Linux): `lib/clean/rules.sh` removes allowlisted cache leaves without calling `go clean` or `bun pm`) | Verified on macOS (`tests/clean_dev_caches.bats`) and Windows CI. |
| `purge_paths` fail-closed in `discover_project_cache_roots`, Corepack `COREPACK_ENABLE_NETWORK=0`, NuGet/Playwright MCP boundary symlink checks, Orion/WebKit uninstall holdbacks, Darwin bulk-stat `ATTR_DIR_MOUNTSTATUS`/`ATTR_CMN_ACCTIME` guards (`2dc31d04`) | Implemented (Mole CLI (macOS), `2dc31d04`); Not applicable (Mole CLI (Windows), Mole CLI (Linux): platform-specific cleaners/syscalls) | Verified with `go test ./...` and Bats on macOS. |
| `CARGO_HOME` / `RUSTUP_HOME` structural markers, broad-path rejection, `rustup` process/containment guard, and skipping env-relocated homes in generic `~/Library/Caches/*` sweep (Mole Mac `2510cff61`, Mole for Windows `1c5856c6`, I-152) | Implemented (Mole CLI (macOS), `271beaf6`); Implemented (Mole CLI (Windows), `881433ff` PR #2248); Implemented (Mole CLI (Linux), `6de8bcae` PR #2249) | Verified with `tests/clean_dev_caches.bats`, `tests/clean_user_core.bats`, Windows Pester CI, and Linux Bats CI. |
| Guard `~/Library/Caches/typescript` and `~/.cache/typescript` while VS Code family, Zed, Trae, or standalone `tsserver`/`vtsls` run (Mole Mac `9854d6bc9`, I-153) | Implemented (Mole CLI (macOS), `271beaf6`); Implemented (Mole CLI (Windows), `881433ff` PR #2248); Implemented (Mole CLI (Linux), `6de8bcae` PR #2249) | Verified across all three CLIs. |
| Exclude home-root sync folders from `mo purge` auto-discovery (Mole Mac `d34e86182`) and fail closed on unreadable LaunchAgent plists or `EACCES` symlinks (Mole Mac `772aa0f66`, I-154) | Implemented (Mole CLI (macOS), `271beaf6`); Sync-folder exclusion Implemented (Mole CLI (Linux), `6de8bcae` PR #2249); Not applicable (Mole CLI (Windows): fixed roots, no LaunchAgents) | Verified with `tests/purge.bats` and Linux `tests/purge.bats`. |
| Remove Finder alias files in writable `/Applications` and `~/Applications` pointing inside an outgoing app bundle (Mole Mac `c62642119`, I-155), multi-digit Office licensing helpers `V10+`, and strip harmless unreachable-mount `lsof` warnings (Mole Mac `d2083ca79`) | Implemented (Mole CLI (macOS), `271beaf6`); Not applicable (Mole CLI (Windows), Mole CLI (Linux): macOS Finder aliases, LaunchServices helpers and `lsof` mount warnings) | Verified with `tests/uninstall_safety.bats`, `tests/bundle_resolver.bats`, and `tests/clean_dev_caches.bats`. |
| Never fall back to direct `uv` cache deletion when `uv` is unavailable on Windows (Mole for Windows `d54733a9`) and protect Chromium extension/Service Worker data on Linux | Implemented (Mole CLI (Windows), `881433ff` PR #2248); Implemented (Mole CLI (Linux), `6de8bcae` PR #2249); Not applicable (Mole CLI (macOS): already honors uv owner command and Chromium profile guard) | Verified in Windows Pester CI and Linux Bats CI. |
| Pre-filter `should_protect_path` (lexical and physical) in `is_protected_purge_artifact` so `mo purge` never offers artifacts its sink always refuses (I-156) | Implemented (Mole CLI (macOS), `9fc5e13a`); Not applicable (Mole CLI (Windows), Mole CLI (Linux): purge scanners already apply their protection checks during discovery) | Verified with `tests/purge.bats` and real macOS `mo purge --dry-run` (exit 0). |
| Invalidate Windows `mo uninstall` inventory cache (`app_scan_cache_v8.json`) when Uninstall registry subkeys or `AppModel\Repository\Packages` change (Windows I-34) | Implemented (Mole CLI (Windows), `f0a00707` PR #2250); Not applicable (Mole CLI (macOS), Mole CLI (Linux): no 24h Uninstall registry cache) | Verified on x64 ThinkPad E2E (9/9), ARM64 VM smoke, and Windows CI (PowerShell 5.1 + pwsh 7). |
| Adversarial invariant hardening and fuzz/property test pass: APFS case-folded protection & `MISE_CACHE_DIR`/`COREPACK_HOME` validation on macOS (I-157, I-158), pipe/newline rule-table injection & trailing-slash path protection on Linux (PR #2252), extended-prefix/ADS/trailing-dot path protection & typographic single-quote escaping on Windows (PR #2251), and `truncateMiddle` invalid-UTF-8 column-budget fix across all three CLIs (I-159) | Implemented (Mole CLI (macOS), `03161a48`); Implemented (Mole CLI (Linux), PR #2252); Implemented (Mole CLI (Windows), PR #2251) | Verified with 17M+ total Go fuzz executions across all three CLIs, Bats/Pester adversarial property matrices, Debian 12 devbox, and GitHub Actions CI. |
| Retry `EINTR` when analyze opens a directory, so the tmp socket refusal cannot fail open (I-160); treat `rustup-init` and toolchain-installing proxies as `$RUSTUP_HOME/downloads` writers (I-163) | Implemented (Mole CLI (macOS), `6a986422`, `347c3e14`); Implemented (Mole CLI (Linux), `a26acf1f`); Rustup writers Implemented (Mole CLI (Windows), `5056fbbc`), socket check Not applicable (no Unix socket folders on Windows) | Linux: devbox `make build`, Go, shellcheck and bats; Windows: `tests/CleanOwnerGuards.Tests.ps1` and `tests/Protection.Tests.ps1` on 5.1 and pwsh 7 in the VM; each new case red on the old code. |
| `mo clean` reads legacy saved Playwright and DeviceSupport whitelist lines as the editor does (I-161), skips home-root sync folders in project cache discovery (I-162), and the Finder alias probe touches no path outside the outgoing app | Implemented (Mole CLI (macOS), `50afafb9`, `20c3dc59`, `aa5ac8bf`); Not applicable (Mole CLI (Windows), Mole CLI (Linux): no whitelist editor migration, no home-wide project cache discovery, no Finder aliases) | `tests/manage_whitelist.bats`, `tests/purge_config_paths.bats`, `tests/uninstall_safety.bats`. |

