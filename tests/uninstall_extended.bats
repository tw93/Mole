#!/usr/bin/env bats

load helpers/common
load helpers/uninstall

setup_file() {
    mole_test_setup_home uninstall-extended-home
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
    export TERM="dumb"
    rm -rf "${HOME:?}"/*
    mkdir -p "$HOME"
}

assert_sibling_scan_debug_reason() {
    local scan_status="$1" expected="$2"
    run env HOME="$HOME/sibling-debug-$scan_status" PROJECT_ROOT="$PROJECT_ROOT" \
        SCAN_STATUS="$scan_status" MO_DEBUG=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
selected="$HOME/Applications/Selected.app"
mkdir -p "$selected/Contents"
printf '%s\n' '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.shared</string></dict></plist>' > "$selected/Contents/Info.plist"
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf 'com.example.shared\n'; }
official_uninstaller_vendor() { return 1; }
uninstall_live_bundle_has_other_install() {
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT="test-evidence"
    return "$SCAN_STATUS"
}
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
get_path_size_kb() { printf '1\n'; }
find_app_files() { : > "$HOME/unexpected-discovery"; return 99; }
find_app_system_files() { : > "$HOME/unexpected-system"; return 99; }
discover_login_item_helper_bundle_ids() { return 0; }
calculate_total_size() { printf '0\n'; }
has_sensitive_data() { return 1; }
selected_apps=("0|$selected|Selected|com.example.shared|0|Never")
running_apps=() sudo_apps=() brew_cask_apps=() blocked_apps=()
manual_removal_apps=() app_details=() total_estimated_size=0
_batch_scan_app_details
[[ ${#app_details[@]} -eq 1 ]] || exit 1
IFS='|' read -r _ stored_path stored_bundle _ stored_related _ _ _ _ _ _ _ _ stored_guard _ \
    stored_original stored_fingerprint _ <<< "${app_details[0]}"
[[ "$stored_path" == "$selected" && "$stored_bundle" == unknown ]] || exit 1
[[ "$stored_guard" == guard_login && "$stored_original" == com.example.shared ]] || exit 1
[[ "$stored_fingerprint" == "$(printf test-evidence | base64 | tr -d '\n')" && -z "$stored_related" ]] || exit 1
[[ ! -e "$HOME/unexpected-discovery" && ! -e "$HOME/unexpected-system" && ! -e "$HOME/unexpected-login" ]] || exit 1
printf 'BUNDLE_ONLY_PLAN\n'
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *BUNDLE_ONLY_PLAN* ]] || return 1
    [[ "$output" == *"$expected"* ]] || { echo "$output"; return 1; }
    if [[ "$scan_status" != 0 ]]; then
        [[ "$output" != *"shared with a live sibling"* ]] || return 1
    fi
}


assert_time_machine_batch_plan() {
    local status output
    run env HOME="$HOME/snapshot-plan" PROJECT_ROOT="$PROJECT_ROOT" BATCH_CASE="$1" /bin/bash --noprofile --norc <<'EOF_ROOT'
set -euo pipefail
export MOLE_TEST_NO_AUTH=1 TERM=dumb
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
# Bounded helpers only invoke fixture find/plutil/stat; no authorization or sink.
run_with_timeout() { shift; "$@"; }
pkg_receipt_nonstandard_app_paths() { :; }
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/Volumes"
snapshots="$HOME/Volumes/com.apple.TimeMachine.localsnapshots"
mkdir -p "$snapshots"
chmod 000 "$snapshots"
trap 'chmod 700 "$snapshots"' EXIT
stat() {
    if [[ "$1" == -f && "$2" == '%u:%d' ]]; then
        printf '0:42\n0:42\n'
    else
        /usr/bin/stat "$@"
    fi
}
# Mole calls BSD stat through STAT_BSD; point it at the fixture stub.
STAT_BSD=stat

export MO_DEBUG=1
mkdir -p "$HOME/selected/Chosen.app/Contents" "$HOME/Library/Preferences"
for app in "$HOME/selected/Chosen.app"; do
    printf '%s\n' '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.shared</string></dict></plist>' > "$app/Contents/Info.plist"
done
printf 'survivor data\n' > "$HOME/Library/Preferences/com.example.shared.plist"
_MOLE_UNINSTALL_LIVE_APP_ROOTS=()
app_path="$HOME/selected/Chosen.app"
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf 'com.example.shared\n'; }
official_uninstaller_vendor() { return 1; }
uninstall_bundle_id_has_surviving_sibling() { return 1; }
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
get_path_size_kb() { printf '1\n'; }
calculate_total_size() { printf '0\n'; }
find_app_files() {
    printf 'discovery\n' >> "$HOME/unexpected-discovery"
    printf '%s\n' "$HOME/Library/Preferences/com.example.shared.plist"
}
find_app_system_files() { :; }
get_diagnostic_report_paths_for_app() { :; }
discover_login_item_helper_bundle_ids() { :; }
has_sensitive_data() { return 1; }
selected_apps=("0|$app_path|Chosen|com.example.shared|0|Never")
running_apps=() sudo_apps=() brew_cask_apps=() blocked_apps=() manual_removal_apps=() app_details=() total_estimated_size=0
_batch_scan_app_details
[[ ${#app_details[@]} -eq 1 ]] || exit 1
IFS='|' read -r stored_name stored_path stored_id stored_size stored_related stored_system stored_sensitive stored_sudo stored_brew stored_cask stored_diag stored_review stored_login stored_guard rest <<< "${app_details[0]}"
printf 'PREVIEW_ID=%s GUARD=%s RELATED=%s\n' "$stored_id" "$stored_guard" "$stored_related"
[[ "$stored_id" == com.example.shared && "$stored_guard" != guard_login && -n "$stored_related" && -z "$stored_system" ]] || exit 1
[[ -s "$HOME/unexpected-discovery" ]] || exit 1
if [[ "$BATCH_CASE" == new-sibling ]]; then
    mkdir -p "$HOME/Volumes/External/Survivor.app/Contents"
    cp "$app_path/Contents/Info.plist" "$HOME/Volumes/External/Survivor.app/Contents/Info.plist"
fi
# Invoke the production final installation recheck, but replace every mutation.
stop_launch_services() { printf 'app-only teardown\n' >> "$HOME/teardown"; }
unregister_app_bundle() { :; }
remove_login_item() { :; }
force_kill_app() { :; }
bootout_login_item_helpers() { [[ -z "$1" ]] && return 0; printf 'unexpected-helper\n' >> "$HOME/forbidden"; return 99; }
remove_file_list() {
    [[ -z "$1" ]] && return 0
    [[ "$BATCH_CASE" == allowed && "$1" == "$HOME/Library/Preferences/com.example.shared.plist" && "$2" == false && "$3" == com.example.shared ]] || return 99
    printf '%s\n' "$1" >> "$HOME/leftover-sink-attempt"
}
mole_delete() {
    [[ "$1" == "$HOME/selected/Chosen.app" && "$2" == false && -n "${3:-}" ]] || return 99
    printf '%s\n' "$1" >> "$HOME/app-sink-attempt"
    return 0
}
success_count=0 failed_count=0 brew_apps_removed=0 total_size_freed=0 files_cleaned=0 total_items=0
failed_items=() success_items=() success_dock_targets=() system_extension_warning_apps=()
review_only_system_leftovers=() review_only_system_leftover_keys=() running_at_uninstall_apps=()
rc=0
_batch_execute_removals || rc=$?
printf 'FINAL_RC=%s SUCCESS=%s FAILED=%s\n' "$rc" "$success_count" "$failed_count"
[[ $rc -eq 0 ]] || exit 1
if [[ "$BATCH_CASE" == allowed ]]; then
    [[ $success_count -eq 1 && $failed_count -eq 0 && -s "$HOME/app-sink-attempt" && -s "$HOME/leftover-sink-attempt" ]] || exit 1
else
    [[ $success_count -eq 0 && $failed_count -eq 1 && ! -e "$HOME/app-sink-attempt" && ! -e "$HOME/leftover-sink-attempt" ]] || exit 1
fi
[[ ! -e "$HOME/forbidden" && -f "$HOME/Library/Preferences/com.example.shared.plist" && -d "$HOME/selected/Chosen.app" ]] || exit 1
printf 'TIME_MACHINE_PLAN_VERIFIED_WITHOUT_REAL_DELETION\n'
EOF_ROOT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *TIME_MACHINE_PLAN_VERIFIED_WITHOUT_REAL_DELETION* ]] || return 1
}


@test "remove_mole preserves unrelated commands named mo and mole without executing them" {
    local iso="$BATS_TEST_TMPDIR/foreign-remove"
    mkdir -p "$iso/.local/bin"
    for name in mo mole; do
        # shellcheck disable=SC2016 # The fixture script expands its own HOME.
        printf '%s\n' '#!/bin/bash' 'touch "$HOME/EXECUTED"' > "$iso/.local/bin/$name"
        chmod +x "$iso/.local/bin/$name"
    done
    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
remove_mole true
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"Would remove: $iso/.local/bin/"* ]] || return 1
    [ ! -e "$iso/EXECUTED" ] || return 1
    [ -f "$iso/.local/bin/mo" ] || return 1
    [ -f "$iso/.local/bin/mole" ]
}

@test "remove_mole deletes manual binaries and caches but keeps the operation logs" {
    mkdir -p "$HOME/.local/bin"
    cp "$PROJECT_ROOT/mole" "$HOME/.local/bin/mole"
    cp "$PROJECT_ROOT/mo" "$HOME/.local/bin/mo"
    mkdir -p "$HOME/.config/mole" "$HOME/.cache/mole" "$HOME/Library/Logs/mole"
    echo "protected-entry" > "$HOME/.config/mole/whitelist"
    echo "[2026-10-16 09:00:00] [clean] REMOVED /tmp/x (1KB)" > "$HOME/Library/Logs/mole/operations.log"
    printf '2026-10-16T09:00:00+0800\ttrash\t1\tok\t/tmp/x\n' > "$HOME/Library/Logs/mole/deletions.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
rm() {
    local -a flags=()
    local -a paths=()
    local arg
    for arg in "$@"; do
        if [[ "$arg" == -* ]]; then
            flags+=("$arg")
        else
            paths+=("$arg")
        fi
    done
    local path
    for path in "${paths[@]}"; do
        if [[ "$path" == "$HOME" || "$path" == "$HOME/"* ]]; then
            /bin/rm "${flags[@]}" "$path"
        fi
    done
    return 0
}
sudo() {
    if [[ "$1" == "rm" ]]; then
        shift
        rm "$@"
        return 0
    fi
    return 0
}
export -f start_inline_spinner stop_inline_spinner rm sudo
printf '\n' | "$PROJECT_ROOT/mole" remove
EOF

    [ "$status" -eq 0 ]
    [ ! -f "$HOME/.local/bin/mole" ] || return 1
    [ ! -f "$HOME/.local/bin/mo" ] || return 1
    [ ! -d "$HOME/.config/mole" ] || return 1
    [ ! -d "$HOME/.cache/mole" ] || return 1
    # The audit logs are the only record of what Mole removed, and Mole Mac
    # reads the same folder; removing the CLI must not erase them.
    grep -Fq "REMOVED /tmp/x" "$HOME/Library/Logs/mole/operations.log" || return 1
    grep -Fq "/tmp/x" "$HOME/Library/Logs/mole/deletions.log" || return 1
    [[ "$output" == *"Library/Logs/mole (kept, operation history)"* ]] || return 1
    # Config is user-authored state and must survive in the Trash (#1346).
    [ -f "$HOME/.Trash/mole-config/whitelist" ] || return 1
}

@test "remove_mole removes a legacy launcher and its symlink alias" {
    local iso="$BATS_TEST_TMPDIR/legacy-remove"
    mkdir -p "$iso/.local/bin"
    # Released V1.10.0 used this header and the pre-core common.sh location.
    cat > "$iso/.local/bin/mole" <<'EOF'
#!/bin/bash
# Mole - Main Entry Point
source "$SCRIPT_DIR/lib/common.sh"
VERSION="1.10.0"
EOF
    ln -s mole "$iso/.local/bin/mo"
    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
drain_pending_input() { :; }
remove_mole false < <(printf '\n')
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$iso/.local/bin/mole" ] || return 1
    [ ! -L "$iso/.local/bin/mo" ]
}

@test "remove_mole rechecks launcher ownership after confirmation" {
    local iso="$BATS_TEST_TMPDIR/changed-remove"
    mkdir -p "$iso/.local/bin"
    cp "$PROJECT_ROOT/mole" "$iso/.local/bin/mole"
    cp "$PROJECT_ROOT/mo" "$iso/.local/bin/mo"
    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
drain_pending_input() { printf '%s\n' '#!/bin/bash' '# unrelated replacement' > "$HOME/.local/bin/mo"; }
remove_mole false < <(printf '\n')
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$iso/.local/bin/mole" ] || return 1
    grep -q 'unrelated replacement' "$iso/.local/bin/mo"
}

# Dry-run remove_mole against a fixture HOME in the UTF-8 locale a macOS
# Terminal gives users. Leaves the result in $status and $output.
remove_dry_run_utf8() {
    run env HOME="$1" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
remove_mole true
EOF
}

@test "remove_mole lists a launcher installed under a non-ASCII config path (UTF-8 locale)" {
    # U+4E09 and U+00C9 carry UTF-8 continuation bytes in 0x80-0x9F, which bash
    # 3.2 printf %q writes in a UTF-8 locale as a raw lead byte plus a \NNN
    # escape. The pinned line was then invalid UTF-8 and awk refused the whole
    # launcher, so remove kept mole and still reported success. The ASCII case
    # is the control.
    local name iso config_dir launcher pinned loc
    for name in ascii utf8; do
        iso="$BATS_TEST_TMPDIR/pin-$name"
        mkdir -p "$iso/source" "$iso/.local/bin"
        cp "$PROJECT_ROOT/mole" "$PROJECT_ROOT/mo" "$iso/source/"
        if [[ "$name" == utf8 ]]; then
            config_dir="$iso/三/É"
        else
            config_dir="$iso/config"
        fi
        mkdir -p "$config_dir"

        run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" PIN_CONFIG="$config_dir" \
            LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mole_source_installer
SOURCE_DIR="$HOME/source"
INSTALL_DIR="$HOME/.local/bin"
CONFIG_DIR="$PIN_CONFIG"
mkdir -p "$CONFIG_DIR/bin" "$CONFIG_DIR/lib"
resolve_source_dir() { :; }
needs_sudo() { return 1; }
maybe_sudo() { "$@"; }
download_binary() { return 0; }
install_files
EOF
        [ "$status" -eq 0 ] || { echo "install failed ($name): $output"; return 1; }

        launcher="$iso/.local/bin/mole"
        [ "$(LC_ALL=C grep -c '^SCRIPT_DIR=' "$launcher")" -eq 1 ] || return 1
        # The pinned line stays pure ASCII, so no locale can misread it.
        LC_ALL=C /usr/bin/awk '/^SCRIPT_DIR=/ { if ($0 ~ /[^ -~]/) bad = 1 } END { exit bad }' "$launcher" ||
            { echo "pinned line is not ASCII ($name)"; return 1; }
        # The launcher still resolves the exact directory, in either locale.
        pinned=$(LC_ALL=C /usr/bin/awk '/^SCRIPT_DIR=/ { print; exit }' "$launcher")
        for loc in en_US.UTF-8 C; do
            # shellcheck disable=SC2016  # The child shell expands these from its environment.
            run env LC_ALL="$loc" PINNED="$pinned" /bin/bash --noprofile --norc -c 'eval "$PINNED"; printf "%s" "$SCRIPT_DIR"'
            [ "$status" -eq 0 ] || return 1
            [ "$output" == "$config_dir" ] || { echo "pin resolved to '$output' ($name, $loc)"; return 1; }
        done

        remove_dry_run_utf8 "$iso"
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"Would remove: $iso/.local/bin/mole"* ]] || { echo "mole not listed ($name): $output"; return 1; }
        [[ "$output" == *"Would remove: $iso/.local/bin/mo"* ]] || return 1
    done
}

@test "remove_mole recognizes a launcher already pinned with invalid UTF-8 (UTF-8 locale)" {
    # Launchers pinned by a UTF-8 printf %q keep this hybrid on disk until their
    # next update, so recognition cannot depend on the installer fix. The plain
    # pin is the control.
    local name iso
    for name in plain hybrid; do
        iso="$BATS_TEST_TMPDIR/hybrid-$name"
        mkdir -p "$iso/.local/bin"
        {
            printf '%s\n' '#!/bin/bash' '# Mole - Main CLI entrypoint.'
            if [[ "$name" == hybrid ]]; then
                # shellcheck disable=SC2016 # The pinned line is data, not an expansion.
                printf 'SCRIPT_DIR=$'\''%s/\344\270\\211'\''\n' "$iso"
            else
                printf 'SCRIPT_DIR=%s/config\n' "$iso"
            fi
            # shellcheck disable=SC2016  # The launcher expands $SCRIPT_DIR when it runs.
            printf '%s\n' 'source "$SCRIPT_DIR/lib/core/common.sh"' 'VERSION="1.59.0"'
        } > "$iso/.local/bin/mole"

        remove_dry_run_utf8 "$iso"
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"Would remove: $iso/.local/bin/mole"* ]] || { echo "mole not listed ($name): $output"; return 1; }
    done
}

@test "remove_mole preserves custom config and unrelated default settings (#1589)" {
    local iso="$HOME/custom-remove"
    mkdir -p "$iso/.local/bin" "$iso/.local/lib/core" "$iso/.local/lib/python3"
    mkdir -p "$iso/.config/mole"
    cp "$PROJECT_ROOT/mole" "$iso/.local/bin/mole"
    cp "$PROJECT_ROOT/mo" "$iso/.local/bin/mo"
    touch "$iso/.local/lib/core/common.sh" "$iso/.local/install_channel"
    echo foreign > "$iso/.local/bin/other-tool"
    echo foreign > "$iso/.local/lib/python3/user-data"
    echo custom > "$iso/.local/whitelist"
    echo default > "$iso/.config/mole/whitelist"

    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" MOLE_TEST_MODE=1 \
        MOLE_CONFIG_DIR="$iso/.local" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
printf '\n' | "$PROJECT_ROOT/mole" remove
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$iso/.local/bin/other-tool" ] || return 1
    [ -f "$iso/.local/lib/python3/user-data" ] || return 1
    [ -f "$iso/.local/whitelist" ] || return 1
    [ -f "$iso/.config/mole/whitelist" ] || return 1
    [ ! -e "$iso/.local/bin/mole" ] || return 1
    [[ "$output" == *"$iso/.local (kept for manual review)"* ]]
}

@test "remove_mole custom config preview never promises a whole-directory move (#1589)" {
    local iso="$HOME/custom-preview"
    local custom="$iso/Library/Application Support/mole"
    mkdir -p "$iso/.local/bin" "$custom/lib/core" "$iso/.config/mole"
    cp "$PROJECT_ROOT/mole" "$iso/.local/bin/mole"
    touch "$custom/lib/core/common.sh"
    echo custom > "$custom/whitelist"
    echo default > "$iso/.config/mole/whitelist"

    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" MOLE_TEST_MODE=1 \
        MOLE_CONFIG_DIR="$custom" /bin/bash "$PROJECT_ROOT/mole" remove --dry-run

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"$custom (kept for manual review)"* ]] || return 1
    [[ "$output" != *"Would move to Trash:"* ]] || return 1
    [ -f "$iso/.local/bin/mole" ] || return 1
    [ -f "$custom/whitelist" ] || return 1
    [ -f "$iso/.config/mole/whitelist" ]
}

@test "remove config resolution distinguishes pinned installs from source and Homebrew" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/remove.sh"
is_homebrew_install() { return 1; }
unset MOLE_CONFIG_DIR
SCRIPT_PATH="$PROJECT_ROOT/mole"
SCRIPT_DIR="$PROJECT_ROOT"
printf 'SOURCE=%s\n' "$(_remove_config_dir)"
SCRIPT_PATH="$HOME/.local/bin/mole"
SCRIPT_DIR="$HOME/custom-config"
printf 'CUSTOM=%s\n' "$(_remove_config_dir)"
SCRIPT_PATH="$HOME/custom-config/mole"
printf 'COLOCATED=%s\n' "$(_remove_config_dir)"
is_homebrew_install() { return 0; }
printf 'BREW=%s\n' "$(_remove_config_dir)"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SOURCE=$HOME/.config/mole"* ]] || return 1
    [[ "$output" == *"CUSTOM=$HOME/custom-config"* ]] || return 1
    [[ "$output" == *"COLOCATED=$HOME/custom-config"* ]] || return 1
    [[ "$output" == *"BREW=$HOME/.config/mole"* ]]
}

@test "remove_mole dry-run keeps manual binaries and caches" {
    mkdir -p "$HOME/.local/bin"
    cp "$PROJECT_ROOT/mole" "$HOME/.local/bin/mole"
    cp "$PROJECT_ROOT/mo" "$HOME/.local/bin/mo"
    mkdir -p "$HOME/.config/mole" "$HOME/.cache/mole" "$HOME/Library/Logs/mole"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
export -f start_inline_spinner stop_inline_spinner
printf '\n' | "$PROJECT_ROOT/mole" remove --dry-run
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"DRY RUN MODE"* ]] || return 1
    [ -f "$HOME/.local/bin/mole" ]
    [ -f "$HOME/.local/bin/mo" ]
    [ -d "$HOME/.config/mole" ]
    [ -d "$HOME/.cache/mole" ]
    [ -d "$HOME/Library/Logs/mole" ]
    [[ "$output" == *"Library/Logs/mole (kept, operation history)"* ]] || return 1
    [[ "$output" != *"Would remove: $HOME/Library/Logs/mole"* ]] || return 1
}

@test "remove_mole test mode ignores PATH installs outside test HOME" {
    mkdir -p "$HOME/.local/bin" "$HOME/.config/mole" "$HOME/.cache/mole" "$HOME/Library/Logs/mole"
    cp "$PROJECT_ROOT/mole" "$HOME/.local/bin/mole"
    cp "$PROJECT_ROOT/mo" "$HOME/.local/bin/mo"

    # Executable genuine launchers first on PATH: empty or non-executable files
    # are invisible to command -v, so they could not tell a skipped lookup from
    # a lookup whose result was ignored.
    fake_global_bin="$(mktemp -d "${BATS_TEST_DIRNAME}/tmp-remove-path.XXXXXX")"
    cp "$PROJECT_ROOT/mole" "$fake_global_bin/mole"
    cp "$PROJECT_ROOT/mo" "$fake_global_bin/mo"
    chmod +x "$fake_global_bin/mole" "$fake_global_bin/mo"
    cat > "$fake_global_bin/brew" << 'EOF'
#!/bin/bash
exit 0
EOF
    chmod +x "$fake_global_bin/brew"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$fake_global_bin:/usr/bin:/bin" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
export -f start_inline_spinner stop_inline_spinner
printf '\n' | "$PROJECT_ROOT/mole" remove --dry-run
EOF

    rm -rf "$fake_global_bin"

    [ "$status" -eq 0 ]
    [[ "$output" == *"$HOME/.local/bin/mole"* ]] || return 1
    [[ "$output" == *"$HOME/.local/bin/mo"* ]] || return 1
    [[ "$output" != *"$fake_global_bin/mole"* ]] || return 1
    [[ "$output" != *"$fake_global_bin/mo"* ]] || return 1
    [[ "$output" != *"brew uninstall --force mole"* ]]
}

@test "remove_mole PATH discovery lists genuine launchers and never foreign commands" {
    # Outside test mode command -v feeds the preview. A foreign executable named
    # mo or mole that wins the PATH lookup must be neither listed nor run, and a
    # genuine launcher in a directory no fallback path covers is the control.
    local iso="$BATS_TEST_TMPDIR/path-discovery"
    local foreign="$iso/foreign-bin" genuine="$iso/genuine-bin"
    local name first_on_path lookup_path
    mkdir -p "$iso" "$foreign" "$genuine"
    for name in mo mole; do
        # shellcheck disable=SC2016 # The fixture script expands its own HOME.
        printf '%s\n' '#!/bin/bash' 'touch "$HOME/EXECUTED"' > "$foreign/$name"
        chmod +x "$foreign/$name"
        cp "$PROJECT_ROOT/$name" "$genuine/$name"
        chmod +x "$genuine/$name"
    done

    for first_on_path in foreign genuine; do
        if [[ "$first_on_path" == foreign ]]; then
            lookup_path="$foreign:$genuine:/usr/bin:/bin"
        else
            lookup_path="$genuine:$foreign:/usr/bin:/bin"
        fi
        run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" PATH="$lookup_path" \
            MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
is_homebrew_install() { return 1; }
brew_mole_formula_installed() { return 1; }
remove_mole true
EOF
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [ ! -e "$iso/EXECUTED" ] || { echo "foreign command ran ($first_on_path first)"; return 1; }
        [[ "$output" != *"Would remove: $foreign/"* ]] || { echo "foreign listed ($first_on_path first): $output"; return 1; }
        if [[ "$first_on_path" == genuine ]]; then
            [[ "$output" == *"Would remove: $genuine/mole"* ]] || { echo "genuine mole not listed: $output"; return 1; }
            printf '%s\n' "$output" | grep -Eq "Would remove: $genuine/mo([^l]|\$)" || { echo "genuine mo not listed: $output"; return 1; }
        fi
    done
}

@test "match_apps_by_name finds exact match case-insensitively" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/TestApp.app|TestApp|com.example.TestApp|1.2 GB|1000000|1258291"
	"1001|$HOME/Applications/TestApp2.app|TestApp2|com.example.TestApp2|500 MB|1000001|512000"
	"1002|$HOME/Applications/TestApp3.app|TestApp3|com.example.TestApp3|300 MB|1000002|307200"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "testapp"
echo "count=${#selected_apps[@]}"
echo "match=${selected_apps[0]}"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"count=1"* ]] || return 1
    [[ "$output" == *"TestApp"* ]]
}

@test "match_apps_by_name finds by directory name" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1002|$HOME/Applications/TestApp.app|Test Application|com.example.TestApp|300 MB|1000002|307200"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "TestApp"
echo "count=${#selected_apps[@]}"
echo "match=${selected_apps[0]}"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"count=1"* ]] || return 1
    [[ "$output" == *"Test Application"* ]]
}

@test "match_apps_by_name prefers an exact mixed-case bundle basename" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/Foo.APP|Different Display Name|com.example.Foo|1 MB|1000000|1024"
	"1001|$HOME/Applications/Foo Bar.app|Foo Bar|com.example.FooBar|1 MB|1000001|1024"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "Foo"
echo "count=${#selected_apps[@]}"
echo "match=${selected_apps[0]}"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"count=1"* ]] || return 1
    [[ "$output" == *"/Foo.APP|"* ]] || return 1
    [[ "$output" != *"/Foo Bar.app|"* ]]
}

@test "match_apps_by_name selects none of several apps an exact name fits" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/Comet Apps.localized/Postman.app|Postman|ai.perplexity.comet.app.Default-aaaa|2 MB|1000000|2048"
	"1001|$HOME/Applications/Chrome Apps.localized/Postman.app|Postman|com.google.Chrome.app.Default-aaaa|2 MB|1000001|2048"
	"1002|/Applications/Postman.app|Postman|com.postmanlabs.mac|323 MB|1000002|330752"
	"1003|/Applications/Postman Agent.app|Postman Agent|com.postmanlabs.agent|90 MB|1000003|92160"
)
mole_terminal_safe_text() { printf '%s' "$1"; }
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "Postman"
echo "count=${#selected_apps[@]}"
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"count=0"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"'Postman' matches 3 applications; skipping this name"* ]] || return 1
    [[ "$output" == *"Comet Apps.localized/Postman.app"* ]] || return 1
    [[ "$output" == *"Chrome Apps.localized/Postman.app"* ]] || return 1
    [[ "$output" == *"  /Applications/Postman.app"* ]] || return 1
    [[ "$output" != *"Postman Agent.app"* ]]
}

@test "match_apps_by_name takes the one app a path names among same-named apps" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|/Applications/Pages Creator Studio.app|Pages|com.apple.Pages|600 MB|1000000|614400"
	"1001|/Applications/Pages.app|Pages|com.apple.iWork.Pages|460 MB|1000001|471040"
)
mole_terminal_safe_text() { printf '%s' "$1"; }
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "Pages"
echo "by_name=${#selected_apps[@]}"
match_apps_by_name "/Applications/Pages.app"
echo "by_path=${#selected_apps[@]}|${selected_apps[0]-}"
match_apps_by_name "/Applications/Pages.app/"
echo "trailing_slash=${#selected_apps[@]}|${selected_apps[0]-}"
match_apps_by_name "/Applications/Pages.app" "/Applications/Pages.app"
echo "repeated=${#selected_apps[@]}"
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"by_name=0"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"or pass one of these paths"* ]] || return 1
    [[ "$output" == *"by_path=1|1001|/Applications/Pages.app|"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"trailing_slash=1|1001|/Applications/Pages.app|"* ]] || return 1
    [[ "$output" == *"repeated=1"* ]]
}

@test "match_apps_by_name never takes a path query as a name or substring" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|/Applications/Pages.app|Pages|com.apple.iWork.Pages|460 MB|1000000|471040"
	"1001|/Applications/AC-DC Live.app|AC/DC Live|com.example.acdc|10 MB|1000001|10240"
)
mole_terminal_safe_text() { printf '%s' "$1"; }
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "/Applications/Page"
echo "prefix=${#selected_apps[@]}"
match_apps_by_name "/Pages"
echo "slash_name=${#selected_apps[@]}"
match_apps_by_name "AC/DC"
echo "name_with_slash=${#selected_apps[@]}|${selected_apps[0]-}"
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"prefix=0"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"No installed application at '/Applications/Page'"* ]] || return 1
    [[ "$output" == *"slash_name=0"* ]] || return 1
    [[ "$output" == *"name_with_slash=1|1001|"* ]]
}

@test "match_apps_by_name resolves relative, home and symlinked paths to the listed bundle" {
    local apps_dir
    mkdir -p "$HOME/Apps/Real Tool.app/Contents"
    ln -s "$HOME/Apps/Real Tool.app" "$HOME/Linked Tool.app"
    apps_dir=$(cd -P "$HOME/Apps" && pwd -P)
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APPS_DIR="$apps_dir" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$APPS_DIR/Real Tool.app|Real Tool|com.example.real|1 MB|1000000|1024"
	"1001|/Applications/Real Tool Pro.app|Real Tool Pro|com.example.realpro|1 MB|1000001|1024"
)
mole_terminal_safe_text() { printf '%s' "$1"; }
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
cd "$HOME/Apps"
match_apps_by_name "./Real Tool.app"
echo "relative=${#selected_apps[@]}|${selected_apps[0]-}"
cd /
match_apps_by_name "~/Linked Tool.app"
echo "home_symlink=${#selected_apps[@]}|${selected_apps[0]-}"
match_apps_by_name "$HOME/Missing Tool.app"
echo "missing=${#selected_apps[@]}"
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"relative=1|1000|$apps_dir/Real Tool.app|"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"home_symlink=1|1000|$apps_dir/Real Tool.app|"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"missing=0"* ]]
}

@test "match_apps_by_name takes an unquoted path with spaces as one path" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|/Applications/Pages.app|Pages|com.apple.iWork.Pages|460 MB|1000000|471040"
	"1001|/Applications/Pages Creator Studio.app|Pages|com.apple.Pages|600 MB|1000001|614400"
	"1002|/Applications/Creator Tools.app|Creator Tools|com.example.creator|5 MB|1000002|5120"
)
mole_terminal_safe_text() { printf '%s' "$1"; }
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "/Applications/Pages" "Creator" "Studio.app"
echo "count=${#selected_apps[@]}|${selected_apps[0]-}"
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"count=1|1001|/Applications/Pages Creator Studio.app|"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" != *"Creator Tools"* ]]
}

@test "match_apps_by_name does not match trailing words of an unquoted missing path (#2581)" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|/Applications/Pages.app|Pages|com.apple.iWork.Pages|460 MB|1000000|471040"
	"1001|/Applications/Pages Creator Studio.app|Pages|com.apple.Pages|600 MB|1000001|614400"
	"1002|/Applications/Creator Tools.app|Creator Tools|com.example.creator|5 MB|1000002|5120"
)
mole_terminal_safe_text() { printf '%s' "$1"; }
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "/Applications/Page" "Creator" "Studio.app"
echo "missing_abs=${#selected_apps[@]}"
match_apps_by_name "~/Missing" "Creator" "Tool.app"
echo "missing_home=${#selected_apps[@]}"
match_apps_by_name "/Applications/Pages.app" "Creator Tools"
echo "mixed_valid=${#selected_apps[@]}|${selected_apps[0]-}::${selected_apps[1]-}"
match_apps_by_name "/Applications/Missing.app/" "Creator Tools"
echo "mixed_missing=${#selected_apps[@]}|${selected_apps[0]-}"
match_apps_by_name "/Applications/Page" "/Applications/Pages.app"
echo "two_paths=${#selected_apps[@]}|${selected_apps[0]-}"
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"No installed application at '/Applications/Page Creator Studio.app'"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"missing_abs=0"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"No installed application at '~/Missing Creator Tool.app'"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"missing_home=0"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"mixed_valid=2|1000|/Applications/Pages.app|"*"::1002|/Applications/Creator Tools.app|"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"No installed application at '/Applications/Missing.app/'"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"mixed_missing=1|1002|/Applications/Creator Tools.app|"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"No installed application at '/Applications/Page'"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"two_paths=1|1000|/Applications/Pages.app|"* ]]
}

@test "match_apps_by_name selects none of several apps a joined multi-word name fits" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/Chrome Apps.localized/Visual Studio Code.app|Visual Studio Code|com.google.Chrome.app.Default-bbbb|2 MB|1000000|2048"
	"1001|/Applications/Visual Studio Code.app|Visual Studio Code|com.microsoft.VSCode|400 MB|1000001|409600"
	"1002|/Applications/Visual Studio Code - Insiders.app|Visual Studio Code - Insiders|com.microsoft.VSCodeInsiders|400 MB|1000002|409600"
)
mole_terminal_safe_text() { printf '%s' "$1"; }
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "Visual" "Studio" "Code"
echo "count=${#selected_apps[@]}"
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"count=0"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"'Visual Studio Code' matches 2 applications; skipping this name"* ]] || return 1
    [[ "$output" != *"Insiders.app"* ]]
}

@test "match_apps_by_name keeps the other names when one name is ambiguous" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/Chrome Apps.localized/Postman.app|Postman|com.google.Chrome.app.Default-aaaa|2 MB|1000000|2048"
	"1001|/Applications/Postman.app|Postman|com.postmanlabs.mac|323 MB|1000001|330752"
	"1002|/Applications/Zed.app|Zed|dev.zed.Zed|186 MB|1000002|190464"
)
mole_terminal_safe_text() { printf '%s' "$1"; }
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "Postman" "Zed"
echo "count=${#selected_apps[@]}"
echo "match=${selected_apps[0]}"
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"count=1"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"match=1002|/Applications/Zed.app|"* ]] || return 1
    [[ "$output" == *"'Postman' matches 2 applications; skipping this name"* ]]
}

@test "match_apps_by_name warns on no match" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/TestApp.app|TestApp|com.example.TestApp|1.2 GB|1000000|1258291"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "nonexistent"
echo "count=${#selected_apps[@]}"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Warning: No application found matching 'nonexistent'"* ]] || return 1
    [[ "$output" == *"count=0"* ]]
}

@test "match_apps_by_name matches names holding glob characters as written" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
apps_data=(
	"1000|/Applications/Example [Beta].app|Example [Beta]|com.example.beta|1 MB|1000000|1024"
	"1001|/Applications/Ask Me?.app|Ask Me?|com.example.ask|1 MB|1000001|1024"
	"1002|/Applications/Star*Tool.app|Star*Tool|com.example.star|1 MB|1000002|1024"
	"1003|/Applications/Back\Slash.app|Back\Slash|com.example.back|1 MB|1000003|1024"
	"1004|/Applications/Example X.app|Example X|com.example.x|1 MB|1000004|1024"
)
selected_apps=()
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
for query in 'Example [Beta]' 'ask me?' 'Star*Tool' 'Back\Slash' '[Beta]' 'Ex*' 'Example ?'; do
    selected_apps=()
    match_apps_by_name "$query" > /dev/null
    names=""
    for app in "${selected_apps[@]+"${selected_apps[@]}"}"; do
        IFS='|' read -r _ _ name _ <<< "$app"
        names+="<$name>"
    done
    printf '%s=%s\n' "$query" "$names"
done
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    # Whole lines, so one query's result cannot satisfy another's. Ex* and
    # Example ? stay literal: no wildcard reaches Example X.
    local expected
    expected='Example [Beta]=<Example [Beta]>
ask me?=<Ask Me?>
Star*Tool=<Star*Tool>
Back\Slash=<Back\Slash>
[Beta]=<Example [Beta]>
Ex*=
Example ?='
    [ "$output" = "$expected" ] || { printf '%s\n' "$output"; return 1; }
}

@test "match_apps_by_name prints a backslash in an unmatched name as typed" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
apps_data=(
	"1000|$HOME/Applications/TestApp.app|TestApp|com.example.TestApp|1.2 GB|1000000|1258291"
)
selected_apps=()
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name 'No\cMatch'
echo "done"
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"Warning: No application found matching 'No\\cMatch'"$'\n'"done"* ]]
}

@test "match_apps_by_name handles multiple app names" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/TestApp.app|TestApp|com.example.TestApp|1.2 GB|1000000|1258291"
	"1001|$HOME/Applications/TestApp2.app|TestApp2|com.example.TestApp2|500 MB|1000001|512000"
	"1002|$HOME/Applications/TestApp3.app|TestApp3|com.example.TestApp3|300 MB|1000002|307200"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "testapp2" "testapp3"
echo "count=${#selected_apps[@]}"
for app in "${selected_apps[@]}"; do
    IFS='|' read -r _ _ name _ _ _ _ <<< "$app"
    echo "matched=$name"
done
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"count=2"* ]] || return 1
    [[ "$output" == *"matched=TestApp2"* ]] || return 1
    [[ "$output" == *"matched=TestApp3"* ]]
}

@test "match_apps_by_name falls back to substring match" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/TestApp.app|TestApp|com.example.TestApp|1.2 GB|1000000|1258291"
	"1001|$HOME/Applications/SlackDesktop.app|Slack|com.tinyspeck.slackmacgap|200 MB|1000001|204800"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "test"
echo "count=${#selected_apps[@]}"
for app in "${selected_apps[@]}"; do
    IFS='|' read -r _ _ name _ _ _ _ <<< "$app"
    echo "matched=$name"
done
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"count=1"* ]] || return 1
    [[ "$output" == *"matched=TestApp"* ]]
}

@test "match_apps_by_name does not duplicate when same name given twice" {
    run /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/TestApp.app|TestApp|com.example.TestApp|1.2 GB|1000000|1258291"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "testapp" "testapp"
echo "count=${#selected_apps[@]}"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"count=1"* ]]
}

@test "match_apps_by_name runs tr a fixed number of times regardless of app count" {
    local shim="$HOME/tr-shim"
    mkdir -p "$shim"
    cat > "$shim/tr" <<'SHIM'
#!/bin/bash
printf 'tr\n' >> "$TR_TRACE"
exec /usr/bin/tr "$@"
SHIM
    cat > "$shim/basename" <<'SHIM'
#!/bin/bash
printf 'basename\n' >> "$TR_TRACE"
exec /usr/bin/basename "$@"
SHIM
    chmod +x "$shim/tr" "$shim/basename"

    run env PATH="$shim:$PATH" TR_TRACE="$HOME/tr.trace" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=()
for i in $(seq 1 60); do
    apps_data+=("1000|$HOME/Applications/App$i.app|App $i|com.example.app$i|1 MB|1000000|1024")
done
apps_data+=("1000|$HOME/Applications/Tor Browser.app|Tor Browser|org.torproject|1 MB|1000000|1024")
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "nothing-here"
match_apps_by_name "Tor" "Browser"
echo "count=${#selected_apps[@]}"
echo "match=${selected_apps[0]}"
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"count=1"* ]] || return 1
    [[ "$output" == *"|Tor Browser|"* ]] || return 1
    # One batch pass per call plus one per query term and joined query.
    local tr_calls basename_calls
    tr_calls=$(grep -c '^tr$' "$HOME/tr.trace" || true)
    basename_calls=$(grep -c '^basename$' "$HOME/tr.trace" || true)
    [[ "$tr_calls" -le 6 ]] || { echo "tr ran $tr_calls times"; return 1; }
    [[ "$basename_calls" -eq 0 ]] || { echo "basename ran $basename_calls times"; return 1; }
}

@test "match_apps_by_name keeps locale case folding for non-ASCII names" {
    run env LC_ALL=en_US.UTF-8 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/Écrivain.app|Écrivain|com.example.ecrivain|1 MB|1000000|1024"
	"1001|$HOME/Applications/Other.app|Other|com.example.other|1 MB|1000001|1024"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "écrivain"
echo "count=${#selected_apps[@]}"
echo "match=${selected_apps[0]-}"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"count=1"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"|Écrivain|"* ]]
}

@test "match_apps_by_name folds non-ASCII case with a byte-only tr first in PATH" {
    local stub_bin="$HOME/gnu-tr-bin"
    mkdir -p "$stub_bin"
    # GNU tr maps case byte by byte, so É never became é and the search missed.
    printf '#!/bin/bash\nLC_ALL=C exec /usr/bin/tr "$@"\n' > "$stub_bin/tr"
    chmod +x "$stub_bin/tr"
    run env LC_ALL=en_US.UTF-8 PATH="$stub_bin:$PATH" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/Écrivain.app|Écrivain|com.example.ecrivain|1 MB|1000000|1024"
	"1001|$HOME/Applications/Other.app|Other|com.example.other|1 MB|1000001|1024"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "écrivain"
echo "count=${#selected_apps[@]}"
EOF
    rm -rf "$stub_bin"
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"count=1"* ]] || { printf '%s\n' "$output"; return 1; }
}

@test "match_apps_by_name keeps matching apps listed after a name tr cannot read" {
    run env LC_ALL=en_US.UTF-8 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
bad=$(printf 'Bad\377Name')
apps_data=(
	"1000|$HOME/Applications/$bad.app|$bad|com.example.bad|1 MB|1000000|1024"
	"1001|$HOME/Applications/Écrivain.app|Écrivain|com.example.ecrivain|1 MB|1000001|1024"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "écrivain" 2>&1
echo "count=${#selected_apps[@]}"
echo "match=${selected_apps[0]-}"
EOF

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    # One unreadable name used to cut the batched tr short and leave every
    # later app unmatched.
    [[ "$output" == *"count=1"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *"|Écrivain|"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" != *"Illegal byte sequence"* ]] || { printf '%s\n' "$output"; return 1; }
}

@test "match_apps_by_name restores user locale after bin/uninstall.sh forces LC_ALL=C" {
    # bin/uninstall.sh exports LC_ALL=C and LANG=C at startup. Non-ASCII
    # case-insensitive matching must still fold using the user's original
    # LANG, LC_CTYPE, or LC_ALL without leaking that locale back into the script.
    local mode
    for mode in lang ctype lc_all helper; do
        case "$mode" in
            lang)
                run env -u LC_ALL -u LC_CTYPE LANG=en_US.UTF-8 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
[[ "$LC_ALL" == "C" && "$LANG" == "C" ]] || { echo "expected C locale in script"; exit 1; }
apps_data=(
    "1000|$HOME/Applications/Écrivain.app|Écrivain|com.example.ecrivain|1 MB|1000000|1024"
    "1001|$HOME/Applications/Écrivain Pro.app|Écrivain Pro|com.example.ecrivain.pro|1 MB|1000001|1024"
)
selected_apps=()
match_apps_by_name "écrivain"
[[ "${#selected_apps[@]}" -eq 1 && "${selected_apps[0]}" == *"|Écrivain|"* ]] || { printf 'single failed: %s\n' "${selected_apps[*]-}"; exit 1; }
selected_apps=()
match_apps_by_name "écrivain" "pro"
[[ "${#selected_apps[@]}" -eq 1 && "${selected_apps[0]}" == *"|Écrivain Pro|"* ]] || { printf 'multi failed: %s\n' "${selected_apps[*]-}"; exit 1; }
[[ "$LC_ALL" == "C" && "$LANG" == "C" ]] || { echo "locale leaked after match_apps_by_name"; exit 1; }
EOF
                ;;
            ctype)
                run env -u LC_ALL -u LANG LC_CTYPE=UTF-8 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
apps_data=(
    "1000|$HOME/Applications/Écrivain.app|Écrivain|com.example.ecrivain|1 MB|1000000|1024"
)
selected_apps=()
match_apps_by_name "écrivain"
[[ "${#selected_apps[@]}" -eq 1 && "${selected_apps[0]}" == *"|Écrivain|"* ]] || { printf 'ctype failed: %s\n' "${selected_apps[*]-}"; exit 1; }
[[ "$LC_ALL" == "C" ]] || { echo "locale leaked"; exit 1; }
EOF
                ;;
            lc_all)
                run env -u LC_CTYPE -u LANG LC_ALL=en_US.UTF-8 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
apps_data=(
    "1000|$HOME/Applications/Écrivain.app|Écrivain|com.example.ecrivain|1 MB|1000000|1024"
)
selected_apps=()
match_apps_by_name "écrivain"
[[ "${#selected_apps[@]}" -eq 1 && "${selected_apps[0]}" == *"|Écrivain|"* ]] || { printf 'lc_all failed: %s\n' "${selected_apps[*]-}"; exit 1; }
[[ "$LC_ALL" == "C" ]] || { echo "locale leaked"; exit 1; }
EOF
                ;;
            helper)
                run env LC_ALL=C LANG=C HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
MOLE_UNINSTALL_USER_LC_ALL=""
MOLE_UNINSTALL_USER_LC_CTYPE=""
MOLE_UNINSTALL_USER_LANG="en_US.UTF-8"
apps_data=(
    "1000|$HOME/Applications/Écrivain.app|Écrivain|com.example.ecrivain|1 MB|1000000|1024"
)
selected_apps=()
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "écrivain"
[[ "${#selected_apps[@]}" -eq 1 && "${selected_apps[0]}" == *"|Écrivain|"* ]] || { printf 'helper failed: %s\n' "${selected_apps[*]-}"; exit 1; }
[[ "$LC_ALL" == "C" && "$LANG" == "C" ]] || { echo "locale leaked"; exit 1; }
EOF
                ;;
        esac
        [ "$status" -eq 0 ] || { printf 'mode=%s failed:\n%s\n' "$mode" "$output"; return 1; }
    done
}

@test "uninstall_resolve_display_name runs mdls with user locale instead of LC_ALL=C" {
    local app_path="$HOME/Applications/LocaleProbe.app"
    mkdir -p "$app_path/Contents"
    cat > "$app_path/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.localeprobe</string>
<key>CFBundleDisplayName</key><string>LocaleProbe</string>
</dict></plist>
PLIST

    local shim_bin="$HOME/mdls-locale-shim"
    mkdir -p "$shim_bin"
    cat > "$shim_bin/mdls" << 'SHIM'
#!/bin/bash
printf 'LC_ALL=%s;LC_CTYPE=%s;LANG=%s\n' "${LC_ALL-<unset>}" "${LC_CTYPE-<unset>}" "${LANG-<unset>}" > "$MDLS_ENV_LOG"
printf 'LocalizedProbe\n'
SHIM
    chmod +x "$shim_bin/mdls"

    local env_log="$HOME/mdls-env.log"

    # Case 1: LANG only -> LC_ALL must be unset, not pinned to C.
    : > "$env_log"
    run env -u LC_ALL -u LC_CTYPE LANG=en_US.UTF-8 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        PATH="$shim_bin:$PATH" MDLS_ENV_LOG="$env_log" APP_PATH="$app_path" \
        MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=3 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
defaults() { return 1; }
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
name=$(uninstall_resolve_display_name "$APP_PATH" "LocaleProbe.app")
[[ "$name" == "LocalizedProbe" ]] || { echo "unexpected name: $name"; exit 1; }
[[ "$LC_ALL" == "C" && "$LANG" == "C" ]] || { echo "locale leaked"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { printf 'LANG case failed:\n%s\n' "$output"; return 1; }
    local recorded
    recorded=$(cat "$env_log")
    [[ "$recorded" == "LC_ALL=<unset>;LC_CTYPE=<unset>;LANG=en_US.UTF-8" ]] || { echo "LANG case got: $recorded"; return 1; }

    # Case 2: LC_CTYPE only -> LC_ALL unset and LC_CTYPE restored.
    : > "$env_log"
    run env -u LC_ALL -u LANG LC_CTYPE=UTF-8 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        PATH="$shim_bin:$PATH" MDLS_ENV_LOG="$env_log" APP_PATH="$app_path" \
        MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=3 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
defaults() { return 1; }
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
name=$(uninstall_resolve_display_name "$APP_PATH" "LocaleProbe.app")
[[ "$name" == "LocalizedProbe" ]] || { echo "unexpected name: $name"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { printf 'LC_CTYPE case failed:\n%s\n' "$output"; return 1; }
    recorded=$(cat "$env_log")
    [[ "$recorded" == "LC_ALL=<unset>;LC_CTYPE=UTF-8;LANG=<unset>" ]] || { echo "LC_CTYPE case got: $recorded"; return 1; }

    # Case 3: explicit LC_ALL -> restored with LANG.
    : > "$env_log"
    run env -u LC_CTYPE LC_ALL=fr_FR.UTF-8 LANG=en_US.UTF-8 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        PATH="$shim_bin:$PATH" MDLS_ENV_LOG="$env_log" APP_PATH="$app_path" \
        MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=3 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
defaults() { return 1; }
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
name=$(uninstall_resolve_display_name "$APP_PATH" "LocaleProbe.app")
[[ "$name" == "LocalizedProbe" ]] || { echo "unexpected name: $name"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { printf 'LC_ALL case failed:\n%s\n' "$output"; return 1; }
    recorded=$(cat "$env_log")
    [[ "$recorded" == "LC_ALL=fr_FR.UTF-8;LC_CTYPE=<unset>;LANG=en_US.UTF-8" ]] || { echo "LC_ALL case got: $recorded"; return 1; }

    # Case 4: explicit user LC_ALL=C still takes POSIX precedence over LC_CTYPE/LANG.
    : > "$env_log"
    run env LC_ALL=C LC_CTYPE=UTF-8 LANG=en_US.UTF-8 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        PATH="$shim_bin:$PATH" MDLS_ENV_LOG="$env_log" APP_PATH="$app_path" \
        MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=3 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
defaults() { return 1; }
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
name=$(uninstall_resolve_display_name "$APP_PATH" "LocaleProbe.app")
[[ "$name" == "LocalizedProbe" ]] || { echo "unexpected name: $name"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { printf 'explicit C case failed:\n%s\n' "$output"; return 1; }
    recorded=$(cat "$env_log")
    [[ "$recorded" == "LC_ALL=C;LC_CTYPE=UTF-8;LANG=en_US.UTF-8" ]] || { echo "explicit C case got: $recorded"; return 1; }

    # Case 5: explicitly empty locale variables stay empty instead of becoming unset.
    : > "$env_log"
    run env -u LC_CTYPE LC_ALL= LANG=en_US.UTF-8 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        PATH="$shim_bin:$PATH" MDLS_ENV_LOG="$env_log" APP_PATH="$app_path" \
        MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=3 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
defaults() { return 1; }
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
name=$(uninstall_resolve_display_name "$APP_PATH" "LocaleProbe.app")
[[ "$name" == "LocalizedProbe" ]] || { echo "unexpected name: $name"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { printf 'empty LC_ALL case failed:\n%s\n' "$output"; return 1; }
    recorded=$(cat "$env_log")
    [[ "$recorded" == "LC_ALL=;LC_CTYPE=<unset>;LANG=en_US.UTF-8" ]] || { echo "empty LC_ALL case got: $recorded"; return 1; }

    : > "$env_log"
    run env -u LC_ALL LC_CTYPE= LANG= HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        PATH="$shim_bin:$PATH" MDLS_ENV_LOG="$env_log" APP_PATH="$app_path" \
        MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=3 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
defaults() { return 1; }
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
name=$(uninstall_resolve_display_name "$APP_PATH" "LocaleProbe.app")
[[ "$name" == "LocalizedProbe" ]] || { echo "unexpected name: $name"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { printf 'empty LC_CTYPE/LANG case failed:\n%s\n' "$output"; return 1; }
    recorded=$(cat "$env_log")
    [[ "$recorded" == "LC_ALL=<unset>;LC_CTYPE=;LANG=" ]] || { echo "empty LC_CTYPE/LANG case got: $recorded"; return 1; }
}

@test "scan_applications bypasses stale v5 cache so locale-fixed mdls refreshes display name" {
    local apps_root="$HOME/Applications"
    local app_path="$apps_root/LocaleUpgrade.app"
    mkdir -p "$app_path/Contents"
    cat > "$app_path/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.localeupgrade</string>
<key>CFBundleDisplayName</key><string>LocaleUpgrade</string>
</dict></plist>
PLIST

    local shim_bin="$HOME/mdls-upgrade-shim"
    mkdir -p "$shim_bin"
    cat > "$shim_bin/mdls" << 'SHIM'
#!/bin/bash
if [[ "${2:-}" == "kMDItemPhysicalSize" ]]; then
    printf '4096000\n'
    exit 0
fi
if [[ "${LC_ALL:-}" == "C" ]]; then
    printf 'StaleCName\n'
elif [[ "${LANG:-}" == "en_US.UTF-8" ]]; then
    printf 'LocalizedUpgradeName\n'
else
    printf 'LocaleUpgrade\n'
fi
SHIM
    chmod +x "$shim_bin/mdls"

    run env -u LC_ALL -u LC_CTYPE LANG=en_US.UTF-8 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        PATH="$shim_bin:$PATH" APPS_ROOT="$apps_root" APP_PATH="$app_path" \
        MOLE_TEST_NO_AUTH=1 MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=3 \
        MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=3 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
defaults() { return 1; }
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM

uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }
pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }

app_mtime=$(get_file_mtime "$APP_PATH")
mkdir -p "$MOLE_UNINSTALL_META_CACHE_DIR"
printf '%s|%s|4000|1700000000|1700000001|com.example.localeupgrade|StaleCName|%s\n' \
    "$APP_PATH" "$app_mtime" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" \
    > "$MOLE_UNINSTALL_META_CACHE_DIR/uninstall_app_metadata_v5"

apps_file=$(scan_applications)
result=$(cat "$apps_file")
[[ "$result" == *"|$APP_PATH|LocalizedUpgradeName|com.example.localeupgrade|"* ]] || {
    printf 'expected refreshed display name, got:\n%s\n' "$result" >&2
    exit 1
}
[[ "$result" != *"|StaleCName|"* ]] || {
    printf 'stale v5 display name leaked:\n%s\n' "$result" >&2
    exit 1
}
[[ "$MOLE_UNINSTALL_META_CACHE_FILE" == */uninstall_app_metadata_v6 ]] || {
    printf 'expected v6 cache path, got: %s\n' "$MOLE_UNINSTALL_META_CACHE_FILE" >&2
    exit 1
}
cached_v6=$(cat "$MOLE_UNINSTALL_META_CACHE_FILE")
[[ "$cached_v6" == *"|LocalizedUpgradeName|"* ]] || {
    printf 'v6 cache missing refreshed name:\n%s\n' "$cached_v6" >&2
    exit 1
}
EOF
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
}

