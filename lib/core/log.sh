#!/bin/bash
# Void - Logging System
# Centralized logging with rotation support

set -euo pipefail

# Prevent multiple sourcing
if [[ -n "${VOID_LOG_LOADED:-}" ]]; then
    return 0
fi
readonly VOID_LOG_LOADED=1

# Ensure base.sh is loaded for colors and icons
if [[ -z "${VOID_BASE_LOADED:-}" ]]; then
    if [[ -z "${_VOID_CORE_DIR:-}" ]]; then
        _void_src="${BASH_SOURCE[0]}"
        _void_dir="${_void_src%/*}"
        [[ "$_void_dir" == "$_void_src" ]] && _void_dir="."
        _VOID_CORE_DIR="$(cd "$_void_dir" && pwd)"
        unset _void_src _void_dir
    fi
    # shellcheck source=lib/core/base.sh
    source "$_VOID_CORE_DIR/base.sh"
fi

# ============================================================================
# Logging Configuration
# ============================================================================

readonly LOG_FILE="${HOME}/Library/Logs/void/void.log"
readonly DEBUG_LOG_FILE="${HOME}/Library/Logs/void/void_debug_session.log"
readonly OPERATIONS_LOG_FILE="${HOME}/Library/Logs/void/operations.log"
readonly LOG_MAX_SIZE_DEFAULT=1048576   # 1MB
readonly OPLOG_MAX_SIZE_DEFAULT=5242880 # 5MB

