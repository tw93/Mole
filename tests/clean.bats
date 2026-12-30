#!/usr/bin/env bats

load helpers

make_cache() {
    mkdir -p "$1/entry"
    head -c 65536 /dev/zero > "$1/entry/blob"
}

@test "a rule is skipped while its owner runs, and cleaned once it stops" {
    make_cache "$HOME/.cache/moletool"
    copy_sleep "$TEST_ROOT/moleowner"
    "$TEST_ROOT/moleowner" 30 &
    OWNER_PID=$!
    mole_run clean 'clean_rule "Mole tool cache" "$HOME/.cache/moletool" "moleowner"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped while moleowner is running"* ]]
    [ -f "$HOME/.cache/moletool/entry/blob" ]

    kill "$OWNER_PID"
    wait "$OWNER_PID" 2> /dev/null || true
    OWNER_PID=""
    mole_run clean 'clean_rule "Mole tool cache" "$HOME/.cache/moletool" "moleowner"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Mole tool cache"* ]]
    [ -d "$HOME/.cache/moletool" ]
    [ ! -e "$HOME/.cache/moletool/entry" ]
}

@test "owner notes name the matched process and reset between rules" {
    make_cache "$HOME/.cache/first"
    make_cache "$HOME/.cache/second"
    fake_command pgrep 'case "${!#}" in pip3|yarn) exit 0 ;; *) exit 1 ;; esac'
    mole_run clean '
        DRY_RUN=true
        clean_rule "pip cache" "$HOME/.cache/first" "pip,pip3"
        clean_rule "Yarn cache" "$HOME/.cache/second" "yarn,node"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"pip cache · skipped while pip3 is running"* ]]
    [[ "$output" == *"Yarn cache · skipped while yarn is running"* ]]
}

@test "a rule is skipped when the owner probe cannot run" {
    make_cache "$HOME/.cache/moletool"
    fake_command pgrep 'exit 3'
    mole_run clean 'clean_rule "Mole tool cache" "$HOME/.cache/moletool" "anything"'
    [[ "$output" == *"Mole tool cache · skipped (process state unknown)"* ]]
    [[ "$output" != *"is running"* ]]
    [ -f "$HOME/.cache/moletool/entry/blob" ]
}

@test "each rule sizes its eligible children with one du call after child protection and whitelist checks" {
    local root="$HOME/.bun/install/cache"
    local unusual="$root/"$'line\nbreak'
    export MOLE_TEST_DU
    MOLE_TEST_DU=$(command -v du)
    make_cache "$root/first"
    make_cache "$unusual"
    make_cache "$root/kept"
    fake_command du 'printf "%s\n" "$*" >> "$HOME/du.log"; cat > "$HOME/du-input"; exec "$MOLE_TEST_DU" "$@" < "$HOME/du-input"'

    mole_run clean '
        DRY_RUN=true
        MOLE_WHITELIST_PATTERNS=("$HOME/.bun/install/cache/kept")
        rule_owner_state() { return 1; }
        clean_rule "Bun install cache" "$HOME/.bun/install/cache" "bun,bunx"'

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Bun install cache · 2 items,"* ]] || { echo "$output"; return 1; }
    [ "$(wc -l < "$HOME/du.log")" -eq 1 ]
    local sized
    sized=$(tr '\0' '\n' < "$HOME/du-input")
    [[ "$sized" == *"$root/first"* && "$sized" == *"$unusual"* && "$sized" != *"$root/kept"* ]] || return 1
    [ -f "$root/first/entry/blob" ]
    [ -f "$unusual/entry/blob" ]
    [ -f "$root/kept/entry/blob" ]
    # Not a Bun special case: any rule takes one walk for all its children.
    make_cache "$HOME/.cache/moletool/a"
    make_cache "$HOME/.cache/moletool/b"
    make_cache "$HOME/.cache/moletool/c"
    : > "$HOME/du.log"
    mole_run clean '
        DRY_RUN=true
        rule_owner_state() { return 1; }
        clean_rule "Mole tool cache" "$HOME/.cache/moletool" "moletestowner"'
    [[ "$output" == *"Mole tool cache · 3 items,"* ]] || { echo "$output"; return 1; }
    [ "$(wc -l < "$HOME/du.log")" -eq 1 ]
}

@test "batch sizing counts a hardlink shared by two children once" {
    local root="$HOME/.bun/install/cache" du_version first_kb second_kb
    du_version=$(du --version 2> /dev/null) || skip "GNU du is required"
    [[ "$du_version" == *"GNU coreutils"* ]] || skip "GNU du is required"
    make_cache "$root/first"
    mkdir -p "$root/second/entry"
    ln "$root/first/entry/blob" "$root/second/entry/blob"
    first_kb=$(du -skx -- "$root/first")
    first_kb="${first_kb%%[[:space:]]*}"
    second_kb=$(du -skx -- "$root/second")
    second_kb="${second_kb%%[[:space:]]*}"

    mole_run clean 'mole_paths_kb "$HOME/.bun/install/cache/first" "$HOME/.bun/install/cache/second"'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" =~ ^[0-9]+$ ]] || return 1
    [ "$output" -lt "$((first_kb + second_kb))" ]
}

@test "partial cache and Trash listings never feed preview or removal" {
    local trash="$HOME/.local/share/Trash"
    make_cache "$trash/files"
    make_cache "$HOME/.cache/sample"
    fake_command find '
        case "$1" in
            "$HOME/.cache/sample"|"$HOME/.local/share/Trash/files")
                printf "%s\0" "$1/entry"
                exit 1 ;;
        esac
        exec /usr/bin/find "$@"'
    for dry in true false; do
        mole_run clean 'DRY_RUN='"$dry"'
            clean_rule Sample "$HOME/.cache/sample" ""
            clean_trash
            echo "items=$TOTAL_ITEMS"'
        [ "$status" -eq 0 ]
        [[ "$output" == *"items=0"* ]]
        [ -f "$HOME/.cache/sample/entry/blob" ]
        [ -f "$trash/files/entry/blob" ]
    done
}

@test "failed batch sizing falls back to per-path sizing and logs the failure" {
    local root="$HOME/.bun/install/cache" expected
    export MOLE_TEST_DU
    MOLE_TEST_DU=$(command -v du)
    make_cache "$root/first"
    make_cache "$root/second"
    expected=$(( $(du -skx -- "$root/first" | cut -f1) + $(du -skx -- "$root/second" | cut -f1) ))
    fake_command du '
        if [[ " $* " == *" --files0-from=- "* ]]; then
            cat > /dev/null
            printf "batch\n" >> "$HOME/du.log"
            exit 1
        fi
        exec "$MOLE_TEST_DU" "$@"'

    mole_run clean '
        MO_DEBUG=1
        DRY_RUN=true
        rule_owner_state() { return 1; }
        group_begin "Bun install cache"
        clean_rule_collect "Bun install cache" "$HOME/.bun/install/cache" "bun,bunx"
        printf "RESULT %s %s\n" "$G_KB" "$G_COUNT"'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Batch size measurement failed; falling back to per-path measurement"* ]] || return 1
    [[ "$output" == *"RESULT $expected 2"* ]] || { echo "$output"; return 1; }
    [ "$(wc -l < "$HOME/du.log")" -eq 1 ]
}

@test "a valid total from du exit 1 keeps batch sizing" {
    local root="$HOME/.bun/install/cache"
    make_cache "$root/first"
    make_cache "$root/second"
    fake_command du '
        printf "%s\n" "$*" >> "$HOME/du.log"
        cat > /dev/null
        if [[ " $* " == *" --files0-from=- "* ]]; then
            printf "42\ttotal\n"
        fi
        exit 1'

    mole_run clean 'MO_DEBUG=1; mole_rule_paths_kb "$HOME/.bun/install/cache/first" "$HOME/.bun/install/cache/second"'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = 42 ]
    [ "$(wc -l < "$HOME/du.log")" -eq 1 ]
}

@test "zero from a successful batch walk is not a measurement failure" {
    local root="$HOME/.bun/install/cache"
    make_cache "$root/first"
    fake_command du 'cat > /dev/null; printf "0\ttotal\n"'

    mole_run clean 'MO_DEBUG=1; mole_rule_paths_kb "$HOME/.bun/install/cache/first"'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = 0 ]
}

@test "malformed batch output falls back to per-path sizing" {
    local root="$HOME/.bun/install/cache" expected
    export MOLE_TEST_DU
    MOLE_TEST_DU=$(command -v du)
    make_cache "$root/first"
    expected=$(du -skx -- "$root/first" | cut -f1)
    fake_command du '
        if [[ " $* " == *" --files0-from=- "* ]]; then
            cat > /dev/null
            printf "unknown\ttotal\n"
        else
            exec "$MOLE_TEST_DU" "$@"
        fi'

    mole_run clean 'MO_DEBUG=1; mole_rule_paths_kb "$HOME/.bun/install/cache/first"'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Batch size measurement failed; falling back to per-path measurement"* ]] || return 1
    [[ "$output" == *"$expected" ]] || return 1
}

@test "numeric batch output without a total label falls back to per-path sizing" {
    local root="$HOME/.bun/install/cache" expected
    export MOLE_TEST_DU
    MOLE_TEST_DU=$(command -v du)
    make_cache "$root/first"
    expected=$(du -skx -- "$root/first" | cut -f1)
    fake_command du '
        if [[ " $* " == *" --files0-from=- "* ]]; then
            cat > /dev/null
            printf "42\tinvalid\n"
        else
            exec "$MOLE_TEST_DU" "$@"
        fi'

    mole_run clean 'MO_DEBUG=1; mole_rule_paths_kb "$HOME/.bun/install/cache/first"'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Batch size measurement failed; falling back to per-path measurement"* ]] || return 1
    [[ "$output" == *"$expected" ]] || return 1
}

@test "failed removals use one batch walk for remaining hardlinks" {
    local root="$HOME/.bun/install/cache" expected
    make_cache "$root/first"
    mkdir -p "$root/second/entry"
    ln "$root/first/entry/blob" "$root/second/entry/blob"
    make_cache "$root/third"
    expected=$(du -skx -- "$root/third" | cut -f1)
    mole_run clean '
        rm() {
            case "${@: -1}" in
                */first | */second) return 1 ;;
            esac
            command rm "$@"
        }
        rule_owner_state() { return 1; }
        group_begin "Bun install cache"
        clean_rule_collect "Bun install cache" "$HOME/.bun/install/cache" "bun,bunx"
        printf "RESULT %s %s\n" "$G_KB" "$G_COUNT"'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RESULT $expected 1"* ]] || { echo "$output"; return 1; }
    [ -f "$root/first/entry/blob" ]
    [ -f "$root/second/entry/blob" ]
    [ ! -e "$root/third" ]
}

@test "a Flatpak app cache waits for flatpak to say the app is not running" {
    make_cache "$HOME/.var/app/org.test.App/cache"
    fake_command flatpak '[[ "$1" == ps ]] && echo org.test.App'
    mole_run clean 'clean_rule "org.test.App cache" "$HOME/.var/app/org.test.App/cache" "flatpak:org.test.App"'
    [[ "$output" == *"skipped while org.test.App is running"* ]]
    [ -f "$HOME/.var/app/org.test.App/cache/entry/blob" ]

    fake_command flatpak 'exit 1'
    mole_run clean 'clean_rule "org.test.App cache" "$HOME/.var/app/org.test.App/cache" "flatpak:org.test.App"'
    [[ "$output" == *"skipped (process state unknown)"* ]]
    [ -f "$HOME/.var/app/org.test.App/cache/entry/blob" ]

    fake_command flatpak '[[ "$1" == ps ]] && echo org.other.App'
    mole_run clean 'clean_rule "org.test.App cache" "$HOME/.var/app/org.test.App/cache" "flatpak:org.test.App"'
    [ ! -e "$HOME/.var/app/org.test.App/cache/entry" ]
}

@test "Flatpak and Snap app caches keep Spotify's offline music and model stores" {
    v="$HOME/.var/app/com.spotify.Client/cache"
    make_cache "$v/spotify/Storage"
    make_cache "$v/fontconfig"
    fake_command flatpak '[[ "$1" == ps ]] && echo org.other.App'
    mole_run clean 'clean_rule "com.spotify.Client cache" "'"$v"'" "flatpak:com.spotify.Client"'
    [ -f "$v/spotify/Storage/entry/blob" ]
    [ ! -e "$v/fontconfig" ]
    s="$HOME/snap/spotify/common/.cache"
    make_cache "$s/spotify"
    make_cache "$s/huggingface"
    make_cache "$s/lm-studio"
    make_cache "$s/mesa_shader_cache"
    make_cache "$s/fontconfig"
    mole_run clean 'for c in spotify huggingface lm-studio mesa_shader_cache fontconfig; do mole_cache_child_ok "'"$s"'/$c" "'"$s"'" && echo "$c=ok" || echo "$c=kept"; done'
    [[ "$output" == *"spotify=kept"* && "$output" == *"huggingface=kept"* && "$output" == *"lm-studio=kept"* ]]
    # Shader caches go only with --gpu-shaders, inside an app cache as in ~/.cache.
    [[ "$output" == *"mesa_shader_cache=kept"* && "$output" == *"fontconfig=ok"* ]]
}

@test "kubectl cleans discovery and HTTP caches but keeps credential plugin entries" {
    local cache="$HOME/.kube/cache"
    make_cache "$cache/discovery"
    make_cache "$cache/http"
    make_cache "$cache/kubelogin"
    touch "$cache/plugin-token"

    mole_run clean 'clean_user_rules'
    [ "$status" -eq 0 ]
    [ -f "$cache/kubelogin/entry/blob" ]
    [ -f "$cache/plugin-token" ]
    [ ! -e "$cache/discovery/entry" ]
    [ ! -e "$cache/http/entry" ]
}

@test "Oh My Zsh cache keeps the completions folder an open shell autoloads from" {
    local cache="$HOME/.oh-my-zsh/cache"
    make_cache "$cache/completions"
    make_cache "$cache/plugin-data"

    mole_run clean 'clean_user_rules'
    [ "$status" -eq 0 ]
    [ -f "$cache/completions/entry/blob" ]
    [ ! -e "$cache/plugin-data/entry" ]
}

@test "only a Flatpak app's cache folder becomes a rule, never its data" {
    mkdir -p "$HOME/.var/app/org.test.App/cache" "$HOME/.var/app/org.test.App/data" "$HOME/.var/app/org.nocache.App/config"
    mole_run clean 'mole_flatpak_cache_rules'
    [ "$status" -eq 0 ]
    [ "$output" = "Flatpak apps|org.test.App cache|$HOME/.var/app/org.test.App/cache|flatpak:org.test.App" ]
}

@test "every rule root sits under HOME and none is a model store or protected path" {
    mkdir -p "$HOME/.var/app/org.test.App/cache"
    mole_run clean '
        while IFS="|" read -r section label root owners; do
            [[ "$root" == "$HOME/"* ]] || { echo "outside home: $root"; exit 1; }
            case "$root" in
                *huggingface* | *ollama* | *lm-studio* | */.cache/doc*) echo "model or portal: $root"; exit 1 ;;
                *ms-playwright* | */Cypress* | */puppeteer*) echo "browser install: $root"; exit 1 ;;
            esac
            mole_is_protected_path "$root" && { echo "protected: $root"; exit 1; }
        done < <(mole_clean_rules)
        echo ok'
    [ "$status" -eq 0 ]
    [ "$output" = "ok" ]
}

@test "dry run lists a rule without removing anything" {
    make_cache "$HOME/.cache/moletool"
    mole_run clean 'DRY_RUN=true; clean_rule "Mole tool cache" "$HOME/.cache/moletool" ""'
    [[ "$output" == *"Mole tool cache"*"dry"* ]]
    [ -f "$HOME/.cache/moletool/entry/blob" ]
}

@test "outside a terminal, clean never asks for a password and skips System" {
    fake_command sudo 'echo "$*" >> "'"$TEST_ROOT"'/sudo.log"; exit 1'
    fake_command journalctl 'exit 0'
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO" bash "$MOLE_TEST_REPO/bin/clean.sh" < /dev/null'
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped without sudo"* ]]
    [ -z "$(grep -- '-v' "$TEST_ROOT/sudo.log")" ]
}

@test "a sudo session the user already had survives Mole" {
    fake_command sudo 'echo "$*" >> "'"$TEST_ROOT"'/sudo.log"; exit 0'
    mole_run core 'mole_sudo_ready; mole_sudo_end'
    [ "$status" -eq 0 ]
    [ -z "$(grep -x -- '-k' "$TEST_ROOT/sudo.log")" ]
    [ -z "$(grep -- '-p' "$TEST_ROOT/sudo.log")" ]
}