@test "main clears pending input before app selection after scan (#726)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

trace_file="$HOME/uninstall-trace.log"
app_cache_file="$HOME/apps-cache.txt"
touch "$app_cache_file"

log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
start_uninstall_interactive_screen() { :; }
stop_uninstall_interactive_screen() { :; }
scan_applications() { printf '%s\n' "$app_cache_file"; }
load_applications() {
    printf 'load\n' >> "$trace_file"
    return 0
}
drain_pending_input() {
    printf 'drain\n' >> "$trace_file"
}
select_apps_for_uninstall() {
    printf 'select\n' >> "$trace_file"
    _MOLE_MENU_USER_QUIT=1
    return 1
}

main

expected=$(printf 'load\ndrain\nselect\n')
actual=$(cat "$trace_file")
[[ "$actual" == "$expected" ]] || {
    printf 'unexpected trace:\n%s\n' "$actual" >&2
    exit 1
}
INNER

    [ "$status" -eq 0 ]
}

@test "interactive uninstall still exits 1 when an app failed before the user quits with q" {
    for failed in 1 0; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" FAILED="$failed" TERM=xterm-256color \
            /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
app_cache_file="$HOME/apps-cache.txt"
touch "$app_cache_file"
log_operation_session_start() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
start_uninstall_interactive_screen() { :; }
stop_uninstall_interactive_screen() { :; }
drain_pending_input() { :; }
mole_tty_is_foreground() { return 0; }
scan_applications() { printf '%s\n' "$app_cache_file"; }
load_applications() { return 0; }
select_calls=0
select_apps_for_uninstall() {
    select_calls=$((select_calls + 1))
    if [[ $select_calls -eq 1 ]]; then
        selected_apps=("1700000000|/Applications/Test.app|Test|com.example.Test|1MB|Today|1024")
        return 0
    fi
    _MOLE_MENU_USER_QUIT=1
    return 1
}
batch_uninstall_applications() { MOLE_UNINSTALL_FAILED_APPS=$((MOLE_UNINSTALL_FAILED_APPS + FAILED)); }
# Enter returns to the list after the batch; the second selection quits.
printf '\n' | main
INNER
        [ "$status" -eq "$failed" ] || {
            echo "failed=$failed status=$status $output"
            return 1
        }
    done
}

