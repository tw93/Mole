#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home dev-extended
}

teardown_file() {
    mole_test_teardown_home
}

@test "clean_dev_elixir cleans hex cache" {
    mkdir -p "$HOME/.mix" "$HOME/.hex"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "$2"; }
clean_dev_elixir
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Hex cache"* ]]
}

@test "clean_dev_elixir does not clean mix archives" {
    mkdir -p "$HOME/.mix/archives"
    touch "$HOME/.mix/archives/test_tool.ez"

    # Source and run the function
    source "$PROJECT_ROOT/lib/core/common.sh"
    source "$PROJECT_ROOT/lib/clean/dev.sh"
    # shellcheck disable=SC2329
    safe_clean() { :; }
    clean_dev_elixir > /dev/null 2>&1 || true

    # Verify the file still exists
    [ -f "$HOME/.mix/archives/test_tool.ez" ]
}

@test "Haskell has no cleanup stage at all" {
    # ~/.cabal/packages is the source-tarball store cabal resolves builds
    # against and ~/.stack/programs holds Stack-installed GHC compilers, so
    # neither is a redundant copy Mole can drop. The stage was removed rather
    # than emptied; a no-op stage would invite someone to refill it.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
declare -f clean_dev_haskell > /dev/null 2>&1 && echo "STAGE_STILL_DEFINED"
declare -f clean_developer_tools | grep -c clean_dev_haskell || true
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"STAGE_STILL_DEFINED"* ]] || return 1
    [[ "$output" == *"0"* ]]
}

@test "no cleanup call site targets the cabal or stack stores" {
    # Comment lines are stripped first: the notes explaining why these paths
    # are excluded name the paths, and matching prose instead of code is how a
    # guard like this reports a false failure.
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
sed 's/#.*$//' "$PROJECT_ROOT/lib/clean/dev.sh" |
    grep -nE '(safe_clean|mole_delete|clean_tool_cache|safe_remove)[^#]*(\.cabal/packages|\.stack/programs)' || true
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ -z "$output" ]] || {
        echo "unexpected cleanup call site: $output"
        return 1
    }
}

@test "clean_dev_ocaml cleans opam cache" {
    mkdir -p "$HOME/.opam"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "$2"; }
clean_dev_ocaml
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Opam cache"* ]]
}

@test "check_android_ndk reports multiple NDK versions" {
    run /bin/bash -c 'HOME=$(mktemp -d) && mkdir -p "$HOME/Library/Android/sdk/ndk"/{21.0.1,22.0.0,20.0.0} && source "${0%/clean/dev.sh}/core/common.sh" && source "$0" && note_activity() { :; } && check_android_ndk' "$PROJECT_ROOT/lib/clean/dev.sh"

    [ "$status" -eq 0 ]
    local plain
    plain=$(printf '%s' "$output" | sed $'s/\033\\[[0-9;]*m//g')
    [[ "$plain" == *"Android NDK versions · 3 · 20.0.0 and 21.0.1 besides 22.0.0"* ]] || { echo "$plain"; return 1; }
}

@test "check_android_ndk silent when only one NDK" {
    run /bin/bash -c 'HOME=$(mktemp -d) && mkdir -p "$HOME/Library/Android/sdk/ndk/22.0.0" && source "${0%/clean/dev.sh}/core/common.sh" && source "$0" && note_activity() { :; } && check_android_ndk' "$PROJECT_ROOT/lib/clean/dev.sh"

    [ "$status" -eq 0 ]
    [[ "$output" != *"NDK versions"* ]]
}

@test "clean_xcode_device_support handles empty directories under nounset" {
    local ds_dir="$HOME/EmptyDeviceSupport"
    mkdir -p "$ds_dir"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
safe_clean() { :; }
clean_xcode_device_support "$HOME/EmptyDeviceSupport" "iOS DeviceSupport"
echo "survived"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"survived"* ]]
}

@test "empty Xcode roots do not register active cleanup families" {
    local doc_root="$HOME/DocumentationCacheSingle"
    local simulator_root="$HOME/SystemCoreSimulatorCachesEmpty"
    mkdir -p "$doc_root" "$simulator_root"
    touch "$doc_root/DeveloperDocumentation.index"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$doc_root" \
        MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$simulator_root" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
note_activity() { :; }
clean_xcode_documentation_cache
clean_xcode_system_coresimulator_caches
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]]
}

@test "clean_xcode_device_support skips while Xcode tooling is active" {
    local ds_dir="$HOME/ActiveDeviceSupport"
    mkdir -p "$ds_dir/17.0" "$ds_dir/17.1" "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { [[ "$*" == *"xcodebuild"* ]]; }
safe_clean() { echo "UNEXPECTED_CLEAN:$*"; }
clean_xcode_device_support "$HOME/ActiveDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"iOS DeviceSupport · skipped"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]] || return 1
}

@test "clean_xcode_device_support preserves every version when metadata is unreadable" {
    local ds_dir="$HOME/UnreadableDeviceSupport"
    mkdir -p "$ds_dir/17.0" "$ds_dir/17.1" "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 1; }
stat() { return 9; }
STAT_BSD=stat
safe_clean() { echo "UNEXPECTED_CLEAN:$*"; }
clean_xcode_device_support "$HOME/UnreadableDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"iOS DeviceSupport · skipped (metadata unavailable)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]] || return 1
}

@test "clean_xcode_device_support keeps two newest versions and removes only older versions" {
    local ds_dir="$HOME/RetainedDeviceSupport"
    mkdir -p "$ds_dir/17.0" "$ds_dir/17.1" "$ds_dir/17.2"
    touch -t 202601010000 "$ds_dir/17.0"
    touch -t 202602010000 "$ds_dir/17.1"
    touch -t 202603010000 "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 1; }
safe_remove() { command rm -rf "$1"; }
safe_clean() { :; }
clean_xcode_device_support "$HOME/RetainedDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ ! -e "$ds_dir/17.0" ]] || return 1
    [[ -d "$ds_dir/17.1" && -d "$ds_dir/17.2" ]]
}

@test "clean_xcode_device_support keeps newline-containing paths byte-exact" {
    local ds_dir="$HOME/NewlineDeviceSupport"
    local newline_a="$ds_dir/Current"$'\n'"A"
    local newline_b="$ds_dir/Current"$'\n'"B"
    mkdir -p "$ds_dir/Current" "$newline_a" "$newline_b" "$ds_dir/Old"
    touch -t 202601010000 "$ds_dir/Old"
    touch -t 202602010000 "$newline_b"
    touch -t 202603010000 "$newline_a"
    touch -t 202604010000 "$ds_dir/Current"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 1; }
safe_remove() { command rm -rf "$1"; }
safe_clean() { :; }
clean_xcode_device_support "$HOME/NewlineDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ -d "$ds_dir/Current" && -d "$newline_a" ]] || return 1
    [[ ! -e "$newline_b" && ! -e "$ds_dir/Old" ]]
}

@test "clean_xcode_device_support fails closed when process state is unknown" {
    local ds_dir="$HOME/UnknownProcessDeviceSupport"
    mkdir -p "$ds_dir/17.0" "$ds_dir/17.1" "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 2; }
safe_remove() { echo "UNEXPECTED_REMOVE:$*"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$*"; }
clean_xcode_device_support "$HOME/UnknownProcessDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"iOS DeviceSupport · skipped (process state unknown)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_"* ]] || return 1
    [[ -d "$ds_dir/17.0" && -d "$ds_dir/17.1" && -d "$ds_dir/17.2" ]]
}

@test "clean_xcode_device_support rechecks tooling before destructive work" {
    local ds_dir="$HOME/RacingDeviceSupport"
    mkdir -p "$ds_dir/17.0" "$ds_dir/17.1" "$ds_dir/17.2"
    touch -t 202601010000 "$ds_dir/17.0"
    touch -t 202602010000 "$ds_dir/17.1"
    touch -t 202603010000 "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
probe_round=0
_xcode_xctest_devices_process_running() {
    probe_round=$((probe_round + 1))
    [[ $probe_round -ge 2 ]]
}
safe_remove() { echo "UNEXPECTED_REMOVE:$*"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$*"; }
clean_xcode_device_support "$HOME/RacingDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"iOS DeviceSupport · stopped"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_"* ]] || return 1
    [[ -d "$ds_dir/17.0" && -d "$ds_dir/17.1" && -d "$ds_dir/17.2" ]]
}

@test "clean_xcode_device_support reports completed removals before a tooling race stops it" {
    local ds_dir="$HOME/PartialDeviceSupport"
    mkdir -p "$ds_dir/17.0" "$ds_dir/17.1" "$ds_dir/17.2" "$ds_dir/17.3"
    touch -t 202601010000 "$ds_dir/17.0"
    touch -t 202602010000 "$ds_dir/17.1"
    touch -t 202603010000 "$ds_dir/17.2"
    touch -t 202604010000 "$ds_dir/17.3"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
cleanup_result_color_kb() { echo ""; }
bytes_to_human() { echo "$1 bytes"; }
get_path_size_kb() { echo 1; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
safe_remove() { command rm -rf "$1"; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN"; }

probe_round=0
_xcode_xctest_devices_process_running() {
    probe_round=$((probe_round + 1))
    if [[ $probe_round -le 3 ]]; then
        return 1
    fi
    return 0
}

clean_xcode_device_support "$HOME/PartialDeviceSupport" "iOS DeviceSupport"
remaining=$(command find "$HOME/PartialDeviceSupport" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
[[ "$remaining" -eq 3 ]] || { echo "WRONG_REMAINING:$remaining"; exit 1; }
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"iOS DeviceSupport · removed 1 old versions"* ]] || return 1
    [[ "$output" != *"iOS DeviceSupport · stopped"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]]
}

@test "clean_xcode_device_support does not defer after the only stale version is removed" {
    local ds_dir="$HOME/CompletedDeviceSupport"
    mkdir -p "$ds_dir/17.0" "$ds_dir/17.1" "$ds_dir/17.2"
    touch -t 202601010000 "$ds_dir/17.0"
    touch -t 202602010000 "$ds_dir/17.1"
    touch -t 202603010000 "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
cleanup_result_color_kb() { echo ""; }
bytes_to_human() { echo "$1 bytes"; }
get_path_size_kb() { echo 1; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
_xcode_xctest_devices_process_running() {
    [[ -e "$HOME/device-support-removal-complete" ]] && return 0
    return 1
}
safe_remove() {
    command rm -rf "$1"
    : > "$HOME/device-support-removal-complete"
}
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN"; }

clean_xcode_device_support "$HOME/CompletedDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"iOS DeviceSupport · removed 1 old versions"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]] || return 1
    [[ ! -e "$ds_dir/17.0" && -d "$ds_dir/17.1" && -d "$ds_dir/17.2" ]]
}

@test "clean_xcode_device_support does not defer when only whitelisted inner caches remain" {
    local ds_dir="$HOME/CompletedWhitelistedDeviceSupport"
    local kept_cache="$ds_dir/17.2/Symbols/System/Library/Caches/whitelisted"
    mkdir -p "$ds_dir/17.0" "$ds_dir/17.1" "$(dirname "$kept_cache")"
    touch "$kept_cache"
    touch -t 202601010000 "$ds_dir/17.0"
    touch -t 202602010000 "$ds_dir/17.1"
    touch -t 202603010000 "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
target="$HOME/CompletedWhitelistedDeviceSupport/17.2/Symbols/System/Library/Caches/whitelisted"
note_activity() { :; }
cleanup_result_color_kb() { echo ""; }
bytes_to_human() { echo "$1 bytes"; }
get_path_size_kb() { echo 1; }
should_protect_path() { return 1; }
is_path_whitelisted() { [[ "$1" == "$target" ]]; }
_xcode_xctest_devices_process_running() {
    [[ -e "$HOME/device-support-whitelist-removal-complete" ]] && return 0
    return 1
}
safe_remove() {
    command rm -rf "$1"
    : > "$HOME/device-support-whitelist-removal-complete"
}
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN"; }

clean_xcode_device_support "$HOME/CompletedWhitelistedDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"iOS DeviceSupport · removed 1 old versions"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]] || return 1
    [[ ! -e "$ds_dir/17.0" && -f "$kept_cache" ]]
}

@test "clean_xcode_device_support ignores active whitelist-only stale versions" {
    local ds_dir="$HOME/WhitelistedDeviceSupport"
    mkdir -p "$ds_dir/17.0" "$ds_dir/17.1" "$ds_dir/17.2"
    touch -t 202601010000 "$ds_dir/17.0"
    touch -t 202602010000 "$ds_dir/17.1"
    touch -t 202603010000 "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
target="$HOME/WhitelistedDeviceSupport/17.0"
should_protect_path() { return 1; }
is_path_whitelisted() { [[ "$1" == "$target" ]]; }
_xcode_xctest_devices_process_running() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_remove() { echo "UNEXPECTED_REMOVE:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$2"; }

clean_xcode_device_support "$HOME/WhitelistedDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]]
}

@test "clean_xcode_device_support ignores active compiled-model-only stale versions" {
    local ds_dir="$HOME/CompiledDeviceSupport"
    mkdir -p "$ds_dir/17.0/com.apple.e5rt.e5bundlecache" "$ds_dir/17.1" "$ds_dir/17.2"
    touch -t 202601010000 "$ds_dir/17.0"
    touch -t 202602010000 "$ds_dir/17.1"
    touch -t 202603010000 "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_xcode_xctest_devices_process_running() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_remove() { echo "UNEXPECTED_REMOVE:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$1"; }
clean_xcode_device_support "$HOME/CompiledDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]]
}

@test "clean_xcode_device_support dry run does not double-count stale inner caches" {
    local ds_dir="$HOME/PreviewDeviceSupport"
    mkdir -p \
        "$ds_dir/17.0/Symbols/System/Library/Caches/stale-cache" \
        "$ds_dir/17.1/Symbols/System/Library/Caches/kept-cache" \
        "$ds_dir/17.2"
    touch -t 202601010000 "$ds_dir/17.0"
    touch -t 202602010000 "$ds_dir/17.1"
    touch -t 202603010000 "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
bytes_to_human() { echo "$1 bytes"; }
get_path_size_kb() { echo 1; }
_xcode_xctest_devices_process_running() { return 1; }
record_dry_run_cleanup_target() { printf 'RECORD:%s\n' "$1"; }
safe_clean() {
    local count=$# index=1 arg
    for arg in "$@"; do
        [[ $index -lt $count ]] && printf 'SAFE:%s\n' "$arg"
        index=$((index + 1))
    done
}
clean_xcode_device_support "$HOME/PreviewDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RECORD:$ds_dir/17.0"* ]] || return 1
    [[ "$output" == *"SAFE:$ds_dir/17.1/Symbols/System/Library/Caches/kept-cache"* ]] || return 1
    [[ "$output" != *"SAFE:$ds_dir/17.0/Symbols/System/Library/Caches/stale-cache"* ]]
}

@test "clean_xcode_device_support previews eligible inner cache under an excluded stale root" {
    local ds_dir="$HOME/PreviewExcludedDeviceSupport"
    mkdir -p \
        "$ds_dir/17.0/com.apple.e5rt.e5bundlecache" \
        "$ds_dir/17.0/Symbols/System/Library/Caches/eligible" \
        "$ds_dir/17.1" \
        "$ds_dir/17.2"
    touch -t 202601010000 "$ds_dir/17.0"
    touch -t 202602010000 "$ds_dir/17.1"
    touch -t 202603010000 "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
bytes_to_human() { echo "$1 bytes"; }
get_path_size_kb() { echo 1; }
_xcode_xctest_devices_process_running() { return 1; }
record_dry_run_cleanup_target() { printf 'RECORD:%s\n' "$1"; }
safe_clean() {
    local count=$# index=1 arg
    for arg in "$@"; do
        [[ $index -lt $count ]] && printf 'SAFE:%s\n' "$arg"
        index=$((index + 1))
    done
}
clean_xcode_device_support "$HOME/PreviewExcludedDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"RECORD:$ds_dir/17.0"* ]] || return 1
    [[ "$output" == *"SAFE:$ds_dir/17.0/Symbols/System/Library/Caches/eligible"* ]]
}

