#!/usr/bin/env bats

load helpers/common

# Regression for #863: "Can't Open App List, Scanning forever."
#
# macOS ships /bin/bash 3.2 (Apple does not upgrade past it, GPLv3). The
# bin/uninstall.sh shebang is `#!/bin/bash`, so the installed script runs
# under 3.2 regardless of any Homebrew bash also on the system. Under
# `set -u`, bash 3.2 treats `"${empty_array[@]}"` as an unbound expansion
# rather than expanding to zero elements.
#
# scan_applications declares `local -a app_data_tuples=()` and only appends
# rows for apps that miss the warm metadata cache (uncached_rows_file). When
# every discovered app is satisfied by the cache, app_data_tuples stays
# empty while scan_raw_file is non-empty (use_cached_scan_metadata already
# wrote rows to it). The early-return at the `[[ ... && ! -s ... ]]` guard
# therefore does not fire, and the subsequent `for ... in
# "${app_data_tuples[@]}"` iteration aborts with
# "app_data_tuples[@]: unbound variable".

setup_file() {
	mole_test_setup_project_root
}

setup() {
	HOME="$(mktemp -d "${BATS_TEST_DIRNAME}/tmp-scan-bash32.XXXXXX")"
	export HOME
	# Safety: refuse to operate on a real home directory.
	if [[ "$HOME" != "${BATS_TEST_DIRNAME}/tmp-"* ]]; then
		printf 'FATAL: HOME is not a test temp dir: %s\n' "$HOME" >&2
		return 1
	fi
	export TERM="dumb"
}

teardown() {
	if [[ "$HOME" == "${BATS_TEST_DIRNAME}/tmp-"* ]]; then
		rm -rf "$HOME"
	fi
}

# Build a sourceable copy of bin/uninstall.sh: rewrites SCRIPT_DIR so library
# sources resolve, and strips the `main "$@"` invocation so we can drive
# scan_applications directly.
sourceable_uninstall_sh() {
	local out="$1"
	awk -v script_dir="$PROJECT_ROOT/bin" '
		/^SCRIPT_DIR=/ { print "SCRIPT_DIR=\"" script_dir "\""; next }
		/main "\$@"/ { print "# main skipped by test"; next }
		{ print }
	' "$PROJECT_ROOT/bin/uninstall.sh" > "$out"
}

create_test_app_bundle() {
	local app_path="$1"
	local bundle_id="$2"
	local display_name="$3"
	local background_only="${4:-false}"

	mkdir -p "$app_path/Contents"
	cat > "$app_path/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>$bundle_id</string>
    <key>CFBundleName</key>
    <string>$display_name</string>
</dict>
</plist>
PLIST

	if [[ "$background_only" == "true" ]]; then
		/usr/libexec/PlistBuddy -c "Add :LSBackgroundOnly bool true" \
			"$app_path/Contents/Info.plist" > /dev/null 2>&1
	fi
}

@test "batched application timestamps preserve spaces and tabs in paths" {
    create_test_app_bundle "$HOME/Applications/Space "$'\t'"App.app" org.example.Spaced Spaced
    run /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
app="$HOME/Applications/Space "$'\t'"App.app"
expected=$(printf '%s\t%s' "$(get_file_mtime "$app")" "$app")
actual=$(uninstall_print_app_paths_with_mtime "$HOME/Applications")
[[ "$actual" == "$expected" ]] || exit 1
expected=$(printf '%s\t%s\t%s' "$(get_file_mtime "$app")" "$(get_file_mtime "$app/Contents/Info.plist")" "$app")
actual=$(uninstall_print_app_paths_with_mtime "$HOME/Applications" true)
[[ "$actual" == "$expected" ]] || exit 1
mv "$app/Contents/Info.plist" "$app/Contents/Info.saved"
ln -s missing-plist "$app/Contents/Info.plist"
expected=$(printf '%s\t%s\t%s' "$(get_file_mtime "$app")" "$(get_file_mtime "$app/Contents/Info.plist")" "$app")
actual=$(uninstall_print_app_paths_with_mtime "$HOME/Applications" true)
[[ "$actual" == "$expected" ]] || exit 1
mv "$app/Contents/Info.plist" "$app/Contents/Info.broken"
expected=$(printf '%s\t0\t%s' "$(get_file_mtime "$app")" "$app")
actual=$(uninstall_print_app_paths_with_mtime "$HOME/Applications" true)
[[ "$actual" == "$expected" ]] || exit 1
printf 'batch-paths-preserved\n'
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"batch-paths-preserved"* ]] || return 1
}

@test "batched application stat discards partial output before per-path fallback" {
    run /bin/bash <<'EOF'
set -euo pipefail
eval "$(awk '
    /^(uninstall_load_item_replacement_globs|uninstall_print_app_paths_with_mtime)\(\)/ { printing = 1 }
    printing { print }
    printing && /^}$/ { printing = 0 }
' "$PROJECT_ROOT/bin/uninstall.sh")"
mkdir -p "$HOME/Applications/First.app" "$HOME/Applications/Broken.app"
cat > "$HOME/stat-stub" <<'STAT'
#!/bin/bash
printf '%s\n' "$1" >> "$HOME/stat-calls"
if [[ "$1" == -f ]]; then
    printf '111\t%s\n' "$HOME/Applications/First.app"
    exit 1
fi
[[ "$2" == "$HOME/Applications/First.app" ]] || exit 1
printf '111\n'
STAT
chmod +x "$HOME/stat-stub"
STAT_BSD="$HOME/stat-stub"
get_file_mtime() {
    local stamp
    stamp=$("$STAT_BSD" -f%m "$1") || stamp=0
    printf '%s\n' "$stamp"
}
rows=$(uninstall_print_app_paths_with_mtime "$HOME/Applications" | LC_ALL=C sort)
expected=$(printf '111\t%s\n0\t%s\n' "$HOME/Applications/First.app" "$HOME/Applications/Broken.app" | LC_ALL=C sort)
[[ "$rows" == "$expected" ]] || exit 1
[[ $(sed -n '1p' "$HOME/stat-calls") == -f ]] || exit 1
printf 'partial-batch-discarded fallback-complete\n'
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"partial-batch-discarded fallback-complete"* ]] || return 1
}

@test "warm uninstall workers refill around a slow row and retain current eligibility checks" {
    run /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }
pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
get_optimal_parallel_jobs() { printf '2\n'; }
mkdir -p "$MOLE_UNINSTALL_META_CACHE_DIR"
for name in 0-Slow 1-Fast 2-Next 3-Protected; do
    app="$HOME/Applications/$name.app"
    mkdir -p "$app/Contents"
    printf '%s|%s|4|1000000000|1000000000|com.example.old|%s|%s\n' \
        "$app" "$(get_file_mtime "$app")" "$name" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" >> "$MOLE_UNINSTALL_META_CACHE_FILE"
done
uninstall_print_app_paths_with_mtime() {
    for name in 0-Slow 1-Fast 2-Next 3-Protected; do
        app="$HOME/Applications/$name.app"
        printf '%s\t%s\n' "$(get_file_mtime "$app")" "$app"
    done
}
uninstall_resolve_eligible_bundle_id() {
    case "${1##*/}" in
        0-Slow.app)
            for _ in {1..100}; do
                if [[ -f "$HOME/next-started" ]]; then
                    printf 'com.example.current\n'
                    return 0
                fi
                sleep 0.02
            done
            return 1
            ;;
        2-Next.app) touch "$HOME/next-started" ;;
        3-Protected.app) return 1 ;;
    esac
    printf 'com.example.current\n'
}
result=$(scan_applications)
rows=$(cat "$result")
[[ $(wc -l < "$result" | tr -d ' ') == 3 ]] || exit 1
[[ "$rows" == *'0-Slow'* && "$rows" == *'2-Next'* && "$rows" == *'com.example.current'* ]] || exit 1
[[ "$rows" != *'3-Protected'* && "$rows" != *'com.example.old'* ]] || exit 1
printf 'warm-slots-refilled eligibility-rechecked\n'
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"warm-slots-refilled eligibility-rechecked"* ]] || return 1
}

@test "cached app metadata stamped in the future is refreshed, a recent stamp is not" {
    run /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }
pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { cp "$1" "$HOME/refresh-captured"; }
get_optimal_parallel_jobs() { printf '1\n'; }
uninstall_resolve_eligible_bundle_id() { printf 'com.example.current\n'; }
mkdir -p "$MOLE_UNINSTALL_META_CACHE_DIR"
app="$HOME/Applications/Clock.app"
mkdir -p "$app/Contents"
uninstall_print_app_paths_with_mtime() { printf '%s\t%s\n' "$(get_file_mtime "$app")" "$app"; }
now=$(date +%s)
for stamp in $((now - 3600)) $((now + 86400)); do
    printf '%s|%s|4|1000000000|%s|com.example.current|Clock|%s\n' \
        "$app" "$(get_file_mtime "$app")" "$stamp" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" > "$MOLE_UNINSTALL_META_CACHE_FILE"
    rm -f "$HOME/refresh-captured"
    scan_applications > /dev/null
    if [[ $stamp -gt $now ]]; then
        grep -q 'Clock.app' "$HOME/refresh-captured" || { printf 'future stamp kept as fresh\n'; exit 1; }
    else
        [[ ! -s "$HOME/refresh-captured" ]] || { printf 'recent stamp refreshed\n'; exit 1; }
    fi
done
printf 'future-stamp-refreshed recent-stamp-kept\n'
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"future-stamp-refreshed recent-stamp-kept"* ]] || return 1
}

@test "warm workers check multiple apps and collect eligible rows in discovery order" {
    local i id
    for i in {0..32}; do
        id="org.example.App$i"
        if [[ $i -eq 8 ]]; then id=com.apple.Safari; fi
        create_test_app_bundle "$HOME/Applications/App$i.app" "$id" "App$i"
    done
    run /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }
# One slot makes every launch observable. At eight apps per job, 33 need five jobs.
get_optimal_parallel_jobs() { printf '1\n'; }
workers=0
mole_wait_for_any_worker() {
    workers=$((workers + 1))
    results_dir="$metadata_worker_output_dir"
    printf -v "$1" '%s' "$2"
    wait "$2"
}
cache_source="$HOME/cache"
discovered_file="$HOME/discovered"
cached_rows_file="$HOME/cached"
uncached_rows_file="$HOME/uncached"
scan_raw_file="$HOME/rows"
app_data_tuples=() metadata_worker_outputs=() metadata_worker_pids=()
: > "$uncached_rows_file"
for i in {0..32}; do
    app="$HOME/Applications/App$i.app"
    printf '%s|123|4|0|0|org.example.Stale|App%s|%s\n' "$app" "$i" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" >> "$cache_source"
    printf '%s|App%s|123\n' "$app" "$i" >> "$discovered_file"
    [[ $i -eq 8 ]] || printf '%s|App%s|org.example.App%s|123|4\n' "$app" "$i" "$i" >> "$HOME/expected"
