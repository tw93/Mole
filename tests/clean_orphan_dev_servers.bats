#!/usr/bin/env bats

load helpers/common

# Orphaned dev servers need ppid 1, the current uid, >= 1h age, a known
# dev-server command, and an abandoned working directory ("folder deleted",
# "agent worktree", "temp folder" or "temp build"). Every candidate is a
# review row only: mo clean signals no process here (maintainer 2026-12-08),
# so dry runs and real runs print the same rows and log nothing.

setup_file() {
    mole_test_setup_home orphan-dev-servers
    mkdir -p "$HOME"
}

teardown_file() {
    mole_test_teardown_home
}

# ps rows (pid ppid uid etime rss lstart(5 fields) command), UID filled at run time:
#   701 vite in an agent worktree                 -> reported (agent worktree)
#   702 python http.server in a deleted folder    -> reported (folder deleted)
#   703 tilt up in a folder recreated at the path -> reported (folder deleted)
#   704 go run binary from an ordinary folder     -> reported (temp build)
#   705 headless emulator in /private/tmp         -> reported (temp folder)
#   710 vite in an ordinary project folder        -> kept (detached on purpose)
#   711 vite whose parent is alive                -> kept
#   712 vite of another user                      -> kept
#   713 vite started minutes ago                  -> kept
#   714 adb fork-server, ppid 1 by design         -> kept
#   715 vite with no cwd record from lsof         -> kept (unknown)
# The ordinary project folder is /usr/share rather than a folder under HOME:
# HOME lives inside the checkout, and a checkout under .claude/worktrees
# matches the agent worktree rule for every path in it.
ORDINARY_DIR=/usr/share
make_fixtures() {
    mkdir -p "$HOME/.t3/worktrees/app/feat-x" "$HOME/recreated"
    cat > "$HOME/ps.txt" << 'ROWS'
  701     1 UID 01-02:00:00  512000 Thu Dec  3 08:00:00 2026 node /x/node_modules/.bin/vite --port 5173
  702     1 UID 02-00:10:00   20480 Wed Dec  2 09:00:00 2026 /usr/bin/python3 -m http.server 8000
  703     1 UID    03:00:00   40960 Fri Dec  4 07:00:00 2026 /opt/homebrew/bin/tilt up
  704     1 UID 01-00:00:00   10240 Thu Dec  3 10:00:00 2026 /private/var/folders/ab/T/go-build123/b001/exe/main
  705     1 UID 01-05:00:00 6291456 Thu Dec  3 05:00:00 2026 /sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64 -avd Pixel -no-window
  710     1 UID 05-00:00:00  204800 Mon Nov 30 10:00:00 2026 node /p/node_modules/.bin/vite
  711   777 UID 05-00:00:00  204800 Mon Nov 30 10:00:00 2026 node /p/node_modules/.bin/vite
  712     1 0   05-00:00:00  204800 Mon Nov 30 10:00:00 2026 node /p/node_modules/.bin/vite
  713     1 UID       05:00  204800 Fri Dec  4 09:55:00 2026 node /p/node_modules/.bin/vite
  714     1 UID 05-00:00:00   10240 Mon Nov 30 10:00:00 2026 adb -L tcp:5037 fork-server server --reply-fd 4
  715     1 UID 05-00:00:00  204800 Mon Nov 30 10:00:00 2026 node /q/node_modules/.bin/vite
ROWS
    local worktree_inode recreated_inode proj_inode tmp_inode
    worktree_inode=$(/usr/bin/stat -f %i "$HOME/.t3/worktrees/app/feat-x")
    recreated_inode=$(/usr/bin/stat -f %i "$HOME/recreated")
    proj_inode=$(/usr/bin/stat -f %i "$ORDINARY_DIR")
    tmp_inode=$(/usr/bin/stat -f %i /private/tmp)
    cat > "$HOME/lsof.txt" << LSOF
p701
fcwd
i$worktree_inode
n$HOME/.t3/worktrees/app/feat-x
p702
fcwd
i12
n$HOME/gone-scratchpad
p703
fcwd
i$((recreated_inode + 1))
n$HOME/recreated
p704
fcwd
i$proj_inode
n$ORDINARY_DIR
p705
fcwd
i$tmp_inode
n/private/tmp
p710
fcwd
i$proj_inode
n$ORDINARY_DIR
LSOF
}

