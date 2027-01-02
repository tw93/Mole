#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home user-core

    # Prevent AppleScript permission dialogs during tests
    MOLE_TEST_MODE=1
    export MOLE_TEST_MODE

    # clean_browsers reaches the Chrome, Edge, and Brave old-version cleaners,
    # which default to the real /Applications bundles. Cases that stub pgrep as
    # "not running" would otherwise delete a staged browser version on the Mac
    # running the suite, including the one a live browser is still using.
    MOLE_CHROME_APP_PATHS="$HOME/Applications/Google Chrome.app"
    MOLE_EDGE_APP_PATHS="$HOME/Applications/Microsoft Edge.app"
    MOLE_BRAVE_APP_PATHS="$HOME/Applications/Brave Browser.app"
    export MOLE_CHROME_APP_PATHS MOLE_EDGE_APP_PATHS MOLE_BRAVE_APP_PATHS

    mkdir -p "$HOME"
}

teardown_file() {
    mole_test_teardown_home
}

@test "browser old-version cleaners stay inside the fixture HOME" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
_clean_chromium_old_versions() {
    shift 3
    printf 'APP:%s\n' "$@"
}
clean_chrome_old_versions
clean_edge_old_versions
clean_brave_old_versions
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"APP:$HOME/Applications/Google Chrome.app"* ]] || return 1
    [[ "$output" == *"APP:$HOME/Applications/Microsoft Edge.app"* ]] || return 1
    [[ "$output" == *"APP:$HOME/Applications/Brave Browser.app"* ]] || return 1
    [[ "$output" != *"APP:/Applications/"* ]]
}

@test "clean_user_essentials respects Trash whitelist" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
safe_clean() { echo "$2"; }
note_activity() { :; }
is_path_whitelisted() { [[ "$1" == "$HOME/.Trash" ]]; }
safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${!#}"
    local -a targets=("${@:1:$#-1}")
    local -a kept=()
    local target
    for target in "${targets[@]}"; do
        if "$guard" "$target"; then
            kept+=("$target")
        fi
    done
    if [[ ${#kept[@]} -eq 0 ]]; then
        return 75
    fi
    safe_clean "${kept[@]}" "$label"
}
clean_user_essentials
EOF

    [ "$status" -eq 0 ]
    # Whitelist-protected items no longer show output (UX improvement in V1.22.0)
    [[ "$output" != *"Trash"* ]]
}

@test "emptying a large Trash reports its count every 100 items" {
    local test_home="$HOME/trash-progress-home"
    mkdir -p "$test_home/.Trash"
    local i
    for i in $(seq 1 250); do
        mkdir "$test_home/.Trash/.com.openai.codex.T$i"
    done

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
is_path_whitelisted() { return 1; }
safe_remove() { return 0; }
update_inline_spinner_message() { echo "SPINNER:$1"; }
clean_trash
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"SPINNER:Emptying trash... 100/250"* ]] || return 1
    [[ "$output" == *"SPINNER:Emptying trash... 200/250"* ]] || return 1
    [[ "$output" != *"SPINNER:Emptying trash... 250/250"* ]] || return 1
    [[ "$output" == *"Trash · emptied, 250 items"* ]] || return 1
    rm -rf "$test_home"
}

@test "incomplete downloads are kept when the open-file view is incomplete (#1471)" {
    local partial="$HOME/Downloads/pending.crdownload"
    mkdir -p "$(dirname "$partial")"
    printf 'partial\n' > "$partial"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
trace_file=$(mktemp)
lsof() {
    case " $* " in
        *" -p 1 "*) printf 'visibility\n' >> "$trace_file"; return 1 ;;
        *) printf 'target\n' >> "$trace_file"; return 1 ;;
    esac
}
run_with_timeout() { shift; "$@"; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN:$1"; }
note_activity() { :; }
_clean_incomplete_downloads
printf 'TRACE=%s\n' "$(tr '\n' ',' < "$trace_file")"
command rm -f "$trace_file"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"open-file check unavailable"* ]] || return 1
    [[ "$output" == *"TRACE=visibility,"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]]
}

@test "incomplete download dry-run rechecks open handles after sizing (#1471)" {
    local partial="$HOME/Downloads/pending.part"
    mkdir -p "$(dirname "$partial")"
    printf 'partial\n' > "$partial"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" partial="$partial" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
trace_file=$(mktemp)
size_marker=$(mktemp)
command rm -f "$size_marker"
lsof() {
    printf 'LSOF:%s\n' "$(test -f "$size_marker" && echo live || echo idle)" >> "$trace_file"
    if [[ -f "$size_marker" ]]; then
        printf 'n%s\n' "$partial"
        return 0
    fi
    return 1
}
run_with_timeout() { shift; "$@"; }
get_cleanup_path_size_kb() {
    printf 'SIZE\n' >> "$trace_file"
    printf 'sized\n' > "$size_marker"
    printf '1\n'
}
record_dry_run_cleanup_target() { printf 'UNEXPECTED_REGISTER:%s\n' "$1"; }
note_activity() { :; }
DRY_RUN=true
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
_clean_incomplete_downloads
printf 'EXISTS=%s ORDER=%s\n' "$(test -f "$partial" && echo yes || echo no)" \
    "$(tr '\n' ',' < "$trace_file")"
command rm -f "$trace_file" "$size_marker"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"EXISTS=yes ORDER=LSOF:idle,SIZE,LSOF:live,"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REGISTER"* ]] || return 1
}

@test "incomplete downloads scan discovers files when HOME contains spaces" {
    local fake_home="$HOME/User Name With Spaces"
    local partial="$fake_home/Downloads/pending.crdownload"
    mkdir -p "$(dirname "$partial")"
    printf 'partial\n' > "$partial"

    run env HOME="$fake_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
trace_file=$(mktemp)
lsof() {
    case " $* " in
        *" -p 1 "*) printf 'visibility\n' >> "$trace_file"; return 1 ;;
        *) printf 'target\n' >> "$trace_file"; return 1 ;;
    esac
}
run_with_timeout() { shift; "$@"; }
safe_clean() { echo "UNEXPECTED_SAFE_CLEAN:$1"; }
note_activity() { :; }
_clean_incomplete_downloads
printf 'TRACE=%s\n' "$(tr '\n' ',' < "$trace_file")"
command rm -f "$trace_file"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"open-file check unavailable"* ]] || return 1
    [[ "$output" == *"TRACE=visibility,"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SAFE_CLEAN"* ]]
}

@test "clean_user_essentials avoids Darwin runtime probes and live-log truncation" {
    mkdir -p "$HOME/Library/Caches/ordinary-app"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
safe_clean() { echo "SAFE:${!#}"; }
clean_trash() { echo "TRASH"; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
getconf() { echo "WRONG:getconf"; return 99; }
lsof() { echo "WRONG:lsof"; return 99; }
mole_truncate_log_file() { echo "WRONG:truncate"; return 99; }
safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${!#}"
    local -a targets=("${@:1:$#-1}")
    local -a kept=()
    local target
    for target in "${targets[@]}"; do
        if "$guard" "$target"; then
            kept+=("$target")
        fi
    done
    if [[ ${#kept[@]} -eq 0 ]]; then
        return 75
    fi
    safe_clean "${kept[@]}" "$label"
}
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || return 1
    [ "$output" = $'SAFE:User app cache\nSAFE:User app logs\nTRASH' ]
    rm -rf "$HOME/Library/Caches/ordinary-app"
}

@test "clean_user_essentials preserves default Deno state from the generic cache sweep" {
    local test_home="$HOME/deno-default-home"
    mkdir -p \
        "$test_home/Library/Caches/deno/origin-data" \
        "$test_home/Library/Caches/ordinary-app/junk"

    run env -u DENO_DIR HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
safe_clean() {
    local description="${!#}"
    local path
    while [[ $# -gt 1 ]]; do
        path="$1"
        shift
        printf 'CLEAN=%s|%s\n' "$description" "$path"
        rm -rf "$path"
    done
}
safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${!#}"
    local -a targets=("${@:1:$#-1}")
    local -a kept=()
    local target
    for target in "${targets[@]}"; do
        if "$guard" "$target"; then
            kept+=("$target")
        fi
    done
    if [[ ${#kept[@]} -eq 0 ]]; then
        return 75
    fi
    safe_clean "${kept[@]}" "$label"
}
clean_user_essentials
[[ -d "$HOME/Library/Caches/deno/origin-data" ]] || exit 1
[[ ! -e "$HOME/Library/Caches/ordinary-app" ]]
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"User app cache|$test_home/Library/Caches/deno"* ]] || return 1
    [[ "$output" == *"User app cache|$test_home/Library/Caches/ordinary-app"* ]] || return 1
    rm -rf "$test_home"
}

@test "clean_user_essentials leaves Caches/Google to the Chrome and Android Studio rows" {
    # Swept whole, the folder took Chrome's live cache while Chrome ran and
    # failed every run (2026-10-28 diagnose bundle).
    local test_home="$HOME/google-vendor-home"
    mkdir -p \
        "$test_home/Library/Caches/Google/Chrome/Default/Cache" \
        "$test_home/Library/Caches/com.ardia.browser/org.sparkle-project.Sparkle" \
        "$test_home/Library/Caches/Dew/Accounts" \
        "$test_home/Library/Caches/com.dewbrowser.macos/org.sparkle-project.Sparkle" \
        "$test_home/Library/Caches/ordinary-app/junk"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=true
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
safe_clean() { :; }
record_dry_run_cleanup_target() { printf 'CLEAN=%s|%s\n' "$description" "$1"; }
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"User app cache|$test_home/Library/Caches/Google"* ]] || return 1
    [[ "$output" != *"User app cache|$test_home/Library/Caches/com.ardia.browser"* ]] || return 1
    [[ "$output" != *"User app cache|$test_home/Library/Caches/Dew"* ]] || return 1
    [[ "$output" != *"User app cache|$test_home/Library/Caches/com.dewbrowser.macos"* ]] || return 1
    [[ "$output" == *"User app cache|$test_home/Library/Caches/ordinary-app"* ]] || return 1
    rm -rf "$test_home"
}

@test "clean_user_essentials leaves the mbx build cache root to its own eviction" {
    # The root holds cargo shims and live target folders; Mole Mac protects
    # it and lets mbx evict to its own budget.
    local test_home="$HOME/mbx-cache-home"
    mkdir -p \
        "$test_home/Library/Caches/mbx/shims/native" "$test_home/Library/Caches/mbx/targets" \
        "$test_home/Library/Caches/ordinary-app/junk"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=true
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
safe_clean() { :; }
record_dry_run_cleanup_target() { printf 'CLEAN=%s|%s\n' "$description" "$1"; }
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"User app cache|$test_home/Library/Caches/mbx"* ]] || return 1
    [[ "$output" == *"User app cache|$test_home/Library/Caches/ordinary-app"* ]] || return 1
    rm -rf "$test_home"
}

@test "clean_user_essentials leaves the mise cache root to its guarded developer row" {
    # clean_dev_mise checks for a running mise off PATH; the sweep does not.
    local test_home="$HOME/mise-cache-home"
    mkdir -p "$test_home/Library/Caches/mise/node" \
        "$test_home/Library/Caches/ordinary-app/junk"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=true
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
safe_clean() { :; }
record_dry_run_cleanup_target() { printf 'CLEAN=%s|%s\n' "$description" "$1"; }
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"User app cache|$test_home/Library/Caches/mise"* ]] || return 1
    [[ "$output" == *"User app cache|$test_home/Library/Caches/ordinary-app"* ]] || return 1
    rm -rf "$test_home"
}

@test "clean_user_essentials leaves the Homebrew cache root to brew cleanup (#2110)" {
    # api/ holds the formula and cask name lists zsh completion rebuilds from.
    local test_home="$HOME/brew-cache-home"
    mkdir -p "$test_home/Library/Caches/Homebrew/api" "$test_home/Library/Caches/ordinary-app/junk"
    touch "$test_home/Library/Caches/Homebrew/api/formula_names.txt"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=true
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
safe_clean() { :; }
record_dry_run_cleanup_target() { printf 'CLEAN=%s|%s\n' "$description" "$1"; }
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"$test_home/Library/Caches/Homebrew"* ]] || return 1
    [[ "$output" == *"User app cache|$test_home/Library/Caches/ordinary-app"* ]] || return 1
    rm -rf "$test_home"
}

@test "clean_user_essentials leaves the cache root of a running Chromium browser (#2094)" {
    # Chromium keeps a profile's live HTTP cache at the same path under Caches
    # as the profile under Application Support, whose SingletonLock names the
    # browser's pid while it runs.
    local test_home="$HOME/chromium-cache-home"
    local support="$test_home/Library/Application Support"
    mkdir -p \
        "$test_home/Library/Caches/BraveSoftware/Brave-Browser/Default/Cache" \
        "$test_home/Library/Caches/Microsoft Edge/Default/Cache" \
        "$test_home/Library/Caches/Arc/User Data/Default/Cache" \
        "$test_home/Library/Caches/Vivaldi/Default/Cache" \
        "$test_home/Library/Caches/ordinary-app/junk" \
        "$support/BraveSoftware/Brave-Browser" "$support/Microsoft Edge" \
        "$support/Arc/User Data" "$support/Vivaldi"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=true
support="$HOME/Library/Application Support"
# Brave's lock sits one folder below its vendor folder and Edge's at the top;
# Arc's cannot be read; Vivaldi's was left by a crash and names no process.
ln -s "$(hostname)-$$" "$support/BraveSoftware/Brave-Browser/SingletonLock"
ln -s "$(hostname)-$$" "$support/Microsoft Edge/SingletonLock"
ln -s "garbage" "$support/Arc/User Data/SingletonLock"
ln -s "$(hostname)-99999999" "$support/Vivaldi/SingletonLock"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
safe_clean() { :; }
record_dry_run_cleanup_target() { printf 'CLEAN=%s|%s\n' "$description" "$1"; }
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"User app cache|$test_home/Library/Caches/BraveSoftware"* ]] || return 1
    [[ "$output" != *"User app cache|$test_home/Library/Caches/Microsoft Edge"* ]] || return 1
    [[ "$output" != *"User app cache|$test_home/Library/Caches/Arc"* ]] || return 1
    [[ "$output" == *"User app cache|$test_home/Library/Caches/Vivaldi"* ]] || return 1
    [[ "$output" == *"User app cache|$test_home/Library/Caches/ordinary-app"* ]] || return 1
    rm -rf "$test_home"
}

@test "the User app cache guard skips only a cache root whose browser started during the sweep (#2094)" {
    local test_home="$HOME/chromium-guard-home"
    mkdir -p \
        "$test_home/Library/Caches/Chromium/Default/Cache" \
        "$test_home/Library/Caches/ordinary-app/junk" \
        "$test_home/Library/Application Support/Chromium"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
ln -s "$(hostname)-$$" "$HOME/Library/Application Support/Chromium/SingletonLock"
for target in "$HOME/Library/Caches/Chromium" "$HOME/Library/Caches/ordinary-app"; do
    rc=0
    _MOLE_SAFE_CLEAN_SKIP_PATH="unset"
    _user_cache_delete_guard "$target" || rc=$?
    printf 'GUARD=%s|%s|%s\n' "${target##*/}" "$rc" "$_MOLE_SAFE_CLEAN_SKIP_PATH"
done
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"GUARD=Chromium|1|$test_home/Library/Caches/Chromium"* ]] || return 1
    # The last line, so the empty skip path ends the output.
    [[ "$output" == *"GUARD=ordinary-app|0|" ]] || return 1
    rm -rf "$test_home"
}

@test "the User app cache guard keeps a Deno refusal a batch stop (#2094)" {
    # The lock check skips one root through the skip path; a Deno refusal must
    # still leave it empty, so safe_clean_guarded stops the batch with 75.
    local test_home="$HOME/chromium-deno-guard-home"
    mkdir -p "$test_home/Library/Caches/ordinary-app"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
_user_cache_deno_delete_guard() { return 1; }
_user_cache_root_held_by_singleton() { echo "LOCK_ASKED"; return 0; }
rc=0
_MOLE_SAFE_CLEAN_SKIP_PATH="unset"
_user_cache_delete_guard "$HOME/Library/Caches/ordinary-app" || rc=$?
printf 'GUARD=%s|%s|\n' "$rc" "$_MOLE_SAFE_CLEAN_SKIP_PATH"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"GUARD=1||"* ]] || return 1
    [[ "$output" != *"LOCK_ASKED"* ]] || return 1
    rm -rf "$test_home"
}

@test "the Chromium lock walk follows no link and skips folders with no Application Support mirror (#2094)" {
    local test_home="$HOME/chromium-walk-home"
    local caches="$test_home/Library/Caches" support="$test_home/Library/Application Support"
    mkdir -p "$caches/LinkedApp" "$caches/Yarn/v6/npm-pkg" "$test_home/elsewhere/Profile" \
        "$support/LinkedApp/Profile" "$support/Yarn"
    ln -s "$test_home/elsewhere/Profile" "$caches/LinkedApp/Profile"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
app_support_dir_in_use() { echo "ASKED:${1#"$HOME/Library/Application Support/"}"; return 1; }
for root in LinkedApp Yarn; do
    rc=0
    _user_cache_root_held_by_singleton "$HOME/Library/Caches/$root" || rc=$?
    echo "ROOT=$root|$rc"
done
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"ROOT=LinkedApp|1"* && "$output" == *"ROOT=Yarn|1"* ]] || return 1
    [[ "$output" == *"ASKED:LinkedApp"* && "$output" == *"ASKED:Yarn"* ]] || return 1
    # A symlinked profile and a folder with no mirror are never asked.
    [[ "$output" != *"ASKED:LinkedApp/Profile"* && "$output" != *"ASKED:Yarn/v6"* ]] || return 1
    rm -rf "$test_home"
}

@test "clean_user_essentials keeps Google identity and Clearcut state (#1607)" {
    # The generic cache sweep reaches these dotless names. Drive the real
    # safe_clean_guarded path so should_protect_path at bin/clean.sh:1002
    # decides the batch.
    local test_home="$HOME/google-identity-home"
    mkdir -p \
        "$test_home/Library/Caches/GIPPseudonymousID" \
        "$test_home/Library/Caches/CCTClearcutLogger" \
        "$test_home/Library/Caches/ordinary-app"
    printf 'id\n' > "$test_home/Library/Caches/GIPPseudonymousID/device-id"
    printf 'log\n' > "$test_home/Library/Caches/CCTClearcutLogger/queue.dat"
    printf 'junk\n' > "$test_home/Library/Caches/ordinary-app/junk"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
clean_rc=0
clean_user_essentials || clean_rc=$?
gip="$HOME/Library/Caches/GIPPseudonymousID"
clearcut="$HOME/Library/Caches/CCTClearcutLogger"
ordinary="$HOME/Library/Caches/ordinary-app"
printf 'CLEAN_RC=%s GIP=%s CCT=%s ORD=%s\n' \
    "$clean_rc" \
    "$(test -d "$gip" && echo kept || echo gone)" \
    "$(test -d "$clearcut" && echo kept || echo gone)" \
    "$(test -e "$ordinary" && echo kept || echo gone)"
[[ -d "$gip" ]] || exit 1
[[ -d "$clearcut" ]] || exit 1
[[ ! -e "$ordinary" ]] || exit 1
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    rm -rf "$test_home"
}

@test "clean_user_essentials keeps Coursier's JDK and sbt dependency cache (#2233)" {
    # cs setup installs a JDK under Coursier/arc and points JAVA_HOME at it,
    # and sbt 1.3+ resolves dependencies into Coursier/v1. Drive the real
    # safe_clean_guarded path so should_protect_path decides the batch.
    local test_home="$HOME/coursier-home"
    local caches="$test_home/Library/Caches"
    local java="$caches/Coursier/arc/https/github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13%252B9/OpenJDK21U-jdk_aarch64_mac_hotspot_21.0.13_9.tar.gz/jdk-21.0.13+9/Contents/Home/bin/java"
    local jar="$caches/Coursier/v1/https/repo1.maven.org/maven2/org/scala-lang/scala-library/2.13.16/scala-library-2.13.16.jar"
    mkdir -p "${java%/*}" "${jar%/*}" "$caches/ordinary-app"
    printf 'java\n' > "$java"
    printf 'jar\n' > "$jar"
    printf 'junk\n' > "$caches/ordinary-app/junk"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
clean_rc=0
clean_user_essentials || clean_rc=$?
printf 'CLEAN_RC=%s\n' "$clean_rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # The ordinary cache is the positive control: the sweep really ran.
    [ ! -e "$caches/ordinary-app" ] || { echo "$output"; return 1; }
    [ -f "$java" ] || { echo "$output"; return 1; }
    [ -f "$jar" ] || { echo "$output"; return 1; }
    rm -rf "$test_home"
}

@test "clean_user_essentials keeps Cua Driver's daemon socket folder" {
    # Cua Driver's daemon listens on cua-driver.sock in this folder, and its
    # clients find it by that path. Bind a real Unix socket there and drive
    # the real safe_clean_guarded path so should_protect_path decides the batch.
    local test_home="$HOME/cua-driver-home"
    local caches="$test_home/Library/Caches"
    local driver_dir="$caches/cua-driver"
    local driver_sock="$driver_dir/cua-driver.sock"
    mkdir -p "$driver_dir" "$caches/ordinary-app"
    # Bind by relative name: the test HOME is longer than sun_path allows.
    (cd "$driver_dir" && python3 -c 'import socket; socket.socket(socket.AF_UNIX).bind("cua-driver.sock")')
    [ -S "$driver_sock" ]
    printf '4242' > "$driver_dir/cua-driver.pid"
    printf 'junk\n' > "$caches/ordinary-app/junk"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
clean_rc=0
clean_user_essentials || clean_rc=$?
printf 'CLEAN_RC=%s\n' "$clean_rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # The ordinary cache is the positive control: the sweep really ran.
    [ ! -e "$caches/ordinary-app" ] || { echo "$output"; return 1; }
    [ -S "$driver_sock" ] || { echo "$output"; return 1; }
    [ -f "$driver_dir/cua-driver.pid" ] || { echo "$output"; return 1; }
    rm -rf "$test_home"
}

@test "clean_user_essentials keeps Zellij's resurrectable sessions and plugin permissions" {
    # Zellij serializes every session under contract_version_1/session_info
    # so an exited or crashed session can be resurrected, and keeps the
    # permissions granted to plugins in permissions.kdl, both in its cache
    # folder. Drive the real safe_clean_guarded path so should_protect_path
    # decides the batch.
    local test_home="$HOME/zellij-home"
    local caches="$test_home/Library/Caches"
    local zellij="$caches/org.Zellij-Contributors.Zellij"
    local layout="$zellij/contract_version_1/session_info/k7x2/session-layout.kdl"
    local permissions="$zellij/permissions.kdl"
    mkdir -p "${layout%/*}" "$caches/ordinary-app"
    printf 'layout {\n}\n' > "$layout"
    printf 'zellij:link {\n}\n' > "$permissions"
    printf 'junk\n' > "$caches/ordinary-app/junk"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
clean_rc=0
clean_user_essentials || clean_rc=$?
printf 'CLEAN_RC=%s\n' "$clean_rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # The ordinary cache is the positive control: the sweep really ran.
    [ ! -e "$caches/ordinary-app" ] || { echo "$output"; return 1; }
    [ -f "$layout" ] || { echo "$output"; return 1; }
    [ -f "$permissions" ] || { echo "$output"; return 1; }
    rm -rf "$test_home"
}

@test "clean_user_essentials keeps Docker's Secrets Engine socket folder" {
    # Docker Desktop's Secrets Engine listens on engine.sock in this folder,
    # and its clients find it by that path. Bind a real Unix socket there
    # and drive the real safe_clean_guarded path so should_protect_path
    # decides the batch.
    local test_home="$HOME/docker-secrets-home"
    local caches="$test_home/Library/Caches"
    local engine_dir="$caches/docker-secrets-engine"
    local engine_sock="$engine_dir/engine.sock"
    mkdir -p "$engine_dir" "$caches/ordinary-app"
    # Bind by relative name: the test HOME is longer than sun_path allows.
    (cd "$engine_dir" && python3 -c 'import socket; socket.socket(socket.AF_UNIX).bind("engine.sock")')
    [ -S "$engine_sock" ]
    printf 'junk\n' > "$caches/ordinary-app/junk"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
clean_rc=0
clean_user_essentials || clean_rc=$?
printf 'CLEAN_RC=%s\n' "$clean_rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # The ordinary cache is the positive control: the sweep really ran.
    [ ! -e "$caches/ordinary-app" ] || { echo "$output"; return 1; }
    [ -S "$engine_sock" ] || { echo "$output"; return 1; }
    rm -rf "$test_home"
}

