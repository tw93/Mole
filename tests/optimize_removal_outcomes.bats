#!/usr/bin/env bats

load helpers/common

setup_file() {
	mole_test_setup_project_root

	TEST_HOME="$(mktemp -d "${BATS_TEST_DIRNAME}/tmp-optimize-removals.XXXXXX")"
	export TEST_HOME
}

teardown_file() {
	if [[ "$TEST_HOME" == "${BATS_TEST_DIRNAME}/tmp-optimize-removals."* ]]; then
		rm -rf "$TEST_HOME"
	fi
}

@test "cache refresh reports a failed cache removal" {
	run env HOME="$TEST_HOME/cache" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

mkdir -p "$HOME/Library/Caches/com.apple.iconservices"
should_protect_path() { return 1; }
safe_remove() { return 1; }
qlmanage() { return 0; }

execute_optimization cache_refresh
[[ "$(optimize_outcome_count failed)" == "1" ]] || exit 1
[[ "${OPTIMIZE_CACHE_CLEANED_KB:-missing}" == "0" ]] || exit 1
EOF

	[[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Failed to remove 1 Finder cache target(s)"* ]] || return 1
}

@test "cache refresh reports failed rebuild commands" {
	run env HOME="$TEST_HOME/cache-command" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

qlmanage() { return 9; }

execute_optimization cache_refresh
[[ "$(optimize_outcome_count failed)" == "1" ]] || exit 1
[[ "$(optimize_outcome_count applied)" == "0" ]] || exit 1
EOF

	[[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Failed to rebuild 2 Finder cache service(s)"* ]] || return 1
	[[ "$output" != *"QuickLook thumbnails refreshed"* ]] || return 1
}

@test "saved state cleanup reports a failed removal" {
	run env HOME="$TEST_HOME/saved-state" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

state_path="$HOME/Library/Saved Application State/Test.savedState"
mkdir -p "$state_path"
touch -t 202001010000 "$state_path"
should_protect_path() { return 1; }
safe_remove() { return 1; }

execute_optimization saved_state_cleanup
[[ "$(optimize_outcome_count failed)" == "1" ]] || exit 1
EOF

	[[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Failed to remove 1 old saved state(s)"* ]] || return 1
	[[ "$output" != *"App saved states optimized"* ]] || return 1
}

@test "shared file list repair reports a failed removal" {
	run env HOME="$TEST_HOME/shared-list" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

sfl_dir="$HOME/Library/Application Support/com.apple.sharedfilelist"
mkdir -p "$sfl_dir"
touch "$sfl_dir/com.test.invalid.sfl3"
_mole_plutil_lint() { return 1; }
safe_remove() { return 1; }

execute_optimization shared_file_list_repair
[[ "$(optimize_outcome_count failed)" == "1" ]] || exit 1
EOF

	[[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Failed to repair 1 corrupted shared file list(s)"* ]] || return 1
}

@test "shared file list repair inspects and removes corrupted .sfl4 files" {
	run env HOME="$TEST_HOME/shared-list-sfl4" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

sfl_dir="$HOME/Library/Application Support/com.apple.sharedfilelist"
mkdir -p "$sfl_dir"
touch "$sfl_dir/com.test.invalid.sfl4"
_mole_plutil_lint() { return 1; }
safe_remove() {
	printf '%s\n' "$1" >> "$HOME/removed.trace"
	return 0
}

execute_optimization shared_file_list_repair
[[ "$(optimize_outcome_count applied)" == "1" ]] || exit 1
[[ "$(cat "$HOME/removed.trace")" == "$sfl_dir/com.test.invalid.sfl4" ]] || exit 1
EOF

	[[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Repaired 1 corrupted shared file list(s)"* ]] || return 1
}

@test "shared file list repair keeps unreadable files without deleting them" {
	run env HOME="$TEST_HOME/shared-list-unreadable" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

sfl_dir="$HOME/Library/Application Support/com.apple.sharedfilelist"
mkdir -p "$sfl_dir"
printf 'valid-placeholder' > "$sfl_dir/com.test.locked.sfl3"
chmod 000 "$sfl_dir/com.test.locked.sfl3"
trap 'chmod 600 "$sfl_dir/com.test.locked.sfl3" 2>/dev/null || true' EXIT

safe_remove() {
	printf 'UNEXPECTED_REMOVE:%s\n' "$1" >&2
	return 1
}

execute_optimization shared_file_list_repair
[[ -e "$sfl_dir/com.test.locked.sfl3" ]] || exit 1
[[ "$(optimize_outcome_count applied)" == "0" ]] || exit 1
[[ "$(optimize_outcome_count failed)" == "0" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"Shared file lists all healthy"* ]] || return 1
}

@test "shared file list repair skips whitelisted files in both real and dry-run modes" {
	local dry
	for dry in 0 1; do
		run env HOME="$TEST_HOME/shared-list-whitelist-$dry" PROJECT_ROOT="$PROJECT_ROOT" MOLE_DRY_RUN="$dry" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

sfl_dir="$HOME/Library/Application Support/com.apple.sharedfilelist"
mkdir -p "$sfl_dir"
printf 'corrupt' > "$sfl_dir/com.test.kept.sfl3"
is_path_whitelisted() { [[ "$1" == "$sfl_dir/com.test.kept.sfl3" ]]; }
_mole_plutil_lint() { return 1; }
safe_remove() {
	printf 'UNEXPECTED_REMOVE:%s\n' "$1" >&2
	return 1
}

execute_optimization shared_file_list_repair
[[ -e "$sfl_dir/com.test.kept.sfl3" ]] || exit 1
[[ "$(optimize_outcome_count applied)" == "0" ]] || exit 1
[[ "$(optimize_outcome_count failed)" == "0" ]] || exit 1
EOF
		[ "$status" -eq 0 ] || { echo "dry=$dry: $output"; return 1; }
		[[ "$output" == *"Shared file lists all healthy"* ]] || { echo "dry=$dry: $output"; return 1; }
	done
}

@test "shared file list repair never calls a corrupt protected list healthy" {
	local dry
	for dry in 0 1; do
		run env HOME="$TEST_HOME/shared-list-protected-$dry" PROJECT_ROOT="$PROJECT_ROOT" MOLE_DRY_RUN="$dry" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

sfl_dir="$HOME/Library/Application Support/com.apple.sharedfilelist"
mkdir -p "$sfl_dir"
list="$sfl_dir/com.apple.LSSharedFileList.FavoriteItems.sfl4"
printf '<plist><dict><key>' > "$list"
should_protect_path "$list" || exit 1
log_operation() { printf 'LOG:%s\n' "$*"; }

execute_optimization shared_file_list_repair
[[ -e "$list" ]] || exit 1
[[ "$(optimize_outcome_count applied)" == "0" ]] || exit 1
[[ "$(optimize_outcome_count failed)" == "1" ]] || exit 1
EOF
		[ "$status" -eq 0 ] || { echo "dry=$dry: $output"; return 1; }
		[[ "$output" == *"Failed to repair 1 corrupted shared file list(s)"* ]] || { echo "dry=$dry: $output"; return 1; }
		[[ "$output" == *"LOG:optimize SKIPPED"*"protected shared file list"* ]] || { echo "dry=$dry: $output"; return 1; }
		[[ "$output" != *"all healthy"* ]] || { echo "dry=$dry: $output"; return 1; }
	done
}

@test "shared file list repair ignores broken plutil shims on PATH" {
	run env HOME="$TEST_HOME/shared-list-path-shim" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

shim_bin="$HOME/shim-bin"
mkdir -p "$shim_bin"
cat > "$shim_bin/plutil" <<'SHIM'
#!/bin/bash
exit 1
SHIM
chmod +x "$shim_bin/plutil"

sfl_dir="$HOME/Library/Application Support/com.apple.sharedfilelist"
mkdir -p "$sfl_dir"
cat > "$sfl_dir/com.test.valid.sfl3" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>ok</key><true/></dict></plist>
XML

safe_remove() {
	printf 'UNEXPECTED_REMOVE:%s\n' "$1" >&2
	return 1
}

PATH="$shim_bin:$PATH" execute_optimization shared_file_list_repair
[[ -e "$sfl_dir/com.test.valid.sfl3" ]] || exit 1
[[ "$(optimize_outcome_count applied)" == "0" ]] || exit 1
[[ "$(optimize_outcome_count failed)" == "0" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"Shared file lists all healthy"* ]] || return 1
}

@test "shared file list repair keeps files when plutil lint fails to execute (#2585)" {
	local dry
	for dry in 0 1; do
		run env HOME="$TEST_HOME/shared-list-lint-exec-$dry" PROJECT_ROOT="$PROJECT_ROOT" MOLE_DRY_RUN="$dry" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

sfl_dir="$HOME/Library/Application Support/com.apple.sharedfilelist"
mkdir -p "$sfl_dir"
printf 'valid' > "$sfl_dir/com.test.valid.sfl3"
_mole_plutil_lint() { return 127; }
safe_remove() {
	printf '%s\n' "$1" >> "$HOME/removed.trace"
	return 0
}

execute_optimization shared_file_list_repair
[[ -f "$sfl_dir/com.test.valid.sfl3" ]] || exit 1
[[ ! -e "$HOME/removed.trace" ]] || exit 1
[[ "$(optimize_outcome_count applied)" == "0" ]] || exit 1
[[ "$(optimize_outcome_count failed)" == "1" ]] || exit 1
grep -Fq "plutil lint failed" "$HOME/Library/Logs/mole/operations.log" || exit 1
EOF
		[ "$status" -eq 0 ] || { echo "dry=$dry: $output"; return 1; }
		[[ "$output" == *"Failed to validate 1 shared file list(s)"* ]] || { echo "dry=$dry: $output"; return 1; }
		[[ "$output" != *"Shared file lists all healthy"* ]] || { echo "dry=$dry: $output"; return 1; }
		[[ "$output" != *"Repaired"* ]] || { echo "dry=$dry: $output"; return 1; }
	done
}

@test "shared file list repair propagates plutil signals without removing files (#2585)" {
	local sig
	for sig in 130 143; do
		run env HOME="$TEST_HOME/shared-list-lint-sig-$sig" PROJECT_ROOT="$PROJECT_ROOT" LINT_SIG="$sig" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

sfl_dir="$HOME/Library/Application Support/com.apple.sharedfilelist"
mkdir -p "$sfl_dir"
printf 'valid' > "$sfl_dir/com.test.valid.sfl3"
_mole_plutil_lint() { return "$LINT_SIG"; }
safe_remove() {
	printf '%s\n' "$1" >> "$HOME/removed.trace"
	return 0
}

optimize_task_start
rc=0
opt_shared_file_list_repair || rc=$?
[[ "$rc" -eq "$LINT_SIG" ]] || { echo "rc=$rc"; exit 1; }
[[ -f "$sfl_dir/com.test.valid.sfl3" ]] || exit 1
[[ ! -e "$HOME/removed.trace" ]] || exit 1
EOF
		[ "$status" -eq 0 ] || { echo "sig=$sig: $output"; return 1; }
	done
}

@test "CoreDuet cleanup leaves sidecars to SQLite even when pruning fails" {
	run env HOME="$TEST_HOME/coreduet" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

knowledge_dir="$HOME/Library/Application Support/Knowledge"
mkdir -p "$knowledge_dir"
printf 'database' > "$knowledge_dir/knowledgeC.db"
printf 'committed recovery data' > "$knowledge_dir/knowledgeC.db-wal"
printf 'shared state' > "$knowledge_dir/knowledgeC.db-shm"
run_with_timeout() { echo "112640 total"; }
# Task call sites send safe_remove output to /dev/null, so a printed marker
# would never reach $output. Record the call in a file the checks below read.
safe_remove() { printf '%s\n' "$1" >> "$HOME/unexpected-removals"; return 1; }
sqlite3() { echo 'SQL_ATTEMPT'; return 1; }

execute_optimization coreduet_cleanup
[[ "$(optimize_outcome_count failed)" == "1" ]] || exit 1
[[ "$(cat "$knowledge_dir/knowledgeC.db-wal")" == "committed recovery data" ]] || exit 1
[[ "$(cat "$knowledge_dir/knowledgeC.db-shm")" == "shared state" ]] || exit 1
[[ ! -e "$HOME/unexpected-removals" ]] || { cat "$HOME/unexpected-removals"; exit 1; }
EOF

	[[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
	[[ "$output" == *"busy or locked"* ]] || return 1
	[[ "$output" == *"SQL_ATTEMPT"* ]]
}

@test "CoreDuet cleanup preserves sidecars when sqlite3 is unavailable" {
	run env HOME="$TEST_HOME/coreduet-unavailable" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

knowledge_dir="$HOME/Library/Application Support/Knowledge"
wal_file="$knowledge_dir/knowledgeC.db-wal"
mkdir -p "$knowledge_dir"
touch "$knowledge_dir/knowledgeC.db" "$wal_file"
run_with_timeout() { echo "112640 total"; }
awk() {
    local _line=""
    while IFS= read -r _line || [[ -n "$_line" ]]; do :; done
    echo "112640"
}
safe_remove() {
    echo "UNEXPECTED_REMOVE:$1"
    return 0
}
PATH="/nonexistent"

execute_optimization coreduet_cleanup
[[ "$(optimize_outcome_count unavailable)" == "1" ]] || exit 1
[[ -f "$wal_file" ]] || exit 1
EOF

	[[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
	[[ "$output" == *"sqlite3 not available"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_REMOVE"* ]] || return 1
}