@test "main keeps scan and selector on one alternate screen until cancel (#1194)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MO_DEBUG=1 /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

trace_file="$HOME/uninstall-screen-trace.log"
app_cache_file="$HOME/apps-cache.txt"
touch "$app_cache_file"

log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { printf 'clear\n' >> "$trace_file"; }
start_uninstall_interactive_screen() {
    export MOLE_ALT_SCREEN_ACTIVE=1
    export MOLE_MANAGED_ALT_SCREEN=1
    printf 'start\n' >> "$trace_file"
}
stop_uninstall_interactive_screen() {
    printf 'stop\n' >> "$trace_file"
    unset MOLE_ALT_SCREEN_ACTIVE MOLE_MANAGED_ALT_SCREEN
}
scan_applications() {
    printf 'scan\n' >> "$trace_file"
    printf '%s\n' "$app_cache_file"
}
uninstall_app_inventory_fingerprint() {
    printf 'fingerprint\n' >> "$trace_file"
    printf 'inventory\n'
}
load_applications() { printf 'load\n' >> "$trace_file"; }
drain_pending_input() { printf 'drain\n' >> "$trace_file"; }
select_apps_for_uninstall() {
    [[ "${MOLE_ALT_SCREEN_ACTIVE:-}" == "1" ]]
    [[ "${MOLE_MANAGED_ALT_SCREEN:-}" == "1" ]]
    printf 'select\n' >> "$trace_file"
    _MOLE_MENU_USER_QUIT=1
    return 1
}

main

expected=$(printf 'start\nscan\nfingerprint\nload\ndrain\nselect\nstop\n')
actual=$(cat "$trace_file")
[[ "$actual" == "$expected" ]] || {
    printf 'unexpected trace:\n%s\n' "$actual" >&2
    exit 1
}
INNER

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Uninstall interactive scan begin"*"Uninstall interactive scan returned"*"Uninstall inventory fingerprint begin"*"Uninstall inventory fingerprint complete"*"Uninstall list load begin"*"Uninstall list load complete"*"Uninstall input drain begin"*"Uninstall selector begin"*"Uninstall selector returned"* ]] || { echo "$output"; return 1; }
}

@test "scan_applications starts feedback before discovery and cleans no-app state" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_FORCE_SCAN_SPINNER=1 /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

trace_file="$HOME/scan-feedback-trace.log"
scan_temp="$HOME/scan-feedback-temp"

create_temp_file() { printf '%s\n' "$scan_temp"; }
ensure_user_dir() { mkdir -p "$1"; }
ensure_user_file() {
    mkdir -p "$(dirname "$1")"
    : > "$1"
}

_scan_discover_apps() {
    if [[ -n "${spinner_pid:-}" ]]; then
        printf 'spinner-before-discover\n' >> "$trace_file"
    else
        printf 'missing-spinner\n' >> "$trace_file"
    fi
    : > "$discovered_file"
}
_scan_partition_cache() { printf 'partition\n' >> "$trace_file"; }
_scan_resolve_uncached() { printf 'resolve\n' >> "$trace_file"; }
_scan_dedupe_bundle_ids() { printf 'dedupe\n' >> "$trace_file"; }
_scan_finalize_index() { printf 'finalize\n' >> "$trace_file"; }

set +e
scan_applications > "$HOME/scan-feedback.out" 2> "$HOME/scan-feedback.err"
rc=$?
set -e

[[ $rc -eq 1 ]] || exit 1

expected=$(printf 'spinner-before-discover\npartition\n')
actual=$(cat "$trace_file")
[[ "$actual" == "$expected" ]] || {
    printf 'unexpected trace:\n%s\n' "$actual" >&2
    exit 1
}

[[ ! -e "${scan_temp}.spinner_shown" ]] || exit 1
[[ ! -e "${scan_temp}.scan_status" ]]
INNER

    [ "$status" -eq 0 ]
}

@test "select_apps_for_uninstall drains pending input before opening paginated menu" {
    mkdir -p "$HOME/Applications/TraceApp.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail

trace_file="$HOME/selector-drain-trace.log"

# The selector's width prescan renders names through log.sh's helper.
source "$PROJECT_ROOT/lib/core/log.sh"
source "$PROJECT_ROOT/lib/ui/app_selector.sh"

apps_data=("1700000000|$HOME/Applications/TraceApp.app|TraceApp|com.example.TraceApp|1MB|Today|1024")
selected_apps=()

_mole_get_display_width_into() { printf -v "$1" '%s' "${#2}"; }
mole_menu_columns() { echo 80; }
_mole_format_app_display_into() {
    printf 'format\n' >> "$trace_file"
    printf -v "$1" '%s' "$2"
}
drain_pending_input() { printf 'drain\n' >> "$trace_file"; }
paginated_multi_select() {
    printf 'guard:%s\n' "${MOLE_MENU_IGNORE_INITIAL_ENTER:-unset}" >> "$trace_file"
    printf 'paginated\n' >> "$trace_file"
    MOLE_SELECTION_RESULT="0"
    return 0
}

select_apps_for_uninstall
[[ ${#selected_apps[@]} -eq 1 ]] || exit 1
[[ -z "${MOLE_MENU_IGNORE_INITIAL_ENTER:-}" ]] || exit 1

expected=$(printf 'format\ndrain\nguard:1\npaginated\n')
actual=$(cat "$trace_file")
[[ "$actual" == "$expected" ]] || {
    printf 'unexpected trace:\n%s\n' "$actual" >&2
    exit 1
}
INNER

    [ "$status" -eq 0 ]
    # A helper the script forgot to load only shows up as a diagnostic.
    [ -z "$output" ] || { echo "$output"; return 1; }
}

@test "select_apps_for_uninstall keeps menu line width within 80 columns for Yesterday items (#1573)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail

source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/app_selector.sh"

long_app_name="Visual Studio Code - Insiders Edition Long Title For App"
apps_data=("1700000000|/Applications/Test.app|$long_app_name|com.example.test|100MB|Yesterday|102400")
selected_apps=()
drain_pending_input() { :; }

captured_option=""
paginated_multi_select() {
    captured_option="$2"
    MOLE_SELECTION_RESULT=""
    return 1
}

tput() { echo 80; }
select_apps_for_uninstall || true

normal_line="  ○ $captured_option"
active_line="${ICON_ARROW} ○ $captured_option"

# Standard 80-column terminal must not wrap or leave orphan 'ay' characters
[[ ${#normal_line} -le 80 ]] || {
    printf 'normal line length %d exceeds 80: %s\n' "${#normal_line}" "$normal_line" >&2
    exit 1
}
[[ $(get_display_width "$normal_line") -le 80 ]] || {
    printf 'normal line display width %d exceeds 80\n' "$(get_display_width "$normal_line")" >&2
    exit 1
}
[[ $(get_display_width "$active_line") -le 80 ]] || {
    printf 'active line display width %d exceeds 80\n' "$(get_display_width "$active_line")" >&2
    exit 1
}
INNER

    [ "$status" -eq 0 ]
}

@test "select_apps_for_uninstall keeps Steam and Yesterday rows within 80 columns (#1573)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail

source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/app_selector.sh"

long_app_name="Visual Studio Code - Insiders Edition Long Title For App"
apps_data=("1700000000|/Applications/SteamGame.app|$long_app_name|com.example.steam|N/A (Steam-managed)|Yesterday|95")
selected_apps=()
drain_pending_input() { :; }

captured_option=""
paginated_multi_select() {
    captured_option="$2"
    MOLE_SELECTION_RESULT=""
    return 1
}

tput() { echo 80; }
select_apps_for_uninstall || true

normal_line="  ○ $captured_option"
active_line="${ICON_ARROW} ○ $captured_option"

[[ "$captured_option" == *"    Steam |"* ]] || {
    printf 'selector missing compact Steam label: %s\n' "$captured_option" >&2
    exit 1
}
[[ "$captured_option" != *"N/A (Steam-managed)"* ]] || {
    printf 'selector still used the 19-column Steam label: %s\n' "$captured_option" >&2
    exit 1
}
[[ $(get_display_width "$normal_line") -le 80 ]] || {
    printf 'normal line display width %d exceeds 80: %s\n' "$(get_display_width "$normal_line")" "$normal_line" >&2
    exit 1
}
[[ $(get_display_width "$active_line") -le 80 ]] || {
    printf 'active line display width %d exceeds 80: %s\n' "$(get_display_width "$active_line")" "$active_line" >&2
    exit 1
}
INNER

    [ "$status" -eq 0 ]
}

@test "format_app_display keeps Yesterday rows inside a 40-column terminal (#1573)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/app_selector.sh"

name=$(printf 'A%.0s' {1..70})
row=$(format_app_display "$name" "1023.5MB" "Yesterday" 40)
normal_line="  ○ $row"
[[ "$row" == *Yesterday* ]] || {
    printf 'missing Yesterday: %s\n' "$row" >&2
    exit 1
}
[[ $(get_display_width "$normal_line") -le 40 ]] || {
    printf '40-col overflow width=%d: %s\n' "$(get_display_width "$normal_line")" "$normal_line" >&2
    exit 1
}
INNER

    [ "$status" -eq 0 ]
}

@test "app selector rows match the subshell formatter byte for byte" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/app_selector.sh"

# The row formatter as it was before the in-place helpers, one subshell per
# helper call. Every row the selector renders must stay identical to it.
reference_format_app_display() {
    local display_name="$1" size="$2" last_used="$3"
    display_name=$(mole_terminal_safe_text "$display_name")
    local compact_last_used
    compact_last_used=$(format_last_used_summary "$last_used")
    if [[ -z "$compact_last_used" || "$compact_last_used" == "Never" ]]; then
        compact_last_used="Unknown"
    fi
    if [[ $(get_display_width "$compact_last_used") -gt 9 ]]; then
        compact_last_used=$(truncate_by_display_width "$compact_last_used" 9)
    fi
    local size_str="--"
    if [[ "$size" == "N/A (Steam-managed)" ]]; then
        size_str="Steam"
    elif [[ "$size" != "0" && "$size" != "" && "$size" != "Unknown" && "$size" != "N/A" && "$size" != "--" ]]; then
        size_str="$size"
    fi
    local terminal_width="${4:-$(tput cols 2> /dev/null || echo 80)}"
    local max_name_width="${5:-}"
    local available_width
    if [[ -n "$max_name_width" ]]; then
        available_width=$max_name_width
    else
        local fixed_width=28
        local max_available=$((terminal_width - fixed_width))
        available_width=$max_available
        local min_width=18
        if [[ $terminal_width -ge 120 ]]; then
            min_width=48
        elif [[ $terminal_width -ge 100 ]]; then
            min_width=38
        elif [[ $terminal_width -ge 80 ]]; then
            min_width=25
        fi
        [[ $available_width -lt $min_width ]] && available_width=$min_width
        [[ $available_width -gt $max_available ]] && available_width=$max_available
        [[ $available_width -gt 60 ]] && available_width=60
        ((available_width < 1)) && available_width=1
    fi
    local truncated_name
    truncated_name=$(truncate_by_display_width "$display_name" "$available_width")
    local current_display_width
    current_display_width=$(get_display_width "$truncated_name")
    local old_lc="${LC_ALL:-}"
    export LC_ALL=C
    local byte_count=${#truncated_name}
    if [[ -n "$old_lc" ]]; then
        export LC_ALL="$old_lc"
    else
        unset LC_ALL
    fi
    local padding_needed=$((available_width - current_display_width))
    local printf_width=$((byte_count + padding_needed))
    printf "%-*s %9s | %s" "$printf_width" "$truncated_name" "$size_str" "$compact_last_used"
}

lrm=$'\xe2\x80\x8e'
names=(
    "Safari"
    "Visual Studio Code - Insiders Edition Long Title For App Store"
    $'\xe5\xbe\xae\xe4\xbf\xa1'
    $'\xe9\xa3\x9e\xe4\xb9\xa6\xe4\xbc\x9a\xe8\xae\xae\xe5\xae\xa4\xe5\xae\xa2\xe6\x88\xb7\xe7\xab\xaf\xe4\xb8\x93\xe4\xb8\x9a\xe7\x89\x88\xe6\x9c\xac\xe8\xb6\x85\xe7\xba\xa7\xe9\x95\xbf\xe7\x9a\x84\xe5\x90\x8d\xe5\xad\x97'
    $'\xf0\x9f\x90\xb3 Docker Desktop'
    $'\xf0\x9f\x91\xa8\xe2\x80\x8d\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x91\xa7 Family Organizer With A Long Name'
    "${lrm}WhatsApp"
    "${lrm}${lrm}"
    $'Evil\033]2;owned\007App'
    $'Tab\tName\rReturn'
    $'Caf\xc3\xa9 \xe2\x84\xa2 Pro'
)
sizes=("1.2GB" "0" "" "Unknown" "N/A" "--" "N/A (Steam-managed)" "1023.5MB")
lasts=("Yesterday" "3 days ago" "2 weeks ago" "5 months ago" "1 month(s) ago" "4 years ago" "Never" "" "Unknown" "Some custom long value")
widths=("80|" "100|" "40|" "120|" "120|30" "200|60" "30|1")
checked=0
for locale in unset C en_US.UTF-8; do
    if [[ $locale == unset ]]; then unset LC_ALL; else export LC_ALL=$locale; fi
    i=0
    for name in "${names[@]}"; do
        size="${sizes[$((i % ${#sizes[@]}))]}"
        for last in "${lasts[@]}"; do
            for pair in "${widths[@]}"; do
                term="${pair%%|*}" max="${pair#*|}"
                expected=$(reference_format_app_display "$name" "$size" "$last" "$term" "$max")
                actual=$(format_app_display "$name" "$size" "$last" "$term" "$max")
                if [[ "$expected" != "$actual" ]]; then
                    printf 'MISMATCH locale=%s name=%q size=%q last=%q width=%s\n' "$locale" "$name" "$size" "$last" "$pair"
                    printf 'expected=%q\nactual=  %q\n' "$expected" "$actual"
                    exit 1
                fi
                row=""
                _mole_format_app_display_into row "$name" "$size" "$last" "$term" "$max"
                [[ "$row" == "$expected" ]] || { printf 'INTO MISMATCH %q\n' "$name"; exit 1; }
                checked=$((checked + 1))
            done
        done
        i=$((i + 1))
    done
done
unset LC_ALL
printf 'checked=%s\n' "$checked"
INNER

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == "checked=2310" ]] || { echo "$output"; return 1; }
}

@test "app selector builds its rows without a subshell per helper" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/app_selector.sh"
trace="$HOME/selector-subshell-trace"
: > "$trace"
# The printing wrappers only serve a command substitution, one fork per call.
for wrapper in mole_terminal_safe_text format_last_used_summary get_display_width \
    truncate_by_display_width format_app_display; do
    eval "$wrapper() { printf '%s\n' $wrapper >> \"\$trace\"; }"
done
apps_data=()
cjk=$'\xe5\xbe\xae\xe4\xbf\xa1'
for i in 1 2 3 4 5; do
    apps_data+=("1700000000|/Applications/App$i.app|App $i $cjk|com.example.app$i|1MB|3 days ago|1024")
done
selected_apps=()
drain_pending_input() { :; }
captured=""
paginated_multi_select() { shift; captured=$(printf '%s\n' "$@"); MOLE_SELECTION_RESULT=""; return 1; }
tput() { echo 100; }
select_apps_for_uninstall || true
[[ ! -s "$trace" ]] || { sort "$trace" | uniq -c; exit 1; }
[[ $(printf '%s\n' "$captured" | grep -c '3d ago') -eq 5 ]] || { printf '%s\n' "$captured"; exit 1; }
printf 'no-subshell-wrappers\n'
INNER

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *no-subshell-wrappers* ]] || { echo "$output"; return 1; }
}

@test "paginated menu can ignore one initial Enter for uninstall launch guard" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail

source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"

key_state="$HOME/menu-initial-enter-state"
read_key() {
    if [[ ! -f "$key_state" ]]; then
        : > "$key_state"
        echo "ENTER"
    else
        echo "QUIT"
    fi
}

MOLE_SELECTION_RESULT=""
set +e
MOLE_MENU_IGNORE_INITIAL_ENTER=1 paginated_multi_select "Test Menu" "First App" > "$HOME/menu.out" 2> "$HOME/menu.err"
rc=$?
set -e

echo "rc=$rc"
echo "result=${MOLE_SELECTION_RESULT:-}"
INNER

    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=1"* ]] || return 1
    [[ "$output" == *"result="* ]] || return 1
    [[ "$output" != *"result=0"* ]]
}

@test "paginated menu skips Size sort when size metadata is unavailable (#1126)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail

source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"

key_state="$HOME/menu-no-size-state"
read_key() {
    local n
    n=$(cat "$key_state" 2> /dev/null || echo 0)
    n=$((n + 1))
    printf '%s\n' "$n" > "$key_state"
    case "$n" in
        1 | 2) echo "CHAR:S" ;;
        *) echo "ENTER" ;;
    esac
}

MOLE_SELECTION_RESULT=""
unset MOLE_MENU_SORT_MODE MOLE_MENU_SORT_REVERSE MOLE_MENU_META_SIZEKB
set +e
MOLE_MENU_META_EPOCHS="100,200" paginated_multi_select "Test Menu" "Alpha" "Beta" > "$HOME/menu.out" 2> "$HOME/menu.err" < /dev/null
rc=$?
set -e
echo "rc=$rc"
echo "mode=${MOLE_MENU_SORT_MODE:-}"
echo "result=${MOLE_SELECTION_RESULT:-}"
[[ $rc -eq 0 ]] || exit 1
INNER

    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]] || return 1
    [[ "$output" == *"mode=date"* ]] || return 1
    [[ "$output" == *"result=0"* ]]
}

@test "paginated menu reverses Size order when size metadata is available (#1126)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail

source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"

key_state="$HOME/menu-size-state"
read_key() {
    local n
    n=$(cat "$key_state" 2> /dev/null || echo 0)
    n=$((n + 1))
    printf '%s\n' "$n" > "$key_state"
    case "$n" in
        1) echo "${NEXT_KEY:-ENTER}" ;;
        *) echo "ENTER" ;;
    esac
}

MOLE_SELECTION_RESULT=""
set +e
MOLE_MENU_META_SIZEKB="1,100" MOLE_MENU_SORT_MODE=size MOLE_MENU_SORT_REVERSE=false paginated_multi_select "Test Menu" "Small" "Large" > "$HOME/menu-default.out" 2> "$HOME/menu-default.err" < /dev/null
default_rc=$?
set -e
echo "default=${MOLE_SELECTION_RESULT:-}"

: > "$key_state"
MOLE_SELECTION_RESULT=""
set +e
NEXT_KEY="CHAR:O" MOLE_MENU_META_SIZEKB="1,100" MOLE_MENU_SORT_MODE=size MOLE_MENU_SORT_REVERSE=false paginated_multi_select "Test Menu" "Small" "Large" > "$HOME/menu-reverse.out" 2> "$HOME/menu-reverse.err" < /dev/null
reverse_rc=$?
set -e
echo "default_rc=$default_rc"
echo "reverse_rc=$reverse_rc"
echo "reverse=${MOLE_SELECTION_RESULT:-}"
[[ $default_rc -eq 0 ]] || exit 1
[[ $reverse_rc -eq 0 ]] || exit 1
INNER

    [ "$status" -eq 0 ]
    [[ "$output" == *"default_rc=0"* ]] || return 1
    [[ "$output" == *"reverse_rc=0"* ]] || return 1
    [[ "$output" == *"default=1"* ]] || return 1
    [[ "$output" == *"reverse=0"* ]]
}

@test "main reuses the app list after a removal-only uninstall (#866, #1315)" {
    local first_cache
    first_cache="$(mktemp "${BATS_TEST_TMPDIR:-$BATS_RUN_TMPDIR:-$HOME}/tmp-866-first.XXXXXX")"

    mkdir -p "$HOME/Applications/FirstApp.app" "$HOME/Applications/SecondApp.app"
    cat > "$first_cache" << CACHE
1700000000|$HOME/Applications/FirstApp.app|FirstApp|com.example.FirstApp|10MB|Today|10240
1700000001|$HOME/Applications/SecondApp.app|SecondApp|com.example.SecondApp|11MB|Today|11264
CACHE

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" FIRST_CACHE="$first_cache" \
        /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

trace_file="$HOME/uninstall-866-trace.log"
scan_state_file="$HOME/uninstall-866-scan-count"
printf '0\n' > "$scan_state_file"
select_count=0
fingerprint_state="before"
selected_apps=()

log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
start_uninstall_interactive_screen() { :; }
stop_uninstall_interactive_screen() { :; }
drain_pending_input() { :; }
uninstall_app_inventory_fingerprint() {
    if [[ "$fingerprint_state" == "before" ]]; then
        printf '%s|1\n%s|1\n' "$HOME/Applications/FirstApp.app" "$HOME/Applications/SecondApp.app"
    else
        printf '%s|1\n' "$HOME/Applications/SecondApp.app"
    fi
}
batch_uninstall_applications() {
    printf 'batch\n' >> "$trace_file"
    rmdir "$HOME/Applications/FirstApp.app"
    fingerprint_state="after"
}
uninstall_app_is_steam_launcher() { return 1; }
scan_applications() {
    local scan_count
    scan_count=$(cat "$scan_state_file")
    scan_count=$((scan_count + 1))
    printf '%s\n' "$scan_count" > "$scan_state_file"
    printf 'scan:%s\n' "$scan_count" >> "$trace_file"
    printf '%s\n' "$FIRST_CACHE"
}
load_applications() {
    local apps_file="$1"
    apps_data=()
    selection_state=()
    while IFS='|' read -r epoch app_path app_name bundle_id size last_used size_kb; do
        [[ -e "$app_path" ]] || continue
        apps_data+=("$epoch|$app_path|$app_name|$bundle_id|$size|$last_used|${size_kb:-0}")
        selection_state+=(false)
    done < "$apps_file"
    printf 'load:%s\n' "${apps_data[0]#*|}" >> "$trace_file"
}
select_apps_for_uninstall() {
    select_count=$((select_count + 1))
    printf 'select:%s\n' "$select_count" >> "$trace_file"
    if [[ $select_count -eq 1 ]]; then
        selected_apps=("${apps_data[0]}")
        return 0
    fi
    _MOLE_MENU_USER_QUIT=1
    return 1
}

printf '\n' | main

expected=$(printf 'scan:1\nload:%s/Applications/FirstApp.app|FirstApp|com.example.FirstApp|10MB|Today|10240\nselect:1\nbatch\nload:%s/Applications/SecondApp.app|SecondApp|com.example.SecondApp|11MB|Today|11264\nselect:2\n' "$HOME" "$HOME")
actual=$(cat "$trace_file")
[[ "$actual" == "$expected" ]] || {
    printf 'unexpected trace:\n%s\n' "$actual" >&2
    exit 1
}
INNER

    rm -f "$first_cache"
    [ "$status" -eq 0 ]
}