@test "clean_user_essentials preserves nested and physical Deno roots" {
    local nested_home="$HOME/deno-nested-home"
    local linked_home="$HOME/deno-linked-home"
    mkdir -p \
        "$nested_home/Library/Caches/tool-root/deno/origin-data" \
        "$nested_home/Library/Caches/ordinary-app/junk" \
        "$linked_home/Library/Caches/physical-deno/origin-data" \
        "$linked_home/Library/Caches/ordinary-app/junk"
    ln -s "$linked_home/Library/Caches/physical-deno" \
        "$linked_home/Library/Caches/deno"

    run env HOME="$nested_home" PROJECT_ROOT="$PROJECT_ROOT" \
        DENO_DIR="$nested_home/Library/Caches/tool-root/deno" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
safe_clean() {
    while [[ $# -gt 1 ]]; do
        rm -rf "$1"
        shift
    done
}
safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${!#}"
    local -a targets=("${@:1:$#-1}")
    local -a kept=()
    local target
    for target in "${targets[@]}"; do
        if "$guard" "$target"; then
            kept+=("$target")
        fi
    done
    if [[ ${#kept[@]} -eq 0 ]]; then
        return 75
    fi
    safe_clean "${kept[@]}" "$label"
}
clean_user_essentials
[[ -d "$HOME/Library/Caches/tool-root/deno/origin-data" ]] || exit 1
[[ ! -e "$HOME/Library/Caches/ordinary-app" ]]
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    run env -u DENO_DIR HOME="$linked_home" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
safe_clean() {
    while [[ $# -gt 1 ]]; do
        rm -rf "$1"
        shift
    done
}
safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${!#}"
    local -a targets=("${@:1:$#-1}")
    local -a kept=()
    local target
    for target in "${targets[@]}"; do
        if "$guard" "$target"; then
            kept+=("$target")
        fi
    done
    if [[ ${#kept[@]} -eq 0 ]]; then
        return 75
    fi
    safe_clean "${kept[@]}" "$label"
}
clean_user_essentials
[[ -L "$HOME/Library/Caches/deno" ]] || exit 1
[[ -d "$HOME/Library/Caches/physical-deno/origin-data" ]] || exit 1
[[ ! -e "$HOME/Library/Caches/ordinary-app" ]]
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    rm -rf "$nested_home" "$linked_home"
}

@test "clean_user_essentials fails closed on a broad DENO_DIR" {
    local test_home="$HOME/deno-broad-home"
    mkdir -p "$test_home/Library/Caches/ordinary-app/junk"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" \
        DENO_DIR="$test_home/Library/Caches" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
safe_clean() { printf 'CLEAN=%s\n' "${!#}"; }
safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${!#}"
    local -a targets=("${@:1:$#-1}")
    local -a kept=()
    local target
    for target in "${targets[@]}"; do
        if "$guard" "$target"; then
            kept+=("$target")
        fi
    done
    if [[ ${#kept[@]} -eq 0 ]]; then
        return 75
    fi
    safe_clean "${kept[@]}" "$label"
}
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"CLEAN=User app cache"* ]] || return 1
    [[ "$output" == *"CLEAN=User app logs"* ]] || return 1
    # Refusing silently would drop the whole category from the section with no
    # way for the user to tell cleanup from a stopped gate.
    [[ "$output" == *"User app cache · stopped (DENO_DIR unresolved)"* ]] || {
        echo "$output"
        return 1
    }
    rm -rf "$test_home"
}

@test "a Deno root retargeted inside safe_remove is refused before rm" {
    # Excluding the root while the candidate list is built only proves where
    # it pointed then, and the batch guard fires before safe_remove does its
    # own validation, sizing and identity work. The root is re-asked at the
    # last hop before rm so a swap anywhere in that span is refused.
    local test_home="$HOME/deno-race-home"
    mkdir -p "$test_home/Library/Caches/deno-old" \
        "$test_home/Library/Caches/aaa-first" \
        "$test_home/Library/Caches/ordinary-app"
    printf 'deno\n' > "$test_home/Library/Caches/deno-old/d.txt"
    printf 'first\n' > "$test_home/Library/Caches/aaa-first/f.txt"
    printf 'app\n' > "$test_home/Library/Caches/ordinary-app/a.txt"
    ln -s "$test_home/Library/Caches/deno-old" "$test_home/Library/Caches/deno"

    run env -u DENO_DIR HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }

# Retarget the root for the candidate that is being removed right now,
# after the batch guard already cleared it. safe_remove still runs path
# validation, process and identity checks before rm, so the only honest
# test is one that moves the root inside that span.
eval "$(declare -f safe_remove | sed '1s/safe_remove/_real_safe_remove/')"
safe_remove() {
    if [[ "$1" == *"/ordinary-app" ]]; then
        rm -f "$HOME/Library/Caches/deno"
        ln -s "$HOME/Library/Caches/ordinary-app" "$HOME/Library/Caches/deno"
    fi
    _real_safe_remove "$@"
}
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ -d "$test_home/Library/Caches/ordinary-app" ]] || {
        echo "sink deleted the retargeted Deno root"
        return 1
    }
    [[ -e "$test_home/Library/Caches/deno" ]] || {
        echo "Deno root left dangling"
        return 1
    }
    [[ ! -d "$test_home/Library/Caches/aaa-first" ]] || {
        echo "the ordinary candidate before the retarget was not cleaned"
        return 1
    }
    rm -rf "$test_home"
}

@test "clean_user_essentials keeps the DiagnosticReports directory (#1689)" {
    local test_home="$HOME/diag-home"
    mkdir -p "$test_home/Library/Logs/DiagnosticReports"
    touch "$test_home/Library/Logs/DiagnosticReports/App.ips"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || return 1
    [[ -d "$test_home/Library/Logs/DiagnosticReports" ]] || return 1
    [[ ! -e "$test_home/Library/Logs/DiagnosticReports/App.ips" ]] || return 1
    rm -rf "$test_home"
}

@test "user logs retain authored files behind symlinked log roots" {
    local variant
    for variant in reports logs library; do
        local test_home="$BATS_TEST_TMPDIR/log-links-$variant"
        mkdir -p "$test_home/Library/Logs/DiagnosticReports" "$test_home/authored/Logs/DiagnosticReports"
        printf 'keep' > "$test_home/authored/report.txt"
        printf 'keep' > "$test_home/authored/Logs/report.txt"
        case "$variant" in
            reports) rmdir "$test_home/Library/Logs/DiagnosticReports"; ln -s "$test_home/authored" "$test_home/Library/Logs/DiagnosticReports" ;;
            logs) mv "$test_home/Library/Logs" "$test_home/original"; ln -s "$test_home/authored" "$test_home/Library/Logs" ;;
            library) mv "$test_home/Library" "$test_home/original"; ln -s "$test_home/authored" "$test_home/Library" ;;
        esac
        run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
clean_user_essentials
[[ -f "$HOME/authored/report.txt" && -f "$HOME/authored/Logs/report.txt" ]] || exit 1
EOF
        [ "$status" -eq 0 ] || { echo "$variant: $output"; return 1; }
    done
}

@test "user logs recheck the DiagnosticReports root after sizing and at the final sink" {
    local phase
    for phase in sizing sink preview replacement; do
        local test_home="$BATS_TEST_TMPDIR/log-race-$phase"
        mkdir -p "$test_home/Library/Logs/DiagnosticReports" "$test_home/authored"
        printf 'old' > "$test_home/Library/Logs/DiagnosticReports/report.txt"
        printf 'keep' > "$test_home/authored/report.txt"
        run env HOME="$test_home" PHASE="$phase" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
[[ "$PHASE" != preview ]] || DRY_RUN=true
record_dry_run_cleanup_target() { touch "$HOME/unsafe-preview"; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
retarget_logs() {
    if [[ ! -L "$HOME/Library/Logs/DiagnosticReports" ]]; then
        mv "$HOME/Library/Logs/DiagnosticReports" "$HOME/original-reports"
        if [[ "$PHASE" == replacement ]]; then
            mv "$HOME/authored" "$HOME/Library/Logs/DiagnosticReports"
        else
            ln -s "$HOME/authored" "$HOME/Library/Logs/DiagnosticReports"
        fi
    fi
}
if [[ "$PHASE" != sink ]]; then
    get_cleanup_path_size_kb() { retarget_logs; printf '1\n'; }
else
    eval "$(declare -f safe_remove | sed '1s/safe_remove/_original_safe_remove/')"
    safe_remove() { retarget_logs; _original_safe_remove "$@"; }
fi
clean_user_essentials
if [[ "$PHASE" == replacement ]]; then
    [[ -f "$HOME/Library/Logs/DiagnosticReports/report.txt" ]] || exit 1
else
    [[ -L "$HOME/Library/Logs/DiagnosticReports" && -f "$HOME/authored/report.txt" ]] || exit 1
fi
[[ ! -e "$HOME/unsafe-preview" ]] || exit 1
EOF
        [ "$status" -eq 0 ] || { echo "$phase: $output"; return 1; }
    done
}

@test "standalone diagnostic logs preserve redirected roots" {
    local relative=Library/DiagnosticReports mode
        for mode in link replacement ordinary; do
            local test_home="$BATS_TEST_TMPDIR/${relative//\//_}-$mode"
            mkdir -p "$test_home/$relative" "$test_home/authored"
            printf 'old' > "$test_home/$relative/report.txt"
            printf 'keep' > "$test_home/authored/report.txt"
            run env HOME="$test_home" RELATIVE="$relative" MODE="$mode" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
safe_clean() { :; }
_clean_incomplete_downloads() { :; }
clean_support_app_data() { :; }
clean_group_container_caches() { :; }
clean_handoff_pasteboard_cache() { :; }
if [[ "$MODE" == link ]]; then
    mv "$HOME/$RELATIVE" "$HOME/original"
    ln -s "$HOME/authored" "$HOME/$RELATIVE"
elif [[ "$MODE" == replacement ]]; then
    get_cleanup_path_size_kb() {
        mv "$HOME/$RELATIVE" "$HOME/original"
        mv "$HOME/authored" "$HOME/$RELATIVE"
        printf '1\n'
    }
fi
clean_app_caches
case "$MODE" in
    link) [[ -f "$HOME/authored/report.txt" ]] || exit 1 ;;
    replacement) [[ -f "$HOME/$RELATIVE/report.txt" ]] || exit 1 ;;
    ordinary) [[ ! -e "$HOME/$RELATIVE/report.txt" ]] || exit 1 ;;
esac
EOF
            [ "$status" -eq 0 ] || { echo "$relative $mode: $output"; return 1; }
        done
}

@test "log cleanup entrypoints preserve cancellation statuses" {
    local relative cancel_rc
    for relative in Library/Logs Library/DiagnosticReports; do
        for cancel_rc in 124 130 143; do
            local test_home="$BATS_TEST_TMPDIR/${relative//\//_}-$cancel_rc"
            mkdir -p "$test_home/$relative"
            touch "$test_home/$relative/report.txt"
            run env HOME="$test_home" RELATIVE="$relative" CANCEL_RC="$cancel_rc" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
safe_clean() { :; }
safe_clean_guarded() { return "$CANCEL_RC"; }
clean_trash() { touch "$HOME/continued"; }
_clean_incomplete_downloads() { touch "$HOME/continued"; }
case "$RELATIVE" in
    Library/Logs) clean_user_essentials ;;
    Library/DiagnosticReports) clean_app_caches ;;
esac
EOF
            [ "$status" -eq "$cancel_rc" ] || { echo "$relative: $output"; return 1; }
            [[ ! -e "$test_home/continued" ]] || return 1
        done
    done
}

@test "a custom whitelist still protects system caches, Kitty, Poetry virtualenvs, the renv cache, pnpm dlx and llama.cpp models" {
    # clean_user_essentials sweeps every child of ~/Library/Caches, and
    # load_mole_whitelist replaces DEFAULT_WHITELIST_PATTERNS wholesale once a
    # user saves one entry of their own. Anything that breaks macOS search,
    # fonts or iCloud, or that holds live interpreters rather than downloads,
    # has to survive that replacement.
    local test_home="$HOME/custom-whitelist-home"
    mkdir -p "$test_home/.config/mole" \
        "$test_home/Library/Caches/com.apple.spotlight" \
        "$test_home/Library/Caches/com.apple.FontRegistry" \
        "$test_home/Library/Caches/CloudKit" \
        "$test_home/Library/Caches/kitty/graphics-cache" \
        "$test_home/Library/Caches/pypoetry/virtualenvs/proj-abc123" \
        "$test_home/Library/Caches/org.R-project.R/R/renv/cache/v5/pkg" \
        "$test_home/Library/Caches/pnpm/dlx/abc123" \
        "$test_home/Library/Caches/llama.cpp" \
        "$test_home/Library/Caches/com.example.unprotected"
    printf '%s\n' "$test_home/.cache/keep-my-own-thing/*" > "$test_home/.config/mole/whitelist"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
load_mole_whitelist "$HOME"
for probe in \
    "$HOME/Library/Caches/com.apple.spotlight" \
    "$HOME/Library/Caches/com.apple.FontRegistry" \
    "$HOME/Library/Caches/CloudKit" \
    "$HOME/Library/Caches/kitty" \
    "$HOME/Library/Caches/kitty/graphics-cache" \
    "$HOME/Library/Caches/pypoetry/virtualenvs/proj-abc123" \
    "$HOME/Library/Caches/org.R-project.R/R/renv/cache/v5/pkg" \
    "$HOME/Library/Caches/org.R-project.R" \
    "$HOME/Library/Caches/pnpm/dlx/abc123" \
    "$HOME/Library/Caches/pnpm" \
    "$HOME/Library/Caches/llama.cpp" \
    "$HOME/Library/Caches/llama.cpp/model-Q4_K_M.gguf" \
    "$HOME/Library/Caches/com.example.unprotected"; do
    if is_path_whitelisted "$probe"; then
        printf 'PROTECTED=%s\n' "${probe#"$HOME"/}"
    else
        printf 'EXPOSED=%s\n' "${probe#"$HOME"/}"
    fi
done
# The user's own entry must survive too.
is_path_whitelisted "$HOME/.cache/keep-my-own-thing/x" && printf 'CUSTOM_KEPT\n'
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # The one ordinary cache is the positive control: the sweep must still
    # reach it, or the probes above prove nothing.
    [[ "$output" == *"EXPOSED=Library/Caches/com.example.unprotected"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$(grep -c "EXPOSED=" <<< "$output")" -eq 1 ]] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"PROTECTED=Library/Caches/com.apple.spotlight"* ]] || return 1
    [[ "$output" == *"PROTECTED=Library/Caches/kitty"* ]] || return 1
    [[ "$output" == *"PROTECTED=Library/Caches/kitty/graphics-cache"* ]] || return 1
    [[ "$output" == *"PROTECTED=Library/Caches/pypoetry/virtualenvs/proj-abc123"* ]] || return 1
    [[ "$output" == *"PROTECTED=Library/Caches/org.R-project.R/R/renv/cache/v5/pkg"* ]] || return 1
    # The sweep removes top-level children of ~/Library/Caches, so the parent
    # is the path that actually has to hold.
    [[ "$output" == *"PROTECTED=Library/Caches/org.R-project.R"$'\n'* ]] || return 1
    [[ "$output" == *"PROTECTED=Library/Caches/pnpm/dlx/abc123"* ]] || return 1
    [[ "$output" == *"PROTECTED=Library/Caches/pnpm"$'\n'* ]] || return 1
    [[ "$output" == *"PROTECTED=Library/Caches/llama.cpp"$'\n'* ]] || return 1
    [[ "$output" == *"PROTECTED=Library/Caches/llama.cpp/model-Q4_K_M.gguf"* ]] || return 1
    [[ "$output" == *"CUSTOM_KEPT"* ]] || return 1
    rm -rf "$test_home"
}

@test "Android Studio Local History survives cleanup under a default and a custom whitelist" {
    run env HOME="$HOME/android-history" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
google="$HOME/Library/Caches/Google"
mkdir -p "$HOME/.config/mole"
for mode in default custom; do
    if [[ "$mode" == custom ]]; then
        printf '%s\n' "$HOME/.cache/custom" > "$HOME/.config/mole/whitelist"
    fi
    load_mole_whitelist "$HOME"
    for studio in "$google/AndroidStudio2025.1" "$google/AndroidStudioPreview2026.1"; do
        for path in "$studio/LocalHistory" "$studio/LocalHistory/changes.storageData" \
            "$studio/caches" "$studio/caches/records.dat" "$studio" "$google"; do
            is_path_whitelisted "$path" || { echo "$mode exposed $path"; exit 1; }
        done
        ! is_path_whitelisted "$studio/index" || { echo "$mode kept the index"; exit 1; }
    done
    ! is_path_whitelisted "$google/Chrome/Default/Cache" || exit 1
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "the user cache sweep keeps JetBrains Local History even with a custom whitelist" {
    # A saved custom whitelist replaces the default JetBrains row, so only app
    # protection keeps the folder that holds Local History.
    local fixture="$HOME/jetbrains-sweep-home"
    local ide="$fixture/Library/Caches/JetBrains/GoLand2025.2"
    mkdir -p "$fixture/.config/mole" "$ide/LocalHistory" "$ide/caches" \
        "$fixture/Library/Caches/com.example.disposable"
    printf 'history\n' > "$ide/LocalHistory/changes.storageData"
    printf 'records\n' > "$ide/caches/records.dat"
    printf 'cache\n' > "$fixture/Library/Caches/com.example.disposable/data"
    printf '%s\n' "$fixture/.cache/keep-my-own-thing/*" > "$fixture/.config/mole/whitelist"

    run env -u DENO_DIR HOME="$fixture" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
ps() { printf '  PID  PPID COMM ARGS\n'; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$ide/LocalHistory/changes.storageData" ] || { echo "$output"; return 1; }
    [ -f "$ide/caches/records.dat" ] || { echo "$output"; return 1; }
    [ ! -e "$fixture/Library/Caches/com.example.disposable/data" ] || { echo "$output"; return 1; }
    rm -rf "$fixture"
}

@test "Android Studio indexes stay while any of its channels runs or cannot be checked" {
    run env HOME="$HOME/android-running" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
index="$HOME/Library/Caches/Google/AndroidStudio2026.1/index"
mkdir -p "$index"
note_activity() { :; }
mole_defer_cleanup_family() { echo "DEFER:$1"; }
safe_clean() { echo "CLEAN:$1"; }
running=""
pgrep() {
    [[ "$running" != unknown ]] || return 3
    # Without -a, pgrep leaves out its own ancestors: Mole run from the
    # terminal inside Android Studio would read it as idle.
    [[ " $* " == *" -a "* ]] || return 1
    local pattern="${*: -1}"
    [[ "$running" =~ $pattern ]] && echo 42
}
clean() {
    _dev_safe_clean_owner_absent_cache _android_studio_process_state "Android Studio" \
        ~/Library/Caches/Google/AndroidStudio*/* "Android Studio cache"
}
running="/Applications/Android Studio.app/Contents/MacOS/studio"; echo "stable $(clean)"
running="/Applications/Android Studio Preview.app/Contents/MacOS/studio"; echo "preview $(clean)"
running=unknown; echo "unknown $(clean)"
running="/Applications/Other.app/Contents/MacOS/other"; echo "idle $(clean)"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"stable DEFER:Android Studio"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"preview DEFER:Android Studio"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"unknown "*"process state unknown"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"idle CLEAN:"*"/AndroidStudio2026.1/index"* ]] || { echo "$output"; return 1; }
    [[ "$(grep -c 'CLEAN:' <<< "$output")" -eq 1 ]] || { echo "$output"; return 1; }
}

@test "the user cache sweep keeps Buzz models and plugins even with a custom whitelist" {
    # Buzz keeps downloaded Whisper models, installed plugins and the user's
    # presentation CSS under ~/Library/Caches/Buzz, the folder its FAQ points
    # users to. clean_user_essentials removes whole children of
    # ~/Library/Caches, and a saved custom whitelist replaces the defaults, so
    # only the always-merged safety list can keep the folder.
    local fixture="$HOME/buzz-sweep-home"
    mkdir -p "$fixture/.config/mole" \
        "$fixture/Library/Caches/Buzz/models/whisper" \
        "$fixture/Library/Caches/Buzz/plugins/example" \
        "$fixture/Library/Caches/com.example.disposable"
    printf 'weights\n' > "$fixture/Library/Caches/Buzz/models/whisper/large-v3.pt"
    printf 'plugin\n' > "$fixture/Library/Caches/Buzz/plugins/example/plugin.py"
    printf 'cache\n' > "$fixture/Library/Caches/com.example.disposable/data"
    printf '%s\n' "$fixture/.cache/keep-my-own-thing/*" > "$fixture/.config/mole/whitelist"

    run env -u DENO_DIR HOME="$fixture" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
ps() { printf '  PID  PPID COMM ARGS\n'; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
clean_user_essentials
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    # The ordinary cache is the positive control: the sweep really ran.
    [ ! -e "$fixture/Library/Caches/com.example.disposable/data" ] || {
        echo "$output"
        return 1
    }
    [ -f "$fixture/Library/Caches/Buzz/models/whisper/large-v3.pt" ] || {
        echo "$output"
        return 1
    }
    [ -f "$fixture/Library/Caches/Buzz/plugins/example/plugin.py" ] || return 1
    rm -rf "$fixture"
}

@test "clean_trash dry run stays silent for compiled-model-only items" {
    mkdir -p "$HOME/.Trash/model/com.apple.e5rt.e5bundlecache"
    touch "$HOME/.Trash/model/com.apple.e5rt.e5bundlecache/weights.bin"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
stop_section_spinner() { :; }
note_activity() { :; }
record_dry_run_cleanup_target() { echo "UNEXPECTED_RECORD:$1"; }
get_path_size_kb() { echo "UNEXPECTED_SIZE"; return 1; }
clean_trash
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == "" ]] || return 1
    rm -rf "$HOME/.Trash/model"
}

@test "clean_user_essentials empties trash directly without Finder prompt" {
    mkdir -p "$HOME/.Trash"
    touch "$HOME/.Trash/one.tmp" "$HOME/.Trash/two.tmp"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
safe_clean() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
debug_log() { :; }
osascript() {
    echo "FAIL: osascript called, should be direct delete" >&2
    return 1
}
export -f osascript
safe_remove() {
    local target="$1"
    /bin/rm -rf "$target"
    return 0
}

safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${!#}"
    local -a targets=("${@:1:$#-1}")
    local -a kept=()
    local target
    for target in "${targets[@]}"; do
        if "$guard" "$target"; then
            kept+=("$target")
        fi
    done
    if [[ ${#kept[@]} -eq 0 ]]; then
        return 75
    fi
    safe_clean "${kept[@]}" "$label"
}
clean_user_essentials
[[ ! -e "$HOME/.Trash/one.tmp" ]] || exit 1
[[ ! -e "$HOME/.Trash/two.tmp" ]] || exit 1
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Trash · emptied, 2 items"* ]] || return 1
    [[ "$output" != *"osascript called"* ]]
}

@test "clean_trash reports skipped items instead of silent partial empty (#1517)" {
    mkdir -p "$HOME/.Trash"
    touch "$HOME/.Trash/one.tmp" "$HOME/.Trash/two.tmp"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
debug_log() { :; }
safe_remove() {
    local target="$1"
    [[ "$target" == *"/two.tmp" ]] && return 1
    rm -f "$target"
    return 0
}

clean_trash
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Trash · removed 1 item, 1 could not be removed"* ]] || return 1
    [[ -e "$HOME/.Trash/two.tmp" ]] || return 1
    [[ ! -e "$HOME/.Trash/one.tmp" ]]
}

@test "clean_trash adds emptied items and their size to the run total" {
    local test_home
    test_home=$(mktemp -d "$HOME/trash-totals.XXXXXX")

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_CURRENT_COMMAND=clean \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=false
note_activity() { :; }
fill_trash() {
    mkdir -p "$HOME/.Trash"
    local name
    for name in a b; do
        dd if=/dev/urandom of="$HOME/.Trash/$name" bs=4096 count=4 2> /dev/null
    done
    files_cleaned=0 total_size_cleaned=0 total_items=0
}

fill_trash
clean_trash
echo "emptied=$files_cleaned:$total_size_cleaned:$total_items"

# Ctrl-C on the second item keeps the first one in the total.
fill_trash
removals=0
safe_remove() {
    removals=$((removals + 1))
    [[ $removals -eq 1 ]] || return 130
    rm -f "$1"
}
rc=0
clean_trash || rc=$?
echo "interrupted=$files_cleaned:$total_size_cleaned:$total_items rc=$rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"emptied=2:32:1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"interrupted=1:16:1 rc=130"* ]] || { echo "$output"; return 1; }
}

@test "clean_trash removes input-method leftovers already in Trash (#1517)" {
    rm -rf "$HOME/.Trash" # SAFE: reset this test's temporary HOME fixture before populating it
    mkdir -p "$HOME/.Trash/Input Methods"
    touch "$HOME/.Trash/com.sogou.inputmethod.sogou.plist"
    touch "$HOME/.Trash/com.tencent.inputmethod.QQInput.plist"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
debug_log() { :; }

clean_trash
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Trash · emptied, 3 items"* ]] || return 1
    [[ ! -e "$HOME/.Trash/com.sogou.inputmethod.sogou.plist" ]] || return 1
    [[ ! -e "$HOME/.Trash/com.tencent.inputmethod.QQInput.plist" ]] || return 1
    [[ ! -d "$HOME/.Trash/Input Methods" ]]
}

@test "clean_trash dry run previews protected-name Trash items real mode empties (#1517)" {
    rm -rf "$HOME/.Trash" # SAFE: reset this test's temporary HOME fixture before populating it
    mkdir -p "$HOME/.Trash/Input Methods"
    touch "$HOME/.Trash/com.sogou.inputmethod.sogou.plist"
    touch "$HOME/.Trash/com.tencent.inputmethod.QQInput.plist"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
eval "$(awk '/^register_dry_run_cleanup_target\(\)/,/^}/' "$PROJECT_ROOT/bin/clean.sh")"
eval "$(awk '/^record_dry_run_cleanup_target\(\)/,/^}/' "$PROJECT_ROOT/bin/clean.sh")"
append_dry_run_cleanup_target() { :; }
CLEAN_PREVIEW_LEDGER_FILE="$HOME/.ledger"
: > "$CLEAN_PREVIEW_LEDGER_FILE"
DRY_RUN=true
stop_section_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
clean_trash
EOF

    rm -rf "$HOME/.Trash" "$HOME/.ledger" # SAFE: test fixture HOME
    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Trash · would empty, 3 items"* ]]
}

@test "clean_trash previews and removes dangling symlinks without leaving them behind" {
    local test_home="$HOME/trash-dangling-symlink-home"
    rm -rf "$test_home" # SAFE: reset this test's temporary HOME fixture
    mkdir -p "$test_home/.Trash" "$test_home/keep_dir"
    printf 'keep\n' > "$test_home/keep_dir/keep.txt"
    ln -s "$test_home/nonexistent/target" "$test_home/.Trash/dangling_link"
    ln -s "$test_home/keep_dir" "$test_home/.Trash/live_link"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
eval "$(awk '/^register_dry_run_cleanup_target\(\)/,/^}/' "$PROJECT_ROOT/bin/clean.sh")"
eval "$(awk '/^append_dry_run_cleanup_target\(\)/,/^}/' "$PROJECT_ROOT/bin/clean.sh")"
eval "$(awk '/^record_dry_run_cleanup_target\(\)/,/^}/' "$PROJECT_ROOT/bin/clean.sh")"
CLEAN_PREVIEW_LEDGER_FILE="$HOME/.ledger"
: > "$CLEAN_PREVIEW_LEDGER_FILE"
DRY_RUN=true
stop_section_spinner() { :; }
start_section_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
clean_trash
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Trash · would empty, 2 items"* ]] || {
        echo "$output"
        return 1
    }
    [[ -L "$test_home/.Trash/dangling_link" ]] || {
        echo "dry-run removed dangling_link"
        return 1
    }
    [[ -L "$test_home/.Trash/live_link" ]] || {
        echo "dry-run removed live_link"
        return 1
    }
    tr '\0' '\n' < "$test_home/.ledger" > "$test_home/.ledger.lines"
    grep -Fxq "$test_home/.Trash/dangling_link" "$test_home/.ledger.lines" || {
        echo "dry-run ledger missed dangling_link"
        return 1
    }

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
debug_log() { :; }
clean_trash
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Trash · emptied, 2 items"* ]] || {
        echo "$output"
        return 1
    }
    [[ ! -L "$test_home/.Trash/dangling_link" && ! -e "$test_home/.Trash/dangling_link" ]] || {
        echo "dangling_link remained on disk"
        return 1
    }
    [[ ! -L "$test_home/.Trash/live_link" && ! -e "$test_home/.Trash/live_link" ]] || {
        echo "live_link remained on disk"
        return 1
    }
    [[ -f "$test_home/keep_dir/keep.txt" ]] || {
        echo "live_link target was damaged"
        return 1
    }

    # A second pass must see an empty Trash rather than repeating "emptied, 1 item".
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
debug_log() { :; }
clean_trash
EOF

    rm -rf "$test_home" # SAFE: test fixture HOME
    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == "" ]] || {
        echo "second pass unexpectedly reported: $output"
        return 1
    }
}

@test "clean_trash dry run stops when the final Trash validation times out" {
    rm -rf "$HOME/.Trash" # SAFE: reset this test's temporary HOME fixture before populating it
    mkdir -p "$HOME/.Trash"
    touch "$HOME/.Trash/one.tmp" "$HOME/.Trash/two.tmp"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_CURRENT_COMMAND=clean /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=true
stop_section_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
validate_path_for_deletion() {
    echo "VALIDATE:$1"
    return 124
}
record_dry_run_cleanup_target() { echo "UNEXPECTED_RECORD:$1"; }
rc=0
clean_trash || rc=$?
printf 'RC=%s CANCEL=%s\n' "$rc" "${MOLE_CLEAN_CANCEL_STATUS:-0}"
EOF

    rm -rf "$HOME/.Trash" # SAFE: test fixture HOME
    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=124 CANCEL=124"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_RECORD"* ]] || return 1
    [[ "$output" != *"would empty"* ]] || return 1
    local validate_calls
    validate_calls=$(grep -c '^VALIDATE:' <<< "$output" || true)
    [ "$validate_calls" -eq 1 ]
}

@test "clean_trash dry run lists items whose sizing timed out or failed and cancels only on a signal" {
    # The real run sizes inside safe_remove and still empties an item whose
    # size probe timed out or failed. The preview must list the same items with
    # an unknown size and keep later sections running; only a signal cancels.
    local case_home="$HOME/trash-size-failure"
    rm -rf "$case_home" # SAFE: reset this test's own fixture under the temporary HOME
    mkdir -p "$case_home/.Trash/bigdir" "$case_home/.Trash/small"
    touch "$case_home/.Trash/bigdir/blob" "$case_home/.Trash/small/note"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_CURRENT_COMMAND=clean \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
stop_section_spinner() { :; }
note_activity() { :; }
debug_log() { :; }
is_path_whitelisted() { return 1; }
validate_path_for_deletion() { return 0; }
get_path_size_kb() {
    if [[ "$1" == */bigdir || "${SIZE_FAIL_ALL:-0}" == 1 ]]; then
        return "$SIZE_RC"
    fi
    echo 8
}
record_dry_run_cleanup_target() {
    printf '%s:%s:%s\n' "${1##*/}" "$2" "$4" >> "$HOME/recorded"
}
safe_remove() {
    printf '%s\n' "${1##*/}" >> "$HOME/removed"
    return 0
}

for scenario in 124:0 1:0 130:1 143:1; do
    SIZE_RC="${scenario%%:*}"
    SIZE_FAIL_ALL="${scenario##*:}"
    MOLE_CLEAN_CANCEL_STATUS=0
    MOLE_CLEAN_SIZING_TIMEOUTS=0
    : > "$HOME/recorded"
    : > "$HOME/removed"
    DRY_RUN=true
    rc=0
    clean_trash > "$HOME/dry.out" || rc=$?
    rows=$(grep -c 'would empty, 2 items' "$HOME/dry.out" || true)
    printf 'SCENARIO=%s RC=%s CANCEL=%s PARTIAL=%s ROWS=%s RECORDED=[%s]\n' \
        "$scenario" "$rc" "$MOLE_CLEAN_CANCEL_STATUS" "$MOLE_CLEAN_SIZING_TIMEOUTS" "$rows" \
        "$(sort "$HOME/recorded" | tr '\n' ',')"
    if [[ "$rc" -eq 0 ]]; then
        DRY_RUN=false
        clean_trash > /dev/null
        previewed=$(cut -d: -f1 "$HOME/recorded" | sort | tr '\n' ',')
        removed=$(sort "$HOME/removed" | tr '\n' ',')
        [[ "$previewed" == "$removed" ]] || exit 1
        printf 'PARITY=%s\n' "$removed"
    fi
done
EOF

    rm -rf "$case_home" # SAFE: test fixture under the temporary HOME
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SCENARIO=124:0 RC=0 CANCEL=0 PARTIAL=1 ROWS=1 RECORDED=[bigdir:0:false,small:8:true,]"* ]] || { echo "$output"; return 1; }
    # A failure that is not a timeout (the item vanished) leaves nothing to
    # free, so it is listed as 0 and does not make the total a lower bound.
    [[ "$output" == *"SCENARIO=1:0 RC=0 CANCEL=0 PARTIAL=0 ROWS=1 RECORDED=[bigdir:0:true,small:8:true,]"* ]] || { echo "$output"; return 1; }
    [ "$(grep -c '^PARITY=bigdir,small,$' <<< "$output")" -eq 2 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SCENARIO=130:1 RC=130 CANCEL=130 PARTIAL=0 ROWS=0 RECORDED=[]"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SCENARIO=143:1 RC=143 CANCEL=143 PARTIAL=0 ROWS=0 RECORDED=[]"* ]] || { echo "$output"; return 1; }
}

@test "clean_trash dry run lists an item whose size probe skipped an unreadable child" {
    # du exits 1 when a child directory is unreadable, and get_path_size_kb
    # refuses to call that partial number a size. The preview used to return
    # silently and drop the whole Trash row while the real run emptied it.
    local case_home="$HOME/trash-unreadable-child"
    chmod -R u+rwx "$case_home" 2> /dev/null || true
    rm -rf "$case_home" # SAFE: reset this test's own fixture under the temporary HOME
    mkdir -p "$case_home/.Trash/locked/inner" "$case_home/.Trash/plain"
    touch "$case_home/.Trash/locked/inner/secret" "$case_home/.Trash/plain/note"
    chmod 000 "$case_home/.Trash/locked/inner"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_CURRENT_COMMAND=clean \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=true
stop_section_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
size_rc=0
get_path_size_kb "$HOME/.Trash/locked" > /dev/null 2>&1 || size_rc=$?
printf 'PROBE_RC=%s\n' "$size_rc"
rc=0
clean_trash || rc=$?
printf 'RC=%s CANCEL=%s\n' "$rc" "${MOLE_CLEAN_CANCEL_STATUS:-0}"
EOF

    chmod -R u+rwx "$case_home"
    rm -rf "$case_home" # SAFE: test fixture under the temporary HOME
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PROBE_RC=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Trash · would empty, 2 items"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0 CANCEL=0"* ]] || { echo "$output"; return 1; }
}

@test "clean_user_essentials keeps Mole runtime logs while cleaning other user logs" {
    mkdir -p "$HOME/Library/Logs/mole"
    mkdir -p "$HOME/Library/Logs/OtherApp"
    touch "$HOME/Library/Logs/mole/operations.log"
    touch "$HOME/Library/Logs/OtherApp/old.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=false
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
safe_clean() {
    local path=""
    for path in "${@:1:$#-1}"; do
        if should_protect_path "$path"; then
            continue
        fi
        /bin/rm -rf "$path"
    done
}

safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${!#}"
    local -a targets=("${@:1:$#-1}")
    local -a kept=()
    local target
    for target in "${targets[@]}"; do
        if "$guard" "$target"; then
            kept+=("$target")
        fi
    done
    if [[ ${#kept[@]} -eq 0 ]]; then
        return 75
    fi
    safe_clean "${kept[@]}" "$label"
}
clean_user_essentials

[[ -d "$HOME/Library/Logs/mole" ]] || exit 1
[[ -f "$HOME/Library/Logs/mole/operations.log" ]] || exit 1
[[ ! -e "$HOME/Library/Logs/OtherApp/old.log" ]]
EOF

    [ "$status" -eq 0 ]
}

@test "clean_app_caches includes macOS system caches" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
stop_section_spinner() { :; }
start_section_spinner() { :; }
safe_clean() { echo "$2"; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_app_caches
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Saved application states"* ]] || [[ "$output" == *"App caches"* ]]
}

@test "clean_app_caches does not clean Autosave Information" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
stop_section_spinner() { :; }
start_section_spinner() { :; }
safe_clean() { echo "$2|$1"; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_app_caches
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"Autosave information"* ]] || return 1
    [[ "$output" != *"Library/Autosave Information"* ]]
}

@test "clean_app_caches does not clean Calendar cache (#1508)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
stop_section_spinner() { :; }
start_section_spinner() { :; }
safe_clean() { echo "$2|$1"; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_app_caches
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"Calendar cache"* ]] || return 1
    [[ "$output" != *"Library/Calendars/Calendar Cache"* ]]
}

@test "clean_app_caches includes additional Apple cache families" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
stop_section_spinner() { :; }
start_section_spinner() { :; }
safe_clean() { echo "$2"; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_app_caches
EOF

    [ "$status" -eq 0 ] || return 1
    # The E5RT bundle cache is deliberately no longer a cleanup target: see
    # holds_compiled_model_cache(). Assert it first so the check cannot pass
    # vacuously on empty output.
    [[ "$output" != *"Apple Intelligence runtime cache"* ]] || return 1
    [[ "$output" == *"Apple Media Services cache"* ]] || return 1
    [[ "$output" == *"Duet Expert cache"* ]] || return 1
    [[ "$output" == *"Parsecd cache"* ]] || return 1
    [[ "$output" == *"Apple Python cache"* ]] || return 1
}

