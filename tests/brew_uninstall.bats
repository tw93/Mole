#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home brew-uninstall-home

    # Prevent AppleScript permission dialogs during tests
    MOLE_TEST_MODE=1
    export MOLE_TEST_MODE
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
    mkdir -p "$HOME/Applications"
    mkdir -p "$HOME/Library/Caches"
    # Create fake Caskroom
    mkdir -p "$HOME/Caskroom/test-app/1.2.3/TestApp.app"
}

@test "brew uninstall permits nested tty reads when GNU timeout is installed" {
    if [[ "$(uname -s)" != "Darwin" || ! -x /usr/bin/expect || ! -x /usr/bin/perl ]]; then
        skip "macOS expect/perl required"
    fi
    local timeout_bin
    timeout_bin=$(command -v gtimeout || command -v timeout || true)
    [[ -n "$timeout_bin" ]] || skip "GNU timeout required"

    # shellcheck disable=SC2016 # The external brew stub expands its own arguments and input.
    mole_test_fake_command brew '
set -euo pipefail
[[ "$*" == "uninstall --cask tty-probe" ]] || exit 97
printf "READY\n"
IFS= read -r value
printf "READ:%s\n" "$value"
'
    run /usr/bin/expect "$PROJECT_ROOT/tests/timeout_tty_read.exp" \
        "$PROJECT_ROOT" brew "$timeout_bin"

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"READ:typed-value"* ]] || return 1
    [[ "$output" == *"BACKEND-RESTORED"* ]]
}

@test "brew uninstall preserves the non-tty timeout backend" {
    export MOLE_TIMEOUT_CALLS="$BATS_TEST_TMPDIR/timeout-calls"
    # shellcheck disable=SC2016 # The timeout stub records and executes its own arguments.
    mole_test_fake_command gtimeout '
printf "%s\n" "$*" >> "$MOLE_TIMEOUT_CALLS"
shift
exec "$@"
'
    mole_test_fake_command brew

    run /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/timeout.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"
# The full runner may export a backend detected before this test's PATH stub.
MO_TIMEOUT_BIN="$(command -v gtimeout)"
debug_log() { :; }
log_operation() { :; }
is_brew_cask_installed() { return 1; }
brew_uninstall_cask tty-probe "" nozap < /dev/null
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$(cat "$MOLE_TIMEOUT_CALLS")" == *"brew uninstall --cask tty-probe"* ]]
}

@test "get_brew_cask_name detects app in Caskroom (simulated)" {
    # Create fake Caskroom structure with symlink (modern Homebrew style)
    mkdir -p "$HOME/Caskroom/test-app/1.0.0"
    mkdir -p "$HOME/Applications/TestApp.app"
    ln -s "$HOME/Applications/TestApp.app" "$HOME/Caskroom/test-app/1.0.0/TestApp.app"

    run /bin/bash << EOF
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"

# Override the function to use our test Caskroom
get_brew_cask_name() {
    local app_path="\$1"
    [[ -z "\$app_path" || ! -d "\$app_path" ]] && return 1
    command -v brew > /dev/null 2>&1 || return 1

    local app_bundle_name=\$(basename "\$app_path")
    local cask_match
    # Use test Caskroom
    cask_match=\$(find "$HOME/Caskroom" -maxdepth 3 -name "\$app_bundle_name" 2> /dev/null | head -1 || echo "")
    if [[ -n "\$cask_match" ]]; then
        local relative="\${cask_match#$HOME/Caskroom/}"
        echo "\${relative%%/*}"
        return 0
    fi
    return 1
}

get_brew_cask_name "$HOME/Applications/TestApp.app"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == "test-app" ]]
}

@test "get_brew_cask_name handles non-brew apps" {
    mkdir -p "$HOME/Applications/ManualApp.app"

    result=$(
        /bin/bash << EOF
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"
# Mock brew to return nothing for this
brew() { return 1; }
export -f brew
get_brew_cask_name "$HOME/Applications/ManualApp.app" || echo "not_found"
EOF
    )

    [[ "$result" == "not_found" ]]
}

@test "brew detection requires brew info to mention the exact selected app path" {
    mkdir -p "$HOME/Applications/Owned.app" "$HOME/Applications/Other.app" "$HOME/Applications/SameName.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"

brew() {
    case "$*" in
        "list --cask")
            printf '%s\n' "mixed" "owned" "samename" "standard"
            ;;
        "info --cask owned")
            printf 'app "%s"\n' "$HOME/Applications/Owned.app"
            ;;
        "info --cask samename")
            printf '%s\n' 'app "/Applications/SameName.app"'
            ;;
        "info --cask standard")
            printf '%s\n' 'Standard.app (App)'
            ;;
        "info --cask mixed")
            printf '%s\n' 'Mixed.APP (App)'
            ;;
        *)
            return 1
            ;;
    esac
}
export -f brew

