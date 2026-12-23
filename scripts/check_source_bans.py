#!/usr/bin/env python3
"""Shell patterns the safety contract forbids, held by a gate instead of prose alone.

    python3 scripts/check_source_bans.py [--self-test]

Each ban below is written in AGENTS.md (Safety contract) or .claude/rules/clean-uninstall.md, and is
mechanical enough that a pattern decides it:

- Package-manager scope (No root path deletion; Uninstall delegates removal): never `paccache -rk0`,
  `pacman -Scc`, `apt-get clean`, `apt-get purge`, `apt-get --autoremove`, `dnf clean`, `dnf autoremove`,
  `journalctl --vacuum-size=1`, nor rpm-ostree dropping a deployment, every layer or the session (`cleanup --pending`
  or `--rollback`, `uninstall --all` or `--reboot`, `reset`, `rollback`, `rebase`, `override remove`); a line that only shows the user such a command passes;
  the owner keeps its own confirmation, so no `--noconfirm`, no `-y` / `--yes` / `--assume-yes` passed
  to a package manager (also inside combined short flags such as apt's `-qy`; pacman, yay and paru only
  for a bare `-y`, since in their combined flags `y` means refresh), no `yes |` piped into one, and no
  `flatpak uninstall --noninteractive` unless it is clean's `--unused` run, which stays allowed.
- GNU tools only: no BSD spellings `sed -i ''`, `du -I`, `find ... -flags`, `stat -f %...`
  (GNU `stat -f -c %T` is a different option and passes).
- No environment overrides for system targets: the system-target globals are never read through
  `${VAR-...}`, `${VAR:-...}`, `${VAR:=...}`, `${VAR:+...}`, `${VAR:?...}` or a self-test default such as
  `[[ -n $VAR ]] || VAR=...`, and the removed tuning variables never come back. Not caught: `printenv`,
  `env`, indirect expansion (`${!name}`) or a test and its assignment on different lines.

Scanned: the shell code that ships (`mole`, `mo`, `install.sh`, `bin/*.sh`, `lib/**/*.sh`) plus
`scripts/*.sh`. Tests are not scanned: they reassign the globals and fake the tools on purpose.
Shell comments are stripped first, so a comment that names a banned form does not trip the gate, and
backslash-continued lines are joined into one command before matching (reported at the first line).
Array forms such as `fp=(flatpak uninstall ...)` are matched like commands, but a flag appended to the
array on a later line is not seen.
There is no allowlist today; any exception needs a reviewed entry and a reason here.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# A command word: not part of a longer name, a path, a variable or an option.
CMD = r"(?<![\w/${.-])"
ARGS = r"\s+(?:[^\s;|&]+\s+)*?"
END = r"(?=$|[\s;|&)\"'])"
PM = r"(?:pacman|yay|paru|apt-get|apt|aptitude|dnf5?|rpm-ostree|zypper|flatpak|snap)"
PM_YES_SHORT = r"(?:apt-get|apt|aptitude|dnf5?|rpm-ostree|zypper|flatpak|snap)"
SYSTEM_TARGETS = (
    "MOLE_SYS_APPS_DIR|MOLE_SNAP_DESKTOP_DIR|MOLE_SNAP_SNAPS_DIR|MOLE_PACMAN_DBPATH"
    "|MOLE_DOCKER_SYSTEM_SOCKETS|APT_ARCHIVES_DIR|SNAPD_SNAPS_DIR|DNF4_CACHE_DIR|DNF5_CACHE_DIR"
    "|RPM_OSTREE_CACHE_DIR|MOLE_OSTREE_BOOTED|MOLE_OS_RELEASE"
)

# A line that only prints a command for the user to run is not that command.
NOT_SHOWN = r"^(?!\s*(?:opt_hint|review_line)\b).*?"

BANS = [
    ("paccache keep 0", re.compile(CMD + r"paccache" + ARGS + r"(?:-[A-Za-z]*k\s*0(?!\d)|--keep(?:=|\s+)0(?!\d))")),
    ("pacman -Scc", re.compile(CMD + r"pacman" + ARGS + r"-S[A-Za-z]*c[A-Za-z]*c")),
    ("apt-get clean or purge", re.compile(CMD + r"apt-get" + ARGS + r"(?:clean|purge)" + END)),
    ("apt-get --autoremove", re.compile(CMD + r"apt-get" + ARGS + r"--autoremove" + END)),
    ("dnf clean or autoremove", re.compile(NOT_SHOWN + CMD + r"dnf5?" + ARGS + r"(?:clean|autoremove)" + END)),
    ("rpm-ostree drops a deployment", re.compile(
        NOT_SHOWN + CMD + r"rpm-ostree" + ARGS + r"(?:cleanup" + ARGS + r"(?:-[A-Za-z]*[pr][A-Za-z]*|--pending|--rollback)|(?:uninstall|install)" + ARGS
        + r"(?:--all|--reboot|-[A-Za-z]*r[A-Za-z]*)|reset|rollback|rebase|override\s+remove|remove" + ARGS + r"--all)" + END)),
    ("journalctl --vacuum-size=1", re.compile(r"--vacuum-size(?:=|\s+)1(?!\d)")),
    ("--noconfirm", re.compile(r"--noconfirm(?![\w-])")),
    ("yes flag to a package manager", re.compile(CMD + PM + ARGS + r"(?:-y|--yes|--assume-yes|--assumeyes)" + END)),
    ("combined short flag with y to a package manager", re.compile(CMD + PM_YES_SHORT + ARGS + r"-(?!-)[A-Za-z]*y[A-Za-z]*" + END)),
    ("yes piped into a package manager", re.compile(CMD + r"yes(?:\s+[^\s|;&]+)*\s*\|\s*(?:[^\s|;&]+\s+)*?" + PM + r"(?![\w-])")),
    ("BSD sed -i ''", re.compile(CMD + r"sed" + ARGS + r"-i\s+(?:''|\"\")" + END)),
    ("BSD du -I", re.compile(CMD + r"du" + ARGS + r"-[A-Za-z]*I")),
    ("BSD find -flags", re.compile(CMD + r"find" + ARGS + r"-flags" + END)),
    ("BSD stat -f format", re.compile(CMD + r"stat" + ARGS + r"-[A-Za-z]*f\s*['\"]?%")),
    ("system target read from the environment", re.compile(r"\$\{(?:" + SYSTEM_TARGETS + r"):?[-=+?]")),
    ("system target defaulted from the environment", re.compile(
        r"\[\[?\s+-[nz]\s+\"?\$\{?(?P<v>" + SYSTEM_TARGETS + r")\}?\"?\s+\]\]?\s*(?:\|\||&&)\s*(?:export\s+)?(?P=v)=")),
    ("removed tuning variable", re.compile(r"\b(?:MO_PURGE_PROBE_TIMEOUT|MO_PURGE_WALK_TIMEOUT|MOLE_NO_UPDATE_CHECK)\b")),
]


class NoninteractiveFlatpakUninstall:
    """flatpak uninstall --noninteractive is allowed only as clean's --unused run."""

    command = re.compile(CMD + r"flatpak" + ARGS + r"uninstall" + END)
    flag = re.compile(r"(?<![\w-])--noninteractive(?![\w-])")
    unused = re.compile(r"(?<![\w-])--unused(?![\w-])")

    def search(self, code: str) -> bool:
        return bool(self.command.search(code) and self.flag.search(code) and not self.unused.search(code))


