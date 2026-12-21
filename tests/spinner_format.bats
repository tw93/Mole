#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home spinner-format
}

teardown_file() {
    mole_test_teardown_home
}

@test "spinner keeps multiline names on one row and clips only beyond the column budget" {
    # A 32-column terminal leaves 24 cells after the spinner prefix.
    # Give tput a different width so ignoring COLUMNS cannot pass.
    run /bin/bash --noprofile --norc <<'SH'
set -e
unset MOLE_UI_LOADED MOLE_BASE_LOADED _MOLE_CORE_DIR
source "$PROJECT_ROOT/lib/core/ui.sh"
tput() { echo 80; }
COLUMNS=32
name=$'Removing a\rb\nc'
format_spinner_message "$name"
printf '|'
format_spinner_message "${name}1234567890"
printf '|'
format_spinner_message "${name}12345678901"
printf '|'
SH
    printf 'formatted: %q\n' "$output"
    [ "$status" -eq 0 ] || return 1
    [ "$output" = 'Removing a b c|Removing a b c1234567890|Removing a b c1234567...|' ]
}
