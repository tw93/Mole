#!/usr/bin/env bats

load helpers/common

# Regression for #1342: when a cleanup scan/size check hits its internal
# timeout (exit 124), `mo clean` must still print the final summary with an
# explicit reason instead of exiting silently mid-run.

setup_file() {
    mole_test_setup_home clean-summary-cancel

    mkdir -p "$HOME/Library/Caches"
    mkdir -p "$HOME/.config/mole"
    for i in 1 2 3 4 5; do
        mkdir -p "$HOME/Library/Caches/cachedir$i"
    done
}

teardown_file() {
    mole_test_teardown_home
}

setup() {
    if [[ "$HOME" != "${BATS_TEST_DIRNAME}/tmp-clean-summary-cancel."* ]]; then
        printf 'FATAL: HOME is not a test temp dir: %s\n' "$HOME" >&2
        return 1
    fi
}

run_perform_cleanup_with() {
    export SECTION_RC="$1"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
# Stub every section so perform_cleanup never scans the real machine.
for fn in clean_user_essentials clean_finder_metadata clean_app_caches \
    clean_browsers run_cloud_and_office_cleanup clean_developer_tools \
    clean_user_gui_applications clean_virtualization_tools \
    clean_application_support_logs clean_orphaned_app_data \
    clean_orphaned_system_services clean_orphaned_container_stubs \
    show_user_launch_agent_hint_notice \
    clean_apple_silicon_caches clean_cached_device_firmware \
    clean_time_machine_failed_backups check_large_file_candidates \
    show_project_artifact_hint_notice; do
    eval "$fn() { return 0; }"
done
clean_user_essentials() { return "$SECTION_RC"; }
if [[ "${MOLE_TEST_DEFER_DEVELOPER_TOOLS:-0}" == "1" ]]; then
    clean_developer_tools() {
        mole_defer_cleanup_family "Xcode"
        mole_defer_cleanup_family "Simulator"
        mole_defer_cleanup_family "Xcode"
    }
fi
if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
    prepare_clean_preview_file
    write_clean_preview_header
fi
perform_cleanup
EOF
}

@test "orphaned leftover mdfind timeout does not cancel later sections (#1584)" {
    mkdir -p "$HOME/Library/Caches/com.example.stale"
    touch -t 200001010000 "$HOME/Library/Caches/com.example.stale"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_DRY_RUN=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
for fn in clean_user_essentials clean_finder_metadata clean_app_caches \
    clean_browsers run_cloud_and_office_cleanup clean_developer_tools \
    clean_user_gui_applications clean_virtualization_tools \
    clean_application_support_logs \
    clean_orphaned_system_services clean_orphaned_container_stubs \
    show_user_launch_agent_hint_notice \
    clean_apple_silicon_caches clean_cached_device_firmware \
    clean_time_machine_failed_backups check_large_file_candidates \
    show_project_artifact_hint_notice; do
    eval "$fn() { return 0; }"
done
scan_installed_apps() { : > "$1"; }
run_with_timeout() {
    local _timeout="$1"
    shift
    if [[ "$1" == mdfind ]]; then
        return 124
    fi
    "$@"
}
check_large_file_candidates() { echo LATER_SECTION; return 0; }
perform_cleanup
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"LATER_SECTION"* ]] || return 1
    [[ "$output" == *"Dry run complete"* ]] || return 1
    [[ "$output" != *"Dry run cancelled"* ]] || return 1
}

@test "dry run lists each deferred family once in the summary (#2039)" {
    MOLE_DRY_RUN=1 MOLE_TEST_DEFER_DEVELOPER_TOOLS=1 run_perform_cleanup_with 0

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local notice="Skipped in this preview · Xcode, Simulator"
    [[ "$output" == *"Dry run complete"*$'\n'"$notice"$'\n'* ]] || { echo "$output"; return 1; }
    [[ "$(grep -cF 'Skipped in this preview' <<< "$output")" -eq 1 ]] || { echo "$output"; return 1; }
}

