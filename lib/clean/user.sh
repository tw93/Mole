#!/bin/bash
# User Data Cleanup Module
set -euo pipefail

_mole_src="${BASH_SOURCE[0]}"
_mole_dir="${_mole_src%/*}"
[[ "$_mole_dir" == "$_mole_src" ]] && _mole_dir="."
_mole_user_module_dir="$(cd "$_mole_dir" && pwd)"
unset _mole_src _mole_dir
# shellcheck disable=SC1090
source "$_mole_user_module_dir/purge_shared.sh"
# shellcheck disable=SC1090
source "$_mole_user_module_dir/snapshots.sh"

_user_process_delete_guard_allows() {
    mole_clean_process_guard "$_MOLE_USER_PROCESS_GUARD_PROBE" "$_MOLE_USER_PROCESS_GUARD_FAMILY started"
}

_user_safe_clean_process_guarded() {
    local probe="$1"
    local family="$2"
    local display_name="$3"
    shift 3
    local _MOLE_USER_PROCESS_GUARD_PROBE="$probe"
    local _MOLE_USER_PROCESS_GUARD_FAMILY="$family"
    local _MOLE_CLEAN_GUARD_REASON="${family} started"

    if ! declare -f safe_clean_guarded > /dev/null 2>&1; then
        if ! _user_process_delete_guard_allows; then
            mole_report_guard_stop "$display_name" mole_defer_cleanup_family "$family"
            return 1
        fi
        safe_clean "$@"
        return $?
    fi

    local guarded_rc=0
    safe_clean_guarded _user_process_delete_guard_allows "$@" || guarded_rc=$?
    if [[ $guarded_rc -eq 75 ]]; then
        mole_report_guard_stop "$display_name" mole_defer_cleanup_family "$family"
        return 1
    fi
    return "$guarded_rc"
}