@test "clean_xcode_device_support rechecks tooling after the destructive size probe" {
    local ds_dir="$HOME/PostSizeDeviceSupport"
    mkdir -p "$ds_dir/17.0" "$ds_dir/17.1" "$ds_dir/17.2"
    touch -t 202601010000 "$ds_dir/17.0"
    touch -t 202602010000 "$ds_dir/17.1"
    touch -t 202603010000 "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
safe_remove() { echo "UNEXPECTED_REMOVE:$1"; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN"; }

get_path_size_kb() {
    printf 'size\n' >> "$HOME/device-size-probes"
    size_round=$(wc -l < "$HOME/device-size-probes" | tr -d ' ')
    [[ $size_round -ge 1 ]] && touch "$HOME/xcode-started"
    echo 1
}
_xcode_xctest_devices_process_running() {
    [[ -e "$HOME/xcode-started" ]] && return 0
    return 1
}

rm -f "$HOME/xcode-started" "$HOME/device-size-probes"
clean_xcode_device_support "$HOME/PostSizeDeviceSupport" "iOS DeviceSupport"
[[ -d "$HOME/PostSizeDeviceSupport/17.0" ]] || { echo "WRONG: old version removed"; exit 1; }
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"iOS DeviceSupport · stopped"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_"* ]]
}

@test "clean_xcode_device_support passes its measured size to the real deletion sink" {
    local ds_dir="$HOME/DeviceSupportRealSink"
    mkdir -p "$ds_dir/17.0" "$ds_dir/17.1" "$ds_dir/17.2"
    touch -t 202601010000 "$ds_dir/17.0"
    touch -t 202602010000 "$ds_dir/17.1"
    touch -t 202603010000 "$ds_dir/17.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DEVICE_SUPPORT_KEEP=2 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
safe_clean() { :; }
get_path_size_kb() {
    printf 'size\n' >> "$HOME/device-real-size-probes"
    local round
    round=$(wc -l < "$HOME/device-real-size-probes" | tr -d ' ')
    [[ $round -ge 2 ]] && touch "$HOME/xcode-started"
    echo 1
}
_xcode_xctest_devices_process_running() {
    [[ -e "$HOME/xcode-started" ]] && return 0
    return 1
}

rm -f "$HOME/xcode-started" "$HOME/device-real-size-probes"
clean_xcode_device_support "$HOME/DeviceSupportRealSink" "iOS DeviceSupport"
[[ ! -e "$HOME/DeviceSupportRealSink/17.0" ]] || { echo "WRONG: old version remains"; exit 1; }
[[ ! -e "$HOME/xcode-started" ]] || { echo "WRONG: deletion sink repeated size probe"; exit 1; }
[[ "$(wc -l < "$HOME/device-real-size-probes" | tr -d ' ')" -eq 1 ]] || exit 1
printf 'COUNTERS:%s:%s:%s\n' "$files_cleaned" "$total_size_cleaned" "$total_items"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"COUNTERS:1:1:1"* ]]
}

@test "clean_xcode_documentation_cache keeps newest DeveloperDocumentation index" {
    local doc_root="$HOME/DocumentationCache"
    mkdir -p "$doc_root"
    touch "$doc_root/DeveloperDocumentation.index"
    touch "$doc_root/DeveloperDocumentation-16.0.index"
    touch -t 202402010000 "$doc_root/DeveloperDocumentation.index"
    touch -t 202401010000 "$doc_root/DeveloperDocumentation-16.0.index"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$doc_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
# Without this the real pgrep runs against the host, so the result depends on
# whether the developer happens to have Xcode open. The sibling case mocks the
# running side; this one has to mock the not-running side.
pgrep() { return 1; }
_coresimulator_booted_device_state() { return 1; }
has_sudo_session() { return 0; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
_sim_runtime_size_kb() { echo 2; }
safe_sudo_remove() {
    local target="$1"
    echo "CLEAN:$target:Xcode documentation cache (old indexes)"
}
clean_xcode_documentation_cache
printf 'COUNTERS:%s:%s:%s\n' "$files_cleaned" "$total_size_cleaned" "$total_items"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"CLEAN:$doc_root/DeveloperDocumentation-16.0.index:Xcode documentation cache (old indexes)"* ]] || return 1
    [[ "$output" != *"CLEAN:$doc_root/DeveloperDocumentation.index:Xcode documentation cache (old indexes)"* ]] || return 1
    [[ "$output" == *"COUNTERS:1:2:1"* ]]
}

@test "clean_xcode_documentation_cache skips when Xcode is running" {
    local doc_root="$HOME/DocumentationCache"
    mkdir -p "$doc_root"
    touch "$doc_root/DeveloperDocumentation.index"
    touch "$doc_root/DeveloperDocumentation-16.0.index"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$doc_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 0; }
safe_sudo_remove() { echo "UNEXPECTED_SAFE_SUDO_REMOVE"; }
clean_xcode_documentation_cache
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"Xcode documentation cache · skipped"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_SUDO_REMOVE"* ]]
}

@test "clean_xcode_documentation_cache does not defer whitelist-only stale indexes" {
    local doc_root="$HOME/DocumentationCacheWhitelistOnly"
    local stale="$doc_root/DeveloperDocumentation-16.0.index"
    mkdir -p "$doc_root"
    touch "$doc_root/DeveloperDocumentation.index" "$stale"
    touch -t 202602010000 "$doc_root/DeveloperDocumentation.index"
    touch -t 202601010000 "$stale"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$doc_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
target="$MOLE_XCODE_DOCUMENTATION_CACHE_DIR/DeveloperDocumentation-16.0.index"
should_protect_path() { return 1; }
is_path_whitelisted() { [[ "$1" == "$target" ]]; }
_xcode_xctest_devices_process_running() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_sudo_remove() { echo "UNEXPECTED_REMOVE:$1"; }
clean_xcode_documentation_cache
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_xcode_documentation_cache ignores symlink and compiled-model-only stale indexes" {
    local doc_root="$HOME/DocumentationCachePolicyOnly"
    local outside="$HOME/DocumentationCachePolicyOutside"
    mkdir -p "$doc_root/DeveloperDocumentation-15.0.index/com.apple.e5rt.e5bundlecache"
    touch "$doc_root/DeveloperDocumentation.index" "$outside"
    ln -s "$outside" "$doc_root/DeveloperDocumentation-16.0.index"
    touch -t 202603010000 "$doc_root/DeveloperDocumentation.index"
    touch -t 202602010000 "$outside"
    touch -t 202601010000 "$doc_root/DeveloperDocumentation-15.0.index"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$doc_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_xcode_xctest_devices_process_running() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_DRY_CLEAN:$1"; }
safe_sudo_remove() { echo "UNEXPECTED_REAL_CLEAN:$1"; }
for DRY_RUN in false true; do
    clean_xcode_documentation_cache
done
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DRY_CLEAN"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REAL_CLEAN"* ]]
}

@test "clean_xcode_documentation_cache preserves newline-containing index paths" {
    local doc_root="$HOME/DocumentationCacheNewline"
    local newline_index=$'DeveloperDocumentation-16.0\njunk.index'
    mkdir -p "$doc_root"
    touch "$doc_root/DeveloperDocumentation.index" \
        "$doc_root/DeveloperDocumentation-15.0.index" \
        "$doc_root/$newline_index"
    touch -t 202603010000 "$doc_root/DeveloperDocumentation.index"
    touch -t 202601010000 "$doc_root/DeveloperDocumentation-15.0.index"
    touch -t 202602010000 "$doc_root/$newline_index"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$doc_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
newline_index=$'DeveloperDocumentation-16.0\njunk.index'
_xcode_xctest_devices_process_running() { return 1; }
has_sudo_session() { return 0; }
_sim_runtime_size_kb() { echo 1; }
safe_sudo_remove() { command rm -rf "$1"; }
clean_xcode_documentation_cache
[[ -e "$MOLE_XCODE_DOCUMENTATION_CACHE_DIR/DeveloperDocumentation.index" ]] || exit 1
[[ ! -e "$MOLE_XCODE_DOCUMENTATION_CACHE_DIR/DeveloperDocumentation-15.0.index" ]] || exit 1
[[ ! -e "$MOLE_XCODE_DOCUMENTATION_CACHE_DIR/$newline_index" ]] || exit 1
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "clean_xcode_documentation_cache skips when the process probe fails" {
    local doc_root="$HOME/DocumentationCacheProbeError"
    mkdir -p "$doc_root"
    touch "$doc_root/DeveloperDocumentation.index" "$doc_root/DeveloperDocumentation-16.0.index"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$doc_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 2; }
safe_sudo_remove() { echo "UNEXPECTED_SAFE_SUDO_REMOVE"; }
clean_xcode_documentation_cache
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Xcode documentation cache · skipped (process state unknown)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_SUDO_REMOVE"* ]]
}

