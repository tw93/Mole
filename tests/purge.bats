#!/usr/bin/env bats

load helpers/common

setup_file() {
    export MOLE_PURGE_YES=1
	mole_test_setup_home purge-home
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
	mkdir -p "$HOME/www"
	mkdir -p "$HOME/dev"
	mkdir -p "$HOME/.cache/mole"

	rm -rf "${HOME:?}/www"/* "${HOME:?}/dev"/*
	rm -rf "${HOME:?}/Library/CloudStorage" "${HOME:?}/Library/Mobile Documents"
}


assert_activity_result_fails_closed() {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" RESULT_MODE="$1" /bin/bash --noprofile --norc <<'EOF_RESULT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
for name in a-bad b-control; do
    mkdir -p "$HOME/www/$name/node_modules"
    touch "$HOME/www/$name/package.json"
done
PURGE_SEARCH_PATHS=("$HOME/www")
scan_purge_targets() { printf '%s\n' "$HOME/www/"{a-bad,b-control}/node_modules > "$2"; }
purge_artifact_has_authored_content() { return 1; }
purge_node_modules_is_protected() { return 1; }
get_optimal_parallel_jobs() { echo 2; }
get_dir_size_kb() { echo 1; }
safe_remove() { printf 'SELECTED:%s\n' "$1"; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
printf() {
    if [[ "$1" == '%s %s %s\n' && "${item:-}" == *a-bad* ]]; then
        case "$RESULT_MODE" in
            truncated) builtin printf '1' ;;
            missing-field) builtin printf '1 \n' ;;
            missing-mtime) builtin printf '1 old\n' ;;
            failed-worker) builtin printf '1 old 1700000000\n'; exit 7 ;;
            failed-write) builtin printf '1 old 1700000000\n'; return 7 ;;
        esac
    else
        builtin printf "$@"
    fi
}
export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
[[ -d "$HOME/www/a-bad/node_modules" && -d "$HOME/www/b-control/node_modules" ]] || exit 1
EOF_RESULT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SELECTED:$HOME/www/b-control/node_modules"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"SELECTED:$HOME/www/a-bad/node_modules"* ]] || { echo "$output"; return 1; }
}

assert_purge_final_owner_guard() {
    run env HOME="$BATS_TEST_TMPDIR/purge-home" PROJECT_ROOT="$PROJECT_ROOT" \
        scenario="$1" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
HOME=$(cd "$HOME" && pwd -P)
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture_project="$HOME/projects/app"
fixture_entry="$fixture_project/node_modules"
mkdir -p "$fixture_entry/pkg"
printf '{}' > "$fixture_project/package.json"
printf '{}' > "$fixture_project/package-lock.json"
printf payload > "$fixture_entry/pkg/index.js"
touch -t 202001010000 "$fixture_entry/pkg/index.js"
printf '{}' > "$fixture_entry/.package-lock.json"
touch -t 202001020000 "$fixture_entry/.package-lock.json"
touch -t 202001020000 "$fixture_entry" "$fixture_entry/pkg"
PURGE_SEARCH_PATHS=("$HOME/projects")
purge_node_project_running() {
    echo PROJECT_PROBE >&2
    [[ "$scenario" != initial-running ]] || return 0
    if [[ -f "$HOME/started" ]]; then
        case "$scenario" in
            final-running) return 0 ;;
            final-unknown) return 2 ;;
            final-signal) return 130 ;;
        esac
    fi
    return 1
}
# Keep the real activity classifier and real bounded find. Switch owner state
# during the real activity walk, which must precede the final owner probe.
eval "$(declare -f run_with_timeout | sed '1s/run_with_timeout/_original_timeout/')"
run_with_timeout() {
    if [[ "${2:-}" == find && "$*" == *' -mtime '* ]]; then
        echo ACTIVITY_SCAN >&2
        touch "$HOME/started"
    fi
    _original_timeout "$@"
}
_MOLE_PURGE_FINAL_ACTIVITY_STATE=old
_mole_snapshot_path_identity "$HOME/projects"
_MOLE_PURGE_FINAL_SCAN_ROOT="$HOME/projects"
_MOLE_PURGE_FINAL_SCAN_ROOT_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL="$_MOLE_PURGE_FINAL_SCAN_ROOT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_mole_snapshot_path_identity "$fixture_entry"
_MOLE_PURGE_FINAL_EXPECTED_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_EXPECTED_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_EXPECTED_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_MOLE_SAFE_REMOVE_FINAL_GUARD=_mole_purge_final_remove_guard
rc=0
safe_remove "$fixture_entry" true 1 '' "$_MOLE_PURGE_FINAL_EXPECTED_PARENT" "$_MOLE_PURGE_FINAL_EXPECTED_PARENT_ID" "$_MOLE_PURGE_FINAL_EXPECTED_TARGET_ID" || rc=$?
case "$scenario" in
    idle) [[ ! -e "$fixture_entry" && "$rc" == 0 ]] || exit 1 ;;
    *) [[ -d "$fixture_entry" && "$rc" != 0 ]] || exit 1 ;;
esac
if [[ "$scenario" == final-signal ]]; then
    [[ "$rc" == 130 ]] || exit 1
fi
[[ "$scenario" == initial-running || -f "$HOME/started" ]] || exit 1
printf 'PASS\n'
EOF
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *PASS* ]]
}


@test "purge Git probe never invokes the Apple shim without developer tools" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
unset DEVELOPER_DIR
ln -s /usr/bin/git "$HOME/git-shim-alias"
command() {
    if [[ "$*" == '-v git' ]]; then echo "$git_command"; else builtin command "$@"; fi
}

run_with_timeout() {
    shift
    case "$1" in
        /usr/bin/xcode-select) return 1 ;;
        env) echo UNEXPECTED_GIT_SHIM; return 0 ;;
        *) "$@" ;;
    esac
}
for git_command in /usr/bin/git "$HOME/git-shim-alias"; do
    rc=0
    mole_git_ls_files "$HOME" '' "$HOME" || rc=$?
    [[ $rc -ne 0 ]] || exit 1
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *UNEXPECTED_GIT_SHIM* ]]
}

@test "purge Git probes ask xcode-select once and never keep a failed answer" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
unset DEVELOPER_DIR
mkdir -p "$HOME/repo/.git" "$HOME/repo/build" "$HOME/repo/dist" "$HOME/dev/usr/bin"
printf '#!/bin/sh\nexit 0\n' > "$HOME/dev/usr/bin/git"
chmod +x "$HOME/dev/usr/bin/git"
command() {
    if [[ "$*" == '-v git' ]]; then echo /usr/bin/git; else builtin command "$@"; fi
}
xcode_select_state=fail
run_with_timeout() {
    shift
    case "$1" in
        /usr/bin/xcode-select)
            echo asked >> "$HOME/xcode-select.calls"
            [[ "$xcode_select_state" == ok ]] || return 1
            echo "$HOME/dev"
            ;;
        *) "$@" ;;
    esac
}
rc=0
mole_path_has_git_tracked_files "$HOME/repo/build" || rc=$?
[[ $rc -eq 2 ]] || exit 1
xcode_select_state=ok
for path in build dist build; do
    rc=0
    mole_path_has_git_tracked_files "$HOME/repo/$path" || rc=$?
    [[ $rc -eq 1 ]] || exit 1
done
(mole_git_ls_files "$HOME/repo" '' "$HOME/repo" > /dev/null) || exit 1
wc -l < "$HOME/xcode-select.calls" | tr -d ' '
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "2" ]
}

@test "purge filter asks xcode-select once for its workers and never without a repository" {
    # Outside the checkout, so plain/build is not inside Mole's own repository.
    local filter_home="$BATS_TEST_TMPDIR/filter-home"
    mkdir -p "$filter_home"
    run env HOME="$filter_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
unset DEVELOPER_DIR
mkdir -p "$HOME/repo/.git" "$HOME/repo/a" "$HOME/repo/b" "$HOME/repo/c" "$HOME/plain/build"
command() {
    if [[ "$*" == '-v git' ]]; then echo /usr/bin/git; else builtin command "$@"; fi
}
run_with_timeout() {
    shift
    case "$1" in
        /usr/bin/xcode-select) echo asked >> "$HOME/xcode-select.calls"; echo "$HOME/dev" ;;
        *) "$@" ;;
    esac
}
_purge_take_lsof_snapshots() { :; }
is_protected_purge_artifact() {
    # Like the real probe, only a path inside a repository asks.
    if mole_find_git_repo_root "$1"; then mole_git_selected_developer_dir ''; fi
    return 1
}
calls() { [[ -f "$HOME/xcode-select.calls" ]] && wc -l < "$HOME/xcode-select.calls" | tr -d ' ' || echo 0; }
: | filter_protected_artifacts > /dev/null
printf '%s\n' "$HOME/plain/build" | filter_protected_artifacts > /dev/null
echo "outside=$(calls)"
printf '%s\n' "$HOME/repo/a" "$HOME/repo/b" "$HOME/repo/c" | filter_protected_artifacts > /dev/null
echo "repo=$(calls)"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"outside=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"repo=1"* ]]
}

@test "purge node_modules requires an install record and preserves modified packages" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project="$HOME/www/rebuildable"
mkdir -p "$project/node_modules/example"
touch "$project/package.json" "$project/package-lock.json"
touch -t 202001010000 "$project/node_modules/example/index.js"
is_protected_purge_artifact "$project/node_modules" || exit 1
touch -t 202001020000 "$project/node_modules/.package-lock.json"
purge_node_project_running() { return 1; }
if is_protected_purge_artifact "$project/node_modules"; then exit 1; fi
touch -t 202001030000 "$project/node_modules/example/index.js"
is_protected_purge_artifact "$project/node_modules" || exit 1
touch -t 202001010000 "$project/node_modules/example/index.js"
purge_node_project_running() { return 0; }
is_protected_purge_artifact "$project/node_modules" || exit 1
purge_node_project_running() { return 2; }
is_protected_purge_artifact "$project/node_modules" || exit 1
[[ "$PURGE_PROTECTION_UNVERIFIED" == true ]]
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge node_modules ignores Finder metadata as a package edit (#2157)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_artifact_in_use() { return 1; }
purge_node_project_running() { return 1; }

project="$HOME/www/finder-metadata"
artifact="$project/node_modules"
mkdir -p "$artifact/pkg"
git init -q "$project"
touch "$project/package.json" "$project/package-lock.json"
touch -t 202001010000 "$artifact/pkg/index.js" "$artifact/pkg/.DS_Store"
touch -t 202001020000 "$artifact/.package-lock.json"

report_protection() {
    local rc=0
    is_protected_purge_artifact "$artifact" || rc=$?
    printf '%s=%s\n' "$1" "$rc"
}

report_protection baseline
touch "$artifact/pkg/.DS_Store"
report_protection finder-only
touch "$artifact/pkg/index.js"
report_protection package-edit
touch -t 202001010000 "$artifact/pkg/index.js"
git -C "$project" add -f -- node_modules/pkg/.DS_Store
report_protection tracked-finder-file
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'baseline=1\nfinder-only=1\npackage-edit=0\ntracked-finder-file=0' ]] || { echo "$output"; return 1; }
}

@test "purge node_modules ignores Vite and vitest caches as package edits" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_artifact_in_use() { return 1; }
purge_node_project_running() { return 1; }

project="$HOME/www/vitest-project"
artifact="$project/node_modules"
mkdir -p "$artifact/example"
touch "$project/package.json" "$project/package-lock.json"
touch -t 202001010000 "$artifact/example/index.js"
touch -t 202001020000 "$artifact/.package-lock.json"

report_protection() {
    local rc=0
    is_protected_purge_artifact "$artifact" || rc=$?
    printf '%s=%s\n' "$1" "$rc"
}
fresh() { mkdir -p "$(dirname "$1")" && touch "$1"; }
old() { touch -t 202001010000 "$1"; }

report_protection baseline
# What `vitest run` leaves behind with Vite 8 and vitest 5 defaults.
fresh "$artifact/.vite/deps/_metadata.json"
fresh "$artifact/.vite/vitest/da39a3ee5e6b4b0d3255bfef95601890afd80709/results.json"
fresh "$artifact/.vite-temp/vite.config.ts.timestamp-1764600000000.mjs"
fresh "$artifact/.vitest-cache/CACHEDIR.TAG"
fresh "$artifact/.vitest-cache/2f3d4cc4495037a372de305eb40ef11d745f00f7"
report_protection vite-caches
fresh "$artifact/example/.vite/deps/chunk.js"
report_protection nested-vite-dir
old "$artifact/example/.vite/deps/chunk.js"
fresh "$artifact/.vite-extra/patched.js"
report_protection look-alike-name
old "$artifact/.vite-extra/patched.js"
touch "$artifact/example/index.js"
report_protection package-edit
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'baseline=1\nvite-caches=1\nnested-vite-dir=0\nlook-alike-name=0\npackage-edit=0' ]] || { echo "$output"; return 1; }
}

@test "mole_purge_is_cloud_synced_path matches only exact cloud roots and descendants" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
physical_home="$HOME/cloud-home-physical"
logical_home="$HOME/cloud-home-link"
mkdir -p "$physical_home"
ln -s "$physical_home" "$logical_home"
HOME="$logical_home"
source "$PROJECT_ROOT/lib/clean/purge_shared.sh"

mole_purge_is_cloud_synced_path "$HOME/Library/CloudStorage"
mole_purge_is_cloud_synced_path "$HOME/Library/CloudStorage/Provider/project/target"
mole_purge_is_cloud_synced_path "$HOME/Library/Mobile Documents"
mole_purge_is_cloud_synced_path "$HOME/Library/Mobile Documents/com~apple~CloudDocs/project/node_modules"
mole_purge_is_cloud_synced_path "$physical_home/Library/CloudStorage/Provider/project/target"
mole_purge_is_cloud_synced_path "$physical_home/Library/Mobile Documents/com~apple~CloudDocs/project/node_modules"

if mole_purge_is_cloud_synced_path "$HOME/Library/CloudStorageBackup/project/target"; then
	exit 1
fi
if mole_purge_is_cloud_synced_path "$HOME/Library/Mobile Documents-old/project/target"; then
	exit 1
fi
if mole_purge_is_cloud_synced_path "$physical_home/Library/CloudStorageBackup/project/target"; then
	exit 1
fi
if mole_purge_is_cloud_synced_path "$physical_home/Library/Mobile Documents-old/project/target"; then
	exit 1
fi
EOF

	[ "$status" -eq 0 ] || return 1
}

@test "is_safe_project_artifact: rejects shallow paths (protection against accidents)" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact '$HOME/www/node_modules' '$HOME/www'; then
            echo 'UNSAFE'
        else
            echo 'SAFE'
        fi
    ")
	[[ "$result" == "SAFE" ]]
}

@test "is_safe_project_artifact: allows proper project artifacts" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact '$HOME/www/myproject/node_modules' '$HOME/www'; then
            echo 'ALLOWED'
        else
            echo 'BLOCKED'
        fi
    ")
	[[ "$result" == "ALLOWED" ]]
}

@test "is_safe_project_artifact: rejects non-absolute paths" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact 'relative/path/node_modules' '$HOME/www'; then
            echo 'UNSAFE'
        else
            echo 'SAFE'
        fi
    ")
	[[ "$result" == "SAFE" ]]
}

@test "is_safe_project_artifact: validates depth calculation" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact '$HOME/www/project/subdir/node_modules' '$HOME/www'; then
            echo 'ALLOWED'
        else
            echo 'BLOCKED'
        fi
    ")
	[[ "$result" == "ALLOWED" ]]
}

@test "is_safe_project_artifact: allows direct child when search path is project root" {
	mkdir -p "$HOME/single-project/node_modules"
	touch "$HOME/single-project/package.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact '$HOME/single-project/node_modules' '$HOME/single-project'; then
            echo 'ALLOWED'
        else
            echo 'BLOCKED'
        fi
    ")

	[[ "$result" == "ALLOWED" ]]
}

@test "is_safe_project_artifact: accepts physical path under symlinked search root" {
	mkdir -p "$HOME/www/real/proj/node_modules"
	touch "$HOME/www/real/proj/package.json"
	ln -s "$HOME/www/real" "$HOME/www/link"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact '$HOME/www/real/proj/node_modules' '$HOME/www/link/proj'; then
            echo 'ALLOWED'
        else
            echo 'BLOCKED'
        fi
    ")

	[[ "$result" == "ALLOWED" ]]
}

@test "is_safe_configured_purge_artifact rejects paths outside configured roots" {
	mkdir -p "$HOME/www/project/node_modules" "$HOME/dev/other/node_modules"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        PURGE_SEARCH_PATHS=('$HOME/www')
        if is_safe_configured_purge_artifact '$HOME/dev/other/node_modules'; then
            echo 'UNSAFE'
        else
            echo 'BLOCKED'
        fi
    ")

	[[ "$result" == "BLOCKED" ]]
}

@test "is_safe_configured_purge_artifact checks a lexical owner before unrelated roots" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
PURGE_SEARCH_PATHS=("$HOME/unrelated" "$HOME/projects")
is_safe_project_artifact() {
	printf '%s\n' "$2" >> "$HOME/safety-roots"
	[[ "$2" == "$HOME/projects" ]]
}
is_safe_configured_purge_artifact "$HOME/projects/app/node_modules"
printf 'CALLS=%s ROOT=%s\n' \
	"$(wc -l < "$HOME/safety-roots" | tr -d ' ')" \
	"$(cat "$HOME/safety-roots")"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "CALLS=1 ROOT=$HOME/projects" ]] || return 1
}

@test "is_safe_configured_purge_artifact preserves physical alias fallback" {
	mkdir -p "$HOME/www/real/proj/node_modules"
	touch "$HOME/www/real/proj/package.json"
	ln -s "$HOME/www/real" "$HOME/www/link"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        PURGE_SEARCH_PATHS=('$HOME/www/link/proj')
        if is_safe_configured_purge_artifact '$HOME/www/real/proj/node_modules'; then
            echo 'ALLOWED'
        else
            echo 'BLOCKED'
        fi
    ")

	[[ "$result" == "ALLOWED" ]]
}

@test "compact_purge_scan_path keeps the tail of long purge paths visible" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_SKIP_MAIN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"
compact_purge_scan_path "$HOME/projects/team/service/very/deep/component/node_modules" 32
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == ".../deep/component/node_modules" ]]
}

@test "compact_purge_menu_path keeps the project tail visible" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
compact_purge_menu_path "$HOME/projects/team/service/very/deep/component/node_modules" 32
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == ".../deep/component/node_modules" ]]
}

@test "compact_purge_menu_path respects display width for a long CJK segment" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
result=$(compact_purge_menu_path '/项目项目项目项目项目项目项目项目项目项目项目项目' 10)
printf '%s\n' "$result"
[[ $(get_display_width "$result") -le 10 ]]
EOF

	[ "$status" -eq 0 ] || return 1
}

@test "format_purge_display preserves the cloud marker while compacting paths" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
result=$(format_purge_display '[cloud] ~/Library/CloudStorage/Provider/company/team/very/deep/project' node_modules 1GB 48)
printf '%s\n' "$result"
[[ "$result" == "[cloud] "* ]] || exit 1
[[ $(get_display_width "$result") -le 48 ]]
EOF

	[ "$status" -eq 0 ] || return 1
}

@test "format_purge_target_path rewrites home with tilde" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
format_purge_target_path "$HOME/www/app/node_modules"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == \~/www/app/node_modules ]]
}

@test "find_purge_project_root_for_artifact prefers the owning monorepo" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

artifact="$HOME/www/obelisk/apps/web/node_modules"
mkdir -p "$artifact"
touch "$HOME/www/obelisk/pnpm-workspace.yaml"
touch "$HOME/www/obelisk/apps/web/package.json"

find_purge_project_root_for_artifact "$artifact"
EOF

	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$HOME/www/obelisk" ] || return 1
}

@test "find_purge_project_root_for_artifact prefers a worktree over its nested package" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

artifact="$HOME/.codex/worktrees/obelisk/apps/web/node_modules"
mkdir -p "$artifact"
touch "$HOME/.codex/worktrees/obelisk/.git"
touch "$HOME/.codex/worktrees/obelisk/apps/web/package.json"

find_purge_project_root_for_artifact "$artifact"
EOF

	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$HOME/.codex/worktrees/obelisk" ] || return 1
}

@test "filter_nested_artifacts: removes nested node_modules" {
	mkdir -p "$HOME/www/project/node_modules/package/node_modules"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        printf '%s\n' '$HOME/www/project/node_modules' '$HOME/www/project/node_modules/package/node_modules' | \
        filter_nested_artifacts | wc -l | tr -d ' '
    ")

	[[ "$result" == "1" ]]
}

@test "filter_nested_artifacts: keeps independent artifacts" {
	mkdir -p "$HOME/www/project1/node_modules"
	mkdir -p "$HOME/www/project2/target"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        printf '%s\n' '$HOME/www/project1/node_modules' '$HOME/www/project2/target' | \
        filter_nested_artifacts | wc -l | tr -d ' '
    ")

	[[ "$result" == "2" ]]
}

@test "filter_nested_artifacts: removes Xcode build subdirectories (Mac projects)" {
	# Simulate Mac Xcode project with nested .build directories:
	# ~/www/testapp/build
	# ~/www/testapp/build/Framework.build
	# ~/www/testapp/build/Package.build
	mkdir -p "$HOME/www/testapp/build/Framework.build"
	mkdir -p "$HOME/www/testapp/build/Package.build"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        printf '%s\n' \
            '$HOME/www/testapp/build' \
            '$HOME/www/testapp/build/Framework.build' \
            '$HOME/www/testapp/build/Package.build' | \
        filter_nested_artifacts | wc -l | tr -d ' '
    ")

	# Should only keep the top-level 'build' directory, filtering out nested .build dirs
	[[ "$result" == "1" ]]
}

@test "purge content probes share the result-filter deadline (#1679)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture="$HOME/deadline-probes"
mkdir -p "$fixture/project/build"
touch "$fixture/project/.git"
run_with_timeout() {
    printf '%s\n' "$1" >> "$fixture/budgets"
    return 0
}
SECONDS=0
printf '%s\n' "$fixture/project/build" | filter_protected_artifacts 4
[[ $(wc -l < "$fixture/budgets") -ge 2 ]] || exit 1
while IFS= read -r budget; do
    [[ "$budget" -gt 0 && "$budget" -le 4 ]] || exit 1
done < "$fixture/budgets"
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"deadline-probes/project/build"* ]] || return 1
}

@test "purge discards a root when its final content probe exhausts the budget (#1679)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MO_USE_FIND=1 MO_PURGE_SCAN_TIMEOUT_SEC=2 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture="$HOME/deadline-root"
mkdir -p "$fixture/project/node_modules"
touch "$fixture/project/package.json"
purge_artifact_has_authored_content() {
    printf 'CONTENT_PROBE\n' >> "$fixture/trace"
    sleep 3
    return 1
}
result=0
scan_purge_targets "$fixture" "$fixture/result" || result=$?
[[ $(cat "$fixture/trace") == CONTENT_PROBE ]] || exit 1
mole_rc_timeout "$result" || exit 1
[[ ! -s "$fixture/result" ]] || exit 1
[[ ! -e "$fixture/result.processed" ]] || exit 1
printf 'INCOMPLETE_ROOT_KEPT\n'
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"INCOMPLETE_ROOT_KEPT"* ]] || return 1
}

# Vendor protection unit tests
@test "is_rails_project_root: detects valid Rails project" {
	mkdir -p "$HOME/www/test-rails/config"
	mkdir -p "$HOME/www/test-rails/bin"
	touch "$HOME/www/test-rails/config/application.rb"
	touch "$HOME/www/test-rails/Gemfile"
	touch "$HOME/www/test-rails/bin/rails"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_rails_project_root '$HOME/www/test-rails'; then
            echo 'YES'
        else
            echo 'NO'
        fi
    ")

	[[ "$result" == "YES" ]]
}

@test "is_rails_project_root: rejects non-Rails directory" {
	mkdir -p "$HOME/www/not-rails"
	touch "$HOME/www/not-rails/package.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_rails_project_root '$HOME/www/not-rails'; then
            echo 'YES'
        else
            echo 'NO'
        fi
    ")

	[[ "$result" == "NO" ]]
}

@test "is_go_project_root: detects valid Go project" {
	mkdir -p "$HOME/www/test-go"
	touch "$HOME/www/test-go/go.mod"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_go_project_root '$HOME/www/test-go'; then
            echo 'YES'
        else
            echo 'NO'
        fi
    ")

	[[ "$result" == "YES" ]]
}

@test "is_php_project_root: detects valid PHP Composer project" {
	mkdir -p "$HOME/www/test-php"
	touch "$HOME/www/test-php/composer.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_php_project_root '$HOME/www/test-php'; then
            echo 'YES'
        else
            echo 'NO'
        fi
    ")

	[[ "$result" == "YES" ]]
}

@test "is_protected_vendor_dir: protects Rails vendor" {
	mkdir -p "$HOME/www/rails-app/vendor"
	mkdir -p "$HOME/www/rails-app/config"
	touch "$HOME/www/rails-app/config/application.rb"
	touch "$HOME/www/rails-app/Gemfile"
	touch "$HOME/www/rails-app/config/environment.rb"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_vendor_dir '$HOME/www/rails-app/vendor'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	[[ "$result" == "PROTECTED" ]]
}

@test "is_protected_vendor_dir: does not protect PHP vendor" {
	mkdir -p "$HOME/www/php-app/vendor"
	touch "$HOME/www/php-app/composer.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_vendor_dir '$HOME/www/php-app/vendor'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	[[ "$result" == "NOT_PROTECTED" ]]
}

@test "is_project_container detects project indicators" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/Workspace2/project"
touch "$HOME/Workspace2/project/package.json"
if is_project_container "$HOME/Workspace2" 2; then
    echo "yes"
fi
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"yes"* ]]
}

@test "is_project_container rejects purge targets so artifacts are never scanned into (#1459)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

# Every npm package ships package.json, the first project indicator, so a
# stray ~/node_modules matches the container probe unless targets are rejected.
mkdir -p "$HOME/node_modules/markdown-it/dist"
printf '{"name":"markdown-it"}' > "$HOME/node_modules/markdown-it/package.json"
mkdir -p "$HOME/vendor/acme/lib"
printf '{"name":"acme/lib"}' > "$HOME/vendor/acme/composer.json"
mkdir -p "$HOME/Pods/SomePod"
printf 'x' > "$HOME/Pods/SomePod/Package.swift"

for artifact in node_modules vendor Pods; do
    if is_project_container "$HOME/$artifact" 2; then
        echo "FAIL: $artifact classified as container"
        exit 1
    fi
done

# A directory that is not a purge target still works.
mkdir -p "$HOME/Sources/app"
touch "$HOME/Sources/app/package.json"
is_project_container "$HOME/Sources" 2 || exit 1
echo ok
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"ok"* ]]
}

@test "purge emits no candidates inside a stray home-level node_modules (#1459)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

mkdir -p "$HOME/node_modules/markdown-it/dist" "$HOME/node_modules/khroma/build"
printf '{"name":"markdown-it"}' > "$HOME/node_modules/markdown-it/package.json"
printf '{"name":"khroma"}' > "$HOME/node_modules/khroma/package.json"

# Deleting node_modules/<pkg>/dist leaves the package half-installed and needs
# a network restore, so the container must never be discovered as a scan root.
if discover_project_dirs | grep -q "^$HOME/node_modules$"; then
    echo "FAIL: stray node_modules discovered as a purge search path"
    exit 1
fi
echo ok
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"ok"* ]]
}

@test "discover_project_dirs includes detected containers" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/CustomProjects/app"
touch "$HOME/CustomProjects/app/go.mod"
discover_project_dirs | grep -q "$HOME/CustomProjects"
EOF

	[ "$status" -eq 0 ]
}

@test "discover_project_dirs includes agent worktree containers" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.codex/worktrees/checkout/node_modules"
discover_project_dirs | grep -q "^$HOME/.codex/worktrees$"
EOF

	[ "$status" -eq 0 ]
}

@test "discover_project_dirs includes the T3 Code worktree container" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.t3/worktrees/project/checkout/node_modules"
discover_project_dirs | grep -q "^$HOME/.t3/worktrees$"
EOF

	[ "$status" -eq 0 ]
}

@test "T3 Code worktree discovery leaves the rest of its data directory out of scope" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.t3/worktrees/project/checkout" "$HOME/.t3/userdata" "$HOME/.t3/scratch"
discover_project_dirs | grep "/.t3" || true
EOF

	[ "$status" -eq 0 ]
	[ "$output" = "$HOME/.t3/worktrees" ] || return 1
}

@test "discover_project_dirs still ignores unlisted dot directories" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.local/share/app"
touch "$HOME/.local/share/app/package.json"
if discover_project_dirs | grep -q "$HOME/.local"; then
	echo "leaked"
fi
EOF

	[ "$status" -eq 0 ]
	[[ "$output" != *"leaked"* ]] || return 1
}

@test "agent worktree container does not allow direct-child artifact removal" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.codex/worktrees/node_modules"
mkdir -p "$HOME/.codex/worktrees/checkout/node_modules"
if is_safe_project_artifact "$HOME/.codex/worktrees/node_modules" "$HOME/.codex/worktrees"; then
	echo "direct-child-allowed"
fi
if is_safe_project_artifact "$HOME/.codex/worktrees/checkout/node_modules" "$HOME/.codex/worktrees"; then
	echo "nested-allowed"
fi
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"nested-allowed"* ]] || return 1
	[[ "$output" != *"direct-child-allowed"* ]] || return 1
}

@test "save_discovered_paths writes config with tilde" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
save_discovered_paths "$HOME/Projects"
grep -q "^~/" "$HOME/.config/mole/purge_paths"
EOF

	[ "$status" -eq 0 ]
}

@test "purge terminal preserves focus across resize and supports project navigation" {
	command -v python3 >/dev/null 2>&1 || skip "python3 not available"
	run python3 "$PROJECT_ROOT/tests/purge_menu_pty.py"
	[ "$status" -eq 0 ]
}

@test "select_purge_categories returns failure on empty input" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
if select_purge_categories; then
    exit 1
fi
EOF

	[ "$status" -eq 0 ]
}

@test "select_purge_categories restores caller EXIT/INT/TERM traps" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
trap 'echo parent-exit' EXIT
trap 'echo parent-int' INT
trap 'echo parent-term' TERM

before_exit=$(trap -p EXIT)
before_int=$(trap -p INT)
before_term=$(trap -p TERM)

PURGE_CATEGORY_SIZES="1"
PURGE_RECENT_CATEGORIES="false"
select_purge_categories "demo" <<< $'\n' > /dev/null 2>&1 || true

after_exit=$(trap -p EXIT)
after_int=$(trap -p INT)
after_term=$(trap -p TERM)

if [[ "$before_exit" == "$after_exit" && "$before_int" == "$after_int" && "$before_term" == "$after_term" ]]; then
    echo "PASS"
else
    echo "FAIL"
    echo "before_exit=$before_exit"
    echo "after_exit=$after_exit"
    echo "before_int=$before_int"
    echo "after_int=$after_int"
    echo "before_term=$before_term"
    echo "after_term=$after_term"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS"* ]]
}

@test "select_purge_categories keeps the caller's handle_interrupt for later signals" {
    # bin/purge.sh arms `trap handle_interrupt INT TERM` before the menu and
    # relies on it through the removal phase that follows the menu.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
handle_interrupt() {
    echo OUTER_INTERRUPT_MARKER
    exit 130
}
trap handle_interrupt INT TERM
original_interrupt=$(declare -f handle_interrupt)

PURGE_CATEGORY_SIZES="1"
PURGE_RECENT_CATEGORIES="false"
select_purge_categories "demo" <<< $'\n' > /dev/null 2>&1 || true

current_interrupt=$(declare -f handle_interrupt)
[[ "$current_interrupt" == "$original_interrupt" ]] || {
    printf 'caller handle_interrupt function was replaced:\n%s\n' "$current_interrupt" >&2
    exit 1
}
kill -TERM $$
echo AFTER_SIGNAL
EOF

    [ "$status" -eq 130 ] || { echo "status=$status $output"; return 1; }
    [[ "$output" == *OUTER_INTERRUPT_MARKER* ]] || return 1
    [[ "$output" != *AFTER_SIGNAL* ]] || return 1
}

@test "select_purge_categories names the destructive choice and keeps project skip visible when narrow" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

tput() {
	[[ "${1:-}" == "cols" ]] && printf '32\n'
}
PURGE_CATEGORY_SIZES="1"
PURGE_RECENT_CATEGORIES="false"
if select_purge_categories "~/work/obelisk 4KB | node_modules" <<< $'q\n'; then
	exit 1
fi
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Select Artifacts to Purge"* ]] || return 1
	[[ "$output" == *"X Skip"* ]] || return 1
	[[ "$output" != *"Select Categories to Clean"* ]] || return 1
}

@test "select_purge_categories shows exact project boundaries and selection feedback" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

tput() {
	case "${1:-}" in
		cols) printf '100\n' ;;
		lines) printf '24\n' ;;
	esac
}
PURGE_CATEGORY_SIZES="100,50,25"
PURGE_CATEGORY_PROJECT_IDS_ARRAY=("project-a" "project-a" "project-b")
PURGE_CATEGORY_PROJECT_PATHS_ARRAY=("~/work/obelisk" "~/work/obelisk" "~/work/atlas")
PURGE_CATEGORY_SIZE_UNKNOWN_FLAGS_ARRAY=("false" "false" "false")
select_purge_categories "A node_modules" "A dist" "B target" <<< $'x\n'
printf 'RESULT=%s\n' "$PURGE_SELECTION_RESULT"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"┌ ~/work/obelisk"* ]] || return 1
	[[ "$output" == *"└ ~/work/obelisk"* ]] || return 1
	[[ "$output" == *"─ ~/work/atlas"* ]] || return 1
	[[ "$output" == *"~/work/obelisk · 154KB · 2/2 selected"* ]] || return 1
	[[ "$output" == *"~/work/atlas · 26KB · 1/1 selected"* ]] || return 1
	[[ "$output" == *"RESULT=2"* ]] || return 1
}

@test "select_purge_categories skips every artifact with the current project ID" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

PURGE_CATEGORY_SIZES="1,2,3"
PURGE_CATEGORY_PROJECT_IDS_ARRAY=("project-a" "project-a" "project-b")
select_purge_categories "A node_modules" "A dist" "B target" <<< $'x\n' > /dev/null
printf 'RESULT=%s\n' "$PURGE_SELECTION_RESULT"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"RESULT=2"* ]] || return 1
}

@test "select_purge_categories skips only the current row without a project ID" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

PURGE_CATEGORY_SIZES="1,2"
PURGE_CATEGORY_PROJECT_IDS_ARRAY=("" "project-a")
select_purge_categories "Unknown node_modules" "A dist" <<< $'x\n' > /dev/null
printf 'RESULT=%s\n' "$PURGE_SELECTION_RESULT"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"RESULT=1"* ]] || return 1
}

@test "select_purge_categories does not group same-named projects" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

PURGE_CATEGORY_SIZES="1,2"
PURGE_CATEGORY_PROJECT_IDS_ARRAY=("inode:1:10" "inode:1:20")
select_purge_categories "~/client-a/obelisk node_modules" "~/client-b/obelisk dist" <<< $'x\n' > /dev/null
printf 'RESULT=%s\n' "$PURGE_SELECTION_RESULT"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"RESULT=1"* ]] || return 1
}

@test "purge search jumps by exact project path without changing other selections" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
PURGE_CATEGORY_SIZES="1,2,3"
PURGE_CATEGORY_PROJECT_IDS_ARRAY=("a" "b" "c")
PURGE_CATEGORY_PROJECT_PATHS_ARRAY=("~/client-a/obelisk" "~/client-b/obelisk" "~/client-c/atlas")
# Search is case-insensitive and accepts vim navigation letters as query text.
select_purge_categories "node_modules" "dist" "target" <<< $'/CLIENT-B\n \n' >/dev/null
[[ "$PURGE_SELECTION_RESULT" == "0,2" ]] || exit 1
# Searching must restore the caller's shell matching mode.
if shopt -q nocasematch; then exit 1; fi
PURGE_CATEGORY_PROJECT_PATHS_ARRAY[1]="~/client-b/项目"
LC_ALL=C select_purge_categories "node_modules" "dist" "target" <<< $'/项目\n \n' >/dev/null
[[ "$PURGE_SELECTION_RESULT" == "0,2" ]]
EOF
	[ "$status" -eq 0 ]
}

@test "purge selection and final confirmation cancel when input closes" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
PURGE_CATEGORY_SIZES="1"
PURGE_RECENT_CATEGORIES="false"
if select_purge_categories "node_modules" </dev/null; then exit 91; fi
if confirm_purge_cleanup 1 1 0 0 </dev/null; then exit 92; fi
EOF
	[ "$status" -eq 0 ]
}

@test "confirm_purge_cleanup accepts Enter" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
drain_pending_input() { :; }
confirm_purge_cleanup 2 1024 0 0 <<< ''
EOF

	[ "$status" -eq 0 ]
}

@test "confirm_purge_cleanup shows selected paths" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
drain_pending_input() { :; }
confirm_purge_cleanup 2 1024 0 0 "~/www/app/node_modules" "~/www/app/dist" <<< ''
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"Selected paths:"* ]] || return 1
	[[ "$output" == *"~/www/app/node_modules"* ]] || return 1
	[[ "$output" == *"~/www/app/dist"* ]]
}

@test "confirm_purge_cleanup warns once before confirming cloud-synced artifacts" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
drain_pending_input() { :; }
confirm_purge_cleanup 2 1024 0 1 "[cloud] ~/Library/CloudStorage/Provider/app/target" "~/www/app/dist" <<< ''
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Cloud-synced artifacts may also be removed from other devices."* ]] || return 1
	[[ "$output" == *"mo purge --paths"* ]] || return 1
	local warning_count
	warning_count=$(printf '%s\n' "$output" | grep -cF "Cloud-synced artifacts may also be removed from other devices.")
	[ "$warning_count" -eq 1 ] || return 1
	local warning_line prompt_line
	warning_line=$(printf '%s\n' "$output" | grep -nF "Cloud-synced artifacts may also be removed from other devices." | cut -d: -f1)
	prompt_line=$(printf '%s\n' "$output" | grep -nF "Remove 2 artifacts" | cut -d: -f1)
	[ "$warning_line" -lt "$prompt_line" ] || return 1
}

@test "confirm_purge_cleanup cancels on ESC" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
drain_pending_input() { :; }
confirm_purge_cleanup 2 1024 0 0 <<< $'\033'
EOF

    [ "$status" -eq 1 ]
}

@test "is_protected_vendor_dir: protects Go vendor" {
	mkdir -p "$HOME/www/go-app/vendor"
	touch "$HOME/www/go-app/go.mod"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_vendor_dir '$HOME/www/go-app/vendor'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	[[ "$result" == "PROTECTED" ]]
}

@test "is_protected_vendor_dir: protects unknown vendor (conservative)" {
	mkdir -p "$HOME/www/unknown-app/vendor"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_vendor_dir '$HOME/www/unknown-app/vendor'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	[[ "$result" == "PROTECTED" ]]
}

@test "is_protected_purge_artifact: handles vendor directories correctly" {
	mkdir -p "$HOME/www/php-app/vendor"
	touch "$HOME/www/php-app/composer.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_purge_artifact '$HOME/www/php-app/vendor'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	# PHP vendor should not be protected
	[[ "$result" == "NOT_PROTECTED" ]]
}

@test "is_protected_purge_artifact: preserves node_modules without reinstall evidence" {
	mkdir -p "$HOME/www/app/node_modules"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_purge_artifact '$HOME/www/app/node_modules'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	# A directory name alone is not reinstall evidence.
	[[ "$result" == "PROTECTED" ]]
}

@test "is_protected_purge_artifact avoids basename and dirname subprocesses" {
	mkdir -p "$HOME/dotnet-app/bin/Debug"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
basename() { return 99; }
dirname() { return 99; }
is_protected_purge_artifact "$HOME/dotnet-app/bin"
EOF

	[ "$status" -eq 0 ]
}

# Integration tests
@test "scan_purge_targets: skips Rails vendor directory" {
	mkdir -p "$HOME/www/rails-app/vendor/javascript"
	mkdir -p "$HOME/www/rails-app/config"
	touch "$HOME/www/rails-app/config/application.rb"
	touch "$HOME/www/rails-app/Gemfile"
	mkdir -p "$HOME/www/rails-app/bin"
	touch "$HOME/www/rails-app/bin/rails"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/rails-app/vendor' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'SKIPPED'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "SKIPPED" ]]
}

@test "scan_purge_targets: cleans PHP Composer vendor directory" {
	mkdir -p "$HOME/www/php-app/vendor"
	touch "$HOME/www/php-app/composer.json"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/php-app/vendor' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'MISSING'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: skips Go vendor directory" {
	mkdir -p "$HOME/www/go-app/vendor"
	touch "$HOME/www/go-app/go.mod"
	touch "$HOME/www/go-app/go.sum"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/go-app/vendor' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'SKIPPED'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "SKIPPED" ]]
}

@test "scan_purge_targets: skips unknown vendor directory" {
	# Create a vendor directory without any project file
	mkdir -p "$HOME/www/unknown-app/vendor"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/unknown-app/vendor' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'SKIPPED'
        fi
    ")

	rm -f "$scan_output"

	# Unknown vendor should be protected (conservative approach)
	[[ "$result" == "SKIPPED" ]]
}

@test "scan_purge_targets: finds direct-child artifacts in project root with find mode" {
	mkdir -p "$HOME/single-project/node_modules"
	touch "$HOME/single-project/package.json"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
purge_node_modules_is_protected() { return 1; }
        MO_USE_FIND=1 scan_purge_targets '$HOME/single-project' '$scan_output'
        if grep -q '$HOME/single-project/node_modules' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'MISSING'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: includes Terragrunt cache in project root with find mode" {
	mkdir -p "$HOME/terragrunt-project/.terragrunt-cache"
	touch "$HOME/terragrunt-project/terragrunt.hcl"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        MO_USE_FIND=1 scan_purge_targets '$HOME/terragrunt-project' '$scan_output'
        if grep -q '$HOME/terragrunt-project/.terragrunt-cache' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'MISSING'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: supports trailing slash search path in find mode" {
	mkdir -p "$HOME/single-project/node_modules"
	touch "$HOME/single-project/package.json"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
purge_node_modules_is_protected() { return 1; }
        MO_USE_FIND=1 scan_purge_targets '$HOME/single-project/' '$scan_output'
        if grep -q '$HOME/single-project/node_modules' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'MISSING'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: includes valid CACHEDIR.TAG directories in find mode" {
	mkdir -p "$HOME/www/python-app/.custom-cache"
	touch "$HOME/www/python-app/pyproject.toml"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n' > "$HOME/www/python-app/.custom-cache/CACHEDIR.TAG"

	scan_output=$(mktemp)
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        MO_USE_FIND=1 scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/python-app/.custom-cache' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")
	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: a backup tool's CACHEDIR.TAG proves nothing outside a build output name" {
	mkdir -p "$HOME/www/python-app/VMs" "$HOME/www/python-app/build" "$HOME/www/python-app/cargo-out"
	touch "$HOME/www/python-app/pyproject.toml"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n# restic\n' > "$HOME/www/python-app/VMs/CACHEDIR.TAG"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n' > "$HOME/www/python-app/build/CACHEDIR.TAG"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n' > "$HOME/www/python-app/cargo-out/CACHEDIR.TAG"

	scan_output=$(mktemp)
	run /bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        MO_USE_FIND=1 scan_purge_targets '$HOME/www' '$scan_output'
        cat '$scan_output'
    "
	rm -f "$scan_output"

	[ "$status" -eq 0 ]
	[[ "$output" != *"/python-app/VMs"* ]] || return 1
	[[ "$output" == *"/python-app/build"* ]] || return 1
	[[ "$output" == *"/python-app/cargo-out"* ]] || return 1
}

@test "scan_purge_targets: ignores invalid CACHEDIR.TAG signatures" {
	mkdir -p "$HOME/www/python-app/.custom-cache"
	touch "$HOME/www/python-app/pyproject.toml"
	printf 'Signature: invalid\n' > "$HOME/www/python-app/.custom-cache/CACHEDIR.TAG"

	scan_output=$(mktemp)
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        MO_USE_FIND=1 scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/python-app/.custom-cache' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")
	rm -f "$scan_output"

	[[ "$result" == "NOT_FOUND" ]]
}

@test "scan_purge_targets: keeps CACHEDIR.TAG under Library out of purge scans" {
	mkdir -p "$HOME/www/python-app/Library/fontconfig-cache"
	touch "$HOME/www/python-app/pyproject.toml"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n' > "$HOME/www/python-app/Library/fontconfig-cache/CACHEDIR.TAG"

	scan_output=$(mktemp)
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        MO_USE_FIND=1 scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/python-app/Library/fontconfig-cache' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")
	rm -f "$scan_output"

	[[ "$result" == "NOT_FOUND" ]]
}

@test "scan_purge_targets: trusts empty fd result without falling back to find" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/empty-project"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-bin"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/fd" <<'EOF'
#!/bin/bash
exit 0
EOF
	chmod +x "$mock_bin/fd"
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
echo find-called >> "$HOME/find-called"
exit 0
EOF
	chmod +x "$mock_bin/find"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" /bin/bash --noprofile --norc <<EOF
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
scan_purge_targets "$HOME/www" "$scan_output"
MO_DEBUG=1 scan_purge_targets "$HOME/www" "$scan_output"
[[ ! -e "$HOME/find-called" ]] || exit 1
[[ -f "$scan_output" ]] || exit 1
[[ ! -s "$scan_output" ]] || exit 1
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ]
}

@test "scan_purge_targets: prunes matched artifacts from target and tag scans" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-pruned-fd"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/fd" <<'EOF'
#!/bin/bash
args=" $* "
case "$args" in
    *" --type d "*)
        [[ "$args" == *" --prune "* ]] || exit 9
        printf '%s\n' "$HOME/www/test-project/node_modules"
        ;;
    *" --type f "*)
        [[ "$args" == *" --exclude node_modules "* ]] || exit 10
        ;;
    *) exit 11 ;;
esac
EOF
	chmod +x "$mock_bin/fd"
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
printf 'find-called\n' >> "$HOME/find-called"
exit 12
EOF
	chmod +x "$mock_bin/find"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
scan_purge_targets "$HOME/www" "$SCAN_OUTPUT"
[[ ! -e "$HOME/find-called" ]] || exit 1
grep -Fx "$HOME/www/test-project/node_modules" "$SCAN_OUTPUT"
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "$HOME/www/test-project/node_modules" ]] || return 1
}

@test "scan_purge_targets: removes nested candidates before physical safety checks" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules/nested/dist"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-nested-fd"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/fd" <<'EOF'
#!/bin/bash
args=" $* "
if [[ "$args" == *" --type d "* ]]; then
    printf '%s\n' \
        "$HOME/www/test-project/node_modules" \
        "$HOME/www/test-project/node_modules/nested/dist"
fi
EOF
	chmod +x "$mock_bin/fd"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
is_safe_project_artifact() {
    printf '%s\n' "$1" >> "$HOME/safety-calls"
    return 0
}
scan_purge_targets "$HOME/www" "$SCAN_OUTPUT"
grep -Fx "$HOME/www/test-project/node_modules" "$SCAN_OUTPUT"
[[ "$(wc -l < "$HOME/safety-calls" | tr -d ' ')" -eq 1 ]]
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "$HOME/www/test-project/node_modules" ]] || return 1
}

@test "scan_purge_targets: discards a failed find target scan prefix" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-find-target-failure"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
printf '%s\n' "$HOME/www/test-project/node_modules"
exit 7
EOF
	chmod +x "$mock_bin/find"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
_MOLE_PURGE_FIND=find  # route the purge walk through the stub

scan_status=0
MO_USE_FIND=1 scan_purge_targets "$HOME/www" "$SCAN_OUTPUT" || scan_status=$?
printf 'STATUS=%s\n' "$scan_status"
[[ ! -s "$SCAN_OUTPUT" ]] || exit 1
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"STATUS=7"* ]] || return 1
}

@test "scan_purge_targets: discards target results when the tag scan fails" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-find-tag-failure"
	mkdir -p "$mock_bin"
	# One walk lists targets and tags (#1666); it fails after printing both.
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
args=" $* "
[[ "$args" == *" -type f "* ]] || exit 8
printf '%s\n' "$HOME/www/test-project/node_modules"
printf '%s\n' "$HOME/www/test-project/.cache/CACHEDIR.TAG"
exit 9
EOF
	chmod +x "$mock_bin/find"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
_MOLE_PURGE_FIND=find  # route the purge walk through the stub

scan_status=0
MO_USE_FIND=1 scan_purge_targets "$HOME/www" "$SCAN_OUTPUT" || scan_status=$?
printf 'STATUS=%s\n' "$scan_status"
[[ ! -s "$SCAN_OUTPUT" ]] || exit 1
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"STATUS=9"* ]] || return 1
}

@test "scan_purge_targets: shares one deadline across fd stages and fallback" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-shared-scan-deadline"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/fd" <<'EOF'
#!/bin/bash
printf '%s\n' "$HOME/www/test-project/node_modules"
EOF
	chmod +x "$mock_bin/fd"
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
printf 'find-called\n' >> "$HOME/find-called"
exit 0
EOF
	chmod +x "$mock_bin/find"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

_mole_timeout_with_deadline() {
	local calls=0
	[[ -f "$HOME/deadline-calls" ]] && calls="$(cat "$HOME/deadline-calls")"
	calls=$((calls + 1))
	printf '%s\n' "$calls" > "$HOME/deadline-calls"
	if [[ $calls -gt 1 ]]; then
		return 124
	fi
	printf '5\n'
}

scan_status=0
scan_purge_targets "$HOME/www" "$SCAN_OUTPUT" || scan_status=$?
printf 'STATUS=%s CALLS=%s\n' "$scan_status" "$(cat "$HOME/deadline-calls")"
[[ "$scan_status" -eq 124 ]] || exit 1
[[ ! -s "$SCAN_OUTPUT" ]] || exit 1
[[ ! -e "$HOME/find-called" ]] || exit 1
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "STATUS=124 CALLS=3" ]] || return 1
}

@test "scan_purge_targets: does not rediscover completed fd results after filtering fails" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/filter-failure.XXXXXX")
mkdir -p "$fixture/project/node_modules" "$fixture/bin"
cat > "$fixture/bin/fd" <<'STUB'
#!/bin/bash
case " $* " in
    *" --type d "*) printf '%s\n' "$FIXTURE/project/node_modules" ;;
esac
exit 0
STUB
cat > "$fixture/bin/find" <<'STUB'
#!/bin/bash
printf 'FIND_CALLED\n' >> "$FIXTURE/find-called"
exit 0
STUB
chmod +x "$fixture/bin/fd" "$fixture/bin/find"
export FIXTURE="$fixture" PATH="$fixture/bin:$PATH"
filter_protected_artifacts() {
    printf 'FILTER_CALLED\n' >> "$fixture/filter-called"
    return 124
}
result=0
MO_DEBUG=1 scan_purge_targets "$fixture" "$fixture/output" || result=$?
printf 'STATUS=%s\n' "$result"
[[ -s "$fixture/filter-called" ]] || exit 1
[[ ! -e "$fixture/find-called" ]] || exit 1
[[ ! -s "$fixture/output" ]] || exit 1
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"STATUS=124"* ]] || return 1
	[[ "$output" == *"Purge result filtering failed (status 124)"* ]] || return 1
	[[ "$output" != *"fd scan failed"* ]] || return 1
}

@test "scan_purge_targets: reports find result filtering failure as its own stage" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/find-filter-failure.XXXXXX")
mkdir -p "$fixture/project/node_modules"
filter_protected_artifacts() { printf 'FILTER_CALLED\n' >&2; return 7; }
result=0
MO_DEBUG=1 MO_USE_FIND=1 scan_purge_targets "$fixture" "$fixture/output" || result=$?
printf 'STATUS=%s\n' "$result"
[[ ! -s "$fixture/output" ]] || exit 1
EOF
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"FILTER_CALLED"* ]] || return 1
	[[ "$output" == *"STATUS=7"* ]] || return 1
	[[ "$output" == *"Purge result filtering failed (status 7)"* ]] || return 1
	[[ "$output" != *"find scan failed"* ]] || return 1
}

@test "scan_purge_targets: bounds nested filtering within the shared deadline" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-slow-nested-filter"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
printf '%s\n' "$HOME/www/test-project/node_modules"
EOF
	chmod +x "$mock_bin/find"
	cat > "$mock_bin/sort" <<'EOF'
#!/bin/bash
sleep 4
/usr/bin/sort "$@"
EOF
	chmod +x "$mock_bin/sort"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		MO_USE_FIND=1 MO_PURGE_SCAN_TIMEOUT_SEC=2 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
SECONDS=0
scan_status=0
scan_purge_targets "$HOME/www" "$SCAN_OUTPUT" || scan_status=$?
printf 'STATUS=%s ELAPSED=%s BYTES=%s\n' \
	"$scan_status" "$SECONDS" "$(wc -c < "$SCAN_OUTPUT" | tr -d ' ')"
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	local elapsed
	elapsed=$(printf '%s\n' "$output" | sed -n 's/.*ELAPSED=\([0-9][0-9]*\).*/\1/p')
	[[ "$output" == STATUS=124*" BYTES=0" ]] || return 1
	[[ "$elapsed" =~ ^[0-9]+$ ]] || return 1
	((elapsed < 4))
}