owned=$(_detect_cask_via_brew_list "$HOME/Applications/Owned.app" "Owned.app")
[[ "$owned" == "owned" ]] || exit 1
! _detect_cask_via_brew_list "$HOME/Applications/Other.app" "Other.app" || exit 1
! _detect_cask_via_brew_list "$HOME/Applications/SameName.app" "SameName.app" || exit 1
! get_brew_cask_name "$HOME/Applications/SameName.app" || exit 1
standard=$(_detect_cask_via_brew_list "/Applications/Standard.app" "Standard.app")
[[ "$standard" == "standard" ]] || exit 1
mixed=$(_detect_cask_via_brew_list "/Applications/Mixed.APP" "Mixed.APP")
[[ "$mixed" == "mixed" ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "Homebrew detection preserves timeout and signal probe statuses" {
    mkdir -p "$HOME/Applications/Probe.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"

brew() { printf '%s\n' probe; }
run_with_timeout() { return "${PROBE_RC:?}"; }

PROBE_RC=124
rc=0
is_brew_cask_installed probe || rc=$?
[[ $rc -eq 124 ]] || exit 1
rc=0
_detect_cask_via_brew_list "$HOME/Applications/Probe.app" "Probe.app" || rc=$?
[[ $rc -eq 124 ]] || exit 1
rc=0
get_brew_cask_name "$HOME/Applications/Probe.app" || rc=$?
[[ $rc -eq 124 ]] || exit 1

PROBE_RC=143
rc=0
is_brew_cask_installed probe || rc=$?
[[ $rc -eq 143 ]] || exit 1
rc=0
_detect_cask_via_brew_list "$HOME/Applications/Probe.app" "Probe.app" || rc=$?
[[ $rc -eq 143 ]] || exit 1
rc=0
get_brew_cask_name "$HOME/Applications/Probe.app" || rc=$?
[[ $rc -eq 143 ]]
EOF

    [ "$status" -eq 0 ]
}

@test "brew info runs without downloading install counts" {
    run env -u HOMEBREW_NO_ANALYTICS HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"

brew() { printf '%s no_analytics=%s\n' "$*" "${HOMEBREW_NO_ANALYTICS:-}"; }
_mole_brew_cask_info slack
EOF

    [ "$status" -eq 0 ]
    [ "$output" = "info --cask slack no_analytics=1" ]
}

@test "brew uninstall preserves an interrupted app size probe" {
    mkdir -p "$HOME/Applications/Probe.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"

brew() { printf 'UNEXPECTED_BREW\n'; }
get_path_size_kb() { return 124; }
rc=0
brew_uninstall_cask probe "$HOME/Applications/Probe.app" || rc=$?
printf 'RC=%s\n' "$rc"
[[ $rc -eq 124 ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=124"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_BREW"* ]]
}

@test "Caskroom symlink detection rejects a mismatched app bundle name" {
    mkdir -p "$HOME/Applications"
    ln -s "/opt/homebrew/Caskroom/real-cask/1.0/Real.app" "$HOME/Applications/Fake.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"
resolve_path() { printf '%s\n' "/opt/homebrew/Caskroom/real-cask/1.0/Real.app"; }
! _detect_cask_via_resolved_path "$HOME/Applications/Fake.app" || exit 1
! _detect_cask_via_symlink_check "$HOME/Applications/Fake.app"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "_extract_cask_token_from_path accepts versioned @ and punctuation tokens and rejects invalid ones" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"

token=$(_extract_cask_token_from_path "/opt/homebrew/Caskroom/zed@preview/0.180.0/Zed Preview.app")
[[ "$token" == "zed@preview" ]] || exit 1
token=$(_extract_cask_token_from_path "/usr/local/Caskroom/visual-studio-code@insiders/1.99.0/Visual Studio Code - Insiders.app")
[[ "$token" == "visual-studio-code@insiders" ]] || exit 1
token=$(_extract_cask_token_from_path "/opt/homebrew/Caskroom/firefox@developer-edition/135.0/Firefox Developer Edition.app")
[[ "$token" == "firefox@developer-edition" ]] || exit 1
token=$(_extract_cask_token_from_path "/opt/homebrew/Caskroom/ghostty@tip/1.0/Ghostty.app")
[[ "$token" == "ghostty@tip" ]] || exit 1
token=$(_extract_cask_token_from_path "/opt/homebrew/Caskroom/temurin@21/21.0/Temurin.app")
[[ "$token" == "temurin@21" ]] || exit 1
token=$(_extract_cask_token_from_path "/opt/homebrew/Caskroom/iterm2@beta/3.5/iTerm.app")
[[ "$token" == "iterm2@beta" ]] || exit 1
token=$(_extract_cask_token_from_path "/opt/homebrew/Caskroom/app.name_1+2/1.0/App.app")
[[ "$token" == "app.name_1+2" ]] || exit 1

! _extract_cask_token_from_path "/opt/homebrew/Caskroom/../Applications/Evil.app" || exit 1
! _extract_cask_token_from_path "/opt/homebrew/Caskroom/zed@preview/1.0/../../other/App.app" || exit 1
! _extract_cask_token_from_path "/opt/homebrew/Caskroom/zed@preview/.." || exit 1
! _extract_cask_token_from_path "/opt/homebrew/Caskroom/./Evil.app" || exit 1
! _extract_cask_token_from_path "/opt/homebrew/Caskroom/-flag/1.0/Flag.app" || exit 1
! _extract_cask_token_from_path "/opt/homebrew/Caskroom/Zed@Preview/1.0/Zed.app" || exit 1
! _extract_cask_token_from_path "/opt/homebrew/Caskroom/bad token/1.0/Bad.app" || exit 1
! _extract_cask_token_from_path "/opt/homebrew/Caskroom//1.0/Empty.app" || exit 1
! _extract_cask_token_from_path "/Applications/Zed Preview.app"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "Homebrew cask detection recognizes @-channel casks across Caskroom stages" {
    mkdir -p "$HOME/Applications/Visual Studio Code - Insiders.app" \
        "$HOME/outside/App.app" \
        "$HOME/Caskroom/zed@preview/1.0" \
        "$HOME/Caskroom/stable/1.0/inner/Nested.app"
    ln -s "/opt/homebrew/Caskroom/zed@preview/0.180.0/Zed Preview.app" "$HOME/Applications/Zed Preview.app"
    ln -s "/opt/homebrew/Caskroom/zed@preview/1.0/../../other/Escaped.app" "$HOME/Applications/Escaped.app"
    # On-disk two-hop escape: App.app -> Caskroom/zed@preview/1.0/App.app -> outside/App.app (basename preserved)
    ln -s "$HOME/outside/App.app" "$HOME/Caskroom/zed@preview/1.0/App.app"
    ln -s "$HOME/Caskroom/zed@preview/1.0/App.app" "$HOME/Applications/App.app"
    # On-disk dangling leaf under a symlinked parent inside Caskroom pointing outside
    ln -s "$HOME/outside" "$HOME/Caskroom/zed@preview/1.0/linkdir"
    ln -s "$HOME/Caskroom/zed@preview/1.0/linkdir/Missing.app" "$HOME/Applications/Missing.app"
    # On-disk two-hop positive fixture staying inside Caskroom: Nested.app -> Caskroom/stable/1.0/Nested.app -> inner/Nested.app
    ln -s "$HOME/Caskroom/stable/1.0/inner/Nested.app" "$HOME/Caskroom/stable/1.0/Nested.app"
    ln -s "$HOME/Caskroom/stable/1.0/Nested.app" "$HOME/Applications/Nested.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"

phys_caskroom=$(cd -P "$HOME/Caskroom" && pwd -P)
phys_outside=$(cd -P "$HOME/outside" && pwd -P)

# Stage 3 (direct symlink) against real /opt/homebrew/Caskroom paths (no mocks)
symlink_token=$(_detect_cask_via_symlink_check "$HOME/Applications/Zed Preview.app")
[[ "$symlink_token" == "zed@preview" ]] || exit 1
! _detect_cask_via_symlink_check "$HOME/Applications/Escaped.app" || exit 1

# Translate only the fixture Caskroom root into /opt/homebrew/Caskroom when
# calling the real _extract_cask_token_from_path, keeping all symlink resolution
# (resolve_path, _mole_resolve_physical_link_target, mole_resolve_link_chain)
# 100% real and on disk without mutating /opt/homebrew/Caskroom. Run in a
# subshell so none of these overrides leak into later stages.
(
    eval "_orig_$(declare -f _extract_cask_token_from_path)"
    _extract_cask_token_from_path() {
        local p="$1"
        if [[ "$p" == "$phys_caskroom/"* ]]; then
            p="/opt/homebrew/Caskroom/${p#"$phys_caskroom/"}"
        elif [[ "$p" == "$HOME/Caskroom/"* ]]; then
            p="/opt/homebrew/Caskroom/${p#"$HOME/Caskroom/"}"
        fi
        _orig__extract_cask_token_from_path "$p"
    }
    is_homebrew_available() { return 0; }
    _mole_brew_caskroom_roots() { return 0; }
    _mole_brew_detection_list() { printf '%s\n' "zed@preview" "stable"; }
    _mole_brew_cask_info() { return 1; }

    # On-disk two-hop escape (first hop enters Caskroom, second hop leaves Caskroom)
    # must be rejected by Stage 1, Stage 3, and get_brew_cask_name — both with
    # normal realpath and when realpath is unavailable.
    [[ "$(resolve_path "$HOME/Applications/App.app")" == "$phys_outside/App.app" ]] || exit 1
    ! _detect_cask_via_resolved_path "$HOME/Applications/App.app" || exit 1
    ! _detect_cask_via_symlink_check "$HOME/Applications/App.app" || exit 1
    ! get_brew_cask_name "$HOME/Applications/App.app" || exit 1
    ! get_brew_cask_name "$HOME/Caskroom/zed@preview/1.0/App.app" || exit 1

    # On-disk dangling target under a symlinked parent inside Caskroom escaping outside
    [[ "$(_mole_resolve_physical_link_target "$HOME/Applications/Missing.app")" == "$phys_outside/Missing.app" ]] || exit 1
    ! _detect_cask_via_symlink_check "$HOME/Applications/Missing.app" || exit 1

    # With realpath unavailable, both Stage 1 (resolve_path fallback) and Stage 3
    # must still reject the Caskroom-to-outside symlink escape AND detect the real
    # two-hop Nested.app bundle staying inside Caskroom.
    realpath() { return 127; }
    [[ "$(resolve_path "$HOME/Applications/App.app")" == "$phys_outside/App.app" ]] || exit 1
    [[ "$(resolve_path "$HOME/Caskroom/zed@preview/1.0/App.app")" == "$phys_outside/App.app" ]] || exit 1
    ! _detect_cask_via_resolved_path "$HOME/Applications/App.app" || exit 1
    ! _detect_cask_via_symlink_check "$HOME/Applications/App.app" || exit 1
    ! get_brew_cask_name "$HOME/Applications/App.app" || exit 1
    ! get_brew_cask_name "$HOME/Caskroom/zed@preview/1.0/App.app" || exit 1
    [[ "$(resolve_path "$HOME/Applications/Nested.app")" == "$phys_caskroom/stable/1.0/inner/Nested.app" ]] || exit 1
    [[ "$(_detect_cask_via_resolved_path "$HOME/Applications/Nested.app")" == "stable" ]] || exit 1
    [[ "$(_detect_cask_via_symlink_check "$HOME/Applications/Nested.app")" == "stable" ]] || exit 1
    [[ "$(get_brew_cask_name "$HOME/Applications/Nested.app")" == "stable" ]] || exit 1
) || exit 1

# Stage 1 (resolved path) against /opt/homebrew/Caskroom/@-channel path
resolve_path() { printf '%s\n' "/opt/homebrew/Caskroom/zed@preview/0.180.0/Zed Preview.app"; }
resolved_token=$(_detect_cask_via_resolved_path "$HOME/Applications/Zed Preview.app")
[[ "$resolved_token" == "zed@preview" ]] || exit 1

# Stage 2 (Caskroom search)
_mole_brew_caskroom_roots() { printf '%s\n' "$HOME/Caskroom"; }
find() {
    printf '%s\0' "/opt/homebrew/Caskroom/visual-studio-code@insiders/1.99.0/Visual Studio Code - Insiders.app"
}
run_with_timeout() { shift; "$@"; }
_mole_brew_probe() {
    shift
    case "$*" in
        "list --cask") printf '%s\n' "visual-studio-code@insiders" ;;
        "info --cask visual-studio-code@insiders")
            printf '==> visual-studio-code@insiders: 1.99.0\n%s\n' "$HOME/Applications/Visual Studio Code - Insiders.app"
            ;;
        *) return 99 ;;
    esac
}
search_token=$(_detect_cask_via_caskroom_search "Visual Studio Code - Insiders.app" "$HOME/Applications/Visual Studio Code - Insiders.app")
[[ "$search_token" == "visual-studio-code@insiders" ]] || exit 1

# Batch prefetch (_mole_brew_prefetch_cask_info) with @-channel casks
_MOLE_BREW_BATCH_INFO_DIR="$HOME/prefetch-at-info"
mkdir -p "$_MOLE_BREW_BATCH_INFO_DIR"
_MOLE_BREW_BATCH_LIST_READY=1
_MOLE_BREW_BATCH_LIST_RC=0
_MOLE_BREW_BATCH_LIST=$(printf '%s\n' "zed@preview" "visual-studio-code@insiders")
_MOLE_BREW_BATCH_ROOM_READY=1
_MOLE_BREW_BATCH_ROOM_RC=0
_MOLE_BREW_BATCH_ROOM_FILE="$HOME/prefetch-at-room"
printf '%s\0%s\0' \
    "/opt/homebrew/Caskroom/zed@preview/0.180.0/Zed Preview.app" \
    "/usr/local/Caskroom/visual-studio-code@insiders/1.99.0/Visual Studio Code - Insiders.app" \
    > "$_MOLE_BREW_BATCH_ROOM_FILE"
_mole_brew_probe() {
    shift
    printf '%s\n' "$*" >> "$HOME/prefetch-at-calls"
    case "$*" in
        "info --cask zed@preview visual-studio-code@insiders")
            printf '==> zed@preview: 0.180.0\nZed Preview.app (App)\n\n==> visual-studio-code@insiders: 1.99.0\nVisual Studio Code - Insiders.app (App)\n'
            ;;
        *) return 99 ;;
    esac
}
_mole_brew_prefetch_cask_info "/Applications/Zed Preview.app" "/Applications/Visual Studio Code - Insiders.app"
grep -qxF "info --cask zed@preview visual-studio-code@insiders" "$HOME/prefetch-at-calls" || exit 1
[[ -f "$_MOLE_BREW_BATCH_INFO_DIR/ok/zed@preview" ]] || exit 1
[[ -f "$_MOLE_BREW_BATCH_INFO_DIR/ok/visual-studio-code@insiders" ]] || exit 1
[[ "$(_mole_brew_cask_info "zed@preview")" == *"Zed Preview.app (App)"* ]] || exit 1
[[ "$(_mole_brew_cask_info "visual-studio-code@insiders")" == *"Visual Studio Code - Insiders.app (App)"* ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "batch_uninstall_applications uses brew uninstall for casks (mocked)" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    # Setup fake app
    local app_bundle="$fixture_home/Applications/BrewApp.app"
    mkdir -p "$app_bundle"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory

# Mock dependencies
request_sudo_access() { return 0; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
get_file_owner() { whoami; }
get_path_size_kb() { echo "100"; }
bytes_to_human() { echo "$1"; }
drain_pending_input() { :; }
print_summary_block() { :; }
remove_apps_from_dock() { :; }
force_kill_app() { return 0; }
run_with_timeout() { shift; "$@"; }
export -f run_with_timeout
ensure_sudo_session() {
    echo "ENSURE_SUDO:$*" >> "$HOME/brew_calls.log"
    return 0
}

# Mock brew to track calls
brew() {
    echo "brew call: $*" >> "$HOME/brew_calls.log"
    return 0
}
export -f brew

# Mock get_brew_cask_name to return a name
get_brew_cask_name() { echo "brew-app-cask"; return 0; }
export -f get_brew_cask_name

selected_apps=("0|$HOME/Applications/BrewApp.app|BrewApp|com.example.brewapp|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

# Simulate 'Enter' for confirmation
printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications

grep -q "ENSURE_SUDO:Admin required for Homebrew casks: BrewApp" "$HOME/brew_calls.log"
grep -q "uninstall --cask brew-app-cask" "$HOME/brew_calls.log" || exit 1
! grep -q -- "--zap" "$HOME/brew_calls.log" || exit 1
[[ $(wc -l < "$HOME/inventory.trace") -ge 2 ]] || exit 1
EOF

    [ "$status" -eq 0 ] || {
        printf 'exit status: %s\n%s\n' "$status" "$output"
        return 1
    }
}

@test "batch_uninstall_applications drops --zap when a sibling install shares the cask bundle id" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    # iterm2 and iterm2-beta both zap com.googlecode.iterm2. When the stable
    # install survives, uninstalling the beta cask must not run the zap
    # stanza, or brew deletes the survivor's prefs/caches behind the guard.
    mkdir -p "$fixture_home/Applications/BrewShared.app" "$fixture_home/Applications/BrewShared-beta.app"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory

request_sudo_access() { return 0; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
get_file_owner() { whoami; }
get_path_size_kb() { echo "100"; }
bytes_to_human() { echo "$1"; }
drain_pending_input() { :; }
print_summary_block() { :; }
remove_apps_from_dock() { :; }
force_kill_app() { return 0; }
run_with_timeout() { shift; "$@"; }
export -f run_with_timeout
ensure_sudo_session() { return 0; }

brew() {
    echo "brew call: $*" >> "$HOME/brew_shared_calls.log"
    # Make the uninstall "work" so verification passes and no manual
    # fallback path runs.
    if [[ "$1" == "uninstall" ]]; then
        rm -rf "$HOME/Applications/BrewShared-beta.app"
    fi
    return 0
}
export -f brew

get_brew_cask_name() { echo "brewshared-beta"; return 0; }
export -f get_brew_cask_name

apps_data=(
    "0|$HOME/Applications/BrewShared.app|BrewShared|com.example.brewshared|0|Never|0"
    "0|$HOME/Applications/BrewShared-beta.app|BrewShared-beta|com.example.brewshared|0|Never|0"
)
selected_apps=("0|$HOME/Applications/BrewShared-beta.app|BrewShared-beta|com.example.brewshared|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > "$HOME/brew_shared_output.log" 2>&1

grep -q "uninstall --cask brewshared-beta" "$HOME/brew_shared_calls.log" || {
    echo "WRONG: plain cask uninstall not invoked"
    cat "$HOME/brew_shared_calls.log"
    exit 1
}
if grep -q -- "--zap" "$HOME/brew_shared_calls.log"; then
    echo "WRONG: --zap used despite surviving same-bundle sibling"
    cat "$HOME/brew_shared_calls.log"
    exit 1
fi
if grep -q -- "Homebrew apps will be fully cleaned" "$HOME/brew_shared_output.log"; then
    echo "WRONG: preview claims --zap despite surviving same-bundle sibling"
    cat "$HOME/brew_shared_output.log"
    exit 1
fi
[[ -d "$HOME/Applications/BrewShared.app" ]] || {
    echo "WRONG: surviving install removed"
    exit 1
}
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ]
}

@test "batch_uninstall_applications pre-auths sudo for brew-only casks" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    local app_bundle="$fixture_home/Applications/BrewPreAuth.app"
    mkdir -p "$app_bundle"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
get_file_owner() { whoami; }
get_path_size_kb() { echo "100"; }
bytes_to_human() { echo "$1"; }
drain_pending_input() { :; }
print_summary_block() { :; }
remove_apps_from_dock() { :; }
force_kill_app() { return 0; }
run_with_timeout() { shift; "$@"; }
export -f run_with_timeout

ensure_sudo_session() {
    echo "ENSURE_SUDO:$*" >> "$HOME/order.log"
    return 0
}

brew() {
    echo "BREW_CALL:$*" >> "$HOME/order.log"
    return 0
}
export -f brew

get_brew_cask_name() { echo "brew-preauth-cask"; return 0; }
export -f get_brew_cask_name

selected_apps=("0|$HOME/Applications/BrewPreAuth.app|BrewPreAuth|com.example.brewpreauth|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications

grep -q "ENSURE_SUDO:Admin required for Homebrew casks: BrewPreAuth" "$HOME/order.log"
grep -q "BREW_CALL:uninstall --cask brew-preauth-cask" "$HOME/order.log"
[[ "$(sed -n '1p' "$HOME/order.log")" == "ENSURE_SUDO:Admin required for Homebrew casks: BrewPreAuth" ]] || exit 1
[[ $(wc -l < "$HOME/inventory.trace") -ge 2 ]] || exit 1
EOF

    [ "$status" -eq 0 ] || {
        printf 'exit status: %s\n%s\n' "$status" "$output"
        return 1
    }
}

@test "batch_uninstall_applications runs silent brew autoremove without UX noise" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    local app_bundle="$fixture_home/Applications/BrewTimeout.app"
    mkdir -p "$app_bundle"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory

request_sudo_access() { return 0; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
get_file_owner() { whoami; }
get_path_size_kb() { echo "100"; }
bytes_to_human() { echo "$1"; }
drain_pending_input() { :; }
print_summary_block() { :; }
force_kill_app() { return 0; }
remove_apps_from_dock() { :; }
refresh_launch_services_after_uninstall() { echo "LS_REFRESH"; }
ensure_sudo_session() { return 0; }

get_brew_cask_name() { echo "brew-timeout-cask"; return 0; }
brew_uninstall_cask() { return 0; }
brew() {
    echo "BREW_CALL:$*" >> "$HOME/timeout_calls.log"
    return 0
}

run_with_timeout() {
    local duration="$1"
    shift
    echo "TIMEOUT_CALL:$duration:$*" >> "$HOME/timeout_calls.log"
    "$@"
}

selected_apps=("0|$HOME/Applications/BrewTimeout.app|BrewTimeout|com.example.brewtimeout|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications

sleep 0.2

if [[ -f "$HOME/timeout_calls.log" ]]; then
    cat "$HOME/timeout_calls.log"
else
    echo "NO_TIMEOUT_CALL"
fi
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ]
    [[ "$output" == *"TIMEOUT_CALL:30:brew autoremove"* ]] || return 1
    [[ "$output" != *"Checking brew dependencies"* ]]
}

@test "batch_uninstall_applications keeps brew-managed app intact when brew uninstall fails" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    local app_bundle="$fixture_home/Applications/BrewBroken.app"
    mkdir -p "$app_bundle"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
get_file_owner() { whoami; }
get_path_size_kb() { echo "100"; }
bytes_to_human() { echo "$1"; }
drain_pending_input() { :; }
print_summary_block() { :; }
force_kill_app() { return 0; }
remove_apps_from_dock() { :; }
stop_launch_services() { :; }
unregister_app_bundle() { :; }
remove_login_item() { :; }
find_app_files() { return 0; }
find_app_system_files() { return 0; }
get_diagnostic_report_paths_for_app() { return 0; }
calculate_total_size() { echo "0"; }
has_sensitive_data() { return 1; }
decode_file_list() { return 0; }
remove_file_list() { :; }
run_with_timeout() { shift; "$@"; }
ensure_sudo_session() { return 0; }

safe_remove() {
    echo "SAFE_REMOVE:$1" >> "$HOME/remove.log"
    rm -rf "$1"
}

safe_sudo_remove() {
    echo "SAFE_SUDO_REMOVE:$1" >> "$HOME/remove.log"
    rm -rf "$1"
}

get_brew_cask_name() { echo "brew-broken-cask"; return 0; }
brew_uninstall_cask() { return 1; }
is_brew_cask_installed() { return 0; }

selected_apps=("0|$HOME/Applications/BrewBroken.app|BrewBroken|com.example.brewbroken|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > /dev/null 2>&1 || true

[[ -d "$HOME/Applications/BrewBroken.app" ]] || exit 1
[[ ! -f "$HOME/remove.log" ]]
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ]
}

@test "batch_uninstall_applications finishes cleanup after brew removes cask record" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    local app_bundle="$fixture_home/Applications/BrewCleanup.app"
    mkdir -p "$app_bundle"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
get_file_owner() { whoami; }
get_path_size_kb() { echo "100"; }
bytes_to_human() { echo "$1"; }
drain_pending_input() { :; }
print_summary_block() { :; }
force_kill_app() { return 0; }
remove_apps_from_dock() { :; }
stop_launch_services() { :; }
unregister_app_bundle() { :; }
remove_login_item() { :; }
find_app_files() { return 0; }
find_app_system_files() { return 0; }
get_diagnostic_report_paths_for_app() { return 0; }
calculate_total_size() { echo "0"; }
has_sensitive_data() { return 1; }
decode_file_list() { return 0; }
remove_file_list() { :; }
run_with_timeout() { shift; "$@"; }
ensure_sudo_session() { return 0; }

safe_remove() {
    echo "SAFE_REMOVE:$1" >> "$HOME/remove.log"
    rm -rf "$1"
}

safe_sudo_remove() {
    echo "SAFE_SUDO_REMOVE:$1" >> "$HOME/remove.log"
    rm -rf "$1"
}

get_brew_cask_name() { echo "brew-cleanup-cask"; return 0; }
brew_uninstall_cask() { return 1; }
is_brew_cask_installed() { return 1; }

selected_apps=("0|$HOME/Applications/BrewCleanup.app|BrewCleanup|com.example.brewcleanup|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > /dev/null 2>&1

[[ ! -d "$HOME/Applications/BrewCleanup.app" ]] || exit 1
grep -q "SAFE_REMOVE:$HOME/Applications/BrewCleanup.app" "$HOME/remove.log"
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ]
}

@test "brew fallback preserves mutable-parent diagnosis after its cask record disappears" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    local app_bundle="$fixture_home/Applications/BrewManual.app"
    local leftover="$fixture_home/Library/Application Support/BrewManual"
    mkdir -p "$app_bundle" "$leftover"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
get_file_owner() { echo root; }
get_path_size_kb() { echo "100"; }
bytes_to_human() { echo "$1"; }
drain_pending_input() { :; }
print_summary_block() { printf '%s\n' "$@"; }
force_kill_app() { return 0; }
remove_apps_from_dock() { :; }
stop_launch_services() { :; }
unregister_app_bundle() { :; }
remove_login_item() { :; }
find_app_files() { return 0; }
find_app_system_files() { return 0; }
get_diagnostic_report_paths_for_app() { return 0; }
calculate_total_size() { echo "0"; }
has_sensitive_data() { return 1; }
decode_file_list() { return 0; }
remove_file_list() { printf 'LEFTOVER_DELETE\n' >> "$HOME/brew-manual-side-effects.log"; return 1; }
run_with_timeout() { shift; "$@"; }
ensure_sudo_session() { return 0; }

get_brew_cask_name() { echo "brew-manual-cask"; return 0; }
brew_uninstall_cask() { return 1; }
is_brew_cask_installed() { return 1; }
_mole_privileged_path_has_mutable_ancestor() { return 0; }
mole_delete() { return "$MOLE_ERR_MUTABLE_PARENT"; }

selected_apps=("0|$HOME/Applications/BrewManual.app|BrewManual|com.example.brewmanual|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ -d "$app_bundle" ]] || return 1
    [[ -d "$leftover" ]] || return 1
    [[ ! -e "$fixture_home/brew-manual-side-effects.log" ]] || return 1
    [[ "$output" == *"Mole cannot safely use elevated deletion below a user-writable parent"* ]] || return 1
    [[ "$output" == *"Move the app to Trash in Finder"* ]] || return 1
}

@test "batch_uninstall_applications skips brew sudo pre-auth in dry-run mode" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory

brew() {
    echo "BREW_CALL:$*" >> "$HOME/dry_run.log"
    return 0
}
export -f brew

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
get_file_owner() { whoami; }
get_path_size_kb() { echo "100"; }
bytes_to_human() { echo "$1"; }
drain_pending_input() { :; }
print_summary_block() { :; }
remove_apps_from_dock() { :; }
force_kill_app() { return 0; }
ensure_sudo_session() {
    echo "UNEXPECTED_ENSURE_SUDO:$*" >> "$HOME/dry_run.log"
    return 1
}
run_with_timeout() { shift; "$@"; }
export -f run_with_timeout

get_brew_cask_name() { echo "brew-dry-run-cask"; return 0; }

export MOLE_DRY_RUN=1
selected_apps=("0|$HOME/Applications/BrewDryRun.app|BrewDryRun|com.example.brewdryrun|0|Never")
mkdir -p "$HOME/Applications/BrewDryRun.app"
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > /dev/null 2>&1

! grep -q "UNEXPECTED_ENSURE_SUDO:" "$HOME/dry_run.log" 2> /dev/null
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ]
}

