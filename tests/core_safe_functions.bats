#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_home safe-functions
}

teardown_file() {
    mole_test_teardown_home
}

setup() {
    # Safety: refuse to operate on a real home directory.
    if [[ "$HOME" != "${BATS_TEST_DIRNAME}/tmp-"* ]]; then
        printf 'FATAL: HOME is not a test temp dir: %s\n' "$HOME" >&2
        return 1
    fi
    source "$PROJECT_ROOT/lib/core/common.sh"
    TEST_DIR="$HOME/test_safe_functions"
    mkdir -p "$TEST_DIR"
}

teardown() {
    rm -rf "$TEST_DIR"
}

# Exercise production guards and sinks with only lsof's response scripted.
# Accepts one or more "kind:scripted_rc:stage[:dry_run]" specs and sources
# bin/clean.sh once, running each spec in its own subshell and HOME so every
# case stays isolated without repeating full module startup per tuple.
check_handle_probe_outcomes() {
    local specs
    specs=$(printf '%s\n' "$@")
    run env TEST_DIR="$TEST_DIR" PROJECT_ROOT="$PROJECT_ROOT" SPECS="$specs" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
while IFS=: read -r kind scripted_rc stage dry_run; do
    [[ -n "$kind" ]] || continue
    dry_run="${dry_run:-0}"
    fixture="$TEST_DIR/probe-$kind-$scripted_rc-$stage-$dry_run"
    mkdir -p "$fixture"
    (
        export HOME="$fixture"
        export MOLE_DRY_RUN="$dry_run"
        [[ "$MOLE_DRY_RUN" == 0 ]] || DRY_RUN=true
        case "$kind" in
            download) target="$HOME/Downloads/first.crdownload" ;;
            container) target="$HOME/Library/Containers/com.example.Probe/Data/Library/Caches/First" ;;
            group) target="$HOME/Library/Group Containers/TEAM.com.example.probe/Library/Caches/first.log" ;;
        esac
        mkdir -p "$(dirname "$target")"
        if [[ "$kind" == container ]]; then
            mkdir -p "$target"
            printf 'keep\n' > "$target/state"
        else
            printf 'keep\n' > "$target"
        fi
        next="$HOME/next.log"
        printf 'later\n' > "$next"
        : > "$HOME/probes"
        : > "$HOME/sinks"
        : > "$HOME/previews"
        MOLE_CURRENT_COMMAND=clean
        MOLE_CLEAN_CANCEL_STATUS=0
        _mole_user_cache_owner_process_state() { return 1; }
        [[ "$stage" == visibility ]] || _MOLE_COMPLETE_LSOF_MODE=direct
        lsof() {
            printf '%s\n' "$*" >> "$HOME/probes"
            # Return a genuinely idle result until sizing completes in the final case.
            if [[ "$stage" == final && ! -f "$HOME/sized" ]]; then
                return 1
            fi
            return "$scripted_rc"
        }
        run_with_timeout() { shift; "$@"; }
        oplog_enabled() { return 0; }
        get_path_size_kb() { touch "$HOME/sized"; printf '1\n'; }
        rm() {
            printf '%s\n' "$*" >> "$HOME/sinks"
            command rm "$@" # SAFE: production safe_remove validates isolated fixture paths before this mock
        }
        register_dry_run_cleanup_target() { printf '%s\n' "$*" >> "$HOME/previews"; }
        first_rc=0
        safe_remove "$target" true || first_rc=$?
        second_rc=0
        safe_remove "$next" true 1 || second_rc=$?
        target_state=$(test -e "$target" && echo kept || echo removed)
        next_state=$(test -e "$next" && echo kept || echo removed)
        printf 'CASE=%s/%s/%s DRY=%s FIRST=%s SECOND=%s CANCEL=%s TARGET=%s NEXT=%s\n' \
            "$kind" "$scripted_rc" "$stage" "$MOLE_DRY_RUN" \
            "$first_rc" "$second_rc" "$MOLE_CLEAN_CANCEL_STATUS" \
            "$target_state" "$next_state"
        [[ -s "$HOME/probes" ]] || exit 1
        if [[ "$stage" == visibility ]]; then
            grep -q -- '-F pu -p 1' "$HOME/probes" || exit 1
        else
            grep -qF -- "$target" "$HOME/probes" || exit 1
        fi
        if [[ "$stage" == final ]]; then
            [[ -f "$HOME/sized" ]] || exit 1
        fi
        if [[ "$MOLE_DRY_RUN" == 1 ]]; then
            [[ ! -s "$HOME/sinks" ]] || exit 1
            grep -qF -- "$next" "$HOME/previews" || exit 1
            if grep -qF -- "$target" "$HOME/previews"; then exit 1; fi
        elif [[ "$scripted_rc" == 124 ]]; then
            grep -qF -- "$next" "$HOME/sinks" || exit 1
            if grep -qF -- "$target" "$HOME/sinks"; then exit 1; fi
        else
            [[ ! -s "$HOME/sinks" ]] || exit 1
        fi
        if [[ "$scripted_rc" == 124 ]]; then
            expected_next=removed
            [[ "$MOLE_DRY_RUN" == 0 ]] || expected_next=kept
            [[ "$first_rc" == 1 && "$second_rc" == 0 && "$MOLE_CLEAN_CANCEL_STATUS" == 0 && "$target_state" == kept && "$next_state" == "$expected_next" ]] || exit 1
        else
            [[ "$first_rc" == "$scripted_rc" && "$second_rc" == "$scripted_rc" && "$MOLE_CLEAN_CANCEL_STATUS" == "$scripted_rc" && "$target_state" == kept && "$next_state" == kept ]] || exit 1
        fi
    ) || exit $?
done <<< "$SPECS"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

check_handle_probe_outcome() {
    check_handle_probe_outcomes "$1:$2:$3:${4:-0}"
}

# Keep the no-auth guard enabled in the environment. Only the loaded helper's
# test-mode early return is bypassed, with every privileged boundary mocked.
# Accepts one or more "helper:stage:probe_rc:dry_run" specs and sources
# common.sh once, running each spec in its own subshell.
check_find_delete_cancellations() {
    local specs
    specs=$(printf '%s\n' "$@")
    run env TEST_DIR="$TEST_DIR" PROJECT_ROOT="$PROJECT_ROOT" SPECS="$specs" \
        MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
# Pre-build the test-mode-bypassed safe_sudo_find_delete once with awk rather
# than Bash 3.2's O(N*M) parameter substitution (~750ms per call on 15KB text).
# shellcheck disable=SC2016 # Match the literal production guard.
_safe_sudo_test_guard='[[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]]'
_safe_sudo_patched_source=$(declare -f safe_sudo_find_delete | awk -v pat="$_safe_sudo_test_guard" '
    !done && (i = index($0, pat)) > 0 {
        $0 = substr($0, 1, i - 1) "false" substr($0, i + length(pat))
        done = 1
    }
    { print }
    END { exit(done ? 0 : 1) }
')
while IFS=: read -r HELPER STAGE PROBE_RC MOLE_DRY_RUN; do
    [[ -n "$HELPER" ]] || continue
    fixture="$TEST_DIR/find-cancel-$HELPER-$STAGE-$PROBE_RC-$MOLE_DRY_RUN"
    mkdir -p "$fixture"
    touch "$fixture/first.log" "$fixture/middle.db" "$fixture/last.log"
    case_rc=0
    (
        TARGET_DIR="$fixture"
        export MOLE_DRY_RUN
        MOLE_CURRENT_COMMAND=clean
        MOLE_CLEAN_CANCEL_STATUS=0
        [[ "$STAGE" != pending ]] || MOLE_CLEAN_CANCEL_STATUS=$PROBE_RC
        should_protect_path() { return 1; }
        is_path_whitelisted() { return 1; }
        record_dry_run_cleanup_target() {
            [[ "$STAGE" != preview ]] || return "$PROBE_RC"
            printf 'PREVIEW:%s\n' "$1"
        }
        safe_remove() { printf 'REMOVE:%s\n' "$1"; }
        safe_sudo_remove() { printf 'REMOVE:%s\n' "$1"; }
        get_path_size_kb() {
            [[ "$STAGE" != size ]] || return "$PROBE_RC"
            printf '1\n'
        }
        _mole_sqlite_database_in_use() {
            [[ "$STAGE" == validation ]] || return 1
            return "$PROBE_RC"
        }
        if [[ "$STAGE" == validation_timeout ]]; then
            validate_path_for_deletion() {
                if [[ "$1" == "$TARGET_DIR/middle.db" ]]; then
                    printf 'VALIDATION_TIMEOUT\n'
                    return 124
                fi
                return 0
            }
        fi
        emit_scan() {
            printf '%s\0%s\0%s\0' "$TARGET_DIR/first.log" "$TARGET_DIR/middle.db" "$TARGET_DIR/last.log"
            [[ "$STAGE" != scan ]] || return "$PROBE_RC"
        }
        run_with_timeout() {
            [[ "$2" == find ]] || return 99
            emit_scan
        }
        if [[ "$HELPER" == sudo ]]; then
            eval "$_safe_sudo_patched_source"
            sudo() { printf 'UNEXPECTED_SUDO\n' >&2; return 99; }
            _mole_bounded_sudo_until() {
                [[ "$STAGE" != preflight ]] || return "$PROBE_RC"
                [[ "$*" != *'test -L'* ]]
            }
            _mole_materialize_bounded_sudo_find() { emit_scan > "$1"; }
            _mole_privileged_path_has_mutable_ancestor() { return 1; }
            _mole_bounded_sudo() {
                shift
                case "$2" in
                    du)
                        [[ "$STAGE" != size ]] || return "$PROBE_RC"
                        printf '1\n'
                        ;;
                    "$STAT_BSD")
                        [[ "$STAGE" != identity ]] || return "$PROBE_RC"
                        printf 'IDENTITY:%s\n' "${*: -1}" >> "$TARGET_DIR/trace"
                        printf '1:2:3\n'
                        ;;
                    xargs)
                        printf 'BATCH\n' >> "$TARGET_DIR/trace"
                        # Consume the producer's pipe before returning, like xargs.
                        cat > /dev/null
                        # Acknowledge the mocked batch without executing its command.
                        printf '%s\0%s\0' "$TARGET_DIR/first.log" "$TARGET_DIR/last.log"
                        ;;
                    *) return 99 ;;
                esac
            }
            helper_name=safe_sudo_find_delete
        else
            helper_name=safe_find_delete
        fi
        : > "$TARGET_DIR/trace"
        rc=0
        "$helper_name" "$TARGET_DIR" '*' 0 f || rc=$?
        printf 'RC=%s STICKY=%s\n' "$rc" "${MOLE_CLEAN_CANCEL_STATUS:-0}"
        cat "$TARGET_DIR/trace"
        printf 'NO_AUTH=%s\n' "$MOLE_TEST_NO_AUTH"
    ) > "$fixture/case.out" 2>&1 || case_rc=$?
    case_out=$(cat "$fixture/case.out")
    if [[ "$case_rc" -ne 0 ]]; then
        printf 'find/delete case %s/%s/%s/%s failed\n%s\n' "$HELPER" "$STAGE" "$PROBE_RC" "$MOLE_DRY_RUN" "$case_out"
        exit 1
    fi
    printf 'find/delete case %s/%s/%s/%s\n%s\n' "$HELPER" "$STAGE" "$PROBE_RC" "$MOLE_DRY_RUN" "$case_out"
    [[ "$case_out" == *"NO_AUTH=1"* ]] || exit 1
    [[ "$case_out" != *"UNEXPECTED_SUDO"* ]] || exit 1
    [[ -f "$fixture/first.log" && -f "$fixture/middle.db" && -f "$fixture/last.log" ]] || exit 1
    if [[ "$STAGE" == validation_timeout || ("$STAGE" == validation && "$PROBE_RC" -lt 128) ]]; then
        [[ "$case_out" == *"RC=0 STICKY=0"* ]] || exit 1
        [[ "$case_out" == *"BATCH"* ]] || exit 1
        [[ "$case_out" == *"IDENTITY:$fixture/first.log"* ]] || exit 1
        [[ "$case_out" == *"IDENTITY:$fixture/last.log"* ]] || exit 1
        [[ "$case_out" != *"IDENTITY:$fixture/middle.db"* ]] || exit 1
        if [[ "$STAGE" == validation_timeout ]]; then
            [[ "$case_out" == *"VALIDATION_TIMEOUT"* ]] || exit 1
        fi
    else
        expected_sticky=0
        [[ "$PROBE_RC" -lt 128 ]] || expected_sticky=$PROBE_RC
        [[ "$case_out" == *"RC=$PROBE_RC STICKY=$expected_sticky"* ]] || exit 1
        [[ "$case_out" != *"BATCH"* ]] || exit 1
        [[ "$case_out" != *"PREVIEW:"* ]] || exit 1
        [[ "$case_out" != *"REMOVE:"* ]] || exit 1
        [[ "$case_out" != *"IDENTITY:$fixture/last.log"* ]] || exit 1
        if [[ "$STAGE" == validation ]]; then
            [[ "$case_out" == *"IDENTITY:$fixture/first.log"* ]] || exit 1
        fi
    fi
done <<< "$SPECS"
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

check_find_delete_cancellation() {
    check_find_delete_cancellations "$1:$2:$3:$4"
}

@test "validate_path_for_deletion rejects empty path" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion ''"
    [ "$status" -eq 1 ]
}

@test "validate_path_for_deletion rejects relative path" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion 'relative/path'"
    [ "$status" -eq 1 ]
}

@test "validate_path_for_deletion rejects path traversal" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/tmp/../etc'"
    [ "$status" -eq 1 ]

    # Test other path traversal patterns
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/var/log/../../etc'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$TEST_DIR/..'"
    [ "$status" -eq 1 ]
}

@test "validate_path_for_deletion accepts Firefox-style ..files directories" {
    # Firefox uses ..files suffix in IndexedDB directory names
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$TEST_DIR/2753419432nreetyfallipx..files'"
    [ "$status" -eq 0 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$TEST_DIR/storage/default/https+++www.netflix.com/idb/name..files/data'"
    [ "$status" -eq 0 ]

    # Directories with .. in the middle of names should be allowed
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$TEST_DIR/test..backup/file.txt'"
    [ "$status" -eq 0 ]
}

@test "validate_path_for_deletion rejects system directories" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/System'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/usr/bin'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/etc'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/Library/Apple'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/Applications/Finder.app'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/Users'"
    [ "$status" -eq 1 ]
}

@test "validate_path_for_deletion rejects aliased critical paths" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '//etc/passwd'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '///System'"
    [ "$status" -eq 1 ]
}

@test "validate_path_for_deletion rejects a target whose ancestor symlink redirects into a critical path" {
    # The deny list and the -L check both look at the literal string / leaf, so
    # a symlinked ANCESTOR used to slip through: the policy path looked like an
    # ordinary cache dir while rm followed the link into the real tree.
    local fake_caches="$TEST_DIR/redirected-Caches"
    ln -s /System "$fake_caches"

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$fake_caches/Library/Caches/victim'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"resolves into a critical system path"* ]] || return 1
}

@test "a linked parent folder cannot hide a live cache or a transfer in progress" {
    run env HOME="$TEST_DIR/linked-home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
caches="$HOME/Library/Caches"
mkdir -p "$caches/com.example.live" "$caches/com.example.idle" "$HOME/Downloads"
touch "$HOME/Downloads/movie.crdownload" "$HOME/Downloads/done.zip"
ln -s "$caches" "$HOME/cache-link"
ln -s "$HOME/Downloads" "$HOME/downloads-link"
_mole_user_cache_owner_process_state() { [[ "$1" == com.example.live ]]; }
_mole_paths_have_open_handle() { [[ "$1" == *movie.crdownload ]]; }
verdict() { if validate_path_for_deletion "$1"; then echo "$2=ok"; else echo "$2=$_MOLE_VALIDATION_REASON"; fi; }
verdict "$HOME/cache-link/com.example.live" live
verdict "$HOME/cache-link/com.example.idle" idle
verdict "$HOME/downloads-link/movie.crdownload" transfer
verdict "$HOME/downloads-link/done.zip" finished

# The owner starts after validation: the last check before rm asks again.
validate_path_for_deletion() { return 0; }
rc=0
safe_remove "$HOME/cache-link/com.example.live" true || rc=$?
[[ $rc -ne 0 && -d "$caches/com.example.live" ]] || { echo "sink removed a live cache"; exit 1; }
safe_remove "$HOME/cache-link/com.example.idle" true
[[ ! -d "$caches/com.example.idle" ]] || { echo "sink kept an idle cache"; exit 1; }

# The link is pointed at a protected folder after validation.
mkdir -p "$HOME/Library/Keychains/item"
ln -s "$HOME/Library/Keychains" "$HOME/moved-link"
rc=0
safe_remove "$HOME/moved-link/item" true || rc=$?
[[ $rc -ne 0 && -d "$HOME/Library/Keychains/item" ]] || { echo "sink followed the link into Keychains"; exit 1; }
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"live=live user cache"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"idle=ok"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"transfer=active or unknown download"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"finished=ok"* ]] || { echo "$output"; return 1; }
}

@test "the clean preview leaves out what a linked parent folder keeps in the real run" {
    run env HOME="$TEST_DIR/linked-preview" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/clean.sh"
caches="$HOME/Library/Caches"
mkdir -p "$caches/com.example.live" "$caches/com.example.idle"
ln -s "$caches" "$HOME/cache-link"
_mole_user_cache_owner_process_state() { [[ "$1" == com.example.live ]]; }
_mole_paths_have_open_handle() { return 1; }
for name in live idle; do
    if record_dry_run_cleanup_target "$HOME/cache-link/com.example.$name" 4 1 true; then
        echo "$name=listed"
    else
        echo "$name=left out"
    fi
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"live=left out"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"idle=listed"* ]] || { echo "$output"; return 1; }
}

@test "a folder that is not there yet under a linked parent is not an unresolved link" {
    mkdir -p "$TEST_DIR/real-parent" "$TEST_DIR/Library/Keychains"
    ln -s "$TEST_DIR/real-parent" "$TEST_DIR/parent-link"
    ln -s "$TEST_DIR/Library" "$TEST_DIR/library-link"
    ln -s "$TEST_DIR/nowhere" "$TEST_DIR/dangling-link"
    run validate_path_for_deletion "$TEST_DIR/parent-link/gone/deeper/item"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # Where the missing folder would land is still judged.
    run validate_path_for_deletion "$TEST_DIR/library-link/Keychains/gone/item"
    [ "$status" -eq 1 ] || return 1
    run validate_path_for_deletion "$TEST_DIR/dangling-link/gone/item"
    [ "$status" -eq 1 ] || return 1
    [[ "$output" == *"cannot resolve a linked parent folder"* ]]
}

@test "validate_path_for_deletion refuses a linked parent folder it cannot resolve" {
    mkdir -p "$TEST_DIR/locked/sub"
    ln -s "$TEST_DIR/locked" "$TEST_DIR/locked-link"
    chmod 000 "$TEST_DIR/locked"
    run validate_path_for_deletion "$TEST_DIR/locked-link/item"
    local direct_status=$status direct_output=$output
    run validate_path_for_deletion "$TEST_DIR/locked-link/sub/item"
    chmod 755 "$TEST_DIR/locked"
    [ "$direct_status" -eq 1 ] || return 1
    [[ "$direct_output" == *"cannot resolve a linked parent folder"* ]] || { echo "$direct_output"; return 1; }
    [ "$status" -eq 1 ] || return 1
    [[ "$output" == *"cannot resolve a linked parent folder"* ]]
}

@test "validate_path_for_deletion rejects a target whose ancestor symlink redirects into protected user data" {
    local protected_home="$TEST_DIR/home"
    mkdir -p "$protected_home/Library/Keychains"
    local fake_cache_root="$TEST_DIR/cache-root"
    ln -s "$protected_home/Library" "$fake_cache_root"

    # should_protect_path is home-relative, so drive it against a fake HOME.
    run /bin/bash -c "export HOME='$protected_home'; source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$fake_cache_root/Keychains/login.keychain-db'"
    [ "$status" -eq 1 ]
}

@test "validate_path_for_deletion still accepts an ordinary path under a real directory" {
    # The ancestor guard is deny-only: it must not reject legitimate targets
    # whose ancestors merely resolve (e.g. /tmp -> /private/tmp on macOS).
    mkdir -p "$TEST_DIR/real/Caches"
    : > "$TEST_DIR/real/Caches/cache.txt"

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$TEST_DIR/real/Caches/cache.txt'"
    [ "$status" -eq 0 ]
}

@test "validate_path_for_deletion accepts valid path" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$TEST_DIR/valid'"
    [ "$status" -eq 0 ]

    # Sibling test processes can mention this synthetic owner in their argv.
    # This path-policy case supplies an idle process table instead of using it.
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; ps() { printf '%s\n' 'PID PPID COMM ARGS'; }; validate_path_for_deletion '$HOME/Library/Caches/com.example.app/cache.db'"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "validate_path_for_deletion allows protected input-method names in Trash (#1517)" {
    # The verdict is string-based on HOME. The test HOME lives inside the
    # checkout, and a checkout under /private/tmp hits the temp-root allowlist
    # before the protection check, so use a synthetic home outside every
    # allowlisted root. Nothing is created there.
    local home="/Users/mole-test-home-1517"

    run env HOME="$home" /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$home/.Trash/com.sogou.inputmethod.sogou.plist'"
    [ "$status" -eq 0 ]

    run env HOME="$home" /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$home/.Trash/com.tencent.inputmethod.QQInput.plist'"
    [ "$status" -eq 0 ]

    run env HOME="$home" /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$home/Library/Preferences/com.sogou.inputmethod.sogou.plist'"
    [ "$status" -eq 1 ]
}

