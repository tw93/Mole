# Mole Agent Guide

This file is the shared source of truth for any AI agent working on this repo (Claude Code, Codex, etc.). Claude Code reads it directly, so there is no `CLAUDE.md`; do not add one back, a root `CLAUDE.md` takes Claude off `AGENTS.md`. Put machine-specific or personal overrides in `AGENTS.local.md` / `CLAUDE.local.md`; both are gitignored.

Layout: this file is always loaded and holds the cross-cutting contract. Area rules live in `.claude/rules/<area>.md`; each starts with `paths:` frontmatter, and Claude Code injects it only when a session touches matching files. **Codex and other runtimes that do not auto-load `.claude/rules` must open the matching file from the table below before editing that area.** Every agent reads `.claude/rules/github.md` before triaging or fixing an issue, before reviewing, editing, merging or closing a PR, before any issue, PR or Discussion reply, and before writing an announcement, because no file edit triggers it. A rule keeps its invariant, scope and why, plus the failure mechanism, measured numbers, counterexamples, locked test names and rejected alternatives; incident stories live in `.claude/skills/weekly-audit/references/` and `.claude/skills/release-flow/SKILL.md`. An area rule goes in its rule file; a rule that applies across areas goes here. `.claude/references/` holds procedures read on demand behind a trigger line in this file.

| File | Scope |
|---|---|
| `.claude/rules/shell.md` | Shell portability: BSD-only tools never through PATH, duplication audit, dead-symbol checks |
| `.claude/rules/core.md` | `lib/core/file_ops.sh` deletion funnel and sizing, `lib/core/base.sh` section helpers and process guard, `lib/core/ui.sh` frames and input drain, `lib/ui/` menus |
| `.claude/rules/clean.md` | `mo clean` orchestration and sections, user/app/system caches, browsers, firmware, logs, orphan services, project caches, Homebrew, whitelist |
| `.claude/rules/clean-dev.md` | `lib/clean/dev.sh`: developer and toolchain caches, recovery contracts, Nix, simctl, AI tool caches |
| `.claude/rules/purge-installer.md` | `mo purge` discovery and protection, worktrees, `mo installer` |
| `.claude/rules/uninstall.md` | `mo uninstall` inventory, display names, app protection, leftovers, sibling guard, batch execution, Homebrew casks |
| `.claude/rules/optimize.md` | `mo optimize` tasks, preference repair, Spotlight, LaunchServices |
| `.claude/rules/slim.md` | `mo slim`: Intel slice removal scope, seal-aware thinning, verified swap |
| `.claude/rules/go-tuis.md` | `cmd/analyze` and `cmd/status` Go TUIs |
| `.claude/rules/install-update.md` | `mole` router pins, `install.sh`, `mo update`, self-heal, install lock, `mo remove` |
| `.claude/rules/tests.md` | Bats and Go test validity, test lint, CI jobs, golangci-lint stale-cache fix |
| `.claude/rules/github.md` | Issue, PR and Discussion replies and closeout, Mole Mac invitation, announcements, issue version preflight |
| `.claude/rules/readme.md` | README copies in every language |
| `.claude/rules/skill-distribution.md` | Published `mole` skill: `skills/`, `plugins/mole`, marketplaces, Gemini extension, `llms.txt`, version bumps and the plugin copy |

On-demand references under `.claude/references/`:
- `.claude/references/product-sync.md` - cross-product sync workflow, `SYNC.md`, shared CLI contracts.
- `.claude/references/product-direction.md` - full What Mole Should/Should Not Do list, 5-question Product Decision Filter, and real-user read-only probe rule for magnitude verdicts.
- `.claude/references/verification-and-release.md` - `scripts/` audit-script catalog, `docs/incidents.md` / `risk_tier.py`, `$TERM` / `cancelled` CI / path-filtered CI / no-pipe rules, and published `V*` tag history rewrite mechanism.
- `.claude/references/clean-details.md` - `mo clean` report-only review rows (JetBrains caches/legacy plugins, AI agent worktrees, Large-files prefetch queue, `/sbin/mount` snapshot guard, orphaned dev servers), orphan service/Office/Developer ID/LaunchAgent details, Flutter/Next.js repo grouping, and `is_path_whitelisted` glob/APFS case-folding rules.
- `.claude/references/uninstall-details.md` - `mo uninstall` inventory filters (other macOS volumes, Foundation item-replacement NFC `loctable`, listable row format), `uninstall_resolve_display_name` / `mdls` order, `match_apps_by_name` multi-word/ambiguous/path/literal rules, and terminal-safe display sanitization (WhatsApp U+200E).