@test "brew_uninstall_cask passes cask token as argv without shell evaluation" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"

debug_log() { :; }
get_path_size_kb() { echo "100"; }
run_with_timeout() { shift; "$@"; }
is_brew_cask_installed() { return 1; }

brew() {
    printf '<%s>\n' "$@" >> "$HOME/brew_argv.log"
    return 0
}
export -f brew

cask_name='bad"; touch "$HOME/pwned"; #'
brew_uninstall_cask "$cask_name"

[[ ! -e "$HOME/pwned" ]] || exit 1
grep -Fx '<bad"; touch "$HOME/pwned"; #>' "$HOME/brew_argv.log"
EOF

    [ "$status" -eq 0 ]
}

@test "brew_uninstall_cask logs the bundle Homebrew removed" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/brew-oplog.XXXXXX")
    mkdir -p "$fixture_home/Applications/Logged.app"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF2'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"
debug_log() { :; }
get_path_size_kb() { echo "100"; }
run_with_timeout() { shift; "$@"; }
is_brew_cask_installed() { return 1; }
brew() { /bin/rm -rf "$HOME/Applications/Logged.app"; }
export -f brew
export MOLE_CURRENT_COMMAND=uninstall
brew_uninstall_cask "logged-cask" "$HOME/Applications/Logged.app" nozap
EOF2

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -Fq "] [uninstall] REMOVED $fixture_home/Applications/Logged.app (brew uninstall logged-cask)" \
        "$fixture_home/Library/Logs/mole/operations.log" || return 1
}