@test "clean_app_caches shows spinner during initial app cache scan" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { echo "SPIN_START:$1"; }
stop_section_spinner() { echo "SPIN_STOP"; }
safe_clean() { :; }
clean_support_app_data() { :; }
clean_group_container_caches() { :; }

clean_app_caches
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"SPIN_START:Scanning app caches..."* ]]
}

@test "clean_support_app_data targets crash reports and messages preview caches only" {
    local support_home="$HOME/support-cache-home-1"
    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "$2"; }
safe_find_delete() { echo "FIND:$1:$3:$4"; }
pgrep() { return 1; }

mkdir -p "$HOME/Library/Application Support/CrashReporter"
mkdir -p "$HOME/Library/Application Support/com.apple.idleassetsd"

clean_support_app_data

rm -rf "$HOME/Library/Application Support/CrashReporter"
rm -rf "$HOME/Library/Application Support/com.apple.idleassetsd"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"FIND:$support_home/Library/Application Support/CrashReporter:30:f"* ]] || return 1
    [[ "$output" != *"com.apple.idleassetsd"* ]] || return 1
    [[ "$output" != *"Aerial wallpaper videos"* ]] || return 1
    [[ "$output" == *"Messages sticker cache"* ]] || return 1
    [[ "$output" == *"Messages preview attachment cache"* ]] || return 1
    [[ "$output" == *"Messages preview sticker cache"* ]] || return 1
    [[ "$output" != *"Messages attachments"* ]]
}

@test "clean_support_app_data always cleans messages preview caches" {
    local support_home="$HOME/support-cache-home-2"
    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "$2"; }
safe_find_delete() { :; }
pgrep() { return 0; }

clean_support_app_data
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Messages sticker cache"* ]] || return 1
    [[ "$output" == *"Messages preview attachment cache"* ]] || return 1
    [[ "$output" == *"Messages preview sticker cache"* ]]
}

@test "support cleanup stops on scan signals but continues after ordinary failures and timeouts" {
    for scan_rc in 0 1 124 130 143; do
        run env HOME="$HOME/support-scan-$scan_rc" PROJECT_ROOT="$PROJECT_ROOT" SCAN_RC="$scan_rc" \
            MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
mkdir -p "$HOME/Library/Application Support/CrashReporter"
safe_find_delete() { echo SCAN_REACHED; return "$SCAN_RC"; }
safe_clean() { printf 'LATER:%s\n' "${*: -1}"; }
rc=0; clean_support_app_data || rc=$?
printf 'RC=%s\n' "$rc"
EOF
        [ "$status" -eq 0 ] || return 1
        [[ "$output" == *SCAN_REACHED* ]] || return 1
        case "$scan_rc" in
            130 | 143)
                [[ "$output" == *"RC=$scan_rc"* ]] || return 1
                [[ "$output" != *LATER:* ]] || return 1
                ;;
            *)
                [[ "$output" == *"RC=0"* ]] || return 1
                [[ "$output" == *"LATER:Messages sticker cache"* ]] || return 1
                ;;
        esac
    done
}

@test "app cache cleanup propagates support signals before the next cache group" {
    for support_rc in 0 1 124 130 143; do
        run env HOME="$HOME/support-parent-$support_rc" PROJECT_ROOT="$PROJECT_ROOT" SUPPORT_RC="$support_rc" \
            MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
safe_clean() { :; }
_clean_user_log_directory() { :; }
_clean_incomplete_downloads() { :; }
clean_support_app_data() { echo SUPPORT_REACHED; return "$SUPPORT_RC"; }
# Stop at this existing boundary so the positive control does not scan real containers.
_clean_wallpaper_renders() { echo NEXT_GROUP; return 7; }
rc=0; clean_app_caches || rc=$?
printf 'RC=%s\n' "$rc"
EOF
        [ "$status" -eq 0 ] || return 1
        [[ "$output" == *SUPPORT_REACHED* ]] || return 1
        case "$support_rc" in
            130 | 143)
                [[ "$output" == *"RC=$support_rc"* ]] || return 1
                [[ "$output" != *NEXT_GROUP* ]] || return 1
                ;;
            *)
                [[ "$output" == *"RC=7"* ]] || return 1
                [[ "$output" == *NEXT_GROUP* ]] || return 1
                ;;
        esac
    done
}

@test "clean_app_caches never hands a third-party container to safe_clean" {
    # The previous version mocked safe_clean to a no-op and asserted only that
    # "App caches" was absent from empty output, so it could not fail. It also
    # could not test what its name claimed: clean_app_caches walks a fixed list of
    # Apple container paths and never enumerates arbitrary bundle ids, so the
    # com.example.app fixture was never in scope either way.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
safe_clean() { echo "CLEAN:$1"; }
files_cleaned=0
total_size_cleaned=0
total_items=0
mkdir -p "$HOME/Library/Containers/com.example.app/Data/Library/Caches"
touch "$HOME/Library/Containers/com.example.app/Data/Library/Caches/test.cache"
clean_app_caches
EOF

    [ "$status" -eq 0 ]
    # Positive control: without it every assertion below is true on empty output.
    [[ "$output" == *"CLEAN:"*"Containers/com.apple."* ]] || return 1
    [[ "$output" != *"com.example.app"* ]] || return 1
    [[ "$output" != *"Containers/com.example"* ]]
}

@test "clean_app_caches preserves nested E5RT caches in sandboxed apps" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=false
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
safe_remove() {
    /bin/rm -rf "$1"
}

container="$HOME/Library/Containers/com.example.ocr"
cache_dir="$container/Data/Library/Caches"
e5rt_parent="$cache_dir/com.example.ocr"
mkdir -p "$e5rt_parent/com.apple.e5rt.e5bundlecache" "$cache_dir/disposable"
touch "$e5rt_parent/com.apple.e5rt.e5bundlecache/model.e5" "$cache_dir/disposable/data.tmp"

total_size=0
total_size_partial=false
cleaned_count=0
found_any=false
precise_size_limit=64
precise_size_used=0
process_container_cache "$container"

# Report state instead of asserting here: this script is fed to bash on stdin,
# and a child that drains the heredoc truncates whatever follows, so trailing
# in-script assertions can silently never run. Assert on $output below.
printf 'E5RT_KEPT=%s\n' "$([[ -f "$e5rt_parent/com.apple.e5rt.e5bundlecache/model.e5" ]] && echo yes || echo no)"
printf 'SIBLING_REMOVED=%s\n' "$([[ -e "$cache_dir/disposable" ]] && echo no || echo yes)"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"E5RT_KEPT=yes"* ]] || return 1
    [[ "$output" == *"SIBLING_REMOVED=yes"* ]] || return 1
}

@test "clean_app_caches skips expensive size scans for large sandboxed caches" {
    local large_home
    large_home=$(mktemp -d "${BATS_TEST_DIRNAME}/tmp-large-container.XXXXXX")
    run env HOME="$large_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
safe_clean() { :; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
get_path_size_kb() {
    printf 'SIZE:%s\n' "$1" >> "$size_trace"
    printf '7\n'
}
safe_remove() { return 0; }
files_cleaned=0
total_size_cleaned=0
total_items=0

size_trace="$HOME/size-trace"
mkdir -p "$HOME/Library/Containers/com.example.large/Data/Library/Caches"
for i in $(seq 1 101); do
    touch "$HOME/Library/Containers/com.example.large/Data/Library/Caches/file-$i.tmp"
done

clean_app_caches
printf 'SIZE_CALLS=%s\n' "$(wc -l < "$size_trace" 2> /dev/null || printf '0')"
EOF

    rm -rf "$large_home"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Sandboxed app caches"* ]] || return 1
    [[ "$output" == *"SIZE_CALLS=0"* ]]
}

@test "clean_application_support_logs counts nested directory contents in dry-run size summary" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
safe_remove() { :; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
files_cleaned=0
total_size_cleaned=0
total_items=0

mkdir -p "$HOME/Library/Application Support/TestApp/Code Cache/nested"
dd if=/dev/zero of="$HOME/Library/Application Support/TestApp/Code Cache/nested/data.bin" bs=1024 count=2 2> /dev/null

clean_application_support_logs
echo "TOTAL_KB=$total_size_cleaned"
rm -rf "$HOME/Library/Application Support"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Application Support logs/caches"* ]] || return 1
    local total_kb
    total_kb=$(printf '%s\n' "$output" | sed -n 's/.*TOTAL_KB=\([0-9][0-9]*\).*/\1/p' | tail -1)
    [[ -n "$total_kb" ]] || return 1
	[[ "$total_kb" -ge 2 ]]
}

@test "clean_application_support_logs reuses exact item sizes at removal" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
app_support_item_size_bytes() { printf '2048\n'; }
safe_remove() { printf 'REMOVE=%s SILENT=%s SIZE=%s\n' "$1" "$2" "${3:-missing}" >> "$HOME/remove-calls"; }
files_cleaned=0
total_size_cleaned=0
total_items=0

app_item="$HOME/Library/Application Support/TestApp/Code Cache/nested"
group_item="$HOME/Library/Group Containers/group.com.apple.contentdelivery/Logs/event.log"
mkdir -p "$app_item" "${group_item%/*}"
printf 'log\n' > "$group_item"

clean_application_support_logs
grep -Fx "REMOVE=$app_item SILENT=true SIZE=2" "$HOME/remove-calls"
grep -Fx "REMOVE=$group_item SILENT=true SIZE=2" "$HOME/remove-calls"
command rm -rf "$HOME/Library/Application Support/TestApp" \
    "$HOME/Library/Group Containers/group.com.apple.contentdelivery" \
    "$HOME/remove-calls"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"REMOVE=$HOME/Library/Application Support/TestApp/Code Cache/nested SILENT=true SIZE=2"* ]] || return 1
	[[ "$output" == *"REMOVE=$HOME/Library/Group Containers/group.com.apple.contentdelivery/Logs/event.log SILENT=true SIZE=2"* ]] || return 1
}

@test "clean_application_support_logs keeps caches of a running Electron app" {
    # Docker Desktop, VS Code and T3 Code hold <userData>/SingletonLock while
    # they run; their Code Cache and GPUCache were cleared under them.
    local support_home="$HOME/support-appsupport-running"
    rm -rf "$support_home"
    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
app_support_item_size_bytes() { printf '2048\n'; }
safe_remove() { printf 'REMOVE=%s\n' "$1" >> "$HOME/remove-calls"; }
files_cleaned=0
total_size_cleaned=0
total_items=0

support="$HOME/Library/Application Support"
mkdir -p "$support/Running App/Code Cache/js" "$support/Running App/GPUCache/data" \
    "$support/Quit App/Code Cache/js" "$support/Unreadable App/GPUCache/data" \
    "$support/Plain App/GPUCache/data"
ln -s "$(hostname)-$$" "$support/Running App/SingletonLock"
# A pid that cannot exist: a stale lock a crash left behind.
ln -s "$(hostname)-99999999" "$support/Quit App/SingletonLock"
ln -s "garbage" "$support/Unreadable App/SingletonLock"
clean_application_support_logs
cat "$HOME/remove-calls"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"REMOVE=$support_home/Library/Application Support/Running App/"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"REMOVE=$support_home/Library/Application Support/Unreadable App/"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"REMOVE=$support_home/Library/Application Support/Quit App/Code Cache/js"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"REMOVE=$support_home/Library/Application Support/Plain App/GPUCache/data"* ]] || { echo "$output"; return 1; }
}

@test "clean_application_support_logs keeps caches of a running Electron app that holds no SingletonLock" {
    # An Electron app that never asks for the single-instance lock (MongoDB
    # Compass) leaves no SingletonLock, but its helpers still run with
    # --user-data-dir=<userData>. One perl process stands in for a helper;
    # fd 3 is closed so a holder outliving the test cannot keep Bats waiting.
    local support_home="$HOME/support-appsupport-lockless"
    rm -rf "$support_home"
    local support="$support_home/Library/Application Support"
    mkdir -p "$support/Lockless App/Code Cache/js" "$support/Lockless App/GPUCache/data" \
        "$support/Lockless/GPUCache/data" "$support/Idle App/GPUCache/data"
    /usr/bin/perl -e 'sleep 30' -- --type=gpu-process \
        "--user-data-dir=$support/Lockless App" --shared-files 3>&- &
    local holder=$!

    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
app_support_item_size_bytes() { printf '2048\n'; }
safe_remove() { printf 'REMOVE=%s\n' "$1" >> "$HOME/remove-calls"; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_application_support_logs
cat "$HOME/remove-calls"
EOF
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"REMOVE=$support/Lockless App/"* ]] || { echo "$output"; return 1; }
    # A folder whose name is a prefix of the running one is not held by it.
    [[ "$output" == *"REMOVE=$support/Lockless/GPUCache/data"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"REMOVE=$support/Idle App/GPUCache/data"* ]] || { echo "$output"; return 1; }
}

@test "clean_application_support_logs keeps a lockless app's caches when pgrep cannot answer" {
    # pgrep exits 2 or more on an error; that is unknown, not "no owner".
    local support_home="$HOME/support-appsupport-pgrep-error"
    rm -rf "$support_home"
    local support="$support_home/Library/Application Support"
    mkdir -p "$support/Lockless App/GPUCache/data" "$support/Plain Folder/Crashpad/completed"
    touch "$support/Plain Folder/Crashpad/completed/report.dmp"
    mole_test_fake_command pgrep "exit 3"

    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
app_support_item_size_bytes() { printf '2048\n'; }
safe_remove() { printf 'REMOVE=%s\n' "$1" >> "$HOME/remove-calls"; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_application_support_logs
cat "$HOME/remove-calls"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"REMOVE=$support/Lockless App/"* ]] || { echo "$output"; return 1; }
    # A folder with no Code Cache or GPUCache is not asked, so it still goes.
    [[ "$output" == *"REMOVE=$support/Plain Folder/Crashpad/completed/report.dmp"* ]] || { echo "$output"; return 1; }
}

@test "clean_application_support_logs keeps a lockless app that starts after the scan" {
    # The first probe finds no owner; the app is up by the check before its
    # first cache folder, which must see it because nothing is cached.
    local support_home="$HOME/support-appsupport-late-start"
    rm -rf "$support_home"
    local support="$support_home/Library/Application Support"
    mkdir -p "$support/Lockless App/Code Cache/js" "$support/Lockless App/GPUCache/data" \
        "$support/Plain Folder/Crashpad/completed"
    touch "$support/Plain Folder/Crashpad/completed/report.dmp"
    local calls="$BATS_TEST_TMPDIR/pgrep.calls"
    mole_test_fake_command pgrep "echo call >> '$calls'
[[ \$(wc -l < '$calls') -gt 1 ]] && exit 0
exit 1"

    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
app_support_item_size_bytes() { printf '2048\n'; }
safe_remove() { printf 'REMOVE=%s\n' "$1" >> "$HOME/remove-calls"; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_application_support_logs
cat "$HOME/remove-calls"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(wc -l < "$calls")" -ge 2 ] || { echo "$output"; return 1; }
    [[ "$output" != *"REMOVE=$support/Lockless App/"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"REMOVE=$support/Plain Folder/Crashpad/completed/report.dmp"* ]] || { echo "$output"; return 1; }
}

@test "clean_application_support_logs stops the run when the owner probe is interrupted" {
    # An interrupted pgrep keeps its folder and records the cancellation, so
    # the next deletion sink refuses instead of cleaning on.
    local support_home="$HOME/support-appsupport-pgrep-signal"
    rm -rf "$support_home"
    local support="$support_home/Library/Application Support"
    mkdir -p "$support/Lockless App/GPUCache/data" "$support/Plain Folder/Crashpad/completed"
    touch "$support/Lockless App/GPUCache/data/blob" "$support/Plain Folder/Crashpad/completed/report.dmp"
    mole_test_fake_command pgrep "exit 130"

    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        MOLE_CURRENT_COMMAND=clean MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
app_support_item_size_bytes() { printf '2048\n'; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_application_support_logs || true
printf 'CANCEL=%s\n' "${MOLE_CLEAN_CANCEL_STATUS:-0}"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"CANCEL=130"* ]] || { echo "$output"; return 1; }
    [ -f "$support/Lockless App/GPUCache/data/blob" ] || { echo "$output"; return 1; }
    [ -f "$support/Plain Folder/Crashpad/completed/report.dmp" ] || { echo "$output"; return 1; }
}

@test "clean_application_support_logs preserves safe_remove fallback sizing when item or bulk size is unknown" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
app_support_item_size_bytes() { return 1; }
safe_remove() { printf 'REMOVE=%s SILENT=%s ARG3=%s\n' "$1" "$2" "${3-<unset>}" >> "$HOME/remove-calls"; }
files_cleaned=0
total_size_cleaned=0
total_items=0

item_file="$HOME/Library/Application Support/TestUnknownApp/Code Cache/single.bin"
bulk_dir="$HOME/Library/Application Support/TestUnknownBulkApp/Crashpad/completed"
group_item="$HOME/Library/Group Containers/group.com.apple.contentdelivery/Logs/small.log"
group_bulk="$HOME/Library/Group Containers/group.com.apple.contentdelivery/Library/Logs"
mkdir -p "${item_file%/*}" "$bulk_dir" "${group_item%/*}" "$group_bulk"
printf 'x\n' > "$item_file"
printf 'y\n' > "$group_item"
for i in $(seq 1 101); do
    touch "$bulk_dir/f-$i.dmp"
    touch "$group_bulk/g-$i.log"
done

clean_application_support_logs
cat "$HOME/remove-calls"
command rm -rf "$HOME/Library/Application Support/TestUnknownApp" \
    "$HOME/Library/Application Support/TestUnknownBulkApp" \
    "$HOME/Library/Group Containers/group.com.apple.contentdelivery" \
    "$HOME/remove-calls"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"REMOVE=$HOME/Library/Application Support/TestUnknownApp/Code Cache/single.bin SILENT=true ARG3=<unset>"* ]] || return 1
    [[ "$output" == *"REMOVE=$HOME/Library/Application Support/TestUnknownBulkApp/Crashpad/completed SILENT=true ARG3=<unset>"* ]] || return 1
    [[ "$output" == *"REMOVE=$HOME/Library/Group Containers/group.com.apple.contentdelivery/Logs/small.log SILENT=true ARG3=<unset>"* ]] || return 1
    [[ "$output" == *"REMOVE=$HOME/Library/Group Containers/group.com.apple.contentdelivery/Library/Logs SILENT=true ARG3=<unset>"* ]] || return 1
    [[ "$output" != *"ARG3=unknown"* ]] || return 1
}

@test "clean_application_support_logs uses bulk clean for large Application Support directories" {
    local support_home="$HOME/support-appsupport-bulk"
    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { echo "SPIN:$1"; }
stop_section_spinner() { :; }
note_activity() { :; }
safe_remove() { echo "REMOVE:$1"; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
bytes_to_human() { echo "0B"; }
files_cleaned=0
total_size_cleaned=0
total_items=0

mkdir -p "$HOME/Library/Application Support/adspower_global/Crashpad/completed"
for i in $(seq 1 101); do
    touch "$HOME/Library/Application Support/adspower_global/Crashpad/completed/file-$i.dmp"
done

clean_application_support_logs
rm -rf "$HOME/Library/Application Support"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"SPIN:Scanning Application Support... 1/1 [adspower_global, bulk clean]"* ]] || return 1
    [[ "$output" == *"Application Support logs/caches"* ]] || return 1
    [[ "$output" != *"151250 items"* ]] || return 1
    [[ "$output" != *"REMOVE:"* ]]
}

@test "clean_application_support_logs does not clean generic Application Support logs" {
    local support_home="$HOME/support-appsupport-generic-logs"
    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
safe_remove() { echo "REMOVE:$1"; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
files_cleaned=0
total_size_cleaned=0
total_items=0

mkdir -p "$HOME/Library/Application Support/TestApp/logs"
touch "$HOME/Library/Application Support/TestApp/logs/runtime.log"

clean_application_support_logs
test -f "$HOME/Library/Application Support/TestApp/logs/runtime.log"
rm -rf "$HOME/Library/Application Support"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"REMOVE:"* ]]
}

@test "clean_application_support_logs cleans Electron-style Cache only when cache markers exist" {
    local support_home="$HOME/support-appsupport-electron-cache"
    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
WHITELIST_PATTERNS=()
files_cleaned=0
total_size_cleaned=0
total_items=0

mkdir -p "$HOME/Library/Application Support/ElectronLike/Code Cache"
mkdir -p "$HOME/Library/Application Support/ElectronLike/Cache"
mkdir -p "$HOME/Library/Application Support/ElectronLike/CachedData"
touch "$HOME/Library/Application Support/ElectronLike/Code Cache/runtime.bin"
touch "$HOME/Library/Application Support/ElectronLike/Cache/http-cache"
touch "$HOME/Library/Application Support/ElectronLike/CachedData/v8-data"

mkdir -p "$HOME/Library/Application Support/PlainApp/Cache"
touch "$HOME/Library/Application Support/PlainApp/Cache/keep.db"

clean_application_support_logs

test ! -e "$HOME/Library/Application Support/ElectronLike/Code Cache/runtime.bin"
test ! -e "$HOME/Library/Application Support/ElectronLike/Cache/http-cache"
test ! -e "$HOME/Library/Application Support/ElectronLike/CachedData/v8-data"
test -e "$HOME/Library/Application Support/PlainApp/Cache/keep.db"
rm -rf "$HOME/Library/Application Support"
EOF

    [ "$status" -eq 0 ]
}

@test "clean_application_support_logs skips whitelisted application support directories" {
    local support_home="$HOME/support-appsupport-whitelist"
    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
safe_remove() { echo "REMOVE:$1"; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
WHITELIST_PATTERNS=("$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev")
files_cleaned=0
total_size_cleaned=0
total_items=0

mkdir -p "$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/Code Cache"
touch "$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/Code Cache/runtime.bin"

clean_application_support_logs
test -f "$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/Code Cache/runtime.bin"
rm -rf "$HOME/Library/Application Support"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"REMOVE:"* ]]
}

@test "app_support_entry_count_capped stops at cap without failing under pipefail" {
    local support_home="$HOME/support-appsupport-cap"
    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"

mkdir -p "$HOME/Library/Application Support/adspower_global/logs"
for i in $(seq 1 150); do
    touch "$HOME/Library/Application Support/adspower_global/logs/file-$i.log"
done

count=$(app_support_entry_count_capped "$HOME/Library/Application Support/adspower_global/logs" 1 101)
echo "COUNT=$count"
rm -rf "$HOME/Library/Application Support"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"COUNT=101"* ]]
}

@test "clean_group_container_caches keeps protected caches and cleans non-protected caches" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
files_cleaned=0
total_size_cleaned=0
total_items=0

mkdir -p "$HOME/Library/Group Containers/group.com.microsoft.teams/Library/Logs"
mkdir -p "$HOME/Library/Group Containers/group.com.microsoft.teams/Library/Caches"
mkdir -p "$HOME/Library/Group Containers/group.com.example.tool/Library/Caches"
echo "log" > "$HOME/Library/Group Containers/group.com.microsoft.teams/Library/Logs/log.txt"
echo "cache" > "$HOME/Library/Group Containers/group.com.microsoft.teams/Library/Caches/cache.db"
echo "cache" > "$HOME/Library/Group Containers/group.com.example.tool/Library/Caches/cache.db"

clean_group_container_caches

if [[ ! -e "$HOME/Library/Group Containers/group.com.microsoft.teams/Library/Logs/log.txt" ]] \
    && [[ -e "$HOME/Library/Group Containers/group.com.microsoft.teams/Library/Caches/cache.db" ]] \
    && [[ ! -e "$HOME/Library/Group Containers/group.com.example.tool/Library/Caches/cache.db" ]]; then
    echo "PASS"
else
    echo "FAIL"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Group Containers logs/caches"* ]] || return 1
	[[ "$output" == *"PASS"* ]]
}

@test "clean_group_container_caches reuses exact item sizes at removal" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
should_protect_data() { return 1; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
get_path_size_kb() { printf '77\n'; }
safe_remove() { printf 'REMOVE=%s SILENT=%s SIZE=%s\n' "$1" "$2" "$3"; }
files_cleaned=0
total_size_cleaned=0
total_items=0

item="$HOME/Library/Group Containers/group.com.example.tool/Library/Caches/cache.db"
mkdir -p "${item%/*}"
printf 'cache\n' > "$item"
clean_group_container_caches
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"REMOVE=$HOME/Library/Group Containers/group.com.example.tool/Library/Caches/cache.db SILENT=true SIZE=77"* ]] || return 1
}

@test "clean_group_container_caches dry run omits a live nested non-SQLite cache (#1471)" {
    local live_target="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/ComputerUse"
    local idle_target="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/IdleCache"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true \
        live_target="$live_target" idle_target="$idle_target" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
should_protect_data() { return 1; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() {
    printf '%s\n' "$*" >> "$lsof_trace"
    case "$*" in
        *"+D $live_target"*)
            printf 'p901\nf5\nn%s\n' "$live_file"
            return 0
            ;;
        *"+D $idle_target"*) return 1 ;;
        *) return 2 ;;
    esac
}
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { printf '77\n'; }
record_dry_run_cleanup_target() { printf 'PREVIEW=%s\n' "$1"; }
files_cleaned=0
total_size_cleaned=0
total_items=0

live_file="$live_target/segments/current/events.jsonl"
lsof_trace="$HOME/container-lsof-trace"
mkdir -p "${live_file%/*}"
mkdir -p "$idle_target"
printf 'event\n' > "$live_file"
printf 'idle\n' > "$idle_target/state.json"
clean_group_container_caches
test -f "$live_file" || exit 1
grep -qF "+D $live_target" "$lsof_trace" || exit 1
grep -qF "+D $idle_target" "$lsof_trace" || exit 1
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"PREVIEW=$live_target"* ]] || return 1
    [[ "$output" == *"PREVIEW=$idle_target"* ]] || return 1
}

@test "clean_group_container_caches dry run omits compiled model cache parents (#1471)" {
    local model_home
    model_home=$(mktemp -d "${BATS_TEST_DIRNAME}/tmp-model-group.XXXXXX")
    local model_parent="$model_home/Library/Group Containers/TEAM.com.example.shared/Library/Caches/Vision"
    local idle_target="$model_home/Library/Group Containers/TEAM.com.example.shared/Library/Caches/ZIdle"
    run env HOME="$model_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_DRY_RUN=1 \
        model_parent="$model_parent" idle_target="$idle_target" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
should_protect_data() { return 1; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
_mole_timeout_with_deadline() {
    [[ ! -f "$exhausted_marker" ]] || return 1
    printf '2\n'
}
lsof() {
    case "$*" in
        *"+D $model_parent"*)
            touch "$exhausted_marker"
            return 1
            ;;
        *"+D $idle_target"*) return 1 ;;
        *) return 2 ;;
    esac
}
run_with_timeout() { shift; "$@"; }
get_path_size_kb() { printf '7\n'; }
register_dry_run_cleanup_target() { printf 'REGISTER=%s\n' "$1"; }
append_dry_run_cleanup_target() { printf 'APPEND=%s\n' "$1"; }
files_cleaned=0
total_size_cleaned=0
total_items=0

exhausted_marker="$HOME/compiled-probe-spent-budget"
mkdir -p "$model_parent/com.apple.e5rt.e5bundlecache"
mkdir -p "$idle_target"
printf 'model\n' > "$model_parent/com.apple.e5rt.e5bundlecache/model.bin"
printf 'idle\n' > "$idle_target/state.json"
clean_group_container_caches
printf 'FILES=%s SIZE=%s ITEMS=%s EXISTS=%s\n' \
    "$files_cleaned" "$total_size_cleaned" "$total_items" \
    "$(test -d "$model_parent" && echo yes || echo no)"
EOF

    rm -rf "$model_home"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"FILES=1 SIZE=7 ITEMS=1 EXISTS=yes"* ]] || return 1
    [[ "$output" != *"REGISTER=$model_parent"* ]] || return 1
    [[ "$output" != *"APPEND=$model_parent"* ]] || return 1
    [[ "$output" == *"REGISTER=$idle_target"* ]] || return 1
    [[ "$output" == *"APPEND=$idle_target"* ]] || return 1
    [[ "$output" == *"Group Containers logs/caches"* ]] || return 1
}

@test "explicit App Container cleanup families expose one cumulative probe deadline (#1471)" {
    local fixture_home="$HOME/container-probe-deadline"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/app_caches.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
pgrep() {
    printf '%s\n' "$*" >> "$HOME/process-trace"
    return 1
}
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
bytes_to_human() { printf '0B\n'; }
clean_support_app_data() { :; }
safe_clean() {
    case "${*: -1}" in
        "Wallpaper agent cache" | "Microsoft Word container cache" | "UTM sandbox cache")
            [[ -n "${_MOLE_CONTAINER_CACHE_PROBE_DEADLINE+x}" ]] || {
                printf 'MISSING=%s\n' "${*: -1}"
                return 99
            }
            if [[ -z "$_MOLE_CONTAINER_CACHE_PROBE_DEADLINE" ]]; then
                _MOLE_CONTAINER_CACHE_PROBE_DEADLINE=4242
            elif [[ "$_MOLE_CONTAINER_CACHE_PROBE_DEADLINE" != "4242" ]]; then
                printf 'RESET=%s:%s\n' "${*: -1}" "$_MOLE_CONTAINER_CACHE_PROBE_DEADLINE"
                return 99
            fi
            printf 'SCOPED=%s\n' "${*: -1}"
            ;;
    esac
}
files_cleaned=0
total_size_cleaned=0
total_items=0
# The wallpaper row only reaches its sink with an old render of another picture.
renders="$HOME/Library/Containers/com.apple.wallpaper.agent/Data/Library/Caches/com.apple.wallpaper.caches/extension-com.apple.wallpaper.extension.image"
mkdir -p "$renders"
hex=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
echo x > "$renders/${hex}-5120-2880-0-1.bmp"
touch -t "$(/bin/date -v-30d +%Y%m%d%H%M)" "$renders/${hex}-5120-2880-0-1.bmp"
echo x > "$renders/${hex//0/f}-5120-2880-0-1.bmp"
# clean_utm_caches only reaches its sinks when a UTM target exists.
mkdir -p "$HOME/Library/Containers/com.utmapp.UTM/Data/Library/Caches"
echo x > "$HOME/Library/Containers/com.utmapp.UTM/Data/Library/Caches/blob"

clean_app_caches
clean_office_applications
clean_utm_caches
grep -qxF -- '-x UTM' "$HOME/process-trace" || exit 1
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"SCOPED=Wallpaper agent cache"* ]] || return 1
    [[ "$output" == *"SCOPED=Microsoft Word container cache"* ]] || return 1
    [[ "$output" == *"SCOPED=UTM sandbox cache"* ]] || return 1
    [[ "$output" != *"MISSING="* ]] || return 1
    [[ "$output" != *"RESET="* ]] || return 1
}

@test "process_container_cache skips an empty Caches folder without listing it" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
_container_cache_list_entries() { echo "LISTED:$1"; _MOLE_CONTAINER_CACHE_ENTRIES=(); }