# Run a stand-in process under a given name until the test ends.
start_owner() {
    copy_sleep "$TEST_ROOT/$1"
    "$TEST_ROOT/$1" 30 &
    OWNER_PID=$!
}

@test "JetBrains: only each IDE's log folder is a rule, LocalHistory and index stay" {
    jb="$HOME/.cache/JetBrains/IntelliJIdea2026.2"
    make_cache "$jb/log"
    make_cache "$jb/LocalHistory"
    make_cache "$jb/index"
    mole_run clean 'mole_clean_rules | grep JetBrains'
    [ "$output" = "Developer tools|JetBrains IDE logs|$jb/log|idea,pycharm,webstorm,goland,clion,rustrover,rider,phpstorm,rubymine,datagrip,dataspell,aqua,fleet,studio,cmd:com[.]intellij[.]idea[.]Main" ]
    mole_run clean 'clean_user_rules'
    [ "$status" -eq 0 ]
    [ ! -e "$jb/log/entry" ]
    [ -f "$jb/LocalHistory/entry/blob" ]
    [ -f "$jb/index/entry/blob" ]
}

@test "JetBrains logs wait for an IDE that runs as java" {
    jb="$HOME/.cache/JetBrains/PyCharm2026.2"
    make_cache "$jb/log"
    bash -c 'sleep 30; :' -Didea.vendor.name=JetBrains com.intellij.idea.Main &
    OWNER_PID=$!
    mole_run clean 'clean_user_rules'
    [[ "$output" == *"JetBrains IDE logs · skipped while idea is running"* ]]
    [ -f "$jb/log/entry/blob" ]
}

@test "Deno: remote imports and compiled output go, location_data and runtimes stay" {
    for d in deps remote gen npm location_data dl; do make_cache "$HOME/.cache/deno/$d"; done
    mole_run clean 'clean_user_rules'
    [ "$status" -eq 0 ]
    for d in deps remote gen npm; do [ ! -e "$HOME/.cache/deno/$d/entry" ]; done
    [ -f "$HOME/.cache/deno/location_data/entry/blob" ]
    [ -f "$HOME/.cache/deno/dl/entry/blob" ]
}

# A cache with the names uv uses; clean leaves a folder holding others alone.
make_uv_cache() {
    mkdir -p "$1/archive-v0" "$1/simple-v28"
    : > "$1/.lock"
    echo data > "$1/archive-v0/blob"
}

@test "uv skips the whole prune for a whitelisted path inside its reported cache" {
    make_uv_cache "$HOME/custom/uv"
    fake_command uv 'case "$*" in "cache dir") echo "$HOME/custom/uv" ;; *"cache prune") touch "$HOME/pruned" ;; esac'
    fake_command pgrep 'exit 1'
    mkdir -p "$HOME/.config/mole"
    echo "$HOME/custom/uv/archive-v0/*" > "$HOME/.config/mole/whitelist"
    for dry in true false; do
        mole_run clean 'mole_whitelist_load; DRY_RUN='"$dry"'; clean_rule "uv cache" "$HOME/.cache/uv" "uv,uvx" "tool:uv"'
        [ "$status" -eq 0 ]
        [[ "$output" == *"whitelist"* ]]
        [ ! -e "$HOME/pruned" ]
    done
}

@test "uv: uv cache prune runs when uv exists, the folder is never rm'd, and without uv nothing happens" {
    make_uv_cache "$HOME/.cache/uv"
    # The host's own uv would prune this fake cache.
    hide_host_command uv
    mole_run clean 'mole_clean_rules | grep "|uv cache|"'
    [ "$output" = "Developer tools|uv cache|$HOME/.cache/uv|uv,uvx|tool:uv" ]
    mole_run clean 'clean_rule "uv cache" "$HOME/.cache/uv" "uv,uvx" "tool:uv"'
    [ "$status" -eq 0 ]
    [ -f "$HOME/.cache/uv/archive-v0/blob" ]

    fake_command uv 'case "$*" in "cache dir") echo "$HOME/.cache/uv" ;; "--cache-dir $HOME/.cache/uv cache prune") echo prune >> "'"$TEST_ROOT"'/uv.log" ;; esac'
    mole_run clean 'clean_rule "uv cache" "$HOME/.cache/uv" "uv,uvx" "tool:uv"'
    [ "$status" -eq 0 ]
    grep -qx prune "$TEST_ROOT/uv.log"
    [ -f "$HOME/.cache/uv/archive-v0/blob" ]

    mole_run clean 'DRY_RUN=true; clean_rule "uv cache" "$HOME/.cache/uv" "uv,uvx" "tool:uv"'
    [[ "$output" == *"would run uv cache prune"* ]]
    [ "$(grep -c prune "$TEST_ROOT/uv.log")" -eq 1 ]
}

@test "go: a GOFLAGS saved with go env -w cannot widen go clean -modcache" {
    command -v go > /dev/null 2>&1 || skip "needs a real go"
    # The real go: a fake one cannot show what a saved flag does.
    export GOENV="$TEST_ROOT/goenv" GOCACHE="$TEST_ROOT/gocache" GOPATH="$HOME/go" GOTOOLCHAIN=local
    unset GOFLAGS GOMODCACHE
    printf 'GOFLAGS=-fuzzcache\n' > "$GOENV"
    mkdir -p "$GOCACHE/fuzz/example"
    echo corpus > "$GOCACHE/fuzz/example/input"
    make_cache "$HOME/go/pkg/mod"
    mole_run clean 'clean_rule "Go module cache" "$HOME/go/pkg/mod" "mole-go-owner" "tool:go"'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$HOME/go/pkg/mod" ] || { echo "$output"; return 1; }
    # -fuzzcache would have emptied this; the rule never checked or listed it.
    [ -f "$GOCACHE/fuzz/example/input" ]
}

@test "rustup downloads stay while rustup-init or a toolchain-installing proxy runs" {
    mole_run clean 'mole_clean_rules | grep "|rustup downloads|"'
    [ "$status" -eq 0 ]
    local owners="${output##*|}"
    local name
    for name in rustup rustup-init cargo rustc; do
        [[ ",$owners," == *",$name,"* ]] || { echo "missing owner $name in: $output"; return 1; }
    done
}

@test "go: go clean -modcache runs only on Go's own <GOPATH>/pkg/mod in the home, unlinked, with nothing whitelisted inside" {
    hide_host_command go
    mole_run clean 'mole_clean_rules | grep "|Go module cache|"'
    [ "$output" = "Developer tools|Go module cache|$HOME/go/pkg/mod|go,gopls|tool:go" ]
    # The owner here is a name no host process has: a machine running go must not decide the case.
    local run='clean_rule "Go module cache" "$HOME/go/pkg/mod" "mole-go-owner" "tool:go"'
    # Without go nothing happens.
    make_cache "$HOME/go/pkg/mod"
    mole_run clean "$run"
    [ "$status" -eq 0 ]
    [ -f "$HOME/go/pkg/mod/entry/blob" ]

    fake_command go 'case "$1 $2" in "env GOMODCACHE") printf "%s\n%s\n" "$FAKE_GOMODCACHE" "$FAKE_GOPATH" ;; "clean -modcache") echo "clean $GOMODCACHE $GOTOOLCHAIN $PWD" >> "'"$TEST_ROOT"'/go.log"; echo "flags=[${GOFLAGS-unset}]" >> "'"$TEST_ROOT"'/go.flags"; rm -rf "$GOMODCACHE" ;; esac'
    export FAKE_GOMODCACHE="$HOME/go/pkg/mod" FAKE_GOPATH="$HOME/go"
    mole_run clean "DRY_RUN=true; $run"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Go module cache"* && "$output" != *"skipped"* ]] || { echo "$output"; return 1; }
    [ ! -e "$TEST_ROOT/go.log" ]

    # A whitelist entry inside the cache keeps all of it: the command takes the whole tree.
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "~/go/pkg/mod/entry" > "$HOME/.config/mole/whitelist"
    mole_run clean "mole_whitelist_load; $run"
    [[ "$output" == *"Go module cache"*"whitelist"* ]] || { echo "$output"; return 1; }
    [ ! -e "$TEST_ROOT/go.log" ]
    rm -f "$HOME/.config/mole/whitelist"

    export GOFLAGS=-fuzzcache
    mole_run clean "$run"
    unset GOFLAGS
    [ "$status" -eq 0 ]
    grep -qx "clean $HOME/go/pkg/mod local /" "$TEST_ROOT/go.log"
    # The user's GOFLAGS never reaches the owner command, where -fuzzcache or
    # -cache would empty a cache this rule did not check. The value is pinned,
    # not emptied: an empty one falls through to what `go env -w` saved.
    grep -qx "flags=\[-modcacherw\]" "$TEST_ROOT/go.flags"
    [ ! -e "$HOME/go/pkg/mod" ]
    grep -q "REMOVED $HOME/go/pkg/mod (go clean -modcache)" "$HOME/.local/state/mole/operations.log"

    # Never handed over: documents, a pkg/mod that is not the first GOPATH entry's,
    # one reached through a linked folder, or ~/go itself.
    rm -f "$TEST_ROOT/go.log"
    make_cache "$HOME/Documents/notes"
    export FAKE_GOMODCACHE="$HOME/Documents/notes"
    mole_run clean "$run"
    [ -f "$HOME/Documents/notes/entry/blob" ]
    make_cache "$HOME/src/project/pkg/mod"
    export FAKE_GOMODCACHE="$HOME/src/project/pkg/mod"
    mole_run clean "$run"
    [ -f "$HOME/src/project/pkg/mod/entry/blob" ]
    make_cache "$HOME/elsewhere/pkg/mod"
    ln -s "$HOME/elsewhere" "$HOME/gopath"
    export FAKE_GOMODCACHE="$HOME/gopath/pkg/mod" FAKE_GOPATH="$HOME/gopath"
    mole_run clean "$run"
    [ -f "$HOME/elsewhere/pkg/mod/entry/blob" ]
    # The preview agrees with the real run: nothing is offered.
    mole_run clean "DRY_RUN=true; $run"
    [[ "$output" != *"Go module cache"* ]] || { echo "$output"; return 1; }
    export FAKE_GOMODCACHE="$HOME/go" FAKE_GOPATH="$HOME/go"
    mole_run clean "$run"
    [ ! -e "$TEST_ROOT/go.log" ]
}

@test "rbenv, legacy Composer and Expo caches have rules at the paths Mole CLI (macOS) cleans" {
    mole_run clean 'mole_clean_rules'
    [ "$status" -eq 0 ]
    for line in "Developer tools|rbenv download cache|$HOME/.rbenv/cache|rbenv,ruby-build" \
        "Developer tools|Composer cache|$HOME/.composer/cache|composer,php" \
        "Developer tools|Expo cache|$HOME/.expo/expo-go|node" \
        "Developer tools|Expo cache|$HOME/.expo/versions-cache|node"; do
        grep -qxF "$line" <<< "$output" || { echo "missing: $line"; return 1; }
    done
    # Expo's state and credentials beside those caches have no rule.
    ! grep -qE "\|$HOME/\.expo(/state\.json|/)?\|" <<< "$output"
}

@test "dry run sizes only the children a real run would remove" {
    mkdir -p "$HOME/.cache/tool/plain" "$HOME/.cache/tool/mnt"
    head -c 65536 /dev/zero > "$HOME/.cache/tool/plain/blob"
    head -c 4194304 /dev/zero > "$HOME/.cache/tool/mnt/blob"
    real_stat="$(command -v stat)"
    fake_command stat 'if [[ "${!#}" == */mnt ]]; then echo 99; else exec '"$real_stat"' "$@"; fi'
    mole_run clean 'DRY_RUN=true; clean_rule "Tool cache" "$HOME/.cache/tool" ""'
    [[ "$output" == *"Tool cache"*"KB"*"dry"* ]]
    [[ "$output" != *"MB"* ]]
}

@test "a redirected cache folder is named once and left alone" {
    mkdir -p "$TEST_ROOT/elsewhere"
    make_cache "$TEST_ROOT/elsewhere/chromium"
    make_cache "$TEST_ROOT/elsewhere/thumbnails"
    ln -s "$TEST_ROOT/elsewhere" "$HOME/.cache"
    mole_run clean 'clean_user_rules'
    [ "$status" -eq 0 ]
    [ "$(grep -c "is redirected elsewhere" <<< "$output")" -eq 1 ]
    [ -f "$TEST_ROOT/elsewhere/chromium/entry/blob" ]
    [ -f "$TEST_ROOT/elsewhere/thumbnails/entry/blob" ]

    rm "$HOME/.cache"
    export XDG_CACHE_HOME="$TEST_ROOT/elsewhere"
    mole_run clean 'clean_user_rules'
    [ "$(grep -c "is redirected elsewhere" <<< "$output")" -eq 1 ]
    [ -f "$TEST_ROOT/elsewhere/chromium/entry/blob" ]
}

@test "Bazel: only the repository cache goes, never an output base" {
    user=$(id -un)
    base="$HOME/.cache/bazel/_bazel_$user"
    make_cache "$base/cache/repos/v1"
    make_cache "$base/0123456789abcdef/execroot"
    chmod a-w "$base/0123456789abcdef/execroot/entry"
    mole_run clean 'mole_clean_rules | grep -i bazel'
    [ "$output" = "Developer tools|Bazel repository cache|$base/cache/repos|bazel,bazelisk,java" ]
    mole_run clean 'clean_user_rules'
    [ ! -e "$base/cache/repos/v1" ]
    [ -f "$base/0123456789abcdef/execroot/entry/blob" ]
}

@test "browser profile caches never touch cookies, history, sessions or storage" {
    p="$HOME/.config/chromium/Default"
    mkdir -p "$p"
    echo '{}' > "$p/Preferences"
    for f in Cookies History "Login Data" "Web Data"; do echo x > "$p/$f"; done
    for d in "Local Storage" "Session Storage" IndexedDB Sessions "Service Worker"; do make_cache "$p/$d"; done
    make_cache "$p/GPUCache"
    make_cache "$p/Code Cache"
    make_cache "$HOME/.config/chromium/component_crx_cache"
    mole_run clean 'clean_user_rules'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Chromium profile caches"* ]]
    [ "$(grep -c "Chromium profile caches" <<< "$output")" -eq 1 ]
    [ ! -e "$p/GPUCache/entry" ]
    [ ! -e "$p/Code Cache/entry" ]
    [ ! -e "$HOME/.config/chromium/component_crx_cache/entry" ]
    for f in Cookies History "Login Data" "Web Data" Preferences; do [ -f "$p/$f" ]; done
    for d in "Local Storage" "Session Storage" IndexedDB Sessions "Service Worker"; do [ -f "$p/$d/entry/blob" ]; done
}

@test "new rules wait for their owners: Chromium profiles and an Electron app on system electron" {
    p="$HOME/.config/chromium/Default"
    mkdir -p "$p"
    echo '{}' > "$p/Preferences"
    make_cache "$p/GPUCache"
    start_owner chromium
    mole_run clean 'clean_user_rules'
    [[ "$output" == *"Chromium profile caches · skipped while chromium is running"* ]]
    [ -f "$p/GPUCache/entry/blob" ]
    kill "$OWNER_PID"; wait "$OWNER_PID" 2> /dev/null || true

    make_cache "$HOME/.config/obsidian/Cache"
    echo '{}' > "$HOME/.config/obsidian/obsidian.json"
    start_owner electron37
    mole_run clean 'clean_user_rules'
    [[ "$output" == *"Obsidian cache · skipped while electron is running"* ]]
    [ -f "$HOME/.config/obsidian/Cache/entry/blob" ]
    kill "$OWNER_PID"; wait "$OWNER_PID" 2> /dev/null || true
    OWNER_PID=""
    mole_run clean 'clean_user_rules'
    [ ! -e "$HOME/.config/obsidian/Cache/entry" ]
    [ -f "$HOME/.config/obsidian/obsidian.json" ]
}

@test "a whitelisted rule is skipped and shown, by label or by path, and the Trash can be kept" {
    make_cache "$HOME/.cache/thumbnails"
    make_cache "$HOME/.cache/go-build"
    mkdir -p "$HOME/.local/share/Trash/files" "$HOME/.local/share/Trash/info"
    echo x > "$HOME/.local/share/Trash/files/old"
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "# keep" "Thumbnails" "~/.cache/go-build" "Trash" > "$HOME/.config/mole/whitelist"
    mole_run clean 'mole_whitelist_load; DRY_RUN=true; clean_user_rules; clean_trash'
    [[ "$output" == *"Thumbnails · would skip (whitelist)"* ]]
    [[ "$output" == *"Go build cache · would skip (whitelist)"* ]]
    [[ "$output" == *"Trash · would skip (whitelist)"* ]]
    mole_run clean 'mole_whitelist_load; clean_user_rules; clean_trash'
    [[ "$output" == *"Thumbnails · skipped (whitelist)"* ]]
    [ -f "$HOME/.cache/thumbnails/entry/blob" ]
    [ -f "$HOME/.cache/go-build/entry/blob" ]
    [ -f "$HOME/.local/share/Trash/files/old" ]
}

