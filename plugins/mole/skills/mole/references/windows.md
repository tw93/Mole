# Mole CLI (Windows)

Written against Mole CLI (Windows) 1.48.0. `mo analyze --json` and `mo uninstall --list` arrived in 1.37.0; on 1.36.0 or older fall back to `mo status --json`, `mo history --json` and `mo clean --dry-run`.

## Install

```powershell
scoop install mole
```

Without Scoop, point the user to https://github.com/tw93/Mole/tree/windows#quick-start and let them run it; never pipe a download into a shell yourself. Script installs need Git (and Go if building native tools). Works in Windows PowerShell 5.1 and PowerShell 7; winget/Scoop installs update and remove through that package manager.

## Commands

| Command | Without a console (agent) | Who runs the real thing |
|---|---|---|
| `mo analyze --json [path]` | Read-only JSON | Agent |
| `mo status --json` / `mo status --watch --interval=1s` | Read-only JSON / NDJSON (use `=`, which 1.36.0 and older also parse) | Agent |
| `mo history --json --limit N` | Read-only JSON, N is 1-200 | Agent |
| `mo uninstall --list` | Read-only JSON app inventory | Agent |
| `mo clean --dry-run` | Preview, writes path list | Agent |
| `mo clean` | **Starts immediately, no confirmation.** User-level cleanup only | Agent after consent |
| `mo clean --system` | Needs an Administrator PowerShell for preview too (without it, `--dry-run` shows user-level only) | User in elevated PowerShell: `mo clean --system --dry-run`, then `mo clean --system` |
| `mo clean --game-media`, `mo clean --gpu-shaders` | Opt-in: game media older than 90 days; GPU shader caches rebuilt on launch | Agent after consent, only when requested |
| `mo optimize --dry-run` | Preview of maintenance tasks | Agent |
| `mo optimize` | **Starts immediately, no confirmation.** Ends with a y/N prompt for System File Checker (takes minutes) | Agent after consent; SFC is user's choice in their console |
| `mo purge --dry-run` | 1.44.0+: previews every project and exits 0 without a console (1.43.0 and older need a console) | Agent |
| `mo purge` | Selection list + y/N confirmation | User |
| `mo installer --dry-run` | 1.45.0+: previews `.msi` installers in Downloads >= 14 days old (all off-console; selection list with one) | Agent |
| `mo installer` | 1.45.0+: selection list + y/N; chosen files go to Recycle Bin | User |
| `mo uninstall --dry-run` | 1.44.0+: prints app inventory and exits 0 off-console; opens list naming each uninstaller with one | Agent |
| `mo uninstall` | Selection list, then each app's uninstaller | User |
| `mo clean --whitelist` | Opens whitelist in Notepad and waits | User, or edit file below |
| `mo purge --paths` | Interactive editor | User |

- **Uninstall:** takes no app name. After `--list`, give the user the `name` to pick (list supports type-to-search) and suggest `mo uninstall --dry-run` first. Vendor uninstallers decide what they delete inside their install folder (warn about game libraries or local saves). There is no `--yes` and no `slim` command on Windows.
- **Elevation:** the user opens an elevated PowerShell ("Run as administrator"); the agent never elevates. A separate admin account has its own `%USERPROFILE%`, whitelist, logs and path list.

## What can be undone

- `mo clean`, `mo purge` and `mo optimize` delete permanently. `mo clean` never empties the Recycle Bin.
- `mo uninstall` runs the vendor uninstaller, then moves any verified leftover install folder to the Recycle Bin.
- Interactive `mo analyze` deletes and `mo installer` move chosen files to the Recycle Bin.
- `mo purge` removes offline-rebuildable build output (`target`, `build`, `dist`) and redownloadable dependencies (`node_modules`, `venv`); Git-tracked content and nested repos are kept.

## JSON surfaces

**`mo analyze --json [path]`.** Put `--json` before the path (e.g. `mo analyze --json D:\`). Returns `{scan_status, path, overview, total_size, total_files, large_files[], entries[]}` (same schema and `complete`/`partial`/`unavailable` semantics as macOS). Without a path, `overview: true` and `path` is empty; read `overview`, not `path`. `insight: true` marks heavy areas (old Downloads, Temp, package caches); `cleanable: true` requires a `CACHEDIR.TAG` and is never set on folders `mo clean` already covers.

**`mo status --json`.** Returns `{health_score, health_score_msg, cpu, memory, disks[], disk_io, network[], batteries[], top_processes[], ...}`. In `top_processes`, `cpu` is percent of one logical CPU (can exceed 100) and `memory` is percent of physical RAM. No temperature or fan readings exist on Windows; say so rather than guessing. Bound `--watch` (e.g. `mo status --watch --interval=1s | Select-Object -First 10`).

**`mo history --json --limit N`.** Returns `{logs.operations, limit, sessions[], operations[]}`. Sessions hold `{command, run_id, started_at, operation_count, actions}`; operations hold `{timestamp, command, run_id, action, path, detail}` with lowercase `action` (`removed`, `recycled`, `uninstalled`, `skipped`, `failed`). Dry runs write nothing. Log path is `%USERPROFILE%\.config\mole\operations.log`; `MO_NO_OPLOG=1` disables logging.

**`mo uninstall --list`.** When stdout is redirected, prints a JSON array of `{name, id, source, version, publisher, path, size, size_bytes}` (`source`: `Registry`/`WindowsStore`; `size_bytes` is null when `Unknown`). Reuses a 24h cache; `--rescan` refreshes it.

**`mo clean --dry-run` path list.** Written to `%USERPROFILE%\.config\mole\clean-list.txt` (snapshot only; real run rescans).

## Protecting a path

`%USERPROFILE%\.config\mole\whitelist.txt` holds one full path or wildcard pattern per line (`#` comments, case-insensitive) and applies to every removing command. Creating it does not replace built-in defaults, so you may create or append after consent. Write UTF-8 with BOM (`Add-Content -Encoding UTF8` in PowerShell 5.1) and ensure the last line ends with a newline. Directory entries protect all descendants; an unreadable file keeps every target. Confirm with a fresh `mo clean --dry-run`.

## Gotchas

- Use `--debug` only when diagnosing a silent skip or no-op.
- Run `mo update` or `mo remove` (`mo remove --dry-run` previews in 1.44.0+) only when asked.