@test "uninstall logs every keg brew autoremove removed" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF2'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
rm -f "$OPERATIONS_LOG_FILE"
export MOLE_CURRENT_COMMAND=uninstall
_batch_log_brew_autoremove "==> Autoremoving 2 unneeded formulae:
libfoo
libbar
Uninstalling /opt/homebrew/Cellar/libfoo/1.2.3... (45 files, 3.2MB)
==> Uninstalling /opt/homebrew/Cellar/libbar/0.9_1... (3 files, 12KB)
Warning: something unrelated"
cat "$OPERATIONS_LOG_FILE"
EOF2

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"[uninstall] REMOVED /opt/homebrew/Cellar/libfoo/1.2.3 (brew autoremove)"* ]] || return 1
    [[ "$output" == *"[uninstall] REMOVED /opt/homebrew/Cellar/libbar/0.9_1 (brew autoremove)"* ]] || return 1
    [ "$(printf '%s\n' "$output" | grep -c 'brew autoremove')" -eq 2 ] || return 1
}

@test "_detect_cask_via_caskroom_search handles empty uniq array expansion under set -u" {
    mkdir -p "$BATS_TEST_TMPDIR/TestCaskApp.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TEST_APP_PATH="$BATS_TEST_TMPDIR/TestCaskApp.app" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"

find() {
    printf '%s\0' "/opt/homebrew/Caskroom/test-cask-app/1.0.0/TestCaskApp.app"
}
run_with_timeout() {
    shift
    "$@"
}
_mole_brew_probe() {
    echo "test-cask-app"
    return 0
}

_mole_brew_caskroom_roots() { printf '%s\n' "$HOME/Caskroom"; }
_detect_cask_via_caskroom_search TestCaskApp.app
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == "test-cask-app" ]]
}