@test "validate_path_for_deletion rejects temp roots while allowing their children" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/private/tmp'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/private/var/tmp'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/private/var/folders'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/dev'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/private/tmp/mole-old-artifact'"
    [ "$status" -eq 0 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/private/var/tmp/mole-old-artifact'"
    [ "$status" -eq 0 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/private/var/folders/test/a/C/com.example.App/cache'"
    [ "$status" -eq 0 ]
}

@test "validate_path_for_deletion rejects case aliases of critical roots" {
    run /bin/bash -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        checked=0
        for pair in \
            '/SYSTEM|/System' \
            '/DEV|/dev' \
            '/PRIVATE/TMP|/private/tmp' \
            '/PRIVATE/VAR/FOLDERS|/private/var/folders' \
            '/USERS|/Users'; do
            alias_path=\${pair%%|*}
            canonical_path=\${pair#*|}
            if [[ -e \"\$alias_path\" && \"\$alias_path\" -ef \"\$canonical_path\" ]]; then
                checked=\$((checked + 1))
                validate_path_for_deletion \"\$alias_path\" && exit 90
            fi
        done
        [[ \$checked -gt 0 ]] || return 1
    "
    [ "$status" -eq 0 ]
}

@test "validate_path_for_deletion judges a Data volume path by the root path that reaches it (#1814)" {
    # A synthetic.conf link such as /src -> System/Volumes/Data/src needs root
    # and a reboot, so drive the same rule through the firmlinks every Mac has.
    # Nothing exists at these paths; the verdict is policy only.
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/System/Volumes/Data/Users/mole-test-home-1814/src/app/node_modules'"
    [ "$status" -eq 0 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/System/Volumes/Data/private/tmp/mole-old-artifact'"
    [ "$status" -eq 0 ]

    # The volume's own System tree is not the directory the root calls /System.
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/System/Volumes/Data/System/Library/Caches/com.example' 2>&1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"critical system path"* ]]
}

@test "validate_path_for_deletion accepts CoreSimulator system cache children" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/Library/Developer/CoreSimulator/Caches/dyld'"
    [ "$status" -eq 0 ]
}

@test "validate_path_for_deletion allows Darwin C cache shards but rejects protected extension paths" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/private/var/folders/test/a/C/com.example.App/com.apple.metal'"
    [ "$status" -eq 0 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/Library/Extensions/com.example.driver/com.apple.metal' 2>&1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"critical system path"* ]]
}

@test "validate_path_for_deletion rejects endpoint-security agent var/folders caches" {
    # Central chokepoint: every safe_remove / safe_sudo_remove caller is covered,
    # not only the cleanup sweeps that pre-check the predicate.
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/private/var/folders/9d/abc/C/com.crowdstrike.falcon.App/com.apple.metalfe'"
    [ "$status" -eq 1 ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/PRIVATE/VAR/FOLDERS/9D/ABC/C/COM.CROWDSTRIKE.FALCON.APP/com.apple.metalfe'"
    [ "$status" -eq 1 ]

    # A normal app's Darwin cache shard stays deletable.
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/private/var/folders/9d/abc/C/com.example.App/com.apple.metalfe'"
    [ "$status" -eq 0 ]
}

@test "validate_path_for_deletion keeps licence caches under var/folders that should_protect_path protects" {
    # The /private allowlist used to return before should_protect_path, so the
    # Native Instruments, Avid and iLok cache containers it protects were
    # deletable in the /private/var/folders spelling the GPU cache sweep uses.
    local path=""
    for path in \
        '/private/var/folders/aa/bb/C/com.native-instruments.NativeAccess/com.apple.metal' \
        '/private/var/folders/aa/bb/C/com.avid.mediacomposer/com.apple.metalfe' \
        '/private/var/folders/aa/bb/C/com.paceap.eden.iLokLicenseManager/com.apple.gpuarchiver' \
        '/PRIVATE/VAR/FOLDERS/AA/BB/C/COM.NATIVE-INSTRUMENTS.NATIVEACCESS/com.apple.metal'; do
        run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$path'"
        [ "$status" -eq 1 ] || return 1
    done

    # Other apps' Darwin cache shards stay deletable.
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/private/var/folders/aa/bb/C/com.example.App/com.apple.metal'"
    [ "$status" -eq 0 ]
}

@test "validate_path_for_deletion rejects the active powerlog database family" {
    local db="/private/var/db/powerlog/Library/PerfPowerTelemetry/BackgroundProcessing/CurrentBackgroundProcessingDB.BGSQL"
    local path=""

    for path in "$db" "$db-wal" "$db-shm" "${db%/*}/./${db##*/}" "${db%/*}/currentbackgroundprocessingdb.bgsql"; do
        run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$path'"
        [ "$status" -eq 1 ] || return 1
    done

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '/private/var/db/powerlog/Library/PerfPowerTelemetry/BackgroundProcessing/ArchivedBackgroundProcessingDB.BGSQL'"
    [ "$status" -eq 0 ]
}

@test "validate_path_for_deletion rejects the live database of every power telemetry store" {
    local root="/private/var/db/powerlog/Library/PerfPowerTelemetry"
    local xcode_db="$root/XcodeOrganizer/CurrentXcodeOrganizerDB.XCSQL"
    local path=""

    # A user's operations.log showed the Xcode Organizer store removed as a
    # 7-day-old file; mtime never proves PerfPowerServices closed it.
    for path in "$xcode_db" "$xcode_db-wal" "$xcode_db-shm" \
        "$root/ExtendedPersistence/CurrentExtendedPersistenceDB.EPSQL" \
        "/private/var/db/powerlog/library/perfpowertelemetry/XcodeOrganizer/CurrentXcodeOrganizerDB.XCSQL"; do
        run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$path'"
        [ "$status" -eq 1 ] || {
            echo "accepted: $path"
            return 1
        }
    done

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$root/XcodeOrganizer/ArchivedXcodeOrganizerDB.XCSQL'"
    [ "$status" -eq 0 ]
}

@test "validate_path_for_deletion refuses a live SQLite database family (#1390)" {
    local db="$TEST_DIR/live-sqlite/Cache.db"
    mkdir -p "$(dirname "$db")"
    printf 'db' > "$db"
    printf 'wal' > "$db-wal"
    printf 'shm' > "$db-shm"

    for path in "$db" "$db-wal" "$db-shm"; do
        run env PROJECT_ROOT="$PROJECT_ROOT" path="$path" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 0; }
run_with_timeout() { shift; "$@"; }
validate_path_for_deletion "$path"
EOF
        [ "$status" -eq 1 ] || return 1
    done
}

@test "validate_path_for_deletion refuses an SQLite database held open by a process (#1390)" {
    local db="$TEST_DIR/open-sqlite/Cache.db"
    mkdir -p "$(dirname "$db")"
    printf 'db' > "$db"

    run env PROJECT_ROOT="$PROJECT_ROOT" db="$db" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 0; }
run_with_timeout() { shift; "$@"; }
validate_path_for_deletion "$db"
EOF

    [ "$status" -eq 1 ]
}

@test "validate_path_for_deletion allows an idle SQLite cache database (#1390)" {
    local db="$TEST_DIR/idle-sqlite/Cache.db"
    mkdir -p "$(dirname "$db")"
    printf 'db' > "$db"

    run env PROJECT_ROOT="$PROJECT_ROOT" db="$db" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
validate_path_for_deletion "$db"
EOF

    [ "$status" -eq 0 ]
}

@test "validate_path_for_deletion allows stale SQLite -shm files (#1439)" {
    local db="$TEST_DIR/stale-sqlite/Cache.db"
    mkdir -p "$(dirname "$db")"
    printf 'db' > "$db"
    printf 'shm' > "$db-shm"

    for path in "$db" "$db-shm"; do
        run env PROJECT_ROOT="$PROJECT_ROOT" path="$path" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
validate_path_for_deletion "$path"
EOF
        [ "$status" -eq 0 ] || return 1
    done
}

@test "validate_path_for_deletion refuses a SQLite cache directory when lsof is inconclusive (#1439)" {
    local cache_dir="$HOME/Library/Caches/com.example.UnknownSQLite"
    local db="$cache_dir/Cache.db"
    mkdir -p "$cache_dir"
    printf 'db' > "$db"
    printf 'shm' > "$db-shm"

    run env PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 1; }
run_with_timeout() { return 124; }
validation_rc=0
validate_path_for_deletion "$cache_dir" || validation_rc=$?
printf 'RC=%s\n' "$validation_rc"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == "RC=1" ]]
}

@test "validate_path_for_deletion checks every supported SQLite name inside a cache directory (#1439)" {
    local filename=""
    for filename in state.sqlite state.sqlite3 STATE.SQLITE .hidden.sqlite; do
        local cache_dir="$HOME/Library/Caches/com.example.${filename//[^A-Za-z0-9]/_}"
        mkdir -p "$cache_dir"
        printf 'db' > "$cache_dir/$filename"

        run env PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 0; }
run_with_timeout() { shift; "$@"; }
validate_path_for_deletion "$cache_dir"
EOF

        [ "$status" -eq 1 ] || return 1
    done
}

@test "SQLite cache directory guard isolates caller nullglob and failglob on Bash 3.2 (#1439)" {
    local cache_dir="$HOME/Library/Caches/com.example.EmptySQLite"
    mkdir -p "$cache_dir"

    run env PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
shopt -s nullglob failglob
validate_path_for_deletion "$cache_dir"
shopt -q nullglob
shopt -q failglob
EOF

    [ "$status" -eq 0 ]
}

@test "SQLite cache directory guard ignores and restores caller GLOBIGNORE (#1439)" {
    local cache_dir="$HOME/Library/Caches/com.example.GlobIgnoreSQLite"
    mkdir -p "$cache_dir"
    printf 'db' > "$cache_dir/state.db"

    run env PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 0; }
run_with_timeout() { shift; "$@"; }
export GLOBIGNORE='*.db'
validation_state=0
validate_path_for_deletion "$cache_dir" || validation_state=$?
# Every assertion exits explicitly. `set -e` does NOT abort a script bash reads
# from stdin, which is exactly how this heredoc is fed, so a bare `[[ ... ]]`
# here is decorative: it fails, execution continues, and the test still passes.
[[ $validation_state -eq 1 ]] || exit 1
[[ "$GLOBIGNORE" == '*.db' ]] || exit 1
[[ "$(declare -p GLOBIGNORE)" == 'declare -x GLOBIGNORE='* ]] || exit 1
shopt -q dotglob || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "SQLite cache directory guard probes each database family once (#1439)" {
    local cache_dir="$HOME/Library/Caches/com.example.OneSQLiteFamily"
    local db="$cache_dir/Cache.db"
    mkdir -p "$cache_dir"
    printf 'db' > "$db"
    printf 'wal' > "$db-wal"
    printf 'shm' > "$db-shm"

    run env PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
# Counted through a file, not a variable: the probe reads lsof's stdout, so it
# runs inside a command substitution and a subshell counter never comes back.
lsof_log=$(mktemp)
lsof() { printf 'call\n' >> "$lsof_log"; return 1; }
run_with_timeout() { shift; "$@"; }
guard_state=0
_mole_should_refuse_live_user_cache_path "$cache_dir" || guard_state=$?
[[ $guard_state -eq 1 ]] || exit 1
# One call for the whole Cache.db / -wal / -shm family. If family dedup breaks,
# each member is probed as its own family and this becomes 3.
lsof_calls=$(wc -l < "$lsof_log" | tr -d ' ')
rm -f "$lsof_log"
[[ $lsof_calls -eq 1 ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "validate_path_for_deletion requires complete lsof visibility for incomplete downloads (#1471)" {
    local partial="$HOME/Downloads/session.crdownload"
    mkdir -p "$(dirname "$partial")"
    printf 'partial\n' > "$partial"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" partial="$partial" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
trace_file=$(mktemp)
lsof() {
    case " $* " in
        *" -p 1 "*) printf 'visibility\n' >> "$trace_file"; return 1 ;;
        *) printf 'target\n' >> "$trace_file"; return 1 ;;
    esac
}
run_with_timeout() { shift; "$@"; }
validation_rc=0
validate_path_for_deletion "$partial" || validation_rc=$?
printf 'RC=%s TRACE=%s\n' "$validation_rc" "$(tr '\n' ',' < "$trace_file")"
command rm -f "$trace_file"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 TRACE=visibility,"* ]]
}

@test "validate_path_for_deletion gates Homebrew partial downloads on lsof too (#1594)" {
    local partial="$HOME/Library/Caches/Homebrew/downloads/abc123--Some App.dmg.incomplete"
    mkdir -p "$(dirname "$partial")"
    printf 'partial\n' > "$partial"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" partial="$partial" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
trace_file=$(mktemp)
lsof() {
    case " $* " in
        *" -p 1 "*) printf 'visibility\n' >> "$trace_file"; return 1 ;;
        *) printf 'target\n' >> "$trace_file"; return 1 ;;
    esac
}
run_with_timeout() { shift; "$@"; }
validation_rc=0
validate_path_for_deletion "$partial" || validation_rc=$?
printf 'RC=%s TRACE=%s\n' "$validation_rc" "$(tr '\n' ',' < "$trace_file")"
command rm -f "$trace_file"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 TRACE=visibility,"* ]]
}

@test "a finished Homebrew download is not treated as a partial (#1594)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
brew="$HOME/Library/Caches/Homebrew/downloads"
# The gate covers in-flight transfers only; a completed artifact and a nested
# path stay ordinary cache so the sweep keeps reclaiming them.
_mole_is_incomplete_download_path "$brew/abc--App.dmg.incomplete" && echo "INCOMPLETE:yes"
_mole_is_incomplete_download_path "$brew/abc--App.dmg" || echo "FINISHED:no"
_mole_is_incomplete_download_path "$brew/nested/abc--App.dmg.incomplete" || echo "NESTED:no"
_mole_is_incomplete_download_path "$HOME/Downloads/pending.crdownload" && echo "BROWSER:yes"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"INCOMPLETE:yes"* ]] || return 1
    [[ "$output" == *"FINISHED:no"* ]] || return 1
    [[ "$output" == *"NESTED:no"* ]] || return 1
    [[ "$output" == *"BROWSER:yes"* ]]
}

@test "electron-updater partial download matcher covers only pending temp files" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
caches="$HOME/Library/Caches"
_mole_is_incomplete_download_path "$caches/orca-updater/pending/temp-Orca-1.4.310-arm64-mac.zip" && echo "TEMP:yes"
_mole_is_incomplete_download_path "$caches/orca-updater/pending/0-temp-Orca-1.4.310-arm64-mac.zip" && echo "NUMBERED:yes"
_mole_is_incomplete_download_path "$caches/orca-updater/pending/Orca-1.4.310-arm64-mac.zip" || echo "FINISHED:no"
_mole_is_incomplete_download_path "$caches/orca-updater/pending/update-info.json" || echo "META:no"
_mole_is_incomplete_download_path "$caches/orca-updater/update.zip" || echo "CACHED:no"
_mole_is_incomplete_download_path "$caches/orca-updater/pending/nested/temp-Orca.zip" || echo "NESTED:no"
_mole_is_incomplete_download_path "$caches/-updater/pending/temp-Orca.zip" || echo "BARE:no"
_mole_is_incomplete_download_path "$caches/orca-updater/pending/foo-temp-Orca.zip" || echo "NONNUMERIC:no"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"TEMP:yes"* ]] || return 1
    [[ "$output" == *"NUMBERED:yes"* ]] || return 1
    [[ "$output" == *"FINISHED:no"* ]] || return 1
    [[ "$output" == *"META:no"* ]] || return 1
    [[ "$output" == *"CACHED:no"* ]] || return 1
    [[ "$output" == *"NESTED:no"* ]] || return 1
    [[ "$output" == *"BARE:no"* ]] || return 1
    [[ "$output" == *"NONNUMERIC:no"* ]]
}

@test "validate_path_for_deletion gates electron-updater cache dirs with active temp downloads on lsof" {
    local updater_dir="$HOME/Library/Caches/orca-updater"
    local pending_dir="$updater_dir/pending"
    local partial="$pending_dir/temp-Orca-1.4.310-arm64-mac.zip"
    mkdir -p "$pending_dir"
    printf 'partial\n' > "$partial"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        updater_dir="$updater_dir" pending_dir="$pending_dir" partial="$partial" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
trace_file=$(mktemp)
run_with_timeout() { shift; "$@"; }

# Active open handle keeps the updater root, pending/, and the temp file itself.
lsof() {
    case " $* " in
        *" -p 1 "*) printf 'p1\nu0\n'; return 0 ;;
        *) printf 'target\n' >> "$trace_file"; printf 'n%s\n' "$partial"; return 0 ;;
    esac
}
rc_root=0; validate_path_for_deletion "$updater_dir" || rc_root=$?
rc_pending=0; validate_path_for_deletion "$pending_dir" || rc_pending=$?
rc_file=0; validate_path_for_deletion "$partial" || rc_file=$?
printf 'OPEN=%s,%s,%s REASON=%s\n' "$rc_root" "$rc_pending" "$rc_file" "$_MOLE_VALIDATION_REASON"

# Unknown lsof visibility fails closed on the directory too.
_MOLE_COMPLETE_LSOF_MODE=""
lsof() {
    case " $* " in
        *" -p 1 "*) return 1 ;;
        *) return 1 ;;
    esac
}
rc_unknown=0; validate_path_for_deletion "$updater_dir" || rc_unknown=$?
printf 'UNKNOWN=%s\n' "$rc_unknown"

# Conclusively idle leftover temp file stays cleanable.
_MOLE_COMPLETE_LSOF_MODE=""
lsof() {
    case " $* " in
        *" -p 1 "*) printf 'p1\nu0\n'; return 0 ;;
        *) return 1 ;;
    esac
}
rc_idle=0; validate_path_for_deletion "$updater_dir" || rc_idle=$?
printf 'IDLE=%s\n' "$rc_idle"

# Completed updater cache (no temp-* file) needs no lsof probe at all.
command rm -f "$partial"
printf 'done\n' > "$pending_dir/Orca-1.4.310-arm64-mac.zip"
: > "$trace_file"
_MOLE_COMPLETE_LSOF_MODE=""
lsof() { printf 'called\n' >> "$trace_file"; return 1; }
rc_done=0; validate_path_for_deletion "$updater_dir" || rc_done=$?
printf 'DONE=%s LSOF=%s\n' "$rc_done" "$(cat "$trace_file")"
command rm -f "$trace_file"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"OPEN=1,1,1 REASON=active or unknown download"* ]] || return 1
    [[ "$output" == *"UNKNOWN=1"* ]] || return 1
    [[ "$output" == *"IDLE=0"* ]] || return 1
    [[ "$output" == *"DONE=0 LSOF="* && "$output" != *"LSOF=called"* ]]
}

@test "safe_remove keeps an electron-updater cache dir when a temp download starts during sizing" {
    local updater_dir="$HOME/Library/Caches/orca-updater"
    local pending_dir="$updater_dir/pending"
    local partial="$pending_dir/temp-Orca-1.4.310-arm64-mac.zip"
    mkdir -p "$pending_dir"
    printf 'cached\n' > "$updater_dir/update.zip"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        updater_dir="$updater_dir" partial="$partial" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
run_with_timeout() { shift; "$@"; }
oplog_enabled() { return 0; }
log_operation() { printf 'OPLOG=%s|%s|%s\n' "$2" "$3" "$4"; }
lsof() {
    case " $* " in
        *" -p 1 "*) printf 'p1\nu0\n'; return 0 ;;
        *) printf 'n%s\n' "$partial"; return 0 ;;
    esac
}
# Download starts only while safe_remove is measuring the directory, after
# initial validate_path_for_deletion already passed.
get_path_size_kb() {
    printf 'in-flight\n' > "$partial"
    printf '4096\n'
}
rc=0
safe_remove "$updater_dir" true || rc=$?
printf 'RC=%s EXISTS=%s\n' "$rc" "$([[ -f "$partial" ]] && echo yes || echo no)"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=1 EXISTS=yes"* ]] || return 1
    [[ "$output" == *"OPLOG=SKIPPED|$updater_dir|active or unknown download"* ]] || return 1
    [[ -f "$partial" ]]
}

@test "complete lsof mode accepts only a root-owned pid 1 record (#1471)" {
    local record_state
    for record_state in root nonroot; do
        run env PROJECT_ROOT="$PROJECT_ROOT" record_state="$record_state" \
            /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
lsof() {
    printf 'p1\n'
    if [[ "$record_state" == "root" ]]; then
        printf 'u0\n'
    else
        printf 'u501\n'
    fi
}
run_with_timeout() { shift; "$@"; }
mode_rc=0
_mole_complete_lsof_mode || mode_rc=$?
printf 'RECORD=%s RC=%s MODE=%s\n' "$record_state" "$mode_rc" \
    "${_MOLE_COMPLETE_LSOF_MODE:-unset}"
EOF

        [ "$status" -eq 0 ] || return 1
        if [[ "$record_state" == "root" ]]; then
            [[ "$output" == *"RECORD=root RC=0 MODE=direct"* ]] || return 1
        else
            [[ "$output" == *"RECORD=nonroot RC=2 MODE=unknown"* ]] || return 1
        fi
    done
}

@test "validate_path_for_deletion distinguishes idle and active incomplete downloads (#1471)" {
    local partial="$HOME/Downloads/session.part"
    mkdir -p "$(dirname "$partial")"
    printf 'partial\n' > "$partial"

    local lsof_state
    for lsof_state in idle active; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" partial="$partial" \
            lsof_state="$lsof_state" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() {
    [[ "$lsof_state" == "active" ]] && printf 'n%s\n' "$partial"
    [[ "$lsof_state" == "active" ]]
}
run_with_timeout() { shift; "$@"; }
validation_rc=0
validate_path_for_deletion "$partial" || validation_rc=$?
printf 'STATE=%s RC=%s\n' "$lsof_state" "$validation_rc"
EOF

        [ "$status" -eq 0 ] || return 1
        if [[ "$lsof_state" == "idle" ]]; then
            [[ "$output" == *"STATE=idle RC=0"* ]] || return 1
        else
            [[ "$output" == *"STATE=active RC=1"* ]] || return 1
        fi
    done
}

@test "incomplete-download lsof diagnostics are unknown, never idle (#1471)" {
    local partial="$HOME/Downloads/session.crdownload"
    mkdir -p "$(dirname "$partial")"
    printf 'partial\n' > "$partial"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" partial="$partial" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() {
    printf 'lsof: cannot stat requested path\n' >&2
    return 1
}
run_with_timeout() { shift; "$@"; }
open_state=0
_mole_paths_have_open_handle "$partial" || open_state=$?
printf 'STATE=%s\n' "$open_state"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"STATE=2"* ]] || return 1
}

@test "a stuck bundle identifier read times out and counts as unreadable" {
    # The owner-process probe also runs at the final deletion step, so an
    # unbounded plutil on a dataless ~/Applications bundle would hang the
    # clean. A timed-out read must land on the same "unreadable" answer that
    # callers already treat as busy.
    local bundle="$HOME/Applications/Stuck.app"
    local stub_dir="$HOME/stuck-plutil-bin"
    mkdir -p "$bundle/Contents" "$stub_dir"
    printf '#!/bin/bash\nsleep 30\n' > "$stub_dir/plutil"
    chmod +x "$stub_dir/plutil"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" bundle="$bundle" \
        PATH="$stub_dir:$PATH" MOLE_TIMEOUT_QUICK_DETECT_SEC=1 \
        /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
started=$SECONDS
rc=0
_mole_app_bundle_identifier "$bundle" || rc=$?
printf 'RC=%s ID=[%s] ELAPSED=%s\n' "$rc" "$_MOLE_APP_BUNDLE_ID" "$((SECONDS - started))"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=1 ID=[]"* ]] || { echo "$output"; return 1; }
    local elapsed="${output##*ELAPSED=}"
    [[ "$elapsed" -lt 10 ]] || { echo "$output"; return 1; }
}

@test "the debug flag never changes an open-handle verdict (#1439)" {
    # The probe folds lsof stderr into the buffer whose emptiness is what makes
    # rc=1 mean "conclusively idle". run_with_timeout traces to that same stream
    # under MO_DEBUG=1, so --debug left the buffer never empty and downgraded
    # every probe to "could not tell". Measured before the fix: 10 of 25 real
    # cache databases flipped from cleanable to kept, which means the flag meant
    # to explain a run was quietly changing it. The stub below reproduces the
    # trace on purpose; a stub that swallows it cannot see this class at all.
    local idle="$HOME/Library/Caches/example.idle/Cache.db"
    mkdir -p "$(dirname "$idle")"
    printf 'idle\n' > "$idle"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" idle="$idle" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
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
_mole_paths_have_open_handle "$idle" || quiet=$?
export MO_DEBUG=1
loud=0
_mole_paths_have_open_handle "$idle" || loud=$?
printf 'QUIET=%s LOUD=%s\n' "$quiet" "$loud"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"QUIET=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LOUD=1"* ]] || { echo "$output"; return 1; }
}

@test "safe_remove rechecks incomplete downloads at the final deletion boundary (#1471)" {
    local partial="$HOME/Downloads/session.part"
    mkdir -p "$(dirname "$partial")"
    printf 'partial\n' > "$partial"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" partial="$partial" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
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
get_path_size_kb() {
    printf 'SIZE\n' >> "$trace_file"
    printf 'sized\n' > "$size_marker"
    printf '1\n'
}
oplog_enabled() { return 0; }
rm() { printf 'UNEXPECTED_REMOVE:%s\n' "$*"; return 99; }
remove_rc=0
safe_remove "$partial" true || remove_rc=$?
printf 'RC=%s EXISTS=%s ORDER=%s\n' "$remove_rc" \
    "$(test -f "$partial" && echo yes || echo no)" "$(tr '\n' ',' < "$trace_file")"
command rm -f "$trace_file" "$size_marker"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 EXISTS=yes ORDER=LSOF:idle,SIZE,LSOF:live,"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]] || return 1
}

@test "safe_remove dry-run rechecks incomplete downloads after sizing (#1471)" {
    local partial="$HOME/Downloads/session.download"
    mkdir -p "$(dirname "$partial")"
    printf 'partial\n' > "$partial"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" partial="$partial" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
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
get_path_size_kb() {
    printf 'SIZE\n' >> "$trace_file"
    printf 'sized\n' > "$size_marker"
    printf '1\n'
}
record_dry_run_cleanup_target() { printf 'UNEXPECTED_REGISTER:%s\n' "$1"; }
MOLE_DRY_RUN=1
remove_rc=0
safe_remove "$partial" true || remove_rc=$?
printf 'RC=%s EXISTS=%s ORDER=%s\n' "$remove_rc" \
    "$(test -f "$partial" && echo yes || echo no)" "$(tr '\n' ',' < "$trace_file")"
command rm -f "$trace_file" "$size_marker"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 EXISTS=yes ORDER=LSOF:idle,SIZE,LSOF:live,"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REGISTER"* ]] || return 1
}

@test "safe_remove rechecks non-cache SQLite files at the final deletion boundary (#1471)" {
    local database="$TEST_DIR/state.sqlite"
    printf 'db\n' > "$database"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" database="$database" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
trace_file=$(mktemp)
size_marker=$(mktemp)
command rm -f "$size_marker"
lsof() {
    printf 'LSOF:%s\n' "$(test -f "$size_marker" && echo live || echo idle)" >> "$trace_file"
    if [[ -f "$size_marker" ]]; then
        printf 'n%s\n' "$database"
        return 0
    fi
    return 1
}
run_with_timeout() { shift; "$@"; }
get_path_size_kb() {
    printf 'SIZE\n' >> "$trace_file"
    printf 'sized\n' > "$size_marker"
    printf '1\n'
}
oplog_enabled() { return 0; }
rm() { printf 'UNEXPECTED_REMOVE:%s\n' "$*"; return 99; }
remove_rc=0
safe_remove "$database" true || remove_rc=$?
printf 'RC=%s EXISTS=%s ORDER=%s\n' "$remove_rc" \
    "$(test -f "$database" && echo yes || echo no)" "$(tr '\n' ',' < "$trace_file")"
command rm -f "$trace_file" "$size_marker"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 EXISTS=yes ORDER=LSOF:idle,SIZE,LSOF:live,"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]] || return 1
}

