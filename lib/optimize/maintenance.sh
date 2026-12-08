#!/bin/bash
# System Configuration Maintenance Module.
# Fix broken preferences and login items.

set -euo pipefail

_preference_plist_is_protected() {
    local plist_file="$1"
    local protect_loginwindow="${2:-false}"
    local filename="${plist_file##*/}"

    case "$filename" in
        com.apple.* | .GlobalPreferences*)
            return 0
            ;;
        loginwindow.plist)
            [[ "$protect_loginwindow" == "true" ]]
            return
            ;;
    esac

    return 1
}

# Lint through the system binary by absolute path: a PATH shim must never
# decide whether a user preference file is corrupt. Tests replace this
# function to count probes.
_mole_plutil_lint() {
    /usr/bin/plutil -lint "$@"
}

_repair_preference_plists_lint_batch() {
    local protect_loginwindow="$1"
    local deadline="$2"
    shift 2
    local -a batch=("$@")
    local count=${#batch[@]}
    [[ $count -gt 0 ]] || return 0

    if [[ $SECONDS -ge $deadline ]]; then
        return 2
    fi

    if _mole_plutil_lint "${batch[@]}" > /dev/null 2>&1; then
        return 0
    fi

    if ((count > 1)); then
        local half=$((count / 2))
        local rc=0
        _repair_preference_plists_lint_batch "$protect_loginwindow" "$deadline" "${batch[@]:0:$half}" || rc=$?
        [[ $rc -eq 0 ]] || return "$rc"
        _repair_preference_plists_lint_batch "$protect_loginwindow" "$deadline" "${batch[@]:$half}" || return $?
        return 0
    fi

    local candidate="${batch[0]}"
    [[ -f "$candidate" ]] || return 0
    _preference_plist_is_protected "$candidate" "$protect_loginwindow" && return 0

    # A file the current user cannot read is unknown, never corrupt.
    # Deleting it would destroy settings that may be perfectly valid.
    if [[ ! -r "$candidate" ]]; then
        debug_log "Kept unreadable preference plist: $candidate"
        if declare -f log_operation > /dev/null 2>&1; then
            log_operation "optimize" "SKIPPED" "$candidate" "unreadable preference"
        fi
        return 0
    fi
    _mole_plutil_lint "$candidate" > /dev/null 2>&1 && return 0
    if declare -f should_protect_path > /dev/null 2>&1 && should_protect_path "$candidate"; then
        return 0
    fi
    if declare -f is_path_whitelisted > /dev/null 2>&1 && is_path_whitelisted "$candidate"; then
        return 0
    fi
    if safe_remove "$candidate" true > /dev/null 2>&1; then
        debug_file_action "Removed corrupted preference" "$candidate"
        _repaired_broken_count=$((_repaired_broken_count + 1))
    fi
    return 0
}

_repair_preference_plists_in_dir() {
    local search_dir="$1"
    local maxdepth="$2"
    local protect_loginwindow="${3:-false}"
    [[ -d "$search_dir" ]] || {
        echo "0"
        return 0
    }

    local -a find_args=("$search_dir")
    if [[ "$maxdepth" -gt 0 ]]; then
        find_args+=("-maxdepth" "$maxdepth")
    fi
    find_args+=("-name" "*.plist" "-type" "f" "!" "-name" "com.apple.*" "!" "-name" ".GlobalPreferences*")
    if [[ "$protect_loginwindow" == "true" ]]; then
        find_args+=("!" "-name" "loginwindow.plist")
    fi

    # Preferences dirs can hold hundreds of thousands of plists (515k on one
    # Mac took 314s just to list), so lint 512-plist batches while find is
    # still listing and binary-split only failing batches; the HINT_SCAN budget
    # covers listing and linting together.
    # When the budget runs out, batches linted before it are already repaired.
    # That is allowed: no removal depends on the listing being complete. Each
    # one rests on evidence about that exact file alone, which must be readable,
    # fail plutil -lint on its own, and pass the protection and whitelist checks
    # right before removal. Stopping early only leaves later files for the next
    # run. Returns 1 when it stopped early so callers can report partial results.
    local deadline=$((SECONDS + ${MOLE_TIMEOUT_HINT_SCAN_SEC:-15}))
    local partial=0
    local batch_size=512
    local -a batch=()
    local _repaired_broken_count=0
    local plist_file="" batch_rc=0

    while IFS= read -r plist_file; do
        if [[ $SECONDS -ge $deadline ]]; then
            partial=1
            batch=()
            break
        fi
        [[ -f "$plist_file" ]] || continue
        _preference_plist_is_protected "$plist_file" "$protect_loginwindow" && continue
        batch+=("$plist_file")
        if ((${#batch[@]} >= batch_size)); then
            batch_rc=0
            _repair_preference_plists_lint_batch "$protect_loginwindow" "$deadline" "${batch[@]}" || batch_rc=$?
            batch=()
            if [[ $batch_rc -eq 2 ]]; then
                partial=1
                break
            fi
        fi
    done < <(command find "${find_args[@]}" 2> /dev/null || true)

    if [[ $partial -eq 0 && ${#batch[@]} -gt 0 ]]; then
        if [[ $SECONDS -ge $deadline ]]; then
            partial=1
        else
            batch_rc=0
            _repair_preference_plists_lint_batch "$protect_loginwindow" "$deadline" "${batch[@]}" || batch_rc=$?
            [[ $batch_rc -ne 2 ]] || partial=1
        fi
    fi

    echo "$_repaired_broken_count"
    return "$partial"
}

# Remove corrupted preference files.
# Prints the repaired count; returns 1 when a scan stopped at its time
# budget and the count is therefore partial.
fix_broken_preferences() {
    local prefs_dir="$HOME/Library/Preferences"
    [[ -d "$prefs_dir" ]] || return 0

    local broken_count=0
    local repaired_count=0
    local partial=0

    repaired_count=$(_repair_preference_plists_in_dir "$prefs_dir" 1 true) || partial=1
    broken_count=$((broken_count + repaired_count))

    # Check ByHost preferences recursively.
    repaired_count=$(_repair_preference_plists_in_dir "$prefs_dir/ByHost" 0 false) || partial=1
    broken_count=$((broken_count + repaired_count))

    echo "$broken_count"
    return "$partial"
}
