#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home ai-cli-caches
}

teardown_file() {
    mole_test_teardown_home
}

setup() {
    [[ "$HOME" == "${BATS_TEST_DIRNAME}/tmp-"* ]] || {
        echo "FATAL: HOME is not a test temp dir: $HOME"
        exit 1
    }
    rm -rf "$HOME/.codex" "$HOME/.gemini" "$HOME/.claude" \
        "$HOME/Library/Application Support/Claude" "$HOME/Library/Caches/Codex"
}

assert_run_success() {
    [ "$status" -eq 0 ] || {
        echo "expected status 0, got $status"
        echo "$output"
        return 1
    }
}

assert_output_contains() {
    local expected="$1"
    [[ "$output" == *"$expected"* ]] || {
        echo "expected output to contain: $expected"
        echo "$output"
        return 1
    }
}

assert_output_not_contains() {
    local unexpected="$1"
    [[ "$output" != *"$unexpected"* ]] || {
        echo "expected output not to contain: $unexpected"
        echo "$output"
        return 1
    }
}

@test "clean_codex_cli skips codex state by default" {
    mkdir -p "$HOME/.codex/cache" "$HOME/.codex/.tmp" "$HOME/.codex/log" "$HOME/.codex/sessions"
    mkdir -p "$HOME/.codex/cache/codex_app_directory"
    touch "$HOME/.codex/cache/c.bin" "$HOME/.codex/cache/session_index.jsonl"
    touch "$HOME/.codex/cache/codex_app_directory/index.json" "$HOME/.codex/.tmp/t.bin" "$HOME/.codex/log/codex-tui.log"
    touch "$HOME/.codex/sessions/s.jsonl" "$HOME/.codex/auth.json" "$HOME/.codex/history.jsonl"
    touch "$HOME/.codex/state_5.sqlite" "$HOME/.codex/logs_2.sqlite" "$HOME/.codex/session_index.jsonl"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
pgrep() { return 1; }
clean_codex_cli
EOF

    assert_run_success
    assert_output_not_contains "Codex CLI state"
    assert_output_not_contains "SAFE_CLEAN:"
    [ -f "$HOME/.codex/cache/session_index.jsonl" ]
    [ -f "$HOME/.codex/cache/codex_app_directory/index.json" ]
    [ -f "$HOME/.codex/.tmp/t.bin" ]
    [ -f "$HOME/.codex/log/codex-tui.log" ]
    [ -f "$HOME/.codex/sessions/s.jsonl" ]
    [ -f "$HOME/.codex/state_5.sqlite" ]
    [ -f "$HOME/.codex/logs_2.sqlite" ]
}

@test "clean_codex_cli is a no-op when ~/.codex is absent" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
pgrep() { return 1; }
clean_codex_cli
EOF

    assert_run_success
    assert_output_not_contains "SAFE_CLEAN:"
}

@test "clean_codex_cli reports running Codex without cleaning state" {
    mkdir -p "$HOME/.codex/cache" "$HOME/.codex/.tmp" "$HOME/.codex/log"
    touch "$HOME/.codex/cache/c.bin"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
note_activity() { :; }
pgrep() { return 0; }
clean_codex_cli
EOF

    assert_run_success
    assert_output_not_contains "Codex CLI state"
    assert_output_not_contains "SAFE_CLEAN:"
}

@test "clean_codex_desktop_caches removes only measured fixed cache leaves through the real sink" {
    run env HOME="$HOME/codex-cache-positive" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
cache_root="$HOME/Library/Caches/Codex"
support_root="$HOME/Library/Application Support/Codex"
mkdir -p \
    "$cache_root/Default/Cache" \
    "$cache_root/Default/Code Cache" \
    "$cache_root/Default/Partitions/codex-browser-app/Cache" \
    "$cache_root/Default/Partitions/codex-browser-app/Code Cache" \
    "$cache_root/codex-browser-app/Cache" \
    "$cache_root/codex-browser-app/Code Cache" \
    "$cache_root/Default/Local Storage" \
    "$support_root/Default/Cache"
touch \
    "$cache_root/Default/Cache/default-cache.bin" \
    "$cache_root/Default/Code Cache/default-code.bin" \
    "$cache_root/Default/Partitions/codex-browser-app/Cache/partition-cache.bin" \
    "$cache_root/Default/Partitions/codex-browser-app/Code Cache/partition-code.bin" \
    "$cache_root/codex-browser-app/Cache/browser-cache.bin" \
    "$cache_root/codex-browser-app/Code Cache/browser-code.bin" \
    "$cache_root/Default/Local Storage/state.bin" \
    "$support_root/Default/Cache/durable-state.bin"

source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
DRY_RUN=false
MOLE_DRY_RUN=0
clean_codex_desktop_caches

for removed in \
    "$cache_root/Default/Cache/default-cache.bin" \
    "$cache_root/Default/Code Cache/default-code.bin" \
    "$cache_root/Default/Partitions/codex-browser-app/Cache/partition-cache.bin" \
    "$cache_root/Default/Partitions/codex-browser-app/Code Cache/partition-code.bin" \
    "$cache_root/codex-browser-app/Cache/browser-cache.bin" \
    "$cache_root/codex-browser-app/Code Cache/browser-code.bin"; do
    [[ ! -e "$removed" ]] || { echo "STILL_PRESENT:$removed"; exit 1; }
done
[[ -f "$cache_root/Default/Local Storage/state.bin" ]] || exit 1
[[ -f "$support_root/Default/Cache/durable-state.bin" ]] || exit 1
echo "EXACT_LEAVES_CLEANED"
EOF

    assert_run_success
    assert_output_contains "EXACT_LEAVES_CLEANED"
    assert_output_not_contains "STILL_PRESENT:"
}

@test "clean_codex_desktop_caches previews one row across every profile and partition" {
    run env HOME="$HOME/codex-cache-rows" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
cache_root="$HOME/Library/Caches/Codex"
for profile in \
    "Default" \
    "codex-browser-app" \
    "Default/Partitions/codex-browser-app" \
    "Default/Partitions/codex-mcp-app-sandbox%3Ashared" \
    "Default/Partitions/codex-mcp-app-sandbox%3Aconnection-1"; do
    mkdir -p "$cache_root/$profile/Cache" "$cache_root/$profile/Code Cache"
    echo data > "$cache_root/$profile/Cache/entry.bin"
    echo data > "$cache_root/$profile/Code Cache/entry.bin"
done

source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
DRY_RUN=true
MOLE_DRY_RUN=1
rows=$(clean_codex_desktop_caches 2>&1)
printf 'ROWS=%s;\n' "$(printf '%s\n' "$rows" | grep -c 'Codex Desktop' || true)"
printf 'ITEMS=%s;\n' "$(printf '%s\n' "$rows" | grep -c '10 items' || true)"
remaining=$(find "$cache_root" -name entry.bin | wc -l | tr -d ' ')
printf 'REMAINING=%s\n' "$remaining"
EOF

    assert_run_success
    assert_output_contains "ROWS=1;"
    assert_output_contains "ITEMS=1;"
    assert_output_contains "REMAINING=10"
}

@test "clean_codex_desktop_caches cleans dynamic MCP sandbox partitions and preserves durable state" {
    run env HOME="$HOME/codex-cache-mcp" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
cache_root="$HOME/Library/Caches/Codex"
mcp_shared="$cache_root/Default/Partitions/codex-mcp-app-sandbox%3Ashared"
mcp_conn="$cache_root/Default/Partitions/codex-mcp-app-sandbox%3Aconnection-abc123"

mkdir -p \
    "$mcp_shared/Cache" \
    "$mcp_shared/Code Cache" \
    "$mcp_shared/Cookies" \
    "$mcp_shared/Local Storage" \
    "$mcp_shared/IndexedDB" \
    "$mcp_conn/Cache" \
    "$mcp_conn/Code Cache" \
    "$mcp_conn/Local Storage"

touch \
    "$mcp_shared/Cache/data.bin" \
    "$mcp_shared/Code Cache/code.bin" \
    "$mcp_shared/Cookies/cookie.bin" \
    "$mcp_shared/Local Storage/state.bin" \
    "$mcp_shared/IndexedDB/db.bin" \
    "$mcp_conn/Cache/conn-data.bin" \
    "$mcp_conn/Code Cache/conn-code.bin" \
    "$mcp_conn/Local Storage/state.bin"

source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
DRY_RUN=false
MOLE_DRY_RUN=0
clean_codex_desktop_caches

for removed in \
    "$mcp_shared/Cache/data.bin" \
    "$mcp_shared/Code Cache/code.bin" \
    "$mcp_conn/Cache/conn-data.bin" \
    "$mcp_conn/Code Cache/conn-code.bin"; do
    [[ ! -e "$removed" ]] || { echo "STILL_PRESENT:$removed"; exit 1; }
done

[[ -f "$mcp_shared/Cookies/cookie.bin" ]] || exit 1
[[ -f "$mcp_shared/Local Storage/state.bin" ]] || exit 1
[[ -f "$mcp_shared/IndexedDB/db.bin" ]] || exit 1
[[ -f "$mcp_conn/Local Storage/state.bin" ]] || exit 1
echo "MCP_PARTITIONS_CLEANED"
EOF

    assert_run_success
    assert_output_contains "MCP_PARTITIONS_CLEANED"
    assert_output_not_contains "STILL_PRESENT:"
}

@test "Codex dynamic MCP partition cache targets are not blocked by data protection policy" {
    run env HOME="$HOME/codex-mcp-protection" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
cache_root="$HOME/Library/Caches/Codex"
mcp_shared="$cache_root/Default/Partitions/codex-mcp-app-sandbox%3Ashared"
mkdir -p "$mcp_shared/Cache" "$mcp_shared/Code Cache"
touch "$mcp_shared/Cache/data.bin" "$mcp_shared/Code Cache/code.bin"

source "$PROJECT_ROOT/lib/core/common.sh"
for target in "$mcp_shared/Cache/data.bin" "$mcp_shared/Code Cache/code.bin"; do
    if should_protect_path "$target"; then
        echo "BLOCKED_PROTECTION:$target"
        exit 1
    fi
    validate_path_for_deletion "$target"
done
# A cache entry whose name matches a protected app name stays cleanable in any
# single partition, while a Cache folder nested deeper keeps its protection.
for target in \
    "$cache_root/Default/Partitions/codex-browser-app/Cache/Codex" \
    "$mcp_shared/Cache/Codex"; do
    if should_protect_path "$target"; then
        echo "BLOCKED_PROTECTION:$target"
        exit 1
    fi
done
if ! should_protect_path "$mcp_shared/Local Storage/Cache/Codex"; then
    echo "NESTED_CACHE_UNPROTECTED"
    exit 1
fi
echo "MCP_TARGETS_VALIDATED"
EOF

    assert_run_success
    assert_output_contains "MCP_TARGETS_VALIDATED"
}