empty="$HOME/Library/Containers/com.example.Empty"
hidden="$HOME/Library/Containers/com.example.Hidden"
mkdir -p "$empty/Data/Library/Caches" "$hidden/Data/Library/Caches"
touch "$hidden/Data/Library/Caches/.state"
total_size=0
total_size_partial=false
cleaned_count=0
found_any=false
precise_size_limit=64
precise_size_used=0
process_container_cache "$empty"
process_container_cache "$hidden"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"LISTED:$HOME/Library/Containers/com.example.Empty/"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LISTED:$HOME/Library/Containers/com.example.Hidden/Data/Library/Caches"* ]] || { echo "$output"; return 1; }
}

@test "process_container_cache skips an unreadable Caches folder without listing or counting it" {
    [[ "$(id -u)" != "0" ]] || skip "root ignores directory modes"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
_container_cache_list_entries() { echo "LISTED:$1"; _MOLE_CONTAINER_CACHE_ENTRIES=(); }

root="$HOME/Library/Containers"
for name in NoRead NoAccess Readable; do
    mkdir -p "$root/com.example.$name/Data/Library/Caches"
    touch "$root/com.example.$name/Data/Library/Caches/payload"
done
trap 'chmod 700 "$root/com.example.NoRead/Data/Library/Caches" "$root/com.example.NoAccess/Data/Library/Caches"' EXIT
# 300 matches the TCC-denied shape: searchable but not listable.
chmod 300 "$root/com.example.NoRead/Data/Library/Caches"
chmod 000 "$root/com.example.NoAccess/Data/Library/Caches"
total_size=0
total_size_partial=false
cleaned_count=0
found_any=false
precise_size_limit=64
precise_size_used=0
for name in NoRead NoAccess Readable; do
    rc=0
    process_container_cache "$root/com.example.$name" || rc=$?
    echo "RC:$name=$rc"
done
printf 'FOUND=%s CLEANED=%s SIZE=%s PARTIAL=%s\n' \
    "$found_any" "$cleaned_count" "$total_size" "$total_size_partial"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"LISTED:$HOME/Library/Containers/com.example.NoRead/"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"LISTED:$HOME/Library/Containers/com.example.NoAccess/"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LISTED:$HOME/Library/Containers/com.example.Readable/Data/Library/Caches"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"RC:NoRead=0"* && "$output" == *"RC:NoAccess=0"* && "$output" == *"RC:Readable=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"FOUND=false CLEANED=0 SIZE=0 PARTIAL=false"* ]] || { echo "$output"; return 1; }
}

@test "process_container_cache counts only items safe_remove actually removed (#1471)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
should_protect_data() { return 1; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
holds_compiled_model_cache() { return 1; }
get_path_size_kb() { printf '7\n'; }
safe_remove() { return 1; }

container="$HOME/Library/Containers/com.example.Failed"
target="$container/Data/Library/Caches/Live"
mkdir -p "$target"
printf 'live\n' > "$target/state.json"
total_size=0
total_size_partial=false
cleaned_count=0
found_any=false
precise_size_limit=64
precise_size_used=0
process_container_cache "$container"
printf 'FOUND=%s CLEANED=%s SIZE=%s EXISTS=%s\n' \
    "$found_any" "$cleaned_count" "$total_size" \
    "$(test -d "$target" && echo yes || echo no)"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"FOUND=false CLEANED=0 SIZE=0 EXISTS=yes"* ]] || return 1
}

@test "clean_group_container_caches does not report or count an all-refused large candidate (#1471)" {
    local refused_home
    refused_home=$(mktemp -d "${BATS_TEST_DIRNAME}/tmp-refused-group.XXXXXX")
    run env HOME="$refused_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
should_protect_data() { return 1; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
safe_remove() { return 1; }
get_path_size_kb() { printf 'UNEXPECTED_SIZE\n'; return 99; }
files_cleaned=0
total_size_cleaned=0
total_items=0

candidate="$HOME/Library/Group Containers/group.com.example.refused/Library/Caches"
mkdir -p "$candidate"
for i in $(seq 1 101); do
    printf 'live\n' > "$candidate/item-$i.jsonl"
done
clean_group_container_caches
remaining=$(find "$candidate" -type f | wc -l | tr -d ' ')
printf 'FILES=%s SIZE=%s ITEMS=%s REMAINING=%s\n' \
    "$files_cleaned" "$total_size_cleaned" "$total_items" "$remaining"
EOF

    rm -rf "$refused_home"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"FILES=0 SIZE=0 ITEMS=0 REMAINING=101"* ]] || return 1
    [[ "$output" != *"Group Containers logs/caches"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SIZE"* ]] || return 1
}

@test "clean_handoff_pasteboard_cache removes stale items and keeps fresh ones (#1178)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0

pb="$HOME/Library/Group Containers/group.com.apple.coreservices.useractivityd/shared-pasteboard"
mkdir -p "$pb/stale-item" "$pb/fresh-item"
echo "payload" > "$pb/stale-item/data"
echo "payload" > "$pb/fresh-item/data"
touch -t 202001010000 "$pb/stale-item"

clean_handoff_pasteboard_cache

# Stale item is removed, the in-flight (fresh) item and the container root
# survive. If path protection ever tightens over group.com.apple.* the stale
# item would survive too and this test must fail loudly.
if [[ ! -e "$pb/stale-item" ]] && [[ -e "$pb/fresh-item" ]] && [[ -d "$pb" ]]; then
    echo "PASS"
else
    echo "FAIL"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Handoff clipboard cache"* ]] || return 1
    [[ "$output" == *"PASS"* ]] || return 1
}

@test "clean_handoff_pasteboard_cache dry run reports without deleting" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0

pb="$HOME/Library/Group Containers/group.com.apple.coreservices.useractivityd/shared-pasteboard"
mkdir -p "$pb/stale-item"
echo "payload" > "$pb/stale-item/data"
touch -t 202001010000 "$pb/stale-item"

clean_handoff_pasteboard_cache

if [[ -e "$pb/stale-item/data" ]]; then
    echo "PASS"
else
    echo "FAIL"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Handoff clipboard cache"* ]] || return 1
    [[ "$output" == *"dry"* ]] || return 1
    [[ "$output" == *"PASS"* ]] || return 1
}

@test "jetbrains_stale_version_dirs reports only superseded IDE version dirs (#1179)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"

jb="$HOME/Library/Application Support/JetBrains"
mkdir -p "$jb/GoLand2024.3" "$jb/GoLand2025.1" "$jb/GoLand2025.2" \
    "$jb/PyCharm2025.1" "$jb/IntelliJIdea2024.2" "$jb/IntelliJIdea2024.10" \
    "$jb/Toolbox"

jetbrains_stale_version_dirs "$jb" | sort
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"GoLand2024.3"* ]] || return 1
    [[ "$output" == *"GoLand2025.1"* ]] || return 1
    # Minor version 10 outranks 2: 2024.2 is stale, 2024.10 is the newest.
    [[ "$output" == *"IntelliJIdea2024.2"* ]] || return 1
    [[ "$output" != *"GoLand2025.2"* ]] || return 1
    [[ "$output" != *"PyCharm"* ]] || return 1
    [[ "$output" != *"IntelliJIdea2024.10"* ]] || return 1
    [[ "$output" != *"Toolbox"* ]] || return 1
}

@test "jetbrains_unused_cache_dirs lists the cache folders no installed IDE names" {
    run env HOME="$HOME/jetbrains-unused" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
plutil_status=0
run_with_timeout() {
    shift
    [[ $plutil_status -eq 0 || "$1" != /usr/bin/plutil ]] || return "$plutil_status"
    "$@"
}
_JETBRAINS_SYSTEM_APP_ROOT="$HOME/SystemApplications"
ide() {
    mkdir -p "$1/Contents/Resources"
    printf '{"name":"IDE","dataDirectoryName":"%s"}\n' "$2" > "$1/Contents/Resources/product-info.json"
}
caches="$HOME/Library/Caches/JetBrains"
mkdir -p "$caches"/{GoLand2020.3,GoLand2025.2,PhpStorm2021.1,IntelliJIdea2021.2,IntelliJIdea2025.2,PyCharm2025.1,WebStorm2025.2,Toolbox} \
    "$HOME/elsewhere/RubyMine2025.1"
ln -s "$HOME/elsewhere/RubyMine2025.1" "$caches/RubyMine2025.1"
: > "$caches/CLion2025.1"
# ~/Applications (Toolbox 2), one folder deep in /Applications, a name in
# other case, Toolbox 1.x's per-build folder, and an unversioned name.
ide "$HOME/Applications/GoLand.app" GoLand2025.2
ide "$HOME/SystemApplications/JetBrains/PyCharm.app" PyCharm2025.1
ide "$HOME/SystemApplications/WebStorm.app" webstorm2025.2
ide "$HOME/Library/Application Support/JetBrains/Toolbox/apps/IDEA-U/ch-0/252.1/IntelliJ IDEA.app" IntelliJIdea2025.2
ide "$HOME/SystemApplications/Fleet.app" Fleet
echo "== unused"
jetbrains_unused_cache_dirs "$caches"
echo "== interrupted"
plutil_status=130
rc=0
jetbrains_unused_cache_dirs "$caches" || rc=$?
echo "rc=$rc"
plutil_status=0
echo "== unreadable"
printf '{' > "$HOME/SystemApplications/WebStorm.app/Contents/Resources/product-info.json"
rc=0
jetbrains_unused_cache_dirs "$caches" || rc=$?
echo "rc=$rc"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'== unused\nGoLand2020.3\nIntelliJIdea2021.2\nPhpStorm2021.1\n== interrupted\nrc=130\n== unreadable\nrc=1' ]] || { echo "$output"; return 1; }
}

@test "large files names the JetBrains caches and old plugin folders no installed IDE uses in one row each" {
    run env HOME="$HOME/large-review-jetbrains" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
run_with_timeout() {
    shift
    "$@"
}
_JETBRAINS_SYSTEM_APP_ROOT="$HOME/SystemApplications"
caches="$HOME/Library/Caches/JetBrains"
info="$HOME/Applications/GoLand.app/Contents/Resources/product-info.json"
mkdir -p "$caches"/{GoLand2020.3,IntelliJIdea2021.2,PhpStorm2021.1,GoLand2025.2} "${info%/*}"
# Plugin folders of IDEs from 2019 and earlier get the same kind of row, and
# stay on disk.
support="$HOME/Library/Application Support"
mkdir -p "$support"/{GoLand2018.3,IdeaIC2017.2,PyCharm2019.1}/plugin
printf '{"dataDirectoryName":"GoLand2025.2"}\n' > "$info"
# 400,000 KB a folder: the unused ones pass the 1 GB review threshold only
# together, and the folder GoLand uses would push two of them past it.
du_status=0
du() {
    [[ $du_status -eq 0 ]] || return "$du_status"
    printf '400000\t%s\n' "${2:-/tmp}"
}
echo "== three"
check_large_file_candidates
echo "== unknown"
printf '{' > "$info"
check_large_file_candidates
printf '{"dataDirectoryName":"GoLand2025.2"}\n' > "$info"
echo "== interrupted"
du_status=130
rc=0
check_large_file_candidates || rc=$?
echo "rc=$rc"
du_status=0
rmdir "$caches/PhpStorm2021.1"
echo "== two"
check_large_file_candidates
for d in GoLand2018.3 IdeaIC2017.2 PyCharm2019.1; do
    [[ -d "$support/$d/plugin" ]] || echo "REMOVED $d"
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local block row
    block=$(printf '%s\n' "$output" | sed -n '/^== three$/,/^== unknown$/p')
    row=$(printf '%s\n' "$block" | grep 'Unused JetBrains caches') || { echo "$output"; return 1; }
    [[ "$row" =~ "Unused JetBrains caches · "[^$'\n']*"1.23GB" ]] || { echo "$output"; return 1; }
    [[ "$row" == *"GoLand2020.3, IntelliJIdea2021.2 and PhpStorm2021.1"* ]] || { echo "$output"; return 1; }
    [[ "$row" == *"~/Library/Caches/JetBrains"* ]] || { echo "$output"; return 1; }
    [[ "$block" != *"GoLand2025.2"* ]] || { echo "$output"; return 1; }
    row=$(printf '%s\n' "$block" | grep 'Old JetBrains plugins') || { echo "$output"; return 1; }
    [[ "$row" == *"GoLand2018.3, IdeaIC2017.2 and PyCharm2019.1"* ]] || { echo "$output"; return 1; }
    [[ "$row" == *"~/Library/Application Support"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"REMOVED"* ]] || { echo "$output"; return 1; }
    block=$(printf '%s\n' "$output" | sed -n '/^== unknown$/,/^== interrupted$/p')
    [[ "$block" != *"Unused JetBrains caches"* ]] || { echo "$output"; return 1; }
    [[ "$block" != *"Old JetBrains plugins"* ]] || { echo "$output"; return 1; }
    block=$(printf '%s\n' "$output" | sed -n '/^== interrupted$/,/^== two$/p')
    [[ "$block" == *"rc=130"* && "$block" != *"Unused JetBrains caches"* ]] || { echo "$output"; return 1; }
    block=$(printf '%s\n' "$output" | sed -n '/^== two$/,$p')
    [[ "$block" != *"Unused JetBrains caches"* ]] || { echo "$output"; return 1; }
}

@test "clean_group_container_caches skips Apple Notes group container" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0

notes_cache="$HOME/Library/Group Containers/group.com.apple.notes/Library/Caches"
mkdir -p "$notes_cache"
echo "notes" > "$notes_cache/NoteStore.sqlite"

clean_group_container_caches

if [[ -e "$notes_cache/NoteStore.sqlite" ]]; then
    echo "PASS"
else
    echo "FAIL"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS"* ]]
}

@test "clean_group_container_caches respects whitelist entries" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
files_cleaned=0
total_size_cleaned=0
total_items=0

mkdir -p "$HOME/Library/Group Containers/group.com.example.tool/Library/Caches"
echo "protected" > "$HOME/Library/Group Containers/group.com.example.tool/Library/Caches/keep.db"
echo "remove" > "$HOME/Library/Group Containers/group.com.example.tool/Library/Caches/drop.db"

is_path_whitelisted() {
    [[ "$1" == *"/group.com.example.tool/Library/Caches/keep.db" ]]
}

clean_group_container_caches

if [[ -e "$HOME/Library/Group Containers/group.com.example.tool/Library/Caches/keep.db" ]] \
    && [[ ! -e "$HOME/Library/Group Containers/group.com.example.tool/Library/Caches/drop.db" ]]; then
    echo "PASS"
else
    # A bare FAIL cannot be told apart from a size-probe timeout under a
    # loaded parallel run, which is how this case reports when the suite is
    # busy. Print what actually survived.
    echo "FAIL"
    echo "keep.db present: $([[ -e "$HOME/Library/Group Containers/group.com.example.tool/Library/Caches/keep.db" ]] && echo yes || echo no)"
    echo "drop.db present: $([[ -e "$HOME/Library/Group Containers/group.com.example.tool/Library/Caches/drop.db" ]] && echo yes || echo no)"
    ls -la "$HOME/Library/Group Containers/group.com.example.tool/Library/Caches" 2> /dev/null || true
    exit 1
fi
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"PASS"* ]]
}

@test "clean_group_container_caches skips systemgroup apple containers" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0

mkdir -p "$HOME/Library/Group Containers/systemgroup.com.apple.example/Library/Caches"
echo "system-data" > "$HOME/Library/Group Containers/systemgroup.com.apple.example/Library/Caches/cache.db"

clean_group_container_caches

if [[ -e "$HOME/Library/Group Containers/systemgroup.com.apple.example/Library/Caches/cache.db" ]]; then
    echo "PASS"
else
    echo "FAIL"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS"* ]]
}

@test "clean_group_container_caches does not report when only whitelisted items exist" {
    local whitelist_home="$HOME/group-only-whitelisted"
    mkdir -p "$whitelist_home"

    run env HOME="$whitelist_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0

mkdir -p "$HOME/Library/Group Containers/group.com.example.onlywhite/Library/Caches"
echo "whitelisted" > "$HOME/Library/Group Containers/group.com.example.onlywhite/Library/Caches/keep.db"

is_path_whitelisted() {
    [[ "$1" == *"/group.com.example.onlywhite/Library/Caches/keep.db" ]]
}

clean_group_container_caches

if [[ -e "$HOME/Library/Group Containers/group.com.example.onlywhite/Library/Caches/keep.db" ]]; then
    echo "PASS"
else
    echo "FAIL"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS"* ]] || return 1
    [[ "$output" != *"Group Containers logs/caches"* ]]
}

@test "clean_group_container_caches skips per-item size scans for large candidates" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
get_path_size_kb() {
    echo "SHOULD_NOT_SIZE_SCAN"
    return 0
}
files_cleaned=0
total_size_cleaned=0
total_items=0

mkdir -p "$HOME/Library/Group Containers/group.com.example.large/Library/Caches"
for i in $(seq 1 101); do
    touch "$HOME/Library/Group Containers/group.com.example.large/Library/Caches/file-$i.tmp"
done

clean_group_container_caches
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Group Containers logs/caches"* ]] || return 1
    [[ "$output" != *"SHOULD_NOT_SIZE_SCAN"* ]]
}

@test "clean_finder_metadata respects protection flag" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROTECT_DS_STORE=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
stop_section_spinner() { :; }
note_activity() { :; }
clean_finder_metadata
EOF

    [ "$status" -eq 0 ]
    # Whitelist-protected items no longer show output (UX improvement in V1.22.0)
    [[ "$output" == "" ]]
}

@test "clean_browsers calls expected cache paths" {
    local fixture_home="$HOME/browser-cache-paths"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
mkdir -p "$HOME/Library/Caches/Firefox"
touch "$HOME/Library/Caches/Firefox/candidate"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
pgrep() {
    printf '%s\n' "$*" >> "$HOME/process-trace"
    return 1
}
safe_clean() { echo "$2"; }
clean_service_worker_cache() { :; }
note_activity() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_browsers
grep -qxF -- '-x Firefox' "$HOME/process-trace" || exit 1
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Safari cache"* ]] || return 1
    [[ "$output" == *"Firefox cache"* ]] || return 1
    # Puppeteer installs its browsers here; removing them breaks launch (#1941).
    [[ "$output" != *"Puppeteer"* ]]
}

@test "clean_browsers never enters Firefox cleanup while Firefox is running" {
    mkdir -p "$HOME/Library/Caches/Firefox" \
        "$HOME/Library/Application Support/Firefox/Profiles/default/cache2"
    touch "$HOME/Library/Caches/Firefox/candidate" \
        "$HOME/Library/Application Support/Firefox/Profiles/default/cache2/candidate"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
pgrep() { [[ "$*" == "-x Firefox" ]]; }
safe_clean() { echo "SAFE_CLEAN:${!#}"; }
clean_service_worker_cache() { :; }
note_activity() { :; }
clean_browsers
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"SAFE_CLEAN:Firefox cache"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:Firefox profile cache"* ]]
}

# The ~/Library/Caches roots hold each browser's live HTTP disk cache, so
# they wait for the browser to quit like the profile leaves do.
@test "clean_browsers holds Chrome and Brave Caches roots while the browser runs" {
    mkdir -p "$HOME/Library/Caches/Google/Chrome/Default/Cache" \
        "$HOME/Library/Caches/BraveSoftware/Brave-Browser/Default/Cache" \
        "$HOME/Library/Application Support/BraveSoftware/Brave-Browser"
    touch "$HOME/Library/Caches/Google/Chrome/Default/Cache/data_0" \
        "$HOME/Library/Caches/BraveSoftware/Brave-Browser/Default/Cache/data_0"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "SAFE_CLEAN:${!#}"; }
defer_cleanup_family() { echo "DEFER:$1"; }
clean_service_worker_cache() { :; }
note_activity() { :; }
RUNNING=true
pgrep() {
    [[ "$RUNNING" == "true" ]] || return 1
    [[ "$2" == *"Google Chrome"* || "$2" == *"Brave Browser"* ]]
}
clean_browsers
echo "--- closed"
RUNNING=false
clean_browsers
EOF
    rm -rf "$HOME/Library/Caches/Google" "$HOME/Library/Caches/BraveSoftware" \
        "$HOME/Library/Application Support/BraveSoftware"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local running closed
    running="${output%%--- closed*}"
    closed="${output#*--- closed}"
    [[ "$running" != *"SAFE_CLEAN:Chrome cache"* ]] || { echo "$output"; return 1; }
    [[ "$running" != *"SAFE_CLEAN:Brave cache"* ]] || { echo "$output"; return 1; }
    [[ "$running" == *"DEFER:Chrome"* ]] || { echo "$output"; return 1; }
    [[ "$running" == *"DEFER:Brave"* ]] || { echo "$output"; return 1; }
    # Control: closed browsers still reach both rows.
    [[ "$closed" == *"SAFE_CLEAN:Chrome cache"* ]] || { echo "$output"; return 1; }
    [[ "$closed" == *"SAFE_CLEAN:Brave cache"* ]]
}

@test "clean_browsers holds the Chromium Caches root while Chromium runs (#2094)" {
    mkdir -p "$HOME/Library/Caches/Chromium/Default/Cache"
    touch "$HOME/Library/Caches/Chromium/Default/Cache/data_0"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "SAFE_CLEAN:${!#}"; }
defer_cleanup_family() { echo "DEFER:$1"; }
clean_service_worker_cache() { :; }
note_activity() { :; }
RUNNING=true
pgrep() {
    [[ "$RUNNING" == "true" ]] || return 1
    [[ "$2" == "Chromium" ]]
}
clean_browsers
echo "--- closed"
RUNNING=false
clean_browsers
EOF
    rm -rf "$HOME/Library/Caches/Chromium"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local running closed
    running="${output%%--- closed*}"
    closed="${output#*--- closed}"
    [[ "$running" != *"SAFE_CLEAN:Chromium cache"* ]] || { echo "$output"; return 1; }
    [[ "$running" == *"DEFER:Chromium"* ]] || { echo "$output"; return 1; }
    # Control: a closed Chromium still reaches the row.
    [[ "$closed" == *"SAFE_CLEAN:Chromium cache"* ]]
}

@test "clean_browsers defers a running browser's Caches root before sizing it" {
    mkdir -p "$HOME/Library/Caches/Google/Chrome/Default/Cache" \
        "$HOME/Library/Caches/BraveSoftware/Brave-Browser/Default/Cache" \
        "$HOME/Library/Application Support/BraveSoftware/Brave-Browser"
    touch "$HOME/Library/Caches/Google/Chrome/Default/Cache/data_0" \
        "$HOME/Library/Caches/BraveSoftware/Brave-Browser/Default/Cache/data_0"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { :; }
# bin/clean.sh's guarded engine sizes every target before asking its guard.
safe_clean_guarded() { echo "SIZED:${!#}"; return 75; }
defer_cleanup_family() { echo "DEFER:$1"; }
clean_service_worker_cache() { :; }
note_activity() { :; }
pgrep() { [[ "$2" == *"Google Chrome"* || "$2" == *"Brave Browser"* ]]; }
clean_browsers
EOF
    rm -rf "$HOME/Library/Caches/Google" "$HOME/Library/Caches/BraveSoftware" \
        "$HOME/Library/Application Support/BraveSoftware"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"SIZED:Chrome cache"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"SIZED:Brave cache"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"DEFER:Chrome"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"DEFER:Brave"* ]]
}

@test "clean_browsers fails closed when the Chrome process probe errors" {
    local chrome_support="$HOME/Library/Application Support/Google/Chrome"
    rm -rf "$chrome_support"
    mkdir -p "$chrome_support/Default/Code Cache"
    touch "$chrome_support/Default/Code Cache/candidate"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
pgrep() { return 2; }
safe_clean() { echo "SAFE_CLEAN:${!#}"; }
clean_service_worker_cache() { :; }
note_activity() { :; }
clean_browsers
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Chrome profile caches · skipped (process state unknown)"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:Chrome code cache"* ]]
}

@test "clean_browsers does not defer empty Chrome and Firefox roots" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
rm -rf "$HOME/Library/Application Support/Google/Chrome" \
    "$HOME/Library/Caches/Firefox" \
    "$HOME/Library/Application Support/Firefox/Profiles"
mkdir -p "$HOME/Library/Application Support/Google/Chrome/Default/Code Cache" \
    "$HOME/Library/Caches/Firefox" \
    "$HOME/Library/Application Support/Firefox/Profiles/default/cache2"
pgrep() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { :; }
clean_service_worker_cache() { :; }
clean_browsers
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER:Chrome"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DEFER:Firefox"* ]] || return 1
    [[ "$output" != *"process state unknown"* ]]
}

@test "clean_browsers does not defer broken-symlink-only Chrome and Firefox roots" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
rm -rf "$HOME/Library/Application Support/Google/Chrome" \
    "$HOME/Library/Caches/Firefox" \
    "$HOME/Library/Application Support/Firefox/Profiles"
mkdir -p "$HOME/Library/Application Support/Google/Chrome/Default/Code Cache" \
    "$HOME/Library/Caches/Firefox" \
    "$HOME/Library/Application Support/Firefox/Profiles/default/cache2"
ln -s "$HOME/missing-chrome-cache" \
    "$HOME/Library/Application Support/Google/Chrome/Default/Code Cache/broken"
ln -s "$HOME/missing-firefox-cache" "$HOME/Library/Caches/Firefox/broken"
ln -s "$HOME/missing-firefox-profile-cache" \
    "$HOME/Library/Application Support/Firefox/Profiles/default/cache2/broken"
mkdir -p "$HOME/Library/Application Support/Google/Chrome/Default/Code Cache/compiled/com.apple.e5rt.e5bundlecache"
mkdir -p "$HOME/Library/Caches/Firefox/compiled/com.apple.e5rt.e5bundlecache"
pgrep() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:${!#}"; }
clean_service_worker_cache() { :; }
clean_browsers
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER:Chrome"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DEFER:Firefox"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN:Chrome code cache"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN:Firefox cache"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CLEAN:Firefox profile cache"* ]]
}

@test "clean_browsers ignores active whitelist-only Chrome profile caches" {
    local chrome_support="$HOME/Library/Application Support/Google/Chrome"
    rm -rf "$chrome_support"
    mkdir -p "$chrome_support/Default/Code Cache"
    touch "$chrome_support/Default/Code Cache/whitelisted"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
target="$HOME/Library/Application Support/Google/Chrome/Default/Code Cache/whitelisted"
is_path_whitelisted() { [[ "$1" == "$target" ]]; }
pgrep() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { :; }
clean_service_worker_cache() { :; }
clean_browsers
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"UNEXPECTED_DEFER:Chrome"* ]]
}

@test "clean_cloud_storage never enters active provider cleanup when caches are absent" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
pgrep() {
    case "$*" in
        "-x Dropbox" | "-x Google Drive" | "-x OneDrive") return 0 ;;
        *) return 1 ;;
    esac
}
safe_clean() { echo "SAFE_CLEAN:${!#}"; }
clean_cloud_storage
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"SAFE_CLEAN:Dropbox cache"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:Google Drive cache"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:OneDrive cache"* ]]
}

@test "clean_cloud_storage fails closed when provider probes error" {
    local cache_root="$HOME/Library/Caches"
    mkdir -p "$cache_root/com.getdropbox.dropbox" \
        "$cache_root/com.google.GoogleDrive" \
        "$cache_root/com.microsoft.OneDrive"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
pgrep() { return 2; }
should_protect_path() { return 1; }
safe_clean() { echo "SAFE_CLEAN:${!#}"; }
clean_cloud_storage
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Dropbox cache · skipped (process state unknown)"* ]] || return 1
    [[ "$output" == *"Google Drive cache · skipped (process state unknown)"* ]] || return 1
    [[ "$output" == *"OneDrive cache · skipped (process state unknown)"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:Dropbox cache"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:Google Drive cache"* ]] || return 1
    [[ "$output" != *"SAFE_CLEAN:OneDrive cache"* ]]
}

@test "clean_cloud_storage previews only Baidu Netdisk's idle sandboxed code caches" {
    local fixture_home="$HOME/baidu-home"
    local support="$fixture_home/Library/Containers/com.baidu.netdisk/Data/Library/Application Support/baidunetdisk"
    local code="$support/Code Cache"
    mkdir -p "$code/js" "$code/wasm" "$support/Local Storage" "$support/IndexedDB" "$support/Downloads"
    touch "$code/js/entry" "$code/wasm/entry"
    local fixture_state
    for fixture_state in 1 0 2 helper no_fda linked remove; do
        run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_DRY_RUN=1 \
            code="$code" fixture_state="$fixture_state" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
has_full_disk_access() { [[ "$fixture_state" != no_fda ]]; }
pgrep() {
    case "$*" in
        "-f /BaiduNetdisk"*) [[ "$fixture_state" == helper ]] && return 0 ;;
    esac
    case "$*" in
        *BaiduNetdisk*) case "$fixture_state" in 0 | 1 | 2) return "$fixture_state" ;; esac ;;
    esac
    return 1
}
get_path_size_kb() { printf '8\n'; }
register_dry_run_cleanup_target() { printf 'PREVIEW=%s\n' "$1"; }
append_dry_run_cleanup_target() { :; }
if [[ "$fixture_state" == linked ]]; then
    mv "$code" "$HOME/external-code"
    ln -s "$HOME/external-code" "$code"
fi
clean_cloud_storage
test -f "$code/js/entry" || exit 1
if [[ "$fixture_state" == remove ]]; then
    DRY_RUN=false
    export MOLE_DRY_RUN=0
    rm "$code" # SAFE: remove the fixture-owned link before restoring the test cache directory
    mv "$HOME/external-code" "$code"
    touch "${code%/*}/Downloads/keep" "${code%/*}/IndexedDB/keep" "${code%/*}/Local Storage/keep"
    clean_cloud_storage
    test ! -e "$code/js" && test ! -e "$code/wasm" || exit 1
    test -f "${code%/*}/Downloads/keep" &&
        test -f "${code%/*}/IndexedDB/keep" &&
        test -f "${code%/*}/Local Storage/keep"
fi
EOF

        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        if [[ "$fixture_state" == 1 ]]; then
            [[ "$output" == *"PREVIEW=$code/js"* ]] || { echo "$output"; return 1; }
            [[ "$output" == *"PREVIEW=$code/wasm"* ]] || return 1
            [[ "$output" != *"PREVIEW=$support/Local Storage"* &&
               "$output" != *"PREVIEW=$support/IndexedDB"* &&
               "$output" != *"PREVIEW=$support/Downloads"* ]] || return 1
        else
            [[ "$output" != *"PREVIEW=$code/"* ]] || return 1
        fi
    done
}