The hotspot files named in the rule files are intentionally large. Do not start by splitting them. Keep edits narrow, preserve local safety boundaries, and run the listed tests when touching each area.

## Product synchronization

Use these exact names in synchronization records: **Mole Mac**, **Mole for Windows**, **Mole CLI (macOS)**, **Mole CLI (Windows)** and **Mole CLI (Linux)**. These identify existing products, not a product rename; never use an unqualified "Mac", "Windows" or "CLI" when the destination is ambiguous.

Every checkout uses root `SYNC.md` as its synchronization entry point. Read `.claude/references/product-sync.md` before any sync pass, any `SYNC.md` row, and any fix to a contract the three CLIs share (the Go TUIs, byte and width formatting, the operation log, the sudo gate).

## Project

Mole is a macOS system cleanup and optimization tool with shell and Go components. It performs file cleanup, app protection checks, and maintenance tasks, so safety rules matter more than speed.

## Product Direction

Mole is a terminal-first macOS maintenance toolkit (`clean`, `uninstall`, `purge`, `installer`, `analyze`, `status`, `optimize`, `slim`, `history`, `update`, `completion`, `touchid`, `remove`). Hard boundaries: no third-party app upgrades (keep app upgrades out of `mo optimize`), no third-party app bundle patching except `mo slim` Intel-slice removal, no background agents/schedulers/menu bar daemons, no vendor-wide/TeamID-prefix leftover wildcards, and no new flags/env vars/config keys when a single default works. Read `.claude/references/product-direction.md` for the full scope list, 5-question decision filter, and real-user read-only probe rule before accepting new features or magnitude claims.

## Repository Map

- `.claude/skills/` is the canonical home for project skills, which carry `metadata.internal: true` so `npx skills add tw93/Mole` never installs them. The one published skill, `mole`, lives in `skills/mole/` for every CLI, and `.claude/skills/mole` links to it. Its distribution channels, version bump and plugin copy steps are in `.claude/rules/skill-distribution.md`. `.agents/skills/` contains relative symlinks for Codex discovery; do not maintain copied skill bodies. `.claude/rules/` holds the path-scoped area rules listed above.
- `.claude/agents/` contains focused Claude review profiles. They must read the current contract from this file and the rule files instead of copying a frozen version of the safety or portability rules.
- `mole` - the CLI entrypoint. It is a **router only**: it parses args, renders the menu, and dispatches. Business logic does not belong here. Self-update lives in `lib/manage/update.sh` and self-removal in `lib/manage/remove.sh`. Its `VERSION=` line is read by `install.sh` with `sed` and its `SCRIPT_DIR=` line is rewritten by it; read `.claude/rules/install-update.md` before touching either.
- `lib/core/` - shared shell safety, UI, file operations, operation logs, app protection logic, and centralized timeout constants (`timeouts.sh`).
- `lib/core/app_protection_data.sh` - readonly bundle ID and pattern arrays consumed by `app_protection.sh`. Data only, no logic.
- `cmd/analyze/` and `cmd/status/` - Go TUIs (see `.claude/rules/go-tuis.md`).
- `tests/` - Bats suites, PTY drivers and fixtures (see `.claude/rules/tests.md`).
- `scripts/` - check, test, build, and release helpers (full audit-script catalog in `.claude/references/verification-and-release.md`; per-PR perf in `tests/core_performance.bats`).
- `docs/SECURITY_DESIGN.md` - design doc for the path validation / app protection / # SAFE annotation contract.
- `SECURITY_AUDIT.md` - security review notes.

## Commands

```bash
./scripts/check.sh --format
MOLE_TEST_NO_AUTH=1 ./scripts/test.sh
MOLE_TEST_NO_AUTH=1 bats tests/clean_core.bats
MOLE_DRY_RUN=1 ./mole clean
MOLE_TEST_NO_AUTH=1 ./mole clean --dry-run
MOLE_TEST_NO_AUTH=1 ./mole purge --dry-run
MOLE_TEST_NO_AUTH=1 ./mole installer --dry-run
find bin lib -name '*.sh' -print0 | xargs -0 -n1 bash -n
make build
go test ./...
```

