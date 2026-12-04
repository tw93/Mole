#!/usr/bin/env python3
"""Agent guidance stays inside the context Claude Code actually delivers.

    python scripts/check_guidance_budget.py

A path-scoped rule in .claude/rules is injected whole every time a matching file is touched, and the injection
is cut near 150,000 characters with no warning. AGENTS.md loads at the start of every session. So:

- every rule stays under HARD_CAP, well below the truncation point;
- a rule over TARGET may not grow past the ceiling recorded below, which only ever moves down;
- AGENTS.md may not grow past its ceiling;
- a ceiling whose file is gone is stale and fails;
- every `paths:` glob of a rule matches at least one tracked file, or the rule never loads;
- every tracked .agents/skills/* link resolves.

Move per-area detail into a rule behind a row of the AGENTS.md routing table, and turn mechanical rules into a
test or gate. Lower a ceiling in the same commit that shrinks its file; raising one needs the maintainer's
approval. Sizes are Python string lengths with LF line endings, the unit the injection limit was measured in.
Standard library only, so it runs on the Mac and the Windows runner (tests/review_gates_test.py).
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HARD_CAP = 140_000
TARGET = 60_000
CEILINGS = {
    "AGENTS.md": 21_878,
}


def size(path: Path) -> int:
    return len(path.read_text(encoding="utf-8").replace("\r\n", "\n"))


def path_globs(text: str) -> list[str]:
    """The quoted entries of the `paths:` frontmatter list."""
    text = text.replace("\r\n", "\n")
    if not text.startswith("---\n"):
        return []
    end = text.find("\n---", 4)
    globs, inside = [], False
    for line in text[4:end].split("\n"):
        if line.strip() == "paths:":
            inside = True
        elif inside and line.lstrip().startswith("- "):
            globs.append(line.lstrip()[2:].strip().strip("\"'"))
        elif inside and line.strip():
            inside = False
    return globs


def glob_regex(pattern: str) -> "re.Pattern[str]":
    out, i = "", 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out, i = out + "(?:.*/)?", i + 3
        elif pattern.startswith("**", i):
            out, i = out + ".*", i + 2
        elif pattern[i] == "*":
            out, i = out + "[^/]*", i + 1
        elif pattern[i] == "?":
            out, i = out + "[^/]", i + 1
        else:
            out, i = out + re.escape(pattern[i]), i + 1
    return re.compile(out + r"\Z")


def problems(sizes: dict[str, int], ceilings: dict[str, int], globs: dict[str, list[str]],
             tracked: list[str], broken_links: list[str]) -> list[str]:
    failures = []
    for rel, chars in sorted(sizes.items()):
        ceiling = ceilings.get(rel)
        if rel != "AGENTS.md" and chars > HARD_CAP:
            failures.append(f"{rel}: {chars} chars, over the {HARD_CAP} hard cap (injection is cut near 150,000)")
        elif ceiling is not None and chars > ceiling:
            failures.append(f"{rel}: {chars} chars, grew past its ceiling {ceiling}")
        elif ceiling is None and rel != "AGENTS.md" and chars > TARGET:
            failures.append(f"{rel}: {chars} chars, over the {TARGET} target with no recorded ceiling")
    for rel in sorted(ceilings):
        if rel not in sizes:
            failures.append(f"{rel}: has a ceiling but no file; drop the entry")
    for rel, patterns in sorted(globs.items()):
        for pattern in patterns:
            regex = glob_regex(pattern)
            if not any(regex.match(path) for path in tracked):
                failures.append(f"{rel}: paths glob {pattern} matches no tracked file, so the rule never loads")
    for rel in broken_links:
        failures.append(f"{rel}: skill link does not resolve")
    return failures


def tracked_files() -> list[str]:
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z"], capture_output=True, check=True).stdout
    return [p for p in out.decode("utf-8").split("\0") if p]


def collect() -> tuple[dict[str, int], dict[str, list[str]], list[str], list[str]]:
    rules = sorted((ROOT / ".claude" / "rules").glob("*.md"))
    sizes = {p.relative_to(ROOT).as_posix(): size(p) for p in rules + [ROOT / "AGENTS.md"]}
    globs = {p.relative_to(ROOT).as_posix(): path_globs(p.read_text(encoding="utf-8")) for p in rules}
    tracked = tracked_files()
    broken = [rel for rel in tracked
              if re.fullmatch(r"\.agents/skills/[^/]+", rel) and not (ROOT / rel).resolve().exists()]
    return sizes, globs, tracked, broken


def main() -> int:
    sizes, globs, tracked, broken = collect()
    failures = problems(sizes, CEILINGS, globs, tracked, broken)
    if failures:
        print("guidance budget exceeded; move area detail into a routed rule or turn the rule into a test:")
        for line in failures:
            print(f"  {line}")
        return 1
    print("guidance-budget-ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