@test "safe_remove binds an incomplete download identity around the final lsof probe (#1471)" {
    local partial="$HOME/Downloads/replaced.part"
    mkdir -p "$(dirname "$partial")"
    printf 'original\n' > "$partial"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" partial="$partial" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
probe_count_file=$(mktemp)
rm_calls=$(mktemp)
: > "$probe_count_file"
: > "$rm_calls"
lsof() {
    printf 'call\n' >> "$probe_count_file"
    probe_count=$(wc -l < "$probe_count_file" | tr -d ' ')
    if [[ $probe_count -eq 2 ]]; then
        mv "$partial" "$partial-original"
        printf 'replacement\n' > "$partial"
    fi
    return 1
}
run_with_timeout() { shift; "$@"; }
oplog_enabled() { return 1; }
rm() { printf 'call\n' >> "$rm_calls"; return 99; }
remove_rc=0
safe_remove "$partial" true || remove_rc=$?
printf 'RC=%s NEW=%s OLD=%s CALLS=%s RM_CALLS=%s\n' "$remove_rc" \
    "$(cat "$partial")" "$(cat "$partial-original")" \
    "$(wc -l < "$probe_count_file" | tr -d ' ')" \
    "$(wc -l < "$rm_calls" | tr -d ' ')"
command rm -f "$probe_count_file" "$rm_calls"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 NEW=replacement OLD=original CALLS=2 RM_CALLS=0"* ]] || return 1
}

@test "safe_remove binds a SQLite identity around the final lsof probe (#1471)" {
    local database="$TEST_DIR/replaced.sqlite"
    printf 'original\n' > "$database"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" database="$database" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
probe_count_file=$(mktemp)
rm_calls=$(mktemp)
: > "$probe_count_file"
: > "$rm_calls"
lsof() {
    printf 'call\n' >> "$probe_count_file"
    probe_count=$(wc -l < "$probe_count_file" | tr -d ' ')
    if [[ $probe_count -eq 2 ]]; then
        mv "$database" "$database-original"
        printf 'replacement\n' > "$database"
    fi
    return 1
}
run_with_timeout() { shift; "$@"; }
oplog_enabled() { return 1; }
rm() { printf 'call\n' >> "$rm_calls"; return 99; }
remove_rc=0
safe_remove "$database" true || remove_rc=$?
printf 'RC=%s NEW=%s OLD=%s CALLS=%s RM_CALLS=%s\n' "$remove_rc" \
    "$(cat "$database")" "$(cat "$database-original")" \
    "$(wc -l < "$probe_count_file" | tr -d ' ')" \
    "$(wc -l < "$rm_calls" | tr -d ' ')"
command rm -f "$probe_count_file" "$rm_calls"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 NEW=replacement OLD=original CALLS=2 RM_CALLS=0"* ]] || return 1
}

@test "safe_remove deletes conclusively idle exact-handle targets (#1471)" {
    local partial="$HOME/Downloads/idle.crdownload"
    local database="$TEST_DIR/idle.sqlite3"
    mkdir -p "$(dirname "$partial")"
    printf 'partial\n' > "$partial"
    printf 'db\n' > "$database"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" partial="$partial" database="$database" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
oplog_enabled() { return 1; }
safe_remove "$partial" true
safe_remove "$database" true
printf 'PARTIAL=%s DATABASE=%s\n' \
    "$(test -e "$partial" && echo present || echo removed)" \
    "$(test -e "$database" && echo present || echo removed)"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"PARTIAL=removed DATABASE=removed"* ]] || return 1
}

@test "validate_path_for_deletion refuses open descendants in app and group container caches (#1471)" {
    local app_cache="$HOME/Library/Containers/com.example.Editor/Data/Library/Caches/LiveState"
    local group_cache="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/History"
    mkdir -p "$app_cache/nested" "$group_cache/segments/current"
    printf 'state\n' > "$app_cache/nested/session.json"
    printf 'event\n' > "$group_cache/segments/current/events.jsonl"

    local path
    for path in "$app_cache" "$group_cache"; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" path="$path" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() {
    [[ "$*" == *"+D $path"* ]] || return 2
    printf 'p901\nf5\nn%s/nested/open.jsonl\n' "$path"
    return 0
}
run_with_timeout() { shift; "$@"; }
validate_path_for_deletion "$path"
EOF
        [ "$status" -eq 1 ] || return 1
    done
}

@test "container cache handle probe is bounded and fails closed on uncertain results (#1471)" {
    local cache_dir="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/History"
    mkdir -p "$cache_dir/segments"
    printf 'event\n' > "$cache_dir/segments/events.jsonl"

    local probe_rc
    for probe_rc in 2 124; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" probe_rc="$probe_rc" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return "$probe_rc"; }
run_with_timeout() {
    [[ "$1" == "$MOLE_TIMEOUT_QUICK_DETECT_SEC" ]] || return 99
    shift
    "$@"
}
validation_rc=0
validate_path_for_deletion "$cache_dir" || validation_rc=$?
printf 'PROBE=%s RC=%s\n' "$probe_rc" "$validation_rc"
EOF
        [ "$status" -eq 0 ] || return 1
        [[ "$output" == *"PROBE=$probe_rc RC=1"* ]] || return 1
    done

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
PATH=/bin
validate_path_for_deletion "$cache_dir"
EOF
    [ "$status" -eq 1 ] || return 1

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
unset -f run_with_timeout
validate_path_for_deletion "$cache_dir"
EOF
    [ "$status" -eq 1 ] || return 1

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() {
    printf 'lsof: WARNING: cannot stat a descendant\n' >&2
    return 1
}
run_with_timeout() { shift; "$@"; }
validate_path_for_deletion "$cache_dir"
EOF
    [ "$status" -eq 1 ] || return 1

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { printf 'UNEXPECTED_LSOF\n'; return 0; }
run_with_timeout() { printf 'UNEXPECTED_TIMEOUT\n'; return 0; }
_MOLE_CONTAINER_CACHE_PROBE_DEADLINE=$SECONDS
validate_path_for_deletion "$cache_dir"
EOF
    [ "$status" -eq 1 ] || return 1
    [[ "$output" != *"UNEXPECTED_"* ]] || return 1
}

@test "container cache probe accepts fractional cumulative timeout overrides (#1471)" {
    local cache_dir="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/Fractional"
    local lsof_trace="$HOME/fractional-lsof-trace"
    mkdir -p "$cache_dir"
    printf 'idle\n' > "$cache_dir/state.json"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" \
        lsof_trace="$lsof_trace" MOLE_TIMEOUT_MEDIUM_PROBE_SEC=2.5 \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { printf 'call\n' >> "$lsof_trace"; return 1; }
run_with_timeout() { shift; "$@"; }
_MOLE_CONTAINER_CACHE_PROBE_DEADLINE=""
validate_path_for_deletion "$cache_dir"
printf 'DEADLINE=%s\n' "$_MOLE_CONTAINER_CACHE_PROBE_DEADLINE"
EOF

    [ "$status" -eq 0 ] || return 1
    [ "$(wc -l < "$lsof_trace" | tr -d ' ')" -eq 1 ] || return 1
    local deadline="${output##*DEADLINE=}"
    [[ "$deadline" =~ ^[0-9]+$ ]] || return 1
}

@test "safe_remove preserves an interrupted container probe and stops later deletes (#1471)" {
    local cache_root="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches"
    local first="$cache_root/First"
    local second="$cache_root/Second"
    mkdir -p "$first" "$second"
    printf 'first\n' > "$first/state.json"
    printf 'second\n' > "$second/state.json"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" first="$first" second="$second" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof_trace=$(mktemp)
lsof() { printf 'call\n' >> "$lsof_trace"; return 130; }
run_with_timeout() { shift; "$@"; }
rm() { printf 'UNEXPECTED_REMOVE:%s\n' "$*"; return 99; }
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
first_rc=0
safe_remove "$first" true 1 || first_rc=$?
second_rc=0
safe_remove "$second" true 1 || second_rc=$?
lsof_calls=$(wc -l < "$lsof_trace" | tr -d ' ')
command rm -f "$lsof_trace"
printf 'FIRST_RC=%s SECOND_RC=%s CANCEL=%s LSOF=%s FIRST=%s SECOND=%s\n' \
    "$first_rc" "$second_rc" "$MOLE_CLEAN_CANCEL_STATUS" "$lsof_calls" \
    "$(test -d "$first" && echo yes || echo no)" \
    "$(test -d "$second" && echo yes || echo no)"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"FIRST_RC=130 SECOND_RC=130 CANCEL=130 LSOF=1 FIRST=yes SECOND=yes"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]] || return 1
}

@test "container cache probe refuses a path replaced during lsof (#1471)" {
    local cache_dir="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/Race"
    mkdir -p "$cache_dir"
    printf 'old\n' > "$cache_dir/state.json"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() {
    mv "$cache_dir" "$cache_dir-old"
    mkdir -p "$cache_dir"
    printf 'new-live\n' > "$cache_dir/events.jsonl"
    return 1
}
run_with_timeout() { shift; "$@"; }
remove_rc=0
safe_remove "$cache_dir" true 1 || remove_rc=$?
printf 'RC=%s NEW=%s OLD=%s\n' "$remove_rc" \
    "$(test -f "$cache_dir/events.jsonl" && echo yes || echo no)" \
    "$(test -f "$cache_dir-old/state.json" && echo yes || echo no)"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 NEW=yes OLD=yes"* ]] || return 1
}

@test "validate_path_for_deletion allows a conclusively idle container cache (#1471)" {
    local cache_dir="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/Idle"
    mkdir -p "$cache_dir"
    printf 'idle\n' > "$cache_dir/state.json"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof() { return 1; }
run_with_timeout() { shift; "$@"; }
validate_path_for_deletion "$cache_dir"
EOF

    [ "$status" -eq 0 ] || return 1
}

@test "container cache probe fails closed when lsof cannot see root processes (#1471)" {
    local cache_dir="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/InvisibleHelper"
    mkdir -p "$cache_dir"
    printf 'active\n' > "$cache_dir/events.jsonl"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
trace_file=$(mktemp)
lsof() {
    case " $* " in
        *" -p 1 "*)
            printf 'visibility\n' >> "$trace_file"
            return 1
            ;;
        *)
            printf 'target\n' >> "$trace_file"
            return 1
            ;;
    esac
}
run_with_timeout() { shift; "$@"; }
probe_rc=0
validate_path_for_deletion "$cache_dir" || probe_rc=$?
printf 'RC=%s TRACE=%s\n' "$probe_rc" "$(tr '\n' ',' < "$trace_file")"
command rm -f "$trace_file"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 TRACE=visibility,"* ]] || return 1
}

@test "container cache probe uses only an already-authorized sudo lsof fallback (#1471)" {
    local cache_dir="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/PrivilegedHelper"
    mkdir -p "$cache_dir"
    printf 'idle\n' > "$cache_dir/state.json"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
MOLE_TEST_MODE=0
MOLE_TEST_NO_AUTH=0
_mole_user_cache_owner_process_state() { return 1; }
trace_file=$(mktemp)
lsof() {
    printf 'direct:%s\n' "$*" >> "$trace_file"
    return 1
}
sudo() {
    printf 'sudo:%s\n' "$*" >> "$trace_file"
    case " $* " in
        *" -p 1 "*)
            printf 'p1\nu0\n'
            return 0
            ;;
        *" +D $cache_dir "*) return 1 ;;
        *) return 2 ;;
    esac
}
run_with_timeout() { shift; "$@"; }
probe_rc=0
validate_path_for_deletion "$cache_dir" || probe_rc=$?
printf 'RC=%s MODE=%s TRACE=%s\n' "$probe_rc" "$_MOLE_COMPLETE_LSOF_MODE" \
    "$(tr '\n' ',' < "$trace_file")"
command rm -f "$trace_file"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=0 MODE=sudo"* ]] || return 1
    [[ "$output" == *"direct:-F pu -p 1"* ]] || return 1
    [[ "$output" == *"sudo:-n lsof -F pu -p 1"* ]] || return 1
    [[ "$output" == *"sudo:-n lsof -F pfn +D $cache_dir"* ]] || return 1
}

@test "container cache probe budget stops later recursive lsof calls fail closed (#1471)" {
    local cache_root="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches"
    mkdir -p "$cache_root/First" "$cache_root/Second" "$cache_root/Third"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_root="$cache_root" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
timeout_calls=$(mktemp)
lsof_calls=$(mktemp)
_mole_timeout_with_deadline() {
    printf 'call\n' >> "$timeout_calls"
    call_count=$(wc -l < "$timeout_calls" | tr -d ' ')
    [[ $call_count -eq 1 ]] || return 124
    printf '2\n'
}
lsof() {
    printf 'call\n' >> "$lsof_calls"
    return 1
}
run_with_timeout() { shift; "$@"; }
_MOLE_CONTAINER_CACHE_PROBE_DEADLINE=""

states=""
for item in "$cache_root/First" "$cache_root/Second" "$cache_root/Third"; do
    state=0
    validate_path_for_deletion "$item" || state=$?
    states="${states}${state}"
done
lsof_count=$(wc -l < "$lsof_calls" | tr -d ' ')
command rm -f "$timeout_calls" "$lsof_calls"
printf 'STATES=%s LSOF_CALLS=%s\n' "$states" "$lsof_count"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"STATES=011 LSOF_CALLS=1"* ]] || return 1
}

@test "container cache guard detects a real open descendant through bounded lsof (#1471)" {
    [[ -x /usr/sbin/lsof ]] || skip "lsof is unavailable"
    local cache_dir="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/RealHandle"
    local live_file="$cache_dir/segments/events.jsonl"
    mkdir -p "${live_file%/*}"
    printf 'event\n' > "$live_file"

    mkdir -p "$BATS_TEST_TMPDIR/probe"
    ln -s /usr/sbin/lsof "$BATS_TEST_TMPDIR/probe/lsof"
    exec 9> "$live_file"
    run env PATH="$BATS_TEST_TMPDIR/probe:$PATH" HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
validate_path_for_deletion "$cache_dir"
EOF
    exec 9>&-

    [ "$status" -eq 1 ] || return 1
    run env PATH="$BATS_TEST_TMPDIR/probe:$PATH" HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
validate_path_for_deletion "$cache_dir"
EOF
    [ "$status" -eq 0 ] || return 1
}

@test "safe_remove rechecks container handles at the final deletion boundary (#1471)" {
    local cache_dir="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/History"
    mkdir -p "$cache_dir/segments"
    printf 'event\n' > "$cache_dir/segments/events.jsonl"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$cache_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_MOLE_COMPLETE_LSOF_MODE=direct
lsof_calls=$(mktemp)
rm_calls=$(mktemp)
size_marker=$(mktemp)
order_trace=$(mktemp)
command rm -f "$size_marker"
lsof() {
    printf 'call\n' >> "$lsof_calls"
    printf 'LSOF\n' >> "$order_trace"
    [[ -f "$size_marker" ]] || return 2
    printf 'p901\nf5\nn%s/segments/events.jsonl\n' "$TARGET_DIR"
    return 0
}
run_with_timeout() { shift; "$@"; }
get_path_size_kb() {
    printf 'SIZE\n' >> "$order_trace"
    printf 'sized\n' > "$size_marker"
    printf '1\n'
}
oplog_enabled() { return 0; }
rm() { printf 'call\n' >> "$rm_calls"; return 99; }

remove_rc=0
safe_remove "$TARGET_DIR" true || remove_rc=$?
lsof_call_count=$(wc -l < "$lsof_calls" | tr -d ' ')
rm_call_count=$(wc -l < "$rm_calls" | tr -d ' ')
order=$(tr '\n' ',' < "$order_trace")
command rm -f "$lsof_calls" "$rm_calls" "$size_marker" "$order_trace"
printf 'RC=%s LSOF_CALLS=%s EXISTS=%s RM_CALLS=%s ORDER=%s\n' \
    "$remove_rc" "$lsof_call_count" "$(test -d "$TARGET_DIR" && echo yes || echo no)" \
    "$rm_call_count" "$order"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 LSOF_CALLS=1 EXISTS=yes RM_CALLS=0 ORDER=SIZE,LSOF,"* ]] || return 1
}

@test "should_protect_path applies high-risk cleanup denylist" {
    run /bin/bash -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        should_protect_path '$HOME/Library/Caches/ms-playwright/chromium-123'
        should_protect_path '$HOME/Library/Caches/camoufox' || exit 1
        should_protect_path '$HOME/Library/Caches/camoufox/Camoufox.app' || exit 1
        should_protect_path '$HOME/Library/Caches/Cypress' || exit 1
        should_protect_path '$HOME/Library/Caches/Cypress/13.6.0/Cypress.app' || exit 1
        should_protect_path '$HOME/.cache/puppeteer' || exit 1
        should_protect_path '$HOME/.cache/puppeteer/chrome-headless-shell/mac_arm-156.0.8078.47/chrome-headless-shell' || exit 1
        should_protect_path '$HOME/Library/Caches/Coursier' || exit 1
        should_protect_path '$HOME/Library/Caches/Coursier/arc/https/github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13%252B9/OpenJDK21U-jdk_aarch64_mac_hotspot_21.0.13_9.tar.gz/jdk-21.0.13+9/Contents/Home/bin/java' || exit 1
        should_protect_path '$HOME/Library/Caches/Coursier/v1/https/repo1.maven.org/maven2/org/scala-lang/scala-library/2.13.16/scala-library-2.13.16.jar' || exit 1
        should_protect_path '$HOME/Library/Caches/cua-driver' || exit 1
        should_protect_path '$HOME/Library/Caches/cua-driver/cua-driver.sock' || exit 1
        should_protect_path '$HOME/Library/Caches/cua-driver/cua-driver.pid' || exit 1
        should_protect_path '$HOME/Library/Caches/org.Zellij-Contributors.Zellij' || exit 1
        should_protect_path '$HOME/Library/Caches/org.Zellij-Contributors.Zellij/contract_version_1/session_info/k7x2/session-layout.kdl' || exit 1
        should_protect_path '$HOME/Library/Caches/org.Zellij-Contributors.Zellij/permissions.kdl' || exit 1
        should_protect_path '$HOME/Library/Caches/docker-secrets-engine' || exit 1
        should_protect_path '$HOME/Library/Caches/docker-secrets-engine/engine.sock' || exit 1
        should_protect_path '$HOME/Library/Caches/docker-secrets-engine/daemon.sock' || exit 1
        should_protect_path '$HOME/Library/Caches/com.apple.homed/state'
        should_protect_path '$HOME/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite'
        should_protect_path '$HOME/Library/Preferences/com.paceap.eden.iLokLicenseManager.plist'
        should_protect_path '/private/var/folders/aa/bb/C/com.native-instruments.NativeAccess/license'
        should_protect_path '/Library/Audio/Plug-Ins/VST3/Example.vst3'
        should_protect_data 'com.native-instruments.NativeAccess'
        ! should_protect_path '$HOME/Library/Application Support/Example/Cache/item'
    "
    [ "$status" -eq 0 ]
}

@test "should_protect_path keeps Playwright MCP profiles but lets their cache leaves go" {
    run /bin/bash -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        mcp='$HOME/Library/Caches/ms-playwright-mcp'
        should_protect_path \"\$mcp\" || exit 1
        should_protect_path \"\$mcp/mcp-chrome-1a2b3c4\" || exit 2
        should_protect_path \"\$mcp/mcp-chrome-1a2b3c4/Default/Cookies\" || exit 3
        should_protect_path \"\$mcp/mcp-chrome-1a2b3c4/Default/Local Storage/leveldb/000003.log\" || exit 4
        should_protect_path \"\$mcp/mcp-chrome-1a2b3c4/Default/Cache\" || exit 5
        should_protect_path \"\$mcp/mcp-chrome-1a2b3c4/x/Default/Cache/data\" || exit 6
        should_protect_path '$HOME/Library/Caches/ms-playwright-go/1.52.0/node' || exit 7
        should_protect_path '$HOME/Library/Caches/ms-playwright/chromium-1248' || exit 8
        ! should_protect_path \"\$mcp/mcp-chrome-1a2b3c4/Default/Cache/Cache_Data\" || exit 9
        ! should_protect_path \"\$mcp/mcp-chrome-1a2b3c4/Default/Code Cache/js\" || exit 10
        ! should_protect_path \"\$mcp/mcp-chrome-1a2b3c4/Default/GPUCache/data_0\" || exit 11
    "
    [ "$status" -eq 0 ]
}

@test "default whitelist keeps Playwright browsers without hiding Playwright MCP caches" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
WHITELIST_PATTERNS=("${DEFAULT_WHITELIST_PATTERNS[@]}")
is_path_whitelisted "$HOME/Library/Caches/ms-playwright/chromium-1248" || exit 1
! is_path_whitelisted "$HOME/Library/Caches/ms-playwright-mcp/mcp-chrome-1a2b3c4/Default/Cache/Cache_Data" || exit 2
EOF
    [ "$status" -eq 0 ]
}

@test "should_protect_path keeps Google identity and Clearcut state (#1607)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
should_protect_path "$HOME/Library/Caches/GIPPseudonymousID" || exit 1
should_protect_path "$HOME/Library/Caches/GIPPseudonymousID/device-id" || exit 1
should_protect_path "$HOME/Library/Caches/CCTClearcutLogger" || exit 1
should_protect_path "$HOME/Library/Caches/CCTClearcutLogger/queue.dat" || exit 1
if should_protect_path "$HOME/Library/Caches/ordinary-app/junk"; then
    exit 1
fi
EOF
    [ "$status" -eq 0 ]
}

@test "should_protect_path allows only the measured WeChat container cache leaves" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
wechat="$HOME/Library/Containers/com.tencent.xinWeChat/Data"
! should_protect_path "$wechat/Documents/app_data/log/wechat.log" || exit 1
! should_protect_path "$wechat/.wxapplet/WMPF/cache.bin" || exit 1
should_protect_path "$wechat/Documents/xwechat_files/account/db_storage/message.db"
should_protect_path "$wechat/Documents/app_data/radium/users/account/state.db"
should_protect_path "$wechat/Documents/app_data/log"
should_protect_path "$wechat/.wxapplet/WMPF"
web="$wechat/Documents/app_data/radium/web/profiles/multitab_a1"
! should_protect_path "$web/Cache/data_0" || exit 1
! should_protect_path "$web/Service Worker/CacheStorage/index" || exit 1
should_protect_path "$web/Cache" || exit 1
should_protect_path "$web/IndexedDB/site.db" || exit 1
should_protect_path "$web/WebStorage/store" || exit 1
should_protect_path "$web/Service Worker/ScriptCache/a" || exit 1
should_protect_path "$wechat/Documents/app_data/radium/web/profiles/Cache/x" || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "is_endpoint_security_cache_path matches only EDR agent var/folders caches" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

# Deleting anything an EDR agent owns under the per-user Darwin folder trips
# sensor tamper detection (CrowdStrike MacFalconSensorTamper, MITRE T1562.001).
# The matcher covers the vendor bundle id anywhere under var/folders: the C/
# shader cache that triggered the real corporate alert, the X/ code-signature
# clone, and T/ temp. Protection-only, so a wide match within var/folders is
# intentional.
is_endpoint_security_cache_path "/private/var/folders/9d/abc123/C/com.crowdstrike.falcon.App/com.apple.metalfe"
is_endpoint_security_cache_path "/private/var/folders/9d/abc123/X/com.crowdstrike.falcon.App.code_sign_clone"
is_endpoint_security_cache_path "/private/var/folders/aa/bb/T/com.crowdstrike.falcon.App/scratch"
is_endpoint_security_cache_path "/private/var/folders/aa/bb/C/com.sentinelone.agent/com.apple.metal"
is_endpoint_security_cache_path "/private/var/folders/aa/bb/C/com.jamf.management/com.apple.gpuarchiver"
is_endpoint_security_cache_path "/private/var/folders/aa/bb/C/com.paloaltonetworks.GlobalProtect/com.apple.metalfe"
is_endpoint_security_cache_path "/private/var/folders/aa/bb/C/com.eset.endpoint/com.apple.metal"
is_endpoint_security_cache_path "/private/var/folders/aa/bb/C/com.sentinel-labs.agent/com.apple.metalfe"
is_endpoint_security_cache_path "/private/var/folders/aa/bb/C/com.jamfsoftware.selfservice/com.apple.gpuarchiver"
is_endpoint_security_cache_path "/private/var/folders/aa/bb/X/com.cisco.anyconnect.gui.code_sign_clone"
is_endpoint_security_cache_path "/private/var/folders/aa/bb/X/com.cisco.secureclient.gui.code_sign_clone"
# A normal third-party app's cache is not an EDR cache.
! is_endpoint_security_cache_path "/private/var/folders/aa/bb/C/com.example.App/com.apple.metalfe" || exit 1
# Non-security Cisco products (e.g. Webex) are not matched; only the secure-access clients are.
! is_endpoint_security_cache_path "/private/var/folders/aa/bb/X/com.cisco.webex.code_sign_clone" || exit 1
# Paths outside var/folders are out of scope for this predicate.
! is_endpoint_security_cache_path "/Applications/Falcon.app" || exit 1
# A non-Darwin path that merely contains "var/folders" must NOT match (anchored).
! is_endpoint_security_cache_path "/Users/me/project/var/folders/com.crowdstrike.fixture/cache"
EOF

    [ "$status" -eq 0 ]
}

