---
paths:
  - "skills/**"
  - "plugins/**"
  - ".claude-plugin/**"
  - ".agents/plugins/**"
  - "gemini-extension.json"
  - "llms.txt"
---

# Published `mole` skill distribution

The one published skill, `mole`, lives in `skills/mole/` for both CLIs, and `.claude/skills/mole` links to it. Moved from the `AGENTS.md` Repository Map on 2026-12-04, verbatim except that private repository and sign-in details became neutral wording.

- It ships through `npx skills`, the Claude Code and Codex marketplaces (`.claude-plugin/marketplace.json` and `.agents/plugins/marketplace.json`), which both point at `plugins/mole`, the DeepSeek Harness npm package `dsh-mole` (that same folder: `package.json`, `cordis.patch.yml`, `index.js`; publish it from there after a skill change), the Gemini CLI gallery (root `gemini-extension.json`, which loads root `skills/`) and SkillHub (`@indiv-tw93/mole` on skillhub.cn, WorkBuddy's skill source; a new version is uploaded by hand from the maintainer's account: the maintainer signs in, then My Skills, Update, a zip of `skills/mole`, the plugin version and a one-line change note, and the version sits in a security review before it shows). The Cursor Marketplace is not a channel while the plugin is GPL-3.0: section 3.3 of its Publisher Terms bars copyleft licenses, and Cursor users get the skill through `npx skills`. A skill change raises `version` in `plugins/mole/package.json` and `.claude-plugin/plugin.json` together, because the Claude manifest's version keeps installed users on their cached copy until it changes; buildwithclaude requires that version, and `audit_skill_commands.py` fails a skill commit that left the version unchanged. That folder carries the Claude and Codex manifests, a README and `.claude-plugin/icon.png` (the Mole mark), the shape Anthropic's plugin directory accepts; check it with `claude plugin validate ./plugins/mole`. Codex copies plugin files and drops symbolic links, so `plugins/mole/skills/mole` is a real copy; after editing the skill run `rm -rf plugins/mole/skills/mole && cp -R skills/mole plugins/mole/skills/mole`. `llms.txt` tells an agent how to install the CLI and the skill. mole.fit serves a third copy from the Mac app's repository, which no gate compares; refresh it in the same task (the command is in that repository's site guidance).
