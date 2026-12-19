<div align="center">

<img src="Icons/Void.iconset/icon_256x256.png" alt="Void icon" width="128" />

# Void

**Deep clean, uninstall, optimize, analyze disk and monitor your Mac — in a native Liquid Glass app.**

[![Build](https://github.com/PandaUprising/Void/actions/workflows/build.yml/badge.svg)](https://github.com/PandaUprising/Void/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/PandaUprising/Void?display_name=tag)](https://github.com/PandaUprising/Void/releases)
[![Downloads](https://img.shields.io/github/downloads/PandaUprising/Void/total)](https://github.com/PandaUprising/Void/releases)
![macOS 15.4+](https://img.shields.io/badge/macOS-15.4%2B-000000?logo=apple)
![Apple Silicon](https://img.shields.io/badge/arch-arm64-3b6f9f)
![Swift 6](https://img.shields.io/badge/Swift-6-f05732?logo=swift&logoColor=white)
[![Licence](https://img.shields.io/badge/licence-GPL--3.0-blue)](LICENSE)

</div>

Void is a fork of [Mole](https://github.com/tw93/Mole) with a new name, a new
icon, its own violet Liquid Glass app, and its own build and release workflow.

It keeps Mole's engine: the shell libraries and Go helpers that find caches,
leftover app data, old installers and big project folders. On top of that it
adds **Void.app**, a native macOS window that runs the engine and shows what
it is doing.

| | |
|---|---|
| **App** | Void.app — macOS 15.4+ on Apple Silicon, SwiftUI |
| **Engine** | `void` (alias `vo`) — macOS 12+, Apple Silicon and Intel |
| **Theme** | Liquid Glass on macOS 26+, material fallback on older macOS |
| **Licence** | GPL-3.0 (inherited from Mole) |

## Contents

- [Features](#features)
- [Install](#install)
- [The app](#the-app)
- [The Liquid Glass theme](#the-liquid-glass-theme)
- [The CLI](#the-cli)
- [Safety](#safety)
- [Project layout](#project-layout)
- [Releases](#releases)
- [Credits and licence](#credits-and-licence)

---

## Features

- **Clean** — caches, logs, temporary files and leftovers from apps that are
  already gone.
- **Uninstall** — removes an app together with its preferences, launch agents
  and support files. Deleted files go to the Trash by default.
- **Optimize** — refreshes caches and services and repairs safe maintenance
  items.
- **Analyze** — an interactive disk explorer with a JSON mode for scripts.
- **Purge** — project build artifacts such as `node_modules`, build folders
  and old virtual environments.
- **Installer** — old `.dmg`, `.pkg`, `.iso`, `.xip` and `.zip` files.
- **Slim** — removes Intel code from universal apps to save space.
- **Status** — a live dashboard of CPU, memory, disk, network, power and the
  busiest processes.
- **History** — an undo log of cleanup and uninstall operations.
- **Touch ID** — configures Touch ID for `sudo`.
- **Dry run everywhere** — every tool that removes files has a preview mode.

## Install

### Download the app

Get `Void.dmg` from the
[latest release](https://github.com/PandaUprising/Void/releases/latest), open
it and drag **Void.app** to Applications.

> The build is not signed with an Apple developer certificate. On first launch
> Gatekeeper will ask you to confirm: right-click the app → **Open**, or run
> `xattr -dr com.apple.quarantine Void.app`.

### Build from source

```bash
git clone https://github.com/PandaUprising/Void.git
cd Void
./build.sh
open Void.app
```

`build.sh` builds the Go helpers, compiles the SwiftUI app, converts the
iconset with `iconutil` and packs everything into `Void.app`, including the
engine under `Contents/Resources/engine/`.

Go is optional when building. If `go` is not installed on an Apple Silicon
Mac, `build.sh` copies the prebuilt helpers from `prebuilt/darwin-arm64/`, so
Status and Analyze work with no Go on your Mac. To refresh those files after
changing the Go code, run `make prebuilt-arm64`.

### Install the command-line engine

```bash
curl -fsSL https://raw.githubusercontent.com/PandaUprising/Void/main/install.sh | bash
```

Or from a checkout:

```bash
./install.sh
```

Then run `void` (or its short alias `vo`).

## The app

Void.app is one window with a glass sidebar, a Scan start screen and a console.

### Sidebar

- **Tools** — Clean, Uninstall, Optimize, Analyze, Purge, Installer, Slim,
  Status, History and Touch ID. Each row shows a one-line description and the
  selected tool glows violet.
- **This Mac** — macOS version, chip and free disk space.

### Scan

Void opens on a read-only scan:

- it runs `void clean --dry-run` and `void optimize --dry-run`, then shows the
  possible saving, the item count and the cleanup areas that hold work;
- **Clean + leftovers** and **Optimize** are selected by default when the scan
  finds work for them. The engine's safety rules decide what counts as safe;
- **Send to Void** asks once, then runs the selected groups in order behind the
  Void stage. The total and the result cover the whole batch;
- **Slim** has its own button. It opens a read-only Slim preview;
- **Rescan** repeats the scan. A scan removes nothing.

### Console

The other tools stay in the sidebar.

- The selected tool's icon, name and description.
- **Dry run** switch for tools that remove files.
- **Run** runs the tool in the console and streams its output live.
  Read-only tools use their JSON or snapshot mode, so the output is plain text.
- Every tool can run without opening Terminal. With **Dry run** off, **Run**
  opens a confirmation sheet in the app first:
  - **Clean**, **Optimize**, **Purge**, **Installer**, **Slim** and **Uninstall**
    all run behind the Void stage. Each chip is a real item the engine reported,
    and the counter sums the sizes it reported. Installer, Slim and Uninstall
    send their own progress events for this, so the CLI output is unchanged.
  - **Uninstall** opens an app picker first. The picker shows app icons, sorts
    by size (largest first) or name, has search, Select All and Clear, and
    reads `void uninstall --list`. A dry run previews the uninstall in the
    console; a live run goes behind the Void stage.
- The confirmation sheet lists the **admin steps** in the run (for example,
  system caches for Clean, system maintenance for Optimize, system-level app
  files for Uninstall). A password starts a `sudo` session so those steps run
  without another prompt. Leave it blank to skip them: the sheet marks every
  admin step as *will be skipped*, and the result screen says which steps were
  skipped. Tools with no admin steps show that no password is needed and hide
  the field. The password goes only to `sudo`, is never stored, and the sheet
  stays open with a message if it is not accepted.
- The engine side of this is small: `purge --yes` already existed, and
  `slim --yes`, `installer --yes` and `uninstall --yes` select all eligible
  items (or skip the uninstall prompt) after the app has asked. The safety
  checks stay the same; every item is checked again at run time.
- **Terminal** remains as an optional fallback for the interactive terminal
  pickers. No run needs it.
- Clear the output with **Clear** or `⌘K`.

### Status and Analyze views

Two read-only tools have their own native views instead of console text:

- **Status** is a live resource viewer. It runs `void status --watch
  --interval 2s` and draws each snapshot as gauges: CPU use with a bar per
  core, memory use and pressure, disk use and read/write speed, network rates
  with a small history graph, battery and thermals, and a sortable list of the
  top processes (sort by name, CPU or memory, and filter by text).
- **Analyze** is a disk usage viewer. It runs `void analyze --json` and shows
  the biggest folders and files with share bars. The machine-wide overview
  loads first; click a folder to look inside it, use **Back** to return, or
  pick any folder with **Choose Folder**. The view also lists large files.

Neither view changes anything. The **Terminal** button still opens the
original interactive terminal tools when you want them.

### The Void

A Send to Void batch, and every live run of Clean, Optimize, Purge, Installer,
Slim or Uninstall, gets its own stage instead of a console:

- a black hole sitting where the preview total was: a dark event horizon, a
  thin white-hot photon ring with a warm orange and gold bloom, and a tilted
  accretion disk of orange, gold and indigo gas that turns around it;
- lensed light arcs over and under the shadow, a few hot spots orbit through
  the disk, and a dim star field twinkles behind it;
- one chip per item the engine reports as removed. Chips carry real file names,
  drift in from the edges, spiral toward the photon ring, stretch and vanish;
- a counter under the ring: **3.2 GB sent to Void · 142 items**, summing the
  sizes the engine reports;
- pacing from real work. The chips and ring move quickly while items are being
  removed and only drift slowly while the engine waits on a slow folder or an
  admin prompt. Nothing advances without a real event;
- one chip is born per event, the animation never touches the delete path
  (deletion runs in the engine process), and at most 72 chips are alive;
- a soft ring pulse at the end, then a result screen with the final total and
  **View History**. **New scan** starts a fresh read-only scan;
- the animation pauses when the app is hidden or the screen sleeps;
- with **Reduce Motion** on, the stage is replaced by a plain list of removed
  items and a progress bar.

The stage reads a small machine-readable stream from the engine
(`VOID_PROGRESS_STREAM=1`, tab-separated lines on stderr). The engine keeps
writing that stream only when a front end asks for it, so the CLI output is
unchanged.

### Shortcuts

| Action | Shortcut |
|---|---|
| Run / Stop the selected tool | `⌘R` |
| Open in Terminal | `⇧⌘T` |
| Clear output | `⌘K` |
| Pick a tool (1–9) | `⌘1` … `⌘9` |

## The Liquid Glass theme

Void uses its own dark palette:

- a midnight indigo backdrop with violet, indigo and cyan aurora glows and a
  little star dust;
- glass cards, chips and buttons with a cool violet rim;
- the Void orb — a small animated black hole with a dark shadow, a turning
  orange and indigo disk and a bright photon ring — used as the sidebar mark,
  the empty-console emblem and the other Void marks in the app. It pauses when
  the window is hidden or the screen sleeps, and shows one still frame with
  Reduce Motion on;
- on **macOS 26+**, surfaces use the system Liquid Glass effect
  (`glassEffect`) when the SDK provides it; on older macOS versions they fall
  back to an ultra-thin material with the same rim and shadow.

## The CLI

```bash
void                       # interactive menu
void clean                 # deep clean
void clean --dry-run       # preview without removing anything
void uninstall             # pick apps and remove them with leftovers
void optimize              # refresh caches and services
void analyze               # interactive disk explorer
void status                # live system dashboard
void purge                 # project build artifacts
void purge --yes           # remove eligible build artifacts without a prompt
void installer             # old installers and archives
void installer --yes       # remove every eligible installer without the picker
void slim                  # remove Intel code from universal apps
void slim --yes            # slim every eligible app without the picker
void history               # past operations
void touchid               # Touch ID for sudo
void completion            # shell tab completion
void update                # update Void
void remove                # remove Void from this Mac
void --help                # all commands
void --version             # installed version
```

Useful previews and script modes:

```bash
void clean --dry-run --debug
void uninstall --dry-run slack
void optimize --dry-run
void purge --dry-run
void analyze --json ~/Library
void status --json
void history --json
```

`vo` is the same command as `void`, just shorter.

## Safety

- Tools that remove files support `--dry-run`; the app starts them in that
  mode.
- Uninstalled files go to the macOS Trash unless you pass `--permanent`.
- System-critical paths and apps are protected.
- `void clean --whitelist` and `void optimize --whitelist` keep paths out of
  cleanups.
- The engine refuses to run as root. Run it as your normal user; it asks for
  administrator rights only when a step needs them.

## Project layout

```
Sources/Void/              the SwiftUI app (Void.app)
  VoidApp.swift            window, menus, shortcuts
  SidebarView.swift        tool list and This Mac card
  ConsoleView.swift        header, dry-run control, output console
  Model.swift              app state and engine runner
  Design.swift             palette, glass surfaces, orb, components
void, vo                   the engine entrypoint and its alias
lib/                       shell libraries: clean, uninstall, optimize, ...
bin/                       engine command scripts
cmd/, internal/            Go helpers: analyze (TUI + JSON) and status
install.sh                 CLI installer
scripts/                   check.sh, test.sh, make_dmg.sh, make_release.py
tests/                     shell test suite (Bats) and Go tests live in cmd/
Icons/                     the app icon and its iconset
prebuilt/darwin-arm64/     prebuilt analyze-go and status-go for Go-less builds
build.sh                   build helpers + app into Void.app
VERSION                    current version
```

## Releases

Releases are manual — nothing builds on a plain commit:

```bash
gh workflow run build.yml -f publish_release=false                 # build only
gh workflow run build.yml -f publish_release=true -f release_type=patch
```

Or from the **Actions** tab: *build* → **Run workflow**. Pushing a tag that
starts with `V` (`git tag V1.0.1 && git push --tags`) runs the same workflow.

The workflow runs on `macos-26` and:

1. plans the version (from the latest release and `release_type`, or the pushed
   tag) and writes it to `VERSION` and to the `void` entrypoint;
2. builds the Go helpers and runs `go test ./...`;
3. checks shell syntax on every script;
4. runs `./build.sh` and `./scripts/make_dmg.sh`;
5. builds the CLI helper binaries for arm64 and amd64, writes `SHA256SUMS` and
   creates a build-provenance attestation;
6. uploads `Void.dmg` as a build artifact;
7. when `publish_release` is true (or on a tag push), publishes a release with
   `Void.dmg`, the CLI binaries, the binary tarballs and `SHA256SUMS`, with a
   changelog generated from the commits since the last release.

Preview a release without publishing it:

```bash
python3 scripts/make_release.py --dmg Void.dmg --dry-run
```

Version numbers come from `VERSION` for the first release (`V1.0.0`); later
releases bump according to `release_type`. Edit `VERSION` to skip ahead.

## Credits and licence

Void is a fork of [Mole](https://github.com/tw93/Mole) by Tw93. The engine,
its cleanup rules and its tests come from that project. Void is not endorsed
by or affiliated with Mole.

Mole is licensed under the GNU General Public License v3.0. Void keeps the same
licence: see [LICENSE](LICENSE). The Void name, icon and app are new for this
fork.
