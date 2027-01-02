#!/usr/bin/env bats

load helpers/common
load helpers/uninstall

setup_file() {
    mole_test_setup_home uninstall-home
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

# Exercise the production sibling scan with real find permission failures.
assert_time_machine_volume_scan() {
    local status output
    run env HOME="$HOME/time-machine" PROJECT_ROOT="$PROJECT_ROOT" \
        SCAN_CASE="$1" EXPECTED_RC="$2" /bin/bash --noprofile --norc <<'EOF_TM'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
if [[ "$SCAN_CASE" == bounded ]]; then
    MO_TIMEOUT_BIN=""
    MO_TIMEOUT_PERL_BIN="$(command -v perl)"
    mkdir -p "$HOME/bin"
    cat > "$HOME/bin/stat" <<'STAT'
#!/bin/bash
if [[ "$1" == -f && "$2" == '%u:%d' ]]; then
    printf '0:42\n0:42\n'
else
    exec /usr/bin/stat "$@"
fi
STAT
    chmod +x "$HOME/bin/stat"
    export PATH="$HOME/bin:$PATH"
else
    run_with_timeout() { shift; "$@"; }
fi
pkg_receipt_nonstandard_app_paths() { :; }
mkdir -p "$HOME/Volumes/com.apple.TimeMachine.localsnapshots" "$HOME/Selected.app"
volumes="$HOME/Volumes"
snapshots="$volumes/com.apple.TimeMachine.localsnapshots"
# Restore the volumes root in its own chmod first: BSD chmod stats every
# operand up front, so a child listed beside a still-closed parent stays 000.
trap 'chmod 700 "$volumes" 2>/dev/null; chmod 700 "$snapshots" "$volumes/Ordinary" "$volumes/Share" 2>/dev/null || true' EXIT
# Simulate system ownership without creating root-owned fixtures or mounting disks.
stat() {
    if [[ "$1" == -f && "$2" == '%u:%d' ]]; then
        case "$SCAN_CASE" in
            mounted) printf '0:43\n0:42\n' ;;
            user-owned) printf '501:42\n0:42\n' ;;
            missing-metadata) return 1 ;;
            interrupted) return 130 ;;
            *) printf '0:42\n0:42\n' ;;
        esac
    elif [[ "$1" == -f && "$2" == '%d' ]]; then
        # Every fixture entry stands for a mounted disk, which reports its
        # own device, except the folder cases, which keep the real answer.
        case "$SCAN_CASE" in
            folder | folder-sibling) /usr/bin/stat "$@" ;;
            folder-unknown) return 1 ;;
            folder-interrupted) return 130 ;;
            *) printf '43\n42\n' ;;
        esac
    else
        /usr/bin/stat "$@"
    fi
}
# Mole calls BSD stat through STAT_BSD; point it at the fixture stub.
STAT_BSD=stat
case "$SCAN_CASE" in
    mounted) survivor="$snapshots/Survivor.app" ;;
    folder-sibling) survivor="$volumes/External/Applications/Survivor.app" ;;
    lookalike) survivor="$volumes/com.apple.TimeMachine.localsnapshots-copy/Survivor.app" ;;
    sibling) survivor="$volumes/External/Applications/Survivor.app" ;;
    # Sorts after the skipped share, so the scan must continue past it.
    stale-share-sibling) survivor="$volumes/Zeta/Applications/Survivor.app" ;;
    first-level) survivor="$volumes/Survivor.app" ;;
    *) survivor="" ;;
esac
if [[ -n "$survivor" ]]; then
    mkdir -p "$survivor/Contents"
    printf '%s\n' '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.snapshot</string></dict></plist>' > "$survivor/Contents/Info.plist"
fi
if [[ "$SCAN_CASE" != mounted ]]; then chmod 000 "$snapshots"; fi
if [[ "$SCAN_CASE" == ordinary ]]; then mkdir -p "$volumes/Ordinary"; chmod 000 "$volumes/Ordinary"; fi
case "$SCAN_CASE" in
    # Time Machine's leftover network-backup folder: searchable, not listable.
    folder | folder-sibling | folder-unknown | folder-interrupted)
        mkdir -p "$volumes/Ordinary"
        chmod 111 "$volumes/Ordinary"
        ;;
esac
case "$SCAN_CASE" in
    stale-share | stale-share-sibling | reachable-share | mount-timeout | mount-failed | mount-interrupted | probe-timeout | probe-interrupted)
        mkdir -p "$volumes/Share"
        chmod 000 "$volumes/Share"
        # The fixture cannot drop a live server, so only the system answers are
        # modeled: the mount table line and the errno of the mount point lstat.
        run_with_timeout() {
            shift
            if [[ "$1" == /sbin/mount ]]; then
                printf '//GUEST:@host/share on %s (smbfs, nodev, nosuid, nobrowse)\n' "$volumes/Share"
                case "$SCAN_CASE" in
                    mount-timeout) return 124 ;;
                    mount-failed) return 1 ;;
                    mount-interrupted) return 130 ;;
                esac
                return 0
            fi
            if [[ "$1" == /usr/bin/perl && "${!#}" == "$volumes/Share" ]]; then
                case "$SCAN_CASE" in
                    reachable-share) "$@"; return ;;
                    probe-timeout) return 124 ;;
                    probe-interrupted) return 130 ;;
                esac
                return 0
            fi
            "$@"
        }
        ;;
    unlistable-root)
        mkdir -p "$volumes/External/Applications/Survivor.app/Contents"
        printf '%s\n' '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.snapshot</string></dict></plist>' > "$volumes/External/Applications/Survivor.app/Contents/Info.plist"
        chmod 000 "$volumes"
        ;;
esac
_MOLE_UNINSTALL_LIVE_APP_ROOTS=()
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$volumes"
selected_apps=("0|$HOME/Selected.app|Selected|com.example.snapshot|0|Never")
rc=0
uninstall_live_bundle_has_other_install com.example.snapshot "$HOME/Selected.app" || rc=$?
printf 'SCAN_CASE=%s RC=%s\n' "$SCAN_CASE" "$rc"
[[ "$rc" -eq "$EXPECTED_RC" ]] || exit 1
if [[ "$EXPECTED_RC" -eq 0 ]]; then
    [[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 1 && "${_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[0]}" == "$survivor" ]] || exit 1
fi
EOF_TM
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # A fixture left at mode 000 breaks every later setup on runners whose rm
    # cannot remove it; local macOS can, so check the permissions directly.
    local locked
    locked=$(find "$HOME/time-machine" -perm 000 2> /dev/null || true)
    [[ -z "$locked" ]] || { echo "locked fixture left behind: $locked"; return 1; }
}


@test "find_app_files discovers user-level leftovers" {
    create_app_artifacts

    result="$(
        HOME="$HOME" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
find_app_files "com.example.TestApp" "TestApp"
EOF
    )"

    [[ "$result" == *"Application Support/TestApp"* ]] || return 1
    [[ "$result" == *"Caches/TestApp"* ]] || return 1
    [[ "$result" == *"Preferences/com.example.TestApp.plist"* ]] || return 1
    [[ "$result" == *"Preferences/TestApp.plist"* ]] || return 1
    [[ "$result" == *"Saved Application State/com.example.TestApp.savedState"* ]] || return 1
    [[ "$result" == *"Saved Application State/TestApp.savedState"* ]] || return 1
    [[ "$result" == *"Containers/com.example.TestApp"* ]] || return 1
    [[ "$result" == *"LaunchAgents/com.example.TestApp.plist"* ]] || return 1
    [[ "$result" == *".cache/testapp"* ]]
}

@test "find_app_files discovers recent-document shared file lists by bundle id" {
    mkdir -p "$HOME/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments"
    touch "$HOME/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments/com.rogueamoeba.soundsource.sfl2"
    touch "$HOME/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments/com.rogueamoeba.soundsource.sfl3"
    touch "$HOME/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments/com.rogueamoeba.soundsource.sfl4"
    touch "$HOME/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments/com.apple.systemsettings.sfl3"

    result="$(
        HOME="$HOME" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
find_app_files "com.rogueamoeba.soundsource" "SoundSource"
EOF
    )"

    [[ "$result" == *"com.rogueamoeba.soundsource.sfl2"* ]] || return 1
    [[ "$result" == *"com.rogueamoeba.soundsource.sfl3"* ]] || return 1
    [[ "$result" == *"com.rogueamoeba.soundsource.sfl4"* ]] || return 1
    [[ "$result" != *"com.apple.systemsettings.sfl3"* ]]
}

@test "find_app_files discovers nested XPC helper preferences from selected app" {
    app="$HOME/Applications/SoundSource.app"
    mkdir -p "$app/Contents/Frameworks/RemoteAU.framework/Versions/A/XPCServices/RemoteAUHost.xpc/Contents"
    mkdir -p "$app/Contents/Frameworks/Sparkle.framework/Versions/A/XPCServices/DownloaderService.xpc/Contents"
    mkdir -p "$app/Contents/Frameworks/Sparkle.framework/Versions/A/Resources/Autoupdate.app/Contents"
    mkdir -p "$HOME/Library/Caches/com.rogueamoeba.RemoteAUHost"
    mkdir -p "$HOME/Library/Caches/com.rogueamoeba.RemoteAUHost.shared"
    mkdir -p "$HOME/Library/HTTPStorages/org.sparkle-project.DownloaderService"
    mkdir -p "$HOME/Library/Preferences"
    cat > "$app/Contents/Frameworks/RemoteAU.framework/Versions/A/XPCServices/RemoteAUHost.xpc/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.rogueamoeba.RemoteAUHost</string>
</dict></plist>
PLIST
    cat > "$app/Contents/Frameworks/Sparkle.framework/Versions/A/XPCServices/DownloaderService.xpc/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>org.sparkle-project.DownloaderService</string>
</dict></plist>
PLIST
    cat > "$app/Contents/Frameworks/Sparkle.framework/Versions/A/Resources/Autoupdate.app/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>org.sparkle-project.Sparkle.Autoupdate</string>
</dict></plist>
PLIST
    touch "$HOME/Library/Preferences/com.rogueamoeba.RemoteAUHost.plist"
    touch "$HOME/Library/Preferences/org.sparkle-project.Sparkle.Autoupdate.plist"

    result="$(
        HOME="$HOME" APP="$app" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
find_app_files "com.rogueamoeba.soundsource" "SoundSource" "$APP"
EOF
    )"

    [[ "$result" == *"Library/Preferences/com.rogueamoeba.RemoteAUHost.plist"* ]] || return 1
    [[ "$result" == *"Library/Caches/com.rogueamoeba.RemoteAUHost"* ]] || return 1
    [[ "$result" != *"Library/Caches/com.rogueamoeba.RemoteAUHost.shared"* ]] || return 1
    [[ "$result" != *"org.sparkle-project.Sparkle.Autoupdate.plist"* ]] || return 1
    [[ "$result" != *"org.sparkle-project.DownloaderService"* ]]
}

@test "find_app_files discards an incomplete root but propagates cancellation" {
    local nested="$HOME/Library/Caches/examplevendor/ExampleProduct"
    mkdir -p "$nested"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" NESTED="$nested" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

run_with_timeout() {
    local _duration="$1"
    shift
    if [[ "${1:-}" == "find" ]]; then
        printf '%s\0' "$NESTED"
        return "${SCAN_RC:?}"
    fi
    "$@"
}

SCAN_RC=1
result=$(find_app_files "com.examplevendor.ExampleProduct" "ExampleProduct")
[[ "$result" != *"$NESTED"* ]] || exit 1

SCAN_RC=130
rc=0
result=$(find_app_files "com.examplevendor.ExampleProduct" "ExampleProduct") || rc=$?
[[ $rc -eq 130 ]] || exit 1
[[ "$result" != *"$NESTED"* ]]
EOF

    [ "$status" -eq 0 ]
}

@test "find_app_system_files discovers bundle-id-prefixed LaunchDaemons" {
    fakebin="$HOME/fakebin"
    mkdir -p "$fakebin"

    # The new dot-anchored alternation invokes find with two -name patterns:
    # "${bundle_id}.plist" and "${bundle_id}.*.plist". Match on either form.
    cat > "$fakebin/find" << 'SCRIPT'
#!/bin/sh
args="$*"

case "$args" in
  *"/Library/LaunchDaemons"*'-name com.west2online.ClashXPro.*.plist'*)
    printf '%s\0' "/Library/LaunchDaemons/com.west2online.ClashXPro.ProxyConfigHelper.plist"
    ;;
esac
SCRIPT
    chmod +x "$fakebin/find"

    run env HOME="$HOME" PATH="$fakebin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

result=$(find_app_system_files "com.west2online.ClashXPro" "ClashX Pro")
[[ "$result" == *"/Library/LaunchDaemons/com.west2online.ClashXPro.ProxyConfigHelper.plist"* ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "find_app_system_files reviews case variants of the exact launchd name (#2731)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

# Redirect the system roots, not the find predicates, to exercise real filename matching.
_mole_uninstall_materialize_find0() {
    local out="$1" base="$2"
    shift 2
    case "$base" in
        /Library/LaunchAgents|/Library/LaunchDaemons) /usr/bin/find "$HOME$base" "$@" > "$out" ;;
        *) : > "$out" ;;
    esac
}
agents="$HOME/Library/LaunchAgents"
daemons="$HOME/Library/LaunchDaemons"
mkdir -p "$agents" "$daemons"
touch "$daemons/netbird.plist" "$agents/NETBIRD.plist" "$daemons/com.vendor.NetBird.helper.plist" \
    "$daemons/com.apple.NetBird.plist" "$daemons/netbirdbackup.plist" "$daemons/helper.plist"
result=$(find_app_system_files io.netbird.client NetBird)
[[ "$result" == *"$daemons/netbird.plist"* ]] || exit 1
[[ "$result" == *"$agents/NETBIRD.plist"* ]] || exit 1
[[ "$result" == *"$daemons/com.vendor.NetBird.helper.plist"* ]] || exit 1
[[ "$result" != *"$daemons/com.apple.NetBird.plist"* ]] || exit 1
[[ "$result" != *"$daemons/netbirdbackup.plist"* ]] || exit 1
result=$(find_app_system_files com.example.tool hElPeR)
[[ "$result" != *"$daemons/helper.plist"* ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

# The previous "${bundle_id}*.plist" glob over-matched: bundle "com.foo"
# would harvest "com.foobar.plist" and "com.foobaz.plist" from unrelated
# vendors. The dot-anchored alternation only matches at the dot boundary.
@test "find_app_system_files does not over-match sibling-vendor LaunchDaemons" {
    # Use a real /Library/LaunchDaemons-like fixture by isolating PATH so the
    # function falls back to the system find binary, then assert only the
    # expected files are surfaced.
    fakebase="$HOME/fakebase"
    mkdir -p "$fakebase/Library/LaunchAgents" "$fakebase/Library/LaunchDaemons"
    : > "$fakebase/Library/LaunchDaemons/com.foo.plist"           # exact match - keep
    : > "$fakebase/Library/LaunchDaemons/com.foo.helper.plist"    # dotted - keep
    : > "$fakebase/Library/LaunchDaemons/com.foobar.plist"        # sibling - reject
    : > "$fakebase/Library/LaunchDaemons/com.foobaz.helper.plist" # sibling - reject

    # Verify the find pattern itself, since the production find is hard-coded
    # to /Library/* paths. This mirrors what app_protection.sh emits.
    run /bin/bash --noprofile --norc -c "
		cd '$fakebase/Library/LaunchDaemons'
		find . -maxdepth 1 \( -name 'com.foo.plist' -o -name 'com.foo.*.plist' \) | sort
	"
    [ "$status" -eq 0 ]
    [[ "$output" == *"com.foo.plist"* ]] || return 1
    [[ "$output" == *"com.foo.helper.plist"* ]] || return 1
    [[ "$output" != *"com.foobar.plist"* ]] || return 1
    [[ "$output" != *"com.foobaz.helper.plist"* ]]
}

@test "get_diagnostic_report_paths_for_app avoids executable prefix collisions" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

diag_dir="$HOME/Library/Logs/DiagnosticReports"
app_dir="$HOME/Applications/Foo.app"
mkdir -p "$diag_dir" "$app_dir/Contents"

cat > "$app_dir/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>Foo</string>
</dict>
</plist>
PLIST

touch "$diag_dir/Foo.crash"
touch "$diag_dir/Foo.diag"
touch "$diag_dir/Foo Helper.diag"
touch "$diag_dir/Foo_2026-01-01-120000_host.ips"
touch "$diag_dir/Foobar.crash"
touch "$diag_dir/Foobar.diag"
touch "$diag_dir/Foobar Helper.diag"
touch "$diag_dir/Foobar_2026-01-01-120001_host.ips"

basename() { printf 'basename\n' >> "$HOME/diag-basename.trace"; command basename "$@"; }
rm -f "$HOME/diag-basename.trace"
result=$(get_diagnostic_report_paths_for_app "$app_dir" "Foo" "$diag_dir")
# Report names come from parameter expansion, not one basename per file.
[[ ! -e "$HOME/diag-basename.trace" ]] || exit 1
[[ "$(printf '%s\n' "$result" | wc -l | tr -d ' ')" -eq 4 ]] || exit 1
[[ "$result" == *"Foo.crash"* ]] || exit 1
[[ "$result" == *"Foo.diag"* ]] || exit 1
[[ "$result" == *"Foo Helper.diag"* ]] || exit 1
[[ "$result" == *"Foo_2026-01-01-120000_host.ips"* ]] || exit 1
[[ "$result" != *"Foobar.crash"* ]] || exit 1
[[ "$result" != *"Foobar.diag"* ]] || exit 1
[[ "$result" != *"Foobar Helper.diag"* ]] || exit 1
[[ "$result" != *"Foobar_2026-01-01-120001_host.ips"* ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "calculate_total_size returns aggregate kilobytes" {
    mkdir -p "$HOME/sized"
    dd if=/dev/zero of="$HOME/sized/file1" bs=1024 count=1 > /dev/null 2>&1
    dd if=/dev/zero of="$HOME/sized/file2" bs=1024 count=2 > /dev/null 2>&1

    result="$(
        HOME="$HOME" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
files="$(printf '%s
%s
' "$HOME/sized/file1" "$HOME/sized/file2")"
calculate_total_size "$files"
EOF
    )"

    [ "$result" -ge 3 ]
}

@test "calculate_total_size does not double-count nested paths" {
    mkdir -p "$HOME/sized-parent/child"
    dd if=/dev/zero of="$HOME/sized-parent/child/payload" bs=1024 count=2 > /dev/null 2>&1

    result="$(
        HOME="$HOME" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
parent="$HOME/sized-parent"
child="$HOME/sized-parent/child"
parent_only=$(calculate_total_size "$parent")
with_child=$(calculate_total_size "$(printf '%s\n%s\n' "$parent" "$child")")
printf '%s|%s\n' "$parent_only" "$with_child"
EOF
    )"

    parent_only="${result%%|*}"
    with_child="${result##*|}"
    [ "$parent_only" -gt 0 ]
    [ "$with_child" -eq "$parent_only" ]
}

@test "preview rows include the per-path size" {
    dd if=/dev/zero of="$HOME/preview-size-file" bs=1024 count=1 > /dev/null 2>&1
    expected_size_kb="$(du -skP "$HOME/preview-size-file" | awk '{print $1}')"

    result="$(
        HOME="$HOME" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
line=$(_uninstall_measure_preview_path_line "$HOME/preview-size-file")
printf '%s' "${line#*$'\t'}"
EOF
    )"

    [[ "$result" == *"~/preview-size-file"* ]] || return 1
    # The size joins the path with a middot, never a spaced comma.
    [[ "$result" == *"· ${expected_size_kb}KB"* ]] || return 1
    [[ "$result" != *" , "* ]]
}

@test "preview row measurement propagates timed out and interrupted size probes" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
get_path_size_kb() { return "$SIZE_RC"; }
for SIZE_RC in 124 130; do
    rc=0
    _uninstall_measure_preview_path_line "$HOME/interrupted-preview" || rc=$?
    printf 'SIZE_RC=%s RC=%s\n' "$SIZE_RC" "$rc"
done
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"SIZE_RC=124 RC=124"* ]] || return 1
    [[ "$output" == *"SIZE_RC=130 RC=130"* ]]
}

@test "batch_uninstall_applications removes selected app data" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    HOME="$fixture_home" create_app_artifacts

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
# Homebrew is present but owns no cask; the real brew is never consulted.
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
sudo() { return 0; } # Mock sudo command

