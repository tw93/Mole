"""Exercise the audit with shell source as data only."""

import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import audit_destructive_sinks as audit


class SafetyCommentTests(unittest.TestCase):
    def inspect(self, source):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fixture.sh"
            path.write_text(source, encoding="utf-8")
            return audit.inspect_file(path)

    def test_argument_text_cannot_justify_deletion(self):
        source = """\
rm -rf "$scratch # SAFE: part of the path"
find "$scratch" -name 'x # SAFE: literal pattern' -delete
rm -rf "$scratch"; echo " # SAFE: printed text" # unrelated
"""
        self.assertEqual(self.inspect(source), [
            (1, "raw recursive rm requires '# SAFE: <one-sentence reason>'"),
            (2, "raw find -delete requires '# SAFE: <one-sentence reason>'"),
            (3, "raw recursive rm requires '# SAFE: <one-sentence reason>'"),
        ])

    def test_escaped_space_does_not_start_a_comment(self):
        self.assertEqual(len(self.inspect(r"rm -rf foo\ # SAFE: argument text")), 1)
        self.assertEqual(self.inspect(r"rm -rf foo\  # SAFE: actual comment"), [])

    def test_continued_quoted_text_is_not_a_comment(self):
        source = 'find . -name "foo\\\n-delete # SAFE: quoted text" -delete\n'
        self.assertEqual(len(self.inspect(source)), 1)
        self.assertEqual(self.inspect(source.rstrip() + ' # SAFE: real comment\n'), [])

    def test_real_comments_after_quoted_hashes(self):
        source = """\
rm -rf "$scratch # part" # SAFE: isolated scratch directory
find "$scratch" -name 'x # part' -delete # SAFE: isolated scratch files
"""
        self.assertEqual(self.inspect(source), [])

    def test_backticks_and_process_substitution_are_not_output_only(self):
        source = """\
echo `rm -rf "$scratch"`
printf "%s" "`rm -rf "$scratch"`"
echo <(rm -rf "$scratch")
echo >(rm -rf "$scratch")
echo `find "$scratch" -delete`
echo <(find "$scratch" -delete)
"""
        self.assertEqual(self.inspect(source), [
            (1, "raw recursive rm requires '# SAFE: <one-sentence reason>'"),
            (2, "raw recursive rm requires '# SAFE: <one-sentence reason>'"),
            (3, "raw recursive rm requires '# SAFE: <one-sentence reason>'"),
            (4, "raw recursive rm requires '# SAFE: <one-sentence reason>'"),
            (5, "raw find -delete requires '# SAFE: <one-sentence reason>'"),
            (6, "raw find -delete requires '# SAFE: <one-sentence reason>'"),
        ])
        # Plain prose mentioning rm/find without executable substitution stays allowed.
        self.assertEqual(self.inspect('echo "rm -rf $scratch"\nprintf "%s\\n" "find $scratch -delete"\n'), [])


if __name__ == "__main__":
    unittest.main()
