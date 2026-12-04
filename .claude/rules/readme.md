---
paths:
  - "README*.md"
---

# README copies

- README copies in every language keep sample output and code blocks in English, because the CLI itself is English-only; only the `#` comments that explain commands are localized; `scripts/check_source_bans.py` fails a copy's code line that is not in README.md. The detailed Analyze, Status, history JSON, and zombie-process paragraphs and the `mo analyze --json` example are kept on purpose as the best demonstration of what Mole reports; do not trim or move them in README cleanups (maintainer, 2026-10-10).
- Keep the README install URL on unpinned `main` (`install.sh` rule in `.claude/rules/install-update.md`). README Quick Start lists the official sources in every language; README says in every language that the `Trash` whitelist row keeps `~/.Trash` (`.claude/rules/clean.md`).
- The note under the intro is one hint in every copy: this repo is the free CLI, `brew install mole` installs only the CLI, and the native app has more features, is easier to use and is a separate download. No sales question and no feature list; a sale is at most a trailing clause, removed the day it ends (maintainer 2026-11-29).