done
_scan_partition_cache
diff -u "$HOME/expected" "$scan_raw_file" || exit 1
[[ $workers -eq 5 ]] || { echo "workers=$workers for 33 apps"; exit 1; }
[[ ! -e "$results_dir" ]] || { echo "warm results left behind"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "warm metadata cleanup removes a partial batch after 128 results" {
    run /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
dir=$(create_temp_dir)
metadata_worker_output_dir="$dir"
metadata_worker_pids=() metadata_worker_outputs=()
for i in {0..129}; do
    metadata_worker_outputs+=("$dir/warm.$i")
    : > "$dir/warm.$i"
done
removals=0
rm() { removals=$((removals + 1)); command rm "$@"; }
_scan_stop_metadata_workers
[[ ! -d "$dir" ]] || exit 1
[[ $removals -eq 2 ]] || { echo "rm calls=$removals for 130 results"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "uninstall scan TERM drains warm workers and removes their temporary results" {
    run /bin/bash <<'EOF'
set -euo pipefail
export TMPDIR="$HOME/tmp/"
mkdir -p "$TMPDIR"
source "$PROJECT_ROOT/bin/uninstall.sh"
# Exercise the scan's own cleanup without the process-wide fallback.
trap - EXIT
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }
pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
get_optimal_parallel_jobs() { printf '2\n'; }
mkdir -p "$MOLE_UNINSTALL_META_CACHE_DIR"
for name in {1..17}; do
    app="$HOME/Applications/$name.app"
    mkdir -p "$app/Contents"
    printf '%s|%s|4|1000000000|1000000000|com.example.App|%s|%s\n' \
        "$app" "$(get_file_mtime "$app")" "$name" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" >> "$MOLE_UNINSTALL_META_CACHE_FILE"
done
uninstall_resolve_eligible_bundle_id() {
    [[ ! -s "$metadata_worker_output_dir/warm.0" ]] || sleep 0.2
    printf 'com.example.App\n'
}
mole_wait_for_any_worker() {
    shift
    # Interrupt after a worker has written its first result.
    for _ in {1..100}; do
        [[ ! -s "$metadata_worker_output_dir/warm.0" ]] || break
        sleep 0.01
    done
    [[ -s "$metadata_worker_output_dir/warm.0" ]] || exit 1
    printf '%s\n' "$@" > "$HOME/warm-pids"
    [[ -d "$metadata_worker_output_dir" ]] || return 1
    printf '%s\n' "$metadata_worker_output_dir" > "$HOME/warm-dir"
    printf 'termination-injected\n'
    kill -TERM "$$"
}
scan_applications
EOF
    [ "$status" -eq 143 ]
    [[ "$output" == *'termination-injected'* ]] || return 1
    [ -s "$HOME/warm-pids" ]
    while IFS= read -r worker_pid; do
        ! kill -0 "$worker_pid" 2>/dev/null || return 1
    done < "$HOME/warm-pids"
    [ -s "$HOME/warm-dir" ]
    [ ! -d "$(cat "$HOME/warm-dir")" ]
    run find "$HOME/tmp" -name 'warm.*'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "parallel warm uninstall validation excludes protected and nested background bundles" {
    create_test_app_bundle "$HOME/Applications/Allowed.app" org.example.Allowed Allowed
    create_test_app_bundle "$HOME/Applications/Protected.app" com.apple.Safari Protected
    create_test_app_bundle "$HOME/Applications/Vendor/Nested.app" org.example.Nested Nested true
    create_test_app_bundle "$HOME/Applications/Changed.app" org.example.Current Changed
    run /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }
pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
mkdir -p "$MOLE_UNINSTALL_META_CACHE_DIR"
for relative in Allowed.app Protected.app Vendor/Nested.app Changed.app; do
    app="$HOME/Applications/$relative"
    printf '%s|%s|4|1000000000|1000000000|org.example.Cached|%s|%s\n' \
        "$app" "$(get_file_mtime "$app")" "${relative##*/}" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" >> "$MOLE_UNINSTALL_META_CACHE_FILE"
done
result=$(scan_applications)
rows=$(cat "$result")
[[ $(wc -l < "$result" | tr -d ' ') == 2 ]] || exit 1
[[ "$rows" == *'org.example.Allowed'* && "$rows" == *'org.example.Current'* ]] || exit 1
[[ "$rows" != *'Protected.app'* && "$rows" != *'Nested.app'* && "$rows" != *'org.example.Cached'* ]] || exit 1
printf 'current-eligible-bundles-only\n'
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"current-eligible-bundles-only"* ]] || return 1
}

@test "warm scan results do not follow preplaced shared-temp sidecar symlinks" {
    run /bin/bash <<'EOF'
set -euo pipefail
export TMPDIR="$HOME/shared-tmp/"
mkdir -p "$TMPDIR"
chmod 1777 "$TMPDIR"
source "$PROJECT_ROOT/bin/uninstall.sh"
temp_file=$(create_temp_file)
scan_raw_file="${temp_file}.scan"
cache_source="$HOME/cache"
discovered_file="$HOME/discovered"
cached_rows_file="$HOME/cached"
uncached_rows_file="$HOME/uncached"
app_data_tuples=() metadata_worker_outputs=() metadata_worker_pids=()
printf 'original\n' > "$HOME/victim"
ln -s "$HOME/victim" "${scan_raw_file}.warm.0"
printf '%s|123|4|0|0|org.example.App|App|%s\n' "$HOME/App.app" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" > "$cache_source"
printf '%s|App|123\n' "$HOME/App.app" > "$discovered_file"
: > "$scan_raw_file"
: > "$cached_rows_file"
: > "$uncached_rows_file"
uninstall_resolve_eligible_bundle_id() {
    if [[ -n "${metadata_worker_output_dir:-}" ]]; then
        [[ $("$STAT_BSD" -f%Lp "$metadata_worker_output_dir") == 700 ]] || return 1
    fi
    printf 'org.example.App\n'
}
_scan_partition_cache
[[ $(cat "$HOME/victim") == original ]] || { printf 'symlink target was modified\n'; exit 1; }
[[ $(cat "$scan_raw_file") == "$HOME/App.app|App|org.example.App|123|4" ]] || exit 1
printf 'shared-temp-target-preserved real-row-collected\n'
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *'shared-temp-target-preserved real-row-collected'* ]] || return 1
}

@test "list and direct uninstall discard inventory sidecars on success and load failure" {
    run /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
log_operation_session_start() { :; }
hide_cursor() { :; }
show_cursor() { :; }
uninstall_abort() { :; }
is_homebrew_available() { return 1; }
scan_applications() {
    printf 'fixture\n' > "$HOME/list"
    printf 'snapshot\n' > "$HOME/list.inventory"
    printf '%s\n' "$HOME/list"
}
load_applications() {
    printf '%s\n' "$mode" >> "$HOME/loaded"
    apps_data=()
    [[ "$mode" != *failure ]]
}
match_apps_by_name() { selected_apps=(); }
for mode in list-success list-failure direct-unmatched direct-failure; do
    rc=0
    if [[ "$mode" == list-* ]]; then
        main --list || rc=$?
    else
        main Missing || rc=$?
    fi
    [[ ! -e "$HOME/list" && ! -e "$HOME/list.inventory" ]] || { printf 'scan files remain for %s\n' "$mode"; exit 1; }
    if [[ "$mode" == list-success ]]; then
        [[ $rc == 0 ]] || exit 1
    else
        [[ $rc == 1 ]] || exit 1
    fi
done
[[ $(wc -l < "$HOME/loaded" | tr -d ' ') == 4 ]] || exit 1
printf 'four-consumers-cleaned\n'
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *'four-consumers-cleaned'* ]] || return 1
}

@test "interrupted detached metadata refresh drains workers and removes its own scratch files" {
    run /bin/bash <<'EOF'
set -euo pipefail
export TMPDIR="$HOME/refresh-tmp/"
mkdir -p "$TMPDIR"
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
mkdir -p "$MOLE_UNINSTALL_META_CACHE_DIR" "$HOME/First.app" "$HOME/Second.app" "$HOME/Next.app"
printf 'original-cache\n' > "$MOLE_UNINSTALL_META_CACHE_FILE"
for name in First Second Next; do
    printf '%s|1|org.example.App|%s|%s\n' "$HOME/$name.app" "$name" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" >> "$HOME/refresh"
done
get_optimal_parallel_jobs() { printf '2\n'; }
run_with_timeout() { printf '(null)\n'; }
get_path_size_kb() { printf '%s\n' "$1" >> "$HOME/sized"; printf '4\n'; }
disown() { :; }
mole_wait_for_any_worker() {
    for _ in {1..100}; do
        [[ -s "${updates_file}.1" && -s "${updates_file}.2" ]] && break
        sleep 0.01
    done
    [[ -s "${updates_file}.1" && -s "${updates_file}.2" ]] || return 1
    printf '%s\n' "$updates_file" > "$HOME/updates-path"
    printf '%s\n' "${worker_pids[@]}" > "$HOME/refresh-pids"
    return 130
}
start_uninstall_metadata_refresh "$HOME/refresh" || exit 1
rc=0
wait "$!" || rc=$?
[[ $rc == 130 && -s "$HOME/updates-path" ]] || { printf 'refresh did not reach injected interruption, status %s\n' "$rc"; exit 1; }
updates=$(cat "$HOME/updates-path")
[[ ! -e "$updates" && ! -e "$updates.1" && ! -e "$updates.2" && ! -e "$HOME/refresh" ]] || { printf 'interrupted refresh scratch remains\n'; exit 1; }
[[ $(cat "$MOLE_UNINSTALL_META_CACHE_FILE") == original-cache ]] || exit 1
[[ $(wc -l < "$HOME/sized" | tr -d ' ') == 2 ]] || exit 1
while IFS= read -r pid; do
    ! kill -0 "$pid" 2>/dev/null || exit 1
done < "$HOME/refresh-pids"
printf 'refresh-interruption-cleaned no-later-row\n'
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *'refresh-interruption-cleaned no-later-row'* ]] || return 1
}

@test "detached metadata refresh writes debug lines to the session log users send" {
    # A script file, not stdin: the detached refresh forks while bash is still
    # reading its own script, and a shared stdin offset would truncate it.
    cat > "$HOME/refresh-debug.sh" <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
trap - EXIT INT TERM
export MO_DEBUG=1
mkdir -p "$MOLE_UNINSTALL_META_CACHE_DIR" "$HOME/First.app"
printf 'original-cache\n' > "$MOLE_UNINSTALL_META_CACHE_FILE"
chmod 444 "$MOLE_UNINSTALL_META_CACHE_FILE"
printf '%s|1|org.example.App|First|%s\n' "$HOME/First.app" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" > "$HOME/refresh"
disown() { :; }
start_uninstall_metadata_refresh "$HOME/refresh" || exit 1
wait "$!" || true
grep -q 'metadata-refresh\] Cache file not writable' "$HOME/Library/Logs/mole/mole_debug_session.log" || { printf 'refresh debug line missing from session log\n'; exit 1; }
[[ ! -e "$HOME/.config/mole/mole_debug_session.log" ]] || { printf 'refresh debug line went to the config dir\n'; exit 1; }
printf 'refresh-debug-in-session-log\n'
EOF
    run /bin/bash "$HOME/refresh-debug.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *'refresh-debug-in-session-log'* ]] || return 1
}

@test "first uninstall inventory snapshot matches live discovery and preserves its generation" {
    create_test_app_bundle "$HOME/Applications/Test.app" com.example.Test Test
    run /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/uninstall.sh"
uninstall_print_app_search_dirs() { printf '%s\n' "$HOME/Applications"; }
pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_quick_app_size_kb() { printf '4\n'; }
result=$(scan_applications)
snapshot=$(uninstall_app_inventory_fingerprint "$result.inventory")
live=$(uninstall_app_inventory_fingerprint)
[[ -n "$snapshot" && "$snapshot" == "$live" ]] || exit 1
touch -t 202001010000 "$HOME/Applications/Test.app/Contents/Info.plist"
changed=$(uninstall_app_inventory_fingerprint)
[[ "$changed" != "$snapshot" ]] || exit 1
[[ $(uninstall_app_inventory_fingerprint "$result.inventory") == "$snapshot" ]] || exit 1
printf 'inventory-shared generation-preserved\n'
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"inventory-shared generation-preserved"* ]] || return 1
}

@test "scan_applications: Pass 2 tolerates empty app_data_tuples on /bin/bash 3.2 (#863)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	mkdir -p "$apps_root/TestApp.app/Contents"
	: > "$apps_root/TestApp.app/Contents/Info.plist"

	# Seed the warm metadata cache so that the one discovered app
	# (TestApp.app) is a cache hit: matching mtime, non-empty bundle id
	# and display name, plus a matching language signature, are the conditions
	# the awk classifier and
	# use_cached_scan_metadata require for the cached branch to "stick".
	app_mtime="$(/usr/bin/stat -f %m "$apps_root/TestApp.app")"
	done_marker="$HOME/scan.done"

	# The bug not only emits "unbound variable"; the spinner subshell can
	# keep running after the parent script errors out. The user-visible
	# symptom is exactly "scanning forever". Mirror the marker-file watchdog
	# from the #722 hang test (uninstall.bats: "uninstall_persist_cache_file
	# does not hang...") so a regression surfaces as HANG rather than blocking
	# the whole bats run.
	(
		env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
			MOLE_TEST_NO_AUTH=1 \
			APPS_ROOT="$apps_root" APP_MTIME="$app_mtime" SRC_PATH="$src" \
			/bin/bash --noprofile --norc <<'EOF' > "$HOME/scan.out" 2> "$HOME/scan.err"
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

# Seed the production cache schema after sourcing so the language signature
# exactly matches the preference snapshot used by this scan.
mkdir -p "$MOLE_UNINSTALL_META_CACHE_DIR"
now=$(date +%s)
printf '%s|%s|4|%s|%s|com.test.TestApp|TestApp|%s\n' \
	"$APPS_ROOT/TestApp.app" "$APP_MTIME" "$now" "$now" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" \
	> "$MOLE_UNINSTALL_META_CACHE_FILE"

# Skip the real pkgutil receipt scan: it walks every package on the host and
# can take longer than this test's watchdog on machines with large receipt
# databases. The regression under test is the empty app_data_tuples guard.
pkg_receipt_nonstandard_app_paths() { return 0; }

# Restrict the discovered search dirs to our sandboxed Applications folder
# so scan_applications does not pick up real /Applications and dilute the
# all-cached condition we are exercising.
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }

