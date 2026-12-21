#!/usr/bin/env python3
"""Agent guidance stays inside the context Claude Code actually delivers.

    python3 scripts/check_guidance_budget.py

A path-scoped rule in .claude/rules is injected whole every time a matching file is touched, and the
injection is cut near 150,000 characters with no warning. AGENTS.md loads at the start of every session,
for Claude Code and Codex alike. So:

- every rule stays under HARD_CAP, well below the truncation point;
- a rule over TARGET may not grow past the ceiling recorded below, which only ever moves down;
- AGENTS.md may not grow past its ceiling;
- a ceiling whose file is gone fails, so the table cannot go stale;
- every `paths:` glob of a rule matches at least one tracked file, or the rule is never injected;
- every .agents/skills entry is a symlink that resolves, or Codex loses that skill.

A new fact goes first into a test or gate, then into a .claude/references file behind a one-line trigger
in AGENTS.md, and only last into a rule. Lower a ceiling in the same commit that shrinks its file; raising
one needs the maintainer's approval in that turn. Sizes are Python string lengths, the unit the injection
limit was measured in.
"""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HARD_CAP = 140_000
TARGET = 60_000
CEILINGS = {
    "AGENTS.md": 29_679,
}


def glob_regex(pattern: str) -> re.Pattern[str]:
    out = ""
    i = 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out += "(?:.*/)?"
            i += 3
        elif pattern.startswith("**", i):
            out += ".*"
            i += 2
        elif pattern[i] == "*":
            out += "[^/]*"
            i += 1
        elif pattern[i] == "?":
            out += "[^/]"
            i += 1
        else:
            out += re.escape(pattern[i])
            i += 1
    return re.compile(out + r"\Z")


def rule_paths(text: str) -> list[str]:
    if not text.startswith("---\n"):
        return []
    end = text.find("\n---", 4)
    if end == -1:
        return []
    paths = []
    in_paths = False
    for line in text[4:end].splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if not line[0].isspace() and not line.startswith("- "):
            in_paths = bool(re.fullmatch(r"paths:\s*(?:#.*)?", line))
        elif in_paths:
            item = re.fullmatch(r'\s*-\s*"([^"]+)"\s*(?:#.*)?', line)
            if item:
                paths.append(item.group(1))
    return paths


def tracked_files() -> list[str] | None:
    try:
        result = subprocess.run(["git", "-C", str(ROOT), "ls-files"], capture_output=True, text=True, check=True)
    except (OSError, subprocess.CalledProcessError):
        return None
    return result.stdout.splitlines()


def main() -> int:
    failures = []
    rules = sorted((ROOT / ".claude" / "rules").glob("*.md"))
    for path in rules + [ROOT / "AGENTS.md"]:
        rel = path.relative_to(ROOT).as_posix()
        size = len(path.read_text(encoding="utf-8"))
        ceiling = CEILINGS.get(rel)
        if rel != "AGENTS.md" and size > HARD_CAP:
            failures.append(f"{rel}: {size} chars, over the {HARD_CAP} hard cap (injection is cut near 150,000)")
        elif ceiling is not None and size > ceiling:
            failures.append(f"{rel}: {size} chars, grew past its ceiling {ceiling}")
        elif ceiling is None and rel != "AGENTS.md" and size > TARGET:
            failures.append(f"{rel}: {size} chars, over the {TARGET} target with no recorded ceiling")
    for rel in CEILINGS:
        if not (ROOT / rel).exists():
            failures.append(f"{rel}: has a ceiling but no file; drop the entry")

    tracked = tracked_files()
    if tracked is None:
        failures.append("git ls-files failed; cannot check that rule paths match tracked files")
    else:
        for path in rules:
            rel = path.relative_to(ROOT).as_posix()
            globs = rule_paths(path.read_text(encoding="utf-8"))
            if not globs:
                failures.append(f"{rel}: no paths: frontmatter, so Claude Code never injects it")
            for pattern in globs:
                regex = glob_regex(pattern)
                if not any(regex.match(name) for name in tracked):
                    failures.append(f"{rel}: paths glob {pattern!r} matches no tracked file")

    skills = ROOT / ".agents" / "skills"
    if skills.is_dir():
        for entry in sorted(skills.iterdir()):
            rel = entry.relative_to(ROOT).as_posix()
            if not entry.is_symlink():
                failures.append(f"{rel}: not a symlink; link it to the canonical .claude/skills copy")
            elif not (entry / "SKILL.md").is_file():
                failures.append(f"{rel}: symlink does not resolve to a skill with SKILL.md")

    if failures:
        print("guidance budget or routing check failed; move detail to .claude/references or a test:")
        for line in failures:
            print(f"  {line}")
        return 1
    print("guidance-budget-ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
