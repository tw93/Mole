# Weekly Audit Prompts (CLI)

Fill `<MAIN_HEAD>`, `<WINDOWS_HEAD>`, `<LINUX_HEAD>`, `<WINDOW>` (per branch, from `docs/weekly-audit.md`,
"Next window from") and `<SCOPE>` (Phase 1). Every audit prompt starts with the shared header; every fix prompt
with the fix header. Fixed prompts keep coverage from drifting between runs (adapted from the Mac and Windows apps'
weekly audits, 2026-10-16).

## Shared audit header

```
Read-only audit of Mole CLI on three branches: this checkout (macOS, main at <MAIN_HEAD>), windows (its
worktree from git worktree list, or origin/windows at <WINDOWS_HEAD>) and linux (a checkout of this repository's `linux` branch, or
origin/linux at <LINUX_HEAD>; bash 5 with GNU tools, its tests never run on macOS). Do NOT edit, stage,
commit, run a real cleanup or sudo, change machine settings or install tools; read, grep and git log only. Tests only with MOLE_TEST_NO_AUTH=1 against fixtures,
never with a worktree under /private/tmp. Exclude tests/tmp-*, .git, build output and other sessions'
worktrees from every grep. Scope: <SCOPE>. Read AGENTS.md on every branch first; before reporting a
candidate, grep AGENTS.md, .claude/rules/, SYNC.md and docs/ on every branch for its symbol, since the decision may be
recorded on another branch. Read docs/weekly-audit.md: never report an item under "Decided, do not
re-report". For EACH candidate, try to refute it once (the guard that already blocks it, the test that
locks it, or the line recording the decision) and report only survivors. Check correctness across
TUI/JSON, live/completed/cached results, selection identity, empty/partial results, encoding, exit
status and cancellation; a bounded recursive summary must not truncate a directly browsable child list. Route
applicable cross-CLI fixes through the existing SYNC.md owner row.
Use raw output for complete counts; recheck frozen heads and flag concurrent changes. Discover
available native test hosts before assuming Windows execution is unavailable. Mark every number
as measured (say where) or reasoned (say from what).
Output (<= 800 words): ranked findings with branch:file:line, severity, concrete failure scenario, why
existing guards miss it, smallest fix, and any remaining product decision; then a short "checked and
fine" list. Distinguish reproduced, statically confirmed and unresolved claims, and name untested
modules, host/shell/source SHA and runtime boundaries. Helper evidence is not full-entrypoint evidence.
```

## 1. Unsafe

```
macOS: every removal goes through mole_delete / safe_clean / safe_remove or carries a same-line
# SAFE: reason; matching stays on exact bundle IDs or paths (no vendor prefix, TeamID or common-word
globs); timeouts mean unknown and keep the target, signals cancel; dry-run lists exactly what a real run
removes; every sudo, osascript and launchctl has a test-mode guard; owner commands (brew, go clean,
simctl, npm, nix) cannot mutate an unwhitelisted root, run under run_with_timeout with an owner-planned
dry-run, and remove only rebuildable state.
Windows: every removal goes through Remove-Safe* / Clear-DirectoryContents and Test-SafePath; junction
and identity rechecks before the sink; uninstall leftovers only after Test-MoleInstallFolder.
Linux: the Safety contract in its own AGENTS.md.
All: the Steam shape, a folder of irreplaceable content (game libraries, VMs, model weights, local-only
chat or clipboard databases, sessions) reachable as one cleanup or uninstall target. Name every launcher,
VM or model app you could not settle by reading, so the main session runs find_app_files against a
fixture HOME for it.
```

## 2. Over-design

```
Flags, environment variables or config keys added in <WINDOW> without a stated rejected default;
zero-caller functions (grep strings, eval, declare -f and dynamic names; tests alone are not callers);
same-body helpers scripts/audit_function_duplication.py --list misses; output lines that report
routine skips or a fixed zero. Never propose removing an existing flag.
```

## 3. Stale

```
First, the "latest stable" and "not released" lines in SYNC.md and AGENTS.md on every branch against
gh release list, exact tag ancestry and delivery receipts; source metadata is not proof of package
contents, so mark delivery unverified when receipts are missing. Then the current-state claims in
AGENTS.md, .claude/rules/, SYNC.md, .claude/skills/**, docs and every README copy against the code:
every test named as a lock exists (grep -rn '@test "<name>"' tests on main,
It '<name>' in Pester on windows, the linux branch's own Bats and Go names), versions, paths, make targets, commands, comments naming removed
functions. These files deliberately record removed and rejected things; read the context first.
Report counts: claims checked / stale / deliberate.
```

## 4. Performance

```
Forks per item inside loops that scale with app or file count (basename, tr, $(...), stat per entry),
repeated du or find over the same root, mdfind / system_profiler / pgrep not shared within a run,
unbounded waits, startup work on every command. Tie each to a count or a measured time and check
whether it is already cached, pooled or gated (tests/core_performance.bats).
```

## 5. Not yet codified

```
Window: git log <WINDOW>..<MAIN_HEAD|WINDOWS_HEAD|LINUX_HEAD> using each frozen audited head,
not a possibly lagging checkout HEAD. An area fixed twice, a behavior fix with no test touched,
a lesson living only in memory, an issue reply or one commit message, a rule repeated in several places
or grown more than 20% past the size recorded after its last compression in docs/weekly-audit.md, and fixes on one branch that SYNC.md should route to another without a row.
A fix for something a user or a published release met with no docs/incidents.md row is a finding, and
so is a layer that keeps appearing in that table (three unit rows in a week mean the write-time sweeps
are being skipped). Say where each lesson should live.
```

## Fix header (Phase 4)

```
Implement in the existing Mole CLI <main|windows|linux> checkout after the main session synchronizes it.
Do not create branches/worktrees, restore files to HEAD, commit or push; the main session integrates
and commits/pushes the authorized scope under the current Git Safety contract.
Only touch: <files>. Other agents own: <files>.
Every behavior fix gets a test that fails on the old code, before editing or in an isolated source
snapshot/overlay outside /private/tmp. Preserve concurrent WIP. Run named fixture suites with
MOLE_TEST_NO_AUTH=1; the main session runs formatting and whole-tree checks once edits settle.
Windows native tests use available hosts under both powershell and pwsh; never infer native behavior
from a macOS cross-build. Return: files, test summaries, red-run evidence, source and host versions,
every deviation from this brief, and anything not done or outside your files.
```