# Bundle-id resolution would otherwise call /usr/bin/mdls and reject our
# placeholder Info.plist. The cached branch only needs an echo-through here.
uninstall_resolve_eligible_bundle_id() { printf '%s\n' "${2:-${1##*/}}"; }
uninstall_resolve_display_name() {
	: > "$HOME/name-resolved"
	printf 'TestApp\n'
}

# A fully warm row must not start a writer that can outlive this test's HOME.
start_uninstall_metadata_refresh() {
	[[ ! -s "$1" ]] || : > "$HOME/refresh-requested"
}

scan_applications > /dev/null
[[ ! -e "$HOME/name-resolved" ]] || exit 2
: > "$HOME/warm-scan-passed"
EOF
		: > "$done_marker"
	) &
	bgpid=$!

	# Poll for completion marker for up to ~5s.
	for _ in $(seq 1 50); do
		[[ -e "$done_marker" ]] && break
		sleep 0.1
	done

	status_msg=""
	if [[ ! -e "$done_marker" ]]; then
		kill -TERM "$bgpid" 2> /dev/null || true
		# Reap the orphaned spinner subshell so it does not leak into the
		# next test or the rest of the run.
		pkill -P "$bgpid" 2> /dev/null || true
		status_msg="HANG"
	fi
	wait "$bgpid" 2> /dev/null || true

	[[ -z "$status_msg" ]] || {
		echo "scan_applications hung, Pass 2 guard regressed" >&2
		echo "stderr captured:" >&2
		cat "$HOME/scan.err" >&2 2> /dev/null || true
		false
	}
	[ -e "$HOME/warm-scan-passed" ] || return 1
	[ ! -e "$HOME/refresh-requested" ] || return 1
	# Use `run` + status check rather than bare `! grep`: bats SC2314 rejects
	# a trailing `!` because earlier bats versions ignored it. `run` records
	# the inverted status explicitly so the assertion is portable.
	run grep -q 'unbound variable' "$HOME/scan.err"
	[ "$status" -ne 0 ]
}

@test "scan_applications refreshes only a cached localized name when AppleLanguages changes (#1520)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	app_path="$apps_root/VideoFusion-macOS.app"
	create_test_app_bundle "$app_path" "com.example.VideoFusion" "VideoFusion-macOS"
	/usr/libexec/PlistBuddy -c "Add :CFBundleDevelopmentRegion string en" \
		"$app_path/Contents/Info.plist"
	mkdir -p "$app_path/Contents/Resources/en.lproj"
	printf '"CFBundleDisplayName" = "VideoFusion";\n' \
		> "$app_path/Contents/Resources/en.lproj/InfoPlist.strings"
	app_mtime="$(/usr/bin/stat -f %m "$app_path")"

	bin_dir="$HOME/bin"
	mkdir -p "$bin_dir"
	cat > "$bin_dir/defaults" <<'EOF'
#!/bin/sh
printf '(\n    "en-CN",\n    "zh-Hans-CN"\n)\n'
EOF
	chmod +x "$bin_dir/defaults"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$bin_dir:$PATH" \
		MOLE_TEST_NO_AUTH=1 MO_DEBUG=1 APPS_ROOT="$apps_root" APP_PATH="$app_path" \
		APP_MTIME="$app_mtime" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$SRC_PATH"

uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }
pkg_receipt_nonstandard_app_paths() { return 0; }
uninstall_quick_app_size_kb() { printf '0\n'; }
uninstall_inline_du_size_kb() { printf '0\n'; }
start_uninstall_metadata_refresh() { :; }

mkdir -p "$MOLE_UNINSTALL_META_CACHE_DIR"
printf '%s|%s|4096|1700000000|1700000001|com.example.VideoFusion|剪映专业版|old-language-signature\n' \
	"$APP_PATH" "$APP_MTIME" > "$MOLE_UNINSTALL_META_CACHE_FILE"

apps_file=$(scan_applications)
result=$(cat "$apps_file")
[[ "$result" == *"|$APP_PATH|VideoFusion|com.example.VideoFusion|4.2MB|"* ]] || {
	printf 'unexpected scan result: %s\n' "$result" >&2
	exit 1
}
[[ "$result" != *"剪映专业版"* ]] || exit 2

IFS='|' read -r cached_path cached_mtime cached_size cached_epoch cached_updated \
	cached_bundle cached_name cached_language < "$MOLE_UNINSTALL_META_CACHE_FILE"
[[ "$cached_path" == "$APP_PATH" ]] || exit 3
[[ "$cached_mtime" == "$APP_MTIME" ]] || exit 4
[[ "$cached_size" == "4096" ]] || exit 5
[[ "$cached_epoch" == "1700000000" ]] || exit 6
[[ "$cached_updated" == "1700000001" ]] || exit 7
[[ "$cached_bundle" == "com.example.VideoFusion" ]] || exit 8
[[ "$cached_name" == "VideoFusion" ]] || exit 9
[[ -n "$cached_language" && "$cached_language" != "old-language-signature" ]] || exit 10
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
    [[ "$output" == *"Uninstall finalization: metadata refresh begin"*"Uninstall finalization: metadata refresh launched"*"Uninstall finalization: spinner stopped"* ]] || { echo "$output"; return 1; }

}

@test "app discovery treats the app suffix case-insensitively without admitting nested bundles" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	mkdir -p \
		"$apps_root/Upper.APP" \
		"$apps_root/Mixed.App" \
		"$apps_root/Lower.app" \
		"$apps_root/Receipt.APP" \
		"$apps_root/Outer.APP/Nested.app"
	find "$apps_root" -iname '*.app' -exec env TZ=UTC /usr/bin/touch -t 197001010000.01 {} +

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		APPS_ROOT="$apps_root" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$SRC_PATH"

uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }
pkg_receipt_nonstandard_app_paths() { printf '%s\n' "$APPS_ROOT/Receipt.APP"; }

discovered_file="$HOME/discovered"
scan_inventory_file="$HOME/inventory"
: > "$discovered_file"
: > "$scan_inventory_file"
_scan_discover_apps
cat "$discovered_file"
EOF

	[ "$status" -eq 0 ] || return 1
	[ "$(printf '%s\n' "$output" | grep -cF "$apps_root/Upper.APP|Upper|1")" -eq 1 ] || return 1
	[ "$(printf '%s\n' "$output" | grep -cF "$apps_root/Mixed.App|Mixed|1")" -eq 1 ] || return 1
	[ "$(printf '%s\n' "$output" | grep -cF "$apps_root/Lower.app|Lower|1")" -eq 1 ] || return 1
	[ "$(printf '%s\n' "$output" | grep -cF "$apps_root/Receipt.APP|Receipt|1")" -eq 1 ] || return 1
	[[ "$output" != *"Outer.APP/Nested.app"* ]]
}

@test "bundle dedupe ranks direct mixed-case app paths before user copies" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$SRC_PATH"

scan_raw_file="$HOME/raw"
printf '%s\n' \
	"$HOME/Applications/Shared.APP|Shared|com.example.shared|1|1" \
	"/Applications/Shared.APP|Shared|com.example.shared|1|1" \
	> "$scan_raw_file"

_scan_dedupe_bundle_ids
cat "$scan_raw_file"
EOF

	[ "$status" -eq 0 ] || return 1
	[ "$(printf '%s\n' "$output" | grep -cF 'com.example.shared')" -eq 1 ] || return 1
	[[ "$output" == "/Applications/Shared.APP|Shared|com.example.shared|1|1" ]]
}

@test "scan_applications surfaces inline physical app size before deferred refresh (#1126)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	app_path="$apps_root/SizedApp.app"
	create_test_app_bundle "$app_path" "com.example.SizedApp" "SizedApp"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" \
		MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=0 \
		MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }
mdls() {
    if [[ "${2:-}" == "kMDItemPhysicalSize" ]]; then
        printf '4096000\n'
        return 0
    fi
    printf '(null)\n'
}

apps_file=$(scan_applications)
cat "$apps_file"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"|$app_path|SizedApp|com.example.SizedApp|4.1MB|"* ]] || return 1
	[[ "$output" == *"|4000" ]]
}

@test "uninstall metadata cache version invalidates stale snapshots" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$SRC_PATH"
[[ "$MOLE_UNINSTALL_META_CACHE_FILE" == */uninstall_app_metadata_v7 ]]
EOF

	[ "$status" -eq 0 ]
}

@test "scan_applications falls back to bounded du when the quick mdls size probe misses" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	app_path="$apps_root/DuApp.app"
	create_test_app_bundle "$app_path" "com.example.DuApp" "DuApp"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" \
		MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=0 \
		MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 \
		MOLE_UNINSTALL_INLINE_DU_SIZE_TIMEOUT_SEC=0 \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }
# Spotlight has not indexed the freshly installed app yet.
mdls() { printf '(null)\n'; }
du() { printf '2048\t/mocked\n'; }

apps_file=$(scan_applications)
cat "$apps_file"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"|$app_path|DuApp|com.example.DuApp|2.1MB|"* ]] || return 1
	[[ "$output" == *"|2048" ]]
}

@test "scan_applications keeps the fast path when cold rows exceed the du fallback cap" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	app_path="$apps_root/CapApp.app"
	create_test_app_bundle "$app_path" "com.example.CapApp" "CapApp"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" \
		MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=0 \
		MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 \
		MOLE_UNINSTALL_INLINE_DU_SIZE_TIMEOUT_SEC=0 \
		MOLE_UNINSTALL_INLINE_DU_MAX_COLD_ROWS=0 \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }
mdls() { printf '(null)\n'; }
du() { printf '2048\t/mocked\n'; }

apps_file=$(scan_applications)
cat "$apps_file"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"|$app_path|CapApp|com.example.CapApp|--|"* ]] || return 1
	[[ "$output" == *"|0" ]]
}

@test "scan_applications includes Artpaper's two-segment bundle id (#861)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	app_path="$apps_root/Artpaper.app"
	mkdir -p "$app_path/Contents"
	cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>andriiliakh.Artpaper</string>
    <key>CFBundleName</key>
    <string>Artpaper</string>
</dict>
</plist>
PLIST

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }

apps_file=$(scan_applications)
cat "$apps_file"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"|$app_path|Artpaper|andriiliakh.Artpaper|"* ]]
}

@test "scan_applications includes top-level background apps but excludes nested helpers (#970/#1265)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	onedrive_app="$apps_root/OneDrive.app"
	betterdisplay_app="$apps_root/BetterDisplay.app"
	nested_helper="$apps_root/Vendor/Helper.app"
	create_test_app_bundle "$onedrive_app" "com.microsoft.OneDrive-mac" "OneDrive" true
	create_test_app_bundle "$betterdisplay_app" "pro.betterdisplay.BetterDisplay" "BetterDisplay" true
	create_test_app_bundle "$nested_helper" "com.example.Helper" "Helper" true

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }

apps_file=$(scan_applications)
cat "$apps_file"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"|$onedrive_app|OneDrive|com.microsoft.OneDrive-mac|"* ]] || return 1
	[[ "$output" == *"|$betterdisplay_app|BetterDisplay|pro.betterdisplay.BetterDisplay|"* ]] || return 1
	[[ "$output" != *"|$nested_helper|Helper|com.example.Helper|"* ]] || return 1
}