@test "completed uninstall suppresses dead-terminal countdown read errors (#1503)" {
    local apps_cache
    apps_cache="$(mktemp "${BATS_TEST_TMPDIR:-$BATS_RUN_TMPDIR:-$HOME}/tmp-1503-countdown.XXXXXX")"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APPS_CACHE_FILE="$apps_cache" \
        /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

log_operation_session_start() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
start_uninstall_interactive_screen() { :; }
stop_uninstall_interactive_screen() { :; }
scan_applications() { printf '%s\n' "$APPS_CACHE_FILE"; }
load_applications() { :; }
select_apps_for_uninstall() {
    selected_apps=("0|$HOME/Applications/TestApp.app|TestApp|com.example.TestApp|1KB|Today|1")
}
batch_uninstall_applications() { :; }
uninstall_app_inventory_fingerprint() { printf 'stable\n'; }
uninstall_app_is_steam_launcher() { return 1; }
get_display_width() { printf '%s\n' "${#1}"; }
truncate_by_display_width() { printf '%s\n' "$1"; }
mole_tty_is_foreground() { return 0; }
drain_pending_input() { :; }
read() {
    local arg
    for arg in "$@"; do
        if [[ "$arg" == -t || "$arg" == -t* ]]; then
            printf 'read error: 0: Input/output error\n' >&2
            return 1
        fi
    done
    builtin read "$@"
}

main > "$HOME/countdown.out" 2> "$HOME/countdown.err"

[[ "$(cat "$HOME/countdown.err")" != *'Input/output error'* ]] || {
    cat "$HOME/countdown.err" >&2
    exit 1
}
[[ "$(grep -o 'Press Enter to return to the app list' "$HOME/countdown.out" | wc -l | tr -d ' ')" -eq 5 ]]
INNER

    rm -f "$apps_cache"
    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "inventory cache reuse accepts removals only and rejects stale changes (#1315)" {
    run env HOME="$HOME/inventory-reuse" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

mkdir -p "$HOME/Applications/First.app" "$HOME/Applications/Second.app"
mkdir -p "$HOME/Applications/With|Pipe.app"
old=$(printf '%s|1|1\n%s|1|1\n' "$HOME/Applications/First.app" "$HOME/Applications/Second.app")
removed=$(printf '%s|1|1\n' "$HOME/Applications/Second.app")
changed=$(printf '%s|2|1\n' "$HOME/Applications/Second.app")
added=$(printf '%s|1|1\n%s|1|1\n' "$HOME/Applications/Second.app" "$HOME/Applications/Third.app")
pipe_old=$(printf '%s|1|1\n%s|1|1\n' "$HOME/Applications/Second.app" "$HOME/Applications/With|Pipe.app")

if uninstall_inventory_can_reuse_cached_apps "$old" "$removed"; then
    exit 1
fi
if uninstall_inventory_can_reuse_cached_apps "$pipe_old" "$removed"; then
    exit 2
fi
rmdir "$HOME/Applications/With|Pipe.app"
uninstall_inventory_can_reuse_cached_apps "$pipe_old" "$removed" || exit 3
rmdir "$HOME/Applications/First.app"
uninstall_inventory_can_reuse_cached_apps "$old" "$removed" || exit 4
if uninstall_inventory_can_reuse_cached_apps "$old" "$changed"; then
    exit 5
fi
if uninstall_inventory_can_reuse_cached_apps "$old" "$added"; then
    exit 6
fi
if uninstall_inventory_can_reuse_cached_apps "$old" ""; then
    exit 7
fi
INNER

    [ "$status" -eq 0 ] || return 1
}

@test "inventory fingerprint changes when only Info.plist changes" {
    run env HOME="$HOME/inventory-plist-mtime" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

app_path="$HOME/Applications/Mutable.app"
mkdir -p "$app_path/Contents"
touch -t 202001010000 "$app_path/Contents/Info.plist"
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }
pkg_receipt_nonstandard_app_paths() { :; }
uninstall_should_skip_app_path() { return 1; }

before=$(uninstall_app_inventory_fingerprint)
touch -t 202101010000 "$app_path/Contents/Info.plist"
after=$(uninstall_app_inventory_fingerprint)
[[ "$before" != "$after" ]] || exit 1
INNER

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "batch scan refreshes selected app identity before leftover discovery" {
    run env HOME="$HOME/batch-refresh-identity" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

app_path="$HOME/Applications/Current.app"
mkdir -p "$app_path"
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
uninstall_resolve_eligible_bundle_id() { printf 'com.example.Current\n'; }
official_uninstaller_vendor() { return 1; }
uninstall_bundle_id_has_surviving_sibling() { return 1; }
uninstall_live_bundle_has_other_install() {
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
    return 1
}
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
get_path_size_kb() { printf '1\n'; }
find_app_files() { printf '%s|%s\n' "$1" "$2" > "$HOME/discovery-identity"; }
get_diagnostic_report_paths_for_app() { return 0; }
find_app_system_files() { return 0; }
calculate_total_size() { printf '0\n'; }
has_sensitive_data() { return 1; }
discover_login_item_helper_bundle_ids() { return 0; }

selected_apps=("0|$app_path|Stale Display|com.example.Stale|0|Never")
running_apps=()
sudo_apps=()
brew_cask_apps=()
blocked_apps=()
manual_removal_apps=()
app_details=()
total_estimated_size=0
_batch_scan_app_details

[[ "$(cat "$HOME/discovery-identity")" == "com.example.Current|Current" ]] || exit 1
[[ "${app_details[0]}" == "Stale Display|$app_path|com.example.Current|"* ]] || exit 1
INNER

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "batch scan stops before discovery when app sizing is interrupted" {
    run env HOME="$HOME/batch-size-interrupt" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

app_path="$HOME/Applications/Interrupted.app"
mkdir -p "$app_path"
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf 'com.example.Interrupted\n'; }
official_uninstaller_vendor() { return 1; }
uninstall_bundle_id_has_surviving_sibling() { return 1; }
uninstall_live_bundle_has_other_install() {
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
    return 1
}
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
get_path_size_kb() { return 130; }
find_app_files() { printf 'UNEXPECTED_DISCOVERY\n'; return 99; }

selected_apps=("0|$app_path|Interrupted|com.example.Interrupted|0|Never")
running_apps=()
sudo_apps=()
brew_cask_apps=()
blocked_apps=()
manual_removal_apps=()
app_details=()
total_estimated_size=0
rc=0
_batch_scan_app_details || rc=$?
printf 'RC=%s DETAILS=%s\n' "$rc" "${#app_details[@]}"
INNER

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=130 DETAILS=0"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DISCOVERY"* ]]
}

@test "batch uninstall stops before discovery and teardown when app sizing times out" {
    run env HOME="$HOME/batch-size-timeout" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

app_path="$HOME/Applications/TimedOut.app"
mkdir -p "$app_path"
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf 'com.example.TimedOut\n'; }
official_uninstaller_vendor() { return 1; }
uninstall_bundle_id_has_surviving_sibling() { return 1; }
uninstall_live_bundle_has_other_install() {
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
    return 1
}
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
get_path_size_kb() { return 124; }
find_app_files() { echo "UNEXPECTED_DISCOVERY"; return 99; }
stop_launch_services() { echo "UNEXPECTED_TEARDOWN"; }
unregister_app_bundle() { echo "UNEXPECTED_TEARDOWN"; }
remove_login_item() { echo "UNEXPECTED_TEARDOWN"; }
force_kill_app() { echo "UNEXPECTED_TEARDOWN"; }
mole_delete() { echo "UNEXPECTED_DELETE"; }

selected_apps=("0|$app_path|TimedOut|com.example.TimedOut|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0
rc=0
MOLE_TEST_MODE=1 batch_uninstall_applications || rc=$?
printf 'RC=%s\n' "$rc"
[[ $rc -eq 124 ]]
INNER

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=124"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DISCOVERY"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_TEARDOWN"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DELETE"* ]]
}

@test "uninstall data review keeps the app plan when selected-file sizing times out" {
    # Related size is display-only (#1383). A stalled du on leftovers must not
    # abort the batch; the leftover paths stay in the plan with size 0.
    run env HOME="$HOME/batch-related-size-timeout" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

app_path="$HOME/Applications/TimedOut.app"
related_path="$HOME/Library/Caches/com.example.TimedOut"
mkdir -p "$app_path" "$related_path"
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf 'com.example.TimedOut\n'; }
official_uninstaller_vendor() { return 1; }
uninstall_bundle_id_has_surviving_sibling() { return 1; }
uninstall_live_bundle_has_other_install() {
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
    return 1
}
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
get_path_size_kb() {
    if [[ "$1" == "$app_path" ]]; then
        printf '1\n'
        return 0
    fi
    return 124
}
find_app_files() { printf '%s\n' "$related_path"; }
get_diagnostic_report_paths_for_app() { return 0; }
find_app_system_files() { return 0; }
discover_login_item_helper_bundle_ids() { return 0; }
has_sensitive_data() { return 1; }

selected_apps=("0|$app_path|TimedOut|com.example.TimedOut|0|Never")
running_apps=()
sudo_apps=()
brew_cask_apps=()
blocked_apps=()
manual_removal_apps=()
app_details=()
total_estimated_size=0
rc=0
_batch_scan_app_details || rc=$?
[[ $rc -eq 0 ]] || exit 1
_review_original_details=("${app_details[@]}")
_review_auto_files=() _review_personal_files=() _review_app_sizes=()
_review_personal_paths=() _review_selected_paths=()
_uninstall_prepare_data_review || rc=$?
printf 'RC=%s DETAILS=%s\n' "$rc" "${#app_details[@]}"
[[ $rc -eq 0 && ${#app_details[@]} -eq 1 && $total_estimated_size -eq 1 ]] || exit 1
IFS='|' read -r _ _ _ _ encoded _ <<< "${app_details[0]}"
[[ "$(decode_file_list "$encoded" TimedOut)" == "$related_path" ]] || exit 1
INNER

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=0 DETAILS=1"* ]]
}

@test "batch scan keeps the app when leftover discovery times out after receipt work (#1383)" {
    # Machine-wide receipt walks can exhaust the shared deadline; leftover
    # discovery then returns 124. That must narrow to the selected app, not
    # abort with "nothing was removed".
    run env HOME="$HOME/batch-leftover-timeout" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

app_path="$HOME/Applications/UniFi-Discover.app"
mkdir -p "$app_path"
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf 'com.example.unifi\n'; }
official_uninstaller_vendor() { return 1; }
uninstall_bundle_id_has_surviving_sibling() { return 1; }
uninstall_live_bundle_has_other_install() {
    # Sibling scan finished with a complete "no sibling" proof, but burned
    # the shared wall clock so leftover discovery has no budget left.
    _MOLE_UNINSTALL_DISCOVERY_DEADLINE=$SECONDS
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
    return 1
}
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
get_path_size_kb() { printf '4\n'; }
find_app_files() { return 124; }
get_diagnostic_report_paths_for_app() { echo "UNEXPECTED_DIAG"; return 99; }
find_app_system_files() { echo "UNEXPECTED_SYSTEM"; return 99; }
discover_login_item_helper_bundle_ids() { return 0; }
has_sensitive_data() { return 1; }

selected_apps=("0|$app_path|UniFi Discover|com.example.unifi|0|Never")
running_apps=()
sudo_apps=()
brew_cask_apps=()
blocked_apps=()
manual_removal_apps=()
leftover_notes=()
app_details=()
total_estimated_size=0
rc=0
_batch_scan_app_details || rc=$?
printf 'RC=%s DETAILS=%s\n' "$rc" "${#app_details[@]}"
# The note waits for the preview instead of printing over the scan spinner.
printf 'NOTES=%s\n' "${leftover_notes[*]-}"
# Plan must exist: one detail row, app-only (no leftover encoding of UNEXPECTED_*)
[[ $rc -eq 0 && ${#app_details[@]} -eq 1 ]] || exit 1
printf 'DETAIL=%s\n' "${app_details[0]}"
INNER

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=0 DETAILS=1"* ]] || return 1
    [[ "$output" == *"NOTES="*"|Leftovers kept (scan timed out)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DIAG"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SYSTEM"* ]] || return 1
}

# ---------------------------------------------------------------------------
# #723: Trash routing default and --permanent flag
# ---------------------------------------------------------------------------

@test "uninstall main sets MOLE_DELETE_MODE=trash by default" {
    local apps_cache
    apps_cache="$(mktemp "${BATS_TEST_TMPDIR:-$BATS_RUN_TMPDIR:-$HOME}/tmp-723-trash.XXXXXX")"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        APPS_CACHE_FILE="$apps_cache" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
start_uninstall_interactive_screen() { :; }
stop_uninstall_interactive_screen() { :; }
scan_applications() { printf '%s\n' "$APPS_CACHE_FILE"; }
load_applications() { return 0; }
drain_pending_input() { :; }
select_apps_for_uninstall() {
    printf 'delete_mode=%s\n' "${MOLE_DELETE_MODE:-unset}"
    _MOLE_MENU_USER_QUIT=1
    return 1
}

main
INNER

    rm -f "$apps_cache"
    [ "$status" -eq 0 ]
    [[ "$output" == *"delete_mode=trash"* ]]
}

@test "uninstall main sets MOLE_DELETE_MODE=permanent with --permanent flag" {
    local apps_cache
    apps_cache="$(mktemp "${BATS_TEST_TMPDIR:-$BATS_RUN_TMPDIR:-$HOME}/tmp-723-perm.XXXXXX")"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        APPS_CACHE_FILE="$apps_cache" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
start_uninstall_interactive_screen() { :; }
stop_uninstall_interactive_screen() { :; }
scan_applications() { printf '%s\n' "$APPS_CACHE_FILE"; }
load_applications() { return 0; }
drain_pending_input() { :; }
select_apps_for_uninstall() {
    printf 'delete_mode=%s\n' "${MOLE_DELETE_MODE:-unset}"
    _MOLE_MENU_USER_QUIT=1
    return 1
}

main --permanent
INNER

    rm -f "$apps_cache"
    [ "$status" -eq 0 ]
    [[ "$output" == *"delete_mode=permanent"* ]]
}

run_uninstall_main_with_data_probe() {
    local apps_cache
    apps_cache="$(mktemp "${BATS_TEST_TMPDIR:-$BATS_RUN_TMPDIR:-$HOME}/tmp-with-data.XXXXXX")"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        APPS_CACHE_FILE="$apps_cache" MOLE_UNINSTALL_WITH_DATA=1 \
        /bin/bash --noprofile --norc -s -- "$@" << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
start_uninstall_interactive_screen() { :; }
stop_uninstall_interactive_screen() { :; }
scan_applications() { printf '%s\n' "$APPS_CACHE_FILE"; }
load_applications() { return 0; }
drain_pending_input() { :; }
select_apps_for_uninstall() {
    printf 'with_data=%s delete_mode=%s\n' "${MOLE_UNINSTALL_WITH_DATA:-unset}" "${MOLE_DELETE_MODE:-unset}"
    _MOLE_MENU_USER_QUIT=1
    return 1
}

main "$@"
INNER

    rm -f "$apps_cache"
}

@test "uninstall main takes the data selection from its flags, never the environment" {
    run_uninstall_main_with_data_probe --with-data
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"with_data=1 delete_mode=trash"* ]] || return 1

    # An inherited environment value never changes the selection: the default
    # is the app's own identifier data, and --keep-data starts with none.
    run_uninstall_main_with_data_probe
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"with_data=own delete_mode=trash"* ]] || return 1

    run_uninstall_main_with_data_probe --keep-data
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"with_data=0 delete_mode=trash"* ]] || return 1

    run_uninstall_main_with_data_probe --with-data --permanent
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"with_data=1 delete_mode=permanent"* ]] || return 1
}

@test "uninstall main still rejects unknown flags next to --with-data" {
    run_uninstall_main_with_data_probe --with-datas
    [ "$status" -eq 1 ] || return 1
    [[ "$output" == *"Unknown uninstall option: --with-datas"* ]] || return 1
    [[ "$output" != *"with_data="* ]]
}

# ---------------------------------------------------------------------------
# --list: read-only inventory of installable app names (PR #755 scope)
# ---------------------------------------------------------------------------

@test "uninstall --list prints table with NAME, BUNDLE ID, UNINSTALL NAME, SIZE" {
    local apps_cache
    apps_cache="$(mktemp "${BATS_TEST_TMPDIR:-$BATS_RUN_TMPDIR:-$HOME}/tmp-list-text.XXXXXX")"
    # Format matches load_applications: epoch|app_path|app_name|bundle_id|size|last_used|size_kb
    cat > "$apps_cache" << 'CACHE'
1700000000|/Applications/Slack.app|Slack|com.tinyspeck.slackmacgap|180MB|Today|184320
1700000000|/Applications/Zoom.app|Zoom|us.zoom.xos|140MB|Yesterday|143360
CACHE

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        APPS_CACHE_FILE="$apps_cache" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
scan_applications() { printf '%s\n' "$APPS_CACHE_FILE"; }
load_applications() {
    apps_data=()
    while IFS='|' read -r epoch app_path app_name bundle_id size last_used size_kb; do
        apps_data+=("$epoch|$app_path|$app_name|$bundle_id|$size|$last_used|${size_kb:-0}")
    done < "$1"
}
# Stub Homebrew so test stays hermetic and brew detection never fires.
is_homebrew_available() { return 1; }
get_brew_cask_name() { return 1; }
# Stubbed so the size column never probes a real /Applications bundle.
uninstall_app_is_steam_launcher() { return 1; }

# Force text mode by simulating a TTY for stdout via /dev/tty redirect not
# available in bats; instead pipe through a wrapper that fakes -t 1. Simplest:
# call the function directly so [[ -t 1 ]] uses bash's stdout (the bats pipe).
# We accept the function emits JSON when piped; assert against JSON shape too.
main --list
INNER

    rm -f "$apps_cache"
    [ "$status" -eq 0 ]
    # Bats pipes stdout, so output is JSON. Assert both apps and uninstall_name.
    [[ "$output" == *'"name": "Slack"'* ]] || return 1
    [[ "$output" == *'"name": "Zoom"'* ]] || return 1
    [[ "$output" == *'"uninstall_name": "Slack"'* ]] || return 1
    [[ "$output" == *'"bundle_id": "com.tinyspeck.slackmacgap"'* ]] || return 1
    [[ "$output" == *'"source": "App"'* ]]
}

@test "uninstall --list text table keeps the size column aligned for CJK uninstall names" {
    if ! /usr/bin/script -q /dev/null /usr/bin/true < /dev/null > /dev/null 2>&1; then
        skip "script cannot allocate a TTY in this environment"
    fi
    local apps_cache="$BATS_TEST_TMPDIR/list-cjk.cache"
    # 15 CJK characters: 30 cells and 45 bytes, longer than the 28-cell column.
    cat > "$apps_cache" << 'CACHE'
1700000000|/Applications/Slack.app|Slack|com.tinyspeck.slackmacgap|180MB|Today|184320
1700000000|/Applications/Music163.app|网易云音乐网易云音乐网易云音乐|com.netease.163music|90MB|Today|92160
1700000000|/Applications/WeChat.app|微信|com.tencent.xinWeChat|20MB|Today|20480
CACHE
    local driver="$BATS_TEST_TMPDIR/list-cjk.sh"
    cat > "$driver" << 'DRIVER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
scan_applications() { printf '%s\n' "$APPS_CACHE_FILE"; }
load_applications() {
    apps_data=()
    while IFS='|' read -r epoch app_path app_name bundle_id size last_used size_kb; do
        apps_data+=("$epoch|$app_path|$app_name|$bundle_id|$size|$last_used|${size_kb:-0}")
    done < "$1"
}
is_homebrew_available() { return 1; }
get_brew_cask_name() { return 1; }
uninstall_app_is_steam_launcher() { return 1; }
main --list
DRIVER

    local raw="$BATS_TEST_TMPDIR/list-cjk.raw"
    PROJECT_ROOT="$PROJECT_ROOT" HOME="$HOME" MOLE_TEST_NO_AUTH=1 TERM=xterm-256color \
        APPS_CACHE_FILE="$apps_cache" LANG=en_US.UTF-8 \
        /usr/bin/script -q "$raw" /bin/bash --noprofile --norc "$driver" < /dev/null > /dev/null 2>&1 || true

    # Print the display column where each row's size starts; a byte slice or
    # byte padding moves the CJK row's size left, and a split character makes
    # the table invalid UTF-8.
    run python3 -I -c '
import sys, unicodedata
text = open(sys.argv[1], "rb").read().decode("utf-8", "replace")
if "\ufffd" in text:
    print("SPLIT")
def width(s):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in s)
for line in text.replace("\r", "").splitlines():
    for size in ("180MB", "90MB", "20MB"):
        if line.rstrip().endswith(size):
            print(size, width(line.rstrip()))
' "$raw"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"180MB 107"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"90MB 107"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"20MB 107"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"SPLIT"* ]] || { echo "$output"; return 1; }
}

@test "uninstall --list emits JSON array when stdout is piped" {
    local apps_cache
    apps_cache="$(mktemp "${BATS_TEST_TMPDIR:-$BATS_RUN_TMPDIR:-$HOME}/tmp-list-json.XXXXXX")"
    cat > "$apps_cache" << 'CACHE'
1700000000|/Applications/Slack.app|Slack|com.tinyspeck.slackmacgap|180MB|Today|184320
CACHE

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        APPS_CACHE_FILE="$apps_cache" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
scan_applications() { printf '%s\n' "$APPS_CACHE_FILE"; }
load_applications() {
    apps_data=()
    while IFS='|' read -r epoch app_path app_name bundle_id size last_used size_kb; do
        apps_data+=("$epoch|$app_path|$app_name|$bundle_id|$size|$last_used|${size_kb:-0}")
    done < "$1"
}
is_homebrew_available() { return 1; }
get_brew_cask_name() { return 1; }
# Stubbed so the size column never probes a real /Applications bundle.
uninstall_app_is_steam_launcher() { return 1; }

main --list
INNER

    rm -f "$apps_cache"
    [ "$status" -eq 0 ]
    # Output should start with '[' and end with ']' to be a valid JSON array.
    [[ "${output:0:1}" == "[" ]] || return 1
    [[ "${output: -1}" == "]" ]] || return 1
    # Round-trip via python to confirm it parses as JSON.
    if command -v python3 > /dev/null; then
        printf '%s\n' "$output" | python3 -c 'import sys, json; d=json.load(sys.stdin); assert isinstance(d, list) and len(d)==1 and d[0]["name"]=="Slack"'
    fi
}

@test "uninstall --list JSON preserves control bytes in discovered app paths" {
    command -v python3 > /dev/null || skip "python3 required for strict JSON decoding"
    local name app
    name=$'Probe\t\f\b\001\037"\\文.app'
    app="$HOME/Applications/$name"
    mkdir -p "$app/Contents"
    cat > "$app/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.mole.audit</string>
<key>CFBundleName</key><string>Audit Probe</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST

    run env PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=0 \
        MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }
pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
is_homebrew_available() { return 1; }
main --list
INNER

    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    printf '%s\n' "$output" | python3 -c '
import json, sys
rows = json.load(sys.stdin)
assert len(rows) == 1, rows
row = rows[0]
assert row["path"] == sys.argv[1], row
assert row["bundle_id"] == "com.example.mole.audit", row
assert row["source"] == "App", row
' "$app"
}


@test "uninstall inventory leaves out paths its row format cannot carry, cold and warm" {
    local apps_root="$HOME/Applications"
    local elsewhere="$HOME/Elsewhere"
    local app n=0
    # A real folder named like the prefix a pipe truncates the path to, so the
    # broken row would pass a plain existence check.
    mkdir -p "$apps_root/Group" "$elsewhere/Pkg"
    for app in \
        "$apps_root/Plain.app" \
        "$apps_root/Foo.app" \
        "$apps_root/Foo.app|X.app" \
        "$apps_root/Group|One/Real.app" \
        "$apps_root/Pipe|Probe.app" \
        "$apps_root/New"$'\n'"Line.app" \
        "$elsewhere/Pkg|Odd.app"; do
        n=$((n + 1))
        mkdir -p "$app/Contents"
        cat > "$app/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.mole.pipepath$n</string>
<key>CFBundleName</key><string>Fixture$n</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
    done

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APPS_ROOT="$apps_root" ELSEWHERE="$elsewhere" \
        MOLE_TEST_NO_AUTH=1 MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=0 \
        MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
defaults() { return 1; }
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM

uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }
pkg_receipt_nonstandard_app_paths() { printf '%s\n' "$ELSEWHERE/Pkg|Odd.app"; }
start_uninstall_metadata_refresh() { :; }
is_homebrew_available() { return 1; }

# What the app menu would offer: one listed path per row, relative to HOME.
menu_paths() {
    local apps_file row row_path
    apps_file=$(scan_applications)
    load_applications "$apps_file"
    for row in "${apps_data[@]}"; do
        IFS='|' read -r _ row_path _ <<< "$row"
        printf '%s\n' "${row_path#"$HOME"/}"
    done | LC_ALL=C sort
}

# The guard as it was before this fix: every path passes.
guard_body=$(declare -f uninstall_app_path_is_listable)
uninstall_app_path_is_listable() { return 0; }
before=$(menu_paths)
eval "$guard_body"
rm -rf "$HOME/.cache/mole"

cold=$(menu_paths)
warm=$(menu_paths)
expected=$'Applications/Foo.app\nApplications/Plain.app'

printf 'BEFORE:\n%s\nCOLD:\n%s\nWARM:\n%s\n' "$before" "$cold" "$warm"

# Before: the pipe in a parent folder lists the real folder `Group` as an app,
# and the pkg-receipt path lists the real folder `Pkg`.
printf '%s\n' "$before" | grep -Fxq 'Applications/Group' || { echo "fixture no longer reproduces the Group row" >&2; exit 1; }
printf '%s\n' "$before" | grep -Fxq 'Elsewhere/Pkg' || { echo "fixture no longer reproduces the Pkg row" >&2; exit 1; }

# After: only the two real apps are offered, cold and warm, in the same order.
[[ "$cold" == "$expected" ]] || { echo "cold menu rows wrong" >&2; exit 1; }
[[ "$warm" == "$expected" ]] || { echo "warm menu rows wrong" >&2; exit 1; }

