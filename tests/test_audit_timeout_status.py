import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
AUDIT = ROOT / "scripts" / "audit_timeout_status.py"


class TimeoutAlternatives(unittest.TestCase):
    def test_literal_status_in_numeric_case_lists(self):
        with TemporaryDirectory(dir=ROOT) as directory:
            source = Path(directory) / "probe.sh"
            source.write_text("""case "$rc" in
    124|130) return 1 ;;
    1 | '124' | 2) return 1 ;;
    (137|"124") return 1 ;;
    1|1240) return 124 ;;
    12|24) exit 124 ;;
    # 124|143) old policy
    *) mole_rc_timeout "$rc" ;;
esac
""", encoding="utf-8")
            result = subprocess.run([sys.executable, AUDIT, source], capture_output=True, text=True)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertEqual([line.split(": compare")[0] for line in result.stdout.splitlines()],
                             [f"{source}:{number}" for number in (2, 3, 4)])


if __name__ == "__main__":
    unittest.main()