@test "clean_codex_desktop_caches preserves pipe characters in physical target paths" {
    local case_home="$HOME/codex-cache|pipe-home"
    local target="$case_home/Library/Caches/Codex/Default/Cache/owned.bin"
    local truncated_prefix="${case_home%%|*}"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
target="$HOME/Library/Caches/Codex/Default/Cache/owned.bin"
mkdir -p "$(dirname "$target")"
touch "$target"
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 1; }
note_activity() { :; }
safe_clean_guarded() {
    local guard="$1"
    shift
    "$guard" || return 75
    local index
    for ((index = 1; index < $#; index++)); do
        printf 'TARGET:%s\n' "${!index}"
    done
}
clean_codex_desktop_caches
EOF

    assert_run_success
    assert_output_contains "TARGET:$target"
    assert_output_not_contains "TARGET:$truncated_prefix/"
}

@test "clean_t3code_desktop_caches removes only preview partition caches through the real sink" {
    run env HOME="$HOME/t3-cache-positive" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
support="$HOME/Library/Application Support"
current="$support/t3code-v2"
legacy="$support/T3 Code (Alpha)"
preview="Partitions/t3code-preview-c4aaf7f347eab6967b4a"
mkdir -p \
    "$current/$preview/Cache/Cache_Data" \
    "$current/$preview/Code Cache/js" \
    "$legacy/$preview/Cache/Cache_Data" \
    "$legacy/$preview/Code Cache/js" \
    "$current/$preview/Local Storage" \
    "$current/$preview/IndexedDB" \
    "$current/$preview/Service Worker/CacheStorage" \
    "$current/Partitions/other-partition/Cache" \
    "$current/Cache/Cache_Data" \
    "$current/IndexedDB" \
    "$support/t3code-dev/$preview/Cache" \
    "$HOME/.t3/userdata" \
    "$HOME/.t3/caches"
for cache_file in \
    "$current/$preview/Cache/Cache_Data/current-cache.bin" \
    "$current/$preview/Code Cache/js/current-code.bin" \
    "$legacy/$preview/Cache/Cache_Data/legacy-cache.bin" \
    "$legacy/$preview/Code Cache/js/legacy-code.bin"; do
    echo data > "$cache_file"
done
touch \
    "$current/$preview/Cookies" \
    "$current/$preview/Local Storage/state.bin" \
    "$current/$preview/IndexedDB/state.bin" \
    "$current/$preview/Service Worker/CacheStorage/state.bin" \
    "$current/Partitions/other-partition/Cache/kept.bin" \
    "$current/Cache/Cache_Data/app-shell.bin" \
    "$current/IndexedDB/state.bin" \
    "$support/t3code-dev/$preview/Cache/kept.bin" \
    "$HOME/.t3/userdata/statev2.sqlite" \
    "$HOME/.t3/caches/codex.json"

source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
DRY_RUN=false
MOLE_DRY_RUN=0
clean_t3code_desktop_caches

for removed in \
    "$current/$preview/Cache/Cache_Data/current-cache.bin" \
    "$current/$preview/Code Cache/js/current-code.bin" \
    "$legacy/$preview/Cache/Cache_Data/legacy-cache.bin" \
    "$legacy/$preview/Code Cache/js/legacy-code.bin"; do
    [[ ! -e "$removed" ]] || { echo "STILL_PRESENT:$removed"; exit 1; }
done
for kept in \
    "$current/$preview/Cookies" \
    "$current/$preview/Local Storage/state.bin" \
    "$current/$preview/IndexedDB/state.bin" \
    "$current/$preview/Service Worker/CacheStorage/state.bin" \
    "$current/Partitions/other-partition/Cache/kept.bin" \
    "$current/Cache/Cache_Data/app-shell.bin" \
    "$current/IndexedDB/state.bin" \
    "$support/t3code-dev/$preview/Cache/kept.bin" \
    "$HOME/.t3/userdata/statev2.sqlite" \
    "$HOME/.t3/caches/codex.json"; do
    [[ -f "$kept" ]] || { echo "LOST:$kept"; exit 1; }
done
echo "EXACT_LEAVES_CLEANED"
EOF

    assert_run_success
    assert_output_contains "EXACT_LEAVES_CLEANED"
    assert_output_contains "T3 Code caches"
    assert_output_not_contains "STILL_PRESENT:"
    assert_output_not_contains "LOST:"
}

@test "clean_t3code_desktop_caches dry run removes nothing" {
    run env HOME="$HOME/t3-cache-dry-run" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
cache_file="$HOME/Library/Application Support/t3code-v2/Partitions/t3code-preview-a/Cache/Cache_Data/owned.bin"
mkdir -p "$(dirname "$cache_file")"
echo data > "$cache_file"
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
DRY_RUN=true
MOLE_DRY_RUN=1
clean_t3code_desktop_caches
[[ -f "$cache_file" ]] || exit 1
EOF

    assert_run_success
    assert_output_contains "T3 Code caches"
}

@test "clean_t3code_desktop_caches refuses a link at any component of the cache path" {
    local link_at
    for link_at in profile Partitions partition Cache; do
        run env HOME="$HOME/t3-cache-link-$link_at" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
            LINK_AT="$link_at" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
profile="$HOME/Library/Application Support/t3code-v2"
real="$HOME/elsewhere"
case "$LINK_AT" in
    profile)
        mkdir -p "$real/Partitions/t3code-preview-a/Cache" "$(dirname "$profile")"
        ln -s "$real" "$profile"
        user_file="$real/Partitions/t3code-preview-a/Cache/user-file.bin"
        ;;
    Partitions)
        mkdir -p "$real/t3code-preview-a/Cache" "$profile"
        ln -s "$real" "$profile/Partitions"
        user_file="$real/t3code-preview-a/Cache/user-file.bin"
        ;;
    partition)
        mkdir -p "$real/Cache" "$profile/Partitions"
        ln -s "$real" "$profile/Partitions/t3code-preview-a"
        user_file="$real/Cache/user-file.bin"
        ;;
    Cache)
        mkdir -p "$real" "$profile/Partitions/t3code-preview-a"
        ln -s "$real" "$profile/Partitions/t3code-preview-a/Cache"
        user_file="$real/user-file.bin"
        ;;
esac
touch "$user_file"
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
DRY_RUN=false
MOLE_DRY_RUN=0
clean_t3code_desktop_caches
[[ -f "$user_file" ]] || { echo "LOST:$LINK_AT"; exit 1; }
EOF

        assert_run_success
        assert_output_not_contains "LOST:"
        assert_output_not_contains "T3 Code caches"
    done
}

@test "clean_t3code_desktop_caches keeps caches while any T3 Code channel runs" {
    local channel
    for channel in "T3 Code" "T3 Code (Alpha)" "T3 Code (Beta)"; do
        run env HOME="$HOME/t3-cache-running" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 \
            T3_PROCESS="/Applications/$channel.app/Contents/MacOS/$channel" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
cache_file="$HOME/Library/Application Support/t3code-v2/Partitions/t3code-preview-a/Cache/Cache_Data/owned.bin"
mkdir -p "$(dirname "$cache_file")"
echo data > "$cache_file"
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { [[ "$1" == "-f" ]] && printf '%s\n' "$T3_PROCESS" | grep -Eq "$2"; }
DRY_RUN=false
MOLE_DRY_RUN=0
clean_t3code_desktop_caches
[[ -f "$cache_file" ]] || exit 1
EOF

        assert_run_success
        assert_output_not_contains "T3 Code caches"
    done
}

@test "clean_t3code_desktop_caches stops when T3 Code starts after the initial probe" {
    run env HOME="$HOME/t3-cache-start-race" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
cache_file="$HOME/Library/Application Support/t3code-v2/Partitions/t3code-preview-a/Cache/Cache_Data/owned.bin"
mkdir -p "$(dirname "$cache_file")"
echo data > "$cache_file"
source "$PROJECT_ROOT/bin/clean.sh"

probe_count=0
pgrep() {
    probe_count=$((probe_count + 1))
    [[ $probe_count -ge 2 ]]
}
DRY_RUN=false
MOLE_DRY_RUN=0

clean_t3code_desktop_caches || true
[[ $probe_count -ge 2 ]] || exit 1
[[ -f "$cache_file" ]] || exit 1
printf 'T3_START_RACE_CLOSED\n'
EOF

    assert_run_success
    assert_output_contains "T3_START_RACE_CLOSED"
}

@test "clean_t3code_desktop_caches skips when its process probe fails" {
    run env HOME="$HOME/t3-cache-probe-error" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
cache_file="$HOME/Library/Application Support/t3code-v2/Partitions/t3code-preview-a/Cache/Cache_Data/owned.bin"
mkdir -p "$(dirname "$cache_file")"
echo data > "$cache_file"
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 2; }
clean_t3code_desktop_caches
[[ -f "$cache_file" ]] || exit 1
EOF

    assert_run_success
    assert_output_contains "T3 Code caches · skipped (process state unknown)"
}

@test "clean_codex_desktop_caches stops when Codex starts after the initial probe" {
    run env HOME="$HOME/codex-cache-start-race" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
target="$HOME/Library/Caches/Codex/Default/Cache/owned.bin"
mkdir -p "$(dirname "$target")"
touch "$target"
source "$PROJECT_ROOT/bin/clean.sh"

probe_count=0
pgrep() {
    probe_count=$((probe_count + 1))
    # The first check asks twice: by name and by path.
    if [[ $probe_count -ge 3 ]]; then
        return 0
    fi
    return 1
}

clean_codex_desktop_caches || true
[[ -f "$target" ]] || exit 1
printf 'CODEX_START_RACE_CLOSED\n'
EOF

    assert_run_success
    assert_output_contains "CODEX_START_RACE_CLOSED"
    assert_output_not_contains "Codex Desktop caches · stopped"
}