@test "clean_xcode_documentation_cache rechecks tooling after sudo authorization" {
    local doc_root="$HOME/DocumentationCacheSudoRace"
    mkdir -p "$doc_root"
    touch "$doc_root/DeveloperDocumentation.index" "$doc_root/DeveloperDocumentation-16.0.index"
    touch -t 202602010000 "$doc_root/DeveloperDocumentation.index"
    touch -t 202601010000 "$doc_root/DeveloperDocumentation-16.0.index"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$doc_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
has_sudo_session() { return 1; }
mole_report_program_status() { echo "STATUS:$*"; }
ensure_sudo_session() { echo AUTH; touch "$HOME/xcode-started"; return 0; }
_sim_runtime_size_kb() { echo 1; }
_xcode_xctest_devices_process_running() {
    [[ -e "$HOME/xcode-started" ]] && return 0
    return 1
}
safe_sudo_remove() { echo "UNEXPECTED_REMOVE:$1"; return 0; }

rm -f "$HOME/xcode-started"
clean_xcode_documentation_cache
[[ -e "$MOLE_XCODE_DOCUMENTATION_CACHE_DIR/DeveloperDocumentation-16.0.index" ]] || exit 1
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *$'STATUS:blocked auth\nAUTH\nSTATUS:working'* ]] || return 1
    [[ "$output" != *"Xcode documentation cache · stopped"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_xcode_documentation_cache reports a stop after partial removal" {
    local doc_root="$HOME/DocumentationCachePartialRace"
    mkdir -p "$doc_root"
    touch "$doc_root/DeveloperDocumentation.index" "$doc_root/DeveloperDocumentation-16.0.index" "$doc_root/DeveloperDocumentation-15.0.index"
    touch -t 202603010000 "$doc_root/DeveloperDocumentation.index"
    touch -t 202602010000 "$doc_root/DeveloperDocumentation-16.0.index"
    touch -t 202601010000 "$doc_root/DeveloperDocumentation-15.0.index"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$doc_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
has_sudo_session() { return 0; }
_sim_runtime_size_kb() { echo 1; }
_xcode_xctest_devices_process_running() {
    [[ -e "$HOME/xcode-started" ]] && return 0
    return 1
}
safe_sudo_remove() {
    command rm -rf "$1"
    touch "$HOME/xcode-started"
}

rm -f "$HOME/xcode-started"
clean_xcode_documentation_cache
remaining=$(command find "$MOLE_XCODE_DOCUMENTATION_CACHE_DIR" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')
[[ "$remaining" -eq 2 ]] || { echo "WRONG_REMAINING:$remaining"; exit 1; }
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Xcode documentation cache · removed 1 old indexes"* ]] || return 1
    [[ "$output" != *"Xcode documentation cache · stopped"* ]]
}

@test "clean_xcode_documentation_cache does not report clean after a protected item and stop" {
    local doc_root="$HOME/DocumentationCacheProtectedRace"
    mkdir -p "$doc_root"
    touch "$doc_root/DeveloperDocumentation.index" "$doc_root/DeveloperDocumentation-16.0.index" "$doc_root/DeveloperDocumentation-15.0.index"
    touch -t 202603010000 "$doc_root/DeveloperDocumentation.index"
    touch -t 202602010000 "$doc_root/DeveloperDocumentation-16.0.index"
    touch -t 202601010000 "$doc_root/DeveloperDocumentation-15.0.index"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$doc_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
is_path_whitelisted() { return 1; }
should_protect_path() {
    if [[ "$1" == *"DeveloperDocumentation-16.0.index" ]]; then
        touch "$HOME/xcode-started"
        return 0
    fi
    return 1
}
has_sudo_session() { return 0; }
_sim_runtime_size_kb() { echo 1; }
_xcode_xctest_devices_process_running() {
    [[ -e "$HOME/xcode-started" ]] && return 0
    return 1
}
safe_sudo_remove() { echo "UNEXPECTED_REMOVE:$1"; return 0; }

rm -f "$HOME/xcode-started"
clean_xcode_documentation_cache
remaining=$(command find "$MOLE_XCODE_DOCUMENTATION_CACHE_DIR" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')
[[ "$remaining" -eq 3 ]] || { echo "WRONG_REMAINING:$remaining"; exit 1; }
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Xcode documentation cache · skipped 1 protected items"* ]] || return 1
    [[ "$output" != *"Xcode documentation cache · stopped"* ]] || return 1
    [[ "$output" != *"already clean"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_xcode_documentation_cache keeps whitelisted indexes out of the skipped count" {
    local doc_root mode
    for mode in whitelist protect; do
        doc_root="$HOME/DocumentationCacheSkipCount-$mode"
        rm -rf "$doc_root"
        mkdir -p "$doc_root"
        touch "$doc_root/DeveloperDocumentation.index" "$doc_root/DeveloperDocumentation-16.0.index" "$doc_root/DeveloperDocumentation-15.0.index"
        touch -t 202603010000 "$doc_root/DeveloperDocumentation.index"
        touch -t 202602010000 "$doc_root/DeveloperDocumentation-16.0.index"
        touch -t 202601010000 "$doc_root/DeveloperDocumentation-15.0.index"

        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_DOCUMENTATION_CACHE_DIR="$doc_root" MODE="$mode" \
            /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
kept="$MOLE_XCODE_DOCUMENTATION_CACHE_DIR/DeveloperDocumentation-16.0.index"
is_path_whitelisted() { [[ "$MODE" == whitelist && "$1" == "$kept" ]]; }
should_protect_path() { [[ "$MODE" == protect && "$1" == "$kept" ]]; }
has_sudo_session() { return 0; }
_sim_runtime_size_kb() { echo 1; }
_xcode_xctest_devices_process_running() { return 1; }
safe_sudo_remove() { echo "REMOVE:$1"; }
clean_xcode_documentation_cache
EOF
        [ "$status" -eq 0 ] || {
            echo "$output"
            return 1
        }
        [[ "$output" == *"Xcode documentation cache · removed 1 old indexes"* ]] || return 1
        [[ "$output" == *"REMOVE:$doc_root/DeveloperDocumentation-15.0.index"* ]] || return 1
        [[ "$output" != *"REMOVE:$doc_root/DeveloperDocumentation-16.0.index"* ]] || return 1
        if [[ "$mode" == whitelist ]]; then
            [[ "$output" != *"skipped"* ]] || return 1
        else
            [[ "$output" == *"Xcode documentation cache · skipped 1 protected items"* ]] || return 1
        fi
    done
}

@test "clean_xcode_system_coresimulator_caches keeps whitelisted entries out of the skipped count" {
    local cache_root mode
    for mode in whitelist protect; do
        cache_root="$HOME/SystemCoreSimulatorSkipCount-$mode"
        rm -rf "$cache_root"
        mkdir -p "$cache_root/dyld" "$cache_root/metadata"

        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" MODE="$mode" \
            /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
kept="$MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR/metadata"
is_path_whitelisted() { [[ "$MODE" == whitelist && "$1" == "$kept" ]]; }
should_protect_path() { [[ "$MODE" == protect && "$1" == "$kept" ]]; }
_coresimulator_activity_state() { return 1; }
has_sudo_session() { return 0; }
get_path_size_kb() { echo 3; }
safe_sudo_remove() { echo "REMOVE:$1"; }
clean_xcode_system_coresimulator_caches
EOF
        [ "$status" -eq 0 ] || {
            echo "$output"
            return 1
        }
        [[ "$output" == *"REMOVE:$cache_root/dyld"* ]] || return 1
        [[ "$output" != *"REMOVE:$cache_root/metadata"* ]] || return 1
        if [[ "$mode" == whitelist ]]; then
            [[ "$output" != *"skipped"* ]] || return 1
        else
            [[ "$output" == *"skipped 1 protected"* ]] || return 1
        fi
    done
}

@test "clean covers every DeviceSupport platform the Xcode uninstall sweep knows" {
    local uninstall_platforms clean_platforms platform
    # shellcheck disable=SC2016  # matches the literal $HOME in the source text
    uninstall_platforms=$(sed -nE 's|.*"\$HOME/Library/Developer/Xcode/([A-Za-z]+) DeviceSupport".*|\1|p' \
        "$PROJECT_ROOT/lib/core/app_protection.sh" | sort -u)
    clean_platforms=$(sed -nE 's|^[[:space:]]*clean_xcode_device_support ~/Library/Developer/Xcode/([A-Za-z]+)\\ DeviceSupport .*|\1|p' \
        "$PROJECT_ROOT/lib/clean/dev.sh" | sort -u)
    [ -n "$uninstall_platforms" ] || return 1
    [ -n "$clean_platforms" ] || return 1
    for platform in $uninstall_platforms; do
        if ! grep -qx "$platform" <<< "$clean_platforms"; then
            echo "clean misses $platform DeviceSupport"
            return 1
        fi
    done
}

@test "clean_xcode_device_support skips all deletion paths while build tooling owns it" {
    local ds_dir="$HOME/OwnedDeviceSupport"
    mkdir -p "$ds_dir/17.0/Symbols/System/Library/Caches" "$ds_dir/17.1" "$ds_dir/17.2"
    touch "$ds_dir/17.0/Symbols/System/Library/Caches/cache" "$ds_dir/device.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { [[ "$1" == -*x && "|$2|" == *"|swift-frontend|"* ]]; }
safe_remove() { echo "UNEXPECTED_SAFE_REMOVE:$1"; return 0; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN:$1"; return 0; }
clean_xcode_device_support "$HOME/OwnedDeviceSupport" "iOS DeviceSupport"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"iOS DeviceSupport · skipped"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_"* ]]
}

@test "clean_xcode_system_coresimulator_caches removes only direct cache children" {
    local cache_root="$HOME/SystemCoreSimulatorCaches"
    mkdir -p "$cache_root/dyld/runtime" "$cache_root/metadata"
    touch "$cache_root/dyld/runtime/cache" "$cache_root/metadata/index"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 1; }
_coresimulator_booted_device_state() { return 1; }
has_sudo_session() { [[ "$cached" == yes ]]; }
mole_report_program_status() { echo "STATUS:$*"; }
ensure_sudo_session() { echo AUTH; return 1; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
get_path_size_kb() { echo 3; }
safe_sudo_remove() { echo "REMOVE:$1"; }
cached=no
clean_xcode_system_coresimulator_caches
echo CACHED
cached=yes
clean_xcode_system_coresimulator_caches
printf 'COUNTERS:%s:%s:%s\n' "$files_cleaned" "$total_size_cleaned" "$total_items"
EOF

    [ "$status" -eq 0 ]
    [[ "${output%%CACHED*}" == $'STATUS:blocked auth\nAUTH\nSTATUS:working\n'*"skipped (sudo denied)"* ]] || return 1
    [[ "${output#*CACHED}" != *STATUS:* ]] || return 1
    [[ "$output" == *"REMOVE:$cache_root/dyld"* ]] || return 1
    [[ "$output" == *"REMOVE:$cache_root/metadata"* ]] || return 1
    [[ "$output"$'\n' != *"REMOVE:$cache_root"$'\n'* ]] || return 1
    [[ "$output" == *"COUNTERS:2:6:1"* ]]
}

@test "clean_xcode_system_coresimulator_caches skips while CoreSimulator is active" {
    local cache_root="$HOME/SystemCoreSimulatorCaches"
    mkdir -p "$cache_root/dyld"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() {
    [[ "$1" == -*x && "|$2|" == *"|Simulator|"* ]] && echo "101 Simulator"
}
debug_log() { echo "DEBUG:$*"; }
safe_sudo_remove() { echo "UNEXPECTED_SAFE_SUDO_REMOVE"; }
clean_xcode_system_coresimulator_caches
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"Xcode Simulator system cache · skipped"* ]] || return 1
    [[ "$output" == *"DEBUG:CoreSimulator process detected: Simulator"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_SUDO_REMOVE"* ]]
}

@test "clean_xcode_system_coresimulator_caches does not defer whitelist-only entries" {
    local cache_root="$HOME/SystemCoreSimulatorWhitelistOnly"
    local target="$cache_root/dyld"
    mkdir -p "$target"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
target="$MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR/dyld"
should_protect_path() { return 1; }
is_path_whitelisted() { [[ "$1" == "$target" ]]; }
_coresimulator_activity_state() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_sudo_remove() { echo "UNEXPECTED_REMOVE:$1"; }
clean_xcode_system_coresimulator_caches
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_xcode_system_coresimulator_caches ignores symlink and compiled-model-only entries" {
    local cache_root="$HOME/SystemCoreSimulatorPolicyOnly"
    local outside="$HOME/SystemCoreSimulatorPolicyOutside"
    mkdir -p "$cache_root/compiled/com.apple.e5rt.e5bundlecache" "$outside"
    ln -s "$outside" "$cache_root/symlink"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_coresimulator_activity_state() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_sudo_remove() { echo "UNEXPECTED_REMOVE:$1"; }
clean_xcode_system_coresimulator_caches
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_xcode_system_coresimulator_caches fails closed when pgrep fails (#1304)" {
    local cache_root
    cache_root="$HOME/SystemCoreSimulatorCaches"
    mkdir -p "$cache_root/dyld"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 2; }
debug_log() { echo "DEBUG:$*"; }
safe_sudo_remove() { echo "UNEXPECTED_SAFE_SUDO_REMOVE"; }
clean_xcode_system_coresimulator_caches
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Xcode Simulator system cache · skipped (process state unknown)"* ]] || return 1
    [[ "$output" == *"DEBUG:CoreSimulator process check failed (exit=2)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_SUDO_REMOVE"* ]] || return 1
}

@test "CoreSimulator process guard reports the exact matched probe (#1304)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
debug_log() { :; }
# One pgrep covers every name; Xcode stays running so a later name in the
# probe order proves the first running one in that order is reported.
pgrep() {
    [[ "$1" == -*x && "|$2|" == *"|$EXPECTED_PATTERN|"* ]] || return 1
    printf '7 %s\n' "$EXPECTED_PATTERN"
}

while IFS='|' read -r EXPECTED_MODE EXPECTED_PATTERN expected_label; do
    [[ -n "$EXPECTED_PATTERN" ]] || continue
    _coresimulator_cache_process_running || exit 1
    [[ "$_MOLE_XCODE_PROCESS_MATCH" == "$expected_label" ]] || exit 2
    printf 'matched:%s\n' "$_MOLE_XCODE_PROCESS_MATCH"
done <<'CASES'
-x|Xcode|Xcode
-x|Simulator|Simulator
-x|xcodebuild|xcodebuild
-x|xctest|xctest
-x|XCTRunner|XCTRunner
-x|simctl|simctl
CASES
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"matched:Xcode"* ]] || return 1
    [[ "$output" == *"matched:Simulator"* ]] || return 1
    [[ "$output" == *"matched:xcodebuild"* ]] || return 1
    [[ "$output" == *"matched:simctl"* ]] || return 1
}

@test "persistent services and generic compilers do not block cleanup without a booted device (#1319)" {
    local cache_root="$HOME/SystemCoreSimulatorCachesPersistentServices"
    mkdir -p "$cache_root/dyld"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
# Emulates one process table, so a probe that groups names still only sees
# these persistent services and generic compilers.
pgrep() {
    local running=" CoreSimulatorService simdiskimaged com.apple.CoreSimulator XCBBuildService swift-frontend "
    local name found=1 IFS='|'
    for name in $2; do
        if [[ "$running" == *" $name "* ]]; then
            printf '9 %s\n' "$name"
            found=0
        fi
    done
    return "$found"
}
_coresimulator_booted_device_state() { return 1; }
has_sudo_session() { return 0; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
get_path_size_kb() { echo 1; }
safe_sudo_remove() { echo "REMOVE:$1"; }
clean_xcode_system_coresimulator_caches
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"REMOVE:$cache_root/dyld"* ]] || return 1
    [[ "$output" != *"skipped (CoreSimulator running)"* ]] || return 1
}

@test "foreground simulator tooling blocks cleanup before a device is booted (#1319)" {
    local cache_root="$HOME/SystemCoreSimulatorCachesForegroundTooling"
    mkdir -p "$cache_root/dyld"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
_coresimulator_booted_device_state() { return 1; }
safe_sudo_remove() { echo "UNEXPECTED_SAFE_SUDO_REMOVE"; }

for ACTIVE_PROCESS in simctl xcodebuild; do
    pgrep() { [[ "$1" == "-x" && "$2" == "$ACTIVE_PROCESS" ]]; }
    clean_xcode_system_coresimulator_caches
    printf 'BLOCKED:%s\n' "$ACTIVE_PROCESS"
done
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"BLOCKED:simctl"* ]] || return 1
    [[ "$output" == *"BLOCKED:xcodebuild"* ]] || return 1
    [[ "$output" != *"skipped (CoreSimulator running)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_SUDO_REMOVE"* ]] || return 1
}

@test "booted or unknown simulator state blocks system cache cleanup (#1319)" {
    local cache_root="$HOME/SystemCoreSimulatorCachesBootedState"
    mkdir -p "$cache_root/dyld"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 1; }
safe_sudo_remove() { echo "UNEXPECTED_SAFE_SUDO_REMOVE"; }

for SIMULATOR_STATE in 0 2; do
    _coresimulator_booted_device_state() { return "$SIMULATOR_STATE"; }
    clean_xcode_system_coresimulator_caches
done
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"skipped (CoreSimulator running)"* ]] || return 1
    [[ "$output" == *"skipped (process state unknown)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_SUDO_REMOVE"* ]] || return 1
}

@test "booted simulator probe distinguishes active empty and unknown states (#1319)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
debug_log() { :; }
_MOLE_SIMCTL_RESOLUTION_STATUS="ready"
_run_simctl() {
    case "$PROBE_CASE" in
        active) printf '%s\n' '{"devices":{"runtime":[{"udid":"ABC"}]}}' ;;
        empty) printf '%s\n' '{"devices":{}}' ;;
        malformed) printf '%s\n' 'not-json' ;;
        failed) return 124 ;;
    esac
}

set +e
PROBE_CASE=active; _coresimulator_booted_device_state; active_rc=$?
PROBE_CASE=empty; _coresimulator_booted_device_state; empty_rc=$?
PROBE_CASE=malformed; _coresimulator_booted_device_state; malformed_rc=$?
PROBE_CASE=failed; _coresimulator_booted_device_state; failed_rc=$?
set -e
printf 'active=%s empty=%s malformed=%s failed=%s\n' "$active_rc" "$empty_rc" "$malformed_rc" "$failed_rc"
[[ "$active_rc" -eq 0 && "$empty_rc" -eq 1 && "$malformed_rc" -eq 2 && "$failed_rc" -eq 2 ]]
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"active=0 empty=1 malformed=2 failed=2"* ]] || return 1
}

@test "simulator activity checks recheck foreground owners after the booted probe (#1319)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
debug_log() { :; }
pgrep() {
    [[ -e "$HOME/foreground-started" && "$1" == -*x && "|$2|" == *"|xcodebuild|"* ]]
}
_coresimulator_booted_device_state() {
    touch "$HOME/foreground-started"
    return 1
}

rm -f "$HOME/foreground-started"
set +e
_coresimulator_activity_state
coresimulator_rc=$?
rm -f "$HOME/foreground-started"
_xctest_devices_activity_state
xctest_rc=$?
set -e
printf 'coresimulator=%s xctest=%s\n' "$coresimulator_rc" "$xctest_rc"
[[ "$coresimulator_rc" -eq 0 && "$xctest_rc" -eq 0 ]]
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"coresimulator=0 xctest=0"* ]] || return 1
}

@test "clean_xcode_system_coresimulator_caches reports completed removals before a process race stops it" {
    local cache_root="$HOME/PartialSystemCoreSimulatorCaches"
    mkdir -p "$cache_root/first" "$cache_root/second"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
has_sudo_session() { return 0; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
cleanup_result_color_kb() { echo ""; }
bytes_to_human() { echo "$1 bytes"; }
get_path_size_kb() { echo 1; }
simulator_started=false
safe_sudo_remove() {
    command rm -rf "$1"
    simulator_started=true
}
_coresimulator_cache_process_running() {
    [[ "$simulator_started" == "true" ]]
}
_coresimulator_booted_device_state() { return 1; }

clean_xcode_system_coresimulator_caches
remaining=$(command find "$MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')
[[ "$remaining" -eq 1 ]] || { echo "WRONG_REMAINING:$remaining"; exit 1; }
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Xcode Simulator system cache · removed 1"* ]] || return 1
    [[ "$output" != *"Xcode Simulator system cache · stopped"* ]]
}

@test "clean_xcode_system_coresimulator_caches rechecks after the size probe" {
    local cache_root="$HOME/PostSizeSystemCoreSimulatorCaches"
    mkdir -p "$cache_root/entry"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
has_sudo_session() { return 0; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
get_path_size_kb() { touch "$HOME/simulator-started"; echo 1; }
safe_sudo_remove() { echo "UNEXPECTED_REMOVE:$1"; }
_coresimulator_cache_process_running() {
    [[ -e "$HOME/simulator-started" ]] && return 0
    return 1
}
_coresimulator_booted_device_state() { return 1; }

rm -f "$HOME/simulator-started"
clean_xcode_system_coresimulator_caches
[[ -d "$MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR/entry" ]] || { echo "WRONG: cache removed"; exit 1; }
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"Xcode Simulator system cache · stopped"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_xcode_system_coresimulator_caches reports deletion failures" {
    local cache_root="$HOME/FailedSystemCoreSimulatorCaches"
    mkdir -p "$cache_root/entry"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$cache_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
has_sudo_session() { return 0; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
get_path_size_kb() { echo 1; }
_coresimulator_cache_process_running() { return 1; }
_coresimulator_booted_device_state() { return 1; }
safe_sudo_remove() { return 1; }
clean_xcode_system_coresimulator_caches
[[ -d "$MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR/entry" ]] || exit 1
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Xcode Simulator system cache · could not remove 1 entries"* ]] || return 1
    [[ "$output" != *"already clean"* ]]
}

@test "clean_xcode_xctest_devices targets each clone entry, not the root" {
    local developer_root="$HOME/Library/Developer"
    local xctest_root="$developer_root/XCTestDevices"
    mkdir -p "$xctest_root/11111111-2222-3333-4444-555555555555" \
        "$xctest_root/66666666-7777-8888-9999-000000000000" \
        "$developer_root/XCTestDevices-old"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 1; }
_coresimulator_booted_device_state() { return 1; }
safe_clean() { for target in "$@"; do printf 'SAFE:%s\n' "$target"; done; }
clean_xcode_xctest_devices
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"SAFE:$HOME/Library/Developer/XCTestDevices/11111111-2222-3333-4444-555555555555"* ]] || return 1
    [[ "$output" == *"SAFE:$HOME/Library/Developer/XCTestDevices/66666666-7777-8888-9999-000000000000"* ]] || return 1
    # The root itself is never a deletion target: it stays for Xcode to
    # recreate clones in, and a root-sized item would outgrow the per-item
    # removal budget.
    if printf '%s\n' "$output" | command grep -qx "SAFE:$HOME/Library/Developer/XCTestDevices"; then
        echo "WRONG: root passed as target"
        return 1
    fi
    [[ "$output" != *"XCTestDevices-old"* ]]
}

@test "clean_xcode_xctest_devices skips while XCTest process is active" {
    local xctest_root="$HOME/Library/Developer/XCTestDevices"
    mkdir -p "$xctest_root/11111111-2222-3333-4444-555555555555"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() {
    [[ "$*" == *"xcodebuild"* ]]
}
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN"; }
clean_xcode_xctest_devices
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"Xcode or XCTest running"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]]
}