@test "scan_applications dedupes backup Applications clones by bundle id (#975)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	backup_root="$HOME/BackupClone/Applications"
	local_app="$apps_root/Dupe.app"
	backup_app="$backup_root/Dupe.app"
	create_test_app_bundle "$local_app" "com.example.Dupe" "Dupe"
	create_test_app_bundle "$backup_app" "com.example.Dupe" "Dupe"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" BACKUP_ROOT="$backup_root" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT" "$BACKUP_ROOT"; }

apps_file=$(scan_applications)
cat "$apps_file"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"|$local_app|Dupe|com.example.Dupe|"* ]] || return 1
	[[ "$output" != *"|$backup_app|Dupe|com.example.Dupe|"* ]]
}

@test "scan_applications folds hidden backup bundles into the visible app (#1791)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	live_app="$apps_root/Aegis.app"
	backup_one="$apps_root/.Aegis-backup-1.app"
	backup_two="$apps_root/.Aegis-backup-2.app"
	lone_hidden="$apps_root/.Solo.app"
	create_test_app_bundle "$backup_one" "com.example.Aegis" "Aegis"
	create_test_app_bundle "$live_app" "com.example.Aegis" "Aegis"
	create_test_app_bundle "$backup_two" "com.example.Aegis" "Aegis"
	create_test_app_bundle "$lone_hidden" "com.example.Solo" "Solo"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }

apps_file=$(scan_applications)
cat "$apps_file"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"|$live_app|Aegis|com.example.Aegis|"* ]] || return 1
	[[ "$output" != *"|$backup_one|"* ]] || return 1
	[[ "$output" != *"|$backup_two|"* ]] || return 1
	[[ "$output" == *"|$lone_hidden|Solo|com.example.Solo|"* ]]
}

@test "scan_applications keeps distinct installs sharing a bundle id (Xcode vs Xcode-beta)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	stable_app="$apps_root/Xcode.app"
	beta_app="$apps_root/Xcode-beta.app"
	create_test_app_bundle "$stable_app" "com.apple.dt.Xcode" "Xcode"
	create_test_app_bundle "$beta_app" "com.apple.dt.Xcode" "Xcode"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }

apps_file=$(scan_applications)
cat "$apps_file"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"|$stable_app|"* ]] || return 1
	[[ "$output" == *"|$beta_app|"* ]]
}

@test "scan_applications keeps unique apps from backup Applications roots (#975)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	backup_root="$HOME/BackupClone/Applications"
	backup_app="$backup_root/OnlyThere.app"
	create_test_app_bundle "$backup_app" "com.example.OnlyThere" "OnlyThere"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 BACKUP_ROOT="$backup_root" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$BACKUP_ROOT"; }

apps_file=$(scan_applications)
cat "$apps_file"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"|$backup_app|OnlyThere|com.example.OnlyThere|"* ]]
}

@test "scan_applications keeps original rows when dedupe pass fails (#975)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

scan_raw_file="$HOME/scan.raw"
printf '%s\n' "$HOME/Applications/Keep.app|Keep|com.example.Keep|1" > "$scan_raw_file"

awk() { return 2; }

_scan_dedupe_bundle_ids
cat "$scan_raw_file"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == "$HOME/Applications/Keep.app|Keep|com.example.Keep|1" ]]
}

@test "scan_applications ignores PATH stat shims (#865)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	app_path="$apps_root/Plain.app"
	mkdir -p "$app_path/Contents"
	cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.example.Plain</string>
    <key>CFBundleName</key>
    <string>Plain</string>
</dict>
</plist>
PLIST

	stub_dir="$HOME/stub-bin"
	mkdir -p "$stub_dir"
	cat > "$stub_dir/stat" <<'SH'
#!/bin/sh
exit 64
SH
	chmod +x "$stub_dir/stat"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" \
		PATH="$stub_dir:$PATH" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# shellcheck source=/dev/null
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }

apps_file=$(scan_applications)
cat "$apps_file"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"|$app_path|Plain|com.example.Plain|"* ]]
}

@test "receipt discovery survives its first candidate on /bin/bash 3.2 (#1354)" {
	# An earlier dedupe loop ran over "${seen_apps[@]}" while the array
	# was still empty for the first candidate; bash 3.2 under set -u
	# aborts that expansion, the scan subshell died, and the uninstall
	# spinner span forever. The candidate prefixes are fixed system paths,
	# so the harness rewrites them into the test HOME (same pattern as
	# sourceable_uninstall_sh) and leaves the scan untouched.
	local mock_bin="$HOME/mock-pkgutil"
	mkdir -p "$mock_bin" "$HOME/usr-local/Example.app/Contents"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.tool\n' ;;
    --files) printf '${HOME#/}/usr-local/Example.app/Contents/Info.plist\n' ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"

	# The copy must rename the load guard too: common.sh already sourced the
	# real file, and the readonly guard would silently keep the original
	# function, turning this test into a no-op against the wrong code.
	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_DISABLE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_test.sh"

rc=0
out=$(pkg_receipt_nonstandard_app_paths) || rc=$?
printf 'RC=%s OUT=%s\n' "$rc" "$out"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"unbound variable"* ]] || return 1
	[[ "$output" == *"RC=0 OUT=$HOME/usr-local/Example.app"* ]] || return 1
}

@test "receipt discovery preserves mixed-case app bundles in complete scans" {
	local mock_bin="$HOME/mock-pkgutil-mixed-app"
	mkdir -p "$mock_bin" \
		"$HOME/usr-local/Direct.APP" \
		"$HOME/usr-local/Nested.App/Contents"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.mixed-apps\n' ;;
    --files)
        printf '%s\n' \
            '${HOME#/}/usr-local/Direct.APP' \
            '${HOME#/}/usr-local/Nested.App/Contents/Info.plist'
        ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"

	# Redirect the fixed production prefix into the isolated HOME while keeping
	# the real mixed-case parser and complete-scan contract under test.
	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_MIXED_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_mixed_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_DISABLE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_mixed_test.sh"

pkg_receipt_nonstandard_app_paths --require-complete
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"$HOME/usr-local/Direct.APP"* ]] || return 1
	[[ "$output" == *"$HOME/usr-local/Nested.App"* ]] || return 1
}

@test "a newly installed receipt invalidates the cached complete answer" {
	# uninstall reads a complete receipt answer as proof that no other install
	# owns an app's leftovers. A TTL alone cannot carry that proof: a sibling
	# packaged after the cache was written stays invisible for up to an hour,
	# and the shared-bundle-id guard then clears leftovers the survivor needs.
	# The cache is keyed by the receipt list, so installing anything busts it.
	local mock_bin="$HOME/mock-pkgutil-cache"
	local pkgs_file="$HOME/receipt-pkgs.txt"
	mkdir -p "$mock_bin" \
		"$HOME/usr-local/First.app/Contents" \
		"$HOME/usr-local/Second.app/Contents"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) cat "$pkgs_file" ;;
    --files)
        case "\$2" in
            com.example.first) printf '${HOME#/}/usr-local/First.app/Contents/Info.plist\n' ;;
            com.example.second) printf '${HOME#/}/usr-local/Second.app/Contents/Info.plist\n' ;;
        esac
        ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"
	printf 'com.example.first\n' > "$pkgs_file"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_cache_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PKGS_FILE="$pkgs_file" \
		PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/receipt-cache" \
		/bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_cache_test.sh"

receipt_stage=first
receipt_failure() {
    local rc=$?
    [[ $rc -eq 0 ]] && return 0
    printf 'RECEIPT stage=%s rc=%s seconds=%s timeout=%s perl=%s list_budget=%s scan_budget=%s\n' \
        "$receipt_stage" "$rc" "$SECONDS" "${MO_TIMEOUT_BIN:-}" "${MO_TIMEOUT_PERL_BIN:-}" \
        "${MOLE_PKG_RECEIPT_LIST_TIMEOUT:-3}" "${MOLE_PKG_RECEIPT_SCAN_TIMEOUT:-8}" >&2
}
trap receipt_failure EXIT
first=$(pkg_receipt_nonstandard_app_paths --require-complete)
# Same receipts: the cache may answer, and must still answer correctly.
receipt_stage=warm
warm=$(pkg_receipt_nonstandard_app_paths --require-complete)
# A second package lands. The cached answer is now incomplete.
printf 'com.example.first\ncom.example.second\n' > "$PKGS_FILE"
receipt_stage=after
after=$(pkg_receipt_nonstandard_app_paths --require-complete)
printf 'FIRST=[%s]\nWARM=[%s]\nAFTER=[%s]\n' \
    "$(printf '%s' "$first" | tr '\n' ' ')" \
    "$(printf '%s' "$warm" | tr '\n' ' ')" \
    "$(printf '%s' "$after" | tr '\n' ' ')"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"FIRST=[$HOME/usr-local/First.app]"* ]] || return 1
	[[ "$output" == *"WARM=[$HOME/usr-local/First.app]"* ]] || return 1
	# The whole point: the newly packaged sibling must appear immediately.
	[[ "$output" == *"AFTER=[$HOME/usr-local/First.app $HOME/usr-local/Second.app]"* ]] || return 1
}

@test "a receipt cache stamped in the future is rebuilt, a recent one answers" {
	local mock_bin="$HOME/mock-pkgutil-clock"
	local files_file="$HOME/receipt-clock-files.txt"
	mkdir -p "$mock_bin" "$HOME/usr-local/Old.app/Contents" "$HOME/usr-local/New.app/Contents"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.tool\n' ;;
    --files) cat "$files_file" ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"
	printf '%s\n' "${HOME#/}/usr-local/Old.app/Contents/Info.plist" > "$files_file"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_clock_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" FILES_FILE="$files_file" \
		PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/receipt-cache" \
		MOLE_PKG_RECEIPT_DB_DIR="$HOME/no-receipt-db" \
		/bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_clock_test.sh"

first=$(pkg_receipt_nonstandard_app_paths --require-complete)
# The receipts did not change, so only the clock decides whether the cache answers.
printf '%s\n' "${HOME#/}/usr-local/New.app/Contents/Info.plist" > "$FILES_FILE"
recent=$(pkg_receipt_nonstandard_app_paths --require-complete)
touch -t "$(date -v+1d +%Y%m%d%H%M)" "$HOME/receipt-cache"
future=$(pkg_receipt_nonstandard_app_paths --require-complete)
printf 'FIRST=[%s]\nRECENT=[%s]\nFUTURE=[%s]\n' "$first" "$recent" "$future"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"FIRST=[$HOME/usr-local/Old.app]"* ]] || return 1
	[[ "$output" == *"RECENT=[$HOME/usr-local/Old.app]"* ]] || return 1
	[[ "$output" == *"FUTURE=[$HOME/usr-local/New.app]"* ]] || return 1
}

@test "a reinstalled receipt with the same package id invalidates the cached answer" {
	# Upgrading or reinstalling keeps the package id, so the receipt list alone
	# cannot tell the cache it is stale. The installer rewrites that receipt's
	# plist, and its mtime is part of the key.
	local mock_bin="$HOME/mock-pkgutil-reinstall"
	local files_file="$HOME/receipt-files.txt"
	local receipts_dir="$HOME/receipts-db"
	mkdir -p "$mock_bin" "$receipts_dir" \
		"$HOME/usr-local/Old.app/Contents" \
		"$HOME/usr-local/New.app/Contents"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.tool\n' ;;
    --files) cat "$files_file" ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"
	printf '%s\n' "${HOME#/}/usr-local/Old.app/Contents/Info.plist" > "$files_file"
	touch -t 202601010000 "$receipts_dir/com.example.tool.plist"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_reinstall_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" FILES_FILE="$files_file" RECEIPTS_DIR="$receipts_dir" \
		PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/receipt-cache" \
		MOLE_PKG_RECEIPT_DB_DIR="$receipts_dir" \
		/bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_reinstall_test.sh"
first=$(pkg_receipt_nonstandard_app_paths --require-complete)
# The upgrade installs the app at a new path under the same package id.
printf '%s\n' "${HOME#/}/usr-local/New.app/Contents/Info.plist" > "$FILES_FILE"
touch -t 202601020000 "$RECEIPTS_DIR/com.example.tool.plist"
after=$(pkg_receipt_nonstandard_app_paths --require-complete)
printf 'FIRST=[%s]\nAFTER=[%s]\n' "$(printf '%s' "$first" | tr '\n' ' ')" "$(printf '%s' "$after" | tr '\n' ' ')"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"FIRST=[$HOME/usr-local/Old.app]"* ]] || return 1
	[[ "$output" == *"AFTER=[$HOME/usr-local/New.app]"* ]] || return 1
}

