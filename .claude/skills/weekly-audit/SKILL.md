---
name: weekly-audit
description: >-
  Mole CLI review hub. Audit the three Mole CLI branches (main, windows, linux)
  for safety, correctness, performance and stale guidance, then land authorized
  fixes; also the incident catalog for a Mole safety-sensitive diff (cleanup
  safety, bounded probes, cancellation, dry-run parity, actionable gates). Use
  for weekly or whole-CLI reviews and before judging a safety-sensitive diff.
  Not for a single reported defect, docs, release notes, or generic PR review.
when_to_use: "每周体检、全面检查 CLI、审查 macOS、Windows 和 Linux CLI, safety-sensitive diff, incident catalog, cleanup safety, bounded probes, cancellation, dry-run parity, actionable gates"
metadata:
  version: "1.6.0"
  internal: true
---

# Weekly Audit (CLI)

Adapted from Mole Mac's weekly audit (`.claude/skills/weekly-audit` in the Mac app's repository);
every run, starting with the first on 2026-10-16, is in `docs/weekly-audit.md`.
Most of the tree is fine; the value is in the few findings that survive
refutation. Run it once a week and keep the report short.

## Modes

Pick the mode from the request, then read only that file; the phases below are the whole-CLI audit.

- **Whole-CLI audit** (每周体检, 全面检查 CLI): Phases 1 to 4 below.
- **Incident catalog for a safety-sensitive diff** (deletion evidence, uncertain probes, bounded Shell/macOS work, persisted state or accounting, progress, test validity, refusal diagnostics): `references/bug-patterns.md` (formerly the `bugs` skill), then only the reference families its routing table names. It is an on-demand router, not a universal review preflight: docs, release copy and administrative work skip it; a reported symptom is `hunt`, a generic diff review is `check`.

## Phase 1: Freeze and scope

- For each branch record `git rev-parse HEAD`, the remote head, `git status
  --short --branch -uall`, and `git log --oneline <base>..<audited-head>`. `main`
  is this checkout. `windows` is its own worktree (`git worktree list`) and
  `linux` is a checkout of this repository's `linux` branch; neither is ever checked out
  over `main`. Fetch each remote branch read-only (`git fetch origin windows
  linux`) and audit `origin/<branch>` when no clean checkout is at its head.
  Freeze the merged PR
  IDs and count for the same window. Use raw output or structured results for
  counts, test summaries and complete coverage; RTK summaries may omit entries.
- Read the newest entry of `docs/weekly-audit.md` on `main`: its "Next window
  from" commits are this run's base per branch, its "Decided, do not re-report"
  list goes to every agent, and its "Open" items are rechecked first. The codify
  dimension reads that window; the others follow the scope selected below.
- Exclude `tests/tmp-*`, `.git`, build output and other sessions' worktrees from
  every grep.
- Mole CLI (Linux) is bash 5 with GNU tools and Go. Its contract is the Safety
  contract in its own `AGENTS.md`; its run record is `docs/ledger.md` and its
  `SYNC.md`, and it has no incident table. Its Bats and Go tests never run on
  macOS (Phase 4 says where they do).
- Mole CLI (Windows) keeps its per-command rules in `.claude/rules/` beside its
  `AGENTS.md`; the stale and rule-volume checks read them together, against the
  baseline in `docs/weekly-audit.md`.
- An explicit whole-codebase request takes precedence over incremental defaults.
  Otherwise audit every branch whole on the first run, after a release, or when the
  window touched more than about 40 source files; otherwise incremental: the files
  changed in each branch's window, their direct callers, and every Open item. Mole
  for Windows' first whole-tree run cost about 1.15M sub-agent tokens for 18 findings,
  most in code untouched for weeks.
- Read-only until Phase 4. "看看 / 检查 / 跑一遍" never authorizes a write.
- Record coverage by module and evidence level. Before reporting or writing,
  recheck every head and worktree; review new commits and preserve concurrent
  edits. Reconcile the frozen PR set and list newly merged PRs separately.

## Phase 2: Five read-only audits in parallel

Assign each dimension (1 Unsafe, 2 Over-design, 3 Stale, 4 Performance, 5 Not
yet codified) to a sub-agent, batching assignments to fit available slots. Start
every one from `references/prompts.md`, the shared header plus its dimension
body: those bodies are the checklist, kept in one place so coverage does not
drift between runs, and each agent covers all three branches and names the
branch of every finding. Read-only: no edit, commit, build, real cleanup or
`sudo`, and no machine settings changed or tools installed without
authorization.

The main session keeps two checks for itself, because reading alone missed the
first run's Steam row:

- Run `find_app_files <bundle-id> <name>` against a fixture `HOME` for every
  launcher that holds irreplaceable content (Steam, Epic, GOG, Battle.net,
  Parallels, UTM, Ollama, LM Studio) and every one the Unsafe agent names as
  unsettled, and check what `should_protect_data` says.
- List every `clean_tool_cache` owner command and confirm it has
  `run_with_timeout`, a dry-run that plans with the owner, and a recovery
  contract that only removes rebuildable state (Nix generations are not).

## Phase 3: Report

