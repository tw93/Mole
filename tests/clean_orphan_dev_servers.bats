#!/usr/bin/env bats

load helpers/common

# Orphaned dev servers are a report-only review: a row needs ppid 1, the
# current uid, a known dev-server command and an abandoned working folder.
# Mole never signals any of them.

setup_file() {
    mole_test_setup_home orphan-dev-servers
    mkdir -p "$HOME"
}

teardown_file() {
    mole_test_teardown_home
}

# ps rows (pid ppid uid etime rss command), with UID filled in at run time:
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
make_fixtures() {
    mkdir -p "$HOME/.t3/worktrees/app/feat-x" "$HOME/proj" "$HOME/recreated"
    cat > "$HOME/ps.txt" <<'ROWS'
  701     1 UID 01-02:00:00  512000 node /x/node_modules/.bin/vite --port 5173
  702     1 UID 02-00:10:00   20480 /usr/bin/python3 -m http.server 8000
  703     1 UID    03:00:00   40960 /opt/homebrew/bin/tilt up
  704     1 UID 01-00:00:00   10240 /private/var/folders/ab/T/go-build123/b001/exe/main
  705     1 UID 01-05:00:00 6291456 /sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64 -avd Pixel -no-window
  710     1 UID 05-00:00:00  204800 node /p/node_modules/.bin/vite
  711   777 UID 05-00:00:00  204800 node /p/node_modules/.bin/vite
  712     1 0   05-00:00:00  204800 node /p/node_modules/.bin/vite
  713     1 UID       05:00  204800 node /p/node_modules/.bin/vite
  714     1 UID 05-00:00:00   10240 adb -L tcp:5037 fork-server server --reply-fd 4
  715     1 UID 05-00:00:00  204800 node /q/node_modules/.bin/vite
ROWS
    local worktree_inode recreated_inode proj_inode tmp_inode
    worktree_inode=$(/usr/bin/stat -f %i "$HOME/.t3/worktrees/app/feat-x")
    recreated_inode=$(/usr/bin/stat -f %i "$HOME/recreated")
    proj_inode=$(/usr/bin/stat -f %i "$HOME/proj")
    tmp_inode=$(/usr/bin/stat -f %i /private/tmp)
    cat > "$HOME/lsof.txt" <<LSOF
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

run_report() {
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        TRACE="$HOME/kill.trace" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
ps() { sed "s/ UID / $(id -u) /" "$HOME/ps.txt"; }
lsof() {
    [[ "$*" == "-a -d cwd -p 701,702,703,704,705,710,715 -Fpin" ]] || { echo "unexpected lsof $*" >&2; return 99; }
    cat "$HOME/lsof.txt"
    return 1
}
kill() { printf 'KILL %s\n' "$*" >> "$TRACE"; }
is_ansi_supported() { return 1; }
note_activity() { :; }
report_orphan_dev_servers
EOF
}

@test "report_orphan_dev_servers lists only abandoned dev servers and signals nothing" {
    make_fixtures
    run_report
    [ "$status" -eq 0 ]
    [[ "$output" == *"Orphaned vite"*"pid 701 · 1d · agent worktree"* ]] || return 1
    [[ "$output" == *"Orphaned http.server"*"pid 702 · 2d · folder deleted"* ]] || return 1
    [[ "$output" == *"Orphaned tilt up"*"pid 703 · 3h · folder deleted"* ]] || return 1
    [[ "$output" == *"Orphaned go run"*"pid 704 · 1d · temp build"* ]] || return 1
    [[ "$output" == *"Orphaned headless emulator"*"6.44GB"*"pid 705 · 1d · temp folder"* ]] || return 1
    for kept in 710 711 712 713 714 715; do
        [[ "$output" != *"pid $kept "* ]] || return 1
    done
    [ ! -e "$HOME/kill.trace" ]
}

@test "report_orphan_dev_servers prints nothing when ps finds no candidate" {
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
ps() { printf '  1     0 0 10-00:00:00 1024 /sbin/launchd\n'; }
lsof() { echo "lsof must not run" >&2; return 99; }
report_orphan_dev_servers
EOF
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "report_orphan_dev_servers keeps a ps timeout or signal status" {
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { return 130; }
rc=0
report_orphan_dev_servers || rc=$?
echo "rc=$rc"
EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=130"* ]]
}