# By name: a pipe path's pieces name nothing, and the same-name app stays exact.
# The menu helper ran in a subshell, so load the rows into this shell first.
load_applications "$(scan_applications)"
for name in "One/Real" "Group" "Pkg" "Odd" "Probe" "Line"; do
    selected_apps=()
    match_apps_by_name "$name" > /dev/null 2>&1 || true
    [[ ${#selected_apps[@]} -eq 0 ]] || { echo "name '$name' selected ${selected_apps[*]}" >&2; exit 1; }
done
selected_apps=()
match_apps_by_name "Foo" > /dev/null 2>&1 || true
[[ ${#selected_apps[@]} -eq 1 ]] || { echo "Foo selected ${#selected_apps[@]} apps" >&2; exit 1; }
IFS='|' read -r _ selected_path _ <<< "${selected_apps[0]}"
[[ "$selected_path" == "$APPS_ROOT/Foo.app" ]] || { echo "Foo selected $selected_path" >&2; exit 1; }

# The folders the pipes truncate to are untouched.
[[ -d "$APPS_ROOT/Group" && -d "$ELSEWHERE/Pkg" ]] || exit 1

# The guard itself, including a path that reaches it whole with a newline.
must_list() { uninstall_app_path_is_listable "$1" || { echo "guard refused '$1'" >&2; exit 1; }; }
must_skip() { if uninstall_app_path_is_listable "$1"; then echo "guard accepted '$1'" >&2; exit 1; fi; }
must_list "/Applications/Plain.app"
must_list "/Applications/Plain.APP"
must_list $'/Applications/Caf\303\251\tTab.app'
must_skip "/Applications/Pipe|Probe.app"
must_skip $'/Applications/New\nLine.app'
must_skip "/Applications/Group"
must_skip "Plain.app"
EOF
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
}

@test "uninstall inventory ignores the folder a newline truncates to when per-path stat runs" {
    local apps_root="$HOME/Applications" n=0
    mkdir -p "$apps_root/Group" "$apps_root/Group"$'\n'"/Real.app/Contents" "$apps_root/Plain.app/Contents" "$HOME/bin"
    local plist
    for plist in "$apps_root/Group"$'\n'"/Real.app/Contents/Info.plist" "$apps_root/Plain.app/Contents/Info.plist"; do
        n=$((n + 1))
        cat > "$plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.mole.nl$n</string>
<key>CFBundleName</key><string>Fixture$n</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
    done
    # Fail the batched "%m%t%N" call so the walk takes its per-path fallback, which
    # prints a newline path as two lines and has no .app filter of its own.
    cat > "$HOME/bin/stat" << 'SH'
#!/bin/bash
for a in "$@"; do [[ "$a" == "%m%t%N" ]] && exit 1; done
exec /usr/bin/stat "$@"
SH
    chmod +x "$HOME/bin/stat"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=0 \
        MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
STAT_BSD="$HOME/bin/stat"
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }
pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
is_homebrew_available() { return 1; }
load_applications "$(scan_applications)"
for row in "${apps_data[@]}"; do
    IFS='|' read -r _ row_path _ <<< "$row"
    printf '%s\n' "${row_path#"$HOME"/}"
done | LC_ALL=C sort
EOF
    [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
    [ "$output" = "Applications/Plain.app" ] || { printf '%s\n' "$output"; return 1; }
}

@test "uninstall --list JSON leaves out paths its row format cannot carry and keeps their neighbours" {
    command -v python3 > /dev/null || skip "python3 required for strict JSON decoding"
    local apps_root="$HOME/Applications"
    local app n=0
    mkdir -p "$apps_root/Group"
    for app in \
        "$apps_root/Plain.app" \
        "$apps_root/Group|One/Real.app" \
        "$apps_root/Pipe|Probe.app"; do
        n=$((n + 1))
        mkdir -p "$app/Contents"
        cat > "$app/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.mole.pipelist$n</string>
<key>CFBundleName</key><string>Fixture$n</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
    done

    local pass
    for pass in cold warm; do
        run env PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
            MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=0 \
            MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }
pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
is_homebrew_available() { return 1; }
main --list
INNER
        [ "$status" -eq 0 ] || { printf '%s %s\n' "$pass" "$output"; return 1; }
        printf '%s\n' "$output" | python3 -c '
import json, sys
rows = json.load(sys.stdin)
paths = [r["path"] for r in rows]
assert paths == [sys.argv[1] + "/Plain.app"], paths
' "$apps_root" || { printf '%s pass: %s\n' "$pass" "$output"; return 1; }
    done
}

@test "uninstall --list with empty scan returns empty JSON array" {
    local apps_cache
    apps_cache="$(mktemp "${BATS_TEST_TMPDIR:-$BATS_RUN_TMPDIR:-$HOME}/tmp-list-empty.XXXXXX")"
    # Non-empty file so load_applications doesn't bail early on size check.
    echo "" > "$apps_cache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        APPS_CACHE_FILE="$apps_cache" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
scan_applications() { printf '%s\n' "$APPS_CACHE_FILE"; }
load_applications() {
    apps_data=()
    return 0
}
is_homebrew_available() { return 1; }
get_brew_cask_name() { return 1; }
# Stubbed so the size column never probes a real /Applications bundle.
uninstall_app_is_steam_launcher() { return 1; }

main --list
INNER

    rm -f "$apps_cache"
    [ "$status" -eq 0 ]
    [[ "$output" == "[]" ]]
}

@test "uninstall --list flags brew-managed apps with cask uninstall_name" {
    local apps_cache
    apps_cache="$(mktemp "${BATS_TEST_TMPDIR:-$BATS_RUN_TMPDIR:-$HOME}/tmp-list-brew.XXXXXX")"
    cat > "$apps_cache" << 'CACHE'
1700000000|/Applications/Visual Studio Code.app|Visual Studio Code|com.microsoft.VSCode|420MB|Today|430080
CACHE

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        APPS_CACHE_FILE="$apps_cache" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
scan_applications() { printf '%s\n' "$APPS_CACHE_FILE"; }
load_applications() {
    apps_data=()
    while IFS='|' read -r epoch app_path app_name bundle_id size last_used size_kb; do
        apps_data+=("$epoch|$app_path|$app_name|$bundle_id|$size|$last_used|${size_kb:-0}")
    done < "$1"
}
# Force brew-managed result.
is_homebrew_available() { return 0; }
get_brew_cask_name() { printf '%s' "visual-studio-code"; return 0; }
# Keep the listing snapshot off the real Caskroom and PATH brew.
_mole_brew_prepare_batch_inventory() { :; }
uninstall_app_is_steam_launcher() { return 1; }

main --list
INNER

    rm -f "$apps_cache"
    [ "$status" -eq 0 ]
    [[ "$output" == *'"uninstall_name": "visual-studio-code"'* ]] || return 1
    [[ "$output" == *'"source": "Homebrew"'* ]]
}

_list_brew_snapshot_runner() {
    HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        BREW_LIST_RC="$1" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

log_operation_session_start() { :; }
scan_applications() {
    local f="$HOME/apps-cache"
    : > "$f"
    local name
    for name in Alpha Bee Gamma; do
        mkdir -p "$HOME/Applications/$name.app"
        printf '1700000000|%s|%s|com.example.%s|1MB|Today|1024\n' \
            "$HOME/Applications/$name.app" "$name" "$name" >> "$f"
    done
    printf '%s\n' "$f"
}
load_applications() {
    apps_data=()
    while IFS='|' read -r epoch app_path app_name bundle_id size last_used size_kb; do
        apps_data+=("$epoch|$app_path|$app_name|$bundle_id|$size|$last_used|${size_kb:-0}")
    done < "$1"
}
uninstall_app_is_steam_launcher() { return 1; }
mkdir -p "$HOME/Caskroom/bee/1.0/Bee.app"
_mole_brew_caskroom_roots() {
    echo room >> "$HOME/room-scans"
    printf '%s\n' "$HOME/Caskroom"
}
brew() {
    echo "$*" >> "$HOME/brew-calls"
    case "$1" in
        list)
            [[ "$BREW_LIST_RC" == 0 ]] || return "$BREW_LIST_RC"
            printf 'bee\n'
            ;;
        info) printf '%s\n' "$HOME/Applications/Bee.app (App)" ;;
        *) return 1 ;;
    esac
}

rc=0
main --list || rc=$?
echo "rc=$rc"
echo "list_calls=$(grep -c '^list' "$HOME/brew-calls" || true)"
echo "room_scans=$(grep -c . "$HOME/room-scans" 2> /dev/null || echo 0)"
INNER
}

@test "uninstall --list takes one Homebrew snapshot for every row" {
    run _list_brew_snapshot_runner 0
    [ "$status" -eq 0 ]
    [[ "$output" == *'"uninstall_name": "bee"'* ]] || return 1
    [[ "$output" == *'"name": "Alpha", "bundle_id": "com.example.Alpha", "source": "App"'* ]] || return 1
    [[ "$output" == *'"name": "Gamma", "bundle_id": "com.example.Gamma", "source": "App"'* ]] || return 1
    [[ "$output" == *$'\n'"rc=0"$'\n'* ]] || return 1
    # One `brew list --cask` and one Caskroom scan, not one per app row. The
    # second roots call is the staged-link check of the one claimed cask.
    [[ "$output" == *$'\n'"list_calls=1"$'\n'* ]] || return 1
    [[ "${lines[${#lines[@]} - 1]}" == "room_scans=2" ]]
}

@test "uninstall --list keeps rows as App when the Homebrew snapshot times out" {
    run _list_brew_snapshot_runner 124
    [ "$status" -eq 0 ]
    [[ "$output" == *$'\n'"rc=0"$'\n'* ]] || return 1
    [[ "$output" != *'"source": "Homebrew"'* ]] || return 1
    [[ "$output" == *'"name": "Bee", "bundle_id": "com.example.Bee", "source": "App"'* ]]
}

@test "uninstall --list propagates a signal from the Homebrew snapshot" {
    run _list_brew_snapshot_runner 130
    [ "$status" -eq 0 ]
    [[ "${lines[0]}" == "rc=130" ]] || return 1
    [[ "$output" != *'"name"'* ]]
}

# Regression tests for #940: warn about background jobs that survive uninstall.
# Detection is launchctl-only. sfltool dumpbtm is deliberately not used:
# unprivileged dumpbtm pops the macOS "sfltool wants to make changes"
# admin-password dialog on every uninstall batch.
_bg_items_runner() {
    HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        DETAIL="$1" SUCCESS_PATH="$2" LAUNCHCTL_RC="${3:-113}" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
launchctl() { return "${LAUNCHCTL_RC}"; }
background_items_warning_apps=()
_uninstall_match_loaded_background_items "$DETAIL" -- "$SUCCESS_PATH"
printf '%s\n' "${background_items_warning_apps[0]:-}"
EOF
}

@test "_uninstall_match_loaded_background_items reports app whose job is still loaded" {
    local detail="Paste|/Applications/Paste.app|com.wiheads.paste|0|||false|false|false||||"

    result="$(_bg_items_runner "$detail" "/Applications/Paste.app" 0)"

    [ "$result" = "Paste" ]
}

@test "_uninstall_match_loaded_background_items stays silent when no job is loaded" {
    local detail="Paste|/Applications/Paste.app|com.wiheads.paste|0|||false|false|false||||"

    result="$(_bg_items_runner "$detail" "/Applications/Paste.app" 113)"

    [ -z "$result" ]
}

@test "_uninstall_match_loaded_background_items checks helper ids under the sibling guard" {
    # Sibling guard demotes bundle_id to "unknown" while helper ids stay
    # valid; a loaded helper job must still be reported.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

helpers=$(printf 'com.wiheads.paste.helper' | base64)
detail="Paste|/Applications/Paste.app|unknown|0|||false|false|false||||$helpers|guard"

background_items_warning_apps=()
launchctl() { [[ "$2" == *"com.wiheads.paste.helper"* ]] && return 0 || return 113; }
_uninstall_match_loaded_background_items "$detail" -- "/Applications/Paste.app"
[[ "${background_items_warning_apps[0]}" == "Paste" ]] || exit 1

background_items_warning_apps=()
launchctl() { return 113; }
_uninstall_match_loaded_background_items "$detail" -- "/Applications/Paste.app"
[[ ${#background_items_warning_apps[@]} -eq 0 ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "uninstall warns only for a loaded reviewed daemon pointing into the removed app (#2731)" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

app="$HOME/NetBird.app"
plist=/Library/LaunchDaemons/netbird.plist
review=$(printf '%s' "$plist" | base64)
detail="NetBird|$app|io.netbird.client|0|||false|false|false|||$review|"
# The GUI is gone, but its installer left an absolute symlink to the missing binary.
ln -s "$app/Contents/MacOS/netbird" "$HOME/netbird"
loaded_program="$HOME/netbird"
loaded_plist="$plist"
run_with_timeout() { shift; "$@"; }
launchctl() {
    [[ "$1" == print && "$2" == system/netbird ]] || return 113
    printf 'system/netbird = {\n\tpath = %s\n\tprogram = %s\n}\n' "$loaded_plist" "$loaded_program"
}
review_only_system_leftovers=("$plist")
check_job() {
    background_items_warning_apps=() daemon_guidance=()
    _uninstall_match_loaded_background_items "$detail" -- "${2:-$app}"
    [[ ${#background_items_warning_apps[@]} -eq 0 ]] || exit 1
    if [[ "$1" == warn ]]; then
        [[ "${daemon_guidance[*]}" == *"NetBird"*"sudo launchctl bootout system/netbird"* ]] || exit 1
    else
        [[ ${#daemon_guidance[@]} -eq 0 ]] || exit 1
    fi
}
check_job warn
check_job quiet "$HOME/Other.app"
loaded_plist=/Library/LaunchDaemons/other.plist
check_job quiet
# Conflicting launchctl fields are not evidence for a privileged command.
loaded_plist+=$'\n\tpath = '"$plist"
check_job quiet
loaded_plist="$plist"
loaded_program=$'/opt/example\n\tprogram = '"$app/Contents/helper"
check_job quiet
for loaded_program in "$HOME/NetBird.app.backup/netbird" "$app/../other" "$HOME/Cellar/netbird/bin/netbird"; do
    check_job quiet
done
loaded_program="$HOME/netbird"
MOLE_TEST_NO_AUTH=1 check_job quiet
mkdir "$app"
check_job quiet
rmdir "$app"
launchctl() { return 113; }
check_job quiet
unlink "$HOME/netbird"
EOF

    [ "$status" -eq 0 ]
}

@test "uninstall summary gives manual bootout guidance only for verified system jobs" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

app="$HOME/Example.app"
plist=/Library/LaunchDaemons/example.plist
second=/Library/LaunchDaemons/example.helper.plist
review=$(printf '%s\n' "$plist" "$second" '/Library/LaunchDaemons/bad;label.plist' | base64 | tr -d '\n')
detail="Example|$app|org.example.app|0|||false|false|false|||$review|"
link="$HOME/example \\ctool"
ln -s "$app/Contents/MacOS/example" "$link"
run_with_timeout() { shift; "$@"; }
sudo() { echo unexpected-sudo >> "$HOME/calls"; return 1; }
launchctl() {
    printf '%s\n' "$*" >> "$HOME/calls"
    case "$*" in
        'print gui/'*'/org.example.app') return 0 ;;
        'print system/example') printf 'system/example = {\n\tpath = %s\n\tprogram = %s\n}\n' "$plist" "$link" ;;
        'print system/example.helper') printf 'system/example.helper = {\n\tpath = %s\n\tprogram = %s\n}\n' "$second" "$app/Contents/helper" ;;
        *) return 113 ;;
    esac
}
# Only the first plist survived. The second job's program was a direct path.
success_count=1 failed_count=0 total_size_freed=0
failed_items=() success_items=("$app") review_only_system_leftovers=("$plist")
system_extension_warning_apps=() running_at_uninstall_apps=()
background_items_warning_apps=() daemon_guidance=()
_uninstall_match_loaded_background_items "$detail" -- "$app"
summary=$(_batch_render_summary)
printf '%s\n' "$summary"
[[ "$summary" == *"System Settings > Login Items & Extensions"* ]] || exit 1
grep -Fxq '  sudo launchctl bootout system/example' <<< "$summary" || exit 1
grep -Fxq '  sudo launchctl bootout system/example.helper' <<< "$summary" || exit 1
[[ "$summary" == *"$plist"* && "$summary" != *"$second"* ]] || exit 1
[[ "$summary" == *"$link"* && "$summary" != *"$app/Contents/helper"* ]] || exit 1
[[ "$(grep -c '^print system/' "$HOME/calls")" == 2 ]] || exit 1
[[ "$(wc -l < "$HOME/calls" | tr -d ' ')" == 3 && -L "$link" ]] || exit 1
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "_uninstall_match_loaded_background_items stays quiet in test mode" {
    # Test mode must not probe launchctl at all; summaries stay silent so
    # end-to-end uninstall tests never see a background-item warning.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
launchctl() { return 0; }
detail="Paste|/Applications/Paste.app|com.wiheads.paste|0|||false|false|false||||"
background_items_warning_apps=()
_uninstall_match_loaded_background_items "$detail" -- "/Applications/Paste.app"
[[ ${#background_items_warning_apps[@]} -eq 0 ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "_uninstall_match_loaded_background_items skips apps that were not successfully removed" {
    local detail="Paste|/Applications/Paste.app|com.wiheads.paste|0|||false|false|false||||"

    result="$(_bg_items_runner "$detail" "/Applications/OtherApp.app" 0)"

    [ -z "$result" ]
}

@test "_uninstall_match_loaded_background_items ignores unknown bundle id without helpers" {
    local detail="Paste|/Applications/Paste.app|unknown|0|||false|false|false||||"

    result="$(_bg_items_runner "$detail" "/Applications/Paste.app" 0)"

    [ -z "$result" ]
}

@test "execution spinner starts before the same-bundle re-scan (#1340 family)" {
    # The pre-teardown re-scan can burn tens of seconds on a large receipt
    # set. When the spinner started after it, the Enter confirm was followed
    # by dead silence and users read the prompt as hung. Pin the order
    # inside _batch_execute_removals.
    local body spin_line scan_line
    body=$(awk '/^_batch_execute_removals\(\)/{f=1} f{n++; print n": "$0} f && /^\}/{exit}' \
        "$PROJECT_ROOT/lib/uninstall/batch.sh")
    spin_line=$(printf '%s\n' "$body" | command grep -m1 'start_inline_spinner' | cut -d: -f1)
    scan_line=$(printf '%s\n' "$body" | command grep -m1 'uninstall_live_bundle_has_other_install' | cut -d: -f1)
    [[ -n "$spin_line" && -n "$scan_line" ]] || {
        echo "expected both calls inside _batch_execute_removals"
        return 1
    }
    [[ "$spin_line" -lt "$scan_line" ]] || {
        echo "spinner starts at line $spin_line, after the re-scan at $scan_line"
        return 1
    }
}

@test "Homebrew output does not interleave with the uninstall spinner" {
    run python3 "$PROJECT_ROOT/tests/uninstall_brew_output_pty.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "match_apps_by_name joins multi-word args into one exact app name (#1365)" {
    # `mo uninstall Tor Browser` arrives as two words; "Tor" alone
    # substring-matched WebSTORm. The joined words exactly name an
    # installed app, so that must be the single match.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/WebStorm.app|WebStorm|com.jetbrains.WebStorm|3.06 GB|1000000|3208960"
	"1001|$HOME/Applications/Tor Browser.app|Tor Browser|org.torproject.torbrowser|501.8 MB|1000001|513843"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "Tor" "Browser"
echo "count=${#selected_apps[@]}"
echo "match=${selected_apps[0]}"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"count=1"* ]] || return 1
    [[ "$output" == *"Tor Browser"* ]] || return 1
    [[ "$output" != *"WebStorm"* ]] || return 1
}

@test "match_apps_by_name keeps per-word matching when the joined form names nothing" {
    # Two genuinely separate app queries must keep working after the
    # joined-form check: "TestApp2 TestApp3" names no single app.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/TestApp2.app|TestApp2|com.example.TestApp2|500 MB|1000001|512000"
	"1001|$HOME/Applications/TestApp3.app|TestApp3|com.example.TestApp3|300 MB|1000002|307200"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "TestApp2" "TestApp3"
echo "count=${#selected_apps[@]}"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"count=2"* ]] || return 1
}

@test "match_apps_by_name keeps two-app meaning when every word exactly names its own app" {
    # With Foo.app, Bar.app, and "Foo Bar.app" all installed, the joined
    # interpretation must not silently swallow the original two-app query.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|$HOME/Applications/Foo.app|Foo|com.example.foo|100 MB|1000000|102400"
	"1001|$HOME/Applications/Bar.app|Bar|com.example.bar|100 MB|1000001|102400"
	"1002|$HOME/Applications/Foo Bar.app|Foo Bar|com.example.foobar|100 MB|1000002|102400"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "Foo" "Bar"
echo "count=${#selected_apps[@]}"
printf 'sel=%s\n' "${selected_apps[@]}"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"count=2"* ]] || return 1
    [[ "$output" == *"|Foo|"* ]] || return 1
    [[ "$output" == *"|Bar|"* ]] || return 1
    [[ "$output" != *"Foo Bar"* ]] || return 1
}

@test "match_apps_by_name takes the app whose name holds the joined words before matching each word" {
    # zsh cannot pass "T3 Code (Beta)" unquoted, so `mo uninstall T3 Code`
    # arrives as two words; "Code" alone also matched Xcode and CrommaCode.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|/Applications/T3 Code (Beta).app|T3 Code (Beta)|com.t3tools.t3code|584.3 MB|1000000|570572"
	"1001|/Applications/Xcode.app|Xcode|com.apple.dt.Xcode|5.32 GB|1000001|5195312"
	"1002|/Applications/CrommaCode.app|CrommaCode|ai.cromma.bees|132.6 MB|1000002|129492"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name "T3" "Code"
echo "count=${#selected_apps[@]}"
printf 'sel=%s\n' "${selected_apps[@]}"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"count=1"* ]] || return 1
    [[ "$output" == *"|T3 Code (Beta)|"* ]] || return 1
    [[ "$output" != *"|Xcode|"* ]] || return 1
    [[ "$output" != *"|CrommaCode|"* ]] || return 1
}

@test "match_apps_by_name selects nothing for blank words" {
    # A blank word is a substring of every name: `mo uninstall ""` put every
    # installed app into one confirmation, and " " every name with a space.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
apps_data=(
	"1000|/Applications/T3 Code (Beta).app|T3 Code (Beta)|com.t3tools.t3code|584.3 MB|1000000|570572"
	"1001|/Applications/Xcode.app|Xcode|com.apple.dt.Xcode|5.32 GB|1000001|5195312"
)
selected_apps=()
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
match_apps_by_name ""
echo "empty=${#selected_apps[@]}"
match_apps_by_name " "
echo "space=${#selected_apps[@]}"
match_apps_by_name "" ""
echo "two_empty=${#selected_apps[@]}"
match_apps_by_name "" "Xcode"
echo "with_name=${#selected_apps[@]}"
printf 'sel=%s\n' "${selected_apps[@]}"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"empty=0"* ]] || return 1
    [[ "$output" == *"space=0"* ]] || return 1
    [[ "$output" == *"two_empty=0"* ]] || return 1
    [[ "$output" == *"with_name=1"* ]] || return 1
    [[ "$output" == *"|Xcode|"* ]] || return 1
    [[ "$output" != *"|T3 Code (Beta)|"* ]] || return 1
}

@test "batch uninstall reports an inconclusive Homebrew scan before any removal (#1579, #1580)" {
    run env HOME="$HOME/batch-brew-failure" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

app_path="$HOME/Applications/TimedOut.app"
mkdir -p "$app_path"
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf 'com.example.TimedOut\n'; }
official_uninstaller_vendor() { return 1; }
uninstall_bundle_id_has_surviving_sibling() { return 1; }
uninstall_live_bundle_has_other_install() {
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
    return 1
}
pgrep() { return 1; }
get_brew_cask_name() { return 2; }
brew() { return 0; }
get_file_owner() { whoami; }
get_path_size_kb() { echo "UNEXPECTED_SIZE"; }
find_app_files() { echo "UNEXPECTED_DISCOVERY"; return 99; }
stop_launch_services() { echo "UNEXPECTED_TEARDOWN"; }
unregister_app_bundle() { echo "UNEXPECTED_TEARDOWN"; }
remove_login_item() { echo "UNEXPECTED_TEARDOWN"; }
force_kill_app() { echo "UNEXPECTED_TEARDOWN"; }
mole_delete() { echo "UNEXPECTED_DELETE"; }

selected_apps=("0|$app_path|TimedOut|com.example.TimedOut|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0
rc=0
MOLE_TEST_MODE=1 batch_uninstall_applications || rc=$?
printf 'RC=%s\n' "$rc"
[[ $rc -eq 1 ]]
INNER

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" == *"Homebrew ownership check"* ]] || return 1
    [[ "$output" == *"nothing was removed"* ]] || return 1
    [[ "$output" == *"'TimedOut' matches a Homebrew cask brew cannot read"* ]] || return 1
    [[ "$output" == *"brew info --cask"* ]] || return 1
    # A cask brew cannot parse still lists cleanly, so pointing the user at
    # `brew list --cask` diagnoses nothing.
    [[ "$output" != *"brew list --cask"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SIZE"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DISCOVERY"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_TEARDOWN"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DELETE"* ]]
}

@test "batch uninstall names the Homebrew error when brew itself cannot run" {
    run env HOME="$HOME/batch-brew-failure" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

app_path="$HOME/Applications/TimedOut.app"
mkdir -p "$app_path"
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf 'com.example.TimedOut\n'; }
official_uninstaller_vendor() { return 1; }
uninstall_bundle_id_has_surviving_sibling() { return 1; }
uninstall_live_bundle_has_other_install() {
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
    return 1
}
pgrep() { return 1; }
get_brew_cask_name() { return 2; }
brew() {
    printf 'Error: You have not agreed to the Xcode license agreements.\n' >&2
    return 1
}
get_file_owner() { whoami; }
get_path_size_kb() { echo "UNEXPECTED_SIZE"; }
find_app_files() { echo "UNEXPECTED_DISCOVERY"; return 99; }
stop_launch_services() { echo "UNEXPECTED_TEARDOWN"; }
unregister_app_bundle() { echo "UNEXPECTED_TEARDOWN"; }
remove_login_item() { echo "UNEXPECTED_TEARDOWN"; }
force_kill_app() { echo "UNEXPECTED_TEARDOWN"; }
mole_delete() { echo "UNEXPECTED_DELETE"; }

