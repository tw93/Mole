#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home whitelist-home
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
    rm -rf "$HOME/.config"
    mkdir -p "$HOME"
    WHITELIST_PATH="$HOME/.config/mole/whitelist"
}

@test "patterns_equivalent treats paths with tilde expansion as equal" {
    local status
    if HOME="$HOME" /bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/manage/whitelist.sh'; patterns_equivalent '~/.cache/test' \"\$HOME/.cache/test\""; then
        status=0
    else
        status=$?
    fi
    [ "$status" -eq 0 ]
}

@test "patterns_equivalent distinguishes different paths" {
    local status
    if HOME="$HOME" /bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/manage/whitelist.sh'; patterns_equivalent '~/.cache/test' \"\$HOME/.cache/other\""; then
        status=0
    else
        status=$?
    fi
    [ "$status" -ne 0 ]
}

@test "shared whitelist keeps the last protection without a trailing newline" {
    mkdir -p "$HOME/.config/mole"
    printf '%s' "$HOME/Applications/Protected.app" > "$WHITELIST_PATH"
    run /bin/bash -c '
        source "$1/lib/core/common.sh"
        load_mole_whitelist "$HOME" || exit 1
        is_path_whitelisted "$HOME/Applications/Protected.app"
    ' bash "$PROJECT_ROOT"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "whitelist editor keeps the last protection without a trailing newline" {
    mkdir -p "$HOME/.config/mole"
    printf '%s' "$HOME/Applications/Protected.app" > "$WHITELIST_PATH"
    run /bin/bash -c '
        source "$1/lib/manage/whitelist.sh"
        load_whitelist || exit 1
        printf "%s\n" "${CURRENT_WHITELIST_PATTERNS[@]}"
    ' bash "$PROJECT_ROOT"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"$HOME/Applications/Protected.app"* ]]
}

@test "whitelist loaders read a line copied whole from the dry-run file list" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=true
CLEAN_PREVIEW_FINAL_FILE="$HOME/.config/mole/clean-list.txt"
prepare_clean_preview_file
CURRENT_SECTION="User essentials"
append_dry_run_cleanup_target "$HOME/Library/Caches/One App" 3000 1 true
append_dry_run_cleanup_target "$HOME/Library/Caches/com.example.many" 1200000 12 true
append_dry_run_cleanup_target "$HOME/Library/Caches/com.example.many/nested" 40 1 true
append_dry_run_cleanup_target "$HOME/Library/Caches/com.example.unknown" 0 2 false
render_clean_preview_from_ledger
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep "^$HOME/Library/Caches/" "$HOME/.config/mole/clean-list.txt" > "$WHITELIST_PATH"
    [ "$(grep -c '  # ' "$WHITELIST_PATH")" -eq 4 ] || { cat "$WHITELIST_PATH"; return 1; }
    # A folder may hold the same marker; only a size note is dropped.
    printf '%s\n' "$HOME/Library/Caches/Issue  # 12" >> "$WHITELIST_PATH"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
caches="$HOME/Library/Caches"
expected=("$caches/One App" "$caches/com.example.many" "$caches/com.example.many/nested"
    "$caches/com.example.unknown" "$caches/Issue  # 12")
load_whitelist clean
for path in "${expected[@]}"; do
    is_whitelisted "$path" || { echo "editor lost: $path"; exit 1; }
done
load_mole_whitelist "$HOME"
for path in "${expected[@]}"; do
    is_path_whitelisted "$path" || { echo "clean lost: $path"; exit 1; }
done
if is_path_whitelisted "$caches/com.example.other"; then exit 1; fi
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "save_whitelist_patterns keeps unique entries and preserves header" {
    HOME="$HOME" /bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/manage/whitelist.sh'; save_whitelist_patterns \"\$HOME/.cache/foo\" \"\$HOME/.cache/foo\" \"\$HOME/.cache/bar\""

    [[ -f "$WHITELIST_PATH" ]] || return 1

    lines=()
    while IFS= read -r line; do
        lines+=("$line")
    done < "$WHITELIST_PATH"
    [ "${#lines[@]}" -ge 4 ]
    occurrences=$(grep -c "$HOME/.cache/foo" "$WHITELIST_PATH")
    [ "$occurrences" -eq 1 ]
}

@test "a failed first whitelist save keeps clean defaults and legacy optimize exclusions" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
mkdir -p "$HOME/.config/mole"
printf '%s\n' fix_broken_configs > "$HOME/.config/mole/whitelist_checks"

# Allow file creation but fail the first write, as on a full disk.
(
    trap '' XFSZ
    ulimit -f 0 || exit 1
    if save_whitelist_patterns clean "$HOME/.cache/keep"; then exit 1; fi
    load_whitelist optimize || :
) > /dev/null 2>&1 || exit 1

load_mole_whitelist "$HOME" || exit 1
is_path_whitelisted "$HOME/.gradle/caches/build-cache-1" || { echo "lost Gradle default"; exit 1; }
load_whitelist optimize || exit 1
is_whitelisted fix_broken_configs || { echo "lost legacy exclusion"; exit 1; }
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "save_whitelist_patterns keeps the previous list when a write fails" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
list="$HOME/.config/mole/whitelist"
save_whitelist_patterns "$HOME/.cache/kept-a" "$HOME/.cache/kept-b" "$HOME/.cache/kept-c"
cp "$list" "$HOME/whitelist.before"
# A write error part-way through the save, as on a full disk: any write that
# carries this pattern fails.
fail_pattern="$HOME/.cache/new-unwritable"
echo() {
    local arg
    for arg in "$@"; do [[ "$arg" != "$fail_pattern" ]] || return 1; done
    builtin echo "$@"
}
printf() {
    local arg
    for arg in "$@"; do [[ "$arg" != "$fail_pattern" ]] || return 1; done
    builtin printf "$@"
}
rc=0
save_whitelist_patterns "$HOME/.cache/new-ok" "$fail_pattern" || rc=$?
unset -f echo printf
[[ "$rc" -ne 0 ]] || exit 1
cmp "$HOME/whitelist.before" "$list" || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "save_whitelist_patterns writes through a dotfile link and keeps the mode" {
    mkdir -p "$HOME/.config/mole" "$HOME/dotfiles"
    printf '%s\n' '# old list' > "$HOME/dotfiles/mole-whitelist"
    chmod 640 "$HOME/dotfiles/mole-whitelist"
    ln -s ../../dotfiles/mole-whitelist "$WHITELIST_PATH"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
save_whitelist_patterns "$HOME/.cache/linked"
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ -L "$WHITELIST_PATH" ]] || return 1
    grep -qxF "$HOME/.cache/linked" "$HOME/dotfiles/mole-whitelist" || return 1
    [ "$(/usr/bin/stat -f '%Lp' "$HOME/dotfiles/mole-whitelist")" = "640" ]
}

@test "load_whitelist falls back to defaults when config missing" {
    rm -f "$WHITELIST_PATH"
    HOME="$HOME" /bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/manage/whitelist.sh'; rm -f \"\$HOME/.config/mole/whitelist\"; load_whitelist; printf '%s\n' \"\${CURRENT_WHITELIST_PATTERNS[@]}\"" > "$HOME/current_whitelist.txt"
    HOME="$HOME" /bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/manage/whitelist.sh'; printf '%s\n' \"\${DEFAULT_WHITELIST_PATTERNS[@]}\"" > "$HOME/default_whitelist.txt"

    current=()
    while IFS= read -r line; do
        current+=("$line")
    done < "$HOME/current_whitelist.txt"

    defaults=()
    while IFS= read -r line; do
        defaults+=("$line")
    done < "$HOME/default_whitelist.txt"

    # Every convenience default must survive, and the hard-safety entries are
    # merged on top. Asserting a count would re-pin a number that changes
    # whenever either list grows; assert the containment instead.
    [ "${#defaults[@]}" -gt 0 ]
    local expected
    for expected in "${defaults[@]}"; do
        expected="${expected/\$HOME/$HOME}"
        printf '%s\n' "${current[@]}" | grep -qxF "$expected" || {
            echo "missing default: $expected"
            return 1
        }
    done
    [ "${current[0]}" = "${defaults[0]/\$HOME/$HOME}" ]

    safety=()
    while IFS= read -r line; do
        safety+=("$line")
    done < <(HOME="$HOME" /bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/manage/whitelist.sh'; printf '%s\n' \"\${SAFETY_WHITELIST_PATTERNS[@]}\"")
    for expected in "${safety[@]}"; do
        printf '%s\n' "${current[@]}" | grep -qxF "$expected" || {
            echo "missing safety entry: $expected"
            return 1
        }
    done
}

@test "is_whitelisted matches saved patterns exactly" {
    local status
    if HOME="$HOME" /bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/manage/whitelist.sh'; save_whitelist_patterns \"\$HOME/.cache/unique-pattern\"; load_whitelist; is_whitelisted \"\$HOME/.cache/unique-pattern\""; then
        status=0
    else
        status=$?
    fi
    [ "$status" -eq 0 ]

    if HOME="$HOME" /bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/manage/whitelist.sh'; save_whitelist_patterns \"\$HOME/.cache/unique-pattern\"; load_whitelist; is_whitelisted \"\$HOME/.cache/other-pattern\""; then
        status=0
    else
        status=$?
    fi
    [ "$status" -ne 0 ]
}

@test "optimize whitelist protects a path written with ~" {
    local optimize_path="$HOME/.config/mole/whitelist_optimize"
    mkdir -p "$(dirname "$optimize_path")"
    # shellcheck disable=SC2088 # The literal ~ is the case under test.
    printf '%s\n' '~/Library/Preferences/com.example.keep.plist' > "$optimize_path"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
load_whitelist optimize
is_path_whitelisted "$HOME/Library/Preferences/com.example.keep.plist" || exit 11
if is_path_whitelisted "$HOME/Library/Preferences/com.example.other.plist"; then exit 12; fi
printf 'saved:%s\n' "${CURRENT_WHITELIST_PATTERNS[@]}"
EOF

    rm -f "$optimize_path"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *'saved:~/Library/Preferences/com.example.keep.plist'* ]]
}

@test "optimize whitelist ignores and does not resave removed task ids" {
    local optimize_path="$HOME/.config/mole/whitelist_optimize"
    mkdir -p "$(dirname "$optimize_path")"
    printf 'dock_refresh\nmemory_pressure_relief\nlaunch_services_rebuild\ncache_refresh\n' > "$optimize_path"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
load_whitelist optimize
printf 'loaded:%s\n' "${CURRENT_WHITELIST_PATTERNS[@]}"
save_whitelist_patterns optimize dock_refresh memory_pressure_relief launch_services_rebuild cache_refresh
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"loaded:cache_refresh"* ]] || return 1
    [[ "$output" != *"loaded:dock_refresh"* ]] || return 1
    [[ "$output" != *"loaded:memory_pressure_relief"* ]] || return 1
    [[ "$output" != *"loaded:launch_services_rebuild"* ]] || return 1
    grep -qFx 'cache_refresh' "$optimize_path"
    run grep -qFx 'dock_refresh' "$optimize_path"
    [ "$status" -eq 1 ]
    run grep -qFx 'memory_pressure_relief' "$optimize_path"
    [ "$status" -eq 1 ]
    run grep -qFx 'launch_services_rebuild' "$optimize_path"
    [ "$status" -eq 1 ]
}

@test "load_whitelist merges FINDER_METADATA into an existing custom file (#1396)" {
    mkdir -p "$(dirname "$WHITELIST_PATH")"
    printf '%s\n' "$HOME/.cache/custom-keep/*" > "$WHITELIST_PATH"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
load_whitelist
has_sentinel=false
has_custom=false
for p in "${CURRENT_WHITELIST_PATTERNS[@]}"; do
    [[ "$p" == "$FINDER_METADATA_SENTINEL" ]] && has_sentinel=true
    [[ "$p" == "$HOME/.cache/custom-keep/*" ]] && has_custom=true
done
printf 'sentinel=%s custom=%s count=%s\n' "$has_sentinel" "$has_custom" "${#CURRENT_WHITELIST_PATTERNS[@]}"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"sentinel=true"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"custom=true"* ]] || { echo "$output"; return 1; }
}