run_clean_orphan_servers() {
    local dry_run="$1"
    rm -f "$HOME/kill.trace" "$HOME/oplog.trace" "$HOME/sleep.trace"
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        DRY_RUN="$dry_run" TRACE="$HOME/kill.trace" OPLOG="$HOME/oplog.trace" \
        SLEEP_TRACE="$HOME/sleep.trace" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
ps() {
    local uid
    uid=$(id -u)
    sed "s/ UID / $uid /" "$HOME/ps.txt"
}
lsof() {
    if [[ "$*" == "-a -d cwd -p 701,702,703,704,705,710,715 -Fpin" ]]; then
        cat "$HOME/lsof.txt"
        return 1
    fi
    echo "unexpected lsof $*" >&2
    return 99
}
kill() {
    if [[ "${1:-}" == "-l" ]]; then
        builtin kill "$@"
        return
    fi
    printf 'KILL %s\n' "$*" >> "$TRACE"
    return 0
}
sleep() { printf 'SLEEP %s\n' "$*" >> "$SLEEP_TRACE"; }
log_operation() { printf 'OPLOG %s\n' "$*" >> "$OPLOG"; }
is_ansi_supported() { return 1; }
note_activity() { :; }
clean_dev_orphan_servers
EOF
}

assert_orphan_review_rows() {
    [[ "$output" == *"Orphaned vite"*"pid 701 · 1d · agent worktree"* ]] || return 1
    [[ "$output" == *"Orphaned http.server"*"pid 702 · 2d · folder deleted"*"~/gone-scratchpad"* ]] || return 1
    [[ "$output" == *"Orphaned tilt up"*"pid 703 · 3h · folder deleted"*"~/recreated"* ]] || return 1
    [[ "$output" == *"Orphaned go run"*"pid 704 · 1d · temp build"* ]] || return 1
    [[ "$output" == *"Orphaned headless emulator"*"6.44GB"*"pid 705 · 1d · temp folder"* ]] || return 1
    [[ "$output" != *"would stop"* ]] || return 1
    [[ "$output" != *"stopped"* ]] || return 1
    local kept
    for kept in 710 711 712 713 714 715; do
        [[ "$output" != *"pid $kept "* ]] || return 1
    done
    [ ! -e "$HOME/kill.trace" ] || { cat "$HOME/kill.trace"; return 1; }
    [ ! -e "$HOME/sleep.trace" ] || { cat "$HOME/sleep.trace"; return 1; }
    [ ! -e "$HOME/oplog.trace" ] || { cat "$HOME/oplog.trace"; return 1; }
}

@test "clean_dev_orphan_servers reports every abandoned server, folder-deleted ones included, in a dry run" {
    make_fixtures
    run_clean_orphan_servers true
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    assert_orphan_review_rows || { echo "$output"; return 1; }
}

@test "clean_dev_orphan_servers signals no process and logs nothing in a real run" {
    make_fixtures
    run_clean_orphan_servers false
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    assert_orphan_review_rows || { echo "$output"; return 1; }
}

@test "_orphan_dev_server_cwd_reason never treats Permission denied as folder deleted" {
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
STAT_BSD="fake_stat"
fake_stat() {
    echo "stat: $3: stat: Permission denied" >&2
    return 1
}
if _orphan_dev_server_cwd_reason "$HOME/Documents/private-app" "123" "vite"; then
    echo "UNEXPECTED_MATCH"
    exit 1
fi
echo "KEPT_ON_EPERM"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"KEPT_ON_EPERM"* ]]
}

@test "clean_dev_orphan_servers prints nothing when ps finds no candidate" {
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
ps() { printf '  1     0 0 10-00:00:00 1024 Mon Nov 20 00:00:00 2026 /sbin/launchd\n'; }
lsof() { echo "lsof must not run" >&2; return 99; }
clean_dev_orphan_servers
EOF
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "_orphan_dev_server_cwd_reason bounds stat and reads a timeout as unknown, keeping a signal" {
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
# A dead network mount hangs stat; the bounded call reports 124 or a signal.
run_with_timeout() {
    [[ "$2" == "$STAT_BSD" ]] || return 99
    return "$STAT_RC"
}
for STAT_RC in 124 130; do
    rc=0
    reason=$(_orphan_dev_server_cwd_reason "$HOME/never-created" "" "vite") || rc=$?
    printf 'STAT_RC=%s RC=%s REASON=[%s]\n' "$STAT_RC" "$rc" "$reason"
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"STAT_RC=124 RC=1 REASON=[]"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"STAT_RC=130 RC=130 REASON=[]"* ]] || { echo "$output"; return 1; }
}