selected_apps=("0|$app_path|TimedOut|com.example.TimedOut|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0
rc=0
MOLE_TEST_MODE=1 batch_uninstall_applications || rc=$?
printf 'RC=%s\n' "$rc"
[[ $rc -eq 1 ]]
INNER

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" == *"nothing was removed"* ]] || return 1
    [[ "$output" == *"Homebrew itself failed: You have not agreed to the Xcode license agreements."* ]] || return 1
    [[ "$output" != *"matches a Homebrew cask brew cannot read"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DELETE"* ]]
}

@test "uninstall preview excludes protected leftovers before sizing and execution" {
    mkdir -p "$HOME/Applications/ChatGPT.app" "$HOME/Library/Logs/com.openai.codex" "$HOME/eligible-leftover"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
brew() { :; }
request_sudo_access() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
enter_alt_screen() { :; }
leave_alt_screen() { :; }
hide_cursor() { :; }
show_cursor() { :; }
remove_apps_from_dock() { :; }
force_kill_app() { :; }
stop_launch_services() { :; }
unregister_app_bundle() { :; }
bootout_login_item_helpers() { :; }
pgrep() { return 1; }
pkill() { :; }
get_file_owner() { whoami; }
get_path_size_kb() { echo 10; }
calculate_total_size() { printf '%s\n' "$1" > "$HOME/sized-plan"; echo 17; }
find_app_files() { printf '%s\n' "$HOME/Library/Logs/com.openai.codex" "$HOME/eligible-leftover"; }
find_app_system_files() { :; }
get_diagnostic_report_paths_for_app() {
    [[ "$3" == "$HOME/Library/Logs/DiagnosticReports" ]] || return 0
    printf '%s\n' "$HOME/Library/Logs/com.openai.codex"
}
_mole_complete_lsof_mode() { echo unexpected-lsof >> "$HOME/forbidden"; return 2; }
validate_path_for_deletion() { echo unexpected-validation >> "$HOME/forbidden"; return 2; }
remove_file_list() {
    [[ -n "$1" ]] || return 0
    printf '%s\n' "$1" >> "$HOME/executed-plan"
    [[ "$1" == "$HOME/eligible-leftover" ]] || return 1
    rmdir "$1"
}
mole_delete() { rmdir "$1"; }
selected_apps=("0|$HOME/Applications/ChatGPT.app|ChatGPT|unknown|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0
mole_test_select_all_uninstall_data
printf 'd\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > "$HOME/output.log" 2>&1
[[ "$(cat "$HOME/sized-plan")" == "$HOME/eligible-leftover" ]] || exit 1
[[ "$(cat "$HOME/executed-plan")" == "$HOME/eligible-leftover" ]] || exit 1
[[ -d "$HOME/Library/Logs/com.openai.codex" ]] || exit 1
[[ ! -e "$HOME/Applications/ChatGPT.app" && ! -e "$HOME/eligible-leftover" ]] || exit 1
[[ ! -e "$HOME/forbidden" ]] || { cat "$HOME/forbidden"; exit 1; }
! grep -q 'Logs/com.openai.codex' "$HOME/output.log" || exit 1
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; cat "$HOME/output.log"; return 1; }
}

@test "batch uninstall explains changed agent ownership once after the cleanup phase" {
    for preview in 0 1; do
        mkdir -p "$HOME/Applications/OwnedApp.app/Contents/MacOS" "$HOME/Library/LaunchAgents"
        touch "$HOME/Applications/OwnedApp.app/Contents/MacOS/OwnedApp"
        cat > "$HOME/Applications/OwnedApp.app/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.owned</string></dict></plist>
PLIST
        cat > "$HOME/Library/LaunchAgents/com.thirdparty.owned.plist" <<PLIST
<plist version="1.0"><dict><key>Program</key><string>$HOME/Applications/OwnedApp.app/Contents/MacOS/OwnedApp</string></dict></plist>
PLIST
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_DRY_RUN="$preview" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
export MOLE_TEST_TRASH_DIR="$HOME/Trash" MOLE_TEST_NO_AUTH=1
brew() { :; }
request_sudo_access() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
enter_alt_screen() { :; }
leave_alt_screen() { :; }
hide_cursor() { :; }
show_cursor() { :; }
remove_apps_from_dock() { :; }
pgrep() { return 1; }
stop_launch_services() {
    cat > "$HOME/Library/LaunchAgents/com.thirdparty.owned.plist" <<'PLIST'
<plist version="1.0"><dict><key>Program</key><string>/bin/true</string></dict></plist>
PLIST
    printf 'OWNERSHIP_CHANGED\n'
}
unregister_app_bundle() { :; }
selected_apps=("0|$HOME/Applications/OwnedApp.app|OwnedApp|com.example.owned|0|Never")
files_cleaned=0 total_items=0 total_size_cleaned=0
mole_test_select_all_uninstall_data
printf 'd\n' | MOLE_TEST_MODE=1 batch_uninstall_applications
if [[ "$MOLE_DRY_RUN" == 1 ]]; then
    [[ -d "$HOME/Applications/OwnedApp.app" ]] || exit 1
else
    [[ ! -e "$HOME/Applications/OwnedApp.app" ]] || exit 1
fi
[[ -f "$HOME/Library/LaunchAgents/com.thirdparty.owned.plist" ]] || exit 1
SCRIPT
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"OWNERSHIP_CHANGED"* ]] || return 1
        [[ "$output" == *"Kept (agent ownership unverified; review the plist): ~/Library/LaunchAgents/com.thirdparty.owned.plist"* ]] || return 1
        [[ "$(printf '%s\n' "$output" | grep -cF 'Kept (agent ownership unverified; review the plist):')" -eq 1 ]] || return 1
        [[ "$output" != *"Could not remove"* && "$output" != *"Kept $HOME/Library/LaunchAgents"* ]] || return 1
        # A dry run reports the plan the user confirmed and does not shrink it
        # for the kept row; a real run subtracts the bytes it retained.
        local plan_total
        plan_total=$(printf '%s\n' "$output" | sed -n 's/.*Remove 1 app, \([0-9.]*[KMGT]*B\).*/\1/p')
        plan_total=${plan_total##*$'\n'} # The final preview includes the explicit data choice.
        [[ -n "$plan_total" ]] || return 1
        if [[ "$preview" == 1 ]]; then
            [[ "$output" == *"would free"*"$plan_total"* ]] || return 1
        else
            [[ "$output" == *"freed"* && "$output" != *"freed"*"$plan_total"* ]] || return 1
        fi
    done
}

@test "batch uninstall reports a refused leftover agent once and still removes its intact sibling" {
    run env HOME="$BATS_TEST_TMPDIR/home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
export MOLE_UNINSTALL_MODE=1 MOLE_DELETE_MODE=trash
export MOLE_TEST_TRASH_DIR="$HOME/Trash" MOLE_DELETE_LOG="$HOME/deletions.log" MOLE_TEST_NO_AUTH=1
app="$HOME/Applications/AgentOwned.app"
changed="$HOME/Library/LaunchAgents/com.thirdparty.changed.plist"
intact="$HOME/Library/LaunchAgents/com.thirdparty.intact.plist"
mkdir -p "$app/Contents/MacOS" "${changed%/*}"
touch "$app/Contents/MacOS/AgentOwned"
for agent in "$changed" "$intact"; do
    cat > "$agent" <<PLIST
<plist version="1.0"><dict><key>Program</key><string>$app/Contents/MacOS/AgentOwned</string></dict></plist>
PLIST
done
# The reviewed agent now launches something else when teardown has run.
stop_launch_services() {
    cat > "$changed" <<'PLIST'
<plist version="1.0"><dict><key>Program</key><string>/bin/true</string></dict></plist>
PLIST
    printf 'AGENT_CHANGED\n'
}
unregister_app_bundle() { :; }
# A refusal recorded before a successful Trash retry must not become a kept row.
mv() {
    if [[ "$1" == "$app" ]]; then
        _mole_record_uninstall_refusal "$1" access-denied
        printf '%s\n' "$1" > "$HOME/recovered-move"
    fi
    command mv "$@"
}
encoded=$(printf '%s\n%s\n' "$changed" "$intact" | base64 | tr -d '\n')
app_details=("AgentOwned|$app|unknown|0|$encoded||false|false|false|||||guard_login|$(_batch_selected_app_identity "$app")|unknown||missing")
success_count=0 failed_count=0 brew_apps_removed=0
failed_items=() success_items=() success_dock_targets=()
system_extension_warning_apps=() review_only_system_leftovers=()
review_only_system_leftover_keys=() running_at_uninstall_apps=()
total_size_freed=0 files_cleaned=0 total_items=0
_batch_execute_removals
[[ $success_count -eq 1 && $failed_count -eq 0 ]] || exit 1
[[ ! -e "$app" && -f "$changed" ]] || exit 1
# Positive control: the intact agent went through the real sink.
[[ ! -e "$intact" ]] || exit 1
[[ "$(cat "$HOME/recovered-move")" == "$app" ]] || exit 1
[[ "$(grep -c $'\townership-unverified\t' "$MOLE_DELETE_LOG")" -eq 1 ]] || { cat "$MOLE_DELETE_LOG"; exit 1; }
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"AGENT_CHANGED"* ]] || return 1
    [[ "$output" == *"Kept (agent ownership unverified; review the plist): ~/Library/LaunchAgents/com.thirdparty.changed.plist"* ]] || return 1
    [[ "$(printf '%s\n' "$output" | grep -cF 'Kept (')" -eq 1 ]] || return 1
    [[ "$output" != *"Could not remove"* && "$output" != *"Kept $HOME/Library/LaunchAgents"* ]] || return 1
    [[ "$output" != *"macOS denied access:"* && "$output" != *"com.thirdparty.intact"* ]] || return 1
}

@test "batch uninstall explains actual refusal and clears it for the next app" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
export MOLE_UNINSTALL_MODE=1 MOLE_DELETE_MODE=trash
export MOLE_TEST_TRASH_DIR="$HOME/Trash" MOLE_TEST_NO_AUTH=1
mkdir -p "$HOME/Applications/First.app" "$HOME/Applications/Second.app" "$HOME/Library/Caches/com.example.Shared"
shared="$HOME/Library/Caches/com.example.Shared"
stop_launch_services() { :; }
unregister_app_bundle() { :; }
_mole_should_refuse_live_user_cache_path() { [[ "$1" == "$shared" && "$app_name" == First ]]; }
_mole_is_critical_deletion_path() { [[ "$1" == "$shared" && "$app_name" == Second ]]; }
first="$HOME/Applications/First.app"
second="$HOME/Applications/Second.app"
encoded=$(printf '%s\n' "$shared" | base64 | tr -d '\n')
app_details=(
    "First|$first|unknown|0|$encoded||false|false|false|||||guard_login|$(_batch_selected_app_identity "$first")|unknown||missing"
    "Second|$second|unknown|0|$encoded||false|false|false|||||guard_login|$(_batch_selected_app_identity "$second")|unknown||missing"
)
success_count=0
failed_count=0
brew_apps_removed=0
failed_items=()
success_items=()
success_dock_targets=()
system_extension_warning_apps=()
review_only_system_leftovers=()
review_only_system_leftover_keys=()
running_at_uninstall_apps=()
total_size_freed=0
files_cleaned=0
total_items=0
_batch_execute_removals
[[ $success_count -eq 2 && $failed_count -eq 0 ]] || exit 1
[[ ! -e "$first" && ! -e "$second" && -d "$shared" ]] || exit 1
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Kept (app may be active): ~/Library/Caches/com.example.Shared"* ]] || return 1
    [[ "$output" == *"Could not remove: ~/Library/Caches/com.example.Shared"* ]] || return 1
}

@test "batch uninstall dry run does not list a cache only a live app holds" {
    # A dry run never stops the app, so the live-cache gate trips on a state
    # the real run will not be in. V1.58.0 stayed quiet here; the row and the
    # figure beside it must agree with what the real run does.
    local preview
    for preview in 1 0; do
        run env HOME="$BATS_TEST_TMPDIR/home-$preview" PROJECT_ROOT="$PROJECT_ROOT" \
            MOLE_DRY_RUN="$preview" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
export MOLE_UNINSTALL_MODE=1 MOLE_DELETE_MODE=trash
export MOLE_TEST_TRASH_DIR="$HOME/Trash" MOLE_TEST_NO_AUTH=1
app="$HOME/Applications/Live.app"
cache="$HOME/Library/Caches/com.example.Live"
mkdir -p "$app" "$cache"
printf 'blob\n' > "$cache/blob"
stop_launch_services() { :; }
unregister_app_bundle() { :; }
_mole_should_refuse_live_user_cache_path() { [[ "$1" == "$cache" ]]; }
cache_kb=$(du -skcP "$cache" | awk 'END {print $1}')
encoded=$(printf '%s\n' "$cache" | base64 | tr -d '\n')
app_details=("Live|$app|unknown|$((1000 + cache_kb))|$encoded||false|false|false|||||guard_login|$(_batch_selected_app_identity "$app")|unknown||missing")
success_count=0 failed_count=0 brew_apps_removed=0 total_size_freed=0 files_cleaned=0 total_items=0
failed_items=() success_items=() success_dock_targets=() system_extension_warning_apps=()
review_only_system_leftovers=() review_only_system_leftover_keys=() running_at_uninstall_apps=()
_batch_execute_removals
[[ $success_count -eq 1 && $failed_count -eq 0 && -d "$cache" ]] || exit 1
if [[ "$MOLE_DRY_RUN" == 1 ]]; then
    # The preview does not size anything, so the figure is the whole plan.
    [[ $total_size_freed -eq $((1000 + cache_kb)) ]] || { echo "dry-run figure $total_size_freed"; exit 1; }
else
    [[ $total_size_freed -eq 1000 ]] || { echo "real figure $total_size_freed"; exit 1; }
fi
printf 'FIGURE_OK\n'
SCRIPT
        [ "$status" -eq 0 ] || { echo "preview=$preview: $output"; return 1; }
        [[ "$output" == *FIGURE_OK* ]] || { echo "preview=$preview: $output"; return 1; }
        if [[ "$preview" == 1 ]]; then
            [[ "$output" != *"Kept (app may be active)"* ]] || { echo "$output"; return 1; }
        else
            # Positive control: the real run still reports the row.
            [[ "$output" == *"Kept (app may be active): ~/Library/Caches/com.example.Live"* ]] || { echo "$output"; return 1; }
        fi
    done
}


@test "nonprivileged batch privacy denial retains the app and offers factual next steps" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
mkdir -p "$HOME/Applications/Denied.app"
app="$HOME/Applications/Denied.app"
stop_launch_services() { :; }
unregister_app_bundle() { :; }
mole_delete() {
    [[ "$1" == "$app" && "$2" == false ]] || return 99
    printf 'denied\n' > "$HOME/delete-called"
    return "$MOLE_ERR_PRIVACY_DENIED"
}
remove_file_list() { printf 'unexpected leftovers\n' > "$HOME/leftovers-called"; return 99; }
app_details=("Denied|$app|unknown|0|||false|false|false|||||guard_login|$(_batch_selected_app_identity "$app")|unknown||missing")
success_count=0
failed_count=0
brew_apps_removed=0
failed_items=()
success_items=()
success_dock_targets=()
system_extension_warning_apps=()
review_only_system_leftovers=()
review_only_system_leftover_keys=()
running_at_uninstall_apps=()
total_size_freed=0
files_cleaned=0
total_items=0
_batch_execute_removals
[[ $success_count -eq 0 && $failed_count -eq 1 ]] || exit 1
[[ -d "$app" && -s "$HOME/delete-called" && ! -e "$HOME/leftovers-called" ]] || exit 1
printf 'FAILURE=%s\n' "${failed_items[0]}"
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"macOS denied Trash access"* ]] || return 1
    [[ "$output" == *"Try moving the item to Trash in Finder. Run with --debug for details"* ]] || return 1
    [[ "$output" != *"check permissions"* ]] || return 1
    [[ "$output" != *"Full Disk Access"* ]]
}


@test "batch scan debug reports a confirmed sibling without changing its protected plan" {
    assert_sibling_scan_debug_reason 0 "shared with a live sibling"
}

@test "batch scan debug reports partial sibling evidence without claiming a sibling exists" {
    assert_sibling_scan_debug_reason 3 "Could not rule out other copies of bundle id com.example.shared (scan exit 3)"
}

@test "batch scan debug reports failed sibling evidence without claiming a sibling exists" {
    assert_sibling_scan_debug_reason 2 "Could not rule out other copies of bundle id com.example.shared (scan exit 2)"
}

@test "multi-app preview shares one complete scan and keeps each sibling fingerprint live" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
apps="$HOME/Applications"
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$apps")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/Volumes"
make_app() {
    mkdir -p "$1/Contents"
    printf '<plist><dict><key>CFBundleIdentifier</key><string>%s</string></dict></plist>\n' "$2" > "$1/Contents/Info.plist"
}
make_app "$apps/First.app" com.example.family
make_app "$apps/Second.app" com.example.FAMILY.helper
make_app "$apps/Third.app" com.example.third
make_app "$HOME/Volumes/Drive/Third Beta.app" com.other.product
make_app "$HOME/Receipts/Copy.app" com.example.third
pkg_receipt_nonstandard_app_paths() {
    echo scan >> "$HOME/scans"
    echo "$HOME/Receipts/Copy.app"
}
is_homebrew_available() { return 1; }
get_brew_cask_name() { return 1; }
official_uninstaller_vendor() { return 1; }
_uninstall_app_running_by_executable() { return 1; }
get_path_size_kb() { echo 1; }
discover_login_item_helper_bundle_ids() { :; }
has_sensitive_data() { return 1; }
find_app_files() { return 99; }
selected_apps=("0|$apps/First.app|First|com.example.family|0|Never"
    "0|$apps/Second.app|Second|com.example.FAMILY.helper|0|Never"
    "0|$apps/Third.app|Third|com.example.third|0|Never")
running_apps=() sudo_apps=() brew_cask_apps=() blocked_apps=() manual_removal_apps=()
app_details=() leftover_notes=() total_estimated_size=0
_batch_scan_app_details
[[ ${#app_details[@]} -eq 3 ]] || exit 1
[[ "$(cat "$HOME/scans")" == scan ]] || exit 2
for row in "${app_details[@]}"; do
    IFS='|' read -r _ app id _ _ _ _ _ _ _ _ _ _ guard _ original encoded _ <<< "$row"
    [[ "$id" == unknown && "$guard" == guard_login && -n "$encoded" ]] || exit 3
    uninstall_live_bundle_has_other_install "$original" "$app" || exit 4
    [[ "$(_uninstall_decode_live_sibling_fingerprint "$encoded")" == "$_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT" ]] || exit 5
done
[[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 2 ]] || exit 6
make_app "$apps/New.app" com.example.third
uninstall_live_bundle_has_other_install com.example.third "$apps/Third.app" || exit 7
[[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 3 ]] || exit 8
SH
    [ "$status" -eq 0 ] || { echo "exit $status: $output"; return 1; }
}

@test "preview retries a timeout and a partial scan with a hit before reusing any results" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$HOME")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
selected_apps=(one two three four)
is_homebrew_available() { return 1; }
pkg_receipt_nonstandard_app_paths() { :; }
other="$HOME/Other.app"
mkdir -p "$other/Contents"
printf '%s\n' '<plist><dict><key>CFBundleIdentifier</key><string>com.example.two</string></dict></plist>' > "$other/Contents/Info.plist"
attempt=0
_uninstall_materialize_complete_find0() {
    attempt=$((attempt + 1))
    [[ $attempt -ne 1 ]] || return 124
    printf '%s\0' "$other" > "$1"
    [[ $attempt -ne 2 ]] || return "$MOLE_UNINSTALL_SCAN_PARTIAL"
}
_batch_scan_app_details_impl() {
    for target in "${selected_apps[@]}"; do
        rc=0
        _uninstall_preview_has_other_install "com.example.$target" "$HOME/$target.app" || rc=$?
        printf '%s %s %s\n' "$target" "$attempt" "$rc"
    done
}
_batch_scan_app_details
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = $'one 1 3\ntwo 2 0\nthree 3 1\nfour 3 1' ]
}

@test "preview checks JetBrains selectors again and propagates interruptions" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
_MOLE_UNINSTALL_LIVE_APP_ROOTS=()
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
selected_apps=(one two)
is_homebrew_available() { return 1; }
other="$HOME/Receipt.app"
mkdir -p "$other/Contents"
printf '%s\n' '<plist><dict><key>CFBundleIdentifier</key><string>COM.JETBRAINS.other</string></dict></plist>' > "$other/Contents/Info.plist"
pkg_receipt_nonstandard_app_paths() { echo scan >> "$HOME/scans"; echo "$other"; }
mole_uninstall_jetbrains_selector() { echo Shared2026.1; return "$fixture_selector_rc"; }
_batch_scan_app_details_impl() {
    rc=0
    _uninstall_preview_has_other_install com.example.first "$HOME/First.app" || rc=$?
    [[ $rc -eq 1 ]] || exit 1
    fixture_selector_rc=0
    _uninstall_preview_has_other_install com.jetbrains.ide "$HOME/IDE.app" || exit 2
    [[ "${_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[0]}" == "$other" ]] || exit 3
    [[ "$(cat "$HOME/scans")" == scan ]] || exit 4
    fixture_selector_rc=143
    rc=0
    _uninstall_preview_has_other_install com.jetbrains.ide "$HOME/IDE.app" || rc=$?
    [[ $rc -eq 143 && -z "$_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT" ]] || exit 5
    [[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 0 ]] || exit 6
    rc=0
    _uninstall_preview_has_other_install com.example.next "$HOME/Next.app" || rc=$?
    [[ $rc -eq 1 && "$(cat "$HOME/scans")" == $'scan\nscan' ]] || exit 7
}
_batch_scan_app_details
SH
    [ "$status" -eq 0 ] || { echo "exit $status: $output"; return 1; }
}

@test "preview rechecks missing IDs and treats unverifiable receipts and timeouts as unknown" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$HOME/Apps")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
selected_apps=(one two three four five)
is_homebrew_available() { return 1; }
noid="$HOME/Apps/NoId.app"
receipt="$HOME/Other.app/Contents/Info.plist"
mkdir -p "$noid/Contents" "${receipt%/*}"
printf '%s\n' '<plist><dict/></plist>' > "$noid/Contents/Info.plist"
printf '%s\n' '<plist><dict><key>CFBundleIdentifier</key><string>com.example.other</string></dict></plist>' > "$receipt"
pkg_receipt_nonstandard_app_paths() { echo scan >> "$HOME/scans"; echo "$HOME/Other.app"; }
_batch_scan_app_details_impl() {
    rc=0
    _uninstall_preview_has_other_install com.example.first "$HOME/First.app" || rc=$?
    [[ $rc -eq 1 ]] || exit 1
    printf '%s\n' '<plist><dict><key>CFBundleIdentifier</key><string>com.example.late.helper</string></dict></plist>' > "$noid/Contents/Info.plist"
    _uninstall_preview_has_other_install com.example.late "$HOME/Late.app" || exit 2
    [[ "${_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[0]}" == "$noid" && "$(cat "$HOME/scans")" == scan ]] || exit 3
    mv "$receipt" "$receipt.saved"
    rc=0
    _uninstall_preview_has_other_install com.example.other "$HOME/Copy.app" || rc=$?
    [[ $rc -eq 2 ]] || exit 4
    mv "$receipt.saved" "$receipt"
    _uninstall_preview_has_other_install com.example.late "$HOME/Late.app" || exit 5
    [[ "$(cat "$HOME/scans")" == $'scan\nscan' ]] || exit 6
    _uninstall_live_sibling_record() { return 124; }
    rc=0
    _uninstall_preview_has_other_install com.example.late "$HOME/Late.app" || rc=$?
    [[ $rc -eq $MOLE_UNINSTALL_SCAN_PARTIAL ]] || exit 7
}
_batch_scan_app_details
SH
    [ "$status" -eq 0 ] || { echo "exit $status: $output"; return 1; }
}

@test "sibling scan diagnostics distinguish receipt and root failures without changing verdicts" {
    run env HOME="$HOME/sibling-causes" PROJECT_ROOT="$PROJECT_ROOT" MO_DEBUG=1 /bin/bash --noprofile --norc <<'EOF_CAUSES'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
mkdir -p "$HOME/Applications"
_MOLE_UNINSTALL_LIVE_APP_ROOTS=()
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
_uninstall_materialize_complete_pkg_apps() { : > "$1"; return 124; }
rc=0
uninstall_live_bundle_has_other_install com.example.selected "$HOME/Selected.app" || rc=$?
[[ $rc -eq "$MOLE_UNINSTALL_SCAN_PARTIAL" ]] || exit 1
printf 'RECEIPT_VERDICT=%s\n' "$rc"
_uninstall_materialize_complete_pkg_apps() { : > "$1"; }
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$HOME/Applications")
_uninstall_materialize_complete_find0() { : > "$1"; return "$root_rc"; }
for root_rc in 3 7; do
    rc=0
    uninstall_live_bundle_has_other_install com.example.selected "$HOME/Selected.app" || rc=$?
    if [[ $root_rc -eq 3 ]]; then [[ $rc -eq 3 ]] || exit 1; else [[ $rc -eq 2 ]] || exit 1; fi
    printf 'ROOT_VERDICT=%s\n' "$rc"
done
EOF_CAUSES
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Sibling package receipt scan timed out (exit 124)"* && "$output" == *RECEIPT_VERDICT=3* ]] || return 1
    [[ "$output" == *"Sibling application root scan incomplete (exit 3)"* && "$output" == *ROOT_VERDICT=3* ]] || return 1
    [[ "$output" == *"Sibling application root scan failed (exit 7)"* && "$output" == *ROOT_VERDICT=2* ]] || return 1
}

@test "sibling find diagnostics retain partial stdout and sanitize the original error" {
    run env HOME="$HOME/sibling-find-error" PROJECT_ROOT="$PROJECT_ROOT" MO_DEBUG=1 /bin/bash --noprofile --norc <<'EOF_FIND_ERROR'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
mkdir -p "$HOME"
scan_file=$(create_temp_file)
run_with_timeout() {
    printf '%s\0' "$HOME/Visible.app"
    printf 'permission denied\033[31m\n' >&2
    return 1
}
rc=0
_uninstall_materialize_complete_find0 "$scan_file" "$((SECONDS + 5))" "$HOME" || rc=$?
[[ $rc -eq "$MOLE_UNINSTALL_SCAN_PARTIAL" ]] || exit 1
IFS= read -r -d '' app < "$scan_file"
[[ "$app" == "$HOME/Visible.app" ]] || exit 1
printf 'PARTIAL_CANDIDATE_RETAINED\n'
EOF_FIND_ERROR
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Sibling application listing failed (exit 1)"* && "$output" == *"permission denied"* && "$output" == *PARTIAL_CANDIDATE_RETAINED* ]] || return 1
    [[ "$output" != *$'\033[31m'* ]] || return 1
}

@test "sibling candidate diagnostics preserve unknown and interrupted plist verdicts" {
    run env HOME="$HOME/sibling-plist-error" PROJECT_ROOT="$PROJECT_ROOT" MO_DEBUG=1 /bin/bash --noprofile --norc <<'EOF_PLIST_ERROR'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
app="$HOME/Other.app"
mkdir -p "$app/Contents"
printf 'not a plist\n' > "$app/Contents/Info.plist"
run_with_timeout() { return "$probe_rc"; }
for probe_rc in 1 143; do
    rc=0
    _uninstall_collect_live_sibling_candidate "$app" "$HOME/Selected.app" com.example.selected "$((SECONDS + 10))" false || rc=$?
    if [[ $probe_rc -eq 1 ]]; then [[ $rc -eq 2 ]] || exit 1; else [[ $rc -eq 143 ]] || exit 1; fi
    printf 'PLIST_VERDICT=%s\n' "$rc"
done
EOF_PLIST_ERROR
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Sibling plist cannot be validated (exit 1)"* && "$output" == *PLIST_VERDICT=2* ]] || return 1
    [[ "$output" == *"Sibling bundle ID probe incomplete (exit 143)"* && "$output" == *PLIST_VERDICT=143* ]] || return 1
}

@test "successful sibling scans stay quiet in debug refusal diagnostics" {
    run env HOME="$HOME/sibling-complete" PROJECT_ROOT="$PROJECT_ROOT" MO_DEBUG=1 /bin/bash --noprofile --norc <<'EOF_COMPLETE'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
pkg_receipt_nonstandard_app_paths() { :; }
_MOLE_UNINSTALL_LIVE_APP_ROOTS=()
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
rc=0
uninstall_live_bundle_has_other_install com.example.selected "$HOME/Selected.app" || rc=$?
[[ $rc -eq 1 ]] || exit 1
printf 'COMPLETE_ABSENCE\n'
EOF_COMPLETE
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *COMPLETE_ABSENCE* && "$output" != *"Sibling "* ]] || return 1
}

@test "sibling scan retains uncertainty for symlink app roots with physical controls" {
    run env HOME="$HOME/root-scan" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_ROOT'
set -euo pipefail
export MOLE_TEST_NO_AUTH=1 TERM=dumb
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
# Bounded helpers only invoke fixture find/plutil/stat; no authorization or sink.
run_with_timeout() { shift; "$@"; }
pkg_receipt_nonstandard_app_paths() { :; }
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"

mkdir -p "$HOME/physical/Survivor.app/Contents" "$HOME/Selected.app/Contents"
for app in "$HOME/physical/Survivor.app" "$HOME/Selected.app"; do
    printf '%s\n' '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.shared</string></dict></plist>' > "$app/Contents/Info.plist"
done
ln -s "$HOME/physical" "$HOME/Applications"
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$HOME/Applications")
rc=0
uninstall_live_bundle_has_other_install com.example.shared "$HOME/Selected.app" || rc=$?
printf 'CONFIGURED_HOME_APPLICATIONS_SYMLINK_RC=%s\n' "$rc"
[[ $rc -eq 2 ]] || { printf 'expected unknown=2, got %s\n' "$rc" >&2; exit 1; }
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$HOME/physical")
rc=0
uninstall_live_bundle_has_other_install com.example.shared "$HOME/Selected.app" || rc=$?
printf 'PHYSICAL_POSITIVE_RC=%s\n' "$rc"
[[ $rc -eq 0 && -n "$_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT" ]] || exit 1
mkdir -p "$HOME/empty"
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$HOME/empty")
rc=0
uninstall_live_bundle_has_other_install com.example.shared "$HOME/Selected.app" || rc=$?
printf 'ORDINARY_EMPTY_ABSENCE_RC=%s\n' "$rc"
[[ $rc -eq 1 && -z "$_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT" ]] || exit 1
EOF_ROOT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *ORDINARY_EMPTY_ABSENCE_RC=1* ]] || return 1
}