@test "is_recently_modified: detects recent projects" {
	mkdir -p "$HOME/www/project/node_modules"
	touch "$HOME/www/project/package.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_recently_modified '$HOME/www/project/node_modules'; then
            echo 'RECENT'
        else
            echo 'OLD'
        fi
    ")
	[[ "$result" == "RECENT" ]]
}

@test "is_recently_modified: detects recent contained files under an old artifact directory" {
	mkdir -p "$HOME/www/active-project/node_modules"
	touch "$HOME/www/active-project/node_modules/active.js"
	touch -t 202001010000 "$HOME/www/active-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
is_recently_modified "$HOME/www/active-project/node_modules"
EOF

	[ "$status" -eq 0 ]
}

@test "purge activity ignores contained Finder metadata timestamps (#2157)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
artifact="$HOME/www/finder-activity/target"
mkdir -p "$artifact/debug"
touch -t 202001010000 "$artifact/debug/.DS_Store" "$artifact/debug/.DS_Store.backup" "$artifact"

report_activity() {
    classify_purge_activity "$artifact"
    printf '%s=%s\n' "$1" "$_PURGE_ACTIVITY_STATE"
}

report_activity baseline
touch "$artifact/debug/.DS_Store"
report_activity finder-only
touch "$artifact/debug/.DS_Store.backup"
report_activity other-file
touch -t 202001010000 "$artifact/debug/.DS_Store.backup"
touch "$artifact"
report_activity directory
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'baseline=old\nfinder-only=old\nother-file=recent\ndirectory=recent' ]] || { echo "$output"; return 1; }
}

@test "is_recently_modified: marks old projects correctly" {
	mkdir -p "$HOME/www/old-project/node_modules"
	touch "$HOME/www/old-project/node_modules/old.js"
	touch -t 202001010000 \
		"$HOME/www/old-project/node_modules/old.js" \
		"$HOME/www/old-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
if is_recently_modified "$HOME/www/old-project/node_modules"; then
	exit 99
fi
EOF

	[ "$status" -eq 0 ]
}

@test "is_recently_modified: treats activity probe timeout as uncertain and protected" {
	mkdir -p "$HOME/www/uncertain-project/node_modules"
	touch -t 202001010000 "$HOME/www/uncertain-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() { return 124; }
result=0
is_recently_modified "$HOME/www/uncertain-project/node_modules" || result=$?
[[ "$result" -eq 124 && "$_PURGE_ACTIVITY_STATE" == uncertain ]]
EOF

	[ "$status" -eq 0 ]
}

@test "is_recently_modified: treats activity probe failure as uncertain and protected" {
	mkdir -p "$HOME/www/unreadable-project/node_modules"
	touch -t 202001010000 "$HOME/www/unreadable-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() { return 2; }
is_recently_modified "$HOME/www/unreadable-project/node_modules"
EOF

	[ "$status" -eq 0 ]
}

@test "is_recently_modified: treats exhausted total activity budget as uncertain and protected" {
	mkdir -p "$HOME/www/budget-project/node_modules"
	touch -t 202001010000 "$HOME/www/budget-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
_PURGE_ACTIVITY_DEADLINE_EPOCH=1
is_recently_modified "$HOME/www/budget-project/node_modules"
[[ "$_PURGE_ACTIVITY_STATE" == "uncertain" ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "purge_target_activity_still_safe catches activity after menu review" {
    mkdir -p "$HOME/www/changed-project/node_modules"
    touch "$HOME/www/changed-project/node_modules/active.js"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
if purge_target_activity_still_safe "$HOME/www/changed-project/node_modules" false; then
    exit 90
fi
EOF

    [ "$status" -eq 0 ]
}

@test "purge_target_activity_still_safe honors an explicit recent selection" {
    mkdir -p "$HOME/www/recent-project/node_modules"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_target_activity_still_safe "$HOME/www/recent-project/node_modules" true
EOF

    [ "$status" -eq 0 ]
}

@test "purge targets are configured correctly" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        echo \"\${PURGE_TARGETS[@]}\"
    ")
	[[ "$result" == *"node_modules"* ]] || return 1
	[[ "$result" == *"target"* ]] || return 1
	[[ "$result" == *".terragrunt-cache"* ]]
}

@test "get_dir_size_kb: calculates directory size" {
	mkdir -p "$HOME/www/test-project/node_modules"
	dd if=/dev/zero of="$HOME/www/test-project/node_modules/file.bin" bs=1024 count=1024 2>/dev/null

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        get_dir_size_kb '$HOME/www/test-project/node_modules'
    ")

	[[ "$result" -ge 1000 ]] && [[ "$result" -le 1100 ]]
}

@test "get_dir_size_kb: handles non-existent paths gracefully" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        get_dir_size_kb '$HOME/www/non-existent'
    ")
	[[ "$result" == "0" ]]
}

@test "get_dir_size_kb: returns TIMEOUT when size calculation hangs" {
	mkdir -p "$HOME/www/stuck-project/node_modules"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/project.sh'
        run_with_timeout() { return 124; }
        get_dir_size_kb '$HOME/www/stuck-project/node_modules'
    ")

	[[ "$result" == "TIMEOUT" ]]
}

@test "get_dir_size_kb: returns ERROR when du fails without timing out" {
	mkdir -p "$HOME/www/error-project/node_modules"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/project.sh'
        run_with_timeout() { return 2; }
        get_dir_size_kb '$HOME/www/error-project/node_modules'
    ")

	[[ "$result" == "ERROR" ]]
}

@test "get_dir_size_kb: returns TIMEOUT when the shared size budget is exhausted" {
	mkdir -p "$HOME/www/budget-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
_mole_timeout_with_deadline() { return 124; }
run_with_timeout() {
	printf 'unexpected du call\n' >&2
	return 99
}
get_dir_size_kb "$HOME/www/budget-project/node_modules" "$((SECONDS + 30))"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "TIMEOUT" ]] || return 1
}

@test "purge preserves fd cancellation and rejects its partial filesystem-error output" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
_MOLE_PURGE_FIND=find  # route the purge walk through the stub
mkdir -p "$HOME/probe/project/node_modules" "$HOME/.cache/mole"
touch "$HOME/probe/project/package.json"
fd() { :; }
export MO_USE_FIND=0
run_with_timeout() {
    shift
    case "$1" in
        fd)
            if [[ "$probe_mode" == cancelled ]]; then return 130; fi
            printf '%s\n' "$HOME/probe/project/node_modules"
            printf 'Permission denied\n' >&2
            ;;
        find)
            echo find >> "$HOME/find-trace"
            printf '%s\n' "$HOME/probe/project/node_modules"
            return 1
            ;;
    esac
}
probe_mode=cancelled
result=0
scan_purge_targets "$HOME/probe" "$HOME/scan-result" || result=$?
[[ $result -eq 130 && ! -e "$HOME/find-trace" && ! -s "$HOME/scan-result" ]] || exit 1
probe_mode=unreadable
result=0
scan_purge_targets "$HOME/probe" "$HOME/scan-result" || result=$?
[[ $result -eq 1 && -e "$HOME/find-trace" && ! -s "$HOME/scan-result" ]]
EOF
	[ "$status" -eq 0 ]
}

@test "purge_target_activity_still_safe rechecks an uncertain selection" {
	mkdir -p "$HOME/www/uncertain-project/node_modules"
	touch -t 202001010000 "$HOME/www/uncertain-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() { return 124; }
result=0
purge_target_activity_still_safe "$HOME/www/uncertain-project/node_modules" uncertain || result=$?
[[ "$result" -eq 124 ]]
EOF

	[ "$status" -eq 0 ]
}

@test "purge size pass preserves a fractional timeout override" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
printf 'BUDGET=%s\n' "$(_mole_purge_size_budget_seconds 2.5)"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "BUDGET=3" ]] || return 1
}

@test "purge size pass kills active workers when its parent receives TERM" {
	local purge_home="$HOME/terminated-purge-sizes"
	local artifact="$purge_home/www/app/node_modules"
	mkdir -p "$artifact" "$purge_home/.cache/mole"
	touch "$purge_home/www/app/package.json"
	local driver="$purge_home/driver.sh"

	cat > "$driver" <<'EOF'
#!/bin/bash
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
artifact="$HOME/www/app/node_modules"
PURGE_SEARCH_PATHS=("$HOME/www")
get_optimal_parallel_jobs() { printf '1\n'; }
scan_purge_targets() { printf '%s\n' "$artifact" > "$2"; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
get_dir_size_kb() {
	/bin/sh -c 'printf "%s\n" "$PPID" > "$1"' _ "$HOME/size-worker-pid"
	trap 'touch "$HOME/size-worker-terminated"; exit 143' TERM
	while [[ ! -e "$HOME/release-size-worker" ]]; do
		sleep 0.05
	done
	printf '1\n'
}
safe_remove() { return 0; }
MOLE_DRY_RUN=1 clean_project_artifacts </dev/null
EOF
	chmod +x "$driver"

	run env HOME="$purge_home" PROJECT_ROOT="$PROJECT_ROOT" DRIVER="$driver" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
/bin/bash "$DRIVER" &
parent_pid=$!
for _ in {1..100}; do
	[[ -s "$HOME/size-worker-pid" ]] && break
	sleep 0.05
done
[[ -s "$HOME/size-worker-pid" ]] || exit 1
worker_pid=$(< "$HOME/size-worker-pid")
/usr/bin/perl -e '
	my ($done, $fired, $parent, $worker) = @ARGV;
	for (1 .. 10) {
		exit 0 if -e $done;
		sleep 1;
	}
	open my $marker, ">", $fired or exit 2;
	close $marker;
	kill 9, $parent, $worker;
' "$HOME/size-parent-finished" "$HOME/size-watchdog-fired" \
	"$parent_pid" "$worker_pid" &
watchdog_pid=$!
kill -TERM "$parent_pid"
parent_rc=0
wait "$parent_pid" || parent_rc=$?
touch "$HOME/size-parent-finished"
wait "$watchdog_pid" 2> /dev/null || true
worker_alive=no
if kill -0 "$worker_pid" 2> /dev/null; then
	worker_alive=yes
	touch "$HOME/release-size-worker"
	kill -TERM "$worker_pid" 2> /dev/null || true
fi
printf 'PARENT_RC=%s WORKER_ALIVE=%s WORKER_TERMINATED=%s WATCHDOG=%s\n' \
	"$parent_rc" "$worker_alive" \
	"$([[ -e "$HOME/size-worker-terminated" ]] && printf yes || printf no)" \
	"$([[ -e "$HOME/size-watchdog-fired" ]] && printf yes || printf no)"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "PARENT_RC=143 WORKER_ALIVE=no WORKER_TERMINATED=yes WATCHDOG=no" ]] || {
		echo "$output"
		return 1
	}
}

