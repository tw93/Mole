# Mole CLI (Linux) Agent Guide

This is the `linux` branch of `tw93/Mole`: **Mole CLI (Linux)**, a terminal cleaner for Linux desktops used by developers. It is developed like the `windows` branch (Mole CLI (Windows)): its own code, its own tests, its own release tags. Nothing here is shared with `main` (Mole CLI (macOS)) at runtime; the Go TUIs under `cmd/` were forked from `main` at the branch point and evolve independently. Rules, product values and safety contracts transfer by deliberate re-implementation, recorded in `SYNC.md`, never by importing macOS code (maintainer 2026-11-01: the two platforms clean different things and shared code breaks easily).

Status: released; every version and what it was verified on is in `docs/ledger.md` and `SYNC.md`.

Records: `docs/ledger.md` (decisions, releases, verification, measurements, open items), `docs/oss-research.md` (what was learned from which open-source tool), `SYNC.md` (rows against the macOS and Windows CLIs). Study clones and raw notes are in the ignored `.artifacts/`.

## Rules

Area rules live in `.claude/rules/<area>.md`; each starts with `paths:` frontmatter, and Claude Code injects it only when a session touches matching files. **Codex and other runtimes that do not auto-load `.claude/rules` must open the matching file from this table before editing that area.**

| Rule | Covers |
| --- | --- |
| `.claude/rules/clean-uninstall.md` | Exact ownership (clean's cache allowlist, rule selectors, whitelist, redirected caches; uninstall leftovers and protected data), running-owner probes, uninstall's package-manager removal |
| `.claude/rules/purge-optimize.md` | `mo purge` targets, in-use detection and its sink; `mo optimize` actions and report-only items |
| `.claude/rules/analyze-status.md` | Analyze volumes, mounts, snapshots and hardlinks; Status sysfs and procfs readers and health scoring |
| `.claude/rules/install.md` | `install.sh`, `mo update` (stable and `--nightly`), the update notice, `mo remove` |
| `.claude/rules/release.md` | Tags, the draft release workflow, publishing without becoming `releases/latest`, release reactions; read it before any tag or publish, since no file edit triggers it |
| `.claude/rules/test-machines.md` | The Omarchy VM, real btrfs + snapper, end-to-end runs on the devbox; read it before any test on Omarchy, btrfs or the devbox |

## Product names

Use **Mole Mac**, **Mole for Windows**, **Mole CLI (macOS)**, **Mole CLI (Windows)** and **Mole CLI (Linux)** exactly. Never an unqualified "CLI" or "Linux version" where the product is ambiguous.

## Scope

Seven commands: `clean`, `uninstall`, `optimize`, `analyze`, `status`, `purge`, `history`, plus `update` and `remove` for Mole itself (`completion` stays out).

- First target: Omarchy (Arch + Hyprland, Wayland). Other Arch-based systems come along. Debian and Ubuntu are covered since 0.4.0 (apt and Snap in clean, optimize and uninstall); Fedora's dnf comes later, and there the package-manager items simply do not appear while user-level features work.
- `clean` includes `--gpu-shaders` and `--debug` session logs; every mutating command writes `~/.local/state/mole/operations.log` for `mo history`.
- Not built: GUI, paid tier, background agents, schedulers, notifications, package upgrades, `autoremove`, emptying whole package caches, kernel removal, CPU governor / EPP / turbo / `platform_profile` / sysctl / `drop_caches` tuning. When TLP, power-profiles-daemon, tuned or auto-cpufreq is active, Mole only reports it.

## Safety contract

Every rule below is a requirement of the shipped code; each needs a test before code that relies on it ships.

- **No root path deletion.** Mole never runs `rm`, `find -delete` or a move on an arbitrary path as root. Root-level cleanup happens only through the distribution's own command with a bounded scope: `paccache -rk2` (never `-rk0` or `pacman -Scc`), `apt-get autoclean` (only package files apt can no longer download; never `apt-get clean`, and skipped while apt, dpkg or unattended-upgrade runs, since apt's lock files exist either way), `journalctl --vacuum-time=` with a retention floor (never `--vacuum-size=1`), and in uninstall `flatpak uninstall` of the one system or custom-installation app the user picked. Package-manager locks (`/var/lib/pacman/db.lck`) present means the item is skipped. Snap's disabled revisions are what `snap revert` rolls back to, so like the second version paccache keeps they are only reported, with `sudo snap remove <name> --revision=<rev>`. On a btrfs subvolume that a readable snapper config snapshots (`mole_snapshot_state`, no root), clean still runs paccache but shows its bytes as freed as snapshots rotate and leaves them out of the freed total, and uninstall adds one summary line for removed packages; a probe that cannot tell claims nothing, and Timeshift is not detected. Its banned forms are held by `scripts/check_source_bans.py`.
- **Trash by default, XDG spec.** User files go to `$XDG_DATA_HOME/Trash` (default `~/.local/share/Trash`): write `info/<name>.trashinfo` with `O_EXCL` first to reserve the name, then rename into `files/`, and roll back the info file if the rename fails. Items on another filesystem go to that filesystem's `$topdir/.Trash-$uid` or are refused; never copy a tree across devices and delete the source. `gio trash` is a fallback, not the primary path. Permanent deletion is an explicit choice. Purge's sink, `mole_remove_artifact`, removes only folders the user picked in its review list (or old ones under `--yes`), after `mole_artifact_path_ok` checks the reviewed device:inode, the physical scan root, no symlinked parent, ownership and that no mount point sits at it or anywhere inside it. One sink each: `internal/xdgtrash` (reached from bash through `bin/trash-go`, from analyze directly) for user files and uninstall leftovers, and `mole_remove_cache` in `lib/core/delete.sh` for the children of an allowlisted cache root in `lib/clean/rules.sh`, which are removed directly because moving a cache to the Trash frees nothing. Both direct sinks refuse a path with a mount point at or below it in `/proc/self/mountinfo` (`mole_mount_within`), and refuse when that table cannot be read; clean's sizing pass reads one snapshot of it per rule (`mole_mount_snapshot`), the sinks read it again right before `rm`: `rm --one-file-system` and an `st_dev` comparison miss a bind mount from the same filesystem, so `rm` would walk into it and delete the bound folder's real files (reproduced 2026-11-20 on ext4 with `unshare -rm`). Locked by the bind-mount cases in `tests/delete.bats` and `tests/purge.bats`. Emptying the Trash is part of `clean`. A Trash move counts only on the helper's own `ok` line per path; a helper that cannot run is a failure, never a completed move.
- **Exact ownership only**, **Running owners block deletion** and **Uninstall delegates removal of the package to its owner**: the full contracts are in `.claude/rules/clean-uninstall.md`; read it before changing clean rules, uninstall, an owner probe or a cache sink.
- **Never touched:** live logs in `/var/log`, package databases and their locks, `~/.cache/doc` (Flatpak document portal), model stores (`~/.ollama`, `/var/lib/ollama`, `~/.cache/huggingface`, `~/.cache/lm-studio`) unless the user picks them in a review list, the browsers automation tools install and run (`~/.cache/ms-playwright`, `~/.cache/Cypress`, `~/.cache/puppeteer`), mount points, `/boot /usr /bin /sbin /lib* /etc /var/lib /proc /sys /dev /run /nix/store`.
- **No environment overrides for system targets.** Locations that pick what uninstall offers, what clean removes or what runs under sudo (`MOLE_SYS_APPS_DIR`, `MOLE_SNAP_DESKTOP_DIR`, `MOLE_SNAP_SNAPS_DIR`, `MOLE_PACMAN_DBPATH`, `MOLE_DOCKER_SYSTEM_SOCKETS`, `APT_ARCHIVES_DIR`, `SNAPD_SNAPS_DIR`) are plain globals set when the library loads, never read from the environment; tests that source the library reassign them. Only the XDG variables, `CARGO_HOME` and `COREPACK_HOME` come from the environment, and only through the checks in `.claude/rules/clean-uninstall.md`. Tuning is not an environment variable either: `MO_PURGE_PROBE_TIMEOUT`, `MO_PURGE_WALK_TIMEOUT` and `MOLE_NO_UPDATE_CHECK` shipped without a recorded reason and were removed (maintainer 2026-11-10); the purge timeouts are fixed globals and the update notice has no switch. Its banned forms are held by `scripts/check_source_bans.py`.
- **Dry-run and log.** Every destructive command has a dry-run that lists exactly what the real run would touch, and every change appends one operations.log row.
- **Parse structure, not words.** Run external tools with `LC_ALL=C` before parsing their output, prefer exit codes and machine formats (`findmnt -J`, `--porcelain`), and never match localized error text: the Omarchy test VM runs in Chinese and `du` prints 「权限不够」.
- **GNU tools only.** This branch targets GNU coreutils and findutils; no BSD spellings (`stat -f`, `find -flags`, `du -I`, `sed -i ''`). Its banned forms are held by `scripts/check_source_bans.py`.
- **Refuse root.** Mole runs as the desktop user and asks for sudo only for the bounded root items above and in `.claude/rules/clean-uninstall.md`. It asks once, before work starts, on Mole's own line (`mole_sudo_ready`: a purple arrow `Password:` passed to `sudo -p`, so sudo and PAM still read the password and Mole never holds it); a failed or cancelled prompt is not asked again in the same run (the remaining sudo items are skipped on one line); clean offers Enter continue, Space skip, ESC cancel like Mole CLI (macOS), and any other key is someone typing the password early: the keys already typed are dropped so none reach the shell, and sudo's prompt follows as for Enter; Space and ESC or q drop what was typed after them too (`tests/clean_sudo_gate_pty.py`), a keepalive spans the run, and `mole_sudo_end` drops only a timestamp Mole created. Outside a terminal it never prompts. Maintainer 2026-11-01: sudo's bare `[sudo] password for` appearing after the cleanup read as broken.