@test "real cleanup omits the preview deferral notice (#2039)" {
    MOLE_DRY_RUN=0 MOLE_TEST_DEFER_DEVELOPER_TOOLS=1 run_perform_cleanup_with 0

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Cleanup complete"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Skipped in this preview"* ]] || { echo "$output"; return 1; }
}

@test "sizing timeout (124) still prints the summary (#1342)" {
    run_perform_cleanup_with 124

    [ "$status" -eq 124 ]
    [[ "$output" == *"Cleanup cancelled"* ]] || return 1
    [[ "$output" == *"timed out (exit 124)"* ]] || return 1
    [[ "$output" == *"Remaining cleanup was skipped"* ]]
}

@test "a timeout names the cancelled step in the summary and mole.log" {
    run_perform_cleanup_with 124

    [ "$status" -eq 124 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Cancelled: clean_user_essentials timed out (exit 124)."* ]] || return 1
    grep -qF "WARNING: Cancelled: clean_user_essentials timed out (exit 124). Section: User essentials." \
        "$HOME/Library/Logs/mole/mole.log"
}

@test "the innermost cancellation label wins over the step name" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
for fn in clean_user_essentials clean_finder_metadata clean_app_caches \
    clean_browsers run_cloud_and_office_cleanup clean_developer_tools \
    clean_user_gui_applications clean_virtualization_tools \
    clean_application_support_logs clean_orphaned_app_data \
    clean_orphaned_system_services clean_orphaned_container_stubs \
    show_user_launch_agent_hint_notice \
    clean_apple_silicon_caches clean_cached_device_firmware \
    clean_time_machine_failed_backups check_large_file_candidates \
    show_project_artifact_hint_notice; do
    eval "$fn() { return 0; }"
done
clean_app_caches() {
    MOLE_CURRENT_COMMAND=clean
    _mole_record_clean_cancellation 124 "Slow owner cache"
    return 124
}
perform_cleanup
EOF

    [ "$status" -eq 124 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Cancelled: Slow owner cache timed out (exit 124)."* ]] || return 1
    [[ "$output" != *"clean_app_caches timed out"* ]] || return 1
    grep -qF "WARNING: Cancelled: Slow owner cache timed out (exit 124). Section: App caches." \
        "$HOME/Library/Logs/mole/mole.log"
}

@test "interrupted section (>=128) prints an interrupted summary" {
    run_perform_cleanup_with 130

    [ "$status" -eq 130 ]
    [[ "$output" == *"Cleanup interrupted"* ]] || return 1
    [[ "$output" == *"was interrupted (exit 130)"* ]]
}

@test "external volume scan failure makes the command incomplete" {
    mkdir -p "$HOME/External"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
EXTERNAL_VOLUME_TARGET="$HOME/External"
clean_external_volume_target() {
    echo "EXTERNAL_SCAN_FAILED"
    return 7
}
set +e
perform_cleanup
cleanup_rc=$?
set -e
printf 'RC=%s\n' "$cleanup_rc"
exit "$cleanup_rc"
EOF

    [ "$status" -eq 7 ] || { echo "$output"; return 1; }
    [[ "$output" == *"EXTERNAL_SCAN_FAILED"* ]] || return 1
    [[ "$output" == *"Cleanup incomplete"* ]] || return 1
    [[ "$output" == *"failed (exit 7)"* ]] || return 1
    [[ "$output" != *"Cleanup complete"* ]] || return 1
    [[ "$output" != *"system already clean"* ]] || return 1
    [[ "$output" != *"System was already clean"* ]] || return 1
}

# Exercise the real external-volume and Finder-metadata helpers through the
# command orchestrator. Only filesystem discovery and removal are mocked.
run_external_finder_scan_with() {
    local protect_finder="${3:-false}"
    local protect_ds="${4:-$protect_finder}"
    local test_home="$HOME/finder-$1-$2-$protect_finder-$protect_ds"
    mkdir -p "$test_home/External"
    touch "$test_home/External/.DS_Store" "$test_home/External/._later"
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" \
        FINDER_SCAN_RC="$1" TEST_DRY_RUN="$2" TEST_PROTECT_FINDER="$protect_finder" \
        TEST_PROTECT_DS_STORE="$protect_ds" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
EXTERNAL_VOLUME_TARGET="$HOME/External"
DRY_RUN="$TEST_DRY_RUN"
PROTECT_FINDER_METADATA="$TEST_PROTECT_FINDER"
PROTECT_DS_STORE="$TEST_PROTECT_DS_STORE"
start_section_spinner() { echo "SPINNER_START"; }
stop_section_spinner() { echo "SPINNER_STOP"; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
get_path_size_kb() { printf '1\n'; }
run_with_timeout() {
    case "$*" in
        *-name\ .DS_Store*)
            echo "FINDER_SCAN" >&2
            printf '%s\0' "$EXTERNAL_VOLUME_TARGET/.DS_Store"
            return "$FINDER_SCAN_RC"
            ;;
        *-name\ ._*)
            printf '%s\0' "$EXTERNAL_VOLUME_TARGET/._later"
            return 0
            ;;
        *) echo "UNEXPECTED_PROBE:$*" >&2; return 99 ;;
    esac
}
safe_remove() { echo "REMOVE:$1" >> "$HOME/sinks.trace"; }
record_dry_run_cleanup_target() { echo "PREVIEW:$1" >> "$HOME/sinks.trace"; }
set +e
perform_cleanup
cleanup_rc=$?
set -e
if [[ -f "$HOME/sinks.trace" ]]; then
    cat "$HOME/sinks.trace"