@test "clean_project_artifacts: restores caller INT/TERM traps" {
	result=$(/bin/bash -c "
        set -euo pipefail
        export HOME='$HOME'
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/project.sh'
        mkdir -p '$HOME/www'
        PURGE_SEARCH_PATHS=('$HOME/www')
        trap 'echo parent-int' INT
        trap 'echo parent-term' TERM
        before_int=\$(trap -p INT)
        before_term=\$(trap -p TERM)
        clean_project_artifacts > /dev/null 2>&1 || true
        after_int=\$(trap -p INT)
        after_term=\$(trap -p TERM)
        if [[ \"\$before_int\" == \"\$after_int\" && \"\$before_term\" == \"\$after_term\" ]]; then
            echo 'PASS'
        else
            echo 'FAIL'
            echo \"before_int=\$before_int\"
            echo \"after_int=\$after_int\"
            echo \"before_term=\$before_term\"
            echo \"after_term=\$after_term\"
            exit 1
        fi
    ")

	[[ "$result" == *"PASS"* ]]
}

@test "clean_project_artifacts: handles empty directory gracefully" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
clean_project_artifacts </dev/null
printf 'PURGE_OUTCOME=%s\n' "$PURGE_RUN_OUTCOME"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"PURGE_OUTCOME=no_candidates"* ]] || return 1
}

@test "clean_project_artifacts: keeps completed roots and reports failed roots" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

good_root="$HOME/www"
failed_root="$HOME/dev"
good_artifact="$good_root/good-project/node_modules"
failed_artifact="$failed_root/failed-project/node_modules"
mkdir -p "$good_artifact" "$failed_artifact" "$HOME/.cache/mole"
touch "$good_root/good-project/package.json" "$failed_root/failed-project/package.json"

PURGE_SEARCH_PATHS=("$good_root" "$failed_root")
get_optimal_parallel_jobs() { echo 1; }
scan_purge_targets() {
	if [[ "$1" == "$good_root" ]]; then
		printf '%s\n' "$good_artifact" > "$2"
		return 0
	fi
	printf '%s\n' "$failed_artifact" > "$2"
	return 7
}
get_dir_size_kb() { echo 4; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() {
	printf 'REMOVE:%s\n' "$1"
	return 0
}

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Skipped 1 project scan root because scanning did not complete"* ]] || return 1
	[[ "$output" == *"~/dev"* ]] || return 1
	[[ "$output" == *"(status 7)"* ]] || return 1
	[[ "$output" == *"REMOVE:$HOME/www/good-project/node_modules"* ]] || return 1
	[[ "$output" != *"REMOVE:$HOME/dev/failed-project/node_modules"* ]] || return 1
}

@test "purge refills free scan slots and keeps failure status on the correct root" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for name in slow failed fast; do
    mkdir -p "$HOME/$name/project/node_modules"
    touch "$HOME/$name/project/package.json"
done
PURGE_SEARCH_PATHS=("$HOME/slow" "$HOME/failed" "$HOME/fast")
get_optimal_parallel_jobs() { echo 2; }
scan_purge_targets() {
    printf '%s/project/node_modules\n' "$1" > "$2"
    case "$1" in
        */slow)
            deadline=$((SECONDS + 3))
            until [[ -e "$HOME/fast-started" ]]; do
                [[ $SECONDS -lt $deadline ]] || return 8
                sleep 0.05
            done ;;
        */failed) return 7 ;;
        */fast) touch "$HOME/fast-started" ;;
    esac
}
get_dir_size_kb() { echo 4; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
purge_target_activity_still_safe() { return 0; }
safe_remove() { printf 'REVIEW:%s\n' "$1"; }
MOLE_DRY_RUN=1 clean_project_artifacts </dev/null
EOF
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"REVIEW:$HOME/slow/project/node_modules"* ]] || return 1
	[[ "$output" == *"REVIEW:$HOME/fast/project/node_modules"* ]] || return 1
	[[ "$output" != *"REVIEW:$HOME/failed/project/node_modules"* ]] || return 1
	[[ "$output" == *"~/failed"* && "$output" == *"(status 7)"* ]] || return 1
}

@test "clean_project_artifacts stops launching roots after an interrupted scan" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

first_root="$HOME/root-1"
second_root="$HOME/root-2"
third_root="$HOME/root-3"
mkdir -p "$first_root" "$second_root" "$third_root" "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$first_root" "$second_root" "$third_root")
get_optimal_parallel_jobs() { printf '1\n'; }
scan_purge_targets() {
	: > "$2"
	printf '%s\n' "${1##*/}" >> "$HOME/scanned-roots"
	[[ "$1" == "$first_root" ]] && return 130
	return 0
}

clean_rc=0
clean_project_artifacts </dev/null || clean_rc=$?
printf 'RC=%s SCANNED=%s\n' "$clean_rc" "$(paste -sd, "$HOME/scanned-roots")"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "RC=130 SCANNED=root-1" ]] || return 1
}

@test "clean_project_artifacts preserves nested candidates merged from overlapping roots" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

outer_root="$HOME/projects"
inner_root="$outer_root/app"
parent_artifact="$inner_root/node_modules"
nested_artifact="$parent_artifact/package/.cache"
mkdir -p "$nested_artifact" "$HOME/.cache/mole"
touch "$inner_root/package.json"
PURGE_SEARCH_PATHS=("$outer_root" "$inner_root")
get_optimal_parallel_jobs() { echo 1; }
scan_purge_targets() {
	if [[ "$1" == "$outer_root" ]]; then
		printf '%s\n' "$parent_artifact" > "$2"
	else
		printf '%s\n' "$nested_artifact" > "$2"
	fi
}
get_dir_size_kb() { echo 4; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() { printf 'REMOVE:%s\n' "$1"; }

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"REMOVE:$HOME/projects/app/node_modules"* ]] || return 1
	[[ "$output" == *"REMOVE:$HOME/projects/app/node_modules/package/.cache"* ]] || return 1
}

@test "clean_project_artifacts binds candidates without probing unrelated roots" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

unrelated_root="$HOME/unrelated"
owner_root="$HOME/projects"
artifact="$owner_root/app/node_modules"
mkdir -p "$unrelated_root" "$artifact" "$HOME/.cache/mole"
touch "$owner_root/app/package.json"
PURGE_SEARCH_PATHS=("$unrelated_root" "$owner_root")
get_optimal_parallel_jobs() { echo 1; }
scan_purge_targets() {
	: > "$2"
	if [[ "$1" == "$owner_root" ]]; then
		printf '%s\n' "$artifact" > "$2"
	fi
	return 0
}
is_safe_project_artifact_under_root() {
	printf '%s\n' "$2" >> "$HOME/safety-roots"
	[[ "$2" == "$owner_root" ]]
}
get_dir_size_kb() { echo 4; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() { return 0; }

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
if grep -Fx "$unrelated_root" "$HOME/safety-roots"; then
	printf 'UNRELATED_PROBED\n'
	exit 1
fi
owner_calls=$(grep -Fxc "$owner_root" "$HOME/safety-roots")
printf 'OWNER_CALLS=%s\n' "$owner_calls"
[[ "$owner_calls" -ge 1 && "$owner_calls" -le 4 ]]
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"OWNER_CALLS="* ]] || return 1
	[[ "$output" != *"UNRELATED_PROBED"* ]] || return 1
}

@test "clean_project_artifacts: bounds concurrent root scans" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

first_root="$HOME/www"
second_root="$HOME/dev"
first_artifact="$first_root/first-project/node_modules"
second_artifact="$second_root/second-project/node_modules"
scan_lock="$HOME/scan-active"
mkdir -p "$first_artifact" "$second_artifact" "$HOME/.cache/mole"
touch "$first_root/first-project/package.json" "$second_root/second-project/package.json"

PURGE_SEARCH_PATHS=("$first_root" "$second_root")
get_optimal_parallel_jobs() { echo 1; }
scan_purge_targets() {
	if ! mkdir "$scan_lock" 2>/dev/null; then
		printf 'OVERLAPPING_SCAN\n'
		return 7
	fi
	if [[ "$1" == "$first_root" ]]; then
		printf '%s\n' "$first_artifact" > "$2"
	else
		printf '%s\n' "$second_artifact" > "$2"
	fi
	sleep 0.05
	rmdir "$scan_lock"
}
get_dir_size_kb() { echo 4; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() { return 0; }

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" != *"OVERLAPPING_SCAN"* ]] || return 1
	[[ "$output" != *"Skipped 1 project scan root"* ]] || return 1
}

@test "clean_project_artifacts: refuses when every configured root scan fails" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

failed_root="$HOME/www"
failed_artifact="$failed_root/failed-project/node_modules"
mkdir -p "$failed_artifact" "$HOME/.cache/mole"
touch "$failed_root/failed-project/package.json"

PURGE_SEARCH_PATHS=("$failed_root")
get_optimal_parallel_jobs() { echo 1; }
scan_purge_targets() {
	printf '%s\n' "$failed_artifact" > "$2"
	return 7
}
safe_remove() {
	printf 'UNEXPECTED_REMOVE:%s\n' "$1"
	return 1
}

clean_project_artifacts </dev/null
printf 'PURGE_OUTCOME=%s\n' "$PURGE_RUN_OUTCOME"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Skipped 1 project scan root because scanning did not complete"* ]] || return 1
	[[ "$output" == *"~/www"* ]] || return 1
	[[ "$output" == *"(status 7)"* ]] || return 1
	[[ "$output" == *"PURGE_OUTCOME=scan_failed"* ]] || return 1
	[[ "$output" != *"No old project artifacts to clean"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_REMOVE:"* ]] || return 1
}

@test "perform_purge: suppresses completion summary for non-completed outcomes" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_SKIP_MAIN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"

clean_project_artifacts() {
	PURGE_RUN_OUTCOME="cancelled"
	return 0
}
print_summary_block() {
	printf 'UNEXPECTED_SUMMARY\n'
}

perform_purge </dev/null
printf 'PERFORM_RETURNED\n'
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"PERFORM_RETURNED"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_SUMMARY"* ]] || return 1
}

@test "perform_purge: preserves errexit for unexpected cleanup failures" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_SKIP_MAIN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"

clean_project_artifacts() { return 7; }

perform_purge </dev/null
printf 'UNEXPECTED_CONTINUATION\n'
EOF

	[ "$status" -eq 7 ] || return 1
	[[ "$output" != *"UNEXPECTED_CONTINUATION"* ]] || return 1
}

@test "perform_purge: incomplete cleanup is a failed command, not an empty inventory" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_SKIP_MAIN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"
clean_project_artifacts() {
    PURGE_RUN_OUTCOME=incomplete
    printf '0\n' > "$HOME/.cache/mole/purge_stats"
    printf '0\n' > "$HOME/.cache/mole/purge_count"
}
perform_purge </dev/null
EOF
	[ "$status" -eq 1 ] || return 1
	[[ "$output" == *"Purge incomplete"* ]] || return 1
	[[ "$output" == *"Some artifacts were skipped or could not be processed"* ]] || return 1
	[[ "$output" != *"No old project artifacts"* ]] || return 1
}

@test "perform_purge: unknown-size successes remain visible in the summary" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_SKIP_MAIN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"
clean_project_artifacts() {
    PURGE_RUN_OUTCOME=completed
    PURGE_UNKNOWN_SIZE_COUNT=1
    printf '0\n' > "$HOME/.cache/mole/purge_stats"
    printf '1\n' > "$HOME/.cache/mole/purge_count"
}
perform_purge </dev/null
EOF
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"1 unmeasured"* ]] || return 1
	[[ "$output" == *"Items: 1"* ]] || return 1
	[[ "$output" != *"No artifacts were removed"* ]] || return 1
}

@test "purge colors its row and summary sizes by unit, like mo clean" {
	run env -u NO_COLOR HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for project in colors-gb colors-mb colors-kb; do
    artifact="$HOME/www/$project/node_modules"
    mkdir -p "$artifact"
    printf 'payload\n' > "$artifact/file"
    touch "$HOME/www/$project/package.json"
    touch -t 202001010101 "$artifact" "$artifact/file"
done
PURGE_SEARCH_PATHS=("$HOME/www")
get_dir_size_kb() {
    case "$1" in
        */colors-gb/*) printf '2000000\n' ;;
        */colors-mb/*) printf '5000\n' ;;
        *) printf '200\n' ;;
    esac
}
safe_remove() { return 0; }
MOLE_DRY_RUN=1 clean_project_artifacts < /dev/null
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	local rows="$output"
	local esc=$'\033'
	[[ "$rows" == *"colors-gb/node_modules${esc}[0m, ${esc}[0;31m2.05GB${esc}[0m"* ]] || { echo "$rows"; return 1; }
	[[ "$rows" == *"colors-mb/node_modules${esc}[0m, ${esc}[0;33m5.1MB${esc}[0m"* ]] || { echo "$rows"; return 1; }
	[[ "$rows" == *"colors-kb/node_modules${esc}[0m, ${esc}[0;32m205KB${esc}[0m"* ]] || { echo "$rows"; return 1; }

	local dry
	for dry in 1 0; do
		run env -u NO_COLOR HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MOLE_SKIP_MAIN=1 DRY="$dry" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"
export MOLE_DRY_RUN="$DRY"
clean_project_artifacts() {
    PURGE_RUN_OUTCOME=completed
    printf '5000\n' > "$HOME/.cache/mole/purge_stats"
    printf '1\n' > "$HOME/.cache/mole/purge_count"
}
perform_purge < /dev/null
EOF
		[ "$status" -eq 0 ] || { echo "$output"; return 1; }
		if [[ "$dry" == 1 ]]; then
			[[ "$output" == *"Would free approximately: ${esc}[0;33m5.1MB${esc}[0m"* ]] || { echo "$output"; return 1; }
		else
			[[ "$output" == *"Estimated space freed: ${esc}[0;33m5.1MB${esc}[0m"* ]] || { echo "$output"; return 1; }
		fi
	done
}

@test "clean_project_artifacts: handles empty menu options under set -u" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

mkdir -p "$HOME/www/test-project/node_modules"
touch "$HOME/www/test-project/package.json"

PURGE_SEARCH_PATHS=("$HOME/www")
get_dir_size_kb() { echo 0; }

clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"No artifacts found to purge"* ]]
}

@test "clean_project_artifacts: include-empty exposes zero-size artifacts (#869)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

mkdir -p "$HOME/.cache/mole"
echo "0" > "$HOME/.cache/mole/purge_stats"

mkdir -p "$HOME/www/test-project/node_modules"
touch "$HOME/www/test-project/package.json"
touch -t 202001010101 "$HOME/www/test-project/node_modules" "$HOME/www/test-project/package.json" "$HOME/www/test-project"

PURGE_SEARCH_PATHS=("$HOME/www")
get_dir_size_kb() { echo 0; }

export MOLE_PURGE_INCLUDE_EMPTY=1
export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null

stats_dir="${XDG_CACHE_HOME:-$HOME/.cache}/mole"
echo "COUNT=$(cat "$stats_dir/purge_count" 2> /dev/null || echo missing)"
echo "SIZE=$(cat "$stats_dir/purge_stats" 2> /dev/null || echo missing)"
[[ -d "$HOME/www/test-project/node_modules" ]]
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"COUNT=1"* ]] || return 1
	[[ "$output" == *"SIZE=0"* ]]
}

@test "clean_project_artifacts: reports size errors as incomplete instead of an empty inventory" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

mkdir -p "$HOME/www/test-project/node_modules"
touch "$HOME/www/test-project/package.json"
touch -t 202001010101 "$HOME/www/test-project/node_modules" "$HOME/www/test-project/package.json" "$HOME/www/test-project"

PURGE_SEARCH_PATHS=("$HOME/www")
get_dir_size_kb() { echo ERROR; }

clean_project_artifacts </dev/null
printf 'OUTCOME=%s\n' "$PURGE_RUN_OUTCOME"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"Could not measure ~/www/test-project/node_modules; skipped"* ]] || return 1
	[[ "$output" == *"OUTCOME=incomplete"* ]] || return 1
	[[ "$output" != *"No artifacts found to purge"* ]] || return 1
}

@test "clean_project_artifacts: preparation does not exhaust the activity evidence budget" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
artifact="$HOME/www/old-project/node_modules"
mkdir -p "$artifact"
printf 'payload\n' > "$artifact/file"
touch "$HOME/www/old-project/package.json"
touch -t 202001010101 "$artifact" "$artifact/file"
PURGE_SEARCH_PATHS=("$HOME/www")
fake_now=$(date +%s)
get_epoch_seconds() { printf '%s\n' "$fake_now"; }
eval "$(declare -f _mole_path_matches_identity | sed '1s/_mole_path_matches_identity/_original_path_matches_identity/')"
_mole_path_matches_identity() {
    fake_now=$((fake_now + 100))
    _original_path_matches_identity "$@"
}
safe_remove() { printf 'DEFAULT_SELECTED:%s\n' "$1"; }
MOLE_DRY_RUN=1 clean_project_artifacts </dev/null
EOF
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"DEFAULT_SELECTED:$HOME/www/old-project/node_modules"* ]] || return 1
}

@test "clean_project_artifacts: removal cancellation stops the next eligible artifact" {
	for cancellation_status in 124 130; do
		run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" CANCELLATION_STATUS="$cancellation_status" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for project in first second; do
    artifact="$HOME/www/$project/node_modules"
    mkdir -p "$artifact"
    printf 'payload\n' > "$artifact/file"
    touch "$HOME/www/$project/package.json"
    touch -t 202001010101 "$artifact" "$artifact/file"
done
PURGE_SEARCH_PATHS=("$HOME/www")
export MOLE_DRY_RUN=1
safe_remove() {
    printf 'REMOVE:%s\n' "$1"
    case "$1" in
        */first/node_modules) return "$CANCELLATION_STATUS" ;;
        *) printf 'UNEXPECTED_SECOND_REMOVAL\n'; return 0 ;;
    esac
}
set +e
clean_project_artifacts </dev/null
result=$?
printf 'OUTCOME=%s\n' "$PURGE_RUN_OUTCOME"
exit "$result"
EOF
		[ "$status" -eq "$cancellation_status" ] || return 1
		[[ "$output" == *"REMOVE:$HOME/www/first/node_modules"* ]] || return 1
		[[ "$output" == *"OUTCOME=cancelled"* ]] || return 1
		[[ "$output" != *"UNEXPECTED_SECOND_REMOVAL"* ]] || return 1
	done
}

@test "clean_project_artifacts: final activity cancellation stops before any removal" {
	for cancellation_status in 124 130; do
		run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" CANCELLATION_STATUS="$cancellation_status" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for project in first second; do
    artifact="$HOME/www/$project/node_modules"
    mkdir -p "$artifact"
    printf 'payload\n' > "$artifact/file"
    touch "$HOME/www/$project/package.json"
    touch -t 202001010101 "$artifact" "$artifact/file"
done
PURGE_SEARCH_PATHS=("$HOME/www")
export MOLE_DRY_RUN=1
purge_target_activity_still_safe() { return "$CANCELLATION_STATUS"; }
safe_remove() {
    printf 'REMOVE:%s\n' "$1"
    case "$1" in
        */first/node_modules) return "$CANCELLATION_STATUS" ;;
        *) printf 'UNEXPECTED_SECOND_REMOVAL\n'; return 0 ;;
    esac
}
set +e
clean_project_artifacts </dev/null
result=$?
printf 'OUTCOME=%s\n' "$PURGE_RUN_OUTCOME"
exit "$result"
EOF
		[ "$status" -eq "$cancellation_status" ] || return 1
		[[ "$output" != *"REMOVE:"* ]] || return 1
		[[ "$output" == *"OUTCOME=cancelled"* ]] || return 1
		[[ "$output" != *"UNEXPECTED_SECOND_REMOVAL"* ]] || return 1
	done
}

@test "clean_project_artifacts: manually selected uncertain activity never reaches removal" {
	local script_file
	script_file=$(mktemp "$HOME/uncertain_selection.XXXXXX.sh")

	cat > "$script_file" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
artifact="$HOME/www/uncertain-project/node_modules"
mkdir -p "$artifact" "$HOME/.cache/mole"
printf 'payload\n' > "$artifact/file"
touch "$HOME/www/uncertain-project/package.json"
touch -t 202001010101 "$artifact" "$artifact/file"
PURGE_SEARCH_PATHS=("$HOME/www")
get_dir_size_kb() { echo 1; }
is_recently_modified() {
    _PURGE_ACTIVITY_STATE=uncertain
    return 124
}
select_purge_categories() {
    PURGE_SELECTION_RESULT=0
    return 0
}
confirm_purge_cleanup() { return 0; }
safe_remove() {
    printf 'UNEXPECTED_REMOVE:%s\n' "$1"
    return 0
}
set +e
clean_project_artifacts
result=$?
set -e
printf 'RESULT=%s OUTCOME=%s\n' "$result" "$PURGE_RUN_OUTCOME"
SCRIPT

	run _run_in_pty "$script_file"
	rm -f "$script_file"

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"RESULT=124 OUTCOME=cancelled"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_REMOVE:"* ]]
}

@test "clean_project_artifacts: dry-run does not count failed removals" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

mkdir -p "$HOME/.cache/mole"
echo "0" > "$HOME/.cache/mole/purge_stats"
# purge_count must be seeded too: without it this reads a previous test's file
# through the shared HOME, or reports "missing" when run alone.
echo "0" > "$HOME/.cache/mole/purge_count"

mkdir -p "$HOME/www/test-project/node_modules"
echo "test data" > "$HOME/www/test-project/node_modules/file.js"
touch "$HOME/www/test-project/package.json"
# The contained file has to be aged as well. Recency is judged from the newest
# entry inside the artifact, so a fresh file.js marks the whole node_modules as
# recent, the non-interactive branch skips it, and the failed-removal path this
# test exists for is never reached.
touch -t 202001010101 "$HOME/www/test-project/node_modules/file.js" \
    "$HOME/www/test-project/node_modules" "$HOME/www/test-project/package.json" "$HOME/www/test-project"

PURGE_SEARCH_PATHS=("$HOME/www")
safe_remove() { return 1; }

export MOLE_DRY_RUN=1
clean_project_artifacts

stats_dir="${XDG_CACHE_HOME:-$HOME/.cache}/mole"
echo "COUNT=$(cat "$stats_dir/purge_count" 2> /dev/null || echo missing)"
echo "SIZE=$(cat "$stats_dir/purge_stats" 2> /dev/null || echo missing)"
[[ -d "$HOME/www/test-project/node_modules" ]]
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"Skipped ~/www/test-project/node_modules (final removal check failed; re-run mo purge to review it again)"* ]] || return 1
	[[ "$output" == *"COUNT=0"* ]] || return 1
	[[ "$output" == *"SIZE=0"* ]]
}

@test "clean_project_artifacts accepts configured artifacts outside HOME (#1205)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BATS_TEST_TMPDIR="$BATS_TEST_TMPDIR" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

external_root="$BATS_TEST_TMPDIR/var-www"
artifact="$external_root/site/node_modules"
mkdir -p "$artifact" "$HOME/.cache/mole"
touch "$external_root/site/package.json"

PURGE_SEARCH_PATHS=("$external_root")
scan_purge_targets() { printf '%s\n' "$artifact" > "$2"; }
get_dir_size_kb() { echo 1; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
safe_remove() {
    printf 'REMOVE:%s\n' "$1"
    return 0
}

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"REMOVE:$BATS_TEST_TMPDIR/var-www/site/node_modules"* ]]
}

@test "clean_project_artifacts refuses a candidate reached through a replaced configured root" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

configured_root="$HOME/www"
original_root="$HOME/www-original"
redirected_root="$HOME/redirected"
artifact="$configured_root/project/node_modules"
redirected_artifact="$redirected_root/project/node_modules"
mkdir -p "$artifact" "$redirected_artifact" "$HOME/.cache/mole"
touch "$configured_root/project/package.json" "$redirected_root/project/package.json"

PURGE_SEARCH_PATHS=("$configured_root")
scan_purge_targets() { printf '%s\n' "$artifact" > "$2"; }
get_dir_size_kb() { echo 1; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() {
	mv "$configured_root" "$original_root"
	ln -s "$redirected_root" "$configured_root"
	return 0
}

clean_project_artifacts </dev/null

original_preserved=false
redirected_preserved=false
[[ -d "$original_root/project/node_modules" ]] && original_preserved=true
[[ -d "$redirected_artifact" ]] && redirected_preserved=true
rm "$configured_root"
mv "$original_root" "$configured_root"
rm -rf "$redirected_root"
[[ "$original_preserved" == "true" ]] || exit 1
[[ "$redirected_preserved" == "true" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || return 1
}

@test "clean_project_artifacts rejects results when a symlink root target is replaced" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

configured_root="$HOME/www"
physical_root="$HOME/www-target"
original_root="$HOME/www-original"
artifact="$configured_root/project/node_modules"
mkdir -p "$physical_root/project/node_modules" "$HOME/.cache/mole"
touch "$physical_root/project/package.json"
/bin/rmdir "$configured_root"
ln -s "$physical_root" "$configured_root"

PURGE_SEARCH_PATHS=("$configured_root")
scan_purge_targets() {
	printf '%s\n' "$artifact" > "$2"
	mv "$physical_root" "$original_root"
	mkdir -p "$physical_root/project/node_modules"
	touch "$physical_root/project/package.json"
}
safe_remove() {
	printf 'UNEXPECTED_REMOVE:%s\n' "$1"
	return 1
}

clean_project_artifacts </dev/null

[[ -L "$configured_root" ]] || exit 1
[[ -d "$original_root/project/node_modules" ]] || exit 1
[[ -d "$physical_root/project/node_modules" ]] || exit 1
/bin/rm "$configured_root"
mv "$physical_root" "$configured_root"
/bin/rm -rf "$original_root"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Skipped 1 project scan root because scanning did not complete"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_REMOVE:"* ]] || return 1
}

@test "clean_project_artifacts refuses a replacement at the selected artifact leaf" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

configured_root="$HOME/www"
artifact="$configured_root/project/node_modules"
original_artifact="$configured_root/project/node_modules-original"
replacement="$HOME/replacement-node-modules"
mkdir -p "$artifact" "$replacement" "$HOME/.cache/mole"
touch "$configured_root/project/package.json"

PURGE_SEARCH_PATHS=("$configured_root")
scan_purge_targets() { printf '%s\n' "$artifact" > "$2"; }
get_dir_size_kb() { echo 1; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() {
	mv "$artifact" "$original_artifact"
	mv "$replacement" "$artifact"
	return 0
}

clean_project_artifacts </dev/null

[[ -d "$original_artifact" ]] || exit 1
[[ -d "$artifact" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || return 1
}

@test "clean_project_artifacts rechecks identity after the final activity probe" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

configured_root="$HOME/www"
artifact="$configured_root/project/node_modules"
original_artifact="$configured_root/project/node_modules-original"
replacement="$HOME/replacement-node-modules"
mkdir -p "$artifact" "$replacement" "$HOME/.cache/mole"
touch "$configured_root/project/package.json"

PURGE_SEARCH_PATHS=("$configured_root")
scan_purge_targets() { printf '%s\n' "$artifact" > "$2"; }
get_dir_size_kb() { echo 1; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
activity_calls=0
rm_trace="$HOME/target-rm-reached"
purge_target_activity_still_safe() {
	activity_calls=$((activity_calls + 1))
	if [[ $activity_calls -eq 2 ]]; then
		mv "$artifact" "$original_artifact"
		mv "$replacement" "$artifact"
	fi
	return 0
}
rm() {
	if [[ "$*" == *"$artifact"* ]]; then
		printf 'TARGET_RM_REACHED:%s\n' "$*" > "$rm_trace"
		return 0
	fi
	command /bin/rm "$@"
}

clean_project_artifacts </dev/null

printf 'ACTIVITY_CALLS=%s\n' "$activity_calls"
[[ -d "$original_artifact" ]] || exit 1
[[ -d "$artifact" ]] || exit 1
[[ ! -e "$rm_trace" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"ACTIVITY_CALLS=2"* ]] || return 1
}

@test "clean_project_artifacts: non-interactive dry-run shows cloud marker and preserves artifact" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

cloud_root="$HOME/Library/CloudStorage"
cloud_artifact="$cloud_root/TestProvider/SampleProject/target"
mkdir -p "$cloud_artifact" "$HOME/.cache/mole"
touch "$cloud_root/TestProvider/SampleProject/Cargo.toml"

PURGE_SEARCH_PATHS=("$cloud_root")
scan_purge_targets() { printf '%s\n' "$cloud_artifact" > "$2"; }
get_dir_size_kb() { echo 4; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() {
	printf 'REMOVE:%s\n' "$1"
	return 0
}

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null

[[ -d "$cloud_artifact" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"REMOVE:$HOME/Library/CloudStorage/TestProvider/SampleProject/target"* ]] || return 1
	[[ "$output" == *"[cloud] ~/Library/CloudStorage/TestProvider/SampleProject/target"* ]] || return 1
	[[ "$output" == *"4KB"* ]] || return 1
}

@test "clean_project_artifacts: non-interactive real run skips cloud and keeps local selection aligned after sorting" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

cloud_root="$HOME/Library/CloudStorage"
cloud_artifact="$cloud_root/TestProvider/CloudProject/target"
local_root="$HOME/www"
local_artifact="$local_root/LocalProject/node_modules"
mkdir -p "$cloud_artifact" "$local_artifact" "$HOME/.cache/mole"
touch "$cloud_root/TestProvider/CloudProject/Cargo.toml"
touch "$local_root/LocalProject/package.json"

PURGE_SEARCH_PATHS=("$cloud_root" "$local_root")
scan_purge_targets() {
	case "$1" in
		"$cloud_root") printf '%s\n' "$cloud_artifact" > "$2" ;;
		"$local_root") printf '%s\n' "$local_artifact" > "$2" ;;
	esac
}
get_dir_size_kb() {
	case "$1" in
		"$cloud_artifact") echo 4 ;;
		"$local_artifact") echo 8 ;;
	esac
}
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() {
	printf 'REMOVE:%s\n' "$1"
	return 0
}

unset MOLE_DRY_RUN
clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Skipped 1 cloud-synced artifact in non-interactive mode"* ]] || return 1
	[[ "$output" == *"REMOVE:$HOME/www/LocalProject/node_modules"* ]] || return 1
	[[ "$output" != *"REMOVE:$HOME/Library/CloudStorage/TestProvider/CloudProject/target"* ]] || return 1
}

@test "clean_project_artifacts: scans and finds artifacts" {
	if ! command -v gtimeout >/dev/null 2>&1 && ! command -v timeout >/dev/null 2>&1; then
		skip "gtimeout/timeout not available"
	fi

	mkdir -p "$HOME/www/test-project/node_modules/package1"
	echo "test data" >"$HOME/www/test-project/node_modules/package1/index.js"

	mkdir -p "$HOME/www/test-project"

	timeout_cmd="timeout"
	command -v timeout >/dev/null 2>&1 || timeout_cmd="gtimeout"

	run /bin/bash -c "
        export HOME='$HOME'
        exec $timeout_cmd 5 '$PROJECT_ROOT/bin/purge.sh' 2>&1 < /dev/null
    "

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Purge Project Artifacts"* ]] || return 1
	[[ "$output" == *"No items selected"* ]] ||
		[[ "$output" == *"Purge complete"* ]] ||
		[[ "$output" == *"No old"* ]] ||
		[[ "$output" == *"Great"* ]] || return 1
}

@test "mo purge: command exists and is executable" {
	[ -x "$PROJECT_ROOT/mole" ]
	[ -f "$PROJECT_ROOT/bin/purge.sh" ]
}