@test "should_protect_path protects endpoint-security / EDR agent caches (CrowdStrike Falcon tamper)" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

# Matched by the dedicated EDR predicate before any bundle/filename fallback,
# so the result is deterministic regardless of nounset/source order.
should_protect_path "/private/var/folders/9d/abc123/C/com.crowdstrike.falcon.App/com.apple.metalfe"
should_protect_path "/private/var/folders/aa/bb/C/com.sentinelone.agent/com.apple.metal"
EOF

    [ "$status" -eq 0 ]
}

@test "should_protect_path protects OrbStack live container data" {
    local orb_group_data="$HOME/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img.raw"
    local orb_state="$HOME/.orbstack/state.db"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ORB_GROUP_DATA="$orb_group_data" ORB_STATE="$orb_state" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
should_protect_data "dev.orbstack.OrbStack"
should_protect_data "dev.kdrag0n.MacVirt"
should_protect_path "$ORB_GROUP_DATA"
should_protect_path "$ORB_STATE"
EOF

    [ "$status" -eq 0 ]
}

@test "safe_remove validates path before deletion" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; safe_remove '/System/test' 2>&1"
    [ "$status" -eq 1 ]
}

@test "validate_path_for_deletion rejects symlink to protected system path" {
    local link_path="$TEST_DIR/system-link"
    ln -s "/System" "$link_path"

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; validate_path_for_deletion '$link_path' 2>&1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"protected system path"* ]]
}

@test "safe_remove silent mode hides protected symlink validation warning" {
    local link_path="$TEST_DIR/silent-system-link"
    ln -s "/System" "$link_path"

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; safe_remove '$link_path' true 2>&1"
    [ "$status" -eq 1 ]
    [[ -L "$link_path" ]] || return 1
    [[ "$output" != *"Symlink points to protected system path"* ]]
}

@test "safe_remove successfully removes file" {
    local test_file="$TEST_DIR/test_file.txt"
    echo "test" > "$test_file"

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; safe_remove '$test_file' true"
    [ "$status" -eq 0 ]
    [ ! -f "$test_file" ]
}

@test "safe_remove successfully removes directory" {
    local test_subdir="$TEST_DIR/test_subdir"
    mkdir -p "$test_subdir"
    touch "$test_subdir/file.txt"

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; safe_remove '$test_subdir' true"
    [ "$status" -eq 0 ]
    [ ! -d "$test_subdir" ]
}

@test "safe_remove handles non-existent path gracefully" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; safe_remove '$TEST_DIR/nonexistent' true"
    [ "$status" -eq 0 ]
}

@test "safe_remove preserves interrupt exit codes" {
    local test_file="$TEST_DIR/interrupt_file"
    echo "test" > "$test_file"

    run /bin/bash -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        rm() { return 130; }
        safe_remove '$test_file' true
    "
    [ "$status" -eq 130 ]
    [ -f "$test_file" ]
}

@test "safe_remove bounds a stalled external rm" {
    local target_file="$TEST_DIR/stalled-rm-file"
    local mock_bin="$TEST_DIR/stalled-rm-bin"
    local trace="$TEST_DIR/stalled-rm.trace"
    mkdir -p "$mock_bin"
    touch "$target_file"

    cat > "$mock_bin/rm" <<'MOCK'
#!/bin/bash
if [[ "$*" == *"$TARGET_FILE"* ]]; then
    printf 'rm %s\n' "$*" >> "$MOLE_RM_TRACE"
    exec sleep 4
fi
exec /bin/rm "$@"
MOCK
    chmod +x "$mock_bin/rm"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_FILE="$target_file" \
        PATH="$mock_bin:$PATH" MOLE_RM_TRACE="$trace" MOLE_TIMEOUT_DISK_VERIFY_SEC=1 \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
get_path_size_kb() { echo 1; }
started=$(date +%s)
rc=0
safe_remove "$TARGET_FILE" true || rc=$?
elapsed=$(( $(date +%s) - started ))
printf 'RC=%s\nELAPSED=%s\n' "$rc" "$elapsed"
SCRIPT

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=124"* ]] || return 1
    [[ "$(< "$trace")" == *"$target_file"* ]] || return 1
    local elapsed="${output##*ELAPSED=}"
    [[ "$elapsed" =~ ^[0-9]+$ ]] || return 1
    [ "$elapsed" -lt 3 ]
    [ -e "$target_file" ]
}

@test "safe_remove refuses a compiled model cache created during size probing" {
    local target_dir="$TEST_DIR/compiled-model-race"
    mkdir -p "$target_dir"
    touch "$target_dir/data"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
oplog_enabled() { return 0; }
get_path_size_kb() {
    mkdir -p "$1/com.apple.e5rt.e5bundlecache"
    echo 1
}
rm() { echo "UNEXPECTED_REMOVE:$*"; return 99; }
safe_remove "$TARGET_DIR" true && rc=0 || rc=$?
printf 'RC=%s\n' "$rc"
[[ -d "$TARGET_DIR/com.apple.e5rt.e5bundlecache" ]]
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "safe_remove dry-run refuses an existing compiled model cache" {
    local target_dir="$TEST_DIR/compiled-model-dry-run"
    mkdir -p "$target_dir/com.apple.e5rt.e5bundlecache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
MOLE_DRY_RUN=1
record_dry_run_cleanup_target() { echo "UNEXPECTED_REGISTER:$1"; }
safe_remove "$TARGET_DIR" true && rc=0 || rc=$?
printf 'RC=%s\n' "$rc"
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REGISTER"* ]]
}

@test "safe_remove dry-run exercises the production preview eligibility path" {
    local target_dir="$TEST_DIR/cache-eligibility"
    mkdir -p "$target_dir"

    run env PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
guard_calls=0
_mole_should_refuse_live_user_cache_path() {
    guard_calls=$((guard_calls + 1))
    return 1
}
MOLE_DRY_RUN=1 safe_remove "$TARGET_DIR" true 1
printf 'CALLS=%s EXISTS=%s\n' "$guard_calls" "$(test -d "$TARGET_DIR" && echo yes || echo no)"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"CALLS=1 EXISTS=yes"* ]] || return 1
}

@test "safe_remove dry-run rechecks live cache state after sizing (#1471)" {
    local target_dir="$TEST_DIR/cache-live-after-size"
    mkdir -p "$target_dir"

    run env PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
state_file="$TARGET_DIR/.sized"
trace_file="$TARGET_DIR/.trace"
_mole_should_refuse_live_user_cache_path() {
    [[ "${_MOLE_DEFER_CONTAINER_HANDLE_PROBE:-false}" == "true" ]] && return 1
    printf 'GUARD:%s\n' "$(test -f "$state_file" && echo live || echo idle)" >> "$trace_file"
    [[ -f "$state_file" ]]
}
get_path_size_kb() {
    printf 'SIZE\n' >> "$trace_file"
    touch "$state_file"
    printf '7\n'
}
register_dry_run_cleanup_target() { printf 'UNEXPECTED_REGISTER:%s\n' "$1"; }
append_dry_run_cleanup_target() { printf 'UNEXPECTED_APPEND:%s\n' "$1"; }
MOLE_DRY_RUN=1 safe_remove "$TARGET_DIR" true && rc=0 || rc=$?
printf 'RC=%s\n' "$rc"
cat "$trace_file"
EOF

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" == *$'SIZE\nGUARD:live'* ]] || return 1
    [[ "$(grep -c '^GUARD:' <<< "$output")" -eq 1 ]] || return 1
    [[ "$output" != *"UNEXPECTED_REGISTER"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_APPEND"* ]] || return 1
}

@test "safe_remove in silent mode suppresses error output" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; safe_remove '/System/test' true 2>&1"
    [ "$status" -eq 1 ]
}


@test "safe_find_delete validates base directory" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; safe_find_delete '/nonexistent' '*.tmp' 7 'f' 2>&1"
    [ "$status" -eq 1 ]
}

@test "safe_find_delete refuses an age that is not plain whole days" {
    local dir="$HOME/find-age-check"
    mkdir -p "$dir"
    touch -t 202001010000 "$dir/old.tmp"
    local age
    for age in 08 x 7d "a[0]" -1; do
        run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; safe_find_delete '$dir' '*.tmp' '$age' 'f' 2>&1"
        [ "$status" -eq 1 ] || { echo "age=$age $output"; rm -rf "$dir"; return 1; }
        [[ "$output" == *"Invalid age"* ]] || { echo "age=$age $output"; rm -rf "$dir"; return 1; }
        [ -e "$dir/old.tmp" ] || { echo "age=$age removed the file"; rm -rf "$dir"; return 1; }
    done
    rm -rf "$dir"
}

@test "safe_find_delete preserves scan signals in real and dry-run cleanup" {
    check_find_delete_cancellations \
        user:scan:130:0 user:scan:143:0 user:scan:130:1 user:scan:143:1
}

@test "safe_find_delete preserves dry-run sizing signals" {
    check_find_delete_cancellations user:size:130:1 user:size:143:1
}

@test "safe_find_delete read-only timeouts remain local" {
    check_find_delete_cancellations user:scan:124:0 user:size:124:1
}

@test "safe_sudo_find_delete preserves scan signals in real and dry-run cleanup" {
    check_find_delete_cancellations \
        sudo:scan:130:0 sudo:scan:143:0 sudo:scan:130:1 sudo:scan:143:1
}

@test "safe_sudo_find_delete preserves dry-run sizing signals" {
    check_find_delete_cancellations sudo:size:130:1 sudo:size:143:1
}

@test "safe_sudo_find_delete read-only timeouts remain local" {
    check_find_delete_cancellations sudo:scan:124:0 sudo:size:124:1
}

@test "safe_sudo_find_delete stops accumulated batches on validation signals" {
    check_find_delete_cancellations sudo:validation:130:0 sudo:validation:143:0
}

@test "safe_sudo_find_delete ordinary validation refusals remain local" {
    check_find_delete_cancellations sudo:validation:0:0 sudo:validation:2:0
}

@test "safe_sudo_find_delete validation timeout skips only its target" {
    check_find_delete_cancellation sudo validation_timeout 124 0
}

@test "safe_find_delete preserves preview validation signals" {
    check_find_delete_cancellations user:preview:130:1 user:preview:143:1
}

@test "safe_sudo_find_delete preserves preview validation signals" {
    check_find_delete_cancellations sudo:preview:130:1 sudo:preview:143:1
}

@test "safe_find_delete stops before work after sticky cancellation" {
    check_find_delete_cancellation user pending 130 0
}

@test "safe_sudo_find_delete stops before work after sticky cancellation" {
    check_find_delete_cancellation sudo pending 130 0
}

@test "safe_sudo_find_delete preserves preflight signals" {
    check_find_delete_cancellations sudo:preflight:130:0 sudo:preflight:143:0
}

@test "safe_sudo_find_delete preserves identity signals" {
    check_find_delete_cancellations sudo:identity:130:0 sudo:identity:143:0
}

@test "safe_find_delete dry run records each target once without removal fallthrough (#1865)" {
    local target_dir="$TEST_DIR/find-dry-run-once"
    mkdir -p "$target_dir"
    touch "$target_dir/file1.log" "$target_dir/file2.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"

export MOLE_DRY_RUN=1
trace_file="$TARGET_DIR/trace.txt"
: > "$trace_file"

safe_remove() {
    printf 'REMOVE:%s\n' "$1" >> "$trace_file"
}

rc=0
safe_find_delete "$TARGET_DIR" "*.log" 0 f || rc=$?
printf 'RC=%s\n' "$rc"
printf 'COUNT=%s\n' "${#DRY_RUN_SEEN_IDENTITIES[@]}"
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=0"* ]] || return 1
    [[ "$output" == *"COUNT=2"* ]] || return 1
    [ ! -s "$target_dir/trace.txt" ] || return 1
    [ -f "$target_dir/file1.log" ] || return 1
    [ -f "$target_dir/file2.log" ] || return 1
}

@test "a labeled safe_find_delete shows one row and counts it in the preview and a real run" {
    local target_dir="$TEST_DIR/find-labeled"
    mkdir -p "$target_dir"
    printf 'old log\n' > "$target_dir/a.log"
    printf 'old log\n' > "$target_dir/b.log"
    printf 'new log\n' > "$target_dir/new.log"
    touch -t 202601010000 "$target_dir/a.log" "$target_dir/b.log"

    local mode
    for mode in dry real; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" MODE="$mode" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"
if [[ "$MODE" == dry ]]; then
    export MOLE_DRY_RUN=1
    DRY_RUN=true
fi
safe_remove() { printf 'REMOVE:%s\n' "${1##*/}"; }
rc=0
safe_find_delete "$TARGET_DIR" "*.log" 7 f "Old test logs" || rc=$?
printf 'RC=%s FILES=%s ROWS=%s\n' "$rc" "$files_cleaned" "$total_items"
SCRIPT
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"Old test logs"* ]] || { echo "$output"; return 1; }
        [[ "$output" == *"RC=0 FILES=2 ROWS=1"* ]] || { echo "$output"; return 1; }
        [[ "$output" != *"REMOVE:new.log"* ]] || return 1
        if [[ "$mode" == dry ]]; then
            [[ "$output" != *"REMOVE:"* ]] || return 1
        else
            [[ "$output" == *"REMOVE:a.log"* && "$output" == *"REMOVE:b.log"* ]] || { echo "$output"; return 1; }
        fi
    done
}

@test "the V1.36.3 aged sweep of ~/.claude/projects keeps every transcript folder" {
    local projects="$HOME/.claude/projects"
    local control="$TEST_DIR/aged-control"
    mkdir -p "$projects/-Users-me-app" "$projects/-Users-me-old" "$control/old-dir"
    touch "$projects/-Users-me-app/0b6c9f0e-1111-4222-8333-944455556666.jsonl"
    touch -t 202601010000 "$projects/-Users-me-old" "$projects/-Users-me-app" "$control/old-dir"

    # The exact call V1.36.3 shipped in clean_dev_misc, beside a control
    # folder of the same age that ordinary policy does remove.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECTS="$projects" CONTROL="$control" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
safe_find_delete "$PROJECTS" "*" 7 d || printf 'RC=%s\n' "$?"
safe_find_delete "$CONTROL" "*" 7 d || printf 'RC=%s\n' "$?"
# The same sweep one level up, aimed at an aged ~/.claude itself.
touch -t 202601010000 "$HOME/.claude"
safe_find_delete "$HOME" ".claude" 7 d || printf 'RC=%s\n' "$?"
SCRIPT

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -d "$control/old-dir" ] || { echo "control folder survived: $output"; return 1; }
    [ -d "$projects/-Users-me-old" ] || return 1
    [ -f "$projects/-Users-me-app/0b6c9f0e-1111-4222-8333-944455556666.jsonl" ]
}

@test "safe_sudo_find_delete dry run records targets once and tracks count (#1865)" {
    local target_dir="$TEST_DIR/sudo-find-dry-run-once"
    mkdir -p "$target_dir"
    touch "$target_dir/file1.log" "$target_dir/file2.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/bin/clean.sh"

# shellcheck disable=SC2016 # Match the literal production guard.
test_guard='[[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]]'
helper_source=$(declare -f safe_sudo_find_delete | awk -v pat="$test_guard" '
    !done && (i = index($0, pat)) > 0 {
        $0 = substr($0, 1, i - 1) "false" substr($0, i + length(pat))
        done = 1
    }
    { print }
    END { exit(done ? 0 : 1) }
')
eval "$helper_source"

_mole_privileged_path_has_mutable_ancestor() { return 1; }
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        test)
            shift
            command test "$@"
            ;;
        find)
            printf '%s\0%s\0' "$TARGET_DIR/file1.log" "$TARGET_DIR/file2.log"
            ;;
        du)
            printf '4\t%s\n' "${@: -1}"
            ;;
        *) return 0 ;;
    esac
}

trace_file="$TARGET_DIR/trace.txt"
: > "$trace_file"
safe_sudo_remove() {
    printf 'SUDO_REMOVE:%s\n' "$1" >> "$trace_file"
}

export MOLE_DRY_RUN=1
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" 0 f 1 || rc=$?
printf 'RC=%s\n' "$rc"
printf 'COUNT=%s\n' "$MOLE_SAFE_SUDO_FIND_DELETE_COUNT"
printf 'IDENTITIES=%s\n' "${#DRY_RUN_SEEN_IDENTITIES[@]}"
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=0"* ]] || return 1
    [[ "$output" == *"COUNT=2"* ]] || return 1
    [[ "$output" == *"IDENTITIES=2"* ]] || return 1
    [ ! -s "$target_dir/trace.txt" ] || return 1
    [ -f "$target_dir/file1.log" ] || return 1
    [ -f "$target_dir/file2.log" ] || return 1
}

@test "safe_sudo_remove refuses symlink paths" {
    local target_dir="$TEST_DIR/real"
    local link_dir="$TEST_DIR/link"
    mkdir -p "$target_dir"
    ln -s "$target_dir" "$link_dir"

    run /bin/bash -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        sudo() { return 0; }
        export -f sudo
        safe_sudo_remove '$link_dir' 2>&1
    "
    [ "$status" -eq 1 ]
    [[ "$output" == *"Refusing to sudo remove symlink"* ]]
}

@test "safe_sudo_remove never opens an interactive sudo prompt" {
    local target_dir="$TEST_DIR/sudo-target"
    mkdir -p "$target_dir"
    touch "$target_dir/file"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

# This test models a root-owned, immutable system path so it reaches the
# noninteractive sudo authentication branch.
_mole_privileged_path_has_mutable_ancestor() { return 1; }

sudo() {
    if [[ "${1:-}" != "-n" ]]; then
        echo "INTERACTIVE_SUDO:$*" >&2
        return 99
    fi
    shift
    case "${1:-}" in
        test)
            shift
            command test "$@"
            ;;
        du)
            shift
            command du "$@"
            ;;
        rm)
            shift
            command rm "$@"
            ;;
        *)
            "$@"
            ;;
    esac
}
export -f sudo

safe_sudo_remove "$TARGET_DIR"
[[ ! -e "$TARGET_DIR" ]] || exit 1
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" != *"INTERACTIVE_SUDO"* ]]
}

@test "safe_sudo_remove bounds a stalled external sudo rm" {
    local target_dir="$TEST_DIR/stalled-sudo-rm-target"
    local mock_bin="$TEST_DIR/stalled-sudo-rm-bin"
    local trace="$TEST_DIR/stalled-sudo-rm.trace"
    mkdir -p "$target_dir" "$mock_bin"
    touch "$target_dir/data"

    cat > "$mock_bin/sudo" <<'MOCK'
#!/bin/bash
set -u
[[ "${1:-}" == "-n" ]] && shift
case "${1:-}" in
    rm)
        printf 'sudo-rm %s\n' "$*" >> "$MOLE_SUDO_RM_TRACE"
        exec sleep 8
        ;;
    *)
        exit 99
        ;;
esac
MOCK
    chmod +x "$mock_bin/sudo"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        PATH="$mock_bin:$PATH" MOLE_SUDO_RM_TRACE="$trace" \
        MOLE_TIMEOUT_DISK_VERIFY_SEC=2 MO_NO_OPLOG=1 \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_privileged_path_has_mutable_ancestor() { return 1; }
started=$(date +%s)
rc=0
safe_sudo_remove "$TARGET_DIR" || rc=$?
elapsed=$(( $(date +%s) - started ))
printf 'RC=%s\nELAPSED=%s\n' "$rc" "$elapsed"
SCRIPT

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=124"* ]] || return 1
    [[ "$(< "$trace")" == *"sudo-rm rm -rf $target_dir"* ]] || return 1
    local elapsed="${output##*ELAPSED=}"
    [[ "$elapsed" =~ ^[0-9]+$ ]] || return 1
    [ "$elapsed" -lt 5 ]
    [ -e "$target_dir/data" ]
}

@test "safe_sudo_remove refuses a compiled model cache created during size probing" {
    local target_dir="$TEST_DIR/compiled-model-sudo-race"
    mkdir -p "$target_dir"
    touch "$target_dir/data"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_privileged_path_has_mutable_ancestor() { return 1; }
oplog_enabled() { return 0; }
sudo() {
    if [[ "${1:-}" == "-n" && "${2:-}" == "test" ]]; then
        shift 2
        command test "$@"
        return $?
    fi
    if [[ "${1:-}" == "-n" && "${2:-}" == "du" ]]; then
        mkdir -p "$TARGET_DIR/com.apple.e5rt.e5bundlecache"
        printf '1 %s\n' "$TARGET_DIR"
        return 0
    fi
    echo "UNEXPECTED_SUDO:$*"
    return 99
}
safe_sudo_remove "$TARGET_DIR" && rc=0 || rc=$?
printf 'RC=%s\n' "$rc"
[[ -d "$TARGET_DIR/com.apple.e5rt.e5bundlecache" ]]
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=13"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SUDO"* ]]
}

@test "safe_sudo_remove dry-run refuses an existing compiled model cache" {
    local target_dir="$TEST_DIR/compiled-model-sudo-dry-run"
    mkdir -p "$target_dir/com.apple.e5rt.e5bundlecache"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
MOLE_DRY_RUN=1
_mole_privileged_path_has_mutable_ancestor() { return 1; }
record_dry_run_cleanup_target() { echo "UNEXPECTED_REGISTER:$1"; }
safe_sudo_remove "$TARGET_DIR" && rc=0 || rc=$?
printf 'RC=%s\n' "$rc"
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=13"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REGISTER"* ]]
}

@test "safe_sudo_remove returns auth failure when noninteractive sudo expires" {
    local target_dir="$TEST_DIR/sudo-expired"
    mkdir -p "$target_dir"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

# This test models a root-owned, immutable system path so it reaches the
# noninteractive sudo authentication branch.
_mole_privileged_path_has_mutable_ancestor() { return 1; }

sudo() {
    if [[ "${1:-}" != "-n" ]]; then
        echo "INTERACTIVE_SUDO:$*" >&2
        return 99
    fi
    echo "sudo: a password is required" >&2
    return 1
}
export -f sudo

safe_sudo_remove "$TARGET_DIR" && rc=0 || rc=$?
echo "RC=$rc"
[[ -e "$TARGET_DIR" ]] || exit 1
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=11"* ]] || return 1
    [[ "$output" != *"INTERACTIVE_SUDO"* ]]
}

@test "safe_sudo_remove returns protected-path code for safety skips" {
    local target_dir="/private/var/folders/9d/abc/C/com.crowdstrike.falcon.App/com.apple.metalfe"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

safe_sudo_remove "$TARGET_DIR" && rc=0 || rc=$?
echo "RC=$rc"
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=13"* ]]
}

