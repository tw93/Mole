#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home dev-caches
}

teardown_file() {
    mole_test_teardown_home
}

make_gh_cache_stub() {
    mkdir -p "$HOME/bin"
    cat > "$HOME/bin/gh" <<'SCRIPT'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_TRACE"
if [[ "${GH_TRACE_CACHE_ROOT:-0}" == "1" ]]; then
    printf 'ROOT:%s\n' "${XDG_CACHE_HOME:-<unset>}" >> "$GH_TRACE"
fi
if [[ "$*" == "config clear-cache --help" ]]; then
    if [[ -n "${GH_SWAP_LINK:-}" && -n "${GH_SWAP_TARGET:-}" ]]; then
        /bin/unlink "$GH_SWAP_LINK"
        /bin/ln -s "$GH_SWAP_TARGET" "$GH_SWAP_LINK"
    fi
    if [[ -n "${GH_REPLACE_ROOT:-}" && -n "${GH_REPLACE_TARGET:-}" ]]; then
        /bin/mv "$GH_REPLACE_ROOT" "$GH_REPLACE_ROOT-old"
        /bin/ln -s "$GH_REPLACE_TARGET" "$GH_REPLACE_ROOT"
    fi
    exit "${GH_HELP_RC:-0}"
fi
if [[ "$*" == "config clear-cache" ]]; then
    exit "${GH_CLEAR_RC:-0}"
fi
exit 2
SCRIPT
    chmod +x "$HOME/bin/gh"
}

assert_owner_cleanup_requires_confirmed_root() {
    local owner_tool="$1" owner_entry="$2"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" \
        MOLE_TEST_NO_AUTH=1 OWNER_TOOL="$owner_tool" OWNER_ENTRY="$owner_entry" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
safe_clean() { :; }
clean_pnpm_stores() { :; }
clean_corepack_cache() { :; }
clean_conda_metadata_caches() { :; }
run_with_timeout() { shift; "$@"; }
mkdir -p "$HOME/protected-owner" "$HOME/owner-parent/cache"
[[ -L "$HOME/owner-alias" ]] || ln -s "$HOME/protected-owner" "$HOME/owner-alias"
[[ -L "$HOME/owner-parent-alias" ]] || ln -s "$HOME/owner-parent" "$HOME/owner-parent-alias"
owner_stub() {
    case "$*" in
        --version) return 0 ;;
        'cache dir' | 'cache path' | 'config get cache')
            case "$probe_mode" in
                failed) printf '%s\n' "$HOME/protected-owner"; return 1 ;;
                timeout) return 124 ;;
                signal) return 130 ;;
                relative) echo relative-cache ;;
                multiline) printf '%s\nextra\n' "$HOME/protected-owner" ;;
                empty) return 0 ;;
                linked | allowed_link) printf '%s\n' "$HOME/owner-alias" ;;
                ancestor) printf '%s\n' "$HOME/owner-parent-alias/cache" ;;
                protected) printf '%s\n' "$HOME/.prometheus/data" ;;
                *) printf '%s\n' "$HOME/protected-owner" ;;
            esac ;;
        *' cache prune' | 'cache clean --force' | 'cache purge' | 'cache clear')
            echo owner >> "$HOME/owner-root.trace" ;;
        *) return 1 ;;
    esac
}
eval "$OWNER_TOOL() { owner_stub \"\$@\"; }"
if [[ "$OWNER_TOOL" == pip3 ]]; then clean_uv_cache() { :; }; fi
unset MISE_CACHE_DIR
export UV_CACHE_DIR="$HOME/protected-owner"
for probe_mode in failed timeout signal relative multiline empty whitelisted linked ancestor protected known allowed_link; do
    MOLE_CLEAN_CANCEL_STATUS=0
    WHITELIST_PATTERNS=("$HOME/protected-owner")
    [[ "$probe_mode" != known && "$probe_mode" != failed && "$probe_mode" != allowed_link ]] || WHITELIST_PATTERNS=()
    [[ "$probe_mode" != ancestor ]] || WHITELIST_PATTERNS=("$HOME/owner-parent/cache")
    : > "$HOME/owner-root.trace"
    rc=0
    "$OWNER_ENTRY" || rc=$?
    if [[ "$probe_mode" == signal ]]; then
        [[ "$rc" == 130 ]] || exit 1
    else
        [[ "$rc" == 0 ]] || exit 1
    fi
    if [[ "$probe_mode" == known || "$probe_mode" == allowed_link ]]; then
        [[ "$(cat "$HOME/owner-root.trace")" == owner ]] || exit 1
    else
        [[ ! -s "$HOME/owner-root.trace" ]] || { echo "UNEXPECTED:$probe_mode"; exit 1; }
    fi
done
echo ROOT_GUARD_OK
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *ROOT_GUARD_OK* ]] || return 1
}

@test "clean_github_cli_cache uses gh owner command for the default cache" {
    local trace="$HOME/gh-default.trace"
    mkdir -p "$HOME/.cache/gh"
    make_gh_cache_stub

    run env HOME="$HOME" PATH="$HOME/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        GH_TRACE="$trace" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
run_with_timeout() { shift; "$@"; }
github_cli_process_state() { return 1; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
clean_tool_cache() {
    local description="$1"
    local cache_path="$2"
    shift 2
    printf 'CACHE:%s|%s\n' "$description" "$cache_path"
    "$@"
}
clean_github_cli_cache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"GitHub CLI cache"* ]] || return 1
    [ "$(grep -cFx 'config clear-cache --help' "$trace")" -eq 1 ] || return 1
    [ "$(grep -cFx 'config clear-cache' "$trace")" -eq 1 ] || return 1
}

@test "clean_github_cli_cache dry-run never invokes the mutating command" {
    local trace="$HOME/gh-dry-run.trace"
    mkdir -p "$HOME/.cache/gh"
    make_gh_cache_stub

    run env HOME="$HOME" PATH="$HOME/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        GH_TRACE="$trace" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=true
run_with_timeout() { shift; "$@"; }
github_cli_process_state() { return 1; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
clean_github_cli_cache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"GitHub CLI cache · would clean"* ]] || return 1
    [ "$(grep -cFx 'config clear-cache --help' "$trace")" -eq 1 ] || return 1
    run grep -qFx 'config clear-cache' "$trace"
    [ "$status" -eq 1 ] || return 1
}

@test "clean_github_cli_cache logs a successful owner cleanup in operations.log (#2056)" {
    local trace="$HOME/gh-oplog.trace"
    local script="$HOME/gh-oplog.sh"
    mkdir -p "$HOME/.cache/gh"
    make_gh_cache_stub
    cat > "$script" <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
run_with_timeout() { shift; "$@"; }
github_cli_process_state() { return 1; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
log_operation() { echo "OPLOG:$2|$3|$4"; }
clean_github_cli_cache
EOF

    run env HOME="$HOME" PATH="$HOME/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        GH_TRACE="$trace" /bin/bash --noprofile --norc "$script"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"OPLOG:REMOVED|$HOME/.cache/gh|owner command: GitHub CLI cache"* ]] || { echo "$output"; return 1; }

    run env HOME="$HOME" PATH="$HOME/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        GH_TRACE="$trace" GH_CLEAR_RC=1 /bin/bash --noprofile --norc "$script"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"GitHub CLI cache · stopped (owner cleanup failed)"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"OPLOG:"* ]] || { echo "$output"; return 1; }
}

@test "clean_github_cli_cache honors custom XDG cache whitelists" {
    local trace="$HOME/gh-xdg-whitelist.trace"
    local xdg_cache="$HOME/custom-cache"
    mkdir -p "$xdg_cache/gh"
    make_gh_cache_stub

    run env HOME="$HOME" XDG_CACHE_HOME="$xdg_cache" PATH="$HOME/bin:/usr/bin:/bin" \
        PROJECT_ROOT="$PROJECT_ROOT" GH_TRACE="$trace" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
is_path_whitelisted() { [[ "$1" == "$XDG_CACHE_HOME/gh" ]]; }
should_protect_path() { return 1; }
note_activity() { :; }
clean_github_cli_cache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"GitHub CLI cache · skipped (whitelist)"* ]] || return 1
    [ ! -e "$trace" ] || return 1
}

@test "clean_github_cli_cache honors the physical target of a symlinked XDG root" {
    local trace="$HOME/gh-xdg-symlink.trace"
    local physical_cache="$HOME/physical-cache"
    mkdir -p "$physical_cache/gh"
    ln -s "$physical_cache" "$HOME/xdg-cache"
    make_gh_cache_stub

    run env HOME="$HOME" XDG_CACHE_HOME="$HOME/xdg-cache" PATH="$HOME/bin:/usr/bin:/bin" \
        PROJECT_ROOT="$PROJECT_ROOT" GH_TRACE="$trace" PHYSICAL_CACHE="$physical_cache/gh" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
is_path_whitelisted() { [[ "$1" == "$PHYSICAL_CACHE" ]]; }
should_protect_path() { return 1; }
note_activity() { :; }
clean_github_cli_cache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"GitHub CLI cache · skipped (whitelist)"* ]] || return 1
    [ ! -e "$trace" ] || return 1
}

@test "clean_github_cli_cache binds the owner command to the verified physical root" {
    local trace="$HOME/gh-xdg-swap.trace"
    local physical_cache="$HOME/physical-cache"
    local swapped_cache="$HOME/swapped-cache"
    local xdg_link="$HOME/xdg-cache"
    rm -rf "$physical_cache" "$swapped_cache" "$xdg_link"
    mkdir -p "$physical_cache/gh" "$swapped_cache/gh"
    ln -s "$physical_cache" "$xdg_link"
    make_gh_cache_stub

    run env HOME="$HOME" XDG_CACHE_HOME="$xdg_link" PATH="$HOME/bin:/usr/bin:/bin" \
        PROJECT_ROOT="$PROJECT_ROOT" GH_TRACE="$trace" GH_TRACE_CACHE_ROOT=1 \
        GH_SWAP_LINK="$xdg_link" GH_SWAP_TARGET="$swapped_cache" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
github_cli_process_state() { return 1; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
note_activity() { :; }
clean_github_cli_cache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(grep -cFx "ROOT:$physical_cache" "$trace")" -eq 2 ] || return 1
    run grep -qFx "ROOT:$swapped_cache" "$trace"
    [ "$status" -eq 1 ] || return 1
    local link_target
    link_target=$(readlink "$xdg_link" 2> /dev/null || true)
    [ "$link_target" = "$swapped_cache" ] || {
        printf 'expected swapped link %s, got %s\n' "$swapped_cache" "${link_target:-<missing>}"
        return 1
    }
}

@test "clean_github_cli_cache rejects a replaced physical root at the owner command" {
    local trace="$HOME/gh-physical-root-swap.trace"
    local physical_cache="$HOME/replaceable-cache"
    local swapped_cache="$HOME/replacement-cache"
    rm -rf "$physical_cache" "$physical_cache-old" "$swapped_cache"
    mkdir -p "$physical_cache/gh" "$swapped_cache/gh"
    make_gh_cache_stub

    run env HOME="$HOME" XDG_CACHE_HOME="$physical_cache" PATH="$HOME/bin:/usr/bin:/bin" \
        PROJECT_ROOT="$PROJECT_ROOT" GH_TRACE="$trace" \
        GH_REPLACE_ROOT="$physical_cache" GH_REPLACE_TARGET="$swapped_cache" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
github_cli_process_state() { return 1; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
note_activity() { :; }
clean_github_cli_cache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(grep -cFx 'config clear-cache --help' "$trace")" -eq 1 ] || return 1
    run grep -qFx 'config clear-cache' "$trace"
    [ "$status" -eq 1 ] || return 1
    [ -L "$physical_cache" ] || return 1
    [ -d "$swapped_cache/gh" ] || return 1
}

@test "clean_github_cli_cache refuses when gh starts at the owner command boundary" {
    local trace="$HOME/gh-process-race.trace"
    rm -rf "$HOME/.cache/gh"
    rm -f "$trace"
    mkdir -p "$HOME/.cache/gh"
    make_gh_cache_stub

    run env HOME="$HOME" PATH="$HOME/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        GH_TRACE="$trace" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
mole_defer_cleanup_family() { printf 'DEFER:%s\n' "$1"; }
pgrep_calls=0
pgrep() {
    pgrep_calls=$((pgrep_calls + 1))
    [[ $pgrep_calls -ge 2 ]]
}
clean_github_cli_cache
printf 'PGREP_CALLS=%s\n' "$pgrep_calls"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"DEFER:GitHub CLI"* ]] || return 1
    [[ "$output" == *"PGREP_CALLS=2"* ]] || return 1
    [ "$(grep -cFx 'config clear-cache --help' "$trace")" -eq 1 ] || return 1
    run grep -qFx 'config clear-cache' "$trace"
    [ "$status" -eq 1 ] || return 1
}

@test "clean_github_cli_cache preserves a symlinked cache leaf" {
    local trace="$HOME/gh-leaf-symlink.trace"
    local cache_target="$HOME/relocated-gh-cache"
    rm -rf "$HOME/.cache/gh" "$cache_target"
    mkdir -p "$HOME/.cache" "$cache_target"
    ln -s "$cache_target" "$HOME/.cache/gh"
    make_gh_cache_stub

    run env HOME="$HOME" PATH="$HOME/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        GH_TRACE="$trace" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
debug_log() { printf 'DEBUG:%s\n' "$*"; }
clean_github_cli_cache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"cache leaf is not a real directory"* ]] || return 1
    [ -L "$HOME/.cache/gh" ] || return 1
    [ ! -e "$trace" ] || return 1
}

@test "clean_github_cli_cache rejects unsafe XDG paths before probing gh" {
    local trace="$HOME/gh-invalid-xdg.trace"
    make_gh_cache_stub

    run env HOME="$HOME" XDG_CACHE_HOME="relative/cache" PATH="$HOME/bin:/usr/bin:/bin" \
        PROJECT_ROOT="$PROJECT_ROOT" GH_TRACE="$trace" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
debug_log() { printf 'DEBUG:%s\n' "$*" >&2; }
clean_github_cli_cache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"unsafe XDG_CACHE_HOME"* ]] || return 1
    [ ! -e "$trace" ] || return 1
}

@test "clean_dev_cloud continues when gh cache clearing fails" {
    local trace="$HOME/gh-failure.trace"
    rm -rf "$HOME/.cache/gh"
    rm -f "$trace"
    mkdir -p "$HOME/.cache/gh"
    make_gh_cache_stub

    run env HOME="$HOME" PATH="$HOME/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        GH_TRACE="$trace" GH_CLEAR_RC=2 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
run_with_timeout() { shift; "$@"; }
github_cli_process_state() { return 1; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
safe_clean() { printf 'SAFE:%s\n' "$2"; }
clean_dev_cloud
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(grep -cFx 'config clear-cache' "$trace")" -eq 1 ] || return 1
    [[ "$output" == *"GitHub CLI cache · stopped (owner cleanup failed)"* ]] || return 1
    [[ "$output" == *"SAFE:Google Cloud logs"* ]] || return 1
}

@test "clean_dev_cloud keeps the AWS CLI credential cache" {
    run env HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
clean_github_cli_cache() { :; }
safe_clean() { printf 'SAFE:%s|%s\n' "$1" "${*: -1}"; }
clean_dev_cloud
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SAFE:"*"|Google Cloud logs"* ]] || return 1
    [[ "$output" != *"/.aws/"* && "$output" != *"AWS CLI"* ]] || return 1
}

@test "clean_dev_cloud keeps kubectl credential plugin caches (#2096)" {
    # kubelogin, Azure kubelogin and aws-iam-authenticator keep tokens and
    # cached credentials beside kubectl's own discovery and HTTP caches.
    local test_home="$HOME/kube-cache-home"
    local kube_cache="$test_home/.kube/cache"
    mkdir -p "$kube_cache/discovery" "$kube_cache/http" "$kube_cache/oidc-login" \
        "$kube_cache/kubelogin" "$kube_cache/aws-iam-authenticator"

    run env HOME="$test_home" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
clean_github_cli_cache() { :; }
safe_clean() {
    local description="${!#}"
    while [[ $# -gt 1 ]]; do
        printf 'CLEAN=%s|%s\n' "$description" "$1"
        shift
    done
}
clean_dev_cloud
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"CLEAN=Kubernetes cache|$kube_cache/discovery"* ]] || return 1
    [[ "$output" == *"CLEAN=Kubernetes cache|$kube_cache/http"* ]] || return 1
    [[ "$output" != *"oidc-login"* && "$output" != *"kubelogin"* ]] || return 1
    [[ "$output" != *"aws-iam-authenticator"* ]] || return 1
    rm -rf "$test_home"
}

@test "clean_dev_cicd keeps the SonarScanner SSL stores (#2117)" {
    # SonarScanner reads the truststore and keystore the user created from
    # ~/.sonar/ssl; only its downloads in ~/.sonar/cache are rebuildable.
    local test_home="$HOME/sonar-home"
    local sonar_home="$test_home/.sonar"
    mkdir -p "$sonar_home/cache/engine" "$sonar_home/ssl"
    touch "$sonar_home/ssl/truststore.p12" "$sonar_home/ssl/keystore.p12"

    run env HOME="$test_home" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
safe_clean() {
    local description="${!#}"
    while [[ $# -gt 1 ]]; do
        printf 'CLEAN=%s|%s\n' "$description" "$1"
        shift
    done
}
clean_dev_cicd
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"CLEAN=SonarQube cache|$sonar_home/cache/engine"* ]] || return 1
    [[ "$output" != *"$sonar_home/ssl"* ]] || return 1
    rm -rf "$test_home"
}

@test "clean_dev_shell keeps the Oh My Zsh completions folder (#2110)" {
    # An open zsh autoloads a registered completion from it on the first Tab.
    local test_home="$HOME/omz-home"
    mkdir -p "$test_home/.oh-my-zsh/cache/completions" "$test_home/.oh-my-zsh/cache/plugin-data"
    touch "$test_home/.oh-my-zsh/cache/completions/_gh" "$test_home/.oh-my-zsh/cache/grep-alias"

    run env HOME="$test_home" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
safe_clean() {
    local description="${!#}"
    while [[ $# -gt 1 ]]; do
        printf 'CLEAN=%s|%s\n' "$description" "$1"
        shift
    done
}
clean_dev_shell
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"CLEAN=Oh My Zsh cache|$test_home/.oh-my-zsh/cache/plugin-data"* ]] || return 1
    [[ "$output" == *"CLEAN=Oh My Zsh cache|$test_home/.oh-my-zsh/cache/grep-alias"* ]] || return 1
    [[ "$output" != *"completions"* ]] || return 1
    rm -rf "$test_home"
}

@test "clean_dev_shell runs no Oh My Zsh row when only completions exist (#2110)" {
    local test_home="$HOME/omz-only-home"
    mkdir -p "$test_home/.oh-my-zsh/cache/completions"

    run env HOME="$test_home" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
safe_clean() { printf 'CLEAN=%s\n' "$*"; }
clean_dev_shell
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"Oh My Zsh"* ]] || return 1
    rm -rf "$test_home"
}

@test "clean_dev_cloud stops on GitHub CLI probe or clear cancellation" {
    local failure_phase failure_rc
    for failure_phase in help clear; do
        for failure_rc in 124 130; do
            local trace="$HOME/gh-$failure_phase-$failure_rc.trace"
            local help_rc=0
            local clear_rc=0
            if [[ "$failure_phase" == "help" ]]; then
                help_rc="$failure_rc"
            else
                clear_rc="$failure_rc"
            fi
            rm -rf "$HOME/.cache/gh"
            rm -f "$trace"
            mkdir -p "$HOME/.cache/gh"
            make_gh_cache_stub

            run env HOME="$HOME" PATH="$HOME/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
                GH_TRACE="$trace" GH_HELP_RC="$help_rc" GH_CLEAR_RC="$clear_rc" \
                MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 \
                /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
run_with_timeout() { shift; "$@"; }
github_cli_process_state() { return 1; }
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
safe_clean() { printf 'UNEXPECTED:%s\n' "$2"; }
set +e
_run_developer_cleanup_step clean_dev_cloud
rc=$?
set -e
printf 'RC=%s CANCEL=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS"
EOF

            [ "$status" -eq 0 ] || { echo "$output"; return 1; }
            [[ "$output" == *"RC=$failure_rc CANCEL=$failure_rc"* ]] || return 1
            [[ "$output" != *"UNEXPECTED:"* ]] || return 1
        done
    done
}

@test "clean_dev_npm only removes old nvm downloads for installed Node versions" {
    run env HOME="$HOME/nvm downloads" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
        NVM_DIR="" NVM_OFFLINE=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
pgrep() { return "${fixture_probe_rc:-1}"; }
ps() { return 1; }
source "$PROJECT_ROOT/bin/clean.sh"
npm() { return 1; }
clean_pnpm_stores() { :; }
clean_corepack_cache() { :; }
clean_bun_cache() { :; }
record_dry_run_cleanup_target() { printf '%s\n' "$1" >> "$HOME/preview"; }

root="$HOME/.nvm"
cache="$root/.cache"
runtime="$root/versions/node/v22.14.0/bin/node"
binary="$cache/bin/node-v22.14.0-darwin-arm64/node-v22.14.0-darwin-arm64.tar.xz"
source_tar="$cache/src/node-v22.14.0/node-v22.14.0.tar.gz"
offline="$cache/src/node-v20.1.0/node-v20.1.0.tar.xz"
recent="$cache/src/node-v22.14.0/node-v22.14.0.tar.xz"
intel="$cache/bin/node-v22.14.0-darwin-x64/node-v22.14.0-darwin-x64.tar.gz"
partial="$binary.unverified.123456/${binary##*/}"
build="${source_tar%/*}/files/out/Release/node"
other="${binary%/*}/node-v21.0.0-darwin-arm64.tar.xz"
for path in "$runtime" "$binary" "$source_tar" "$offline" "$recent" "$intel" "$partial" "$build" "$other" "$root/alias/default"; do
    mkdir -p "${path%/*}"
    printf 'fixture\n' > "$path"
    touch -t 202001010000 "$path"
done
# A minimal arm64 Mach-O executable header. Never run the fixture.
printf '\xcf\xfa\xed\xfe\x0c\x00\x00\x01\x00\x00\x00\x00\x02\x00\x00\x00' > "$runtime"
chmod +x "$runtime"
touch "$recent"

DRY_RUN=true
clean_dev_npm
[[ -f "$binary" && -f "$source_tar" ]] || exit 10
[[ -f "$HOME/preview" && "$(wc -l < "$HOME/preview")" -eq 2 ]] || exit 11
grep -Fxq "$binary" "$HOME/preview" || exit 12
grep -Fxq "$source_tar" "$HOME/preview" || exit 13

DRY_RUN=false
clean_dev_npm
[[ ! -e "$binary" && ! -e "$source_tar" ]] || exit 14
for path in "$runtime" "$offline" "$recent" "$intel" "$partial" "$build" "$other" "$root/alias/default"; do
    [[ -f "$path" ]] || exit 15
done
EOF
    [ "$status" -eq 0 ] || { echo "$status $output"; return 1; }
}

@test "nvm downloads respect offline use, links, the whitelist and install locks at the sink" {
    run env HOME="$HOME/nvm-guards" PROJECT_ROOT="$PROJECT_ROOT" NVM_DIR="" NVM_OFFLINE=0 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
pgrep() { return "${fixture_probe_rc:-1}"; }
ps() { return 1; }
source "$PROJECT_ROOT/bin/clean.sh"
root="$HOME/.nvm"
runtime="$root/versions/node/v22.14.0/bin/node"
archive="$root/.cache/src/node-v22.14.0/node-v22.14.0.tar.xz"
lock="$root/.cache/locks/v22.14.0"
mkdir -p "${runtime%/*}" "${archive%/*}"
touch "$runtime"
chmod +x "$runtime"
touch -t 202001010000 "$archive"
run_with_timeout() {
    shift
    "$@" || return $?
    return "${fixture_scan_rc:-0}"
}

# Keep recovery downloads for partial installs, even with the executable bit.
clean_nvm_downloads
[[ -f "$archive" ]] || exit 8
# A minimal arm64 Mach-O executable header. Never run the fixture.
printf '\xcf\xfa\xed\xfe\x0c\x00\x00\x01\x00\x00\x00\x00\x02\x00\x00\x00' > "$runtime"
ln -s "$HOME/missing" "${runtime%/*}/npm"
clean_nvm_downloads
[[ -f "$archive" ]] || exit 9
unlink "${runtime%/*}/npm"

fixture_scan_rc=124 clean_nvm_downloads
rc=0
fixture_scan_rc=130 clean_nvm_downloads || rc=$?
[[ $rc -eq 130 && -f "$archive" ]] || exit 16
NVM_OFFLINE=1 clean_nvm_downloads
NVM_DIR="$HOME/custom" clean_nvm_downloads
fixture_probe_rc=0 clean_nvm_downloads
fixture_probe_rc=2 clean_nvm_downloads
WHITELIST_PATTERNS=("$root/.cache/*")
clean_nvm_downloads
WHITELIST_PATTERNS=()
[[ -f "$archive" ]] || exit 10

mv "$root/.cache/src" "$HOME/linked"
ln -s "$HOME/linked" "$root/.cache/src"
clean_nvm_downloads
[[ -f "$archive" ]] || exit 11
unlink "$root/.cache/src"
mv "$HOME/linked" "$root/.cache/src"
ln "$archive" "$HOME/other"
clean_nvm_downloads
[[ -f "$archive" ]] || exit 12
unlink "$HOME/other"

# Simulate nvm acquiring the version lock after sizing, just before removal.
take_install_lock() { mkdir -p "$lock"; }
_MOLE_SAFE_REMOVE_FINAL_GUARD=take_install_lock clean_nvm_downloads
[[ -d "$lock" && -f "$archive" ]] || exit 13
rmdir "$lock"
clean_nvm_downloads
[[ ! -e "$archive" && -x "$runtime" ]] || exit 14
EOF
    [ "$status" -eq 0 ] || { echo "$status $output"; return 1; }
}

@test "clean_dev_npm prunes pnpm store without deleting orphaned global store" {
    # Real file on PATH so type -P prefers the stub over any host pnpm.
    mkdir -p "$HOME/bin"
    cat > "$HOME/bin/pnpm" <<'SCRIPT'
#!/bin/bash
[[ "${COREPACK_ENABLE_NETWORK:-}" == 0 ]] || exit 44
case "${1:-}" in
    --version) echo "11.0.0"; exit 0 ;;
    store)
        [[ "${2:-}" == "path" ]] && { echo "/tmp/pnpm-store"; exit 0; }
        [[ "${2:-}" == "prune" ]] && exit 0
        ;;
esac
exit 2
SCRIPT
    chmod +x "$HOME/bin/pnpm"

    run env HOME="$HOME" PATH="$HOME/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_tool_cache() { echo "$1|$2"; }
safe_clean() { echo "$2"; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
pgrep() { return 1; }
npm() { return 0; }
export -f pgrep npm
clean_dev_npm
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"pnpm cache|/tmp/pnpm-store"* ]] || return 1
    [[ "$output" != *"Orphaned pnpm store"* ]] || return 1
}

@test "clean_pnpm_stores prunes each distinct store from installed majors" {
    # issue #1370: active PATH pnpm (v11) plus a mise-installed pnpm 10.
    mkdir -p "$HOME/bin" "$HOME/.local/share/mise/installs/pnpm/10.34.5"
    cat > "$HOME/bin/pnpm" <<'SCRIPT'
#!/bin/bash
case "${1:-}" in
    --version) echo "11.17.0"; exit 0 ;;
    store)
        if [[ "${2:-}" == "path" ]]; then
            echo "$HOME/Library/pnpm/store/v11"
            exit 0
        fi
        if [[ "${2:-}" == "prune" ]]; then
            echo "PRUNE_V11"
            exit 0
        fi
        ;;
esac
exit 2
SCRIPT
    chmod +x "$HOME/bin/pnpm"
    cat > "$HOME/.local/share/mise/installs/pnpm/10.34.5/pnpm" <<'SCRIPT'
#!/bin/bash
case "${1:-}" in
    --version) echo "10.34.5"; exit 0 ;;
    store)
        if [[ "${2:-}" == "path" ]]; then
            echo "$HOME/.local/share/pnpm/store/v10"
            exit 0
        fi
        if [[ "${2:-}" == "prune" ]]; then
            echo "PRUNE_V10"
            exit 0
        fi
        ;;
esac
exit 2
SCRIPT
    chmod +x "$HOME/.local/share/mise/installs/pnpm/10.34.5/pnpm"

    run env HOME="$HOME" PATH="$HOME/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
export -f pgrep
clean_tool_cache() {
    local description="$1"
    local cache_path="$2"
    shift 2
    echo "CACHE:$description|$cache_path"
    "$@"
}
clean_pnpm_stores
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"CACHE:pnpm cache|$HOME/Library/pnpm/store/v11"* ]] || return 1
    [[ "$output" == *"CACHE:pnpm cache|$HOME/.local/share/pnpm/store/v10"* ]] || return 1
    [[ "$output" == *"PRUNE_V11"* ]] || return 1
    [[ "$output" == *"PRUNE_V10"* ]] || return 1
}

@test "clean_pnpm_stores discovers pnpm 11+ package-manager-store binaries newest-first and skips unusable ones (#2450)" {
    local pms_old="$HOME/Library/pnpm/package-manager-store/v11/links/@pnpm/exe/10.34.5/hash1/bin"
    local pms_new="$HOME/Library/pnpm/package-manager-store/v11/links/@pnpm/exe/10.34.10/hash2/bin"
    local pms_bad="$HOME/custom-pnpm-home/package-manager-store/v11/links/@pnpm/exe/9.15.0/hash3/bin"
    mkdir -p "$HOME/bin" "$pms_old" "$pms_new" "$pms_bad"

    cat > "$HOME/bin/pnpm" <<'SCRIPT'
#!/bin/bash
if [[ "${1:-}" == "store" && "${2:-}" == "path" ]]; then
    echo "$HOME/Library/pnpm/store/v11"
    exit 0
fi
if [[ "${1:-}" == "store" && "${2:-}" == "prune" ]]; then
    echo "PRUNE_V11"
    exit 0
fi
exit 2
SCRIPT
    chmod +x "$HOME/bin/pnpm"

    cat > "$pms_old/pnpm" <<'SCRIPT'
#!/bin/bash
if [[ "${1:-}" == "store" && "${2:-}" == "path" ]]; then
    echo "$HOME/Library/pnpm/store/v10"
    exit 0
fi
if [[ "${1:-}" == "store" && "${2:-}" == "prune" ]]; then
    echo "PRUNE_V10_OLD"
    exit 0
fi
exit 2
SCRIPT
    chmod +x "$pms_old/pnpm"

    cat > "$pms_new/pnpm" <<'SCRIPT'
#!/bin/bash
if [[ "${1:-}" == "store" && "${2:-}" == "path" ]]; then
    echo "$HOME/Library/pnpm/store/v10"
    exit 0
fi
if [[ "${1:-}" == "store" && "${2:-}" == "prune" ]]; then
    echo "PRUNE_V10_NEW"
    exit 0
fi
exit 2
SCRIPT
    chmod +x "$pms_new/pnpm"

    # Simulate an unusable binary (e.g. EPERM on store path) in PNPM_HOME.
    cat > "$pms_bad/pnpm" <<'SCRIPT'
#!/bin/bash
exit 1
SCRIPT
    chmod +x "$pms_bad/pnpm"

    run env HOME="$HOME" PNPM_HOME="$HOME/custom-pnpm-home" PATH="$HOME/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
export -f pgrep
clean_tool_cache() {
    local description="$1"
    local cache_path="$2"
    shift 2
    echo "CACHE:$description|$cache_path"
    "$@"
}
clean_pnpm_stores
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"PRUNE_V11"* ]] || return 1
    [[ "$output" == *"PRUNE_V10_NEW"* ]] || return 1
    [[ "$output" != *"PRUNE_V10_OLD"* ]] || return 1
}

@test "clean_pnpm_stores finds a standalone pnpm that PATH does not carry" {
    # The standalone installer puts pnpm in ~/Library/pnpm and only the
    # user's shell profile adds it to PATH, so a scheduled or agent run of
    # mo clean saw no pnpm and left a 650 MB store unmentioned.
    mkdir -p "$HOME/Library/pnpm"
    cat > "$HOME/Library/pnpm/pnpm" <<'SCRIPT'
#!/bin/bash
case "${1:-}" in
    --version) echo "10.20.0"; exit 0 ;;
    store)
        [[ "${2:-}" == "path" ]] && { echo "$HOME/Library/pnpm/store/v10"; exit 0; }
        [[ "${2:-}" == "prune" ]] && { echo "PRUNE_STANDALONE"; exit 0; }
        ;;
esac
exit 2
SCRIPT
    chmod +x "$HOME/Library/pnpm/pnpm"

    run env -u PNPM_HOME HOME="$HOME" PATH="/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
export -f pgrep
clean_tool_cache() {
    echo "CACHE:$1|$2"
    shift 2
    "$@"
}
clean_pnpm_stores
list_installed_pnpm_binaries | sed 's/^/BIN:/'
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"CACHE:pnpm cache|$HOME/Library/pnpm/store/v10"* ]] || return 1
    [[ "$output" == *"PRUNE_STANDALONE"* ]] || return 1
    [[ $(grep -cxF "BIN:$HOME/Library/pnpm/pnpm" <<< "$output") -eq 1 ]]
}

@test "clean_pnpm_stores skips when pnpm is running" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { printf 'DEBUG:%s\n' "$*"; }
pgrep() { return 0; }
pnpm() { echo "UNEXPECTED"; return 0; }
export -f pgrep pnpm
clean_pnpm_stores
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"skipping store prune"* ]] || return 1
    [[ "$output" != *"UNEXPECTED"* ]] || return 1
}

# Corepack and npm-installed pnpm run as `node .../pnpm.cjs`, so the busy
# guard has to match the invoked program, not the process name. `-x pnpm`
# saw only the standalone binary and let a prune race a live install.
@test "pnpm busy guard sees a corepack pnpm and ignores a lockfile mention" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

# Stand in for the real process table: pgrep -f matches its pattern against
# each full argv line.
PROCESS_TABLE=""
pgrep() {
    [[ "$1" == "-f" ]] || return 1
    printf '%s\n' "$PROCESS_TABLE" | grep -qE "$2"
}