@test "clean_xcode_xctest_devices fails closed for booted or unknown simulator state (#1319)" {
    local xctest_root="$HOME/Library/Developer/XCTestDevices"
    mkdir -p "$xctest_root/11111111-2222-3333-4444-555555555555"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 1; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN"; }

for SIMULATOR_STATE in 0 2; do
    _coresimulator_booted_device_state() { return "$SIMULATOR_STATE"; }
    clean_xcode_xctest_devices
done
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"Xcode XCTestDevices · skipped (Xcode or XCTest running)"* ]] || return 1
    [[ "$output" == *"Xcode XCTestDevices · skipped (process state unknown)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]] || return 1
}

@test "clean_xcode_xctest_devices stays quiet for an empty root without probing" {
    local xctest_root="$HOME/EmptyXCTestDevices"
    mkdir -p "$xctest_root"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_XCTEST_DEVICES_DIR="$xctest_root" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
_xctest_devices_activity_state() { echo "UNEXPECTED_PROBE"; return 2; }
mole_defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN"; }
clean_xcode_xctest_devices
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_PROBE"* ]] || return 1
    [[ "$output" != *"skipped (process state unknown)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]]
}

@test "clean_xcode_xctest_devices rechecks after safe_clean sizing" {
    local xctest_root="$HOME/PostSizeXCTestDevices"
    mkdir -p "$xctest_root/device"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_XCODE_XCTEST_DEVICES_DIR="$xctest_root" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
note_activity() { :; }
get_cleanup_path_size_kb() { touch "$HOME/xctest-started"; echo 1; }
pgrep() { [[ -e "$HOME/xctest-started" ]]; }
_coresimulator_booted_device_state() { return 1; }
safe_remove() { echo "UNEXPECTED_REMOVE:$1"; command rm -rf "$1"; }

rm -f "$HOME/xctest-started"
clean_xcode_xctest_devices
[[ -d "$MOLE_XCODE_XCTEST_DEVICES_DIR/device" ]] || { echo "WRONG: XCTestDevices removed"; exit 1; }
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"Xcode XCTestDevices · stopped"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "clean_xcode_xctest_devices removal budget applies per clone entry" {
    local xctest_root="$HOME/PerEntryXCTestDevices"
    mkdir -p "$xctest_root/11111111-2222-3333-4444-555555555555" \
        "$xctest_root/66666666-7777-8888-9999-000000000000"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_XCODE_XCTEST_DEVICES_DIR="$xctest_root" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
note_activity() { :; }
pgrep() { return 1; }
_coresimulator_booted_device_state() { return 1; }
# One sink call per clone: a root-sized single item outgrows the per-item
# removal budget after deleting only part of it.
safe_remove() { printf 'REMOVE:%s\n' "$1"; return 0; }
clean_xcode_xctest_devices
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"REMOVE:$HOME/PerEntryXCTestDevices/11111111-2222-3333-4444-555555555555"* ]] || return 1
    [[ "$output" == *"REMOVE:$HOME/PerEntryXCTestDevices/66666666-7777-8888-9999-000000000000"* ]] || return 1
    if printf '%s\n' "$output" | command grep -qx "REMOVE:$HOME/PerEntryXCTestDevices"; then
        echo "WRONG: root passed as one removal item"
        return 1
    fi
}

@test "clean_xcode_xctest_devices dry-run keeps XCTestDevices directory" {
    local xctest_root="$HOME/Library/Developer/XCTestDevices"
    mkdir -p "$xctest_root"
    # A 0B target removes silently, so the preview row needs real bytes.
    printf 'device' > "$xctest_root/test-device"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=true
MOLE_DRY_RUN=1
pgrep() { return 1; }
_coresimulator_booted_device_state() { return 1; }
clean_xcode_xctest_devices
[[ -d "$HOME/Library/Developer/XCTestDevices" ]] && echo "STILL_EXISTS"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Xcode XCTestDevices test data"* ]] || return 1
    [[ "$output" == *"dry"* ]] || return 1
    [[ "$output" == *"STILL_EXISTS"* ]]
}

@test "clean_xcode_xctest_devices respects whitelist" {
    local xctest_root="$HOME/Library/Developer/XCTestDevices"
    mkdir -p "$xctest_root"
    touch "$xctest_root/test-device"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
WHITELIST_PATTERNS=("$HOME/Library/Developer/XCTestDevices")
pgrep() { return 1; }
_coresimulator_booted_device_state() { return 1; }
clean_xcode_xctest_devices
[[ -d "$HOME/Library/Developer/XCTestDevices" ]] && echo "STILL_EXISTS"
printf 'WHITELIST_SKIPPED:%s\n' "$whitelist_skipped_count"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"STILL_EXISTS"* ]] || return 1
    [[ "$output" == *"WHITELIST_SKIPPED:1"* ]]
}

@test "clean_xcode_xctest_devices does not defer a whitelisted root" {
    local xctest_root="$HOME/WhitelistedXCTestDevices"
    mkdir -p "$xctest_root"
    touch "$xctest_root/test-device"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_XCTEST_DEVICES_DIR="$xctest_root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
should_protect_path() { return 1; }
is_path_whitelisted() { [[ "$1" == "$MOLE_XCODE_XCTEST_DEVICES_DIR" ]]; }
_xctest_devices_activity_state() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$1"; }
clean_xcode_xctest_devices
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]]
}

@test "check_rust_toolchains reports multiple toolchains" {
    run /bin/bash -c 'HOME=$(mktemp -d) && mkdir -p "$HOME/.rustup/toolchains"/{stable,nightly,1.75.0}-aarch64-apple-darwin && printf "default_toolchain = \"stable-aarch64-apple-darwin\"\n" > "$HOME/.rustup/settings.toml" && source "${0%/clean/dev.sh}/core/common.sh" && source "$0" && note_activity() { :; } && rustup() { :; } && export -f rustup && check_rust_toolchains' "$PROJECT_ROOT/lib/clean/dev.sh"

    [ "$status" -eq 0 ]
    local plain
    plain=$(printf '%s' "$output" | sed $'s/\033\\[[0-9;]*m//g')
    [[ "$plain" == *"Rust toolchains · 3 · 1.75.0 and nightly besides stable"* ]] || { echo "$plain"; return 1; }
}

@test "check_rust_toolchains silent when only one toolchain" {
    run /bin/bash -c 'HOME=$(mktemp -d) && mkdir -p "$HOME/.rustup/toolchains/stable-aarch64-apple-darwin" && source "${0%/clean/dev.sh}/core/common.sh" && source "$0" && note_activity() { :; } && rustup() { :; } && export -f rustup && check_rust_toolchains' "$PROJECT_ROOT/lib/clean/dev.sh"

    [ "$status" -eq 0 ]
    [[ "$output" != *"Rust toolchains"* ]]
}

@test "clean_dev_jetbrains_toolbox cleans old versions and bypasses toolbox whitelist" {
    local toolbox_channel="$HOME/Library/Application Support/JetBrains/Toolbox/apps/IDEA/ch-0"
    mkdir -p "$toolbox_channel/241.1" "$toolbox_channel/241.2" "$toolbox_channel/241.3"
    ln -s "241.3" "$toolbox_channel/current"
    touch -t 202401010000 "$toolbox_channel/241.1"
    touch -t 202402010000 "$toolbox_channel/241.2"
    touch -t 202403010000 "$toolbox_channel/241.3"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
toolbox_root="$HOME/Library/Application Support/JetBrains/Toolbox/apps"
WHITELIST_PATTERNS=("$toolbox_root"* "$HOME/Library/Application Support/JetBrains*")
note_activity() { :; }
safe_clean() {
    local target="$1"
    for pattern in "${WHITELIST_PATTERNS[@]+${WHITELIST_PATTERNS[@]}}"; do
        if [[ "$pattern" == "$toolbox_root"* ]]; then
            echo "WHITELIST_NOT_REMOVED"
            exit 1
        fi
    done
    echo "$target"
}
MOLE_JETBRAINS_TOOLBOX_KEEP=1
clean_dev_jetbrains_toolbox
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"/241.1"* ]] || return 1
    [[ "$output" != *"/241.2"* ]]
}

@test "clean_dev_jetbrains_toolbox keeps current directory and removes older versions" {
    local toolbox_channel="$HOME/Library/Application Support/JetBrains/Toolbox/apps/IDEA/ch-0"
    mkdir -p "$toolbox_channel/241.1" "$toolbox_channel/241.2" "$toolbox_channel/current"
    touch -t 202401010000 "$toolbox_channel/241.1"
    touch -t 202402010000 "$toolbox_channel/241.2"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
safe_clean() { echo "$1"; }
MOLE_JETBRAINS_TOOLBOX_KEEP=1
clean_dev_jetbrains_toolbox
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"/241.1"* ]] || return 1
    [[ "$output" != *"/241.2"* ]]
}

@test "jetbrains_legacy_plugin_dirs lists pre-2020 plugin folders no installed IDE names" {
    run env HOME="$BATS_TEST_TMPDIR/home" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" \
        MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/bin/clean.sh"
_JETBRAINS_SYSTEM_APP_ROOT="$HOME/SystemApplications"
support="$HOME/Library/Application Support"
for d in GoLand2017.3 GoLand2019.1 IdeaIC2017.2 PyCharmCE2019.3 Rider2018.1 GoLand2019.2 PhpStorm2019.3 GoLand2020.1 Unity2019.4 MyTool2018.1 JetBrains/GoLand2025.2 elsewhere/WebStorm2017.2; do
    mkdir -p "$support/$d/plugin/lib"
done
ln -s "$support/elsewhere/WebStorm2017.2" "$support/WebStorm2017.2"
# An old GoLand naming its folder in Info.plist, and a PhpStorm naming it in
# product-info.json in other case, which APFS treats as the same folder.
old="$HOME/Applications/GoLand 2019.2.app/Contents"
mkdir -p "$old/bin"
: > "$old/bin/idea.properties"
old_plist='<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>JVMOptions</key><dict><key>Properties</key><dict><key>idea.paths.selector</key><string>GoLand2019.2</string></dict></dict></dict></plist>'
printf '%s\n' "$old_plist" > "$old/Info.plist"
mkdir -p "$HOME/SystemApplications/PhpStorm.app/Contents/Resources"
printf '{"dataDirectoryName":"phpstorm2019.3"}\n' > "$HOME/SystemApplications/PhpStorm.app/Contents/Resources/product-info.json"

echo "LISTED $(jetbrains_legacy_plugin_dirs "$support" | tr '\n' ' ')"

printf 'not a plist' > "$old/Info.plist"
rc=0
out=$(jetbrains_legacy_plugin_dirs "$support") || rc=$?
echo "UNKNOWN rc=$rc out=[$out]"

printf '%s\n' "$old_plist" > "$old/Info.plist"
run_with_timeout() {
    shift
    [[ "$1" != /usr/libexec/PlistBuddy ]] || return 130
    "$@"
}
rc=0
out=$(jetbrains_legacy_plugin_dirs "$support") || rc=$?
echo "SIGNAL rc=$rc out=[$out]"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"LISTED GoLand2017.3 GoLand2019.1 IdeaIC2017.2 PyCharmCE2019.3 Rider2018.1 "$'\n'* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"UNKNOWN rc=1 out=[]"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SIGNAL rc=130 out=[]"* ]] || { echo "$output"; return 1; }
}

@test "clean_dev_ai_agents keeps newest version and removes older ones by mtime" {
    local claude_root="$HOME/.local/share/claude/versions"
    local cursor_root="$HOME/.local/share/cursor-agent/versions"
    local copilot_root="$HOME/.copilot/pkg/universal"
    mkdir -p "$claude_root" "$cursor_root" "$copilot_root"
    touch -t 202604170829 "$claude_root/2.1.112"
    touch -t 202604180902 "$claude_root/2.1.113"
    touch -t 202604181002 "$claude_root/2.1.114"
    mkdir -p "$cursor_root/2026.04.08-old" "$cursor_root/2026.04.15-new"
    touch -t 202604080000 "$cursor_root/2026.04.08-old"
    touch -t 202604150000 "$cursor_root/2026.04.15-new"
    mkdir -p "$copilot_root/1.0.5" "$copilot_root/1.0.32" "$copilot_root/1.0.34"
    touch -t 202604010000 "$copilot_root/1.0.5"
    touch -t 202604200000 "$copilot_root/1.0.32"
    touch -t 202604250000 "$copilot_root/1.0.34"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
# Idle: these cases cover retention, not the open-file hold.
_mole_container_cache_has_open_handle() { return 1; }
note_activity() { :; }
safe_clean() { echo "$1|$2"; }
clean_dev_ai_agents
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"/2.1.112|Claude Code old version"* ]] || return 1
    [[ "$output" == *"/2.1.113|Claude Code old version"* ]] || return 1
    [[ "$output" != *"/2.1.114|"* ]] || return 1
    [[ "$output" == *"/2026.04.08-old|Cursor Agent old version"* ]] || return 1
    [[ "$output" != *"/2026.04.15-new|"* ]] || return 1
    [[ "$output" == *"/1.0.5|GitHub Copilot CLI old version"* ]] || return 1
    [[ "$output" == *"/1.0.32|GitHub Copilot CLI old version"* ]] || return 1
    [[ "$output" != *"/1.0.34|"* ]]
}

@test "clean_dev_ai_agents keeps an old release a running session still has open" {
    # Claude Code keeps each session on the binary it started from; a session
    # was found running 2.1.311 from the Trash after Mole removed it.
    local claude_root="$HOME/.local/share/claude/versions"
    rm -rf "$HOME/.local/share/claude" "$HOME/.local/share/cursor-agent" "$HOME/.copilot"
    mkdir -p "$claude_root"
    touch -t 202604160000 "$claude_root/2.1.110"
    touch -t 202604170000 "$claude_root/2.1.111"
    touch -t 202604180000 "$claude_root/2.1.112"
    touch -t 202604190000 "$claude_root/2.1.113"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
safe_clean() { echo "$1|$2"; }
_mole_container_cache_has_open_handle() {
    case "${1##*/}" in
        2.1.111) return 0 ;; # a session runs it
        2.1.110) return 2 ;; # lsof could not tell
        *) return 1 ;;
    esac
}
clean_dev_ai_agents
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # The positive control: an idle old release still goes.
    [[ "$output" == *"/2.1.112|Claude Code old version"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"/2.1.111|"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"/2.1.110|"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"/2.1.113|"* ]] || return 1
    [[ "$output" != *"stopped"* ]]
}

@test "clean_dev_ai_agents keeps an open old release through the real safe_clean_guarded" {
    # Production loads bin/clean.sh, so the guard runs inside _safe_clean_impl,
    # not the standalone fallback loop above.
    local claude_root="$HOME/.local/share/claude/versions"
    rm -rf "$HOME/.local/share/claude" "$HOME/.local/share/cursor-agent" "$HOME/.copilot"
    mkdir -p "$claude_root"
    touch -t 202604160000 "$claude_root/2.1.110"
    touch -t 202604170000 "$claude_root/2.1.111"
    touch -t 202604180000 "$claude_root/2.1.112"
    touch -t 202604190000 "$claude_root/2.1.113"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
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
safe_remove() { echo "REMOVE|$1"; return 0; }
_mole_container_cache_has_open_handle() {
    case "${1##*/}" in
        2.1.111) return 0 ;;
        2.1.110) return 2 ;;
        *) return 1 ;;
    esac
}
declare -f safe_clean_guarded > /dev/null || { echo "NO_GUARDED"; exit 1; }
clean_dev_ai_agents
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"REMOVE|$claude_root/2.1.112"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"REMOVE|$claude_root/2.1.111"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"REMOVE|$claude_root/2.1.110"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"REMOVE|$claude_root/2.1.113"* ]]
}