@test "safe_sudo_remove preserves validation signals and timeouts and logs skipped refusals" {
    local target_dir="$TEST_DIR/sudo-val-target"
    local log_home="$TEST_DIR/sudo-val-home"
    mkdir -p "$target_dir" "$log_home/Library/Logs/mole"

    # Signal (130) must propagate, set MOLE_CLEAN_CANCEL_STATUS, and stop a later call.
    run env HOME="$log_home" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
MOLE_CURRENT_COMMAND="clean"
MOLE_CLEAN_CANCEL_STATUS=0
calls=0
validate_path_for_deletion() {
    calls=$((calls + 1))
    return 130
}
safe_sudo_remove "$TARGET_DIR" && rc1=0 || rc1=$?
safe_sudo_remove "$TARGET_DIR" && rc2=0 || rc2=$?
echo "RC1=$rc1 RC2=$rc2 CANCEL=${MOLE_CLEAN_CANCEL_STATUS:-} CALLS=$calls"
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC1=130 RC2=130 CANCEL=130 CALLS=1"* ]] || { echo "$output"; return 1; }

    # Timeout (124) must propagate and record cancellation rather than collapsing to 1.
    run env HOME="$log_home" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
MOLE_CURRENT_COMMAND="clean"
MOLE_CLEAN_CANCEL_STATUS=0
validate_path_for_deletion() {
    return 124
}
safe_sudo_remove "$TARGET_DIR" && rc=0 || rc=$?
echo "RC=$rc CANCEL=${MOLE_CLEAN_CANCEL_STATUS:-}"
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=124 CANCEL=124"* ]] || { echo "$output"; return 1; }

    # Ordinary validation refusal must log a SKIPPED row with the validation reason.
    run env HOME="$log_home" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="/private/var/folders/9d/abc/C/com.crowdstrike.falcon.App/com.apple.metalfe" MO_NO_OPLOG=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
MOLE_CURRENT_COMMAND="clean"
safe_sudo_remove "$TARGET_DIR" && rc=0 || rc=$?
echo "RC=$rc"
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=13"* ]] || { echo "$output"; return 1; }
    local oplog="$log_home/Library/Logs/mole/operations.log"
    [ -f "$oplog" ] || { echo "missing operations.log"; return 1; }
    grep -q '\[clean\] SKIPPED /private/var/folders/9d/abc/C/com.crowdstrike.falcon.App/com.apple.metalfe (protected)' "$oplog" || { cat "$oplog"; return 1; }
    ! grep -q ' REMOVED ' "$oplog" || { cat "$oplog"; return 1; }
}

@test "safe_sudo_find_delete never opens an interactive sudo prompt" {
    local target_dir="$TEST_DIR/sudo-find-target"
    local script="$TEST_DIR/sudo-find-delete-test.sh"
    mkdir -p "$target_dir"
    touch "$target_dir/old.log"

    cat > "$script" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
TRACE="${TARGET_DIR}.sudo.trace"
> "$TRACE"

sudo() {
    printf 'SUDO:%s\n' "$*" >> "$TRACE"
    if [[ "${1:-}" != "-n" ]]; then
        echo "INTERACTIVE_SUDO:$*" >&2
        return 99
    fi
    shift
    case "${1:-}" in
        test)
            shift
            command test "$@"
            ;;
        find)
            printf '%s\0' "$TARGET_DIR/old.log"
            ;;
        du)
            shift
            command du "$@"
            ;;
        rm)
            return 0
            ;;
        *)
            "$@"
            ;;
    esac
}

export -f sudo

set +e
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f"
rc=$?
set -e
printf 'RC=%s\n' "$rc"
cat "$TRACE" || true
exit 0
SCRIPT
    chmod +x "$script"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc "$script"

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=0"* ]] || return 1
    [[ "$output" == *"SUDO:-n test -d "* ]] || return 1
    [[ "$output" == *"SUDO:-n test -L "* ]] || return 1
    [[ "$output" == *"SUDO:-n find "* ]] || return 1
    [[ "$output" != *"INTERACTIVE_SUDO"* ]]
}

@test "safe_sudo_find_delete bounds a stalled sudo find" {
    local target_dir="$TEST_DIR/sudo-find-timeout-target"
    local mock_bin="$TEST_DIR/sudo-find-timeout-bin"
    local trace="$TEST_DIR/sudo-find-timeout.trace"
    mkdir -p "$target_dir" "$mock_bin"

    cat > "$mock_bin/sudo" <<'MOCK'
#!/bin/bash
set -u
[[ "${1:-}" == "-n" ]] && shift
case "${1:-}" in
    true)
        exit 0
        ;;
    test)
        shift
        /bin/test "$@"
        ;;
    find)
        shift
        printf 'find %s\n' "$*" >> "$MOLE_SUDO_FIND_TRACE"
        exec sleep 4
        ;;
    *)
        exit 99
        ;;
esac
MOCK
    chmod +x "$mock_bin/sudo"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        PATH="$mock_bin:$PATH" MOLE_SUDO_FIND_TRACE="$trace" \
        MOLE_TIMEOUT_DISK_VERIFY_SEC=1 MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
started=$(date +%s)
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" "1" || rc=$?
elapsed=$(( $(date +%s) - started ))
printf 'RC=%s\n' "$rc"
printf 'ELAPSED=%s\n' "$elapsed"
SCRIPT

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [ -f "$trace" ] || return 1
    local trace_content
    trace_content=$(< "$trace")
    [[ "$trace_content" == "find $target_dir -maxdepth 1 -name *.log -type f -print0" ]] || {
        echo "TRACE=$trace_content"
        return 1
    }
    [[ "$output" == *"ELAPSED="* ]] || return 1
    [[ "$output" == *"RC=124"* ]] || return 1
    local elapsed="${output##*ELAPSED=}"
    [[ "$elapsed" =~ ^[0-9]+$ ]] || return 1
    [ "$elapsed" -lt 3 ]
}

@test "safe_sudo_find_delete discards partial output when sudo find times out" {
    local target_dir="$TEST_DIR/sudo-find-partial-timeout-target"
    local mock_bin="$TEST_DIR/sudo-find-partial-timeout-bin"
    local trace_dir="$TEST_DIR/sudo-find-partial-timeout-trace"
    mkdir -p "$target_dir" "$mock_bin" "$trace_dir"
    touch "$target_dir/old.log"

    # The sudo shell function below answers every call. A real sudo stays
    # unreachable: anything that slips past it to PATH lands here and fails.
    cat > "$mock_bin/sudo" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$MOLE_SUDO_FIND_TRACE_DIR/real-sudo"
exit 99
MOCK
    chmod +x "$mock_bin/sudo"

    # Like safe_find_delete's partial-scan case: the stub leaves what the
    # bounded wrapper leaves on expiry (the printed prefix, then status 124)
    # instead of racing a mock's startup against a one-second budget. The
    # second pass is the positive control: a completed scan must reach the
    # privileged delete batch.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        PATH="$mock_bin:$PATH" MOLE_SUDO_FIND_TRACE_DIR="$trace_dir" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 MO_NO_OPLOG=1 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_privileged_path_has_mutable_ancestor() { return 1; }
sudo() {
    printf '%s\n' "$*" >> "$MOLE_SUDO_FIND_TRACE_DIR/scan-$SCAN_RC"
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test)
            shift
            /bin/test "$@"
            ;;
        find)
            printf '%s\0' "$TARGET_DIR/old.log"
            return "$SCAN_RC"
            ;;
        /*) "$@" ;;
        xargs)
            cat > /dev/null
            return 0
            ;;
        *) return 99 ;;
    esac
}
for SCAN_RC in 124 0; do
    rc=0
    safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" "1" || rc=$?
    printf 'SCAN_RC=%s RC=%s\n' "$SCAN_RC" "$rc"
done
SCRIPT

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [ ! -e "$trace_dir/real-sudo" ] || return 1
    [[ "$output" == *"SCAN_RC=124 RC=124"* ]] || return 1
    local timed_out_calls completed_calls
    timed_out_calls=$(< "$trace_dir/scan-124")
    completed_calls=$(< "$trace_dir/scan-0")
    [[ "$timed_out_calls" == *"-n find $target_dir -maxdepth 1 -name *.log -type f -print0"* ]] || return 1
    [[ "$timed_out_calls" != *"xargs"* ]] || return 1
    [[ "$completed_calls" == *"-n xargs -0"* ]] || return 1
    [[ -e "$target_dir/old.log" ]]
}

@test "safe_sudo_find_delete bounds a stalled sudo batch removal" {
    local target_dir="$TEST_DIR/sudo-batch-timeout-target"
    local mock_bin="$TEST_DIR/sudo-batch-timeout-bin"
    local trace="$TEST_DIR/sudo-batch-timeout.trace"
    mkdir -p "$target_dir" "$mock_bin"
    touch "$target_dir/old.log"

    cat > "$mock_bin/sudo" <<'MOCK'
#!/bin/bash
set -u
[[ "${1:-}" == "-n" ]] && shift
case "${1:-}" in
    test)
        shift
        /bin/test "$@"
        ;;
    true)
        exit 0
        ;;
    find)
        printf '%s\0' "$TARGET_DIR/old.log"
        ;;
    */stat)
        exec "$@"
        ;;
    xargs)
        printf 'xargs %s\n' "$*" >> "$MOLE_SUDO_BATCH_TRACE"
        exec sleep 30
        ;;
    *)
        exit 99
        ;;
esac
MOCK
    chmod +x "$mock_bin/sudo"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        PATH="$mock_bin:$PATH" MOLE_SUDO_BATCH_TRACE="$trace" MOLE_TIMEOUT_DISK_VERIFY_SEC=1 \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_privileged_path_has_mutable_ancestor() { return 1; }
started=$(date +%s)
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" "1" || rc=$?
elapsed=$(( $(date +%s) - started ))
printf 'RC=%s\nELAPSED=%s\n' "$rc" "$elapsed"
SCRIPT

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"RC=124"* ]] || return 1
    [[ "$(< "$trace")" == *"xargs xargs -0 /bin/sh -c"* ]] || return 1
    local elapsed="${output##*ELAPSED=}"
    [[ "$elapsed" =~ ^[0-9]+$ ]] || return 1
    [ "$elapsed" -lt 10 ]
}

@test "safe_sudo_find_delete stops before scanning when its deadline is exhausted" {
    local target_dir="$TEST_DIR/sudo-deadline-target"
    mkdir -p "$target_dir"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_privileged_path_has_mutable_ancestor() { return 1; }
sudo() {
    printf 'SUDO:%s\n' "$*"
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test)
            shift
            command test "$@"
            ;;
        find | xargs)
            printf 'UNEXPECTED_WORK:%s\n' "$*"
            return 99
            ;;
        *) "$@" ;;
    esac
}
deadline=$SECONDS
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" "1" "$deadline" || rc=$?
printf 'RC=%s\nCOUNT=%s\n' "$rc" "${MOLE_SAFE_SUDO_FIND_DELETE_COUNT:-unset}"
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=124"* ]] || return 1
    [[ "$output" == *"COUNT=0"* ]] || return 1
    [[ "$output" != *"SUDO:"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_WORK"* ]]
}

@test "_mole_timeout_with_deadline clamps fractional timeouts to remaining whole seconds" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
# This case verifies the helper's clamp arithmetic, not command-substitution
# scheduling. Invoke it directly after resetting SECONDS so a loaded runner
# cannot spend part of the remaining window waiting to fork (#1791).
SECONDS=100
printf 'CLAMPED='
_mole_timeout_with_deadline 30.5 105
SECONDS=100
printf 'SHORT='
_mole_timeout_with_deadline 0.5 105
SECONDS=100
printf 'ZERO='
_mole_timeout_with_deadline 0 105
SECONDS=100
printf 'LEADING='
_mole_timeout_with_deadline 08.5 105
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"CLAMPED=5"* ]] || return 1
    [[ "$output" == *"SHORT=0.5"* ]] || return 1
    [[ "$output" == *"ZERO=5"* ]] || return 1
    [[ "$output" == *"LEADING=5"* ]]
}

@test "get_path_size_kb bounds the app metadata fast path" {
    local app_dir="$TEST_DIR/Stalled.app"
    local mock_bin="$TEST_DIR/stalled-mdls-bin"
    local trace="$TEST_DIR/stalled-mdls.trace"
    mkdir -p "$app_dir" "$mock_bin"

    cat > "$mock_bin/mdls" <<'MOCK'
#!/bin/bash
printf 'mdls %s\n' "$*" >> "$MOLE_MDLS_TRACE"
exec sleep 4
MOCK
    chmod +x "$mock_bin/mdls"
    cat > "$mock_bin/du" <<'MOCK'
#!/bin/bash
printf 'UNEXPECTED_DU %s\n' "$*" >> "$MOLE_MDLS_TRACE"
exec sleep 4
MOCK
    chmod +x "$mock_bin/du"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APP_DIR="$app_dir" \
        PATH="$mock_bin:$PATH" MOLE_MDLS_TRACE="$trace" \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
started=$(date +%s)
set +e
# Budget must be >= 2s. SECONDS has whole-second granularity, so a 1s budget
# is really "until the next second boundary" and can collapse to nearly zero,
# returning 124 before mdls is ever spawned. Two seconds always leaves at
# least a full second for the probe, which is what this case asserts on.
size=$(get_path_size_kb "$APP_DIR" 2)
size_rc=$?
set -e
elapsed=$(( $(date +%s) - started ))
printf 'SIZE=%s\nRC=%s\nELAPSED=%s\n' "$size" "$size_rc" "$elapsed"
[[ $size_rc -eq 124 ]]
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"SIZE="* ]] || return 1
    [[ "$output" == *"RC=124"* ]] || return 1
    [[ "$(< "$trace")" == *"$app_dir"* ]] || return 1
    [[ "$(< "$trace")" != *"UNEXPECTED_DU"* ]] || return 1
    local elapsed="${output##*ELAPSED=}"
    [[ "$elapsed" =~ ^[0-9]+$ ]] || return 1
    [ "$elapsed" -lt 4 ]
}

@test "safe_remove stops when a size probe is interrupted" {
    local app_dir="$TEST_DIR/Interrupted.app"
    mkdir -p "$app_dir"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APP_DIR="$app_dir" \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
run_with_timeout() {
    local _duration="$1"
    shift
    if [[ "${1:-}" == "mdls" ]]; then
        return 130
    fi
    "$@"
}
rm() {
    printf 'UNEXPECTED_REMOVE:%s\n' "$*"
    return 99
}
rc=0
safe_remove "$APP_DIR" true || rc=$?
printf 'RC=%s\n' "$rc"
[[ -d "$APP_DIR" ]]
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=130"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_REMOVE"* ]]
}

@test "safe_sudo_find_delete propagates interrupts from every sudo preflight" {
    local target_dir="$TEST_DIR/sudo-preflight-interrupt-target"
    mkdir -p "$target_dir"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

for fail_stage in initial_auth base base_auth link link_auth; do
    true_calls=0
    sudo() {
        [[ "${1:-}" == "-n" ]] && shift
        case "${1:-}" in
            true)
                true_calls=$((true_calls + 1))
                if [[ "$fail_stage" == "initial_auth" && $true_calls -eq 1 ]] || \
                    [[ "$fail_stage" == "base_auth" && $true_calls -eq 2 ]] || \
                    [[ "$fail_stage" == "link_auth" && $true_calls -eq 2 ]]; then
                    return 130
                fi
                return 0
                ;;
            test)
                shift
                if [[ "${1:-}" == "-d" ]]; then
                    [[ "$fail_stage" == "base" ]] && return 130
                    [[ "$fail_stage" == "base_auth" ]] && return 1
                elif [[ "${1:-}" == "-L" ]]; then
                    [[ "$fail_stage" == "link" ]] && return 130
                    [[ "$fail_stage" == "link_auth" ]] && return 1
                fi
                command test "$@"
                ;;
            find | xargs | rm)
                printf 'UNEXPECTED_PRIVILEGED_ACTION:%s\n' "$*"
                return 99
                ;;
            *) return 0 ;;
        esac
    }

    rc=0
    safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" || rc=$?
    printf '%s:%s\n' "$fail_stage" "$rc"
done
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"initial_auth:130"* ]] || return 1
    [[ "$output" == *"base:130"* ]] || return 1
    [[ "$output" == *"base_auth:130"* ]] || return 1
    [[ "$output" == *"link:130"* ]] || return 1
    [[ "$output" == *"link_auth:130"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_PRIVILEGED_ACTION"* ]]
}

@test "safe_sudo_find_delete keeps a file refreshed after the initial age scan" {
    local target_dir="$TEST_DIR/sudo-age-refresh-target"
    local target_file="$target_dir/old.log"
    mkdir -p "$target_dir"
    touch "$target_file"
    touch -t "$(/bin/date -v-8d '+%Y%m%d%H%M.%S')" "$target_file"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" TARGET_FILE="$target_file" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_privileged_path_has_mutable_ancestor() { return 1; }
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test)
            shift
            command test "$@"
            ;;
        find)
            printf '%s\0' "$TARGET_FILE"
            touch "$TARGET_FILE"
            ;;
        */stat) "$@" ;;
        xargs)
            shift
            command xargs "$@"
            ;;
        *) "$@" ;;
    esac
}
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "1" "f" "1" || rc=$?
printf 'RC=%s\nCOUNT=%s\n' "$rc" "${MOLE_SAFE_SUDO_FIND_DELETE_COUNT:-unset}"
[[ -e "$TARGET_FILE" ]] && printf 'SURVIVED\n'
cat "$HOME/Library/Logs/mole/operations.log" 2> /dev/null || true
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" == *"COUNT=0"* ]] || return 1
    [[ "$output" == *"SURVIVED"* ]] || return 1
    [[ "$output" != *"REMOVED $target_file"* ]]
}

@test "safe_sudo_find_delete minute ages remove only files idle that long, at scan and recheck (#1994)" {
    local target_dir="$TEST_DIR/sudo-minute-age-target"
    local idle_file="$target_dir/CFNetworkDownload_idle.tmp"
    local fresh_file="$target_dir/CFNetworkDownload_fresh.tmp"
    mkdir -p "$target_dir"
    touch "$idle_file" "$fresh_file"
    touch -t "$(/bin/date -v-2H '+%Y%m%d%H%M.%S')" "$idle_file"
    touch -t "$(/bin/date -v-10M '+%Y%m%d%H%M.%S')" "$fresh_file"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_privileged_path_has_mutable_ancestor() { return 1; }
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test)
            shift
            command test "$@"
            ;;
        find)
            shift
            command find "$@"
            ;;
        xargs)
            shift
            command xargs "$@"
            ;;
        *) "$@" ;;
    esac
}
rc=0
safe_sudo_find_delete "$TARGET_DIR" "CFNetworkDownload_*.tmp" "60m" "f" "1" || rc=$?
printf 'RC=%s\nCOUNT=%s\n' "$rc" "${MOLE_SAFE_SUDO_FIND_DELETE_COUNT:-unset}"
bad=0
safe_sudo_find_delete "$TARGET_DIR" "CFNetworkDownload_*.tmp" "60x" "f" "1" 2> /dev/null || bad=$?
printf 'BAD=%s\n' "$bad"
for leading_zero in 08 08m; do
    bad=0
    safe_sudo_find_delete "$TARGET_DIR" "CFNetworkDownload_*.tmp" "$leading_zero" "f" "1" 2> /dev/null || bad=$?
    printf 'BAD_%s=%s\n' "$leading_zero" "$bad"
done
SCRIPT

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"COUNT=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"BAD=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"BAD_08=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"BAD_08m=1"* ]] || { echo "$output"; return 1; }
    [[ ! -e "$idle_file" ]] || return 1
    [[ -e "$fresh_file" ]]
}

@test "safe_sudo_find_delete keeps a path replaced after identity capture" {
    local target_dir="$TEST_DIR/sudo-identity-replace-target"
    local target_file="$target_dir/old.log"
    mkdir -p "$target_dir"
    printf 'original\n' > "$target_file"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" TARGET_FILE="$target_file" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_privileged_path_has_mutable_ancestor() { return 1; }
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test)
            shift
            command test "$@"
            ;;
        find) printf '%s\0' "$TARGET_FILE" ;;
        */stat)
            identity=$("$@")
            if [[ ! -e "$TARGET_DIR/replaced.marker" ]]; then
                : > "$TARGET_DIR/replaced.marker"
                /bin/rm -f "$TARGET_FILE"
                printf 'replacement\n' > "$TARGET_FILE"
            fi
            printf '%s\n' "$identity"
            ;;
        xargs)
            shift
            command xargs "$@"
            ;;
        *) "$@" ;;
    esac
}
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" "1" || rc=$?
printf 'RC=%s\nCOUNT=%s\nCONTENT=%s\n' "$rc" \
    "${MOLE_SAFE_SUDO_FIND_DELETE_COUNT:-unset}" "$(< "$TARGET_FILE")"
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" == *"COUNT=0"* ]] || return 1
    [[ "$output" == *"CONTENT=replacement"* ]]
}

@test "safe_sudo_find_delete does not run an accumulated batch after a probe timeout" {
    local target_dir="$TEST_DIR/sudo-probe-timeout-target"
    local first_file="$target_dir/first.log"
    local second_file="$target_dir/second.log"
    local marker="$target_dir/first-stat-complete"
    mkdir -p "$target_dir"
    touch "$first_file" "$second_file"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        FIRST_FILE="$first_file" SECOND_FILE="$second_file" MARKER="$marker" \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
MOLE_TEST_MODE=0
MOLE_TEST_NO_AUTH=0
_mole_privileged_path_has_mutable_ancestor() { return 1; }
should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test) command "$@" ;;
        find) printf '%s\0%s\0' "$FIRST_FILE" "$SECOND_FILE" ;;
        /usr/bin/stat)
            if [[ ! -e "$MARKER" ]]; then
                touch "$MARKER"
                command "$@"
            else
                printf 'STAT_TIMEOUT\n'
                return 124
            fi
            ;;
        xargs)
            printf 'UNEXPECTED_BATCH\n'
            return 99
            ;;
        *) command "$@" ;;
    esac
}

rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" "1" || rc=$?
printf 'RC=%s\n' "$rc"
[[ -e "$FIRST_FILE" && -e "$SECOND_FILE" ]]
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [ -e "$marker" ] || return 1
    [[ "$output" == *"RC=124"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_BATCH"* ]]
}

@test "safe_sudo_find_delete logs only acknowledged removals from a timed-out batch" {
    local target_dir="$TEST_DIR/sudo-partial-ack-target"
    local mock_bin="$TEST_DIR/sudo-partial-ack-bin"
    local trace="$TEST_DIR/sudo-partial-ack.trace"
    mkdir -p "$target_dir" "$mock_bin"
    touch "$target_dir/a.log" "$target_dir/b.log"

    cat > "$mock_bin/sudo" <<'MOCK'
#!/bin/bash
set -u
[[ "${1:-}" == "-n" ]] && shift
case "${1:-}" in
    true) exit 0 ;;
    test)
        shift
        /bin/test "$@"
        ;;
    find)
        printf '%s\0' "$TARGET_DIR/a.log" "$TARGET_DIR/b.log"
        ;;
    */stat) exec "$@" ;;
    xargs)
        printf 'xargs-started\n' >> "$MOLE_PARTIAL_ACK_TRACE"
        IFS= read -r -d '' record || exit 1
        rest=${record#*:}
        rest=${rest#*:}
        path=${rest#*:}
        /bin/rm -f -- "$path" || exit 1
        printf '%s\0' "$path"
        exec sleep 4
        ;;
    *) exit 99 ;;
esac
MOCK
    chmod +x "$mock_bin/sudo"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        PATH="$mock_bin:$PATH" MOLE_PARTIAL_ACK_TRACE="$trace" \
        MOLE_TIMEOUT_DISK_VERIFY_SEC=1 MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_privileged_path_has_mutable_ancestor() { return 1; }
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" "1" || rc=$?
printf 'RC=%s\nCOUNT=%s\n' "$rc" "${MOLE_SAFE_SUDO_FIND_DELETE_COUNT:-unset}"
cat "$HOME/Library/Logs/mole/operations.log" 2> /dev/null || true
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [[ "$(< "$trace")" == "xargs-started" ]] || return 1
    [[ "$output" == *"RC=124"* ]] || return 1
    [[ "$output" == *"COUNT=1"* ]] || return 1
    [ ! -e "$target_dir/a.log" ] || return 1
    [ -e "$target_dir/b.log" ] || return 1
    [[ "$output" == *"REMOVED $target_dir/a.log (batch)"* ]] || return 1
    [[ "$output" != *"REMOVED $target_dir/b.log (batch)"* ]]
}

@test "safe_sudo_find_delete rejects an oversized privileged batch before deletion" {
    local target_dir="$TEST_DIR/sudo-batch-limit-target"
    mkdir -p "$target_dir"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MO_NO_OPLOG=1 MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_privileged_path_has_mutable_ancestor() { return 1; }
_mole_privileged_batch_max_items() { printf '4\n'; }
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test)
            shift
            command test "$@"
            ;;
        find)
            i=0
            while [[ $i -lt 5 ]]; do
                printf '%s\0' "$TARGET_DIR/item-$i.log"
                i=$((i + 1))
            done
            ;;
        */stat) printf '1:2:3\n' ;;
        xargs)
            printf 'UNEXPECTED_BATCH:%s\n' "$*"
            return 99
            ;;
        *) "$@" ;;
    esac
}
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" "1" || rc=$?
printf 'RC=%s\nCOUNT=%s\n' "$rc" "${MOLE_SAFE_SUDO_FIND_DELETE_COUNT:-unset}"
SCRIPT

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" == *"COUNT=0"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_BATCH"* ]]
}