@test "clean_codex_desktop_caches skips while ChatGPT owns the Codex app cache" {
    run env HOME="$HOME/codex-cache-running" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
target="$HOME/Library/Caches/Codex/Default/Cache/owned.bin"
mkdir -p "$(dirname "$target")"
touch "$target"
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { [[ "$1" == "-x" && "|$2|" == *"|ChatGPT|"* ]]; }
clean_codex_desktop_caches
[[ -f "$target" ]] || exit 1
EOF

    assert_run_success
    assert_output_not_contains "Codex Desktop caches · skipped"
}

@test "clean_codex_desktop_caches skips when its process probe fails" {
    run env HOME="$HOME/codex-cache-probe-error" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
target="$HOME/Library/Caches/Codex/Default/Cache/owned.bin"
mkdir -p "$(dirname "$target")"
touch "$target"
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 2; }
clean_codex_desktop_caches
[[ -f "$target" ]] || exit 1
EOF

    assert_run_success
    assert_output_contains "Codex Desktop caches · skipped (process state unknown)"
}

@test "clean_codex_desktop_caches skips when pgrep is unavailable" {
    run env HOME="$HOME/codex-cache-probe-missing" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
target="$HOME/Library/Caches/Codex/Default/Cache/owned.bin"
mkdir -p "$(dirname "$target")"
touch "$target"
source "$PROJECT_ROOT/bin/clean.sh"
PATH=/nonexistent
clean_codex_desktop_caches
[[ -f "$target" ]] || exit 1
EOF

    assert_run_success
    assert_output_contains "Codex Desktop caches · skipped (process state unknown)"
}

@test "clean_codex_desktop_caches rejects symlinked Library and Caches ancestors" {
    run env HOME="$HOME/codex-cache-ancestor-links" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
for component in Library Caches; do
    case_home="$HOME/$component-case"
    outside="$case_home/outside"
    if [[ "$component" == "Library" ]]; then
        target="$outside/Caches/Codex/Default/Cache/external.bin"
        mkdir -p "$(dirname "$target")" "$case_home"
        ln -s "$outside" "$case_home/Library"
    else
        target="$outside/Codex/Default/Cache/external.bin"
        mkdir -p "$(dirname "$target")" "$case_home/Library"
        ln -s "$outside" "$case_home/Library/Caches"
    fi
    touch "$target"
    CASE_HOME="$case_home" TARGET="$target" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'INNER'
set -euo pipefail
HOME="$CASE_HOME"
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
clean_codex_desktop_caches
[[ -f "$TARGET" ]] || exit 1
INNER
done
EOF

    assert_run_success
}

@test "clean_codex_desktop_caches rejects a symlinked Codex root" {
    run env HOME="$HOME/codex-cache-root-link" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
outside="$HOME/outside-codex"
target="$outside/Default/Cache/external.bin"
mkdir -p "$(dirname "$target")" "$HOME/Library/Caches"
touch "$target"
ln -s "$outside" "$HOME/Library/Caches/Codex"
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
clean_codex_desktop_caches
[[ -f "$target" ]] || exit 1
EOF

    assert_run_success
}

@test "clean_codex_desktop_caches rejects a symlinked fixed profile" {
    run env HOME="$HOME/codex-cache-profile-link" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
cache_root="$HOME/Library/Caches/Codex"
outside="$HOME/outside-profile"
target="$outside/Cache/external.bin"
mkdir -p "$(dirname "$target")" "$cache_root"
touch "$target"
ln -s "$outside" "$cache_root/codex-browser-app"
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
clean_codex_desktop_caches
[[ -f "$target" ]] || exit 1
EOF

    assert_run_success
}

@test "clean_codex_desktop_caches rejects a symlinked cache leaf" {
    run env HOME="$HOME/codex-cache-leaf-link" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
profile="$HOME/Library/Caches/Codex/Default"
outside="$HOME/outside-leaf"
target="$outside/external.bin"
mkdir -p "$profile" "$outside"
touch "$target"
ln -s "$outside" "$profile/Cache"
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
clean_codex_desktop_caches
[[ -f "$target" ]] || exit 1
EOF

    assert_run_success
}

@test "clean_antigravity_caches cleans antigravity browser caches" {
    ag="$HOME/.gemini/antigravity-browser-profile"
    mkdir -p "$ag/Default/Cache" "$ag/Default/Code Cache" "$ag/Default/GPUCache"
    mkdir -p "$ag/Default/DawnGraphiteCache" "$ag/Default/DawnWebGPUCache"
    mkdir -p "$ag/GraphiteDawnCache" "$ag/component_crx_cache" "$ag/extensions_crx_cache"
    mkdir -p "$ag/Default/Extensions" "$ag/Default/Storage"
    touch "$ag/Default/Cache/a.bin" "$ag/Default/Code Cache/b.bin" "$ag/Default/GPUCache/c.bin"
    touch "$ag/Default/DawnGraphiteCache/d.bin" "$ag/Default/DawnWebGPUCache/e.bin"
    touch "$ag/GraphiteDawnCache/f.bin" "$ag/component_crx_cache/g.bin" "$ag/extensions_crx_cache/h.bin"
    touch "$ag/Default/Extensions/x.js" "$ag/Default/Storage/y.bin"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() {
    printf '%s\n' "$*" >> "$HOME/process-trace"
    return 1
}
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
clean_service_worker_cache() { echo "SWC:$1"; }
note_activity() { :; }
clean_antigravity_caches
grep -qE -- '^-x (.*[|])?Antigravity([|].*)?$' "$HOME/process-trace" || exit 1
grep -qE -- '^-x (.*[|])?gemini([|].*)?$' "$HOME/process-trace" || exit 1
EOF

    assert_run_success || return 1
    assert_output_contains "SAFE_CLEAN:Antigravity browser cache|"
    assert_output_contains "SAFE_CLEAN:Antigravity code cache|"
    assert_output_contains "SAFE_CLEAN:Antigravity GPU cache|"
    assert_output_contains "SAFE_CLEAN:Antigravity Dawn cache|"
    assert_output_contains "SAFE_CLEAN:Antigravity WebGPU cache|"
    assert_output_contains "SAFE_CLEAN:Antigravity Graphite cache|"
    assert_output_contains "SAFE_CLEAN:Antigravity component cache|"
    assert_output_contains "SAFE_CLEAN:Antigravity extension cache|"
    assert_output_contains "SWC:Antigravity"
    assert_output_not_contains "Default/Extensions"
    assert_output_not_contains "Default/Storage"
}

@test "clean_antigravity_caches is a no-op when the profile is absent" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
clean_service_worker_cache() { echo "SWC:$1"; }
note_activity() { :; }
clean_antigravity_caches
EOF

    assert_run_success
    assert_output_not_contains "SAFE_CLEAN:Antigravity"
    assert_output_not_contains "SWC:"
}

@test "clean_antigravity_caches ignores an empty active profile" {
    ag="$HOME/.gemini/antigravity-browser-profile"
    rm -rf "$ag"
    mkdir -p "$ag/Default/Cache" "$ag/Default/Service Worker/CacheStorage"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$2"; }
clean_service_worker_cache() { echo "UNEXPECTED_SWC"; }
clean_antigravity_caches
EOF

    assert_run_success
    assert_output_not_contains "UNEXPECTED_DEFER"
    assert_output_not_contains "UNEXPECTED_CLEAN"
    assert_output_not_contains "UNEXPECTED_SWC"
    assert_output_not_contains "process state unknown"
}

@test "clean_antigravity_caches recognizes root-level cache candidates" {
    ag="$HOME/.gemini/antigravity-browser-profile"
    rm -rf "$ag"
    mkdir -p "$ag/component_crx_cache"
    touch "$ag/component_crx_cache/candidate"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() { return 1; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
clean_service_worker_cache() { :; }
clean_antigravity_caches
EOF

    assert_run_success
    assert_output_contains "SAFE_CLEAN:Antigravity component cache|$ag/component_crx_cache/candidate"
}

@test "clean_antigravity_caches never touches gemini tmp chat checkpoints" {
    mkdir -p "$HOME/.gemini/tmp"
    touch "$HOME/.gemini/tmp/work.bin"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
clean_service_worker_cache() { echo "SWC:$1"; }
note_activity() { :; }
clean_antigravity_caches
EOF

    assert_run_success
    assert_output_not_contains "SAFE_CLEAN:"
    assert_output_not_contains "SWC:"
    [[ -f "$HOME/.gemini/tmp/work.bin" ]]
}

@test "clean_antigravity_caches skips browser profile and gemini tmp while running" {
    ag="$HOME/.gemini/antigravity-browser-profile"
    mkdir -p "$ag/Default/Cache" "$HOME/.gemini/tmp"
    touch "$ag/Default/Cache/a.bin" "$HOME/.gemini/tmp/work.bin"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
clean_service_worker_cache() { echo "SWC:$1"; }
note_activity() { echo "NOTE_ACTIVITY"; }
pgrep() {
    [[ "$1" == "-x" && "|$2|" == *"|gemini|"* ]]
}
clean_antigravity_caches
EOF

    assert_run_success
    assert_output_not_contains "Antigravity/Gemini caches · skipped"
    assert_output_not_contains "NOTE_ACTIVITY"
    assert_output_not_contains "SAFE_CLEAN:"
    assert_output_not_contains "SWC:"
}

@test "clean_dev_misc invokes Codex and Antigravity cleanup helpers" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { :; }
safe_find_delete() { :; }
clean_service_worker_cache() { :; }
clean_codex_runtimes() { :; }
clean_codex_desktop_staging() { echo "CODEX_STAGING_CALLED"; }
clean_codex_desktop_caches() { echo "CODEX_CACHE_CALLED"; }
note_activity() { :; }
clean_codex_cli() { echo "CODEX_CLI_CALLED"; }
clean_antigravity_caches() { echo "ANTIGRAVITY_CALLED"; }
clean_dev_misc
EOF

    assert_run_success
    assert_output_contains "CODEX_CLI_CALLED"
    assert_output_contains "CODEX_CACHE_CALLED"
    assert_output_contains "CODEX_STAGING_CALLED"
    assert_output_contains "ANTIGRAVITY_CALLED"
}