@test "clean_browsers keeps all Chrome AI model stores when whitelisted" {
    local chrome_support="$HOME/Library/Application Support/Google/Chrome"
    mkdir -p "$chrome_support/OptGuideOnDeviceModel/2026"
    mkdir -p "$chrome_support/OptGuideOnDeviceClassifierModel/2026"
    mkdir -p "$chrome_support/optimization_guide_model_store/2026"
    mkdir -p "$chrome_support/Default/Code Cache/js"
    touch "$chrome_support/OptGuideOnDeviceModel/2026/model.bin"
    touch "$chrome_support/OptGuideOnDeviceClassifierModel/2026/classifier.bin"
    touch "$chrome_support/optimization_guide_model_store/2026/model.bin"
    touch "$chrome_support/Default/Code Cache/js/cache.bin"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
WHITELIST_PATTERNS=(
    "$HOME/Library/Application Support/Google/Chrome/OptGuideOnDevice*/*"
    "$HOME/Library/Application Support/Google/Chrome/optimization_guide_model_store/*"
)
pgrep() { return 1; }
# The fixture HOME carries Library/Caches/com.apple.Safari from a sibling
# test, and validate_path_for_deletion refuses a cache whose owner is live.
# Pin an empty process table so this whitelist test does not depend on
# whether Safari happens to be running on the machine (#1390).
ps() { printf '  PID  PPID COMM ARGS\n'; }
clean_service_worker_cache() { :; }
note_activity() { :; }
safe_clean() {
    local count=$#
    local label="${!count}"
    local index item
    for ((index = 1; index < count; index++)); do
        item="${!index}"
        if is_path_whitelisted "$item"; then
            printf 'KEEP:%s:%s\n' "$label" "$item"
        else
            safe_remove "$item" true
        fi
    done
}
clean_browsers
EOF

    [ "$status" -eq 0 ] || return 1
    [[ -f "$chrome_support/OptGuideOnDeviceModel/2026/model.bin" ]] || return 1
    [[ -f "$chrome_support/OptGuideOnDeviceClassifierModel/2026/classifier.bin" ]] || return 1
    [[ -f "$chrome_support/optimization_guide_model_store/2026/model.bin" ]] || return 1
    [[ ! -e "$chrome_support/Default/Code Cache/js/cache.bin" ]] || return 1
    [[ "$output" == *"KEEP:Chrome on-device model cache"* ]] || return 1
    [[ "$output" == *"KEEP:Chrome on-device classifier cache"* ]] || return 1
    [[ "$output" == *"KEEP:Chrome optimization guide models"* ]] || return 1
}

@test "clean_browsers preserves Brave Service Worker ScriptCache" {
    mkdir -p "$HOME/Library/Application Support/BraveSoftware/Brave-Browser/Default/Service Worker/ScriptCache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "$2"; }
clean_service_worker_cache() { echo "Brave SW $1"; }
note_activity() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_browsers
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Brave SW Brave"* ]] || return 1
    [[ "$output" != *"Brave Service Worker ScriptCache"* ]] || return 1

    rm -rf "$HOME/Library"
}

@test "Ardia cleanup keeps offline data, updater state and linked profiles (#2125)" {
    run env HOME="$HOME/ardia-test" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/bin/clean.sh"
cache="$HOME/Library/Caches/com.ardia.browser"
support="$HOME/Library/Application Support/com.ardia.browser/Chromium"
http="$cache/Chromium/Profile p-12/Cache"
gpu="$support/Default/GPUCache"
offline="$support/Default/Service Worker/CacheStorage"
updater="$cache/org.sparkle-project.Sparkle"
mkdir -p "$http" "$gpu" "$offline" "$updater" "$HOME/other/GPUCache"
ln -s "$HOME/other" "$support/Profile linked"
for dir in "$http" "$gpu" "$offline" "$updater" "$HOME/other/GPUCache"; do
    printf payload > "$dir/entry"
done
pgrep() { return "$owner_state"; }
DRY_RUN=false
for owner_state in 0 2; do
    _clean_ardia_browser_caches
    [[ -f "$http/entry" && -f "$gpu/entry" ]] || exit 1
done
owner_state=1
DRY_RUN=true
_clean_ardia_browser_caches
[[ -f "$http/entry" && -f "$gpu/entry" ]] || exit 1
DRY_RUN=false
_clean_ardia_browser_caches
[[ ! -e "$http/entry" && ! -e "$gpu/entry" ]] || exit 1
[[ -f "$offline/entry" && -f "$updater/entry" && -f "$HOME/other/GPUCache/entry" ]]
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "Dew cleanup waits for Dew to quit and keeps its Accounts folder (#2652)" {
    run env HOME="$HOME/dew-test" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
source "$PROJECT_ROOT/bin/clean.sh"
cache="$HOME/Library/Caches/Dew"
updater="$HOME/Library/Caches/com.dewbrowser.macos/org.sparkle-project.Sparkle"
mkdir -p "$cache/fsCachedData" "$cache/Accounts/one" "$updater" "$HOME/Library/Application Support/Dew"
for file in "$cache/Cache.db" "$cache/fsCachedData/entry" "$cache/Accounts/one/entry" \
    "$updater/entry" "$HOME/Library/Application Support/Dew/entry"; do
    printf payload > "$file"
done
present() { [[ -f "$cache/Cache.db" && -f "$cache/fsCachedData/entry" && -f "$updater/entry" ]]; }
pgrep() { return "$owner_state"; }
# Without admin access an open-state probe cannot answer; this case has it closed.
_mole_sqlite_database_in_use() { return 1; }
mole_defer_cleanup_family() { echo "DEFER=$1"; }
DRY_RUN=false
for owner_state in 0 2; do
    echo "OWNER=$owner_state"
    clean_browsers
    present || exit 1
done
owner_state=1
echo "PREVIEW"
DRY_RUN=true
clean_browsers
present || exit 1
echo "REAL"
DRY_RUN=false
clean_browsers
[[ ! -e "$cache/Cache.db" && ! -e "$cache/fsCachedData" && ! -e "$updater" ]] || exit 1
[[ -f "$cache/Accounts/one/entry" && -f "$HOME/Library/Application Support/Dew/entry" ]] || exit 1
echo "KEPT_ONLY"
owner_state=0
clean_browsers
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local running="${output#*OWNER=0}" preview="${output#*PREVIEW}" real="${output#*REAL}"
    [[ "${running%%OWNER=2*}" == *"DEFER=Dew"* ]] || { echo "$output"; return 1; }
    [[ "${preview%%REAL*}" == *"Dew cache"*"dry"* ]] || { echo "$output"; return 1; }
    [[ "${real%%KEPT_ONLY*}" == *"Dew cache"* ]] || { echo "$output"; return 1; }
    # Only the Accounts folder is left, so a running Dew has nothing to wait for.
    [[ "${output#*KEPT_ONLY}" != *"Dew"* ]] || { echo "$output"; return 1; }
}

@test "clean_browsers covers Arc User Data layout" {
    mkdir -p "$HOME/Library/Application Support/Arc/User Data/Default/Service Worker/ScriptCache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "$2|$1"; }
clean_service_worker_cache() { echo "Arc SW $2"; }
note_activity() { :; }
pgrep() { return 1; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_browsers
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Arc code cache|$HOME/Library/Application Support/Arc/User Data/"* ]] || return 1
    [[ "$output" == *"Arc component CRX cache|$HOME/Library/Application Support/Arc/User Data/component_crx_cache/"* ]] || return 1
    [[ "$output" == *"Arc extensions CRX cache|$HOME/Library/Application Support/Arc/User Data/extensions_crx_cache/"* ]] || return 1
    [[ "$output" == *"Arc SW $HOME/Library/Application Support/Arc/User Data/Default/Service Worker/CacheStorage"* ]] || return 1
    [[ "$output" != *"Arc Service Worker ScriptCache|$HOME/Library/Application Support/Arc/User Data/Default/Service Worker/ScriptCache/"* ]] || return 1

    rm -rf "$HOME/Library"
}

@test "clean_browsers always preserves Chromium Service Worker ScriptCache (#785 #964 #968)" {
    mkdir -p "$HOME/Library/Application Support/Google/Chrome/Default/Service Worker/ScriptCache"
    mkdir -p "$HOME/Library/Application Support/Arc/User Data/Default/Service Worker/ScriptCache"
    mkdir -p "$HOME/Library/Application Support/BraveSoftware/Brave-Browser/Default/Service Worker/ScriptCache"
    mkdir -p "$HOME/Library/Application Support/Vivaldi/Default/Service Worker/ScriptCache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "$2"; }
clean_service_worker_cache() { echo "SW-CALL $1"; }
note_activity() { :; }
pgrep() { return 1; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_browsers
EOF

    [ "$status" -eq 0 ]
    # CacheStorage cleanup still runs (it has its own protection logic).
    [[ "$output" == *"SW-CALL Chrome"* ]] || return 1
    # ScriptCache cleanup must NOT run at all: wiping V8 bytecode can break
    # Chromium MV3 extension service workers even after the browser exits.
    [[ "$output" != *"Chrome Service Worker ScriptCache"* ]] || return 1
    [[ "$output" != *"Arc Service Worker ScriptCache"* ]] || return 1
    [[ "$output" != *"Brave Service Worker ScriptCache"* ]] || return 1
    [[ "$output" != *"Vivaldi Service Worker ScriptCache"* ]] || return 1

    rm -rf "$HOME/Library"
}

@test "clean_browsers preserves Arc User Data ScriptCache regardless of running state" {
    mkdir -p "$HOME/Library/Application Support/Arc/User Data/Default/Service Worker/ScriptCache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "$2|$1"; }
clean_service_worker_cache() { echo "Arc SW $2"; }
note_activity() { :; }
pgrep() {
    [[ "${2:-}" == "Arc" ]]
}
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_browsers
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Arc SW $HOME/Library/Application Support/Arc/User Data/Default/Service Worker/CacheStorage"* ]] || return 1
    [[ "$output" != *"Arc Service Worker ScriptCache|$HOME/Library/Application Support/Arc/User Data/Default/Service Worker/ScriptCache/"* ]] || return 1

    rm -rf "$HOME/Library"
}

@test "clean_browsers covers QQ Browser 3 caches when not running" {
    mkdir -p "$HOME/Library/Application Support/QQBrowser3/Default/Code Cache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "$2|$1"; }
clean_service_worker_cache() { :; }
note_activity() { :; }
pgrep() { return 1; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_browsers
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"QQ Browser cache|$HOME/Library/Caches/com.tencent.QQBrowser3/"* ]] || return 1
    [[ "$output" == *"QQ Browser code cache|$HOME/Library/Application Support/QQBrowser3/"* ]] || return 1
    [[ "$output" == *"QQ Browser component cache|$HOME/Library/Application Support/QQBrowser3/component_crx_cache/"* ]] || return 1

    rm -rf "$HOME/Library"
}

@test "clean_browsers skips QQ Browser 3 profile caches while running" {
    mkdir -p "$HOME/Library/Application Support/QQBrowser3/Default/Code Cache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "$2|$1"; }
clean_service_worker_cache() { :; }
note_activity() { :; }
pgrep() {
    [[ "${2:-}" == "QQBrowser3" ]]
}
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_browsers
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"QQ Browser cache|$HOME/Library/Caches/com.tencent.QQBrowser3/"* ]] || return 1
    [[ "$output" != *"QQ Browser code cache"* ]] || return 1
    [[ "$output" != *"QQ Browser GPU cache"* ]] || return 1

    rm -rf "$HOME/Library"
}

@test "clean_browsers covers BrowserOS caches when not running" {
    mkdir -p "$HOME/Library/Caches/BrowserOS/Default/Cache"
    mkdir -p "$HOME/Library/Caches/BrowserOS/Default/Code Cache"
    mkdir -p "$HOME/Library/Application Support/BrowserOS/Default/GPUCache"
    mkdir -p "$HOME/Library/Application Support/BrowserOS/component_crx_cache"
    mkdir -p "$HOME/Library/Application Support/BrowserOS/Crashpad/completed"
    touch "$HOME/Library/Caches/BrowserOS/Default/Cache/data_0" \
        "$HOME/Library/Caches/BrowserOS/Default/Code Cache/js_0" \
        "$HOME/Library/Application Support/BrowserOS/Default/GPUCache/gpu_data" \
        "$HOME/Library/Application Support/BrowserOS/component_crx_cache/crx_file" \
        "$HOME/Library/Application Support/BrowserOS/Crashpad/completed/report.dmp"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "$2|$1"; }
clean_service_worker_cache() { :; }
note_activity() { :; }
pgrep() { return 1; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_browsers
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"BrowserOS HTTP cache|$HOME/Library/Caches/BrowserOS/Default/Cache/"* ]] || return 1
    [[ "$output" == *"BrowserOS code cache|$HOME/Library/Caches/BrowserOS/Default/Code Cache/"* ]] || return 1
    [[ "$output" == *"BrowserOS GPU cache|$HOME/Library/Application Support/BrowserOS/Default/GPUCache/"* ]] || return 1
    [[ "$output" == *"BrowserOS component cache|$HOME/Library/Application Support/BrowserOS/component_crx_cache/"* ]] || return 1
    [[ "$output" == *"BrowserOS crash reports|$HOME/Library/Application Support/BrowserOS/Crashpad/completed/"* ]] || return 1

    rm -rf "$HOME/Library"
}

@test "clean_browsers skips BrowserOS caches while running" {
    mkdir -p "$HOME/Library/Caches/BrowserOS/Default/Cache"
    mkdir -p "$HOME/Library/Application Support/BrowserOS/Default/GPUCache"
    touch "$HOME/Library/Caches/BrowserOS/Default/Cache/data_0" \
        "$HOME/Library/Application Support/BrowserOS/Default/GPUCache/gpu_data"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "$2|$1"; }
clean_service_worker_cache() { :; }
note_activity() { :; }
pgrep() {
    local arg
    for arg in "$@"; do
        if [[ "$arg" == "BrowserOS" || "$arg" == "BrowserOS Helper" || "$arg" == *"/BrowserOS[.]app/"* ]]; then
            return 0
        fi
    done
    return 1
}
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_browsers
EOF

    [ "$status" -eq 0 ]
    [[ "$output" != *"BrowserOS HTTP cache"* ]] || return 1
    [[ "$output" != *"BrowserOS code cache"* ]] || return 1
    [[ "$output" != *"BrowserOS GPU cache"* ]] || return 1

    rm -rf "$HOME/Library"
}

@test "user cleanup process guards keep caches when pgrep cannot tell" {
    # These guards used `pgrep -x App && running=true` or `if pgrep; then
    # skip`, so a pgrep error (exit 2/3, or no pgrep) read as "not running"
    # and the cleanup ran against a possibly live app. Each case runs with
    # pgrep reporting a clean miss first, proving the fixture reaches the
    # sink, then with pgrep failing, where the sink must not run.
    local row case_name sink display_name pgrep_rc case_home failures=""
    for row in \
        "mail|Mail Downloads/OPENING/old.bin|Mail Downloads" \
        "arc|Arc code cache|Arc profile caches" \
        "brave|Brave code cache|Brave profile caches" \
        "vivaldi|Vivaldi code cache|Vivaldi profile caches" \
        "qqbrowser|QQ Browser code cache|QQ Browser profile caches" \
        "browseros|BrowserOS GPU cache|BrowserOS profile caches" \
        "utm|UTM app cache|UTM caches"; do
        IFS='|' read -r case_name sink display_name <<< "$row"
        for pgrep_rc in 1 2; do
            case_home="$HOME/pgrep-unknown-$case_name-$pgrep_rc"
            mkdir -p "$case_home"
            run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" \
                CASE="$case_name" PGREP_RC="$pgrep_rc" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
pgrep() { return "$PGREP_RC"; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
clean_service_worker_cache() { :; }
get_path_size_kb() { echo 6000; }
safe_clean() { local n=$#; echo "SINK:${!n}"; }
safe_remove() { echo "SINK:$1"; }
support="$HOME/Library/Application Support"
case "$CASE" in
    mail)
        # Mail keeps each opened attachment in its own folder.
        mkdir -p "$HOME/Library/Mail Downloads/OPENING"
        echo x > "$HOME/Library/Mail Downloads/OPENING/old.bin"
        touch -t 202401010000 "$HOME/Library/Mail Downloads/OPENING/old.bin"
        touch -t 202401010000 "$HOME/Library/Mail Downloads/OPENING"
        _clean_mail_downloads
        ;;
    arc)
        mkdir -p "$support/Arc/User Data/Default/Code Cache"
        clean_browsers
        ;;
    brave)
        mkdir -p "$support/BraveSoftware/Brave-Browser/Default/Code Cache"
        clean_browsers
        ;;
    vivaldi)
        mkdir -p "$support/Vivaldi/Default/Code Cache"
        clean_browsers
        ;;
    qqbrowser)
        mkdir -p "$support/QQBrowser3/Default/Code Cache"
        clean_browsers
        ;;
    browseros)
        mkdir -p "$support/BrowserOS/Default/GPUCache"
        echo x > "$support/BrowserOS/Default/GPUCache/data_0"
        clean_browsers
        ;;
    utm)
        mkdir -p "$HOME/Library/Caches/com.utmapp.UTM"
        echo x > "$HOME/Library/Caches/com.utmapp.UTM/blob"
        clean_utm_caches
        ;;
esac
EOF
            rm -rf "$case_home"
            if [[ "$status" -ne 0 ]]; then
                failures+="$case_name pgrep=$pgrep_rc exited $status: $output"$'\n'
            elif [[ $pgrep_rc -eq 1 ]]; then
                if [[ "$output" != *"SINK:"*"$sink"* ]]; then
                    failures+="$case_name positive control never reached the sink: $output"$'\n'
                fi
            else
                if [[ "$output" == *"SINK:"*"$sink"* ]]; then
                    failures+="$case_name cleaned while pgrep could not tell"$'\n'
                fi
                if [[ "$output" != *"$display_name · stopped (process state unknown)"* ]]; then
                    failures+="$case_name did not report the unknown process state"$'\n'
                fi
            fi
        done
    done
    # Every row runs before failing, so one red run names every broken guard.
    [ -z "$failures" ] || {
        printf '%s' "$failures"
        return 1
    }
}

@test "clean_application_support_logs skips when no access" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
note_activity() { :; }
clean_application_support_logs
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Skipped: No permission"* ]]
}

@test "clean_apple_silicon_caches exits when not M-series" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" IS_M_SERIES=false /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
safe_clean() { echo "$2"; }
clean_apple_silicon_caches
EOF

    [ "$status" -eq 0 ]
    [[ -z "$output" ]]
}

@test "clean_user_essentials includes dotfiles in Trash cleanup" {
    mkdir -p "$HOME/.Trash"
    touch "$HOME/.Trash/.hidden_file"
    touch "$HOME/.Trash/.DS_Store"
    touch "$HOME/.Trash/regular_file.txt"
    mkdir -p "$HOME/.Trash/.hidden_dir"
    mkdir -p "$HOME/.Trash/regular_dir"

    run /bin/bash << 'EOF'
set -euo pipefail
count=0
while IFS= read -r -d '' item; do
    ((count++)) || true
    echo "FOUND: $(basename "$item")"
done < <(command find "$HOME/.Trash" -mindepth 1 -maxdepth 1 -print0 2> /dev/null || true)
echo "COUNT: $count"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"COUNT: 5"* ]] || return 1
    [[ "$output" == *"FOUND: .hidden_file"* ]] || return 1
    [[ "$output" == *"FOUND: .DS_Store"* ]] || return 1
    [[ "$output" == *"FOUND: .hidden_dir"* ]] || return 1
    [[ "$output" == *"FOUND: regular_file.txt"* ]]
}

run_external_volume_metadata_probe() {
    local metadata="$1" probe_status="${2:-0}"
    local fixture_home="$BATS_TEST_TMPDIR/external-metadata"
    mkdir -p "$fixture_home"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" MOCK_DISK_INFO="$metadata" \
        MOCK_DISK_STATUS="$probe_status" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
mkdir -p "$HOME/bin" "$HOME/volumes/USB"
cat > "$HOME/bin/diskutil" <<'MOCK'
#!/bin/bash
printf '%s\n' "$MOCK_DISK_INFO"
exit "$MOCK_DISK_STATUS"
MOCK
chmod +x "$HOME/bin/diskutil"
export PATH="$HOME/bin:$PATH"
export MOLE_EXTERNAL_VOLUMES_ROOT="$HOME/volumes"
validate_external_volume_target "$HOME/volumes/USB"
EOF
}

@test "external volume metadata rejects failed probes even with a complete external plist" {
    for probe_status in 1 124 137; do
        run_external_volume_metadata_probe '<plist version="1.0"><dict><key>Internal</key><false/><key>BusProtocol</key><string>USB</string></dict></plist>' "$probe_status"
        [ "$status" -ne 0 ] || return 1
    done
}

@test "external volume metadata requires a typed external fact" {
    for field in '' '<key>Internal</key><string>false</string>' '<key>Internal</key><integer>0</integer>'; do
        run_external_volume_metadata_probe "<plist version=\"1.0\"><dict>$field<key>BusProtocol</key><string>USB</string></dict></plist>"
        [ "$status" -ne 0 ] || return 1
    done
}

@test "external volume metadata refuses malformed and internal plists" {
    for metadata in '<plist><dict>' '<plist version="1.0"><dict><key>Internal</key><true/><key>BusProtocol</key><string>USB</string></dict></plist>'; do
        run_external_volume_metadata_probe "$metadata"
        [ "$status" -ne 0 ] || return 1
    done
}

@test "external volume metadata refuses missing and network protocols" {
    for protocol in '' SMB NFS AFP CIFS WebDAV; do
        run_external_volume_metadata_probe "<plist version=\"1.0\"><dict><key>Internal</key><false/><key>BusProtocol</key><string>$protocol</string></dict></plist>"
        [ "$status" -ne 0 ] || return 1
    done
}

@test "external volume metadata accepts a complete local external plist" {
    run_external_volume_metadata_probe '<plist version="1.0"><dict><key>Internal</key><false/><key>BusProtocol</key><string>USB</string></dict></plist>'
    [ "$status" -eq 0 ]
    [[ "$output" == */volumes/USB ]]
}

@test "validate_external_volume_target canonicalizes root before comparing target" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"

mock_bin="$HOME/bin"
mkdir -p "$mock_bin"
cat > "$mock_bin/diskutil" <<'MOCK'
#!/bin/bash
printf '%s\n' '<plist version="1.0"><dict><key>Internal</key><false/><key>BusProtocol</key><string>USB</string></dict></plist>'
MOCK
chmod +x "$mock_bin/diskutil"
export PATH="$mock_bin:$PATH"

real_root="$(mktemp -d "$HOME/ext-real.XXXXXX")"
link_root="$HOME/ext-link"
ln -s "$real_root" "$link_root"
mkdir -p "$link_root/USB"
export MOLE_EXTERNAL_VOLUMES_ROOT="$link_root"

resolved=$(validate_external_volume_target "$link_root/USB")
echo "RESOLVED=$resolved"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"RESOLVED="*"/USB"* ]] || return 1
    [[ "$output" != *"must be under"* ]]
}

@test "validate_external_volume_target refuses internal volumes and an empty answer (#1818)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"

mock_bin="$HOME/bin-disk-location"
mkdir -p "$mock_bin"
cat > "$mock_bin/diskutil" <<'MOCK'
#!/bin/bash
printf '%s\n' "$MOCK_DISK_INFO"
MOCK
chmod +x "$mock_bin/diskutil"
export PATH="$mock_bin:$PATH"

volumes="$(mktemp -d "$HOME/ext-volumes.XXXXXX")"
mkdir -p "$volumes/Data"
export MOLE_EXTERNAL_VOLUMES_ROOT="$volumes"

# Typed metadata works independently of the human-readable diskutil labels.
export MOCK_DISK_INFO='<plist version="1.0"><dict><key>Internal</key><true/><key>BusProtocol</key><string>Apple Fabric</string></dict></plist>'
validate_external_volume_target "$volumes/Data" > /dev/null && echo "ACCEPTED_INTERNAL"

# A USB drive stays accepted.
export MOCK_DISK_INFO='<plist version="1.0"><dict><key>Internal</key><false/><key>BusProtocol</key><string>USB</string></dict></plist>'
validate_external_volume_target "$volumes/Data" > /dev/null && echo "ACCEPTED_EXTERNAL"

# No answer (diskutil missing, failed or timed out) cannot prove external.
export MOCK_DISK_INFO=''
validate_external_volume_target "$volumes/Data" > /dev/null && echo "ACCEPTED_EMPTY" || true
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Refusing to clean an internal volume"* ]] || return 1
    [[ "$output" != *"ACCEPTED_INTERNAL"* ]] || return 1
    [[ "$output" != *"ACCEPTED_EMPTY"* ]] || return 1
    [[ "$output" == *"diskutil could not describe"* ]] || return 1
    [[ "$output" == *"ACCEPTED_EXTERNAL"* ]]
}

@test "clean_app_caches caps precise sandbox size scans when many containers exist" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true MOLE_CONTAINER_CACHE_PRECISE_SIZE_LIMIT=2 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
safe_clean() { :; }
clean_support_app_data() { :; }
clean_group_container_caches() { :; }
bytes_to_human() { echo "0B"; }
note_activity() { :; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
files_cleaned=0
total_size_cleaned=0
total_items=0

count_file="$HOME/size-count"
get_path_size_kb() {
    local count
    count=$(cat "$count_file" 2> /dev/null || echo "0")
    count=$((count + 1))
    echo "$count" > "$count_file"
    echo "1"
}

for i in $(seq 1 5); do
    mkdir -p "$HOME/Library/Containers/com.example.$i/Data/Library/Caches"
    touch "$HOME/Library/Containers/com.example.$i/Data/Library/Caches/file-$i.tmp"
done

clean_app_caches
echo "SIZE_CALLS=$(cat "$count_file")"
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"Sandboxed app caches"* ]] || return 1
    [[ "$output" == *"SIZE_CALLS=2"* ]]
}

@test "clean_app_caches stops before deleting when a container size probe times out" {
    local container="$HOME/Library/Containers/com.example.timeout/Data/Library/Caches"
    mkdir -p "$container"
    touch "$container/payload"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false \
        MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
safe_clean() { :; }
safe_remove() { echo "UNEXPECTED_DELETE:$1"; }
clean_support_app_data() { :; }
clean_group_container_caches() { echo "UNEXPECTED_CONTINUATION"; }
clean_handoff_pasteboard_cache() { echo "UNEXPECTED_CONTINUATION"; }
note_activity() { :; }
get_path_size_kb() { return 124; }
files_cleaned=0
total_size_cleaned=0
total_items=0

set +e
clean_app_caches
rc=$?
set -e
printf 'RC=%s CANCEL=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS"
[[ $rc -eq 124 && $MOLE_CLEAN_CANCEL_STATUS -eq 124 ]]
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=124 CANCEL=124"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DELETE"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_CONTINUATION"* ]]
}

# Regression for discussion #583: the only Dia row used to be
# ~/Library/Caches/company.thebrowser.dia, where that measurement found Sentry
# state, not Chromium caches; the directory can also contain Sparkle updates.
# The actual Chromium caches live under
# ~/Library/Caches/Dia/User Data and ~/Library/Application Support/Dia/User Data,
# so `mo clean` reclaimed 0 bytes from Dia. Paths below were measured on Dia
# 1.41.1 (bundle company.thebrowser.dia), not inferred from Chromium convention.
@test "clean_browsers covers the real Dia cache locations" {
    mkdir -p "$HOME/Library/Caches/company.thebrowser.dia/io.sentry"
    mkdir -p "$HOME/Library/Caches/Dia/User Data/Default/Cache/Cache_Data"
    mkdir -p "$HOME/Library/Caches/Dia/User Data/Default/Code Cache/js"
    mkdir -p "$HOME/Library/Application Support/Dia/User Data/GraphiteDawnCache"
    mkdir -p "$HOME/Library/Application Support/Dia/User Data/GPUPersistentCache"
    mkdir -p "$HOME/Library/Application Support/Dia/User Data/component_crx_cache"
    mkdir -p "$HOME/Library/Application Support/Dia/User Data/extensions_crx_cache"
    mkdir -p "$HOME/Library/Application Support/Dia/User Data/Default/DawnGraphiteCache"
    mkdir -p "$HOME/Library/Application Support/Dia/User Data/Default/DawnWebGPUCache"
    mkdir -p "$HOME/Library/Application Support/Dia/User Data/Default/GPUCache"
    touch "$HOME/Library/Caches/Dia/User Data/Default/Cache/Cache_Data/entry"
    touch "$HOME/Library/Application Support/Dia/User Data/component_crx_cache/blob"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
clean_service_worker_cache() { :; }
# Must be mocked: an unmocked pgrep sees the maintainer's real Dia process and
# silently flips this test to the skip branch.
pgrep() { return 1; }
safe_clean() { local n=$#; echo "CLEAN:${!n}"; }
clean_browsers
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"CLEAN:Dia HTTP cache"* ]] || return 1
    [[ "$output" == *"CLEAN:Dia code cache"* ]] || return 1
    [[ "$output" == *"CLEAN:Dia component CRX cache"* ]] || return 1
    [[ "$output" == *"CLEAN:Dia extensions CRX cache"* ]] || return 1
    [[ "$output" == *"CLEAN:Dia Graphite Dawn cache"* ]] || return 1
    [[ "$output" == *"CLEAN:Dia GPU cache"* ]] || return 1
    [[ "$output" == *"CLEAN:Dia Dawn Graphite cache"* ]] || return 1
    [[ "$output" == *"CLEAN:Dia Dawn WebGPU cache"* ]] || return 1
}

@test "clean_browsers skips Dia Application Support caches while Dia runs" {
    mkdir -p "$HOME/Library/Application Support/Dia/User Data/component_crx_cache"
    mkdir -p "$HOME/Library/Caches/Dia/User Data/Default/Cache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
clean_service_worker_cache() { :; }
pgrep() { [[ "${2:-}" == "Dia" ]] && return 0; return 1; }
safe_clean() { local n=$#; echo "CLEAN:${!n}"; }
clean_browsers
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Dia Application Support cache"* ]] || return 1
    [[ "$output" == *"skipped (Dia running)"* ]] || return 1
    [[ "$output" != *"CLEAN:Dia component CRX cache"* ]] || return 1
    [[ "$output" != *"CLEAN:Dia HTTP cache"* ]] || return 1
}

@test "clean_browsers fails closed when the Dia process probe errors" {
    mkdir -p "$HOME/Library/Application Support/Dia/User Data/component_crx_cache"
    mkdir -p "$HOME/Library/Caches/Dia/User Data/Default/Cache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
start_inline_spinner() { :; }
stop_inline_spinner() { :; }
note_activity() { :; }
clean_service_worker_cache() { :; }
pgrep() { return 2; }
safe_clean() { local n=$#; echo "CLEAN:${!n}"; }
clean_browsers
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"skipped (process state unknown)"* ]] || return 1
    [[ "$output" != *"CLEAN:Dia component CRX cache"* ]] || return 1
    [[ "$output" != *"CLEAN:Dia HTTP cache"* ]] || return 1
}

@test "large files includes the unique System Data review targets" {
    local review_home="$HOME/large-review-targets"
    mkdir -p \
        "$review_home/Library/Developer/Xcode/DerivedData" \
        "$review_home/Library/Developer/CoreSimulator/Devices" \
        "$review_home/Library/Containers/com.docker.docker/Data" \
        "$review_home/Library/Caches/deno" \
        "$review_home/go/pkg/mod"

    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
run_with_timeout() {
    shift
    "$@"
}
check_large_file_candidates
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"⊙"* ]] &&
        [[ "$output" == *"Xcode DerivedData"* ]] &&
        [[ "$output" == *"Simulator data"* ]] &&
        [[ "$output" == *"Docker Desktop data"* ]] &&
        [[ "$output" == *"Deno module cache"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"Go module cache"* ]] || {
        echo "$output"
        return 1
    }
}