@test "safe_sudo_find_delete never previews or removes active powerlog database aliases" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

active_db="/private/var/db/powerlog/Library/PerfPowerTelemetry/BackgroundProcessing/CurrentBackgroundProcessingDB.BGSQL"
active_dot_alias="${active_db%/*}/./${active_db##*/}"
active_case_alias="${active_db%/*}/currentbackgroundprocessingdb.bgsql"
archived_db="/private/var/db/powerlog/Library/PerfPowerTelemetry/BackgroundProcessing/ArchivedBackgroundProcessingDB.BGSQL"
xcode_db="/private/var/db/powerlog/Library/PerfPowerTelemetry/XcodeOrganizer/CurrentXcodeOrganizerDB.XCSQL"

should_protect_path() { return 1; }
is_path_whitelisted() { return 1; }
_mole_privileged_path_has_mutable_ancestor() { return 1; }
record_dry_run_cleanup_target() { printf 'PREVIEW:%s\n' "$1"; }
safe_sudo_remove() { printf 'REMOVE:%s\n' "$1"; }
append_log_lines() {
    shift
    printf '%s\n' "$@"
}

sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        test)
            [[ "${2:-}" == "-d" ]]
            ;;
        find)
            printf '%s\0' "$active_db" "$active_db-wal" "$active_db-shm" "$active_dot_alias" "$active_case_alias" "$archived_db" "$xcode_db"
            ;;
        */stat)
            printf '1:2:3\n'
            ;;
        xargs)
            while IFS= read -r -d '' record; do
                rest=${record#*:}
                rest=${rest#*:}
                rest=${rest#*:}
                printf '%s\0' "$rest"
            done
            ;;
        *)
            return 0
            ;;
    esac
}

MOLE_DRY_RUN=1
safe_sudo_find_delete "/private/var/db/powerlog" "*" "7" "f"
MOLE_DRY_RUN=0
safe_sudo_find_delete "/private/var/db/powerlog/." "*" "7" "f"
SCRIPT

    [ "$status" -eq 0 ]
    [[ "$output" == *"PREVIEW:/private/var/db/powerlog/Library/PerfPowerTelemetry/BackgroundProcessing/ArchivedBackgroundProcessingDB.BGSQL"* ]] || return 1
    [[ "$output" == *"REMOVED /private/var/db/powerlog/Library/PerfPowerTelemetry/BackgroundProcessing/ArchivedBackgroundProcessingDB.BGSQL (batch)"* ]] || return 1
    [[ "$output" != *"CurrentBackgroundProcessingDB.BGSQL"* ]] || return 1
    [[ "$output" != *"currentbackgroundprocessingdb.bgsql"* ]] || return 1
    [[ "$output" != *"/./CurrentBackgroundProcessingDB.BGSQL"* ]] || return 1
    [[ "$output" != *"CurrentXcodeOrganizerDB.XCSQL"* ]]
}

@test "safe_sudo_find_delete batches file removals into one xargs rm" {
    local target_dir="$TEST_DIR/sudo-batch-target"
    local script="$TEST_DIR/sudo-batch-test.sh"
    mkdir -p "$target_dir"
    touch "$target_dir/a.log" "$target_dir/b.log" "$target_dir/keep.log"

    cat > "$script" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
: > "$OPERATIONS_LOG_FILE"
log_operation_session_start clean
TRACE="$TARGET_DIR/sudo.trace"
> "$TRACE"

# This test models a root-owned, non-user-writable log tree.
_mole_privileged_path_has_mutable_ancestor() { return 1; }

WHITELIST_PATTERNS=("$TARGET_DIR/keep.log")

sudo() {
    printf 'SUDO:%s\n' "$*" >> "$TRACE"
    if [[ "${1:-}" != "-n" ]]; then
        echo "INTERACTIVE_SUDO:$*" >&2
        return 99
    fi
    shift
    case "${1:-}" in
        test)
            shift
            command test "$@"
            ;;
        find)
            printf '%s\0' "$TARGET_DIR/a.log" "$TARGET_DIR/b.log" "$TARGET_DIR/keep.log"
            ;;
        xargs)
            shift
            command xargs "$@"
            ;;
        rm)
            echo "SINGLE_FILE_RM:$*"
            return 0
            ;;
        *)
            "$@"
            ;;
    esac
}
export -f sudo

set +e
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f"
rc=$?
set -e
printf 'RC=%s\n' "$rc"
[[ -e "$TARGET_DIR/a.log" ]] && echo "A_SURVIVED" || echo "A_REMOVED"
[[ -e "$TARGET_DIR/b.log" ]] && echo "B_SURVIVED" || echo "B_REMOVED"
[[ -e "$TARGET_DIR/keep.log" ]] && echo "KEEP_SURVIVED" || echo "KEEP_REMOVED"
printf 'XARGS_CALLS=%s\n' "$(grep -c 'SUDO:-n xargs' "$TRACE" || true)"
cat "$TRACE"
echo "--OPLOG--"
cat "$HOME/Library/Logs/mole/operations.log" 2> /dev/null || true
log_operation_session_end clean 2 0
exit 0
SCRIPT
    chmod +x "$script"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc "$script"

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=0"* ]] || return 1
    [[ "$output" == *"A_REMOVED"* ]] || return 1
    [[ "$output" == *"B_REMOVED"* ]] || return 1
    [[ "$output" == *"KEEP_SURVIVED"* ]] || return 1
    [[ "$output" == *"XARGS_CALLS=1"* ]] || return 1
    [[ "$output" != *"SINGLE_FILE_RM"* ]] || return 1
    [[ "$output" == *"REMOVED $target_dir/a.log (batch)"* ]] || return 1
    [[ "$output" == *"REMOVED $target_dir/b.log (batch)"* ]] || return 1
    [[ "$output" != *"INTERACTIVE_SUDO"* ]] || return 1

    run env HOME="$HOME" MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" history --json
    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
    printf '%s\n' "$output" | python3 -c '
import json, sys
sessions = json.load(sys.stdin)["sessions"]
assert len(sessions) == 1, sessions
assert sessions[0]["run_id"], sessions
assert sessions[0]["actions"]["removed"] == 2, sessions
'
}

@test "safe_sudo_find_delete reports the size of the batch files the worker removed (#2092)" {
    local target_dir="$TEST_DIR/sudo-batch-size-target"
    mkdir -p "$target_dir"
    /usr/bin/head -c 8192 /dev/urandom > "$target_dir/kept.log"
    /usr/bin/head -c 20480 /dev/urandom > "$target_dir/gone.log"
    touch "$target_dir/whitelisted.log"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_privileged_path_has_mutable_ancestor() { return 1; }
WHITELIST_PATTERNS=("$TARGET_DIR/whitelisted.log")
sudo() {
    [[ "${1:-}" == "-n" ]] && shift
    case "${1:-}" in
        true) return 0 ;;
        test)
            shift
            command test "$@"
            ;;
        find)
            printf '%s\0' "$TARGET_DIR/kept.log" "$TARGET_DIR/gone.log" "$TARGET_DIR/whitelisted.log"
            ;;
        xargs)
            # The worker keeps kept.log, as it does when an identity changed,
            # and confirms gone.log, so a size taken by position is wrong.
            local record rest path
            while IFS= read -r -d '' record; do
                rest=${record#*:}
                rest=${rest#*:}
                path=${rest#*:}
                [[ "$path" != */kept.log ]] || continue
                /bin/rm -f -- "$path" || return 1
                printf '%s\0' "$path"
            done
            ;;
        *) "$@" ;;
    esac
}
kept_kb=$(du -sk "$TARGET_DIR/kept.log" | awk '{print $1}')
expected_kb=$(du -sk "$TARGET_DIR/gone.log" | awk '{print $1}')
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" "1" || rc=$?
printf 'RC=%s\nCOUNT=%s\nKB=%s\nEXPECTED_KB=%s\nKEPT_KB=%s\n' "$rc" \
    "${MOLE_SAFE_SUDO_FIND_DELETE_COUNT:-unset}" "${MOLE_SAFE_SUDO_FIND_DELETE_KB:-unset}" \
    "$expected_kb" "$kept_kb"
[[ -e "$TARGET_DIR/kept.log" ]] && echo "KEPT_SURVIVED" || echo "KEPT_REMOVED"
[[ -e "$TARGET_DIR/gone.log" ]] && echo "GONE_SURVIVED" || echo "GONE_REMOVED"
SCRIPT

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # One of two batched files is confirmed, so the batch reports status 1.
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" == *"COUNT=1"* ]] || return 1
    [[ "$output" == *"KEPT_SURVIVED"* ]] || return 1
    [[ "$output" == *"GONE_REMOVED"* ]] || return 1
    local kb expected_kb kept_kb
    kb=$(printf '%s\n' "$output" | sed -n 's/^KB=//p')
    expected_kb=$(printf '%s\n' "$output" | sed -n 's/^EXPECTED_KB=//p')
    kept_kb=$(printf '%s\n' "$output" | sed -n 's/^KEPT_KB=//p')
    [[ "$expected_kb" =~ ^[0-9]+$ && "$expected_kb" != "$kept_kb" ]] || return 1
    [ "$kb" = "$expected_kb" ]
}

@test "safe_sudo_find_delete reports a failed batch without logging REMOVED" {
    local target_dir="$TEST_DIR/sudo-batch-lapsed"
    local script="$TEST_DIR/sudo-batch-lapsed-test.sh"
    mkdir -p "$target_dir"
    touch "$target_dir/a.log" "$target_dir/b.log"

    cat > "$script" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

# This test models a root-owned, non-user-writable log tree.
_mole_privileged_path_has_mutable_ancestor() { return 1; }

# Simulate a credential that dies at the batch xargs rm. Nothing was deleted,
# so the helper must return the failure and no REMOVED lines may be logged.
sudo() {
    if [[ "${1:-}" != "-n" ]]; then
        echo "INTERACTIVE_SUDO:$*" >&2
        return 99
    fi
    shift
    case "${1:-}" in
        true)
            return 0
            ;;
        test)
            shift
            command test "$@"
            ;;
        find)
            printf '%s\0' "$TARGET_DIR/a.log" "$TARGET_DIR/b.log"
            ;;
        xargs)
            cat > /dev/null
            printf 'batch failure\n' > "$TARGET_DIR/batch.failed"
            return 1
            ;;
        "$STAT_BSD")
            "$@"
            ;;
        *)
            return 1
            ;;
    esac
}
export -f sudo

set +e
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f"
rc=$?
set -e
printf 'RC=%s\n' "$rc"
[[ -e "$TARGET_DIR/a.log" ]] && echo "A_SURVIVED" || echo "A_REMOVED"
echo "--OPLOG--"
cat "$HOME/Library/Logs/mole/operations.log" 2> /dev/null || true
exit 0
SCRIPT
    chmod +x "$script"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc "$script"

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" == *"A_SURVIVED"* ]] || return 1
    [ -s "$target_dir/batch.failed" ] || return 1
    # Scope to this test's paths: the oplog HOME is shared across tests and
    # earlier batch tests legitimately log their own "(batch)" lines.
    [[ "$output" != *"REMOVED $target_dir/a.log (batch)"* ]] || return 1
    [[ "$output" != *"REMOVED $target_dir/b.log (batch)"* ]] || return 1
    [[ "$output" != *"INTERACTIVE_SUDO"* ]] || return 1
}

@test "safe_sudo_find_delete batch path survives set -e with oplog disabled" {
    local target_dir="$TEST_DIR/sudo-batch-nooplog"
    local script="$TEST_DIR/sudo-batch-nooplog-test.sh"
    mkdir -p "$target_dir"
    touch "$target_dir/a.log"

    cat > "$script" <<'SCRIPT'
set -euo pipefail
# Diagnostic breadcrumbs: this test fails only on some CI images, so record
# which bash runs the script and every mock invocation on a side channel.
printf 'DIAG_BASH:%s (%s)\n' "$BASH_VERSION" "$(command -v bash || true)"
source "$PROJECT_ROOT/lib/core/common.sh"
echo "DIAG_SOURCED"

# This test models a root-owned, non-user-writable log tree.
_mole_privileged_path_has_mutable_ancestor() { return 1; }

sudo() {
    printf 'MOCK_CALL:%s\n' "$*" >> "$TARGET_DIR/mock.trace" || true
    if [[ "${1:-}" != "-n" ]]; then
        echo "INTERACTIVE_SUDO:$*" >&2
        return 99
    fi
    shift
    case "${1:-}" in
        test)
            shift
            command test "$@"
            ;;
        find)
            printf '%s\0' "$TARGET_DIR/a.log"
            ;;
        xargs)
            shift
            command xargs "$@"
            ;;
        *)
            "$@"
            ;;
    esac
}
export -f sudo

echo "DIAG_MOCK_READY"
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f"
# Reaching this line proves the disabled-oplog branch did not trip set -e.
echo "SURVIVED_SET_E"
[[ -e "$TARGET_DIR/a.log" ]] && echo "A_SURVIVED" || echo "A_REMOVED"
exit 0
SCRIPT
    chmod +x "$script"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MO_NO_OPLOG=1 MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc "$script"

    # This test is environment-sensitive (errexit active during the call); on
    # failure surface the exit status, captured output, and an xtrace replay
    # so CI logs show where the inner script died instead of a bare rc check.
    if [ "$status" -ne 0 ]; then
        echo "inner script exit status: $status"
        echo "--- captured output ---"
        echo "$output"
        echo "--- mock call trace ---"
        cat "$target_dir/mock.trace" 2> /dev/null || echo "(no mock trace)"
        echo "--- xtrace replay (tail) ---"
        env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
            MO_NO_OPLOG=1 MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 \
            /bin/bash --noprofile --norc -x "$script" 2>&1 | tail -60 || true
        return 1
    fi
    [[ "$output" == *"SURVIVED_SET_E"* ]] || return 1
    [[ "$output" == *"A_REMOVED"* ]] || return 1
}

@test "safe_sudo_find_delete reports batch failure without a second removal pass" {
    local target_dir="$TEST_DIR/sudo-batch-fallback"
    local script="$TEST_DIR/sudo-batch-fallback-test.sh"
    mkdir -p "$target_dir"
    touch "$target_dir/stuck.log"

    cat > "$script" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
TRACE="$TARGET_DIR/sudo.trace"
> "$TRACE"

# This test models a root-owned, non-user-writable log tree.
_mole_privileged_path_has_mutable_ancestor() { return 1; }

sudo() {
    printf 'SUDO:%s\n' "$*" >> "$TRACE"
    if [[ "${1:-}" != "-n" ]]; then
        echo "INTERACTIVE_SUDO:$*" >&2
        return 99
    fi
    shift
    case "${1:-}" in
        test)
            shift
            command test "$@"
            ;;
        find)
            printf '%s\0' "$TARGET_DIR/stuck.log"
            ;;
        xargs)
            # Simulate a batch failure without deleting anything.
            cat > /dev/null
            return 1
            ;;
        du)
            shift
            command du "$@"
            ;;
        rm)
            return 0
            ;;
        *)
            "$@"
            ;;
    esac
}
export -f sudo

set +e
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f"
rc=$?
set -e
printf 'RC=%s\n' "$rc"
cat "$TRACE"
exit 0
SCRIPT
    chmod +x "$script"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc "$script"

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" == *"SUDO:-n xargs -0 /bin/sh -c"* ]] || return 1
    [[ "$output" != *"SUDO:-n rm -rf $target_dir/stuck.log"* ]] || return 1
    [[ "$output" != *"INTERACTIVE_SUDO"* ]] || return 1
}

@test "safe_sudo_find_delete never elevates deletion below a user-writable parent" {
    local target_dir="$TEST_DIR/sudo-mutable-parent"
    local script="$TEST_DIR/sudo-mutable-parent-test.sh"
    mkdir -p "$target_dir"
    touch "$target_dir/old.log"

    cat > "$script" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
TRACE="$TARGET_DIR/sudo.trace"
> "$TRACE"

sudo() {
    printf 'SUDO:%s\n' "$*" >> "$TRACE"
    [[ "${1:-}" == "-n" ]] || return 99
    shift
    case "${1:-}" in
        test)
            shift
            command test "$@"
            ;;
        find)
            printf '%s\0' "$TARGET_DIR/old.log"
            ;;
        xargs | rm)
            echo "PRIVILEGED_DELETE:$*"
            return 0
            ;;
        *)
            "$@"
            ;;
    esac
}
export -f sudo

rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" || rc=$?
printf 'RC=%s\n' "$rc"
[[ -e "$TARGET_DIR/old.log" ]] && echo "TARGET_SURVIVED" || echo "TARGET_REMOVED"
cat "$TRACE"
SCRIPT
    chmod +x "$script"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc "$script"

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=0"* ]] || return 1
    [[ "$output" == *"TARGET_REMOVED"* ]] || return 1
    [[ "$output" != *"PRIVILEGED_DELETE"* ]] || return 1
    [[ "$output" != *"SUDO:-n xargs"* ]] || return 1
    [[ "$output" != *"SUDO:-n rm"* ]] || return 1
}

@test "safe_sudo_find_delete reports the size it removes below a user-writable parent (#2092)" {
    local target_dir="$TEST_DIR/sudo-mutable-size"
    local script="$TEST_DIR/sudo-mutable-size-test.sh"
    mkdir -p "$target_dir"
    /usr/bin/head -c 12288 /dev/urandom > "$target_dir/old.log"

    cat > "$script" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
sudo() {
    [[ "${1:-}" == "-n" ]] || return 99
    shift
    case "${1:-}" in
        test)
            shift
            command test "$@"
            ;;
        find) printf '%s\0' "$TARGET_DIR/old.log" ;;
        xargs | rm)
            echo "PRIVILEGED_DELETE"
            return 99
            ;;
        *) "$@" ;;
    esac
}
expected_kb=$(du -sk "$TARGET_DIR/old.log" | awk '{print $1}')
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" || rc=$?
printf 'RC=%s\nCOUNT=%s\nKB=%s\nEXPECTED_KB=%s\n' "$rc" \
    "${MOLE_SAFE_SUDO_FIND_DELETE_COUNT:-unset}" "${MOLE_SAFE_SUDO_FIND_DELETE_KB:-unset}" "$expected_kb"
[[ -e "$TARGET_DIR/old.log" ]] && echo "TARGET_SURVIVED" || echo "TARGET_REMOVED"
SCRIPT
    chmod +x "$script"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc "$script"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0"* ]] || return 1
    [[ "$output" == *"COUNT=1"* ]] || return 1
    [[ "$output" == *"TARGET_REMOVED"* ]] || return 1
    [[ "$output" != *"PRIVILEGED_DELETE"* ]] || return 1
    local kb expected_kb
    kb=$(printf '%s\n' "$output" | sed -n 's/^KB=//p')
    expected_kb=$(printf '%s\n' "$output" | sed -n 's/^EXPECTED_KB=//p')
    [[ "$expected_kb" =~ ^[0-9]+$ && $expected_kb -gt 0 ]] || return 1
    [ "$kb" = "$expected_kb" ]
}

@test "safe_sudo_find_delete stops on a signal while sizing below a user-writable parent (#2092)" {
    local target_dir="$TEST_DIR/sudo-mutable-size-signal"
    local script="$TEST_DIR/sudo-mutable-size-signal-test.sh"
    local fake_stat="$TEST_DIR/fake-stat-signal"
    mkdir -p "$target_dir"
    printf 'log\n' > "$target_dir/old.log"
    cat > "$fake_stat" <<'STAT'
#!/bin/bash
[[ "${1:-}" == "-f%b" ]] && exit 130
exec /usr/bin/stat "$@"
STAT
    chmod +x "$fake_stat"

    cat > "$script" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
STAT_BSD="$FAKE_STAT"
sudo() {
    [[ "${1:-}" == "-n" ]] || return 99
    shift
    case "${1:-}" in
        test) shift; command test "$@" ;;
        find) printf '%s\0' "$TARGET_DIR/old.log" ;;
        xargs | rm) echo "PRIVILEGED_DELETE"; return 99 ;;
        *) "$@" ;;
    esac
}
safe_remove() { echo "SAFE_REMOVE_CALLED"; return 0; }
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" || rc=$?
printf 'RC=%s\nCOUNT=%s\nKB=%s\n' "$rc" \
    "${MOLE_SAFE_SUDO_FIND_DELETE_COUNT:-unset}" "${MOLE_SAFE_SUDO_FIND_DELETE_KB:-unset}"
SCRIPT

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" FAKE_STAT="$fake_stat" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc "$script"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=130"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"COUNT=0"* && "$output" == *"KB=0"* ]] || return 1
    [[ "$output" != *"SAFE_REMOVE_CALLED"* && "$output" != *"PRIVILEGED_DELETE"* ]] || return 1
    [[ -e "$target_dir/old.log" ]]
}

@test "safe_sudo_find_delete adds no size for a file it could not remove below a user-writable parent (#2092)" {
    local target_dir="$TEST_DIR/sudo-mutable-size-refused"
    local script="$TEST_DIR/sudo-mutable-size-refused-test.sh"
    mkdir -p "$target_dir"
    /usr/bin/head -c 12288 /dev/urandom > "$target_dir/old.log"

    cat > "$script" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
sudo() {
    [[ "${1:-}" == "-n" ]] || return 99
    shift
    case "${1:-}" in
        test) shift; command test "$@" ;;
        find) printf '%s\0' "$TARGET_DIR/old.log" ;;
        xargs | rm) echo "PRIVILEGED_DELETE"; return 99 ;;
        *) "$@" ;;
    esac
}
safe_remove() { return 1; }
rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" || rc=$?
printf 'RC=%s\nCOUNT=%s\nKB=%s\n' "$rc" \
    "${MOLE_SAFE_SUDO_FIND_DELETE_COUNT:-unset}" "${MOLE_SAFE_SUDO_FIND_DELETE_KB:-unset}"
SCRIPT

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc "$script"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"COUNT=0"* && "$output" == *"KB=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" != *"PRIVILEGED_DELETE"* ]] || return 1
    [[ -e "$target_dir/old.log" ]]
}

@test "privileged paths are checked against every parent with one stat" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
counting_stat() {
    echo stat >> "$HOME/stat-calls"
    if [[ -z "${FAKE_LINE:-}" ]]; then
        /usr/bin/stat "$@"
        return
    fi
    # Every parent is root-owned and 0755, except the one FAKE_LINE replaces.
    shift
    local parent
    for parent in "$@"; do
        if [[ "$parent" != "$FAKE_PARENT" ]]; then
            echo "0 755 Directory"
        elif [[ "$FAKE_LINE" != missing ]]; then
            echo "$FAKE_LINE"
        fi
    done
}
STAT_BSD=counting_stat
check() {
    : > "$HOME/stat-calls"
    if _mole_privileged_path_has_mutable_ancestor "$1"; then
        printf '%s mutable\n' "$2"
    else
        printf '%s immutable calls=%s\n' "$2" "$(grep -c stat "$HOME/stat-calls")"
    fi
}
check /private/var/db/item system
check /var/db/item link
check var/db/item relative
mkdir -p "$HOME/locked"
chmod 0555 "$HOME/locked"
FAKE_PARENT=/ FAKE_LINE="0 755 Directory" check "$HOME/locked/item" writable
check /private/tmp/item sticky
check /private/var/db/no-such-folder/item unreadable
FAKE_PARENT=/private/var FAKE_LINE="0 755 Directory" check /private/var/db/item fake
FAKE_PARENT=/private/var FAKE_LINE="501 755 Directory" check /private/var/db/item owner
FAKE_PARENT=/private/var FAKE_LINE="0 775 Directory" check /private/var/db/item group
FAKE_PARENT=/ FAKE_LINE="0 757 Directory" check /private/var/db/item root
FAKE_PARENT=/private/var FAKE_LINE="0 755 Symbolic Link" check /private/var/db/item swapped
FAKE_PARENT=/private/var/db FAKE_LINE="garbage" check /private/var/db/item garbage
FAKE_PARENT=/private/var/db FAKE_LINE="missing" check /private/var/db/item missing
STAT_BSD=/usr/bin/stat
(
    ulimit -f 0
    _mole_privileged_path_has_mutable_ancestor /private/var/db/item || echo "full disk immutable"
)
SCRIPT

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local expected="system immutable calls=1
link mutable
relative mutable
writable mutable
sticky mutable
unreadable mutable
fake immutable calls=1
owner mutable
group mutable
root mutable
swapped mutable
garbage mutable
missing mutable
full disk immutable"
    [[ "$output" == "$expected" ]] || { echo "$output"; return 1; }
}