@test "symlink app roots keep shared leftovers in preview and final removal" {
    run env HOME="$HOME/root-plan" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_ROOT'
set -euo pipefail
export MOLE_TEST_NO_AUTH=1 TERM=dumb
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
# Bounded helpers only invoke fixture find/plutil/stat; no authorization or sink.
run_with_timeout() { shift; "$@"; }
pkg_receipt_nonstandard_app_paths() { :; }
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"

export MO_DEBUG=1
mkdir -p "$HOME/physical/Survivor.app/Contents" "$HOME/selected/Chosen.app/Contents" "$HOME/Library/Preferences"
for app in "$HOME/physical/Survivor.app" "$HOME/selected/Chosen.app"; do
    printf '%s\n' '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.shared</string></dict></plist>' > "$app/Contents/Info.plist"
done
printf 'survivor data\n' > "$HOME/Library/Preferences/com.example.shared.plist"
ln -s "$HOME/physical" "$HOME/Applications"
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$HOME/Applications")
app_path="$HOME/selected/Chosen.app"
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf 'com.example.shared\n'; }
official_uninstaller_vendor() { return 1; }
uninstall_bundle_id_has_surviving_sibling() { return 1; }
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
get_path_size_kb() { printf '1\n'; }
calculate_total_size() { printf '0\n'; }
find_app_files() {
    printf 'discovery\n' >> "$HOME/unexpected-discovery"
    printf '%s\n' "$HOME/Library/Preferences/com.example.shared.plist"
}
find_app_system_files() { :; }
get_diagnostic_report_paths_for_app() { :; }
discover_login_item_helper_bundle_ids() { :; }
has_sensitive_data() { return 1; }
selected_apps=("0|$app_path|Chosen|com.example.shared|0|Never")
running_apps=() sudo_apps=() brew_cask_apps=() blocked_apps=() manual_removal_apps=() app_details=() total_estimated_size=0
_batch_scan_app_details
[[ ${#app_details[@]} -eq 1 ]] || exit 1
IFS='|' read -r stored_name stored_path stored_id stored_size stored_related stored_system stored_sensitive stored_sudo stored_brew stored_cask stored_diag stored_review stored_login stored_guard rest <<< "${app_details[0]}"
printf 'PREVIEW_ID=%s GUARD=%s RELATED=%s\n' "$stored_id" "$stored_guard" "$stored_related"
[[ "$stored_id" == unknown && "$stored_guard" == guard_login && -z "$stored_related" && -z "$stored_system" ]] || exit 1
[[ ! -e "$HOME/unexpected-discovery" ]] || exit 1
# Invoke the production final installation recheck, but replace every mutation.
stop_launch_services() { printf 'app-only teardown\n' >> "$HOME/teardown"; }
unregister_app_bundle() { :; }
remove_login_item() { printf 'unexpected-login\n' >> "$HOME/forbidden"; return 99; }
force_kill_app() { printf 'unexpected-kill\n' >> "$HOME/forbidden"; return 99; }
bootout_login_item_helpers() { printf 'unexpected-helper\n' >> "$HOME/forbidden"; return 99; }
remove_file_list() { [[ -z "$1" ]] && return 0; printf 'unexpected-leftovers\n' >> "$HOME/forbidden"; return 99; }
mole_delete() {
    [[ "$1" == "$HOME/selected/Chosen.app" && "$2" == false && -n "${3:-}" ]] || return 99
    printf '%s\n' "$1" >> "$HOME/app-sink-attempt"
    return 0
}
success_count=0 failed_count=0 brew_apps_removed=0 total_size_freed=0 files_cleaned=0 total_items=0
failed_items=() success_items=() success_dock_targets=() system_extension_warning_apps=()
review_only_system_leftovers=() review_only_system_leftover_keys=() running_at_uninstall_apps=()
rc=0
_batch_execute_removals || rc=$?
printf 'FINAL_RC=%s SUCCESS=%s FAILED=%s\n' "$rc" "$success_count" "$failed_count"
[[ $rc -eq 0 && $success_count -eq 1 && $failed_count -eq 0 ]] || exit 1
[[ -f "$HOME/app-sink-attempt" && ! -e "$HOME/forbidden" ]] || exit 1
[[ -f "$HOME/Library/Preferences/com.example.shared.plist" && -d "$HOME/physical/Survivor.app" && -d "$HOME/selected/Chosen.app" ]] || exit 1
printf 'SHARED_LEFTOVERS_PRESERVED_WITHOUT_REAL_DELETION\n'
EOF_ROOT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *SHARED_LEFTOVERS_PRESERVED_WITHOUT_REAL_DELETION* ]] || return 1
}

@test "system Time Machine snapshots permit the same leftover plan in preview and execution" {
    assert_time_machine_batch_plan allowed
}

@test "new external sibling after Time Machine preview prevents final removal" {
    assert_time_machine_batch_plan new-sibling
}

@test "sibling find diagnostics show the cause after a Perl timeout preamble" {
    run env HOME="$HOME/find-cause" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_FIND_CAUSE'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
FIND_BSD=find  # route the scan through the stub
mkdir -p "$HOME/bin" "$HOME/Volumes"
cat > "$HOME/bin/find" <<'FIND'
#!/bin/bash
printf 'find: %s/Restricted: Permission denied\n' "$1" >&2
exit 1
FIND
chmod +x "$HOME/bin/find"
export PATH="$HOME/bin:$PATH" MO_DEBUG=1
MO_TIMEOUT_BIN=""
MO_TIMEOUT_PERL_BIN="$(command -v perl)"
debug_log() { printf 'DEBUG:%s\n' "$1"; }
result_file=$(mktemp "$HOME/result.XXXXXX")
result=0
_uninstall_materialize_complete_find0 "$result_file" "$((SECONDS + 5))" "$HOME/Volumes" -maxdepth 2 || result=$?
printf 'SCAN_RC=%s\n' "$result"
[[ "$result" -eq "$MOLE_UNINSTALL_SCAN_PARTIAL" ]] || exit 1
EOF_FIND_CAUSE
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SCAN_RC=3"* ]] || return 1
    [[ "$output" == *"Sibling application listing failed (exit 1)"* ]] || return 1
    [[ "$output" == *"Restricted: Permission denied"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Perl fallback"* ]] || return 1
}


@test "calculate_total_size accepts empty and missing-only plans on Bash 3.2" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
get_path_size_kb() { echo UNEXPECTED_SIZE_PROBE; return 99; }
[[ "$(calculate_total_size '')" == 0 ]] || exit 1
[[ "$(calculate_total_size "$HOME/missing")" == 0 ]] || exit 1
printf 'empty-plan-zero\n'
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"empty-plan-zero"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SIZE_PROBE"* ]]
}

@test "force_kill_app continues immediately after SIGTERM exits" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
export MOLE_TEST_NO_AUTH=1
source "$PROJECT_ROOT/lib/core/common.sh"
running=1
pgrep() { [[ "$running" == 1 ]]; }
pkill() { running=0; }
sleep() { echo "unexpected-wait:$*"; return 99; }
force_kill_app MolePerfFixture || exit $?
[[ "$running" == 0 ]] || exit 1
printf 'exited-without-wait\n'
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"exited-without-wait"* ]] || return 1
    [[ "$output" != *"unexpected-wait"* ]]
}


@test "preview keeps path order, reuses sizes within one confirmation and measures the next afresh" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
fixture=$(mktemp -d "$HOME/preview-workers.XXXXXX")
for i in 1 2 3 4 5 6 7 8 9 10; do touch "$fixture/$i"; done
list() { local i out=''; for i in "$@"; do out+="$fixture/$i"$'\n'; done; printf '%s' "$out"; }
get_path_size_kb() {
    printf '%s\n' "${1##*/}" >> "$fixture/calls"
    [[ "${1##*/}" != 1 ]] || sleep 0.05
    printf '%s\n' "$size_value"
}
expect() {
    local pair
    for pair in "$@"; do
        printf 'row:%s\n' "$(format_uninstall_preview_path "$fixture/${pair%%:*}" "${pair#*:}")"
    done
}
# One confirmation screen: the first draw, then redraws after data review
# that mix rows already measured with rows new to this screen, through the
# parallel (more than three rows) and the sequential branch.
screen() {
    local -a _MOLE_PREVIEW_SIZE_KEYS=() _MOLE_PREVIEW_SIZE_VALS=()
    size_value=$1
    _uninstall_print_preview_paths "$(list 1 2 3 4 5 6)" 'row:' > "$fixture/draw1"
    size_value=$2
    _uninstall_print_preview_paths "$(list 7 2 8 4 9)" 'row:' > "$fixture/draw2"
    _uninstall_print_preview_paths "$(list 3 10)" 'row:' > "$fixture/draw3"
}
screen 1 2048
[[ "$(< "$fixture/draw1")" == "$(expect 1:1 2:1 3:1 4:1 5:1 6:1)" ]] || { cat "$fixture/draw1"; exit 1; }
[[ "$(< "$fixture/draw2")" == "$(expect 7:2048 2:1 8:2048 4:1 9:2048)" ]] || { cat "$fixture/draw2"; exit 2; }
[[ "$(< "$fixture/draw3")" == "$(expect 3:1 10:2048)" ]] || { cat "$fixture/draw3"; exit 3; }
[[ "$(sort -n "$fixture/calls" | tr '\n' ' ')" == "1 2 3 4 5 6 7 8 9 10 " ]] || { cat "$fixture/calls"; exit 4; }
# The next confirmation starts with no sizes.
: > "$fixture/calls"
screen 4096 4096
[[ "$(< "$fixture/draw1")" == "$(expect 1:4096 2:4096 3:4096 4:4096 5:4096 6:4096)" ]] || exit 5
[[ "$(sort -n "$fixture/calls" | tr '\n' ' ')" == "1 2 3 4 5 6 7 8 9 10 " ]] || { cat "$fixture/calls"; exit 6; }
[[ -z "${_MOLE_PREVIEW_SIZE_KEYS+set}" ]] || exit 7
printf 'ordered-screen-cache\n'
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"ordered-screen-cache"* ]]
}

@test "parallel preview drains failed workers and restores caller traps" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
fixture=$(mktemp -d "$HOME/preview-cancel.XXXXXX")
files=''
for i in 1 2 3 4 5 6; do touch "$fixture/$i"; files+="$fixture/$i"$'\n'; done
create_temp_dir() { mktemp -d "$fixture/output.XXXXXX"; }
get_path_size_kb() {
    touch "$1.started"
    [[ "${1##*/}" != 1 ]] || return 130
    sleep 0.05
    printf 'finished:%s\n' "$1" >> "$fixture/finished"
    echo 1
}
trap ':' INT
before=$(trap -p INT)
# The size cache of one confirmation screen, as _batch_preview_and_confirm declares it.
_MOLE_PREVIEW_SIZE_KEYS=() _MOLE_PREVIEW_SIZE_VALS=()
rc=0
_uninstall_print_preview_paths "$files" row: > "$fixture/rows" || rc=$?
[[ $rc == 130 && "$(trap -p INT)" == "$before" ]] || exit 1
[[ ! -s "$fixture/rows" ]] || exit 1
[[ $(wc -l < "$fixture/finished") -eq 3 ]] || exit 1
[[ -e "$fixture/1.started" && -e "$fixture/4.started" && ! -e "$fixture/5.started" ]] || exit 1
[[ -z "$(find "$fixture" -type d -name 'output.*')" ]] || exit 1
printf 'drained-and-restored\n'
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"drained-and-restored"* ]]
}

@test "parallel preview drains a slow worker through repeated interruption" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
fixture=$(mktemp -d "$HOME/preview-signals.XXXXXX")
files=''
for i in 1 2 3 4 5; do touch "$fixture/$i"; files+="$fixture/$i"$'\n'; done
create_temp_dir() { mktemp -d "$fixture/output.XXXXXX"; }
get_path_size_kb() {
    touch "$1.started"
    case "${1##*/}" in
        1) return 130 ;;
        2) sleep 0.6 ;;
        *) sleep 0.2 ;;
    esac
    printf 'finished:%s\n' "$1" >> "$fixture/finished"
    echo 1
}
owner=$$
(
    ready=0
    for ((tick=0; tick<200; tick++)); do
        if [[ -f "$fixture/4.started" ]]; then ready=1; break; fi
        sleep 0.01
    done
    [[ $ready == 1 ]] || exit 1
    sleep 0.05
    kill -TERM "$owner"
    sleep 0.05
    kill -TERM "$owner"
) &
sender=$!
trap ':' TERM
before=$(trap -p TERM)
# The size cache of one confirmation screen, as _batch_preview_and_confirm declares it.
_MOLE_PREVIEW_SIZE_KEYS=() _MOLE_PREVIEW_SIZE_VALS=()
rc=0
_uninstall_print_preview_paths "$files" row: > "$fixture/rows" || rc=$?
wait "$sender" || exit 1
[[ $rc == 143 && "$(trap -p TERM)" == "$before" ]] || exit 1
[[ $(wc -l < "$fixture/finished") -eq 3 ]] || exit 1
[[ ! -s "$fixture/rows" && ! -e "$fixture/5.started" ]] || exit 1
[[ -z "$(find "$fixture" -type d -name 'output.*')" ]] || exit 1
printf 'repeated-signals-drained\n'
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"repeated-signals-drained"* ]]
}

@test "uninstall exit reclaims registered directories after interrupted allocation" {
    local phase fixture
    for phase in inventory preview; do
        fixture=$(mktemp -d "$HOME/exit-cleanup.XXXXXX")
        mkdir -p "$fixture/home" "$fixture/tmp"
        run env HOME="$fixture/home" TMPDIR="$fixture/tmp/" PROJECT_ROOT="$PROJECT_ROOT" \
            REVIEW_FIXTURE="$fixture" REVIEW_PHASE="$phase" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
eval "$(declare -f register_temp_dir | sed '1s/register_temp_dir/_fixture_register_temp_dir/')"
register_temp_dir() {
    _fixture_register_temp_dir "$@"
    printf '%s\n' "$1" > "$REVIEW_FIXTURE/allocated"
    printf '%s\n' "$MOLE_TEMP_REGISTRY_FILE" > "$REVIEW_FIXTURE/registry"
    sleep 0.2
}
is_homebrew_available() { return 0; }
_mole_brew_prepare_batch_inventory() { echo UNEXPECTED_INVENTORY; return 97; }
_batch_scan_app_details_impl() { :; }
if [[ "$REVIEW_PHASE" == preview ]]; then
    _batch_scan_app_details() { app_details=(fixture); }
    files=''
    for i in 1 2 3 4; do touch "$HOME/$i"; files+="$HOME/$i"$'\n'; done
    _batch_preview_and_confirm() {
        local -a _MOLE_PREVIEW_SIZE_KEYS=() _MOLE_PREVIEW_SIZE_VALS=()
        _uninstall_print_preview_paths "$files" row:
    }
fi
selected_apps=(one two)
(
    ready=0
    for ((tick=0; tick<100; tick++)); do
        if [[ -s "$REVIEW_FIXTURE/allocated" ]]; then ready=1; break; fi
        sleep 0.005
    done
    [[ $ready == 1 ]] || exit 1
    kill -TERM "$$"
) &
sender=$!
rc=0
MOLE_TEST_MODE=1 batch_uninstall_applications || rc=$?
wait "$sender" || exit 1
[[ $rc == 130 ]] || exit 1
printf 'allocation-interrupted\n'
EOF
        [ "$status" -eq 0 ] || { echo "$phase: $output"; return 1; }
        [[ "$output" == *"allocation-interrupted"* && "$output" != *"UNEXPECTED_INVENTORY"* ]] || return 1
        [[ -s "$fixture/allocated" && -s "$fixture/registry" ]] || return 1
        [[ ! -d "$(cat "$fixture/allocated")" && ! -e "$(cat "$fixture/registry")" ]] || return 1
    done
}

@test "uninstall INT cleanup preserves cancellation status and runs once" {
    run /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
stop_uninstall_interactive_screen() { printf 'screen-restored\n'; }
log_operation_session_end() { printf 'session-ended\n'; }
cleanup_temp_files() { printf 'scratch-reclaimed\n'; }
show_cursor() { :; }
# A cancellation lands in an open session; cleanup ends only that one.
log_operation_session_start uninstall
kill -INT "$$"
printf 'unexpected-continuation\n'
EOF
    [ "$status" -eq 130 ] || { echo "$output"; return 1; }
    [ "$output" = $'screen-restored\nsession-ended\nscratch-reclaimed' ]
}

@test "uninstall TERM cleanup preserves cancellation status and runs once" {
    run /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
stop_uninstall_interactive_screen() { printf 'screen-restored\n'; }
log_operation_session_end() { printf 'session-ended\n'; }
cleanup_temp_files() { printf 'scratch-reclaimed\n'; }
show_cursor() { :; }
# A cancellation lands in an open session; cleanup ends only that one.
log_operation_session_start uninstall
kill -TERM "$$"
printf 'unexpected-continuation\n'
EOF
    [ "$status" -eq 143 ] || { echo "$output"; return 1; }
    [ "$output" = $'screen-restored\nsession-ended\nscratch-reclaimed' ]
}

@test "uninstall EXIT cleanup keeps an ordinary command failure" {
    run /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
stop_uninstall_interactive_screen() { :; }
log_operation_session_end() { :; }
cleanup_temp_files() { printf 'scratch-reclaimed\n'; }
show_cursor() { :; }
exit 42
EOF
    [ "$status" -eq 42 ] || { echo "$output"; return 1; }
    [ "$output" = 'scratch-reclaimed' ]
}

@test "Nix self-removal refuses before discovery in normal and dry-run mode" {
    for dry_run in false true; do
        run env DRY_RUN="$dry_run" /bin/bash <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/update.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
SCRIPT_DIR=/nix/store/0123456789-mole/share/mole
_remove_config_dir() { touch "$HOME/discovery-called"; }
ensure_sudo_session() { touch "$HOME/auth-called"; return 97; }
remove_mole "$DRY_RUN"
SCRIPT
        [ "$status" -eq 1 ] || { echo "$output"; return 1; }
        [[ "$output" == *'nix profile remove mole'* ]] || return 1
        [ ! -e "$HOME/discovery-called" ] || return 1
        [ ! -e "$HOME/auth-called" ] || return 1
    done
}

@test "by-name uninstall shows the batch preview once instead of a pre-scan prompt" {
    run env NO_COLOR=1 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
log_operation_session_start() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
uninstall_abort() { printf 'ABORT:%s\n' "$*"; }
scan_applications() { printf 'fixture\n' > "$HOME/apps.list"; printf '%s\n' "$HOME/apps.list"; }
load_applications() { apps_data=(); return 0; }
match_apps_by_name() { selected_apps=("1700000000|/Applications/Test.app|Test|com.example.Test|1MB|Today|1024"); }
batch_uninstall_applications() { printf 'BATCH_CALLED\n'; }
main TestApp < /dev/null
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Matched 1 app(s)"* ]] || return 1
    [[ "$output" == *"BATCH_CALLED"* ]] || return 1
    [[ "$output" != *"Proceed with uninstallation"* ]]
}

@test "by-name uninstall keeps the same-named apps it skipped above the preview" {
    for query in "Postman" "Postman Zed"; do
        run env NO_COLOR=1 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" \
            QUERY="$query" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
log_operation_session_start() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { printf 'CLEARED\n'; }
uninstall_abort() { printf 'ABORT:%s\n' "$*"; }
scan_applications() { printf 'fixture\n' > "$HOME/apps.list"; printf '%s\n' "$HOME/apps.list"; }
load_applications() {
    apps_data=(
        "1000|$HOME/Applications/Chrome Apps.localized/Postman.app|Postman|com.google.Chrome.app.Default-aaaa|2MB|Today|2048"
        "1001|/Applications/Postman.app|Postman|com.postmanlabs.mac|323MB|Today|330752"
        "1002|/Applications/Zed.app|Zed|dev.zed.Zed|186MB|Today|190464"
    )
}
batch_uninstall_applications() { printf 'BATCH_CALLED\n'; }
read -r -a words <<< "$QUERY"
main "${words[@]}" < /dev/null
EOF
        if [[ "$query" == "Postman" ]]; then
            [ "$status" -eq 1 ] || { echo "$query: $status $output"; return 1; }
            [[ "$output" != *"No matching applications found."* ]] || { echo "$output"; return 1; }
            [[ "$output" != *"BATCH_CALLED"* ]] || { echo "$output"; return 1; }
        else
            [ "$status" -eq 0 ] || { echo "$query: $status $output"; return 1; }
            [[ "$output" == *"Matched 1 app(s)"* ]] || { echo "$output"; return 1; }
            [[ "$output" == *"BATCH_CALLED"* ]] || { echo "$output"; return 1; }
            [[ "$output" == *"matches 2 applications; skipping this name"*"Matched 1 app(s)"* ]] || { echo "$output"; return 1; }
        fi
        [[ "$output" == *"/Applications/Postman.app"* ]] || { echo "$output"; return 1; }
        [[ "$output" != *"CLEARED"* ]] || { echo "$query: $output"; return 1; }
    done
}

