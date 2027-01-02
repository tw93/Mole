#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home apps-module

    # Prevent AppleScript permission dialogs during tests
    MOLE_TEST_MODE=1
    export MOLE_TEST_MODE

    mkdir -p "$HOME"
}

teardown_file() {
    mole_test_teardown_home
}

run_claude_leftovers() {
    local fixture="$HOME/desktop-$1"
    mkdir -p "$fixture"
    run env HOME="$fixture" PROJECT_ROOT="$PROJECT_ROOT" APP_STATE="$1" MOLE_DRY_RUN=1 NO_COLOR=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
_MOLE_BUNDLE_RESOLVER_APP_ROOTS=("$HOME/Applications")
note_activity() { :; }
run_with_timeout() {
    shift
    case "$1" in
        lsappinfo) return 0 ;;
        mdfind)
            if [[ "$APP_STATE" == unknown ]]; then return 124; fi
            if [[ "$*" == *com.apple.finder* ]]; then
                echo /System/Library/CoreServices/Finder.app
            elif [[ "$APP_STATE" == installed ]]; then
                echo "$HOME/Applications/.staged/Renamed.app"
            elif [[ "$APP_STATE" == indexed ]]; then
                echo "$HOME/Applications/Renamed.app"
            fi
            ;;
        /usr/bin/find)
            [[ "$APP_STATE" != indexed ]] || return 130
            command "$@"
            ;;
        *) command "$@" ;;
    esac
}
ps() { printf '%s\n' 'PID PPID COMM ARGS' '1 0 launchd /sbin/launchd'; }
pgrep() { return 1; }
local_fixture="$HOME/Library/Preferences/com.anthropic.claudefordesktop.plist"
mkdir -p "${local_fixture%/*}" "$HOME/.claude"
printf 'desktop\n' > "$local_fixture"
printf 'independent\n' > "$HOME/.claude/settings.json"
if [[ "$APP_STATE" == installed || "$APP_STATE" == indexed ]]; then
    app="$HOME/Applications/Renamed.app/Contents"
    mkdir -p "$app/MacOS"
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string com.anthropic.ClaudeForDesktop' \
        -c 'Add :CFBundlePackageType string APPL' -c 'Add :CFBundleExecutable string Desktop' "$app/Info.plist" >/dev/null
    printf '#!/bin/bash\nexit 0\n' > "$app/MacOS/Desktop"
    chmod +x "$app/MacOS/Desktop"
    mkdir -p "$HOME/Applications/.staged"
    cp -R "${app%/Contents}" "$HOME/Applications/.staged/"
fi
_MOLE_CLAUDE_REVIEW_ROOTS=()
_MOLE_CLAUDE_APP="" _MOLE_CLAUDE_ROOT_STAMP=""
prepare_claude_desktop_cleanup
report_claude_desktop_leftovers
if [[ "$APP_STATE" == installed || "$APP_STATE" == indexed ]]; then
    [[ -n "$_MOLE_CLAUDE_APP" ]] || exit 1
else
    prepare_clean_preview_file
    mkdir -p "$HOME/Library/Caches"
    touch -t 202001010000 "$local_fixture"
    clean_orphaned_app_data
    [[ "$files_cleaned:$total_items:$total_size_cleaned:$whitelist_skipped_count" == 0:0:0:0 ]] || exit 1
    [[ ! -s "$CLEAN_PREVIEW_LEDGER_FILE" ]] || exit 1
fi
[[ "$(cat "$local_fixture")" == desktop && "$(cat "$HOME/.claude/settings.json")" == independent ]]
EOF
}

@test "Claude Desktop installed bundle suppresses leftovers review (#2794)" {
    local state
    for state in installed indexed; do
        run_claude_leftovers "$state"
        [[ "$status" -eq 0 && "$output" != *"Review only"* ]] || { echo "$output"; return 1; }
    done
}

@test "Claude Desktop removed lists existing exact paths without cleanup (#2794)" {
    run_claude_leftovers removed
    [[ "$status" -eq 0 && "$output" == *"Claude Desktop leftovers · Review only"* ]] || return 1
    [[ "$(printf '%s\n' "$output" | sed -n '/^    ~/p')" == '    ~/Library/Preferences/com.anthropic.claudefordesktop.plist' ]]
}

@test "Claude Desktop unknown status suppresses review and cleanup (#2794)" {
    run_claude_leftovers unknown
    [[ "$status" -eq 0 && "$output" != *"Review only"* ]]
}

@test "clean_ds_store_tree reports dry-run summary" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true NO_COLOR= /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
start_inline_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
get_file_size() { echo $((2 * 1024 * 1024 * 1024)); }
bytes_to_human() { echo "2.15GB"; }
files_cleaned=0
total_size_cleaned=0
total_items=0
mkdir -p "$HOME/test_ds"
touch "$HOME/test_ds/.DS_Store"
clean_ds_store_tree "$HOME/test_ds" "DS test"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"DS test"* ]] || return 1
    [[ "$output" == *$'\033[0;33m○\033[0m'* ]]
}

@test "clean_ds_store_tree uses green for successful cleanups" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false NO_COLOR= /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
start_inline_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
get_file_size() { echo 512; }
bytes_to_human() { echo "512B"; }
files_cleaned=0
total_size_cleaned=0
total_items=0
mkdir -p "$HOME/test_ds"
touch "$HOME/test_ds/.DS_Store"
clean_ds_store_tree "$HOME/test_ds" "DS test"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"DS test"* ]] || return 1
    [[ "$output" == *$'\033[0;32m✓\033[0m'* ]]
}

@test "scan_installed_apps uses cache when fresh" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
mkdir -p "$HOME/.cache/mole"
printf '%s\n%s\n' "com.example.App" "$INSTALLED_APPS_CACHE_COMPLETE_MARKER" > "$HOME/.cache/mole/installed_apps_cache"
get_file_mtime() { date +%s; }
debug_log() { :; }
create_temp_dir() { echo "UNEXPECTED_SCAN"; return 1; }
scan_installed_apps "$HOME/installed.txt"
cat "$HOME/installed.txt"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == "com.example.App" ]] || return 1
    [[ "$output" != *"UNEXPECTED_SCAN"* ]] || return 1
    [[ "$output" != *"mole-installed-apps-cache"* ]]
}

@test "scan_installed_apps fails closed when a complete cache cannot reach scan output" {
    run env HOME="$HOME/cache-output-failure" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

mkdir -p "$HOME/.cache/mole" "$HOME/installed-output"
printf '%s\n%s\n' "com.example.App" "$INSTALLED_APPS_CACHE_COMPLETE_MARKER" > "$HOME/.cache/mole/installed_apps_cache"
get_file_mtime() { date +%s; }
debug_log() { :; }
scan_status=0
scan_installed_apps "$HOME/installed-output" || scan_status=$?
[[ $scan_status -ne 0 ]]
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "scan_installed_apps rejects the previous complete-cache schema and finds the installed app" {
    run env HOME="$HOME/unmarked-cache" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

mkdir -p "$HOME/.cache/mole" "$HOME/Applications/Present.app/Contents"
printf '%s\n%s\n' "com.example.Missing" "# mole-installed-apps-cache:v2:complete" > "$HOME/.cache/mole/installed_apps_cache"
cat > "$HOME/Applications/Present.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.Present</string>
</dict></plist>
PLIST
get_file_mtime() { date +%s; }
debug_log() { :; }
scan_installed_apps "$HOME/installed.txt"
grep -Fx "com.example.Present" "$HOME/installed.txt"
if grep -Fx "com.example.Missing" "$HOME/installed.txt"; then
    exit 1
fi
printf 'CACHE_SCHEMA_REBUILT:com.example.Present\n'
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"com.example.Present"* ]] || return 1
    [[ "$output" != *"com.example.Missing"* ]]
}

@test "scan_installed_apps rejects a cache timestamp from the future" {
    run env HOME="$HOME/future-cache" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

mkdir -p "$HOME/.cache/mole" "$HOME/Applications/FuturePresent.app/Contents"
printf '%s\n%s\n' "com.example.FutureStale" "$INSTALLED_APPS_CACHE_COMPLETE_MARKER" > "$HOME/.cache/mole/installed_apps_cache"
cat > "$HOME/Applications/FuturePresent.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.FuturePresent</string>
</dict></plist>
PLIST
get_file_mtime() { echo $(( $(date +%s) + 60 )); }
debug_log() { :; }
scan_installed_apps "$HOME/installed.txt"
grep -Fx "com.example.FuturePresent" "$HOME/installed.txt"
if grep -Fx "com.example.FutureStale" "$HOME/installed.txt"; then
    exit 1
fi
printf 'FUTURE_CACHE_REBUILT:com.example.FuturePresent\n'
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"com.example.FuturePresent"* ]] || return 1
    [[ "$output" != *"com.example.FutureStale"* ]]
}

@test "scan_installed_apps ignores same-directory staging files" {
    run env HOME="$HOME/staged-cache" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

mkdir -p "$HOME/.cache/mole" "$HOME/Applications/StagePresent.app/Contents"
printf '%s\n%s\n' "com.example.PartialStage" "$INSTALLED_APPS_CACHE_COMPLETE_MARKER" > "$HOME/.cache/mole/installed_apps_cache.tmp.interrupted"
cat > "$HOME/Applications/StagePresent.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.StagePresent</string>
</dict></plist>
PLIST
debug_log() { :; }
scan_installed_apps "$HOME/installed.txt"
grep -Fx "com.example.StagePresent" "$HOME/installed.txt"
if grep -Fx "com.example.PartialStage" "$HOME/installed.txt"; then
    exit 1
fi
printf 'STAGED_CACHE_IGNORED:com.example.StagePresent\n'
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"com.example.StagePresent"* ]] || return 1
    [[ "$output" != *"com.example.PartialStage"* ]]
}

@test "scan_installed_apps keeps the previous complete cache when publish fails" {
    run env HOME="$HOME/publish-failure" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

cache_file="$HOME/.cache/mole/installed_apps_cache"
mkdir -p "$(dirname "$cache_file")" "$HOME/Applications/CurrentScan.app/Contents"
printf '%s\n%s\n' "com.example.Previous" "$INSTALLED_APPS_CACHE_COMPLETE_MARKER" > "$cache_file"
cat > "$HOME/Applications/CurrentScan.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.CurrentScan</string>
</dict></plist>
PLIST
get_file_mtime() { echo 0; }
debug_log() { :; }
mv() { return 73; }

scan_installed_apps "$HOME/installed.txt"
grep -Fx "com.example.CurrentScan" "$HOME/installed.txt"
grep -Fx "com.example.Previous" "$cache_file"
[[ "$(tail -n 1 "$cache_file")" == "$INSTALLED_APPS_CACHE_COMPLETE_MARKER" ]] || exit 1
if find "$(dirname "$cache_file")" -maxdepth 1 -name 'installed_apps_cache.tmp.*' -print -quit | grep -q .; then
    exit 1
fi
printf 'PUBLISH_FAILURE_CURRENT:com.example.CurrentScan\n'
printf 'PUBLISH_FAILURE_PREVIOUS:com.example.Previous\n'
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"com.example.CurrentScan"* ]] || return 1
    [[ "$output" == *"com.example.Previous"* ]]
}

@test "scan_installed_apps fails closed when a discovered app has no readable bundle id" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

# HOME is shared across tests in this file; drop any cache a prior test wrote
# so this one exercises a real scan rather than reading a stale cache.
rm -f "$HOME/.cache/mole/installed_apps_cache"

# A plist that cannot be parsed at all. This is the case that has to fail
# closed: the app may well have a CFBundleIdentifier that simply could not be
# read, and leaving that id out of the installed list is what turns a live
# app's data into an apparent orphan. A plist that parses and merely lacks the
# key is a different thing and is covered by its own test, since a bundle with
# no id owns no bundle-id-named leftovers and cannot be mistaken for one.
mkdir -p "$HOME/Applications/FakeApp.app/Contents"
printf 'not a property list at all' > "$HOME/Applications/FakeApp.app/Contents/Info.plist"

# Create a valid .app alongside it
mkdir -p "$HOME/Applications/GoodApp.app/Contents"
cat > "$HOME/Applications/GoodApp.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.example.GoodApp</string>
</dict>
</plist>
PLIST

debug_log() { :; }
scan_status=0
scan_installed_apps "$HOME/installed.txt" || scan_status=$?
[[ $scan_status -ne 0 ]] || exit 1
[[ ! -e "$HOME/.cache/mole/installed_apps_cache" ]] || exit 1
printf 'APP_METADATA_FAILURE_CLOSED\n'
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"APP_METADATA_FAILURE_CLOSED"* ]] || return 1
}

@test "scan_installed_apps fails closed when every running-app probe fails" {
    local scan_home="$HOME/running-probe-failure"
    rm -rf "$scan_home"
    mkdir -p "$scan_home"

    run env HOME="$scan_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

app_path="$HOME/Applications/ProbeApp.app"
mkdir -p "$app_path/Contents" "$HOME/stub-bin"
cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.ProbeApp</string>
</dict></plist>
PLIST

cat > "$HOME/stub-bin/find" <<'SH'
#!/bin/sh
if [ "${1:-}" = "$HOME/Applications" ]; then
    printf '%s\0' "$HOME/Applications/ProbeApp.app"
fi
exit 0
SH
for command_name in osascript lsappinfo; do
    cat > "$HOME/stub-bin/$command_name" <<'SH'
#!/bin/sh
exit 64
SH
done
chmod +x "$HOME/stub-bin/find" "$HOME/stub-bin/osascript" "$HOME/stub-bin/lsappinfo"
export PATH="$HOME/stub-bin:/usr/bin:/bin"

debug_log() { :; }
scan_status=0
scan_installed_apps "$HOME/installed.txt" || scan_status=$?
[[ $scan_status -ne 0 ]] || exit 1
[[ ! -e "$HOME/.cache/mole/installed_apps_cache" ]] || exit 1
printf 'AUXILIARY_PROBE_FAILURE_CLOSED\n'
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"AUXILIARY_PROBE_FAILURE_CLOSED"* ]] || return 1
}

@test "scan_installed_apps keeps find traversal options before predicates" {
    rm -f "$HOME/.cache/mole/installed_apps_cache"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

stub_dir="$HOME/stub-bin"
mkdir -p "$stub_dir" "$HOME/Applications/Ordered.app/Contents"
cat > "$stub_dir/find" <<'SH'
#!/bin/sh
root="$1"
shift
case "$root" in
    "$HOME/Library/LaunchAgents" | "/Library/LaunchAgents") exit 0 ;;
esac
if [ "${1:-}" != "-maxdepth" ] ||
    [ "${2:-}" != "3" ] ||
    [ "${3:-}" != "-iname" ] ||
    [ "${4:-}" != "*.app" ] ||
    [ "${5:-}" != "(" ] ||
    [ "${6:-} ${7:-} ${8:-} ${9:-} ${10:-} ${11:-} ${12:-}" != "-type d -o -type l ) -print0" ]; then
    exit 64
fi

if [ "$root" = "$HOME/Applications" ]; then
    printf '%s\0' "$HOME/Applications/Ordered.app"
fi
SH
chmod +x "$stub_dir/find"

cat > "$HOME/Applications/Ordered.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.example.Ordered</string>
</dict>
</plist>
PLIST

debug_log() { :; }
export PATH="$stub_dir:$PATH"
scan_installed_apps "$HOME/installed.txt"
cat "$HOME/installed.txt"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"com.example.Ordered"* ]]
}

