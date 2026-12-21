#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_project_root
}

@test "audit regression for rule path metadata" {
    run python3 -B "$PROJECT_ROOT/tests/guidance_budget_test.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Ran "* ]]
}
