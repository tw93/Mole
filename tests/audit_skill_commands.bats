#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_project_root
}

@test "audit regression for multiple skill commands" {
    run python3 -B "$PROJECT_ROOT/tests/skill_commands_test.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Ran "* ]]
}