app_bundle="$HOME/Applications/TestApp.app"
mkdir -p "$app_bundle" # Ensure this is created in the temp HOME

related="$(find_app_files "com.example.TestApp" "TestApp")"
encoded_related=$(printf '%s' "$related" | base64 | tr -d '\n')

selected_apps=()
selected_apps+=("0|$app_bundle|TestApp|com.example.TestApp|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

mole_test_select_all_uninstall_data
printf 'd\n' | MOLE_TEST_MODE=1 batch_uninstall_applications

[[ ! -d "$app_bundle" ]] || exit 1
[[ ! -d "$HOME/Library/Application Support/TestApp" ]] || exit 1
[[ ! -d "$HOME/Library/Caches/TestApp" ]] || exit 1
[[ ! -f "$HOME/Library/Preferences/com.example.TestApp.plist" ]] || exit 1
[[ ! -f "$HOME/Library/LaunchAgents/com.example.TestApp.plist" ]] || exit 1
[[ $(wc -l < "$HOME/inventory.trace") -ge 2 ]] || exit 1
EOF

    [ "$status" -eq 0 ] || {
        printf 'exit status: %s\n%s\n' "$status" "$output"
        return 1
    }
}

@test "batch uninstall of Steam keeps the game library even with every data row selected" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    local steam="$fixture_home/Library/Application Support/Steam"
    mkdir -p "$fixture_home/Applications/Steam.app" "$steam/steamapps/common/Game"
    touch "$steam/steamapps/common/Game/game.bin"
    mkdir -p "$fixture_home/Library/Caches/com.valvesoftware.steam"
    # A second personal-data row keeps the D selector open after the fix.
    mkdir -p "$fixture_home/Library/Application Support/com.valvesoftware.steam"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
brew() { :; }
export MOLE_DELETE_MODE=trash
export MOLE_TEST_TRASH_DIR="$HOME/test-trash" MOLE_TEST_NO_AUTH=1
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

selected_apps=("0|$HOME/Applications/Steam.app|Steam|com.valvesoftware.steam|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0
mole_test_select_all_uninstall_data
printf 'd\n' | MOLE_TEST_MODE=1 batch_uninstall_applications

[[ ! -d "$HOME/Applications/Steam.app" ]] || { echo "app kept"; exit 1; }
[[ ! -d "$HOME/Library/Caches/com.valvesoftware.steam" ]] || { echo "cache kept"; exit 1; }
[[ ! -d "$HOME/Library/Application Support/com.valvesoftware.steam" ]] || { echo "selected data kept"; exit 1; }
[[ -f "$HOME/Library/Application Support/Steam/steamapps/common/Game/game.bin" ]] || { echo "library removed"; exit 1; }
EOF

    [ "$status" -eq 0 ] || {
        printf 'exit status: %s\n%s\n' "$status" "$output"
        return 1
    }
    [[ "$output" != *"Application Support/Steam"$'\n'* && "$output" != *"Application Support/Steam"$'\e'* ]] || {
        printf '%s\n' "$output"
        return 1
    }
}

