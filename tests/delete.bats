#!/usr/bin/env bats

load helpers

@test "a Trash move counts only when the helper says ok" {
    mkdir -p "$TEST_ROOT/fake/bin"
    printf '#!/bin/bash\necho garbage\n' > "$TEST_ROOT/fake/bin/trash-go"
    chmod +x "$TEST_ROOT/fake/bin/trash-go"
    echo x > "$HOME/file"
    mole_run core 'SCRIPT_DIR="'"$TEST_ROOT"'/fake"; rc=0; mole_trash test "$HOME/file" || rc=$?; echo "rc=$rc moved=$MOLE_TRASH_MOVED"'
    [[ "$output" == *"rc=1 moved=0"* ]]
}

@test "a helper that cannot run is a failure, not a move" {
    mkdir -p "$TEST_ROOT/fake/bin"
    printf 'not an executable format' > "$TEST_ROOT/fake/bin/trash-go"
    chmod +x "$TEST_ROOT/fake/bin/trash-go"
    echo x > "$HOME/file"
    mole_run core 'SCRIPT_DIR="'"$TEST_ROOT"'/fake"; rc=0; mole_trash test "$HOME/file" || rc=$?; echo "rc=$rc moved=$MOLE_TRASH_MOVED"'
    [[ "$output" == *"rc=1 moved=0"* ]]
    [ -f "$HOME/file" ]
}

@test "the real helper moves to the XDG Trash with a trashinfo" {
    [ -x "$REPO/bin/trash-go" ] || skip "bin/trash-go not built"
    echo x > "$HOME/file one"
    mole_run core 'mole_trash test "$HOME/file one"; echo "moved=$MOLE_TRASH_MOVED"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"moved=1"* ]]
    [ ! -e "$HOME/file one" ]
    [ -f "$HOME/.local/share/Trash/files/file one" ]
    grep -q '^Path=.*/file%20one$' "$HOME/.local/share/Trash/info/file one.trashinfo"
}

@test "a path below a symlinked folder is refused" {
    mkdir -p "$TEST_ROOT/elsewhere"
    echo x > "$TEST_ROOT/elsewhere/file"
    ln -s "$TEST_ROOT/elsewhere" "$HOME/link"
    mole_run core 'rc=0; mole_trash test "$HOME/link/file" || rc=$?; echo "rc=$rc"'
    [[ "$output" == *"rc=1"* ]]
    [ -f "$TEST_ROOT/elsewhere/file" ]
}

@test "protected homes and XDG roots are refused" {
    mkdir -p "$HOME/.ssh" "$HOME/.config" "$HOME/.var/app"
    mole_run core '
        for p in "$HOME" "$HOME/.ssh" "$HOME/.config" "$HOME/.var/app" "$HOME/.local/share/Trash"; do
            mole_is_protected_path "$p" || { echo "not protected: $p"; exit 1; }
        done; echo ok'
    [ "$output" = "ok" ]
}

@test "a home under /var/home keeps only its own protected folders" {
    # Only path strings are judged, so the home need not exist.
    export HOME=/var/home/u
    mole_run core '
        for p in "$HOME/.cache/pip" "$HOME/.var/app/org.example.App" "$HOME/Projects/web/node_modules"; do
            mole_is_protected_path "$p" && { echo "protected: $p"; exit 1; }
        done
        for p in "$HOME" "$HOME/" "$HOME/.ssh/id" "$HOME/.var/app" "$MOLE_CACHE_HOME" /var /var/home \
            /var/home/other/file /var/home/u2/file /var/lib/dpkg "$HOME/../other/file"; do
            mole_is_protected_path "$p" || { echo "not protected: $p"; exit 1; }
        done; echo ok'
    [ "$output" = "ok" ]
}

