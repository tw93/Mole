#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home clean-home

    # Prevent AppleScript permission dialogs during tests
    MOLE_TEST_MODE=1
    export MOLE_TEST_MODE

    # Full-pipeline tests below run the real pipeline (MOLE_TEST_MODE=0), which otherwise
    # scans the host: a full lsregister -dump. That cost seconds per test and
    # scaled with whatever LaunchServices happened to hold, which made this
    # file the critical path of the whole CI suite. The scan feeds no
    # assertion here, so point it at nothing.
    MOLE_LSREGISTER_PATH=""
    export MOLE_LSREGISTER_PATH

    mkdir -p "$HOME"
}

teardown_file() {
    mole_test_teardown_home
}

setup() {
    # Safety: refuse to operate on a real home directory.
    if [[ "$HOME" != "${BATS_TEST_DIRNAME}/tmp-"* ]]; then
        printf 'FATAL: HOME is not a test temp dir: %s\n' "$HOME" >&2
        return 1
    fi
    export TERM="xterm-256color"
    rm -rf "${HOME:?}"/*
    rm -rf "$HOME/Library" "$HOME/.config"
    mkdir -p "$HOME/Library/Caches" "$HOME/.config/mole"
    unset TEST_MOCK_BIN MOCK_TOOLCHAIN_BIN
}

set_mock_sudo_cached() {
    TEST_MOCK_BIN="$HOME/bin"
    mkdir -p "$TEST_MOCK_BIN"
    cat > "$TEST_MOCK_BIN/sudo" << 'MOCK'
#!/bin/bash
# Shim: sudo -n true succeeds, all other sudo calls are no-ops.
if [[ "$1" == "-n" && "$2" == "true" ]]; then exit 0; fi
if [[ "$1" == "test" ]]; then exit 1; fi
if [[ "$1" == "find" ]]; then exit 0; fi
exit 0
MOCK
    chmod +x "$TEST_MOCK_BIN/sudo"
}

set_mock_sudo_uncached() {
    local mock_home="${1:-$HOME}"
    TEST_MOCK_BIN="$mock_home/bin"
    mkdir -p "$TEST_MOCK_BIN"
    cat > "$TEST_MOCK_BIN/sudo" << 'MOCK'
#!/bin/bash
# Shim: sudo -n always fails (no cached credentials).
exit 1
MOCK
    chmod +x "$TEST_MOCK_BIN/sudo"
}

run_clean_dry_run() {
    local test_path="$PATH"
    if [[ -n "${TEST_MOCK_BIN:-}" ]]; then
        test_path="$TEST_MOCK_BIN:$PATH"
    fi

    run env HOME="$HOME" MOLE_TEST_MODE=1 PATH="$test_path" \
        "$PROJECT_ROOT/mole" clean --dry-run
}

# Stub the host toolchains the real pipeline shells out to, so what these
# tests measure does not depend on the machine's Homebrew or Xcode. brew is
# required to be mocked by project policy: no verification run may reach a real
# package manager. xcrun follows for the same reason, and returning non-zero is
# the CLT-only shape clean already handles. Neither tool feeds an assertion.
#
# These stubs are correctness, not speed. They were first added expecting a cold
# runner's brew and CoreSimulator startup to be the bulk of the ~30s each of
# these tests costs on CI; a timed dry-run on a runner disproved that. The whole
# pipeline takes ~10s there with these seams applied, and the rest is contention
# from running the suite at more jobs than the runner has cores.
set_mock_host_toolchains() {
    local mock_home="${1:-$HOME}"
    MOCK_TOOLCHAIN_BIN="$mock_home/toolchain-bin"
    mkdir -p "$MOCK_TOOLCHAIN_BIN"

    cat > "$MOCK_TOOLCHAIN_BIN/brew" << 'MOCK'
#!/bin/bash
# Shim: report an empty Homebrew so cleanup has nothing to preview or remove.
case "${1:-}" in
    --cache) echo "$HOME/Library/Caches/Homebrew" ;;
    --prefix) echo "$HOME/homebrew" ;;
esac
exit 0
MOCK

    cat > "$MOCK_TOOLCHAIN_BIN/go" << 'MOCK'
#!/bin/bash
# Shim: resolve empty fixture caches without downloading a host toolchain.
case "$*" in
    'env GOMODCACHE') printf '%s\n' "$HOME/go/pkg/mod" ;;
    'env GOCACHE') printf '%s\n' "$HOME/Library/Caches/go-build" ;;
    *) printf 'Unexpected Go command in clean fixture: %s\n' "$*" >&2; exit 99 ;;
esac
MOCK

    cat > "$MOCK_TOOLCHAIN_BIN/xcrun" << 'MOCK'
#!/bin/bash
# Shim: no simulator toolchain, which is the CLT-only shape clean handles.
exit 1
MOCK

    cat > "$MOCK_TOOLCHAIN_BIN/lsof" << 'MOCK'
#!/bin/bash
# Shim: expose a complete root-process view, then report cleanup targets idle.
case " $* " in
    *" -p 1 "*) printf 'p1\nu0\n'; exit 0 ;;
    *) exit 1 ;;
esac
MOCK

    cat > "$MOCK_TOOLCHAIN_BIN/ps" << 'MOCK'
#!/bin/bash
# Shim: a reliable empty process table keeps candidate ownership deterministic.
printf '  PID  PPID COMM ARGS\n'
MOCK

    chmod +x "$MOCK_TOOLCHAIN_BIN/brew" "$MOCK_TOOLCHAIN_BIN/go" "$MOCK_TOOLCHAIN_BIN/xcrun" \
        "$MOCK_TOOLCHAIN_BIN/lsof" "$MOCK_TOOLCHAIN_BIN/ps"
}

@test "safe_clean item count reflects cleaned items, not raw target count" {
    local base="$HOME/safe_clean_count"
    mkdir -p "$base"
    printf 'xxxx' > "$base/a"
    printf 'xxxx' > "$base/b"
    printf 'xxxx' > "$base/keep"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
# One of the three targets is whitelisted, so only two are actually cleaned.
is_path_whitelisted() { [[ "\$1" == "$base/keep" ]]; }
safe_remove() { /bin/rm -rf "\$1"; return 0; }
safe_clean "$base/a" "$base/b" "$base/keep" "Test cache"
EOF

    [ "$status" -eq 0 ] || return 1
    # Two items were removed, so the detail column must say "2 items", not "3".
    # Every assertion ends with || return 1: bare [[ ]] failures mid-test can be
    # swallowed and let the test pass vacuously (same shape as #886).
    [[ "$output" == *"2 items"* ]] || return 1
    [[ "$output" != *"3 items"* ]] || return 1
    [[ ! -e "$base/a" ]] || return 1
    [[ ! -e "$base/b" ]] || return 1
    [[ -e "$base/keep" ]] || return 1

    rm -rf "$base"
}

@test "safe_clean removes a 0B target without printing a row for it" {
    local base="$HOME/safe_clean_zero"
    mkdir -p "$base/empty" "$base/full"
    : > "$base/empty/zero"
    printf 'xxxx' > "$base/full/data"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { echo ACTIVITY; }
is_path_whitelisted() { return 1; }
safe_remove() { /bin/rm -rf "\$1"; return 0; } # SAFE: test fixture
safe_clean "$base/empty" "Empty cache"
safe_clean "$base/full" "Full cache"
echo "FILES=\$files_cleaned"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"Empty cache"* ]] || return 1
    [[ "$output" == *"Full cache"* ]] || return 1
    [ "$(printf '%s\n' "$output" | grep -c '^ACTIVITY$')" -eq 1 ] || return 1
    [[ "$output" == *"FILES=2"* ]] || return 1
    [[ ! -e "$base/empty" && ! -e "$base/full" ]] || return 1
    rm -rf "$base"
}

@test "safe_clean neither lists nor removes an item another user owns that this user cannot unlink" {
    local cache="$HOME/.bundle/cache"
    mkdir -p "$cache/sub"
    head -c 40000 /dev/zero > "$cache/rake-13.gem"
    printf 'x' > "$cache/sub/file"
    chmod 555 "$cache"
    rm -f "$HOME/Library/Logs/mole/operations.log"

    local mode
    for mode in dry real; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MODE="$mode" \
            /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
if [[ "$MODE" == dry ]]; then DRY_RUN=true; export MOLE_DRY_RUN=1; else DRY_RUN=false; export MOLE_DRY_RUN=0; fi
MOLE_CURRENT_COMMAND=clean
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
# A fixture cannot be chowned to root without sudo; the cache's entries
# answer as another user's, the way `sudo bundle` leaves them.
_mole_path_owned_by_current_user() { [[ "$1" != "$HOME/.bundle/cache/"* && -O "$1" ]]; }
safe_clean "$HOME"/.bundle/cache/* "Ruby Bundler cache"
echo "MODE=$MODE FILES=$files_cleaned"
EOF
        [ "$status" -eq 0 ] || { chmod 755 "$cache"; echo "$output"; return 1; }
        [[ "$output" != *"Ruby Bundler cache"* ]] || { chmod 755 "$cache"; echo "$output"; return 1; }
        [[ "$output" == *"MODE=$mode FILES=0"* ]] || { chmod 755 "$cache"; echo "$output"; return 1; }
    done
    chmod 755 "$cache"

    local log="$HOME/Library/Logs/mole/operations.log"
    [ "$(grep -c 'SKIPPED .*\.bundle/cache/.*(owned by another user)' "$log")" -eq 2 ] || { cat "$log"; return 1; }
    ! grep -q 'FAILED' "$log" || { cat "$log"; return 1; }
    [[ -f "$cache/rake-13.gem" && -f "$cache/sub/file" ]] || return 1
    rm -rf "$HOME/.bundle"
}

@test "record_dry_run_cleanup_target still records a root-owned item for a sudo sink" {
    # safe_sudo_remove and safe_sudo_find_delete preview through this recorder
    # and remove root-owned items themselves; the user-level ownership refusal
    # must not hide their rows (/Library/Caches is sticky, /private/var/log is
    # not writable by the user).
    local logs="$HOME/root-owned-logs"
    mkdir -p "$logs"
    printf 'x' > "$logs/install.log"
    chmod 555 "$logs"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 LOGS="$logs" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
export MOLE_DRY_RUN=1
_mole_path_owned_by_current_user() { [[ "$1" != "$LOGS/"* && -O "$1" ]]; }
register_dry_run_cleanup_target() { :; }
append_dry_run_cleanup_target() { echo "RECORDED=$1"; }
_mole_user_sink_refuses_on_ownership "$LOGS/install.log" && echo "USER_SINK_REFUSES"
record_dry_run_cleanup_target "$LOGS/install.log" 1 1 true
# The sink itself, past its mutable-ancestor downgrade the way it runs under
# a root-owned parent such as /private/var/log.
_mole_privileged_path_has_mutable_ancestor() { return 1; }
append_dry_run_cleanup_target() { echo "SUDO_SINK_RECORDED=$1"; }
safe_sudo_remove "$LOGS/install.log" 1
EOF
    chmod 755 "$logs"
    rm -rf "$logs"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"USER_SINK_REFUSES"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"RECORDED=$logs/install.log"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SUDO_SINK_RECORDED=$logs/install.log"* ]] || { echo "$output"; return 1; }
}

@test "record_dry_run_cleanup_target skips an electron-updater cache with an active temp download" {
    local updater_dir="$HOME/Library/Caches/orca-updater"
    local partial="$updater_dir/pending/temp-Orca-1.4.310-arm64-mac.zip"
    mkdir -p "$updater_dir/pending"
    printf 'partial\n' > "$partial"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 \
        updater_dir="$updater_dir" partial="$partial" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
export MOLE_DRY_RUN=1
run_with_timeout() { shift; "$@"; }
register_dry_run_cleanup_target() { :; }
append_dry_run_cleanup_target() { echo "RECORDED=$1"; }
lsof() {
    case " $* " in
        *" -p 1 "*) printf 'p1\nu0\n'; return 0 ;;
        *) printf 'n%s\n' "$partial"; return 0 ;;
    esac
}
rc_active=0
record_dry_run_cleanup_target "$updater_dir" 1024 1 true || rc_active=$?
printf 'ACTIVE_RC=%s\n' "$rc_active"

command rm -f "$partial"
printf 'finished\n' > "$updater_dir/pending/Orca-1.4.310-arm64-mac.zip"
rc_finished=0
record_dry_run_cleanup_target "$updater_dir" 1024 1 true || rc_finished=$?
printf 'FINISHED_RC=%s\n' "$rc_finished"
EOF
    rm -rf "$updater_dir"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"ACTIVE_RC=1"* ]] || return 1
    [[ "$output" == *"FINISHED_RC=0"* ]] || return 1
    [[ "$output" == *"RECORDED=$updater_dir"* ]]
}

@test "cleaners that record their own preview leave out an item another user owns" {
    # safe_find_delete stands in for the twenty cleaners that preview through
    # mole_record_user_sink_dry_run_target and remove through safe_remove: the
    # preview lists nothing the run would skip on ownership.
    local logs="$HOME/Library/Logs/OtherUser"
    mkdir -p "$logs"
    printf 'x' > "$logs/old.log"
    chmod 555 "$logs"
    rm -f "$HOME/Library/Logs/mole/operations.log"

    local mode
    for mode in dry real; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MODE="$mode" LOGS="$logs" \
            /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
if [[ "$MODE" == dry ]]; then DRY_RUN=true; export MOLE_DRY_RUN=1; else DRY_RUN=false; export MOLE_DRY_RUN=0; fi
MOLE_CURRENT_COMMAND=clean
_mole_path_owned_by_current_user() { [[ "$1" != "$LOGS/"* && -O "$1" ]]; }
register_dry_run_cleanup_target() { :; }
append_dry_run_cleanup_target() { echo "RECORDED=$1"; }
safe_find_delete "$LOGS" "*.log" 0 f || true
mole_record_user_sink_dry_run_target "$LOGS/old.log" 1 1 true || echo "WRAPPER_REFUSED"
echo "MODE=$MODE DONE"
EOF
        [ "$status" -eq 0 ] || { chmod 755 "$logs"; echo "$output"; return 1; }
        [[ "$output" != *"RECORDED="* ]] || { chmod 755 "$logs"; echo "$output"; return 1; }
        [[ "$output" == *"WRAPPER_REFUSED"* && "$output" == *"MODE=$mode DONE"* ]] || { chmod 755 "$logs"; echo "$output"; return 1; }
    done
    chmod 755 "$logs"

    [[ -f "$logs/old.log" ]] || return 1
    ! grep -q 'FAILED' "$HOME/Library/Logs/mole/operations.log" 2> /dev/null || { cat "$HOME/Library/Logs/mole/operations.log"; return 1; }
    rm -rf "$logs"
}

@test "safe_clean leaves out of the preview many files another user owns in one folder" {
    # More than 20 mostly-file paths take the batched sizing branch of
    # _safe_clean_impl, whose preview asks the ownership refusal on its own.
    local cache="$HOME/.bundle/cache"
    mkdir -p "$cache"
    local i
    for ((i = 1; i <= 24; i++)); do
        printf 'x' > "$cache/gem-$i.gem"
    done
    chmod 555 "$cache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=true
export MOLE_DRY_RUN=1
MOLE_CURRENT_COMMAND=clean
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_mole_path_owned_by_current_user() { [[ "$1" != "$HOME/.bundle/cache/"* && -O "$1" ]]; }
safe_clean "$HOME"/.bundle/cache/* "Ruby Bundler cache"
echo "FILES=$files_cleaned"
EOF
    chmod 755 "$cache"
    rm -rf "$HOME/.bundle"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"Ruby Bundler cache"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"FILES=0"* ]] || { echo "$output"; return 1; }
}

@test "safe_clean keeps the row when a size could not be read" {
    local base="$HOME/safe_clean_unsized"
    mkdir -p "$base/one" "$base/two"
    printf 'xxxx' > "$base/one/data"
    printf 'xxxx' > "$base/two/data"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
# A sizing failure that is neither a timeout nor a signal reads as 0.
get_cleanup_path_size_kb() { return 1; }
_cleanup_path_sizes_kb() { return 1; }
safe_remove() { /bin/rm -rf "\$1"; return 0; } # SAFE: test fixture
safe_clean "$base/one" "Unsized single"
safe_clean "$base/two"/* "Unsized batch"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Unsized single"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Unsized batch"* ]] || { echo "$output"; return 1; }
    rm -rf "$base"
}

@test "safe_clean colors a real cleanup size by unit like the dry-run preview" {
    local base="$HOME/safe_clean_color"
    mkdir -p "$base"
    /bin/dd if=/dev/zero of="$base/blob" bs=1024 count=2048 2> /dev/null

    run env -u NO_COLOR HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
safe_remove() { /bin/rm -rf "\$1"; return 0; }
safe_clean "$base/blob" "Test cache"
EOF

    [ "$status" -eq 0 ] || return 1
    # The success icon stays green; only the size takes its unit color.
    [[ "$output" == *$'\033[0;32m✓\033[0m Test cache'* ]] || return 1
    local yellow_mb=$'\033\\[0;33m[0-9.]+MB\033\\[0m'
    [[ "$output" =~ $yellow_mb ]] || return 1
    [[ ! -e "$base/blob" ]] || return 1

    rm -rf "$base"
}

@test "safe_clean_guarded rechecks after parallel size probes before deletion" {
    local base="$HOME/safe_clean_guarded"
    mkdir -p "$base/a" "$base/b" "$base/c" "$base/d"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
get_cleanup_path_size_kb() { touch "$base/process-started"; echo 1; }
delete_guard() { [[ ! -e "$base/process-started" ]]; }
safe_remove() { echo "UNEXPECTED_REMOVE:\$1"; /bin/rm -rf "\$1"; }

rc=0
safe_clean_guarded delete_guard \
    "$base/a" "$base/b" "$base/c" "$base/d" \
    "Guarded cache" || rc=\$?
[[ \$rc -eq 75 ]] || { echo "WRONG_RC:\$rc"; exit 1; }
for path in "$base/a" "$base/b" "$base/c" "$base/d"; do
    [[ -d "\$path" ]] || { echo "WRONG: removed \$path"; exit 1; }
done
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "safe_clean_guarded dry-run consults the guard before registering preview targets" {
    local base="$HOME/safe_clean_guarded_dry"
    mkdir -p "$base/a" "$base/b"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=true
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
delete_guard() { return 1; }
register_dry_run_cleanup_target() { echo "UNEXPECTED_REGISTER:\$1"; }
safe_remove() { echo "UNEXPECTED_REMOVE:\$1"; }

# A guard that refuses must stop the preview the same way it stops the real
# run, before any dry-run target is registered into the summary ledger.
rc=0
safe_clean_guarded delete_guard \
    "$base/a" "$base/b" \
    "Guarded cache" || rc=\$?
[[ \$rc -eq 75 ]] || { echo "WRONG_RC:\$rc"; exit 1; }
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_REGISTER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]] || return 1
    [[ "$output" != *"would clean"* ]]
}

@test "safe_clean_guarded dry-run shows loading while the guard checks each item" {
    if ! /usr/bin/script -q /dev/null /usr/bin/true < /dev/null > /dev/null 2>&1; then
        skip "script cannot allocate a TTY in this environment"
    fi
    local base="$HOME/safe_clean_guarded_dry_loading"
    mkdir -p "$base"
    local i
    for i in 1 2 3 4 5; do printf 'x' > "$base/item$i.log"; done
    local raw="$HOME/guarded-dry-loading.raw"

    # shellcheck disable=SC2016  # inner bash expands these from its environment
    PROJECT_ROOT="$PROJECT_ROOT" HOME="$HOME" BASE="$base" TERM=xterm-256color MOLE_TEST_MODE=1 \
        /usr/bin/script -q -F "$raw" /bin/bash --noprofile --norc -c '
            set -euo pipefail
            source "$PROJECT_ROOT/lib/core/common.sh"
            source "$PROJECT_ROOT/bin/clean.sh"
            DRY_RUN=true
            spinning=""
            start_section_spinner() { spinning="$1"; echo "SPIN:$1"; }
            stop_section_spinner() { spinning=""; echo "STOP"; }
            stop_inline_spinner() { spinning=""; echo "STOP"; }
            note_activity() { :; }
            is_path_whitelisted() { return 1; }
            delete_guard() { echo "GUARD_WHILE:${spinning:-none}"; }
            safe_clean_guarded delete_guard "$BASE"/item*.log "Guarded cache"
        ' < /dev/null > /dev/null 2>&1

    local content
    content=$(tr -d '\r' < "$raw")
    [[ "$content" == *"GUARD_WHILE:Checking Guarded cache..."* ]] || { echo "$content"; return 1; }
    [[ "$content" != *"GUARD_WHILE:none"* ]] || { echo "$content"; return 1; }
    [[ "$content" == *"GUARD_WHILE:Checking Guarded cache..."*"STOP"*"Guarded cache"*"dry"* ]] || { echo "$content"; return 1; }
}

@test "safe_clean_guarded dry-run stops at the first target-specific denial" {
    local base="$HOME/safe_clean_guarded_dry_targets"
    mkdir -p "$base/a" "$base/b"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=true
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
get_cleanup_path_size_kb() { echo 1; }
delete_guard() {
    echo "GUARD:\$1"
    [[ "\$1" == "$base/a" ]]
}
register_dry_run_cleanup_target() { echo "REGISTER:\$1"; return 0; }

rc=0
safe_clean_guarded delete_guard \
    "$base/a" "$base/b" \
    "Target guard preview" || rc=\$?
printf 'RC=%s FILES=%s\n' "\$rc" "\$files_cleaned"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"GUARD:$base/a"* ]] || return 1
    [[ "$output" == *"GUARD:$base/b"* ]] || return 1
    [[ "$output" == *"REGISTER:$base/a"* ]] || return 1
    [[ "$output" != *"REGISTER:$base/b"* ]] || return 1
    [[ "$output" == *"RC=75 FILES=1"* ]] || return 1
    [[ "$output" != *"2 items"* ]]
}

@test "safe_clean_guarded skips only the path its guard names and keeps going" {
    # Both size branches (three targets or fewer, and more) in real and dry-run
    # mode each have their own guard site.
    local mode count failures=0
    for mode in real dry; do
        for count in 3 4; do
            run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MODE="$mode" COUNT="$count" \
                BASE="$HOME/safe_clean_guarded_skip_${mode}_${count}" MOLE_TEST_MODE=1 \
                /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
[[ "$MODE" != dry ]] || DRY_RUN=true
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
get_cleanup_path_size_kb() { echo 1; }
record_dry_run_cleanup_target() { printf '%s\n' "$1" >> "$BASE/preview"; }
safe_remove() { /bin/rm -rf "$1"; return 0; }
# Names the path it refuses, so the batch goes on without it.
skip_guard() {
    [[ "$1" != "$BASE/t2" ]] || { _MOLE_SAFE_CLEAN_SKIP_PATH="$1"; return 1; }
}
# Refuses the same path without naming it, which stops the batch.
stop_guard() { [[ "$1" != "$BASE/t2" ]]; }
handled() {
    if [[ "$MODE" == dry ]]; then
        [[ -f "$BASE/preview" ]] && grep -Fxq "$1" "$BASE/preview"
    else
        [[ ! -e "$1" ]]
    fi
}
reset() {
    rm -rf "$BASE"
    targets=()
    local i
    for ((i = 1; i <= COUNT; i++)); do
        mkdir -p "$BASE/t$i"
        targets+=("$BASE/t$i")
    done
}

reset
rc=0
safe_clean_guarded skip_guard "${targets[@]}" "Skip guard" || rc=$?
[[ $rc -eq 0 ]] || { echo "SKIP_RC:$rc"; exit 1; }
for ((i = 1; i <= COUNT; i++)); do
    if [[ $i -eq 2 ]]; then
        ! handled "$BASE/t$i" || { echo "SKIP_HANDLED:t$i"; exit 1; }
    else
        handled "$BASE/t$i" || { echo "SKIP_MISSED:t$i"; exit 1; }
    fi
done

reset
rc=0
safe_clean_guarded stop_guard "${targets[@]}" "Stop guard" || rc=$?
[[ $rc -eq 75 ]] || { echo "STOP_RC:$rc"; exit 1; }
handled "$BASE/t1" || { echo "STOP_MISSED:t1"; exit 1; }
for ((i = 2; i <= COUNT; i++)); do
    ! handled "$BASE/t$i" || { echo "STOP_HANDLED:t$i"; exit 1; }
done
EOF
            [ "$status" -eq 0 ] || {
                echo "$mode/$count: $output"
                failures=$((failures + 1))
            }
        done
    done
    [ "$failures" -eq 0 ] || return 1
}

@test "a preview row asks once whether an owner runs, a real run asks before every item" {
    local base="$HOME/preview_owner_once"
    mkdir -p "$base"
    local i
    for i in 1 2 3 4 5; do printf 'x' > "$base/item$i.log"; done

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BASE="$base" MOLE_TEST_MODE=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
safe_remove() { return 0; }
pgrep() { printf x >> "$HOME/owner-calls"; return 1; }
owner_state() { mole_pgrep_any -x "Some Browser" -x "Some Helper"; }
delete_guard() { mole_clean_process_guard owner_state "Some Browser started"; }
row() {
    : > "$HOME/owner-calls"
    safe_clean_guarded delete_guard "$BASE"/item*.log "Owned logs" > /dev/null
    printf '%s=%s\n' "$1" "$(wc -c < "$HOME/owner-calls" | tr -d ' ')"
}

DRY_RUN=true
row preview
row next_preview
DRY_RUN=false
row run
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"preview=1"$'\n'"next_preview=1"$'\n'"run=5"* ]] || {
        echo "$output"
        return 1
    }
}

@test "safe_clean_guarded filters ineligible targets before the dry-run guard" {
    local base="$HOME/safe_clean_guarded_filtered"
    mkdir -p "$base/protected" "$base/whitelisted"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=true
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
should_protect_path() { [[ "\$1" == "$base/protected" ]]; }
is_path_whitelisted() { [[ "\$1" == "$base/whitelisted" ]]; }
holds_compiled_model_cache() { return 1; }
delete_guard() { echo "UNEXPECTED_GUARD:\$1"; return 1; }
register_dry_run_cleanup_target() { echo "UNEXPECTED_REGISTER:\$1"; }
safe_remove() { echo "UNEXPECTED_REMOVE:\$1"; }

rc=0
safe_clean_guarded delete_guard \
    "$base/missing" "$base/protected" "$base/whitelisted" \
    "Filtered guarded cache" || rc=\$?
[[ \$rc -eq 0 ]] || { echo "WRONG_RC:\$rc"; exit 1; }
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_GUARD"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REGISTER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "safe_clean skips missing targets before expensive policy probes" {
    local base="$HOME/safe_clean_missing_fast_path"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=true
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
should_protect_path() { echo "UNEXPECTED_PROTECT:\$1"; return 1; }
is_path_whitelisted() { echo "UNEXPECTED_WHITELIST:\$1"; return 1; }
holds_compiled_model_cache() { echo "UNEXPECTED_MODEL:\$1"; return 1; }
delete_guard() { echo "UNEXPECTED_GUARD:\$1"; return 1; }
register_dry_run_cleanup_target() { echo "UNEXPECTED_REGISTER:\$1"; }
safe_remove() { echo "UNEXPECTED_REMOVE:\$1"; }

safe_clean_guarded delete_guard "$base/missing" "Missing cache"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_"* ]] || return 1
}

@test "safe_clean propagates an interrupted parallel size worker before deletion" {
    local base="$HOME/safe_clean_parallel_interrupt"
    mkdir -p "$base/a" "$base/b" "$base/c" "$base/d"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
get_cleanup_path_size_kb() {
    [[ "\$1" == "$base/b" ]] && return 130
    echo 1
}
safe_remove() { echo "UNEXPECTED_REMOVE:\$1"; /bin/rm -rf "\$1"; }

rc=0
safe_clean "$base/a" "$base/b" "$base/c" "$base/d" \
    "Interrupted size batch" || rc=\$?
[[ \$rc -eq 130 ]] || { echo "WRONG_RC:\$rc"; exit 1; }
for path in "$base/a" "$base/b" "$base/c" "$base/d"; do
    [[ -d "\$path" ]] || { echo "WRONG: removed \$path"; exit 1; }
done
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "safe_clean stops a multi-target batch when deletion is interrupted" {
    local base="$HOME/safe_clean_delete_interrupt"
    mkdir -p "$base/a" "$base/b"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
get_cleanup_path_size_kb() { echo 1; }
safe_remove() {
    echo "REMOVE:\$1"
    [[ "\$1" == "$base/a" ]] && return 130
    /bin/rm -rf "\$1"
}

rc=0
safe_clean "$base/a" "$base/b" "Interrupted delete batch" || rc=\$?
[[ \$rc -eq 130 ]] || { echo "WRONG_RC:\$rc"; exit 1; }
[[ -d "$base/a" && -d "$base/b" ]] || exit 1
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"REMOVE:$base/a"* ]] || return 1
    [[ "$output" != *"REMOVE:$base/b"* ]]
}

@test "safe_clean keeps cancellation sticky across best-effort callers" {
    local base="$HOME/safe_clean_sticky_interrupt"
    mkdir -p "$base/a" "$base/b"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
get_cleanup_path_size_kb() { echo 1; }
safe_remove() {
    echo "REMOVE:\$1"
    return 130
}

# Simulate an older best-effort cleanup family swallowing the first status.
safe_clean "$base/a" "Interrupted first cleanup" || true
safe_remove() {
    echo "UNEXPECTED_REMOVE:\$1"
    /bin/rm -rf "\$1"
}
rc=0
safe_clean "$base/b" "Later cleanup" || rc=\$?
[[ \$rc -eq 130 ]] || { echo "WRONG_RC:\$rc"; exit 1; }
[[ -d "$base/a" && -d "$base/b" ]] || exit 1
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"REMOVE:$base/a"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "safe_clean treats a real directory size timeout as size-unknown and keeps cleaning" {
    local base="$HOME/safe-clean-real-timeout"
    mkdir -p "$base/candidate"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 \
        /bin/bash --noprofile --norc <<EOF
set -euo pipefail
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
unset MOLE_CLEAN_SIZING_TIMEOUTS
run_with_timeout() { return 124; }
safe_remove() { echo "REMOVE:\$1"; /bin/rm -rf "\$1"; }

rc=0
safe_clean "$base/candidate" "Timed out directory" || rc=\$?
printf 'RC=%s CANCEL=%s TIMEOUTS=%s\n' "\$rc" "\${MOLE_CLEAN_CANCEL_STATUS:-0}" "\${MOLE_CLEAN_SIZING_TIMEOUTS:-0}"
[[ ! -e "$base/candidate" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=0 CANCEL=0 TIMEOUTS=1"* ]] || return 1
    [[ "$output" == *"REMOVE:$base/candidate"* ]] || return 1
}

@test "safe_clean keeps cleaning when a parallel size worker times out (#1374)" {
    local base="$HOME/safe_clean_parallel_timeout"
    mkdir -p "$base/a" "$base/b" "$base/c" "$base/d" "$base/e"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
files_cleaned=0
total_size_cleaned=0
total_items=0
unset MOLE_CLEAN_SIZING_TIMEOUTS
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
get_cleanup_path_size_kb() {
    [[ "\$1" == "$base/c" ]] && return 124
    echo 1
}
safe_remove() { echo "REMOVE:\$1"; /bin/rm -rf "\$1"; }

rc=0
safe_clean "$base/a" "$base/b" "$base/c" "$base/d" "$base/e" \
    "Timed out size batch" || rc=\$?
printf 'RC=%s CANCEL=%s TIMEOUTS=%s\n' "\$rc" "\${MOLE_CLEAN_CANCEL_STATUS:-0}" "\${MOLE_CLEAN_SIZING_TIMEOUTS:-0}"
for path in "$base/a" "$base/b" "$base/c" "$base/d" "$base/e"; do
    if [[ -d "\$path" ]]; then
        echo "WRONG: kept \$path"
        exit 1
    fi
done
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=0 CANCEL=0 TIMEOUTS=1"* ]] || return 1
    [[ "$output" == *"REMOVE:$base/c"* ]] || return 1
}

@test "safe_clean keeps cleaning when a removal times out (#1384)" {
    local base="$HOME/safe_clean_removal_timeout"
    mkdir -p "$base/a" "$base/b"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 \
        /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
export MO_NO_OPLOG=1
files_cleaned=0
total_size_cleaned=0
total_items=0
unset MOLE_CLEAN_SIZING_TIMEOUTS MOLE_CLEAN_REMOVAL_TIMEOUTS
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
get_cleanup_path_size_kb() { echo 1; }
run_with_timeout() {
    [[ "\${2:-}" == "rm" ]] && return 124
    "\$@"
}

rc=0
safe_clean "$base/a" "$base/b" "Removal timeout batch" || rc=\$?
printf 'RC=%s CANCEL=%s REMOVAL=%s\n' "\$rc" "\${MOLE_CLEAN_CANCEL_STATUS:-0}" "\${MOLE_CLEAN_REMOVAL_TIMEOUTS:-0}"
[[ -d "$base/a" && -d "$base/b" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=0 CANCEL=0 REMOVAL=2"* ]] || return 1
}

@test "safe_clean keeps cleaning when a parallel removal times out (#1384)" {
    local base="$HOME/safe_clean_parallel_removal_timeout"
    mkdir -p "$base/a" "$base/b" "$base/c" "$base/d" "$base/e"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 \
        /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
export MO_NO_OPLOG=1
files_cleaned=0
total_size_cleaned=0
total_items=0
unset MOLE_CLEAN_SIZING_TIMEOUTS MOLE_CLEAN_REMOVAL_TIMEOUTS
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
get_cleanup_path_size_kb() { echo 1; }
run_with_timeout() {
    [[ "\${2:-}" == "rm" ]] && return 124
    "\$@"
}

rc=0
safe_clean "$base/a" "$base/b" "$base/c" "$base/d" "$base/e" \
    "Parallel removal timeout batch" || rc=\$?
printf 'RC=%s CANCEL=%s REMOVAL=%s\n' "\$rc" "\${MOLE_CLEAN_CANCEL_STATUS:-0}" "\${MOLE_CLEAN_REMOVAL_TIMEOUTS:-0}"
for path in "$base/a" "$base/b" "$base/c" "$base/d" "$base/e"; do
    [[ -d "\$path" ]] || echo "WRONG: missing \$path"
done
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=0 CANCEL=0 REMOVAL=5"* ]] || return 1
    [[ "$output" != *"WRONG"* ]] || return 1
}

@test "safe_clean still cancels on an interrupted removal (>=128)" {
    local base="$HOME/safe_clean_removal_interrupt"
    mkdir -p "$base/a" "$base/b"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 \
        /bin/bash --noprofile --norc << EOF
set -euo pipefail
source "\$PROJECT_ROOT/lib/core/common.sh"
source "\$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
export MO_NO_OPLOG=1
files_cleaned=0
total_size_cleaned=0
total_items=0
unset MOLE_CLEAN_SIZING_TIMEOUTS MOLE_CLEAN_REMOVAL_TIMEOUTS
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
get_cleanup_path_size_kb() { echo 1; }
run_with_timeout() {
    [[ "\${2:-}" == "rm" ]] && return 130
    "\$@"
}

rc=0
safe_clean "$base/a" "$base/b" "Interrupted removal batch" || rc=\$?
printf 'RC=%s CANCEL=%s REMOVAL=%s\n' "\$rc" "\${MOLE_CLEAN_CANCEL_STATUS:-0}" "\${MOLE_CLEAN_REMOVAL_TIMEOUTS:-0}"
[[ -d "$base/a" && -d "$base/b" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=130 CANCEL=130 REMOVAL=0"* ]] || return 1
}

@test "mo clean --dry-run skips system cleanup in non-interactive mode" {
    set_mock_sudo_uncached
    run_clean_dry_run
    [ "$status" -eq 0 ]
    [[ "$output" == *"Dry Run Mode"* ]] || return 1
    [[ "$output" == *"sudo -v && mo clean --dry-run"* ]] || return 1
    [[ "$output" != *"system preview included"* ]]
}

@test "MOLE_DRY_RUN enables the complete clean preview without deleting Trash" {
    mkdir -p "$HOME/.Trash"
    printf 'keep\n' > "$HOME/.Trash/env-dry-run-sentinel"

    run env HOME="$HOME" MOLE_TEST_MODE=1 MOLE_DRY_RUN=1 \
        "$PROJECT_ROOT/mole" clean

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Dry Run Mode"* ]] || return 1
    [[ -f "$HOME/.Trash/env-dry-run-sentinel" ]]
}

@test "mo clean --dry-run does not probe sudo in test mode" {
    set_mock_sudo_cached
    cat > "$TEST_MOCK_BIN/sudo" << 'MOCK'
#!/bin/bash
echo "sudo should not be called" >&2
exit 99
MOCK
    chmod +x "$TEST_MOCK_BIN/sudo"

    run_clean_dry_run
    [ "$status" -eq 0 ]
    [[ "$output" == *"sudo -v && mo clean --dry-run"* ]] || return 1
    [[ "$output" != *"sudo should not be called"* ]]
}

@test "mo clean rejects removed cleanup selection flags" {
    local removed_flag
    for removed_flag in "--select" "--categories" "--exclude"; do
        run env HOME="$HOME" MOLE_TEST_MODE=1 "$PROJECT_ROOT/mole" clean "$removed_flag"
        [ "$status" -eq 1 ]
        [[ "$output" == *"was removed in this release"* ]] || return 1
        [[ "$output" == *"mo clean --dry-run"* ]] || return 1
    done
}

@test "mo clean --dry-run shows hint when sudo is not cached" {
    set_mock_sudo_uncached
    run_clean_dry_run
    [ "$status" -eq 0 ]
    [[ "$output" == *"sudo -v"* ]] || return 1
    [[ "$output" == *"full preview"* ]]
}

@test "mo clean adopts cached sudo before system cleanup (#1084)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
TRACE="$HOME/sudo-adopt.log"
> "$TRACE"

source "$PROJECT_ROOT/bin/clean.sh"

DRY_RUN=false
EXTERNAL_VOLUME_TARGET=""

sudo() {
    printf 'sudo %s\n' "$*" >> "$TRACE"
    [[ "${1:-}" == "-n" && "${2:-}" == "-v" ]]
}
_start_sudo_keepalive() {
    printf 'keepalive\n' >> "$TRACE"
    echo "keepalive-pid"
}
_stop_sudo_keepalive() { :; }

start_cleanup
cat "$TRACE"
printf 'SYSTEM_CLEAN=%s\n' "$SYSTEM_CLEAN"
printf 'MOLE_SUDO_ESTABLISHED=%s\n' "$MOLE_SUDO_ESTABLISHED"
printf 'MOLE_SUDO_KEEPALIVE_PID=%s\n' "$MOLE_SUDO_KEEPALIVE_PID"
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"sudo -n -v"* ]] || return 1
    [[ "$output" == *"keepalive"* ]] || return 1
    [[ "$output" == *"SYSTEM_CLEAN=true"* ]] || return 1
    [[ "$output" == *"MOLE_SUDO_ESTABLISHED=true"* ]] || return 1
    [[ "$output" == *"MOLE_SUDO_KEEPALIVE_PID=keepalive-pid"* ]]
}

@test "mo clean emits OSC 7501 at lifecycle transitions only on terminal stderr" {
    run python3 "$PROJECT_ROOT/tests/clean_program_status_pty.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "clean main restores the terminal and exits with an interrupted cleanup status" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

start_cleanup() { :; }
hide_cursor() { printf 'HIDE\n'; }
perform_cleanup() { return 130; }
show_cursor() { printf 'SHOW\n'; }

main
SCRIPT

    [ "$status" -eq 130 ]
    [[ "$output" == *"HIDE"* ]] || return 1
    [[ "$output" == *"SHOW"* ]]
}

@test "mo clean sudo prompt preserves a directly typed password (#1059)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

ensure_sudo_session() {
    echo "ENSURE_PLAIN"
    return 0
}
ensure_sudo_session_with_password() {
    echo "ENSURE_PASSWORD=$1"
    [[ "$1" == "secret" ]]
}
drain_pending_input() { :; }
# A user who expects a password prompt may start typing immediately. The first
# printable key and the rest of the line must reach authentication together.
read_key() {
    echo "CHAR:s"
}
read_clean_sudo_password_remainder() {
    printf -v "$1" '%s' "ecret"
}

prompt_for_system_clean
printf '\nSYSTEM_CLEAN=%s\n' "$SYSTEM_CLEAN"
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"continue"* ]] || return 1
    [[ "$output" != *"Enter"*"password"* ]] || return 1
    [[ "$output" == *"ENSURE_PASSWORD=secret"* ]] || return 1
    [[ "$output" != *"ENSURE_PLAIN"* ]] || return 1
    [[ "$output" == *"SYSTEM_CLEAN=true"* ]] || return 1
    [[ "$output" != *"Skipped"* ]]
}

@test "mo clean sudo prompt strips bracketed-paste tail and preserves UTF-8 password under LC_ALL=C" {
    run python3 - "$PROJECT_ROOT" "$HOME" << 'PY'
import errno, fcntl, os, pty, select, subprocess, sys, termios, time, tty

root, home = sys.argv[1], sys.argv[2]
script = r'''
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
ensure_sudo_session() { echo "ENSURE_PLAIN"; return 1; }
ensure_sudo_session_with_password() {
    printf 'PW_HEX=%s\n' "$(printf '%s' "$1" | od -An -tx1 | tr -d ' \n')"
    [[ "$1" == $'\xc3\xa9pass' ]]
}
drain_pending_input() { :; }
prompt_for_system_clean
printf '\nSYSTEM_CLEAN=%s\n' "$SYSTEM_CLEAN"
'''

def own_tty():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)

master, slave = pty.openpty()
try:
    tty.setcbreak(slave)
    os.write(master, b'\xc3\xa9pass\x1b[201~\r\n')
    env = dict(os.environ, PROJECT_ROOT=root, HOME=home, TERM='xterm-256color')
    proc = subprocess.Popen(
        ['/bin/bash', '--noprofile', '--norc', '-c', script],
        env=env, stdin=slave, stdout=slave, stderr=slave, preexec_fn=own_tty
    )
    os.close(slave)
    slave = None
    buf = bytearray()
    deadline = time.monotonic() + 10
    while select.select([master], [], [], max(0, deadline - time.monotonic()))[0]:
        try:
            chunk = os.read(master, 4096)
        except OSError as exc:
            if exc.errno == errno.EIO:
                break
            raise
        if not chunk:
            break
        buf.extend(chunk)
    proc.wait(timeout=5)
    sys.stdout.write(buf.decode('utf-8', 'replace'))
    sys.exit(proc.returncode)
finally:
    os.close(master)
    if slave is not None:
        os.close(slave)
PY

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PW_HEX=c3a970617373"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"ENSURE_PLAIN"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SYSTEM_CLEAN=true"* ]] || { echo "$output"; return 1; }
}

@test "mo clean sudo prompt falls back to native sudo prompt when direct password fails" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

ensure_sudo_session_with_password() {
    echo "ENSURE_PASSWORD_FAILED"
    return 1
}
ensure_sudo_session() {
    echo "ENSURE_NATIVE_FALLBACK"
    return 0
}
drain_pending_input() { :; }
read_key() { echo "CHAR:x"; }
read_clean_sudo_password_remainder() { printf -v "$1" '%s' "wrong"; }

prompt_for_system_clean
printf '\nSYSTEM_CLEAN=%s\n' "$SYSTEM_CLEAN"
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"ENSURE_PASSWORD_FAILED"* ]] || return 1
    [[ "$output" == *"ENSURE_NATIVE_FALLBACK"* ]] || return 1
    [[ "$output" == *"SYSTEM_CLEAN=true"* ]] || return 1

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

ensure_sudo_session_with_password() { return 1; }
ensure_sudo_session() {
    echo "ENSURE_NATIVE_FALLBACK_FAILED"
    return 1
}
drain_pending_input() { :; }
read_key() { echo "CHAR:x"; }
read_clean_sudo_password_remainder() { printf -v "$1" '%s' "wrong"; }

prompt_for_system_clean
printf '\nSYSTEM_CLEAN=%s\n' "$SYSTEM_CLEAN"
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"ENSURE_NATIVE_FALLBACK_FAILED"* ]] || return 1
    [[ "$output" == *"Authentication failed"* ]] || return 1
    [[ "$output" == *"SYSTEM_CLEAN=false"* ]]
}

@test "mo clean sudo prompt still skips on explicit Space (#1059)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

ensure_sudo_session() {
    echo "ENSURE_SUDO"
    return 0
}
drain_pending_input() { :; }
read_key() {
    echo "SPACE"
}

prompt_for_system_clean
printf '\nSYSTEM_CLEAN=%s\n' "$SYSTEM_CLEAN"
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"Skipped"* ]] || return 1
    [[ "$output" != *"ENSURE_SUDO"* ]] || return 1
    [[ "$output" == *"SYSTEM_CLEAN=false"* ]]
}

@test "cloud and office cleanup uses cooperative section budget instead of outer killer" {
    run /bin/bash -c "grep -Eq 'MOLE_CLOUD_OFFICE_SECTION_BUDGET_SEC' '$PROJECT_ROOT/lib/core/timeouts.sh'"
    [ "$status" -eq 0 ]

    run /bin/bash -c "grep -Eq '_run_cleanup_step run_cloud_and_office_cleanup' '$PROJECT_ROOT/bin/clean.sh'"
    [ "$status" -eq 0 ]

    run /bin/bash -c "! grep -Eq 'run_with_timeout 300[[:space:]]+bash[[:space:]]+-c' '$PROJECT_ROOT/bin/clean.sh'"
    [ "$status" -eq 0 ]
}

@test "cloud and office section budget continues later cleanup sections (#1513)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 \
        MOLE_CLOUD_OFFICE_SECTION_BUDGET_SEC=0 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

DRY_RUN=false
SYSTEM_CLEAN=false
EXTERNAL_VOLUME_TARGET=""
WHITELIST_PATTERNS=()
WHITELIST_WARNINGS=()

check_tcc_permissions() { :; }
start_section() { :; }
end_section() { :; }
log_operation_session_end() { :; }
clean_user_essentials() { :; }
clean_finder_metadata() { :; }
clean_app_caches() { :; }
clean_browsers() { :; }
clean_cloud_storage() { :; }
clean_office_applications() { echo "OFFICE_SHOULD_NOT_RUN"; return 0; }
clean_user_gui_applications() { :; }
clean_virtualization_tools() { :; }
clean_application_support_logs() { :; }
clean_orphaned_app_data() { :; }
clean_orphaned_system_services() { :; }
clean_orphaned_container_stubs() { :; }
show_user_launch_agent_hint_notice() { :; }
clean_apple_silicon_caches() { :; }
clean_cached_device_firmware() { :; }
clean_time_machine_failed_backups() { :; }
check_large_file_candidates() { :; }
show_project_artifact_hint_notice() { :; }

developer_tools_called=false
clean_developer_tools() {
    developer_tools_called=true
    return 0
}

perform_cleanup
printf 'DEV=%s\n' "$developer_tools_called"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"DEV=true"* ]] || return 1
    [[ "$output" == *"Cleanup complete"* ]] || return 1
    [[ "$output" != *"Cleanup cancelled"* ]] || return 1
    [[ "$output" == *"time limit reached, skipped remaining items"* ]] || return 1
    [[ "$output" != *"OFFICE_SHOULD_NOT_RUN"* ]] || return 1
}

@test "mo clean summary separates tracked cleanup from free space change" {
    local mock_bin="$HOME/bin"
    mkdir -p "$mock_bin"
    cat > "$mock_bin/df" << 'MOCK'
#!/bin/bash
count_file="${MOLE_DF_COUNT:?}"
count=0
if [[ -f "$count_file" ]]; then
    count=$(cat "$count_file")
fi
count=$((count + 1))
printf '%s\n' "$count" > "$count_file"

available=73400320
if [[ "$count" -ge 2 ]]; then
    available=74400320
fi

printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/disk1 200000000 126599680 %s 64%% /\n' "$available"
MOCK
    chmod +x "$mock_bin/df"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$mock_bin:$PATH" MOLE_DF_COUNT="$HOME/df.count" MOLE_TEST_MODE=0 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

DRY_RUN=false
SYSTEM_CLEAN=false
EXTERNAL_VOLUME_TARGET=""
WHITELIST_PATTERNS=()
WHITELIST_WARNINGS=()

check_tcc_permissions() { :; }
start_section() { :; }
end_section() { :; }
log_operation_session_end() { :; }

clean_user_essentials() {
    total_size_cleaned=$((total_size_cleaned + 1000000))
    files_cleaned=$((files_cleaned + 1))
    total_items=$((total_items + 1))
}
clean_finder_metadata() { :; }
clean_app_caches() { :; }
clean_browsers() { :; }
run_cloud_and_office_cleanup() { :; }
clean_developer_tools() { :; }
clean_user_gui_applications() { :; }
clean_virtualization_tools() { :; }
clean_application_support_logs() { :; }
clean_orphaned_app_data() { :; }
clean_orphaned_system_services() { :; }
clean_orphaned_container_stubs() { :; }
show_user_launch_agent_hint_notice() { :; }
clean_apple_silicon_caches() { :; }
clean_cached_device_firmware() { :; }
clean_time_machine_failed_backups() { :; }
check_large_file_candidates() { :; }
show_project_artifact_hint_notice() { :; }

perform_cleanup
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Free space: 75.16GB"* ]] || return 1
    [[ "$output" == *"Removed:"* ]] || return 1
    [[ "$output" == *"1.02GB"* ]] || return 1
    [[ "$output" == *"Free space: 76.19GB (+1.02GB)"* ]] || return 1
    [[ "$output" != *"Space freed:"* ]] || return 1
    [ "$(cat "$HOME/df.count")" = "2" ]
}

@test "mo clean --dry-run survives an unwritable TMPDIR" {
    local blocked_tmp="$HOME/blocked-tmp"
    mkdir -p "$blocked_tmp"
    chmod 500 "$blocked_tmp"

    set_mock_sudo_uncached
    local test_path="$PATH"
    if [[ -n "${TEST_MOCK_BIN:-}" ]]; then
        test_path="$TEST_MOCK_BIN:$PATH"
    fi

    run env HOME="$HOME" TMPDIR="$blocked_tmp" MOLE_TEST_MODE=1 PATH="$test_path" \
        "$PROJECT_ROOT/mole" clean --dry-run

    [ "$status" -eq 0 ]
    [[ "$output" != *"mktemp:"* ]] || return 1
    [[ "$output" != *"Failed to create temporary file"* ]] || return 1
    [ -d "$HOME/.cache/mole/tmp" ]
}

@test "read-only preview directory still requires a working cleanup ledger" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
mkdir "$HOME/locked"
chmod 500 "$HOME/locked"
CLEAN_PREVIEW_FINAL_FILE="$HOME/locked/clean-list.txt"
prepare_clean_preview_file
write_clean_preview_header
[[ -f "$CLEAN_PREVIEW_LEDGER_FILE" && ! -e "$CLEAN_PREVIEW_FINAL_FILE" ]] || exit 1
if publish_clean_preview_file; then exit 1; fi
create_temp_file() { return 1; }
if prepare_clean_preview_file; then exit 1; fi
echo "ledger required"
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == "ledger required" ]] || return 1
}

@test "mo clean --dry-run keeps the terminal preview when the detailed list is read-only" {
    local preview="$HOME/.config/mole/clean-list.txt"
    local cache="$HOME/Library/Caches/TestApp/cache.tmp"
    mkdir -p "${cache%/*}"
    echo "cache data" > "$cache"
    echo "previous preview" > "$preview"
    chmod 400 "$preview"

    set_mock_sudo_uncached "$HOME"
    set_mock_host_toolchains "$HOME"
    run env HOME="$HOME" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=1 \
        PATH="$TEST_MOCK_BIN:$MOCK_TOOLCHAIN_BIN:$PATH" \
        "$PROJECT_ROOT/mole" clean --dry-run
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Potential space:"* ]] || return 1
    [[ "$output" == *"Cleanup preview file could not be written safely"* ]] || return 1
    [[ "$output" != *"Detailed file list:"* ]] || return 1
    [[ "$(cat "$preview")" == "previous preview" ]] || return 1
    [[ "$(cat "$cache")" == "cache data" ]] || return 1
    grep -Fq "clean-dry-run" "$HOME/Library/Logs/mole/operations.log"
}

@test "mo clean --dry-run reports user cache without deleting it" {
    mkdir -p "$HOME/Library/Caches/TestApp"
    echo "cache data" > "$HOME/Library/Caches/TestApp/cache.tmp"

    run env HOME="$HOME" MOLE_TEST_MODE=1 "$PROJECT_ROOT/mole" clean --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"User app cache"* ]] || return 1
    [[ "$output" == *"Potential space"* ]] || return 1
    [ -f "$HOME/Library/Caches/TestApp/cache.tmp" ]
}

@test "mo clean --dry-run reports stale login item without deleting it" {
    mkdir -p "$HOME/Library/LaunchAgents"
    cat > "$HOME/Library/LaunchAgents/com.example.stale.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.stale</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/Missing.app/Contents/MacOS/Missing</string>
    </array>
</dict>
</plist>
PLIST

    # MOLE_TEST_MODE=1 short-circuits clean into a stub that never reaches
    # the App leftovers section, so the report assertion needs the real
    # sections to run. Dry-run keeps this side-effect free.
    set_mock_host_toolchains
    run env HOME="$HOME" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=1 \
        PATH="$MOCK_TOOLCHAIN_BIN:$PATH" "$PROJECT_ROOT/mole" clean --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"Stale login item"*"~/Library/LaunchAgents/com.example.stale.plist"* ]] || return 1
    [ -f "$HOME/Library/LaunchAgents/com.example.stale.plist" ]
}

@test "mo clean --dry-run does not export duplicate targets across sections" {
    mkdir -p "$HOME/Library/Application Support/Code/CachedData"
    echo "cache" > "$HOME/Library/Application Support/Code/CachedData/data.bin"

    set_mock_host_toolchains
    # Deduplication needs an idle fixture owner, independent of host editors.
    printf '#!/bin/bash\nexit 1\n' > "$MOCK_TOOLCHAIN_BIN/pgrep"
    chmod +x "$MOCK_TOOLCHAIN_BIN/pgrep"
    run env HOME="$HOME" MOLE_TEST_MODE=0 \
        PATH="$MOCK_TOOLCHAIN_BIN:$PATH" "$PROJECT_ROOT/mole" clean --dry-run
    [ "$status" -eq 0 ]

    run grep -c "Application Support/Code/CachedData" "$HOME/.config/mole/clean-list.txt"
    [ "$status" -eq 0 ]
    [ "$output" -eq 1 ]
}

@test "mo clean --dry-run keeps container totals and preview paths consistent (#1282)" {
    # This assertion depends on an exact total. Give it a private HOME so
    # hidden directories left by earlier cases cannot add cleanup candidates.
    local test_home
    test_home="$(mktemp -d "${BATS_TEST_TMPDIR}/clean-1282-home.XXXXXX")"
    mkdir -p "$test_home/.config/mole"

    local explicit_cache="$test_home/Library/Containers/com.apple.AppStore/Data/Library/Caches"
    local generic_cache="$test_home/Library/Containers/com.example.generic/Data/Library/Caches"
    local compiled_cache="$generic_cache/com.apple.e5rt.e5bundlecache"
    local whitelisted_cache="$test_home/Library/Containers/com.example.whitelisted/Data/Library/Caches"
    local protected_cache="$test_home/Library/Containers/com.apple.Safari/Data/Library/Caches"
    mkdir -p "$explicit_cache" "$generic_cache" "$compiled_cache" "$whitelisted_cache" "$protected_cache"
    dd if=/dev/zero of="$explicit_cache/explicit.bin" bs=1024 count=1024 2> /dev/null
    dd if=/dev/zero of="$generic_cache/generic.bin" bs=1024 count=1024 2> /dev/null
    dd if=/dev/zero of="$compiled_cache/model.bin" bs=1024 count=1024 2> /dev/null
    dd if=/dev/zero of="$whitelisted_cache/keep.bin" bs=1024 count=1024 2> /dev/null
    dd if=/dev/zero of="$protected_cache/protected.bin" bs=1024 count=1024 2> /dev/null
    printf '%s\n' "$whitelisted_cache/keep.bin" > "$test_home/.config/mole/whitelist"
    set_mock_sudo_uncached "$test_home"
    set_mock_host_toolchains "$test_home"
    run env HOME="$test_home" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=1 \
        MOLE_TIMEOUT_MEDIUM_PROBE_SEC=30 \
        PATH="$TEST_MOCK_BIN:$MOCK_TOOLCHAIN_BIN:$PATH" \
        "$PROJECT_ROOT/mole" clean --dry-run

    [ "$status" -eq 0 ] || return 1
    local preview="$test_home/.config/mole/clean-list.txt"
    [[ -f "$preview" ]] || return 1
    [[ "$(grep -cF "$explicit_cache/explicit.bin" "$preview")" -eq 1 ]] || return 1
    [[ "$(grep -cF "$generic_cache/generic.bin" "$preview")" -eq 1 ]] || return 1
    [[ "$(grep -cF "$compiled_cache/model.bin" "$preview")" -eq 0 ]] || return 1
    [[ "$(grep -cF "$whitelisted_cache/keep.bin" "$preview")" -eq 0 ]] || return 1
    [[ "$(grep -cF "$protected_cache/protected.bin" "$preview")" -eq 0 ]] || return 1
    local preview_total preview_items preview_categories
    preview_total=$(sed -n 's/^# Potential cleanup: //p' "$preview")
    preview_items=$(sed -n 's/^# Items: //p' "$preview")
    preview_categories=$(sed -n 's/^# Categories: //p' "$preview")
    [[ -n "$preview_total" && "$preview_items" =~ ^[0-9]+$ && "$preview_categories" =~ ^[0-9]+$ ]] || return 1
    [[ "$output" != *"Category total"* ]] || return 1
    printf '%s\n' "$output" | grep -F "Potential space:" |
        grep -E " · $preview_items items?\b" |
        grep -qF "$preview_total" || return 1
    # The box keeps two lines: the total and the file list.
    [[ "$output" != *"Categories:"* && "$output" != *"add protection rules"* ]] || return 1
}

@test "mo clean protects mediaanalysisd, SiriEntityCache, and Suggestions (#2504)" {
    local test_home
    test_home="$(mktemp -d "${BATS_TEST_TMPDIR}/clean-2504-home.XXXXXX")"
    mkdir -p "$test_home/.config/mole"

    local media_tmp="$test_home/Library/Containers/com.apple.mediaanalysisd/Data/tmp/Pissarro"
    local media_cache="$test_home/Library/Containers/com.apple.mediaanalysisd/Data/Library/Caches/com.apple.VisualIntelligence"
    local siri_cache="$test_home/Library/Caches/SiriEntityCache"
    local suggestions_dir="$test_home/Library/Suggestions/Harvesting"
    mkdir -p "$media_tmp" "$media_cache" "$siri_cache" "$suggestions_dir"
    dd if=/dev/zero of="$media_tmp/state.bin" bs=1024 count=64 2> /dev/null
    dd if=/dev/zero of="$media_cache/ocr.index" bs=1024 count=64 2> /dev/null
    dd if=/dev/zero of="$siri_cache/entities.db" bs=1024 count=64 2> /dev/null
    dd if=/dev/zero of="$suggestions_dir/harvest.kvcache" bs=1024 count=64 2> /dev/null

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
should_protect_path "$HOME/Library/Containers/com.apple.mediaanalysisd/Data/tmp/Pissarro"
should_protect_path "$HOME/Library/Containers/com.apple.mediaanalysisd/Data/Library/Caches/com.apple.VisualIntelligence"
should_protect_path "$HOME/Library/Caches/SiriEntityCache"
should_protect_path "$HOME/Library/Suggestions/Harvesting"
EOF
    [ "$status" -eq 0 ]

    set_mock_sudo_uncached "$test_home"
    set_mock_host_toolchains "$test_home"
    run env HOME="$test_home" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=1 \
        MOLE_TIMEOUT_MEDIUM_PROBE_SEC=30 \
        PATH="$TEST_MOCK_BIN:$MOCK_TOOLCHAIN_BIN:$PATH" \
        "$PROJECT_ROOT/mole" clean --dry-run
    [ "$status" -eq 0 ]

    local preview="$test_home/.config/mole/clean-list.txt"
    if [[ -f "$preview" ]]; then
        [[ "$(grep -cF "com.apple.mediaanalysisd" "$preview")" -eq 0 ]] || return 1
        [[ "$(grep -cF "SiriEntityCache" "$preview")" -eq 0 ]] || return 1
        [[ "$(grep -cF "Library/Suggestions" "$preview")" -eq 0 ]] || return 1
    fi
}

@test "dry-run ledger keeps shell-timeout child candidates and unknown sizes" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

DRY_RUN=true
CLEAN_PREVIEW_FINAL_FILE="$HOME/ledger-preview.txt"
prepare_clean_preview_file
CURRENT_SECTION="Cloud & Office"
candidate="$HOME/Library/Application Support/Cloud/cache.bin"
mkdir -p "$(dirname "$candidate")"
touch "$candidate"

record_timeout_candidate() {
    record_dry_run_cleanup_target "$candidate" 0 1 false
}
record_timeout_candidate

render_clean_preview_from_ledger
printf 'PARTIAL=%s\n' "$DRY_RUN_TOTAL_PARTIAL"
cat "$EXPORT_LIST_FILE"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"PARTIAL=true"* ]] || return 1
    [[ "$output" == *"Cloud & Office"* ]] || return 1
    [[ "$output" == *"cache.bin  # size unknown"* ]] || return 1
}

@test "dry-run ledger counts a candidate nested under a measured candidate once" {
    # "User essentials" sweeps ~/Library/Caches/* whole, then "Developer
    # tools" lists ~/Library/Caches/Yarn/v6 again. A real run frees those
    # bytes once, but the preview measured both, so Potential space counted
    # them twice. The nested row stays in the preview file (a whitelist entry
    # for the child is how a user protects it) and is marked as counted under
    # its ancestor. An ancestor whose own size is unknown must not hide its
    # measured children, and a stale unknown-size duplicate of a measured
    # ancestor must not either. A child recorded before its parent is still
    # covered. A path with a newline inside survives both engines unchanged.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

DRY_RUN=true
parent="$HOME/Library/Caches/Yarn"
child="$parent/v6"
sibling="$HOME/Library/Caches/Other"
unknown_parent="$HOME/Library/Caches/Slow"
unknown_child="$unknown_parent/berry"
late_parent="$HOME/Library/Application Support/Quark/videoCache"
early_child="$late_parent/abc_contents"
dup_parent="$HOME/Library/Caches/Twice"
dup_child="$dup_parent/inner"
newline_parent="$HOME/Library/Caches/Odd"$'\n'"name"
newline_child="$newline_parent/sub"
mkdir -p "$child" "$sibling" "$unknown_child" "$early_child" "$dup_child" "$newline_child"

for engine in perl bash; do
    if [[ "$engine" == "bash" ]]; then
        # No perl at all: neither the system perl timeout.sh resolved nor a PATH one.
        MO_TIMEOUT_PERL_BIN=""
        command() {
            if [[ "${1:-}" == "-v" && "${2:-}" == "perl" ]]; then
                return 1
            fi
            builtin command "$@"
        }
    fi
    CLEAN_PREVIEW_FINAL_FILE="$HOME/nested-preview-$engine.txt"
    prepare_clean_preview_file

    CURRENT_SECTION="User essentials"
    record_dry_run_cleanup_target "$parent/" 3072 1 true
    record_dry_run_cleanup_target "$sibling" 512 1 true
    record_dry_run_cleanup_target "$unknown_parent" 0 1 false
    record_dry_run_cleanup_target "$dup_parent" 0 1 false
    record_dry_run_cleanup_target "$dup_parent" 800 1 true
    record_dry_run_cleanup_target "$newline_parent" 100 1 true
    CURRENT_SECTION="Apps & utilities"
    record_dry_run_cleanup_target "$early_child" 900 3 true
    CURRENT_SECTION="Developer tools"
    record_dry_run_cleanup_target "$child" 3072 4 true
    record_dry_run_cleanup_target "$unknown_child" 256 2 true
    record_dry_run_cleanup_target "$dup_child" 64 1 true
    record_dry_run_cleanup_target "$newline_child" 50 1 true
    CURRENT_SECTION="Application Support"
    record_dry_run_cleanup_target "$late_parent" 1000 1 true

    render_clean_preview_from_ledger
    printf '%s TOTAL_KB=%s ITEMS=%s PARTIAL=%s\n' \
        "$engine" "$total_size_cleaned" "$files_cleaned" "$DRY_RUN_TOTAL_PARTIAL"
    grep -v '^#' "$EXPORT_LIST_FILE" | tr '\n' '|' | sed "s|^|$engine |"
    printf '\n'
done
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    local engine
    for engine in perl bash; do
        # Yarn 3072 + Other 512 + Slow/berry 256 + Twice/inner 64 + Odd 100
        # + Quark videoCache 1000. Yarn/v6, abc_contents and Odd/sub are
        # inside measured ancestors; Twice stays unknown, so inner counts.
        [[ "$output" == *"$engine TOTAL_KB=5004 ITEMS=9 PARTIAL=true"* ]] || return 1
        [[ "$output" == *"$engine "*"$HOME/Library/Caches/Yarn/  # 3.1MB|"* ]] || return 1
        [[ "$output" == *"$HOME/Library/Caches/Yarn/v6  # 3.1MB, 4 items, counted under $HOME/Library/Caches/Yarn|"* ]] || return 1
        [[ "$output" == *"$HOME/Library/Caches/Slow  # size unknown|"* ]] || return 1
        [[ "$output" == *"$HOME/Library/Caches/Slow/berry  # 262KB, 2 items|"* ]] || return 1
        [[ "$output" == *"$HOME/Library/Caches/Twice/inner  # 66KB|"* ]] || return 1
        [[ "$output" == *"videoCache/abc_contents  # 922KB, 3 items, counted under $HOME/Library/Application Support/Quark/videoCache|"* ]] || return 1
        [[ "$output" == *"name/sub  # 51KB, counted under $HOME/Library/Caches/Odd|name|"* ]] || return 1
    done
    # Both engines render the same preview body.
    local perl_body bash_body
    perl_body=$(printf '%s\n' "$output" | grep '^perl ' | sed 's/^perl //')
    bash_body=$(printf '%s\n' "$output" | grep '^bash ' | sed 's/^bash //')
    [[ -n "$perl_body" && "$perl_body" == "$bash_body" ]] || return 1
}

@test "the preview reads every file identity when it renders, not once per item" {
    # Two spellings of one file, or of one broken link, count once. A file that
    # left after it was listed keeps its row. A name ending in a newline is its
    # own file for perl; the Bash fallback merges it with the name without it.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

DRY_RUN=true
CURRENT_SECTION="Section"
base="$HOME/identities"
mkdir -p "$base/real"
printf 'x' > "$base/real/file"
ln -s "$base/real" "$base/alias"
ln -s "$base/nowhere" "$base/broken"
ln -s "$base" "$base/alias2"
eval "original_$(declare -f mole_path_identity)"

for engine in perl bash; do
    CLEAN_PREVIEW_FINAL_FILE="$HOME/identities-$engine.txt"
    prepare_clean_preview_file
    printf 'x' > "$base/gone"
    mole_path_identity() { echo "UNEXPECTED_IDENTITY:$1"; }
    append_dry_run_cleanup_target "$base/real/file" 10
    append_dry_run_cleanup_target "$base/alias/file" 10
    append_dry_run_cleanup_target "$base/broken" 10
    append_dry_run_cleanup_target "$base/alias2/broken" 10
    append_dry_run_cleanup_target "$base/gone" 10
    append_dry_run_cleanup_target "$base/gone"$'\n' 10
    mole_path_identity() { original_mole_path_identity "$@"; }
    rm -f "$base/gone"
    if [[ "$engine" == "bash" ]]; then
        # No perl at all: neither the system perl timeout.sh resolved nor a PATH one.
        MO_TIMEOUT_PERL_BIN=""
        command() {
            if [[ "${1:-}" == "-v" && "${2:-}" == "perl" ]]; then
                return 1
            fi
            builtin command "$@"
        }
    fi
    emit_deduplicated_dry_run_ledger 2>&1 | tr '\0\n' '|^' | sed "s|$HOME||g; s|^|$engine: |"
    echo
done
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_IDENTITY"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Unsuccessful"* ]] || { echo "$output"; return 1; }
    local engine line
    for engine in perl bash; do
        line=$(printf '%s\n' "$output" | grep "^$engine: ")
        [[ "$line" == *"|/identities/real/file|"* ]] || { echo "$output"; return 1; }
        [[ "$line" != *"|/identities/alias/file|"* ]] || { echo "$output"; return 1; }
        [[ "$line" == *"|/identities/broken|"* ]] || { echo "$output"; return 1; }
        [[ "$line" != *"|/identities/alias2/broken|"* ]] || { echo "$output"; return 1; }
        [[ "$line" == *"path:/identities/gone|10|1|true|Section|/identities/gone|"* ]] || { echo "$output"; return 1; }
    done
    line=$(printf '%s\n' "$output" | grep "^perl: ")
    [[ "$line" == *"|/identities/gone^|"* ]] || { echo "$output"; return 1; }
}

@test "dry-run ledger engines agree on separator bytes, trailing newlines and covered unknown rows" {
    # Raw ledger records exercise what record_dry_run_cleanup_target cannot
    # produce on demand: a path: identity, a path holding the byte the Bash
    # fallback uses to join its lookup strings, a path ending in a newline,
    # and an unknown-size child under a measured parent. Both engines must
    # emit identical bytes, and a covered unknown row must not make the
    # total partial, because its bytes are inside the measured parent.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

DRY_RUN=true
sep=$'\x1f'
nl=$'\n'
record() {
    printf '%s\0%s\0%s\0%s\0%s\0%s\0' "$1" "$2" "$3" "$4" "Section" "$5" \
        >> "$CLEAN_PREVIEW_LEDGER_FILE"
}
render_case() {
    local engine="$1" case_name="$2"
    CLEAN_PREVIEW_FINAL_FILE="$HOME/$case_name-$engine.txt"
    prepare_clean_preview_file
    if [[ "$case_name" == "mixed" ]]; then
        record "path:/a" 100 1 true "/a"
        record "path:/b" 100 1 true "/b"
        # A separate identity that reads like two joined entries.
        record "path:/a$sep${sep}path:/b" 100 1 true "/a$sep${sep}path:/b"
        # An unknown path whose ancestor reads like two joined entries.
        record "path:/a$sep$sep/b/c" 0 1 false "/a$sep$sep/b/c"
        record "path:/n$nl" 200 1 true "/n$nl"
        record "path:/n$nl/sub" 50 1 true "/n$nl/sub"
        # A child whose last component is a newline, directly after a slash.
        record "path:/t" 100 1 true "/t"
        record "path:/t/$nl" 30 1 true "/t/$nl"
    else
        record "path:/p" 100 1 true "/p"
        record "path:/p/q" 0 3 false "/p/q"
    fi
    emit_deduplicated_dry_run_ledger > "$HOME/$case_name-$engine.ledger"
    render_clean_preview_from_ledger
    printf '%s %s TOTAL_KB=%s ITEMS=%s PARTIAL=%s\n' "$engine" "$case_name" \
        "$total_size_cleaned" "$files_cleaned" "$DRY_RUN_TOTAL_PARTIAL"
}
render_case perl mixed
render_case perl covered
# No perl at all: neither the system perl timeout.sh resolved nor a PATH one.
MO_TIMEOUT_PERL_BIN=""
command() {
    if [[ "${1:-}" == "-v" && "${2:-}" == "perl" ]]; then
        return 1
    fi
    builtin command "$@"
}
render_case bash mixed
render_case bash covered
cmp "$HOME/mixed-perl.ledger" "$HOME/mixed-bash.ledger" && echo MIXED_LEDGER_EQUAL
cmp "$HOME/covered-perl.ledger" "$HOME/covered-bash.ledger" && echo COVERED_LEDGER_EQUAL
cmp <(grep -v '^#' "$HOME/mixed-perl.txt") <(grep -v '^#' "$HOME/mixed-bash.txt") && echo MIXED_PREVIEW_EQUAL
grep -c "counted under /p" "$HOME/covered-bash.txt"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    local engine
    for engine in perl bash; do
        # /a + /b + the separator identity + /n + /t; /n/sub and /t/<newline>
        # are covered by their parents, and the unknown separator path has no
        # real ancestor, so it stays partial.
        [[ "$output" == *"$engine mixed TOTAL_KB=600 ITEMS=6 PARTIAL=true"* ]] || return 1
        [[ "$output" == *"$engine covered TOTAL_KB=100 ITEMS=1 PARTIAL=false"* ]] || return 1
    done
    [[ "$output" == *"MIXED_LEDGER_EQUAL"* ]] || return 1
    [[ "$output" == *"COVERED_LEDGER_EQUAL"* ]] || return 1
    [[ "$output" == *"MIXED_PREVIEW_EQUAL"* ]] || return 1
}

@test "dry-run ledger runs the system perl, not a broken PATH shim (#2149)" {
    # A plenv shim with no version selected: it never runs anything.
    mole_test_fake_command perl 'echo "plenv: perl: command not found" >&2; exit 127'

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
# Resolve the perl backend again with the shim first in PATH, as a fresh run does.
unset MO_TIMEOUT_INITIALIZED MO_TIMEOUT_BIN MO_TIMEOUT_PERL_BIN
source "$PROJECT_ROOT/bin/clean.sh"

DRY_RUN=true
CLEAN_PREVIEW_FINAL_FILE="$HOME/perl-shim-preview.txt"
prepare_clean_preview_file
printf '%s\0%s\0%s\0%s\0%s\0%s\0' "path:/p" 100 1 true "Section" "/p" \
    >> "$CLEAN_PREVIEW_LEDGER_FILE"
render_clean_preview_from_ledger
printf 'TOTAL_KB=%s ITEMS=%s\n' "$total_size_cleaned" "$files_cleaned"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"TOTAL_KB=100 ITEMS=1"* ]]
}

@test "dry-run preview propagates live-cache and SQLite safety timeouts" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

DRY_RUN=true
MOLE_CURRENT_COMMAND=clean
CLEAN_PREVIEW_LEDGER_FILE=""
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
holds_compiled_model_cache() { return 1; }
register_dry_run_cleanup_target() { printf 'UNEXPECTED_REGISTER:%s\n' "$1"; }
append_dry_run_cleanup_target() { printf 'UNEXPECTED_APPEND:%s\n' "$1"; }
_mole_should_refuse_live_user_cache_path() {
    printf 'PROBE:live-cache:%s\n' "$probe_mode"
    [[ "$probe_mode" == "live-cache" && "$1" == "$HOME/live-cache.db" ]] && return 124
    return 1
}
_mole_is_sqlite_database_path() {
    [[ "$probe_mode" == "sqlite" ]]
}
_mole_sqlite_database_in_use() {
    printf 'PROBE:sqlite:%s\n' "$probe_mode"
    [[ "$1" == "$HOME/sqlite.db" ]] && return 124
    return 1
}

for probe_mode in live-cache sqlite; do
    candidate="$HOME/$probe_mode.db"
    touch "$candidate"
    MOLE_CLEAN_CANCEL_STATUS=0
    rc=0
    record_dry_run_cleanup_target "$candidate" 1 1 true || rc=$?
    printf 'RESULT:%s:rc=%s:cancel=%s\n' \
        "$probe_mode" "$rc" "$MOLE_CLEAN_CANCEL_STATUS"

    later_candidate="$HOME/$probe_mode-later.db"
    touch "$later_candidate"
    later_rc=0
    record_dry_run_cleanup_target "$later_candidate" 1 1 true || later_rc=$?
    printf 'LATER:%s:rc=%s:cancel=%s\n' \
        "$probe_mode" "$later_rc" "$MOLE_CLEAN_CANCEL_STATUS"
done
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"PROBE:live-cache:live-cache"* ]] || return 1
    [[ "$output" == *"PROBE:sqlite:sqlite"* ]] || return 1
    [[ "$output" == *"RESULT:live-cache:rc=124:cancel=124"* ]] || return 1
    [[ "$output" == *"RESULT:sqlite:rc=124:cancel=124"* ]] || return 1
    [[ "$output" == *"LATER:live-cache:rc=124:cancel=124"* ]] || return 1
    [[ "$output" == *"LATER:sqlite:rc=124:cancel=124"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_"* ]]
}

@test "mo clean --dry-run never previews a live SQLite database family (#1390)" {
    local test_home
    test_home="$(mktemp -d "${BATS_TEST_TMPDIR}/clean-1390-home.XXXXXX")"
    mkdir -p "$test_home/.config/mole" \
        "$test_home/Library/Caches/com.autodesk.AcCoreConsole" \
        "$test_home/toolchain-bin"

    local db="$test_home/Library/Caches/com.autodesk.AcCoreConsole/Cache.db"
    printf 'cache-db' > "$db"
    printf 'wal' > "$db-wal"
    printf 'shm' > "$db-shm"

    cat > "$test_home/toolchain-bin/lsof" << 'MOCK'
#!/bin/bash
# Shim: pretend every SQLite family member is held open by a process.
case " $* " in
    *" -p 1 "*) printf 'p1\nu0\n'; exit 0 ;;
    *) printf 'n%s\n' "$HOME/Library/Caches/com.autodesk.AcCoreConsole/Cache.db"; exit 0 ;;
esac
MOCK
    chmod +x "$test_home/toolchain-bin/lsof"

    # Dry-run must not list the family even though the sweep reaches it: a
    # live WAL-mode database stays put, and the preview must agree with the
    # real run so the promised totals are the ones actually reclaimable.
    # Real-run preservation is pinned at the deletion boundary by
    # validate_path_for_deletion (tests/core_safe_functions.bats).
    set_mock_host_toolchains
    run env HOME="$test_home" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=1 \
        PATH="$test_home/toolchain-bin:$MOCK_TOOLCHAIN_BIN:$PATH" "$PROJECT_ROOT/mole" clean --dry-run
    [ "$status" -eq 0 ] || return 1
    [[ "$(grep -cF "Cache.db" "$test_home/.config/mole/clean-list.txt")" -eq 0 ]] || return 1
    [[ -f "$db" && -f "$db-wal" && -f "$db-shm" ]] || return 1
}

@test "mo clean honors whitelist entries" {
    mkdir -p "$HOME/Library/Caches/WhitelistedApp"
    echo "keep me" > "$HOME/Library/Caches/WhitelistedApp/data.tmp"

    cat > "$HOME/.config/mole/whitelist" << EOF
$HOME/Library/Caches/WhitelistedApp*
EOF

    run env HOME="$HOME" MOLE_TEST_MODE=1 "$PROJECT_ROOT/mole" clean --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"Protected"* ]] || return 1
    [ -f "$HOME/Library/Caches/WhitelistedApp/data.tmp" ]
}

@test "mo clean honors whitelist entries with $HOME literal" {
    mkdir -p "$HOME/Library/Caches/WhitelistedApp"
    echo "keep me" > "$HOME/Library/Caches/WhitelistedApp/data.tmp"

    cat > "$HOME/.config/mole/whitelist" << 'EOF'
$HOME/Library/Caches/WhitelistedApp*
EOF

    run env HOME="$HOME" MOLE_TEST_MODE=1 "$PROJECT_ROOT/mole" clean --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"Protected"* ]] || return 1
    [ -f "$HOME/Library/Caches/WhitelistedApp/data.tmp" ]
}

@test "mo clean protects Maven repository by default" {
    mkdir -p "$HOME/.m2/repository/org/example"
    echo "dependency" > "$HOME/.m2/repository/org/example/lib.jar"

    # A custom whitelist file replaces DEFAULT_WHITELIST_PATTERNS wholesale, so
    # the old default row stopped protecting Maven for exactly the users most
    # likely to have one. The repository is the store Maven resolves from, so
    # the delete path is gone instead: there is nothing left to whitelist.
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$HOME/.cache/unrelated-entry/*" > "$HOME/.config/mole/whitelist"

    run env HOME="$HOME" MOLE_TEST_MODE=1 "$PROJECT_ROOT/mole" clean --dry-run
    [ "$status" -eq 0 ] || return 1
    [ -f "$HOME/.m2/repository/org/example/lib.jar" ] || return 1

    # Assert the behaviour, not the source text: the old delete path built the
    # path into a variable one line above the safe_clean call, so a grep for
    # the literal beside the sink name passed while the bug was live.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mole_cleanup_targets_exist() { return 1; }
safe_clean() { printf 'TARGET=%s\n' "$*"; }
clean_dev_jvm
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *".m2"* ]] || {
        echo "$output"
        return 1
    }
}

@test "DS_STORE_SENTINEL in whitelist protects .DS_Store files" {
    mkdir -p "$HOME/Documents"
    touch "$HOME/Documents/.DS_Store"

    # Format 2: DS_STORE and FINDER_METADATA are independently optional.
    cat > "$HOME/.config/mole/whitelist" << EOF
# mole_whitelist_format=2
FINDER_METADATA
DS_STORE
EOF

    # Two halves of the real mechanism: load_whitelist must surface the sentinel so
    # bin/clean.sh's scan can see it, and clean_finder_metadata must bail once that
    # scan has flipped the flag. The previous version called is_whitelisted, which
    # answers "is this exact pattern already in the whitelist" for the management UI
    # and never matches a file path, so it asserted nothing.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
load_whitelist
ds_store_loaded=false
metadata_loaded=false
if [[ ${#WHITELIST_PATTERNS[@]} -gt 0 ]]; then
    for entry in "${WHITELIST_PATTERNS[@]}"; do
        [[ "$entry" == "$DS_STORE_SENTINEL" ]] && ds_store_loaded=true
        [[ "$entry" == "$FINDER_METADATA_SENTINEL" ]] && metadata_loaded=true
    done
fi
echo "ds_store_loaded=$ds_store_loaded metadata_loaded=$metadata_loaded"

PROTECT_DS_STORE=true
PROTECT_FINDER_METADATA=true
clean_ds_store_tree() { echo "CLEANED:$1"; }
clean_finder_metadata
echo "done"
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"ds_store_loaded=true"* ]] || return 1
    [[ "$output" == *"metadata_loaded=true"* ]] || return 1
    [[ "$output" != *"CLEANED:"* ]] || return 1
    [[ "$output" == *"done"* ]] || return 1
    [ -f "$HOME/Documents/.DS_Store" ]
}

@test "custom pre-split whitelist still protects both .DS_Store and metadata via migration (#1396, #2214)" {
    mkdir -p "$HOME/Documents" "$HOME/.config/mole"
    touch "$HOME/Documents/.DS_Store"
    # Pre-split user file: custom path only, no sentinel and no format header.
    printf '%s\n' "$HOME/.cache/custom-keep/*" > "$HOME/.config/mole/whitelist"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"

# Mirror bin/clean.sh: shared loader applies pre-split migration and safety.
load_mole_whitelist "$HOME"

PROTECT_FINDER_METADATA=false
PROTECT_DS_STORE=false
for entry in "${WHITELIST_PATTERNS[@]}"; do
    [[ "$entry" == "$FINDER_METADATA_SENTINEL" ]] && PROTECT_FINDER_METADATA=true
    [[ "$entry" == "$DS_STORE_SENTINEL" ]] && PROTECT_DS_STORE=true
done
echo "protect_metadata=$PROTECT_FINDER_METADATA protect_ds=$PROTECT_DS_STORE"

clean_ds_store_tree() { echo "CLEANED:$1"; }
clean_finder_metadata
echo "done"
SCRIPT

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"protect_metadata=true"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"protect_ds=true"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"CLEANED:"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"done"* ]] || return 1
    [ -f "$HOME/Documents/.DS_Store" ]
}

@test "post-split whitelist without DS_STORE cleans .DS_Store but keeps metadata protection" {
    mkdir -p "$HOME/Documents" "$HOME/.config/mole"
    touch "$HOME/Documents/.DS_Store"
    cat > "$HOME/.config/mole/whitelist" << EOF
# mole_whitelist_format=2
FINDER_METADATA
$HOME/.cache/custom-keep/*
EOF

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
load_mole_whitelist "$HOME"

PROTECT_FINDER_METADATA=false
PROTECT_DS_STORE=false
for entry in "${WHITELIST_PATTERNS[@]}"; do
    [[ "$entry" == "$FINDER_METADATA_SENTINEL" ]] && PROTECT_FINDER_METADATA=true
    [[ "$entry" == "$DS_STORE_SENTINEL" ]] && PROTECT_DS_STORE=true
done
echo "protect_metadata=$PROTECT_FINDER_METADATA protect_ds=$PROTECT_DS_STORE"

clean_ds_store_tree() { echo "CLEANED:$1"; }
clean_finder_metadata
echo "done"
SCRIPT

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"protect_metadata=true"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"protect_ds=false"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CLEANED:"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"done"* ]] || return 1
}

@test "_clean_recent_items removes shared file lists" {
    local shared_dir="$HOME/Library/Application Support/com.apple.sharedfilelist"
    mkdir -p "$shared_dir"
    touch "$shared_dir/com.apple.LSSharedFileList.RecentApplications.sfl2"
    touch "$shared_dir/com.apple.LSSharedFileList.RecentDocuments.sfl2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() {
    echo "safe_clean $1"
}
_clean_recent_items
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Recent"* ]]
}

@test "_clean_recent_items handles missing shared directory" {
    rm -rf "$HOME/Library/Application Support/com.apple.sharedfilelist"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() {
    echo "safe_clean $1"
}
_clean_recent_items
EOF

    [ "$status" -eq 0 ]
}

@test "_clean_mail_downloads skips cleanup when size below threshold" {
    mkdir -p "$HOME/Library/Mail Downloads"
    echo "test" > "$HOME/Library/Mail Downloads/small.txt"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
_clean_mail_downloads
EOF

    [ "$status" -eq 0 ]
    [ -f "$HOME/Library/Mail Downloads/small.txt" ]
}

@test "_clean_mail_downloads removes old attachments" {
    # One opening's folder with Mail's untouched copy inside, a month old.
    mkdir -p "$HOME/Library/Mail Downloads/OPENING"
    touch "$HOME/Library/Mail Downloads/OPENING/old.pdf"
    touch -t 202301010000 "$HOME/Library/Mail Downloads/OPENING/old.pdf"
    touch -t 202301010000 "$HOME/Library/Mail Downloads/OPENING"

    # The cleanup threshold uses allocated blocks; a sparse file stays below it.
    dd if=/dev/zero of="$HOME/Library/Mail Downloads/dummy.dat" bs=1024 count=6000 2> /dev/null

    [ -f "$HOME/Library/Mail Downloads/OPENING/old.pdf" ]

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
pgrep() { return 1; }
_clean_mail_downloads
EOF

    [ "$status" -eq 0 ]
    [ ! -f "$HOME/Library/Mail Downloads/OPENING/old.pdf" ]
}

@test "_clean_mail_downloads uses dry-run wording and keeps attachments" {
    # One opening's folder with Mail's untouched copy inside, a month old.
    mkdir -p "$HOME/Library/Mail Downloads/OPENING"
    touch "$HOME/Library/Mail Downloads/OPENING/old.pdf"
    touch -t 202301010000 "$HOME/Library/Mail Downloads/OPENING/old.pdf"
    touch -t 202301010000 "$HOME/Library/Mail Downloads/OPENING"

    # The cleanup threshold uses allocated blocks; a sparse file stays below it.
    dd if=/dev/zero of="$HOME/Library/Mail Downloads/dummy.dat" bs=1024 count=6000 2> /dev/null

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
pgrep() { return 1; }
_clean_mail_downloads
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Would clean 1 mail attachments"* ]] || return 1
    [[ "$output" != *"Cleaned 1 mail attachments"* ]] || return 1
    [ -f "$HOME/Library/Mail Downloads/OPENING/old.pdf" ]
}

@test "clean_time_machine_failed_backups detects running backup correctly" {
    if ! command -v tmutil > /dev/null 2>&1; then
        skip "tmutil not available"
    fi

    local mock_bin="$HOME/bin"
    mkdir -p "$mock_bin"

    cat > "$mock_bin/tmutil" << 'MOCK_TMUTIL'
#!/bin/bash
if [[ "$1" == "status" ]]; then
    cat << 'TMUTIL_OUTPUT'
Backup session status:
{
    ClientID = "com.apple.backupd";
    Running = 0;
}
TMUTIL_OUTPUT
elif [[ "$1" == "destinationinfo" ]]; then
    cat << 'DEST_OUTPUT'
====================================================
Name          : TestBackup
Kind          : Local
Mount Point   : /Volumes/TestBackup
ID            : 12345678-1234-1234-1234-123456789012
====================================================
DEST_OUTPUT
fi
MOCK_TMUTIL
    chmod +x "$mock_bin/tmutil"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$mock_bin:$PATH" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/system.sh"

defaults() { echo "1"; }


clean_time_machine_failed_backups
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"Time Machine cleanup · skipped (backup in progress)"* ]]
}

@test "clean_time_machine_failed_backups skips when backup is actually running" {
    if ! command -v tmutil > /dev/null 2>&1; then
        skip "tmutil not available"
    fi

    local mock_bin="$HOME/bin"
    mkdir -p "$mock_bin"

    cat > "$mock_bin/tmutil" << 'MOCK_TMUTIL'
#!/bin/bash
if [[ "$1" == "status" ]]; then
    cat << 'TMUTIL_OUTPUT'
Backup session status:
{
    ClientID = "com.apple.backupd";
    Running = 1;
}
TMUTIL_OUTPUT
elif [[ "$1" == "destinationinfo" ]]; then
    cat << 'DEST_OUTPUT'
====================================================
Name          : TestBackup
Kind          : Local
Mount Point   : /Volumes/TestBackup
ID            : 12345678-1234-1234-1234-123456789012
====================================================
DEST_OUTPUT
fi
MOCK_TMUTIL
    chmod +x "$mock_bin/tmutil"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$mock_bin:$PATH" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/system.sh"

defaults() { echo "1"; }


clean_time_machine_failed_backups
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Time Machine cleanup · skipped (backup in progress)"* ]]
}

@test "safe_clean names the item it is cleaning and its position on a TTY" {
    if ! /usr/bin/script -q /dev/null /usr/bin/true < /dev/null > /dev/null 2>&1; then
        skip "script cannot allocate a TTY in this environment"
    fi

    local base="$HOME/safe_clean_progress"
    mkdir -p "$base/alpha" "$base/beta" "$base/gamma" "$base/huge" "$base/slow" "$base/solo"
    printf 'x' > "$base/alpha/data"
    printf 'x' > "$base/beta/data"
    printf 'x' > "$base/gamma/data"
    /bin/dd if=/dev/zero of="$base/huge/data" bs=1024 count=2048 2> /dev/null
    printf 'x' > "$base/slow/data"
    printf 'x' > "$base/solo/data"
    local esc_dir="$base/esc"$'\033'"[31m"
    mkdir -p "$esc_dir"
    printf 'x' > "$esc_dir/data"
    local long_dir="$base/com.example.averyveryverylongvendor.ShipIt"
    mkdir -p "$long_dir"
    printf 'x' > "$long_dir/data"
    local unicode_dir="$base/Meeting recording 2026-11-21 - release highlights 🎬🚀-preview.mov"
    local ellipsis_dir="$base/Meeting …🎬🚀-preview.mkv"
    mkdir -p "$unicode_dir" "$ellipsis_dir"
    printf 'x\n' > "$unicode_dir/data"
    printf 'x\n' > "$ellipsis_dir/data"
    local messages="$HOME/safe_clean_progress.log"
    : > "$messages"

    # shellcheck disable=SC2016  # inner bash expands these from its environment
    env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BASE="$base" MESSAGES="$messages" ESC_DIR="$esc_dir" \
        LONG_DIR="$long_dir" UNICODE_DIR="$unicode_dir" ELLIPSIS_DIR="$ellipsis_dir" COLUMNS=60 \
        MOLE_TEST_MODE=1 TERM=xterm-256color \
        /usr/bin/script -q /dev/null /bin/bash --noprofile --norc -c '
            source "$PROJECT_ROOT/lib/core/common.sh"
            source "$PROJECT_ROOT/bin/clean.sh"
            [[ "$(tput cols)" == 60 ]] || exit 1
            DRY_RUN=false
            start_section_spinner() {
                format_spinner_message "$1" >> "$MESSAGES"
                printf "\n" >> "$MESSAGES"
            }
            stop_section_spinner() { :; }
            stop_inline_spinner() { :; }
            is_path_whitelisted() { return 1; }
            eval "_orig_$(declare -f get_cleanup_path_size_kb)"
            get_cleanup_path_size_kb() {
                if [[ "$1" == */slow ]]; then
                    return 124
                fi
                _orig_get_cleanup_path_size_kb "$@"
            }
            safe_remove() { /bin/rm -rf "$1"; return 0; } # SAFE: test fixture
            safe_clean "$BASE/alpha" "$BASE/beta" "$BASE/gamma" "$BASE/huge" "$BASE/slow" "Test cache"
            safe_clean "$BASE/solo/" "Solo cache"
            safe_clean "$ESC_DIR" "Esc cache"
            safe_clean "$LONG_DIR" "Long cache"
            safe_clean "$UNICODE_DIR" "Long cache"
            safe_clean "$ELLIPSIS_DIR" "Long cache"
        ' < /dev/null > /dev/null 2>&1

    # No redundant bare "Cleaning..." frame before the named first item.
    ! grep -qxF "Cleaning..." "$messages" || { cat "$messages"; return 1; }
    # The 2MB item and the timed-out-sizing item are each named with position
    # even though the previous update came less than a second earlier.
    grep -qxF "Cleaning Test cache 4/5 · huge" "$messages" || { cat "$messages"; return 1; }
    grep -qxF "Cleaning Test cache 5/5 · slow" "$messages" || { cat "$messages"; return 1; }
    # Small batches (<=3) also name the active item and strip trailing slashes.
    grep -qxF "Cleaning Solo cache 1/1 · solo" "$messages" || { cat "$messages"; return 1; }
    # A control byte in a name on disk never reaches the terminal raw.
    grep -qxF "Cleaning Esc cache 1/1 · esc?[31m" "$messages" || { cat -v "$messages"; return 1; }
    ! grep -q $'\033' "$messages" || { cat -v "$messages"; return 1; }
    # No label ends in "...", which after a name reads as a cut name.
    ! grep -q '\.\.\.$' "$messages" || { cat "$messages"; return 1; }
    # A name too long for 60 columns keeps its head and distinguishing tail.
    grep -qxF "Cleaning Long cache 1/1 · com.exam…ongvendor.ShipIt" "$messages" || { cat "$messages"; return 1; }
    # The real formatter preserves both suffixes, including for a literal ellipsis in the filename.
    grep -qE "^Cleaning Long cache 1/1 · .*….*-preview[.]mov$" "$messages" || { cat "$messages"; return 1; }
    grep -qE "^Cleaning Long cache 1/1 · .*….*-preview[.]mkv$" "$messages" || { cat "$messages"; return 1; }
    [[ ! -e "$base/huge" && ! -e "$base/slow" && ! -e "$base/solo" ]] || return 1
    rm -rf "$base" "$messages"
}