@test "clean_dev_misc leaves the Figma cache to the guarded design tools row" {
    mkdir -p "$HOME/Library/Caches/com.figma.Desktop"
    touch "$HOME/Library/Caches/com.figma.Desktop/cache.bin"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
safe_clean() { printf 'CLEAN:%s\n' "$@"; }
safe_find_delete() { :; }
clean_service_worker_cache() { :; }
clean_codex_runtimes() { :; }
clean_codex_desktop_staging() { :; }
clean_codex_desktop_caches() { :; }
note_activity() { :; }
clean_codex_cli() { :; }
clean_antigravity_caches() { :; }
clean_dev_misc
echo "DEV_MISC_DONE"
EOF

    assert_run_success
    assert_output_contains "DEV_MISC_DONE"
    # Developer tools run before GUI apps, so an unguarded copy here would
    # clear the cache while Figma runs, ahead of the process check.
    assert_output_not_contains "com.figma.Desktop"
}

@test "clean_dev_ai_agents reaps stale Claude Desktop bundled versions when active version is known" {
    local claude_support="$HOME/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.142" "$claude_support/claude-code/2.1.150"
    mkdir -p "$claude_support/claude-code-vm/2.1.140" "$claude_support/claude-code-vm/2.1.142" "$claude_support/claude-code-vm/2.1.150"
    echo "2.1.150" > "$claude_support/claude-code-vm/.sdk-version"
    touch -t 202604010000 "$claude_support/claude-code/2.1.140" "$claude_support/claude-code-vm/2.1.140"
    touch -t 202604150000 "$claude_support/claude-code/2.1.142" "$claude_support/claude-code-vm/2.1.142"
    touch -t 202604250000 "$claude_support/claude-code/2.1.150" "$claude_support/claude-code-vm/2.1.150"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
clean_dev_ai_agents
EOF

    assert_run_success
    assert_output_contains "SAFE_CLEAN:Claude Desktop bundled Claude Code old version|$claude_support/claude-code/2.1.140"
    assert_output_contains "SAFE_CLEAN:Claude Desktop bundled Claude Code VM old version|$claude_support/claude-code-vm/2.1.140"
    assert_output_not_contains "$claude_support/claude-code/2.1.142"
    assert_output_not_contains "$claude_support/claude-code-vm/2.1.142"
    assert_output_not_contains "$claude_support/claude-code/2.1.150"
    assert_output_not_contains "$claude_support/claude-code-vm/2.1.150"
}

@test "clean_dev_ai_agents keeps active Claude Desktop bundled version even when it is older" {
    local claude_support="$HOME/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.142" "$claude_support/claude-code/2.1.150"
    mkdir -p "$claude_support/claude-code-vm/2.1.140" "$claude_support/claude-code-vm/2.1.142" "$claude_support/claude-code-vm/2.1.150"
    echo "2.1.140" > "$claude_support/claude-code-vm/.sdk-version"
    touch -t 202604010000 "$claude_support/claude-code/2.1.140" "$claude_support/claude-code-vm/2.1.140"
    touch -t 202604150000 "$claude_support/claude-code/2.1.142" "$claude_support/claude-code-vm/2.1.142"
    touch -t 202604250000 "$claude_support/claude-code/2.1.150" "$claude_support/claude-code-vm/2.1.150"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
clean_dev_ai_agents
EOF

    assert_run_success
    assert_output_contains "SAFE_CLEAN:Claude Desktop bundled Claude Code old version|$claude_support/claude-code/2.1.142"
    assert_output_contains "SAFE_CLEAN:Claude Desktop bundled Claude Code VM old version|$claude_support/claude-code-vm/2.1.142"
    assert_output_not_contains "$claude_support/claude-code/2.1.140"
    assert_output_not_contains "$claude_support/claude-code-vm/2.1.140"
    assert_output_not_contains "$claude_support/claude-code/2.1.150"
    assert_output_not_contains "$claude_support/claude-code-vm/2.1.150"
}

@test "clean_dev_ai_agents leaves single Claude Desktop bundled version alone" {
    local claude_support="$HOME/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.150" "$claude_support/claude-code-vm/2.1.150"
    echo "2.1.150" > "$claude_support/claude-code-vm/.sdk-version"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
clean_dev_ai_agents
EOF

    assert_run_success
    assert_output_not_contains "Claude Desktop bundled Claude Code"
    assert_output_not_contains "SAFE_CLEAN:"
}

