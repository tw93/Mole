#!/usr/bin/env bats

load helpers/common

# Orphaned dev servers need ppid 1, the current uid, >= 1h age, a known
# dev-server command, and an abandoned working directory.
# - "folder deleted" (ENOENT/ENOTDIR or replaced inode) is stopped safely after
#   re-verifying pid + lstart + cwd at kill time (or previewed in dry runs).
# - "agent worktree", "temp folder", and "temp build" are report-only and never
#   signalled.

setup_file() {
    mole_test_setup_home orphan-dev-servers
    mkdir -p "$HOME"
}

teardown_file() {
    mole_test_teardown_home
}

# ps rows (pid ppid uid etime rss lstart(5 fields) command), UID filled at run time:
#   701 vite in an agent worktree                 -> reported (agent worktree), never killed
#   702 python http.server in a deleted folder    -> stopped (folder deleted)
#   703 tilt up in a folder recreated at the path -> stopped (folder deleted)
#   704 go run binary from an ordinary folder     -> reported (temp build), never killed
#   705 headless emulator in /private/tmp         -> reported (temp folder), never killed
#   710 vite in an ordinary project folder        -> kept (detached on purpose)
#   711 vite whose parent is alive                -> kept
#   712 vite of another user                      -> kept
#   713 vite started minutes ago                  -> kept
#   714 adb fork-server, ppid 1 by design         -> kept
#   715 vite with no cwd record from lsof         -> kept (unknown)
make_fixtures() {
    mkdir -p "$HOME/.t3/worktrees/app/feat-x" "$HOME/proj" "$HOME/recreated"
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
    proj_inode=$(/usr/bin/stat -f %i "$HOME/proj")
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
n$HOME/proj
p705
fcwd
i$tmp_inode
n/private/tmp
p710
fcwd
i$proj_inode
n$HOME/proj
LSOF
}

run_clean_orphan_servers() {
    local dry_run="$1"
    rm -f "$HOME/kill.trace" "$HOME/oplog.trace" "$HOME/702.exited"
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        DRY_RUN="$dry_run" TRACE="$HOME/kill.trace" OPLOG="$HOME/oplog.trace" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
ps() {
    local uid
    uid=$(id -u)
    if [[ "${1:-}" == "-p" ]]; then
        local target_pid="$2"
        # Simulate 702 exiting cleanly after SIGTERM while 703 stays alive for SIGKILL.
        if [[ "$target_pid" == "702" && -f "$HOME/702.exited" ]]; then
            return 1
        fi
        sed "s/ UID / $uid /" "$HOME/ps.txt" | awk -v p="$target_pid" '$1 == p { print }'
        return 0
    fi
    sed "s/ UID / $uid /" "$HOME/ps.txt"
}
lsof() {
    if [[ "$*" == "-a -d cwd -p 701,702,703,704,705,710,715 -Fpin" ]]; then
        cat "$HOME/lsof.txt"
        return 1
    fi
    if [[ "$*" == "-a -d cwd -p 702 -Fpin" || "$*" == "-a -d cwd -p 703 -Fpin" ]]; then
        local target_pid="${5}"
        awk -v p="p$target_pid" '$0 == p { on = 1 } /^p/ && $0 != p { on = 0 } on { print }' "$HOME/lsof.txt"
        return 0
    fi
    echo "unexpected lsof $*" >&2
    return 99
}
kill() {
    printf 'KILL %s\n' "$*" >> "$TRACE"
    if [[ "$*" == "-TERM 702" ]]; then
        : > "$HOME/702.exited"
    fi
    return 0
}
sleep() { :; }
log_operation() { printf 'OPLOG %s\n' "$*" >> "$OPLOG"; }
is_ansi_supported() { return 1; }
note_activity() { :; }
clean_dev_orphan_servers
EOF
}

@test "clean_dev_orphan_servers previews deleted-folder stops and reports other abandoned servers in dry run" {
    make_fixtures
    run_clean_orphan_servers true
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned dev servers · would stop 2 processes"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned vite"*"pid 701 · 1d · agent worktree"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned go run"*"pid 704 · 1d · temp build"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned headless emulator"*"6.44GB"*"pid 705 · 1d · temp folder"* ]] || { echo "$output"; return 1; }
    for kept in 710 711 712 713 714 715; do
        [[ "$output" != *"pid $kept "* ]] || { echo "$output"; return 1; }
    done
    [ ! -e "$HOME/kill.trace" ]
}

@test "clean_dev_orphan_servers stops only folder-deleted servers with TERM-then-KILL and reports others" {
    make_fixtures
    run_clean_orphan_servers false
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned dev servers · stopped 2 processes"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned vite"*"pid 701 · 1d · agent worktree"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned go run"*"pid 704 · 1d · temp build"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Orphaned headless emulator"*"6.44GB"*"pid 705 · 1d · temp folder"* ]] || { echo "$output"; return 1; }
    [ -f "$HOME/kill.trace" ]
    grep -qFx "KILL -TERM 702" "$HOME/kill.trace"
    grep -qFx "KILL -TERM 703" "$HOME/kill.trace"
    ! grep -qFx "KILL -9 702" "$HOME/kill.trace" || return 1
    grep -qFx "KILL -9 703" "$HOME/kill.trace"
    for not_killed in 701 704 705 710 711 712 713 714 715; do
        ! grep -q " $not_killed$" "$HOME/kill.trace" || return 1
    done
    grep -q "OPLOG clean REMOVED pid:702:http.server orphaned dev server (folder deleted)" "$HOME/oplog.trace"
    grep -q "OPLOG clean REMOVED pid:703:tilt up orphaned dev server (folder deleted)" "$HOME/oplog.trace"
}

@test "clean_dev_orphan_servers skips signalling when lstart changes before kill recheck" {
    make_fixtures
    rm -f "$HOME/kill.trace"
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        DRY_RUN=false TRACE="$HOME/kill.trace" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
ps() {
    local uid
    uid=$(id -u)
    if [[ "${1:-}" == "-p" ]]; then
        printf '  702     1 %s 02-00:10:00 20480 Fri Dec  4 11:11:11 2026 /usr/bin/python3 -m http.server 8000\n' "$uid"
        return 0
    fi
    printf '  702     1 %s 02-00:10:00 20480 Wed Dec  2 09:00:00 2026 /usr/bin/python3 -m http.server 8000\n' "$uid"
}
lsof() {
    printf 'p702\nfcwd\ni12\nn%s/gone-scratchpad\n' "$HOME"
}
kill() { printf 'KILL %s\n' "$*" >> "$TRACE"; }
is_ansi_supported() { return 1; }
note_activity() { :; }
clean_dev_orphan_servers
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$HOME/kill.trace" ]
    [[ "$output" != *"stopped"* ]]
}

@test "_orphan_dev_server_cwd_reason never treats Permission denied as folder deleted" {
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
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

@test "clean_dev_orphan_servers keeps a ps timeout or signal status" {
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