@test "start_section recycles an idle section header in place on a TTY" {
    if ! /usr/bin/script -q /dev/null /usr/bin/true < /dev/null > /dev/null 2>&1; then
        skip "script cannot allocate a TTY in this environment"
    fi

    raw="$HOME/section-recycle.raw"
    # shellcheck disable=SC2016  # inner bash expands these from its environment
    env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TEST_NO_AUTH=1 TERM=xterm-256color \
        /usr/bin/script -q "$raw" /bin/bash --noprofile --norc -c '
            source "$PROJECT_ROOT/bin/clean.sh"
            start_section "Idle Alpha"
            end_section
            start_section "Active Beta"
            note_activity
            echo "  row output"
            end_section
        ' < /dev/null > /dev/null 2>&1

    raw_content="$(cat "$raw")"
    # Idle header painted, then the next header overwrites its line in place.
    [[ "$raw_content" == *"Idle Alpha"* ]] || return 1
    [[ "$raw_content" == *$'\033[1A\r\033[2K'*"Active Beta"* ]] || return 1
    # TTY path must not fall back to the piped-output placeholder row.
    [[ "$raw_content" != *"Nothing to clean"* ]] || return 1
}

@test "log_success rows mark section activity so headers keep their blank separator" {
    if ! /usr/bin/script -q /dev/null /usr/bin/true < /dev/null > /dev/null 2>&1; then
        skip "script cannot allocate a TTY in this environment"
    fi

    raw="$HOME/section-log-activity.raw"
    # shellcheck disable=SC2016  # inner bash expands these from its environment
    env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TEST_NO_AUTH=1 TERM=xterm-256color \
        /usr/bin/script -q "$raw" /bin/bash --noprofile --norc -c '
            source "$PROJECT_ROOT/bin/clean.sh"
            start_section "System"
            log_success "System crash reports"
            end_section
            start_section "User essentials"
            note_activity
            end_section
        ' < /dev/null > /dev/null 2>&1

    raw_content="$(cat "$raw")"
    # The log_success row counts as activity: the section is not idle, so the
    # next header must not recycle (and eat) the row line.
    [[ "$raw_content" == *"System crash reports"* ]] || return 1
    [[ "$raw_content" != *$'\033[1A'* ]] || return 1
    [[ "$raw_content" != *"Nothing to clean"* ]] || return 1
}