# Only discovery and Homebrew are mocked; app identity uses real fixture
# directories and symlinks so a same-name copy cannot satisfy the fallback.
run_caskroom_info_failure_case() {
    local scenario="$1"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SCENARIO="$scenario" \
        FIXTURE="$BATS_TEST_TMPDIR" /bin/bash --noprofile --norc <<'SCRIPT'
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"
mkdir -p "$FIXTURE/selected/Rebased.app" "$FIXTURE/other/Rebased.app" "$FIXTURE/cask"
app_path="$FIXTURE/selected/Rebased.app"
match="$FIXTURE/cask/Rebased.app"
ln -s "$app_path" "$match"
case "$SCENARIO" in
    unrelated) rm "$match"; ln -s "$FIXTURE/other/Rebased.app" "$match" ;;
    copied) rm "$match"; mkdir "$match" ;;
esac
_mole_brew_caskroom_roots() { printf '%s\n' "$FIXTURE/cask"; }
find() { printf '%s\0' "$FIXTURE/cask/Rebased.app"; }
# Production token parsing has independent coverage; fixture paths must not
# create or change the machine's actual Caskroom.
_extract_cask_token_from_path() { printf '%s\n' rebased; }
run_with_timeout() { shift; "$@"; }
_mole_brew_probe() {
    shift
    case "$*" in
        'list --cask') printf '%s\n' rebased ;;
        'info --cask rebased')
            case "$SCENARIO" in
                timeout) return 124 ;;
                cancelled) return 143 ;;
                retargeted) rm "$FIXTURE/cask/Rebased.app"; ln -s "$FIXTURE/other/Rebased.app" "$FIXTURE/cask/Rebased.app" ;;
            esac
            return 1
            ;;
        *) return 99 ;;
    esac
}
result=""
rc=0
result=$(_detect_cask_via_caskroom_search Rebased.app "$app_path") || rc=$?
printf 'rc=%s token=%s\n' "$rc" "$result"
SCRIPT
}

@test "third-party cask info failure accepts the exact installed app (#1558)" {
    run_caskroom_info_failure_case exact
    [ "$status" -eq 0 ]
    [ "$output" = 'rc=0 token=rebased' ]
}

@test "third-party cask info failure refuses a same-name app at another path (#1558)" {
    run_caskroom_info_failure_case unrelated
    [ "$status" -eq 0 ]
    [ "$output" = 'rc=2 token=' ]
}

@test "third-party cask info failure refuses a same-name copied bundle (#1558)" {
    run_caskroom_info_failure_case copied
    [ "$status" -eq 0 ]
    [ "$output" = 'rc=2 token=' ]
}

@test "third-party cask info failure rechecks a retargeted symlink (#1558)" {
    run_caskroom_info_failure_case retargeted
    [ "$status" -eq 0 ]
    [ "$output" = 'rc=2 token=' ]
}

@test "third-party cask info timeout is not bypassed by exact ownership (#1558)" {
    run_caskroom_info_failure_case timeout
    [ "$status" -eq 0 ]
    [ "$output" = 'rc=124 token=' ]
}

@test "third-party cask info cancellation is not bypassed by exact ownership (#1558)" {
    run_caskroom_info_failure_case cancelled
    [ "$status" -eq 0 ]
    [ "$output" = 'rc=143 token=' ]
}