@test "large files reviews Android, Hugging Face, mise, and Gradle payloads without deleting" {
    local review_home="$HOME/large-review-payloads"
    mkdir -p \
        "$review_home/.android/avd/Pixel_8a.avd" \
        "$review_home/Library/Android/sdk/system-images/android-35" \
        "$review_home/.cache/huggingface/hub" \
        "$review_home/.local/share/mise/installs/node/22.1.0" \
        "$review_home/.gradle/caches/modules-2"
    ln -s "$review_home/.local/share/mise/installs/node" "$review_home/.local/share/mise/installs/nodejs"

    run env -u ANDROID_AVD_HOME -u ANDROID_HOME -u ANDROID_SDK_ROOT -u HF_HOME -u MISE_DATA_DIR \
        HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
run_with_timeout() {
    shift
    "$@"
}


check_large_file_candidates
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Android emulators"* ]] &&
        [[ "$output" == *"Android system images"* ]] &&
        [[ "$output" == *"Hugging Face cache"* ]] &&
        [[ "$output" == *"mise node installs"* ]] &&
        [[ "$output" == *"Gradle caches"* ]] || {
        echo "$output"
        return 1
    }
    # A symlinked tool alias must not double-report the same payload.
    [[ "$output" != *"mise nodejs installs"* ]] || {
        echo "$output"
        return 1
    }
    [ -d "$review_home/.android/avd/Pixel_8a.avd" ] &&
        [ -d "$review_home/Library/Android/sdk/system-images/android-35" ] &&
        [ -d "$review_home/.cache/huggingface/hub" ] &&
        [ -d "$review_home/.local/share/mise/installs/node/22.1.0" ] &&
        [ -d "$review_home/.gradle/caches/modules-2" ]
}

@test "large files reviews only Final Cut Pro and iMovie event renders in real and dry runs" {
    local root="$HOME/render-review"
    run env HOME="$root" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
lib="$HOME/Movies/Short Film.fcpbundle"
event="$lib/First edit"
imovie="$HOME/Movies/iMovie Library.imovielibrary"
render="Render Files/High Quality Media"
mkdir -p "$event/$render" "$event/Original Media" "$event/Transcoded Media/High Quality Media" \
    "$event/Transcoded Media/Proxy Media" "$lib/Small/$render" "$lib/No marker/$render" \
    "$imovie/Trip/$render" "$imovie/Trip/Original Media" "$imovie/Mismatch/$render" \
    "$imovie/Linked/Render Files" "$imovie/Trip/Nested/$render" "$lib/Mismatch/$render" \
    "$HOME/Movies/Other.fcpbundle/Event/$render" "$HOME/elsewhere/$render" "$lib/Linked"
touch "$lib/CurrentVersion.flexolibrary" "$event/CurrentVersion.fcpevent" "$lib/Small/CurrentVersion.fcpevent" \
    "$imovie/CurrentVersion.flexolibrary" "$imovie/Trip/CurrentVersion.imovieevent" "$imovie/Trip/$render/edit.mov" \
    "$imovie/Linked/CurrentVersion.imovieevent" "$imovie/Trip/Nested/CurrentVersion.imovieevent" \
    "$imovie/Mismatch/CurrentVersion.fcpevent" "$lib/Mismatch/CurrentVersion.imovieevent" \
    "$HOME/Movies/Other.fcpbundle/Event/CurrentVersion.fcpevent" "$HOME/elsewhere/CurrentVersion.fcpevent" \
    "$lib/Linked/CurrentVersion.fcpevent" "$event/$render/only-copy.mov"
ln -s "$HOME/elsewhere" "$imovie/Linked/$render"
ln -s "$HOME/elsewhere" "$lib/Linked event"
ln -s "$HOME/elsewhere/Render Files" "$lib/Linked/Render Files"
ln -s "$lib" "$HOME/Movies/Alias.fcpbundle"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
mole_network_volume_mounted() { return 0; }
docker() { return 1; }
safe_clean() { echo "UNEXPECTED_CLEAN"; }
safe_remove() { echo "UNEXPECTED_REMOVE"; }
record_dry_run_cleanup_target() { echo "UNEXPECTED_PREVIEW"; }
run_with_timeout() {
    shift
    if [[ "$1" == du ]]; then
        local path="${!#}"
        [[ "$path" != "$HOME/Movies/"* ]] || printf '%s\n' "$path" >> "$HOME/measured"
        if [[ "$path" == "$lib/Small/$render" ]]; then
            printf '32\t%s\n' "$path"
        else
            printf '2097152\t%s\n' "$path"
        fi
        return 0
    fi
    "$@"
}
for DRY_RUN in true false; do
    check_large_file_candidates
    [[ -f "$event/$render/only-copy.mov" && -f "$imovie/Trip/$render/edit.mov" ]] || exit 1
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local expected="Movies/Short Film.fcpbundle/First edit/Render Files/High Quality Media"
    [[ "$(grep -c 'Final Cut Pro render files.*2[.]15GB.*First edit/Render Files/High Quality Media' <<< "$output")" == 2 ]] || { echo "$output"; return 1; }
    [[ "$(grep -c 'iMovie render files.*2[.]15GB.*Trip/Render Files/High Quality Media' <<< "$output")" == 2 ]] || { echo "$output"; return 1; }
    [[ "$output" != *"UNEXPECTED_"* && "$output" != *"Small/Render Files"* ]] || return 1
    [[ "$(grep -Fxc "$root/$expected" "$root/measured")" == 2 ]] || return 1
    [[ "$(grep -Fxc "$root/Movies/iMovie Library.imovielibrary/Trip/Render Files/High Quality Media" "$root/measured")" == 2 ]] || return 1
    [[ "$(grep -c '/Small/Render Files/High Quality Media$' "$root/measured")" == 2 ]] || return 1
    [[ "$(wc -l < "$root/measured")" -eq 6 ]]
}

@test "large files discards incomplete Final Cut Pro scans and preserves interruption" {
    local mode
    for mode in partial-list partial-size timed-out interrupted; do
        run env HOME="$HOME/fcp-$mode" PROJECT_ROOT="$PROJECT_ROOT" MODE="$mode" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
event="$HOME/Movies/Project.fcpbundle/Event"
mkdir -p "$event/Render Files/High Quality Media" "$HOME/.m2/repository"
touch "$event/../CurrentVersion.flexolibrary" "$event/CurrentVersion.fcpevent"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
mole_network_volume_mounted() { return 0; }
docker() { return 1; }
run_with_timeout() {
    shift
    if [[ "$1" == "$FIND_BSD" && " $* " == *" $HOME/Movies "* ]]; then
        echo 'listed' >> "$HOME/probes"
        printf '%s\0' "$event"
        [[ "$MODE" != partial-list ]] || return 1
        return 0
    fi
    if [[ "$1" == du ]]; then
        printf '2097152\t%s\n' "${!#}"
        if [[ "${!#}" == "$event/Render Files/High Quality Media" ]]; then
            echo 'measured' >> "$HOME/probes"
            case "$MODE" in
                partial-size) return 1 ;;
                timed-out) return 124 ;;
                interrupted) return 130 ;;
            esac
        fi
        return 0
    fi
    "$@"
}
check_large_file_candidates
EOF
        [[ "$output" != *"Final Cut Pro render files"* ]] || return 1
        if [[ "$mode" == interrupted ]]; then
            [ "$status" -eq 130 ] || { echo "$output"; return 1; }
            [[ "$output" != *"Maven local repository"* ]] || return 1
        else
            [ "$status" -eq 0 ] || { echo "$output"; return 1; }
            [[ "$output" == *"Maven local repository"* ]] || return 1
        fi
        local trace=listed
        [[ "$mode" == partial-list ]] || trace+=$'\nmeasured'
        [[ "$(cat "$HOME/fcp-$mode/probes")" == "$trace" ]] || return 1
    done
}

@test "large files reports large E5RT caches without deleting or following links (#1631)" {
    local review_home
    review_home=$(mktemp -d "$HOME/e5rt-review.XXXXXX")
    mkdir -p "$review_home/Library/Caches/python/com.apple.e5rt.e5bundlecache" \
        "$review_home/Library/Caches/small/com.apple.e5rt.e5bundlecache" \
        "$review_home/elsewhere/com.apple.e5rt.e5bundlecache"
    ln -s "$review_home/elsewhere" "$review_home/Library/Caches/linked-owner"
    ln -s "$review_home/elsewhere/com.apple.e5rt.e5bundlecache" "$review_home/Library/Caches/python/linked-cache"
    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
defaults() { return 1; }
docker() { return 1; }
safe_clean() { printf 'UNEXPECTED_DELETE\n'; }
run_with_timeout() {
    shift
    if [[ "$1" == du ]]; then
        case "${!#}" in
            */small/*) printf '16\t%s\n' "${!#}" ;;
            *) printf '75497472\t%s\n' "${!#}" ;;
        esac
    else
        "$@"
    fi
}
check_large_file_candidates
holds_compiled_model_cache "$HOME/Library/Caches/python" || exit 1
holds_compiled_model_cache "$HOME/Library/Caches/python/com.apple.e5rt.e5bundlecache" || exit 1
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Compiled model cache (python)"* ]] || return 1
    [[ "$output" != *"Compiled model cache (small)"* ]] || return 1
    [[ "$output" != *"linked-owner"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_DELETE"* ]] || return 1
    [ -d "$review_home/Library/Caches/python/com.apple.e5rt.e5bundlecache" ]
}

@test "large files discards partial E5RT measurements and continues later review (#1631)" {
    local review_home
    review_home=$(mktemp -d "$HOME/e5rt-timeout.XXXXXX")
    mkdir -p "$review_home/Library/Caches/python/com.apple.e5rt.e5bundlecache" "$review_home/.android/avd"
    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
defaults() { return 1; }
docker() { return 1; }
run_with_timeout() {
    shift
    if [[ "$1" == du ]]; then
        printf '75497472\t%s\n' "${!#}"
        if [[ "${!#}" == */com.apple.e5rt.e5bundlecache ]]; then
            printf 'MEASURED_E5RT\n' >&3
            return 124
        fi
        return 0
    fi
    "$@"
}
check_large_file_candidates 3> "$HOME/measurement.trace"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(cat "$review_home/measurement.trace")" = MEASURED_E5RT ] || return 1
    [[ "$output" != *"Compiled model cache"* ]] || return 1
    [[ "$output" == *"Android emulators"* ]]
}

@test "large files keeps a du total that skipped unreadable entries" {
    local review_home
    review_home=$(mktemp -d "$HOME/du-partial.XXXXXX")
    mkdir -p "$review_home/Library/Developer/CoreSimulator/Devices"
    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
defaults() { return 1; }
docker() { return 1; }
run_with_timeout() {
    shift
    if [[ "$1" == du ]]; then
        # BSD du prints the readable total and exits 1 for an unreadable entry.
        printf '12000000\t%s\n' "${!#}"
        return 1
    fi
    "$@"
}
check_large_file_candidates
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Simulator data"* ]]
}

@test "large files skips an E5RT total that missed unreadable entries (#1631)" {
    local review_home
    review_home=$(mktemp -d "$HOME/e5rt-partial.XXXXXX")
    mkdir -p "$review_home/Library/Caches/python/com.apple.e5rt.e5bundlecache" \
        "$review_home/Library/Developer/CoreSimulator/Devices"
    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
defaults() { return 1; }
docker() { return 1; }
run_with_timeout() {
    shift
    if [[ "$1" == du ]]; then
        # BSD du prints the readable total and exits 1 for an unreadable entry.
        printf '12000000\t%s\n' "${!#}"
        return 1
    fi
    "$@"
}
check_large_file_candidates
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"Compiled model cache"* ]] || return 1
    [[ "$output" == *"Simulator data"* ]]
}

@test "large files continues later rows when the E5RT listing has no scratch file" {
    local review_home
    review_home=$(mktemp -d "$HOME/e5rt-scratch.XXXXXX")
    mkdir -p "$review_home/Library/Caches/python/com.apple.e5rt.e5bundlecache" "$review_home/.android/avd"
    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { echo "ACTIVITY"; }
defaults() { return 1; }
docker() { return 1; }
create_temp_file() { return 1; }
run_with_timeout() {
    shift
    if [[ "$1" == du ]]; then
        printf '75497472\t%s\n' "${!#}"
        return 0
    fi
    "$@"
}
check_large_file_candidates
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"Compiled model cache"* ]] || return 1
    [[ "$output" == *"Android emulators"* ]] || return 1
    [[ "$output" == *"ACTIVITY"* ]]
}

@test "large files discards incomplete E5RT discovery and propagates measurement signals (#1631)" {
    local review_home
    review_home=$(mktemp -d "$HOME/e5rt-errors.XXXXXX")
    mkdir -p "$review_home/Library/Caches/python/com.apple.e5rt.e5bundlecache" "$review_home/.android/avd"
    local mode
    for mode in listing_failure measurement_signal spent_budget; do
        run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" CASE_MODE="$mode" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
defaults() { return 1; }
docker() { return 1; }
run_with_timeout() {
    shift
    if [[ "$1" == find && "$2" == "$HOME/Library/Caches" ]]; then
        printf 'LISTING\n' >&3
        printf '%s\0' "$HOME/Library/Caches/python/com.apple.e5rt.e5bundlecache"
        if [[ "$CASE_MODE" == listing_failure ]]; then return 1; fi
        if [[ "$CASE_MODE" == spent_budget ]]; then SECONDS=$((SECONDS + MOLE_TIMEOUT_HINT_SCAN_SEC)); fi
        return 0
    fi
    if [[ "$1" == du ]]; then
        if [[ "${!#}" == */com.apple.e5rt.e5bundlecache ]]; then
            printf 'MEASURED\n' >&3
            return 130
        fi
        printf '2097152\t%s\n' "${!#}"
        return 0
    fi
    "$@"
}
check_large_file_candidates 3> "$HOME/$CASE_MODE.trace"
EOF
        if [[ "$mode" == measurement_signal ]]; then
            [ "$status" -eq 130 ] || { echo "$output"; return 1; }
            [ "$(cat "$review_home/$mode.trace")" = $'LISTING\nMEASURED' ] || return 1
            [[ "$output" != *"Android emulators"* ]] || return 1
        else
            [ "$status" -eq 0 ] || { echo "$output"; return 1; }
            [ "$(cat "$review_home/$mode.trace")" = LISTING ] || return 1
            [[ "$output" == *"Android emulators"* ]] || return 1
        fi
        [[ "$output" != *"Compiled model cache"* ]] || return 1
    done
}

@test "large files reviews installed FVM Flutter SDKs without deleting" {
    local review_home="$HOME/large-review-fvm"
    mkdir -p "$review_home/fvm/versions/3.47.5" "$review_home/custom-fvm/versions/3.44.0"

    local fvm_env
    for fvm_env in default custom; do
        if [[ "$fvm_env" == "default" ]]; then
            run env -u FVM_CACHE_PATH HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" \
                /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
format_path_link() { printf '%s' "$1"; }
run_with_timeout() {
    shift
    "$@"
}
check_large_file_candidates
EOF
        else
            run env FVM_CACHE_PATH="$review_home/custom-fvm" HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" \
                /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
format_path_link() { printf '%s' "$1"; }
run_with_timeout() {
    shift
    "$@"
}
check_large_file_candidates
EOF
        fi
        [ "$status" -eq 0 ] || {
            echo "$fvm_env: $output"
            return 1
        }
        if [[ "$fvm_env" == "default" ]]; then
            [[ "$output" == *"FVM Flutter SDKs"*"$review_home/fvm/versions"* ]] || {
                echo "$fvm_env: $output"
                return 1
            }
        else
            [[ "$output" == *"FVM Flutter SDKs"*"$review_home/custom-fvm/versions"* ]] || {
                echo "$fvm_env: $output"
                return 1
            }
        fi
    done
    # Report only: both SDK folders must still exist afterwards.
    [ -d "$review_home/fvm/versions/3.47.5" ] &&
        [ -d "$review_home/custom-fvm/versions/3.44.0" ]
}

@test "large files names Feishu data only once the app that writes it is gone, without deleting" {
    local review_home="$HOME/large-review-feishu"
    local support="$review_home/Library/Application Support"
    mkdir -p "$support/LarkShell/sdk_storage" "$support/LarkInternational" \
        "$support/LarkShell-ka-acme1" "$support/LarkShell-ka-a b" "$support/LarkShell-ka-a.b" "$review_home/elsewhere"
    ln -s "$review_home/elsewhere" "$support/LarkShell-ka-linked"

    local installed
    for installed in none com.electron.lark com.larksuite.larkApp com.dancesuite.dance.ka.acme1.mac signal; do
        run env INSTALLED="$installed" HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" \
            /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
format_path_link() { printf '%s' "$1"; }
run_with_timeout() {
    shift
    "$@"
}
bundle_has_installed_app() {
    [[ "$INSTALLED" != signal ]] || return 130
    [[ "$1" == "$INSTALLED" ]]
}
check_large_file_candidates
EOF
        if [[ "$installed" == signal ]]; then
            [ "$status" -eq 130 ] || { echo "$output"; return 1; }
            continue
        fi
        [ "$status" -eq 0 ] || { echo "$installed: $output"; return 1; }
        local folder id shown
        while IFS='|' read -r folder id; do
            shown=false
            grep -Eq "leftover data.*Application Support/$folder( |\$)" <<< "$(printf '%s' "$output" | sed $'s/\033\\[[0-9;]*m//g')" && shown=true
            if [[ " $id " == *" $installed "* ]]; then
                [[ "$shown" == false ]] || { echo "$installed still shows $folder: $output"; return 1; }
            else
                [[ "$shown" == true ]] || { echo "$installed hides $folder: $output"; return 1; }
            fi
        done << 'EOF'
LarkShell|com.electron.lark
LarkInternational|com.larksuite.larkApp
LarkShell-ka-acme1|com.dancesuite.dance.ka.acme1.mac
EOF
        [[ "$output" != *"ka-linked"* && "$output" != *"ka-a b"* && "$output" != *"ka-a.b"* ]] || { echo "$output"; return 1; }
    done
    [ -d "$support/LarkShell/sdk_storage" ] && [ -d "$support/LarkInternational" ]
}