@test "sections whose rows come only from log_success are not marked idle in pipes" {
    # shellcheck disable=SC2016  # inner bash expands these from its environment
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc -c '
            source "$PROJECT_ROOT/bin/clean.sh"
            start_section "System"
            log_success "System crash reports"
            end_section
        '
    [ "$status" -eq 0 ]
    [[ "$output" == *"System crash reports"* ]] || return 1
    [[ "$output" != *"Nothing to clean"* ]] || return 1
}

@test "safe_clean skips caches that hold a compiled model cache" {
    export_file="$HOME/e5rt-list.txt"
    # shellcheck disable=SC2016  # inner bash expands these from its environment
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc -c '
            source "$PROJECT_ROOT/bin/clean.sh"
            DRY_RUN=true
            # Set after sourcing: clean.sh assigns EXPORT_LIST_FILE at load time.
            EXPORT_LIST_FILE="$HOME/e5rt-list.txt"
            : > "$EXPORT_LIST_FILE"
            _mole_user_cache_owner_process_state() { return 1; }
            e5rt_cache="$HOME/Library/Caches/com.example.ocr/com.apple.e5rt.e5bundlecache"
            mkdir -p "$e5rt_cache" "$HOME/Library/Caches/com.example.plain"
            # Both need real bytes: zero-sized entries never reach the export list.
            dd if=/dev/zero of="$e5rt_cache/model.e5" bs=1024 count=200 2> /dev/null
            dd if=/dev/zero of="$HOME/Library/Caches/com.example.plain/junk" bs=1024 count=300 2> /dev/null
            safe_clean "$HOME"/Library/Caches/* "User app cache"
        '
    [ "$status" -eq 0 ] || return 1
    list_content="$(cat "$export_file")"
    [[ "$list_content" == *"com.example.plain"* ]] || return 1
    [[ "$list_content" != *"com.example.ocr"* ]] || return 1
}

@test "active clean sections rely on the final total" {
    # shellcheck disable=SC2016  # inner bash expands these from its environment
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc -c '
            source "$PROJECT_ROOT/bin/clean.sh"
            start_section "First"
            total_size_cleaned=$((total_size_cleaned + 3000))
            note_activity
            end_section
            start_section "Second"
            total_size_cleaned=$((total_size_cleaned + 2000))
            note_activity
            end_section
        '
    [[ "$status" -eq 0 ]] || return 1
    [[ "$output" == *"First"*"Second"* ]] || return 1
    [[ "$output" != *"Category total"* ]] || return 1
}

@test "active cleanup families are deduplicated for the final summary" {
    # shellcheck disable=SC2016  # inner bash expands these from its environment
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc -c '
            source "$PROJECT_ROOT/bin/clean.sh"
            defer_cleanup_family "Xcode"
            defer_cleanup_family "Simulator"
            defer_cleanup_family "Xcode"
            defer_cleanup_family "Codex"
            format_deferred_cleanup_families
        '
    [[ "$status" -eq 0 ]] || return 1
    [[ "$output" == "Xcode, Simulator, Codex" ]]
}

@test "report-only clean sections omit the category total" {
    # shellcheck disable=SC2016  # inner bash expands these from its environment
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc -c '
            source "$PROJECT_ROOT/bin/clean.sh"
            start_section "Large files"
            log_success "iOS backups"
            end_section
        '
    [[ "$status" -eq 0 ]] || return 1
    [[ "$output" == *"iOS backups"* ]] || return 1
    # A hint row is activity but reclaims nothing: a "0B" footer under a row
    # quoting a huge directory reads as a bug, so there must be no footer.
    [[ "$output" != *"Category total"* ]] || return 1
}

@test "log rows do not trigger purge's export-only note_activity override" {
    export_file="$HOME/purge-log-activity.txt"
    # shellcheck disable=SC2016  # inner bash expands these from its environment
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" EXPORT_LIST_FILE="$export_file" \
        MOLE_SKIP_MAIN=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc -c '
            source "$PROJECT_ROOT/bin/purge.sh"
            start_section "Project artifacts"
            log_success "Project cache"
            end_section
            [[ ! -s "$EXPORT_LIST_FILE" ]] || return 1
        '
    [ "$status" -eq 0 ]
    [[ "$output" == *"Project cache"* ]] || return 1
}

@test "root preview staging is published through the invoking-user boundary" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

calls="$HOME/preview-user-boundary.calls"
CLEAN_PREVIEW_STAGING_FILE="$HOME/root-owned-preview.stage"
CLEAN_PREVIEW_FINAL_FILE="$HOME/user-config/clean-list.txt"
EXPORT_LIST_FILE="$CLEAN_PREVIEW_STAGING_FILE"
SUDO_USER="preview-user"
printf 'preview content\n' > "$CLEAN_PREVIEW_STAGING_FILE"

run_clean_preview_as_invoking_user() {
    printf '%s\n' "$*" >> "$calls"
    "$@"
}

publish_clean_preview_file
[[ "$EXPORT_LIST_FILE" == "$CLEAN_PREVIEW_FINAL_FILE" ]] || exit 1
[[ "$(cat "$CLEAN_PREVIEW_FINAL_FILE")" == "preview content" ]] || exit 1
grep -q '^/bin/mkdir -p ' "$calls"
grep -q '^/usr/bin/tee ' "$calls"
EOF

    [ "$status" -eq 0 ]
}

@test "end_section keeps the Nothing-to-clean fallback for piped output" {
    # shellcheck disable=SC2016  # inner bash expands these from its environment
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc -c '
            source "$PROJECT_ROOT/bin/clean.sh"
            start_section "Idle Alpha"
            end_section
        '
    [ "$status" -eq 0 ]
    [[ "$output" == *"Idle Alpha"* ]] || return 1
    [[ "$output" == *"Nothing to clean"* ]] || return 1
    [[ "$output" != *"Category total"* ]] || return 1
}

@test "cleanup libs share one engine-absent shim instead of forking their own" {
    # bin/clean.sh owns the deferred-family ledger and is the only production
    # entry point that sources lib/clean/*, so a cleanup lib reaches it through
    # a `declare -f` probe. Three byte-identical copies of that probe grew in
    # dev.sh, user.sh, and app_caches.sh before it was hoisted into
    # mole_defer_cleanup_family. Pin the shape so a fourth cannot appear: a
    # forked copy drifts silently, and this one sits on the path that decides
    # whether a running app's cache is left alone.
    local shim_definitions
    shim_definitions=$(command grep -rn 'declare -f defer_cleanup_family' "$PROJECT_ROOT/lib" | wc -l | tr -d ' ')
    [ "$shim_definitions" -eq 1 ] || {
        echo "expected exactly one defer shim in lib/, found $shim_definitions:"
        command grep -rn 'declare -f defer_cleanup_family' "$PROJECT_ROOT/lib"
        return 1
    }
    command grep -rn 'declare -f defer_cleanup_family' "$PROJECT_ROOT/lib" | command grep -q 'lib/core/base.sh' || {
        echo "the defer shim moved out of lib/core/base.sh"
        return 1
    }
}

@test "engine-absent cleanup fallbacks stay at their audited count" {
    # Each `declare -f safe_clean_guarded` branch is a second, degraded copy of
    # the delete guard: production always has bin/clean.sh loaded and never runs
    # them, while standalone Bats cases always do. That split is tolerated for
    # the ten audited sites and must not grow, because every new one is another
    # place the guarded and unguarded verdicts can disagree without a user ever
    # exercising the branch that was reviewed.
    #
    # Adding cleanup code? Call safe_clean_guarded directly and let the test
    # provide it, rather than hand-rolling an eleventh fallback. Lowering this
    # baseline after removing one is expected; raising it needs a stated reason.
    local fallbacks
    fallbacks=$(command grep -rn 'declare -f safe_clean_guarded' "$PROJECT_ROOT/lib" | wc -l | tr -d ' ')
    [ "$fallbacks" -eq 10 ] || {
        echo "engine-absent fallback count is $fallbacks, audited baseline is 10:"
        command grep -rn 'declare -f safe_clean_guarded' "$PROJECT_ROOT/lib"
        return 1
    }
}

@test "mole_clean_process_guard denies on an unknown process state" {
    # Every cleanup delete guard now funnels its process question through this
    # one translator, so its tri-state contract is the single place a slip
    # would turn "Mole could not tell" into "safe to delete" across the whole
    # clean command. Pin all three states, including that 2 denies.
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

running() { return 0; }
not_running() { return 1; }
unknown() { return 2; }

_MOLE_CLEAN_GUARD_REASON=""
mole_clean_process_guard not_running "App started" || exit 1
[[ -z "$_MOLE_CLEAN_GUARD_REASON" ]] || exit 1

rc=0
mole_clean_process_guard running "App started" || rc=$?
[[ $rc -eq 1 ]] || exit 1
[[ "$_MOLE_CLEAN_GUARD_REASON" == "App started" ]] || exit 1

rc=0
mole_clean_process_guard unknown "App started" || rc=$?
[[ $rc -eq 1 ]] || exit 1
[[ "$_MOLE_CLEAN_GUARD_REASON" == "process state unknown" ]] || exit 1

rc=0
mole_clean_process_guard unknown "Updater started" "updater state unknown" || rc=$?
[[ $rc -eq 1 ]] || exit 1
[[ "$_MOLE_CLEAN_GUARD_REASON" == "updater state unknown" ]] || exit 1
EOF
    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "cleanup delete guards do not re-implement the process-state translation" {
    # Nine guards open-coded the same six lines. The failure mode is not
    # duplication, it is that one transcription slip folds state 2 into "not
    # running" and deletes a live app's files, while the other eight copies
    # still read correctly in review.
    local open_coded
    open_coded=$(
        command awk '
            /^[A-Za-z_][A-Za-z0-9_]*\(\)/ { fn = $0; sub(/\(\).*/, "", fn) }
            fn ~ /_delete_guard_allows$/ && /\|\| process_state=\$\?/ { print FILENAME ":" FNR " " fn }
        ' "$PROJECT_ROOT"/lib/clean/*.sh
    )
    [ -z "$open_coded" ] || {
        echo "these guards translate the process state themselves instead of calling mole_clean_process_guard:"
        echo "$open_coded"
        return 1
    }

    # The same fold without a named guard: `pgrep -x App && running=true` or
    # `if pgrep ...; then skip; fi` reads a pgrep error (exit 2/3, or no pgrep
    # at all) as "not running" and cleans a live app's caches. A raw pgrep in
    # cleanup code must capture its own status, either `|| rc=$?` or an
    # `else` whose first line is `rc=$?`; anything else goes through
    # mole_pgrep_any and mole_clean_process_guard.
    local raw_pgrep
    raw_pgrep=$(
        command awk '
            FNR == 1 { cont = 0; in_if = 0; want_capture = 0 }
            /^[ \t]*#/ { next }
            cont {
                buf = buf " " $0
                if ($0 ~ /\\[ \t]*$/) next
                cont = 0
                if (buf !~ /\|\|[ \t]*[A-Za-z_][A-Za-z0-9_]*=\$\?/) print FILENAME ":" start ": " first
                next
            }
            want_capture {
                want_capture = 0
                if ($0 !~ /^[ \t]*[A-Za-z_][A-Za-z0-9_]*=\$\?/) print FILENAME ":" start ": " first
                next
            }
            in_if {
                if ($0 ~ /^[ \t]*if[ \t]/) depth++
                else if ($0 ~ /^[ \t]*fi([ \t;]|$)/) {
                    depth--
                    if (depth == 0) { in_if = 0; print FILENAME ":" start ": " first }
                } else if (depth == 1 && $0 ~ /^[ \t]*elif[ \t]/) { in_if = 0; print FILENAME ":" start ": " first }
                else if (depth == 1 && $0 ~ /^[ \t]*else[ \t]*$/) { in_if = 0; want_capture = 1 }
                next
            }
            {
                line = $0
                gsub(/command -v pgrep/, "", line)
                if (line !~ /(^|[^A-Za-z0-9_])pgrep[ \t]/) next
                seen++
                start = FNR
                first = $0
                if (line ~ /\\[ \t]*$/) { cont = 1; buf = line; next }
                if (line ~ /\|\|[ \t]*[A-Za-z_][A-Za-z0-9_]*=\$\?/) next
                if (line ~ /^[ \t]*if[ \t]+pgrep[ \t].*;[ \t]*then[ \t]*$/) { in_if = 1; depth = 1; next }
                print FILENAME ":" FNR ": " $0
            }
            END { print "RAW_PGREP_SITES=" seen + 0 }
        ' "$PROJECT_ROOT"/lib/clean/*.sh "$PROJECT_ROOT"/lib/optimize/*.sh
    )
    local raw_sites
    raw_sites=$(printf '%s\n' "$raw_pgrep" | command sed -n 's/^RAW_PGREP_SITES=//p')
    # Zero raw sites means the scan went blind (renamed files, a broken
    # pattern), not that the tree is clean: the status-capturing probes in
    # dev.sh, app_caches.sh, and optimize/tasks.sh must be seen.
    [[ "$raw_sites" =~ ^[0-9]+$ && "$raw_sites" -gt 0 ]] || {
        echo "raw pgrep scan matched no code lines; fix the scan before trusting it"
        return 1
    }
    local folded
    folded=$(printf '%s\n' "$raw_pgrep" | command grep -v '^RAW_PGREP_SITES=' || true)
    [ -z "$folded" ] || {
        echo "these pgrep calls fold a probe error into \"not running\"; use mole_pgrep_any with mole_clean_process_guard:"
        echo "$folded"
        return 1
    }
}