@test "scan_installed_apps aggregates LaunchAgent bundle names without scratch paths" {
    run env HOME="$HOME/agent-scan" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

mkdir -p "$HOME/Applications/AgentOwner.app/Contents" "$HOME/Library/LaunchAgents"
cat > "$HOME/Applications/AgentOwner.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.AgentOwner</string>
</dict></plist>
PLIST
touch "$HOME/Library/LaunchAgents/com.example.Agent.plist"
debug_log() { :; }

scan_installed_apps "$HOME/installed.txt"
grep -qFx 'com.example.AgentOwner' "$HOME/installed.txt"
grep -qFx 'com.example.Agent' "$HOME/installed.txt"
if grep -qF '/Library/LaunchAgents/com.example.Agent.plist' "$HOME/installed.txt"; then
    exit 1
fi
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# Writes a LaunchAgent plist into $AGENT_DIR: $1 label, $2 Program ("" for
# none), then the ProgramArguments strings.
_write_launch_agent_fixture() {
    local label="$1" program="$2"
    shift 2
    {
        printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
            '<plist version="1.0"><dict>' "<key>Label</key><string>$label</string>"
        [[ -z "$program" ]] || printf '<key>Program</key><string>%s</string>\n' "$program"
        if [[ $# -gt 0 ]]; then
            printf '%s\n' '<key>ProgramArguments</key><array>'
            printf '<string>%s</string>\n' "$@"
            printf '%s\n' '</array>'
        fi
        printf '%s\n' '</dict></plist>'
    } > "$AGENT_DIR/$label.plist"
}

# Runs scan_installed_apps under the fixture HOME $1; the rest are extra env
# assignments. MOLE_TEST_PREAMBLE names a file sourced before the scan.
# Judging shares MOLE_TIMEOUT_MEDIUM_PROBE_SEC as its wall-clock budget, and
# past it agents keep their claim, so a loaded CI runner kept claims a fixture
# expected dropped. The helper gives a wide budget; a caller's own value wins.
_scan_launch_agent_claims() {
    local agent_home="$1"
    shift
    run env HOME="$agent_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 \
        MOLE_TIMEOUT_MEDIUM_PROBE_SEC=60 "$@" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
debug_log() { :; }
[[ -z "${MOLE_TEST_PREAMBLE:-}" ]] || source "$MOLE_TEST_PREAMBLE"
scan_installed_apps "$HOME/installed.txt"
cat "$HOME/installed.txt"
EOF
}

# Usage: _assert_launch_agent_claims "$output" keep|drop label...
_assert_launch_agent_claims() {
    local claims="$1" mode="$2" label=""
    shift 2
    for label in "$@"; do
        if grep -qFx "$label" <<< "$claims"; then
            [[ "$mode" == keep ]] || { echo "dead agent still claims $label"; grep -F com.example <<< "$claims"; return 1; }
        else
            [[ "$mode" == drop ]] || { echo "lost claim $label"; grep -F com.example <<< "$claims"; return 1; }
        fi
    done
}

@test "scan_installed_apps judges Program and never ProgramArguments while the Program key exists" {
    local agent_home="$HOME/agent-program"
    rm -rf "$agent_home"
    mkdir -p "$agent_home/Library/LaunchAgents"
    local AGENT_DIR="$agent_home/Library/LaunchAgents" gone="$agent_home/old/agent"
    _write_launch_agent_fixture com.example.noprogram "" "$gone" --run
    _write_launch_agent_fixture com.example.programescaped "$agent_home/opt/a&amp;b/agent" "$gone" --run
    local label value
    for label in programempty programarray; do
        value='<string></string>'
        [[ "$label" != programarray ]] || value="<array><string>$gone</string></array>"
        printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict>' \
            "<key>Label</key><string>com.example.$label</string>" "<key>Program</key>$value" \
            "<key>ProgramArguments</key><array><string>$gone</string></array>" '</dict></plist>' \
            > "$AGENT_DIR/com.example.$label.plist"
    done

    _scan_launch_agent_claims "$agent_home"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _assert_launch_agent_claims "$output" drop com.example.noprogram
    _assert_launch_agent_claims "$output" keep com.example.programescaped com.example.programempty \
        com.example.programarray
}

@test "scan_installed_apps compares /Volumes and the prompting folders however the path is spelled" {
    local agent_home="$HOME/agent-spelling"
    rm -rf "$agent_home"
    mkdir -p "$agent_home/Library/LaunchAgents"
    local AGENT_DIR="$agent_home/Library/LaunchAgents" upper_home=""
    upper_home=$(tr '[:lower:]' '[:upper:]' <<< "$agent_home")
    _write_launch_agent_fixture com.example.control "$agent_home/opt/gone"
    _write_launch_agent_fixture com.example.volumeslower "/volumes/MoleTestNoSuchDisk-$$/bin/agent"
    _write_launch_agent_fixture com.example.firmvolumes "/System/Volumes/Data/Volumes/MoleTestNoSuchDisk-$$/bin/agent"
    _write_launch_agent_fixture com.example.nofollowvolumes "/.nofollow/Volumes/MoleTestNoSuchDisk-$$/bin/agent"
    _write_launch_agent_fixture com.example.resolvevolumes "/.resolve/1/Volumes/MoleTestNoSuchDisk-$$/bin/agent"
    _write_launch_agent_fixture com.example.firmdocuments "/System/Volumes/Data$agent_home/Documents/gone/agent"
    _write_launch_agent_fixture com.example.lowerdocuments "$agent_home/documents/gone/agent"
    _write_launch_agent_fixture com.example.upperhome "$upper_home/DOWNLOADS/gone/agent"

    _scan_launch_agent_claims "$agent_home"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _assert_launch_agent_claims "$output" drop com.example.control
    _assert_launch_agent_claims "$output" keep com.example.nofollowvolumes com.example.resolvevolumes
    _assert_launch_agent_claims "$output" keep com.example.volumeslower com.example.firmvolumes \
        com.example.firmdocuments com.example.lowerdocuments com.example.upperhome

    _write_launch_agent_fixture com.example.slashhome "$agent_home/Documents/gone/agent"
    rm -f "$agent_home/.cache/mole/installed_apps_cache"
    _scan_launch_agent_claims "$agent_home/"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _assert_launch_agent_claims "$output" keep com.example.slashhome
}

@test "scan_installed_apps proves a LaunchAgent path missing by its errno, not by test -e" {
    local agent_home="$HOME/agent-errno"
    [[ ! -d "$agent_home" ]] || chmod -R u+rwx "$agent_home"
    rm -rf "$agent_home"
    mkdir -p "$agent_home/Library/LaunchAgents" "$agent_home/Library/Mail/V10" "$agent_home/listless"
    printf '#!/bin/sh\n' > "$agent_home/Library/Mail/V10/agent"
    chmod +x "$agent_home/Library/Mail/V10/agent"
    local AGENT_DIR="$agent_home/Library/LaunchAgents"
    _write_launch_agent_fixture com.example.control "$agent_home/opt/gone"
    _write_launch_agent_fixture com.example.listless "$agent_home/listless/gone/agent"
    chmod 311 "$agent_home/listless"
    _scan_launch_agent_claims "$agent_home"
    chmod 755 "$agent_home/listless"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _assert_launch_agent_claims "$output" drop com.example.control
    _assert_launch_agent_claims "$output" keep com.example.listless

    # A stat probe that times out (a stale NFS or autofs path) keeps the claim.
    rm -f "$agent_home/.cache/mole/installed_apps_cache"
    _write_launch_agent_fixture com.example.slowprobe "$agent_home/slow/gone/agent"
    cat > "$agent_home/preamble.sh" <<'SH'
run_with_timeout() {
    shift
    case " $* " in *" /usr/bin/stat -f %N "*) return 124 ;; esac
    "$@"
}
SH
    _scan_launch_agent_claims "$agent_home" MOLE_TEST_PREAMBLE="$agent_home/preamble.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _assert_launch_agent_claims "$output" keep com.example.slowprobe com.example.control

    # A lookup the sandbox denies (as TCC does) is EPERM, not ENOENT.
    if ! command -v sandbox-exec > /dev/null 2>&1 ||
        ! sandbox-exec -p '(version 1)(allow default)' /usr/bin/true 2> /dev/null; then
        skip "sandbox-exec unavailable"
    fi
    rm -f "$agent_home/.cache/mole/installed_apps_cache"
    _write_launch_agent_fixture com.example.denied "$agent_home/Library/Mail/V10/agent"
    printf '(version 1)\n(allow default)\n(deny file-read-metadata file-read-data (subpath "%s"))\n' \
        "$agent_home/Library/Mail/V10" > "$agent_home/deny.sb"
    run sandbox-exec -f "$agent_home/deny.sb" env HOME="$agent_home" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
debug_log() { :; }
scan_installed_apps "$HOME/installed.txt"
cat "$HOME/installed.txt"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _assert_launch_agent_claims "$output" keep com.example.denied
}

@test "scan_installed_apps keeps the claim of a LaunchAgent under a configured mount point" {
    local agent_home="$HOME/agent-mounts"
    [[ ! -d "$agent_home" ]] || chmod -R u+rwx "$agent_home"
    rm -rf "$agent_home"
    mkdir -p "$agent_home/Library/LaunchAgents" "$agent_home/etc"
    local AGENT_DIR="$agent_home/Library/LaunchAgents" etc="$agent_home/etc"
    printf '# comment\nUUID=1 %s apfs rw\nLABEL=2 %s hfs rw\nLABEL=3 none hfs rw,noauto\n' \
        "$agent_home/mnt/disk" "$agent_home/mnt/my\\040disk" > "$etc/fstab"
    printf '+auto_master\n%s\tauto_home\t-nobrowse\n/-\t-static\n/-\t%s\n' \
        "$agent_home/auto/home" "$etc/auto_direct" > "$etc/auto_master"
    printf '%s\tnas:/export\n' "$agent_home/direct/share" > "$etc/auto_direct"
    cat > "$agent_home/preamble.sh" <<SH
_mole_launch_agent_mount_config_files() {
    printf '%s\n' "fstab $etc/fstab" "master $etc/auto_master"
}
SH
    _write_launch_agent_fixture com.example.control "$agent_home/opt/gone"
    _write_launch_agent_fixture com.example.fstabdisk "$agent_home/mnt/disk/bin/agent"
    _write_launch_agent_fixture com.example.fstabspace "$agent_home/mnt/my disk/bin/agent"
    _write_launch_agent_fixture com.example.masterpoint "$agent_home/auto/home/me/agent"
    _write_launch_agent_fixture com.example.directmap "$agent_home/direct/share/agent"

    _scan_launch_agent_claims "$agent_home" MOLE_TEST_PREAMBLE="$agent_home/preamble.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _assert_launch_agent_claims "$output" drop com.example.control
    _assert_launch_agent_claims "$output" keep com.example.fstabdisk com.example.fstabspace \
        com.example.masterpoint com.example.directmap

    rm -f "$agent_home/.cache/mole/installed_apps_cache"
    chmod 000 "$etc/auto_direct"
    _scan_launch_agent_claims "$agent_home" MOLE_TEST_PREAMBLE="$agent_home/preamble.sh"
    chmod 644 "$etc/auto_direct"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _assert_launch_agent_claims "$output" keep com.example.control
}

@test "scan_installed_apps judges an interpreter's script only past options it knows" {
    local agent_home="$HOME/agent-options"
    rm -rf "$agent_home"
    mkdir -p "$agent_home/Library/LaunchAgents" "$agent_home/opt/bin" "$agent_home/opt/Live.app"
    local AGENT_DIR="$agent_home/Library/LaunchAgents" opt="$agent_home/opt" tool=""
    for tool in sh bash zsh fish python python3 ruby perl osascript java node npm uv; do
        printf '#!/bin/sh\n' > "$opt/bin/$tool"
        chmod +x "$opt/bin/$tool"
    done
    printf '#!/bin/sh\n' > "$opt/live.sh"
    local bin="$opt/bin" missing="$agent_home/Library/Logs/missing"

    # Not understood: an unknown option, stdin, inline code or a module comes
    # first, so a missing value or argument is never judged as the script.
    _write_launch_agent_fixture com.example.noderedirect "" "$bin/node" --redirect-warnings "$missing" "$opt/live.sh"
    _write_launch_agent_fixture com.example.fishout "" "$bin/fish" -o "$missing" "$opt/live.sh"
    _write_launch_agent_fixture com.example.npmcache "" "$bin/npm" --cache "$missing" run start
    # macOS env accepts -iu as -i followed by -u and its operand.
    _write_launch_agent_fixture com.example.envcluster "" /usr/bin/env -iu "$missing" "$bin/node" "$opt/live.sh"
    _write_launch_agent_fixture com.example.envdash "" /usr/bin/env -- -S/env "$missing=1" /usr/bin/true
    _write_launch_agent_fixture com.example.envassign "" /usr/bin/env NAME=value -S/env "$missing=1" /usr/bin/true
    _write_launch_agent_fixture com.example.envdasheq "" /usr/bin/env -- -S=x /usr/bin/env "$missing=1" /usr/bin/true
    _write_launch_agent_fixture com.example.envassigneq "" /usr/bin/env NAME=value -S=x /usr/bin/env "$missing=1" /usr/bin/true
    _write_launch_agent_fixture com.example.envnested "" /usr/bin/env /usr/bin/env "$missing=1" /usr/bin/true
    _write_launch_agent_fixture com.example.envunknown "" /usr/bin/env --argv0 "$missing" "$bin/node" "$opt/live.sh"
    _write_launch_agent_fixture com.example.envsplitquote "" /usr/bin/env -S "'$missing" "$opt/live.sh"
    _write_launch_agent_fixture com.example.uvcache "" /usr/bin/env uv --cache-dir "$missing" run "$opt/live.sh"
    _write_launch_agent_fixture com.example.bashstdin "" "$bin/bash" -s "$missing"
    _write_launch_agent_fixture com.example.pythondash "" "$bin/python3" - "$missing"
    _write_launch_agent_fixture com.example.perlcode "" "$bin/perl" -E '/x/ and print'
    _write_launch_agent_fixture com.example.pythonmodule "" "$bin/python3" -m "$missing"
    _write_launch_agent_fixture com.example.pythonmodulearg "" "$bin/python3" -m runpy "$missing"
    _write_launch_agent_fixture com.example.bashcluster "" "$bin/bash" -lc "$missing"
    _write_launch_agent_fixture com.example.openunknown "" /usr/bin/open -X "$opt/Missing.app"
    _write_launch_agent_fixture com.example.openargs "" /usr/bin/open -e --args "$missing"
    # node's --name=value forms that run inline code or a package script: the
    # path after them is an argument to that code, never the script.
    _write_launch_agent_fixture com.example.nodeevaleq "" "$bin/node" --eval='setInterval(()=>{},1e3)' "$missing"
    _write_launch_agent_fixture com.example.nodeprinteq "" "$bin/node" --print=1 "$missing"
    _write_launch_agent_fixture com.example.noderuneq "" "$bin/node" --run=start "$missing"
    _write_launch_agent_fixture com.example.nodeunknowneq "" "$bin/node" --some-future-flag=x "$missing"

    # Understood: a known value option skips its value and a known flag is
    # passed, so the gone script behind them drops the claim.
    local -a dropped=()
    local n=0
    _drop_case() {
        n=$((n + 1))
        _write_launch_agent_fixture "com.example.known$n" "" "$@" "$opt/gone$n"
        dropped+=("com.example.known$n")
    }
    _drop_case "$bin/sh" -o x
    _drop_case "$bin/sh" --rcfile x
    _drop_case "$bin/bash" -O x
    _drop_case "$bin/bash" --init-file x
    _drop_case "$bin/zsh" +o x
    _drop_case "$bin/zsh" -o x
    _drop_case "$bin/fish" -C x
    _drop_case "$bin/fish" --init-command x
    _drop_case "$bin/python" -X x
    _drop_case "$bin/python" -W x
    _drop_case "$bin/python3" --check-hash-based-pycs x
    _drop_case "$bin/python3" -X x
    _drop_case "$bin/ruby" -I x
    _drop_case "$bin/ruby" -r x
    _drop_case "$bin/perl" -I x
    _drop_case "$bin/osascript" -l x
    _drop_case "$bin/osascript" -s x
    _drop_case "$bin/java" -cp x -jar
    _drop_case "$bin/java" --module-path x -jar
    _drop_case "$bin/node" --require x
    _drop_case "$bin/node" --env-file x
    _drop_case "$bin/bash" -lx --noprofile
    _drop_case "$bin/fish" --no-config
    _drop_case "$bin/python3" -uB
    _drop_case "$bin/ruby" -w
    _drop_case "$bin/perl" -wT
    _drop_case "$bin/java" -Xmx1g -Dkey=value -jar
    _drop_case "$bin/node" --no-warnings --max-old-space-size=64
    _drop_case /usr/bin/open -n -g -a
    _drop_case /usr/bin/env -i --

    _scan_launch_agent_claims "$agent_home"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _assert_launch_agent_claims "$output" keep com.example.envnested com.example.envdasheq com.example.envassigneq \
        com.example.envdash com.example.envassign com.example.noderedirect com.example.fishout \
        com.example.envcluster com.example.envunknown com.example.envsplitquote \
        com.example.npmcache com.example.uvcache com.example.bashstdin com.example.pythondash \
        com.example.perlcode com.example.pythonmodule com.example.pythonmodulearg \
        com.example.bashcluster com.example.openunknown com.example.openargs \
        com.example.nodeevaleq com.example.nodeprinteq com.example.noderuneq com.example.nodeunknowneq
    _assert_launch_agent_claims "$output" drop "${dropped[@]}"
}

@test "scan_installed_apps keeps multi-line values, env -S and agents past the judging budget" {
    local agent_home="$HOME/agent-guards"
    rm -rf "$agent_home"
    mkdir -p "$agent_home/Library/LaunchAgents"
    local AGENT_DIR="$agent_home/Library/LaunchAgents" gone="$agent_home/opt/gone"
    _write_launch_agent_fixture com.example.control "$gone"
    _write_launch_agent_fixture com.example.multiline "" /bin/sh $'-x\n' "$gone.sh"
    _write_launch_agent_fixture com.example.envsplit "" /usr/bin/env -S "$gone arg"

    _scan_launch_agent_claims "$agent_home"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _assert_launch_agent_claims "$output" drop com.example.control
    _assert_launch_agent_claims "$output" keep com.example.multiline com.example.envsplit

    # A zero budget judges nothing, so even the dead control keeps its claim.
    rm -f "$agent_home/.cache/mole/installed_apps_cache"
    _scan_launch_agent_claims "$agent_home" MOLE_TIMEOUT_MEDIUM_PROBE_SEC=0
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    _assert_launch_agent_claims "$output" keep com.example.control
}

@test "scan_installed_apps drops the claim of a LaunchAgent whose job provably cannot run" {
    local agent_home="$HOME/agent-dead"
    rm -rf "$agent_home"
    mkdir -p "$agent_home/Library/LaunchAgents" "$agent_home/opt/bin" "$agent_home/opt/Live.app"
    printf '#!/bin/sh\n' > "$agent_home/opt/bin/live"
    chmod +x "$agent_home/opt/bin/live"
    printf '#!/bin/sh\n' > "$agent_home/opt/live.sh"
    local opt="$agent_home/opt"

    local AGENT_DIR="$agent_home/Library/LaunchAgents"
    _write_launch_agent_fixture com.example.live "$opt/bin/live"
    _write_launch_agent_fixture com.example.goneprogram "$opt/bin/gone"
    _write_launch_agent_fixture com.example.goneargv0 "" "$opt/bin/gone" --flag
    _write_launch_agent_fixture com.example.openmissing "" /usr/bin/open -a "$opt/Missing.app"
    _write_launch_agent_fixture com.example.openlive "" /usr/bin/open -n --stdout "$opt/gone.log" "$opt/Live.app"
    _write_launch_agent_fixture com.example.scriptgone "" /bin/sh "$opt/gone.sh"
    _write_launch_agent_fixture com.example.scriptlive "" /bin/bash --rcfile "$opt/gone.rc" "$opt/live.sh"
    _write_launch_agent_fixture com.example.envgone "" /usr/bin/env -u NAME node "$opt/gone.js"

    run env HOME="$agent_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
debug_log() { :; }
scan_installed_apps "$HOME/installed.txt"
cat "$HOME/installed.txt"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local label
    for label in com.example.live com.example.openlive com.example.scriptlive; do
        grep -qFx "$label" <<< "$output" || { echo "missing live claim $label"; grep -F com.example <<< "$output"; return 1; }
    done
    for label in com.example.goneprogram com.example.goneargv0 com.example.openmissing \
        com.example.scriptgone com.example.envgone; do
        if grep -qFx "$label" <<< "$output"; then
            echo "dead agent still claims $label"
            grep -F com.example <<< "$output"
            return 1
        fi
    done
}

@test "scan_installed_apps keeps the claim of a LaunchAgent it cannot prove dead" {
    local agent_home="$HOME/agent-doubt"
    [[ ! -d "$agent_home" ]] || chmod -R u+rwx "$agent_home"
    rm -rf "$agent_home"
    mkdir -p "$agent_home/Library/LaunchAgents" "$agent_home/locked/inner"

    local AGENT_DIR="$agent_home/Library/LaunchAgents"
    _write_launch_agent_fixture com.example.bare "mole-test-no-such-tool"
    _write_launch_agent_fixture com.example.relative "" "bin/agent"
    _write_launch_agent_fixture com.example.volumes "/Volumes/MoleTestNoSuchDisk-$$/bin/agent"
    _write_launch_agent_fixture com.example.inline "" /bin/zsh -lc "$agent_home/gone.sh"
    _write_launch_agent_fixture com.example.documents "$agent_home/Documents/gone/agent"
    _write_launch_agent_fixture com.example.locked "$agent_home/locked/inner/agent"
    _write_launch_agent_fixture com.example.dotted "$agent_home/gone/../Documents/agent"
    ln -s "$agent_home/nowhere" "$agent_home/link"
    _write_launch_agent_fixture com.example.linked "$agent_home/link/agent"
    _write_launch_agent_fixture com.example.escaped "$agent_home/a&amp;b/agent"
    : > "$agent_home/Library/LaunchAgents/com.example.empty.plist"
    printf 'not a plist' > "$agent_home/Library/LaunchAgents/com.example.malformed.plist"
    _write_launch_agent_fixture com.example.unreadable "$agent_home/gone"
    chmod 000 "$agent_home/Library/LaunchAgents/com.example.unreadable.plist"
    chmod 000 "$agent_home/locked"

    run env HOME="$agent_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
debug_log() { :; }
scan_installed_apps "$HOME/installed.txt"
cat "$HOME/installed.txt"
EOF
    chmod 755 "$agent_home/locked"
    chmod 644 "$agent_home/Library/LaunchAgents/com.example.unreadable.plist"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local label
    for label in com.example.bare com.example.relative com.example.volumes \
        com.example.inline com.example.documents com.example.locked com.example.dotted \
        com.example.linked com.example.escaped com.example.empty com.example.malformed \
        com.example.unreadable; do
        grep -qFx "$label" <<< "$output" || { echo "lost claim $label"; grep -F com.example <<< "$output"; return 1; }
    done
}

@test "scan_installed_apps fails closed when scan result aggregation fails" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

rm -f "$HOME/.cache/mole/installed_apps_cache"
stub_dir="$HOME/stub-bin-aggregation"
mkdir -p "$stub_dir" "$HOME/Applications"
cat > "$stub_dir/find" <<'SH'
#!/bin/sh
exit 0
SH
cat > "$stub_dir/lsappinfo" <<'SH'
#!/bin/sh
exit 0
SH
chmod +x "$stub_dir/find" "$stub_dir/lsappinfo"
export PATH="$stub_dir:$PATH"

aggregate_failure_seen="$HOME/aggregate-failure-seen"
cat() {
    local input
    for input in "$@"; do
        case "$input" in
            */apps_*.txt)
                : > "$aggregate_failure_seen"
                return 73
                ;;
        esac
    done
    command cat "$@"
}
debug_log() { :; }

scan_status=0
scan_installed_apps "$HOME/installed.txt" || scan_status=$?
[[ -e "$aggregate_failure_seen" ]] || exit 1
[[ $scan_status -ne 0 ]] || exit 1
printf 'AGGREGATION_FAILED_CLOSED\n'
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"AGGREGATION_FAILED_CLOSED"* ]] || return 1
}

@test "scan_installed_apps leaves tracked scratch cleanup to the temp registry (#1313)" {
    local scan_home="$HOME/registry-scan"
    rm -rf "$scan_home"
    mkdir -p "$scan_home"

    run env HOME="$scan_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

mkdir -p "$HOME/mole-tmp"
export TMPDIR="$HOME/mole-tmp"

source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

rm -f "$HOME/.cache/mole/installed_apps_cache"

stub_dir="$HOME/stub-bin-registry"
mkdir -p "$stub_dir"
cat > "$stub_dir/find" <<'SH'
#!/bin/sh
exit 0
SH
cat > "$stub_dir/lsappinfo" <<'SH'
#!/bin/sh
exit 0
SH
chmod +x "$stub_dir/find" "$stub_dir/lsappinfo"
export PATH="$stub_dir:$PATH"

remove_calls="$HOME/safe-remove-calls"
: > "$remove_calls"
safe_remove() {
    printf '%s\n' "$1" >> "$remove_calls"
    return 1
}
debug_log() {
    printf 'DEBUG:%s\n' "$*"
}

scan_installed_apps "$HOME/installed.txt"

[[ -s "$MOLE_TEMP_REGISTRY_FILE" ]] || exit 1
scan_tmp_dir=$(head -n 1 "$MOLE_TEMP_REGISTRY_FILE")
[[ -d "$scan_tmp_dir" ]] || exit 1
[[ ! -s "$remove_calls" ]] || exit 1

outside_file="$HOME/outside-temp-root"
touch "$outside_file"
cleanup_temp_files

[[ ! -e "$scan_tmp_dir" ]] || exit 1
[[ -e "$outside_file" ]] || exit 1
printf 'REGISTRY_CLEANUP_OK\n'
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"DEBUG:Scanned 0 unique applications"* ]] || return 1
    [[ "$output" == *"REGISTRY_CLEANUP_OK"* ]] || return 1
}

@test "clean_orphaned_app_data fails closed when the installed app scan fails" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

mkdir -p "$HOME/Library/Caches/com.example.LiveApp"
touch -t "$(/bin/date -v-31d +%Y%m%d%H%M.%S)" "$HOME/Library/Caches/com.example.LiveApp"

scan_installed_apps() {
    : > "$1"
    return 1
}
mdfind() { return 0; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { printf '1\n'; }
safe_clean() {
    : > "$HOME/safe-clean-called"
    return 0
}
start_section_spinner() { :; }
stop_section_spinner() { :; }

set +e
clean_orphaned_app_data
rc=$?
set -e

[[ $rc -eq 0 ]] || exit 1
[[ ! -e "$HOME/safe-clean-called" ]] || exit 1
printf 'SCAN_FAILURE_CLOSED\n'
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Skipped: Unable to scan installed applications"* ]] || return 1
    [[ "$output" == *"SCAN_FAILURE_CLOSED"* ]]
}

@test "clean_orphaned_app_data fails closed when an app directory find fails" {
    local scan_home="$HOME/find-failure-scan"
    rm -rf "$scan_home"
    mkdir -p "$scan_home"

    run env HOME="$scan_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

mkdir -p "$HOME/Applications/LiveApp.app" \
    "$HOME/Applications/Partial.app/Contents" \
    "$HOME/Library/Caches/com.example.LiveApp"
touch -t "$(/bin/date -v-31d +%Y%m%d%H%M.%S)" "$HOME/Library/Caches/com.example.LiveApp"
rm -f "$HOME/.cache/mole/installed_apps_cache"

cat > "$HOME/Applications/Partial.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.example.Partial</string>
</dict>
</plist>
PLIST

stub_dir="$HOME/stub-bin-find-failure"
mkdir -p "$stub_dir"
cat > "$stub_dir/find" <<'SH'
#!/bin/sh
if [ "${1:-}" = "$HOME/Applications" ]; then
    exit 64
fi
if [ "${1:-}" = "/Applications" ]; then
    printf '%s\0' "$HOME/Applications/Partial.app"
fi
exit 0
SH
cat > "$stub_dir/lsappinfo" <<'SH'
#!/bin/sh
exit 0
SH
chmod +x "$stub_dir/find" "$stub_dir/lsappinfo"
export PATH="$stub_dir:$PATH"

mdfind() { return 0; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { printf '1\n'; }
safe_clean() {
    : > "$HOME/safe-clean-called"
    return 0
}
start_section_spinner() { :; }
stop_section_spinner() { :; }

set +e
clean_orphaned_app_data
rc=$?
set -e

[[ $rc -eq 0 ]] || exit 1
[[ ! -e "$HOME/safe-clean-called" ]] || exit 1
[[ ! -e "$HOME/.cache/mole/installed_apps_cache" ]] || exit 1
printf 'APP_DIRECTORY_SCAN_FAILURE_CLOSED\n'
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Skipped: Unable to scan installed applications"* ]] || return 1
    [[ "$output" == *"APP_DIRECTORY_SCAN_FAILURE_CLOSED"* ]]
}

@test "clean_orphaned_app_data skips gracefully under errexit and names the unreadable bundle" {
    local scan_home="$HOME/errexit-scan"
    rm -rf "$scan_home"
    mkdir -p "$scan_home"

    run env HOME="$scan_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MO_DEBUG=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

mkdir -p "$HOME/Applications/Broken.app/Contents" \
    "$HOME/Library/Caches/com.example.LiveApp"
touch -t "$(/bin/date -v-31d +%Y%m%d%H%M.%S)" "$HOME/Library/Caches/com.example.LiveApp"
rm -f "$HOME/.cache/mole/installed_apps_cache"

stub_dir="$HOME/stub-bin-errexit-scan"
mkdir -p "$stub_dir"
cat > "$stub_dir/find" <<'SH'
#!/bin/sh
if [ "${1:-}" = "$HOME/Applications" ]; then
    printf '%s\0' "$HOME/Applications/Broken.app"
fi
exit 0
SH
cat > "$stub_dir/lsappinfo" <<'SH'
#!/bin/sh
exit 0
SH
chmod +x "$stub_dir/find" "$stub_dir/lsappinfo"
export PATH="$stub_dir:$PATH"

mdfind() { return 0; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { printf '1\n'; }
safe_clean() {
    : > "$HOME/safe-clean-called"
    return 0
}
start_section_spinner() { :; }
stop_section_spinner() { :; }

# No set +e wrapper: the production section window is the only reason a bare
# scan failure did not abort before this change, and a future caller outside
# that window must still reach the graceful skip.
clean_orphaned_app_data

[[ ! -e "$HOME/safe-clean-called" ]] || exit 1
printf 'ERREXIT_SCAN_FAILURE_CLOSED\n'
EOF

    [ "$status" -eq 0 ]
    # The full path, home shortened, is what lets the user find a bundle that
    # lives outside /Applications, such as a Caskroom staging copy. --debug
    # lists every failing path, not just the first.
    [[ "$output" == *"Skipped: Unable to scan installed applications (~/Applications/Broken.app)"* ]] || return 1
    [[ "$output" != *"(Broken.app)"* ]] || return 1
    [[ "$output" == *"Unreadable application bundle: $scan_home/Applications/Broken.app"* ]] || return 1
    [[ "$output" == *"ERREXIT_SCAN_FAILURE_CLOSED"* ]]
}

@test "clean_orphaned_app_data renders hostile unreadable bundle names as inert text" {
    local scan_home="$HOME/control-name-scan"
    rm -rf "$scan_home"
    mkdir -p "$scan_home"

    run env HOME="$scan_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 NO_COLOR=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

bad_name=$'Bad\\033[2J-\033[2J.app'
mkdir -p "$HOME/Applications/$bad_name/Contents" \
    "$HOME/Library/Caches/com.example.LiveApp"
touch -t "$(/bin/date -v-31d +%Y%m%d%H%M.%S)" "$HOME/Library/Caches/com.example.LiveApp"

stub_dir="$HOME/stub-bin-control-name"
mkdir -p "$stub_dir"
cat > "$stub_dir/find" <<'SH'
#!/bin/sh
if [ "${1:-}" = "$HOME/Applications" ]; then
    printf '%s\0' "$HOME/Applications/$BAD_APP_NAME"
fi
exit 0
SH
cat > "$stub_dir/lsappinfo" <<'SH'
#!/bin/sh
exit 0
SH
chmod +x "$stub_dir/find" "$stub_dir/lsappinfo"
export BAD_APP_NAME="$bad_name"
export PATH="$stub_dir:$PATH"

mdfind() { return 0; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { printf '1\n'; }
safe_clean() { echo "UNEXPECTED_CLEAN"; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
debug_log() { printf 'DEBUG:%s\n' "$*"; }

clean_orphaned_app_data
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *'Bad\033[2J-'* ]] || return 1
    [[ "$output" != *$'\033[2J'* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]]
}

@test "is_bundle_orphaned returns true for old uninstalled bundle" {
    # Spotlight has no app for this bundle id; the real index is never read.
    mole_test_fake_command mdfind
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
should_protect_data() { return 1; }
mkdir -p "$HOME/old"
touch -t 202001010000 "$HOME/old"
if is_bundle_orphaned "com.example.Old" "$HOME/old" "$HOME/installed.txt"; then
    echo "orphan"
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"orphan"* ]]
}

