#!/usr/bin/env bats

load helpers

log_file() { echo "$HOME/.local/state/mole/operations.log"; }

@test "rows carry a run id and always end in one detail" {
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO"; source "$MOLE_TEST_REPO/lib/core/common.sh"
        log_operation clean REMOVED "$HOME/a (x86)"
        log_operation clean REMOVED "$HOME/b" "1.2MB (est)"'
    [ "$status" -eq 0 ]
    grep -qE '^\[[0-9-]+ [0-9:]+\] \[clean run=[0-9]+-[0-9]+-[0-9]+\] REMOVED .*/a \(x86\) \(-\)$' "$(log_file)"
    grep -qE 'REMOVED .*/b \(1\.2MB \[est\]\)$' "$(log_file)"
}

@test "operations log stays private across appends and rotation without changing umask" {
    log=$(log_file)
    mole_run core 'umask 0022; log_operation clean REMOVED first; umask'
    [ "$status" -eq 0 ]
    [ "$output" = 0022 ]
    [ "$(stat -c %a "$log")" = 600 ]
    chmod 644 "$log"
    mole_run core 'log_operation clean REMOVED second'
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$log")" = 600 ]
    grep -q 'REMOVED second' "$log"

    truncate -s 5242881 "$log"
    chmod 644 "$log"
    mole_run core 'umask 0022; log_operation clean REMOVED third'
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$log.1")" = 600 ]
    [ "$(stat -c %a "$log")" = 600 ]
    grep -q 'REMOVED third' "$log"
}

@test "operations log skips a symlink at the active path" {
    log=$(log_file)
    mkdir -p "$(dirname "$log")"
    ln -s "$HOME/other" "$log"
    mole_run core 'log_operation clean REMOVED first'
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/other" ]
}

@test "operations log refuses a symlink at the rotation destination" {
    log=$(log_file)
    mkdir -p "$(dirname "$log")"
    truncate -s 5242881 "$log"
    ln -s "$HOME/other" "$log.1"
    mole_run core 'log_operation clean REMOVED second'
    [ "$status" -eq 0 ]
    [ -L "$log.1" ]
    [ "$(stat -c %s "$log")" -eq 5242881 ]
}

@test "operations log does not chmod or append to a shared file" {
    log=$(log_file)
    mkdir -p "$(dirname "$log")"
    touch "$HOME/other"
    chmod 644 "$HOME/other"
    ln "$HOME/other" "$log"
    mole_run core 'log_operation clean REMOVED first'
    [ "$status" -eq 0 ]
    [ ! -s "$HOME/other" ]
    [ "$(stat -c %a "$HOME/other")" = 644 ]
}

@test "operations log leaves a read-only log in place even at rotation" {
    log=$(log_file)
    mkdir -p "$(dirname "$log")"
    truncate -s 5242881 "$log"
    chmod 400 "$log"
    mole_run core 'log_operation clean REMOVED second'
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$log")" = 400 ]
    [ ! -e "$log.1" ]
}

@test "history groups rows by run, newest first, and reads old rows without run ids" {
    mkdir -p "$(dirname "$(log_file)")"
    cat > "$(log_file)" << 'LOG'
[2026-11-01 10:00:00] [clean] REMOVED /home/u/.cache/a (1.0MB)
[2026-11-01 10:00:01] [clean] REMOVED /home/u/.cache/b
[2026-11-01 11:00:00] [uninstall] TRASHED /home/u/.config/app

# ========== analyze run=20261102-1-2-3 session started at 2026-11-02 09:00:00 ==========
[2026-11-02 09:00:00] [analyze run=20261102-1-2-3] TRASHED /home/u/Program Files (x86) (-)
[2026-11-02 10:00:00] [purge run=20261102-9-9-9] REMOVED /home/u/www/app/node_modules (120MB)
[2026-11-02 10:00:01] [purge run=20261102-9-9-9] SKIPPED /home/u/www/new/node_modules (in use)
[2026-11-02 10:00:02] [optimize run=20261102-8-8-8] TASK_FAILED fontconfig (-)
not a record
LOG
    run bash "$REPO/mole" history
    [ "$status" -eq 0 ]
    [[ "$output" == *"Recent sessions"* ]]
    first=$(grep -m1 -E '^  [a-z]+ +2026' <<< "$output")
    [[ "$first" == *"optimize"*"failed 1"* ]]
    [[ "$output" == *"purge"*"removed 1, skipped 1"* ]]
    [[ "$output" == *"clean "*"2026-11-01 10:00:00, removed 2"* ]]
    [[ "$output" == *"trashed     /home/u/Program Files (x86)"* ]]
    [[ "$output" != *"(x86) (-)"* ]]
    [[ "$output" == *"node_modules (120MB)"* ]]

    run bash "$REPO/mole" history --json --limit 2
    [ "$status" -eq 0 ]
    [[ "$output" == *'"limit": 2'* ]]
    [ "$(grep -c '"command":' <<< "$output")" -eq 4 ]
    [[ "$output" == *'"path": "/home/u/www/new/node_modules", "detail": "in use"'* ]]
    [[ "$output" == *'"run_id": "20261102-8-8-8"'* ]]
    if command -v python3 > /dev/null; then
        python3 -c 'import json,sys; d=json.load(sys.stdin); assert len(d["sessions"])==2 and d["sessions"][0]["actions"]["failed"]==1' <<< "$output"
    fi
}

