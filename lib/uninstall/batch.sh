#!/bin/bash

set -euo pipefail

# Bundle-supplied display names can carry terminal control bytes. These render
# sites only sanitize the text they print; stored names and every matching or
# removal decision keep the original bytes.
_uninstall_display_text() {
    mole_terminal_safe_text "${1:-}"
}

# Ensure common.sh is loaded.
_mole_src="${BASH_SOURCE[0]}"
_mole_dir="${_mole_src%/*}"
[[ "$_mole_dir" == "$_mole_src" ]] && _mole_dir="."
SCRIPT_DIR="$(cd "$_mole_dir/../.." && pwd)"
unset _mole_src _mole_dir
[[ -z "${MOLE_COMMON_LOADED:-}" ]] && source "$SCRIPT_DIR/lib/core/common.sh"

# Load Homebrew cask support (provides get_brew_cask_name, brew_uninstall_cask)
[[ -f "$SCRIPT_DIR/lib/uninstall/brew.sh" ]] && source "$SCRIPT_DIR/lib/uninstall/brew.sh"

# Load Steam launcher detection (identifies shortcut-only app bundles)
[[ -f "$SCRIPT_DIR/lib/uninstall/steam.sh" ]] && source "$SCRIPT_DIR/lib/uninstall/steam.sh"

source "$SCRIPT_DIR/lib/uninstall/review.sh"
source "$SCRIPT_DIR/lib/uninstall/config_refs.sh"

# Batch uninstall with a single confirmation.

is_uninstall_dry_run() {
    [[ "${MOLE_DRY_RUN:-0}" == "1" ]]
}

# Printed when a dry run starts and again after each clear before the
# confirmation prompt, which reads the same in both modes.
uninstall_show_dry_run_notice() {
    is_uninstall_dry_run || return 0
    echo -e "${YELLOW}${ICON_DRY_RUN} DRY RUN MODE${NC}, No app files or settings will be modified"
    printf '\n'
}

# High-performance sensitive data detection (pure Bash, no subprocess)
# Faster than grep for batch operations, especially when processing many apps
has_sensitive_data() {
    local files="$1"
    [[ -z "$files" ]] && return 1

    while IFS= read -r file; do
        [[ -z "$file" ]] && continue

        # Use Bash native pattern matching (faster than spawning grep)
        case "$file" in
            */.warp* | */.config/* | */themes/* | */settings/* | */User\ Data/* | \
                */.ssh/* | */.gnupg/* | */Documents/* | */Preferences/*.plist | \
                */Desktop/* | */Downloads/* | */Movies/* | */Music/* | */Pictures/* | \
                */.password* | */.token* | */.auth* | */keychain* | \
                */Passwords/* | */Accounts/* | */Cookies/* | \
                */.aws/* | */.docker/config.json | */.kube/* | \
                */credentials/* | */secrets/*)
                return 0 # Found sensitive data
                ;;
        esac
    done <<< "$files"

    return 1 # Not found
}

# Decode and validate base64 file list (safe for set -e).
decode_file_list() {
    local encoded="$1"
    local app_name="$2"
    local decoded_file decoded

    if ! decoded_file=$(create_temp_file 2> /dev/null); then
        log_error "Failed to create temporary file for file list $app_name" >&2
        echo ""
        return 0
    fi

    # macOS uses -D, GNU uses -d. Always return 0 for set -e safety.
    if ! printf '%s' "$encoded" | base64 -D > "$decoded_file" 2> /dev/null; then
        if ! printf '%s' "$encoded" | base64 -d > "$decoded_file" 2> /dev/null; then
            log_error "Failed to decode file list for $app_name" >&2
            rm -f "$decoded_file" 2> /dev/null || true # SAFE: exact scratch file created above
            echo ""
            return 0 # Return success with empty string
        fi
    fi

    # Bash variables cannot safely carry NUL bytes, and Bash 3.2 expands
    # $'\0' to an empty regex. Compare the decoded bytes before reading them.
    # shellcheck disable=SC2094 # cmp only reads the exact scratch file.
    if ! LC_ALL=C tr -d '\000' < "$decoded_file" | cmp -s - "$decoded_file"; then
        log_warning "File list for $app_name contains null bytes, rejecting" >&2
        rm -f "$decoded_file" 2> /dev/null || true # SAFE: exact scratch file created above
        echo ""
        return 0 # Return success with empty string
    fi

    if ! decoded=$(cat "$decoded_file"); then
        log_error "Failed to read decoded file list for $app_name" >&2
        rm -f "$decoded_file" 2> /dev/null || true # SAFE: exact scratch file created above
        echo ""
        return 0
    fi
    rm -f "$decoded_file" 2> /dev/null || true # SAFE: exact scratch file created above

    while IFS= read -r line; do
        if [[ -n "$line" && ! "$line" =~ ^/ ]]; then
            log_warning "Invalid path in file list for $app_name: $line" >&2
            echo ""
            return 0 # Return success with empty string
        fi
    done <<< "$decoded"

    echo "$decoded"
    return 0
}

# Decode a base64 blob of login-item helper bundle ids. Unlike
# decode_file_list, the lines are bundle ids, not absolute paths, so the
# leading-slash check there would reject every id, print a misleading
# "Invalid path" warning, and blank the whole list, silently skipping the
# launchctl bootout of the app's login item helpers. Per-line validation
# stays in bootout_login_item_helpers via mole_is_reverse_dns_bundle_id.
decode_bundle_id_list() {
    local encoded="$1"
    local app_name="$2"
    local decoded_file decoded

    if ! decoded_file=$(create_temp_file 2> /dev/null); then
        log_error "Failed to create temporary file for helper id list $app_name" >&2
        echo ""
        return 0
    fi

    # macOS uses -D, GNU uses -d. Always return 0 for set -e safety.
    if ! printf '%s' "$encoded" | base64 -D > "$decoded_file" 2> /dev/null; then
        if ! printf '%s' "$encoded" | base64 -d > "$decoded_file" 2> /dev/null; then
            log_error "Failed to decode helper id list for $app_name" >&2
            rm -f "$decoded_file" 2> /dev/null || true # SAFE: exact scratch file created above
            echo ""
            return 0
        fi
    fi

    # Keep this check byte-oriented for Bash 3.2 compatibility; NUL cannot be
    # represented in a shell variable and $'\0' becomes an empty regex there.
    # shellcheck disable=SC2094 # cmp only reads the exact scratch file.
    if ! LC_ALL=C tr -d '\000' < "$decoded_file" | cmp -s - "$decoded_file"; then
        log_warning "Helper id list for $app_name contains null bytes, rejecting" >&2
        rm -f "$decoded_file" 2> /dev/null || true # SAFE: exact scratch file created above
        echo ""
        return 0
    fi

    if ! decoded=$(cat "$decoded_file"); then
        log_error "Failed to read decoded helper id list for $app_name" >&2
        rm -f "$decoded_file" 2> /dev/null || true # SAFE: exact scratch file created above
        echo ""
        return 0
    fi
    rm -f "$decoded_file" 2> /dev/null || true # SAFE: exact scratch file created above

    echo "$decoded"
    return 0
}
# Note: find_app_files() is in lib/core/app_protection.sh, calculate_total_size() is in lib/core/file_ops.sh.

# Only a background job that is still loaded in launchd, meaning the bootout
# was missed or failed, deserves a summary warning. BTM registration records
# are kept for uninstalled apps on purpose (they restore the user's
# enable/disable choice on a reinstall) and are pruned at the next login.
# Args: $1 - app bundle id, $2 - newline-separated helper bundle ids.
# Returns 0 when any of the labels is still loaded in the user's launchd
# domain. In test mode report "not loaded" so summaries stay quiet; unit
# tests exercise the real branch with MOLE_TEST_MODE=0 and a launchctl mock.
_uninstall_background_job_loaded() {
    local bundle_id="$1"
    local helper_ids="${2:-}"

    if [[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]]; then
        return 1
    fi

    local uid label
    uid=$(id -u)
    while IFS= read -r label; do
        [[ -n "$label" ]] || continue
        mole_is_reverse_dns_bundle_id "$label" || continue
        if launchctl print "gui/$uid/$label" > /dev/null 2>&1; then
            return 0
        fi
    done <<< "$(printf '%s\n%s\n' "$bundle_id" "$helper_ids")"

    return 1
}

# A matching filename is only a review hint. Suggest a manual bootout only
# when launchd reports that exact plist and a program inside the removed app.
# Keep the original program path: it may be a surviving installer symlink.
_uninstall_collect_daemon_guidance() {
    local app_path="$1" encoded="$2" app_name="$3"
    [[ -n "$encoded" && "$app_path" == /*.app ]] || return 0
    [[ "${MOLE_TEST_MODE:-0}" != 1 && "${MOLE_TEST_NO_AUTH:-0}" != 1 ]] || return 0

    local LC_ALL=C
    local plist label job line source_path program resolved timeout display_name display_link
    local deadline=$((SECONDS + MOLE_TIMEOUT_QUICK_DETECT_SEC))
    while IFS= read -r plist; do
        [[ "${plist%/*}" == /Library/LaunchDaemons && "$plist" == *.plist ]] || continue
        label="${plist##*/}"
        label="${label%.plist}"
        [[ "$label" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ && "$label" != com.apple.* ]] || continue
        timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$deadline") || break
        job=$(run_with_timeout "$timeout" launchctl print "system/$label" 2> /dev/null) || continue
        source_path=""
        program=""
        # Do not suggest a privileged command from ambiguous launchctl output.
        while IFS= read -r line; do
            case "$line" in
                $'\tpath = '*)
                    [[ -z "$source_path" ]] || continue 2
                    source_path="${line#*= }"
                    [[ "$source_path" == "$plist" ]] || continue 2
                    ;;
                $'\tprogram = '*)
                    [[ -z "$program" ]] || continue 2
                    program="${line#*= }"
                    [[ "$program" == /* ]] || continue 2
                    ;;
            esac
        done <<< "$job"
        [[ -n "$source_path" && -n "$program" ]] || continue
        resolved=$(mole_resolve_link_chain "$program" 2> /dev/null) || continue
        [[ "$resolved" == "$app_path"/* && ! "$resolved" =~ (^|/)\.\.(/|$) ]] || continue
        _mole_expected_path_absent "$app_path" || continue

        # Only the validated label enters the command. Summary lines use
        # echo -e, so keep backslashes in app names and link paths literal.
        display_name=$(_uninstall_display_text "$app_name")
        daemon_guidance+=("${ICON_REVIEW} To unload the remaining system service for ${YELLOW}${display_name//\\/\\\\}${NC}:")
        daemon_guidance+=("  sudo launchctl bootout system/$label")
        if [[ ${#review_only_system_leftovers[@]} -gt 0 ]] && mole_identity_in_list "$plist" "${review_only_system_leftovers[@]}"; then
            daemon_guidance+=("  Plist: $plist")
        fi
        if [[ -L "$program" ]]; then
            display_link=$(_uninstall_display_text "$program")
            daemon_guidance+=("  Symlink: ${display_link//\\/\\\\}")
        fi
    done <<< "$(decode_file_list "$encoded" "${app_path##*/}")"
}