@test "is_bundle_orphaned keeps the app when mdfind times out (#1584)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
should_protect_data() { return 1; }
: > "$HOME/installed.txt"
mkdir -p "$HOME/old"
touch -t 202001010000 "$HOME/old"
run_with_timeout() {
    case "$2" in
        mdfind) : > "$HOME/mdfind-timed-out"; return 124 ;;
    esac
    shift
    "$@"
}
rc=0
is_bundle_orphaned "com.example.Old" "$HOME/old" "$HOME/installed.txt" || rc=$?
printf 'RC=%s\n' "$rc"
[[ -e "$HOME/mdfind-timed-out" ]] && echo MDFIND
rm -f "$HOME/mdfind-timed-out"
if [[ $rc -eq 0 ]]; then
    echo ORPHAN
else
    echo KEEP
fi
run_with_timeout() { shift; "$@"; }
mdfind() { echo ""; return 0; }
rc=0
is_bundle_orphaned "com.example.Old" "$HOME/old" "$HOME/installed.txt" || rc=$?
printf 'RETRY_RC=%s\n' "$rc"
if [[ $rc -eq 0 ]]; then
    echo RETRY_ORPHAN
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"MDFIND"* ]] || return 1
    [[ "$output" == *"KEEP"* ]] || return 1
    [[ "$output" != *$'\nORPHAN'* ]] || return 1
    [[ "$output" == *"RETRY_ORPHAN"* ]] || return 1
}

@test "is_bundle_orphaned still cancels on interrupt (#1584)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
should_protect_data() { return 1; }
: > "$HOME/installed.txt"
mkdir -p "$HOME/old"
touch -t 202001010000 "$HOME/old"
run_with_timeout() {
    case "$2" in
        mdfind) : > "$HOME/mdfind-interrupted"; return 130 ;;
    esac
    shift
    "$@"
}
rc=0
is_bundle_orphaned "com.example.Old" "$HOME/old" "$HOME/installed.txt" || rc=$?
printf 'RC=%s\n' "$rc"
[[ -e "$HOME/mdfind-interrupted" ]] && echo MDFIND
rm -f "$HOME/mdfind-interrupted"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"MDFIND"* ]] || return 1
    [[ "$output" == *"RC=130"* ]]
}

@test "is_bundle_orphaned reads the age of the files inside the directory" {
    # Spotlight has no app for this bundle id; the real index is never read.
    mole_test_fake_command mdfind
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
should_protect_data() { return 1; }
trap '/bin/chmod -R u+rwx "$HOME/orphan-age" 2> /dev/null || true' EXIT

target="$HOME/orphan-age/com.example.Old"
mkdir -p "$target/nested"
echo data > "$target/nested/.hidden"
: > "$HOME/orphan-age/installed.txt"
age_all() { find "$target" -exec touch -t 202001010000 {} +; }
probe() {
    local rc=0
    is_bundle_orphaned "com.example.Old" "$target" "$HOME/orphan-age/installed.txt" || rc=$?
    echo "$1=$rc"
}

age_all
probe OLD

echo more >> "$target/nested/.hidden"
touch -t 202001010000 "$target/nested" "$target"
probe WRITTEN

age_all
touch -t "$(/bin/date -v-29d +%Y%m%d%H%M.%S)" "$target/nested/.hidden"
probe TWENTY_NINE_DAYS

touch -t "$(/bin/date -v-31d +%Y%m%d%H%M.%S)" "$target/nested/.hidden"
probe THIRTY_ONE_DAYS

chmod 444 "$target/nested"
probe UNSEARCHABLE
chmod 755 "$target/nested"

mkdir "$target/unreadable"
touch -t 202001010000 "$target/unreadable" "$target"
chmod 000 "$target/unreadable"
probe UNREADABLE
chmod 755 "$target/unreadable"

touch -t 202001010000 "$target/unreadable" "$target"
/bin/chmod +a "$(id -un) deny search" "$target/unreadable"
probe ACL_DENIED
/bin/chmod -a "$(id -un) deny search" "$target/unreadable"
rmdir "$target/unreadable"
touch -t 202001010000 "$target"

_ORPHAN_AGE_WALK_BUDGET_LEFT=0
probe BUDGET_SPENT
printf '#!/bin/sh\nsleep 1\n' > "$HOME/orphan-age/find-slow"
chmod 755 "$HOME/orphan-age/find-slow"
FIND_BSD="$HOME/orphan-age/find-slow"
_ORPHAN_AGE_WALK_BUDGET_LEFT=5
probe SLOW_WALK
echo "BUDGET_AFTER_SLOW_WALK=$_ORPHAN_AGE_WALK_BUDGET_LEFT"
unset _ORPHAN_AGE_WALK_BUDGET_LEFT

for walk_status in 1 124 130; do
    printf '#!/bin/sh\nexit %s\n' "$walk_status" > "$HOME/orphan-age/find-stub"
    chmod 755 "$HOME/orphan-age/find-stub"
    FIND_BSD="$HOME/orphan-age/find-stub"
    probe "WALK_$walk_status"
done
rm -rf "$HOME/orphan-age"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"OLD=0"* ]] || return 1
    [[ "$output" == *"WRITTEN=1"* ]] || return 1
    [[ "$output" == *"TWENTY_NINE_DAYS=1"* ]] || return 1
    [[ "$output" == *"THIRTY_ONE_DAYS=0"* ]] || return 1
    [[ "$output" == *"UNSEARCHABLE=1"* ]] || return 1
    [[ "$output" == *"UNREADABLE=1"* ]] || return 1
    [[ "$output" == *"ACL_DENIED=1"* ]] || return 1
    [[ "$output" == *"BUDGET_SPENT=1"* ]] || return 1
    [[ "$output" != *"BUDGET_AFTER_SLOW_WALK=5"* ]] || return 1
    [[ "$output" == *"BUDGET_AFTER_SLOW_WALK="* ]] || return 1
    [[ "$output" == *"WALK_1=1"* ]] || return 1
    [[ "$output" == *"WALK_124=1"* ]] || return 1
    [[ "$output" == *"WALK_130=130"* ]]
}

@test "clean_orphaned_app_data size timeout skips that leftover and continues (#1584)" {
    local test_home="$HOME/orphan-size-timeout"
    rm -rf "$test_home"
    mkdir -p "$test_home"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

scan_installed_apps() { : > "$1"; }
is_claude_vm_bundle_orphaned() { return 1; }
is_bundle_orphaned() { return 0; }
is_path_whitelisted() { return 1; }
note_activity() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
debug_log() { :; }
orphan_cleanup_candidate_snapshot() {
    _ORPHAN_CANDIDATE_IDENTITY="id:$1"
    _ORPHAN_CANDIDATE_PARENT="$(dirname "$1")"
    _ORPHAN_CANDIDATE_PARENT_ID="p"
    _ORPHAN_CANDIDATE_TARGET_ID="t"
    return 0
}
# Pin eligibility: the real guard walks /Applications via
# bundle_has_installed_app, and a 5s deadline fail-closes as "installed"
# on a loaded CI Mac, so neither leftover would reach the sink.
orphan_cleanup_candidate_still_eligible() { return 0; }
bundle_has_installed_app() { return 1; }
get_path_size_kb() {
    if [[ "$1" == *com.example.slow* ]]; then
        echo "SLOW_SIZED" >&2
        return 124
    fi
    echo 12
}
safe_clean() {
    printf 'CLEANED:%s\n' "$(basename "$1")"
    rm -rf "$1"
    return 0
}
safe_clean_guarded() {
    local guard="$1"
    shift
    "$guard" "$1" || return $?
    safe_clean "$@"
}
mkdir -p "$HOME/Library/Caches/com.example.slow" "$HOME/Library/Caches/com.example.fast"
touch -t 200001010000 "$HOME/Library/Caches/com.example.slow" "$HOME/Library/Caches/com.example.fast"
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_orphaned_app_data
printf 'STATUS=0\n'
if [[ -d "$HOME/Library/Caches/com.example.slow" ]]; then
    echo KEPT_SLOW
fi
if [[ ! -d "$HOME/Library/Caches/com.example.fast" ]]; then
    echo REMOVED_FAST
fi
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SLOW_SIZED"* ]] || return 1
    [[ "$output" == *"CLEANED:com.example.fast"* ]] || return 1
    [[ "$output" == *"KEPT_SLOW"* ]] || return 1
    [[ "$output" == *"REMOVED_FAST"* ]] || return 1
    [[ "$output" != *"CLEANED:com.example.slow"* ]] || return 1
}

@test "clean_orphaned_app_data leftover sink timeout still cancels (#1584)" {
    local test_home="$HOME/orphan-sink-timeout"
    rm -rf "$test_home"
    mkdir -p "$test_home"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

scan_installed_apps() { : > "$1"; }
is_claude_vm_bundle_orphaned() { return 1; }
is_bundle_orphaned() { return 0; }
is_path_whitelisted() { return 1; }
note_activity() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
debug_log() { :; }
orphan_cleanup_candidate_snapshot() {
    _ORPHAN_CANDIDATE_IDENTITY="id:$1"
    _ORPHAN_CANDIDATE_PARENT="$(dirname "$1")"
    _ORPHAN_CANDIDATE_PARENT_ID="p"
    _ORPHAN_CANDIDATE_TARGET_ID="t"
    return 0
}
orphan_cleanup_candidate_still_eligible() { return 0; }
bundle_has_installed_app() { return 1; }
get_path_size_kb() { echo 12; }
safe_clean() {
    printf 'CLEANED:%s\n' "$(basename "$1")"
    return 0
}
safe_clean_guarded() {
    local guard="$1"
    shift
    "$guard" "$1" || return $?
    if [[ "$1" == *com.example.first* ]]; then
        echo SINK_TIMEOUT
        return 124
    fi
    safe_clean "$@"
}
mkdir -p "$HOME/Library/Caches/com.example.first" "$HOME/Library/Caches/com.example.second"
files_cleaned=0
total_size_cleaned=0
total_items=0
set +e
clean_orphaned_app_data
rc=$?
set -e
printf 'RC=%s\n' "$rc"
if [[ -d "$HOME/Library/Caches/com.example.second" ]]; then
    echo KEPT_SECOND
fi
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SINK_TIMEOUT"* ]] || return 1
    [[ "$output" == *"RC=124"* ]] || return 1
    [[ "$output" == *"KEPT_SECOND"* ]] || return 1
    [[ "$output" != *"CLEANED:com.example.second"* ]] || return 1
}

@test "clean_orphaned_app_data skips when no permission" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
rm -rf "$HOME/Library/Caches"
clean_orphaned_app_data
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"No permission"* ]]
}

@test "clean_orphaned_app_data handles paths with spaces correctly" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

# Mock scan_installed_apps - return empty (no installed apps)
scan_installed_apps() {
    : > "$1"
}

# Mock mdfind to return empty (no app found)
mdfind() {
    return 0
}

# Ensure local function mock works even if timeout/gtimeout is installed
run_with_timeout() { shift; "$@"; }

# Mock safe_clean (normally from bin/clean.sh)
safe_clean() {
    rm -rf "$1"
    return 0
}
bundle_has_installed_app() { return 1; }
safe_clean_guarded() {
    local guard="$1"
    shift
    "$guard" "$1" || return $?
    safe_clean "$@"
}

# Create required Library structure for permission check
mkdir -p "$HOME/Library/Caches"

# Create test structure with spaces in path (old modification time: 31 days ago)
mkdir -p "$HOME/Library/Saved Application State/com.test.orphan.savedState"
# Create a file with some content so directory size > 0
echo "test data" > "$HOME/Library/Saved Application State/com.test.orphan.savedState/data.plist"
# Set modification time to 31 days ago (older than 30-day threshold)
find "$HOME/Library/Saved Application State/com.test.orphan.savedState" -exec touch -t "$(/bin/date -v-31d +%Y%m%d%H%M.%S 2>/dev/null || date -d '31 days ago' +%Y%m%d%H%M.%S)" {} +

# Disable spinner for test
start_section_spinner() { :; }
stop_section_spinner() { :; }

# Run cleanup
clean_orphaned_app_data

# Verify path with spaces was handled correctly (not split into multiple paths)
if [[ -d "$HOME/Library/Saved Application State/com.test.orphan.savedState" ]]; then
    echo "ERROR: Orphaned savedState not deleted"
    exit 1
else
    echo "SUCCESS: Orphaned savedState deleted correctly"
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"SUCCESS"* ]]
}

@test "clean_orphaned_app_data only counts successful deletions" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

# Mock scan_installed_apps - return empty
scan_installed_apps() {
    : > "$1"
}

# Mock mdfind to return empty (no app found)
mdfind() {
    return 0
}

# Ensure local function mock works even if timeout/gtimeout is installed
run_with_timeout() { shift; "$@"; }

# Create required Library structure for permission check
mkdir -p "$HOME/Library/Caches"

# Create test files (old modification time: 31 days ago)
mkdir -p "$HOME/Library/Caches/com.test.orphan1"
mkdir -p "$HOME/Library/Caches/com.test.orphan2"
# Create files with content so size > 0
echo "data1" > "$HOME/Library/Caches/com.test.orphan1/data"
echo "data2" > "$HOME/Library/Caches/com.test.orphan2/data"
# Set modification time to 31 days ago
find "$HOME/Library/Caches/com.test.orphan1" "$HOME/Library/Caches/com.test.orphan2" -exec touch -t "$(/bin/date -v-31d +%Y%m%d%H%M.%S 2>/dev/null || date -d '31 days ago' +%Y%m%d%H%M.%S)" {} +

# Mock safe_clean to fail on first item, succeed on second
safe_clean() {
    if [[ "$1" == *"orphan1"* ]]; then
        return 1  # Fail
    else
        rm -rf "$1"
        return 0  # Succeed
    fi
}
bundle_has_installed_app() { return 1; }
safe_clean_guarded() {
    local guard="$1"
    shift
    "$guard" "$1" || return $?
    safe_clean "$@"
}

# Disable spinner
start_section_spinner() { :; }
stop_section_spinner() { :; }

# Run cleanup
clean_orphaned_app_data

# Verify first item still exists (safe_clean failed)
if [[ -d "$HOME/Library/Caches/com.test.orphan1" ]]; then
    echo "PASS: Failed deletion preserved"
fi

# Verify second item deleted
if [[ ! -d "$HOME/Library/Caches/com.test.orphan2" ]]; then
    echo "PASS: Successful deletion removed"
fi

# Check that output shows correct count (only 1, not 2)
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS: Failed deletion preserved"* ]] || return 1
    [[ "$output" == *"PASS: Successful deletion removed"* ]]
}

@test "clean_orphaned_app_data uses dry-run wording for orphaned summary (#1192)" {
    local test_home="$HOME/dry-run-orphan-summary"
    rm -rf "$test_home"
    mkdir -p "$test_home"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

scan_installed_apps() {
    : > "$1"
}

is_bundle_orphaned() {
    return 0
}

is_claude_vm_bundle_orphaned() {
    return 1
}

safe_clean() {
    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        return 0
    fi
    rm -rf "$1"
    return 0
}
bundle_has_installed_app() { return 1; }
safe_clean_guarded() {
    local guard="$1"
    shift
    "$guard" "$1" || return $?
    safe_clean "$@"
}

get_path_size_kb() {
    echo 2048
}

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }

mkdir -p "$HOME/Library/Caches/com.test.orphan-dry-run"
echo "data" > "$HOME/Library/Caches/com.test.orphan-dry-run/data"
find "$HOME/Library/Caches/com.test.orphan-dry-run" -exec touch -t 202001010000 {} +

clean_orphaned_app_data
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Would clean 1 item, about 2.1MB"* ]] || return 1
    [[ "$output" != *"Cleaned 1 item"* ]] || return 1
    [ -d "$test_home/Library/Caches/com.test.orphan-dry-run" ] || return 1
}

@test "clean_orphaned_app_data removes orphaned Claude VM bundle" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

scan_installed_apps() {
    : > "$1"
}

mdfind() {
    return 0
}

pgrep() {
    return 1
}

run_with_timeout() { shift; "$@"; }
get_path_size_kb() { echo 4; }

safe_clean() {
    echo "$2"
    rm -rf "$1"
}
bundle_has_installed_app() { return 1; }
safe_clean_guarded() {
    local guard="$1"
    shift
    "$guard" "$1" || return $?
    safe_clean "$@"
}

start_section_spinner() { :; }
stop_section_spinner() { :; }

mkdir -p "$HOME/Library/Caches"
mkdir -p "$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle"
echo "vm data" > "$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle/rootfs.img"
find "$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle" -exec touch -t 202001010000 {} +

clean_orphaned_app_data

if [[ ! -d "$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle" ]]; then
    echo "PASS: Claude VM removed"
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Orphaned Claude workspace VM"* ]] || return 1
    # HOME is shared across this file, so the count may include earlier fixtures.
    [[ "$output" =~ Cleaned\ [0-9]+\ items?,\ about\ [0-9]+KB ]] || return 1
    [[ "$output" == *"PASS: Claude VM removed"* ]]
}

@test "clean_orphaned_app_data treats only vm_bundles entries as the Claude VM" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

scan_installed_apps() { : > "$1"; }
mdfind() { return 0; }
pgrep() { return 1; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { echo 4; }
safe_clean() {
    echo "CLEANED:$1"
    rm -rf "$1"
}
bundle_has_installed_app() { return 1; }
safe_clean_guarded() {
    local guard="$1"
    shift
    "$guard" "$1" || return $?
    safe_clean "$@"
}
start_section_spinner() { :; }
stop_section_spinner() { :; }

support="$HOME/Library/Application Support/Claude"
mkdir -p "$HOME/Library/Caches"
mkdir -p "$support/vm_bundles/claudevm.bundle"
mkdir -p "$support/plugin.bundle"
mkdir -p "$support/Claude Extensions/tool.bundle"
mkdir -p "$support/Claude Extensions/tool/resources.bundle"
mkdir -p "$support/vm_bundles/nested/deep.bundle"
for bundle in \
    "$support/vm_bundles/claudevm.bundle" \
    "$support/plugin.bundle" \
    "$support/Claude Extensions/tool.bundle" \
    "$support/Claude Extensions/tool/resources.bundle" \
    "$support/vm_bundles/nested/deep.bundle"; do
    echo data > "$bundle/payload"
    find "$bundle" -exec touch -t 202001010000 {} +
done

clean_orphaned_app_data

[[ ! -e "$support/vm_bundles/claudevm.bundle" ]] || exit 1
[[ -f "$support/plugin.bundle/payload" ]] || exit 1
[[ -f "$support/Claude Extensions/tool.bundle/payload" ]] || exit 1
[[ -f "$support/Claude Extensions/tool/resources.bundle/payload" ]] || exit 1
[[ -f "$support/vm_bundles/nested/deep.bundle/payload" ]] || exit 1
echo "PASS: only the VM bundle removed"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"PASS: only the VM bundle removed"* ]]
}