@test "mo purge: shows in help text" {
	run env HOME="$HOME" "$PROJECT_ROOT/mole" --help
	[ "$status" -eq 0 ]
	[[ "$output" == *"mo purge"* ]]
}

@test "mo purge --help includes include-empty option" {
	run env HOME="$HOME" "$PROJECT_ROOT/mole" purge --help
	[ "$status" -eq 0 ]
	[[ "$output" == *"--include-empty"* ]] || return 1
	[[ "$output" == *"Show zero-size project artifact directories"* ]]
}

@test "mo purge -h shows usage and exits 0" {
	run env HOME="$HOME" "$PROJECT_ROOT/mole" purge -h
	[ "$status" -eq 0 ]
	[[ "$output" == *"Usage:"* && "$output" == *"mo purge [options]"* ]] || return 1
	[[ "$output" == *"-h, --help"* ]]
}

@test "mo purge: accepts --debug flag" {
	if ! command -v gtimeout >/dev/null 2>&1 && ! command -v timeout >/dev/null 2>&1; then
		skip "gtimeout/timeout not available"
	fi

	timeout_cmd="timeout"
	command -v timeout >/dev/null 2>&1 || timeout_cmd="gtimeout"

	run /bin/bash -c "
        export HOME='$HOME'
        $timeout_cmd 10 '$PROJECT_ROOT/mole' purge --debug < /dev/null 2>&1 || true
    "
	true
}

@test "mo purge: accepts --dry-run flag" {
	if ! command -v gtimeout >/dev/null 2>&1 && ! command -v timeout >/dev/null 2>&1; then
		skip "gtimeout/timeout not available"
	fi

	timeout_cmd="timeout"
	command -v timeout >/dev/null 2>&1 || timeout_cmd="gtimeout"

	run /bin/bash -c "
        export HOME='$HOME'
        $timeout_cmd 10 '$PROJECT_ROOT/mole' purge --dry-run < /dev/null 2>&1 || true
    "

	[[ "$output" == *"DRY RUN MODE"* ]] || [[ "$output" == *"Dry run complete"* ]]
}

@test "mo purge: accepts --include-empty flag" {
	if ! command -v gtimeout >/dev/null 2>&1 && ! command -v timeout >/dev/null 2>&1; then
		skip "gtimeout/timeout not available"
	fi

	timeout_cmd="timeout"
	command -v timeout >/dev/null 2>&1 || timeout_cmd="gtimeout"

	run /bin/bash -c "
        export HOME='$HOME'
        $timeout_cmd 10 '$PROJECT_ROOT/mole' purge --include-empty --dry-run < /dev/null 2>&1
    "

	[ "$status" -eq 0 ] || [ "$status" -eq 2 ]
	[[ "$output" != *"Unknown option"* ]]
}

@test "mo purge: creates cache directory for stats" {
	if ! command -v gtimeout >/dev/null 2>&1 && ! command -v timeout >/dev/null 2>&1; then
		skip "gtimeout/timeout not available"
	fi

	timeout_cmd="timeout"
	command -v timeout >/dev/null 2>&1 || timeout_cmd="gtimeout"

	/bin/bash -c "
        export HOME='$HOME'
        $timeout_cmd 10 '$PROJECT_ROOT/mole' purge < /dev/null 2>&1 || true
    "

	[ -d "$HOME/.cache/mole" ] || [ -d "${XDG_CACHE_HOME:-$HOME/.cache}/mole" ]
}

@test "mo purge skips whitelisted project artifacts (#1427)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

protected="$HOME/www/protected/node_modules"
unprotected="$HOME/www/unprotected/node_modules"
mkdir -p "$protected" "$unprotected" "$HOME/.config/mole" "$HOME/.cache/mole"
printf 'keep\n' > "$protected/keep.js"
printf 'remove\n' > "$unprotected/remove.js"
touch "$HOME/www/protected/package.json" "$HOME/www/unprotected/package.json"
touch -t 202001010101 \
    "$protected/keep.js" "$protected" "$HOME/www/protected/package.json" "$HOME/www/protected" \
    "$unprotected/remove.js" "$unprotected" "$HOME/www/unprotected/package.json" "$HOME/www/unprotected"
printf '%s\n' "$protected" > "$HOME/.config/mole/whitelist"

export MOLE_SKIP_MAIN=1
export MOLE_TEST_NO_AUTH=1
source "$PROJECT_ROOT/bin/purge.sh"
purge_node_modules_is_protected() { return 1; }
PURGE_SEARCH_PATHS=("$HOME/www")
scan_purge_targets() {
    printf '%s\n' "$protected" "$unprotected" > "$2"
}
get_dir_size_kb() {
    [[ "$1" == "$protected" ]] && touch "$HOME/unexpected-protected-size"
    echo 1
}
get_file_mtime() { echo 1577836800; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
purge_target_activity_still_safe() { return 0; }

start_purge
clean_project_artifacts </dev/null

protected_loaded=false
for pattern in "${WHITELIST_PATTERNS[@]}"; do
    if [[ "$pattern" == "$protected" ]]; then
        protected_loaded=true
        break
    fi
done
[[ "$protected_loaded" == "true" ]] || exit 1
[[ ! -e "$HOME/unexpected-protected-size" ]] || exit 1
[[ -d "$protected" ]] || exit 1
[[ ! -e "$unprotected" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# .NET bin directory detection tests
@test "is_dotnet_bin_dir: finds .NET context in parent directory with Debug dir" {
	mkdir -p "$HOME/www/dotnet-app/bin/Debug"
	touch "$HOME/www/dotnet-app/MyProject.csproj"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_dotnet_bin_dir '$HOME/www/dotnet-app/bin'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")

	[[ "$result" == "FOUND" ]]
}

@test "is_dotnet_bin_dir: requires .csproj AND Debug/Release" {
	mkdir -p "$HOME/www/dotnet-app/bin"
	touch "$HOME/www/dotnet-app/MyProject.csproj"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_dotnet_bin_dir '$HOME/www/dotnet-app/bin'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")

	# Should not find it because Debug/Release directories don't exist
	[[ "$result" == "NOT_FOUND" ]]
}

@test "is_dotnet_bin_dir: rejects non-bin directories" {
	mkdir -p "$HOME/www/dotnet-app/obj"
	touch "$HOME/www/dotnet-app/MyProject.csproj"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_dotnet_bin_dir '$HOME/www/dotnet-app/obj'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")
	[[ "$result" == "NOT_FOUND" ]]
}

# Integration test for bin scanning
@test "scan_purge_targets: includes .NET bin directories with Debug/Release" {
	mkdir -p "$HOME/www/dotnet-app/bin/Debug"
	touch "$HOME/www/dotnet-app/MyProject.csproj"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/dotnet-app/bin' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'MISSING'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: skips generic bin directories (non-.NET)" {
	mkdir -p "$HOME/www/ruby-app/bin"
	touch "$HOME/www/ruby-app/Gemfile"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/ruby-app/bin' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'SKIPPED'
        fi
    ")

	rm -f "$scan_output"
	[[ "$result" == "SKIPPED" ]]
}

# ---------------------------------------------------------------------------
# Regression tests: sort-order consistency in clean_project_artifacts
#
# Bug: after sorting artifacts by size (descending), item_display_paths was
# not included in the reorder, so PURGE_CATEGORY_FULL_PATHS_ARRAY ended up
# in the original discovery order (alphabetical) while every other parallel
# array (menu_options, item_paths, item_sizes, …) was in size order.
# Effect: the "Full path" footer showed the wrong project for the highlighted
# item, and the confirmation dialog listed paths that did not match the
# selection. See https://github.com/tw93/Mole/issues/647
#
# These tests run clean_project_artifacts under a pseudo-terminal (so the
# interactive code path is taken and select_purge_categories is called).
# The function is overridden to capture PURGE_CATEGORY_FULL_PATHS_ARRAY and
# PURGE_CATEGORY_SIZES without performing any actual deletion.
# ---------------------------------------------------------------------------

# Run a bash script file under a pseudo-terminal so that [[ -t 0 ]] is true
# inside the script. Required to exercise the interactive branch of
# clean_project_artifacts, which only calls select_purge_categories when
# stdin is a tty.
_run_in_pty() {
	local script_file="$1"
	# A socket-backed runner stdin makes macOS script(1) fail before the child starts.
	script -q /dev/null /bin/bash --noprofile --norc "$script_file" < /dev/null 2>/dev/null
}

@test "sort: PURGE_CATEGORY_FULL_PATHS_ARRAY[0] is the largest artifact after size-descending sort" {
	# alpha = small (~5 KB), beta = large (~200 KB).
	# Alphabetical discovery order puts alpha first; size order puts beta first.
	# After the sort, PURGE_CATEGORY_FULL_PATHS_ARRAY[0] must be beta's path.
	mkdir -p "$HOME/www/alpha/node_modules"
	mkdir -p "$HOME/www/beta/node_modules"
	echo '{}' > "$HOME/www/alpha/package.json"
	echo '{}' > "$HOME/www/beta/package.json"
	dd if=/dev/zero of="$HOME/www/alpha/node_modules/data" bs=1024 count=5   2>/dev/null
	dd if=/dev/zero of="$HOME/www/beta/node_modules/data"  bs=1024 count=200 2>/dev/null

	local capture_file script_file
	capture_file=$(mktemp "$HOME/sort_capture.XXXXXX")
	script_file=$(mktemp  "$HOME/sort_script.XXXXXX.sh")

	cat > "$script_file" << SCRIPT
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
export XDG_CACHE_HOME="$HOME/.cache"
export TERM="dumb"
PURGE_SEARCH_PATHS=("$HOME/www")

# Fixed discovery, sizes and activity: host probes must not drop a row.
scan_purge_targets() {
	[[ "\$1" == "$HOME/www" ]] || return 1
	printf '%s\n' "$HOME/www/alpha/node_modules" "$HOME/www/beta/node_modules" > "\$2"
	printf '%s\n' "$HOME/www/alpha/node_modules" "$HOME/www/beta/node_modules" > "\$3"
}
get_dir_size_kb() {
	case "\$1" in
		"$HOME/www/alpha/node_modules") echo 5 ;;
		"$HOME/www/beta/node_modules") echo 200 ;;
		*) return 1 ;;
	esac
}
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }

# Override the interactive selector: dump the full-path array to the capture
# file then cancel (return 1) so nothing is deleted.
select_purge_categories() {
	printf '%s\n' "\${PURGE_CATEGORY_FULL_PATHS_ARRAY[@]}" > "$capture_file"
	PURGE_SELECTION_RESULT=""
	return 1
}

clean_project_artifacts 2>/dev/null || true
SCRIPT

	_run_in_pty "$script_file"
	rm -f "$script_file"

	if [[ ! -s "$capture_file" ]]; then
		rm -f "$capture_file"
		fail "capture file is empty – select_purge_categories was never called (stdin was not a tty?)"
	fi

	local first_path
	first_path=$(head -1 "$capture_file")
	rm -f "$capture_file"

	# With the bug item_display_paths is not sorted, so alpha (alphabetically
	# first) appears at index 0 → [[ ... == *beta* ]] fails.
	# After the fix beta (largest) is at index 0 → test passes.
	[[ "$first_path" == *"beta"* ]]
}

@test "sort: PURGE_CATEGORY_FULL_PATHS_ARRAY and PURGE_CATEGORY_SIZES indices are consistent" {
	mkdir -p "$HOME/www/alpha/node_modules"
	mkdir -p "$HOME/www/beta/node_modules"
	echo '{}' > "$HOME/www/alpha/package.json"
	echo '{}' > "$HOME/www/beta/package.json"
	dd if=/dev/zero of="$HOME/www/alpha/node_modules/data" bs=1024 count=5   2>/dev/null
	dd if=/dev/zero of="$HOME/www/beta/node_modules/data"  bs=1024 count=200 2>/dev/null

	local capture_file script_file
	capture_file=$(mktemp "$HOME/sort_capture.XXXXXX")
	script_file=$(mktemp  "$HOME/sort_script.XXXXXX.sh")

	cat > "$script_file" << SCRIPT
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
export XDG_CACHE_HOME="$HOME/.cache"
export TERM="dumb"
PURGE_SEARCH_PATHS=("$HOME/www")

# Fixed discovery, sizes and activity: host probes must not drop a row.
scan_purge_targets() {
	[[ "\$1" == "$HOME/www" ]] || return 1
	printf '%s\n' "$HOME/www/alpha/node_modules" "$HOME/www/beta/node_modules" > "\$2"
	printf '%s\n' "$HOME/www/alpha/node_modules" "$HOME/www/beta/node_modules" > "\$3"
}
get_dir_size_kb() {
	case "\$1" in
		"$HOME/www/alpha/node_modules") echo 5 ;;
		"$HOME/www/beta/node_modules") echo 200 ;;
		*) return 1 ;;
	esac
}
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }

select_purge_categories() {
	echo "SIZES=\${PURGE_CATEGORY_SIZES:-}" > "$capture_file"
	local i=0
	for p in "\${PURGE_CATEGORY_FULL_PATHS_ARRAY[@]}"; do
		echo "PATH[\$i]=\$p" >> "$capture_file"
		i=\$((i + 1))
	done
	i=0
	for project_id in "\${PURGE_CATEGORY_PROJECT_IDS_ARRAY[@]}"; do
		echo "PROJECT_ID[\$i]=\$project_id" >> "$capture_file"
		i=\$((i + 1))
	done
	i=0
	for project_path in "\${PURGE_CATEGORY_PROJECT_PATHS_ARRAY[@]}"; do
		echo "PROJECT_PATH[\$i]=\$project_path" >> "$capture_file"
		i=\$((i + 1))
	done
	PURGE_SELECTION_RESULT=""
	return 1
}

clean_project_artifacts 2>/dev/null || true
SCRIPT

	_run_in_pty "$script_file"
	rm -f "$script_file"

	if [[ ! -s "$capture_file" ]]; then
		rm -f "$capture_file"
		fail "capture file is empty – select_purge_categories was never called (stdin was not a tty?)"
	fi

	local sizes_csv
	sizes_csv=$(grep '^SIZES=' "$capture_file" | cut -d= -f2-)
	IFS=',' read -r -a sizes <<< "$sizes_csv"

	local path0 path1 project_id0 project_path0 expected_project_id0
	path0=$(grep '^PATH\[0\]=' "$capture_file" | head -1 | cut -d= -f2-)
	path1=$(grep '^PATH\[1\]=' "$capture_file" | head -1 | cut -d= -f2-)
	project_id0=$(grep '^PROJECT_ID\[0\]=' "$capture_file" | head -1 | cut -d= -f2-)
	project_path0=$(grep '^PROJECT_PATH\[0\]=' "$capture_file" | head -1 | cut -d= -f2-)
	rm -f "$capture_file"
	expected_project_id0=$(/bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/core/common.sh'; mole_path_identity '$HOME/www/beta'")

	# PURGE_CATEGORY_SIZES must be sorted descending (largest first).
	[ "${sizes[0]}" -gt "${sizes[1]}" ]

	# Index 0 → largest artifact → beta's path.
	# With the bug path0 = alpha (discovery order) → [[ ... == *beta* ]] fails.
	[[ "$path0" == *"beta"* ]] || return 1
	[ "$project_id0" = "$expected_project_id0" ] || return 1
	[[ "$project_path0" == *"beta"* ]] || return 1

	# Index 1 → smaller artifact → alpha's path.
	[[ "$path1" == *"alpha"* ]]
}

@test "sort: project groups use aggregate size before artifact size" {
	# beta is created first, so its project identity groups first without the size sort.
	mkdir -p "$HOME/www/beta/node_modules"
	mkdir -p "$HOME/www/zeta/node_modules" "$HOME/www/zeta/.venv"
	echo '{}' > "$HOME/www/zeta/package.json"
	echo '{}' > "$HOME/www/beta/package.json"
	dd if=/dev/zero of="$HOME/www/zeta/node_modules/data" bs=1024 count=130 2>/dev/null
	dd if=/dev/zero of="$HOME/www/zeta/.venv/data" bs=1024 count=110 2>/dev/null
	dd if=/dev/zero of="$HOME/www/beta/node_modules/data" bs=1024 count=200 2>/dev/null

	local capture_file script_file
	capture_file=$(mktemp "$HOME/group_sort_capture.XXXXXX")
	script_file=$(mktemp "$HOME/group_sort_script.XXXXXX.sh")

	cat > "$script_file" << SCRIPT
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
export XDG_CACHE_HOME="$HOME/.cache"
export TERM="dumb"
PURGE_SEARCH_PATHS=("$HOME/www")

# Fixed discovery, sizes and activity: host probes must not drop a row.
# zeta sorts after beta by name and .venv is listed first, so both sorts must act.
scan_purge_targets() {
	[[ "\$1" == "$HOME/www" ]] || return 1
	printf '%s\n' "$HOME/www/beta/node_modules" "$HOME/www/zeta/.venv" "$HOME/www/zeta/node_modules" > "\$2"
	printf '%s\n' "$HOME/www/beta/node_modules" "$HOME/www/zeta/.venv" "$HOME/www/zeta/node_modules" > "\$3"
}
get_dir_size_kb() {
	case "\$1" in
		"$HOME/www/zeta/node_modules") echo 130 ;;
		"$HOME/www/zeta/.venv") echo 110 ;;
		"$HOME/www/beta/node_modules") echo 200 ;;
		*) return 1 ;;
	esac
}
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }

select_purge_categories() {
	local i=0
	for path in "\${PURGE_CATEGORY_FULL_PATHS_ARRAY[@]}"; do
		echo "PATH[\$i]=\$path" >> "$capture_file"
		i=\$((i + 1))
	done
	PURGE_SELECTION_RESULT=""
	return 1
}

clean_project_artifacts 2>/dev/null
SCRIPT

	_run_in_pty "$script_file"
	rm -f "$script_file"

	[ "$(grep -c '^PATH\[' "$capture_file")" -eq 3 ] || return 1
	local path0 path1 path2
	path0=$(grep '^PATH\[0\]=' "$capture_file" | cut -d= -f2-)
	path1=$(grep '^PATH\[1\]=' "$capture_file" | cut -d= -f2-)
	path2=$(grep '^PATH\[2\]=' "$capture_file" | cut -d= -f2-)
	rm -f "$capture_file"

	[[ "$path0" == *"zeta/node_modules"* ]] || return 1
	[[ "$path1" == *"zeta/.venv"* ]] || return 1
	[[ "$path2" == *"beta/node_modules"* ]] || return 1
}

@test "grouping: indicator-less sibling artifacts share their exact parent" {
	mkdir -p "$HOME/www/unmarked/node_modules" "$HOME/www/unmarked/dist"
	dd if=/dev/zero of="$HOME/www/unmarked/node_modules/data" bs=1024 count=5 2>/dev/null
	dd if=/dev/zero of="$HOME/www/unmarked/dist/data" bs=1024 count=4 2>/dev/null

	local capture_file script_file
	capture_file=$(mktemp "$HOME/fallback_group_capture.XXXXXX")
	script_file=$(mktemp "$HOME/fallback_group_script.XXXXXX.sh")

	cat > "$script_file" << SCRIPT
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
export XDG_CACHE_HOME="$HOME/.cache"
export TERM="dumb"
PURGE_SEARCH_PATHS=("$HOME/www")

select_purge_categories() {
	local i=0
	for project_id in "\${PURGE_CATEGORY_PROJECT_IDS_ARRAY[@]}"; do
		echo "PROJECT_ID[\$i]=\$project_id" >> "$capture_file"
		i=\$((i + 1))
	done
	i=0
	for project_path in "\${PURGE_CATEGORY_PROJECT_PATHS_ARRAY[@]}"; do
		echo "PROJECT_PATH[\$i]=\$project_path" >> "$capture_file"
		i=\$((i + 1))
	done
	PURGE_SELECTION_RESULT=""
	return 1
}

clean_project_artifacts 2>/dev/null
SCRIPT

	_run_in_pty "$script_file"
	rm -f "$script_file"

	[ "$(grep -c '^PROJECT_ID\[' "$capture_file")" -eq 2 ] || return 1
	local project_id0 project_id1 project_path0 project_path1 expected_project_id expected_project_path
	project_id0=$(grep '^PROJECT_ID\[0\]=' "$capture_file" | cut -d= -f2-)
	project_id1=$(grep '^PROJECT_ID\[1\]=' "$capture_file" | cut -d= -f2-)
	project_path0=$(grep '^PROJECT_PATH\[0\]=' "$capture_file" | cut -d= -f2-)
	project_path1=$(grep '^PROJECT_PATH\[1\]=' "$capture_file" | cut -d= -f2-)
	rm -f "$capture_file"
	expected_project_id=$(/bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/core/common.sh'; mole_path_identity '$HOME/www/unmarked'")
	printf -v expected_project_path '~%s' '/www/unmarked'

	[ "$project_id0" = "$expected_project_id" ] || return 1
	[ "$project_id1" = "$expected_project_id" ] || return 1
	[ "$project_path0" = "$expected_project_path" ] || return 1
	[ "$project_path1" = "$expected_project_path" ] || return 1
}

@test "sort: cloud marker stays aligned across menu and full-path arrays" {
	local local_artifact="$HOME/www/local-project/node_modules"
	local cloud_artifact="$HOME/Library/CloudStorage/TestProvider/cloud-project/node_modules"
	mkdir -p "$local_artifact" "$cloud_artifact"
	echo '{}' > "${local_artifact%/*}/package.json"
	echo '{}' > "${cloud_artifact%/*}/package.json"

	local capture_file script_file
	capture_file=$(mktemp "$HOME/sort_cloud_capture.XXXXXX")
	script_file=$(mktemp "$HOME/sort_cloud_script.XXXXXX.sh")

	cat > "$script_file" << SCRIPT
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.cache/mole"
export XDG_CACHE_HOME="$HOME/.cache"
export TERM="dumb"
PURGE_SEARCH_PATHS=("$HOME/www" "$HOME/Library/CloudStorage")

# Give the menu two verified candidates so host probes cannot drop a row.
# CloudStorage sorts before www at discovery, so the larger local row must move first.
scan_purge_targets() {
	local artifact
	case "\$1" in
		"$HOME/www") artifact="$local_artifact" ;;
		"$HOME/Library/CloudStorage") artifact="$cloud_artifact" ;;
		*) return 1 ;;
	esac
	printf '%s\n' "\$artifact" > "\$2"
	printf '%s\n' "\$artifact" > "\$3"
}
get_dir_size_kb() {
	case "\$1" in
		"$local_artifact") echo 200 ;;
		"$cloud_artifact") echo 5 ;;
		*) return 1 ;;
	esac
}
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }

select_purge_categories() {
	local i=0
	for option in "\${PURGE_CATEGORY_PROJECT_PATHS_ARRAY[@]}"; do
		echo "MENU[\$i]=\$option" >> "$capture_file"
		i=\$((i + 1))
	done
	i=0
	for path in "\${PURGE_CATEGORY_FULL_PATHS_ARRAY[@]}"; do
		echo "PATH[\$i]=\$path" >> "$capture_file"
		i=\$((i + 1))
	done
	PURGE_SELECTION_RESULT=""
	return 1
}

clean_project_artifacts 2>/dev/null || true
SCRIPT

	_run_in_pty "$script_file"
	rm -f "$script_file"

	if [[ ! -s "$capture_file" ]]; then
		rm -f "$capture_file"
		fail "capture file is empty; select_purge_categories was never called"
	fi

	local menu0 menu1 path0 path1
	menu0=$(grep '^MENU\[0\]=' "$capture_file" | cut -d= -f2-)
	menu1=$(grep '^MENU\[1\]=' "$capture_file" | cut -d= -f2-)
	path0=$(grep '^PATH\[0\]=' "$capture_file" | cut -d= -f2-)
	path1=$(grep '^PATH\[1\]=' "$capture_file" | cut -d= -f2-)
	rm -f "$capture_file"

	[[ "$menu0" != *"[cloud]"* ]] || return 1
	[[ "$path0" != *"[cloud]"* ]] || return 1
	[[ "$menu0" == *"local-project"* ]] || return 1
	[[ "$path0" == *"local-project"* ]] || return 1
	[[ "$menu1" == *"[cloud]"* ]] || return 1
	[[ "$path1" == *"[cloud]"* ]] || return 1
	[[ "$menu1" == *"cloud-project"* ]] || return 1
	[[ "$path1" == *"cloud-project"* ]] || return 1
}

@test "purge protects deployment keys and tracked source but keeps ordinary artifacts eligible" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
root=$(mktemp -d "$HOME/protected-artifacts.XXXXXX")
mkdir -p "$root/anchor[1]/target/deploy" "$root/rust/target/debug" "$root/repo/build"
printf fixture > "$root/anchor[1]/target/deploy/demo-keypair.json"
printf fixture > "$root/repo/build/default.nix"
git init -q "$root/repo"
git -C "$root/repo" add build/default.nix
is_protected_purge_artifact "$root/anchor[1]/target" || exit 11
is_protected_purge_artifact "$root/repo/build" || exit 12
if is_protected_purge_artifact "$root/rust/target"; then exit 13; fi
rm "$root/anchor[1]/target/deploy/demo-keypair.json"
if is_protected_purge_artifact "$root/anchor[1]/target"; then exit 14; fi
mkdir "$root/rust/target/nested"
git init -q "$root/rust/target/nested"
is_protected_purge_artifact "$root/rust/target" || exit 15
EOF
    [ "$status" -eq 0 ]
}

@test "purge keeps an untracked source project that is named like an artifact" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
root=$(mktemp -d "$HOME/source-named-build.XXXXXX")
mkdir -p "$root/team/build/src" "$root/app/build/classes"
printf '[package]\nname = "build"\n' > "$root/team/build/Cargo.toml"
printf 'fn main() {}\n' > "$root/team/build/src/main.rs"
printf 'plugins {}\n' > "$root/app/build.gradle"
printf fixture > "$root/app/build/classes/Main.class"
mkdir -p "$root/linked/build"
ln -s "$root/missing/go.mod" "$root/linked/build/go.mod"
is_protected_purge_artifact "$root/team/build" || exit 11
if is_protected_purge_artifact "$root/app/build"; then exit 12; fi
is_protected_purge_artifact "$root/linked/build" || exit 13
EOF
    [ "$status" -eq 0 ]
}

@test "purge protects artifacts when Git inspection fails" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
root=$(mktemp -d "$HOME/broken-git.XXXXXX")
mkdir -p "$root/.git" "$root/target"
is_protected_purge_artifact "$root/target" || exit 1
EOF
    [ "$status" -eq 0 ]
}

@test "purge refuses unattended real deletion without explicit consent" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
unset MOLE_PURGE_YES MOLE_DRY_RUN
clean_project_artifacts
EOF
    [ "$status" -ne 0 ]
    [[ "$output" == *"Purge requires confirmation"* ]] || return 1
}

@test "purge inspection never executes repository fsmonitor hooks" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
root=$(mktemp -d "$HOME/fsmonitor.XXXXXX")
mkdir -p "$root/target"
git init -q "$root"
printf fixture > "$root/target/source.txt"
git -C "$root" add target/source.txt
printf '#!/bin/sh\ntouch "%s"\n' "$root/invoked" > "$root/hook"
chmod +x "$root/hook"
git -C "$root" config core.fsmonitor "$root/hook"
is_protected_purge_artifact "$root/target" || exit 1
[[ ! -e "$root/invoked" ]] || exit 2
EOF
    [ "$status" -eq 0 ]
}

@test "purge protects tracked source through a symlinked project ancestor" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
root=$(mktemp -d "$HOME/git-alias.XXXXXX")
mkdir -p "$root/repo/subproject/child/build" "$root/aliases"
printf authored > "$root/repo/subproject/child/build/source.txt"
git init -q "$root/repo"
git -C "$root/repo" add subproject/child/build/source.txt
ln -s "$root/repo/subproject" "$root/aliases/project"
is_protected_purge_artifact "$root/aliases/project/child/build" || exit 1
EOF
    [ "$status" -eq 0 ]
}

@test "purge protects tracked source under a folder renamed only in case" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
root=$(mktemp -d "$HOME/case-rename.XXXXXX")
mkdir -p "$root/repo/Svc/app/build" "$root/repo/Svc/other/build"
printf authored > "$root/repo/Svc/app/build/source.txt"
printf generated > "$root/repo/Svc/other/build/out.txt"
git init -q "$root/repo"
git -C "$root/repo" add Svc/app/build/source.txt
# A plain mv leaves the index with the old spelling and git status clean.
/bin/mv "$root/repo/Svc" "$root/repo/svc"
is_protected_purge_artifact "$root/repo/svc/app/build" || exit 11
# An untracked sibling under the same folder is still disposable.
if is_protected_purge_artifact "$root/repo/svc/other/build"; then exit 12; fi
EOF
    [ "$status" -eq 0 ]
}

@test "purge keeps and reports a candidate whose content probe could not finish" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF_INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
root=$(mktemp -d "$HOME/unverified.XXXXXX")
mkdir -p "$root/proj/node_modules/pkg"
printf x > "$root/proj/node_modules/pkg/index.js"
# A timed-out or failed walk is status 2: neither authored nor clean.
purge_artifact_has_authored_content() { return 2; }
is_protected_purge_artifact "$root/proj/node_modules" || exit 11
[[ "$PURGE_PROTECTION_UNVERIFIED" == "true" ]] || exit 12
# Discovery must not drop it silently.
kept=$(printf '%s\n' "$root/proj/node_modules" | filter_protected_artifacts)
[[ "$kept" == "$root/proj/node_modules" ]] || exit 13
# Evidence still protects, and clears the unverified flag.
purge_artifact_has_authored_content() { return 0; }
is_protected_purge_artifact "$root/proj/node_modules" || exit 14
[[ "$PURGE_PROTECTION_UNVERIFIED" == "false" ]] || exit 15
kept=$(printf '%s\n' "$root/proj/node_modules" | filter_protected_artifacts)
[[ -z "$kept" ]] || exit 16
EOF_INNER
    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "purge review names a candidate it could not inspect and marks the run incomplete" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF_INNER'
set -euo pipefail
# Match the physical paths returned by discovery when HOME contains a symlink.
HOME=$(cd "$HOME" && pwd -P)
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/www/test-project/node_modules/pkg"
printf x > "$HOME/www/test-project/node_modules/pkg/index.js"
printf '{}' > "$HOME/www/test-project/package.json"
touch -t 202001010101 "$HOME/www/test-project/node_modules/pkg/index.js" \
    "$HOME/www/test-project/node_modules" "$HOME/www/test-project/package.json" "$HOME/www/test-project"
PURGE_SEARCH_PATHS=("$HOME/www")
purge_artifact_has_authored_content() { return 2; }
export MOLE_DRY_RUN=1
clean_project_artifacts
echo "OUTCOME=$PURGE_RUN_OUTCOME"
[[ -d "$HOME/www/test-project/node_modules" ]]
EOF_INNER
    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Could not inspect ~/www/test-project/node_modules; kept"* ]] || return 1
    [[ "$output" == *"OUTCOME=incomplete"* ]] || return 1
}


@test "purge review does not walk a candidate discovery already verified" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF_INNER'
set -euo pipefail
HOME=$(cd "$HOME" && pwd -P)
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/www/test-project/node_modules/pkg"
printf x > "$HOME/www/test-project/node_modules/pkg/index.js"
printf '{}' > "$HOME/www/test-project/package.json"
touch -t 202001010101 "$HOME/www/test-project/node_modules/pkg/index.js" \
    "$HOME/www/test-project/node_modules" "$HOME/www/test-project/package.json" "$HOME/www/test-project"
PURGE_SEARCH_PATHS=("$HOME/www")
probe_log="$HOME/content-probes"
: > "$probe_log"
purge_artifact_has_authored_content() {
    printf '%s\n' "$1" >> "$probe_log"
    return 1
}
export MOLE_DRY_RUN=1
clean_project_artifacts
echo "PROBES=$(wc -l < "$probe_log" | tr -d ' ')"
EOF_INNER
    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"test-project/node_modules"* ]] || return 1
    # Discovery and the recheck before removal; the review in between reuses
    # the discovery verdict instead of walking the tree a third time.
    [[ "$output" == *"PROBES=2"* ]] || {
        echo "$output"
        return 1
    }
}