@test "history reads the rows the 5 MB rotation moved to operations.log.1" {
    # log_operation renames the log to operations.log.1 before the row that
    # passes 5 MB, so a run can span both files. The rotated file's last row
    # has no newline and must not join the next file's first row.
    mkdir -p "$(dirname "$(log_file)")"
    printf '%s\n%s' \
        '[2026-11-01 10:00:00] [clean run=20261101-1-1-1] REMOVED /home/u/.cache/a (2KB)' \
        '[2026-11-01 11:00:00] [uninstall run=20261101-2-2-2] TRASHED /home/u/.config/old (4KB)' \
        > "$(log_file).1"
    printf '%s\n' \
        '[2026-11-01 11:00:01] [uninstall run=20261101-2-2-2] TRASHED /home/u/.local/share/old (-)' \
        '[2026-11-01 12:00:00] [purge run=20261101-3-3-3] REMOVED /home/u/www/app/node_modules (10KB)' \
        > "$(log_file)"
    run bash "$REPO/mole" history
    [ "$status" -eq 0 ]
    first=$(grep -m1 -E '^  [a-z]+ +2026' <<< "$output")
    [[ "$first" == *"purge"* ]]
    [[ "$output" == *"uninstall "*"2026-11-01 11:00:00, trashed 2"* ]]
    [[ "$output" == *"clean "*"2026-11-01 10:00:00, removed 1"* ]]
    [[ "$output" == *"trashed     /home/u/.config/old (4KB)"* ]]
}

@test "history names an unreadable operations.log.1 instead of skipping it" {
    [ "$(id -u)" -ne 0 ] || skip "root reads mode 000 files"
    mkdir -p "$(dirname "$(log_file)")"
    printf '%s\n' '[2026-11-01 10:00:00] [clean run=20261101-1-1-1] REMOVED /home/u/.cache/a (2KB)' > "$(log_file).1"
    printf '%s\n' '[2026-11-01 12:00:00] [purge run=20261101-3-3-3] REMOVED /home/u/www/app/node_modules (10KB)' > "$(log_file)"
    chmod 000 "$(log_file).1"
    run bash "$REPO/mole" history
    [ "$status" -eq 1 ]
    [[ "$output" == *"Cannot read ~/.local/state/mole/operations.log.1."* ]]
}

@test "history with no log, and bad arguments" {
    run bash "$REPO/mole" history
    [ "$status" -eq 0 ]
    [[ "$output" == *"No operation history yet."* ]]
    run bash "$REPO/mole" history --json
    [[ "$output" == *'"sessions": []'* ]]
    for bad in "--limit 0" "--limit 201" "--limit x" "--limit" "--bogus" "extra"; do
        # shellcheck disable=SC2086
        run bash "$REPO/mole" history $bad
        [ "$status" -eq 1 ]
    done
    run bash "$REPO/mole" history --limit=200
    [ "$status" -eq 0 ]
}

@test "a path with quotes and backslashes stays valid JSON" {
    mkdir -p "$(dirname "$(log_file)")"
    printf '%s\n' '[2026-11-02 10:00:00] [clean run=1-2-3] REMOVED /home/u/a "q" \x (-)' > "$(log_file)"
    run bash "$REPO/mole" history --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"path": "/home/u/a \"q\" \\x"'* ]]
}

@test "a path with control bytes is escaped in the log and valid in JSON" {
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO"; source "$MOLE_TEST_REPO/lib/core/common.sh"
        log_operation clean REMOVED "$HOME/a"$'"'"'\t'"'"'"b"$'"'"'\e'"'"'"c"'
    grep -q 'REMOVED .*/a\\tb\\x1bc (-)$' "$(log_file)"
    run bash "$REPO/mole" history --json
    [ "$status" -eq 0 ]
    if command -v python3 > /dev/null; then python3 -c 'import json,sys; json.load(sys.stdin)' <<< "$output"; fi
}

@test "--debug keeps a session log and says where it is" {
    run bash "$REPO/mole" history --debug
    [ "$status" -eq 0 ]
    [[ "$output" == *"Debug log: ~/.local/state/mole/mole_debug_session.log"* ]]
    head -1 "$HOME/.local/state/mole/mole_debug_session.log" | grep -q '^# Mole debug session'
    if grep -qw "$(id -un)" "$HOME/.local/state/mole/mole_debug_session.log"; then false; fi
}