PROCESS_TABLE="node /Users/x/.cache/node/corepack/v1/pnpm/9.1.0/bin/pnpm.cjs install"
printf 'COREPACK=%s\n' "$(pnpm_process_blocks_prune && echo block || echo allow)"
PROCESS_TABLE="vim /Users/x/project/pnpm-lock.yaml"
printf 'LOCKFILE=%s\n' "$(pnpm_process_blocks_prune && echo block || echo allow)"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"COREPACK=block"* ]] || return 1
    [[ "$output" == *"LOCKFILE=allow"* ]]
}

@test "clean_dev_npm cleans default npm residual directories" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_tool_cache() { :; }
safe_clean() { echo "$2|$1"; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
npm() {
    if [[ "$1" == "config" && "$2" == "get" && "$3" == "cache" ]]; then
        echo "$HOME/.npm"
        return 0
    fi
    return 0
}
clean_dev_npm
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"npm cache directory|$HOME/.npm/_cacache/*"* ]] || return 1
    [[ "$output" != *"$HOME/.npm/_npx/"* ]] || return 1
    [[ "$output" == *"npm logs|$HOME/.npm/_logs/*"* ]] || return 1
    [[ "$output" == *"npm prebuilds|$HOME/.npm/_prebuilds/*"* ]]
}

# Berry archives are installed dependencies for Plug'n'Play projects, unlike
# Classic's download cache. Check the producer independently of the sink.
@test "clean_dev_npm keeps Yarn Berry dependencies and cleans only Yarn Classic" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_tool_cache() { :; }
clean_pnpm_stores() { :; }
clean_corepack_cache() { :; }
clean_bun_cache() { :; }
safe_clean() { echo "$2|$1"; }
note_activity() { :; }
npm() { return 1; }
run_with_timeout() { shift; "$@"; }
clean_dev_npm
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"$HOME/.yarn/berry/cache/"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Yarn v1 cache|$HOME/Library/Caches/Yarn/*"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"|$HOME/.yarn/cache/"* ]]
}

@test "clean_dev_jvm never enters daemon cleanup while Gradle is running" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
gradle_daemon_running() { return 0; }
safe_clean() { echo "SAFE_CLEAN:${!#}"; }
clean_dev_jvm
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"SAFE_CLEAN:Gradle daemon"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:Gradle workers"* ]]
}

make_gradle_api_jar() {
    local root="$1/.gradle/caches/$2"
    mkdir -p "$root/fileHashes" "$root/generated-gradle-jars"
    printf cache > "$root/generated-gradle-jars/gradle-api-$2.jar"
    touch -t 202001010000 "$root/fileHashes/fileHashes.lock" "$root/generated-gradle-jars/generated-gradle-jars.lock" \
        "$root/generated-gradle-jars/gradle-api-$2.jar"
}

@test "clean_dev_jvm removes only old generated Gradle API jars from idle versions" {
    local fixture_home version
    fixture_home=$(mktemp -d "$HOME/jvm-jar.XXXXXX")
    for version in 8.10 9.1.0 9.2.1 9.3.0 9.4.0 9.5.0 9.5.1 9.5.2 9.6.1 9.7-rc-1; do
        make_gradle_api_jar "$fixture_home" "$version"
    done
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
DRY_RUN=false
MOLE_DRY_RUN=0
WHITELIST_PATTERNS=()
root="$HOME/.gradle/caches"
jar=generated-gradle-jars
touch "$root/9.1.0/fileHashes/fileHashes.lock" "$root/9.2.1/$jar/$jar.lock" "$root/9.3.0/$jar/gradle-api-9.3.0.jar"
ln "$root/9.4.0/$jar/gradle-api-9.4.0.jar" "$HOME/also-used"
mv "$root/9.5.0/$jar" "$HOME/linked"
ln -s "$HOME/linked" "$root/9.5.0/$jar"
mv "$root/9.5.1/$jar/gradle-api-9.5.1.jar" "$HOME/linked.jar"
ln -s "$HOME/linked.jar" "$root/9.5.1/$jar/gradle-api-9.5.1.jar"
mv "$root/9.5.2/fileHashes/fileHashes.lock" "$HOME/missing.lock"
mkdir -p "$root/modules-2" "$root/8.10/kotlin-dsl" "$HOME/.gradle/wrapper"
touch -t 202001010000 "$root/modules-2/dependency.jar" "$root/8.10/$jar/gradle-api-8.9.jar" \
    "$root/8.10/kotlin-dsl/script" "$HOME/.gradle/wrapper/gradle.zip"
clean_dev_jvm
[[ ! -e "$root/8.10/$jar/gradle-api-8.10.jar" && ! -e "$root/9.6.1/$jar/gradle-api-9.6.1.jar" && "$files_cleaned" == 2 ]] || exit 1
for version in 9.1.0 9.2.1 9.3.0 9.4.0 9.5.0 9.5.1 9.5.2 9.7-rc-1; do
    [[ -f "$root/$version/$jar/gradle-api-$version.jar" ]] || { echo "Lost $version"; exit 1; }
done
for file in "$root/8.10/$jar/$jar.lock" "$root/8.10/fileHashes/fileHashes.lock" "$root/modules-2/dependency.jar" \
    "$root/8.10/$jar/gradle-api-8.9.jar" "$root/8.10/kotlin-dsl/script" "$HOME/.gradle/wrapper/gradle.zip"; do
    [[ -f "$file" ]] || { echo "Lost $file"; exit 1; }
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "clean_dev_jvm respects Gradle API jar protection and checks version use again at removal" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/jvm-guard.XXXXXX")
    make_gradle_api_jar "$fixture_home" 9.6.1
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
root="$HOME/.gradle/caches/9.6.1"
jar="$root/generated-gradle-jars/gradle-api-9.6.1.jar"
DRY_RUN=false
MOLE_DRY_RUN=0
pgrep() { return "$gradle_rc"; }
gradle_rc=1
WHITELIST_PATTERNS=("${DEFAULT_WHITELIST_PATTERNS[@]}")
clean_dev_jvm
[[ -f "$jar" ]] || exit 1
WHITELIST_PATTERNS=("$jar")
clean_dev_jvm
[[ -f "$jar" ]] || exit 1
WHITELIST_PATTERNS=()
for gradle_rc in 0 2; do
    clean_dev_jvm
    [[ -f "$jar" ]] || exit 1
done
pgrep() { printf '%s\n' "$gradle_cmd" | grep -Eq "$2"; }
for gradle_cmd in 'java org.gradle.launcher.GradleMain help' 'java -jar /lib/gradle-gradle-cli-main-9.6.1.jar help' \
    'java org.gradle.wrapper.GradleWrapperMain' 'java -jar /gradle/wrapper/gradle-wrapper.jar'; do
    gradle_daemon_running || { echo "Missed $gradle_cmd"; exit 1; }
done
pgrep() { return 1; }
DRY_RUN=true MOLE_DRY_RUN=1 clean_dev_jvm
[[ -f "$jar" ]] || exit 1
_MOLE_SAFE_REMOVE_FINAL_GUARD=gradle_test_refresh
gradle_test_refresh() { touch "$root/fileHashes/fileHashes.lock" "$HOME/rechecked"; }
clean_dev_jvm
[[ -f "$HOME/rechecked" && -f "$jar" ]] || exit 1
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Gradle build cache"*"dry"* ]]
}

@test "clean_dev_jvm discards an incomplete candidate listing (#1674)" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/jvm-incomplete.XXXXXX")
    mkdir -p "$fixture_home/.gradle/caches/build-cache-1" "$fixture_home/.gradle/notifications"
    touch "$fixture_home/.gradle/caches/build-cache-1/entry" "$fixture_home/.gradle/notifications/entry"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() {
    printf 'BOUNDED_LISTING\n' >&3
    printf '%s\0' "$HOME/.gradle/caches/build-cache-1/entry"
    return 124
}
gradle_daemon_running() { printf 'UNEXPECTED_PROBE\n'; return 1; }
safe_clean() { printf 'UNEXPECTED_CLEAN\n'; }
clean_dev_jvm 3> "$HOME/listing.trace"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"UNEXPECTED_PROBE"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]] || return 1
    [ "$(cat "$fixture_home/listing.trace")" = BOUNDED_LISTING ] || return 1
    [ -f "$fixture_home/.gradle/caches/build-cache-1/entry" ]
}

@test "clean_dev_jvm bounds a slow producer and discards partial targets (#1674)" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/jvm-slow.XXXXXX")
    mkdir -p "$fixture_home/.gradle/caches/build-cache-1" "$fixture_home/bin"
    touch "$fixture_home/.gradle/caches/build-cache-1/entry"
    cat > "$fixture_home/bin/find" <<'SCRIPT'
#!/bin/bash
printf 'FIND_STARTED\n' >> "$HOME/listing.trace"
printf '%s\0' "$HOME/.gradle/caches/build-cache-1"
sleep 5
SCRIPT
    chmod +x "$fixture_home/bin/find"
    run env HOME="$fixture_home" PATH="$fixture_home/bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TIMEOUT_HINT_SCAN_SEC=2 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
SECONDS=0
gradle_daemon_running() { printf 'UNEXPECTED_PROBE\n'; return 1; }
safe_clean() { printf 'UNEXPECTED_CLEAN\n'; }
clean_dev_jvm
printf 'ELAPSED:%s\n' "$SECONDS"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(cat "$fixture_home/listing.trace")" = FIND_STARTED ] || return 1
    [[ "$output" != *"UNEXPECTED_PROBE"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]] || return 1
    local elapsed="${output##*ELAPSED:}"
    [ "$elapsed" -lt 5 ]
}

@test "clean_dev_jvm propagates a listing signal before later cleanup (#1674)" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/jvm-signal.XXXXXX")
    mkdir -p "$fixture_home/.gradle/notifications"
    touch "$fixture_home/.gradle/notifications/entry"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { printf 'SIGNALLED\n' >&3; return 130; }
gradle_daemon_running() { return 1; }
safe_clean() { printf 'UNEXPECTED_CLEAN\n'; }
clean_dev_jvm 3> "$HOME/listing.trace"
printf 'UNEXPECTED_LATER_STEP\n'
EOF
    [ "$status" -eq 130 ] || { echo "$output"; return 1; }
    [ "$(cat "$fixture_home/listing.trace")" = SIGNALLED ] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_LATER_STEP"* ]]
}

@test "clean_dev_jvm listing keeps hidden and dependency entries out of cleanup (#1674)" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/jvm-listing.XXXXXX")
    mkdir -p "$fixture_home/.gradle/caches/build-cache-1" "$fixture_home/.gradle/caches/modules-2" "$fixture_home/.gradle/daemon/8.14"
    touch "$fixture_home/.gradle/caches/build-cache-1/entry" "$fixture_home/.gradle/caches/build-cache-1/.hidden" "$fixture_home/.gradle/caches/modules-2/keep"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
WHITELIST_PATTERNS=()
gradle_daemon_running() { return 1; }
safe_clean() { printf 'TARGET:%s\n' "$@"; }
clean_dev_jvm
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"TARGET:$fixture_home/.gradle/caches/build-cache-1/entry"* ]] || return 1
    [[ "$output" == *"TARGET:$fixture_home/.gradle/daemon/8.14"* ]] || return 1
    [[ "$output" != *".hidden"* ]] || return 1
    [[ "$output" != *"modules-2"* ]]
}

@test "clean_dev_jvm spends a slow build cache filter on that group only (#1674)" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/jvm-budget.XXXXXX")
    mkdir -p "$fixture_home/.gradle/caches/build-cache-1" "$fixture_home/.gradle/notifications"
    touch "$fixture_home/.gradle/caches/build-cache-1/entry-1" "$fixture_home/.gradle/caches/build-cache-1/entry-2" \
        "$fixture_home/.gradle/notifications/entry"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
WHITELIST_PATTERNS=()
SECONDS=0
# Every build cache entry costs the whole scan budget, as thousands of them do.
mole_cleanup_targets_exist() {
    case "$1" in
        */caches/build-cache-*) SECONDS=$((SECONDS + MOLE_TIMEOUT_HINT_SCAN_SEC)) ;;
    esac
    return 0
}
gradle_daemon_running() { return 1; }
safe_clean() { printf 'TARGET:%s\n' "$@"; }
clean_dev_jvm
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"TARGET:$fixture_home/.gradle/notifications/entry"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"build-cache-1"* ]]
}

@test "clean_dev_jvm skips the protection probe for whitelisted Gradle entries (#1674)" {
    local fixture_home
    fixture_home=$(mktemp -d "$HOME/jvm-whitelisted.XXXXXX")
    mkdir -p "$fixture_home/.gradle/caches/build-cache-1" "$fixture_home/.gradle/notifications"
    touch "$fixture_home/.gradle/caches/build-cache-1/entry-1" "$fixture_home/.gradle/caches/build-cache-1/entry-2" \
        "$fixture_home/.gradle/notifications/entry"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
WHITELIST_PATTERNS=("$HOME/.gradle/caches/*")
# should_protect_path costs about 10 ms per path, so thousands of whitelisted
# build cache entries must be settled by the cheap pattern match instead.
should_protect_path() { printf '%s\n' "$1" >> "$HOME/probes"; return 1; }
gradle_daemon_running() { return 1; }
safe_clean() { printf 'TARGET:%s\n' "$@"; }
clean_dev_jvm
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"TARGET:$fixture_home/.gradle/notifications/entry"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"build-cache-1"* ]] || return 1
    [ "$(cat "$fixture_home/probes")" = "$fixture_home/.gradle/notifications/entry" ]
}

@test "clean_dev_jvm fails closed for every Gradle target when the process probe errors" {
    rm -rf "$HOME/.gradle/caches" "$HOME/.gradle/notifications" "$HOME/.gradle/daemon" "$HOME/.gradle/workers"
    mkdir -p "$HOME/.gradle/caches/build-cache-1" "$HOME/.gradle/notifications" "$HOME/.gradle/daemon/8.14" "$HOME/.gradle/workers/worker-1"
    touch "$HOME/.gradle/caches/build-cache-1/entry" "$HOME/.gradle/notifications/entry" "$HOME/.gradle/daemon/8.14/entry" "$HOME/.gradle/workers/worker-1/entry"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 2; }
safe_clean() { echo "SAFE_CLEAN:${!#}"; }
clean_dev_jvm
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Gradle targets · skipped (process state unknown)"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:Gradle"* ]] || return 1
}

@test "clean_dev_jvm stops its scan spinner before every exit and row" {
    rm -rf "$HOME/.gradle/caches" "$HOME/.gradle/notifications" "$HOME/.gradle/daemon" "$HOME/.gradle/workers"
    mkdir -p "$HOME/.gradle/caches/build-cache-1" "$HOME/.gradle/notifications"
    touch "$HOME/.gradle/caches/build-cache-1/entry" "$HOME/.gradle/notifications/entry" "$HOME/.gradle/notifications/entry2"

    local scenario
    for scenario in unknown running listing-failed whitelisted budget; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SCENARIO="$scenario" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
spinner=off
start_section_spinner() { spinner=on; }
stop_section_spinner() { spinner=off; }
note_activity() { echo "ROW spinner=$spinner"; }
mole_defer_cleanup_family() { echo "DEFER spinner=$spinner"; }
safe_clean() { echo "SAFE_CLEAN spinner=$spinner"; }
case "$SCENARIO" in
    unknown) pgrep() { return 2; } ;;
    running) gradle_daemon_running() { return 0; } ;;
    listing-failed) run_with_timeout() { return 124; } ;;
    whitelisted) is_path_whitelisted() { return 0; } ;;
    # The first entry spends the budget; the second hits the non-build deadline exit.
    budget) is_path_whitelisted() { SECONDS=$((SECONDS + MOLE_TIMEOUT_HINT_SCAN_SEC + 1)); return 1; } ;;
esac
clean_dev_jvm
echo "RETURN spinner=$spinner"
EOF
        [ "$status" -eq 0 ] || { echo "$scenario: $output"; return 1; }
        [[ "$output" == *"RETURN spinner=off"* ]] || { echo "$scenario: $output"; return 1; }
        [[ "$output" != *"spinner=on"* ]] || { echo "$scenario: $output"; return 1; }
        case "$scenario" in
            unknown) [[ "$output" == *"ROW spinner=off"* ]] || { echo "$scenario: $output"; return 1; } ;;
            running) [[ "$output" == *"DEFER spinner=off"* ]] || { echo "$scenario: $output"; return 1; } ;;
            *) [[ "$output" != *"SAFE_CLEAN"* ]] || { echo "$scenario: $output"; return 1; } ;;
        esac
    done
}

@test "clean_dev_jvm defers every Gradle target while Gradle is running" {
    rm -rf "$HOME/.gradle/caches" "$HOME/.gradle/notifications" "$HOME/.gradle/daemon" "$HOME/.gradle/workers"
    mkdir -p "$HOME/.gradle/caches/build-cache-1" "$HOME/.gradle/notifications" "$HOME/.gradle/daemon/8.14" "$HOME/.gradle/workers/worker-1"
    touch "$HOME/.gradle/caches/build-cache-1/entry" "$HOME/.gradle/notifications/entry" "$HOME/.gradle/daemon/8.14/entry" "$HOME/.gradle/workers/worker-1/entry"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
gradle_daemon_running() { return 0; }
defer_cleanup_family() { echo "DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:${!#}"; }
clean_dev_jvm
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"DEFER:Gradle"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN:Gradle"* ]] || return 1
}

@test "clean_dev_jvm cleans every Gradle target when idle" {
    rm -rf "$HOME/.gradle/caches" "$HOME/.gradle/notifications" "$HOME/.gradle/daemon" "$HOME/.gradle/workers"
    mkdir -p "$HOME/.gradle/caches/build-cache-1" "$HOME/.gradle/notifications" "$HOME/.gradle/daemon/8.14" "$HOME/.gradle/workers/worker-1"
    touch "$HOME/.gradle/caches/build-cache-1/entry" "$HOME/.gradle/notifications/entry" "$HOME/.gradle/daemon/8.14/entry" "$HOME/.gradle/workers/worker-1/entry"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
gradle_daemon_running() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
clean_dev_jvm
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"SAFE_CLEAN:Gradle build cache|"* ]] || return 1
    [[ "$output" == *"SAFE_CLEAN:Gradle notifications cache|"* ]] || return 1
    [[ "$output" == *"SAFE_CLEAN:"*".gradle/daemon/8.14"* ]] || return 1
    [[ "$output" == *"SAFE_CLEAN:"*".gradle/workers/worker-1"* ]] || return 1
    rm -rf "$HOME/.gradle"
}

@test "clean_dev_jvm stops remaining Gradle cleanup when the delete guard refuses" {
    rm -rf "$HOME/.gradle/caches" "$HOME/.gradle/notifications" "$HOME/.gradle/daemon" "$HOME/.gradle/workers"
    mkdir -p "$HOME/.gradle/caches/build-cache-1" "$HOME/.gradle/notifications" "$HOME/.gradle/daemon/8.14" "$HOME/.gradle/workers/worker-1"
    touch "$HOME/.gradle/caches/build-cache-1/entry" "$HOME/.gradle/notifications/entry" "$HOME/.gradle/daemon/8.14/entry" "$HOME/.gradle/workers/worker-1/entry"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
gradle_daemon_running() { return 1; }
_dev_process_delete_guard_allows() { return 1; }
defer_cleanup_family() { echo "DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:${!#}"; }
clean_dev_jvm
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"DEFER:Gradle"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN:Gradle"* ]] || return 1
    rm -rf "$HOME/.gradle"
}

@test "clean_dev_jvm ignores empty Gradle daemon roots while active" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
rm -rf "$HOME/.gradle/daemon" "$HOME/.gradle/workers"
mkdir -p "$HOME/.gradle/daemon" "$HOME/.gradle/workers"
gradle_daemon_running() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:${!#}"; }
clean_dev_jvm
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN:Gradle daemon"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN:Gradle workers"* ]] || return 1
    [[ "$output" != *"process state unknown"* ]]
}

@test "clean_dev_jvm ignores broken-symlink-only Gradle roots while active" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
rm -rf "$HOME/.gradle/daemon" "$HOME/.gradle/workers"
mkdir -p "$HOME/.gradle/daemon" "$HOME/.gradle/workers"
ln -s "$HOME/missing-gradle-daemon" "$HOME/.gradle/daemon/broken"
ln -s "$HOME/missing-gradle-worker" "$HOME/.gradle/workers/broken"
mkdir -p "$HOME/.gradle/daemon/compiled/com.apple.e5rt.e5bundlecache"
gradle_daemon_running() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:${!#}"; }
clean_dev_jvm
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN:Gradle daemon"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN:Gradle workers"* ]]
}

@test "clean_dev_jvm ignores active whitelist-only Gradle daemon entries" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
rm -rf "$HOME/.gradle/daemon" "$HOME/.gradle/workers"
mkdir -p "$HOME/.gradle/daemon"
target="$HOME/.gradle/daemon/whitelisted"
touch "$target"
is_path_whitelisted() { [[ "$1" == "$target" ]]; }
gradle_daemon_running() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { :; }
clean_dev_jvm
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER:Gradle"* ]]
}

@test "clean_conda_metadata_caches honors package cache whitelist before conda clean" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
WHITELIST_PATTERNS=("$HOME/anaconda3/pkgs")
conda() { echo "conda called"; return 0; }
export -f conda
clean_conda_metadata_caches
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"conda index/tarball/log caches · skipped (whitelist)"* ]] || return 1
    [[ "$output" != *"conda called"* ]]
}

@test "clean_dev_npm cleans custom npm cache path when detected" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_tool_cache() { :; }
safe_clean() { echo "$2|$1"; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
npm() {
    if [[ "$1" == "config" && "$2" == "get" && "$3" == "cache" ]]; then
        echo "/tmp/mole-custom-npm-cache"
        return 0
    fi
    return 0
}
clean_dev_npm
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"npm cache directory|$HOME/.npm/_cacache/*"* ]] || return 1
    [[ "$output" == *"npm cache directory (custom path)|/tmp/mole-custom-npm-cache/_cacache/*"* ]] || return 1
    [[ "$output" != *"/_npx/"* ]] || return 1
    [[ "$output" == *"npm logs (custom path)|/tmp/mole-custom-npm-cache/_logs/*"* ]] || return 1
    [[ "$output" == *"npm prebuilds (custom path)|/tmp/mole-custom-npm-cache/_prebuilds/*"* ]]
}

@test "clean_dev_npm preserves installed npx packages in default and custom caches (#1870)" {
    run env HOME="$BATS_TEST_TMPDIR/home" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" \
        MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/bin/clean.sh"
clean_pnpm_stores() { :; }
clean_corepack_cache() { :; }
bun() { return 1; }
run_with_timeout() { shift; "$@"; }
npm() {
    case "$*" in
        'config get cache') printf '%s\n' "$npm_test_cache" ;;
        'cache clean --force') return 0 ;;
        *) return 1 ;;
    esac
}
for npm_test_cache in "$HOME/.npm" "$HOME/custom-npm-cache"; do
    for DRY_RUN in true false; do
        export DRY_RUN
        for cache in "$HOME/.npm" "$npm_test_cache"; do
            mkdir -p "$cache/_npx/fixture/node_modules/fixture" "$cache/_cacache/fixture"
            printf 'RESOURCE_OK' > "$cache/_npx/fixture/node_modules/fixture/resource.txt"
            printf 'CACHE' > "$cache/_cacache/fixture/data"
        done
        clean_dev_npm
        for cache in "$HOME/.npm" "$npm_test_cache"; do
            [[ "$(cat "$cache/_npx/fixture/node_modules/fixture/resource.txt")" == RESOURCE_OK ]] || exit 1
            if [[ "$DRY_RUN" == false ]]; then
                [[ ! -e "$cache/_cacache/fixture" ]] || exit 1
            else
                [[ -f "$cache/_cacache/fixture/data" ]] || exit 1
            fi
        done
    done
done
EOF

    [ "$status" -eq 0 ]
}

@test "pnpm dlx installs survive the cache sweep while pnpm metadata is still cleaned" {
    # pnpm keeps `pnpm dlx` packages under ~/Library/Caches/pnpm/dlx, beside
    # rebuildable registry metadata; the generic sweep used to take both.
    run env HOME="$BATS_TEST_TMPDIR/home" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" \
        MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/bin/clean.sh"
load_mole_whitelist "$HOME"
clean_pnpm_stores() { :; }
clean_corepack_cache() { :; }
bun() { return 1; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
pnpm_cache="$HOME/Library/Caches/pnpm"
for DRY_RUN in true false; do
    export DRY_RUN
    mkdir -p "$pnpm_cache/dlx/abc123/node_modules/tool" \
        "$pnpm_cache/metadata-v1.3/registry.npmjs.org" \
        "$HOME/Library/Caches/ordinary-app"
    printf 'RESOURCE_OK' > "$pnpm_cache/dlx/abc123/node_modules/tool/index.js"
    printf '{}' > "$pnpm_cache/metadata-v1.3/registry.npmjs.org/tool.json"
    printf 'junk' > "$HOME/Library/Caches/ordinary-app/junk"
    clean_user_essentials > /dev/null
    clean_dev_npm > /dev/null
    [[ "$(cat "$pnpm_cache/dlx/abc123/node_modules/tool/index.js")" == RESOURCE_OK ]] || {
        echo "DLX_LOST:$DRY_RUN"
        exit 1
    }
    if [[ "$DRY_RUN" == false ]]; then
        [[ ! -e "$pnpm_cache/metadata-v1.3/registry.npmjs.org" ]] || { echo "METADATA_KEPT"; exit 1; }
        # Positive control: the generic sweep really ran.
        [[ ! -e "$HOME/Library/Caches/ordinary-app/junk" ]] || { echo "SWEEP_SKIPPED"; exit 1; }
    else
        [[ -f "$pnpm_cache/metadata-v1.3/registry.npmjs.org/tool.json" ]] || { echo "DRY_RUN_REMOVED"; exit 1; }
    fi
done
echo PNPM_OK
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *PNPM_OK* ]] || { echo "$output"; return 1; }
}

@test "PDM installs and project plugins survive the cache sweep while PDM caches are still cleaned" {
    # With install.cache on, project environments symlink into
    # ~/Library/Caches/pdm/packages, and `pdm install --plugins` puts project
    # plugins under plugins/, beside the caches `pdm cache clear` empties.
    # The generic sweep used to take the whole pdm root.
    run env HOME="$BATS_TEST_TMPDIR/home" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" \
        MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME/.config/mole"
source "$PROJECT_ROOT/bin/clean.sh"
# A saved entry of the user's own replaces the default rows, so only the
# hard-safety list can keep the PDM folders.
printf '%s\n' "$HOME/keep-unrelated/*" > "$HOME/.config/mole/whitelist"
load_mole_whitelist "$HOME"
pip3() { return 1; }
run_with_timeout() { shift; "$@"; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
pdm_cache="$HOME/Library/Caches/pdm"
installed="$pdm_cache/packages/requests-2.32.3-py3-none-any/lib/requests/__init__.py"
plugin="$pdm_cache/plugins/demo-0123456789ab/lib/python3.12/site-packages/pdm_demo/__init__.py"
for DRY_RUN in true false; do
    export DRY_RUN
    mkdir -p "${installed%/*}" "${plugin%/*}" "$pdm_cache/http/0" "$pdm_cache/wheels/ab" \
        "$HOME/Library/Caches/ordinary-app"
    printf 'INSTALLED' > "$installed"
    printf 'PLUGIN' > "$plugin"
    printf 'response' > "$pdm_cache/http/0/entry"
    printf 'wheel' > "$pdm_cache/wheels/ab/demo-1.0-py3-none-any.whl"
    printf 'junk' > "$HOME/Library/Caches/ordinary-app/junk"
    clean_user_essentials > /dev/null
    clean_dev_python > /dev/null
    [[ "$(cat "$installed")" == INSTALLED ]] || { echo "PACKAGES_LOST:$DRY_RUN"; exit 1; }
    [[ "$(cat "$plugin")" == PLUGIN ]] || { echo "PLUGINS_LOST:$DRY_RUN"; exit 1; }
    if [[ "$DRY_RUN" == false ]]; then
        [[ ! -e "$pdm_cache/http/0" ]] || { echo "HTTP_KEPT"; exit 1; }
        [[ ! -e "$pdm_cache/wheels/ab" ]] || { echo "WHEELS_KEPT"; exit 1; }
        # Positive control: the generic sweep really ran.
        [[ ! -e "$HOME/Library/Caches/ordinary-app/junk" ]] || { echo "SWEEP_SKIPPED"; exit 1; }
    else
        [[ -f "$pdm_cache/http/0/entry" ]] || { echo "DRY_RUN_REMOVED"; exit 1; }
    fi
done
echo PDM_OK
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *PDM_OK* ]] || { echo "$output"; return 1; }
}

@test "clean_dev_npm falls back to default cache when npm path is invalid" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_tool_cache() { :; }
safe_clean() { echo "$2|$1"; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
npm() {
    if [[ "$1" == "config" && "$2" == "get" && "$3" == "cache" ]]; then
        echo "relative-cache"
        return 0
    fi
    return 0
}
clean_dev_npm
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"npm cache directory|$HOME/.npm/_cacache/*"* ]] || return 1
    [[ "$output" != *"(custom path)"* ]]
}

@test "clean_dev_npm treats default cache path with trailing slash as same path" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_tool_cache() { :; }
safe_clean() { echo "$2|$1"; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
npm() {
    if [[ "$1" == "config" && "$2" == "get" && "$3" == "cache" ]]; then
        echo "$HOME/.npm/"
        return 0
    fi
    return 0
}
clean_dev_npm
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"npm cache directory|$HOME/.npm/_cacache/*"* ]] || return 1
    [[ "$output" != *"(custom path)"* ]]
}

@test "clean_dev_npm cleans default bun cache when bun is unavailable" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_tool_cache() { echo "$1|$*"; }
safe_clean() { echo "$2|$1"; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
npm() { return 0; }
bun() { return 1; }
bun_process_state() { return 1; }
export -f npm bun
clean_dev_npm
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Bun cache|$HOME/.bun/install/cache/*"* ]] || return 1
    [[ "$output" != *"bun cache|bun cache bun pm cache rm"* ]] || return 1
    [[ "$output" != *"Orphaned bun cache"* ]]
}

@test "clean_dev_npm uses bun cache command for default bun cache path" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_tool_cache() { echo "$1|$*"; }
bun_process_state() { return 1; }
safe_clean() { echo "$2|$1"; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
npm() { return 0; }
bun() {
    if [[ "$1" == "--version" ]]; then
        echo "1.2.0"
        return 0
    fi
    if [[ "$1" == "pm" && "$2" == "cache" && "${3:-}" == "rm" ]]; then
        return 0
    fi
    if [[ "$1" == "pm" && "$2" == "cache" ]]; then
        echo "$HOME/.bun/install/cache"
        return 0
    fi
    return 0
}
export -f npm bun
clean_dev_npm
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"bun cache|bun cache "*" _bun_pm_cache_rm"* ]] || return 1
    [[ "$output" != *"Bun cache|$HOME/.bun/install/cache/*"* ]] || return 1
    [[ "$output" != *"Orphaned bun cache"* ]]
}

@test "clean_dev_npm cleans orphaned default bun cache when custom path is configured" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_tool_cache() { echo "$1|$*"; }
bun_process_state() { return 1; }
safe_clean() { echo "$2|$1"; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
npm() { return 0; }
bun() {
    if [[ "$1" == "--version" ]]; then
        echo "1.2.0"
        return 0
    fi
    if [[ "$1" == "pm" && "$2" == "cache" && "${3:-}" == "rm" ]]; then
        return 0
    fi
    if [[ "$1" == "pm" && "$2" == "cache" ]]; then
        echo "/tmp/mole-bun-cache"
        return 0
    fi
    return 0
}
export -f npm bun
clean_dev_npm
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"bun cache|bun cache "*" _bun_pm_cache_rm"* ]] || return 1
    [[ "$output" == *"Orphaned bun cache|$HOME/.bun/install/cache/*"* ]]
}

@test "clean_dev_npm treats default bun cache path with trailing slash as same path" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_tool_cache() { echo "$1|$*"; }
bun_process_state() { return 1; }
safe_clean() { echo "$2|$1"; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
npm() { return 0; }
bun() {
    if [[ "$1" == "--version" ]]; then
        echo "1.2.0"
        return 0
    fi
    if [[ "$1" == "pm" && "$2" == "cache" && "${3:-}" == "rm" ]]; then
        return 0
    fi
    if [[ "$1" == "pm" && "$2" == "cache" ]]; then
        echo "$HOME/.bun/install/cache/"
        return 0
    fi
    return 0
}
export -f npm bun
clean_dev_npm
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"bun cache|bun cache "*" _bun_pm_cache_rm"* ]] || return 1
    [[ "$output" != *"Orphaned bun cache"* ]]
}

@test "clean_dev_npm keeps the bun cache when the bun cache command fails or times out" {
    # The owner-command rule never falls back to direct deletion: a failed or
    # timed-out `bun pm cache rm` keeps the cache it was asked to clear.
    local rm_rc
    for rm_rc in 1 124; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BUN_RM_RC="$rm_rc" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
bun_process_state() { return 1; }
debug_log() { :; }
safe_clean() { echo "$2|$1"; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
npm() { return 0; }
bun() {
    if [[ "$1" == "--version" ]]; then
        echo "1.2.0"
        return 0
    fi
    if [[ "$1" == "pm" && "$2" == "cache" && "${3:-}" == "rm" ]]; then
        return "$BUN_RM_RC"
    fi
    if [[ "$1" == "pm" && "$2" == "cache" ]]; then
        echo "$HOME/custom-bun-cache"
        return 0
    fi
    return 0
}
export -f npm bun
mkdir -p "$HOME/custom-bun-cache"
mkdir -p "$(dirname "$LOG_FILE")"
: > "$LOG_FILE"
clean_dev_npm
echo "RM_RC=$BUN_RM_RC"
grep -c 'bun cache timed out and was skipped: .*bun pm cache rm$' "$LOG_FILE" | sed 's/^/TIMEOUT_LOGGED=/' || true
EOF

        [ "$status" -eq 0 ] || { echo "rc=$rm_rc $output"; return 1; }
        [[ "$output" == *"RM_RC=$rm_rc"* ]] || { echo "rc=$rm_rc $output"; return 1; }
        [[ "$output" != *"custom-bun-cache/*"* ]] || { echo "rc=$rm_rc $output"; return 1; }
        local logged=0
        [[ $rm_rc -eq 124 ]] && logged=1
        [[ "$output" == *"TIMEOUT_LOGGED=$logged"* ]] || { echo "rc=$rm_rc $output"; return 1; }
        # The default root is no longer bun's, so it is still an orphan.
        [[ "$output" == *"Orphaned bun cache|$HOME/.bun/install/cache/*"* ]] || { echo "rc=$rm_rc $output"; return 1; }
    done
}

@test "bun owner cleanup requires a confirmed cache root and an idle bun" {
    # `bun pm cache rm` clears bun's configured root, so a guessed default or a
    # running bun or bunx keeps the owner command from starting; the default
    # root left behind by a custom configuration waits for an idle bun too.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_pnpm_stores() { :; }
clean_corepack_cache() { :; }
debug_log() { :; }
note_activity() { :; }
safe_clean() { echo "SAFE_CLEAN:$2"; }
mole_defer_cleanup_family() { echo "DEFER:$1"; }
run_with_timeout() { shift; "$@"; }
npm() { return 0; }
bun_process_state() {
    # "1then0" reads idle at the pre-check and running at the command.
    if [[ "$OWNER_STATE" == 1then0 ]]; then
        local calls
        calls=$(($(cat "$HOME/bun-probe.count") + 1))
        echo "$calls" > "$HOME/bun-probe.count"
        [[ $calls -eq 1 ]] && return 1
        return 0
    fi
    return "$OWNER_STATE"
}
bun() {
    case "$*" in
        --version) echo "1.2.0" ;;
        'pm cache rm') echo BUN_RM >> "$HOME/bun-rm.trace" ;;
        'pm cache')
            [[ "$QUERY" == fail ]] && return 1
            printf '%s\n' "$QUERY"
            ;;
    esac
}
mkdir -p "$HOME/custom-bun-cache" "$HOME/.bun/install/cache/pkg"
export DRY_RUN=false
for case_spec in "fail 1" "relative/cache 1" "/ 1" "$HOME/custom-bun-cache 0" "$HOME/custom-bun-cache 2" "$HOME/custom-bun-cache 1then0" "$HOME/custom-bun-cache 1"; do
    QUERY="${case_spec% *}"
    OWNER_STATE="${case_spec##* }"
    : > "$HOME/bun-rm.trace"
    echo 0 > "$HOME/bun-probe.count"
    out=$(clean_bun_cache 2>&1) || { echo "RC:$case_spec:$?"; exit 1; }
    rm_runs=$(grep -c '^BUN_RM$' "$HOME/bun-rm.trace" || true)
    orphan=$(printf '%s\n' "$out" | grep -c '^SAFE_CLEAN:Orphaned bun cache$' || true)
    label="${QUERY##*/}"
    echo "CASE=${label:-root}:$OWNER_STATE RM=$rm_runs ORPHAN=$orphan"