report_finder_split_state() {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc -s -- "$@" << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/$1"
shift
"$@"
has_metadata=false
has_ds=false
has_custom=false
if [[ ${#WHITELIST_PATTERNS[@]} -gt 0 ]]; then
    for p in "${WHITELIST_PATTERNS[@]}"; do
        [[ "$p" == "$FINDER_METADATA_SENTINEL" ]] && has_metadata=true
        [[ "$p" == "$DS_STORE_SENTINEL" ]] && has_ds=true
        [[ "$p" == "$HOME/.cache/custom-keep/*" ]] && has_custom=true
    done
fi
printf 'metadata=%s ds_store=%s custom=%s\n' "$has_metadata" "$has_ds" "$has_custom"
EOF
}

@test "missing whitelist file defaults both .DS_Store and Finder metadata on" {
    rm -f "$WHITELIST_PATH"
    report_finder_split_state 'lib/core/common.sh' load_mole_whitelist "$HOME"
    [ "$status" -eq 0 ] || { echo "shared: $output"; return 1; }
    [[ "$output" == *"metadata=true"* && "$output" == *"ds_store=true"* ]] || { echo "shared: $output"; return 1; }
    report_finder_split_state 'lib/manage/whitelist.sh' load_whitelist
    [ "$status" -eq 0 ] || { echo "manage: $output"; return 1; }
    [[ "$output" == *"metadata=true"* && "$output" == *"ds_store=true"* ]] || { echo "manage: $output"; return 1; }
}

@test "pre-split whitelist file keeps both .DS_Store and Finder metadata protections" {
    mkdir -p "$(dirname "$WHITELIST_PATH")"
    printf '%s\n' "$HOME/.cache/custom-keep/*" > "$WHITELIST_PATH"
    report_finder_split_state 'lib/core/common.sh' load_mole_whitelist "$HOME"
    [ "$status" -eq 0 ] || { echo "shared: $output"; return 1; }
    [[ "$output" == *"metadata=true"* && "$output" == *"ds_store=true"* && "$output" == *"custom=true"* ]] || { echo "shared: $output"; return 1; }
    report_finder_split_state 'lib/manage/whitelist.sh' load_whitelist
    [ "$status" -eq 0 ] || { echo "manage: $output"; return 1; }
    [[ "$output" == *"metadata=true"* && "$output" == *"ds_store=true"* && "$output" == *"custom=true"* ]] || { echo "manage: $output"; return 1; }
}

@test "post-split whitelist with both sentinels selected keeps both protections" {
    mkdir -p "$(dirname "$WHITELIST_PATH")"
    printf '%s\n' '# mole_whitelist_format=2' 'FINDER_METADATA' 'DS_STORE' "$HOME/.cache/custom-keep/*" > "$WHITELIST_PATH"
    report_finder_split_state 'lib/core/common.sh' load_mole_whitelist "$HOME"
    [ "$status" -eq 0 ] || { echo "shared: $output"; return 1; }
    [[ "$output" == *"metadata=true"* && "$output" == *"ds_store=true"* && "$output" == *"custom=true"* ]] || { echo "shared: $output"; return 1; }
    report_finder_split_state 'lib/manage/whitelist.sh' load_whitelist
    [ "$status" -eq 0 ] || { echo "manage: $output"; return 1; }
    [[ "$output" == *"metadata=true"* && "$output" == *"ds_store=true"* && "$output" == *"custom=true"* ]] || { echo "manage: $output"; return 1; }
}

@test "post-split whitelist with DS_STORE unselected stays off while FINDER_METADATA stays on" {
    mkdir -p "$(dirname "$WHITELIST_PATH")"
    printf '%s\n' '# mole_whitelist_format=2' 'FINDER_METADATA' "$HOME/.cache/custom-keep/*" > "$WHITELIST_PATH"
    report_finder_split_state 'lib/core/common.sh' load_mole_whitelist "$HOME"
    [ "$status" -eq 0 ] || { echo "shared: $output"; return 1; }
    [[ "$output" == *"metadata=true"* && "$output" == *"ds_store=false"* && "$output" == *"custom=true"* ]] || { echo "shared: $output"; return 1; }
    report_finder_split_state 'lib/manage/whitelist.sh' load_whitelist
    [ "$status" -eq 0 ] || { echo "manage: $output"; return 1; }
    [[ "$output" == *"metadata=true"* && "$output" == *"ds_store=false"* && "$output" == *"custom=true"* ]] || { echo "manage: $output"; return 1; }

    # A second load must not revive .DS_Store protection after it was saved off.
    report_finder_split_state 'lib/core/common.sh' load_mole_whitelist "$HOME"
    [ "$status" -eq 0 ] || { echo "reload: $output"; return 1; }
    [[ "$output" == *"ds_store=false"* ]] || { echo "reload: $output"; return 1; }
}

@test "post-split whitelist with FINDER_METADATA unselected stays off without reviving on reload" {
    mkdir -p "$(dirname "$WHITELIST_PATH")"
    printf '%s\n' '# mole_whitelist_format=2' 'DS_STORE' "$HOME/.cache/custom-keep/*" > "$WHITELIST_PATH"
    report_finder_split_state 'lib/core/common.sh' load_mole_whitelist "$HOME"
    [ "$status" -eq 0 ] || { echo "shared: $output"; return 1; }
    [[ "$output" == *"metadata=false"* && "$output" == *"ds_store=true"* && "$output" == *"custom=true"* ]] || { echo "shared: $output"; return 1; }
    report_finder_split_state 'lib/manage/whitelist.sh' load_whitelist
    [ "$status" -eq 0 ] || { echo "manage: $output"; return 1; }
    [[ "$output" == *"metadata=false"* && "$output" == *"ds_store=true"* && "$output" == *"custom=true"* ]] || { echo "manage: $output"; return 1; }
}

@test "load_mole_whitelist accepts the DS_STORE sentinel without requiring an absolute path" {
    mkdir -p "$(dirname "$WHITELIST_PATH")"
    printf '%s\n' '# mole_whitelist_format=2' 'DS_STORE' > "$WHITELIST_PATH"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
load_mole_whitelist "$HOME"
has_ds=false
for p in "${WHITELIST_PATTERNS[@]}"; do
    [[ "$p" == "$DS_STORE_SENTINEL" ]] && has_ds=true
done
printf 'ds_store=%s\n' "$has_ds"
if [[ ${#WHITELIST_WARNINGS[@]} -gt 0 ]]; then
    printf 'warnings=%s\n' "${WHITELIST_WARNINGS[*]}"
fi
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"ds_store=true"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Must be absolute path"* ]] || { echo "$output"; return 1; }
}

@test "whitelist inventory lists Finder metadata and .DS_Store as separate rows" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
get_all_cache_items
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Finder metadata|FINDER_METADATA|system_cache"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *".DS_Store|DS_STORE|system_cache"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Finder metadata, .DS_Store"* ]] || { echo "$output"; return 1; }
}

@test "save_whitelist_patterns writes the format 2 header" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
save_whitelist_patterns "$HOME/.cache/foo"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qxF '# mole_whitelist_format=2' "$WHITELIST_PATH" || { cat "$WHITELIST_PATH"; return 1; }
    grep -qxF "$HOME/.cache/foo" "$WHITELIST_PATH" || return 1
}

@test "ensure_safety_whitelist_patterns is idempotent and preserves custom entries" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
declare -a WHITELIST_PATTERNS=("$HOME/.cache/custom-keep/*" "$HOME/Library/Caches/kitty")
declare -a CURRENT_WHITELIST_PATTERNS=("${WHITELIST_PATTERNS[@]}")
ensure_safety_whitelist_patterns
ensure_safety_whitelist_patterns
sentinel_count=0
custom_count=0
for p in "${WHITELIST_PATTERNS[@]}"; do
    [[ "$p" == "$HOME/Library/Caches/kitty" ]] && sentinel_count=$((sentinel_count + 1))
    [[ "$p" == "$HOME/.cache/custom-keep/*" ]] && custom_count=$((custom_count + 1))
done
# Every safety entry must appear exactly once after two calls, and the total
# is derived from the array rather than pinned, so growing hard safety does
# not turn an idempotency test into a counting test.
duplicated=0
for safety in "${SAFETY_WHITELIST_PATTERNS[@]}"; do
    seen=0
    for p in "${WHITELIST_PATTERNS[@]}"; do
        [[ "$p" == "$safety" ]] && seen=$((seen + 1))
    done
    [[ $seen -eq 1 ]] || duplicated=$((duplicated + 1))
done
expected_total=$((1 + ${#SAFETY_WHITELIST_PATTERNS[@]}))
printf 'sentinel=%s custom=%s duplicated=%s total_matches_expected=%s\n' \
    "$sentinel_count" "$custom_count" "$duplicated" \
    "$([[ ${#WHITELIST_PATTERNS[@]} -eq $expected_total ]] && echo yes || echo no)"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"sentinel=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"custom=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"duplicated=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"total_matches_expected=yes"* ]] || { echo "$output"; return 1; }
}

@test "legacy optimize whitelist with only removed task ids migrates safely on Bash 3.2" {
    local legacy_path="$HOME/.config/mole/whitelist_checks"
    local optimize_path="$HOME/.config/mole/whitelist_optimize"
    mkdir -p "$(dirname "$legacy_path")"
    printf 'dock_refresh\nmemory_pressure_relief\n' > "$legacy_path"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
load_whitelist optimize
[[ ${#CURRENT_WHITELIST_PATTERNS[@]} -eq 0 ]] || exit 1
printf 'survived\n'
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"survived"* ]] || return 1
    [[ -f "$optimize_path" ]] || return 1
    run grep -qFx 'dock_refresh' "$optimize_path"
    [ "$status" -eq 1 ]
}

@test "whitelist inventory exposes LM Studio app cache" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
get_all_cache_items
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"LM Studio app cache|\$HOME/Library/Caches/com.lmstudio.lmstudio/*|ai_ml_cache"* ]] || return 1
    [[ "$output" != *".cache/lm-studio"* ]]
}

@test "whitelist inventory exposes Codex staging and Tart caches" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
get_all_cache_items
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Codex Desktop update staging|\$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation|ai_ml_cache"* ]] || return 1
    [[ "$output" == *"Tart OCI/IPSW cache|\$HOME/.tart/cache|container_cache"* ]] || return 1
}

@test "whitelist inventory offers no protection for paths Mole never deletes" {
    # Every inventory row is a protection the user can switch on. Offering one
    # for a path no cleanup path touches invites the reader to conclude Mole
    # would otherwise delete it. registry/src is kept by clean_dev_rust, so it
    # must not reappear here.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
get_all_cache_items
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Rust Cargo registry cache|\$HOME/.cargo/registry/cache/*|compiler_cache"* ]] || return 1
    [[ "$output" != *"registry/src"* ]] || return 1
    [[ "$output" != *"Cargo git"* ]] || return 1
    [[ "$output" != *"Deno cache"* ]] || return 1
    [[ "$output" != *"SBT Scala"* ]] || return 1
    [[ "$output" != *"Ivy dependency"* ]] || return 1
    [[ "$output" != *"PyTorch model"* ]] || return 1
    [[ "$output" != *"TensorFlow model"* ]] || return 1
    [[ "$output" != *"HuggingFace models"* ]] || return 1
    [[ "$output" != *"Weights & Biases"* ]]
}

@test "whitelist inventory follows relocated Go cache roots" {
    local build_root="$HOME/custom-go-build"
    local module_root="$HOME/custom-go-mod"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        BUILD_ROOT="$build_root" MODULE_ROOT="$module_root" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
mole_go_cache_root() {
    if [[ "$1" == "GOCACHE" ]]; then
        printf '%s\n' "$BUILD_ROOT"
    else
        printf '%s\n' "$MODULE_ROOT"
    fi
}
get_all_cache_items
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Go build cache|$build_root/*|compiler_cache"* ]] || return 1
    [[ "$output" == *"Go module cache|$module_root/*|compiler_cache"* ]] || return 1
    [[ "$output" != *"\$HOME/go/pkg/mod"* ]]
}

@test "whitelist inventory lists the Bun cache clean_bun_cache removes" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
get_all_cache_items
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Bun package cache|\$HOME/.bun/install/cache/*|package_manager"* ]]
}

@test "a whitelisted Bun cache entry protects the cache root bun pm cache rm would clear" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
WHITELIST_PATTERNS=("$HOME/.bun/install/cache/*")
is_path_whitelisted "$HOME/.bun/install/cache"
is_path_whitelisted "$HOME/.bun/install/cache/some-package@1.0.0"
EOF

    [ "$status" -eq 0 ]
}

@test "whitelist inventory exposes guarded PyInstaller and Clang caches" {
    local darwin_cache="$HOME/darwin-cache"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DARWIN_CACHE="$darwin_cache" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
mole_darwin_user_cache_root() { printf '%s\n' "$DARWIN_CACHE"; }
get_all_cache_items
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"PyInstaller binary cache|\$HOME/Library/Application Support/pyinstaller/bincache*|compiler_cache"* ]] || return 1
    [[ "$output" == *"Clang module cache|$darwin_cache/clang/*|compiler_cache"* ]]
}

@test "whitelist inventory resolves the GitHub CLI cache location" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
get_all_cache_items
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"GitHub CLI cache|$HOME/.cache/gh|network_tools"* ]] || return 1

    local xdg_cache="$HOME/custom-cache"
    run env HOME="$HOME" XDG_CACHE_HOME="$xdg_cache" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
get_all_cache_items
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"GitHub CLI cache|$xdg_cache/gh|network_tools"* ]] || return 1
    [[ "$output" != *"GitHub CLI cache|$HOME/.cache/gh|network_tools"* ]] || return 1
}

@test "saved custom XDG GitHub CLI cache whitelist blocks the owner command" {
    local xdg_cache="$HOME/custom-cache"
    local trace="$HOME/gh-xdg-manager.trace"
    mkdir -p "$xdg_cache/gh" "$HOME/bin"
    cat > "$HOME/bin/gh" <<'SCRIPT'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_TRACE"
exit 0
SCRIPT
    chmod +x "$HOME/bin/gh"

    run env HOME="$HOME" XDG_CACHE_HOME="$xdg_cache" PATH="$HOME/bin:/usr/bin:/bin" \
        PROJECT_ROOT="$PROJECT_ROOT" GH_TRACE="$trace" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
github_cache_pattern=""
while IFS='|' read -r name pattern _; do
    if [[ "$name" == "GitHub CLI cache" ]]; then
        github_cache_pattern="$pattern"
        break
    fi
done < <(get_all_cache_items)
[[ "$github_cache_pattern" == "$XDG_CACHE_HOME/gh" ]] || exit 1
save_whitelist_patterns "$github_cache_pattern"
load_mole_whitelist "$HOME"

source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
clean_github_cli_cache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"GitHub CLI cache · skipped (whitelist)"* ]] || return 1
    [ ! -e "$trace" ] || return 1
}

@test "whitelist inventory exposes Chrome AI model stores" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
get_all_cache_items
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Chrome on-device AI models|\$HOME/Library/Application Support/Google/Chrome/OptGuideOnDevice*/*|ai_ml_cache"* ]] || return 1
    [[ "$output" == *"Chrome optimization guide models|\$HOME/Library/Application Support/Google/Chrome/optimization_guide_model_store/*|ai_ml_cache"* ]] || return 1
    [[ "$output" == *"Chrome browser cache|\$HOME/Library/Caches/Google/Chrome/*|browser_cache"* ]] || return 1
}

@test "whitelist inventory omits media that clean always preserves" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
get_all_cache_items
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"Final Cut Pro proxy media"* ]] || return 1
}