@test "clean_dev_ai_agents protects the active version pointed at by ~/.local/bin/<agent>" {
    local claude_root="$HOME/.local/share/claude/versions"
    local cursor_root="$HOME/.local/share/cursor-agent/versions"
    local bin_dir="$HOME/.local/bin"
    rm -rf "$claude_root" "$cursor_root" "$bin_dir"
    mkdir -p "$claude_root" "$cursor_root" "$bin_dir"

    mkdir -p "$claude_root/2.1.112" "$claude_root/2.1.113" "$claude_root/2.1.114"
    touch -t 202604170000 "$claude_root/2.1.112"
    touch -t 202604180000 "$claude_root/2.1.113"
    touch -t 202604200000 "$claude_root/2.1.114"
    ln -s "$claude_root/2.1.113" "$bin_dir/claude"

    mkdir -p "$cursor_root/2026.04.01-old" "$cursor_root/2026.04.10-active" "$cursor_root/2026.04.20-newest"
    touch -t 202604010000 "$cursor_root/2026.04.01-old"
    touch -t 202604100000 "$cursor_root/2026.04.10-active"
    touch -t 202604200000 "$cursor_root/2026.04.20-newest"
    : > "$cursor_root/2026.04.10-active/cursor-agent"
    ln -s "$cursor_root/2026.04.10-active/cursor-agent" "$bin_dir/cursor-agent"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
# Idle: these cases cover retention, not the open-file hold.
_mole_container_cache_has_open_handle() { return 1; }
note_activity() { :; }
safe_clean() { echo "$1|$2"; }
clean_dev_ai_agents
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"/2.1.112|Claude Code old version"* ]] || return 1
    [[ "$output" != *"/2.1.113|"* ]] || return 1
    [[ "$output" != *"/2.1.114|"* ]] || return 1
    [[ "$output" == *"/2026.04.01-old|Cursor Agent old version"* ]] || return 1
    [[ "$output" != *"/2026.04.10-active|"* ]] || return 1
    [[ "$output" != *"/2026.04.20-newest|"* ]]
}

@test "clean_dev_ai_agents prunes old versions in Cursor Desktop embedded agent" {
    local embedded_root="$HOME/Library/Application Support/Cursor/User/globalStorage/anysphere.cursor-agent-worker/agent-cli/.local/share/cursor-agent/versions"
    local bin_dir="$HOME/Library/Application Support/Cursor/User/globalStorage/anysphere.cursor-agent-worker/agent-cli/.local/bin"
    mkdir -p "$embedded_root" "$bin_dir"

    mkdir -p "$embedded_root/2026.08.01-old" "$embedded_root/2026.09.01-prev" "$embedded_root/2026.10.01-active"
    touch -t 202608010000 "$embedded_root/2026.08.01-old"
    touch -t 202609010000 "$embedded_root/2026.09.01-prev"
    touch -t 202610010000 "$embedded_root/2026.10.01-active"
    : > "$embedded_root/2026.10.01-active/cursor-agent"
    ln -s "$embedded_root/2026.10.01-active/cursor-agent" "$bin_dir/cursor-agent"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_mole_container_cache_has_open_handle() { return 1; }
note_activity() { :; }
safe_clean() { echo "$1|$2"; }
clean_dev_ai_agents
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"/2026.08.01-old|Cursor Agent old version"* ]] || return 1
    [[ "$output" != *"/2026.09.01-prev|"* ]] || return 1
    [[ "$output" != *"/2026.10.01-active|"* ]]
}

@test "clean_dev_ai_agents skips cleanup entirely when the active symlink is broken" {
    local claude_root="$HOME/.local/share/claude/versions"
    local bin_dir="$HOME/.local/bin"
    rm -rf "$claude_root" "$bin_dir"
    mkdir -p "$claude_root" "$bin_dir"

    mkdir -p "$claude_root/2.1.112" "$claude_root/2.1.113" "$claude_root/2.1.114"
    touch -t 202604170000 "$claude_root/2.1.112"
    touch -t 202604180000 "$claude_root/2.1.113"
    touch -t 202604200000 "$claude_root/2.1.114"
    ln -s "$claude_root/2.1.999-missing" "$bin_dir/claude"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
debug_log() { echo "DEBUG:$*"; }
note_activity() { :; }
safe_clean() { echo "$1|$2"; }
clean_dev_ai_agents
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"|Claude Code old version"* ]] || return 1
    [[ "$output" == *"DEBUG:Claude Code old version kept: active symlink broken"* ]] || return 1
    [[ "$output" != *"skipped ("* ]] || return 1

    rm -f "$bin_dir/claude"
}

@test "clean_dev_ai_agents respects MOLE_AI_AGENTS_KEEP and skips missing roots" {
    local claude_root="$HOME/.local/share/claude/versions"
    # Earlier cases in this file seed versions under the shared HOME; without a
    # reset this sees five versions instead of three and KEEP=2 sweeps 2.1.101 too.
    rm -rf "$claude_root"
    mkdir -p "$claude_root"
    touch -t 202604170000 "$claude_root/2.1.100"
    touch -t 202604180000 "$claude_root/2.1.101"
    touch -t 202604190000 "$claude_root/2.1.102"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
# Idle: these cases cover retention, not the open-file hold.
_mole_container_cache_has_open_handle() { return 1; }
note_activity() { :; }
safe_clean() { echo "$1"; }
MOLE_AI_AGENTS_KEEP=2 clean_dev_ai_agents
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"/2.1.100"* ]] || return 1
    [[ "$output" != *"/2.1.101"* ]] || return 1
    [[ "$output" != *"/2.1.102"* ]]
}

@test "clean_dev_jetbrains_logs only targets JetBrains logs" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { printf '%s|%s\n' "$1" "$2"; }
clean_dev_jetbrains_logs
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"$HOME/Library/Logs/JetBrains/*|JetBrains IDE logs"* ]] || return 1
    [[ "$output" != *"Library/Caches/JetBrains"* ]]
}

@test "clean_developer_tools includes JetBrains logs but not JetBrains cache sweep" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
stop_section_spinner() { :; }
note_activity() { :; }
safe_clean() { printf '%s|%s\n' "$1" "$2"; }
clean_tool_cache() { :; }
check_rust_toolchains() { :; }
clean_dev_npm() { :; }
clean_dev_python() { :; }
clean_dev_go() { :; }
clean_dev_mise() { :; }
clean_dev_rust() { :; }
clean_dev_docker() { :; }
clean_dev_cloud() { :; }
clean_dev_nix() { :; }
clean_dev_shell() { :; }
clean_dev_frontend() { :; }
clean_project_caches() { :; }
clean_dev_mobile() { :; }
clean_dev_jvm() { :; }
clean_dev_jetbrains_toolbox() { :; }
clean_dev_ai_agents() { :; }
# Both read the host process list and may report or signal real processes;
# tests/clean_automation_browsers.bats and tests/clean_orphan_dev_servers.bats own them.
clean_dev_automation_browsers() { :; }
clean_dev_orphan_servers() { :; }
clean_dev_other_langs() { :; }
clean_dev_cicd() { :; }
clean_dev_database() { :; }
clean_dev_api_tools() { :; }
clean_dev_network() { :; }
clean_dev_misc() { :; }
clean_dev_elixir() { :; }
clean_dev_haskell() { :; }
clean_dev_ocaml() { :; }
clean_xcode_tools() { :; }
clean_code_editors() { :; }
clean_homebrew() { :; }
clean_homebrew_service_logs() { :; }
clean_developer_tools
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"$HOME/Library/Logs/JetBrains/*|JetBrains IDE logs"* ]] || return 1
    [[ "$output" != *"Library/Caches/JetBrains"* ]] || return 1
    [[ "$output" == *"$HOME/Library/Caches/Homebrew/downloads/*|Homebrew cache"* ]] || return 1
    [[ "$output" != *"$HOME/Library/Caches/Homebrew/*|Homebrew cache"* ]] || return 1
    [[ "$output" != *"Library/Caches/Homebrew/api"* ]] || return 1
    [[ "$output" != *"Library/Caches/Homebrew/bootsnap"* ]] || return 1
    # Every file under Homebrew's lock directory is zero bytes, so sweeping it
    # reclaims nothing and only breaks a concurrent `brew fetch` (#1594).
    [[ "$output" != *"homebrew/locks"* ]]
}

@test "clean_dev_misc protects Claude Code and OpenCode recovery state" {
    mkdir -p "$HOME/.claude/projects/project-a/memory"
    mkdir -p "$HOME/.claude/plugins/cache/plugin-a"
    mkdir -p "$HOME/.claude/plugins/marketplaces"
    mkdir -p "$HOME/.claude/paste-cache"
    mkdir -p "$HOME/.claude/tmp"
    mkdir -p "$HOME/.claude/session-env"
    mkdir -p "$HOME/.claude/shell-snapshots"
    mkdir -p "$HOME/.local/share/opencode/snapshot/project"
    mkdir -p "$HOME/.local/share/opencode/log"
    mkdir -p "$HOME/.cache/opencode"
    mkdir -p "$HOME/Library/Application Support/Claude/pending-uploads"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { printf 'SAFE:%s|%s\n' "$1" "$2"; }
safe_find_delete() { printf 'FIND:%s|%s|%s|%s\n' "$1" "$2" "$3" "$4"; }
clean_service_worker_cache() { :; }
clean_dev_misc
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"$HOME/.claude/projects"* ]] || return 1
    [[ "$output" != *"$HOME/.claude/plugins/cache"* ]] || return 1
    [[ "$output" != *"$HOME/.claude/plugins/marketplaces"* ]] || return 1
    [[ "$output" != *"$HOME/.claude/paste-cache"* ]] || return 1
    [[ "$output" != *"$HOME/.claude/tmp"* ]] || return 1
    [[ "$output" != *"$HOME/.claude/session-env"* ]] || return 1
    [[ "$output" != *"$HOME/.local/share/opencode/snapshot"* ]] || return 1
    [[ "$output" != *"$HOME/.local/share/opencode/log"* ]] || return 1
    [[ "$output" != *"$HOME/Library/Application Support/Claude/pending-uploads"* ]] || return 1
    [[ "$output" == *"$HOME/.cache/opencode"* ]] || return 1
    [[ "$output" != *"$HOME/.claude/shell-snapshots"* ]]
}

@test "clean_dev_misc cleans stale Cursor agent worker logs older than retention" {
    local worker_dir="$HOME/Library/Application Support/Cursor/User/globalStorage/anysphere.cursor-agent-worker"
    mkdir -p "$worker_dir"
    touch -t 202601010000 "$worker_dir/cursor-agent-worker-old.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_LOG_AGE_DAYS=7 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { :; }
safe_find_delete() { echo "FIND:$1|$2|$3"; }
clean_service_worker_cache() { :; }
clean_dev_misc
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"FIND:$worker_dir|cursor-agent-worker-*.log|7"* ]]
}

@test "developer cleanup stops after a Cursor log scan signal but not a timeout" {
    for scan_rc in 0 1 124 130 143; do
        run env HOME="$HOME/cursor-scan-$scan_rc" PROJECT_ROOT="$PROJECT_ROOT" SCAN_RC="$scan_rc" \
            MOLE_TEST_NO_AUTH=1 MOLE_CURRENT_COMMAND=clean /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mkdir -p "$HOME/.local/share/cursor-agent"
safe_clean() { :; }
clean_antigravity_caches() { :; }
clean_agent_browser_old_chrome() { :; }
clean_codex_desktop_caches() { :; }
clean_codex_runtimes() { :; }
clean_codex_desktop_staging() { :; }
clean_codex_daemon_releases() { :; }
clean_codex_crashpad_pending() { :; }
clean_codex_marketplace_staging() { :; }
clean_codex_cli() { :; }
safe_find_delete() { echo SCAN_REACHED; return "$SCAN_RC"; }
clean_chrome_devtools_mcp_caches() { echo NEXT_CACHE; }
rc=0; _run_developer_cleanup_step clean_dev_misc || rc=$?
printf 'RC=%s STICKY=%s\n' "$rc" "${MOLE_CLEAN_CANCEL_STATUS:-0}"
EOF
        [ "$status" -eq 0 ] || return 1
        [[ "$output" == *SCAN_REACHED* ]] || return 1
        case "$scan_rc" in
            130 | 143)
                [[ "$output" == *"RC=$scan_rc STICKY=$scan_rc"* ]] || return 1
                [[ "$output" != *NEXT_CACHE* ]] || return 1
                ;;
            *)
                [[ "$output" == *"RC=0 STICKY=0"* ]] || return 1
                [[ "$output" == *NEXT_CACHE* ]] || return 1
                ;;
        esac
    done
}

@test "clean_dev_mobile leaves an idle section when no unavailable simulator exists" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 DRY_RUN=true \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
_xcode_safe_clean_guarded() { :; }
xcrun() { :; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/Xcode.app/Contents/Developer"
}
_run_simctl() { return 0; }
debug_log() { :; }
DRY_RUN=true
start_section "Developer tools"
clean_dev_mobile
end_section
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Developer tools"*"Nothing to clean"* ]]
}

@test "clean_dev_mobile probes simctl once per question and never twice for one" {
    local call_log="$HOME/simctl-single-list.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true \
        SIMCTL_CALL_LOG="$call_log" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
_xcode_safe_clean_guarded() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { :; }
xcrun() { :; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/Xcode.app/Contents/Developer"
}
_run_simctl() {
    shift
    printf '%s\n' "$*" >> "$SIMCTL_CALL_LOG"
    return 0
}

clean_dev_mobile
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    # The unavailable-simulator step still resolves probe and data from a
    # single call; that is the invariant this test was written for.
    [ "$(grep -c '^list devices unavailable$' "$call_log" | tr -d ' ')" -eq 1 ] || {
        cat "$call_log"
        return 1
    }
    [ "$(sed -n 1p "$call_log")" = "list devices unavailable" ] || return 1
    # The orphaned-runtime review reads two more payloads, and it reads them
    # through _run_simctl so they stay visible here. Routing around the shared
    # helper would hide the cost from this assertion rather than remove it.
    [ "$(sed -n 2p "$call_log")" = "runtime list -j" ] || {
        cat "$call_log"
        return 1
    }
    [ "$(sed -n 3p "$call_log")" = "list devices -j" ] || {
        cat "$call_log"
        return 1
    }
    [ "$(wc -l < "$call_log" | tr -d ' ')" -eq 3 ] || {
        cat "$call_log"
        return 1
    }
}

@test "clean_dev_mobile keeps a spinner up through every simctl probe and clears it before rows" {
    local event_log="$HOME/simctl-spinner-events.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true \
        EVENT_LOG="$event_log" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
_xcode_safe_clean_guarded() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { :; }
xcrun() { :; }
start_section_spinner() { printf 'spin:%s\n' "$1" >> "$EVENT_LOG"; }
stop_section_spinner() { printf 'stop\n' >> "$EVENT_LOG"; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/Xcode.app/Contents/Developer"
}
_run_simctl() {
    shift
    printf 'simctl:%s\n' "$*" >> "$EVENT_LOG"
    [[ "$*" == "list devices -j" ]] && printf '{"devices":{}}\n'
    return 0
}
_simctl_orphan_runtime_rows() { printf 'R1\tiOS\t18.0\t22A1\t100\n'; }

clean_dev_mobile >> "$EVENT_LOG"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    grep -q '^simctl:' "$event_log" || return 1
    grep -q 'Orphaned simulator runtime' "$event_log" || {
        cat "$event_log"
        return 1
    }
    # A cold CoreSimulatorService takes seconds per probe; any probe outside a
    # spinner leaves the previous row on screen as if the run had stopped.
    run awk '
        /^spin:/ { active = 1; next }
        /^stop$/ { active = 0; next }
        /^simctl:/ { if (!active) { print "probe without spinner: " $0; bad = 1 }; next }
        /Orphaned simulator runtime/ { if (active) { print "row under spinner: " $0; bad = 1 }; next }
        END { if (active) { print "spinner left running"; bad = 1 }; exit bad }
    ' "$event_log"
    [ "$status" -eq 0 ] || {
        echo "$output"
        cat "$event_log"
        return 1
    }
}