@test "large files shows where each row is and closes with how to look inside" {
    local review_home="$HOME/large-review-short-path"
    mkdir -p "$review_home/Library/Application Support/MobileSync/Backup/00008150-DEVICE" "$review_home/.gradle/caches"

    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
format_path_link() { printf 'LINK<%s>TEXT<%s>' "$1" "${2:-}"; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
run_with_timeout() {
    shift
    "$@"
}
# A terminal that renders links still spells the path out, as a link.
MOLE_ANSI_SUPPORTED_CACHE=0
check_large_file_candidates
echo "--- plain"
MOLE_ANSI_SUPPORTED_CACHE=1
check_large_file_candidates
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local linked plain
    linked=$(printf '%s\n' "$output" | sed -n '1,/^--- plain/p')
    plain=$(printf '%s\n' "$output" | sed -n '/^--- plain/,$p')
    [[ "$linked" == *"iOS backups · "*"updated 20"*"LINK<$review_home/Library/Application Support/MobileSync/Backup>TEXT<~/Library/Application Support/MobileSync/Backup>"* ]] || { echo "$output"; return 1; }
    [[ "$linked" == *"Gradle caches"*"LINK<$review_home/.gradle/caches>TEXT<~/.gradle/caches>"* ]] || { echo "$output"; return 1; }
    [[ "$plain" == *"Gradle caches"*"LINK<$review_home/.gradle/caches>"* ]] || { echo "$output"; return 1; }
    [ "$(grep -c 'Kept for you to review · mo analyze <path>' <<< "$plain")" -eq 1 ] || { echo "$output"; return 1; }
}

@test "large files reports backup app snapshots without Time Machine (#1916)" {
    local review_home="$HOME/large-review-snapshots"
    mkdir -p "$review_home"

    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
_mole_mount_table() { echo "/dev/disk3s1s1 on / (apfs, local, journaled)"; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
tmutil() { printf '%s\n' "Snapshots for disk /:" "com.synology.activebackup.F0yvGv9C"; }
run_with_timeout() {
    shift
    "$@"
}
check_large_file_candidates
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"APFS snapshots · "*"1"*"from com.synology.activebackup, deleted files keep using space until removed"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Time Machine local snapshots"* ]] || { echo "$output"; return 1; }
}

@test "large files stops when the snapshot listing is interrupted" {
    local review_home="$HOME/large-review-snapshot-signal"
    mkdir -p "$review_home"

    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
_mole_mount_table() { echo "/dev/disk3s1s1 on / (apfs, local, journaled)"; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { echo "UNEXPECTED_DOCKER_PROBE"; return 1; }
defaults() { return 1; }
run_with_timeout() {
    shift
    if [[ "$1" == "tmutil" ]]; then
        return 130
    fi
    "$@"
}
rc=0
check_large_file_candidates || rc=$?
echo "RC=$rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=130"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"UNEXPECTED_DOCKER_PROBE"* ]] || { echo "$output"; return 1; }
}

@test "large files measures each row once, at most four at a time, and prints them in order" {
    local review_home="$HOME/large-review-pool"
    # path|label in queue order. Each row gets its own size, so a result read
    # from a neighbouring row's file prints a wrong size on that row.
    local -a pool_rows=(
        "Library/Developer/Xcode/DerivedData|Xcode DerivedData"
        "Library/Developer/CoreSimulator/Devices|Simulator data"
        "Library/Application Support/MobileSync/Backup|iOS backups"
        "Library/Mail|Mail data"
        "Library/Updates|macOS updates cache"
        ".lima|Lima data"
        ".colima/_lima|Colima VM data"
        ".m2/repository|Maven local repository"
        ".ivy2/cache|Ivy local repository"
        ".nuget/packages|NuGet packages"
        "Library/pnpm/store|pnpm store"
        ".conda/pkgs|Conda packages"
        ".gradle/caches|Gradle caches"
    )
    local entry row index=0
    mkdir -p "$review_home"
    : > "$review_home/sizes"
    for entry in "${pool_rows[@]}"; do
        row="${entry%%|*}"
        mkdir -p "$review_home/$row"
        # Row N reads as N.00GB: 976563 KB is just over 1e9 bytes.
        printf '%s\t%s\n' "$review_home/$row" "$(((index + 2) * 976563))" >> "$review_home/sizes"
        index=$((index + 1))
    done
    # Developer shells and CI runners export these; the fixture HOME must win.
    run env -u ANDROID_AVD_HOME -u ANDROID_HOME -u ANDROID_SDK_ROOT -u DENO_DIR -u FVM_CACHE_PATH -u HF_HOME -u MISE_DATA_DIR \
        HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
format_path_link() { printf '%s' "$1"; }
mkdir -p "$HOME/live"
run_with_timeout() {
    shift
    if [[ "$1" == du ]]; then
        local marker="$HOME/live/$RANDOM.$RANDOM"
        : > "$marker"
        printf '%s\n' "${!#}" >> "$HOME/du.calls"
        ls "$HOME/live" | wc -l | tr -d ' ' >> "$HOME/concurrency"
        sleep 0.3
        command rm -f "$marker"
        printf '%s\t%s\n' "$(awk -F'\t' -v p="${!#}" '$1 == p { print $2 }' "$HOME/sizes")" "${!#}"
        return 0
    fi
    "$@"
}
check_large_file_candidates
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # One measurement per folder: a lost pool state re-measured later rows.
    local repeated
    repeated=$(sort "$review_home/du.calls" | uniq -d)
    [[ -z "$repeated" ]] || { echo "measured twice: $repeated"; return 1; }
    [[ "$(wc -l < "$review_home/du.calls" | tr -d ' ')" -eq ${#pool_rows[@]} ]] || { cat "$review_home/du.calls"; return 1; }
    local peak
    peak=$(sort -n "$review_home/concurrency" | tail -1)
    [[ "$peak" -ge 2 && "$peak" -le 4 ]] || { echo "peak=$peak"; return 1; }
    # Every row prints the size measured for its own folder.
    local plain
    plain=$(printf '%s\n' "$output" | sed "s/$(printf '\033')\[[0-9;]*m//g")
    index=0
    for entry in "${pool_rows[@]}"; do
        grep -qF -- "${entry#*|} · $((index + 2)).00GB" <<< "$plain" || { echo "wrong size for ${entry#*|}"; echo "$plain"; return 1; }
        index=$((index + 1))
    done
    # Rows keep their report order whatever order the sizes arrive in.
    local order
    order=$(printf '%s\n' "$output" | grep -oE 'Mail data|Xcode DerivedData|Simulator data|iOS backups|Maven local repository|Gradle caches' | tr '\n' ',')
    [[ "$order" == "Mail data,Xcode DerivedData,Simulator data,iOS backups,Maven local repository,Gradle caches," ]] || { echo "order=$order"; return 1; }
}

@test "large files still reports rows after slow ones use up the shared budget" {
    local review_home="$HOME/large-review-budget"
    # The first four queued rows start the pool; the other four wait behind
    # them. The budget is 6 s, so the first wave gets 4 to 6 s per row.
    mkdir -p \
        "$review_home/Library/Developer/Xcode/DerivedData" \
        "$review_home/Library/Developer/CoreSimulator/Devices" \
        "$review_home/Library/Mail" \
        "$review_home/Library/Mail Downloads" \
        "$review_home/Library/Updates" \
        "$review_home/.lima" \
        "$review_home/.m2/repository" \
        "$review_home/.gradle/caches"
    run env -u ANDROID_AVD_HOME -u ANDROID_HOME -u ANDROID_SDK_ROOT -u DENO_DIR -u FVM_CACHE_PATH -u HF_HOME -u MISE_DATA_DIR \
        HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TIMEOUT_HINT_SCAN_SEC=6 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
format_path_link() { printf '%s' "$1"; }
run_with_timeout() {
    local seconds="$1"
    shift
    if [[ "$1" == du ]]; then
        printf '%s %s %s\n' "$SECONDS" "$seconds" "${!#}" >> "$HOME/du.calls"
        # A row granted more than the 3 s inline budget hangs for all of it.
        if [[ "${seconds%%.*}" -gt 3 ]]; then
            sleep "$seconds"
            return 124
        fi
        printf '2097152\t%s\n' "${!#}"
        return 0
    fi
    "$@"
}
check_large_file_candidates
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # Positive control: the pool did start and its first wave used up the
    # shared budget, so those rows were skipped as timed out.
    [[ "$output" != *"Xcode DerivedData"* && "$output" != *"Simulator data"* &&
        "$output" != *"Mail data"* && "$output" != *"Mail downloads"* ]] || { echo "$output"; cat "$review_home/du.calls"; return 1; }
    # Rows still queued when the deadline passed keep their inline budget
    # instead of inheriting a pool budget, so these four still report.
    [[ "$output" == *"macOS updates cache"* && "$output" == *"Lima data"* &&
        "$output" == *"Maven local repository"* && "$output" == *"Gradle caches"* ]] || { echo "$output"; cat "$review_home/du.calls"; return 1; }
}

@test "large files leaves a row the pool cannot fully budget to the inline probe" {
    local review_home="$HOME/large-review-floor"
    mkdir -p \
        "$review_home/Library/Developer/Xcode/DerivedData" \
        "$review_home/Library/Developer/CoreSimulator/Devices" \
        "$review_home/Library/Application Support/MobileSync/Backup" \
        "$review_home/Library/Mail" \
        "$review_home/Library/Mail Downloads"
    run env -u ANDROID_AVD_HOME -u ANDROID_HOME -u ANDROID_SDK_ROOT -u DENO_DIR -u FVM_CACHE_PATH -u HF_HOME -u MISE_DATA_DIR \
        HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TIMEOUT_HINT_SCAN_SEC=4 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
format_path_link() { printf '%s' "$1"; }
run_with_timeout() {
    local seconds="$1"
    shift
    if [[ "$1" == du ]]; then
        case "${!#}" in
            */Mail\ Downloads)
                # Needs about two seconds: a cut pool budget would time out.
                if [[ "${seconds%%.*}" -lt 2 ]]; then sleep "$seconds"; return 124; fi
                sleep 1.5
                ;;
            *) sleep 3 ;;
        esac
        printf '2097152\t%s\n' "${!#}"
        return 0
    fi
    "$@"
}
check_large_file_candidates
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Mail downloads"* ]] || { echo "$output"; return 1; }
}

@test "large files searches for agent worktrees once" {
    local review_home="$HOME/large-review-worktrees"
    # A queued row makes the size pool and the background search both run.
    mkdir -p "$review_home/www/app/.claude/worktrees/one" "$review_home/.gradle/caches"
    run env -u ANDROID_AVD_HOME -u ANDROID_HOME -u ANDROID_SDK_ROOT -u DENO_DIR -u FVM_CACHE_PATH -u HF_HOME -u MISE_DATA_DIR \
        HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
eval "real_$(declare -f agent_worktree_containers)"
agent_worktree_containers() { printf 'search\n' >> "$HOME/searches"; real_agent_worktree_containers "$@"; }
get_path_size_kb() { printf '2097152\n'; }
check_large_file_candidates
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$(wc -l < "$review_home/searches" | tr -d ' ')" -eq 1 ]] || { cat "$review_home/searches"; return 1; }
    [[ "$output" == *"AI agent worktrees"* ]] || { echo "$output"; return 1; }
}

@test "large files queues every fixed review row for early measurement" {
    local review_home="$HOME/large-review-queue"
    local -a queued_rows=(
        "Library/Mail" "Library/Mail Downloads" "Library/Updates"
        "Library/Developer/Xcode/DerivedData" "Library/Developer/Xcode/Archives"
        "Library/Developer/CoreSimulator/Devices" "Library/Containers/com.docker.docker/Data"
        "Library/Application Support/MobileSync/Backup" ".lmstudio/models"
        "Library/Group Containers/HUAQ24HBR6.dev.orbstack/data" "OrbStack" ".lima" ".colima/_lima"
        ".m2/repository" ".ivy2/cache" ".nuget/packages" "Library/Caches/deno"
        "Library/pnpm/store"
        ".conda/pkgs" "anaconda3/pkgs" ".gradle/caches" ".android/avd"
        "Library/Android/sdk/system-images" ".cache/huggingface"
        ".local/share/mise/installs/node" "fvm/versions"
    )
    local row
    for row in "${queued_rows[@]}"; do
        mkdir -p "$review_home/$row"
    done
    # CI runners export ANDROID_HOME; every row must resolve under the fixture.
    run env -u ANDROID_AVD_HOME -u ANDROID_HOME -u ANDROID_SDK_ROOT -u DENO_DIR -u FVM_CACHE_PATH -u HF_HOME -u MISE_DATA_DIR \
        HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
_large_prefetch_queue_rows
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    for row in "${queued_rows[@]}"; do
        grep -Fxq -- "$review_home/$row" <<< "$output" || { echo "missing $row"; return 1; }
    done
}

@test "large files queue lists every fixed HOME row the report measures" {
    local review_home="$HOME/large-review-drift"
    # Rows spelled as a literal $HOME path in the report are the ones a new
    # row can silently miss; comment lines are skipped so this prose cannot
    # satisfy the pattern, and an empty match must fail instead of passing.
    local -a report_rows=()
    local report_row
    # shellcheck disable=SC2016  # The patterns match the literal text $HOME in user.sh.
    while IFS= read -r report_row; do
        report_rows+=("$report_row")
    done < <(grep -v '^[[:space:]]*#' "$PROJECT_ROOT/lib/clean/user.sh" |
        grep -oE '_report_large_or_stop "[^"]+" "\$HOME/[^"]+"' |
        sed -E 's/.*"\$HOME\/([^"]+)"$/\1/')
    [ "${#report_rows[@]}" -gt 10 ] || { echo "matched ${#report_rows[@]} report rows"; return 1; }
    for report_row in "${report_rows[@]}"; do
        mkdir -p "$review_home/$report_row"
    done

    run env -u ANDROID_AVD_HOME -u ANDROID_HOME -u ANDROID_SDK_ROOT -u DENO_DIR -u FVM_CACHE_PATH -u HF_HOME -u MISE_DATA_DIR \
        HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
_large_prefetch_queue_rows
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    for report_row in "${report_rows[@]}"; do
        grep -Fxq -- "$review_home/$report_row" <<< "$output" || { echo "report row not queued: $report_row"; return 1; }
    done
}

@test "large files dates the irreplaceable rows and leaves caches undated" {
    local review_home="$HOME/large-review-dates"
    mkdir -p \
        "$review_home/Library/Application Support/MobileSync/Backup/00008150-DEVICE" \
        "$review_home/Library/Developer/Xcode/Archives/2025-11-20/App 11-20.xcarchive" \
        "$review_home/Library/Developer/Xcode/Archives/2026-03-04/App 3-04.xcarchive" \
        "$review_home/Library/Developer/Xcode/Archives/2026-03-04/App 3-04 2.xcarchive" \
        "$review_home/Library/Developer/Xcode/DerivedData/Some-project"
    touch -t 202601021200 "$review_home/Library/Application Support/MobileSync/Backup/00008150-DEVICE"
    touch -t 202603041200 "$review_home/Library/Developer/Xcode/Archives/2026-03-04"

    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
run_with_timeout() {
    shift
    "$@"
}
check_large_file_candidates
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    # Size alone cannot decide these two: the date separates a live phone
    # backup from a dead one, and a shipped archive from a stray export.
    [[ "$output" == *"iOS backups"*"2026-01-02"* ]] || {
        echo "$output"
        return 1
    }
    # Archives count their builds and give the month range from the folders.
    [[ "$output" == *"Xcode archives"*"3 builds, Nov 2025 to Mar 2026"* ]] || {
        echo "$output"
        return 1
    }
    # Rebuildable caches stay undated on purpose; their age never changes the
    # answer, and a date on every row would bury the two that matter.
    local derived_row
    derived_row=$(printf '%s\n' "$output" | grep 'Xcode DerivedData' || true)
    [[ -n "$derived_row" ]] || {
        echo "$output"
        return 1
    }
    [[ "$derived_row" != *[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]* ]] || {
        echo "$derived_row"
        return 1
    }
    [[ "$derived_row" == *"1 project"* ]] || {
        echo "$derived_row"
        return 1
    }
}

@test "large files skip a timed-out Mail size check and keep later rows (#1576)" {
    local review_home="$HOME/large-review-mail-timeout"
    mkdir -p \
        "$review_home/Library/Mail" \
        "$review_home/Library/Developer/Xcode/DerivedData"

    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
# Cover both the current get_path_size_kb Mail rows and the review-dir
# helper that sizes through run_with_timeout + du.
get_path_size_kb() {
    [[ "$1" == "$HOME/Library/Mail" ]] && return 124
    printf '2097152\n'
}
run_with_timeout() {
    shift
    [[ "${!#}" == "$HOME/Library/Mail" ]] && return 124
    "$@"
}
check_large_file_candidates
echo AFTER_LARGE_FILES
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"AFTER_LARGE_FILES"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"Mail data"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"Xcode DerivedData"* ]] || {
        echo "$output"
        return 1
    }
}

@test "large files still cancel when Mail sizing is interrupted (#1576)" {
    local review_home="$HOME/large-review-mail-signal"
    mkdir -p \
        "$review_home/Library/Mail" \
        "$review_home/Library/Developer/Xcode/DerivedData"

    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -uo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
get_path_size_kb() {
    [[ "$1" == "$HOME/Library/Mail" ]] && return 130
    printf '2097152\n'
}
run_with_timeout() {
    shift
    [[ "${!#}" == "$HOME/Library/Mail" ]] && return 130
    "$@"
}
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
check_large_file_candidates
echo AFTER_LARGE_FILES
EOF

    [ "$status" -eq 130 ] || {
        echo "status=$status $output"
        return 1
    }
    [[ "$output" != *"AFTER_LARGE_FILES"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$output" != *"Xcode DerivedData"* ]] || {
        echo "$output"
        return 1
    }
}

# Runs Large files against a docker stub that renders whatever
# `system df --format` template production asks for, from rows of
# Type|TotalCount|Active|Size|Reclaimable. The caller reads the Docker line
# out of `output` with `_docker_row`.
_large_files_docker_row() {
    local review_home="$1"
    local rows="$2"
    mkdir -p "$review_home"

    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" DOCKER_DF_ROWS="$rows" \
        DOCKER_HOST_ANSWER="${DOCKER_HOST_ANSWER:-}" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
defaults() { return 1; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
run_with_timeout() {
    shift
    "$@"
}
docker() {
    if [[ "${1:-} ${2:-}" == "context inspect" ]]; then
        [[ "${DOCKER_HOST_ANSWER:-}" != "FAIL" ]] || return 1
        printf '%s\n' "${DOCKER_HOST_ANSWER:-unix:///var/run/docker.sock}"
        return 0
    fi
    [[ "${1:-} ${2:-}" == "system df" && "${3:-}" == "--format" ]] || return 1
    : > "$HOME/.docker-df-called"
    local type total active size reclaimable line
    while IFS='|' read -r type total active size reclaimable; do
        line="$4"
        line=${line//'{{.Type}}'/$type}
        line=${line//'{{.TotalCount}}'/$total}
        line=${line//'{{.Active}}'/$active}
        line=${line//'{{.Size}}'/$size}
        line=${line//'{{.Reclaimable}}'/$reclaimable}
        line=${line//'\t'/$'\t'}
        printf '%s\n' "$line"
    done <<< "$DOCKER_DF_ROWS"
}
check_large_file_candidates
EOF
}

_docker_row() {
    printf '%s\n' "$1" | grep 'Docker storage' || true
}

@test "large files Docker row drops an in-use images reclaimable (moby#51775)" {
    # Colima on Engine 29.2 with the containerd image store: both images back
    # a container, yet the daemon calls all of them reclaimable.
    _large_files_docker_row "$HOME/large-review-docker-containerd" \
        "Images|2|2|7.093GB|7.093GB (100%)
Containers|2|1|846.3MB|3.658MB (0%)
Local Volumes|7|7|65.76MB|0B (0%)
Build Cache|0|0|0B|0B"

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    local docker_row
    docker_row=$(_docker_row "$output")
    [[ "$docker_row" == *"Images 7.093GB, 2/2 in use · Containers 846.3MB, 3.658MB reclaimable · Volumes 65.76MB"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$docker_row" != *"(100%)"* && "$docker_row" != *"Build cache"* && "$docker_row" != *"0B"* ]] || {
        echo "$docker_row"
        return 1
    }
}

@test "large files Docker row drops a 100% images reclaimable while one image is in use" {
    # Same daemon bug with only part of the images in use: 100% is still
    # impossible, because the image a container runs keeps its layers.
    _large_files_docker_row "$HOME/large-review-docker-partial" \
        "Images|3|1|4.2GB|4.2GB (100%)
Containers|1|1|12MB|0B (0%)"

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    local docker_row
    docker_row=$(_docker_row "$output")
    [[ "$docker_row" == *"Images 4.2GB, 1/3 in use · Containers 12MB"* ]] || {
        echo "$output"
        return 1
    }
}

@test "large files Docker row drops a reclaimable figure when every item is in use" {
    # Older clients count the shared layers of in-use images as reclaimable,
    # though no prune can free them while every image backs a container.
    _large_files_docker_row "$HOME/large-review-docker-shared" \
        "Images|3|3|2.8GB|1.1GB (39%)"

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    local docker_row
    docker_row=$(_docker_row "$output")
    [[ "$docker_row" == *"Images 2.8GB, 3/3 in use"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$docker_row" != *"reclaimable"* ]] || {
        echo "$docker_row"
        return 1
    }
}

@test "large files Docker row keeps reclaimable figures that agree with the active counts" {
    _large_files_docker_row "$HOME/large-review-docker-classic" \
        "Images|2|0|2.5GB|2.5GB (100%)
Containers|3|1|40MB|12MB (30%)
Local Volumes|2|1|300MB|100MB (33%)
Build Cache|12|0|1.2GB|1.2GB"

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    local docker_row
    docker_row=$(_docker_row "$output")
    [[ "$docker_row" == *"Images 2.5GB, 2.5GB reclaimable · Containers 40MB, 12MB reclaimable · Volumes 300MB, 100MB reclaimable · Build cache 1.2GB, 1.2GB reclaimable"* ]] || {
        echo "$output"
        return 1
    }
}

@test "large files Docker row leaves out types and reclaimable figures under 1MB" {
    # Docker Desktop 4.98 on the test Mac: a 852.6MB build cache with 12.29kB
    # reclaimable read as noise in the row.
    _large_files_docker_row "$HOME/large-review-docker-small" \
        "Images|5|3|931.5MB|859.1MB (92%)
Containers|5|0|24.58kB|24.58kB (100%)
Local Volumes|3|2|89B|0B (0%)
Build Cache|9|0|852.6MB|12.29kB"

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    local docker_row
    docker_row=$(_docker_row "$output")
    [[ "$docker_row" == *"Images 931.5MB, 859.1MB reclaimable · Build cache 852.6MB"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$docker_row" != *"kB"* && "$docker_row" != *"%"* && "$docker_row" != *"Containers"* && "$docker_row" != *"Volumes"* ]] || {
        echo "$docker_row"
        return 1
    }
}

@test "large files never queries a remote Docker engine (#1922)" {
    # A tcp or ssh context answers for another machine: Mole must not ask it
    # for storage, and the local Docker Desktop data row stays in charge.
    local answer
    mkdir -p "$HOME/large-review-docker-remote/Library/Containers/com.docker.docker/Data"
    for answer in "tcp://10.0.0.5:2376" "ssh://builder@remote" "FAIL"; do
        DOCKER_HOST_ANSWER="$answer" _large_files_docker_row "$HOME/large-review-docker-remote" \
            "Images|5|3|931.5MB|859.1MB (92%)"
        [ "$status" -eq 0 ] || {
            echo "$output"
            return 1
        }
        [[ ! -e "$HOME/large-review-docker-remote/.docker-df-called" && "$output" != *"Docker storage"* ]] &&
            [[ "$output" == *"Docker Desktop data"* ]] || {
            echo "answer=$answer"
            echo "$output"
            return 1
        }
    done
}

@test "external volume cleanup discards a partial metadata scan before deletion" {
    local test_home="$HOME/external-partial-scan"
    local volume="$test_home/External"
    local metadata_file="$volume/._partial"
    mkdir -p "$volume"
    touch "$metadata_file"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" \
        VOLUME="$volume" METADATA_FILE="$metadata_file" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"

DRY_RUN=false
PROTECT_FINDER_METADATA=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
files_cleaned=0
total_size_cleaned=0
total_items=0
probe_mode=partial
probe_status=124

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
clean_ds_store_tree() { :; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
get_path_size_kb() { printf '1\n'; }
mktemp_file() {
    : > "$HOME/external-scan.list"
    printf '%s\n' "$HOME/external-scan.list"
}
run_with_timeout() {
    printf '%s\n' "$*" > "$HOME/find.trace"
    printf '%s\0' "$METADATA_FILE"
    if [[ "$probe_mode" == complete ]]; then
        return 0
    fi
    return "$probe_status"
}
safe_remove() {
    printf 'REMOVE:%s\n' "$1" >> "$HOME/remove.trace"
    return 0
}

for probe_status in 7 124 130; do
    MOLE_CLEAN_CANCEL_STATUS=0
    files_cleaned=0
    total_size_cleaned=0
    total_items=0
    rm -f "$HOME/remove.trace" # SAFE: exact test-owned trace file
    set +e
    clean_external_volume_target "$VOLUME" > "$HOME/partial.output" 2>&1
    partial_rc=$?
    set -e
    expected_cancel=0
    if [[ $probe_status -eq 124 || $probe_status -ge 128 ]]; then
        expected_cancel=$probe_status
    fi
    printf 'PARTIAL_RC=%s CANCEL=%s FILES=%s\n' \
        "$partial_rc" "$MOLE_CLEAN_CANCEL_STATUS" "$files_cleaned"
    [[ $partial_rc -eq $probe_status ]] || exit 1
    [[ "$MOLE_CLEAN_CANCEL_STATUS" -eq $expected_cancel ]] || exit 1
    [[ "$files_cleaned" -eq 0 ]] || exit 1
    [[ ! -e "$HOME/remove.trace" ]] || exit 1
    [[ -f "$METADATA_FILE" ]] || exit 1
done

# Positive control: a complete producer hands the same candidate to the sink.
probe_mode=complete
MOLE_CLEAN_CANCEL_STATUS=0
clean_external_volume_target "$VOLUME" > "$HOME/complete.output" 2>&1
grep -Fq "REMOVE:$METADATA_FILE" "$HOME/remove.trace" || exit 1
[[ "$files_cleaned" -eq 1 ]] || exit 1
grep -Fq "$VOLUME/.TemporaryItems" "$HOME/find.trace" || exit 1
grep -Fq "$VOLUME/.Trashes" "$HOME/find.trace" || exit 1
grep -Fq -- '-prune' "$HOME/find.trace" || exit 1
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"PARTIAL_RC=7 CANCEL=0 FILES=0"* ]] || return 1
    [[ "$output" == *"PARTIAL_RC=124 CANCEL=124 FILES=0"* ]] || return 1
    [[ "$output" == *"PARTIAL_RC=130 CANCEL=130 FILES=0"* ]] || return 1
}

@test "external volume cleanup refuses a replacement mounted during cleanup" {
    local test_home="$HOME/external-volume-swap"
    local volume="$test_home/External"
    mkdir -p "$volume/.TemporaryItems"
    touch "$volume/.TemporaryItems/cache.tmp"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" VOLUME="$volume" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"

DRY_RUN=false
PROTECT_FINDER_METADATA=true
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
files_cleaned=0
total_size_cleaned=0
total_items=0
volume_generation=original

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
clean_ds_store_tree() { :; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
get_path_size_kb() { printf '1\n'; }
mktemp_file() {
    : > "$HOME/external-scan.list"
    printf '%s\n' "$HOME/external-scan.list"
}
run_with_timeout() { return 0; }
_mole_snapshot_path_identity() {
    _MOLE_PATH_SNAPSHOT_PARENT="${1%/*}"
    _MOLE_PATH_SNAPSHOT_PARENT_ID="1:1"
    _MOLE_PATH_SNAPSHOT_TARGET_ID="2:2"
}
_mole_path_matches_identity() {
    [[ "$1" != "$VOLUME" || "$volume_generation" == original ]]
}
safe_remove() {
    volume_generation=swapped
    local guard="${_MOLE_SAFE_REMOVE_FINAL_GUARD:-}"
    [[ "$guard" == "_mole_external_volume_final_guard" ]] || exit 1
    if "$guard" "$1"; then
        printf 'REMOVE:%s\n' "$1" >> "$HOME/remove.trace"
    fi
    return 1
}

clean_external_volume_target "$VOLUME"
[[ ! -e "$HOME/remove.trace" ]] || exit 1
[[ "$files_cleaned" -eq 0 ]] || exit 1
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
}

@test "external volume scan completes past root-owned metadata trees" {
    local test_home="$HOME/external-owned-volume"
    local volume="$test_home/External"
    mkdir -p "$volume/.Spotlight-V100/Store-V2" "$volume/.fseventsd" \
        "$volume/.DocumentRevisions-V100/staging" "$volume/Photos"
    touch "$volume/Photos/._IMG_0001.jpg" "$volume/.Spotlight-V100/Store-V2/._index"
    # Ownership-enabled volumes carry these as root-owned 700 directories.
    chmod 000 "$volume/.Spotlight-V100/Store-V2" "$volume/.fseventsd" \
        "$volume/.DocumentRevisions-V100/staging"

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" VOLUME="$volume" \
        /bin/bash --noprofile --norc <<'EOF_INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"

DRY_RUN=false
PROTECT_FINDER_METADATA=false
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
files_cleaned=0
total_size_cleaned=0
total_items=0

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
clean_ds_store_tree() { :; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
get_path_size_kb() { printf '1\n'; }
# The sink call discards stdout, so trace to a file.
safe_remove() { printf 'REMOVE:%s\n' "$1" >> "$HOME/remove.trace"; return 0; }

# Negative control: an unpruned walk over the same tree fails on EACCES.
control_rc=0
find -P "$VOLUME" -xdev -type f -name '._*' > /dev/null 2>&1 || control_rc=$?
echo "CONTROL_FIND_RC=$control_rc"

rc=0
clean_external_volume_target "$VOLUME" || rc=$?
echo "RC=$rc CANCEL=$MOLE_CLEAN_CANCEL_STATUS FILES=$files_cleaned"
cat "$HOME/remove.trace"
EOF_INNER
    chmod 755 "$volume/.Spotlight-V100/Store-V2" "$volume/.fseventsd" \
        "$volume/.DocumentRevisions-V100/staging"

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"CONTROL_FIND_RC=1"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=0 CANCEL=0 FILES=1"* ]] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"REMOVE:$volume/Photos/._IMG_0001.jpg"* ]] || return 1
    [[ "$output" != *"REMOVE:$volume/.Spotlight-V100"* ]]
}

@test "clean_trash names a Trash it cannot list instead of skipping silently" {
    local trash_home="$BATS_TEST_TMPDIR/locked-trash-home"
    mkdir -p "$trash_home/.Trash"
    touch "$trash_home/.Trash/kept.tmp"
    chmod 000 "$trash_home/.Trash"

    run env HOME="$trash_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
stop_section_spinner() { :; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
safe_remove() { echo "REMOVE:$1"; }
for DRY_RUN in true false; do
    clean_trash
done
EOF

    chmod 700 "$trash_home/.Trash"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(printf '%s\n' "$output" | grep -c 'Trash · skipped, grant Full Disk Access')" -eq 2 ] || return 1
    [[ "$output" != *"REMOVE:"* ]] || return 1
    [ -e "$trash_home/.Trash/kept.tmp" ]
}

@test "wallpaper cleanup offers only old renders of pictures that are not on screen" {
    local fixture_home="$HOME/wallpaper-renders"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/app_caches.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
clean_support_app_data() { :; }
_clean_user_log_directory() { :; }
_clean_incomplete_downloads() { :; }
safe_clean() {
    local label="${*: -1}"
    [[ "$label" == "Wallpaper agent cache" ]] || return 0
    local path
    for path in "${@:1:$#-1}"; do printf 'OFFER=%s\n' "${path##*/}"; done
}
caches="$HOME/Library/Containers/com.apple.wallpaper.agent/Data/Library/Caches"
renders="$caches/com.apple.wallpaper.caches/extension-com.apple.wallpaper.extension.image"
mkdir -p "$renders" "$caches/com.apple.wallpaper.caches/extension-com.apple.wallpaper.extension.bad..name"
echo x > "$caches/com.apple.wallpaper.caches/extension-com.apple.wallpaper.extension.bad..name/$(printf "%064d" 0 | tr 0 a)-640-480-0-1.bmp"
touch -t "$(/bin/date -v-30d +%Y%m%d%H%M)" "$caches/com.apple.wallpaper.caches/extension-com.apple.wallpaper.extension.bad..name/$(printf "%064d" 0 | tr 0 a)-640-480-0-1.bmp"
echo x > "$caches/com.apple.wallpaper.caches/extension-com.apple.wallpaper.extension.bad..name/$(printf "%064d" 0 | tr 0 f)-640-480-0-1.bmp"
pic() { printf '%064d' 0 | tr 0 "$1"; }
make() { echo x > "$renders/$1"; touch -t "$(/bin/date -v-"$2"d +%Y%m%d%H%M)" "$renders/$1"; }
make "$(pic a)-5120-2880-0-1.bmp" 30   # old, other picture: offered
make "$(pic a)-2560-1440-0-1.bmp" 30   # same old picture, other display: offered
make "$(pic c)-5120-2880-0-1.bmp" 8    # newest 5K render: on screen
make "$(pic c)-2560-1440-0-1.bmp" 40   # same picture as the 5K one: kept
make "$(pic b)-2560-1440-0-1.bmp" 9    # newest render of that size: kept
make "$(pic e)-1920-1080-0-1.bmp" 1    # too young
make "renamed-$(pic d).bmp" 40         # not a render name
echo x > "$caches/rebuildable.bin"
ln -s "$renders/$(pic a)-5120-2880-0-1.bmp" "$renders/$(pic d)-5120-2880-0-1.bmp"
clean_app_caches
EOF

    [ "$status" -eq 0 ] || return 1
    local a c
    a=$(printf '%064d' 0 | tr 0 a)
    c=$(printf '%064d' 0 | tr 0 c)
    [[ "$output" == *"OFFER=${a}-5120-2880-0-1.bmp"* ]] || return 1
    [[ "$output" == *"OFFER=${a}-2560-1440-0-1.bmp"* ]] || return 1
    [ "$(grep -c '^OFFER=' <<< "$output")" -eq 2 ] || return 1
    [[ "$output" != *"OFFER=${c}"* ]] || return 1
    [[ "$output" != *"OFFER=com.apple.wallpaper.caches"* ]] || return 1
}

@test "wallpaper render listing keeps everything on timeout and stops on a signal" {
    local fixture_home="$HOME/wallpaper-renders-status"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/app_caches.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
folder="$HOME/Library/Containers/com.apple.wallpaper.agent/Data/Library/Caches/com.apple.wallpaper.caches/extension-com.apple.wallpaper.extension.image"
mkdir -p "$folder"
hex=$(printf '%064d' 0 | tr 0 a)
touch "$folder/${hex}-5120-2880-0-1.bmp" "$folder/${hex//a/b}-5120-2880-0-1.bmp"
ln -s "$folder/${hex}-5120-2880-0-1.bmp" "$folder/${hex//a/d}-5120-2880-0-1.bmp"
# A partial listing that would otherwise offer one old render; the symlink
# line stands for a listing entry that is no longer a regular file.
partial() {
    printf '%s %s\n' 1 "$folder/${hex}-5120-2880-0-1.bmp" 1 "$folder/${hex//a/d}-5120-2880-0-1.bmp" \
        "$(date +%s)" "$folder/${hex//a/b}-5120-2880-0-1.bmp"
}
run_with_timeout() { partial; return 124; }
rc=0; _wallpaper_stale_render_files || rc=$?
echo "TIMEOUT rc=$rc n=${#_MOLE_WALLPAPER_RENDERS[@]}"
run_with_timeout() { partial; return 130; }
rc=0; _wallpaper_stale_render_files || rc=$?
echo "SIGNAL rc=$rc n=${#_MOLE_WALLPAPER_RENDERS[@]}"
run_with_timeout() { partial; return 0; }
rc=0; _wallpaper_stale_render_files || rc=$?
echo "COMPLETE rc=$rc n=${#_MOLE_WALLPAPER_RENDERS[@]}"

start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
clean_support_app_data() { :; }
_clean_user_log_directory() { :; }
_clean_incomplete_downloads() { :; }
safe_clean() { printf 'CLEAN=%s\n' "${*: -1}"; }
_wallpaper_stale_render_files() { return 130; }
rc=0; clean_app_caches || rc=$?
echo "SECTION rc=$rc"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"COMPLETE rc=0 n=1"* ]] || return 1
    [[ "$output" == *"TIMEOUT rc=0 n=0"* ]] || return 1
    [[ "$output" == *"SIGNAL rc=130 n=0"* ]] || return 1
    [[ "$output" == *"SECTION rc=130"* ]] || return 1
    [[ "$output" == *"CLEAN=Saved application states"* ]] || return 1
    [[ "$output" != *"CLEAN=Media analysis cache"* ]] || return 1
}

@test "wallpaper cleanup caps a backlog, keeps its own probe budget and skips unsafe listings" {
    local fixture_home="$HOME/wallpaper-renders-bounds"
    run env HOME="$fixture_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/app_caches.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
caches="$HOME/Library/Containers/com.apple.wallpaper.agent/Data/Library/Caches"
folder="$caches/com.apple.wallpaper.caches/extension-com.apple.wallpaper.extension.image"
mkdir -p "$folder"
for i in $(seq 1 60); do
    name="$(printf '%064x' "$i")-5120-2880-0-1.bmp"
    echo x > "$folder/$name"
    touch -t "$(/bin/date -v-$((10 + i))d +%Y%m%d%H%M)" "$folder/$name"
done
newest="$(printf '%064x' 999)-5120-2880-0-1.bmp"
echo x > "$folder/$newest"
_wallpaper_stale_render_files
echo "CAPPED n=${#_MOLE_WALLPAPER_RENDERS[@]}"
oldest="$(printf '%064x' 60)-5120-2880-0-1.bmp"
for render in "${_MOLE_WALLPAPER_RENDERS[@]}"; do
    if [[ "$render" == "$folder/$oldest" ]]; then
        echo "OLDEST_OFFERED"
        break
    fi
done

# Each render costs one handle probe; the section budget stays untouched.
_MOLE_CONTAINER_CACHE_PROBE_DEADLINE=""
safe_clean() {
    if [[ "${*: -1}" == "Wallpaper agent cache" ]]; then
        [[ -n "${_MOLE_CONTAINER_CACHE_PROBE_DEADLINE+x}" ]] && _MOLE_CONTAINER_CACHE_PROBE_DEADLINE=spent
    fi
}
_clean_wallpaper_renders
echo "SECTION_BUDGET=[${_MOLE_CONTAINER_CACHE_PROBE_DEADLINE}]"

# A listing larger than the cap cannot show which picture is newest. Without
# the cap check the real old render below would be offered.
(
    run_with_timeout() {
        awk -v f="$folder" 'BEGIN { for (i = 1; i <= 20001; i++) printf "2 %s/%048d%016x-640-480-0-1.bmp\n", f, 0, i }'
        printf '1 %s/%s\n%s %s/%s\n' "$folder" "$oldest" "$(date +%s)" "$folder" "$newest"
    }
    _wallpaper_stale_render_files
    echo "OVERCAP n=${#_MOLE_WALLPAPER_RENDERS[@]}"
)

mv "$caches/com.apple.wallpaper.caches" "$HOME/real-caches"
ln -s "$HOME/real-caches" "$caches/com.apple.wallpaper.caches"
declare -f run_with_timeout > /dev/null || exit 1
_wallpaper_stale_render_files
echo "SYMLINK n=${#_MOLE_WALLPAPER_RENDERS[@]}"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"CAPPED n=50"* ]] || return 1
    [[ "$output" == *"OLDEST_OFFERED"* ]] || return 1
    [[ "$output" == *"SECTION_BUDGET=[]"* ]] || return 1
    [[ "$output" == *"OVERCAP n=0"* ]] || return 1
    [[ "$output" == *"SYMLINK n=0"* ]] || return 1
}

@test "large files leaves out DerivedData that developer tools already covered" {
    local review_home="$HOME/large-review-derived-covered"
    mkdir -p "$review_home/Library/Developer/Xcode/DerivedData" \
        "$review_home/Library/Developer/CoreSimulator/Devices"

    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
get_path_size_kb() { printf '2097152\n'; }
run_with_timeout() { shift; "$@"; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
for covered in false true; do
    _MOLE_DERIVED_DATA_COVERED=$covered
    echo "PASS:$covered"
    check_large_file_candidates
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local first second
    first=$(printf '%s\n' "$output" | sed -n '/^PASS:false/,/^PASS:true/p')
    second=$(printf '%s\n' "$output" | sed -n '/^PASS:true/,$p')
    [[ "$first" == *"Xcode DerivedData"* ]] || { echo "$output"; return 1; }
    [[ "$second" != *"Xcode DerivedData"* ]] || { echo "$output"; return 1; }
    [[ "$second" == *"Simulator data"* ]] || { echo "$output"; return 1; }
}

@test "large files names what the simulator and pnpm rows hold" {
    local review_home="$HOME/large-review-facts"
    local devices="$review_home/Library/Developer/CoreSimulator/Devices"
    mkdir -p "$devices/AAAA" "$devices/BBBB" "$devices/.cache" \
        "$review_home/Library/pnpm/store/v10" "$review_home/Library/pnpm/store/v3" \
        "$review_home/Library/pnpm/store/v11"
    : > "$devices/AAAA/device.plist"
    : > "$devices/BBBB/device.plist"

    run env HOME="$review_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
docker() { return 1; }
defaults() { return 1; }
du() { printf '2097152 %s\n' "${2:-/tmp}"; }
run_with_timeout() {
    shift
    "$@"
}
check_large_file_candidates
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local plain
    plain=$(printf '%s' "$output" | sed $'s/\033\\[[0-9;]*m//g')
    [[ "$plain" == *"Simulator data · 2.15GB · 2 simulators"* ]] || { echo "$plain"; return 1; }
    [[ "$plain" == *"pnpm store · 2.15GB · v3, v10 and v11 stores"* ]] || { echo "$plain"; return 1; }
}

@test "clean_trash preview shows loading while it measures and stops it before the row" {
    rm -rf "$HOME/.Trash" # SAFE: reset this test's temporary HOME fixture before populating it
    mkdir -p "$HOME/.Trash/old-folder"
    printf 'data' > "$HOME/.Trash/old-folder/file"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=true
spinning=false
start_section_spinner() { spinning=true; echo "SPIN:$1"; }
stop_section_spinner() { spinning=false; }
note_activity() { :; }
is_path_whitelisted() { return 1; }
validate_path_for_deletion() { return 0; }
clean_trash
echo "SPINNING_AFTER=$spinning"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SPIN:Measuring Trash..."*"Trash · would empty, 1 item"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SPINNING_AFTER=false"* ]] || { echo "$output"; return 1; }
}

@test "browser and external volume root overrides are honored only in test mode" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        MOLE_CHROME_APP_PATHS="$HOME/override/Chrome.app" \
        MOLE_EDGE_APP_PATHS="$HOME/override/Edge.app" \
        MOLE_BRAVE_APP_PATHS="$HOME/override/Brave.app" \
        MOLE_EXTERNAL_VOLUMES_ROOT="$HOME/override/volumes" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
# The wrappers only choose the bundle list; record it instead of cleaning.
_clean_chromium_old_versions() { shift 3; printf 'PATHS:%s\n' "$*"; }
for mode in 0 1; do
    echo "MODE:$mode"
    MOLE_TEST_MODE=$mode MOLE_TEST_NO_AUTH=0 clean_chrome_old_versions
    MOLE_TEST_MODE=$mode MOLE_TEST_NO_AUTH=0 clean_edge_old_versions
    MOLE_TEST_MODE=$mode MOLE_TEST_NO_AUTH=0 clean_brave_old_versions
    printf 'VOLUMES:%s\n' "$(MOLE_TEST_MODE=$mode MOLE_TEST_NO_AUTH=0 external_volume_root)"
done
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local real_part="${output%%MODE:1*}"
    local test_part="${output#*MODE:1}"
    [[ "$real_part" != *"$HOME/override"* ]] || { echo "override used outside test mode: $output"; return 1; }
    [[ "$real_part" == *"PATHS:/Applications/Google Chrome.app $HOME/Applications/Google Chrome.app"* ]] || return 1
    [[ "$real_part" == *"VOLUMES:/Volumes"* ]] || return 1
    [[ "$test_part" == *"PATHS:$HOME/override/Chrome.app"* ]] || return 1
    [[ "$test_part" == *"PATHS:$HOME/override/Edge.app"* ]] || return 1
    [[ "$test_part" == *"PATHS:$HOME/override/Brave.app"* ]] || return 1
    [[ "$test_part" == *"VOLUMES:$HOME/override/volumes"* ]]
}

@test "clean_handoff_pasteboard_cache continues on non-signal size failure and stops on signal" {
    local size_rc mode case_home pb want_timeouts want_known first_target second_target
    for size_rc in 1 124 130; do
        for mode in dry real; do
            case_home="$BATS_TEST_TMPDIR/pb-size-$size_rc-$mode"
            pb="$case_home/Library/Group Containers/group.com.apple.coreservices.useractivityd/shared-pasteboard"
            mkdir -p "$pb/stale-a" "$pb/stale-b"
            echo "payload" > "$pb/stale-a/data"
            echo "payload" > "$pb/stale-b/data"
            touch -t 202001010000 "$pb/stale-a" "$pb/stale-b"

            run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" SIZE_RC="$size_rc" MODE="$mode" \
                MOLE_CURRENT_COMMAND=clean MOLE_CLEAN_CANCEL_STATUS=0 MOLE_CLEAN_SIZING_TIMEOUTS=0 \
                /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
if [[ "$MODE" == "dry" ]]; then
    DRY_RUN=true
else
    DRY_RUN=false
fi
note_activity() { :; }
is_path_whitelisted() { return 1; }
get_path_size_kb() {
    local first=""
    if [[ ! -e "$HOME/first-target" ]]; then
        printf '%s\n' "$1" > "$HOME/first-target"
    fi
    IFS= read -r first < "$HOME/first-target" || true
    if [[ "$1" == "$first" ]]; then
        return "$SIZE_RC"
    fi
    echo 4
}
record_dry_run_cleanup_target() {
    printf '%s|%s\n' "$1" "$4" >> "$HOME/preview"
}
files_cleaned=0
total_size_cleaned=0
total_items=0
rc=0
clean_handoff_pasteboard_cache || rc=$?
printf 'RC=%s CANCEL=%s TIMEOUTS=%s CLEANED=%s\n' "$rc" "${MOLE_CLEAN_CANCEL_STATUS:-0}" "${MOLE_CLEAN_SIZING_TIMEOUTS:-0}" "$files_cleaned"
EOF

            [ "$status" -eq 0 ] || { echo "$size_rc/$mode: $output"; return 1; }
            if [[ "$size_rc" -eq 130 ]]; then
                [[ "$output" == *"RC=130 CANCEL=130"* ]] || { echo "$output"; return 1; }
                [[ "$output" == *"CLEANED=0"* ]] || { echo "$output"; return 1; }
                [ ! -e "$case_home/preview" ] || return 1
                [ -e "$pb/stale-a" ] || return 1
                [ -e "$pb/stale-b" ] || return 1
            else
                want_timeouts=0
                want_known=true
                if [[ "$size_rc" -eq 124 ]]; then
                    want_timeouts=1
                    want_known=false
                fi
                [[ "$output" == *"RC=0 CANCEL=0 TIMEOUTS=$want_timeouts"* ]] || { echo "$output"; return 1; }
                [[ "$output" == *"CLEANED=2"* ]] || { echo "$output"; return 1; }
                [ -f "$case_home/first-target" ] || return 1
                IFS= read -r first_target < "$case_home/first-target" || true
                second_target="$pb/stale-b"
                if [[ "$first_target" == "$pb/stale-b" ]]; then
                    second_target="$pb/stale-a"
                fi
                if [[ "$mode" == "dry" ]]; then
                    grep -Fxq "$first_target|$want_known" "$case_home/preview" || return 1
                    grep -Fxq "$second_target|true" "$case_home/preview" || return 1
                else
                    [ ! -e "$pb/stale-a" ] || return 1
                    [ ! -e "$pb/stale-b" ] || return 1
                fi
            fi
        done
    done
}

@test "pnpm review includes distinct owner-resolved store roots and older generations" {
    mkdir -p "$HOME/Library/pnpm/store/v10" "$HOME/custom pnpm/store/v11" "$HOME/custom pnpm/store/v10"
    ln -s "$HOME/custom pnpm" "$HOME/pnpm-alias"
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'BASH'
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
_MOLE_PNPM_STORE_PATHS=("$HOME/custom pnpm/store/v11" "$HOME/pnpm-alias/store/v10")
_mole_pnpm_review_paths
BASH
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 2 ]
    [ "${lines[0]}" = "$HOME/Library/pnpm/store" ]
    [ "${lines[1]}" = "$HOME/custom pnpm/store" ]
}

@test "clean_user_essentials skips typescript cache and env-relocated CARGO_HOME / RUSTUP_HOME" {
    mkdir -p \
        "$HOME/Library/Caches/typescript/5.8" \
        "$HOME/Library/Caches/cargo-home/bin" \
        "$HOME/Library/Caches/rustup-home/toolchains" \
        "$HOME/Library/Caches/ordinary-cache"
    printf 'ts\n' > "$HOME/Library/Caches/typescript/5.8/a"
    printf 'bin\n' > "$HOME/Library/Caches/cargo-home/bin/cargo"
    printf 'tc\n' > "$HOME/Library/Caches/rustup-home/toolchains/stable"
    printf 'ok\n' > "$HOME/Library/Caches/ordinary-cache/tmp"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        CARGO_HOME="$HOME/Library/Caches/cargo-home" \
        RUSTUP_HOME="$HOME/Library/Caches/rustup-home" \
        /bin/bash --noprofile --norc << 'BASH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
_clean_user_log_directory() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
safe_clean_guarded() {
    shift
    while [[ $# -gt 1 ]]; do
        printf 'TARGET=%s\n' "$1"
        shift
    done
}
clean_user_essentials
BASH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"TARGET=$HOME/Library/Caches/ordinary-cache"* ]] || return 1
    [[ "$output" != *"typescript"* ]] || return 1
    [[ "$output" != *"cargo-home"* ]] || return 1
    [[ "$output" != *"rustup-home"* ]] || return 1
}

@test "clean_application_support_logs skips empty cache folders without probing process use" {
    local support_home="$HOME/support-empty-fast"
    rm -rf "$support_home"
    local support="$support_home/Library/Application Support"
    mkdir -p "$support/EmptyApp/Code Cache" "$support/EmptyApp/GPUCache" "$support/EmptyApp/Crashpad/completed"
    local probe_log="$BATS_TEST_TMPDIR/in-use.calls"
    : > "$probe_log"

    run env HOME="$support_home" PROJECT_ROOT="$PROJECT_ROOT" PROBE_LOG="$probe_log" DRY_RUN=true \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
update_progress_if_needed() { return 1; }
should_protect_data() { return 1; }
is_critical_system_component() { return 1; }
app_support_dir_in_use() { printf '%s\n' "$1" >> "$PROBE_LOG"; return 1; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_application_support_logs
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(wc -l < "$probe_log" | tr -d ' ')" -eq 0 ]
}

@test "clean_user_essentials retains cache folders holding UNIX sockets and handles probe states" {
    command -v python3 > /dev/null 2>&1 || skip "python3 required"
    local sock_home="$HOME/sock-cache-home"
    rm -rf "$sock_home"
    mkdir -p "$sock_home/Library/Caches/daemon-d1" \
        "$sock_home/Library/Caches/daemon-d2/run" \
        "$sock_home/Library/Caches/ordinary-app"
    printf 'junk\n' > "$sock_home/Library/Caches/ordinary-app/blob.tmp"
    printf 'pid\n' > "$sock_home/Library/Caches/daemon-d1/pid"
    python3 - "$sock_home/Library/Caches/daemon-d1" "$sock_home/Library/Caches/daemon-d2/run" << 'PY'
import os, socket, sys
for d in sys.argv[1:]:
    os.chdir(d)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind("daemon.sock")
    s.close()
PY

    # 1. End-to-end real mode through bin/clean.sh: socket roots kept, ordinary root cleaned.
    run env HOME="$sock_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
_user_cache_root_held_by_singleton() { return 1; }
clean_application_support_logs() { :; }
_clean_user_log_directory() { :; }
clean_trash() { :; }
_clean_recent_items() { :; }
_clean_mail_downloads() { :; }
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_user_essentials
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -S "$sock_home/Library/Caches/daemon-d1/daemon.sock" ] || { echo "depth-1 socket deleted"; return 1; }
    [ -S "$sock_home/Library/Caches/daemon-d2/run/daemon.sock" ] || { echo "depth-2 socket deleted"; return 1; }
    [ ! -e "$sock_home/Library/Caches/ordinary-app" ] || { echo "ordinary cache should be cleaned"; return 1; }

    # 2. Timeout/error on socket probe retains only the failing candidate; signal cancels.
    mkdir -p "$sock_home/Library/Caches/slow-app" "$sock_home/Library/Caches/cleanable-app"
    run env HOME="$sock_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
_user_cache_deno_delete_guard() { return 0; }
_user_cache_root_held_by_singleton() { return 1; }

run_with_timeout() { return 124; }
_MOLE_SAFE_CLEAN_SKIP_PATH=""
rc=0
_user_cache_delete_guard "$HOME/Library/Caches/slow-app" || rc=$?
printf 'TIMEOUT=%s|%s|\n' "$rc" "${_MOLE_SAFE_CLEAN_SKIP_PATH##*/}"

run_with_timeout() { return 130; }
_MOLE_SAFE_CLEAN_SKIP_PATH=""
rc=0
_user_cache_delete_guard "$HOME/Library/Caches/slow-app" || rc=$?
printf 'SIGNAL=%s|%s|\n' "$rc" "$_MOLE_SAFE_CLEAN_SKIP_PATH"

run_with_timeout() { shift; "$@"; }
rc=0
_user_cache_final_guard "$HOME/Library/Caches/daemon-d1" || rc=$?
printf 'FINAL_SOCK=%s\n' "$rc"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"TIMEOUT=1|slow-app|"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"SIGNAL=130||"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"FINAL_SOCK=1"* ]] || { echo "$output"; return 1; }
    rm -rf "$sock_home"
}

@test "_large_prefetch_measure splits a pnpm store and counts what one du counts" {
    local store="$HOME/split pnpm/store"
    mkdir -p "$store/v3/files/00" "$store/v3/files/ff/nested" "$store/v3/tmp" "$store/v10/files/0a" "$store/v10/index/0b"
    # More folders than one du gets, so the total adds up several of them.
    local folder file kb=4
    for folder in {100..179}; do
        mkdir "$store/v3/files/$folder"
        printf 'data' > "$store/v3/files/$folder/file"
    done
    for file in v3/files/00/a v3/files/ff/nested/b v3/files/loose v3/tmp/c "v10/files/0a/d e" v10/index/0b/f v10/index.db top; do
        dd if=/dev/zero of="$store/$file" bs=1024 count=$kb 2> /dev/null
        kb=$((kb * 2))
    done

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" STORE="$store" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
run_with_timeout() {
    printf 'ran=%s\n' "$2" >&2
    shift
    "$@"
}
total_kb() { du -skP "$STORE" | awk '{print $1}'; }
split=$(_large_prefetch_measure 15 "$STORE")
[[ "$split" == "$(total_kb)" ]] || { echo "split=$split"; exit 1; }
# pnpm's global virtual store can hard-link its own files.
mkdir -p "$STORE/v10/links/pkg"
ln "$STORE/v10/files/0a/d e" "$STORE/v10/links/pkg/d e"
linked=$(_large_prefetch_measure 15 "$STORE")
[[ "${linked%%[[:space:]]*}" == "$(total_kb)" ]] || { echo "linked=$linked"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == "ran=/bin/bash"$'\n'"ran=du" ]] || { echo "$output"; return 1; }
}

@test "_large_prefetch_queue_rows schedules pnpm stores first and queues stale JetBrains dirs" {
    local order_home="$HOME/large-prefetch-order"
    rm -rf "$order_home"
    mkdir -p "$order_home/Library/pnpm/store" \
        "$order_home/Library/Mail" \
        "$order_home/.m2/repository" \
        "$order_home/Library/Application Support/JetBrains/PyCharm2024.3" \
        "$order_home/Library/Application Support/JetBrains/PyCharm2025.2"

    run env HOME="$order_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
_large_prefetch_queue_rows
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local first_line=""
    first_line=$(printf '%s\n' "$output" | head -n 1)
    [[ "$first_line" == "$order_home/Library/pnpm/store" ]] || { echo "$output"; return 1; }
    [[ "$output" == *"$order_home/Library/Application Support/JetBrains/PyCharm2024.3"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"$order_home/Library/Application Support/JetBrains/PyCharm2025.2"* ]] || { echo "$output"; return 1; }
}

@test "clean_user_essentials batches shallow socket scan across user cache directories" {
    local batch_home="$HOME/batch-socket-home"
    rm -rf "$batch_home"
    mkdir -p "$batch_home/Library/Caches/app-one" \
        "$batch_home/Library/Caches/app-two" \
        "$batch_home/Library/Caches/daemon-d1" \
        "$batch_home/Library/Caches/daemon-d2/sub" \
        "$batch_home/Library/Logs" \
        "$batch_home/deno-target" \
        "$batch_home/.Trash"
    ln -s "$batch_home/deno-target" "$batch_home/Library/Caches/deno-alias"
    (cd "$batch_home/Library/Caches/daemon-d1" && python3 -c 'import socket; s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.bind("daemon.sock"); s.close()')
    (cd "$batch_home/Library/Caches/daemon-d2/sub" && python3 -c 'import socket; s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.bind("daemon.sock"); s.close()')

    local trace="$batch_home/socket-find.trace"
    : > "$trace"

    run env HOME="$batch_home" DENO_DIR="$batch_home/deno-target" PROJECT_ROOT="$PROJECT_ROOT" TRACE="$trace" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=true
_clean_user_log_directory() { return 0; }
clean_trash() { return 0; }
_clean_recent_items() { return 0; }
_clean_mail_downloads() { return 0; }
safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${!#}"
    local item=""
    for ((i = 1; i < $#; i++)); do
        item="${!i}"
        if "$guard" "$item"; then
            printf 'ALLOWED:%s:%s\n' "$label" "${item##*/}"
        fi
    done
}
_orig_run_with_timeout() { shift; "$@"; }
run_with_timeout() {
    if [[ "$*" == *"-maxdepth 2 -type s"* ]]; then
        printf 'SOCK_FIND:%s\n' "$*" >> "$TRACE"
    fi
    _orig_run_with_timeout "$@"
}
clean_user_essentials
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local find_calls
    find_calls=$(wc -l < "$trace" | tr -d ' ')
    [ "$find_calls" -eq 1 ] || { cat "$trace"; echo "expected 1 batched socket find, got $find_calls"; return 1; }
    [[ "$output" == *"ALLOWED:User app cache:app-one"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"ALLOWED:User app cache:app-two"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"daemon-d1"* && "$output" != *"daemon-d2"* && "$output" != *"deno-alias"* ]] || { echo "$output"; return 1; }

    # 2. Timeout falls back to per-directory _user_cache_holds_socket; signal cancels.
    local fallback_trace="$batch_home/fallback.trace"
    : > "$fallback_trace"
    run env HOME="$batch_home" DENO_DIR="$batch_home/deno-target" PROJECT_ROOT="$PROJECT_ROOT" TRACE="$fallback_trace" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=true
_clean_user_log_directory() { return 0; }
clean_trash() { return 0; }
_clean_recent_items() { return 0; }
_clean_mail_downloads() { return 0; }
safe_clean_guarded() {
    local guard="$1"
    shift
    local item=""
    for ((i = 1; i < $#; i++)); do
        item="${!i}"
        "$guard" "$item" || true
    done
}
run_with_timeout() { return 124; }
_user_cache_holds_socket() {
    printf 'FALLBACK:%s\n' "${1##*/}" >> "$TRACE"
    return 1
}
clean_user_essentials
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx 'FALLBACK:app-one' "$fallback_trace" || { cat "$fallback_trace"; return 1; }
    grep -qx 'FALLBACK:app-two' "$fallback_trace" || { cat "$fallback_trace"; return 1; }

    run env HOME="$batch_home" DENO_DIR="$batch_home/deno-target" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
DRY_RUN=true
run_with_timeout() { return 130; }
rc=0
clean_user_essentials || rc=$?
printf 'SIGNAL_RC=%s\n' "$rc"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SIGNAL_RC=130"* ]] || { echo "$output"; return 1; }
    rm -rf "$batch_home"
}

@test "clean_browsers cleans Helium Service Worker CacheStorage while guarding running Helium and preserving ScriptCache/Database (#2640)" {
    local test_home="$HOME/helium-sw-home"
    local helium_root="$test_home/Library/Application Support/net.imput.helium"
    mkdir -p \
        "$test_home/Library/Caches/net.imput.helium/Default/Cache" \
        "$helium_root/Default/Service Worker/CacheStorage/origin1/cacheA" \
        "$helium_root/Default/Service Worker/CacheStorage/origin_keep/cacheB" \
        "$helium_root/Default/Service Worker/ScriptCache" \
        "$helium_root/Default/Service Worker/Database" \
        "$helium_root/Profile 1/Service Worker/CacheStorage/origin2/cacheC"
    printf 'http-cache\n' > "$test_home/Library/Caches/net.imput.helium/Default/Cache/data_0"
    printf 'https://example.com/\n' > "$helium_root/Default/Service Worker/CacheStorage/origin1/index.txt"
    printf 'cached-bytes\n' > "$helium_root/Default/Service Worker/CacheStorage/origin1/cacheA/entry"
    printf 'https://app.capcut.com/\n' > "$helium_root/Default/Service Worker/CacheStorage/origin_keep/index.txt"
    printf 'protected-bytes\n' > "$helium_root/Default/Service Worker/CacheStorage/origin_keep/cacheB/entry"
    printf 'script-bytes\n' > "$helium_root/Default/Service Worker/ScriptCache/script"
    printf 'db-bytes\n' > "$helium_root/Default/Service Worker/Database/db"
    printf 'https://example.org/\n' > "$helium_root/Profile 1/Service Worker/CacheStorage/origin2/index.txt"
    printf 'profile1-bytes\n' > "$helium_root/Profile 1/Service Worker/CacheStorage/origin2/cacheC/entry"

    # While Helium is running, neither Caches nor Service Worker/CacheStorage is removed.
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/caches.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
pgrep() { [[ "$*" == "-x Helium" ]]; }
safe_clean() { echo "SAFE_CLEAN:${!#}"; }
defer_cleanup_family() { echo "DEFER:$1"; }
note_activity() { :; }
DRY_RUN=false
clean_browsers
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"DEFER:Helium"* ]] || { echo "$output"; return 1; }
    [ -f "$test_home/Library/Caches/net.imput.helium/Default/Cache/data_0" ] || return 1
    [ -d "$helium_root/Default/Service Worker/CacheStorage/origin1/cacheA" ] || return 1
    [ -d "$helium_root/Profile 1/Service Worker/CacheStorage/origin2/cacheC" ] || return 1

    # When Helium is closed, CacheStorage entries clean across profiles while
    # protected domains, ScriptCache, and Database stay untouched.
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/caches.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
pgrep() { return 1; }
safe_clean() { echo "SAFE_CLEAN:${!#}"; }
note_activity() { :; }
DRY_RUN=false
files_cleaned=0
total_size_cleaned=0
total_items=0
clean_browsers
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Helium cache"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"Helium Service Worker"* ]] || { echo "$output"; return 1; }
    [ ! -e "$test_home/Library/Caches/net.imput.helium/Default/Cache/data_0" ] || return 1
    [ ! -e "$helium_root/Default/Service Worker/CacheStorage/origin1/cacheA" ] || return 1
    [ ! -e "$helium_root/Profile 1/Service Worker/CacheStorage/origin2/cacheC" ] || return 1
    [ -f "$helium_root/Default/Service Worker/CacheStorage/origin_keep/cacheB/entry" ] || return 1
    [ -f "$helium_root/Default/Service Worker/ScriptCache/script" ] || return 1
    [ -f "$helium_root/Default/Service Worker/Database/db" ] || return 1
    rm -rf "$test_home"
}

@test "clean_trash stops on safe_remove signal but counts local rm timeout as skipped" {
    local test_home="$HOME/trash-cancel-home"
    mkdir -p "$test_home/.Trash"
    touch "$test_home/.Trash/first" "$test_home/.Trash/second"

    # Signal (130) must stop before touching the second item and propagate 130.
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
MOLE_CURRENT_COMMAND="clean"
MOLE_CLEAN_CANCEL_STATUS=0
DRY_RUN=false
calls=0
safe_remove() {
    calls=$((calls + 1))
    return 130
}
clean_trash && rc=0 || rc=$?
echo "RC=$rc CALLS=$calls CANCEL=${MOLE_CLEAN_CANCEL_STATUS:-}"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=130 CALLS=1 CANCEL=130"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"could not be removed"* ]] || { echo "$output"; return 1; }

    # Per-item rm timeout (124 without sticky MOLE_CLEAN_CANCEL_STATUS) stays local.
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
MOLE_CURRENT_COMMAND="clean"
MOLE_CLEAN_CANCEL_STATUS=0
DRY_RUN=false
calls=0
safe_remove() {
    calls=$((calls + 1))
    return 124
}
clean_trash && rc=0 || rc=$?
echo "RC=$rc CALLS=$calls CANCEL=${MOLE_CLEAN_CANCEL_STATUS:-}"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0 CALLS=2 CANCEL=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"2 items could not be removed"* ]] || { echo "$output"; return 1; }

    # Sticky validation timeout (124 with MOLE_CLEAN_CANCEL_STATUS=124) stops early.
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
MOLE_CURRENT_COMMAND="clean"
MOLE_CLEAN_CANCEL_STATUS=0
DRY_RUN=false
calls=0
safe_remove() {
    calls=$((calls + 1))
    MOLE_CLEAN_CANCEL_STATUS=124
    return 124
}
clean_trash && rc=0 || rc=$?
echo "RC=$rc CALLS=$calls CANCEL=${MOLE_CLEAN_CANCEL_STATUS:-}"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=124 CALLS=1 CANCEL=124"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"could not be removed"* ]] || { echo "$output"; return 1; }

    # Earlier signal (130) must be preserved when safe_remove returns 124.
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
MOLE_CURRENT_COMMAND="clean"
MOLE_CLEAN_CANCEL_STATUS=0
DRY_RUN=false
calls=0
safe_remove() {
    calls=$((calls + 1))
    MOLE_CLEAN_CANCEL_STATUS=130
    return 124
}
clean_trash && rc=0 || rc=$?
echo "RC=$rc CALLS=$calls CANCEL=${MOLE_CLEAN_CANCEL_STATUS:-}"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=130 CALLS=1 CANCEL=130"* ]] || { echo "$output"; return 1; }
    rm -rf "$test_home"
}

@test "clean_application_support_logs propagates safe_remove signals and skips failed items" {
    local test_home="$HOME/appsupport-cancel-home"
    local app_dir="$test_home/Library/Application Support/DemoApp/Code Cache"
    local app2_dir="$test_home/Library/Application Support/SecondApp/Code Cache"
    local gc_dir="$test_home/Library/Group Containers/group.com.apple.contentdelivery/Logs"
    mkdir -p "$app_dir" "$app2_dir" "$gc_dir"
    touch "$app_dir/item1" "$app_dir/item2" "$app2_dir/itemA" "$gc_dir/g1"

    # Item-mode signal (130) must stop before item2 and SecondApp without reporting cleaned.
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
MOLE_CURRENT_COMMAND="clean"
MOLE_CLEAN_CANCEL_STATUS=0
DRY_RUN=false
app_support_dir_in_use() { return 1; }
calls=0
safe_remove() {
    calls=$((calls + 1))
    return 130
}
clean_application_support_logs && rc=0 || rc=$?
echo "RC=$rc CALLS=$calls CANCEL=${MOLE_CLEAN_CANCEL_STATUS:-}"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=130 CALLS=1 CANCEL=130"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Application Support logs/caches"* ]] || { echo "$output"; return 1; }

    # Ordinary failure (1) must not count the item as cleaned.
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
MOLE_CURRENT_COMMAND="clean"
MOLE_CLEAN_CANCEL_STATUS=0
DRY_RUN=false
app_support_dir_in_use() { return 1; }
safe_remove() { return 1; }
clean_application_support_logs && rc=0 || rc=$?
echo "RC=$rc"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Application Support logs/caches"* ]] || { echo "$output"; return 1; }

    # Bulk-mode (>100 entries) signal (130) must stop immediately without reporting cleaned.
    local i
    for ((i = 1; i <= 105; i++)); do
        : > "$app_dir/bulk_$i"
    done
    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
source "$PROJECT_ROOT/lib/clean/user.sh"
MOLE_CURRENT_COMMAND="clean"
MOLE_CLEAN_CANCEL_STATUS=0
DRY_RUN=false
app_support_dir_in_use() { return 1; }
calls=0
safe_remove() {
    calls=$((calls + 1))
    return 130
}
clean_application_support_logs && rc=0 || rc=$?
echo "RC=$rc CALLS=$calls CANCEL=${MOLE_CLEAN_CANCEL_STATUS:-}"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=130 CALLS=1 CANCEL=130"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"Application Support logs/caches"* ]] || { echo "$output"; return 1; }
    rm -rf "$test_home"
}

@test "SwiftUI dropped-file copies survive top-level and container cache sweeps under default and custom whitelists" {
    local test_home="$HOME/swiftui-drag-home"
    rm -rf "$test_home" # SAFE: test-owned directory under fixture HOME
    local top_drag="$test_home/Library/Caches/com.apple.SwiftUI.Drag-550E8400-E29B-41D4-A716-446655440000"
    local top_ordinary="$test_home/Library/Caches/com.example.ordinary"
    local box_root="$test_home/Library/Containers/com.example.sandbox"
    local box_drag="$box_root/Data/Library/Caches/com.apple.SwiftUI.Drag-660E8400-E29B-41D4-A716-446655440000"
    local box_ordinary="$box_root/Data/Library/Caches/com.example.sandbox"
    local grp_root="$test_home/Library/Group Containers/group.com.example.shared"
    local grp_lib_drag="$grp_root/Library/Caches/com.apple.SwiftUI.Drag-770E8400-E29B-41D4-A716-446655440000"
    local grp_direct_drag="$grp_root/Caches/com.apple.SwiftUI.Drag-880E8400-E29B-41D4-A716-446655440000"
    local grp_ordinary="$grp_root/Library/Caches/ordinary.tmp"

    mkdir -p "$top_drag" "$top_ordinary" "$box_drag" "$box_ordinary" \
        "$grp_lib_drag" "$grp_direct_drag" "$test_home/.config/mole"
    printf 'only-copy-video\n' > "$top_drag/Movie.mov"
    printf 'cache\n' > "$top_ordinary/blob.bin"
    printf 'only-copy-pdf\n' > "$box_drag/Report.pdf"
    printf 'box-cache\n' > "$box_ordinary/cache.db"
    printf 'only-copy-photo\n' > "$grp_lib_drag/Photo.heic"
    printf 'only-copy-note\n' > "$grp_direct_drag/Note.txt"
    printf 'grp-cache\n' > "$grp_ordinary"
    printf '%s\n' "$test_home/.cache/keep-custom/*" > "$test_home/.config/mole/whitelist"
    mole_test_fake_command lsof 'exit 1'

    run env HOME="$test_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"

top_drag="$HOME/Library/Caches/com.apple.SwiftUI.Drag-550E8400-E29B-41D4-A716-446655440000"
top_ordinary="$HOME/Library/Caches/com.example.ordinary"
box_root="$HOME/Library/Containers/com.example.sandbox"
box_drag="$box_root/Data/Library/Caches/com.apple.SwiftUI.Drag-660E8400-E29B-41D4-A716-446655440000"
box_ordinary="$box_root/Data/Library/Caches/com.example.sandbox"
grp_root="$HOME/Library/Group Containers/group.com.example.shared"
grp_lib_drag="$grp_root/Library/Caches/com.apple.SwiftUI.Drag-770E8400-E29B-41D4-A716-446655440000"
grp_direct_drag="$grp_root/Caches/com.apple.SwiftUI.Drag-880E8400-E29B-41D4-A716-446655440000"

load_mole_whitelist
is_path_whitelisted "$top_drag" || { echo "top_drag not whitelisted"; exit 1; }
is_path_whitelisted "$top_drag/Movie.mov" || { echo "top_drag child not whitelisted"; exit 1; }
! is_path_whitelisted "$top_ordinary" || { echo "ordinary cache falsely whitelisted"; exit 1; }
! is_path_whitelisted "$box_root" || { echo "container root falsely whitelisted"; exit 1; }

for protected_target in "$top_drag" "$top_drag/Movie.mov" \
    "$box_drag" "$box_drag/Report.pdf" \
    "$grp_lib_drag" "$grp_lib_drag/Photo.heic" \
    "$grp_direct_drag" "$grp_direct_drag/Note.txt"; do
    should_protect_path "$protected_target" || { echo "unprotected: $protected_target"; exit 1; }
done
! should_protect_path "$top_ordinary" || { echo "top_ordinary falsely protected"; exit 1; }
! should_protect_path "$box_ordinary" || { echo "box_ordinary falsely protected"; exit 1; }
! MOLE_UNINSTALL_MODE=1 should_protect_path "$box_root" || { echo "container root blocked in uninstall mode"; exit 1; }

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
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }

clean_user_essentials < /dev/null

total_size=0
total_size_partial=false
cleaned_count=0
found_any=false
precise_size_used=0
precise_size_limit=50
_MOLE_CLEAN_SECTION_DEADLINE=$((SECONDS + 30))
scan_file=$(create_temp_file)
process_container_cache "$box_root" "$scan_file" < /dev/null
rm -f -- "$scan_file" # SAFE: test-owned temp file
clean_group_container_caches < /dev/null
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$top_drag/Movie.mov" ] || { echo "top-level drag copy deleted"; return 1; }
    [ -f "$box_drag/Report.pdf" ] || { echo "container drag copy deleted"; return 1; }
    [ -f "$grp_lib_drag/Photo.heic" ] || { echo "group Library/Caches drag copy deleted"; return 1; }
    [ -f "$grp_direct_drag/Note.txt" ] || { echo "group Caches drag copy deleted"; return 1; }
    [ ! -e "$top_ordinary" ] || { echo "ordinary top-level cache not cleaned"; return 1; }
    [ ! -e "$box_ordinary" ] || { echo "ordinary container cache not cleaned"; return 1; }
    [ ! -e "$grp_ordinary" ] || { echo "ordinary group container cache not cleaned"; return 1; }
    rm -rf "$test_home" # SAFE: test-owned directory under fixture HOME
}
