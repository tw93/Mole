#!/usr/bin/env bats

setup_file() {
	PROJECT_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
	export PROJECT_ROOT
}

@test "default optimize resets inherited opt-in flag and summary counts" {
	run grep -nE 'export (MOLE_OPTIMIZE_AGENT_DATABASES|OPTIMIZE_AGENT_DATABASES_COUNT|OPTIMIZE_AGENT_DATABASES_RECLAIMED_BYTES)=0' "$PROJECT_ROOT/bin/optimize.sh"
	[ "$status" -eq 0 ]
	[ "${#lines[@]}" -eq 3 ]
}

@test "codex_runtime_process_state is shared from lib/core/codex_process.sh" {
	run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
declare -F codex_desktop_process_state > /dev/null
declare -F codex_runtime_process_state > /dev/null
EOF
	[ "$status" -eq 0 ]
}

@test "opt_agent_databases_vacuum handles empty ~/.codex under set -u" {
	run env HOME="$BATS_TEST_TMPDIR/agent-empty" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
mkdir -p "$HOME/.codex"
codex_runtime_process_state() { return 1; }
execute_agent_databases_optimization
[[ "$(optimize_outcome_count unchanged)" == "1" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"No Codex databases found"* ]]
}

@test "opt_agent_databases_vacuum skips when ~/.codex is a symlink" {
	run env HOME="$BATS_TEST_TMPDIR/agent-symlink-root" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
mkdir -p "$HOME/real-codex"
ln -s "$HOME/real-codex" "$HOME/.codex"
codex_runtime_process_state() { return 1; }
execute_agent_databases_optimization
[[ "$(optimize_outcome_count skipped)" == "1" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"symbolic link"* ]]
}

@test "opt_agent_databases_vacuum skips when Codex process is running" {
	run env HOME="$BATS_TEST_TMPDIR/agent-running" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
mkdir -p "$HOME/.codex"
codex_runtime_process_state() { return 0; }
execute_agent_databases_optimization
[[ "$(optimize_outcome_count skipped)" == "1" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"Close Codex and ChatGPT"* ]]
}

@test "opt_agent_databases_vacuum fails closed when Codex process state is unknown" {
	run env HOME="$BATS_TEST_TMPDIR/agent-unknown" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
mkdir -p "$HOME/.codex"
codex_runtime_process_state() { return 2; }
execute_agent_databases_optimization
[[ "$(optimize_outcome_count failed)" == "1" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"Failed to inspect Codex processes"* ]]
}

