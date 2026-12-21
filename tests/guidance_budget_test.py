"""Routing checks for path-scoped guidance."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import check_guidance_budget as budget


class RulePaths(unittest.TestCase):
    def test_misspelled_key_cannot_supply_paths(self):
        text = '---\npath:\n  - "tests/**"\n---\n'
        self.assertEqual(budget.rule_paths(text), [])

    def test_only_paths_items_are_checked(self):
        text = """---
tags:
  - "shell"
paths:
  - "lib/*.sh"
  - "tests/**"
owners:
  - "maintainers"
---
"""
        self.assertEqual(budget.rule_paths(text), ["lib/*.sh", "tests/**"])


if __name__ == "__main__":
    unittest.main()