@test "Space skips later privileged cleanup even when credentials become cached" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
fixture=$(mktemp -d "$HOME/sudo-choice.XXXXXX")
export MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$fixture/docs"
export MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$fixture/simulator"
mkdir -p "$MOLE_XCODE_DOCUMENTATION_CACHE_DIR/DeveloperDocumentation.index" "$MOLE_XCODE_DOCUMENTATION_CACHE_DIR/DeveloperDocumentation-old.index" "$MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR/entry"
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
holds_compiled_model_cache() { return 1; }
_xcode_xctest_devices_process_running() { return 1; }
_coresimulator_cache_process_running() { return 1; }
_coresimulator_booted_device_state() { return 1; }
note_activity() { :; }
get_path_size_kb() { echo 1; }
_sim_runtime_size_kb() { echo 1; }
has_sudo_session() { return 1; }
ensure_sudo_session() { echo auth >> "$fixture/privileged"; return 1; }
safe_sudo_remove() { echo remove >> "$fixture/privileged"; }
_mole_bounded_sudo() { echo probe >> "$fixture/privileged"; return 1; }
read_key() { echo SPACE; }
prompt_for_system_clean
# No authorization prompts after the explicit choice.
clean_xcode_documentation_cache
clean_xcode_system_coresimulator_caches
# A credential refreshed elsewhere is not consent for this cleanup.
has_sudo_session() { return 0; }
clean_xcode_documentation_cache
clean_xcode_system_coresimulator_caches
MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 clean_orphaned_system_services
[[ ! -e "$fixture/privileged" ]] || { cat "$fixture/privileged"; exit 1; }
[[ -d "$MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR/entry" ]] || exit 1
# Positive control: allowing system cleanup reaches the same real functions.
SYSTEM_CLEAN=true
has_sudo_session() { return 1; }
clean_xcode_documentation_cache
clean_xcode_system_coresimulator_caches
MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 clean_orphaned_system_services
[[ "$(cat "$fixture/privileged")" == $'auth\nauth\nprobe' ]] || exit 1
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "skipping system cleanup keeps browser removal and simulator sizing unprivileged" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
fixture=$(mktemp -d "$HOME/user-only.XXXXXX")
export MOLE_CHROME_APP_PATHS="$fixture/Google Chrome.app"
versions="$MOLE_CHROME_APP_PATHS/Contents/Frameworks/Google Chrome Framework.framework/Versions"
mkdir -p "$versions/128.0.0.0" "$versions/129.0.0.0"
ln -s 129.0.0.0 "$versions/Current"
touch -t 202401010000 "$versions/128.0.0.0"
touch -t 202402010000 "$versions/129.0.0.0"
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
has_sudo_session() { return 0; }
get_path_size_kb() { echo 1; }
note_activity() { :; }
safe_remove() { echo user >> "$fixture/actions"; }
safe_sudo_remove() { echo privileged >> "$fixture/actions"; }
run_with_timeout() { printf '%s\n' "$*" >> "$fixture/probes"; echo '1 fixture'; }
SYSTEM_CLEAN=false
clean_chrome_old_versions
_sim_runtime_size_kb "$fixture" > /dev/null
[[ "$(cat "$fixture/actions")" == user ]] || exit 1
[[ "$(cat "$fixture/probes")" != *sudo* ]] || exit 1
SYSTEM_CLEAN=true
clean_chrome_old_versions
_sim_runtime_size_kb "$fixture" > /dev/null
[[ "$(cat "$fixture/actions")" == $'user\nprivileged' ]] || exit 1
[[ "$(cat "$fixture/probes")" == *'sudo -n du'* ]] || exit 1
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "mo clean refuses a shell that may not write, and removes nothing" {
    [[ "$(id -u)" != "0" ]] || skip "root ignores directory modes"
    local caches="$HOME/Library/Caches" logs="$HOME/Library/Logs"
    mkdir -p "$caches/com.example.refused" "$logs"
    touch "$caches/com.example.refused/blob"
    chmod 555 "$caches" "$logs"

    run env HOME="$HOME" MOLE_TEST_MODE=1 MO_NO_OPLOG=1 "$PROJECT_ROOT/bin/clean.sh" < /dev/null
    chmod 755 "$caches" "$logs"

    [ "$status" -eq 1 ]
    [[ "$output" == *"writing to ~/Library/Caches was refused (Permission denied)"* ]] || return 1
    [[ "$output" == *"Nothing was removed."* ]] || return 1
    [[ "$output" != *"Cleanup complete"* ]] || return 1
    [ -f "$caches/com.example.refused/blob" ]
}