fi
printf 'RC=%s CANCEL=%s FILES=%s\n' \
    "$cleanup_rc" "${MOLE_CLEAN_CANCEL_STATUS:-0}" "$files_cleaned"
exit "$cleanup_rc"
EOF
}

@test "external Finder scan failure stops later cleanup and reports incomplete" {
    run_external_finder_scan_with 7 false
    [ "$status" -eq 1 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Cleanup incomplete"* ]] || return 1
    [[ "$output" == *"RC=1 CANCEL=0 FILES=0"* ]] || return 1
    [[ "$output" == *"SPINNER_STOP"* ]] || return 1
    [[ "$output" != *"REMOVE:"* && "$output" != *"PREVIEW:"* ]] || return 1
}

@test "external Finder scan timeout stops later cleanup and reports cancellation" {
    run_external_finder_scan_with 124 false
    [ "$status" -eq 124 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Cleanup cancelled"* ]] || return 1
    [[ "$output" == *"RC=124 CANCEL=124 FILES=0"* ]] || return 1
    [[ "$output" == *"SPINNER_STOP"* ]] || return 1
    [[ "$output" != *"REMOVE:"* && "$output" != *"PREVIEW:"* ]] || return 1
}

@test "external Finder scan interruption stops later cleanup and reports interruption" {
    run_external_finder_scan_with 130 false
    [ "$status" -eq 130 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Cleanup interrupted"* ]] || return 1
    [[ "$output" == *"RC=130 CANCEL=130 FILES=0"* ]] || return 1
    [[ "$output" != *"REMOVE:"* && "$output" != *"PREVIEW:"* ]] || return 1
}

@test "external Finder scan timeout also stops later dry-run previews" {
    run_external_finder_scan_with 124 true
    [ "$status" -eq 124 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=124 CANCEL=124 FILES=0"* ]] || return 1
    [[ "$output" != *"REMOVE:"* && "$output" != *"PREVIEW:"* ]] || return 1
}

@test "complete external Finder scans allow the later eligible candidate" {
    for dry_run in false true; do
        run_external_finder_scan_with 0 "$dry_run"
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"RC=0 CANCEL=0"* ]] || { echo "$output"; return 1; }
        [[ "$output" == *"/External/.DS_Store"* ]] || return 1
        [[ "$output" == *"/External/._later"* ]] || return 1
        if [[ "$dry_run" == true ]]; then
            [[ "$output" == *"PREVIEW:"* && "$output" != *"REMOVE:"* ]] || return 1
        else
            [[ "$output" == *"REMOVE:"* && "$output" != *"PREVIEW:"* ]] || return 1
        fi
    done
}

@test "protected Finder metadata skips both external scans" {
    run_external_finder_scan_with 124 false true
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0 CANCEL=0 FILES=0"* ]] || return 1
    [[ "$output" != *"REMOVE:"* && "$output" != *"PREVIEW:"* ]] || return 1
    [[ "$output" != *"/External/.DS_Store"* ]] || return 1
    [[ "$output" != *"/External/._later"* ]] || return 1
}

@test "cloud safety cancellation crosses the timeout worker and stops later sections" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

for fn in clean_user_essentials clean_finder_metadata clean_app_caches \
    clean_browsers clean_user_gui_applications clean_virtualization_tools \
    clean_application_support_logs clean_orphaned_app_data \
    clean_orphaned_system_services clean_orphaned_container_stubs \
    show_user_launch_agent_hint_notice clean_apple_silicon_caches \
    clean_cached_device_firmware clean_time_machine_failed_backups \
    check_large_file_candidates show_project_artifact_hint_notice; do
    eval "$fn() { return 0; }"
done

clean_cloud_storage() {
    MOLE_CLEAN_CANCEL_STATUS=124
    export MOLE_CLEAN_CANCEL_STATUS
    return 0
}
clean_office_applications() {
    echo "UNEXPECTED_OFFICE"
}
clean_developer_tools() {
    echo "UNEXPECTED_LATER_SECTION"
}
perform_cleanup
EOF

    [ "$status" -eq 124 ] || return 1
    [[ "$output" == *"Cleanup cancelled"* ]] || return 1
    [[ "$output" == *"Remaining cleanup was skipped"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_"* ]]
}

@test "successful run still prints a complete summary" {
    run_perform_cleanup_with 0

    [ "$status" -eq 0 ]
    [[ "$output" == *"Cleanup complete"* ]] || return 1
    [[ "$output" != *"Cleanup cancelled"* ]]
}

# A df on PATH that reports one volume of $1 1K blocks with $2 available, the
# columns `df -Pk` prints. clean reads the Free space line from the same df.
use_fake_df() {
    local fake_bin="$BATS_TEST_TMPDIR/fake-df-bin"
    mkdir -p "$fake_bin"
    cat > "$fake_bin/df" << EOF
#!/bin/bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/disk1s1 $1 1 $2 0% /System/Volumes/Data"
EOF
    chmod +x "$fake_bin/df"
    export PATH="$fake_bin:$PATH"
    export NO_COLOR=1
}

@test "a run that leaves the disk critical points at mo analyze below the summary" {
    # 234GB volume with 15.6GB free: 93% used and under 30GB free.
    use_fake_df 245366784 16375808
    MOLE_DRY_RUN=0 run_perform_cleanup_with 0

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local hint="⊙ Disk still 93% full, run mo analyze to see the biggest folders"
    [[ "$output" == *"Free space: "*$'\n'"======"*$'\n\n'"$hint"* ]] || { echo "$output"; return 1; }
    [[ "$(grep -cF 'mo analyze' <<< "$output")" -eq 1 ]] || { echo "$output"; return 1; }
}

@test "the mo analyze hint needs both 90% used and under 30GB free, as mo status does" {
    # 2TB volume at 95% used still has 100GB free.
    use_fake_df 1953125000 97656250
    MOLE_DRY_RUN=0 run_perform_cleanup_with 0
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Cleanup complete"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"mo analyze"* ]] || { echo "$output"; return 1; }

    # 128GB volume with 20GB free is 84% used.
    use_fake_df 125000000 19531250
    MOLE_DRY_RUN=0 run_perform_cleanup_with 0
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"mo analyze"* ]] || { echo "$output"; return 1; }

    # A df that fails prints nothing and keeps the run successful.
    use_fake_df 245366784 16375808
    printf '#!/bin/bash\nexit 1\n' > "$BATS_TEST_TMPDIR/fake-df-bin/df"
    MOLE_DRY_RUN=0 run_perform_cleanup_with 0
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"mo analyze"* ]] || { echo "$output"; return 1; }
}