done
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"CASE=fail:1 RM=0 ORPHAN=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CASE=cache:1 RM=0 ORPHAN=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CASE=root:1 RM=0 ORPHAN=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CASE=custom-bun-cache:0 RM=0 ORPHAN=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CASE=custom-bun-cache:1then0 RM=0 "* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CASE=custom-bun-cache:2 RM=0 ORPHAN=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CASE=custom-bun-cache:1 RM=1 ORPHAN=1"* ]] || { echo "$output"; return 1; }
}

# bun and mise empty their whole configured folder, user files included. The
# stubs do the same, and the entry names come from real bun 1.5.0 and mise
# 2026.12.21 caches.
run_shared_owner_root() {
    local tool="$1" root="$2" dry="${3:-false}"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TOOL="$tool" ROOT="$root" DRY="$dry" PATH="$OWNER_PATH" \
        MOLE_TEST_NO_AUTH=1 GOMODCACHE="$root" BUN_INSTALL_CACHE_DIR="$root" MISE_CACHE_DIR="$root" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN="$DRY"
WHITELIST_PATTERNS=()
note_activity() { :; }
pgrep() { return 1; }
log_operation() { echo "ROW:$2:$4"; }
safe_clean() { echo "DIRECT:$*"; }
case "$TOOL" in
    bun) clean_bun_cache ;;
    go) clean_go_cache_root "$ROOT" GOMODCACHE -modcache "Go module cache" ;;
    *) clean_dev_mise ;;
esac
EOF
}

make_shared_owner_stubs() {
    OWNER_PATH="$BATS_TEST_TMPDIR/owner-bin:/usr/bin:/bin:/usr/sbin:/sbin"
    mkdir -p "$BATS_TEST_TMPDIR/owner-bin"
    cat > "$BATS_TEST_TMPDIR/owner-bin/bun" << 'SCRIPT'
#!/bin/bash
root="${BUN_INSTALL_CACHE_DIR:-$HOME/.bun/install/cache}"
case "$*" in
    --version) echo 1.5.0 ;;
    'pm cache' | 'cache path') printf '%s\n' "$root" ;;
    'pm cache rm' | 'cache clear' | 'clean -modcache') find "$root" -mindepth 1 -delete ;;
    *) exit 1 ;;
esac
SCRIPT
    # shellcheck disable=SC2016  # The text of the fake script, not an expansion.
    sed 's#BUN_INSTALL_CACHE_DIR:-$HOME/.bun/install/cache#MISE_CACHE_DIR:-$HOME/Library/Caches/mise#' \
        "$BATS_TEST_TMPDIR/owner-bin/bun" > "$BATS_TEST_TMPDIR/owner-bin/mise"
    # shellcheck disable=SC2016  # The text of the fake script, not an expansion.
    sed 's#BUN_INSTALL_CACHE_DIR:-$HOME/.bun/install/cache#GOMODCACHE:-$HOME/go/pkg/mod#' \
        "$BATS_TEST_TMPDIR/owner-bin/bun" > "$BATS_TEST_TMPDIR/owner-bin/go"
    chmod +x "$BATS_TEST_TMPDIR/owner-bin/"*
}

fill_owner_root() {
    local tool="$1" root="$2" entry
    rm -rf "$root"
    if [[ "$tool" == go ]]; then
        for entry in github.com/!burnt!sushi/toml@v1.6.0 golang.org/toolchain@v0.0.1-go1.25.0.darwin-arm64 \
            mvdan.cc/sh/v3@v3.12.0/cmd cache/download/sumdb cache/vcs/0f1e; do
            mkdir -p "$root/$entry"
            touch "$root/$entry/file.go"
        done
        touch "$root/cache/lock" "$root/.DS_Store"
    elif [[ "$tool" == bun ]]; then
        for entry in react@18.2.0@@@1 typescript@5.9.0-50d49428a66e9f35@@@1 pkg@1.0.0@@npm.example.com__0123456789abcdef@@@1 \
            @types/node@20.0.0@@@1 @GH@owner-repo-a80ee0d@@@1 @T@sha512-5c8e4c3f354d0298@@@1 @G@0123abcd \
            0123456789abcdef.git .bunx-501 links/@types+node@20.0.0-e89b95e2e5aba14f; do
            mkdir -p "$root/$entry"
            echo '{}' > "$root/$entry/package.json"
        done
        mkdir -p "$root/react" "$root/@types/node"
        ln -s "../react@18.2.0@@@1" "$root/react/18.2.0@@@1"
        ln -s "../node@20.0.0@@@1" "$root/@types/node/20.0.0@@@1"
        touch "$root/2b3241978071d702.npm" "$root/2b3241978071d702-0123456789abcdef.npm" "$root/.DS_Store"
    else
        mkdir -p "$root/node/published_at" "$root/jq/1.7.1" "$root/npm/aube/store" "$root/lockfiles" "$root/npm-cowsay/1.6.0"
        touch "$root/node/remote_versions-45f7.msgpack.z" "$root/node/published_at/9afd-673a." "$root/jq/1.7.1/incomplete" \
            "$root/jq/1.7.1/bin_paths-8602.msgpack.z" "$root/npm/aube/store/blob" "$root/lockfiles/147014606ecb5751" \
            "$root/latest-version.releases-v1" "$root/.auto_prune" "$root/.DS_Store"
    fi
}

@test "bun, mise and Go cleanup leave a configured cache folder that holds other files" {
    make_shared_owner_stubs
    local tool root="$HOME/shared-owner" entry
    for tool in bun mise go; do
        for entry in notes.txt photos@2024.10.05/b.jpg cache/notes.txt .hidden photos/a.jpg node/index.js python/script.py links/bookmarks.html me@work/plan.md cafe.git/HEAD lockfiles/mine.txt; do
            fill_owner_root "$tool" "$root"
            mkdir -p "$(dirname "$root/$entry")"
            echo keep > "$root/$entry"
            run_shared_owner_root "$tool" "$root"
            [ "$status" -eq 0 ] || { echo "$output"; return 1; }
            [ -f "$root/$entry" ] || { echo "DELETED:$tool:$entry"; return 1; }
            [[ "$output" == *"ROW:SKIPPED:cache folder holds other files"* ]] || { echo "$tool:$entry:$output"; return 1; }
            run_shared_owner_root "$tool" "$root" true
            [[ "$status" -eq 0 && "$output" != *"would clean"* ]] || { echo "PREVIEW:$tool:$entry:$output"; return 1; }
        done
    done

    # A default folder that is a link to another folder is asked too.
    for tool in bun mise; do
        entry="$HOME/.bun/install/cache"
        [[ "$tool" == bun ]] || entry="$HOME/Library/Caches/mise"
        fill_owner_root "$tool" "$root"
        echo keep > "$root/notes.txt"
        rm -rf "$entry"
        mkdir -p "$(dirname "$entry")"
        ln -s "$root" "$entry"
        run_shared_owner_root "$tool" "$root"
        rm "$entry"
        [[ "$status" -eq 0 && -f "$root/notes.txt" ]] || { echo "LINKED:$tool:$output"; return 1; }
    done

    # Off PATH, mise's folder is emptied by Mole itself, under the same rule.
    fill_owner_root mise "$root"
    echo keep > "$root/notes.txt"
    OWNER_PATH=/usr/bin:/bin:/usr/sbin:/sbin
    run_shared_owner_root mise "$root"
    [[ "$status" -eq 0 && "$output" != *"DIRECT:"* ]] || { echo "$output"; return 1; }
}

@test "bun, mise and Go cleanup still empty a configured folder of their own" {
    make_shared_owner_stubs
    local tool root="$HOME/own-owner"
    for tool in bun mise go; do
        fill_owner_root "$tool" "$root"
        run_shared_owner_root "$tool" "$root"
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [ -z "$(ls -A "$root")" ] || { echo "$tool:$output"; ls -A "$root"; return 1; }
    done

    # The default root is the tool's own whatever it holds.
    for root in "$HOME/.bun/install/cache" "$HOME/Library/Caches/mise"; do
        rm -rf "$root"
        mkdir -p "$root"
        touch "$root/unknown-entry"
    done
    run_shared_owner_root bun "$HOME/.bun/install/cache"
    [ ! -e "$HOME/.bun/install/cache/unknown-entry" ] || { echo "$output"; return 1; }
    run_shared_owner_root mise "$HOME/Library/Caches/mise"
    [ ! -e "$HOME/Library/Caches/mise/unknown-entry" ] || { echo "$output"; return 1; }
}

@test "bun owner cleanup runs bun pm inside a package.json folder of its own, wherever mo clean starts" {
    # bun 1.4 runs `bun pm` only inside a project: started from HOME, both the
    # cache lookup and `bun pm cache rm` exited 1 and the cache was never
    # cleaned. Both now run from one Mole-owned folder that holds only an empty
    # package.json, and nothing is written where mo clean started.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
safe_clean() { echo "SAFE_CLEAN:$2"; }
run_with_timeout() { shift; "$@"; }
bun_process_state() { return 1; }
TRACE="$HOME/bun-cwd.trace"
bun() {
    if [[ "$1" == pm && ! -f "$PWD/package.json" ]]; then
        echo "error: No package.json was found for directory \"$PWD\"" >&2
        return 1
    fi
    case "$*" in
        --version) echo "1.4.2" ;;
        'pm cache')
            echo "LOOKUP_IN=$PWD" >> "$TRACE"
            printf '%s\n' "$HOME/.bun/install/cache"
            ;;
        'pm cache rm')
            echo "RM_IN=$PWD" >> "$TRACE"
            echo "RM_FILES=$(ls -A "$PWD" | tr '\n' ' ')" >> "$TRACE"
            echo "RM_PACKAGE_JSON=$(cat "$PWD/package.json")" >> "$TRACE"
            ;;
    esac
}
mkdir -p "$HOME/.bun/install/cache/pkg@1.0.0" "$HOME/start"
cd "$HOME/start"
export DRY_RUN=false
: > "$TRACE"
clean_bun_cache > "$HOME/bun-clean.out" 2>&1 || echo "CLEAN_RC=$?"
lookup_dir=$(sed -n 's/^LOOKUP_IN=//p' "$TRACE")
rm_dir=$(sed -n 's/^RM_IN=//p' "$TRACE")
echo "LOOKUPS=$(grep -c '^LOOKUP_IN=' "$TRACE" || true) RMS=$(grep -c '^RM_IN=' "$TRACE" || true)"
if [[ -n "$lookup_dir" && "$lookup_dir" == "$rm_dir" ]]; then echo "SAME_DIR=yes"; else echo "SAME_DIR=no"; fi
if [[ "$rm_dir" == "$HOME/start"* ]]; then echo "IN_START=yes"; else echo "IN_START=no"; fi
grep '^RM_FILES=\|^RM_PACKAGE_JSON=' "$TRACE" || true
echo "START_LEFT=$(ls -A "$HOME/start" | tr '\n' ' ')"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"CLEAN_RC="* ]] || { echo "$output"; return 1; }
    printf '%s\n' "$output" | grep -Fxq "LOOKUPS=1 RMS=1" || { echo "$output"; return 1; }
    printf '%s\n' "$output" | grep -Fxq "SAME_DIR=yes" || { echo "$output"; return 1; }
    printf '%s\n' "$output" | grep -Fxq "IN_START=no" || { echo "$output"; return 1; }
    printf '%s\n' "$output" | grep -Fxq "RM_FILES=package.json " || { echo "$output"; return 1; }
    printf '%s\n' "$output" | grep -Fxq "RM_PACKAGE_JSON={}" || { echo "$output"; return 1; }
    printf '%s\n' "$output" | grep -Fxq "START_LEFT=" || { echo "$output"; return 1; }
}

@test "bun process probe also sees bunx" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mole_pgrep_any() { echo "PROBE:$*"; return 1; }
bun_process_state || true
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PROBE:-x bun -x bunx"* ]] || { echo "$output"; return 1; }
}

@test "uv and bun caches without a usable owner are cleared only when no owner process runs" {
    # An unresolvable uv or bun does not prove its cache is orphaned; a copy
    # outside Mole's PATH may still be using it.
    run env HOME="$BATS_TEST_TMPDIR/home" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" \
        MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/bin/clean.sh"
load_mole_whitelist "$HOME"
clean_pnpm_stores() { :; }
clean_corepack_cache() { :; }
bun() { return 1; }
DRY_RUN=false
export DRY_RUN
uv_process_state() { return "$OWNER_STATE"; }
bun_process_state() { return "$OWNER_STATE"; }
for OWNER_STATE in 0 1 2; do
    mkdir -p "$HOME/.cache/uv/wheels-v5" "$HOME/.bun/install/cache/pkg"
    printf 'w' > "$HOME/.cache/uv/wheels-v5/w.whl"
    printf 'b' > "$HOME/.bun/install/cache/pkg/b.tgz"
    out=$(clean_uv_cache 2>&1 && clean_dev_npm 2>&1) || { echo "RC:$OWNER_STATE:$?"; exit 1; }
    uv_left=kept bun_left=kept
    [[ -e "$HOME/.cache/uv/wheels-v5/w.whl" ]] || uv_left=removed
    [[ -e "$HOME/.bun/install/cache/pkg/b.tgz" ]] || bun_left=removed
    unknown=$(printf '%s\n' "$out" | grep -c 'stopped (process state unknown)' || true)
    echo "STATE=$OWNER_STATE UV=$uv_left BUN=$bun_left UNKNOWN=$unknown"
done
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"STATE=0 UV=kept BUN=kept UNKNOWN=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"STATE=1 UV=removed BUN=removed UNKNOWN=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"STATE=2 UV=kept BUN=kept UNKNOWN=2"* ]] || { echo "$output"; return 1; }
}

@test "interrupted Corepack, uv and Bun version probes stop before direct cache cleanup" {
    # When the timeout backend hands the terminal to the probe, only its
    # exit status tells Mole that the user pressed Ctrl-C.
    run env HOME="$BATS_TEST_TMPDIR" PATH="$BATS_TEST_TMPDIR/bin:$PATH" \
        COREPACK_HOME="" MOLE_CURRENT_COMMAND=clean MOLE_DRY_RUN=0 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
mkdir -p "$HOME/bin"
for tool in corepack uv bun; do
    case "$tool" in
        corepack) fixture_cache="$HOME/.cache/node/corepack/v1" ;;
        uv) fixture_cache="$HOME/.cache/uv/wheels-v5" ;;
        bun) fixture_cache="$HOME/.bun/install/cache/pkg" ;;
    esac
    cat > "$HOME/bin/$tool" <<'PROBE'
#!/bin/bash
echo "$*" > "$HOME/probe"
exit "$PROBE_RC"
PROBE
    chmod +x "$HOME/bin/$tool"
    mkdir -p "$fixture_cache"
    echo cached > "$fixture_cache/item"
    # An errno-derived failure still exercises the idle-owner fallback.
    for code in 130 143 243; do
        : > "$HOME/probe"
        MOLE_CLEAN_CANCEL_STATUS=0
        rc=0
        PROBE_RC="$code" _run_developer_cleanup_step "clean_${tool}_cache" || rc=$?
        [[ "$(cat "$HOME/probe")" == --version ]] || exit 1
        echo "$tool $code rc=$rc cancel=$MOLE_CLEAN_CANCEL_STATUS"
        if [[ "$code" == 243 ]]; then
            [[ $rc -eq 0 && $MOLE_CLEAN_CANCEL_STATUS -eq 0 && ! -e "$fixture_cache/item" ]] || exit 1
        else
            [[ $rc -eq $code && $MOLE_CLEAN_CANCEL_STATUS -eq $code && -f "$fixture_cache/item" ]] || exit 1
        fi
    done
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "clean_dev_npm never removes the bun cache directly after its owner command stops" {
    # Ctrl-C while `bun pm cache rm` holds the terminal reaches only the child.
    # A signal stops cleanup; a plain failure, a timeout or an errno-derived
    # status above 127 skips bun without removing its cache directly.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_CURRENT_COMMAND=clean \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_pnpm_stores() { :; }
clean_corepack_cache() { :; }
bun_process_state() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2"; }
note_activity() { :; }
debug_log() { :; }
run_with_timeout() { shift; "$@"; }
npm() { return 0; }
bun() {
    if [[ "$1" == "--version" ]]; then
        echo "1.2.0"
        return 0
    fi
    if [[ "$1" == "pm" && "$2" == "cache" && "${3:-}" == "rm" ]]; then
        return "$BUN_RM_RC"
    fi
    if [[ "$1" == "pm" && "$2" == "cache" ]]; then
        echo "$HOME/custom-bun-cache"
        return 0
    fi
    return 0
}
mkdir -p "$HOME/custom-bun-cache"
for BUN_RM_RC in 130 143 1 124 243; do
    MOLE_CLEAN_CANCEL_STATUS=0
    MOLE_CLEAN_CANCEL_SOURCE=""
    rc=0
    clean_dev_npm > "$HOME/bun-case.out" || rc=$?
    fallback=$(grep -c '^SAFE_CLEAN:Bun cache$' "$HOME/bun-case.out" || true)
    printf 'BUN=%s RC=%s CANCEL=%s SOURCE=%s FALLBACK=%s\n' \
        "$BUN_RM_RC" "$rc" "$MOLE_CLEAN_CANCEL_STATUS" "$MOLE_CLEAN_CANCEL_SOURCE" "$fallback"
done
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"BUN=130 RC=130 CANCEL=130 SOURCE=bun cache FALLBACK=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"BUN=143 RC=143 CANCEL=143 SOURCE=bun cache FALLBACK=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"BUN=1 RC=0 CANCEL=0 SOURCE= FALLBACK=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"BUN=124 RC=0 CANCEL=0 SOURCE= FALLBACK=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"BUN=243 RC=0 CANCEL=0 SOURCE= FALLBACK=0"* ]] || { echo "$output"; return 1; }
    rm -f "$HOME/bun-case.out" # SAFE: test scratch file under the temporary HOME
}

# A docker double on PATH: run_with_timeout execs a binary, so a shell
# function would never be reached. Every call is logged to $HOME/docker.calls.
_docker_prune_fake() {
    # shellcheck disable=SC2016  # Body is written to the fake script verbatim.
    mole_test_fake_command docker '
printf "%s\n" "$*" >> "$HOME/docker.calls"
case "$1 $2" in
    "context show")
        [[ "${DOCKER_TEST_CONTEXT:-}" != FAIL ]] || exit 1
        printf "%s\n" "${DOCKER_TEST_CONTEXT:-desktop-linux}"
        ;;
    "context inspect")
        [[ "${DOCKER_TEST_HOST:-}" != FAIL ]] || exit 1
        printf "%s\n" "${DOCKER_TEST_HOST:-unix:///Users/me/.docker/run/docker.sock}"
        ;;
    "info --format") exit "${DOCKER_TEST_INFO_RC:-0}" ;;
    "builder prune")
        printf "BUILDX_BUILDER=%s\n" "${BUILDX_BUILDER:-unset}" >> "$HOME/docker.calls"
        [[ -z "${DOCKER_TEST_BUILDER_RC:-}" ]] || exit "$DOCKER_TEST_BUILDER_RC"
        printf "ID\tRECLAIMABLE\tSIZE\tLAST ACCESSED\nabc123\ttrue\t852.6MB\t2 weeks ago\nTotal:\t852.6MB\n"
        ;;
    "image prune")
        printf "Deleted Images:\ndeleted: sha256:abc\n\nTotal reclaimed space: 12MB\n"
        ;;
esac
exit 0'
}

_run_clean_dev_docker() {
    local test_home="$1"
    shift
    rm -rf "$test_home"
    mkdir -p "$test_home"
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 "$@" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "BUILDX:$2"; }
note_activity() { :; }
log_operation() { echo "OPLOG:$2|$3|$4"; }
log_warning_to_file() { echo "WARN:$*"; }
total_size_cleaned=0
rc=0
clean_dev_docker || rc=$?
printf 'RC=%s CANCEL=%s FREED_KB=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS" "$total_size_cleaned"
EOF
}

@test "clean_dev_docker prunes only old build cache and dangling images on a local engine" {
    _docker_prune_fake
    local test_home="$HOME/docker-prune-local"
    _run_clean_dev_docker "$test_home"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Docker build cache and dangling images · "*"864.6MB"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"OPLOG:REMOVED|docker builder prune|owner command: 852.6MB"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"OPLOG:REMOVED|docker image prune|owner command: 12.0MB"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"BUILDX:Docker BuildX cache"*"RC=0 CANCEL=0 FREED_KB=844336"* ]] || { echo "$output"; return 1; }
    local calls
    calls=$(cat "$test_home/docker.calls")
    [[ "$calls" == *"builder prune -f --filter until=168h"$'\n'"BUILDX_BUILDER=desktop-linux"* ]] || { echo "$calls"; return 1; }
    [[ "$calls" == *"image prune -f"* ]] || { echo "$calls"; return 1; }
    # Never containers, volumes, networks, tagged images or a system prune.
    [[ "$calls" != *"-a"* && "$calls" != *"--all"* && "$calls" != *"system prune"* ]] || { echo "$calls"; return 1; }
    [[ "$calls" != *"container"* && "$calls" != *"volume"* && "$calls" != *"network"* ]] || { echo "$calls"; return 1; }
}

@test "clean_dev_docker pins the build cache prune to the local context builder" {
    # `docker builder` is buildx, which prunes the selected builder: a cloud
    # builder chosen through BUILDX_BUILDER must not be the one pruned.
    _docker_prune_fake
    _run_clean_dev_docker "$HOME/docker-prune-builder" BUILDX_BUILDER=cloud-org-builder
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local calls
    calls=$(cat "$HOME/docker-prune-builder/docker.calls")
    [[ "$calls" == *"BUILDX_BUILDER=desktop-linux"* && "$calls" != *"cloud-org-builder"* ]] || { echo "$calls"; return 1; }

    # Without a context name there is no builder to pin: the build cache stays
    # and the dangling image prune still runs.
    _run_clean_dev_docker "$HOME/docker-prune-noctx" DOCKER_TEST_CONTEXT=FAIL
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    calls=$(cat "$HOME/docker-prune-noctx/docker.calls")
    [[ "$calls" != *"builder prune"* && "$calls" == *"image prune -f"* ]] || { echo "$calls"; return 1; }
    [[ "$output" == *"OPLOG:REMOVED|docker image prune|owner command: 12.0MB"* ]] || { echo "$output"; return 1; }
}

@test "clean_dev_docker never prunes a remote, unknown or stopped Docker engine (#1922)" {
    _docker_prune_fake
    local host
    for host in "tcp://10.0.0.5:2376" "ssh://builder@remote" "FAIL"; do
        _run_clean_dev_docker "$HOME/docker-prune-remote" DOCKER_TEST_HOST="$host"
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"RC=0 CANCEL=0 FREED_KB=0"* ]] || { echo "$host: $output"; return 1; }
        [[ "$(cat "$HOME/docker-prune-remote/docker.calls")" == "context inspect --format {{.Endpoints.docker.Host}}" ]] || {
            echo "$host"
            cat "$HOME/docker-prune-remote/docker.calls"
            return 1
        }
    done

    # A local engine that does not answer is never started or pruned.
    _run_clean_dev_docker "$HOME/docker-prune-stopped" DOCKER_TEST_INFO_RC=1
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"Docker build cache"* && "$output" != *"OPLOG:"* ]] || { echo "$output"; return 1; }
    [[ "$(cat "$HOME/docker-prune-stopped/docker.calls")" != *"prune"* ]] || { cat "$HOME/docker-prune-stopped/docker.calls"; return 1; }
}

@test "clean_dev_docker dry run and whitelist run no prune" {
    _docker_prune_fake
    _run_clean_dev_docker "$HOME/docker-prune-dry" DRY_RUN=true
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Docker build cache and dangling images · would prune, build cache unused for 7 days"* ]] || { echo "$output"; return 1; }
    [[ "$(cat "$HOME/docker-prune-dry/docker.calls")" != *"prune"* ]] || { cat "$HOME/docker-prune-dry/docker.calls"; return 1; }

    # The preview names only the prunes the real run would make.
    _run_clean_dev_docker "$HOME/docker-prune-dry-noctx" DRY_RUN=true DOCKER_TEST_CONTEXT=FAIL
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Docker build cache and dangling images · would prune dangling images"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"build cache unused"* ]] || { echo "$output"; return 1; }

    local test_home="$HOME/docker-prune-whitelist"
    rm -rf "$test_home"
    mkdir -p "$test_home"
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
WHITELIST_PATTERNS=("$HOME/Library/Containers/com.docker.docker/Data")
safe_clean() { :; }
note_activity() { :; }
log_operation() { echo "OPLOG:$2|$3|$4"; }
clean_dev_docker
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Docker build cache and dangling images · skipped (whitelist)"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"OPLOG:SKIPPED|$test_home/Library/Containers/com.docker.docker/Data|whitelist"* ]] || { echo "$output"; return 1; }
    [[ "$(cat "$test_home/docker.calls")" != *"prune"* ]] || { cat "$test_home/docker.calls"; return 1; }
}

@test "clean_dev_docker skips a timed-out prune and stops on a signal" {
    _docker_prune_fake
    _run_clean_dev_docker "$HOME/docker-prune-timeout" DOCKER_TEST_BUILDER_RC=124
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"WARN:Docker build cache and dangling images: docker builder prune timed out and was skipped"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Docker build cache and dangling images · "*"12.0MB"*"RC=0 CANCEL=0"* ]] || { echo "$output"; return 1; }

    _run_clean_dev_docker "$HOME/docker-prune-signal" DOCKER_TEST_BUILDER_RC=130
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=130 CANCEL=130"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"BUILDX:"* && "$output" != *"OPLOG:"* ]] || { echo "$output"; return 1; }
    [[ "$(cat "$HOME/docker-prune-signal/docker.calls")" != *"image prune"* ]] || { cat "$HOME/docker-prune-signal/docker.calls"; return 1; }
}

@test "clean_dev_docker keeps BuildX cache cleanup" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
clean_tool_cache() { echo "$1|$*"; }
safe_clean() { echo "$2|$1"; }
note_activity() { :; }
debug_log() { :; }
docker() { return 0; }
export -f docker
clean_dev_docker
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Docker BuildX cache|$HOME/.docker/buildx/cache/*"* ]]
}

@test "clean_dev_docker reports OrbStack data without deleting disk images" {
    local orb_data="$HOME/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data"
    mkdir -p "$orb_data"
    touch "$orb_data/data.img.raw" "$orb_data/swap.img"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { printf '%s|%s\n' "$2" "$1"; }
note_activity() { :; }
debug_log() { :; }
get_path_size_kb() { echo "4096"; }
bytes_to_human() { echo "4M"; }
clean_dev_docker
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"OrbStack container data · 4M"* ]] || return 1
    [[ "$output" == *"Docker BuildX cache|$HOME/.docker/buildx/cache/*"* ]] || return 1
    [[ "$output" != *"data.img.raw"* ]] || return 1
    [[ "$output" != *"swap.img"* ]]
}

@test "clean_dev_docker drops the OrbStack row and keeps BuildX cleanup when sizing times out" {
    # The OrbStack row is advisory and never deletes, so a size timeout drops
    # the row and later cleanup continues. A signal still stops the run.
    local orb_data="$HOME/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data"
    mkdir -p "$orb_data"
    touch "$orb_data/data.img.raw"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "BUILDX:$2|$1"; }
note_activity() { :; }
debug_log() { :; }
get_path_size_kb() { return 124; }
rc=0
clean_dev_docker || rc=$?
printf 'TIMEOUT RC=%s CANCEL=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS"
get_path_size_kb() { return 130; }
rc=0
clean_dev_docker || rc=$?
printf 'SIGNAL RC=%s CANCEL=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"OrbStack container data"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"BUILDX:Docker BuildX cache"*"TIMEOUT RC=0 CANCEL=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SIGNAL RC=130 CANCEL=130"* ]] || { echo "$output"; return 1; }
    [[ "$(printf '%s\n' "$output" | grep -c 'BUILDX:')" -eq 1 ]]
}

@test "codex_desktop_process_state recognizes current and legacy app aliases (#1305)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

matched_query=""
# One probe can carry several names of one selector, joined with |.
pgrep() {
    printf x >> "$HOME/codex-probes"
    [[ "$1" == "${matched_query%% *}" && "|$2|" == *"|${matched_query#* }|"* ]]
}

for matched_query in "-x Codex" "-f /Codex.app/" "-x ChatGPT" "-f /ChatGPT.app/"; do
    codex_desktop_process_state || exit 1
done

matched_query="-x unrelated"
state=0
: > "$HOME/codex-probes"
codex_desktop_process_state || state=$?
[[ "$state" -eq 1 ]] || exit 1
[[ "$(cat "$HOME/codex-probes")" == "xx" ]] || exit 1
printf 'CODEX_DESKTOP_ALIASES_OK\n'
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"CODEX_DESKTOP_ALIASES_OK"* ]] || return 1
}

@test "standalone Xcode guarded cleanup rechecks before safe_clean fallback" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
unset -f safe_clean_guarded 2> /dev/null || true
deny_xcode_delete() { return 1; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN"; }
note_activity() { :; }

rc=0
_xcode_safe_clean_guarded deny_xcode_delete "Xcode cache" "$HOME/cache" "Xcode cache" || rc=$?
[[ $rc -ne 0 ]] || exit 1
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]] || return 1
}

@test "ChatGPT running keeps Codex runtime and update staging cleanup dormant (#1305)" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    local case_home="$HOME/chatgpt-running-case"
    local runtime_root="$case_home/.cache/codex-runtimes"
    local staging_root="$case_home/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
    rm -rf "$case_home"
    mkdir -p "$runtime_root/incomplete-install" "$staging_root/stale"
    touch -t 202001010000 "$staging_root/stale"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { [[ "$1" == "-x" && "|$2|" == *"|ChatGPT|"* ]]; }
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
get_path_size_kb() { echo "1024"; }
bytes_to_human() { echo "1M"; }
note_activity() { :; }

clean_codex_runtimes
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"Codex runtimes · skipped"* ]] || return 1
    [[ "$output" != *"Codex Desktop update staging · skipped"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:"* ]] || return 1
}

@test "clean_codex_runtimes reports active runtime for manual review" {
    mkdir -p "$HOME/.cache/codex-runtimes/codex-primary-runtime/dependencies/node/bin"
    touch "$HOME/.cache/codex-runtimes/codex-primary-runtime/runtime.json"
    touch "$HOME/.cache/codex-runtimes/codex-primary-runtime/dependencies/node/bin/node"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
get_path_size_kb() { echo "1024"; }
bytes_to_human() { echo "1M"; }
note_activity() { :; }
clean_codex_runtimes
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Codex runtimes · manual review (1M)"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:Codex CLI runtimes|$HOME/.cache/codex-runtimes/codex-primary-runtime"* ]]
}

@test "clean_codex_runtimes keeps the review row and the run when sizing times out" {
    # The review row is advisory and never deletes, so a slow size probe drops
    # only the size. A signal still stops the run.
    local iso="$HOME/iso-runtime-size-timeout"
    mkdir -p "$iso/.cache/codex-runtimes/codex-primary-runtime/dependencies/node"
    touch "$iso/.cache/codex-runtimes/codex-primary-runtime/runtime.json"

    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
note_activity() { :; }
_mole_record_clean_cancellation() { echo "CANCELLED:$1"; }
get_path_size_kb() { return 124; }
rc=0
clean_codex_runtimes || rc=$?
echo "TIMEOUT_RC=$rc"
get_path_size_kb() { return 130; }
rc=0
clean_codex_runtimes || rc=$?
echo "SIGNAL_RC=$rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Codex runtimes · manual review"$'\n'"TIMEOUT_RC=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"CANCELLED:124"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CANCELLED:130"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SIGNAL_RC=130"* ]]
}

@test "clean_codex_runtimes sizes manual review by what survives the run" {
    local iso="$HOME/iso-runtime-survivors"
    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME/.cache/codex-runtimes/codex-primary-runtime/dependencies/node"
touch "$HOME/.cache/codex-runtimes/codex-primary-runtime/runtime.json"
mkdir -p "$HOME/.cache/codex-runtimes/incomplete-old"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; rmdir "$1"; }
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
get_path_size_kb() {
    case "$1" in
        */codex-primary-runtime) echo 1024 ;;
        */incomplete-old) echo 4096 ;;
        */codex-runtimes)
            if [[ -d "$1/incomplete-old" ]]; then echo 5120; else echo 1024; fi ;;
        *) return 1 ;;
    esac
}
bytes_to_human() { echo "$(($1 / 1024))KB"; }
note_activity() { :; }
clean_codex_runtimes
[[ ! -d "$HOME/.cache/codex-runtimes/incomplete-old" ]]
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"SAFE_CLEAN:"*"incomplete-old"* ]] || return 1
    [[ "$output" == *"Codex runtimes · manual review (1024KB)"* ]] || return 1
    [[ "$output" != *"5120KB"* ]] || return 1
}