# Homebrew moves the app to its target and links the staged path to it. The
# fixture targets stand in for wherever that was; /Applications stays untouched.
@test "a cask whose staged links lead elsewhere does not claim a same-name app" {
    # LC_ALL=C fixes the order the links are read in.
    run env LC_ALL=C HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" FIXTURE="$BATS_TEST_TMPDIR" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"

caskroom="$FIXTURE/Caskroom"
export apps="$FIXTURE/apps" # brew runs in a child bash
stage() { # token, path under the version folder, installed app
    mkdir -p "$(dirname "$caskroom/$1/1.0/$2")" "$3"
    ln -s "$3" "$caskroom/$1/1.0/$2"
}
stage telegram-desktop Telegram.app "$apps/Telegram Desktop.app"
stage moved Moved.app "$apps/Moved.app"
stage home Home.app "$FIXTURE/Users/alice/Applications/Home.app"
stage nested nested-mac/Nested.app "$apps/Nested.app"
stage tool "Super Tool.app" "$apps/Super Tool.app"
stage owned Owned.app "$apps/Owned.app"
# The link with the app's name leads elsewhere, the renamed one leads to it and
# is read after it.
stage suite Suite.app "$apps/Suite Legacy.app"
stage suite ZZ-Release.app "$apps/Suite.app"
stage listed Listed-Release.app "$apps/Listed.app"
# A link inside the other install is not a staged one, although it can be
# reached through the staged link.
stage through Through.app "$apps/Through Legacy.app"
mkdir -p "$apps/Through.app"
ln -s "$apps/Through.app" "$apps/Through Legacy.app/Through.app"
mkdir -p "$caskroom/copied/1.0/Copied.app" "$apps/Copied.app"

brew() {
    case "$*" in
        "list --cask") printf '%s\n' copied home listed moved nested owned suite telegram-desktop through tool ;;
        "info --cask telegram-desktop") printf '==> Apps\nTelegram.app -> Telegram Desktop.app\n' ;;
        "info --cask moved") printf '==> Apps\nMoved.app\n' ;;
        "info --cask home") printf '==> Apps\nHome.app -> /Users/alice/Applications/Home.app\n' ;;
        "info --cask nested") printf '==> Apps\nNested.app\n' ;;
        "info --cask tool") printf '==> Apps\nSuper Tool.app\n' ;;
        "info --cask owned") printf '==> Apps\nOwned.app -> %s\n' "$apps/Owned.app" ;;
        "info --cask suite") printf '==> Apps\nZZ-Release.app -> %s\n' "$apps/Suite.app" ;;
        "info --cask through") printf '==> Apps\nThrough.app -> %s\n' "$apps/Through.app" ;;
        "info --cask listed") printf '==> Apps\nListed-Release.app -> %s\n' "$apps/Listed.app" ;;
        "info --cask copied") printf '==> Apps\nCopied.app -> %s\n' "$apps/Copied.app" ;;
        *) return 99 ;;
    esac
}
export -f brew
_mole_brew_caskroom_roots() { printf '%s\n' "$caskroom"; }
_extract_cask_token_from_path() {
    [[ "$1" == "$caskroom/"* ]] || return 1
    local rel="${1#"$caskroom/"}"
    printf '%s\n' "${rel%%/*}"
}
no_owner() { # detector and its arguments
    local out="" rc=0
    out=$("$@") || rc=$?
    [[ $rc -eq 1 && -z "$out" ]] || { echo "want no owner, rc=$rc out=$out: $*"; exit 1; }
}
claims() { # token, app
    local out="" rc=0
    out=$(get_brew_cask_name "$2") || rc=$?
    [[ $rc -eq 0 && "$out" == "$1" ]] || { echo "want $1, rc=$rc out=$out: $2"; exit 1; }
}

for app in Telegram Moved Home; do
    no_owner _detect_cask_via_caskroom_search "$app.app" "/Applications/$app.app"
done
for app in Moved Home Nested Tool; do
    no_owner _detect_cask_via_brew_list "/Applications/$app.app" "$app.app"
done

no_owner _detect_cask_via_brew_list "$apps/Through.app" Through.app

claims owned "$apps/Owned.app"
claims suite "$apps/Suite.app"
claims listed "$apps/Listed.app"
claims copied "$apps/Copied.app" # no staged link at all

# Inherited glob settings must not hide the links.
for setting in 'set -f' 'shopt -s failglob' 'GLOBIGNORE=*'; do
    (
        eval "$setting"
        no_owner _detect_cask_via_brew_list /Applications/Moved.app Moved.app
        claims owned "$apps/Owned.app"
    ) || { echo "with $setting"; exit 1; }
done
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}


@test "batch brew inspection shares inventories but final installed probe is fresh" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
fixture=$(mktemp -d "$HOME/inventory.XXXXXX")
mkdir -p "$fixture/Owned.app" "$fixture/Other.app"
selected_apps=(one two)
is_homebrew_available() { return 0; }
_mole_brew_caskroom_roots() { printf '%s\n' "$fixture"; }
run_with_timeout() {
    shift
    if [[ "$1" == find ]]; then
        printf 'scan\n' >> "$fixture/scan-calls"
        printf '%s\0' /opt/homebrew/Caskroom/owned/1/Owned.app /opt/homebrew/Caskroom/other/1/Other.app
    else
        "$@"
    fi
}
_mole_brew_probe() {
    shift
    case "$*" in
        'list --cask') printf 'list\n' >> "$fixture/list-calls"; printf '%s\n' owned other ;;
        'info --cask owned') printf '%s\n' "$fixture/Owned.app" ;;
        'info --cask other') printf '%s\n' "$fixture/Other.app" ;;
        *) return 97 ;;
    esac
}
_batch_scan_app_details_impl() {
    first=$(_detect_cask_via_caskroom_search Owned.app "$fixture/Owned.app") || exit 1
    second=$(_detect_cask_via_caskroom_search Other.app "$fixture/Other.app") || exit 1
    [[ "$first" == owned && "$second" == other ]] || exit 1
}
_batch_scan_app_details || exit 1
[[ $(wc -l < "$fixture/list-calls") -eq 1 ]] || exit 1
[[ $(wc -l < "$fixture/scan-calls") -eq 1 ]] || exit 1
[[ -z "${_MOLE_BREW_BATCH_LIST_READY:-}" ]] || exit 1
[[ -z "${_MOLE_BREW_BATCH_ROOM_FILE:-}" ]] || exit 1
is_brew_cask_installed owned || exit 1
[[ $(wc -l < "$fixture/list-calls") -eq 2 ]] || exit 1
printf 'shared-inspection fresh-execution\n'
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"shared-inspection fresh-execution"* ]]
}

# Runs the multi-app scan over two Homebrew apps whose batched `brew info`
# answers per BATCH_INFO_MODE; each app then goes through the ownership check.
run_batch_info_prefetch_case() {
    local mode="$1"
    run env PROJECT_ROOT="$PROJECT_ROOT" BATCH_INFO_MODE="$mode" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
fixture=$(mktemp -d "$HOME/batch-info.XXXXXX")
mkdir -p "$fixture/Alpha.app" "$fixture/Beta.app"
selected_apps=("0|$fixture/Alpha.app|Alpha|com.example.alpha|0|Never" "0|$fixture/Beta.app|Beta|com.example.beta|0|Never")
is_homebrew_available() { return 0; }
_mole_brew_caskroom_roots() { return 0; }
_mole_brew_probe() {
    shift
    printf '%s\n' "$*" >> "$fixture/calls"
    case "$*" in
        'list --cask') printf '%s\n' alpha beta ;;
        'info --cask alpha beta')
            case "$BATCH_INFO_MODE" in
                timeout) return 124 ;;
                signal) return 130 ;;
            esac
            ;;
        'info --cask alpha') printf '==> alpha: 1.0\n%s\n' "$fixture/Alpha.app" ;;
        'info --cask beta') printf '==> beta: 1.0\n%s\n' "$fixture/Beta.app" ;;
        *) return 97 ;;
    esac
}
_batch_scan_app_details_impl() {
    local entry app_path token rc
    for entry in "${selected_apps[@]}"; do
        IFS='|' read -r _ app_path _ <<< "$entry"
        rc=0
        token=$(get_brew_cask_name "$app_path") || rc=$?
        [[ $rc -eq 0 ]] || return "$rc"
        printf 'owner=%s\n' "$token"
    done
}
rc=0
_batch_scan_app_details || rc=$?
printf 'rc=%s info_calls=%s\n' "$rc" "$(grep -c '^info --cask' "$fixture/calls")"
EOF
}

@test "a timed-out batched brew info leaves each cask to its own probe and the batch proceeds" {
    run_batch_info_prefetch_case timeout
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"owner=alpha"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"owner=beta"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"rc=0 info_calls=3"* ]] || { printf '%s\n' "$output"; return 1; }
}

@test "a signal during batched brew info still cancels the multi-app scan" {
    run_batch_info_prefetch_case signal
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" != *"owner="* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"rc=130 info_calls=1"* ]] || { printf '%s\n' "$output"; return 1; }
}

@test "failed batch inventory never feeds partial candidates to brew ownership" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
fixture=$(mktemp -d "$HOME/partial-inventory.XXXXXX")
mkdir -p "$fixture/Owned.app"
selected_apps=(one two)
is_homebrew_available() { return 0; }
_mole_brew_caskroom_roots() { printf '%s\n' "$fixture"; }
run_with_timeout() { printf '%s\0' /opt/homebrew/Caskroom/owned/1/Owned.app; return 124; }
_mole_brew_probe() {
    shift
    [[ "$*" == 'list --cask' ]] || { echo unexpected-info; return 97; }
    printf 'owned\n'
}
_batch_scan_app_details_impl() {
    local rc=0
    _detect_cask_via_caskroom_search Owned.app "$fixture/Owned.app" || rc=$?
    [[ $rc -eq 124 ]] || return 1
    printf 'partial-kept\n'
}
_batch_scan_app_details || exit 1
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"partial-kept"* ]] || return 1
    [[ "$output" != *"unexpected-info"* ]]
}