@test "is_claude_vm_bundle_orphaned reads the age of the files inside the bundle" {
    # Writing a file leaves the bundle directory's own mtime alone, so the
    # directory alone cannot show a VM used this week. All-old is the positive
    # control that the fixture reaches "orphan".
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
pgrep() { return 1; }
_mdfind_cache_check() { return 1; }

fixture="$HOME/claude-vm-age"
bundle="$fixture/claudevm.bundle"
mkdir -p "$bundle/state"
: > "$fixture/installed"
echo image > "$bundle/rootfs.img"
echo lock > "$bundle/.lock"
echo disk > "$bundle/state/disk.img"

age_all() { find "$bundle" -exec touch -t 202001010000 {} +; }
report() {
    local rc=0
    is_claude_vm_bundle_orphaned "$bundle" "$fixture/installed" || rc=$?
    echo "$1=$rc"
}

age_all
report ALL_OLD
for written in rootfs.img .lock state/disk.img; do
    age_all
    echo more >> "$bundle/$written"
    # Restore the parent directory, which a shell redirect does not touch anyway.
    touch -t 202001010000 "$bundle"
    report "WRITTEN_$written"
done

age_all
chmod 000 "$bundle/state"
report UNREADABLE_ENTRY
chmod 444 "$bundle/state"
report UNSEARCHABLE_DIRECTORY
chmod 755 "$bundle/state"
age_all
report READABLE_AGAIN

for walk_status in 1 124 130; do
    printf '#!/bin/sh\nexit %s\n' "$walk_status" > "$fixture/find-stub"
    chmod 755 "$fixture/find-stub"
    FIND_BSD="$fixture/find-stub"
    report "WALK_$walk_status"
done
rm -rf "$fixture"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"ALL_OLD=0"* ]] || return 1
    [[ "$output" == *"WRITTEN_rootfs.img=1"* ]] || return 1
    [[ "$output" == *"WRITTEN_.lock=1"* ]] || return 1
    [[ "$output" == *"WRITTEN_state/disk.img=1"* ]] || return 1
    [[ "$output" == *"UNREADABLE_ENTRY=1"* ]] || return 1
    [[ "$output" == *"UNSEARCHABLE_DIRECTORY=1"* ]] || return 1
    [[ "$output" == *"READABLE_AGAIN=0"* ]] || return 1
    [[ "$output" == *"WALK_1=1"* ]] || return 1
    [[ "$output" == *"WALK_124=1"* ]] || return 1
    [[ "$output" == *"WALK_130=130"* ]]
}

@test "orphan cleanup guard rechecks the Claude VM age at the final sink" {
    # A write after discovery changes nothing the identity snapshot binds,
    # since the directory's own mtime stays put.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
pgrep() { return 1; }
bundle_has_installed_app() { return 1; }
trap '/bin/chmod -R u+rwx "$HOME/claude-vm-sink" 2> /dev/null || true' EXIT

bundle="$HOME/claude-vm-sink/claudevm.bundle"
mkdir -p "$bundle"
echo image > "$bundle/rootfs.img"
find "$bundle" -exec touch -t 202001010000 {} +

orphan_cleanup_candidate_snapshot "$bundle"
_ORPHAN_CLEANUP_EXPECTED_IDENTITY="$_ORPHAN_CANDIDATE_IDENTITY"
_ORPHAN_CLEANUP_EXPECTED_PARENT="$_ORPHAN_CANDIDATE_PARENT"
_ORPHAN_CLEANUP_EXPECTED_PARENT_ID="$_ORPHAN_CANDIDATE_PARENT_ID"
_ORPHAN_CLEANUP_EXPECTED_TARGET_ID="$_ORPHAN_CANDIDATE_TARGET_ID"
_ORPHAN_CLEANUP_BUNDLE_ID="com.anthropic.claudefordesktop"
_ORPHAN_CLEANUP_KIND="claude"

rc=0
orphan_cleanup_candidate_still_eligible "$bundle" || rc=$?
echo "OLD=$rc"

echo more >> "$bundle/rootfs.img"
touch -t 202001010000 "$bundle"
rc=0
orphan_cleanup_candidate_still_eligible "$bundle" || rc=$?
echo "WRITTEN=$rc"

find "$bundle" -exec touch -t 202001010000 {} +
mkdir "$bundle/state"
touch -t 202001010000 "$bundle/state" "$bundle"
chmod 444 "$bundle/state"
orphan_cleanup_candidate_snapshot "$bundle"
_ORPHAN_CLEANUP_EXPECTED_IDENTITY="$_ORPHAN_CANDIDATE_IDENTITY"
_ORPHAN_CLEANUP_EXPECTED_TARGET_ID="$_ORPHAN_CANDIDATE_TARGET_ID"
rc=0
orphan_cleanup_candidate_still_eligible "$bundle" || rc=$?
echo "UNSEARCHABLE=$rc"
chmod 755 "$bundle/state"
rmdir "$bundle/state"
touch -t 202001010000 "$bundle"
orphan_cleanup_candidate_snapshot "$bundle"
_ORPHAN_CLEANUP_EXPECTED_IDENTITY="$_ORPHAN_CANDIDATE_IDENTITY"
_ORPHAN_CLEANUP_EXPECTED_TARGET_ID="$_ORPHAN_CANDIDATE_TARGET_ID"

for walk_status in 1 124 130; do
    printf '#!/bin/sh\nexit %s\n' "$walk_status" > "$HOME/claude-vm-sink/find-stub"
    chmod 755 "$HOME/claude-vm-sink/find-stub"
    FIND_BSD="$HOME/claude-vm-sink/find-stub"
    rc=0
    orphan_cleanup_candidate_still_eligible "$bundle" || rc=$?
    echo "WALK_$walk_status=$rc"
done
rm -rf "$HOME/claude-vm-sink"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"OLD=0"* ]] || return 1
    [[ "$output" == *"WRITTEN=1"* ]] || return 1
    [[ "$output" == *"UNSEARCHABLE=1"* ]] || return 1
    [[ "$output" == *"WALK_1=1"* ]] || return 1
    [[ "$output" == *"WALK_124=1"* ]] || return 1
    [[ "$output" == *"WALK_130=130"* ]]
}

@test "orphan cleanup guard rejects replacement objects and newly installed apps" {
    local candidate="$HOME/Library/Caches/com.test.raced-orphan"
    mkdir -p "$candidate"
    printf 'original\n' > "$candidate/data"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

candidate="$HOME/Library/Caches/com.test.raced-orphan"
find "$candidate" -exec touch -t 202001010000 {} +
orphan_cleanup_candidate_snapshot "$candidate"
_ORPHAN_CLEANUP_EXPECTED_IDENTITY="$_ORPHAN_CANDIDATE_IDENTITY"
_ORPHAN_CLEANUP_EXPECTED_PARENT="$_ORPHAN_CANDIDATE_PARENT"
_ORPHAN_CLEANUP_EXPECTED_PARENT_ID="$_ORPHAN_CANDIDATE_PARENT_ID"
_ORPHAN_CLEANUP_EXPECTED_TARGET_ID="$_ORPHAN_CANDIDATE_TARGET_ID"
_ORPHAN_CLEANUP_BUNDLE_ID="com.test.raced-orphan"
_ORPHAN_CLEANUP_KIND="bundle"

mv "$candidate" "$candidate.original"
mkdir -p "$candidate"
printf 'replacement\n' > "$candidate/data"
find "$candidate" -exec touch -t 202001010000 {} +
bundle_has_installed_app() { return 1; }
rc=0
orphan_cleanup_candidate_still_eligible "$candidate" || rc=$?
[[ $rc -eq 1 ]] || exit 1
[[ -f "$candidate/data" && -f "$candidate.original/data" ]] || exit 1

orphan_cleanup_candidate_snapshot "$candidate"
_ORPHAN_CLEANUP_EXPECTED_IDENTITY="$_ORPHAN_CANDIDATE_IDENTITY"
_ORPHAN_CLEANUP_EXPECTED_PARENT="$_ORPHAN_CANDIDATE_PARENT"
_ORPHAN_CLEANUP_EXPECTED_PARENT_ID="$_ORPHAN_CANDIDATE_PARENT_ID"
_ORPHAN_CLEANUP_EXPECTED_TARGET_ID="$_ORPHAN_CANDIDATE_TARGET_ID"
bundle_has_installed_app() { return 0; }
rc=0
orphan_cleanup_candidate_still_eligible "$candidate" || rc=$?
[[ $rc -eq 1 ]] || exit 1
[[ -f "$candidate/data" ]]
EOF

    [ "$status" -eq 0 ]
}

@test "orphan cleanup guard rechecks the age of a bundle's files at the final sink" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
bundle_has_installed_app() { return 1; }
pgrep() { return 1; }

candidate="$HOME/orphan-sink/com.test.sink-age"
mkdir -p "$candidate"
echo data > "$candidate/data"
find "$candidate" -exec touch -t 202001010000 {} +

snapshot() {
    orphan_cleanup_candidate_snapshot "$candidate"
    _ORPHAN_CLEANUP_EXPECTED_IDENTITY="$_ORPHAN_CANDIDATE_IDENTITY"
    _ORPHAN_CLEANUP_EXPECTED_PARENT="$_ORPHAN_CANDIDATE_PARENT"
    _ORPHAN_CLEANUP_EXPECTED_PARENT_ID="$_ORPHAN_CANDIDATE_PARENT_ID"
    _ORPHAN_CLEANUP_EXPECTED_TARGET_ID="$_ORPHAN_CANDIDATE_TARGET_ID"
}
guard() {
    local rc=0
    orphan_cleanup_candidate_still_eligible "$candidate" || rc=$?
    echo "$1=$rc"
}
snapshot
_ORPHAN_CLEANUP_BUNDLE_ID="com.test.sink-age"
_ORPHAN_CLEANUP_KIND="bundle"
guard OLD

# The directory's own time stays put, so the identity snapshot still matches.
touch -t "$(/bin/date -v-10d +%Y%m%d%H%M.%S)" "$candidate/data"
guard BUNDLE_TEN_DAYS

_ORPHAN_CLEANUP_KIND="claude"
guard CLAUDE_TEN_DAYS

_ORPHAN_CLEANUP_KIND="bundle"
touch -t 202001010000 "$candidate/data"
printf '#!/bin/sh\nexit 130\n' > "$HOME/orphan-sink/find-stub"
chmod 755 "$HOME/orphan-sink/find-stub"
FIND_BSD="$HOME/orphan-sink/find-stub"
guard INTERRUPTED
rm -rf "$HOME/orphan-sink"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"OLD=0"* ]] || return 1
    [[ "$output" == *"BUNDLE_TEN_DAYS=1"* ]] || return 1
    [[ "$output" == *"CLAUDE_TEN_DAYS=0"* ]] || return 1
    [[ "$output" == *"INTERRUPTED=130"* ]]
}

@test "orphan cleanup binds its approved object to the final safe_remove sink" {
    local candidate="$HOME/Library/Caches/com.test.bound-orphan"
    mkdir -p "$candidate"
    printf 'cache\n' > "$candidate/data"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"

candidate="$HOME/Library/Caches/com.test.bound-orphan"
find "$candidate" -exec touch -t 202001010000 {} +
orphan_cleanup_candidate_snapshot "$candidate"
_ORPHAN_CLEANUP_EXPECTED_IDENTITY="$_ORPHAN_CANDIDATE_IDENTITY"
_ORPHAN_CLEANUP_EXPECTED_PARENT="$_ORPHAN_CANDIDATE_PARENT"
_ORPHAN_CLEANUP_EXPECTED_PARENT_ID="$_ORPHAN_CANDIDATE_PARENT_ID"
_ORPHAN_CLEANUP_EXPECTED_TARGET_ID="$_ORPHAN_CANDIDATE_TARGET_ID"
_ORPHAN_CLEANUP_BUNDLE_ID="com.test.bound-orphan"
_ORPHAN_CLEANUP_KIND="bundle"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
files_cleaned=0
total_size_cleaned=0
total_items=0
bundle_has_installed_app() { return 1; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
get_cleanup_path_size_kb() { printf '1\n'; }
safe_remove() {
    [[ "$1" == "$candidate" ]] || exit 1
    [[ "$5" == "$_ORPHAN_CLEANUP_EXPECTED_PARENT" ]] || exit 1
    [[ "$6" == "$_ORPHAN_CLEANUP_EXPECTED_PARENT_ID" ]] || exit 1
    [[ "$7" == "$_ORPHAN_CLEANUP_EXPECTED_TARGET_ID" ]] || exit 1
    printf 'BOUND_SINK\n'
    return 0
}

safe_clean_guarded orphan_cleanup_candidate_still_eligible \
    "$candidate" "Bound orphan"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"BOUND_SINK"* ]]
}

@test "clean_orphaned_app_data keeps recent Claude VM bundle when Claude lookup misses" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

scan_installed_apps() {
    : > "$1"
}

mdfind() {
    return 0
}

pgrep() {
    return 1
}

run_with_timeout() { shift; "$@"; }
get_path_size_kb() { echo 4; }
bundle_has_installed_app() { return 1; }

safe_clean() {
    echo "REMOVED:$2"
    return 0
}
safe_clean_guarded() {
    local guard="$1"
    shift
    "$guard" "$1" || return $?
    safe_clean "$@"
}

start_section_spinner() { :; }
stop_section_spinner() { :; }

bundle="$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle"
mkdir -p "$HOME/Library/Caches"
mkdir -p "$bundle"
echo "vm data" > "$bundle/rootfs.img"
touch -t 202001010000 "$bundle"

clean_orphaned_app_data
echo "RECENT_PASS_DONE"

find "$bundle" -exec touch -t 202001010000 {} +
clean_orphaned_app_data
rm -rf "$HOME/Library/Application Support/Claude"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RECENT_PASS_DONE"* ]] || return 1
    [[ "${output%%RECENT_PASS_DONE*}" != *"REMOVED:Orphaned Claude workspace VM"* ]] || return 1
    [[ "${output##*RECENT_PASS_DONE}" == *"REMOVED:Orphaned Claude workspace VM"* ]]
}

@test "is_claude_vm_bundle_orphaned keeps the bundle when the Claude probe cannot tell" {
    # Discovery used `if pgrep -x Claude; then keep`, so a pgrep error fell
    # through to "orphan" and only the final-sink recheck kept the bundle.
    # pgrep=1 is the positive control that the fixture reaches "orphan".
    local pgrep_rc expected
    for pgrep_rc in 1 2; do
        expected=1
        [[ $pgrep_rc -eq 1 ]] && expected=0
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PGREP_RC="$pgrep_rc" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
pgrep() { return "$PGREP_RC"; }
_mdfind_cache_check() { return 1; }
fixture="$HOME/claude-vm-probe-$PGREP_RC"
mkdir -p "$fixture/claudevm.bundle"
touch -t 202001010000 "$fixture/claudevm.bundle"
: > "$fixture/installed"
rc=0
is_claude_vm_bundle_orphaned "$fixture/claudevm.bundle" "$fixture/installed" || rc=$?
rm -rf "$fixture"
echo "RC=$rc"
EOF
        [ "$status" -eq 0 ] || return 1
        [[ "$output" == *"RC=$expected"* ]] || {
            echo "pgrep=$pgrep_rc expected RC=$expected: $output"
            return 1
        }
    done
}

@test "clean_orphaned_app_data keeps Claude VM bundle when Claude is installed" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

scan_installed_apps() {
    echo "com.anthropic.claudefordesktop" > "$1"
}

pgrep() {
    return 1
}

safe_clean() {
    echo "UNEXPECTED:$2"
    return 1
}

start_section_spinner() { :; }
stop_section_spinner() { :; }

mkdir -p "$HOME/Library/Caches"
mkdir -p "$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle"
echo "vm data" > "$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle/rootfs.img"

clean_orphaned_app_data

if [[ -d "$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle" ]]; then
    echo "PASS: Claude VM kept"
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"UNEXPECTED:Orphaned Claude workspace VM"* ]] || return 1
    [[ "$output" == *"PASS: Claude VM kept"* ]]
}


@test "clean_orphaned_app_data honors WHITELIST_PATTERNS for Claude VM bundle" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

scan_installed_apps() { : > "$1"; }
mdfind() { return 0; }
pgrep() { return 1; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { echo 4; }
safe_clean() { echo "UNEXPECTED_CLEAN:$2"; rm -rf "$1"; }
start_section_spinner() { :; }
stop_section_spinner() { :; }

mkdir -p "$HOME/Library/Caches"
mkdir -p "$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle"
echo "vm data" > "$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle/rootfs.img"
find "$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle" -exec touch -t 202001010000 {} +

WHITELIST_PATTERNS=("$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle")

clean_orphaned_app_data

if [[ -d "$HOME/Library/Application Support/Claude/vm_bundles/claudevm.bundle" ]]; then
    echo "PASS: Claude VM preserved by whitelist"
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]] || return 1
    [[ "$output" == *"PASS: Claude VM preserved by whitelist"* ]]
}

@test "clean_orphaned_app_data honors WHITELIST_PATTERNS for orphaned caches" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

scan_installed_apps() { : > "$1"; }
is_bundle_orphaned() { return 0; }
is_claude_vm_bundle_orphaned() { return 1; }
mdfind() { return 0; }
pgrep() { return 1; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { echo 4; }
safe_clean() { echo "UNEXPECTED_CLEAN:$2"; rm -rf "$1"; }
start_section_spinner() { :; }
stop_section_spinner() { :; }

mkdir -p "$HOME/Library/Caches/com.devtool.localbuild"
echo "c" > "$HOME/Library/Caches/com.devtool.localbuild/data"

WHITELIST_PATTERNS=("$HOME/Library/Caches/com.devtool.localbuild")

clean_orphaned_app_data

if [[ -d "$HOME/Library/Caches/com.devtool.localbuild" ]]; then
    echo "PASS: whitelisted orphan cache preserved"
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]] || return 1
    [[ "$output" == *"PASS: whitelisted orphan cache preserved"* ]]
}

@test "is_critical_system_component matches known system services" {
    run /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/app_protection.sh"
is_critical_system_component "backgroundtaskmanagement" && echo "yes"
is_critical_system_component "SystemSettings" && echo "yes"
EOF
    [ "$status" -eq 0 ]
    [[ "${lines[0]}" == "yes" ]] || return 1
    [[ "${lines[1]}" == "yes" ]]
}

@test "is_critical_system_component ignores non-system names" {
    run /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/app_protection.sh"
if is_critical_system_component "myapp"; then
  echo "bad"
else
  echo "ok"
fi
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == "ok" ]]
}

@test "clean_orphaned_system_services respects dry-run" {
    # Spotlight has no app for this bundle id; the real index is never read.
    mole_test_fake_command mdfind
    # Without MOLE_TEST_MODE=0 the sweep early-returns under setup_file's
    # MOLE_TEST_MODE=1, leaving $output empty and both negative assertions true.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true MOLE_DRY_RUN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }

tmp_dir="$(mktemp -d)"
tmp_plist="$tmp_dir/com.sogou.test.plist"
# An empty file is never classified as an orphan, so the sweep found nothing and
# the dry-run branch under test never ran.
cat > "$tmp_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.sogou.test</string>
    <key>Program</key>
    <string>$tmp_dir/missing-binary</string>
</dict>
</plist>
PLIST

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    printf '%s\0' "$tmp_plist"
    return 0
  fi
  if [[ "$1" == "du" ]]; then
    echo "4 $tmp_plist"
    return 0
  fi
  if [[ "$1" == "launchctl" ]]; then
    echo "launchctl-called"
    return 0
  fi
  if [[ "$1" == "rm" ]]; then
    echo "rm-called"
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"rm-called"* ]] || return 1
    [[ "$output" != *"launchctl-called"* ]] || return 1
    # Positive control: every other assertion here is true on empty output, so
    # without this the test cannot distinguish "dry-run behaved" from "nothing ran".
    [[ "$output" == *"Orphaned services · "*" found dry"* ]]
}

@test "orphaned services preview counts only the files it lists" {
    mole_test_fake_command mdfind
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true MOLE_DRY_RUN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
scan_installed_apps() { : > "$1"; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
tmp_dir="$(mktemp -d)"
plists=()
for name in listed refused recorded-elsewhere; do
    plists+=("$tmp_dir/com.sogou.$name.plist")
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>Label</key><string>com.sogou.%s</string><key>Program</key><string>%s/missing-binary</string></dict></plist>\n' \
        "$name" "$tmp_dir" > "$tmp_dir/com.sogou.$name.plist"
done
sudo() {
    if [[ "$1" == "-n" && "$2" == "true" ]]; then return 0; fi
    [[ "${1:-}" == "-n" ]] && shift
    case "$1" in
        find) if [[ "$2" == /Library/LaunchDaemons ]]; then printf '%s\0' "${plists[@]}"; fi ;;
        du) echo "4 file" ;;
        *) command "$@" ;;
    esac
}
# The sink refuses one file, or in the second round every file.
validate_path_for_deletion() { [[ "$REFUSE" == one && "$1" != *refused* ]]; }
record_dry_run_cleanup_target() { [[ "$1" != *recorded-elsewhere* ]] && echo "LISTED:${1##*/}"; }
for REFUSE in one all; do
    echo "CASE:$REFUSE"
    clean_orphaned_system_services
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"LISTED:com.sogou.listed.plist"*"Orphaned services · "*"1 found dry"*"CASE:all"* ]] || { echo "$output"; return 1; }
    [ "$(grep -c 'found dry' <<< "$output")" -eq 1 ] || { echo "$output"; return 1; }
}

@test "clean_orphaned_system_services never takes a brew services job under either label" {
    # Homebrew 7 writes sh.brew.<formula>; older services keep homebrew.mxcl.<formula>.
    # A job whose program is gone is still brew's to manage, never Mole's orphan.
    mole_test_fake_command mdfind
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true MOLE_DRY_RUN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { echo "DBG $*"; }

tmp_dir="$(mktemp -d)"
write_plist() {
  cat > "$tmp_dir/$1.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$1</string>
    <key>Program</key>
    <string>$tmp_dir/missing-binary</string>
</dict>
</plist>
PLIST
}
write_plist com.sogou.test
write_plist sh.brew.redis
write_plist homebrew.mxcl.postgresql

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    printf '%s\0' "$tmp_dir/com.sogou.test.plist" "$tmp_dir/sh.brew.redis.plist" "$tmp_dir/homebrew.mxcl.postgresql.plist"
    return 0
  fi
  if [[ "$1" == "du" ]]; then
    echo "4 ${*: -1}"
    return 0
  fi
  if [[ "$1" == "launchctl" || "$1" == "rm" ]]; then
    echo "$1-called"
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ]
    # Positive control: the real orphan beside them is still offered.
    [[ "$output" != *"Would remove orphaned service: "*"/sh.brew.redis.plist"* ]] || return 1
    [[ "$output" != *"Would remove orphaned service: "*"/homebrew.mxcl.postgresql.plist"* ]] || return 1
    [[ "$output" == *"Would remove orphaned service: "*"/com.sogou.test.plist"* ]]
}

@test "clean_orphaned_system_services reports an authorization timeout" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }
_mole_bounded_sudo() { return 124; }
note_activity() { printf 'ACTIVITY\n'; }
clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"authorization check timed out, skipped cleanup"* ]] || return 1
    [[ "$output" == *"ACTIVITY"* ]]
}

@test "clean_orphaned_system_services reports a budget exhausted by an empty inventory" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { printf 'ACTIVITY\n'; }
debug_log() { :; }
_mole_bounded_sudo() { return 0; }
_mole_materialize_bounded_sudo_find() {
    : > "$1"
    SECONDS=$((SECONDS + 61))
    return 0
}
clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"scan incomplete, skipped cleanup"* ]] || return 1
    [[ "$output" == *"ACTIVITY"* ]]
}

@test "clean_orphaned_system_services reads unreadable plists through sudo PlistBuddy" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true MOLE_DRY_RUN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { echo "debug: $*"; }
should_protect_path() { return 1; }