@test "clean_dev_mobile continues cleanup when simctl is unavailable" {
    local tmp_bin
    tmp_bin="$HOME/simctl-unavailable-bin"
    mkdir -p "$tmp_bin"
    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
printf '%s\n' "$*" >> "$SIMCTL_CALL_LOG"
exit 1
XEOF
    cat > "$tmp_bin/xcode-select" << 'XEOF'
#!/bin/bash
printf '/Library/Developer/CommandLineTools\n'
XEOF
    chmod +x "$tmp_bin/xcrun" "$tmp_bin/xcode-select"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" \
        SIMCTL_CALL_LOG="$HOME/simctl-unavailable.log" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

_MOLE_SIMCTL_XCODE_APP_ROOTS=("$HOME/EmptyApplications")
mkdir -p "${_MOLE_SIMCTL_XCODE_APP_ROOTS[0]}"
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { echo "DEVICE_SUPPORT:$2"; }
safe_clean() { echo "SAFE_CLEAN:$2"; }
safe_clean_guarded() { echo "SAFE_CLEAN_GUARDED:$1:${*: -1}"; }
note_activity() { echo "ACTIVITY"; }
debug_log() { :; }

clean_dev_mobile
echo "RESOLUTION_STATUS:$_MOLE_SIMCTL_RESOLUTION_STATUS"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RESOLUTION_STATUS:clt-only"* ]] || return 1
    [[ "$output" != *"simctl could not be resolved"* ]] || return 1
    [[ "$output" != *"Xcode unavailable simulators"* ]] || return 1
    [[ "$output" != *"ACTIVITY"* ]] || return 1
    [[ ! -e "$HOME/simctl-unavailable.log" ]] || return 1
    [[ "$output" == *"DEVICE_SUPPORT:iOS DeviceSupport"* ]] || return 1
    [[ "$output" == *"DEVICE_SUPPORT:visionOS DeviceSupport"* ]] || return 1
    [[ "$output" == *"SAFE_CLEAN_GUARDED:_coresimulator_delete_guard_allows:Simulator runtime cache"* ]] || return 1
    [[ "$output" == *"SAFE_CLEAN_GUARDED:_xcode_delete_guard_allows:Xcode Interface Builder cache"* ]] || return 1
    [[ "$output" == *"SAFE_CLEAN:Android SDK cache"* ]] || return 1
}

@test "clean_dev_mobile retries simctl probe on cold-boot timeout (#890)" {
    # Exercises the timeout-retry branch (the only path the #890 fix touches).
    # Strategy:
    #   - put a real `xcrun` shim on PATH so `command -v xcrun` succeeds AND
    #     `declare -F xcrun` returns false → function falls into the else branch.
    #   - stub `run_with_timeout` so the first probe returns 124 (timeout) and
    #     the second returns 0, mirroring a cold-boot CoreSimulatorService
    #     warmup.
    #   - the successful retry returns an empty unavailable-device list so we
    #     take the "already clean" branch and do not delete anything.
    local tmp_bin
    tmp_bin="$HOME/simctl-retry-bin"
    mkdir -p "$tmp_bin" "$HOME/Xcode.app/Contents/Developer"
    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
exit 0
XEOF
    cat > "$tmp_bin/xcode-select" << XEOF
#!/bin/bash
printf '$HOME/Xcode.app/Contents/Developer\n'
XEOF
    chmod +x "$tmp_bin/xcrun" "$tmp_bin/xcode-select"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { echo "debug: $*"; }
sleep() { echo "UNEXPECTED_SLEEP:$*"; return 99; }

# First call (5s timeout) simulates cold-boot warmup → return 124.
# Second call (the package-list timeout) succeeds.
SIMCTL_PROBE_STATE="$HOME/simctl-retry.state"
run_with_timeout() {
    shift
    case " $* " in
        *" xcrun simctl list devices unavailable ")
            local probe_count=0
            [[ -f "$SIMCTL_PROBE_STATE" ]] && probe_count=$(< "$SIMCTL_PROBE_STATE")
            probe_count=$((probe_count + 1))
            printf '%s\n' "$probe_count" > "$SIMCTL_PROBE_STATE"
            if [[ $probe_count -eq 1 ]]; then
                return 124
            fi
            ;;
    esac
    "$@"
}

clean_dev_mobile
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"simctl probe succeeded on retry"* ]] || return 1
    [[ "$output" != *"simctl not available"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SLEEP"* ]] || return 1
}

@test "clean_dev_mobile skips the orphaned-runtime review after the unavailable probe times out twice" {
    # Both listings talk to the same CoreSimulatorService. Once the
    # unavailable-device probe has spent its warm-up retry and still timed
    # out, the review's two further probes would wait on the same cold
    # service and, before this guard, their 124 cancelled the whole run.
    local tmp_bin
    tmp_bin="$HOME/simctl-double-timeout-bin"
    mkdir -p "$tmp_bin" "$HOME/Xcode.app/Contents/Developer"
    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
exit 0
XEOF
    chmod +x "$tmp_bin/xcrun"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" \
        SIMCTL_CALL_LOG="$HOME/simctl-double-timeout.log" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { echo "DEBUG:$*"; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/Xcode.app/Contents/Developer"
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
}

_run_simctl() {
    shift
    printf '%s\n' "$*" >> "$SIMCTL_CALL_LOG"
    return 124
}

clean_dev_mobile
echo "AFTER_MOBILE"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Xcode unavailable simulators · simctl probe timed out"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"DEBUG:Orphaned runtime review skipped"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"AFTER_MOBILE"* ]] || { echo "$output"; return 1; }
    # Probe plus one warm-up retry, then neither review listing runs. Later
    # per-item guards still probe booted devices; that is their own budget.
    [ "$(grep -c '^list devices unavailable$' "$HOME/simctl-double-timeout.log" | tr -d ' ')" -eq 2 ] || {
        cat "$HOME/simctl-double-timeout.log"
        return 1
    }
    ! grep -qE '^(runtime list -j|list devices -j)$' "$HOME/simctl-double-timeout.log" || {
        cat "$HOME/simctl-double-timeout.log"
        return 1
    }
}

@test "clean_dev_mobile classifies simctl probe failures and sanitizes debug output (#1304)" {
    local tmp_bin
    tmp_bin="$HOME/simctl-classification-bin"
    mkdir -p "$tmp_bin" "$HOME/Xcode.app/Contents/Developer"
    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
exit 0
XEOF
    chmod +x "$tmp_bin/xcrun"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { echo "DEBUG:$*"; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/Xcode.app/Contents/Developer"
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
}

_run_simctl() {
    local timeout_seconds="$1"
    shift
    if [[ "$*" == "list devices unavailable" ]]; then
        local probe_call=0
        [[ -f "$PROBE_STATE" ]] && probe_call=$(< "$PROBE_STATE")
        probe_call=$((probe_call + 1))
        printf '%s\n' "$probe_call" > "$PROBE_STATE"
        printf '%b' "$PROBE_STDERR" >&2
        if [[ $probe_call -eq 1 ]]; then
            return "$PROBE_FIRST_STATUS"
        fi
        return "$PROBE_RETRY_STATUS"
    fi
    return 1
}

run_probe_case() {
    local label="$1"
    PROBE_FIRST_STATUS="$2"
    PROBE_RETRY_STATUS="$3"
    PROBE_STATE="$HOME/simctl-probe-$label.state"
    : > "$PROBE_STATE"
    PROBE_STDERR="$HOME/Library/Developer/private"$'\n\033[31mprobe failed\033[0m\n'
    printf 'CASE:%s\n' "$label"
    clean_dev_mobile
}

run_probe_case retry-success 124 0
run_probe_case timeout 124 124
run_probe_case failure 7 7
run_probe_case failure-then-timeout 7 124
run_probe_case timeout-then-failure 124 7
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"DEBUG:simctl probe statuses: first=124 retry=0"* ]] || return 1
    [[ "$output" == *"Xcode unavailable simulators · simctl probe timed out"* ]] || return 1
    [[ "$output" == *"Xcode unavailable simulators · simctl probe failed (exit=7)"* ]] || return 1
    [[ "$output" == *"DEBUG:simctl probe statuses: first=7 retry=124"* ]] || return 1
    [[ "$output" == *"DEBUG:simctl probe first stderr: ~/Library/Developer/private [31mprobe failed[0m"* ]] || return 1
    [[ "$output" != *"$HOME/Library/Developer/private"* ]] || return 1
}

@test "simctl stays untouched while Xcode first-launch setup is unfinished" {
    local tmp_bin developer_dir call_log
    tmp_bin="$HOME/first-launch-bin"
    developer_dir="$HOME/Applications/Xcode.app/Contents/Developer"
    call_log="$HOME/first-launch-simctl.log"
    mkdir -p "$tmp_bin" "$developer_dir/usr/bin"

    # simctl on an unfinished Xcode asks macOS to install CoreSimulator behind
    # an administrator prompt; a cleanup run must not be what triggers it.
    cat > "$developer_dir/usr/bin/xcodebuild" << 'XEOF'
#!/bin/bash
[[ "$*" == "-checkFirstLaunchStatus" ]] || exit 2
exit "$FIRST_LAUNCH_STATUS"
XEOF
    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
[[ "$*" == "--find simctl" ]] && exit 0
printf '%s\n' "$*" >> "$SIMCTL_CALL_LOG"
[[ "$*" == "simctl list devices booted -j" ]] && printf '{"devices":{}}\n'
exit 0
XEOF
    cat > "$tmp_bin/xcode-select" << XEOF
#!/bin/bash
printf '%s\n' "$developer_dir"
XEOF
    chmod +x "$developer_dir/usr/bin/xcodebuild" "$tmp_bin/xcrun" "$tmp_bin/xcode-select"

    local first_launch_status
    for first_launch_status in 1 0 130; do
        rm -f "$call_log"
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" \
            DRY_RUN=true FIRST_LAUNCH_STATUS="$first_launch_status" SIMCTL_CALL_LOG="$call_log" \
            /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
unset DEVELOPER_DIR
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { :; }

state=0
_coresimulator_booted_device_state || state=$?
echo "booted_state=$state"
_MOLE_SIMCTL_RESOLUTION_STATUS=""
mobile_rc=0
clean_dev_mobile || mobile_rc=$?
echo "mobile_rc=$mobile_rc"
EOF
        [ "$status" -eq 0 ] || {
            echo "$output"
            return 1
        }
        if [[ "$first_launch_status" == "130" ]]; then
            # Ctrl-C during the check cancels instead of reading as unfinished.
            [[ ! -e "$call_log" ]] || { cat "$call_log"; return 1; }
            [[ "$output" == *"booted_state=130"* ]] || { echo "$output"; return 1; }
            [[ "$output" == *"mobile_rc=130"* ]] || { echo "$output"; return 1; }
        elif [[ "$first_launch_status" == "1" ]]; then
            [[ ! -e "$call_log" ]] || {
                echo "simctl ran while setup was unfinished:"
                cat "$call_log"
                return 1
            }
            [[ "$output" == *"booted_state=2"* ]] || return 1
            [[ "$output" != *"simctl could not be resolved"* ]] || return 1
            [[ "$output" == *"mobile_rc=0"* ]] || return 1
        else
            grep -q '^simctl list devices booted -j$' "$call_log" || return 1
            grep -q '^simctl list devices unavailable$' "$call_log" || return 1
            [[ "$output" == *"booted_state=1"* ]] || return 1
        fi
    done
}

@test "simulator rows name unfinished Xcode setup or a missing Xcode instead of an unknown process" {
    local tmp_bin="$HOME/skip-reason-bin"
    local developer_dir="$HOME/skip-reason-apps/Xcode.app/Contents/Developer"
    mkdir -p "$tmp_bin" "$developer_dir/usr/bin" "$HOME/skip-reason-system/dyld" \
        "$HOME/Library/Developer/CoreSimulator/Caches/dyld" \
        "$HOME/Library/Developer/XCTestDevices/11111111-2222-3333-4444-555555555555"
    cat > "$developer_dir/usr/bin/xcodebuild" << 'XEOF'
#!/bin/bash
exit "$FIRST_LAUNCH_STATUS"
XEOF
    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
[[ "$*" == "--find simctl" ]]
XEOF
    cat > "$tmp_bin/xcode-select" << 'XEOF'
#!/bin/bash
printf '%s\n' "$SELECTED_DEVELOPER_DIR"
XEOF
    chmod +x "$developer_dir/usr/bin/xcodebuild" "$tmp_bin/xcrun" "$tmp_bin/xcode-select"

    # 124 is how run_with_timeout reports a check that ran out of time.
    local setup selected status_code reason row
    for setup in "$developer_dir|69|Xcode setup unfinished, run xcodebuild -runFirstLaunch" \
        "$developer_dir|124|process state unknown" \
        "/Library/Developer/CommandLineTools|0|no Xcode app found"; do
        IFS='|' read -r selected status_code reason <<< "$setup"
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" \
            SELECTED_DEVELOPER_DIR="$selected" FIRST_LAUNCH_STATUS="$status_code" \
            MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR="$HOME/skip-reason-system" \
            /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
unset DEVELOPER_DIR
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
source "$PROJECT_ROOT/lib/clean/app_caches.sh"
_MOLE_SIMCTL_XCODE_APP_ROOTS=("$HOME/no-apps")
pgrep() { return 1; }
note_activity() { :; }
safe_clean() { echo "UNEXPECTED_CLEAN:$*"; }
safe_sudo_remove() { echo "UNEXPECTED_CLEAN:$*"; }
clean_xcode_tools
clean_xcode_system_coresimulator_caches
clean_xcode_xctest_devices
EOF

        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        for row in "Simulator caches" "Xcode Simulator system cache" "Xcode XCTestDevices"; do
            [[ "$output" == *"$row · skipped ($reason)"* ]] || { echo "$output"; return 1; }
        done
        [[ "$output" != *"UNEXPECTED_CLEAN"* ]] || { echo "$output"; return 1; }
    done
}

@test "simctl resolution waits out a cold xcodebuild start" {
    # `xcrun --find` runs `xcodebuild -find` when its lookup cache misses, and
    # the first-launch check is xcodebuild itself. A cold start took 12.1s on an
    # Intel Mac, so the old 2s and 5s bounds left every simulator step unknown.
    local tmp_bin developer_dir call_log
    tmp_bin="$HOME/cold-xcode-bin"
    developer_dir="$HOME/Applications/Xcode.app/Contents/Developer"
    call_log="$HOME/cold-xcode-simctl.log"
    mkdir -p "$tmp_bin" "$developer_dir/usr/bin"
    rm -f "$call_log"

    cat > "$developer_dir/usr/bin/xcodebuild" << 'XEOF'
#!/bin/bash
[[ "$*" == "-checkFirstLaunchStatus" ]] || exit 2
exit 0
XEOF
    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
[[ "$*" == "--find simctl" ]] && exit 0
printf '%s\n' "$*" >> "$SIMCTL_CALL_LOG"
[[ "$*" == "simctl list devices booted -j" ]] && printf '{"devices":{}}\n'
exit 0
XEOF
    cat > "$tmp_bin/xcode-select" << XEOF
#!/bin/bash
printf '%s\n' "$developer_dir"
XEOF
    chmod +x "$developer_dir/usr/bin/xcodebuild" "$tmp_bin/xcrun" "$tmp_bin/xcode-select"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" \
        DRY_RUN=true SIMCTL_CALL_LOG="$call_log" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
unset DEVELOPER_DIR
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { :; }
# Each call that can start xcodebuild needs the 12.1s of a cold start, so a
# shorter bound times out.
run_with_timeout() {
    local duration="$1"
    shift
    case "$*" in
        *" xcrun --find simctl" | *"/xcodebuild -checkFirstLaunchStatus")
            if ((${duration%%.*} * 10 < 121)); then
                return 124
            fi
            ;;
    esac
    "$@"
}