@test "glob ancestors keep nested rule roots in preview and cleanup" {
    local cache="$HOME/.cache/tools"
    make_cache "$cache/Editor 2026/log"
    make_cache "$cache/Editor 2025/log"
    mkdir -p "$HOME/.config/mole"
    echo '~/.cache/tools/E* 2026/' > "$HOME/.config/mole/whitelist"
    local rules='mole_whitelist_load
        clean_rule "Current logs" "$HOME/.cache/tools/Editor 2026/log" "moletestowner"
        clean_rule "Older logs" "$HOME/.cache/tools/Editor 2025/log" "moletestowner"'
    mole_run clean "DRY_RUN=true; $rules"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Current logs · would skip (whitelist)"* ]]
    [[ "$output" == *"Older logs · "*"KB dry"* ]]
    [ -f "$cache/Editor 2025/log/entry/blob" ]

    mole_run clean "$rules"
    [ "$status" -eq 0 ]
    [ -f "$cache/Editor 2026/log/entry/blob" ]
    [ ! -e "$cache/Editor 2025/log/entry" ]
}

@test "glob ancestors protect children only at a directory boundary" {
    mkdir -p "$HOME/.config/mole"
    echo '~/.cache/profile-?/data' > "$HOME/.config/mole/whitelist"
    mole_run clean '
        mole_whitelist_load
        for path in profile-a/data/log/entry profile-a/database/log profile-ab/data/log; do
            if mole_whitelist_keeps_child "$HOME/.cache/$path"; then
                echo "$path"
            fi
        done
    '
    [ "$status" -eq 0 ]
    [ "$output" = profile-a/data/log/entry ]
}

@test "a whitelisted path keeps single children: a folder under a rule, a Mac-style glob, a path inside" {
    make_cache "$HOME/.cache/thumbnails/large"
    make_cache "$HOME/.cache/thumbnails/normal"
    make_cache "$HOME/.npm/_cacache/index-v5"
    make_cache "$HOME/.npm/_cacache/content-v2"
    make_cache "$HOME/.cache/moletool/keep/inner"
    make_cache "$HOME/.cache/moletool/other"
    make_cache "$HOME/.cache/moletool/wild/keep"
    make_cache "$HOME/.cache/moletool/wild2"
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "~/.cache/thumbnails/large" "~/.npm/_cacache/*" "~/.cache/moletool/keep/inner" "~/.cache/moletool/w*d/keep" > "$HOME/.config/mole/whitelist"
    run_three='mole_whitelist_load
clean_rule "Thumbnails" "$HOME/.cache/thumbnails" "moletestowner"
clean_rule "npm cache" "$HOME/.npm/_cacache" "moletestowner"
clean_rule "Mole tool cache" "$HOME/.cache/moletool" "moletestowner"'
    mole_run clean "DRY_RUN=true; $run_three"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Thumbnails · "*"KB dry"* ]]
    [[ "$output" != *"Thumbnails · 2 items"* ]]
    [[ "$output" == *"npm cache · would skip (whitelist)"* ]]
    [[ "$output" == *"Mole tool cache · 2 items, "*"KB dry"* ]]
    mole_run clean "$run_three"
    [ "$status" -eq 0 ]
    [[ "$output" == *"npm cache · skipped (whitelist)"* ]]
    [ -f "$HOME/.cache/thumbnails/large/entry/blob" ]
    [ ! -e "$HOME/.cache/thumbnails/normal" ]
    [ -f "$HOME/.npm/_cacache/index-v5/entry/blob" ]
    [ -f "$HOME/.npm/_cacache/content-v2/entry/blob" ]
    [ -f "$HOME/.cache/moletool/keep/inner/entry/blob" ]
    [ ! -e "$HOME/.cache/moletool/other" ]
    # A wildcard in the child's own segment: ~/.cache/moletool/w*d/keep keeps wild.
    [ -f "$HOME/.cache/moletool/wild/keep/entry/blob" ]
    [ ! -e "$HOME/.cache/moletool/wild2" ]
}

@test "whitelist checks per rule and per child start no subshell; patterns are worked out at load" {
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "Thumbnails" "~/.cache/a/" "/opt/b" > "$HOME/.config/mole/whitelist"
    mole_run clean 'mole_whitelist_load; printf "%s\n" "${MOLE_WHITELIST_PATTERNS[@]}"; echo ---; declare -f mole_whitelisted mole_whitelist_keeps_child'
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$HOME/.cache/a" ]
    [ "${lines[1]}" = "/opt/b" ]
    [ "${lines[2]}" = "---" ]
    body="${output#*---}"
    # $( ... ) or backticks would fork; $(( )) is arithmetic.
    [ -z "$(grep -E '\$\([^(]|`' <<< "$body")" ]
}

@test "config IO: a hidden whitelist is not an absent whitelist" {
    mkdir -p "$HOME/.config/mole"
    echo Trash > "$HOME/.config/mole/whitelist"
    chmod 000 "$HOME/.config"
    mole_run clean 'mole_whitelist_load && echo loaded || echo refused'
    chmod 700 "$HOME/.config"
    [ "$output" = refused ]
    mole_run clean 'mole_whitelist_load; mole_whitelisted Trash'
    [ "$status" -eq 0 ]
}

@test "config IO: a failed whitelist read discards even valid lines" {
    mkdir -p "$HOME/.config/mole"
    printf 'Trash\nThumbnails' > "$HOME/.config/mole/whitelist"
    mole_run clean '
        cat() { echo Trash; return 1; }
        rc=0
        mole_whitelist_load || rc=$?
        echo "$rc:${#MOLE_WHITELIST[@]}"
    '
    [ "$output" = "1:0" ]
    mole_run clean 'mole_whitelist_load; mole_whitelisted Thumbnails'
    [ "$status" -eq 0 ]
}

@test "config IO: saving cannot move a whitelist into a replacement directory" {
    mkdir -p "$HOME/.config/mole/whitelist"
    mole_run clean 'mole_whitelist_save Trash'
    [ "$status" -ne 0 ]
    [ -z "$(find "$HOME/.config/mole" -name '.whitelist.*')" ]
}

@test "an unreadable whitelist stops clean before anything is removed" {
    make_cache "$HOME/.cache/thumbnails"
    mkdir -p "$HOME/.config/mole/whitelist"
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO" bash "$MOLE_TEST_REPO/bin/clean.sh" < /dev/null'
    [ "$status" -ne 0 ]
    [ -f "$HOME/.cache/thumbnails/entry/blob" ]
}

@test "flatpak unused runtimes are removed only when flatpak and a user installation exist" {
    # Neither the host's flatpak nor its system installation is part of this.
    hide_host_command flatpak
    local nosys='SYSTEM_FLATPAK_DIR="'"$TEST_ROOT"'/no-system-flatpak"; '
    mole_run clean "$nosys"'DRY_RUN=true; clean_system'
    [[ "$output" != *"Flatpak"* ]]

    fake_command flatpak 'echo "$*" >> "'"$TEST_ROOT"'/flatpak.log"'
    mole_run clean "$nosys"'clean_system'
    [ ! -e "$TEST_ROOT/flatpak.log" ]

    mkdir -p "$HOME/.local/share/flatpak/repo"
    mole_run clean "$nosys"'clean_system'
    grep -qx -- "uninstall --user --unused --noninteractive" "$TEST_ROOT/flatpak.log"
    [ -z "$(grep -- "--system" "$TEST_ROOT/flatpak.log")" ]
}

@test "Ctrl-C stops clean while uv, pnpm, go or flatpak is still cleaning" {
    local started="$TEST_ROOT/started" hang='touch "'"$TEST_ROOT"'/started"; exec sleep 30'
    mkdir -p "$HOME/.cache/uv" "$HOME/go/pkg/mod/example.com" "$HOME/.local/share/flatpak/repo" "$HOME/.local/share/pnpm/store"
    fake_command pnpm "[[ \"\$*\" == 'store path' ]] && { echo \"\$HOME/.local/share/pnpm/store\"; exit; }; $hang"
    fake_command stat '[[ "$*" == "-f -c %T "* ]] && { echo ext4; exit 0; }; exec /usr/bin/stat "$@"'
    head -c 65536 /dev/zero > "$HOME/go/pkg/mod/example.com/blob"
    fake_command uv "[[ \"\$1 \$2\" == 'cache dir' ]] && { echo \"\$HOME/.cache/uv\"; exit; }; $hang"
    fake_command go "[[ \"\$1\" == env ]] && { printf '%s\n' \"\$HOME/go/pkg/mod\" \"\$HOME/go\"; exit; }; $hang"
    fake_command flatpak "$hang"

    local call idle='rule_owner_state() { return 1; }; '
    for call in \
        'clean_rule "uv cache" "$HOME/.cache/uv" "uv,uvx" "tool:uv"' \
        'clean_rule "pnpm store" "$HOME/.local/share/pnpm/store" "js-pm" "tool:pnpm"' \
        'mole_mount_within() { return 1; }; clean_go_modcache "Go module cache" "$HOME/go/pkg/mod" "go"' \
        'clean_flatpak_unused'; do
        rm -f -- "$started"
        run python3 "$MOLE_TEST_REPO/tests/clean_interrupt_pty.py" "$idle$call" "$started"
        [[ "$output" == *"status=130"* && "$output" != *NEXT-STEP* ]] || {
            echo "$call: $output"
            return 1
        }
    done
    # pnpm's scratch folder goes with it.
    [ -z "$(ls "$HOME/.cache/mole" 2> /dev/null)" ]
}

@test "the system Flatpak installation is only reported: nothing runs sudo flatpak, the prompt omits it" {
    mkdir -p "$TEST_ROOT/sysflatpak/repo" "$HOME/.local/share/flatpak/repo"
    fake_command flatpak 'echo "$*" >> "'"$TEST_ROOT"'/flatpak.log"; [[ "$1" == list ]] && echo org.gnome.Platform/x86_64/48; exit 0'
    fake_command sudo 'echo "$*" >> "'"$TEST_ROOT"'/sudo.log"; [[ "$1" == -* ]] && exit 0; exec "$@"'
    fake_command paccache 'exit 0'
    fake_command journalctl 'exit 0'
    mole_run clean 'SYSTEM_FLATPAK_DIR="'"$TEST_ROOT"'/sysflatpak"; SYSTEM_READY=true; clean_system; echo "label=[$(sudo_items_label)]"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Unused Flatpak runtimes (system) · "*"sudo flatpak uninstall --system --unused"* ]]
    [[ "$output" != *"label=["*"Flatpak"* ]]
    [ -z "$(grep -- flatpak "$TEST_ROOT/sudo.log" 2> /dev/null)" ]
    [ -z "$(grep -- "uninstall.*--system" "$TEST_ROOT/flatpak.log")" ]
    grep -qx -- "uninstall --user --unused --noninteractive" "$TEST_ROOT/flatpak.log"
    mole_run clean 'SYSTEM_FLATPAK_DIR="'"$TEST_ROOT"'/sysflatpak"; DRY_RUN=true; clean_system'
    [[ "$output" == *"sudo flatpak uninstall --system --unused"* ]]
    [ -z "$(grep -- flatpak "$TEST_ROOT/sudo.log" 2> /dev/null)" ]
}

@test "Docker reclaimable uses decimal units without changing Podman" {
    mkdir -p "$HOME/.local/share/containers"
    fake_command docker 'printf "Images\t494.5MB (50%%)\n"'
    fake_command podman 'printf "Images\t200MB (50%%)\n"'
    mole_run clean 'docker_daemon_present() { return 0; }; report_container_storage'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Docker reclaimable"*"494.5MB"*"docker system prune"* ]]
    [[ "$output" == *"Podman reclaimable"*"209.7MB"*"podman system prune"* ]]
    fake_command docker 'printf "Images\t0.3GB (10%%)\nContainers\t194500kB (20%%)\n"'
    mole_run clean 'docker_daemon_present() { return 0; }; report_container_storage'
    [[ "$output" == *"Docker reclaimable"*"494.5MB"* ]]
}

@test "container storage: podman is not asked before its storage exists, docker not without a socket" {
    fake_command podman 'echo "$*" >> "'"$TEST_ROOT"'/podman.log"; printf "Images\t200MB (50%%)\n"'
    fake_command docker 'echo "$*" >> "'"$TEST_ROOT"'/docker.log"; printf "Images\t300MB (50%%)\n"'
    mole_run clean 'unset DOCKER_HOST; MOLE_DOCKER_SYSTEM_SOCKETS="'"$TEST_ROOT"'/no.sock"; XDG_RUNTIME_DIR="'"$TEST_ROOT"'/run"; report_container_storage'
    [ "$status" -eq 0 ]
    [ ! -e "$TEST_ROOT/podman.log" ]
    [ ! -e "$HOME/.local/share/containers" ]
    [ ! -e "$TEST_ROOT/docker.log" ]
    mkdir -p "$HOME/.local/share/containers"
    python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$TEST_ROOT/d.sock"
    mole_run clean 'DOCKER_HOST="unix://'"$TEST_ROOT"'/d.sock"; report_container_storage'
    grep -q "system df" "$TEST_ROOT/podman.log"
    grep -q "system df" "$TEST_ROOT/docker.log"
    [[ "$output" == *"Podman reclaimable"* && "$output" == *"Docker reclaimable"* ]]
    # Docker Desktop's socket.
    rm -f "$TEST_ROOT/docker.log"
    mkdir -p "$HOME/.docker/desktop"
    python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$HOME/.docker/desktop/docker.sock"
    mole_run clean 'unset DOCKER_HOST; MOLE_DOCKER_SYSTEM_SOCKETS="'"$TEST_ROOT"'/no.sock"; XDG_RUNTIME_DIR="'"$TEST_ROOT"'/run"; report_container_storage'
    grep -q "system df" "$TEST_ROOT/docker.log"
}

@test "old versions stay when the timestamp listing fails after emitting names" {
    local root="$HOME/versions"
    for name in 1.0 2.0 3.0; do make_cache "$root/$name"; done
    ln -s "$root/3.0" "$HOME/current"
    fake_command find '
        if [[ "$1" == "$HOME/versions" ]]; then
            printf "2\t2.0\0%s\t1.0\0" 1
            exit 1
        fi
        exec /usr/bin/find "$@"'
    mole_run clean 'mole_running_exes() { return 0; }
        clean_rule "Old versions" "$HOME/versions" "" "versions:$HOME/current"'
    [ "$status" -eq 0 ]
    [ -f "$root/1.0/entry/blob" ]
    [ -f "$root/2.0/entry/blob" ]
}

@test "old agent versions: the active one and the newest other stay" {
    v="$HOME/.local/share/claude/versions"
    mkdir -p "$v" "$HOME/.local/bin"
    for n in 1.0.0 1.1.0 1.2.0 1.3.0; do head -c 65536 /dev/zero > "$v/$n"; done
    touch -d '4 days ago' "$v/1.0.0"
    touch -d '3 days ago' "$v/1.1.0"
    touch -d '2 days ago' "$v/1.3.0"
    touch -d '1 days ago' "$v/1.2.0"
    ln -s "$v/1.3.0" "$HOME/.local/bin/claude"
    mole_run clean 'clean_user_rules'
    [ "$status" -eq 0 ]
    [ -f "$v/1.3.0" ]
    [ -f "$v/1.2.0" ]
    [ ! -e "$v/1.1.0" ]
    [ ! -e "$v/1.0.0" ]
}

