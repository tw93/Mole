import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
AUDIT = ROOT / "scripts" / "audit_bats_assertions.py"


class InlineComments(unittest.TestCase):
    def test_only_shell_comments_are_ignored(self):
        with TemporaryDirectory(dir=ROOT) as directory:
            source = Path(directory) / "comments.bats"
            source.write_text("""@test "comments" {
    [[ "$value" == "a # b" ]] # expected label
    (( count > 0 )) # check count
    ! grep missing file # no || guard
    [[ "$value" == 'a # b' ]] || return 1 # guarded
    ! grep '# tag' file || return 1
    ! grep foo#tag file || return 1
    ! grep foo\\ #tag file || return 1
    run bash <<'EOF'
[[ -f "$file" ]] # inner check
:
EOF
    [[ -f "$file" ]] # final
}
""", encoding="utf-8")
            result = subprocess.run([sys.executable, AUDIT, source], capture_output=True, text=True)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertEqual(len(result.stdout.splitlines()), 4, result.stdout)
            for line, kind in [(2, "[["), (3, "(("), (4, "'! cmd'"), (10, "[[")]:
                self.assertIn(f"{source}:{line}: bare {kind}", result.stdout)


if __name__ == "__main__":
    unittest.main()