@test "_orphan_dev_server_cwd_reason never reads a missing folder under /Volumes as deleted" {
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
STAT_BSD="fake_stat"
fake_stat() {
    echo "stat: $3: stat: No such file or directory" >&2
    return 1
}
# An unmounted share answers ENOENT just like a deleted folder.
rc=0
reason=$(_orphan_dev_server_cwd_reason "/Volumes/share/app" "123" "vite") || rc=$?
printf 'VOLUMES RC=%s REASON=[%s]\n' "$rc" "$reason"
# The same answer outside /Volumes still means the folder was deleted.
rc=0
reason=$(_orphan_dev_server_cwd_reason "$HOME/gone" "123" "vite") || rc=$?
printf 'HOME RC=%s REASON=[%s]\n' "$rc" "$reason"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"VOLUMES RC=1 REASON=[]"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"HOME RC=0 REASON=[folder deleted]"* ]] || { echo "$output"; return 1; }
}

@test "clean_dev_orphan_servers keeps a signal status from ps" {
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { return 130; }
rc=0
clean_dev_orphan_servers || rc=$?
echo "rc=$rc"
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=130"* ]]
}

# $1 = which probe the stub run_with_timeout fails (ps or lsof), $2 = its status.
run_orphan_step_then_later_step() {
    make_fixtures
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        FAIL_PROBE="$1" FAIL_RC="$2" MOLE_CURRENT_COMMAND=clean \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() {
    shift
    [[ "$1" == "$FAIL_PROBE" ]] && return "$FAIL_RC"
    "$@"
}
ps() {
    local uid
    uid=$(id -u)
    sed "s/ UID / $uid /" "$HOME/ps.txt"
}
lsof() { cat "$HOME/lsof.txt"; }
kill() {
    [[ "${1:-}" == "-l" ]] && { builtin kill "$@"; return; }
    echo "UNEXPECTED_KILL $*"
}
is_ansi_supported() { return 1; }
note_activity() { :; }
later_step() { echo "LATER_STEP_RAN"; }
rc=0
{ _run_developer_cleanup_step clean_dev_orphan_servers &&
    _run_developer_cleanup_step later_step; } || rc=$?
printf 'RC=%s CANCEL=%s\n' "$rc" "${MOLE_CLEAN_CANCEL_STATUS:-0}"
EOF
}

@test "a ps or lsof timeout skips the orphan dev server report without cancelling later cleanup" {
    local probe
    for probe in ps lsof; do
        run_orphan_step_then_later_step "$probe" 124
        [ "$status" -eq 0 ] || { echo "$probe: $output"; return 1; }
        [[ "$output" == *"RC=0 CANCEL=0"* ]] || { echo "$probe: $output"; return 1; }
        [[ "$output" == *"LATER_STEP_RAN"* ]] || { echo "$probe: $output"; return 1; }
        [[ "$output" != *"Orphaned"* ]] || { echo "$probe: $output"; return 1; }
        [[ "$output" != *"UNEXPECTED_KILL"* ]] || { echo "$probe: $output"; return 1; }
    done
}

@test "a ps or lsof signal still cancels later cleanup" {
    local probe
    for probe in ps lsof; do
        run_orphan_step_then_later_step "$probe" 130
        [ "$status" -eq 0 ] || { echo "$probe: $output"; return 1; }
        [[ "$output" == *"RC=130 CANCEL=130"* ]] || { echo "$probe: $output"; return 1; }
        [[ "$output" != *"LATER_STEP_RAN"* ]] || { echo "$probe: $output"; return 1; }
    done
}

@test "_orphan_dev_server_unescape_lsof_path decodes hex, escapes, and preserves trailing newlines" {
    run env LC_ALL=en_US.UTF-8 HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

assert_decode() {
    local raw="$1" want="$2"
    _orphan_dev_server_unescape_lsof_path "$raw"
    if [[ "$_ORPHAN_DEV_SERVER_UNESCAPE_REPLY" != "$want" ]]; then
        printf 'MISMATCH raw=%q want=%q got=%q\n' "$raw" "$want" "$_ORPHAN_DEV_SERVER_UNESCAPE_REPLY" >&2
        return 1
    fi
}

assert_decode "/plain/ascii" "/plain/ascii"
assert_decode '/Users/me/\xe9\xa1\xb9\xe7\x9b\xae-app' "/Users/me/项目-app"
assert_decode '/Users/me/a\\b' '/Users/me/a\b'
assert_decode '/Users/me/a\\nb' '/Users/me/a\nb'
assert_decode '/Users/me/a\\x41' '/Users/me/a\x41'
assert_decode '/Users/me/a\\\xe9\xa1\xb9' '/Users/me/a\项'
assert_decode '/Users/me/a\nb' $'/Users/me/a\nb'
assert_decode '/Users/me/trail\n' $'/Users/me/trail\n'
assert_decode '/Users/me/trail\x0a' $'/Users/me/trail\n'
assert_decode '/Users/me/a\rb\tc\bd\fe' $'/Users/me/a\rb\tc\bd\fe'
assert_decode '/Users/me/bad\xZZ' '/Users/me/bad\xZZ'
assert_decode '/Users/me/trail\' '/Users/me/trail\'
[[ "${LC_ALL:-}" == "en_US.UTF-8" ]] || { echo "LC_ALL mutated: ${LC_ALL:-}"; exit 1; }
echo "UNESCAPE_OK"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"UNESCAPE_OK"* ]]
}