@test "mo clean carries on when only one checked folder refuses" {
    [[ "$(id -u)" != "0" ]] || skip "root ignores directory modes"
    local caches="$HOME/Library/Caches" logs="$HOME/Library/Logs"
    mkdir -p "$caches" "$logs"
    chmod 555 "$caches"

    run env HOME="$HOME" MOLE_TEST_MODE=1 MO_NO_OPLOG=1 "$PROJECT_ROOT/bin/clean.sh" < /dev/null
    chmod 755 "$caches"

    [ "$status" -eq 0 ]
    [[ "$output" != *"was refused"* ]] || return 1
    [ -z "$(find "$logs" -name '.mole-write-check.*' -print -quit)" ]
}

# $1 is the tool to fail, $2 the error it prints; everything else stays real.
_failing_write_check_tool() {
    local bin_dir="$HOME/write-check-bin"
    mkdir -p "$bin_dir" "$HOME/Library/Caches" "$HOME/Library/Logs"
    rm -f "$bin_dir/mktemp" "$bin_dir/rmdir"
    cat > "$bin_dir/$1" << SH
#!/bin/bash
case "\$*" in
    *.mole-write-check*)
        echo "$1: failed on \$*: $2" >&2
        exit 1
        ;;
esac
exec /bin/$1 "\$@" 2> /dev/null || exec /usr/bin/$1 "\$@"
SH
    chmod +x "$bin_dir/$1"
    printf '%s' "$bin_dir"
}

