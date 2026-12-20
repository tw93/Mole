"""Check automatic risk classification across a real Git rename without commits."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import risk_tier as risk


class RenameRiskTests(unittest.TestCase):
    def test_move_preserves_source_and_destination_tiers(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ):
            for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"):
                os.environ.pop(key, None)
            os.environ.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
            root = Path(directory)

            def git(*args):
                return subprocess.check_output(["git", "-C", directory, *args], text=True).strip()

            git("init", "-q", "--template=")
            git("config", "diff.renames", "true")
            source = "lib/core/file_ops.sh"
            target = "scripts/check.sh"
            (root / source).parent.mkdir(parents=True)
            (root / target).parent.mkdir()
            (root / source).write_text("# fixture\n", encoding="utf-8")
            git("add", source)
            base = git("write-tree")
            git("mv", source, target)
            self.assertEqual(git("diff", "--name-status", base), f"R100\t{source}\t{target}")

            # Supply only the base tree. Path discovery still runs Git against the fixture.
            real_git = risk.git

            def with_base(*args):
                return [base] if args[0] == "merge-base" else real_git(*args)

            with patch.object(risk, "PROJECT_ROOT", root), patch.object(risk, "git", with_base):
                hits = risk.tiers_for(risk.pending_paths())
            self.assertEqual([(name, paths) for name, _, paths in hits], [
                ("ci", [target]),
                ("deletion", [source]),
                ("privilege", [source]),
            ])


if __name__ == "__main__":
    unittest.main()
