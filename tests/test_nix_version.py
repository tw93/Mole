"""Drive the smoke test through its version check without launching a package."""

import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import test_nix_package as smoke


class ReachedHelp(Exception):
    pass


class NixVersionTests(unittest.TestCase):
    def reaches_help(self, stdout, stderr=""):
        def run(args, **kwargs):
            if args[1:] == ["--help"]:
                raise ReachedHelp
            self.assertEqual(args[1:], ["--version"])
            return subprocess.CompletedProcess(args, 0, stdout, stderr)

        def read(path):
            if path == Path(smoke.__file__).parents[1] / "mole":
                return 'VERSION="1.77.0"'
            return "#!/bin/bash"

        with patch.object(sys, "argv", ["smoke", "/nix/store/fixture"]), \
                patch.object(Path, "resolve", lambda path, **kw: path), \
                patch.object(Path, "read_text", read), \
                patch.object(smoke.os, "access", return_value=True), \
                patch.object(smoke.tempfile, "tempdir", str(Path.cwd())), \
                patch.object(subprocess, "run", side_effect=run):
            try:
                smoke.main()
            except ReachedHelp:
                return True
            except AssertionError as error:
                if "Mole version" not in str(error):
                    raise
                return False
            self.fail("smoke test skipped the help check")

    def test_exact_version_reaches_help(self):
        self.assertTrue(self.reaches_help("\nMole version 1.77.0\nInstall: Nix\n"))

    def test_wrong_version_cannot_pass_by_substring_or_stderr(self):
        for version, stderr in (("11.77.0", ""), ("1.77.0-rc1", ""), ("1.76.0", "1.77.0")):
            with self.subTest(version=version):
                self.assertFalse(self.reaches_help(f"Mole version {version}\nInstall: Nix\n", stderr))


if __name__ == "__main__":
    unittest.main()
