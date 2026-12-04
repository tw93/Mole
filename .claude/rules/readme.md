---
paths:
  - "README*.md"
---

# README translation rules (Mole CLI (Windows))

Moved verbatim from the Development continuity section of `AGENTS.md` on 2026-12-04. The CLI itself is English-only; only the README is translated.

The README ships in nine languages: `README.md` plus `README_CN`, `README_TW`, `README_JA`, `README_KR`, `README_DE`, `README_FR`, `README_UA` and `README_RU`. Change the English text and every copy in the same task. Code blocks and sample output stay in English; only the `#` comments that explain commands are localized, and the Chinese copies follow the voice rules of the macOS README. Take shared wording (Community, Support, License) from the macOS translations in `tw93/Mole`. Each copy must keep the same headings, links, images and code blocks as the English one, and a new README file has to be added to `Get-MoleInstallEntries` in `install.ps1` or `mo remove` will not know it. Also include it in the release archive list in `scripts/build-release.ps1`; source-install ownership does not put files into the ZIP. `tests/Release.Tests.ps1` opens the staged ZIP and checks every linked README.