## Test environment

- Devbox (a Debian 12 container among the maintainer's Linux test machines, configured outside the repository): run tests as the non-root user `mole` (`su mole -c "bats ..."`), since Mole refuses root. Go runs on the Mac: build with `GOOS=linux` (or `go test -c`) and execute the binary there.
- Bash tests: `tests/*.bats` (bats 1.x), each test in its own HOME with fakes for `flatpak`, `pgrep` and the Trash helper first on PATH. Run `bats tests/` as a normal user after `make build`.
- Guidance gates: `scripts/check_guidance_budget.py` (size ceilings, `paths:` globs, every rule in the table above) and `scripts/check_source_bans.py` (`--self-test`), run by `tests/guidance.bats` inside `bats tests/`.
- CI: `.github/workflows/test.yml`, Linux runners only: shellcheck, `go test ./cmd/... ./internal/...` and bats inside an `archlinux` container as the user `mole`. No macOS jobs on this branch. `.github/workflows/real-tools.yml` runs Flatpak and Snap against the real tools on a stock Ubuntu runner, only when clean, uninstall or delete code changes (each run pulls about 2 GB from flathub). Traps it hit: flatpak pins an explicitly installed runtime, so `--unused` keeps it (the job unpins it, as a dependency-installed runtime is); under `set -e` a `! cmd` line never fails the step, so negative checks use `if cmd; then exit 1; fi`; and giving `mo` a pty for flatpak's prompt opens Mole's own leftover picker and hangs, so every `mo` call runs under `timeout` with `< /dev/null`.

## Releases

No tag, release or announcement without the maintainer's explicit go-ahead. Before tagging, publishing a draft or adding release reactions, read `.claude/rules/release.md` (tag shape, the draft workflow, the only publish command that keeps a macOS tag as `releases/latest`, reactions); no file edit triggers it.

## Git

- Work on `linux` in a dedicated checkout of this branch; never merge `main` into it or `linux` into `main`.
- Commits by `Tw93 <hitw93@gmail.com>`, lowercase type prefixes, body explains why and how it was verified, no AI attribution trailers.
