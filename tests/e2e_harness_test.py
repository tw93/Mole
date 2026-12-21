"""Exercise release-run failure boundaries without using the host Mac."""

from contextlib import ExitStack, redirect_stdout
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location(
    "e2e_macos", Path(__file__).resolve().parents[1] / "scripts/e2e_macos.py")
E2E = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(E2E)


class LaunchTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.now = 0
        self.stopped = None
        self.run_state = SimpleNamespace(leftovers=[])
        stack.enter_context(patch.object(E2E, "capture"))
        stack.enter_context(patch.object(E2E, "time", monotonic=lambda: self.now, sleep=self.advance))
        stack.enter_context(patch.object(E2E.os, "kill", side_effect=self.stop))
        self.pids = stack.enter_context(patch.object(E2E, "fixture_pids", side_effect=self.running))
        self.traces = stack.enter_context(patch.object(E2E, "fixture_traces"))

    def advance(self, seconds):
        self.assertGreater(seconds, 0)
        self.now += seconds
        self.assertLessEqual(self.now, 57)

    def running(self):
        return [123] if self.stopped is None else []

    def stop(self, pid, sig):
        self.assertEqual((pid, sig), (123, E2E.signal.SIGTERM))
        self.stopped = self.now

    def test_fast_launch_waits_for_a_stable_nonempty_snapshot(self):
        self.traces.side_effect = lambda: ["a"] if self.now < 0.5 else ["a", "b"]
        E2E.launch(self.run_state)
        self.assertGreaterEqual(self.stopped, 1)
        self.assertLess(self.stopped, 10)
        self.assertEqual(self.run_state.leftovers, ["a", "b"])

    def test_slow_launch_and_traces_first_written_on_exit(self):
        self.pids.side_effect = lambda: [] if self.now < 29 else self.running()
        self.traces.side_effect = lambda: ["late"] if self.now >= 40 else []
        E2E.launch(self.run_state)
        self.assertEqual(self.stopped, 39)
        self.assertEqual(self.run_state.leftovers, ["late"])

    def test_no_traces_still_terminates_fixture_and_refuses_uninstall(self):
        self.traces.return_value = []
        with self.assertRaisesRegex(E2E.StepFailed, "left nothing"):
            E2E.launch(self.run_state)
        self.assertEqual(self.stopped, 10)
        self.assertEqual(self.now, 12)

    def test_changing_traces_stop_at_deadline(self):
        self.traces.side_effect = lambda: [str(self.now)]
        self.assertEqual(E2E.wait_for_fixture_traces(1.25), [])
        self.assertEqual(self.now, 1.25)

    def test_unstable_inventory_refuses_uninstall(self):
        self.traces.side_effect = lambda: ["a"] if self.stopped is None else [str(self.now)]
        with self.assertRaisesRegex(E2E.StepFailed, "left nothing"):
            E2E.launch(self.run_state)
        self.assertEqual(self.run_state.leftovers, [])

    def test_shutdown_timeout_signals_only_the_fixture(self):
        self.traces.return_value = ["a"]
        self.pids.side_effect = lambda: [123]
        signals = []
        with patch.object(E2E.os, "kill", side_effect=lambda pid, sig: signals.append((self.now, pid, sig))):
            with self.assertRaisesRegex(E2E.StepFailed, "did not stop"):
                E2E.launch(self.run_state)
        self.assertEqual(signals, [(0.5, 123, E2E.signal.SIGTERM), (15.5, 123, E2E.signal.SIGKILL)])

    def test_never_started(self):
        self.pids.side_effect = lambda: []
        with self.assertRaisesRegex(E2E.StepFailed, "never started"):
            E2E.launch(self.run_state)
        self.assertEqual(self.now, 30)
        self.assertIsNone(self.stopped)
        self.traces.assert_not_called()

    def test_preflight_refusal_exits_two(self):
        with patch.object(E2E.platform, "system", return_value="Darwin"), \
                patch.object(E2E, "Run") as run, patch("sys.argv", ["e2e", "--skip-build"]), \
                redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as result:
            run.return_value.step.side_effect = E2E.Refused("fixture already present")
            E2E.main()
        self.assertEqual(result.exception.code, 2)