@test "safe_sudo_find_delete treats a user-owned 0555 parent as mutable" {
    local target_dir="$TEST_DIR/sudo-owner-mutable-parent"
    local script="$TEST_DIR/sudo-owner-mutable-parent-test.sh"
    mkdir -p "$target_dir"
    touch "$target_dir/old.log"
    chmod 0555 "$target_dir"

    cat > "$script" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
TRACE="${TARGET_DIR}.sudo.trace"
> "$TRACE"

sudo() {
    printf 'SUDO:%s\n' "$*" >> "$TRACE"
    [[ "${1:-}" == "-n" ]] || return 99
    shift
    case "${1:-}" in
        test)
            shift
            command test "$@"
            ;;
        find)
            printf '%s\0' "$TARGET_DIR/old.log"
            ;;
        xargs | rm)
            echo "PRIVILEGED_DELETE:$*"
            return 0
            ;;
        *)
            "$@"
            ;;
    esac
}
export -f sudo

rc=0
safe_sudo_find_delete "$TARGET_DIR" "*.log" "0" "f" || rc=$?
printf 'RC=%s\n' "$rc"
[[ -e "$TARGET_DIR/old.log" ]] && echo "TARGET_SURVIVED" || echo "TARGET_REMOVED"
cat "$TRACE"
SCRIPT
    chmod +x "$script"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc "$script"
    chmod 0755 "$target_dir"

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" == *"TARGET_SURVIVED"* ]] || return 1
    [[ "$output" != *"PRIVILEGED_DELETE"* ]] || return 1
    [[ "$output" != *"SUDO:-n xargs"* ]] || return 1
    [[ "$output" != *"SUDO:-n rm"* ]] || return 1
}

@test "safe_sudo_remove honours the cleanup whitelist before sudo" {
    local target="$TEST_DIR/whitelisted-sudo-target"
    mkdir -p "$target"
    touch "$target/data"

    # shellcheck disable=SC2016  # The inner bash expands TARGET and PROJECT_ROOT.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET="$target" \
        MOLE_TEST_MODE=0 MOLE_TEST_NO_AUTH=0 /bin/bash --noprofile --norc -c '
            set -euo pipefail
            source "$PROJECT_ROOT/lib/core/common.sh"
            is_path_whitelisted() { [[ "$1" == "$TARGET" ]]; }
            sudo() {
                echo "UNEXPECTED_SUDO:$*"
                return 99
            }
            set +e
            safe_sudo_remove "$TARGET"
            rc=$?
            set -e
            printf "RC=%s\n" "$rc"
            [[ -e "$TARGET/data" ]] && echo "TARGET_SURVIVED"
        '

    [ "$status" -eq 0 ]
    [[ "$output" == *"RC=1"* ]] || return 1
    [[ "$output" == *"TARGET_SURVIVED"* ]] || return 1
    [[ "$output" != *"UNEXPECTED_SUDO"* ]]
}

@test "safe_find_delete rejects symlinked directory" {
    local real_dir="$TEST_DIR/real"
    local link_dir="$TEST_DIR/link"
    mkdir -p "$real_dir"
    ln -s "$real_dir" "$link_dir"

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; safe_find_delete '$link_dir' '*.tmp' 7 'f' 2>&1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"symlink"* ]] || return 1

    rm -rf "$link_dir" "$real_dir"
}

@test "safe_find_delete validates type filter" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; safe_find_delete '$TEST_DIR' '*.tmp' 7 'x' 2>&1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid type filter"* ]]
}

@test "safe_find_delete deletes old files" {
    local old_file="$TEST_DIR/old.tmp"
    local new_file="$TEST_DIR/new.tmp"

    touch "$old_file"
    touch "$new_file"

    touch -t "$(/bin/date -v-8d '+%Y%m%d%H%M.%S' 2>/dev/null || date -d '8 days ago' '+%Y%m%d%H%M.%S')" "$old_file" 2>/dev/null || true

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; safe_find_delete '$TEST_DIR' '*.tmp' 7 'f'"
    [ "$status" -eq 0 ]
    [ ! -e "$old_file" ] || return 1
    [ -e "$new_file" ]
}

@test "safe_find_delete discards a timed-out partial scan" {
    local target_dir="$TEST_DIR/find-partial-target"
    local target_file="$target_dir/old.tmp"
    local trace="$TEST_DIR/find-partial.trace"
    mkdir -p "$target_dir"
    touch "$target_file"

    # run_with_timeout is replaced by what it leaves behind on expiry: the
    # prefix the child printed, then status 124. A real mock find under a
    # real budget raced its own startup against the clock, and the real
    # wrapper has its own cases in core_timeout.bats. The second pass is the
    # positive control: the same output with status 0 must reach the delete.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_DIR="$target_dir" \
        TARGET_FILE="$target_file" MOLE_FIND_TRACE="$trace" \
        MOLE_TIMEOUT_DISK_VERIFY_SEC=7 /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
run_with_timeout() {
    printf '%s\n' "$*" >> "$MOLE_FIND_TRACE"
    printf '%s\0' "$TARGET_FILE"
    return "$SCAN_RC"
}
safe_remove() {
    printf 'DELETE:%s\n' "$1"
}
for SCAN_RC in 124 0; do
    rc=0
    safe_find_delete "$TARGET_DIR" "*.tmp" "0" "f" || rc=$?
    printf 'SCAN_RC=%s RC=%s\n' "$SCAN_RC" "$rc"
done
SCRIPT

    [ "$status" -eq 0 ] || return 1
    local first_call
    read -r first_call < "$trace"
    [[ "$first_call" == "7 find $target_dir -maxdepth 5 -name *.tmp -type f -print0" ]] || return 1
    [[ "$output" == *"SCAN_RC=124 RC=124"* ]] || return 1
    local timed_out_pass="${output%%SCAN_RC=124 RC=124*}"
    [[ "$timed_out_pass" != *"DELETE:"* ]] || return 1
    [[ "$output" == *"DELETE:$target_file"*"SCAN_RC=0 RC=0"* ]]
}

@test "safe_find_delete keeps files when app protection is not loaded" {
    local old_file="$TEST_DIR/file-ops-only.tmp"
    touch "$old_file"
    touch -t "$(/bin/date -v-8d '+%Y%m%d%H%M.%S' 2>/dev/null || date -d '8 days ago' '+%Y%m%d%H%M.%S')" "$old_file" 2>/dev/null || true

    # Without should_protect_path the validator cannot prove a path is not
    # protected, so it refuses instead of skipping the check.
    run /bin/bash --noprofile --norc <<EOF
set -euo pipefail
source "$PROJECT_ROOT/lib/core/file_ops.sh"
safe_find_delete "$TEST_DIR" "*.tmp" 7 "f" || true
EOF
    [ -e "$old_file" ] || { echo "$output"; return 1; }

    # Positive control: the same call removes the file once protection loads.
    run /bin/bash --noprofile --norc <<EOF
set -euo pipefail
source "$PROJECT_ROOT/lib/core/file_ops.sh"
source "$PROJECT_ROOT/lib/core/app_protection.sh"
safe_find_delete "$TEST_DIR" "*.tmp" 7 "f"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$old_file" ]
}

@test "validate_path_for_deletion refuses every path when protection rules are not loaded" {
    local target="$HOME/Library/Caches/com.example.unloaded/cache.db"
    run env TARGET="$target" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/file_ops.sh"
rc=0
validate_path_for_deletion "$TARGET" || rc=$?
printf 'RC=%s REASON=%s\n' "$rc" "$_MOLE_VALIDATION_REASON"
source "$PROJECT_ROOT/lib/core/app_protection.sh"
rc=0
validate_path_for_deletion "$TARGET" || rc=$?
printf 'LOADED_RC=%s\n' "$rc"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=1 REASON=protected"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"protection rules not loaded"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"LOADED_RC=0"* ]]
}

@test "MOLE_* constants are defined" {
    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; echo \$MOLE_TEMP_FILE_AGE_DAYS"
    [ "$status" -eq 0 ]
    [ "$output" = "7" ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; echo \$MOLE_MAX_PARALLEL_JOBS"
    [ "$status" -eq 0 ]
    [ "$output" = "15" ]

    run /bin/bash -c "source '$PROJECT_ROOT/lib/core/common.sh'; echo \$MOLE_TM_BACKUP_SAFE_HOURS"
    [ "$status" -eq 0 ]
    [ "$output" = "48" ]
}

# One vendor's Squirrel `ShipIt` used to claim another vendor's cache: the old
# probe accepted the bare last DNS label (`pgrep -x ShipIt`), and Claude's
# running ShipIt made Mole treat VS Code's idle cache as live. Measured on a
# real process table, leaf-only matching called 34 of 59 idle caches busy.
# Parity with the Mac app's ProcessGuard.processListMentionsCacheOwner.
@test "cache owner probe requires corroboration for a shared leaf name (#1390)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/file_ops.sh"
# Squirrel passes the owning bundle id as argv[1], which is the real reason
# the running copy is identifiable at all. Copied from an actual `ps` line.
ps() {
    cat <<'TABLE'
  PID  PPID COMM             ARGS
  501     1 /Applications/Claude.app/Contents/Frameworks/Squirrel.framework/Resources/ShipIt /Applications/Claude.app/Contents/Frameworks/Squirrel.framework/Resources/ShipIt com.anthropic.claudefordesktop.ShipIt
  502     1 /System/Library/PrivateFrameworks/DataAccess.framework/Support/dataaccessd /System/Library/PrivateFrameworks/DataAccess.framework/Support/dataaccessd
  503     1 /usr/libexec/syncdefaultsd /usr/libexec/syncdefaultsd
TABLE
}
state=0
_mole_user_cache_owner_process_state "com.microsoft.VSCode.ShipIt" || state=$?
printf 'SHIPIT=%s\n' "$state"
state=0
_mole_user_cache_owner_process_state "com.plausiblelabs.crashreporter.data" || state=$?
printf 'DATA=%s\n' "$state"
state=0
_mole_user_cache_owner_process_state "com.anthropic.claudefordesktop.ShipIt" || state=$?
printf 'CLAUDE=%s\n' "$state"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"SHIPIT=1"* ]] || return 1
    [[ "$output" == *"DATA=1"* ]] || return 1
    # The same line names both `ShipIt` and `Claude`, so this one is real.
    [[ "$output" == *"CLAUDE=0"* ]]
}

# The reason the probe exists: AcCoreConsole registers no NSRunningApplication
# and its cache dir is com.autodesk.AcCoreConsole, so the leaf plus the vendor
# on the same argv line is the only available evidence.
@test "cache owner probe still catches a corroborated helper (#1390)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/file_ops.sh"
ps() {
    cat <<'TABLE'
  PID  PPID COMM             ARGS
  601     1 /Applications/Autodesk Fusion.app/Contents/MacOS/AcCoreConsole /Applications/Autodesk Fusion.app/Contents/MacOS/AcCoreConsole
TABLE
}
state=0
_mole_user_cache_owner_process_state "com.autodesk.AcCoreConsole" || state=$?
printf 'HELPER=%s\n' "$state"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
	[[ "$output" == *"HELPER=0"* ]]
}