@test "purge still refuses a candidate that gained authored content after discovery" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF_INNER'
set -euo pipefail
HOME=$(cd "$HOME" && pwd -P)
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/www/test-project/node_modules/pkg"
printf x > "$HOME/www/test-project/node_modules/pkg/index.js"
printf '{}' > "$HOME/www/test-project/package.json"
touch -t 202001010101 "$HOME/www/test-project/node_modules/pkg/index.js" \
    "$HOME/www/test-project/node_modules" "$HOME/www/test-project/package.json" "$HOME/www/test-project"
PURGE_SEARCH_PATHS=("$HOME/www")
probe_log="$HOME/content-probes"
: > "$probe_log"
# Clean when discovery looks, authored content by the time removal rechecks.
purge_artifact_has_authored_content() {
    printf '%s\n' "$1" >> "$probe_log"
    [[ $(wc -l < "$probe_log") -gt 1 ]]
}
export MOLE_DRY_RUN=1
clean_project_artifacts
[[ -d "$HOME/www/test-project/node_modules" ]] || exit 1
EOF_INNER
    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"[DRY RUN] ~/www/test-project/node_modules"* ]] || {
        echo "$output"
        return 1
    }
}

@test "activity batch inspects later fast artifacts without selecting recent or failed probes" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_ACTIVITY'
set -euo pipefail
rm -f "$HOME/fast-probed"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for name in a-slow b-fast c-recent d-error e-later f-later-error; do
    artifact="$HOME/www/$name/node_modules"
    mkdir -p "$artifact"
    touch "$HOME/www/$name/package.json"
    touch -t 202001010101 "$artifact"
done
touch "$HOME/www/c-recent/node_modules/current.js"
PURGE_SEARCH_PATHS=("$HOME/www")
scan_purge_targets() {
    printf '%s\n' "$HOME/www/"{a-slow,b-fast,c-recent,d-error,e-later,f-later-error}/node_modules > "$2"
}
purge_artifact_has_authored_content() { return 1; }
get_optimal_parallel_jobs() { echo 4; }
get_dir_size_kb() { echo 1; }
safe_remove() { printf 'SELECTED:%s\n' "$1"; }
mkdir -p "$HOME/activity-bin"
cat > "$HOME/activity-bin/find" <<'EOF_FIND'
#!/bin/bash
case "$1" in
    */a-slow/node_modules)
        while [[ ! -e "$HOME/fast-probed" ]]; do sleep 0.05; done
        ;;
    */b-fast/node_modules) touch "$HOME/fast-probed" ;;
    */d-error/node_modules | */f-later-error/node_modules) exit 2 ;;
    *) exec /usr/bin/find "$@" ;;
esac
EOF_FIND
chmod +x "$HOME/activity-bin/find"
export PATH="$HOME/activity-bin:$PATH"
export MO_PURGE_ACTIVITY_TOTAL_TIMEOUT_SEC=5 MO_PURGE_ACTIVITY_TIMEOUT_SEC=5
export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
[[ -e "$HOME/fast-probed" ]] || exit 1
for name in a-slow b-fast c-recent d-error e-later f-later-error; do
    [[ -d "$HOME/www/$name/node_modules" ]] || exit 1
done
EOF_ACTIVITY
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SELECTED:$HOME/www/b-fast/node_modules"* ]] || return 1
    [[ "$output" == *"SELECTED:$HOME/www/a-slow/node_modules"* ]] || return 1
    [[ "$output" != *"SELECTED:$HOME/www/c-recent/node_modules"* ]] || return 1
    [[ "$output" != *"SELECTED:$HOME/www/d-error/node_modules"* ]] || return 1
    [[ "$output" == *"SELECTED:$HOME/www/e-later/node_modules"* ]] || return 1
    [[ "$output" != *"SELECTED:$HOME/www/f-later-error/node_modules"* ]] || return 1
}

@test "activity batch propagates worker cancellation, drains peers, and removes result files" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_CANCEL'
set -euo pipefail
rm -f "$HOME/peer-retired" "$HOME/registered-results"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for name in a-cancel b-peer c-later; do
    artifact="$HOME/www/$name/node_modules"
    mkdir -p "$artifact"
    touch "$HOME/www/$name/package.json"
done
PURGE_SEARCH_PATHS=("$HOME/www")
scan_purge_targets() { printf '%s\n' "$HOME/www/"{a-cancel,b-peer,c-later}/node_modules > "$2"; }
purge_artifact_has_authored_content() { return 1; }
get_optimal_parallel_jobs() { echo 2; }
get_dir_size_kb() { echo SIZE_PHASE_REACHED >&2; echo 1; }
safe_remove() { echo UNEXPECTED_REMOVE; }
is_recently_modified() {
    case "$1" in
        */a-cancel/node_modules) return 143 ;;
        */b-peer/node_modules) sleep 0.2; touch "$HOME/peer-retired"; return 1 ;;
        *) echo LATER_PROBE_REACHED >&2; return 1 ;;
    esac
}
register_temp_file() { printf '%s\n' "$1" >> "$HOME/registered-results"; }
export MOLE_DRY_RUN=1
result=0
clean_project_artifacts </dev/null || result=$?
printf 'RESULT=%s OUTCOME=%s\n' "$result" "$PURGE_RUN_OUTCOME"
[[ -e "$HOME/peer-retired" ]] || exit 1
while IFS= read -r result_file; do [[ ! -e "$result_file" ]] || exit 1; done < "$HOME/registered-results"
[[ "$result" -eq 143 && "$PURGE_RUN_OUTCOME" == cancelled ]] || exit 1
EOF_CANCEL
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RESULT=143 OUTCOME=cancelled"* ]] || return 1
    [[ "$output" != *"SIZE_PHASE_REACHED"* ]] || return 1
    [[ "$output" != *"LATER_PROBE_REACHED"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]] || return 1
}


@test "activity batch handles parent TERM before later probes and restores caller trap" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_TERM'
set -euo pipefail
rm -f "$HOME/activity-started" "$HOME/activity-peer-done"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for name in a-first b-peer c-later; do
    mkdir -p "$HOME/www/$name/node_modules"
    touch "$HOME/www/$name/package.json"
done
PURGE_SEARCH_PATHS=("$HOME/www")
scan_purge_targets() { printf '%s\n' "$HOME/www/"{a-first,b-peer,c-later}/node_modules > "$2"; }
purge_artifact_has_authored_content() { return 1; }
get_optimal_parallel_jobs() { echo 2; }
get_dir_size_kb() { echo SIZE_PHASE_REACHED >&2; echo 1; }
is_recently_modified() {
    [[ "$1" != *c-later* ]] || { echo LATER_PROBE_REACHED >&2; return 1; }
    touch "$HOME/activity-started"
    sleep 0.4
    touch "$HOME/activity-peer-done"
    return 1
}
trap 'echo CALLER_TERM' TERM
caller_trap=$(trap -p TERM)
(
    while [[ ! -e "$HOME/activity-started" ]]; do sleep 0.05; done
    kill -TERM "$$"
) & sender=$!
export MOLE_DRY_RUN=1
result=0
clean_project_artifacts </dev/null || result=$?
wait "$sender"
printf 'RESULT=%s OUTCOME=%s\n' "$result" "$PURGE_RUN_OUTCOME"
[[ -e "$HOME/activity-peer-done" ]] || exit 1
[[ "$(trap -p TERM)" == "$caller_trap" ]] || exit 1
[[ "$result" -eq 143 && "$PURGE_RUN_OUTCOME" == cancelled ]] || exit 1
EOF_TERM
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RESULT=143 OUTCOME=cancelled"* ]] || return 1
    [[ "$output" != *"SIZE_PHASE_REACHED"* ]] || return 1
    [[ "$output" != *"LATER_PROBE_REACHED"* ]] || return 1
    [[ "$output" != *"CALLER_TERM"* ]] || return 1
}

@test "activity batch drains the first worker across repeated parent TERM signals" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_REPEAT_TERM'
set -euo pipefail
rm -f "$HOME/activity-started" "$HOME/activity-peer-done" "$HOME/activity-first-done"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for name in a-first b-peer c-later; do
    mkdir -p "$HOME/www/$name/node_modules"
    touch "$HOME/www/$name/package.json"
done
PURGE_SEARCH_PATHS=("$HOME/www")
scan_purge_targets() { printf '%s\n' "$HOME/www/"{a-first,b-peer,c-later}/node_modules > "$2"; }
purge_artifact_has_authored_content() { return 1; }
get_optimal_parallel_jobs() { echo 2; }
get_dir_size_kb() { echo SIZE_PHASE_REACHED >&2; echo 1; }
is_recently_modified() {
    [[ "$1" != *c-later* ]] || { echo LATER_PROBE_REACHED >&2; return 1; }
    touch "$HOME/activity-started"
    if [[ "$1" == *a-first* ]]; then
        sleep 1
        touch "$HOME/activity-first-done"
    else
        sleep 0.4
    fi
    touch "$HOME/activity-peer-done"
    return 1
}
trap 'echo CALLER_TERM' TERM
caller_trap=$(trap -p TERM)
(
    while [[ ! -e "$HOME/activity-started" ]]; do sleep 0.05; done
    kill -TERM "$$"
    sleep 0.1
    kill -TERM "$$"
) & sender=$!
export MOLE_DRY_RUN=1
result=0
clean_project_artifacts </dev/null || result=$?
wait "$sender"
printf 'RESULT=%s OUTCOME=%s\n' "$result" "$PURGE_RUN_OUTCOME"
[[ -e "$HOME/activity-peer-done" ]] || exit 1
[[ -e "$HOME/activity-first-done" ]] || { echo FIRST_WORKER_NOT_DRAINED; exit 1; }
[[ "$(trap -p TERM)" == "$caller_trap" ]] || exit 1
[[ "$result" -eq 143 && "$PURGE_RUN_OUTCOME" == cancelled ]] || exit 1
EOF_REPEAT_TERM
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RESULT=143 OUTCOME=cancelled"* ]] || return 1
    [[ "$output" != *"SIZE_PHASE_REACHED"* ]] || return 1
    [[ "$output" != *"LATER_PROBE_REACHED"* ]] || return 1
    [[ "$output" != *"CALLER_TERM"* ]] || return 1
}


@test "activity batch retains a truncated worker result" {
    assert_activity_result_fails_closed truncated
}

@test "activity batch retains a worker result missing its state" {
    assert_activity_result_fails_closed missing-field
}

@test "activity batch retains a worker result missing its mtime" {
    assert_activity_result_fails_closed missing-mtime
}

@test "activity batch retains a result from an unsuccessful worker" {
    assert_activity_result_fails_closed failed-worker
}

@test "activity batch retains a result after its writer fails" {
    assert_activity_result_fails_closed failed-write
}


@test "activity batch parent TERM drains real timeout probes and their children" {
    local fixture
    fixture=$(mktemp -d "$HOME/activity-term.XXXXXX")
    run env HOME="$fixture" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_PROCESS'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for name in a-first b-peer c-later; do
    mkdir -p "$HOME/www/$name/node_modules"
    touch "$HOME/www/$name/package.json"
    touch -t 202001010101 "$HOME/www/$name/node_modules"
done
PURGE_SEARCH_PATHS=("$HOME/www")
scan_purge_targets() { printf '%s\n' "$HOME/www/"{a-first,b-peer,c-later}/node_modules > "$2"; }
purge_artifact_has_authored_content() { return 1; }
get_optimal_parallel_jobs() { echo 2; }
get_dir_size_kb() { : > "$HOME/activity-size-reached"; echo 1; }
safe_remove() { : > "$HOME/activity-remove-reached"; }
register_temp_file() { printf '%s\n' "$1" >> "$HOME/activity-results"; }
mkdir -p "$HOME/activity-bin"
cat > "$HOME/activity-bin/find" <<'EOF_FIND'
#!/bin/bash
if [[ "$1" == */c-later/node_modules ]]; then
    : > "$HOME/activity-later-probed"
    exit 0
fi
sleep 10 & child=$!
cleanup() { kill "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; }
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 130' INT
printf '%s %s\n' "$$" "$child" >> "$HOME/activity-processes"
# Signal from the bounded probe once both children are ready, without
# charging the discovery and protection phases against a sender deadline.
if [[ "$1" == */b-peer/node_modules ]]; then
    until [[ -f "$HOME/activity-first-ready" ]]; do sleep 0.02; done
    kill -TERM "$PURGE_ACTIVITY_TEST_PID"
else
    : > "$HOME/activity-first-ready"
fi
wait "$child"
EOF_FIND
chmod +x "$HOME/activity-bin/find"
export PATH="$HOME/activity-bin:$PATH" MOLE_DRY_RUN=1
export MO_PURGE_ACTIVITY_TIMEOUT_SEC=1 MO_PURGE_ACTIVITY_TOTAL_TIMEOUT_SEC=3
export PURGE_ACTIVITY_TEST_PID=$$
trap 'echo CALLER_TERM' TERM
caller_trap=$(trap -p TERM)
result=0
clean_project_artifacts </dev/null || result=$?
printf 'RESULT=%s OUTCOME=%s\n' "$result" "$PURGE_RUN_OUTCOME"
[[ "$result" -eq 143 && "$PURGE_RUN_OUTCOME" == cancelled ]] || exit 1
[[ "$(trap -p TERM)" == "$caller_trap" ]] || exit 1
[[ -f "$HOME/activity-processes" && $(wc -l < "$HOME/activity-processes") -eq 2 ]] || exit 1
[[ ! -e "$HOME/activity-later-probed" && ! -e "$HOME/activity-size-reached" && ! -e "$HOME/activity-remove-reached" ]] || exit 1
while read -r probe_pid child_pid; do
    ! kill -0 "$probe_pid" 2>/dev/null || exit 1
    ! kill -0 "$child_pid" 2>/dev/null || exit 1
done < "$HOME/activity-processes"
while IFS= read -r result_file; do [[ ! -e "$result_file" ]] || exit 1; done < "$HOME/activity-results"
printf 'DRAINED_REAL_PROBES\n'
EOF_PROCESS
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *DRAINED_REAL_PROBES* ]] || return 1
    [[ "$output" != *CALLER_TERM* ]] || return 1
}


@test "activity batch preserves cancellation when its result writer also fails" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_SIGNAL_WRITE'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for name in a-cancel b-later; do
    mkdir -p "$HOME/www/$name/node_modules"
    touch "$HOME/www/$name/package.json"
done
PURGE_SEARCH_PATHS=("$HOME/www")
scan_purge_targets() { printf '%s\n' "$HOME/www/"{a-cancel,b-later}/node_modules > "$2"; }
purge_artifact_has_authored_content() { return 1; }
get_optimal_parallel_jobs() { echo 1; }
get_dir_size_kb() { echo SIZE_PHASE_REACHED >&2; echo 1; }
safe_remove() { echo UNEXPECTED_REMOVE; }
is_recently_modified() {
    [[ "$1" != *b-later* ]] || { echo LATER_PROBE_REACHED >&2; _PURGE_ACTIVITY_STATE=old; return 1; }
    return 143
}
printf() {
    [[ "$1" != '%s %s %s\n' ]] || return 7
    builtin printf "$@"
}
export MOLE_DRY_RUN=1
result=0
clean_project_artifacts </dev/null || result=$?
[[ "$result" -eq 143 && "$PURGE_RUN_OUTCOME" == cancelled ]] || exit 1
printf 'CANCELLED_WITH_FAILED_WRITER\n'
EOF_SIGNAL_WRITE
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *CANCELLED_WITH_FAILED_WRITER* ]] || return 1
    [[ "$output" != *SIZE_PHASE_REACHED* && "$output" != *LATER_PROBE_REACHED* && "$output" != *UNEXPECTED_REMOVE* ]] || return 1
}

@test "activity sliding window reaches a later fast artifact while an earlier probe waits" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_WINDOW'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/activity-window.XXXXXX")
for name in a-waits b-fast c-recent d-error e-later f-later-error; do
    artifact="$fixture/www/$name/node_modules"
    mkdir -p "$artifact"
    touch "$fixture/www/$name/package.json"
    touch -t 202001010101 "$artifact"
done
touch "$fixture/www/c-recent/node_modules/current.js"
PURGE_SEARCH_PATHS=("$fixture/www")
scan_purge_targets() {
    printf '%s\n' "$fixture/www/"{a-waits,b-fast,c-recent,d-error,e-later,f-later-error}/node_modules > "$2"
}
purge_artifact_has_authored_content() { return 1; }
purge_node_modules_is_protected() { return 1; }
get_optimal_parallel_jobs() { echo 4; }
get_dir_size_kb() { echo 1; }
safe_remove() { printf 'SELECTED:%s\n' "$1"; }
mkdir -p "$fixture/bin"
cat > "$fixture/bin/find" <<'EOF_FIND'
#!/bin/bash
case "$1" in
    */a-waits/node_modules)
        while [[ ! -e "$ACTIVITY_WINDOW_FIXTURE/later-probed" ]]; do sleep 0.02; done
        ;;
    */e-later/node_modules) touch "$ACTIVITY_WINDOW_FIXTURE/later-probed" ;;
    */d-error/node_modules | */f-later-error/node_modules) exit 2 ;;
esac
exec /usr/bin/find "$@"
EOF_FIND
chmod +x "$fixture/bin/find"
export ACTIVITY_WINDOW_FIXTURE="$fixture" PATH="$fixture/bin:$PATH"
export MO_PURGE_ACTIVITY_TOTAL_TIMEOUT_SEC=5 MO_PURGE_ACTIVITY_TIMEOUT_SEC=2 MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
[[ -e "$fixture/later-probed" ]] || exit 1
for name in a-waits b-fast c-recent d-error e-later f-later-error; do
    [[ -d "$fixture/www/$name/node_modules" ]] || exit 1
done
printf 'FIXTURE=%s\n' "$fixture"
EOF_WINDOW
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local fixture
    fixture="$(printf '%s\n' "$output" | sed -n 's/^FIXTURE=//p')"
    [[ -n "$fixture" ]] || return 1
    [[ "$output" == *"SELECTED:$fixture/www/a-waits/node_modules"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SELECTED:$fixture/www/b-fast/node_modules"* ]] || return 1
    [[ "$output" == *"SELECTED:$fixture/www/e-later/node_modules"* ]] || return 1
    [[ "$output" != *"SELECTED:$fixture/www/c-recent/node_modules"* ]] || return 1
    [[ "$output" != *"SELECTED:$fixture/www/d-error/node_modules"* ]] || return 1
    [[ "$output" != *"SELECTED:$fixture/www/f-later-error/node_modules"* ]] || return 1
}

@test "activity sliding window keeps result status bound to its original index" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_INDEX'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/activity-index.XXXXXX")
for name in a-delayed b-failed c-control d-recent e-error; do
    mkdir -p "$fixture/www/$name/node_modules"
    touch "$fixture/www/$name/package.json"
done
PURGE_SEARCH_PATHS=("$fixture/www")
scan_purge_targets() { printf '%s\n' "$fixture/www/"{a-delayed,b-failed,c-control,d-recent,e-error}/node_modules > "$2"; }
purge_artifact_has_authored_content() { return 1; }
purge_node_modules_is_protected() { return 1; }
get_optimal_parallel_jobs() { echo 2; }
get_dir_size_kb() { echo 1; }
safe_remove() { printf 'SELECTED:%s\n' "$1"; }
is_recently_modified() {
    case "$1" in
        */a-delayed/node_modules) sleep 0.4 ;;
        */d-recent/node_modules) _PURGE_ACTIVITY_STATE=recent; return 0 ;;
        */e-error/node_modules) _PURGE_ACTIVITY_STATE=uncertain; return 0 ;;
    esac
    _PURGE_ACTIVITY_STATE=old
    return 1
}
printf() {
    if [[ "$1" == '%s %s %s\n' && "${item:-}" == */b-failed/node_modules ]]; then
        builtin printf '1 old 1700000000\n'
        exit 7
    fi
    builtin printf "$@"
}
export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
printf 'FIXTURE=%s\n' "$fixture"
EOF_INDEX
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local fixture
    fixture="$(printf '%s\n' "$output" | sed -n 's/^FIXTURE=//p')"
    [[ -n "$fixture" ]] || return 1
    [[ "$output" == *"SELECTED:$fixture/www/a-delayed/node_modules"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SELECTED:$fixture/www/c-control/node_modules"* ]] || return 1
    [[ "$output" != *"SELECTED:$fixture/www/b-failed/node_modules"* ]] || return 1
    [[ "$output" != *"SELECTED:$fixture/www/d-recent/node_modules"* ]] || return 1
    [[ "$output" != *"SELECTED:$fixture/www/e-error/node_modules"* ]] || return 1
}

@test "purge menu rows reuse the activity mtime and batch scratch removal" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_ROWS'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/menu-rows.XXXXXX")
for name in a-one b-two c-three d-four; do
    mkdir -p "$fixture/www/$name/node_modules"
    touch "$fixture/www/$name/package.json"
done
PURGE_SEARCH_PATHS=("$fixture/www")
scan_purge_targets() { printf '%s\n' "$fixture/www/"{a-one,b-two,c-three,d-four}/node_modules > "$2"; }
purge_artifact_has_authored_content() { return 1; }
purge_node_modules_is_protected() { return 1; }
get_optimal_parallel_jobs() { echo 2; }
get_dir_size_kb() { echo 1; }
safe_remove() { printf 'SELECTED:%s\n' "$1"; }
get_file_mtime() { printf 'x\n' >> "$fixture/mtime-calls"; echo 1577836800; }
register_temp_file() { printf '%s\n' "$1" >> "$fixture/registered"; }
is_registered_scratch() {
    local arg
    for arg in "$@"; do
        [[ -f "$fixture/registered" ]] && grep -Fqx -- "$arg" "$fixture/registered" && return 0
    done
    return 1
}
cat() {
    if is_registered_scratch "$@"; then printf 'x\n' >> "$fixture/cat-calls"; fi
    command cat "$@"
}
rm() {
    if is_registered_scratch "$@"; then printf 'x\n' >> "$fixture/rm-calls"; fi
    command rm "$@"
}
export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
while IFS= read -r scratch; do
    [[ ! -e "$scratch" ]] || { echo "LEFT:$scratch"; exit 1; }
done < "$fixture/registered"
count_lines() { if [[ -f "$1" ]]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }
printf 'MTIME_CALLS=%s\n' "$(count_lines "$fixture/mtime-calls")"
printf 'CAT_CALLS=%s\n' "$(count_lines "$fixture/cat-calls")"
printf 'RM_CALLS=%s\n' "$(count_lines "$fixture/rm-calls")"
EOF_ROWS
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local name
    for name in a-one b-two c-three d-four; do
        [[ "$output" == *"SELECTED:"*"/www/$name/node_modules"* ]] || { echo "$output"; return 1; }
    done
    # Per artifact: the activity worker and the final pre-delete recheck.
    # The menu row reuses the worker's read instead of taking a third.
    [[ "$output" == *"MTIME_CALLS=8"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CAT_CALLS=0"* ]] || { echo "$output"; return 1; }
    # Dedupe output, activity batch, size batch: one removal each.
    [[ "$output" == *"RM_CALLS=3"* ]] || { echo "$output"; return 1; }
}

@test "purge binding rechecks a scan root once instead of per candidate" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_BIND'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/bind-count.XXXXXX")
for name in a-one b-two c-three d-four; do
    mkdir -p "$fixture/www/$name/node_modules"
    touch "$fixture/www/$name/package.json"
done
PURGE_SEARCH_PATHS=("$fixture/www")
scan_purge_targets() { printf '%s\n' "$fixture/www/"{a-one,b-two,c-three,d-four}/node_modules > "$2"; }
purge_artifact_has_authored_content() { return 1; }
purge_node_modules_is_protected() { return 1; }
get_optimal_parallel_jobs() { echo 2; }
get_dir_size_kb() { echo 1; }
safe_remove() { printf 'SELECTED:%s\n' "$1"; }
is_path_whitelisted() { printf 'WL\n' >> "$fixture/phase-log"; return 1; }
is_recently_modified() { printf 'ACT\n' >> "$fixture/phase-log"; _PURGE_ACTIVITY_STATE=old; return 1; }
_mole_path_matches_identity() {
    printf 'ID\n' >> "$fixture/phase-log"
    _mole_snapshot_path_identity "$1" || return 1
    [[ "$_MOLE_PATH_SNAPSHOT_PARENT" == "$2" ]] || return 1
    [[ "$_MOLE_PATH_SNAPSHOT_PARENT_ID" == "$3" ]] || return 1
    [[ "$_MOLE_PATH_SNAPSHOT_TARGET_ID" == "$4" ]]
}
export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
bind_checks=$(awk '$0 == "WL" { bind = 1 } $0 == "ACT" { exit } bind && $0 == "ID" { n++ } END { print n + 0 }' "$fixture/phase-log")
printf 'BIND_IDENTITY_CHECKS=%s\n' "$bind_checks"
EOF_BIND
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local name
    for name in a-one b-two c-three d-four; do
        [[ "$output" == *"SELECTED:"*"/www/$name/node_modules"* ]] || { echo "$output"; return 1; }
    done
    # One lexical and one physical root check for the single scan root.
    [[ "$output" == *"BIND_IDENTITY_CHECKS=2"* ]] || { echo "$output"; return 1; }
}

@test "purge binding drops candidates whose scan root changed while binding" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_SWAP'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/bind-swap.XXXXXX")
for name in a-one b-two; do
    mkdir -p "$fixture/www/$name/node_modules"
    touch "$fixture/www/$name/package.json"
    touch -t 202001010101 "$fixture/www/$name/node_modules"
done
PURGE_SEARCH_PATHS=("$fixture/www")
scan_purge_targets() { printf '%s\n' "$fixture/www/"{a-one,b-two}/node_modules > "$2"; }
purge_artifact_has_authored_content() { return 1; }
purge_node_modules_is_protected() { return 1; }
get_optimal_parallel_jobs() { echo 2; }
get_dir_size_kb() { echo 1; }
safe_remove() { printf 'SELECTED:%s\n' "$1"; }
# Replace the scan root with a copy while the first candidate is bound.
is_path_whitelisted() {
    if [[ ! -e "$fixture/swapped" ]]; then
        : > "$fixture/swapped"
        mv "$fixture/www" "$fixture/www.orig"
        cp -Rp "$fixture/www.orig" "$fixture/www"
    fi
    return 1
}
export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
printf 'OUTCOME=%s\n' "$PURGE_RUN_OUTCOME"
EOF_SWAP
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"OUTCOME=no_candidates"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"No eligible project artifacts to purge"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"SELECTED:"* ]] || { echo "$output"; return 1; }
}

@test "purge content probes overlap within a root and publish in input order" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_POOL'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/probe-pool.XXXXXX")
get_optimal_parallel_jobs() { echo 4; }
# The first probe finishes only after the second one has started, so a
# serial filter records SERIAL and the pool publishes the slow item first.
is_protected_purge_artifact() {
    PURGE_PROTECTION_UNVERIFIED=false
    case "$1" in
        */a-slow/node_modules)
            local n
            for ((n = 0; n < 150; n++)); do
                [[ ! -e "$fixture/b-started" ]] || return 1
                sleep 0.02
            done
            printf 'SERIAL\n' >> "$fixture/serial"
            return 1
            ;;
        */b-fast/node_modules) : > "$fixture/b-started"; return 1 ;;
        */c-protected/node_modules) return 0 ;;
    esac
    return 1
}
printf '%s\n' "$fixture/"{a-slow,b-fast,c-protected,d-last}/node_modules |
    filter_protected_artifacts "" "$fixture/verified" > "$fixture/kept"
[[ ! -e "$fixture/serial" ]] || { echo SERIAL_PROBES; exit 1; }
[[ ! -e "$fixture/verified.probes" ]] || { echo PROBES_LEFT; exit 1; }
printf 'KEPT=%s\n' "$(tr '\n' ' ' < "$fixture/kept")"
printf 'VERIFIED=%s\n' "$(tr '\n' ' ' < "$fixture/verified")"
printf 'FIXTURE=%s\n' "$fixture"
EOF_POOL
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local fixture
    fixture="$(printf '%s\n' "$output" | sed -n 's/^FIXTURE=//p')"
    [[ -n "$fixture" ]] || return 1
    local expected="$fixture/a-slow/node_modules $fixture/b-fast/node_modules $fixture/d-last/node_modules "
    [[ "$output" == *"KEPT=$expected"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"VERIFIED=$expected"* ]] || { echo "$output"; return 1; }
}

@test "purge keeps a candidate whose content probe left no record, unverified" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_LOST'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/probe-lost.XXXXXX")
get_optimal_parallel_jobs() { echo 4; }
is_protected_purge_artifact() { PURGE_PROTECTION_UNVERIFIED=false; return 1; }
# The probe for b-lost reaches a clean verdict but its record is never written.
printf() {
    if [[ "$1" == '%s %s %s\n' && "${item:-}" == */b-lost/node_modules ]]; then
        return 1
    fi
    builtin printf "$@"
}
builtin printf '%s\n' "$fixture/"{a-ok,b-lost}/node_modules |
    filter_protected_artifacts "" "$fixture/verified" > "$fixture/kept"
builtin printf 'KEPT=%s\n' "$(tr '\n' ' ' < "$fixture/kept")"
builtin printf 'VERIFIED=%s\n' "$(tr '\n' ' ' < "$fixture/verified")"
builtin printf 'FIXTURE=%s\n' "$fixture"
EOF_LOST
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local fixture
    fixture="$(printf '%s\n' "$output" | sed -n 's/^FIXTURE=//p')"
    [[ -n "$fixture" ]] || return 1
    [[ "$output" == *"KEPT=$fixture/a-ok/node_modules $fixture/b-lost/node_modules "* ]] || { echo "$output"; return 1; }
    # Only a recorded clean verdict may skip the review walk.
    [[ "$output" == *"VERIFIED=$fixture/a-ok/node_modules "* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"VERIFIED="*"b-lost"* ]] || { echo "$output"; return 1; }
}

@test "purge content probe filter stops when the scan sentinel is removed" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_CANCEL'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/probe-cancel.XXXXXX")
get_optimal_parallel_jobs() { echo 4; }
is_protected_purge_artifact() {
    printf '%s\n' "$1" >> "$fixture/probed"
    PURGE_PROTECTION_UNVERIFIED=false
    return 1
}

: > "$fixture/scanning"
result=0
{
    printf '%s\n' "$fixture/a-first/node_modules"
    rm -f "$fixture/scanning"
    printf '%s\n' "$fixture/b-after-cancel/node_modules"
} | filter_protected_artifacts "" "$fixture/verified" "$fixture/scanning" > "$fixture/kept" || result=$?
printf 'STATUS=%s\n' "$result"
[[ ! -s "$fixture/kept" ]] || { echo PUBLISHED; exit 1; }
[[ ! -e "$fixture/verified.probes" ]] || { echo PROBES_LEFT; exit 1; }
if grep -q b-after-cancel "$fixture/probed" 2> /dev/null; then echo LATER_PROBED; exit 1; fi
EOF_CANCEL
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"STATUS=130"* ]] || { echo "$output"; return 1; }
}