@test "version path records keep active and running names with newlines" {
    local v="$HOME/versions"
    mkdir -p "$v"
    touch "$v/1" "$v/2" "$v/3" "$v/1"$'\n' "$v/2"$'\nrun'
    touch -d tomorrow "$v/3"
    ln -s "$v/1"$'\n' "$HOME/current"
    fake_proc "$HOME/proc" 123 "$(id -u)" agent "$v/2"$'\nrun'
    mole_run clean '
        _MOLE_PROC_ROOT="$HOME/proc"
        mole_select_old_versions "$HOME/versions" "$HOME/current" | tr "\0" "\n"
    '
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "version path records skip ambiguous entries without losing ordinary candidates" {
    local v="$HOME/versions"
    mkdir -p "$v"
    touch "$v/1" "$v/4" "$v/3" "$v/2"$'\nrun'
    touch -d tomorrow "$v/3"
    ln -s "$v/1" "$HOME/current"
    fake_proc "$HOME/proc" 123 "$(id -u)" agent "$v/2"$'\nrun'
    mole_run clean '
        _MOLE_PROC_ROOT="$HOME/proc"
        mole_select_old_versions "$HOME/versions" "$HOME/current" | tr "\0" "\n"
    '
    [ "$status" -eq 0 ]
    [ "$output" = "$HOME/versions/4" ]
}

@test "old agent versions: unreadable /proc selects nothing, a non-dumpable runner keeps its version" {
    v="$HOME/.local/share/claude/versions"
    mkdir -p "$v" "$HOME/.local/bin"
    for n in 1.0.0 1.1.0 1.2.0 1.3.0; do head -c 65536 /dev/zero > "$v/$n"; done
    touch -d '4 days ago' "$v/1.0.0"
    touch -d '3 days ago' "$v/1.1.0"
    touch -d '2 days ago' "$v/1.3.0"
    touch -d '1 days ago' "$v/1.2.0"
    ln -s "$v/1.3.0" "$HOME/.local/bin/claude"
    mole_run clean '_MOLE_PROC_ROOT="$HOME/none"; mole_select_old_versions "$HOME/.local/share/claude/versions" "$HOME/.local/bin/claude" | tr "\0" "\n"'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    mole_run clean '_MOLE_PROC_ROOT="$HOME/none"; clean_rule "Claude Code old versions" "$HOME/.local/share/claude/versions" "" "versions:$HOME/.local/bin/claude"'
    [[ "$output" == *"Claude Code old versions · skipped (process state unknown)"* ]]
    [ -f "$v/1.0.0" ] && [ -f "$v/1.1.0" ]
    fake_proc "$TEST_ROOT/proc" 100 "$(id -u)" 1.1.0 -
    mole_run clean '_MOLE_PROC_ROOT="'"$TEST_ROOT"'/proc"; mole_select_old_versions "$HOME/.local/share/claude/versions" "$HOME/.local/bin/claude" | tr "\0" "\n"'
    [ "$status" -eq 0 ]
    [ "$output" = "$v/1.0.0" ]
}

@test "Node cache owners remain visible after a process title change" {
    export PROC="$TEST_ROOT/proc"
    fake_command pgrep 'exit 1'
    fake_proc "$PROC" 101 "$UID" "PM2 daemon" /usr/bin/node "PM2 daemon"
    make_cache "$HOME/.cache/vite"
    mole_run clean '
        _MOLE_PROC_ROOT=$PROC
        row=$(mole_developer_rules | grep "|Vite cache|") || exit 3
        clean_rule "Vite cache" "$HOME/.cache/vite" "${row##*|}"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"is running"* ]]
    [ -f "$HOME/.cache/vite/entry/blob" ]
    mole_run clean '_MOLE_PROC_ROOT=$PROC; rule_owner_state yarn'
    [ "$status" -eq 1 ]
}

# Runs the npm rule's own owners against the fake /proc in $PROC.
npm_rule='
    _MOLE_PROC_ROOT=$PROC
    owners=$(mole_developer_rules | awk -F"|" "\$2 == \"npm cache\" { print \$4 }")
    [[ -n "$owners" ]] || exit 3
    clean_rule "npm cache" "$HOME/.npm/_cacache" "$owners"'

@test "a server's own node does not keep the npm cache, an installing npm does" {
    export PROC="$TEST_ROOT/proc"
    fake_command pgrep 'exit 1'
    fake_command ps 'echo "  40"'
    fake_proc "$PROC" 101 "$UID" "node" /usr/bin/node node /srv/bot/server.js
    fake_proc "$PROC" 102 "$UID" "PM2 daemon" /usr/bin/node "PM2 v6: God Daemon"
    fake_proc "$PROC" 103 "$((UID + 1))" "npm install x" /usr/bin/node "npm install x"
    make_cache "$HOME/.npm/_cacache"
    # npm renames itself in one argument; pnpm, Yarn and Corepack run as scripts.
    local argv
    for argv in "npm install left-pad" "node|/usr/lib/node_modules/npm/bin/npx-cli.js|tool" "node|/usr/bin/pnpm|add|x" \
        "node|/home/u/.cache/node/corepack/v1/yarn/1.22.22/bin/yarn.js" "/opt/bin/pnpm|install" "node|/r/.yarn/releases/yarn-4.5.0.cjs"; do
        rm -rf "$PROC/104"
        IFS='|' read -ra words <<< "$argv"
        fake_proc "$PROC" 104 "$UID" "x" /usr/bin/x "${words[@]}"
        mole_run clean "$npm_rule"
        [ "$status" -eq 0 ]
        [[ "$output" == *"npm cache · skipped while "*" is running"* ]] || { echo "not seen: $argv"; return 1; }
    done
    [ -f "$HOME/.npm/_cacache/entry/blob" ]
    rm -rf "$PROC/104"
    mole_run clean "$npm_rule"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/.npm/_cacache/entry" ]
}

@test "an npm that has run for over an hour is a server's parent, an unknown age or command line keeps the cache" {
    export PROC="$TEST_ROOT/proc"
    fake_command pgrep 'exit 1'
    fake_proc "$PROC" 101 "$UID" "npm exec server" /usr/bin/node "npm exec server"
    make_cache "$HOME/.npm/_cacache"
    fake_command ps 'exit 1'
    mole_run clean "$npm_rule"
    [[ "$output" == *"skipped while npm is running"* ]]
    fake_command ps 'echo 3599'
    mole_run clean "$npm_rule"
    [[ "$output" == *"skipped while npm is running"* ]]
    fake_command ps 'echo 3600'
    fake_proc "$PROC" 102 "$UID" node -
    mole_run clean "$npm_rule"
    [[ "$output" == *"process state unknown"* ]]
    [ -f "$HOME/.npm/_cacache/entry/blob" ]
    rm -rf "$PROC/102"
    mole_run clean "$npm_rule"
    [ ! -e "$HOME/.npm/_cacache/entry" ]
}

@test "a dead npm its parent never reaped does not keep the npm cache" {
    export PROC="$TEST_ROOT/proc"
    fake_command pgrep 'exit 1'
    fake_proc "$PROC" 101 "$UID" npm -
    make_cache "$HOME/.npm/_cacache"
    mole_run clean "$npm_rule"
    [[ "$output" == *"process state unknown"* ]]
    printf 'State:\tZ (zombie)\n' >> "$PROC/101/status"
    mole_run clean "$npm_rule"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/.npm/_cacache/entry" ]
}

@test "pnpm: only store prune runs, offline, with an empty cache folder, and never under a pnpx server or on btrfs" {
    export PROC="$TEST_ROOT/proc" CALLS="$TEST_ROOT/calls" STORE="$HOME/.local/share/pnpm/store/v10"
    mkdir -p "$PROC/self"
    make_cache "$STORE"
    fake_command pgrep 'case "${!#}" in "$BUSY") exit 0 ;; *) exit 1 ;; esac'
    # Like pnpm, needs a folder it can write to.
    fake_command pnpm ': > ./probe || exit 226; [ -f pnpm-workspace.yaml ] || exit 1
        [ "$COREPACK_HOME" = "$HOME/.cache/node/corepack" ] || exit 1
        echo "net=$COREPACK_ENABLE_NETWORK cache=${XDG_CACHE_HOME#"$PWD"} $*" | sed "s|$PWD|.|g" >> "$CALLS"
        [ "$*" = "store path" ] && echo "$STORE"; exit 0'
    fake_command stat '[[ "$*" == "-f -c %T "* ]] && { echo "${FS:-ext4}"; exit 0; }; exec /usr/bin/stat "$@"'
    rule='_MOLE_PROC_ROOT=$PROC; IFS="|" read -r _ l r o s < <(mole_developer_rules | grep "|pnpm store|"); clean_rule "$l" "$r" "$o" "$s"'
    mole_run clean "DRY_RUN=true; $rule"
    [[ "$output" == *"pnpm store · would run pnpm store prune"* ]]
    [ "$(cat "$CALLS")" = "net=0 cache=/cache store path" ]
    for BUSY in pnpx pnx "[ ]dlx[ ]" /pnpm/dlx/; do
        export BUSY
        mole_run clean "$rule"
        [[ "$output" == *"pnpm store · skipped while pnpx is running"* ]]
    done
    export BUSY=none
    for fs in btrfs xfs bcachefs; do FS=$fs mole_run clean "$rule"; done
    mkdir -p "$HOME/.config/mole"
    echo "$STORE/entry" > "$HOME/.config/mole/whitelist"
    mole_run clean "mole_whitelist_load; $rule"
    [[ "$output" == *"pnpm store · skipped (whitelist)"* ]]
    ln -s "$STORE" "$HOME/linked"
    STORE="$HOME/linked" mole_run clean "$rule"
    [ "$(grep -c prune "$CALLS")" -eq 0 ]
    mole_run clean "$rule"
    [ "$status" -eq 0 ]
    [ "$(tail -1 "$CALLS")" = "net=0 cache=/cache --config.cache-dir=./cache store prune" ]
    [ -f "$STORE/entry/blob" ]
    [ -z "$(ls "$HOME/.cache/mole")" ]
    grep -q "pnpm store prune" "$HOME/.local/state/mole/operations.log"
    # A store outside the home is left alone.
    export STORE=/usr
    : > "$CALLS"
    mole_run clean "$rule"
    [ "$(grep -c . "$CALLS")" -eq 1 ]
}

@test "uv: a uv.toml where Mole runs cannot point the prune at another folder" {
    export CALLS="$TEST_ROOT/calls"
    mkdir -p "$TEST_ROOT/project" "$TEST_ROOT/victim" "$HOME/.cache/uv" "$HOME/Documents"
    echo "$TEST_ROOT/victim" > "$TEST_ROOT/project/uv.toml"
    fake_command pgrep 'exit 1'
    # Like uv, reads the folder from a uv.toml in the current folder.
    fake_command uv 'if [ -f uv.toml ]; then dir=$(cat uv.toml); else dir="${UV_CACHE_DIR:-$HOME/.cache/uv}"; fi
        [ "$1" = --cache-dir ] && { dir="$2"; shift 2; }
        if [ "$2" = dir ]; then echo "$dir"; else echo "prune $dir" >> "$CALLS"; fi'
    rule='cd "$MOLE_TEST_ROOT/project"; clean_rule "uv cache" "$HOME/.cache/uv" "uv,uvx" tool:uv'
    export MOLE_TEST_ROOT="$TEST_ROOT"
    mole_run clean "$rule"
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLS")" = "prune $HOME/.cache/uv" ]
    ln -s "$TEST_ROOT/victim" "$HOME/link"
    for dir in "$TEST_ROOT/victim" "$HOME" "$HOME/link" "$HOME/.config"; do
        UV_CACHE_DIR="$dir" mole_run clean "$rule"
    done
    [ "$(grep -c . "$CALLS")" -eq 1 ]
    # The user's own setting names a folder that also holds other files.
    make_uv_cache "$HOME/shared"
    UV_CACHE_DIR="$HOME/shared" mole_run clean "$rule"
    [ "$(tail -1 "$CALLS")" = "prune $HOME/shared" ]
    for name in models models-v2 notes.txt .data archive-v0.bak; do
        : > "$HOME/shared/$name"
        UV_CACHE_DIR="$HOME/shared" mole_run clean "$rule"
        [[ "$output" == *"uv cache · left alone, ~/shared holds more than uv's cache"* ]] || { echo "pruned with $name: $output"; return 1; }
        rm "$HOME/shared/$name"
    done
    [ "$(grep -c . "$CALLS")" -eq 2 ]
}

@test "Node owner fallback checks the real uid, exact basename and visibility" {
    export PROC="$TEST_ROOT/proc"
    fake_command pgrep 'exit 1'
    fake_proc "$PROC" 101 "$((UID + 1))" "server" /bin/node
    fake_proc "$PROC" 102 "$UID" "server" /bin/mynode
    mole_run clean '_MOLE_PROC_ROOT=$PROC; rule_owner_state node'
    [ "$status" -eq 1 ]
    fake_proc "$PROC" 103 "$UID" "server" -
    mole_run clean '_MOLE_PROC_ROOT=$PROC; rule_owner_state node'
    [ "$status" -eq 2 ]
}

@test "Node preview reuses its probe but real cleanup probes again" {
    export PROC="$TEST_ROOT/proc"
    fake_command pgrep 'exit 1'
    fake_proc "$PROC" 101 "$UID" "server" /bin/server
    mole_run clean '
        _MOLE_PROC_ROOT=$PROC
        DRY_RUN=true
        rule_owner_state node || echo "before=$?"
        ln -sfn /bin/node "$PROC/101/exe"
        rule_owner_state npm,node || echo "preview=$?"
        DRY_RUN=false
        rule_owner_state npm,node'
    [ "$status" -eq 0 ]
    [ "$output" = $'before=1\npreview=1' ]
}

@test "folder-style agent versions: a hidden node or cursor-agent process keeps every version" {
    v="$HOME/.local/share/cursor-agent/versions"
    mkdir -p "$HOME/.local/bin"
    for n in 2025.1.1 2025.1.2 2025.1.3 2025.1.4; do make_cache "$v/$n"; done
    touch -d '4 days ago' "$v/2025.1.1"
    touch -d '3 days ago' "$v/2025.1.2"
    touch -d '2 days ago' "$v/2025.1.4"
    touch -d '1 days ago' "$v/2025.1.3"
    ln -s "$v/2025.1.4/cursor-agent" "$HOME/.local/bin/cursor-agent"
    touch "$v/2025.1.4/cursor-agent"
    rule='clean_rule "Cursor Agent old versions" "$HOME/.local/share/cursor-agent/versions" "" "versions:$HOME/.local/bin/cursor-agent"'
    for comm in node cursor-agent; do
        rm -rf "$TEST_ROOT/proc"
        fake_proc "$TEST_ROOT/proc" 100 "$(id -u)" "$comm" -
        mole_run clean '_MOLE_PROC_ROOT="'"$TEST_ROOT"'/proc"; '"$rule"
        [[ "$output" == *"Cursor Agent old versions · skipped (process state unknown)"* ]]
        [ -d "$v/2025.1.1" ] && [ -d "$v/2025.1.2" ]
    done
    # Another hidden process does not block.
    rm -rf "$TEST_ROOT/proc"
    fake_proc "$TEST_ROOT/proc" 100 "$(id -u)" keepassxc -
    mole_run clean '_MOLE_PROC_ROOT="'"$TEST_ROOT"'/proc"; '"$rule"
    [ ! -e "$v/2025.1.1" ] && [ ! -e "$v/2025.1.2" ]
    [ -d "$v/2025.1.3" ] && [ -d "$v/2025.1.4" ]
}

@test "old agent versions are kept when the active link is missing" {
    v="$HOME/.local/share/claude/versions"
    mkdir -p "$v"
    for n in 1.0.0 1.1.0 1.2.0; do head -c 65536 /dev/zero > "$v/$n"; done
    mole_run clean 'clean_user_rules'
    [ -f "$v/1.0.0" ] && [ -f "$v/1.1.0" ] && [ -f "$v/1.2.0" ]
}

@test "obsolete extensions require a complete object and a top-level boolean" {
    local root="$HOME/.vscode/extensions"
    for name in nested number string stale; do make_cache "$root/$name"; done
    local rule='clean_rule "Obsolete extensions" "$HOME/.vscode/extensions" "" obsolete'
    for data in '{"stale":true,' '{"stale":true,"stale":false}' '{"stale":true,"bad":NaN}'; do
        printf '%s' "$data" > "$root/.obsolete"
        mole_run clean "$rule"
        [ "$status" -eq 0 ]
        [ -f "$root/stale/entry/blob" ]
    done
    printf '{"other":{"nested":true},"number":1,"string":"true","stale":true}' > "$root/.obsolete"
    mole_run clean "$rule"
    [ "$status" -eq 0 ]
    for name in nested number string; do [ -f "$root/$name/entry/blob" ]; done
    [ ! -e "$root/stale" ]
}

@test "editor extensions go only when .obsolete lists them" {
    e="$HOME/.vscode/extensions"
    make_cache "$e/ms-python.python-1.0.0"
    make_cache "$e/ms-python.python-2.0.0"
    printf '{"ms-python.python-1.0.0":true,"../escape":true}' > "$e/.obsolete"
    mole_run clean 'clean_user_rules'
    [ ! -e "$e/ms-python.python-1.0.0" ]
    [ -f "$e/ms-python.python-2.0.0/entry/blob" ]
}

@test "unknown large cache folders are listed with their size, never removed" {
    mkdir -p "$HOME/.cache/bigtool" "$HOME/.cache/huggingface"
    head -c 110000000 /dev/zero > "$HOME/.cache/bigtool/blob"
    head -c 1000 /dev/zero > "$HOME/.cache/huggingface/small"
    mole_run clean 'CLEAN_TEMP_DIR=/nonexistent; report_not_cleaned'
    [[ "$output" == *"Not cleaned"* ]]
    [[ "$output" == *"~/.cache/bigtool"*"MB"* ]]
    [[ "$output" != *"huggingface"* ]]
    [ -f "$HOME/.cache/bigtool/blob" ]
}