@test "mo clean still runs on a full disk, where the write check also fails" {
    local bin_dir
    bin_dir=$(_failing_write_check_tool mktemp "No space left on device")

    run env HOME="$HOME" PATH="$bin_dir:$PATH" MOLE_TEST_MODE=1 MO_NO_OPLOG=1 "$PROJECT_ROOT/bin/clean.sh" < /dev/null

    [ "$status" -eq 0 ]
    [[ "$output" != *"was refused"* ]] || return 1
}

@test "mo clean carries on when removing the probe fails for another reason" {
    local bin_dir
    bin_dir=$(_failing_write_check_tool rmdir "No space left on device")

    run env HOME="$HOME" PATH="$bin_dir:$PATH" MOLE_TEST_MODE=1 MO_NO_OPLOG=1 "$PROJECT_ROOT/bin/clean.sh" < /dev/null
    find "$HOME/Library" -maxdepth 2 -name '.mole-write-check.*' -exec /bin/rmdir {} +

    [ "$status" -eq 0 ]
    [[ "$output" != *"was refused"* ]] || return 1
}

@test "mo clean refuses when the system denies removing the probe" {
    local bin_dir
    bin_dir=$(_failing_write_check_tool rmdir "Operation not permitted")

    run env HOME="$HOME" PATH="$bin_dir:$PATH" MOLE_TEST_MODE=1 MO_NO_OPLOG=1 "$PROJECT_ROOT/bin/clean.sh" < /dev/null
    find "$HOME/Library" -maxdepth 2 -name '.mole-write-check.*' -exec /bin/rmdir {} +

    [ "$status" -eq 1 ]
    [[ "$output" == *"was refused (Operation not permitted)"* ]] || return 1
}

