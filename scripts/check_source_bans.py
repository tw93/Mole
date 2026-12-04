#!/usr/bin/env python3
"""Source patterns the rules forbid, held by a gate instead of prose (2026-12-04 guidance audit).

    python3 scripts/check_source_bans.py [--self-test]

Each ban below is written in a rule and is mechanical enough for a pattern to decide it. Shell lines that
are whole comments, and trailing ` # ...` comments, are ignored, so a comment explaining a ban never trips it.

- `plutil -p` in mole, mo, install.sh, bin/ and lib/: its output is documented as unstable and hides nesting, so
  Mole never machine-parses it (.claude/rules/shell.md). Read `plutil -convert xml1` or `-extract` instead.
- Running Apple's `/usr/bin/git` shim in the same files: when the Command Line Tools are absent it opens
  their installer (.claude/rules/purge-installer.md, mo installer). Banned: the literal path, quoted or not,
  followed by an argument (backslash continuations are joined first), and any `$..._GIT_STUB` variable used
  other than in a test or an assignment, because executing the stub variable is the likely regression.
  Allowed: test expressions (`== /usr/bin/git`, `-ef /usr/bin/git`, `[ -x /usr/bin/git ]`), assignments,
  `$dir/usr/bin/git` paths, and quoted message strings (a quoted string holding whitespace and no `$(`).
  The seven mentions reviewed on 2026-12-04 are all legitimate and match none of the banned forms: the
  stub-name assignments `INSTALLER_SYSTEM_GIT_STUB="/usr/bin/git"` (install.sh) and
  `MOLE_SYSTEM_GIT_STUB="/usr/bin/git"` (lib/manage/update.sh), the shim tests `== /usr/bin/git || ...
  -ef /usr/bin/git ]]` and the derived real binary `$developer_dir/usr/bin/git` (lib/clean/purge_shared.sh),
  and comments.
- README copies keep code blocks in English (.claude/rules/readme.md): every code line of a README_*.md, with
  its `#` comment removed, must appear among the code lines of README.md. Only the comments are localized.

An allowlist, when one is needed, only shrinks: a listed file that no longer matches fails until dropped.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

PLUTIL_P = re.compile(r"\bplutil[\"']?\s+-p(?![\w-])")
GIT_SHIM_PATH = re.compile(r"(?<![\w}/$.-])/usr/bin/git(?![\w/.-])[\"']?")
GIT_SHIM_VAR = re.compile(r"\$\{?\w*GIT_STUB\}?")
ARGUMENT_FOLLOWS = re.compile(r"\s+[-A-Za-z\"'$]")
QUOTED = re.compile(r"\"(?:[^\"\\]|\\.)*\"|'[^']*'")
NOT_RUN_AFTER = re.compile(r"(?:^|\s)(?:==|!=|=|-ef|-nt|-ot|-[a-zA-Z]|\[\[?|\w+=)$")
# Files allowed to match each pattern, with the reason; empty today.
PLUTIL_P_FILES: dict[str, str] = {}
GIT_SHIM_FILES: dict[str, str] = {}

TRAILING_COMMENT = re.compile(r"\s#(?:\s.*)?$")
FENCE = re.compile(r"^\s*```")


def code_lines(text: str):
    """Logical shell lines without comments, backslash continuations joined, with the first line number."""
    start, parts = 0, []
    for number, line in enumerate(text.split("\n"), 1):
        if line.lstrip().startswith("#"):
            continue
        line = TRAILING_COMMENT.sub("", line)
        if not parts:
            start = number
        if line.endswith("\\"):
            parts.append(line[:-1])
            continue
        parts.append(line)
        yield start, " ".join(parts)
        parts = []
    if parts:
        yield start, " ".join(parts)


def _message_strings_removed(line: str) -> str:
    def keep(match: re.Match[str]) -> str:
        body = match.group(0)
        return body if not re.search(r"\s", body) or "$(" in body or "`" in body else '""'
    return QUOTED.sub(keep, line)


def _run_position(before: str) -> bool:
    """False when the preceding text makes the operand a test value or an assignment, not a command."""
    return not NOT_RUN_AFTER.search(before.rstrip().rstrip("\"'").rstrip())


def runs_git_shim(line: str) -> bool:
    line = _message_strings_removed(line)
    for match in GIT_SHIM_PATH.finditer(line):
        if _run_position(line[: match.start()]) and ARGUMENT_FOLLOWS.match(line, match.end()):
            return True
    for match in GIT_SHIM_VAR.finditer(line):
        if _run_position(line[: match.start()]):
            return True
    return False


def readme_code(text: str) -> list[str]:
    lines = []
    inside = False
    for line in text.split("\n"):
        if FENCE.match(line):
            inside = not inside
            continue
        if not inside or line.lstrip().startswith("#"):
            continue
        line = TRAILING_COMMENT.sub("", line).rstrip()
        if line.strip():
            lines.append(line)
    return lines


def problems(shell: dict[str, str], readmes: dict[str, str]) -> list[str]:
    found = []
    hits = {"plutil": set(), "git": set()}
    for rel, text in sorted(shell.items()):
        for number, line in code_lines(text):
            if PLUTIL_P.search(line):
                hits["plutil"].add(rel)
                if rel not in PLUTIL_P_FILES:
                    found.append(f"{rel}:{number}: parses `plutil -p`; read `plutil -convert xml1` or `-extract`")
            if runs_git_shim(line):
                hits["git"].add(rel)
                if rel not in GIT_SHIM_FILES:
                    found.append(f"{rel}:{number}: runs the /usr/bin/git shim; resolve the developer dir's real git")
    for rel in sorted(set(PLUTIL_P_FILES) - hits["plutil"]):
        found.append(f"{rel}: listed for plutil -p but no longer matches; drop the entry")
    for rel in sorted(set(GIT_SHIM_FILES) - hits["git"]):
        found.append(f"{rel}: listed for the git shim but no longer matches; drop the entry")

    english = set(readme_code(readmes.get("README.md", "")))
    if not english:
        found.append("README.md: no code lines found; the README code-block check cannot judge the copies")
    for rel, text in sorted(readmes.items()):
        if rel == "README.md":
            continue
        for line in readme_code(text):
            if line not in english:
                found.append(f"{rel}: code line not in README.md, keep code blocks English: {line.strip()[:80]}")
    return found


def load() -> tuple[dict[str, str], dict[str, str]]:
    paths = [ROOT / "mole", ROOT / "mo", ROOT / "install.sh"]
    paths += sorted((ROOT / "bin").glob("*.sh")) + sorted((ROOT / "lib").rglob("*.sh"))
    shell = {p.relative_to(ROOT).as_posix(): p.read_text(encoding="utf-8") for p in paths if p.is_file()}
    readmes = {p.name: p.read_text(encoding="utf-8") for p in sorted(ROOT.glob("README*.md"))}
    return shell, readmes


def self_test() -> int:
    shell, readmes = load()
    if problems(shell, readmes):
        print("self-test: the current tree is not clean")
        return 1
    caught = {
        "plutil -p": ("lib/new.sh", 'value=$(plutil -p "$plist" | grep Key)'),
        "plutil -p, full path": ("lib/new.sh", 'value=$(/usr/bin/plutil -p "$plist")'),
        "git shim": ("lib/new.sh", 'run_with_timeout 5 /usr/bin/git -C "$dir" rev-parse'),
        "git shim, quoted": ("lib/new.sh", 'out=$("/usr/bin/git" ls-files)'),
        "git shim, quoted argument": ("lib/new.sh", '/usr/bin/git "$@"'),
        "git shim, variable argument": ("lib/new.sh", "/usr/bin/git $args"),
        "git shim, continued line": ("lib/new.sh", 'run_with_timeout 5 /usr/bin/git \\\n    -C "$dir" ls-files'),
        "git shim, in a quoted substitution": ("lib/new.sh", 'head="$(/usr/bin/git rev-parse HEAD)"'),
        "stub variable run": ("lib/new.sh", '"$MOLE_SYSTEM_GIT_STUB" ls-remote --tags'),
        "stub variable run, braces": ("lib/new.sh", "out=$(${INSTALLER_SYSTEM_GIT_STUB} --version)"),
    }
    ignored = {
        "plutil -p in a comment": ("lib/new.sh", "    # plutil -p is not parseable"),
        "git shim in a trailing comment": ("lib/new.sh", "x=1 # never run /usr/bin/git ls-files"),
        "git shim comparison": ("lib/new.sh", '[[ "$git_bin" == /usr/bin/git || "$git_bin" -ef /usr/bin/git ]]'),
        "git shim assignment": ("lib/new.sh", 'STUB="/usr/bin/git"'),
        "derived real git": ("lib/new.sh", 'git_bin="$developer_dir/usr/bin/git"'),
        "git shim in an echo": ("lib/new.sh", 'echo "Install the tools; /usr/bin/git is only a stub"'),
        "git shim in a log message": ("lib/new.sh", 'log_warning "/usr/bin/git opens the installer"'),
        "git shim in a test expression": ("lib/new.sh", '[ -x /usr/bin/git -a -d "$dir" ]'),
        "stub variable comparison": ("lib/new.sh", '[[ "$git_bin" == "$MOLE_SYSTEM_GIT_STUB" ]] || return 0'),
        "stub variable assignment": ("lib/new.sh", 'MOLE_SYSTEM_GIT_STUB="/usr/bin/git"'),
    }
    failed = 0
    for name, (rel, text) in caught.items():
        trial = dict(shell)
        trial[rel] = text
        if not problems(trial, readmes):
            print(f"self-test: {name} was not caught")
            failed = 1
    for name, (rel, text) in ignored.items():
        trial = dict(shell)
        trial[rel] = text
        if problems(trial, readmes):
            print(f"self-test: {name} was reported but is allowed")
            failed = 1
    copies = [r for r in readmes if r != "README.md"]
    if copies:
        trial = dict(readmes)
        trial[copies[0]] = readmes[copies[0]] + "\n```bash\nmo clean  # 清理\n清理完成，释放 2GB\n```\n"
        if not problems(shell, trial):
            print("self-test: a localized README code line was not caught")
            failed = 1
        trial[copies[0]] = readmes[copies[0]] + "\n```bash\n# 预览\nmo clean --dry-run  # 预览\n```\n"
        if problems(shell, trial):
            print("self-test: a localized README comment was reported but is allowed")
            failed = 1
    else:
        print("self-test: no README copies to test")
        failed = 1
    for name, allowlist in (("plutil -p", PLUTIL_P_FILES), ("git shim", GIT_SHIM_FILES)):
        saved = dict(allowlist)
        allowlist["lib/gone.sh"] = "stale"
        if not any("lib/gone.sh" in line and "drop the entry" in line for line in problems(shell, readmes)):
            print(f"self-test: a stale {name} allowlist entry was not caught")
            failed = 1
        allowlist.clear()
        allowlist.update(saved)
    print("source-bans-self-test-ok" if not failed else "source-bans-self-test-failed")
    return failed


def main() -> int:
    if "--self-test" in sys.argv:
        return self_test()
    found = problems(*load())
    if found:
        print("source bans:")
        for line in found:
            print(f"  {line}")
        return 1
    print("source-bans-ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