@test "dry runs, cancelled runs and external volumes leave out the mo analyze hint" {
    use_fake_df 245366784 16375808

    MOLE_DRY_RUN=1 run_perform_cleanup_with 0
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Dry run complete"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"mo analyze"* ]] || { echo "$output"; return 1; }

    MOLE_DRY_RUN=0 run_perform_cleanup_with 124
    [ "$status" -eq 124 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Cleanup cancelled"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"mo analyze"* ]] || { echo "$output"; return 1; }

    # `mo clean --external` cleans another volume; the critical one is still
    # the system volume, which that run did not touch.
    mkdir -p "$HOME/External"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_DRY_RUN=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
EXTERNAL_VOLUME_TARGET="$HOME/External"
clean_external_volume_target() { return 0; }
perform_cleanup
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Cleanup complete"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"mo analyze"* ]]
}

@test "real-run summary colors the tracked cleanup size by unit" {
    # MOLE_TEST_MODE would stop perform_cleanup before the summary;
    # MOLE_TEST_NO_AUTH alone keeps ANSI colors on without a terminal.
    run env -u NO_COLOR -u MOLE_TEST_MODE HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
for fn in clean_user_essentials clean_finder_metadata clean_app_caches \
    clean_browsers run_cloud_and_office_cleanup clean_developer_tools \
    clean_user_gui_applications clean_virtualization_tools \
    clean_application_support_logs clean_orphaned_app_data \
    clean_orphaned_system_services clean_orphaned_container_stubs \
    show_user_launch_agent_hint_notice \
    clean_apple_silicon_caches clean_cached_device_firmware \
    clean_time_machine_failed_backups check_large_file_candidates \
    show_project_artifact_hint_notice; do
    eval "$fn() { return 0; }"
done
clean_user_essentials() {
    total_size_cleaned=10485760
    files_cleaned=42
    total_items=9
}
perform_cleanup
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *$'Removed: \033[0;31m10.74GB\033[0m'* ]]
}

