#!/usr/bin/env python3
"""Tests for scripts/release_ledger_check.py against a throwaway git repository.

The fixture has a plain tag V1.0.0 on main, a side branch tagged V1.0.0-linux
that a plain tag never contains, and fix commits after V1.0.0, so each rule of
the check meets a row it must report and a row it must leave alone.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.dont_write_bytecode = True  # loading the check must not leave scripts/__pycache__
spec = importlib.util.spec_from_file_location("ledger", ROOT / "scripts" / "release_ledger_check.py")
ledger = importlib.util.module_from_spec(spec)
sys.modules["ledger"] = ledger
spec.loader.exec_module(ledger)

GIT_ENV = {
    "GIT_AUTHOR_NAME": "Fixture",
    "GIT_AUTHOR_EMAIL": "fixture@example.invalid",
    "GIT_COMMITTER_NAME": "Fixture",
    "GIT_COMMITTER_EMAIL": "fixture@example.invalid",
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_NOSYSTEM": "1",
}


class LedgerFixture(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = tempfile.TemporaryDirectory()
        cls.repo = Path(cls.tmp.name)
        cls.git("init", "-q", "-b", "main")
        cls.shipped = cls.commit("feat: shipped change")
        cls.git("tag", "V1.0.0")
        cls.git("checkout", "-q", "-b", "linux")
        cls.linux = cls.commit("fix: linux only change")
        cls.git("tag", "V1.0.0-linux")
        cls.git("checkout", "-q", "main")
        cls.cited_fix = cls.commit("fix(clean): a fix with an incident row")
        cls.uncited_fix = cls.commit("fix(analyze): a fix with no incident row")
        cls.feature = cls.commit("feat(clean): not a fix")
        cls.unreleased = cls.cited_fix

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    @classmethod
    def git(cls, *args: str) -> str:
        env = {**os.environ, **GIT_ENV}
        out = subprocess.run(
            ["git", "-C", str(cls.repo), "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false",
             "-c", "core.hooksPath=" + os.devnull, *args],
            capture_output=True, text=True, env=env, check=True,
        )
        return out.stdout.strip()

    @classmethod
    def commit(cls, message: str) -> str:
        cls.git("commit", "-q", "--allow-empty", "-m", message)
        return cls.git("rev-parse", "--short=8", "HEAD")

    def run_check(self, sync: str, incidents: str = "") -> tuple[int, str]:
        sync_path = self.repo / "SYNC.md"
        incidents_path = self.repo / "incidents.md"
        sync_path.write_text(sync, "utf-8")
        incidents_path.write_text(incidents, "utf-8")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            status = ledger.main(["--repo", str(self.repo), "--sync", str(sync_path), "--incidents", str(incidents_path)])
        return status, out.getvalue()

    def test_skill_distribution_reminder_tracks_committed_version_only(self) -> None:
        self.addCleanup(self.git, "checkout", "-q", "main")
        self.git("checkout", "-q", "--detach")
        manifest = self.repo / "plugins/mole/package.json"
        manifest.parent.mkdir(parents=True)
        manifest.write_text('{"version":"0.1.10"}', "utf-8")
        self.git("add", "plugins/mole/package.json")
        before = self.commit("feat: add skill package")
        self.git("tag", "V1.1.0", before)
        self.addCleanup(self.git, "tag", "-d", "V1.1.0")

        manifest.write_text('{"version":"0.1.11"}', "utf-8")
        status, out = self.run_check("")
        self.assertEqual(status, 0, out)
        self.assertNotIn("dsh-mole", out)
        self.git("add", "plugins/mole/package.json")
        self.commit("chore: bump skill version")
        status, out = self.run_check("")
        self.assertEqual(status, 0, out)
        self.assertIn("dsh-mole@0.1.11", out)
        self.assertIn("mole.fit", out)
        self.assertIn("SkillHub", out)

    def test_not_released_row_for_a_tagged_commit_fails(self) -> None:
        status, out = self.run_check(f"| Row | Implemented in Mole CLI (macOS) source (`{self.shipped}`), not released; Not checked (Mole Mac) | x |\n")
        self.assertEqual(status, 1, out)
        self.assertIn(f"SYNC.md:1: `{self.shipped}` is in V1.0.0", out)

    def test_bare_source_claim_and_trailing_not_released_sentence_fail(self) -> None:
        sync = (
            f"| Row | Implemented in source (`{self.shipped}`) | evidence |\n"
            f"| Row | Implemented (Mole CLI (macOS), `{self.shipped}`) | evidence. Not released. |\n"
        )
        status, out = self.run_check(sync)
        self.assertEqual(status, 1, out)
        self.assertIn("SYNC.md:1:", out)
        self.assertIn("SYNC.md:2:", out)

    def test_a_row_that_names_the_shipping_tag_passes_even_at_sentence_end(self) -> None:
        sync = (
            f"| Row | Implemented in Mole CLI (macOS) source (`{self.shipped}`), released in V1.0.0; Pending (Mole CLI (Linux)) | x |\n"
            f"Implemented in source (Mole CLI (macOS), `{self.shipped}`), released in V1.0.0.\n"
        )
        status, out = self.run_check(sync)
        self.assertEqual(status, 0, out)

    def test_a_sibling_tag_is_not_a_plain_release(self) -> None:
        status, out = self.run_check(f"| Row | Implemented in Mole CLI (macOS) source (`{self.shipped}`), released in V1.0.0-linux | x |\n")
        self.assertEqual(status, 1, out)

    def test_other_products_and_unreleased_commits_pass(self) -> None:
        sync = (
            f"| Row | Implemented in Mole CLI (Linux) source (`{self.linux}`), not released | x |\n"
            f"| Row | Implemented in Mole CLI (macOS) source (`{self.unreleased}`), not released | x |\n"
            "| Row | Implemented in Mole Mac source (`0c59bca07`), not released | x |\n"
        )
        status, out = self.run_check(sync)
        self.assertEqual(status, 0, out)

    def test_default_base_uses_highest_reachable_plain_version(self) -> None:
        # Lexical sorting would pick 1.9.0. A global tag search would pick
        # 2.0.0 on the side branch, and a loose suffix match 1.11.0-linux.
        for tag, commit in (
            ("V1.9.0", self.shipped),
            ("V1.10.0", self.cited_fix),
            ("V1.11.0-linux", self.feature),
            ("V2.0.0", self.linux),
        ):
            self.git("tag", tag, commit)
            self.addCleanup(self.git, "tag", "-d", tag)

        status, out = self.run_check("")
        self.assertEqual(status, 0, out)
        self.assertIn("fix commits since V1.10.0", out)
        self.assertNotIn(self.cited_fix, out)
        self.assertIn(self.uncited_fix, out)

    def test_uncited_fix_commits_are_reported_without_failing(self) -> None:
        incidents = f"| I-01 | 2026-01-01 | symptom | unknown | {self.cited_fix} | review | `t` |\n"
        status, out = self.run_check("nothing to check\n", incidents)
        self.assertEqual(status, 0, out)
        self.assertIn("fix commits since V1.0.0", out)
        self.assertIn(f"{self.uncited_fix} fix(analyze): a fix with no incident row", out)
        self.assertNotIn("a fix with an incident row", out)
        self.assertNotIn("not a fix", out)
        self.assertIn("release-ledger-ok uncited_fixes=1", out)


if __name__ == "__main__":
    unittest.main(verbosity=1)