@test "uninstall keeps the dry-run notice and name warnings on screen at the preview" {
    for words in "Zed Postmam" "/Applications/Gone.app Zed" ""; do
        run env NO_COLOR=1 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" \
            WORDS="$words" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
log_operation_session_start() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { printf 'CLEARED\n'; }
start_uninstall_interactive_screen() { :; }
stop_uninstall_interactive_screen() { :; }
uninstall_app_inventory_fingerprint() { printf 'inventory\n'; }
drain_pending_input() { :; }
brew_cask_token_app_names() { :; }
scan_applications() { printf 'fixture\n' > "$HOME/apps.list"; printf '%s\n' "$HOME/apps.list"; }
load_applications() { apps_data=("1002|/Applications/Zed.app|Zed|dev.zed.Zed|186MB|Today|190464"); }
select_apps_for_uninstall() { selected_apps=("${apps_data[0]}"); }
batch_uninstall_applications() { printf 'BATCH_CALLED\n'; exit 0; }
read -r -a names <<< "$WORDS"
main --dry-run ${names[@]+"${names[@]}"} < /dev/null
EOF
        [ "$status" -eq 0 ] || { echo "$words: $status $output"; return 1; }
        # Whatever came before the last clear is no longer on screen.
        local on_screen="${output##*CLEARED}"
        [[ "$on_screen" == *"DRY RUN MODE"*"1. Zed"*"BATCH_CALLED"* ]] || { echo "$words: $output"; return 1; }
        case "$words" in
            "Zed Postmam") [[ "$on_screen" == *"No application found matching 'Postmam'"* ]] || { echo "$output"; return 1; } ;;
            /*) [[ "$on_screen" == *"No installed application at '/Applications/Gone.app'"* ]] || { echo "$output"; return 1; } ;;
        esac
    done
}

@test "by-name uninstall exits 1 when an app fails and 0 when none did" {
    for failed in 1 0; do
        run env NO_COLOR=1 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" \
            FAILED="$failed" MOLE_UNINSTALL_FAILED_APPS=7 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
log_operation_session_start() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
scan_applications() { printf 'fixture\n' > "$HOME/apps.list"; printf '%s\n' "$HOME/apps.list"; }
load_applications() { apps_data=(); return 0; }
match_apps_by_name() { selected_apps=("1700000000|/Applications/Test.app|Test|com.example.Test|1MB|Today|1024"); }
batch_uninstall_applications() { MOLE_UNINSTALL_FAILED_APPS=$((MOLE_UNINSTALL_FAILED_APPS + FAILED)); }
main TestApp < /dev/null
EOF
        [ "$status" -eq "$failed" ] || {
            echo "failed=$failed status=$status $output"
            return 1
        }
    done
}

@test "batch_uninstall_applications adds a failed app removal to MOLE_UNINSTALL_FAILED_APPS" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/failed-count-fixture.XXXXXX")
    HOME="$fixture_home" create_app_artifacts

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
brew() { :; }
request_sudo_access() { return 0; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
enter_alt_screen() { :; }
leave_alt_screen() { :; }
hide_cursor() { :; }
show_cursor() { :; }
remove_apps_from_dock() { :; }
force_kill_app() { return 0; }
sudo() { return 0; }

app_bundle="$HOME/Applications/TestApp.app"
mkdir -p "$app_bundle"
# The real batch runs; only the bundle's own removal fails, as a permission
# error would, so the counter has to come from the batch's failure branch.
eval "$(declare -f mole_delete | sed '1s/mole_delete/_real_mole_delete/')"
mole_delete() {
    [[ "$1" == "$app_bundle" ]] && return 1
    _real_mole_delete "$@"
}

selected_apps=("0|$app_bundle|TestApp|com.example.TestApp|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0
MOLE_UNINSTALL_FAILED_APPS=0
mole_test_select_all_uninstall_data
# Not a pipe: the batch must run in this shell for the counter to be visible.
MOLE_TEST_MODE=1 batch_uninstall_applications < <(printf 'd\n') > "$HOME/batch_output.log" 2>&1 || true
[[ -d "$app_bundle" ]] || { echo "bundle removed despite failing sink"; cat "$HOME/batch_output.log"; exit 1; }
printf 'FAILED_APPS=%s\n' "$MOLE_UNINSTALL_FAILED_APPS"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"FAILED_APPS=1"* ]]
}

@test "by-name matched list renders control characters as placeholders" {
    run env NO_COLOR=1 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
log_operation_session_start() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
uninstall_abort() { printf 'ABORT:%s\n' "$*"; }
scan_applications() { printf 'fixture\n' > "$HOME/apps.list"; printf '%s\n' "$HOME/apps.list"; }
load_applications() { apps_data=(); return 0; }
evil_name=$(printf 'Evil\033[2JApp\007')
match_apps_by_name() {
    selected_apps=("1700000000|/Applications/Evil.app|$evil_name|com.example.evil|1MB|Today|1024")
}
batch_uninstall_applications() { printf 'BATCH_CALLED\n'; }
main TestApp < /dev/null
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Evil"* ]] || return 1
    [[ "$output" == *"BATCH_CALLED"* ]] || return 1
    [[ "$output" != *$'\033'* ]] || {
        printf 'raw escape reached the matched list: %s\n' "$output"
        return 1
    }
    [[ "$output" != *$'\007'* ]]
}

@test "app selector renders control characters in display names inert" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/app_selector.sh"

evil_name=$(printf 'Evil\033]2;owned\007App')
apps_data=("1700000000|/Applications/Evil.app|$evil_name|com.example.evil|1MB|Today|1024")
selected_apps=()
drain_pending_input() { :; }
captured=""
paginated_multi_select() { captured="$2"; MOLE_SELECTION_RESULT=""; return 1; }
tput() { echo 100; }

select_apps_for_uninstall || true
[[ "$captured" == *"Evil"* ]] || { printf 'missing name: %q\n' "$captured"; exit 1; }
if [[ "$captured" == *$'\033'* || "$captured" == *$'\007'* ]]; then
    printf 'raw control byte reached the selector: %q\n' "$captured"
    exit 1
fi
INNER

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "remove_mole clears shell completion integration and follows rc symlinks" {
    mkdir -p "$HOME/.local/bin" "$HOME/dotfiles" "$HOME/.config/fish/completions"
    cp "$PROJECT_ROOT/mole" "$HOME/.local/bin/mole"
    cp "$PROJECT_ROOT/mo" "$HOME/.local/bin/mo"
    cat > "$HOME/.zshrc" << 'RC'
# user zsh setting
# Mole shell completion
if output="$(mole completion zsh 2>/dev/null)"; then eval "$output"; fi
export PATH="$HOME/.local/bin:$PATH"
RC
    cat > "$HOME/dotfiles/bashrc" << 'RC'
# user bash setting
# Mole shell completion
if output="$(mole completion bash 2>/dev/null)"; then eval "$output"; fi
RC
    ln -s dotfiles/bashrc "$HOME/.bashrc"
    cat > "$HOME/.config/fish/config.fish" << 'RC'
# user fish setting
# Mole shell completion
set -l output (mole completion fish 2>/dev/null); and echo "$output" | source
RC
    printf '# generated\n# Mole completions for mole\n' > "$HOME/.config/fish/completions/mole.fish"
    printf '# generated\nsource %s\n' "$HOME/.config/fish/completions/mole.fish" > "$HOME/.config/fish/completions/mo.fish"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
drain_pending_input() { :; }
remove_mole false < <(printf '\n')
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    ! grep -Fq 'Mole shell completion' "$HOME/.zshrc" || return 1
    grep -Fq '# user zsh setting' "$HOME/.zshrc" || return 1
    grep -Fq "export PATH=\"\$HOME/.local/bin:\$PATH\"" "$HOME/.zshrc" || return 1
    [ -L "$HOME/.bashrc" ] || return 1
    ! grep -Fq 'Mole shell completion' "$HOME/dotfiles/bashrc" || return 1
    grep -Fq '# user bash setting' "$HOME/dotfiles/bashrc" || return 1
    ! grep -Fq 'Mole shell completion' "$HOME/.config/fish/config.fish" || return 1
    ! grep -Fq 'completion fish' "$HOME/.config/fish/config.fish" || return 1
    grep -Fq '# user fish setting' "$HOME/.config/fish/config.fish" || return 1
    [ ! -e "$HOME/.config/fish/completions/mole.fish" ] || return 1
    [ ! -e "$HOME/.config/fish/completions/mo.fish" ] || return 1
    [[ "$output" == *"Removed shell completion"* ]] || return 1
}

@test "remove_mole preserves multi-level rc links and unrelated completion tools" {
    mkdir -p "$HOME/.local/bin" "$HOME/dotfiles" "$HOME/.config/fish/completions" "$HOME/.cache/mole" "$HOME/Library/Logs/mole"
    rm -f "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile"
    cp "$PROJECT_ROOT/mole" "$HOME/.local/bin/mole"
    cp "$PROJECT_ROOT/mo" "$HOME/.local/bin/mo"
    cat > "$HOME/dotfiles/real-zshrc" << 'RC'
# user setting
# Mole shell completion
if output="$(mole completion zsh 2>/dev/null)"; then eval "$output"; fi
gizmo completion zsh
RC
    ln -s "$HOME/dotfiles/real-zshrc" "$HOME/dotfiles/link-zshrc"
    ln -s dotfiles/link-zshrc "$HOME/.zshrc"
    printf '# Mole shell completion\n' > "$HOME/.config/fish/completions/mole.fish"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
drain_pending_input() { :; }
remove_mole false < <(printf '\n')
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [ -L "$HOME/.zshrc" ] || return 1
    [ -L "$HOME/dotfiles/link-zshrc" ] || return 1
    ! grep -Fq 'Mole shell completion' "$HOME/dotfiles/real-zshrc" || return 1
    grep -Fq 'gizmo completion zsh' "$HOME/dotfiles/real-zshrc" || return 1
    ! grep -Fq 'Mole shell completion' "$HOME/.config/fish/completions/mole.fish" 2> /dev/null || return 1
    [ ! -e "$HOME/.config/fish/completions/mole.fish" ] || return 1
    grep -Fq "REMOVED $HOME/.zshrc (shell completion)" "$HOME/Library/Logs/mole/operations.log" || return 1
    grep -Fq "REMOVED $HOME/.config/fish/completions/mole.fish (fish completion)" "$HOME/Library/Logs/mole/operations.log" || return 1
    grep -Fq "REMOVED $HOME/.cache/mole (cache)" "$HOME/Library/Logs/mole/operations.log" || return 1
    grep -Fq "REMOVED $HOME/.local/bin/mole (launcher)" "$HOME/Library/Logs/mole/operations.log" || return 1
    grep -Fq "REMOVED $HOME/.local/bin/mo (launcher)" "$HOME/Library/Logs/mole/operations.log" || return 1
}

@test "remove_mole dry run lists shell completion without deleting it" {
    mkdir -p "$HOME/.local/bin" "$HOME/.config/fish/completions"
    rm -f "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile"
    cp "$PROJECT_ROOT/mole" "$HOME/.local/bin/mole"
    cat > "$HOME/.zshrc" << 'RC'
# Mole shell completion
if output="$(mole completion zsh 2>/dev/null)"; then eval "$output"; fi
RC
    printf '# generated\n' > "$HOME/.config/fish/completions/mole.fish"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
remove_mole true
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    grep -Fq '# Mole shell completion' "$HOME/.zshrc" || return 1
    [ -e "$HOME/.config/fish/completions/mole.fish" ] || return 1
    [[ "$output" == *"shell completion"* ]] || return 1
    [ -f "$HOME/.local/bin/mole" ] || return 1
}

@test "remove_mole names each shell completion file it cannot clean and exits nonzero" {
    mkdir -p "$HOME/.local/bin"
    rm -f "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile"
    cp "$PROJECT_ROOT/mole" "$HOME/.local/bin/mole"
    cat > "$HOME/.zshrc" << 'RC'
# Mole shell completion
if output="$(mole completion zsh 2>/dev/null)"; then eval "$output"; fi
RC

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
drain_pending_input() { :; }
mv() {
    local target="${*: -1}"
    if [[ "$target" == *".zshrc" ]]; then
        return 1
    fi
    command mv "$@"
}
remove_mole false < <(printf '\n')
EOF

    [ "$status" -eq 1 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Could not remove shell completion from $HOME/.zshrc"* ]] || return 1
    grep -Fq '# Mole shell completion' "$HOME/.zshrc" || return 1
}

@test "remove_mole keeps settings when a launcher cannot be removed" {
    local shape iso stuck
    for shape in mole unreadable-mole sudo-refused no-admin mo mo-link mo-to-mole mo-hard-link replaced-mole; do
        iso="$BATS_TEST_TMPDIR/$shape"
        mkdir -p "$iso/.local/bin" "$iso/.config/mole" "$iso/.cache/mole"
        cp "$PROJECT_ROOT/mole" "$PROJECT_ROOT/mo" "$iso/.local/bin/"
        [[ "$shape" != mo-link ]] || ln -sf mole "$iso/.local/bin/mo"
        # mo can also be the mole of an install in another folder.
        if [[ "$shape" == mo-to-mole || "$shape" == mo-hard-link ]]; then
            mkdir -p "$iso/custom/bin"
            mv "$iso/.local/bin/mole" "$iso/custom/bin/mole"
            [[ "$shape" != mo-to-mole ]] || ln -sf "$iso/custom/bin/mole" "$iso/.local/bin/mo"
            [[ "$shape" != mo-hard-link ]] || ln -f "$iso/custom/bin/mole" "$iso/.local/bin/mo"
        fi
        echo entry > "$iso/.config/mole/whitelist"
        printf '# Mole shell completion\n' > "$iso/.zshrc"
        [[ "$shape" != sudo-refused && "$shape" != no-admin ]] || chmod 555 "$iso/.local/bin"

        run env -u MOLE_CONFIG_DIR -u SCRIPT_DIR HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" SHAPE="$shape" \
            MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
# Called around the confirmation, after the launchers were found.
drain_pending_input() {
    [[ "$SHAPE" != replaced-mole ]] || printf '#!/bin/sh\n' > "$HOME/.local/bin/mole"
    # Discovery is over, so only the sudo stub below is reached from here.
    [[ "$SHAPE" != sudo-refused ]] || MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0
}
sudo() {
    printf '%s\n' "$*" >> "$HOME/sudo-calls"
    return 1
}
rm() {
    case "$SHAPE:${*: -1}" in
        mole:"$HOME/.local/bin/mole" | mo:"$HOME/.local/bin/mo" | mo-*:"$HOME/.local/bin/mo") return 1 ;;
        unreadable-mole:"$HOME/.local/bin/mole")
            chmod 000 "${*: -1}"
            return 1
            ;;
    esac
    command rm "$@"
}
remove_mole false < <(printf '\n')
EOF

        chmod 755 "$iso/.local/bin"
        stuck=mole
        [[ "$shape" != mo-to-mole && "$shape" != mo-hard-link ]] || stuck=mo
        case "$shape" in
            mole | unreadable-mole | sudo-refused | no-admin | mo-to-mole | mo-hard-link)
                [ "$status" -eq 1 ] || { echo "$shape: $output"; return 1; }
                [ -f "$iso/.config/mole/whitelist" ] || { echo "$shape: $output"; return 1; }
                [ -d "$iso/.cache/mole" ] || return 1
                grep -Fq '# Mole shell completion' "$iso/.zshrc" || return 1
                [[ "$output" == *"Could not remove $iso/.local/bin/$stuck"*"Mole was not fully removed"* ]] || return 1
                if [[ "$shape" == sudo-refused ]]; then
                    grep -qxF "rm -f $iso/.local/bin/mole" "$iso/sudo-calls" || return 1
                elif [[ "$shape" == no-admin ]]; then
                    [ ! -e "$iso/sudo-calls" ] || return 1
                fi
                ;;
            mo | mo-link)
                # Nothing is left to run, so the cleanup goes on.
                [ "$status" -eq 1 ] || { echo "$shape: $output"; return 1; }
                [ ! -e "$iso/.local/bin/mole" ] || return 1
                [ -f "$iso/.Trash/mole-config/whitelist" ] || { echo "$shape: $output"; return 1; }
                [ ! -e "$iso/.cache/mole" ] || return 1
                ! grep -Fq '# Mole shell completion' "$iso/.zshrc" || return 1
                [[ "$output" == *"Could not remove $iso/.local/bin/mo"*"uninstalled with some errors"* ]] || return 1
                ;;
            replaced-mole)
                # Another program's file is not Mole, so it does not count.
                [ "$status" -eq 0 ] || { echo "$shape: $output"; return 1; }
                [ -f "$iso/.Trash/mole-config/whitelist" ] || { echo "$shape: $output"; return 1; }
                [ -f "$iso/.local/bin/mole" ] || return 1
                ;;
        esac
    done
}

@test "remove_mole keeps settings when Homebrew cannot uninstall Mole" {
    local iso="$BATS_TEST_TMPDIR/brew-stuck"
    mkdir -p "$iso/.config/mole"
    echo entry > "$iso/.config/mole/whitelist"

    run env -u MOLE_CONFIG_DIR -u SCRIPT_DIR HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" \
        MOLE_TEST_MODE=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
drain_pending_input() { :; }
# Real installs on this machine stay out of reach.
_remove_is_mole_launcher() { return 1; }
is_homebrew_install() { return 1; }
brew() { return 1; }
# Test mode skips Homebrew discovery, so it starts only once that has run.
brew_mole_formula_installed() { MOLE_TEST_MODE=1; }
remove_mole false < <(printf '\n')
EOF

    [ "$status" -eq 1 ] || { echo "$output"; return 1; }
    [ -f "$iso/.config/mole/whitelist" ] || { echo "$output"; return 1; }
    [[ "$output" == *"Mole was not fully removed"* ]]
}

@test "batch preview display names are terminal-safe" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
evil_name=$(printf 'Evil\033]2;owned\007App')
safe_name=$(_uninstall_display_text "$evil_name")
[[ "$safe_name" == *"Evil"* && "$safe_name" == *"App"* ]] || exit 1
if [[ "$safe_name" == *$'\033'* || "$safe_name" == *$'\007'* ]]; then
    printf 'raw control byte reached the batch preview: %q\n' "$safe_name"
    exit 1
fi
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "batch preview and summaries render app names through the terminal-safe helper" {
    # shellcheck disable=SC2016
    grep -Fq 'display_app_name=$(_uninstall_display_text "$app_name")' "$PROJECT_ROOT/lib/uninstall/batch.sh" || return 1
    # shellcheck disable=SC2016
    grep -Fq 'Uninstalling $(_uninstall_display_text "$app_name")' "$PROJECT_ROOT/lib/uninstall/batch.sh" || return 1
    # shellcheck disable=SC2016
    grep -Fq 'running_list+="$(_uninstall_display_text "${running_at_uninstall_apps[idx]}")"' "$PROJECT_ROOT/lib/uninstall/batch.sh" || return 1
    # shellcheck disable=SC2016
    grep -Fq 'bg_list+="$(_uninstall_display_text "${background_items_warning_apps[idx]}")"' "$PROJECT_ROOT/lib/uninstall/batch.sh" || return 1
    # shellcheck disable=SC2016
    grep -Fq 'name=$(_uninstall_display_text "${item%%:*}")' "$PROJECT_ROOT/lib/uninstall/batch.sh" || return 1
    # shellcheck disable=SC2016
    grep -Fq 'ext_list+="$(_uninstall_display_text "${system_extension_warning_apps[idx]}")"' "$PROJECT_ROOT/lib/uninstall/batch.sh" || return 1
    # Every spinner and echo -e line that names the app renders it through the
    # helper (invisible marks, control bytes); comments are skipped, and zero
    # matching sites means the gate no longer reads the code it guards.
    local sites raw
    sites=$(grep -nE '^[[:space:]]*(start_inline_spinner|echo -e) .*app_name' "$PROJECT_ROOT/lib/uninstall/batch.sh" | grep -E '\$\{?app_name([^_a-zA-Z]|$)' || true)
    [[ $(printf '%s\n' "$sites" | grep -c .) -ge 6 ]] || { printf 'expected at least 6 render sites, got:\n%s\n' "$sites"; return 1; }
    # shellcheck disable=SC2016
    raw=$(printf '%s\n' "$sites" | sed 's/_uninstall_display_text "\$app_name"//g' | grep -E '\$\{?app_name([^_a-zA-Z]|$)' || true)
    [[ -z "$raw" ]] || { printf 'raw app name reaches the terminal:\n%s\n' "$raw"; return 1; }
}

@test "batch uninstall without a terminal exits nonzero and removes nothing" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/no-tty-fixture.XXXXXX")
    HOME="$fixture_home" create_app_artifacts

    run env -u MOLE_TEST_MODE HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
brew() { :; }
request_sudo_access() { return 0; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
enter_alt_screen() { :; }
leave_alt_screen() { :; }
hide_cursor() { :; }
show_cursor() { :; }
remove_apps_from_dock() { :; }
pgrep() { return 1; }
pkill() { return 0; }
sudo() { return 0; }
app_bundle="$HOME/Applications/TestApp.app"
selected_apps=("0|$app_bundle|TestApp|com.example.TestApp|0|Never")
rc=0
MOLE_TEST_MODE=0 batch_uninstall_applications < /dev/null || rc=$?
printf 'RC=%s\n' "$rc"
exit "$rc"
EOF

    [ "$status" -ne 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=1"* ]] || { echo "$output"; return 1; }
    [ -d "$fixture_home/Applications/TestApp.app" ] || return 1
    [ -d "$fixture_home/Library/Application Support/TestApp" ] || return 1
}

@test "completion removal preserves quoted and mixed commands byte for byte" {
    cat > "$HOME/expected-user-lines" <<'RC'
export NOTE="mo completion zsh"
alias setup='mo completion zsh; echo keep'
if command -v mole; then source <(mole completion zsh); export KEEP=yes; fi
# Run mole completion zsh to inspect the script
RC
    cat "$HOME/expected-user-lines" > "$HOME/.zshrc"
    cat >> "$HOME/.zshrc" <<'RC'
# Mole shell completion
if output="$(mole completion zsh 2>/dev/null)"; then eval "$output"; fi
eval "$(mo completion bash)"
source <(mole completion zsh)
set -l output (mo completion fish 2>/dev/null); and echo "$output" | source
mo completion fish | source
RC
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
_remove_completion_integration
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    cmp "$HOME/expected-user-lines" "$HOME/.zshrc" || return 1
}

@test "_remove_completion_integration preserves unrelated lines when noclobber is inherited" {
    local iso="$BATS_TEST_TMPDIR/remove-noclobber"
    mkdir -p "$iso/dotfiles"
    cat > "$iso/expected-zshrc" <<'RC'
export KEEP_FIRST=yes
export KEEP_LAST=yes
RC
    cat "$iso/expected-zshrc" > "$iso/dotfiles/zshrc"
    cat >> "$iso/dotfiles/zshrc" <<'RC'
# Mole shell completion
if output="$(mole completion zsh 2>/dev/null)"; then eval "$output"; fi
RC
    chmod 640 "$iso/dotfiles/zshrc"
    ln -s dotfiles/zshrc "$iso/.zshrc"

    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" SHELLOPTS=noclobber MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
_remove_completion_integration
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -L "$iso/.zshrc" ] || return 1
    cmp -s "$iso/expected-zshrc" "$iso/dotfiles/zshrc" || { cat "$iso/dotfiles/zshrc"; return 1; }
    [ "$(/usr/bin/stat -f '%Lp' "$iso/dotfiles/zshrc")" = "640" ] || return 1
    [[ -z "$(find "$iso/dotfiles" -maxdepth 1 -name '.mole-completion-clean.*')" ]] || return 1
    [[ "$output" == *"Removed shell completion from $iso/.zshrc"* ]]
}

@test "_remove_completion_integration preserves the shell config when rewriting fails" {
    local iso="$BATS_TEST_TMPDIR/remove-rewrite-fail"
    mkdir -p "$iso/dotfiles" "$iso/readonly-bin" "$iso/failing-bin"
    cat > "$iso/expected-zshrc" <<'RC'
export KEEP_FIRST=yes
export KEEP_LAST=yes
# Mole shell completion
if output="$(mole completion zsh 2>/dev/null)"; then eval "$output"; fi
RC
    cp "$iso/expected-zshrc" "$iso/dotfiles/zshrc"
    ln -s dotfiles/zshrc "$iso/.zshrc"

    # Case 1: temp file cannot be written (redirection fails with status 1).
    # Also verify the scratch file is created beside the resolved target.
    cat > "$iso/readonly-bin/mktemp" <<'SH'
#!/bin/bash
file=$(/usr/bin/mktemp "$@") || exit
printf '%s\n' "$file" >> "${MOLE_TEST_MKTEMP_LOG:?}"
chmod 400 "$file"
printf '%s\n' "$file"
SH
    chmod +x "$iso/readonly-bin/mktemp"

    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        MOLE_TEST_MKTEMP_LOG="$iso/mktemp.log" PATH="$iso/readonly-bin:$PATH" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
_remove_completion_integration
EOF

    [ "$status" -ne 0 ] || { echo "$output"; return 1; }
    cmp -s "$iso/expected-zshrc" "$iso/dotfiles/zshrc" || { cat "$iso/dotfiles/zshrc"; return 1; }
    [[ "$output" != *"Removed shell completion"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"$iso/.zshrc"* ]] || { echo "$output"; return 1; }
    grep -Fq "$iso/dotfiles/.mole-completion-clean." "$iso/mktemp.log" || { cat "$iso/mktemp.log"; return 1; }
    [[ -z "$(find "$iso/dotfiles" -maxdepth 1 -name '.mole-completion-clean.*')" ]] || return 1

    # Case 2: grep stops after a partial copy and exits nonzero (e.g. full disk).
    cat > "$iso/failing-bin/grep" <<'SH'
#!/bin/bash
if [[ "${1:-}" == "-Ev" ]]; then
    /usr/bin/head -n 1 "$3"
    exit 2
fi
exec /usr/bin/grep "$@"
SH
    chmod +x "$iso/failing-bin/grep"

    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        PATH="$iso/failing-bin:$PATH" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
_remove_completion_integration
EOF

    [ "$status" -ne 0 ] || { echo "$output"; return 1; }
    cmp -s "$iso/expected-zshrc" "$iso/dotfiles/zshrc" || { cat "$iso/dotfiles/zshrc"; return 1; }
    [[ "$output" != *"Removed shell completion"* ]] || { echo "$output"; return 1; }
    [[ -z "$(find "$iso/dotfiles" -maxdepth 1 -name '.mole-completion-clean.*')" ]]
}

@test "_remove_completion_integration empties a config with only Mole completion lines" {
    local iso="$BATS_TEST_TMPDIR/remove-only-mole"
    mkdir -p "$iso" "$iso/readonly-bin"
    cat > "$iso/expected-only-mole" <<'RC'
# Mole shell completion
if output="$(mole completion zsh 2>/dev/null)"; then eval "$output"; fi
RC
    cp "$iso/expected-only-mole" "$iso/.zshrc"
    chmod 640 "$iso/.zshrc"

    # Unwritable temp file must still fail closed even when no user lines exist.
    cat > "$iso/readonly-bin/mktemp" <<'SH'
#!/bin/bash
file=$(/usr/bin/mktemp "$@") || exit
chmod 400 "$file"
printf '%s\n' "$file"
SH
    chmod +x "$iso/readonly-bin/mktemp"

    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        PATH="$iso/readonly-bin:$PATH" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
_remove_completion_integration
EOF

    [ "$status" -ne 0 ] || { echo "$output"; return 1; }
    cmp -s "$iso/expected-only-mole" "$iso/.zshrc" || { cat "$iso/.zshrc"; return 1; }
    [[ "$output" != *"Removed shell completion"* ]] || { echo "$output"; return 1; }

    # Normal rewrite (even with noclobber active) cleanly empties the file.
    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" SHELLOPTS=noclobber MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
_remove_completion_integration
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$iso/.zshrc" ] || return 1
    [ ! -s "$iso/.zshrc" ] || { cat "$iso/.zshrc"; return 1; }
    [ "$(/usr/bin/stat -f '%Lp' "$iso/.zshrc")" = "640" ] || return 1
    [[ "$output" == *"Removed shell completion from $iso/.zshrc"* ]]
}

@test "remove_mole without a terminal exits nonzero and removes nothing" {
    local iso="$BATS_TEST_TMPDIR/no-tty-remove"
    mkdir -p "$iso/.local/bin" "$iso/.config/mole" "$iso/.cache/mole"
    cp "$PROJECT_ROOT/mole" "$iso/.local/bin/mole"
    cp "$PROJECT_ROOT/mo" "$iso/.local/bin/mo"

    run env -u MOLE_TEST_MODE HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/remove.sh"
drain_pending_input() { :; }
remove_mole false < /dev/null
EOF

    [ "$status" -ne 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"interactive terminal"* ]] || { echo "$output"; return 1; }
    [ -f "$iso/.local/bin/mole" ] || return 1
    [ -f "$iso/.local/bin/mo" ] || return 1
    [ -d "$iso/.config/mole" ] || return 1
    [ -d "$iso/.cache/mole" ] || return 1
}

@test "uninstall summary states Trash bytes without calling them freed" {
    # A Trash run leaves the bytes in the Trash, so "freed" overclaimed until
    # the Trash was emptied. --permanent really frees them and keeps the word.
    local mode
    for mode in trash permanent; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_DELETE_MODE="$mode" \
            /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
success_count=1 failed_count=0 total_size_freed=2048
failed_items=() success_items=("Foo")
system_extension_warning_apps=() review_only_system_leftovers=()
background_items_warning_apps=() daemon_guidance=() running_at_uninstall_apps=()
_batch_render_summary
EOF
        [ "$status" -eq 0 ] || { echo "$mode: $output"; return 1; }
        local plain
        plain=$(printf '%s\n' "$output" | sed $'s/\033\\[[0-9;]*m//g')
        if [[ "$mode" == "trash" ]]; then
            [[ "$plain" == *"Removed 1 app · 2.1MB: Foo"* ]] || { echo "$plain"; return 1; }
            [[ "$plain" != *"freed"* ]] || { echo "$plain"; return 1; }
        else
            [[ "$plain" == *"Removed 1 app, freed 2.1MB: Foo"* ]] || { echo "$plain"; return 1; }
        fi
    done
}

@test "match_apps_by_name finds a Homebrew app by the cask token --list prints" {
    run /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|/Applications/Visual Studio Code.app|Code|com.microsoft.VSCode|500 MB|1000000|512000"
	"1001|/Volumes/Spare/Applications/Visual Studio Code.app|Code|com.microsoft.VSCode|500 MB|1000001|512000"
	"1002|/Applications/Gemini.app|Gemini|com.google.Gemini|300 MB|1000002|307200"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
brew_cask_token_app_names() { [[ "$1" == visual-studio-code ]] && echo "Visual Studio Code.app"; return 0; }
get_brew_cask_name() { [[ "$1" == "/Applications/Visual Studio Code.app" ]] && echo visual-studio-code; }
match_apps_by_name "visual-studio-code"
echo "count=${#selected_apps[@]}"
echo "match=${selected_apps[0]-}"
SCRIPT

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"count=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"match=1000|/Applications/Visual Studio Code.app|"* ]] || { echo "$output"; return 1; }
}

@test "match_apps_by_name prefers a name match over a cask token" {
    run /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|/Applications/Foo.app|Foo|com.example.Foo|1 MB|1000000|1024"
	"1001|/Applications/Bar.app|Bar|com.example.Bar|1 MB|1000001|1024"
)
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
brew_cask_token_app_names() { echo "CASK_PROBED:$1" >&2; echo "Bar.app"; }
get_brew_cask_name() { echo foo; }
match_apps_by_name "foo"
echo "count=${#selected_apps[@]}"
echo "match=${selected_apps[0]-}"
SCRIPT

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"count=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"match=1000|/Applications/Foo.app|"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"CASK_PROBED"* ]] || { echo "$output"; return 1; }
}

@test "match_apps_by_name skips a cask token several apps share and reports an unknown token" {
    run /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
selected_apps=()
apps_data=(
	"1000|/Applications/Tool.app|Tool|com.example.Tool|1 MB|1000000|1024"
	"1001|$HOME/Applications/Tool.app|Tool|com.example.Tool|1 MB|1000001|1024"
)
mole_terminal_safe_text() { printf '%s' "$1"; }
source "$PROJECT_ROOT/tests/test_match_apps_helper.sh"
brew_cask_token_app_names() { [[ "$1" == shared-token ]] && echo "Tool.app"; return 0; }
get_brew_cask_name() { echo shared-token; }
match_apps_by_name "shared-token"
echo "count=${#selected_apps[@]}"
match_apps_by_name "no-such-token"
echo "count2=${#selected_apps[@]}"
SCRIPT

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"'shared-token' matches 2 applications"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"count=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"No application found matching 'no-such-token'"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"count2=0"* ]] || { echo "$output"; return 1; }
}

@test "uninstall passes option-shaped names after the terminator to the matcher" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
log_operation_session_start() { :; }
uninstall_list_apps() { echo "Unexpected inventory mode"; exit 88; }
scan_applications() { mktemp; }
load_applications() { rm -f "$1"; }
match_apps_by_name() {
    printf 'dry_run=%s delete_mode=%s data=%s debug=%s\n' \
        "$MOLE_DRY_RUN" "$MOLE_DELETE_MODE" "$MOLE_UNINSTALL_WITH_DATA" "${MO_DEBUG:-0}"
    printf 'name=<%s>\n' "$@"
    exit 0
}
unset MO_DEBUG
MOLE_DELETE_MODE=trash main --dry-run -- --list --help --permanent --with-data --debug "Two words" --
INNER

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"dry_run=1 delete_mode=trash data=own debug=0"* ]] || return 1
    [[ "$output" == *$'name=<--list>\nname=<--help>\nname=<--permanent>\nname=<--with-data>\nname=<--debug>\nname=<Two words>\nname=<-->'* ]]
}

@test "selected summary formats sizes once per row in the caller and preserves the selection" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
tput() { echo 96; }
uninstall_app_is_steam_launcher() {
    printf '%s:%s\n' "$BASH_SUBSHELL" "${1##*/}" >> "$HOME/probes"
    [[ "$1" == */Game.app ]]
}
selected_apps=(
    "1|$HOME/Tools.app|工具|org.test.tools|Unknown|Never|0"
    "2|$HOME/Game.app|Écran|org.test.game|1MB|2 days ago|1024"
)
before=$(declare -p selected_apps)
_uninstall_print_selected_summary "Selected" > "$HOME/rows"
[[ "$(declare -p selected_apps)" == "$before" ]] || exit 1
grep -Eq '工具 +N/A +[|] +Last: Unknown$' "$HOME/rows" || exit 1
grep -Eq 'Écran +N/A \(Steam-managed\) +[|] +Last: 2d ago$' "$HOME/rows" || exit 1
diff -u <(printf '0:Tools.app\n0:Game.app\n') "$HOME/probes"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