@test "the write check ignores stderr noise from a healthy mktemp and refusal words in a path" {
    run env HOME="$HOME" MallocStackLogging=1 MOLE_TEST_MODE=1 MO_NO_OPLOG=1 "$PROJECT_ROOT/bin/clean.sh" < /dev/null
    [ "$status" -eq 0 ]
    [[ "$output" != *"was refused"* ]] || return 1

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
_clean_write_refusal "mktemp: mkdtemp failed on /Permission denied/x: No space left on device" && exit 7
_clean_write_refusal "rmdir: /x: Read-only file system"
EOF
    [ "$status" -eq 0 ]
    [ "$output" = "Read-only file system" ]
}

@test "mo clean --external refuses a volume the system will not write to" {
    [[ "$(id -u)" != "0" ]] || skip "root ignores directory modes"
    local volume="$HOME/fake-volume"
    mkdir -p "$volume"
    chmod 555 "$volume"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" VOLUME="$volume" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
EXTERNAL_VOLUME_TARGET="$VOLUME"
refuse_cleanup_without_write_access
EOF
    chmod 755 "$volume"

    [ "$status" -eq 1 ]
    [[ "$output" == *"was refused (Permission denied)"* ]] || return 1
}

@test "mo clean --dry-run writes no probe and is not refused by the write check" {
    [[ "$(id -u)" != "0" ]] || skip "root ignores directory modes"
    local caches="$HOME/Library/Caches" logs="$HOME/Library/Logs"
    mkdir -p "$caches" "$logs"
    chmod 555 "$caches" "$logs"

    run env HOME="$HOME" MOLE_TEST_MODE=1 MO_NO_OPLOG=1 "$PROJECT_ROOT/bin/clean.sh" --dry-run
    chmod 755 "$caches" "$logs"

    [ "$status" -eq 0 ]
    [[ "$output" != *"was refused"* ]] || return 1
    [ -z "$(find "$caches" -name '.mole-write-check.*' -print -quit)" ]
}