@test "clean_codex_runtimes includes stale directories kept by the cleanup sink" {
    local iso="$HOME/iso-runtime-refused"
    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME/.cache/codex-runtimes/active/dependencies/node"
touch "$HOME/.cache/codex-runtimes/active/runtime.json"
mkdir -p "$HOME/.cache/codex-runtimes/incomplete-old"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
# The real safe_clean contract returns zero when a target is kept after a
# permission failure or an eligibility filter. A success code is not removal.
safe_clean() { echo "KEPT:$1"; }
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
get_path_size_kb() {
    case "$1" in
        */active) echo 1024 ;;
        */incomplete-old) echo 4096 ;;
        */codex-runtimes) echo 5120 ;;
        *) return 1 ;;
    esac
}
bytes_to_human() { echo "$(($1 / 1024))KB"; }
note_activity() { :; }
clean_codex_runtimes
[[ -d "$HOME/.cache/codex-runtimes/incomplete-old" ]]
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"KEPT:"*"incomplete-old"* ]] || return 1
    [[ "$output" == *"Codex runtimes · manual review (5120KB)"* ]] || return 1
}

@test "clean_codex_runtimes dry-run does not predict retained bytes" {
    local iso="$HOME/iso-runtime-preview"
    run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME/.cache/codex-runtimes/active/dependencies/node"
touch "$HOME/.cache/codex-runtimes/active/runtime.json"
mkdir -p "$HOME/.cache/codex-runtimes/incomplete-old"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "PREVIEW:$1"; }
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
get_path_size_kb() { echo 1024; }
bytes_to_human() { echo "1MB"; }
note_activity() { :; }
clean_codex_runtimes
[[ -d "$HOME/.cache/codex-runtimes/incomplete-old" ]]
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"PREVIEW:"*"incomplete-old"* ]] || return 1
    [[ "$output" == *"Codex runtimes · manual review"* ]] || return 1
    [[ "$output" != *"manual review ("* ]] || return 1
}

@test "clean_codex_runtimes stops before survivor sizing when cleanup is cancelled" {
    local iso="$HOME/iso-runtime-cancel"
    local cancel_rc
    for cancel_rc in 124 130; do
        run env HOME="$iso" PROJECT_ROOT="$PROJECT_ROOT" CANCEL_RC="$cancel_rc" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME/.cache/codex-runtimes/incomplete-first" "$HOME/.cache/codex-runtimes/incomplete-second"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
get_path_size_kb() { echo UNEXPECTED_SIZE; }
guard_calls=0
_codex_runtime_safe_clean_guarded() {
    guard_calls=$((guard_calls + 1))
    echo "GUARD:$guard_calls"
    return "$CANCEL_RC"
}
clean_codex_runtimes
EOF

        [ "$status" -eq "$cancel_rc" ] || return 1
        [[ "$output" == *"GUARD:1"* ]] || return 1
        [[ "$output" != *"GUARD:2"* ]] || return 1
        [[ "$output" != *"UNEXPECTED_SIZE"* ]] || return 1
        [[ "$output" != *"manual review"* ]] || return 1
    done
}

@test "clean_codex_runtimes cleans only stale incomplete runtime dirs" {
    mkdir -p "$HOME/.cache/codex-runtimes/codex-primary-runtime/dependencies/python/bin"
    mkdir -p "$HOME/.cache/codex-runtimes/incomplete-old"
    touch "$HOME/.cache/codex-runtimes/codex-primary-runtime/runtime.json"
    touch "$HOME/.cache/codex-runtimes/codex-primary-runtime/dependencies/python/bin/python"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
get_path_size_kb() { echo "1024"; }
bytes_to_human() { echo "1M"; }
note_activity() { :; }
clean_codex_runtimes
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"SAFE_CLEAN:Codex CLI runtimes|$HOME/.cache/codex-runtimes/incomplete-old"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:Codex CLI runtimes|$HOME/.cache/codex-runtimes/codex-primary-runtime"* ]]
}

@test "clean_codex_runtimes skips all runtimes while Codex is running" {
    mkdir -p "$HOME/.cache/codex-runtimes/codex-primary-runtime/dependencies/node/bin"
    mkdir -p "$HOME/.cache/codex-runtimes/incomplete-old"
    touch "$HOME/.cache/codex-runtimes/codex-primary-runtime/runtime.json"
    touch "$HOME/.cache/codex-runtimes/codex-primary-runtime/dependencies/node/bin/node"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 0; }
is_path_whitelisted() { return 1; }
get_path_size_kb() { echo "1024"; }
bytes_to_human() { echo "1M"; }
note_activity() { :; }
clean_codex_runtimes
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"Codex runtimes · skipped"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:"* ]]
}

@test "clean_codex_runtimes skips incomplete runtimes while lowercase Codex CLI is running" {
    mkdir -p "$HOME/.cache/codex-runtimes/incomplete-old"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { [[ "$*" == "-x codex" ]]; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN:$2|$1"; }
defer_cleanup_family() { echo "DEFER:$1"; }
note_activity() { :; }
clean_codex_runtimes
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"DEFER:Codex"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]]
}

@test "clean_codex_runtimes does not defer compiled-model-only stale runtimes" {
    local case_home="$HOME/codex-compiled-only"
    local runtime_dir="$case_home/.cache/codex-runtimes/incomplete-old"
    mkdir -p "$runtime_dir/com.apple.e5rt.e5bundlecache"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$1"; }
clean_codex_runtimes
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]]
}

@test "clean_codex_runtimes respects whitelist" {
    mkdir -p "$HOME/.cache/codex-runtimes/incomplete-old"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
is_path_whitelisted() { [[ "$1" == "$HOME/.cache/codex-runtimes"* || "$1" == "$HOME/.cache/codex-runtimes/incomplete-old" ]]; }
get_path_size_kb() { echo "1024"; }
bytes_to_human() { echo "1M"; }
note_activity() { :; }
clean_codex_runtimes
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Codex runtimes · skipped (whitelist)"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:"* ]]
}

@test "clean_codex_runtimes respects child runtime whitelist" {
    mkdir -p "$HOME/.cache/codex-runtimes/incomplete-old"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
is_path_whitelisted() { [[ "$1" == "$HOME/.cache/codex-runtimes/incomplete-old" ]]; }
get_path_size_kb() { echo "1024"; }
bytes_to_human() { echo "1M"; }
note_activity() { :; }
clean_codex_runtimes
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Codex runtimes · manual review"* ]] || return 1
    [[ "$output" == *"Codex runtimes · skipped (whitelist)"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:"* ]]
}

@test "empty Codex cache leaves and fresh staging do not register active cleanup" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    local case_home="$HOME/codex-empty-active"
    local cache_root="$case_home/Library/Caches/Codex/Default/Cache"
    local staging_root="$case_home/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
    mkdir -p "$cache_root" "$staging_root/fresh"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN:$2|$1"; }
is_path_whitelisted() { return 1; }
note_activity() { :; }
clean_codex_desktop_caches
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]]
}

@test "clean_codex_desktop_staging selects only stale first-level installation directories" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
    rm -rf "$staging_root"
    mkdir -p "$staging_root/stale/Codex.app" "$staging_root/fresh/Codex.app"
    touch -t 202001010000 "$staging_root/stale"
    # A newly staged app may preserve an old bundle timestamp. The fresh outer
    # Sparkle directory, not its nested app, is the retention boundary.
    touch -t 202001010000 "$staging_root/fresh/Codex.app"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { return 1; }
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"SAFE_CLEAN:Codex Desktop stale update staging|$staging_root/stale"* ]] || return 1
    [[ "$output" != *"$staging_root/fresh"* ]] || return 1
    [[ "$output" != *"$HOME/.codex"* ]] || return 1
    [[ "$output" != *"$HOME/Library/Application Support/Codex"* ]] || return 1
    [[ "$output" != *"$HOME/Library/Logs/com.openai.codex"* ]] || return 1
}

@test "clean_codex_desktop_staging rejects a symlinked staging ancestor" {
    local case_home="$HOME/codex-staging-ancestor-link"
    local sparkle_parent="$case_home/Library/Caches/com.openai.codex"
    local outside="$case_home/Documents/StagingVictim"
    local outside_entry="$outside/Installation/stale"
    mkdir -p "$sparkle_parent" "$outside_entry"
    touch "$outside_entry/OUTSIDE_SENTINEL"
    touch -t 202001010000 "$outside_entry"
    ln -s "$outside" "$sparkle_parent/org.sparkle-project.Sparkle"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
codex_sparkle_staging_has_open_files() { return 1; }
safe_remove() { echo "UNEXPECTED_DELETE:$1"; return 0; }
clean_codex_desktop_staging
[[ -f "$HOME/Documents/StagingVictim/Installation/stale/OUTSIDE_SENTINEL" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DELETE"* ]]
}

@test "clean_codex_desktop_staging rechecks physical containment after sizing" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    local case_home="$HOME/codex-staging-containment-race"
    local sparkle_parent="$case_home/Library/Caches/com.openai.codex"
    local sparkle_root="$sparkle_parent/org.sparkle-project.Sparkle"
    local staging_entry="$sparkle_root/Installation/stale"
    local outside="$case_home/Documents/StagingVictim"
    mkdir -p "$staging_entry" "$outside/Installation/stale"
    touch "$staging_entry/owned" "$outside/Installation/stale/OUTSIDE_SENTINEL"
    touch -t 202001010000 "$staging_entry" "$outside/Installation/stale"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
codex_sparkle_staging_has_open_files() { return 1; }
get_cleanup_path_size_kb() {
    if [[ ! -e "$HOME/switched-staging-root" ]]; then
        : > "$HOME/switched-staging-root"
        mv "$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle" "$HOME/original-sparkle"
        ln -s "$HOME/Documents/StagingVictim" "$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle"
    fi
    echo 1
}
safe_remove() { echo "UNEXPECTED_DELETE:$1"; return 0; }
clean_codex_desktop_staging
[[ -f "$HOME/Documents/StagingVictim/Installation/stale/OUTSIDE_SENTINEL" ]]
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DELETE"* ]]
}

@test "clean_codex_desktop_staging does not defer compiled-model-only candidates" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    local case_home="$HOME/codex-staging-compiled-only"
    local stale="$case_home/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation/stale"
    mkdir -p "$stale/com.apple.e5rt.e5bundlecache"
    touch -t 202001010000 "$stale"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
codex_desktop_process_state() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$1"; }
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]]
}

@test "clean_codex_desktop_staging skips while Codex or Sparkle updater is running" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
    rm -rf "$staging_root"
    mkdir -p "$staging_root/stale"
    touch -t 202001010000 "$staging_root/stale"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { [[ "$1" == "-x" && "|$2|" == *"|Codex|"* ]]; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"skipped (Codex running)"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:"* ]] || return 1

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { [[ "$1" == "-f" && "$2" == *"sparkle-project"* ]]; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"skipped (updater running)"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:"* ]] || return 1
}

@test "clean_codex_desktop_staging skips open files and honors whitelist" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
    rm -rf "$staging_root"
    mkdir -p "$staging_root/stale"
    touch -t 202001010000 "$staging_root/stale"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { return 1; }
lsof() { printf 'n%s\n' "$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation/stale/Codex.app"; }
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"skipped (files in use)"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:"* ]] || return 1

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { return 1; }
lsof() { return 1; }
run_with_timeout() { return 124; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
clean_codex_desktop_staging
printf 'CANCEL=%s\n' "$MOLE_CLEAN_CANCEL_STATUS"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped (open-file check unavailable)"* ]] || return 1
    [[ "$output" == *"CANCEL=0"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:"* ]] || return 1

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
is_path_whitelisted() { [[ "$1" == "$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation" ]]; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"would skip (whitelist)"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:"* ]] || return 1
}

@test "clean_codex_desktop_staging fails closed when lsof is unavailable" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
    rm -rf "$staging_root"
    mkdir -p "$staging_root/stale"
    touch -t 202001010000 "$staging_root/stale"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

probe_rc=0
PATH=/nonexistent codex_sparkle_staging_has_open_files "$HOME/missing" || probe_rc=$?
[[ $probe_rc -eq 2 ]] || { echo "WRONG_LSOF_RC:$probe_rc"; exit 1; }

pgrep() { return 1; }
is_path_whitelisted() { return 1; }
codex_sparkle_staging_has_open_files() { return 2; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"open-file check unavailable"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]]
}

@test "the debug flag never changes the codex staging open-file verdict" {
    # The stderr file is evidence: lsof exit 1 counts as "idle" only when it
    # is empty. run_with_timeout traces into that stream under MO_DEBUG=1, so
    # without MO_DEBUG=0 on the capture every idle staging root read as
    # "could not tell" under --debug. The stub reproduces the trace on purpose.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
mkdir -p "$HOME/codex-staging-idle"
lsof() { return 1; }
run_with_timeout() {
    local duration="$1"
    shift
    if [[ "${MO_DEBUG:-0}" == "1" ]]; then
        echo "[TIMEOUT] Running with ${duration}s timeout: $*" >&2
    fi
    "$@"
}
export MO_DEBUG=0
quiet=0
codex_sparkle_staging_has_open_files "$HOME/codex-staging-idle" || quiet=$?
export MO_DEBUG=1
loud=0
codex_sparkle_staging_has_open_files "$HOME/codex-staging-idle" || loud=$?
printf 'QUIET=%s LOUD=%s\n' "$quiet" "$loud"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"QUIET=1 LOUD=1"* ]] || { echo "$output"; return 1; }
}

@test "codex staging treats lsof exit one with stderr as unknown" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 1; }
run_with_timeout() {
    echo "lsof: cannot stat test path" >&2
    return 1
}
probe_rc=0
codex_sparkle_staging_has_open_files "$HOME/missing" || probe_rc=$?
[[ $probe_rc -eq 2 ]] || { echo "WRONG_LSOF_RC:$probe_rc"; exit 1; }
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "codex staging refuses an incomplete root-process lsof view (#1471)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
trace_file=$(mktemp)
lsof() {
    case " $* " in
        *" -p 1 "*) printf 'visibility\n' >> "$trace_file"; return 1 ;;
        *) printf 'target\n' >> "$trace_file"; return 1 ;;
    esac
}
run_with_timeout() { shift; "$@"; }
probe_rc=0
codex_sparkle_staging_has_open_files "$HOME/missing" || probe_rc=$?
printf 'RC=%s TRACE=%s\n' "$probe_rc" "$(tr '\n' ',' < "$trace_file")"
command rm -f "$trace_file"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=2 TRACE=visibility,"* ]]
}

@test "clean_codex_desktop_staging rechecks Codex at the deletion boundary" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
    rm -rf "$staging_root" "$HOME/codex-staging-probes"
    mkdir -p "$staging_root/stale"
    touch -t 202001010000 "$staging_root/stale"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
codex_desktop_process_state() {
    printf 'probe\n' >> "$HOME/codex-staging-probes"
    [[ $(wc -l < "$HOME/codex-staging-probes" | tr -d ' ') -ge 2 ]]
}
codex_sparkle_updater_running() { return 1; }
codex_sparkle_staging_has_open_files() { return 1; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN:$2|$1"; }
defer_cleanup_family() { echo "DEFER:$1"; }
note_activity() { :; }
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"DEFER:Codex"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]] || return 1
    [ -d "$staging_root/stale" ]
}

@test "clean_codex_desktop_staging revalidates candidate age before deletion" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
    rm -rf "$staging_root" "$HOME/codex-staging-age-probes"
    mkdir -p "$staging_root/stale"
    touch -t 202001010000 "$staging_root/stale"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
codex_desktop_process_state() {
    if [[ ! -e "$HOME/codex-staging-age-probes" ]]; then
        : > "$HOME/codex-staging-age-probes"
        touch "$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation/stale"
    fi
    return 1
}
codex_sparkle_updater_running() { return 1; }
codex_sparkle_staging_has_open_files() { return 1; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]] || return 1
    [ -d "$staging_root/stale" ]
}

@test "clean_codex_desktop_staging routes dry-run candidates through safe_clean" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
    rm -rf "$staging_root"
    mkdir -p "$staging_root/stale"
    touch -t 202001010000 "$staging_root/stale"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { return 1; }
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$DRY_RUN|$2|$1"; }
note_activity() { :; }
clean_codex_desktop_staging
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"SAFE_CLEAN:true|Codex Desktop stale update staging|$staging_root/stale"* ]] || return 1
}

@test "clean_dev_mise respects MISE_CACHE_DIR and only targets cache" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" MISE_CACHE_DIR="/tmp/mise-cache" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 1; }
safe_clean() { echo "$2|$1"; }
clean_tool_cache() { :; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
clean_dev_mise
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"mise cache|/tmp/mise-cache/*"* ]] || return 1
    [[ "$output" != *".local/share/mise"* ]]
}

@test "clean_dev_other_langs cleans configured composer cache paths" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" COMPOSER_HOME="$HOME/.config/composer-home" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "$2|$1"; }
clean_dev_other_langs
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PHP Composer cache (legacy)|"* ]] || return 1
    [[ "$output" == *"PHP Composer cache|"* ]]
}

@test "PyInstaller cleanup keeps non-bincache state" {
    local cache_root="$HOME/Library/Application Support/pyinstaller"
    mkdir -p "$cache_root/bincache00py311" "$cache_root/hooks"
    printf 'state\n' > "$cache_root/config.json"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pyinstaller_build_process_state() { return 1; }
safe_clean() {
    local description="${!#}"
    while [[ $# -gt 1 ]]; do
        printf 'CLEAN=%s|%s\n' "$description" "$1"
        shift
    done
}
clean_pyinstaller_bincache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"CLEAN=PyInstaller binary cache|$cache_root/bincache00py311"* ]] || return 1
    [[ "$output" != *"$cache_root/hooks"* ]] || return 1
    [[ "$output" != *"$cache_root/config.json"* ]]
}

@test "PyInstaller cleanup reaches the guarded deletion sink" {
    local cache_root="$HOME/Library/Application Support/pyinstaller"
    mkdir -p "$cache_root/bincache00py310"
    printf 'cache\n' > "$cache_root/bincache00py310/module.bin"
    printf 'keep\n' > "$cache_root/config.json"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
pyinstaller_build_process_state() { return 1; }
clean_pyinstaller_bincache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$cache_root/bincache00py310" ] || return 1
    [ -f "$cache_root/config.json" ]
}

@test "PyInstaller cleanup fails closed when the process state is unknown" {
    local cache_root="$HOME/Library/Application Support/pyinstaller"
    mkdir -p "$cache_root/bincache00py312"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pyinstaller_build_process_state() { return 2; }
safe_clean() { printf 'UNEXPECTED_CLEAN=%s\n' "$1"; }
note_activity() { :; }
clean_pyinstaller_bincache
EOF

    if [[ -L "$cache_root" && -d "$cache_root-original" ]]; then
        /bin/unlink "$cache_root"
        /bin/mv "$cache_root-original" "$cache_root"
    fi
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"PyInstaller binary cache · stopped (process state unknown)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN="* ]]
}

@test "PyInstaller cleanup rechecks the process at the deletion boundary" {
    local cache_root="$HOME/Library/Application Support/pyinstaller"
    mkdir -p "$cache_root/bincache00py313"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
probe_calls=0
pyinstaller_build_process_state() {
    probe_calls=$((probe_calls + 1))
    [[ $probe_calls -eq 1 ]] && return 1
    return 0
}
mole_defer_cleanup_family() { printf 'DEFER=%s\n' "$1"; }
safe_clean() { printf 'UNEXPECTED_CLEAN=%s\n' "$1"; }
safe_clean_guarded() {
    local guard="$1"
    shift
    "$guard" "$1" || return 75
    safe_clean "$@"
}
clean_pyinstaller_bincache
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"DEFER=PyInstaller"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN="* ]]
}

@test "PyInstaller cleanup rejects a root replaced before deletion" {
    local cache_root="$HOME/Library/Application Support/pyinstaller"
    local outside_root="$HOME/outside-pyinstaller"
    mkdir -p "$cache_root/bincache00py314" "$outside_root/bincache00py314"
    printf 'keep\n' > "$outside_root/bincache00py314/private-data"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pyinstaller_build_process_state() { return 1; }
safe_clean() { printf 'UNEXPECTED_CLEAN=%s\n' "$1"; }
safe_clean_guarded() {
    local guard="$1"
    shift
    local cache_root="$HOME/Library/Application Support/pyinstaller"
    /bin/mv "$cache_root" "$cache_root-original"
    /bin/ln -s "$HOME/outside-pyinstaller" "$cache_root"
    "$guard" "$1" || return 75
    safe_clean "$@"
}
note_activity() { :; }
clean_pyinstaller_bincache
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"PyInstaller binary cache · stopped (process or cache path state unknown)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN="* ]] || return 1
    [ -f "$outside_root/bincache00py314/private-data" ]
}

@test "Clang cleanup uses the macOS cache root and keeps symlink entries" {
    local darwin_cache="$HOME/darwin-cache"
    local cache_root="$darwin_cache/clang"
    local outside_root="$HOME/outside-clang"
    mkdir -p "$cache_root/module-cache" "$cache_root/.locks" "$outside_root/private-data"
    ln -s "$outside_root" "$cache_root/redirected"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DARWIN_CACHE="$darwin_cache" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mole_darwin_user_cache_root() { printf '%s\n' "$DARWIN_CACHE"; }
clang_module_cache_process_state() { return 1; }
safe_clean() {
    local description="${!#}"
    while [[ $# -gt 1 ]]; do
        printf 'CLEAN=%s|%s\n' "$description" "$1"
        shift
    done
}
clean_clang_module_cache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"CLEAN=Clang module cache|$cache_root/module-cache"* ]] || return 1
    [[ "$output" == *"CLEAN=Clang module cache|$cache_root/.locks"* ]] || return 1
    [[ "$output" != *"$cache_root/redirected"* ]] || return 1
    [ -d "$outside_root/private-data" ]
}

@test "clean_clang_module_cache skips only Clang cleanup on resolver timeout and keeps a signal sticky" {
    local darwin_cache="$HOME/clang-resolver-cache"
    local trace="$HOME/clang-resolver.trace"
    mkdir -p "$darwin_cache/clang/module-cache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        DARWIN_CACHE="$darwin_cache" CLANG_TRACE="$trace" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
clang_module_cache_process_state() { return 1; }
note_activity() { :; }
later_step() { LATER=ran; }
safe_clean() {
    local description="${!#}"
    if [[ "$description" == "Clang module cache" ]]; then
        printf 'CLEAN:%s\n' "$1" >> "$CLANG_TRACE"
    fi
    return 0
}
run_with_timeout() {
    shift
    if [[ "${1:-}" == "/usr/bin/getconf" && "${2:-}" == "DARWIN_USER_CACHE_DIR" ]]; then
        [[ "$RESOLVER_FAIL_RC" -eq 0 ]] || return "$RESOLVER_FAIL_RC"
        printf '%s\n' "$DARWIN_CACHE"
        return 0
    fi
    return 0
}

for RESOLVER_FAIL_RC in 0 124 1 130 143; do
    MOLE_CLEAN_CANCEL_STATUS=0
    : > "$CLANG_TRACE"
    rc=0
    _run_developer_cleanup_step clean_dev_other_langs || rc=$?
    LATER=skipped
    _run_developer_cleanup_step later_step || true
    cleans=$(wc -l < "$CLANG_TRACE" | tr -d ' ')
    printf 'RC_IN=%s RC=%s CANCEL=%s LATER=%s CLEANS=%s\n' \
        "$RESOLVER_FAIL_RC" "$rc" "$MOLE_CLEAN_CANCEL_STATUS" "$LATER" "$cleans"
done
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC_IN=0 RC=0 CANCEL=0 LATER=ran CLEANS=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"RC_IN=124 RC=0 CANCEL=0 LATER=ran CLEANS=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"RC_IN=1 RC=0 CANCEL=0 LATER=ran CLEANS=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"RC_IN=130 RC=130 CANCEL=130 LATER=skipped CLEANS=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"RC_IN=143 RC=143 CANCEL=143 LATER=skipped CLEANS=0"* ]] || { echo "$output"; return 1; }
    rm -rf "$darwin_cache" "$trace" # SAFE: test fixture paths under the temporary HOME
}

@test "clean_dev_rust honors CARGO_HOME and RUSTUP_HOME when absolute" {
    # mise and friends relocate cargo/rustup via env; hardcoded ~/.cargo misses
    # the live cache (issue #1378). Scope stays redundant download copies only.
    mkdir -p \
        "$HOME/.local/share/mise/cargo/registry/cache" \
        "$HOME/.local/share/mise/cargo/registry/index" \
        "$HOME/.local/share/mise/cargo/registry/src" \
        "$HOME/.local/share/mise/cargo/git" \
        "$HOME/.local/share/mise/rustup/toolchains" \
        "$HOME/.local/share/mise/rustup/downloads"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        CARGO_HOME="$HOME/.local/share/mise/cargo" \
        RUSTUP_HOME="$HOME/.local/share/mise/rustup" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "$2|$1"; }