@test "clean_dev_ai_agents skips Claude Desktop bundled versions when active version is unknown" {
    local claude_support="$HOME/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.150"
    mkdir -p "$claude_support/claude-code-vm/2.1.140" "$claude_support/claude-code-vm/2.1.150"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
debug_log() { echo "DEBUG:$*"; }
note_activity() { :; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
clean_dev_ai_agents
EOF

    assert_run_success
    # The keep reason is debug-only; the default summary stays silent.
    assert_output_contains "DEBUG:Claude Desktop bundled Claude Code"
    assert_output_contains "kept: active version"
    assert_output_not_contains "skipped ("
    assert_output_not_contains "SAFE_CLEAN:"
}

@test "clean_claude_desktop_bundled_versions validates the active version before deferring" {
    local isolated_home="$HOME/claude-missing-sdk-active"
    local claude_support="$isolated_home/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.150"
    mkdir -p "$claude_support/claude-code-vm/2.1.140" "$claude_support/claude-code-vm/2.1.150"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
debug_log() { echo "DEBUG:$*"; }
note_activity() { :; }
pgrep() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_clean() { echo "UNEXPECTED_CLEAN:$1"; }
clean_claude_desktop_bundled_versions 1
EOF

    assert_run_success
    assert_output_contains "kept: active version unknown"
    assert_output_not_contains "skipped ("
    assert_output_not_contains "UNEXPECTED_DEFER"
    assert_output_not_contains "UNEXPECTED_CLEAN"
}

@test "clean_claude_desktop_bundled_versions does not defer whitelist-only stale versions" {
    local isolated_home="$HOME/claude-whitelist-only-active"
    local claude_support="$isolated_home/Library/Application Support/Claude"
    local old_cli="$claude_support/claude-code/2.1.140"
    local old_vm="$claude_support/claude-code-vm/2.1.140"
    mkdir -p "$old_cli" "$claude_support/claude-code/2.1.142" "$claude_support/claude-code/2.1.150"
    mkdir -p "$old_vm" "$claude_support/claude-code-vm/2.1.142" "$claude_support/claude-code-vm/2.1.150"
    echo "2.1.150" > "$claude_support/claude-code-vm/.sdk-version"
    touch -t 202604010000 "$old_cli" "$old_vm"
    touch -t 202604250000 "$claude_support/claude-code/2.1.150" "$claude_support/claude-code-vm/2.1.150"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
old_cli="$HOME/Library/Application Support/Claude/claude-code/2.1.140"
old_vm="$HOME/Library/Application Support/Claude/claude-code-vm/2.1.140"
should_protect_path() { return 1; }
is_path_whitelisted() { [[ "$1" == "$old_cli" || "$1" == "$old_vm" ]]; }
pgrep() { return 0; }
defer_cleanup_family() { echo "UNEXPECTED_DEFER:$1"; }
safe_remove() { echo "UNEXPECTED_DELETE:$1"; return 0; }
clean_claude_desktop_bundled_versions 1
printf 'SKIPPED:%s\n' "$whitelist_skipped_count"
EOF

    assert_run_success
    assert_output_not_contains "UNEXPECTED_DEFER"
    assert_output_not_contains "UNEXPECTED_DELETE"
    assert_output_contains "SKIPPED:2"
}

@test "versioned agent retention preserves newline-containing pathnames" {
    local isolated_home="$HOME/agent-newline-path"
    local versions_root="$isolated_home/versions"
    local newline_version=$'2.0\njunk'
    mkdir -p "$versions_root/1.0" "$versions_root/2.0" "$versions_root/3.0" "$versions_root/$newline_version"
    touch -t 202604010000 "$versions_root/1.0"
    touch -t 202604300000 "$versions_root/2.0"
    touch -t 202604200000 "$versions_root/3.0"
    touch -t 202604100000 "$versions_root/$newline_version"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
root="$HOME/versions"
newline_version=$'2.0\njunk'
_plan_versioned_agent_cleanup_targets "$root" 1 "$root/3.0"
[[ ${#_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]} -eq 2 ]] || exit 1
found_old=false
found_newline=false
for target in "${_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]}"; do
    [[ "$target" != "$root/2.0" ]] || { echo "WRONG_PLANNED_KEEP:$target"; exit 1; }
    [[ "$target" == "$root/1.0" ]] && found_old=true
    [[ "$target" == "$root/$newline_version" ]] && found_newline=true
done
[[ "$found_old" == "true" && "$found_newline" == "true" ]]
EOF

    assert_run_success
    assert_output_not_contains "WRONG_PLANNED_KEEP"
}

@test "versioned agent cleanup discards a partial inventory when find fails" {
    local isolated_home="$HOME/agent-partial-inventory"
    local versions_root="$isolated_home/versions"
    local fake_bin="$isolated_home/fake-bin"
    mkdir -p "$versions_root/1.0" "$versions_root/2.0" "$versions_root/3.0" "$fake_bin"
    touch -t 202604010000 "$versions_root/1.0"
    touch -t 202604100000 "$versions_root/2.0"
    touch -t 202604200000 "$versions_root/3.0"
    cat > "$fake_bin/find" <<'EOF'
#!/bin/bash
root="$1"
printf '%s\0' "$root/1.0" "$root/2.0" "$root/3.0"
exit 73
EOF
    chmod +x "$fake_bin/find"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" \
        PATH="$fake_bin:/usr/bin:/bin" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
safe_clean() { echo "UNEXPECTED_DELETE:$1"; }
set +e
clean_versioned_agent_root "$HOME/versions" "Agent old version" 1
rc=$?
set -e
printf 'SCAN_RC:%s\n' "$rc"
[[ $rc -eq 0 ]]
EOF

    assert_run_success
    # The family is kept and reported; the status stays local so later
    # developer cleanup still runs.
    assert_output_contains "SCAN_RC:0"
    assert_output_not_contains "UNEXPECTED_DELETE"
}

@test "an unknown agent inventory keeps that family and lets later agent cleanup run" {
    local isolated_home="$HOME/agent-unknown-continues"
    mkdir -p "$isolated_home/.local/share/claude/versions/1.0" "$isolated_home/.local/share/claude/versions/2.0"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
safe_clean() { echo "UNEXPECTED_DELETE:$1"; }
_plan_versioned_agent_cleanup_targets() { return 1; }
clean_claude_desktop_bundled_versions() { echo "LATER_STEP_RAN"; }
rc=0
clean_dev_ai_agents || rc=$?
echo "AI_AGENTS_RC:$rc"
EOF

    assert_run_success
    assert_output_contains "AI_AGENTS_RC:0"
    assert_output_contains "LATER_STEP_RAN"
    assert_output_not_contains "UNEXPECTED_DELETE"
}

@test "versioned agent delete guard rejects repeated partial active inventories" {
    local isolated_home="$HOME/agent-partial-active-inventory"
    local versions_root="$isolated_home/versions"
    local bin_dir="$isolated_home/bin"
    mkdir -p "$versions_root/1.0" "$versions_root/2.0" "$versions_root/3.0" "$bin_dir"
    touch "$versions_root/1.0/agent" "$versions_root/2.0/agent" "$versions_root/3.0/agent"
    touch -t 202604010000 "$versions_root/1.0"
    touch -t 202604100000 "$versions_root/2.0"
    touch -t 202604200000 "$versions_root/3.0"
    ln -s "$versions_root/3.0/agent" "$bin_dir/agent"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
root="$HOME/versions"
scan_count=0
_materialize_versioned_agent_entries() {
    local versions_root="$1"
    local output_file="$2"
    scan_count=$((scan_count + 1))
    if [[ $scan_count -eq 1 || $scan_count -eq 3 ]]; then
        printf '%s\0' "$versions_root/1.0" "$versions_root/2.0" > "$output_file"
        return 73
    fi
    command find "$versions_root" -mindepth 1 -maxdepth 1 \
        \( -type f -o -type d \) -print0 > "$output_file"
}
_MOLE_VERSIONED_AGENT_GUARD_ROOT="$root"
_MOLE_VERSIONED_AGENT_GUARD_ACTIVE_SYMLINK="$HOME/bin/agent"
_MOLE_VERSIONED_AGENT_GUARD_ACTIVE_REQUIRED=false
_MOLE_VERSIONED_AGENT_GUARD_KEEP=1
set +e
_versioned_agent_delete_guard_allows "$root/1.0"
rc=$?
set -e
printf 'GUARD_RC:%s\n' "$rc"
[[ $rc -eq 73 ]]
EOF

    assert_run_success
    assert_output_contains "GUARD_RC:73"
}

@test "versioned agent inventory has a wall-clock timeout" {
    local isolated_home="$HOME/agent-inventory-timeout"
    local versions_root="$isolated_home/versions"
    local fake_bin="$isolated_home/fake-bin"
    mkdir -p "$versions_root/1.0" "$fake_bin"
    cat > "$fake_bin/find" <<'EOF'
#!/bin/bash
sleep 30
EOF
    chmod +x "$fake_bin/find"

    local started=$SECONDS
    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" \
        PATH="$fake_bin:/usr/bin:/bin" MOLE_TIMEOUT_DISK_VERIFY_SEC=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
set +e
_plan_versioned_agent_cleanup_targets "$HOME/versions" 1
rc=$?
set -e
printf 'INVENTORY_RC:%s\n' "$rc"
[[ $rc -eq 124 ]]
EOF
    local elapsed=$((SECONDS - started))

    assert_run_success
    assert_output_contains "INVENTORY_RC:124"
    [ "$elapsed" -lt 10 ]
}

@test "versioned agent stat probes share the inventory deadline" {
    local isolated_home="$HOME/agent-stat-timeout"
    local versions_root="$isolated_home/versions"
    local fake_bin="$isolated_home/fake-bin"
    mkdir -p "$versions_root/1.0" "$fake_bin"
    cat > "$fake_bin/stat" <<'EOF'
#!/bin/bash
sleep 30
EOF
    chmod +x "$fake_bin/stat"

    local started=$SECONDS
    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" \
        PATH="$fake_bin:/usr/bin:/bin" MOLE_TIMEOUT_DISK_VERIFY_SEC=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
STAT_BSD="$HOME/fake-bin/stat"  # Mole calls stat through STAT_BSD
set +e
_plan_versioned_agent_cleanup_targets "$HOME/versions" 1
rc=$?
set -e
printf 'STAT_RC:%s\n' "$rc"
[[ $rc -eq 124 ]]
EOF
    local elapsed=$((SECONDS - started))

    assert_run_success
    assert_output_contains "STAT_RC:124"
    [ "$elapsed" -lt 10 ]
}

@test "versioned agent cleanup rechecks the active symlink after sizing" {
    local isolated_home="$HOME/agent-active-symlink-race"
    local versions_root="$isolated_home/.local/share/claude/versions"
    local bin_dir="$isolated_home/.local/bin"
    mkdir -p "$versions_root/1.0" "$versions_root/2.0" "$versions_root/3.0" "$bin_dir"
    touch "$versions_root/1.0/claude" "$versions_root/2.0/claude" "$versions_root/3.0/claude"
    touch -t 202604010000 "$versions_root/1.0"
    touch -t 202604100000 "$versions_root/2.0"
    touch -t 202604200000 "$versions_root/3.0"
    ln -s "$versions_root/3.0/claude" "$bin_dir/claude"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
get_cleanup_path_size_kb() {
    rm -f "$HOME/.local/bin/claude"
    ln -s "$HOME/.local/share/claude/versions/1.0/claude" "$HOME/.local/bin/claude"
    echo 1
}
safe_remove() { echo "UNEXPECTED_DELETE:$1"; return 0; }
clean_dev_ai_agents
[[ -d "$HOME/.local/share/claude/versions/1.0" ]] || exit 1
EOF

    assert_run_success
    assert_output_not_contains "UNEXPECTED_DELETE"
    assert_output_contains "Claude Code old version · stopped (retention changed)"
}

@test "versioned agent cleanup rechecks the active symlink after retention planning" {
    local isolated_home="$HOME/agent-active-plan-race"
    local versions_root="$isolated_home/.local/share/claude/versions"
    local bin_dir="$isolated_home/.local/bin"
    mkdir -p "$versions_root/1.0" "$versions_root/2.0" "$versions_root/3.0" "$bin_dir"
    touch "$versions_root/1.0/claude" "$versions_root/2.0/claude" "$versions_root/3.0/claude"
    touch -t 202604010000 "$versions_root/1.0"
    touch -t 202604100000 "$versions_root/2.0"
    touch -t 202604200000 "$versions_root/3.0"
    ln -s "$versions_root/3.0/claude" "$bin_dir/claude"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
get_cleanup_path_size_kb() {
    : > "$HOME/arm-active-plan-race"
    echo 1
}
_versioned_agent_entry_mtime() {
    if [[ -e "$HOME/arm-active-plan-race" && ! -e "$HOME/flipped-active-plan-race" ]]; then
        : > "$HOME/flipped-active-plan-race"
        rm -f "$HOME/.local/bin/claude"
        ln -s "$HOME/.local/share/claude/versions/1.0/claude" "$HOME/.local/bin/claude"
    fi
    /usr/bin/stat -f%m "$1"
}
safe_remove() { echo "UNEXPECTED_DELETE:$1"; return 0; }
clean_dev_ai_agents
[[ -d "$HOME/.local/share/claude/versions/1.0" ]] || exit 1
EOF

    assert_run_success
    assert_output_not_contains "UNEXPECTED_DELETE"
    assert_output_contains "Claude Code old version · stopped (active version changed)"
}

@test "Claude Desktop bundled cleanup rechecks activity after sizing" {
    local isolated_home="$HOME/claude-size-race"
    local claude_support="$isolated_home/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.142" "$claude_support/claude-code/2.1.150"
    mkdir -p "$claude_support/claude-code-vm/2.1.140" "$claude_support/claude-code-vm/2.1.142" "$claude_support/claude-code-vm/2.1.150"
    echo "2.1.150" > "$claude_support/claude-code-vm/.sdk-version"
    touch -t 202604010000 "$claude_support/claude-code/2.1.140" "$claude_support/claude-code-vm/2.1.140"
    touch -t 202604150000 "$claude_support/claude-code/2.1.142" "$claude_support/claude-code-vm/2.1.142"
    touch -t 202604250000 "$claude_support/claude-code/2.1.150" "$claude_support/claude-code-vm/2.1.150"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() {
    [[ -e "$HOME/claude-started" ]] && return 0
    return 1
}
get_cleanup_path_size_kb() {
    : > "$HOME/claude-started"
    echo 1
}
safe_remove() { echo "UNEXPECTED_DELETE:$1"; return 0; }
rm -f "$HOME/claude-started"
clean_claude_desktop_bundled_versions 1
[[ -d "$HOME/Library/Application Support/Claude/claude-code/2.1.140" ]] || exit 1
[[ -d "$HOME/Library/Application Support/Claude/claude-code-vm/2.1.140" ]] || exit 1
printf 'DEFER:%s\n' "$(format_deferred_cleanup_families)"
EOF

    assert_run_success
    assert_output_not_contains "UNEXPECTED_DELETE"
    assert_output_contains "DEFER:Claude Desktop"
}

@test "Claude Desktop bundled cleanup rechecks active-version evidence after sizing" {
    local isolated_home="$HOME/claude-active-evidence-race"
    local claude_support="$isolated_home/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.142" "$claude_support/claude-code/2.1.150"
    mkdir -p "$claude_support/claude-code-vm/2.1.140" "$claude_support/claude-code-vm/2.1.142" "$claude_support/claude-code-vm/2.1.150"
    echo "2.1.150" > "$claude_support/claude-code-vm/.sdk-version"
    touch -t 202604010000 "$claude_support/claude-code/2.1.140" "$claude_support/claude-code-vm/2.1.140"
    touch -t 202604150000 "$claude_support/claude-code/2.1.142" "$claude_support/claude-code-vm/2.1.142"
    touch -t 202604250000 "$claude_support/claude-code/2.1.150" "$claude_support/claude-code-vm/2.1.150"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
get_cleanup_path_size_kb() {
    local active="$HOME/Library/Application Support/Claude/claude-code/2.1.150"
    if [[ -d "$active" ]]; then
        mv "$active" "$HOME/relocated-active-version"
    fi
    echo 1
}
safe_remove() { echo "UNEXPECTED_DELETE:$1"; return 0; }
clean_claude_desktop_bundled_versions 1
[[ -d "$HOME/Library/Application Support/Claude/claude-code/2.1.140" ]] || exit 1
[[ -d "$HOME/Library/Application Support/Claude/claude-code-vm/2.1.140" ]] || exit 1
EOF

    assert_run_success
    assert_output_not_contains "UNEXPECTED_DELETE"
    assert_output_contains "stopped (active version changed)"
}

@test "Claude Desktop bundled cleanup rechecks the SDK after retention planning" {
    local isolated_home="$HOME/claude-sdk-plan-race"
    local claude_support="$isolated_home/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.142" "$claude_support/claude-code/2.1.150"
    mkdir -p "$claude_support/claude-code-vm/2.1.140" "$claude_support/claude-code-vm/2.1.142" "$claude_support/claude-code-vm/2.1.150"
    echo "2.1.150" > "$claude_support/claude-code-vm/.sdk-version"
    touch -t 202604010000 "$claude_support/claude-code/2.1.140" "$claude_support/claude-code-vm/2.1.140"
    touch -t 202604150000 "$claude_support/claude-code/2.1.142" "$claude_support/claude-code-vm/2.1.142"
    touch -t 202604250000 "$claude_support/claude-code/2.1.150" "$claude_support/claude-code-vm/2.1.150"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
get_cleanup_path_size_kb() {
    : > "$HOME/arm-sdk-plan-race"
    echo 1
}
_versioned_agent_entry_mtime() {
    if [[ -e "$HOME/arm-sdk-plan-race" && ! -e "$HOME/flipped-sdk-plan-race" ]]; then
        : > "$HOME/flipped-sdk-plan-race"
        echo "2.1.140" > "$HOME/Library/Application Support/Claude/claude-code-vm/.sdk-version"
    fi
    /usr/bin/stat -f%m "$1"
}
safe_remove() { echo "UNEXPECTED_DELETE:$1"; return 0; }
clean_claude_desktop_bundled_versions 1
[[ -d "$HOME/Library/Application Support/Claude/claude-code/2.1.140" ]] || exit 1
[[ -d "$HOME/Library/Application Support/Claude/claude-code-vm/2.1.140" ]] || exit 1
EOF

    assert_run_success
    assert_output_not_contains "UNEXPECTED_DELETE"
    assert_output_contains "stopped (active version changed)"
}

@test "Claude Desktop bundled cleanup rechecks compiled-model policy after sizing" {
    local isolated_home="$HOME/claude-policy-race"
    local claude_support="$isolated_home/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.142" "$claude_support/claude-code/2.1.150"
    mkdir -p "$claude_support/claude-code-vm/2.1.140" "$claude_support/claude-code-vm/2.1.142" "$claude_support/claude-code-vm/2.1.150"
    echo "2.1.150" > "$claude_support/claude-code-vm/.sdk-version"
    touch -t 202604010000 "$claude_support/claude-code/2.1.140" "$claude_support/claude-code-vm/2.1.140"
    touch -t 202604150000 "$claude_support/claude-code/2.1.142" "$claude_support/claude-code-vm/2.1.142"
    touch -t 202604250000 "$claude_support/claude-code/2.1.150" "$claude_support/claude-code-vm/2.1.150"

    run env HOME="$isolated_home" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
get_cleanup_path_size_kb() {
    mkdir -p "$1/com.apple.e5rt.e5bundlecache"
    echo 1
}
safe_remove() { echo "UNEXPECTED_DELETE:$1"; return 0; }
clean_claude_desktop_bundled_versions 1
[[ -d "$HOME/Library/Application Support/Claude/claude-code/2.1.140" ]] || exit 1
EOF

    assert_run_success
    assert_output_not_contains "UNEXPECTED_DELETE"
    assert_output_contains "stopped (retention changed)"
}

@test "clean_dev_ai_agents skips Claude Desktop bundled versions when sdk version is path-like" {
    local claude_support="$HOME/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.150"
    mkdir -p "$claude_support/claude-code-vm/2.1.140" "$claude_support/claude-code-vm/2.1.150"
    echo "../2.1.150" > "$claude_support/claude-code-vm/.sdk-version"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
debug_log() { echo "DEBUG:$*"; }
note_activity() { :; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
clean_dev_ai_agents
EOF

    assert_run_success
    # The keep reason is debug-only; the default summary stays silent.
    assert_output_contains "DEBUG:Claude Desktop bundled Claude Code"
    assert_output_contains "kept: active version"
    assert_output_not_contains "skipped ("
    assert_output_not_contains "SAFE_CLEAN:"
}

@test "clean_dev_ai_agents skips Claude Desktop cleanup when active version is missing from one bundled root" {
    local claude_support="$HOME/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.142"
    mkdir -p "$claude_support/claude-code-vm/2.1.140" "$claude_support/claude-code-vm/2.1.142" "$claude_support/claude-code-vm/2.1.150"
    echo "2.1.150" > "$claude_support/claude-code-vm/.sdk-version"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
debug_log() { echo "DEBUG:$*"; }
note_activity() { :; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
clean_dev_ai_agents
EOF

    assert_run_success
    # The keep reason is debug-only; the default summary stays silent.
    assert_output_contains "DEBUG:Claude Desktop bundled Claude Code"
    assert_output_contains "kept: active version"
    assert_output_not_contains "skipped ("
    assert_output_not_contains "SAFE_CLEAN:"
}

@test "clean_dev_ai_agents skips Claude Desktop cleanup when only one bundled root can identify active version" {
    local claude_support="$HOME/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.150"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
debug_log() { echo "DEBUG:$*"; }
note_activity() { :; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() { return 1; }
clean_dev_ai_agents
EOF

    assert_run_success
    # The keep reason is debug-only; the default summary stays silent.
    assert_output_contains "DEBUG:Claude Desktop bundled Claude Code"
    assert_output_contains "kept: active version"
    assert_output_not_contains "skipped ("
    assert_output_not_contains "SAFE_CLEAN:"
}

@test "clean_dev_ai_agents skips Claude Desktop bundled versions while Claude Desktop is running" {
    local claude_support="$HOME/Library/Application Support/Claude"
    mkdir -p "$claude_support/claude-code/2.1.140" "$claude_support/claude-code/2.1.150"
    mkdir -p "$claude_support/claude-code-vm/2.1.140" "$claude_support/claude-code-vm/2.1.150"
    echo "2.1.150" > "$claude_support/claude-code-vm/.sdk-version"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
note_activity() { :; }
safe_clean() { echo "SAFE_CLEAN:$2|$1"; }
pgrep() {
    [[ "$1" == "-x" && "$2" == "Claude" ]]
}
clean_dev_ai_agents
EOF

    assert_run_success
    assert_output_not_contains "Claude Desktop bundled Claude Code · skipped"
    assert_output_not_contains "SAFE_CLEAN:"
}

@test "clean_codex_marketplace_staging removes only aged staging prefixes (#1389)" {
    local tmp="$HOME/.codex/.tmp"
    local bundled="$tmp/bundled-marketplaces"
    local staging="$tmp/marketplaces/.staging"
    mkdir -p "$bundled/openai-bundled" \
        "$bundled/openai-bundled.staging-old" \
        "$bundled/openai-bundled.staging-fresh" \
        "$tmp/marketplaces/my-marketplace" \
        "$staging/marketplace-upgrade-old" \
        "$staging/marketplace-add-old" \
        "$staging/marketplace-backup-old"
    touch "$bundled/openai-bundled/KEEP" \
        "$bundled/openai-bundled.staging-old/GONE" \
        "$bundled/openai-bundled.staging-fresh/KEEP" \
        "$tmp/marketplaces/my-marketplace/KEEP" \
        "$staging/marketplace-upgrade-old/GONE" \
        "$staging/marketplace-add-old/GONE" \
        "$staging/marketplace-backup-old/KEEP"
    touch -t 202001010000 \
        "$bundled/openai-bundled" \
        "$bundled/openai-bundled.staging-old" \
        "$tmp/marketplaces/my-marketplace" \
        "$staging/marketplace-upgrade-old" \
        "$staging/marketplace-add-old" \
        "$staging/marketplace-backup-old"
    # Fresh staging must stay (age gate).
    touch "$bundled/openai-bundled.staging-fresh"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { return 1; }
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
# The staging cleanup has no engine-absent fallback (see the audited-count
# gate in clean_core.bats), so a standalone case supplies the guard itself,
# called per target with its path like the engine.
safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${*: -1}" path
    for path in "${@:1:$#-1}"; do
        _MOLE_SAFE_CLEAN_SKIP_PATH=""
        if ! "$guard" "$path"; then
            [[ "$_MOLE_SAFE_CLEAN_SKIP_PATH" == "$path" ]] && continue
            return 75
        fi
        echo "SAFE_CLEAN:$label|$path"
    done
}
note_activity() { :; }
clean_codex_marketplace_staging
INNER

    [ "$status" -eq 0 ]
    [[ "$output" == *"SAFE_CLEAN:Codex marketplace staging|$bundled/openai-bundled.staging-old"* ]] || return 1
    [[ "$output" == *"SAFE_CLEAN:Codex marketplace staging|$staging/marketplace-upgrade-old"* ]] || return 1
    [[ "$output" == *"SAFE_CLEAN:Codex marketplace staging|$staging/marketplace-add-old"* ]] || return 1
    [[ "$output" != *"openai-bundled|"* ]] || return 1
    [[ "$output" != *"openai-bundled.staging-fresh"* ]] || return 1
    [[ "$output" != *"my-marketplace"* ]] || return 1
    [[ "$output" != *"marketplace-backup-old"* ]] || return 1
}

@test "clean_codex_marketplace_staging cleans a large backlog as one row with one root probe (#1742)" {
    # 94 abandoned upgrade folders used to print 94 rows and probe the whole
    # root twice per folder, which read as a hang. One row per root now; the
    # per-entry guard probes only the folder it removes, and a folder that
    # changed before removal is skipped alone.
    local staging="$HOME/.codex/.tmp/marketplaces/.staging"
    local i
    for ((i = 1; i <= 94; i++)); do
        mkdir -p "$staging/marketplace-upgrade-$i"
    done
    touch -t 202001010000 "$staging"/marketplace-upgrade-*

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
staging="$HOME/.codex/.tmp/marketplaces/.staging"
_MOLE_COMPLETE_LSOF_MODE=direct
pgrep() { return 1; }
lsof() { echo "${*: -1}" >> "$HOME/lsof-targets"; return 1; }
_mole_run_complete_lsof() { shift; lsof "$@"; }
run_with_timeout() { shift; "$@"; }
is_path_whitelisted() { return 1; }
note_activity() { :; }
calls=0
safe_clean_guarded() {
    local guard="$1"
    shift
    calls=$((calls + 1))
    local label="${*: -1}" path cleaned=0
    for path in "${@:1:$#-1}"; do
        # Entry 7 is touched by a new Codex run between sizing and removal.
        [[ "$path" == "$staging/marketplace-upgrade-7" ]] && touch "$path"
        _MOLE_SAFE_CLEAN_SKIP_PATH=""
        if ! "$guard" "$path"; then
            [[ "$_MOLE_SAFE_CLEAN_SKIP_PATH" == "$path" ]] && continue
            return 75
        fi
        cleaned=$((cleaned + 1))
    done
    echo "ROW:$label|$cleaned"
}
clean_codex_marketplace_staging
echo "CALLS:$calls"
echo "ROOT_PROBES:$(grep -cx "$staging" "$HOME/lsof-targets")"
echo "ENTRY_PROBES:$(grep -c "$staging/marketplace-upgrade-" "$HOME/lsof-targets")"
INNER

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"CALLS:1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"ROW:Codex marketplace staging|93"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"ROOT_PROBES:1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"ENTRY_PROBES:93"* ]] || { echo "$output"; return 1; }
}

@test "clean_codex_marketplace_staging defers while Codex runtime is active" {
    local staging="$HOME/.codex/.tmp/marketplaces/.staging"
    mkdir -p "$staging/marketplace-upgrade-old"
    touch "$staging/marketplace-upgrade-old/payload"
    touch -t 202001010000 "$staging/marketplace-upgrade-old"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=false /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
pgrep() {
    if [[ "$*" == *codex* ]] || [[ "$*" == *Codex* ]] || [[ "$*" == *ChatGPT* ]]; then
        return 0
    fi
    return 1
}
lsof() { return 1; }
safe_clean() { echo "UNEXPECTED:$1"; }
mole_defer_cleanup_family() { echo "DEFER:$1"; }
note_activity() { :; }
clean_codex_marketplace_staging
INNER

    [ "$status" -eq 0 ]
    [[ "$output" == *"DEFER:Codex"* ]] || return 1
    [[ "$output" != *"UNEXPECTED:"* ]] || return 1
    [[ -f "$staging/marketplace-upgrade-old/payload" ]]
}

# Codex app-server daemon releases (#1704). The stub reports each removal the
# real guard approves, and SKIP for a release the guard refused on its own.
codex_daemon_fixture() {
    local root="$HOME/.codex/packages/app-server-daemon"
    mkdir -p "$root/releases" "$root/standalone/0.150.0"
    local name
    for name in 0.157.0-aarch64-apple-darwin 0.158.0-aarch64-apple-darwin \
        0.159.0-aarch64-apple-darwin 0.160.1-aarch64-apple-darwin \
        0.161.0-aarch64-apple-darwin local-0a1b2c3d4e5f-aarch64-apple-darwin; do
        mkdir -p "$root/releases/$name/bin"
        # A real binary has bytes; an empty one would measure 0B and hide the row.
        printf 'codex' > "$root/releases/$name/bin/codex"
    done
    mkdir -p "$root/releases/.unpack-tmp"
    ln -s "$root/releases/0.161.0-aarch64-apple-darwin" "$root/current"
    printf '%s' "0.160.1-aarch64-apple-darwin" > "$root/auto-update-version"
    : > "$root/install.lock"
}

codex_daemon_run() {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN="${1:-false}" \
        BUSY_RELEASE="${2:-}" REPOINT="${3:-}" /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
run_with_timeout() { shift; "$@"; }
lsof() {
    if [[ -n "$BUSY_RELEASE" && "$*" == *"/releases/$BUSY_RELEASE"* ]]; then
        printf 'p1\nn%s/bin/codex\n' "$HOME/.codex/packages/app-server-daemon/releases/$BUSY_RELEASE"
        return 0
    fi
    return 1
}
is_path_whitelisted() { return 1; }
note_activity() { :; }
safe_clean_guarded() {
    local guard="$1"
    shift
    local label="${*: -1}" path rc
    for path in "${@:1:$#-1}"; do
        rc=0
        # A release becomes `current` after the scan listed it as a candidate.
        if [[ -n "$REPOINT" ]]; then
            ln -sfn "$HOME/.codex/packages/app-server-daemon/releases/$REPOINT" "$HOME/.codex/packages/app-server-daemon/current"
        fi
        "$guard" "$path" || rc=$?
        if [[ $rc -eq 0 ]]; then
            echo "REMOVE:$label|${path##*/}"
            [[ "$DRY_RUN" == "true" ]] || rm -rf "$path" # SAFE: test fixture under the temp HOME.
        elif [[ "$_MOLE_SAFE_CLEAN_SKIP_PATH" == "$path" ]]; then
            echo "SKIP:${path##*/}"
        else
            return 75
        fi
    done
}
clean_codex_daemon_releases
if /usr/bin/python3 -c 'import fcntl, sys
f = open(sys.argv[1], "r+")
fcntl.lockf(f, fcntl.LOCK_EX | fcntl.LOCK_NB)' "$HOME/.codex/packages/app-server-daemon/install.lock" 2> /dev/null; then
    echo "LOCK_RELEASED"
fi
INNER
}

@test "clean_codex_daemon_releases keeps a release that becomes current after the scan (#1704)" {
    codex_daemon_fixture
    local releases="$HOME/.codex/packages/app-server-daemon/releases"

    codex_daemon_run false "" 0.159.0-aarch64-apple-darwin

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"SKIP:0.159.0-aarch64-apple-darwin"* ]] || return 1
    [[ "$output" != *"REMOVE:Codex daemon old releases|0.159.0-aarch64-apple-darwin"* ]] || return 1
    [[ -d "$releases/0.159.0-aarch64-apple-darwin" ]] || return 1
}

@test "clean_codex_daemon_releases removes only superseded releases (#1704)" {
    codex_daemon_fixture
    local releases="$HOME/.codex/packages/app-server-daemon/releases"

    codex_daemon_run false 0.158.0-aarch64-apple-darwin

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"REMOVE:Codex daemon old releases|0.157.0-aarch64-apple-darwin"* ]] || return 1
    [[ "$output" == *"REMOVE:Codex daemon old releases|0.159.0-aarch64-apple-darwin"* ]] || return 1
    [[ "$output" == *"REMOVE:Codex daemon old releases|local-0a1b2c3d4e5f-aarch64-apple-darwin"* ]] || return 1
    [[ "$output" == *"LOCK_RELEASED"* ]] || return 1
    [[ ! -d "$releases/0.157.0-aarch64-apple-darwin" ]] || return 1
    [[ ! -d "$releases/0.159.0-aarch64-apple-darwin" ]] || return 1
    # current, the auto-update-version release, an open release, a name that
    # is not a release, and the legacy standalone layout all stay.
    [[ -f "$releases/0.161.0-aarch64-apple-darwin/bin/codex" ]] || return 1
    [[ -f "$releases/0.160.1-aarch64-apple-darwin/bin/codex" ]] || return 1
    [[ -f "$releases/0.158.0-aarch64-apple-darwin/bin/codex" ]] || return 1
    [[ -d "$releases/.unpack-tmp" ]] || return 1
    [[ -d "$HOME/.codex/packages/app-server-daemon/standalone/0.150.0" ]]
}