tmp_dir="$(mktemp -d)"
tmp_binary="$tmp_dir/live-helper"
tmp_plist="$tmp_dir/com.example.live-helper.plist"
touch "$tmp_binary"
cat > "$tmp_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.live-helper</string>
    <key>Program</key>
    <string>$tmp_binary</string>
</dict>
</plist>
PLIST
chmod 000 "$tmp_plist"

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$tmp_plist" ;;
      *) : ;;
    esac
    return 0
  fi
  if [[ "$1" == "/usr/libexec/PlistBuddy" ]]; then
    case "$3" in
      "Print :ProgramArguments:0") return 1 ;;
      "Print :Program") printf '%s\n' "$tmp_binary"; return 0 ;;
    esac
    return 1
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"Found 1 orphaned"* ]] || return 1
    [[ "$output" != *"Would remove orphaned service"* ]] || return 1
}

@test "orphan service program lookup reads Program before ProgramArguments (#2148)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=true MOLE_DRY_RUN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
_privileged_helper_root_exists() { return 1; }
_mole_materialize_bounded_sudo_find() { : > "$1"; }
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "$1" in
        true) return 0 ;;
        /usr/libexec/PlistBuddy) command "$@" ;;
        *) return 99 ;;
    esac
}

fixture=$(mktemp -d)
make_plist() {
    local name="$1"
    shift
    local entry
    for entry in "$@"; do
        /usr/libexec/PlistBuddy -c "Add $entry" "$fixture/$name.plist" > /dev/null
    done
}
make_plist both ":Program string /fixture/program" ":ProgramArguments array" ":ProgramArguments:0 string /fixture/argument"
make_plist arguments ":ProgramArguments array" ":ProgramArguments:0 string /fixture/argument"
make_plist relative ":Program string relative" ":ProgramArguments array" ":ProgramArguments:0 string /fixture/argument"

# Defines the nested probes; the inventory is empty, so nothing is removed.
clean_orphaned_system_services
service_cleanup_deadline=$((SECONDS + 15))
for name in both arguments relative; do
    rc=0
    result=$(_plist_binary_path "$fixture/$name.plist") || rc=$?
    printf '%s=[%s:%s]\n' "$name" "$rc" "$result"
done
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"both=[0:/fixture/program]"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"arguments=[0:/fixture/argument]"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"relative=[2:]"* ]] || { echo "$output"; return 1; }
}

@test "clean_orphaned_system_services keeps earlier candidates when a later privileged inventory times out" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { printf 'ACTIVITY\n'; }
debug_log() { :; }

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/com.example.partial.plist"
candidate_trace="$tmp_dir/candidate.trace"
cat > "$tmp_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>Program</key><string>$tmp_dir/missing</string></dict></plist>
PLIST

scan_calls=0
_mole_materialize_bounded_sudo_find() {
    scan_calls=$((scan_calls + 1))
    printf 'SCAN:%s\n' "$3"
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
        return 0
    fi
    if [[ "$3" == "/Library/LaunchAgents" ]]; then
        printf '%s\0' "$tmp_dir/partial.plist" > "$1"
        return 124
    fi
    : > "$1"
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test) return 1 ;;
        /usr/libexec/PlistBuddy)
            case "${3:-}" in
                "Print :ProgramArguments:0") return 1 ;;
                "Print :Program")
                    printf 'CANDIDATE_PROBED\n' >> "$candidate_trace"
                    printf '%s\n' "$tmp_dir/missing"
                    ;;
            esac
            ;;
        */stat)
            printf 'IDENTITY_CAPTURED\n' >> "$candidate_trace"
            "$@"
            ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    printf 'UNEXPECTED_REMOVE:%s\n' "$1"
    return 99
}

clean_orphaned_system_services
printf 'SCAN_CALLS=%s\n' "$scan_calls"
cat "$candidate_trace"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"SCAN:/Library/LaunchDaemons"* ]] || return 1
    [[ "$output" == *"CANDIDATE_PROBED"* ]] || return 1
    [[ "$output" == *"IDENTITY_CAPTURED"* ]] || return 1
    [[ "$output" == *"SCAN:/Library/LaunchAgents"* ]] || return 1
    [[ "$output" == *"scan incomplete, skipped cleanup"* ]] || return 1
    [[ "$output" == *"ACTIVITY"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_orphaned_system_services propagates an interrupted plist probe before deletion" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/com.example.interrupt.plist"
trace="$tmp_dir/probe.trace"
touch "$tmp_plist"
_mole_materialize_bounded_sudo_find() {
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        /usr/libexec/PlistBuddy)
            printf 'PLIST_PROBE\n' >> "$trace"
            return 130
            ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    printf 'UNEXPECTED_REMOVE:%s\n' "$1"
    return 99
}

rc=0
clean_orphaned_system_services || rc=$?
printf 'RC=%s\n' "$rc"
cat "$trace"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=130"* ]] || return 1
    [[ "$output" == *"PLIST_PROBE"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_orphaned_system_services propagates an interrupted parent-app resolver" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
should_protect_path() { return 1; }
_privileged_helper_bundle_id_from_binary() { printf 'com.example.helper\n'; }
bundle_has_installed_app() { return 130; }

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/com.example.helper.plist"
touch "$tmp_plist"
_mole_materialize_bounded_sudo_find() {
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test) return 0 ;;
        /usr/libexec/PlistBuddy)
            case "${3:-}" in
                "Print :ProgramArguments:0") return 1 ;;
                "Print :Program") printf '/Library/PrivilegedHelperTools/com.example.helper\n' ;;
            esac
            ;;
        /usr/bin/stat) command "$@" ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    printf 'UNEXPECTED_REMOVE:%s\n' "$1"
    return 99
}

rc=0
clean_orphaned_system_services || rc=$?
printf 'RC=%s\n' "$rc"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=130"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_orphaned_system_services propagates an interrupted protect-pattern mdfind" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
should_protect_path() { return 1; }
run_with_timeout() { shift; "$@"; }
mdfind() {
    printf 'MDFIND_INTERRUPTED\n' >> "$trace"
    return 130
}

tmp_dir=$(mktemp -d)
trace="$tmp_dir/mdfind.trace"
bundle_id=""
if [[ ! -e "/Library/Input Methods/SogouInput.app" ]]; then
    bundle_id="com.sogou.test"
elif [[ ! -e "/Applications/ClashMac.app" ]]; then
    bundle_id="com.clashmac.test"
elif [[ ! -e "/Applications/i4Tools.app" ]]; then
    bundle_id="cn.i4tools.test"
elif [[ ! -e "/Applications/Wireshark.app" ]]; then
    bundle_id="org.wireshark.ChmodBPF"
elif [[ ! -e "/Applications/zoom.us.app" ]]; then
    bundle_id="us.zoom.test"
elif [[ ! -e "/Applications/Docker.app" ]]; then
    bundle_id="com.docker.test"
else
    printf 'No absent protected app fixture is available\n' >&2
    exit 99
fi

tmp_plist="$tmp_dir/$bundle_id.plist"
touch "$tmp_plist"
_mole_materialize_bounded_sudo_find() {
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test) return 1 ;;
        /usr/libexec/PlistBuddy)
            case "${3:-}" in
                "Print :ProgramArguments:0") return 1 ;;
                "Print :Program") printf '%s\n' "$tmp_dir/missing" ;;
            esac
            ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    printf 'UNEXPECTED_REMOVE:%s\n' "$1"
    return 99
}

rc=0
clean_orphaned_system_services || rc=$?
printf 'RC=%s\n' "$rc"
cat "$trace"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=130"* ]] || return 1
    [[ "$output" == *"MDFIND_INTERRUPTED"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_orphaned_system_services never changes launchd state when removal is refused (#1447)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
should_protect_path() { return 1; }

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/com.example.refused-removal.plist"
touch "$tmp_plist"
_mole_materialize_bounded_sudo_find() {
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test) return 1 ;;
        /usr/libexec/PlistBuddy)
            case "${3:-}" in
                "Print :ProgramArguments:0") return 1 ;;
                "Print :Program") printf '%s\n' "$tmp_dir/missing" ;;
            esac
            ;;
        /usr/bin/stat) command "$@" ;;
        du) printf '4\n' ;;
        launchctl)
            printf 'UNEXPECTED_LAUNCHCTL:%s\n' "$*"
            return 99
            ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    printf 'REMOVE_REFUSED:%s\n' "$1"
    return "$MOLE_ERR_PROTECTED_PATH"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"REMOVE_REFUSED:"* ]] || return 1
    [[ "$output" == *"Orphaned services · skipped 1 protected"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_LAUNCHCTL"* ]]
}

@test "clean_orphaned_system_services does not remove a plist replaced after classification" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
should_protect_path() { return 1; }
debug_log() { printf '%s\n' "$*"; }

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/com.example.replaced.plist"
replacement="$tmp_dir/replacement.plist"
marker="$tmp_dir/identity-recorded"
touch "$tmp_plist" "$replacement"
_mole_materialize_bounded_sudo_find() {
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test) return 1 ;;
        /usr/libexec/PlistBuddy)
            case "${3:-}" in
                "Print :ProgramArguments:0") return 1 ;;
                "Print :Program") printf '%s\n' "$tmp_dir/missing" ;;
            esac
            ;;
        /usr/bin/stat) command "$@" ;;
        du)
            if [[ ! -e "$marker" ]]; then
                touch "$marker"
                rm -f "$tmp_plist"
                mv "$replacement" "$tmp_plist"
            fi
            printf '4\n'
            ;;
        launchctl) printf 'UNEXPECTED_LAUNCHCTL\n'; return 99 ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    printf 'UNEXPECTED_REMOVE:%s\n' "$1"
    return 99
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Keeping changed or no-longer-orphaned service before removal"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_LAUNCHCTL"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_orphaned_system_services binds the discovered plist identity to the sudo sink" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
should_protect_path() { return 1; }
debug_log() { printf '%s\n' "$*"; }

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/com.example.sink-race.plist"
replacement="$tmp_dir/replacement.plist"
touch "$tmp_plist" "$replacement"
_mole_materialize_bounded_sudo_find() {
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test) return 1 ;;
        /usr/libexec/PlistBuddy)
            case "${3:-}" in
                "Print :ProgramArguments:0") return 1 ;;
                "Print :Program") printf '%s\n' "$tmp_dir/missing" ;;
            esac
            ;;
        /usr/bin/stat) command "$@" ;;
        du) printf '4\n' ;;
        launchctl) printf 'UNEXPECTED_LAUNCHCTL\n'; return 99 ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    local expected_parent="${4:-}"
    local expected_parent_id="${5:-}"
    local expected_target_id="${6:-}"
    printf 'BOUND:%s:%s:%s\n' "$expected_parent" "$expected_parent_id" "$expected_target_id"
    rm -f "$1"
    mv "$replacement" "$1"
    if _mole_path_matches_identity \
        "$1" "$expected_parent" "$expected_parent_id" "$expected_target_id"; then
        printf 'UNEXPECTED_REMOVE:%s\n' "$1"
        rm -f "$1"
        return 0
    fi
    return 1
}

clean_orphaned_system_services
[[ -e "$tmp_plist" ]] && printf 'REPLACEMENT_SURVIVED\n'
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"BOUND:/"*":"*":"* ]] || return 1
    [[ "$output" == *"REPLACEMENT_SURVIVED"* ]] || return 1
    [[ "$output" == *"Orphaned services · 1 failed"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_LAUNCHCTL"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_orphaned_system_services does not count protected skips as cleaned" {
    # Spotlight has no app for this bundle id; the real index is never read.
    mole_test_fake_command mdfind
    # setup_file exports MOLE_TEST_MODE=1, under which clean_orphaned_system_services
    # returns immediately and leaves $output empty. Override it as the sibling cases do.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
should_protect_path() { return 0; }
safe_sudo_remove() {
  echo "unexpected-remove"
  return 0
}

tmp_dir="$(mktemp -d)"
tmp_plist="$tmp_dir/com.sogou.test.plist"
# _plist_is_orphaned needs a Program key pointing at a missing binary; an empty
# file is never classified as an orphan, so the sweep found nothing and this test
# produced no output at all.
cat > "$tmp_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.sogou.test</string>
    <key>Program</key>
    <string>$tmp_dir/missing-binary</string>
</dict>
</plist>
PLIST

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$tmp_plist" ;;
      *) : ;;
    esac
    return 0
  fi
  if [[ "$1" == "du" ]]; then
    echo "4 $tmp_plist"
    return 0
  fi
  if [[ "$1" == "launchctl" ]]; then
    echo "unexpected-launchctl"
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Orphaned services · skipped 1 protected"* ]] || return 1
    [[ "$output" != *"Orphaned services · cleaned"* ]] || return 1
    [[ "$output" != *"unexpected-remove"* ]] || return 1
    [[ "$output" != *"unexpected-launchctl"* ]]
}

# 48ca1090 (#1082) made this sweep call should_protect_path under
# MOLE_UNINSTALL_MODE=1, which deliberately stops consulting DATA_PROTECTED_BUNDLES
# so orphaned vendor helpers can be reclaimed; only SYSTEM_CRITICAL_BUNDLES still
# block. AmneziaWG sits in the data-protected list, so an orphan whose parent app
# is gone is removed by design, exactly like the com.docker case asserted below.
# The older "must stay protected" expectation outlived that change only because
# the assertion sat mid-test and could not fail.
@test "clean_orphaned_system_services reclaims an AmneziaWG helper once its app is gone" {
    # setup_file exports MOLE_TEST_MODE=1, under which clean_orphaned_system_services
    # returns immediately and leaves $output empty. Override it as the sibling cases do.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
bundle_has_installed_app() { return 1; }
safe_sudo_remove() {
  printf 'removed:%s bound:%s:%s:%s\n' "$1" "${4:-}" "${5:-}" "${6:-}"
  return 0
}

# Routed through /Library/LaunchDaemons, which exists on every macOS box. The
# PrivilegedHelperTools scan is guarded by _privileged_helper_root_exists in
# lib/clean/apps.sh, and that directory is absent on GitHub runners, so a
# helper fixture without that stub finds nothing and passes vacuously in CI.
tmp_dir="$(mktemp -d)"
tmp_helper="$tmp_dir/org.amnezia.awg.plist"
cat > "$tmp_helper" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>org.amnezia.awg</string>
    <key>Program</key>
    <string>$tmp_dir/missing-binary</string>
</dict>
</plist>
PLIST

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$tmp_helper" ;;
      *) : ;;
    esac
    return 0
  fi
  if [[ "$1" == "du" ]]; then
    echo "4 $tmp_helper"
    return 0
  fi
  if [[ "$1" == "launchctl" ]]; then echo "UNEXPECTED_LAUNCHCTL"; return 99; fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Orphaned services · cleaned 1"* ]] || return 1
    [[ "$output" == *"removed:"*"org.amnezia.awg.plist"* ]] || return 1
    [[ "$output" == *"bound:/"*":"*":"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_LAUNCHCTL"* ]]
}

# OpenCore Legacy Patcher's .pkg puts the app in /Library/Application Support/
# Dortania and only symlinks it into /Applications, so the installed-app scan
# and Spotlight miss it and its privileged helper looked orphaned (#2459).
_run_oclp_helper_sweep() {
    mole_test_fake_command mdfind
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
should_protect_path() { return 1; }
_privileged_helper_root_exists() { return 0; }
# Spotlight and the installed-app scan miss the symlinked bundle, as in #2459.
bundle_has_installed_app() { return 1; }
_privileged_helper_is_developer_id_signed() { return 0; }
mole_spotlight_answers_bundle_queries() { return 0; }

tmp_dir="$(mktemp -d)"
helper="$tmp_dir/com.dortania.opencore-legacy-patcher.privileged-helper"
printf 'helper' > "$helper"

_mole_materialize_bounded_sudo_find() {
    if [[ "$3" == "/Library/PrivilegedHelperTools" ]]; then
        printf '%s\0' "$helper" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        du) printf '4 %s\n' "$helper" ;;
        launchctl)
            printf 'UNEXPECTED_LAUNCHCTL:%s\n' "$*"
            return 0
            ;;
        *) command "$@" ;;
    esac
}
safe_sudo_remove() {
    printf 'REMOVED:%s\n' "$1"
    return 0
}

clean_orphaned_system_services
EOF
}

@test "clean_orphaned_system_services keeps the OpenCore Legacy Patcher helper while the app is installed (#2459)" {
    mkdir -p "$HOME/Applications/OpenCore-Patcher.app"
    _run_oclp_helper_sweep
    rm -rf "$HOME/Applications/OpenCore-Patcher.app"

    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"REMOVED:"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_LAUNCHCTL"* ]] || return 1
    [[ "$output" != *"Orphaned services · cleaned"* ]]
}

@test "clean_orphaned_system_services still reclaims the OpenCore Legacy Patcher helper once the app is gone (#2459)" {
    rm -rf "$HOME/Applications/OpenCore-Patcher.app"
    _run_oclp_helper_sweep

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"REMOVED:"*"com.dortania.opencore-legacy-patcher.privileged-helper"* ]] || return 1
    [[ "$output" == *"Orphaned services · cleaned 1"* ]]
}

@test "clean_orphaned_system_services adds the removed services to the run totals (#2045)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
bundle_has_installed_app() { return 1; }
safe_sudo_remove() { return 0; }

tmp_dir="$(mktemp -d)"
tmp_helper="$tmp_dir/org.amnezia.awg.plist"
cat > "$tmp_helper" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>org.amnezia.awg</string>
    <key>Program</key>
    <string>$tmp_dir/missing-binary</string>
</dict>
</plist>
PLIST

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$tmp_helper" ;;
      *) : ;;
    esac
    return 0
  fi
  if [[ "$1" == "du" ]]; then
    echo "4 $tmp_helper"
    return 0
  fi
  if [[ "$1" == "launchctl" ]]; then echo "UNEXPECTED_LAUNCHCTL"; return 99; fi
  command "$@"
}

files_cleaned=0
total_size_cleaned=0
total_items=0
clean_orphaned_system_services
printf 'TOTALS=%s:%s:%s\n' "$files_cleaned" "$total_size_cleaned" "$total_items"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned services · cleaned 1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"TOTALS=1:4:1"* ]] || { echo "$output"; return 1; }
}

@test "clean_orphaned_system_services keeps a live helper app LaunchDaemon loaded (#1447)" {
    # Chrome Remote Desktop installs its broker inside a standalone .app under
    # PrivilegedHelperTools rather than inside a parent app in /Applications.
    # The existing executable and enclosing helper app are exact ownership
    # evidence: the plist must never reach launchctl unload or removal.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { printf 'DEBUG:%s\n' "$*"; }
should_protect_path() { return 1; }
bundle_has_installed_app() {
    printf 'UNEXPECTED_PARENT_RESOLVER:%s\n' "$1"
    return 1
}

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/org.chromium.chromoting.broker.plist"
helper_binary="/Library/PrivilegedHelperTools/ChromeRemoteDesktopHost.app/Contents/MacOS/remoting_agent_process_broker"
probe_trace="$tmp_dir/probe-trace"
/usr/libexec/PlistBuddy -c "Add :Program string $helper_binary" "$tmp_plist" > /dev/null 2>&1 || true

_mole_materialize_bounded_sudo_find() {
    printf 'SCAN_RAN:%s\n' "$3" >&2
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}

sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test)
            [[ "${2:-}" == "-e" && "${3:-}" == "$helper_binary" ]] || return 1
            printf 'HELPER_BINARY_EXISTS\n' >> "$probe_trace"
            return 0
            ;;
        /usr/libexec/PlistBuddy)
            printf 'PLIST_PROGRAM_READ\n' >> "$probe_trace"
            command "$@"
            ;;
        /usr/bin/stat) command "$@" ;;
        du) printf '4\n' ;;
        launchctl)
            printf 'UNEXPECTED_LAUNCHCTL:%s\n' "$*"
            return 0
            ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    printf 'UNEXPECTED_REMOVE:%s\n' "$1"
    return 0
}

clean_orphaned_system_services
cat "$probe_trace"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"SCAN_RAN:/Library/LaunchDaemons"* ]] || return 1
    [[ "$output" == *"PLIST_PROGRAM_READ"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_PARENT_RESOLVER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_LAUNCHCTL"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]] || return 1
}

@test "clean_orphaned_system_services keeps a live helper whose name is no bundle id" {
    # A vendor's cloud-print updater installs /Library/PrivilegedHelperTools/
    # VendorCloudPrintUpdater: a plain file name, not a reverse-DNS id. With
    # the binary present, asking whether an app with that "bundle id" is
    # installed always answers no, so the running KeepAlive daemon and its
    # plist were offered as orphaned (Mole Mac field report 2026-10-20).
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
should_protect_path() { return 1; }
bundle_has_installed_app() {
    printf 'PARENT_RESOLVER:%s\n' "$1"
    return 1
}

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/com.vendor.cloudprint.updater.plist"
helper_binary="/Library/PrivilegedHelperTools/VendorCloudPrintUpdater"
/usr/libexec/PlistBuddy -c "Add :Program string $helper_binary" "$tmp_plist" > /dev/null 2>&1

_mole_materialize_bounded_sudo_find() {
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test)
            [[ "${2:-}" == "-e" && "${3:-}" == "$helper_binary" ]] || return 1
            return 0
            ;;
        /usr/libexec/PlistBuddy | /usr/bin/stat) command "$@" ;;
        du) printf '4\n' ;;
        launchctl)
            printf 'UNEXPECTED_LAUNCHCTL:%s\n' "$*"
            return 0
            ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    printf 'UNEXPECTED_REMOVE:%s\n' "$1"
    return 0
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"PARENT_RESOLVER:VendorCloudPrintUpdater"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_LAUNCHCTL"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]] || return 1
    [[ "$output" != *"Orphaned services · cleaned"* ]]
}

@test "clean_orphaned_system_services keeps a live helper built on this Mac" {
    # A user compiled a helper with clang into /Library/PrivilegedHelperTools/
    # com.local.lid.helper and registered it as a LaunchDaemon itself. There is
    # no parent app, so "parent app gone" proved nothing and the running
    # daemon was offered as orphaned (Mole Mac field report 2026-11-02). Only a
    # Developer ID signed helper, one an app shipped, can outlive its app.
    local signed
    for signed in 0 1; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
            DRY_RUN=false MOLE_DRY_RUN=0 SIGNED="$signed" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
should_protect_path() { return 1; }
bundle_has_installed_app() { return 1; }
mole_spotlight_answers_bundle_queries() { return 0; }
_privileged_helper_is_developer_id_signed() {
    printf 'SIGNATURE_CHECK:%s\n' "$1"
    [[ "$SIGNED" == "1" ]]
}

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/com.local.lid.plist"
helper_binary="/Library/PrivilegedHelperTools/com.local.lid.helper"
/usr/libexec/PlistBuddy -c "Add :Program string $helper_binary" "$tmp_plist" > /dev/null 2>&1

_mole_materialize_bounded_sudo_find() {
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test)
            [[ "${2:-}" == "-e" && "${3:-}" == "$helper_binary" ]] || return 1
            return 0
            ;;
        /usr/libexec/PlistBuddy | /usr/bin/stat) command "$@" ;;
        du) printf '4\n' ;;
        launchctl) return 0 ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    printf 'REMOVE:%s\n' "$1"
    return 0
}