mole_cleanup_targets_exist() { return 0; }
rust_build_process_state() { return 1; }
rustup_process_state() { return 1; }
clean_dev_rust
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Rust cargo cache|$HOME/.local/share/mise/cargo/registry/cache/*"* ]] || return 1
    # registry/src keeps offline builds working after registry/cache is emptied.
    [[ "$output" != *"/registry/src"* ]] || return 1
    # Cargo owns age-aware GC for git checkouts; Mole must not sweep the store.
    [[ "$output" != *"/cargo/git"* ]] || return 1
    [[ "$output" == *"Rustup downloads cache|$HOME/.local/share/mise/rustup/downloads/*"* ]] || return 1
    [[ "$output" != *"/registry/index/"* ]] || return 1
    [[ "$output" != *"/.cargo/"* ]] || return 1
    [[ "$output" != *"/.rustup/"* ]] || return 1
}

@test "clean_dev_rust rejects a registry cache root that escapes CARGO_HOME" {
    cargo_home="$HOME/custom-cargo"
    outside_root="$HOME/outside-registry-cache"
    mkdir -p "$cargo_home/registry/index" "$outside_root/crate-data"
    ln -s "$outside_root" "$cargo_home/registry/cache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" CARGO_HOME="$cargo_home" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mole_cleanup_targets_exist() { return 0; }
rust_build_process_state() { return 1; }
rustup_process_state() { return 1; }
safe_clean() { printf 'DELETE=%s|%s\n' "$2" "$1"; }
note_activity() { :; }
clean_dev_rust
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Rust cargo cache · stopped (cache path leaves CARGO_HOME)"* ]] || return 1
    [[ "$output" != *"DELETE=Rust cargo cache"* ]] || return 1
    [[ -d "$outside_root/crate-data" ]]
}

@test "clean_dev_rust falls back to default homes without env" {
    mkdir -p \
        "$HOME/.cargo/registry/cache" \
        "$HOME/.cargo/registry/src" \
        "$HOME/.cargo/git" \
        "$HOME/.rustup/downloads"

    run env -u CARGO_HOME -u RUSTUP_HOME \
        HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
unset CARGO_HOME RUSTUP_HOME
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "$2|$1"; }
mole_cleanup_targets_exist() { return 0; }
rust_build_process_state() { return 1; }
rustup_process_state() { return 1; }
clean_dev_rust
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Rust cargo cache|$HOME/.cargo/registry/cache/*"* ]] || return 1
    [[ "$output" != *"/registry/src"* ]] || return 1
    [[ "$output" != *"/.cargo/git"* ]] || return 1
    [[ "$output" == *"Rustup downloads cache|$HOME/.rustup/downloads/*"* ]] || return 1
    [[ "$output" != *"/registry/index/"* ]] || return 1
}

@test "clean_dev_rust skips dependency caches while cargo is active" {
    mkdir -p "$HOME/.rustup/downloads"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mole_cleanup_targets_exist() { return 0; }
rust_build_process_state() { return 0; }
rustup_process_state() { return 1; }
mole_defer_cleanup_family() { printf 'DEFER=%s\n' "$1"; }
safe_clean() { printf 'DELETE=%s|%s\n' "$2" "$1"; }
clean_dev_rust
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"DEFER=Rust"* ]] || return 1
    [[ "$output" != *"DELETE=Rust cargo cache"* ]] || return 1
    [[ "$output" != *"DELETE=Rust crate sources"* ]] || return 1
    [[ "$output" != *"DELETE=Cargo git cache"* ]] || return 1
    [[ "$output" == *"DELETE=Rustup downloads cache"* ]]
}

@test "clean_dev_rust fails closed when process state is unknown" {
    mkdir -p "$HOME/.rustup/downloads"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mole_cleanup_targets_exist() { return 0; }
rust_build_process_state() { return 2; }
rustup_process_state() { return 1; }
safe_clean() { printf 'DELETE=%s|%s\n' "$2" "$1"; }
note_activity() { :; }
clean_dev_rust
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Rust dependency cache · stopped (process state unknown)"* ]] || return 1
    [[ "$output" != *"DELETE=Rust cargo cache"* ]] || return 1
    [[ "$output" != *"DELETE=Rust crate sources"* ]] || return 1
    [[ "$output" != *"DELETE=Cargo git cache"* ]] || return 1
    [[ "$output" == *"DELETE=Rustup downloads cache"* ]]
}

@test "clean_dev_rust rechecks cargo at the deletion boundary" {
    mkdir -p "$HOME/.cargo/registry/cache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mole_cleanup_targets_exist() { return 0; }
probe_calls=0
rust_build_process_state() {
    probe_calls=$((probe_calls + 1))
    [[ $probe_calls -eq 1 ]] && return 1
    return 0
}
mole_defer_cleanup_family() { printf 'DEFER=%s\n' "$1"; }
safe_clean() { printf 'DELETE=%s|%s\n' "$2" "$1"; }
safe_clean_guarded() {
    local guard="$1"
    shift
    "$guard" || return 75
    safe_clean "$@"
}
clean_dev_rust
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"DEFER=Rust"* ]] || return 1
    [[ "$output" != *"DELETE="* ]]
}

@test "clean_dev_rust rechecks Cargo cache containment at the deletion boundary" {
    cache_root="$HOME/.cargo/registry/cache"
    outside_root="$HOME/outside-rust-cache"
    mkdir -p "$cache_root/crate" "$outside_root/private-data"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mole_cleanup_targets_exist() { return 0; }
rust_build_process_state() { return 1; }
mole_defer_cleanup_family() { printf 'DEFER=%s\n' "$1"; }
safe_clean() { printf 'DELETE=%s|%s\n' "$2" "$1"; }
safe_clean_guarded() {
    local guard="$1"
    shift
    if [[ "$_MOLE_RUST_CACHE_ROOT" == "$HOME/.cargo/registry/cache" ]]; then
        mv "$HOME/.cargo/registry/cache" "$HOME/.cargo/registry/cache-original"
        ln -s "$HOME/outside-rust-cache" "$HOME/.cargo/registry/cache"
    fi
    "$guard" || return 75
    safe_clean "$@"
}
clean_dev_rust
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Rust cargo cache · stopped (process or cache path state unknown)"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"DELETE=Rust cargo cache"* ]] || return 1
    [[ -d "$outside_root/private-data" ]]
}

@test "clean_dev_rust binds each Cargo cache leaf to its checked root" {
    cargo_home="$HOME/bound-cargo"
    cache_root="$cargo_home/registry/cache"
    outside_root="$HOME/outside-rust-cache-after-guard"
    mkdir -p "$cache_root/crate" "$outside_root/crate"
    printf 'inside\n' > "$cache_root/crate/inside-marker"
    printf 'outside\n' > "$outside_root/crate/outside-marker"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
rust_build_process_state() { return 1; }

# Swap the checked Cargo root after the guard returns but before the real
# safe_remove sink performs its final identity comparison.
eval "$(declare -f safe_remove | sed '1s/safe_remove/_real_safe_remove/')"
swapped=0
safe_remove() {
    if [[ $swapped -eq 0 ]]; then
        swapped=1
        mv "$HOME/bound-cargo/registry/cache" "$HOME/bound-cargo/registry/cache-original"
        ln -s "$HOME/outside-rust-cache-after-guard" "$HOME/bound-cargo/registry/cache"
    fi
    _real_safe_remove "$@"
}

clean_rust_dependency_cache_root \
    "$HOME/bound-cargo" \
    "$HOME/bound-cargo/registry/cache" \
    "Rust cargo cache"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ -f "$cache_root-original/crate/inside-marker" ]] || return 1
    [[ -f "$outside_root/crate/outside-marker" ]] || return 1
    [[ "$output" != *"Rust cargo cache ·"* ]]
}

@test "resolve_tool_home rejects relative and traversal env values" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
fail=0
expect() {
    local got
    got=$(resolve_tool_home "$1" "$HOME/.cargo")
    if [[ "$got" != "$2" ]]; then
        printf 'UNEXPECTED: env=%q got=%q want=%q\n' "$1" "$got" "$2"
        fail=1
    fi
}
expect "" "$HOME/.cargo"
expect "$HOME/.local/share/mise/cargo" "$HOME/.local/share/mise/cargo"
expect "relative/cargo" "$HOME/.cargo"
expect "$HOME/../evil" "$HOME/.cargo"
expect "/tmp/foo/../bar" "$HOME/.cargo"
expect "$HOME" "$HOME/.cargo"
expect "$HOME/Downloads" "$HOME/.cargo"
expect "$HOME/Documents" "$HOME/.cargo"
expect "/" "$HOME/.cargo"
expect "/tmp" "$HOME/.cargo"
exit $fail
EOF

    [ "$status" -eq 0 ]
}

@test "clean_dev_rust rejects HOME, unmarked custom homes, and active rustup downloads" {
    mkdir -p "$HOME/Downloads" "$HOME/unmarked-rustup/downloads" "$HOME/unmarked-cargo/registry/cache"
    printf 'keep\n' > "$HOME/Downloads/important.zip"
    printf 'keep\n' > "$HOME/unmarked-rustup/downloads/archive.tar"
    printf 'keep\n' > "$HOME/unmarked-cargo/registry/cache/crate.crate"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        RUSTUP_HOME="$HOME" \
        CARGO_HOME="$HOME/unmarked-cargo" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
note_activity() { :; }
rust_build_process_state() { return 1; }
rustup_process_state() { return 1; }
clean_dev_rust
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$HOME/Downloads/important.zip" ]
    [ -f "$HOME/unmarked-cargo/registry/cache/crate.crate" ]

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        RUSTUP_HOME="$HOME/unmarked-rustup" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
note_activity() { :; }
rust_build_process_state() { return 1; }
rustup_process_state() { return 1; }
clean_dev_rust
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$HOME/unmarked-rustup/downloads/archive.tar" ]

    mkdir -p "$HOME/.rustup/downloads"
    printf 'busy\n' > "$HOME/.rustup/downloads/toolchain.tar"
    run env -u CARGO_HOME -u RUSTUP_HOME HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
note_activity() { :; }
rust_build_process_state() { return 1; }
rustup_process_state() { return 0; }
mole_defer_cleanup_family() { printf 'DEFER=%s\n' "$1"; }
clean_dev_rust
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"DEFER=Rustup"* ]] || return 1
    [ -f "$HOME/.rustup/downloads/toolchain.tar" ]
}

@test "clean_dev_typescript guards both macOS and XDG TypeScript caches while editors run" {
    mkdir -p "$HOME/Library/Caches/typescript/5.8" "$HOME/.cache/typescript/5.8"
    printf 'a\n' > "$HOME/Library/Caches/typescript/5.8/types.json"
    printf 'b\n' > "$HOME/.cache/typescript/5.8/types.json"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
note_activity() { :; }
typescript_cache_process_state() { return 0; }
mole_defer_cleanup_family() { printf 'DEFER=%s\n' "$1"; }
clean_dev_typescript
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"DEFER=TypeScript"* ]] || return 1
    [ -f "$HOME/Library/Caches/typescript/5.8/types.json" ]
    [ -f "$HOME/.cache/typescript/5.8/types.json" ]

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
note_activity() { :; }
typescript_cache_process_state() { return 1; }
clean_dev_typescript
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$HOME/Library/Caches/typescript/5.8" ]
    [ ! -e "$HOME/.cache/typescript/5.8" ]
}

@test "_mole_lsof_stderr_has_error ignores unreachable mount warnings but catches opendir failures" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
f=$(mktemp "$HOME/lsof-err.XXXXXX")
cat > "$f" << 'ERR'
lsof: WARNING: can't stat() smbfs file system /Volumes/NAS
      Output information may be incomplete.
ERR
! _mole_lsof_stderr_has_error "$f" || { echo "false positive on mount warning"; exit 1; }
printf "lsof: WARNING: can't opendir(/private/tmp/locked): Permission denied\n" >> "$f"
_mole_lsof_stderr_has_error "$f" || { echo "missed real opendir error"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "clean_developer_tools runs key stages" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/dev.sh"
stop_section_spinner() { :; }
# Both read the host process list and may report or signal real processes;
# tests/clean_automation_browsers.bats and tests/clean_orphan_dev_servers.bats own them.
clean_dev_automation_browsers() { :; }
clean_dev_orphan_servers() { :; }
clean_sqlite_temp_files() { :; }
clean_dev_npm() { echo "npm"; }
clean_homebrew() { echo "brew"; }
clean_homebrew_service_logs() { echo "brew-logs"; }
clean_project_caches() { :; }
clean_dev_python() { :; }
clean_dev_go() { :; }
clean_dev_mise() { echo "mise"; }
clean_dev_rust() { :; }
check_rust_toolchains() { :; }
clean_dev_ruby() { :; }
clean_dev_perl() { :; }
check_android_ndk() { :; }
clean_dev_docker() { :; }
clean_dev_cloud() { :; }
clean_dev_nix() { :; }
clean_dev_shell() { :; }
clean_dev_frontend() { :; }
clean_xcode_documentation_cache() { :; }
clean_dev_mobile() { :; }
clean_dev_jvm() { :; }
clean_dev_other_langs() { :; }
clean_dev_cicd() { :; }
clean_dev_database() { :; }
clean_dev_api_tools() { :; }
clean_dev_network() { :; }
clean_dev_misc() { :; }
clean_dev_elixir() { :; }
clean_dev_haskell() { :; }
clean_dev_ocaml() { :; }
clean_code_editors() { :; }
clean_dev_jetbrains_toolbox() { :; }
clean_xcode_tools() { :; }
safe_clean() { :; }
debug_log() { :; }
clean_developer_tools
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"npm"* ]] || return 1
    [[ "$output" == *"mise"* ]] || return 1
    [[ "$output" == *"brew"* ]] || return 1
    [[ "$output" == *"brew-logs"* ]]
}

@test "clean_dev_ruby cleans rbenv, gem, and bundler caches" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "$2|$1"; }
clean_dev_ruby
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"rbenv download cache|"* ]] || return 1
    [[ "$output" == *"gem spec cache|"* ]] || return 1
    [[ "$output" == *"gem package cache|"* ]] || return 1
    [[ "$output" == *"Ruby Bundler cache|"* ]]
}

@test "clean_dev_perl clears the CPAN build tree but keeps the source store" {
    # ~/.cpan/sources holds the distribution tarballs CPAN installs from and
    # reuses across installs, so dropping it costs a re-download. The build
    # tree next to it is throwaway scratch.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "$2|$1"; }
clean_dev_perl
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"CPAN build artifacts|"* ]] || return 1
    [[ "$output" != *"/.cpan/sources"* ]]
}

@test "clean_dev_other_langs no longer includes Ruby Bundler cache" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "$2|$1"; }
clean_dev_other_langs
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"Ruby Bundler cache"* ]]
}

@test "clean_dev_python keeps downloaded model weights and run artifacts" {
    # Hugging Face, PyTorch, TensorFlow and Weights & Biases store multi-GB
    # downloads and experiment output, not rebuildable build products. Only
    # ~/.cache/huggingface was ever covered by DEFAULT_WHITELIST_PATTERNS, and
    # that array stops applying once a user saves their own whitelist file, so
    # the other three were deleted for everyone.
    mkdir -p "$HOME/.cache/huggingface/hub" "$HOME/.cache/torch/hub" \
        "$HOME/.cache/tensorflow/datasets" "$HOME/.cache/wandb/run-1"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "$2|$1"; }
clean_tool_cache() { echo "$1|$2"; }
clean_uv_cache() { :; }
clean_pyinstaller_bincache() { :; }
clean_conda_metadata_caches() { :; }
note_activity() { :; }
clean_dev_python
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"huggingface"* ]] || return 1
    [[ "$output" != *"/.cache/torch"* ]] || return 1
    [[ "$output" != *"/.cache/tensorflow"* ]] || return 1
    [[ "$output" != *"/.cache/wandb"* ]] || return 1
    # The rebuildable linter and type-checker caches next to them still go.
    [[ "$output" == *"Ruff cache"* ]] || return 1
    [[ "$output" == *"MyPy cache"* ]]
}

@test "clean_dev_go refuses a symlinked module root but still clears the build cache" {
    # `go clean -modcache` removes the module root directory itself, so handing
    # it the resolved physical path of a symlinked GOMODCACHE deletes the target
    # and leaves the owner's root dangling for the next build. `go clean -cache`
    # empties GOCACHE in place, so a symlinked build root stays supported.
    local module_physical="$HOME/go-module-physical"
    local module_link="$HOME/go-module-link"
    local build_root="$HOME/go-build-cache"
    local trace="$HOME/go-clean.trace"
    mkdir -p "$module_physical" "$build_root"
    ln -s "$module_physical" "$module_link"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GO_MODULE_ROOT="$module_link" GO_BUILD_ROOT="$build_root" GO_TRACE="$trace" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
go() { :; }
run_with_timeout() {
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        case "$3" in
            GOMODCACHE) printf '%s\n' "$GO_MODULE_ROOT" ;;
            GOCACHE) printf '%s\n' "$GO_BUILD_ROOT" ;;
        esac
        return 0
    fi
    printf '%s\n' "$*" >> "$GO_TRACE"
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
clean_dev_go
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Go module cache · stopped (symlinked module root)"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Go build cache"* ]] || return 1
    # Nothing may be handed to the owner command for the symlinked root, and
    # the physical directory the link points at must survive.
    ! grep -q -- " -modcache" "$trace" || return 1
    [[ -d "$module_physical" ]] || return 1
    grep -qFx "env GOFLAGS=-modcacherw GOTOOLCHAIN=local GOCACHE=$build_root go clean -cache" "$trace" || return 1
    rm -f "$trace" "$module_link"
    rm -rf "$module_physical" "$build_root"
}

@test "clean_dev_go refuses a module root that becomes a symlink after entry" {
    # The entry check only proves the root was a real directory when the caller
    # looked. Swap it for a link afterwards and the parent/target identity
    # comparison still passes, so the owner command would run against whatever
    # the link resolves to.
    local module_root="$HOME/go-module-swap"
    local outside_root="$HOME/go-outside-target"
    local build_root="$HOME/go-build-swap"
    local trace="$HOME/go-clean-swap.trace"
    mkdir -p "$module_root" "$outside_root" "$build_root"
    printf 'keep\n' > "$outside_root/victim.txt"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GO_MODULE_ROOT="$module_root" GO_BUILD_ROOT="$build_root" GO_TRACE="$trace" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
go() { :; }
run_with_timeout() {
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        case "$3" in
            GOMODCACHE) printf '%s\n' "$GO_MODULE_ROOT" ;;
            GOCACHE) printf '%s\n' "$GO_BUILD_ROOT" ;;
        esac
        return 0
    fi
    printf '%s\n' "$*" >> "$GO_TRACE"
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
note_activity() { :; }
# Fires inside the bound command, after the entry check has passed.
swapped=0
go_cache_process_state() {
    if [[ "${1:-}" == "GOMODCACHE" && $swapped -eq 0 ]]; then
        swapped=1
        rmdir "$GO_MODULE_ROOT" 2> /dev/null || true
        ln -s "$HOME/go-outside-target" "$GO_MODULE_ROOT"
    fi
    return 1
}
clean_dev_go
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Go module cache · stopped (symlinked module root)"* ]] || {
        echo "$output"
        return 1
    }
    ! grep -q -- " -modcache" "$trace" || {
        cat "$trace"
        return 1
    }
    [[ -f "$outside_root/victim.txt" ]] || return 1
    # The concurrency-safe build cache is unaffected by the module-root swap.
    grep -qFx "env GOFLAGS=-modcacherw GOTOOLCHAIN=local GOCACHE=$build_root go clean -cache" "$trace" || return 1
    rm -f "$trace" "$module_root"
    rm -rf "$outside_root" "$build_root"
}

@test "clean_dev_go pins GOFLAGS so a saved flag cannot widen go clean" {
    command -v go > /dev/null 2>&1 || skip "needs a real go"
    # The real go: a stub cannot show what a flag saved with `go env -w` does.
    local module_root="$HOME/go-module-saved-flag"
    local build_root="$HOME/go-build-saved-flag"
    local goenv="$HOME/go-saved-flag.env"
    mkdir -p "$module_root/cache/download" "$build_root/00"
    echo module > "$module_root/cache/download/kept"
    echo object > "$build_root/00/object"
    printf 'GOFLAGS=-modcache\n' > "$goenv"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GOENV="$goenv" GOMODCACHE="$module_root" GOCACHE="$build_root" GOTOOLCHAIN=local \
        GO_BUILD_ROOT="$build_root" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
unset GOFLAGS
DRY_RUN=false
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
cd /
clean_go_cache_root "$GO_BUILD_ROOT" GOCACHE -cache "Go build cache"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$build_root/00/object" ] || { echo "$output"; return 1; }
    # The saved -modcache would have removed this root, which was never checked.
    [ -f "$module_root/cache/download/kept" ] || { echo "$output"; return 1; }
    rm -rf "$module_root" "$build_root" "$goenv"
}

@test "clean_dev_go pins GOTOOLCHAIN for go env and go clean" {
    # A toolchain line in the caller's go.mod must not make cleanup switch or
    # download another Go; the local runtime is the only one this row may use.
    local module_root="$HOME/go-module-toolchain"
    local build_root="$HOME/go-build-toolchain"
    local trace="$HOME/go-toolchain.trace"
    local project="$HOME/go-toolchain-project"
    mkdir -p "$module_root" "$build_root" "$project"
    printf 'module example.invalid/toolchain\n\ntoolchain go1.99.0\n' > "$project/go.mod"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GO_MODULE_ROOT="$module_root" GO_BUILD_ROOT="$build_root" GO_TRACE="$trace" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
cd "$HOME/go-toolchain-project"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=true
go() { :; }
run_with_timeout() {
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        printf 'ENV=%s\n' "$GOTOOLCHAIN" >> "$GO_TRACE"
        if [[ "$3" == "GOMODCACHE" ]]; then
            printf '%s\n' "$GO_MODULE_ROOT"
        else
            printf '%s\n' "$GO_BUILD_ROOT"
        fi
        return 0
    fi
    printf '%s\n' "$*" >> "$GO_TRACE"
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
clean_dev_go
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qFx "ENV=local" "$trace" || { cat "$trace"; return 1; }
    grep -qF "GOTOOLCHAIN=local" "$trace" || { cat "$trace"; return 1; }
    rm -f "$trace"
    rm -rf "$module_root" "$build_root" "$project"
}

@test "clean_dev_go uses owner dry-run for the same cache roots" {
    local module_root="$HOME/go-module-dry"
    local build_root="$HOME/go-build-dry"
    local trace="$HOME/go-clean-dry.trace"
    mkdir -p "$module_root" "$build_root"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GO_MODULE_ROOT="$module_root" GO_BUILD_ROOT="$build_root" GO_TRACE="$trace" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=true
go() { :; }
run_with_timeout() {
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        if [[ "$3" == "GOMODCACHE" ]]; then
            printf '%s\n' "$GO_MODULE_ROOT"
        else
            printf '%s\n' "$GO_BUILD_ROOT"
        fi
        return 0
    fi
    printf '%s\n' "$*" >> "$GO_TRACE"
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
clean_dev_go
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Go module cache · would clean"* ]] || return 1
    [[ "$output" == *"Go build cache · would clean"* ]] || return 1
    grep -qFx "env GOFLAGS=-modcacherw GOTOOLCHAIN=local GOMODCACHE=$module_root go clean -n -modcache" "$trace" || return 1
    grep -qFx "env GOFLAGS=-modcacherw GOTOOLCHAIN=local GOCACHE=$build_root go clean -n -cache" "$trace" || return 1
    rm -f "$trace"
    rm -rf "$module_root" "$build_root"
}

@test "clean_dev_go keeps module and build cache whitelist decisions independent" {
    local module_root="$HOME/go-module-whitelist"
    local build_root="$HOME/go-build-whitelist"
    local trace="$HOME/go-clean-whitelist.trace"
    mkdir -p "$module_root" "$build_root"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GO_MODULE_ROOT="$module_root" GO_BUILD_ROOT="$build_root" GO_TRACE="$trace" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
go() { :; }
run_with_timeout() {
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        if [[ "$3" == "GOMODCACHE" ]]; then
            printf '%s\n' "$GO_MODULE_ROOT"
        else
            printf '%s\n' "$GO_BUILD_ROOT"
        fi
        return 0
    fi
    printf '%s\n' "$*" >> "$GO_TRACE"
}
is_path_whitelisted() { [[ "$1" == "$GO_MODULE_ROOT" ]]; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
clean_tool_cache() { printf 'SKIP=%s|%s\n' "$1" "$2"; }
note_activity() { :; }
clean_dev_go
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SKIP=Go module cache|$module_root"* ]] || return 1
    grep -qFx "env GOFLAGS=-modcacherw GOTOOLCHAIN=local GOCACHE=$build_root go clean -cache" "$trace" || return 1
    [[ "$(cat "$trace")" != *" -modcache"* ]] || return 1
    rm -f "$trace"
    rm -rf "$module_root" "$build_root"
}

@test "clean_dev_go logs each owner cleanup in operations.log, but not its dry run (#2056)" {
    local module_root="$HOME/go-module-oplog"
    local build_root="$HOME/go-build-oplog"
    local script="$HOME/go-oplog.sh"
    mkdir -p "$module_root" "$build_root"
    cat > "$script" <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN="$GO_DRY_RUN"
go() { :; }
run_with_timeout() {
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        if [[ "$3" == "GOMODCACHE" ]]; then
            printf '%s\n' "$GO_MODULE_ROOT"
        else
            printf '%s\n' "$GO_BUILD_ROOT"
        fi
    fi
    return 0
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
log_operation() { echo "OPLOG:$2|$3|$4"; }
clean_dev_go
EOF

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" GO_DRY_RUN=false \
        GO_MODULE_ROOT="$module_root" GO_BUILD_ROOT="$build_root" \
        /bin/bash --noprofile --norc "$script"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"OPLOG:REMOVED|$module_root|owner command: Go module cache"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"OPLOG:REMOVED|$build_root|owner command: Go build cache"* ]] || { echo "$output"; return 1; }

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" GO_DRY_RUN=true \
        GO_MODULE_ROOT="$module_root" GO_BUILD_ROOT="$build_root" \
        /bin/bash --noprofile --norc "$script"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Go build cache · would clean"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"OPLOG:"* ]] || { echo "$output"; return 1; }
    rm -rf "$module_root" "$build_root"
}

@test "Go process gating does not block the concurrency-safe build cache" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mole_pgrep_any() {
    printf 'PROBE=%s\n' "$*"
    return 0
}
build_rc=0
module_rc=0
go_cache_process_state GOCACHE || build_rc=$?
go_cache_process_state GOMODCACHE || module_rc=$?
printf 'build=%s module=%s\n' "$build_rc" "$module_rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PROBE=-x go -x gopls"* ]] || return 1
    [[ "$output" == *"build=1 module=0"* ]]
}

@test "clean_dev_go skips a timed-out owner cleanup without cancelling" {
    # A timed-out `go clean` is an owner command timeout, so like every
    # clean_tool_cache owner it skips this cache instead of stopping all later
    # cleanup. The build cache still runs and mole.log names what timed out.
    local module_root="$HOME/go-module-timeout"
    local build_root="$HOME/go-build-timeout"
    local trace="$HOME/go-clean-timeout.trace"
    mkdir -p "$module_root" "$build_root"
    rm -f "$trace" "$HOME/Library/Logs/mole/mole.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GO_MODULE_ROOT="$module_root" GO_BUILD_ROOT="$build_root" GO_TRACE="$trace" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
go() { :; }
run_with_timeout() {
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        if [[ "$3" == "GOMODCACHE" ]]; then
            printf '%s\n' "$GO_MODULE_ROOT"
        else
            printf '%s\n' "$GO_BUILD_ROOT"
        fi
        return 0
    fi
    printf '%s\n' "$*" >> "$GO_TRACE"
    [[ "$*" == *" -modcache"* ]] && return 124
    return 0
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
clean_rc=0
clean_dev_go || clean_rc=$?
printf 'rc=%s\n' "$clean_rc"
printf 'CANCEL=%s\n' "${MOLE_CLEAN_CANCEL_STATUS:-0}"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"rc=0"* ]] || return 1
    [[ "$output" == *"CANCEL=0"* ]] || return 1
    [[ "$output" == *"Go module cache · stopped (timed out)"* ]] || return 1
    grep -qFx "env GOFLAGS=-modcacherw GOTOOLCHAIN=local GOCACHE=$build_root go clean -cache" "$trace" || return 1
    grep -qF "Go module cache timed out after" "$HOME/Library/Logs/mole/mole.log" || return 1
    rm -f "$trace"
    rm -rf "$module_root" "$build_root"
}

@test "clean_dev_go sizes the go clean budget to the cache it measured" {
    # A 2.86GB module cache needed 31.1s to reset on an Intel Mac, so the flat
    # 20s budget stopped it halfway on every run. The budget now allows 30MB/s
    # of the size the row measured first, never under the flat 20s; a dry run
    # measures nothing and keeps 20s.
    local module_root="$HOME/go-module-budget"
    local build_root="$HOME/go-build-budget"
    local trace="$HOME/go-clean-budget.trace"
    mkdir -p "$module_root" "$build_root"

    local mode
    for mode in false true; do
        rm -f "$trace"
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TEST_DRY_RUN="$mode" \
            GO_MODULE_ROOT="$module_root" GO_BUILD_ROOT="$build_root" GO_TRACE="$trace" \
            /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN="$TEST_DRY_RUN"
MOLE_CURRENT_COMMAND=clean
go() { :; }
run_with_timeout() {
    local budget="$1"
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        if [[ "$3" == "GOMODCACHE" ]]; then
            printf '%s\n' "$GO_MODULE_ROOT"
        else
            printf '%s\n' "$GO_BUILD_ROOT"
        fi
        return 0
    fi
    printf '%s %s\n' "$budget" "$*" >> "$GO_TRACE"
}
# 2,858,708KB is the module cache that took 31.1s; 4,096KB is a small build cache.
_owner_cache_size_kb() {
    case "$1" in
        "$GO_MODULE_ROOT") printf '2858708\n' ;;
        *) printf '4096\n' ;;
    esac
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
clean_dev_go
EOF
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        if [[ "$mode" == false ]]; then
            grep -qFx "94 env GOFLAGS=-modcacherw GOTOOLCHAIN=local GOMODCACHE=$module_root go clean -modcache" "$trace" || { cat "$trace"; return 1; }
            grep -qFx "20 env GOFLAGS=-modcacherw GOTOOLCHAIN=local GOCACHE=$build_root go clean -cache" "$trace" || { cat "$trace"; return 1; }
        else
            grep -qFx "20 env GOFLAGS=-modcacherw GOTOOLCHAIN=local GOMODCACHE=$module_root go clean -n -modcache" "$trace" || { cat "$trace"; return 1; }
            grep -qFx "20 env GOFLAGS=-modcacherw GOTOOLCHAIN=local GOCACHE=$build_root go clean -n -cache" "$trace" || { cat "$trace"; return 1; }
        fi
    done
    rm -f "$trace"
    rm -rf "$module_root" "$build_root"
}

@test "owner cleanup budget keeps the flat floor for small, unmeasured and fractional cases" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
for size in "" abc 0 614400 614401 2858708 20971520; do
    printf '%s=%s\n' "${size:-empty}" "$(_owner_clean_budget_sec "$size")"
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'empty=20\nabc=20\n0=20\n614400=20\n614401=21\n2858708=94\n20971520=300' ]] || { echo "$output"; return 1; }

    # An overridden floor below one second still yields whole scaled seconds.
    run env PROJECT_ROOT="$PROJECT_ROOT" MOLE_TIMEOUT_PKG_CLEANUP_SEC=0.5 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
printf '%s %s\n' "$(_owner_clean_budget_sec "")" "$(_owner_clean_budget_sec 100)"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "0.5 1" ] || { echo "$output"; return 1; }

    # A malformed override never reaches shell arithmetic; a measured cache
    # still gets its scaled seconds.
    run env PROJECT_ROOT="$PROJECT_ROOT" MOLE_TIMEOUT_PKG_CLEANUP_SEC=abc /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
printf '%s\n' "$(_owner_clean_budget_sec 100)"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "1" ]
}

@test "clean_dev_go treats an errno-derived go clean exit as a failure, not an interrupt" {
    # An owner command can exit above 127 without a signal (npm's 243 is an
    # errno), which is an ordinary failure: only a status that names a signal
    # cancels the run. The build cache still runs after the failed module cache.
    local module_root="$HOME/go-module-errno"
    local build_root="$HOME/go-build-errno"
    local trace="$HOME/go-clean-errno.trace"
    mkdir -p "$module_root" "$build_root"
    rm -f "$trace"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GO_MODULE_ROOT="$module_root" GO_BUILD_ROOT="$build_root" GO_TRACE="$trace" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
go() { :; }
run_with_timeout() {
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        if [[ "$3" == "GOMODCACHE" ]]; then
            printf '%s\n' "$GO_MODULE_ROOT"
        else
            printf '%s\n' "$GO_BUILD_ROOT"
        fi
        return 0
    fi
    printf '%s\n' "$*" >> "$GO_TRACE"
    [[ "$*" == *" -modcache"* ]] && return 243
    return 0
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
clean_rc=0
clean_dev_go || clean_rc=$?
printf 'rc=%s\n' "$clean_rc"
printf 'CANCEL=%s\n' "${MOLE_CLEAN_CANCEL_STATUS:-0}"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"rc=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CANCEL=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Go module cache · stopped (owner cleanup failed)"* ]] || { echo "$output"; return 1; }
    grep -qFx "env GOFLAGS=-modcacherw GOTOOLCHAIN=local GOCACHE=$build_root go clean -cache" "$trace" || return 1
    rm -f "$trace"
    rm -rf "$module_root" "$build_root"
}

@test "clean_dev_go propagates an interrupted owner cleanup" {
    local module_root="$HOME/go-module-cancel"
    mkdir -p "$module_root"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GO_MODULE_ROOT="$module_root" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
go() { :; }
run_with_timeout() {
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        [[ "$3" == "GOMODCACHE" ]] && printf '%s\n' "$GO_MODULE_ROOT" || return 1
        return 0
    fi
    return 130
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
clean_rc=0
clean_dev_go || clean_rc=$?
printf 'rc=%s\n' "$clean_rc"
printf 'CANCEL=%s\n' "${MOLE_CLEAN_CANCEL_STATUS:-0}"
printf 'SOURCE=%s\n' "${MOLE_CLEAN_CANCEL_SOURCE:-}"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"rc=130"* ]] || return 1
    [[ "$output" == *"CANCEL=130"* ]] || return 1
    [[ "$output" == *"SOURCE=Go module cache"* ]] || return 1
    rm -rf "$module_root"
}

@test "clean_dev_go skips the Go caches when go env times out and keeps a signal sticky" {
    # `go env` only resolves the roots. A quick-detect timeout leaves them
    # unknown with nothing deleted, so it skips the Go caches without
    # cancelling later cleanup; a signal from either lookup still stops the run.
    local module_root="$HOME/go-resolver-module"
    local build_root="$HOME/go-resolver-build"
    local trace="$HOME/go-resolver.trace"
    mkdir -p "$module_root" "$build_root"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GO_MODULE_ROOT="$module_root" GO_BUILD_ROOT="$build_root" GO_TRACE="$trace" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
go() { :; }
run_with_timeout() {
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        [[ "$3" == "$RESOLVER_FAIL_KIND" ]] && return "$RESOLVER_FAIL_RC"
        if [[ "$3" == "GOMODCACHE" ]]; then
            printf '%s\n' "$GO_MODULE_ROOT"
        else
            printf '%s\n' "$GO_BUILD_ROOT"
        fi
        return 0
    fi
    [[ "$1" != "$FIND_BSD" ]] || return 0
    printf 'CLEAN:%s\n' "$*" >> "$GO_TRACE"
    return 0
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
later_step() { LATER=ran; }

for scenario in none:0 GOMODCACHE:124 GOCACHE:124 GOMODCACHE:130 GOCACHE:143; do
    RESOLVER_FAIL_KIND="${scenario%%:*}"
    RESOLVER_FAIL_RC="${scenario##*:}"
    MOLE_CLEAN_CANCEL_STATUS=0
    : > "$GO_TRACE"
    rc=0
    _run_developer_cleanup_step clean_dev_go || rc=$?
    LATER=skipped
    _run_developer_cleanup_step later_step || true
    cleans=$(grep -c '^CLEAN:' "$GO_TRACE" || true)
    printf 'SCENARIO=%s RC=%s CANCEL=%s LATER=%s CLEANS=%s\n' \
        "$scenario" "$rc" "$MOLE_CLEAN_CANCEL_STATUS" "$LATER" "$cleans"
done
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SCENARIO=none:0 RC=0 CANCEL=0 LATER=ran CLEANS=2"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SCENARIO=GOMODCACHE:124 RC=0 CANCEL=0 LATER=ran CLEANS=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SCENARIO=GOCACHE:124 RC=0 CANCEL=0 LATER=ran CLEANS=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SCENARIO=GOMODCACHE:130 RC=130 CANCEL=130 LATER=skipped CLEANS=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SCENARIO=GOCACHE:143 RC=143 CANCEL=143 LATER=skipped CLEANS=0"* ]] || { echo "$output"; return 1; }
    rm -rf "$module_root" "$build_root" "$trace" # SAFE: test fixture paths under the temporary HOME
}

@test "clean_go_cache_root refuses a path replaced before the owner command" {
    local cache_root="$HOME/go-cache-swap"
    local outside_root="$HOME/go-cache-outside"
    local trace="$HOME/go-clean-swap.trace"
    mkdir -p "$cache_root" "$outside_root/private"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GO_CACHE_ROOT="$cache_root" GO_OUTSIDE_ROOT="$outside_root" GO_TRACE="$trace" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
go() { :; }
run_with_timeout() {
    shift
    printf '%s\n' "$*" >> "$GO_TRACE"
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
eval "$(declare -f _run_go_cache_clean_bound | sed '1s/_run_go_cache_clean_bound/_original_run_go_cache_clean_bound/')"
_run_go_cache_clean_bound() {
    mv "$GO_CACHE_ROOT" "$GO_CACHE_ROOT-old"
    ln -s "$GO_OUTSIDE_ROOT" "$GO_CACHE_ROOT"
    _original_run_go_cache_clean_bound "$@"
}
clean_go_cache_root "$GO_CACHE_ROOT" GOCACHE -cache "Go build cache"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Go build cache · stopped (cache path state unknown)"* ]] || return 1
    [ ! -e "$trace" ] || return 1
    [ -d "$outside_root/private" ] || return 1
    rm -f "$cache_root"
    rm -rf "$cache_root-old" "$outside_root"
}

@test "clean_dev_jvm keeps the Ivy store and the sbt toolchain" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mole_cleanup_targets_exist() { return 1; }
safe_clean() { echo "$2|$1"; }
clean_dev_jvm
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"/.ivy2/"* ]] || return 1
    [[ "$output" != *"/.sbt/"* ]]
}

@test "clean_dev_python clears Poetry package caches but keeps its virtualenvs" {
    # virtualenvs is hard-safety whitelisted, and protecting a nested path
    # protects its parent, so the whole pypoetry root drops out of the generic
    # ~/Library/Caches sweep. Without naming the rebuildable siblings the
    # protection silently costs all of Poetry's reclaimable space.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "$2|$1"; }
clean_tool_cache() { echo "$1|$2"; }
clean_uv_cache() { :; }
clean_pyinstaller_bincache() { :; }
clean_conda_metadata_caches() { :; }
note_activity() { :; }
clean_dev_python
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Poetry artifacts cache|$HOME/Library/Caches/pypoetry/artifacts/"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Poetry package cache|$HOME/Library/Caches/pypoetry/cache/"* ]] || return 1
    [[ "$output" != *"pypoetry/virtualenvs"* ]] || {
        echo "$output"
        return 1
    }
}

@test "clean_dev_other_langs keeps the Deno module store" {
    # DENO_DIR mixes remote imports with origin storage and runtime payloads;
    # the owner clean command resets the whole root rather than a narrow leaf.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "$2|$1"; }
clean_clang_module_cache() { :; }
clean_dev_other_langs
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"Deno"* ]] || return 1
    [[ "$output" != *"Caches/deno"* ]] || return 1
    [[ "$output" == *"Zig cache"* ]]
}

@test "clean_dev_other_langs keeps the NuGet global packages folder" {
    # ~/.nuget/packages is the restore target itself, the .NET counterpart of
    # ~/.m2/repository, which check_large_file_candidates only reports for review.
    # NuGet's download caches under ~/.local/share/NuGet are the only NuGet rows.
    mkdir -p "$HOME/.local/share/NuGet"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "${*: -1}|${*:1:$#-1}"; }
nuget_process_state() { return 1; }
clean_clang_module_cache() { :; }
clean_dev_other_langs
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *".nuget"* ]] || return 1
    [[ "$output" == *"NuGet HTTP cache|"* ]] || { echo "$output"; return 1; }
    local nuget_lines
    nuget_lines=$(printf '%s\n' "$output" | grep 'NuGet') || return 1
    [[ "$nuget_lines" == *"/.local/share/NuGet/"* ]] || return 1
    [[ "$(printf '%s\n' "$nuget_lines" | grep -vc '^NuGet [A-Za-z]* cache|')" == 0 ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Zig cache"* ]]
}

@test "clean_nuget_http_cache clears NuGet's download caches only while no .NET process runs" {
    run env HOME="$BATS_TEST_TMPDIR/home" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" \
        MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/bin/clean.sh"
load_mole_whitelist "$HOME"
DRY_RUN=false
export DRY_RUN
mole_pgrep_any() { echo "PROBE $*"; return 1; }
nuget_process_state || true
nuget="$HOME/.local/share/NuGet"
seed() {
    mkdir -p "$nuget/http-cache/0f1e2d" "$nuget/plugin-cache" "$nuget/v3-cache/0a" "$nuget/plugins-cache" \
        "$nuget/Migrations" "$HOME/.nuget/packages/newtonsoft.json/13.0.3" "$HOME/.nuget/NuGet"
    printf 'p' > "$nuget/http-cache/0f1e2d/newtonsoft.json.13.0.3.nupkg.dat"
    printf 'c' > "$nuget/plugin-cache/claims.dat"
    printf 'o' > "$nuget/v3-cache/0a/old.dat"
    printf 'o' > "$nuget/plugins-cache/old.dat"
    printf '1' > "$nuget/Migrations/1"
    printf 'n' > "$HOME/.nuget/packages/newtonsoft.json/13.0.3/newtonsoft.json.nuspec"
    printf '<configuration/>' > "$HOME/.nuget/NuGet/NuGet.Config"
}
report() {
    local p
    for p in "$nuget/http-cache/0f1e2d" "$nuget/plugin-cache/claims.dat" "$nuget/v3-cache" "$nuget/plugins-cache" \
        "$nuget/Migrations/1" "$nuget/http-cache" "$nuget/plugin-cache" \
        "$HOME/.nuget/packages/newtonsoft.json/13.0.3/newtonsoft.json.nuspec" "$HOME/.nuget/NuGet/NuGet.Config"; do
        if [[ -e "$p" ]]; then printf ' kept'; else printf ' gone'; fi
    done
}
nuget_process_state() { return "$OWNER_STATE"; }
for OWNER_STATE in 0 1 2; do
    seed
    out=$(clean_nuget_http_cache 2>&1) || { echo "RC:$OWNER_STATE:$?"; exit 1; }
    unknown=$(printf '%s\n' "$out" | grep -c 'stopped (process state unknown)' || true)
    echo "STATE=$OWNER_STATE$(report) UNKNOWN=$unknown"
done
# A linked NuGet folder is never followed.
seed
mv "$nuget" "$HOME/elsewhere-nuget"
ln -s "$HOME/elsewhere-nuget" "$nuget"
OWNER_STATE=1
clean_nuget_http_cache > /dev/null 2>&1 || { echo "RC:linked:$?"; exit 1; }
nuget="$HOME/elsewhere-nuget"
echo "LINKED$(report)"
rm "$HOME/.local/share/NuGet"
# Nor is a linked ~/.local or ~/.local/share, which the shared sink follows.
mv "$HOME/.local" "$HOME/elsewhere-local"
ln -s "$HOME/elsewhere-local" "$HOME/.local"
nuget="$HOME/elsewhere-local/share/NuGet"
seed
clean_nuget_http_cache > /dev/null 2>&1 || { echo "RC:linked-local:$?"; exit 1; }
echo "LINKED_LOCAL$(report)"
rm "$HOME/.local"
mv "$HOME/elsewhere-local" "$HOME/.local"
mv "$HOME/.local/share" "$HOME/elsewhere-share"
ln -s "$HOME/elsewhere-share" "$HOME/.local/share"
nuget="$HOME/elsewhere-share/NuGet"
seed
clean_nuget_http_cache > /dev/null 2>&1 || { echo "RC:linked-share:$?"; exit 1; }
echo "LINKED_SHARE$(report)"
rm "$HOME/.local/share"
mv "$HOME/elsewhere-share" "$HOME/.local/share"
# Nor is a linked cache directory itself (http-cache/plugin-cache/v3-cache/plugins-cache).
nuget="$HOME/.local/share/NuGet"
seed
mkdir -p "$HOME/elsewhere-caches"
for cache_dir in http-cache plugin-cache v3-cache plugins-cache; do
    mv "$nuget/$cache_dir" "$HOME/elsewhere-caches/$cache_dir"
    ln -s "$HOME/elsewhere-caches/$cache_dir" "$nuget/$cache_dir"
done
clean_nuget_http_cache > /dev/null 2>&1 || { echo "RC:linked-caches:$?"; exit 1; }
for cache_dir in http-cache plugin-cache v3-cache plugins-cache; do
    [[ -L "$nuget/$cache_dir" ]] || { echo "UNLINKED:$cache_dir"; exit 1; }
done
nuget="$HOME/elsewhere-caches"
echo "LINKED_CACHES$(report)"
for cache_dir in http-cache plugin-cache v3-cache plugins-cache; do
    rm "$HOME/.local/share/NuGet/$cache_dir"
    mv "$HOME/elsewhere-caches/$cache_dir" "$HOME/.local/share/NuGet/$cache_dir"
done
# A signal in the first row stops the second row and the later languages.
_dev_safe_clean_owner_absent_cache() { echo "ROW ${*: -1}"; return 130; }
safe_clean() { echo "SAFE ${*: -1}"; }
clean_dart_analysis_cache() { :; }
clean_clang_module_cache() { :; }
rc=0
clean_dev_other_langs || rc=$?
echo "LANGS rc=$rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PROBE -x dotnet -x msbuild -x mono"* ]] || { echo "$output"; return 1; }
    # Order: http-cache entry, plugin-cache entry, v3-cache, plugins-cache,
    # Migrations marker, the two current cache roots, ~/.nuget packages, config.
    [[ "$output" == *"STATE=0 kept kept kept kept kept kept kept kept kept UNKNOWN=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"STATE=1 gone gone gone gone kept kept kept kept kept UNKNOWN=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"STATE=2 kept kept kept kept kept kept kept kept kept UNKNOWN=2"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LINKED kept kept kept kept kept kept kept kept kept"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LINKED_LOCAL kept kept kept kept kept kept kept kept kept"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LINKED_SHARE kept kept kept kept kept kept kept kept kept"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LINKED_CACHES kept kept kept kept gone kept kept kept kept"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *$'SAFE PHP Composer cache\nROW NuGet HTTP cache\nLANGS rc=130'* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"ROW NuGet plugins cache"* && "$output" != *"SAFE Bazel cache"* ]] || { echo "$output"; return 1; }
}

@test "clean_arduino_staging_cache clears downloaded archives only while Arduino is not running (#2259)" {
    run env HOME="$BATS_TEST_TMPDIR/arduino-home" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" \
        MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/bin/clean.sh"
load_mole_whitelist "$HOME"
DRY_RUN=false
export DRY_RUN
mole_pgrep_any() { echo "PROBE $*"; return 1; }
arduino_process_state || true
arduino="$HOME/Library/Arduino15"
staging="$arduino/staging"
seed() {
    mkdir -p "$staging/packages" "$staging/libraries" \
        "$arduino/packages/esp32/hardware/esp32/3.0.0" \
        "$HOME/Documents/Arduino/Blink"
    printf 'pkg' > "$staging/packages/esp32-3.0.0.tar.gz"
    printf 'lib' > "$staging/libraries/WiFi-1.2.7.zip"
    printf 'idx' > "$arduino/package_index.json"
    printf 'core' > "$arduino/packages/esp32/hardware/esp32/3.0.0/boards.txt"
    printf 'sketch' > "$HOME/Documents/Arduino/Blink/Blink.ino"
}
report() {
    local p
    for p in "$staging/packages/esp32-3.0.0.tar.gz" "$staging/libraries/WiFi-1.2.7.zip" \
        "$staging/packages" "$staging/libraries" \
        "$arduino/package_index.json" \
        "$arduino/packages/esp32/hardware/esp32/3.0.0/boards.txt" \
        "$HOME/Documents/Arduino/Blink/Blink.ino"; do
        if [[ -e "$p" ]]; then printf ' kept'; else printf ' gone'; fi
    done
}
arduino_process_state() { return "$OWNER_STATE"; }
for OWNER_STATE in 0 1 2; do
    seed
    out=$(clean_arduino_staging_cache 2>&1) || { echo "RC:$OWNER_STATE:$?"; exit 1; }
    unknown=$(printf '%s\n' "$out" | grep -c 'stopped (process state unknown)' || true)
    echo "STATE=$OWNER_STATE$(report) UNKNOWN=$unknown"
done
# Linked staging, Arduino15, or packages/libraries folders are never followed.
seed
mv "$staging" "$HOME/elsewhere-staging"
ln -s "$HOME/elsewhere-staging" "$staging"
OWNER_STATE=1
clean_arduino_staging_cache > /dev/null 2>&1 || { echo "RC:linked-staging:$?"; exit 1; }
staging="$HOME/elsewhere-staging"
echo "LINKED_STAGING$(report)"
rm "$HOME/Library/Arduino15/staging"
mv "$HOME/elsewhere-staging" "$HOME/Library/Arduino15/staging"
staging="$HOME/Library/Arduino15/staging"
seed
mkdir -p "$HOME/elsewhere-sub"
for sub in packages libraries; do
    mv "$staging/$sub" "$HOME/elsewhere-sub/$sub"
    ln -s "$HOME/elsewhere-sub/$sub" "$staging/$sub"
done
clean_arduino_staging_cache > /dev/null 2>&1 || { echo "RC:linked-sub:$?"; exit 1; }
for sub in packages libraries; do
    [[ -L "$staging/$sub" ]] || { echo "UNLINKED:$sub"; exit 1; }
done
staging="$HOME/elsewhere-sub"
echo "LINKED_SUB$(report)"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PROBE -x Arduino IDE -x Arduino -x arduino-cli -f /Arduino( IDE)?[.]app/"* ]] || { echo "$output"; return 1; }
    # Order: pkg archive, lib archive, staging/packages dir, staging/libraries dir,
    # package_index.json, installed core, user sketch.
    [[ "$output" == *"STATE=0 kept kept kept kept kept kept kept UNKNOWN=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"STATE=1 gone gone kept kept kept kept kept UNKNOWN=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"STATE=2 kept kept kept kept kept kept kept UNKNOWN=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LINKED_STAGING kept kept kept kept kept kept kept"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LINKED_SUB kept kept kept kept kept kept kept"* ]] || { echo "$output"; return 1; }
}

@test "clean_project_caches cleans flutter .dart_tool and build directories" {
    mkdir -p "$HOME/Code/flutter_app/.dart_tool" "$HOME/Code/flutter_app/build"
    touch "$HOME/Code/flutter_app/.dart_tool/cache.bin"
    touch "$HOME/Code/flutter_app/build/output.bin"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/caches.sh"
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
create_temp_file() { mktemp; }
safe_clean() { :; }
safe_clean_guarded() { shift; printf '%s|' "$@"; }
DRY_RUN=false
clean_project_caches
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"$HOME/Code/flutter_app/.dart_tool|$HOME/Code/flutter_app/build|Flutter build cache · flutter_app|"* ]] || { echo "$output"; return 1; }
}

@test "project cache processing stops after a Python size timeout" {
    local project
    for project in B C; do
        mkdir -p "$HOME/Code/$project/__pycache__"
        touch "$HOME/Code/$project/__pycache__/module.pyc"
    done
    mkdir -p "$HOME/Code/A/.next/cache"
    touch "$HOME/Code/A/.next/cache/output"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/caches.sh"
matches_file=$(mktemp)
printf '%s\t%s\n' "$HOME/Code/A" "$HOME/Code/A/.next" > "$matches_file"
for project in B C; do
    printf '%s\t%s\n' "$HOME/Code/$project" "$HOME/Code/$project/__pycache__" >> "$matches_file"
done
get_path_size_kb() {
    [[ "$1" != "$HOME/Code/B/"* ]] || return 124
    echo 1
}
safe_clean() { :; }
safe_clean_guarded() { echo "CLEANED:$2"; }
safe_remove() { echo "UNEXPECTED_DELETE:$1"; }

set +e
process_project_cache_matches "$matches_file"
rc=$?
set -e
rm -f "$matches_file"
printf 'RC=%s CANCEL=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS"
[[ $rc -eq 124 && $MOLE_CLEAN_CANCEL_STATUS -eq 124 ]]
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=124 CANCEL=124"* ]] || return 1
    # The Next.js cache found before it is already cleaned (#2506).
    [[ "$output" == *"CLEANED:$HOME/Code/A/.next/cache/output"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DELETE"* ]]
}

@test "clean_dev_misc includes Chrome DevTools MCP cache when server not running" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    mkdir -p "$HOME/.cache/chrome-devtools-mcp/chrome-profile/Default/Cache"
    touch "$HOME/.cache/chrome-devtools-mcp/chrome-profile/Default/Cache/data"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
pgrep() { return 1; }
safe_clean() { echo "$2"; }
safe_find_delete() { :; }
clean_service_worker_cache() { :; }
clean_dev_misc
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Chrome DevTools MCP browser cache"* ]] || return 1
    [[ "$output" != *"Chrome DevTools MCP cache"* ]]
}

@test "clean_dev_misc skips Chrome DevTools MCP cache when server is running" {
    # Spotlight lists no other Codex copy, as on a machine without Codex.
    mole_test_fake_command mdfind
    mkdir -p "$HOME/.cache/chrome-devtools-mcp/chrome-profile/Default/Cache"
    touch "$HOME/.cache/chrome-devtools-mcp/chrome-profile/Default/Cache/data"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
pgrep() { return 0; }
safe_clean() { echo "$2"; }
safe_find_delete() { :; }
clean_service_worker_cache() { :; }
clean_dev_misc
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"Chrome DevTools MCP caches · skipped"* ]] || return 1
    [[ "$output" != *"Chrome DevTools MCP browser cache"* ]]
}

@test "clean_chrome_devtools_mcp_caches preserves profile state" {
    profile="$HOME/.cache/chrome-devtools-mcp/chrome-profile"
    mkdir -p "$profile/Default/Cache" "$profile/Default/Code Cache" "$profile/Default/GPUCache"
    mkdir -p "$profile/Default/Service Worker/CacheStorage"
    mkdir -p "$profile/Default/Local Storage/leveldb"
    touch "$profile/Default/Cache/data" "$profile/Default/Code Cache/data" "$profile/Default/GPUCache/data"
    touch "$profile/Default/Service Worker/CacheStorage/data"
    touch "$profile/Default/Cookies" "$profile/Default/Local Storage/leveldb/state"
    touch "$profile/Local State"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
clean_service_worker_cache() { echo "SWC:$1|$2"; }
clean_chrome_devtools_mcp_caches
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"SAFE_CLEAN:Chrome DevTools MCP browser cache|$profile/Default/Cache/"* ]] || return 1
    [[ "$output" == *"SAFE_CLEAN:Chrome DevTools MCP code cache|$profile/Default/Code Cache/"* ]] || return 1
    [[ "$output" == *"SAFE_CLEAN:Chrome DevTools MCP GPU cache|$profile/Default/GPUCache/"* ]] || return 1
    [[ "$output" == *"SWC:Chrome DevTools MCP|$profile/Default/Service Worker/CacheStorage"* ]] || return 1
    [[ "$output" != *"Cookies"* ]] || return 1
    [[ "$output" != *"Local Storage"* ]] || return 1
    [[ "$output" != *"Local State"* ]]
}

@test "clean_chrome_devtools_mcp_caches ignores an empty active profile" {
    profile="$HOME/.cache/chrome-devtools-mcp/chrome-profile"
    rm -rf "$profile"
    mkdir -p "$profile/Default/Cache" "$profile/Default/Service Worker/CacheStorage"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$2"; }
clean_service_worker_cache() { echo "UNEXPECTED_SWC"; }
clean_chrome_devtools_mcp_caches
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SWC"* ]] || return 1
    [[ "$output" != *"process state unknown"* ]]
}

@test "clean_chrome_devtools_mcp_caches recognizes root-level cache candidates" {
    profile="$HOME/.cache/chrome-devtools-mcp/chrome-profile"
    rm -rf "$profile"
    mkdir -p "$profile/extensions_crx_cache"
    touch "$profile/extensions_crx_cache/candidate"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
clean_service_worker_cache() { :; }
clean_chrome_devtools_mcp_caches
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"SAFE_CLEAN:Chrome DevTools MCP extension cache|$profile/extensions_crx_cache/candidate"* ]]
}

@test "clean_playwright_mcp_caches cleans idle profile cache leaves and keeps sign-ins" {
    root="$HOME/Library/Caches/ms-playwright-mcp"
    rm -rf "$root"
    for name in mcp-chrome-idle mcp-chrome-busy; do
        mkdir -p "$root/$name/Default/Cache" "$root/$name/Default/Code Cache" \
            "$root/$name/Default/GPUCache" "$root/$name/Default/Local Storage/leveldb"
        touch "$root/$name/Default/Cache/data" "$root/$name/Default/Code Cache/data" \
            "$root/$name/Default/GPUCache/data" "$root/$name/Default/Cookies" \
            "$root/$name/Default/Local Storage/leveldb/state" "$root/$name/Local State"
    done

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
# Only the busy profile has a Chrome started on it.
pgrep() { [[ "$2" == *"mcp-chrome-busy"* ]]; }
mole_defer_cleanup_family() { echo "DEFER:$1"; }
safe_clean() { echo "SAFE_CLEAN:${*: -1}|$*"; }
clean_playwright_mcp_caches
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SAFE_CLEAN:Playwright MCP cache|"*"$root/mcp-chrome-idle/Default/Cache/data"* ]] || return 1
    [[ "$output" == *"$root/mcp-chrome-idle/Default/Code Cache/data"* ]] || return 1
    [[ "$output" == *"$root/mcp-chrome-idle/Default/GPUCache/data"* ]] || return 1
    [[ $(grep -c "SAFE_CLEAN:" <<< "$output") -eq 1 ]] || return 1
    [[ "$output" == *"DEFER:Playwright MCP"* ]] || return 1
    [[ "$output" != *"mcp-chrome-busy/Default"* ]] || return 1
    [[ "$output" != *"Cookies"* ]] || return 1
    [[ "$output" != *"Local Storage"* ]] || return 1
    [[ "$output" != *"Local State"* ]]
}

@test "clean_playwright_mcp_caches keeps a profile whose SingletonLock names a live pid" {
    root="$HOME/Library/Caches/ms-playwright-mcp"
    rm -rf "$root"
    mkdir -p "$root/mcp-chrome-locked/Default/Cache"
    touch "$root/mcp-chrome-locked/Default/Cache/data"
    ln -s "host-$$" "$root/mcp-chrome-locked/SingletonLock"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 1; }
mole_defer_cleanup_family() { echo "DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$1"; }
clean_playwright_mcp_caches
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"DEFER:Playwright MCP"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]]
}

@test "clean_playwright_mcp_caches asks again before deleting and defers a profile that started" {
    root="$HOME/Library/Caches/ms-playwright-mcp"
    rm -rf "$root"
    mkdir -p "$root/mcp-chrome-late/Default/Cache"
    touch "$root/mcp-chrome-late/Default/Cache/data"
    calls="$HOME/pw-mcp-pgrep-calls"
    rm -f "$calls"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" CALLS="$calls" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
# Idle during the scan, then a Chrome starts on the profile.
pgrep() {
    echo call >> "$CALLS"
    [[ $(wc -l < "$CALLS") -gt 1 ]]
}
mole_defer_cleanup_family() { echo "DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$*"; }
clean_playwright_mcp_caches
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"DEFER:Playwright MCP"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]]
}

@test "clean_playwright_mcp_caches asks only for the owning profile before each delete" {
    root="$HOME/Library/Caches/ms-playwright-mcp"
    rm -rf "$root"
    for name in mcp-chrome-a mcp-chrome-b mcp-chrome-c; do
        mkdir -p "$root/$name/Default/Cache"
        touch "$root/$name/Default/Cache/one" "$root/$name/Default/Cache/two"
    done
    calls="$HOME/pw-mcp-pgrep-calls"
    rm -f "$calls"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" CALLS="$calls" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { echo "$2" >> "$CALLS"; return 1; }
safe_clean_guarded() {
    local guard="$1" path
    shift
    for path in "${@:1:$#-1}"; do
        : > "$CALLS"
        "$guard" "$path" || return 75
        echo "ALLOW:$path|$(wc -l < "$CALLS" | tr -d ' ')|$(cat "$CALLS")"
    done
}
clean_playwright_mcp_caches
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ $(grep -c "^ALLOW:" <<< "$output") -eq 6 ]] || { echo "$output"; return 1; }
    for name in mcp-chrome-a mcp-chrome-b mcp-chrome-c; do
        [[ $(grep -c "^ALLOW:.*/$name/Default/Cache/.*|1|.*/$name(" <<< "$output") -eq 2 ]] || { echo "$output"; return 1; }
    done
}

