import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
AUDIT = ROOT / "scripts" / "audit_bats_assertions.py"


class FinalTest(unittest.TestCase):
    def test_unclosed_final_body_reports_its_header(self):
        with TemporaryDirectory(dir=ROOT) as directory:
            source = Path(directory) / "sample.bats"
            prefix = '@test "closed" {\n    [[ -f "$file" ]]\n}\n'
            for suffix in ('@test "unfinished" {\n    [[ -f "$file" ]]\n    :\n',
                           '@test "hidden" {\n    cat <<DATA\n}\n'):
                with self.subTest(suffix=suffix):
                    source.write_text(prefix + suffix, encoding="utf-8")
                    result = subprocess.run([sys.executable, AUDIT, source], capture_output=True, text=True)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn(f"{source}:4: this test never closed before the end of the file", result.stdout)
            source.write_text(prefix.rstrip(), encoding="utf-8")
            result = subprocess.run([sys.executable, AUDIT, source], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout)


if __name__ == "__main__":
    unittest.main()