@test "clean_dev_orphan_servers handles lsof-escaped CJK, backslash, newline, and pipe paths" {
    # Place fake HOME inside BATS_TEST_TMPDIR (never under .claude/worktrees) so
    # live ordinary project directories match "$HOME"/* cleanly, while a sibling
    # outside fake HOME lives under /private/var/folders or /private/tmp.
    local root test_home live_cjk live_bs live_nl temp_pipe
    root=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
    test_home="$root/home"
    live_cjk="$test_home/项目-app"
    live_bs="$test_home/live\\dir"
    live_nl="$test_home/live"$'\n'"dir"
    temp_pipe="$root/pipe-temp/dir|bad"
    mkdir -p "$live_cjk" "$live_bs" "$live_nl" "$temp_pipe"

    local cjk_inode bs_inode nl_inode pipe_inode
    cjk_inode=$(/usr/bin/stat -f %i "$live_cjk")
    bs_inode=$(/usr/bin/stat -f %i "$live_bs")
    nl_inode=$(/usr/bin/stat -f %i "$live_nl")
    pipe_inode=$(/usr/bin/stat -f %i "$temp_pipe")

    cat > "$test_home/ps.txt" << 'ROWS'
  801     1 UID 02-00:00:00  102400 Wed Dec  2 09:00:00 2026 node /x/node_modules/.bin/vite --port 5173
  802     1 UID 01-00:00:00   20480 Thu Dec  3 08:00:00 2026 /usr/bin/python3 -m http.server 8001
  803     1 UID    04:00:00   40960 Fri Dec  4 06:00:00 2026 node /x/node_modules/.bin/vite --port 5174
  804     1 UID 02-00:00:00  102400 Wed Dec  2 09:00:00 2026 node /x/node_modules/.bin/vite --port 5175
  805     1 UID    02:00:00   30720 Fri Dec  4 08:00:00 2026 /usr/bin/python3 -m http.server 8002
  806     1 UID 02-00:00:00  102400 Wed Dec  2 09:00:00 2026 node /x/node_modules/.bin/vite --port 5176
  807     1 UID    05:00:00   10240 Fri Dec  4 05:00:00 2026 /usr/bin/python3 -m http.server 8003
ROWS

    cat > "$test_home/lsof.txt" << LSOF
p801
fcwd
i$cjk_inode
n$test_home/\xe9\xa1\xb9\xe7\x9b\xae-app
p802
fcwd
i99
n$test_home/\xe5\xb7\xb2\xe5\x88\xa0-app
p803
fcwd
i$pipe_inode
n$temp_pipe
p804
fcwd
i$bs_inode
n$test_home/live\\\\dir
p805
fcwd
i101
n$test_home/gone\\\\name
p806
fcwd
i$nl_inode
n$test_home/live\\ndir
p807
fcwd
i102
n$test_home/gone\\nline2
LSOF

    run env HOME="$test_home" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
ps() {
    local uid
    uid=$(id -u)
    sed "s/ UID / $uid /" "$HOME/ps.txt"
}
lsof() {
    cat "$HOME/lsof.txt"
    return 0
}
is_ansi_supported() { return 1; }
note_activity() { :; }
clean_dev_orphan_servers
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # Live servers in decoded CJK (801), literal-backslash (804), and newline (806) dirs stay unreported.
    local kept
    for kept in 801 804 806; do
        [[ "$output" != *"pid $kept "* ]] || { echo "$output"; return 1; }
    done
    # Deleted CJK directory (802) reports decoded UTF-8 path.
    [[ "$output" == *"Orphaned http.server"*"21.0MB"*"pid 802 · 1d · folder deleted"*"~/已删-app"* ]] || { echo "$output"; return 1; }
    # Pipe path in temp dir (803) keeps columns intact with accurate MB/pid and no unbound variable.
    [[ "$output" == *"Orphaned vite"*"41.9MB"*"pid 803 · 4h · temp folder"*"$temp_pipe"* ]] || { echo "$output"; return 1; }
    # Deleted literal-backslash path (805) renders literal ~/gone\name without echo -e expanding \n.
    [[ "$output" == *"Orphaned http.server"*"31.5MB"*"pid 805 · 2h · folder deleted"*"~/gone\\name"* ]] || { echo "$output"; return 1; }
    # Deleted newline path (807) renders cleanly on a single review row.
    [[ "$output" == *"Orphaned http.server"*"10.5MB"*"pid 807 · 5h · folder deleted"*"~/gone line2"* ]] || { echo "$output"; return 1; }
    [ "${#lines[@]}" -eq 4 ] || { echo "$output"; return 1; }
}