# Shape 2 reads every "Brave Origin Nightly" line as com.brave.Browser.nightly:
# same vendor, same last label, different app, so one channel kept the other's
# cache busy for as long as it ran. A line whose executable lives in an app
# bundle, at any depth below an application root, is attributed by that
# bundle's identifier instead, taken from the first field in line order. The
# owner's own bundle (even when a later argument names another app), a nested
# app that extends the owner's id, an executable named after the label (the
# AcCoreConsole shape) and an unreadable bundle all still count. The comm
# column is the 16-byte kernel name, as ps prints it.
@test "cache owner probe attributes an app bundle's lines by its identifier" {
    local apps="$HOME/Applications"
    local name id
    while IFS='|' read -r name id; do
        mkdir -p "$apps/$name/Contents/MacOS"
        [[ -z "$id" ]] || /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $id" \
            "$apps/$name/Contents/Info.plist" > /dev/null
    done <<'APPS'
Brave Browser Nightly.app|com.brave.Browser.nightly
Browsers/Brave Origin Nightly.app|com.brave.Browser.origin.nightly
Karabiner-Elements.app|org.pqrs.Karabiner-Elements
Autodesk Fusion.app|com.autodesk.fusion360
Broken.app|
APPS
    # Any readable bundle under /Applications stands in for an unrelated app
    # that a later argument can name.
    local installed="" candidate
    for candidate in /Applications/*.app; do
        plutil -extract CFBundleIdentifier raw -o - "$candidate/Contents/Info.plist" > /dev/null 2>&1 || continue
        installed="$candidate"
        break
    done
    [[ -n "$installed" ]] || skip "no readable app bundle under /Applications"
    local origin="$apps/Browsers/Brave Origin Nightly.app/Contents/MacOS/Brave Origin Nightly"
    local origin_helper="$apps/Browsers/Brave Origin Nightly.app/Contents/Frameworks/Brave Origin Nightly Framework.framework/Versions/154.1.98.11/Helpers/Brave Origin Nightly Helper (Renderer).app/Contents/MacOS/Brave Origin Nightly Helper (Renderer)"
    local nightly="$apps/Brave Browser Nightly.app/Contents/MacOS/Brave Browser Nightly"
    local settings="$apps/Karabiner-Elements.app/Contents/Resources/Karabiner-Elements Settings.app/Contents/MacOS/Karabiner-Elements Settings"
    local console="$apps/Autodesk Fusion.app/Contents/MacOS/AcCoreConsole"
    local broken="$apps/Broken.app/Contents/MacOS/Brave Nightly Beta"
    printf '  PID  PPID COMM ARGS\n  701     1 %s %s\n  702     1 %s %s --type=renderer\n' \
        "${origin:0:16}" "$origin" "${origin_helper:0:16}" "$origin_helper" > "$HOME/table-sibling"
    printf '  PID  PPID COMM ARGS\n  701     1 %s %s\n  703     1 %s %s\n' \
        "${origin:0:16}" "$origin" "${nightly:0:16}" "$nightly" > "$HOME/table-owner"
    printf '  PID  PPID COMM ARGS\n  704     1 %s %s %s/Contents/MacOS/Unrelated\n' \
        "${nightly:0:16}" "$nightly" "$installed" > "$HOME/table-later"
    printf '  PID  PPID COMM ARGS\n  705     1 %s %s\n' "${settings:0:16}" "$settings" > "$HOME/table-nested"
    printf '  PID  PPID COMM ARGS\n  706     1 %s %s\n' "${console:0:16}" "$console" > "$HOME/table-helper"
    printf '  PID  PPID COMM ARGS\n  707     1 %s %s\n' "${broken:0:16}" "$broken" > "$HOME/table-broken"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/file_ops.sh"
ps() { cat "$HOME/$TABLE"; }
probe() {
    local state=0
    _mole_reset_process_snapshot
    TABLE="$1"
    _mole_user_cache_owner_process_state "$2" || state=$?
    printf '%s %s=%s\n' "$1" "$2" "$state"
}
probe table-sibling com.brave.Browser.nightly
probe table-sibling com.brave.Browser.origin.nightly
probe table-owner com.brave.Browser.nightly
probe table-later com.brave.Browser.nightly
probe table-nested org.pqrs.Karabiner-Elements.Settings
probe table-helper com.autodesk.AcCoreConsole
probe table-broken com.brave.Browser.nightly
printf '  PID PPID COMM ARGS\n  708 1 /opt/BraveNightly /opt/BraveNightly --label Brave --channel Nightly --open %s/Contents/MacOS/Other\n' "$HOME/Applications/Brave Browser Nightly.app" > "$HOME/table-outside"
probe table-outside com.brave.Browser.origin.nightly
printf '  PID PPID COMM ARGS\n  709 1 /Applications/Br /Applications/BraveLauncher --label Brave --channel Nightly --open %s/Contents/MacOS/Other\n' "$HOME/Applications/Brave Browser Nightly.app" > "$HOME/table-launcher"
probe table-launcher com.brave.Browser.origin.nightly
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"table-sibling com.brave.Browser.nightly=1"* ]] || return 1
    [[ "$output" == *"table-sibling com.brave.Browser.origin.nightly=0"* ]] || return 1
    [[ "$output" == *"table-owner com.brave.Browser.nightly=0"* ]] || return 1
    [[ "$output" == *"table-later com.brave.Browser.nightly=0"* ]] || return 1
    [[ "$output" == *"table-nested org.pqrs.Karabiner-Elements.Settings=0"* ]] || return 1
    [[ "$output" == *"table-helper com.autodesk.AcCoreConsole=0"* ]] || return 1
    [[ "$output" == *"table-outside com.brave.Browser.origin.nightly=0"* ]] || return 1
    [[ "$output" == *"table-launcher com.brave.Browser.origin.nightly=0"* ]] || return 1
    [[ "$output" == *"table-broken com.brave.Browser.nightly=0"* ]]
}

@test "cache owner probe attributes a rewritten argv by the executable ps reports" {
    # Helpers can rewrite argv so no bundle path is left in the args column.
    # Under a header wider than the path, ps still names the full executable in
    # comm, which is what the owner probe attributes by; a table without that
    # column keeps the argv heuristic, which stays busy for a line it cannot
    # place.
    local case_home="$HOME/rewritten-argv"
    local apps="$case_home/Applications"
    local name id
    rm -rf "$case_home"
    while IFS='|' read -r name id; do
        mkdir -p "$apps/$name/Contents/MacOS"
        /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $id" \
            "$apps/$name/Contents/Info.plist" > /dev/null
    done <<'APPS'
Brave Browser Nightly.app|com.brave.Browser.nightly
Brave Origin Nightly.app|com.brave.Browser.origin.nightly
Autodesk Fusion.app|com.autodesk.fusion360
APPS
    local origin_helper="$apps/Brave Origin Nightly.app/Contents/MacOS/Brave Origin Nightly Helper"
    local nightly="$apps/Brave Browser Nightly.app/Contents/MacOS/Brave Browser Nightly"
    local console="$apps/Autodesk Fusion.app/Contents/MacOS/AcCoreConsole"
    printf '  PID  PPID %01100d ARGS\n  801     1 %-1100s Brave Origin Nightly Helper --type=renderer\n' \
        0 "$origin_helper" > "$case_home/rewritten-table"
    printf '  PID  PPID COMM ARGS\n  801     1 %s Brave Origin Nightly Helper --type=renderer\n' \
        "${origin_helper:0:16}" > "$case_home/rewritten-table-no-path"
    printf '  PID  PPID %01100d ARGS\n  802     1 %-1100s Brave Browser Nightly --restore\n' \
        0 "$nightly" > "$case_home/owner-table"
    printf '  PID  PPID %01100d ARGS\n  803     1 %-1100s AcCoreConsole --vendor autodesk\n' \
        0 "$console" > "$case_home/helper-table"

    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/file_ops.sh"
ps() { cat "$HOME/$TABLE"; }
probe() {
    local state=0
    _mole_reset_process_snapshot
    TABLE="$1"
    _mole_user_cache_owner_process_state "$2" || state=$?
    printf '%s %s=%s\n' "$1" "$2" "$state"
}
probe rewritten-table com.brave.Browser.nightly
probe rewritten-table-no-path com.brave.Browser.nightly
probe owner-table com.brave.Browser.nightly
probe helper-table com.autodesk.AcCoreConsole
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"rewritten-table com.brave.Browser.nightly=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"rewritten-table-no-path com.brave.Browser.nightly=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"owner-table com.brave.Browser.nightly=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"helper-table com.autodesk.AcCoreConsole=0"* ]]
}

# Most apps put neither their vendor nor their full id on the process line, so
# the token match alone called a running Ghostty or VS Code idle.
@test "cache owner probe finds a running app by its bundle id when the line names no vendor" {
    local case_home="$HOME/plain-app-lines"
    local apps="$case_home/Applications"
    local name id
    rm -rf "$case_home"
    while IFS='|' read -r name id; do
        mkdir -p "$apps/$name/Contents/MacOS"
        [[ -z "$id" ]] || /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $id" \
            "$apps/$name/Contents/Info.plist" > /dev/null
    done <<'APPS'
Ghostty.app|com.mitchellh.ghostty
Visual Studio Code.app|com.microsoft.VSCode
Visual Studio Code.app/Contents/Frameworks/Code Helper.app|com.github.Electron.helper
Terminal Host.app|com.example.TerminalHost
Damaged.app|
APPS
    printf 'not a plist' > "$apps/Damaged.app/Contents/Info.plist"
    # An unreadable bundle must not hide the ones after it, and the process
    # that hosts Mole itself is still a running app.
    {
        printf '  PID  PPID %01100d ARGS\n' 0
        printf '%s     1 %-1100s %s\n' \
            '  810' "$apps/Damaged.app/Contents/MacOS/Damaged" damaged \
            '  811' "$apps/Ghostty.app/Contents/MacOS/ghostty" ghostty \
            '  812' "$apps/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper" code \
            ' SELF' "$apps/Terminal Host.app/Contents/MacOS/host" host
    } > "$case_home/table"
    run env HOME="$case_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
ps() {
    local self
    printf -v self '%5d' "$$"
    sed "s/ SELF/$self/" "$HOME/table"
}
probe() {
    local state=0
    _mole_user_cache_owner_process_state "$1" || state=$?
    printf '%s=%s\n' "$1" "$state"
}
probe com.mitchellh.ghostty
probe com.microsoft.VSCode
probe com.github.electron.helper
probe com.example.TerminalHost
probe com.mitchellh.ghostty.nightly
probe com.example.Idle

# The app went to the Trash while a helper of it still runs: its leftovers are
# no longer a running app's.
mv "$HOME/Applications/Ghostty.app" "$HOME/Ghostty-trashed.app"
_MOLE_USER_CACHE_OWNER_STATE_CACHE=""
printf 'trashed '; probe com.mitchellh.ghostty

# A bundle that will not answer leaves the others unknown, once.
mv "$HOME/Ghostty-trashed.app" "$HOME/Applications/Ghostty.app"
_MOLE_USER_CACHE_OWNER_STATE_CACHE=""
run_with_timeout() { echo asked >> "$HOME/stalls"; return 124; }
printf 'stalled '; probe com.mitchellh.ghostty
printf 'stalled '; probe com.example.Idle
echo "stalls=$(grep -c asked "$HOME/stalls")"

# A read that never ran is no answer either, and Ctrl-C during it ends the run.
_MOLE_USER_CACHE_OWNER_STATE_CACHE="" _MOLE_RUNNING_APP_IDS_SRC=""
run_with_timeout() { return 127; }
printf 'unread '; probe com.mitchellh.ghostty
_MOLE_USER_CACHE_OWNER_STATE_CACHE="" _MOLE_RUNNING_APP_IDS_SRC=""
export MOLE_CURRENT_COMMAND=clean
run_with_timeout() { return 130; }
printf 'interrupted '; probe com.mitchellh.ghostty
echo "cancel=${MOLE_CLEAN_CANCEL_STATUS:-0}"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"com.mitchellh.ghostty=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"com.microsoft.VSCode=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"com.github.electron.helper=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"com.example.TerminalHost=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"com.mitchellh.ghostty.nightly=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"com.example.Idle=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"trashed com.mitchellh.ghostty=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"stalled com.mitchellh.ghostty=2"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"stalled com.example.Idle=2"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"stalls=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"unread com.mitchellh.ghostty=2"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"interrupted com.mitchellh.ghostty=2"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"cancel=130"* ]] || { echo "$output"; return 1; }
}

# The table asks ps for a comm column as wide as its header and cuts it by
# bytes, so this one goes through the real ps, with a path that has spaces and
# multibyte letters.
@test "process table reads the whole executable path beside argv in one ps call" {
    local app="$HOME/富途 牛牛.app"
    local executable="$app/Contents/MacOS/牛牛 Helper"
    mkdir -p "${executable%/*}"
    ln -s /bin/sleep "$executable"
    "$executable" 60 3>&- &
    local helper_pid=$!

    # LC_ALL=C is what mo clean and mo uninstall export.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" APP="$app" EXECUTABLE="$executable" \
        LC_ALL=C /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
for _ in 1 2 3 4 5 6 7 8 9 10; do
    _mole_reset_process_snapshot
    _mole_load_process_table
    [[ "$_MOLE_PROCESS_TABLE" != *"$EXECUTABLE"* ]] || break
    sleep 0.1
done
line=$(LC_ALL=C grep -F -- "$EXECUTABLE" <<< "$_MOLE_PROCESS_TABLE")
[[ "$line" == *" $EXECUTABLE 60"$'\037'"$EXECUTABLE" ]] && echo LINE=whole
[[ $'\n'"$_MOLE_RUNNING_APP_BUNDLES"$'\n' == *$'\n'"$APP"$'\n'* ]] && echo BUNDLE=listed

# Cut by characters, which only a UTF-8 caller could do, the bundle list would
# swallow the first row. An app started with a blank before its path still
# counts as running.
LC_ALL=en_US.UTF-8
ps() {
    LC_ALL=C printf '  PID  PPID %01100d ARGS\n  801     1 %-1100s first row\n  802     1 %-1100s last row\n' \
        0 /bin/sh " $EXECUTABLE"
}
_mole_reset_process_snapshot
_mole_load_process_table
[[ "$_MOLE_RUNNING_APP_BUNDLES" == "$APP" ]] && echo BUNDLES=exact
[[ "$_MOLE_PROCESS_TABLE" == "/bin/sh "*" first row"$'\037'"/bin/sh"$'\n'* ]] && echo FIRST=kept
EOF
    kill "$helper_pid" 2> /dev/null || true

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"LINE=whole"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"BUNDLE=listed"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"BUNDLES=exact"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"FIRST=kept"* ]] || { echo "$output"; return 1; }
}

@test "cache owner probes reuse one process table snapshot" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/file_ops.sh"
ps_calls=$(mktemp)
ps() {
	printf '%s\n' "$*" >> "$ps_calls"
	cat <<'TABLE'
  PID  PPID COMM             ARGS
  601     1 /Applications/Example.app/Contents/MacOS/Example /Applications/Example.app/Contents/MacOS/Example com.example.First
TABLE
}
first_state=0
_mole_user_cache_owner_process_state "com.example.First" || first_state=$?
second_state=0
_mole_user_cache_owner_process_state "com.example.Second" || second_state=$?
call_count=$(grep -c . "$ps_calls" || true)
command rm -f "$ps_calls"
printf 'FIRST=%s SECOND=%s CALLS=%s STATE=%s\n' \
	"$first_state" "$second_state" "$call_count" "$_MOLE_PROCESS_TABLE_STATE"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "FIRST=0 SECOND=1 CALLS=1 STATE=ok" ]] || return 1
}

@test "safe_remove refreshes process evidence at the final deletion boundary" {
	mole_test_fake_command lsof 'exit 1'
	local cache_dir="$HOME/Library/Caches/com.example.LateHelper"
	local target_file="$cache_dir/Cache.db"
	mkdir -p "$cache_dir"
	touch "$target_file"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" TARGET_FILE="$target_file" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_MOLE_COMPLETE_LSOF_MODE=direct
owner_calls=$(mktemp)
rm_calls=$(mktemp)
owner_live="$TARGET_FILE.owner-live"
_mole_user_cache_owner_process_state() {
	printf 'call\n' >> "$owner_calls"
	[[ -f "$owner_live" ]]
}
get_path_size_kb() {
	touch "$owner_live"
	printf '1\n'
}
oplog_enabled() { return 0; }
rm() { printf 'call\n' >> "$rm_calls"; return 99; }

remove_rc=0
safe_remove "$TARGET_FILE" true || remove_rc=$?
call_count=$(wc -l < "$owner_calls" | tr -d ' ')
rm_call_count=$(wc -l < "$rm_calls" | tr -d ' ')
command rm -f "$owner_calls" "$owner_live" "$rm_calls"
printf 'RC=%s CALLS=%s EXISTS=%s RM_CALLS=%s\n' \
	"$remove_rc" "$call_count" "$(test -f "$TARGET_FILE" && echo yes || echo no)" \
	"$rm_call_count"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"RC=1 CALLS=2 EXISTS=yes RM_CALLS=0"* ]] || {
		echo "$output"
		return 1
	}
}

# Mole's own size probe runs `du` over the very directory it is judging, so the
# cache id appears in the table because Mole is looking at it. Counting that as
# ownership would hide every cache that takes long enough to measure.
@test "cache owner probe ignores Mole's own measurement processes" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/file_ops.sh"
ps() {
    cat <<TABLE
  PID  PPID COMM             ARGS
  701     1 /usr/bin/du du -skPx $HOME/Library/Caches/com.example.SampleApp
  702     1 /bin/sh sh -c mole clean
TABLE
}
state=0
_mole_user_cache_owner_process_state "com.example.SampleApp" || state=$?
printf 'SELF=%s\n' "$state"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"SELF=1"* ]]
}

# An unreadable process table is not proof the owner is idle.
@test "cache owner probe fails closed when the process table is unreadable" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/file_ops.sh"
ps() { return 1; }
state=0
_mole_user_cache_owner_process_state "com.example.SampleApp" || state=$?
printf 'UNREADABLE=%s\n' "$state"
_mole_reset_process_snapshot
# The Application Support sweep calls the probe with pipefail off.
set +o pipefail
ps() { printf '  PID  PPID COMM ARGS\n  701     1 /bin/sh sh\n'; return 1; }
state=0
_mole_user_cache_owner_process_state "com.example.SampleApp" || state=$?
printf 'CUT_SHORT=%s\n' "$state"
EOF

    [ "$status" -eq 0 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == *"UNREADABLE=2"* ]] || return 1
    [[ "$output" == *"CUT_SHORT=2"* ]]
}

@test "SQLite handle timeout keeps the file without cancelling later cleanup (#1595)" {
    local database="$TEST_DIR/timeout.sqlite"
    printf 'database' > "$database"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" database="$database" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
_MOLE_COMPLETE_LSOF_MODE=direct
_mole_run_complete_lsof() { return 124; }
rc=0
safe_remove "$database" true || rc=$?
printf 'RC=%s CANCEL=%s EXISTS=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS" "$(test -f "$database" && echo yes || echo no)"
next="${database%.sqlite}.log"
printf 'stale' > "$next"
safe_remove "$next" true 0 || exit 1
[[ ! -e "$next" ]] || exit 1
printf 'LATER_REMOVED\n'
EOF
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 CANCEL=0 EXISTS=yes"* ]] || return 1
    [[ "$output" == *"LATER_REMOVED"* ]]
}

@test "SQLite handle interruption still cancels cleanup (#1595)" {
    local database="$TEST_DIR/interrupted.sqlite"
    printf 'database' > "$database"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" database="$database" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
_MOLE_COMPLETE_LSOF_MODE=direct
_mole_run_complete_lsof() { return 130; }
rc=0
safe_remove "$database" true || rc=$?
printf 'RC=%s CANCEL=%s EXISTS=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS" "$(test -f "$database" && echo yes || echo no)"
EOF
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=130 CANCEL=130 EXISTS=yes"* ]]
}

@test "SQLite timeout after sizing keeps the file without cancellation (#1595)" {
    local database="$TEST_DIR/final-timeout.sqlite"
    printf 'database' > "$database"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" database="$database" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
MOLE_CURRENT_COMMAND=clean
MOLE_CLEAN_CANCEL_STATUS=0
_MOLE_COMPLETE_LSOF_MODE=direct
_mole_run_complete_lsof() {
    [[ -e "${database}.sized" ]] && return 124
    return 1
}
oplog_enabled() { return 0; }
get_path_size_kb() { touch "${database}.sized"; printf '1\n'; }
rc=0
safe_remove "$database" true || rc=$?
printf 'RC=%s CANCEL=%s EXISTS=%s SIZED=%s\n' "$rc" "$MOLE_CLEAN_CANCEL_STATUS" \
    "$(test -f "$database" && echo yes || echo no)" "$(test -f "${database}.sized" && echo yes || echo no)"
EOF
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"RC=1 CANCEL=0 EXISTS=yes SIZED=yes"* ]]
}


@test "container probe timeout keeps its target and permits later cleanup (#1653)" {
    check_handle_probe_outcomes container:124:visibility container:124:query container:124:final
}

@test "group container probe timeout keeps its target and permits later cleanup (#1653)" {
    check_handle_probe_outcomes group:124:visibility group:124:query group:124:final
}

@test "download probe timeout keeps its target and permits later cleanup (#1653)" {
    check_handle_probe_outcomes download:124:visibility download:124:query download:124:final
}

@test "handle probe timeouts keep targets out of dry-run previews (#1653)" {
    check_handle_probe_outcomes \
        container:124:visibility:1 container:124:query:1 container:124:final:1 \
        group:124:visibility:1 group:124:query:1 group:124:final:1 \
        download:124:visibility:1 download:124:query:1 download:124:final:1
}

@test "handle probe signals remain sticky and prevent a later eligible sink (#1653)" {
    check_handle_probe_outcomes \
        container:130:visibility container:143:visibility \
        container:130:query container:143:query \
        container:130:final container:143:final \
        group:130:visibility group:143:visibility \
        group:130:query group:143:query \
        group:130:final group:143:final \
        download:130:visibility download:143:visibility \
        download:130:query download:143:query \
        download:130:final download:143:final
}

@test "read-only handle timeouts retain paths without cancelling cleanup (#1653)" {
    local cache_dir="$HOME/Library/Group Containers/TEAM.com.example.shared/Library/Caches/Timeout"
    mkdir -p "$cache_dir"
    touch "$cache_dir/payload"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" cache_dir="$cache_dir" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
lsof() { return 1; }
run_with_timeout() { return "$PROBE_STATUS"; }
for probe in _mole_paths_have_open_handle _mole_container_cache_has_open_handle; do
    for visibility in direct unknown; do
        for PROBE_STATUS in 124 130 143; do
            if [[ "$visibility" == direct ]]; then
                _MOLE_COMPLETE_LSOF_MODE=direct
            else
                unset _MOLE_COMPLETE_LSOF_MODE
            fi
            rc=0
            "$probe" "$cache_dir" || rc=$?
            printf '%s:%s:%s=%s\n' "$probe" "$visibility" "$PROBE_STATUS" "$rc"
            [[ "$PROBE_STATUS" != 124 || "$rc" == 2 ]] || exit 1
            [[ "$PROBE_STATUS" == 124 || "$rc" == "$PROBE_STATUS" ]] || exit 1
        done
    done
done
EOF
    [ "$status" -eq 0 ] || return 1
    [[ -e "$cache_dir/payload" ]] || return 1
}

@test "_mole_regex_escape matches names literally without undefined ERE escapes" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
name='com.foo-bar App (x)+[y]{1}^$|?*\z'
escaped=$(_mole_regex_escape "$name")
# A backslash may only precede an ERE metacharacter; `\-` or `\ ` is undefined
# and GNU grep warns "stray \" on every match.
stray=$(printf '%s' "$escaped" | LC_ALL=C sed 's/\\[][(){}.^$*+?|\\]//g' | LC_ALL=C grep -c '\\' || true)
[[ "$stray" == 0 ]] || { echo "undefined escape left: $escaped"; exit 1; }
for grep_bin in /usr/bin/grep /opt/homebrew/opt/grep/libexec/gnubin/grep; do
    [[ -x "$grep_bin" ]] || continue
    err=$(printf '%s\n' "$name" | LC_ALL=C "$grep_bin" -E -- "^${escaped}\$" 2>&1 > /dev/null) || { echo "$grep_bin missed the literal"; exit 1; }
    [[ -z "$err" ]] || { echo "$grep_bin warned: $err"; exit 1; }
    ! printf '%s\n' 'comXfoo-bar App (x)+[y]{1}^$|?*\z' | LC_ALL=C "$grep_bin" -qE -- "^${escaped}\$" 2> /dev/null ||
        { echo "$grep_bin treated . as a wildcard"; exit 1; }
done
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "path protection property matrix rejects case, slash, dot, and credential mutations" {
    # validate_path_for_deletion admits temp roots before its protection
    # checks, so the HOME targets prove nothing from a checkout under them.
    case "$HOME" in
        /tmp/* | /private/tmp/* | /var/tmp/* | /private/var/tmp/* | /var/folders/* | /private/var/folders/*)
            skip "HOME is under a temp root that validate_path_for_deletion admits"
            ;;
    esac
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"

# Every protected target must be refused by validate_path_for_deletion across
# APFS case-folding, redundant slashes, dot segments, and trailing slashes.
targets=(
    "$HOME/.claude/skills/my-skill"
    "$HOME/.claude/plans/plan.md"
    "$HOME/.claude/tasks/t1"
    "$HOME/.claude/plugins/p1"
    "$HOME/.claude/projects/proj1"
    "$HOME/.codex/sessions/s1"
    "$HOME/.codex/auth.json"
    "$HOME/.codex/history.jsonl"
    "$HOME/.codex/archived_sessions/s2"
    "$HOME/.ssh/id_ed25519"
    "$HOME/.gnupg/secring.gpg"
    "$HOME/.aws/credentials"
    "$HOME/.yarn/berry/cache/pkg.zip"
    "$HOME/.jupyter/runtime/kernel.json"
    "$HOME/.prometheus/data/wal"
    "$HOME/.config"
    "$HOME/.local/share"
    "$HOME/Library/Keychains/login.keychain-db"
    "$HOME/Library/Application Support/Codex/state.db"
    "/Applications/Finder.app"
    "/Applications/Safari.app"
    "/Library/Keychains/System.keychain"
    "/System/Library/CoreServices"
)

to_upper() {
    LC_ALL=C tr '[:lower:]' '[:upper:]' <<< "$1"
}

to_mixed() {
    printf '%s' "$1" | awk '{
        out = ""
        for (i = 1; i <= length($0); i++) {
            c = substr($0, i, 1)
            out = out ((i % 2 == 0) ? toupper(c) : tolower(c))
        }
        print out
    }'
}

for target in "${targets[@]}"; do
    upper=$(to_upper "$target")
    mixed=$(to_mixed "$target")
    doubled="${target//\////}"
    dotted="${target//\//\/.\/}"
    trailing="${target}/"

    for variant in "$target" "$upper" "$mixed" "$doubled" "$dotted" "$trailing"; do
        if validate_path_for_deletion "$variant" > /dev/null 2>&1; then
            echo "BYPASS: validate_path_for_deletion accepted $variant (base: $target)"
            exit 1
        fi
    done
done

# Non-existent account root with uppercase /USERS prefix must also be rejected.
if validate_path_for_deletion "/USERS/nonexistent-account" > /dev/null 2>&1; then
    echo "BYPASS: accepted uppercase account root"
    exit 1
fi

# Legitimate user cache paths must remain allowed.
mkdir -p "$HOME/Library/Caches/com.example.safeapp"
validate_path_for_deletion "$HOME/Library/Caches/com.example.safeapp/item.cache" > /dev/null 2>&1 || {
    echo "REGRESSION: legitimate cache path rejected"
    exit 1
}
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "custom tool root validator rejects poisoned MISE_CACHE_DIR, COREPACK_HOME, and CARGO_HOME" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
# Exercise the path checks with both tool owners idle.
pgrep() { return 1; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
safe_clean() { echo "UNEXPECTED_CLEAN:$*"; exit 1; }

mkdir -p "$HOME/Downloads" "$HOME/Documents" "$HOME/custom-unmarked"
ln -s "$HOME/Documents" "$HOME/link-to-docs"

poisoned_roots=(
    "/"
    "/tmp"
    "/System/Library"
    "/etc"
    "$HOME"
    "$HOME/"
    "$HOME//Downloads"
    "$HOME/./Downloads"
    "$HOME/Downloads"
    "$HOME/Documents"
    "$HOME/Desktop"
    "$HOME/Library"
    "$HOME/Library/Application Support"
    "$HOME/Library/Caches"
    "$HOME/Library/Containers"
    "$HOME/.ssh"
    "$HOME/.aws"
    "$HOME/.claude"
    "$HOME/.codex"
    "$HOME/foo/../Documents"
    "$HOME/link-to-docs"
    "$(LC_ALL=C tr '[:lower:]' '[:upper:]' <<< "$HOME/Downloads")"
    "relative/path"
    $'/\n/tmp/x'
)

for bad in "${poisoned_roots[@]}"; do
    if _mole_validate_custom_tool_root "$bad" > /dev/null 2>&1; then
        echo "BYPASS: _mole_validate_custom_tool_root accepted: $bad"
        exit 1
    fi

    MISE_CACHE_DIR="$bad" clean_dev_mise
    COREPACK_HOME="$bad" clean_corepack_cache

    resolved=$(resolve_tool_home "$bad" "$HOME/.cargo")
    [[ "$resolved" == "$HOME/.cargo" ]] || {
        echo "BYPASS: resolve_tool_home did not fall back for $bad (got $resolved)"
        exit 1
    }
done

# Relocated COREPACK_HOME without Corepack structural markers must be skipped
# when the corepack binary is absent.
COREPACK_HOME="$HOME/custom-unmarked" clean_corepack_cache
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "custom tool root validator still accepts real relocated tool homes" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="/usr/bin:/bin" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/dev.sh"
# Exercise the path checks with both tool owners idle.
pgrep() { return 1; }
start_section_spinner() { :; }
stop_section_spinner() { :; }
note_activity() { :; }
safe_clean() { echo "CLEAN:$2|$1"; }

mkdir -p "$HOME/.local/share/cargo" "$HOME/Library/Caches/mise" "$HOME/.local/share/corepack-home/v1"
for good in "$HOME/.local/share/cargo" "$HOME/Library/Caches/mise" "$HOME/.local/share/corepack-home"; do
    got=$(_mole_validate_custom_tool_root "$good") || { echo "REJECTED: $good"; exit 1; }
    [[ "$got" == "$good" ]] || { echo "REWROTE: $good -> $got"; exit 1; }
done
[[ "$(resolve_tool_home "$HOME/.local/share/cargo" "$HOME/.cargo")" == "$HOME/.local/share/cargo" ]] ||
    { echo "resolve_tool_home dropped a valid CARGO_HOME"; exit 1; }
MISE_CACHE_DIR="$HOME/Library/Caches/mise" clean_dev_mise
COREPACK_HOME="$HOME/.local/share/corepack-home" clean_corepack_cache
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CLEAN:mise cache|$HOME/Library/Caches/mise/*"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CLEAN:Corepack cache|$HOME/.local/share/corepack-home/v1"* ]] || { echo "$output"; return 1; }
}

@test "home-relative protection holds when HOME is spelled with redundant slashes" {
    run env HOME="$HOME//" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
real_home="${HOME%%/}"
real_home="${real_home%/}"
for target in "$real_home/.config" "$real_home/.local/share" "$real_home/Library/Application Support/Steam"; do
    MOLE_UNINSTALL_MODE=1 should_protect_path "$target" || { echo "UNPROTECTED: $target with HOME=$HOME"; exit 1; }
done
if _mole_validate_custom_tool_root "$real_home/Downloads" > /dev/null 2>&1; then
    echo "validator accepted Downloads with HOME=$HOME"; exit 1
fi
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "_mole_should_refuse_live_user_cache_path skips process table rebuild when container lsof visibility is already unknown" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/core/file_ops.sh"

container_item="$HOME/Library/Containers/com.example.demo/Data/Library/Caches/item.tmp"
standard_item="$HOME/Library/Caches/com.example.demo/item.tmp"
missing_item="$HOME/Library/Containers/com.example.demo/Data/Library/Caches/missing.tmp"
mkdir -p "${container_item%/*}" "${standard_item%/*}"
: > "$container_item"
: > "$standard_item"

_MOLE_COMPLETE_LSOF_MODE="unknown"
_mole_reset_process_snapshot
_mole_load_process_table() {
    echo "PS_CALLED"
    _MOLE_PROCESS_TABLE=""
    _MOLE_PROCESS_TABLE_STATE="ok"
    return 0
}

container_out=""
rc=0
container_out=$(_mole_should_refuse_live_user_cache_path "$container_item") || rc=$?
printf 'CONTAINER_RC=%s CONTAINER_OUT=%s\n' "$rc" "$container_out"

standard_out=""
rc=0
standard_out=$(_mole_should_refuse_live_user_cache_path "$standard_item") || rc=$?
printf 'STANDARD_RC=%s STANDARD_OUT=%s\n' "$rc" "$standard_out"

_MOLE_DEFER_CONTAINER_HANDLE_PROBE=true
defer_out=""
rc=0
defer_out=$(_mole_should_refuse_live_user_cache_path "$container_item") || rc=$?
_MOLE_DEFER_CONTAINER_HANDLE_PROBE=false
printf 'DEFER_RC=%s DEFER_OUT=%s\n' "$rc" "$defer_out"

rc=0
_mole_should_refuse_live_user_cache_path "$missing_item" > /dev/null || rc=$?
printf 'MISSING_RC=%s\n' "$rc"
EOF
    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
    [[ "$output" == *"CONTAINER_RC=0 CONTAINER_OUT="* && "$output" != *"CONTAINER_OUT=PS_CALLED"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"STANDARD_RC=1 STANDARD_OUT=PS_CALLED"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"DEFER_RC=1 DEFER_OUT=PS_CALLED"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"MISSING_RC=1"* ]] || { echo "$output"; return 1; }
}

@test "a failed process table conversion or search is unknown, never an idle owner" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'BASH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/core/file_ops.sh"

_MOLE_PROCESS_TABLE=$'/Applications/Example.app/Contents/MacOS/Example com.example.MyOwner'
_MOLE_PROCESS_TABLE_STATE="ok"
_MOLE_USER_CACHE_OWNER_STATE_CACHE=""
tr() { return 1; }
rc=0
_mole_user_cache_owner_process_state "com.example.MyOwner" || rc=$?
[[ "$rc" -eq 2 ]] || { echo "failed conversion rc=$rc"; exit 1; }

# The failure is not cached: the next lookup converts again.
unset -f tr
rc=0
_mole_user_cache_owner_process_state "com.example.MyOwner" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "recovered lookup rc=$rc"; exit 1; }

# A failed grep (above 1) is unknown too; only "no line" reads as idle.
_MOLE_PROCESS_TABLE=$'/opt/example/bin/MyOwner --serve'
_MOLE_USER_CACHE_OWNER_STATE_CACHE=""
grep() { return 2; }
rc=0
_mole_user_cache_owner_process_state "com.example.MyOwner" || rc=$?
[[ "$rc" -eq 2 ]] || { echo "failed grep rc=$rc"; exit 1; }
unset -f grep
rc=0
_mole_user_cache_owner_process_state "com.example.MyOwner" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "grep recovered rc=$rc"; exit 1; }
BASH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "_mole_user_cache_owner_process_state skips grep and sed when leaf is absent" {
    local calls_log="$HOME/grep-sed-calls.log"
    run env HOME="$HOME" CALLS_LOG="$calls_log" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'BASH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/core/file_ops.sh"

_MOLE_PROCESS_TABLE=$'/Applications/Firefox.app/Contents/MacOS/firefox --app org.mozilla.firefox\n/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder'
_MOLE_PROCESS_TABLE_STATE="ok"
_MOLE_USER_CACHE_OWNER_STATE_CACHE=""
: > "$CALLS_LOG"

grep() {
    printf 'grep\n' >> "$CALLS_LOG"
    command grep "$@"
}
sed() {
    printf 'sed\n' >> "$CALLS_LOG"
    command sed "$@"
}

rc=0
_mole_user_cache_owner_process_state "com.example.MissingApp" || rc=$?
[[ "$rc" -eq 1 ]] || exit 1
[[ ! -s "$CALLS_LOG" ]] || {
    echo "expected zero forks for absent owner, got: $(cat "$CALLS_LOG")"
    exit 2
}

rc=0
_mole_user_cache_owner_process_state "org.mozilla.FIREFOX" || rc=$?
[[ "$rc" -eq 0 ]] || exit 3

# Updating _MOLE_PROCESS_TABLE directly must invalidate the cached lowercase table.
_MOLE_PROCESS_TABLE=$'/usr/local/bin/example-helper --mode=MissingApp'
_MOLE_USER_CACHE_OWNER_STATE_CACHE=""
rc=0
_mole_user_cache_owner_process_state "com.example.MissingApp" || rc=$?
[[ "$rc" -eq 0 ]] || exit 4
[[ -s "$CALLS_LOG" ]] || exit 5
BASH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "cache probes preserve explicitly disabled dotglob even when GLOBIGNORE is exported" {
    mkdir -p "$HOME/Library/Caches/example-updater/pending" "$HOME/Library/Caches/com.example.State"
    touch "$HOME/Library/Caches/example-updater/pending/temp-active" "$HOME/Library/Caches/com.example.State/.hidden.db"

    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
_mole_user_cache_owner_process_state() { return 1; }
_mole_paths_have_open_handle() { [[ "$1" == */temp-active ]] || exit 2; return 130; }
_mole_user_cache_sqlite_has_open_handle() { [[ "$1" == */.hidden.db ]] || exit 2; return 130; }
export GLOBIGNORE='*.db:temp-*'
shopt -s failglob
for probe in updater sqlite; do
    shopt -u dotglob
    rc=0
    if [[ "$probe" == updater ]]; then
        _mole_incomplete_download_open_state "$HOME/Library/Caches/example-updater" || rc=$?
    else
        validate_path_for_deletion "$HOME/Library/Caches/com.example.State" || rc=$?
    fi
    [[ $rc -eq 130 ]] || { echo "$probe returned $rc"; exit 1; }
    if shopt -q dotglob; then echo "$probe enabled dotglob"; exit 1; fi
    shopt -q failglob || exit 1
    [[ "$GLOBIGNORE" == '*.db:temp-*' ]] || exit 1
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