# Runs `uninstall_list_apps` (JSON, since stdout is captured) over three
# Homebrew-installed apps and one plain app. BREW_INFO_MODE picks how the
# mocked `brew info --cask` answers a multi-token request.
run_list_mode_brew_case() {
    local mode="$1"
    rm -f "$HOME/brew-calls"
    mkdir -p "$HOME/Applications/Alpha.app" "$HOME/Applications/Beta.app" \
        "$HOME/Applications/Gamma.app" "$HOME/Applications/Plain.app"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BREW_INFO_MODE="$mode" \
        /bin/bash --noprofile --norc <<'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
_mole_brew_caskroom_roots() { return 0; }
brew() {
    printf '%s\n' "$*" >> "$HOME/brew-calls"
    local block_alpha block_beta block_gamma
    # Alpha's block names Beta's path; Beta's own block does not.
    block_alpha=$(printf '==> alpha: 1.0\n%s\n%s\n' "$HOME/Applications/Alpha.app" "$HOME/Applications/Beta.app")
    block_beta=$(printf '==> beta (Beta): 2.0\nBeta.app (App)\n')
    block_gamma=$(printf '==> gamma: 3.0\n%s\n' "$HOME/Applications/Gamma.app")
    case "$*" in
        "list --cask") printf '%s\n' alpha beta gamma unrelated; return 0 ;;
    esac
    if [[ "$BREW_INFO_MODE" == untrusted && "$*" == *beta* ]]; then
        printf '%s\n' "Error: Refusing to load cask user/tap/beta from untrusted tap user/tap." >&2
        return 1
    fi
    case "$*" in
        "info --cask alpha") printf '%s\n' "$block_alpha" ;;
        "info --cask beta") printf '%s\n' "$block_beta" ;;
        "info --cask gamma") printf '%s\n' "$block_gamma" ;;
        "info --cask "*)
            case "$BREW_INFO_MODE" in
                split) printf '%s\n\n%s\n\n%s\n' "$block_alpha" "$block_beta" "$block_gamma" ;;
                # Homebrew titles a cask outside homebrew/cask as user/tap/token.
                tapped) printf '%s\n\n%s\n\n%s\n' "$block_alpha" "${block_beta/==> /==> user/tap/}" "${block_gamma/==> /==> user/tap/}" ;;
                untrusted) printf '%s\n\n%s\n' "$block_alpha" "$block_gamma" ;;
                unordered) printf '%s\n\n%s\n\n%s\n' "$block_beta" "$block_alpha" "$block_gamma" ;;
                failed) printf '%s\n' "$block_alpha"; return 1 ;;
                refuses-other)
                    # Stop a scan that would ask forever.
                    [[ $(grep -c . "$HOME/brew-calls") -lt 10 ]] || return 130
                    printf '%s\n' "Error: Refusing to load cask user/tap/other from untrusted tap user/tap." >&2
                    return 1
                    ;;
                timeout) return 124 ;;
                signal) return 130 ;;
            esac
            ;;
        *) return 1 ;;
    esac
}
export -f brew
scan_applications() { printf '%s\n' "$HOME/fake-apps"; }
load_applications() {
    apps_data=(
        "0|$HOME/Applications/Alpha.app|Alpha|com.example.alpha|1KB|Today|1"
        "0|$HOME/Applications/Beta.app|Beta|com.example.beta|1KB|Today|1"
        "0|$HOME/Applications/Gamma.app|Gamma|com.example.gamma|1KB|Today|1"
        "0|$HOME/Applications/Plain.app|Plain|com.example.plain|1KB|Today|1"
    )
    return 0
}
touch "$HOME/fake-apps"
rc=0
uninstall_list_apps || rc=$?
printf 'rc=%s\n' "$rc"
INNER
}

list_mode_info_calls() {
    grep -c '^info --cask' "$HOME/brew-calls" || true
}

@test "uninstall --list asks brew info once for every Homebrew candidate" {
    run_list_mode_brew_case split
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"rc=0"* ]] || return 1
    [[ "$(list_mode_info_calls)" -eq 1 ]] || { cat "$HOME/brew-calls"; return 1; }
    grep -qx 'info --cask alpha beta gamma' "$HOME/brew-calls" || return 1
    [[ "$output" == *'"name": "Alpha", "bundle_id": "com.example.alpha", "source": "Homebrew", "uninstall_name": "alpha"'* ]] || return 1
    [[ "$output" == *'"name": "Gamma", "bundle_id": "com.example.gamma", "source": "Homebrew", "uninstall_name": "gamma"'* ]] || return 1
    # Beta's path appears only in Alpha's block, which is not Beta's evidence.
    [[ "$output" == *'"name": "Beta", "bundle_id": "com.example.beta", "source": "App"'* ]] || return 1
    [[ "$output" == *'"name": "Plain", "bundle_id": "com.example.plain", "source": "App"'* ]]
}

@test "uninstall --list keeps one brew info call when a cask comes from a third-party tap" {
    run_list_mode_brew_case tapped
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"rc=0"* ]] || return 1
    [[ "$(list_mode_info_calls)" -eq 1 ]] || { cat "$HOME/brew-calls"; return 1; }
    grep -qx 'info --cask alpha beta gamma' "$HOME/brew-calls" || return 1
    [[ "$output" == *'"name": "Alpha", "bundle_id": "com.example.alpha", "source": "Homebrew", "uninstall_name": "alpha"'* ]] || return 1
    [[ "$output" == *'"name": "Gamma", "bundle_id": "com.example.gamma", "source": "Homebrew", "uninstall_name": "gamma"'* ]] || return 1
    # Beta's path appears only in Alpha's block, so the split must stay exact.
    [[ "$output" == *'"name": "Beta", "bundle_id": "com.example.beta", "source": "App"'* ]]
}

@test "uninstall --list asks again for the other casks when Homebrew refuses an untrusted one" {
    run_list_mode_brew_case untrusted
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"rc=0"* ]] || return 1
    # Homebrew already answered for the refused cask, so it is not asked alone.
    [[ "$(grep '^info --cask' "$HOME/brew-calls")" == "info --cask alpha beta gamma"$'\n'"info --cask alpha gamma" ]] ||
        { cat "$HOME/brew-calls"; return 1; }
    [[ "$output" == *'"name": "Alpha", "bundle_id": "com.example.alpha", "source": "Homebrew", "uninstall_name": "alpha"'* ]] || return 1
    [[ "$output" == *'"name": "Gamma", "bundle_id": "com.example.gamma", "source": "Homebrew", "uninstall_name": "gamma"'* ]] || return 1
    [[ "$output" == *'"name": "Beta", "bundle_id": "com.example.beta", "source": "App"'* ]]
}

@test "uninstall --list falls back to per-token brew info when the batch cannot be split" {
    local mode
    for mode in unordered failed refuses-other; do
        run_list_mode_brew_case "$mode"
        [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
        [[ "$(list_mode_info_calls)" -eq 4 ]] || { echo "$mode"; cat "$HOME/brew-calls"; return 1; }
        [[ "$output" == *'"name": "Alpha", "bundle_id": "com.example.alpha", "source": "Homebrew"'* ]] || return 1
        [[ "$output" == *'"name": "Gamma", "bundle_id": "com.example.gamma", "source": "Homebrew"'* ]] || return 1
        [[ "$output" == *'"name": "Beta", "bundle_id": "com.example.beta", "source": "App"'* ]] || return 1
    done
}

@test "uninstall --list treats a timed-out batch as unknown and cancels on a signal" {
    run_list_mode_brew_case timeout
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"rc=0"* ]] || return 1
    [[ "$(list_mode_info_calls)" -eq 1 ]] || { cat "$HOME/brew-calls"; return 1; }
    [[ "$output" != *'"source": "Homebrew"'* ]] || return 1

    run_list_mode_brew_case signal
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"rc=130"* ]] || return 1
    [[ "$output" != *'"name": "Alpha"'* ]] || return 1
    [[ "$(list_mode_info_calls)" -eq 1 ]]
}

