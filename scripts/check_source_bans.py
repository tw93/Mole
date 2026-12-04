#!/usr/bin/env python3
"""Source patterns AGENTS.md forbids, held by a gate instead of prose alone.

    python scripts/check_source_bans.py [--self-test]

Each ban below is written in AGENTS.md and mechanical enough that a pattern decides it:

- `ForEach-Object -Parallel` exists only in pwsh 7; the target is Windows PowerShell 5.1 (AGENTS.md
  Compatibility). The `foreach` and `%` aliases count, and so does `-Parallel` after other parameters
  (`ForEach-Object -ThrottleLimit 4 -Parallel`); the match stops at a script block, pipe or `;`, since
  `-Parallel` takes the block itself. Every tracked .ps1 file is scanned.
- A GitHub Actions `uses:` must name a 40-hex commit SHA, never a tag or branch (AGENTS.md CI). Local `./`
  actions and `docker://` images are not GitHub actions and are skipped.
- A caller that ignores `Remove-SafeItem`'s boolean assigns it (`$null = ...` or `$ok = ...`), as AGENTS.md
  Safety Rules says; piping it to `Out-Null` is not accepted, and no production call does that today. Only
  production sources are scanned (mole.ps1, install.ps1, quick-install.ps1, bin, lib); tests consume the result
  through `| Should`. Only the statement-initial form is checked: a code line that starts with the command while
  the previous code line does not continue into it (ending in `=`, `|`, `(`, `,` or a backtick). Other bare
  forms, such as after `;` on one line, are not caught.

The existing WMI ban is `Does not use Get-WmiObject, gwmi or wmic` in tests/Core.Tests.ps1, and the BOM rule is
enforced by the Windows PowerShell 5.1 parse step in .github/workflows/check.yml; they are not repeated here.
Before matching, PowerShell lines lose their string literals ('...' and "..."), here-string bodies, `<# ... #>`
blocks and `#` comments, so text that only mentions a pattern never trips a ban. A `#` counts as a comment at
the start of a line or after whitespace, the cases PowerShell treats as a comment in practice. Allowlists would only shrink; none is needed today.
Standard library only, so it runs on the Mac and the Windows runner (tests/review_gates_test.py).
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# The command (or its alias at the start of a pipeline element), then parameters up to -Parallel, never past a
# script block, pipe or statement end.
PARALLEL = re.compile(r"(?i)(?:\b(?:ForEach-Object|foreach)\b|(?:^|[|;({])\s*%)(?=\s)[^|;{}]*?\s-Parallel\b")
SINGLE = re.compile(r"'(?:[^']|'')*'")
DOUBLE = re.compile(r'"(?:[^"`]|`.)*"')
COMMENT = re.compile(r"(?:^|(?<=\s))#.*")
USES = re.compile(r"^\s*(?:-\s+)?uses:\s*['\"]?([^'\"\s#]+)")
PINNED = re.compile(r"@[0-9a-f]{40}\Z")
BARE_REMOVE = re.compile(r"(?i)^\s*Remove-SafeItem(?![\w-])")
CONTINUES = ("=", "|", "(", ",", "`")
PRODUCTION = re.compile(r"\A(?:mole\.ps1|install\.ps1|quick-install\.ps1|bin/.+\.ps1|lib/.+\.ps1)\Z")
WORKFLOW = re.compile(r"\A\.github/(?:workflows/[^/]+\.ya?ml|actions/.+/action\.ya?ml)\Z")


def code_lines(text: str) -> list[tuple[int, str]]:
    """PowerShell code with strings, here-string bodies, block comments and # comments removed."""
    lines, in_block, here_end = [], False, None
    for number, line in enumerate(text.replace("\r\n", "\n").split("\n"), 1):
        if here_end:
            if line.startswith(here_end):
                here_end = None
            continue
        if in_block:
            if "#>" not in line:
                continue
            line, in_block = line.split("#>", 1)[1], False
        code = DOUBLE.sub('""', SINGLE.sub("''", line))
        if "<#" in code:
            head, _, tail = code.partition("<#")
            if "#>" in tail:
                code = head + tail.split("#>", 1)[1]
            else:
                code, in_block = head, True
        here = re.search(r"@(['\"])\s*$", code)
        if here:
            code, here_end = code[:here.start()] + "''", here.group(1) + "@"
        code = COMMENT.sub("", code).rstrip()
        if code.strip():
            lines.append((number, code))
    return lines


def ps_problems(rel: str, text: str) -> list[str]:
    found = []
    lines = code_lines(text)
    for index, (number, line) in enumerate(lines):
        if PARALLEL.search(line):
            found.append(f"{rel}:{number}: ForEach-Object -Parallel is pwsh 7 only; the target is Windows PowerShell 5.1")
        if PRODUCTION.match(rel) and BARE_REMOVE.match(line):
            previous = lines[index - 1][1].rstrip() if index else ""
            if not previous.endswith(CONTINUES):
                found.append(f"{rel}:{number}: bare Remove-SafeItem leaks its boolean; assign it to $null or a variable")
    return found