clean_orphaned_system_services
EOF
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"SIGNATURE_CHECK:/Library/PrivilegedHelperTools/com.local.lid.helper"* ]] || { echo "$output"; return 1; }
        if [[ "$signed" == "0" ]]; then
            [[ "$output" != *"REMOVE:"* ]] || { echo "$output"; return 1; }
            [[ "$output" != *"Orphaned services · cleaned"* ]] || { echo "$output"; return 1; }
        else
            [[ "$output" == *"REMOVE:"*"com.local.lid.plist"* ]] || { echo "signed vendor helper was not offered: $output"; return 1; }
        fi
    done
}

@test "clean_orphaned_system_services offers no live helper when Spotlight cannot answer" {
    # The resolver walks only the known app roots, so a helper's app installed
    # elsewhere (a Downloads copy, an external disk) is found only through
    # Spotlight. A Spotlight that cannot find Finder (indexing off) proves
    # nothing by missing, so a signed live helper stays, through the launchd
    # plist and straight from the helper root; Mole Mac's root helper refuses
    # the same way. The same fixture with Spotlight answering removes both, so
    # the refusal cannot pass by never reaching the question.
    local spotlight
    for spotlight in no yes; do
    run env SPOTLIGHT="$spotlight" HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { printf 'DEBUG:%s\n' "$*"; }
should_protect_path() { return 1; }
bundle_has_installed_app() { return 1; }
mole_spotlight_answers_bundle_queries() {
    printf 'SPOTLIGHT_ASKED\n'
    [[ "$SPOTLIGHT" == yes ]]
}
_privileged_helper_is_developer_id_signed() { return 0; }
_privileged_helper_root_exists() { return 0; }

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/com.vendor.live.plist"
helper_binary="/Library/PrivilegedHelperTools/com.vendor.live.helper"
/usr/libexec/PlistBuddy -c "Add :Program string $helper_binary" "$tmp_plist" > /dev/null 2>&1
bare_helper="$tmp_dir/com.vendor.bare.helper"
touch "$bare_helper"

_mole_materialize_bounded_sudo_find() {
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    elif [[ "$3" == "/Library/PrivilegedHelperTools" ]]; then
        printf '%s\0' "$bare_helper" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test)
            [[ "${2:-}" == "-e" && "${3:-}" == "$helper_binary" ]] || return 1
            return 0
            ;;
        find)
            case "${2:-}" in
                /Library/PrivilegedHelperTools) printf '%s\0' "$bare_helper" ;;
                *) : ;;
            esac
            return 0
            ;;
        /usr/libexec/PlistBuddy | /usr/bin/stat) command "$@" ;;
        du) printf '4\n' ;;
        launchctl) return 0 ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    printf 'REMOVE:%s\n' "$1"
    return 0
}

clean_orphaned_system_services
EOF
    [ "$status" -eq 0 ] || { echo "$spotlight: $output"; return 1; }
    [[ $(grep -c SPOTLIGHT_ASKED <<< "$output") -eq 1 ]] || { echo "$spotlight: Spotlight asked other than once: $output"; return 1; }
    # The scan and the removal recheck each ask; "Found" is the scan's count,
    # so a scan that offers a live helper fails even though the recheck
    # would still keep it.
    if [[ "$spotlight" == no ]]; then
        [[ "$output" != *"DEBUG:Found "* ]] || { echo "the scan offered a live helper Spotlight could not rule out: $output"; return 1; }
        [[ "$output" != *"REMOVE:"* ]] || { echo "offered a live helper Spotlight could not rule out: $output"; return 1; }
    else
        [[ "$output" == *"DEBUG:Found 2 orphaned system services"* ]] || { echo "the scan did not offer both rows: $output"; return 1; }
        [[ "$output" == *"REMOVE:"*"com.vendor.live.plist"* ]] || { echo "the launchd row never reached the question: $output"; return 1; }
        [[ "$output" == *"REMOVE:"*"com.vendor.bare.helper"* ]] || { echo "the bare helper never reached the question: $output"; return 1; }
    fi
    done
}

@test "clean_orphaned_system_services lists a bare helper only when it is Developer ID signed" {
    # Straight from PrivilegedHelperTools: an unsigned binary and a helper-root
    # .plist beside one stay; a signed vendor helper whose app is gone is
    # still offered. GitHub runners have no /Library/PrivilegedHelperTools,
    # so the root check is stubbed and the listing comes from the sudo mock.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
should_protect_path() { return 1; }
bundle_has_installed_app() { return 1; }
mole_spotlight_answers_bundle_queries() { return 0; }
_privileged_helper_is_developer_id_signed() { [[ "$1" == *com.vendor.gone.helper ]]; }
_privileged_helper_root_exists() { return 0; }

tmp_dir="$(mktemp -d)"
helpers=("$tmp_dir/com.local.spare" "$tmp_dir/com.local.lid.helper" "$tmp_dir/com.local.lid.helper.plist"
    "$tmp_dir/com.vendor.gone.helper")
touch "${helpers[@]}"

safe_sudo_remove() {
    echo "removed:$1"
    return 0
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        find)
            case "${2:-}" in
                /Library/PrivilegedHelperTools) printf '%s\0' "${helpers[@]}" ;;
                *) : ;;
            esac
            return 0
            ;;
        du) echo "4 ${3:-}"; return 0 ;;
        launchctl) return 0 ;;
        *) command "$@" ;;
    esac
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"removed:"*"com.vendor.gone.helper"* ]] || { echo "$output"; return 1; }
    local kept
    for kept in com.local.spare com.local.lid.helper; do
        [[ "$output" != *"/$kept"* ]] || { echo "offered $kept: $output"; return 1; }
    done
}

@test "_privileged_helper_is_developer_id_signed refuses Apple platform and missing binaries" {
    [[ "$(uname -s)" == "Darwin" ]] || skip "codesign is macOS only"
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
for binary in /bin/ls /nonexistent/helper; do
    rc=0
    _privileged_helper_is_developer_id_signed "$binary" || rc=$?
    printf 'RC:%s:%s\n' "$binary" "$rc"
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC:/bin/ls:1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"RC:/nonexistent/helper:1"* ]] || { echo "$output"; return 1; }
}

@test "clean_orphaned_system_services keeps a standalone helper app plist during an executable update gap" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { printf 'DEBUG:%s\n' "$*"; }
should_protect_path() { return 1; }
bundle_has_installed_app() {
    printf 'UNEXPECTED_PARENT_RESOLVER:%s\n' "$1"
    return 1
}

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/org.chromium.chromoting.broker.plist"
helper_binary="/Library/PrivilegedHelperTools/ChromeRemoteDesktopHost.app/Contents/MacOS/remoting_agent_process_broker"
/usr/libexec/PlistBuddy -c "Add :Program string $helper_binary" "$tmp_plist" > /dev/null 2>&1

_mole_materialize_bounded_sudo_find() {
    if [[ "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test) return 1 ;; # The updater temporarily moved the executable away.
        /usr/libexec/PlistBuddy | /usr/bin/stat) command "$@" ;;
        du) printf '4\n' ;;
        *) return 0 ;;
    esac
}
safe_sudo_remove() {
    printf 'UNEXPECTED_REMOVE:%s\n' "$1"
    return 0
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"UNEXPECTED_PARENT_RESOLVER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]] || return 1
    [[ "$output" != *"Orphaned services · cleaned"* ]]
}

@test "orphan helper eligibility refuses a helper still referenced by a surviving plist" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
should_protect_path() { return 1; }
bundle_has_installed_app() { return 1; }
mole_spotlight_answers_bundle_queries() { return 0; }

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/com.example.helper.plist"
helper_binary="/Library/PrivilegedHelperTools/com.example.helper"
/usr/libexec/PlistBuddy -c "Add :Program string $helper_binary" "$tmp_plist" > /dev/null 2>&1

reference_scan=false
_mole_materialize_bounded_sudo_find() {
    if [[ "$reference_scan" == "true" && "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        /usr/libexec/PlistBuddy) command "$@" ;;
        *) return 0 ;;
    esac
}

# Define the function-local eligibility helpers without discovering candidates.
clean_orphaned_system_services

reference_scan=true
service_cleanup_deadline=$((SECONDS + 30))
known_protect_patterns=("never.match:/Applications/Never.app")
_orphan_service_identity() { printf '90:902:100\n'; }

eligibility_rc=0
_orphan_service_candidate_still_eligible \
    "$helper_binary" "90:902:100" || eligibility_rc=$?
printf 'ELIGIBILITY_RC:%s\n' "$eligibility_rc"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"ELIGIBILITY_RC:1"* ]] || return 1
    [[ "$output" != *"ELIGIBILITY_RC:0"* ]]
}

@test "orphan helper reference scan fails closed when a surviving plist is unreadable" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
should_protect_path() { return 1; }
bundle_has_installed_app() { return 1; }

tmp_dir=$(mktemp -d)
tmp_plist="$tmp_dir/com.example.unreadable.plist"
: > "$tmp_plist"
reference_scan=false
_mole_materialize_bounded_sudo_find() {
    if [[ "$reference_scan" == "true" && "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$tmp_plist" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        /usr/libexec/PlistBuddy)
            [[ "$reference_scan" == "true" ]] && return 73
            command "$@"
            ;;
        *) return 0 ;;
    esac
}

# Define the function-local reference helper without discovering candidates.
clean_orphaned_system_services

reference_scan=true
service_cleanup_deadline=$((SECONDS + 30))
reference_rc=0
_orphan_service_helper_is_unreferenced \
    "/Library/PrivilegedHelperTools/com.example.helper" \
    "$service_cleanup_deadline" || reference_rc=$?
printf 'REFERENCE_RC:%s\n' "$reference_rc"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"REFERENCE_RC:2"* ]] || return 1
    [[ "$output" != *"REFERENCE_RC:0"* ]]
}

@test "orphan helper reference scan reads each unchanged registration once across helpers (#2130)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
should_protect_path() { return 1; }
bundle_has_installed_app() { return 1; }

tmp_dir=$(mktemp -d)
count_file="$tmp_dir/reads"
identity_count_file="$tmp_dir/helper-identities"
: > "$count_file"
: > "$identity_count_file"
plists=()
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    plist="$tmp_dir/com.example.other$i.plist"
    /usr/libexec/PlistBuddy -c "Add :Program string /usr/local/bin/other$i" "$plist" > /dev/null
    plists+=("$plist")
done
# The three registrations that name the helpers sit last, the slow order.
for name in one two three; do
    plist="$tmp_dir/com.example.helper-$name.plist"
    : > "$tmp_dir/helper-$name"
    /usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/helper-$name" "$plist" > /dev/null
    plists+=("$plist")
done
reference_scan=false
_mole_materialize_bounded_sudo_find() {
    if [[ "$reference_scan" == "true" && "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "${plists[@]}" > "$1"
    else
        : > "$1"
    fi
}
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        /usr/libexec/PlistBuddy)
            [[ "$reference_scan" == "true" ]] && echo read >> "$count_file"
            command "$@"
            ;;
        *) return 0 ;;
    esac
}

clean_orphaned_system_services
reference_scan=true
service_cleanup_deadline=$((SECONDS + 30))
reads() { wc -l < "$count_file" | tr -d ' '; }
candidate_under_check=""
fail_first_helper_lookup=false
fixture_stat() {
    if [[ "${*: -1}" == "$candidate_under_check" ]]; then
        printf 'lookup\n' >> "$identity_count_file"
        if [[ "$fail_first_helper_lookup" == "true" && ! -e "$tmp_dir/lookup-retried" ]]; then
            # Let both stat forms fail on the first identity lookup.
            [[ "$1" == "-L" ]] || : > "$tmp_dir/lookup-retried"
            return 1
        fi
    fi
    /usr/bin/stat "$@"
}
STAT_BSD=fixture_stat
# Called directly, never in a command substitution: the memo lives in this shell.
check() {
    r=0
    candidate_under_check="$tmp_dir/helper-$1"
    _orphan_service_helper_is_unreferenced "$candidate_under_check" "$service_cleanup_deadline" || r=$?
}

check one; [[ "$r" == "1" ]] || { echo "one: $r"; exit 1; }
first=$(reads)
check two; [[ "$r" == "1" ]] || { echo "two: $r"; exit 1; }
check three; [[ "$r" == "1" ]] || { echo "three: $r"; exit 1; }
after_three=$(reads)
# A second pass, as before removal, over unchanged registrations.
for name in one two three; do check "$name"; [[ "$r" == "1" ]] || { echo "again $name: $r"; exit 1; }; done
second_pass=$(reads)
helper_identity_checks=$(wc -l < "$identity_count_file" | tr -d ' ')
printf 'READS first=%s three=%s again=%s helper_identities=%s\n' "$first" "$after_three" "$second_pass" "$helper_identity_checks"
# One helper reads up to its own registration; the next two add only the two
# registrations not yet read, and the second pass reads nothing.
[[ "$after_three" -le $((first + 6)) ]] || { echo "later helpers re-read the inventory"; exit 1; }
[[ "$second_pass" -eq "$after_three" ]] || { echo "the second pass read again"; exit 1; }
# An unreferenced helper is still proven by the whole inventory.
check four; [[ "$r" == "0" ]] || { echo "four: $r"; exit 1; }
# A registration rewritten to name it has another identity and is read again.
sleep 1
/usr/libexec/PlistBuddy -c "Set :Program $tmp_dir/helper-four" "${plists[0]}" > /dev/null
check four; [[ "$r" == "1" ]] || { echo "a rewritten registration was not re-read: $r"; exit 1; }
# So is a new one.
plist="$tmp_dir/com.example.new.plist"
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/helper-five" "$plist" > /dev/null
plists+=("$plist")
check five; [[ "$r" == "1" ]] || { echo "a new registration was not read: $r"; exit 1; }
# A different path to the same binary still claims it.
: > "$tmp_dir/helper-six"
ln -s "$tmp_dir/helper-six" "$tmp_dir/helper-alias"
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/helper-alias" "$tmp_dir/alias.plist" > /dev/null
plists+=("$tmp_dir/alias.plist")
check six; [[ "$r" == "1" ]] || { echo "the program's alias was not recognized: $r"; exit 1; }
fail_first_helper_lookup=true
check six
[[ -f "$tmp_dir/lookup-retried" ]] || { echo "the simulated lookup did not fail"; exit 1; }
[[ "$r" == "1" ]] || { echo "a temporary stat failure hid the program's alias: $r"; exit 1; }
[[ "$helper_identity_checks" -eq 6 ]] || { echo "expected one helper identity query per scan"; exit 1; }
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"READS first="* ]] || { echo "$output"; return 1; }
    printf '%s\n' "$output"
}

run_orphan_service_registration_recheck() {
    run env HOME="$BATS_TEST_TMPDIR/home" PROJECT_ROOT="$PROJECT_ROOT" RECHECK_CASE="$1" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 SYSTEM_CLEAN=true \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
sudo() { return 99; }
safe_sudo_remove() { echo "Unexpected removal" >&2; exit 99; }
_privileged_helper_root_exists() { return 1; }

fixture=$(mktemp -d)
registration="$fixture/registration.plist"
document="$registration"
helper="$fixture/helper-b"
if [[ "$RECHECK_CASE" == linked ]]; then
    document="$fixture/linked.plist"
    ln -s "$document" "$registration"
fi

write_registration() {
    printf '<plist version="1.0"><dict><key>Program</key><string>%s</string></dict></plist>\n' \
        "$fixture/helper-$1" > "$document"
    /usr/bin/perl -MTime::HiRes=utime -e 'utime($ARGV[0], $ARGV[0], $ARGV[1]) == 1 or die $!' "$2" "$document"
}

reference_scan=false
_mole_materialize_bounded_sudo_find() {
    if [[ "$reference_scan" == "true" && "$3" == "/Library/LaunchDaemons" ]]; then
        printf '%s\0' "$registration" > "$1"
    else
        : > "$1"
    fi
}

_mole_bounded_sudo() {
    shift
    if [[ "$*" == "-n true" ]]; then return 0; fi
    [[ "${1:-}" == -n && "${2:-}" == /usr/libexec/PlistBuddy ]] || return 99
    shift 2
    [[ "$#" -ge 3 && "${!#}" == "$registration" ]] || return 99
    local reads_program=false plist_rc=0
    # Rewrite after the executable has been read, whether the caller reads
    # the Program key or a full XML snapshot of this registration.
    case "$#:$1:$2" in
        "3:-c:Print :ProgramArguments:0") ;;
        "3:-c:Print :Program") reads_program=true ;;
        "4:-x:-c")
            [[ "$3" == Print ]] || return 99
            reads_program=true
            ;;
        *) return 99 ;;
    esac
    /usr/libexec/PlistBuddy "$@" || plist_rc=$?
    if [[ "$RECHECK_CASE" == during-read && "$reads_program" == true && ! -e "$fixture/rewritten" ]]; then
        write_registration b 1790000000.1
        : > "$fixture/rewritten"
    fi
    return "$plist_rc"
}

# Load the inner helpers without discovering any deletion candidates.
clean_orphaned_system_services
reference_scan=true
check_reference() {
    reference_rc=0
    _orphan_service_helper_is_unreferenced "$helper" "$((SECONDS + 10))" || reference_rc=$?
}

write_registration a 1790000000.1
coarse_identity=$(/usr/bin/stat -f '%d:%i:%m:%z' "$registration")
document_times=$(/usr/bin/stat -f '%Fm:%Fc' "$document")
check_reference
printf 'INITIAL=%s\n' "$reference_rc"
if [[ "$RECHECK_CASE" == during-read ]]; then
    [[ -f "$fixture/rewritten" ]] || exit 1
else
    rewrite_time=1790000000.1
    [[ "$RECHECK_CASE" != linked ]] || rewrite_time=1790000002.2
    write_registration b "$rewrite_time"
fi
[[ "$(/usr/bin/stat -f '%d:%i:%m:%z' "$registration")" == "$coarse_identity" ]] || exit 1
if [[ "$RECHECK_CASE" != linked ]]; then
    changed_times=$(/usr/bin/stat -f '%Fm:%Fc' "$document")
    [[ "${changed_times%:*}" == "${document_times%:*}" && "$changed_times" != "$document_times" ]] || exit 1
fi
[[ "$(/usr/libexec/PlistBuddy -c 'Print :Program' "$registration")" == "$helper" ]] || exit 1
check_reference
printf 'RECHECK=%s\n' "$reference_rc"
EOF
}

@test "orphan helper reference scan re-reads a registration rewritten within the same second" {
    run_orphan_service_registration_recheck same-second
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *$'INITIAL=0\nRECHECK=1'* ]] || { echo "$output"; return 1; }
}

@test "orphan helper reference scan re-reads a linked registration when its target changes" {
    run_orphan_service_registration_recheck linked
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *$'INITIAL=0\nRECHECK=1'* ]] || { echo "$output"; return 1; }
}

@test "orphan helper reference scan retains a helper when its registration changes during parsing" {
    run_orphan_service_registration_recheck during-read
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *$'INITIAL=2\nRECHECK=1'* ]] || { echo "$output"; return 1; }
}

@test "_privileged_helper_bundle_id_from_binary prefers Info.plist bundle ID over directory and executable names" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

plutil() {
  [[ "$*" == *"/Library/PrivilegedHelperTools/com.example.directory.bundle/Contents/Info.plist"* ]] || return 1
  printf '%s\n' "io.github.clash-verge-rev.clash-verge-rev.service"
}

result=$(_privileged_helper_bundle_id_from_binary "/Library/PrivilegedHelperTools/com.example.directory.bundle/Contents/MacOS/clash-verge-service")
printf '%s\n' "$result"
EOF

    [ "$status" -eq 0 ]
    [ "$output" = "io.github.clash-verge-rev.clash-verge-rev.service" ]
}

@test "clean_orphaned_system_services removes orphaned helper despite data protection (#1082)" {
    # The Docker leftover in #1082 survived because should_protect_data matches
    # com.docker.* and blocked cleanup. com.getpostman.* hits the exact same
    # should_protect_data branch; orphan cleanup must call should_protect_path in
    # uninstall mode so a verified orphan is not blocked by data protection.
    # Routed through /Library/LaunchDaemons (always present) rather than
    # /Library/PrivilegedHelperTools (absent on CI runners).
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }

tmp_dir="$(mktemp -d)"
tmp_plist="$tmp_dir/com.getpostman.helper.plist"
# Program points at a missing binary, so the plist is a genuine orphan.
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-binary" "$tmp_plist" 2> /dev/null || true

removed_marker="$tmp_dir/removed"
safe_sudo_remove() {
  echo "removed:$1"
  printf '%s\n' "$1" >> "$removed_marker"
  return 0
}

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$tmp_plist" ;;
      *) : ;;
    esac
    return 0
  fi
  if [[ "$1" == "du" ]]; then
    echo "4 $tmp_plist"
    return 0
  fi
  if [[ "$1" == "launchctl" ]]; then
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Orphaned services · cleaned 1"* ]] || return 1
    [[ "$output" == *"removed:"* ]] || return 1
    [[ "$output" != *"skipped 1 protected"* ]] || return 1
}

@test "clean_orphaned_system_services never nominates a half-removed Symantec or Broadcom agent" {
    # A half-removed endpoint agent leaves launchd plists whose program is gone
    # beside daemons that still run. The vendor's own uninstaller is the way to
    # finish that, so these are never offered as orphans. A genuinely orphaned
    # service in the same scan must still be found, which proves the scan ran.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }

tmp_dir="$(mktemp -d)"
symantec_plist="$tmp_dir/com.symantec.mes.daemon.plist"
broadcom_plist="$tmp_dir/com.broadcom.mes.agent.plist"
orphan_plist="$tmp_dir/com.example.gone.daemon.plist"
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-symantec" "$symantec_plist" > /dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-broadcom" "$broadcom_plist" > /dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-binary" "$orphan_plist" > /dev/null 2>&1 || true

safe_sudo_remove() {
  echo "removed:$1"
  return 0
}

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "test" ]]; then
    return 1
  fi
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$symantec_plist" "$broadcom_plist" "$orphan_plist" ;;
      *) : ;;
    esac
    return 0
  fi
  if [[ "$1" == "du" ]]; then
    echo "4 ${3:-}"
    return 0
  fi
  if [[ "$1" == "launchctl" ]]; then
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned services · cleaned 1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"com.example.gone.daemon.plist"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"com.symantec.mes.daemon.plist"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"com.broadcom.mes.agent.plist"* ]] || { echo "$output"; return 1; }
}

