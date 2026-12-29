#!/usr/bin/env bats

load helpers

stop_watch() {
    [ -x "$REPO/bin/status-go" ] || skip "bin/status-go not built"
    python3 - "$REPO/mo" "$@" <<'PY'
from contextlib import suppress
import json, os, signal, subprocess, sys

def missing_snapshot(signum, frame):
    raise TimeoutError("status --watch did not write two complete snapshots")

command = [sys.argv[1], "status", "--watch", "--interval", "1m", *sys.argv[2:]]
with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                      start_new_session=True) as watch:
    try:
        # The first fast and full snapshots arrive before the first interval.
        signal.signal(signal.SIGALRM, missing_snapshot)
        signal.alarm(15)
        for _ in range(2):
            snapshot = json.loads(watch.stdout.readline())
            assert "memory" in snapshot
        signal.alarm(0)
        watch.terminate()
        _, stderr = watch.communicate(timeout=3)
    except BaseException:
        # A broken launcher can leave status-go running with the pipe open.
        with suppress(ProcessLookupError):
            os.killpg(watch.pid, signal.SIGKILL)
        raise
assert watch.returncode == -signal.SIGTERM, watch.returncode
if "--debug" in command:
    assert stderr.count(b"Debug log: ~/.local/state/mole/mole_debug_session.log") == 1, stderr
PY
}

@test "terminating mo status --watch closes the caller's pipe" {
    stop_watch
}

@test "status --watch --debug reports the log and stops with the launcher" {
    stop_watch --debug
    grep -Fxq '# Command: mo status' "$HOME/.local/state/mole/mole_debug_session.log"
}