@test "clean_playwright_mcp_caches stops at a profile that started after the scan" {
    root="$HOME/Library/Caches/ms-playwright-mcp"
    rm -rf "$root"
    for name in mcp-chrome-a mcp-chrome-b; do
        mkdir -p "$root/$name/Default/Cache"
        touch "$root/$name/Default/Cache/data"
    done

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
STARTED=false
pgrep() { [[ "$STARTED" == "true" && "$2" == *"mcp-chrome-b"* ]]; }
mole_defer_cleanup_family() { echo "DEFER:$1"; }
safe_clean_guarded() {
    local guard="$1" path
    shift
    STARTED=true
    for path in "${@:1:$#-1}"; do
        "$guard" "$path" || return 75
        echo "ALLOW:$path"
    done
}
clean_playwright_mcp_caches
rc=0
_MOLE_PLAYWRIGHT_MCP_PROFILES=("$HOME/Library/Caches/ms-playwright-mcp/mcp-chrome-b")
_MOLE_DEV_GUARDED_PATH="$HOME/Library/Caches/ms-playwright-mcp/mcp-chrome-a/Default/Cache/data" \
    playwright_mcp_profiles_process_state || rc=$?
echo "UNLISTED:$rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"ALLOW:$root/mcp-chrome-a/Default/Cache/data"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"ALLOW:$root/mcp-chrome-b/"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"DEFER:Playwright MCP"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"UNLISTED:2"* ]] || { echo "$output"; return 1; }
}

@test "clean_playwright_mcp_caches refuses linked profiles and cache leaves" {
    root="$HOME/Library/Caches/ms-playwright-mcp"
    outside="$HOME/pw-mcp-outside"
    rm -rf "$root" "$outside"
    mkdir -p "$outside/Default/Cache" "$outside/Cache" "$root/mcp-chrome-leaf/Default"
    touch "$outside/Default/Cache/external" "$outside/Cache/external"
    ln -s "$outside" "$root/mcp-chrome-linked"
    ln -s "$outside/Cache" "$root/mcp-chrome-leaf/Default/Cache"
    mkdir -p "$root/mcp-chrome-default/"
    ln -s "$outside/Default" "$root/mcp-chrome-default/Default"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
pgrep() { return 1; }
safe_clean() { echo "UNEXPECTED_CLEAN:$1"; }
clean_playwright_mcp_caches
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"UNEXPECTED_CLEAN"* ]] || { echo "$output"; return 1; }
    [[ -f "$outside/Default/Cache/external" && -f "$outside/Cache/external" ]]
}

@test "report_agent_worktree_candidates reports large worktree containers as review only" {
    mkdir -p "$HOME/code/proj/.claude/worktrees/wt-one"
    echo "data" > "$HOME/code/proj/.claude/worktrees/wt-one/file"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { echo "2097152"; }
report_agent_worktree_candidates
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"AI agent worktrees"* ]] || return 1
    [[ "$output" == *"GB"* ]] || return 1
    [[ "$output" == *".claude/worktrees"* ]] || return 1
    # Report only: the worktree must still exist afterwards.
    [ -d "$HOME/code/proj/.claude/worktrees/wt-one" ]
}

@test "report_agent_worktree_candidates stays silent below the 1GB bar" {
    mkdir -p "$HOME/code/proj/.claude/worktrees/wt-one"
    echo "data" > "$HOME/code/proj/.claude/worktrees/wt-one/file"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { echo "512000"; }
report_agent_worktree_candidates
EOF

    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# Each case below gets its own HOME: they assert exact row counts, and the
# shared file HOME already holds other worktree fixtures.
_worktree_hint_run() {
    run env HOME="$1" PROJECT_ROOT="$PROJECT_ROOT" MOLE_CURRENT_COMMAND=clean \
        SIZE_STUB_RC="${2:-0}" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() {
    [[ "$SIZE_STUB_RC" == "0" ]] || return "$SIZE_STUB_RC"
    echo "2097152"
}
rc=0
report_agent_worktree_candidates || rc=$?
printf 'RC=%s CANCEL=%s\n' "$rc" "${MOLE_CLEAN_CANCEL_STATUS:-none}"
EOF
}

@test "report_agent_worktree_candidates reports a case-variant root once" {
    local test_home="$HOME/wt-case-home"
    mkdir -p "$test_home/code/proj/.claude/worktrees/wt-one"
    # ~/Code only aliases ~/code on a case-insensitive volume.
    [[ -d "$test_home/Code" ]] || skip "case-sensitive filesystem"

    _worktree_hint_run "$test_home"

    [ "$status" -eq 0 ] || return 1
    local rows
    rows=$(grep -c "AI agent worktrees" <<< "$output" || true)
    [ "$rows" -eq 1 ]
}

@test "report_agent_worktree_candidates reports a container once when one root links into another" {
    local test_home="$HOME/wt-link-home"
    mkdir -p "$test_home/code/sub/proj/.claude/worktrees/wt-one"
    ln -s "$test_home/code/sub" "$test_home/dev"

    _worktree_hint_run "$test_home"

    [ "$status" -eq 0 ] || return 1
    local rows
    rows=$(grep -c "AI agent worktrees" <<< "$output" || true)
    [ "$rows" -eq 1 ]
}

@test "report_agent_worktree_candidates reports the Codex worktree container" {
    local test_home="$HOME/wt-codex-home"
    mkdir -p "$test_home/.codex/worktrees/topic/repo"
    echo "data" > "$test_home/.codex/worktrees/topic/repo/file"

    _worktree_hint_run "$test_home"

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"AI agent worktrees"*".codex/worktrees"* ]] || return 1
    # Report only: the worktree must still exist afterwards.
    [ -f "$test_home/.codex/worktrees/topic/repo/file" ]
}

@test "report_agent_worktree_candidates reports the T3 Code worktree container" {
    local test_home="$HOME/wt-t3-home"
    mkdir -p "$test_home/.t3/worktrees/project/topic"
    echo "data" > "$test_home/.t3/worktrees/project/topic/file"

    _worktree_hint_run "$test_home"

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"AI agent worktrees"*".t3/worktrees"* ]] || return 1
    [[ "$output" == *"T3 Code"* ]] || return 1
    # Report only: the worktree must still exist afterwards.
    [ -f "$test_home/.t3/worktrees/project/topic/file" ]
}

@test "agent checkout roots show the owning app once and leave each checkout alone" {
    local h="$HOME/wt-checkouts" root owner
    for root in .cursor/worktrees .local/share/opencode/worktree .superset/worktrees .paradev/worktrees; do
        mkdir -p "$h/$root/project/topic"
        touch "$h/$root/project/topic/local.txt"
    done

    _worktree_hint_run "$h"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    for owner in Cursor OpenCode Superset Paradev; do
        [[ "$output" == *"$owner"* ]] || { echo "$output"; return 1; }
    done
    [ "$(grep -c 'AI agent worktrees' <<< "$output")" -eq 4 ] || return 1
    for root in .cursor/worktrees .local/share/opencode/worktree .superset/worktrees .paradev/worktrees; do
        [ -f "$h/$root/project/topic/local.txt" ] || return 1
    done
}

@test "agent_worktree_containers adds the repositories Claude Code and Codex record" {
    local h="$HOME/wt-records-home"
    # Recorded repositories outside every project root, each with its own containers.
    mkdir -p "$h/work/app/.git" "$h/work/app/sub" "$h/work/app/.claude/worktrees/a" "$h/work/app/.codex/worktrees/b"
    mkdir -p "$h/clients/tool/.git" "$h/clients/tool/.codex/worktrees/c"
    mkdir -p "$h/threads/svc/.git" "$h/threads/svc/.claude/worktrees/d"
    mkdir -p "$h/doubled/repo/.git" "$h/doubled/repo/.claude/worktrees/e"
    # Never looked at: a consent folder, Library, a dot folder, a link, a worktree's own .git file, a linked .claude.
    mkdir -p "$h/Documents/secret/.git" "$h/Documents/secret/.claude/worktrees/x"
    mkdir -p "$h/Library/proj/.git" "$h/Library/proj/.claude/worktrees/x"
    mkdir -p "$h/.hidden/proj/.git" "$h/.hidden/proj/.claude/worktrees/x"
    mkdir -p "$h/real/linked/.git" "$h/real/linked/.claude/worktrees/x"
    ln -s "$h/real/linked" "$h/viaLink"
    mkdir -p "$h/sub/wt/.claude/worktrees/x"
    printf 'gitdir: /elsewhere\n' > "$h/sub/wt/.git"
    mkdir -p "$h/shadow/repo/.git" "$h/elsewhere-claude/worktrees/x"
    ln -s "$h/elsewhere-claude" "$h/shadow/repo/.claude"

    cat > "$h/.claude.json" << JSON
{"numStartups": null, "projects": {
  "$h/work/app/sub": {"allowedTools": []},
  "$h/work/app/.claude/worktrees/a/src": {},
  "$h/WORK/app": {},
  "$h//doubled/repo": {},
  "$h/Documents/secret": {},
  "$h/Library/proj": {},
  "$h/.hidden/proj": {},
  "$h/viaLink": {},
  "$h/sub/wt": {},
  "$h/shadow/repo": {},
  "$h/../escape": {},
  "/tmp/outside": {}
}}
JSON
    mkdir -p "$h/.codex"
    printf '[projects."%s"]\ntrust_level = "trusted"\n\n[projects.%s]\n' "$h/clients/tool" "unquoted" > "$h/.codex/config.toml"
    /usr/bin/sqlite3 "$h/.codex/state_2.sqlite" "CREATE TABLE threads(cwd TEXT); INSERT INTO threads VALUES('$h/nowhere');"
    /usr/bin/sqlite3 "$h/.codex/state_10.sqlite" "CREATE TABLE threads(cwd TEXT); INSERT INTO threads VALUES('$h/threads/svc'),('$h/threads/svc');"

    run env HOME="$h" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
tr() { printf 'tr\n' >> "$HOME/tr.trace"; command tr "$@"; }
agent_worktree_containers | command tr '\0' '\n'
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local physical
    physical=$(cd "$h" && /bin/pwd -P)
    local listed
    listed=$(printf '%s\n' "$output" | sed -e "s#^$physical/##" -e "s#^$h/##" | sort)
    local expected
    expected=$(printf '%s\n' clients/tool/.codex/worktrees doubled/repo/.claude/worktrees threads/svc/.claude/worktrees work/app/.claude/worktrees work/app/.codex/worktrees | sort)
    [[ "$listed" == "$expected" ]] || { echo "listed:"; echo "$listed"; return 1; }
    # Agents record thousands of folders: only the one with a repeated slash runs tr.
    [[ "$(cat "$h/tr.trace")" == "tr" ]] || { echo "tr runs: $(wc -l < "$h/tr.trace")"; return 1; }
}

@test "agent_worktree_containers cuts a recorded worktree path only below HOME" {
    # HOME itself sits inside a worktree container, as a checkout's test HOME does.
    local h="$HOME/outer/.claude/worktrees/w/home"
    mkdir -p "$h/work/app/.git" "$h/work/app/.claude/worktrees/a/src"
    printf '{"projects": {"%s/work/app/.claude/worktrees/a/src": {}}}' "$h" > "$h/.claude.json"

    run env HOME="$h" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
agent_worktree_containers | tr '\0' '\n'
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local physical
    physical=$(cd "$h" && /bin/pwd -P)
    [[ "$output" == "$physical/work/app/.claude/worktrees" || "$output" == "$h/work/app/.claude/worktrees" ]] || { echo "listed: $output"; return 1; }
}

@test "report_agent_worktree_candidates skips a row on a size timeout without cancelling clean" {
    local test_home="$HOME/wt-timeout-home"
    mkdir -p "$test_home/code/proj/.claude/worktrees/wt-one"

    _worktree_hint_run "$test_home" 124

    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"AI agent worktrees"* ]] || return 1
    [[ "$output" == *"RC=0 CANCEL=none"* ]]
}

@test "report_agent_worktree_candidates keeps a size signal sticky" {
    local test_home="$HOME/wt-signal-home"
    mkdir -p "$test_home/code/proj/.claude/worktrees/wt-one"

    _worktree_hint_run "$test_home" 130

    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"AI agent worktrees"* ]] || return 1
    [[ "$output" == *"RC=130 CANCEL=130"* ]]
}

_codex_version_plist() {
	mkdir -p "$(dirname "$1")"
	local bundle_id="${3:-com.openai.codex}"
	cat > "$1" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>$bundle_id</string><key>CFBundleVersion</key><string>$2</string></dict></plist>
PLIST
}

@test "codex staging removes a superseded staged build regardless of age (#1359)" {
	local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
	rm -rf "$staging_root"
	mkdir -p "$staging_root/superseded/Codex.app/Contents" "$staging_root/pending/Codex.app/Contents"
	_codex_version_plist "$staging_root/superseded/Codex.app/Contents/Info.plist" "5628"
	_codex_version_plist "$staging_root/pending/Codex.app/Contents/Info.plist" "5900"
	# The pending entry is ancient; version must protect it anyway.
	touch -t 202001010000 "$staging_root/pending"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { return 1; }
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
_codex_installed_build_version() { echo "5848"; }
clean_codex_desktop_staging
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"SAFE_CLEAN:Codex Desktop stale update staging|"*"/superseded"* ]] || return 1
	[[ "$output" != *"/pending"* ]] || return 1
}

@test "codex staging removes an equal staged build and keeps invalid metadata on the age rule" {
	local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
	rm -rf "$staging_root"
	mkdir -p "$staging_root/equal/Codex.app/Contents" \
		"$staging_root/badmeta-old/Codex.app/Contents" \
		"$staging_root/badmeta-fresh/Codex.app/Contents"
	_codex_version_plist "$staging_root/equal/Codex.app/Contents/Info.plist" "5848"
	_codex_version_plist "$staging_root/badmeta-old/Codex.app/Contents/Info.plist" "not-a-number"
	_codex_version_plist "$staging_root/badmeta-fresh/Codex.app/Contents/Info.plist" "also.bad"
	touch -t 202001010000 "$staging_root/badmeta-old"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { return 1; }
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
_codex_installed_build_version() { echo "5848"; }
clean_codex_desktop_staging
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"/equal"* ]] || return 1
	[[ "$output" == *"/badmeta-old"* ]] || return 1
	[[ "$output" != *"/badmeta-fresh"* ]] || return 1
}

