#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_project_root
}

@test "audit regression for commented function boundaries" {
    run python3 -B "$PROJECT_ROOT/tests/test_audit_function_duplication.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Ran "* ]]
}