@test "agent worktrees, OpenCode's database and large temp folders are listed, never removed" {
    wt="$HOME/www/app/.claude/worktrees"
    db="$HOME/.local/share/opencode/opencode.db"
    tmpdir="$TEST_ROOT/tmp"
    mkdir -p "$wt/a" "$HOME/.codex/worktrees/b" "${db%/*}" "$tmpdir/run1" "$tmpdir/small"
    echo '{}' > "$HOME/www/app/package.json"
    for f in "$wt/a/blob" "$db" "$tmpdir/run1/blob"; do head -c 3000000 /dev/zero > "$f"; done
    head -c 1000 /dev/zero > "$tmpdir/small/blob"
    head -c 1000 /dev/zero > "$HOME/.codex/worktrees/b/blob"
    # The real threshold is 500MB; the test shrinks it to 2MB.
    code='CLEAN_TEMP_DIR="'"$tmpdir"'"; stat() { if [[ "$*" == *"%T"* ]]; then echo ext4; else command stat "$@"; fi; }
        mole_c() { if [[ "$1" == stat ]]; then "$@"; else LC_ALL=C LANG=C command "$@"; fi; }; report_not_cleaned'
    sed 's/^readonly CLEAN_LEFTOVER_MIN_KB=.*/CLEAN_LEFTOVER_MIN_KB=2048/' "$MOLE_TEST_REPO/bin/clean.sh" > "$TEST_ROOT/clean.sh"
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO"; source "'"$TEST_ROOT"'/clean.sh"; '"$code"
    [ "$status" -eq 0 ]
    [[ "$output" == *"~/www/app/.claude/worktrees · "*"git worktree remove"* ]]
    [[ "$output" == *"~/.local/share/opencode/opencode.db · "*"chat history"* ]]
    [[ "$output" == *"$tmpdir/run1 · "* ]]
    [[ "$output" != *"$tmpdir/small"* ]]
    [[ "$output" != *".codex/worktrees"* ]]
    [ -f "$wt/a/blob" ] && [ -f "$db" ] && [ -f "$tmpdir/run1/blob" ]
    # What du cannot finish in time is named without a size.
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO"; source "'"$TEST_ROOT"'/clean.sh"; leftover_kb() { echo -1; }; '"$code"
    [[ "$output" == *"~/www/app/.claude/worktrees · size not measured"* ]]
    # du that ran out of time on the temp folder says so too.
    fake_command timeout 'case "$*" in *"du -xak"*) exit 124 ;; esac; exec /usr/bin/timeout "$@"'
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO"; source "'"$TEST_ROOT"'/clean.sh"; '"$code"
    rm "$TEST_ROOT/bin/timeout"
    [[ "$output" == *"$tmpdir · size not measured"* ]] || { echo "$output"; return 1; }
    # Files du may not read do not turn a small folder into an unmeasured one.
    mkdir "$HOME/.codex/worktrees/b/locked"; chmod 000 "$HOME/.codex/worktrees/b/locked"
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO"; source "'"$TEST_ROOT"'/clean.sh"; '"$code"
    chmod 700 "$HOME/.codex/worktrees/b/locked"
    [[ "$output" != *".codex/worktrees"* ]]
    # A temp folder in memory takes no disk space.
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO"; source "'"$TEST_ROOT"'/clean.sh"; '"${code/echo ext4/echo tmpfs}"
    [[ "$output" != *"$tmpdir/run1"* ]]
    # A whitelisted path is not listed.
    mkdir -p "$HOME/.config/mole"
    echo '~/.local/share/opencode/opencode.db' > "$HOME/.config/mole/whitelist"
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO"; source "'"$TEST_ROOT"'/clean.sh"; mole_whitelist_load; '"$code"
    [[ "$output" != *"opencode.db"* ]]
    printf '%s\n' "$HOME" "$tmpdir" > "$HOME/.config/mole/whitelist"
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO"; source "'"$TEST_ROOT"'/clean.sh"; mole_whitelist_load; '"$code"
    [[ "$output" != *"Not cleaned"* ]]
}

@test "the system Flatpak line stays quiet when the system installation has no runtime" {
    mkdir -p "$TEST_ROOT/sysflatpak/repo"
    fake_command flatpak 'exit 0'
    mole_run clean 'SYSTEM_FLATPAK_DIR="'"$TEST_ROOT"'/sysflatpak"; report_system_flatpak_unused; echo done'
    [ "$status" -eq 0 ]
    [[ "$output" != *"Unused Flatpak runtimes (system)"* ]]
}

@test "core dumps are counted from the stored files, not from the journal's crash records" {
    dumps="$TEST_ROOT/coredump"
    mkdir -p "$dumps"
    # The journal keeps a record of every crash after its file is gone.
    fake_command coredumpctl 'for i in {1..500}; do echo "Thu 2026-12-17 17:53:15 WET $i 997 1003 SIGABRT missing /usr/bin/crashd -"; done'
    mole_run clean 'COREDUMP_DIR="'"$dumps"'"; report_coredumps; echo done'
    [ "$status" -eq 0 ]
    [ "$output" = "done" ]

    head -c 1500000 /dev/zero > "$dumps/core.crashd.997.boot.1.1.zst"
    head -c 5000000 /dev/zero > "$dumps/other"
    mole_run clean 'COREDUMP_DIR="'"$dumps"'"; report_coredumps'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Core dumps · 1 dump, "*"1.5MB"* ]]

    head -c 1500000 /dev/zero > "$dumps/core.crashd.997.boot.2.2.zst"
    mole_run clean 'COREDUMP_DIR="'"$dumps"'"; report_coredumps'
    [[ "$output" == *"Core dumps · 2 dumps, "*"3.0MB"* ]]
    [ -f "$dumps/core.crashd.997.boot.1.1.zst" ]
    [ -f "$dumps/core.crashd.997.boot.2.2.zst" ]
}

# A btrfs root at $TEST_ROOT/sys that snapper snapshots, holding the package cache.
snapshotted_pkg_cache() {
    mkdir -p "$TEST_ROOT/sys/var/cache/pacman/pkg" "$TEST_ROOT/snapper/configs"
    printf '1 0 0:1 / / rw - ext4 /dev/vda1 rw\n2 1 0:2 / %s rw - %s /dev/vda2 rw\n' "$TEST_ROOT/sys" "$1" > "$TEST_ROOT/mountinfo"
    printf 'SUBVOLUME="%s"\n' "$TEST_ROOT/sys" > "$TEST_ROOT/snapper/configs/root"
    fake_command paccache 'echo "$*" >> "'"$TEST_ROOT"'/paccache.log"; echo "==> finished dry run: 3 candidates (disk space saved: 2.00 MiB)"'
    fake_command sudo '[[ "$1" == -* ]] && exit 0; exec "$@"'
}

pkg_cache_run() {
    mole_run clean '_MOLE_MOUNTINFO="'"$TEST_ROOT"'/mountinfo"
        _MOLE_SNAPPER_CONFIGS="'"$TEST_ROOT"'/snapper/configs"; _MOLE_SNAPPER_SYSCONFIGS=()
        PACMAN_CACHE_DIR="'"$TEST_ROOT"'/sys/var/cache/pacman/pkg"; SYSTEM_READY=true; '"$1"'
        clean_system_sudo_items true false; echo "total=$TOTAL_KB items=$TOTAL_ITEMS"'
}

@test "package cache on a snapshotted subvolume: removed, shown as held, not counted as freed" {
    snapshotted_pkg_cache btrfs
    pkg_cache_run 'DRY_RUN=true;'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Package cache, older versions · 3 items, 2.1MB"*"(keeps 2, freed as snapshots rotate)"* ]]
    [[ "$output" == *"total=0 items=3"* ]]
    [ -z "$(grep -- '-rk2' "$TEST_ROOT/paccache.log")" ]
    pkg_cache_run ''
    [[ "$output" == *"(keeps 2, freed as snapshots rotate)"* ]]
    [[ "$output" == *"total=0 items=3"* ]]
    grep -qx -- '-rk2' "$TEST_ROOT/paccache.log"
    grep -q "paccache -rk2, 3 files" "$HOME/.local/state/mole/operations.log"
}

@test "package cache off snapshots, or when the probe cannot tell, counts as freed" {
    snapshotted_pkg_cache ext4
    pkg_cache_run 'DRY_RUN=true;'
    [[ "$output" != *"snapshots"* ]]
    [[ "$output" == *"(keeps 2)"* ]]
    [[ "$output" == *"total=2048 items=3"* ]]
    snapshotted_pkg_cache btrfs
    rm "$TEST_ROOT/mountinfo"
    pkg_cache_run 'DRY_RUN=true;'
    [[ "$output" != *"snapshots"* ]]
    [[ "$output" == *"total=2048 items=3"* ]]
}

@test "sccache waits for its server and goes when idle; Playwright, Cypress and Puppeteer browsers are never cleaned" {
    make_cache "$HOME/.cache/ms-playwright/chromium-1140"
    make_cache "$HOME/.cache/Cypress/13.6.0"
    make_cache "$HOME/.cache/puppeteer/chrome/linux-131.0.6778.85"
    make_cache "$HOME/.cache/sccache/a"
    start_owner sccache
    mole_run clean 'clean_user_rules'
    [[ "$output" == *"sccache · skipped while sccache is running"* ]]
    [ -f "$HOME/.cache/sccache/a/entry/blob" ]
    kill "$OWNER_PID"; wait "$OWNER_PID" 2> /dev/null || true
    OWNER_PID=""

    mkdir -p "$HOME/.config/mole"
    echo "~/.cache/sccache" > "$HOME/.config/mole/whitelist"
    mole_run clean 'mole_whitelist_load; clean_user_rules'
    [[ "$output" == *"sccache · skipped (whitelist)"* ]]
    [ -f "$HOME/.cache/sccache/a/entry/blob" ]
    rm "$HOME/.config/mole/whitelist"
    mole_run clean 'clean_user_rules'
    [ ! -e "$HOME/.cache/sccache/a" ]
    # Like Mole CLI (macOS): a browser revision is a 100-500 MB re-download
    # and nothing proves the user is done with it.
    [ -f "$HOME/.cache/ms-playwright/chromium-1140/entry/blob" ]
    [ -f "$HOME/.cache/Cypress/13.6.0/entry/blob" ]
    [ -f "$HOME/.cache/puppeteer/chrome/linux-131.0.6778.85/entry/blob" ]
}

@test "Steam: only shadercache children go, once, never through ~/.steam/steam or out of the root" {
    s="$HOME/.local/share/Steam/steamapps"
    make_cache "$s/shadercache/570"
    make_cache "$s/common/Game"
    make_cache "$s/compatdata/570"
    make_cache "$HOME/.local/share/Steam/userdata/1"
    make_cache "$HOME/.local/share/Steam/config"
    make_cache "$TEST_ROOT/outside"
    ln -s "$TEST_ROOT/outside" "$s/shadercache/999"
    mkdir -p "$HOME/.steam"
    ln -s "$HOME/.local/share/Steam" "$HOME/.steam/steam"
    make_cache "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/shadercache/730"
    mole_run clean 'mole_gpu_shader_rules | grep Steam'
    [ "$status" -eq 0 ]
    [ "$(grep -c . <<< "$output")" -eq 2 ]
    [[ "$output" == *"|$s/shadercache|steam,steamwebhelper,fossilize_replay"* ]]
    [[ "$output" == *"|$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/shadercache|flatpak:com.valvesoftware.Steam"* ]]

    # Without --gpu-shaders the shader caches are not even looked at.
    mole_run clean 'clean_user_rules'
    [[ "$output" != *"Steam shader cache"* ]]
    [[ "$output" != *"GPU shaders"* ]]
    [ -f "$s/shadercache/570/entry/blob" ]

    start_owner steamwebhelper
    fake_command flatpak '[[ "$1" == ps ]] && echo com.valvesoftware.Steam'
    mole_run clean 'GPU_SHADERS=true; clean_user_rules'
    [[ "$output" == *"Steam shader cache · skipped while"*"is running"* ]]
    [ -f "$s/shadercache/570/entry/blob" ]
    [ -f "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/shadercache/730/entry/blob" ]
    kill "$OWNER_PID"; wait "$OWNER_PID" 2> /dev/null || true
    OWNER_PID=""

    fake_command flatpak '[[ "$1" == ps ]] && echo org.other.App'
    mole_run clean 'GPU_SHADERS=true; clean_user_rules'
    [ "$(grep -c "Steam shader cache" <<< "$output")" -eq 1 ]
    [ ! -e "$s/shadercache/570" ]
    [ ! -e "$s/shadercache/999" ]
    [ ! -e "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/shadercache/730" ]
    [ -d "$s/shadercache" ]
    [ -f "$TEST_ROOT/outside/entry/blob" ]
    for d in "$s/common/Game" "$s/compatdata/570" "$HOME/.local/share/Steam/userdata/1" "$HOME/.local/share/Steam/config"; do
        [ -f "$d/entry/blob" ]
    done
}

@test "Steam: a Steam folder that is a link out of the home is no rule" {
    make_cache "$TEST_ROOT/elsewhere/steamapps/shadercache/570"
    mkdir -p "$HOME/.local/share"
    ln -s "$TEST_ROOT/elsewhere" "$HOME/.local/share/Steam"
    mole_run clean 'mole_gpu_shader_rules | grep -c Steam || true'
    [ "$output" = "0" ]
}

@test "WebKitGTK: only the HTTP and media caches go; CacheStorage and HSTS stay" {
    w="$HOME/.cache/webkitgtk"
    for d in WebKitCache MediaCache CacheStorage HSTS AlternativeServices; do make_cache "$w/$d"; done
    start_owner WebKitNetworkProcess
    mole_run clean 'clean_user_rules'
    [[ "$output" == *"WebKitGTK cache · skipped while WebKitNetworkProcess is running"* ]]
    [ -f "$w/WebKitCache/entry/blob" ]
    kill "$OWNER_PID"; wait "$OWNER_PID" 2> /dev/null || true
    OWNER_PID=""
    mole_run clean 'clean_user_rules'
    [ "$(grep -c "WebKitGTK cache" <<< "$output")" -eq 1 ]
    [ ! -e "$w/WebKitCache/entry" ]
    [ ! -e "$w/MediaCache/entry" ]
    for d in CacheStorage HSTS AlternativeServices; do [ -f "$w/$d/entry/blob" ]; done
}

@test "the Firefox cache waits for each name the browser runs under, and goes once it stops" {
    local name
    make_cache "$HOME/.cache/mozilla/firefox/abc.default"
    for name in firefox firefox-esr firefox-bin; do
        start_owner "$name"
        mole_run clean 'clean_user_rules'
        kill "$OWNER_PID"; wait "$OWNER_PID" 2> /dev/null || true
        OWNER_PID=""
        [[ "$output" == *"Firefox cache · skipped while $name is running"* ]]
        [ -f "$HOME/.cache/mozilla/firefox/abc.default/entry/blob" ]
    done
    mole_run clean 'clean_user_rules'
    [[ "$output" != *"Firefox cache · skipped"* ]]
    [ -d "$HOME/.cache/mozilla/firefox" ]
    [ ! -e "$HOME/.cache/mozilla/firefox/abc.default" ]
}

@test "Thunderbird's network cache waits for Betterbird too, which shares it" {
    local name
    make_cache "$HOME/.cache/thunderbird/abc.default/cache2"
    for name in betterbird betterbird-bin; do
        start_owner "$name"
        mole_run clean 'clean_user_rules'
        kill "$OWNER_PID"; wait "$OWNER_PID" 2> /dev/null || true
        OWNER_PID=""
        [[ "$output" == *"Thunderbird cache · skipped while $name is running"* ]]
        [ -f "$HOME/.cache/thunderbird/abc.default/cache2/entry/blob" ]
    done
}

