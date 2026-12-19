#!/usr/bin/env python3
"""
Publish a GitHub release for Void: work out the version, write the changelog
from the commits since the last release, and attach Void.dmg plus the CLI
binaries.

Runs on GitHub Actions after the .dmg has been built. It is also safe to run
locally to preview what the next release would say:

    python3 scripts/make_release.py --dmg Void.dmg --dry-run

Version rules:
  - --bump patch  bug fixes          1.0.0 -> 1.0.1
  - --bump minor  small features/UI  1.0.0 -> 1.1.0
  - --bump major  large features     1.0.0 -> 2.0.0
  - --bump auto   higher of a patch bump and the VERSION file
  - --tag vX.Y.Z  force an exact version (tag pushes and the workflow)
  - --plan-only   compute the version, write it to VERSION and to the void
                  engine entrypoint before the build, then exit

Release tags use a capital V (V1.0.0). The Void engine looks for that spelling
in `void update` and in install.sh, so keep the two in step.
"""

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys


def gh_api(path, method=None, **params):
    """Call the GitHub API. Without a method it is a GET, so params go in the
    query string; with a method they become body fields."""
    cmd = ["gh", "api"]
    if method:
        cmd += ["-X", method, path]
        for key, value in params.items():
            cmd += ["-f", f"{key}={value}"]
    else:
        if params:
            query = "&".join(f"{key}={value}" for key, value in params.items())
            path = f"{path}?{query}"
        cmd.append(path)
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode != 0:
        sys.exit(f"gh api {path} failed:\n{result.stderr}")
    return json.loads(result.stdout or "{}")


def gh_cli(*args):
    result = subprocess.run(["gh", *args], capture_output=True, text=True)
    if result.returncode != 0:
        sys.exit(f"gh {' '.join(args)} failed:\n{result.stderr}")
    return result.stdout


def version_from_repo():
    """Read VERSION."""
    try:
        text = open("VERSION", encoding="utf-8").read().strip()
        if text:
            return text
    except OSError:
        pass
    return None


def write_version(version):
    """Keep VERSION and the version inside the void engine entrypoint in step."""
    with open("VERSION", "w", encoding="utf-8") as f:
        f.write(version + "\n")
    try:
        with open("void", encoding="utf-8") as f:
            text = f.read()
        updated, count = re.subn(
            r'^VERSION="[^"]*"$', f'VERSION="{version}"', text, count=1, flags=re.MULTILINE
        )
        if count:
            with open("void", "w", encoding="utf-8") as f:
                f.write(updated)
    except OSError:
        pass