@test "cold receipt listings overlap and merge every app exactly once" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/cache" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
MO_TIMEOUT_BIN=gtimeout
run_with_timeout() {
    shift
    # Multi-receipt calls must stay interruptible even with gtimeout installed.
    if [[ $2 == --files && $# -gt 3 && -n "$MO_TIMEOUT_BIN" ]]; then return 1; fi
    "$@"
}
pkgutil() {
    if [[ $1 == --pkgs ]]; then
        printf '%s\n' com.apple.ignore com.example.{1..9}
        return
    fi
    while (( $# )); do
        [[ $# -ge 2 && $1 == --files && $2 == com.example.[1-9] ]] || return 1
        list_receipt "${2##*.}" || return 1
        shift 2
        (( $# == 0 )) || printf '\n\n'
    done
}
list_receipt() {
    local n=$1 attempt
    printf '%s\n' "$n" >> "$HOME/listed"
    if [[ $n == 1 ]]; then
        # Require overlap without asserting a machine-dependent speedup.
        for ((attempt = 0; attempt < 150; attempt++)); do
            [[ ! -f "$HOME/second" ]] || break
            sleep 0.02
        done
        [[ -f "$HOME/second" ]] || return 1
    elif [[ $n == 2 ]]; then
        : > "$HOME/second"
    fi
    printf 'opt/example/Shared.app/Contents/X\nopt/example/App%s.app' "$n"
}
pkg_receipt_nonstandard_app_paths --require-complete > /dev/null
sort "$HOME/listed"
sed 1d "$HOME/cache"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	local expected
	expected=$(printf '%s\n' {1..9} /opt/example/App{1..9}.app /opt/example/Shared.app)
	[ "$output" = "$expected" ]
}

@test "a late receipt failure rejects all strict results and leaves no cache" {
	mkdir -p "$HOME/usr-local/First.app" "$HOME/usr-local/Last.app"
	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/cache" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_test.sh"
run_with_timeout() { shift; "$@"; }
pkgutil() {
    if [[ $1 == --pkgs ]]; then
        printf '%s\n' com.example.{1..43}
        return
    fi
    # Reader 3 has already returned one batch when it gets 35, 39 and 43.
    # pkgutil can print both valid listings and fail the middle command.
    local rc=0
    while (( $# )); do
        [[ $# -ge 2 && $1 == --files ]] || return 1
        case "$2" in
            com.example.3|com.example.35) printf '%s\n' "${HOME#/}/usr-local/First.app/Contents/X" ;;
            com.example.39) rc=$failure ;;
            com.example.43) printf '%s\n' "${HOME#/}/usr-local/Last.app/Contents/X" ;;
        esac
        shift 2
    done
    return "$rc"
}
for failure in 1 124 130; do
    rc=0
    pkg_receipt_nonstandard_app_paths --require-complete > "$HOME/paths" || rc=$?
    [[ ! -s "$HOME/paths" && ! -e "$HOME/cache" ]] || exit 1
    printf '%s\n' "$rc"
done
# A signal also cancels a best-effort inventory.
rc=0
pkg_receipt_nonstandard_app_paths > "$HOME/paths" || rc=$?
[[ $rc == 130 && ! -s "$HOME/paths" && ! -e "$HOME/cache" ]] || exit 1
# Inventory can still show both apps, but cannot certify the scan.
failure=1
pkg_receipt_nonstandard_app_paths
[[ ! -e "$HOME/cache" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	local expected
	expected=$(printf '%s\n' 2 124 130 "$HOME/usr-local/First.app" "$HOME/usr-local/Last.app")
	[ "$output" = "$expected" ]
}

@test "a receipt reader stops when its collector exits even if the owner is alive" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
pkg_ids=(com.example.one)
readers=4 scan_deadline=0 require_complete=1 owner_pid=$$
pkgutil() { : > "$HOME/listed"; }
# Reap a short-lived process so the two liveness checks disagree.
true &
collector_pid=$!
wait "$collector_pid"
rc=0
(_mole_pkg_receipt_worker 0) > /dev/null || rc=$?
[[ $rc == 143 && ! -e "$HOME/listed" ]]
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "a receipt worker closing its pipe early cannot certify a scan" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/cache" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
run_with_timeout() { shift; "$@"; }
pkgutil() {
    if [[ "$1" == --pkgs ]]; then printf '%s\n' com.example.{1..4}; fi
}
_mole_pkg_receipt_worker() {
    if [[ $1 == 2 ]]; then
        printf '%s\n' "$HOME"
        return 1
    fi
    printf '\0%d\n' 0
}
rc=0
pkg_receipt_nonstandard_app_paths --require-complete > "$HOME/paths" || rc=$?
[[ ! -s "$HOME/paths" && ! -e "$HOME/cache" ]] || exit 1
pkg_receipt_nonstandard_app_paths > "$HOME/partial"
[[ ! -s "$HOME/partial" && ! -e "$HOME/cache" ]] || exit 1
printf 'RC=%s\n' "$rc"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[ "$output" = "RC=2" ]
}

@test "interrupting a receipt scan cannot cache a partial answer on Bash 3.2" {
	mkdir -p "$HOME/bin"
	cat > "$HOME/bin/pkgutil" << 'MOCK'
#!/bin/bash
case "$1" in
    --pkgs) printf 'com.example.%s\n' {1..8} ;;
    --files)
        # Interrupt after the first listing, while the second is pending.
        printf 'opt/example/First.app/Contents/X\n'
        [[ $3 == --files ]] || exit 1
        : > "$MARKER"
        sleep 1
        printf 'opt/example/Shared.app/Contents/X\n'
        ;;
esac
MOCK
	chmod +x "$HOME/bin/pkgutil"

	cat > "$HOME/scan.sh" << 'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
# Model the batch trap, which returns from the interrupted helper, and
# a caller that only records the signal and relies on the scan's status.
caught=0
trap 'caught=1; return 130' INT
trap 'caught=1' TERM
rc=0
pkg_receipt_nonstandard_app_paths --require-complete > "$HOME/out" || rc=$?
[[ ! -s "$HOME/out" && ! -e "$HOME/cache" ]] || exit 1
printf '%s %s\n' "$caught" "$rc"
SH

	# Use a separate session so the signal can never reach the test runner.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$HOME/bin:$PATH" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/cache" python3 - << 'PY'
import os, pathlib, signal, subprocess, time
home = pathlib.Path.home()
for sig in (signal.SIGINT, signal.SIGTERM):
    # A reader from the previous run may still be finishing its last listing.
    marker = home / sig.name
    env = dict(os.environ, MARKER=str(marker))
    with subprocess.Popen(["/bin/bash", home / "scan.sh"], env=env, start_new_session=True) as scan:
        deadline = time.monotonic() + 10
        while not marker.exists():
            if scan.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError("receipt listing did not start")
            time.sleep(0.01)
        os.killpg(scan.pid, sig)
        if scan.wait(timeout=10):
            raise RuntimeError(f"receipt scan returned {scan.returncode} on {sig.name}")
PY

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[ "$output" = $'1 130\n1 143' ] || { echo "$output"; return 1; }
}

@test "receipt scan cancellation and failures take precedence over timeouts in any reader order" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/cache" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
run_with_timeout() { shift; "$@"; }
pkgutil() {
    case "$1" in
        --pkgs) printf 'com.example.%s\n' 1 2 ;;
        --files)
            if [[ "$2" == com.example.1 ]]; then return "$first"; fi
            return "$second"
            ;;
    esac
}
for pair in 124:1 1:124 1:130 130:1; do
    first=${pair%:*}
    second=${pair#*:}
    rc=0
    pkg_receipt_nonstandard_app_paths --require-complete || rc=$?
    [[ ! -e "$HOME/cache" ]] || exit 1
    printf '%s\n' "$rc"
done
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[ "$output" = $'2\n2\n130\n130' ]
}

@test "an incomplete receipt scan is not cached for a complete caller" {
	# The list scan tolerates a failed listing, but its partial answer must not
	# be stored where the uninstall guard reads a hit as a complete answer.
	local mock_bin="$HOME/mock-pkgutil-partial"
	local fail_flag="$HOME/fail-listing"
	mkdir -p "$mock_bin" "$HOME/usr-local/Shared.app/Contents"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.shared\n' ;;
    --files)
        [[ -e "$fail_flag" ]] && exit 1
        printf '%s\n' "${HOME#/}/usr-local/Shared.app/Contents/Info.plist"
        ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"
	touch "$fail_flag"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_partial_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" FAIL_FLAG="$fail_flag" \
		PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/receipt-cache" \
		/bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_partial_test.sh"
partial=$(pkg_receipt_nonstandard_app_paths)
rm -f "$FAIL_FLAG"
complete=$(pkg_receipt_nonstandard_app_paths --require-complete)
printf 'PARTIAL=[%s]\nCOMPLETE=[%s]\n' "$(printf '%s' "$partial" | tr '\n' ' ')" "$(printf '%s' "$complete" | tr '\n' ' ')"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"PARTIAL=[]"* ]] || return 1
	[[ "$output" == *"COMPLETE=[$HOME/usr-local/Shared.app]"* ]] || return 1
}

@test "a receipt filter that fails is not read as a receipt without apps" {
	local mock_bin="$HOME/mock-pkgutil-filter"
	mkdir -p "$mock_bin" "$HOME/usr-local/Shared.app/Contents"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.shared\n' ;;
    --files) printf '%s\n' "${HOME#/}/usr-local/Shared.app/Contents/Info.plist" ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|/usr/bin/awk|/usr/bin/false|' \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_filter_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/receipt-cache-filter" \
		/bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_filter_test.sh"
rc=0
pkg_receipt_nonstandard_app_paths --require-complete || rc=$?
pkg_receipt_nonstandard_app_paths
cached=no
[[ -e "$MOLE_PKG_RECEIPT_CACHE_FILE" ]] && cached=yes
printf 'RC=%s CACHED=%s\n' "$rc" "$cached"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == "RC=2 CACHED=no" ]] || { echo "$output"; return 1; }
}

@test "a complete receipt scan does not depend on temporary files" {
	# Bash 3.2 writes a here-string to a temporary file. When the disk is full
	# that read comes back empty, which must not pass for "no apps".
	local mock_bin="$HOME/mock-pkgutil-full-disk"
	mkdir -p "$mock_bin" "$HOME/usr-local/Shared.app/Contents"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.shared\n' ;;
    --files) printf '%s\n' "${HOME#/}/usr-local/Shared.app/Contents/Info.plist" ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_full_disk_test.sh"

	cat > "$HOME/full-disk-scan.sh" << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_full_disk_test.sh"
# No file may grow past zero bytes, as on a full disk.
trap '' XFSZ
ulimit -f 0
pkg_receipt_nonstandard_app_paths --require-complete
EOF

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		PATH="$mock_bin:/usr/bin:/bin" MOLE_PKG_RECEIPT_CACHE_DISABLE=1 \
		/bin/bash --noprofile --norc "$HOME/full-disk-scan.sh"

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == "$HOME/usr-local/Shared.app" ]] || { echo "$output"; return 1; }
}

@test "a receipt list cut short by a full disk is neither cached nor returned as complete" {
	local mock_bin="$HOME/mock-pkgutil-short-write" i
	mkdir -p "$mock_bin"
	# Over 1 KB of paths, so the list outgrows the limit below but its header fits.
	for i in {10..69}; do
		mkdir -p "$HOME/usr-local/Shared-$i.app/Contents"
	done
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.shared\n' ;;
    --files) printf '${HOME#/}/usr-local/Shared-%s.app/Contents/Info.plist\n' {10..69} ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_short_write_test.sh"

	cat > "$HOME/short-write-scan.sh" << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_short_write_test.sh"
export MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/short-write-cache"
count_apps() { pkg_receipt_nonstandard_app_paths --require-complete | grep -c 'Shared-'; }
trap '' XFSZ
(ulimit -f 1; echo "scan during=$(count_apps)")
echo "scan after=$(count_apps)"
[[ -s "$MOLE_PKG_RECEIPT_CACHE_FILE" ]] || exit 1
rc=0
(ulimit -f 1; pkg_receipt_nonstandard_app_paths --require-complete > "$HOME/short-answer") || rc=$?
echo "cut answer rc=$rc"
EOF

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$mock_bin:/usr/bin:/bin" \
		/bin/bash --noprofile --norc "$HOME/short-write-scan.sh"

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"scan during=60"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"scan after=60"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"cut answer rc=2"* ]] || { echo "$output"; return 1; }
}

@test "a receipt scan finds every app with more receipts than file descriptors" {
	# Bash 3.2 closes a process substitution only when the function returns, so
	# one per receipt runs out of descriptors and drops the remaining apps.
	local mock_bin="$HOME/mock-pkgutil-many" i
	mkdir -p "$mock_bin"
	for i in {10..89}; do
		mkdir -p "$HOME/usr-local/Many-$i.app"
	done
	cat > "$mock_bin/pkgutil" << 'MOCK'
#!/bin/bash
case "$1" in
    --pkgs) printf 'com.example.%s\n' {10..89} ;;
    --files)
        echo "$(( $# / 2 ))" >> "$HOME/batches"
        while (( $# )); do
            [[ $# -ge 2 && $1 == --files ]] || exit 1
            printf '%s/usr-local/Many-%s.app\n' "${HOME#/}" "${2##*.}"
            shift 2
        done
        ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_many_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_DISABLE=1 MOLE_PKG_RECEIPT_SCAN_TIMEOUT=60 \
		/bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_many_test.sh"
ulimit -n 64
pkg_receipt_nonstandard_app_paths --require-complete | grep -c 'Many-'
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == 80 ]] || { echo "$output"; return 1; }
	# Four readers take 20 receipts each, in two full batches and a tail.
	awk '$1 == 8 { full++ } $1 == 4 { tails++ } END { exit !(NR == 12 && full == 8 && tails == 4) }' "$HOME/batches"
}

@test "a receipt app missing during the scan returns to the cached complete answer" {
	# The cache outlives the scan, and the sibling guard reads a hit as a
	# complete answer. An app that was briefly gone (in the Trash, mid
	# self-update) must come back as soon as it exists again.
	local mock_bin="$HOME/mock-pkgutil-missing"
	mkdir -p "$mock_bin" "$HOME/usr-local"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.away\n' ;;
    --files) printf '%s\n' "${HOME#/}/usr-local/Away.app/Contents/Info.plist" ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_missing_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/receipt-cache" \
		/bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_missing_test.sh"
missing=$(pkg_receipt_nonstandard_app_paths --require-complete)
mkdir -p "$HOME/usr-local/Away.app/Contents"
back=$(pkg_receipt_nonstandard_app_paths --require-complete)
printf 'MISSING=[%s]\nBACK=[%s]\n' "$(printf '%s' "$missing" | tr '\n' ' ')" "$(printf '%s' "$back" | tr '\n' ' ')"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"MISSING=[]"* ]] || return 1
	[[ "$output" == *"BACK=[$HOME/usr-local/Away.app]"* ]] || return 1
}

@test "receipt scans in one shell each report every app, and a timed-out scan does not hide one from the cache" {
	# The sibling guard runs the scan in the current shell, several times per
	# uninstall. Apps one call saw must not read as duplicates in the next.
	local mock_bin="$HOME/mock-pkgutil-repeat"
	local timeout_flag="$HOME/time-out-second"
	mkdir -p "$mock_bin" "$HOME/usr-local/Shared.app/Contents" "$HOME/usr-local/Other.app/Contents"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.shared\ncom.example.other\n' ;;
    --files)
        case "\$2" in
            com.example.shared) printf '%s\n' "${HOME#/}/usr-local/Shared.app/Contents/Info.plist" ;;
            com.example.other)
                [[ -e "$timeout_flag" ]] && exit 124
                # Shared.app belongs to both packages and must be listed once.
                printf '%s\n' "${HOME#/}/usr-local/Other.app/Contents/Info.plist" \
                    "${HOME#/}/usr-local/Shared.app/Contents/Info.plist"
                ;;
        esac
        ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_repeat_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TIMEOUT_FLAG="$timeout_flag" \
		PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_FILE="$HOME/receipt-cache" \
		/bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_repeat_test.sh"
# Same shell, no cache: both calls must list both apps.
MOLE_PKG_RECEIPT_CACHE_DISABLE=1 pkg_receipt_nonstandard_app_paths --require-complete > "$HOME/first.out"
MOLE_PKG_RECEIPT_CACHE_DISABLE=1 pkg_receipt_nonstandard_app_paths --require-complete > "$HOME/second.out"
# A call that sees Shared.app and then times out, then a complete call that
# writes the cache.
touch "$TIMEOUT_FLAG"
rc=0
pkg_receipt_nonstandard_app_paths --require-complete > "$HOME/timed-out.out" || rc=$?
rm -f "$TIMEOUT_FLAG"
pkg_receipt_nonstandard_app_paths --require-complete > "$HOME/complete.out"
printf 'FIRST=[%s]\nSECOND=[%s]\nTIMEOUT_RC=%s\nCOMPLETE=[%s]\nCACHE=[%s]\n' \
    "$(tr '\n' ' ' < "$HOME/first.out")" \
    "$(tr '\n' ' ' < "$HOME/second.out")" \
    "$rc" \
    "$(tr '\n' ' ' < "$HOME/complete.out")" \
    "$(sed 1d "$HOME/receipt-cache" | tr '\n' ' ')"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	local both="$HOME/usr-local/Other.app $HOME/usr-local/Shared.app "
	[[ "$output" == *"FIRST=[$both]"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"SECOND=[$both]"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"TIMEOUT_RC=124"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"COMPLETE=[$both]"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"CACHE=[$both]"* ]] || { echo "$output"; return 1; }
}

@test "fingerprinted receipt caches from builds that could lose an app are not read" {
	# A nightly whose seen-set leaked across calls (v1) and builds that took a
	# failed read for "no apps" (v2) could write a valid fingerprint over a
	# list with missing apps.
	local mock_bin="$HOME/mock-pkgutil-poisoned"
	mkdir -p "$mock_bin" "$HOME/usr-local/Shared.app/Contents"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.shared\n' ;;
    --files) printf '%s\n' "${HOME#/}/usr-local/Shared.app/Contents/Info.plist" ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_poisoned_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		PATH="$mock_bin:/usr/bin:/bin" \
		/bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_poisoned_test.sh"
for version in v1 v2; do
    old="$HOME/.cache/mole/pkg_receipt_apps_$version"
    MOLE_PKG_RECEIPT_CACHE_FILE="$old" pkg_receipt_nonstandard_app_paths --require-complete > /dev/null
    # Keep only the valid fingerprint header, as those builds wrote it.
    header=$(head -n 1 "$old")
    [[ "$header" == "#receipts:"* ]] || exit 1
    printf '%s\n' "$header" > "$old"
done
answer=$(pkg_receipt_nonstandard_app_paths --require-complete)
printf 'ANSWER=[%s]\n' "$answer"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"ANSWER=[$HOME/usr-local/Shared.app]"* ]]
}

# PlayCover (#1715): flat iOS bundle named <bundle-id>.app in PlayCover's
# container, plus a launcher alias whose entries all link back into it.
create_playcover_fixture() {
	local apps="$HOME/Library/Containers/io.playcover.PlayCover/Applications"
	local bundle="$apps/fit.mole.probe.app"
	mkdir -p "$bundle/en.lproj" "$HOME/Applications/PlayCover/Mole Probe.app"
	cat > "$bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>fit.mole.probe</string>
    <key>CFBundleDisplayName</key>
    <string>Mole Probe</string>
</dict>
</plist>
PLIST
	: > "$bundle/MoleProbe"
	local entry
	for entry in Info.plist MoleProbe en.lproj; do
		ln -s "$bundle/$entry" "$HOME/Applications/PlayCover/Mole Probe.app/$entry"
	done
}

@test "uninstall lists a PlayCover bundle by its plist and hides its alias (#1715)" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"
	create_playcover_fixture

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$SRC_PATH"
apps="$HOME/Library/Containers/io.playcover.PlayCover/Applications"
bundle="$apps/fit.mole.probe.app"
alias_app="$HOME/Applications/PlayCover/Mole Probe.app"
uninstall_print_app_search_dirs | grep -qxF "$apps" && echo "ROOT=yes"
echo "ID=$(uninstall_resolve_bundle_id "$bundle")"
echo "NAME=$(uninstall_resolve_display_name "$bundle" "fit.mole.probe")"
uninstall_should_skip_app_path "$alias_app" && echo "ALIAS=skipped"
# An alias holding a real file is not PlayCover's and stays listed.
: > "$alias_app/Notes.txt"
uninstall_should_skip_app_path "$alias_app" || echo "FOREIGN=listed"
rm -f "$alias_app/Notes.txt"
# A flat bundle outside PlayCover's container keeps the old unknown answer.
mkdir -p "$HOME/Applications/Flat.app"
cp "$bundle/Info.plist" "$HOME/Applications/Flat.app/Info.plist"
echo "FLAT=$(uninstall_resolve_bundle_id "$HOME/Applications/Flat.app")"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"ROOT=yes"* ]] || return 1
	[[ "$output" == *"ID=fit.mole.probe"* ]] || return 1
	[[ "$output" == *"NAME=Mole Probe"* ]] || return 1
	[[ "$output" == *"ALIAS=skipped"* ]] || return 1
	[[ "$output" == *"FOREIGN=listed"* ]] || return 1
	[[ "$output" == *"FLAT=unknown"* ]]
}

@test "receipt discovery skips non-app packages and preserves outermost .app paths" {
	local mock_bin="$HOME/mock-pkgutil-awk"
	mkdir -p "$mock_bin" \
		"$HOME/usr-local/Vendor.appstore/Real.app/Contents/Inner.app"
	cat > "$mock_bin/pkgutil" << MOCK
#!/bin/bash
case "\$1" in
    --pkgs) printf 'com.example.sdk\ncom.example.mixed\n' ;;
    --files)
        case "\$2" in
            com.example.sdk)
                printf 'usr/local/include/foo.h\nusr/local/lib/libfoo.a\n'
                ;;
            com.example.mixed)
                printf '%s\n' \
                    '${HOME#/}/usr-local/Vendor.appstore/Real.app/Contents/Inner.app/MacOS/X' \
                    '${HOME#/}/usr-local/Vendor.appstore/Real.app/Contents/Info.plist' \
                    '${HOME#/}/usr-local/Vendor.appstore/script.applescript'
                ;;
        esac
        ;;
esac
MOCK
	chmod +x "$mock_bin/pkgutil"

	sed -e "s|/usr/local/|$HOME/usr-local/|g" \
		-e 's|MOLE_PKG_RECEIPTS_LOADED|MOLE_PKG_RECEIPTS_AWK_TEST_LOADED|g' \
		"$PROJECT_ROOT/lib/core/pkg_receipts.sh" > "$HOME/pkg_receipts_awk_test.sh"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		PATH="$mock_bin:/usr/bin:/bin" \
		MOLE_PKG_RECEIPT_CACHE_DISABLE=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$HOME/pkg_receipts_awk_test.sh"

pkg_receipt_nonstandard_app_paths --require-complete
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[ "$output" = "$HOME/usr-local/Vendor.appstore/Real.app" ]
}