@test "partial cleanup keeps routine timeouts out of the default summary" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MO_DEBUG=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
# Stub every section so perform_cleanup never scans the real machine.
for fn in clean_user_essentials clean_finder_metadata clean_app_caches \
    clean_browsers run_cloud_and_office_cleanup clean_developer_tools \
    clean_user_gui_applications clean_virtualization_tools \
    clean_application_support_logs clean_orphaned_app_data \
    clean_orphaned_system_services clean_orphaned_container_stubs \
    show_user_launch_agent_hint_notice \
    clean_apple_silicon_caches clean_cached_device_firmware \
    clean_time_machine_failed_backups check_large_file_candidates \
    show_project_artifact_hint_notice; do
    eval "$fn() { return 0; }"
done
clean_user_essentials() {
    MOLE_CLEAN_REMOVAL_TIMEOUTS=2
    MOLE_CLEAN_SIZING_TIMEOUTS=1
    total_size_cleaned=10485760
    files_cleaned=42
    total_items=9
}
perform_cleanup
printf 'RECORDED=%s/%s\n' "$MOLE_CLEAN_SIZING_TIMEOUTS" "$MOLE_CLEAN_REMOVAL_TIMEOUTS"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # The full runner enables ANSI colors; assert the rendered text in either mode.
    local plain_output
    plain_output=$(printf '%s' "$output" | sed -E $'s/\033\\[[0-9;]*m//g')
    [[ "$output" == *"Cleanup complete"* ]] || return 1
    [[ "$plain_output" == *"Removed: 10.74GB+ · 42 items"* ]] || return 1
    [[ "$output" == *"RECORDED=1/2"* ]] || return 1
    [[ "$output" == *"Free space:"* ]] || return 1
    [[ "$output" != *"size-check budget"* && "$output" != *"removal budget"* ]] || return 1
    [[ "$output" != *"MOLE_TIMEOUT_DISK_VERIFY_SEC"* && "$output" != *"Run clean again"* ]] || return 1
    [[ "$output" != *"Categories:"* && "$output" != *"4K movie"* ]] || return 1
}