@test "Thunderbird, Telegram, Heroic and GNOME Software: caches go, profiles, keys and settings stay" {
    tb="$HOME/.cache/thunderbird/ab12.default-release"
    make_cache "$tb/cache2"
    make_cache "$tb/startupCache"
    make_cache "$HOME/.thunderbird/ab12.default-release/ImapMail"
    tg="$HOME/.local/share/TelegramDesktop/tdata"
    make_cache "$tg/user_data/cache/0"
    make_cache "$tg/user_data/media_cache/0"
    make_cache "$tg/user_data#2/cache/0"
    make_cache "$tg/user_data/settings"
    make_cache "$tg/D877F783D5D3EF8C"
    echo key > "$tg/key_datas"
    h="$HOME/.config/heroic"
    make_cache "$h/Cache"
    make_cache "$h/GPUCache"
    make_cache "$h/store_cache"
    echo '{}' > "$h/config.json"
    make_cache "$HOME/.cache/gnome-software/icons"

    start_owner telegram-desktop
    TG_PID=$OWNER_PID
    start_owner heroic
    mole_run clean 'clean_user_rules'
    kill "$TG_PID"; wait "$TG_PID" 2> /dev/null || true
    [[ "$output" == *"Telegram cache · skipped while telegram-desktop is running"* ]]
    [[ "$output" == *"Heroic cache · skipped while heroic is running"* ]]
    [ -f "$tg/user_data/cache/0/entry/blob" ]
    [ -f "$h/Cache/entry/blob" ]
    kill "$OWNER_PID"; wait "$OWNER_PID" 2> /dev/null || true
    OWNER_PID=""

    mole_run clean 'clean_user_rules'
    [ ! -e "$tb/cache2/entry" ]
    [ ! -e "$tg/user_data/cache/0" ]
    [ ! -e "$tg/user_data/media_cache/0" ]
    [ ! -e "$tg/user_data#2/cache/0" ]
    [ ! -e "$h/Cache/entry" ]
    [ ! -e "$h/GPUCache/entry" ]
    [ ! -e "$HOME/.cache/gnome-software/icons" ]
    for d in "$tb/startupCache" "$HOME/.thunderbird/ab12.default-release/ImapMail" "$tg/user_data/settings" "$tg/D877F783D5D3EF8C" "$h/store_cache"; do
        [ -f "$d/entry/blob" ]
    done
    [ -f "$tg/key_datas" ]
    [ -f "$h/config.json" ]
}

@test "Lutris and Wine: installer caches and .msi downloads go, shaders only with --gpu-shaders, sign-in tokens stay" {
    l="$HOME/.cache/lutris"
    make_cache "$l/shaders/wine"
    make_cache "$l/installer/some-game"
    make_cache "$l/gogdl"
    echo token > "$l/.gog.token"
    echo token > "$l/gogdl-auth.json"
    mkdir -p "$HOME/.cache/wine"
    head -c 65536 /dev/zero > "$HOME/.cache/wine/wine-gecko-2.47.4-x86_64.msi"
    make_cache "$HOME/.cache/wine/other"
    start_owner wineserver
    mole_run clean 'clean_user_rules'
    [[ "$output" == *"Lutris cache · skipped while"*"is running"* ]]
    [[ "$output" == *"Wine downloads · skipped while"*"is running"* ]]
    [ -f "$l/shaders/wine/entry/blob" ]
    [ -f "$HOME/.cache/wine/wine-gecko-2.47.4-x86_64.msi" ]
    kill "$OWNER_PID"; wait "$OWNER_PID" 2> /dev/null || true
    OWNER_PID=""

    mole_run clean 'clean_user_rules'
    [ "$(grep -c "Lutris cache" <<< "$output")" -eq 1 ]
    [ -f "$l/shaders/wine/entry/blob" ]
    mole_run clean 'GPU_SHADERS=true; clean_user_rules'
    [[ "$output" == *"GPU shaders"*"Lutris cache"* ]]
    [ ! -e "$l/shaders/wine" ]
    [ ! -e "$l/installer/some-game" ]
    [ ! -e "$HOME/.cache/wine/wine-gecko-2.47.4-x86_64.msi" ]
    [ -f "$l/.gog.token" ]
    [ -f "$l/gogdl-auth.json" ]
    [ -f "$l/gogdl/entry/blob" ]
    [ -f "$HOME/.cache/wine/other/entry/blob" ]
}