@test "clean_codex_daemon_releases skips while an install holds the lockf lock (#1704)" {
    codex_daemon_fixture
    local lock="$HOME/.codex/packages/app-server-daemon/install.lock"
    local ready="$HOME/lock-ready"
    rm -f "$ready"
    /usr/bin/python3 -c 'import fcntl, sys, time
f = open(sys.argv[1], "r+")
fcntl.lockf(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(20)' "$lock" "$ready" &
    local holder=$!
    local waited=0
    while [[ ! -f "$ready" && $waited -lt 50 ]]; do
        sleep 0.1
        waited=$((waited + 1))
    done
    [[ -f "$ready" ]] || {
        kill "$holder" 2> /dev/null || true
        return 1
    }

    codex_daemon_run false

    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"REMOVE:"* ]] || return 1
    [[ -d "$HOME/.codex/packages/app-server-daemon/releases/0.157.0-aarch64-apple-darwin" ]]
}

@test "clean_codex_daemon_releases fails closed on a dangling current or unreadable marker (#1704)" {
    codex_daemon_fixture
    local root="$HOME/.codex/packages/app-server-daemon"
    rm "$root/current"
    ln -s "$root/releases/0.999.0-aarch64-apple-darwin" "$root/current"

    codex_daemon_run false
    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"REMOVE:"* ]] || return 1

    rm "$root/current"
    ln -s "$root/releases/0.161.0-aarch64-apple-darwin" "$root/current"
    printf 'not a release\n' > "$root/auto-update-version"

    codex_daemon_run false
    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"REMOVE:"* ]] || return 1
    [[ -d "$root/releases/0.157.0-aarch64-apple-darwin" ]]
}