BANS.append(("flatpak uninstall --noninteractive outside --unused", NoninteractiveFlatpakUninstall()))


def logical_lines(text: str):
    """Comment-stripped commands, backslash continuations joined, with their first line number."""
    start, parts = 0, []
    for n, line in enumerate(text.splitlines(), 1):
        code = strip_comment(line)
        if not parts:
            start = n
        stripped = code.rstrip()
        trailing = len(stripped) - len(stripped.rstrip("\\"))
        if trailing % 2 == 1:
            parts.append(stripped[:-1])
            continue
        parts.append(code)
        yield start, " ".join(parts)
        parts = []
    if parts:
        yield start, " ".join(parts)


def strip_comment(line: str) -> str:
    """Drop a shell comment: a # that starts a word outside quotes."""
    quote, escaped = "", False
    for i, ch in enumerate(line):
        if escaped:
            escaped = False
        elif ch == "\\" and quote != "'":
            escaped = True
        elif quote:
            if ch == quote:
                quote = ""
        elif ch in "'\"":
            quote = ch
        elif ch == "#" and (i == 0 or line[i - 1] in " \t;|&("):
            return line[:i]
    return line


def problems(files: dict[str, str]) -> list[str]:
    found = []
    for rel, text in sorted(files.items()):
        for n, code in logical_lines(text):
            for name, pattern in BANS:
                if pattern.search(code):
                    found.append(f"{rel}:{n}: {name}: {code.strip()}")
    return found


def load() -> dict[str, str]:
    paths = [ROOT / "mole", ROOT / "mo", ROOT / "install.sh"]
    paths += sorted((ROOT / "bin").glob("*.sh"))
    paths += sorted((ROOT / "lib").rglob("*.sh"))
    paths += sorted((ROOT / "scripts").glob("*.sh"))
    return {p.relative_to(ROOT).as_posix(): p.read_text(encoding="utf-8") for p in paths if p.is_file()}