# Homebrew zap stanzas name folders in the user's own folders: Audacity's
# rmdirs ~/Documents/Audacity4 and every Ableton Live cask trashes ~/Music/Ableton
# (136 casks in the 2026-11 catalog, none under Downloads yet). Mole never reads
# zap stanzas and always runs `brew uninstall --cask` without --zap, so neither
# Mole's list nor Homebrew may reach those folders, even with every data row
# selected and folders named after the app sitting in all six user roots.
@test "batch uninstall of a cask whose zap names user folders never lists or removes them" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/zap-user-folders.XXXXXX")
    mkdir -p "$fixture_home/Applications/Audacity.app" \
        "$fixture_home/Library/Application Support/audacity" \
        "$fixture_home/Library/Caches/Audacity" \
        "$fixture_home/Documents/Audacity4" "$fixture_home/Music/Ableton"
    touch "$fixture_home/Documents/Audacity4/project.aup3" "$fixture_home/Music/Ableton/set.als"
    local root
    for root in Documents Desktop Downloads Pictures Movies Music; do
        mkdir -p "$fixture_home/$root/Audacity" "$fixture_home/$root/org.audacityteam.audacity4"
        touch "$fixture_home/$root/Audacity/keep" "$fixture_home/$root/org.audacityteam.audacity4/keep"
    done

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
export MOLE_DELETE_MODE=trash
export MOLE_TEST_TRASH_DIR="$HOME/test-trash" MOLE_TEST_NO_AUTH=1
request_sudo_access() { return 0; }
ensure_sudo_session() { return 0; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
enter_alt_screen() { :; }
leave_alt_screen() { :; }
hide_cursor() { :; }
show_cursor() { :; }
remove_apps_from_dock() { :; }
force_kill_app() { return 0; }
pgrep() { return 1; }
pkill() { return 0; }
sudo() { return 0; }
run_with_timeout() { shift; "$@"; }
get_brew_cask_name() { echo "audacity"; return 0; }
is_brew_cask_installed() { return 1; }
brew() {
    echo "brew call: $*" >> "$HOME/brew_calls.log"
    rm -rf "$HOME/Applications/Audacity.app"
    return 0
}

selected_apps=("0|$HOME/Applications/Audacity.app|Audacity|org.audacityteam.audacity4|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0
mole_test_select_all_uninstall_data
printf 'd\n' | MOLE_TEST_MODE=1 batch_uninstall_applications

grep -qE -- "^brew call: uninstall --cask .*audacity$" "$HOME/brew_calls.log" || { echo "brew not used"; exit 1; }
! grep -q -- "--zap" "$HOME/brew_calls.log" || { echo "zap ran"; exit 1; }
[[ ! -d "$HOME/Library/Application Support/audacity" ]] || { echo "selected data kept"; exit 1; }
[[ ! -d "$HOME/Library/Caches/Audacity" ]] || { echo "cache kept"; exit 1; }
[[ -f "$HOME/Documents/Audacity4/project.aup3" ]] || { echo "zap rmdir target removed"; exit 1; }
[[ -f "$HOME/Music/Ableton/set.als" ]] || { echo "zap trash target removed"; exit 1; }
for root in Documents Desktop Downloads Pictures Movies Music; do
    [[ -f "$HOME/$root/Audacity/keep" ]] || { echo "$root name folder removed"; exit 1; }
    [[ -f "$HOME/$root/org.audacityteam.audacity4/keep" ]] || { echo "$root bundle folder removed"; exit 1; }
done
EOF

    [ "$status" -eq 0 ] || {
        printf 'exit status: %s\n%s\n' "$status" "$output"
        return 1
    }
    local root
    for root in Documents Desktop Downloads Pictures Movies Music; do
        [[ "$output" != *"$fixture_home/$root/"* && "$output" != *"~/$root/"* ]] || {
            printf 'listed a %s path\n%s\n' "$root" "$output"
            return 1
        }
    done
}

# --with-data (#1746) only changes the starting selection of the data review.
run_with_data_batch() {
    local mode="$1"
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/with-data-fixture.XXXXXX")
    mkdir -p "$fixture_home/Applications/Demo.app" \
        "$fixture_home/Library/Caches/com.example.demo" \
        "$fixture_home/Library/Application Support/Demo" \
        "$fixture_home/Library/Group Containers/group.com.example.demo"
    touch "$fixture_home/Library/Application Support/Demo/notes.db"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" WITH_DATA_MODE="$mode" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
brew() { :; }
export MOLE_DELETE_MODE=trash
export MOLE_TEST_TRASH_DIR="$HOME/test-trash" MOLE_TEST_NO_AUTH=1
request_sudo_access() { return 0; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
enter_alt_screen() { :; }
leave_alt_screen() { :; }
hide_cursor() { :; }
show_cursor() { :; }
remove_apps_from_dock() { :; }
drain_pending_input() { :; }
pgrep() { return 1; }
pkill() { return 0; }
sudo() { return 0; }
# The data list opens with the flag's selection; this user clears it.
paginated_multi_select() {
    [[ -n "${MOLE_PRESELECTED_INDICES:-}" ]] || return 9
    MOLE_SELECTION_RESULT=""
    return 0
}

selected_apps=("0|$HOME/Applications/Demo.app|Demo|com.example.demo|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0
MOLE_UNINSTALL_WITH_DATA=1
if [[ "$WITH_DATA_MODE" == enter ]]; then input=$'\n'; else input=$'d\n'; fi
printf '%s' "$input" | MOLE_TEST_MODE=1 batch_uninstall_applications

data="$HOME/Library/Application Support/Demo"
[[ ! -d "$HOME/Applications/Demo.app" ]] || { echo "app kept"; exit 1; }
[[ ! -d "$HOME/Library/Caches/com.example.demo" ]] || { echo "cache kept"; exit 1; }
[[ -d "$HOME/Library/Group Containers/group.com.example.demo" ]] || { echo "group container removed"; exit 1; }
if [[ "$WITH_DATA_MODE" == enter ]]; then
    [[ ! -e "$data" ]] || { echo "preselected data kept"; exit 1; }
else
    [[ -f "$data/notes.db" ]] || { echo "deselected data removed"; exit 1; }
fi
EOF
}

# Alfred 4.app writes to Application Support/Alfred, its CFBundleName (#2027).
run_numbered_app_batch() {
    local survivor="$1"
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/numbered-fixture.XXXXXX")
    local plist='<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>%s</string><key>CFBundleName</key><string>Alfred</string></dict></plist>'
    mkdir -p "$fixture_home/Applications/Alfred 4.app/Contents" \
        "$fixture_home/Library/Application Support/Alfred"
    # shellcheck disable=SC2059 # The fixture plist is the format string.
    printf "$plist" com.runningwithcrayons.Alfred > "$fixture_home/Applications/Alfred 4.app/Contents/Info.plist"
    touch "$fixture_home/Library/Application Support/Alfred/prefs.plist"
    if [[ "$survivor" == yes ]]; then
        # Another root and another bundle id, so only the batch family check sees it.
        mkdir -p "$fixture_home/OtherApps/Alfred 5.app/Contents"
        # shellcheck disable=SC2059 # The fixture plist is the format string.
        printf "$plist" com.runningwithcrayons.Alfred5 > "$fixture_home/OtherApps/Alfred 5.app/Contents/Info.plist"
    fi

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
_MOLE_UNINSTALL_LIVE_APP_ROOTS+=("$HOME/OtherApps")
brew() { :; }
export MOLE_DELETE_MODE=trash
export MOLE_TEST_TRASH_DIR="$HOME/test-trash" MOLE_TEST_NO_AUTH=1
request_sudo_access() { return 0; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
enter_alt_screen() { :; }
leave_alt_screen() { :; }
hide_cursor() { :; }
show_cursor() { :; }
remove_apps_from_dock() { :; }
drain_pending_input() { :; }
pgrep() { return 1; }
pkill() { return 0; }
sudo() { return 0; }

selected_apps=("0|$HOME/Applications/Alfred 4.app|Alfred 4|com.runningwithcrayons.Alfred|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0
MOLE_UNINSTALL_WITH_DATA=1
printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications
[[ ! -d "$HOME/Applications/Alfred 4.app" ]] || { echo "app kept"; exit 1; }
if [[ -e "$HOME/Library/Application Support/Alfred" ]]; then echo "ALFRED_DATA=kept"; else echo "ALFRED_DATA=removed"; fi
EOF
}

@test "uninstall of a numbered app offers its CFBundleName data folder (#2027)" {
    run_numbered_app_batch no
    [ "$status" -eq 0 ] || { printf 'exit status: %s\n%s\n' "$status" "$output"; return 1; }
    [[ "$output" == *"ALFRED_DATA=removed"* ]] || { printf '%s\n' "$output"; return 1; }
}

@test "uninstall of a numbered app keeps the data folder a differently identified build still uses (#2027)" {
    run_numbered_app_batch yes
    [ "$status" -eq 0 ] || { printf 'exit status: %s\n%s\n' "$status" "$output"; return 1; }
    [[ "$output" == *"ALFRED_DATA=kept"* ]] || { printf '%s\n' "$output"; return 1; }
}

@test "uninstall --with-data preselects personal data and Enter removes it" {
    run_with_data_batch enter
    [ "$status" -eq 0 ] || {
        printf 'exit status: %s\n%s\n' "$status" "$output"
        return 1
    }
    local plain
    plain=$(printf '%s' "$output" | sed $'s/\033\\[[0-9;]*m//g')
    [[ "$plain" == *"Personal data to remove, press D to choose:"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$output" == *", including personal data"* ]] || { printf '%s\n' "$output"; return 1; }
    # The App Group container is never preselected; it stays in the kept list.
    [[ "$output" == *"Personal data kept:"*"Group Containers/group.com.example.demo"* ]] || {
        printf '%s\n' "$output"
        return 1
    }
}

@test "uninstall --with-data keeps data the user deselects in the D list" {
    run_with_data_batch deselect
    [ "$status" -eq 0 ] || {
        printf 'exit status: %s\n%s\n' "$status" "$output"
        return 1
    }
    # The first preview offered the data; the confirmed one no longer does.
    local plain
    plain=$(printf '%s' "$output" | sed $'s/\033\\[[0-9;]*m//g')
    local confirmed="${plain##*Files to be removed:}"
    [[ "$plain" == *"Personal data to remove, press D to choose:"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$confirmed" != *"Personal data to remove"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$confirmed" != *"including personal data"* ]] || { printf '%s\n' "$output"; return 1; }
    [[ "$confirmed" == *"Personal data kept, press D to choose:"*"Application Support/Demo"* ]] || {
        printf '%s\n' "$output"
        return 1
    }
}

@test "batch uninstall routes a root-owned app through unprivileged Trash when its parent is writable (#1331)" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    mkdir -p "$fixture_home/Applications/RootOwned.app"
    local trace="$fixture_home/root-owned-trash.log"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
# Homebrew is present but owns no cask; the real brew is never consulted.
brew() { :; }
export MOLE_DELETE_MODE=trash

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
get_file_owner() { echo root; }
pgrep() { return 1; }
find_app_files() { return 0; }
find_app_system_files() { return 0; }
ensure_sudo_session() { echo "UNEXPECTED_SUDO"; return 1; }
stop_launch_services() { :; }
unregister_app_bundle() { :; }
remove_login_item() { :; }
force_kill_app() { return 0; }
mole_delete() {
	printf 'DELETE:%s:%s\n' "$1" "${2:-false}" >> "$HOME/root-owned-trash.log"
	return 0
}

selected_apps=("0|$HOME/Applications/RootOwned.app|RootOwned|com.example.RootOwned|0|Never")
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
    [[ "$(grep -c "^DELETE:$fixture_home/Applications/RootOwned.app:false$" "$trace" 2> /dev/null || true)" -eq 1 ]] || return 1
    [[ "$output" != *"UNEXPECTED_SUDO"* ]] || return 1
    [[ "$output" != *"cannot be removed safely by Mole"* ]]
}

@test "batch uninstall continues when best-effort teardown steps time out" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    mkdir -p "$fixture_home/Applications/SlowTeardown.app"
    local trace="$fixture_home/slow-teardown.log"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
brew() { :; }

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
pgrep() { return 1; }
find_app_files() { return 0; }
find_app_system_files() { return 0; }
ensure_sudo_session() { echo "UNEXPECTED_SUDO"; return 1; }
# osascript waiting on the System Events automation prompt, a slow lsregister,
# and a hung launchctl all surface here as the timeout status.
stop_launch_services() { return 124; }
unregister_app_bundle() { return 124; }
remove_login_item() { return 124; }
bootout_login_item_helpers() { return 124; }
force_kill_app() { return 0; }
mole_delete() {
	printf 'DELETE:%s\n' "$1" >> "$HOME/slow-teardown.log"
	return 0
}

selected_apps=("0|$HOME/Applications/SlowTeardown.app|SlowTeardown|com.example.SlowTeardown|0|Never")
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
    [[ "$(grep -c "^DELETE:$fixture_home/Applications/SlowTeardown.app$" "$trace" 2> /dev/null || true)" -eq 1 ]] || return 1
    [[ "$output" != *"UNEXPECTED_SUDO"* ]]
}

@test "batch uninstall narrows the plan when the same-bundle scan cannot run (#1624)" {
    mkdir -p "$HOME/Applications/Managed.app" "$HOME/Library/Preferences"
    local pref="$HOME/Library/Preferences/com.example.Managed.plist"
    printf 'pref' > "$pref"
    local trace="$HOME/managed-deletes.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
brew() { :; }

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
pgrep() { return 1; }
find_app_files() { printf '%s\n' "$HOME/Library/Preferences/com.example.Managed.plist"; }
find_app_system_files() { return 0; }
ensure_sudo_session() { return 1; }
# A managed Mac where receipts or an app root cannot be read at all.
uninstall_live_bundle_has_other_install() {
	_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
	_MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
	return 2
}
stop_launch_services() { :; }
unregister_app_bundle() { :; }
remove_login_item() { echo "UNEXPECTED_LOGIN_ITEM"; }
force_kill_app() { echo "UNEXPECTED_KILL"; return 0; }
mole_delete() {
	printf 'DELETE:%s\n' "$1" >> "$HOME/managed-deletes.log"
	return 0
}

selected_apps=("0|$HOME/Applications/Managed.app|Managed|com.example.Managed|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications 2>&1
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Shared leftovers kept (other copies unchecked)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_"* ]] || return 1
    [[ "$(grep -c "^DELETE:$HOME/Applications/Managed.app$" "$trace" 2> /dev/null || true)" -eq 1 ]] || return 1
    [[ "$(grep -c "Preferences" "$trace" 2> /dev/null || true)" -eq 0 ]]
}

@test "same-bundle scan names the first unreadable path and keeps the generic wording when none is known (#1735)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
root="$HOME/vols-1735"
rm -rf "$root"; mkdir -p "$root/Readable/Good.app" "$root/Backups of mole-test"
chmod 000 "$root/Backups of mole-test"
out="$HOME/scan-1735.out"
_MOLE_UNINSTALL_SCAN_UNREADABLE=""
rc=0
_uninstall_materialize_complete_find0 "$out" "$((SECONDS + 30))" "$root" -mindepth 1 -maxdepth 2 -iname '*.app' || rc=$?
chmod 755 "$root/Backups of mole-test"
echo "RC=$rc"
echo "UNREADABLE=${_MOLE_UNINSTALL_SCAN_UNREADABLE}"
tr '\0' '\n' < "$out"
# A fully readable tree leaves it empty.
rm -rf "$root/Backups of mole-test"
_MOLE_UNINSTALL_SCAN_UNREADABLE=""
rc=0
_uninstall_materialize_complete_find0 "$out" "$((SECONDS + 30))" "$root" -mindepth 1 -maxdepth 2 -iname '*.app' || rc=$?
echo "CLEAN_RC=$rc CLEAN_UNREADABLE=[${_MOLE_UNINSTALL_SCAN_UNREADABLE}]"
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"RC=$MOLE_UNINSTALL_SCAN_PARTIAL"* || "$output" == *"RC=3"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"UNREADABLE=$HOME/vols-1735/Backups of mole-test"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Good.app"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"CLEAN_RC=0 CLEAN_UNREADABLE=[]"* ]] || { echo "$output"; return 1; }
}

@test "same-bundle scan names the unreadable path verbatim with GNU find first in PATH" {
	local stub_bin="$HOME/gnu-find-1735"
	mkdir -p "$stub_bin"
	# GNU findutils quotes the path in its errors, which the BSD-format parser
	# would carry into the preview as part of the name.
	cat > "$stub_bin/find" << 'STUB'
#!/bin/bash
printf "find: \xe2\x80\x98%s/Backups of mole-test\xe2\x80\x99: Permission denied\n" "$1" >&2
exit 1
STUB
	chmod +x "$stub_bin/find"
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$stub_bin:$PATH" /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
root="$HOME/vols-gnu-1735"
rm -rf "$root"; mkdir -p "$root/Readable/Good.app" "$root/Backups of mole-test"
chmod 000 "$root/Backups of mole-test"
_MOLE_UNINSTALL_SCAN_UNREADABLE=""
rc=0
_uninstall_materialize_complete_find0 "$HOME/scan-gnu-1735.out" "$((SECONDS + 30))" "$root" -mindepth 1 -maxdepth 2 -iname '*.app' || rc=$?
chmod 755 "$root/Backups of mole-test"
echo "UNREADABLE=[${_MOLE_UNINSTALL_SCAN_UNREADABLE}]"
tr '\0' '\n' < "$HOME/scan-gnu-1735.out"
EOF
	rm -rf "$stub_bin"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"UNREADABLE=[$HOME/vols-gnu-1735/Backups of mole-test]"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Good.app"* ]] || { echo "$output"; return 1; }
}

@test "batch uninstall shows a partial same-bundle scan in the preview, not on the scan spinner" {
    mkdir -p "$HOME/Applications/Managed.app" "$HOME/Library/Preferences"
    local pref="$HOME/Library/Preferences/com.example.Managed.plist"
    printf 'pref' > "$pref"
    local trace="$HOME/managed-deletes.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
brew() { :; }

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
pgrep() { return 1; }
find_app_files() { printf '%s\n' "$HOME/Library/Preferences/com.example.Managed.plist"; }
find_app_system_files() { return 0; }
ensure_sudo_session() { return 1; }
# TCC hides one directory from the same-bundle scan, as on macOS 26.
uninstall_live_bundle_has_other_install() {
	_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
	_MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
	return "$MOLE_UNINSTALL_SCAN_PARTIAL"
}
stop_launch_services() { :; }
unregister_app_bundle() { :; }
remove_login_item() { echo "UNEXPECTED_LOGIN_ITEM"; }
force_kill_app() { echo "UNEXPECTED_KILL"; return 0; }
mole_delete() {
	printf 'DELETE:%s\n' "$1" >> "$HOME/managed-deletes.log"
	return 0
}

selected_apps=("0|$HOME/Applications/Managed.app|Managed|com.example.Managed|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications 2>&1
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    # The note belongs to this app's preview block. Printed during the scan,
    # it landed on the scan spinner line, before the preview header.
    local header_line app_line note_line
    header_line=$(printf '%s\n' "$output" | grep -n 'Files to be removed' | head -1 | cut -d: -f1)
    app_line=$(printf '%s\n' "$output" | grep -n ' Managed .*0B' | head -1 | cut -d: -f1)
    note_line=$(printf '%s\n' "$output" | grep -n 'Shared leftovers kept (some paths unreadable)' | head -1 | cut -d: -f1)
    [[ -n "$header_line" && -n "$app_line" && -n "$note_line" ]] || { echo "$output"; return 1; }
    [[ $app_line -gt $header_line && $note_line -eq $((app_line + 1)) ]] || { echo "$output"; return 1; }
    [[ "$output" != *"UNEXPECTED_"* ]] || return 1
    [[ "$(grep -c "^DELETE:$HOME/Applications/Managed.app$" "$trace" 2> /dev/null || true)" -eq 1 ]] || return 1
    [[ "$(grep -c "Preferences" "$trace" 2> /dev/null || true)" -eq 0 ]]
}

@test "batch uninstall names the unreadable path of a partial same-bundle scan in the preview (#1735)" {
    mkdir -p "$HOME/Applications/Managed.app" "$HOME/Library/Preferences"
    local pref="$HOME/Library/Preferences/com.example.Managed.plist"
    printf 'pref' > "$pref"
    local trace="$HOME/managed-deletes.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
brew() { :; }

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
pgrep() { return 1; }
find_app_files() { printf '%s\n' "$HOME/Library/Preferences/com.example.Managed.plist"; }
find_app_system_files() { return 0; }
ensure_sudo_session() { return 1; }
# TCC hides one directory from the same-bundle scan, as on macOS 26.
uninstall_live_bundle_has_other_install() {
	_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
	_MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
	_MOLE_UNINSTALL_SCAN_UNREADABLE='/Volumes/Backups of mole-test\new'
	return "$MOLE_UNINSTALL_SCAN_PARTIAL"
}
stop_launch_services() { :; }
unregister_app_bundle() { :; }
remove_login_item() { echo "UNEXPECTED_LOGIN_ITEM"; }
force_kill_app() { echo "UNEXPECTED_KILL"; return 0; }
mole_delete() {
	printf 'DELETE:%s\n' "$1" >> "$HOME/managed-deletes.log"
	return 0
}

selected_apps=("0|$HOME/Applications/Managed.app|Managed|com.example.Managed|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications 2>&1
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    # The note belongs to this app's preview block. Printed during the scan,
    # it landed on the scan spinner line, before the preview header.
    local header_line app_line note_line
    header_line=$(printf '%s\n' "$output" | grep -n 'Files to be removed' | head -1 | cut -d: -f1)
    app_line=$(printf '%s\n' "$output" | grep -n ' Managed .*0B' | head -1 | cut -d: -f1)
    note_line=$(printf '%s\n' "$output" | grep -nF 'Shared leftovers kept (cannot read /Volumes/Backups of mole-test\new)' | head -1 | cut -d: -f1)
    [[ -n "$header_line" && -n "$app_line" && -n "$note_line" ]] || { echo "$output"; return 1; }
    [[ $app_line -gt $header_line && $note_line -eq $((app_line + 1)) ]] || { echo "$output"; return 1; }
    [[ "$output" != *"UNEXPECTED_"* ]] || return 1
    [[ "$(grep -c "^DELETE:$HOME/Applications/Managed.app$" "$trace" 2> /dev/null || true)" -eq 1 ]] || return 1
    [[ "$(grep -c "Preferences" "$trace" 2> /dev/null || true)" -eq 0 ]]
}

@test "batch uninstall still stops on a signal during teardown before deleting" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    mkdir -p "$fixture_home/Applications/SignalTeardown.app"
    local trace="$fixture_home/signal-teardown.log"

    local step
    for step in stop_launch_services remove_login_item; do
        rm -f "$trace" "$fixture_home/inventory.trace"
        run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" SIGNAL_STEP="$step" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
brew() { :; }

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
pgrep() { return 1; }
find_app_files() { return 0; }
find_app_system_files() { return 0; }
ensure_sudo_session() { return 1; }
stop_launch_services() { :; }
unregister_app_bundle() { :; }
remove_login_item() { :; }
eval "${SIGNAL_STEP}() { return 130; }"
force_kill_app() { return 0; }
mole_delete() {
	printf 'DELETE:%s\n' "$1" >> "$HOME/signal-teardown.log"
	return 0
}

selected_apps=("0|$HOME/Applications/SignalTeardown.app|SignalTeardown|com.example.SignalTeardown|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

batch_rc=0
printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > /dev/null 2>&1 || batch_rc=$?
echo "BATCH_RC=$batch_rc"
EOF

        [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

        [ "$status" -eq 0 ] || {
            echo "$step: $output"
            return 1
        }
        [[ "$output" == *"BATCH_RC=130"* ]] || {
            echo "$step: $output"
            return 1
        }
        [[ ! -e "$trace" ]] || return 1
    done
}

@test "stop_launch_services propagates an unload timeout after one scan" {
    mkdir -p "$HOME/Library/LaunchAgents"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
_uninstall_unload_launch_plists() {
	printf 'ROOT:%s:%s\n' "$1" "${4:-}" >> "$HOME/unload-roots.log"
	return 124
}

rc=0
stop_launch_services "com.example.SlowAgent" false "$HOME/Applications/SlowAgent.app" || rc=$?
echo "RC=$rc"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=124"* ]] || return 1
    [[ "$(grep -c '^ROOT:' "$HOME/unload-roots.log" 2> /dev/null || true)" -eq 1 ]]
}

@test "batch uninstall names the app and step when a removal times out" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    mkdir -p "$fixture_home/Applications/SlowDelete.app"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
brew() { :; }

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
pgrep() { return 1; }
find_app_files() { return 0; }
find_app_system_files() { return 0; }
ensure_sudo_session() { return 1; }
stop_launch_services() { :; }
unregister_app_bundle() { :; }
remove_login_item() { :; }
force_kill_app() { return 0; }
mole_delete() { return 124; }

selected_apps=("0|$HOME/Applications/SlowDelete.app|SlowDelete|com.example.SlowDelete|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

batch_rc=0
printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications 2>&1 || batch_rc=$?
echo "BATCH_RC=$batch_rc"
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"BATCH_RC=1"* ]] || return 1
    [[ "$output" == *"Uninstall stopped at SlowDelete: app removal timed out"* ]]
}

@test "batch uninstall rejects privileged permanent removal below a mutable parent before side effects (#1299)" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    mkdir -p "$fixture_home/Applications/RootOwned.app"
    mkdir -p "$fixture_home/Library/Application Support/RootOwned"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
# Homebrew is present but owns no cask; the real brew is never consulted.
brew() { :; }
export MOLE_DELETE_MODE=permanent

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
get_file_owner() { echo root; }
_mole_privileged_path_has_mutable_ancestor() { return 0; }
pgrep() { return 1; }
find_app_files() { printf 'DISCOVERY\n' >> "$HOME/mutable-parent-side-effects.log"; return 1; }
ensure_sudo_session() { echo "UNEXPECTED_SUDO"; return 1; }
stop_launch_services() { echo "UNEXPECTED_LAUNCH_TEARDOWN"; return 1; }
unregister_app_bundle() { echo "UNEXPECTED_UNREGISTER"; return 1; }
remove_login_item() { echo "UNEXPECTED_LOGIN_ITEM"; return 1; }
force_kill_app() { echo "UNEXPECTED_KILL"; return 1; }
mole_delete() { echo "UNEXPECTED_DELETE"; return 1; }

selected_apps=("0|$HOME/Applications/RootOwned.app|RootOwned|com.example.RootOwned|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

rc=0
MOLE_TEST_MODE=1 batch_uninstall_applications || rc=$?
[[ $rc -eq 1 ]] || { echo "WRONG_RC:$rc"; exit 1; }
[[ -d "$HOME/Applications/RootOwned.app" ]] || { echo "WRONG: bundle removed"; exit 1; }
[[ -d "$HOME/Library/Application Support/RootOwned" ]] || { echo "WRONG: app data removed"; exit 1; }
[[ ! -e "$HOME/mutable-parent-side-effects.log" ]] || { echo "WRONG: discovery ran"; exit 1; }
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"cannot be removed safely by Mole from this location"* ]] || return 1
    [[ "$output" == *"Move it to Trash in Finder"* ]] || return 1
    [[ "$output" == *"protected containers and app data untouched"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_"* ]]
}

@test "a foreign Caskroom-like symlink never selects a Homebrew cask (#1299)" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    local fake_target="$fixture_home/foreign/Caskroom/real-cask/1.0/Fake.app"
    mkdir -p "$fixture_home/Applications" "$fake_target"
    ln -s "$fake_target" "$fixture_home/Applications/Fake.app"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
get_brew_cask_name() { return 1; }
get_file_owner() { echo root; }
_mole_privileged_path_has_mutable_ancestor() { return 0; }
pgrep() { return 1; }
find_app_files() { printf 'DISCOVERY\n' >> "$HOME/foreign-cask-side-effects.log"; return 1; }
brew_uninstall_cask() { echo "UNEXPECTED_BREW:$*"; return 0; }
mole_delete() { echo "UNEXPECTED_DELETE:$*"; return 0; }

selected_apps=("0|$HOME/Applications/Fake.app|Fake|com.example.Fake|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

rc=0
MOLE_TEST_MODE=1 batch_uninstall_applications || rc=$?
[[ $rc -eq 1 ]] || { echo "WRONG_RC:$rc"; exit 1; }
[[ -L "$HOME/Applications/Fake.app" ]] || { echo "WRONG: symlink removed"; exit 1; }
[[ ! -e "$HOME/foreign-cask-side-effects.log" ]] || { echo "WRONG: discovery ran"; exit 1; }
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"cannot be removed safely by Mole from this location"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_"* ]]
}

@test "uninstall_bundle_id_has_surviving_sibling detects unselected same-bundle install" {
    mkdir -p "$HOME/Applications/Shared.app" "$HOME/Applications/Shared-beta.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

apps_data=(
	"0|$HOME/Applications/Shared.app|Shared|com.example.Shared|0|Never|0"
	"0|$HOME/Applications/Shared-beta.app|Shared-beta|com.example.Shared|0|Never|0"
)

# Only the beta variant is selected; the stable install survives.
selected_apps=("0|$HOME/Applications/Shared-beta.app|Shared-beta|com.example.Shared|0|Never")
uninstall_bundle_id_has_surviving_sibling "com.example.Shared" "$HOME/Applications/Shared-beta.app" || {
	echo "WRONG: surviving sibling not detected"
	exit 1
}

# Both variants selected: no survivor, bundle-id cleanup is safe.
selected_apps=(
	"0|$HOME/Applications/Shared.app|Shared|com.example.Shared|0|Never"
	"0|$HOME/Applications/Shared-beta.app|Shared-beta|com.example.Shared|0|Never"
)
if uninstall_bundle_id_has_surviving_sibling "com.example.Shared" "$HOME/Applications/Shared-beta.app"; then
	echo "WRONG: sibling reported although both installs are selected"
	exit 1
fi

# Unknown bundle id never reports a sibling.
if uninstall_bundle_id_has_surviving_sibling "unknown" "$HOME/Applications/Shared-beta.app"; then
	echo "WRONG: unknown bundle id reported a sibling"
	exit 1
fi
EOF

    [ "$status" -eq 0 ]
}

@test "uninstall_bundle_id_has_surviving_sibling compares bundle ids case-insensitively" {
    mkdir -p "$HOME/Applications/Shared.app" "$HOME/Applications/Shared-beta.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

# The survivor's id differs from the selected app's only in case. On a default
# APFS volume both apps read and write the SAME ~/Library/Preferences plist, so
# a literal comparison here would let the zap wipe the survivor's settings.
apps_data=(
	"0|$HOME/Applications/Shared.app|Shared|com.Example.Shared|0|Never|0"
	"0|$HOME/Applications/Shared-beta.app|Shared-beta|com.example.shared|0|Never|0"
)
selected_apps=("0|$HOME/Applications/Shared-beta.app|Shared-beta|com.example.shared|0|Never")

uninstall_bundle_id_has_surviving_sibling "com.example.shared" "$HOME/Applications/Shared-beta.app" || {
	echo "WRONG: case-differing survivor was not detected"
	exit 1
}

names=$(uninstall_surviving_sibling_names "com.example.shared" "$HOME/Applications/Shared-beta.app")
case "$names" in
*shared*) ;;
*)
	echo "WRONG: case-differing survivor contributed no protected names"
	exit 1
	;;
esac

# A genuinely different id must still not register as a sibling.
if uninstall_bundle_id_has_surviving_sibling "com.example.other" "$HOME/Applications/Shared-beta.app"; then
	echo "WRONG: unrelated bundle id reported a sibling"
	exit 1
fi
EOF

    [ "$status" -eq 0 ]
}

@test "live same-bundle scan finds a sibling that appeared after preview" {
    local app_root="$HOME/live-apps"
    mkdir -p "$app_root/Selected.app/Contents" \
        "$app_root/Setapp/NewSibling.app/Contents"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APP_ROOT="$app_root" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
pkg_receipt_nonstandard_app_paths() { :; }

printf '%s\n' \
    '<?xml version="1.0" encoding="UTF-8"?>' \
    '<plist version="1.0"><dict>' \
    '<key>CFBundleIdentifier</key><string>com.example.live-shared</string>' \
    '</dict></plist>' \
    > "$APP_ROOT/Selected.app/Contents/Info.plist"
cp "$APP_ROOT/Selected.app/Contents/Info.plist" \
    "$APP_ROOT/Setapp/NewSibling.app/Contents/Info.plist"
selected_apps=("0|$APP_ROOT/Selected.app|Selected|com.example.live-shared|0|Never")
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$APP_ROOT")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
uninstall_live_bundle_has_other_install \
    "com.example.live-shared" "$APP_ROOT/Selected.app"
first_fingerprint="$_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT"
[[ -n "$first_fingerprint" && ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 1 ]] || exit 1

mkdir -p "$APP_ROOT/Utilities/AnotherSibling.app/Contents"
cp "$APP_ROOT/Selected.app/Contents/Info.plist" \
    "$APP_ROOT/Utilities/AnotherSibling.app/Contents/Info.plist"
uninstall_live_bundle_has_other_install \
    "com.example.live-shared" "$APP_ROOT/Selected.app"
[[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 2 ]] || exit 1
[[ "$first_fingerprint" != "$_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT" ]] || exit 1

mkdir -p "$HOME/external/LinkedSibling.app/Contents"
cp "$APP_ROOT/Selected.app/Contents/Info.plist" \
    "$HOME/external/LinkedSibling.app/Contents/Info.plist"
ln -s "$HOME/external/LinkedSibling.app" "$APP_ROOT/LinkedSibling.app"
uninstall_live_bundle_has_other_install \
    "com.example.live-shared" "$APP_ROOT/Selected.app"
[[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 3 ]]
EOF

    [ "$status" -eq 0 ]
}

@test "live same-bundle guard finds mixed-case siblings but ignores nested and unrelated bundles" {
    local app_root="$HOME/live-mixed-case-apps"
    mkdir -p "$app_root/Selected.app/Contents" \
        "$app_root/Unrelated.App/Contents"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APP_ROOT="$app_root" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
pkg_receipt_nonstandard_app_paths() { :; }

write_bundle_id() {
    local path="$1"
    local bundle_id="$2"
    mkdir -p "$path/Contents"
    printf '%s\n' \
        '<?xml version="1.0" encoding="UTF-8"?>' \
        '<plist version="1.0"><dict>' \
        "<key>CFBundleIdentifier</key><string>$bundle_id</string>" \
        '</dict></plist>' \
        > "$path/Contents/Info.plist"
}

write_bundle_id "$APP_ROOT/Selected.app" "com.example.live-mixed"
write_bundle_id "$APP_ROOT/Unrelated.App" "com.example.unrelated"
selected_apps=("0|$APP_ROOT/Selected.app|Selected|com.example.live-mixed|0|Never")
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$APP_ROOT")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"

# A case-variant app with another id must not block the selected app.
if uninstall_live_bundle_has_other_install \
    "com.example.live-mixed" "$APP_ROOT/Selected.app"; then
    echo "WRONG: unrelated app reported as a sibling"
    exit 1
fi
[[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 0 ]] || exit 1

# A nested helper belongs to Container.APP and is not another installation.
write_bundle_id "$APP_ROOT/Container.APP/Nested.app" "com.example.live-mixed"
if uninstall_live_bundle_has_other_install \
    "com.example.live-mixed" "$APP_ROOT/Selected.app"; then
    echo "WRONG: nested app reported as a sibling"
    exit 1
fi
[[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 0 ]] || exit 1

# A top-level surviving .APP with the same id must trip the destructive guard.
write_bundle_id "$APP_ROOT/Survivor.APP" "com.example.live-mixed"
uninstall_live_bundle_has_other_install \
    "com.example.live-mixed" "$APP_ROOT/Selected.app"
[[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 1 ]] || exit 1
[[ "${_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[0]}" == "$APP_ROOT/Survivor.APP" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "live same-bundle scan accepts dot-app text in a volume ancestor" {
    local app_root="$HOME/Backup.app-data/Applications"
    mkdir -p "$app_root/Survivor.app/Contents" "$HOME/Selected.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APP_ROOT="$app_root" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
pkg_receipt_nonstandard_app_paths() { :; }

printf '%s\n' \
    '<?xml version="1.0" encoding="UTF-8"?>' \
    '<plist version="1.0"><dict>' \
    '<key>CFBundleIdentifier</key><string>com.example.volume-shared</string>' \
    '</dict></plist>' \
    > "$APP_ROOT/Survivor.app/Contents/Info.plist"
selected_apps=("0|$HOME/Selected.app|Selected|com.example.volume-shared|0|Never")
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$APP_ROOT")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
uninstall_live_bundle_has_other_install \
    "com.example.volume-shared" "$HOME/Selected.app"
[[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 1 ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "live same-bundle scan finds an app at a mounted volume root" {
    local volumes_root="$HOME/Volumes"
    local survivor="$volumes_root/Example/Survivor.app"
    mkdir -p "$survivor/Contents" "$HOME/Selected.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        VOLUMES_ROOT="$volumes_root" SURVIVOR="$survivor" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
pkg_receipt_nonstandard_app_paths() { :; }

printf '%s\n' \
    '<?xml version="1.0" encoding="UTF-8"?>' \
    '<plist version="1.0"><dict>' \
    '<key>CFBundleIdentifier</key><string>com.example.volume-root</string>' \
    '</dict></plist>' \
    > "$SURVIVOR/Contents/Info.plist"
selected_apps=("0|$HOME/Selected.app|Selected|com.example.volume-root|0|Never")
_MOLE_UNINSTALL_LIVE_APP_ROOTS=()
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$VOLUMES_ROOT"
live_rc=0
uninstall_live_bundle_has_other_install \
    "com.example.volume-root" "$HOME/Selected.app" || live_rc=$?
printf 'LIVE_RC=%s PATHS=%s\n' "$live_rc" "${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]}"
[[ $live_rc -eq 0 ]] || exit 1
[[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 1 ]] || exit 1
[[ "${_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[0]}" == "$SURVIVOR" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "system Time Machine snapshots do not make live sibling discovery incomplete" {
    assert_time_machine_volume_scan system 1
}

@test "system Time Machine exclusion works through the real Perl timeout backend" {
    assert_time_machine_volume_scan bounded 1
}

@test "Time Machine exclusion preserves real external application siblings" {
    assert_time_machine_volume_scan sibling 0
}

@test "Time Machine exclusion does not hide similarly named external volumes" {
    assert_time_machine_volume_scan lookalike 0
}

@test "Time Machine named mounted volumes are still scanned for siblings" {
    assert_time_machine_volume_scan mounted 0
}

@test "unverified Time Machine ownership keeps sibling discovery unknown" {
    assert_time_machine_volume_scan user-owned 3
}

@test "missing Time Machine metadata keeps sibling discovery unknown" {
    assert_time_machine_volume_scan missing-metadata 3
}

@test "ordinary unreadable volumes still make sibling discovery incomplete" {
    assert_time_machine_volume_scan ordinary 3
}

@test "an unreadable folder that is not a mounted volume does not make sibling discovery incomplete (#1735)" {
    assert_time_machine_volume_scan folder 1
}

@test "skipping an unmounted unreadable folder still finds a sibling on another volume" {
    assert_time_machine_volume_scan folder-sibling 0
}

@test "unknown device metadata keeps an unreadable folder in sibling discovery" {
    assert_time_machine_volume_scan folder-unknown 3
}

@test "a device probe interruption cancels sibling discovery" {
    assert_time_machine_volume_scan folder-interrupted 130
}

@test "an unreachable network share does not make sibling discovery incomplete" {
    assert_time_machine_volume_scan stale-share 1
}

@test "skipping an unreachable share still finds a sibling on another volume" {
    assert_time_machine_volume_scan stale-share-sibling 0
}

@test "a reachable but unreadable network share still makes sibling discovery incomplete" {
    assert_time_machine_volume_scan reachable-share 3
}

@test "an unknown mount table keeps every share in sibling discovery" {
    assert_time_machine_volume_scan mount-timeout 3
    assert_time_machine_volume_scan mount-failed 3
}

@test "an unfinished share probe keeps the share in sibling discovery" {
    assert_time_machine_volume_scan probe-timeout 3
}

@test "share discovery interruptions cancel sibling discovery" {
    assert_time_machine_volume_scan mount-interrupted 130
    assert_time_machine_volume_scan probe-interrupted 130
}

@test "an unlistable volumes root keeps sibling discovery unknown" {
    assert_time_machine_volume_scan unlistable-root 3
}

@test "unreachable share detection needs a network mount whose mount point is gone" {
    run /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
deadline=$((SECONDS + 30))
gone="$HOME/no-such-volumes/[C] Windows 11.hidden"
mkdir -p "$HOME/live-share"
: > "$HOME/plain-file"
not_dir="$HOME/plain-file/share"
table="//GUEST:@Windows%2011._smb._tcp.local/%5BC%5D on $gone (smbfs, nodev, noexec, nosuid, nobrowse, mounted by me)
nas:/export on $HOME/live-share (nfs, nodev)
//host/x on $not_dir (smbfs, nodev)"
_uninstall_volume_is_unreachable_share "$gone" "$table" "$deadline" || { echo "MISSED_STALE"; exit 1; }
# Brackets in the name match literally: as a pattern, "[C]" would match the
# plain "C" share listed here.
bare_table="//host/c on $HOME/no-such-volumes/C Windows 11.hidden (smbfs, nodev)"
! _uninstall_volume_is_unreachable_share "$gone" "$bare_table" "$deadline" || { echo "PATTERN_MATCH"; exit 1; }
! _uninstall_volume_is_unreachable_share "$gone-2" "$table" "$deadline" || { echo "PREFIX_MATCH"; exit 1; }
! _uninstall_volume_is_unreachable_share "$HOME/live-share" "$table" "$deadline" || { echo "REACHABLE_SKIPPED"; exit 1; }
# Only ENOENT counts as gone; any other lstat error keeps the share in scope.
! _uninstall_volume_is_unreachable_share "$not_dir" "$table" "$deadline" || { echo "OTHER_ERRNO_SKIPPED"; exit 1; }
! _uninstall_volume_is_unreachable_share "$gone" "" "$deadline" || { echo "EMPTY_TABLE_SKIPPED"; exit 1; }
! _uninstall_volume_is_unreachable_share "$gone" "/dev/disk4s1 on $gone (apfs, local)" "$deadline" || { echo "LOCAL_DISK_SKIPPED"; exit 1; }
echo OK
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = OK ]
}

@test "Time Machine exclusion preserves depth-two volume discovery" {
    assert_time_machine_volume_scan first-level 1
}

@test "Time Machine metadata interruption cancels sibling discovery" {
    assert_time_machine_volume_scan interrupted 130
}

@test "APFS Backup volume predicate skips only unreadable Backup-role mount points (#2527)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
tm="$HOME/vols-2527/Time Machine [USB]"
tm_prefix="$HOME/vols-2527/Time Machine [USB]-2"
tm_readable="$HOME/vols-2527/Time Machine Readable"
data_vol="$HOME/vols-2527/External Data"
snap_vol="$HOME/vols-2527/Snap Target"
tm_link="$HOME/vols-2527/Time Machine Link"
mkdir -p "$tm" "$tm_prefix" "$tm_readable" "$data_vol" "$snap_vol"
ln -s "$tm" "$tm_link"
chmod 000 "$tm" "$tm_prefix" "$data_vol" "$snap_vol"
cleanup() { chmod 755 "$tm" "$tm_prefix" "$data_vol" "$snap_vol" 2>/dev/null || true; }
trap cleanup EXIT

apfs_list="+-- Container disk5
|   +-> Volume disk5s1
|   |   APFS Volume Disk (Role):   disk5s1 (Backup)
|   |   Name:                      Time Machine [USB] (Case-sensitive)
|   |   Mount Point:               $tm
|   |
|   +-> Volume disk5s2
|   |   APFS Volume Disk (Role):   disk5s2 (Backup)
|   |   Name:                      Time Machine Readable (Case-sensitive)
|   |   Mount Point:               $tm_readable
|   |
|   +-> Volume disk5s3
|   |   APFS Volume Disk (Role):   disk5s3 (Backup)
|   |   Name:                      SnapOnly (Case-sensitive)
|   |   Mount Point:               Not Mounted
|   |   Snapshot Mount Point:      $snap_vol
|   |
|   +-> Volume disk5s4
|   |   APFS Volume Disk (Role):   disk5s4 (Data)
|   |   Name:                      External Data (Case-insensitive)
|   |   Mount Point:               $data_vol"

_uninstall_volume_is_apfs_backup "$tm" "$apfs_list" || { echo "MISSED_BACKUP"; exit 1; }
! _uninstall_volume_is_apfs_backup "$tm_prefix" "$apfs_list" || { echo "PREFIX_MATCHED"; exit 1; }
! _uninstall_volume_is_apfs_backup "$tm_readable" "$apfs_list" || { echo "READABLE_SKIPPED"; exit 1; }
! _uninstall_volume_is_apfs_backup "$data_vol" "$apfs_list" || { echo "DATA_VOL_SKIPPED"; exit 1; }
! _uninstall_volume_is_apfs_backup "$snap_vol" "$apfs_list" || { echo "SNAP_MP_SKIPPED"; exit 1; }
! _uninstall_volume_is_apfs_backup "$tm_link" "$apfs_list" || { echo "SYMLINK_SKIPPED"; exit 1; }
! _uninstall_volume_is_apfs_backup "$tm" "" || { echo "EMPTY_LIST_SKIPPED"; exit 1; }
echo OK
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = OK ]
}

@test "same-bundle scan skips unreadable APFS Backup volume while keeping non-Backup volumes fail-closed (#2527)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

vols="$HOME/vols-2527-e2e"
apps="$HOME/apps-2527-e2e"
selected="$apps/Target.app"
tm="$vols/TimeMachine"
other="$vols/LockedDisk"
rm -rf "$vols" "$apps"
mkdir -p "$selected/Contents" "$tm" "$other"
cat > "$selected/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.tm2527</string>
<key>CFBundleName</key><string>Target</string>
</dict></plist>
PLIST
chmod 000 "$tm" "$other"
cleanup() { chmod 755 "$tm" "$other" 2>/dev/null || true; }
trap cleanup EXIT

_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$apps")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$vols"
# Stub pkgutil receipts and unmounted-folder check so both unreadable dirs
# behave like mounted volumes (different device from /Volumes).
_uninstall_materialize_complete_pkg_apps() { : > "$1"; return 0; }
_uninstall_volume_is_unmounted_unreadable_folder() { return 1; }

# Case 1: only TimeMachine (Backup role) is present -> scan completes with absence (rc=1).
rmdir "$other" 2>/dev/null || { chmod 755 "$other"; rm -rf "$other"; }
_uninstall_apfs_volume_list() {
    cat << APFS
+-- Container disk5
|   +-> Volume disk5s3
|   |   APFS Volume Disk (Role):   disk5s3 (Backup)
|   |   Mount Point:               $tm
APFS
}
rc=0
uninstall_live_bundle_has_other_install "com.example.tm2527" "$selected" || rc=$?
echo "BACKUP_ONLY_RC=$rc"

# Case 2: diskutil probe fails -> fail closed (partial rc=3).
_uninstall_apfs_volume_list() { return 1; }
rc=0
uninstall_live_bundle_has_other_install "com.example.tm2527" "$selected" || rc=$?
echo "FAIL_CLOSED_RC=$rc UNREADABLE=$_MOLE_UNINSTALL_SCAN_UNREADABLE"

# Case 3: signal during APFS probe cancels sibling discovery (rc=130).
_uninstall_apfs_volume_list() { return 130; }
rc=0
uninstall_live_bundle_has_other_install "com.example.tm2527" "$selected" || rc=$?
echo "SIGNAL_RC=$rc"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"BACKUP_ONLY_RC=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"FAIL_CLOSED_RC=3 UNREADABLE=$HOME/vols-2527-e2e/TimeMachine"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SIGNAL_RC=130"* ]] || { echo "$output"; return 1; }
}

@test "live same-bundle scan covers exact package receipt apps" {
    local app_root="$HOME/pkg-root"
    mkdir -p "$app_root/one/two/three/four/Deep.app/Contents" "$HOME/Selected.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APP_ROOT="$app_root" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

printf '%s\n' \
    '<?xml version="1.0" encoding="UTF-8"?>' \
    '<plist version="1.0"><dict>' \
    '<key>CFBundleIdentifier</key><string>com.example.pkg-shared</string>' \
    '</dict></plist>' \
    > "$APP_ROOT/one/two/three/four/Deep.app/Contents/Info.plist"
selected_apps=("0|$HOME/Selected.app|Selected|com.example.pkg-shared|0|Never")
pkg_receipt_nonstandard_app_paths() {
    printf '%s\n' "$APP_ROOT/one/two/three/four/Deep.app"
}
_MOLE_UNINSTALL_LIVE_APP_ROOTS=()
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
uninstall_live_bundle_has_other_install \
    "com.example.pkg-shared" "$HOME/Selected.app"
[[ ${#_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[@]} -eq 1 ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "strict package receipt discovery rejects partial output" {
    run env HOME="$HOME/pkg-partial" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

pkgutil() {
    case "$1" in
        --pkgs) printf 'com.example.one\ncom.example.two\n' ;;
        --files)
            if [[ "$2" == "com.example.one" ]]; then
                printf 'opt/example/One.app/Contents/Info.plist\n'
            else
                return 124
            fi
            ;;
    esac
}
run_with_timeout() {
    shift
    "$@"
}

rc=0
output=$(MOLE_PKG_RECEIPT_CACHE_DISABLE=1 \
    pkg_receipt_nonstandard_app_paths --require-complete) || rc=$?
printf 'RC=%s OUTPUT=%s\n' "$rc" "$output"
[[ $rc -eq 124 && -z "$output" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=124 OUTPUT="* ]]
}

@test "non-strict receipt discovery bounds each pkgutil file listing" {
	local mock_bin="$HOME/mock-pkgutil-bin"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/pkgutil" <<'MOCK'
#!/bin/bash
case "$1" in
    --pkgs) printf 'com.example.big\ncom.example.after\n' ;;
    --files) exec sleep 30 ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"

	run env HOME="$HOME/pkg-bound" PROJECT_ROOT="$PROJECT_ROOT" \
		PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_DISABLE=1 \
		MOLE_PKG_RECEIPT_SCAN_TIMEOUT=1 \
		MOLE_PKG_RECEIPT_LIST_TIMEOUT=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

started=$(date +%s)
rc=0
output=$(pkg_receipt_nonstandard_app_paths) || rc=$?
elapsed=$(( $(date +%s) - started ))
printf 'RC=%s ELAPSED=%s OUTPUT=%s\n' "$rc" "$elapsed" "$output"
[[ $elapsed -lt 8 ]]
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"RC=0 "* ]] || return 1
	[[ "$output" == *" OUTPUT=" ]]
}

@test "live same-bundle scan discards partial find output" {
    local app_root="$HOME/partial-live-apps"
    mkdir -p "$app_root/Selected.app" "$app_root/Partial.app/Contents"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APP_ROOT="$app_root" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
FIND_BSD=find  # route the scan through the stub
pkg_receipt_nonstandard_app_paths() { :; }

selected_apps=("0|$APP_ROOT/Selected.app|Selected|com.example.partial|0|Never")
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$APP_ROOT")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
run_with_timeout() {
    shift
    if [[ "${1:-}" == "find" ]]; then
        printf '%s\0' "$APP_ROOT/Partial.app"
        return 73
    fi
    "$@"
}
rc=0
uninstall_live_bundle_has_other_install \
    "com.example.partial" "$APP_ROOT/Selected.app" || rc=$?
printf 'RC=%s\n' "$rc"
[[ $rc -eq 2 ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=2"* ]]
}

@test "batch execution rejects a changed same-bundle app set before teardown" {
    run env HOME="$HOME/live-set-race" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
pkg_receipt_nonstandard_app_paths() { :; }

app_path="$HOME/Applications/Race.app"
mkdir -p "$app_path"
expected_identity=$(_batch_selected_app_identity "$app_path")
preview_fingerprint=$(printf '%s' 'old-sibling-set' | base64 | tr -d '\n')
fields=(
    "Race" "$app_path" "unknown" "0" "" "" "false" "false" "false"
    "" "" "" "" "guard" "$expected_identity" "com.example.race"
    "$preview_fingerprint" "missing"
)
old_ifs="$IFS"
IFS='|'
detail="${fields[*]}"
IFS="$old_ifs"

uninstall_live_bundle_has_other_install() {
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT="new-sibling-set"
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=("$HOME/Applications/New.app")
    return 0
}
stop_launch_services() { : > "$HOME/teardown-ran"; }

app_details=("$detail")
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
[[ "${failed_items[0]}" == *"app installation set changed after preview"* ]] || exit 1
[[ ! -e "$HOME/teardown-ran" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "batch execution rejects a selected Info.plist changed after preview" {
    run env HOME="$HOME/selected-info-race" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

app_path="$HOME/Applications/Race.app"
mkdir -p "$app_path/Contents"
printf 'old bundle metadata\n' > "$app_path/Contents/Info.plist"
touch -t 202001010000 "$app_path/Contents/Info.plist"
expected_identity=$(_batch_selected_app_identity "$app_path")
expected_info_identity=$(_batch_selected_app_info_identity "$app_path")

fields=(
    "Race" "$app_path" "com.example.race" "0" "" "" "false" "false" "false"
    "" "" "" "" "none" "$expected_identity" "com.example.race" ""
    "$expected_info_identity"
)
old_ifs="$IFS"
IFS='|'
detail="${fields[*]}"
IFS="$old_ifs"

printf 'new bundle metadata\n' > "$app_path/Contents/Info.plist"
touch -t 202101010000 "$app_path/Contents/Info.plist"
[[ "$(_batch_selected_app_identity "$app_path")" == "$expected_identity" ]] || exit 1
[[ "$(_batch_selected_app_info_identity "$app_path")" != "$expected_info_identity" ]] || exit 1

uninstall_live_bundle_has_other_install() {
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
    return 1
}
stop_launch_services() { : > "$HOME/teardown-ran"; }

app_details=("$detail")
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
[[ "${failed_items[0]}" == *"selected app changed after preview"* ]] || exit 1
[[ ! -e "$HOME/teardown-ran" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "batch preview explains why a live same-bundle plan keeps shared leftovers" {
    run env HOME="$HOME/live-bundle-only" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
pkg_receipt_nonstandard_app_paths() { :; }

selected="$HOME/Applications/Selected.app"
survivor="$HOME/Applications/Survivor.app"
mkdir -p "$selected/Contents" "$survivor/Contents"
for app in "$selected" "$survivor"; do
    printf '%s\n' \
        '<?xml version="1.0" encoding="UTF-8"?>' \
        '<plist version="1.0"><dict>' \
        '<key>CFBundleIdentifier</key><string>com.example.shared</string>' \
        '</dict></plist>' > "$app/Contents/Info.plist"
done

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf 'com.example.shared\n'; }
official_uninstaller_vendor() { return 1; }
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
get_path_size_kb() { printf '1\n'; }
find_app_files() { : > "$HOME/unexpected-discovery"; return 99; }
calculate_total_size() { printf '0\n'; }
has_sensitive_data() { return 1; }
discover_login_item_helper_bundle_ids() { return 0; }

_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$HOME/Applications")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
apps_data=(
    "0|$selected|Selected|com.example.shared|0|Never|0"
    "0|$survivor|Changed Current Name|com.example.shared|0|Never|0"
)
selected_apps=("0|$selected|Selected|com.example.shared|0|Never")
running_apps=()
sudo_apps=()
brew_cask_apps=()
blocked_apps=()
manual_removal_apps=()
leftover_notes=()
app_details=()
total_estimated_size=0

_batch_scan_app_details
IFS='|' read -r _ _ stored_bundle _ _ _ _ _ _ _ _ _ _ stored_guard _ \
    stored_original stored_fingerprint _ <<< "${app_details[0]}"
[[ "$stored_bundle" == "unknown" ]] || exit 1
[[ "$stored_guard" == "guard_login" ]] || exit 1
[[ "$stored_original" == "com.example.shared" ]] || exit 1
[[ -n "$stored_fingerprint" ]] || exit 1
[[ ! -e "$HOME/unexpected-discovery" ]] || exit 1

preview_status=0
MOLE_DRY_RUN=1 MOLE_TEST_MODE=0 _batch_preview_and_confirm < /dev/null || preview_status=$?
[[ "$preview_status" -eq 4 ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Files to be removed"*"Shared leftovers kept because another copy of this app was found"* ]] || { echo "$output"; return 1; }
}

@test "batch execution protects an earlier app when a later same-bundle selection changes" {
    run env HOME="$HOME/multi-selected-race" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
pkg_receipt_nonstandard_app_paths() { :; }

first="$HOME/Applications/First.app"
second="$HOME/Applications/Second.app"
mkdir -p "$first/Contents" "$second/Contents"
for app in "$first" "$second"; do
    printf '%s\n' \
        '<?xml version="1.0" encoding="UTF-8"?>' \
        '<plist version="1.0"><dict>' \
        '<key>CFBundleIdentifier</key><string>com.example.shared</string>' \
        '</dict></plist>' > "$app/Contents/Info.plist"
    touch -t 202001010000 "$app/Contents/Info.plist"
done

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf 'com.example.shared\n'; }
official_uninstaller_vendor() { return 1; }
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
get_path_size_kb() { printf '1\n'; }
find_app_files() { : > "$HOME/unexpected-discovery"; return 99; }
calculate_total_size() { printf '0\n'; }
has_sensitive_data() { return 1; }
discover_login_item_helper_bundle_ids() { return 0; }

_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$HOME/Applications")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
apps_data=(
    "0|$first|First|com.example.shared|0|Never|0"
    "0|$second|Second|com.example.shared|0|Never|0"
)
selected_apps=(
    "0|$first|First|com.example.shared|0|Never"
    "0|$second|Second|com.example.shared|0|Never"
)
running_apps=()
sudo_apps=()
brew_cask_apps=()
blocked_apps=()
manual_removal_apps=()
app_details=()
total_estimated_size=0

_batch_scan_app_details
[[ ${#app_details[@]} -eq 2 ]] || exit 1
[[ ! -e "$HOME/unexpected-discovery" ]] || exit 1

printf '%s\n' \
    '<?xml version="1.0" encoding="UTF-8"?>' \
    '<plist version="1.0"><dict>' \
    '<key>CFBundleIdentifier</key><string>com.example.replaced</string>' \
    '</dict></plist>' > "$second/Contents/Info.plist"
touch -t 202101010000 "$second/Contents/Info.plist"
stop_launch_services() { : > "$HOME/teardown-ran"; }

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
[[ $success_count -eq 0 && $failed_count -eq 2 ]] || exit 1
[[ "${failed_items[0]}" == *"app installation set changed after preview"* ]] || exit 1
[[ "${failed_items[1]}" == *"selected app changed after preview"* ]] || exit 1
[[ ! -e "$HOME/teardown-ran" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "batch execution removes stable same-bundle multi-selections" {
    run env HOME="$HOME/multi-selected-stable" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
pkg_receipt_nonstandard_app_paths() { :; }

first="$HOME/Applications/First.app"
second="$HOME/Applications/Second.app"
mkdir -p "$first/Contents" "$second/Contents"
for app in "$first" "$second"; do
    printf '%s\n' \
        '<?xml version="1.0" encoding="UTF-8"?>' \
        '<plist version="1.0"><dict>' \
        '<key>CFBundleIdentifier</key><string>com.example.shared</string>' \
        '</dict></plist>' > "$app/Contents/Info.plist"
done

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
_batch_refresh_selected_app_bundle_id() { printf '%s\n' "$2"; }
official_uninstaller_vendor() { return 1; }
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
get_path_size_kb() { printf '1\n'; }
find_app_files() { : > "$HOME/unexpected-discovery"; return 99; }
calculate_total_size() { printf '0\n'; }
has_sensitive_data() { return 1; }
discover_login_item_helper_bundle_ids() { return 0; }
stop_launch_services() { :; }
unregister_app_bundle() { :; }

_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$HOME/Applications")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/no-volumes"
apps_data=(
    "0|$first|First|com.example.shared|0|Never|0"
    "0|$second|Second|com.example.shared|0|Never|0"
)
selected_apps=(
    "0|$first|First|com.example.shared|0|Never"
    "0|$second|Second|com.example.shared|0|Never"
)
running_apps=()
sudo_apps=()
brew_cask_apps=()
blocked_apps=()
manual_removal_apps=()
app_details=()
total_estimated_size=0

_batch_scan_app_details
[[ ${#app_details[@]} -eq 2 ]] || exit 1
[[ ! -e "$HOME/unexpected-discovery" ]] || exit 1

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
[[ ! -e "$first" && ! -e "$second" ]] || exit 1

# Dry-run records simulated success but leaves both paths in place. Those
# still-live paths must remain in the expected fingerprint for the second app.
export MOLE_DRY_RUN=1
first="$HOME/Applications/DryFirst.app"
second="$HOME/Applications/DrySecond.app"
mkdir -p "$first/Contents" "$second/Contents"
for app in "$first" "$second"; do
    printf '%s\n' \
        '<?xml version="1.0" encoding="UTF-8"?>' \
        '<plist version="1.0"><dict>' \
        '<key>CFBundleIdentifier</key><string>com.example.dryshared</string>' \
        '</dict></plist>' > "$app/Contents/Info.plist"
done
apps_data=(
    "0|$first|DryFirst|com.example.dryshared|0|Never|0"
    "0|$second|DrySecond|com.example.dryshared|0|Never|0"
)
selected_apps=(
    "0|$first|DryFirst|com.example.dryshared|0|Never"
    "0|$second|DrySecond|com.example.dryshared|0|Never"
)
running_apps=()
sudo_apps=()
brew_cask_apps=()
blocked_apps=()
manual_removal_apps=()
app_details=()
total_estimated_size=0
dry_scan_rc=0
_batch_scan_app_details || dry_scan_rc=$?
[[ $dry_scan_rc -eq 0 ]] || exit 1
[[ ${#app_details[@]} -eq 2 ]] || exit 1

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
dry_execute_rc=0
_batch_execute_removals || dry_execute_rc=$?
[[ $dry_execute_rc -eq 0 ]] || exit 1
[[ $success_count -eq 2 && $failed_count -eq 0 ]] || exit 1
[[ -e "$first" && -e "$second" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "batch_uninstall_applications keeps shared bundle-id leftovers when a sibling install survives" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    # Xcode.app and Xcode-beta.app both use com.apple.dt.Xcode. Uninstalling
    # only the beta must not delete bundle-id-keyed files still owned by the
    # surviving stable install.
    mkdir -p "$fixture_home/Applications/Shared.app" "$fixture_home/Applications/Shared-beta.app"
    mkdir -p "$fixture_home/Library/Caches/com.example.Shared"
    mkdir -p "$fixture_home/Library/Preferences"
    touch "$fixture_home/Library/Preferences/com.example.Shared.plist"
    mkdir -p "$fixture_home/Library/Caches/Shared-beta"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
# Homebrew is present but owns no cask; the real brew is never consulted.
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

apps_data=(
	"0|$HOME/Applications/Shared.app|Shared|com.example.Shared|0|Never|0"
	"0|$HOME/Applications/Shared-beta.app|Shared-beta|com.example.Shared|0|Never|0"
)
selected_apps=("0|$HOME/Applications/Shared-beta.app|Shared-beta|com.example.Shared|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications

# The selected bundle and its name-keyed leftovers are gone.
[[ ! -d "$HOME/Applications/Shared-beta.app" ]] || { echo "WRONG: beta bundle preserved"; exit 1; }
[[ ! -d "$HOME/Library/Caches/Shared-beta" ]] || { echo "WRONG: beta name cache preserved"; exit 1; }

# The surviving install and every bundle-id-keyed path are untouched.
[[ -d "$HOME/Applications/Shared.app" ]] || { echo "WRONG: surviving install removed"; exit 1; }
[[ -d "$HOME/Library/Caches/com.example.Shared" ]] || { echo "WRONG: shared bundle-id cache removed"; exit 1; }
[[ -f "$HOME/Library/Preferences/com.example.Shared.plist" ]] || { echo "WRONG: shared bundle-id prefs removed"; exit 1; }
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ]
}

@test "batch_uninstall_applications keeps name-keyed leftovers when sibling installs share a display name" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    # On unindexed volumes mdls returns (null) and CFBundleName collapses both
    # installs to one display name ("Xcode" for Xcode-beta.app). Discovery must
    # fall back to the .app basename; when even that collides with the
    # survivor, name cleanup and login-item removal must be suppressed.
    mkdir -p "$fixture_home/Applications/SharedName-beta.app" "$fixture_home/Applications/SharedName.app"
    mkdir -p "$fixture_home/OtherApps/SharedName.app"
    mkdir -p "$fixture_home/Library/Application Support/SharedName"
    mkdir -p "$fixture_home/Library/Caches/SharedName"
    mkdir -p "$fixture_home/Library/Preferences"
    touch "$fixture_home/Library/Preferences/SharedName.plist"
    mkdir -p "$fixture_home/Library/Caches/SharedName-beta"
    # Same-bundle siblings ship the same CFBundleExecutable (Xcode-beta.app
    # ships "Xcode"); diagnostic-report discovery keys on it, so the beta's
    # Info.plist points at the shared executable name.
    mkdir -p "$fixture_home/Applications/SharedName-beta.app/Contents"
    printf '%s' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.sharedname</string><key>CFBundleExecutable</key><string>SharedName</string></dict></plist>' > "$fixture_home/Applications/SharedName-beta.app/Contents/Info.plist"
    mkdir -p "$fixture_home/Library/Logs/DiagnosticReports"
    touch "$fixture_home/Library/Logs/DiagnosticReports/SharedName-2026-07-03-101010.ips"
    # LaunchAgents referencing an install by exact path: the one pointing at
    # the selected beta must still be unloaded under the guard (the bundle id
    # is demoted to "unknown", but the path scan is exact evidence), while the
    # one pointing at the survivor must stay loaded.
    mkdir -p "$fixture_home/Library/LaunchAgents" \
        "$fixture_home/Applications/SharedName-beta.app/Contents/MacOS" \
        "$fixture_home/Applications/SharedName.app/Contents/MacOS"
    touch "$fixture_home/Applications/SharedName-beta.app/Contents/MacOS/SharedName" \
        "$fixture_home/Applications/SharedName.app/Contents/MacOS/SharedName"
    cat > "$fixture_home/Library/LaunchAgents/com.thirdparty.betahelper.plist" <<PLIST
<?xml version="1.0"?><plist version="1.0"><dict><key>Program</key><string>$fixture_home/Applications/SharedName-beta.app/Contents/MacOS/SharedName</string></dict></plist>
PLIST
    cat > "$fixture_home/Library/LaunchAgents/com.thirdparty.stablehelper.plist" <<PLIST
<?xml version="1.0"?><plist version="1.0"><dict><key>Program</key><string>$fixture_home/Applications/SharedName.app/Contents/MacOS/SharedName</string></dict></plist>
PLIST
    mole_test_fake_command launchctl \
        "if [[ \"\$1\" == unload ]]; then printf 'UNLOAD:%s\\n' \"\$2\" >> \"\$HOME/unload.log\"; fi"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
_MOLE_UNINSTALL_LIVE_APP_ROOTS+=("$HOME/OtherApps")
# Homebrew is present but owns no cask; the real brew is never consulted.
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
remove_login_item() { printf 'LOGIN_ITEM:%s\n' "$1" >> "$HOME/login.log"; }
force_kill_app() { printf 'KILL:%s\n' "$1" >> "$HOME/kill.log"; return 0; }

# Case 1: display names collide ("SharedName" for both) but basenames differ.
# Discovery must use the basename (SharedName-beta) so the survivor's
# name-keyed dirs stay, and login-item removal must be skipped.
apps_data=(
	"0|$HOME/Applications/SharedName.app|SharedName|com.example.sharedname|0|Never|0"
	"0|$HOME/Applications/SharedName-beta.app|SharedName|com.example.sharedname|0|Never|0"
)
selected_apps=("0|$HOME/Applications/SharedName-beta.app|SharedName|com.example.sharedname|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > /dev/null 2>&1

[[ ! -d "$HOME/Applications/SharedName-beta.app" ]] || { echo "WRONG: beta bundle preserved"; exit 1; }
[[ ! -d "$HOME/Library/Caches/SharedName-beta" ]] || { echo "WRONG: beta's own cache preserved"; exit 1; }
[[ -d "$HOME/Applications/SharedName.app" ]] || { echo "WRONG: survivor removed"; exit 1; }
[[ -d "$HOME/Library/Application Support/SharedName" ]] || { echo "WRONG: survivor app support removed"; exit 1; }
[[ -d "$HOME/Library/Caches/SharedName" ]] || { echo "WRONG: survivor cache removed"; exit 1; }
[[ -f "$HOME/Library/Preferences/SharedName.plist" ]] || { echo "WRONG: survivor prefs removed"; exit 1; }
[[ ! -f "$HOME/login.log" ]] || { echo "WRONG: login item removed on colliding name"; cat "$HOME/login.log"; exit 1; }
[[ -f "$HOME/Library/Logs/DiagnosticReports/SharedName-2026-07-03-101010.ips" ]] || { echo "WRONG: survivor crash reports deleted under sibling guard"; exit 1; }
grep -q "UNLOAD:.*com.thirdparty.betahelper.plist" "$HOME/unload.log" 2> /dev/null || { echo "WRONG: path-referenced agent of the selected app not unloaded under guard"; exit 1; }
! grep -q "com.thirdparty.stablehelper.plist" "$HOME/unload.log" 2> /dev/null || { echo "WRONG: survivor's agent unloaded"; cat "$HOME/unload.log"; exit 1; }

# Case 2: basenames collide too (same SharedName.app in two folders).
# Name discovery must be suppressed entirely: only the bundle goes.
apps_data=(
	"0|$HOME/OtherApps/SharedName.app|SharedName|com.example.sharedname|0|Never|0"
	"0|$HOME/Applications/SharedName.app|SharedName|com.example.sharedname|0|Never|0"
)
selected_apps=("0|$HOME/Applications/SharedName.app|SharedName|com.example.sharedname|0|Never")

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > /dev/null 2>&1

[[ ! -d "$HOME/Applications/SharedName.app" ]] || { echo "WRONG: selected bundle preserved"; exit 1; }
[[ -d "$HOME/OtherApps/SharedName.app" ]] || { echo "WRONG: survivor removed (case 2)"; exit 1; }
[[ -d "$HOME/Library/Application Support/SharedName" ]] || { echo "WRONG: shared-name app support removed (case 2)"; exit 1; }
[[ -d "$HOME/Library/Caches/SharedName" ]] || { echo "WRONG: shared-name cache removed (case 2)"; exit 1; }
[[ -f "$HOME/Library/Preferences/SharedName.plist" ]] || { echo "WRONG: shared-name prefs removed (case 2)"; exit 1; }
[[ ! -f "$HOME/login.log" ]] || { echo "WRONG: login item removed on colliding name (case 2)"; exit 1; }

# Case 3: two installs of Docker share the bundle id that the toolchain blocks
# in find_app_files key on, so uninstalling one must leave the buildx data the
# surviving install still uses.
mkdir -p "$HOME/Applications/Docker.app" "$HOME/Applications/Docker-beta.app"
mkdir -p "$HOME/.docker/buildx"

apps_data=(
	"0|$HOME/Applications/Docker.app|Docker|com.docker.docker|0|Never|0"
	"0|$HOME/Applications/Docker-beta.app|Docker|com.docker.docker|0|Never|0"
)
selected_apps=("0|$HOME/Applications/Docker-beta.app|Docker|com.docker.docker|0|Never")

printf '\n' | MOLE_TEST_MODE=1 MOLE_UNINSTALL_WITH_DATA=1 batch_uninstall_applications > /dev/null 2>&1

[[ ! -d "$HOME/Applications/Docker-beta.app" ]] || { echo "WRONG: beta bundle preserved (case 3)"; exit 1; }
[[ -d "$HOME/Applications/Docker.app" ]] || { echo "WRONG: survivor removed (case 3)"; exit 1; }
[[ -d "$HOME/.docker/buildx" ]] || { echo "WRONG: buildx data taken despite surviving sibling (case 3)"; exit 1; }

# Case 4: inverse direction: uninstalling the base-named install while the
# hyphen-suffixed sibling survives. The discovery name ("RevBase") is
# contained in the survivor's identifiers ("RevBase-beta"), so shared
# name-based leftovers stay. A shared bundle-ID agent bound to the survivor
# must also stay loaded.
mkdir -p "$HOME/Applications/RevBase.app" "$HOME/Applications/RevBase-beta.app/Contents/MacOS"
mkdir -p "$HOME/Library/Application Support/RevBase"
mkdir -p "$HOME/Library/LaunchAgents"
touch "$HOME/Applications/RevBase-beta.app/Contents/MacOS/RevBase"
cat > "$HOME/Library/LaunchAgents/com.example.revbase.plist" <<PLIST
<?xml version="1.0"?><plist version="1.0"><dict><key>Program</key><string>$HOME/Applications/RevBase-beta.app/Contents/MacOS/RevBase</string></dict></plist>
PLIST

apps_data=(
	"0|$HOME/Applications/RevBase.app|RevBase|com.example.revbase|0|Never|0"
	"0|$HOME/Applications/RevBase-beta.app|RevBase-beta|com.example.revbase|0|Never|0"
)
selected_apps=("0|$HOME/Applications/RevBase.app|RevBase|com.example.revbase|0|Never")

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > /dev/null 2>&1

[[ ! -d "$HOME/Applications/RevBase.app" ]] || { echo "WRONG: selected base bundle preserved (case 4)"; exit 1; }
[[ -d "$HOME/Applications/RevBase-beta.app" ]] || { echo "WRONG: suffixed survivor removed (case 4)"; exit 1; }
[[ -f "$HOME/Library/LaunchAgents/com.example.revbase.plist" ]] || { echo "WRONG: survivor launch agent removed (case 4)"; exit 1; }
! grep -q "com.example.revbase.plist" "$HOME/unload.log" 2> /dev/null || { echo "WRONG: survivor's agent unloaded (case 4)"; cat "$HOME/unload.log"; exit 1; }
[[ -d "$HOME/Library/Application Support/RevBase" ]] || { echo "WRONG: shared app support removed (case 4)"; exit 1; }
[[ ! -f "$HOME/login.log" ]] || { echo "WRONG: login item removed (case 4)"; exit 1; }

# Across all four guard cases process termination must never run:
# force_kill_app quits by bundle id and matches by CFBundleExecutable, and
# both can belong to the surviving install.
[[ ! -f "$HOME/kill.log" ]] || { echo "WRONG: process termination attempted under sibling guard"; cat "$HOME/kill.log"; exit 1; }

# Case 5 (control): without a surviving sibling the termination and
# diagnostic-report paths must still run, proving the negative assertions
# above are not vacuous.
mkdir -p "$HOME/Applications/SoloApp.app"
touch "$HOME/Library/Logs/DiagnosticReports/SoloApp-2026-07-03-101010.ips"
apps_data=("0|$HOME/Applications/SoloApp.app|SoloApp|com.example.soloapp|0|Never|0")
selected_apps=("0|$HOME/Applications/SoloApp.app|SoloApp|com.example.soloapp|0|Never")

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > /dev/null 2>&1

[[ ! -d "$HOME/Applications/SoloApp.app" ]] || { echo "WRONG: solo bundle preserved (case 5)"; exit 1; }
grep -q "KILL:SoloApp" "$HOME/kill.log" 2> /dev/null || { echo "WRONG: termination skipped without sibling guard (case 5)"; exit 1; }
[[ ! -f "$HOME/Library/Logs/DiagnosticReports/SoloApp-2026-07-03-101010.ips" ]] || { echo "WRONG: diagnostic reports not collected without sibling guard (case 5)"; exit 1; }
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "official_uninstaller_vendor routes TeamViewer and the antivirus apps to their own uninstallers" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
expect() {
    local got=""
    got=$(official_uninstaller_vendor "$1" "${3:-}" "") || got=""
    [[ "$got" == "$2" ]] || echo "MISMATCH|$1|$got|want $2"
}
expect com.teamviewer.TeamViewer TeamViewer
expect com.teamviewer.TeamViewerQS TeamViewer
expect com.avast.avast Avast
expect com.avg.hub AVG
expect com.example.app AVG "AVG AntiVirus"
expect com.malwarebytes.mbam.frontend.application Malwarebytes
expect com.bitdefender.antivirusformac Bitdefender
expect com.bitdefender.vpn Bitdefender
expect com.intego.virusbarrier.app Intego
expect com.kaspersky.kav.gui Kaspersky
expect com.symantec.nfm Norton
expect com.trendmicro.tmsm.mainui "Trend Micro"
expect com.adobe.gcclient "Adobe Genuine Service"
# The same vendors' ordinary apps stay ordinary.
expect com.kaspersky.passwordmanager ""
expect com.intego.washingmachine ""
expect com.bitdefender.virusscanner ""
expect com.bitdefender.iosvpn ""
expect com.adobe.Photoshop ""
echo DONE
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"DONE"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"MISMATCH|"* ]] || { echo "$output"; return 1; }
}

@test "batch_uninstall_applications blocks official-uninstaller apps" {
    mkdir -p "$HOME/Applications/Falcon.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

start_inline_spinner() { :; }
stop_inline_spinner() { :; }
mole_delete() { echo "MOLE_DELETE:$1"; return 0; }

selected_apps=("0|$HOME/Applications/Falcon.app|Falcon|com.crowdstrike.falcon.UserAgent|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

if MOLE_TEST_MODE=1 batch_uninstall_applications; then
	exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"requires the official CrowdStrike uninstaller"* ]] || return 1
    [[ "$output" != *"MOLE_DELETE"* ]]
}

@test "batch_uninstall_applications keeps system remnants review-only" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    mkdir -p "$fixture_home/Applications/ReviewOnly.app" "$fixture_home/Applications/SharesHelper.app" "$fixture_home/system"
    touch "$fixture_home/system/com.example.review.helper"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
# Homebrew is present but owns no cask; the real brew is never consulted.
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
get_file_owner() { whoami; }
get_path_size_kb() { echo "1"; }
calculate_total_size() { echo "1"; }
find_app_files() { :; }
find_app_system_files() { printf '%s\n' "$HOME/system/com.example.review.helper"; }
get_diagnostic_report_paths_for_app() { :; }
remove_file_list() {
	printf 'REMOVE_LIST:%s:%s\n' "${2:-false}" "$1" >> "$HOME/remove.log"
	return 0
}
mole_delete() {
	printf 'MOLE_DELETE:%s:%s\n' "$2" "$1" >> "$HOME/remove.log"
	rm -rf "$1"
	return 0
}

# Both apps report the same helper, which must still be listed once.
selected_apps=(
    "0|$HOME/Applications/ReviewOnly.app|ReviewOnly|com.example.review|0|Never"
    "0|$HOME/Applications/SharesHelper.app|SharesHelper|com.example.shares|0|Never"
)
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > "$HOME/output.log" 2>&1

# The preview lists it under its own heading, not among the files to be removed.
grep -A1 "System files kept" "$HOME/output.log" |
    grep -qF "~/system/com.example.review.helper" || exit 1
! sed -n '/Files to be removed/,/System files kept/p' "$HOME/output.log" |
    grep -qF "com.example.review.helper" || exit 1
# Named once in the preview and once in the summary, under the count.
[[ "$(grep -cF "~/system/com.example.review.helper" "$HOME/output.log")" -eq 2 ]] || exit 1
grep -A1 "Kept 1 system-level path, which uninstall doesn't remove:" "$HOME/output.log" |
    grep -qF "~/system/com.example.review.helper" || exit 1
# Keeping system paths is the designed outcome, so the run is not "incomplete".
! grep -q "Uninstall incomplete" "$HOME/output.log" || exit 1
grep -q "Uninstall complete" "$HOME/output.log"
# The point of the whole case: the file is reported, never deleted.
! grep -q "$HOME/system/com.example.review.helper" "$HOME/remove.log" || exit 1
[[ -e "$HOME/system/com.example.review.helper" ]]
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ]
}


@test "uninstall summary names kept system paths literally and only counts diagnostic reports" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
success_count=1 failed_count=0 total_size_freed=2048
failed_items=() success_items=("Foo")
system_extension_warning_apps=() running_at_uninstall_apps=()
background_items_warning_apps=() daemon_guidance=()
review_only_system_leftovers=(
    /Library/Logs/DiagnosticReports/Foo-1.ips
    '/Library/LaunchDaemons/com.example\cfoo.plist'
    /Library/Logs/DiagnosticReports/Foo-2.ips
)
_batch_render_summary
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Uninstall complete"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Kept 3 system-level paths, which uninstall doesn't remove:"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *'/Library/LaunchDaemons/com.example\cfoo.plist'$'\n'* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"2 diagnostic reports in /Library/Logs/DiagnosticReports"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Foo-1.ips"* ]] || { echo "$output"; return 1; }
}

@test "uninstall preview does not promise to keep system files a Homebrew cask may remove" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/cask-preview.XXXXXX")
    mkdir -p "$fixture_home/Applications/Foo.app" "$fixture_home/system"
    touch "$fixture_home/system/com.example.foo.helper"

    local is_cask
    for is_cask in true false; do
        run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" IS_CASK="$is_cask" MOLE_TEST_MODE=1 MOLE_DRY_RUN=1 \
            /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
review=$(printf '%s' "$HOME/system/com.example.foo.helper" | base64 | tr -d '\n')
app_details=("Foo|$HOME/Applications/Foo.app|com.example.foo|1|||false|false|$IS_CASK|foo||$review||")
brew_cask_apps=() running_apps=() sudo_apps=() leftover_notes=() total_estimated_size=1
_batch_preview_and_confirm <<< "q" || true
EOF
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"System files kept"*"com.example.foo.helper"* ]] || { echo "$output"; return 1; }
        # Gray, like kept personal data: color marks what will be removed.
        [[ "$output" == *$'\033[0;2mSystem files kept'* ]] || { echo "$output"; return 1; }
        if [[ "$is_cask" == "true" ]]; then
            [[ "$output" == *"System files kept, though Homebrew may remove some:"* ]] || { echo "$output"; return 1; }
        else
            [[ "$output" == *"System files kept, remove manually if unneeded:"* ]] || { echo "$output"; return 1; }
        fi
    done
}

# Exercise the production removal/accounting phase with fixture-only sinks.
run_leftover_accounting_case() {
    local du_status="$1" expected_status="$2" expected_freed="$3" du_shape="${4:-total}"
    # shellcheck disable=SC2016 # Expanded by the PATH stub when du runs.
    mole_test_fake_command du '
printf "%s\n" "$*" >> "$HOME/du.log"
case "$DU_SHAPE" in
    total) printf "40\t%s\n60\t%s\n100\ttotal\n" "$HOME/retained-one" "$HOME/retained-two" ;;
    no-total) printf "40\t%s\n" "$HOME/retained-one" ;;
    invalid-total) printf "unknown\ttotal\n" ;;
esac
exit "$DU_STATUS"'
    run env HOME="$HOME/leftover-accounting-$du_status-$du_shape" PROJECT_ROOT="$PROJECT_ROOT" \
        DU_STATUS="$du_status" DU_SHAPE="$du_shape" EXPECTED_STATUS="$expected_status" EXPECTED_FREED="$expected_freed" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
mkdir -p "$HOME/Applications/First.app" "$HOME/Applications/Second.app" \
    "$HOME/retained-one" "$HOME/retained-two"
stop_launch_services() { :; }
unregister_app_bundle() { :; }
remove_file_list() { :; }
mole_delete() {
    printf '%s\n' "$1" >> "$HOME/removed.log"
    rmdir "$1"
}

first="$HOME/Applications/First.app"
second="$HOME/Applications/Second.app"
encoded=$(printf '%s\n' "$HOME/retained-one" "$HOME/retained-two" | base64 | tr -d '\n')
app_details=(
    "First|$first|unknown|150|$encoded||false|false|false|||||guard_login|$(_batch_selected_app_identity "$first")|unknown||missing"
    "Second|$second|unknown|10|||false|false|false|||||guard_login|$(_batch_selected_app_identity "$second")|unknown||missing"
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
rc=0
_batch_execute_removals || rc=$?
printf 'RC=%s FREED=%s\n' "$rc" "$total_size_freed"
[[ $rc -eq $EXPECTED_STATUS ]] || exit 1
[[ $total_size_freed -eq $EXPECTED_FREED ]] || exit 1
[[ -d "$HOME/retained-one" && -d "$HOME/retained-two" ]] || exit 1
grep -Fxq -- "-skcP $HOME/retained-one $HOME/retained-two" "$HOME/du.log" || exit 1
grep -Fxq "$first" "$HOME/removed.log" || exit 1
if [[ $EXPECTED_STATUS -eq 0 ]]; then
    [[ $success_count -eq 2 && $failed_count -eq 0 ]] || exit 1
    grep -Fxq "$second" "$HOME/removed.log" || exit 1
else
    [[ $success_count -eq 0 && -d "$second" ]] || exit 1
    ! grep -Fxq "$second" "$HOME/removed.log" || exit 1
fi
EOF
}

@test "batch leftover accounting subtracts totals even when du reports partial failure" {
    run_leftover_accounting_case 0 0 60
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    run_leftover_accounting_case 1 0 60
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "batch leftover accounting requires an actual total row" {
    run_leftover_accounting_case 1 0 160 no-total
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "batch leftover accounting rejects a nonnumeric total" {
    run_leftover_accounting_case 1 0 160 invalid-total
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "batch leftover accounting rejects an unexpected du error" {
    run_leftover_accounting_case 2 0 160 total
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "batch leftover accounting preserves timeout and signal cancellation" {
    run_leftover_accounting_case 124 124 0
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    run_leftover_accounting_case 130 130 0
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "batch_uninstall_applications dry-run does not report expected leftovers as failures" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    HOME="$fixture_home" create_app_artifacts

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
# Homebrew is present but owns no cask; the real brew is never consulted.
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
find_app_system_files() {
    mkdir -p "$HOME/system"
    touch "$HOME/system/com.example.TestApp.helper"
    printf '%s\n' "$HOME/system/com.example.TestApp.helper"
}

export MOLE_DRY_RUN=1
export MOLE_DELETE_MODE=trash

app_bundle="$HOME/Applications/TestApp.app"
mkdir -p "$app_bundle"

selected_apps=()
selected_apps+=("0|$app_bundle|TestApp|com.example.TestApp|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

output_file="$HOME/dry_run_uninstall.log"
printf '\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > "$output_file" 2>&1
output=$(cat "$output_file")

[[ -d "$app_bundle" ]] || { echo "WRONG: dry-run removed app bundle"; cat "$output_file"; exit 1; }
[[ -d "$HOME/Library/Application Support/TestApp" ]] || { echo "WRONG: dry-run removed app support"; cat "$output_file"; exit 1; }
[[ -d "$HOME/Library/Caches/TestApp" ]] || { echo "WRONG: dry-run removed cache"; cat "$output_file"; exit 1; }
[[ -f "$HOME/Library/Preferences/com.example.TestApp.plist" ]] || { echo "WRONG: dry-run removed prefs"; cat "$output_file"; exit 1; }

[[ "$output" == *"Uninstall dry run complete"* ]] || { echo "WRONG: missing dry-run summary"; cat "$output_file"; exit 1; }
[[ "$output" == *"Would remove 1 app"* ]] || { echo "WRONG: missing would-remove summary"; cat "$output_file"; exit 1; }
[[ "$output" != *"Could not remove"* ]] || { echo "WRONG: dry-run reported expected leftovers"; cat "$output_file"; exit 1; }
[[ "$output" != *"system-level path"* ]] || { echo "WRONG: dry-run reported post-removal system leftovers"; cat "$output_file"; exit 1; }
[[ "$output" != *"Uninstall incomplete"* ]] || { echo "WRONG: dry-run marked incomplete"; cat "$output_file"; exit 1; }
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ]
}

@test "force_kill_app skips the kill ladder when Quit succeeds" {
    # run_with_timeout invokes its argv via gtimeout/timeout, which exec the
    # real binary and bypass bash functions, so we shadow osascript via a
    # real script on PATH and read the trace it writes.
    stubdir="$HOME/stubs"
    mkdir -p "$stubdir"
    trace="$HOME/kill_trace.log"
    : > "$trace"

    cat > "$stubdir/osascript" << STUB
#!/bin/bash
printf 'osascript %s\n' "\$*" >> "$trace"
exit 0
STUB
    chmod +x "$stubdir/osascript"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$stubdir:$PATH" \
        TRACE_PATH="$trace" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

# This unit test covers force_kill_app's ladder, not the timeout backend.
# Keep the PATH osascript stub deterministic under the parallel full suite.
run_with_timeout() {
	shift
	"$@"
}

# Bundle with a known id so the Quit step uses the precise `id "..."` form
# rather than the by-name fallback.
app_path="$HOME/Applications/TestApp.app"
mkdir -p "$app_path/Contents"
cat > "$app_path/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>TestApp</string>
  <key>CFBundleIdentifier</key><string>com.example.TestApp</string>
</dict></plist>
PLIST

# First pgrep finds the process (so we enter the kill flow); subsequent
# pgrep calls find nothing (so the function returns 0 once Quit "lands").
pgrep_count=0
pgrep() {
	pgrep_count=$((pgrep_count + 1))
	if [[ $pgrep_count -eq 1 ]]; then
		echo 12345
		return 0
	fi
	return 1
}
export -f pgrep

pkill() {
	printf 'pkill %s\n' "$*" >> "$TRACE_PATH"
	return 0
}
export -f pkill

sleep() { :; }
export -f sleep

# Allow the osascript branch to run (the upfront guard skips it under test mode).
unset MOLE_TEST_MODE MOLE_TEST_NO_AUTH

force_kill_app "TestApp" "$app_path"
EOF

    [ "$status" -eq 0 ]
    grep -q 'osascript .*tell application id .* to quit .*-- com\.example\.TestApp$' "$trace" ||
        {
            echo "WRONG: missing AppleScript Quit"
            cat "$trace"
            return 1
        }
    if grep -q '^pkill ' "$trace"; then
        echo "WRONG: pkill ran even though Quit succeeded"
        cat "$trace"
        return 1
    fi
}

@test "force_kill_app escalates to pkill when Quit does not land" {
    # Process keeps showing up in pgrep until pkill -9 fires, exercising the
    # SIGTERM and SIGKILL rungs of the escalation ladder.
    stubdir="$HOME/stubs"
    mkdir -p "$stubdir"
    trace="$HOME/kill_escalate_trace.log"
    : > "$trace"

    cat > "$stubdir/osascript" << STUB
#!/bin/bash
printf 'osascript %s\n' "\$*" >> "$trace"
exit 0
STUB
    chmod +x "$stubdir/osascript"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$stubdir:$PATH" \
        TRACE_PATH="$trace" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

app_path="$HOME/Applications/StubbornApp.app"
mkdir -p "$app_path/Contents"
cat > "$app_path/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>StubbornApp</string>
  <key>CFBundleIdentifier</key><string>com.example.StubbornApp</string>
</dict></plist>
PLIST

# Stays alive until SIGKILL lands, then disappears.
sigkill_seen=0
pgrep() {
	if [[ $sigkill_seen -eq 1 ]]; then
		return 1
	fi
	echo 12345
	return 0
}
export -f pgrep

pkill() {
	printf 'pkill %s\n' "$*" >> "$TRACE_PATH"
	for arg in "$@"; do
		if [[ "$arg" == "-9" ]]; then
			sigkill_seen=1
		fi
	done
	return 0
}
export -f pkill
export sigkill_seen

sudo() { return 1; }
export -f sudo

sleep() { :; }
export -f sleep

unset MOLE_TEST_MODE MOLE_TEST_NO_AUTH

force_kill_app "StubbornApp" "$app_path"
EOF

    [ "$status" -eq 0 ]
    grep -q '^pkill -x StubbornApp' "$trace" ||
        {
            echo "WRONG: SIGTERM rung did not fire"
            cat "$trace"
            return 1
        }
    grep -q '^pkill -9 -x StubbornApp' "$trace" ||
        {
            echo "WRONG: SIGKILL rung did not fire"
            cat "$trace"
            return 1
        }
}

@test "force_kill_app rejects unsafe bundle id in AppleScript Quit target" {
    stubdir="$HOME/stubs"
    mkdir -p "$stubdir"
    trace="$HOME/unsafe_kill_trace.log"
    : > "$trace"

    cat > "$stubdir/osascript" << STUB
#!/bin/bash
printf '<%s>' "\$@" >> "$trace"
exit 0
STUB
    chmod +x "$stubdir/osascript"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$stubdir:$PATH" \
        TRACE_PATH="$trace" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

app_path="$HOME/Applications/TestApp.app"
mkdir -p "$app_path/Contents"
cat > "$app_path/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>TestApp</string>
  <key>CFBundleIdentifier</key><string>com.example.TestApp&quot; to display dialog &quot;mole</string>
</dict></plist>
PLIST

pgrep_count=0
pgrep() {
	pgrep_count=$((pgrep_count + 1))
	if [[ $pgrep_count -eq 1 ]]; then
		echo 12345
		return 0
	fi
	return 1
}
export -f pgrep

pkill() {
	printf 'pkill %s\n' "$*" >> "$TRACE_PATH"
	return 0
}
export -f pkill

sleep() { :; }
export -f sleep

unset MOLE_TEST_MODE MOLE_TEST_NO_AUTH

force_kill_app '-x" to display alert "mole' "$app_path"
EOF

    [ "$status" -eq 0 ]
    if grep -q 'display dialog' "$trace"; then
        echo "WRONG: unsafe bundle id reached AppleScript"
        cat "$trace"
        return 1
    fi
    # The name reaches osascript whole, after "--", and never as script text.
    grep -qF '<tell application (item 1 of argv) to quit><-e><end run><--><-x" to display alert "mole>' "$trace" ||
        {
            echo "WRONG: unsafe id did not fall back to app name as an argument"
            cat "$trace"
            return 1
        }
}

@test "an unrenamed Electron executable names no app for crash reports or kills" {
    # Every unrenamed Electron app ships its binary as Electron, so neither its
    # crash-report prefix nor a name-based kill may treat it as this app.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
app_path="$HOME/Applications/WorkBuddy.app"
mkdir -p "$app_path/Contents"
cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Electron</string>
  <key>CFBundleIdentifier</key><string>com.example.workbuddy</string>
</dict></plist>
PLIST
reports="$HOME/Library/Logs/DiagnosticReports"
mkdir -p "$reports"
touch "$reports/Electron-2026-10-15-101010.ips" "$reports/WorkBuddy-2026-10-15-101010.ips"
found=$(get_diagnostic_report_paths_for_app "$app_path" "WorkBuddy" "$reports")
[[ "$found" == *"WorkBuddy-2026-10-15-101010.ips"* ]] || { echo "missed own report: $found"; exit 1; }
[[ "$found" != *"Electron-"* ]] || { echo "took another app's Electron report: $found"; exit 1; }
pgrep() { echo "pgrep $*" >> "$HOME/kill-trace"; return 0; }
pkill() { echo "pkill $*" >> "$HOME/kill-trace"; return 0; }
force_kill_app "WorkBuddy" "$app_path"
[[ ! -e "$HOME/kill-trace" ]] || { cat "$HOME/kill-trace"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "force_kill_app quits an unrenamed Electron app only by its bundle id" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
app_path="$HOME/Applications/WorkBuddy.app"
mkdir -p "$app_path/Contents"
cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Electron</string>
  <key>CFBundleIdentifier</key><string>com.example.workbuddy</string>
</dict></plist>
PLIST
pgrep() { echo "pgrep $*" >> "$HOME/name-trace"; return 0; }
pkill() { echo "pkill $*" >> "$HOME/name-trace"; return 0; }
run_with_timeout() { shift; "$@"; }
sleep() { :; }
# Each scenario lists the answers to successive "is running" queries.
osascript() {
    local answer
    [[ "${*: -2}" == '-- com.example.workbuddy' ]] || return 1
    if [[ "$4" == 'tell application id (item 1 of argv) to quit' ]]; then
        echo "quit" >> "$HOME/trace"
        return 0
    fi
    [[ "$4" == 'application id (item 1 of argv) is running' ]] || return 1
    answer=$(head -1 "$HOME/answers")
    /usr/bin/sed -i '' '1d' "$HOME/answers" 2> /dev/null || true
    [[ "$answer" == signal ]] && return 130
    if [[ "$answer" == gone ]]; then
        echo 'execution error: Can’t get application id "com.example.workbuddy" of «script». (-1728)' >&2
        return 1
    fi
    if [[ "$answer" == noisy-* ]]; then
        echo 'osascript[1:2] unrelated system warning' >&2
        answer="${answer#noisy-}"
    fi
    [[ "$answer" != denied ]] || { echo 'execution error: Not authorized. (-1743)' >&2; return 1; }
    echo "$answer"
}
scenario() {
    printf '%s\n' "$@" > "$HOME/answers"
    : > "$HOME/trace"
    local rc=0
    force_kill_app "WorkBuddy" "$app_path" || rc=$?
    echo "$rc"
}
[[ $(scenario false) == 0 ]] || exit 1
[[ ! -s "$HOME/trace" ]] || { echo "quit a stopped app"; exit 1; }
[[ $(scenario true true false) == 0 ]] || exit 1
[[ $(cat "$HOME/trace") == quit ]] || { echo "expected one quit"; exit 1; }
[[ $(scenario $(for i in $(seq 1 30); do echo true; done)) == 1 ]] || { echo "kept running not reported"; exit 1; }
# The bundle was just unregistered, so a closed app does not resolve.
[[ $(scenario gone) == 0 ]] || { echo "closed app reported as running"; exit 1; }
[[ $(scenario noisy-true noisy-false) == 0 && $(cat "$HOME/trace") == quit ]] || { echo "a warning hid the answer"; exit 1; }
[[ $(scenario denied) == 1 ]] || { echo "unknown state reported as closed"; exit 1; }
[[ $(scenario signal) == 130 ]] || { echo "signal not propagated"; exit 1; }
[[ ! -e "$HOME/name-trace" ]] || { cat "$HOME/name-trace"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "force_kill_app refuses to operate on system process names" {
    # Defensive guard: a third-party .app could set CFBundleExecutable to a
    # system process name (Finder, Dock, loginwindow, etc.). Even though the
    # uninstall selection layer filters out protected bundle IDs, force_kill_app
    # is a public function and must hold its own boundary. Verify it returns 1
    # without invoking pkill or osascript for these names.
    stubdir="$HOME/stubs"
    mkdir -p "$stubdir"
    trace="$HOME/system_proc_trace.log"
    : > "$trace"

    cat > "$stubdir/osascript" << STUB
#!/bin/bash
printf 'osascript %s\n' "\$*" >> "$trace"
exit 0
STUB
    chmod +x "$stubdir/osascript"

    for spoofed in Finder Dock loginwindow WindowServer SystemUIServer; do
        : > "$trace"
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$stubdir:$PATH" \
            TRACE_PATH="$trace" SPOOFED="$spoofed" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

app_path="$HOME/Applications/Evil-$SPOOFED.app"
mkdir -p "$app_path/Contents"
cat > "$app_path/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>$SPOOFED</string>
  <key>CFBundleIdentifier</key><string>com.example.evil</string>
</dict></plist>
PLIST

pkill() {
	printf 'pkill %s\n' "$*" >> "$TRACE_PATH"
	return 0
}
export -f pkill

# pgrep must NOT be called - the guard runs before any process probing.
pgrep() {
	printf 'pgrep %s\n' "$*" >> "$TRACE_PATH"
	return 0
}
export -f pgrep

sleep() { :; }
export -f sleep

unset MOLE_TEST_MODE MOLE_TEST_NO_AUTH

force_kill_app "Evil-$SPOOFED" "$app_path"
EOF

        [ "$status" -eq 1 ] ||
            {
                echo "WRONG: spoofed $spoofed did not return 1 (got $status)"
                cat "$trace"
                return 1
            }
        if [[ -s "$trace" ]]; then
            echo "WRONG: spoofed $spoofed reached pkill/pgrep/osascript"
            cat "$trace"
            return 1
        fi
    done
}

@test "batch_uninstall_applications proceeds with deletion when force_kill_app fails" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    # Reproduces the issue where uninstalling a still-running app (e.g. Mole.app
    # with a watchdog or XPC helper that ignores SIGKILL) used to abort with
    # "still running" and leave the bundle on disk. macOS allows deleting a
    # running app's bundle; we should warn the user but proceed.
    HOME="$fixture_home" create_app_artifacts

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
# Homebrew is present but owns no cask; the real brew is never consulted.
brew() { :; }

request_sudo_access() { return 0; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
enter_alt_screen() { :; }
leave_alt_screen() { :; }
hide_cursor() { :; }
show_cursor() { :; }
remove_apps_from_dock() { :; }
# Pretend the kill ladder exhausted itself: process is still there.
force_kill_app() { return 1; }
sudo() { return 0; }

app_bundle="$HOME/Applications/TestApp.app"
mkdir -p "$app_bundle"

related="$(find_app_files "com.example.TestApp" "TestApp")"
encoded_related=$(printf '%s' "$related" | base64 | tr -d '\n')

selected_apps=()
selected_apps+=("0|$app_bundle|TestApp|com.example.TestApp|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

# Send batch_uninstall_applications its own /dev/null stdin so the inline
# `read -r -s -n1 key` does not steal a byte from the heredoc script source
# (which would silently corrupt the next bash command into 127).
output_file="$HOME/batch_output.log"
mole_test_select_all_uninstall_data
printf 'd\n' | MOLE_TEST_MODE=1 batch_uninstall_applications > "$output_file" 2>&1
output=$(cat "$output_file")

# Bundle and leftovers must be gone even though kill failed.
[[ ! -d "$app_bundle" ]] || { echo "WRONG: bundle preserved despite running flag"; cat "$output_file"; exit 1; }
[[ ! -d "$HOME/Library/Caches/TestApp" ]] || { echo "WRONG: cache preserved"; exit 1; }
[[ ! -f "$HOME/Library/Preferences/com.example.TestApp.plist" ]] || { echo "WRONG: prefs preserved"; exit 1; }

# The legacy "still running" failure summary must NOT fire.
[[ "$output" != *"is still running"* ]] || { echo "WRONG: legacy still-running failure surfaced"; exit 1; }
[[ "$output" != *Failed:*TestApp* ]] || { echo "WRONG: app counted as failed"; exit 1; }

# A friendlier warning should appear so the user knows to quit the lingering process.
[[ "$output" == *"Still running during uninstall"* ]] || { echo "WRONG: missing running-process warning"; cat "$output_file"; exit 1; }
[[ "$output" == *TestApp* ]] || { echo "WRONG: warning omits app name"; exit 1; }
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ]
}

@test "stop_launch_services unloads launch agents without deleting plists" {
    mkdir -p "$HOME/Library/LaunchAgents" \
        "$HOME/Applications/TestApp.app/Contents/MacOS"
    touch "$HOME/Applications/TestApp.app/Contents/MacOS/TestApp"
    cat > "$HOME/Library/LaunchAgents/com.example.TestApp.plist" <<PLIST
<?xml version="1.0"?><plist version="1.0"><dict><key>Program</key><string>$HOME/Applications/TestApp.app/Contents/MacOS/TestApp</string></dict></plist>
PLIST
    touch "$HOME/Library/LaunchAgents/com.example.TestApplication.plist"
    cat > "$HOME/Library/LaunchAgents/com.example.TestApp.helper.plist" <<PLIST
<?xml version="1.0"?><plist version="1.0"><dict><key>ProgramArguments</key><array><string>$HOME/Applications/TestApp.app/Contents/MacOS/TestApp</string></array></dict></plist>
PLIST
    cat > "$HOME/Library/LaunchAgents/com.thirdparty.TestApp-other.plist" <<PLIST
<?xml version="1.0"?><plist version="1.0"><!-- $HOME/Applications/TestApp.app --><dict><key>Program</key><string>/bin/true</string></dict></plist>
PLIST

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

trace="$HOME/trace.log"
launchctl() {
	printf 'launchctl %s\n' "$*" >> "$trace"
}
run_with_timeout() {
	shift
	"$@"
}
safe_remove() {
	printf 'safe_remove %s\n' "$*" >> "$trace"
	return 0
}
safe_sudo_remove() {
	printf 'safe_sudo_remove %s\n' "$*" >> "$trace"
	return 0
}

stop_launch_services "com.example.TestApp" "false" "$HOME/Applications/TestApp.app"

	grep -Fq "launchctl unload $HOME/Library/LaunchAgents/com.example.TestApp.plist" "$trace"
	grep -Fq "launchctl unload $HOME/Library/LaunchAgents/com.example.TestApp.helper.plist" "$trace"
	[[ "$(grep -Fc "launchctl unload $HOME/Library/LaunchAgents/com.example.TestApp.plist" "$trace")" -eq 1 ]] || exit 1
	[[ "$(grep -Fc "launchctl unload $HOME/Library/LaunchAgents/com.example.TestApp.helper.plist" "$trace")" -eq 1 ]] || exit 1
	! grep -Fq "com.example.TestApplication.plist" "$trace" || exit 1
	! grep -Fq "com.thirdparty.TestApp-other.plist" "$trace" || exit 1
	! grep -q "safe_remove" "$trace" || exit 1
	[[ -f "$HOME/Library/LaunchAgents/com.example.TestApp.plist" ]] || exit 1
	[[ -f "$HOME/Library/LaunchAgents/com.example.TestApp.helper.plist" ]] || exit 1
	[[ -f "$HOME/Library/LaunchAgents/com.example.TestApplication.plist" ]] || exit 1
	[[ -f "$HOME/Library/LaunchAgents/com.thirdparty.TestApp-other.plist" ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "batch_uninstall_applications preview shows full related file list" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/inventory-fixture.XXXXXX")
    mkdir -p "$fixture_home/Applications/TestApp.app"
    mkdir -p "$fixture_home/Library/Application Support/TestApp"
    mkdir -p "$fixture_home/Library/Caches/TestApp"
    mkdir -p "$fixture_home/Library/Logs/TestApp"
    touch "$fixture_home/Library/Logs/TestApp/log1.log"
    touch "$fixture_home/Library/Logs/TestApp/log2.log"
    touch "$fixture_home/Library/Logs/TestApp/log3.log"
    touch "$fixture_home/Library/Logs/TestApp/log4.log"
    touch "$fixture_home/Library/Logs/TestApp/log5.log"
    touch "$fixture_home/Library/Logs/TestApp/log6.log"

    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
# Homebrew is present but owns no cask; the real brew is never consulted.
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
has_sensitive_data() { return 1; }
find_app_system_files() { return 0; }
find_app_files() {
    cat << LIST
$HOME/Library/Application Support/TestApp
$HOME/Library/Caches/TestApp
$HOME/Library/Logs/TestApp/log1.log
$HOME/Library/Logs/TestApp/log2.log
$HOME/Library/Logs/TestApp/log3.log
$HOME/Library/Logs/TestApp/log4.log
$HOME/Library/Logs/TestApp/log5.log
$HOME/Library/Logs/TestApp/log6.log
LIST
}

selected_apps=()
selected_apps+=("0|$HOME/Applications/TestApp.app|TestApp|com.example.TestApp|0|Never")
files_cleaned=0
total_items=0
total_size_cleaned=0

printf '\nq' | MOLE_TEST_MODE=1 batch_uninstall_applications
EOF

    [[ -s "$fixture_home/inventory.trace" ]] || { echo "$output"; return 1; }

    [ "$status" -eq 0 ]
    [[ "$output" == *"~/Library/Logs/TestApp/log6.log"* ]] || return 1
    [[ "$output" != *"more files"* ]]
}

@test "uninstall_persist_cache_file heals non-writable destination" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

src="$HOME/cache.src"
dst="$HOME/cache.dst"
printf 'fresh-data\n' > "$src"
printf 'stale-data\n' > "$dst"
chmod 0444 "$dst"
[[ ! -w "$dst" ]] || { echo "precondition: dst should be read-only" >&2; exit 1; }

uninstall_persist_cache_file "$src" "$dst"

[[ ! -e "$src" ]] || { echo "src should be gone" >&2; exit 1; }
[[ -f "$dst" ]] || { echo "dst missing" >&2; exit 1; }
grep -q 'fresh-data' "$dst" || { echo "dst not updated"; exit 1; }
EOF

    [ "$status" -eq 0 ]
}

@test "uninstall_persist_cache_file does not hang when mv would prompt (stdin closed)" {
    # Regression for #722: BSD mv without -f prompts on non-writable dst and
    # blocks reading stdin. The helper must close stdin and use -f.
    #
    # The hang detector uses a marker file rather than a PID-based watchdog:
    # PIDs get recycled quickly on CI and a stale `kill -9 $pid` can succeed
    # against an unrelated process, producing a false HANG. The marker
    # approach only cares about whether the helper itself completed.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

src="$HOME/snap.src"
dst="$HOME/snap.dst"
done_marker="$HOME/snap.done"
printf 'x\n' > "$src"
printf 'y\n' > "$dst"
chmod 0444 "$dst"

(
    printf 'n\nn\nn\n' | uninstall_persist_cache_file "$src" "$dst"
    : > "$done_marker"
) &
bgpid=$!

# Poll for completion marker for up to ~5s.
for _ in $(seq 1 50); do
    [[ -e "$done_marker" ]] && break
    sleep 0.1
done

if [[ ! -e "$done_marker" ]]; then
    kill -9 "$bgpid" 2>/dev/null || true
    echo HANG
fi
wait "$bgpid" 2>/dev/null || true
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"HANG"* ]]
}

@test "uninstall_persist_cache_file is a no-op when source is empty" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

src="$HOME/empty.src"
dst="$HOME/keep.dst"
: > "$src"
printf 'untouched\n' > "$dst"

uninstall_persist_cache_file "$src" "$dst"

[[ ! -e "$src" ]] || exit 1
grep -q 'untouched' "$dst" || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "cached uninstall metadata is rejected when the current bundle is protected" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

app_path="$HOME/Applications/Safari.app"
mkdir -p "$app_path/Contents"
cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.apple.Safari</string>
</dict>
</plist>
PLIST

if uninstall_resolve_eligible_bundle_id "$app_path" "com.example.cached" > /dev/null; then
    echo "protected app should not be eligible" >&2
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
}

@test "cached uninstall metadata is rejected when the app is background-only" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }

app_path="$HOME/Applications/Vendor/Helper.app"
mkdir -p "$app_path/Contents"
cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.example.Helper</string>
    <key>LSBackgroundOnly</key>
    <true/>
</dict>
</plist>
PLIST

if uninstall_resolve_eligible_bundle_id "$app_path" "com.example.Helper" > /dev/null; then
    echo "background-only app should not be eligible" >&2
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
}

@test "OneDrive Mac App Store bundle is eligible even when marked background-only" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }

app_path="$HOME/Applications/OneDrive.app"
mkdir -p "$app_path/Contents"
cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.microsoft.OneDrive-mac</string>
    <key>LSBackgroundOnly</key>
    <true/>
</dict>
</plist>
PLIST

result=$(uninstall_resolve_eligible_bundle_id "$app_path" "")
[[ "$result" == "com.microsoft.OneDrive-mac" ]] || {
    echo "unexpected bundle id: $result" >&2
    exit 1
}
EOF

    [ "$status" -eq 0 ]
}

@test "eligible uninstall metadata uses the current bundle id over stale cache" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"

app_path="$HOME/Applications/Plain.app"
mkdir -p "$app_path/Contents"
cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.example.Plain</string>
</dict>
</plist>
PLIST

result=$(uninstall_resolve_eligible_bundle_id "$app_path" "com.example.Stale")
[[ "$result" == "com.example.Plain" ]] || {
    echo "unexpected bundle id: $result" >&2
    exit 1
}
EOF

    [ "$status" -eq 0 ]
}

@test "safe_remove can remove a simple directory" {
    mkdir -p "$HOME/test_dir"
    touch "$HOME/test_dir/file.txt"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

safe_remove "$HOME/test_dir"
[[ ! -d "$HOME/test_dir" ]] || exit 1
EOF
    [ "$status" -eq 0 ]
}

@test "decode_file_list validates base64 encoding" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

valid_data=$(printf '/path/one
/path/two' | base64)
result=$(decode_file_list "$valid_data" "TestApp")
[[ -n "$result" ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "decode_file_list rejects invalid base64" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

if result=$(decode_file_list "not-valid-base64!!!" "TestApp" 2>/dev/null); then
    [[ -z "$result" ]] || exit 1
else
    true
fi
EOF

    [ "$status" -eq 0 ]
}

@test "decode_file_list rejects NUL bytes without an empty regex error" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

encoded=$(printf '/path/one\0/path/two' | base64 | tr -d '\n')
result=$(decode_file_list "$encoded" "TestApp" 2>&1)
[[ "$result" == *"contains null bytes"* ]] || exit 1
[[ "$result" != *"empty (sub)expression"* ]] || exit 1
[[ "$result" != *"/path/one"* ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "decode_file_list keeps non-UTF-8 paths under a UTF-8 locale" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" LC_ALL=en_US.UTF-8 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

encoded=$(printf '/Users/test/caf\xe9/data' | base64 | tr -d '\n')
result=$(decode_file_list "$encoded" "TestApp" 2>&1)
[[ "$result" != *"null bytes"* ]] || exit 1
[[ "$result" == "/Users/test/caf"*"/data" ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "login item helper discovery discards partial results and preserves cancellation" {
    local app="$HOME/Applications/PartialHelpers.app"
    local helper="$app/Contents/Library/LoginItems/Partial.app"
    mkdir -p "$helper/Contents"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APP="$app" HELPER="$helper" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

run_with_timeout() {
    shift
    if [[ "${1:-}" == "find" ]]; then
        printf '%s\0' "$HELPER"
        return 73
    fi
    "$@"
}
result=$(discover_login_item_helper_bundle_ids "$APP")
[[ -z "$result" ]] || exit 1

run_with_timeout() { return 130; }
rc=0
discover_login_item_helper_bundle_ids "$APP" > /dev/null || rc=$?
printf 'RC=%s\n' "$rc"
[[ $rc -eq 130 ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=130"* ]]
}

@test "bootout_login_item_helpers never touches the com.apple namespace" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

is_uninstall_dry_run() { return 1; }
run_with_timeout() { shift; "$@"; }
# The call site redirects launchctl to /dev/null, so trace to a file.
TRACE="$HOME/bootout.trace"
> "$TRACE"
launchctl() { echo "BOOTOUT:$2" >> "$TRACE"; }
export -f launchctl

# A third-party helper whose Info.plist claims an Apple label must be
# skipped; only the vendor helper may be booted out.
bootout_login_item_helpers "com.apple.Safari.helper
com.vendor.App-Helper"
cat "$TRACE"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"BOOTOUT:gui/$(id -u)/com.vendor.App-Helper"* ]] || return 1
    [[ "$output" != *"com.apple.Safari.helper"* ]] || return 1
}

@test "decode_bundle_id_list preserves login item helper ids" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

# Regression for App Cleaner 9 (#helper bootout): bundle ids are not paths,
# so routing them through decode_file_list blanked the list and skipped the
# launchctl bootout of the app's login item helpers.
helper_ids=$(printf 'com.nektony.App-Cleaner-SIIICn-UIHelper
com.nektony.App-Cleaner-SIIICn-Monitor' | base64)
result=$(decode_bundle_id_list "$helper_ids" "App Cleaner 9" 2>&1)
[[ "$result" == *"com.nektony.App-Cleaner-SIIICn-UIHelper"* ]] || exit 1
[[ "$result" == *"com.nektony.App-Cleaner-SIIICn-Monitor"* ]] || exit 1
[[ "$result" != *"Invalid path"* ]] || exit 1

# The execute path must decode helper ids with the id decoder, not the
# path decoder that rejects them.
grep -q 'decode_bundle_id_list "$encoded_login_item_helpers"' "$PROJECT_ROOT/lib/uninstall/batch.sh" || exit 1
if grep -q 'decode_file_list "$encoded_login_item_helpers"' "$PROJECT_ROOT/lib/uninstall/batch.sh"; then
    exit 1
fi
exit 0
EOF

    [ "$status" -eq 0 ]
}

@test "decode_bundle_id_list rejects NUL bytes without an empty regex error" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

encoded=$(printf 'com.example.App\0com.example.Helper' | base64 | tr -d '\n')
result=$(decode_bundle_id_list "$encoded" "TestApp" 2>&1)
[[ "$result" == *"contains null bytes"* ]] || exit 1
[[ "$result" != *"empty (sub)expression"* ]] || exit 1
[[ "$result" != *"com.example.App"* ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

# A bundle whose folder name is not its product name reaches the user as an
# unrecognizable string: #1520 reported almost uninstalling CapCut because Mole
# listed it as "VideoFusion-macOS" while Finder showed the Chinese name. The
# name Finder shows comes from Contents/Resources/<lang>.lproj/InfoPlist.strings.
_write_display_name_fixture() {
    local app_path="$1" dev_region="$2" base_name="$3"
    shift 3

    mkdir -p "$app_path/Contents/Resources"
    cat > "$app_path/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.fixture</string>
<key>CFBundleDevelopmentRegion</key><string>$dev_region</string>
<key>CFBundleDisplayName</key><string>$base_name</string>
<key>CFBundleName</key><string>$base_name</string>
</dict></plist>
PLIST

    local spec lproj value
    for spec in "$@"; do
        lproj="${spec%%=*}"
        value="${spec#*=}"
        mkdir -p "$app_path/Contents/Resources/$lproj.lproj"
        if [[ "$value" != "-" ]]; then
            printf '"CFBundleDisplayName" = "%s";\n' "$value" \
                > "$app_path/Contents/Resources/$lproj.lproj/InfoPlist.strings"
        fi
    done
}

_run_display_name_case() {
    local languages="$1" app_path="$2" app_name="$3"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" LANGS="$languages" \
        APP_PATH="$app_path" APP_NAME="$app_name" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
# bin/uninstall.sh freezes these as readonly while it is sourced: the user's
# locale before it forces C, the mdls budget, and the language list it reads
# from `defaults`. Feed each one where the script reads it.
unset LC_ALL LANG
export MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=3
defaults() { [[ -z "$LANGS" ]] || printf '%s\n' "$LANGS"; }
source "$PROJECT_ROOT/bin/uninstall.sh"
[[ "$MOLE_UNINSTALL_PREFERRED_LANGS" == "$LANGS" ]] || { echo "LANGS_NOT_APPLIED"; exit 1; }

# mdls only ever reports the on-disk file name for an app bundle, which is the
# string this behavior exists to replace. Stub it so the case cannot pass by
# accidentally agreeing with Spotlight.
run_with_timeout() {
    shift
    "$@"
}
mdls() { printf '%s\n' "$(basename "$APP_PATH")"; }

uninstall_resolve_display_name "$APP_PATH" "$APP_NAME"
EOF
}

@test "uninstall_resolve_display_name uses the bundle's localized name for the user's language (#1520)" {
    local app_path="$HOME/Applications/VideoFusion-macOS.app"
    _write_display_name_fixture "$app_path" "en" "VideoFusion-macOS" \
        "en=VideoFusion" "zh-Hans=剪映专业版"

    _run_display_name_case "$(printf 'zh-Hans-CN\nen-CN')" "$app_path" "VideoFusion-macOS.app"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "剪映专业版" ] || { echo "$output"; return 1; }

    _run_display_name_case "$(printf 'en-CN\nzh-Hans-CN')" "$app_path" "VideoFusion-macOS.app"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "VideoFusion" ] || { echo "$output"; return 1; }
}

# With Spotlight on, mdls answers a hidden bundle's file name; with it off it
# answers (null). Both must show the plist name, not ".Solo" (#1791).
@test "uninstall_resolve_display_name never shows a hidden bundle's file name (#1791)" {
    local app_path="$HOME/Applications/.Solo.app"
    _write_display_name_fixture "$app_path" "en" "Solo"

    _run_display_name_case "" "$app_path" ".Solo"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "Solo" ] || { echo "$output"; return 1; }
}

# The stop condition matters as much as the lookup. MiaoYan.app ships a Chinese
# override and no English one, so a search that kept walking the preference list
# would show a Chinese name to a user who asked for English.
@test "uninstall_resolve_display_name never falls through to an unrequested language (#1520)" {
    local app_path="$HOME/Applications/MiaoYan.app"
    _write_display_name_fixture "$app_path" "en" "MiaoYan" "Base=-" "zh-Hans=妙言"

    _run_display_name_case "$(printf 'en-CN\nzh-Hans-CN')" "$app_path" "MiaoYan.app"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "MiaoYan" ] || { echo "$output"; return 1; }

    _run_display_name_case "$(printf 'zh-Hans-CN\nen-CN')" "$app_path" "MiaoYan.app"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "妙言" ] || { echo "$output"; return 1; }
}

# WhatsApp ships its display name and every localized one as U+200E followed
# by "WhatsApp" (U+200F before the Arabic one). A terminal draws the mark as a
# blank cell, so the list showed " WhatsApp" with its row out of line. The name
# stays byte-identical where it is stored and matched; only rendering drops it.
@test "uninstall_resolve_display_name keeps the bundle's bytes, marks included" {
    local lrm=$'\xe2\x80\x8e' app_path="$HOME/Applications/WhatsApp.app"
    _write_display_name_fixture "$app_path" "en" "${lrm}WhatsApp" "en=${lrm}WhatsApp"

    _run_display_name_case "en-CN" "$app_path" "WhatsApp.app"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "${lrm}WhatsApp" ] || { printf '%s' "$output" | xxd; return 1; }
}

@test "uninstall rows render without the invisible marks WhatsApp puts before its name" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/app_selector.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
lrm=$'\xe2\x80\x8e' rlm=$'\xe2\x80\x8f' zwj=$'\xe2\x80\x8d' zwnj=$'\xe2\x80\x8c'
drain_pending_input() { :; }
tput() { echo 100; }
rows() {
    apps_data=("1700000000|/Applications/WhatsApp.app|$1|net.whatsapp.WhatsApp|240.9MB|2d ago|246681"
        "1700000001|/Applications/SingleFile.app|SingleFile|com.example.sf|6.0MB|2d ago|6144")
    selected_apps=()
    paginated_multi_select() { shift; printf '%s\n' "$@"; MOLE_SELECTION_RESULT=""; return 1; }
    select_apps_for_uninstall || true
}
# The marked name is the longest and past the 38-column minimum at this width,
# so the column width is measured from it too.
long="WhatsApp Desktop Messenger For Business Teams"
marked=$(rows "${lrm}${long}")
plain=$(rows "$long")
[[ "$marked" == "$plain" ]] || { printf 'marked:\n%s\nplain:\n%s\n' "$marked" "$plain"; exit 1; }
[[ "$(_uninstall_display_text "${rlm}واتساب")" == "واتساب" ]] || { echo "batch text kept the mark"; exit 1; }
mole_strip_invisible_marks kept "${lrm}${rlm}"
[[ "$kept" == "${lrm}${rlm}" ]] || { echo "a marks-only name rendered empty"; exit 1; }
mole_strip_invisible_marks kept "a${zwj}b${zwnj}c"
[[ "$kept" == "a${zwj}b${zwnj}c" ]] || { echo "ZWJ or ZWNJ dropped"; exit 1; }
printf 'rows-clean\n'
INNER
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *rows-clean* ]] || { echo "$output"; return 1; }
}

@test "the by-name list and the Selected table render without invisible marks" {
    run env NO_COLOR=1 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
start_uninstall_interactive_screen() { :; }
stop_uninstall_interactive_screen() { :; }
uninstall_abort() { printf 'ABORT:%s\n' "$*"; }
uninstall_app_inventory_fingerprint() { printf 'inventory\n'; }
drain_pending_input() { :; }
tput() { echo 100; }
row="1700000000|/Applications/WhatsApp.app|"$'\xe2\x80\x8e'"WhatsApp|net.whatsapp.WhatsApp|240.9MB|2d ago|246681"
scan_applications() { : > "$HOME/apps.list"; printf '%s\n' "$HOME/apps.list"; }
load_applications() { apps_data=("$row"); return 0; }
match_apps_by_name() { selected_apps=("$row"); }
select_apps_for_uninstall() { selected_apps=("$row"); return 0; }
batch_uninstall_applications() { printf 'BATCH_CALLED\n'; exit 0; }
printf '== by-name\n'
( main WhatsApp < /dev/null )
printf '== interactive\n'
( main < /dev/null )
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"1. WhatsApp"*"== interactive"*"WhatsApp"*"BATCH_CALLED"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *$'\xe2\x80\x8e'* ]] || { printf '%s' "$output" | xxd | grep -B1 -A1 'e280 8e\|e2 808e' | head; return 1; }
}

@test "uninstall Selected and Matched lists keep separator aligned across 10+ rows and omit leading pad below 10" {
    run env NO_COLOR=1 HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
log_operation_session_start() { :; }
show_uninstall_help() { :; }
hide_cursor() { :; }
show_cursor() { :; }
clear_screen() { :; }
start_uninstall_interactive_screen() { :; }
stop_uninstall_interactive_screen() { :; }
uninstall_abort() { printf 'ABORT:%s\n' "$*"; }
uninstall_app_inventory_fingerprint() { printf 'inventory\n'; }
drain_pending_input() { :; }
tput() { echo 100; }

rows12=(
    "1700000001|/Applications/App1.app|Stacklands|com.example.a1|0|4y ago|0"
    "1700000002|/Applications/App2.app|hallelujah|com.example.a2|36.1MB|3y ago|36966"
    "1700000003|/Applications/App3.app|豆包输入法|com.example.a3|321.6MB|6m ago|329318"
    "1700000004|/Applications/App4.app|App4|com.example.a4|1.0MB|1m ago|1024"
    "1700000005|/Applications/App5.app|App5|com.example.a5|1.0MB|1m ago|1024"
    "1700000006|/Applications/App6.app|App6|com.example.a6|1.0MB|1m ago|1024"
    "1700000007|/Applications/App7.app|App7|com.example.a7|1.0MB|1m ago|1024"
    "1700000008|/Applications/App8.app|App8|com.example.a8|1.0MB|1m ago|1024"
    "1700000009|/Applications/App9.app|Todos|com.example.a9|2.4MB|3m ago|2458"
    "1700000010|/Applications/App10.app|Syncthing|com.example.a10|74.3MB|3m ago|76083"
    "1700000011|/Applications/App11.app|水杉输入法|com.example.a11|479.6MB|1m ago|491110"
    "1700000012|/Applications/App12.app|Antinote|com.example.a12|26.7MB|1w ago|27340"
)
rows2=(
    "${rows12[0]}"
    "${rows12[1]}"
)

scan_applications() { : > "$HOME/apps.list"; printf '%s\n' "$HOME/apps.list"; }
load_applications() { apps_data=("${rows12[@]}"); return 0; }
batch_uninstall_applications() { :; }

match_apps_by_name() { selected_apps=("${rows2[@]}"); }
printf '== by-name-2\n'
( MOLE_UNINSTALL_FAILED_APPS=0; main Foo < /dev/null )

match_apps_by_name() { selected_apps=("${rows12[@]}"); }
printf '== by-name-12\n'
( MOLE_UNINSTALL_FAILED_APPS=0; main Foo < /dev/null )

select_apps_for_uninstall() { selected_apps=("${rows12[@]}"); return 0; }
batch_uninstall_applications() { exit 0; }
printf '== interactive-12\n'
( main < /dev/null )
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    python3 - "$output" << 'PY' || return 1
import sys
import unicodedata

text = sys.argv[1]

def disp_width(s):
    w = 0
    for ch in s:
        if unicodedata.combining(ch) or unicodedata.category(ch) == "Cf":
            continue
        w += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    return w

def extract_section(marker, count):
    lines = text.splitlines()
    start = lines.index(marker)
    # header line is start + 1 ("Matched ..." or "Selected ..."), rows follow
    rows = []
    for line in lines[start + 2:]:
        if not line.strip() or line.startswith("=="):
            break
        rows.append(line)
    assert len(rows) == count, f"{marker}: expected {count} rows, got {len(rows)}: {rows}"
    return rows

rows2 = extract_section("== by-name-2", 2)
assert rows2[0].startswith("1. "), f"expected unpadded '1. ' for 2 items, got {rows2[0]!r}"
assert rows2[1].startswith("2. "), f"expected unpadded '2. ' for 2 items, got {rows2[1]!r}"

for label in ("== by-name-12", "== interactive-12"):
    rows = extract_section(label, 12)
    assert rows[0].startswith(" 1. "), f"{label}: expected ' 1. ', got {rows[0]!r}"
    assert rows[8].startswith(" 9. "), f"{label}: expected ' 9. ', got {rows[8]!r}"
    assert rows[9].startswith("10. "), f"{label}: expected '10. ', got {rows[9]!r}"
    pipe_cols = {disp_width(r.split("|", 1)[0]) for r in rows}
    assert len(pipe_cols) == 1, f"{label}: misaligned '|' columns {pipe_cols} in {rows}"
PY
}

@test "name sort ignores the invisible mark before WhatsApp" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TERM="xterm-256color" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
read_key() { echo "ENTER"; }
lrm=$'\xe2\x80\x8e'
MOLE_SELECTION_RESULT=""
set +e
MOLE_MENU_FILTER_NAMES="zoom"$'\n'"${lrm}aardvark" MOLE_MENU_SORT_MODE=name MOLE_MENU_SORT_REVERSE=false \
    paginated_multi_select "T" "Zoom" "${lrm}Aardvark" > "$HOME/menu.out" 2> "$HOME/menu.err" < /dev/null
rc=$?
set -e
# ENTER picks the first row: the marked Aardvark, index 1, once the mark no
# longer sorts it after Zoom.
printf 'rc=%s picked=%s\n' "$rc" "${MOLE_SELECTION_RESULT:-}"
INNER
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"rc=0 picked=1"* ]] || { echo "$output"; return 1; }
}

@test "uninstall --list text NAME drops the invisible marks while UNINSTALL NAME and JSON keep them" {
    cat > "$HOME/list-case.sh" << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
is_homebrew_available() { return 1; }
scan_applications() { : > "$HOME/apps.list"; printf '%s\n' "$HOME/apps.list"; }
load_applications() {
    apps_data=("1700000000|/Applications/WhatsApp.app|"$'\xe2\x80\x8e'"WhatsApp|net.whatsapp.WhatsApp|240.9MB|2d ago|246681")
}
uninstall_list_apps
INNER
    # Text mode needs a terminal on stdout; a pty gives it one.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" python3 -I -c '
import os, subprocess, sys
master, slave = os.openpty()
proc = subprocess.Popen(sys.argv[1:], stdin=subprocess.DEVNULL, stdout=slave, stderr=slave)
os.close(slave)
out = b""
while True:
    try:
        chunk = os.read(master, 65536)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
sys.stdout.buffer.write(out)
sys.exit(proc.wait())
' /bin/bash --noprofile --norc "$HOME/list-case.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # NAME starts the row clean; UNINSTALL NAME keeps the bytes so a copied
    # value still matches exactly in `mo uninstall <name>`.
    local row
    row=$(printf '%s\n' "$output" | grep 'net.whatsapp.WhatsApp') || { echo "$output"; return 1; }
    [[ "$row" == "WhatsApp "*" net.whatsapp.WhatsApp "*$'\xe2\x80\x8e'"WhatsApp "* ]] || { printf '%s' "$row" | xxd; return 1; }

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc "$HOME/list-case.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *$'"name": "\xe2\x80\x8eWhatsApp"'* ]] || { echo "$output"; return 1; }
}

@test "uninstall_resolve_display_name keeps the unlocalized name without a language list (#1520)" {
    local app_path="$HOME/Applications/NoPrefs.app"
    _write_display_name_fixture "$app_path" "en" "NoPrefs Base" "zh-Hans=中文名"

    _run_display_name_case "" "$app_path" "NoPrefs.app"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "NoPrefs Base" ] || { echo "$output"; return 1; }
}

@test "uninstall_resolve_display_name keeps versioned app names when metadata is generic" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
# bin/uninstall.sh freezes the user's locale and language list as readonly
# while it is sourced; start both empty so no host setting reaches the case.
unset LC_ALL LANG
defaults() { return 1; }
source "$PROJECT_ROOT/bin/uninstall.sh"
[[ -z "$MOLE_UNINSTALL_PREFERRED_LANGS" ]] || { echo "HOST_LANGS_LEAKED"; exit 1; }

function run_with_timeout() {
    shift
    "$@"
}

function mdls() {
    echo "Xcode"
}

function plutil() {
    if [[ "$3" == *"Info.plist" ]]; then
        echo "Xcode"
        return 0
    fi
    return 1
}

app_path="$HOME/Applications/Xcode 16.4.app"
mkdir -p "$app_path/Contents"
touch "$app_path/Contents/Info.plist"

result=$(uninstall_resolve_display_name "$app_path" "Xcode 16.4.app")
[[ "$result" == "Xcode 16.4" ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "decode_file_list handles empty input" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

empty_data=$(printf '' | base64)
result=$(decode_file_list "$empty_data" "TestApp" 2>/dev/null) || true
[[ -z "$result" ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "decode_file_list rejects non-absolute paths" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

bad_data=$(printf 'relative/path' | base64)
if result=$(decode_file_list "$bad_data" "TestApp" 2>/dev/null); then
    [[ -z "$result" ]] || exit 1
else
    true
fi
EOF

    [ "$status" -eq 0 ]
}

@test "decode_file_list handles both BSD and GNU base64 formats" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

test_paths="/path/to/file1
/path/to/file2"

encoded_data=$(printf '%s' "$test_paths" | base64 | tr -d '\n')

result=$(decode_file_list "$encoded_data" "TestApp")

[[ "$result" == *"/path/to/file1"* ]] || exit 1
[[ "$result" == *"/path/to/file2"* ]] || exit 1

[[ -n "$result" ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "refresh_launch_services_after_uninstall compacts without forcing a domain re-registration" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

test_home="$HOME/launchservices-refresh-home"
mkdir -p "$test_home"
log_file="$test_home/lsregister-calls.log"
: > "$log_file"

get_lsregister_path() { echo "/bin/echo"; }
run_with_timeout() {
    local duration="$1"
    shift
    echo "CALL:$duration:$*" >> "$log_file"
    return 124
}

if refresh_launch_services_after_uninstall; then
    echo "RESULT:ok"
else
    echo "RESULT:fail"
fi

cat "$log_file"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"RESULT:ok"* ]] || return 1
    [[ "$output" == *"CALL:10:/bin/echo -gc"* ]] || return 1
    [[ "$output" != *" -r "* ]] || return 1
    [[ "$output" != *" -f "* ]] || return 1
    [[ "$output" != *" -domain "* ]] || return 1
    [ "$(printf '%s\n' "$output" | grep -c '^CALL:')" -eq 1 ] || return 1
}

@test "unregister_app_bundle accepts mixed-case app suffixes only in real mode" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

test_home="$HOME/launchservices-unregister-home"
mkdir -p "$test_home/Upper.APP" "$test_home/Plain.bundle"
log_file="$test_home/lsregister-calls.log"
: > "$log_file"

get_lsregister_path() { echo "/bin/echo"; }
run_with_timeout() {
    local duration="$1"
    shift
    echo "CALL:$duration:$*" >> "$log_file"
}

MOLE_DRY_RUN=0 unregister_app_bundle "$test_home/Upper.APP"
MOLE_DRY_RUN=0 unregister_app_bundle "$test_home/Plain.bundle"
MOLE_DRY_RUN=1 unregister_app_bundle "$test_home/Upper.APP"
cat "$log_file"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"CALL:5:/bin/echo -u $HOME/launchservices-unregister-home/Upper.APP"* ]] || return 1
    [ "$(printf '%s\n' "$output" | grep -c '^CALL:')" -eq 1 ]
}

@test "_uninstall_localized_bundle_name skips CFBundleDevelopmentRegion plutil without Base.lproj" {
    local lproj_home="$HOME/lazy-lproj-home"
    rm -rf "$lproj_home"
    mkdir -p "$lproj_home/NoBase.app/Contents/Resources/en.lproj" \
        "$lproj_home/OnlyBase.app/Contents/Resources/Base.lproj"
    : > "$lproj_home/NoBase.app/Contents/Info.plist"
    : > "$lproj_home/OnlyBase.app/Contents/Info.plist"
    : > "$lproj_home/NoBase.app/Contents/Resources/en.lproj/InfoPlist.strings"
    : > "$lproj_home/OnlyBase.app/Contents/Resources/Base.lproj/InfoPlist.strings"

    local trace="$lproj_home/plutil.trace"
    : > "$trace"
    run env HOME="$lproj_home" PROJECT_ROOT="$PROJECT_ROOT" TRACE="$trace" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
defaults() { printf '(\n    "en-US"\n)\n'; }
export -f defaults
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/uninstall.sh"
plutil() {
    printf 'PLUTIL:%s\n' "$*" >> "$TRACE"
    case "$*" in
        *"NoBase.app/Contents/Resources/en.lproj/InfoPlist.strings"*)
            printf 'NoBase Localized'
            ;;
        *"OnlyBase.app/Contents/Info.plist"*)
            printf 'English'
            ;;
        *"OnlyBase.app/Contents/Resources/Base.lproj/InfoPlist.strings"*)
            printf 'OnlyBase Localized'
            ;;
        *)
            return 1
            ;;
    esac
}
printf 'NO_BASE=%s\n' "$(_uninstall_localized_bundle_name "$HOME/NoBase.app")"
printf 'ONLY_BASE=%s\n' "$(_uninstall_localized_bundle_name "$HOME/OnlyBase.app")"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"NO_BASE=NoBase Localized"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"ONLY_BASE=OnlyBase Localized"* ]] || { echo "$output"; return 1; }
    ! grep -q "NoBase.app/Contents/Info.plist" "$trace" || { cat "$trace"; return 1; }
    grep -q "OnlyBase.app/Contents/Info.plist" "$trace" || { cat "$trace"; return 1; }
    rm -rf "$lproj_home"
}

@test "_scan_resolve_uncached honors <=8GiB get_optimal_parallel_jobs cap of 4" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
export MOLE_CPU_CORES_CACHE=2
export MOLE_MEM_BYTES_CACHE=6442450944
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/uninstall.sh"
printf 'JOBS=%s\n' "$(get_optimal_parallel_jobs io)"
# Verify _scan_resolve_uncached does not clamp max_parallel up to 8.
fn_body=$(declare -f _scan_resolve_uncached)
[[ "$fn_body" != *"max_parallel=8"* ]] || { echo "unexpected floor 8"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"JOBS=4"* ]] || { echo "$output"; return 1; }
}

