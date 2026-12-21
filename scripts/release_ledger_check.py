#!/usr/bin/env python3
"""Release ledgers that a published tag has made stale.

    python3 scripts/release_ledger_check.py [--repo DIR] [--sync PATH] [--incidents PATH] [--base TAG]

Two ledgers drifted behind releases in two audits running, so the release-flow
pre-flight runs this before tagging and again after publishing.

(a) Fails: a SYNC.md claim for Mole CLI (macOS) that a plain V<x.y.z> tag has
    overtaken. A claim is a segment of a line (split at `;` and `|`) that says
    "not released" or "Implemented in ... source". It is stale when a short
    SHA cited in that segment is contained in a plain tag and the line names
    no plain tag that contains it. Windows and Linux commits are never
    contained in a plain tag, and Mole Mac or Mole for Windows hashes do not
    resolve here, so their claims pass through. A row that cites a macOS
    commit only as the source of a port ("ports `ae26d9da`") inside an
    unreleased claim is reported too; name the tag that shipped it.

(b) Reports only: `fix` commits since the latest plain tag that no row of
    docs/incidents.md cites. Only a person can say whether a defect reached a
    user, so this list never fails the run.

(c) Reports only: a changed skill version needs a manual distribution check.

Exit 1 when (a) finds anything, 2 on a usage or git error, 0 otherwise.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parents[1]
PLAIN_TAG = re.compile(r"^V(\d+)\.(\d+)\.(\d+)$")
# A sentence may end right after a tag ("released in V1.68.0."); V1.68.0-linux is not plain.
PLAIN_TAG_IN_TEXT = re.compile(r"(?<![\w.-])V\d+\.\d+\.\d+(?![\w+-]|\.\w)")
SHORT_SHA = re.compile(r"`([0-9a-f]{7,12})`")
ANY_SHA = re.compile(r"\b[0-9a-f]{7,40}\b")
FIX_SUBJECT = re.compile(r"^fix(\([^)]*\))?!?:")
NOT_RELEASED = re.compile(r"\bnot released\b", re.IGNORECASE)
SOURCE_CLAIM = re.compile(r"Implemented in (?:[^;|]*?\s)?source\b")


class GitError(RuntimeError):
    pass


class Repo:
    def __init__(self, root: Path) -> None:
        self.root = root
        self._contains: dict[tuple[str, str], bool] = {}
        self._resolved: dict[str, str | None] = {}

    def git(self, *args: str, check: bool = True) -> subprocess.CompletedProcess:
        out = subprocess.run(["git", "-C", str(self.root), *args], capture_output=True, text=True)
        if check and out.returncode != 0:
            raise GitError(f"git {' '.join(args)}: {out.stderr.strip()}")
        return out

    def plain_tags(self) -> list[str]:
        tags = [t for t in self.git("tag", "--list", "V*").stdout.split() if PLAIN_TAG.match(t)]
        return sorted(tags, key=lambda t: tuple(int(x) for x in PLAIN_TAG.match(t).groups()))

    def resolve(self, sha: str) -> str | None:
        if sha not in self._resolved:
            out = self.git("rev-parse", "--verify", "--quiet", sha + "^{commit}", check=False)
            self._resolved[sha] = out.stdout.strip() if out.returncode == 0 else None
        return self._resolved[sha]

    def plain_tags_containing(self, commit: str) -> set[str]:
        """Plain tags whose history holds commit, one git call per commit."""
        if commit not in self._contains:
            out = self.git("tag", "--contains", commit, "--list", "V*")
            self._contains[commit] = {t for t in out.stdout.split() if PLAIN_TAG.match(t)}
        return self._contains[commit]

    def plain_tags_in_head(self) -> list[str]:
        merged = set(self.git("tag", "--merged", "HEAD", "--list", "V*").stdout.split())
        return [t for t in self.plain_tags() if t in merged]


def claim_segments(line: str) -> list[str]:
    """Segments of one SYNC.md line that claim source-only delivery, each with the SHAs it cites.

    Any product's "Implemented in ... source" counts: only a macOS commit is
    contained in a plain tag, so another product's claim never matches. A
    "not released" sentence that cites no SHA of its own (an evidence cell
    ending "Not released.") speaks for the commits cited elsewhere on the line.
    """
    found = []
    for segment in re.split(r"[;|]", line):
        if not (NOT_RELEASED.search(segment) or SOURCE_CLAIM.search(segment)):
            continue
        if NOT_RELEASED.search(segment) and not SHORT_SHA.search(segment):
            segment = segment + " " + " ".join(f"`{s}`" for s in SHORT_SHA.findall(line))
        found.append(segment)
    return found


def stale_sync_claims(repo: Repo, text: str, label: str) -> list[str]:
    tags = repo.plain_tags()
    found = []
    for number, line in enumerate(text.splitlines(), 1):
        segments = claim_segments(line)
        if not segments:
            continue
        named = [t for t in PLAIN_TAG_IN_TEXT.findall(line) if t in tags]
        seen = set()
        for segment in segments:
            for short in SHORT_SHA.findall(segment):
                if short in seen:
                    continue
                seen.add(short)
                commit = repo.resolve(short)
                if commit is None:
                    continue
                containing = repo.plain_tags_containing(commit)
                first = next((t for t in tags if t in containing), None)
                if first is None:
                    continue
                if any(t in containing for t in named):
                    continue
                found.append(f"{label}:{number}: `{short}` is in {first} but the row still reads as unreleased")
    return found


def incident_citations(text: str) -> set[str]:
    cited = set()
    for line in text.splitlines():
        if line.startswith("| I-"):
            cited.update(ANY_SHA.findall(line))
    return cited


def uncited_fixes(repo: Repo, text: str, base: str | None) -> tuple[str | None, list[str]]:
    if base is None:
        reachable = repo.plain_tags_in_head()
        if not reachable:
            return None, []
        base = reachable[-1]
    cited = incident_citations(text)
    log = repo.git("log", "--no-merges", "--format=%H%x09%s", f"{base}..HEAD").stdout
    found = []
    for row in log.splitlines():
        full, _, subject = row.partition("\t")
        if not FIX_SUBJECT.match(subject):
            continue
        if any(full.startswith(c) for c in cited):
            continue
        found.append(f"{full[:8]} {subject}")
    return base, found


def skill_version(repo: Repo, ref: str) -> str | None:
    """Older tags may predate the skill package. Read committed files only."""
    result = repo.git("show", f"{ref}:plugins/mole/package.json", check=False)
    if result.returncode:
        return None
    try:
        package = json.loads(result.stdout)
    except ValueError:
        return None
    version = package.get("version") if isinstance(package, dict) else None
    return version if isinstance(version, str) else None


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=PROJECT_ROOT)
    parser.add_argument("--sync", type=Path)
    parser.add_argument("--incidents", type=Path)
    parser.add_argument("--base", help="tag to list fix commits from (default: the latest plain V<x.y.z> tag in HEAD)")
    args = parser.parse_args(argv)
    root = args.repo.resolve()
    sync = args.sync or root / "SYNC.md"
    incidents = args.incidents or root / "docs" / "incidents.md"
    repo = Repo(root)
    try:
        stale = stale_sync_claims(repo, sync.read_text("utf-8"), sync.name)
        base, fixes = uncited_fixes(repo, incidents.read_text("utf-8"), args.base)
    except (GitError, OSError) as error:
        print(f"release-ledger-check: {error}", file=sys.stderr)
        return 2

    if stale:
        print("SYNC.md claims a published tag has overtaken (fix each to 'released in <tag>'):")
        for row in stale:
            print(f"  {row}")
    if base is None:
        print("No plain V<x.y.z> tag in HEAD; fix commits not listed.")
    elif fixes:
        print(f"fix commits since {base} that no docs/incidents.md row cites (report only, add a row when the defect shipped):")
        for row in fixes:
            print(f"  {row}")
    if base:
        version = skill_version(repo, "HEAD")
        if version and version != skill_version(repo, base):
            print(f"Skill changed since {base} (report only). Verify dsh-mole@{version} on npm, "
                  f"the mole.fit copy and SkillHub version {version}.")
    if stale:
        return 1
    print(f"release-ledger-ok uncited_fixes={len(fixes)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