Public docs and examples should prefer the installed `mo` command. Use `./mole` in this repository when verifying source-tree behavior before installation. `analyze` and `analyse` are both accepted command spellings.

## Critical Safety Rules

- Route deletion through `mole_delete` and the safe helpers in `lib/core/file_ops.sh`, so Trash routing, operation logs, dry-run behavior, and path protection stay consistent. Raw `rm -rf` and `find -delete` are allowed only with a `# SAFE: <one-sentence reason>` annotation on the same line, which is the contract `docs/SECURITY_DESIGN.md` Layer 2 defines and `scripts/audit_destructive_sinks.py` enforces from both `check.sh` and `.github/workflows/test.yml`. Self-created mktemp files use the same annotation for direct `rm -f`; do not route scratch paths through `mole_delete`, which would add Trash routing and an operation-log entry to temporary work.
- Never modify protected paths such as `/System`, `/Library/Apple`, or `com.apple.*`. Check `should_protect_path()` before adding cleanup behavior, and the app protection helpers before adding app cache, uninstall, or leftover cleanup behavior.
- Route user-facing cleanup through Trash where the project expects recoverability, especially for analyze-driven ad hoc cleanup.
- Use `MOLE_DRY_RUN=1` (or dry-run / test mode) before destructive cleanup flows. Use `MOLE_TEST_NO_AUTH=1` for tests, manual repro, and verification, and never let verification block on sudo, AppleScript, or macOS authorization prompts, unless the task explicitly targets real auth behavior.
- Any new direct use of `sudo`, `osascript`, or `launchctl` must have a `MOLE_TEST_MODE` / `MOLE_TEST_NO_AUTH` guard or be fully mocked in tests. An environment override that chooses a privileged write or Trash target (`MOLE_TEST_TRASH_DIR`, `MOLE_PAM_SUDO_FILE`, `MOLE_PAM_SUDO_LOCAL_FILE`) is read only under that guard, so an exported value in a real run cannot redirect where `sudo` writes. Locked by `PAM file overrides are honored only in test mode` in `tests/manage_sudo.bats`.
- Sudo gates must not treat typed password characters as "skip". Only an explicit skip key should skip privileged cleanup; direct typed input must proceed into the real sudo prompt and have a regression test. The clean command's `SYSTEM_CLEAN=false` applies to every later cleanup section, including Xcode system caches and orphaned services; a cached sudo credential is not renewed consent. Mixed user/system helpers keep their unprivileged path. Do not persist the choice across commands. Locked by the Space-skip cases in `tests/clean_core.bats`.
- CLI entrypoints that source user-scoped state reject an externally root invocation before sourcing anything. Run Mole as the regular user and retain its narrow internal sudo requests; do not restore root execution of user-owned package managers or cache initialization.
- Never run a privileged path-based delete or move through an invoking-user-mutable ancestor. `safe_sudo_remove`, `safe_sudo_find_delete`, and `mole_delete` must downgrade or fail closed there; privileged Trash moves must cross into dedicated immutable root-owned staging under `/Library` before the invoking user moves the item into Trash.
- Automated clean/optimize preserves Prometheus data, Git configuration transaction locks, and Git/shell-history backups: age, an idle owner, or a backup filename does not prove regenerability. Explicit uninstall keeps its separate ownership and confirmation contract. Locked by `tests/clean_developer_state.bats`.
- Never delete, truncate, or vacuum a live PowerLog database (`Current*` under `PerfPowerTelemetry/<store>/`, with its `-wal` / `-shm` companions); rotated `Archived*` files stay cleanable, and abnormal-size handling stays read-only. The full rule and its locks are in `.claude/rules/clean.md`.
- Read-only exact-path, SQLite, container-cache, Codex staging, and complete-visibility probe timeouts mean unknown: retain the target or database family without cancelling unrelated cleanup. Signal interruptions still cancel, and so does a timeout at an uninstall removal sink (`mole_delete` and the Trash batches in `remove_file_list`); a timeout in a third-party owner command skips that one command instead (see the owner-command rule in `.claude/rules/clean.md`). Preserve cancellation statuses through uninstall validation and both Trash batch sinks, stop before later candidates, and keep the completed-path ledger intact. The shared handle probes own this distinction for validation, final-sink, cache-directory, and dry-run callers, including a partially consumed shared deadline; locked by the `#1595` and `#1653` cases in `tests/core_safe_functions.bats`.
- Long cleanup scans need both an overall wall-clock budget and inner-loop checkpoints. A timed-out producer must not feed partial output into a deletion loop: materialize only completed scans, discard results on nonzero status, and propagate timeout/failure instead of reporting success. This binds removals justified by the whole scan (set differences, "referenced nowhere", counts); a streaming loop may act on items finished before its budget ends when each removal rests on per-item evidence rechecked at the sink (preference repair: that exact plist is readable, fails `plutil -lint` with exit 1, and passes protection and whitelist checks), and still reports partial. Probe and action must use the same pattern, type, age, and depth. If a project/artifact scan times out, degrade to partial or skipped-slow-scan output instead of appearing hung. Scan pools use `mole_wait_for_any_worker` in the owning shell for Bash 3.2 compatibility, refill whichever slot finishes, and keep each PID, status, and output tied to its original item rather than completion order. Purge activity workers follow the same refill policy. Polling sleeps must handle interruption under `set -e` so cancellation drains bounded workers, removes result files, and restores caller traps before returning; `tests/purge_menu_pty.py` exercises the bare-call path.
- **`_MOLE_COMPLETE_LSOF_MODE` is memoized and has no reset, so never probe it before the sudo session exists.** The first call to `_mole_complete_lsof_mode` caches `direct`, `sudo` or `unknown` for the rest of the process and every later call short-circuits on it. `start_cleanup` in `bin/clean.sh` settles sudo before any cleanup step, and `lib/uninstall/batch.sh` runs `ensure_sudo_session` before `_batch_execute_removals`; that ordering is load-bearing. Do not probe during the uninstall preview, which runs before that gate. Filter preview candidates only with the static uninstall protection policy, and use that same filtered plan for sizing and execution. Record retained-file reasons at the actual guard or sink within each app attempt instead of probing again after removal. If a preview ever needs the answer, clear the memo after `ensure_sudo_session` succeeds, not just read it earlier. Why the preview probe was rejected is in `.claude/skills/weekly-audit/references/deletion-evidence-and-final-sink.md` section 2.
- **A gate that refuses must name which cause it hit and what to run next.** Preserve one factual cause line plus one cause-specific next action, keep a new earlier gate at least as actionable as the failure it replaces, and pin reason-code routing rather than catch-all prose. Source-invariant tests skip comments and fail when they match zero intended code sites. The install-lock instance is in `.claude/rules/install-update.md`; incident examples and test traps live in `.claude/skills/weekly-audit/references/test-validity-and-refusal-diagnostics.md`.
- **`mo remove` preserves non-default config roots** and never treats a filename of `mo` or `mole` as launcher ownership; the full contract and its locks are in `.claude/rules/install-update.md`.
- Every action that changes the Mac appends one operations.log row to the project log path (change that path or `MO_NO_OPLOG` behavior only on explicit request; escaping and `mo history` are in `.claude/rules/core.md`) in the shared format Mole Mac and the support diagnostic parse: refusals log `SKIPPED` with a fixed reason, a dry-run session is named `<command>-dry-run`, Homebrew, launchd, login item, Dock, optimize, Touch ID and self-update changes log `REMOVED` or `REBUILT`, `mo analyze` logs each Trash move, and a failed append warns once instead of failing silently. A new sink logs through this format, and `mo remove` keeps `~/Library/Logs/mole`. Mole CLI (Windows) writes nothing in dry runs; that difference is recorded in SYNC.md. Locked by `dry-run sessions are named as previews in markers and rows` in `tests/history.bats`, `validation refusals leave a SKIPPED row with a fixed reason in operations.log` and `an unwritable operations.log warns once instead of failing silently` in `tests/file_ops_mole_delete.bats`, `remove_mole deletes manual binaries and caches but keeps the operation logs` in `tests/uninstall_extended.bats`, and `cmd/analyze/oplog_test.go`.
- **PRs touching destructive sinks need line-by-line review.** For `find_app_files`, `mole_delete`, `remove_file_list`, container traversal, identifier-prefix wildcards, or recursion that ends in deletion, audit every primary and fallback branch for matcher breadth, protected-path coverage, and preserved confirmation. Exact bundle ID or path evidence is required; vendor prefixes and common-name globs are not. Treat specialist or AI review output as a claim to verify, never as approval.

