#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_project_root
}

@test "audit regression for grouped timeout statuses" {
    run python3 -B "$PROJECT_ROOT/tests/test_audit_timeout_status.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Ran "* ]]
}