@test "debug output retains routine timeout details and paths (#1384)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MO_DEBUG=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
for fn in clean_user_essentials clean_finder_metadata clean_app_caches \
    clean_browsers run_cloud_and_office_cleanup clean_developer_tools \
    clean_user_gui_applications clean_virtualization_tools \
    clean_application_support_logs clean_orphaned_app_data \
    clean_orphaned_system_services clean_orphaned_container_stubs \
    show_user_launch_agent_hint_notice \
    clean_apple_silicon_caches clean_cached_device_firmware \
    clean_time_machine_failed_backups check_large_file_candidates \
    show_project_artifact_hint_notice; do
    eval "$fn() { return 0; }"
done
clean_user_essentials() {
    MOLE_CLEAN_REMOVAL_TIMEOUTS=2
    MOLE_CLEAN_SIZING_TIMEOUTS=1
    _mole_record_removal_timeout_path "$HOME/Library/Developer/XCTestDevices/clone-one"
    _mole_record_removal_timeout_path "$HOME/Library/Developer/XCTestDevices/clone-two"
    return 0
}
perform_cleanup
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"2 item(s) exceeded the 30s removal budget"* ]] || return 1
    [[ "$output" == *"size-check budget"* ]] || return 1
    [[ "$output" == *"XCTestDevices/clone-one"* ]] || return 1
    [[ "$output" == *"XCTestDevices/clone-two"* ]] || return 1
    # Abbreviated to ~: three absolute paths under the home directory run past
    # the one line this note is capped to.
    [[ "$output" == *"~/Library/Developer/XCTestDevices/clone-one"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"$HOME/Library/Developer/XCTestDevices/clone-one"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"System was already clean"* ]] || return 1
}

@test "sizing timeouts still clean and the summary reports the under-count (#1374)" {
    mkdir -p "$HOME/Library/Caches/cache1374"
    printf x > "$HOME/Library/Caches/cache1374/file.bin"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
# Stub every section so perform_cleanup never scans the real machine.
for fn in clean_finder_metadata clean_app_caches \
    clean_browsers run_cloud_and_office_cleanup clean_developer_tools \
    clean_user_gui_applications clean_virtualization_tools \
    clean_application_support_logs clean_orphaned_app_data \
    clean_orphaned_system_services clean_orphaned_container_stubs \
    show_user_launch_agent_hint_notice \
    clean_apple_silicon_caches clean_cached_device_firmware \
    clean_time_machine_failed_backups check_large_file_candidates \
    show_project_artifact_hint_notice; do
    eval "$fn() { return 0; }"
done
# Force every size check to hit the sizing budget.
get_cleanup_path_size_kb() { return 124; }
clean_user_essentials() {
    safe_clean "$HOME/Library/Caches/cache1374" "User app cache"
}
perform_cleanup
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Cleanup complete"* ]] || return 1
    [[ "$output" != *"Cleanup cancelled"* ]] || return 1
    local plain_output
    plain_output=$(printf '%s' "$output" | sed -E $'s/\033\\[[0-9;]*m//g')
    [[ "$plain_output" == *"Removed: Partially measured"* ]] || return 1
    [[ "$output" != *"size-check budget"* ]] || return 1
    [[ "$output" != *"System was already clean"* ]] || return 1
    [[ ! -e "$HOME/Library/Caches/cache1374" ]]
}

