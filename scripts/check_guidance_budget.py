#!/usr/bin/env python3
"""Agent guidance stays inside the context the agents actually receive.

    python3 scripts/check_guidance_budget.py              # check this checkout
    python3 scripts/check_guidance_budget.py --self-test  # prove each check catches its defect

AGENTS.md loads at the start of every session and a nested AGENTS.md with its directory. A rule in
.claude/rules is injected whole by Claude Code whenever a file its `paths:` names is read, and that
injection is cut at about 150,000 characters with no warning; Codex and Cursor reach rules and
references only through the routing lines in the root AGENTS.md. So:

- every rule stays under HARD_CAP, well below the truncation point, and the sum of all rules whose
  `paths:` match any single tracked file stays under CUMULATIVE_CAP (splitting a rule across two files
  with identical `paths:` does not avoid truncation);
- no `.claude/rules/*.md` file uses a stem that collides case-insensitively with `AGENTS.md`/`CLAUDE.md`
  on macOS APFS (`agents.md`, `claude.md`);
- a file with a ceiling below may not grow past it, and a rule over TARGET needs one;
- a ceiling only ever moves down: lower it in the same commit that shrinks its file, and raise it only
  with the maintainer's approval in that change; a ceiling whose file is gone fails;
- every `paths:` glob in .claude/rules matches at least one tracked file, so no rule silently stops loading
  (FORK_ONLY_GLOBS lists the exact globs, in rules shared byte for byte with a fork, whose paths exist only there);
- every .claude/rules and .claude/references file is named in the root AGENTS.md;
- every .agents/skills entry resolves to a SKILL.md.

Owns the post-prune size freeze and rule routing receipt. Read-only: it runs `git ls-files` (falling
back to walking the working tree when git cannot run) and writes only temporary copies during
--self-test. Exit 0 when clean, 1 on a finding.

Sizes are Python string lengths, the unit the injection limit was measured in.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HARD_CAP = 140_000
CUMULATIVE_CAP = 140_000
TARGET = 60_000
FORK_ONLY_GLOBS: set[str] = set()
CEILINGS: dict[str, int] = {
    "AGENTS.md": 12_049,
}


def glob_regex(pattern: str) -> re.Pattern:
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
        elif pattern[i] == "{" and "}" in pattern[i:]:
            j = pattern.index("}", i)
            out, i = out + "(?:" + "|".join(re.escape(p) for p in pattern[i + 1 : j].split(",")) + ")", j + 1
        else:
            out, i = out + re.escape(pattern[i]), i + 1
    return re.compile(out + r"\Z")


def rule_globs(text: str) -> list[str]:
    match = re.match(r"---\n(.*?)\n---", text, re.S)
    if not match:
        return []
    return re.findall(r"^\s*-\s*[\"']?([^\"'\n]+?)[\"']?\s*$", match.group(1), re.M)


def check(root: Path, tracked: list[str], ceilings: dict[str, int]) -> list[str]:
    failures = []
    rules = sorted((root / ".claude" / "rules").glob("*.md"))
    for path in rules + [root / rel for rel in ceilings if not rel.startswith(".claude/rules/")]:
        if not path.exists():
            continue
        rel = path.relative_to(root).as_posix()
        size = len(path.read_text(encoding="utf-8"))
        ceiling = ceilings.get(rel)
        is_rule = rel.startswith(".claude/rules/")
        if is_rule and path.stem.lower() in {"agents", "claude"}:
            failures.append(f"{rel}: collides case-insensitively with AGENTS.md/CLAUDE.md on macOS APFS; rename it")
        if is_rule and size > HARD_CAP:
            failures.append(f"{rel}: {size} chars, over the {HARD_CAP} hard cap (injection is cut near 150,000)")
        elif ceiling is not None and size > ceiling:
            failures.append(f"{rel}: {size} chars, grew past its ceiling {ceiling}")
        elif ceiling is None and is_rule and size > TARGET:
            failures.append(f"{rel}: {size} chars, over the {TARGET} target with no recorded ceiling")
    if "AGENTS.md" not in ceilings and (root / "AGENTS.md").exists():
        size = len((root / "AGENTS.md").read_text(encoding="utf-8"))
        failures.append(f"AGENTS.md: no ceiling recorded; add \"AGENTS.md\": {size} to CEILINGS")
    for rel in ceilings:
        if not (root / rel).exists():
            failures.append(f"{rel}: has a ceiling but no file; drop the entry")

    all_globs = set()
    rule_specs: list[tuple[str, int, list[re.Pattern]]] = []
    for path in rules:
        rel = path.relative_to(root).as_posix()
        text = path.read_text(encoding="utf-8")
        globs = rule_globs(text)
        all_globs.update(globs)
        if not globs:
            failures.append(f"{rel}: no paths: frontmatter, so Claude Code never injects it")
        regexes = []
        for pattern in globs:
            regex = glob_regex(pattern)
            regexes.append(regex)
            if pattern not in FORK_ONLY_GLOBS and not any(regex.match(f) for f in tracked):
                failures.append(f"{rel}: paths glob {pattern!r} matches no tracked file")
        rule_specs.append((rel, len(text), regexes))

    if rule_specs:
        worst_total, worst_file, worst_rules = 0, "", []
        for tracked_file in tracked:
            matched = [
                (rel, size)
                for rel, size, regexes in rule_specs
                if any(rx.match(tracked_file) for rx in regexes)
            ]
            total = sum(size for _, size in matched)
            if total > worst_total:
                worst_total, worst_file, worst_rules = total, tracked_file, [rel for rel, _ in matched]
        if worst_total > CUMULATIVE_CAP and len(worst_rules) > 1:
            failures.append(
                f"{worst_file}: {worst_total} chars across {len(worst_rules)} overlapping rules "
                f"({', '.join(worst_rules)}), over cumulative cap {CUMULATIVE_CAP}"
            )

    for pattern in sorted(FORK_ONLY_GLOBS - all_globs):
        failures.append(f"FORK_ONLY_GLOBS: {pattern!r} is in no rule's paths:; drop the entry")

    agents = (root / "AGENTS.md").read_text(encoding="utf-8")
    for path in rules + sorted((root / ".claude" / "references").glob("*.md")):
        rel = path.relative_to(root).as_posix()
        if f"`{rel}`" not in agents:
            failures.append(f"{rel}: not named in AGENTS.md; add a one-line trigger so Codex and Cursor can reach it")

    skills = root / ".agents" / "skills"
    if skills.is_dir():
        for entry in sorted(skills.iterdir()):
            if not (entry / "SKILL.md").is_file():
                failures.append(f"{entry.relative_to(root).as_posix()}: does not resolve to a SKILL.md")
    return failures


def tracked_files() -> list[str]:
    try:
        out = subprocess.run(
            ["git", "-C", str(ROOT), "ls-files", "-z"], capture_output=True, text=True, check=True
        ).stdout
        files = [name for name in out.split("\0") if name]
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


def self_test() -> int:
    tracked = tracked_files()
    base = dict(CEILINGS)
    if (ROOT / "AGENTS.md").exists():
        base.setdefault("AGENTS.md", len((ROOT / "AGENTS.md").read_text(encoding="utf-8")))

    def copy() -> Path:
        tmp = Path(tempfile.mkdtemp(prefix="guidance-budget-"))
        for rel in [r for r in base if not r.startswith(".claude/")] + ["AGENTS.md"]:
            if (ROOT / rel).exists():
                (tmp / rel).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy(ROOT / rel, tmp / rel)
        for sub in (".claude/rules", ".claude/references"):
            if (ROOT / sub).is_dir():
                shutil.copytree(ROOT / sub, tmp / sub)
        (tmp / ".agents" / "skills").mkdir(parents=True)
        (tmp / ".agents" / "skills" / "ok").mkdir()
        (tmp / ".agents" / "skills" / "ok" / "SKILL.md").write_text("ok\n")
        return tmp

    def rule(tmp: Path, name: str, body: str, frontmatter: str = '---\npaths:\n  - "AGENTS.md"\n---\n') -> None:
        (tmp / ".claude" / "rules").mkdir(parents=True, exist_ok=True)
        (tmp / ".claude" / "rules" / name).write_text(frontmatter + body)
        with open(tmp / "AGENTS.md", "a", encoding="utf-8") as f:
            f.write(f"\n- `.claude/rules/{name}`\n")

    def overlapping_rules(tmp: Path) -> None:
        half = (CUMULATIVE_CAP // 2) + 100
        # Keep each individual rule under HARD_CAP while their sum exceeds CUMULATIVE_CAP.
        rule(tmp, "zz-overlap-a.md", "a" * half)
        rule(tmp, "zz-overlap-b.md", "b" * half)
        CEILINGS_EXTRA[".claude/rules/zz-overlap-a.md"] = half + 100
        CEILINGS_EXTRA[".claude/rules/zz-overlap-b.md"] = half + 100

    def grow_guide(tmp: Path) -> None:
        guide = tmp / "AGENTS.md"
        text = guide.read_text(encoding="utf-8")
        needed = max(10, base["AGENTS.md"] - len(text) + 1)
        guide.write_text(text + ("x" * needed), encoding="utf-8")

    cases = {
        "rule over the hard cap": (lambda t: rule(t, "zz-huge.md", "x" * (HARD_CAP + 1)), "hard cap"),
        "overlapping rules over cumulative cap": (overlapping_rules, "over cumulative cap"),
        "rule collides with AGENTS.md on APFS": (lambda t: rule(t, "agents.md", "body\n"), "collides case-insensitively"),
        "rule over target without a ceiling": (lambda t: rule(t, "zz-big.md", "x" * (TARGET + 1)), "target with no recorded ceiling"),
        "guide grew past its ceiling": (grow_guide, ("AGENTS.md: ", "grew past its ceiling")),
        "ceiling for a missing file": (lambda t: CEILINGS_EXTRA.update({"gone/AGENTS.md": 1}), "has a ceiling but no file"),
        "rule without paths": (lambda t: rule(t, "zz-nopaths.md", "body\n", frontmatter=""), "no paths: frontmatter"),
        "dead paths glob": (
            lambda t: rule(t, "zz-dead.md", "body\n", '---\npaths:\n  - "no/such/dir/**"\n---\n'),
            "'no/such/dir/**' matches no tracked file",
        ),
        "unrouted reference": (
            lambda t: (t / ".claude" / "references").mkdir(parents=True, exist_ok=True)
            or (t / ".claude" / "references" / "zz-orphan.md").write_text("x\n"),
            "zz-orphan.md: not named in AGENTS.md",
        ),
        "skill link without SKILL.md": (lambda t: (t / ".agents" / "skills" / "broken").mkdir(), "broken: does not resolve"),
        "stale fork-only glob": (lambda t: FORK_ONLY_GLOBS.add("zz/never/in/a/rule/**"), "is in no rule's paths:"),
    }
    bad = []
    clean = copy()
    if check(clean, tracked, base):
        bad.append("a clean copy fails: " + "; ".join(check(clean, tracked, base)))
    shutil.rmtree(clean)
    for name, (inject, expected) in cases.items():
        CEILINGS_EXTRA.clear()
        saved_fork_only = set(FORK_ONLY_GLOBS)
        tmp = copy()
        inject(tmp)
        failures = check(tmp, tracked, {**base, **CEILINGS_EXTRA})
        # Each defect must be reported by its own check, not by another one it trips on the way.
        needles = expected if isinstance(expected, tuple) else (expected,)
        if not any(all(n in line for n in needles) for line in failures):
            bad.append(f"not caught by its own check: {name}")
        FORK_ONLY_GLOBS.clear()
        FORK_ONLY_GLOBS.update(saved_fork_only)
        shutil.rmtree(tmp)
    if bad:
        print("guidance budget self-test failed:")
        for line in bad:
            print(f"  {line}")
        return 1
    print(f"guidance-budget-self-test-ok ({len(cases)} defects each caught by their own check, clean copy passes)")
    return 0


CEILINGS_EXTRA: dict[str, int] = {}


def main() -> int:
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    failures = check(ROOT, tracked_files(), CEILINGS)
    if failures:
        print("guidance budget check failed; move history and per-incident detail to .claude/references or turn the rule into a test:")
        for line in failures:
            print(f"  {line}")
        return 1
    print("guidance-budget-ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