@test "clean_orphaned_system_services never nominates AutoUpdate, MDM, security or VPN services" {
    # Microsoft AutoUpdate serves products no app root proves, and management,
    # security and VPN daemons keep running after their app looks gone. Mole
    # Mac never offers them; a genuine orphan in the same scan still is.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }

tmp_dir="$(mktemp -d)"
plists=()
for id in com.microsoft.autoupdate.helper com.west2online.ClashXPro.ProxyConfigHelper \
    com.jamf.management.daemon io.tailscale.ipn.macsys.network-extension com.example.gone.daemon; do
    /usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-$id" "$tmp_dir/$id.plist" > /dev/null 2>&1 || true
    plists+=("$tmp_dir/$id.plist")
done
# Helper binaries listed straight from PrivilegedHelperTools.
helpers=("$tmp_dir/com.microsoft.autoupdate.helper" "$tmp_dir/io.tailscale.ipn.macsys.helper")
touch "${helpers[@]}"

safe_sudo_remove() {
  echo "removed:$1"
  return 0
}

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "test" ]]; then
    # The protection decides before any binary probe, so the installed
    # helper branch (whose app no root proves) is never reached.
    echo "probe:${3:-}" >> "$tmp_dir/probes"
    return 1
  fi
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "${plists[@]}" ;;
      /Library/PrivilegedHelperTools) printf '%s\0' "${helpers[@]}" ;;
      *) : ;;
    esac
    return 0
  fi
  if [[ "$1" == "du" ]]; then
    echo "4 ${3:-}"
    return 0
  fi
  if [[ "$1" == "launchctl" ]]; then
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
if grep -v 'missing-com.example.gone' "$tmp_dir/probes" 2> /dev/null; then
  echo "probed a protected service"
  exit 1
fi
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned services · cleaned 1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"com.example.gone.daemon.plist"* ]] || { echo "$output"; return 1; }
    local kept
    for kept in com.microsoft.autoupdate.helper ClashXPro com.jamf.management io.tailscale; do
        [[ "$output" != *"$kept"* ]] || { echo "nominated $kept: $output"; return 1; }
    done
}

@test "clean_orphaned_system_services keeps daemons whose binary is root-only readable (#1188)" {
    # Intego-style self-protecting software (antivirus, endpoint agents) makes
    # its install tree root-only readable, so the unprivileged -e probe misses
    # the daemon binary and every one of its LaunchDaemons used to be flagged
    # as an orphan and removed, breaking the product. The binary must be
    # re-probed with sudo before being treated as missing. A genuinely missing
    # binary must still be detected, which also proves the scan actually ran.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }

tmp_dir="$(mktemp -d)"
protected_plist="$tmp_dir/com.example.selfprotect.daemon.plist"
orphan_plist="$tmp_dir/com.example.gone.daemon.plist"
root_only_binary="$tmp_dir/rootonly/selfprotectd"

# PlistBuddy announces "File Doesn't Exist, Will Create" on stdout, which
# would land in $output and trip the negative plist-name assertions below.
/usr/libexec/PlistBuddy -c "Add :Program string $root_only_binary" "$protected_plist" > /dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-binary" "$orphan_plist" > /dev/null 2>&1 || true

safe_sudo_remove() {
  echo "removed:$1"
  return 0
}

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "test" ]]; then
    # Simulate the root-only readable install dir: the binary exists for
    # root but the unprivileged [[ -e ]] probe cannot see it.
    if [[ "${3:-}" == "$root_only_binary" ]]; then
      return 0
    fi
    return 1
  fi
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$protected_plist" "$orphan_plist" ;;
      *) : ;;
    esac
    return 0
  fi
  if [[ "$1" == "du" ]]; then
    echo "4 ${3:-}"
    return 0
  fi
  if [[ "$1" == "launchctl" ]]; then
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Orphaned services · cleaned 1"* ]] || return 1
    [[ "$output" == *"removed:"* ]] || return 1
    [[ "$output" == *"com.example.gone.daemon.plist"* ]] || return 1
    [[ "$output" != *"com.example.selfprotect.daemon.plist"* ]] || return 1
}

@test "clean_orphaned_system_services counts safe_sudo protected skips as protected (#1141)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=false MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { echo "debug: $*"; }
should_protect_path() {
  if [[ "${MOLE_UNINSTALL_MODE:-0}" == "1" ]]; then
    return 1
  fi
  return 0
}

tmp_dir="$(mktemp -d)"
tmp_plist="$tmp_dir/com.adobe.example.plist"
cat > "$tmp_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.adobe.example</string>
    <key>Program</key>
    <string>$tmp_dir/missing-binary</string>
</dict>
</plist>
PLIST

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$tmp_plist" ;;
      *) : ;;
    esac
    return 0
  fi
  if [[ "$1" == "du" ]]; then
    echo "4 $tmp_plist"
    return 0
  fi
  if [[ "$1" == "launchctl" ]]; then
    echo "launchctl-called"
    return 0
  fi
  if [[ "$1" == "rm" ]]; then
    echo "rm-called"
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Found 1 orphaned"* ]] || return 1
    [[ "$output" == *"Orphaned services · skipped 1 protected"* ]] || return 1
    [[ "$output" != *"rm-called"* ]] || return 1
    [[ "$output" != *"Failed to remove orphaned service"* ]] || return 1
}

@test "clean_orphaned_system_services dry-run skips protected paths (#886)" {
    # MOLE_TEST_NO_AUTH=0 overrides the CI default (=1) so the function actually
    # runs past the auth-skip guard in apps.sh; the sudo() mock satisfies the
    # `sudo -n true` probe.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { echo "debug: $*"; }

should_protect_path() { return 0; }

tmp_dir="$(mktemp -d)"
tmp_plist="$tmp_dir/com.microsoft.office.licensingV2.helper.plist"
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-protected-helper" "$tmp_plist" 2>/dev/null || true

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$tmp_plist" ;;
      *) : ;;
    esac
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    # `|| return 1` after each assertion ensures bats fails as soon as one fails
    # (bare `[[ ]]` in the middle of a test body gets swallowed by the next
    # passing command; see #886 review notes).
    [ "$status" -eq 0 ]
    [[ "$output" == *"Found 1 orphaned"* ]] || return 1
    [[ "$output" == *"skipped 1 protected"* ]] || return 1
    [[ "$output" != *"Would remove orphaned service"* ]] || return 1
}

@test "clean_orphaned_system_services dry-run keeps what the real sink would refuse (#2140)" {
    # Same fixture and stub as the real-run case above: uninstall mode lets a
    # vendor helper plist through the first check, and the sink's validation
    # then refuses it by name. Both runs must report it as protected.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { echo "debug: $*"; }
should_protect_path() {
  if [[ "${MOLE_UNINSTALL_MODE:-0}" == "1" ]]; then
    return 1
  fi
  return 0
}

tmp_dir="$(mktemp -d)"
tmp_plist="$tmp_dir/com.adobe.example.plist"
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-helper" "$tmp_plist" 2>/dev/null || true

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$tmp_plist" ;;
      *) : ;;
    esac
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Found 1 orphaned"* ]] || return 1
    [[ "$output" == *"skipped 1 protected"* ]] || return 1
    [[ "$output" != *"Would remove orphaned service"* ]] || return 1
}

@test "a service named after an installed app is not orphaned when its program is gone (#2111)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { echo "debug: $*"; }
should_protect_path() { return 1; }
# Only the app itself is installed; no app carries the agent's own id, and
# the vendor alone (two parts) must never count as an owner.
scan_installed_apps() { printf '%s\n' com.example com.example.vendorapp com.other.app > "$1"; }

tmp_dir="$(mktemp -d)"
owned="$tmp_dir/com.example.vendorapp.status.agent.plist"
stray="$tmp_dir/com.example.goneapp.status.agent.plist"
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-agent" "$owned" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-agent" "$stray" 2>/dev/null || true

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$owned" "$stray" ;;
      *) : ;;
    esac
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Found 1 orphaned"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Would remove orphaned service: "*"com.example.goneapp.status.agent.plist"* ]] || return 1
    [[ "$output" != *"Would remove orphaned service: "*"com.example.vendorapp.status.agent.plist"* ]] || return 1
}

@test "a service whose program is on an unplugged /Volumes disk is not orphaned" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { echo "debug: $*"; }
should_protect_path() { return 1; }
scan_installed_apps() { printf '%s\n' com.other.app > "$1"; }

tmp_dir="$(mktemp -d)"
offline="$tmp_dir/com.example.backuptool.daemon.plist"
gone="$tmp_dir/com.example.goneapp.daemon.plist"
doubled="$tmp_dir/com.example.syncagent.daemon.plist"
/usr/libexec/PlistBuddy -c "Add :Program string /Volumes/MoleOfflineDisk/BackupTool.app/Contents/MacOS/backupd" "$offline" > /dev/null
/usr/libexec/PlistBuddy -c "Add :Program string //Volumes/MoleOfflineDisk/SyncAgent/syncd" "$doubled" > /dev/null
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-daemon" "$gone" > /dev/null
[[ ! -e /Volumes/MoleOfflineDisk ]] || exit 1

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$offline" "$doubled" "$gone" ;;
      *) : ;;
    esac
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Found 1 orphaned"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Would remove orphaned service: "*"com.example.goneapp.daemon.plist"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Would remove orphaned service: "*"com.example.backuptool.daemon.plist"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Would remove orphaned service: "*"com.example.syncagent.daemon.plist"* ]] || { echo "$output"; return 1; }
}

@test "an unreadable installed-app list keeps a service whose program is gone, and a signal cancels (#2111)" {
    # Positive control: a scan that succeeds and claims nothing leaves the
    # helper orphaned, so the fixture does reach the label check.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true SCAN_RC=0 /bin/bash --noprofile --norc "$BATS_TEST_DIRNAME/helpers/orphan_label_index_case.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"installed-app scan asked"* && "$output" == *"Would remove orphaned service"* ]] || { echo "$output"; return 1; }

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true SCAN_RC=1 /bin/bash --noprofile --norc "$BATS_TEST_DIRNAME/helpers/orphan_label_index_case.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"installed-app scan asked"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Would remove orphaned service"* ]] || { echo "$output"; return 1; }

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true SCAN_RC=130 /bin/bash --noprofile --norc "$BATS_TEST_DIRNAME/helpers/orphan_label_index_case.sh"
    [ "$status" -eq 130 ] || { echo "status=$status $output"; return 1; }
    [[ "$output" == *"installed-app scan asked"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Would remove orphaned service"* ]] || return 1
}

@test "the orphan vendor guard covers the vendors uninstall sends to their own uninstallers" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
for id in com.kaspersky.kav.downloader com.teamviewer.Helper com.avast.hub.agent com.avg.hub.agent \
    com.paloaltonetworks.gp.pangpsd com.cisco.secureclient.vpnagentd com.cisco.anyconnect.vpnagentd \
    com.trendmicro.icore.wp com.sentinel-labs.agent com.malwarebytes.mbam.rtprotection.daemon \
    com.kandji.agent com.google.santa.daemon com.objective-see.lulu com.microsoft.intune.agent; do
    _orphan_service_vendor_protected "$id" "" || { echo "UNPROTECTED:$id"; exit 1; }
done
for id in com.cisco.webexmeetingsapp.agent com.avast.securebrowser.updater com.trendmicro.cleanerone.helper \
    com.alibaba.dingtalk.helper com.example.plainapp.helper; do
    if _orphan_service_vendor_protected "$id" ""; then echo "OVERMATCH:$id"; exit 1; fi
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "clean_orphaned_system_services dry-run reports unprotected orphans (#886)" {
    # MOLE_TEST_NO_AUTH=0 overrides CI default so the function executes.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { echo "debug: $*"; }

should_protect_path() { return 1; }

tmp_dir="$(mktemp -d)"
tmp_plist="$tmp_dir/com.example.unprotected.orphan.plist"
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-binary" "$tmp_plist" 2>/dev/null || true

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$tmp_plist" ;;
      *) : ;;
    esac
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Found 1 orphaned"* ]] || return 1
    [[ "$output" == *"Would remove orphaned service"* ]] || return 1
    [[ "$output" != *"Skipping protected"* ]] || return 1
}

@test "clean_orphaned_system_services dry-run writes orphan paths to the export list (#1210)" {
    # MOLE_TEST_NO_AUTH=0 overrides CI default so the function executes.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }

should_protect_path() { return 1; }

tmp_dir="$(mktemp -d)"
tmp_plist="$tmp_dir/com.example.exported.orphan.plist"
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-binary" "$tmp_plist" > /dev/null 2>&1 || true

EXPORT_LIST_FILE="$tmp_dir/clean-list.txt"
touch "$EXPORT_LIST_FILE"

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$tmp_plist" ;;
      *) : ;;
    esac
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
echo "--- export list ---"
cat "$EXPORT_LIST_FILE"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"found dry"* ]] || return 1
    [[ "$output" == *"com.example.exported.orphan.plist  # "* ]] || return 1
}

@test "_container_stub_app_exists assumes installed when mdfind times out (#1584)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
run_with_timeout() { return 124; }
rc=0
_container_stub_app_exists "com.example.missing" "/Applications/Missing.app" || rc=$?
printf 'RC=%s\n' "$rc"
run_with_timeout() { return 130; }
rc=0
_container_stub_app_exists "com.example.missing" "/Applications/Missing.app" || rc=$?
printf 'INT_RC=%s\n' "$rc"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=0"* ]] || return 1
    [[ "$output" == *"INT_RC=130"* ]]
}

@test "clean_orphaned_container_stubs removes stub container when app is uninstalled" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

# Pin the app-existence probe: the hardcoded example bundle id may match an
# app that is actually installed on the developer's machine.
_container_stub_app_exists() { return 1; }

# Stub container: only the metadata plist, no Data/ subdir
stub="$HOME/Library/Containers/com.macpaw.CleanMyMac-mas"
mkdir -p "$stub"
touch "$stub/.com.apple.containermanagerd.metadata.plist"

# Canonical app path does not exist (uninstalled)
# mdfind returns nothing (uninstalled)
mdfind() { echo ""; return 0; }
run_with_timeout() { shift; "$@"; }
note_activity() { :; }
debug_log() { :; }
is_path_whitelisted() { return 1; }

files_cleaned=0
total_items=0
total_size_cleaned=0

clean_orphaned_container_stubs

if [[ ! -d "$stub" ]]; then
    echo "PASS: stub removed"
else
    echo "FAIL: stub still exists"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS: stub removed"* ]] || return 1
    [[ "$output" == *"Orphaned app container stubs"* ]]
}

@test "clean_orphaned_container_stubs previews the stub a real run removes" {
    # The real recorder, not a stub of it: it refuses ~/Library/Containers.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true MOLE_DRY_RUN=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=true
_container_stub_app_exists() { return 1; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
containers="$HOME/Library/Containers"
for name in com.macpaw.CleanMyMac-preview com.macpaw.CleanMyMac-listed; do
    mkdir -p "$containers/$name"
    touch "$containers/$name/.com.apple.containermanagerd.metadata.plist"
done
WHITELIST_PATTERNS=("$containers/com.macpaw.CleanMyMac-listed")
CLEAN_PREVIEW_LEDGER_FILE="$HOME/stub-preview.ledger"
: > "$CLEAN_PREVIEW_LEDGER_FILE"
TRACK_SECTION=1
SECTION_ACTIVITY=0
clean_orphaned_container_stubs
echo "ACTIVITY=$SECTION_ACTIVITY"
tr '\0' '\n' < "$CLEAN_PREVIEW_LEDGER_FILE" | grep "^$containers/" | sort -u | sed "s#^$containers/#LEDGER:#"
[[ -d "$containers/com.macpaw.CleanMyMac-preview" ]] || exit 1
rm -rf "$containers/com.macpaw.CleanMyMac-preview" "$containers/com.macpaw.CleanMyMac-listed"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned app container stubs"*"1 stubs dry"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LEDGER:com.macpaw.CleanMyMac-preview"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"LEDGER:com.macpaw.CleanMyMac-listed"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"ACTIVITY=1"* ]] || { echo "$output"; return 1; }
}

@test "clean_orphaned_container_stubs preserves content that appears during removal" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

# Pin the app-existence probe: the hardcoded example bundle id may match an
# app that is actually installed on the developer's machine.
_container_stub_app_exists() { return 1; }

stub="$HOME/Library/Containers/com.macpaw.CleanMyMac-mas"
mkdir -p "$stub"
touch "$stub/.com.apple.containermanagerd.metadata.plist"

fake_bin="$(mktemp -d "$HOME/fake-bin.XXXXXX")"
cat > "$fake_bin/rm" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
target=""
for arg in "$@"; do
    target="$arg"
done
if [[ -n "$target" ]]; then
    if [[ -d "$target" ]]; then
        touch "$target/raced-content"
    else
        parent=$(dirname "$target")
        touch "$parent/raced-content"
    fi
fi
exec /bin/rm "$@"
SH
chmod +x "$fake_bin/rm"
PATH="$fake_bin:$PATH"
export PATH
hash -r

mdfind() { echo ""; return 0; }
run_with_timeout() { shift; "$@"; }
note_activity() { :; }
debug_log() { :; }
is_path_whitelisted() { return 1; }

files_cleaned=0
total_items=0
total_size_cleaned=0

clean_orphaned_container_stubs

if [[ -f "$stub/raced-content" ]]; then
    echo "PASS: race content preserved"
else
    echo "FAIL: race content was deleted"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS: race content preserved"* ]] || return 1
    [[ "$output" == *"could not be removed"* ]]
}

@test "container stub removal must bypass safe_remove because Containers are protected" {
    # Guard for the "tidy the outlier back into the house pattern" trap: routing
    # _remove_verified_container_stub through safe_remove looks like a cleanup
    # win, but should_protect_path blankets ~/Library/Containers, so the shared
    # helper refuses the stub and the cleaner silently stops working. This test
    # pins the REASON the carve-out exists, so the next refactor sees it fail.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
source "$PROJECT_ROOT/lib/core/common.sh"
# common.sh turns errexit on; the probes below are EXPECTED to return 1.
set +e

# Keep this policy probe independent of the checkout location. A detached
# worktree commonly lives below /private/var/folders, whose children are
# intentionally accepted as disposable temp data before app protection runs.
stub="/Users/mole-clean-apps-fixture-$$/Library/Containers/com.macpaw.CleanMyMac-mas"
plist="$stub/.com.apple.containermanagerd.metadata.plist"

validate_path_for_deletion "$stub" > /dev/null 2>&1
echo "validate_dir_rc=$?"
validate_path_for_deletion "$plist" > /dev/null 2>&1
echo "validate_plist_rc=$?"
EOF

    [ "$status" -eq 0 ]
    # Both must be REFUSED by the shared validator; that is exactly why the
    # stub remover keeps its own narrow guards plus a raw rm/rmdir.
    [[ "$output" == *"validate_dir_rc=1"* ]] || return 1
    [[ "$output" == *"validate_plist_rc=1"* ]] || return 1
}

@test "container stub sink keeps the metadata plist when its sibling listing fails" {
    # The sink's own sibling check used to pipe find into grep -q under
    # pipefail, so a failing find read as "no siblings" and the plist of a
    # container that still held Data/ was removed before rmdir refused.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

stub="$HOME/Library/Containers/com.macpaw.CleanMyMac-sink-unknown"
plist="$stub/.com.apple.containermanagerd.metadata.plist"
mkdir -p "$stub/Data"
touch "$plist"

find() { return 1; }
rc=0
_remove_verified_container_stub "$stub" "$plist" > /dev/null 2>&1 || rc=$?
unset -f find
echo "rc=$rc"
[[ -f "$plist" ]] && echo "plist=kept" || echo "plist=removed"
[[ -d "$stub/Data" ]] && echo "data=kept" || echo "data=removed"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"rc=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"plist=kept"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"data=kept"* ]] || { echo "$output"; return 1; }
}

@test "clean_orphaned_container_stubs preserves container when app is installed" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

stub="$HOME/Library/Containers/com.macpaw.CleanMyMac-mas"
mkdir -p "$stub"
touch "$stub/.com.apple.containermanagerd.metadata.plist"

# Simulate the app installed in a user-level Applications directory.
mkdir -p "$HOME/Applications/CleanMyMac X.app"

mdfind() { echo ""; return 0; }
run_with_timeout() { shift; "$@"; }
note_activity() { :; }
debug_log() { :; }
is_path_whitelisted() { return 1; }
files_cleaned=0
total_items=0
total_size_cleaned=0

clean_orphaned_container_stubs

if [[ -d "$stub" ]]; then
    echo "PASS: stub preserved"
else
    echo "FAIL: stub was wrongly removed"
    exit 1
fi

EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS: stub preserved"* ]]
}

@test "clean_orphaned_container_stubs preserves container with Data subdirectory" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

# Container has a Data/ subtree: real sandbox data, must NOT be deleted
stub="$HOME/Library/Containers/com.macpaw.CleanMyMac-mas"
mkdir -p "$stub/Data/Library/Preferences"
touch "$stub/.com.apple.containermanagerd.metadata.plist"
touch "$stub/Data/Library/Preferences/settings.plist"

mdfind() { echo ""; return 0; }
run_with_timeout() { shift; "$@"; }
note_activity() { :; }
debug_log() { :; }
is_path_whitelisted() { return 1; }

files_cleaned=0
total_items=0
total_size_cleaned=0

clean_orphaned_container_stubs

if [[ -d "$stub/Data" ]]; then
    echo "PASS: data container preserved"
else
    echo "FAIL: data container was wrongly removed"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS: data container preserved"* ]]
}

@test "clean_orphaned_container_stubs preserves non-metadata-only container" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

stub="$HOME/Library/Containers/com.macpaw.CleanMyMac-mas"
mkdir -p "$stub"
touch "$stub/.com.apple.containermanagerd.metadata.plist"
touch "$stub/session.lock"

mdfind() { echo ""; return 0; }
run_with_timeout() { shift; "$@"; }
note_activity() { :; }
debug_log() { :; }
is_path_whitelisted() { return 1; }

files_cleaned=0
total_items=0
total_size_cleaned=0

clean_orphaned_container_stubs

if [[ -f "$stub/session.lock" ]]; then
    echo "PASS: non-stub container preserved"
else
    echo "FAIL: non-stub container was wrongly removed"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS: non-stub container preserved"* ]]
}