state=0
_coresimulator_booted_device_state || state=$?
echo "booted_state=$state resolution=$_MOLE_SIMCTL_RESOLUTION_STATUS"
_MOLE_SIMCTL_RESOLUTION_STATUS=""
mobile_rc=0
clean_dev_mobile || mobile_rc=$?
echo "mobile_rc=$mobile_rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"booted_state=1 resolution=ready"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"mobile_rc=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"simctl could not be resolved"* ]] || { echo "$output"; return 1; }
    grep -q '^simctl list devices booted -j$' "$call_log" || { echo "$output"; return 1; }
    grep -q '^simctl list devices unavailable$' "$call_log" || { echo "$output"; return 1; }
}

@test "clean_dev_mobile uses the sole Xcode Beta candidate when CLT is selected (#1261)" {
    local tmp_bin candidate developer_dir
    tmp_bin="$HOME/simctl-single-bin"
    candidate="$HOME/Applications/Xcode-Beta.app"
    developer_dir="$candidate/Contents/Developer"
    mkdir -p "$tmp_bin" "$developer_dir"

    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
if [[ "$*" == "--find simctl" ]]; then
    [[ "${DEVELOPER_DIR:-}" == "$EXPECTED_DEVELOPER_DIR" ]] || exit 1
    exit
fi
printf '%s|%s\n' "${DEVELOPER_DIR:-}" "$*" >> "$SIMCTL_CALL_LOG"
case "$*" in
    "simctl list devices unavailable")
        printf '    iPhone 12 (ABCDEF01-2345-6789-ABCD-EF0123456789) (Shutdown) (unavailable)\n'
        exit 0
        ;;
esac
exit 1
XEOF
    cat > "$tmp_bin/xcode-select" << 'XEOF'
#!/bin/bash
printf '/Library/Developer/CommandLineTools\n'
XEOF
    chmod +x "$tmp_bin/xcrun" "$tmp_bin/xcode-select"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" \
        DRY_RUN=true EXPECTED_DEVELOPER_DIR="$developer_dir" \
        SIMCTL_CALL_LOG="$HOME/simctl-single.log" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

_MOLE_SIMCTL_XCODE_APP_ROOTS=("$HOME/Applications")
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { :; }

clean_dev_mobile
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Xcode unavailable simulators · would clean 1"* ]] || return 1
    [[ -s "$HOME/simctl-single.log" ]] || return 1
    while IFS= read -r call; do
        [[ "$call" == "$developer_dir|"* ]] || return 1
    done < "$HOME/simctl-single.log"
}

@test "clean_dev_mobile skips ambiguous Xcode candidates without choosing one (#1261)" {
    local tmp_bin
    tmp_bin="$HOME/simctl-ambiguous-bin"
    mkdir -p "$tmp_bin"
    for app in Xcode.app Xcode-Beta.app; do
        mkdir -p "$HOME/Applications/$app/Contents/Developer"
    done

    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
if [[ "$*" == "--find simctl" ]]; then
    [[ "${DEVELOPER_DIR:-}" == "$HOME/Applications/Xcode.app/Contents/Developer" ||
        "${DEVELOPER_DIR:-}" == "$HOME/Applications/Xcode-Beta.app/Contents/Developer" ]]
    exit
fi
printf '%s\n' "$*" >> "$SIMCTL_CALL_LOG"
exit 0
XEOF
    cat > "$tmp_bin/xcode-select" << 'XEOF'
#!/bin/bash
printf '/Library/Developer/CommandLineTools\n'
XEOF
    chmod +x "$tmp_bin/xcrun" "$tmp_bin/xcode-select"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" \
        SIMCTL_CALL_LOG="$HOME/simctl-ambiguous.log" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

_MOLE_SIMCTL_XCODE_APP_ROOTS=("$HOME/Applications")
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { echo "DEBUG:$*"; }

clean_dev_mobile
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"multiple Xcode apps found; set DEVELOPER_DIR"* ]] || return 1
    [[ "$output" == *"DEBUG:simctl Xcode candidate: $HOME/Applications/Xcode.app"* ]] || return 1
    [[ "$output" == *"DEBUG:simctl Xcode candidate: $HOME/Applications/Xcode-Beta.app"* ]] || return 1
    [[ ! -e "$HOME/simctl-ambiguous.log" ]] || return 1
}

@test "clean_dev_mobile does not replace a selected full Xcode when simctl is unavailable" {
    local tmp_bin selected candidate
    tmp_bin="$HOME/simctl-selected-invalid-bin"
    selected="$HOME/Applications/Xcode-Selected.app/Contents/Developer"
    candidate="$HOME/Applications/Xcode-Beta.app/Contents/Developer"
    mkdir -p "$tmp_bin" "$selected" "$candidate"

    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
printf '%s|%s\n' "${DEVELOPER_DIR:-}" "$*" >> "$SIMCTL_CALL_LOG"
if [[ "${DEVELOPER_DIR:-}" == "$CANDIDATE_DEVELOPER_DIR" ]]; then
    exit 0
fi
exit 1
XEOF
    cat > "$tmp_bin/xcode-select" << XEOF
#!/bin/bash
printf '$selected\n'
XEOF
    chmod +x "$tmp_bin/xcrun" "$tmp_bin/xcode-select"

    # GitHub's macOS image exports DEVELOPER_DIR. This case exercises the
    # xcode-select branch, so inherited toolchain state must not change it.
    run env -u DEVELOPER_DIR HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" \
        CANDIDATE_DEVELOPER_DIR="$candidate" \
        SIMCTL_CALL_LOG="$HOME/simctl-selected-invalid.log" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

_MOLE_SIMCTL_XCODE_APP_ROOTS=("$HOME/Applications")
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { :; }

clean_dev_mobile
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"simctl could not be resolved"* ]] || return 1
    local actual_calls
    actual_calls=$(cat "$HOME/simctl-selected-invalid.log")
    [[ -n "$actual_calls" ]] || return 1
    local actual_call
    while IFS= read -r actual_call; do
        if [[ "$actual_call" != "$selected|--find simctl" ]]; then
            printf 'unexpected simctl resolution call: %q\n' "$actual_call" >&2
            return 1
        fi
    done <<< "$actual_calls"
    [[ "$actual_calls" != *"$candidate|"* ]] || return 1
}

@test "clean_dev_mobile does not override an invalid explicit DEVELOPER_DIR (#1261)" {
    local tmp_bin candidate
    tmp_bin="$HOME/simctl-explicit-invalid-bin"
    candidate="$HOME/Applications/Xcode-Beta.app/Contents/Developer"
    mkdir -p "$tmp_bin" "$candidate"

    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
printf '%s\n' "$*" >> "$SIMCTL_CALL_LOG"
exit 0
XEOF
    cat > "$tmp_bin/xcode-select" << 'XEOF'
#!/bin/bash
printf '%s\n' "$*" >> "$XCODE_SELECT_CALL_LOG"
printf '/Library/Developer/CommandLineTools\n'
XEOF
    chmod +x "$tmp_bin/xcrun" "$tmp_bin/xcode-select"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" \
        DEVELOPER_DIR="$HOME/MissingXcode.app/Contents/Developer" \
        SIMCTL_CALL_LOG="$HOME/simctl-explicit-invalid.log" \
        XCODE_SELECT_CALL_LOG="$HOME/xcode-select-explicit-invalid.log" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

_MOLE_SIMCTL_XCODE_APP_ROOTS=("$HOME/Applications")
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { :; }

clean_dev_mobile
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"DEVELOPER_DIR has no simctl"* ]] || return 1
    [[ ! -e "$HOME/simctl-explicit-invalid.log" ]] || return 1
    [[ ! -e "$HOME/xcode-select-explicit-invalid.log" ]] || return 1
}

@test "clean_dev_mobile does not race a timed-out simctl delete with manual removal" {
    local tmp_bin developer_dir
    tmp_bin="$HOME/simctl-delete-failure-bin"
    developer_dir="$HOME/Xcode-delete-failure.app/Contents/Developer"
    mkdir -p "$tmp_bin" "$developer_dir" \
        "$HOME/Library/Developer/CoreSimulator/Devices/ABCDEF01-2345-6789-ABCD-EF0123456789"

    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
case "$*" in
    "--find simctl")
        exit 0
        ;;
    "simctl list devices unavailable")
        printf '    iPhone 12 (ABCDEF01-2345-6789-ABCD-EF0123456789) (Shutdown) (unavailable)\n'
        exit 0
        ;;
    "simctl delete unavailable")
        exit 124
        ;;
esac
exit 1
XEOF
    cat > "$tmp_bin/xcode-select" << XEOF
#!/bin/bash
printf '$developer_dir\n'
XEOF
    chmod +x "$tmp_bin/xcrun" "$tmp_bin/xcode-select"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" \
        DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
safe_remove() { echo "UNEXPECTED_FALLBACK:$1"; return 1; }
note_activity() { :; }
debug_log() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }

clean_dev_mobile
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Xcode unavailable simulators · cleanup timed out"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_FALLBACK"* ]] || return 1
    [[ "$output" != *"Xcode unavailable simulators · removed"* ]] || return 1
}

@test "clean_dev_mobile does not bypass simctl when a device becomes busy" {
    local tmp_bin developer_dir
    tmp_bin="$HOME/simctl-busy-bin"
    developer_dir="$HOME/Xcode-busy.app/Contents/Developer"
    mkdir -p "$tmp_bin" "$developer_dir" \
        "$HOME/Library/Developer/CoreSimulator/Devices/ABCDEF01-2345-6789-ABCD-EF0123456789"

    cat > "$tmp_bin/xcrun" << 'XEOF'
#!/bin/bash
case "$*" in
    "--find simctl")
        exit 0
        ;;
    "simctl list devices unavailable")
        printf '    iPhone 12 (ABCDEF01-2345-6789-ABCD-EF0123456789) (Shutdown) (unavailable)\n'
        exit 0
        ;;
    "simctl delete unavailable")
        printf 'device is busy\n' >&2
        exit 1
        ;;
esac
exit 1
XEOF
    cat > "$tmp_bin/xcode-select" << XEOF
#!/bin/bash
printf '$developer_dir\n'
XEOF
    chmod +x "$tmp_bin/xcrun" "$tmp_bin/xcode-select"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$tmp_bin:$PATH" \
        DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
safe_remove() { echo "UNEXPECTED_FALLBACK:$1"; return 1; }
note_activity() { :; }
debug_log() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }

clean_dev_mobile
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"cleanup failed (device in use)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_FALLBACK"* ]] || return 1
    [[ "$output" != *"Xcode unavailable simulators · removed"* ]] || return 1
}

@test "clean_dev_mobile never deletes from a timed-out list or reports a timed-out recount as success" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        SIMCTL_SAFETY_LOG="$HOME/simctl-safety.log" \
        SIMCTL_RECOUNT_STATE="$HOME/simctl-recount.state" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
get_path_size_kb() { echo "1"; }
note_activity() { :; }
debug_log() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
cleanup_result_color_kb() { printf '%s' "$GREEN"; }
xcrun() { return 0; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/Xcode.app/Contents/Developer"
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
}

scenario="list-timeout"
_run_simctl() {
    shift
    case "$*" in
        "list devices unavailable")
            if [[ "$scenario" == "list-timeout" ]]; then
                echo "    iPhone 12 (ABCDEF01-2345-6789-ABCD-EF0123456789) (Shutdown) (unavailable)"
                return 124
            fi
            if [[ ! -e "$SIMCTL_RECOUNT_STATE" ]]; then
                touch "$SIMCTL_RECOUNT_STATE"
                echo "    iPhone 12 (ABCDEF01-2345-6789-ABCD-EF0123456789) (Shutdown) (unavailable)"
                return 0
            fi
            return 124
            ;;
        "delete unavailable")
            printf 'DELETE\n' >> "$SIMCTL_SAFETY_LOG"
            return 0
            ;;
    esac
    return 1
}

clean_dev_mobile
if [[ -e "$SIMCTL_SAFETY_LOG" ]]; then
    echo "UNEXPECTED_DELETE_AFTER_LIST_TIMEOUT"
fi

scenario="recount-timeout"
clean_dev_mobile
printf 'DELETE_COUNT=%s\n' "$(wc -l < "$SIMCTL_SAFETY_LOG" | tr -d ' ')"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"simctl probe timed out"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DELETE_AFTER_LIST_TIMEOUT"* ]] || return 1
    [[ "$output" == *"cleanup completed, unable to verify remaining devices"* ]] || return 1
    [[ "$output" == *"DELETE_COUNT=1"* ]] || return 1
    [[ "$output" != *"removed 1"* ]] || return 1
}

@test "clean_dev_mobile deletes unavailable devices through a size timeout and stops on a signal" {
    # Sizing only feeds the freed total (weekly-audit shell-and-test-pitfalls.md, section 15): a timeout
    # still reaches simctl delete with a partial total, a signal stops first.
    local udid="ABCDEF01-2345-6789-ABCD-EF0123456789"
    local size_status case_home
    for size_status in 124 130; do
        case_home="$HOME/simctl-size-$size_status"
        mkdir -p "$case_home/Library/Developer/CoreSimulator/Devices/$udid"

        run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
            MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 MOLE_CLEAN_SIZING_TIMEOUTS=0 \
            SIMCTL_CALL_LOG="$case_home/simctl-calls.log" SIZE_STATUS="$size_status" \
            /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
note_activity() { :; }
debug_log() { :; }
xcrun() { :; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/Xcode.app/Contents/Developer"
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
}
_run_simctl() {
    shift
    printf '%s\n' "$*" >> "$SIMCTL_CALL_LOG"
    case "$*" in
        "list devices unavailable")
            printf '    iPhone 12 (ABCDEF01-2345-6789-ABCD-EF0123456789) (Shutdown) (unavailable)\n'
            return 0
            ;;
        "delete unavailable") return 0 ;;
    esac
    return 1
}
get_path_size_kb() { return "$SIZE_STATUS"; }

rc=0
clean_dev_mobile || rc=$?
printf 'RC=%s CANCEL=%s PARTIAL=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS" "$MOLE_CLEAN_SIZING_TIMEOUTS"
EOF

        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        if [[ "$size_status" == 124 ]]; then
            [[ "$output" == *"RC=0 CANCEL=0 PARTIAL=1"* ]] || { echo "$output"; return 1; }
            grep -q '^delete unavailable$' "$case_home/simctl-calls.log" || return 1
        else
            [[ "$output" == *"RC=130 CANCEL=130"* ]] || { echo "$output"; return 1; }
            if grep -q '^delete unavailable$' "$case_home/simctl-calls.log"; then
                return 1
            fi
        fi
    done
}

@test "clean_dev_mobile adds removed unavailable simulators to the run totals (#2045)" {
    # The row printed the measured bytes while Removed: never counted them,
    # so the run total read less than this one row (#2039).
    local udid="ABCDEF01-2345-6789-ABCD-EF0123456789"
    local case_home="$HOME/simctl-delete-totals"
    mkdir -p "$case_home/Library/Developer/CoreSimulator/Devices/$udid"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 \
        SIMCTL_DELETED="$case_home/simctl-deleted" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
get_path_size_kb() { echo "2048"; }
note_activity() { :; }
debug_log() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
cleanup_result_color_kb() { printf '%s' "$GREEN"; }
xcrun() { :; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/Xcode.app/Contents/Developer"
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
}
_run_simctl() {
    shift
    case "$*" in
        "list devices unavailable")
            [[ -e "$SIMCTL_DELETED" ]] ||
                printf '    iPhone 12 (ABCDEF01-2345-6789-ABCD-EF0123456789) (Shutdown) (unavailable)\n'
            return 0
            ;;
        "delete unavailable")
            : > "$SIMCTL_DELETED"
            return 0
            ;;
    esac
    return 1
}
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_dev_mobile
printf 'TOTALS=%s:%s:%s\n' "$files_cleaned" "$total_size_cleaned" "$total_items"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Xcode unavailable simulators · removed 1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"TOTALS=1:2048:1"* ]] || { echo "$output"; return 1; }
}