@test "codex staging keeps the age rule when the installed build is unknown" {
	local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
	rm -rf "$staging_root"
	mkdir -p "$staging_root/versioned-fresh/Codex.app/Contents"
	_codex_version_plist "$staging_root/versioned-fresh/Codex.app/Contents/Info.plist" "1"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { return 1; }
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
_codex_installed_build_version() { return 1; }
clean_codex_desktop_staging
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"SAFE_CLEAN:"* ]] || return 1
}

@test "codex staging refuses version supersession for a foreign staged bundle id" {
	# A lower version number on a DIFFERENT app proves nothing about
	# Codex's staging; identity gates the comparison, so the entry falls
	# back to the age rule and a fresh one stays.
	local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
	rm -rf "$staging_root"
	mkdir -p "$staging_root/foreign/Other.app/Contents"
	_codex_version_plist "$staging_root/foreign/Other.app/Contents/Info.plist" "1" "com.example.other"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { return 1; }
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
_codex_installed_build_version() { echo "5848"; }
clean_codex_desktop_staging
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"SAFE_CLEAN:"* ]] || return 1
}

@test "codex installed-version resolution fails on two copies that disagree" {
	# Both copies share the one staging cache, so a staged build may be the
	# pending update for either. Disagreeing installed versions make
	# ownership ambiguous and must resolve to the age rule, never to the
	# first copy found.
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
mdfind() { return 1; }
_codex_app_build_version() {
    case "$1" in
        "/Applications/Codex.app") echo "5900" ;;
        "$HOME/Applications/Codex.app") echo "5800" ;;
        *) return 1 ;;
    esac
}
mkdir -p "/tmp/nonexistent-guard" 2>/dev/null || true
if _codex_installed_build_version; then
    echo "RESOLVED_DESPITE_CONFLICT"
else
    echo "AMBIGUOUS_FALLS_BACK"
fi
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"AMBIGUOUS_FALLS_BACK"* ]] || return 1
	[[ "$output" != *"RESOLVED_DESPITE_CONFLICT"* ]] || return 1
}

@test "codex resolution treats a failed mdfind as unanswered, not as no-other-copies" {
	# A timed-out or failed mdfind may be hiding an unindexed extra copy
	# whose pending update is the staged build under judgment. Resolution
	# must fail (age rule), even when a fixed-path copy reads cleanly; a
	# clean rc 0 with no rows is the only valid "no other copies".
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() {
    shift
    # Only the synthetic HOME install belongs to this fixture.
    if [[ "$1" == "/usr/libexec/PlistBuddy" && "${4:-}" == "/Applications/Codex.app/Contents/Info.plist" ]]; then
        return 1
    fi
    "$@"
}
mkdir -p "$HOME/Applications/Codex.app/Contents"
cat > "$HOME/Applications/Codex.app/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.openai.codex</string><key>CFBundleVersion</key><string>5800</string></dict></plist>
PLIST
mdfind() { return 2; }
if _codex_installed_build_version; then
    echo "RESOLVED_DESPITE_MDFIND_FAILURE"
fi
mdfind() { return 0; }
resolved=$(_codex_installed_build_version) || { echo "CLEAN_EMPTY_FAILED"; exit 1; }
echo "CLEAN_EMPTY_RESOLVED=$resolved"
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"RESOLVED_DESPITE_MDFIND_FAILURE"* ]] || return 1
	[[ "$output" == *"CLEAN_EMPTY_RESOLVED=5800"* ]] || return 1
}

@test "codex supersession boundary re-verifies the installed set before deleting" {
	# The scan snapshot is not enough: a copy installed or swapped after
	# the scan (an older one whose pending update is exactly this staged
	# build) must void the supersession at the deletion boundary.
	local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
	rm -rf "$staging_root"
	mkdir -p "$staging_root/entry/Codex.app/Contents"
	_codex_version_plist "$staging_root/entry/Codex.app/Contents/Info.plist" "5628"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
_MOLE_CODEX_STAGING_ROOT="$staging_root"
_MOLE_CODEX_STAGING_ENTRY="$staging_root/entry"
_MOLE_CODEX_STAGING_MODE="superseded"
_MOLE_CODEX_INSTALLED_BUILD="5848"

_codex_installed_build_version() { echo "5900"; }
if _codex_staging_entry_is_still_stale; then
    echo "STALE_DESPITE_CHANGED_INSTALL"
fi
_codex_installed_build_version() { return 1; }
if _codex_staging_entry_is_still_stale; then
    echo "STALE_DESPITE_AMBIGUOUS_INSTALL"
fi
_codex_installed_build_version() { echo "5848"; }
if _codex_staging_entry_is_still_stale; then
    echo "STALE_WITH_STABLE_INSTALL"
fi
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" != *"STALE_DESPITE_CHANGED_INSTALL"* ]] || return 1
	[[ "$output" != *"STALE_DESPITE_AMBIGUOUS_INSTALL"* ]] || return 1
	[[ "$output" == *"STALE_WITH_STABLE_INSTALL"* ]] || return 1
}

@test "clean_codex_crashpad_pending removes only stale direct pending files (#1490)" {
    local case_home="$HOME/codex-crashpad-basic"
    local crashpad="$case_home/Library/Application Support/Codex/Crashpad"
    mkdir -p "$crashpad/pending/nested" "$crashpad/new" "$crashpad/completed" "$crashpad/attachments"
    touch "$crashpad/pending/stale.dmp" "$crashpad/pending/fresh.dmp" \
        "$crashpad/pending/nested/keep.dmp" "$crashpad/new/queued.dmp" \
        "$crashpad/completed/done.dmp" "$crashpad/settings.dat"
    touch -t 202001010000 "$crashpad/pending/stale.dmp" "$crashpad/pending/nested" \
        "$crashpad/pending/nested/keep.dmp" "$crashpad/new/queued.dmp" \
        "$crashpad/completed/done.dmp" "$crashpad/settings.dat"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { return 1; }
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { echo 4; }
safe_remove() { echo "SAFE_REMOVE:$1"; }
note_activity() { :; }
clean_codex_crashpad_pending
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"SAFE_REMOVE:$crashpad/pending/stale.dmp"* ]] || return 1
    [[ "$output" != *"fresh.dmp"* ]] || return 1
    [[ "$output" != *"nested"* ]] || return 1
    [[ "$output" != *"/new/"* ]] || return 1
    [[ "$output" != *"/completed/"* ]] || return 1
    [[ "$output" != *"settings.dat"* ]] || return 1
    [[ "$output" == *"Cleaned 1 stale Codex crash reports"* ]]
}

@test "clean_codex_crashpad_pending defers while Codex or its crash handler runs" {
    local case_home="$HOME/codex-crashpad-running"
    local pending="$case_home/Library/Application Support/Codex/Crashpad/pending"
    mkdir -p "$pending"
    touch "$pending/stale.dmp"
    touch -t 202001010000 "$pending/stale.dmp"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { [[ "$*" == *"-x Codex"* ]] && return 0; return 1; }
mole_defer_cleanup_family() { echo "DEFERRED:$1"; }
safe_remove() { echo "UNEXPECTED_DELETE:$1"; }
note_activity() { :; }
clean_codex_crashpad_pending
echo "---handler---"
pgrep() { [[ "$*" == *"Application Support/Codex/Crashpad"* ]] && return 0; return 1; }
clean_codex_crashpad_pending
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DELETE"* ]] || return 1
    [[ "${output%%---handler---*}" == *"DEFERRED:Codex"* ]] || return 1
    [[ "${output##*---handler---}" == *"DEFERRED:Codex"* ]] || return 1
    [[ -f "$pending/stale.dmp" ]]
}

@test "clean_codex_crashpad_pending fails closed on unknown probe states" {
    local case_home="$HOME/codex-crashpad-unknown"
    local pending="$case_home/Library/Application Support/Codex/Crashpad/pending"
    mkdir -p "$pending"
    touch "$pending/stale.dmp"
    touch -t 202001010000 "$pending/stale.dmp"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
command() { if [[ "$1" == "-v" && "$2" == "pgrep" ]]; then return 1; fi; builtin command "$@"; }
safe_remove() { echo "UNEXPECTED_DELETE:$1"; }
note_activity() { :; }
clean_codex_crashpad_pending
echo "---open-files---"
unset -f command
pgrep() { return 1; }
codex_sparkle_staging_has_open_files() { return 0; }
clean_codex_crashpad_pending
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DELETE"* ]] || return 1
    [[ "${output%%---open-files---*}" == *"skipped (process state unknown)"* ]] || return 1
    [[ "${output##*---open-files---}" == *"skipped (reports in use)"* ]] || return 1
    [[ -f "$pending/stale.dmp" ]]
}

@test "clean_codex_crashpad_pending rejects a symlinked pending ancestor" {
    local case_home="$HOME/codex-crashpad-ancestor-link"
    local crashpad="$case_home/Library/Application Support/Codex/Crashpad"
    local outside="$case_home/Documents/CrashpadVictim"
    mkdir -p "$crashpad" "$outside/pending"
    touch "$outside/pending/OUTSIDE_SENTINEL.dmp"
    touch -t 202001010000 "$outside/pending/OUTSIDE_SENTINEL.dmp"
    ln -s "$outside/pending" "$crashpad/pending"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 1; }
safe_remove() { echo "UNEXPECTED_DELETE:$1"; }
note_activity() { :; }
clean_codex_crashpad_pending
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DELETE"* ]] || return 1
    [[ -f "$outside/pending/OUTSIDE_SENTINEL.dmp" ]]
}

@test "should_protect_path opens exactly the crashpad pending file level (#1490)" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
base="$HOME/Library/Application Support/Codex"
should_protect_path "$base/Crashpad/pending/report.dmp" && exit 1
should_protect_path "$base/Crashpad/pending" || exit 1
should_protect_path "$base/Crashpad/pending/deeper/report.dmp" || exit 1
should_protect_path "$base/Crashpad" || exit 1
should_protect_path "$base/Crashpad/new/queued.dmp" || exit 1
should_protect_path "$base/Crashpad/settings.dat" || exit 1
should_protect_path "$base/sessions/session.json" || exit 1
echo "PROTECTION_SHAPE_OK"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"PROTECTION_SHAPE_OK"* ]]
}

@test "clean_tool_cache keeps ordinary owner failures quiet without claiming success" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
activities=0
note_activity() { activities=$((activities + 1)); }
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
clean_tool_cache "ok cache" "" true
clean_tool_cache "failing cache" "" false
owner_timeout() { return 124; }
clean_tool_cache "slow cache" "" owner_timeout
printf 'ACTIVITIES=%s\n' "$activities"
printf 'CANCEL=%s\n' "${MOLE_CLEAN_CANCEL_STATUS:-0}"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"ok cache"* ]] || return 1
    [[ "$output" != *"failing cache"* ]] || return 1
    [[ "$output" != *"slow cache"* ]] || return 1
    [[ "$output" == *"ACTIVITIES=1"* ]] || return 1
    [[ "$output" == *"CANCEL=0"* ]] || return 1
    grep -qF "WARNING: slow cache timed out and was skipped: owner_timeout" \
        "$HOME/Library/Logs/mole/mole.log"
}

@test "clean_tool_cache logs owner cleanups and whitelist skips in operations.log" {
    local oplog_home="$HOME/tool-cache-oplog"
    mkdir -p "$oplog_home"
    run env HOME="$oplog_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
unset MO_NO_OPLOG
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
clean_tool_cache "ok cache" "$HOME/.cache/ok" true
clean_tool_cache "failing cache" "$HOME/.cache/failing" false
clean_tool_cache "noop cache" "$HOME/.cache/noop" :
is_path_whitelisted() { [[ "$1" == "$HOME/.cache/kept" ]]; }
clean_tool_cache "kept cache" "$HOME/.cache/kept" true
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local oplog="$oplog_home/Library/Logs/mole/operations.log"
    grep -Fq "[clean] REMOVED $oplog_home/.cache/ok (owner command: ok cache)" "$oplog" || { cat "$oplog"; return 1; }
    grep -Fq "[clean] SKIPPED $oplog_home/.cache/kept (whitelist)" "$oplog" || { cat "$oplog"; return 1; }
    ! grep -Fq ".cache/failing" "$oplog" || { cat "$oplog"; return 1; }
    ! grep -Fq ".cache/noop" "$oplog" || { cat "$oplog"; return 1; }
}

@test "clean_tool_cache treats non-signal high owner statuses as failures (#1695)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
note_activity() { echo ACTIVITY; }
debug_log() { echo "DEBUG:$*"; }
owner() { return "$owner_rc"; }
for owner_rc in 128 160 192 243 255; do
    _run_developer_cleanup_step clean_tool_cache "owner $owner_rc" "" owner
done
clean_tool_cache "later owner" "" true
printf 'CANCEL=%s\n' "$MOLE_CLEAN_CANCEL_STATUS"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"owner command exited 243"* ]] || return 1
    [[ "$output" == *"owner command exited 255"* ]] || return 1
    [[ "$output" == *"later owner"* ]] || return 1
    [[ "$output" == *"CANCEL=0"* ]] || return 1
    [ "$(printf '%s\n' "$output" | grep -c '^ACTIVITY$')" -eq 1 ]
}

@test "clean_tool_cache keeps valid signal statuses sticky (#1695)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
note_activity() { echo UNEXPECTED_ACTIVITY; }
debug_log() { echo "DEBUG:$*"; }
owner() { return "$owner_rc"; }
later() { echo UNEXPECTED_LATER; }
for owner_rc in 129 130 131 137 143 159; do
    MOLE_CLEAN_CANCEL_STATUS=0
    rc=0
    clean_tool_cache "signal owner" "" owner || rc=$?
    [[ "$rc" -eq "$owner_rc" && "$MOLE_CLEAN_CANCEL_STATUS" -eq "$owner_rc" ]] || exit 1
    clean_tool_cache "later owner" "" later || :
done
echo SIGNALS_PRESERVED
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SIGNALS_PRESERVED"* ]] || return 1
    [[ "$output" == *"signal owner: owner command interrupted (exit 130)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_"* ]]
}

@test "an interrupted owner command stops the next pnpm store before its probe or prune" {
    # Ctrl-C while `pnpm store prune` holds the terminal reaches only the
    # child. Whichever store runs first is interrupted; the other one must
    # not even be probed.
    local test_home="$HOME/pnpm-cancel-home"
    mkdir -p "$test_home/bin" "$test_home/.local/share/mise/installs/pnpm/10.34.5"
    local bin
    for bin in "$test_home/bin/pnpm" "$test_home/.local/share/mise/installs/pnpm/10.34.5/pnpm"; do
        cat > "$bin" <<'SCRIPT'
#!/bin/bash
marker="$HOME/first-prune-interrupted"
case "${1:-}" in
    --version)
        [[ -e "$marker" ]] && echo "SECOND-PROBE-RAN" >> "$HOME/trace"
        echo "10.34.5"
        exit 0
        ;;
    store)
        if [[ "${2:-}" == "path" ]]; then
            echo "$HOME/store-$(basename "$(dirname "$0")")"
            exit 0
        fi
        if [[ "${2:-}" == "prune" ]]; then
            if [[ -e "$marker" ]]; then
                echo "SECOND-OWNER-RAN" >> "$HOME/trace"
                exit 0
            fi
            touch "$marker"
            exit 130
        fi
        ;;
esac
exit 2
SCRIPT
        chmod +x "$bin"
    done

    run env HOME="$test_home" PATH="$test_home/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_CURRENT_COMMAND=clean /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
run_with_timeout() { shift; "$@"; }
pgrep() { return 1; }
is_path_whitelisted() { return 1; }
is_safe_pnpm_store_path() { [[ -n "$1" ]]; }
export -f pgrep
DRY_RUN=false
rc=0
clean_pnpm_stores || rc=$?
printf 'RC=%s CANCEL=%s\n' "$rc" "${MOLE_CLEAN_CANCEL_STATUS:-none}"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [ -e "$test_home/first-prune-interrupted" ] || return 1
    [[ "$output" == *"RC=130 CANCEL=130"* ]] || return 1
    [ ! -e "$test_home/trace" ]
}


@test "pip and mise owner interruptions stop later developer cleanup" {
    local tool code test_home
    for tool in pip3 mise; do
        for code in 130 143; do
            test_home="$HOME/owner-$tool-$code"
            mkdir -p "$test_home/bin"
            cat > "$test_home/bin/$tool" <<'SCRIPT'
#!/bin/bash
case "$*" in
    --version) echo test-version ;;
    'cache dir' | 'cache path') echo "$HOME/cache" ;;
    'cache purge' | 'cache clear') echo owner >> "$HOME/trace"; exit "$OWNER_RC" ;;
    *) exit 2 ;;
esac
SCRIPT
            chmod +x "$test_home/bin/$tool"
            run env HOME="$test_home" PATH="$test_home/bin:/usr/bin:/bin"                 PROJECT_ROOT="$PROJECT_ROOT" TOOL="$tool" OWNER_RC="$code"                 MOLE_CURRENT_COMMAND=clean /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
note_activity() { :; }
stop_section_spinner() { :; }
safe_clean() { echo later-sink >> "$HOME/trace"; }
clean_uv_cache() { :; }
clean_pyinstaller_bincache() { :; }
clean_conda_metadata_caches() { :; }
clean_dev_npm() { :; }
if [[ "$TOOL" == pip3 ]]; then
    clean_dev_go() { echo later-section >> "$HOME/trace"; return 143; }
else
    clean_dev_python() { :; }
    clean_dev_go() { :; }
fi
clean_dev_rust() { echo later-section >> "$HOME/trace"; return 143; }
clean_dev_automation_browsers() { echo later-section >> "$HOME/trace"; }
clean_dev_orphan_servers() { echo later-section >> "$HOME/trace"; }
rc=0
clean_developer_tools || rc=$?
printf 'RC=%s CANCEL=%s\n' "$rc" "${MOLE_CLEAN_CANCEL_STATUS:-0}"
EOF
            [ "$status" -eq 0 ] || { echo "$output"; return 1; }
            [[ "$output" == *"RC=$code CANCEL=$code"* ]] || { echo "$tool: $output"; return 1; }
            [[ "$(cat "$test_home/trace")" == owner ]] || { cat "$test_home/trace"; return 1; }
        done
    done
}

@test "clean_tool_cache honors pending cancellation before real and dry-run work" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
owner() { echo UNEXPECTED_OWNER; }
is_path_whitelisted() { echo UNEXPECTED_WHITELIST; return 1; }
for pending in 124 130; do
    for DRY_RUN in false true; do
        MOLE_CLEAN_CANCEL_STATUS="$pending"
        rc=0
        clean_tool_cache "pending cache" "$HOME/cache" owner || rc=$?
        [[ "$rc" == "$pending" ]] || exit 1
    done
done
echo PENDING_KEPT
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == PENDING_KEPT ]] || return 1
}

@test "mise owner failures never fall back to direct removal" {
    local code test_home
    for code in 0 1 124; do
        test_home="$HOME/mise-owner-$code"
        mkdir -p "$test_home/bin" "$test_home/cache/node"
        printf keep > "$test_home/cache/node/remote_versions-1.msgpack.z"
        cat > "$test_home/bin/mise" <<'SCRIPT'
#!/bin/bash
case "$*" in
    'cache path') echo "$HOME/cache" ;;
    'cache clear') echo owner > "$HOME/trace"; exit "$OWNER_RC" ;;
    *) exit 2 ;;
esac
SCRIPT
        chmod +x "$test_home/bin/mise"
        run env HOME="$test_home" PATH="$test_home/bin:/usr/bin:/bin"             PROJECT_ROOT="$PROJECT_ROOT" OWNER_RC="$code" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
note_activity() { :; }
safe_clean() { echo direct-removal >> "$HOME/trace"; }
clean_dev_mise
printf 'CANCEL=%s\n' "${MOLE_CLEAN_CANCEL_STATUS:-0}"
EOF
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$(cat "$test_home/trace")" == owner ]] || { cat "$test_home/trace"; return 1; }
        [[ "$output" == *"CANCEL=0"* ]] || return 1
    done
}

@test "Codex staging query timeout keeps the target without cancelling later cleanup (#1653)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
_MOLE_CODEX_STAGING_ROOT="$HOME/Library/Caches/com.openai.codex/staging"
mkdir -p "$_MOLE_CODEX_STAGING_ROOT"
target="$_MOLE_CODEX_STAGING_ROOT/payload"
printf 'keep' > "$target"
_codex_staging_entry_is_still_stale() { return 0; }
codex_desktop_process_state() { return 1; }
codex_sparkle_updater_running() { return 1; }
lsof() { return "$scripted_rc"; }
run_with_timeout() { shift; "$@"; }
MOLE_CURRENT_COMMAND=clean
for scripted_rc in 124 130 143; do
    MOLE_CLEAN_CANCEL_STATUS=0
    probe_rc=0
    codex_sparkle_staging_has_open_files "$_MOLE_CODEX_STAGING_ROOT" || probe_rc=$?
    guard_rc=0
    _codex_staging_delete_guard_allows || guard_rc=$?
    [[ $guard_rc -ne 0 ]] || safe_remove "$target" true 1
    next="$HOME/later-$scripted_rc.log"
    printf 'later' > "$next"
    next_rc=0
    safe_remove "$next" true 1 || next_rc=$?
    printf 'STATUS=%s PROBE=%s GUARD=%s CANCEL=%s NEXT=%s\n' "$scripted_rc" "$probe_rc" "$guard_rc" "$MOLE_CLEAN_CANCEL_STATUS" "$next_rc"
    [[ -f "$target" ]] || exit 1
    if [[ "$scripted_rc" == 124 ]]; then
        [[ $probe_rc -eq 2 && $guard_rc -ne 0 && $MOLE_CLEAN_CANCEL_STATUS -eq 0 && $next_rc -eq 0 && ! -e "$next" ]] || exit 1
    else
        [[ $probe_rc -eq $scripted_rc && $guard_rc -ne 0 && $MOLE_CLEAN_CANCEL_STATUS -eq $scripted_rc && $next_rc -eq $scripted_rc && -f "$next" ]] || exit 1
    fi
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "clean_dev_nix collects only unreachable store paths under a timeout" {
    local trace="$HOME/nix-real.trace"
    rm -f "$trace"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TRACE="$trace" MOLE_TIMEOUT_PKG_CLEANUP_SEC=77 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
is_path_whitelisted() { return 1; }
run_with_timeout() { printf 'TIMEOUT:%s:%s\n' "$1" "${*:2}" >> "$TRACE"; shift; "$@"; }
nix-store() { printf 'NIX_STORE:%s\n' "$*" >> "$TRACE"; }
nix-collect-garbage() { printf 'UNEXPECTED_GENERATION_DELETE:%s\n' "$*" >> "$TRACE"; return 1; }
clean_dev_nix
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'TIMEOUT:77:nix-store --gc' "$trace" || { cat "$trace"; return 1; }
    grep -qx 'NIX_STORE:--gc' "$trace" || return 1
    if grep -q 'UNEXPECTED_GENERATION_DELETE' "$trace"; then
        return 1
    fi
    [[ "$output" == *"Nix store garbage"* ]]
}

@test "clean_dev_nix dry run runs no Nix command" {
    local trace="$HOME/nix-dry.trace"
    rm -f "$trace"
    : > "$trace"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TRACE="$trace" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=true
is_path_whitelisted() { return 1; }
run_with_timeout() { printf 'TIMEOUT:%s\n' "$*" >> "$TRACE"; shift; "$@"; }
nix-store() { printf 'NIX_STORE:%s\n' "$*" >> "$TRACE"; }
nix-collect-garbage() { printf 'NIX_COLLECT_GARBAGE:%s\n' "$*" >> "$TRACE"; return 1; }
clean_dev_nix
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -s "$trace" ] || { cat "$trace"; return 1; }
    [[ "$output" == *"Nix store garbage · would clean"* ]]
}

@test "clean_dev_npm runs npm cache clean under the owner-command timeout" {
    local trace="$HOME/npm-owner.trace"
    rm -f "$trace"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TRACE="$trace" MOLE_TIMEOUT_PKG_CLEANUP_SEC=77 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
safe_clean() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
run_with_timeout() { printf 'TIMEOUT:%s:%s\n' "$1" "${*:2}" >> "$TRACE"; shift; "$@"; }
npm() {
    if [[ "$1" == "config" ]]; then
        echo "$HOME/.npm"
        return 0
    fi
    printf 'NPM:%s\n' "$*" >> "$TRACE"
}
clean_dev_npm
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'TIMEOUT:77:npm cache clean --force' "$trace" || { cat "$trace"; return 1; }
    grep -qx 'NPM:cache clean --force' "$trace"
}

@test "clean_dev_npm checks bun version under the quick-detect timeout" {
    local trace="$HOME/bun-version.trace"
    : > "$trace"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TRACE="$trace" MOLE_TIMEOUT_QUICK_DETECT_SEC=12 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_tool_cache() { :; }
safe_clean() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
clean_pnpm_stores() { return 0; }
clean_corepack_cache() { return 0; }
run_with_timeout() { printf 'TIMEOUT:%s:%s\n' "$1" "${*:2}" >> "$TRACE"; shift; "$@"; }
npm() { return 1; }
bun() {
    if [[ "$1" == "--version" ]]; then
        printf 'BUN:%s\n' "$*" >> "$TRACE"
        return 0
    fi
    return 1
}
export -f npm bun
clean_dev_npm
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'TIMEOUT:12:bun --version' "$trace" || { cat "$trace"; return 1; }
    grep -qx 'BUN:--version' "$trace"
}

@test "clean_dev_python checks pip3 cache dir once under the quick-detect timeout" {
    local trace="$HOME/pip3-cache-dir.trace"
    : > "$trace"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TRACE="$trace" MOLE_TIMEOUT_QUICK_DETECT_SEC=15 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
clean_tool_cache() { printf 'CLEAN:%s:%s\n' "$1" "$2" >> "$TRACE"; }
safe_clean() { :; }
clean_uv_cache() { return 0; }
clean_pyinstaller_bincache() { return 0; }
clean_conda_metadata_caches() { return 0; }
run_with_timeout() { printf 'TIMEOUT:%s:%s\n' "$1" "${*:2}" >> "$TRACE"; shift; "$@"; }
pip3() {
    printf 'PIP3:%s\n' "$*" >> "$TRACE"
    if [[ "$*" == "cache dir" ]]; then
        printf '%s/pip-cache\n' "$HOME"
        return 0
    fi
    return 1
}
export -f pip3
clean_dev_python
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'TIMEOUT:15:pip3 cache dir' "$trace" || { cat "$trace"; return 1; }
    grep -qx 'PIP3:cache dir' "$trace" || { cat "$trace"; return 1; }
    ! grep -q 'PIP3:--version' "$trace" || { cat "$trace"; return 1; }
    grep -qx "CLEAN:pip cache:$HOME/pip-cache" "$trace"
}

@test "clean_conda_metadata_caches probes conda info --json once without --version" {
    local trace="$HOME/conda-single-spawn.trace"
    : > "$trace"
    mkdir -p "$HOME/conda-pkgs"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TRACE="$trace" MOLE_TIMEOUT_QUICK_DETECT_SEC=15 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
WHITELIST_PATTERNS=()
clean_tool_cache() { printf 'CLEAN:%s:%s\n' "$1" "$2" >> "$TRACE"; }
run_with_timeout() { printf 'TIMEOUT:%s:%s\n' "$1" "${*:2}" >> "$TRACE"; shift; "$@"; }
conda() {
    printf 'CONDA:%s\n' "$*" >> "$TRACE"
    if [[ "$*" == "info --json" ]]; then
        printf '{"pkgs_dirs":["%s/conda-pkgs"]}\n' "$HOME"
        return 0
    fi
    return 1
}
export -f conda
clean_conda_metadata_caches
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'TIMEOUT:15:conda info --json' "$trace" || { cat "$trace"; return 1; }
    grep -qx 'CONDA:info --json' "$trace" || { cat "$trace"; return 1; }
    ! grep -q 'CONDA:--version' "$trace" || { cat "$trace"; return 1; }
    grep -qx "CLEAN:conda index/tarball/log caches:$HOME/conda-pkgs" "$trace"
}


@test "uv owner cleanup requires a confirmed cache root" {
    assert_owner_cleanup_requires_confirmed_root uv clean_uv_cache
}

# uv prunes by deleting everything in its folder that is not uv's.
make_uv_prune_stub() {
    mkdir -p "$HOME/uv-owner-bin"
    cat > "$HOME/uv-owner-bin/uv" <<'SCRIPT'
#!/bin/bash
root="${UV_CACHE_DIR:-$HOME/.cache/uv}"
if [[ -f uv.toml ]]; then root=$(sed -n 's/^cache-dir = "\(.*\)"$/\1/p' uv.toml); fi
if [[ "$1" == --cache-dir ]]; then
    root="$2"
    shift 2
fi
case "$*" in
    --version) exit 0 ;;
    'cache dir') printf '%s\n' "$root" ;;
    'cache prune')
        printf 'PRUNE:%s\n' "$root" >> "$TRACE"
        find "$root" -mindepth 1 -maxdepth 1 ! -name '*-v[0-9]' -exec rm -rf {} +
        ;;
    *) exit 97 ;;
esac
SCRIPT
    chmod +x "$HOME/uv-owner-bin/uv"
    cat > "$HOME/uv-owner-run.sh" <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
WHITELIST_PATTERNS=()
run_with_timeout() { shift; "$@"; }
clean_uv_cache
EOF
}

@test "uv cleanup never prunes the folder a project's uv.toml names" {
    make_uv_prune_stub
    mkdir -p "$HOME/uv-project" "$HOME/uv-project-data/photos" "$HOME/.cache/uv/wheels-v5"
    echo keep > "$HOME/uv-project-data/photos/a.jpg"
    printf 'cache-dir = "%s"\n' "$HOME/uv-project-data" > "$HOME/uv-project/uv.toml"
    : > "$HOME/uv-project.trace"
    cd "$HOME/uv-project"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$HOME/uv-owner-bin:$PATH" \
        TRACE="$HOME/uv-project.trace" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc "$HOME/uv-owner-run.sh"
    cd "$PROJECT_ROOT"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$HOME/uv-project-data/photos/a.jpg" ] || return 1
    [ "$(cat "$HOME/uv-project.trace")" = "PRUNE:$HOME/.cache/uv" ] || { cat "$HOME/uv-project.trace"; return 1; }
}

@test "uv cleanup leaves a configured cache folder that holds other files" {
    make_uv_prune_stub
    local shared="$HOME/uv-shared" entry
    for entry in notes.txt .hidden-notes photos wheels-v5.bak; do
        rm -rf "$shared"
        mkdir -p "$shared/wheels-v5" "$shared/$entry"
        : > "$HOME/uv-shared.trace"
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$HOME/uv-owner-bin:$PATH" UV_CACHE_DIR="$shared" \
            TRACE="$HOME/uv-shared.trace" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc "$HOME/uv-owner-run.sh"
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [ -e "$shared/$entry" ] || { echo "REMOVED:$entry"; return 1; }
        [ ! -s "$HOME/uv-shared.trace" ] || { echo "PRUNED:$entry"; return 1; }
    done

    rm -rf "$shared"
    mkdir -p "$shared/wheels-v5" "$shared/archive-v0" "$shared/.tmpAbc123"
    touch "$shared/CACHEDIR.TAG" "$shared/.gitignore" "$shared/.git" "$shared/.lock" "$shared/.DS_Store"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$HOME/uv-owner-bin:$PATH" UV_CACHE_DIR="$shared" \
        TRACE="$HOME/uv-shared.trace" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc "$HOME/uv-owner-run.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(cat "$HOME/uv-shared.trace")" = "PRUNE:$shared" ] || return 1
}

@test "uv cache prune gives up on a held cache lock before the owner timeout" {
    mkdir -p "$HOME/uv-lock-cache" "$HOME/uv-lock-bin"
    cat > "$HOME/uv-lock-bin/uv" <<'SCRIPT'
#!/bin/bash
case "$*" in
    --version) exit 0 ;;
    'cache dir') printf '%s\n' "$HOME/uv-lock-cache" ;;
    *' cache prune')
        printf 'LOCK_TIMEOUT:%s\n' "${UV_LOCK_TIMEOUT:-unset}" >> "$TRACE"
        exit 2
        ;;
    *) exit 97 ;;
esac
SCRIPT
    chmod +x "$HOME/uv-lock-bin/uv"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$HOME/uv-lock-bin:$PATH" \
        TRACE="$HOME/uv-lock.trace" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
WHITELIST_PATTERNS=()
run_with_timeout() { shift; "$@"; }
: > "$TRACE"
rc=0
clean_uv_cache || rc=$?
[[ "$rc" == 0 ]] || { echo "RC:$rc"; exit 1; }
lock_timeout=$(sed -n 's/^LOCK_TIMEOUT://p' "$TRACE")
[[ "$lock_timeout" =~ ^[0-9]+$ ]] || { echo "LOCK_TIMEOUT:$lock_timeout"; exit 1; }
[[ "$lock_timeout" -lt "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" ]] || { echo "LOCK_TIMEOUT:$lock_timeout"; exit 1; }
echo LOCK_BOUNDED
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *LOCK_BOUNDED* ]] || return 1
    [[ "$output" != *"uv cache"* ]] || return 1
}

@test "owner cache root validation propagates signals before any mutation" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
WHITELIST_PATTERNS=()
run_with_timeout() { shift; "$@"; }
validate_path_for_deletion() { return 130; }
owner_mutation() { echo MUTATED; }
conda() {
    case "$*" in
        --version) return 0 ;;
        'info --json') printf '{"pkgs_dirs":["%s/cache"]}\n' "$HOME" ;;
        *) owner_mutation ;;
    esac
}
rc=0
clean_tool_cache "fixture" "$HOME/cache" owner_mutation || rc=$?
[[ "$rc" == 130 ]] || exit 1
rc=0
clean_conda_metadata_caches || rc=$?
[[ "$rc" == 130 ]] || exit 1
echo SIGNALS_PRESERVED
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *SIGNALS_PRESERVED* && "$output" != *MUTATED* ]] || return 1
}

@test "owner cache physical resolution preserves interruption and ordinary failures" {
    mkdir -p "$HOME/resolution-cache" "$HOME/resolution-bin"
    cat > "$HOME/resolution-bin/uv" <<'SCRIPT'
#!/bin/bash
case "$*" in
    --version) exit 0 ;;
    'cache dir') printf '%s\n' "$HOME/resolution-cache" ;;
    *' cache prune') printf 'OWNER\n' >> "$TRACE" ;;
    *) exit 97 ;;
