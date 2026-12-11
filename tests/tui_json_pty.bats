#!/usr/bin/env bats

load helpers

@test "analyze --json writes only JSON to a silent PTY" {
    [ -x "$REPO/bin/analyze-go" ] || skip "bin/analyze-go not built"
    run python3 "$REPO/tests/tui_json_pty.py" analyze
    [ "$status" -eq 0 ]
}

@test "status --json writes only JSON to a silent PTY" {
    [ -x "$REPO/bin/status-go" ] || skip "bin/status-go not built"
    run python3 "$REPO/tests/tui_json_pty.py" status
    [ "$status" -eq 0 ]
}
