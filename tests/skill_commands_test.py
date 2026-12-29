"""Regression checks for multiple skill commands in one Markdown snippet."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import audit_skill_commands as audit


class CommandChains(unittest.TestCase):
    def test_later_command_reaches_platform_audit(self):
        platform = audit.macos_platform()
        calls = audit.mo_commands("`mo status --json && mo clean --made-up`")
        problems = [p for _, cmd, flags in calls for p in platform.problems(cmd, flags)]
        self.assertEqual(problems, ["`mo clean --made-up` is not in the macOS source"])

    def test_attached_separator_and_comment(self):
        text = "```bash\nmo status --json; mo frobnicate # ignore && mo example\n```"
        self.assertEqual(audit.mo_commands(text), [(2, "status", ["--json"]), (2, "frobnicate", [])])

    def test_quoted_separator_is_data(self):
        text = '`mo analyze "a && mo fake" || mo status --json`'
        self.assertEqual(audit.mo_commands(text), [(1, "analyze", []), (1, "status", ["--json"])])



    def test_linux_single_command_case_label_is_recognized(self):
        router = "case \"${args[0]:-}\" in\n    status)\n        exec status.sh\n        ;;\n    clean | purge)\n        ;;\nesac\n"
        platform = audit.Platform("Linux", lambda p: router if p == "mole" else "", "mole", r"^\s*([a-z]+(?:\s*\|\s*[a-z]+)*)\)", "bin/{}.sh", {})
        self.assertIn("status", platform.commands)
        self.assertIn("clean", platform.commands)
        self.assertIn("purge", platform.commands)


if __name__ == "__main__":
    unittest.main()