@test "a cache child on another device (a mount point) is never removed" {
    mkdir -p "$HOME/.cache/tool/mnt/inside" "$HOME/.cache/tool/plain"
    real_stat="$(command -v stat)"
    fake_command stat 'if [[ "${!#}" == */mnt ]]; then echo 99; else exec '"$real_stat"' "$@"; fi'
    mole_run core '
        rc=0; mole_remove_cache "$HOME/.cache/tool/mnt" "$HOME/.cache/tool" || rc=$?; echo "mnt=$rc"
        rc=0; mole_remove_cache "$HOME/.cache/tool/plain" "$HOME/.cache/tool" || rc=$?; echo "plain=$rc"'
    [[ "$output" == *"mnt=1"* ]]
    [[ "$output" == *"plain=0"* ]]
    [ -d "$HOME/.cache/tool/mnt/inside" ]
    [ ! -e "$HOME/.cache/tool/plain" ]
}

# One mountinfo row with $1 as its mount point, escaped as the kernel writes it.
mount_row() {
    local mp="$1"
    mp=${mp//\\/\\134}
    mp=${mp// /\\040}
    printf '41 1 259:2 /victim %s rw,relatime shared:1 - ext4 /dev/nvme0n1p2 rw\n' "$mp"
}

@test "a cache child holding a bind mount from the same filesystem is never removed or counted" {
    local tool="$HOME/.cache/tool" phys
    mkdir -p "$tool/deep/a/sub" "$tool/at" "$tool/sub" "$tool/deep2" "$tool/my cache/x" "$tool/plain"
    phys="$(readlink -f -- "$tool")"
    {
        mount_row /
        mount_row "$phys/deep/a/sub"
        mount_row "$phys/at"
        mount_row "$phys/my cache/x"
        mount_row "/elsewhere/sub"
    } > "$TEST_ROOT/mountinfo"
    mole_run core '_MOLE_MOUNTINFO="'"$TEST_ROOT"'/mountinfo"
        for c in deep at sub deep2 "my cache" plain; do
            mole_cache_child_ok "'"$tool"'/$c" "'"$tool"'" && ok=yes || ok=no
            rc=0; mole_remove_cache "'"$tool"'/$c" "'"$tool"'" || rc=$?
            echo "$c ok=$ok rc=$rc"
        done'
    [ "$status" -eq 0 ]
    # A mount deep inside, at the child itself, or in a name with a space.
    [[ "$output" == *"deep ok=no rc=1"* ]]
    [[ "$output" == *"at ok=no rc=1"* ]]
    [[ "$output" == *"my cache ok=no rc=1"* ]]
    [ -d "$tool/deep/a/sub" ] && [ -d "$tool/at" ] && [ -d "$tool/my cache/x" ]
    # Same last name as a mount elsewhere, or a name that only starts the same.
    [[ "$output" == *"sub ok=yes rc=0"* ]]
    [[ "$output" == *"deep2 ok=yes rc=0"* ]]
    [[ "$output" == *"plain ok=yes rc=0"* ]]
    [ ! -e "$tool/sub" ] && [ ! -e "$tool/deep2" ] && [ ! -e "$tool/plain" ]
}

@test "an unreadable mount table refuses every cache child" {
    mkdir -p "$HOME/.cache/tool/plain"
    mole_run core '_MOLE_MOUNTINFO="'"$TEST_ROOT"'/no-such-mountinfo"
        rc=0; mole_remove_cache "$HOME/.cache/tool/plain" "$HOME/.cache/tool" || rc=$?; echo "rc=$rc"'
    [ "$output" = "rc=1" ]
    [ -d "$HOME/.cache/tool/plain" ]
}

@test "mount paths escape a backslash byte by byte, even in a multibyte locale" {
    # In GBK, 0x5C can be the second byte of a character; the kernel still
    # writes it as \134, so a locale-aware replace would miss the mount.
    mkdir -p "$TEST_ROOT/loc"
    localedef -i zh_CN -f GBK "$TEST_ROOT/loc/zh_CN.GBK" > /dev/null 2>&1 || skip "cannot build a GBK locale here"
    export LOCPATH="$TEST_ROOT/loc"
    mole_run core 'LC_ALL=zh_CN.GBK; s=$'"'"'\xb5\x5c'"'"'; echo "chars=${#s}"
        v=""; _mole_escape_mount v $'"'"'/x/\xb5\x5cy'"'"'; printf "%s\n" "$v"'
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "chars=1" ] || skip "GBK locale did not load"
    [ "${lines[1]}" = $'/x/\xb5\\134y' ]
}

@test "removal reads the mount table again, whatever snapshot the sizing pass held" {
    local tool="$HOME/.cache/tool" phys
    mkdir -p "$tool/bound/sub" "$tool/plain"
    phys="$(readlink -f -- "$tool")"
    { mount_row /; mount_row "$phys/bound/sub"; } > "$TEST_ROOT/mountinfo"
    mount_row / > "$TEST_ROOT/stale"
    mole_run core '_MOLE_MOUNTINFO="'"$TEST_ROOT"'/stale"
        mole_mount_snapshot "'"$tool"'" || echo snapshot-failed
        _MOLE_MOUNTINFO="'"$TEST_ROOT"'/mountinfo"
        mole_cache_child_ok "'"$tool"'/bound" "'"$tool"'" && echo sized=yes || echo sized=no
        rc=0; mole_remove_cache "'"$tool"'/bound" "'"$tool"'" || rc=$?; echo "removed-rc=$rc"'
    [[ "$output" == *"sized=yes"* ]]
    [[ "$output" == *"removed-rc=1"* ]]
    [ -d "$tool/bound/sub" ]
}

@test "removing the next cache child resolves no path and reads no mount table with awk" {
    local tool="$HOME/.cache/tool"
    mkdir -p "$tool/first" "$tool/second" "$tool/"$'two\nlines'
    mole_run core 'tool="$HOME/.cache/tool"; _MOLE_MOUNTINFO="'"$TEST_ROOT"'/mountinfo"
        echo "41 1 259:2 / / rw - ext4 /dev/vda1 rw" > "$_MOLE_MOUNTINFO"
        mole_remove_cache "$tool/first" "$tool"
        readlink() { echo readlink >> "$HOME/ran"; command readlink "$@"; }
        awk() { echo awk >> "$HOME/ran"; command awk "$@"; }
        for c in "$tool"/*; do mole_remove_cache "$c" "$tool" && echo removed; done'
    [ "$status" -eq 0 ]
    [ "$output" = $'removed\nremoved' ]
    [ ! -e "$HOME/ran" ]
    [ -z "$(ls -A "$tool")" ]
}

@test "a link between the home and a cache child is refused at any depth" {
    mkdir -p "$HOME/real/tool/child"
    ln -s real "$HOME/link"
    mkdir -p "$HOME/deep"
    ln -s ../real "$HOME/deep/link"
    mole_run core 'for d in link deep/link real; do
            mole_cache_child_ok "$HOME/$d/tool/child" "$HOME/$d/tool" && echo "$d=ok" || echo "$d=refused"
        done'
    [ "$status" -eq 0 ]
    [ "$output" = $'link=refused\ndeep/link=refused\nreal=ok' ]
}

@test "a doubled slash in the path of a cache child is refused" {
    mkdir -p "$HOME/.cache/tool/child"
    mount_row / > "$TEST_ROOT/mountinfo"
    mole_run core '_MOLE_MOUNTINFO="'"$TEST_ROOT"'/mountinfo"; tool="$HOME/.cache/tool"
        check() { mole_cache_child_ok "$1" "$2" && echo ok || echo refused; }
        check "$tool/child" "$tool"
        check "$tool//child" "$tool"
        check "$HOME/.cache//tool/child" "$HOME/.cache//tool"
        check "$HOME//.cache/tool/child" "$HOME//.cache/tool"'
    [ "$status" -eq 0 ]
    [ "$output" = $'ok\nrefused\nrefused\nrefused' ]
}

@test "a mount table that is empty, cut or fails to read refuses a cache child" {
    mkdir -p "$HOME/.cache/tool/child" "$TEST_ROOT/unreadable"
    : > "$TEST_ROOT/empty"
    mount_row / > "$TEST_ROOT/table"
    { mount_row /; printf '\0'; mount_row /boot; } > "$TEST_ROOT/cut"
    mole_run core 'awk() { return 1; }
        for t in empty unreadable cut table; do
            _MOLE_MOUNTINFO="'"$TEST_ROOT"'/$t"
            mole_cache_child_ok "$HOME/.cache/tool/child" "$HOME/.cache/tool" && echo "$t=ok" || echo "$t=refused"
        done'
    [ "$status" -eq 0 ]
    [ "$output" = $'empty=refused\nunreadable=refused\ncut=refused\ntable=ok' ]
}

@test "a home that moves during the run is resolved again for every child" {
    mkdir -p "$TEST_ROOT/one/.cache/tool/child" "$TEST_ROOT/two/.cache/tool/child"
    ln -s one "$TEST_ROOT/home-link"
    local real
    real=$(readlink -f -- "$TEST_ROOT")
    { mount_row /; mount_row "$real/two/.cache/tool/child"; mount_row "$real/moved/.cache/tool/child"; } > "$TEST_ROOT/mountinfo"
    mole_run core '_MOLE_MOUNTINFO="'"$TEST_ROOT"'/mountinfo"; root="'"$TEST_ROOT"'"
        check() { mole_cache_child_ok "$HOME/.cache/tool/child" "$HOME/.cache/tool" && echo "$1=ok" || echo "$1=refused"; }
        HOME="$root/home-link"
        check link
        ln -sfn two "$HOME"
        check relinked
        HOME="$root/one"
        check plain
        mv "$root/one" "$root/moved"
        ln -s moved "$root/one"
        check moved'
    [ "$status" -eq 0 ]
    [ "$output" = $'link=ok\nrelinked=refused\nplain=ok\nmoved=refused' ]
}

@test "under a snapshot a cache child is checked without starting a process" {
    local tool="$HOME/.cache/tool"
    mkdir -p "$tool/plain" "$tool/my cache " "$tool/a]b" "$tool/\$(x)" "$tool/"$'two\nlines'
    mole_run core 'tool="$HOME/.cache/tool"
        mole_mount_snapshot "$tool" || echo snapshot-failed
        PATH=/nonexistent
        for c in "$tool"/*; do mole_cache_child_ok "$c" "$tool" && echo ok || echo "refused $c"; done'
    [ "$status" -eq 0 ]
    [ "$output" = $'ok\nok\nok\nok\nok' ]
}

@test "under a snapshot a cache child on another device is still refused" {
    # A btrfs subvolume has its own device and no row in the mount table.
    mkdir -p "$HOME/.cache/tool/subvol" "$HOME/.cache/tool/plain"
    fake_other_device subvol
    mole_run core 'tool="$HOME/.cache/tool"
        mole_mount_snapshot "$tool" || echo snapshot-failed
        for c in subvol plain; do mole_cache_child_ok "$tool/$c" "$tool" && echo "$c=ok" || echo "$c=refused"; done'
    [ "$status" -eq 0 ]
    [ "$output" = $'subvol=refused\nplain=ok' ]
}

@test "a clean rule's dry run leaves a child holding a bind mount out of its count" {
    local tool="$HOME/.cache/tool" phys
    mkdir -p "$tool/bound/sub" "$tool/plain"
    head -c 65536 /dev/zero > "$tool/bound/sub/blob"
    head -c 65536 /dev/zero > "$tool/plain/blob"
    phys="$(readlink -f -- "$tool")"
    { mount_row /; mount_row "$phys/bound/sub"; } > "$TEST_ROOT/mountinfo"
    mole_run clean '_MOLE_MOUNTINFO="'"$TEST_ROOT"'/mountinfo"; DRY_RUN=true
        group_begin Tool; clean_rule_collect "Tool cache" "'"$tool"'" ""; echo "count=$G_COUNT"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"count=1"* ]]
}

@test "a real same-filesystem bind mount inside a cache child keeps the bound folder's files" {
    command -v unshare > /dev/null 2>&1 || skip "unshare not installed"
    unshare -rm true 2> /dev/null || skip "unprivileged user and mount namespaces are not available"
    mkdir -p "$HOME/victim" "$HOME/.cache/tool/child/sub" "$TEST_ROOT/state"
    echo keep > "$HOME/victim/precious"
    echo junk > "$HOME/.cache/tool/child/junk"
    cat > "$TEST_ROOT/inside.sh" << 'EOF'
SCRIPT_DIR="$MOLE_TEST_REPO"
source "$MOLE_TEST_REPO/lib/core/common.sh"
rc=0; mole_remove_cache "$HOME/.cache/tool/child" "$HOME/.cache/tool" || rc=$?; echo "rc=$rc"
EOF
    # Mounting needs the namespace's root; Mole refuses root, so the removal
    # runs in a nested namespace mapped back to the test user's own uid.
    run env XDG_STATE_HOME="$TEST_ROOT/state" unshare -rm bash -c '
        mount --bind "$HOME/victim" "$HOME/.cache/tool/child/sub" || exit 90
        exec unshare -U --map-user='"$(id -u)"' --map-group='"$(id -g)"' bash "'"$TEST_ROOT"'/inside.sh"'
    [ "$status" -ne 90 ] || skip "bind mount not permitted here"
    [ "$status" -eq 0 ]
    [ "$output" = "rc=1" ]
    [ -f "$HOME/victim/precious" ]
    [ -f "$HOME/.cache/tool/child/junk" ]
}

@test "mole_ascii_lowercase lowers ASCII only, under any locale, and runs no program" {
    mole_run core 'PATH=/nonexistent; LC_ALL=C.UTF-8; v=""; mole_ascii_lowercase v "ÄbC Org.Gnome-X"; printf "[%s]\n" "$v"
        mole_ascii_lowercase v "$(printf "ABC\n\n")"; printf "[%s]\n" "$v"
        mole_ascii_lowercase v ""; printf "[%s]\n" "$v"
        s="Ä"; echo "chars=${#s}"'
    [ "$status" -eq 0 ]
    # The caller's locale is back once the function returns.
    [ "${lines[3]}" = "chars=1" ]
    [ "${lines[0]}" = "[Äbc org.gnome-x]" ]
    [ "${lines[1]}" = "[abc]" ]
    [ "${lines[2]}" = "[]" ]
}

@test "mole_display_path abbreviates HOME only at a path boundary and ignores empty HOME" {
    mole_run core '
        HOME=/home/test
        printf "%s|" "$(mole_display_path /home/test)" "$(mole_display_path /home/test/a)" \
            "$(mole_display_path /home/tester/a)" "$(mole_display_path /opt/home/test)"
        HOME=/home/test/
        printf "%s|" "$(mole_display_path /home/test)" "$(mole_display_path /home/test/a)"
        HOME=""
        printf "%s|" "$(mole_display_path /etc/hosts)" "$(mole_display_path "")"
        HOME=/
        printf "%s|" "$(mole_display_path /etc/hosts)"
    '
    [ "$status" -eq 0 ]
    [ "$output" = '~|~/a|/home/tester/a|/opt/home/test|~|~/a|/etc/hosts||/etc/hosts|' ]
}

@test "bytes_to_human steps up a unit when rounding reaches 1000 of the smaller one" {
    mole_run core '
        for b in 999499 999500 999999 999949999 999950000 999999999 1000000000; do
            printf "%s|" "$(bytes_to_human "$b")"
        done
    '
    [ "$status" -eq 0 ]
    [ "$output" = '999KB|1.0MB|1.0MB|999.9MB|1.00GB|1.00GB|1.00GB|' ]
}

@test "mole_app_cache_path_ok keeps Coursier and PDM caches out of app cache sweeps" {
    mole_run core '
        for rel in coursier coursier/v1 pdm pdm/packages pdm/plugins; do
            mole_app_cache_path_ok "$rel" && { echo "accepted:$rel"; exit 1; }
        done
        echo ok
    '
    [ "$status" -eq 0 ]
    [ "$output" = "ok" ]
}

@test "mole_is_protected_path blocks Chromium extension stores and Service Worker script/database dirs" {
    mole_run core '
        for p in \
            "$HOME/.config/google-chrome/Default/Service Worker/ScriptCache" \
            "$HOME/.config/google-chrome/Default/Service Worker/Database/000003.log" \
            "$HOME/.config/google-chrome/Default/Local Extension Settings/ext1" \
            "$HOME/.config/google-chrome/Default/Sync Extension Settings" \
            "$HOME/.config/google-chrome/Default/Managed Extension Settings" \
            "$HOME/.config/google-chrome/Default/Extension State/x" \
            "$HOME/.config/google-chrome/Default/Extension Rules" \
            "$HOME/.config/google-chrome/Default/Extension Scripts"; do
            mole_is_protected_path "$p" || { echo "unprotected:$p"; exit 1; }
        done
        echo ok
    '
    [ "$status" -eq 0 ]
    [ "$output" = "ok" ]
}

@test "mole_is_protected_path property matrix blocks trailing slashes, traversal, and AI/cloud stores" {
    mole_run core '
        for p in \
            "" \
            "relative/path" \
            "/" \
            "//etc/passwd" \
            "/etc/." \
            "/etc/../etc/shadow" \
            "$HOME/" \
            "$HOME/.local/" \
            "$HOME/.var/" \
            "$HOME/.var/app/" \
            "$MOLE_CONFIG_HOME/" \
            "$MOLE_DATA_HOME/" \
            "$MOLE_CACHE_HOME/" \
            "$MOLE_STATE_HOME/" \
            "$MOLE_TRASH_DIR/" \
            "$HOME/.aws" \
            "$HOME/.aws/credentials" \
            "$HOME/.kube" \
            "$HOME/.kube/config" \
            "$HOME/.claude" \
            "$HOME/.claude/skills/my-skill" \
            "$HOME/.claude/plans/p.md" \
            "$HOME/.claude/projects/proj" \
            "$HOME/.codex" \
            "$HOME/.codex/sessions/s1" \
            "$HOME/.codex/auth.json"; do
            mole_is_protected_path "$p" || { echo "unprotected:$p"; exit 1; }
        done
        # Cleanable paths that stay outside protected stores.
        for okp in \
            "$HOME/.kube/cache/discovery" \
            "$HOME/.kube/cache/http" \
            "$HOME/.claude/worktrees/wt1" \
            "$HOME/.codex/worktrees/wt1" \
            "$HOME/.cache/chromium/Cache"; do
            mole_is_protected_path "$okp" && { echo "overprotected:$okp"; exit 1; }
        done
        echo ok
    '
    [ "$status" -eq 0 ]
    [ "$output" = "ok" ]
}

@test "a HOME elsewhere under /var, or /var/home itself, opens nothing" {
    for h in /var /var/ /var/home /var/home/ /var/home// /var/lib/svc /var/homes/u /var/home/. /var/home/.. /var/home/u/..; do
        HOME="$h" mole_run core '
            for p in "${HOME%/}/x" "$HOME/x" /var/lib/x /var/log/x /var/home/other/x; do
                mole_is_protected_path "$p" || { echo "unprotected:$p"; exit 1; }
            done
            echo ok'
        [ "$output" = "ok" ] || { echo "HOME=$h: $output"; return 1; }
    done
}

@test "the default folders stay protected when XDG names the home's other spelling" {
    # Fedora Atomic: HOME is /var/home/u while a profile may export /home/u.
    HOME=/var/home/u XDG_CONFIG_HOME=/home/u/.config XDG_CACHE_HOME=/home/u/.cache \
        XDG_DATA_HOME=/home/u/.local/share XDG_STATE_HOME=/home/u/.local/state mole_run core '
        for p in .config .cache .local/share .local/state .local/share/Trash .local/share/keyrings/login.keyring; do
            mole_is_protected_path "$HOME/$p" || { echo "unprotected:$p"; exit 1; }
        done
        echo ok'
    [ "$output" = "ok" ]
}