@test "dry-run summary shows loading while it writes the detailed list" {
    if ! /usr/bin/script -q /dev/null /usr/bin/true < /dev/null > /dev/null 2>&1; then
        skip "script cannot allocate a TTY in this environment"
    fi
    local raw="$HOME/summary-loading.raw"

    # shellcheck disable=SC2016  # inner bash expands these from its environment
    PROJECT_ROOT="$PROJECT_ROOT" HOME="$HOME" TERM=xterm-256color MOLE_DRY_RUN=1 MOLE_TEST_NO_AUTH=1 \
        /usr/bin/script -q -F "$raw" /bin/bash --noprofile --norc -c '
            set -euo pipefail
            source "$PROJECT_ROOT/bin/clean.sh"
            for fn in clean_user_essentials clean_finder_metadata clean_app_caches \
                clean_browsers run_cloud_and_office_cleanup clean_developer_tools \
                clean_user_gui_applications clean_virtualization_tools \
                clean_application_support_logs clean_orphaned_app_data \
                clean_orphaned_system_services clean_orphaned_container_stubs \
                show_user_launch_agent_hint_notice \
                clean_apple_silicon_caches clean_cached_device_firmware \
                clean_time_machine_failed_backups check_large_file_candidates \
                show_project_artifact_hint_notice; do
                eval "$fn() { return 0; }"
            done
            spinning=""
            start_section_spinner() { spinning="$1"; }
            stop_section_spinner() { spinning=""; }
            render_clean_preview_from_ledger() { echo "RENDER_WHILE:${spinning:-none}"; }
            print_summary_block() { echo "SUMMARY_WHILE:${spinning:-none}"; }
            perform_cleanup
        ' < /dev/null > /dev/null 2>&1 || true

    local content
    content=$(tr -d '\r' < "$raw")
    [[ "$content" == *"RENDER_WHILE:Preparing summary..."* ]] || { echo "$content"; return 1; }
    [[ "$content" == *"SUMMARY_WHILE:none"* ]] || { echo "$content"; return 1; }
}

@test "clean writes session end marker on early abort and signal without duplicating normal exit" {
    local log="$HOME/Library/Logs/mole/operations.log"
    rm -f "$log"

    # 1. Abort inside start_cleanup (preview file creation failure) after session start.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MOLE_DRY_RUN=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=true
prepare_clean_preview_file() { return 1; }
start_cleanup
EOF
    [ "$status" -ne 0 ] || { echo "$output"; return 1; }
    [ -f "$log" ] || { echo "missing operations.log"; return 1; }
    [ "$(grep -c 'session started' "$log")" -eq 1 ] || { cat "$log"; return 1; }
    [ "$(grep -c 'session ended' "$log")" -eq 1 ] || { cat "$log"; return 1; }

    # 2. Signal exit mid-cleanup also closes the session without duplicating normal exit.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
for fn in clean_user_essentials clean_finder_metadata clean_app_caches \
    clean_browsers run_cloud_and_office_cleanup clean_developer_tools \
    clean_user_gui_applications clean_virtualization_tools \
    clean_application_support_logs clean_orphaned_app_data \
    clean_orphaned_system_services clean_orphaned_container_stubs \
    show_user_launch_agent_hint_notice \
    clean_apple_silicon_caches clean_cached_device_firmware \
    clean_time_machine_failed_backups check_large_file_candidates \
    show_project_artifact_hint_notice; do
    eval "$fn() { return 0; }"
done
clean_user_essentials() { kill -TERM "$$"; }
start_cleanup
perform_cleanup
EOF
    [ "$status" -eq 143 ] || { echo "$output"; return 1; }
    [ "$(grep -c 'session started' "$log")" -eq 2 ] || { cat "$log"; return 1; }
    [ "$(grep -c 'session ended' "$log")" -eq 2 ] || { cat "$log"; return 1; }

    # 3. Normal completion logs exactly one session end marker (no duplicate in EXIT trap).
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
main --dry-run
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(grep -c 'session started' "$log")" -eq 3 ] || { cat "$log"; return 1; }
    [ "$(grep -c 'session ended' "$log")" -eq 3 ] || { cat "$log"; return 1; }

    # 4. --help exits before start_cleanup and leaves zero extra session markers.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
main --help
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(grep -c 'session started' "$log")" -eq 3 ] || { cat "$log"; return 1; }
    [ "$(grep -c 'session ended' "$log")" -eq 3 ] || { cat "$log"; return 1; }
}