## Working Rules

- When the maintainer reports a defect while testing Mole changes, diagnose it, apply the verified minimal fix, run the required checks, then commit and push the scoped fix as tw93 and report the result without asking again for repair or submission approval. This standing authorization excludes releases and destructive verification.
- Confirm before changing what users see or type (maintainer 2026-10-04): output, layout or visual effect, interaction, a command's flags or parameters, and default configuration each need the concrete proposed change and the maintainer's yes first; a broad repair or push authorization does not cover them. Internal fixes that leave user behavior unchanged proceed under existing authorization. An unshipped user-facing change waiting for that yes stays isolated; one already pushed is reported, not silently reverted. Work happens in the local checkout, with no PR or cloud environment by default; existing PRs stay open and unmerged, and CI that pushes trigger stays as it is.
- Treat `.claude/skills/weekly-audit/references/bug-patterns.md` (the incident catalog, formerly the `bugs` skill) as an on-demand router, not a universal review preflight. Load only the linked reference families signaled by deletion evidence, uncertain probes, bounded Shell/macOS work, persisted state or accounting, progress, test validity, or refusal diagnostics. Unrelated documentation, release copy, and administrative work should not pay for incident history.
- `WORKLOG.md` is an untracked cross-session handoff ledger and is never committed. Durable rules go into this file, a `.claude/rules/` file or a skill; release and queue evidence belongs in the release notes and issue threads. A tracked copy goes stale within days and publishes unsent-email and private-diagnostic bookkeeping.
- Prefer targeted Bats tests during development; run the full suite before committing.
- Do not add AI attribution trailers to commits.
- Do not start or suggest `/loop` or cloud schedules that triage and fix issues unattended: one was cancelled within a round on 2026-11-04 because it changed code and replied publicly with nobody watching. When the maintainer asks for one anyway, each round reports its list before any write.