esac
SCRIPT
    cat > "$HOME/resolution-bin/path-probe" <<'SCRIPT'
#!/bin/bash
printf 'RESOLVE\n' >> "$TRACE"
case "$PROBE_STATE" in
    signal) kill -TERM "$$" ;;
    failure) exit 1 ;;
    success) exit 0 ;;
esac
SCRIPT
    chmod +x "$HOME/resolution-bin/uv" "$HOME/resolution-bin/path-probe"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$HOME/resolution-bin:$PATH" \
        TRACE="$HOME/resolution.trace" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
WHITELIST_PATTERNS=()
cd() {
    builtin cd "$@" || return $?
    if [[ "$PWD" == "$HOME/resolution-cache" && "$PROBE_AT" == cd ]]; then
        "$HOME/resolution-bin/path-probe" || return $?
    fi
}
pwd() {
    if [[ "$PWD" == "$HOME/resolution-cache" && "$PROBE_AT" == pwd ]]; then
        "$HOME/resolution-bin/path-probe" || return $?
    fi
    builtin pwd "$@"
}
for PROBE_AT in cd pwd; do
    for PROBE_STATE in signal failure success; do
        export PROBE_STATE
        : > "$TRACE"
        rc=0
        clean_uv_cache || rc=$?
        grep -qx RESOLVE "$TRACE" || exit 1
        if [[ "$PROBE_STATE" == signal ]]; then
            [[ "$rc" == 143 ]] || { echo "LOST_SIGNAL:$PROBE_AT:$rc"; exit 1; }
        else
            [[ "$rc" == 0 ]] || exit 1
        fi
        if [[ "$PROBE_STATE" == success ]]; then
            grep -qx OWNER "$TRACE" || exit 1
        elif grep -qx OWNER "$TRACE"; then
            echo "UNEXPECTED_OWNER:$PROBE_AT:$PROBE_STATE"
            exit 1
        fi
    done
done
echo RESOLUTION_GUARD_OK
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *RESOLUTION_GUARD_OK* ]] || return 1
}

@test "npm owner cleanup requires a confirmed cache root" {
    assert_owner_cleanup_requires_confirmed_root npm clean_dev_npm
}

@test "pip3 owner cleanup requires a confirmed cache root" {
    assert_owner_cleanup_requires_confirmed_root pip3 clean_dev_python
}

@test "mise owner cleanup requires a confirmed cache root" {
    assert_owner_cleanup_requires_confirmed_root mise clean_dev_mise
}

@test "conda owner cleanup protects every configured package cache root" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
note_activity() { :; }
mkdir -p "$HOME/conda-kept"
ln -s "$HOME/conda-kept" "$HOME/conda-alias"
conda() {
    case "$*" in
        --version) return 0 ;;
        'info --json')
            case "$probe_mode" in
                failed) return 1 ;;
                timeout) return 124 ;;
                signal) return 130 ;;
                malformed) echo '{' ;;
                missing) echo '{}' ;;
                empty) echo '{"pkgs_dirs":[]}' ;;
                itemtype) echo '{"pkgs_dirs":["/first",1]}' ;;
                newline) printf '{"pkgs_dirs":["/first\\n"]}\n' ;;
                single) printf '{"pkgs_dirs":["%s/first-cache"]}\n' "$HOME" ;;
                linked) printf '{"pkgs_dirs":["%s/first-cache","%s/conda-alias"]}\n' "$HOME" "$HOME" ;;
                state) printf '{"pkgs_dirs":["%s/first-cache","%s/.prometheus/data"]}\n' "$HOME" "$HOME" ;;
                wrongtype) echo '{"pkgs_dirs":"/unexpected"}' ;;
                relative) echo '{"pkgs_dirs":["/first","relative"]}' ;;
                *) printf '{"platform":"osx-arm64","active_prefix":null,"root_writable":true,"pkgs_dirs":["%s/first-cache","%s/custom-cache"],"envs":[]}\n' "$HOME" "$HOME" ;;
            esac ;;
        'clean --yes --index-cache --tarballs --logfiles') echo owner >> "$HOME/conda-root.trace" ;;
        *) return 1 ;;
    esac
}
for DRY_RUN in false true; do
    for probe_mode in protected state linked child failed timeout signal malformed missing empty itemtype newline wrongtype relative single known; do
        WHITELIST_PATTERNS=()
        [[ "$probe_mode" != protected ]] || WHITELIST_PATTERNS=("$HOME/custom-cache")
        [[ "$probe_mode" != child ]] || WHITELIST_PATTERNS=("$HOME/custom-cache/keep")
        [[ "$probe_mode" != linked ]] || WHITELIST_PATTERNS=("$HOME/conda-kept")
        : > "$HOME/conda-root.trace"
        rc=0
        clean_conda_metadata_caches || rc=$?
        if [[ "$probe_mode" == signal ]]; then
            [[ "$rc" == 130 ]] || exit 1
        else
            [[ "$rc" == 0 ]] || exit 1
        fi
        if [[ ( "$probe_mode" == known || "$probe_mode" == single ) && "$DRY_RUN" == false ]]; then
            [[ "$(cat "$HOME/conda-root.trace")" == owner ]] || exit 1
        else
            [[ ! -s "$HOME/conda-root.trace" ]] || { echo "UNEXPECTED:$probe_mode"; exit 1; }
        fi
    done
done
echo CONDA_ROOT_GUARD_OK
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *CONDA_ROOT_GUARD_OK* ]] || return 1
}

@test "micromamba owner cleanup validates every package cache root it reports" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
note_activity() { :; }
micromamba_process_state() { return 1; }
base="$HOME/mamba-roots"
mkdir -p "$base/bin" "$base/first-cache" "$base/kept"
ln -s "$base/kept" "$base/alias"
export MAMBA_EXE="$base/bin/micromamba" MAMBA_TEST_BASE="$base"
cat > "$MAMBA_EXE" <<'STUB'
#!/bin/bash
b="$MAMBA_TEST_BASE"
case "$*" in
    'info --json')
        case "$PROBE_MODE" in
            failed) exit 1 ;;
            timeout) exit 124 ;;
            signal) exit 130 ;;
            malformed) echo '{' ;;
            missing) echo '{}' ;;
            empty) echo '{"package cache":[]}' ;;
            itemtype) printf '{"package cache":["%s/first-cache",1]}\n' "$b" ;;
            newline) printf '{"package cache":["%s/first-cache\\n"]}\n' "$b" ;;
            wrongtype) printf '{"package cache":"%s/first-cache"}\n' "$b" ;;
            relative) printf '{"package cache":["%s/first-cache","relative"]}\n' "$b" ;;
            absent) printf '{"package cache":["%s/never-made","%s/also-never"]}\n' "$b" "$b" ;;
            linked) printf '{"package cache":["%s/first-cache","%s/alias"]}\n' "$b" "$b" ;;
            state) printf '{"package cache":["%s/first-cache","%s/.prometheus/data"]}\n' "$b" "$HOME" ;;
            single) printf '{"package cache":["%s/first-cache"]}\n' "$b" ;;
            *) printf '{"micromamba version":"2.9.0","package cache":["%s/never-made","%s/first-cache"]}\n' "$b" "$b" ;;
        esac ;;
    'clean --yes --index-cache --tarballs') echo owner >> "$b/owner.trace" ;;
    *) echo "unexpected: $*" >> "$b/owner.trace" ;;
esac
STUB
chmod +x "$MAMBA_EXE"
for DRY_RUN in false true; do
    for PROBE_MODE in protected child linked state failed timeout signal malformed missing empty itemtype newline wrongtype relative absent single known; do
        export PROBE_MODE
        WHITELIST_PATTERNS=()
        # The listed cache that does not exist yet is protected here: the
        # command would still clean (and create) it.
        [[ "$PROBE_MODE" != protected ]] || WHITELIST_PATTERNS=("$base/never-made")
        [[ "$PROBE_MODE" != child ]] || WHITELIST_PATTERNS=("$base/first-cache/keep")
        [[ "$PROBE_MODE" != linked ]] || WHITELIST_PATTERNS=("$base/kept")
        : > "$base/owner.trace"
        rc=0
        out=$(clean_micromamba_caches) || rc=$?
        if [[ "$PROBE_MODE" == protected ]]; then
            if [[ "$DRY_RUN" == true ]]; then
                [[ "$out" == *"micromamba index/tarball caches · would skip (whitelist)"* ]] || { echo "ROW:$out"; exit 1; }
            else
                [[ "$out" == *"micromamba index/tarball caches · skipped (whitelist)"* ]] || { echo "ROW:$out"; exit 1; }
            fi
        fi
        if [[ "$PROBE_MODE" == signal ]]; then
            [[ "$rc" == 130 ]] || { echo "RC:$PROBE_MODE:$rc"; exit 1; }
        else
            [[ "$rc" == 0 ]] || { echo "RC:$PROBE_MODE:$rc"; exit 1; }
        fi
        if [[ ( "$PROBE_MODE" == known || "$PROBE_MODE" == single ) && "$DRY_RUN" == false ]]; then
            [[ "$(cat "$base/owner.trace")" == owner ]] || { echo "MISSING:$PROBE_MODE"; exit 1; }
        else
            [[ ! -s "$base/owner.trace" ]] || { echo "UNEXPECTED:$PROBE_MODE:$DRY_RUN"; exit 1; }
        fi
    done
done
echo MICROMAMBA_ROOT_GUARD_OK
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *MICROMAMBA_ROOT_GUARD_OK* ]] || return 1
}

@test "micromamba is found through MAMBA_EXE, PATH and its default install folders" {
    run env HOME="$HOME/mamba-find" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
make_bin() {
    mkdir -p "${1%/*}"
    printf '#!/bin/bash\n' > "$1"
    chmod +x "$1"
}
found() { _micromamba_binary || echo none; }
unset MAMBA_EXE
echo "empty=$(found)"
make_bin "$HOME/micromamba/bin/micromamba"
echo "root=$(found)"
make_bin "$HOME/.local/bin/micromamba"
echo "local=$(found)"
make_bin "$HOME/path-bin/micromamba"
PATH="$HOME/path-bin:$PATH"
echo "path=$(found)"
make_bin "$HOME/exe/micromamba"
MAMBA_EXE="$HOME/exe/micromamba"
echo "exe=$(found)"
MAMBA_EXE="micromamba"
echo "relative_exe=$(found)"
printf 'not a program\n' > "$HOME/exe/plain"
MAMBA_EXE="$HOME/exe/plain"
echo "plain_exe=$(found)"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local h="$HOME/mamba-find"
    [[ "$output" == *"empty=none"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"root=$h/micromamba/bin/micromamba"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"local=$h/.local/bin/micromamba"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"path=$h/path-bin/micromamba"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"exe=$h/exe/micromamba"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"relative_exe=$h/path-bin/micromamba"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"plain_exe=$h/path-bin/micromamba"* ]] || { echo "$output"; return 1; }
}

@test "micromamba cleanup waits for a running micromamba and rechecks it at the command" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
run_with_timeout() { shift; "$@"; }
note_activity() { :; }
defer_cleanup_family() { echo "DEFER:$1"; }
base="$HOME/mamba-guard"
mkdir -p "$base/bin" "$base/pkgs"
export MAMBA_EXE="$base/bin/micromamba" MAMBA_TEST_BASE="$base"
cat > "$MAMBA_EXE" <<'STUB'
#!/bin/bash
case "$*" in
    'info --json') printf '{"package cache":["%s/pkgs"]}\n' "$MAMBA_TEST_BASE" ;;
    'clean --yes --index-cache --tarballs') echo owner >> "$MAMBA_TEST_BASE/owner.trace" ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$MAMBA_EXE"
# One state per line: the first answers the pre-check, the second the
# recheck at the command boundary.
micromamba_process_state() {
    local state
    state=$(/usr/bin/head -n 1 "$base/states")
    /usr/bin/sed -i '' 1d "$base/states"
    return "$state"
}
run_case() {
    local name="$1" states="$2"
    printf '%s\n' $states > "$base/states"
    : > "$base/owner.trace"
    echo "== $name"
    clean_micromamba_caches
    echo "owner=$(/usr/bin/wc -l < "$base/owner.trace" | /usr/bin/tr -d ' ')"
}
DRY_RUN=false
run_case running "0"
run_case unknown "2"
run_case started "1 0"
run_case idle "1 1"
DRY_RUN=true
run_case dryrun "1"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local block
    block=$(printf '%s\n' "$output" | sed -n '/^== running$/,/^owner=/p')
    [[ "$block" == *"DEFER:micromamba"* && "$block" == *"owner=0"* ]] || { echo "$output"; return 1; }
    block=$(printf '%s\n' "$output" | sed -n '/^== unknown$/,/^owner=/p')
    [[ "$block" == *"micromamba index/tarball caches · stopped (process state unknown)"* && "$block" == *"owner=0"* ]] || { echo "$output"; return 1; }
    block=$(printf '%s\n' "$output" | sed -n '/^== started$/,/^owner=/p')
    [[ "$block" == *"owner=0"* && "$block" != *"micromamba index/tarball caches"* ]] || { echo "$output"; return 1; }
    block=$(printf '%s\n' "$output" | sed -n '/^== idle$/,/^owner=/p')
    [[ "$block" == *"micromamba index/tarball caches"* && "$block" == *"owner=1"* ]] || { echo "$output"; return 1; }
    block=$(printf '%s\n' "$output" | sed -n '/^== dryrun$/,/^owner=/p')
    [[ "$block" == *"micromamba index/tarball caches · would clean"* && "$block" == *"owner=0"* ]] || { echo "$output"; return 1; }
}

@test "clean_dev_python stops before micromamba when conda is interrupted" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pip3() { return 1; }
run_with_timeout() { shift; "$@"; }
safe_clean() { :; }
clean_uv_cache() { :; }
clean_pyinstaller_bincache() { :; }
clean_micromamba_caches() { echo MICROMAMBA_RAN; }
for conda_rc in 130 0; do
    clean_conda_metadata_caches() { return "$conda_rc"; }
    rc=0
    clean_dev_python || rc=$?
    echo "conda=$conda_rc rc=$rc"
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'conda=130 rc=130\nMICROMAMBA_RAN\nconda=0 rc=0' ]] || { echo "$output"; return 1; }
}

@test "owner cache rows show and count only the bytes their command removed" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
files_cleaned=0 total_size_cleaned=0 total_items=0
note_activity() { :; }
get_cleanup_path_size_kb() { /usr/bin/du -sk "$1" | /usr/bin/cut -f1; }
root="$HOME/.cache/owner-fixture"
mkdir -p "$root/keep"
/bin/dd if=/dev/zero of="$root/drop.bin" bs=1024 count=2048 2> /dev/null
/bin/dd if=/dev/zero of="$root/keep/stay.bin" bs=1024 count=512 2> /dev/null
prune() { /bin/rm -f "$root/drop.bin"; } # SAFE: test fixture
clean_tool_cache "Fixture cache" "$root" prune
printf 'TOTAL=%s ITEMS=%s\n' "$total_size_cleaned" "$total_items"
noop() { :; }
clean_tool_cache "Unchanged cache" "$root" noop
printf 'TOTAL=%s ITEMS=%s\n' "$total_size_cleaned" "$total_items"
reset() { /bin/rm -rf "$root"; } # SAFE: test fixture
clean_tool_cache "Reset cache" "$root" reset
printf 'TOTAL=%s ITEMS=%s\n' "$total_size_cleaned" "$total_items"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" =~ "Fixture cache · "[^$'\n']*"2."[0-9]+"MB" ]] || { echo "$output"; return 1; }
    [[ "$output" == *"TOTAL=2048 ITEMS=1"* ]] || { echo "$output"; return 1; }
    local unchanged
    unchanged=$(printf '%s\n' "$output" | grep 'Unchanged cache')
    [[ "$unchanged" != *"·"* ]] || { echo "$output"; return 1; }
    [[ "$output" =~ "Reset cache · " ]] || { echo "$output"; return 1; }
    [[ "$output" =~ TOTAL=([0-9]+)\ ITEMS=2$ ]] || { echo "$output"; return 1; }
    [ "${BASH_REMATCH[1]}" -gt 2048 ]
}

@test "an interrupt while measuring an owner cache stops before the owner command" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
note_activity() { :; }
get_cleanup_path_size_kb() { return 130; }
mkdir -p "$HOME/.cache/owner-fixture"
owner() { echo UNEXPECTED_OWNER; }
rc=0
clean_tool_cache "Fixture cache" "$HOME/.cache/owner-fixture" owner || rc=$?
printf 'RC=%s CANCEL=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *UNEXPECTED_OWNER* ]] || return 1
    [[ "$output" == *"RC=130 CANCEL=130"* ]]
}

@test "an interrupt while measuring an owner cache after its command stops later owners" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
note_activity() { :; }
measured=0
get_cleanup_path_size_kb() {
    measured=$((measured + 1))
    [[ -f "$HOME/owner-ran" ]] && return 130
    echo 100
}
mkdir -p "$HOME/.cache/owner-after"
owner() { : > "$HOME/owner-ran"; }
later() { echo UNEXPECTED_LATER; }
rc=0
_run_developer_cleanup_step clean_tool_cache "Fixture cache" "$HOME/.cache/owner-after" owner || rc=$?
[[ $rc -ne 0 ]] || _run_developer_cleanup_step clean_tool_cache "Later cache" "" later || true
printf 'RC=%s CANCEL=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *UNEXPECTED_LATER* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=130 CANCEL=130"* ]] || { echo "$output"; return 1; }
}

@test "completed owner cache cleanups stay logged when result sizing is interrupted" {
    local route description case_home op_log rows
    local failures=0
    for route in shared go; do
        description="Fixture cache"
        [[ "$route" != go ]] || description="Go build cache"
        case_home="$BATS_TEST_TMPDIR/$route-after-size"
        mkdir -p "$case_home/go-build-fixture"
        run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" SUDO_USER= \
            MOLE_TEST_NO_AUTH=1 MOLE_DRY_RUN=0 MO_NO_OPLOG=0 \
            OWNER_ROUTE="$route" OWNER_DESCRIPTION="$description" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
[[ "$MOLE_USER_HOME" == "$HOME" && "$DRY_RUN" == false ]] || exit 90

fake_owner_cleanup() {
    printf 'owner succeeded\n' >> "$HOME/owner.trace"
    : > "$HOME/owner-complete"
}
_run_go_cache_clean_bound() { fake_owner_cleanup; }
_owner_cache_size_kb() {
    if [[ -f "$HOME/owner-complete" ]]; then
        printf 'result sizing started\n' >> "$HOME/owner.trace"
        # Bash's $$ still names this fixture's clean shell inside $(...).
        kill -TERM "$$"
        printf '4\n'
    else
        printf '16\n'
    fi
}
if [[ "$OWNER_ROUTE" == go ]]; then
    clean_go_cache_root "$HOME/go-build-fixture" GOCACHE -cache "$OWNER_DESCRIPTION"
else
    clean_tool_cache "$OWNER_DESCRIPTION" "$HOME/go-build-fixture" fake_owner_cleanup
fi
EOF
        [ "$status" -eq 143 ] || { printf '%s exited %s\n%s\n' "$route" "$status" "$output"; return 1; }
        [[ "$(cat "$case_home/owner.trace")" == $'owner succeeded\nresult sizing started' ]] || return 1
        op_log="$case_home/Library/Logs/mole/operations.log"
        rows=0
        if [[ -f "$op_log" ]]; then
            rows=$(grep -Fc "REMOVED $case_home/go-build-fixture (owner command: $description)" "$op_log") || true
        fi
        if [[ "$rows" -ne 1 ]]; then
            printf '%s wrote %s REMOVED rows, expected 1\n' "$route" "$rows"
            failures=1
        fi
    done
    [ "$failures" -eq 0 ]
}

@test "clean_dev_go stops when measuring a cleaned Go cache is interrupted" {
    local module_root="$HOME/go-module-after"
    local build_root="$HOME/go-build-after"
    mkdir -p "$module_root" "$build_root"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        GO_MODULE_ROOT="$module_root" GO_BUILD_ROOT="$build_root" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
DRY_RUN=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
go() { :; }
run_with_timeout() {
    shift
    if [[ "$1" == "go" && "$2" == "env" ]]; then
        if [[ "$3" == "GOMODCACHE" ]]; then
            printf '%s\n' "$GO_MODULE_ROOT"
        else
            printf '%s\n' "$GO_BUILD_ROOT"
        fi
        return 0
    fi
    printf '%s\n' "$*" >> "$HOME/go-ran"
    : > "$HOME/go-cleaned"
    return 0
}
# Only the first measurement after a command is interrupted, so a run that
# swallowed it would go on to measure and clean the second cache.
get_cleanup_path_size_kb() {
    if [[ -f "$HOME/go-cleaned" && ! -f "$HOME/go-interrupted" ]]; then
        : > "$HOME/go-interrupted"
        return 130
    fi
    echo 100
}
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
go_cache_process_state() { return 1; }
note_activity() { :; }
clean_rc=0
clean_dev_go || clean_rc=$?
printf 'rc=%s CANCEL=%s\n' "$clean_rc" "${MOLE_CLEAN_CANCEL_STATUS:-0}"
printf 'RAN=%s\n' "$(wc -l < "$HOME/go-ran" | tr -d ' ')"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"rc=130 CANCEL=130"* ]] || { echo "$output"; return 1; }
    # The first cache's command ran; the interrupt stops the second one.
    [[ "$output" == *"RAN=1"* ]] || { echo "$output"; return 1; }
}

@test "clean_instruments_unsaved_traces takes only day-old Instruments traces in the temp root" {
    local troot="$HOME/darwin-T"
    mkdir -p "$troot/nested"
    touch -t 202601010000 "$troot/instrumentsAb12.ktrace" "$troot/instruments-x.ktrace" \
        "$troot/notinstruments1.ktrace" "$troot/nested/instrumentsZ9.ktrace"
    touch "$troot/instrumentsFresh1.ktrace"
    touch -t 202601010000 "$troot/instrumentsLinked2.ktrace"
    ln "$troot/instrumentsLinked2.ktrace" "$troot/hardlink-copy"

    run env HOME="$HOME" TROOT="$troot" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_mole_darwin_user_temp_dir() { printf '%s\n' "$TROOT"; }
mole_pgrep_any() { return "${PGREP_RC:-1}"; }
safe_clean() { local label="${!#}" target; for target in "${@:1:$#-1}"; do echo "CLEAN:$target|$label"; done; }
safe_clean_guarded() { local guard="$1"; shift; "$guard" || return 75; safe_clean "$@"; }
clean_instruments_unsaved_traces
echo "--running"
PGREP_RC=0 clean_instruments_unsaved_traces
echo "--unknown"
PGREP_RC=2 clean_instruments_unsaved_traces
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local first="${output%%--running*}" rest="${output#*--running}"
    [[ "$first" == *"CLEAN:"*"/instrumentsAb12.ktrace|Instruments unsaved traces"* ]] || { echo "$output"; return 1; }
    [[ "$first" != *"instruments-x"* && "$first" != *"notinstruments"* && "$first" != *"nested"* ]] || { echo "$output"; return 1; }
    [[ "$first" != *"instrumentsFresh1"* && "$first" != *"instrumentsLinked2"* ]] || { echo "$output"; return 1; }
    [[ "$rest" != *"CLEAN:"* ]] || { echo "$output"; return 1; }
}

@test "clean_corepack_cache sets COREPACK_ENABLE_NETWORK=0" {
    mkdir -p "$HOME/.cache/node/corepack"
    printf 'cached\n' > "$HOME/.cache/node/corepack/pkg.tgz"
    local stub="$HOME/corepack-stub"
    mkdir -p "$stub"
    cat > "$stub/corepack" <<'EOF'
#!/bin/bash
printf 'COREPACK_ENABLE_NETWORK=%s ARGS=%s\n' "${COREPACK_ENABLE_NETWORK:-unset}" "$*" > "$HOME/corepack.env"
exit 0
EOF
    chmod +x "$stub/corepack"

    run env HOME="$HOME" PATH="$stub:$PATH" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
is_path_whitelisted() { return 1; }
should_protect_path() { return 1; }
clean_corepack_cache
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$HOME/corepack.env" ] || { echo "$output"; return 1; }
    [[ "$(cat "$HOME/corepack.env")" == "COREPACK_ENABLE_NETWORK=0 ARGS=cache clean" ]] || { cat "$HOME/corepack.env"; return 1; }
}

@test "NuGet and Playwright MCP guards reject symlink swaps at the delete boundary" {
    mkdir -p "$HOME/.local/share/NuGet/v3-cache" "$HOME/Library/Caches/ms-playwright" "$HOME/outside"
    ln -s "$HOME/outside" "$HOME/.local/share/NuGet/v3-cache/swapped"
    ln -s "$HOME/outside" "$HOME/Library/Caches/ms-playwright/mcp-chrome"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mole_pgrep_any() { return 1; }
nuget_rc=0
_MOLE_DEV_GUARDED_PATH="$HOME/.local/share/NuGet/v3-cache/swapped" _nuget_cache_guard_state || nuget_rc=$?
mcp_rc=0
_MOLE_DEV_GUARDED_PATH="$HOME/Library/Caches/ms-playwright/mcp-chrome" playwright_mcp_profiles_process_state || mcp_rc=$?
printf 'nuget=%d mcp=%d\n' "$nuget_rc" "$mcp_rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"nuget=2 mcp=2"* ]] || { echo "$output"; return 1; }
}


@test "rustup_process_state treats rustup-init and toolchain-installing proxies as downloads writers" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
RUNNING=""
pgrep() { [[ "$1" == "-x" && -n "$RUNNING" && "$RUNNING" =~ ^($2)$ ]]; }
for name in rustup rustup-init cargo rustc; do
    RUNNING="$name"
    state=0; rustup_process_state || state=$?
    [[ $state -eq 0 ]] || { echo "$name not seen as active: $state"; exit 1; }
done
RUNNING="rust-analyzer"
state=0; rustup_process_state || state=$?
[[ $state -eq 1 ]] || { echo "unrelated process blocked downloads: $state"; exit 1; }
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "clean_pnpm_stores resolves store path directly without a separate --version fork" {
    local test_home="$HOME/pnpm-direct-home"
    rm -rf "$test_home"
    mkdir -p "$test_home/bin" "$test_home/store"
    cat > "$test_home/bin/pnpm" <<'SCRIPT'
#!/bin/bash
printf '%s\n' "$*" >> "$HOME/pnpm.log"
if [[ "${1:-} ${2:-}" == "store path" ]]; then
    if [[ -n "${PNPM_TEST_RC:-}" ]]; then
        exit "$PNPM_TEST_RC"
    fi
    printf '%s\n' "$HOME/store"
    exit 0
fi
exit 0
SCRIPT
    chmod +x "$test_home/bin/pnpm"

    run env HOME="$test_home" PATH="$test_home/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
pnpm_process_blocks_prune() { return 1; }
list_installed_pnpm_binaries() { printf '%s\n' "$HOME/bin/pnpm"; }
is_safe_pnpm_store_path() { [[ "$1" == "$HOME/store" ]]; }
clean_tool_cache() { printf 'CLEANED=%s|%s\n' "$1" "$2"; }

clean_pnpm_stores
echo "---"
PNPM_TEST_RC=1 clean_pnpm_stores
echo "---"
sig_rc=0
PNPM_TEST_RC=130 clean_pnpm_stores || sig_rc=$?
printf 'SIG_RC=%d\n' "$sig_rc"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local log_calls=""
    log_calls=$(cat "$test_home/pnpm.log")
    [[ "$log_calls" != *"--version"* ]] || { echo "$log_calls"; return 1; }
    [[ "$output" == *"CLEANED=pnpm cache|$test_home/store"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SIG_RC=130"* ]] || { echo "$output"; return 1; }
}

@test "mole_docker_endpoint_is_local reads the current context on every call" {
    local test_home="$HOME/docker-context-home"
    rm -rf "$test_home"
    mkdir -p "$test_home/bin"
    cat > "$test_home/bin/docker" <<'SCRIPT'
#!/bin/bash
printf '%s\n' "$*" >> "$HOME/docker_endpoint.calls"
# The selected context lives in docker config, as after docker context use.
read -r context < "$HOME/docker_context"
case "$context" in
    local) echo "unix:///var/run/docker.sock"; exit 0 ;;
    remote) echo "tcp://10.0.0.5:2376"; exit 0 ;;
    fail) exit 1 ;;
    interrupted) exit 130 ;;
esac
SCRIPT
    chmod +x "$test_home/bin/docker"

    run env HOME="$test_home" PATH="$test_home/bin:/usr/bin:/bin" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
: > "$HOME/docker_endpoint.calls"
# Same environment throughout: only the selected context changes between calls.
for context in local remote local fail interrupted; do
    echo "$context" > "$HOME/docker_context"
    rc=0
    mole_docker_endpoint_is_local || rc=$?
    printf '%s=%s ' "$context" "$rc"
done
calls=$(wc -l < "$HOME/docker_endpoint.calls")
printf '\nCALLS=%s\n' "${calls// /}"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"local=0 remote=1 local=0 fail=2 interrupted=130 "* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CALLS=5"* ]] || { echo "$output"; return 1; }
}

@test "Corepack and mise off PATH keep busy or unknown caches and allow idle cleanup" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" PATH=/usr/bin:/bin COREPACK_HOME="" MISE_CACHE_DIR="" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
mkdir -p "$HOME/.cache/node/corepack/v1" "$HOME/Library/Caches/mise/item"
safe_clean() { echo "SINK:$state:$1"; }
note_activity() { :; }
pgrep() {
    case "$state" in
        busy)
            if [[ "$1" == -x ]]; then
                [[ mise =~ ^($2)$ ]]
            else
                [[ "node /opt/tools/corepack/dist/pnpm.js install" =~ $2 ]]
            fi ;;
        unknown) return 2 ;;
        idle) return 1 ;;
    esac
}
for state in busy unknown idle; do
    clean_corepack_cache
    clean_dev_mise
done
EOF
    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"SINK:busy:"* ]] || return 1
    [[ "$output" != *"SINK:unknown:"* ]] || return 1
    [[ "$output" == *"SINK:idle:$BATS_TEST_TMPDIR/.cache/node/corepack/v1"* ]] || return 1
    [[ "$output" == *"SINK:idle:$BATS_TEST_TMPDIR/Library/Caches/mise/item"* ]]
}

@test "shared stubs block host cache tools in child shells" {
    local tool
    for tool in lsof pip3 uv docker pnpm corepack bun; do
        [ "$(type -P "$tool")" = "$BATS_FILE_TMPDIR/mole-unstubbed-bin/$tool" ]
        run /bin/bash --noprofile --norc -c '"$1" --version' _ "$tool"
        [ "$status" -eq 97 ]
        [ "$output" = "UNSTUBBED $tool --version" ]
    done
}

@test "shared stubs isolate inherited package manager functions and PNPM_HOME" {
    local startup="$BATS_TEST_TMPDIR/startup.bash"
    cat > "$startup" <<'STARTUP'
corepack() { echo host; }
export PNPM_HOME="$HOME/host-pnpm"
STARTUP
    run env BATS_FILE_TMPDIR="$BATS_TEST_TMPDIR/fresh" BASH_ENV="$startup" \
        PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
[[ "$(type -t corepack)" == function && "${PNPM_HOME:-}" == "$HOME/host-pnpm" ]] || { echo "startup fixture missing"; exit 1; }
source "$PROJECT_ROOT/tests/helpers/common.bash"
[[ -z "${PNPM_HOME+x}" ]] || { echo "inherited PNPM_HOME"; exit 1; }
[[ "$(type -t corepack)" == file ]] || { echo "inherited corepack function"; exit 1; }
/bin/bash --noprofile --norc -c '
    [[ -z "${PNPM_HOME+x}" && "$(type -t corepack)" == file ]] || { echo "reloaded host startup"; exit 1; }
'

# A later load must preserve the fixture the test installed.
corepack() { echo fixture; }
PNPM_HOME="$HOME/test-pnpm"
source "$PROJECT_ROOT/tests/helpers/common.bash"
[[ "${PNPM_HOME:-}" == "$HOME/test-pnpm" ]] || { echo "lost test PNPM_HOME"; exit 1; }
[[ "$(corepack)" == fixture ]]
EOF
    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "node-gyp macOS and XDG caches are cleaned once by clean_dev_frontend and skipped by clean_user_essentials" {
    local test_home="$HOME/node-gyp-home"
    rm -rf "$test_home" # SAFE: test-owned directory under fixture HOME
    mkdir -p \
        "$test_home/Library/Caches/node-gyp/22.14.0/include/node" \
        "$test_home/.cache/node-gyp/20.11.0/include/node" \
        "$test_home/Library/Caches/ordinary-cache"
    printf 'headers-mac\n' > "$test_home/Library/Caches/node-gyp/22.14.0/include/node/node.h"
    printf 'headers-xdg\n' > "$test_home/.cache/node-gyp/20.11.0/include/node/node.h"
    printf 'ordinary\n' > "$test_home/Library/Caches/ordinary-cache/item.bin"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"

DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 1; }
_mole_user_cache_owner_process_state() { return 1; }
_user_cache_root_held_by_singleton() { return 1; }
clean_application_support_logs() { :; }
_clean_user_log_directory() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
clean_dev_typescript() { :; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }

clean_user_essentials < /dev/null
[[ -f "$HOME/Library/Caches/node-gyp/22.14.0/include/node/node.h" ]] || {
    echo "clean_user_essentials swept ~/Library/Caches/node-gyp"
    exit 1
}
[[ ! -e "$HOME/Library/Caches/ordinary-cache" ]] || {
    echo "clean_user_essentials did not sweep ordinary-cache"
    exit 1
}

clean_dev_frontend < /dev/null
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$test_home/Library/Caches/node-gyp/22.14.0" ] || { echo "macOS node-gyp cache remained"; return 1; }
    [ ! -e "$test_home/.cache/node-gyp/20.11.0" ] || { echo "XDG node-gyp cache remained"; return 1; }
    local row_count
    row_count=$(printf '%s\n' "$output" | grep -c "node-gyp cache" || true)
    [ "$row_count" -eq 1 ] || { echo "expected 1 node-gyp cache row, got $row_count: $output"; return 1; }
    rm -rf "$test_home" # SAFE: test-owned directory under fixture HOME
}