One merged report ranked by actual risk. Each row: branch, what, where,
evidence, smallest fix, and any product decision or authorization still needed.
Label findings reproduced, statically confirmed or unresolved, and name
uncovered modules or runtime boundaries. A helper reproduction does not prove
the full signed-app or deletion entrypoint is reachable. Routine repairs within
an authorized batch do not need a second approval. Verify the weakest high-severity claim yourself before
reporting it: read the code, or reproduce with a fixture `HOME` and
`MOLE_TEST_NO_AUTH=1`. End with what was checked and found fine, and the
questions only the maintainer can answer. Mole for Windows (the paid app) and
Mole Mac are out of scope here; note a cross-product item only as a SYNC.md
candidate.

When this skill's prompts (`references/prompts.md`) or the model running them
changed since the last run, rescore first: for each `docs/incidents.md` row,
check out `<Fixed>^` in a detached worktree and run the matching dimension's
prompt on the files the fix touched. Record in `docs/weekly-audit.md` how many
rows it found and which it missed, so a prompt change that loses recall shows
up before it is trusted on new code.

## Phase 4: Land what the maintainer approves

- Work on the existing `main`, `windows` and `linux` branches under the current Git Safety
  contract. Synchronize first without discarding WIP, assign non-overlapping
  files, and let the main session integrate, commit and push the authorized scope.
  Do not require temporary branches, detached worktrees or draft PRs. Start each
  agent from the fix header in `references/prompts.md`. Do not put a fixture checkout you run Bats in under
  `/private/tmp`: `validate_path_for_deletion` allows that tree before
  `should_protect_path`, so sink tests there fail on clean code (the first run's
  agents each reported three such false reds). Run the full suite on the
  integrated branch state after confirming ownership of every changed file.
  Do not use unsettled edits from another session as evidence for this repair.
- Every behavior fix carries a test that fails on the old code (red-run by
  adding the test before the fix, or using an isolated source snapshot/overlay;
  never restore old source over another session's edits) and, when it states a new invariant,
  the AGENTS.md or `.claude/rules/` line on that branch.
- macOS: `./scripts/check.sh --no-format`, shellcheck on changed tests, then the
  full `TERM=xterm-256color MOLE_TEST_NO_AUTH=1 ./scripts/test.sh` on the integrated
  result before pushing `main`. Windows: `gofmt -l cmd`, `GOOS=windows go build
  ./cmd/...` locally, then native fixtures under both `powershell` and `pwsh`
  on an available Windows host or CI. A shared Go fixture, cross-build, native
  Pester run and package acceptance are separate evidence. Red-run before the
  fix locally where possible; otherwise use an isolated native snapshot.
  Do not require a public test-only PR. If a host is unavailable, report the
  missing layer. `mo update` follows the `windows` head for source installs,
  so PowerShell that has never run on Windows is not pushed for CI to judge:
  run both hosts on the Windows VM, or on a physical Windows machine when the VM's host is leased
  (the route is in the `windows` branch's `docs/development-pitfalls.md`),
  then push. Linux: push the fix to a scratch branch, run
  `gh workflow run test.yml --ref <branch>` and push `linux` only after its
  `arch` and `aarch64` jobs pass, then delete the branch; the maintainer's Linux test box is only
  for what that workflow cannot run (maintainer 2026-11-30). When the test reaches into a
  helper the fix introduced (Pester extracting a function from the script),
  restoring the old file fails the whole test file at discovery, which proves
  nothing; break only the judged condition in the new code instead and check
  that exactly that `It` fails. The first run's junction test was proven that
  way after the fact (draft PR #1754).
- Every fix diff that touches a deletion, privilege, install or update path gets
  a second review by an agent that sees only the diff, the requirement and the
  files to read, before it is pushed. On 2026-11-10 that review found the worst
  miss on each branch after the fixing agent's own tests were green: a
  `COREPACK_HOME=~/Documents` cache root on Linux, "changes nothing" snapshots
  that skipped every file on Windows, and a history condenser that disagreed
  with the old parser in GBK and Shift-JIS locales on macOS.
- Agent reports are leads. Before integration, read each agent's deviations from its
  brief and accept or undo each one, verify every "this does nothing" or "baseline
  already fails" claim yourself, and close each agent's "not done / outside my
  files" list in the integration commit. In the first run one agent called
  `opt_diag_memory_pressure` a no-op (it prints a warning) and three reported
  `/private/tmp` false reds as baseline failures.
- Items marked "needs maintainer: no" are fixed in the run that reports them once
  the maintainer approves the batch; only items waiting on a decision carry over in
  Open, each with the question it waits on.
- Commit identity and push follow the global Git Safety rules; contributor PRs
  keep their own review path.
- After pushing any branch, inspect required CI through structured status and
  conclusion at its exact remote SHA. Native fixtures supplement this check;
  cancelled or absent jobs do not count as passing.
- An approved rule compression or split follows `references/rule-compression.md`; its second-agent meaning
  review is part of the fix, since the mechanical gates passed while 73 real losses remained (2026-10-17).
- Prepend the run to `docs/weekly-audit.md` (audited and landed commits per
  branch, next window, rule volume, fixed / decided / open) in the last `main` commit of the
  run.

## Output

The report, then after landing: commits per branch, push status, worktree
leftovers, each finding's state (fixed and verified / decided not to fix with
reason / blocked and what is missing), and each branch's base commit for next
week's window, all also written to `docs/weekly-audit.md`.
