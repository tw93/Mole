"""Exercise release evidence in SYNC rows without a Git checkout or tags."""

import sys
import unittest
from pathlib import Path
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import release_ledger_check as ledger


class LedgerTagTextTests(unittest.TestCase):
    def findings(self, evidence):
        repo = Mock(spec=ledger.Repo)
        repo.plain_tags.return_value = ["V1.2.3"]
        repo.resolve.return_value = "abcdef01" * 5
        repo.plain_tags_containing.return_value = {"V1.2.3"}
        row = f"| Mole CLI (macOS) | Implemented in source (`abcdef01`) | {evidence} |"
        return ledger.stale_sync_claims(repo, row, "SYNC.md")

    def test_extended_tag_cannot_clear_a_stale_claim(self):
        for suffix in (".rc1", "+build.7", ".4", "-linux"):
            with self.subTest(suffix=suffix):
                self.assertEqual(self.findings(f"tested `V1.2.3{suffix}`"), [
                    "SYNC.md:1: `abcdef01` is in V1.2.3 but the row still reads as unreleased"
                ])

    def test_plain_tag_with_punctuation_still_clears_the_claim(self):
        for text in ("released in V1.2.3.", "released in `V1.2.3`, verified"):
            with self.subTest(text=text):
                self.assertEqual(self.findings(text), [])


if __name__ == "__main__":
    unittest.main()