@test "purge content probes never run more than four at a time and keep input order past the pool" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_WIDE'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/probe-wide.XXXXXX")
mkdir "$fixture/live"
# A reported pool size above the cap of four must still run four probes at most.
get_optimal_parallel_jobs() { echo 8; }
# Earlier items take longer, so completions arrive in reverse input order.
# Every fourth item is protected and must be left out of both lists.
is_protected_purge_artifact() {
    PURGE_PROTECTION_UNVERIFIED=false
    local n="${1%/node_modules}" pause
    n=$((10#${n##*/p}))
    : > "$fixture/live/$n"
    ls "$fixture/live" | wc -l | tr -d ' ' >> "$fixture/concurrency"
    printf -v pause '0.%02d' $((20 - n))
    sleep "$pause"
    rm -f "$fixture/live/$n"
    [[ $((n % 4)) -ne 0 ]] || return 0
    return 1
}
for n in 01 02 03 04 05 06 07 08 09 10 11 12; do
    printf '%s\n' "$fixture/p$n/node_modules"
done | filter_protected_artifacts "" "$fixture/verified" > "$fixture/kept"
printf 'PEAK=%s\n' "$(sort -n "$fixture/concurrency" | tail -1)"
printf 'KEPT=%s\n' "$(sed 's|.*/\(p[0-9]*\)/node_modules|\1|' "$fixture/kept" | tr '\n' ' ')"
printf 'VERIFIED=%s\n' "$(sed 's|.*/\(p[0-9]*\)/node_modules|\1|' "$fixture/verified" | tr '\n' ' ')"
EOF_WIDE
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local peak
    peak="$(printf '%s\n' "$output" | sed -n 's/^PEAK=//p')"
    # Four ran together (the pool filled) and never more (the cap held).
    [[ "$peak" -ge 3 && "$peak" -le 4 ]] || { echo "peak=$peak"; echo "$output"; return 1; }
    [[ "$output" == *"KEPT=p01 p02 p03 p05 p06 p07 p09 p10 p11 "* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"VERIFIED=p01 p02 p03 p05 p06 p07 p09 p10 p11 "* ]] || { echo "$output"; return 1; }
}

@test "purge content probe signal inside a full pool stops the filter with nothing published" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_POOLSIG'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/probe-poolsig.XXXXXX")
get_optimal_parallel_jobs() { echo 4; }
# The first probe is interrupted while three slower ones run and three more
# items wait for a slot, so the signal arrives through the refill wait.
is_protected_purge_artifact() {
    PURGE_PROTECTION_UNVERIFIED=false
    case "$1" in
        */q01/node_modules) return 130 ;;
    esac
    sleep 0.3
    return 1
}
result=0
for n in 01 02 03 04 05 06 07; do
    printf '%s\n' "$fixture/q$n/node_modules"
done | filter_protected_artifacts "" "$fixture/verified" > "$fixture/kept" || result=$?
printf 'STATUS=%s\n' "$result"
[[ ! -s "$fixture/kept" ]] || { echo PUBLISHED; exit 1; }
[[ ! -s "$fixture/verified" ]] || { echo VERIFIED_PUBLISHED; exit 1; }
[[ ! -e "$fixture/verified.probes" ]] || { echo PROBES_LEFT; exit 1; }
EOF_POOLSIG
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"STATUS=130"* ]] || { echo "$output"; return 1; }
}

@test "purge content probe filter publishes nothing when the sentinel goes away during the last probes" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF_LATE'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/probe-late.XXXXXX")
get_optimal_parallel_jobs() { echo 4; }
: > "$fixture/scanning"
# Control: with the sentinel in place the same input is published.
is_protected_purge_artifact() { PURGE_PROTECTION_UNVERIFIED=false; return 1; }
result=0
printf '%s\n' "$fixture/a-only/node_modules" |
    filter_protected_artifacts "" "$fixture/control-verified" "$fixture/scanning" > "$fixture/control-kept" || result=$?
printf 'CONTROL=%s:%s\n' "$result" "$(tr '\n' ' ' < "$fixture/control-kept")"
# The cancel arrives after the last item was read, while its probe runs.
is_protected_purge_artifact() {
    PURGE_PROTECTION_UNVERIFIED=false
    rm -f "$fixture/scanning"
    return 1
}
result=0
printf '%s\n' "$fixture/a-only/node_modules" |
    filter_protected_artifacts "" "$fixture/verified" "$fixture/scanning" > "$fixture/kept" || result=$?
printf 'STATUS=%s\n' "$result"
[[ ! -s "$fixture/kept" ]] || { echo PUBLISHED; exit 1; }
[[ ! -e "$fixture/verified" ]] || { echo VERIFIED_RECREATED; exit 1; }
[[ ! -e "$fixture/verified.probes" ]] || { echo PROBES_LEFT; exit 1; }
printf 'DONE\n'
EOF_LATE
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"CONTROL=0:"*"a-only/node_modules"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"STATUS=130"* && "$output" == *"DONE"* ]] || { echo "$output"; return 1; }
}

@test "scan_purge_targets leaves a verified sidecar only for the caller that names one" {
    mkdir -p "$HOME/www/test-project/node_modules"
    touch "$HOME/www/test-project/package.json"
    local plain="$BATS_TEST_TMPDIR/plain" asked="$BATS_TEST_TMPDIR/asked" failed="$BATS_TEST_TMPDIR/failed"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PLAIN="$plain" ASKED="$asked" FAILED="$failed" MO_USE_FIND=1 \
        /bin/bash --noprofile --norc <<'EOF_SIDECAR'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
scan_purge_targets "$HOME/www" "$PLAIN"
# The filter appends to the sidecar, so a leftover entry would survive a rescan.
printf '%s\n' "$HOME/stale/node_modules" > "$ASKED.verified"
scan_purge_targets "$HOME/www" "$ASKED" "$ASKED.verified"
# A filter that fails after writing its scratch must not leave it behind.
filter_protected_artifacts() {
    cat > /dev/null
    : > "$2"
    : > "$2.probes"
    return 130
}
rc=0
scan_purge_targets "$HOME/www" "$FAILED" "$FAILED.verified" || rc=$?
printf 'FAILED_RC=%s\n' "$rc"
EOF_SIDECAR
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"FAILED_RC=130"* ]] || { echo "$output"; return 1; }
    # Control: both completed scans found the candidate.
    grep -Fxq "$HOME/www/test-project/node_modules" "$plain" || { echo "plain scan found nothing"; return 1; }
    grep -Fxq "$HOME/www/test-project/node_modules" "$asked" || { echo "named scan found nothing"; return 1; }
    local leftovers
    # shellcheck disable=SC2010  # Scratch directory with mktemp-generated ASCII names.
    leftovers="$(ls "$BATS_TEST_TMPDIR" | grep '^plain\.' || true)"
    [ -z "$leftovers" ] || { echo "plain scan left: $leftovers"; return 1; }
    # The caller that named a sidecar gets the verified list, and nothing else.
    grep -Fxq "$HOME/www/test-project/node_modules" "$asked.verified" || { echo "no verified list"; return 1; }
    ! grep -Fq "$HOME/stale/node_modules" "$asked.verified" || { echo "stale entry survived the rescan"; return 1; }
    # shellcheck disable=SC2010  # Scratch directory with mktemp-generated ASCII names.
    leftovers="$(ls "$BATS_TEST_TMPDIR" | grep '^asked\.' | tr '\n' ' ' || true)"
    [ "$leftovers" = "asked.verified " ] || { echo "named scan left: $leftovers"; return 1; }
    # shellcheck disable=SC2010  # Scratch directory with mktemp-generated ASCII names.
    leftovers="$(ls "$BATS_TEST_TMPDIR" | grep '^failed\.' | tr '\n' ' ' || true)"
    [ -z "$leftovers" ] || { echo "failed scan left: $leftovers"; return 1; }
}

@test "purge authored probes preserve signals through the final guard and pool" {
    local failures=0
    for source in find git; do
        for code in 124 130 143; do
            run env HOME="$BATS_TEST_TMPDIR/$source-$code" PROJECT_ROOT="$PROJECT_ROOT" PROBE_SOURCE="$source" PROBE_CODE="$code" /bin/bash <<'EOF'
set -euo pipefail
mkdir -p "$HOME/repo/build"
# Complete the real activity walk before reaching the injected authored probe.
touch -t 202001010000 "$HOME/repo/build"
git init -q "$HOME/repo"
source "$PROJECT_ROOT/lib/clean/project.sh"
eval "original_$(declare -f run_with_timeout)"
run_with_timeout() {
    if [[ "$PROBE_SOURCE" == find && "$2" == /usr/bin/find ]]; then return "$PROBE_CODE"; fi
    original_run_with_timeout "$@"
}
mole_git_ls_files() { return "$PROBE_CODE"; }
is_safe_configured_purge_artifact() { return 0; }
for layer in purge_artifact_has_authored_content is_protected_purge_artifact _mole_purge_final_remove_guard; do
    rc=0
    "$layer" "$HOME/repo/build" || rc=$?
    expected="$PROBE_CODE"
    if [[ "$PROBE_CODE" == 124 ]]; then
        case "$layer" in
            purge_artifact_has_authored_content) expected=2 ;;
            is_protected_purge_artifact) expected=0 ;;
            *) expected=1 ;;
        esac
    fi
    [[ "$rc" == "$expected" ]] || { echo "$layer: $rc != $expected"; exit 11; }
done
rc=0
printf '%s\n' "$HOME/repo/build" | filter_protected_artifacts "" "$HOME/verified" > "$HOME/output" || rc=$?
if [[ "$PROBE_CODE" == 124 ]]; then
    [[ "$rc" == 0 && -s "$HOME/output" && ! -s "$HOME/verified" ]] || exit 12
else
    [[ "$rc" == "$PROBE_CODE" && ! -s "$HOME/output" && ! -s "$HOME/verified" ]] || exit 13
fi
EOF
            [ "$status" -eq 0 ] || { echo "$source/$code: $output"; failures=$((failures + 1)); }
        done
    done
    [ "$failures" -eq 0 ]
}

@test "purge authored cancellation stops later targets at review removal and sink" {
    local failures=0
    for phase in review removal sink; do
        run env HOME="$BATS_TEST_TMPDIR/$phase" PROJECT_ROOT="$PROJECT_ROOT" PHASE="$phase" /bin/bash <<'EOF'
set -euo pipefail
mkdir -p "$HOME/www/a/node_modules" "$HOME/www/b/node_modules"
HOME=$(cd "$HOME" && pwd -P)
mkdir -p "$HOME/.cache/mole"
touch "$HOME/www/a/package.json" "$HOME/www/b/package.json"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
PURGE_SEARCH_PATHS=("$HOME/www")
scan_purge_targets() { printf '%s\n' "$HOME/www/"{a,b}/node_modules > "$2"; }
get_dir_size_kb() { echo 1; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
purge_artifact_has_authored_content() {
    [[ "$1" == */a/node_modules ]] || return 1
    echo call >> "$HOME/probes"
    count=$(wc -l < "$HOME/probes")
    case "$PHASE" in
        review) return 130 ;;
        removal) [[ "$count" -lt 2 ]] || return 130 ;;
        sink) [[ "$count" -lt 3 ]] || return 130 ;;
    esac
    return 1
}
safe_remove() {
    [[ "$1" != */b/node_modules ]] || echo LATER_SINK >> "$HOME/later"
    _mole_purge_final_remove_guard "$1"
}
rc=0
clean_project_artifacts || rc=$?
[[ "$rc" == 130 && "$PURGE_RUN_OUTCOME" == cancelled ]] || { echo "RC=$rc OUTCOME=$PURGE_RUN_OUTCOME"; exit 11; }
[[ ! -e "$HOME/later" ]] || exit 12
EOF
        [ "$status" -eq 0 ] || { echo "$phase: $output"; failures=$((failures + 1)); }
    done
    [ "$failures" -eq 0 ]
}

@test "scan_purge_targets still walks when find rejects the dataless flag name" {
	# An older macOS find that does not know `dataless` fails the whole walk
	# with the flag in it. The probe must turn the prune off instead.
	local root="$HOME/dataless-probe"
	mkdir -p "$root/app/node_modules"
	touch "$root/app/package.json"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
_MOLE_PURGE_FIND=find  # route the purge walk through the stub
run_with_timeout() { shift; "$@"; }
fd() { return 1; }
find() {
	local arg
	for arg in "$@"; do
		if [[ "$arg" == "-flags" ]]; then
			echo "FLAG_SEEN" >> "$HOME/walk.log"
			echo "find: -flags: dataless: illegal flag name" >&2
			return 1
		fi
	done
	/usr/bin/find "$@"
}
scan_purge_targets "$ROOT" "$SCAN_OUTPUT"
cat "$SCAN_OUTPUT"
echo "WALK_LOG:$(cat "$HOME/walk.log")"
EOF

	rm -f "$scan_output" "$HOME/walk.log"
	rm -rf "$root"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"$root/app/node_modules"* ]] || return 1
	[[ "$output" == *"WALK_LOG:FLAG_SEEN"* ]] || return 1
	[[ "$output" != *"WALK_LOG:FLAG_SEEN"*"FLAG_SEEN"* ]]
}

@test "scan_purge_targets skips online-only cloud folders and never uses fd for a cloud root (#1679)" {
	local cloud="$HOME/Library/CloudStorage/CloudDrive-test"
	mkdir -p "$cloud/Local/app/node_modules" "$cloud/OnlineOnly/app/node_modules"
	touch "$cloud/Local/app/package.json" "$cloud/OnlineOnly/app/package.json"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" CLOUD="$cloud" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
_MOLE_PURGE_FIND=find  # route the purge walk through the stub
run_with_timeout() { shift; "$@"; }
fd() { echo "FD_USED" >> "$HOME/walk.log"; return 1; }
# A real dataless flag needs a File Provider, so the stub stands in for it with
# a name match and records that every walk asked for the flag.
find() {
	local -a args=()
	local saw_flag=false
	while [[ $# -gt 0 ]]; do
		if [[ "$1" == "-flags" && "${2:-}" == "+dataless" ]]; then
			args+=(-name OnlineOnly)
			saw_flag=true
			shift 2
			continue
		fi
		args+=("$1")
		shift
	done
	[[ "${args[0]}" != "$CLOUD" ]] || echo "WALK_DATALESS=$saw_flag" >> "$HOME/walk.log"
	/usr/bin/find "${args[@]}"
}
scan_purge_targets "$CLOUD" "$SCAN_OUTPUT"
cat "$SCAN_OUTPUT"
cat "$HOME/walk.log"
EOF

	rm -f "$scan_output" "$HOME/walk.log"
	rm -rf "$HOME/Library/CloudStorage"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"$cloud/Local/app/node_modules"* ]] || return 1
	[[ "$output" != *"OnlineOnly/app/node_modules"* ]] || return 1
	[[ "$output" == *"WALK_DATALESS=true"* ]] || return 1
	[[ "$output" != *"WALK_DATALESS=false"* ]] || return 1
	[[ "$output" != *"FD_USED"* ]]
}

@test "purge keeps the dataless prune with GNU find first in PATH" {
	# GNU findutils has no -flags primary, so a PATH find would always answer
	# "unknown" and the walk would list online-only cloud folders. The probe
	# and both walks use the system find instead.
	local root="$HOME/gnu-find-purge"
	local stub_bin="$HOME/gnu-find-bin"
	mkdir -p "$root/app/node_modules" "$stub_bin"
	touch "$root/app/package.json"
	cat > "$stub_bin/find" <<'STUB'
#!/bin/bash
echo "PATH_FIND $*" >> "$HOME/gnu-find.log"
for arg in "$@"; do
	[[ "$arg" == "-flags" ]] && { echo "find: unknown predicate '-flags'" >&2; exit 1; }
done
exec /usr/bin/find "$@"
STUB
	chmod +x "$stub_bin/find"

	local scan_output
	scan_output="$(mktemp)"
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$stub_bin:$PATH" ROOT="$root" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
run_with_timeout() { shift; "$@"; }
fd() { return 1; }
rc=0
_purge_find_knows_dataless || rc=$?
echo "DATALESS_RC=$rc"
scan_purge_targets "$ROOT" "$SCAN_OUTPUT"
cat "$SCAN_OUTPUT"
EOF

	local path_find_calls=""
	path_find_calls=$(cat "$HOME/gnu-find.log" 2> /dev/null || true)
	rm -f "$scan_output" "$HOME/gnu-find.log"
	rm -rf "$root" "$stub_bin"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"DATALESS_RC=0"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"$root/app/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$path_find_calls" != *"-flags"* ]] || { echo "$path_find_calls"; return 1; }
	[[ "$path_find_calls" != *"$root -mindepth"* ]] || { echo "$path_find_calls"; return 1; }
}

@test "dataless capability signals cancel discovery before any candidate is published" {
    local signal
    for signal in 130 143; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SIGNAL="$signal" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
_MOLE_PURGE_FIND=find  # route the purge walk through the stub
mkdir -p "$HOME/.cache/mole" "$HOME/projects/app/node_modules"
touch "$HOME/projects/app/package.json"
run_with_timeout() { shift; "$@"; }
fd() { return 1; }
find() {
    local arg
    for arg in "$@"; do
        if [[ "$arg" == -flags ]]; then return "$SIGNAL"; fi
    done
    /usr/bin/find "$@"
}
rc=0
scan_purge_targets "$HOME/projects" "$HOME/result" || rc=$?
[[ $rc -eq $SIGNAL ]] || exit 1
[[ ! -s "$HOME/result" ]] || exit 1
SH
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    done
}

# #1666: a container root (purge_paths entry that is not a project) is scanned
# as one unit first. Only when that scan times out is it scanned again one
# child at a time, each with its own budget, so one slow project no longer
# skips every sibling under the same root.
_purge_unit_flow_script() {
	cat <<'EOF_FLOW'
# These tests judge walk coverage. The open-file and authored-content probes
# run under the scan deadline and an unknown answer keeps a target silently, so
# on a loaded CI runner one candidate went missing at random; the probes have
# their own tests.
purge_artifact_in_use() { return 1; }
purge_artifact_has_authored_content() { return 1; }
get_dir_size_kb() { echo 4; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
purge_target_activity_still_safe() { return 0; }
safe_remove() { printf 'REMOVE:%s\n' "$1"; }
export MOLE_DRY_RUN=1
clean_rc=0
clean_project_artifacts </dev/null || clean_rc=$?
printf 'RC=%s OUTCOME=%s\n' "$clean_rc" "$PURGE_RUN_OUTCOME"
EOF_FLOW
}

@test "purge falls back to child units when a container root times out and keeps completed siblings (#1666)" {
	local root="$HOME/sites-1666"
	local name
	for name in a-fast b-slow c-fast; do
		mkdir -p "$root/$name/node_modules"
		touch "$root/$name/package.json"
	done
	local stub="$HOME/find-1666-slow"
	cat > "$stub" <<'STUB'
#!/bin/bash
# A walk that enters b-slow never finishes in time: the child walk itself, or
# any deep walk started at the container root.
if [[ "$1" == "$ROOT/b-slow" ]]; then exec /bin/sleep 20; fi
if [[ "$1" == "$ROOT" && " $* " != *" -maxdepth 1 "* ]]; then exec /bin/sleep 20; fi
exec /usr/bin/find "$@"
STUB
	chmod +x "$stub"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" STUB="$stub" FLOW="$(_purge_unit_flow_script)" \
		MO_USE_FIND=1 MO_PURGE_SCAN_TIMEOUT_SEC=3 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
_MOLE_PURGE_FIND="$STUB"  # route the purge walk through the stub
PURGE_SEARCH_PATHS=("$ROOT")
get_optimal_parallel_jobs() { echo 2; }
eval "$FLOW"
EOF

	rm -rf "$root" "$stub"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/a-fast/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/c-fast/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/b-slow/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Skipped 1 project scan root because scanning did not complete"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"~/sites-1666/b-slow"*"(status 124)"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"OUTCOME=incomplete"* ]] || { echo "$output"; return 1; }
}

@test "purge scans a container root that completes as one unit with one find call (#1666)" {
	local root="$HOME/sites-1666-calls"
	mkdir -p "$root/a/node_modules" "$root/b/.cache"
	touch "$root/a/package.json" "$root/b/package.json"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n' > "$root/b/.cache/CACHEDIR.TAG"
	local stub="$HOME/find-1666-calls" log="$HOME/find-1666-calls.log"
	cat > "$stub" <<'STUB'
#!/bin/bash
printf '%s\t%s\n' "$1" "$*" >> "$LOG"
exec /usr/bin/find "$@"
STUB
	chmod +x "$stub"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" STUB="$stub" LOG="$log" FLOW="$(_purge_unit_flow_script)" \
		MO_USE_FIND=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
_MOLE_PURGE_FIND="$STUB"  # route the purge walk through the stub
PURGE_SEARCH_PATHS=("$ROOT")
eval "$FLOW"
EOF

	local root_calls a_calls b_calls root_deep
	root_calls=$(awk -F'\t' -v r="$root" '$1 == r' "$log" | wc -l | tr -d ' ')
	root_deep=$(awk -F'\t' -v r="$root" '$1 == r && $2 !~ / -maxdepth 1 /' "$log" | wc -l | tr -d ' ')
	a_calls=$(awk -F'\t' -v r="$root/a" '$1 == r' "$log" | wc -l | tr -d ' ')
	b_calls=$(awk -F'\t' -v r="$root/b" '$1 == r' "$log" | wc -l | tr -d ' ')
	rm -rf "$root" "$stub" "$log"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/a/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/b/.cache"* ]] || { echo "$output"; return 1; }
	[[ "$root_calls" == 1 && "$root_deep" == 1 ]] || { echo "ROOT=$root_calls DEEP=$root_deep"; return 1; }
	[[ "$a_calls" == 0 && "$b_calls" == 0 ]] || { echo "A=$a_calls B=$b_calls"; return 1; }
}

@test "purge keeps target and CACHEDIR.TAG depth coverage when walking scan units (#1666)" {
	# Cargo's own tag: a bare tag proves nothing under a name that is no target.
	local sig=$'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.'
	local box="$HOME/parity-1666"
	local container="$box/container" project="$box/project"
	# Container root: targets at depth 1, 2, 6 and 7; tags at depth 2, 3, 7 and 8.
	mkdir -p "$container/node_modules" "$container/x/node_modules" \
		"$container/x/a/b/c/d/node_modules" "$container/x/a/b/c/d/e/node_modules" \
		"$container/t" "$container/x/k" "$container/x/a/b/c/d/cachy" "$container/x/a/b/c/d/e/cachy"
	touch "$container/x/package.json"
	printf '%s\n' "$sig" > "$container/t/CACHEDIR.TAG"
	printf '%s\n' "$sig" > "$container/x/k/CACHEDIR.TAG"
	printf '%s\n' "$sig" > "$container/x/a/b/c/d/cachy/CACHEDIR.TAG"
	printf '%s\n' "$sig" > "$container/x/a/b/c/d/e/cachy/CACHEDIR.TAG"
	# Project root: direct-child target, tags at depth 1 and 2.
	mkdir -p "$project/node_modules" "$project/c"
	touch "$project/package.json"
	printf '%s\n' "$sig" > "$project/CACHEDIR.TAG"
	printf '%s\n' "$sig" > "$project/c/CACHEDIR.TAG"

	# Force a timeout on the second pass so child units exercise shifted depth
	# limits. This checks coverage, not elapsed time: leave the ordinary scans
	# their normal budget instead of racing a two-second deadline under CI load.
	local stub="$HOME/find-1666-parity"
	cat > "$stub" <<'STUB'
#!/bin/bash
printf '%s\n' "$1" >> "$BOX/walks-$FALLBACK"
if [[ "$FALLBACK" == 1 && "$1" == "$BOX/container" && " $* " != *" -maxdepth 1 "* && " $* " != *" -maxdepth 0 "* ]]; then
	exit 124
fi
exec /usr/bin/find "$@"
STUB
	chmod +x "$stub"

	local expected="container/x/a/b/c/d/cachy,container/x/a/b/c/d/node_modules,container/x/k,container/x/node_modules,project/c,project/node_modules"
	local fallback removed
	for fallback in 0 1; do
		run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BOX="$box" STUB="$stub" FALLBACK="$fallback" FLOW="$(_purge_unit_flow_script)" \
			MO_USE_FIND=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
_MOLE_PURGE_FIND="$STUB"  # route the purge walk through the stub
PURGE_SEARCH_PATHS=("$BOX/container" "$BOX/project")
eval "$FLOW"
EOF
		[ "$status" -eq 0 ] || { echo "$output"; rm -rf "$box" "$stub"; return 1; }
		removed=$(printf '%s\n' "$output" | sed -n "s|^REMOVE:$box/||p" | LC_ALL=C sort | paste -sd, -)
		[[ "$removed" == "$expected" ]] || { echo "FALLBACK=$fallback GOT=$removed"; echo "$output"; rm -rf "$box" "$stub"; return 1; }
		[[ "$output" != *"Skipped"* ]] || { echo "$output"; rm -rf "$box" "$stub"; return 1; }
	done
	grep -Fxq -- "$container/x" "$box/walks-1" || { rm -rf "$box" "$stub"; return 1; }
	rm -rf "$box" "$stub"
}

@test "purge never offers a CACHEDIR.TAG directory inside a depth-one .git or Library (#1666)" {
	# Cargo's own tag, so only the prune can keep these folders out.
	local sig=$'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.'
	local root="$HOME/git-tag-1666"
	mkdir -p "$root/node_modules" "$root/Library/cache"
	touch "$root/package.json"
	git -C "$root" init -q
	mkdir -p "$root/.git/lfs-cache"
	printf '%s\n' "$sig" > "$root/.git/lfs-cache/CACHEDIR.TAG"
	printf '%s\n' "$sig" > "$root/Library/cache/CACHEDIR.TAG"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" FLOW="$(_purge_unit_flow_script)" \
		MO_USE_FIND=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$ROOT")
eval "$FLOW"
EOF

	rm -rf "$root"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/.git/"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/Library/"* ]] || { echo "$output"; return 1; }
}

@test "purge container expansion keeps the root's safety rules for its children (#1666)" {
	local root="$HOME/expand-safety-1666"
	local outside="$HOME/outside-1666"
	mkdir -p "$root/node_modules" "$root/ok/node_modules" "$root/OnlineOnly/app/node_modules" \
		"$outside/app/node_modules"
	touch "$root/ok/package.json" "$root/OnlineOnly/app/package.json" "$outside/app/package.json"
	ln -s "$outside" "$root/linked"
	local stub="$HOME/find-1666-dataless" log="$HOME/find-1666-dataless.log"
	# A real dataless flag needs a File Provider; the stub turns the flag into a
	# name match on OnlineOnly and records where every walk started. The deep
	# walk of the root never finishes, so the root falls back to child units.
	cat > "$stub" <<'STUB'
#!/bin/bash
printf '%s\n' "$1" >> "$LOG"
if [[ "$1" == "$ROOT" && " $* " != *" -maxdepth 1 "* && " $* " != *" -maxdepth 0 "* ]]; then exec /bin/sleep 20; fi
args=()
while [[ $# -gt 0 ]]; do
	if [[ "$1" == "-flags" && "${2:-}" == "+dataless" ]]; then
		args+=(-name OnlineOnly)
		shift 2
		continue
	fi
	args+=("$1")
	shift
done
exec /usr/bin/find "${args[@]}"
STUB
	chmod +x "$stub"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" STUB="$stub" LOG="$log" FLOW="$(_purge_unit_flow_script)" \
		MO_USE_FIND=1 MO_PURGE_SCAN_TIMEOUT_SEC=2 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
_MOLE_PURGE_FIND="$STUB"  # route the purge walk through the stub
PURGE_SEARCH_PATHS=("$ROOT")
eval "$FLOW"
EOF

	local starts
	starts=$(cat "$log" 2> /dev/null || true)
	rm -rf "$root" "$outside" "$stub" "$log"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/ok/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"OnlineOnly"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"$outside"* && "$output" != *"REMOVE:$root/linked"* ]] || { echo "$output"; return 1; }
	[[ "$starts" == *"$root/ok"* ]] || { echo "$starts"; return 1; }
	[[ "$starts" != *"$root/OnlineOnly"* && "$starts" != *"$root/linked"* ]] || { echo "$starts"; return 1; }
	[[ "$starts" != *"$root/node_modules"* ]] || { echo "$starts"; return 1; }
}

@test "purge removes every scan unit temp file when one unit is cancelled (#1666)" {
	local box="$HOME/cancel-1666"
	local root="$box/sites"
	local name
	for name in a b c d; do
		mkdir -p "$root/$name/node_modules"
		touch "$root/$name/package.json"
	done
	mkdir -p "$box/tmp"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" TMPDIR="$box/tmp" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$ROOT")
get_optimal_parallel_jobs() { echo 2; }
scan_purge_targets() {
	local unit="${4:-$1}"
	printf '%s/node_modules\n' "$unit" > "$2"
	: > "$2.targets"; : > "$2.verified"; : > "$2.verified.probes"
	[[ "$unit" == "$ROOT" ]] && return 124
	printf '%s\n' "$unit" >> "$HOME/cancel-1666-units"
	[[ "$unit" == "$ROOT/b" ]] && return 130
	# The peer is still running when b is cancelled.
	sleep 1
	return 0
}
safe_remove() { printf 'UNEXPECTED_REMOVE:%s\n' "$1"; }
export MOLE_DRY_RUN=1
clean_rc=0
clean_project_artifacts </dev/null || clean_rc=$?
printf 'RC=%s\n' "$clean_rc"
printf 'UNITS=%s\n' "$(paste -sd, "$HOME/cancel-1666-units")"
# mole.registry.* is the process-wide temp registry that bin/purge.sh removes on exit.
printf 'LEFT=%s\n' "$(find "$TMPDIR" -type f ! -name 'mole.registry.*' | wc -l | tr -d ' ')"
EOF

	rm -rf "$box" "$HOME/cancel-1666-units"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"RC=130"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"LEFT=0"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"UNEXPECTED_REMOVE"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"UNITS="*"$root/a"* && "$output" == *"UNITS="*"$root/b"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"$root/c"* && "$output" != *"$root/d"* ]] || { echo "$output"; return 1; }
}

@test "purge reports container children left unscanned at the root cap by path (#1666)" {
	local root="$HOME/cap-1666"
	local name
	for name in a b c; do
		mkdir -p "$root/$name/node_modules"
		touch "$root/$name/package.json"
	done

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" FLOW="$(_purge_unit_flow_script)" \
		MO_PURGE_SCAN_TIMEOUT_SEC=2 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$ROOT")
get_optimal_parallel_jobs() { echo 1; }
# The root's single scan times out at once. One job and a 2 s budget give its
# fallback a 2 s cap. Unit a takes 2.5 s, so the cap has expired before b and
# c can start.
scan_purge_targets() {
	local unit="${4:-$1}"
	[[ "$unit" == "$ROOT" ]] && return 124
	printf '%s %s\n' "${unit##*/}" "$MO_PURGE_SCAN_TIMEOUT_SEC" >> "$HOME/cap-1666-units"
	sleep 2.5
	printf '%s/node_modules\n' "$unit" > "$2"
}
eval "$FLOW"
printf 'UNITS=%s\n' "$(paste -sd, "$HOME/cap-1666-units")"
EOF

	rm -rf "$root" "$HOME/cap-1666-units"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/a/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/b/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/c/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"UNITS=a 2" ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Skipped 2 project scan roots because scanning did not complete"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"~/cap-1666/b"*"(status 124)"*"~/cap-1666/c"*"(status 124)"* ]] || { echo "$output"; return 1; }
	local listed
	listed=$(printf '%s\n' "$output" | grep -c '(status ' || true)
	[[ "$listed" == 2 ]] || { echo "$output"; return 1; }
}

@test "purge stops running scan units when a later root listing is interrupted (#1666)" {
	local box="$HOME/listing-signal-1666"
	mkdir -p "$box/first/a/node_modules" "$box/second/b/node_modules" "$box/tmp"
	touch "$box/first/a/package.json" "$box/second/b/package.json"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BOX="$box" TMPDIR="$box/tmp" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$BOX/first" "$BOX/second")
get_optimal_parallel_jobs() { echo 2; }
scan_purge_targets() {
	[[ "${4:-$1}" == "$1" ]] && return 124
	printf '%s/node_modules\n' "${4:-$1}" > "$2"
	: > "$2.verified"
	sleep 3
	touch "$BOX/unit-finished"
}
_purge_list_scan_units() {
	if [[ "$1" == "$BOX/second" ]]; then
		sleep 0.3
		return 130
	fi
	_PURGE_SCAN_UNITS=("$1/a")
}
rc=0
clean_project_artifacts </dev/null || rc=$?
printf 'RC=%s\n' "$rc"
sleep 3.5
printf 'FINISHED=%s\n' "$([[ -e "$BOX/unit-finished" ]] && echo yes || echo no)"
printf 'LEFT=%s\n' "$(find "$TMPDIR" -type f ! -name 'mole.registry.*' | wc -l | tr -d ' ')"
EOF

	rm -rf "$box"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"RC=130"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"FINISHED=no"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"LEFT=0"* ]] || { echo "$output"; return 1; }
}

