# Mole CLI (macOS)

Written against Mole 1.78.0. Check `mo <command> --help` if a flag is rejected on an older install.

## Install

```bash
brew install mole
```

Without Homebrew, point the user to https://github.com/tw93/Mole#quick-start and let them run it; never pipe a download into a shell yourself. Always run as the normal user, never `sudo mo …` (Mole refuses root and prompts for sudo itself when needed).

## Commands

| Command | Without a terminal (agent) | Who runs the real thing |
|---|---|---|
| `mo analyze --json [path]` | Read-only JSON | Agent |
| `mo status --json` / `mo status --watch --interval 1s` | Read-only JSON / NDJSON | Agent |
| `mo history --json --limit N` | Read-only JSON, N is 1-200 | Agent |
| `mo uninstall --list` | Read-only JSON app inventory | Agent |
| `mo clean --dry-run` | Preview, writes path list | Agent |
| `mo clean` | **Starts immediately, no confirmation.** Runs user-level cleanup; system-level runs only with an already-cached sudo session, otherwise skipped | Agent after consent, or user for full run including system caches |
| `mo optimize --dry-run` | Preview of maintenance tasks | Agent |
| `mo optimize` | **Starts immediately, no confirmation.** Admin tasks skipped without cached sudo | Agent after consent, or user |
| `mo purge --dry-run` | Preview of project artifacts | Agent |
| `mo purge --yes` | Removes all eligible candidates unattended; without `--yes` a non-terminal run refuses | Agent only after consent to that exact list |
| `mo uninstall --dry-run <name>` | Prints removal plan, exits 0 ("Dry run complete"). Mole 1.61.0 and older exit 1 ("Uninstall confirmation needs an interactive terminal"); nothing removed either way | Agent |
| `mo uninstall <name>` | Refuses without a terminal | User |
| `mo installer --dry-run` | Preview of `.dmg`, `.pkg`, `.iso`, `.xip`, `.zip` installers | Agent |
| `mo installer` | Selection list (non-terminal only lists installers) | User |
| `mo slim --dry-run` | Lists universal apps and removable Intel code | Agent |
| `mo slim` | Non-terminal only lists apps | User |
| `mo clean --whitelist`, `mo optimize --whitelist`, `mo purge --paths` | Interactive editors | User |
| `mo clean --external <volume>` | Removes `.DS_Store`, `._*`, `.TemporaryItems` on a mounted external volume (never its Trash); preview with `--dry-run` | Agent after consent |

- **Uninstall arguments:** pass `uninstall_name` from `--list`, one or more (`mo uninstall slack zoom`). When two apps share a name, pass the full path from `--list` instead, such as `/Applications/Slack.app` (from 1.78.0). Never suggest `--permanent` unless the user asks to bypass the Trash.
- **Admin access:** never run `sudo`. When a preview shows system items needing sudo, let the user choose before running: either they run `mo clean` / `mo optimize` in their terminal (covers both levels in one pass) or you run user-level only. Do not run both.
- **Purge:** takes no path argument (`mo purge --help` shows scanned roots; `mo purge --paths` edits them). `--yes` skips artifacts with file activity in the last 7 days, unverified activity, or cloud-synced roots. For selective cleanup, hand the user `mo purge`.
- **Uninstall personal data:** data under the app's own identifier starts selected and name-matched data stays kept (1.75.0 and older keep all personal data). `--with-data` selects all (except held-back browser/VM/game/App Group stores); `--keep-data` selects none. Show both "Personal data to remove" and "Personal data kept" lists from the dry run, and ask the user to quit running apps first.

## What can be undone

- `mo clean`, `mo purge`, `mo installer` and `mo optimize` delete permanently.
- `mo uninstall` moves apps and leftovers to the Trash unless `--permanent` is passed. `mo slim` moves the original app to the Trash after verifying code signing and Gatekeeper; an app update restores the Intel slice.
- `mo purge` removes offline-rebuildable build output (`target/`, `build/`, `dist/`, `.next/`) and redownloadable dependency directories (`node_modules/`, `Pods/`, `venv/`, `vendor/`). Say which kind each candidate is. Authored content is protected; unverified probes keep the target.
- `mo clean` empties `~/.Trash` unless protected in `mo clean --whitelist`. Mention this in every clean preview.

## JSON surfaces

**`mo analyze --json [path]`.** Put `--json` before the path (1.76.0 and older ignore a flag after it). Returns `{scan_status, path, overview, total_size, total_files, duration_ms, large_files[], entries[]}` (`duration_ms` from 1.77.0) where `large_files` has `{name, path, size}` and `entries` has `{scan_status, name, path, size, is_dir, insight, cleanable, last_access}` (bytes). `scan_status` is `complete`, `partial` (lower bound) or `unavailable` (unknown, not zero). Without a path it scans overview locations; `insight: true` marks heavy areas (e.g. iOS backups) and `cleanable: true` marks recognized caches. From 1.77.0 several paths print one JSON object per line, a failed path as `{path, error}`, and the run exits 1 if any failed.

**`mo status --json`.** Returns `{health_score, health_score_msg, cpu, memory (with pressure), disks[], disk_io, network[], batteries[], thermal, top_processes[], trash_size, trash_approx, zombie_count, zombie_parents[], ...}` (`trash_approx` is true when the 2s `~/.Trash` walk timed out or hit unreadable entries). Auto-switches to JSON off a TTY, but pass `--json` anyway. Bound `--watch` (e.g. `mo status --watch --interval 1s | head -n 10`; macOS lacks `timeout`).

**`mo history --json --limit N`.** Returns `{logs, limit, sessions[], deletions[]}`. Sessions carry `{command, run_id, attribution, started_at, ended_at, items, size, operation_count, failed_tasks, actions}`; preview sessions are `<command>-dry-run`, and `attribution: ambiguous` marks older untagged markers. Deletions carry `{timestamp, mode, status, size_kb, path}` (`mode`: `permanent`/`trash`; `status`: `ok`, `dry-run`, or a skip/failure reason). Match paths by prefix; control bytes are escaped (`\n`, `\r`, `\t`, `\xHH`). For older entries, read the tab-separated deletions log named in `logs`.

**`mo uninstall --list`.** Off a TTY prints a JSON array of `{name, bundle_id, source, uninstall_name, path, size}` (`source`: `App`/`Homebrew`). Pass `uninstall_name` to `mo uninstall`.

**`mo clean --dry-run` path list.** Candidate paths are written to `~/.config/mole/clean-list.txt` (snapshot only; real run rescans). Other previews print to the terminal.

## Protecting a path

`~/.config/mole/whitelist` holds clean protections (one path per line; `~` and `$HOME` expand, `#` comments, `..` rejected) and `~/.config/mole/whitelist_optimize` holds optimize protections. If the file already exists, append after consent. If it does not exist, do not create it (an existing file replaces optional default protections): ask the user to run `mo clean --whitelist` and press Enter once to save defaults, then append. Confirm with a fresh `mo clean --dry-run`. An unreadable whitelist stops `clean`, `purge` and `optimize`.

## Gotchas

- Use `--debug` only when diagnosing a silent skip or no-op, not by default.
- `mo clean` removes leftovers of already-removed apps, never installed apps (use `mo uninstall`).
- Single-item skips and timeouts appear in `--debug` and the operations log, not the summary; do not retry by hand.
- Run `mo update` or `mo update --nightly` only when explicitly asked.