@test "_agent_sqlite_wal_checkpoint_truncate rejects trailing blank lines and malformed output" {
	run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

run_with_timeout() { printf '0|-1|-1\n'; return 0; }
_agent_sqlite_wal_checkpoint_truncate /usr/bin/sqlite3 "/tmp/dummy.sqlite"

run_with_timeout() { printf '0|42|42\n'; return 0; }
_agent_sqlite_wal_checkpoint_truncate /usr/bin/sqlite3 "/tmp/dummy.sqlite"

run_with_timeout() { printf '1|5296|5296\n'; return 0; }
rc=0; _agent_sqlite_wal_checkpoint_truncate /usr/bin/sqlite3 "/tmp/dummy.sqlite" || rc=$?
[[ "$rc" -eq 1 ]] || exit 1

run_with_timeout() { printf '0|-2|-2\n'; return 0; }
rc=0; _agent_sqlite_wal_checkpoint_truncate /usr/bin/sqlite3 "/tmp/dummy.sqlite" || rc=$?
[[ "$rc" -eq 2 ]] || exit 1

run_with_timeout() { printf '0|0|0\n1|5|5\n'; return 0; }
rc=0; _agent_sqlite_wal_checkpoint_truncate /usr/bin/sqlite3 "/tmp/dummy.sqlite" || rc=$?
[[ "$rc" -eq 2 ]] || exit 1

run_with_timeout() { printf '0|0|0\n\n'; return 0; }
rc=0; _agent_sqlite_wal_checkpoint_truncate /usr/bin/sqlite3 "/tmp/dummy.sqlite" || rc=$?
[[ "$rc" -eq 2 ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "_agent_sqlite_size_bytes fails closed on existing WAL stat failure" {
	run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
tmp="$BATS_TEST_TMPDIR/size-test.sqlite"
shim_dir="$BATS_TEST_TMPDIR/stat-shim"
mkdir -p "$shim_dir"
touch "$tmp" "${tmp}-wal"
printf '#!/bin/sh\nexit 1\n' > "$shim_dir/stat"
chmod +x "$shim_dir/stat"
STAT_BSD="$shim_dir/stat"
rc=0
_agent_sqlite_size_bytes "${tmp}-wal" 1 > /dev/null || rc=$?
[[ "$rc" -ne 0 ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "_agent_sqlite_file_uri_ro and read_pages fail closed on dry-run sidecar race" {
	run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
tmp="$BATS_TEST_TMPDIR/race-test.sqlite"
touch "$tmp" "${tmp}-wal"
rc=0
_agent_sqlite_file_uri_ro "$tmp" 1 > /dev/null || rc=$?
[[ "$rc" -eq 2 ]] || exit 1
run_with_timeout() { echo "UNEXPECTED_SQLITE"; return 0; }
rc=0
_agent_sqlite_read_pages /usr/bin/sqlite3 "$tmp" 1 > /dev/null || rc=$?
[[ "$rc" -eq 2 ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" != *"UNEXPECTED_SQLITE"* ]]
}

@test "opt_agent_databases_vacuum skips rollback journal in dry-run and live modes" {
	run env HOME="$BATS_TEST_TMPDIR/agent-journal" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
db="$HOME/.codex/state_5.sqlite"
mkdir -p "$(dirname "$db")"
/usr/bin/sqlite3 -init /dev/null -batch "$db" "CREATE TABLE t (id INTEGER PRIMARY KEY);"
touch "${db}-journal"
codex_runtime_process_state() { return 1; }
_mole_paths_have_open_handle() { return 1; }
MOLE_DRY_RUN=1 execute_agent_databases_optimization
[[ "$(optimize_outcome_count skipped)" == "1" ]] || exit 1
optimize_outcomes_reset
MOLE_DRY_RUN=0 execute_agent_databases_optimization
[[ "$(optimize_outcome_count skipped)" == "1" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"rollback journal present (dry-run)"* ]] || exit 1
	[[ "$output" == *"rollback journal present"* ]]
}

@test "_agent_sqlite_bin isolates production mode from shell functions" {
	run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
sqlite3() { echo "MOCK_SQLITE"; }
[[ "$(MOLE_TEST_MODE=0 _agent_sqlite_bin)" == "/usr/bin/sqlite3" ]] || exit 1
[[ "$(MOLE_TEST_MODE=1 _agent_sqlite_bin)" == "sqlite3" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "_agent_sqlite_probe_bin validates exact capability output and exit code" {
	run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
shim_dir="$BATS_TEST_TMPDIR/sqlite-shims"
mkdir -p "$shim_dir"
printf '#!/bin/sh\nprintf "BAD\\n"\n' > "$shim_dir/bad-out"
printf '#!/bin/sh\nprintf "1\\n\\n"\n' > "$shim_dir/trailing-blank"
printf '#!/bin/sh\nprintf "1\\n"\nexit 1\n' > "$shim_dir/bad-rc"
chmod +x "$shim_dir/bad-out" "$shim_dir/trailing-blank" "$shim_dir/bad-rc"

_agent_sqlite_probe_bin /usr/bin/sqlite3

rc=0; _agent_sqlite_probe_bin "$shim_dir/bad-out" || rc=$?
[[ "$rc" -ne 0 ]] || exit 1

rc=0; _agent_sqlite_probe_bin "$shim_dir/trailing-blank" || rc=$?
[[ "$rc" -ne 0 ]] || exit 1

rc=0; _agent_sqlite_probe_bin "$shim_dir/bad-rc" || rc=$?
[[ "$rc" -ne 0 ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "opt_agent_databases_vacuum dry-run preserves active WAL family bytes and mtime" {
	run env HOME="$BATS_TEST_TMPDIR/agent-dry-wal" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
db="$HOME/.codex/thread_history_1.sqlite"
mkdir -p "$(dirname "$db")"
python3 - "$db" <<'PY'
import os, sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("PRAGMA journal_mode=WAL;")
c.execute("CREATE TABLE items (id INTEGER PRIMARY KEY, payload TEXT);")
c.executemany("INSERT INTO items VALUES (?, ?)", [(i, "y" * 1024) for i in range(64)])
c.commit()
os._exit(0)
PY
[[ -f "${db}-wal" && -f "${db}-shm" ]] || exit 1
meta_before=$("$STAT_BSD" -f '%m:%z' "$db" "${db}-wal" "${db}-shm")
hash_before=$(shasum -a 256 "$db" "${db}-wal" "${db}-shm")
codex_runtime_process_state() { return 1; }
_mole_paths_have_open_handle() { return 1; }
MOLE_DRY_RUN=1 execute_agent_databases_optimization
meta_after=$("$STAT_BSD" -f '%m:%z' "$db" "${db}-wal" "${db}-shm")
hash_after=$(shasum -a 256 "$db" "${db}-wal" "${db}-shm")
[[ "$meta_before" == "$meta_after" ]] || exit 1
[[ "$hash_before" == "$hash_after" ]] || exit 1
[[ "$(optimize_outcome_count skipped)" == "1" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"Uncheckpointed WAL present"* ]] || exit 1
	[[ "$output" != *"already optimal"* ]]
}

@test "opt_agent_databases_vacuum compacts clean-closed SQLite database end to end" {
	run env HOME="$BATS_TEST_TMPDIR/agent-e2e" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
db="$HOME/.codex/memories_1.sqlite"
mkdir -p "$(dirname "$db")"
python3 - "$db" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("PRAGMA page_size=4096;")
c.execute("CREATE TABLE items (id INTEGER PRIMARY KEY, payload TEXT);")
c.executemany("INSERT INTO items VALUES (?, ?)", [(i, "x" * 2048) for i in range(400)])
c.commit()
c.execute("DELETE FROM items WHERE id < 250;")
c.commit()
c.close()
PY
before=$("$STAT_BSD" -f%z "$db")
codex_runtime_process_state() { return 1; }
_mole_paths_have_open_handle() { return 1; }
execute_agent_databases_optimization
[[ "$(optimize_outcome_count applied)" == "1" ]] || exit 1
after=$("$STAT_BSD" -f%z "$db")
[[ "$after" -lt "$before" ]] || exit 1
[[ "$(/usr/bin/sqlite3 -init /dev/null -batch -noheader "$db" "PRAGMA integrity_check;")" == "ok" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "opt_agent_databases_vacuum rejects symlink main DB and symlink WAL sidecar" {
	run env HOME="$BATS_TEST_TMPDIR/agent-symlinks" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
mkdir -p "$HOME/.codex" "$BATS_TEST_TMPDIR/ext"
/usr/bin/sqlite3 -init /dev/null -batch "$BATS_TEST_TMPDIR/ext/m.sqlite" "CREATE TABLE t (id INTEGER PRIMARY KEY);"
ln -s "$BATS_TEST_TMPDIR/ext/m.sqlite" "$HOME/.codex/memories_1.sqlite"
/usr/bin/sqlite3 -init /dev/null -batch "$HOME/.codex/state_5.sqlite" "CREATE TABLE t (id INTEGER PRIMARY KEY);"
ln -s "$BATS_TEST_TMPDIR/ext/fake.wal" "$HOME/.codex/state_5.sqlite-wal"
codex_runtime_process_state() { return 1; }
_mole_paths_have_open_handle() { return 1; }
execute_agent_databases_optimization
[[ "$(optimize_outcome_count skipped)" == "1" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"memories_1.sqlite: symbolic link"* ]] || exit 1
	[[ "$output" == *"state_5.sqlite: sidecar is a symbolic link"* ]]
}

@test "opt_agent_databases_vacuum fails closed when pre-vacuum integrity_check fails" {
	run env HOME="$BATS_TEST_TMPDIR/agent-bad-ic" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
db="$HOME/.codex/state_5.sqlite"
mkdir -p "$(dirname "$db")"
/usr/bin/sqlite3 -init /dev/null -batch "$db" "CREATE TABLE t (id INTEGER PRIMARY KEY);"
codex_runtime_process_state() { return 1; }
_mole_paths_have_open_handle() { return 1; }
_agent_sqlite_size_bytes() { if [[ "$2" == "0" ]]; then echo 104857600; else echo 0; fi; }
_agent_sqlite_check_free_space() { return 0; }
_agent_sqlite_read_pages() { printf '1000\n500\n'; }
run_with_timeout() {
    case "$*" in
        *"integrity_check"*) echo "corrupt"; return 0 ;;
        *"VACUUM;"*) echo "UNEXPECTED_VACUUM"; return 0 ;;
    esac
    return 0
}
execute_agent_databases_optimization
[[ "$(optimize_outcome_count failed)" == "1" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"pre-vacuum integrity_check failed"* ]] || exit 1
	[[ "$output" != *"UNEXPECTED_VACUUM"* ]]
}

@test "opt_agent_databases_vacuum skips when free disk space is insufficient" {
	run env HOME="$BATS_TEST_TMPDIR/agent-low-disk" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
db="$HOME/.codex/thread_history_1.sqlite"
mkdir -p "$(dirname "$db")"
touch "$db"
codex_runtime_process_state() { return 1; }
_mole_paths_have_open_handle() { return 1; }
file() { echo "SQLite 3.x database"; }
_agent_sqlite_size_bytes() { if [[ "$2" == "0" ]]; then echo 104857600; else echo 0; fi; }
get_free_space_kb() { echo 1024; }
_agent_sqlite_read_pages() { printf '1000\n500\n'; }
execute_agent_databases_optimization
[[ "$(optimize_outcome_count skipped)" == "1" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"insufficient free space"* ]]
}