# Collect GUI warnings and system service guidance separately in the caller's
# arrays: the same app can leave both kinds of job loaded. Avoid sfltool
# dumpbtm: it prompts for an admin password and includes unloaded BTM records
# that macOS clears at next login.
# Args: <app_detail>... -- <success_path>...
# app_detail follows the pipe-encoded shape used inside batch_uninstall_applications.
_uninstall_match_loaded_background_items() {
    local -a details=()
    local -a success_paths=()
    local sep_seen=false
    local arg
    for arg in "$@"; do
        if [[ "$sep_seen" == false ]]; then
            if [[ "$arg" == "--" ]]; then
                sep_seen=true
            else
                details+=("$arg")
            fi
        else
            success_paths+=("$arg")
        fi
    done

    [[ ${#details[@]} -eq 0 || ${#success_paths[@]} -eq 0 ]] && return 0

    local detail app_name app_path bundle_id enc_helpers sp matched
    local _total_kb _encoded_files _encoded_system_files _has_sensitive_data
    local _needs_sudo _is_brew_cask _cask_name _encoded_diag_system
    local _encoded_review_system _sibling_guard _expected_app_identity
    local _original_bundle_id _encoded_live_sibling_fingerprint _expected_info_identity _expected_selector
    for detail in "${details[@]}"; do
        IFS='|' read -r app_name app_path bundle_id _total_kb _encoded_files _encoded_system_files \
            _has_sensitive_data _needs_sudo _is_brew_cask _cask_name _encoded_diag_system \
            _encoded_review_system enc_helpers _sibling_guard _expected_app_identity \
            _original_bundle_id _encoded_live_sibling_fingerprint \
            _expected_info_identity _expected_selector <<< "$detail"
        matched=false
        for sp in "${success_paths[@]}"; do
            [[ "$sp" == "$app_path" ]] && matched=true && break
        done
        [[ "$matched" != true ]] && continue

        # The sibling guard can demote bundle_id to "unknown" while helper ids
        # stay valid; _uninstall_background_job_loaded validates each label,
        # so no explicit unknown-skip is needed here.
        local helper_ids
        helper_ids=$(decode_bundle_id_list "${enc_helpers:-}" "$app_name")
        if _uninstall_background_job_loaded "$bundle_id" "$helper_ids"; then
            background_items_warning_apps+=("$app_name")
        fi
        _uninstall_collect_daemon_guidance "$app_path" "${_encoded_review_system:-}" "$app_name"
    done
}

append_line() {
    local current="$1"
    local addition="$2"
    [[ -z "$addition" ]] && {
        printf '%s' "$current"
        return 0
    }
    if [[ -n "$current" ]]; then
        printf '%s\n%s' "$current" "$addition"
    else
        printf '%s' "$addition"
    fi
}

# Formats one preview row from a size the caller already measured.
format_uninstall_preview_path() {
    local path="$1"
    local size_kb="${2:-0}"
    local display_path
    display_path=$(mole_tilde_path "$path")

    if [[ "$size_kb" =~ ^[0-9]+$ && "$size_kb" -gt 0 ]]; then
        printf '%s %s· %s%s' "$display_path" "$GRAY" "$(bytes_to_human "$((size_kb * 1024))")" "$NC"
    else
        printf '%s' "$display_path"
    fi
}

# Prints "<size_kb>\t<row>"; a timed-out or interrupted size probe returns
# its status instead of a row.
_uninstall_measure_preview_path_line() {
    local path="$1"
    local size_kb="0"
    local size_rc=0
    if ! mole_sizing_would_ask_for_app_data "$path"; then
        size_kb=$(get_path_size_kb "$path" 2> /dev/null) || size_rc=$?
        mole_rc_timeout_or_signal "$size_rc" && return "$size_rc"
        [[ $size_rc -eq 0 ]] || size_kb="0"
    fi
    local formatted=""
    formatted=$(format_uninstall_preview_path "$path" "$size_kb") || return $?
    printf '%s\t%s' "$size_kb" "$formatted"
}

_uninstall_preview_cache_lookup() {
    local path="$1" i=0
    local count=${#_MOLE_PREVIEW_SIZE_KEYS[@]}
    while ((i < count)); do
        if [[ "${_MOLE_PREVIEW_SIZE_KEYS[$i]}" == "$path" ]]; then
            printf '%s\n' "${_MOLE_PREVIEW_SIZE_VALS[$i]}"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

# Sizes are reused within one confirmation screen only: the caller declares
# _MOLE_PREVIEW_SIZE_KEYS/_VALS local (_batch_preview_and_confirm does), so a
# redraw after personal-data review reuses that screen's sizes and the next
# invocation measures every path afresh. Rows publish in the reviewed order.
# Workers only prepare display text; deletion authority is never shared here.
_uninstall_print_preview_paths() {
    local files="$1" prefix="$2" path text rc=0 finished="" pid index=0
    local cached_kb="" measured_line=""
    local -a paths=() pids=() worker_paths=() worker_slots=() outputs=()
    while IFS= read -r path; do
        [[ -z "$path" || ! -e "$path" ]] || paths+=("$path")
    done <<< "$files"
    [[ ${#paths[@]} -gt 0 ]] || return 0
    if [[ ${#paths[@]} -le 3 ]]; then
        for path in "${paths[@]}"; do
            if cached_kb=$(_uninstall_preview_cache_lookup "$path"); then
                text=$(format_uninstall_preview_path "$path" "$cached_kb") || return $?
            else
                measured_line=$(_uninstall_measure_preview_path_line "$path") || return $?
                text="${measured_line#*$'\t'}"
                _MOLE_PREVIEW_SIZE_KEYS+=("$path")
                _MOLE_PREVIEW_SIZE_VALS+=("${measured_line%%$'\t'*}")
            fi
            printf '%b%s\n' "$prefix" "$text"
        done
        return 0
    fi
    local result_dir="" old_int old_term worker_rc=0
    result_dir=$(create_temp_dir) || return 1
    old_int=$(trap -p INT)
    old_term=$(trap -p TERM)
    trap 'rc=130' INT
    trap 'rc=143' TERM
    for path in "${paths[@]}"; do
        if cached_kb=$(_uninstall_preview_cache_lookup "$path"); then
            outputs[index]=$(format_uninstall_preview_path "$path" "$cached_kb") || {
                rc=$?
                break
            }
            index=$((index + 1))
            continue
        fi
        [[ $rc -eq 0 ]] || break
        (_uninstall_measure_preview_path_line "$path" > "$result_dir/$index") < /dev/null &
        pids+=("$!")
        worker_paths+=("$path")
        worker_slots+=("$index")
        index=$((index + 1))
        if [[ ${#pids[@]} -ge 4 ]]; then
            worker_rc=0
            finished=""
            mole_wait_for_any_worker finished "${pids[@]}" || worker_rc=$?
            [[ $rc -ne 0 || $worker_rc -eq 0 ]] || rc=$worker_rc
            for pid in "${!pids[@]}"; do
                [[ "${pids[$pid]}" != "$finished" ]] || unset 'pids[pid]'
            done
        fi
    done
    # Drain read-only, timeout-bounded measurements before removing their private
    # output directory, including on interruption. No producer outlives its files.
    for pid in "${pids[@]+"${pids[@]}"}"; do
        while true; do
            worker_rc=0
            wait "$pid" 2> /dev/null || worker_rc=$?
            [[ $rc -ne 0 || $worker_rc -eq 0 ]] || rc=$worker_rc
            if [[ $worker_rc -lt 128 ]] || ! kill -0 "$pid" 2> /dev/null; then
                break
            fi
        done
    done
    if [[ $rc -eq 0 ]]; then
        local w_i=0 w_slot
        while ((w_i < ${#worker_slots[@]})); do
            w_slot="${worker_slots[$w_i]}"
            if [[ ! -f "$result_dir/$w_slot" ]]; then
                rc=1
                break
            fi
            text=$(< "$result_dir/$w_slot")
            _MOLE_PREVIEW_SIZE_KEYS+=("${worker_paths[$w_i]}")
            _MOLE_PREVIEW_SIZE_VALS+=("${text%%$'\t'*}")
            outputs[w_slot]="${text#*$'\t'}"
            w_i=$((w_i + 1))
        done
    fi
    if [[ $rc -eq 0 ]]; then
        for ((index = 0; index < ${#paths[@]}; index++)); do
            printf '%b%s\n' "$prefix" "${outputs[$index]}"
        done
    fi
    rm -rf -- "$result_dir" # SAFE: private temporary worker-output directory created in this invocation
    trap - INT TERM
    # eval: restore the caller's signal traps captured above.
    [[ -z "$old_int" ]] || eval "$old_int"
    [[ -z "$old_term" ]] || eval "$old_term"
    return "$rc"
}

discover_login_item_helper_bundle_ids() {
    local app_path="$1"
    local login_items_root="$app_path/Contents/Library/LoginItems"
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"
    [[ -d "$login_items_root" ]] || return 0

    local scan_file=""
    scan_file=$(create_temp_file) || return 1
    local scan_rc=0
    _mole_uninstall_materialize_find0 "$scan_file" \
        "$login_items_root" -maxdepth 1 -iname "*.app" \
        -print0 || scan_rc=$?
    if [[ $scan_rc -ne 0 ]]; then
        rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return "$scan_rc"
    fi

    local helper info bundle_id
    local result_rc=0
    while IFS= read -r -d '' helper; do
        info="$helper/Contents/Info.plist"
        [[ -f "$info" ]] || continue
        local plist_rc=0
        local plist_timeout=""
        plist_timeout=$(_mole_timeout_with_deadline \
            "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
            "$_MOLE_UNINSTALL_DISCOVERY_DEADLINE") || plist_rc=$?
        if [[ $plist_rc -eq 0 ]]; then
            bundle_id=$(run_with_timeout "$plist_timeout" plutil \
                -extract CFBundleIdentifier raw "$info" \
                2> /dev/null) || plist_rc=$?
        fi
        if mole_rc_timeout_or_signal "$plist_rc"; then
            result_rc=$plist_rc
            break
        fi
        if mole_is_reverse_dns_bundle_id "$bundle_id"; then
            printf '%s\n' "$bundle_id"
        fi
    done < "$scan_file"
    rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    if [[ $result_rc -ne 0 ]]; then
        return "$result_rc"
    fi
    return 0
}

bootout_login_item_helpers() {
    local helper_ids="$1"
    [[ -n "$helper_ids" ]] || return 0
    if is_uninstall_dry_run || [[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]]; then
        debug_log "[DRY RUN] Would bootout login item helpers"
        return 0
    fi

    local uid helper_id
    uid=$(id -u)
    while IFS= read -r helper_id; do
        [[ -n "$helper_id" ]] || continue
        mole_is_reverse_dns_bundle_id "$helper_id" || continue
        # A third-party helper's Info.plist could claim an Apple label; never
        # boot out the protected namespace regardless of what the bundle says.
        case "$helper_id" in
            com.apple.*) continue ;;
        esac
        local bootout_rc=0
        run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" launchctl \
            bootout "gui/$uid/$helper_id" > /dev/null 2>&1 || bootout_rc=$?
        mole_rc_timeout_or_signal "$bootout_rc" && return "$bootout_rc"
        if [[ $bootout_rc -eq 0 ]]; then
            log_operation "${MOLE_CURRENT_COMMAND:-uninstall}" "REMOVED" \
                "gui/$uid/$helper_id" "launchctl bootout"
        fi
    done <<< "$helper_ids"
    return 0
}

can_unload_launch_plist() {
    local plist="$1"
    [[ "$plist" == *.plist ]] || return 1
    case "$plist" in
        "$HOME"/Library/LaunchAgents/*.plist | /Library/LaunchAgents/*.plist | /Library/LaunchDaemons/*.plist) ;;
        *) return 1 ;;
    esac
    validate_path_for_deletion "$plist" > /dev/null 2>&1
}

unload_launch_plist() {
    local plist="$1"
    local needs_sudo="${2:-false}"
    local deadline="${3:-}"
    local bundle_id="${4:-}"
    local app_path="${5:-}"
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${deadline:-${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-}}"
    can_unload_launch_plist "$plist" || return 0
    [[ -f "$plist" && ! -L "$plist" ]] || return 0
    _mole_snapshot_path_identity "$plist" || return 0
    local expected_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
    local expected_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    local expected_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
    local expected_sha256="" hash_rc=0
    expected_sha256=$(mole_file_sha256 "$plist" "$deadline") || hash_rc=$?
    mole_rc_timeout_or_signal "$hash_rc" && return "$hash_rc"
    [[ $hash_rc -eq 0 ]] || return 0
    local owner_rc=0
    mole_uninstall_launch_agent_owned_by_app "$plist" \
        "$bundle_id" "$app_path" || owner_rc=$?
    mole_rc_timeout_or_signal "$owner_rc" && return "$owner_rc"
    [[ $owner_rc -eq 0 ]] || return 0

    local unload_timeout="$MOLE_TIMEOUT_MEDIUM_PROBE_SEC"
    if [[ -n "$deadline" ]]; then
        unload_timeout=$(_mole_timeout_with_deadline "$unload_timeout" \
            "$deadline") || return $?
    fi

    # plutil reads a file descriptor, while launchctl later opens this path.
    # Rebind both content and identity after the owner probe.
    local bound_rc=0
    _mole_owned_path_still_valid "$plist" "$expected_sha256" "" \
        "$expected_parent" "$expected_parent_id" "$expected_target_id" \
        "$deadline" || bound_rc=$?
    mole_rc_timeout_or_signal "$bound_rc" && return "$bound_rc"
    [[ $bound_rc -eq 0 ]] || return 0
    if [[ "$needs_sudo" == "true" ]]; then
        local unload_rc=0
        run_with_timeout "$unload_timeout" sudo launchctl \
            unload "$plist" > /dev/null 2>&1 || unload_rc=$?
    else
        local unload_rc=0
        run_with_timeout "$unload_timeout" launchctl \
            unload "$plist" > /dev/null 2>&1 || unload_rc=$?
    fi
    mole_rc_timeout_or_signal "$unload_rc" && return "$unload_rc"
    if [[ $unload_rc -eq 0 ]]; then
        log_operation "${MOLE_CURRENT_COMMAND:-uninstall}" "REMOVED" "$plist" "launchctl unload"
    fi
    return 0
}

_uninstall_unload_launch_plists() {
    local root="$1"
    local needs_sudo="$2"
    local bundle_id="${3:-}"
    local app_path="${4:-}"
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"
    [[ -d "$root" ]] || return 0

    local scan_file=""
    scan_file=$(create_temp_file) || return 1
    local scan_rc=0
    if [[ -n "$app_path" ]]; then
        _mole_uninstall_materialize_find0 "$scan_file" "$root" \
            -maxdepth 1 -name '*.plist' -print0 || scan_rc=$?
    elif [[ -n "$bundle_id" ]]; then
        _mole_uninstall_materialize_find0 "$scan_file" "$root" \
            -maxdepth 1 \( -name "${bundle_id}.plist" -o \
            -name "${bundle_id}.*.plist" \) -print0 || scan_rc=$?
    else
        rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return 0
    fi
    if [[ $scan_rc -ne 0 ]]; then
        rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return "$scan_rc"
    fi

    # Give bundle-ID candidates the first share of the common deadline. The
    # path-owned pass then visits all other labels without unloading twice.
    local -a phases=(path)
    [[ -n "$bundle_id" ]] && phases=(bundle path)
    [[ -z "$app_path" ]] && phases=(bundle)
    local phase plist plist_name bundle_candidate
    local result_rc=0
    for phase in "${phases[@]}"; do
        while IFS= read -r -d '' plist; do
            plist_name="${plist##*/}"
            bundle_candidate=false
            if [[ -n "$bundle_id" &&
                ("$plist_name" == "$bundle_id.plist" ||
                "$plist_name" == "$bundle_id."*.plist) ]]; then
                bundle_candidate=true
            fi
            [[ "$phase" == bundle && "$bundle_candidate" != true ]] && continue
            [[ "$phase" == path && "$bundle_candidate" == true ]] && continue
            local unload_rc=0
            unload_launch_plist "$plist" "$needs_sudo" \
                "$_MOLE_UNINSTALL_DISCOVERY_DEADLINE" \
                "$bundle_id" "$app_path" || unload_rc=$?
            if [[ $unload_rc -ge 128 ]]; then
                result_rc=$unload_rc
                break
            fi
            mole_rc_timeout "$unload_rc" && result_rc=$unload_rc
        done < "$scan_file"
        [[ $result_rc -ge 128 ]] && break
    done
    rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    if [[ $result_rc -ne 0 ]]; then
        return "$result_rc"
    fi
    return 0
}

# One stop_launch_services root. A signal stops the caller; a timeout is
# recorded in the caller's unload_timeout_rc so the remaining roots still run.
_stop_launch_services_root() {
    local root_rc=0
    _uninstall_unload_launch_plists "$@" || root_rc=$?
    [[ $root_rc -ge 128 ]] && return "$root_rc"
    # shellcheck disable=SC2034 # unload_timeout_rc belongs to stop_launch_services via dynamic scope.
    mole_rc_timeout "$root_rc" && unload_timeout_rc=$root_rc
    return 0
}

# Unload Launch Agents/Daemons for an app.
# Plist deletion is owned by remove_file_list so every removal goes through the
# same validated path list and Trash/permanent deletion mode.
# Security: bundle_id is validated to be reverse-DNS format before use in find patterns
stop_launch_services() {
    local bundle_id="$1"
    local has_system_files="${2:-false}"
    local app_path="${3:-}"

    if is_uninstall_dry_run; then
        debug_log "[DRY RUN] Would unload launch services for bundle: $bundle_id"
        return 0
    fi

    # An exact bundle-ID label or a program inside the selected bundle can
    # authorize teardown. A demoted ID still permits the app-path check.
    local bundle_id_usable=true
    if [[ -z "$bundle_id" || "$bundle_id" == "unknown" ]]; then
        bundle_id_usable=false
    elif ! mole_is_reverse_dns_bundle_id "$bundle_id"; then
        # Validate bundle_id format: must be reverse-DNS style (e.g.,
        # com.example.app). This prevents glob injection attacks if bundle_id
        # contains special characters.
        debug_log "Invalid bundle_id format for LaunchAgent search: $bundle_id"
        bundle_id_usable=false
    fi

    # A timed-out root is remembered and the remaining roots still run, so
    # one slow plist cannot leave another root's jobs loaded. Signals stop.
    local unload_timeout_rc=0

    local launch_bundle_id=""
    [[ "$bundle_id_usable" == "true" ]] && launch_bundle_id="$bundle_id"
    if [[ -z "$launch_bundle_id" && -z "$app_path" ]]; then
        return 0
    fi

    if [[ -d ~/Library/LaunchAgents ]]; then
        _stop_launch_services_root \
            "$HOME/Library/LaunchAgents" false "$launch_bundle_id" "$app_path" || return $?
    fi

    if [[ "$has_system_files" == "true" && "${MOLE_TEST_MODE:-0}" != "1" && "${MOLE_TEST_NO_AUTH:-0}" != "1" ]]; then
        if [[ -d /Library/LaunchAgents ]]; then
            _stop_launch_services_root \
                /Library/LaunchAgents true "$launch_bundle_id" "$app_path" || return $?
        fi
        if [[ -d /Library/LaunchDaemons ]]; then
            _stop_launch_services_root \
                /Library/LaunchDaemons true "$launch_bundle_id" "$app_path" || return $?
        fi
    fi
    return "$unload_timeout_rc"
}

# Unregister app bundle from LaunchServices before deleting files.
# This helps remove stale app entries from Spotlight's app results list.
unregister_app_bundle() {
    local app_path="$1"

    [[ -n "$app_path" && -e "$app_path" ]] || return 0
    [[ "$app_path" == *.[aA][pP][pP] ]] || return 0

    local lsregister
    lsregister=$(get_lsregister_path)
    [[ -x "$lsregister" ]] || return 0

    [[ "${MOLE_DRY_RUN:-0}" == "1" ]] && return 0

    local unregister_rc=0
    run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" "$lsregister" \
        -u "$app_path" > /dev/null 2>&1 || unregister_rc=$?
    mole_rc_timeout_or_signal "$unregister_rc" && return "$unregister_rc"
    return 0
}

# Compact LaunchServices after uninstall without forcing every app and extension
# to re-register. A domain-wide rebuild can terminate active app extensions,
# including Network Extension packet tunnels such as Shadowrocket's.
refresh_launch_services_after_uninstall() {
    local lsregister
    lsregister=$(get_lsregister_path)
    [[ -x "$lsregister" ]] || return 0

    [[ "${MOLE_DRY_RUN:-0}" == "1" ]] && return 0

    # Best-effort and bounded: stale records are collected, while the targeted
    # -u call above handles the app bundle that was actually removed.
    run_with_timeout "$MOLE_TIMEOUT_PKG_LIST_SEC" "$lsregister" -gc > /dev/null 2>&1 || true
    return 0
}

# Remove macOS Login Items for an app
remove_login_item() {
    local app_name="$1"
    local bundle_id="$2"

    if is_uninstall_dry_run; then
        debug_log "[DRY RUN] Would remove login item: ${app_name:-$bundle_id}"
        return 0
    fi

    # Skip if no identifiers provided
    [[ -z "$app_name" && -z "$bundle_id" ]] && return 0

    # Strip .app suffix if present (login items don't include it)
    local clean_name="${app_name%.[aA][pP][pP]}"

    # Remove from Login Items using index-based deletion (handles broken items)
    if [[ -n "$clean_name" ]]; then
        # Skip AppleScript during tests to avoid permission dialogs
        if [[ "${MOLE_TEST_MODE:-0}" != "1" && "${MOLE_TEST_NO_AUTH:-0}" != "1" ]]; then
            # Escape double quotes and backslashes for AppleScript
            local escaped_name=""
            mole_applescript_escape escaped_name "$clean_name"

            local login_item_rc=0 deleted_count=""
            deleted_count=$(
                run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" osascript 2> /dev/null <<- EOF
				set deletedCount to 0
				tell application "System Events"
				    try
				        set itemCount to count of login items
				        -- Delete in reverse order to avoid index shifting
				        repeat with i from itemCount to 1 by -1
				            try
				                set itemName to name of login item i
				                if itemName is "$escaped_name" then
				                    delete login item i
				                    set deletedCount to deletedCount + 1
				                end if
				            end try
				        end repeat
				    end try
				end tell
				return deletedCount
			EOF
            ) || login_item_rc=$?
            mole_rc_timeout_or_signal "$login_item_rc" && return "$login_item_rc"
            if [[ $login_item_rc -eq 0 && "$deleted_count" =~ ^[1-9][0-9]*$ ]]; then
                log_operation "${MOLE_CURRENT_COMMAND:-uninstall}" "REMOVED" "$clean_name" "login item"
            fi
        fi
    fi
}

# A container survives a removal in two shapes: an emptied root that
# containermanagerd keeps (only its metadata plist left), or the whole
# container because macOS denied the move. Only the first is a stub. An
# unlistable or slow root is not proof of emptiness. Returns 0 for a stub,
# 1 otherwise, and a signal status unchanged.
_uninstall_container_is_stub() {
    local container="$1"
    [[ -f "$container/.com.apple.containermanagerd.metadata.plist" ]] || return 1
    local entry="" scan_rc=0
    entry=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" find "$container" \
        -mindepth 1 -maxdepth 1 ! -name ".com.apple.containermanagerd.metadata.plist" \
        -print -quit 2> /dev/null) || scan_rc=$?
    mole_rc_signal "$scan_rc" && return "$scan_rc"
    [[ $scan_rc -eq 0 && -z "$entry" ]]
}

# True when a tree holds an entry System Integrity Protection guards, which
# nothing outside recoveryOS can remove: the restricted or sunlnk flag, the
# com.apple.rootless attribute, or an entry macOS refuses to stat at all. Moved
# to the Trash, such a folder fails every Empty Trash afterwards. A scan that
# cannot prove protection (timeout, any other error) answers no. The system
# find by full path: a GNU find earlier in PATH rejects these predicates.
_uninstall_find_system_protected() {
    LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" /usr/bin/find "$1" -maxdepth 4 \
        \( -flags +restricted -o -flags +sunlnk -o -xattrname com.apple.rootless \) \
        -print -quit
}

_uninstall_tree_holds_system_protected_entry() {
    local errors="" hit="" refusals="" scan_rc=0 line=""
    errors=$(create_temp_file) || return 1
    hit=$(_uninstall_find_system_protected "$1" 2> "$errors") || scan_rc=$?
    refusals=$(cat "$errors" 2> /dev/null) || refusals=""
    rm -f -- "$errors" 2> /dev/null || true # SAFE: exact tracked temp file created above
    mole_rc_signal "$scan_rc" && return "$scan_rc"
    [[ -n "$hit" ]] && return 0
    while IFS= read -r line; do
        [[ "$line" == "find: "*": Operation not permitted" ]] && return 0
    done <<< "$refusals"
    return 1
}

# Asked only of a sandbox or group container's own folder, and only with Full
# Disk Access: the walk reads into another app's container, and without the
# grant a refused read proves nothing and may raise macOS's own prompt. A dry
# run moves nothing, so it does not walk.
_uninstall_container_holds_system_protected_entry() {
    case "${1%/*}" in
        "$HOME/Library/Containers" | "$HOME/Library/Group Containers") ;;
        *) return 1 ;;
    esac
    is_uninstall_dry_run && return 1
    has_full_disk_access || return 1
    _uninstall_tree_holds_system_protected_entry "$1"
}

# Remove files (handles symlinks, optional sudo).
# Security: All paths pass validate_path_for_deletion() before any deletion.
# Performance: when MOLE_DELETE_MODE=trash and the batch is sudo-free and
# symlink-free, eligible paths share one guarded helper invocation. The helper
# binds physical parent/target identities and uses direct Trash renames, avoiding
# Finder/AppleScript startup per item without trusting a stale lexical batch.
remove_file_list() {
    local file_list="$1"
    local use_sudo="${2:-false}"
    local bundle_id="${3:-}"
    local app_path="${4:-}"
    local count=0
    local mode="${MOLE_DELETE_MODE:-permanent}"

    # The app move can take long enough for another installation to appear.
    # Recheck at the leftover boundary, not only at preview or before moving
    # the app. A conflicting owner or incomplete inventory keeps the whole
    # data family; no name-derived row is strong enough to override it.
    # A replacement at the selected path is a new owner too. That test needs
    # no inventory, so it also covers plans narrowed to a bundle id that is
    # unknown or not reverse-DNS; only the sibling scan needs the id.
    # The cause is recorded per retained path so the summary can name it:
    # app-reappeared, shared-owner (a live sibling), or owner-unknown (the
    # inventory could not prove absence).
    if [[ -n "$app_path" ]]; then
        local owner_rc=1
        local owner_reason=""
        if ! is_uninstall_dry_run && [[ -e "$app_path" || -L "$app_path" ]]; then
            owner_rc=0
            owner_reason="app-reappeared"
        elif mole_is_reverse_dns_bundle_id "$bundle_id"; then
            owner_rc=0
            uninstall_live_bundle_has_other_install "$bundle_id" "$app_path" || owner_rc=$?
            [[ $owner_rc -ge 128 ]] && return "$owner_rc"
            if [[ $owner_rc -eq 0 ]]; then
                owner_reason="shared-owner"
            elif [[ $owner_rc -ne 1 ]]; then
                owner_reason="owner-unknown"
            fi
        fi
        if [[ -n "$owner_reason" ]]; then
            debug_log "Keeping uninstall leftovers: $owner_reason"
            local retained_path
            while IFS= read -r retained_path; do
                [[ -n "$retained_path" ]] || continue
                if [[ "$owner_reason" == "app-reappeared" ]]; then
                    _mole_report_unverified_delete "$retained_path" "$mode" unknown "$MOLE_ERR_APP_REAPPEARED"
                else
                    _mole_record_uninstall_refusal "$retained_path" "$owner_reason"
                fi
            done <<< "$file_list"
            printf '0\n'
            return "$MOLE_ERR_OWNER_UNVERIFIED"
        fi
    fi

    local -a trash_batch=()
    local -a fallback_paths=()
    _MOLE_TRASH_BATCH_SNAPSHOT_PATHS=()
    _MOLE_TRASH_BATCH_SNAPSHOT_PARENTS=()
    _MOLE_TRASH_BATCH_SNAPSHOT_PARENT_IDS=()
    _MOLE_TRASH_BATCH_SNAPSHOT_TARGET_IDS=()

    while IFS= read -r file; do
        [[ -n "$file" && -e "$file" ]] || continue

        local validation_rc=0
        validate_path_for_deletion "$file" || validation_rc=$?
        mole_rc_timeout_or_signal "$validation_rc" && return "$validation_rc"
        if [[ $validation_rc -ne 0 ]]; then
            log_operation "${MOLE_CURRENT_COMMAND:-uninstall}" "SKIPPED" "$file" "${_MOLE_VALIDATION_REASON:-protected}"
            continue
        fi

        local system_protected_rc=0
        _uninstall_container_holds_system_protected_entry "$file" || system_protected_rc=$?
        mole_rc_signal "$system_protected_rc" && return "$system_protected_rc"
        if [[ $system_protected_rc -eq 0 ]]; then
            log_operation "${MOLE_CURRENT_COMMAND:-uninstall}" "SKIPPED" "$file" "system protected"
            _mole_record_uninstall_refusal "$file" "access-denied"
            continue
        fi

        # UUID containers cannot use the generic Trash batch: the metadata
        # must still name this bundle at the final move/remove boundary.
        local _MOLE_UNINSTALL_UUID_PATH="" _MOLE_UNINSTALL_UUID_OWNER=""
        if [[ "${file%/*}" == "$HOME/Library/Containers" &&
            "${file##*/}" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]; then
            local container_rc=0 container_identity="" container_absent=""
            mole_uninstall_uuid_container_owned "$file" "$bundle_id" || container_rc=$?
            mole_rc_timeout_or_signal "$container_rc" && return "$container_rc"
            if [[ $container_rc -ne 0 ]]; then
                _mole_report_unverified_delete "$file" "$mode" unknown
                continue
            fi
            container_identity=$(mole_deletion_identity "$file") || container_rc=$?
            mole_rc_timeout_or_signal "$container_rc" && return "$container_rc"
            if [[ $container_rc -ne 0 ]]; then
                _mole_report_unverified_delete "$file" "$mode" unknown
                continue
            fi
            _MOLE_UNINSTALL_UUID_PATH="$file"
            _MOLE_UNINSTALL_UUID_OWNER="$bundle_id"
            is_uninstall_dry_run || container_absent="$app_path"
            mole_delete "$file" "$use_sudo" "$container_identity" "" "$container_absent" || container_rc=$?
            mole_rc_timeout_or_signal "$container_rc" && return "$container_rc"
            [[ $container_rc -ne 0 ]] || count=$((count + 1))
            continue
        fi

        local launch_agent=false
        local launch_agent_identity=""
        local launch_agent_sha256=""
        local launch_absent_path=""
        case "${file%/*}" in
            "$HOME"/Library/LaunchAgents | /Library/LaunchAgents | /Library/LaunchDaemons | \
                "$HOME/Library/Application Support/"*/NativeMessagingHosts)
                launch_agent=true
                # A replacement app at the selected path is a new owner. The
                # original bundle has already moved before leftover removal.
                if [[ -n "$app_path" && (-e "$app_path" || -L "$app_path") ]] &&
                    ! is_uninstall_dry_run; then
                    _mole_report_unverified_delete "$file" "$mode" "unknown" \
                        "$MOLE_ERR_APP_REAPPEARED"
                    continue
                fi
                if ! is_uninstall_dry_run; then
                    launch_absent_path="$app_path"
                fi
                local identity_rc=0
                launch_agent_identity=$(mole_deletion_identity "$file") || identity_rc=$?
                mole_rc_timeout_or_signal "$identity_rc" && return "$identity_rc"
                if [[ $identity_rc -ne 0 ]]; then
                    _mole_report_unverified_delete "$file" "$mode" "unknown"
                    continue
                fi
                local hash_rc=0
                launch_agent_sha256=$(mole_file_sha256 "$file") || hash_rc=$?
                mole_rc_timeout_or_signal "$hash_rc" && return "$hash_rc"
                if [[ $hash_rc -ne 0 ]]; then
                    _mole_report_unverified_delete "$file" "$mode" "unknown"
                    continue
                fi
                local owner_rc=0
                if [[ "${file%/*}" == */NativeMessagingHosts ]]; then
                    mole_uninstall_native_manifest_owned "$file" "$app_path" || owner_rc=$?
                else
                    mole_uninstall_launch_agent_owned_by_app "$file" \
                        "$bundle_id" "$app_path" || owner_rc=$?
                fi
                mole_rc_timeout_or_signal "$owner_rc" && return "$owner_rc"
                if [[ $owner_rc -ne 0 ]]; then
                    _mole_report_unverified_delete "$file" "$mode" "unknown"
                    continue
                fi
                ;;
        esac

        if [[ "$use_sudo" == "true" ]] && is_uninstall_dry_run; then
            debug_log "[DRY RUN] Would sudo remove: $file"
            ((++count))
            continue
        fi

        # Agent ownership is checked immediately before its own sink. Do not
        # queue it behind unrelated Trash batch work after that check.
        if [[ "$launch_agent" == true ]]; then
            local delete_rc=0
            mole_delete "$file" "$use_sudo" "$launch_agent_identity" \
                "$launch_agent_sha256" "$launch_absent_path" || delete_rc=$?
            mole_rc_timeout_or_signal "$delete_rc" && return "$delete_rc"
            [[ $delete_rc -eq 0 ]] && count=$((count + 1))
            continue
        fi

        # Symlinks, sudo-required paths, app bundles, and TCC-managed app data
        # stay on the per-file mole_delete path. The latter targets bypass
        # third-party Trash tools and Finder inside _mole_move_to_trash.
        if [[ "$mode" == "trash" && "$use_sudo" != "true" && ! -L "$file" ]] &&
            ! _mole_path_requires_direct_trash "$file" &&
            ! is_uninstall_dry_run; then
            if _mole_snapshot_path_identity "$file"; then
                trash_batch+=("$file")
                _MOLE_TRASH_BATCH_SNAPSHOT_PATHS+=("$file")
                _MOLE_TRASH_BATCH_SNAPSHOT_PARENTS+=("$_MOLE_PATH_SNAPSHOT_PARENT")
                _MOLE_TRASH_BATCH_SNAPSHOT_PARENT_IDS+=("$_MOLE_PATH_SNAPSHOT_PARENT_ID")
                _MOLE_TRASH_BATCH_SNAPSHOT_TARGET_IDS+=("$_MOLE_PATH_SNAPSHOT_TARGET_ID")
            else
                debug_log "Skipped Trash batch path with unstable identity: $file"
                log_operation "${MOLE_CURRENT_COMMAND:-uninstall}" "SKIPPED" "$file" "path identity unavailable"
            fi
        else
            fallback_paths+=("$file")
        fi
    done <<< "$file_list"

    if [[ ${#trash_batch[@]} -gt 0 ]]; then
        local batch_rc=0
        _mole_move_to_trash_batch "${trash_batch[@]}" || batch_rc=$?
        if [[ $batch_rc -eq 0 && ${#_MOLE_TRASH_BATCH_MOVED_PATHS[@]} -eq 0 ]]; then
            # Test doubles and compatible older helpers report all-or-nothing
            # success without populating the optional moved-path ledger.
            _MOLE_TRASH_BATCH_MOVED_PATHS=("${trash_batch[@]}")
        fi
        local _bp _bsize
        if [[ ${#_MOLE_TRASH_BATCH_MOVED_PATHS[@]} -gt 0 ]]; then
            for _bp in "${_MOLE_TRASH_BATCH_MOVED_PATHS[@]}"; do
                _bsize="unknown"
                _mole_delete_log "trash" "$_bsize" "ok" "$_bp"
                log_operation "${MOLE_CURRENT_COMMAND:-uninstall}" "TRASHED" "$_bp" "batch"
                count=$((count + 1))
            done
        fi
        if [[ $batch_rc -ne 0 ]]; then
            # Do not hand paths whose identity changed to a second lexical sink.
            # A failed direct move leaves that item in place for manual review.
            debug_log "Trash batch stopped; unmoved paths were preserved"
        fi
        mole_rc_timeout_or_signal "$batch_rc" && return "$batch_rc"
    fi

    if [[ ${#fallback_paths[@]} -gt 0 ]]; then
        local fb
        for fb in "${fallback_paths[@]}"; do
            # mole_delete routes through Trash when MOLE_DELETE_MODE=trash
            # (uninstall default) and only uses safe_* permanent removal when
            # the caller explicitly selected permanent mode. See #723.
            local delete_rc=0
            mole_delete "$fb" "$use_sudo" || delete_rc=$?
            mole_rc_timeout_or_signal "$delete_rc" && return "$delete_rc"
            [[ $delete_rc -eq 0 ]] && count=$((count + 1))
        done
    fi

    echo "$count"
}

# Distinct installs can share one bundle id (Xcode.app and Xcode-beta.app are
# both com.apple.dt.Xcode). When a sibling install with the same bundle id
# stays on disk and is not part of the current selection, bundle-id-derived
# leftovers (caches, preferences, containers, launch services) still belong to
# the surviving install and must not be touched by this uninstall.
#
# Siblings under /Volumes/* count on purpose. Exact mirror clones never reach
# this check (the scan dedupe collapses same-basename rows and keeps the live
# path), so a /Volumes row here means a same-bundle app the scan considers a
# distinct install. Apps genuinely run from an external volume use the same
# $HOME bundle-id data, and skipping that data is the safe failure mode: worst
# case a few leftover files stay behind, versus deleting state a real install
# still uses.
# Reads apps_data and selected_apps from the caller's scope via dynamic
# scoping; both may be unset when batch.sh is exercised standalone in tests.
# Lowercase a bundle id for sibling comparison.
#
# Bundle ids are case-PRESERVING but not case-SENSITIVE for the paths a cask
# zap stanza and the name-derived cleanup actually touch: on a default APFS
# volume `~/Library/Preferences/com.Foo.Bar.plist` and `com.foo.bar.plist` are
# the same file. Comparing the ids literally therefore let a survivor whose id
# differs only in case slip the guard, and the uninstall then wiped the data
# both apps share.
#
# `mole_ascii_lowercase` rather than `${var,,}`: this repo still supports bash
# 3.2. It folds exactly the bytes `LC_ALL=C tr` did, without the fork that cost
# a few milliseconds per candidate in the sibling scans.
uninstall_normalize_bundle_id() {
    local normalized
    mole_ascii_lowercase normalized "$1"
    printf '%s' "$normalized"
}

_uninstall_sibling_ids_match() {
    [[ "$1" == "$2" || "$1" == "$2."* || "$2" == "$1."* ]]
}

_uninstall_sibling_name_into() {
    local _name="${2##*/}"
    _uninstall_strip_version_suffix_into _name "${_name%.[aA][pP][pP]}"
    mole_ascii_lowercase "$1" "$_name"
}

# The scanner claims dot-continuation IDs and channel-stripped app names.
# Any independent installed bundle matching either form can still own those
# rows. This is a retention predicate, never permission to claim new data.
# Ordinary id/name matching stays fork-free. JetBrains pairs additionally
# inspect their exact selectors under the caller's discovery deadline.
uninstall_bundles_share_remnants() {
    local selected_id="$1" other_id="$2" selected_path="$3" other_path="$4"
    local selected_lower other_lower
    mole_ascii_lowercase selected_lower "$selected_id"
    mole_ascii_lowercase other_lower "$other_id"
    if _uninstall_sibling_ids_match "$selected_lower" "$other_lower"; then
        return 0
    fi
    if [[ "$selected_lower" == com.jetbrains.* && "$other_lower" == com.jetbrains.* ]]; then
        local selected_selector="" other_selector="" selector_rc=0
        if [[ "$selected_path" == "${_MOLE_UNINSTALL_SELECTOR_APP:-}" ]]; then
            selected_selector="${_MOLE_UNINSTALL_SELECTED_SELECTOR:-}"
        else
            selected_selector=$(mole_uninstall_jetbrains_selector "$selected_path" "$selected_id") || selector_rc=$?
        fi
        mole_rc_signal "$selector_rc" && return "$selector_rc"
        # Without a selected selector no selector-derived paths were claimed.
        # Once claimed, an unreadable survivor cannot prove exclusive ownership.
        if [[ $selector_rc -eq 0 && -n "$selected_selector" ]]; then
            selector_rc=0
            other_selector=$(mole_uninstall_jetbrains_selector "$other_path" "$other_id") || selector_rc=$?
            mole_rc_signal "$selector_rc" && return "$selector_rc"
            [[ $selector_rc -eq 0 ]] || return 0
            [[ "$selected_selector" != "$other_selector" ]] || return 0
        fi
    fi
    local selected_name other_name
    _uninstall_sibling_name_into selected_name "$selected_path"
    _uninstall_sibling_name_into other_name "$other_path"
    [[ ${#selected_name} -ge 2 && ${#other_name} -ge 2 ]] || return 1
    [[ "$selected_name" == "$other_name" ]]
}

# A preview-time inventory cannot authorize bundle-id teardown: an app may be
# mounted, installed, or copied into place while the confirmation screen is
# open. This bounded scan is deliberately stricter than UI discovery. Every
# root must complete, and every candidate bundle id must be readable, before
# absence is trusted.
_MOLE_UNINSTALL_LIVE_APP_ROOTS=(
    "/Applications"
    "$HOME/Applications"
    "/System/Applications"
    "/Library/Input Methods"
    "$HOME/Library/Input Methods"
    "$HOME/Library/Application Support/Setapp/Applications"
    "$HOME/Library/Containers/io.playcover.PlayCover/Applications"
    "/opt/homebrew/Caskroom"
    "/usr/local/Caskroom"
)
_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT="/Volumes"

# A same-bundle scan that ran but could not read every path. Distinct from both
# success and failure on purpose: the listing it produced is real, so it can
# still prove a sibling exists, but it can never prove one does not. Callers
# must treat it as "a sibling may be there" and narrow the plan accordingly.
# 3 is safe to add to the 0/1/124/128+ set these scans already speak.
readonly MOLE_UNINSTALL_SCAN_PARTIAL=3

# The first path a partial same-bundle scan could not read, so the preview can
# name it instead of saying "some paths". One per app; reset by the caller.
_MOLE_UNINSTALL_SCAN_UNREADABLE=""

# Prints the path from the first "find: <path>: Permission denied" (or
# "Operation not permitted") line of a find error file, ignoring the
# timeout-backend preamble. Returns 1 when no such line exists.
_uninstall_first_unreadable_path() {
    local error_file="$1" line="" path=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            'find: '*': Permission denied')
                path="${line#find: }"
                path="${path%: Permission denied}"
                ;;
            'find: '*': Operation not permitted')
                path="${line#find: }"
                path="${path%: Operation not permitted}"
                ;;
            *) continue ;;
        esac
        [[ -n "$path" ]] || continue
        printf '%s\n' "$path"
        return 0
    done < "$error_file"
    return 1
}

_uninstall_materialize_complete_find0() {
    local output_file="$1"
    local deadline_seconds="$2"
    shift 2

    : > "$output_file" || return 1
    local scan_timeout=""
    local scan_rc=0
    scan_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
        "$deadline_seconds") || scan_rc=$?
    if [[ $scan_rc -eq 0 ]]; then
        # Keep find's stderr. It is the only way to tell "could not read one
        # path" apart from "did not run": find exits 1 for an unreadable
        # subdirectory even though it traversed and printed everything else,
        # and macOS 26 hands out that error routinely under TCC. Discarding it
        # made every such run look like a dead scan, which aborted the whole
        # uninstall over a directory that had nothing to do with the app
        # (#1339, #1340).
        local scan_errors=""
        scan_errors=$(create_temp_file) || return 2
        run_with_timeout "$scan_timeout" "$FIND_BSD" "$@" -print0 \
            < /dev/null > "$output_file" 2> "$scan_errors" || scan_rc=$?
        if [[ "${MO_DEBUG:-0}" == "1" && $scan_rc -ne 0 ]]; then
            local scan_error_detail=""
            # Timeout-backend startup messages precede find's actual error.
            # Keep the first cause line instead of reporting that preamble.
            while IFS= read -r scan_error_detail || [[ -n "$scan_error_detail" ]]; do
                case "$scan_error_detail" in
                    '[TIMEOUT] Perl fallback, '* | '[TIMEOUT] Running with '* | '[TIMEOUT] Shell fallback, '*)
                        scan_error_detail=""
                        continue
                        ;;
                esac
                [[ -z "$scan_error_detail" ]] || break
            done < "$scan_errors"
            # A caller that passes several start points names them as one.
            debug_log "Sibling application listing failed (exit $scan_rc): $(mole_terminal_safe_text "${_mole_find0_label:-$1}"): $(mole_terminal_safe_text "${scan_error_detail:0:512}")"
        fi
        if [[ $scan_rc -eq 1 && -s "$scan_errors" ]]; then
            # Partial view: the listing is real but not exhaustive, so it can
            # support "something is there" and never "nothing is there".
            scan_rc="$MOLE_UNINSTALL_SCAN_PARTIAL"
            if [[ -z "$_MOLE_UNINSTALL_SCAN_UNREADABLE" ]]; then
                _MOLE_UNINSTALL_SCAN_UNREADABLE=$(_uninstall_first_unreadable_path "$scan_errors") || true
            fi
        fi
        rm -f -- "$scan_errors" 2> /dev/null || true # SAFE: exact tracked temp file created above
    fi
    if [[ $scan_rc -ne 0 && $scan_rc -ne $MOLE_UNINSTALL_SCAN_PARTIAL ]]; then
        : > "$output_file" || true
        return "$scan_rc"
    fi
    return "$scan_rc"
}

_uninstall_live_candidate_is_nested_app() {
    local root="$1"
    local candidate="$2"
    [[ "$candidate" == "$root" ]] && return 1
    local relative="${candidate#"$root"/}"
    [[ "$relative" != "$candidate" ]] || return 0
    local parent="${relative%/*}"
    [[ "$parent" != "$relative" ]] || return 1

    local component
    while [[ -n "$parent" && "$parent" != "." ]]; do
        component="${parent%%/*}"
        [[ "$component" == *.[aA][pP][pP] ]] && return 0
        [[ "$parent" == */* ]] || break
        parent="${parent#*/}"
    done
    return 1
}

# The most recent complete sibling scan. The fingerprint is a newline-separated,
# sorted set of base64(path):app-identity:Info.plist-identity records. Paths stay
# separately available so the preview can prove that every live sibling was
# represented in the inventory used to build its deletion plan.
_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
_MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()

_uninstall_insert_sorted_live_record() {
    local record="$1"
    local -a inserted=()
    local item
    local did_insert=false

    # shellcheck disable=SC2154 # live_records is provided by the caller via dynamic scope.
    for item in "${live_records[@]+"${live_records[@]}"}"; do
        [[ "$item" == "$record" ]] && return 0
        if [[ "$did_insert" == false && "$record" < "$item" ]]; then
            inserted+=("$record")
            did_insert=true
        fi
        inserted+=("$item")
    done
    [[ "$did_insert" == false ]] && inserted+=("$record")
    live_records=("${inserted[@]}")
}

_uninstall_live_sibling_path_is_duplicate() {
    local candidate="$1"
    local existing
    # shellcheck disable=SC2154 # live_paths is provided by the caller via dynamic scope.
    for existing in "${live_paths[@]+"${live_paths[@]}"}"; do
        [[ "$candidate" == "$existing" ]] && return 0
        if [[ (-e "$candidate" || -L "$candidate") &&
            (-e "$existing" || -L "$existing") &&
            "$candidate" -ef "$existing" ]]; then
            return 0
        fi
    done
    return 1
}

_uninstall_live_sibling_record() {
    local app="$1"
    local info="$2"
    local deadline_seconds="$3"
    local identity_timeout=""
    local identity_rc=0
    identity_timeout=$(_mole_timeout_with_deadline \
        "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$deadline_seconds") || identity_rc=$?

    local app_identity=""
    local info_identity=""
    if [[ $identity_rc -eq 0 ]]; then
        app_identity=$(run_with_timeout "$identity_timeout" "$STAT_BSD" \
            -f%d:%i:%m "$app" 2> /dev/null) || identity_rc=$?
    fi
    if [[ $identity_rc -eq 0 ]]; then
        identity_timeout=$(_mole_timeout_with_deadline \
            "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$deadline_seconds") || identity_rc=$?
    fi
    if [[ $identity_rc -eq 0 ]]; then
        info_identity=$(run_with_timeout "$identity_timeout" "$STAT_BSD" \
            -f%d:%i:%m "$info" 2> /dev/null) || identity_rc=$?
    fi
    [[ $identity_rc -eq 0 ]] || return "$identity_rc"
    [[ "$app_identity" =~ ^[0-9]+:[0-9]+:[0-9]+$ ]] || return 2
    [[ "$info_identity" =~ ^[0-9]+:[0-9]+:[0-9]+$ ]] || return 2

    local encoded_path=""
    encoded_path=$(printf '%s' "$app" | base64 | tr -d '\n') || return 2
    printf '%s:%s:%s\n' "$encoded_path" "$app_identity" "$info_identity"
}

_uninstall_materialize_complete_pkg_apps() {
    local output_file="$1"
    local deadline_seconds="$2"
    : > "$output_file" || return 2
    declare -f pkg_receipt_nonstandard_app_paths > /dev/null 2>&1 || return 2

    local remaining=""
    local remaining_rc=0
    remaining=$(_mole_timeout_with_deadline \
        "$MOLE_TIMEOUT_DISK_VERIFY_SEC" "$deadline_seconds") || remaining_rc=$?
    [[ $remaining_rc -eq 0 ]] || return "$remaining_rc"

    # Allow the on-disk receipt cache (#1383). A cold walk of every non-Apple
    # package on an Xcode machine can burn the whole discovery budget. A
    # complete caller only accepts a cache keyed by the receipt list plus each
    # receipt plist's mtime, so an install, upgrade or reinstall invalidates
    # it; only a scan that read every receipt is written, and it keeps every
    # receipt-owned .app path, present or not. A stale miss is still fail-closed:
    # timeout/incomplete paths degrade to MOLE_UNINSTALL_SCAN_PARTIAL and
    # narrow the plan rather than deleting shared leftovers.
    local producer_rc=0
    MOLE_PKG_RECEIPT_LIST_TIMEOUT="$remaining" \
        MOLE_PKG_RECEIPT_SCAN_TIMEOUT="$remaining" \
        pkg_receipt_nonstandard_app_paths \
        --require-complete > "$output_file" || producer_rc=$?
    if [[ $producer_rc -ne 0 ]]; then
        : > "$output_file" || true
        return "$producer_rc"
    fi
    return 0
}

# Sets _UNINSTALL_INFO_PLIST_REPLY instead of printing, so a scan over every
# installed app resolves each plist without a subshell.
_UNINSTALL_INFO_PLIST_REPLY=""
_uninstall_resolve_candidate_info_plist() {
    local app="$1"
    local info="$app/Contents/Info.plist"
    _UNINSTALL_INFO_PLIST_REPLY=""
    # PlayCover bundles are flat, with the plist at the bundle root (#1715).
    mole_is_playcover_app "$app" && info="$app/Info.plist"
    if [[ -f "$info" ]]; then
        _UNINSTALL_INFO_PLIST_REPLY="$info"
        return 0
    fi
    # iOS and iPadOS apps installed on Apple Silicon have no Contents/ at
    # all: the real plist sits at Wrapper/<name>.app/Info.plist (#1339).
    local wrapped=""
    for wrapped in "$app"/Wrapper/*.[aA][pP][pP]/Info.plist; do
        if [[ -f "$wrapped" ]]; then
            _UNINSTALL_INFO_PLIST_REPLY="$wrapped"
            return 0
        fi
    done
    return 1
}

_uninstall_collect_live_sibling_candidate() {
    local app="$1"
    local selected_path="$2"
    local bundle_id_lower="$3"
    local deadline_seconds="$4"
    local missing_info_is_unknown="$5"
    local pre_bundle="${6:-}"

    _uninstall_live_candidate_is_selected "$app" "$selected_path" && return 1
    local info=""
    if ! _uninstall_resolve_candidate_info_plist "$app"; then
        if [[ "$missing_info_is_unknown" == true ]]; then
            debug_log "Sibling receipt app has no verifiable Info.plist: $(mole_terminal_safe_text "$app")"
            return 2
        fi
        return 1
    fi
    info="$_UNINSTALL_INFO_PLIST_REPLY"

    local plist_timeout=""
    local plist_rc=0
    local app_bundle="$pre_bundle"
    if [[ -z "$app_bundle" ]]; then
        plist_timeout=$(_mole_timeout_with_deadline \
            "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$deadline_seconds") || plist_rc=$?
        if [[ $plist_rc -eq 0 ]]; then
            app_bundle=$(run_with_timeout "$plist_timeout" plutil \
                -extract CFBundleIdentifier raw "$info" \
                2> /dev/null) || plist_rc=$?
        fi
    fi
    if [[ $plist_rc -ne 0 || -z "$app_bundle" ]]; then
        if mole_rc_timeout_or_signal "$plist_rc"; then
            debug_log "Sibling bundle ID probe incomplete (exit $plist_rc): $(mole_terminal_safe_text "$info")"
            return "$plist_rc"
        fi
        # A plist that parses and simply carries no CFBundleIdentifier is a
        # complete answer, not a failed probe: vendor uninstallers and Steam
        # launchers ship bundles like that, and one with no id cannot share an
        # id with the target. Ask plutil whether the file parsed rather than
        # reading its exit code, which is 1 for a missing key, a corrupt file,
        # and an unreadable file alike (measured), or its message, which is
        # prose. Only a file that will not parse stays unknown.
        local lint_rc=0
        local lint_timeout=""
        local lint_budget_rc=0
        lint_timeout=$(_mole_timeout_with_deadline \
            "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$deadline_seconds") || lint_budget_rc=$?
        if [[ $lint_budget_rc -eq 0 ]]; then
            run_with_timeout "$lint_timeout" plutil -lint "$info" \
                > /dev/null 2>&1 || lint_rc=$?
            if mole_rc_timeout_or_signal "$lint_rc"; then
                debug_log "Sibling plist validation incomplete (exit $lint_rc): $(mole_terminal_safe_text "$info")"
                return "$lint_rc"
            fi
            [[ $lint_rc -eq 0 ]] && return 1
            debug_log "Sibling plist cannot be validated (exit $lint_rc): $(mole_terminal_safe_text "$info")"
        else
            debug_log "Sibling plist validation budget exhausted (exit $lint_budget_rc): $(mole_terminal_safe_text "$info")"
        fi
        return 2
    fi
    local family_rc=0
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="$deadline_seconds"
    uninstall_bundles_share_remnants "$bundle_id_lower" "$app_bundle" "$selected_path" "$app" || family_rc=$?
    [[ $family_rc -eq 0 ]] || return "$family_rc"
    _uninstall_live_sibling_path_is_duplicate "$app" && return 1

    local live_record=""
    local record_rc=0
    live_record=$(_uninstall_live_sibling_record \
        "$app" "$info" "$deadline_seconds") || record_rc=$?
    if [[ $record_rc -ne 0 ]]; then
        debug_log "Sibling identity snapshot failed (exit $record_rc): $(mole_terminal_safe_text "$app")"
        return "$record_rc"
    fi
    # shellcheck disable=SC2154 # live_paths/live_records are caller-owned snapshot arrays.
    live_paths+=("$app")
    _uninstall_insert_sorted_live_record "$live_record"
    return 0
}

# Return 0 only for a network share whose server is gone: the mount table
# lists the entry as smbfs, nfs, afpfs or webdav, and a bounded lstat of its
# mount point fails with ENOENT. A share that is slow, reconnecting, or fails
# with any other error stays in scope, and signals propagate.
_uninstall_volume_is_unreachable_share() {
    local entry="$1"
    local network_mounts="$2"
    local deadline_seconds="$3"
    local fs_type listed=false
    [[ -n "$network_mounts" ]] || return 1
    for fs_type in smbfs nfs afpfs webdav; do
        if [[ "$network_mounts" == *" on $entry ($fs_type,"* || "$network_mounts" == *" on $entry ($fs_type)"* ]]; then
            listed=true
            break
        fi
    done
    [[ "$listed" == true ]] || return 1
    local probe_timeout="" probe_rc=0
    probe_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" "$deadline_seconds") || return 1
    # shellcheck disable=SC2016 # Perl expands $ARGV and $! itself.
    run_with_timeout "$probe_timeout" /usr/bin/perl -e \
        'lstat($ARGV[0]) and exit 1; exit($!{ENOENT} ? 0 : 1)' "$entry" \
        < /dev/null > /dev/null 2>&1 || probe_rc=$?
    [[ $probe_rc -ge 128 ]] && return "$probe_rc"
    [[ $probe_rc -eq 0 ]]
}

# A folder under /Volumes that sits on the same device as /Volumes itself is
# not a mount point, so no disk is attached there (Time Machine leaves root
# 0111 "Backups of <Mac>" folders behind after network backups, #1735). When
# it is also unreadable it is left out instead of making the scan incomplete;
# an unreadable mounted volume still does. Unknown metadata keeps the entry.
_uninstall_volume_is_unmounted_unreadable_folder() {
    local entry="$1"
    local deadline_seconds="$2"
    [[ -d "$entry" && ! -L "$entry" ]] || return 1
    [[ ! -r "$entry" || ! -x "$entry" ]] || return 1
    local probe_timeout="" devices="" probe_rc=0
    probe_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" "$deadline_seconds") || return 1
    devices=$(run_with_timeout "$probe_timeout" "$STAT_BSD" -f '%d' \
        "$entry" "$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT" < /dev/null 2> /dev/null) || probe_rc=$?
    [[ $probe_rc -ge 128 ]] && return "$probe_rc"
    [[ $probe_rc -eq 0 && "$devices" == *$'\n'* ]] || return 1
    local entry_device="${devices%%$'\n'*}"
    local root_device="${devices#*$'\n'}"
    [[ "$entry_device" =~ ^[0-9]+$ && "$entry_device" == "$root_device" ]]
}

# Read APFS volume roles once when an unreadable mounted volume is seen.
# Uses /usr/sbin/diskutil directly so DiskArbitration metadata stays readable
# without Full Disk Access; errors leave the output empty (fail-closed) while
# preserving signal exit codes.
_uninstall_apfs_volume_list() {
    local deadline_seconds="$1"
    local probe_timeout="" probe_rc=0
    probe_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" "$deadline_seconds") || return $?
    local output=""
    output=$(run_with_timeout "$probe_timeout" /usr/sbin/diskutil apfs list < /dev/null 2> /dev/null) || probe_rc=$?
    [[ $probe_rc -ge 128 ]] && return "$probe_rc"
    [[ $probe_rc -eq 0 ]] || return 1
    printf '%s\n' "$output"
}

# An unreadable mounted APFS volume with role Backup is a Time Machine
# destination (#2527): TCC blocks directory listings without Full Disk Access,
# and Backup-role volumes hold snapshots rather than live installed apps.
# Only an exact Mount Point match under a (Backup) volume block is skipped;
# any other role, Snapshot Mount Point, or unknown output stays in scope.
_uninstall_volume_is_apfs_backup() {
    local entry="$1"
    local apfs_list="$2"
    [[ -n "$entry" && -n "$apfs_list" ]] || return 1
    [[ -d "$entry" && ! -L "$entry" ]] || return 1
    [[ ! -r "$entry" || ! -x "$entry" ]] || return 1
    local target="$entry"
    while [[ "$target" != "/" && "$target" == */ ]]; do
        target="${target%/}"
    done
    MOLE_APFS_TARGET_MP="$target" /usr/bin/awk '
        BEGIN { target = ENVIRON["MOLE_APFS_TARGET_MP"] }
        /APFS Volume Disk \(Role\):/ {
            is_backup = ($0 ~ /\(Backup\)[[:space:]]*$/)
            next
        }
        /^\+-- Container / {
            is_backup = 0
            next
        }
        /Snapshot Mount Point:/ {
            next
        }
        /Mount Point:[[:space:]]+/ {
            mp = $0
            sub(/^.*Mount Point:[[:space:]]+/, "", mp)
            sub(/[[:space:]]+$/, "", mp)
            if (is_backup && mp == target) {
                found = 1
                exit 0
            }
        }
        END { exit (found ? 0 : 1) }
    ' <<< "$apfs_list"
}

# _batch_scan_app_details owns these search keys. The live scanner never
# reads them, including the checks before and after moving an app.
_uninstall_index_preview_candidate() {
    local id name
    mole_ascii_lowercase id "$2"
    _uninstall_sibling_name_into name "$1"
    _preview_paths+=("$1")
    _preview_ids+=("$id")
    _preview_names+=("$name")
    _preview_receipts+=("$3")
}

_uninstall_preview_has_other_install() {
    local bundle_id="$1" selected_path="$2"
    # shellcheck disable=SC2154 # selected_apps belongs to batch_uninstall_applications.
    if [[ ${#selected_apps[@]} -le 1 ]] || ! mole_is_reverse_dns_bundle_id "$bundle_id"; then
        uninstall_live_bundle_has_other_install "$bundle_id" "$selected_path"
        return $?
    fi
    if [[ "$_preview_ready" != true ]]; then
        _preview_paths=() _preview_ids=() _preview_names=() _preview_receipts=()
        uninstall_live_bundle_has_other_install "$bundle_id" "$selected_path" preview
        return $?
    fi

    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
    _MOLE_UNINSTALL_SCAN_UNREADABLE=""
    local deadline=$((SECONDS + (2 * MOLE_TIMEOUT_DISK_VERIFY_SEC)))
    local id name other_id i rc
    local -a live_records=() live_paths=()
    mole_ascii_lowercase id "$bundle_id"
    _uninstall_sibling_name_into name "$selected_path"
    for ((i = 0; i < ${#_preview_paths[@]}; i++)); do
        other_id="${_preview_ids[i]}"
        # Keep every possible uninstall_bundles_share_remnants match,
        # including JetBrains pairs and candidates with missing IDs.
        if [[ -n "$other_id" && "$name" != "${_preview_names[i]}" &&
            ! ("$id" == com.jetbrains.* && "$other_id" == com.jetbrains.*) ]] &&
            ! _uninstall_sibling_ids_match "$id" "$other_id"; then
            continue
        fi
        rc=0
        _uninstall_collect_live_sibling_candidate "${_preview_paths[i]}" "$selected_path" \
            "$id" "$deadline" "${_preview_receipts[i]}" || rc=$?
        if [[ $rc -gt 1 ]]; then
            _preview_ready=false
            mole_rc_timeout "$rc" && return "$MOLE_UNINSTALL_SCAN_PARTIAL"
            [[ $rc -ge 128 ]] && return "$rc"
            return 2
        fi
    done
    [[ ${#live_paths[@]} -gt 0 ]] || return 1
    local IFS=$'\n'
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT="${live_records[*]}"
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=("${live_paths[@]}")
}

# Return 0 for one or more other live installs, 1 only for a complete
# proof of absence, 2 for incomplete/unknown state, and preserve signals.
# A deadline timeout degrades to MOLE_UNINSTALL_SCAN_PARTIAL: out of budget
# means the scan is incomplete, not that the user cancelled, and machine-wide
# work such as receipt enumeration can outlive the budget on a healthy Mac
# (#1340). A successful scan always refreshes the fingerprint globals.
uninstall_live_bundle_has_other_install() {
    local scan_mode="${3:-live}"
    local bundle_id="$1"
    local selected_path="$2"
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
    _MOLE_UNINSTALL_SCAN_UNREADABLE=""
    mole_is_reverse_dns_bundle_id "$bundle_id" || return 1

    local deadline_seconds=$((SECONDS + (2 * MOLE_TIMEOUT_DISK_VERIFY_SEC)))
    local bundle_id_lower
    bundle_id_lower=$(uninstall_normalize_bundle_id "$bundle_id")
    local scan_indeterminate=false
    local scan_file=""
    scan_file=$(create_temp_file) || return 2
    local pkg_paths_file=""
    pkg_paths_file=$(create_temp_file) || {
        rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return 2
    }

    local pkg_scan_rc=0
    _uninstall_materialize_complete_pkg_apps "$pkg_paths_file" \
        "$deadline_seconds" || pkg_scan_rc=$?
    if mole_rc_timeout "$pkg_scan_rc"; then
        debug_log "Sibling package receipt scan timed out (exit $pkg_scan_rc)"
        # Receipt enumeration walks every pkgutil receipt on the machine, and
        # a single vendor receipt can hold tens of thousands of paths, so it
        # can outlive the budget on a healthy Mac (#1340). That is the same
        # doubt as an unreadable path: the receipts we did not reach may name
        # a sibling, so carry the doubt forward instead of ending the run.
        scan_indeterminate=true
    elif [[ $pkg_scan_rc -ne 0 ]]; then
        debug_log "Sibling package receipt scan failed (exit $pkg_scan_rc)"
        rm -f -- "$scan_file" "$pkg_paths_file" 2> /dev/null || true # SAFE: exact tracked temp files created above
        [[ $pkg_scan_rc -ge 128 ]] && return "$pkg_scan_rc"
        return 2
    fi

    local -a live_roots=()
    local configured_root
    for configured_root in "${_MOLE_UNINSTALL_LIVE_APP_ROOTS[@]+"${_MOLE_UNINSTALL_LIVE_APP_ROOTS[@]}"}"; do
        live_roots+=("$configured_root")
    done
    if [[ -d "$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT" ]]; then
        local volume_roots_file=""
        volume_roots_file=$(create_temp_file) || {
            rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return 2
        }
        local volume_scan_rc=0
        local snapshot_root="$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT/com.apple.TimeMachine.localsnapshots"
        local skip_snapshot_root=false
        if [[ -d "$snapshot_root" && ! -L "$snapshot_root" && ! -L "$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT" ]]; then
            # Only exclude Apple's internal snapshot namespace, not a mounted
            # disk with the same name. Unknown metadata keeps the normal scan.
            local snapshot_metadata="" snapshot_rc=0 metadata_timeout
            metadata_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" "$deadline_seconds") || snapshot_rc=$?
            if [[ $snapshot_rc -eq 0 ]]; then
                snapshot_metadata=$(run_with_timeout "$metadata_timeout" "$STAT_BSD" -f '%u:%d' \
                    "$snapshot_root" "$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT" < /dev/null 2> /dev/null) || snapshot_rc=$?
            fi
            if [[ $snapshot_rc -ge 128 ]]; then
                rm -f -- "$volume_roots_file" "$scan_file" "$pkg_paths_file" 2> /dev/null || true # SAFE: exact tracked temp files created above
                return "$snapshot_rc"
            fi
            if [[ $snapshot_rc -eq 0 && "$snapshot_metadata" == *$'\n'* ]]; then
                local snapshot_identity="${snapshot_metadata%%$'\n'*}"
                local volume_identity="${snapshot_metadata#*$'\n'}"
                if [[ "$snapshot_identity" == 0:* && "$volume_identity" == "$snapshot_identity" &&
                    "${snapshot_identity#0:}" =~ ^[0-9]+$ ]]; then
                    skip_snapshot_root=true
                fi
            fi
        fi
        # A network share whose server is gone stays in the mount table, but
        # its mount point reports "No such file or directory", and find fails
        # on it before -prune is evaluated. Nothing on an unreachable share can
        # be a live install, so it is left out; any other unreadable volume
        # still makes the scan incomplete. An unknown mount table excludes
        # nothing.
        local network_mounts="" mount_rc=0 mount_timeout
        mount_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" "$deadline_seconds") || mount_rc=$?
        if [[ $mount_rc -eq 0 ]]; then
            network_mounts=$(run_with_timeout "$mount_timeout" /sbin/mount -t smbfs,nfs,afpfs,webdav \
                < /dev/null 2> /dev/null) || mount_rc=$?
        fi
        if [[ $mount_rc -ge 128 ]]; then
            rm -f -- "$volume_roots_file" "$scan_file" "$pkg_paths_file" 2> /dev/null || true # SAFE: exact tracked temp files created above
            return "$mount_rc"
        fi
        [[ $mount_rc -eq 0 ]] || network_mounts=""
        # Scan each volume one level down: the same depth-two candidates as a
        # single two-level walk of the volumes root, without its excluded
        # entries ever being visited.
        local -a volume_starts=()
        local volume_entry restore_glob_options="" share_rc=0
        local apfs_list_loaded=false
        local apfs_list=""
        if [[ ! -r "$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT" || ! -x "$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT" ]]; then
            # An empty glob here would read as "no volumes" and prove absence.
            debug_log "Sibling volumes root cannot be listed: $(mole_terminal_safe_text "$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT")"
            scan_indeterminate=true
        else
            restore_glob_options=$(shopt -p dotglob nullglob || true)
            shopt -s dotglob nullglob
            for volume_entry in "$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT"/*; do
                if [[ "$skip_snapshot_root" == true && "$volume_entry" == "$snapshot_root" ]]; then
                    continue
                fi
                share_rc=0
                _uninstall_volume_is_unreachable_share "$volume_entry" "$network_mounts" \
                    "$deadline_seconds" || share_rc=$?
                if [[ $share_rc -eq 0 ]]; then
                    debug_log "Skipping unreachable network share: $(mole_terminal_safe_text "$volume_entry")"
                    continue
                elif [[ $share_rc -ge 128 ]]; then
                    eval "$restore_glob_options"
                    rm -f -- "$volume_roots_file" "$scan_file" "$pkg_paths_file" 2> /dev/null || true # SAFE: exact tracked temp files created above
                    return "$share_rc"
                fi
                share_rc=0
                _uninstall_volume_is_unmounted_unreadable_folder "$volume_entry" \
                    "$deadline_seconds" || share_rc=$?
                if [[ $share_rc -eq 0 ]]; then
                    debug_log "Skipping unreadable folder that is not a mounted volume: $(mole_terminal_safe_text "$volume_entry")"
                    continue
                elif [[ $share_rc -ge 128 ]]; then
                    eval "$restore_glob_options"
                    rm -f -- "$volume_roots_file" "$scan_file" "$pkg_paths_file" 2> /dev/null || true # SAFE: exact tracked temp files created above
                    return "$share_rc"
                fi
                if [[ -d "$volume_entry" && ! -L "$volume_entry" && (! -r "$volume_entry" || ! -x "$volume_entry") ]]; then
                    if [[ "$apfs_list_loaded" == false ]]; then
                        apfs_list_loaded=true
                        local apfs_rc=0
                        apfs_list=$(_uninstall_apfs_volume_list "$deadline_seconds") || apfs_rc=$?
                        if [[ $apfs_rc -ge 128 ]]; then
                            eval "$restore_glob_options"
                            rm -f -- "$volume_roots_file" "$scan_file" "$pkg_paths_file" 2> /dev/null || true # SAFE: exact tracked temp files created above
                            return "$apfs_rc"
                        fi
                        [[ $apfs_rc -eq 0 ]] || apfs_list=""
                    fi
                    if _uninstall_volume_is_apfs_backup "$volume_entry" "$apfs_list"; then
                        debug_log "Skipping unreadable APFS Backup volume: $(mole_terminal_safe_text "$volume_entry")"
                        continue
                    fi
                fi
                volume_starts+=("$volume_entry")
            done
            eval "$restore_glob_options"
        fi
        if [[ ${#volume_starts[@]} -gt 0 ]]; then
            local _mole_find0_label="$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT"
            _uninstall_materialize_complete_find0 "$volume_roots_file" \
                "$deadline_seconds" "${volume_starts[@]}" \
                -mindepth 1 -maxdepth 1 \
                \( \
                \( -type d -name Applications \) -o \
                \( \( -type d -o -type l \) -iname '*.app' \) \
                \) || volume_scan_rc=$?
        fi
        if [[ $volume_scan_rc -eq $MOLE_UNINSTALL_SCAN_PARTIAL ]] || mole_rc_timeout "$volume_scan_rc"; then
            debug_log "Sibling volume discovery incomplete (exit $volume_scan_rc)"
            # Some volume was unreadable, or the budget ran out before every
            # volume was listed. Keep the roots we did see and carry the
            # doubt forward: absence can no longer be proven from here.
            scan_indeterminate=true
        elif [[ $volume_scan_rc -ne 0 ]]; then
            debug_log "Sibling volume discovery failed (exit $volume_scan_rc)"
            rm -f -- "$volume_roots_file" "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp files created above
            [[ $volume_scan_rc -ge 128 ]] && return "$volume_scan_rc"
            return 2
        fi
        local volume_root
        while IFS= read -r -d '' volume_root; do
            local volume_relative="${volume_root#"$_MOLE_UNINSTALL_LIVE_VOLUMES_ROOT"/}"
            [[ "$volume_relative" != "$volume_root" && "$volume_relative" == */* ]] || continue
            live_roots+=("$volume_root")
        done < "$volume_roots_file"
        rm -f -- "$volume_roots_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    fi

    # A partial receipt or volume scan already rules out reuse. Avoid
    # building an index we would discard for every selected app.
    [[ "$scan_indeterminate" == true ]] && scan_mode=live
    local root app
    local -a live_records=()
    local -a live_paths=()
    local result=1
    for root in "${live_roots[@]+"${live_roots[@]}"}"; do
        # Default find does not traverse a symlink used as its starting root.
        # An empty listing there cannot prove that no sibling app survives.
        if [[ -L "$root" ]]; then
            debug_log "Sibling application root is a symlink; installation state is unknown: $(mole_terminal_safe_text "$root")"
            result=2
            break
        fi
        [[ -e "$root" ]] || continue
        if [[ ! -d "$root" || ! -r "$root" ]]; then
            debug_log "Sibling application root is not a readable directory: $(mole_terminal_safe_text "$root")"
            result=2
            break
        fi
        # Match the inventory's bounded app-root traversal. Receipt-backed
        # non-standard paths are supplied separately as exact candidates.
        local scan_rc=0
        _uninstall_materialize_complete_find0 "$scan_file" \
            "$deadline_seconds" "$root" -maxdepth 3 \
            \( -type d -name '.*' ! -iname '*.app' ! -path "$root" -prune \) -o \
            \( \( -type d -o -type l \) -iname '*.app' -prune \) || scan_rc=$?
        if [[ $scan_rc -eq $MOLE_UNINSTALL_SCAN_PARTIAL ]]; then
            debug_log "Sibling application root scan incomplete (exit $scan_rc): $(mole_terminal_safe_text "$root")"
            # Unreadable subpaths under an app root. The apps this listing did
            # find are still real, so keep going and let the doubt decide the
            # verdict at the end rather than discarding the whole scan.
            scan_indeterminate=true
            scan_mode=live
        elif [[ $scan_rc -ne 0 ]]; then
            debug_log "Sibling application root scan failed (exit $scan_rc): $(mole_terminal_safe_text "$root")"
            mole_rc_timeout_or_signal "$scan_rc" && result=$scan_rc || result=2
            break
        fi

        local -a _sib_apps=() _sib_infos=() _sib_bundles=() _sib_app_slot=()
        while IFS= read -r -d '' app; do
            # Nested helpers belong to their containing app, not a distinct
            # installation root.
            _uninstall_live_candidate_is_nested_app "$root" "$app" && continue
            # The first selection can itself be a sibling of a later app.
            # The collector still excludes the current selection.
            [[ "$scan_mode" != preview ]] && _uninstall_live_candidate_is_selected "$app" "$selected_path" && continue
            local cand_idx=${#_sib_apps[@]}
            _sib_apps+=("$app")
            _sib_bundles+=("")
            local info=""
            if _uninstall_resolve_candidate_info_plist "$app"; then
                info="$_UNINSTALL_INFO_PLIST_REPLY"
                _sib_infos+=("$info")
                _sib_app_slot+=("$cand_idx")
            fi
        done < "$scan_file"

        if [[ ${#_sib_infos[@]} -gt 0 ]]; then
            local _sib_batch_file="" _sib_batch_rc=0
            _sib_batch_file=$(create_temp_file) || {
                result=2
                break
            }
            _mole_plutil_batch_extract_cfbundle_ids "$_sib_batch_file" "$deadline_seconds" "${_sib_infos[@]}" || _sib_batch_rc=$?
            if [[ $_sib_batch_rc -eq 0 && -f "$_sib_batch_file" ]]; then
                local _sib_bid="" _sib_bi=0
                while IFS= read -r _sib_bid && [[ $_sib_bi -lt ${#_sib_app_slot[@]} ]]; do
                    _sib_bundles[${_sib_app_slot[$_sib_bi]}]="$_sib_bid"
                    _sib_bi=$((_sib_bi + 1))
                done < "$_sib_batch_file"
            fi
            rm -f -- "$_sib_batch_file" 2> /dev/null || true # SAFE: exact temporary batch plutil output file
            if mole_rc_timeout_or_signal "$_sib_batch_rc"; then
                result=$_sib_batch_rc
                break
            elif [[ $_sib_batch_rc -ne 0 ]]; then
                result=2
                break
            fi
        fi

        local _sib_i=0
        while ((_sib_i < ${#_sib_apps[@]})); do
            if [[ "$scan_mode" == preview ]]; then
                _uninstall_index_preview_candidate "${_sib_apps[$_sib_i]}" "${_sib_bundles[$_sib_i]:-}" false
            fi
            local candidate_rc=0
            _uninstall_collect_live_sibling_candidate \
                "${_sib_apps[$_sib_i]}" "$selected_path" "$bundle_id_lower" \
                "$deadline_seconds" false "${_sib_bundles[$_sib_i]:-}" || candidate_rc=$?
            if [[ $candidate_rc -eq 0 ]]; then
                result=0
            elif [[ $candidate_rc -ne 1 ]]; then
                mole_rc_timeout_or_signal "$candidate_rc" && result=$candidate_rc || result=2
                break
            fi
            _sib_i=$((_sib_i + 1))
        done
        { [[ $result -eq 2 ]] || mole_rc_timeout_or_signal "$result"; } && break
    done

    if [[ $result -ne 2 ]] && ! mole_rc_timeout_or_signal "$result"; then
        local pkg_app
        local -a _pkg_apps=() _pkg_infos=() _pkg_bundles=() _pkg_app_slot=()
        while IFS= read -r pkg_app; do
            [[ -n "$pkg_app" ]] || continue
            [[ "$scan_mode" != preview ]] && _uninstall_live_candidate_is_selected "$pkg_app" "$selected_path" && continue
            local pkg_idx=${#_pkg_apps[@]}
            _pkg_apps+=("$pkg_app")
            _pkg_bundles+=("")
            local info=""
            if _uninstall_resolve_candidate_info_plist "$pkg_app"; then
                info="$_UNINSTALL_INFO_PLIST_REPLY"
                _pkg_infos+=("$info")
                _pkg_app_slot+=("$pkg_idx")
            fi
        done < "$pkg_paths_file"

        if [[ ${#_pkg_infos[@]} -gt 0 ]]; then
            local _pkg_batch_file="" _pkg_batch_rc=0
            _pkg_batch_file=$(create_temp_file) || result=2
            if [[ $result -ne 2 ]]; then
                _mole_plutil_batch_extract_cfbundle_ids "$_pkg_batch_file" "$deadline_seconds" "${_pkg_infos[@]}" || _pkg_batch_rc=$?
                if [[ $_pkg_batch_rc -eq 0 && -f "$_pkg_batch_file" ]]; then
                    local _pkg_bid="" _pkg_bi=0
                    while IFS= read -r _pkg_bid && [[ $_pkg_bi -lt ${#_pkg_app_slot[@]} ]]; do
                        _pkg_bundles[${_pkg_app_slot[$_pkg_bi]}]="$_pkg_bid"
                        _pkg_bi=$((_pkg_bi + 1))
                    done < "$_pkg_batch_file"
                fi
                rm -f -- "$_pkg_batch_file" 2> /dev/null || true # SAFE: exact temporary batch plutil output file
                if mole_rc_timeout_or_signal "$_pkg_batch_rc"; then
                    result=$_pkg_batch_rc
                elif [[ $_pkg_batch_rc -ne 0 ]]; then
                    result=2
                fi
            fi
        fi

        if [[ $result -ne 2 ]] && ! mole_rc_timeout_or_signal "$result"; then
            local _pkg_i=0
            while ((_pkg_i < ${#_pkg_apps[@]})); do
                if [[ "$scan_mode" == preview ]]; then
                    _uninstall_index_preview_candidate "${_pkg_apps[$_pkg_i]}" "${_pkg_bundles[$_pkg_i]:-}" true
                fi
                local candidate_rc=0
                _uninstall_collect_live_sibling_candidate \
                    "${_pkg_apps[$_pkg_i]}" "$selected_path" "$bundle_id_lower" \
                    "$deadline_seconds" true "${_pkg_bundles[$_pkg_i]:-}" || candidate_rc=$?
                if [[ $candidate_rc -eq 0 ]]; then
                    result=0
                elif [[ $candidate_rc -ne 1 ]]; then
                    mole_rc_timeout_or_signal "$candidate_rc" && result=$candidate_rc || result=2
                    break
                fi
                _pkg_i=$((_pkg_i + 1))
            done
        fi
    fi

    rm -f -- "$scan_file" "$pkg_paths_file" 2> /dev/null || true # SAFE: exact tracked temp files created above
    if [[ $result -eq 0 ]]; then
        local IFS=$'\n'
        _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT="${live_records[*]}"
        _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=("${live_paths[@]}")
    fi
    # Absence is a claim only an exhaustive scan can make. A partial one that
    # found nothing means "not seen", which for a delete decision has to read
    # as "may exist" so the caller keeps the narrow plan.
    if [[ "$scan_indeterminate" == true && "$result" -eq 1 ]]; then
        result="$MOLE_UNINSTALL_SCAN_PARTIAL"
    fi
    # A per-root or per-candidate probe that ran out of budget is the same
    # incomplete scan, not a user cancellation: nothing above maps 124 to a
    # key press. Signals returned earlier stay untouched.
    if mole_rc_timeout "$result"; then
        result="$MOLE_UNINSTALL_SCAN_PARTIAL"
    fi
    # A partial scan can still return 0 if it found a sibling for this app.
    # It cannot rule out siblings for the next one. Retry discovery instead.
    if [[ "$scan_mode" == preview && "$scan_indeterminate" == false && $result -le 1 ]]; then
        _preview_ready=true
    fi
    return "$result"
}

_uninstall_decode_live_sibling_fingerprint() {
    local encoded="$1"
    [[ -z "$encoded" ]] && return 0
    local decoded=""
    if ! decoded=$(printf '%s' "$encoded" | base64 -D 2> /dev/null); then
        decoded=$(printf '%s' "$encoded" | base64 -d 2> /dev/null) || return 1
    fi
    printf '%s' "$decoded"
}

_uninstall_live_fingerprint_without_successful_paths() {
    local fingerprint="$1"
    local record encoded_path decoded_path success_path
    local keep
    local output=""
    while IFS= read -r record; do
        [[ -n "$record" ]] || continue
        encoded_path="${record%%:*}"
        decoded_path=""
        if ! decoded_path=$(printf '%s' "$encoded_path" | base64 -D 2> /dev/null); then
            decoded_path=$(printf '%s' "$encoded_path" | base64 -d 2> /dev/null) || return 1
        fi
        keep=true
        # shellcheck disable=SC2154 # success_items is owned by the batch executor via dynamic scope.
        for success_path in "${success_items[@]+"${success_items[@]}"}"; do
            if [[ "$decoded_path" == "$success_path" &&
                ! -e "$success_path" && ! -L "$success_path" ]]; then
                keep=false
                break
            fi
        done
        if [[ "$keep" == true ]]; then
            [[ -n "$output" ]] && output+=$'\n'
            output+="$record"
        fi
    done <<< "$fingerprint"
    printf '%s' "$output"
}

uninstall_bundle_id_has_surviving_sibling() {
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"
    local bundle_id="$1"
    local app_path="$2"

    [[ -z "$bundle_id" || "$bundle_id" == "unknown" ]] && return 1

    local bundle_id_lower
    bundle_id_lower=$(uninstall_normalize_bundle_id "$bundle_id")

    local row other_path other_bundle
    # shellcheck disable=SC2154 # apps_data is provided by bin/uninstall.sh via dynamic scope.
    for row in "${apps_data[@]+"${apps_data[@]}"}"; do
        IFS='|' read -r _ other_path _ other_bundle _ _ _ <<< "$row"
        local family_rc=0
        uninstall_bundles_share_remnants "$bundle_id_lower" "$other_bundle" "$app_path" "$other_path" || family_rc=$?
        mole_rc_signal "$family_rc" && return "$family_rc"
        [[ $family_rc -eq 0 ]] || continue
        [[ "$other_path" == "$app_path" ]] && continue
        [[ -d "$other_path" ]] || continue

        local sel selected_path is_selected=false
        for sel in "${selected_apps[@]+"${selected_apps[@]}"}"; do
            IFS='|' read -r _ selected_path _ _ _ _ <<< "$sel"
            if [[ "$selected_path" == "$other_path" ]]; then
                is_selected=true
                break
            fi
        done
        [[ "$is_selected" == true ]] && continue

        return 0
    done

    return 1
}

# Print the lowercased display names and .app basenames of every surviving
# same-bundle sibling (same filter as uninstall_bundle_id_has_surviving_sibling),
# one per line. Used to detect when the selected app's own names collide with
# the survivor's, in which case name-derived cleanup must be suppressed too.
uninstall_surviving_sibling_names() {
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"
    local bundle_id="$1"
    local app_path="$2"

    [[ -z "$bundle_id" || "$bundle_id" == "unknown" ]] && return 0

    local bundle_id_lower
    bundle_id_lower=$(uninstall_normalize_bundle_id "$bundle_id")

    local row other_path other_name other_bundle
    for row in "${apps_data[@]+"${apps_data[@]}"}"; do
        IFS='|' read -r _ other_path other_name other_bundle _ _ _ <<< "$row"
        local family_rc=0
        uninstall_bundles_share_remnants "$bundle_id_lower" "$other_bundle" "$app_path" "$other_path" || family_rc=$?
        mole_rc_signal "$family_rc" && return "$family_rc"
        [[ $family_rc -eq 0 ]] || continue
        [[ "$other_path" == "$app_path" ]] && continue
        [[ -d "$other_path" ]] || continue

        local sel selected_path is_selected=false
        for sel in "${selected_apps[@]+"${selected_apps[@]}"}"; do
            IFS='|' read -r _ selected_path _ _ _ _ <<< "$sel"
            if [[ "$selected_path" == "$other_path" ]]; then
                is_selected=true
                break
            fi
        done
        [[ "$is_selected" == true ]] && continue

        local other_base="${other_path##*/}"
        other_base="${other_base%.[aA][pP][pP]}"

        # Emit each identifier plus its version-suffix-stripped base: a
        # survivor named "Foo Beta.app" also claims "Foo"-keyed dirs via the
        # stripper in find_app_files, so uninstalling "Foo.app" must treat
        # "foo" as taken.
        local candidate
        for candidate in "$other_name" "$other_base"; do
            [[ -z "$candidate" ]] && continue
            printf '%s\n' "$candidate" | LC_ALL=C tr '[:upper:]' '[:lower:]'
            uninstall_strip_version_suffix "$candidate" | LC_ALL=C tr '[:upper:]' '[:lower:]'
        done
    done

    return 0
}

# Mirror of the version-suffix stripping inside find_app_files. Needed here
# because find_app_files derives extra patterns from the stripped base name
# ("Zed Nightly" also matches "Zed" paths), so a collision check against the
# survivor must consider the stripped form as well.
uninstall_strip_version_suffix() {
    local stripped
    _uninstall_strip_version_suffix_into stripped "$1"
    printf '%s\n' "$stripped"
}

# Same strip, written into the variable named by $1 so a per-candidate caller
# pays no command substitution. The match is case-sensitive on purpose, like
# find_app_files; do not call it under nocasematch.
_uninstall_strip_version_suffix_into() {
    local _strip_value="$2"
    local version_suffixes="Nightly|Beta|Alpha|Dev|Canary|Preview|Insider|Edge|Stable|Release|RC|LTS"
    version_suffixes+="|Developer Edition|Technology Preview"
    # A trailing release number too ("Alfred 4" is "Alfred", #2027). Broader
    # than find_app_files, which also wants CFBundleName to agree, because here
    # a wider match only keeps more of a survivor's data.
    if [[ "$_strip_value" =~ ^(.+)[[:space:]]+(${version_suffixes}|[0-9]+)$ ]]; then
        _strip_value="${BASH_REMATCH[1]}"
    fi
    printf -v "$1" '%s' "$_strip_value"
}

# The preview's "is this app running" probe. CFBundleExecutable comes from the
# bundle, and pgrep reads it as an ERE, so escape it to a literal before the
# probe: a crafted ".*" would otherwise report every process as this app. An
# empty or control-byte name cannot be probed safely, so it reports nothing
# here; force_kill_app has its own guard and refuses to signal that name.
_uninstall_app_running_by_executable() {
    local app_name="$1"
    local exec_name="$2"
    local escaped=""

    mole_is_shared_runtime_executable "$exec_name" && return 1
    escaped=$(_mole_process_pattern_literal "${exec_name:-$app_name}") || return 1
    pgrep -qx "$escaped" 2> /dev/null
}

# Internal helpers for batch_uninstall_applications. They read and write
# locals declared in the orchestrator's scope via bash dynamic scoping; do
# not call them outside batch_uninstall_applications.

# Phase 1: scan every selected app, classify into running/sudo/brew/blocked
# buckets, build pipe-encoded app_details records, accumulate the total
# estimated size, and warn about apps that require an official uninstaller or
# a manual Finder removal.
# Reads:  selected_apps
# Writes: running_apps, sudo_apps, brew_cask_apps, blocked_apps,
#         manual_removal_apps, leftover_notes, app_details, total_estimated_size
_batch_refresh_selected_app_bundle_id() {
    local app_path="$1"
    local fallback_bundle_id="$2"

    [[ -d "$app_path" ]] || return 1
    if declare -f uninstall_resolve_eligible_bundle_id > /dev/null 2>&1; then
        uninstall_resolve_eligible_bundle_id "$app_path" "$fallback_bundle_id"
        return $?
    fi

    # Standalone module tests do not source the inventory resolver. Keep their
    # narrow fallback, while production always takes the eligibility path above.
    [[ -n "$fallback_bundle_id" ]] || return 1
    printf '%s\n' "$fallback_bundle_id"
}

_batch_selected_app_identity() {
    local app_path="$1"
    local identity=""
    local identity_rc=0
    identity=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        "$STAT_BSD" -f%d:%i:%m "$app_path" 2> /dev/null) || identity_rc=$?
    [[ $identity_rc -eq 0 ]] || return "$identity_rc"
    [[ "$identity" =~ ^[0-9]+:[0-9]+:[0-9]+$ ]] || return 1
    printf '%s\n' "$identity"
}

_batch_selected_app_info_identity() {
    local app_path="$1"
    local info="$app_path/Contents/Info.plist"
    mole_is_playcover_app "$app_path" && info="$app_path/Info.plist"
    local wrapped_plist=""
    wrapped_plist=$(mole_ios_wrapper_info_plist "$app_path") && info="$wrapped_plist"
    if [[ ! -e "$info" && ! -L "$info" ]]; then
        printf '%s\n' "missing"
        return 0
    fi

    local identity=""
    local identity_rc=0
    identity=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        "$STAT_BSD" -f%d:%i:%m "$info" 2> /dev/null) || identity_rc=$?
    [[ $identity_rc -eq 0 ]] || return "$identity_rc"
    [[ "$identity" =~ ^[0-9]+:[0-9]+:[0-9]+$ ]] || return 1
    printf '%s\n' "$identity"
}

_batch_selected_app_plan_matches() {
    local app_path="$1"
    local expected_app_identity="$2"
    local expected_info_identity="$3"
    [[ -n "$expected_app_identity" && -n "$expected_info_identity" ]] || return 1

    local current_app_identity=""
    local current_info_identity=""
    local identity_rc=0
    current_app_identity=$(_batch_selected_app_identity \
        "$app_path") || identity_rc=$?
    [[ $identity_rc -eq 0 ]] || return "$identity_rc"
    current_info_identity=$(_batch_selected_app_info_identity \
        "$app_path") || identity_rc=$?
    [[ $identity_rc -eq 0 ]] || return "$identity_rc"
    [[ "$current_app_identity" == "$expected_app_identity" &&
        "$current_info_identity" == "$expected_info_identity" ]]
}

_batch_scan_app_details() {
    local _preview_ready=false
    local -a _preview_paths=() _preview_ids=() _preview_names=() _preview_receipts=()
    local _MOLE_BREW_BATCH_LIST_READY=0 _MOLE_BREW_BATCH_LIST="" _MOLE_BREW_BATCH_LIST_RC=0
    local _MOLE_BREW_BATCH_ROOM_READY=0 _MOLE_BREW_BATCH_ROOM_FILE="" _MOLE_BREW_BATCH_ROOM_RC=0
    local _MOLE_BREW_BATCH_INFO_READY=0 _MOLE_BREW_BATCH_INFO_DIR=""
    local inventory_dir="" scan_rc=0
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE=$((SECONDS + (2 * MOLE_TIMEOUT_DISK_VERIFY_SEC)))
    if [[ ${#selected_apps[@]} -gt 1 ]] && is_homebrew_available; then
        inventory_dir=$(create_temp_dir) || return 1
        _MOLE_BREW_BATCH_ROOM_FILE="$inventory_dir/caskroom"
        _mole_brew_prepare_batch_inventory || scan_rc=$?
        if [[ $scan_rc -eq 0 ]]; then
            local -a _batch_brew_paths=()
            local _batch_sel _batch_app_path
            for _batch_sel in "${selected_apps[@]}"; do
                [[ -n "$_batch_sel" ]] || continue
                IFS='|' read -r _ _batch_app_path _ <<< "$_batch_sel"
                [[ -n "$_batch_app_path" ]] && _batch_brew_paths+=("$_batch_app_path")
            done
            _MOLE_BREW_BATCH_INFO_DIR="$inventory_dir/info"
            mkdir -p "$_MOLE_BREW_BATCH_INFO_DIR" || _MOLE_BREW_BATCH_INFO_DIR=""
            if [[ -n "$_MOLE_BREW_BATCH_INFO_DIR" && ${#_batch_brew_paths[@]} -gt 0 ]]; then
                _mole_brew_prefetch_cask_info --timeout-to-probe "${_batch_brew_paths[@]}" || scan_rc=$?
            fi
        fi
    fi
    if [[ $scan_rc -eq 0 ]]; then
        _batch_scan_app_details_impl || scan_rc=$?
    fi
    if [[ -n "$inventory_dir" ]]; then
        rm -rf -- "$inventory_dir" # SAFE: private read-only Homebrew inventory directory created above
    fi
    return "$scan_rc"
}

_batch_scan_app_details_impl() {
    # All selected-app discovery shares one wall-clock budget. Individual
    # producer probes clamp themselves to this deadline.
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + (2 * MOLE_TIMEOUT_DISK_VERIFY_SEC)))}"
    # Cache current user outside loop
    local current_user=$(whoami)

    if [[ -t 1 ]]; then start_inline_spinner "Scanning files..."; fi
    # shellcheck disable=SC2154 # selected_apps is provided by batch_uninstall_applications via dynamic scope.
    for selected_app in "${selected_apps[@]}"; do
        [[ -z "$selected_app" ]] && continue
        IFS='|' read -r _ app_path app_name bundle_id _ _ <<< "$selected_app"

        _batch_scan_stage="application identity check"
        local current_bundle_id=""
        local refresh_rc=0
        current_bundle_id=$(_batch_refresh_selected_app_bundle_id \
            "$app_path" "$bundle_id") || refresh_rc=$?
        if [[ $refresh_rc -ge 128 ]]; then
            return "$refresh_rc"
        elif [[ $refresh_rc -ne 0 ]]; then
            manual_removal_apps+=("$app_name")
            continue
        fi
        bundle_id="$current_bundle_id"
        local original_bundle_id="$bundle_id"

        # Bind the confirmation record to the exact bundle object that was
        # inspected. A path can be replaced while the preview is open; the
        # execution phase must reject that new inode instead of treating the
        # same pathname as user approval.
        local app_identity=""
        local app_identity_rc=0
        app_identity=$(_batch_selected_app_identity "$app_path") || app_identity_rc=$?
        if mole_rc_timeout_or_signal "$app_identity_rc"; then
            return "$app_identity_rc"
        elif [[ $app_identity_rc -ne 0 ]]; then
            manual_removal_apps+=("$app_name")
            continue
        fi
        local app_info_identity=""
        local app_info_identity_rc=0
        app_info_identity=$(_batch_selected_app_info_identity \
            "$app_path") || app_info_identity_rc=$?
        if mole_rc_timeout_or_signal "$app_info_identity_rc"; then
            return "$app_info_identity_rc"
        elif [[ $app_info_identity_rc -ne 0 ]]; then
            manual_removal_apps+=("$app_name")
            continue
        fi

        # Leftover matching is destructive and must use the current bundle
        # basename, not a display name cached when the selection list opened.
        local discovery_app_name="${app_path##*/}"
        discovery_app_name="${discovery_app_name%.[aA][pP][pP]}"

        local official_vendor=""
        if official_vendor=$(official_uninstaller_vendor "$bundle_id" "$app_name" "$app_path" 2> /dev/null); then
            blocked_apps+=("$app_name|$official_vendor")
            continue
        fi

        # Capture the complete same-bundle installation set that this preview
        # is based on. If a live sibling exists, current display names cannot
        # be trusted from the older inventory that opened the selection UI.
        # Narrow the plan to the selected app bundle only: no bundle-id/name
        # leftovers, login item, process, helper, or Homebrew zap teardown.
        # Execution compares the exact snapshot before its first side effect.
        _batch_scan_stage="other installation check"
        local live_sibling_rc=0
        local live_sibling_present=false
        _uninstall_preview_has_other_install \
            "$original_bundle_id" "$app_path" || live_sibling_rc=$?
        if [[ $live_sibling_rc -eq 0 ]]; then
            live_sibling_present=true
        elif [[ $live_sibling_rc -eq 1 ]]; then
            : # Complete absence proof; the empty fingerprint is authoritative.
        elif [[ $live_sibling_rc -eq $MOLE_UNINSTALL_SCAN_PARTIAL ]]; then
            # The scan ran but could not read every path, so it cannot rule a
            # sibling out. Treat that exactly like finding one: narrow the plan
            # and keep going. Aborting here is what left `mo uninstall` exiting
            # 1 with a debug-only line for apps whose scan touched anything TCC
            # protects (#1339, #1340).
            live_sibling_present=true
            # Printed with this app's preview, not here: the scan spinner owns
            # this line, and the note belongs next to the plan it explains.
            local unreadable_what="some paths unreadable"
            if [[ -n "${_MOLE_UNINSTALL_SCAN_UNREADABLE:-}" ]]; then
                # The note is printed with echo -e, so a backslash in the path stays literal.
                unreadable_what="cannot read $(mole_terminal_safe_text "$_MOLE_UNINSTALL_SCAN_UNREADABLE")"
                unreadable_what="${unreadable_what//\\/\\\\}"
            fi
            leftover_notes+=("$app_path|Shared leftovers kept ($unreadable_what)")
            debug_log "Same-bundle scan for $app_name could not read every path; shared leftovers kept"
        elif [[ $live_sibling_rc -ge 128 ]]; then
            return "$live_sibling_rc"
        else
            # The scan could not run at all (restricted receipts, an
            # unreadable app root, a receipt path without Info.plist). That
            # proves nothing either way, and the narrowed plan is safe
            # whether or not a sibling exists: it removes only the selected,
            # identity-bound bundle. Refusing here blocked every uninstall
            # on managed Macs (#1624).
            live_sibling_present=true
            leftover_notes+=("$app_path|Shared leftovers kept (other copies unchecked)")
            debug_log "Could not complete the live same-bundle scan for $app_name (exit $live_sibling_rc)"
        fi
        local preview_live_sibling_fingerprint="$_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT"

        # Receipt enumeration is machine-wide and can consume the whole shared
        # discovery budget on an Xcode Mac (#1383). Guarantee a minimum floor
        # for the selected-app remnant walk so a long sibling scan cannot
        # starve leftover matching and hard-abort the batch with 124.
        local remnant_floor=$((SECONDS + MOLE_TIMEOUT_HINT_SCAN_SEC))
        if ((_MOLE_UNINSTALL_DISCOVERY_DEADLINE < remnant_floor)); then
            debug_log "Extending uninstall discovery deadline by ${MOLE_TIMEOUT_HINT_SCAN_SEC}s for remnant scan of $app_name"
            _MOLE_UNINSTALL_DISCOVERY_DEADLINE=$remnant_floor
        fi

        local sibling_guard="none" row_sibling_rc=1
        if [[ "$live_sibling_present" != true ]]; then
            row_sibling_rc=0
            uninstall_bundle_id_has_surviving_sibling "$bundle_id" "$app_path" || row_sibling_rc=$?
            mole_rc_signal "$row_sibling_rc" && return "$row_sibling_rc"
        fi
        if [[ "$live_sibling_present" == true ]]; then
            sibling_guard="guard_login"
            discovery_app_name=""
            if [[ $live_sibling_rc -eq 0 ]]; then
                leftover_notes+=("$app_path|Shared leftovers kept because another copy of this app was found")
                debug_log "Bundle id $bundle_id is shared with a live sibling; removing only the selected app bundle for $app_name"
            else
                debug_log "Could not rule out other copies of bundle id $bundle_id (scan exit $live_sibling_rc); removing only the selected app bundle for $app_name"
            fi
            bundle_id="unknown"
        elif [[ $row_sibling_rc -eq 0 ]]; then
            sibling_guard="guard"

            local survivor_names
            local survivor_names_rc=0
            survivor_names=$(uninstall_surviving_sibling_names "$bundle_id" "$app_path") || survivor_names_rc=$?
            mole_rc_signal "$survivor_names_rc" && return "$survivor_names_rc"
            local discovery_lower discovery_base_lower display_lower
            discovery_lower=$(printf '%s' "$discovery_app_name" | LC_ALL=C tr '[:upper:]' '[:lower:]')
            discovery_base_lower=$(uninstall_strip_version_suffix "$discovery_app_name" | LC_ALL=C tr '[:upper:]' '[:lower:]')
            display_lower=$(printf '%s' "$app_name" | LC_ALL=C tr '[:upper:]' '[:lower:]')

            local survivor_name login_name_collides=false
            while IFS= read -r survivor_name; do
                [[ -z "$survivor_name" ]] && continue
                # Equality catches the display-name collapse. The substring
                # direction catches the inverse case: uninstalling "Foo.app"
                # while "Foo-beta.app" survives. Name-based leftover matchers
                # use substrings, so a discovery name contained anywhere in a
                # survivor identifier can still reach survivor data.
                # Reverse containment (survivor inside discovery) stays
                # allowed: patterns keyed on the longer "Foo-beta" cannot
                # match the survivor's shorter "Foo"-keyed paths.
                if [[ "$discovery_lower" == "$survivor_name" || "$discovery_base_lower" == "$survivor_name" ||
                    "$survivor_name" == *"$discovery_lower"* || "$survivor_name" == *"$discovery_base_lower"* ]]; then
                    discovery_app_name=""
                fi
                # Login items are registered under the display name; when that
                # string also belongs to the survivor, deleting it by name
                # would remove the survivor's login item.
                if [[ "$display_lower" == "$survivor_name" ]]; then
                    login_name_collides=true
                fi
            done <<< "$survivor_names"
            if [[ -z "$discovery_app_name" ]]; then
                login_name_collides=true
            fi
            [[ "$login_name_collides" == true ]] && sibling_guard="guard_login"

            if [[ -n "$discovery_app_name" ]]; then
                debug_log "Bundle id $bundle_id shared with a surviving install; restricting $app_name leftovers to name/path matches for '$discovery_app_name'"
            else
                debug_log "Bundle id $bundle_id shared with a surviving install and names collide; removing only the app bundle for $app_name"
            fi
            bundle_id="unknown"
        fi

        # Check running app by bundle executable if available
        local exec_name=""
        local info_plist="$app_path/Contents/Info.plist"
        mole_is_playcover_app "$app_path" && info_plist="$app_path/Info.plist"
        if [[ -e "$info_plist" ]]; then
            exec_name=$(plutil -extract CFBundleExecutable raw "$info_plist" 2> /dev/null || echo "")
        fi
        # A shared runtime name such as Electron would report any other
        # unrenamed Electron app as this one.
        if _uninstall_app_running_by_executable "$app_name" "$exec_name"; then
            running_apps+=("$app_name")
        fi

        _batch_scan_stage="Homebrew ownership check"
        local cask_name="" is_brew_cask="false"
        if command -v get_brew_cask_name > /dev/null 2>&1; then
            local detected_cask=""
            local cask_detect_rc=0
            detected_cask=$(get_brew_cask_name "$app_path" 2> /dev/null) || cask_detect_rc=$?
            if mole_rc_timeout_or_signal "$cask_detect_rc"; then
                return "$cask_detect_rc"
            elif [[ $cask_detect_rc -ne 0 && $cask_detect_rc -ne 1 ]]; then
                # A cask brew cannot parse still lists cleanly under
                # `brew list --cask`, so the app name is the only handle the
                # abort message can give the user on which selection failed.
                _batch_scan_app_name="$app_name"
                return "$cask_detect_rc"
            fi
            if [[ -n "$detected_cask" ]]; then
                cask_name="$detected_cask"
                is_brew_cask="true"
            fi
        fi

        if [[ "$is_brew_cask" == "true" ]]; then
            brew_cask_apps+=("$app_name")
        fi

        # A Trash rename is authorized by the source and destination parents,
        # not by the app bundle's owner. Do not elevate solely because a
        # package-installed app is root-owned when its parent is user-writable;
        # file_ops can retry a TCC-blocked rename through unprivileged Finder.
        # Permanent removal still treats foreign ownership as requiring sudo.
        local needs_sudo=false
        local app_owner=$(get_file_owner "$app_path")
        local delete_mode="${MOLE_DELETE_MODE:-permanent}"
        if [[ ! -w "$(dirname "$app_path")" ]] ||
            { [[ "$delete_mode" != "trash" ]] &&
                { [[ "$app_owner" == "root" ]] ||
                    [[ -n "$app_owner" && "$app_owner" != "$current_user" ]]; }; }; then
            needs_sudo=true
        fi

        # A privileged path-based removal below an invoking-user-mutable
        # ancestor cannot bind the path we previewed to the object root later
        # removes. Reject it before leftover discovery, sudo authorization, or
        # any launch/login/process teardown. Homebrew casks stay on their
        # package-manager path and never use this direct-app preflight.
        if [[ "$needs_sudo" == true && "$is_brew_cask" != "true" ]] &&
            _mole_privileged_path_has_mutable_ancestor "$app_path"; then
            manual_removal_apps+=("$app_name")
            continue
        fi

        _batch_scan_stage="application size check"
        local app_size_kb="0"
        local app_size_rc=0
        if ! mole_sizing_would_ask_for_app_data "$app_path"; then
            app_size_kb=$(get_path_size_kb "$app_path") || app_size_rc=$?
        fi
        mole_rc_timeout_or_signal "$app_size_rc" && return "$app_size_rc"
        [[ $app_size_rc -eq 0 && "$app_size_kb" =~ ^[0-9]+$ ]] || app_size_kb=0
        local preview_selector="" preview_selector_rc=0
        local selector_bundle_id
        mole_ascii_lowercase selector_bundle_id "$bundle_id"
        if [[ "$selector_bundle_id" == com.jetbrains.* ]]; then
            preview_selector=$(mole_uninstall_jetbrains_selector "$app_path" "$bundle_id") || preview_selector_rc=$?
            mole_rc_signal "$preview_selector_rc" && return "$preview_selector_rc"
        fi
        local related_files="" diag_user="" diag_system=""
        # system_files is a newline-separated string, not an array.
        # shellcheck disable=SC2178,SC2128
        local system_files=""
        # discovery_app_name is empty only in the sibling-guard name-collision
        # case: every name-derived pattern would belong to the survivor, and
        # find_app_system_files has no empty-name guard (it would emit root
        # dirs like "/Library/Application Support/"). Skip discovery entirely
        # and remove just the app bundle.
        if [[ -n "$discovery_app_name" ]]; then
            # Under the sibling guard, also disable the toolchain heuristics
            # in find_app_files: what they collect is what the surviving
            # install still uses, whichever name or id reaches them.
            local sibling_survives=0
            [[ "$sibling_guard" != "none" ]] && sibling_survives=1
            _batch_scan_stage="leftover scan"
            local discovery_rc=0
            related_files=$(MOLE_UNINSTALL_SIBLING_SURVIVES="$sibling_survives" \
                _MOLE_UNINSTALL_SELECTOR_APP="$app_path" \
                _MOLE_UNINSTALL_SELECTED_SELECTOR="$preview_selector" \
                find_app_files "$bundle_id" "$discovery_app_name" \
                "$app_path") || discovery_rc=$?
            if mole_rc_timeout "$discovery_rc"; then
                # Out of budget after a heavy machine-wide probe (#1383): keep
                # the selected app removable and leave leftovers alone rather
                # than aborting the whole batch with "nothing was removed".
                related_files=""
                leftover_notes+=("$app_path|Leftovers kept (scan timed out)")
                debug_log "Leftover scan for $app_name timed out; only the app bundle will be removed"
            elif [[ $discovery_rc -ne 0 ]]; then
                return "$discovery_rc"
            fi
            # Diagnostic-report discovery prefers CFBundleExecutable from the
            # selected bundle, and same-bundle-id siblings ship the same
            # executable name ("Xcode" for Xcode-beta.app), so under the
            # guard it would collect the survivor's crash reports no matter
            # which name is passed in. Leaving crash logs behind is the
            # fail-safe direction. Skip follow-on probes when leftover
            # discovery already timed out so we do not burn the floor budget.
            if [[ "$sibling_guard" == "none" ]] && ! mole_rc_timeout "$discovery_rc"; then
                _batch_scan_stage="diagnostic report scan"
                local diag_rc=0
                diag_user=$(get_diagnostic_report_paths_for_app "$app_path" \
                    "$discovery_app_name" \
                    "$HOME/Library/Logs/DiagnosticReports") || diag_rc=$?
                if mole_rc_timeout "$diag_rc"; then
                    diag_user=""
                    debug_log "Diagnostic report scan timed out for $app_name"
                elif [[ $diag_rc -ne 0 ]]; then
                    return "$diag_rc"
                fi
                [[ -n "$diag_user" ]] && related_files=$(
                    [[ -n "$related_files" ]] && echo "$related_files"
                    echo "$diag_user"
                )
                diag_rc=0
                diag_system=$(get_diagnostic_report_paths_for_app "$app_path" \
                    "$discovery_app_name" "/Library/Logs/DiagnosticReports") || diag_rc=$?
                if mole_rc_timeout "$diag_rc"; then
                    diag_system=""
                    debug_log "System diagnostic report scan timed out for $app_name"
                elif [[ $diag_rc -ne 0 ]]; then
                    return "$diag_rc"
                fi
            fi
            if ! mole_rc_timeout "$discovery_rc"; then
                _batch_scan_stage="system leftover scan"
                local system_rc=0
                system_files=$(find_app_system_files \
                    "$bundle_id" "$discovery_app_name" "$app_path") || system_rc=$?
                if mole_rc_timeout "$system_rc"; then
                    system_files=""
                    debug_log "System leftover scan timed out for $app_name"
                elif [[ $system_rc -ne 0 ]]; then
                    return "$system_rc"
                fi
            fi
        fi
        # Preview and execution share the uninstall protection policy. Do not
        # probe live handles here: the sudo session is not established yet.
        local eligible_related_files="" related_path=""
        while IFS= read -r related_path; do
            [[ -n "$related_path" ]] || continue
            if MOLE_UNINSTALL_MODE=1 should_protect_path "$related_path"; then
                continue
            fi
            eligible_related_files=$(append_line "$eligible_related_files" "$related_path")
        done <<< "$related_files"
        related_files="$eligible_related_files"
        local review_only_system_files="$system_files"
        review_only_system_files=$(append_line "$review_only_system_files" "$diag_system")
        # System-level remnants are review-only in the CLI: shown in the preview
        # via review_only_system_files (encoded into encoded_review_system) but
        # never deleted. Blanking system_files/diag_system here is what enforces
        # that: _batch_execute_removals decodes the now-empty encoded_system_files
        # and encoded_diag_system fields and therefore skips them. Do NOT remove
        # this blanking, or system files would become deletable again.
        system_files=""
        diag_system=""
        # The review classifies personal data before measuring leftovers.
        # Until then this field carries only this invocation's bundle size.
        local total_kb=$app_size_kb
        total_estimated_size=$((total_estimated_size + total_kb))

        if [[ "$needs_sudo" == "true" ]]; then
            sudo_apps+=("$app_name")
        fi

        # Check for sensitive user data once.
        local has_sensitive_data="false"
        local sensitive_rc=0
        has_sensitive_data "$related_files" 2> /dev/null || sensitive_rc=$?
        if [[ $sensitive_rc -eq 0 ]]; then
            has_sensitive_data="true"
        elif mole_rc_timeout_or_signal "$sensitive_rc"; then
            return "$sensitive_rc"
        fi

        # Store details for later use (base64 keeps lists on one line).
        local encoded_files
        encoded_files=$(printf '%s' "$related_files" | base64 | tr -d '\n' || echo "")
        local encoded_system_files
        encoded_system_files=$(printf '%s' "$system_files" | base64 | tr -d '\n' || echo "")
        local encoded_diag_system
        encoded_diag_system=$(printf '%s' "$diag_system" | base64 | tr -d '\n' || echo "")
        local encoded_review_system
        encoded_review_system=$(printf '%s' "$review_only_system_files" | base64 | tr -d '\n' || echo "")
        local login_item_helpers=""
        local login_helpers_rc=0
        login_item_helpers=$(discover_login_item_helper_bundle_ids \
            "$app_path") || login_helpers_rc=$?
        if mole_rc_timeout "$login_helpers_rc"; then
            login_item_helpers=""
            debug_log "Login-item helper discovery timed out for $app_name"
        elif [[ $login_helpers_rc -ne 0 ]]; then
            return "$login_helpers_rc"
        fi
        local encoded_login_item_helpers
        encoded_login_item_helpers=$(printf '%s' "$login_item_helpers" | base64 | tr -d '\n' || echo "")
        local encoded_live_sibling_fingerprint
        encoded_live_sibling_fingerprint=$(printf '%s' "$preview_live_sibling_fingerprint" | base64 | tr -d '\n') || return 1
        app_details+=("$app_name|$app_path|$bundle_id|$total_kb|$encoded_files|$encoded_system_files|$has_sensitive_data|$needs_sudo|$is_brew_cask|$cask_name|$encoded_diag_system|$encoded_review_system|$encoded_login_item_helpers|$sibling_guard|$app_identity|$original_bundle_id|$encoded_live_sibling_fingerprint|$app_info_identity|$preview_selector")
    done
    if [[ -t 1 ]]; then stop_inline_spinner; fi

    if [[ ${#blocked_apps[@]} -gt 0 ]]; then
        local blocked_detail blocked_name blocked_vendor
        for blocked_detail in "${blocked_apps[@]}"; do
            IFS='|' read -r blocked_name blocked_vendor <<< "$blocked_detail"
            log_warning "$(_uninstall_display_text "$blocked_name") requires the official $blocked_vendor uninstaller"
        done
    fi

    if [[ ${#manual_removal_apps[@]} -gt 0 ]]; then
        local manual_name
        for manual_name in "${manual_removal_apps[@]}"; do
            log_warning "$(_uninstall_display_text "$manual_name") cannot be removed safely by Mole from this location"
            log_info "Move it to Trash in Finder; Mole left protected containers and app data untouched"
        done
    fi
}

# Phase 2+3: render the preview block listing every target with its size
# and per-file breakdown, prompt the user for confirmation, and establish
# a sudo session when admin access is needed. Returns:
#   0 - user confirmed and (if needed) sudo session established
#   2 - user cancelled (ESC / 'q' / unknown key)
#   1 - sudo authorization denied
# Reads:  app_details, brew_cask_apps, running_apps, sudo_apps,
#         leftover_notes, total_estimated_size
_batch_preview_and_confirm() {
    local -a _review_original_details=("${app_details[@]}")
    local -a _review_auto_files=() _review_personal_files=() _review_app_sizes=()
    local -a _review_personal_paths=() _review_selected_paths=()
    # Leftover sizes for this confirmation screen only; see
    # _uninstall_print_preview_paths.
    local -a _MOLE_PREVIEW_SIZE_KEYS=() _MOLE_PREVIEW_SIZE_VALS=()
    _uninstall_prepare_data_review || return $?
    while true; do
        local size_display=$(bytes_to_human "$((total_estimated_size * 1024))")

        echo -e "\n${PURPLE_BOLD}Files to be removed:${NC}"

        local review_index=0
        local kept_system_path kept_system_note="remove manually if unneeded"
        local -a kept_system_paths=()
        for detail in "${app_details[@]}"; do
            IFS='|' read -r app_name app_path bundle_id total_kb encoded_files encoded_system_files has_sensitive_data needs_sudo_flag is_brew_cask cask_name encoded_diag_system encoded_review_system encoded_login_item_helpers sibling_guard _expected_app_identity _original_bundle_id _encoded_live_sibling_fingerprint _expected_info_identity _expected_selector <<< "$detail"
            local app_size_display=$(bytes_to_human "$((total_kb * 1024))")

            local brew_tag=""
            [[ "$is_brew_cask" == "true" ]] && brew_tag=" ${CYAN}[Brew]${NC}"
            local steam_managed=false
            if uninstall_app_is_steam_launcher "$app_path"; then
                steam_managed=true
                app_size_display="N/A (Steam-managed)"
            fi
            local display_app_name
            display_app_name=$(_uninstall_display_text "$app_name")
            echo -e "${BLUE}${ICON_CONFIRM}${NC} ${display_app_name}${brew_tag} ${GRAY}· ${app_size_display}${NC}"

            # Show detailed file list for ALL apps (brew casks leave user data behind)
            local system_files=$(decode_file_list "$encoded_system_files" "$app_name")
            local diag_system_display
            diag_system_display=$(decode_file_list "$encoded_diag_system" "$app_name")
            local review_system_display
            review_system_display=$(decode_file_list "$encoded_review_system" "$app_name")
            [[ -n "$diag_system_display" ]] && system_files=$(
                [[ -n "$system_files" ]] && echo "$system_files"
                echo "$diag_system_display"
            )

            if [[ "$steam_managed" == "true" ]]; then
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Steam launcher only; game files managed by Steam are not included"
            fi
            local leftover_note
            for leftover_note in ${leftover_notes[@]+"${leftover_notes[@]}"}; do
                [[ "${leftover_note%%|*}" == "$app_path" ]] || continue
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} ${leftover_note#*|}"
            done

            local preview_path=""
            preview_path=$(format_uninstall_preview_path "$app_path" "${_review_app_sizes[review_index]}") || return $?
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $preview_path"

            # Selected personal data is listed under its own heading below,
            # so only the automatic leftovers sit beside the app.
            _uninstall_print_preview_paths "${_review_auto_files[review_index]}" "  ${GREEN}${ICON_SUCCESS}${NC} " || return $?
            review_index=$((review_index + 1))
            _uninstall_print_preview_paths "$system_files" "  ${BLUE}${ICON_WARNING}${NC} System: " || return $?
            # Mole never removes these here, so they are listed under their own
            # heading below, once each when several apps share one. A cask's own
            # uninstall steps can still delete its helper, so say so for casks.
            while IFS= read -r kept_system_path; do
                [[ -n "$kept_system_path" && (-e "$kept_system_path" || -L "$kept_system_path") ]] || continue
                [[ "$is_brew_cask" != "true" ]] || kept_system_note="though Homebrew may remove some"
                mole_identity_in_list "$kept_system_path" ${kept_system_paths[@]+"${kept_system_paths[@]}"} ||
                    kept_system_paths+=("$kept_system_path")
            done <<< "$review_system_display"
        done

        if [[ ${#_review_personal_paths[@]} -gt 0 ]]; then
            local kept_data="" removed_data="" personal_path
            for personal_path in "${_review_personal_paths[@]}"; do
                if mole_identity_in_list "$personal_path" "${_review_selected_paths[@]+"${_review_selected_paths[@]}"}"; then
                    removed_data=$(append_line "$removed_data" "$personal_path")
                else
                    kept_data=$(append_line "$kept_data" "$personal_path")
                fi
            done
            # The D key changes this choice, so its hint sits on the first
            # personal-data heading rather than on a line of its own. Without
            # a terminal there is no prompt to press it at.
            local personal_hint=""
            if [[ -t 0 || "${MOLE_TEST_MODE:-0}" == "1" ]]; then
                personal_hint="${GRAY}, press ${NC}D${GRAY} to choose:${NC}"
            fi
            if [[ -n "$removed_data" ]]; then
                if [[ -n "$personal_hint" ]]; then
                    echo -e "\n${PURPLE_BOLD}Personal data to remove${NC}${personal_hint}"
                    personal_hint=""
                else
                    echo -e "\n${PURPLE_BOLD}Personal data to remove:${NC}"
                fi
                _uninstall_print_preview_paths "$removed_data" "  ${GREEN}${ICON_SUCCESS}${NC} " || return $?
            fi
            if [[ -n "$kept_data" ]]; then
                if [[ -n "$personal_hint" ]]; then
                    echo -e "\n${GRAY}Personal data kept${NC}${personal_hint}"
                else
                    echo -e "\n${GRAY}Personal data kept:${NC}"
                fi
                while IFS= read -r personal_path; do
                    local kept_display
                    kept_display=$(mole_tilde_path "$personal_path")
                    printf '  %b%s%b\n' "${GRAY}${ICON_REVIEW} " "$(mole_terminal_safe_text "$kept_display")" "$NC"
                done <<< "$kept_data"
            fi
        fi

        if [[ ${#kept_system_paths[@]} -gt 0 ]]; then
            # Gray like the kept personal data above: color marks what goes.
            echo -e "\n${GRAY}System files kept, ${kept_system_note}:${NC}"
            for kept_system_path in "${kept_system_paths[@]}"; do
                kept_system_path=$(mole_tilde_path "$kept_system_path")
                printf '  %b%s%b\n' "${GRAY}${ICON_REVIEW} " "$(mole_terminal_safe_text "$kept_system_path")" "$NC"
            done
        fi

        # Confirmation before requesting sudo.
        local app_total=${#app_details[@]}
        local app_text="app"
        [[ $app_total -gt 1 ]] && app_text="apps"

        echo ""
        local removal_note="Remove ${app_total} ${app_text}"
        [[ -n "$size_display" ]] && removal_note+=", ${size_display}"
        [[ ${#_review_selected_paths[@]} -eq 0 ]] || removal_note+=", including personal data"
        if [[ ${#running_apps[@]} -gt 0 ]]; then
            removal_note+=" ${YELLOW}[Running]${NC}"
        fi

        # A read from a non-terminal fails and used to become an empty key,
        # which the case below treats as Enter: a script or agent could confirm
        # an uninstall nobody reviewed. Only a real terminal may answer; tests
        # opt in through the test flags and drive the prompt explicitly.
        if [[ ! -t 0 && "${MOLE_TEST_MODE:-0}" != "1" ]]; then
            echo ""
            # A dry run has nothing to confirm: the list above is the whole
            # answer, so a script or agent reading it gets a clean exit.
            if is_uninstall_dry_run; then
                log_info "Dry run complete; the list above is the plan and no apps were removed."
                return 4
            fi
            log_error "Uninstall confirmation needs an interactive terminal; no apps were removed."
            log_info "Run mo uninstall from an interactive terminal, or use mo uninstall --list to inspect apps"
            return 3
        fi

        echo -ne "${PURPLE}${ICON_ARROW}${NC} ${removal_note}  ${GREEN}Enter${NC} confirm, ${GRAY}ESC${NC} cancel: "

        drain_pending_input # Clean up any pending input before confirmation
        local key="" key_rc=0
        IFS= read -r -s -n1 key || key_rc=$?
        if [[ $key_rc -ne 0 ]]; then
            # Test fixtures drive the prompt through a pipe and may have
            # already consumed it; production only reaches here on a real
            # terminal, where EOF is not consent.
            if [[ "${MOLE_TEST_MODE:-0}" == "1" ]]; then
                key=""
            else
                echo ""
                log_error "Could not read the uninstall confirmation; no apps were removed."
                log_info "Run mo uninstall from an interactive terminal; nothing was changed"
                return 3
            fi
        fi
        drain_pending_input # Clean up any escape sequence remnants
        case "$key" in
            $'\e' | q | Q)
                echo ""
                echo ""
                return 2
                ;;
            d | D)
                [[ ${#_review_personal_paths[@]} -gt 0 ]] || return 2
                _uninstall_choose_personal_data || return $?
                # The picker restores the screen it left, preview and prompt
                # included; start the redrawn plan on a clear screen so the
                # stale one is not left above it.
                if [[ -t 1 ]]; then
                    clear_screen
                    uninstall_show_dry_run_notice
                fi
                continue
                ;;
            "" | $'\n' | $'\r' | y | Y)
                echo "" # Move to next line
                break
                ;;
            *)
                echo ""
                echo ""
                return 2
                ;;
        esac

    done

    # Enable uninstall mode - allows deletion of data-protected apps (VPNs, dev tools, etc.)
    # that user explicitly chose to uninstall. System-critical components remain protected.
    export MOLE_UNINSTALL_MODE=1

    # Establish sudo once before uninstalling apps that need admin access.
    # Homebrew cask removal can prompt via sudo during uninstall hooks, which
    # does not work reliably under Mole's timed non-interactive execution path.
    if [[ "${MOLE_DRY_RUN:-0}" != "1" ]] &&
        { [[ ${#sudo_apps[@]} -gt 0 ]] || [[ ${#brew_cask_apps[@]} -gt 0 ]]; }; then
        local admin_prompt="Admin required to uninstall selected apps"
        if [[ ${#sudo_apps[@]} -gt 0 && ${#brew_cask_apps[@]} -eq 0 ]]; then
            admin_prompt="Admin required for system apps: ${sudo_apps[*]}"
        elif [[ ${#brew_cask_apps[@]} -gt 0 && ${#sudo_apps[@]} -eq 0 ]]; then
            admin_prompt="Admin required for Homebrew casks: ${brew_cask_apps[*]}"
        fi

        if ! ensure_sudo_session "$admin_prompt"; then
            echo ""
            log_error "Admin access denied"
            return 1
        fi
    fi
}

# Phase 4: iterate app_details and perform the actual removal for each.
# Tracks per-app failures, warnings (system extensions, still-running
# processes, container leftovers), and the total bytes
# actually freed. Per-app failures do not halt the loop; the surrounding
# trap still terminates the whole pass on SIGINT/SIGTERM.
# Reads:  app_details
# Writes: success_count, failed_count, failed_items, success_items,
#         success_dock_targets, system_extension_warning_apps,
#         review_only_system_leftovers,
#         review_only_system_leftover_keys, running_at_uninstall_apps,
#         total_size_freed, brew_apps_removed,
#         files_cleaned, total_items (the latter two via dynamic scope)
_batch_execute_removals() {
    local current_index=0
    for detail in "${app_details[@]}"; do
        current_index=$((current_index + 1))
        IFS='|' read -r app_name app_path bundle_id total_kb encoded_files encoded_system_files has_sensitive_data needs_sudo is_brew_cask cask_name encoded_diag_system encoded_review_system encoded_login_item_helpers sibling_guard expected_app_identity original_bundle_id encoded_live_sibling_fingerprint expected_info_identity expected_selector <<< "$detail"
        local related_files=$(decode_file_list "$encoded_files" "$app_name")
        local system_files=$(decode_file_list "$encoded_system_files" "$app_name")
        local diag_system=$(decode_file_list "$encoded_diag_system" "$app_name")
        local review_only_system_files=$(decode_file_list "$encoded_review_system" "$app_name")
        local login_item_helpers=$(decode_bundle_id_list "$encoded_login_item_helpers" "$app_name")
        local reason=""
        local suggestion=""
        # Dynamic scope keeps actual refusal evidence inside this app's attempt.
        local _MOLE_UNINSTALL_REFUSALS_ACTIVE=1
        local -a _MOLE_UNINSTALL_REFUSAL_PATHS=() _MOLE_UNINSTALL_REFUSAL_REASONS=()
        _batch_exec_app_name="$app_name"
        _batch_exec_stage="app verification"

        # Show progress before the pre-teardown verification, not after: the
        # same-bundle re-scan below can take tens of seconds on a large
        # receipt set, and silence right after the Enter confirm reads as a
        # dead prompt (#1340 family). Every downstream path already runs with
        # this spinner active and stops it before printing.
        local brew_tag=""
        [[ "$is_brew_cask" == "true" ]] && brew_tag=" ${CYAN}[Brew]${NC}"
        if [[ -t 1 ]]; then
            if [[ ${#app_details[@]} -gt 1 ]]; then
                start_inline_spinner "[$current_index/${#app_details[@]}] Uninstalling $(_uninstall_display_text "$app_name")${brew_tag}..."
            else
                start_inline_spinner "Uninstalling $(_uninstall_display_text "$app_name")${brew_tag}..."
            fi
        fi

        local app_plan_rc=0
        _batch_selected_app_plan_matches "$app_path" \
            "$expected_app_identity" "$expected_info_identity" || app_plan_rc=$?
        if mole_rc_timeout_or_signal "$app_plan_rc"; then
            return "$app_plan_rc"
        elif [[ $app_plan_rc -ne 0 ]]; then
            reason="selected app changed after preview"
            suggestion="Select the app again and review the new removal plan"
        fi

        # Rebuild the exact same-bundle installation snapshot immediately
        # before the first teardown side effect. This uses the original
        # resolved id even when the preview demoted bundle_id to "unknown" to
        # suppress shared leftovers. Any added, removed, replaced, or modified
        # sibling invalidates both the name guard and the reviewed plan.
        original_bundle_id="${original_bundle_id:-$bundle_id}"
        local _MOLE_UNINSTALL_SELECTOR_APP="$app_path"
        local _MOLE_UNINSTALL_SELECTED_SELECTOR=""
        local selector_bundle_id
        mole_ascii_lowercase selector_bundle_id "$original_bundle_id"
        if [[ "$selector_bundle_id" == com.jetbrains.* ]]; then
            local selector_rc=0
            _MOLE_UNINSTALL_SELECTED_SELECTOR=$(mole_uninstall_jetbrains_selector \
                "$app_path" "$original_bundle_id") || selector_rc=$?
            mole_rc_signal "$selector_rc" && return "$selector_rc"
            if [[ -n "$expected_selector" &&
                ($selector_rc -ne 0 || "$_MOLE_UNINSTALL_SELECTED_SELECTOR" != "$expected_selector") ]]; then
                reason="selected app metadata changed after preview"
                suggestion="Select the app again and review the new removal plan"
            fi
        fi
        if [[ -z "$reason" ]] && mole_is_reverse_dns_bundle_id "$original_bundle_id"; then
            local preview_live_sibling_fingerprint=""
            if ! preview_live_sibling_fingerprint=$(
                _uninstall_decode_live_sibling_fingerprint \
                    "${encoded_live_sibling_fingerprint:-}"
            ); then
                reason="unable to verify the reviewed app installation set"
                suggestion="Select the app again and review the new removal plan"
            elif ! preview_live_sibling_fingerprint=$(
                _uninstall_live_fingerprint_without_successful_paths \
                    "$preview_live_sibling_fingerprint"
            ); then
                reason="unable to verify the reviewed app installation set"
                suggestion="Select the app again and review the new removal plan"
            fi

            local live_sibling_rc=0
            uninstall_live_bundle_has_other_install \
                "$original_bundle_id" "$app_path" || live_sibling_rc=$?
            if [[ $live_sibling_rc -eq 0 || $live_sibling_rc -eq 1 ]]; then
                if [[ "$preview_live_sibling_fingerprint" != "$_MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT" ]]; then
                    reason="the app installation set changed after preview"
                    suggestion="Select the app again and review the new removal plan"
                fi
            elif [[ $live_sibling_rc -lt 128 &&
                "$sibling_guard" == "guard_login" &&
                -z "$encoded_files" ]]; then
                # The preview already narrowed this plan to the selected app
                # bundle alone because the scan could not prove absence, or
                # could not run at all (#1624). The
                # re-check hitting the same doubt confirms that state rather
                # than contradicting it, and a plan with no shared teardown
                # has nothing a live sibling could lose. Refusing here is what
                # made a deterministically slow or unreadable machine unable
                # to uninstall anything at all (#1340). guard_login alone is
                # not that proof: the surviving-sibling name-collision path
                # sets it while keeping name-keyed leftovers, so the empty
                # deletion list is the evidence that authorizes proceeding.
                :
            elif [[ $live_sibling_rc -ge 128 ]]; then
                return "$live_sibling_rc"
            else
                reason="unable to verify other apps with the same bundle id"
                suggestion="Check mounted volumes and application folders, then try again"
            fi
        fi

        # Stop Launch Agents/Daemons before removal.
        local has_system_files="false"
        [[ -n "$system_files" ]] && has_system_files="true"

        if [[ -z "$reason" ]]; then
            app_plan_rc=0
            _batch_selected_app_plan_matches "$app_path" \
                "$expected_app_identity" "$expected_info_identity" || app_plan_rc=$?
            if mole_rc_timeout_or_signal "$app_plan_rc"; then
                return "$app_plan_rc"
            elif [[ $app_plan_rc -ne 0 ]]; then
                reason="selected app changed after preview"
                suggestion="Select the app again and review the new removal plan"
            fi
        fi

        # Launch service unloads, LaunchServices unregistration, login item
        # removal, and helper bootout are best-effort teardown: a timeout
        # skips that step for this app, and only a signal stops the batch.
        # Treating a timeout as fatal aborted every uninstall on Macs where
        # osascript waits on the System Events automation prompt.
        if [[ -z "$reason" ]]; then
            local teardown_rc=0
            stop_launch_services \
                "$bundle_id" "$has_system_files" "$app_path" || teardown_rc=$?
            [[ $teardown_rc -ge 128 ]] && return "$teardown_rc"
            mole_rc_timeout "$teardown_rc" &&
                debug_log "Launch service unload timed out for $app_name; continuing"
            teardown_rc=0
            unregister_app_bundle "$app_path" || teardown_rc=$?
            [[ $teardown_rc -ge 128 ]] && return "$teardown_rc"
            mole_rc_timeout "$teardown_rc" &&
                debug_log "LaunchServices unregister timed out for $app_name; continuing"
        fi

        # Remove from Login Items. Skipped when the sibling guard flagged a
        # name collision: login items are matched by display name only, and
        # deleting "Xcode" by name would take out the surviving install's
        # login item along with the beta's.
        # PlayCover apps never register login items, and their display name
        # may belong to a native app.
        if [[ -z "$reason" && "${sibling_guard:-none}" != "guard_login" ]] &&
            [[ "${app_path%/*}" != "$(mole_playcover_apps_dir)" ]]; then
            local login_remove_rc=0
            remove_login_item "$app_name" "$bundle_id" || login_remove_rc=$?
            [[ $login_remove_rc -ge 128 ]] && return "$login_remove_rc"
            mole_rc_timeout "$login_remove_rc" &&
                debug_log "Login item removal timed out for $app_name; continuing"
        elif [[ -z "$reason" && "${sibling_guard:-none}" == "guard_login" ]]; then
            debug_log "Skipping login item removal for $app_name: name is shared with a surviving install"
        fi

        # Best-effort termination. macOS allows removing a running app bundle
        # (the running process keeps using its mmap'd code), so a stuck app
        # process must NOT block the uninstall. Track it so we can surface a
        # warning at the end without scaring the user with a "failed" status.
        # Skipped under the sibling guard: force_kill_app quits by bundle id
        # and matches processes by CFBundleExecutable, and both identifiers
        # can belong to the surviving install (Xcode-beta.app ships the
        # executable "Xcode"), so the kill ladder could SIGKILL the
        # survivor's running process instead.
        if [[ -z "$reason" && "${sibling_guard:-none}" == "none" ]]; then
            local kill_rc=0
            force_kill_app "$app_name" "$app_path" || kill_rc=$?
            [[ $kill_rc -ge 128 ]] && return "$kill_rc"
            if [[ $kill_rc -ne 0 ]]; then
                running_at_uninstall_apps+=("$app_name")
            fi
        elif [[ -z "$reason" ]]; then
            debug_log "Skipping process termination for $app_name: identifiers are shared with a surviving install"
        fi

        _batch_exec_stage="app removal"
        # Keep the spinner alive through the heavy work. For large apps the
        # main bundle delete alone can take many seconds; for apps with
        # 50-200 leftover files the per-file Trash moves add even more. The
        # message is updated so the user sees which phase is running rather
        # than a single static spinner.
        if [[ -t 1 && -z "$reason" ]]; then
            local _phase_size
            _phase_size=$(bytes_to_human "$((total_kb * 1024))")
            local _phase_prefix=""
            if [[ ${#app_details[@]} -gt 1 ]]; then
                _phase_prefix="[$current_index/${#app_details[@]}] "
            fi
            start_inline_spinner "${_phase_prefix}Removing $(_uninstall_display_text "$app_name") (${_phase_size})..."
        fi

        local used_brew_successfully=false
        if [[ -z "$reason" ]]; then
            app_plan_rc=0
            _batch_selected_app_plan_matches "$app_path" \
                "$expected_app_identity" "$expected_info_identity" || app_plan_rc=$?
            if mole_rc_timeout_or_signal "$app_plan_rc"; then
                return "$app_plan_rc"
            elif [[ $app_plan_rc -ne 0 ]]; then
                reason="selected app changed after preview"
                suggestion="Select the app again and review the new removal plan"
            fi
        fi
        if [[ -z "$reason" ]]; then
            if [[ "$is_brew_cask" == "true" && -n "$cask_name" ]]; then
                # Homebrew and sudo write directly to the terminal. Stop the
                # spinner before they do so neither can overwrite the other.
                if [[ -t 1 ]]; then
                    stop_inline_spinner
                    [[ -t 2 ]] && printf '\r\033[2K' >&2
                    printf '%s\n' "${_phase_prefix}Removing $(_uninstall_display_text "$app_name") (${_phase_size})..." >&2
                fi
                # Mole removes only the reviewed paths below. A cask zap can
                # reach data that was not selected or even discovered.
                # Use brew_uninstall_cask helper (handles env vars, timeout, verification)
                local brew_uninstall_rc=0
                brew_uninstall_cask "$cask_name" "$app_path" \
                    "nozap" || brew_uninstall_rc=$?
                if [[ $brew_uninstall_rc -eq 0 ]]; then
                    used_brew_successfully=true
                elif mole_rc_timeout_or_signal "$brew_uninstall_rc"; then
                    return "$brew_uninstall_rc"
                else
                    # Only fall back to manual app removal when Homebrew no longer
                    # tracks the cask. Otherwise we would recreate the mismatch
                    # where brew still reports the app as installed after Mole
                    # removes the bundle manually.
                    local cask_state=2
                    if command -v is_brew_cask_installed > /dev/null 2>&1; then
                        if is_brew_cask_installed "$cask_name"; then
                            cask_state=0
                        else
                            cask_state=$?
                        fi
                    fi
                    [[ $cask_state -ge 128 ]] && return "$cask_state"

                    if [[ $cask_state -eq 1 ]]; then
                        app_plan_rc=0
                        _batch_selected_app_plan_matches "$app_path" \
                            "$expected_app_identity" "$expected_info_identity" || app_plan_rc=$?
                        if mole_rc_timeout_or_signal "$app_plan_rc"; then
                            return "$app_plan_rc"
                        elif [[ $app_plan_rc -ne 0 ]]; then
                            reason="selected app changed after preview"
                            suggestion="Select the app again and review the new removal plan"
                        else
                            local removal_rc=0
                            mole_delete "$app_path" "$needs_sudo" \
                                "$expected_app_identity" || removal_rc=$?
                            mole_rc_timeout_or_signal "$removal_rc" && return "$removal_rc"
                            if [[ $removal_rc -ne 0 ]]; then
                                if [[ $removal_rc -eq $MOLE_ERR_MUTABLE_PARENT ]]; then
                                    local diagnosis
                                    diagnosis=$(diagnose_removal_failure "$removal_rc" "$app_name")
                                    IFS='|' read -r reason suggestion <<< "$diagnosis"
                                else
                                    reason="brew cleanup incomplete, manual removal failed"
                                fi
                            fi
                        fi
                    elif [[ $cask_state -eq 0 ]]; then
                        reason="brew uninstall failed, package still installed"
                        suggestion="Run brew uninstall --cask $cask_name"
                    else
                        reason="brew uninstall failed, package state unknown"
                        suggestion="Run brew uninstall --cask $cask_name"
                    fi
                fi
            elif [[ "$needs_sudo" == true ]]; then
                if [[ -L "$app_path" ]]; then
                    local link_target
                    link_target=$(readlink "$app_path" 2> /dev/null)
                    if [[ -n "$link_target" ]]; then
                        local resolved_target="$link_target"
                        if [[ "$link_target" != /* ]]; then
                            local link_dir
                            link_dir=$(dirname "$app_path")
                            resolved_target=$(cd "$link_dir" 2> /dev/null && cd "$(dirname "$link_target")" 2> /dev/null && pwd)/$(basename "$link_target") 2> /dev/null || echo ""
                        fi
                        case "$resolved_target" in
                            /System/* | /usr/bin/* | /usr/lib/* | /bin/* | /sbin/* | /private/etc/*)
                                reason="protected system symlink, cannot remove"
                                ;;
                            *)
                                local removal_rc=0
                                mole_delete "$app_path" "true" \
                                    "$expected_app_identity" || removal_rc=$?
                                mole_rc_timeout_or_signal "$removal_rc" && return "$removal_rc"
                                if [[ $removal_rc -ne 0 ]]; then
                                    reason="failed to remove symlink"
                                fi
                                ;;
                        esac
                    else
                        local removal_rc=0
                        mole_delete "$app_path" "true" \
                            "$expected_app_identity" || removal_rc=$?
                        mole_rc_timeout_or_signal "$removal_rc" && return "$removal_rc"
                        if [[ $removal_rc -ne 0 ]]; then
                            reason="failed to remove symlink"
                        fi
                    fi
                else
                    if is_uninstall_dry_run; then
                        local removal_rc=0
                        mole_delete "$app_path" "false" \
                            "$expected_app_identity" || removal_rc=$?
                        mole_rc_timeout_or_signal "$removal_rc" && return "$removal_rc"
                        if [[ $removal_rc -ne 0 ]]; then
                            reason="dry-run path validation failed"
                        fi
                    else
                        local ret=0
                        mole_delete "$app_path" "true" \
                            "$expected_app_identity" || ret=$?
                        mole_rc_timeout_or_signal "$ret" && return "$ret"
                        if [[ $ret -ne 0 ]]; then
                            local diagnosis
                            diagnosis=$(diagnose_removal_failure "$ret" "$app_name")
                            IFS='|' read -r reason suggestion <<< "$diagnosis"
                        fi
                    fi
                fi
            else
                local removal_rc=0
                mole_delete "$app_path" "false" \
                    "$expected_app_identity" || removal_rc=$?
                mole_rc_timeout_or_signal "$removal_rc" && return "$removal_rc"
                if [[ $removal_rc -ne 0 ]]; then
                    if [[ $removal_rc -eq $MOLE_ERR_PRIVACY_DENIED ]]; then
                        local diagnosis
                        diagnosis=$(diagnose_removal_failure "$removal_rc" "$app_name")
                        IFS='|' read -r reason suggestion <<< "$diagnosis"
                    elif [[ ! -w "$(dirname "$app_path")" ]]; then
                        reason="parent directory not writable"
                    else
                        reason="remove failed, check permissions"
                    fi
                fi
            fi
        fi

        # Remove related files if app removal succeeded.
        _batch_exec_stage="leftover removal"
        if [[ -z "$reason" ]]; then
            if [[ -t 1 ]]; then
                local _phase_prefix=""
                if [[ ${#app_details[@]} -gt 1 ]]; then
                    _phase_prefix="[$current_index/${#app_details[@]}] "
                fi
                start_inline_spinner "${_phase_prefix}Cleaning files for $(_uninstall_display_text "$app_name")..."
            fi
            local related_remove_rc=0
            remove_file_list "$related_files" "false" \
                "$bundle_id" "$app_path" > /dev/null || related_remove_rc=$?
            mole_rc_timeout_or_signal "$related_remove_rc" && return "$related_remove_rc"
            if [[ $related_remove_rc -eq $MOLE_ERR_OWNER_UNVERIFIED ]]; then
                # Reuse the preview's retained-family state for every later
                # side effect, including system-file removal and helper bootout.
                bundle_id="unknown"
                sibling_guard="guard_login"
                system_files=""
                diag_system=""
            fi

            # Identify leftovers (silent rm failures, e.g. container directories
            # macOS protects via com.apple.provenance xattr). Compute their
            # total size in a single du invocation rather than walking each
            # path; the source paths that DID move to Trash are already gone
            # and would just produce stderr noise we discard.
            local leftover_kb=0
            local -a leftover_paths=() leftover_sizable=()
            if ! is_uninstall_dry_run; then
                while IFS= read -r _lf; do
                    [[ -n "$_lf" && -e "$_lf" ]] || continue
                    # Skip macOS-managed container stubs: containermanagerd protects
                    # the emptied root via com.apple.provenance xattr, so rm -rf
                    # always leaves it. A denied Trash move leaves the whole
                    # container instead, which must be reported and not counted.
                    if [[ $related_remove_rc -ne $MOLE_ERR_OWNER_UNVERIFIED &&
                        "$_lf" == */Library/Containers/* ]]; then
                        local _stub_rc=0
                        _uninstall_container_is_stub "$_lf" || _stub_rc=$?
                        [[ $_stub_rc -eq 0 ]] && continue
                        mole_rc_signal "$_stub_rc" && return "$_stub_rc"
                    fi
                    leftover_paths+=("$_lf")
                    # Unmeasured in the total too, so nothing to subtract.
                    mole_sizing_would_ask_for_app_data "$_lf" || leftover_sizable+=("$_lf")
                done <<< "$related_files"

                if [[ ${#leftover_sizable[@]} -gt 0 ]]; then
                    local _du_output="" _du_total=""
                    local _du_rc=0
                    _du_output=$(LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" \
                        du -skcP "${leftover_sizable[@]}" 2> /dev/null) || _du_rc=$?
                    mole_rc_timeout_or_signal "$_du_rc" && return "$_du_rc"
                    # An unreadable survivor can leave a valid partial total.
                    # Only accept du's final total, never a truncated path row.
                    if [[ $_du_rc -eq 0 || $_du_rc -eq 1 ]]; then
                        _du_total=$(printf '%s\n' "$_du_output" | awk -F '\t' \
                            'END {if (NF == 2 && $1 ~ /^[0-9]+$/ && $2 == "total") print $1}')
                        [[ "$_du_total" =~ ^[0-9]+$ ]] && leftover_kb=$_du_total
                    fi
                fi
            fi

            _batch_exec_stage="system file removal"
            if [[ -t 1 ]]; then
                start_inline_spinner "${_phase_prefix}Cleaning system files for $(_uninstall_display_text "$app_name")..."
            fi
            if [[ "$used_brew_successfully" == "true" ]]; then
                local system_remove_rc=0
                if [[ -n "$diag_system" ]]; then
                    remove_file_list "$diag_system" "true" \
                        "$bundle_id" "$app_path" > /dev/null || system_remove_rc=$?
                fi
                mole_rc_timeout_or_signal "$system_remove_rc" && return "$system_remove_rc"
            else
                local system_all="$system_files"
                if [[ -n "$diag_system" ]]; then
                    if [[ -n "$system_all" ]]; then
                        system_all+=$'\n'
                    fi
                    system_all+="$diag_system"
                fi
                local system_remove_rc=0
                if [[ -n "$system_all" ]]; then
                    remove_file_list "$system_all" "true" \
                        "$bundle_id" "$app_path" > /dev/null || system_remove_rc=$?
                fi
                mole_rc_timeout_or_signal "$system_remove_rc" && return "$system_remove_rc"
            fi
            if [[ $system_remove_rc -eq $MOLE_ERR_OWNER_UNVERIFIED ]]; then
                bundle_id="unknown"
                sibling_guard="guard_login"
            fi

            # Preferences, including ByHost, belong to the reviewed file plan.
            # A defaults-domain reset or a second scan would bypass data choices.

            # Login item helper ids are read from the selected bundle and are
            # identical across same-bundle-id siblings, so booting them out
            # under the guard would stop the surviving install's running
            # helper.
            if [[ "${sibling_guard:-none}" == "none" ]]; then
                local bootout_rc=0
                bootout_login_item_helpers "$login_item_helpers" || bootout_rc=$?
                [[ $bootout_rc -ge 128 ]] && return "$bootout_rc"
                mole_rc_timeout "$bootout_rc" &&
                    debug_log "Login item helper bootout timed out for $app_name; continuing"
            else
                debug_log "Skipping login item helper bootout for $app_name: helper ids are shared with a surviving install"
            fi

            # All per-app side effects done; tear the spinner down before
            # any echo so the success line does not collide with the spinner.
            [[ -t 1 ]] && stop_inline_spinner

            # Show per-app progress only for multi-app batches. For a single
            # app the summary block right below already names it on the
            # "Removed 1 app" line, so a standalone success line above the
            # box would just duplicate it.
            if [[ -t 1 && ${#app_details[@]} -gt 1 ]]; then
                echo -e "${GREEN}${ICON_SUCCESS}${NC} [$current_index/${#app_details[@]}] $(_uninstall_display_text "$app_name")"
            fi

            # Include retained ownership refusals from every removal pass once.
            # A dry run applies the same reason filter as a real run: it never
            # stops the app, so a live-cache refusal there describes a state
            # the real run will not be in, and V1.58.0 never listed it.
            local refusal_path refusal_index
            for ((refusal_index = 0; refusal_index < ${#_MOLE_UNINSTALL_REFUSAL_PATHS[@]}; refusal_index++)); do
                refusal_path="${_MOLE_UNINSTALL_REFUSAL_PATHS[$refusal_index]}"
                case "${_MOLE_UNINSTALL_REFUSAL_REASONS[$refusal_index]}" in
                    ownership-unverified | app-reappeared | shared-owner | owner-unknown) ;;
                    *) continue ;;
                esac
                [[ -e "$refusal_path" || -L "$refusal_path" ]] || continue
                if [[ ${#leftover_paths[@]} -eq 0 ]] ||
                    ! mole_identity_in_list "$refusal_path" "${leftover_paths[@]}"; then
                    leftover_paths+=("$refusal_path")
                fi
            done

            # Warn about files that could not be removed and exclude them from freed total.
            if [[ ${#leftover_paths[@]} -gt 0 ]]; then
                # A retained family shares one cause, so name it once instead
                # of repeating it for every path of the family.
                local family_kept_count=0 family_kept_label="" family_kept_first=""
                for _lpath in "${leftover_paths[@]}"; do
                    local kept_reason=""
                    for ((refusal_index = 0; refusal_index < ${#_MOLE_UNINSTALL_REFUSAL_PATHS[@]}; refusal_index++)); do
                        if [[ "${_MOLE_UNINSTALL_REFUSAL_PATHS[$refusal_index]}" == "$_lpath" ]]; then
                            kept_reason="${_MOLE_UNINSTALL_REFUSAL_REASONS[$refusal_index]}"
                        fi
                    done
                    local kept_label="Could not remove"
                    case "$kept_reason" in
                        protected) kept_label="Kept (protected by Mole)" ;;
                        live-cache) kept_label="Kept (app may be active)" ;;
                        access-denied) kept_label="macOS denied access" ;;
                        ownership-unverified) kept_label="Kept (agent ownership unverified; review the plist)" ;;
                        app-reappeared) kept_label="Kept (selected app path exists again; select the app again)" ;;
                        shared-owner) kept_label="Kept (shared with another installed app)" ;;
                        owner-unknown) kept_label="Kept (other copies of the app could not be checked)" ;;
                    esac
                    case "$kept_reason" in
                        app-reappeared | shared-owner | owner-unknown)
                            if [[ $family_kept_count -eq 0 || "$family_kept_label" == "$kept_label" ]]; then
                                [[ $family_kept_count -gt 0 ]] || family_kept_first="$_lpath"
                                family_kept_label="$kept_label"
                                family_kept_count=$((family_kept_count + 1))
                                continue
                            fi
                            ;;
                    esac
                    echo -e "  ${YELLOW}${ICON_WARNING}${NC} $kept_label: $(mole_tilde_path "$_lpath")"
                done
                if [[ $family_kept_count -eq 1 ]]; then
                    echo -e "  ${YELLOW}${ICON_WARNING}${NC} $family_kept_label: $(mole_tilde_path "$family_kept_first")"
                elif [[ $family_kept_count -gt 1 ]]; then
                    echo -e "  ${YELLOW}${ICON_WARNING}${NC} $family_kept_label: $family_kept_count paths"
                fi
                total_kb=$((total_kb - leftover_kb))
                ((total_kb < 0)) && total_kb=0
            fi

            # System-level matches stay review-only. Recheck them after the
            # app and user-owned files are gone so the final summary names
            # only exact paths that still exist.
            if ! is_uninstall_dry_run; then
                local _review_path _review_key
                while IFS= read -r _review_path; do
                    [[ -n "$_review_path" && (-e "$_review_path" || -L "$_review_path") ]] || continue
                    _review_key=$(mole_normalize_path "$_review_path")
                    if [[ ${#review_only_system_leftover_keys[@]} -eq 0 ]] ||
                        ! mole_identity_in_list "$_review_key" "${review_only_system_leftover_keys[@]}"; then
                        review_only_system_leftover_keys+=("$_review_key")
                        review_only_system_leftovers+=("$_review_path")
                    fi
                done <<< "$review_only_system_files"
            fi

            total_size_freed=$((total_size_freed + total_kb))
            success_count=$((success_count + 1))
            [[ "$used_brew_successfully" == "true" ]] && brew_apps_removed=$((brew_apps_removed + 1))
            files_cleaned=$((files_cleaned + 1))
            total_items=$((total_items + 1))
            success_items+=("$app_path")
            success_names+=("$app_name")
            success_dock_targets+=("$app_path|$bundle_id")
            # Check for orphaned system extensions (camera, network, endpoint security, etc.)
            if _uninstall_leaves_system_extension "$bundle_id"; then
                system_extension_warning_apps+=("$app_name")
            fi
        else
            # Stop spinner before printing the failure line so the error
            # message is not painted over by the spinner's next tick.
            [[ -t 1 ]] && stop_inline_spinner
            if [[ -t 1 ]]; then
                if [[ ${#app_details[@]} -gt 1 ]]; then
                    echo -e "${ICON_ERROR} [$current_index/${#app_details[@]}] $(_uninstall_display_text "$app_name")${GRAY}, $reason${NC}"
                else
                    echo -e "${ICON_ERROR} $(_uninstall_display_text "$app_name") failed: $reason"
                fi
                if [[ -n "${suggestion:-}" ]]; then
                    echo -e "${GRAY}   ${ICON_REVIEW} ${suggestion}${NC}"
                fi
            fi

            failed_count=$((failed_count + 1))
            failed_items+=("$app_name:$reason:${suggestion:-}")
        fi
    done
}

# Phase 5+6: assemble the post-removal summary block (success line, failed
# apps, system extension / Background Items / still-running warnings) and emit
# it as a single summary block.
# Reads:  success_count, failed_count, failed_items, success_items,
#         total_size_freed, system_extension_warning_apps,
#         review_only_system_leftovers,
#         background_items_warning_apps, daemon_guidance, running_at_uninstall_apps
_batch_render_summary() {
    # Summary
    local freed_display
    freed_display=$(bytes_to_human "$((total_size_freed * 1024))")

    local summary_status="success"
    local -a summary_details=()

    if [[ $success_count -gt 0 ]]; then
        local success_text="app"
        [[ $success_count -gt 1 ]] && success_text="apps"
        local success_line="Removed ${success_count} ${success_text}"
        if is_uninstall_dry_run; then
            success_line="Would remove ${success_count} ${success_text}"
        fi
        if [[ -n "$freed_display" ]]; then
            if [[ "${MOLE_DELETE_MODE:-permanent}" == "trash" ]]; then
                # Bytes in the Trash are not free until it is emptied, so a
                # Trash run states the size without claiming it was freed.
                # Mole Mac made the same correction (uninstall.summary.freed).
                success_line+=" · ${GREEN}${freed_display}${NC}"
            elif is_uninstall_dry_run; then
                success_line+=", would free ${GREEN}${freed_display}${NC}"
            else
                success_line+=", freed ${GREEN}${freed_display}${NC}"
            fi
        fi

        # Format app list with max 3 per line.
        if [[ ${#success_items[@]} -gt 0 ]]; then
            local idx=0
            local is_first_line=true
            local current_line=""

            for success_path in "${success_items[@]}"; do
                local display_name
                display_name=$(basename "$success_path")
                display_name="${display_name%.[aA][pP][pP]}"
                # PlayCover bundles are named after their bundle id (#1715).
                if [[ "${success_path%/*}" == "$(mole_playcover_apps_dir)" && -n "${success_names[$idx]:-}" ]]; then
                    display_name="${success_names[$idx]}"
                fi
                local display_item="${GREEN}${display_name}${NC}"

                if ((idx % 3 == 0)); then
                    if [[ -n "$current_line" ]]; then
                        summary_details+=("$current_line")
                    fi
                    if [[ "$is_first_line" == true ]]; then
                        current_line="${success_line}: $display_item"
                        is_first_line=false
                    else
                        current_line="$display_item"
                    fi
                else
                    current_line="$current_line, $display_item"
                fi
                idx=$((idx + 1))
            done
            if [[ -n "$current_line" ]]; then
                summary_details+=("$current_line")
            fi
        else
            summary_details+=("$success_line")
        fi
    fi

    if [[ $failed_count -gt 0 ]]; then
        summary_status="warn"

        local failed_names=()
        for item in "${failed_items[@]}"; do
            local name
            name=$(_uninstall_display_text "${item%%:*}")
            failed_names+=("$name")
        done
        local failed_list="${failed_names[*]}"

        local reason_summary="could not be removed"
        local suggestion_text=""
        if [[ $failed_count -eq 1 ]]; then
            # Extract reason and suggestion from format: app:reason:suggestion
            local item="${failed_items[0]}"
            local without_app="${item#*:}"
            local first_reason="${without_app%%:*}"
            local first_suggestion="${without_app#*:}"

            # If suggestion is same as reason, there was no suggestion part
            # Also check if suggestion is empty
            if [[ "$first_suggestion" != "$first_reason" && -n "$first_suggestion" ]]; then
                suggestion_text="${GRAY}${ICON_REVIEW} ${first_suggestion}${NC}"
            fi

            case "$first_reason" in
                still*running*) reason_summary="is still running" ;;
                remove*failed*) reason_summary="could not be removed" ;;
                permission*denied*) reason_summary="permission denied" ;;
                owned*by*) reason_summary="$first_reason, try with sudo" ;;
                *) reason_summary="$first_reason" ;;
            esac
        fi
        summary_details+=("${ICON_LIST} Failed: ${RED}${failed_list}${NC} ${reason_summary}")
        if [[ -n "$suggestion_text" ]]; then
            summary_details+=("$suggestion_text")
        fi
    fi

    if [[ $success_count -eq 0 && $failed_count -eq 0 ]]; then
        summary_status="info"
        summary_details+=("No applications were uninstalled.")
    fi

    if [[ ${#review_only_system_leftovers[@]} -gt 0 ]]; then
        # Deliberately not a warning. Uninstall never removes system-level paths,
        # so keeping them is the designed outcome of a successful uninstall, not
        # an incomplete one; marking the run "incomplete" told users something
        # went wrong when nothing had. The paths are named because a count alone
        # gives the user nothing to act on once the preview has scrolled away.
        # No generic advice line.
        # Crash reports can be many and need no follow-up, so they stay a count.
        local kept_count=${#review_only_system_leftovers[@]}
        local kept_label="paths"
        [[ $kept_count -eq 1 ]] && kept_label="path"
        summary_details+=("${ICON_REVIEW} Kept ${kept_count} system-level ${kept_label}, which uninstall doesn't remove:")
        local kept_path kept_reports=0
        for kept_path in "${review_only_system_leftovers[@]}"; do
            if [[ "$kept_path" == /Library/Logs/DiagnosticReports/* ]]; then
                kept_reports=$((kept_reports + 1))
                continue
            fi
            kept_path=$(_uninstall_display_text "$(mole_tilde_path "$kept_path")")
            # Summary lines use echo -e, so keep backslashes in paths literal.
            summary_details+=("${GRAY}${ICON_SUBLIST}${NC} ${kept_path//\\/\\\\}")
        done
        if [[ $kept_reports -gt 0 ]]; then
            local report_label="reports"
            [[ $kept_reports -eq 1 ]] && report_label="report"
            summary_details+=("${GRAY}${ICON_SUBLIST}${NC} ${kept_reports} diagnostic ${report_label} in /Library/Logs/DiagnosticReports")
        fi
    fi

    if [[ ${#system_extension_warning_apps[@]} -gt 0 ]]; then
        local ext_list=""
        local idx
        for ((idx = 0; idx < ${#system_extension_warning_apps[@]}; idx++)); do
            [[ $idx -gt 0 ]] && ext_list+=", "
            ext_list+="$(_uninstall_display_text "${system_extension_warning_apps[idx]}")"
        done

        summary_details+=("${ICON_REVIEW} System extensions may remain after removal: ${YELLOW}${ext_list}${NC}")
        summary_details+=("${GRAY}${ICON_REVIEW}${NC} Check ${GRAY}System Settings > General > Login Items & Extensions${NC} to remove leftover extensions")
    fi

    if [[ ${#background_items_warning_apps[@]} -gt 0 ]]; then
        local bg_list=""
        local idx
        for ((idx = 0; idx < ${#background_items_warning_apps[@]}; idx++)); do
            [[ $idx -gt 0 ]] && bg_list+=", "
            bg_list+="$(_uninstall_display_text "${background_items_warning_apps[idx]}")"
        done

        summary_details+=("${ICON_REVIEW} Background item still running for ${YELLOW}${bg_list}${NC}, turn it off in ${GRAY}System Settings > Login Items & Extensions${NC}")
    fi

    if [[ ${#daemon_guidance[@]} -gt 0 ]]; then
        summary_details+=("${daemon_guidance[@]}")
    fi

    if [[ ${#running_at_uninstall_apps[@]} -gt 0 ]]; then
        local running_list=""
        local idx
        for ((idx = 0; idx < ${#running_at_uninstall_apps[@]}; idx++)); do
            [[ $idx -gt 0 ]] && running_list+=", "
            running_list+="$(_uninstall_display_text "${running_at_uninstall_apps[idx]}")"
        done

        summary_details+=("${ICON_REVIEW} Still running during uninstall, files removed but process kept alive: ${YELLOW}${running_list}${NC}")
        summary_details+=("${GRAY}${ICON_REVIEW}${NC} Quit the app to free its in-memory copy; reinstalling before quitting may behave oddly")
    fi

    local title="Uninstall complete"
    if [[ "$summary_status" == "warn" ]]; then
        title="Uninstall incomplete"
    fi
    if is_uninstall_dry_run; then
        title="Uninstall dry run complete"
    fi

    # No blank line here: print_summary_block already opens with one.
    print_summary_block "$title" "${summary_details[@]}"
    printf '\n'
}

# Batch uninstall with single confirmation. Orchestrates the four phases
# (scan, preview/confirm, execute, summary) and manages the cross-phase
# shared state, the SIGINT/SIGTERM trap, sudo keepalive, and the deferred
# Dock / LaunchServices refresh.
# brew autoremove prints one "Uninstalling <keg>... (<files>, <size>)" line per
# formula it removes. Homebrew does the removal, so record each keg here.
_batch_log_brew_autoremove() {
    local output="$1" line keg
    while IFS= read -r line; do
        line="${line#==> }"
        [[ "$line" == "Uninstalling "*"... ("* ]] || continue
        keg="${line#Uninstalling }"
        keg="${keg%%... (*}"
        [[ "$keg" == /* ]] || continue
        log_operation "${MOLE_CURRENT_COMMAND:-uninstall}" "REMOVED" "$keg" "brew autoremove"
    done <<< "$output"
}

# An app's system extension outlives the app: macOS keeps it activated under
# /Library/SystemExtensions/<UUID>/ until it is removed in System Settings or
# with systemextensionsctl, and Mole only says so. Driver extensions end in
# .dext, not .systemextension: Logitech G HUB's HID filter and audio override
# stayed activated with no warning (#2131).
_uninstall_leaves_system_extension() {
    local bundle_id="$1" root="${2:-/Library/SystemExtensions}" extension_path=""
    mole_is_reverse_dns_bundle_id "$bundle_id" && [[ -d "$root" ]] || return 1
    while IFS= read -r -d '' extension_path; do
        mole_name_starts_with_bundle_id_boundary "$extension_path" "$bundle_id" && return 0
    done < <(command find "$root" -maxdepth 3 \( -name "*.systemextension" -o -name "*.dext" \) -print0 2> /dev/null)
    return 1
}

batch_uninstall_applications() {
    local total_size_freed=0

    # shellcheck disable=SC2154
    if [[ ${#selected_apps[@]} -eq 0 ]]; then
        log_warning "No applications selected for uninstallation"
        return 0
    fi

    local old_trap_int old_trap_term
    old_trap_int=$(trap -p INT)
    old_trap_term=$(trap -p TERM)

    _cleanup_sudo_keepalive() {
        if command -v stop_sudo_session > /dev/null 2>&1; then
            stop_sudo_session
        fi
    }

    _restore_uninstall_traps() {
        _cleanup_sudo_keepalive
        if [[ -n "$old_trap_int" ]]; then
            # eval: restore previous trap captured by $(trap -p INT)
            eval "$old_trap_int"
        else
            trap - INT
        fi
        if [[ -n "$old_trap_term" ]]; then
            # eval: restore previous trap captured by $(trap -p TERM)
            eval "$old_trap_term"
        else
            trap - TERM
        fi
    }

    _abort_uninstall_batch() {
        # stop_inline_spinner erases the spinner line on stderr; silencing it
        # left "Uninstalling X..." on screen after an abort.
        stop_inline_spinner || true
        unset MOLE_UNINSTALL_MODE
        _restore_uninstall_traps
    }

    # SIGINT/SIGTERM during a phase helper would normally `return 130` out of
    # the helper only; without an explicit signal flag the orchestrator would
    # cheerfully run the next phase. The trap sets _batch_interrupted so the
    # orchestrator can check after each helper and bail out the way the
    # pre-refactor inline implementation did.
    local _batch_interrupted=0

    # Trap to clean up spinner, sudo keepalive, and uninstall mode on interrupt
    trap 'stop_inline_spinner 2>/dev/null; _cleanup_sudo_keepalive; unset MOLE_UNINSTALL_MODE; echo ""; _restore_uninstall_traps; _batch_interrupted=1; return 130' INT TERM

    # Pre-scan: running apps, sudo needs, size.
    local -a running_apps=()
    local -a sudo_apps=()
    local -a brew_cask_apps=()
    local -a blocked_apps=()
    local -a manual_removal_apps=()
    local -a leftover_notes=()
    local total_estimated_size=0
    local -a app_details=()

    local _batch_scan_stage="application inspection"
    local _batch_scan_app_name=""
    local _scan_rc=0
    _batch_scan_app_details || _scan_rc=$?
    if [[ $_batch_interrupted -eq 1 ]]; then
        _abort_uninstall_batch
        return 130
    fi
    if mole_rc_timeout_or_signal "$_scan_rc"; then
        _abort_uninstall_batch
        # A signal already echoed through the INT/TERM trap; a timeout has
        # said nothing yet, and a silent exit is unreportable (#1340).
        if mole_rc_timeout "$_scan_rc"; then
            log_error "The uninstall scan timed out before finishing; nothing was removed"
        fi
        return "$_scan_rc"
    elif [[ $_scan_rc -ne 0 ]]; then
        _abort_uninstall_batch
        log_error "Could not finish the uninstall scan ($_batch_scan_stage, exit $_scan_rc); nothing was removed"
        local brew_failure=""
        if [[ "$_batch_scan_stage" == "Homebrew ownership check" ]] &&
            brew_failure=$(_mole_brew_failure_line 2> /dev/null); then
            log_info "Homebrew itself failed: $brew_failure; fix Homebrew, then retry mo uninstall"
        elif [[ "$_batch_scan_stage" == "Homebrew ownership check" ]]; then
            log_info "'$_batch_scan_app_name' matches a Homebrew cask brew cannot read; run brew info --cask <cask>, fix or untap it, then retry mo uninstall --debug"
        else
            log_info "Run mo uninstall --debug to see which scan failed"
        fi
        return 1
    fi

    if [[ ${#app_details[@]} -eq 0 ]]; then
        _abort_uninstall_batch
        return 1
    fi

    local _confirm_rc=0
    _batch_preview_and_confirm || _confirm_rc=$?
    if [[ $_batch_interrupted -eq 1 ]]; then
        _abort_uninstall_batch
        return 130
    fi
    if mole_rc_timeout_or_signal "$_confirm_rc"; then
        _abort_uninstall_batch
        return "$_confirm_rc"
    fi
    case $_confirm_rc in
        0) ;;
        2)
            _abort_uninstall_batch
            return 0
            ;;
        3)
            _abort_uninstall_batch
            return 1
            ;;
        4)
            _abort_uninstall_batch
            return 0
            ;;
        *)
            _abort_uninstall_batch
            return 1
            ;;
    esac

    # Perform uninstallations with per-app progress feedback
    local success_count=0 failed_count=0
    local brew_apps_removed=0 # Track successful brew uninstalls for silent autoremove
    local -a failed_items=()
    local -a success_items=()
    local -a success_names=()
    local -a success_dock_targets=()
    local -a system_extension_warning_apps=()
    local -a review_only_system_leftovers=()
    local -a review_only_system_leftover_keys=()
    # Apps whose process was still running after the kill ladder. We do not
    # abort the uninstall for these: macOS allows deleting a running bundle
    # (the process keeps using its mmap'd code), but we warn the user so they
    # know to quit/relaunch the lingering process.
    local -a running_at_uninstall_apps=()

    local _batch_exec_app_name=""
    local _batch_exec_stage=""
    local _execute_rc=0
    _batch_execute_removals || _execute_rc=$?
    if [[ $_batch_interrupted -eq 1 ]]; then
        _abort_uninstall_batch
        return 130
    fi
    # A signal already echoed through the INT/TERM trap. Anything else must
    # name the app and step, or the run ends on a bare spinner line.
    if [[ $_execute_rc -ge 128 ]]; then
        _abort_uninstall_batch
        return "$_execute_rc"
    elif [[ $_execute_rc -ne 0 ]]; then
        _abort_uninstall_batch
        if mole_rc_timeout "$_execute_rc"; then
            log_error "Uninstall stopped at ${_batch_exec_app_name}: ${_batch_exec_stage} timed out; apps after it were not touched"
        else
            log_error "Uninstall stopped at ${_batch_exec_app_name} during ${_batch_exec_stage} (exit ${_execute_rc}); apps after it were not touched"
        fi
        log_info "Run mo uninstall --debug to see which step failed"
        return 1
    fi

    # Detect background jobs that survived the uninstall (System Settings >
    # Login Items & Extensions). Modern SMAppService helpers are not removable
    # via osascript and Apple has no public CLI to delete individual BTM
    # records, so we only detect + warn. Detection is launchctl-only: it needs
    # no privileges, while sfltool dumpbtm pops the macOS "sfltool wants to
    # make changes" admin-password dialog on every batch.
    local -a background_items_warning_apps=() daemon_guidance=()
    if [[ ${#success_items[@]} -gt 0 ]] && ! is_uninstall_dry_run; then
        _uninstall_match_loaded_background_items "${app_details[@]}" -- "${success_items[@]}"
    fi

    _batch_render_summary
    local references_rc=0
    _batch_report_configuration_references || references_rc=$?
    if [[ $references_rc -ne 0 ]]; then
        _abort_uninstall_batch
        return "$references_rc"
    fi

    # Run brew autoremove silently in background to avoid interrupting UX.
    if [[ $brew_apps_removed -gt 0 && "${MOLE_DRY_RUN:-0}" != "1" ]]; then
        # This background job never needs terminal input. Keeping its stdin
        # attached lets the Perl timeout fallback hand off the controlling tty
        # and suspend the foreground uninstall prompt with SIGTTIN.
        (
            autoremove_output=$(HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 NONINTERACTIVE=1 \
                run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" brew autoremove 2>&1) || true
            _batch_log_brew_autoremove "$autoremove_output"
        ) > /dev/null 2>&1 < /dev/null &
        disown $! 2> /dev/null || true
    fi

    # Clean up Dock entries for uninstalled apps.
    if [[ $success_count -gt 0 && ${#success_dock_targets[@]} -gt 0 ]]; then
        if is_uninstall_dry_run; then
            log_info "[DRY RUN] Would refresh LaunchServices and update Dock entries"
        else
            # LaunchServices refresh uses run_with_timeout. It is best-effort
            # background work, so it must never own the tty.
            (
                remove_apps_from_dock "${success_dock_targets[@]}" > /dev/null 2>&1 || true
                refresh_launch_services_after_uninstall > /dev/null 2>&1 || true
            ) > /dev/null 2>&1 < /dev/null &
            disown $! 2> /dev/null || true
        fi
    fi

    _cleanup_sudo_keepalive

    # Disable uninstall mode
    unset MOLE_UNINSTALL_MODE

    _restore_uninstall_traps
    unset -f _abort_uninstall_batch
    unset -f _restore_uninstall_traps

    total_size_cleaned=$((total_size_cleaned + total_size_freed))
    # Callers turn this into the exit status, so a script that runs
    # `mo uninstall` sees a failed app (Mole CLI (Windows) exits 1 the same way).
    MOLE_UNINSTALL_FAILED_APPS=$((${MOLE_UNINSTALL_FAILED_APPS:-0} + failed_count))
    unset failed_items
}
