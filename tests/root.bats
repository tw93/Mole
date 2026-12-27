# What root signed in as itself may do. These run as root against the real
# /root, so only inside a throwaway container: MOLE_ROOT_TESTS=1 bats tests/root.bats
# (CI: test.yml, after the ordinary suite).

REPO="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"

setup() {
    [[ "${MOLE_ROOT_TESTS:-}" == 1 && "$EUID" -eq 0 ]] || skip "needs root in a throwaway container"
    export HOME=/root
    unset XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME SUDO_UID SUDO_USER PKEXEC_UID DOAS_USER
    MODE=$(stat -c %a /root)
    chmod 700 /root
    OUT=$(mktemp -d /var/tmp/mole-root.XXXXXX)
    mkdir -p "$OUT/bin"
}

teardown() {
    [[ -n "${OUT:-}" ]] || return 0
    chmod "$MODE" /root
    [[ ! -L /root/.cache ]] || rm /root/.cache
    [[ ! -d "$OUT/root-cache" ]] || mv "$OUT/root-cache" /root/.cache
    rm -rf -- "$OUT" /srv/mole-root-test /root/mole-root-test /root/.cache/pip /root/.config/mole /root/www/mole-root-test
}

old_target() {
    mkdir -p "$1/target/debug"
    echo '[package]' > "$1/Cargo.toml"
    head -c 200000 /dev/zero > "$1/target/debug/blob"
    find "$1" -exec touch -h -d '30 days ago' {} +
}

@test "root signed in as itself is let in, sudo, doas, pkexec, another HOME and an open /root are not" {
    run "$REPO/mole" --version
    [ "$status" -eq 0 ]
    for env in SUDO_UID=1000 DOAS_USER=user PKEXEC_UID=1000 HOME=/home/user "HOME=$OUT"; do
        run env "$env" "$REPO/mole" clean --dry-run
        [ "$status" -eq 1 ] || { echo "accepted: $env"; return 1; }
        [[ "$output" == *"without sudo"*"sign in as root"* ]]
        run env "$env" bash "$REPO/install.sh" --help
        [ "$status" -eq 1 ] || { echo "installer accepted: $env"; return 1; }
    done
    run env SUDO_UID=0 "$REPO/mole" --version
    [ "$status" -eq 0 ]
    chmod 777 /root
    run "$REPO/mole" --version
    [ "$status" -eq 1 ]
}

@test "root: what plain su leaves in the environment does not move Mole's own files into a user's home" {
    mkdir -p "$OUT/data" "$OUT/state" "$OUT/cache" "$OUT/tmp"
    run env XDG_DATA_HOME="$OUT/data" XDG_STATE_HOME="$OUT/state" XDG_CACHE_HOME="$OUT/cache" TMPDIR="$OUT/tmp" \
        "$REPO/mole" clean --dry-run --debug
    [ "$status" -eq 0 ]
    [ -z "$(find "$OUT/data" "$OUT/state" "$OUT/cache" "$OUT/tmp" -mindepth 1)" ]
    run env XDG_DATA_HOME="$OUT/data" XDG_STATE_HOME="$OUT/state" XDG_CACHE_HOME="$OUT/cache" XDG_CONFIG_HOME="$OUT/c" \
        XDG_RUNTIME_DIR="$OUT/run" TMPDIR="$OUT/tmp" bash -c 'SCRIPT_DIR="'"$REPO"'"; source "$SCRIPT_DIR/lib/core/common.sh"
            echo "$MOLE_DATA_HOME"; env | grep -E "^(XDG_|TMPDIR=)" || true'
    [ "$output" = "/root/.local/share" ]
    grep -q '^    unset XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_RUNTIME_DIR TMPDIR$' "$REPO/install.sh"
}

@test "root: a project another user's service works in is in use" {
    old_target /root/www/mole-root-test
    chmod 711 /root
    (cd /root/www/mole-root-test && exec setpriv --reuid=65534 --regid=65534 --clear-groups sleep 30) &
    SVC=$!
    sleep 0.3
    run "$REPO/mole" purge --yes
    kill "$SVC"
    [ "$status" -eq 0 ]
    [ -d /root/www/mole-root-test/target ]
}

@test "root: uninstall and optimize name what works instead" {
    for cmd in uninstall optimize; do
        run "$REPO/mole" "$cmd" --dry-run
        [ "$status" -eq 1 ]
        [[ "$output" == *"mo $cmd is for a desktop user"*"mo clean"* ]]
    done
}