@test "mo --version names the install source" {
    run bash "$REPO/mole" --version
    [ "$status" -eq 0 ]
    [[ "$output" == *"Install: "* ]]
}

@test "history JSON replaces malformed UTF-8 without changing log bytes" {
    mkdir -p "$(dirname "$(log_file)")"
    printf '%s\n' \
        $'[2026-11-01 10:00:00] [clean run=1] REMOVED /valid/\xe6\x96\x87-e\xcc\x81-\xf0\x9f\x98\x80 (ok)' \
        $'[2026-11-01 10:00:01] [clean run=1] SKIPPED /invalid/\xff\xc0\xaf\xed\xa0\x80\xf4\x90\x80\x80\xe2\x82 (detail\xff)' \
        > "$(log_file)"
    cp "$(log_file)" "$TEST_ROOT/original"
    run env LC_ALL=C bash "$REPO/mole" history --json
    [ "$status" -eq 0 ]
    printf '%s' "$output" | python3 -c '
import json, sys
from pathlib import Path
data = json.loads(sys.stdin.buffer.read().decode("utf-8", "strict"))
invalid, valid = data["operations"]
assert valid["path"] == "/valid/\u6587-e\u0301-\U0001f600", valid
assert invalid["path"] == "/invalid/" + "\ufffd" * 12, invalid
assert invalid["detail"] == "detail\ufffd", invalid
assert data["sessions"][0]["operation_count"] == 2
assert Path(sys.argv[1]).read_bytes() == Path(sys.argv[2]).read_bytes()
' "$(log_file)" "$TEST_ROOT/original"
}

@test "history exits nonzero and publishes no output when either parser stage fails" {
    mkdir -p "$(dirname "$(log_file)")"
    printf '%s\n' '[2026-11-01 10:00:00] [clean run=1] REMOVED /fixture/file (ok)' > "$(log_file)"
    export HISTORY_REAL_AWK
    HISTORY_REAL_AWK="$(command -v awk)"
    # shellcheck disable=SC2016 # Expanded by the awk stand-in.

    fake_command awk '
        if [[ "$1" == "-v" && "$2" == n=* ]]; then
            stage=limit
        else
            stage=parse
        fi
        "$HISTORY_REAL_AWK" "$@" || exit $?
        if [[ "$stage" == "$HISTORY_FAIL_STAGE" ]]; then
            echo "fixture failed $stage after output" >&2
            exit 7
        fi
    '
    for stage in parse limit; do
        for format in --json --limit=20; do
            if HISTORY_FAIL_STAGE="$stage" bash "$REPO/mole" history "$format" > "$TEST_ROOT/stdout" 2> "$TEST_ROOT/stderr"; then
                printf 'history succeeded despite failing stage %s\n' "$stage" >&2
                return 1
            fi
            grep -Fq "fixture failed $stage after output" "$TEST_ROOT/stderr"
            grep -Fq 'Could not read operation history' "$TEST_ROOT/stderr"
            [ ! -s "$TEST_ROOT/stdout" ]
        done
    done
}

@test "log_operation writes byte-identical escaped rows without forking date" {
    mkdir -p "$TEST_ROOT/bin" "$TEST_ROOT/state"
    cat > "$TEST_ROOT/bin/date" << 'SH'
#!/bin/bash
echo "unexpected date fork" >&2
exit 99
SH
    chmod +x "$TEST_ROOT/bin/date"

    run env PATH="$TEST_ROOT/bin:$PATH" MOLE_STATE_DIR="$TEST_ROOT/state" \
        _MOLE_OPLOG_RUN_ID="run-zerofork" /bin/bash --noprofile --norc -c '
        set -euo pipefail
        source "'"$REPO"'/lib/core/log.sh"
        log_operation "clean" "REMOVED" "/tmp/plain.txt" "1.2MB"
        log_operation "clean" "REMOVED" $'\''/tmp/a\nb\tc\x01d'\'' "(nested)"
    '
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$TEST_ROOT/state/operations.log" ]
    grep -Fq '] [clean run=run-zerofork] REMOVED /tmp/plain.txt (1.2MB)' "$TEST_ROOT/state/operations.log"
    grep -Fq '] [clean run=run-zerofork] REMOVED /tmp/a\nb\tc\x01d ([nested])' "$TEST_ROOT/state/operations.log"
}

@test "mole_escape_log_value_into matches mole_escape_log_value on control bytes" {
    run env MOLE_STATE_DIR="$TEST_ROOT/state" /bin/bash --noprofile --norc -c '
        set -euo pipefail
        source "'"$REPO"'/lib/core/log.sh"
        for sample in "plain" "a\\b" $'\''x\ny\tz\r\x07'\'' ; do
            got_into=""
            mole_escape_log_value_into got_into "$sample"
            got_fn=$(mole_escape_log_value "$sample")
            [[ "$got_into" == "$got_fn" ]] || { echo "mismatch: [$got_into] vs [$got_fn]"; exit 1; }
        done
    '
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
