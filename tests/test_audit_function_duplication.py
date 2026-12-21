import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
AUDIT = ROOT / "scripts" / "audit_function_duplication.py"


class FunctionBoundaries(unittest.TestCase):
    def test_comments_on_braces_preserve_adjacent_helpers(self):
        with TemporaryDirectory(dir=ROOT) as directory:
            root = Path(directory)
            (root / "lib").mkdir()
            script = root / "scripts" / AUDIT.name
            script.parent.mkdir()
            script.write_bytes(AUDIT.read_bytes())
            helper = """() {
    local rc=$1
    if check "$rc"; then
        return 0
    fi
    return 1
}
"""
            source = root / "lib" / "sample.sh"
            source.write_text("setup() {\n    :\n} # setup ends here\n"
                              + "first" + helper + "second" + helper.replace("{", "{ # copy"),
                              encoding="utf-8")
            result = subprocess.run([sys.executable, script, "--list"], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines()[:3], [
                "[2] NEW",
                "    first  (lib/sample.sh)",
                "    second  (lib/sample.sh)",
            ])


if __name__ == "__main__":
    unittest.main()