@test "clean_dev_mobile logs simctl delete unavailable in operations.log (#2056)" {
    local udid="ABCDEF01-2345-6789-ABCD-EF0123456789"
    local case_home="$HOME/simctl-delete-oplog"
    local script="$case_home/run.sh"
    mkdir -p "$case_home/Library/Developer/CoreSimulator/Devices/$udid"
    cat > "$script" << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
get_path_size_kb() { echo "2048"; }
note_activity() { :; }
debug_log() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
cleanup_result_color_kb() { printf '%s' "$GREEN"; }
log_operation() { echo "OPLOG:$2|$3|$4"; }
xcrun() { :; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/Xcode.app/Contents/Developer"
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
}
_run_simctl() {
    shift
    case "$*" in
        "list devices unavailable")
            [[ -e "$SIMCTL_DELETED" ]] ||
                printf '    iPhone 12 (ABCDEF01-2345-6789-ABCD-EF0123456789) (Shutdown) (unavailable)\n'
            return 0
            ;;
        "delete unavailable")
            [[ "$SIMCTL_DELETE_RC" -eq 0 ]] || return "$SIMCTL_DELETE_RC"
            : > "$SIMCTL_DELETED"
            return 0
            ;;
    esac
    return 1
}
clean_dev_mobile
EOF

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 \
        SIMCTL_DELETED="$case_home/simctl-deleted" SIMCTL_DELETE_RC=0 \
        /bin/bash --noprofile --norc "$script"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Xcode unavailable simulators · removed 1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"OPLOG:REMOVED|simctl delete unavailable|owner command"* ]] || { echo "$output"; return 1; }

    rm -f "$case_home/simctl-deleted"
    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 \
        SIMCTL_DELETED="$case_home/simctl-deleted" SIMCTL_DELETE_RC=1 \
        /bin/bash --noprofile --norc "$script"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Xcode unavailable simulators cleanup failed"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"|simctl delete unavailable|"* ]] || { echo "$output"; return 1; }
}

@test "a completed simctl deletion remains logged when the recount is interrupted" {
    local fixture_home="$BATS_TEST_TMPDIR/simctl-recount"
    mkdir -p "$fixture_home"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" SUDO_USER= \
        MOLE_TEST_NO_AUTH=1 MOLE_DRY_RUN=0 MO_NO_OPLOG=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
[[ "$MOLE_USER_HOME" == "$HOME" && "$DRY_RUN" == false ]] || exit 90

check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
check_orphaned_simulator_runtimes() { :; }
_xcode_safe_clean_guarded() { :; }
safe_clean() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
xcrun() { return 91; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/fake-Xcode"
    _MOLE_SIMCTL_RESOLUTION_STATUS=ready
}
_run_simctl() {
    shift
    case "$*" in
        "list devices unavailable")
            if [[ -e "$HOME/delete-succeeded" ]]; then
                printf 'recount interrupted\n' >> "$HOME/simctl.trace"
                # In command substitution, Bash's $$ still identifies the
                # fixture shell that sourced clean.sh and installed its trap.
                kill -TERM "$$"
            else
                printf '    iPhone 12 (ABCDEF01-2345-6789-ABCD-EF0123456789) (Shutdown) (unavailable)\n'
            fi
            ;;
        "delete unavailable")
            : > "$HOME/delete-succeeded"
            printf 'delete succeeded\n' >> "$HOME/simctl.trace"
            ;;
        *) return 92 ;;
    esac
}
clean_dev_mobile
EOF
    [ "$status" -eq 143 ] || { printf '%s\n' "$output"; return 1; }
    [[ "$(cat "$fixture_home/simctl.trace")" == $'delete succeeded\nrecount interrupted' ]] || return 1
    local op_log="$fixture_home/Library/Logs/mole/operations.log"
    [ -f "$op_log" ] || return 1
    [ "$(grep -Fc 'REMOVED simctl delete unavailable (owner command)' "$op_log")" -eq 1 ]
}

@test "clean_dev_mobile names a macOS privacy refusal from simctl delete unavailable" {
    # On macOS 27 CoreSimulator cannot move a device's data folder and simctl
    # says "You don't have permission" with an Operation not permitted cause.
    # That is macOS refusing access, not a generic failure.
    local udid="ABCDEF01-2345-6789-ABCD-EF0123456789"
    local case_home="$HOME/simctl-delete-privacy"
    mkdir -p "$case_home/Library/Developer/CoreSimulator/Devices/$udid"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { :; }
safe_clean() { :; }
get_path_size_kb() { echo "1"; }
note_activity() { :; }
debug_log() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
cleanup_result_color_kb() { printf '%s' "$GREEN"; }
xcrun() { :; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/Xcode.app/Contents/Developer"
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
}
_run_simctl() {
    shift
    case "$*" in
        "list devices unavailable")
            printf '    iPhone 16 (ABCDEF01-2345-6789-ABCD-EF0123456789) (Shutdown) (unavailable)\n'
            return 0
            ;;
        "delete unavailable")
            printf '%s\n' 'An error was encountered processing the command (domain=NSCocoaErrorDomain, code=513):' \
                'Errors encountered while deleting multiple devices.' "You don’t have permission." >&2
            return 1
            ;;
    esac
    return 1
}
clean_dev_mobile
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Xcode unavailable simulators cleanup failed (macOS denied access)"* ]] || { echo "$output"; return 1; }
}

@test "clean_dev_mobile stops when simctl delete unavailable is interrupted" {
    # Ctrl-C while `simctl delete unavailable` holds the terminal reaches only
    # the child. A signal stops cleanup before the recount and later caches;
    # a plain failure or a timeout is a reported skip and cleanup continues.
    local udid="ABCDEF01-2345-6789-ABCD-EF0123456789"
    local delete_status case_home
    for delete_status in 130 143 1 124; do
        case_home="$HOME/simctl-delete-$delete_status"
        mkdir -p "$case_home/Library/Developer/CoreSimulator/Devices/$udid"

        run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
            MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 \
            SIMCTL_CALL_LOG="$case_home/simctl-calls.log" DELETE_STATUS="$delete_status" \
            /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
check_android_ndk() { :; }
clean_xcode_documentation_cache() { :; }
clean_xcode_system_coresimulator_caches() { :; }
clean_xcode_xctest_devices() { :; }
clean_xcode_device_support() { echo "LATER_DEVICE_SUPPORT"; }
safe_clean() { :; }
get_path_size_kb() { echo "1"; }
note_activity() { :; }
debug_log() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
cleanup_result_color_kb() { printf '%s' "$GREEN"; }
xcrun() { :; }
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_DEVELOPER_DIR="$HOME/Xcode.app/Contents/Developer"
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
}
_run_simctl() {
    shift
    printf '%s\n' "$*" >> "$SIMCTL_CALL_LOG"
    case "$*" in
        "list devices unavailable")
            printf '    iPhone 12 (ABCDEF01-2345-6789-ABCD-EF0123456789) (Shutdown) (unavailable)\n'
            return 0
            ;;
        "delete unavailable") return "$DELETE_STATUS" ;;
    esac
    return 1
}

rc=0
clean_dev_mobile || rc=$?
printf 'RC=%s CANCEL=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS"
EOF

        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        local list_calls
        list_calls=$(grep -c '^list devices unavailable$' "$case_home/simctl-calls.log" || true)
        case "$delete_status" in
            130 | 143)
                [[ "$output" == *"RC=$delete_status CANCEL=$delete_status"* ]] || { echo "$output"; return 1; }
                [[ "$output" != *"cleanup failed"* ]] || { echo "$output"; return 1; }
                [[ "$output" != *"LATER_DEVICE_SUPPORT"* ]] || { echo "$output"; return 1; }
                [ "$list_calls" -eq 1 ] || { echo "recount ran after an interrupted delete"; return 1; }
                ;;
            1)
                [[ "$output" == *"RC=0 CANCEL=0"* ]] || { echo "$output"; return 1; }
                [[ "$output" == *"Xcode unavailable simulators cleanup failed"* ]] || { echo "$output"; return 1; }
                [[ "$output" == *"LATER_DEVICE_SUPPORT"* ]] || { echo "$output"; return 1; }
                ;;
            124)
                [[ "$output" == *"RC=0 CANCEL=0"* ]] || { echo "$output"; return 1; }
                [[ "$output" == *"Xcode unavailable simulators · cleanup timed out"* ]] || { echo "$output"; return 1; }
                [[ "$output" == *"LATER_DEVICE_SUPPORT"* ]] || { echo "$output"; return 1; }
                ;;
        esac
    done
}

@test "clean_dev_ai_agents protects the copilot version pointed at by ~/.local/bin/copilot" {
    local copilot_root="$HOME/.copilot/pkg/universal"
    local bin_dir="$HOME/.local/bin"
    rm -rf "$HOME/.copilot" "$HOME/.local/share/claude" "$HOME/.local/share/cursor-agent" "$bin_dir"
    mkdir -p "$copilot_root" "$bin_dir"

    mkdir -p "$copilot_root/1.0.5" "$copilot_root/1.0.32" "$copilot_root/1.0.34"
    : > "$copilot_root/1.0.32/copilot"
    ln -s "../../.copilot/pkg/universal/1.0.32/copilot" "$bin_dir/copilot"

    # Keep the active version older than a pre-downloaded update. The launcher,
    # not mtime order, must decide which version remains pinned.
    touch -t 202604010000 "$copilot_root/1.0.5"
    touch -t 202604200000 "$copilot_root/1.0.32"
    touch -t 202604250000 "$copilot_root/1.0.34"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
# Idle: these cases cover retention, not the open-file hold.
_mole_container_cache_has_open_handle() { return 1; }
note_activity() { :; }
safe_clean() { echo "$1|$2"; }
clean_dev_ai_agents
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"/1.0.5|GitHub Copilot CLI old version"* ]] || return 1
    [[ "$output" != *"/1.0.32|"* ]] || return 1
    [[ "$output" != *"/1.0.34|"* ]]
}

@test "developer debug identifies the active step before it can stall" {
    run env HOME="$HOME/developer-step-debug" PROJECT_ROOT="$PROJECT_ROOT" \
        MO_DEBUG=1 MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
stalled_step() {
    grep -qF 'Starting developer cleanup step: stalled_step' "$DEBUG_LOG_FILE" || return 9
    return 130
}
rc=0
_run_developer_cleanup_step --strict stalled_step || rc=$?
printf 'RC=%s CANCEL=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Starting developer cleanup step: stalled_step"* ]] || return 1
    [[ "$output" == *"RC=130 CANCEL=130"* ]] || return 1
}

@test "developer step start diagnostics stay quiet outside debug mode" {
    run env HOME="$HOME/developer-step-quiet" PROJECT_ROOT="$PROJECT_ROOT" \
        MO_DEBUG=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
quiet_step() { return 0; }
_run_developer_cleanup_step quiet_step
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ -z "$output" ]] || return 1
}

@test "developer cleanup stops before later tools after agent inventory cancellation" {
    run env HOME="$HOME/developer-aggregate-timeout" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_CURRENT_COMMAND=clean /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
stop_section_spinner() { :; }
for fn in \
    clean_dev_npm clean_dev_python clean_dev_go clean_dev_mise clean_dev_rust \
    check_rust_toolchains clean_dev_ruby clean_dev_perl clean_dev_docker \
    clean_dev_cloud clean_dev_nix clean_dev_shell clean_dev_frontend \
    clean_project_caches clean_dev_mobile clean_dev_jvm \
    clean_dev_jetbrains_toolbox clean_dev_jetbrains_logs; do
    eval "$fn() { :; }"
done
clean_dev_ai_agents() {
    _mole_record_clean_cancellation 124
    return 124
}
clean_dev_automation_browsers() { echo "UNEXPECTED_LATER_DELETE"; }
clean_dev_orphan_servers() { echo "UNEXPECTED_LATER_DELETE"; }
clean_dev_other_langs() { echo "UNEXPECTED_LATER_DELETE"; }
set +e
clean_developer_tools
rc=$?
set -e
printf 'DEVELOPER_RC:%s CANCEL:%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS"
[[ $rc -eq 124 && $MOLE_CLEAN_CANCEL_STATUS -eq 124 ]]
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"DEVELOPER_RC:124 CANCEL:124"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_LATER_DELETE"* ]]
}

@test "Xcode root overrides are honored only in test mode" {
    local override="$HOME/xctest-override"
    mkdir -p "$override/11111111-2222-3333-4444-555555555555"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_XCODE_XCTEST_DEVICES_DIR="$override" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 1; }
_coresimulator_booted_device_state() { return 1; }
safe_clean() { for target in "$@"; do printf 'SAFE:%s\n' "$target"; done; }
MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 clean_xcode_xctest_devices
echo "REAL_DONE"
for seam in MOLE_XCODE_DOCUMENTATION_CACHE_DIR MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR; do
    export "$seam=$HOME/fake-system-root"
    printf 'REAL:%s:%s\n' "$seam" "$(MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 mole_test_path_override "$seam" /Library/default)"
    printf 'TEST:%s:%s\n' "$seam" "$(MOLE_TEST_MODE=1 mole_test_path_override "$seam" /Library/default)"
done
MOLE_TEST_MODE=1 clean_xcode_xctest_devices
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local real_part="${output%%REAL_DONE*}"
    [[ "$real_part" != *"$override"* ]] || { echo "override used outside test mode: $output"; return 1; }
    [[ "$output" == *"REAL:MOLE_XCODE_DOCUMENTATION_CACHE_DIR:/Library/default"* ]] || return 1
    [[ "$output" == *"REAL:MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR:/Library/default"* ]] || return 1
    [[ "$output" == *"TEST:MOLE_XCODE_DOCUMENTATION_CACHE_DIR:$HOME/fake-system-root"* ]] || return 1
    # Positive control: in test mode the same override reaches the cleaner.
    [[ "$output" == *"SAFE:$override/11111111-2222-3333-4444-555555555555"* ]]
}

@test "test-only cleanup root overrides are read only through the test-mode guard" {
    run python3 - "$PROJECT_ROOT" << 'PY'
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
seams = [
    "MOLE_XCODE_DOCUMENTATION_CACHE_DIR",
    "MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR",
    "MOLE_XCODE_XCTEST_DEVICES_DIR",
    "MOLE_CHROME_APP_PATHS",
    "MOLE_EDGE_APP_PATHS",
    "MOLE_BRAVE_APP_PATHS",
    "MOLE_EXTERNAL_VOLUMES_ROOT",
]
files = [root / "mole"] + sorted((root / "lib").rglob("*.sh")) + sorted((root / "bin").rglob("*.sh"))
guarded = {s: 0 for s in seams}
bad = []
for path in files:
    for lineno, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
        code = line.lstrip()
        if code.startswith("#"):
            continue
        code = re.sub(r"\s#.*$", "", code)
        for seam in seams:
            if re.search(r"\$\{?" + seam + r"\b", code):
                bad.append(f"{path.relative_to(root)}:{lineno}: {line.strip()}")
            if re.search(r"\bmole_test_path_override\s+\"?" + seam + r"\b", code):
                guarded[seam] += 1
missing = [s for s, n in guarded.items() if n == 0]
for b in bad:
    print("UNGUARDED " + b)
for m in missing:
    print("NO_GUARDED_SITE " + m)
sys.exit(1 if bad or missing else 0)
PY
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "clean_xcode_xctest_devices stops when Xcode starts after the first clone" {
    local root="$HOME/RacingXCTestDevices"
    mkdir -p "$root"/{11111111,22222222,33333333}-2222-3333-4444-555555555555
    run env MOLE_XCODE_XCTEST_DEVICES_DIR="$root" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
pgrep() { [[ -f "$BATS_TEST_TMPDIR/xcode-started" && "$2" == *Xcode* ]]; }
_coresimulator_booted_device_state() { return 1; }
safe_remove() {
    printf '%s\n' "$1" >> "$BATS_TEST_TMPDIR/xcode-started"
}
clean_xcode_xctest_devices
EOF
    [ "$status" -eq 0 ] || return 1
    [ "$(wc -l < "$BATS_TEST_TMPDIR/xcode-started")" -eq 1 ] || return 1
    [[ "$(cat "$BATS_TEST_TMPDIR/xcode-started")" == "$root/"*-2222-3333-4444-555555555555 ]]
}