@test "live sibling scan batches valid plutil lookups and falls back on missing or corrupt plists" {
	local apps="$HOME/SiblingApps"
	mkdir -p "$apps/Selected.app/Contents" \
		"$apps/Sibling.app/Contents"
	local n
	for n in 1 2 3 4 5 6 7 8 9 10; do
		mkdir -p "$apps/Valid${n}.app/Contents"
		cat > "$apps/Valid${n}.app/Contents/Info.plist" << PLIST
<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.v${n}</string></dict></plist>
PLIST
	done
	cat > "$apps/Selected.app/Contents/Info.plist" << 'PLIST'
<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.target</string></dict></plist>
PLIST
	cat > "$apps/Sibling.app/Contents/Info.plist" << 'PLIST'
<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.target</string></dict></plist>
PLIST

	mkdir -p "$HOME/bin"
	cat > "$HOME/bin/plutil" << 'SH'
#!/bin/bash
printf 'plutil %s\n' "$*" >> "$HOME/plutil-batch.log"
exec /usr/bin/plutil "$@"
SH
	chmod +x "$HOME/bin/plutil"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APPS="$apps" PATH="$HOME/bin:$PATH" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
_MOLE_UNINSTALL_LIVE_APP_ROOTS=("$APPS")
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="$HOME/empty-volumes"
mkdir -p "$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT"
pkg_receipt_nonstandard_app_paths() { return 0; }

uninstall_live_bundle_has_other_install "com.example.target" "$APPS/Selected.app"
printf 'VALID_CALLS=%s\n' "$(wc -l < "$HOME/plutil-batch.log" | tr -d ' ')"
printf 'SIBLINGS=%s\n' "${_MOLE_UNINSTALL_LIVE_SIBLING_PATHS[*]}"

: > "$HOME/plutil-batch.log"
mkdir -p "$APPS/NoId.app/Contents"
cat > "$APPS/NoId.app/Contents/Info.plist" << 'PLIST'
<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleName</key><string>NoId</string></dict></plist>
PLIST
uninstall_live_bundle_has_other_install "com.example.target" "$APPS/Selected.app"
printf 'MIXED_CALLS=%s\n' "$(wc -l < "$HOME/plutil-batch.log" | tr -d ' ')"

printf 'broken plist' > "$APPS/Sibling.app/Contents/Info.plist"
rc=0
uninstall_live_bundle_has_other_install "com.example.target" "$APPS/Selected.app" || rc=$?
printf 'CORRUPT_RC=%s\n' "$rc"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"VALID_CALLS=1"* ]] || return 1
	[[ "$output" == *"SIBLINGS=$apps/Sibling.app"* ]] || return 1
	local mixed_calls
	mixed_calls=$(printf '%s\n' "$output" | awk -F= '/^MIXED_CALLS=/{print $2}')
	[ "$mixed_calls" -le 10 ] || return 1
	[[ "$output" == *"CORRUPT_RC=2"* ]]
}

@test "plutil batch chunk that times out is bisected instead of marking every bundle unknown" {
	local apps="$HOME/TimeoutApps"
	mkdir -p "$apps"
	local n
	for n in 1 2 3 4; do
		mkdir -p "$apps/App${n}.app/Contents"
		cat > "$apps/App${n}.app/Contents/Info.plist" << PLIST
<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.t${n}</string></dict></plist>
PLIST
	done

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APPS="$apps" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/core/bundle_resolver.sh"

run_with_timeout() {
    shift
    local plist_count=0 a
    for a in "$@"; do
        [[ "$a" == *.plist ]] && plist_count=$((plist_count + 1))
    done
    if ((plist_count > 1)); then
        return 124
    fi
    "$@"
}

out=$(mktemp)
_mole_plutil_batch_extract_cfbundle_ids "$out" "" \
    "$APPS/App1.app/Contents/Info.plist" \
    "$APPS/App2.app/Contents/Info.plist" \
    "$APPS/App3.app/Contents/Info.plist" \
    "$APPS/App4.app/Contents/Info.plist"
ids=$(cat "$out")
rm -f "$out"
line_count=$(printf '%s\n' "$ids" | grep -c . || true)
[[ "$line_count" -eq 4 ]] || { echo "got $line_count rows: $ids"; exit 1; }
printf '%s\n' "$ids" | grep -qx 'com.example.t1'
printf '%s\n' "$ids" | grep -qx 'com.example.t2'
printf '%s\n' "$ids" | grep -qx 'com.example.t3'
printf '%s\n' "$ids" | grep -qx 'com.example.t4'
INNER

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "warm sibling scan reuses prefetched plist bundle ids" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/uninstall.sh"

mkdir -p "$HOME/bin" "$HOME/Prefetch.app/Contents"
cat > "$HOME/Prefetch.app/Contents/Info.plist" << 'PLIST'
<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.prefetch</string></dict></plist>
PLIST
cat > "$HOME/bin/plutil" << 'SH'
#!/bin/bash
printf 'plutil %s\n' "$*" >> "$HOME/plutil-prefetch.log"
exec /usr/bin/plutil "$@"
SH
chmod +x "$HOME/bin/plutil"
export PATH="$HOME/bin:$PATH"
: > "$HOME/plutil-prefetch.log"

plist="$HOME/Prefetch.app/Contents/Info.plist"
got=$(
    _MOLE_PREFETCHED_PLIST_BUNDLE_PATH="$plist" \
        _MOLE_PREFETCHED_PLIST_BUNDLE_ID="com.example.prefetched" \
        uninstall_resolve_bundle_id "$HOME/Prefetch.app"
)
[[ "$got" == "com.example.prefetched" ]] || { echo "got=$got"; exit 1; }
[[ ! -s "$HOME/plutil-prefetch.log" ]] || {
    echo "plutil was called:"; cat "$HOME/plutil-prefetch.log"; exit 1
}

got2=$(uninstall_resolve_bundle_id "$HOME/Prefetch.app")
[[ "$got2" == "com.example.prefetch" ]] || { echo "got2=$got2"; exit 1; }
[[ -s "$HOME/plutil-prefetch.log" ]] || { echo "expected real plutil call"; exit 1; }
INNER

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "a symlink to an app already in a scanned root is not listed again" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SRC_PATH="$src" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$SRC_PATH"
apps="$HOME/Applications"
mkdir -p "$apps/Real.app/Contents" "$HOME/external/Outside.app/Contents"
ln -s "$apps/Real.app" "$apps/Absolute Link.app"
( cd "$apps" && ln -s "Real.app" "Relative Link.app" )
ln -s "$HOME/external/Outside.app" "$apps/Outside Link.app"
ln -s "$apps/Missing.app" "$apps/Dangling.app"
uninstall_should_skip_app_path "$apps/Real.app" || echo "REAL=listed"
uninstall_should_skip_app_path "$apps/Absolute Link.app" && echo "ABS=skipped"
uninstall_should_skip_app_path "$apps/Relative Link.app" && echo "REL=skipped"
uninstall_should_skip_app_path "$apps/Outside Link.app" || echo "OUTSIDE=listed"
uninstall_should_skip_app_path "$apps/Dangling.app" && echo "DANGLING=skipped"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REAL=listed"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"ABS=skipped"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"REL=skipped"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"OUTSIDE=listed"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"DANGLING=skipped"* ]] || { echo "$output"; return 1; }
}

@test "scan_applications batches cold mdls physical size probes into one call per chunk" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	create_test_app_bundle "$apps_root/AppOne.app" "com.example.AppOne" "AppOne"
	create_test_app_bundle "$apps_root/AppTwo.app" "com.example.AppTwo" "AppTwo"
	create_test_app_bundle "$apps_root/AppThree.app" "com.example.AppThree" "AppThree"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" \
		MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=0 \
		MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 \
		MOLE_UNINSTALL_INLINE_DU_SIZE_TIMEOUT_SEC=0 \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }
: > "$HOME/mdls-calls.log"
mdls() {
    if [[ "${2:-}" == "kMDItemPhysicalSize" ]]; then
        printf '%s\n' "$*" >> "$HOME/mdls-calls.log"
        # Collect path args after -raw / -nullMarker <val>
        local -a paths=()
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -name|-nullMarker) shift 2 ;;
                -raw) shift ;;
                *) paths+=("$1"); shift ;;
            esac
        done
        local idx=0 out="" val=""
        for p in "${paths[@]}"; do
            case "$p" in
                */AppOne.app) val="1024000" ;;
                */AppTwo.app) val="(null)" ;;
                */AppThree.app) val="3072000" ;;
                *) val="(null)" ;;
            esac
            [[ $idx -gt 0 ]] && printf '\0'
            printf '%s' "$val"
            idx=$((idx + 1))
        done
        return 0
    fi
    printf '(null)\n'
}
du() { printf '512\t/mocked\n'; }

apps_file=$(scan_applications)
cat "$apps_file"
echo "MDLS_CALLS=$(wc -l < "$HOME/mdls-calls.log" | tr -d ' ')"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"MDLS_CALLS=1"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"|$apps_root/AppOne.app|AppOne|com.example.AppOne|"*"|1000"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"|$apps_root/AppTwo.app|AppTwo|com.example.AppTwo|"*"|512"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"|$apps_root/AppThree.app|AppThree|com.example.AppThree|"*"|3000"* ]] || { echo "$output"; return 1; }
}

@test "scan_applications falls back per app when batched mdls fails or returns misaligned records" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	create_test_app_bundle "$apps_root/FallA.app" "com.example.FallA" "FallA"
	create_test_app_bundle "$apps_root/FallB.app" "com.example.FallB" "FallB"

	for mode in fail misalign; do
		run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
			MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" MODE="$mode" \
			MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=0 \
			MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 \
			/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }
mdls() {
    if [[ "${2:-}" == "kMDItemPhysicalSize" ]]; then
        if [[ "$*" == *"-nullMarker"* ]]; then
            if [[ "$MODE" == "fail" ]]; then
                return 1
            fi
            printf '1024000'
            return 0
        fi
        printf '2048000\n'
        return 0
    fi
    printf '(null)\n'
}

apps_file=$(scan_applications)
cat "$apps_file"
EOF
		[ "$status" -eq 0 ] || { echo "$mode: $output"; return 1; }
		[[ "$output" == *"|$apps_root/FallA.app|FallA|com.example.FallA|"*"|2000"* ]] || { echo "$mode: $output"; return 1; }
		[[ "$output" == *"|$apps_root/FallB.app|FallB|com.example.FallB|"*"|2000"* ]] || { echo "$mode: $output"; return 1; }
	done
}

@test "scan_applications propagates signal status from batched mdls" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	create_test_app_bundle "$apps_root/SigA.app" "com.example.SigA" "SigA"
	create_test_app_bundle "$apps_root/SigB.app" "com.example.SigB" "SigB"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" \
		MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=0 \
		MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$SRC_PATH"

pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }
mdls() {
    if [[ "${2:-}" == "kMDItemPhysicalSize" && "$*" == *"-nullMarker"* ]]; then
        return 130
    fi
    printf 'SHOULD_NOT_FALLBACK\n' > "$HOME/fallback-ran"
    return 0
}

app_data_tuples=(
    "$APPS_ROOT/SigA.app|SigA|1|com.example.SigA|SigA"
    "$APPS_ROOT/SigB.app|SigB|1|com.example.SigB|SigB"
)
scan_raw_file="$HOME/scan_raw"
: > "$scan_raw_file"
update_scan_status() { :; }
rc=0
_scan_resolve_uncached || rc=$?
echo "RC=$rc"
[[ ! -e "$HOME/fallback-ran" ]] && echo "NO_FALLBACK"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"RC=130"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"NO_FALLBACK"* ]] || { echo "$output"; return 1; }
}

@test "uninstall_quick_app_size_kb honors prefetched size only for the matching path" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	create_test_app_bundle "$apps_root/Match.app" "com.example.Match" "Match"
	create_test_app_bundle "$apps_root/Other.app" "com.example.Other" "Other"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
		MOLE_TEST_NO_AUTH=1 APPS_ROOT="$apps_root" SRC_PATH="$src" \
		MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$SRC_PATH"

mdls() { printf '4096000\n'; }

got_match=$(_MOLE_PREFETCHED_APP_SIZE_PATH="$APPS_ROOT/Match.app" _MOLE_PREFETCHED_APP_SIZE_KB="777" uninstall_quick_app_size_kb "$APPS_ROOT/Match.app")
got_other=$(_MOLE_PREFETCHED_APP_SIZE_PATH="$APPS_ROOT/Match.app" _MOLE_PREFETCHED_APP_SIZE_KB="777" uninstall_quick_app_size_kb "$APPS_ROOT/Other.app")
echo "MATCH=$got_match OTHER=$got_other"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"MATCH=777 OTHER=4000"* ]] || { echo "$output"; return 1; }
}