@test "clean_dev_orphan_servers treats ambiguous lsof caret escapes as unknown rather than folder deleted" {
    local root test_home live_esc sibling_caret live_esc_only live_fs_n temp_caret
    root=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
    test_home="$root/home"
    live_esc="$test_home/app"$'\x1b'"live"
    sibling_caret="$test_home/app^[live"
    live_esc_only="$test_home/solo"$'\x1b'"dir"
    live_fs_n="$test_home/ctrl"$'\x1c'"ndir"
    temp_caret="$root/caret-temp/app^[live"
    mkdir -p "$live_esc" "$sibling_caret" "$live_esc_only" "$live_fs_n" "$temp_caret"

    local esc_inode solo_inode fs_inode temp_caret_inode
    esc_inode=$(/usr/bin/stat -f %i "$live_esc")
    solo_inode=$(/usr/bin/stat -f %i "$live_esc_only")
    fs_inode=$(/usr/bin/stat -f %i "$live_fs_n")
    temp_caret_inode=$(/usr/bin/stat -f %i "$temp_caret")

    cat > "$test_home/ps.txt" << 'ROWS'
  811     1 UID 02-00:00:00  102400 Wed Dec  2 09:00:00 2026 node /x/node_modules/.bin/vite --port 5181
  812     1 UID 02-00:00:00  102400 Wed Dec  2 09:00:00 2026 node /x/node_modules/.bin/vite --port 5182
  813     1 UID 02-00:00:00  102400 Wed Dec  2 09:00:00 2026 node /x/node_modules/.bin/vite --port 5183
  814     1 UID    02:00:00   20480 Fri Dec  4 08:00:00 2026 /usr/bin/python3 -m http.server 8014
  815     1 UID    03:00:00   20480 Fri Dec  4 07:00:00 2026 node /x/node_modules/.bin/vite --port 5185
  816     1 UID    04:00:00   20480 Fri Dec  4 06:00:00 2026 node /x/node_modules/.bin/vite --port 5186
ROWS

    # 811: live dir with ESC beside sibling literal ^[ dir (stat returns sibling inode -> mismatch).
    # 812: live dir with ESC and no literal ^[ sibling (stat returns ENOENT).
    # 813: live dir with FS (0x1c) + n rendered by lsof as ^\n (raw_cwd has ^\ before unescaping).
    # 814: genuinely deleted dir with non-caret ^1 still reports folder deleted.
    # 815: caret-ambiguous temp dir without an inode record stays unknown (never reported as temp folder).
    # 816: caret-ambiguous temp dir WITH a confirmed matching inode still reports temp folder.
    cat > "$test_home/lsof.txt" << LSOF
p811
fcwd
i$esc_inode
n$test_home/app^[live
p812
fcwd
i$solo_inode
n$test_home/solo^[dir
p813
fcwd
i$fs_inode
n$test_home/ctrl^\\ndir
p814
fcwd
i999
n$test_home/gone^1
p815
fcwd
n$temp_caret
p816
fcwd
i$temp_caret_inode
n$temp_caret
LSOF

    run env HOME="$test_home" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
ps() {
    local uid
    uid=$(id -u)
    sed "s/ UID / $uid /" "$HOME/ps.txt"
}
lsof() {
    cat "$HOME/lsof.txt"
    return 0
}
is_ansi_supported() { return 1; }
note_activity() { :; }
clean_dev_orphan_servers
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local kept
    for kept in 811 812 813 815; do
        [[ "$output" != *"pid $kept "* ]] || { echo "$output"; return 1; }
    done
    [[ "$output" == *"Orphaned http.server"*"21.0MB"*"pid 814 · 2h · folder deleted"*"~/gone^1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned vite"*"21.0MB"*"pid 816 · 4h · temp folder"*"$temp_caret"* ]] || { echo "$output"; return 1; }
    [ "${#lines[@]}" -eq 2 ] || { echo "$output"; return 1; }
}
