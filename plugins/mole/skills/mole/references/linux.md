# Mole CLI (Linux)

Written against Mole CLI (Linux) 0.12.0. Lines marked "from 0.12.0" are missing in 0.11.0 and older; check `mo --version` first.

## Install

There is no package. Point the user to https://github.com/tw93/Mole/tree/linux#install and let them run it; never pipe a download into a shell yourself. It installs into `~/.local/share/mole` without sudo.

Run Mole as the user who owns the files, never `sudo mo …`. On a server where the user signs in as root (from 0.12.0), Mole works inside `/root` only: `mo clean` prints the system commands instead of running them, and `mo uninstall` and `mo optimize` refuse. 0.11.0 and older refuse root.

## Commands

| Command | Without a terminal (agent) | Who runs the real thing |
|---|---|---|
| `mo analyze --json [path]` | Read-only JSON | Agent |
| `mo status --json` / `mo status --watch --interval 1s` | Read-only JSON / NDJSON | Agent |
| `mo history --json --limit N` | Read-only JSON, N is 1-200 | Agent |
| `mo uninstall --list` | Read-only JSON app inventory | Agent |
| `mo clean --dry-run` | Preview on stdout | Agent |
| `mo clean` | **Starts immediately, no confirmation.** Package cache and journal are skipped without sudo | Agent after consent, or user for a full run |
| `mo clean --gpu-shaders` | Also GPU shader caches, which games compile again on launch | Agent after consent, only when requested |
| `mo purge --dry-run` | Preview of project build output | Agent |
| `mo purge --yes` | Removes everything eligible that is older than 7 days; without `--yes` it refuses | Agent only after consent to that exact list |
| `mo purge` | Selection list | User |
| `mo purge --paths` | Lists the scanned folders; edits them in a terminal | Agent to read, user to edit |
| `mo optimize --dry-run` | Preview of maintenance and problems found | Agent |
| `mo optimize` | **Starts immediately, no confirmation.** No sudo | Agent after consent |
| `mo uninstall --dry-run <name>` | Prints the removal plan | Agent |
| `mo uninstall <name>` | Needs a terminal; the package manager asks too | User |
| `mo clean --whitelist` | Interactive editor | User |

- **Uninstall:** pass `uninstall_name` from `--list`. Leftover settings and data stay unless selected.
- **System items:** `sudo` is only for the package cache, the journal and package removal. Let the user run those in their terminal.

## A server filled up by coding agents

Bots and coding agents leave checkouts, dependencies and temp folders behind. Work in this order and stop when there is enough space:

1. `mo analyze --json`, then `mo analyze --json <path>` on the largest entries, to see where the space is.
2. `mo clean --dry-run`. From 0.12.0 a server's own `node` process no longer keeps the npm cache from being cleaned, and pnpm's store is pruned with `pnpm store prune`. uv and pnpm keep what existing projects use; on btrfs, XFS and bcachefs the pnpm store is left alone.
3. `mo purge --dry-run` for `node_modules`, `.venv`, `target` and other build output. A project a process works in, and anything touched in the last 7 days, stays. Projects outside the default folders need `mo purge --paths` or a line in `~/.config/mole/purge_paths` (one folder per line) after consent; that file replaces the defaults, so include them.
4. The "Not cleaned" section of the clean preview. Mole never removes these, and neither do you without a decision per item:
   - **Agent worktrees** (from 0.12.0) can hold the only copy of someone's work. In the repository run `git worktree list`, and in each worktree `git status --short` and `git log --oneline HEAD --not --remotes`. Show the user what is unsaved or unpushed; after consent use `git worktree remove <folder>`, never `--force`.
   - **Large folders in `/tmp`** (from 0.12.0): name the tool that made them and ask whether it still runs.
   - **OpenCode's database** (from 0.12.0) is the chat history. Leave it alone.
   - **Docker and Podman:** show `docker system df`. Images and build cache can be rebuilt; volumes hold data, so never suggest removing volumes to save space.
5. To keep it from filling up again, suggest pnpm or uv for new projects, since both share one copy of each package between projects. Do not convert existing projects unless asked, and do not set up scheduled cleanup unless asked.

## What can be undone

- `mo clean`, `mo purge` and `mo optimize` delete permanently. `mo clean` also empties the Trash; mention it in every clean preview.
- `mo uninstall` moves leftovers to the Trash; the package itself is removed by its package manager. Snap keeps a snapshot for 31 days.
- Deletes in interactive `mo analyze` go to the Trash.

## JSON surfaces

**`mo analyze --json [path]`.** Put `--json` before the path. Returns `{scan_status, path, overview, total_size, total_files, large_files[], entries[]}` in bytes; `partial` is a lower bound and `unavailable` is unknown, not zero. Network and container mounts are not scanned.

**`mo status --json`.** Returns `{health_score, health_score_msg, cpu, memory, disks[], network[], batteries[], thermal, top_processes[], top_apps[], trash_size, zombie_count, zombie_parents[], ...}`. Many zombies under one parent mean a bot that does not reap its children; name the parent. Bound `--watch`, for example `timeout 10 mo status --watch --interval 1s`.

**`mo history --json --limit N`.** Returns `{logs, limit, sessions[], operations[]}`. Operations hold `{timestamp, command, run_id, action, path, detail}` with lowercase `action` (`removed`, `trashed`, `rebuilt`, `skipped`, `failed`). Dry runs write nothing. The log is `~/.local/state/mole/operations.log`.

**`mo uninstall --list`.** Off a terminal prints a JSON array of `{name, uninstall_name, source, kind, size, size_kb, last_used, last_used_epoch}`.

## Protecting a path

`~/.config/mole/whitelist` holds one entry per line for `mo clean`: a path or glob starting with `/` or `~`, or a rule's name exactly as clean prints it (such as `Trash`). `#` starts a comment. There are no default entries, so you may create or append after consent. An unreadable file stops `clean`. Confirm with a fresh `mo clean --dry-run`.

## Gotchas

- "skipped while … is running" is Mole's answer; ask the user to stop that program and preview again.
- On btrfs with snapshots, removed packages free space only as snapshots rotate; Mole says so.
- Run `mo update` or `mo remove` only when asked.