# Strip group/other permissions from existing regular audit log files without
# adding owner-write bits, so an intentionally read-only 0444 log stays
# unwritable (0400) and write failures still surface.
_void_restrict_audit_log_permissions() {
    local -a targets=()
    local path
    for path in "$@"; do
        if [[ -f "$path" && ! -L "$path" ]]; then
            targets+=("$path")
        fi
    done
    if [[ ${#targets[@]} -gt 0 ]]; then
        chmod go-rwx "${targets[@]}" 2> /dev/null || true
    fi
}

# Ensure a private user-owned audit log exists (0600 on creation) and strip
# group/other bits on existing files without adding owner-write bits.
_void_ensure_private_file() {
    local raw_path="$1"
    [[ -n "$raw_path" ]] || return 0

    local target_path="$raw_path"
    if [[ "$target_path" == "~"* ]]; then
        target_path="${target_path/#\~/$HOME}"
    fi

    [[ ! -L "$target_path" ]] || return 0

    if [[ ! -e "$target_path" ]]; then
        local parent_dir="."
        if [[ "$target_path" == */* ]]; then
            parent_dir="${target_path%/*}"
            [[ -n "$parent_dir" ]] || parent_dir="/"
        fi
        ensure_user_dir "$parent_dir"
        (
            umask 077
            ensure_user_file "$target_path"
        )
        return 0
    fi

    ensure_user_file "$target_path"
    _void_restrict_audit_log_permissions "$target_path"
}

# Ensure log directory and file exist with correct ownership.
# Do not eagerly create operations.log before the first write: leaving it
# absent after rotation prevents a concurrent startup from recreating a 0-byte
# file that another rotating process would move over the .old archive.
ensure_user_file "$LOG_FILE"

# ============================================================================
# Log Rotation
# ============================================================================

# Existing writable logs need no mkdir/touch before each synchronous append.
# Missing files and privileged ownership repair retain the original setup path.
# EUID avoids forking id(1) once per log line.
_void_prepare_log_append() {
    if [[ -f "$1" && -w "$1" && ${EUID:-0} -ne 0 ]]; then
        return 0
    fi
    if [[ "$1" == "$OPERATIONS_LOG_FILE" ]]; then
        _void_ensure_private_file "$1"
    else
        ensure_user_file "$1"
    fi
}

# Surface audit-log write failures once per session. operations.log and
# deletions.log are what support reads after a reported deletion; a write
# that fails quietly (root-owned file from an earlier sudo run, ENOSPC, a
# read-only volume) leaves no trail and no hint that it is missing.
_void_warn_log_broken() {
    [[ -n "${_VOID_DELETE_LOG_WARNED:-}" ]] && return 0
    _VOID_DELETE_LOG_WARNED=1
    export _VOID_DELETE_LOG_WARNED
    printf 'Warning: audit log unavailable (%s). Forensic trail incomplete this session.\n' "$1" >&2
}

# Append one or more pre-escaped lines to a private audit log.
# Avoids forking a subshell on the hot path when the log already exists
# (umask only affects file creation); falls back to a umask 077 subshell only
# when the file does not exist yet (first write or right after rotation).
_void_append_private_lines() {
    local file_path="$1"
    shift

    [[ ! -L "$file_path" ]] || return 1
    if [[ -e "$file_path" ]]; then
        {
            printf '%s\n' "$@" >> "$file_path"
        } 2> /dev/null
    else
        (
            umask 077
            printf '%s\n' "$@" >> "$file_path"
        ) 2> /dev/null
    fi
}

append_log_line() {
    local file_path="$1"
    local line="${2:-}"

    if [[ "$file_path" == "$OPERATIONS_LOG_FILE" ]]; then
        if [[ -L "$file_path" ]]; then
            _void_warn_log_broken "symlink: $file_path"
            return 0
        fi
        _void_escape_log_value line "$line"
        _void_prepare_log_append "$file_path" 2> /dev/null || true
        _void_append_private_lines "$file_path" "$line" ||
            _void_warn_log_broken "write to: $file_path"
        return 0
    fi
    _void_prepare_log_append "$file_path"
    printf '%s\n' "$line" >> "$file_path" 2> /dev/null || true
}

append_log_lines() {
    local file_path="$1"
    shift

    if [[ "$file_path" == "$OPERATIONS_LOG_FILE" ]]; then
        if [[ -L "$file_path" ]]; then
            _void_warn_log_broken "symlink: $file_path"
            return 0
        fi
        _void_prepare_log_append "$file_path" 2> /dev/null || true
        local record
        local -a operation_records=()
        for record in "$@"; do
            _void_escape_log_value record "$record"
            operation_records+=("$record")
        done
        _void_append_private_lines "$file_path" "${operation_records[@]+"${operation_records[@]}"}" ||
            _void_warn_log_broken "write to: $file_path"
        return 0
    fi
    _void_prepare_log_append "$file_path"
    printf '%s\n' "$@" >> "$file_path" 2> /dev/null || true
}

# Rotate an audit log (operations.log or deletions.log) once it exceeds
# max_size. Skips non-writable logs, symlinks, and non-regular .old targets
# (such as a directory or symlink at .old). Uses `mv -f` so a read-only 0400
# .old archive never prompts on a PTY, and does not eagerly recreate a 0-byte
# replacement file so concurrent rotations hit ENOENT instead of clobbering
# .old; the next write creates the log at 0600.
_void_rotate_audit_log() {
    local log_file="$1"
    local max_size="$2"

    if [[ -f "$log_file" && ! -L "$log_file" && -w "$log_file" && -s "$log_file" ]]; then
        if [[ ! -L "${log_file}.old" ]] && { [[ ! -e "${log_file}.old" ]] || [[ -f "${log_file}.old" ]]; }; then
            local size
            size=$(get_file_size "$log_file")
            if [[ "$size" -gt "$max_size" ]]; then
                mv -f "$log_file" "${log_file}.old" 2> /dev/null || true
            fi
        fi
    fi

    _void_restrict_audit_log_permissions "$log_file" "${log_file}.old"
}

# Rotate log file if it exceeds maximum size
rotate_log_once() {
    # Skip if already checked this session
    [[ -n "${VOID_LOG_ROTATED:-}" ]] && return 0
    export VOID_LOG_ROTATED=1

    local max_size="$LOG_MAX_SIZE_DEFAULT"
    if [[ -s "$LOG_FILE" ]]; then
        local size
        size=$(get_file_size "$LOG_FILE")
        if [[ "$size" -gt "$max_size" ]]; then
            mv "$LOG_FILE" "${LOG_FILE}.old" 2> /dev/null || true
            ensure_user_file "$LOG_FILE"
        fi
    fi

    # Rotate operations log (5MB limit)
    if [[ "${VO_NO_OPLOG:-}" != "1" ]]; then
        _void_rotate_audit_log "$OPERATIONS_LOG_FILE" "$OPLOG_MAX_SIZE_DEFAULT"
    fi

    # Rotate deletions log (5MB limit, same cap as operations.log).
    # Never create deletions.log eagerly when it does not exist yet.
    local deletions_log="${VOID_DELETE_LOG:-${HOME}/Library/Logs/void/deletions.log}"
    if [[ -e "$deletions_log" || -e "${deletions_log}.old" ]]; then
        _void_rotate_audit_log "$deletions_log" "$OPLOG_MAX_SIZE_DEFAULT"
        export _VOID_DELETE_LOG_ROTATED_PATH="$deletions_log"
    fi
}

# ============================================================================
# Logging Functions
# ============================================================================

# Get current timestamp (centralized for consistency)
get_timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

# Any log row printed inside a section counts as section activity; without
# this, a section whose rows come only from log_* helpers is misdetected as
# idle and end_section/start_section reclaim lines that hold real output.
_log_mark_section_activity() {
    # Purge deliberately gives note_activity a different export side effect.
    # Update the stable section state directly so logging never dispatches to
    # a source-order-selected command implementation.
    if [[ "${TRACK_SECTION:-0}" == "1" ]]; then
        SECTION_ACTIVITY=1
    fi
}

# Log informational message
log_info() {
    echo -e "${BLUE}$1${NC}"
    _log_mark_section_activity
    local timestamp
    timestamp=$(get_timestamp)
    append_log_line "$LOG_FILE" "[$timestamp] INFO: $1"
    if [[ "${VO_DEBUG:-}" == "1" ]]; then
        append_log_line "$DEBUG_LOG_FILE" "[$timestamp] INFO: $1"
    fi
}

# Log success message
log_success() {
    echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $1"
    _log_mark_section_activity
    local timestamp
    timestamp=$(get_timestamp)
    append_log_line "$LOG_FILE" "[$timestamp] SUCCESS: $1"
    if [[ "${VO_DEBUG:-}" == "1" ]]; then
        append_log_line "$DEBUG_LOG_FILE" "[$timestamp] SUCCESS: $1"
    fi
}

# shellcheck disable=SC2329
log_warning() {
    echo -e "${YELLOW}$1${NC}"
    _log_mark_section_activity
    local timestamp
    timestamp=$(get_timestamp)
    append_log_line "$LOG_FILE" "[$timestamp] WARNING: $1"
    if [[ "${VO_DEBUG:-}" == "1" ]]; then
        append_log_line "$DEBUG_LOG_FILE" "[$timestamp] WARNING: $1"
    fi
}

# Record a warning in void.log without printing it, for diagnostics the
# terminal deliberately stays quiet about, such as a skipped owner timeout.
log_warning_to_file() {
    local timestamp
    timestamp=$(get_timestamp)
    append_log_line "$LOG_FILE" "[$timestamp] WARNING: $1"
    if [[ "${VO_DEBUG:-}" == "1" ]]; then
        append_log_line "$DEBUG_LOG_FILE" "[$timestamp] WARNING: $1"
    fi
}

# shellcheck disable=SC2329
log_error() {
    echo -e "${YELLOW}${ICON_ERROR}${NC} $1" >&2
    _log_mark_section_activity
    local timestamp
    timestamp=$(get_timestamp)
    append_log_line "$LOG_FILE" "[$timestamp] ERROR: $1"
    if [[ "${VO_DEBUG:-}" == "1" ]]; then
        append_log_line "$DEBUG_LOG_FILE" "[$timestamp] ERROR: $1"
    fi
}

# shellcheck disable=SC2329
debug_log() {
    if [[ "${VO_DEBUG:-}" == "1" ]]; then
        printf '%b%s\n' "${GRAY}[DEBUG]${NC} " "$*" >&2
        local timestamp
        timestamp=$(get_timestamp)
        append_log_line "$DEBUG_LOG_FILE" "[$timestamp] DEBUG: $*"
    fi
}

# Invisible format marks some app bundles put in their names: WhatsApp's
# display name and every localized one start with U+200E (U+200F in Arabic).
# Terminal.app draws the mark as a blank cell while get_display_width counts
# it as zero, so the name shifts right and its row falls out of line. Zero-width space,
# the bidi marks (Arabic letter mark included), embeddings, overrides and
# isolates, word joiner and BOM go; ZWJ and ZWNJ stay, since emoji sequences and
# Persian names need them. Byte escapes, because /bin/bash 3.2 leaves $'\u...'
# as literal text.
readonly _VOID_INVISIBLE_MARKS=(
    $'\xe2\x80\x8b' $'\xe2\x80\x8e' $'\xe2\x80\x8f' $'\xd8\x9c'
    $'\xe2\x80\xaa' $'\xe2\x80\xab' $'\xe2\x80\xac' $'\xe2\x80\xad' $'\xe2\x80\xae'
    $'\xe2\x81\xa0' $'\xe2\x81\xa6' $'\xe2\x81\xa7' $'\xe2\x81\xa8' $'\xe2\x81\xa9'
    $'\xef\xbb\xbf'
)

# Sets the variable named by $1 to $2 without those marks, for rendering only
# (void_terminal_safe_text applies it to everything it returns);
# stored names, matching and caches keep the bytes the bundle gave. A name that
# is nothing but marks keeps them, so a row never renders empty. No subshell.
void_strip_invisible_marks() {
    local _strip_value="$2" _strip_mark
    if [[ "$_strip_value" == *[![:ascii:]]* ]]; then
        for _strip_mark in "${_VOID_INVISIBLE_MARKS[@]}"; do
            _strip_value="${_strip_value//"$_strip_mark"/}"
        done
        [[ -n "$_strip_value" ]] || _strip_value="$2"
    fi
    printf -v "$1" '%s' "$_strip_value"
}

void_terminal_safe_text_into() {
    local _void_mts_dest="$1"
    local _void_mts_val="${2:-}"
    # Most names hold no control byte; skip the two tr processes for them.
    if [[ "$_void_mts_val" == *[[:cntrl:]]* ]]; then
        _void_mts_val=$(printf '%s' "$_void_mts_val" |
            LC_ALL=C tr '\r\n\t' '   ' |
            LC_ALL=C tr '\001-\010\013\014\016-\037\177' '?') || _void_mts_val=""
    fi
    void_strip_invisible_marks _void_mts_val "$_void_mts_val"
    printf -v "$_void_mts_dest" '%s' "$_void_mts_val"
}

void_terminal_safe_text() {
    local _void_mts_out=""
    void_terminal_safe_text_into _void_mts_out "${1:-}"
    printf '%s' "$_void_mts_out"
}

# Phase-level performance timing, gated behind VO_DEBUG=1.
# Uses perl for millisecond precision; falls back to date +%s.
debug_timer_start() {
    [[ "${VO_DEBUG:-}" != "1" ]] && return 0
    local varname="$1"
    local ts
    ts=$(perl -MTime::HiRes -e 'printf "%.3f\n", Time::HiRes::time()' 2> /dev/null || date +%s)
    # eval: indirect write by name; bash 3.2 has no nameref
    eval "$varname=$ts"
}

debug_timer_end() {
    [[ "${VO_DEBUG:-}" != "1" ]] && return 0
    local label="$1"
    local start_var="$2"
    local start_ts
    # eval: indirect read by name; bash 3.2 has no nameref
    eval "start_ts=\$$start_var"
    [[ -z "$start_ts" ]] && return 0
    local end_ts
    end_ts=$(perl -MTime::HiRes -e 'printf "%.3f\n", Time::HiRes::time()' 2> /dev/null || date +%s)
    local elapsed
    elapsed=$(perl -e "printf '%.3f', $end_ts - $start_ts" 2> /dev/null || echo "$((end_ts - start_ts))")
    debug_log "PERF [$label] ${elapsed}s"
}

# ============================================================================
# Operation Logging (Enabled by default)
# ============================================================================
# Records all file operations for user troubleshooting
# Disable with VO_NO_OPLOG=1

oplog_enabled() {
    [[ "${VO_NO_OPLOG:-}" != "1" ]]
}

# Session ownership is exported by the invoking shell. Workers that source
# common.sh inherit it; a new session always replaces it, including in a
# child shell. Marker-less commands retain their existing log format.
_VOID_OPLOG_RUN_ID="${_VOID_OPLOG_RUN_ID:-}"
_VOID_OPLOG_RUN_COMMAND="${_VOID_OPLOG_RUN_COMMAND:-}"
_VOID_OPLOG_RUN_DRY="${_VOID_OPLOG_RUN_DRY:-}"

# Write the command field into the caller's variable without a per-record
# subshell. Session markers and batched operations share this same format.
# A dry-run session names its command `<command>-dry-run`, so a preview never
# reads as a real run in vo history, Void Mac or a support diagnostic. Every
# reader accepts that token as a command name; a word added anywhere else in
# the marker would break their fixed marker grammar.
operation_log_command() {
    local _void_log_output="$1" _void_log_command="$2"
    if [[ "$_void_log_command" == "$_VOID_OPLOG_RUN_COMMAND" && -n "$_VOID_OPLOG_RUN_ID" ]]; then
        [[ "$_VOID_OPLOG_RUN_DRY" == "1" ]] && _void_log_command+="-dry-run"
        printf -v "$_void_log_output" '%s run=%s' "$_void_log_command" "$_VOID_OPLOG_RUN_ID"
    else
        printf -v "$_void_log_output" '%s' "$_void_log_command"
    fi
}

# Stream one removed-item event to a front end (Void.app) without writing the
# audit log. One line on stderr; tabs and newlines in a path or detail are
# folded to spaces so one item is always one line.
void_progress_removed() {
    [[ -n "${VOID_PROGRESS_STREAM:-}" ]] || return 0
    local event_path="${1:-}" event_detail="${2:-}"
    [[ -n "$event_path" ]] || return 0
    if [[ "$event_path" == *$'\t'* || "$event_path" == *$'\n'* ]]; then
        event_path="${event_path//$'\t'/ }"
        event_path="${event_path//$'\n'/ }"
    fi
    if [[ "$event_detail" == *$'\t'* || "$event_detail" == *$'\n'* ]]; then
        event_detail="${event_detail//$'\t'/ }"
        event_detail="${event_detail//$'\n'/ }"
    fi
    printf '@@VOID_REMOVED\t%s\t%s\n' "$event_path" "$event_detail" >&2 || true
}

# Log an operation to the operations log file
# Usage: log_operation <command> <action> <path> [detail]
# Example: log_operation "clean" "REMOVED" "/path/to/file" "15.2MB"
# Example: log_operation "clean" "SKIPPED" "/path/to/file" "whitelist"
# Example: log_operation "uninstall" "REMOVED" "/Applications/App.app" "150MB"
log_operation() {
    # Allow disabling via environment variable
    oplog_enabled || return 0

    local command="${1:-unknown}" # clean/uninstall/optimize/purge
    local action="${2:-UNKNOWN}"  # REMOVED/SKIPPED/FAILED/REBUILT
    local path="${3:-}"
    local detail="${4:-}"

    # Skip if no path provided
    [[ -z "$path" ]] && return 0

    local timestamp
    timestamp=$(get_timestamp)

    local log_command
    operation_log_command log_command "$command"
    local log_line="[$timestamp] [$log_command] $action $path"
    [[ -n "$detail" ]] && log_line+=" ($detail)"

    # Machine-readable stream for front ends: one line per removed item, with
    # the path and the human size recorded in the audit log. Slim records
    # "REBUILT" with "removed Intel code, <size>"; the stream sends the size as
    # the detail so a front end can show what each item freed.
    if [[ -n "${VOID_PROGRESS_STREAM:-}" ]]; then
        case "$action" in
            REMOVED)
                void_progress_removed "$path" "$detail"
                ;;
            REBUILT)
                if [[ "$detail" == "removed Intel code, "* ]]; then
                    void_progress_removed "$path" "${detail#removed Intel code, }"
                fi
                ;;
        esac
    fi

    append_log_line "$OPERATIONS_LOG_FILE" "$log_line"
}

# Log session start marker
# Usage: log_operation_session_start <command>
log_operation_session_start() {
    export _VOID_OPLOG_RUN_ID="" _VOID_OPLOG_RUN_COMMAND="" _VOID_OPLOG_RUN_DRY=""
    oplog_enabled || return 0

    local command="${1:-void}"
    local timestamp
    timestamp=$(get_timestamp)
    # Timestamp, shell pid and native random values avoid a new dependency or
    # scratch file. The identity remains opaque to readers.
    export _VOID_OPLOG_RUN_ID="${timestamp//[!0-9]/}-$$-$RANDOM-$RANDOM"
    export _VOID_OPLOG_RUN_COMMAND="$command"
    [[ "${VOID_DRY_RUN:-0}" == "1" ]] && export _VOID_OPLOG_RUN_DRY=1
    local log_command
    operation_log_command log_command "$command"

    append_log_lines \
        "$OPERATIONS_LOG_FILE" \
        "" \
        "# ========== $log_command session started at $timestamp =========="
}

# shellcheck disable=SC2329
log_operation_session_end() {
    local command="${1:-void}" log_command
    operation_log_command log_command "$command"
    # Ownership ends even when the optional end marker is disabled or fails.
    if [[ "$command" == "$_VOID_OPLOG_RUN_COMMAND" ]]; then
        export _VOID_OPLOG_RUN_ID="" _VOID_OPLOG_RUN_COMMAND="" _VOID_OPLOG_RUN_DRY=""
    fi
    oplog_enabled || return 0

    local items="${2:-0}"
    local size="${3:-0}"
    local timestamp
    timestamp=$(get_timestamp)

    local size_human=""
    if [[ "$size" =~ ^[0-9]+$ ]] && [[ "$size" -gt 0 ]]; then
        size_human=$(bytes_to_human "$((size * 1024))" 2> /dev/null || echo "${size}KB")
    else
        size_human="0B"
    fi

    if [[ -n "${VOID_PROGRESS_STREAM:-}" ]]; then
        printf '@@VOID_DONE\t%s\t%s\n' "${items:-0}" "$size_human" >&2 || true
    fi

    append_log_line \
        "$OPERATIONS_LOG_FILE" \
        "# ========== $log_command session ended at $timestamp, $items items, $size_human =========="
}

# Enhanced debug logging for operations
debug_operation_start() {
    local operation_name="$1"
    local operation_desc="${2:-}"

    if [[ "${VO_DEBUG:-}" == "1" ]]; then
        # Output to stderr for immediate feedback
        echo -e "${GRAY}[DEBUG] === $operation_name ===${NC}" >&2
        [[ -n "$operation_desc" ]] && echo -e "${GRAY}[DEBUG] $operation_desc${NC}" >&2

        # Also log to file
        if [[ -n "$operation_desc" ]]; then
            append_log_lines \
                "$DEBUG_LOG_FILE" \
                "" \
                "=== $operation_name ===" \
                "Description: $operation_desc"
        else
            append_log_lines \
                "$DEBUG_LOG_FILE" \
                "" \
                "=== $operation_name ==="
        fi
    fi
}

# Log detailed operation information
debug_operation_detail() {
    local detail_type="$1" # e.g., "Method", "Target", "Expected Outcome"
    local detail_value="$2"

    if [[ "${VO_DEBUG:-}" == "1" ]]; then
        # Output to stderr
        echo -e "${GRAY}[DEBUG] $detail_type: $detail_value${NC}" >&2

        # Also log to file
        append_log_line "$DEBUG_LOG_FILE" "$detail_type: $detail_value"
    fi
}

# Log individual file action with metadata
debug_file_action() {
    local action="$1" # e.g., "Would remove", "Removing"
    local file_path="$2"
    local file_size="${3:-}"
    local file_age="${4:-}"

    if [[ "${VO_DEBUG:-}" == "1" ]]; then
        local msg="  * $file_path"
        [[ -n "$file_size" ]] && msg+=", $file_size"
        [[ -n "$file_age" ]] && msg+=", ${file_age} days old"

        # Output to stderr
        echo -e "${GRAY}[DEBUG] $action: $msg${NC}" >&2

        # Also log to file
        append_log_line "$DEBUG_LOG_FILE" "$action: $msg"
    fi
}

# Log risk level for operations
debug_risk_level() {
    local risk_level="$1" # LOW, MEDIUM, HIGH
    local reason="$2"

    if [[ "${VO_DEBUG:-}" == "1" ]]; then
        local color="$GRAY"
        case "$risk_level" in
            LOW) color="$GREEN" ;;
            MEDIUM) color="$YELLOW" ;;
            HIGH) color="$RED" ;;
        esac

        # Output to stderr with color
        echo -e "${GRAY}[DEBUG] Risk Level: ${color}${risk_level}${GRAY}, $reason${NC}" >&2

        # Also log to file
        echo "Risk Level: $risk_level, $reason" >> "$DEBUG_LOG_FILE" 2> /dev/null || true
    fi
}

# Log system information for debugging
log_system_info() {
    # Only allow once per session
    [[ -n "${VOID_SYS_INFO_LOGGED:-}" ]] && return 0
    export VOID_SYS_INFO_LOGGED=1

    # Reset debug log file for this new session
    ensure_user_file "$DEBUG_LOG_FILE"
    if ! : > "$DEBUG_LOG_FILE" 2> /dev/null; then
        echo -e "${YELLOW}${ICON_WARNING}${NC} Debug log not writable: $DEBUG_LOG_FILE" >&2
    fi

    # Start block in debug log file
    {
        echo "----------------------------------------------------------------------"
        echo "Void Debug Session, $(date '+%Y-%m-%d %H:%M:%S')"
        echo "----------------------------------------------------------------------"
        echo "User: $USER"
        echo "Hostname: $(hostname)"
        echo "Architecture: $(uname -m)"
        echo "Kernel: $(uname -r)"
        if command -v sw_vers > /dev/null; then
            echo "macOS: $(sw_vers -productVersion), $(sw_vers -buildVersion)"
        fi
        echo "Shell: ${SHELL:-unknown}, ${TERM:-unknown}"

        # Check sudo status non-interactively (skip in test mode)
        if [[ "${VOID_TEST_MODE:-0}" == "1" || "${VOID_TEST_NO_AUTH:-0}" == "1" ]]; then
            echo "Sudo Access: Skipped (test mode)"
        elif sudo -n true 2> /dev/null; then
            echo "Sudo Access: Active"
        else
            echo "Sudo Access: Required"
        fi
        echo "----------------------------------------------------------------------"
    } >> "$DEBUG_LOG_FILE" 2> /dev/null || true

    # Notification to stderr
    echo -e "${GRAY}[DEBUG] Debug logging enabled. Session log: $DEBUG_LOG_FILE${NC}" >&2
}

# ============================================================================
# Formatted Output
# ============================================================================

# Print formatted summary block
print_summary_block() {
    local heading=""
    local -a details=()
    local saw_heading=false

    # Parse arguments
    for arg in "$@"; do
        if [[ "$saw_heading" == "false" ]]; then
            saw_heading=true
            heading="$arg"
        else
            details+=("$arg")
        fi
    done

    local _tw
    _tw=$(tput cols 2> /dev/null || echo 70)
    [[ "$_tw" =~ ^[0-9]+$ ]] || _tw=70
    [[ $_tw -gt 70 ]] && _tw=70
    local divider
    divider=$(printf '%*s' "$_tw" '' | tr ' ' '=')

    # Print with dividers
    echo ""
    echo "$divider"
    if [[ -n "$heading" ]]; then
        echo -e "${BLUE}${heading}${NC}"
    fi

    # Print details
    for detail in "${details[@]}"; do
        [[ -z "$detail" ]] && continue
        echo -e "${detail}"
    done
    echo "$divider"

    # If debug mode is on, remind user about the log file location
    if [[ "${VO_DEBUG:-}" == "1" ]]; then
        echo -e "${GRAY}Debug session log saved to:${NC} ${DEBUG_LOG_FILE}"
    fi
}

# ============================================================================
# Initialize Logging
# ============================================================================

# Perform log rotation check on module load. When a child shell inherits
# VOID_LOG_ROTATED=1 (possibly under a new HOME), still tighten an existing
# operations.log without duplicating the chmod run during rotate_log_once.
if [[ -z "${VOID_LOG_ROTATED:-}" ]]; then
    rotate_log_once
elif [[ "${VO_NO_OPLOG:-}" != "1" ]]; then
    _void_restrict_audit_log_permissions "$OPERATIONS_LOG_FILE"
fi

# If debug mode is enabled, log system info immediately
if [[ "${VO_DEBUG:-}" == "1" ]]; then
    log_system_info
fi
