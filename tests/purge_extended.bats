#!/usr/bin/env bats

load helpers/common
load helpers/purge

setup_file() {
	export VOID_PURGE_YES=1
	void_test_setup_home purge-extended-home
}

teardown_file() {
	void_test_teardown_home
}

setup() {
	purge_test_setup_case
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
export VOID_DRY_RUN=1
clean_project_artifacts </dev/null
[[ -d "$HOME/www/a-bad/node_modules" && -d "$HOME/www/b-control/node_modules" ]] || exit 1
EOF_RESULT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SELECTED:$HOME/www/b-control/node_modules"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"SELECTED:$HOME/www/a-bad/node_modules"* ]] || { echo "$output"; return 1; }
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
# selection. See https://github.com/PandaUprising/Void/issues/647
#
# These tests run clean_project_artifacts under a pseudo-terminal (so the
# interactive code path is taken and select_purge_categories is called).
# The function is overridden to capture PURGE_CATEGORY_FULL_PATHS_ARRAY and
# PURGE_CATEGORY_SIZES without performing any actual deletion.
# ---------------------------------------------------------------------------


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
mkdir -p "$HOME/.cache/void"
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
mkdir -p "$HOME/.cache/void"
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
	expected_project_id0=$(/bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/core/common.sh'; void_path_identity '$HOME/www/beta'")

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
mkdir -p "$HOME/.cache/void"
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
mkdir -p "$HOME/.cache/void"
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
	expected_project_id=$(/bin/bash --noprofile --norc -c "source '$PROJECT_ROOT/lib/core/common.sh'; void_path_identity '$HOME/www/unmarked'")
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
mkdir -p "$HOME/.cache/void"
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
unset VOID_PURGE_YES VOID_DRY_RUN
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
export VOID_DRY_RUN=1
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
export VOID_DRY_RUN=1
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
export VOID_DRY_RUN=1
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
export VO_PURGE_ACTIVITY_TOTAL_TIMEOUT_SEC=5 VO_PURGE_ACTIVITY_TIMEOUT_SEC=5
export VOID_DRY_RUN=1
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
export VOID_DRY_RUN=1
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
export VOID_DRY_RUN=1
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
export VOID_DRY_RUN=1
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
export PATH="$HOME/activity-bin:$PATH" VOID_DRY_RUN=1
export VO_PURGE_ACTIVITY_TIMEOUT_SEC=1 VO_PURGE_ACTIVITY_TOTAL_TIMEOUT_SEC=3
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
export VOID_DRY_RUN=1
result=0
clean_project_artifacts </dev/null || result=$?
[[ "$result" -eq 143 && "$PURGE_RUN_OUTCOME" == cancelled ]] || exit 1
printf 'CANCELLED_WITH_FAILED_WRITER\n'
EOF_SIGNAL_WRITE
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *CANCELLED_WITH_FAILED_WRITER* ]] || return 1
    [[ "$output" != *SIZE_PHASE_REACHED* && "$output" != *LATER_PROBE_REACHED* && "$output" != *UNEXPECTED_REMOVE* ]] || return 1
}

@test "activity batch does not launch a refill after TERM during result setup" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" VOID_DRY_RUN=1 /bin/bash --noprofile --norc <<'EOF_REFILL'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/activity-refill.XXXXXX")
for name in a-slow b-fast c-refill; do
    mkdir -p "$fixture/$name/node_modules"
    touch "$fixture/$name/package.json"
done
PURGE_SEARCH_PATHS=("$fixture")
scan_purge_targets() {
    printf '%s\n' "$fixture/"{a-slow,b-fast,c-refill}/node_modules > "$2"
}
is_protected_purge_artifact() { PURGE_PROTECTION_UNVERIFIED=false; return 1; }
get_optimal_parallel_jobs() { echo 2; }
get_dir_size_kb() { printf 'UNEXPECTED_SIZE\n' >&2; echo 1; }
safe_remove() { printf 'UNEXPECTED_REMOVE\n' >&2; }
register_temp_file() {
    [[ -n "${activity_temp:-}" && "$activity_temp" == "$1" ]] || return 0
    printf '%s\n' "$1" >> "$fixture/result-files"
    if [[ "$item" == */c-refill/node_modules ]]; then
        printf 'REFILL_BOUNDARY\n'
        kill -TERM "$$"
    fi
}
is_recently_modified() {
    [[ "$1" != */c-refill/node_modules ]] || printf 'UNEXPECTED_REFILL\n' >&2
    [[ "$1" != */a-slow/node_modules ]] || sleep 0.2
    _PURGE_ACTIVITY_STATE=old
    return 1
}
trap 'printf "UNEXPECTED_CALLER_TERM\\n"' TERM
saved_trap=$(trap -p TERM)
capture_exit() {
    local status=$?
    printf 'status=%s outcome=%s\n' "$status" "$PURGE_RUN_OUTCOME"
    [[ "$(trap -p TERM)" != "$saved_trap" ]] || printf 'TRAP_RESTORED\n'
    while IFS= read -r result; do
        [[ ! -e "$result" ]] || printf 'UNEXPECTED_RESULT_FILE\n'
    done < "$fixture/result-files"
}
trap capture_exit EXIT
clean_project_artifacts </dev/null
printf 'UNEXPECTED_RETURN\n'
EOF_REFILL
    [ "$status" -eq 143 ] || { echo "$output"; return 1; }
    [[ "$output" == *REFILL_BOUNDARY* && "$output" == *"status=143 outcome=cancelled"* ]] || return 1
    [[ "$output" == *TRAP_RESTORED* && "$output" != *UNEXPECTED_* ]] || { echo "$output"; return 1; }
}