def sha256_of(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def normalise(tag):
    match = re.search(r"[vV]?(\d+(?:\.\d+)*)", tag or "")
    return match.group(1) if match else None


def version_tuple(version):
    parts = [int(p) for p in version.split(".")]
    while len(parts) < 3:
        parts.append(0)
    return tuple(parts)


def bump_patch(version):
    major, minor, patch = version_tuple(version)
    return f"{major}.{minor}.{patch + 1}"


def bump_minor(version):
    major, minor, _ = version_tuple(version)
    return f"{major}.{minor + 1}.0"


def bump_major(version):
    major, _, _ = version_tuple(version)
    return f"{major + 1}.0.0"


def next_version(repo, bump):
    """Work out the next version from the latest release and the bump choice."""
    releases = [r for r in gh_api(f"repos/{repo}/releases", per_page=100) if not r.get("draft")]
    if not releases:
        return normalise(version_from_repo()) or "1.0.0"
    latest = normalise(releases[0]["tag_name"]) or "0.0.0"
    if bump == "major":
        return bump_major(latest)
    if bump == "minor":
        return bump_minor(latest)
    if bump == "patch":
        return bump_patch(latest)
    bumped = bump_patch(latest)
    declared = normalise(version_from_repo() or "")
    return declared if declared and version_tuple(declared) > version_tuple(bumped) else bumped


def commits_since(repo, tag, sha):
    comparison = gh_api(f"repos/{repo}/compare/{tag}...{sha}", per_page=100)
    return comparison.get("commits", [])


def all_commits(repo, sha, limit=50):
    return gh_api(f"repos/{repo}/commits", sha=sha, per_page=limit)


def build_changelog(commits):
    pulls, direct = [], []
    for commit in commits:
        message = (commit["commit"]["message"] or "").strip()
        subject = message.split("\n")[0]
        match = re.search(r"\(#(\d+)\)", subject) or re.search(r"Merge pull request #(\d+)", message)
        if match:
            pulls.append((int(match.group(1)), subject, commit["sha"][:7]))
        else:
            direct.append((subject, commit["sha"][:7]))

    lines = []
    if pulls:
        lines.append("### Merged pull requests")
        for number, subject, sha in sorted(pulls, key=lambda x: -x[0]):
            lines.append(f"- [#{number}](https://github.com/{os.environ.get('GITHUB_REPOSITORY', '')}/pull/{number}) {subject} (`{sha}`)")
        lines.append("")
    if direct:
        lines.append("### Changes")
        for subject, sha in direct:
            lines.append(f"- {subject} (`{sha}`)")
        lines.append("")
    if not lines:
        lines.append("- No recorded changes.")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dmg", default="Void.dmg", help="path to the packaged .dmg")
    parser.add_argument("--assets", nargs="*", default=[],
                        help="extra release files next to the dmg (CLI binaries, checksums)")
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY"))
    parser.add_argument("--sha", default=os.environ.get("GITHUB_SHA"))
    parser.add_argument("--bump", choices=["auto", "patch", "minor", "major"], default="auto",
                        help="which number to bump from the latest release (auto = higher of patch bump and VERSION)")
    parser.add_argument("--tag", default="", help="force an exact version tag, e.g. V1.4.0")
    parser.add_argument("--plan-only", action="store_true",
                        help="compute the version, write it to VERSION and the void script, then exit")
    parser.add_argument("--dry-run", action="store_true", help="print the release instead of publishing it")
    args = parser.parse_args()

    if not args.repo:
        sys.exit("error: no repository. Set GITHUB_REPOSITORY or pass --repo owner/name")
    if not args.sha:
        args.sha = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()

    forced_tag = normalise(args.tag or "")
    if args.plan_only:
        version = forced_tag or next_version(args.repo, args.bump)
        if not version:
            sys.exit("error: could not work out a version")
        tag = f"V{version}"
        write_version(version)
        env_path = os.environ.get("GITHUB_ENV")
        if env_path:
            with open(env_path, "a", encoding="utf-8") as f:
                f.write(f"RELEASE_TAG={tag}\n")
        print(f"Build version: {tag}")
        return

    releases = [r for r in gh_api(f"repos/{args.repo}/releases", per_page=100) if not r.get("draft")]
    previous = releases[0] if releases else None

    if forced_tag:
        version = forced_tag
        commits = commits_since(args.repo, previous["tag_name"], args.sha) if previous else all_commits(args.repo, args.sha)
    elif previous:
        commits = commits_since(args.repo, previous["tag_name"], args.sha)
        if not commits:
            print(f"Nothing to release: no commits since {previous['tag_name']}.")
            return
        version = next_version(args.repo, args.bump)
    else:
        version = normalise(version_from_repo()) or "1.0.0"
        commits = all_commits(args.repo, args.sha)

    tag = f"V{version}"
    body = "\n".join([
        f"## Void {tag}",
        "",
        build_changelog(commits),
        "---",
        "",
        f"Built on GitHub Actions (macOS runner) from commit `{args.sha[:7]}`.",
        "The Void app requires macOS 15.4+ on Apple Silicon. The command-line engine "
        "runs on macOS 12+ on Apple Silicon and Intel.",
        "The build is not signed with an Apple developer certificate, so Gatekeeper "
        "will ask you to confirm the first launch (right-click → Open, or "
        "`xattr -dr com.apple.quarantine Void.app`).",
    ])

    if not os.path.exists(args.dmg):
        sys.exit(f"error: {args.dmg} not found — run build.sh and package the .dmg first")

    size = os.path.getsize(args.dmg)
    checksum = sha256_of(args.dmg)
    body += f"\n\n`Void.dmg` — {size / 1024 / 1024:.1f} MB · sha256 `{checksum}`"

    extra = [path for path in args.assets if os.path.exists(path)]
    if extra:
        body += "\n\nAlso attached: " + ", ".join(f"`{os.path.basename(p)}`" for p in extra)

    if args.dry_run:
        print(f"Next release: {tag} ({len(commits)} commits since the previous release)\n")
        print(body)
        return

    files = [args.dmg] + extra
    existing = next((r for r in releases if r["tag_name"] == tag), None)
    if existing:
        gh_api(f"repos/{args.repo}/releases/{existing['id']}", method="PUT", body=body, name=f"Void {tag}")
        gh_cli("release", "upload", tag, *files, "--clobber")
        print(f"Updated release {tag} with new assets.")
    else:
        gh_cli("release", "create", tag, *files,
               "--title", f"Void {tag}", "--notes", body, "--target", args.sha)
        print(f"Created release {tag}.")


if __name__ == "__main__":
    main()