@test "mo clean --whitelist persists selections" {
    whitelist_file="$HOME/.config/mole/whitelist"
    mkdir -p "$(dirname "$whitelist_file")"

    run /bin/bash --noprofile --norc -c "cd '$PROJECT_ROOT'; printf \$'\\n' | HOME='$HOME' ./mo clean --whitelist"
    [ "$status" -eq 0 ]
    first_pattern=$(grep -v '^[[:space:]]*#' "$whitelist_file" | grep -v '^[[:space:]]*$' | head -n 1)
    [ -n "$first_pattern" ]

    run /bin/bash --noprofile --norc -c "cd '$PROJECT_ROOT'; printf \$' \\n' | HOME='$HOME' ./mo clean --whitelist"
    [ "$status" -eq 0 ]
    run grep -Fxq "$first_pattern" "$whitelist_file"
    [ "$status" -eq 1 ]

    run /bin/bash --noprofile --norc -c "cd '$PROJECT_ROOT'; printf \$'\\n' | HOME='$HOME' ./mo clean --whitelist"
    [ "$status" -eq 0 ]
    run grep -Fxq "$first_pattern" "$whitelist_file"
    [ "$status" -eq 1 ]
}

@test "a saved renv line stays protected after the whitelist menu saves" {
    # The renv cache is hard safety now and has no menu row. Files saved
    # before that still carry its old default line, spelled with ~ or $HOME.
    # Saving through the menu must keep unrelated custom rules, and the renv
    # cache must stay protected whether or not the old line survives.
    local variant test_home whitelist_file
    for variant in tilde absolute; do
        test_home="$HOME/renv-menu-$variant"
        whitelist_file="$test_home/.config/mole/whitelist"
        mkdir -p "$(dirname "$whitelist_file")"
        if [[ "$variant" == "tilde" ]]; then
            # shellcheck disable=SC2088 # Exercise a saved literal tilde pattern.
            printf '%s\n' '~/Library/Caches/org.R-project.R/R/renv/*' > "$whitelist_file"
        else
            printf '%s\n' "$test_home/Library/Caches/org.R-project.R/R/renv/*" > "$whitelist_file"
        fi
        printf '%s\n' "$test_home/.cache/custom-keep/*" >> "$whitelist_file"

        run /bin/bash --noprofile --norc -c "cd '$PROJECT_ROOT'; printf \$'\\n' | HOME='$test_home' ./mo clean --whitelist"
        [ "$status" -eq 0 ] || { echo "$variant: $output"; return 1; }
        grep -Fxq "$test_home/.cache/custom-keep/*" "$whitelist_file" || {
            echo "$variant: custom rule lost"
            cat "$whitelist_file"
            return 1
        }

        run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
# Capture first: under pipefail an early `grep -q` exit fails the pipe.
menu_items=$(get_all_cache_items)
if grep -q "R renv" <<< "$menu_items"; then
    echo "MENU_ROW_PRESENT"
fi
load_mole_whitelist "$HOME"
for probe in \
    "$HOME/Library/Caches/org.R-project.R" \
    "$HOME/Library/Caches/org.R-project.R/R/renv/cache/v5/pkg" \
    "$HOME/.cache/custom-keep/x"; do
    if is_path_whitelisted "$probe"; then
        printf 'PROTECTED=%s\n' "${probe#"$HOME"/}"
    else
        printf 'EXPOSED=%s\n' "${probe#"$HOME"/}"
    fi
done
EOF
        [ "$status" -eq 0 ] || { echo "$variant: $output"; return 1; }
        [[ "$output" != *"MENU_ROW_PRESENT"* ]] || { echo "$variant: $output"; return 1; }
        [[ "$output" != *"EXPOSED="* ]] || { echo "$variant: $output"; return 1; }
    done
}

@test "mo clean --whitelist cancel preserves existing file (#807)" {
    whitelist_file="$HOME/.config/mole/whitelist"
    mkdir -p "$(dirname "$whitelist_file")"

    run /bin/bash --noprofile --norc -c "cd '$PROJECT_ROOT'; printf \$'\\n' | HOME='$HOME' ./mo clean --whitelist"
    [ "$status" -eq 0 ]
    [[ -f "$whitelist_file" ]] || return 1
    before_hash=$(shasum "$whitelist_file" | awk '{print $1}')

    run /bin/bash --noprofile --norc -c "cd '$PROJECT_ROOT'; printf 'q' | HOME='$HOME' ./mo clean --whitelist"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Cancelled"* ]] || return 1
    after_hash=$(shasum "$whitelist_file" | awk '{print $1}')
    [ "$before_hash" = "$after_hash" ]
}