@test "uninstall list prefetch shares one split budget across chunks" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'BASH'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
_MOLE_BREW_BATCH_INFO_DIR="$HOME/info"
mkdir "$_MOLE_BREW_BATCH_INFO_DIR"
_MOLE_BREW_BATCH_LIST_READY=1
_MOLE_BREW_BATCH_LIST_RC=0
tokens=()
paths=()
for ((i = 1; i <= 24; i++)); do
    tokens+=("app$i")
    paths+=("/Applications/app$i.app")
done
_MOLE_BREW_BATCH_LIST=$(printf '%s\n' "${tokens[@]}")

_mole_brew_probe() {
    local duration="$1"
    shift 3
    printf '%s %s %s\n' "$duration" "$#" "$1" >> "$HOME/calls"
    local token title
    for token in "$@"; do
        title=$token
        [[ $token != app16 && $token != app24 ]] || title="new-$token"
        printf '==> %s: 1.0\n%s.app (App)\n' "$title" "$token"
    done
}
# Advance the caller's clock after accepting the first subgroup. This avoids
# sleeps and checks that later chunks cannot reset the optional retry budget.
eval "_test_original_$(declare -f _mole_brew_store_info_chunk)"
_mole_brew_store_info_chunk() {
    local rc=0
    _test_original__mole_brew_store_info_chunk "$@" || rc=$?
    if [[ $rc -eq 0 && $2 == app1 ]]; then
        SECONDS=$split_deadline
    fi
    return "$rc"
}

_mole_brew_prefetch_cask_info "${paths[@]}"
[[ $(wc -l < "$HOME/calls") -eq 3 ]] || { cat "$HOME/calls"; exit 1; }
grep -qx "$MOLE_TIMEOUT_PKG_LIST_SEC 16 app1" "$HOME/calls" || exit 1
grep -Eq "^[1-3] 8 app1$" "$HOME/calls" || exit 1
grep -qx "$MOLE_TIMEOUT_PKG_LIST_SEC 8 app17" "$HOME/calls" || exit 1
for token in "${tokens[@]:0:8}"; do
    [[ -f "$_MOLE_BREW_BATCH_INFO_DIR/ok/$token" ]] || exit 1
done
[[ ! -e "$_MOLE_BREW_BATCH_INFO_DIR/ok/app9" ]] || exit 1
[[ $(_mole_brew_cask_info app24) == *'app24.app (App)'* ]] || exit 1
BASH
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
}

@test "uninstall --list asks brew info once about a renamed cask two apps share" {
    mkdir -p "$HOME/Applications/Alpha.app" "$HOME/Applications/Beta.app" "$HOME/Other/Beta.app"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
_mole_brew_caskroom_roots() { return 0; }
brew() {
    printf '%s\n' "$*" >> "$HOME/brew-calls"
    local block_alpha block_beta
    block_alpha=$(printf '==> alpha: 1.0\n%s\n' "$HOME/Applications/Alpha.app")
    # Homebrew answers a renamed cask under its new token.
    block_beta=$(printf '==> beta-new (Beta): 2.0\n%s\n' "$HOME/Applications/Beta.app")
    case "$*" in
        "list --cask") printf '%s\n' alpha beta ;;
        "info --cask alpha") printf '%s\n' "$block_alpha" ;;
        "info --cask beta") printf '%s\n' "$block_beta" ;;
        "info --cask alpha beta") printf '%s\n\n%s\n' "$block_alpha" "$block_beta" ;;
        *) return 1 ;;
    esac
}
export -f brew
scan_applications() { printf '%s\n' "$HOME/fake-apps"; }
load_applications() {
    apps_data=(
        "0|$HOME/Applications/Alpha.app|Alpha|com.example.alpha|1KB|Today|1"
        "0|$HOME/Applications/Beta.app|Beta|com.example.beta|1KB|Today|1"
        "0|$HOME/Other/Beta.app|Beta|com.example.beta.copy|1KB|Today|1"
    )
    return 0
}
touch "$HOME/fake-apps"
rc=0
uninstall_list_apps || rc=$?
printf 'rc=%s\n' "$rc"
INNER

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"rc=0"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$(grep -cx 'info --cask beta' "$HOME/brew-calls")" -eq 1 ]] || { cat "$HOME/brew-calls"; return 1; }
    [[ "$output" == *'"name": "Alpha", "bundle_id": "com.example.alpha", "source": "Homebrew", "uninstall_name": "alpha"'* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *'"bundle_id": "com.example.beta", "source": "Homebrew", "uninstall_name": "beta"'* ]] || { printf '%s\n' "$output"; return 1; }
    # The reused answer names only the first copy, so the other stays a plain app.
    [[ "$output" == *'"bundle_id": "com.example.beta.copy", "source": "App"'* ]] || { printf '%s\n' "$output"; return 1; }
}

@test "a failed or timed-out per-token brew info is asked again, a remembered refusal is not" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'BASH'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
_MOLE_BREW_BATCH_INFO_DIR="$HOME/info"
mkdir -p "$_MOLE_BREW_BATCH_INFO_DIR/ok" "$_MOLE_BREW_BATCH_INFO_DIR/timeout" "$_MOLE_BREW_BATCH_INFO_DIR/refused"
: > "$_MOLE_BREW_BATCH_INFO_DIR/refused/denied"
_MOLE_BREW_BATCH_INFO_READY=1
_mole_brew_probe() {
    shift 3
    printf '%s\n' "$1" >> "$HOME/calls"
    case "$1" in
        broken) return 1 ;;
        slow) return 124 ;;
        *) printf '==> %s: 1.0\n' "$1" ;;
    esac
}
for token in broken broken slow slow fine fine denied; do
    rc=0
    _mole_brew_cask_info "$token" > /dev/null || rc=$?
    printf '%s=%s\n' "$token" "$rc"
done
printf 'broken_calls=%s slow_calls=%s fine_calls=%s\n' \
    "$(grep -cx broken "$HOME/calls")" "$(grep -cx slow "$HOME/calls")" "$(grep -cx fine "$HOME/calls")"
grep -qx denied "$HOME/calls" || echo "denied_not_asked"
[[ ! -e "$_MOLE_BREW_BATCH_INFO_DIR/ok/broken" && ! -e "$_MOLE_BREW_BATCH_INFO_DIR/ok/slow" ]] && echo "no_failed_entries"
BASH

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"broken=1"* && "$output" == *"slow=124"* && "$output" == *"fine=0"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"denied=1"$'\n'* && "$output" == *"denied_not_asked"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"broken_calls=2 slow_calls=2 fine_calls=1"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"no_failed_entries"* ]] || { printf '%s\n' "$output"; return 1; }
}

@test "brew_cask_token_app_names reads the app names an installed cask recorded" {
    local room="$HOME/token-caskroom"
    mkdir -p "$room/two-apps/.metadata" "$room/no-receipt" "$room/real-target/.metadata"
    printf '%s' '{"uninstall_artifacts":[{"uninstall":[{"quit":"com.example.one"}]},{"app":["One.app","Two.app"]},{"binary":["/usr/local/bin/one"]}]}' \
        > "$room/two-apps/.metadata/INSTALL_RECEIPT.json"
    printf '%s' '{"uninstall_artifacts":[{"app":["Linked.app"]}]}' > "$room/real-target/.metadata/INSTALL_RECEIPT.json"
    ln -s "$room/real-target" "$room/linked-token"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOM="$room" /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/brew.sh"
is_homebrew_available() { return 0; }
_mole_brew_caskroom_roots() { printf '%s\n' "$ROOM"; }
echo "TWO=$(brew_cask_token_app_names two-apps | tr '\n' ',')"
brew_cask_token_app_names no-receipt > "$HOME/no-receipt.out" || echo "NO_RECEIPT_RC=$?"
echo "NO_RECEIPT_OUT=$(cat "$HOME/no-receipt.out")"
brew_cask_token_app_names linked-token > /dev/null || echo "LINKED=refused"
brew_cask_token_app_names "../two-apps" > /dev/null || echo "TRAVERSAL=refused"
brew_cask_token_app_names "Two-Apps" > /dev/null || echo "UPPER=refused"
brew_cask_token_app_names missing-token > /dev/null || echo "MISSING=refused"
SCRIPT

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"TWO=One.app,Two.app,"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"NO_RECEIPT_RC=1"* && "$output" == *"NO_RECEIPT_OUT="$'\n'* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LINKED=refused"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"TRAVERSAL=refused"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"UPPER=refused"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"MISSING=refused"* ]] || { echo "$output"; return 1; }
}