@test "clean_codex_daemon_releases dry run lists the same plan and deletes nothing (#1704)" {
    codex_daemon_fixture
    local releases="$HOME/.codex/packages/app-server-daemon/releases"

    codex_daemon_run true

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"REMOVE:Codex daemon old releases|0.157.0-aarch64-apple-darwin"* ]] || return 1
    [[ "$output" == *"REMOVE:Codex daemon old releases|0.158.0-aarch64-apple-darwin"* ]] || return 1
    [[ "$output" == *"REMOVE:Codex daemon old releases|0.159.0-aarch64-apple-darwin"* ]] || return 1
    [[ "$output" != *"0.160.1-aarch64-apple-darwin"* ]] || return 1
    [[ "$output" != *"REMOVE:Codex daemon old releases|0.161.0"* ]] || return 1
    [[ -d "$releases/0.157.0-aarch64-apple-darwin" ]]
}

@test "clean_codex_daemon_releases skips an install.lock.d protocol and a symlinked releases root (#1704)" {
    codex_daemon_fixture
    local root="$HOME/.codex/packages/app-server-daemon"
    mkdir "$root/install.lock.d"

    codex_daemon_run false
    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"REMOVE:"* ]] || return 1

    rmdir "$root/install.lock.d"
    mv "$root/releases" "$HOME/elsewhere-releases"
    ln -s "$HOME/elsewhere-releases" "$root/releases"

    codex_daemon_run false
    [ "$status" -eq 0 ] || return 1
    [[ "$output" != *"REMOVE:"* ]] || return 1
    [[ -d "$HOME/elsewhere-releases/0.157.0-aarch64-apple-darwin" ]] || return 1
    rm "$root/releases"
    rm -rf "$HOME/elsewhere-releases"
}