@test "clean_orphaned_system_services tolerates all-whitelisted orphans on /bin/bash 3.2 (#1127)" {
    # macOS ships /bin/bash 3.2 (Apple does not upgrade past it, GPLv3) and
    # lib/clean/apps.sh runs under `set -u`, where bash 3.2 treats "${empty[@]}"
    # as an unbound variable rather than an empty expansion. When orphans are
    # found but every one is whitelisted, kept_files ends up empty and the
    # whitelist filter's `orphaned_files=("${kept_files[@]}")` aborted the whole
    # clean run with "kept_files[@]: unbound variable". Force /bin/bash so the
    # 3.2 expansion behaviour is exercised regardless of any newer bash on PATH.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }

should_protect_path() { return 1; }
# Every detected orphan is whitelisted, so kept_files stays empty.
is_path_whitelisted() { return 0; }
WHITELIST_PATTERNS=("com.example.*")

tmp_dir="$(mktemp -d)"
tmp_plist="$tmp_dir/com.example.whitelisted.orphan.plist"
/usr/libexec/PlistBuddy -c "Add :Program string $tmp_dir/missing-binary" "$tmp_plist" 2> /dev/null || true

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    case "$2" in
      /Library/LaunchDaemons) printf '%s\0' "$tmp_plist" ;;
      *) : ;;
    esac
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"unbound variable"* ]] || return 1
    # Whitelisted orphan must be filtered out, so nothing is reported for removal.
    [[ "$output" != *"Would remove orphaned service"* ]] || return 1
}

@test "installed-app scan reads wrapped bundles and tolerates a missing bundle id" {
	# Same two shapes that broke the uninstall scan: an iOS app on Apple
	# Silicon keeps its plist under Wrapper/<name>.app, and vendor launchers
	# ship one with no CFBundleIdentifier. Both used to fail the scan closed,
	# which skipped App leftovers entirely. A plist that will not parse still
	# must fail closed, because there the id may exist and be unreadable.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
rm -f "$HOME/.cache/mole/installed_apps_cache"

apps="$HOME/Applications"
rm -rf "$apps"; mkdir -p "$apps/Good.app/Contents" "$apps/Wrapped.app/Wrapper/Inner.app" "$apps/NoId.app/Contents"
plist() {
	cat > "$1" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>$2</dict></plist>
PLIST
}
plist "$apps/Good.app/Contents/Info.plist" '<key>CFBundleIdentifier</key><string>com.example.good</string>'
plist "$apps/Wrapped.app/Wrapper/Inner.app/Info.plist" '<key>CFBundleIdentifier</key><string>com.example.wrapped</string>'
plist "$apps/NoId.app/Contents/Info.plist" '<key>CFBundleExecutable</key><string>run.sh</string>'

debug_log() { :; }
scan_installed_apps "$HOME/installed.txt" || { echo "SCAN_FAILED"; exit 1; }
grep -Fxq "com.example.good" "$HOME/installed.txt" || { echo "MISSING_GOOD"; exit 1; }
grep -Fxq "com.example.wrapped" "$HOME/installed.txt" || { echo "MISSING_WRAPPED"; exit 1; }

# A plist that cannot be parsed still fails the scan closed.
printf 'not a plist' > "$apps/NoId.app/Contents/Info.plist"
rm -f "$HOME/.cache/mole/installed_apps_cache"
if scan_installed_apps "$HOME/installed2.txt"; then
	echo "CORRUPT_NOT_FAILED"; exit 1
fi
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "installed-app scan reads mixed-case outer and wrapped app bundles" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
rm -f "$HOME/.cache/mole/installed_apps_cache"

apps="$HOME/Applications"
rm -rf "$apps"
mkdir -p "$apps/Upper.APP/Contents" "$apps/Wrapped.APP/Wrapper/Inner.APP"
plist() {
	cat > "$1" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>$2</dict></plist>
PLIST
}
plist "$apps/Upper.APP/Contents/Info.plist" '<key>CFBundleIdentifier</key><string>com.example.upper</string>'
plist "$apps/Wrapped.APP/Wrapper/Inner.APP/Info.plist" '<key>CFBundleIdentifier</key><string>com.example.wrapped-upper</string>'

debug_log() { :; }
scan_installed_apps "$HOME/installed.txt" || { echo "SCAN_FAILED"; exit 1; }
grep -Fxq "com.example.upper" "$HOME/installed.txt" || { echo "MISSING_UPPER"; exit 1; }
grep -Fxq "com.example.wrapped-upper" "$HOME/installed.txt" || { echo "MISSING_WRAPPED_UPPER"; exit 1; }
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "installed-app scan reads a PlayCover launcher alias through its bundle and still fails closed on a look-alike" {
	# The alias has no Contents/, only a copy of the bundle's Info.plist and
	# links back into the PlayCover container. Before this it failed the scan
	# closed and skipped App leftovers for every PlayCover user. Only the strict
	# alias shape counts; a directory that merely resembles it stays unreadable.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
rm -f "$HOME/.cache/mole/installed_apps_cache"
apps="$HOME/Applications"
bundle="$HOME/Library/Containers/io.playcover.PlayCover/Applications/com.example.game.app"
rm -rf "$apps" "$HOME/Library/Containers/io.playcover.PlayCover"
mkdir -p "$apps/Good.app/Contents" "$apps/PlayCover/Game.app" "$bundle"
plist='<?xml version="1.0"?><!DOCTYPE plist><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>%s</string></dict></plist>'
printf "$plist" com.example.good > "$apps/Good.app/Contents/Info.plist"
printf "$plist" com.example.game > "$bundle/Info.plist"
cp "$bundle/Info.plist" "$apps/PlayCover/Game.app/Info.plist"
: > "$bundle/Assets.car"
ln -s "$bundle/Assets.car" "$apps/PlayCover/Game.app/Assets.car"
debug_log() { :; }
scan_installed_apps "$HOME/installed.txt" || { echo "SCAN_FAILED"; exit 1; }
grep -Fxq "com.example.good" "$HOME/installed.txt" || { echo "MISSING_GOOD"; exit 1; }
grep -Fxq "com.example.game" "$HOME/installed.txt" || { echo "MISSING_GAME"; exit 1; }

# A flat directory outside the PlayCover launcher folder is not that alias.
mkdir -p "$apps/Lookalike.app"
printf "$plist" com.example.lookalike > "$apps/Lookalike.app/Info.plist"
rm -f "$HOME/.cache/mole/installed_apps_cache"
if scan_installed_apps "$HOME/installed2.txt"; then
	echo "LOOKALIKE_NOT_FAILED"; exit 1
fi
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "installed-app scan reads a flat bundle with its executable and fails closed on other flat layouts (#2044)" {
    run env HOME="$HOME/flat-bundle-scan" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
app="$HOME/Applications/NetBird UI.app"
mkdir -p "$app"
cat > "$app/Info.plist" <<'PLIST'
<?xml version="1.0"?>
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>io.netbird.client</string>
    <key>CFBundleExecutable</key><string>netbird-ui</string>
</dict></plist>
PLIST
printf '#!/bin/sh\n' > "$app/netbird-ui"
chmod +x "$app/netbird-ui"
# Limit app enumeration to the fixture even when the host has NetBird installed.
find() {
    case "$1" in
        "$HOME/Applications"|*/LaunchAgents) /usr/bin/find "$@" ;;
    esac
}
expect_scan_failure() {
    rm -f "$HOME/.cache/mole/installed_apps_cache"
    if scan_installed_apps "$HOME/$1.txt"; then
        echo "NOT_FAILED_$1"
        exit 1
    fi
    [[ "$MOLE_APP_SCAN_FAILURE_DETAIL" == "~/Applications/NetBird UI.app" ]] || exit 1
}
scan_installed_apps "$HOME/installed.txt"
grep -Fxq io.netbird.client "$HOME/installed.txt" || exit 1

# The executable has to be a real file next to the plist, not a link into
# somewhere else, which is how a PlayCover alias is built.
mv "$app/netbird-ui" "$HOME/netbird-ui"
ln -s "$HOME/netbird-ui" "$app/netbird-ui"
expect_scan_failure linked-executable
rm "$app/netbird-ui"
expect_scan_failure missing-executable
# A path in CFBundleExecutable could hide a linked folder from the link check.
mkdir -p "$HOME/elsewhere"
cp "$HOME/netbird-ui" "$HOME/elsewhere/netbird-ui"
ln -s "$HOME/elsewhere" "$app/sub"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable sub/netbird-ui" "$app/Info.plist"
expect_scan_failure executable-path
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable netbird-ui" "$app/Info.plist"
rm "$app/sub"
mv "$HOME/netbird-ui" "$app/netbird-ui"

# A Contents/ directory means a normal bundle whose plist is missing.
mkdir "$app/Contents"
expect_scan_failure with-contents
rmdir "$app/Contents"

# A root plist that does not parse may hide a real id.
printf 'not a plist' > "$app/Info.plist"
expect_scan_failure unreadable
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "installed-app scan skips an iOS app with a dangling WrappedBundle symlink" {
	# AudioCopy.app has no Contents/, a WrappedBundle symlink into a Wrapper/
	# that does not exist, so no readable plist anywhere. It owns no
	# bundle-id-named data, so skipping it invents no orphan; before this it
	# failed the whole App-leftovers scan closed on that machine.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
rm -f "$HOME/.cache/mole/installed_apps_cache"
apps="$HOME/Applications"
rm -rf "$apps"
mkdir -p "$apps/Good.app/Contents" "$apps/AudioCopy.app"
ln -s "Wrapper/AudioCopy.app" "$apps/AudioCopy.app/WrappedBundle"
printf '%s' '<?xml version="1.0"?><!DOCTYPE plist><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.good</string></dict></plist>' > "$apps/Good.app/Contents/Info.plist"
debug_log() { :; }
scan_installed_apps "$HOME/installed.txt" || { echo "SCAN_FAILED"; exit 1; }
grep -Fxq "com.example.good" "$HOME/installed.txt" || { echo "MISSING_GOOD"; exit 1; }
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "installed-app scan still fails closed on a plist-less app with no dangling wrapper" {
	# The dangling-symlink skip is narrow: an app with no plist and no
	# WrappedBundle symlink at all keeps failing the scan closed, since its
	# identity is genuinely unknown rather than provably absent.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
rm -f "$HOME/.cache/mole/installed_apps_cache"
apps="$HOME/Applications"
rm -rf "$apps"
mkdir -p "$apps/Good.app/Contents" "$apps/Mystery.app/Contents"
printf '%s' '<?xml version="1.0"?><!DOCTYPE plist><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.good</string></dict></plist>' > "$apps/Good.app/Contents/Info.plist"
debug_log() { :; }
if scan_installed_apps "$HOME/installed.txt"; then
  echo "SCAN_SUCCEEDED_UNEXPECTEDLY"; exit 1
fi
EOF
	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
}

@test "clean_orphaned_system_services keeps a spinner up while it rechecks candidates" {
    mole_test_fake_command mdfind
    local order_log="$BATS_TEST_TMPDIR/orphan-order.log"
    : > "$order_log"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ORDER_LOG="$order_log" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 DRY_RUN=true MOLE_DRY_RUN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
# The label check reads one installed-app list; an empty one keeps this case
# independent of the apps and caches other cases leave in the shared HOME.
scan_installed_apps() { : > "$1"; }

# Every hook appends to one file because the sizing call runs inside a
# command substitution whose output is captured.
start_section_spinner() { echo "START:${1:-}" >> "$ORDER_LOG"; }
stop_section_spinner() { echo "STOP" >> "$ORDER_LOG"; }
note_activity() { echo "PRINTED" >> "$ORDER_LOG"; }
debug_log() { :; }

tmp_dir="$(mktemp -d)"
tmp_plist="$tmp_dir/com.sogou.test.plist"
cat > "$tmp_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.sogou.test</string>
    <key>Program</key>
    <string>$tmp_dir/missing-binary</string>
</dict>
</plist>
PLIST

sudo() {
  if [[ "$1" == "-n" && "$2" == "true" ]]; then
    return 0
  fi
  [[ "${1:-}" == "-n" ]] && shift
  if [[ "$1" == "find" ]]; then
    printf '%s\0' "$tmp_plist"
    return 0
  fi
  if [[ "$1" == "du" ]]; then
    echo "SIZED" >> "$ORDER_LOG"
    echo "4 $tmp_plist"
    return 0
  fi
  command "$@"
}

clean_orphaned_system_services
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned services · "*" found dry"* ]] || { echo "$output"; return 1; }
    local order
    order=$(grep -v '^START:Scanning' "$order_log" | tr '\n' '|')
    # The per-candidate work runs under the "Checking" spinner, and the
    # result line prints only after that spinner stops.
    [[ "$order" == *"START:Checking orphaned system services...|SIZED|"*"STOP|PRINTED"* ]] || { echo "$order"; return 1; }
}

@test "scan_installed_apps keeps batch IDs aligned when an earlier plist appears mid-scan" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"

# Fix discovery order and keep the host's applications out of the batch.
mkdir -p "$HOME/bin" "$HOME/Applications/"{Alpha,Beta}.app/Contents
cat > "$HOME/bin/find" <<'FIND'
#!/bin/bash
if [[ $1 == "$HOME/Applications" ]]; then
    printf '%s\0' "$HOME/Applications/Alpha.app" "$HOME/Applications/Beta.app"
fi
FIND
chmod +x "$HOME/bin/find"
export PATH="$HOME/bin:$PATH"
alpha="$HOME/Applications/Alpha.app/Contents/Info.plist"
beta="$HOME/Applications/Beta.app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string com.example.beta" "$beta" >/dev/null
_mole_plutil_batch_extract_cfbundle_ids() {
    [[ $# -eq 3 && $3 == "$beta" ]] || return 1
    /usr/bin/plutil -extract CFBundleIdentifier raw "$beta" > "$1" || return 1
    # Alpha finishes installing after only Beta was submitted.
    /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string com.example.alpha" "$alpha" >/dev/null
}
scan_installed_apps "$HOME/cold"
create_temp_dir() { return 1; }
scan_installed_apps "$HOME/warm"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -Fxq "com.example.alpha" "$BATS_TEST_TMPDIR/cold"
    grep -Fxq "com.example.beta" "$BATS_TEST_TMPDIR/cold"
    cmp "$BATS_TEST_TMPDIR/cold" "$BATS_TEST_TMPDIR/warm"
}

@test "installed app bundle scan batches Info.plist reads and preserves fail-closed fallback" {
    rm -rf "${HOME:?}/Applications" "${HOME:?}/.cache/mole"
    mkdir -p "$HOME/Applications/Alpha.app/Contents" \
        "$HOME/Applications/Beta.app/Contents" \
        "$HOME/Applications/NoId.app/Contents"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string com.example.alpha" \
        "$HOME/Applications/Alpha.app/Contents/Info.plist" >/dev/null
    /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string com.example.beta" \
        "$HOME/Applications/Beta.app/Contents/Info.plist" >/dev/null
    /usr/libexec/PlistBuddy -c "Add :CFBundleName string NoId" \
        "$HOME/Applications/NoId.app/Contents/Info.plist" >/dev/null

    local installed_out="$HOME/installed_bundles.txt"
    local batch_calls_log="$HOME/batch_calls.log"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" INSTALLED_OUT="$installed_out" BATCH_LOG="$batch_calls_log" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
_orig_batch=$(declare -f _mole_plutil_batch_extract_cfbundle_ids)
eval "${_orig_batch/_mole_plutil_batch_extract_cfbundle_ids ()/_mole_plutil_batch_extract_cfbundle_ids_orig ()}"
_mole_plutil_batch_extract_cfbundle_ids() {
    printf 'BATCH:%d\n' $(($# - 2)) >> "$BATCH_LOG"
    _mole_plutil_batch_extract_cfbundle_ids_orig "$@"
}
scan_installed_apps "$INSTALLED_OUT"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx "com.example.alpha" "$installed_out"
    grep -qx "com.example.beta" "$installed_out"
    ! grep -qx "NoId" "$installed_out" || return 1
    grep -q "^BATCH:" "$batch_calls_log"

    # Corrupt plist must still fail a cold scan closed.
    rm -rf "${HOME:?}/.cache/mole"
    mkdir -p "$HOME/Applications/Broken.app/Contents"
    printf 'not a valid plist' > "$HOME/Applications/Broken.app/Contents/Info.plist"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" INSTALLED_OUT="$installed_out" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
scan_installed_apps "$INSTALLED_OUT"
EOF
    [ "$status" -ne 0 ]
}

@test "scan_installed_apps indexes real bundles but skips broken and cyclic app links" {
    local fixture="$BATS_TEST_TMPDIR/home" apps="$BATS_TEST_TMPDIR/home/Applications"
    mkdir -p "$fixture/bin" "$apps/Real.app/Contents"
    /usr/bin/plutil -create xml1 "$apps/Real.app/Contents/Info.plist"
    /usr/bin/plutil -insert CFBundleIdentifier -string com.example.real "$apps/Real.app/Contents/Info.plist"
    ln -s "$fixture/Missing.app" "$apps/Broken.app"
    ln -s Loop.app "$apps/Loop.app"

    # Keep the real find predicates for the fixture and exclude host inventories.
    cat > "$fixture/bin/find" <<'SH'
#!/bin/sh
[ "$1" = "$HOME/Applications" ] || exit 0
exec /usr/bin/find "$@"
SH
    printf '#!/bin/sh\nexit 0\n' > "$fixture/bin/lsappinfo"
    chmod +x "$fixture/bin/find" "$fixture/bin/lsappinfo"
    # A missing fixture would make exclusion pass without exercising the scan.
    [[ -L "$apps/Broken.app" && -L "$apps/Loop.app" ]] || return 1
    _scan_launch_agent_claims "$fixture" PATH="$fixture/bin:$PATH"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = com.example.real ] || return 1
    [[ -L "$apps/Broken.app" && -L "$apps/Loop.app" ]]
}

@test "scan_installed_apps skips a link to a file when stat resolves its trailing slash" {
    local fixture="$BATS_TEST_TMPDIR/home" apps="$BATS_TEST_TMPDIR/home/Applications"
    mkdir -p "$fixture/bin" "$apps/Real.app/Contents"
    /usr/bin/plutil -create xml1 "$apps/Real.app/Contents/Info.plist"
    /usr/bin/plutil -insert CFBundleIdentifier -string com.example.real "$apps/Real.app/Contents/Info.plist"
    ln -s "$apps/Real.app/Contents/Info.plist" "$apps/File.app"
    cat > "$fixture/bin/find" <<'SH'
#!/bin/sh
[ "$1" = "$HOME/Applications" ] || exit 0
exec /usr/bin/find "$@"
SH
    # macOS 26 runners answer this way at times instead of "Not a directory".
    cat > "$fixture/bin/stat" <<'SH'
#!/bin/sh
for last; do :; done
case "$last" in
    */File.app/) echo asked >> "$HOME/stat-asked"; echo "Regular File"; exit 0 ;;
esac
exec /usr/bin/stat "$@"
SH
    printf '#!/bin/sh\nexit 0\n' > "$fixture/bin/lsappinfo"
    chmod +x "$fixture/bin/find" "$fixture/bin/stat" "$fixture/bin/lsappinfo"
    run env HOME="$fixture" PROJECT_ROOT="$PROJECT_ROOT" PATH="$fixture/bin:$PATH" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
STAT_BSD="$HOME/bin/stat"
scan_installed_apps "$HOME/installed"
/bin/cat "$HOME/installed"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"com.example.real"* ]] || return 1
    [ -s "$fixture/stat-asked" ]
}

@test "a linked app protects its helper until removed (#2459)" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
mkdir -p "$HOME/bin" "$HOME/Applications" "$HOME/vendor/Real.app/Contents"
cat > "$HOME/bin/find" <<'SH'
#!/bin/sh
[ "$1" = "$HOME/Applications" ] || exit 0
exec /usr/bin/find "$@"
SH
printf '#!/bin/sh\nexit 0\n' > "$HOME/bin/lsappinfo"
chmod +x "$HOME/bin/find" "$HOME/bin/lsappinfo"
export PATH="$HOME/bin:$PATH"
apps="$HOME/Applications"
target="$HOME/vendor/Real.app"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string org.example.linked' "$target/Contents/Info.plist"
ln -s "$target" "$apps/Linked App.app"
ln -s missing "$apps/Dead.app"
ln -s Loop.app "$apps/Loop.app"
ln -s "$target/Contents/Info.plist" "$apps/File.app"
# Exercise only the two read-only predicates, leaving the no-auth gate intact.
eval "$(sed -n '/^    _orphan_service_label_has_installed_app() {/,/^    }$/p; /^    _live_helper_app_ruled_out() {/,/^    }$/p' "$PROJECT_ROOT/lib/clean/apps.sh")"
declare -F _orphan_service_label_has_installed_app _live_helper_app_ruled_out >/dev/null
bundle_has_installed_app() { return 1; }
mole_spotlight_answers_bundle_queries() { return 0; }
service_cleanup_deadline=$((SECONDS + 60))
helper=org.example.linked.helper
cache="$HOME/.cache/mole/installed_apps_cache"
for phase in fresh legacy denied removed; do
    case "$phase" in
        legacy) printf '%s\n' org.example.other '# mole-installed-apps-cache:v3:complete' > "$cache" ;;
        denied)
            mv "$cache" "$HOME/expired"
            STAT_BSD=/usr/bin/false
            ;;
        removed)
            [[ ! -e "$cache" ]] || exit 1
            STAT_BSD=/usr/bin/stat
            mv "$apps/Linked App.app" "$HOME/detached"
            ;;
    esac
    orphan_app_index_state=""
    rc=0
    _live_helper_app_ruled_out "$helper" || rc=$?
    echo "$phase:${orphan_app_index_state}:$rc"
    if [[ "$phase" == denied ]]; then
        [[ "$orphan_app_index_state" == unavailable && $rc -eq 1 ]] || exit 1
        continue
    fi
    [[ "$orphan_app_index_state" == ready ]] || exit 1
    if [[ "$phase" == removed ]]; then
        [[ $rc -eq 0 ]] || exit 1
    else
        [[ $rc -eq 1 ]] || exit 1
        grep -Fxq org.example.linked "$orphan_app_index"
    fi
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"fresh:ready:1"* ]] || return 1
    [[ "$output" == *"legacy:ready:1"* ]] || return 1
    [[ "$output" == *"denied:unavailable:1"* ]] || return 1
    [[ "$output" == *"removed:ready:0"* ]]
}

@test "installed application inventory rejects a truncated path and an exhausted worker budget" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/apps.sh"
mkdir -p "$HOME/bin" "$HOME/Applications"
printf '#!/bin/sh\nexit 0\n' > "$HOME/bin/lsappinfo"
cat > "$HOME/bin/find" <<'SH'
#!/bin/sh
[ "$1" = "$HOME/Applications" ] || exit 0
if [ "$MODE" = truncated ]; then
    printf '%s' "$HOME/Applications/Incomplete.app"
else
    printf '%s\0' "$HOME/Applications/Linked.app"
fi
SH
chmod +x "$HOME/bin/find" "$HOME/bin/lsappinfo"
export PATH="$HOME/bin:$PATH"
ln -s missing "$HOME/Applications/Linked.app"
for MODE in truncated expired; do
    export MODE
    if [[ "$MODE" == expired ]]; then
        _mole_timeout_with_deadline() { return 124; }
    fi
    if scan_installed_apps "$HOME/list"; then exit 1; fi
    [[ ! -e "$HOME/.cache/mole/installed_apps_cache" ]] || exit 1
done
EOF
    [ "$status" -eq 0 ]
}