## Verification

- Shell changes: run `./scripts/check.sh --format`, then the relevant Bats test or `MOLE_TEST_NO_AUTH=1 ./scripts/test.sh`. `--format` only formats; CI runs `./scripts/check.sh --no-format`, which is where golangci-lint, ShellCheck and the audit scripts run, so run that before pushing. Test code has its own shellcheck step (`.claude/rules/tests.md`).
- `lib/core/sudo.sh` changes: run `MOLE_TEST_NO_AUTH=1 bats tests/manage_sudo.bats`.
- Go changes: run `go test ./...`.
- Area changes: run the test command listed for that hotspot in its `.claude/rules/` file; do not guess a narrower verifier.
- Incidents and verification: a fix for anything a user or published release met adds its `docs/incidents.md` row in the same commit (`scripts/audit_incidents.py`); path-based risk tiers (`scripts/risk_tier.py`), Bats summary / `$TERM=xterm-256color`, `cancelled` CI runs, path-filtered CI, and never piping runs into `tail`/`head` live in `.claude/references/verification-and-release.md`.

`make check`, `make format`, `make test`, `make test-go`, and `make verify` are wrappers around the scripts above. `make verify` intentionally runs `check` plus Go tests only; use the full Bats suite before risky cleanup, uninstall, or release work.

## Release

**Never rewrite history that a published `V*` tag can reach, in any editor or agent** (changes GitHub release tarball checksums and breaks `homebrew-core`; strip AI co-author trailers on merge, never retroactively; full mechanism in `.claude/references/verification-and-release.md`).

Anything here that resolves a release from tags accepts only plain `V<x.y.z>`, because the Windows and Linux CLIs publish `V<x.y.z>-windows` and `V<x.y.z>-linux` releases in this repository with `make_latest: false` (rule and lock in `.claude/rules/install-update.md`).

Tag-driven flow via `release.yml` on capital-`V` tag pushes. The full release runbook (channels, pre-flight, tag and publish commands, notes handoff, pitfalls) lives in `.claude/skills/release-flow/SKILL.md`; read it before starting any release-flavored task. Notes formatting stays owned by `.claude/skills/release-notes/SKILL.md`. One rule that always applies: restate which distribution channels a release-flavored run will touch and confirm with the maintainer before acting; channel scope is specified by the maintainer, never inferred.