class DependencyTests(unittest.TestCase):
    def run_candidate(self, failed=None, keep_going=True, skip_build=False, download_fixture=None):
        with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
            root = Path(tmp)
            run = object.__new__(E2E.Run)
            run.id, run.dir = "fixture", root
            run.keep_going, run.steps, run.failed = keep_going, [], False
            run.dmg = None
            run.token = "fixture"
            calls = []
            real_download = E2E.download
            names = ("preflight", "build", "download", "install", "launch", "uninstall",
                     "history", "installer", "analyze", "smoke")
            for name in names:
                def action(_run, name=name):
                    calls.append(name)
                    if name == "download" and download_fixture:
                        return real_download(_run)
                    if name == failed:
                        raise E2E.StepFailed("injected failure: " + name)
                stack.enter_context(patch.object(E2E, name, side_effect=action))
            stack.enter_context(patch.object(E2E, "Run", return_value=run))
            stack.enter_context(patch.object(E2E, "APP_PATH", root / "absent.app"))
            stack.enter_context(patch.object(E2E, "fixture_traces", return_value=[]))
            stack.enter_context(patch.object(E2E.platform, "system", return_value="Darwin"))
            stack.enter_context(patch.object(E2E.subprocess, "run", side_effect=AssertionError("real process")))
            stack.enter_context(patch.object(E2E.subprocess, "Popen", side_effect=AssertionError("real terminal")))
            stack.enter_context(patch.object(E2E.urllib.request, "urlopen", side_effect=AssertionError("real network")))
            if download_fixture:
                (root / "Downloads").mkdir()
                stack.enter_context(patch.object(E2E, "HOME", root))
                asset = {"name": "fixture.dmg", "browser_download_url": "https://fixture.invalid/fixture.dmg",
                         "digest": "sha256:" + "0" * 64}
                response = io.BytesIO(json.dumps({"assets": [asset]}).encode())
                payload = OSError("download interrupted") if download_fixture == "network" else io.BytesIO(b"unverified image")
                stack.enter_context(patch.object(E2E.urllib.request, "urlopen", side_effect=[response, payload]))
            argv = ["e2e"] + (["--keep-going"] if keep_going else []) + (["--skip-build"] if skip_build else [])
            stack.enter_context(patch("sys.argv", argv))
            with redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as exit_result:
                E2E.main()
            report = json.loads((root / "report.json").read_text())
            self.assertEqual(exit_result.exception.code, 1 if failed else 0)
            return calls, report["steps"]

    def test_failed_prerequisites_block_dependent_actions_with_keep_going(self):
        expected = {
            "preflight": ["preflight"],
            "build": ["preflight", "build"],
            "download": ["preflight", "build", "download", "smoke"],
            "install": ["preflight", "build", "download", "install", "installer", "smoke"],
            "launch": ["preflight", "build", "download", "install", "launch", "installer", "smoke"],
            "uninstall": ["preflight", "build", "download", "install", "launch", "uninstall", "installer", "smoke"],
        }
        for failed, wanted in expected.items():
            with self.subTest(failed=failed):
                calls, steps = self.run_candidate(failed)
                self.assertEqual(calls, wanted)
                self.assertIn("skipped", [step["status"] for step in steps])

    def test_read_only_failure_keeps_independent_analyze_and_smoke(self):
        calls, _ = self.run_candidate("installer")
        self.assertEqual(calls[-3:], ["installer", "analyze", "smoke"])

    def test_default_stops_after_first_failure(self):
        calls, _ = self.run_candidate("download", keep_going=False)
        self.assertEqual(calls, ["preflight", "build", "download"])

    def test_failed_transfer_and_checksum_block_installation(self):
        for failure in ("network", "checksum"):
            with self.subTest(failure=failure):
                calls, steps = self.run_candidate("download", download_fixture=failure)
                self.assertEqual(calls, ["preflight", "build", "download", "smoke"])
                self.assertIn("download interrupted" if failure == "network" else "sha256 mismatch",
                              next(step["detail"] for step in steps if step["status"] == "failed"))

    def test_success_and_explicit_skip_build_keep_the_full_flow(self):
        for skip in (False, True):
            with self.subTest(skip_build=skip):
                calls, steps = self.run_candidate(skip_build=skip)
                self.assertEqual(calls, ["preflight"] + ([] if skip else ["build"]) + [
                    "download", "install", "launch", "uninstall", "history", "installer", "analyze", "smoke"])
                self.assertTrue(all(step["status"] == "passed" for step in steps))


class DownloadTests(unittest.TestCase):
    def test_rate_limited_release_lookup_falls_back_to_signed_in_gh(self):
        image = b"verified image"
        asset = {"name": "fixture.dmg", "browser_download_url": "https://fixture.invalid/fixture.dmg",
                 "digest": "sha256:" + hashlib.sha256(image).hexdigest()}
        limited = E2E.urllib.error.HTTPError("https://api.github.com", 403, "rate limit exceeded", {}, None)
        self.addCleanup(limited.close)
        gh = SimpleNamespace(returncode=0, stdout=json.dumps({"tag_name": "v1", "assets": [asset]}), stderr="")
        with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
            root = Path(tmp)
            (root / "Downloads").mkdir()
            stack.enter_context(patch.object(E2E, "HOME", root))
            stack.enter_context(patch.object(E2E.urllib.request, "urlopen", side_effect=[limited, io.BytesIO(image)]))
            stack.enter_context(patch.object(E2E.shutil, "which", return_value="/usr/local/bin/gh"))
            capture = stack.enter_context(patch.object(E2E, "capture", return_value=gh))
            result = E2E.download(SimpleNamespace(token="t"))
        self.assertEqual(capture.call_args.args[0][:2], ["gh", "api"])
        self.assertIn("fixture.dmg", result)


if __name__ == "__main__":
    unittest.main()