@test "purge prints at most ten skipped child paths and keeps the full count (#1666)" {
	local root="$HOME/many-skipped-1666"
	local i
	for i in 01 02 03 04 05 06 07 08 09 10 11 12 13; do
		mkdir -p "$root/p$i/node_modules"
		touch "$root/p$i/package.json"
	done

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" FLOW="$(_purge_unit_flow_script)" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$ROOT")
scan_purge_targets() { : > "$2"; return 124; }
eval "$FLOW"
EOF

	rm -rf "$root"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"Skipped 13 project scan roots because scanning did not complete"* ]] || { echo "$output"; return 1; }
	local listed
	listed=$(printf '%s\n' "$output" | grep -c '(status 124)' || true)
	[[ "$listed" == 10 ]] || { echo "$output"; return 1; }
	[[ "$output" == *"~/many-skipped-1666/p10"*"(status 124)"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"~/many-skipped-1666/p11"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"and 3 more"* ]] || { echo "$output"; return 1; }
}

@test "purge node_modules proves npm pnpm and yarn installs and preserves scan uncertainty" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_project_running() { return 1; }
for pair in 'package-lock.json:.package-lock.json' 'pnpm-lock.yaml:.modules.yaml' 'yarn.lock:.yarn-integrity' 'yarn.lock:.yarn-state.yml'; do
    project="$HOME/www/${pair#*:}"
    mkdir -p "$project/node_modules/example" "$project/node_modules/.cache/tool"
    touch "$project/package.json" "$project/${pair%%:*}"
    touch -t 202001010000 "$project/node_modules/example/index.js"
    touch -t 202001020000 "$project/node_modules/${pair#*:}"
    touch "$project/node_modules/.cache/tool/rebuildable"
    rc=0
    is_protected_purge_artifact "$project/node_modules" || rc=$?
    [[ $rc -eq 1 ]] || exit 1
    selected=$(printf '%s\n' "$project/node_modules" | filter_protected_artifacts)
    [[ "$selected" == "$project/node_modules" ]] || exit 1
done
for probe_status in 124 1 143; do
    run_with_timeout() { return "$probe_status"; }
    rc=0
    purge_node_modules_is_protected "$project/node_modules" || rc=$?
    if [[ $probe_status -eq 143 ]]; then [[ $rc -eq 143 ]]; else [[ $rc -eq 2 ]]; fi
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge node project process checks distinguish cwd arguments and incomplete visibility" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project="$HOME/www/name[1]"
# Each mode is a later second, so it reaches lsof instead of the last listing.
unset SECONDS
SECONDS=0
for mode in cwd args idle error partial signal; do
    SECONDS=$((SECONDS + 1))
    run_with_timeout() {
        shift
        if [[ "$1" == /usr/sbin/lsof ]]; then
            case "$mode" in
                cwd) printf 'p123\nfcwd\nn%s/src\n' "$project" ;;
                error) return 1 ;;
                partial) printf 'p123\nfcwd\nn/unrelated\n'; echo 'lsof: incomplete visibility' >&2 ;;
                signal) return 143 ;;
                *) printf 'p123\nfcwd\nn/unrelated\n' ;;
            esac
        else
            [[ "$1" == pgrep && "$3" == *'name\[1\]'* ]] || return 2
            [[ "$mode" == args ]]
        fi
    }
    rc=0
    purge_node_project_running "$project" || rc=$?
    case "$mode" in
        cwd|args) [[ $rc -eq 0 ]] ;;
        idle) [[ $rc -eq 1 ]] ;;
        error|partial) [[ $rc -eq 2 ]] ;;
        signal) [[ $rc -eq 143 ]] ;;
    esac
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge node project process check sees a real process in a non-ASCII project under LC_ALL=C" {
    local project="$HOME/www/项目 é"
    mkdir -p "$project"
    (cd "$project" && exec sleep 30) &
    local holder=$!
    sleep 0.3
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" LC_ALL=C \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$(cd "$PROJECT_PATH" && /bin/pwd -P)" || rc=$?
echo "RC=$rc"
SCRIPT
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check ignores Mole's own process tree" {
    local project="$HOME/www/own-tree"
    mkdir -p "$project"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project=$(cd "$PROJECT_PATH" && /bin/pwd -P)
# Started from the project, as `cd project && mo purge` is.
cd "$project"
rc=0
purge_node_project_running "$project" || rc=$?
echo "SELF_CWD_RC=$rc"
# A worker of this run walking the project and naming it in its arguments.
(cd "$project" && exec /bin/sh -c 'sleep 8; : '"$project"'/dist') &
worker=$!
sleep 0.3
cd /
rc=0
purge_node_project_running "$project" || rc=$?
echo "WORKER_RC=$rc"
kill "$worker" 2> /dev/null || true
wait "$worker" 2> /dev/null || true
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SELF_CWD_RC=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"WORKER_RC=1"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check still sees an outside process with the same cwd" {
    local project="$HOME/www/outside-holder"
    mkdir -p "$project"
    (cd "$project" && exec sleep 30) &
    local holder=$!
    sleep 0.3
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project=$(cd "$PROJECT_PATH" && /bin/pwd -P)
cd "$project"
rc=0
purge_node_project_running "$project" || rc=$?
echo "RC=$rc"
SCRIPT
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check sees a real process in a path holding a backslash" {
    local name project holder
    for name in 'bs\x' '项\目'; do
        project="$HOME/www/$name"
        mkdir -p "$project"
        (cd "$project" && exec sleep 30) &
        holder=$!
        sleep 0.3
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" LC_ALL=C \
            /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$(cd "$PROJECT_PATH" && /bin/pwd -P)" || rc=$?
echo "RC=$rc"
SCRIPT
        kill "$holder" 2> /dev/null || true
        wait "$holder" 2> /dev/null || true
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"RC=0"* ]] || { echo "$name: $output"; return 1; }
    done
}

@test "purge node project process check counts a non-shell ancestor as the project running" {
    local project="$HOME/www/electron-app"
    mkdir -p "$project"
    cat > "$HOME/probe.sh" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$(cd "$PROJECT_PATH" && /bin/pwd -P)" || rc=$?
echo "RC=$rc"
SCRIPT
    # A dev app in the project whose integrated terminal moved away and runs Mole.
    cat > "$HOME/launch.sh" <<'SCRIPT'
cd "$PROJECT_PATH"
exec /usr/bin/perl -e 'system("/bin/bash", "--noprofile", "--norc", "-c", "cd / && exec /bin/bash --noprofile --norc \"$ENV{HOME}/probe.sh\""); exit($? >> 8)'
SCRIPT
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" /bin/bash --noprofile --norc "$HOME/launch.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check matches a command line in the other Unicode form" {
    local nfc nfd
    nfc=$(printf 'caf\xc3\xa9')
    nfd=$(printf 'cafe\xcc\x81')
    local name named
    for name in "$nfd" "$nfc"; do
        [[ "$name" == "$nfd" ]] && named="$nfc" || named="$nfd"
        rm -rf "$HOME/www/form-$name"
        mkdir -p "$HOME/www/form-$name"
        local physical
        physical="$(cd "$HOME/www" && /bin/pwd -P)/form-$named"
        (cd / && exec /bin/sh -c 'sleep 30; : '"$physical"'/server.js') &
        local holder=$!
        sleep 0.3
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$HOME/www/form-$name" LC_ALL=C \
            /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$(cd "$(dirname "$PROJECT_PATH")" && /bin/pwd -P)/$(basename "$PROJECT_PATH")" || rc=$?
echo "RC=$rc"
SCRIPT
        kill "$holder" 2> /dev/null || true
        wait "$holder" 2> /dev/null || true
        rm -rf "$HOME/www/form-$name"
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
    done
}

@test "purge node project process check matches the spellings a command line uses" {
    local root="/private/tmp/mole-argv-$$"
    mkdir -p "$root/app"
    local arg holder
    for arg in "$root/app:/other" "$root/app,/other" "'$root/app'" "$root/APP/server.js" "/tmp/mole-argv-$$/app/server.js"; do
        (cd / && exec /bin/sh -c 'sleep 30; : '"$arg") &
        holder=$!
        sleep 0.3
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$root/app" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$PROJECT_PATH" || rc=$?
echo "RC=$rc"
SCRIPT
        kill "$holder" 2> /dev/null || true
        wait "$holder" 2> /dev/null || true
        [ "$status" -eq 0 ] || { echo "$output"; rm -rf "$root"; return 1; }
        [[ "$output" == *"RC=0"* ]] || { echo "$arg: $output"; rm -rf "$root"; return 1; }
    done
    # A longer sibling name is not this project.
    (cd / && exec /bin/sh -c 'sleep 30; : '"$root/app-old/server.js") &
    holder=$!
    sleep 0.3
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$root/app" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$PROJECT_PATH" || rc=$?
echo "RC=$rc"
SCRIPT
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    rm -rf "$root"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=1"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check treats an unreadable process table as unknown" {
    local project="$HOME/www/table"
    mkdir -p "$project"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project=$(cd "$PROJECT_PATH" && /bin/pwd -P)
for ps_status in 1 124 143; do
    run_with_timeout() {
        shift
        case "$1" in
            /usr/sbin/lsof) printf 'p%s\nfcwd\nn%s\n' "$$" "$project" ;;
            /bin/ps) return "$ps_status" ;;
            *) return 1 ;;
        esac
    }
    rc=0
    purge_node_project_running "$project" || rc=$?
    echo "PS=$ps_status RC=$rc"
done
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PS=1 RC=2"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"PS=124 RC=2"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"PS=143 RC=143"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check ignores a pid that has already exited" {
    local project="$HOME/www/exited"
    mkdir -p "$project"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project=$(cd "$PROJECT_PATH" && /bin/pwd -P)
sleep 0 &
gone=$!
wait "$gone"
/usr/bin/true
real_run_with_timeout=$(declare -f run_with_timeout)
eval "real_${real_run_with_timeout}"
run_with_timeout() {
    if [[ "$2" == /usr/sbin/lsof ]]; then
        printf 'p%s\nfcwd\nn%s\n' "$gone" "$project"
        return 0
    fi
    real_run_with_timeout "$@"
}
rc=0
purge_node_project_running "$project" || rc=$?
echo "RC=$rc"
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=1"* ]] || { echo "$output"; return 1; }
}

@test "mo purge run from inside a project still offers that project's node_modules" {
    local project="$HOME/www/inside"
    mkdir -p "$project/node_modules/pkg" "$HOME/.config/mole" "$HOME/.cache/mole"
    printf '{"name":"inside"}\n' > "$project/package.json"
    printf '{"lockfileVersion":3}\n' > "$project/package-lock.json"
    printf 'x\n' > "$project/node_modules/pkg/index.js"
    printf '{"lockfileVersion":3}\n' > "$project/node_modules/.package-lock.json"
    touch -t 202001010101 "$project/package.json" "$project/package-lock.json" \
        "$project/node_modules/pkg/index.js" "$project/node_modules/pkg"
    touch -t 202001010102 "$project/node_modules/.package-lock.json" "$project/node_modules" "$project"
    printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"
    local from output_from
    for from in / "$project"; do
        output_from=$(cd "$from" && HOME="$HOME" MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" purge --dry-run < /dev/null 2>&1) || true
        [[ "$output_from" == *"inside/node_modules"* ]] || { echo "from $from: $output_from"; return 1; }
    done
    [ -f "$project/node_modules/pkg/index.js" ]
}

@test "purge node project process check reads an idle project as idle under --debug" {
    # The real run_with_timeout, so its debug notice reaches the lsof capture
    # the way it does in `mo purge --debug`; the stubbed case above cannot see it.
    mkdir -p "$HOME/fake-timeout" "$HOME/www/idle-project"
    cat > "$HOME/fake-timeout/timeout" <<'SCRIPT'
#!/bin/bash
shift 3
case "$1" in
    /usr/sbin/lsof) printf 'p123\nfcwd\nn/unrelated\n' ;;
    pgrep) exit 1 ;;
    *) exec "$@" ;;
esac
SCRIPT
    chmod +x "$HOME/fake-timeout/timeout"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MO_DEBUG=1 FAKE_TIMEOUT="$HOME/fake-timeout/timeout" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
MO_TIMEOUT_BIN="$FAKE_TIMEOUT"
rc=0
purge_node_project_running "$HOME/www/idle-project" 2> /dev/null || rc=$?
echo "RC=$rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=1"* ]] || { echo "$output"; return 1; }
}

@test "purge final node owner after activity scan initial-running" {
    assert_purge_final_owner_guard initial-running
}

@test "purge final node owner after activity scan final-running" {
    assert_purge_final_owner_guard final-running
}

@test "purge final node owner after activity scan final-unknown" {
    assert_purge_final_owner_guard final-unknown
}

@test "purge final node owner after activity scan final-signal" {
    assert_purge_final_owner_guard final-signal
}

@test "purge final node owner after activity scan idle" {
    assert_purge_final_owner_guard idle
}

@test "purge_artifact_in_use detects open file descriptors mapped executables cwd and args" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
artifact="$HOME/www/app/target"
# Each mode is a later second, so it reaches lsof instead of the last listing.
unset SECONDS
SECONDS=0
for mode in fd txt cwd args idle error partial signal; do
    SECONDS=$((SECONDS + 1))
    run_with_timeout() {
        shift
        if [[ "$1" == /usr/sbin/lsof ]]; then
            case "$mode" in
                fd) printf 'p123\nf4\nn%s/debug/.cargo-lock\n' "$artifact" ;;
                txt) printf 'p123\nftxt\nn%s/debug/app\n' "$artifact" ;;
                cwd) printf 'p123\nfcwd\nn%s\n' "$artifact" ;;
                error) return 1 ;;
                partial) printf 'p123\nfcwd\nn/unrelated\n'; echo 'lsof: incomplete visibility' >&2 ;;
                signal) return 143 ;;
                *) printf 'p123\nfcwd\nn/unrelated\n' ;;
            esac
        elif [[ "$1" == /bin/ps ]]; then
            printf '123 1 /bin/sleep\n'
        else
            [[ "$1" == pgrep ]] || return 2
            [[ "$mode" == args ]]
        fi
    }
    rc=0
    purge_artifact_in_use "$artifact" || rc=$?
    case "$mode" in
        fd|txt|cwd|args) [[ $rc -eq 0 ]] || exit 1 ;;
        idle) [[ $rc -eq 1 ]] || exit 1 ;;
        error|partial) [[ $rc -eq 2 ]] || exit 1 ;;
        signal) [[ $rc -eq 143 ]] || exit 1 ;;
    esac
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge decomposes SwiftPM scratch roots with package checkouts into compiler output subdirs" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_project_running() { return 1; }
purge_swiftpm_scratch_running() { return 1; }

app="$HOME/www/swift-app"
mkdir -p     "$app/.build/checkouts/swift-crypto/.git"     "$app/.build/repositories/swift-crypto-1234"     "$app/.build/out/Products"     "$app/.build/index-build/arm64-apple-macosx"     "$app/.build/arm64-apple-macosx/debug"     "$app/.build-feature/checkouts/swift-crypto/.git"     "$app/.build-feature/out/Products"     "$app/.build-feature/aarch64-unknown-linux-gnu/debug"     "$HOME/www/plain-swift/.build/arm64-apple-macosx"
touch "$app/Package.swift" "$HOME/www/plain-swift/Package.swift"
mkdir -p "$HOME/www/plain-swift/.build/checkouts" "$HOME/www/plain-swift/.build/repositories"
printf '{"object":{"dependencies":[]},"version":6}\n' > "$HOME/www/plain-swift/.build/workspace-state.json"
printf '{"object":{"dependencies":[]},"version":6}
' > "$app/.build/workspace-state.json"
printf '{"object":{"dependencies":[]},"version":6}
' > "$app/.build-feature/workspace-state.json"
printf '%s
# This file is a cache directory tag created by (Swift Package Manager).
' "$MOLE_CACHEDIR_TAG_SIGNATURE" > "$app/.build/CACHEDIR.TAG"
printf '%s
# This file is a cache directory tag created by (Swift Package Manager).
' "$MOLE_CACHEDIR_TAG_SIGNATURE" > "$app/.build-feature/CACHEDIR.TAG"

for force_find in 0 1; do
    out_file=$(mktemp)
    MO_USE_FIND="$force_find" scan_purge_targets "$HOME/www" "$out_file"
    results=$(cat "$out_file")
    rm -f "$out_file"
    [[ "$results" == *"$app/.build/out"* ]] || exit 1
    [[ "$results" == *"$app/.build/index-build"* ]] || exit 1
    [[ "$results" == *"$app/.build/arm64-apple-macosx"* ]] || exit 1
    [[ "$results" == *"$app/.build-feature/out"* ]] || exit 1
    [[ "$results" == *"$app/.build-feature/aarch64-unknown-linux-gnu"* ]] || exit 1
    printf '%s\n' "$results" | /usr/bin/grep -qx "$HOME/www/plain-swift/.build" || exit 1
    [[ "$results" != *"$app/.build/checkouts"* ]] || exit 1
    [[ "$results" != *"$app/.build/repositories"* ]] || exit 1
    while IFS= read -r line; do
        [[ "$line" != "$app/.build" && "$line" != "$app/.build-feature" ]] || exit 1
    done <<< "$results"
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge offers the Lake package builds its manifest names below the depth limit, once each" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_project_running() { return 1; }
purge_artifact_in_use() { return 1; }

root="$HOME/git-repos"
manifest() {
    printf '{"version": "1.3.0",\n "packagesDir": "%s",\n "packages":\n [{"type": "git", "subDir": null, "name": "mathlib", "meta": {"name": "nested-only"}},\n  {"type": "git", "subDir": null, "name": "batteries"},\n  {"type": "git", "name": "linked"}],\n "name": "Workspace"}\n' "$1"
}
# Lake's layout: the workspace builds into .lake/build and clones each
# dependency into .lake/packages/<name>, a Git checkout that ignores its own
# .lake/build.
lake_workspace() {
    local project="$1" package
    mkdir -p "$project/.lake/build/lib" "$project/.lake/config"
    touch "$project/lakefile.toml" "$project/.lake/build/lib/Workspace.olean"
    manifest .lake/packages > "$project/lake-manifest.json"
    for package in mathlib batteries stray Workspace nested-only; do
        mkdir -p "$project/.lake/packages/$package/.lake/build/lib"
        touch "$project/.lake/packages/$package/lakefile.lean" "$project/.lake/packages/$package/.lake/build/lib/$package.olean"
        git init -q "$project/.lake/packages/$package"
        printf '/.lake\n' > "$project/.lake/packages/$package/.gitignore"
    done
}
deep="$root/github.com/org/deep" # package builds 8 levels below the root
lake_workspace "$deep"
# Inside the root, so only the symlink check keeps it out.
mkdir -p "$root/linked-target" "$deep/.lake/packages/linked/.lake"
ln -s "$root/linked-target" "$deep/.lake/packages/linked/.lake/build"
compact="$root/github.com/org/compact" # compact JSON with no spaces around colons
mkdir -p "$compact/.lake/build/lib" "$compact/.lake/packages/aesop/.lake/build/lib"
touch "$compact/lakefile.lean" "$compact/.lake/build/lib/Compact.olean" "$compact/.lake/packages/aesop/.lake/build/lib/aesop.olean"
printf '{"version":"1.3.0","packagesDir":".lake/packages","packages":[{"type":"git","name":"aesop"}],"name":"Compact"}\n' > "$compact/lake-manifest.json"
shallow="$root/shallow" # package builds 5 levels below, which the walk reaches too
lake_workspace "$shallow"
not_lake="$root/github.com/org/not-lake" # a .lake with no lakefile beside it
mkdir -p "$not_lake/.lake/build" "$not_lake/.lake/packages/mathlib/.lake/build"
manifest .lake/packages > "$not_lake/lake-manifest.json"
custom="$root/github.com/org/custom" # packages kept elsewhere by the manifest
mkdir -p "$custom/.lake/build" "$custom/.lake/packages/mathlib/.lake/build"
touch "$custom/lakefile.lean"
manifest deps > "$custom/lake-manifest.json"

count() { printf '%s\n' "$results" | /usr/bin/grep -cxF -- "$1" || true; }
for force_find in 0 1; do
    out_file=$(mktemp)
    MO_USE_FIND="$force_find" scan_purge_targets "$root" "$out_file"
    results=$(cat "$out_file")
    rm -f "$out_file"
    [[ $(count "$deep/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$deep/.lake/packages/mathlib/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$deep/.lake/packages/batteries/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$deep/.lake/packages/stray/.lake/build") -eq 0 ]] || exit 1
    [[ $(count "$deep/.lake/packages/Workspace/.lake/build") -eq 0 ]] || exit 1
    [[ $(count "$deep/.lake/packages/nested-only/.lake/build") -eq 0 ]] || exit 1
    [[ $(count "$deep/.lake/packages/linked/.lake/build") -eq 0 ]] || exit 1
    [[ "$results" != *"linked"* ]] || exit 1
    [[ $(count "$compact/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$compact/.lake/packages/aesop/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$shallow/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$shallow/.lake/packages/mathlib/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$not_lake/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$not_lake/.lake/packages/mathlib/.lake/build") -eq 0 ]] || exit 1
    [[ $(count "$custom/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$custom/.lake/packages/mathlib/.lake/build") -eq 0 ]] || exit 1
    while IFS= read -r line; do
        case "$line" in
            */.lake | */.lake/packages | */.lake/packages/* | */.lake/config)
                [[ "$line" == */.lake/packages/*/.lake/build ]] || exit 1
                ;;
        esac
    done <<< "$results"
done

# Under a cloud-synced root the walk never checked the deeper folders for
# online-only content, so nothing below its depth limit is listed there.
lake_package_build_dirs "$deep/.lake/build"
[[ ${#_PURGE_LAKE_PACKAGE_BUILDS[@]} -eq 2 ]] || exit 1
# A malformed manifest whose packages field is an object instead of an array is ignored.
dict_pkg="$root/github.com/org/dict-pkg"
mkdir -p "$dict_pkg/.lake/build" "$dict_pkg/.lake/packages/mathlib/.lake/build"
touch "$dict_pkg/lakefile.lean"
printf '{"packagesDir":".lake/packages","packages":{"0":{"name":"mathlib"}}}\n' > "$dict_pkg/lake-manifest.json"
lake_package_build_dirs "$dict_pkg/.lake/build"
[[ ${#_PURGE_LAKE_PACKAGE_BUILDS[@]} -eq 0 ]] || { echo "dict packages: ${_PURGE_LAKE_PACKAGE_BUILDS[*]}"; exit 1; }
# An already-expired scan deadline lists nothing instead of running unbounded probes.
lake_package_build_dirs "$deep/.lake/build" "$SECONDS"
[[ ${#_PURGE_LAKE_PACKAGE_BUILDS[@]} -eq 0 ]] || { echo "expired deadline: ${_PURGE_LAKE_PACKAGE_BUILDS[*]}"; exit 1; }
# A manifest read that times out partway lists nothing, not the names read so far.
run_with_timeout() {
    if [[ "$*" == *"packages.1.name"* ]]; then return 124; fi
    shift
    "$@"
}
lake_package_build_dirs "$deep/.lake/build"
[[ ${#_PURGE_LAKE_PACKAGE_BUILDS[@]} -eq 0 ]] || { echo "partial: ${_PURGE_LAKE_PACKAGE_BUILDS[*]}"; exit 1; }
cloud="$HOME/Library/CloudStorage/Dropbox/lean/deep"
mkdir -p "${cloud%/*}"
cp -R "$deep" "$cloud"
lake_package_build_dirs "$cloud/.lake/build"
[[ ${#_PURGE_LAKE_PACKAGE_BUILDS[@]} -eq 0 ]] || exit 1
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge final sink refuses any artifact with open files and removes it once closed" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
HOME=$(cd "$HOME" && pwd -P)
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

fixture_project="$HOME/projects/app"
fixture_entry="$fixture_project/build"
mkdir -p "$fixture_entry"
printf payload > "$fixture_entry/output.lock"
touch -t 202001010000 "$fixture_entry/output.lock" "$fixture_entry"
PURGE_SEARCH_PATHS=("$HOME/projects")

_MOLE_PURGE_FINAL_ACTIVITY_STATE=old
_mole_snapshot_path_identity "$HOME/projects"
_MOLE_PURGE_FINAL_SCAN_ROOT="$HOME/projects"
_MOLE_PURGE_FINAL_SCAN_ROOT_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL="$_MOLE_PURGE_FINAL_SCAN_ROOT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_mole_snapshot_path_identity "$fixture_entry"
_MOLE_PURGE_FINAL_EXPECTED_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_EXPECTED_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_EXPECTED_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_MOLE_SAFE_REMOVE_FINAL_GUARD=_mole_purge_final_remove_guard

# Hold an open file descriptor inside build/ from an unrelated cwd (/). Started
# through a subshell that exits, so the holder is not one of Mole's descendants.
holder_pid=$(
    ( cd / && exec 9<"$fixture_entry/output.lock" && exec >/dev/null 2>&1 </dev/null && exec sleep 30 ) &
    printf '%s' "$!"
)
trap 'kill "$holder_pid" 2>/dev/null || true' EXIT
sleep 0.2

rc=0
safe_remove "$fixture_entry" true 1 '' "$_MOLE_PURGE_FINAL_EXPECTED_PARENT" "$_MOLE_PURGE_FINAL_EXPECTED_PARENT_ID" "$_MOLE_PURGE_FINAL_EXPECTED_TARGET_ID" || rc=$?
[[ $rc -ne 0 && -d "$fixture_entry" && -f "$fixture_entry/output.lock" ]] || exit 1

kill "$holder_pid" 2>/dev/null || true
while kill -0 "$holder_pid" 2>/dev/null; do sleep 0.1; done
trap - EXIT

rc=0
safe_remove "$fixture_entry" true 1 '' "$_MOLE_PURGE_FINAL_EXPECTED_PARENT" "$_MOLE_PURGE_FINAL_EXPECTED_PARENT_ID" "$_MOLE_PURGE_FINAL_EXPECTED_TARGET_ID" || rc=$?
[[ $rc -eq 0 && ! -e "$fixture_entry" ]] || exit 1
printf 'PASS\n'
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *PASS* ]]
}

@test "purge protects Rust target Python venv Swift .build and project DerivedData while active" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

rust_proj="$HOME/www/rust-app"
mkdir -p "$rust_proj/target/debug"
touch "$rust_proj/Cargo.toml"

py_proj="$HOME/www/py-app"
mkdir -p "$py_proj/.venv/bin"
touch "$py_proj/.venv/pyvenv.cfg"

swift_proj="$HOME/www/swift-app"
mkdir -p "$swift_proj/.build/debug"
touch "$swift_proj/Package.swift"

xcode_proj="$HOME/www/xcode-app"
mkdir -p "$xcode_proj/DerivedData/Build"
touch "$xcode_proj/DerivedData/info.plist"

for target in "$rust_proj/target" "$py_proj/.venv" "$swift_proj/.build" "$xcode_proj/DerivedData"; do
    purge_node_project_running() { return 1; }
    purge_artifact_in_use() { return 1; }
    if is_protected_purge_artifact "$target"; then exit 1; fi

    purge_node_project_running() { return 0; }
    is_protected_purge_artifact "$target" || exit 1

    purge_node_project_running() { return 1; }
    purge_artifact_in_use() { return 0; }
    is_protected_purge_artifact "$target" || exit 1

    purge_artifact_in_use() { return 2; }
    is_protected_purge_artifact "$target" || exit 1
    [[ "$PURGE_PROTECTION_UNVERIFIED" == true ]] || exit 1

    purge_artifact_in_use() { return 143; }
    rc=0
    is_protected_purge_artifact "$target" || rc=$?
    [[ $rc -eq 143 ]] || exit 1
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge protects SwiftPM compiler output subdirs while project or scratch-path processes run" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

project="$HOME/www/swift-app"
mkdir -p "$project/.build-win-commands/checkouts/dep/.git" "$project/.build-win-commands/out/Products"
touch "$project/Package.swift"
printf '%s\n# This file is a cache directory tag created by (Swift Package Manager).\n' "$MOLE_CACHEDIR_TAG_SIGNATURE" > "$project/.build-win-commands/CACHEDIR.TAG"
printf '{"object":{"dependencies":[]},"version":6}
' > "$project/.build-win-commands/workspace-state.json"
target="$project/.build-win-commands/out"

purge_node_project_running() { return 1; }
purge_swiftpm_scratch_running() { return 1; }
if is_protected_purge_artifact "$target"; then exit 1; fi

purge_node_project_running() { return 0; }
is_protected_purge_artifact "$target" || exit 1

purge_node_project_running() { return 1; }
purge_swiftpm_scratch_running() { return 0; }
is_protected_purge_artifact "$target" || exit 1

purge_swiftpm_scratch_running() { return 2; }
is_protected_purge_artifact "$target" || exit 1
[[ "$PURGE_PROTECTION_UNVERIFIED" == true ]] || exit 1

purge_swiftpm_scratch_running() { return 143; }
rc=0
is_protected_purge_artifact "$target" || rc=$?
[[ $rc -eq 143 ]]
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge never decomposes a non-SwiftPM target holding a workspace-state.json" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_project_running() { return 1; }
root="$HOME/www"
for target in vendor dist build target; do
    project="$root/app-$target"
    mkdir -p "$project/$target/out" "$project/$target/checkouts/dep"
    printf 'note\n' > "$project/$target/out/notes.md"
    printf '{}\n' > "$project/$target/workspace-state.json"
    touch "$project/package.json"
    is_swiftpm_packaged_scratch_dir "$project/$target" && exit 1
    is_swiftpm_build_output_artifact "$project/$target/out" && exit 1
done
# A tag without SwiftPM's name, on a name no purge target uses.
mkdir -p "$root/app/.build-other/checkouts/dep"
printf '%s\n' "$MOLE_CACHEDIR_TAG_SIGNATURE" > "$root/app/.build-other/CACHEDIR.TAG"
is_swiftpm_packaged_scratch_dir "$root/app/.build-other" && exit 1
out_file=$(mktemp)
scan_purge_targets "$root" "$out_file"
results=$(cat "$out_file")
rm -f "$out_file"
[[ "$results" != */out* ]] || { echo "$results"; exit 1; }
echo PASS
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *PASS* ]]
}

@test "purge keeps a dependency-free SwiftPM root as one candidate" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
scratch="$HOME/www/plain/.build"
mkdir -p "$scratch/checkouts" "$scratch/repositories" "$scratch/wasm32-unknown-wasi"
printf '{}\n' > "$scratch/workspace-state.json"
is_swiftpm_packaged_scratch_dir "$scratch" && exit 1
[[ "$(emit_purge_candidate_or_swiftpm_outputs "$scratch" "$HOME/www")" == "$scratch" ]]
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge decomposes an index-build holding its own checkouts" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project="$HOME/www/lsp"
scratch="$project/.build"
mkdir -p "$scratch/checkouts/dep/.git" "$scratch/out" \
    "$scratch/index-build/checkouts/dep/.git" "$scratch/index-build/arm64-apple-macosx"
touch "$project/Package.swift"
results=$(emit_purge_candidate_or_swiftpm_outputs "$scratch" "$HOME/www")
printf '%s\n' "$results" | /usr/bin/grep -qx "$scratch/out"
printf '%s\n' "$results" | /usr/bin/grep -qx "$scratch/index-build/arm64-apple-macosx"
printf '%s\n' "$results" | /usr/bin/grep -qx "$scratch/index-build" && exit 1
# The process probe still names the project, not the scratch root.
purge_node_project_running() { [[ "$1" == "$(cd "$project" && /bin/pwd -P)" ]] && return 0; return 1; }
is_protected_purge_artifact "$scratch/index-build/arm64-apple-macosx"
echo PASS
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *PASS* ]]
}