@test "root: clean removes root's caches, and runs no system command" {
    mkdir -p /root/.cache/pip/http /root/.cache/pip/other
    head -c 200000 /dev/zero > /root/.cache/pip/http/blob
    head -c 200000 /dev/zero > /root/.cache/pip/other/blob
    chown -R 65534 /root/.cache/pip/other
    for tool in sudo paccache apt-get journalctl; do
        printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\n[[ "$*" == --disk-usage ]] && echo "Archived and active journals take up 2.0G in the file system."\nexit 0\n' "$tool" "$OUT" > "$OUT/bin/$tool"
        chmod +x "$OUT/bin/$tool"
    done
    PATH="$OUT/bin:$PATH" run "$REPO/mole" clean
    [ "$status" -eq 0 ]
    [ ! -e /root/.cache/pip/http ]
    # Someone else's folder inside root's cache stays.
    [ -f /root/.cache/pip/other/blob ]
    # The package manager's own cache command, whichever this system has.
    [[ "$output" =~ "left alone as root, "("apt-get autoclean"|"paccache -rk2") ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Journal logs · "*"journalctl --vacuum-time=2weeks"* ]]
    [ "$(grep -cvE '^journalctl --disk-usage$' "$OUT/calls")" -eq 0 ]
}

@test "root: purge works in /root and names a configured folder outside it" {
    old_target /root/www/mole-root-test
    old_target "$OUT/srv"
    run "$REPO/mole" purge --yes
    [ "$status" -eq 0 ]
    [ ! -e /root/www/mole-root-test/target ]
    old_target /root/www/mole-root-test
    mkdir -p /root/.config/mole
    printf '%s\n' "$OUT" /root/www > /root/.config/mole/purge_paths
    run "$REPO/mole" purge --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"$OUT · not scanned as root"* ]]
    [ -d "$OUT/srv/target" ]
    [ ! -e /root/www/mole-root-test/target ]
    printf '%s\n' "$OUT" > /root/.config/mole/purge_paths
    run "$REPO/mole" purge --dry-run
    [[ "$output" == *"$OUT · not scanned as root"* ]]
}

@test "root: the sinks refuse what lies outside /root or below a folder others control" {
    mkdir -p /root/mole-root-test/theirs/{a,b} /root/mole-root-test/open/{a,b} /root/mole-root-test/mine/{a,b} /srv/mole-root-test/a
    chown 65534 /root/mole-root-test/theirs
    chmod 777 /root/mole-root-test/open
    run bash -c 'SCRIPT_DIR="'"$REPO"'"; source "$SCRIPT_DIR/lib/core/common.sh"
        for d in theirs open mine; do
            mole_remove_cache "/root/mole-root-test/$d/a" "/root/mole-root-test/$d" && echo "removed $d"
            mole_remove_artifact "/root/mole-root-test/$d/b" /root/mole-root-test "$(stat -c %d:%i "/root/mole-root-test/$d/b")" && echo "removed build $d"
        done
        mole_remove_artifact /srv/mole-root-test/a /srv/mole-root-test "$(stat -c %d:%i /srv/mole-root-test/a)" && echo "removed outside"
        mole_is_protected_path /root/.ssh/id && echo "ssh kept"
        mole_is_protected_path /etc/passwd && echo "etc kept"
        HOME=/home/user; mole_is_protected_path /root/x && echo "root kept from others"
        true'
    [ "$output" = $'removed mine\nremoved build mine\nssh kept\netc kept\nroot kept from others' ]
    [ -d /root/mole-root-test/theirs/a ] && [ -d /root/mole-root-test/open/a ] && [ -d /srv/mole-root-test/a ]
}

@test "root: purge does not offer what the removal would refuse" {
    old_target /root/www/mole-root-test
    chmod 777 /root/www/mole-root-test
    run "$REPO/mole" purge --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" != *"mole-root-test"* ]]
    chmod 755 /root/www/mole-root-test
    run "$REPO/mole" purge --dry-run
    [[ "$output" == *"mole-root-test"* ]]
}

@test "root: temp items of other users are not listed" {
    mkdir -p "$OUT/tmp/mine" "$OUT/tmp/theirs"
    head -c 3000000 /dev/zero | tee "$OUT/tmp/mine/a" > "$OUT/tmp/theirs/a"
    chown 65534 "$OUT/tmp/theirs"
    sed 's/^readonly CLEAN_LEFTOVER_MIN_KB=.*/CLEAN_LEFTOVER_MIN_KB=2048/' "$REPO/bin/clean.sh" > "$OUT/clean.sh"
    run bash -c 'SCRIPT_DIR="'"$REPO"'"; source "'"$OUT"'/clean.sh"; CLEAN_TEMP_DIR="'"$OUT"'/tmp"; temp_folder_rows'
    [[ "$output" == *"/tmp/mine"* && "$output" != *"/tmp/theirs"* ]]
}

@test "root: remove keeps and names what is not in root's own folders, and still removes the rest" {
    [ ! -e /root/.local/share/mole ] || skip "Mole is installed for root here"
    [ ! -e /root/.cache ] || mv /root/.cache "$OUT/root-cache"
    mkdir -p /root/.local/share/mole /root/.local/bin "$OUT/cache/mole"
    cp -r "$REPO/mole" "$REPO/bin" "$REPO/lib" /root/.local/share/mole/
    echo 0.0.0 > /root/.local/share/mole/VERSION
    ln -s /root/.local/share/mole/mole /root/.local/bin/mo
    ln -s "$OUT/cache" /root/.cache
    run /root/.local/bin/mo remove --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"~/.cache/mole · kept"* ]] || { echo "$output"; return 1; }
    run /root/.local/bin/mo remove --yes
    [ "$status" -eq 0 ]
    [ ! -e /root/.local/share/mole ] && [ ! -L /root/.local/bin/mo ] && [ -d "$OUT/cache/mole" ]
}

@test "root: the installer's sign-in check is the one in lib/core/root.sh" {
    body() { sed -n "/^$2() {/,/^}/p" "$1" | sed 1d; }
    [ -n "$(body "$REPO/install.sh" root_login)" ]
    [ "$(body "$REPO/install.sh" root_login)" = "$(body "$REPO/lib/core/root.sh" mole_root_login)" ]
}