@test "uninstall_resolve_display_name skips Info.plist plutil calls when localized name wins" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	app_path="$apps_root/LocApp.app"
	create_test_app_bundle "$app_path" "com.example.LocApp" "UnlocalizedName"
	mkdir -p "$app_path/Contents/Resources/en.lproj"
	cat > "$app_path/Contents/Resources/en.lproj/InfoPlist.strings" << 'STR'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDisplayName</key><string>Localized Display</string>
</dict></plist>
STR

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APPS_ROOT="$apps_root" SRC_PATH="$src" \
		MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME/bin"
: > "$HOME/plutil.log"
cat > "$HOME/bin/plutil" << 'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$HOME/plutil.log"
exec /usr/bin/plutil "$@"
SH
chmod +x "$HOME/bin/plutil"
export PATH="$HOME/bin:$PATH"
defaults() { printf '(\n    "en-US"\n)\n'; }

source "$SRC_PATH"
got=$(uninstall_resolve_display_name "$APPS_ROOT/LocApp.app" "LocApp")
echo "GOT=$got"
if grep -Fq "Contents/Info.plist" "$HOME/plutil.log" | grep -qE "CFBundleDisplayName|CFBundleName" 2>/dev/null; then
    :
fi
if grep -E "CFBundle(Display)?Name.*Contents/Info\.plist" "$HOME/plutil.log"; then
    echo "UNEXPECTED_PLIST_PLUTIL"
    exit 1
fi
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"GOT=Localized Display"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"UNEXPECTED_PLIST_PLUTIL"* ]] || { echo "$output"; return 1; }
}

@test "scan_applications batches CFBundleIdentifier plutil probes for cold apps" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	apps_root="$HOME/Applications"
	create_test_app_bundle "$apps_root/ColdA.app" "com.example.ColdA" "ColdA"
	create_test_app_bundle "$apps_root/ColdB.app" "com.example.ColdB" "ColdB"
	create_test_app_bundle "$apps_root/ColdC.app" "com.example.ColdC" "ColdC"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APPS_ROOT="$apps_root" SRC_PATH="$src" \
		MOLE_TEST_NO_AUTH=1 \
		MOLE_UNINSTALL_INLINE_MDLS_DISPLAY_TIMEOUT_SEC=0 \
		MOLE_UNINSTALL_INLINE_MDLS_SIZE_TIMEOUT_SEC=0 \
		/bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME/bin"
: > "$HOME/plutil-id.log"
cat > "$HOME/bin/plutil" << 'SH'
#!/bin/bash
if [[ "${1:-}" == "-extract" && "${2:-}" == "CFBundleIdentifier" ]]; then
    printf '%s\n' "$*" >> "$HOME/plutil-id.log"
fi
exec /usr/bin/plutil "$@"
SH
chmod +x "$HOME/bin/plutil"
export PATH="$HOME/bin:$PATH"

source "$SRC_PATH"
pkg_receipt_nonstandard_app_paths() { return 0; }
start_uninstall_metadata_refresh() { :; }
uninstall_print_app_search_dirs() { printf '%s\n' "$APPS_ROOT"; }
mdls() { printf '(null)\n'; }

apps_file=$(scan_applications)
cat "$apps_file"
echo "SINGLE_ID_CALLS=$(wc -l < "$HOME/plutil-id.log" | tr -d ' ')"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"SINGLE_ID_CALLS=1"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"|$apps_root/ColdA.app|ColdA|com.example.ColdA|"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"|$apps_root/ColdB.app|ColdB|com.example.ColdB|"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"|$apps_root/ColdC.app|ColdC|com.example.ColdC|"* ]] || { echo "$output"; return 1; }
}

@test "metadata refresh probes contained iOS-on-Mac WrappedBundle and Wrapper app activity dates" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	cat > "$HOME/refresh-wrapped.sh" << 'EOF'
set -euo pipefail
source "$SRC_PATH"
trap - EXIT INT TERM
disown() { :; }
get_path_size_kb() { printf '128\n'; }

apps_root="$HOME/Applications"
null_outer="$apps_root/NullOuter.app"
older_outer="$apps_root/OlderOuter.app"
newer_outer="$apps_root/NewerOuter.app"
plain_wrapper="$apps_root/PlainWrapper.app"

mkdir -p \
	"$null_outer/Wrapper/InnerNull.app" \
	"$older_outer/Wrapper/InnerNewer.app" \
	"$newer_outer/Wrapper/InnerOlder.app" \
	"$plain_wrapper/Wrapper/InnerPlain.app"
ln -s "Wrapper/InnerNull.app" "$null_outer/WrappedBundle"
ln -s "Wrapper/InnerNewer.app" "$older_outer/WrappedBundle"
ln -s "Wrapper/InnerOlder.app" "$newer_outer/WrappedBundle"
printf '<plist><dict><key>CFBundleIdentifier</key><string>com.example.plain</string></dict></plist>\n' \
	> "$plain_wrapper/Wrapper/InnerPlain.app/Info.plist"

epoch_mid=$("$_DATE_CMD" -j -f "%Y-%m-%d %H:%M:%S %z" "2026-06-15 12:00:00 +0000" "+%s")
epoch_new=$("$_DATE_CMD" -j -f "%Y-%m-%d %H:%M:%S %z" "2026-12-20 08:30:00 +0000" "+%s")

mkdir -p "$HOME/bin"
cat > "$HOME/bin/mdls" << SHIM
#!/bin/bash
target="\${4:-}"
case "\$target" in
	"$null_outer") printf '(null)\n' ;;
	"$null_outer/Wrapper/InnerNull.app") printf '2026-12-20 08:30:00 +0000\n' ;;
	"$older_outer") printf '2025-02-01 00:00:00 +0000\n' ;;
	"$older_outer/Wrapper/InnerNewer.app") printf '2026-12-20 08:30:00 +0000\n' ;;
	"$newer_outer") printf '2026-12-20 08:30:00 +0000\n' ;;
	"$newer_outer/Wrapper/InnerOlder.app") printf '2025-02-01 00:00:00 +0000\n' ;;
	"$plain_wrapper") printf '(null)\n' ;;
	"$plain_wrapper/Wrapper/InnerPlain.app") printf '2026-06-15 12:00:00 +0000\n' ;;
	*) printf '(null)\n' ;;
esac
SHIM
chmod +x "$HOME/bin/mdls"
export PATH="$HOME/bin:$PATH"

refresh_input="$HOME/refresh.in"
for app in "$null_outer" "$older_outer" "$newer_outer" "$plain_wrapper"; do
	printf '%s|1000|%s|%s|%s\n' "$app" "com.example.test" "${app##*/}" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" >> "$refresh_input"
done

start_uninstall_metadata_refresh "$refresh_input"
wait "$!"

grep -qF "${null_outer}|1000|128|${epoch_new}|" "$MOLE_UNINSTALL_META_CACHE_FILE" || {
	echo "null_outer missing inner epoch $epoch_new"
	cat "$MOLE_UNINSTALL_META_CACHE_FILE"
	exit 1
}
grep -qF "${older_outer}|1000|128|${epoch_new}|" "$MOLE_UNINSTALL_META_CACHE_FILE" || {
	echo "older_outer did not pick newer inner epoch $epoch_new"
	cat "$MOLE_UNINSTALL_META_CACHE_FILE"
	exit 1
}
grep -qF "${newer_outer}|1000|128|${epoch_new}|" "$MOLE_UNINSTALL_META_CACHE_FILE" || {
	echo "newer_outer regressed older inner epoch over $epoch_new"
	cat "$MOLE_UNINSTALL_META_CACHE_FILE"
	exit 1
}
grep -qF "${plain_wrapper}|1000|128|${epoch_mid}|" "$MOLE_UNINSTALL_META_CACHE_FILE" || {
	echo "plain_wrapper missing Wrapper app epoch $epoch_mid"
	cat "$MOLE_UNINSTALL_META_CACHE_FILE"
	exit 1
}
printf 'wrapped-activity-epochs-ok\n'
EOF

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SRC_PATH="$src" MOLE_TEST_NO_AUTH=1 \
		MOLE_UNINSTALL_REFRESH_MDLS_TIMEOUT_SEC=3 \
		/bin/bash --noprofile --norc "$HOME/refresh-wrapped.sh"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"wrapped-activity-epochs-ok"* ]] || { echo "$output"; return 1; }
}

@test "metadata refresh refuses escaping WrappedBundle and Wrapper symlinks" {
	src="$HOME/uninstall_source.sh"
	sourceable_uninstall_sh "$src"

	cat > "$HOME/refresh-escape.sh" << 'EOF'
set -euo pipefail
source "$SRC_PATH"
trap - EXIT INT TERM
disown() { :; }
get_path_size_kb() { printf '64\n'; }

outside_app="$HOME/Outside.app"
outside_wrapper_dir="$HOME/OutsideWrapper"
mkdir -p "$outside_app" "$outside_wrapper_dir/Stolen.app"

apps_root="$HOME/Applications"
rel_escape="$apps_root/RelEscape.app"
abs_escape="$apps_root/AbsEscape.app"
two_hop_escape="$apps_root/TwoHopEscape.app"
wrapper_dir_link="$apps_root/WrapperDirLink.app"
inner_link_escape="$apps_root/InnerLinkEscape.app"
subfolder_escape="$apps_root/SubfolderEscape.app"

mkdir -p \
	"$rel_escape/Wrapper" \
	"$abs_escape/Wrapper" \
	"$two_hop_escape/Wrapper" \
	"$wrapper_dir_link" \
	"$inner_link_escape/Wrapper" \
	"$subfolder_escape/Wrapper" \
	"$subfolder_escape/Contents/Helpers/Helper.app"

ln -s "../../Outside.app" "$rel_escape/WrappedBundle"
ln -s "$outside_app" "$abs_escape/WrappedBundle"
ln -s "$outside_app" "$two_hop_escape/Wrapper/Hop.app"
ln -s "Wrapper/Hop.app" "$two_hop_escape/WrappedBundle"
ln -s "$outside_wrapper_dir" "$wrapper_dir_link/Wrapper"
ln -s "Wrapper/Stolen.app" "$wrapper_dir_link/WrappedBundle"
ln -s "$outside_app" "$inner_link_escape/Wrapper/Linked.app"
ln -s "Contents/Helpers/Helper.app" "$subfolder_escape/WrappedBundle"

mdls_log="$HOME/mdls.log"
: > "$mdls_log"
mkdir -p "$HOME/bin"
cat > "$HOME/bin/mdls" << SHIM
#!/bin/bash
target="\${4:-}"
printf '%s\n' "\$target" >> "$mdls_log"
case "\$target" in
	*"/Outside.app" | *"/Stolen.app" | *"/Helper.app" | *"/Hop.app" | *"/Linked.app")
		printf '2026-12-25 10:00:00 +0000\n'
		;;
	*)
		printf '(null)\n'
		;;
esac
SHIM
chmod +x "$HOME/bin/mdls"
export PATH="$HOME/bin:$PATH"

refresh_input="$HOME/refresh-escape.in"
for app in "$rel_escape" "$abs_escape" "$two_hop_escape" "$wrapper_dir_link" "$inner_link_escape" "$subfolder_escape"; do
	printf '%s|1000|%s|%s|%s\n' "$app" "com.example.escape" "${app##*/}" "$MOLE_UNINSTALL_LANGUAGE_SIGNATURE" >> "$refresh_input"
done

start_uninstall_metadata_refresh "$refresh_input"
wait "$!"

while IFS='|' read -r cached_path _ _ cached_epoch _; do
	[[ "$cached_epoch" == "0" ]] || {
		echo "escaped symlink borrowed epoch for $cached_path: $cached_epoch"
		cat "$MOLE_UNINSTALL_META_CACHE_FILE"
		exit 1
	}
done < "$MOLE_UNINSTALL_META_CACHE_FILE"

if grep -E '/Outside\.app|/Stolen\.app|/Helper\.app|/Hop\.app|/Linked\.app' "$mdls_log"; then
	echo "mdls probed an escaping symlink target"
	exit 1
fi
printf 'wrapped-escape-refused\n'
EOF

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SRC_PATH="$src" MOLE_TEST_NO_AUTH=1 \
		MOLE_UNINSTALL_REFRESH_MDLS_TIMEOUT_SEC=3 \
		/bin/bash --noprofile --norc "$HOME/refresh-escape.sh"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"wrapped-escape-refused"* ]] || { echo "$output"; return 1; }
}