@test "snap caches: common and revision .cache become rules, never a linked revision, another folder or a linked .cache" {
    f="$HOME/snap/firefox"
    make_cache "$f/common/.cache/mozilla"
    make_cache "$f/1234/.cache/fontconfig"
    make_cache "$f/1234/.mozilla"
    ln -s 1234 "$f/current"
    ln -s 1234 "$f/9999"
    make_cache "$f/notarevision/.cache/x"
    mkdir -p "$f/1235"
    ln -s ../common/.cache "$f/1235/.cache"
    make_cache "$HOME/snap/Bad_Name/common/.cache/x"
    mole_run clean 'mole_snap_cache_rules'
    [ "$status" -eq 0 ]
    [ "$output" = "Snap apps|firefox snap cache|$f/1234/.cache|snap:firefox
Snap apps|firefox snap cache|$f/common/.cache|snap:firefox" ]
}

# fake_snap_proc <proc root> <pid> <cgroup line or -> <exe or ->
fake_snap_proc() {
    fake_proc "$1" "$2" "$(id -u)" app "$4"
    [[ "$3" == - ]] || printf '%s\n' "$3" > "$1/$2/cgroup"
}

@test "snap owner: a process in the snap's cgroup or running from /snap/<name>/ blocks; an unreadable cgroup cannot tell" {
    p="$TEST_ROOT/proc"
    scope="0::/user.slice/user-$(id -u).slice/user@$(id -u).service/app.slice"
    fake_snap_proc "$p" 100 "$scope/snap.firefox.firefox-1b2c.scope" -
    mole_run clean '_MOLE_PROC_ROOT="'"$p"'"; rc=0; mole_snap_running firefox || rc=$?; echo "rc=$rc"'
    [ "$output" = "rc=0" ]
    mole_run clean '_MOLE_PROC_ROOT="'"$p"'"; rc=0; mole_snap_running fire || rc=$?; echo "rc=$rc"'
    [ "$output" = "rc=1" ]

    rm -rf "$p"
    fake_snap_proc "$p" 100 "$scope/app-foot.scope" /snap/firefox/1234/usr/lib/firefox/firefox
    mole_run clean '_MOLE_PROC_ROOT="'"$p"'"; rc=0; mole_snap_running firefox || rc=$?; echo "rc=$rc"'
    [ "$output" = "rc=0" ]

    rm -rf "$p"
    fake_snap_proc "$p" 100 "$scope/app-foot.scope" /usr/bin/foot
    fake_snap_proc "$p" 101 - -
    mole_run clean '_MOLE_PROC_ROOT="'"$p"'"; rc=0; mole_snap_running firefox || rc=$?; echo "rc=$rc"'
    [ "$output" = "rc=2" ]
    mole_run clean '_MOLE_PROC_ROOT="'"$TEST_ROOT"'/noproc"; rc=0; mole_snap_running firefox || rc=$?; echo "rc=$rc"'
    [ "$output" = "rc=2" ]
}

@test "snap caches wait for the snap and go when it is not running" {
    f="$HOME/snap/firefox"
    make_cache "$f/common/.cache/mozilla"
    make_cache "$f/1234/.mozilla"
    p="$TEST_ROOT/proc"
    fake_snap_proc "$p" 100 "0::/user.slice/app.slice/snap.firefox.firefox-1b2c.scope" -
    mole_run clean '_MOLE_PROC_ROOT="'"$p"'"; clean_user_rules'
    [[ "$output" == *"firefox snap cache · skipped while firefox is running"* ]]
    [ -f "$f/common/.cache/mozilla/entry/blob" ]

    printf '%s\n' "0::/user.slice/app.slice/app-foot.scope" > "$p/100/cgroup"
    mole_run clean '_MOLE_PROC_ROOT="'"$p"'"; clean_user_rules'
    [[ "$output" == *"firefox snap cache"* ]]
    [ ! -e "$f/common/.cache/mozilla" ]
    [ -d "$f/common/.cache" ]
    [ -f "$f/1234/.mozilla/entry/blob" ]
}

@test "the sudo prompt agrees in number: one item needs, two need" {
    fake_command journalctl 'exit 0'
    mole_run clean 'PACMAN_CACHE_DIR=/nonexistent; APT_ARCHIVES_DIR=/nonexistent; sudo_items_phrase'
    [ "$output" = "Journal needs sudo" ]
    fake_command paccache 'exit 0'
    mkdir -p "$TEST_ROOT/pkg"
    mole_run clean 'PACMAN_CACHE_DIR="'"$TEST_ROOT"'/pkg"; APT_ARCHIVES_DIR=/nonexistent; sudo_items_phrase'
    [ "$output" = "Package cache and journal need sudo" ]
}

@test "journal vacuum logs the action without claiming unmeasured savings" {
    fake_command sudo '[[ "$*" == "journalctl --vacuum-time=2weeks" ]] && touch "$HOME/vacuumed"'
    fake_command journalctl '
        if [[ ! -e "$HOME/vacuumed" ]]; then
            echo "Archived and active journals take up 2.0G in the file system."
        elif [[ -n "$AFTER" ]]; then
            echo "Archived and active journals take up $AFTER in the file system."
        else
            exit 1
        fi'
    local operation='clean_system_sudo_items false true false; echo "total=$TOTAL_KB items=$TOTAL_ITEMS"'
    AFTER="" mole_run clean "$operation"
    [ "$status" -eq 0 ]
    [ "$output" = "total=0 items=0" ]
    grep -Fq 'REMOVED /var/log/journal (journalctl --vacuum-time=2weeks)' "$HOME/.local/state/mole/operations.log"
    rm -f "$HOME/vacuumed"
    AFTER=1.0G mole_run clean "$operation"
    [[ "$output" == *"total=1048576 items=1"* ]]
}

@test "apt: autoclean's own preview gives the count and size, the real run is apt-get autoclean under sudo, never apt-get clean" {
    mkdir -p "$TEST_ROOT/archives"
    fake_command pgrep 'exit 1'
    fake_command apt-get 'echo "$*" >> "'"$TEST_ROOT"'/apt.log"
        [[ "$1" == -s && "$2" == autoclean ]] && { echo "Reading package lists..."; echo "Del molefake 0.1-1 [300 kB]"; echo "Del other 2.0 [1,024 kB]"; echo "Del big 3 [2.5 MB]"; }
        exit 0'
    fake_command sudo 'echo "$*" >> "'"$TEST_ROOT"'/sudo.log"; [[ "$1" == -* ]] && exit 0; exec "$@"'
    mole_run clean 'APT_ARCHIVES_DIR="'"$TEST_ROOT"'/archives"; DRY_RUN=true; clean_apt_cache; echo "total=$TOTAL_KB items=$TOTAL_ITEMS"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Package cache, old package files · 3 items, "*"no longer downloadable"* ]]
    [[ "$output" == *"total=3734 items=3"* ]]
    [ ! -e "$TEST_ROOT/sudo.log" ]
    mole_run clean 'APT_ARCHIVES_DIR="'"$TEST_ROOT"'/archives"; SYSTEM_READY=true; clean_apt_cache'
    grep -qx -- "apt-get autoclean" "$TEST_ROOT/sudo.log"
    [ -z "$(grep -E -- '(^| )clean( |$)' "$TEST_ROOT/apt.log")" ]
    grep -q "REMOVED $TEST_ROOT/archives (apt-get autoclean, 3 files)" "$HOME/.local/state/mole/operations.log"
}

@test "apt: a failed simulation cannot authorize autoclean or add partial totals" {
    fake_command pgrep 'exit 1'
    fake_command apt-get 'echo "Del partial 1 [300 kB]"; exit 100'
    fake_command sudo 'echo called >> "$HOME/sudo.log"'
    for dry in true false; do
        mole_run clean 'DRY_RUN='"$dry"'; clean_apt_cache; echo "total=$TOTAL_KB items=$TOTAL_ITEMS"'
        [ "$status" -eq 0 ]
        [ "$output" = "total=0 items=0" ]
        [ ! -e "$HOME/sudo.log" ]
    done
}

@test "apt: the package cache waits while apt or dpkg runs, or when Mole cannot tell" {
    mkdir -p "$TEST_ROOT/archives"
    fake_command apt-get 'echo "$*" >> "'"$TEST_ROOT"'/apt.log"; exit 0'
    for probe in 'case "$*" in *dpkg*) exit 0 ;; esac; exit 1' 'exit 3'; do
        fake_command pgrep "$probe"
        mole_run clean 'APT_ARCHIVES_DIR="'"$TEST_ROOT"'/archives"; DRY_RUN=true; clean_apt_cache'
        [[ "$output" == *"Package cache · skipped while apt or dpkg is running"* ]]
    done
    [ ! -e "$TEST_ROOT/apt.log" ]
}

@test "snap: previous revisions are reported with their size and the command, never removed" {
    local snaps="$TEST_ROOT/snaps"
    mkdir -p "$snaps"
    head -c 3145728 /dev/zero > "$snaps/firefox_4800.snap"
    head -c 1048576 /dev/zero > "$snaps/core22_1500.snap"
    head -c 9999999 /dev/zero > "$snaps/firefox_4848.snap"
    fake_command snap 'echo "$*" >> "'"$TEST_ROOT"'/snap.log"
        [[ "$1 $2" == "list --all" ]] && printf "Name Version Rev Tracking Publisher Notes\nfirefox 130 4848 latest/stable mozilla -\nfirefox 129 4800 latest/stable mozilla disabled\ncore22 2024 1500 latest/stable canonical base,disabled\ncore22 2024 1564 latest/stable canonical base\n"
        exit 0'
    fake_snapd_socket
    mole_run clean 'MOLE_SNAPD_SOCKET="'"$TEST_ROOT"'/snapd.sock"; SNAPD_SNAPS_DIR="'"$snaps"'"; report_snap_revisions; echo "total=$TOTAL_KB"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Snap previous revisions · 4."*"MB, 2 apps keep one for snap revert"*"sudo snap remove firefox --revision=4800"* ]]
    [[ "$output" == *"total=0"* ]]
    [ -z "$(grep -v -x -- "list --all" "$TEST_ROOT/snap.log")" ]
}

@test "rpm-ostree: only the metadata cache goes, through its own command, and it waits while rpm-ostree works" {
    local cache="$TEST_ROOT/rpm-ostree" where
    where='MOLE_OSTREE_BOOTED="'"$TEST_ROOT"'/ostree-booted"; RPM_OSTREE_CACHE_DIR="'"$cache"'"; '
    mkdir -p "$cache/repomd"
    head -c 3145728 /dev/zero > "$cache/repomd/primary"
    fake_ostree null "true b xterm xterm"
    fake_command sudo 'echo "$*" >> "'"$TEST_ROOT"'/sudo.log"; [[ "$*" == "rpm-ostree cleanup --base --repomd" ]] && rm -f "'"$cache"'/repomd/primary"; exit 0'
    # The section reaches it, and the sudo prompt counts it.
    mole_run clean "$where"'PACMAN_CACHE_DIR=/nonexistent; APT_ARCHIVES_DIR=/nonexistent; DRY_RUN=true; clean_system; echo "label=$(sudo_items_label)"'
    [[ "$output" == *"pm-ostree metadata cache"*"label=Package cache"* ]]
    mole_run clean "$where"'have_rpm_ostree_cache && DRY_RUN=true; clean_rpm_ostree_cache; echo "total=$TOTAL_KB items=$TOTAL_ITEMS"'
    [[ "$output" == *"pm-ostree metadata cache"*"items=1"* ]]
    [ ! -e "$TEST_ROOT/sudo.log" ]
    fake_ostree upgrade "true b xterm xterm"
    mole_run clean "$where"'clean_rpm_ostree_cache; echo "total=$TOTAL_KB"'
    [[ "$output" == *"skipped while rpm-ostree is running"*"total=0"* ]]
    fake_command rpm-ostree 'exit 1'
    mole_run clean "$where"'clean_rpm_ostree_cache; echo "total=$TOTAL_KB"'
    [[ "$output" == *"rpm-ostree could not be asked"*"total=0"* ]]
    [ ! -e "$TEST_ROOT/sudo.log" ]
    fake_ostree null "true b xterm xterm"
    mole_run clean "$where"'clean_rpm_ostree_cache; echo "items=$TOTAL_ITEMS"'
    [[ "$output" == *"items=1"* ]]
    [ "$(grep -v '^-' "$TEST_ROOT/sudo.log")" = "rpm-ostree cleanup --base --repomd" ]
    grep -q "REMOVED $cache (rpm-ostree cleanup --base --repomd)" "$HOME/.local/state/mole/operations.log"
    # Nothing worth a line below 1MB.
    mole_run clean "$where"'clean_rpm_ostree_cache; echo "items=$TOTAL_ITEMS"'
    [ "$output" = "items=0" ]
}

@test "dnf: downloaded packages that stay are reported with the command, never removed" {
    local where
    where="$(fedora_host)"'DNF4_CACHE_DIR="'"$TEST_ROOT"'/dnf"; DNF5_CACHE_DIR="'"$TEST_ROOT"'/libdnf5"; '
    mkdir -p "$TEST_ROOT/libdnf5/fedora-1/packages" "$TEST_ROOT/dnf/updates-2/packages" "$TEST_ROOT/libdnf5/fedora-1/repodata"
    fake_command dnf 'echo "$*" >> "'"$TEST_ROOT"'/dnf.log"; exit 0'
    fake_command rpm 'exit 0'
    fallocate -l 120M "$TEST_ROOT/dnf/updates-2/packages/b.rpm" 2> /dev/null || head -c 125829120 /dev/zero > "$TEST_ROOT/dnf/updates-2/packages/b.rpm"
    mole_run clean "$where"'report_dnf_packages; echo "total=$TOTAL_KB"'
    [[ "$output" == *"Dnf package cache · "*"MB"*"sudo dnf clean packages"*"total=0"* ]]
    # dnf 5 cannot clean what dnf 4 left, and says nothing about little.
    fake_command dnf5 'echo "$*" >> "'"$TEST_ROOT"'/dnf.log"; exit 0'
    mole_run clean "$where"'report_dnf_packages'
    [[ "$output" == *"Dnf package cache · "* ]]
    ln -sf dnf5 "$TEST_ROOT/bin/dnf"
    head -c 1048576 /dev/zero > "$TEST_ROOT/libdnf5/fedora-1/packages/a.rpm"
    mole_run clean "$where"'report_dnf_packages; echo "total=$TOTAL_KB"'
    [ "$output" = "total=0" ]
    [ -e "$TEST_ROOT/dnf/updates-2/packages/b.rpm" ]
    [ ! -e "$TEST_ROOT/dnf.log" ]
}

@test "apt: Ubuntu's resident unattended-upgrade-shutdown is not apt running; unattended-upgrade itself is, and hidden /proc cannot tell" {
    local proc="$TEST_ROOT/proc"
    mkdir -p "$proc/1" "$proc/700" "$proc/800"
    : > "$proc/1/stat"
    printf '/usr/bin/python3\0/usr/share/unattended-upgrades/unattended-upgrade-shutdown\0--wait-for-signal\0' > "$proc/700/cmdline"
    printf '/usr/bin/python3\0/usr/bin/unattended-upgrade\0' > "$proc/800/cmdline"
    fake_command pgrep '[[ "$*" == *unattended-upgr* ]] && { echo 700; exit 0; }; exit 1'
    mole_run core '_MOLE_PROC_ROOT="'"$proc"'"; rc=0; mole_apt_busy || rc=$?; echo "rc=$rc"'
    [[ "$output" == *"rc=1"* ]]
    fake_command pgrep '[[ "$*" == *unattended-upgr* ]] && { printf "700\n800\n"; exit 0; }; exit 1'
    mole_run core '_MOLE_PROC_ROOT="'"$proc"'"; rc=0; mole_apt_busy || rc=$?; echo "rc=$rc"'
    [[ "$output" == *"rc=0"* ]]
    fake_command pgrep 'exit 1'
    if [ "$(id -u)" -ne 0 ]; then
        chmod 000 "$proc/1/stat"
        mole_run core '_MOLE_PROC_ROOT="'"$proc"'"; rc=0; mole_apt_busy || rc=$?; echo "rc=$rc"'
        [[ "$output" == *"rc=2"* ]]
    fi
    rm -rf "$proc/1"
    mole_run core '_MOLE_PROC_ROOT="'"$proc"'"; rc=0; mole_apt_busy || rc=$?; echo "rc=$rc"'
    [[ "$output" == *"rc=2"* ]]
}

@test "pip cache distinguishes Python services from package installers" {
    export PROC="$TEST_ROOT/proc"
    fake_command pgrep 'case "${!#}" in python*) echo 101 ;; *) exit 1 ;; esac'
    fake_proc "$PROC" 101 "$UID" python3 /usr/bin/python3 python3 server.py
    local probe='_MOLE_PROC_ROOT=$PROC
        row=$(mole_developer_rules | grep "|pip cache|") || exit 3
        rule_owner_state "${row##*|}"'
    mole_run clean "$probe"
    [ "$status" -eq 1 ]
    printf '%s\0' /env/bin/python3 -I -m pip install example > "$PROC/101/cmdline"
    mole_run clean "$probe"
    [ "$status" -eq 0 ]
    printf '%s\0' python3 /env/bin/pip3.12 install example > "$PROC/101/cmdline"
    mole_run clean "$probe"
    [ "$status" -eq 0 ]
    : > "$PROC/101/cmdline"
    mole_run clean "$probe"
    [ "$status" -eq 2 ]
}

@test "mo clean refuses a shell that may not write, and removes nothing" {
    mkdir -p "$HOME/.cache/pip" "$HOME/.local/share"
    : > "$HOME/.cache/pip/keep"
    chmod a-w "$HOME/.cache" "$HOME/.local/share"
    run bash "$MOLE_TEST_REPO/bin/clean.sh"
    chmod u+w "$HOME/.cache" "$HOME/.local/share"
    [ "$status" -eq 1 ]
    [[ "$output" == *"writing to ~/.cache was refused (Permission denied)"* ]]
    [[ "$output" == *"Nothing was removed."* ]]
    [[ "$output" != *"Cleanup complete"* ]]
    [ -f "$HOME/.cache/pip/keep" ]
}

@test "mo clean carries on when only one checked folder refuses" {
    mkdir -p "$HOME/.cache" "$HOME/.local/share"
    chmod a-w "$HOME/.local/share"
    run bash "$MOLE_TEST_REPO/bin/clean.sh"
    chmod u+w "$HOME/.local/share"
    [ "$status" -eq 0 ]
    [[ "$output" != *"was refused"* ]]
    [[ "$output" == *"Cleanup complete"* ]]
}

@test "mo clean --dry-run writes no probe and is not refused" {
    mkdir -p "$HOME/.cache"
    chmod a-w "$HOME/.cache"
    run bash "$MOLE_TEST_REPO/bin/clean.sh" --dry-run
    chmod u+w "$HOME/.cache"
    [ "$status" -eq 0 ]
    [[ "$output" != *"was refused"* ]]
}

@test "only an explicit refusal counts, so a full disk still cleans" {
    mole_run clean 'for line in "mktemp: failed: No space left on device" "x: Permission denied" "x: Read-only file system" "x: Operation not permitted" "/tmp/Permission denied: Input/output error" "mktemp: failed to create file via template '\''/h/.cache/tmp.XXXXXXXXXX'\'': Permission denied (os error 13) at path \"/h/.cache/tmp.Ab12Cd34Ef\"" "mktemp: failed to create file via template '\''/h/.cache/tmp.XXXXXXXXXX'\'': No space left on device (os error 28) at path \"/h/.cache/tmp.Ab12Cd34Ef\""; do
        if reason=$(_clean_write_refusal "$line"); then echo "refused=$reason"; else echo "carries on"; fi
    done'
    [ "${lines[0]}" = "carries on" ]
    [ "${lines[1]}" = "refused=Permission denied" ]
    [ "${lines[2]}" = "refused=Read-only file system" ]
    [ "${lines[3]}" = "refused=Operation not permitted" ]
    [ "${lines[4]}" = "carries on" ]
    # uutils mktemp puts the reason before "(os error N) at path ..."
    [ "${lines[5]}" = "refused=Permission denied" ]
    [ "${lines[6]}" = "carries on" ]
}

# Under a Flatpak or Snap app's cache folder (the app's own XDG cache), a name
# a native rule narrows keeps the same narrowing.
app_cache_fixture() {
    local a="$1"
    make_cache "$a/JetBrains/IntelliJIdea2026.2/log"
    make_cache "$a/JetBrains/IntelliJIdea2026.2/LocalHistory"
    make_cache "$a/Google/AndroidStudio2026.1/log"
    make_cache "$a/Google/AndroidStudio2026.1/LocalHistory"
    make_cache "$a/Google/Chrome"
    make_cache "$a/lutris/installer/some-game"
    make_cache "$a/lutris/gogdl"
    make_cache "$a/lutris/shaders/wine"
    make_cache "$a/deno/deps"
    make_cache "$a/deno/location_data"
    make_cache "$a/pypoetry/cache"
    make_cache "$a/pypoetry/virtualenvs"
    make_cache "$a/uv/archive-v0"
    make_cache "$a/ms-playwright/chromium-1100"
    make_cache "$a/Cypress/13.0.0"
    make_cache "$a/puppeteer/chrome"
    make_cache "$a/fontconfig"
}

app_cache_assert_kept() {
    local a="$1"
    [ -f "$a/JetBrains/IntelliJIdea2026.2/LocalHistory/entry/blob" ]
    [ -f "$a/Google/AndroidStudio2026.1/LocalHistory/entry/blob" ]
    [ -f "$a/lutris/gogdl/entry/blob" ]
    [ -f "$a/lutris/shaders/wine/entry/blob" ]
    [ -f "$a/deno/location_data/entry/blob" ]
    [ -f "$a/pypoetry/virtualenvs/entry/blob" ]
    [ -f "$a/uv/archive-v0/entry/blob" ]
    [ -f "$a/ms-playwright/chromium-1100/entry/blob" ]
    [ -f "$a/Cypress/13.0.0/entry/blob" ]
    [ -f "$a/puppeteer/chrome/entry/blob" ]
}

app_cache_assert_removed() {
    local a="$1"
    [ ! -e "$a/JetBrains/IntelliJIdea2026.2/log/entry" ]
    [ ! -e "$a/Google/AndroidStudio2026.1/log/entry" ]
    [ ! -e "$a/Google/Chrome" ]
    [ ! -e "$a/lutris/installer/some-game" ]
    [ ! -e "$a/deno/deps/entry" ]
    [ ! -e "$a/pypoetry/cache/entry" ]
    [ ! -e "$a/fontconfig" ]
}

@test "a failed app cache leaf listing keeps the whole rule" {
    local root="$HOME/.var/app/org.test.App/cache"
    make_cache "$root/deno/deps"
    make_cache "$root/ordinary"
    fake_command find '
        if [[ "$1" == "$HOME/.var/app/org.test.App/cache/deno/deps" ]]; then
            printf "%s\0" "$1/entry"
            exit 1
        fi
        exec /usr/bin/find "$@"'
    mole_run clean 'clean_rule "App cache" "$HOME/.var/app/org.test.App/cache" ""'
    [ "$status" -eq 0 ]
    [ -f "$root/deno/deps/entry/blob" ]
    [ -f "$root/ordinary/entry/blob" ]
}

@test "a Flatpak app cache keeps JetBrains LocalHistory, Lutris tokens and what native rules narrow" {
    v="$HOME/.var/app/com.jetbrains.IntelliJ-IDEA-Community/cache"
    app_cache_fixture "$v"
    fake_command flatpak '[[ "$1" == ps ]] && echo org.other.App'
    mole_run clean 'clean_rule "x cache" "'"$v"'" "flatpak:com.jetbrains.IntelliJ-IDEA-Community"'
    [ "$status" -eq 0 ]
    app_cache_assert_kept "$v"
    app_cache_assert_removed "$v"
}

@test "a Snap app cache keeps JetBrains LocalHistory, Lutris tokens and what native rules narrow" {
    s="$HOME/snap/intellij-idea-community/common/.cache"
    app_cache_fixture "$s"
    mole_run clean '_MOLE_PROC_ROOT="'"$TEST_ROOT"'/proc"; mkdir -p "$_MOLE_PROC_ROOT/self"; clean_rule "x cache" "'"$s"'" "snap:intellij-idea-community"'
    [ "$status" -eq 0 ]
    app_cache_assert_kept "$s"
    app_cache_assert_removed "$s"
}

@test "a Flatpak app cache keeps GPU shader caches unless --gpu-shaders is given" {
    v="$HOME/.var/app/org.test.Game/cache"
    for d in mesa_shader_cache mesa_shader_cache_db nvidia fontconfig; do
        make_cache "$v/$d"
    done
    fake_command flatpak '[[ "$1" == ps ]] && echo org.other.App'
    mole_run clean 'clean_rule "org.test.Game cache" "'"$v"'" "flatpak:org.test.Game"'
    [ "$status" -eq 0 ]
    [ -f "$v/mesa_shader_cache/entry/blob" ]
    [ -f "$v/mesa_shader_cache_db/entry/blob" ]
    [ -f "$v/nvidia/entry/blob" ]
    [ ! -e "$v/fontconfig" ]
    mole_run clean 'GPU_SHADERS=true; clean_rule "org.test.Game cache" "'"$v"'" "flatpak:org.test.Game"'
    [ "$status" -eq 0 ]
    [ ! -e "$v/mesa_shader_cache" ]
    [ ! -e "$v/mesa_shader_cache_db" ]
    [ ! -e "$v/nvidia" ]
}

@test "an app cache dry run sizes exactly the children the real run removes" {
    v="$HOME/.var/app/org.test.App/cache"
    app_cache_fixture "$v"
    fake_command flatpak '[[ "$1" == ps ]] && echo org.other.App'
    mole_run clean 'DRY_RUN=true; clean_rule "org.test.App cache" "'"$v"'" "flatpak:org.test.App"'
    [ "$status" -eq 0 ]
    dry="$output"
    app_cache_assert_kept "$v"
    [ -f "$v/fontconfig/entry/blob" ]
    mole_run clean 'clean_rule "org.test.App cache" "'"$v"'" "flatpak:org.test.App"'
    real="$output"
    # 7 children go: two IDE logs' entry, Google/Chrome, the installer game,
    # deno/deps' entry, pypoetry/cache's entry and fontconfig.
    [[ "$dry" == *"7 items"* ]]
    [[ "$real" == *"7 items"* ]]
    app_cache_assert_kept "$v"
    app_cache_assert_removed "$v"
}

@test "every narrowed native cache rule has an app-cache counterpart" {
    c="$HOME/.cache"
    for d in JetBrains/IntelliJIdea2026.2/log Google/AndroidStudio2026.1/log thunderbird/p.default/cache2 \
        webkitgtk/WebKitCache lutris/installer deno/deps pypoetry/cache node/corepack mozilla/firefox; do
        mkdir -p "$c/$d"
    done
    mole_run clean '
        missing=0
        while IFS="|" read -r section label root owners selector; do
            [[ "$root" == "$MOLE_CACHE_HOME/"* ]] || continue
            rel="${root#"$MOLE_CACHE_HOME/"}"
            [[ "$rel" == */* || -n "$selector" ]] || continue
            kind=$(mole_app_cache_name_kind "${rel%%/*}") || { echo "no app-cache entry: ${rel%%/*} ($label)"; missing=1; }
        done < <(GPU_SHADERS=true mole_clean_rules)
        for n in spotify huggingface lm-studio ms-playwright Cypress puppeteer; do
            [[ "$(mole_app_cache_name_kind "$n")" == keep ]] || { echo "not kept: $n"; missing=1; }
        done
        exit "$missing"'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "a dangling whitelist link stops clean like an unreadable whitelist" {
    make_cache "$HOME/.cache/thumbnails"
    mkdir -p "$HOME/.config/mole"
    ln -s "$TEST_ROOT/gone" "$HOME/.config/mole/whitelist"
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO" bash "$MOLE_TEST_REPO/bin/clean.sh" < /dev/null'
    [ "$status" -ne 0 ]
    [ -f "$HOME/.cache/thumbnails/entry/blob" ]
    mole_run clean 'mole_whitelist_load && echo loaded || echo refused'
    [ "$output" = refused ]
}

@test "a hostile COREPACK_HOME or CARGO_HOME never makes HOME, an XDG base or a protected path a rule root" {
    mkdir -p "$HOME/.local/share/app" "$HOME/.config/app" "$HOME/Documents/report"
    for value in "$HOME" "$HOME/" "$HOME/.local/share" "$HOME/.local/share/" "$HOME/.config" "$HOME/.cache" \
        "$HOME/.local/state" "$HOME/.local" "$HOME/.config/.." "$HOME/./.local/share" "$HOME/.local/share/Trash" \
        "$HOME/.ssh" "$HOME/.var/app" "$HOME/.local/share/applications"; do
        COREPACK_HOME="$value" CARGO_HOME="$value" mole_run clean '
            while IFS="|" read -r section label root owners selector; do
                [[ "$root" == "$HOME" || "$root" == "$HOME/" ]] && { echo "home: $label"; exit 1; }
                [[ "$root" == *"/../"* || "$root" == */.. || "$root" == *"/./"* || "$root" == */. ]] && { echo "dots: $label $root"; exit 1; }
                for base in "$MOLE_CACHE_HOME" "$MOLE_CONFIG_HOME" "$MOLE_DATA_HOME" "$MOLE_STATE_HOME" "$HOME/.local"; do
                    [[ "${root%/}" == "$base" ]] && { echo "XDG base: $label $root"; exit 1; }
                    [[ "$base" == "${root%/}/"* ]] && { echo "holds $base: $label $root"; exit 1; }
                done
                mole_is_protected_path "${root%/}" && { echo "protected: $label $root"; exit 1; }
            done < <(mole_clean_rules)
            echo ok'
        [ "$status" -eq 0 ] || { echo "value=$value: $output"; return 1; }
    done
    COREPACK_HOME="$HOME/.local/share" mole_run clean 'clean_user_rules'
    [ -d "$HOME/.local/share/app" ]
    # A folder corepack never wrote to is not followed, whatever it is.
    COREPACK_HOME="$HOME/Documents" mole_run clean 'mole_clean_rules | grep Corepack'
    [ "$output" = "Developer tools|Corepack cache|$HOME/.cache/node/corepack|corepack,node,pnpm,yarn" ]
    COREPACK_HOME="$HOME/Documents" mole_run clean 'clean_user_rules'
    [ -d "$HOME/Documents/report" ]
    # A plain folder of its own still works.
    mkdir -p "$HOME/corepack/v1"
    COREPACK_HOME="$HOME/corepack" mole_run clean 'mole_clean_rules | grep Corepack'
    [ "$output" = "Developer tools|Corepack cache|$HOME/corepack|corepack,node,pnpm,yarn" ]
}

@test "flatpak ps that hangs answers unknown within its bound, and blocks the rule" {
    make_cache "$HOME/.var/app/org.test.App/cache"
    fake_command flatpak 'sleep 5; echo org.other.App'
    mole_run clean 'MOLE_FLATPAK_PS_TIMEOUT=1; start=$SECONDS; rc=0; mole_flatpak_running org.test.App || rc=$?; echo "rc=$rc took=$((SECONDS - start))"'
    [[ "$output" == "rc=2 took="[0-3] ]] || { echo "$output"; return 1; }
}

@test "a dry run asks flatpak ps once per run, a real run asks again before each Flatpak rule" {
    make_cache "$HOME/.var/app/org.a.App/cache/x"
    make_cache "$HOME/.var/app/org.b.App/cache/x"
    fake_command flatpak 'echo "$*" >> "'"$TEST_ROOT"'/flatpak.log"; [[ "$1" == ps ]] && echo org.other.App'
    mole_run clean 'DRY_RUN=true; clean_user_rules'
    [ "$status" -eq 0 ]
    [ "$(grep -c '^ps' "$TEST_ROOT/flatpak.log")" -eq 1 ]
    rm "$TEST_ROOT/flatpak.log"
    mole_run clean 'clean_user_rules'
    [ "$(grep -c '^ps' "$TEST_ROOT/flatpak.log")" -eq 2 ]
    [ ! -e "$HOME/.var/app/org.a.App/cache/x" ]
}

@test "the sudo gate: typed password characters go to the sudo prompt, Space skips, q cancels" {
    run python3 "$MOLE_TEST_REPO/tests/clean_sudo_gate_pty.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# The whitelist file stores rule labels, so renaming a label silently drops
# every user's whitelist entry for it. A rename needs a migration that rewrites
# existing whitelist files; then update this list.
@test "whitelist keys: the rule label set is pinned" {
    c="$HOME/.cache" g="$HOME/.config" d="$HOME/.local/share"
    for b in chromium google-chrome google-chrome-beta google-chrome-unstable BraveSoftware/Brave-Browser \
        BraveSoftware/Brave-Browser-Beta BraveSoftware/Brave-Browser-Nightly microsoft-edge microsoft-edge-beta \
        microsoft-edge-dev vivaldi; do mkdir -p "$g/$b/ShaderCache"; done
    for a in Code "Code - OSS" "Code - Insiders" VSCodium Cursor obsidian discord Slack Signal Typora heroic; do
        mkdir -p "$g/$a/Cache"
    done
    for e in .vscode .vscode-insiders .vscode-oss .cursor; do
        mkdir -p "$HOME/$e/extensions"
        echo '{}' > "$HOME/$e/extensions/.obsolete"
    done
    mkdir -p "$c/thunderbird/p/cache2" "$d/TelegramDesktop/tdata/user_data/cache" "$HOME/.gem/ruby/3.0/cache" \
        "$c/JetBrains/X/log" "$d/Steam/steamapps/shadercache" \
        "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/shadercache"
    mole_run clean 'GPU_SHADERS=true; mole_clean_rules | cut -d"|" -f2 | LC_ALL=C sort -u'
    [ "$status" -eq 0 ]
    expected="Android build cache
Android cache
Azure CLI logs
Bazel repository cache
Brave Beta profile caches
Brave Nightly profile caches
Brave cache
Brave profile caches
Bun install cache
Bundler cache
CPAN build files
Cargo download cache
Chromium cache
Chromium profile caches
CircleCI cache
Claude Code old versions
Code - OSS cache
Composer cache
Corepack cache
Cursor Agent old versions
Cursor cache
Deno cache
Discord cache
Docker Buildx cache
ESLint cache
Electron downloads
Expo cache
Firefox cache
GNOME Software cache
GitHub Actions cache
GitLab Runner cache
Go build cache
Go module cache
Google Chrome Beta profile caches
Google Chrome Dev profile caches
Google Chrome cache
Google Chrome profile caches
Google Cloud logs
Gradle notifications
Heroic cache
Hex cache
Homebrew downloads
JetBrains IDE logs
Lutris cache
Mesa shader cache
Mesa shader cache (DB)
Microsoft Edge Beta profile caches
Microsoft Edge Dev profile caches
Microsoft Edge cache
Microsoft Edge profile caches
NVIDIA shader cache
Obsidian cache
Obsolete Cursor extensions
Obsolete VS Code Insiders extensions
Obsolete VS Code extensions
Obsolete VSCodium extensions
Oh My Zsh cache
OpenCode cache
Parcel cache
Poetry artifacts
Poetry cache
Prettier cache
Prisma engines cache
RubyGems package cache
RubyGems spec cache
Ruff cache
Signal cache
Slack cache
SonarQube cache
Steam shader cache
Telegram cache
Terraform plugin cache
Thumbnails
Thunderbird cache
Turbo cache
TypeScript cache
Typora cache
VS Code Insiders cache
VS Code cache
VSCodium cache
Vite cache
Vivaldi cache
Vivaldi profile caches
WebKitGTK cache
Wine downloads
Yarn cache
Zen cache
Zig cache
dnf user cache
kubectl cache
mise download cache
mypy cache
node-gyp build cache
node-gyp headers
npm cache
opam download cache
paru build cache
pip cache
pnpm metadata cache
pnpm store
pre-commit cache
pyenv cache
rbenv download cache
rustup downloads
sccache
uv cache
webpack cache
yay build cache"
    [ "$output" = "$expected" ] || { diff <(echo "$expected") <(echo "$output"); return 1; }
    # Labels outside the rule table that clean also matches in the whitelist.
    for label in "Trash" "Package cache" "Journal logs" "Unused Flatpak runtimes" "Unused Flatpak runtimes (system)" \
        "Snap previous revisions"; do
        grep -qF "mole_whitelisted \"$label\"" "$MOLE_TEST_REPO/bin/clean.sh" ||
            grep -qF "label=\"$label\"" "$MOLE_TEST_REPO/bin/clean.sh" || { echo "missing: $label"; return 1; }
    done
}

@test "the app-cache sink check refuses a kept folder spelled with a trailing or doubled slash" {
    mole_run clean 'for rel in "" "Google/" "/Google" "deno/deps/" "thunderbird/p/cache2/" "JetBrains//log/x" "Google/AndroidStudio2026.1" "winetricks" "tracker3" "ibus"; do
        mole_app_cache_path_ok "$rel" && { echo "accepted: [$rel]"; exit 1; }
    done
    for rel in "fontconfig" "Google/Chrome" "JetBrains/IdeaIC2026.2/log/idea.log" "deno/deps/https"; do
        mole_app_cache_path_ok "$rel" || { echo "refused: [$rel]"; exit 1; }
    done
    echo ok'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "an XDG_CACHE_HOME inside another XDG base is redirected, and a trailing slash on it changes nothing" {
    mkdir -p "$HOME/.config/chromium/Default" "$HOME/.cache/chromium"
    echo secret > "$HOME/.config/chromium/Default/Login Data"
    XDG_CACHE_HOME="$HOME/.config" mole_run clean 'cache_home_redirected && echo redirected'
    [ "$output" = "redirected" ]
    XDG_CACHE_HOME="$HOME/.config" mole_run clean 'clean_user_rules'
    [ -f "$HOME/.config/chromium/Default/Login Data" ]
    XDG_CACHE_HOME="$HOME/.cache/" mole_run clean 'echo "$MOLE_CACHE_HOME"; cache_home_redirected || echo plain'
    [ "$output" = "$HOME/.cache"$'\n'"plain" ]
}

@test "custom CARGO_HOME requires registry/index and TypeScript cache guards running editors" {
    mkdir -p "$HOME/fake-cargo" "$HOME/real-cargo/registry/index"
    CARGO_HOME="$HOME/fake-cargo" mole_run clean '
        mole_developer_rules | grep "^Developer tools|Cargo download cache|"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"|$HOME/.cargo/registry/cache|"* ]]

    CARGO_HOME="$HOME/real-cargo" mole_run clean '
        mole_developer_rules | grep "^Developer tools|Cargo download cache|"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"|$HOME/real-cargo/registry/cache|"* ]]

    mole_run clean '
        mole_developer_rules | grep "^Developer tools|TypeScript cache|"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"code"* && "$output" == *"cursor"* && "$output" == *"zed"* && "$output" == *"cmd:tsserver"* ]]
}