@test "clean_codex_daemon_releases says so when open files cannot be checked (#1704)" {
    codex_daemon_fixture

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY_RUN=true /bin/bash --noprofile --norc << 'INNER'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
_MOLE_COMPLETE_LSOF_MODE=unknown
_mole_complete_lsof_mode() { return 2; }
is_path_whitelisted() { return 1; }
note_activity() { :; }
safe_clean_guarded() { echo "UNEXPECTED:$*"; }
clean_codex_daemon_releases
INNER

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Codex daemon old releases · skipped (open-file check unavailable)"* ]] || return 1
    [[ "$output" != *"UNEXPECTED:"* ]]
}

@test "clean_codex_daemon_releases removes through the real safe_clean_guarded sink (#1704)" {
    codex_daemon_fixture
    local releases="$HOME/.codex/packages/app-server-daemon/releases"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc << 'INNER'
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
is_path_whitelisted() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
run_with_timeout() { shift; "$@"; }
lsof() { return 1; }
clean_codex_daemon_releases
INNER

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Codex daemon old releases"* ]] || return 1
    [[ ! -d "$releases/0.157.0-aarch64-apple-darwin" ]] || return 1
    [[ ! -d "$releases/local-0a1b2c3d4e5f-aarch64-apple-darwin" ]] || return 1
    [[ -d "$releases/0.161.0-aarch64-apple-darwin" ]] || return 1
    [[ -d "$releases/0.160.1-aarch64-apple-darwin" ]] || return 1
    [[ -d "$releases/.unpack-tmp" ]]
}

@test "clean_agent_browser_old_chrome removes superseded builds and keeps the one agent-browser launches (#1748)" {
    run env HOME="$HOME/agent-browser-positive" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
root="$HOME/.agent-browser/browsers"
app="Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"
build() {
    mkdir -p "$root/$1/chrome-mac-arm64"
    if [[ "$2" == binary ]]; then
        mkdir -p "$root/$1/chrome-mac-arm64/${app%/*}"
        touch "$root/$1/chrome-mac-arm64/$app"
    fi
    [[ "$3" == today ]] || touch -t 202601010000 "$root/$1"
}
# agent-browser walks names in byte order, so it launches 99, not 152.
build chrome-99.0.4844.51 binary old
build chrome-152.0.7977.64 binary old
build chrome-151.0.7922.47 binary old
build chrome-149.0.7827.54 binary old
build chrome-146.0.7680.165 none old
build chrome-146.0.7680.153 binary today
mkdir -p "$HOME/.agent-browser/sessions"
touch "$HOME/.agent-browser/sessions/state.json"
printf '{"executablePath": "%s"}\n' "$root/chrome-149.0.7827.54/chrome-mac-arm64/$app" > "$HOME/.agent-browser/config.json"

source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
DRY_RUN=false
MOLE_DRY_RUN=0
clean_agent_browser_old_chrome

for gone in chrome-152.0.7977.64 chrome-151.0.7922.47; do
    [[ ! -e "$root/$gone" ]] || { echo "STILL_PRESENT:$gone"; exit 1; }
done
for kept in chrome-99.0.4844.51 chrome-149.0.7827.54 chrome-146.0.7680.165 chrome-146.0.7680.153; do
    [[ -d "$root/$kept" ]] || { echo "REMOVED:$kept"; exit 1; }
done
[[ -f "$HOME/.agent-browser/sessions/state.json" && -f "$HOME/.agent-browser/config.json" ]] || exit 1
echo "AGENT_BROWSER_PLAN_HELD"
EOF

    assert_run_success
    assert_output_contains "AGENT_BROWSER_PLAN_HELD"
    assert_output_not_contains "STILL_PRESENT:"
    assert_output_not_contains "REMOVED:"
}

@test "clean_agent_browser_old_chrome keeps builds pinned through a symlink" {
    run env HOME="$HOME/agent-browser-symlink-pin" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
root="$HOME/.agent-browser/browsers"
app="Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"
for name in chrome-99.0.4844.51 chrome-152.0.7977.64 chrome-151.0.7922.47 chrome-150.0.7900.10; do
    mkdir -p "$root/$name/chrome-mac-arm64/${app%/*}"
    touch "$root/$name/chrome-mac-arm64/$app"
    touch -t 202601010000 "$root/$name"
done
# Neither pin names its build in text: one is an env var symlink, the other a
# config path through a symlinked folder.
mkdir -p "$HOME/bin"
ln -s "$root/chrome-152.0.7977.64/chrome-mac-arm64/$app" "$HOME/bin/chrome"
ln -s "$root/chrome-150.0.7900.10" "$HOME/pinned-build"
printf '{"executablePath": "%s"}\n' "$HOME/pinned-build/chrome-mac-arm64/$app" > "$HOME/.agent-browser/config.json"
export AGENT_BROWSER_EXECUTABLE_PATH="$HOME/bin/chrome"

source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
DRY_RUN=false
MOLE_DRY_RUN=0
clean_agent_browser_old_chrome

[[ ! -e "$root/chrome-151.0.7922.47" ]] || { echo "STILL_PRESENT:chrome-151.0.7922.47"; exit 1; }
for kept in chrome-99.0.4844.51 chrome-152.0.7977.64 chrome-150.0.7900.10; do
    [[ -d "$root/$kept" ]] || { echo "REMOVED:$kept"; exit 1; }
done
echo "SYMLINK_PINS_HELD"
EOF

    assert_run_success
    assert_output_contains "SYMLINK_PINS_HELD"
    assert_output_not_contains "STILL_PRESENT:"
    assert_output_not_contains "REMOVED:"
}

@test "clean_agent_browser_old_chrome names a changed plan instead of deferring as active" {
    run env HOME="$HOME/agent-browser-plan-changed" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
root="$HOME/.agent-browser/browsers"
mkdir -p "$root/chrome-151.0.7922.47"
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 1; }
DRY_RUN=false
MOLE_DRY_RUN=0
plan_calls=0
# The recheck at the delete boundary sees a different retention set.
_plan_agent_browser_chrome_targets() {
    plan_calls=$((plan_calls + 1))
    _MOLE_AGENT_BROWSER_TARGETS=()
    [[ $plan_calls -gt 1 ]] || _MOLE_AGENT_BROWSER_TARGETS=("$root/chrome-151.0.7922.47")
    return 0
}
mole_defer_cleanup_family() { echo "DEFERRED_AS_ACTIVE:$1"; }
clean_agent_browser_old_chrome
[[ -d "$root/chrome-151.0.7922.47" ]] || { echo "REMOVED"; exit 1; }
EOF

    assert_run_success
    assert_output_contains "agent-browser old Chrome · stopped (retention changed)"
    assert_output_not_contains "DEFERRED_AS_ACTIVE"
    assert_output_not_contains "REMOVED"
}

@test "clean_agent_browser_old_chrome keeps every build while its Chrome runs" {
    run env HOME="$HOME/agent-browser-running" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
root="$HOME/.agent-browser/browsers"
app="Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"
for name in chrome-152.0.7977.64 chrome-151.0.7922.47; do
    mkdir -p "$root/$name/chrome-mac-arm64/${app%/*}"
    touch "$root/$name/chrome-mac-arm64/$app"
    touch -t 202601010000 "$root/$name"
done
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { [[ "$1" == "-f" && "$2" == "/.agent-browser/browsers/" ]]; }
DRY_RUN=false
MOLE_DRY_RUN=0
clean_agent_browser_old_chrome
[[ -d "$root/chrome-151.0.7922.47" ]] || { echo "REMOVED_WHILE_RUNNING"; exit 1; }
echo "AGENT_BROWSER_RUNNING_KEPT"
EOF

    assert_run_success
    assert_output_contains "AGENT_BROWSER_RUNNING_KEPT"
    assert_output_not_contains "agent-browser old Chrome · stopped"
}

@test "clean_agent_browser_old_chrome keeps every build when its process probe fails" {
    run env HOME="$HOME/agent-browser-unknown" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
root="$HOME/.agent-browser/browsers"
app="Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"
for name in chrome-152.0.7977.64 chrome-151.0.7922.47; do
    mkdir -p "$root/$name/chrome-mac-arm64/${app%/*}"
    touch "$root/$name/chrome-mac-arm64/$app"
    touch -t 202601010000 "$root/$name"
done
source "$PROJECT_ROOT/bin/clean.sh"
pgrep() { return 2; }
DRY_RUN=false
MOLE_DRY_RUN=0
clean_agent_browser_old_chrome
[[ -d "$root/chrome-151.0.7922.47" ]] || { echo "REMOVED_WITH_UNKNOWN_STATE"; exit 1; }
echo "AGENT_BROWSER_UNKNOWN_KEPT"
EOF

    assert_run_success
    assert_output_contains "AGENT_BROWSER_UNKNOWN_KEPT"
    assert_output_contains "agent-browser old Chrome · stopped (process state unknown)"
}

@test "versioned agent pins the exact active directory or file with trailing newlines" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
for kind in directory file; do
    root="$HOME/$kind"
    active="$root/"$'1.0\n\n'
    mkdir -p "$root/0.1" "$root/2.0"
    if [[ "$kind" == directory ]]; then
        mkdir "$root/1.0" "$active"
    else
        touch "$root/1.0" "$active"
    fi
    touch -t 202401010000 "$active" "$root/0.1"
    ln -s "$kind/"$'1.0\n\n' "$HOME/current-$kind"
    _resolve_versioned_agent_active_path "$root" "$HOME/current-$kind"
    [[ "$_MOLE_VERSIONED_AGENT_ACTIVE_PATH" == "$active" ]] || exit 1
    _plan_versioned_agent_cleanup_targets "$root" 1 "$_MOLE_VERSIONED_AGENT_ACTIVE_PATH"
    found=false
    for target in "${_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]}"; do
        [[ "$target" != "$active" ]] || exit 1
        if [[ "$target" == "$root/0.1" ]]; then found=true; fi
    done
    [[ "$found" == true ]] || exit 1
done
EOF
    assert_run_success
}