@test "size batch does not launch a worker after TERM during result setup" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" VOID_DRY_RUN=1 /bin/bash --noprofile --norc <<'EOF_SIZE_REFILL'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/size-refill.XXXXXX")
for name in a-slow b-fast c-refill; do
    mkdir -p "$fixture/$name/node_modules"
    touch "$fixture/$name/package.json"
done
PURGE_SEARCH_PATHS=("$fixture")
scan_purge_targets() {
    printf '%s\n' "$fixture/"{a-slow,b-fast,c-refill}/node_modules > "$2"
}
is_protected_purge_artifact() { PURGE_PROTECTION_UNVERIFIED=false; return 1; }
get_optimal_parallel_jobs() { echo 2; }
safe_remove() { printf 'UNEXPECTED_REMOVE\n' >&2; }
is_recently_modified() {
    _PURGE_ACTIVITY_STATE=old
    return 1
}
register_temp_file() {
    [[ -n "${_stmp:-}" && "$_stmp" == "$1" ]] || return 0
    printf '%s\n' "$1" >> "$fixture/size-files"
    if [[ "${_sz_item:-}" == */c-refill/node_modules ]]; then
        printf 'SIZE_REFILL_BOUNDARY\n'
        kill -TERM "$$"
    fi
}
get_dir_size_kb() {
    [[ "$1" != */c-refill/node_modules ]] || printf 'UNEXPECTED_SIZE_REFILL\n' >&2
    [[ "$1" != */a-slow/node_modules ]] || sleep 0.2
    echo 1
}
trap 'printf "UNEXPECTED_CALLER_TERM\\n"' TERM
saved_trap=$(trap -p TERM)
capture_exit() {
    local status=$?
    printf 'status=%s outcome=%s\n' "$status" "$PURGE_RUN_OUTCOME"
    [[ "$(trap -p TERM)" != "$saved_trap" ]] || printf 'TRAP_RESTORED\n'
    if [[ -f "$fixture/size-files" ]]; then
        while IFS= read -r result; do
            [[ ! -e "$result" ]] || printf 'UNEXPECTED_RESULT_FILE\n'
        done < "$fixture/size-files"
    fi
}
trap capture_exit EXIT
clean_project_artifacts </dev/null
printf 'UNEXPECTED_RETURN\n'
EOF_SIZE_REFILL
    [ "$status" -eq 143 ] || { echo "$output"; return 1; }
    [[ "$output" == *SIZE_REFILL_BOUNDARY* && "$output" == *"status=143 outcome=cancelled"* ]] || return 1
    [[ "$output" == *TRAP_RESTORED* && "$output" != *UNEXPECTED_* ]] || { echo "$output"; return 1; }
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
export VO_PURGE_ACTIVITY_TOTAL_TIMEOUT_SEC=5 VO_PURGE_ACTIVITY_TIMEOUT_SEC=2 VOID_DRY_RUN=1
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
export VOID_DRY_RUN=1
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
export VOID_DRY_RUN=1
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
_void_path_matches_identity() {
    printf 'ID\n' >> "$fixture/phase-log"
    _void_snapshot_path_identity "$1" || return 1
    [[ "$_VOID_PATH_SNAPSHOT_PARENT" == "$2" ]] || return 1
    [[ "$_VOID_PATH_SNAPSHOT_PARENT_ID" == "$3" ]] || return 1
    [[ "$_VOID_PATH_SNAPSHOT_TARGET_ID" == "$4" ]]
}
export VOID_DRY_RUN=1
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
export VOID_DRY_RUN=1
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
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PLAIN="$plain" ASKED="$asked" FAILED="$failed" VO_USE_FIND=1 \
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
void_git_ls_files() { return "$PROBE_CODE"; }
is_safe_configured_purge_artifact() { return 0; }
for layer in purge_artifact_has_authored_content is_protected_purge_artifact _void_purge_final_remove_guard; do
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
mkdir -p "$HOME/.cache/void"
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
    _void_purge_final_remove_guard "$1"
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
_VOID_PURGE_FIND=find  # route the purge walk through the stub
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
_VOID_PURGE_FIND=find  # route the purge walk through the stub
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
_VOID_PURGE_FIND=find  # route the purge walk through the stub
mkdir -p "$HOME/.cache/void" "$HOME/projects/app/node_modules"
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