def workflow_problems(rel: str, text: str) -> list[str]:
    found = []
    for number, line in enumerate(text.replace("\r\n", "\n").split("\n"), 1):
        match = USES.match(line)
        if not match:
            continue
        ref = match.group(1)
        if ref.startswith(("./", "docker://")):
            continue
        if not PINNED.search(ref):
            found.append(f"{rel}:{number}: {ref} is not pinned to a 40-hex commit SHA")
    return found


def problems(files: dict[str, str]) -> list[str]:
    found = []
    for rel, text in sorted(files.items()):
        if rel.endswith(".ps1"):
            found.extend(ps_problems(rel, text))
        elif WORKFLOW.match(rel):
            found.extend(workflow_problems(rel, text))
    return found


def load() -> dict[str, str]:
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z"], capture_output=True, check=True).stdout
    files = {}
    for rel in out.decode("utf-8").split("\0"):
        if rel and (rel.endswith(".ps1") or WORKFLOW.match(rel)) and (ROOT / rel).is_file():
            files[rel] = (ROOT / rel).read_text(encoding="utf-8-sig", errors="replace")
    return files


def self_test() -> int:
    base = load()
    if problems(base):
        print("self-test: the current tree is not clean")
        return 1
    bad = {
        "ForEach-Object -Parallel": ("lib/new.ps1", "$items | ForEach-Object -Parallel { $_ }\n"),
        "% -Parallel": ("tests/New.Tests.ps1", "$items | % -Parallel { $_ }\n"),
        "foreach -Parallel": ("bin/new.ps1", "$items | foreach -Parallel { $_ }\n"),
        "-Parallel after other parameters": ("lib/new.ps1", "$items | ForEach-Object -ThrottleLimit 4 -Parallel { $_ }\n"),
        "% at the start of a statement": ("lib/new.ps1", "% -Parallel { $_ }\n"),
        "unpinned uses": (".github/workflows/new.yml", "    steps:\n      - uses: actions/checkout@v4\n"),
        "unpinned short SHA": (".github/workflows/new.yml", "      - uses: actions/checkout@3d3c42e\n"),
        "bare Remove-SafeItem": ("bin/new.ps1", "if ($x) {\n    Remove-SafeItem -Path $p -Recurse\n}\n"),
        "bare Remove-SafeItem continued": ("lib/new.ps1", "Remove-SafeItem -Path $p `\n    -Recurse\n"),
        "Remove-SafeItem piped to Out-Null": ("lib/new.ps1", "Remove-SafeItem -Path $p | Out-Null\n"),
        "Remove-SafeItem redirected to $null": ("bin/new.ps1", "Remove-SafeItem -Path $p > $null\n"),
    }
    good = {
        "comment mentions -Parallel": ("lib/new.ps1", "# never ForEach-Object -Parallel here\n<#\n$a | ForEach-Object -Parallel {}\n#>\n"),
        "trailing comment mentions -Parallel": ("lib/new.ps1", "$a | ForEach-Object { $_ }  # not ForEach-Object -Parallel\n"),
        "string mentions -Parallel": ("lib/new.ps1", "Write-Host 'ForEach-Object -Parallel is pwsh 7 only'\n$m = \"use % -Parallel? no\"\n"),
        "here-string mentions -Parallel": ("lib/new.ps1", "$h = @'\n$a | ForEach-Object -Parallel {}\nRemove-SafeItem -Path $p\n'@\n"),
        "foreach loop": ("lib/new.ps1", "foreach ($x in $items) { $x }\n$a % $b\n"),
        "pinned uses": (".github/workflows/new.yml", "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7\n"),
        "local action": (".github/workflows/new.yml", "      - uses: ./.github/actions/setup\n"),
        "assigned Remove-SafeItem": ("bin/new.ps1", "$null = Remove-SafeItem -Path $p\n$ok =\n    Remove-SafeItem -Path $p\n"),
        "test Remove-SafeItem": ("tests/New.Tests.ps1", "Remove-SafeItem -Path $p | Should -BeTrue\nRemove-SafeItem -Path $p\n"),
        "Remove-SafeItems": ("lib/new.ps1", "Remove-SafeItems -Paths $p\n"),
    }
    failed = 0
    for name, (rel, text) in bad.items():
        trial = dict(base)
        trial[rel] = text
        if len(problems(trial)) != 1:
            print(f"self-test: {name} was not caught exactly once: {problems(trial)}")
            failed = 1
    for name, (rel, text) in good.items():
        trial = dict(base)
        trial[rel] = text
        if problems(trial):
            print(f"self-test: {name} was flagged: {problems(trial)}")
            failed = 1
    print("source-bans-self-test-ok" if not failed else "source-bans-self-test-failed")
    return failed


def main() -> int:
    if "--self-test" in sys.argv:
        return self_test()
    found = problems(load())
    if found:
        print("source bans:")
        for line in found:
            print(f"  {line}")
        return 1
    print("source-bans-ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
