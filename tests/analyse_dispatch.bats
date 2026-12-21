#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home analyse-dispatch
}

teardown_file() {
    mole_test_teardown_home
}

@test "analyse forwards relative paths intact and returns the helper status" {
    local root="$HOME/router"
    mkdir -p "$root/bin" "$root/lib/core" "$HOME/caller"
    cp "$PROJECT_ROOT/mole" "$root/mole"
    printf 'exit 99\n' > "$root/lib/core/common.sh"
    cat > "$root/bin/analyze-go" <<'SH'
#!/bin/bash
/bin/pwd -P
printf 'argc=%s\n' "$#"
printf '<%s>\n' "$@"
exit 37
SH
    chmod +x "$root/bin/analyze-go"
    cd "$HOME/caller" || return 1
    # A matching file makes accidental glob expansion observable.
    touch report1
    local caller
    caller="$(/bin/pwd -P)"
    run /bin/bash "$root/mole" analyse --json -- "My Archives" 'report[1]' "-old"
    [ "$status" -eq 37 ] || return 1
    [ "$output" = "$caller
argc=5
<--json>
<-->
<My Archives>
<report[1]>
<-old>" ]
}