clean_trash() {
    if is_path_whitelisted "$HOME/.Trash"; then
        return 0
    fi
    stop_section_spinner

    # Without Full Disk Access ~/.Trash cannot be listed, so every count below
    # would read zero and Trash would be skipped without a word. Listing is the
    # only reliable probe: stat and -r both succeed under that block.
    if [[ -d "$HOME/.Trash" ]] && ! command ls -A "$HOME/.Trash" > /dev/null 2>&1; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Trash · skipped, grant Full Disk Access to your terminal"
        note_activity
        return 0
    fi

    # Always count and delete directly. The previous Finder AppleScript path
    # triggered macOS's "Show warning before emptying the Trash" dialog and
    # blocked mo clean on user confirmation. Volume Trashes
    # (/Volumes/*/.Trashes/<uid>/) are not handled here; mo clean only manages
    # the user's home Trash.
    local trash_count
    trash_count=$(command find "$HOME/.Trash" -mindepth 1 -maxdepth 1 -print0 2> /dev/null |
        tr -dc '\0' | wc -c | tr -d ' ' || echo "0")
    [[ "$trash_count" =~ ^[0-9]+$ ]] || trash_count="0"

    if [[ "$DRY_RUN" == "true" ]]; then
        if [[ $trash_count -gt 0 ]]; then
            local preview_count=0
            local trash_item
            # Each item is measured; one large folder takes over a second.
            start_section_spinner "Measuring Trash..."
            while IFS= read -r -d '' trash_item; do
                [[ -e "$trash_item" || -L "$trash_item" ]] || continue
                if is_path_whitelisted "$trash_item" 2> /dev/null ||
                    (declare -f holds_compiled_model_cache > /dev/null 2>&1 &&
                        holds_compiled_model_cache "$trash_item" 2> /dev/null); then
                    continue
                fi
                local trash_item_kb
                local size_rc=0
                trash_item_kb=$(get_path_size_kb "$trash_item" "" readable 2> /dev/null) || size_rc=$?
                # The real run empties an item whose sizing timed out or
                # failed, so the preview lists it instead of dropping it or
                # cancelling the later sections. Only a timeout leaves its size
                # unknown; a signal still cancels.
                mole_item_size_continues "$size_rc" || {
                    local trash_stop_rc=$?
                    stop_section_spinner
                    return "$trash_stop_rc"
                }
                local trash_size_known=true
                [[ $size_rc -eq 0 && "$trash_item_kb" =~ ^[0-9]+$ ]] || trash_item_kb=0
                mole_rc_timeout "$size_rc" && trash_size_known=false
                if (declare -f holds_compiled_model_cache > /dev/null 2>&1 &&
                    holds_compiled_model_cache "$trash_item" 2> /dev/null); then
                    continue
                fi
                # Same final predicate as the real sink, including the #1517
                # top-level Trash exemption, run after sizing so live-owner and
                # SQLite state is current. The recorder then skips its own
                # should_protect_path pass, which lacks that exemption.
                local validate_rc=0
                validate_path_for_deletion "$trash_item" 2> /dev/null || validate_rc=$?
                if mole_rc_timeout_or_signal "$validate_rc"; then
                    stop_section_spinner
                    _mole_record_clean_cancellation "$validate_rc"
                    return "$validate_rc"
                fi
                [[ $validate_rc -eq 0 ]] || continue
                if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                    local _MOLE_DRY_RUN_TARGET_PREVALIDATED=true
                    mole_record_user_sink_dry_run_target "$trash_item" "$trash_item_kb" 1 "$trash_size_known" || continue
                fi
                preview_count=$((preview_count + 1))
            done < <(command find "$HOME/.Trash" -mindepth 1 -maxdepth 1 -print0 2> /dev/null || true)
            stop_section_spinner
            if [[ $preview_count -gt 0 ]]; then
                echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Trash · would empty, $(mole_count_label "$preview_count" item)"
                note_activity
            fi
        fi
        return 0
    fi

    if [[ $trash_count -eq 0 ]]; then
        debug_log "Trash already empty"
        return 0
    fi

    if [[ -t 1 ]]; then
        MOLE_SPINNER_PREFIX="  " start_inline_spinner "Emptying trash..."
    fi

    local cleaned_count=0
    local cleaned_kb=0
    local skipped_count=0
    local processed_count=0
    local cancel_rc=0
    while IFS= read -r -d '' item; do
        # One measurement feeds both the run total and the log row.
        local item_kb size_rc=0
        item_kb=$(get_path_size_kb "$item" "" readable 2> /dev/null) || size_rc=$?
        mole_item_size_continues "$size_rc" || {
            cancel_rc=$size_rc
            break
        }
        [[ $size_rc -eq 0 && "$item_kb" =~ ^[0-9]+$ ]] || item_kb=0
        local rm_rc=0
        safe_remove "$item" true "$item_kb" || rm_rc=$?
        if [[ $rm_rc -eq 0 ]]; then
            cleaned_count=$((cleaned_count + 1))
            cleaned_kb=$((cleaned_kb + item_kb))
        elif mole_rc_signal "$rm_rc" || {
            mole_rc_timeout "$rm_rc" &&
                [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] &&
                mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"
        }; then
            cancel_rc="$rm_rc"
            if mole_rc_timeout "$rm_rc" && [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] &&
                mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"; then
                cancel_rc="$MOLE_CLEAN_CANCEL_STATUS"
            fi
            _mole_record_clean_cancellation "$cancel_rc"
            break
        else
            skipped_count=$((skipped_count + 1))
        fi
        # A Trash of 17,000 small folders took 18 minutes behind a bare
        # "Emptying trash..." that read as a hang (2026-10-30), so a long
        # run shows its count every 100 items. Without a spinner (no
        # terminal) the update returns before doing anything.
        processed_count=$((processed_count + 1))
        if [[ $trash_count -gt 100 && $((processed_count % 100)) -eq 0 ]]; then
            update_inline_spinner_message "Emptying trash... $processed_count/$trash_count" || true
        fi
    done < <(command find "$HOME/.Trash" -mindepth 1 -maxdepth 1 -print0 2> /dev/null || true)

    [[ -t 1 ]] && stop_inline_spinner

    # Items emptied before an interrupt still count.
    [[ $cleaned_count -eq 0 ]] || mole_add_cleaned_row "$cleaned_count" "$cleaned_kb"
    [[ $cancel_rc -eq 0 ]] || return "$cancel_rc"

    if [[ $cleaned_count -gt 0 ]]; then
        if [[ $skipped_count -gt 0 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Trash · removed $(mole_count_label "$cleaned_count" item), $skipped_count could not be removed"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Trash · emptied, $(mole_count_label "$cleaned_count" item)"
        fi
        note_activity
    elif [[ $skipped_count -gt 0 ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Trash · $(mole_count_label "$skipped_count" item) could not be removed"
        note_activity
    fi
}

# Check whether a candidate user-cache root overlaps an env-relocated tool home
# (CARGO_HOME, RUSTUP_HOME) so the generic ~/Library/Caches/* sweep never wipes
# tool binaries, credentials or installed toolchains when relocated there.
_user_cache_overlaps_relocated_tool_home() {
    local candidate="${1%/}"
    local candidate_physical="${2:-}"
    local raw_home trimmed home_physical candidate_probe home_probe
    for raw_home in "${CARGO_HOME:-}" "${RUSTUP_HOME:-}"; do
        [[ -n "$raw_home" && "$raw_home" == /* ]] || continue
        case "$raw_home" in
            *'/../'* | */.. | .. | *$'\n'* | *$'\r'*) continue ;;
        esac
        trimmed="${raw_home%/}"
        [[ -n "$trimmed" ]] || continue
        home_physical=""
        if [[ -d "$trimmed" ]]; then
            home_physical=$(cd -P "$trimmed" 2> /dev/null && pwd -P) || home_physical=""
        fi
        for candidate_probe in "$candidate" "$candidate_physical"; do
            [[ -n "$candidate_probe" ]] || continue
            for home_probe in "$trimmed" "$home_physical"; do
                [[ -n "$home_probe" ]] || continue
                case "$home_probe" in
                    "$candidate_probe" | "$candidate_probe"/*) return 0 ;;
                esac
                case "$candidate_probe" in
                    "$home_probe"/*) return 0 ;;
                esac
            done
        done
    done
    return 1
}

# Re-resolve the Deno root at the deletion boundary and refuse any candidate
# that has become it, or that now contains it. Excluding the root while the
# candidate list is built only proves where it pointed at that moment: a
# symlinked DENO_DIR retargeted afterwards makes the sink delete whatever the
# root points at now. Failing closed here costs one skipped cache directory;
# guessing costs the user's Deno state.
_user_cache_deno_delete_guard() {
    local candidate="${1:-}"
    [[ -n "$candidate" ]] || return 1

    local deno_root=""
    deno_root=$(mole_deno_cache_root 2> /dev/null) || return 1

    local candidate_physical=""
    if [[ -d "$candidate" ]]; then
        candidate_physical=$(cd -P "$candidate" 2> /dev/null && pwd -P) || return 1
    fi
    if _user_cache_overlaps_relocated_tool_home "$candidate" "$candidate_physical"; then
        return 1
    fi
    local deno_physical=""
    if [[ -d "$deno_root" ]]; then
        deno_physical=$(cd -P "$deno_root" 2> /dev/null && pwd -P) || return 1
    fi

    local candidate_probe deno_probe
    for candidate_probe in "$candidate" "$candidate_physical"; do
        [[ -n "$candidate_probe" ]] || continue
        for deno_probe in "$deno_root" "$deno_physical"; do
            [[ -n "$deno_probe" ]] || continue
            # The candidate is the root, sits inside it, or contains it.
            case "$deno_probe" in
                "$candidate_probe" | "$candidate_probe"/*) return 1 ;;
            esac
            case "$candidate_probe" in
                "$deno_probe"/*) return 1 ;;
            esac
        done
    done
    return 0
}

# Chromium keeps a profile's live HTTP cache at the same path under
# ~/Library/Caches as the profile under Application Support (Brave's
# BraveSoftware/Brave-Browser, Microsoft Edge, Vivaldi, Arc/User Data,
# Dia/User Data, Chromium), and holds a SingletonLock in its user-data folder
# while it runs. The live-owner gate in file_ops.sh asks only about reverse-DNS
# cache names, so for a plain one this walks the cache root and the two levels
# below it and asks the lock at the same place under Application Support (the
# one to three levels app_support_path_held_by_singleton reads), listing no
# Application Support folder. It descends only where the Application Support
# mirror exists and never through a link, so a large cache such as Yarn's or a
# folder linked to another volume costs one stat. Returns 0 while a lock names
# a live pid or cannot be read.
_user_cache_root_held_by_singleton() {
    local cache_root="${1%/}"
    local caches="$HOME/Library/Caches"
    case "$cache_root" in
        "$caches"/?*) ;;
        *) return 1 ;;
    esac
    local first="${cache_root#"$caches"/}"
    [[ "${first%%/*}" != *.* ]] || return 1
    local support="$HOME/Library/Application Support"
    local -a lock_level=("$cache_root") lock_next=()
    local depth folder mirror child
    for depth in 0 1 2; do
        lock_next=()
        for folder in "${lock_level[@]}"; do
            [[ -d "$folder" && ! -L "$folder" ]] || continue
            mirror="$support/${folder#"$caches"/}"
            [[ -d "$mirror" ]] || continue
            app_support_dir_in_use "$mirror" && return 0
            [[ $depth -lt 2 ]] || continue
            for child in "$folder"/*/; do
                lock_next+=("${child%/}")
            done
        done
        [[ ${#lock_next[@]} -gt 0 ]] || return 1
        lock_level=("${lock_next[@]}")
    done
    return 1
}

# Return 0 if a user cache root directly is or shallowly holds a UNIX socket
# (so daemon tools such as cua-driver or docker-secrets-engine keep their
# active socket paths), 1 when conclusively socket-free, or signal status >=128.
_user_cache_holds_socket() {
    local candidate="${1:-}"
    [[ -S "$candidate" ]] && return 0
    [[ -d "$candidate" && ! -L "$candidate" ]] || return 1
    local sock_path="" find_rc=0
    sock_path=$(run_with_timeout "${MOLE_TIMEOUT_MEDIUM_PROBE_SEC:-2}" \
        "$FIND_BSD" "$candidate" -maxdepth 2 -type s -print -quit 2> /dev/null) || find_rc=$?
    if mole_rc_signal "$find_rc"; then
        return "$find_rc"
    fi
    [[ $find_rc -eq 0 && -z "$sock_path" ]] && return 1
    return 0
}

# Batch-scan candidate user cache directories for shallow UNIX sockets in a single
# find invocation so clean_user_essentials does not fork run_with_timeout + find
# once per folder during batch filtering. Sets _MOLE_USER_CACHE_SOCKET_BATCH_READY
# and _MOLE_USER_CACHE_SOCKET_MATCHES in the caller scope. On timeout or find
# failure, leaves batch-ready false so _user_cache_delete_guard falls back to
# per-directory probing; signals propagate immediately.
_user_cache_batch_scan_sockets() {
    _MOLE_USER_CACHE_SOCKET_BATCH_READY=false
    _MOLE_USER_CACHE_SOCKET_MATCHES=$'\n'
    local -a dir_targets=()
    local candidate
    for candidate in "$@"; do
        if [[ -S "$candidate" ]]; then
            _MOLE_USER_CACHE_SOCKET_MATCHES+="${candidate}"$'\n'
        elif [[ -d "$candidate" && ! -L "$candidate" ]]; then
            dir_targets+=("$candidate")
        fi
    done

    if [[ ${#dir_targets[@]} -eq 0 ]]; then
        _MOLE_USER_CACHE_SOCKET_BATCH_READY=true
        return 0
    fi

    local sock_output="" find_rc=0
    sock_output=$(run_with_timeout "${MOLE_TIMEOUT_MEDIUM_PROBE_SEC:-2}" \
        "$FIND_BSD" "${dir_targets[@]}" -maxdepth 2 -type s -print 2> /dev/null) || find_rc=$?
    if mole_rc_signal "$find_rc"; then
        return "$find_rc"
    fi
    [[ $find_rc -eq 0 ]] || return 0

    if [[ -n "$sock_output" ]]; then
        local sock_path dir_target
        while IFS= read -r sock_path; do
            [[ -n "$sock_path" ]] || continue
            for dir_target in "${dir_targets[@]}"; do
                case "$sock_path" in
                    "$dir_target" | "$dir_target"/*)
                        if [[ "$_MOLE_USER_CACHE_SOCKET_MATCHES" != *$'\n'"$dir_target"$'\n'* ]]; then
                            _MOLE_USER_CACHE_SOCKET_MATCHES+="${dir_target}"$'\n'
                        fi
                        break
                        ;;
                esac
            done
        done <<< "$sock_output"
    fi

    _MOLE_USER_CACHE_SOCKET_BATCH_READY=true
    return 0
}

# Final-sink callback for User app cache removals: keep Deno/tool-home guards
# and recheck shallow sockets after sizing before safe_remove unlinks.
_user_cache_final_guard() {
    local candidate="${1:-}"
    _user_cache_deno_delete_guard "$candidate" || return $?
    local sock_rc=0
    _user_cache_holds_socket "$candidate" || sock_rc=$?
    if [[ $sock_rc -eq 0 ]]; then
        return 1
    elif mole_rc_signal "$sock_rc"; then
        return "$sock_rc"
    fi
    [[ -z "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]] || _mole_claude_desktop_candidate_allowed "$candidate"
}

# Delete-time callback for the User app cache sweep: the Deno root check, whose
# refusal stops the batch, then shallow UNIX sockets and the browser lock of
# this root, whose refusals skip only this candidate.
_user_cache_delete_guard() {
    local candidate="${1:-}"
    _MOLE_SAFE_CLEAN_SKIP_PATH=""
    _user_cache_deno_delete_guard "$candidate" || return $?
    if [[ "${_MOLE_USER_CACHE_SOCKET_BATCH_READY:-false}" == "true" ]]; then
        if [[ -S "$candidate" || "${_MOLE_USER_CACHE_SOCKET_MATCHES:-}" == *$'\n'"$candidate"$'\n'* ]]; then
            _MOLE_SAFE_CLEAN_SKIP_PATH="$candidate"
            return 1
        fi
    else
        local sock_rc=0
        _user_cache_holds_socket "$candidate" || sock_rc=$?
        if [[ $sock_rc -eq 0 ]]; then
            _MOLE_SAFE_CLEAN_SKIP_PATH="$candidate"
            return 1
        elif mole_rc_signal "$sock_rc"; then
            return "$sock_rc"
        fi
    fi
    if ! _user_cache_root_held_by_singleton "$candidate"; then
        if [[ -z "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]] || _mole_claude_desktop_candidate_allowed "$candidate"; then
            return 0
        fi
    fi
    _MOLE_SAFE_CLEAN_SKIP_PATH="$candidate"
    return 1
}

# Log globs must never enumerate through redirected roots. Bind the directories
# before enumeration and again after sizing and at the last deletion boundary.
_user_log_delete_guard() {
    local candidate="$1"
    [[ ! -L "$_MOLE_USER_LOG_ROOT" ]] || return 1
    _mole_path_matches_identity "$_MOLE_USER_LOG_ROOT" \
        "$_MOLE_USER_LOG_PARENT" "$_MOLE_USER_LOG_PARENT_ID" "$_MOLE_USER_LOG_ROOT_ID" || return 1
    if [[ "${candidate%/*}" == "$_MOLE_USER_LOG_ROOT/DiagnosticReports" ]]; then
        [[ -n "$_MOLE_USER_REPORTS_ID" && ! -L "$_MOLE_USER_LOG_ROOT/DiagnosticReports" ]] || return 1
        _mole_path_matches_identity "$_MOLE_USER_LOG_ROOT/DiagnosticReports" \
            "$_MOLE_USER_REPORTS_PARENT" "$_MOLE_USER_LOG_ROOT_ID" "$_MOLE_USER_REPORTS_ID" || return 1
    else
        [[ "${candidate%/*}" == "$_MOLE_USER_LOG_ROOT" ]] || return 1
    fi
    if [[ -n "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]] && ! _mole_claude_desktop_candidate_allowed "$candidate"; then
        _MOLE_SAFE_CLEAN_SKIP_PATH="$candidate"
        return 1
    fi
}

_clean_user_log_directory() {
    local _MOLE_USER_LOG_ROOT="$1"
    local label="$2" ancestor="$1"
    [[ -d "$ancestor" ]] || return 0
    # HOME may have a canonical system alias; roots below it must be physical.
    while [[ "$ancestor" != "$HOME" ]]; do
        [[ "$ancestor" == "$HOME/"* && ! -L "$ancestor" ]] || return 0
        ancestor="${ancestor%/*}"
    done
    _mole_snapshot_path_identity "$_MOLE_USER_LOG_ROOT" || return 0
    local _MOLE_USER_LOG_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
    local _MOLE_USER_LOG_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    local _MOLE_USER_LOG_ROOT_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
    local _MOLE_USER_REPORTS_ID="" _MOLE_USER_REPORTS_PARENT=""
    local reports="$_MOLE_USER_LOG_ROOT/DiagnosticReports"
    local -a targets=()
    local entry
    for entry in "$_MOLE_USER_LOG_ROOT"/*; do
        [[ -e "$entry" || -L "$entry" ]] || continue
        if [[ -n "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]] && ! _mole_claude_desktop_candidate_allowed "$entry"; then
            continue
        fi
        if [[ "$_MOLE_USER_LOG_ROOT" == "$HOME/Library/Logs" && "$entry" == "$reports" ]]; then
            # Keep the crash-report directory itself (#1689), including a link.
            if [[ -d "$reports" && ! -L "$reports" ]] && _mole_snapshot_path_identity "$reports"; then
                _MOLE_USER_REPORTS_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
                _MOLE_USER_REPORTS_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
                local report
                for report in "$reports"/*; do
                    [[ -e "$report" || -L "$report" ]] && targets+=("$report")
                done
            fi
            continue
        fi
        targets+=("$entry")
    done
    [[ ${#targets[@]} -gt 0 ]] || return 0
    local _MOLE_SAFE_REMOVE_FINAL_GUARD=_user_log_delete_guard
    local clean_rc=0
    safe_clean_guarded _user_log_delete_guard "${targets[@]}" "$label" || clean_rc=$?
    if mole_rc_timeout_or_signal "$clean_rc"; then
        return "$clean_rc"
    fi
    return 0
}

clean_user_essentials() {
    start_section_spinner "Scanning caches..."
    # Deno's default root sits inside the otherwise broad user-cache sweep,
    # but `deno clean` removes the entire DENO_DIR, including origin storage
    # and downloaded runtime payloads. Keep the effective root for review and
    # clean every sibling through the normal funnel.
    local deno_cache_root=""
    local deno_cache_root_valid=true
    if ! deno_cache_root=$(mole_deno_cache_root 2> /dev/null); then
        # An explicitly broad or malformed DENO_DIR is not safe to report as a
        # cache root, but sweeping past an unresolved owner root is worse.
        # Keep the generic cache batch empty and continue with the other user
        # cleanup categories.
        deno_cache_root_valid=false
    fi
    local deno_physical_root=""
    if [[ "$deno_cache_root_valid" == "true" && -d "$deno_cache_root" ]]; then
        deno_physical_root=$(cd -P "$deno_cache_root" 2> /dev/null && pwd -P) || deno_physical_root=""
    fi
    local -a user_cache_targets=()
    local user_cache_target
    local caches_physical_root=""
    if [[ -d "$HOME/Library/Caches" ]]; then
        caches_physical_root=$(cd -P "$HOME/Library/Caches" 2> /dev/null && pwd -P) || caches_physical_root=""
    fi
    if [[ "$deno_cache_root_valid" == "true" ]]; then
        for user_cache_target in "$HOME/Library/Caches"/*; do
            [[ -e "$user_cache_target" || -L "$user_cache_target" ]] || continue
            if [[ -n "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]] && ! _mole_claude_desktop_candidate_allowed "$user_cache_target"; then
                continue
            fi
            # Google holds Chrome's live HTTP cache, which clean_browsers
            # cleans only after Chrome quits; Android Studio has its own row.
            # Swept whole, it went while Chrome ran and failed every run
            # (seven times in one 2026-10-28 bundle), like Mole Mac's
            # coveredCachePrefixes. mbx holds a Rust build cache's cargo
            # shims, scheduler leases and the live target folders checkouts
            # link into, and evicts to its own size budget; swept whole it
            # broke builds, so it stays out like Mole Mac's protected root.
            # Homebrew's api/ holds formula_names.txt and cask_names.txt that
            # zsh completion rebuilds from (#2110); the Homebrew section runs
            # `brew cleanup` for downloads, like Mole Mac's downloads-only row.
            case "${user_cache_target##*/}" in
                # The Browsers row owns Ardia's Chromium caches. Keep its Sparkle state.
                # It owns Dew's caches, one of which holds an Accounts folder.
                # TypeScript's typings cache and node-gyp's headers cache are owned by clean_dev_frontend.
                # mise's is owned by clean_dev_mise: its own command, or a running-owner check.
                Google | mbx | mise | Homebrew | com.ardia.browser | Dew | com.dewbrowser.macos | typescript | TypeScript | node-gyp) continue ;;
            esac
            # Another Chromium browser keeps its live cache in a plain folder
            # here the way Chrome does under Google; leave it while that
            # browser runs and sweep it as before once it quits.
            if _user_cache_root_held_by_singleton "$user_cache_target"; then
                debug_log "User app cache: kept ${user_cache_target##*/}, its app is running"
                continue
            fi
            case "$deno_cache_root" in
                "$user_cache_target" | "$user_cache_target"/*) continue ;;
            esac
            local user_cache_physical_target=""
            if [[ -L "$user_cache_target" || -z "$caches_physical_root" ]]; then
                if [[ -d "$user_cache_target" ]]; then
                    user_cache_physical_target=$(cd -P "$user_cache_target" 2> /dev/null && pwd -P) ||
                        user_cache_physical_target=""
                fi
            elif [[ -d "$user_cache_target" ]]; then
                user_cache_physical_target="${caches_physical_root%/}/${user_cache_target##*/}"
            fi
            if _user_cache_overlaps_relocated_tool_home "$user_cache_target" "$user_cache_physical_target"; then
                debug_log "User app cache: kept ${user_cache_target##*/}, holds relocated Rust tool home"
                continue
            fi
            if [[ -n "$deno_physical_root" && -n "$user_cache_physical_target" ]]; then
                case "$deno_physical_root" in
                    "$user_cache_physical_target" | "$user_cache_physical_target"/*) continue ;;
                esac
            fi
            user_cache_targets+=("$user_cache_target")
        done
    fi
    if [[ ${#user_cache_targets[@]} -gt 0 ]]; then
        local _MOLE_USER_CACHE_SOCKET_BATCH_READY=false
        local _MOLE_USER_CACHE_SOCKET_MATCHES=$'\n'
        local batch_sock_rc=0
        _user_cache_batch_scan_sockets "${user_cache_targets[@]}" || batch_sock_rc=$?
        if mole_rc_signal "$batch_sock_rc"; then
            stop_section_spinner
            return "$batch_sock_rc"
        fi
        local user_cache_rc=0
        # Ask twice on purpose: safe_clean_guarded filters the batch, and the
        # sink guard re-asks after every other check, immediately before rm,
        # because safe_remove does real work between the two.
        local _MOLE_SAFE_REMOVE_FINAL_GUARD=_user_cache_final_guard
        safe_clean_guarded _user_cache_delete_guard \
            "${user_cache_targets[@]}" "User app cache" || user_cache_rc=$?
        if [[ $user_cache_rc -eq 75 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} User app cache · stopped (Deno root changed during cleanup)"
            note_activity
        fi
    elif [[ "$deno_cache_root_valid" != "true" ]]; then
        # Refusing here is right, but staying silent about it is not: the whole
        # category would just be missing from the section. Name the cause the
        # way every other guard in this file does.
        echo -e "  ${GRAY}${ICON_WARNING}${NC} User app cache · stopped (DENO_DIR unresolved)"
        note_activity
    fi
    stop_section_spinner

    _clean_user_log_directory "$HOME/Library/Logs" "User app logs" || return $?

    clean_trash
    stop_section_spinner

    # Recent items
    _clean_recent_items

    # Mail downloads
    _clean_mail_downloads
}

# Internal: Remove recent items lists.
_clean_recent_items() {
    local shared_dir="$HOME/Library/Application Support/com.apple.sharedfilelist"
    local -a recent_lists=(
        "$shared_dir/com.apple.LSSharedFileList.RecentApplications.sfl2"
        "$shared_dir/com.apple.LSSharedFileList.RecentDocuments.sfl2"
        "$shared_dir/com.apple.LSSharedFileList.RecentServers.sfl2"
        "$shared_dir/com.apple.LSSharedFileList.RecentHosts.sfl2"
        "$shared_dir/com.apple.LSSharedFileList.RecentApplications.sfl"
        "$shared_dir/com.apple.LSSharedFileList.RecentDocuments.sfl"
        "$shared_dir/com.apple.LSSharedFileList.RecentServers.sfl"
        "$shared_dir/com.apple.LSSharedFileList.RecentHosts.sfl"
    )
    if [[ -d "$shared_dir" ]]; then
        for sfl_file in "${recent_lists[@]}"; do
            [[ -e "$sfl_file" ]] && safe_clean "$sfl_file" "Recent items list" || true
        done
    fi
    safe_clean ~/Library/Preferences/com.apple.recentitems.plist "Recent items preferences" || true
}

_incomplete_download_delete_guard_allows() {
    local path="$1"
    _mole_snapshot_path_identity "$path" || return 2
    local expected_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
    local expected_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    local expected_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"

    local open_state=0
    _mole_paths_have_open_handle "$path" || open_state=$?
    if mole_rc_timeout_or_signal "$open_state"; then
        _mole_record_clean_cancellation "$open_state"
        return "$open_state"
    fi
    [[ $open_state -eq 1 ]] || return 1
    _mole_path_matches_identity \
        "$path" "$expected_parent" "$expected_parent_id" "$expected_target_id" || return 2

    _MOLE_SAFE_CLEAN_BOUND_PATH="$path"
    _MOLE_SAFE_CLEAN_EXPECTED_PARENT="$expected_parent"
    _MOLE_SAFE_CLEAN_EXPECTED_PARENT_ID="$expected_parent_id"
    _MOLE_SAFE_CLEAN_EXPECTED_TARGET_ID="$expected_target_id"
    return 0
}

# Internal: Clean incomplete browser downloads only after a complete open-file
# view says the exact file is idle. The guarded cleanup repeats the probe after
# sizing, and safe_remove repeats it again at the real deletion boundary.
_clean_incomplete_downloads() {
    [[ -d "$HOME/Downloads" ]] || return 0

    local -a extensions=("download" "crdownload" "part")
    local -a labels=("Safari incomplete downloads" "Chrome incomplete downloads" "Partial incomplete downloads")
    local i=0
    for ext in "${extensions[@]}"; do
        local label="${labels[$i]}"
        i=$((i + 1))
        for f in "$HOME/Downloads/"*."$ext"; do
            [[ -e "$f" ]] || continue
            local open_state=0
            _mole_paths_have_open_handle "$f" || open_state=$?
            if mole_rc_timeout_or_signal "$open_state"; then
                _mole_record_clean_cancellation "$open_state"
                return 0
            fi
            if [[ $open_state -eq 0 ]]; then
                echo -e "  ${GRAY}${ICON_WARNING}${NC} Skipping active download: $(basename "$f")"
                note_activity
                continue
            fi
            if [[ $open_state -eq 2 ]]; then
                echo -e "  ${GRAY}${ICON_WARNING}${NC} Skipping incomplete download (open-file check unavailable): $(basename "$f")"
                note_activity
                continue
            fi
            local guarded_rc=0
            safe_clean_guarded _incomplete_download_delete_guard_allows \
                "$f" "$label" || guarded_rc=$?
            if mole_rc_timeout_or_signal "$guarded_rc"; then
                _mole_record_clean_cancellation "$guarded_rc"
                return 0
            fi
            if [[ $guarded_rc -eq 75 ]]; then
                echo -e "  ${GRAY}${ICON_WARNING}${NC} Skipping incomplete download after final open-file check: $(basename "$f")"
                note_activity
            fi
        done
    done
}

# Mail writes one folder per opened attachment under Mail Downloads and puts
# the copy inside it. Only a copy nobody touched is Mail's to recreate: a file
# saved over keeps a modification time later than its creation, and a file
# saved beside it (an export, a Save As, an Office lock file) is born after the
# folder or moves the folder's own modification time. Either may be the only
# place an edit lives, so the folder must be older than the age window and
# neither it nor the file may have been written since Mail created them. The
# same predicate as Mole Mac's MailDownloadsPolicy, asked again at the sink.
_mail_attachment_is_untouched_copy() {
    local path="$1" root="$2" age_days="$3"
    local rel="${path#"$root"/}"
    [[ "$rel" != "$path" && "$rel" == */* ]] || return 1
    local folder_name="${rel%%/*}" file_name="${rel#*/}"
    [[ -n "$folder_name" && -n "$file_name" && "$file_name" != */* ]] || return 1
    [[ "$folder_name" != .* && "$file_name" != .* ]] || return 1
    local ancestor="$root"
    while [[ "$ancestor" != "$HOME" ]]; do
        [[ "$ancestor" == "$HOME/"* && ! -L "$ancestor" ]] || return 1
        ancestor="${ancestor%/*}"
    done

    local file_info="" folder_info=""
    file_info=$("$STAT_BSD" -f '%HT|%l|%u|%B|%m' "$path" 2> /dev/null) || return 1
    folder_info=$("$STAT_BSD" -f '%HT|%B|%m' "$root/$folder_name" 2> /dev/null) || return 1
    local f_type f_links f_uid f_birth f_mtime d_type d_birth d_mtime
    IFS='|' read -r f_type f_links f_uid f_birth f_mtime <<< "$file_info"
    IFS='|' read -r d_type d_birth d_mtime <<< "$folder_info"
    [[ "$f_type" == "Regular File" && "$d_type" == "Directory" ]] || return 1
    [[ "$f_links" == "1" && "$f_uid" == "$UID" ]] || return 1
    local value
    for value in "$f_birth" "$f_mtime" "$d_birth" "$d_mtime" "$age_days"; do
        [[ "$value" =~ ^[0-9]+$ ]] || return 1
    done
    local now=""
    now=$(date +%s 2> /dev/null) || return 1
    [[ "$now" =~ ^[0-9]+$ ]] || return 1
    # Writing the copy itself can take a moment, hence two seconds of slack.
    ((f_birth > 0 && f_mtime <= f_birth + 2)) || return 1
    ((d_birth > 0 && d_birth < now - age_days * 86400)) || return 1
    ((f_birth <= d_birth + 2 && d_mtime <= d_birth + 2)) || return 1
}

_mail_attachment_delete_guard() {
    _mail_attachment_is_untouched_copy "$1" "$_MOLE_MAIL_GUARD_ROOT" "$_MOLE_MAIL_GUARD_AGE_DAYS"
}

# Internal: Clean old mail downloads.
_clean_mail_downloads() {
    local mail_age_days=${MOLE_MAIL_AGE_DAYS:-}
    if ! [[ "$mail_age_days" =~ ^[0-9]+$ ]]; then
        mail_age_days=30
    fi

    local -a mail_dirs=(
        "$HOME/Library/Mail Downloads"
        "$HOME/Library/Containers/com.apple.mail/Data/Library/Mail Downloads"
    )
    # Probe Mail only when there is something to clean, so an unknown process
    # state never prints a stop line for a directory that does not exist.
    [[ -d "${mail_dirs[0]}" || -d "${mail_dirs[1]}" ]] || return 0

    local _MOLE_CLEAN_GUARD_REASON=""
    if ! mole_clean_process_guard _mail_process_state "Mail started"; then
        mole_report_guard_stop "Mail Downloads" debug_log "Mail is running, skipping Mail Downloads cleanup"
        return 0
    fi
    local count=0
    local cleaned_kb=0
    local spinner_active=false
    local dry_run_mode=false
    [[ "${DRY_RUN:-false}" == "true" || "${MOLE_DRY_RUN:-0}" == "1" ]] && dry_run_mode=true
    for target_path in "${mail_dirs[@]}"; do
        if [[ -d "$target_path" ]]; then
            if [[ "$spinner_active" == "false" && -t 1 ]]; then
                start_section_spinner "Cleaning old Mail attachments..."
                spinner_active=true
            fi
            local dir_size_kb=0
            local size_rc=0
            dir_size_kb=$(get_path_size_kb "$target_path") || size_rc=$?
            if [[ $size_rc -ne 0 ]]; then
                if [[ $size_rc -lt 128 ]]; then
                    # A Mail Downloads directory that cannot be sized must not
                    # end the whole run, whether the probe stalled past its
                    # timeout (124) or the protected container refused it
                    # outright (du exits 1 immediately under TCC, the #1366
                    # shape): skip this one target and keep cleaning. Only a
                    # signal keeps its cancellation semantics.
                    [[ "$spinner_active" == "true" ]] && stop_section_spinner
                    spinner_active=false
                    echo -e "  ${GRAY}${ICON_WARNING}${NC} Mail Downloads · skipped (sizing unavailable)"
                    note_activity
                    continue
                fi
                _mole_record_clean_cancellation "$size_rc"
                [[ "$spinner_active" == "true" ]] && stop_section_spinner
                return "$size_rc"
            fi
            if ! [[ "$dir_size_kb" =~ ^[0-9]+$ ]]; then
                dir_size_kb=0
            fi
            local min_kb="${MOLE_MAIL_DOWNLOADS_MIN_KB:-}"
            if ! [[ "$min_kb" =~ ^[0-9]+$ ]]; then
                min_kb=5120
            fi
            if [[ "$dir_size_kb" -lt "$min_kb" ]]; then
                continue
            fi
            local _MOLE_MAIL_GUARD_ROOT="$target_path"
            local _MOLE_MAIL_GUARD_AGE_DAYS="$mail_age_days"
            while IFS= read -r -d '' file_path; do
                if _mail_attachment_is_untouched_copy "$file_path" "$target_path" "$mail_age_days" &&
                    _mole_snapshot_path_identity "$file_path"; then
                    local file_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
                    local file_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
                    local file_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
                    local file_size_kb
                    size_rc=0
                    file_size_kb=$(get_path_size_kb "$file_path") || size_rc=$?
                    if [[ $size_rc -ne 0 ]]; then
                        if [[ $size_rc -lt 128 ]]; then
                            debug_log "Mail attachment sizing failed (rc=$size_rc), skipping: $file_path"
                            continue
                        fi
                        _mole_record_clean_cancellation "$size_rc"
                        [[ "$spinner_active" == "true" ]] && stop_section_spinner
                        return "$size_rc"
                    fi
                    local remove_rc=1
                    if [[ "$dry_run_mode" == "true" ]]; then
                        if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                            mole_record_user_sink_dry_run_target "$file_path" "$file_size_kb" 1 true || continue
                        fi
                        MOLE_DRY_RUN=1 safe_remove "$file_path" true "$file_size_kb" && remove_rc=0
                    elif _MOLE_SAFE_REMOVE_FINAL_GUARD=_mail_attachment_delete_guard safe_remove \
                        "$file_path" true "$file_size_kb" "" \
                        "$file_parent" "$file_parent_id" "$file_target_id"; then
                        remove_rc=0
                    fi
                    if [[ $remove_rc -eq 0 ]]; then
                        count=$((count + 1))
                        cleaned_kb=$((cleaned_kb + file_size_kb))
                    fi
                fi
            done < <(command find "$target_path" -mindepth 2 -maxdepth 2 -type f -print0 2> /dev/null || true)
        fi
    done
    if [[ "$spinner_active" == "true" ]]; then
        stop_section_spinner
    fi
    if [[ $count -gt 0 ]]; then
        local cleaned_mb
        cleaned_mb=$(echo "$cleaned_kb" | awk '{printf "%.1f", $1/1024}' || echo "0.0")
        if [[ "$dry_run_mode" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Would clean $count mail attachments older than ${mail_age_days}d, about ${cleaned_mb}MB"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Cleaned $count mail attachments older than ${mail_age_days}d, about ${cleaned_mb}MB"
            mole_add_cleaned_row "$count" "$cleaned_kb"
        fi
        note_activity
    fi
}

# Chrome, Edge, and Brave are all Chromium: same versioned framework layout
# (Contents/Frameworks/<X>.framework/Versions with a Current symlink), same
# keep-Current + keep-newer-staged-update rules, same removal and accounting.
# Only four facts differ per browser, so they are parameters here and the three
# public functions below are thin wrappers.
#
# clean_edge_updater_old_versions is deliberately NOT routed through this: it
# keeps the latest by `sort -V` (no Current symlink at all) and never escalates
# to a sudo removal. Merging it would change its semantics.
_clean_chromium_old_versions() {
    local label="$1"
    local framework="$2"
    local running_probe="$3"
    shift 3
    local -a app_paths=("$@")

    local app_path versions_dir
    local cleaned_count=0
    local total_size=0
    local cleaned_any=false
    local stopped_reason=""
    for app_path in "${app_paths[@]}"; do
        [[ -d "$app_path" ]] || continue

        # Every silent skip below logs its reason: "old versions not removed"
        # reports are undiagnosable without knowing which gate bailed (#1216).
        versions_dir="$app_path/Contents/Frameworks/$framework/Versions"
        if [[ ! -d "$versions_dir" ]]; then
            debug_log "${label} old versions: no Versions dir at $versions_dir"
            continue
        fi

        local current_link="$versions_dir/Current"
        if [[ ! -L "$current_link" ]]; then
            debug_log "${label} old versions: no Current symlink in $versions_dir"
            continue
        fi

        local current_version
        current_version=$(readlink "$current_link" 2> /dev/null || true)
        current_version="${current_version##*/}"
        if [[ -z "$current_version" ]]; then
            debug_log "${label} old versions: Current symlink unreadable"
            continue
        fi

        # Verify the Current symlink target exists. If broken, skip to avoid
        # accidentally deleting the active browser version.
        if [[ ! -d "$versions_dir/$current_version" ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} ${label} old versions · skipped (Current symlink broken)"
            note_activity
            continue
        fi

        # Keep a version newer than Current: it is a freshly staged auto-update
        # that Current will point at on next launch.
        local newest_version=""
        local newest_mtime=0
        local current_mtime
        current_mtime=$("$STAT_BSD" -f%m "$versions_dir/$current_version" 2> /dev/null || echo "0")
        [[ "$current_mtime" =~ ^[0-9]+$ ]] || current_mtime=0

        local -a old_versions=()
        local dir name
        for dir in "$versions_dir"/*; do
            [[ -d "$dir" && ! -L "$dir" ]] || continue
            name=$(basename "$dir")
            [[ "$name" == "Current" ]] && continue
            local mtime
            mtime=$("$STAT_BSD" -f%m "$dir" 2> /dev/null || echo "0")
            if [[ "$mtime" =~ ^[0-9]+$ ]] && [[ "$mtime" -gt "$newest_mtime" ]]; then
                newest_mtime="$mtime"
                newest_version="$name"
            fi
        done
        if [[ "$newest_mtime" -le "$current_mtime" ]]; then
            newest_version=""
        elif [[ -n "$newest_version" ]]; then
            debug_log "${label} old versions: keeping $newest_version (staged auto-update newer than Current=$current_version)"
        fi

        for dir in "$versions_dir"/*; do
            [[ -d "$dir" && ! -L "$dir" ]] || continue
            name=$(basename "$dir")
            [[ "$name" == "Current" ]] && continue
            [[ "$name" == "$current_version" ]] && continue
            [[ -n "$newest_version" && "$name" == "$newest_version" ]] && continue
            if should_protect_path "$dir" || is_path_whitelisted "$dir" || holds_compiled_model_cache "$dir"; then
                continue
            fi
            old_versions+=("$dir")
        done

        if [[ ${#old_versions[@]} -eq 0 ]]; then
            debug_log "${label} old versions: nothing to remove in $versions_dir (Current=$current_version)"
            continue
        fi

        local process_state=0
        "$running_probe" || process_state=$?
        if [[ $process_state -ne 1 ]]; then
            if [[ $process_state -eq 2 ]]; then
                echo -e "  ${GRAY}${ICON_WARNING}${NC} ${label} old versions · skipped (process state unknown)"
                note_activity
            else
                mole_defer_cleanup_family "$label"
            fi
            return 0
        fi

        for dir in "${old_versions[@]}"; do
            process_state=0
            "$running_probe" || process_state=$?
            if [[ $process_state -ne 1 ]]; then
                stopped_reason="${label} started"
                [[ $process_state -eq 2 ]] && stopped_reason="process state unknown"
                break
            fi
            local size_kb=""
            local size_rc=0
            size_kb=$(get_path_size_kb "$dir" "" readable 2> /dev/null) || size_rc=$?
            mole_item_size_continues "$size_rc" || return $?
            local size_known=true
            [[ $size_rc -eq 0 && "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0
            mole_rc_timeout "$size_rc" && size_known=false
            process_state=0
            "$running_probe" || process_state=$?
            if [[ $process_state -ne 1 ]]; then
                stopped_reason="${label} started"
                [[ $process_state -eq 2 ]] && stopped_reason="process state unknown"
                break
            fi

            if [[ "$DRY_RUN" == "true" ]]; then
                if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                    record_dry_run_cleanup_target "$dir" "$size_kb" 1 "$size_known" || continue
                fi
                total_size=$((total_size + size_kb))
                cleaned_count=$((cleaned_count + 1))
                cleaned_any=true
                continue
            fi

            local removed=false
            if [[ "${SYSTEM_CLEAN:-true}" == "true" ]] && has_sudo_session; then
                safe_sudo_remove "$dir" "$size_kb" > /dev/null 2>&1 && removed=true
            else
                safe_remove "$dir" true "$size_kb" > /dev/null 2>&1 && removed=true
            fi
            if [[ "$removed" == "true" ]]; then
                total_size=$((total_size + size_kb))
                cleaned_count=$((cleaned_count + 1))
                cleaned_any=true
            else
                debug_log "${label} old version removal failed: $dir"
            fi
        done
        [[ -n "$stopped_reason" ]] && break
    done

    if [[ "$cleaned_any" == "true" ]]; then
        local size_human
        size_human=$(bytes_to_human "$((total_size * 1024))")
        if [[ "$DRY_RUN" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} ${label} old versions${NC} · ${YELLOW}$(mole_count_label "${cleaned_count}" dir), $(colorize_human_size "$size_human") ${YELLOW}dry${NC}"
        else
            local line_color
            line_color=$(cleanup_result_color_kb "$total_size")
            echo -e "  ${line_color}${ICON_SUCCESS}${NC} ${label} old versions${NC} · ${line_color}$(mole_count_label "${cleaned_count}" dir), $(colorize_human_size "${size_human}")"
        fi
        mole_add_cleaned_row "$cleaned_count" "$total_size"
        note_activity
    fi
    if [[ -n "$stopped_reason" ]]; then
        if [[ "$stopped_reason" == "process state unknown" ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} ${label} old versions · stopped (${stopped_reason})"
            note_activity
        else
            mole_defer_cleanup_family "$label"
        fi
    fi
}

# Chrome also runs under a helper process name, so the probe is wider than pgrep -x.
is_google_chrome_running() {
    mole_pgrep_any \
        -x "Google Chrome" \
        -x "Google Chrome Helper" \
        -f "/Google Chrome.app/"
}

# Exact process names only: "Microsoft Edge" must not match Microsoft Teams.
is_microsoft_edge_running() {
    mole_pgrep_any -x "Microsoft Edge"
}

is_brave_browser_running() {
    mole_pgrep_any -x "Brave Browser"
}

is_chromium_running() {
    mole_pgrep_any -x "Chromium"
}

is_helium_browser_running() {
    mole_pgrep_any -x "Helium"
}

# Dew's Chromium helpers run from inside the app bundle.
is_dew_browser_running() {
    mole_pgrep_any -x "Dew" -f '/Dew[.]app/'
}

_helium_service_worker_delete_guard_allows() {
    mole_clean_process_guard is_helium_browser_running "Helium started"
}

_firefox_process_state() {
    mole_pgrep_any -x "Firefox"
}

_dropbox_process_state() {
    mole_pgrep_any -x "Dropbox"
}

_google_drive_process_state() {
    mole_pgrep_any -x "Google Drive"
}

_onedrive_process_state() {
    mole_pgrep_any -x "OneDrive"
}

_mail_process_state() {
    mole_pgrep_any -x "Mail"
}

_arc_process_state() {
    mole_pgrep_any -x "Arc"
}

_vivaldi_process_state() {
    mole_pgrep_any -x "Vivaldi"
}

_qqbrowser_process_state() {
    mole_pgrep_any -x "QQBrowser3"
}

_browseros_process_state() {
    mole_pgrep_any \
        -x "BrowserOS" \
        -x "BrowserOS Helper" \
        -f "/BrowserOS[.]app/"
}

_utm_process_state() {
    mole_pgrep_any -x "UTM"
}

_clean_chrome_profile_caches_guarded() {
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome app cache" \
        ~/Library/Application\ Support/Google/Chrome/*/Application\ Cache/* "Chrome app cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome code cache" \
        ~/Library/Application\ Support/Google/Chrome/*/Code\ Cache/* "Chrome code cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome GPU cache" \
        ~/Library/Application\ Support/Google/Chrome/*/GPUCache/* "Chrome GPU cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome Dawn cache" \
        ~/Library/Application\ Support/Google/Chrome/*/DawnCache/* "Chrome Dawn cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome GR shader cache" \
        ~/Library/Application\ Support/Google/Chrome/*/GrShaderCache/* "Chrome GR shader cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome Graphite Dawn cache" \
        ~/Library/Application\ Support/Google/Chrome/*/GraphiteDawnCache/* "Chrome Graphite Dawn cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome component CRX cache" \
        ~/Library/Application\ Support/Google/Chrome/component_crx_cache/* "Chrome component CRX cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome shader cache" \
        ~/Library/Application\ Support/Google/Chrome/ShaderCache/* "Chrome shader cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome GR shader cache" \
        ~/Library/Application\ Support/Google/Chrome/GrShaderCache/* "Chrome GR shader cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome Dawn cache" \
        ~/Library/Application\ Support/Google/Chrome/GraphiteDawnCache/* "Chrome Dawn cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome crash reports" \
        ~/Library/Application\ Support/Google/Chrome/Crashpad/completed/* "Chrome crash reports" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome on-device model cache" \
        ~/Library/Application\ Support/Google/Chrome/OptGuideOnDeviceModel/* "Chrome on-device model cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome on-device classifier cache" \
        ~/Library/Application\ Support/Google/Chrome/OptGuideOnDeviceClassifierModel/* "Chrome on-device classifier cache" || return 1
    _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome optimization guide models" \
        ~/Library/Application\ Support/Google/Chrome/optimization_guide_model_store/* "Chrome optimization guide models" || return 1
}

_clean_firefox_caches_guarded() {
    _user_safe_clean_process_guarded _firefox_process_state "Firefox" "Firefox cache" \
        ~/Library/Caches/Firefox/* "Firefox cache" || return 1
    _user_safe_clean_process_guarded _firefox_process_state "Firefox" "Firefox profile cache" \
        ~/Library/Application\ Support/Firefox/Profiles/*/cache2/* "Firefox profile cache" || return 1
}

_clean_dropbox_caches_guarded() {
    _user_safe_clean_process_guarded _dropbox_process_state "Dropbox" "Dropbox cache" \
        ~/Library/Caches/com.dropbox.* "Dropbox cache" || return 1
    _user_safe_clean_process_guarded _dropbox_process_state "Dropbox" "Dropbox cache" \
        ~/Library/Caches/com.getdropbox.dropbox "Dropbox cache" || return 1
}

# Remove old Google Chrome versions while keeping Current.
clean_chrome_old_versions() {
    local -a app_paths
    local override_paths
    override_paths=$(mole_test_path_override MOLE_CHROME_APP_PATHS)
    if [[ -n "$override_paths" ]]; then
        IFS=':' read -ra app_paths <<< "$override_paths"
    else
        app_paths=(
            "/Applications/Google Chrome.app"
            "$HOME/Applications/Google Chrome.app"
        )
    fi

    _clean_chromium_old_versions "Chrome" "Google Chrome Framework.framework" \
        is_google_chrome_running "${app_paths[@]}"
}

# Remove old Microsoft Edge versions while keeping Current.
clean_edge_old_versions() {
    local -a app_paths
    local override_paths
    override_paths=$(mole_test_path_override MOLE_EDGE_APP_PATHS)
    if [[ -n "$override_paths" ]]; then
        IFS=':' read -ra app_paths <<< "$override_paths"
    else
        app_paths=(
            "/Applications/Microsoft Edge.app"
            "$HOME/Applications/Microsoft Edge.app"
        )
    fi

    _clean_chromium_old_versions "Edge" "Microsoft Edge Framework.framework" \
        is_microsoft_edge_running "${app_paths[@]}"
}

# Remove old Microsoft EdgeUpdater versions while keeping latest.
clean_edge_updater_old_versions() {
    local updater_dir="$HOME/Library/Application Support/Microsoft/EdgeUpdater/apps/msedge-stable"
    [[ -d "$updater_dir" ]] || return 0

    local -a version_dirs=()
    local dir
    for dir in "$updater_dir"/*; do
        [[ -d "$dir" && ! -L "$dir" ]] || continue
        version_dirs+=("$dir")
    done

    if [[ ${#version_dirs[@]} -eq 0 ]]; then
        return 0
    fi

    # A staged payload is only worth keeping while it is at least as new as
    # the installed Edge. After Edge updates itself the updater leaves the
    # previously staged copy behind, and a bare keep-the-newest rule keeps
    # that stale copy forever when it is the only directory (#1216). With a
    # known installed version, anything strictly older is removable; without
    # one, fall back to the original conservative keep-latest rule.
    local installed_version="" edge_app
    for edge_app in "/Applications/Microsoft Edge.app" "$HOME/Applications/Microsoft Edge.app"; do
        if [[ -f "$edge_app/Contents/Info.plist" ]]; then
            installed_version=$(plutil -extract CFBundleShortVersionString raw "$edge_app/Contents/Info.plist" 2> /dev/null || echo "")
            [[ -n "$installed_version" ]] && break
        fi
    done

    local latest_version=""
    if [[ -z "$installed_version" ]]; then
        if [[ ${#version_dirs[@]} -lt 2 ]]; then
            return 0
        fi
        latest_version=$(printf '%s\n' "${version_dirs[@]##*/}" | sort -V | tail -n 1)
        [[ -n "$latest_version" ]] || return 0
    fi

    local -a cleanable_dirs=()
    for dir in "${version_dirs[@]}"; do
        local name
        name=$(basename "$dir")
        if [[ -n "$installed_version" ]]; then
            # Keep any payload not strictly older than the installed Edge:
            # an equal or newer copy is a pending update, not a leftover.
            if [[ "$name" == "$installed_version" ]] ||
                [[ "$(printf '%s\n%s\n' "$name" "$installed_version" | sort -V | head -n 1)" != "$name" ]]; then
                continue
            fi
        else
            [[ "$name" == "$latest_version" ]] && continue
        fi
        if should_protect_path "$dir" || is_path_whitelisted "$dir" || holds_compiled_model_cache "$dir"; then
            continue
        fi
        cleanable_dirs+=("$dir")
    done
    [[ ${#cleanable_dirs[@]} -gt 0 ]] || return 0

    local process_state=0
    is_microsoft_edge_running || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Edge updater old versions · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Edge"
        fi
        return 0
    fi

    local cleaned_count=0
    local total_size=0
    local cleaned_any=false
    local stopped_reason=""
    for dir in "${cleanable_dirs[@]}"; do
        local size_kb=""
        local size_rc=0
        size_kb=$(get_path_size_kb "$dir" "" readable 2> /dev/null) || size_rc=$?
        mole_item_size_continues "$size_rc" || return $?
        local size_known=true
        [[ $size_rc -eq 0 && "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0
        mole_rc_timeout "$size_rc" && size_known=false
        process_state=0
        is_microsoft_edge_running || process_state=$?
        if [[ $process_state -ne 1 ]]; then
            stopped_reason="Edge started"
            [[ $process_state -eq 2 ]] && stopped_reason="process state unknown"
            break
        fi
        if [[ "$DRY_RUN" == "true" ]]; then
            if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                mole_record_user_sink_dry_run_target "$dir" "$size_kb" 1 "$size_known" || continue
            fi
            total_size=$((total_size + size_kb))
            cleaned_count=$((cleaned_count + 1))
            cleaned_any=true
            continue
        fi
        if safe_remove "$dir" true "$size_kb" > /dev/null 2>&1; then
            total_size=$((total_size + size_kb))
            cleaned_count=$((cleaned_count + 1))
            cleaned_any=true
        else
            debug_log "Edge updater old version removal failed: $dir"
        fi
    done

    if [[ "$cleaned_any" == "true" ]]; then
        local size_human
        size_human=$(bytes_to_human "$((total_size * 1024))")
        if [[ "$DRY_RUN" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Edge updater old versions${NC} · ${YELLOW}$(mole_count_label "${cleaned_count}" dir), $(colorize_human_size "$size_human") ${YELLOW}dry${NC}"
        else
            local line_color
            line_color=$(cleanup_result_color_kb "$total_size")
            echo -e "  ${line_color}${ICON_SUCCESS}${NC} Edge updater old versions${NC} · ${line_color}$(mole_count_label "${cleaned_count}" dir), $(colorize_human_size "${size_human}")"
        fi
        mole_add_cleaned_row "$cleaned_count" "$total_size"
        note_activity
    fi
    if [[ -n "$stopped_reason" ]]; then
        if [[ "$stopped_reason" == "process state unknown" ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Edge updater old versions · stopped (${stopped_reason})"
            note_activity
        else
            mole_defer_cleanup_family "Edge"
        fi
    fi
}

# Remove old Brave Browser versions while keeping Current.
clean_brave_old_versions() {
    local -a app_paths
    local override_paths
    override_paths=$(mole_test_path_override MOLE_BRAVE_APP_PATHS)
    if [[ -n "$override_paths" ]]; then
        IFS=':' read -ra app_paths <<< "$override_paths"
    else
        app_paths=(
            "/Applications/Brave Browser.app"
            "$HOME/Applications/Brave Browser.app"
        )
    fi

    _clean_chromium_old_versions "Brave" "Brave Browser Framework.framework" \
        is_brave_browser_running "${app_paths[@]}"
}

# Home .DS_Store cleanup. AppleDouble metadata is not removed here; external
# volumes handle those files separately, gated by PROTECT_FINDER_METADATA.
clean_finder_metadata() {
    if [[ "${PROTECT_DS_STORE:-false}" == "true" ]]; then
        return
    fi
    clean_ds_store_tree "$HOME" "Home directory, .DS_Store"
}

# Conservative cleanup for support caches not covered by generic rules.
clean_support_app_data() {
    local support_age_days=30

    local crash_reporter_dir="$HOME/Library/Application Support/CrashReporter"
    if [[ -d "$crash_reporter_dir" && ! -L "$crash_reporter_dir" ]]; then
        local crash_reporter_rc=0
        safe_find_delete "$crash_reporter_dir" "*" "$support_age_days" "f" "Crash reporter data" || crash_reporter_rc=$?
        if mole_rc_signal "$crash_reporter_rc"; then
            return "$crash_reporter_rc"
        fi
    fi

    # Do not sweep com.apple.idleassetsd here. It stores the aerial screen saver
    # and dynamic wallpaper videos selected in System Settings. Those files are
    # written at download time rather than touched while in use, so age cannot
    # distinguish an active wallpaper from stale data. The shared path guard
    # protects these assets alongside com.apple.wallpaper (#1118).

    # Do not touch Messages attachments, only preview/sticker caches.
    safe_clean ~/Library/Messages/StickerCache/* "Messages sticker cache"
    safe_clean ~/Library/Messages/Caches/Previews/Attachments/* "Messages preview attachment cache"
    safe_clean ~/Library/Messages/Caches/Previews/StickerCache/* "Messages preview sticker cache"
}

# Complete, NUL-delimited directory snapshots for the container cache scans.
# A Bash glob opens the directory before any loop checkpoint can run (#1973).
# Keep both enumeration and sorting in the bounded producer, discard partial
# output on failure, and reuse the snapshot for counting and cleanup. Callers
# own the array so nested scans cannot replace another caller's candidates.
_container_cache_list_entries() {
    local dir="$1"
    local entries_file="${2:-}"
    local owns_entries_file=false
    _MOLE_CONTAINER_CACHE_ENTRIES=()
    local timeout_seconds
    if ! timeout_seconds=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
        "${_MOLE_CLEAN_SECTION_DEADLINE:-}"); then
        debug_log "Container cache scan budget exhausted: $dir"
        return 1
    fi
    if [[ -z "$entries_file" ]]; then
        entries_file=$(create_temp_file) || return 1
        owns_entries_file=true
    fi
    local scan_rc=0
    run_with_timeout "$timeout_seconds" "$FIND_BSD" "$dir" \
        -mindepth 1 -maxdepth 1 -print0 > "$entries_file" 2> /dev/null || scan_rc=$?
    if [[ $scan_rc -eq 0 ]]; then
        if timeout_seconds=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
            "${_MOLE_CLEAN_SECTION_DEADLINE:-}"); then
            # BSD sort can silently truncate malformed UTF-8 records in a
            # UTF-8 locale, even with -z. Paths remain byte strings here.
            LC_ALL=C run_with_timeout "$timeout_seconds" /usr/bin/sort -z -o "$entries_file" \
                "$entries_file" 2> /dev/null || scan_rc=$?
        else
            scan_rc=1
        fi
    fi
    if [[ $scan_rc -eq 0 ]]; then
        local item
        while IFS= read -r -d '' item; do
            if _mole_clean_section_budget_spent; then
                scan_rc=1
                break
            fi
            [[ -e "$item" ]] || continue
            _MOLE_CONTAINER_CACHE_ENTRIES+=("$item")
        done < "$entries_file"
    fi
    if [[ "$owns_entries_file" == true ]]; then
        rm -f "$entries_file" # SAFE: exact create_temp_file output owned by this scan
    fi
    [[ $scan_rc -eq 0 ]] && return 0
    _MOLE_CONTAINER_CACHE_ENTRIES=()
    if mole_rc_signal "$scan_rc"; then
        _mole_record_clean_cancellation "$scan_rc"
        return "$scan_rc"
    fi
    debug_log "Container cache listing incomplete: $dir (status $scan_rc)"
    return 1
}

# One scratch file per scan, reused only after its complete contents have been
# copied into the caller's array. Registering a new temp file per directory
# exhausted the scan budget even for hundreds of readable, one-file caches.
_container_cache_scan_finish() {
    stop_section_spinner
    if [[ -n "${1:-}" ]]; then
        rm -f "$1" # SAFE: exact create_temp_file output owned by the calling scan
    fi
}

# Same wording as the Cloud & Office budget line in bin/clean.sh.
_container_cache_budget_note() {
    [[ "$1" == true ]] || return 0
    echo -e "  ${YELLOW}${ICON_WARNING}${NC} $2 · ${GRAY}time limit reached, skipped remaining items${NC}"
    note_activity
}

# Rendered wallpaper bitmaps the wallpaper agent keeps in its container: one
# uncompressed BMP per picture and display size, named
# `<sha256>-<width>-<height>-<n>-<hex>.bmp`. The agent never prunes them (a
# user report measured 179.53 GB) and renders again from the source picture.
# Only an exact render file older than a week that is not a render of a
# picture that may be on screen (the newest of each display size, plus the
# newest overall) is offered; the rest of the container stays. Two displays of
# one size showing different pictures keep only the newer render, whose loss
# costs a re-render; Mole Mac's policy accepts the same limit. Fills
# _MOLE_WALLPAPER_RENDERS with at most the 50 oldest candidates, so a large
# backlog drains over a few runs instead of probing thousands of files in one;
# a listing timeout offers nothing, a signal returns its status.
_MOLE_WALLPAPER_RENDERS=()
_wallpaper_stale_render_files() {
    _MOLE_WALLPAPER_RENDERS=()
    local root="$HOME/Library/Containers/com.apple.wallpaper.agent/Data/Library/Caches/com.apple.wallpaper.caches"
    local probe="$HOME" component
    for component in Library Containers com.apple.wallpaper.agent Data Library Caches com.apple.wallpaper.caches; do
        probe="$probe/$component"
        [[ -d "$probe" && ! -L "$probe" ]] || return 0
    done

    local cutoff uid folder kind listing list_rc path
    cutoff=$(($(date +%s) - 7 * 24 * 60 * 60))
    uid=$(id -u)
    for folder in "$root"/extension-com.apple.wallpaper.extension.*; do
        kind="${folder##*/extension-com.apple.wallpaper.extension.}"
        [[ -n "$kind" && ${#kind} -le 64 && "$kind" != *..* && "$kind" =~ ^[a-z0-9.]+$ ]] || continue
        [[ -d "$folder" && ! -L "$folder" ]] || continue
        list_rc=0
        listing=$(run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" find "$folder" -maxdepth 1 -type f -name '*.bmp' \
            -user "$uid" -links 1 -exec "$STAT_BSD" -f '%m %N' {} + 2> /dev/null) || list_rc=$?
        if mole_rc_signal "$list_rc"; then
            _MOLE_WALLPAPER_RENDERS=()
            return "$list_rc"
        fi
        # A timed-out or failed listing cannot show which picture is newest.
        [[ $list_rc -eq 0 && -n "$listing" ]] || continue
        # The newest picture must be judged on the whole listing; a folder too
        # large to judge offers nothing rather than a truncated prefix.
        [[ $(printf '%s\n' "$listing" | wc -l) -le 20000 ]] || continue
        while IFS= read -r path; do
            [[ -f "$path" && ! -L "$path" ]] && _MOLE_WALLPAPER_RENDERS+=("$path")
        done < <(printf '%s\n' "$listing" | awk -v folder="$folder/" -v cutoff="$cutoff" '
            {
                mtime = $1
                path = substr($0, length($1) + 2)
                if (substr(path, 1, length(folder)) != folder) next
                name = substr(path, length(folder) + 1)
                if (name !~ /^[0-9a-f]+-[0-9]+-[0-9]+-[0-9]+-[0-9a-f]+\.bmp$/) next
                split(name, part, "-")
                if (length(part[1]) != 64 || length(part[2]) > 6 || length(part[3]) > 6 || length(part[4]) > 6) next
                tail = part[5]
                sub(/\.bmp$/, "", tail)
                if (length(tail) > 32) next
                n++
                paths[n] = path
                times[n] = mtime + 0
                digests[n] = part[1]
                size = part[2] "x" part[3]
                if (!(size in newest_time) || times[n] > newest_time[size]) {
                    newest_time[size] = times[n]
                    newest_digest[size] = part[1]
                }
                if (n == 1 || times[n] > top_time) {
                    top_time = times[n]
                    top_digest = part[1]
                }
            }
            END {
                for (size in newest_digest) on_screen[newest_digest[size]] = 1
                if (n > 0) on_screen[top_digest] = 1
                for (i = 1; i <= n; i++)
                    if (!(digests[i] in on_screen) && times[i] < cutoff) print times[i] " " paths[i]
            }' | sort -n | head -n 50 | cut -d' ' -f2-)
        [[ ${#_MOLE_WALLPAPER_RENDERS[@]} -lt 50 ]] || break
    done
    if [[ ${#_MOLE_WALLPAPER_RENDERS[@]} -gt 50 ]]; then
        _MOLE_WALLPAPER_RENDERS=("${_MOLE_WALLPAPER_RENDERS[@]:0:50}")
    fi
    return 0
}

# Own probe budget: every render is one handle probe, and the shared section
# budget must stay with the container rows after it.
_clean_wallpaper_renders() {
    local _MOLE_CONTAINER_CACHE_PROBE_DEADLINE=""
    local wallpaper_rc=0
    _wallpaper_stale_render_files || wallpaper_rc=$?
    if mole_rc_signal "$wallpaper_rc"; then
        return "$wallpaper_rc"
    fi
    if [[ ${#_MOLE_WALLPAPER_RENDERS[@]} -gt 0 ]]; then
        safe_clean "${_MOLE_WALLPAPER_RENDERS[@]}" "Wallpaper agent cache"
    fi
    return 0
}

clean_app_caches() {
    # Every App Container handle probe in this section shares one wall-clock
    # budget, including the explicit Apple cache rows before the generic scan.
    local _MOLE_CONTAINER_CACHE_PROBE_DEADLINE=""
    start_section_spinner "Scanning app caches..."

    # macOS system caches (merged from clean_macos_system_caches)
    safe_clean ~/Library/Saved\ Application\ State/* "Saved application states" || true
    safe_clean ~/Library/Caches/com.apple.photoanalysisd "Photo analysis cache" || true
    safe_clean ~/Library/Caches/com.apple.akd "Apple ID cache" || true
    safe_clean ~/Library/Caches/com.apple.WebKit.Networking/* "WebKit network cache" || true
    _clean_user_log_directory "$HOME/Library/DiagnosticReports" "Diagnostic reports" || return $?
    safe_clean ~/Library/Caches/com.apple.QuickLook.thumbnailcache "QuickLook thumbnails" || true
    safe_clean ~/Library/Caches/Quick\ Look/* "QuickLook cache" || true
    safe_clean ~/Library/Caches/com.apple.iconservices* "Icon services cache" || true
    _clean_incomplete_downloads
    # Do not clean ~/Library/Autosave Information by default: it can contain
    # recoverable user documents, not only disposable cache data.
    safe_clean ~/Library/IdentityCaches/* "Identity caches" || true
    # Do not clean ~/Library/Suggestions: Siri Suggestions and Visual Intelligence
    # keep active state here that macOS does not always rebuild cleanly (#2504).
    # Do not clean ~/Library/Calendars/Calendar Cache*: CalendarAgent keeps this
    # SQLite index open in the background. Deleting it while the daemon is
    # running can crash Calendar.app until logout/login (#1508). Apple treats
    # this as a manual troubleshooting step, not routine cache maintenance.
    safe_clean ~/Library/Application\ Support/AddressBook/Sources/*/Photos.cache "Address Book photo cache" || true
    local support_rc=0
    clean_support_app_data || support_rc=$?
    if mole_rc_signal "$support_rc"; then
        return "$support_rc"
    fi

    # Stop initial scan indicator before entering per-group scans.
    stop_section_spinner

    # Sandboxed app caches
    _clean_wallpaper_renders || return $?
    # Do not clean com.apple.mediaanalysisd (Data/Library/Caches or Data/tmp):
    # wiping its temp/index state breaks macOS Visual Intelligence / Siri screen
    # shortcut ("OCR models not yet compiled") until Siri is reset or macOS updates (#2504).
    safe_clean ~/Library/Containers/com.apple.AppStore/Data/Library/Caches/* "App Store cache"
    safe_clean ~/Library/Containers/com.apple.configurator.xpc.InternetService/Data/tmp/* "Apple Configurator temp files"
    safe_clean ~/Library/Containers/com.apple.wallpaper.extension.aerials/Data/tmp/* "Wallpaper aerials temp files"
    safe_clean ~/Library/Containers/com.apple.geod/Data/tmp/* "Geod temp files"
    safe_clean ~/Library/Containers/com.apple.stocks/Data/Library/Caches/* "Stocks cache"
    # Do NOT clean ~/Library/Application Support/com.apple.wallpaper/aerials/
    # thumbnails: those ~50KB PNGs are the wallpaper "cover" previews shown in
    # System Settings > Wallpaper. Deleting them reclaims almost nothing yet
    # blanks every cover into a cloud-download placeholder and forces a
    # re-download on the next open (issue #1118).
    safe_clean ~/Library/Caches/com.apple.helpd/* "macOS Help system cache"
    safe_clean ~/Library/Caches/GeoServices/* "Maps geo tile cache"
    safe_clean ~/Library/Containers/com.apple.AvatarUI.AvatarPickerMemojiPicker/Data/Library/Caches/* "Memoji picker cache"
    safe_clean ~/Library/Containers/com.apple.AMPArtworkAgent/Data/Library/Caches/* "Music album art cache"
    safe_clean ~/Library/Containers/com.apple.CoreDevice.CoreDeviceService/Data/Library/Caches/* "CoreDevice service cache"
    safe_clean ~/Library/Containers/com.apple.NeptuneOneExtension/Data/Library/Caches/* "Apple Intelligence extension cache"
    safe_clean ~/Library/Containers/com.apple.AppleMediaServicesUI.UtilityExtension/Data/tmp/* "Apple Media Services temp files"
    safe_clean ~/Library/Caches/com.apple.AppleMediaServices/* "Apple Media Services cache"
    safe_clean ~/Library/Caches/com.apple.duetexpertd/* "Duet Expert cache"
    safe_clean ~/Library/Caches/com.apple.parsecd/* "Parsecd cache"
    safe_clean ~/Library/Caches/com.apple.python/* "Apple Python cache"
    # The E5RT bundle cache used to be cleaned here. It is now protected by
    # holds_compiled_model_cache(): wiping it under a running daemon breaks
    # recognition until that daemon restarts, for a few MB.
    local containers_dir="$HOME/Library/Containers"
    [[ ! -d "$containers_dir" ]] && return 0
    start_section_spinner "Scanning sandboxed apps..."
    local total_size=0
    local total_size_partial=false
    local cleaned_count=0
    local found_any=false
    local precise_size_limit="${MOLE_CONTAINER_CACHE_PRECISE_SIZE_LIMIT:-64}"
    [[ "$precise_size_limit" =~ ^[0-9]+$ ]] || precise_size_limit=64
    local precise_size_used=0
    local _MOLE_CLEAN_SECTION_DEADLINE=$((SECONDS + MOLE_CONTAINER_CACHE_SECTION_BUDGET_SEC))
    local budget_hit=false
    local -a _MOLE_CONTAINER_CACHE_ENTRIES=()
    local container_rc=0
    local scan_file=""
    if scan_file=$(create_temp_file); then
        _container_cache_list_entries "$containers_dir" "$scan_file" || container_rc=$?
    else
        scan_file=""
        debug_log "Cannot create sandboxed app cache listing"
    fi
    if [[ $container_rc -ne 0 ]] && ! mole_rc_signal "$container_rc"; then
        container_rc=0
    fi
    if [[ ${#_MOLE_CONTAINER_CACHE_ENTRIES[@]} -gt 0 ]]; then
        local container_dir
        for container_dir in "${_MOLE_CONTAINER_CACHE_ENTRIES[@]}"; do
            if _mole_clean_section_budget_spent; then
                debug_log "Sandboxed app cache scan budget exhausted"
                total_size_partial=true
                break
            fi
            [[ "${container_dir##*/}" != .* ]] || continue
            [[ -d "$container_dir/Data/Library/Caches" ]] || continue
            process_container_cache "$container_dir" "$scan_file" || container_rc=$?
            [[ $container_rc -eq 0 ]] || break
        done
    fi
    _mole_clean_section_budget_spent && budget_hit=true
    _container_cache_scan_finish "$scan_file"
    [[ $container_rc -eq 0 ]] || return "$container_rc"
    _MOLE_CLEAN_SECTION_DEADLINE=""

    if [[ "$found_any" == "true" ]]; then
        if [[ "$DRY_RUN" == "true" ]]; then
            if [[ "$total_size_partial" == "true" ]]; then
                echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Sandboxed app caches${NC} · ${YELLOW}dry${NC}"
            else
                local size_human
                size_human=$(bytes_to_human "$((total_size * 1024))")
                echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Sandboxed app caches${NC} · $(colorize_human_size "$size_human") ${YELLOW}dry${NC}"
            fi
        else
            if [[ "$total_size_partial" == "true" ]]; then
                echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Sandboxed app caches${NC} · ${GREEN}cleaned${NC}"
            else
                local size_human
                size_human=$(bytes_to_human "$((total_size * 1024))")
                local line_color
                line_color=$(cleanup_result_color_kb "$total_size")
                echo -e "  ${line_color}${ICON_SUCCESS}${NC} Sandboxed app caches${NC} · $(colorize_human_size "${size_human}")"
            fi
        fi
        mole_add_cleaned_row "$cleaned_count" "$total_size"
        note_activity
    fi
    _container_cache_budget_note "$budget_hit" "Sandboxed app caches"

    clean_group_container_caches || return $?
    clean_handoff_pasteboard_cache || return $?
}

# Handoff / Universal Clipboard staging cache. useractivityd is supposed to
# prune shared-pasteboard items itself but can leave hundreds of GB behind
# after heavy Command+C use (#1178). Items are ephemeral transfer buffers by
# design; anything modified within the last hour is kept so an in-flight
# clipboard sync between devices is never cut off.
clean_handoff_pasteboard_cache() {
    local pasteboard_dir="$HOME/Library/Group Containers/group.com.apple.coreservices.useractivityd/shared-pasteboard"
    [[ -d "$pasteboard_dir" ]] || return 0
    [[ -L "$pasteboard_dir" ]] && return 0
    if is_path_whitelisted "$pasteboard_dir" 2> /dev/null; then
        return 0
    fi

    local cleaned_count=0
    local total_kb=0
    local item
    while IFS= read -r -d '' item; do
        [[ -e "$item" ]] || continue
        [[ -L "$item" ]] && continue
        if should_protect_path "$item" 2> /dev/null || is_path_whitelisted "$item" 2> /dev/null; then
            continue
        fi
        local item_kb=""
        local size_rc=0
        item_kb=$(get_path_size_kb "$item" "" readable 2> /dev/null) || size_rc=$?
        mole_item_size_continues "$size_rc" || return $?
        local size_known=true
        [[ $size_rc -eq 0 && "$item_kb" =~ ^[0-9]+$ ]] || item_kb=0
        mole_rc_timeout "$size_rc" && size_known=false
        if [[ "$DRY_RUN" == "true" ]]; then
            if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                mole_record_user_sink_dry_run_target "$item" "$item_kb" 1 "$size_known" || continue
            fi
            cleaned_count=$((cleaned_count + 1))
            total_kb=$((total_kb + item_kb))
            continue
        fi
        if safe_remove "$item" true "$item_kb" 2> /dev/null; then
            cleaned_count=$((cleaned_count + 1))
            total_kb=$((total_kb + item_kb))
        fi
    done < <(command find "$pasteboard_dir" -mindepth 1 -maxdepth 1 -mmin +60 -print0 2> /dev/null || true)

    [[ $cleaned_count -gt 0 ]] || return 0

    local size_human
    size_human=$(bytes_to_human "$((total_kb * 1024))")
    if [[ "$DRY_RUN" == "true" ]]; then
        echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Handoff clipboard cache${NC} · $(colorize_human_size "$size_human") ${YELLOW}dry${NC}"
    else
        local line_color
        line_color=$(cleanup_result_color_kb "$total_kb")
        echo -e "  ${line_color}${ICON_SUCCESS}${NC} Handoff clipboard cache${NC} · $(colorize_human_size "${size_human}")"
    fi
    mole_add_cleaned_row "$cleaned_count" "$total_kb"
    note_activity
}

# Return 0 when readable dir $1 has at least one child (or cannot be inspected cheaply).
_mole_dir_has_entries() {
    local dir="$1"
    [[ -d "$dir" && ! -L "$dir" ]] || return 1
    if [[ -r "$dir" && -x "$dir" ]]; then
        local glob_state
        glob_state=$(shopt -p nullglob dotglob || true)
        shopt -s nullglob dotglob
        local -a children=("$dir"/*)
        eval "$glob_state"
        [[ ${#children[@]} -gt 0 ]]
        return $?
    fi
    return 0
}

# Process a single container cache directory.
process_container_cache() {
    local container_dir="$1"
    [[ -d "$container_dir" ]] || return 0
    [[ -L "$container_dir" ]] && return 0
    local bundle_id="${container_dir##*/}"
    if is_critical_system_component "$bundle_id"; then
        return 0
    fi
    if should_protect_data "$bundle_id"; then
        return 0
    fi
    local cache_dir="$container_dir/Data/Library/Caches"
    # Unreadable caches (TCC-protected containers) fail the bounded listing
    # anyway; each failed find costs ~0.1s and they number in the hundreds.
    [[ -r "$cache_dir" ]] || return 0
    _mole_dir_has_entries "$cache_dir" || return 0
    local -a _MOLE_CONTAINER_CACHE_ENTRIES=()
    local scan_rc=0
    _container_cache_list_entries "$cache_dir" "${2:-}" || scan_rc=$?
    if mole_rc_signal "$scan_rc"; then
        return "$scan_rc"
    fi
    local item_count=${#_MOLE_CONTAINER_CACHE_ENTRIES[@]}
    [[ "$item_count" -eq 0 ]] && return 0
    local measure_item_sizes=true
    if [[ "$item_count" -gt 100 ]]; then
        # Large containers are intentionally cleanup-only: one du per child
        # turns a bounded cache sweep into another long recursive scan.
        measure_item_sizes=false
        total_size_partial=true
    fi

    local item
    for item in "${_MOLE_CONTAINER_CACHE_ENTRIES[@]}"; do
        if _mole_clean_section_budget_spent; then
            debug_log "Sandboxed app cache scan budget exhausted: $cache_dir"
            total_size_partial=true
            break
        fi
        [[ -e "$item" ]] || continue
        [[ -L "$item" ]] && continue
        if holds_compiled_model_cache "$item"; then
            continue
        fi
        # Re-check each item, not just the parent bundle: a user may have
        # whitelisted a specific cache path, and should_protect_path may
        # cover a nested entry. Mirrors clean_group_container_caches.
        if should_protect_path "$item" 2> /dev/null || is_path_whitelisted "$item" 2> /dev/null; then
            continue
        fi

        local item_size_kb=0
        local size_known=false
        if [[ "$measure_item_sizes" == "true" && "$precise_size_used" -lt "$precise_size_limit" ]]; then
            local size_rc=0
            item_size_kb=$(get_path_size_kb "$item" 2> /dev/null) || size_rc=$?
            if [[ $size_rc -ne 0 ]]; then
                _mole_record_clean_cancellation "$size_rc"
                return "$size_rc"
            fi
            [[ "$item_size_kb" =~ ^[0-9]+$ ]] || item_size_kb=0
            precise_size_used=$((precise_size_used + 1))
            size_known=true
        elif [[ "$measure_item_sizes" == "true" ]]; then
            total_size_partial=true
        fi

        local action_rc=0
        if [[ "$DRY_RUN" == "true" ]]; then
            # Dry-run and real mode share this candidate loop. Preview probes
            # once here; real mode probes once at safe_remove's final sink.
            _mole_reset_process_snapshot
            validate_path_for_deletion "$item" 2> /dev/null || action_rc=$?
            if [[ $action_rc -eq 0 ]] && declare -f register_dry_run_cleanup_target > /dev/null 2>&1; then
                register_dry_run_cleanup_target "$item" || action_rc=$?
            fi
            if [[ $action_rc -eq 0 ]] && declare -f append_dry_run_cleanup_target > /dev/null 2>&1; then
                append_dry_run_cleanup_target "$item" "$item_size_kb" 1 "$size_known" || action_rc=$?
            fi
        else
            safe_remove "$item" true "$item_size_kb" || action_rc=$?
        fi
        if [[ $action_rc -ge 128 ]]; then
            _mole_record_clean_cancellation "$action_rc"
            return "$action_rc"
        fi
        [[ $action_rc -eq 0 ]] || continue
        total_size=$((total_size + item_size_kb))
        cleaned_count=$((cleaned_count + 1))
        found_any=true
    done
    return 0
}

# Group Containers safe cleanup (logs for protected apps, caches/tmp for non-protected apps).
clean_group_container_caches() {
    local group_containers_dir="$HOME/Library/Group Containers"
    [[ -d "$group_containers_dir" ]] || return 0
    start_section_spinner "Scanning Group Containers..."
    local total_size=0
    local total_size_partial=false
    local cleaned_count=0
    local found_any=false
    local _MOLE_CONTAINER_CACHE_PROBE_DEADLINE=""

    local _MOLE_CLEAN_SECTION_DEADLINE=$((SECONDS + MOLE_CONTAINER_CACHE_SECTION_BUDGET_SEC))
    local budget_hit=false
    local -a _MOLE_CONTAINER_CACHE_ENTRIES=()
    local scan_rc=0
    local scan_file=""
    if ! scan_file=$(create_temp_file); then
        stop_section_spinner
        debug_log "Cannot create Group Container cache listing"
        return 0
    fi
    _container_cache_list_entries "$group_containers_dir" "$scan_file" || scan_rc=$?
    if mole_rc_signal "$scan_rc"; then
        _container_cache_scan_finish "$scan_file"
        return "$scan_rc"
    fi
    if [[ ${#_MOLE_CONTAINER_CACHE_ENTRIES[@]} -eq 0 ]]; then
        _container_cache_scan_finish "$scan_file"
        return 0
    fi

    local container_dir
    for container_dir in "${_MOLE_CONTAINER_CACHE_ENTRIES[@]}"; do
        if _mole_clean_section_budget_spent; then
            debug_log "Group Container cache scan budget exhausted"
            total_size_partial=true
            break
        fi
        [[ "${container_dir##*/}" != .* ]] || continue
        [[ -d "$container_dir" ]] || continue
        [[ -L "$container_dir" ]] && continue
        # Skip containers we cannot read (avoids repeated TCC/privacy prompts on macOS).
        [[ -r "$container_dir" ]] || continue
        local container_id="${container_dir##*/}"

        # Skip Apple-owned shared containers entirely.
        case "$container_id" in
            com.apple.* | group.com.apple.* | systemgroup.com.apple.*)
                continue
                ;;
        esac

        local normalized_id="$container_id"
        [[ "$normalized_id" == group.* ]] && normalized_id="${normalized_id#group.}"

        local protected_container=false
        if should_protect_data "$container_id" 2> /dev/null ||
            { [[ "$normalized_id" != "$container_id" ]] && should_protect_data "$normalized_id" 2> /dev/null; }; then
            protected_container=true
        fi

        local -a candidates=(
            "$container_dir/Logs"
            "$container_dir/Library/Logs"
        )
        if [[ "$protected_container" != "true" ]]; then
            candidates+=(
                "$container_dir/tmp"
                "$container_dir/Library/tmp"
                "$container_dir/Caches"
                "$container_dir/Library/Caches"
            )
        fi

        local candidate
        local -a active_candidates=()
        for candidate in "${candidates[@]}"; do
            _mole_dir_has_entries "$candidate" || continue
            if is_path_whitelisted "$candidate" 2> /dev/null; then
                continue
            fi
            active_candidates+=("$candidate")
        done
        [[ ${#active_candidates[@]} -gt 0 ]] || continue

        # Skip Safari Web Extension containers only when this group container actually
        # has non-empty cache/log directories to inspect.
        if [[ -d "$HOME/Library/Containers/$container_id" ]]; then
            local _ext_match=false
            local _ext_entry
            scan_rc=0
            _container_cache_list_entries "$HOME/Library/Containers/$container_id" "$scan_file" || scan_rc=$?
            if mole_rc_signal "$scan_rc"; then
                _container_cache_scan_finish "$scan_file"
                return "$scan_rc"
            fi
            [[ $scan_rc -eq 0 ]] || continue
            if [[ ${#_MOLE_CONTAINER_CACHE_ENTRIES[@]} -gt 0 ]]; then
                for _ext_entry in "${_MOLE_CONTAINER_CACHE_ENTRIES[@]}"; do
                    if _mole_clean_section_budget_spent; then
                        _ext_match=true
                        break
                    fi
                    [[ "${_ext_entry##*/}" != .* && -e "$_ext_entry" ]] || continue
                    case "${_ext_entry##*/}" in
                        *Safari* | *safari*)
                            _ext_match=true
                            break
                            ;;
                    esac
                done
            fi
            if [[ "$_ext_match" == "true" ]]; then
                continue
            fi
        fi

        for candidate in "${active_candidates[@]}"; do
            if _mole_clean_section_budget_spent; then
                total_size_partial=true
                break
            fi

            local item
            scan_rc=0
            _container_cache_list_entries "$candidate" "$scan_file" || scan_rc=$?
            if mole_rc_signal "$scan_rc"; then
                _container_cache_scan_finish "$scan_file"
                return "$scan_rc"
            fi
            local quick_count=${#_MOLE_CONTAINER_CACHE_ENTRIES[@]}
            [[ "$quick_count" -eq 0 ]] && continue

            local candidate_size_kb=0
            local candidate_changed=false
            local candidate_size_known=true
            if [[ "$quick_count" -gt 100 ]]; then
                total_size_partial=true
                candidate_size_known=false
            fi
            for item in "${_MOLE_CONTAINER_CACHE_ENTRIES[@]}"; do
                if _mole_clean_section_budget_spent; then
                    total_size_partial=true
                    break
                fi
                [[ -e "$item" ]] || continue
                [[ -L "$item" ]] && continue
                if should_protect_path "$item" 2> /dev/null ||
                    is_path_whitelisted "$item" 2> /dev/null ||
                    holds_compiled_model_cache "$item" 2> /dev/null; then
                    continue
                fi

                local item_size=0
                if [[ "$candidate_size_known" == "true" ]]; then
                    local size_rc=0
                    item_size=$(get_path_size_kb "$item" 2> /dev/null) || size_rc=$?
                    [[ $size_rc -eq 0 ]] || _mole_record_clean_cancellation "$size_rc"
                    if [[ $size_rc -ne 0 ]]; then
                        _container_cache_scan_finish "$scan_file"
                        return "$size_rc"
                    fi
                    [[ "$item_size" =~ ^[0-9]+$ ]] || item_size=0
                fi

                local action_rc=0
                if [[ "$DRY_RUN" == "true" ]]; then
                    _mole_reset_process_snapshot
                    # Match real safe_remove ordering: a compiled-model cache
                    # that appeared during sizing is rejected before the
                    # recursive lsof probe can consume this section's budget.
                    if holds_compiled_model_cache "$item" 2> /dev/null; then
                        action_rc=1
                    fi
                    if [[ $action_rc -eq 0 ]]; then
                        validate_path_for_deletion "$item" 2> /dev/null || action_rc=$?
                    fi
                    if [[ $action_rc -eq 0 ]] && declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                        # The path, whitelist, compiled-model, live-owner, and
                        # SQLite guards have all run after sizing. Avoid only
                        # repeating that complete eligibility pass.
                        local _MOLE_DRY_RUN_TARGET_PREVALIDATED=true
                        mole_record_user_sink_dry_run_target \
                            "$item" "$item_size" 1 "$candidate_size_known" || action_rc=$?
                    fi
                else
                    safe_remove "$item" true "$item_size" 2> /dev/null || action_rc=$?
                fi
                if [[ $action_rc -ge 128 ]]; then
                    _mole_record_clean_cancellation "$action_rc"
                    _container_cache_scan_finish "$scan_file"
                    return "$action_rc"
                fi
                [[ $action_rc -eq 0 ]] || continue
                candidate_changed=true
                candidate_size_kb=$((candidate_size_kb + item_size))
            done
            if [[ "$candidate_changed" == "true" ]]; then
                total_size=$((total_size + candidate_size_kb))
                cleaned_count=$((cleaned_count + 1))
                found_any=true
            fi
        done
    done
    _mole_clean_section_budget_spent && budget_hit=true
    _container_cache_scan_finish "$scan_file"

    if [[ "$found_any" == "true" ]]; then
        if [[ "$DRY_RUN" == "true" ]]; then
            if [[ "$total_size_partial" == "true" ]]; then
                echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Group Containers logs/caches${NC} · ${YELLOW}dry${NC}"
            else
                local size_human
                size_human=$(bytes_to_human "$((total_size * 1024))")
                echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Group Containers logs/caches${NC} · $(colorize_human_size "$size_human") ${YELLOW}dry${NC}"
            fi
        else
            if [[ "$total_size_partial" == "true" ]]; then
                echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Group Containers logs/caches${NC} · ${GREEN}cleaned${NC}"
            else
                local size_human
                size_human=$(bytes_to_human "$((total_size * 1024))")
                local line_color
                line_color=$(cleanup_result_color_kb "$total_size")
                echo -e "  ${line_color}${ICON_SUCCESS}${NC} Group Containers logs/caches${NC} · $(colorize_human_size "${size_human}")"
            fi
        fi
        mole_add_cleaned_row "$cleaned_count" "$total_size"
        note_activity
    fi
    _container_cache_budget_note "$budget_hit" "Group Containers logs/caches"
}

resolve_existing_path() {
    local path="$1"
    [[ -e "$path" ]] || return 1

    if command -v realpath > /dev/null 2>&1; then
        realpath "$path" 2> /dev/null && return 0
    fi

    local dir base
    dir=$(cd -P "$(dirname "$path")" 2> /dev/null && pwd) || return 1
    base=$(basename "$path")
    printf '%s/%s\n' "$dir" "$base"
}

external_volume_root() {
    mole_test_path_override MOLE_EXTERNAL_VOLUMES_ROOT /Volumes
}

validate_external_volume_target() {
    local target="$1"
    local root
    root=$(external_volume_root)
    local resolved_root="$root"
    if [[ -e "$root" ]]; then
        resolved_root=$(resolve_existing_path "$root" 2> /dev/null || printf '%s\n' "$root")
    fi
    resolved_root="${resolved_root%/}"

    if [[ -z "$target" ]]; then
        echo "Missing external volume path" >&2
        return 1
    fi
    if [[ "$target" != /* ]]; then
        echo "External volume path must be absolute: $target" >&2
        return 1
    fi
    if [[ "$target" == "$root" || "$target" == "$resolved_root" ]]; then
        echo "Refusing to clean the volumes root directly: $resolved_root" >&2
        return 1
    fi
    if [[ -L "$target" ]]; then
        echo "Refusing to clean symlinked volume path: $target" >&2
        return 1
    fi

    local resolved
    resolved=$(resolve_existing_path "$target") || {
        echo "External volume path does not exist: $target" >&2
        return 1
    }

    if [[ "$resolved" != "$resolved_root/"* ]]; then
        echo "External volume path must be under $resolved_root: $resolved" >&2
        return 1
    fi

    local relative_path="${resolved#"$resolved_root"/}"
    if [[ -z "$relative_path" || "$relative_path" == "$resolved" || "$relative_path" == */* ]]; then
        echo "External cleanup only supports mounted paths directly under $resolved_root: $resolved" >&2
        return 1
    fi

    local disk_info="" disk_info_rc=0 internal="" protocol=""
    disk_info=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" command diskutil info -plist "$resolved" 2> /dev/null) || disk_info_rc=$?
    mole_rc_signal "$disk_info_rc" && return "$disk_info_rc"
    # Partial output, missing fields and string values are not external-disk
    # evidence. Require the successful typed plist rather than localized text.
    if [[ $disk_info_rc -ne 0 ]] ||
        ! internal=$(printf '%s' "$disk_info" | /usr/bin/plutil -extract Internal raw -expect bool -o - - 2> /dev/null) ||
        ! protocol=$(printf '%s' "$disk_info" | /usr/bin/plutil -extract BusProtocol raw -expect string -o - - 2> /dev/null) ||
        [[ -z "$protocol" ]]; then
        echo "Refusing to clean a volume diskutil could not describe: $resolved" >&2
        echo "Check that it is still mounted with diskutil info -plist \"$resolved\", then retry" >&2
        return 1
    fi
    if [[ "$internal" != "false" ]]; then
        echo "Refusing to clean an internal volume: $resolved" >&2
        return 1
    fi

    case "$protocol" in
        SMB | NFS | AFP | CIFS | WebDAV)
            echo "Refusing to clean network volume protocol $protocol: $resolved" >&2
            return 1
            ;;
    esac

    printf '%s\n' "$resolved"
}

_mole_external_volume_final_guard() {
    local target="$1"
    local previous_guard="${_MOLE_EXTERNAL_VOLUME_PREVIOUS_FINAL_GUARD:-}"
    if [[ -n "$previous_guard" && "$previous_guard" != "_mole_external_volume_final_guard" ]] &&
        declare -f "$previous_guard" > /dev/null 2>&1; then
        "$previous_guard" "$target" || return $?
    fi
    _mole_path_matches_identity \
        "$_MOLE_EXTERNAL_VOLUME_GUARD_PATH" \
        "$_MOLE_EXTERNAL_VOLUME_GUARD_PARENT" \
        "$_MOLE_EXTERNAL_VOLUME_GUARD_PARENT_ID" \
        "$_MOLE_EXTERNAL_VOLUME_GUARD_TARGET_ID"
}

# Keep the normal failure short; retain every escaped diagnostic in the logs.
_report_external_metadata_failure() {
    local errors="$1" scan_rc="$2"
    local detail="" first_detail=""
    log_warning_to_file "External volume metadata cleanup stopped (exit $scan_rc)."
    while IFS= read -r detail || [[ -n "$detail" ]]; do
        [[ -n "$detail" ]] || continue
        _mole_escape_log_value detail "$detail"
        log_warning_to_file "$detail"
        debug_log "$detail"
        # The timeout wrapper writes its command trace to the same stderr.
        if [[ -z "$first_detail" && "$detail" != '[TIMEOUT]'* ]]; then
            first_detail="$detail"
        fi
    done < "$errors"
    if [[ -n "$first_detail" ]]; then
        printf '  %b%s%b\n' "$GRAY" "$(truncate_by_display_width "$first_detail" 320)" "$NC"
    fi
    local next_step=""
    case "$first_detail" in
        *'Permission denied'* | *'Operation not permitted'*)
            next_step="Check this path's permissions and your terminal's disk access in System Settings."
            ;;
        *'No such file or directory'* | *'Device not configured'*)
            next_step="Check that the external volume is still connected."
            ;;
        *)
            _mole_escape_log_value next_step "$LOG_FILE"
            next_step="Details: $next_step"
            ;;
    esac
    printf '  %b%s%b\n' "$GRAY" "$next_step" "$NC"
}

clean_external_volume_target() {
    local volume="$1"
    [[ -d "$volume" ]] || return 1
    [[ -L "$volume" ]] && return 1

    if ! _mole_snapshot_path_identity "$volume"; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} External volume cleanup · ${GRAY}could not bind mounted volume, no changes${NC}"
        note_activity
        return 1
    fi
    local _MOLE_EXTERNAL_VOLUME_GUARD_PATH="$volume"
    local _MOLE_EXTERNAL_VOLUME_GUARD_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
    local _MOLE_EXTERNAL_VOLUME_GUARD_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    local _MOLE_EXTERNAL_VOLUME_GUARD_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
    local _MOLE_EXTERNAL_VOLUME_PREVIOUS_FINAL_GUARD="${_MOLE_SAFE_REMOVE_FINAL_GUARD:-}"
    local _MOLE_SAFE_REMOVE_FINAL_GUARD="_mole_external_volume_final_guard"

    # A volume Trash holds items the user can still restore from Finder, so
    # it is never an OS-metadata target. Only temporary staging, .DS_Store and
    # AppleDouble metadata are eligible here.
    local -a top_level_targets=(
        "$volume/.TemporaryItems"
    )
    local cleaned_count=0
    local total_size=0
    local found_any=false
    local volume_name="${volume##*/}"

    start_section_spinner "Scanning external volume..."

    # Materialize the complete AppleDouble inventory before any external-volume
    # mutation. A timed-out find can leave a valid-looking prefix on stdout;
    # consuming that prefix from process substitution used to delete those rows
    # and report success even though the scan itself returned 124.
    local metadata_scan_timeout=15
    local metadata_scan_file=""
    local metadata_scan_errors=""
    if ! metadata_scan_file=$(mktemp_file "external-volume-metadata") ||
        ! metadata_scan_errors=$(create_temp_file); then
        stop_section_spinner
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} External volume cleanup · ${GRAY}could not prepare scan, no changes${NC}"
        note_activity
        return 1
    fi
    local metadata_scan_rc=0
    # Both metadata scans preserve these exact volume roots. Installation
    # staging can be denied by macOS policy even with Full Disk Access.
    # Escape find's pattern syntax so a volume name cannot change the scope.
    local volume_pattern="${volume//\\/\\\\}"
    volume_pattern="${volume_pattern//\*/\\*}"
    volume_pattern="${volume_pattern//\?/\\?}"
    volume_pattern="${volume_pattern//\[/\\[}"
    local -a metadata_exclusions=(
        -xdev \( -path "$volume_pattern/.TemporaryItems" -o -path "$volume_pattern/.Trashes"
        -o -path "$volume_pattern/.Spotlight-V100" -o -path "$volume_pattern/.fseventsd"
        -o -path "$volume_pattern/.DocumentRevisions-V100"
        -o -path "$volume_pattern/.AppInstallationStaging" \) -prune -o
    )
    if [[ "${PROTECT_FINDER_METADATA:-false}" == "true" ]]; then
        # The Finder metadata whitelist row keeps AppleDouble `._*` files.
        : > "$metadata_scan_file" || true
    else
        run_with_timeout "$metadata_scan_timeout" find -P "$volume" "${metadata_exclusions[@]}" \
            -type f -name "._*" -print0 > "$metadata_scan_file" 2> "$metadata_scan_errors" || metadata_scan_rc=$?
    fi
    if [[ $metadata_scan_rc -ne 0 ]]; then
        : > "$metadata_scan_file" || true
        stop_section_spinner
        if mole_rc_timeout "$metadata_scan_rc"; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} External volume cleanup · ${GRAY}scan timed out, no changes${NC}"
        elif [[ $metadata_scan_rc -ge 128 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} External volume cleanup · ${GRAY}scan interrupted, no changes${NC}"
        else
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} External volume cleanup · ${GRAY}scan failed, no changes${NC}"
        fi
        _report_external_metadata_failure "$metadata_scan_errors" "$metadata_scan_rc"
        note_activity
        _mole_record_clean_cancellation "$metadata_scan_rc"
        return "$metadata_scan_rc"
    fi

    local target_path
    for target_path in "${top_level_targets[@]}"; do
        [[ -e "$target_path" ]] || continue
        [[ -L "$target_path" ]] && continue
        if ! _mole_snapshot_path_identity "$target_path"; then
            continue
        fi
        local target_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
        local target_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
        local target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
        if should_protect_path "$target_path" 2> /dev/null || is_path_whitelisted "$target_path" 2> /dev/null; then
            continue
        fi
        # macOS may expose these roots as write/search-only directories. Keep
        # them without sizing or removal; other eligible metadata can proceed.
        if [[ ! -r "$target_path" || ! -x "$target_path" ]]; then
            local kept_reason=""
            _mole_escape_log_value kept_reason "External volume cleanup kept unreadable directory: $target_path"
            log_warning_to_file "$kept_reason"
            debug_log "$kept_reason"
            continue
        fi

        local size_kb=""
        local size_rc=0
        # Readable bytes, like every other cleanup total: one unlistable
        # subfolder must not cancel the rest of the volume's cleanup.
        size_kb=$(get_path_size_kb "$target_path" "" readable 2> /dev/null) || size_rc=$?
        mole_item_size_continues "$size_rc" || return $?
        [[ $size_rc -eq 0 && "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0

        if [[ "$DRY_RUN" == "true" ]]; then
            if ! _mole_path_matches_identity \
                "$target_path" "$target_parent" "$target_parent_id" "$target_id"; then
                continue
            fi
            if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                mole_record_user_sink_dry_run_target "$target_path" "$size_kb" 1 true || continue
            fi
            found_any=true
            cleaned_count=$((cleaned_count + 1))
            total_size=$((total_size + size_kb))
        elif safe_remove "$target_path" true "$size_kb" "" \
            "$target_parent" "$target_parent_id" "$target_id" > /dev/null 2>&1; then
            found_any=true
            cleaned_count=$((cleaned_count + 1))
            total_size=$((total_size + size_kb))
        fi
    done

    if [[ "${PROTECT_DS_STORE:-false}" != "true" ]]; then
        local finder_rc=0
        clean_ds_store_tree "$volume" "${volume_name} volume, .DS_Store" \
            "$metadata_scan_errors" "${metadata_exclusions[@]}" || finder_rc=$?
        if [[ $finder_rc -ne 0 ]]; then
            stop_section_spinner
            _report_external_metadata_failure "$metadata_scan_errors" "$finder_rc"
            _mole_record_clean_cancellation "$finder_rc"
            return "$finder_rc"
        fi
    fi

    while IFS= read -r -d '' metadata_file; do
        [[ -e "$metadata_file" ]] || continue
        [[ -L "$metadata_file" ]] && continue
        if ! _mole_snapshot_path_identity "$metadata_file"; then
            continue
        fi
        local metadata_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
        local metadata_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
        local metadata_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
        if should_protect_path "$metadata_file" 2> /dev/null || is_path_whitelisted "$metadata_file" 2> /dev/null; then
            continue
        fi

        local size_kb=""
        local size_rc=0
        # Readable bytes, like every other cleanup total: one unlistable
        # or missing file must not cancel the rest of the volume's cleanup.
        size_kb=$(get_path_size_kb "$metadata_file" "" readable 2> /dev/null) || size_rc=$?
        mole_item_size_continues "$size_rc" || return $?
        local metadata_size_known=true
        [[ $size_rc -eq 0 && "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0
        mole_rc_timeout "$size_rc" && metadata_size_known=false

        if [[ "$DRY_RUN" == "true" ]]; then
            if ! _mole_path_matches_identity \
                "$metadata_file" "$metadata_parent" "$metadata_parent_id" "$metadata_id"; then
                continue
            fi
            if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                mole_record_user_sink_dry_run_target "$metadata_file" "$size_kb" 1 "$metadata_size_known" || continue
            fi
            found_any=true
            cleaned_count=$((cleaned_count + 1))
            total_size=$((total_size + size_kb))
        elif safe_remove "$metadata_file" true "$size_kb" "" \
            "$metadata_parent" "$metadata_parent_id" "$metadata_id" > /dev/null 2>&1; then
            found_any=true
            cleaned_count=$((cleaned_count + 1))
            total_size=$((total_size + size_kb))
        fi
    done < "$metadata_scan_file"

    stop_section_spinner

    if [[ "$found_any" == "true" ]]; then
        local size_human
        size_human=$(bytes_to_human "$((total_size * 1024))")
        if [[ "$DRY_RUN" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} External volume cleanup${NC} · ${YELLOW}${volume_name}, $(colorize_human_size "$size_human") ${YELLOW}dry${NC}"
        else
            local line_color
            line_color=$(cleanup_result_color_kb "$total_size")
            echo -e "  ${line_color}${ICON_SUCCESS}${NC} External volume cleanup${NC} · ${line_color}${volume_name}, $(colorize_human_size "${size_human}")"
        fi
        mole_add_cleaned_row "$cleaned_count" "$total_size"
        note_activity
    fi

    return 0
}

# A profile can be redirected after discovery. Check the physical parent
# again when the shared guard binds the item and at the final removal.
_ardia_cache_path_is_physical() {
    local target="$1"
    local physical_home="" physical_target=""
    physical_home=$(cd -P "$HOME" 2> /dev/null && pwd -P) || return 1
    physical_target=$(cd -P "$target" 2> /dev/null && pwd -P) || return 1
    local expected="${physical_home%/}${target#"${HOME%/}"}"
    [[ "$physical_target" == "$expected" ]]
}

_ardia_cache_owner_state() {
    local item="${_MOLE_DEV_GUARDED_PATH:-}"
    if [[ -n "$item" ]]; then
        local parent="${item%/*}"
        _ardia_cache_path_is_physical "$parent" || return 2
    fi
    mole_pgrep_any -x "Ardia" -f '/Ardia[.]app/'
}

# The Ardia 0.2.49 layout in #2125 splits Chromium's caches across two
# roots. Service Worker storage can hold sites' offline data.
_clean_ardia_browser_caches() {
    local cache="$HOME/Library/Caches/com.ardia.browser/Chromium"
    local support="$HOME/Library/Application Support/com.ardia.browser/Chromium"
    [[ -d "$cache" || -d "$support" ]] || return 0

    local leaf
    local -a targets=()
    for leaf in \
        "$cache"/{Default,Profile\ *}/{Cache,Code\ Cache} \
        "$support"/{Default,Profile\ *}/{GPUCache,DawnGraphiteCache,DawnWebGPUCache} \
        "$support"/{GraphiteDawnCache,component_crx_cache,extensions_crx_cache}; do
        [[ -d "$leaf" ]] || continue
        _ardia_cache_path_is_physical "$leaf" || continue
        targets+=("$leaf"/*)
    done
    [[ ${#targets[@]} -gt 0 ]] || return 0
    local _MOLE_DEV_PROCESS_GUARD_UNKNOWN_REASON="process or cache path state unknown"
    local rc=0
    _dev_safe_clean_process_guarded _ardia_cache_owner_state "Ardia" "Ardia cache" \
        "${targets[@]}" "Ardia cache" || rc=$?
    [[ $rc -le 1 ]] || return "$rc"
}

# Dew keeps its HTTP cache beside an Accounts folder whose contents are
# unverified and may hold sign-in state, so that folder stays (#2652). Its
# Sparkle cache waits for Dew too: the sweep's owner check cannot match
# com.dewbrowser.macos to a process run from Dew.app.
_clean_dew_browser_cache() {
    local cache="$HOME/Library/Caches/Dew"
    local updater="$HOME/Library/Caches/com.dewbrowser.macos"

    local item
    local -a targets=()
    if [[ ! -L "$cache" ]]; then
        for item in "$cache"/*; do
            case "${item##*/}" in
                [Aa][Cc][Cc][Oo][Uu][Nn][Tt][Ss]) continue ;;
            esac
            [[ -e "$item" ]] || continue
            targets+=("$item")
        done
    fi
    # Whole, as the sweep takes it: the Sparkle folder inside is protected alone.
    [[ -d "$updater" && ! -L "$updater" ]] && targets+=("$updater")
    [[ ${#targets[@]} -gt 0 ]] || return 0
    mole_cleanup_targets_exist "${targets[@]}" || return 0
    if mole_clean_process_guard is_dew_browser_running "Dew started"; then
        _user_safe_clean_process_guarded is_dew_browser_running "Dew" "Dew cache" \
            "${targets[@]}" "Dew cache" || true
    else
        mole_report_guard_stop "Dew cache" mole_defer_cleanup_family "Dew"
    fi
}

# Browser caches (Safari/Chrome/Edge/Firefox).
clean_browsers() {
    # Refusal reason for the browser process guards below.
    local _MOLE_CLEAN_GUARD_REASON=""
    safe_clean ~/Library/Caches/com.apple.Safari/* "Safari cache"
    # Chrome/Chromium. The Caches root holds the live HTTP disk cache, so it
    # waits for Chrome to quit like the Application Support leaves below; an
    # empty or whitelisted root is not worth a deferral. Ask before sizing:
    # walking a running Brave's 1.1GB root took 2s only to defer it.
    if mole_cleanup_targets_exist "$HOME/Library/Caches/Google/Chrome"/*; then
        if mole_clean_process_guard is_google_chrome_running "Chrome started"; then
            _user_safe_clean_process_guarded is_google_chrome_running "Chrome" "Chrome cache" \
                ~/Library/Caches/Google/Chrome/* "Chrome cache" || true
        else
            mole_report_guard_stop "Chrome cache" mole_defer_cleanup_family "Chrome"
        fi
    fi
    # Do not clean Chromium Service Worker ScriptCache. Even when the browser is
    # closed, removing MV3 extension bytecode can break extension service
    # workers and trigger security warnings during dry-run scans. See #785,
    # #964, and #968.
    local chrome_support_has_targets=false
    if mole_cleanup_targets_exist \
        "$HOME/Library/Application Support/Google/Chrome"/*/Application\ Cache/* \
        "$HOME/Library/Application Support/Google/Chrome"/*/Code\ Cache/* \
        "$HOME/Library/Application Support/Google/Chrome"/*/GPUCache/* \
        "$HOME/Library/Application Support/Google/Chrome"/*/DawnCache/* \
        "$HOME/Library/Application Support/Google/Chrome"/*/GrShaderCache/* \
        "$HOME/Library/Application Support/Google/Chrome"/*/GraphiteDawnCache/* \
        "$HOME/Library/Application Support/Google/Chrome"/component_crx_cache/* \
        "$HOME/Library/Application Support/Google/Chrome"/ShaderCache/* \
        "$HOME/Library/Application Support/Google/Chrome"/GrShaderCache/* \
        "$HOME/Library/Application Support/Google/Chrome"/GraphiteDawnCache/* \
        "$HOME/Library/Application Support/Google/Chrome"/Crashpad/completed/* \
        "$HOME/Library/Application Support/Google/Chrome"/OptGuideOnDeviceModel/* \
        "$HOME/Library/Application Support/Google/Chrome"/OptGuideOnDeviceClassifierModel/* \
        "$HOME/Library/Application Support/Google/Chrome"/optimization_guide_model_store/*; then
        chrome_support_has_targets=true
    fi

    local chrome_state=0
    is_google_chrome_running || chrome_state=$?
    if [[ $chrome_state -eq 1 ]]; then
        # On-device AI model stores managed by Chrome's component updater;
        # re-downloaded on demand and often multiple GB (#1179).
        _clean_chrome_profile_caches_guarded || true
    elif [[ $chrome_state -eq 0 && "$chrome_support_has_targets" == "true" ]]; then
        mole_defer_cleanup_family "Chrome"
    elif [[ "$chrome_support_has_targets" == "true" ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Chrome profile caches · skipped (process state unknown)"
        note_activity
    fi
    local _chrome_profile
    for _chrome_profile in "$HOME/Library/Application Support/Google/Chrome"/*/; do
        clean_service_worker_cache "Chrome" "${_chrome_profile%/}/Service Worker/CacheStorage"
    done
    safe_clean ~/Library/Application\ Support/Google/GoogleUpdater/crx_cache/* "GoogleUpdater CRX cache"
    safe_clean ~/Library/Application\ Support/Google/GoogleUpdater/*.old "GoogleUpdater old files"
    # Chromium's Caches root holds its live HTTP disk cache like Chrome's.
    if mole_cleanup_targets_exist "$HOME/Library/Caches/Chromium"/*; then
        if mole_clean_process_guard is_chromium_running "Chromium started"; then
            _user_safe_clean_process_guarded is_chromium_running "Chromium" "Chromium cache" \
                ~/Library/Caches/Chromium/* "Chromium cache" || true
        else
            mole_report_guard_stop "Chromium cache" mole_defer_cleanup_family "Chromium"
        fi
    fi
    safe_clean ~/Library/Caches/com.microsoft.edgemac/* "Edge cache"
    _clean_ardia_browser_caches || return $?
    _clean_dew_browser_cache
    # Arc Browser.
    if [[ -d ~/Library/Application\ Support/Arc ]]; then
        safe_clean ~/Library/Caches/company.thebrowser.Browser/* "Arc cache"
        local _arc_profile
        if mole_clean_process_guard _arc_process_state "Arc started"; then
            safe_clean ~/Library/Application\ Support/Arc/*/Code\ Cache/* "Arc code cache"
            safe_clean ~/Library/Application\ Support/Arc/*/GPUCache/* "Arc GPU cache"
            safe_clean ~/Library/Application\ Support/Arc/*/DawnCache/* "Arc Dawn cache"
            safe_clean ~/Library/Application\ Support/Arc/*/GrShaderCache/* "Arc GR shader cache"
            safe_clean ~/Library/Application\ Support/Arc/*/GraphiteDawnCache/* "Arc Graphite Dawn cache"
            safe_clean ~/Library/Application\ Support/Arc/ShaderCache/* "Arc shader cache"
            safe_clean ~/Library/Application\ Support/Arc/GrShaderCache/* "Arc GR shader cache"
            safe_clean ~/Library/Application\ Support/Arc/GraphiteDawnCache/* "Arc Dawn cache"
            safe_clean ~/Library/Application\ Support/Arc/Crashpad/completed/* "Arc crash reports"
            safe_clean ~/Library/Application\ Support/Arc/User\ Data/*/Code\ Cache/* "Arc code cache"
            safe_clean ~/Library/Application\ Support/Arc/User\ Data/*/GPUCache/* "Arc GPU cache"
            safe_clean ~/Library/Application\ Support/Arc/User\ Data/*/DawnCache/* "Arc Dawn cache"
            safe_clean ~/Library/Application\ Support/Arc/User\ Data/*/GrShaderCache/* "Arc GR shader cache"
            safe_clean ~/Library/Application\ Support/Arc/User\ Data/*/GraphiteDawnCache/* "Arc Graphite Dawn cache"
            safe_clean ~/Library/Application\ Support/Arc/User\ Data/ShaderCache/* "Arc shader cache"
            safe_clean ~/Library/Application\ Support/Arc/User\ Data/GrShaderCache/* "Arc GR shader cache"
            safe_clean ~/Library/Application\ Support/Arc/User\ Data/GraphiteDawnCache/* "Arc Dawn cache"
            safe_clean ~/Library/Application\ Support/Arc/User\ Data/component_crx_cache/* "Arc component CRX cache"
            safe_clean ~/Library/Application\ Support/Arc/User\ Data/extensions_crx_cache/* "Arc extensions CRX cache"
            safe_clean ~/Library/Application\ Support/Arc/User\ Data/Crashpad/completed/* "Arc crash reports"
        else
            mole_report_guard_stop "Arc profile caches" debug_log "Arc is running, skipping Arc profile caches"
        fi
        for _arc_profile in "$HOME/Library/Application Support/Arc"/*/; do
            clean_service_worker_cache "Arc" "${_arc_profile%/}/Service Worker/CacheStorage"
        done
        for _arc_profile in "$HOME/Library/Application Support/Arc/User Data"/*/; do
            [[ -d "$_arc_profile" ]] || continue
            clean_service_worker_cache "Arc" "${_arc_profile%/}/Service Worker/CacheStorage"
        done
    fi
    # Dia Browser. The bundle-ID cache can hold Sentry state and Sparkle updates;
    # should_protect_path keeps the Sparkle directory out of this wildcard sweep.
    # Chromium caches live under ~/Library/Caches/Dia/User Data (HTTP and code)
    # and ~/Library/Application Support/Dia/User Data (GPU and CRX).
    # Only the observed cache leaves are listed below, not Arc's full layout.
    safe_clean ~/Library/Caches/company.thebrowser.dia/* "Dia cache"
    if [[ -d ~/Library/Application\ Support/Dia ]]; then
        local _dia_profile
        local _dia_process_state=2
        if command -v pgrep > /dev/null 2>&1; then
            if pgrep -x "Dia" > /dev/null 2>&1; then
                _dia_process_state=0
            else
                _dia_process_state=$?
            fi
        fi
        if [[ $_dia_process_state -eq 1 ]]; then
            safe_clean ~/Library/Caches/Dia/User\ Data/*/Cache/* "Dia HTTP cache"
            safe_clean ~/Library/Caches/Dia/User\ Data/*/Code\ Cache/* "Dia code cache"
            safe_clean ~/Library/Application\ Support/Dia/User\ Data/GraphiteDawnCache/* "Dia Graphite Dawn cache"
            safe_clean ~/Library/Application\ Support/Dia/User\ Data/GPUPersistentCache/* "Dia GPU cache"
            safe_clean ~/Library/Application\ Support/Dia/User\ Data/component_crx_cache/* "Dia component CRX cache"
            safe_clean ~/Library/Application\ Support/Dia/User\ Data/extensions_crx_cache/* "Dia extensions CRX cache"
            safe_clean ~/Library/Application\ Support/Dia/User\ Data/*/DawnGraphiteCache/* "Dia Dawn Graphite cache"
            safe_clean ~/Library/Application\ Support/Dia/User\ Data/*/DawnWebGPUCache/* "Dia Dawn WebGPU cache"
            safe_clean ~/Library/Application\ Support/Dia/User\ Data/*/GPUCache/* "Dia GPU cache"
        else
            local _dia_skip_reason="Dia running"
            [[ $_dia_process_state -gt 1 ]] && _dia_skip_reason="process state unknown"
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Dia Application Support cache · skipped ($_dia_skip_reason)"
            note_activity
        fi
        for _dia_profile in "$HOME/Library/Application Support/Dia/User Data"/*/; do
            [[ -d "$_dia_profile" ]] || continue
            clean_service_worker_cache "Dia" "${_dia_profile%/}/Service Worker/CacheStorage"
        done
    fi
    if [[ -d ~/Library/Application\ Support/BraveSoftware ]]; then
        if mole_cleanup_targets_exist "$HOME/Library/Caches/BraveSoftware/Brave-Browser"/*; then
            if mole_clean_process_guard is_brave_browser_running "Brave started"; then
                _user_safe_clean_process_guarded is_brave_browser_running "Brave" "Brave cache" \
                    ~/Library/Caches/BraveSoftware/Brave-Browser/* "Brave cache" || true
            else
                mole_report_guard_stop "Brave cache" mole_defer_cleanup_family "Brave"
            fi
        fi
        local _brave_profile
        if mole_clean_process_guard is_brave_browser_running "Brave started"; then
            safe_clean ~/Library/Application\ Support/BraveSoftware/Brave-Browser/*/Application\ Cache/* "Brave app cache"
            safe_clean ~/Library/Application\ Support/BraveSoftware/Brave-Browser/*/Code\ Cache/* "Brave code cache"
            safe_clean ~/Library/Application\ Support/BraveSoftware/Brave-Browser/*/GPUCache/* "Brave GPU cache"
            safe_clean ~/Library/Application\ Support/BraveSoftware/Brave-Browser/*/DawnCache/* "Brave Dawn cache"
            safe_clean ~/Library/Application\ Support/BraveSoftware/Brave-Browser/*/GrShaderCache/* "Brave GR shader cache"
            safe_clean ~/Library/Application\ Support/BraveSoftware/Brave-Browser/*/GraphiteDawnCache/* "Brave Graphite Dawn cache"
            safe_clean ~/Library/Application\ Support/BraveSoftware/Brave-Browser/component_crx_cache/* "Brave component CRX cache"
            safe_clean ~/Library/Application\ Support/BraveSoftware/Brave-Browser/ShaderCache/* "Brave shader cache"
            safe_clean ~/Library/Application\ Support/BraveSoftware/Brave-Browser/GrShaderCache/* "Brave GR shader cache"
            safe_clean ~/Library/Application\ Support/BraveSoftware/Brave-Browser/GraphiteDawnCache/* "Brave Dawn cache"
            safe_clean ~/Library/Application\ Support/BraveSoftware/Brave-Browser/Crashpad/completed/* "Brave crash reports"
        else
            mole_report_guard_stop "Brave profile caches" debug_log "Brave is running, skipping Brave profile caches"
        fi
        for _brave_profile in "$HOME/Library/Application Support/BraveSoftware/Brave-Browser"/*/; do
            clean_service_worker_cache "Brave" "${_brave_profile%/}/Service Worker/CacheStorage"
        done
    fi
    # Helium Browser.
    if [[ -d ~/Library/Application\ Support/net.imput.helium ]]; then
        if mole_cleanup_targets_exist "$HOME/Library/Caches/net.imput.helium"/*; then
            if mole_clean_process_guard is_helium_browser_running "Helium started"; then
                _user_safe_clean_process_guarded is_helium_browser_running "Helium" "Helium cache" \
                    ~/Library/Caches/net.imput.helium/* "Helium cache" || true
            else
                mole_report_guard_stop "Helium cache" mole_defer_cleanup_family "Helium"
            fi
        fi
        local _helium_profile
        if mole_clean_process_guard is_helium_browser_running "Helium started"; then
            safe_clean ~/Library/Application\ Support/net.imput.helium/*/GPUCache/* "Helium GPU cache"
            safe_clean ~/Library/Application\ Support/net.imput.helium/component_crx_cache/* "Helium component cache"
            safe_clean ~/Library/Application\ Support/net.imput.helium/extensions_crx_cache/* "Helium extensions cache"
            safe_clean ~/Library/Application\ Support/net.imput.helium/GrShaderCache/* "Helium shader cache"
            safe_clean ~/Library/Application\ Support/net.imput.helium/GraphiteDawnCache/* "Helium Dawn cache"
            safe_clean ~/Library/Application\ Support/net.imput.helium/ShaderCache/* "Helium shader cache"
            safe_clean ~/Library/Application\ Support/net.imput.helium/*/Application\ Cache/* "Helium app cache"
            for _helium_profile in "$HOME/Library/Application Support/net.imput.helium"/*/; do
                [[ -d "$_helium_profile" ]] || continue
                clean_service_worker_cache "Helium" "${_helium_profile%/}/Service Worker/CacheStorage" \
                    _helium_service_worker_delete_guard_allows
            done
        else
            mole_report_guard_stop "Helium profile caches" debug_log "Helium is running, skipping Helium profile caches"
        fi
    fi
    # Yandex Browser.
    if [[ -d ~/Library/Application\ Support/Yandex ]]; then
        safe_clean ~/Library/Caches/Yandex/YandexBrowser/* "Yandex cache"
        safe_clean ~/Library/Application\ Support/Yandex/YandexBrowser/ShaderCache/* "Yandex shader cache"
        safe_clean ~/Library/Application\ Support/Yandex/YandexBrowser/GrShaderCache/* "Yandex GR shader cache"
        safe_clean ~/Library/Application\ Support/Yandex/YandexBrowser/GraphiteDawnCache/* "Yandex Dawn cache"
        safe_clean ~/Library/Application\ Support/Yandex/YandexBrowser/*/GPUCache/* "Yandex GPU cache"
    fi
    local firefox_state=0
    _firefox_process_state || firefox_state=$?
    local firefox_cache_targets=false
    local firefox_profile_cache_targets=false
    mole_cleanup_targets_exist "$HOME/Library/Caches/Firefox"/* && firefox_cache_targets=true
    mole_cleanup_targets_exist "$HOME/Library/Application Support/Firefox/Profiles"/*/cache2/* && firefox_profile_cache_targets=true
    if [[ $firefox_state -eq 0 ]]; then
        if [[ "$firefox_cache_targets" == "true" || "$firefox_profile_cache_targets" == "true" ]]; then
            mole_defer_cleanup_family "Firefox"
        fi
    elif [[ $firefox_state -eq 1 ]]; then
        _clean_firefox_caches_guarded || true
    elif [[ "$firefox_cache_targets" == "true" || "$firefox_profile_cache_targets" == "true" ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Firefox caches · skipped (process state unknown)"
        note_activity
    fi
    safe_clean ~/Library/Caches/com.operasoftware.Opera/* "Opera cache"
    # Vivaldi Browser.
    if [[ -d ~/Library/Application\ Support/Vivaldi ]]; then
        safe_clean ~/Library/Caches/com.vivaldi.Vivaldi/* "Vivaldi cache"
        local _vivaldi_profile
        if mole_clean_process_guard _vivaldi_process_state "Vivaldi started"; then
            safe_clean ~/Library/Application\ Support/Vivaldi/*/Code\ Cache/* "Vivaldi code cache"
            safe_clean ~/Library/Application\ Support/Vivaldi/*/GPUCache/* "Vivaldi GPU cache"
            safe_clean ~/Library/Application\ Support/Vivaldi/*/DawnCache/* "Vivaldi Dawn cache"
            safe_clean ~/Library/Application\ Support/Vivaldi/*/GrShaderCache/* "Vivaldi GR shader cache"
            safe_clean ~/Library/Application\ Support/Vivaldi/*/GraphiteDawnCache/* "Vivaldi Graphite Dawn cache"
            safe_clean ~/Library/Application\ Support/Vivaldi/ShaderCache/* "Vivaldi shader cache"
            safe_clean ~/Library/Application\ Support/Vivaldi/GrShaderCache/* "Vivaldi GR shader cache"
            safe_clean ~/Library/Application\ Support/Vivaldi/GraphiteDawnCache/* "Vivaldi Dawn cache"
            safe_clean ~/Library/Application\ Support/Vivaldi/Crashpad/completed/* "Vivaldi crash reports"
        else
            mole_report_guard_stop "Vivaldi profile caches" debug_log "Vivaldi is running, skipping Vivaldi profile caches"
        fi
        for _vivaldi_profile in "$HOME/Library/Application Support/Vivaldi"/*/; do
            clean_service_worker_cache "Vivaldi" "${_vivaldi_profile%/}/Service Worker/CacheStorage"
        done
    fi
    safe_clean ~/Library/Caches/Comet/* "Comet cache"
    safe_clean ~/Library/Caches/com.kagi.kagimacOS/* "Orion cache"
    safe_clean ~/Library/Caches/zen/* "Zen cache"
    clean_chrome_old_versions || return $?
    clean_edge_old_versions || return $?
    clean_edge_updater_old_versions || return $?
    clean_brave_old_versions || return $?
    # QQ Browser 3 (Chromium-based).
    if [[ -d ~/Library/Application\ Support/QQBrowser3 ]]; then
        safe_clean ~/Library/Caches/com.tencent.QQBrowser3/* "QQ Browser cache"
        if mole_clean_process_guard _qqbrowser_process_state "QQ Browser started"; then
            safe_clean ~/Library/Application\ Support/QQBrowser3/*/Code\ Cache/* "QQ Browser code cache"
            safe_clean ~/Library/Application\ Support/QQBrowser3/*/GPUCache/* "QQ Browser GPU cache"
            safe_clean ~/Library/Application\ Support/QQBrowser3/ShaderCache/* "QQ Browser shader cache"
            safe_clean ~/Library/Application\ Support/QQBrowser3/GrShaderCache/* "QQ Browser GR shader cache"
            safe_clean ~/Library/Application\ Support/QQBrowser3/GraphiteDawnCache/* "QQ Browser Dawn cache"
            safe_clean ~/Library/Application\ Support/QQBrowser3/component_crx_cache/* "QQ Browser component cache"
            safe_clean ~/Library/Application\ Support/QQBrowser3/Crashpad/completed/* "QQ Browser crash reports"
        else
            mole_report_guard_stop "QQ Browser profile caches" debug_log "QQ Browser is running, skipping QQ Browser profile caches"
        fi
    fi
    # BrowserOS (Chromium-based agentic browser).
    if [[ -d ~/Library/Application\ Support/BrowserOS || -d ~/Library/Caches/BrowserOS ]]; then
        if mole_clean_process_guard _browseros_process_state "BrowserOS started"; then
            safe_clean ~/Library/Caches/BrowserOS/*/Cache/* "BrowserOS HTTP cache"
            safe_clean ~/Library/Caches/BrowserOS/*/Code\ Cache/* "BrowserOS code cache"
            safe_clean ~/Library/Application\ Support/BrowserOS/*/GPUCache/* "BrowserOS GPU cache"
            safe_clean ~/Library/Application\ Support/BrowserOS/*/DawnGraphiteCache/* "BrowserOS Dawn Graphite cache"
            safe_clean ~/Library/Application\ Support/BrowserOS/*/DawnWebGPUCache/* "BrowserOS Dawn WebGPU cache"
            safe_clean ~/Library/Application\ Support/BrowserOS/ShaderCache/* "BrowserOS shader cache"
            safe_clean ~/Library/Application\ Support/BrowserOS/GrShaderCache/* "BrowserOS GR shader cache"
            safe_clean ~/Library/Application\ Support/BrowserOS/GraphiteDawnCache/* "BrowserOS Dawn cache"
            safe_clean ~/Library/Application\ Support/BrowserOS/GPUPersistentCache/* "BrowserOS GPU persistent cache"
            safe_clean ~/Library/Application\ Support/BrowserOS/component_crx_cache/* "BrowserOS component cache"
            safe_clean ~/Library/Application\ Support/BrowserOS/Crashpad/completed/* "BrowserOS crash reports"
        else
            mole_report_guard_stop "BrowserOS profile caches" debug_log "BrowserOS is running, skipping BrowserOS profile caches"
        fi
    fi
}

# Cloud storage caches.
_baidu_netdisk_code_cache_process_state() {
    # The shared process guard passes the candidate here at preview and deletion.
    # A linked directory could redirect the cleanup outside Baidu's sandbox.
    local ancestor="${_MOLE_DEV_GUARDED_PATH:-}"
    [[ -d "$ancestor" ]] || return 2
    while [[ "$ancestor" != "$HOME" ]]; do
        [[ "$ancestor" == "$HOME/"* && ! -L "$ancestor" ]] || return 2
        ancestor="${ancestor%/*}"
    done
    mole_pgrep_any -x "BaiduNetdisk" -f '/BaiduNetdisk[.]app/Contents/'
}

clean_cloud_storage() {
    if [[ "${MO_DEBUG:-0}" == "1" ]]; then
        echo "[DEBUG] Cleaning cloud storage caches..." >&2
    fi
    local dropbox_state=0
    _dropbox_process_state || dropbox_state=$?
    if [[ $dropbox_state -eq 0 ]]; then
        if mole_cleanup_targets_exist \
            "$HOME/Library/Caches/com.getdropbox.dropbox" \
            "$HOME/Library/Caches"/com.dropbox.*; then
            mole_defer_cleanup_family "Dropbox"
        fi
    elif [[ $dropbox_state -eq 1 ]]; then
        _clean_dropbox_caches_guarded || true
    elif mole_cleanup_targets_exist \
        "$HOME/Library/Caches/com.getdropbox.dropbox" \
        "$HOME/Library/Caches"/com.dropbox.*; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Dropbox cache · skipped (process state unknown)"
        note_activity
    fi
    local google_drive_state=0
    _google_drive_process_state || google_drive_state=$?
    if [[ $google_drive_state -eq 0 ]]; then
        if mole_cleanup_targets_exist "$HOME/Library/Caches/com.google.GoogleDrive"; then
            mole_defer_cleanup_family "Google Drive"
        fi
    elif [[ $google_drive_state -eq 1 ]]; then
        _user_safe_clean_process_guarded \
            _google_drive_process_state \
            "Google Drive" \
            "Google Drive cache" \
            ~/Library/Caches/com.google.GoogleDrive \
            "Google Drive cache" || true
    elif mole_cleanup_targets_exist "$HOME/Library/Caches/com.google.GoogleDrive"; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Google Drive cache · skipped (process state unknown)"
        note_activity
    fi
    safe_clean ~/Library/Caches/com.baidu.netdisk "Baidu Netdisk cache"
    local baidu_code="$HOME/Library/Containers/com.baidu.netdisk/Data/Library/Application Support/baidunetdisk/Code Cache"
    if has_full_disk_access && [[ -d "$baidu_code/js" || -d "$baidu_code/wasm" ]]; then
        local _MOLE_DEV_PROCESS_GUARD_UNKNOWN_REASON="process or cache path state unknown"
        # Chromium-generated JavaScript and WebAssembly only. Keep downloads,
        # session storage, IndexedDB and other app data outside these leaves.
        local baidu_rc=0
        _dev_safe_clean_process_guarded _baidu_netdisk_code_cache_process_state \
            "Baidu Netdisk" "Baidu Netdisk code cache" \
            "$baidu_code/js" "$baidu_code/wasm" "Baidu Netdisk code cache" || baidu_rc=$?
        [[ $baidu_rc -le 1 ]] || return "$baidu_rc"
    fi
    safe_clean ~/Library/Caches/com.alibaba.teambitiondisk "Alibaba Cloud cache"
    safe_clean ~/Library/Caches/com.box.desktop "Box cache"
    local onedrive_state=0
    _onedrive_process_state || onedrive_state=$?
    if [[ $onedrive_state -eq 0 ]]; then
        if mole_cleanup_targets_exist "$HOME/Library/Caches/com.microsoft.OneDrive"; then
            mole_defer_cleanup_family "OneDrive"
        fi
    elif [[ $onedrive_state -eq 1 ]]; then
        _user_safe_clean_process_guarded \
            _onedrive_process_state \
            "OneDrive" \
            "OneDrive cache" \
            ~/Library/Caches/com.microsoft.OneDrive \
            "OneDrive cache" || true
    elif mole_cleanup_targets_exist "$HOME/Library/Caches/com.microsoft.OneDrive"; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} OneDrive cache · skipped (process state unknown)"
        note_activity
    fi
}

# Office app caches.
clean_office_applications() {
    # Bound every explicit Office App Container probe as one section.
    local _MOLE_CONTAINER_CACHE_PROBE_DEADLINE=""
    if [[ "${MO_DEBUG:-0}" == "1" ]]; then
        echo "[DEBUG] Cleaning office application caches..." >&2
    fi
    safe_clean ~/Library/Caches/com.microsoft.Word "Microsoft Word cache"
    if [[ "${MO_DEBUG:-0}" == "1" ]]; then
        echo "[DEBUG] Cleaning Word container cache..." >&2
    fi
    safe_clean ~/Library/Containers/com.microsoft.Word/Data/Library/Caches/* "Microsoft Word container cache"
    safe_clean ~/Library/Containers/com.microsoft.Word/Data/tmp/* "Microsoft Word temp files"
    safe_clean ~/Library/Containers/com.microsoft.Word/Data/Library/Logs/* "Microsoft Word container logs"
    safe_clean ~/Library/Caches/com.microsoft.Excel "Microsoft Excel cache"
    if [[ "${MO_DEBUG:-0}" == "1" ]]; then
        echo "[DEBUG] Cleaning Excel container cache..." >&2
    fi
    safe_clean ~/Library/Containers/com.microsoft.Excel/Data/Library/Caches/* "Microsoft Excel container cache"
    safe_clean ~/Library/Containers/com.microsoft.Excel/Data/tmp/* "Microsoft Excel temp files"
    safe_clean ~/Library/Containers/com.microsoft.Excel/Data/Library/Logs/* "Microsoft Excel container logs"
    safe_clean ~/Library/Caches/com.microsoft.Powerpoint "Microsoft PowerPoint cache"
    safe_clean ~/Library/Caches/com.microsoft.Outlook/* "Microsoft Outlook cache"
    safe_clean ~/Library/Caches/com.apple.iWork.* "Apple iWork cache"
    safe_clean ~/Library/Caches/com.kingsoft.wpsoffice.mac "WPS Office cache"
    safe_clean ~/Library/Caches/org.mozilla.thunderbird/* "Thunderbird cache"
    safe_clean ~/Library/Caches/com.apple.mail/* "Apple Mail cache"
}

# Virtualization caches.
clean_utm_caches() {
    local _MOLE_CONTAINER_CACHE_PROBE_DEADLINE=""
    # Same reason as Mail Downloads: no UTM targets, no process question.
    mole_cleanup_targets_exist \
        "$HOME/Library/Caches/com.utmapp.UTM"/* \
        "$HOME/Library/Containers/com.utmapp.UTM/Data/Library/Caches"/* \
        "$HOME/Library/Containers/com.utmapp.UTM/Data/tmp"/* || return 0
    local _MOLE_CLEAN_GUARD_REASON=""
    if ! mole_clean_process_guard _utm_process_state "UTM started"; then
        mole_report_guard_stop "UTM caches" debug_log "Skipping UTM caches while UTM is running"
        return 0
    fi

    safe_clean ~/Library/Caches/com.utmapp.UTM/* "UTM app cache"
    safe_clean ~/Library/Containers/com.utmapp.UTM/Data/Library/Caches/* "UTM sandbox cache"
    safe_clean ~/Library/Containers/com.utmapp.UTM/Data/tmp/* "UTM temporary files"
}

clean_tart_caches() {
    local cache_root="$HOME/.tart/cache"
    [[ -d "$cache_root" ]] || return 0
    command -v tart > /dev/null 2>&1 || return 0

    local cache_size_kb=""
    local size_rc=0
    cache_size_kb=$(get_path_size_kb "$cache_root" "" readable 2> /dev/null) || size_rc=$?
    if [[ $size_rc -eq 0 ]]; then
        [[ "$cache_size_kb" =~ ^[0-9]+$ ]] || cache_size_kb=0
        [[ "$cache_size_kb" -gt 0 ]] || return 0
    else
        mole_item_size_continues "$size_rc" || return $?
        cache_size_kb=""
    fi

    if is_path_whitelisted "$cache_root"; then
        if [[ "${DRY_RUN:-false}" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Tart caches · would skip (whitelist)"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Tart caches · skipped (whitelist)"
        fi
        note_activity
        return 0
    fi

    local tart_state=0
    mole_pgrep_any -x "tart" || tart_state=$?
    if [[ $tart_state -ne 1 ]]; then
        if [[ $tart_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Tart caches · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Tart"
        fi
        return 0
    fi

    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        if [[ -n "$cache_size_kb" ]]; then
            local cache_size_human
            cache_size_human=$(bytes_to_human "$((cache_size_kb * 1024))")
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Tart caches · would prune items older than ${MOLE_ORPHAN_AGE_DAYS} days (${cache_size_human})"
        else
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Tart caches · would prune items older than ${MOLE_ORPHAN_AGE_DAYS} days"
        fi
        echo -e "    ${GRAY}tart prune --entries caches --older-than ${MOLE_ORPHAN_AGE_DAYS}${NC}"
        note_activity
        return 0
    fi

    if [[ -t 1 ]]; then
        start_section_spinner "Pruning Tart caches..."
    fi
    local prune_succeeded=false
    local prune_rc=0
    tart_state=0
    mole_pgrep_any -x "tart" || tart_state=$?
    if [[ $tart_state -ne 1 ]]; then
        [[ -t 1 ]] && stop_section_spinner
        if [[ $tart_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Tart caches · stopped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Tart"
        fi
        return 0
    elif run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" tart prune --entries caches --older-than "$MOLE_ORPHAN_AGE_DAYS" > /dev/null 2>&1; then
        prune_succeeded=true
    else
        prune_rc=$?
    fi
    if [[ -t 1 ]]; then
        stop_section_spinner
    fi
    if mole_rc_signal "$prune_rc"; then
        # Ctrl-C while tart holds the terminal reaches only the child.
        debug_log "Tart caches: owner command interrupted (exit $prune_rc)"
        _mole_record_clean_cancellation "$prune_rc" "Tart caches"
        return "$prune_rc"
    fi

    if [[ "$prune_succeeded" != "true" ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Tart caches · prune failed"
        debug_log "tart prune failed for cache-only ${MOLE_ORPHAN_AGE_DAYS}-day policy"
        note_activity
        return 0
    fi

    # The prune already ran, so log it before a signal during the recount
    # stops the run.
    log_operation "${MOLE_CURRENT_COMMAND:-clean}" "REMOVED" "$cache_root" "owner command: Tart caches"

    local reclaimed_kb=0
    local reclaimed_known=false
    local post_rc=0
    if [[ -n "$cache_size_kb" ]]; then
        local remaining_kb=0
        remaining_kb=$(get_path_size_kb "$cache_root" "" readable 2> /dev/null) || post_rc=$?
        if [[ $post_rc -eq 0 ]]; then
            [[ "$remaining_kb" =~ ^[0-9]+$ ]] || remaining_kb=0
            reclaimed_kb=$((cache_size_kb - remaining_kb))
            [[ "$reclaimed_kb" -ge 0 ]] || reclaimed_kb=0
            reclaimed_known=true
        fi
    fi

    if [[ "$reclaimed_known" == "true" ]]; then
        echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Tart caches · pruned, $(bytes_to_human "$((reclaimed_kb * 1024))") reclaimed"
        mole_add_cleaned_row 0 "$reclaimed_kb"
    else
        echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Tart caches · pruned"
    fi
    note_activity
    if [[ $post_rc -ne 0 ]]; then
        mole_item_size_continues "$post_rc" || return $?
    fi
}

clean_virtualization_tools() {
    stop_section_spinner
    safe_clean ~/Library/Caches/com.vmware.fusion "VMware Fusion cache"
    safe_clean ~/Library/Caches/com.parallels.* "Parallels cache"
    clean_utm_caches
    safe_clean ~/VirtualBox\ VMs/.cache "VirtualBox cache"
    safe_clean ~/Library/Caches/lima/download/by-url-sha256/* "Lima download cache"
    safe_clean ~/.vagrant.d/tmp/* "Vagrant temporary files"
    clean_tart_caches
}

# Estimate item size for Application Support cleanup.
# Files use stat; directories use du with timeout to avoid long blocking scans.
app_support_entry_count_capped() {
    local dir="$1"
    local maxdepth="${2:-1}"
    local cap="${3:-101}"
    local count=0

    while IFS= read -r -d '' _entry; do
        count=$((count + 1))
        if ((count >= cap)); then
            break
        fi
    done < <(command find "$dir" -mindepth 1 -maxdepth "$maxdepth" -print0 2> /dev/null)

    [[ "$count" =~ ^[0-9]+$ ]] || count=0
    printf '%s\n' "$count"
}

app_support_item_size_bytes() {
    local item="$1"
    local timeout_seconds="${2:-0.4}"

    if [[ -f "$item" && ! -L "$item" ]]; then
        local file_bytes
        file_bytes=$("$STAT_BSD" -f%z "$item" 2> /dev/null || echo "0")
        [[ "$file_bytes" =~ ^[0-9]+$ ]] || return 1
        printf '%s\n' "$file_bytes"
        return 0
    fi

    if [[ -d "$item" && ! -L "$item" ]]; then
        # Fast path: if directory has too many items, skip detailed size calculation
        # to avoid hanging on deep directories (e.g., node_modules, .git)
        local item_count
        item_count=$(app_support_entry_count_capped "$item" 2 10001)
        if [[ "$item_count" -gt 10000 ]]; then
            # Return 1 to signal "too many items, size unknown"
            return 1
        fi

        local du_output
        # Use stricter timeout for directories
        if ! du_output=$(run_with_timeout "$timeout_seconds" du -skP "$item" 2> /dev/null); then
            return 1
        fi

        local size_kb="${du_output%%[^0-9]*}"
        [[ "$size_kb" =~ ^[0-9]+$ ]] || return 1
        printf '%s\n' "$((size_kb * 1024))"
        return 0
    fi

    return 1
}

app_support_dir_has_regenerable_cache_markers() {
    local app_dir="$1"
    local marker

    for marker in \
        "$app_dir/Code Cache" \
        "$app_dir/GPUCache" \
        "$app_dir/DawnCache" \
        "$app_dir/GrShaderCache" \
        "$app_dir/GraphiteDawnCache" \
        "$app_dir/DawnGraphiteCache" \
        "$app_dir/DawnWebGPUCache" \
        "$app_dir/Crashpad"; do
        [[ -e "$marker" ]] && return 0
    done

    return 1
}

# Application Support logs/caches.
clean_application_support_logs() {
    if [[ ! -d "$HOME/Library/Application Support" ]] || ! ls "$HOME/Library/Application Support" > /dev/null 2>&1; then
        note_activity
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Skipped: No permission to access Application Support"
        return 0
    fi
    start_section_spinner "Scanning Application Support..."
    local total_size_bytes=0
    local total_size_partial=false
    local app_support_cancel_rc=0
    local cleaned_count=0
    local found_any=false
    local size_timeout_seconds=0.4
    # Enable nullglob for safe globbing.
    local _ng_state
    _ng_state=$(shopt -p nullglob || true)
    shopt -s nullglob
    local app_count=0
    local total_apps
    # Temporarily disable pipefail here so that a partial find failure (e.g. TCC
    # restrictions on macOS 26+) does not propagate through the pipeline and abort
    # the whole scan via set -e.
    local pipefail_was_set=false
    if [[ -o pipefail ]]; then
        pipefail_was_set=true
        set +o pipefail
    fi
    total_apps=$(command find "$HOME/Library/Application Support" -mindepth 1 -maxdepth 1 -type d 2> /dev/null | wc -l | tr -d ' ')
    [[ "$total_apps" =~ ^[0-9]+$ ]] || total_apps=0
    local last_progress_update
    last_progress_update=$(get_epoch_seconds)
    local _MOLE_CLAUDE_PREVIOUS_FINAL_GUARD="${_MOLE_SAFE_REMOVE_FINAL_GUARD:-}"
    local app_sink_guard claude_support_path
    for app_dir in ~/Library/Application\ Support/*; do
        [[ -d "$app_dir" ]] || continue
        app_sink_guard="$_MOLE_CLAUDE_PREVIOUS_FINAL_GUARD"
        if [[ -n "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]]; then
            claude_support_path="$app_dir"
            # This sweep enumerates children, so an app-directory symlink can
            # reach the same support data through a different spelling.
            if ! _mole_claude_desktop_path "$app_dir" &&
                [[ -L "$app_dir" || -L "${app_dir%/*}" || -L "$HOME/Library" ]]; then
                claude_support_path=$(cd -P -- "$app_dir" 2> /dev/null && pwd -P) || claude_support_path="$app_dir"
            fi
            if _mole_claude_desktop_path "$claude_support_path"; then
                _mole_claude_desktop_can_clean || continue
                app_sink_guard=_mole_claude_desktop_final_guard
            fi
        fi
        local app_name="${app_dir##*/}"
        app_count=$((app_count + 1))
        update_progress_if_needed "$app_count" "$total_apps" last_progress_update 1 "Application Support" || true
        local is_protected=false
        if is_path_whitelisted "$app_dir" 2> /dev/null; then
            is_protected=true
        elif should_protect_path "$app_dir" 2> /dev/null; then
            is_protected=true
        elif should_protect_data "$app_name"; then
            is_protected=true
        else
            local app_name_lower
            mole_ascii_lowercase app_name_lower "$app_name"
            if [[ "$app_name_lower" != "$app_name" ]] && should_protect_data "$app_name_lower"; then
                is_protected=true
            fi
        fi
        if [[ "$is_protected" == "true" ]]; then
            continue
        fi
        if is_critical_system_component "$app_name"; then
            continue
        fi
        local -a start_candidates=(
            "$app_dir/Code Cache"
            "$app_dir/GPUCache"
            "$app_dir/DawnCache"
            "$app_dir/GrShaderCache"
            "$app_dir/GraphiteDawnCache"
            "$app_dir/DawnGraphiteCache"
            "$app_dir/DawnWebGPUCache"
            "$app_dir/Crashpad/completed"
        )
        if app_support_dir_has_regenerable_cache_markers "$app_dir"; then
            start_candidates+=(
                "$app_dir/Cache"
                "$app_dir/CachedData"
            )
        fi
        local -a non_empty_candidates=()
        for candidate in "${start_candidates[@]}"; do
            _mole_dir_has_entries "$candidate" || continue
            if should_protect_path "$candidate" 2> /dev/null || is_path_whitelisted "$candidate" 2> /dev/null; then
                continue
            fi
            non_empty_candidates+=("$candidate")
        done
        [[ ${#non_empty_candidates[@]} -gt 0 ]] || continue
        if app_support_dir_in_use "$app_dir"; then
            if [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] && mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"; then
                app_support_cancel_rc="$MOLE_CLEAN_CANCEL_STATUS"
                break
            fi
            debug_log "Application Support: kept $app_name caches, the app is running"
            continue
        fi
        # Application Support can hold licenses, databases, offline assets and
        # session state. Keep this generic pass to explicit, regenerable cache
        # subtrees only; app-specific log/cache cleanup belongs in allowlisted
        # app modules above.
        for candidate in "${non_empty_candidates[@]}"; do
            if [[ -d "$candidate" ]]; then
                # The app may have started while earlier candidates were sized.
                if app_support_dir_in_use "$app_dir"; then
                    if [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] && mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"; then
                        app_support_cancel_rc="$MOLE_CLEAN_CANCEL_STATUS"
                    else
                        debug_log "Application Support: kept $app_name caches, the app started"
                    fi
                    break
                fi
                # Quick count check - skip if too many items to avoid hanging
                local quick_count
                quick_count=$(app_support_entry_count_capped "$candidate" 1 101)
                if [[ "$quick_count" -gt 100 ]]; then
                    # Too many items - use bulk removal instead of item-by-item
                    local app_label="$app_name"
                    if [[ ${#app_label} -gt 24 ]]; then
                        app_label="${app_label:0:21}..."
                    fi
                    stop_section_spinner
                    start_section_spinner "Scanning Application Support... $app_count/$total_apps [$app_label, bulk clean]"
                    if [[ "$DRY_RUN" == "true" ]]; then
                        if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                            if [[ "$app_sink_guard" == _mole_claude_desktop_final_guard ]]; then
                                _mole_claude_desktop_can_clean || continue
                            fi
                            mole_record_user_sink_dry_run_target "$candidate" 0 1 false || continue
                        fi
                    else
                        # Remove entire candidate directory in one go
                        local remove_rc=0
                        _MOLE_SAFE_REMOVE_FINAL_GUARD="$app_sink_guard" safe_remove "$candidate" true > /dev/null 2>&1 || remove_rc=$?
                        if mole_rc_signal "$remove_rc" || {
                            mole_rc_timeout "$remove_rc" &&
                                [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] &&
                                mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"
                        }; then
                            app_support_cancel_rc="$remove_rc"
                            if mole_rc_timeout "$remove_rc" && [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] &&
                                mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"; then
                                app_support_cancel_rc="$MOLE_CLEAN_CANCEL_STATUS"
                            fi
                            break
                        fi
                        [[ $remove_rc -eq 0 ]] || continue
                    fi
                    found_any=true
                    cleaned_count=$((cleaned_count + 1))
                    total_size_partial=true
                    continue
                fi

                local item_found=false
                local candidate_size_bytes=0
                local candidate_size_partial=false
                local candidate_item_count=0
                while IFS= read -r -d '' item; do
                    [[ -e "$item" ]] || continue
                    if should_protect_path "$item" 2> /dev/null || is_path_whitelisted "$item" 2> /dev/null; then
                        continue
                    fi
                    local item_size_known=false
                    local item_size_kb=0
                    local item_size_bytes=""
                    if [[ ! -L "$item" && (-f "$item" || -d "$item") ]]; then
                        if item_size_bytes=$(app_support_item_size_bytes "$item" "$size_timeout_seconds"); then
                            if [[ "$item_size_bytes" =~ ^[0-9]+$ ]]; then
                                item_size_kb=$(((item_size_bytes + 1023) / 1024))
                                item_size_known=true
                            else
                                candidate_size_partial=true
                            fi
                        else
                            candidate_size_partial=true
                        fi
                    fi
                    if [[ "$DRY_RUN" == "true" ]] && declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                        if [[ "$app_sink_guard" == _mole_claude_desktop_final_guard ]]; then
                            _mole_claude_desktop_can_clean || continue
                        fi
                        mole_record_user_sink_dry_run_target "$item" "$item_size_kb" 1 "$item_size_known" || continue
                    fi
                    if [[ "$DRY_RUN" != "true" ]]; then
                        local remove_rc=0
                        if [[ "$item_size_known" == "true" ]]; then
                            _MOLE_SAFE_REMOVE_FINAL_GUARD="$app_sink_guard" safe_remove "$item" true "$item_size_kb" > /dev/null 2>&1 || remove_rc=$?
                        else
                            _MOLE_SAFE_REMOVE_FINAL_GUARD="$app_sink_guard" safe_remove "$item" true > /dev/null 2>&1 || remove_rc=$?
                        fi
                        if mole_rc_signal "$remove_rc" || {
                            mole_rc_timeout "$remove_rc" &&
                                [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] &&
                                mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"
                        }; then
                            app_support_cancel_rc="$remove_rc"
                            if mole_rc_timeout "$remove_rc" && [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] &&
                                mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"; then
                                app_support_cancel_rc="$MOLE_CLEAN_CANCEL_STATUS"
                            fi
                            break
                        fi
                        [[ $remove_rc -eq 0 ]] || continue
                    fi
                    if [[ "$item_size_known" == "true" ]]; then
                        candidate_size_bytes=$((candidate_size_bytes + item_size_bytes))
                    fi
                    item_found=true
                    candidate_item_count=$((candidate_item_count + 1))
                    if ((candidate_item_count % 250 == 0)); then
                        local current_time
                        current_time=$(get_epoch_seconds)
                        if [[ "$current_time" =~ ^[0-9]+$ ]] && ((current_time - last_progress_update >= 1)); then
                            local app_label="$app_name"
                            if [[ ${#app_label} -gt 24 ]]; then
                                app_label="${app_label:0:21}..."
                            fi
                            stop_section_spinner
                            start_section_spinner "Scanning Application Support... $app_count/$total_apps [$app_label, $candidate_item_count items]"
                            last_progress_update=$current_time
                        fi
                    fi
                done < <(command find "$candidate" -mindepth 1 -maxdepth 1 -print0 2> /dev/null || true)
                if [[ $app_support_cancel_rc -ne 0 ]]; then
                    break
                fi
                if [[ "$item_found" == "true" ]]; then
                    total_size_bytes=$((total_size_bytes + candidate_size_bytes))
                    [[ "$candidate_size_partial" == "true" ]] && total_size_partial=true
                    cleaned_count=$((cleaned_count + 1))
                    found_any=true
                fi
            fi
        done
        if [[ $app_support_cancel_rc -ne 0 ]]; then
            break
        fi
    done
    # Group Containers logs (explicit allowlist).
    local known_group_containers=(
        "group.com.apple.contentdelivery"
    )
    for container in "${known_group_containers[@]}"; do
        [[ $app_support_cancel_rc -eq 0 ]] || break
        local container_path="$HOME/Library/Group Containers/$container"
        local -a gc_candidates=("$container_path/Logs" "$container_path/Library/Logs")
        for candidate in "${gc_candidates[@]}"; do
            if _mole_dir_has_entries "$candidate"; then
                # Quick count check - skip if too many items
                local quick_count
                quick_count=$(app_support_entry_count_capped "$candidate" 1 101)
                if [[ "$quick_count" -gt 100 ]]; then
                    local container_label="$container"
                    if [[ ${#container_label} -gt 24 ]]; then
                        container_label="${container_label:0:21}..."
                    fi
                    stop_section_spinner
                    start_section_spinner "Scanning Application Support... group [$container_label, bulk clean]"
                    if [[ "$DRY_RUN" == "true" ]]; then
                        if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                            mole_record_user_sink_dry_run_target "$candidate" 0 1 false || continue
                        fi
                    else
                        local remove_rc=0
                        safe_remove "$candidate" true > /dev/null 2>&1 || remove_rc=$?
                        if mole_rc_signal "$remove_rc" || {
                            mole_rc_timeout "$remove_rc" &&
                                [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] &&
                                mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"
                        }; then
                            app_support_cancel_rc="$remove_rc"
                            if mole_rc_timeout "$remove_rc" && [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] &&
                                mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"; then
                                app_support_cancel_rc="$MOLE_CLEAN_CANCEL_STATUS"
                            fi
                            break
                        fi
                        [[ $remove_rc -eq 0 ]] || continue
                    fi
                    found_any=true
                    cleaned_count=$((cleaned_count + 1))
                    total_size_partial=true
                    continue
                fi

                local item_found=false
                local candidate_size_bytes=0
                local candidate_size_partial=false
                local candidate_item_count=0
                while IFS= read -r -d '' item; do
                    [[ -e "$item" ]] || continue
                    local item_size_known=false
                    local item_size_kb=0
                    local item_size_bytes=""
                    if [[ ! -L "$item" && (-f "$item" || -d "$item") ]]; then
                        if item_size_bytes=$(app_support_item_size_bytes "$item" "$size_timeout_seconds"); then
                            if [[ "$item_size_bytes" =~ ^[0-9]+$ ]]; then
                                item_size_kb=$(((item_size_bytes + 1023) / 1024))
                                item_size_known=true
                            else
                                candidate_size_partial=true
                            fi
                        else
                            candidate_size_partial=true
                        fi
                    fi
                    if [[ "$DRY_RUN" == "true" ]] && declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                        mole_record_user_sink_dry_run_target "$item" "$item_size_kb" 1 "$item_size_known" || continue
                    fi
                    if [[ "$DRY_RUN" != "true" ]]; then
                        local remove_rc=0
                        if [[ "$item_size_known" == "true" ]]; then
                            safe_remove "$item" true "$item_size_kb" > /dev/null 2>&1 || remove_rc=$?
                        else
                            safe_remove "$item" true > /dev/null 2>&1 || remove_rc=$?
                        fi
                        if mole_rc_signal "$remove_rc" || {
                            mole_rc_timeout "$remove_rc" &&
                                [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] &&
                                mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"
                        }; then
                            app_support_cancel_rc="$remove_rc"
                            if mole_rc_timeout "$remove_rc" && [[ "${MOLE_CURRENT_COMMAND:-}" == "clean" ]] &&
                                mole_rc_timeout_or_signal "${MOLE_CLEAN_CANCEL_STATUS:-0}"; then
                                app_support_cancel_rc="$MOLE_CLEAN_CANCEL_STATUS"
                            fi
                            break
                        fi
                        [[ $remove_rc -eq 0 ]] || continue
                    fi
                    if [[ "$item_size_known" == "true" ]]; then
                        candidate_size_bytes=$((candidate_size_bytes + item_size_bytes))
                    fi
                    item_found=true
                    candidate_item_count=$((candidate_item_count + 1))
                    if ((candidate_item_count % 250 == 0)); then
                        local current_time
                        current_time=$(get_epoch_seconds)
                        if [[ "$current_time" =~ ^[0-9]+$ ]] && ((current_time - last_progress_update >= 1)); then
                            local container_label="$container"
                            if [[ ${#container_label} -gt 24 ]]; then
                                container_label="${container_label:0:21}..."
                            fi
                            stop_section_spinner
                            start_section_spinner "Scanning Application Support... group [$container_label, $candidate_item_count items]"
                            last_progress_update=$current_time
                        fi
                    fi
                done < <(command find "$candidate" -mindepth 1 -maxdepth 1 -print0 2> /dev/null || true)
                if [[ $app_support_cancel_rc -ne 0 ]]; then
                    break
                fi
                if [[ "$item_found" == "true" ]]; then
                    total_size_bytes=$((total_size_bytes + candidate_size_bytes))
                    [[ "$candidate_size_partial" == "true" ]] && total_size_partial=true
                    cleaned_count=$((cleaned_count + 1))
                    found_any=true
                fi
            fi
        done
    done
    # Restore pipefail if it was previously set
    if [[ "$pipefail_was_set" == "true" ]]; then
        set -o pipefail
    fi
    # eval: restore shopt state captured by $(shopt -p)
    eval "$_ng_state"
    stop_section_spinner
    if [[ $app_support_cancel_rc -ne 0 ]]; then
        _mole_record_clean_cancellation "$app_support_cancel_rc"
        return "$app_support_cancel_rc"
    fi
    if [[ "$found_any" == "true" ]]; then
        local size_human
        size_human=$(bytes_to_human "$total_size_bytes")
        local total_size_kb=$(((total_size_bytes + 1023) / 1024))
        if [[ "$DRY_RUN" == "true" ]]; then
            if [[ "$total_size_partial" == "true" ]]; then
                echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Application Support logs/caches${NC} · ${YELLOW}at least $(colorize_human_size "$size_human") ${YELLOW}dry${NC}"
            else
                echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Application Support logs/caches${NC} · $(colorize_human_size "$size_human") ${YELLOW}dry${NC}"
            fi
        else
            local line_color
            line_color=$(cleanup_result_color_kb "$total_size_kb")
            if [[ "$total_size_partial" == "true" ]]; then
                echo -e "  ${line_color}${ICON_SUCCESS}${NC} Application Support logs/caches${NC} · ${line_color}at least $(colorize_human_size "${size_human}")"
            else
                echo -e "  ${line_color}${ICON_SUCCESS}${NC} Application Support logs/caches${NC} · $(colorize_human_size "${size_human}")"
            fi
        fi
        mole_add_cleaned_row "$cleaned_count" "$total_size_kb"
        note_activity
    fi
}
# Bind each firmware file to its physical location and require a complete,
# idle handle probe. Used before sizing, after preview sizing, and at the sink.
_cached_device_firmware_delete_guard() {
    local path="$1" ancestor="$1" probe_rc=0
    [[ -f "$path" && ! -L "$path" ]] || return 1
    while [[ "$ancestor" != "$HOME" ]]; do
        [[ "$ancestor" == "$HOME/"* && ! -L "$ancestor" ]] || return 1
        ancestor="${ancestor%/*}"
    done
    _mole_path_matches_identity "$path" "$_MOLE_FIRMWARE_PARENT" \
        "$_MOLE_FIRMWARE_PARENT_ID" "$_MOLE_FIRMWARE_TARGET_ID" || return 1
    _mole_paths_have_open_handle "$path" || probe_rc=$?
    if mole_rc_signal "$probe_rc"; then
        return "$probe_rc"
    fi
    # A read-only timeout is unknown, not cancellation of later cleanup.
    [[ $probe_rc -eq 1 ]] || return 1
    _mole_path_matches_identity "$path" "$_MOLE_FIRMWARE_PARENT" \
        "$_MOLE_FIRMWARE_PARENT_ID" "$_MOLE_FIRMWARE_TARGET_ID"
}

# Remove cached device firmware (.ipsw) from iTunes, Finder, and Apple Configurator 2.
# Cached restore installers can be downloaded again. Keep open or unverified
# files, and never scan device backups or partial downloads.
clean_cached_device_firmware() {
    local -a shallow_dirs=(
        "$HOME/Library/iTunes/iPhone Software Updates"
        "$HOME/Library/iTunes/iPad Software Updates"
        "$HOME/Library/iTunes/iPod Software Updates"
        "$HOME/Library/iTunes/Apple TV Software Updates"
    )

    # Apple Configurator 2 nests firmware under per-team-id group containers.
    local -a configurator_dirs=()
    local gc
    for gc in "$HOME/Library/Group Containers"/*.group.com.apple.configurator; do
        [[ -d "$gc" ]] || continue
        configurator_dirs+=("$gc")
    done

    local cleaned_count=0
    local total_size_kb=0
    local cleaned_any=false

    _process_ipsw_file() {
        local ipsw="$1"
        [[ -f "$ipsw" && ! -L "$ipsw" ]] || return 0
        if is_path_whitelisted "$ipsw" || should_protect_path "$ipsw"; then
            return 0
        fi
        _mole_snapshot_path_identity "$ipsw" || return 0
        local _MOLE_FIRMWARE_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
        local _MOLE_FIRMWARE_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
        local _MOLE_FIRMWARE_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
        local guard_rc=0
        _cached_device_firmware_delete_guard "$ipsw" || guard_rc=$?
        if mole_rc_signal "$guard_rc"; then
            _mole_record_clean_cancellation "$guard_rc"
            return "$guard_rc"
        fi
        [[ $guard_rc -eq 0 ]] || return 0
        local size_kb=""
        local size_rc=0
        size_kb=$(get_path_size_kb "$ipsw" "" readable 2> /dev/null) || size_rc=$?
        mole_item_size_continues "$size_rc" || return $?
        local size_known=true
        [[ $size_rc -eq 0 && "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0
        mole_rc_timeout "$size_rc" && size_known=false
        if [[ "$DRY_RUN" == "true" ]]; then
            guard_rc=0
            _cached_device_firmware_delete_guard "$ipsw" || guard_rc=$?
            if mole_rc_signal "$guard_rc"; then
                _mole_record_clean_cancellation "$guard_rc"
                return "$guard_rc"
            fi
            [[ $guard_rc -eq 0 ]] || return 0
            if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                local record_rc=0
                mole_record_user_sink_dry_run_target "$ipsw" "$size_kb" 1 "$size_known" || record_rc=$?
                if mole_rc_timeout_or_signal "$record_rc"; then
                    _mole_record_clean_cancellation "$record_rc"
                    return "$record_rc"
                fi
                [[ $record_rc -eq 0 ]] || return 0
            fi
            total_size_kb=$((total_size_kb + size_kb))
            cleaned_count=$((cleaned_count + 1))
            cleaned_any=true
            return 0
        fi

        local _MOLE_SAFE_REMOVE_FINAL_GUARD=_cached_device_firmware_delete_guard
        local remove_rc=0
        safe_remove "$ipsw" true "$size_kb" "" \
            "$_MOLE_FIRMWARE_PARENT" "$_MOLE_FIRMWARE_PARENT_ID" \
            "$_MOLE_FIRMWARE_TARGET_ID" > /dev/null 2>&1 || remove_rc=$?
        if mole_rc_timeout_or_signal "$remove_rc"; then
            _mole_record_clean_cancellation "$remove_rc"
            return "$remove_rc"
        fi
        if [[ $remove_rc -eq 0 ]]; then
            total_size_kb=$((total_size_kb + size_kb))
            cleaned_count=$((cleaned_count + 1))
            cleaned_any=true
        fi
    }

    local dir ipsw
    for dir in "${shallow_dirs[@]}"; do
        [[ -d "$dir" ]] || continue
        while IFS= read -r -d '' ipsw; do
            _process_ipsw_file "$ipsw" || return $?
        done < <(command find "$dir" -maxdepth 1 -type f -name "*.ipsw" -print0 2> /dev/null)
    done

    if [[ ${#configurator_dirs[@]} -gt 0 ]]; then
        for dir in "${configurator_dirs[@]}"; do
            [[ -d "$dir" ]] || continue
            while IFS= read -r -d '' ipsw; do
                _process_ipsw_file "$ipsw" || return $?
            done < <(command find "$dir" -type f -name "*.ipsw" -print0 2> /dev/null)
        done
    fi

    unset -f _process_ipsw_file

    if [[ "$cleaned_any" == "true" ]]; then
        local size_human
        size_human=$(bytes_to_human "$((total_size_kb * 1024))")
        if [[ "$DRY_RUN" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Cached device firmware${NC} · ${YELLOW}${cleaned_count} files, $(colorize_human_size "$size_human") ${YELLOW}dry${NC}"
        else
            local line_color
            line_color=$(cleanup_result_color_kb "$total_size_kb")
            echo -e "  ${line_color}${ICON_SUCCESS}${NC} Cached device firmware${NC} · ${line_color}${cleaned_count} files, $(colorize_human_size "${size_human}")"
        fi
        mole_add_cleaned_row "$cleaned_count" "$total_size_kb"
        note_activity
    fi
}

# List JetBrains per-version data dirs that are not the newest version of
# their IDE (e.g. GoLand2025.1 when GoLand2025.2 exists). Prints one dir name
# per line; never prints the newest version, unversioned dirs, or Toolbox.
# Data source for the review-only large-dir report (#1179).
jetbrains_stale_version_dirs() {
    local jetbrains_support="$1"
    [[ -d "$jetbrains_support" ]] || return 0
    command find "$jetbrains_support" -mindepth 1 -maxdepth 1 -type d 2> /dev/null |
        awk -F'/' '
            {
                name = $NF
                if (match(name, /[0-9][0-9][0-9][0-9]\.[0-9]+$/) && RSTART > 1) {
                    base = substr(name, 1, RSTART - 1)
                    split(substr(name, RSTART), v, ".")
                    key = v[1] * 100 + v[2]
                    n[base]++
                    names[base, n[base]] = name
                    keys[base, n[base]] = key
                    if (key > maxk[base]) maxk[base] = key
                }
            }
            END {
                for (b in n)
                    for (i = 1; i <= n[b]; i++)
                        if (keys[b, i] < maxk[b]) print names[b, i]
            }
        '
}

# Where the system-wide JetBrains IDEs live; tests point it at a fixture.
_JETBRAINS_SYSTEM_APP_ROOT="/Applications"

# Print the data directory name (GoLand2025.2) of each JetBrains IDE installed
# where IDEs and Toolbox put them: /Applications and ~/Applications, one
# folder deep, and Toolbox 1.x's apps/<product>/ch-*/<build>/. Every current
# IDE writes it to Contents/Resources/product-info.json as dataDirectoryName,
# the folder it uses under ~/Library/Caches/JetBrains. An IDE without that
# file (Contents/bin/idea.properties marks one) names it in Info.plist as
# JVMOptions.Properties["idea.paths.selector"], as IDEs before 2020 did.
# Fails when one cannot be read, so an unreadable IDE is never taken for an
# absent one; a name that is not <Product><YYYY.N> names no versioned folder
# and is skipped.
jetbrains_installed_selectors() {
    local toolbox_apps="$HOME/Library/Application Support/JetBrains/Toolbox/apps"
    local app info selector rc
    for app in "$_JETBRAINS_SYSTEM_APP_ROOT"/*.app "$_JETBRAINS_SYSTEM_APP_ROOT"/*/*.app \
        "$HOME/Applications"/*.app "$HOME/Applications"/*/*.app \
        "$toolbox_apps"/*/ch-*/*/*.app; do
        info="$app/Contents/Resources/product-info.json"
        rc=0
        if [[ -f "$info" ]]; then
            selector=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
                /usr/bin/plutil -extract dataDirectoryName raw -o - "$info" 2> /dev/null) || rc=$?
        elif [[ -f "$app/Contents/bin/idea.properties" ]]; then
            selector=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" /usr/libexec/PlistBuddy \
                -c 'Print :JVMOptions:Properties:idea.paths.selector' "$app/Contents/Info.plist" 2> /dev/null) || rc=$?
        else
            continue
        fi
        mole_rc_signal "$rc" && return "$rc"
        [[ $rc -eq 0 ]] || return 1
        [[ "$selector" =~ ^[A-Za-z][A-Za-z0-9]*[0-9]{4}\.[0-9]+$ ]] || continue
        printf '%s\n' "$selector"
    done
    return 0
}

# List the versioned folders in a JetBrains cache root (GoLand2020.3) that no
# installed IDE names: the caches of a removed IDE, or of the version before
# an upgrade. Fails when the installed IDEs cannot all be read.
jetbrains_unused_cache_dirs() {
    local caches="$1" installed="" rc=0 dir name
    [[ -d "$caches" && ! -L "$caches" ]] || return 0
    installed=$(jetbrains_installed_selectors) || rc=$?
    [[ $rc -eq 0 ]] || return "$rc"
    for dir in "$caches"/*; do
        [[ -d "$dir" && ! -L "$dir" ]] || continue
        name="${dir##*/}"
        [[ "$name" =~ ^[A-Za-z][A-Za-z0-9]*[0-9]{4}\.[0-9]+$ ]] || continue
        # APFS ignores case, so a folder an IDE names in other case is its own.
        grep -Fxiq -- "$name" <<< "$installed" && continue
        printf '%s\n' "$name"
    done
    return 0
}

# The JetBrains products that kept per-version folders straight in ~/Library
# before 2020.1, as their folder names spell them.
_JETBRAINS_LEGACY_PRODUCTS="IntelliJIdea|IdeaIC|IdeaIE|PyCharm|PyCharmCE|PyCharmEdu|WebStorm|PhpStorm|GoLand|CLion|RubyMine|DataGrip|AppCode|Rider"

# List the folders in $1 (~/Library/Application Support) where a JetBrains IDE
# from 2019 or earlier kept its plugins (GoLand2019.3) and that no installed
# IDE names. 2020.1 moved everything under JetBrains/, so no current IDE reads
# them. Only a review row reads this list: an IDE outside the folders
# jetbrains_installed_selectors searches, such as one on an external disk or in
# a custom Toolbox location, still uses its folder, and plugin builds for those
# versions may no longer download. Fails when the installed IDEs cannot all be
# read.
jetbrains_legacy_plugin_dirs() {
    local support="$1" installed="" rc=0 dir name
    [[ -d "$support" && ! -L "$support" ]] || return 0
    local -a candidates=()
    for dir in "$support"/*20[01][0-9].[0-9]*; do
        [[ -d "$dir" && ! -L "$dir" ]] || continue
        name="${dir##*/}"
        [[ "$name" =~ ^($_JETBRAINS_LEGACY_PRODUCTS)20[01][0-9]\.[0-9]+$ ]] || continue
        candidates+=("$name")
    done
    [[ ${#candidates[@]} -gt 0 ]] || return 0
    installed=$(jetbrains_installed_selectors) || rc=$?
    [[ $rc -eq 0 ]] || return "$rc"
    for name in "${candidates[@]}"; do
        # APFS ignores case, so a folder an IDE names in other case is its own.
        grep -Fxiq -- "$name" <<< "$installed" && continue
        printf '%s\n' "$name"
    done
    return 0
}

# A basic ("...", with only \" and \\ escapes) or literal ('...') TOML key, as
# Codex writes `[projects."<path>"]`; anything else prints nothing.
_mole_toml_quoted_key() {
    local key="$1" quote inner result="" ch escaping=false i
    [[ ${#key} -ge 2 ]] || return 1
    quote="${key:0:1}"
    [[ ("$quote" == '"' || "$quote" == "'") && "${key: -1}" == "$quote" ]] || return 1
    inner="${key:1:${#key}-2}"
    if [[ "$quote" == "'" ]]; then
        [[ "$inner" != *"'"* ]] || return 1
        printf '%s\n' "$inner"
        return 0
    fi
    for ((i = 0; i < ${#inner}; i++)); do
        ch="${inner:i:1}"
        if [[ "$escaping" == "true" ]]; then
            [[ "$ch" == '"' || "$ch" == "\\" ]] || return 1
            result+="$ch"
            escaping=false
        elif [[ "$ch" == "\\" ]]; then
            escaping=true
        elif [[ "$ch" == '"' ]]; then
            return 1
        else
            result+="$ch"
        fi
    done
    [[ "$escaping" == "false" ]] || return 1
    printf '%s\n' "$result"
}

# The project folders Claude Code (`projects` in ~/.claude.json) and Codex (the
# `[projects."<path>"]` tables of ~/.codex/config.toml and every thread's cwd
# in its newest state_N.sqlite) record for themselves, one per line. Read only
# to find repositories whose own worktree containers sit outside the project
# roots (Mole Mac 3354e06a7, maintainer 2026-11-25). plutil and sqlite3 ship
# with macOS, so no developer-tools prompt; an unreadable source adds nothing.
mole_agent_recorded_project_folders() {
    local state="$HOME/.claude.json" config="$HOME/.codex/config.toml" size line key
    if [[ -f "$state" && ! -L "$state" ]]; then
        size=$(/usr/bin/stat -f %z "$state" 2> /dev/null || echo 0)
        if [[ "$size" =~ ^[0-9]+$ && "$size" -le 32000000 ]]; then
            run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" /usr/bin/plutil -extract projects raw -o - "$state" 2> /dev/null || true
        fi
    fi
    if [[ -f "$config" && ! -L "$config" ]]; then
        size=$(/usr/bin/stat -f %z "$config" 2> /dev/null || echo 0)
        if [[ "$size" =~ ^[0-9]+$ && "$size" -le 1000000 ]]; then
            while IFS= read -r line || [[ -n "$line" ]]; do
                line="${line#"${line%%[![:space:]]*}"}"
                line="${line%"${line##*[![:space:]]}"}"
                [[ "$line" == "[projects."*"]" && "$line" != *"]]" ]] || continue
                key="${line#\[projects.}"
                _mole_toml_quoted_key "${key%\]}" || true
            done < "$config"
        fi
    fi
    local db="" candidate number best=-1
    for candidate in "$HOME"/.codex/state_*.sqlite; do
        [[ -f "$candidate" && ! -L "$candidate" ]] || continue
        number="${candidate##*/state_}"
        number="${number%.sqlite}"
        [[ "$number" =~ ^[0-9]+$ ]] || continue
        if ((10#$number > best)); then
            best=$((10#$number))
            db="$candidate"
        fi
    done
    if [[ -n "$db" && -x /usr/bin/sqlite3 ]]; then
        run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" /usr/bin/sqlite3 -readonly "$db" "SELECT DISTINCT cwd FROM threads" 2> /dev/null || true
    fi
}

# The main checkouts holding the recorded folders, one per line, each spelled as
# on disk. Only folders under home count, never ~/Library, a first-level dot
# folder, Desktop, Documents or Downloads (looking there raises a privacy prompt
# without Full Disk Access, and the first two may sync to iCloud), anything below
# a mount point inside home (a lost network share blocks the first lstat), or a
# path with a link in it, so a link into Documents is never followed. A folder
# inside an agent worktree counts as its repository's; one whose nearest .git is
# a file (a worktree or submodule) has no main checkout here.
mole_agent_recorded_repositories() {
    local base="$HOME/" line raw path below cur repository considered=0 steps physical_home
    local -a mounts=() seen=()
    # pwd -P below spells a checkout through any link in HOME itself.
    physical_home=$(cd "$HOME" 2> /dev/null && /bin/pwd -P) || physical_home="${base%/}"
    while IFS= read -r line; do
        line="${line#* on }"
        line="${line% (*}"
        [[ "$line" == "$base"* ]] && mounts+=("$line")
    done < <(/sbin/mount 2> /dev/null)

    _mole_agent_record_allowed() {
        local candidate="$1" first mount prefix rest part
        [[ "$candidate" == "$base"* ]] || return 1
        rest="${candidate#"$base"}"
        first="${rest%%/*}"
        [[ -n "$first" && "$first" != .* ]] || return 1
        mole_ascii_lowercase first "$first"
        case "$first" in
            library | desktop | documents | downloads) return 1 ;;
        esac
        for mount in "${mounts[@]+"${mounts[@]}"}"; do
            [[ "$candidate" == "$mount" || "$candidate" == "$mount/"* ]] && return 1
        done
        prefix="${base%/}"
        while [[ -n "$rest" ]]; do
            part="${rest%%/*}"
            [[ "$rest" == */* ]] && rest="${rest#*/}" || rest=""
            prefix="$prefix/$part"
            [[ ! -L "$prefix" ]] || return 1
        done
        return 0
    }

    while IFS= read -r raw; do
        [[ $considered -lt 4000 ]] || break
        [[ "$raw" == "$base"* && "/$raw/" != *"/./"* && "/$raw/" != *"/../"* ]] || continue
        path="$raw"
        [[ "$raw" != *"//"* ]] || path=$(printf '%s' "$raw" | tr -s '/')
        path="${path%/}"
        # Cut at a worktree container below HOME only: HOME's own path may
        # hold one, as a checkout's test HOME does.
        below="${path#"$base"}"
        below="${below%%/.claude/worktrees/*}"
        below="${below%%/.codex/worktrees/*}"
        path="$base$below"
        _mole_agent_record_allowed "$path" || continue
        considered=$((considered + 1))
        cur="$path"
        repository=""
        for ((steps = 0; steps < 16; steps++)); do
            [[ "$cur" == "$base"* ]] || break
            if [[ -L "$cur/.git" ]]; then
                break
            elif [[ -d "$cur/.git" ]]; then
                repository="$cur"
                break
            elif [[ -e "$cur/.git" ]]; then
                break
            fi
            cur="${cur%/*}"
        done
        [[ -n "$repository" ]] || continue
        repository=$(cd "$repository" 2> /dev/null && /bin/pwd -P) || continue
        [[ "$repository" == "$physical_home/"* ]] && repository="$base${repository#"$physical_home/"}"
        _mole_agent_record_allowed "$repository" || continue
        local known=false entry
        for entry in "${seen[@]+"${seen[@]}"}"; do
            [[ "$entry" == "$repository" ]] && known=true && break
        done
        [[ "$known" == "false" ]] || continue
        seen+=("$repository")
        printf '%s\n' "$repository"
    done < <(mole_agent_recorded_project_folders)
    unset -f _mole_agent_record_allowed
}

# List every agent worktree container once, NUL-separated: the fixed app
# containers first, then each `.claude/worktrees` under the project roots,
# then the `.claude/worktrees` and `.codex/worktrees` of every repository Claude
# Code and Codex record as a project. Containers are told apart by identity.
agent_worktree_containers() {
    local -a roots=(
        "$HOME/code" "$HOME/Code" "$HOME/dev" "$HOME/Projects"
        "$HOME/GitHub" "$HOME/Workspace" "$HOME/Repos"
        "$HOME/Development" "$HOME/Developer" "$HOME/www" "$HOME/src"
    )
    local container
    local -a printed_ids=()
    _mole_print_container_once() {
        local id seen_id
        id=$(/usr/bin/stat -f '%d:%i' "$1" 2> /dev/null) || return 0
        for seen_id in "${printed_ids[@]+"${printed_ids[@]}"}"; do
            [[ "$seen_id" == "$id" ]] && return 0
        done
        printed_ids+=("$id")
        printf '%s\0' "$1"
    }
    # The find below never reaches app-owned containers outside project roots.
    for container in "${MOLE_AGENT_WORKTREE_ROOTS[@]}"; do
        mole_purge_agent_root_redirected "$container" && continue
        if [[ -d "$container" && ! -L "$container" ]]; then
            _mole_print_container_once "$container"
        fi
    done

    # ~/code and ~/Code are one directory on case-insensitive APFS, and a root
    # may be a symlink to another. Scan each physical root once, or every
    # container is reported twice (same class as #590 and #1416). A root can
    # also sit inside another one, so containers are deduplicated as well.
    local -a scanned_roots=() listed_containers=()
    local root physical_root scanned already_scanned
    for root in "${roots[@]}"; do
        [[ -d "$root" ]] || continue
        physical_root=$(mole_purge_resolve_path_case "$root")
        already_scanned=false
        for scanned in "${scanned_roots[@]+"${scanned_roots[@]}"}"; do
            if [[ "$scanned" == "$physical_root" ]]; then
                already_scanned=true
                break
            fi
        done
        [[ "$already_scanned" == "false" ]] || continue
        scanned_roots+=("$physical_root")
        while IFS= read -r -d '' container; do
            already_scanned=false
            for scanned in "${listed_containers[@]+"${listed_containers[@]}"}"; do
                if [[ "$scanned" == "$container" ]]; then
                    already_scanned=true
                    break
                fi
            done
            [[ "$already_scanned" == "false" ]] || continue
            listed_containers+=("$container")
            _mole_print_container_once "$container"
        done < <(run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" command find "$physical_root" -maxdepth 6 \
            -type d \( -name node_modules -o -name .git -o -name target -o -name .build -o -name Pods -o -name .venv -o -name venv -o -name DerivedData -o -name __pycache__ \) -prune -o \
            -type d -path "*/.claude/worktrees" -prune -print0 2> /dev/null)
    done

    # Repositories outside every root: a user's two clean worktrees held 2.5 GB
    # in one (Mole Mac diagnose 20261122-195231). Only real folders count, so a
    # .claude linked into Documents or iCloud Drive is not listed through it.
    local repository name
    while IFS= read -r repository; do
        for name in .claude .codex; do
            container="$repository/$name/worktrees"
            [[ -d "$repository/$name" && ! -L "$repository/$name" && -d "$container" && ! -L "$container" ]] || continue
            _mole_print_container_once "$container"
        done
    done < <(mole_agent_recorded_repositories)
    unset -f _mole_print_container_once
}

# AI coding agents create full checkouts under projects and in app data.
# Report only, same 1GB bar as other large candidates; removal stays a manual
# `git worktree remove` decision because a worktree may hold agent work.
# $1 may name a container listing that Large files started ahead of time.
report_agent_worktree_candidates() {
    local listing_file="${1:-}"
    local threshold_kb=$((1024 * 1024)) # 1GB

    _report_agent_worktree_container() {
        local container="$1"
        local size_kb size_rc=0
        size_kb=$(get_path_size_kb "$container" 2> /dev/null) || size_rc=$?
        # Review rows never cancel the rest of clean on a size timeout (#1576):
        # a container holding many full checkouts can outlast the size budget.
        # Signals still stop the run so Ctrl-C stays sticky.
        if [[ $size_rc -ge 128 ]]; then
            _mole_record_clean_cancellation "$size_rc"
            return "$size_rc"
        fi
        [[ $size_rc -eq 0 ]] || return 0
        [[ "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0
        [[ "$size_kb" -ge "$threshold_kb" ]] || return 0
        # The caller's "Scanning large files..." spinner is still running;
        # printing over it glues the row onto the spinner frame.
        stop_section_spinner
        # Name whose they are: the project for <project>/.claude/worktrees, else the owning app.
        local owner="${container%/*}"
        owner="${owner%/*}"
        owner="${owner##*/}"
        case "$container" in
            */.codex/worktrees) owner="Codex" ;;
            */.t3/worktrees) owner="T3 Code" ;;
            */.cursor/worktrees) owner="Cursor" ;;
            */.paradev/worktrees) owner="Paradev" ;;
            */.superset/worktrees) owner="Superset" ;;
            */.local/share/opencode/worktree) owner="OpenCode" ;;
        esac
        mole_review_row "AI agent worktrees" "$container" "$(bytes_to_human "$((size_kb * 1024))")" "$owner" path
        _MOLE_WORKTREE_ROW_SHOWN=true
        note_activity
        start_section_spinner "Scanning large files..."
    }

    local container rc=0
    while IFS= read -r -d '' container; do
        _report_agent_worktree_container "$container" || rc=$?
        [[ $rc -eq 0 ]] || break
    done < <(if [[ -n "$listing_file" && -f "$listing_file" ]]; then cat "$listing_file"; else agent_worktree_containers; fi)

    unset -f _report_agent_worktree_container
    return "$rc"
}

# One `docker system df` row for the Large files Docker line, as
# "Images 931.5MB, 859.1MB reclaimable". Types and reclaimable figures below
# 1MB are left out. Docker's Reclaimable is swapped for
# the active/total count when it contradicts the row's own counts: something
# reclaimable while every item is in use, or all images reclaimable while a
# container still uses one. Engine 29.0 through 29.3 reports in-use images as
# reclaimable (moby/moby#51775), and older clients count shared layers of
# in-use images the same way. Rows whose counts do not parse keep Docker's
# figure.
docker_df_review_segment() {
    local type="$1"
    local size="$2"
    local reclaimable="$3"
    local total="$4"
    local active="$5"
    case "$size" in
        *MB | *GB | *TB | *PB) ;;
        *) return 0 ;;
    esac
    local contradicts=false
    if [[ "$total" =~ ^[0-9]+$ && "$active" =~ ^[0-9]+$ ]]; then
        if [[ $total -gt 0 && $active -eq $total && "$reclaimable" != 0B* ]]; then
            contradicts=true
        elif [[ "$type" == "Images" && $active -gt 0 && "$reclaimable" == *"(100%)"* ]]; then
            contradicts=true
        fi
    fi
    local label="$type"
    case "$type" in
        "Build Cache") label="Build cache" ;;
        "Local Volumes") label="Volumes" ;;
    esac
    if [[ "$contradicts" == "true" ]]; then
        printf '%s %s, %s/%s in use\n' "$label" "$size" "$active" "$total"
        return 0
    fi
    local amount="${reclaimable%% (*}"
    amount="${amount%% *}"
    case "$amount" in
        *MB | *GB | *TB | *PB) printf '%s %s, %s reclaimable\n' "$label" "$size" "$amount" ;;
        *) printf '%s %s\n' "$label" "$size" ;;
    esac
}

# Large file candidates measure a few dozen folders with du, and two or three
# of them (device backups, simulators, DerivedData) take seconds each. Measure
# the fixed rows ahead of the report, a few at a time, so their times overlap
# instead of adding up; rows still print one by one in their usual order.
# The report takes a row's result from here when it was queued and measures
# inline otherwise, so a row missing from this list is only slower.
# Include old generations alongside the owner-resolved store. The Library
# default can exist without any installed binary resolving to it.
_mole_pnpm_review_paths() {
    local path identity
    local -a seen=()
    for path in "$HOME/Library/pnpm/store" "${_MOLE_PNPM_STORE_PATHS[@]+"${_MOLE_PNPM_STORE_PATHS[@]}"}"; do
        [[ "${path##*/}" =~ ^v[0-9]+$ ]] && path="${path%/*}"
        [[ "$path" != "/" && -d "$path" && ! -L "$path" ]] || continue
        identity=$(mole_path_identity "$path")
        if [[ ${#seen[@]} -gt 0 ]] && mole_identity_in_list "$identity" "${seen[@]}"; then
            continue
        fi
        seen+=("$identity")
        printf '%s\n' "$path"
    done
}

_large_prefetch_queue_rows() {
    # Multi-GB pnpm stores have the slowest du walk; start them at t=0 so
    # lighter rows overlap inside their wall-clock shadow.
    _mole_pnpm_review_paths
    local android_avd_root="$HOME/.android/avd"
    [[ "${ANDROID_AVD_HOME:-}" == /* ]] && android_avd_root="$ANDROID_AVD_HOME"
    local android_sdk_root="$HOME/Library/Android/sdk"
    if [[ "${ANDROID_HOME:-}" == /* ]]; then
        android_sdk_root="$ANDROID_HOME"
    elif [[ "${ANDROID_SDK_ROOT:-}" == /* ]]; then
        android_sdk_root="$ANDROID_SDK_ROOT"
    fi
    local hf_root="$HOME/.cache/huggingface"
    [[ "${HF_HOME:-}" == /* ]] && hf_root="$HF_HOME"
    local mise_installs="$HOME/.local/share/mise/installs"
    [[ "${MISE_DATA_DIR:-}" == /* ]] && mise_installs="$MISE_DATA_DIR/installs"
    local fvm_versions="$HOME/fvm/versions"
    [[ "${FVM_CACHE_PATH:-}" == /* ]] && fvm_versions="$FVM_CACHE_PATH/versions"
    local deno_module_cache=""
    deno_module_cache=$(mole_deno_cache_root 2> /dev/null) || deno_module_cache=""
    local path
    for path in \
        "$HOME/Library/Developer/Xcode/DerivedData" \
        "$HOME/Library/Developer/CoreSimulator/Devices" \
        "$HOME/Library/Application Support/MobileSync/Backup" \
        "$HOME/Library/Mail" \
        "$HOME/Library/Mail Downloads" \
        "$HOME/Conductor/workspaces" \
        "$HOME/Conductor/archived-contexts" \
        "$HOME/Library/Updates" \
        "$HOME/Library/Developer/Xcode/Archives" \
        "$HOME/Library/Containers/com.docker.docker/Data" \
        "$HOME/.lmstudio/models" \
        "$HOME"/Library/Group\ Containers/*dev.orbstack/data \
        "$HOME/OrbStack" \
        "$HOME/.lima" \
        "$HOME/.colima/_lima" \
        "$HOME/.m2/repository" \
        "$HOME/.ivy2/cache" \
        "$HOME/.nuget/packages" \
        "$deno_module_cache" \
        "$HOME/.conda/pkgs" \
        "$HOME/anaconda3/pkgs" \
        "$HOME/.gradle/caches" \
        "$android_avd_root" \
        "$android_sdk_root/system-images" \
        "$hf_root" \
        "$mise_installs"/* \
        "$fvm_versions"; do
        [[ -d "$path" && ! -L "$path" ]] || continue
        printf '%s\n' "$path"
    done
    local jetbrains_support="$HOME/Library/Application Support/JetBrains"
    if [[ -d "$jetbrains_support" && ! -L "$jetbrains_support" ]]; then
        local jb_stale
        while IFS= read -r jb_stale; do
            [[ -n "$jb_stale" && -d "$jetbrains_support/$jb_stale" && ! -L "$jetbrains_support/$jb_stale" ]] || continue
            printf '%s\n' "$jetbrains_support/$jb_stale"
        done < <(jetbrains_stale_version_dirs "$jetbrains_support")
    fi
}

# One du over a pnpm store waits on the disk for each of its hundreds of
# thousands of small files, so its content folders (v*/files/*) are split
# between four du processes, 64 folders at a time: a store version has 256.
# Everything above them is passed to du as well. A store with v*/links may
# hard-link to its own files, which only a single du counts once.
_large_prefetch_measure() {
    local timeout_seconds="$1" path="$2" folder split=false
    for folder in "$path"/v[0-9]*/{files,links}; do
        [[ -d "$folder" ]] || continue
        split=true
        [[ "$folder" != */links ]] || { split=false && break; }
    done
    if [[ "$split" == false ]]; then
        run_with_timeout "$timeout_seconds" du -skP "$path"
        return
    fi
    # GNU xargs reports a du that skipped an unreadable folder as 123, not 1.
    # shellcheck disable=SC2016  # Expanded by the child shell.
    run_with_timeout "$timeout_seconds" /bin/bash -c 'set -o pipefail
        cd "$1" && find . -maxdepth 3 \( ! -type d -o -path "./*/*/*" \) -print0 |
            /usr/bin/xargs -0 -n 64 -P 4 du -skP | awk "{ kb += \$1 } END { print kb + 0 }"' _ "$path"
}

# Measure the queued rows before the report runs, at most four at a time,
# all in this shell so the pool's bookkeeping never sits in a subshell. Each
# worker writes "status\noutput" to its row's result file. Once the shared
# deadline has passed no further row is started: the report measures those
# inline with their usual per-row budget, so the worst case stays as before.
_large_prefetch_run() {
    local total=${#_lp_paths[@]} next=0 slot
    local -a pids=() indexes=()
    _large_prefetch_kill() {
        local pid
        for pid in "${pids[@]+"${pids[@]}"}"; do
            # The timeout helper and du run under the worker; stop them too.
            pkill -TERM -P "$pid" 2> /dev/null || true
            kill "$pid" 2> /dev/null || true
        done
        for pid in "${pids[@]+"${pids[@]}"}"; do
            wait "$pid" 2> /dev/null || true
        done
        pids=()
        indexes=()
    }
    local previous_int_trap previous_term_trap
    previous_int_trap=$(trap -p INT || true)
    previous_term_trap=$(trap -p TERM || true)
    trap '_lp_interrupted=130; _large_prefetch_kill' INT
    trap '_lp_interrupted=143; _large_prefetch_kill' TERM

    while [[ $_lp_interrupted -lt 128 ]]; do
        while [[ $_lp_interrupted -lt 128 && ${#pids[@]} -lt $_lp_max && $next -lt $total ]]; do
            local timeout_seconds=""
            if ! timeout_seconds=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_HINT_SCAN_SEC" "$_lp_deadline"); then
                next=$total
                break
            fi
            # A row the pool cannot give its usual budget is better measured
            # inline later, where it gets that budget again.
            if [[ ${timeout_seconds%%.*} -lt 3 ]]; then
                next=$total
                break
            fi
            local path="${_lp_paths[next]}" result="$_lp_dir/$next"
            (
                rc=0
                _large_prefetch_measure "$timeout_seconds" "$path" > "$result.out" 2> /dev/null || rc=$?
                { printf '%s\n' "$rc" && head -n 1 "$result.out"; } > "$result.tmp" && mv "$result.tmp" "$result"
            ) < /dev/null > /dev/null 2>&1 &
            pids+=("$!")
            indexes+=("$next")
            next=$((next + 1))
        done
        [[ ${#pids[@]} -gt 0 ]] || break
        local finished="" wait_rc=0
        mole_wait_for_any_worker finished "${pids[@]}" || wait_rc=$?
        if [[ -z "$finished" ]]; then
            # The poll itself was interrupted.
            [[ $wait_rc -ge 128 ]] && _lp_interrupted=$wait_rc
            break
        fi
        # The trap already stopped and cleared every worker.
        [[ $_lp_interrupted -lt 128 ]] || break
        local -a kept_pids=() kept_indexes=()
        for slot in "${!pids[@]}"; do
            [[ "${pids[$slot]}" == "$finished" ]] && continue
            kept_pids+=("${pids[$slot]}")
            kept_indexes+=("${indexes[$slot]}")
        done
        pids=("${kept_pids[@]+"${kept_pids[@]}"}")
        indexes=("${kept_indexes[@]+"${kept_indexes[@]}"}")
    done
    _large_prefetch_kill
    unset -f _large_prefetch_kill
    trap - INT TERM
    # eval: restore caller traps captured by $(trap -p)
    [[ -n "$previous_int_trap" ]] && eval "$previous_int_trap"
    [[ -n "$previous_term_trap" ]] && eval "$previous_term_trap"
    [[ $_lp_interrupted -lt 128 ]] || return "$_lp_interrupted"
    return 0
}

# A queued row's measurement, read-only so it also works inside $(...).
# Returns 1 when the row has no result and must be measured inline.
_large_prefetch_result() {
    local path="$1"
    local output_name="$2"
    local status_name="$3"
    [[ -n "${_lp_dir:-}" ]] || return 1
    local i
    for ((i = 0; i < ${#_lp_paths[@]}; i++)); do
        [[ "${_lp_paths[i]}" == "$path" ]] || continue
        [[ -f "$_lp_dir/$i" ]] || return 1
        local measured_rc="" measured_output=""
        { IFS= read -r measured_rc && IFS= read -r measured_output; } < "$_lp_dir/$i" || true
        [[ "$measured_rc" =~ ^[0-9]+$ ]] || return 1
        printf -v "$output_name" '%s' "$measured_output"
        printf -v "$status_name" '%s' "$measured_rc"
        return 0
    done
    return 1
}

# The worktree container search walks every project root (seconds on a large
# ~/www) and only feeds the last rows, so it runs beside the size pool. Wait
# for it here, in the report's own shell, and keep its listing only when it
# finished cleanly.
_large_prefetch_worktree_wait() {
    _lp_worktree_listing=""
    [[ -n "${_lp_dir:-}" && -n "${_lp_worktree_pid:-}" ]] || return 0
    local wait_rc=0
    wait "$_lp_worktree_pid" 2> /dev/null || wait_rc=$?
    _lp_worktree_pid=""
    if [[ $wait_rc -eq 0 && -f "$_lp_dir/worktrees" ]]; then
        _lp_worktree_listing="$_lp_dir/worktrees"
    fi
}

_large_prefetch_worktree_stop() {
    [[ -n "${_lp_worktree_pid:-}" ]] || return 0
    pkill -TERM -P "$_lp_worktree_pid" 2> /dev/null || true
    kill "$_lp_worktree_pid" 2> /dev/null || true
    wait "$_lp_worktree_pid" 2> /dev/null || true
    _lp_worktree_pid=""
}

# Large file candidates (report only, no deletion).
check_large_file_candidates() {
    local -a _lp_paths=()
    local _lp_dir="" _lp_max=4 _lp_interrupted=0 _lp_worktree_pid="" _lp_worktree_listing=""
    local _lp_deadline=$((SECONDS + MOLE_TIMEOUT_HINT_SCAN_SEC))
    local _lp_path
    if _lp_dir=$(create_temp_dir); then
        while IFS= read -r _lp_path; do
            [[ -n "$_lp_path" ]] && _lp_paths+=("$_lp_path")
        done < <(_large_prefetch_queue_rows)
        (agent_worktree_containers > "$_lp_dir/worktrees.tmp" && mv "$_lp_dir/worktrees.tmp" "$_lp_dir/worktrees") < /dev/null > /dev/null 2>&1 &
        _lp_worktree_pid=$!
    else
        _lp_dir=""
    fi

    start_section_spinner "Scanning large files..."
    local body_rc=0
    if [[ -n "$_lp_dir" && ${#_lp_paths[@]} -gt 0 ]]; then
        _large_prefetch_run || body_rc=$?
    fi
    if [[ $body_rc -ge 128 ]]; then
        _mole_record_clean_cancellation "$body_rc"
        stop_section_spinner
    else
        # While the report runs, a signal must still stop the background
        # worktree search before the caller's own handler takes over.
        local previous_int_trap previous_term_trap
        previous_int_trap=$(trap -p INT || true)
        previous_term_trap=$(trap -p TERM || true)
        trap '_large_prefetch_worktree_stop; trap - INT; [[ -n "$previous_int_trap" ]] && eval "$previous_int_trap"; kill -INT $$' INT
        trap '_large_prefetch_worktree_stop; trap - TERM; [[ -n "$previous_term_trap" ]] && eval "$previous_term_trap"; kill -TERM $$' TERM
        _check_large_file_candidates_body || body_rc=$?
        trap - INT TERM
        # eval: restore caller traps captured by $(trap -p)
        [[ -n "$previous_int_trap" ]] && eval "$previous_int_trap"
        [[ -n "$previous_term_trap" ]] && eval "$previous_term_trap"
    fi

    _large_prefetch_worktree_stop
    [[ -n "$_lp_dir" ]] && rm -rf "$_lp_dir" # SAFE: exact mktemp-created Large files measurement scratch directory
    return "$body_rc"
}

_check_large_file_candidates_body() {
    local threshold_kb=$((1024 * 1024)) # 1GB
    local found_any=false
    local found_path=false
    local size_rc=0

    _large_candidate_size_kb() {
        local path="$1"
        local timeout_seconds="${2:-3}"
        local exact="${3:-}"
        [[ "$timeout_seconds" =~ ^[0-9]+$ ]] || timeout_seconds=3
        local du_output="" du_rc=0
        if ! _large_prefetch_result "$path" du_output du_rc; then
            du_output=$(run_with_timeout "$timeout_seconds" du -skP "$path" 2> /dev/null) || du_rc=$?
        fi
        # Review-only: a timed-out or failed du skips this row. Signals still
        # cancel the run so Ctrl-C stays sticky. BSD du exits 1 when some
        # entry is unreadable yet still prints the total of everything it
        # read, a usable lower bound; a timeout's output is never a total.
        # Rows passed "exact" (E5RT, #1631) never show a lower bound.
        if [[ $du_rc -ge 128 ]]; then
            return "$du_rc"
        fi
        [[ $du_rc -eq 0 || ($du_rc -eq 1 && "$exact" != "exact") ]] || return 1
        local size_kb="${du_output%%[^0-9]*}"
        [[ "$size_kb" =~ ^[0-9]+$ ]] || return 1
        printf '%s\n' "$size_kb"
    }

    # Date of the newest immediate child. Only for rows holding irreplaceable
    # data that goes stale, where size alone cannot decide: 100GB of last
    # month's phone backup is the only copy of that phone, and 100GB from a
    # device sold two years ago is dead weight. Rebuildable caches get no date
    # because their age never changes the answer.
    # One bounded command, materialized whole: a partial listing would report
    # an older date than the truth, which is worse than reporting none. On
    # timeout or any nonzero status the row falls back to no date.
    _large_dir_newest_date() {
        local path="$1"
        local mtimes="" newest=""
        mtimes=$(run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" \
            command find "$path" -mindepth 1 -maxdepth 1 -exec "$STAT_BSD" -f '%m' {} + 2> /dev/null) || return 1
        [[ -n "$mtimes" ]] || return 1
        newest=$(printf '%s\n' "$mtimes" | sort -n | tail -1)
        [[ "$newest" =~ ^[0-9]+$ ]] || return 1
        "$_DATE_CMD" -r "$newest" '+%Y-%m-%d' 2> /dev/null || return 1
    }

    # Children of a review row named by one bounded find, materialized whole:
    # a partial listing would undercount, so any failure yields no fact.
    _large_dir_children() {
        local path="$1" depth="$2" name="$3"
        run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" \
            command find "$path" -mindepth "$depth" -maxdepth "$depth" -name "$name" 2> /dev/null
    }

    # The short fact after a review row's size, worked out read-only so the
    # row says what is inside without asking the user to run a command.
    _large_dir_fact() {
        local kind="$1" path="$2"
        local listing="" count=0
        case "$kind" in
            date)
                local newest_date=""
                newest_date=$(_large_dir_newest_date "$path") || return 1
                printf 'updated %s' "$newest_date"
                ;;
            projects)
                listing=$(_large_dir_children "$path" 1 '*') || return 1
                [[ -n "$listing" ]] || return 1
                count=$(printf '%s\n' "$listing" | wc -l | tr -d ' ')
                mole_count_label "$count" project
                ;;
            simulators)
                listing=$(_large_dir_children "$path" 2 device.plist) || return 1
                [[ -n "$listing" ]] || return 1
                count=$(printf '%s\n' "$listing" | wc -l | tr -d ' ')
                mole_count_label "$count" simulator
                ;;
            archives)
                # Archives/<YYYY-MM-DD>/<name>.xcarchive, so the folder names
                # give the month range without reading any bundle.
                listing=$(_large_dir_children "$path" 2 '*.xcarchive') || return 1
                [[ -n "$listing" ]] || return 1
                count=$(printf '%s\n' "$listing" | wc -l | tr -d ' ')
                local first="" last="" day
                while IFS= read -r day; do
                    [[ "$day" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || continue
                    [[ -z "$first" || "$day" < "$first" ]] && first="$day"
                    [[ -z "$last" || "$day" > "$last" ]] && last="$day"
                done < <(printf '%s\n' "$listing" | sed -E 's#/[^/]*$##; s#.*/##')
                local fact
                fact=$(mole_count_label "$count" build)
                if [[ -n "$first" ]]; then
                    local -a months=(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
                    local from="${months[$((10#${first:5:2} - 1))]}"
                    local to="${months[$((10#${last:5:2} - 1))]}"
                    if [[ "${first:0:4}" != "${last:0:4}" ]]; then
                        fact+=", $from ${first:0:4} to $to ${last:0:4}"
                    elif [[ "${first:0:7}" != "${last:0:7}" ]]; then
                        fact+=", $from to $to"
                    else
                        fact+=", $to"
                    fi
                fi
                printf '%s' "$fact"
                ;;
            stores)
                # pnpm keeps one store per major layout (v3, v10, v11); a
                # second one is usually left from an older pnpm.
                listing=$(_large_dir_children "$path" 1 'v[0-9]*') || return 1
                local -a stores=()
                local store
                while IFS= read -r store; do
                    [[ -n "$store" ]] && stores+=("${store##*/}")
                done < <(printf '%s\n' "$listing" | sed 's#.*/##' | sort -t v -k 2 -n)
                [[ ${#stores[@]} -gt 1 ]] || return 1
                printf '%s stores' "$(mole_join_names "${stores[@]}")"
                ;;
            *) return 1 ;;
        esac
    }

    # One row per large item through mole_review_row: the label links to the
    # path, then the size, then an optional fact from _large_dir_fact.
    _report_large_review_row() {
        local label="$1"
        local size_human="$2"
        local path="$3"
        local fact="${4:-}"
        stop_section_spinner
        mole_review_row "$label" "$path" "$size_human" "$fact" path
        found_any=true
        found_path=true
        start_section_spinner "Scanning large files..."
    }

    # Pass a _large_dir_fact kind as $4 ("date" on rows where staleness
    # decides the action). Pass "exact" as $5 to drop the row instead of
    # showing a total that skipped unreadable entries.
    _report_large_review_dir() {
        local label="$1"
        local path="$2"
        local probe_timeout="${3:-}"
        local fact_kind="${4:-}"
        local exact="${5:-}"
        [[ -d "$path" ]] || return 0
        local size_kb="" size_rc=0
        size_kb=$(_large_candidate_size_kb "$path" "$probe_timeout" "$exact") || size_rc=$?
        if [[ $size_rc -ge 128 ]]; then
            return "$size_rc"
        fi
        [[ $size_rc -eq 0 ]] || return 0
        [[ "$size_kb" -ge "$threshold_kb" ]] || return 0
        local size_human
        size_human=$(bytes_to_human "$((size_kb * 1024))")
        local detail=""
        if [[ -n "$fact_kind" ]]; then
            detail=$(_large_dir_fact "$fact_kind" "$path") || detail=""
        fi
        _report_large_review_row "$label" "$size_human" "$path" "$detail"
    }

    # Review rows never cancel the rest of clean on a size timeout. Signals
    # still stop the function so Ctrl-C stays sticky.
    _report_large_or_stop() {
        _report_large_review_dir "$@" || {
            local review_rc=$?
            _mole_record_clean_cancellation "$review_rc"
            stop_section_spinner
            return "$review_rc"
        }
    }

    # One row for the JetBrains folders in $2 that $3 lists (folders no
    # installed IDE names), sized together and listed by name. A folder whose
    # size cannot be read is left out of both. Returns nonzero only for a signal.
    _report_large_unused_jetbrains_dirs() {
        local label="$1" caches="$2" lister="$3" listing="" list_rc=0
        listing=$("$lister" "$caches") || list_rc=$?
        mole_rc_signal "$list_rc" && return "$list_rc"
        [[ $list_rc -eq 0 && -n "$listing" ]] || return 0
        local name size_kb="" size_rc=0 total_kb=0
        local -a names=()
        while IFS= read -r name; do
            [[ -n "$name" ]] || continue
            size_rc=0
            size_kb=$(_large_candidate_size_kb "$caches/$name") || size_rc=$?
            [[ $size_rc -lt 128 ]] || return "$size_rc"
            [[ $size_rc -eq 0 ]] || continue
            total_kb=$((total_kb + size_kb))
            names+=("$name")
        done <<< "$listing"
        [[ ${#names[@]} -gt 0 && $total_kb -ge $threshold_kb ]] || return 0
        _report_large_review_row "$label" \
            "$(bytes_to_human "$((total_kb * 1024))")" "$caches" "$(mole_join_names "${names[@]}")"
    }

    # The du probes below (Mail, backups, package stores) take seconds in
    # total; keep loading feedback on screen between rows.
    start_section_spinner "Scanning large files..."

    _report_large_or_stop "Mail data" "$HOME/Library/Mail" || return $?
    _report_large_or_stop "Mail downloads" "$HOME/Library/Mail Downloads" || return $?

    # Rendered footage can outlive its source. Report occupied space only.
    # Prune unrelated Movies folders before descent. Transcoded Media has a
    # separate High Quality Media folder that holds optimized footage.
    local movies="$HOME/Movies"
    if [[ -n "$_lp_dir" && ! -L "$movies" && -d "$movies" ]]; then
        local media_deadline=$((SECONDS + MOLE_TIMEOUT_HINT_SCAN_SEC))
        local media_rc=0 media_library media_event media_editor media_marker media_render render_timeout
        run_with_timeout "$MOLE_TIMEOUT_HINT_SCAN_SEC" "$FIND_BSD" -x "$movies" -mindepth 1 -maxdepth 2 \
            -type d ! -name '*.fcpbundle' ! -name '*.imovielibrary' -prune \
            \( -path '*.fcpbundle/*' -o -path '*.imovielibrary/*' \) -print0 \
            > "$_lp_dir/media-events" 2> /dev/null < /dev/null || media_rc=$?
        if [[ $media_rc -ge 128 ]]; then
            _mole_record_clean_cancellation "$media_rc"
            stop_section_spinner
            return "$media_rc"
        elif [[ $media_rc -eq 0 ]]; then
            while IFS= read -r -d '' media_event; do
                [[ $SECONDS -lt $media_deadline ]] || break
                media_library="${media_event%/*}"
                [[ "${media_library%/*}" == "$movies" && ! -L "$media_library" && ! -L "$media_event" ]] || continue
                [[ ! -L "$media_library/CurrentVersion.flexolibrary" && -f "$media_library/CurrentVersion.flexolibrary" ]] || continue
                case "$media_library" in
                    *.fcpbundle)
                        media_editor="Final Cut Pro"
                        media_marker="$media_event/CurrentVersion.fcpevent"
                        ;;
                    *.imovielibrary)
                        media_editor="iMovie"
                        media_marker="$media_event/CurrentVersion.imovieevent"
                        ;;
                    *) continue ;;
                esac
                [[ ! -L "$media_marker" && -f "$media_marker" ]] || continue
                media_render="$media_event/Render Files/High Quality Media"
                [[ ! -L "$media_event/Render Files" && ! -L "$media_render" && -d "$media_render" ]] || continue
                render_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_HINT_SCAN_SEC" "$media_deadline") || break
                _report_large_or_stop "$media_editor render files" "$media_render" "$render_timeout" "" exact || return $?
            done < "$_lp_dir/media-events"
        else
            debug_log "Media event listing incomplete (status $media_rc); review skipped"
        fi
    fi

    # Conductor workspaces and archived chats are authored state, not caches.
    # Report occupied space only; age or a missing worktree registration does
    # not establish that local changes, commits, or context are disposable.
    _report_large_or_stop "Conductor workspaces" "$HOME/Conductor/workspaces" || return $?
    _report_large_or_stop "Conductor archived contexts" "$HOME/Conductor/archived-contexts" || return $?

    local installer_path
    for installer_path in /Applications/Install\ macOS*.app; do
        if [[ -e "$installer_path" ]]; then
            local installer_kb
            size_rc=0
            installer_kb=$(get_path_size_kb "$installer_path") || size_rc=$?
            if [[ $size_rc -ge 128 ]]; then
                _mole_record_clean_cancellation "$size_rc"
                stop_section_spinner
                return "$size_rc"
            fi
            if [[ $size_rc -ne 0 ]]; then
                debug_log "Large files: skip macOS installer (sizing rc=$size_rc)"
                continue
            fi
            if [[ "$installer_kb" -gt 0 ]]; then
                local installer_human
                installer_human=$(bytes_to_human "$((installer_kb * 1024))")
                _report_large_review_row "macOS installer" "$installer_human" "$installer_path"
            fi
        fi
    done

    _report_large_or_stop "macOS updates cache" "$HOME/Library/Updates" || return $?

    local network_mount_rc=0
    [[ "${SYSTEM_CLEAN:-false}" == "true" ]] || mole_network_volume_mounted || network_mount_rc=$?
    if mole_rc_signal "$network_mount_rc"; then
        _mole_record_clean_cancellation "$network_mount_rc"
        stop_section_spinner
        return "$network_mount_rc"
    fi
    if [[ "${SYSTEM_CLEAN:-false}" != "true" && $network_mount_rc -eq 1 ]] &&
        command -v tmutil > /dev/null 2>&1; then
        # Snapshots from other backup apps exist without Time Machine (#1916).
        local snapshot_include_tm=false snapshot_list snapshot_rows=""
        if grep -qE '^[01]$' < <(defaults read /Library/Preferences/com.apple.TimeMachine AutoBackup 2> /dev/null); then
            snapshot_include_tm=true
        fi
        local snapshot_rc=0
        snapshot_list=$(run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" tmutil listlocalsnapshots / 2> /dev/null) || snapshot_rc=$?
        if [[ $snapshot_rc -ge 128 ]]; then
            _mole_record_clean_cancellation "$snapshot_rc"
            stop_section_spinner
            return "$snapshot_rc"
        fi
        if [[ $snapshot_rc -eq 0 && -n "$snapshot_list" ]]; then
            snapshot_rows=$(mole_local_snapshot_rows "$snapshot_include_tm" <<< "$snapshot_list")
        fi
        if [[ -n "$snapshot_rows" ]]; then
            stop_section_spinner
            printf '%s\n' "$snapshot_rows"
            found_any=true
            start_section_spinner "Scanning large files..."
        fi
    fi

    local docker_reported=false
    # Only a local engine is this Mac's storage: a remote context would report
    # another machine's images here and hide the Docker Desktop data row
    # below (#1922). A stopped daemon or an unknown answer falls back to that
    # row as well, and the query is not retried.
    local docker_local_rc=0
    mole_docker_endpoint_is_local || docker_local_rc=$?
    if mole_rc_signal "$docker_local_rc"; then
        stop_section_spinner
        _mole_record_clean_cancellation "$docker_local_rc"
        return "$docker_local_rc"
    fi
    if [[ $docker_local_rc -eq 0 ]]; then
        local docker_output="" docker_rc=0
        # The counts go last: tab is IFS whitespace, so an empty trailing
        # field cannot shift Size or Reclaimable out of place.
        docker_output=$(run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" docker system df --format '{{.Type}}\t{{.Size}}\t{{.Reclaimable}}\t{{.TotalCount}}\t{{.Active}}' 2> /dev/null) || docker_rc=$?
        if mole_rc_signal "$docker_rc"; then
            stop_section_spinner
            _mole_record_clean_cancellation "$docker_rc"
            return "$docker_rc"
        fi
        if [[ $docker_rc -eq 0 && -n "$docker_output" ]]; then
            local docker_detail="" docker_segment=""
            while IFS=$'\t' read -r dtype dsize dreclaim dtotal dactive; do
                [[ -z "$dtype" ]] && continue
                docker_segment=$(docker_df_review_segment "$dtype" "$dsize" "$dreclaim" "$dtotal" "$dactive")
                [[ -n "$docker_segment" ]] || continue
                docker_detail+="${docker_detail:+ · }$docker_segment"
            done <<< "$docker_output"
            if [[ -n "$docker_detail" ]]; then
                stop_section_spinner
                mole_review_row "Docker storage" "" "" "$docker_detail"
                found_any=true
                docker_reported=true
                start_section_spinner "Scanning large files..."
            fi
        fi
    fi

    # Developer tools already cleaned or previewed every DerivedData project
    # this run, so a second row here would count the same bytes twice.
    if [[ "${_MOLE_DERIVED_DATA_COVERED:-false}" != "true" ]]; then
        _report_large_or_stop "Xcode DerivedData" "$HOME/Library/Developer/Xcode/DerivedData" "" projects || return $?
    fi
    # Archives hold the dSYMs that symbolicate crashes from shipped builds, so
    # the build count and month range separate releases still worth keeping
    # from repeated export attempts left behind on one afternoon.
    _report_large_or_stop "Xcode archives" "$HOME/Library/Developer/Xcode/Archives" "" archives || return $?
    _report_large_or_stop "Simulator data" "$HOME/Library/Developer/CoreSimulator/Devices" "" simulators || return $?
    if [[ "$docker_reported" != "true" ]]; then
        _report_large_or_stop "Docker Desktop data" "$HOME/Library/Containers/com.docker.docker/Data" || return $?
    fi
    # Device backups reach 100GB+ with millions of small files; the default
    # 3s du budget times out cold and silently drops the most valuable row,
    # so give this probe the hint-scan budget instead.
    _report_large_or_stop "iOS backups" "$HOME/Library/Application Support/MobileSync/Backup" "$MOLE_TIMEOUT_HINT_SCAN_SEC" "date" || return $?
    _report_large_or_stop "LM Studio models" "$HOME/.lmstudio/models" || return $?
    local orbstack_data
    for orbstack_data in "$HOME"/Library/Group\ Containers/*dev.orbstack/data "$HOME/OrbStack"; do
        _report_large_or_stop "OrbStack data" "$orbstack_data" || return $?
    done
    _report_large_or_stop "Lima data" "$HOME/.lima" || return $?
    _report_large_or_stop "Colima VM data" "$HOME/.colima/_lima" || return $?
    _report_large_or_stop "Maven local repository" "$HOME/.m2/repository" || return $?
    _report_large_or_stop "Ivy local repository" "$HOME/.ivy2/cache" || return $?
    _report_large_or_stop "NuGet packages" "$HOME/.nuget/packages" || return $?
    local deno_module_cache=""
    if deno_module_cache=$(mole_deno_cache_root 2> /dev/null); then
        _report_large_or_stop "Deno module cache" "$deno_module_cache" || return $?
    fi
    local pnpm_store
    while IFS= read -r pnpm_store; do
        _report_large_or_stop "pnpm store" "$pnpm_store" "" stores || return $?
    done < <(_mole_pnpm_review_paths)
    _report_large_or_stop "Conda packages" "$HOME/.conda/pkgs" || return $?
    _report_large_or_stop "Anaconda packages" "$HOME/anaconda3/pkgs" || return $?
    # ~/.gradle/caches holds modules-2, the dependency store builds resolve
    # from, so it is surfaced for review like ~/.m2 rather than deleted. The
    # row measures the whole folder, including the build-cache slices that
    # clean_dev_jvm resets.
    _report_large_or_stop "Gradle caches" "$HOME/.gradle/caches" || return $?

    # E5RT caches stay protected. This row measures occupied space only;
    # neither the current build nor older build subdirectories are deleted.
    # Bound the complete listing and all measurements with one shared budget.
    local cache_root="$HOME/Library/Caches"
    local compiled_list=""
    # Without a scratch listing only this row is skipped; the remaining rows
    # and the section's activity still follow.
    if [[ -d "$cache_root" && ! -L "$cache_root" ]] && compiled_list=$(create_temp_file); then
        local compiled_rc=0 compiled_path compiled_owner compiled_timeout
        local compiled_deadline=$((SECONDS + MOLE_TIMEOUT_HINT_SCAN_SEC))
        run_with_timeout "$MOLE_TIMEOUT_HINT_SCAN_SEC" find "$cache_root" -mindepth 1 -maxdepth 2 \
            \( -name '.*' -prune \) -o \
            \( -type d -name 'com.apple.e5rt.e5bundlecache' -print0 \) \
            > "$compiled_list" 2> /dev/null < /dev/null || compiled_rc=$?
        if [[ $compiled_rc -eq 0 ]]; then
            while IFS= read -r -d '' compiled_path; do
                [[ -d "$compiled_path" && ! -L "$compiled_path" && ! -L "${compiled_path%/*}" ]] || continue
                compiled_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_HINT_SCAN_SEC" "$compiled_deadline") || break
                compiled_owner="${compiled_path%/*}"
                _report_large_or_stop "Compiled model cache (${compiled_owner##*/})" "$compiled_path" "$compiled_timeout" "" exact || {
                    compiled_rc=$?
                    break
                }
            done < "$compiled_list"
        else
            debug_log "Compiled model cache listing incomplete (status $compiled_rc); review skipped"
        fi
        rm -f "$compiled_list" # SAFE: exact mktemp-created compiled cache listing
        if [[ $compiled_rc -ge 128 ]]; then
            _mole_record_clean_cancellation "$compiled_rc"
            stop_section_spinner
            return "$compiled_rc"
        fi
    fi

    # Emulator images, SDK system images, downloaded models, and installed
    # runtimes are user-chosen payloads, not caches. Size is shown so the
    # owner tool (Device Manager, SDK Manager, huggingface-cli, mise, fvm) can
    # remove what is unused; Mole never deletes them.
    local android_avd_root="$HOME/.android/avd"
    [[ "${ANDROID_AVD_HOME:-}" == /* ]] && android_avd_root="$ANDROID_AVD_HOME"
    _report_large_or_stop "Android emulators" "$android_avd_root" "" "date" || return $?
    local android_sdk_root="$HOME/Library/Android/sdk"
    if [[ "${ANDROID_HOME:-}" == /* ]]; then
        android_sdk_root="$ANDROID_HOME"
    elif [[ "${ANDROID_SDK_ROOT:-}" == /* ]]; then
        android_sdk_root="$ANDROID_SDK_ROOT"
    fi
    _report_large_or_stop "Android system images" "$android_sdk_root/system-images" || return $?
    local hf_root="$HOME/.cache/huggingface"
    [[ "${HF_HOME:-}" == /* ]] && hf_root="$HF_HOME"
    _report_large_or_stop "Hugging Face cache" "$hf_root" || return $?
    local mise_installs="$HOME/.local/share/mise/installs"
    [[ "${MISE_DATA_DIR:-}" == /* ]] && mise_installs="$MISE_DATA_DIR/installs"
    local mise_tool_dir
    for mise_tool_dir in "$mise_installs"/*; do
        [[ -d "$mise_tool_dir" && ! -L "$mise_tool_dir" ]] || continue
        _report_large_or_stop "mise ${mise_tool_dir##*/} installs" "$mise_tool_dir" || return $?
    done
    # FVM keeps one full Flutter SDK per installed version; `fvm list` shows
    # which ones projects still pin and `fvm remove` owns removal.
    local fvm_versions="$HOME/fvm/versions"
    [[ "${FVM_CACHE_PATH:-}" == /* ]] && fvm_versions="$FVM_CACHE_PATH/versions"
    _report_large_or_stop "FVM Flutter SDKs" "$fvm_versions" || return $?

    # A Feishu or Lark removed without its data leaves gigabytes of chat history
    # and files in a folder no bundle id names, so the orphan sweep never sees
    # it. The user's own data: shown once the app that writes it is gone, never
    # deleted here.
    local lark_support="$HOME/Library/Application Support"
    local lark_dir lark_id lark_rc lark_label
    for lark_dir in "$lark_support/LarkShell" "$lark_support/LarkInternational" "$lark_support"/LarkShell-ka-*; do
        [[ -d "$lark_dir" && ! -L "$lark_dir" ]] || continue
        lark_label="Feishu leftover data"
        case "${lark_dir##*/}" in
            LarkShell) lark_id="com.electron.lark" ;;
            LarkInternational)
                lark_id="com.larksuite.larkApp"
                lark_label="Lark leftover data"
                ;;
            *) lark_id="com.dancesuite.dance.ka.${lark_dir##*/LarkShell-ka-}.mac" ;;
        esac
        # A folder uninstall would not map to this id has no known owner.
        [[ "$(mole_lark_data_folder "$lark_id")" == "${lark_dir##*/}" ]] || continue
        lark_rc=0
        bundle_has_installed_app "$lark_id" || lark_rc=$?
        if [[ $lark_rc -ge 128 ]]; then
            _mole_record_clean_cancellation "$lark_rc"
            stop_section_spinner
            return "$lark_rc"
        fi
        [[ $lark_rc -ne 0 ]] || continue
        _report_large_or_stop "$lark_label" "$lark_dir" "$MOLE_TIMEOUT_HINT_SCAN_SEC" "date" || return $?
    done

    # JetBrains keeps one data dir per IDE version (GoLand2025.1, ...). After
    # an upgrade the previous version's dir lingers forever with plugins and
    # settings inside. Report every dir that is not the newest version of its
    # IDE, review-only: these enable downgrades and must never be auto-deleted
    # (#1179).
    local jetbrains_support="$HOME/Library/Application Support/JetBrains"
    local jb_stale
    while IFS= read -r jb_stale; do
        [[ -n "$jb_stale" ]] || continue
        _report_large_or_stop "JetBrains old version data" "$jetbrains_support/$jb_stale" || return $?
    done < <(jetbrains_stale_version_dirs "$jetbrains_support")

    # Cache folders no installed IDE uses add up across IDEs and versions, so
    # they share one row. The default whitelist keeps every JetBrains cache
    # out of cleanup, since a live IDE re-indexes without it; this row only
    # names the ones nothing reads. Unknown installed IDEs show no row.
    # The plugin folders of IDEs from 2019 and earlier get the same row: only
    # a review, since an IDE Mole cannot find may still use its folder.
    local jb_unused_rc=0
    _report_large_unused_jetbrains_dirs "Unused JetBrains caches" \
        "$HOME/Library/Caches/JetBrains" jetbrains_unused_cache_dirs || jb_unused_rc=$?
    [[ $jb_unused_rc -ne 0 ]] || _report_large_unused_jetbrains_dirs "Old JetBrains plugins" \
        "$HOME/Library/Application Support" jetbrains_legacy_plugin_dirs || jb_unused_rc=$?
    if [[ $jb_unused_rc -ne 0 ]]; then
        _mole_record_clean_cancellation "$jb_unused_rc"
        stop_section_spinner
        return "$jb_unused_rc"
    fi

    _large_prefetch_worktree_wait
    _MOLE_WORKTREE_ROW_SHOWN=false
    report_agent_worktree_candidates "$_lp_worktree_listing"

    stop_section_spinner

    # The rows only say what is there, so close with the one way to look inside.
    if [[ "$found_path" == "true" || "$_MOLE_WORKTREE_ROW_SHOWN" == "true" ]]; then
        printf '  %s\n' "${GRAY}Kept for you to review · mo analyze <path>${NC}"
    fi

    unset -f _report_large_unused_jetbrains_dirs _large_candidate_size_kb _large_dir_newest_date _report_large_review_dir _report_large_review_row _report_large_or_stop

    # Only mark activity when something was reported so an empty section can
    # collapse instead of printing a reassurance row.
    if [[ "$found_any" == "true" ]]; then
        note_activity
    else
        debug_log "Large files: no candidates above threshold"
    fi
    return 0
}

# Apple Silicon specific caches (IS_M_SERIES).
clean_apple_silicon_caches() {
    if [[ "${IS_M_SERIES:-false}" != "true" ]]; then
        return 0
    fi
    start_section "Apple Silicon updates"
    safe_clean /Library/Apple/usr/share/rosetta/rosetta_update_bundle "Rosetta 2 cache"
    safe_clean ~/Library/Caches/com.apple.rosetta.update "Rosetta 2 user cache"
    safe_clean ~/Library/Caches/com.apple.amp.mediasevicesd "Apple Silicon media service cache"
    end_section
}