@test "whitelist validation accepts special and non-ASCII characters (#749)" {
    # Verify the [[:cntrl:]] guard accepts valid macOS path chars and rejects control chars.
    run /bin/bash --noprofile --norc -c "
        accept() { [[ ! \"\$1\" =~ [[:cntrl:]] ]] && echo ACCEPT || echo REJECT; }
        accept '/Users/me/Library/Application Support/Foo & Bar'
        accept '/Users/me/Library/Caches/com.example+beta'
        accept '/Users/me/Library/Caches/com.example(Preview)'
        accept '/Users/me/Library/Caches/บริษัท'
        accept '/Users/me/Library/Caches/app,[test]'
        [[ \$'line\nbreak' =~ [[:cntrl:]] ]] && echo REJECT_NEWLINE || echo FAIL
        [[ \$'tab\there' =~ [[:cntrl:]] ]] && echo REJECT_TAB || echo FAIL
    "
    [ "$status" -eq 0 ]
    [[ "$output" == *"ACCEPT"* ]] || return 1
    [[ "$output" != *"REJECT /Users"* ]] || return 1
    [[ "$output" == *"REJECT_NEWLINE"* ]] || return 1
    [[ "$output" == *"REJECT_TAB"* ]]
}

@test "is_path_whitelisted protects parent directories of whitelisted nested paths" {
    local status
    if HOME="$HOME" /bin/bash --noprofile --norc -c "
        source '$PROJECT_ROOT/lib/core/base.sh'
        source '$PROJECT_ROOT/lib/core/app_protection.sh'
        WHITELIST_PATTERNS=(\"\$HOME/Library/Caches/org.R-project.R/R/renv\")
        is_path_whitelisted \"\$HOME/Library/Caches/org.R-project.R\"
    "; then
        status=0
    else
        status=$?
    fi
    [ "$status" -eq 0 ]
}

@test "default whitelist protects tealdeer and Kitty cache paths" {
    local status
    if HOME="$HOME" /bin/bash --noprofile --norc -c "
        source '$PROJECT_ROOT/lib/manage/whitelist.sh'
        rm -f \"\$HOME/.config/mole/whitelist\"
        load_whitelist
        is_path_whitelisted \"\$HOME/Library/Caches/tealdeer\" &&
            is_path_whitelisted \"\$HOME/Library/Caches/tlrc\" &&
            is_path_whitelisted \"\$HOME/Library/Caches/kitty\" &&
            is_path_whitelisted \"\$HOME/Library/Caches/kitty/graphics-cache\"
    "; then
        status=0
    else
        status=$?
    fi
    [ "$status" -eq 0 ]
}

@test "tlrc tldr pages cache appears in whitelist inventory and skips user cache sweep (#2280)" {
    local test_home="$HOME/tlrc-default-protection"
    rm -rf "$test_home"
    mkdir -p "$test_home/Library/Caches/tlrc/pages.en" "$test_home/Library/Caches/disposable-cache"
    touch "$test_home/Library/Caches/tlrc/pages.en/git.md" "$test_home/Library/Caches/disposable-cache/item.tmp"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_DRY_RUN=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
load_whitelist
all_items=$(get_all_cache_items)
# shellcheck disable=SC2016  # Literal $HOME spelling, as the inventory prints it.
grep -Fqx 'tlrc tldr pages cache|$HOME/Library/Caches/tlrc|package_manager' <<< "$all_items"
is_path_whitelisted "$HOME/Library/Caches/tlrc"
is_path_whitelisted "$HOME/Library/Caches/tlrc/pages.en"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
safe_clean() {
    local label="${!#}" arg
    for ((i = 1; i < $#; i++)); do
        arg="${!i}"
        if ! is_path_whitelisted "$arg"; then
            printf 'CLEAN|%s|%s\n' "$label" "$arg"
        fi
    done
}
safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${!#}"
    local -a targets=("${@:1:$#-1}") kept=()
    local target
    for target in "${targets[@]}"; do
        if "$guard" "$target"; then
            kept+=("$target")
        fi
    done
    [[ ${#kept[@]} -eq 0 ]] && return 0
    safe_clean "${kept[@]}" "$label"
}
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"CLEAN|User app cache|$test_home/Library/Caches/disposable-cache"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Library/Caches/tlrc"* ]]
}

# Regression for #724: when a caller concats a glob expansion that ends
# in `/` with a sub-path that starts with `/`, the result contains `//`.
# Without slash collapsing, the comparison with a single-slash whitelist
# entry always fails and Chrome MV3 service workers get wiped.
@test "is_path_whitelisted matches entries against paths containing double slashes (#724)" {
    local status
    if HOME="$HOME" /bin/bash --noprofile --norc -c "
        source '$PROJECT_ROOT/lib/core/base.sh'
        source '$PROJECT_ROOT/lib/core/app_protection.sh'
        WHITELIST_PATTERNS=(\"\$HOME/Library/Application Support/Google/Chrome/Default/Service Worker/CacheStorage\")
        is_path_whitelisted \"\$HOME/Library/Application Support/Google/Chrome/Default//Service Worker/CacheStorage\"
    "; then
        status=0
    else
        status=$?
    fi
    [ "$status" -eq 0 ]
}

# safe_find_delete must consult the user whitelist on every match. Per-caller
# gates were missed in past releases (#710, #724, #738, #744); enforcing it
# inside the iterator makes whitelist protection structural rather than
# case-by-case. Regression for #757.
@test "safe_find_delete respects user whitelist for matched paths (#757)" {
    local target_dir="$HOME/safe_find_delete_target"
    local protected_file="$target_dir/protected.mat"
    local removable_file="$target_dir/removable.mat"
    mkdir -p "$target_dir"
    : > "$protected_file"
    : > "$removable_file"
    touch -t 202001010000 "$protected_file" "$removable_file"

    HOME="$HOME" /bin/bash --noprofile --norc -c "
        set -euo pipefail
        source '$PROJECT_ROOT/lib/core/base.sh'
        source '$PROJECT_ROOT/lib/core/app_protection.sh'
        source '$PROJECT_ROOT/lib/core/file_ops.sh'
        WHITELIST_PATTERNS=(\"$target_dir/protected.mat\")
        safe_find_delete \"$target_dir\" '*' 1 f
    " > /dev/null

    [[ -f "$protected_file" ]] || {
        printf 'protected file was unexpectedly removed\n' >&2
        return 1
    }
    [[ ! -f "$removable_file" ]] || {
        printf 'removable file was unexpectedly kept\n' >&2
        return 1
    }
}

@test "safe_find_delete respects user whitelist glob patterns (#757)" {
    local target_dir="$HOME/idleassetsd_target"
    local protected_file="$target_dir/Customer/cbbim-w-prod.mat"
    local removable_file="$target_dir/other/extra.dat"
    mkdir -p "$target_dir/Customer" "$target_dir/other"
    : > "$protected_file"
    : > "$removable_file"
    touch -t 202001010000 "$protected_file" "$removable_file"

    HOME="$HOME" /bin/bash --noprofile --norc -c "
        set -euo pipefail
        source '$PROJECT_ROOT/lib/core/base.sh'
        source '$PROJECT_ROOT/lib/core/app_protection.sh'
        source '$PROJECT_ROOT/lib/core/file_ops.sh'
        WHITELIST_PATTERNS=(\"$target_dir/Customer/*\")
        safe_find_delete \"$target_dir\" '*' 1 f
    " > /dev/null

    [[ -f "$protected_file" ]] || {
        printf 'glob-whitelisted file was unexpectedly removed\n' >&2
        return 1
    }
    [[ ! -f "$removable_file" ]] || {
        printf 'non-whitelisted file was unexpectedly kept\n' >&2
        return 1
    }
}

@test "is_path_whitelisted reads /tmp, /var and /etc as their /private targets" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
kept() {
    WHITELIST_PATTERNS=("$1")
    is_path_whitelisted "$2" || { echo "not kept: rule $1 target $2"; exit 1; }
}
cleaned() {
    WHITELIST_PATTERNS=("$1")
    ! is_path_whitelisted "$2" || { echo "kept: rule $1 target $2"; exit 1; }
}
kept /var/log/keep /private/var/log/keep/a.log
kept /var/log/keep /private/var/log
kept '/var/log/*.log' /private/var/log/app.log
kept '/var/folders/**/keep' /private/var/folders/zz/x/keep
kept '/var/log/ke[e]p' /private/var/log/keep
kept '/Var/log/ke[e]p' /private/var/log/keep
kept /VAR/log/keep /private/var/log/keep
kept /tmp /private/tmp/a
kept /tmp/keep/ /private/tmp/keep
kept /private/tmp/keep /tmp/keep/a
kept /private/tmp/keep /private/tmp/keep/a
kept /etc/keep /private/etc/keep
kept /private /var/log/x
kept '/private/*' /var/log/x
kept '/private/**/keep' /var/log/keep
kept '/private/v*/log/keep' /var/log/keep
kept '/v*/log/keep' /private/var/log/keep
kept '/[v]ar/log/keep' /private/var/log/keep
kept /var/log/keep /Private/VAR/log/keep
cleaned /tmp/keep /private/tmp/keep-other
cleaned /tmpfoo /private/tmpfoo
cleaned /variant/keep /private/variant/keep
cleaned /private/other/keep /other/keep
cleaned '/var/log/*.log' /private/var/log/app.txt
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "load_mole_whitelist keeps a /var/db entry that clean could otherwise remove" {
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' '/var/db/powerlog/keep' '/etc/hosts' > "$HOME/.config/mole/whitelist"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
load_mole_whitelist "$HOME"
is_path_whitelisted /private/var/db/powerlog/keep/a || { echo "not kept"; exit 1; }
! is_path_whitelisted /private/var/db/powerlog/other || { echo "kept too much"; exit 1; }
printf '%s\n' "${WHITELIST_WARNINGS[@]}"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "Protected system path: /etc/hosts" ]
}

@test "safe_find_delete keeps a file whitelisted through a /private alias" {
    # mktemp paths under /var/folders resolve to /private/var/folders.
    local real
    real="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/mole-alias.XXXXXX")" && pwd -P)"
    [[ "$real" == /private/* ]] || skip "temporary folder is not behind /private"
    touch -t 202001010000 "$real/keep.log" "$real/old.log"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" REAL="$real" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
WHITELIST_PATTERNS=("${REAL#/private}/keep.log")
safe_find_delete "$REAL" "*.log" 1 f
EOF
    local kept=0 gone=0
    [[ -f "$real/keep.log" ]] && kept=1
    [[ ! -e "$real/old.log" ]] && gone=1
    rm -rf "$real"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$kept" -eq 1 ] || return 1
    [ "$gone" -eq 1 ]
}

@test "is_path_whitelisted collapses slashes in whitelist entries too (#724)" {
    local status
    if HOME="$HOME" /bin/bash --noprofile --norc -c "
        source '$PROJECT_ROOT/lib/core/base.sh'
        source '$PROJECT_ROOT/lib/core/app_protection.sh'
        WHITELIST_PATTERNS=(\"\$HOME//Library//Caches//chrome-sw\")
        is_path_whitelisted \"\$HOME/Library/Caches/chrome-sw\"
    "; then
        status=0
    else
        status=$?
    fi
    [ "$status" -eq 0 ]
}

# Drive the real clean whitelist menu with a stubbed selector. The stub returns
# the preselected rows, minus the Gradle build cache row when GRADLE_ACTION is
# "uncheck". Prints the preselected state, then the real cleanup-side verdict.
run_gradle_menu() {
    local action="$1"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" GRADLE_ACTION="$action" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
paginated_multi_select() {
    shift
    local -a opts=("$@")
    local -a keep=()
    local idx
    local -a pre=()
    IFS=',' read -ra pre <<< "${MOLE_PRESELECTED_INDICES:-}"
    for idx in "${pre[@]}"; do
        if [[ "${opts[$idx]}" == "Gradle build cache"* ]]; then
            echo "GRADLE_PRESELECTED" >&2
            [[ "$GRADLE_ACTION" == "uncheck" ]] && continue
        fi
        keep+=("$idx")
    done
    local IFS=','
    MOLE_SELECTION_RESULT="${keep[*]:-}"
    return 0
}
manage_whitelist clean > /dev/null
echo "MENU_DONE"
load_mole_whitelist "$HOME"
probe="$HOME/.gradle/caches/build-cache-1/0123456789abcdef0123456789abcdef"
if is_path_whitelisted "$probe"; then
    printf 'PROTECTED=%s\n' "${probe#"$HOME"/}"
else
    printf 'EXPOSED=%s\n' "${probe#"$HOME"/}"
fi
EOF
}

@test "Gradle menu row spelling matches the default protection (#458)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
row=$(get_all_cache_items | grep '^Gradle build cache')
pattern="${row#*|}"
pattern="${pattern%%|*}"
pattern="${pattern/\$HOME/$HOME}"
echo "ROW=$pattern"
for default in "${DEFAULT_WHITELIST_PATTERNS[@]}"; do
    [[ "$default" == "$pattern" ]] && echo "MATCHES_DEFAULT"
done
exit 0
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"ROW=$HOME/.gradle/caches/*"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"MATCHES_DEFAULT"* ]] || { echo "$output"; return 1; }
}

@test "Gradle row starts checked and unchecking it exposes the build cache (#458)" {
    rm -f "$WHITELIST_PATH"
    run_gradle_menu uncheck
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"MENU_DONE"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"GRADLE_PRESELECTED"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"EXPOSED=.gradle/caches/build-cache-1/0123456789abcdef0123456789abcdef"* ]] || { echo "$output"; return 1; }
    [[ -f "$WHITELIST_PATH" ]] || return 1
    ! grep -q '\.gradle/caches' "$WHITELIST_PATH" || { cat "$WHITELIST_PATH"; return 1; }

    rm -f "$WHITELIST_PATH"
    run_gradle_menu keep
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"GRADLE_PRESELECTED"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"PROTECTED=.gradle/caches/build-cache-1/0123456789abcdef0123456789abcdef"* ]] || { echo "$output"; return 1; }
}

@test "a caches/* line kept as custom by an older menu shows checked and unchecking removes it" {
    # Before the row matched the default, saving the menu wrote the unmatched
    # default back as an absolute custom line that no row could clear.
    mkdir -p "$(dirname "$WHITELIST_PATH")"
    printf '%s\n' "$HOME/.gradle/caches/*" > "$WHITELIST_PATH"
    run_gradle_menu uncheck
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"MENU_DONE"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"GRADLE_PRESELECTED"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"EXPOSED=.gradle/caches/build-cache-1/0123456789abcdef0123456789abcdef"* ]] || { echo "$output"; return 1; }
    ! grep -q '\.gradle/caches' "$WHITELIST_PATH" || { cat "$WHITELIST_PATH"; return 1; }
}

@test "legacy build-cache-*/* line shows checked, and unchecking removes both spellings" {
    mkdir -p "$(dirname "$WHITELIST_PATH")"
    # shellcheck disable=SC2088 # Exercise a saved literal tilde pattern.
    printf '%s\n' '~/.gradle/caches/build-cache-*/*' > "$WHITELIST_PATH"
    run_gradle_menu uncheck
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"MENU_DONE"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"GRADLE_PRESELECTED"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"EXPOSED=.gradle/caches/build-cache-1/0123456789abcdef0123456789abcdef"* ]] || { echo "$output"; return 1; }
    ! grep -q 'build-cache-\*' "$WHITELIST_PATH" || { cat "$WHITELIST_PATH"; return 1; }
    ! grep -q '\.gradle/caches' "$WHITELIST_PATH" || { cat "$WHITELIST_PATH"; return 1; }

    # A file saved with the row checked after #845 holds both lines: the row
    # and the default the menu kept as custom. Unchecking must clear both.
    # shellcheck disable=SC2088 # Exercise a saved literal tilde pattern.
    printf '%s\n' '~/.gradle/caches/build-cache-*/*' "$HOME/.gradle/caches/*" > "$WHITELIST_PATH"
    run_gradle_menu uncheck
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"GRADLE_PRESELECTED"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"EXPOSED=.gradle/caches/build-cache-1/0123456789abcdef0123456789abcdef"* ]] || { echo "$output"; return 1; }
    ! grep -q '\.gradle/caches' "$WHITELIST_PATH" || { cat "$WHITELIST_PATH"; return 1; }

    # shellcheck disable=SC2088 # Exercise a saved literal tilde pattern.
    printf '%s\n' '~/.gradle/caches/build-cache-*/*' > "$WHITELIST_PATH"
    run_gradle_menu keep
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"GRADLE_PRESELECTED"* ]] || { echo "$output"; return 1; }
    # shellcheck disable=SC2088 # Exercise a saved literal tilde pattern.
    grep -Fxq '~/.gradle/caches/*' "$WHITELIST_PATH" || { cat "$WHITELIST_PATH"; return 1; }
    [[ "$output" == *"PROTECTED=.gradle/caches/build-cache-1/0123456789abcdef0123456789abcdef"* ]] || { echo "$output"; return 1; }
}

@test "Xcode device support whitelist covers all platforms and migrates legacy iOS pattern" {
    local test_home="$HOME/rows-xcode-devicesupport"
    local whitelist_file="$test_home/.config/mole/whitelist"
    rm -rf "$test_home"
    mkdir -p "$(dirname "$whitelist_file")"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
get_all_cache_items
EOF

    [ "$status" -eq 0 ] || return 1
    # shellcheck disable=SC2016  # Literal $HOME in inventory row
    [[ "$output" == *"Xcode device support symbols|\$HOME/Library/Developer/Xcode/* DeviceSupport/*/Symbols/System/Library/Caches/*|ide_cache"* ]] || return 1
    [[ "$output" != *"Xcode iOS device support symbols"* ]] || return 1

    # Write legacy iOS-only pattern and verify migration on load
    # shellcheck disable=SC2088  # Exercise a saved literal tilde pattern.
    printf '%s\n' '~/Library/Developer/Xcode/iOS DeviceSupport/*/Symbols/System/Library/Caches/*' > "$whitelist_file"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
load_whitelist clean
save_whitelist_patterns clean "${CURRENT_WHITELIST_PATTERNS[@]}"
load_mole_whitelist "$HOME"

platforms=("iOS" "macOS" "watchOS" "tvOS" "visionOS" "xrOS")
for platform in "${platforms[@]}"; do
    probe="$HOME/Library/Developer/Xcode/${platform} DeviceSupport/17.0/Symbols/System/Library/Caches/cache_file"
    if is_path_whitelisted "$probe"; then
        printf 'PROTECTED=%s\n' "$platform"
    else
        printf 'EXPOSED=%s\n' "$platform"
    fi
done
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PROTECTED=iOS"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"PROTECTED=macOS"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"PROTECTED=watchOS"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"PROTECTED=tvOS"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"PROTECTED=visionOS"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"PROTECTED=xrOS"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"EXPOSED="* ]] || return 1
}

# Each of these rows once named a path its cleaner never deletes, so ticking
# the row protected nothing while the menu promised it did (same class as
# #1699). Drive the real cleaners over a fixture HOME seeded at the paths they
# actually offer, save exactly one row the way the menu does, and require the
# cleaner-side verdict to be PROTECTED for every target of that cleaner. The
# unprotected control run proves each cleaner still reaches its seeded path,
# so a cleaner that moves its delete path turns this red instead of vacuous.
@test "package-manager whitelist rows protect the paths their cleaners delete" {
    local test_home="$HOME/rows-delete-paths"
    rm -rf "$test_home"
    mkdir -p "$test_home/Library/Caches/pip/http" \
        "$test_home/.yarn/berry/cache" "$test_home/Library/Caches/Yarn/v6" \
        "$test_home/.gem/specs" "$test_home/.gem/ruby/3.2.0/cache" \
        "$test_home/.local/share/containers/storage/tmp"
    touch "$test_home/Library/Caches/pip/http/a" \
        "$test_home/.yarn/berry/cache/a.zip" "$test_home/Library/Caches/Yarn/v6/a" \
        "$test_home/.gem/specs/a" "$test_home/.gem/ruby/3.2.0/cache/a.gem" \
        "$test_home/.local/share/containers/storage/tmp/a"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

# The cleaners' own description is the last safe_clean argument; every target
# before it is what the real glob expansion found under the fixture HOME.
record() {
    local verdict=EXPOSED
    if is_path_whitelisted "$2"; then
        verdict=PROTECTED
    fi
    printf '%s|%s|%s\n' "$verdict" "$1" "${2#"$HOME"/}"
}
safe_clean() {
    local description="${!#}" index
    for ((index = 1; index < $#; index++)); do
        record "$description" "${!index}"
    done
}
clean_tool_cache() { record "$1" "$2"; }
run_with_timeout() { shift; "$@"; }
pip3() {
    if [[ "$1" == "cache" ]]; then
        echo "$HOME/Library/Caches/pip"
    fi
    return 0
}
npm() { return 0; }
bun() { return 1; }
note_activity() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_uv_cache() { :; }
clean_pyinstaller_bincache() { :; }
clean_conda_metadata_caches() { :; }
clean_pnpm_stores() { :; }
clean_corepack_cache() { :; }
clean_github_cli_cache() { :; }

run_cleaners() {
    clean_dev_python
    clean_dev_npm
    clean_dev_ruby
    clean_dev_cloud
}
# Capture the inventory first: under pipefail an early awk exit would fail the
# pipe with SIGPIPE. The Go, gh and Clang rows resolve through tools on the
# host, which this test does not need.
mole_go_cache_root() { return 1; }
mole_github_cli_cache_root() { return 1; }
mole_darwin_user_cache_root() { return 1; }
inventory=$(get_all_cache_items)
pattern_for_row() {
    awk -F'|' -v name="$1" '$1 == name { print $2 }' <<< "$inventory"
}

rows=(
    "pip Python package cache|pip cache"
    "Yarn v1 package cache|Yarn v1 cache"
    "RubyGems package cache|gem package cache"
    "RubyGems spec cache|gem spec cache"
    "Podman container storage temp|Container storage temp"
)

WHITELIST_PATTERNS=()
control=$(run_cleaners)
failures=0
for entry in "${rows[@]}"; do
    row="${entry%%|*}"
    description="${entry#*|}"
    if ! grep -q "^EXPOSED|$description|" <<< "$control"; then
        echo "NO_LIVE_TARGET|$description"
        failures=$((failures + 1))
        continue
    fi
    row_pattern=$(pattern_for_row "$row")
    if [[ -z "$row_pattern" ]]; then
        echo "NO_ROW|$row"
        failures=$((failures + 1))
        continue
    fi
    row_pattern="${row_pattern/\$HOME/$HOME}"
    # The menu saves the portable ~ spelling. save_whitelist_patterns reuses
    # the name "pattern" without declaring it local, so keep this one apart.
    save_whitelist_patterns clean "${row_pattern/#$HOME/~}"
    load_mole_whitelist "$HOME"
    protected=$(run_cleaners)
    if ! grep -q "^PROTECTED|$description|" <<< "$protected" ||
        grep -q "^EXPOSED|$description|" <<< "$protected"; then
        echo "NOT_PROTECTED|$row|$description|$row_pattern"
        failures=$((failures + 1))
        continue
    fi
    echo "OK|$row|$description"
done
[[ "$failures" -eq 0 ]] || exit 1
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$(grep -c '^OK|' <<< "$output")" == "5" ]] || { echo "$output"; return 1; }
}

# Rows whose path no cleanup consults must not come back: they invite the
# reader to conclude Mole would otherwise delete that cache. JetBrains data and
# Next.js are not on this list because they still change a run (see the
# Toolbox test below; Next.js is scanned when ~ is listed in purge_paths).
@test "whitelist inventory has no row for a path no cleanup consults" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
get_all_cache_items
EOF

    [ "$status" -eq 0 ] || return 1
    local dead
    # shellcheck disable=SC2016  # Literal $HOME spellings, as the inventory prints them.
    for dead in \
        '$HOME/.cache/pip/' '$HOME/.cache/yarn/' '$HOME/.yarn/cache/' '$HOME/.yarn/berry/cache/' '$HOME/.gem/cache/' \
        '$HOME/.local/share/containers/cache/' \
        '$HOME/.rustup/toolchains/' '$HOME/.ccache/' '$HOME/.cache/sccache/' \
        '$HOME/.cache/flutter/' '$HOME/.cache/selenium/' '$HOME/.ollama/'; do
        [[ "$output" != *"|$dead"* ]] || { echo "dead row: $dead"; return 1; }
    done
    # Positive control: the live spellings are present, so the loop above ran
    # against a real inventory rather than an empty one.
    # shellcheck disable=SC2016  # Literal $HOME spelling, as the inventory prints it.
    [[ "$output" == *'|$HOME/Library/Caches/pip/*|'* ]] || return 1
    # shellcheck disable=SC2016  # Literal $HOME spelling, as the inventory prints it.
    [[ "$output" == *'|$HOME/Library/Caches/Yarn/*|'* ]] || return 1
}

# The Toolbox cleaner only strips whitelist patterns that start at its own apps
# root, so the broader "JetBrains IDEs data" row still hides old IDE versions.
# While that holds the row changes a run and stays in the inventory. If the
# cleaner is changed to bypass broader JetBrains patterns, this row becomes
# dead: drop it and this test together.
@test "JetBrains data row hides old Toolbox IDE versions from cleanup" {
    local test_home="$HOME/rows-jetbrains"
    local channel="$test_home/Library/Application Support/JetBrains/Toolbox/apps/IDEA/ch-0"
    rm -rf "$test_home"
    mkdir -p "$channel/241.1" "$channel/241.2" "$channel/241.3"
    ln -s 241.3 "$channel/current"
    touch -t 202401010000 "$channel/241.1"
    touch -t 202402010000 "$channel/241.2"
    touch -t 202403010000 "$channel/241.3"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
safe_clean() {
    if is_path_whitelisted "$1"; then
        echo "PROTECTED|${1#"$HOME"/}"
    else
        echo "EXPOSED|${1#"$HOME"/}"
    fi
}
MOLE_JETBRAINS_TOOLBOX_KEEP=1

WHITELIST_PATTERNS=()
control=$(clean_dev_jetbrains_toolbox)
grep -q '^EXPOSED|.*/ch-0/241.1$' <<< "$control" || { echo "NO_CONTROL_TARGET"; exit 1; }

inventory=$(get_all_cache_items)
pattern=$(awk -F'|' '$1 ~ /^JetBrains IDEs data/ { print $2 }' <<< "$inventory")
[[ -n "$pattern" ]] || { echo "NO_ROW"; exit 1; }
pattern="${pattern/\$HOME/$HOME}"
save_whitelist_patterns clean "${pattern/#$HOME/~}"
load_mole_whitelist "$HOME"
clean_dev_jetbrains_toolbox
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PROTECTED|Library/Application Support/JetBrains/Toolbox/apps/IDEA/ch-0/241.1"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"EXPOSED|"* ]]
}

# Lines saved by an older menu for rows that were respelled or dropped are not
# rows any more, so the menu keeps them as custom patterns. They must survive
# a save and keep protecting what they always matched, and the default
# Ollama protection must keep applying with its row gone.
@test "saved lines for dropped whitelist rows survive a menu save and keep protecting" {
    local test_home="$HOME/rows-saved-lines"
    local whitelist_file="$test_home/.config/mole/whitelist"
    rm -rf "$test_home"
    mkdir -p "$(dirname "$whitelist_file")"
    # shellcheck disable=SC2088  # Saved whitelist files hold the literal ~/ spelling.
    printf '%s\n' '~/.cache/pip/*' '~/.cache/yarn/*' '~/.yarn/berry/cache/*' '~/.gem/cache/*' \
        '~/.ccache/*' '~/.ollama/models/*' > "$whitelist_file"

    local variant
    for variant in saved-file default-patterns; do
        if [[ "$variant" == "default-patterns" ]]; then
            rm -f "$whitelist_file"
        fi
        run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
paginated_multi_select() {
    MOLE_SELECTION_RESULT="${MOLE_PRESELECTED_INDICES:-}"
    return 0
}
manage_whitelist clean > /dev/null
echo "MENU_DONE"
load_mole_whitelist "$HOME"
for probe in \
    "$HOME/.cache/pip/http/a" "$HOME/.cache/yarn/v6/a" "$HOME/.yarn/berry/cache/a.zip" "$HOME/.gem/cache/a.gem" \
    "$HOME/.ccache/0/a.o" "$HOME/.ollama/models/blobs/sha256-a"; do
    if is_path_whitelisted "$probe"; then
        printf 'PROTECTED=%s\n' "${probe#"$HOME"/}"
    else
        printf 'EXPOSED=%s\n' "${probe#"$HOME"/}"
    fi
done
EOF
        [ "$status" -eq 0 ] || { echo "$variant: $output"; return 1; }
        [[ "$output" == *"MENU_DONE"* ]] || { echo "$variant: $output"; return 1; }
        # The default list only ever carried the Ollama line; the saved file
        # carried all six.
        [[ "$output" == *"PROTECTED=.ollama/models/blobs/sha256-a"* ]] || { echo "$variant: $output"; return 1; }
        if [[ "$variant" == "saved-file" ]]; then
            [[ "$output" != *"EXPOSED="* ]] || { echo "$variant: $output"; return 1; }
            local saved
            for saved in '.cache/pip/*' '.cache/yarn/*' '.yarn/berry/cache/*' '.gem/cache/*' '.ccache/*' '.ollama/models/*'; do
                grep -Fq "$saved" "$whitelist_file" || { echo "lost $saved"; cat "$whitelist_file"; return 1; }
            done
        fi
    done
}

# An exclusion list that exists but cannot be opened is unknown protection, not
# an empty list: reading it as empty let clean and purge delete what the user
# listed, and dropped the optional defaults too.
@test "an unreadable clean whitelist stops the shared loader instead of becoming an empty list" {
    [ "$(id -u)" -ne 0 ] || skip "root can read any file"
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$HOME/Library/Caches/keep-me" > "$WHITELIST_PATH"
    chmod 000 "$WHITELIST_PATH"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
source "$PROJECT_ROOT/lib/core/common.sh"
rc=0
load_mole_whitelist "$HOME" || rc=$?
echo "RC=$rc"
EOF
    chmod 644 "$WHITELIST_PATH"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Cannot read your whitelist"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"$WHITELIST_PATH"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"chmod u+r"* ]] || { echo "$output"; return 1; }
}

@test "a readable or missing clean whitelist still loads as before" {
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$HOME/Library/Caches/keep-me" > "$WHITELIST_PATH"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
source "$PROJECT_ROOT/lib/core/common.sh"
load_mole_whitelist "$HOME" || { echo "READABLE_FAILED"; exit 1; }
printf 'COUNT=%s\n' "${#WHITELIST_PATTERNS[@]}"
printf 'HAS=%s\n' "$(printf '%s\n' "${WHITELIST_PATTERNS[@]}" | grep -cFx "$HOME/Library/Caches/keep-me")"
rm -f "$HOME/.config/mole/whitelist"
load_mole_whitelist "$HOME" || { echo "MISSING_FAILED"; exit 1; }
echo "MISSING_OK"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"HAS=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"MISSING_OK"* ]] || { echo "$output"; return 1; }
}

@test "load_whitelist stops on an unreadable clean or optimize file in both modes" {
    [ "$(id -u)" -ne 0 ] || skip "root can read any file"
    local mode file
    for mode in clean optimize; do
        mkdir -p "$HOME/.config/mole"
        if [[ "$mode" == "clean" ]]; then file="$HOME/.config/mole/whitelist"; else file="$HOME/.config/mole/whitelist_optimize"; fi
        printf '%s\n' "$HOME/Library/Caches/keep-me" > "$file"
        chmod 000 "$file"

        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MODE="$mode" /bin/bash --noprofile --norc << 'EOF'
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
rc=0
load_whitelist "$MODE" || rc=$?
echo "RC=$rc"
EOF
        chmod 644 "$file"
        [ "$status" -eq 0 ] || { echo "$mode: $output"; return 1; }
        [[ "$output" == *"RC=1"* ]] || { echo "$mode: $output"; return 1; }
        [[ "$output" == *"Cannot read your"* && "$output" == *"$file"* ]] || { echo "$mode: $output"; return 1; }
        rm -f "$file"
    done
}

@test "clean, purge and optimize refuse to start while the whitelist cannot be read" {
    [ "$(id -u)" -ne 0 ] || skip "root can read any file"
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$HOME/Library/Caches/keep-me" > "$WHITELIST_PATH"
    printf '%s\n' "$HOME/Library/Caches/keep-me" > "$HOME/.config/mole/whitelist_optimize"
    chmod 000 "$WHITELIST_PATH" "$HOME/.config/mole/whitelist_optimize"

    local cmd
    for cmd in clean purge optimize; do
        run env HOME="$HOME" MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" "$cmd" --dry-run
        [ "$status" -eq 1 ] || { chmod 644 "$WHITELIST_PATH" "$HOME/.config/mole/whitelist_optimize"; echo "$cmd status=$status: $output"; return 1; }
        [[ "$output" == *"Cannot read your"* && "$output" == *"chmod u+r"* ]] || { chmod 644 "$WHITELIST_PATH" "$HOME/.config/mole/whitelist_optimize"; echo "$cmd: $output"; return 1; }
    done
    chmod 644 "$WHITELIST_PATH" "$HOME/.config/mole/whitelist_optimize"
}

@test "whitelist loaders refuse inaccessible ancestors before treating lists as absent" {
    [ "$(id -u)" -ne 0 ] || skip "root bypasses directory permissions"
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$HOME/Library/Caches/keep-me" > "$WHITELIST_PATH"
    printf '%s\n' custom-task > "$HOME/.config/mole/whitelist_checks"
    chmod 000 "$HOME/.config/mole"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'SH'
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
for loader in shared clean optimize; do
    rc=0
    if [[ "$loader" == shared ]]; then load_mole_whitelist "$HOME" || rc=$?; else load_whitelist "$loader" || rc=$?; fi
    printf '%s=%s\n' "$loader" "$rc"
done
SH
    chmod 700 "$HOME/.config/mole"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"shared=1"* && "$output" == *"clean=1"* && "$output" == *"optimize=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"chmod u+rx"*"$HOME/.config/mole"* ]] || { echo "$output"; return 1; }
}

@test "whitelist entrypoints refuse inaccessible ancestors before scanning" {
    [ "$(id -u)" -ne 0 ] || skip "root bypasses directory permissions"
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$HOME/Library/Caches/keep-me" > "$WHITELIST_PATH"
    chmod 000 "$HOME/.config/mole"
    local cmd failed=0
    for cmd in clean purge optimize; do
        run env HOME="$HOME" MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" "$cmd" --dry-run
        if [[ "$status" -ne 1 || "$output" != *"Cannot access your"* || "$output" != *"chmod u+rx"* ]]; then
            printf '%s status=%s %s\n' "$cmd" "$status" "$output"
            failed=1
        fi
    done
    chmod 700 "$HOME/.config/mole"
    [ "$failed" -eq 0 ]
}

@test "whitelist loaders distinguish missing readable linked and broken config paths" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'SH'
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
check_loaders() {
    local expected="$1" loader rc
    for loader in shared clean optimize; do
        rc=0
        if [[ "$loader" == shared ]]; then load_mole_whitelist "$HOME" || rc=$?; else load_whitelist "$loader" || rc=$?; fi
        [[ "$rc" == "$expected" ]] || { echo "$loader: expected $expected got $rc"; exit 1; }
    done
}
check_loaders 0
mkdir -p "$HOME/config-target"
ln -s "$HOME/config-target" "$HOME/.config"
check_loaders 0
mkdir -p "$HOME/.config/mole"
printf '%s\n' "$HOME/Library/Caches/keep-me" > "$HOME/readable-list"
ln -s "$HOME/readable-list" "$HOME/.config/mole/whitelist"
ln -s "$HOME/readable-list" "$HOME/.config/mole/whitelist_optimize"
check_loaders 0
is_path_whitelisted "$HOME/Library/Caches/keep-me" || exit 1
rm "$HOME/readable-list"
check_loaders 1
rm "$HOME/.config/mole/whitelist" "$HOME/.config/mole/whitelist_optimize"
printf '%s\n' custom-task > "$HOME/.config/mole/whitelist_checks"
ln -s "$HOME/missing-current" "$HOME/.config/mole/whitelist_optimize"
rc=0; load_whitelist optimize || rc=$?
[[ "$rc" == 1 ]] || { echo legacy-bypassed-broken-current; exit 1; }
rm "$HOME/.config/mole/whitelist_optimize"
load_whitelist optimize || exit 1
[[ "${CURRENT_WHITELIST_PATTERNS[0]}" == custom-task ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "optimize legacy whitelist must be readable before migration and current list takes precedence" {
    [ "$(id -u)" -ne 0 ] || skip "root bypasses file permissions"
    mkdir -p "$HOME/.config/mole"
    local legacy="$HOME/.config/mole/whitelist_checks"
    printf '%s\n' custom-legacy-task > "$legacy"
    chmod 000 "$legacy"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'SH'
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
rc=0; load_whitelist optimize || rc=$?
[[ "$rc" == 1 ]] || exit 1
[[ ! -e "$HOME/.config/mole/whitelist_optimize" ]] || exit 1
printf '%s\n' current-task > "$HOME/.config/mole/whitelist_optimize"
load_whitelist optimize || exit 1
[[ "${CURRENT_WHITELIST_PATTERNS[0]}" == current-task ]] || exit 1
SH
    chmod 644 "$legacy"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Cannot read your optimize whitelist"*"$legacy"* ]] || { echo "$output"; return 1; }
}

@test "whitelist loaders refuse higher ancestors and inaccessible symlink targets" {
    [ "$(id -u)" -ne 0 ] || skip "root bypasses directory permissions"
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$HOME/Library/Caches/keep-me" > "$WHITELIST_PATH"
    chmod 000 "$HOME/.config"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'SH'
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
rc=0; load_mole_whitelist "$HOME" || rc=$?
[[ "$rc" == 1 ]] || exit 1
rc=0; load_whitelist optimize || rc=$?
[[ "$rc" == 1 ]] || exit 1
SH
    chmod 700 "$HOME/.config"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"chmod u+rx"*"$HOME/.config"* ]] || { echo "$output"; return 1; }

    mkdir -p "$HOME/unsearchable-parent/list-root"
    mv "$HOME/.config/mole" "$HOME/unsearchable-parent/list-root/mole"
    ln -s "$HOME/unsearchable-parent/list-root/mole" "$HOME/.config/mole"
    chmod 000 "$HOME/unsearchable-parent"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'SH'
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
rc=0; load_mole_whitelist "$HOME" || rc=$?
[[ "$rc" == 1 ]] || exit 1
rc=0; load_whitelist optimize || rc=$?
[[ "$rc" == 1 ]] || exit 1
SH
    chmod 700 "$HOME/unsearchable-parent"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Cannot inspect your"* ]] || { echo "$output"; return 1; }
}

@test "whitelist probe errors never authorize defaults or legacy fallback" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'SH'
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
mkdir -p "$HOME/.config/mole"
printf '%s\n' legacy-task > "$HOME/.config/mole/whitelist_checks"
# An OS inspection failure or unavailable runtime must not look like ENOENT.
function /usr/bin/perl { return 5; }
for loader in shared clean optimize; do
    rc=0
    if [[ "$loader" == shared ]]; then load_mole_whitelist "$HOME" || rc=$?; else load_whitelist "$loader" || rc=$?; fi
    [[ "$rc" == 1 ]] || exit 1
    [[ ! -e "$HOME/.config/mole/whitelist_optimize" ]] || exit 1
done
unset -f /usr/bin/perl
# A directory at the list path is also not an absent list.
mkdir "$HOME/.config/mole/whitelist" "$HOME/.config/mole/whitelist_optimize"
rc=0; load_mole_whitelist "$HOME" || rc=$?
[[ "$rc" == 1 ]] || exit 1
rc=0; load_whitelist optimize || rc=$?
[[ "$rc" == 1 ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"absence could not be verified"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"invalid path or broken link"* ]] || { echo "$output"; return 1; }
}

@test "mo clean reads legacy Playwright and DeviceSupport rows the way the editor shows them (#2199)" {
    mkdir -p "$HOME/.config/mole"
    # shellcheck disable=SC2088
    printf '%s\n' '# mole_whitelist_format=2' '~/Library/Caches/ms-playwright*' \
        '~/Library/Developer/Xcode/iOS DeviceSupport/*/Symbols/System/Library/Caches/*' > "$WHITELIST_PATH"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
load_mole_whitelist "$HOME"
check() { if is_path_whitelisted "$1"; then echo "kept:$2"; else echo "cleanable:$2"; fi; }
check "$HOME/Library/Caches/ms-playwright-mcp/mcp-abc/Default/Cache" mcp
check "$HOME/Library/Caches/ms-playwright/chromium-1200" browsers
check "$HOME/Library/Developer/Xcode/watchOS DeviceSupport/11.0/Symbols/System/Library/Caches/dyld" watchos
check "$HOME/Library/Developer/Xcode/iOS DeviceSupport/18.0/Symbols/System/Library/Caches/dyld" ios
SH

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"cleanable:mcp"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"kept:browsers"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"kept:watchos"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"kept:ios"* ]] || { echo "$output"; return 1; }
}

@test "load_whitelist migrates legacy ms-playwright wildcard entry to directory path" {
    mkdir -p "$HOME/.config/mole"
    # shellcheck disable=SC2088
    printf '%s\n' '~/Library/Caches/ms-playwright*' > "$WHITELIST_PATH"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
load_whitelist clean
printf '%s\n' "${CURRENT_WHITELIST_PATTERNS[@]}"
SH

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"$HOME/Library/Caches/ms-playwright"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"ms-playwright*"* ]] || { echo "$output"; return 1; }
}

@test "save_whitelist_patterns succeeds when noclobber is inherited" {
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$HOME/Library/Caches/existing-rule" > "$WHITELIST_PATH"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SHELLOPTS=noclobber /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
save_whitelist_patterns clean "$HOME/Library/Caches/keep-me"
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -Fxq "$HOME/Library/Caches/keep-me" "$WHITELIST_PATH" || { cat "$WHITELIST_PATH"; return 1; }
}

@test "save_whitelist_patterns leaves existing list untouched when staging write fails" {
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$HOME/Library/Caches/existing-rule" > "$WHITELIST_PATH"
    chmod 444 "$WHITELIST_PATH"
    cp "$WHITELIST_PATH" "$WHITELIST_PATH.before"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
save_whitelist_patterns clean "$HOME/Library/Caches/new-rule"
SH
    [ "$status" -ne 0 ] || { echo "$output"; return 1; }
    cmp -s "$WHITELIST_PATH" "$WHITELIST_PATH.before" || { chmod 644 "$WHITELIST_PATH"; cat "$WHITELIST_PATH"; return 1; }
    chmod 644 "$WHITELIST_PATH"
}

@test "is_path_whitelisted protects parent dirs of globbed Xcode DeviceSupport pattern" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/base.sh"
source "$PROJECT_ROOT/lib/core/app_protection.sh"
WHITELIST_PATTERNS=(
    "$HOME/Library/Developer/Xcode/* DeviceSupport/*/Symbols/System/Library/Caches/*"
    "$HOME/Library/Caches/Google/AndroidStudio*/*"
    "$HOME/.gem/ruby/*/cache/*.gem"
)

# Parent directories along globbed segments must be protected
is_path_whitelisted "$HOME/Library/Developer/Xcode" || exit 11
is_path_whitelisted "$HOME/Library/Developer/Xcode/iOS DeviceSupport" || exit 12
is_path_whitelisted "$HOME/Library/Developer/Xcode/iOS DeviceSupport/17.4" || exit 13
is_path_whitelisted "$HOME/Library/Developer/Xcode/iOS DeviceSupport/17.4 (21E213)" || exit 14
is_path_whitelisted "$HOME/Library/Developer/Xcode/watchOS DeviceSupport/11.0" || exit 15
is_path_whitelisted "$HOME/Library/Developer/Xcode/iOS DeviceSupport/17.4/Symbols/System/Library/Caches" || exit 16
is_path_whitelisted "$HOME/Library/Developer/Xcode/iOS DeviceSupport/17.4/Symbols/System/Library/Caches/dyld_shared_cache" || exit 17
is_path_whitelisted "$HOME/Library/Caches/Google/AndroidStudio2024.1" || exit 18
is_path_whitelisted "$HOME/.gem/ruby/3.2.0/cache" || exit 19

# Unrelated siblings and non-matching children must stay cleanable
! is_path_whitelisted "$HOME/Library/Developer/Xcode/Archives" || exit 21
! is_path_whitelisted "$HOME/Library/Developer/Xcode/DerivedData/MyApp" || exit 22
! is_path_whitelisted "$HOME/Library/Developer/Xcode/iOS DeviceSupport/17.4/Info.plist" || exit 23
! is_path_whitelisted "$HOME/Library/Caches/Google/Chrome" || exit 24
! is_path_whitelisted "$HOME/.gem/ruby/3.2.0/gems" || exit 25
! is_path_whitelisted "$HOME/.gem/ruby/3.2.0/cache/readme.txt" || exit 26
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "is_path_whitelisted protects both parents and children for mid-path glob patterns" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/base.sh"
source "$PROJECT_ROOT/lib/core/app_protection.sh"
WHITELIST_PATTERNS=("/Users/*/Library/Caches/com.example.app")

# Exact, child, and parent paths must all be protected
is_path_whitelisted "/Users/alice/Library/Caches/com.example.app" || exit 11
is_path_whitelisted "/Users/alice/Library/Caches/com.example.app/subcache" || exit 12
is_path_whitelisted "/Users/alice/Library/Caches/com.example.app/sub/deep" || exit 13
is_path_whitelisted "/Users/alice/Library/Caches" || exit 14
is_path_whitelisted "/Users/alice/Library" || exit 15
is_path_whitelisted "/Users/alice" || exit 16
is_path_whitelisted "/Users" || exit 17
is_path_whitelisted "/" || exit 18

# Sibling prefix, extra directory depth, and unrelated directories must stay cleanable
! is_path_whitelisted "/Users/alice/Library/Caches/com.example.app-other" || exit 21
! is_path_whitelisted "/Users/alice/Library/Caches/com.example.app-other/subcache" || exit 22
! is_path_whitelisted "/Users/alice/Library/Preferences" || exit 23
! is_path_whitelisted "/Users/alice/extra/Library/Caches/com.example.app" || exit 24
! is_path_whitelisted "/Users/alice/extra/Library/Caches/com.example.app/subcache" || exit 25

# Double-star matches 0+ segments and enforces trailing suffix (never hides unrelated files)
WHITELIST_PATTERNS=("/Users/alice/work/**/keep" "/**/keep-only")
is_path_whitelisted "/Users/alice/work" || exit 31
is_path_whitelisted "/Users/alice/work/keep" || exit 32
is_path_whitelisted "/Users/alice/work/a/b/keep/file" || exit 33
! is_path_whitelisted "/Users/alice/work/scratch.log" || exit 34
! is_path_whitelisted "/Users/bob/work/a/b/keep" || exit 35
is_path_whitelisted "/tmp/deep/keep-only/item" || exit 36
! is_path_whitelisted "/tmp/scratch.log" || exit 37

# Trailing double-star protects descendants under its prefix only
WHITELIST_PATTERNS=("/Users/alice/work/**")
is_path_whitelisted "/Users/alice/work/a/b" || exit 38
! is_path_whitelisted "/Users/bob/work/a/b" || exit 39
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "is_path_whitelisted guards non-path globs, sibling prefixes, and caller variables" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/base.sh"
source "$PROJECT_ROOT/lib/core/app_protection.sh"

# Non-path globs (including bare "*") must not match absolute paths or root
WHITELIST_PATTERNS=("*" "com.example.*" "FINDER_METADATA")
! is_path_whitelisted "/Users/alice" || exit 11
! is_path_whitelisted "/" || exit 12
is_path_whitelisted "com.example.app" || exit 13
WHITELIST_PATTERNS=("*")
! is_path_whitelisted "/Users/alice" || exit 14
! is_path_whitelisted "/" || exit 15

# ms-playwright (both literal and globbed) must never match ms-playwright-mcp
WHITELIST_PATTERNS=(
    "$HOME/Library/Caches/ms-playwright"
    "/Users/*/Library/Caches/ms-playwright"
)
is_path_whitelisted "$HOME/Library/Caches/ms-playwright/chromium-1200" || exit 21
is_path_whitelisted "/Users/alice/Library/Caches/ms-playwright/chromium-1200" || exit 22
! is_path_whitelisted "$HOME/Library/Caches/ms-playwright-mcp" || exit 23
! is_path_whitelisted "$HOME/Library/Caches/ms-playwright-mcp/mcp-abc/Default/Cache" || exit 24
! is_path_whitelisted "/Users/alice/Library/Caches/ms-playwright-mcp" || exit 25
! is_path_whitelisted "/Users/alice/Library/Caches/ms-playwright-mcp/mcp-abc/Default/Cache" || exit 26

# Caller's pattern variable must not be overwritten by is_path_whitelisted
pattern="caller-sentinel"
is_path_whitelisted "/Users/alice/Library/Caches/ms-playwright/chromium-1200" || exit 31
[[ "$pattern" == "caller-sentinel" ]] || exit 32

# Extglob tokens (including after an unclosed "["), literal backslashes, and
# escaped wildcards all keep exact/child semantics without overmatching
WHITELIST_PATTERNS=(
    "/Users/alice/Library/Caches/app@(beta)"
    "/Users/*/Library/Caches/glob@(beta)"
    "/Users/alice/Library/Caches/unclosed[dir@(beta)"
    '/Users/alice/Library/Caches/unclosed[x@(beta)\]'
    "/Users/alice/Library/Caches/app,[test]"
    '/Users/alice/Library/Caches/keep\*'
    '/Users/alice/Library/Caches/folder\/keep*.dat'
    '/Users/alice/Library/Caches/bdir\\/keep*.dat'
    '/Users/alice/Library/Caches/foo\'
    '/Users/alice/Library/Caches/escaped\/item.dat'
)
is_path_whitelisted "/Users/alice/Library/Caches/app@(beta)" || exit 41
is_path_whitelisted "/Users/alice/Library/Caches/app@(beta)/sub" || exit 42
! is_path_whitelisted "/Users/alice/Library/Caches/appbeta" || exit 43
! is_path_whitelisted "/Users/alice/Library/Caches/appbeta/sub" || exit 44
is_path_whitelisted "/Users/alice/Library/Caches/glob@(beta)" || exit 45
is_path_whitelisted "/Users/alice/Library/Caches/glob@(beta)/sub" || exit 46
! is_path_whitelisted "/Users/alice/Library/Caches/globbeta" || exit 47
! is_path_whitelisted "/Users/alice/Library/Caches/globbeta/sub" || exit 48
is_path_whitelisted "/Users/alice/Library/Caches/unclosed[dir@(beta)" || exit 49
is_path_whitelisted "/Users/alice/Library/Caches/unclosed[dir@(beta)/sub" || exit 50
! is_path_whitelisted "/Users/alice/Library/Caches/unclosed[dirbeta" || exit 51
! is_path_whitelisted "/Users/alice/Library/Caches/unclosed[dirbeta/sub" || exit 52
is_path_whitelisted "/Users/alice/Library/Caches/unclosed[x@(beta)]" || exit 53
is_path_whitelisted "/Users/alice/Library/Caches/unclosed[x@(beta)]/sub" || exit 54
! is_path_whitelisted "/Users/alice/Library/Caches/unclosed[xbeta]" || exit 55
is_path_whitelisted "/Users/alice/Library/Caches/app,[test]/sub" || exit 56
is_path_whitelisted "/Users/alice/Library/Caches/keep*" || exit 57
is_path_whitelisted "/Users/alice/Library/Caches/keep*/child" || exit 58
! is_path_whitelisted "/Users/alice/Library/Caches/keepfoo" || exit 59
! is_path_whitelisted "/Users/alice/Library/Caches/keepfoo/child" || exit 60
is_path_whitelisted "/Users/alice/Library/Caches/folder/keep1.dat" || exit 61
is_path_whitelisted "/Users/alice/Library/Caches/folder" || exit 62
! is_path_whitelisted "/Users/alice/Library/Caches/folder/other.dat" || exit 63
is_path_whitelisted '/Users/alice/Library/Caches/bdir\/keep1.dat' || exit 64
! is_path_whitelisted '/Users/alice/Library/Caches/bdir/keep1.dat' || exit 65
is_path_whitelisted '/Users/alice/Library/Caches/foo\' || exit 66
is_path_whitelisted '/Users/alice/Library/Caches/foo\/child' || exit 67
is_path_whitelisted '/Users/alice/Library/Caches/escaped\/item.dat' || exit 68
! is_path_whitelisted '/Users/alice/Library/Caches/escaped/item.dat' || exit 69
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "is_path_whitelisted matches an entry spelled in a different letter case" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/base.sh"
source "$PROJECT_ROOT/lib/core/app_protection.sh"

# APFS is case-insensitive: ~/Dev and ~/dev are one folder, and a scan can reach
# it under either spelling. Literal, trailing-*, mid-path glob and ** entries
# all keep it whichever way the entry or the path is spelled.
WHITELIST_PATTERNS=(
    "/Users/alice/Dev/app/build"
    "/Users/alice/code/Tool*"
    "/Users/*/Projects/*/Pods"
    "/Users/alice/Work/**/DerivedData"
)
is_path_whitelisted "/Users/alice/dev/app/build" || exit 11
is_path_whitelisted "/Users/alice/DEV/app/build/x/big.bin" || exit 12
is_path_whitelisted "/Users/alice/dev" || exit 13
is_path_whitelisted "/Users/alice/Code/toolkit" || exit 14
is_path_whitelisted "/Users/alice/projects/ios/pods" || exit 15
is_path_whitelisted "/Users/alice/work/a/b/deriveddata" || exit 16

# Folding never widens a match past what the entry names.
! is_path_whitelisted "/Users/alice/dev/app/build-other" || exit 21
! is_path_whitelisted "/Users/alice/dev/app/.dart_tool" || exit 22
! is_path_whitelisted "/Users/alice/code/other" || exit 23
! is_path_whitelisted "/Users/alice/projects/ios/vendor" || exit 24

# The caller's entries keep their own spelling.
[[ "${WHITELIST_PATTERNS[0]}" == "/Users/alice/Dev/app/build" ]] || exit 31

# A bracket expression keeps exact matching: folding [!A-Z] or [[:upper:]]
# would change which names it matches, not just their case. Bracket byte
# ranges ([!A-Z], [A-z]) require C collation rather than UTF-8 dictionary order.
WHITELIST_PATTERNS=("/Users/x/[!A-Z]*" "/Users/y/[[:upper:]]*" "/Users/z/[A-z]*")
(export LC_ALL=C; is_path_whitelisted "/Users/x/foo") || exit 51
is_path_whitelisted "/Users/y/Foo" || exit 52
(export LC_ALL=C; is_path_whitelisted "/Users/z/_foo") || exit 53
(export LC_ALL=C; ! is_path_whitelisted "/Users/x/Foo") || exit 54
! is_path_whitelisted "/Users/y/foo" || exit 55

# Lists whose entries join to the same cache key are still told apart.
WHITELIST_PATTERNS=($'/a\x1f/b' "/c")
is_path_whitelisted "/c" || exit 61
WHITELIST_PATTERNS=("/a" $'/b\x1f/c')
! is_path_whitelisted "/c" || exit 62
is_path_whitelisted "/a" || exit 63

# A changed list is folded again rather than read from the previous one.
WHITELIST_PATTERNS=("/Users/alice/Other")
! is_path_whitelisted "/Users/alice/dev/app/build" || exit 41
is_path_whitelisted "/Users/alice/other/x" || exit 42
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "is_path_whitelisted ignores letter case in the folders of a bracket entry that have no bracket" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/base.sh"
source "$PROJECT_ROOT/lib/core/app_protection.sh"

# APFS ignores letter case, so in an entry with a bracket expression each
# folder without one is folded as a plain entry is, wherever it sits.
WHITELIST_PATTERNS=(
    "/Users/alice/Code/[a]pp/build"
    "/Users/alice/Work/**/[D]erivedData"
    "/Users/bob/C*/app/[b]uild"
    "/Users/carol/Cod?/app/[b]uild"
)
is_path_whitelisted "/Users/alice/code/app/build" || exit 11
is_path_whitelisted "/Users/alice/CODE/app/build/outputs/app.apk" || exit 12
is_path_whitelisted "/Users/alice/code" || exit 13
is_path_whitelisted "/Users/alice/work/a/b/DerivedData" || exit 14
is_path_whitelisted "/Users/alice/Code/app/build" || exit 15
is_path_whitelisted "/Users/alice/code/app/Build" || exit 16
is_path_whitelisted "/Users/bob/code/app/build" || exit 17
is_path_whitelisted "/Users/carol/code/APP/build" || exit 18

# A folder with a bracket expression still matches exactly.
! is_path_whitelisted "/Users/alice/code/App/build" || exit 21
! is_path_whitelisted "/Users/alice/work/a/deriveddata" || exit 23
! is_path_whitelisted "/Users/alice/code/app/build-other" || exit 24
! is_path_whitelisted "/Users/alice/codex/app/build" || exit 25
! is_path_whitelisted "/Users/bob/code/app/Build" || exit 26
WHITELIST_PATTERNS=("/Users/dave/Cod[e]/app/build")
is_path_whitelisted "/USERS/DAVE/Code/APP/build" || exit 27
! is_path_whitelisted "/Users/dave/code/app/build" || exit 28

# The folded prefix stops at the folder boundary before the bracket, so a
# bracket class in the first varying folder keeps its own meaning.
WHITELIST_PATTERNS=("/Users/x/[!A-Z]*")
(export LC_ALL=C; is_path_whitelisted "/USERS/X/foo") || exit 31
(export LC_ALL=C; ! is_path_whitelisted "/users/x/Foo") || exit 32

# The caller's entries keep their own spelling.
WHITELIST_PATTERNS=("/Users/alice/Code/[a]pp/build")
is_path_whitelisted "/Users/alice/code/app/build" || exit 41
[[ "${WHITELIST_PATTERNS[0]}" == "/Users/alice/Code/[a]pp/build" ]] || exit 42
SH
    [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
}

@test "is_path_whitelisted matches an entry spelled in the other Unicode form" {
    local locale
    for locale in C en_US.UTF-8; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" LC_ALL="$locale" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/base.sh"
source "$PROJECT_ROOT/lib/core/app_protection.sh"

# APFS resolves composed and decomposed names to one folder. A keyboard types
# the composed form; apps that use Foundation store the decomposed one.
composed=($'caf\xc3\xa9' $'\xed\x94\x84' $'\xe3\x82\xb0')
decomposed=($'cafe\xcc\x81' $'\xe1\x84\x91\xe1\x85\xb3' $'\xe3\x82\xaf\xe3\x82\x99')
check() {
    local entry="$1" disk="$2"
    WHITELIST_PATTERNS=("/Users/a/$entry/keep")
    is_path_whitelisted "/Users/a/$disk/keep" || exit 11
    is_path_whitelisted "/users/A/$disk/keep/child" || exit 12
    is_path_whitelisted "/Users/a/$disk" || exit 13
    ! is_path_whitelisted "/Users/a/$disk/other" || exit 14
    WHITELIST_PATTERNS=("/Users/a/$entry*")
    is_path_whitelisted "/Users/a/$disk-old" || exit 15
    WHITELIST_PATTERNS=("/Users/*/$entry/log")
    is_path_whitelisted "/Users/a/$disk/log" || exit 16
    WHITELIST_PATTERNS=("/Users/a/[k]eep/$entry")
    is_path_whitelisted "/Users/a/keep/$disk" || exit 17
    ! is_path_whitelisted "/Users/a/beep/$disk" || exit 18
    WHITELIST_PATTERNS=("/Users/a/[Client] $entry/keep")
    is_path_whitelisted "/Users/a/[Client] $disk" || exit 19
    WHITELIST_PATTERNS=("/private/tmp/$entry")
    is_path_whitelisted "/tmp/$disk" || exit 20
}
for i in 0 1 2; do
    check "${composed[i]}" "${decomposed[i]}"
    check "${decomposed[i]}" "${composed[i]}"
done

# Nothing is converted unless both the path and some entry are non-ASCII.
function /usr/bin/perl {
    : > "$HOME/composer-ran"
    command /usr/bin/perl "$@"
}
rm -f "$HOME/composer-ran"
WHITELIST_PATTERNS=("/Users/a/${composed[0]}")
! is_path_whitelisted "/Users/a/plain" || exit 31
WHITELIST_PATTERNS=("/Users/a/plain")
! is_path_whitelisted "/Users/a/${decomposed[0]}" || exit 32
[[ ! -e "$HOME/composer-ran" ]] || exit 33
WHITELIST_PATTERNS=("/Users/a/${composed[0]}")
! is_path_whitelisted "/Users/a/still-plain" || exit 34
is_path_whitelisted "/Users/a/${decomposed[0]}" || exit 35
[[ -e "$HOME/composer-ran" ]] || exit 36

# An emoji anywhere in the path does not turn the comparison off.
is_path_whitelisted "/Users/a/${decomposed[0]}/"$'\xf0\x9f\x8e\xb5 app/build' || exit 37
WHITELIST_PATTERNS=($'/Users/a/\xf0\x9f\x8e\xb5 '"${composed[0]}")
is_path_whitelisted $'/Users/a/\xf0\x9f\x8e\xb5 '"${decomposed[0]}" || exit 38
! is_path_whitelisted $'/Users/a/\xf0\x9f\x8e\xb6 '"${decomposed[0]}" || exit 39
WHITELIST_PATTERNS=("/Users/a/${composed[0]}")

# A name that is not valid UTF-8 is still matched byte for byte.
WHITELIST_PATTERNS=($'/Users/a/\xff' "/Users/a/${composed[0]}")
is_path_whitelisted $'/Users/a/\xff/child' || exit 41
! is_path_whitelisted $'/Users/a/\xfe' || exit 42
is_path_whitelisted "/Users/a/${decomposed[0]}" || exit 43
SH
        [ "$status" -eq 0 ] || { echo "$locale status $status: $output"; return 1; }
    done
}

@test "built-in Xcode device support whitelist row keeps stale DeviceSupport version dirs" {
    local test_home="$HOME/xcode-ds-whitelist-e2e"
    local ds_dir="$test_home/Library/Developer/Xcode/iOS DeviceSupport"
    rm -rf "$test_home"
    mkdir -p "$ds_dir/16.0/Symbols/System/Library/Caches" \
        "$ds_dir/17.0/Symbols/System/Library/Caches" \
        "$ds_dir/18.0/Symbols/System/Library/Caches"
    : > "$ds_dir/16.0/Symbols/System/Library/Caches/dyld"
    touch -t 202401010000 "$ds_dir/16.0"
    touch -t 202402010000 "$ds_dir/17.0"
    touch -t 202403010000 "$ds_dir/18.0"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_xcode_xctest_devices_process_running() { return 1; }
holds_compiled_model_cache() { return 1; }
get_path_size_kb() { echo 1024; }
note_activity() { :; }
safe_clean() { :; }
DRY_RUN=true
MOLE_XCODE_DEVICE_SUPPORT_KEEP=2

# Control: without whitelist, stale 16.0 version is offered for removal
WHITELIST_PATTERNS=()
control_out=$(clean_xcode_device_support "$HOME/Library/Developer/Xcode/iOS DeviceSupport" "iOS DeviceSupport")
[[ "$control_out" == *"would remove 1 old versions"* ]] || { echo "CONTROL:$control_out"; exit 1; }

# Save the real inventory row and reload through load_mole_whitelist
mole_go_cache_root() { return 1; }
mole_github_cli_cache_root() { return 1; }
mole_darwin_user_cache_root() { return 1; }
inventory=$(get_all_cache_items)
row_pattern=$(awk -F'|' '$1 == "Xcode device support symbols" { print $2 }' <<< "$inventory")
[[ -n "$row_pattern" ]] || exit 2
row_pattern="${row_pattern/\$HOME/$HOME}"
save_whitelist_patterns clean "$(mole_tilde_path "$row_pattern")"
load_mole_whitelist "$HOME"

protected_out=$(clean_xcode_device_support "$HOME/Library/Developer/Xcode/iOS DeviceSupport" "iOS DeviceSupport")
[[ "$protected_out" != *"would remove"* ]] || { echo "PROTECTED:$protected_out"; exit 3; }
echo "E2E_PROTECTED_OK"
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"E2E_PROTECTED_OK"* ]] || { echo "$output"; return 1; }
}

@test "is_path_whitelisted protects parent folders of a literal bracketed directory entry across case" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/base.sh"
source "$PROJECT_ROOT/lib/core/app_protection.sh"

WHITELIST_PATTERNS=("/Users/alice/[Client] Work/keep")
is_path_whitelisted "/Users/alice/[Client] Work" || exit 11
is_path_whitelisted "/Users/alice/[client] work" || exit 12
is_path_whitelisted "/Users/alice/[client] work/keep" || exit 13
is_path_whitelisted "/Users/alice/[client] work/keep/sub" || exit 14
is_path_whitelisted "/Users/alice" || exit 15
! is_path_whitelisted "/Users/alice/[client] work/other" || exit 16
SH
    [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
}
