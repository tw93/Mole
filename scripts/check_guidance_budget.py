#!/usr/bin/env python3
"""Agent guidance stays inside the context agents actually receive, and stays reachable.

    python3 scripts/check_guidance_budget.py

A path-scoped rule in .claude/rules is injected whole by Claude Code every time a matching file is
touched, and the injection is cut near 150,000 characters with no warning. AGENTS.md loads at the
start of every session. Codex never loads .claude/rules by itself; it opens a rule only because the
routing table in AGENTS.md names it. So:

- every rule stays under HARD_CAP, well below the truncation point;
- a rule over TARGET may not grow past the ceiling recorded below, which only ever moves down;
- AGENTS.md may not grow past its ceiling;
- a ceiling whose file is gone fails, so the list never goes stale;
- every `paths:` glob matches at least one tracked file (a glob that matches nothing never injects);
- every rule file is named in AGENTS.md, or Codex never reads it.

Lower a ceiling in the same commit that shrinks its file; raising one needs the maintainer's approval.
Sizes are Python string lengths, the unit the injection limit was measured in. Tracked files come from
`git ls-files`; when git cannot run there (no checkout, another user's repository), the working tree
is walked instead.
"""
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HARD_CAP = 140_000
TARGET = 60_000
CEILINGS = {
    "AGENTS.md": 12_145,
}


def tracked_files() -> list[str]:
    try:
        out = subprocess.run(
            ["git", "-C", str(ROOT), "ls-files", "-z"], capture_output=True, check=True
        ).stdout.decode("utf-8")
        files = [f for f in out.split("\0") if f]
        if files:
            return files
    except (OSError, subprocess.CalledProcessError):
        pass
    found = []
    for dirpath, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = [d for d in dirnames if d not in (".git", ".artifacts", "release")]
        for name in filenames:
            found.append((Path(dirpath) / name).relative_to(ROOT).as_posix())
    return found


def glob_regex(glob: str) -> re.Pattern:
    out, i = "", 0
    while i < len(glob):
        if glob.startswith("**/", i):
            out += "(?:.*/)?"
            i += 3
        elif glob.startswith("**", i):
            out += ".*"
            i += 2
        elif glob[i] == "*":
            out += "[^/]*"
            i += 1
        elif glob[i] == "?":
            out += "[^/]"
            i += 1
        else:
            out += re.escape(glob[i])
            i += 1
    return re.compile(out + r"\Z")


def path_globs(text: str) -> list[str]:
    if not text.startswith("---\n"):
        return []
    end = text.find("\n---", 4)
    if end == -1:
        return []
    globs, in_paths = [], False
    for line in text[4:end].splitlines():
        if re.match(r"^paths:\s*$", line):
            in_paths = True
        elif in_paths and re.match(r"^\s+-\s+", line):
            globs.append(re.sub(r"^\s+-\s+", "", line).strip().strip("\"'"))
        elif line.strip():
            in_paths = False
    return globs


def main() -> int:
    failures = []
    rules = sorted((ROOT / ".claude" / "rules").glob("*.md"))
    agents = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
    tracked = tracked_files()
    for path in rules + [ROOT / "AGENTS.md"]:
        rel = path.relative_to(ROOT).as_posix()
        text = path.read_text(encoding="utf-8")
        size = len(text)
        ceiling = CEILINGS.get(rel)
        if rel != "AGENTS.md" and size > HARD_CAP:
            failures.append(f"{rel}: {size} chars, over the {HARD_CAP} hard cap (injection is cut near 150,000)")
        elif ceiling is not None and size > ceiling:
            failures.append(f"{rel}: {size} chars, grew past its ceiling {ceiling}")
        elif ceiling is None and rel != "AGENTS.md" and size > TARGET:
            failures.append(f"{rel}: {size} chars, over the {TARGET} target with no recorded ceiling")
        if rel == "AGENTS.md":
            continue
        if f"`{rel}`" not in agents:
            failures.append(f"{rel}: not named in the AGENTS.md rule table, so Codex never opens it")
        globs = path_globs(text)
        if not globs:
            failures.append(f"{rel}: no paths: frontmatter")
        for glob in globs:
            pattern = glob_regex(glob)
            if not any(pattern.match(f) for f in tracked):
                failures.append(f"{rel}: paths glob {glob!r} matches no tracked file")
    for rel in CEILINGS:
        if not (ROOT / rel).exists():
            failures.append(f"{rel}: has a ceiling but no file; drop the entry")
    if failures:
        print("guidance budget:")
        for line in failures:
            print(f"  {line}")
        return 1
    print("guidance-budget-ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