SAMPLES = {
    "paccache keep 0": 'mole_c sudo paccache -rk0 > /dev/null',
    "pacman -Scc": 'sudo pacman -Scc --noprogressbar',
    "apt-get clean or purge": 'sudo apt-get purge -- "${apkgs[@]}"',
    "apt-get --autoremove": 'sudo apt-get remove --autoremove -- "${apkgs[@]}"',
    "journalctl --vacuum-size=1": 'mole_c sudo journalctl --vacuum-size 1M',
    "--noconfirm": 'sudo pacman -Rns --noconfirm -- "${pkgs[@]}"',
    "yes flag to a package manager": 'sudo apt-get remove \\\n    -y -- "${apkgs[@]}"',
    "combined short flag with y to a package manager": 'sudo apt-get remove -qy -- "${apkgs[@]}"',
    "yes piped into a package manager": 'yes | sudo pacman -Rns -- "${pkgs[@]}"',
    "flatpak uninstall --noninteractive outside --unused": 'local -a fp=(flatpak uninstall "$flag" --noninteractive -- "${APP_ID[i]}")',
    "dnf clean or autoremove": "mole_c sudo dnf clean packages > /dev/null 2>&1",
    "rpm-ostree drops a deployment": "mole_c sudo rpm-ostree cleanup --base --rollback",
    "BSD sed -i ''": "sed -i '' -e 's/a/b/' \"$f\"",
    "BSD du -I": 'du -sk -I .snapshots "$dir"',
    "BSD find -flags": 'find "$root" -type f -flags +nodump',
    "BSD stat -f format": "bytes=$(stat -Lf '%z' -- \"$f\")",
    "system target read from the environment": 'dir="${MOLE_SNAP_DESKTOP_DIR:+$MOLE_SNAP_DESKTOP_DIR/x}"',
    "system target defaulted from the environment": '[[ -n "$MOLE_SYS_APPS_DIR" ]] || MOLE_SYS_APPS_DIR=/usr/share/applications',
    "removed tuning variable": '[[ -n "${MOLE_NO_UPDATE_CHECK:-}" ]] && return 0',
}
# Must pass: comments, GNU forms and lookalikes that the code really uses.
CLEAN_SAMPLES = [
    "# never apt-get clean, never paccache -rk0 or pacman -Scc, no --noconfirm",
    "            # apt keeps its own confirmation (no -y); remove, not purge",
    '    [[ "$(mole_c stat -f -c %T -- "$1" 2> /dev/null)" == btrfs ]] &&',
    "elif mole_c sudo paccache -rk2 > /dev/null 2>&1; then",
    "out=$(mole_c apt-get -s autoclean 2> /dev/null)",
    "out=$(mole_c apt-get -s autoremove 2> /dev/null) || rc=$?",
    "if mole_c timeout 900 flatpak uninstall --user --unused --noninteractive > /dev/null 2>&1; then",
    "        --yes | -y) ASSUME_YES=true ;;",
    'opt_hint "Review with dnf repoquery --unneeded, remove with sudo dnf autoremove"',
    "elif mole_c sudo rpm-ostree cleanup --base --repomd > /dev/null 2>&1; then",
    'sudo rpm-ostree uninstall "${opkgs[@]}" || true',
    'echo "${#pkgs[@]} packages"  # sudo pacman -Scc',
    "mole_c sudo journalctl --vacuum-time=2weeks > /dev/null 2>&1",
    "MOLE_SYS_APPS_DIR=/usr/share/applications",
    "sudo pacman -Syu --needed bats",
    'local -a fp=(flatpak uninstall "$flag" -- "${APP_ID[i]}")',
    "        apt | apt-* | dpkg | dpkg-* | snapd | snapd-* | gdm3 | ubuntu-* | \\\n            yay | yay-* | paru | paru-* | flatpak | \\",
    'sudo stat -fc %T -- "$dir"',
    'mole_c timeout 900 flatpak uninstall --user --unused \\\n    --noninteractive > /dev/null 2>&1',
]


def self_test() -> int:
    base = load()
    failed = 0
    if problems(base):
        print("self-test: the current tree is not clean")
        return 1
    if set(SAMPLES) != {name for name, _ in BANS}:
        print("self-test: every ban needs exactly one sample")
        return 1
    for name, sample in SAMPLES.items():
        trial = dict(base)
        trial["bin/self-test.sh"] = sample + "\n"
        hits = [p for p in problems(trial) if f": {name}: " in p]
        if not hits:
            print(f"self-test: {name} was not caught")
            failed = 1
    for sample in CLEAN_SAMPLES:
        trial = dict(base)
        trial["bin/self-test.sh"] = sample + "\n"
        if problems(trial):
            print(f"self-test: a clean line tripped the gate: {sample.strip()}")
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