@test "a whitelisted SwiftPM scratch root keeps its decomposed outputs" {
    local project="$HOME/www/kept"
    mkdir -p "$project/.build/checkouts/dep/.git" "$project/.build/out/Products" "$HOME/.config/mole" "$HOME/.cache/mole"
    touch "$project/Package.swift"
    printf '{}\n' > "$project/.build/workspace-state.json"
    head -c 4096 /dev/zero > "$project/.build/out/Products/app"
    touch -t 202001010000 "$project/.build/out/Products/app" "$project/.build/out/Products" "$project/.build/out" "$project/Package.swift"
    printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATTERN="$HOME/www/*/.build" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_project_running() { return 1; }
WHITELIST_PATTERNS=()
echo "--- without entry"
MOLE_DRY_RUN=1 clean_project_artifacts < /dev/null || true
WHITELIST_PATTERNS=("$PATTERN")
echo "--- with entry"
is_path_whitelisted "$HOME/www/kept/.build"
is_path_whitelisted "$HOME/www/kept/.build/out" && exit 1
MOLE_DRY_RUN=1 clean_project_artifacts < /dev/null || true
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local without="${output%%--- with entry*}"
    local with="${output##*--- with entry}"
    [[ "$without" == *".build/out"* ]] || { echo "$output"; return 1; }
    [[ "$with" != *".build/out"* ]] || { echo "$output"; return 1; }
    [ -f "$project/.build/out/Products/app" ]
}

@test "purge_artifact_in_use sees real holders above fd 999 and on non-ASCII paths" {
    local artifact="$HOME/www/项目 é/target"
    mkdir -p "$artifact/debug"
    printf 'lock\n' > "$artifact/debug/.lock"
    # Outside the process tree the probe runs in, cwd /, no path in its arguments.
    (
        cd /
        ulimit -n 2048
        exec 1500< "$artifact/debug/.lock"
        exec sleep 30
    ) &
    local holder=$!
    sleep 0.3
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ARTIFACT="$artifact" LC_ALL=C \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_artifact_in_use "$(cd "$ARTIFACT" && /bin/pwd -P)" || rc=$?
echo "HELD=$rc"
SCRIPT
    local held_status="$status" held_output="$output"
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [ "$held_status" -eq 0 ] || { echo "$held_output"; return 1; }
    [[ "$held_output" == *"HELD=0"* ]] || { echo "$held_output"; return 1; }

    # The positive control: with the holder gone the same path reads as idle,
    # so a parse failure cannot pass for detection.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ARTIFACT="$artifact" LC_ALL=C \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_artifact_in_use "$(cd "$ARTIFACT" && /bin/pwd -P)" || rc=$?
echo "IDLE=$rc"
SCRIPT
    [[ "$output" == *"IDLE=1"* ]] || { echo "$output"; return 1; }
}

@test "purge_artifact_in_use ignores Mole's own shell and a holder that has exited" {
    local artifact="$HOME/www/own/dist"
    mkdir -p "$artifact"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ARTIFACT="$artifact" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
artifact=$(cd "$ARTIFACT" && /bin/pwd -P)
cd "$artifact"
rc=0
purge_artifact_in_use "$artifact" || rc=$?
echo "OWN_CWD_RC=$rc"
cd /
sleep 0 &
gone=$!
wait "$gone"
_PURGE_OPEN_SNAPSHOT=$(printf 'p%s\nfcwd\nn%s\n' "$gone" "$artifact")
rc=0
purge_artifact_in_use "$artifact" || rc=$?
echo "EXITED_RC=$rc"
_PURGE_OPEN_SNAPSHOT=""
(cd "$artifact" && exec sleep 8) &
holder=$!
sleep 0.3
rc=0
purge_artifact_in_use "$artifact" || rc=$?
echo "CHILD_RC=$rc"
kill "$holder" 2> /dev/null || true
wait "$holder" 2> /dev/null || true
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"OWN_CWD_RC=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"EXITED_RC=1"* ]] || { echo "$output"; return 1; }
    # What Mole itself started is Mole's, the same rule as the project probe.
    [[ "$output" == *"CHILD_RC=1"* ]] || { echo "$output"; return 1; }
}

@test "purge in-use checks of twenty folders share one lsof listing within a second" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
count_file="$HOME/lsof-count"
: > "$count_file"
held=""
for i in $(seq -w 1 20); do
    mkdir -p "$HOME/www/p$i/target/debug"
    touch "$HOME/www/p$i/Cargo.toml"
done
held=$(cd "$HOME/www/p07/target" && /bin/pwd -P)
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof)
            echo x >> "$count_file"
            if [[ " $* " == *" -d cwd "* ]]; then
                printf 'p4242\nfcwd\nn/unrelated\n'
            else
                printf 'p4242\nfcwd\nn/unrelated\nf5\nn%s/debug/app.o\n' "$held"
            fi
            ;;
        /bin/ps) printf '4242 1 /bin/sleep\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
# Unset, SECONDS is a plain variable: every check below happens in one second.
unset SECONDS
SECONDS=100
for i in $(seq -w 1 20); do
    # The delete loop and the final remove guard each ask once per folder.
    for pass in loop guard; do
        rc=0
        is_protected_purge_artifact "$HOME/www/p$i/target" || rc=$?
        if [[ "$i" == 07 ]]; then
            [[ $rc -eq 0 && "$PURGE_PROTECTION_REASON" == in_use ]] || { echo "HELD_NOT_REFUSED=$rc"; exit 1; }
        else
            [[ $rc -eq 1 ]] || { echo "IDLE_REFUSED=p$i:$rc:$PURGE_PROTECTION_UNVERIFIED"; exit 1; }
        fi
    done
done
echo "SAME_SECOND=$(wc -l < "$count_file" | tr -d ' ')"
SECONDS=101
rc=0
is_protected_purge_artifact "$HOME/www/p01/target" || rc=$?
echo "NEXT_SECOND=$(wc -l < "$count_file" | tr -d ' ')"
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SAME_SECOND=1"* ]] || { echo "$output"; return 1; }
    # A listing never answers past the second it finished in.
    [[ "$output" == *"NEXT_SECOND=2"* ]] || { echo "$output"; return 1; }
}

@test "purge in-use check refuses when lsof fails and never reuses a failed or partial listing" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
count_file="$HOME/lsof-count"
: > "$count_file"
mode=fail
for i in 1 2 3; do
    mkdir -p "$HOME/www/f$i/target/debug"
    touch "$HOME/www/f$i/Cargo.toml"
done
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof)
            echo x >> "$count_file"
            case "$mode" in
                fail) return 1 ;;
                partial) printf 'p4242\nfcwd\nn/unrelated\n'; echo 'lsof: WARNING: can not stat' >&2 ;;
                split) printf 'p4242\nfcwd\nn/unrel\nlsof: WARNING: can not stat\nated\n' ;;
                *) printf 'p4242\nfcwd\nn/unrelated\n' ;;
            esac
            ;;
        /bin/ps) printf '4242 1 /bin/sleep\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
unset SECONDS
SECONDS=100
for mode in fail partial split; do
    : > "$count_file"
    for i in 1 2 3; do
        rc=0
        is_protected_purge_artifact "$HOME/www/f$i/target" || rc=$?
        [[ $rc -eq 0 && "$PURGE_PROTECTION_UNVERIFIED" == true ]] || { echo "NOT_REFUSED=$mode:f$i:$rc"; exit 1; }
    done
    echo "$mode=$(wc -l < "$count_file" | tr -d ' ')"
done
mode=ok
: > "$count_file"
rc=0
is_protected_purge_artifact "$HOME/www/f1/target" || rc=$?
echo "OK_RC=$rc OK=$(wc -l < "$count_file" | tr -d ' ')"
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # Each refusal asked lsof itself: nothing failed or partial was kept.
    [[ "$output" == *"fail=3"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"partial=3"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"split=3"* ]] || { echo "$output"; return 1; }
    # Within the same second a good listing is asked for afresh and clears.
    [[ "$output" == *"OK_RC=1 OK=1"* ]] || { echo "$output"; return 1; }
}

@test "a selected build folder refused because its project runs says so" {
    local project="$HOME/www/rusty"
    mkdir -p "$project/target/debug" "$HOME/.config/mole" "$HOME/.cache/mole"
    touch "$project/Cargo.toml"
    head -c 4096 /dev/zero > "$project/target/debug/app"
    touch -t 202001010000 "$project/target/debug/app" "$project/target/debug" "$project/target" "$project/Cargo.toml"
    printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"
    (cd "$project" && exec sleep 30) &
    local holder=$!
    sleep 0.3
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
filter_protected_artifacts() { cat; }
eval "real_$(declare -f is_protected_purge_artifact)"
protection_calls=0
is_protected_purge_artifact() {
    # Other tests leave candidates in this HOME; only this path passes once.
    [[ "$1" == */www/rusty/target ]] && protection_calls=$((protection_calls + 1))
    if [[ $protection_calls -eq 1 && "$1" == */www/rusty/target ]]; then
        PURGE_PROTECTION_UNVERIFIED=false
        PURGE_PROTECTION_REASON=""
        return 1
    fi
    real_is_protected_purge_artifact "$@"
}
MOLE_DRY_RUN=1 MOLE_PURGE_YES=1 clean_project_artifacts < /dev/null || true
SCRIPT
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [[ "$output" == *"Skipped ~/www/rusty/target (in use"* ]] || { echo "$output"; return 1; }
    [ -f "$project/target/debug/app" ]
}

@test "purge dry run and real run refuse an in-use artifact the same way" {
    local project="$HOME/www/busy"
    mkdir -p "$project/dist" "$HOME/.config/mole" "$HOME/.cache/mole"
    touch "$project/package.json"
    head -c 4096 /dev/zero > "$project/dist/bundle.js"
    touch -t 202001010000 "$project/dist/bundle.js" "$project/dist" "$project/package.json"
    printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"
    (
        cd /
        exec 9< "$project/dist/bundle.js"
        exec sleep 30
    ) &
    local holder=$!
    sleep 0.3
    # Discovery passes it once, so the recheck itself runs on a selected item.
    local mode dry real
    for mode in 1 0; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY="$mode" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
filter_protected_artifacts() { cat; }
eval "real_$(declare -f is_protected_purge_artifact)"
protection_calls=0
is_protected_purge_artifact() {
    # Other tests leave candidates in this HOME; only this path passes once.
    [[ "$1" == */www/busy/dist ]] && protection_calls=$((protection_calls + 1))
    if [[ $protection_calls -eq 1 && "$1" == */www/busy/dist ]]; then
        PURGE_PROTECTION_UNVERIFIED=false
        PURGE_PROTECTION_REASON=""
        return 1
    fi
    real_is_protected_purge_artifact "$@"
}
MOLE_DRY_RUN="$DRY" MOLE_PURGE_YES=1 clean_project_artifacts < /dev/null || true
SCRIPT
        if [[ "$mode" == 1 ]]; then dry="$output"; else real="$output"; fi
    done
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [ -f "$project/dist/bundle.js" ] || { echo "$real"; return 1; }
    [[ "$dry" != *"[DRY RUN] ~/www/busy/dist"* ]] || { echo "$dry"; return 1; }
    [[ "$dry" == *"in use"* ]] || { echo "$dry"; return 1; }
    [[ "$real" == *"in use"* ]] || { echo "$real"; return 1; }
}

@test "purge discovery reads one lsof snapshot per filter pass" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
count_file=$(mktemp)
items=""
for i in 1 2 3 4 5 6; do
    mkdir -p "$HOME/www/p$i/target"
    touch "$HOME/www/p$i/Cargo.toml"
    items+="$HOME/www/p$i/target"$'\n'
done
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof) echo lsof >> "$count_file"; printf 'p123\nfcwd\nn/unrelated\nf3\nn/elsewhere\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
results=$(printf '%s' "$items" | filter_protected_artifacts)
lsof_calls=$(wc -l < "$count_file" | tr -d ' ')
rm -f "$count_file"
echo "CALLS=$lsof_calls"
[[ "$lsof_calls" -eq 1 ]] || exit 1
[[ "$results" == *p6/target* ]]
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge_artifact_launch_agent_protected protects direct Program and ProgramArguments references" {
    local la_dir="$HOME/Library/LaunchAgents"
    local worker="$HOME/www/la-worker"
    local idle="$HOME/www/la-idle"
    mkdir -p "$la_dir" "$worker/.venv/bin" "$idle/.venv/bin"
    touch "$worker/pyproject.toml" "$worker/.venv/pyvenv.cfg" "$idle/pyproject.toml" "$idle/.venv/pyvenv.cfg"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.worker.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.worker</string>
    <key>ProgramArguments</key>
    <array>
        <string>$worker/.venv/bin/python</string>
        <string>-m</string>
        <string>worker</string>
    </array>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" WORKER="$worker" IDLE="$idle" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof) printf 'p123\nfcwd\nn/unrelated\nf3\nn/elsewhere\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
worker_rc=0
is_protected_purge_artifact "$WORKER/.venv" || worker_rc=$?
echo "WORKER_RC=$worker_rc REASON=${PURGE_PROTECTION_REASON:-}"
idle_rc=0
is_protected_purge_artifact "$IDLE/.venv" || idle_rc=$?
echo "IDLE_RC=$idle_rc REASON=${PURGE_PROTECTION_REASON:-}"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"WORKER_RC=0 REASON=launch_agent"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"IDLE_RC=1 REASON="* ]] || { echo "$output"; return 1; }
}

@test "purge_artifact_launch_agent_protected protects EnvironmentVariables PATH and VIRTUAL_ENV references" {
    local la_dir="$HOME/Library/LaunchAgents"
    local node_proj="$HOME/www/la-env-node"
    local py_proj="$HOME/www/la-env-py"
    local sib_proj="$HOME/www/la-env-sibling"
    mkdir -p "$la_dir" "$node_proj/node_modules/.bin" "$py_proj/.venv/bin" "$sib_proj/node_modules"
    touch "$node_proj/package.json" "$py_proj/pyproject.toml" "$py_proj/.venv/pyvenv.cfg" "$sib_proj/package.json"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.env.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.env</string>
    <key>Program</key>
    <string>/usr/bin/true</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>$node_proj/node_modules/.bin:/opt/homebrew/bin:/usr/bin:/bin</string>
        <key>VIRTUAL_ENV</key>
        <string>$py_proj/.venv</string>
    </dict>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" NODE_PROJ="$node_proj" PY_PROJ="$py_proj" SIB_PROJ="$sib_proj" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof) printf 'p123\nfcwd\nn/unrelated\nf3\nn/elsewhere\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
node_rc=0
purge_artifact_launch_agent_protected "$NODE_PROJ/node_modules" || node_rc=$?
py_rc=0
purge_artifact_launch_agent_protected "$PY_PROJ/.venv" || py_rc=$?
sib_rc=0
purge_artifact_launch_agent_protected "$SIB_PROJ/node_modules" || sib_rc=$?
echo "NODE=$node_rc PY=$py_rc SIB=$sib_rc"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"NODE=0 PY=0 SIB=1"* ]] || { echo "$output"; return 1; }
}

@test "purge_artifact_launch_agent_protected protects project runtime artifacts via WorkingDirectory without protecting sibling worktrees" {
    local la_dir="$HOME/Library/LaunchAgents"
    local main_proj="$HOME/www/mcp-server"
    local sibling_wt="$HOME/www/mcp-server.old-worktree"
    mkdir -p "$la_dir" "$main_proj/node_modules" "$main_proj/runner" "$sibling_wt/node_modules"
    touch "$main_proj/package.json" "$main_proj/runner/start.sh" "$sibling_wt/package.json"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.mcp.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.mcp</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$main_proj/runner/start.sh</string>
    </array>
    <key>WorkingDirectory</key>
    <string>$main_proj</string>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MAIN_PROJ="$main_proj" SIBLING_WT="$sibling_wt" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
main_rc=0
purge_artifact_launch_agent_protected "$MAIN_PROJ/node_modules" || main_rc=$?
sib_rc=0
purge_artifact_launch_agent_protected "$SIBLING_WT/node_modules" || sib_rc=$?
echo "MAIN=$main_rc SIBLING=$sib_rc"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"MAIN=0 SIBLING=1"* ]] || { echo "$output"; return 1; }
}

@test "purge_artifact_launch_agent_protected ignores container WorkingDirectory and non-runtime caches" {
    local la_dir="$HOME/Library/LaunchAgents"
    local proj="$HOME/www/container-child"
    mkdir -p "$la_dir" "$proj/node_modules" "$proj/.pytest_cache"
    touch "$proj/package.json" "$proj/pyproject.toml"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.container.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.container</string>
    <key>Program</key>
    <string>/bin/sleep</string>
    <key>WorkingDirectory</key>
    <string>$HOME/www</string>
</dict>
</plist>
EOF
    cat > "$la_dir/com.example.project.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.project</string>
    <key>Program</key>
    <string>/bin/sleep</string>
    <key>WorkingDirectory</key>
    <string>$proj</string>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJ="$proj" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
pytest_rc=0
purge_artifact_launch_agent_protected "$PROJ/.pytest_cache" || pytest_rc=$?
rm -f "$HOME/Library/LaunchAgents/com.example.project.plist"
_PURGE_LAUNCH_AGENT_SNAPSHOT_STATE=""
container_rc=0
purge_artifact_launch_agent_protected "$PROJ/node_modules" || container_rc=$?
echo "PYTEST=$pytest_rc CONTAINER=$container_rc"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PYTEST=1 CONTAINER=1"* ]] || { echo "$output"; return 1; }
}

@test "purge_artifact_launch_agent_protected parses binary plists and ignores corrupt plists" {
    local la_dir="$HOME/Library/LaunchAgents"
    local proj="$HOME/www/bin-plist-proj"
    mkdir -p "$la_dir" "$proj/dist"
    touch "$proj/package.json"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.corrupt.plist" <<'EOF'
not valid plist xml or binary
EOF
    cat > "$la_dir/com.example.binary.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.binary</string>
    <key>ProgramArguments</key>
    <array>
        <string>$proj/dist/server</string>
    </array>
</dict>
</plist>
EOF
    /usr/bin/plutil -convert binary1 "$la_dir/com.example.binary.plist"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJ="$proj" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_artifact_launch_agent_protected "$PROJ/dist" || rc=$?
echo "BINARY_RC=$rc"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"BINARY_RC=0"* ]] || { echo "$output"; return 1; }
}

@test "purge discovery scans LaunchAgent plists once per filter pass" {
    local la_dir="$HOME/Library/LaunchAgents"
    mkdir -p "$la_dir"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.one.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.one</string>
    <key>Program</key>
    <string>$HOME/www/p2/target/release/app</string>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
count_file=$(mktemp)
items=""
for i in 1 2 3 4 5 6; do
    mkdir -p "$HOME/www/p$i/target"
    touch "$HOME/www/p$i/Cargo.toml"
    items+="$HOME/www/p$i/target"$'\n'
done
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof) printf 'p123\nfcwd\nn/unrelated\nf3\nn/elsewhere\n' ;;
        /usr/bin/plutil) echo plutil >> "$count_file"; /usr/bin/plutil "${@:2}" ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
results=$(printf '%s' "$items" | filter_protected_artifacts)
plutil_calls=$(wc -l < "$count_file" | tr -d ' ')
rm -f "$count_file"
echo "PLUTIL_CALLS=$plutil_calls"
[[ "$plutil_calls" -eq 1 ]] || exit 1
[[ "$results" == *p1/target* ]] || exit 1
[[ "$results" != *p2/target* ]]
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PLUTIL_CALLS=1"* ]] || { echo "$output"; return 1; }
}

@test "purge removal checks reread LaunchAgent plists only after the folder changes" {
    local la_dir="$HOME/Library/LaunchAgents"
    mkdir -p "$la_dir"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.one.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.one</string>
    <key>Program</key>
    <string>$HOME/www/p1/target/release/app</string>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
count_file=$(mktemp)
for i in 1 2 3 4 5 6; do
    mkdir -p "$HOME/www/p$i/target"
    touch "$HOME/www/p$i/Cargo.toml"
done
run_with_timeout() {
    shift
    case "$1" in
        /usr/bin/plutil) echo plutil >> "$count_file"; /usr/bin/plutil "${@:2}" ;;
        *) "$@" ;;
    esac
}
calls() { wc -l < "$count_file" | tr -d ' '; }
# The review, the delete loop and the final guard each ask once per folder,
# seconds apart; an unchanged folder is read once.
for i in 2 3 4 5 6; do
    rc=0
    purge_artifact_launch_agent_protected "$HOME/www/p$i/target" || rc=$?
    [[ $rc -eq 1 ]] || { echo "p$i rc=$rc"; exit 1; }
    SECONDS=$((SECONDS + 3))
done
echo "UNCHANGED_CALLS=$(calls)"
[[ $(calls) -eq 1 ]] || exit 1
# A plist written between two checks is read at the next one.
sed "s#/www/p1/#/www/p6/#; s#com.example.one#com.example.two#" \
    "$HOME/Library/LaunchAgents/com.example.one.plist" > "$HOME/Library/LaunchAgents/com.example.two.plist"
rc=0
purge_artifact_launch_agent_protected "$HOME/www/p6/target" || rc=$?
[[ $rc -eq 0 ]] || { echo "new reference rc=$rc"; exit 1; }
[[ $(calls) -eq 3 ]] || { echo "after change calls=$(calls)"; exit 1; }
# A plist linked in from elsewhere (a dotfiles checkout) is followed, so an edit
# to its target is seen too.
mkdir -p "$HOME/dotfiles"
sed "s#/www/p1/#/www/p5/#; s#com.example.one#com.example.three#" \
    "$HOME/Library/LaunchAgents/com.example.one.plist" > "$HOME/dotfiles/three.plist"
/usr/bin/sed -i '' "s#/www/p5/#/www/p4/#" "$HOME/dotfiles/three.plist"
ln -s "$HOME/dotfiles/three.plist" "$HOME/Library/LaunchAgents/com.example.three.plist"
rc=0
purge_artifact_launch_agent_protected "$HOME/www/p4/target" || rc=$?
[[ $rc -eq 0 ]] || { echo "linked rc=$rc"; exit 1; }
SECONDS=$((SECONDS + 3))
/usr/bin/sed -i '' "s#/www/p4/#/www/p5/#" "$HOME/dotfiles/three.plist"
rc=0
purge_artifact_launch_agent_protected "$HOME/www/p5/target" || rc=$?
[[ $rc -eq 0 ]] || { echo "edited link target rc=$rc"; exit 1; }
# A stalled stat on a symlinked LaunchAgent fails closed (status 2) instead of
# hanging or reusing the previous snapshot.
run_with_timeout() {
    shift
    case "$1" in
        "$STAT_BSD") return 124 ;;
        *) "$@" ;;
    esac
}
rc=0
purge_artifact_launch_agent_protected "$HOME/www/p2/target" || rc=$?
[[ $rc -eq 2 ]] || { echo "stalled stat rc=$rc"; exit 1; }
rm -f "$count_file"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"UNCHANGED_CALLS=1"* ]] || { echo "$output"; return 1; }
}

@test "purge fails closed when LaunchAgents directory is unreadable" {
    local la_dir="$HOME/Library/LaunchAgents"
    local proj="$HOME/www/unreadable-la"
    mkdir -p "$la_dir" "$proj/target"
    touch "$proj/Cargo.toml"
    chmod 000 "$la_dir"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJ="$proj" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof) printf 'p123\nfcwd\nn/unrelated\nf3\nn/elsewhere\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
rc=0
is_protected_purge_artifact "$PROJ/target" || rc=$?
echo "RC=$rc UNVERIFIED=$PURGE_PROTECTION_UNVERIFIED"
SCRIPT
    chmod 755 "$la_dir"
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0 UNVERIFIED=true"* ]] || { echo "$output"; return 1; }
}

@test "a selected build folder refused because a LaunchAgent references it says so" {
    local la_dir="$HOME/Library/LaunchAgents"
    local project="$HOME/www/la-selected"
    mkdir -p "$la_dir" "$project/dist" "$HOME/.config/mole" "$HOME/.cache/mole"
    touch "$project/package.json"
    head -c 4096 /dev/zero > "$project/dist/server.js"
    touch -t 202001010000 "$project/dist/server.js" "$project/dist" "$project/package.json"
    printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.selected.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.selected</string>
    <key>ProgramArguments</key>
    <array>
        <string>/opt/homebrew/bin/node</string>
        <string>$project/dist/server.js</string>
    </array>
</dict>
</plist>
EOF
    local mode dry real
    for mode in 1 0; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY="$mode" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
filter_protected_artifacts() { cat; }
eval "real_$(declare -f is_protected_purge_artifact)"
protection_calls=0
is_protected_purge_artifact() {
    [[ "$1" == */www/la-selected/dist ]] && protection_calls=$((protection_calls + 1))
    if [[ $protection_calls -eq 1 && "$1" == */www/la-selected/dist ]]; then
        PURGE_PROTECTION_UNVERIFIED=false
        PURGE_PROTECTION_REASON=""
        return 1
    fi
    real_is_protected_purge_artifact "$@"
}
MOLE_DRY_RUN="$DRY" MOLE_PURGE_YES=1 clean_project_artifacts < /dev/null || true
SCRIPT
        if [[ "$mode" == 1 ]]; then dry="$output"; else real="$output"; fi
    done
    rm -f "$la_dir"/*.plist
    [ -f "$project/dist/server.js" ] || { echo "$real"; return 1; }
    [[ "$dry" != *"[DRY RUN] ~/www/la-selected/dist"* ]] || { echo "$dry"; return 1; }
    [[ "$dry" == *"referenced by a LaunchAgent"* ]] || { echo "$dry"; return 1; }
    [[ "$real" == *"referenced by a LaunchAgent"* ]] || { echo "$real"; return 1; }
}

@test "a LaunchAgent refusal names its reason at the review recheck and at the final removal check" {
    # The final check printed "final removal check failed" for an artifact a
    # LaunchAgent started to reference between review and removal.
    local count
    count=$(grep -c 'referenced by a LaunchAgent; unload or update the plist, then run mo purge again' "$PROJECT_ROOT/lib/clean/project.sh")
    [ "$count" -eq 2 ] || { echo "sites: $count"; return 1; }
    run grep -B2 'final removal check failed; re-run mo purge to review it again' "$PROJECT_ROOT/lib/clean/project.sh"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"referenced by a LaunchAgent"* ]] || { echo "$output"; return 1; }
}

@test "purge lsof snapshot discards stderr and invalidates previous evidence" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mode=clean
run_with_timeout() {
    printf 'p123\nf3\nn/current\n'
    if [[ "$mode" == warning ]]; then
        printf '%s\n' 'lsof: WARNING: incomplete listing' >&2
    fi
}
_PURGE_SINK_LISTING='n/old-cache'
_PURGE_SINK_LISTING_SECOND="$SECONDS"
_purge_take_lsof_snapshots
[[ "$_PURGE_OPEN_SNAPSHOT" == $'p123\nf3\nn/current' ]] || exit 1
[[ "$_PURGE_SINK_LISTING" == 'n/old-cache' ]] || exit 1
mode=warning
_purge_take_lsof_snapshots
[[ -z "$_PURGE_OPEN_SNAPSHOT" ]] || exit 1
_PURGE_SINK_LISTING_SECOND=-1
rc=0
_purge_open_listing || rc=$?
[[ "$rc" -eq 2 && -z "$_PURGE_OPEN_LISTING" ]] || exit 1
[[ -z "$_PURGE_SINK_LISTING" && -z "$_PURGE_SINK_LISTING_SECOND" ]] || exit 1
SCRIPT
    [ "$status" -eq 0 ]
}

@test "LaunchAgent fingerprint tracks chmod changes and tolerates dangling plist symlinks" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
la="$HOME/Library/LaunchAgents"
mkdir -p "$la"
printf '<plist/>' > "$la/com.example.test.plist"
chmod 600 "$la/com.example.test.plist"
fp1=$(_purge_launch_agent_fingerprint)
chmod 644 "$la/com.example.test.plist"
fp2=$(_purge_launch_agent_fingerprint)
[[ -n "$fp1" && -n "$fp2" && "$fp1" != "$fp2" ]] || exit 1

ln -s "$HOME/nonexistent.plist" "$la/com.example.dangling.plist"
fp3=$(_purge_launch_agent_fingerprint)
[[ -n "$fp3" && "$fp3" != "$fp2" ]] || exit 2
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "lake_package_build_dirs rejects manifest names with control characters" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
proj="$HOME/lean-proj"
mkdir -p "$proj/packages/evil"
printf '{"packages":[{"name":"evil\\n../escape","dir":"packages/evil"}]}' > "$proj/lake-manifest.json"
out=$(lake_package_build_dirs "$proj")
[[ -z "$out" ]] || { echo "unexpected: $out"; exit 1; }
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "is_project_container skips home-root cloud sync folders and links into them" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
for name in Dropbox "Dropbox (Personal)" "OneDrive" "Google Drive" "My Drive" "Box Sync" MEGA MEGAsync "Nutstore Files" "坚果云" Nextcloud pCloudDrive; do
    mkdir -p "$HOME/$name/proj"
    printf '{}' > "$HOME/$name/proj/package.json"
    ! is_project_container "$HOME/$name" || { echo "sync folder admitted: $name"; exit 1; }
done
ln -s "$HOME/Dropbox/proj" "$HOME/work-link"
! is_project_container "$HOME/work-link" || { echo "symlink into Dropbox admitted"; exit 1; }
mkdir -p "$HOME/code/proj"
printf '{}' > "$HOME/code/proj/package.json"
is_project_container "$HOME/code" || { echo "normal code folder rejected"; exit 1; }
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "_purge_take_launch_agent_snapshots fails closed on unreadable plist or EACCES link, skips dangling links" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
la=$(mktemp -d "$HOME/la-unreadable.XXXXXX")
_MOLE_PURGE_LAUNCH_AGENTS_DIR="$la"

# Dangling symlink and symlink loop are skipped (launchd cannot load them).
ln -s "$HOME/missing.plist" "$la/com.example.dangling.plist"
ln -s "$la/com.example.loop-b.plist" "$la/com.example.loop-a.plist"
ln -s "$la/com.example.loop-a.plist" "$la/com.example.loop-b.plist"
_purge_take_launch_agent_snapshots
[[ "$_PURGE_LAUNCH_AGENT_SNAPSHOT_STATE" == "ok" ]] || { echo "dangling/loop failed closed"; exit 1; }

# Unreadable regular plist (0000) must fail closed.
printf '<plist/>' > "$la/com.example.secret.plist"
chmod 000 "$la/com.example.secret.plist"
_purge_take_launch_agent_snapshots
state_unreadable="$_PURGE_LAUNCH_AGENT_SNAPSHOT_STATE"
chmod 644 "$la/com.example.secret.plist"
rm -f "$la/com.example.secret.plist"
[[ "$state_unreadable" == "error" ]] || { echo "unreadable plist did not fail closed: $state_unreadable"; exit 1; }

# Symlink into unsearchable directory (EACCES) must fail closed.
locked=$(mktemp -d "$HOME/locked-dir.XXXXXX")
printf '<plist/>' > "$locked/agent.plist"
ln -s "$locked/agent.plist" "$la/com.example.locked.plist"
chmod 000 "$locked"
_purge_take_launch_agent_snapshots
state_eacces="$_PURGE_LAUNCH_AGENT_SNAPSHOT_STATE"
chmod 755 "$locked"
[[ "$state_eacces" == "error" ]] || { echo "EACCES symlink did not fail closed: $state_eacces"; exit 1; }
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "is_protected_purge_artifact filters paths that should_protect_path refuses" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
protected_cache="$HOME/www/repo/.claude/skills/helper/__pycache__"
mkdir -p "$protected_cache"
printf 'x' > "$protected_cache/mod.pyc"
is_protected_purge_artifact "$protected_cache" || { echo "protected .claude/skills/__pycache__ was offered"; exit 1; }
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
