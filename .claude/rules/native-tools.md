---
paths:
  - "cmd/**"
  - "lib/core/tui_binaries.ps1"
  - "mole.ps1"
  - "install.ps1"
  - "quick-install.ps1"
  - "bin/analyze.ps1"
  - "bin/status.ps1"
  - "bin/update.ps1"
  - "tests/Router.Tests.ps1"
  - "tests/InstallLifecycle.Tests.ps1"
---

# Go TUIs, launchers and native tool refresh rules (Mole CLI (Windows))

Moved verbatim from the Compatibility and Release sections of `AGENTS.md` on 2026-12-04; the cross-cutting Compatibility contract (PowerShell 5.1, `mo.exe` host fallback, encoding, Go toolchain pin) stays there and applies here too.

- Analyze keeps every directly browsable child through live completion, cache returns and filtering. Recursive child summaries may remain bounded, but entering one must refresh it before claiming complete results. Restoring a selected path also clamps its viewport. Scan-time path indexes are invalidated after reorder, deletion, cancellation and completion; the existing display tick batches sorting/filtering without dropping completed results or cache updates. Locked by `cmd/analyze/directory_browsing_test.go` and `cmd/analyze/live_update_test.go`.
- Analyze registers scan identity before asynchronous dispatch and accepts only the current request, including when two requests use the same path. A deletion in progress ignores further action keys while retaining quit. Locked by `cmd/analyze/lifecycle_test.go`. Its Windows recycle guard also checks protected descendants and path identities immediately before the sink; incomplete walks keep the selection. A directory name alone is not proof it is cleanable; retain only explicit cache-tag evidence for that hint.
- Analyze sizes files by what they occupy (`cmd/analyze/disk_size.go`): an online-only cloud placeholder (RECALL_ON_OPEN, or RECALL_ON_DATA_ACCESS with OFFLINE) counts 0 with no call; partly downloaded placeholders, sparse and NTFS-compressed files use `GetCompressedFileSizeW`, capped at the length. Every other file keeps the listing's length with no extra call. Locked by `cmd/analyze/disk_size_test.go` and `disk_size_windows_test.go`.

The installed `.cmd` launcher keeps PowerShell's `-File` invocation. Resolve a PATH-provided pwsh through CMD's explicit PATH search, without embedding a non-ASCII host path in the ASCII batch or searching the caller's working folder; keep the shortcut's concrete host path separate. That call binds `--debug` to the router's common `Debug` parameter; translate it back into the existing command arguments before loading modules, and suppress PowerShell's own debug stream. The native launcher uses quoted argument literals with `-Command`. Verify both call shapes create a fresh session log; `tests/Router.Tests.ps1` locks them.

Parsed command arguments are data: do not strip literal quote characters a second time. Propagate native TUI exit codes and reset stale native status for help-only calls. Status proxy rendering never falls back to raw environment or registry values, which may contain credentials.

- Source updates refresh both native tools. First use with a missing binary in a source install checks the same source equivalence. A verified release binary may replace them only when the relevant local source matches that release; otherwise build the current source into a temporary output and retain the previous binary on failure. Report failure when the refresh cannot complete. One exception: when a clean source cannot build its tool, it uses the newest verified release in HEAD's history (at most three tags, newest first, so a version bump whose release is not out yet takes the previous one), over an existing copy too, and says so in one line; every `cmd/` commit after a tag otherwise left Go-less fresh installs without status and analyze and failed every later `mo update` until the next release (mail report 2026-11-12, V1.44.0-windows). Uncommitted edits to the tool, a HEAD outside every tag's history and Git overrides keep the build-only rule, and a checksum mismatch stops instead of trying an older release. Locked by `tests/InstallLifecycle.Tests.ps1`.
