#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_project_root
}

@test "audit regression for extended release tags" {
    run python3 -B "$PROJECT_ROOT/tests/test_ledger_tag_text.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Ran "* ]]
}