@test "XDG, CARGO_HOME, and COREPACK_HOME reject pipe/newline injection and symlinks" {
    mkdir -p "$HOME/real-cargo/registry/index" "$HOME/real-corepack/v1"
    ln -s "$HOME/real-cargo" "$HOME/link-cargo"
    ln -s "$HOME/real-corepack" "$HOME/link-corepack"

    XDG_CACHE_HOME="$HOME/x|injected|root" mole_run clean 'echo "$MOLE_CACHE_HOME"'
    [ "$status" -eq 0 ]
    [ "$output" = "$HOME/.cache" ]

    XDG_CACHE_HOME="$HOME/x"$'\n'"Apps|Fake|$HOME/Documents|" mole_run clean '
        mole_clean_rules | grep -F "Fake" || echo clean
    '
    [ "$status" -eq 0 ]
    [ "$output" = "clean" ]

    CARGO_HOME="$HOME/link-cargo" COREPACK_HOME="$HOME/link-corepack" mole_run clean '
        mole_developer_rules | grep -E "Cargo download cache|Corepack cache"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"|$HOME/.cargo/registry/cache|"* ]]
    [[ "$output" == *"|$HOME/.cache/node/corepack|"* ]]

    CARGO_HOME="$HOME/a|b" COREPACK_HOME="$HOME/c|d" mole_run clean '
        mole_developer_rules | grep -E "Cargo download cache|Corepack cache"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"|$HOME/.cargo/registry/cache|"* ]]
    [[ "$output" == *"|$HOME/.cache/node/corepack|"* ]]
}

@test "mole_path_is_plain_home_item checks lstat ownership on dangling and root-targeted symlinks" {
    mkdir -p "$HOME/.cache/symtest"
    ln -s "$HOME/nonexistent-target" "$HOME/.cache/symtest/dangling"
    ln -s /bin/sh "$HOME/.cache/symtest/to-root"
    echo ok > "$HOME/.cache/symtest/plain"
    mole_run clean '
        mole_path_is_plain_home_item "$HOME/.cache/symtest/plain" && echo plain=ok || echo plain=fail
        mole_path_is_plain_home_item "$HOME/.cache/symtest/dangling" && echo dangling=ok || echo dangling=fail
        mole_path_is_plain_home_item "$HOME/.cache/symtest/to-root" && echo toroot=ok || echo toroot=fail
        DRY_RUN=true mole_trash clean "$HOME/.cache/symtest/dangling" && echo "errors=${#MOLE_TRASH_ERRORS[@]}"
        mole_c() { [[ "$1 $2 $3" == "stat -c %u" ]] && { echo 99999; return 0; }; "$@"; }
        mole_path_is_plain_home_item "$HOME/.cache/symtest/dangling" && echo foreign=ok || echo foreign=refused
    '
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"plain=ok"* ]]
    [[ "$output" == *"dangling=ok"* ]]
    [[ "$output" == *"toroot=ok"* ]]
    [[ "$output" == *"errors=0"* ]]
    [[ "$output" == *"foreign=refused"* ]]
}

@test "Trash keeps a whitelisted entry and its restore metadata out of both passes" {
    local trash="$HOME/.local/share/Trash"
    mkdir -p "$trash/info" "$HOME/.config/mole"
    for name in kept meta other; do
        make_cache "$trash/files/$name"
        echo 'Trash Info' > "$trash/info/$name.trashinfo"
    done
    printf '%s\n' "$trash/files/kept/entry/blob" "$trash/info/meta.trashinfo" > "$HOME/.config/mole/whitelist"
    for dry in true false; do
        mole_run clean 'mole_whitelist_load; DRY_RUN='"$dry"'; clean_trash; echo "count=$TOTAL_ITEMS"'
        [ "$status" -eq 0 ]
        [[ "$output" == *"count=1"* ]]
        for name in kept meta; do
            [ -f "$trash/files/$name/entry/blob" ]
            [ -f "$trash/info/$name.trashinfo" ]
        done
        if [[ "$dry" == true ]]; then
            [ -f "$trash/files/other/entry/blob" ]
        else
            [ ! -e "$trash/files/other" ]
            [ ! -e "$trash/info/other.trashinfo" ]
        fi
    done
}

@test "clean_trash short-circuits dry-run without mole_remove_cache and counts hardlinks once" {
    mkdir -p "$HOME/.local/share/Trash/files" "$HOME/.local/share/Trash/info"
    dd if=/dev/zero of="$HOME/.local/share/Trash/files/a.bin" bs=1024 count=64 2>/dev/null
    ln "$HOME/.local/share/Trash/files/a.bin" "$HOME/.local/share/Trash/files/b.bin"
    printf '[Trash Info]\nPath=/tmp/a.bin\n' > "$HOME/.local/share/Trash/info/a.bin.trashinfo"
    printf '[Trash Info]\nPath=/tmp/b.bin\n' > "$HOME/.local/share/Trash/info/b.bin.trashinfo"

    mole_run clean '
        mole_remove_cache() { echo "UNEXPECTED_REMOVE:$1"; return 0; }
        DRY_RUN=true
        clean_trash
        echo "TOTAL_KB=$TOTAL_KB"
    '
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"TOTAL_KB=64"* ]] || { echo "expected single-counted 64KB, got: $output"; return 1; }
    [ -f "$HOME/.local/share/Trash/files/a.bin" ]
    [ -f "$HOME/.local/share/Trash/files/b.bin" ]
}

@test "Bun install cache waits for bun.exe but not bunXexe" {
    make_cache "$HOME/.bun/install/cache"
    for name in bun.exe bunXexe; do
        copy_sleep "$TEST_ROOT/$name"
        "$TEST_ROOT/$name" 30 &
        OWNER_PID=$!
        sleep 0.1
        mole_run clean '
            row=$(mole_developer_rules | grep "|Bun install cache|") || exit 1
            clean_rule "Bun install cache" "$HOME/.bun/install/cache" "${row##*|}"'
        [ "$status" -eq 0 ]
        if [[ "$name" == bun.exe ]]; then
            [ -f "$HOME/.bun/install/cache/entry/blob" ]
        else
            [ ! -e "$HOME/.bun/install/cache/entry" ]
        fi
        kill "$OWNER_PID"
        wait "$OWNER_PID" 2>/dev/null || true
        OWNER_PID=""
    done
}

@test "Homebrew's downloads go, its API data and links stay, and a running brew keeps them (#2661)" {
    local c="$HOME/.cache/Homebrew"
    mkdir -p "$c/downloads" "$c/api"
    head -c 65536 /dev/zero > "$c/downloads/abc--jq-1.8.bottle.tar.gz"
    echo x > "$c/api/formula.jws.json"
    ln -s downloads/abc--jq-1.8.bottle.tar.gz "$c/jq--1.8"
    fake_command pgrep '[[ "$*" == *"/Library/Homebrew/brew[.]"* ]] && exit 0; exit 1'
    mole_run clean 'clean_user_rules'
    [ -f "$c/downloads/abc--jq-1.8.bottle.tar.gz" ]
    fake_command pgrep 'exit 1'
    mole_run clean 'clean_user_rules'
    [ ! -e "$c/downloads/abc--jq-1.8.bottle.tar.gz" ]
    [ -f "$c/api/formula.jws.json" ]
    [ -L "$c/jq--1.8" ]
}
