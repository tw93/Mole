#!/bin/bash
# Developer Tools Cleanup Module
set -euo pipefail

# Owner commands follow configured roots, so lexical policy alone cannot
# protect a cache reached through a directory alias. Resolve the existing
# prefix even when the owner has not created the final cache directory yet.
owner_cache_root_is_safe() {
    local cache_root="${1%/}"
    validate_path_for_deletion "$cache_root" > /dev/null 2>&1 || return $?
    is_path_whitelisted "$cache_root" && return 1

    local existing="$cache_root" suffix="" physical_root=""
    while [[ ! -e "$existing" ]]; do
        [[ ! -L "$existing" && "$existing" != / && -n "$existing" ]] || return 1
        suffix="/${existing##*/}$suffix"
        existing="${existing%/*}"
        [[ -n "$existing" ]] || existing=/
    done
    [[ -d "$existing" ]] || return 1
    physical_root=$(cd -P "$existing" 2> /dev/null && pwd -P) || return $?
    physical_root="${physical_root%/}$suffix"
    validate_path_for_deletion "$physical_root" > /dev/null 2>&1 || return $?
    is_path_whitelisted "$physical_root" && return 1
    return 0
}

# Tool cache helper (respects DRY_RUN and whitelist).
# Args:
#   $1 = description (display name)
#   $2 = cache path to check against whitelist (empty string to skip check)
#   $3+ = command to run
# Returns the signal status when the owner command was interrupted, or the
# pending clean cancellation without running anything; callers propagate it.
# Size of an owner cache root for the before/after row total. Prints nothing
# and fails for a root outside HOME, a link, a missing folder or a sizing
# timeout, so the row falls back to no size instead of a guessed one.
_owner_cache_size_kb() {
    local root="$1"
    [[ -n "$root" && "$root" == "$HOME"/* && -d "$root" && ! -L "$root" ]] || return 1
    declare -f get_cleanup_path_size_kb > /dev/null 2>&1 || return 1
    local size_kb="" size_rc=0
    size_kb=$(get_cleanup_path_size_kb "$root" 2> /dev/null) || size_rc=$?
    # An interrupt while measuring is handed back so no owner command starts.
    mole_rc_signal "$size_rc" && return "$size_rc"
    [[ $size_rc -eq 0 ]] || return 1
    [[ "$size_kb" =~ ^[0-9]+$ ]] || return 1
    echo "$size_kb"
}

# Seconds an owner command may take to reset a cache it just measured. A reset
# unlinks every file, so the time it needs grows with the cache: on an Intel Mac
# (macOS 12.7.6) `go clean -modcache` took 31.1s for 2.86GB in 96,649 files,
# right after a size walk like the one this row runs first, while the flat 20s
# budget stopped a user's 2.3GB module cache about halfway on every run. The
# budget allows 30MB/s, under a third of that measured rate, bounded between
# MOLE_TIMEOUT_PKG_CLEANUP_SEC and 300s so a very large or wedged cache still
# cannot hang unbounded; an unmeasured size ($1 empty) keeps that flat budget.
_owner_clean_budget_sec() {
    local size_kb="${1:-}"
    local floor="$MOLE_TIMEOUT_PKG_CLEANUP_SEC"
    local min_kb_per_sec=30720
    local max_sec=300
    if [[ ! "$size_kb" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$floor"
        return 0
    fi
    local scaled=$(((size_kb + min_kb_per_sec - 1) / min_kb_per_sec))
    if [[ $scaled -gt $max_sec ]]; then
        scaled=$max_sec
    fi
    # The floor may be fractional when overridden; compare whole seconds.
    local floor_whole="${floor%%.*}"
    [[ "$floor_whole" =~ ^[0-9]+$ ]] || floor_whole=0
    if [[ $scaled -gt $((10#$floor_whole)) ]]; then
        printf '%s\n' "$scaled"
    else
        printf '%s\n' "$floor"
    fi
}

clean_tool_cache() {
    local description="$1"
    local cache_path="$2"
    shift 2

    local pending_clean_cancel="${MOLE_CLEAN_CANCEL_STATUS:-0}"
    if mole_rc_timeout_or_signal "$pending_clean_cancel"; then
        return "$pending_clean_cancel"
    fi

    if [[ -n "$cache_path" ]] && is_path_whitelisted "$cache_path"; then
        if [[ "$DRY_RUN" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} $description · would skip (whitelist)"
            note_activity
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $description · skipped (whitelist)"
            note_activity
        fi
        log_operation "${MOLE_CURRENT_COMMAND:-clean}" "SKIPPED" "$cache_path" "whitelist"
        return 0
    fi

    if [[ -n "$cache_path" && "${1:-}" != ":" ]]; then
        local root_rc=0
        owner_cache_root_is_safe "$cache_path" || root_rc=$?
        mole_rc_signal "$root_rc" && return "$root_rc"
        if [[ $root_rc -ne 0 ]]; then
            debug_log "$description kept: cache root is protected or unresolved"
            log_operation "${MOLE_CURRENT_COMMAND:-clean}" "SKIPPED" "$cache_path" "protected or unresolved cache root"
            return 0
        fi
    fi

    if [[ "$DRY_RUN" != "true" ]]; then
        local command_rc=0
        if [[ -t 1 ]]; then
            start_section_spinner "Cleaning $description..."
        fi
        # The owner command reports nothing Mole can parse, so the row measures
        # its root before and after and counts only what disappeared. Roots
        # outside HOME (the Nix store) are too large to walk twice.
        local size_before_kb="" size_rc=0
        if [[ "${1:-}" != ":" ]]; then
            size_before_kb=$(_owner_cache_size_kb "$cache_path") || size_rc=$?
        fi
        if mole_rc_signal "$size_rc"; then
            [[ -t 1 ]] && stop_section_spinner
            _mole_record_clean_cancellation "$size_rc" "$description"
            return "$size_rc"
        fi
        [[ $size_rc -eq 0 ]] || size_before_kb=""
        "$@" > /dev/null 2>&1 || command_rc=$?
        # Record a successful owner cleanup before result sizing can be interrupted.
        if [[ $command_rc -eq 0 && "${1:-}" != ":" ]]; then
            log_operation "${MOLE_CURRENT_COMMAND:-clean}" "REMOVED" "${cache_path:-$description}" "owner command: $description"
        fi
        local freed_kb=0 after_rc=0
        if [[ $command_rc -eq 0 && -n "$size_before_kb" ]]; then
            local size_after_kb=0
            if [[ -e "$cache_path" ]]; then
                size_after_kb=$(_owner_cache_size_kb "$cache_path") || after_rc=$?
                [[ $after_rc -eq 0 ]] || size_after_kb=""
            fi
            if [[ -n "$size_after_kb" ]] && ((size_before_kb > size_after_kb)); then
                freed_kb=$((size_before_kb - size_after_kb))
            fi
        fi
        if [[ -t 1 ]]; then
            stop_section_spinner
        fi
        if [[ $command_rc -eq 0 ]]; then
            if ((freed_kb > 0)); then
                echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $description · $(colorize_human_size "$(bytes_to_human_kb "$freed_kb")")"
                mole_add_cleaned_row 0 "$freed_kb"
            else
                echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $description"
            fi
            note_activity
            # Preserve an interruption reported by the sizing child.
            if mole_rc_signal "$after_rc"; then
                _mole_record_clean_cancellation "$after_rc" "$description"
                return "$after_rc"
            fi
        elif ! mole_rc_signal "$command_rc"; then
            # Routine owner failures stay in diagnostics, without a success
            # row or activity marker. A timeout here skips this one tool, and
            # mole.log names it so a slow tool is not left to guesswork.
            # Owners may return errno-derived statuses such as npm's 243.
            # Only a status that names a real signal can cancel later work.
            debug_log "$description: owner command exited $command_rc: $*"
            if mole_rc_timeout "$command_rc"; then
                log_warning_to_file "$description timed out and was skipped: $*"
            fi
        else
            # Ctrl-C while the owner command holds the terminal reaches only
            # the child. Record it and hand it back so no later owner command
            # starts.
            debug_log "$description: owner command interrupted (exit $command_rc): $*"
            _mole_record_clean_cancellation "$command_rc" "$description"
            return "$command_rc"
        fi
    else
        echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} $description · would clean"
        note_activity
    fi
    return 0
}

# A version probe can hold the terminal and receive Ctrl-C on its own.
# Return 0 for available, 1 for the idle-owner fallback, or the signal status.
_dev_cache_owner_available() {
    command -v "$1" > /dev/null 2>&1 || return 1
    local rc=0
    run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$1" --version > /dev/null 2>&1 || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 ]]
}

corepack_process_state() {
    # Node can run Corepack through a package manager shim outside PATH.
    mole_pgrep_any -x corepack -f '(^|[[:space:]]|/)(corepack|pnpm|pnpx|yarn|yarnpkg)([.]c?js)?([[:space:]]|$)'
}

clean_corepack_cache() {
    local default_corepack_home="$HOME/.cache/node/corepack"
    local corepack_home="$default_corepack_home"
    local is_custom_home=false
    if [[ -n "${COREPACK_HOME:-}" ]]; then
        if ! corepack_home=$(_mole_validate_custom_tool_root "$COREPACK_HOME"); then
            debug_log "Skipping unsafe Corepack cache path: $COREPACK_HOME"
            return 0
        fi
        local default_norm=""
        default_norm=$(_mole_normalize_deletion_policy_path "$default_corepack_home")
        if [[ "$corepack_home" != "$default_norm" ]]; then
            is_custom_home=true
        fi
    fi
    # COREPACK_ENABLE_DOWNLOAD_PROMPT=0 mirrors the pnpm path above: without it
    # corepack can stop on an interactive "download? [Y/n]" prompt. Because the
    # call is wrapped with stdout/stderr to /dev/null, that prompt is invisible
    # and the command looks frozen until the timeout fires (seen on a Node setup
    # where corepack is installed; machines without corepack take the else
    # branch and never hit this).
    local owner_rc=0
    COREPACK_ENABLE_NETWORK=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0 _dev_cache_owner_available corepack || owner_rc=$?
    [[ $owner_rc -le 1 ]] || return "$owner_rc"
    if [[ $owner_rc -eq 0 ]]; then
        COREPACK_ENABLE_NETWORK=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0 clean_tool_cache "Corepack cache" "$corepack_home" run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" corepack cache clean || return $?
    else
        # Without the corepack binary, only wipe a relocated COREPACK_HOME when
        # it carries structural proof that Corepack owns that directory.
        if [[ "$is_custom_home" == "true" ]]; then
            if [[ ! -d "$corepack_home/v1" && ! -f "$corepack_home/lastKnownGood.json" ]]; then
                debug_log "Skipping unverified custom Corepack cache path: $corepack_home"
                return 0
            fi
        fi
        _dev_safe_clean_owner_absent_cache corepack_process_state "Corepack" "$corepack_home"/* "Corepack cache"
    fi
}

uv_process_state() {
    mole_pgrep_any -x uv -x uvx
}

bun_process_state() {
    # bunx is a link to bun, and a process keeps the name it was started by.
    mole_pgrep_any -x bun -x bunx
}

# Its folder is named after the product, not a bundle id, so the live-cache
# guard cannot place it. Preview channels install as "Android Studio Preview.app".
# Mole can be run from its own terminal, so ancestors count.
_android_studio_process_state() {
    mole_pgrep_any -a -f '/Android Studio[^/]*[.]app/'
}

# Direct cleanup of a cache whose owner command is unavailable. A running or
# unknown owner keeps it; a guard stop is routine and does not end the step.
_dev_safe_clean_owner_absent_cache() {
    local probe="$1"
    local family="$2"
    shift 2
    local rc=0
    _dev_safe_clean_process_guarded "$probe" "$family" "${*: -1}" "$@" || rc=$?
    [[ $rc -gt 1 ]] || return 0
    return "$rc"
}

# `uv cache prune` deletes everything in its folder that is not uv's, so a
# configured root that holds anything else (UV_CACHE_DIR=~/shared) is left
# alone. The bucket names are uv 0.4 to 0.14's; one a later uv adds keeps the
# cache until it is listed here.
_uv_cache_holds_only_uv_entries() {
    local root="${1%/}" entry
    [[ -e "$root" ]] || return 0
    [[ -d "$root" && -r "$root" && -x "$root" ]] || return 1
    local buckets='archive|archive-metadata|binaries|builds|built-wheels|environments|files|flat-index|git|interpreter|osv|python|sdists|simple|wheels'
    local uv_entry="^(CACHEDIR[.]TAG|[.]gitignore|[.]git|[.]lock|[.]DS_Store|[.]tmp[A-Za-z0-9]{6}|($buckets)-v[0-9]+)\$"
    for entry in "$root"/* "$root"/.[!.]* "$root"/..?*; do
        [[ -e "$entry" || -L "$entry" ]] || continue
        [[ "${entry##*/}" =~ $uv_entry ]] || return 1
    done
    return 0
}

# uv also reads its cache folder from a uv.toml or pyproject.toml where it runs,
# so both uv commands run from / and a project's setting never names the root.
_uv_from_root() {
    (cd / && "$@")
}

clean_uv_cache() {
    local uv_cache_path="$HOME/.cache/uv"
    local owner_rc=0
    _dev_cache_owner_available uv || owner_rc=$?
    [[ $owner_rc -le 1 ]] || return "$owner_rc"
    if [[ $owner_rc -eq 0 ]]; then
        local detected_cache cache_rc=0
        detected_cache=$(_uv_from_root run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" uv cache dir 2> /dev/null) || cache_rc=$?
        mole_rc_signal "$cache_rc" && return "$cache_rc"
        # The owner may use a configured root. A failed lookup is not permission
        # to check the default path and mutate a different one.
        [[ $cache_rc -eq 0 && "$detected_cache" == /* && "$detected_cache" != *$'\n'* ]] || return 0
        uv_cache_path="$detected_cache"
        if ! _uv_cache_holds_only_uv_entries "$uv_cache_path"; then
            debug_log "uv cache kept: $uv_cache_path holds more than uv's own entries"
            log_operation "${MOLE_CURRENT_COMMAND:-clean}" "SKIPPED" "$uv_cache_path" "cache folder holds other files"
            return 0
        fi
        # A long-running uvx holds the cache lock, and prune would wait for it
        # until the owner timeout.
        UV_LOCK_TIMEOUT="$MOLE_TIMEOUT_SHORT_QUERY_SEC" clean_tool_cache "uv cache" "$uv_cache_path" \
            _uv_from_root run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" uv --cache-dir "$uv_cache_path" cache prune || return $?
    else
        # An unresolvable uv is not proof the cache is orphaned: a uv outside
        # Mole's PATH may still hold it, so only a confirmed idle owner clears it.
        _dev_safe_clean_owner_absent_cache uv_process_state "uv" "$uv_cache_path"/* "uv cache"
    fi
}

github_cli_process_state() {
    mole_pgrep_any -x gh
}

_run_github_cli_clear_cache_bound() {
    local cache_path="$1"
    local expected_parent="$2"
    local expected_parent_id="$3"
    local expected_target_id="$4"

    _MOLE_GITHUB_CLI_CLEAR_REASON=""
    local process_state=0
    github_cli_process_state || process_state=$?
    if [[ $process_state -eq 0 ]]; then
        _MOLE_GITHUB_CLI_CLEAR_REASON="owner active"
        return 1
    fi
    if [[ $process_state -ne 1 ]]; then
        _MOLE_GITHUB_CLI_CLEAR_REASON="process state unknown"
        return 1
    fi

    if ! _mole_path_matches_identity \
        "$cache_path" "$expected_parent" "$expected_parent_id" "$expected_target_id"; then
        _MOLE_GITHUB_CLI_CLEAR_REASON="cache path changed"
        return 1
    fi

    local command_status=0
    run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" \
        env XDG_CACHE_HOME="$expected_parent" gh config clear-cache || command_status=$?
    if [[ $command_status -ne 0 ]] && ! mole_rc_timeout_or_signal "$command_status"; then
        _MOLE_GITHUB_CLI_CLEAR_REASON="owner cleanup failed"
    fi
    return "$command_status"
}

clean_github_cli_cache() {
    local cache_root
    if ! cache_root=$(mole_github_cli_cache_root); then
        debug_log "Skipping GitHub CLI cache for unsafe XDG_CACHE_HOME: ${XDG_CACHE_HOME:-<unset>}"
        return 0
    fi

    local cache_path="$cache_root/gh"
    [[ -e "$cache_path" || -L "$cache_path" ]] || return 0
    if [[ ! -d "$cache_path" || -L "$cache_path" ]]; then
        debug_log "Skipping GitHub CLI cache because its cache leaf is not a real directory: $cache_path"
        return 0
    fi

    local cache_parent="${cache_path%/*}"
    local physical_parent
    if [[ ! -d "$cache_parent" ]] ||
        ! physical_parent=$(cd "$cache_parent" 2> /dev/null && pwd -P) ||
        [[ -z "$physical_parent" || "$physical_parent" != /* ]]; then
        debug_log "Skipping GitHub CLI cache because its physical parent could not be verified: $cache_path"
        return 0
    fi
    case "$physical_parent" in
        / | "$HOME")
            debug_log "Skipping GitHub CLI cache because its physical parent is unsafe: $physical_parent"
            return 0
            ;;
    esac
    local physical_cache_path="${physical_parent%/}/${cache_path##*/}"

    if ! _mole_snapshot_path_identity "$physical_cache_path" ||
        [[ "$_MOLE_PATH_SNAPSHOT_PARENT" != "$physical_parent" ]]; then
        debug_log "Skipping GitHub CLI cache because its identity could not be verified: $cache_path"
        return 0
    fi
    local expected_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
    local expected_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    local expected_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"

    if ! validate_path_for_deletion "$cache_path" > /dev/null 2>&1 ||
        ! validate_path_for_deletion "$physical_cache_path" > /dev/null 2>&1; then
        debug_log "Skipping GitHub CLI cache because its path failed deletion policy: $cache_path"
        return 0
    fi

    local whitelist_path=""
    if is_path_whitelisted "$cache_path"; then
        whitelist_path="$cache_path"
    elif is_path_whitelisted "$physical_cache_path"; then
        whitelist_path="$physical_cache_path"
    fi
    if [[ -n "$whitelist_path" ]]; then
        clean_tool_cache "GitHub CLI cache" "$whitelist_path" : || return $?
        return 0
    fi
    if should_protect_path "$cache_path" 2> /dev/null || should_protect_path "$physical_cache_path" 2> /dev/null; then
        debug_log "Skipping protected GitHub CLI cache path: $cache_path"
        return 0
    fi

    command -v gh > /dev/null 2>&1 || return 0
    local _MOLE_CLEAN_GUARD_REASON=""
    if ! mole_clean_process_guard github_cli_process_state "GitHub CLI started"; then
        mole_report_guard_stop "GitHub CLI cache" mole_defer_cleanup_family "GitHub CLI"
        return 0
    fi
    local probe_status=0
    run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        env XDG_CACHE_HOME="$physical_parent" gh config clear-cache --help > /dev/null 2>&1 || probe_status=$?
    if mole_rc_timeout_or_signal "$probe_status"; then
        return "$probe_status"
    fi
    if [[ $probe_status -ne 0 ]]; then
        debug_log "Skipping GitHub CLI cache because gh config clear-cache is unavailable"
        return 0
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} GitHub CLI cache · would clean"
        note_activity
        return 0
    fi

    local _MOLE_GITHUB_CLI_CLEAR_REASON=""
    local clear_status=0
    if [[ -t 1 ]]; then
        start_section_spinner "Cleaning GitHub CLI cache..."
    fi
    _run_github_cli_clear_cache_bound "$physical_cache_path" \
        "$expected_parent" "$expected_parent_id" "$expected_target_id" \
        > /dev/null 2>&1 || clear_status=$?
    if [[ -t 1 ]]; then
        stop_section_spinner
    fi

    if [[ $clear_status -eq 0 ]]; then
        echo -e "  ${GREEN}${ICON_SUCCESS}${NC} GitHub CLI cache"
        note_activity
        log_operation "${MOLE_CURRENT_COMMAND:-clean}" "REMOVED" "$cache_path" "owner command: GitHub CLI cache"
        return 0
    fi
    if mole_rc_timeout_or_signal "$clear_status"; then
        return "$clear_status"
    fi

    case "$_MOLE_GITHUB_CLI_CLEAR_REASON" in
        "owner active")
            mole_defer_cleanup_family "GitHub CLI"
            ;;
        "process state unknown" | "cache path changed" | "owner cleanup failed")
            echo -e "  ${GRAY}${ICON_WARNING}${NC} GitHub CLI cache · stopped (${_MOLE_GITHUB_CLI_CLEAR_REASON})"
            note_activity
            ;;
        *)
            echo -e "  ${GRAY}${ICON_WARNING}${NC} GitHub CLI cache · stopped (owner cleanup failed)"
            note_activity
            ;;
    esac
    return 0
}

# Print each entry of a JSON array of package cache roots (conda's pkgs_dirs,
# micromamba's "package cache"), one per line. Fail when the key is missing,
# is not an array, is empty, or holds anything but an absolute one-line path,
# so a partial answer never authorizes an owner command that cleans them all.
_owner_json_path_list() {
    local json="$1" key="$2" count="" entry="" i=0
    count=$(printf '%s' "$json" | /usr/bin/plutil -extract "$key" raw -expect array -o - - 2> /dev/null) || return 1
    [[ "$count" =~ ^[0-9]+$ && "$count" -gt 0 ]] || return 1
    for ((i = 0; i < count; i++)); do
        # Retain trailing newlines so malformed paths cannot become valid.
        entry=$(
            printf '%s' "$json" | /usr/bin/plutil -extract "$key.$i" raw -expect string -o - - 2> /dev/null || exit $?
            printf '\001'
        ) || return 1
        entry="${entry%$'\001'}"
        entry="${entry%$'\n'}"
        [[ "$entry" == /* && "$entry" != *$'\n'* ]] || return 1
        printf '%s\n' "$entry"
    done
}

conda_cache_whitelisted() {
    local root
    for root in "$@"; do
        [[ -n "$root" ]] || continue
        if is_path_whitelisted "$root" 2> /dev/null || is_path_whitelisted "$root/.mole-cache-guard" 2> /dev/null; then
            return 0
        fi
    done
    return 1
}

clean_conda_metadata_caches() {
    local -a conda_pkg_roots=(
        "$HOME/.conda/pkgs"
        "$HOME/anaconda3/pkgs"
        "$HOME/miniconda3/pkgs"
        "$HOME/miniforge3/pkgs"
        "$HOME/mambaforge/pkgs"
    )
    if conda_cache_whitelisted "${conda_pkg_roots[@]}"; then
        if [[ "$DRY_RUN" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} conda index/tarball/log caches · would skip (whitelist)"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} conda index/tarball/log caches · skipped (whitelist)"
            note_activity
        fi
        return 0
    fi

    if command -v conda > /dev/null 2>&1; then
        # Conda also cleans custom pkgs_dirs. Query `conda info --json` once to
        # verify the binary and validate the complete owner snapshot together.
        local conda_info="" info_rc=0 roots_text="" root=""
        conda_info=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" conda info --json 2> /dev/null) || info_rc=$?
        mole_rc_signal "$info_rc" && return "$info_rc"
        if [[ $info_rc -eq 0 ]]; then
            roots_text=$(_owner_json_path_list "$conda_info" pkgs_dirs) || return 0
            conda_pkg_roots=()
            while IFS= read -r root; do
                conda_pkg_roots+=("$root")
            done <<< "$roots_text"
            conda_cache_whitelisted "${conda_pkg_roots[@]}" && return 0
            for root in "${conda_pkg_roots[@]}"; do
                local root_rc=0
                owner_cache_root_is_safe "$root" || root_rc=$?
                mole_rc_signal "$root_rc" && return "$root_rc"
                [[ $root_rc -eq 0 ]] || return 0
            done
            clean_tool_cache "conda index/tarball/log caches" "${conda_pkg_roots[0]}" \
                run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" conda clean --yes --index-cache --tarballs --logfiles || return $?
            return 0
        fi
    fi

    local root
    for root in "${conda_pkg_roots[@]}"; do
        [[ -d "$root" ]] || continue
        debug_log "Conda package cache present but conda is unavailable, leaving for manual review: $root"
    done
}

micromamba_process_state() {
    # mamba 2 is the same libmamba program under another name.
    mole_pgrep_any -x micromamba -x mamba
}

# Mole runs outside the shell that set micromamba up, which defines a shell
# function rather than a PATH entry. `micromamba shell init` exports MAMBA_EXE,
# Homebrew puts the binary on PATH, the install script (micro.mamba.pm) puts it
# in ~/.local/bin, which a stock macOS PATH lacks, and a ~/micromamba root
# prefix (that script's default) can carry its own copy in bin. Only an absolute path to an executable file counts.
_micromamba_binary() {
    local on_path="" candidate
    on_path=$(command -v micromamba 2> /dev/null) || on_path=""
    for candidate in "${MAMBA_EXE:-}" "$on_path" \
        "$HOME/.local/bin/micromamba" "$HOME/micromamba/bin/micromamba"; do
        [[ "$candidate" == /* && -f "$candidate" && -x "$candidate" ]] || continue
        printf '%s\n' "$candidate"
        return 0
    done
    return 1
}

# Rebind the owner check at the command boundary, after root validation.
# `--yes` answers the only prompt; stdin is closed so nothing can wait on it.
_micromamba_clean_guarded() {
    local _MOLE_CLEAN_GUARD_REASON=""
    mole_clean_process_guard micromamba_process_state "micromamba started" || return 1
    "$@" < /dev/null
}

# micromamba keeps its own package caches (on 2.9, the root prefix's pkgs such
# as ~/micromamba/pkgs or ~/.local/share/mamba/pkgs, plus ~/.mamba/pkgs), which
# the conda row never sees. As for conda, only the download index and the package archives
# go: an environment links the extracted package, never the archive. Unused
# extracted packages (`--packages`) stay, because what counts as unused depends
# on every environment being registered where micromamba looks.
clean_micromamba_caches() {
    local micromamba_bin=""
    micromamba_bin=$(_micromamba_binary) || return 0

    # `micromamba clean` acts on every package cache it is configured with, so
    # validate the complete owner snapshot before authorizing it, as for conda.
    local info="" info_rc=0 roots_text="" root=""
    info=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$micromamba_bin" info --json < /dev/null 2> /dev/null) || info_rc=$?
    mole_rc_signal "$info_rc" && return "$info_rc"
    [[ $info_rc -eq 0 ]] || return 0
    roots_text=$(_owner_json_path_list "$info" "package cache") || return 0
    local -a pkg_roots=()
    while IFS= read -r root; do
        pkg_roots+=("$root")
    done <<< "$roots_text"

    # `micromamba clean` creates every cache folder it lists, so a Mac where
    # micromamba never downloaded a package gets no folders from Mole.
    local first_present=""
    for root in "${pkg_roots[@]}"; do
        if [[ -d "$root" ]]; then
            first_present="$root"
            break
        fi
    done
    [[ -n "$first_present" ]] || return 0

    # One protected cache keeps them all, since the command cleans every one.
    local description="micromamba index/tarball caches"
    for root in "${pkg_roots[@]}"; do
        conda_cache_whitelisted "$root" || continue
        if [[ "$DRY_RUN" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} $description · would skip (whitelist)"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $description · skipped (whitelist)"
        fi
        note_activity
        log_operation "${MOLE_CURRENT_COMMAND:-clean}" "SKIPPED" "$root" "whitelist"
        return 0
    done
    for root in "${pkg_roots[@]}"; do
        local root_rc=0
        owner_cache_root_is_safe "$root" || root_rc=$?
        mole_rc_signal "$root_rc" && return "$root_rc"
        [[ $root_rc -eq 0 ]] || return 0
    done

    local _MOLE_CLEAN_GUARD_REASON=""
    if ! mole_clean_process_guard micromamba_process_state "micromamba started"; then
        mole_report_guard_stop "$description" mole_defer_cleanup_family "micromamba"
        return 0
    fi
    clean_tool_cache "$description" "$first_present" \
        _micromamba_clean_guarded run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" \
        "$micromamba_bin" clean --yes --index-cache --tarballs || return $?
    return 0
}

gradle_daemon_running() {
    # A --no-daemon build can also run inside the CLI or wrapper JVM.
    mole_pgrep_any \
        -f "org.gradle.launcher.daemon" \
        -f 'org[.]gradle[.](launcher[.]GradleMain|wrapper[.]GradleWrapperMain)([[:space:]]|$)' \
        -f '/(gradle-gradle-cli-main-[^/[:space:]]+|gradle-wrapper)[.]jar([[:space:]]|$)' \
        -f "GradleDaemon"
}

# True when a pnpm process is running, or when process state cannot be
# determined (fail closed: skip prune rather than race a live install).
# shellcheck disable=SC2329
pnpm_process_blocks_prune() {
    if ! command -v pgrep > /dev/null 2>&1; then
        return 0
    fi
    # `-x pnpm` only sees the standalone binary. Corepack and npm-installed
    # pnpm run as `node .../pnpm.cjs`, so the guard it was written to be
    # (fail closed while an install is live) never fired for them. Match the
    # invoked program instead, delimited so `pnpm-lock.yaml` in some other
    # process's argv cannot block the prune forever.
    #
    # Capture pgrep's own status: after a failed `if pgrep; then`, $? is the
    # if-statement status (0), not pgrep's 1, which would false-positive block.
    local pgrep_rc=0
    pgrep -f '(^|/)pnpm(\.cjs)?([[:space:]]|$)' > /dev/null 2>&1 || pgrep_rc=$?
    # 0 = running (block), 1 = no match (allow), other = unknown (block).
    [[ $pgrep_rc -ne 1 ]]
}

# Absolute store path without ".." / control characters only.
# shellcheck disable=SC2329
is_safe_pnpm_store_path() {
    local path="${1:-}"
    [[ -n "$path" && "$path" == /* ]] || return 1
    case "$path" in
        *'/../'* | */.. | .. | *$'\n'* | *$'\r'*)
            return 1
            ;;
    esac
    return 0
}

# Emit candidate pnpm binaries already installed locally. Never downloads.
# Order: PATH pnpm first, then the standalone install's PNPM_HOME (default
# ~/Library/pnpm, put on PATH only by the user's shell profile, so a cron,
# launchd or agent run of `mo clean` never saw it and left its store
# unmentioned), then mise versioned installs. Callers dedupe by resolved
# store path (issue #1370).
# shellcheck disable=SC2329
list_installed_pnpm_binaries() {
    local bin=""
    if command -v pnpm > /dev/null 2>&1; then
        # type -P resolves only real files; shell-function stubs (tests) fall
        # back to the bare "pnpm" name still reachable on PATH.
        bin=$(type -P pnpm 2> /dev/null || true)
        if [[ -n "$bin" && -x "$bin" ]]; then
            printf '%s\n' "$bin"
        else
            printf '%s\n' "pnpm"
        fi
    fi

    local home_dir home_bin
    local -a seen_bins=("$bin")
    local -a pnpm_homes=()
    for home_dir in "${PNPM_HOME:-}" "$HOME/Library/pnpm"; do
        [[ -n "$home_dir" ]] || continue
        home_dir="${home_dir%/}"
        [[ -n "$home_dir" ]] || continue
        local seen_home home_already=false
        if [[ ${#pnpm_homes[@]} -gt 0 ]]; then
            for seen_home in "${pnpm_homes[@]}"; do
                [[ "$seen_home" != "$home_dir" ]] || home_already=true
            done
        fi
        [[ "$home_already" == false ]] || continue
        pnpm_homes+=("$home_dir")

        home_bin="$home_dir/pnpm"
        [[ -f "$home_bin" && -x "$home_bin" ]] || continue
        local seen_bin already=false
        for seen_bin in "${seen_bins[@]}"; do
            [[ "$seen_bin" != "$home_bin" ]] || already=true
        done
        [[ "$already" == false ]] || continue
        seen_bins+=("$home_bin")
        printf '%s\n' "$home_bin"
    done

    local mise_root="$HOME/.local/share/mise/installs/pnpm"
    if [[ -d "$mise_root" ]]; then
        local version_dir
        for version_dir in "$mise_root"/*; do
            [[ -d "$version_dir" ]] || continue
            if [[ -x "$version_dir/pnpm" ]]; then
                printf '%s\n' "$version_dir/pnpm"
            fi
        done
    fi

    # pnpm 11+ caches packageManager-pinned pnpm binaries under
    # <PNPM_HOME>/package-manager-store/v*/links/@pnpm/exe/<ver>/<hash>/bin/pnpm.
    # Sort newest semver first so dedupe by store path hits the latest patch first.
    local -a pms_entries=()
    local pms_bin ver_dir ver
    for home_dir in "${pnpm_homes[@]}"; do
        [[ -d "$home_dir/package-manager-store" ]] || continue
        for pms_bin in "$home_dir/package-manager-store"/v*/links/@pnpm/exe/*/*/bin/pnpm; do
            [[ -f "$pms_bin" && -x "$pms_bin" ]] || continue
            local seen_bin pms_already=false
            for seen_bin in "${seen_bins[@]}"; do
                [[ "$seen_bin" != "$pms_bin" ]] || pms_already=true
            done
            [[ "$pms_already" == false ]] || continue
            seen_bins+=("$pms_bin")
            ver_dir="${pms_bin%/*/*/*}"
            ver="${ver_dir##*/}"
            pms_entries+=("${ver}"$'\t'"${pms_bin}")
        done
    done
    if [[ ${#pms_entries[@]} -gt 0 ]]; then
        local _sorted_line
        while IFS= read -r _sorted_line; do
            [[ -n "$_sorted_line" ]] || continue
            printf '%s\n' "${_sorted_line#*$'\t'}"
        done < <(printf '%s\n' "${pms_entries[@]}" | LC_ALL=C sort -t . -k1,1nr -k2,2nr -k3,3nr)
    fi
}

_MOLE_PNPM_STORE_PATHS=()

# Prune every distinct pnpm store generation reachable through an already
# installed matching pnpm binary. Owner command only (plain `store prune`,
# no --force, no raw directory delete). Dedupes by store path so two
# binaries that resolve to the same generation run once (issue #1370).
# shellcheck disable=SC2329
clean_pnpm_stores() {
    _MOLE_PNPM_STORE_PATHS=()
    local pnpm_default_store="$HOME/Library/pnpm/store"

    if pnpm_process_blocks_prune; then
        debug_log "pnpm process running or process state unknown, skipping store prune"
        if [[ "${DRY_RUN:-false}" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} pnpm cache · would skip (pnpm busy)"
            note_activity
        fi
        return 0
    fi

    local -a pnpm_bins=()
    local bin_line
    while IFS= read -r bin_line; do
        [[ -n "$bin_line" ]] || continue
        pnpm_bins+=("$bin_line")
    done < <(list_installed_pnpm_binaries)

    if [[ ${#pnpm_bins[@]} -eq 0 ]]; then
        debug_log "pnpm is unavailable, leaving global pnpm store for manual review: $pnpm_default_store"
        return 0
    fi

    local -a seen_stores=()
    local pruned_any=false
    local pnpm_bin store_path store_identity
    for pnpm_bin in "${pnpm_bins[@]}"; do
        start_section_spinner "Checking pnpm store path..."
        # Corepack may download without prompting; query store path directly
        # under offline settings rather than paying an extra Node startup for --version.
        local store_rc=0
        store_path=$(COREPACK_ENABLE_NETWORK=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0 run_with_timeout \
            "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$pnpm_bin" store path 2> /dev/null) || store_rc=$?
        stop_section_spinner
        mole_rc_signal "$store_rc" && return "$store_rc"
        if [[ $store_rc -ne 0 ]]; then
            debug_log "Skipping unusable pnpm binary: $pnpm_bin"
            continue
        fi

        if ! is_safe_pnpm_store_path "$store_path"; then
            debug_log "Rejecting unsafe or empty pnpm store path from $pnpm_bin: ${store_path:-<empty>}"
            continue
        fi
        store_path="${store_path%/}"

        store_identity=$(mole_path_identity "$store_path")
        if [[ ${#seen_stores[@]} -gt 0 ]] && mole_identity_in_list "$store_identity" "${seen_stores[@]}"; then
            debug_log "pnpm store already scheduled: $store_path"
            continue
        fi
        seen_stores+=("$store_identity")
        _MOLE_PNPM_STORE_PATHS+=("$store_path")

        COREPACK_ENABLE_NETWORK=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0 clean_tool_cache "pnpm cache" "$store_path" run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" env COREPACK_ENABLE_NETWORK=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0 "$pnpm_bin" store prune || return $?
        pruned_any=true
    done

    if [[ "$pruned_any" != "true" ]]; then
        debug_log "No pruneable pnpm store resolved from installed binaries"
    fi
}

# npm/pnpm/yarn/bun caches.
# bun 1.4 runs `bun pm` only inside a project: from a folder with no
# package.json at or above it, `bun pm cache` and `bun pm cache rm` exit 1 with
# "No package.json was found" and touch nothing, so a mo clean started from
# HOME skipped a 577MB cache without a word. Both run from one Mole-owned
# folder that holds only an empty package.json, which bun leaves as it is. That
# also keeps a bunfig.toml in the folder mo clean started from out of the root
# the two agree on; BUN_INSTALL_CACHE_DIR and the global bunfig still apply.
# `bun --cwd` is no way around it, since bun then looks for a script named pm.
_bun_pm_project_dir() {
    local dir
    dir=$(create_temp_dir) || return 1
    printf '{}\n' > "$dir/package.json" || return 1
    printf '%s\n' "$dir"
}

# Rebind the owner check at the command boundary, after root validation.
_bun_pm_cache_rm() {
    local project_dir="$1"
    shift
    local _MOLE_CLEAN_GUARD_REASON=""
    mole_clean_process_guard bun_process_state "bun started" || return 1
    (cd "$project_dir" && "$@")
}

# `bun pm cache rm`, `mise cache clear` and `go clean -modcache` delete everything
# in the configured folder, so one the user picked (GOMODCACHE=~/shared) is handed over
# only when a walk meets nothing but entries the tool writes. The arguments are
# the find test for those entries; the tool's default root, unless it is a link
# to a folder elsewhere, and a whitelisted one, which its row reports, are not
# asked. Returns 0 to go on, 1 to keep the folder,
# a signal status unchanged. Folders holding no file at all pass.
_owner_root_holds_only() {
    local root="$1" default_root="$2" foreign="" rc=0
    shift 2
    [[ -e "$root" ]] || return 0
    [[ -L "$default_root" || ! "$root" -ef "$default_root" ]] || return 0
    ! is_path_whitelisted "$root" || return 0
    foreign=$(cd "$root" 2> /dev/null && MO_DEBUG=0 run_with_timeout "$MOLE_TIMEOUT_HINT_SCAN_SEC" \
        "$FIND_BSD" -E . -mindepth 1 \( "$@" -o -type d -o -type f -name .DS_Store \) \
        -o -print -quit 2> /dev/null < /dev/null) || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -ne 0 || -n "$foreign" ]] || return 0
    debug_log "Cache folder kept, it holds other files or could not be read: $root ($foreign)"
    log_operation "${MOLE_CURRENT_COMMAND:-clean}" "SKIPPED" "$root" "cache folder holds other files"
    return 1
}

# Names from bun 1.1 to 1.5: name@1.2.3@@@1 packages (also below @scope),
# @G@, @GH@ and @T@ sources, @t@, <hex>.git, .bunx-<uid>, links/<package>-<hash>,
# <hash>.npm manifests, and per-package folders that hold only version links.
_bun_cache_root_is_bun_only() {
    local scope='(@[^/@]+/)?'
    _owner_root_holds_only "$1" "$HOME/.bun/install/cache" \
        -type d -regex "\\./(${scope}[^/@]+@[0-9]+\\.[0-9]+\\.[0-9]+[^/]*@@@[0-9]+[^/]*|@(G|GH|T)@[^/]+|@t@|[0-9a-f]{16}\\.git|\\.bunx-[0-9]+|links/[^/]+@[^/]+-[0-9a-f]+)" -prune \
        -o -type f -regex '\./[0-9a-f]+(-[0-9a-f]+)?\.npm' \
        -o -type l -regex "\\./${scope}[^/@]+/[^/]+@@@[0-9]+"
}

_clean_bun_default_cache() {
    local rc=0
    _bun_cache_root_is_bun_only "$HOME/.bun/install/cache" || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 ]] || return 0
    _dev_safe_clean_owner_absent_cache bun_process_state "bun" "$HOME/.bun/install/cache"/* "$1"
}

clean_bun_cache() {
    local bun_default_cache="$HOME/.bun/install/cache"
    local owner_rc=0
    _dev_cache_owner_available bun || owner_rc=$?
    [[ $owner_rc -le 1 ]] || return "$owner_rc"
    if [[ $owner_rc -ne 0 ]]; then
        _clean_bun_default_cache "Bun cache"
        return $?
    fi

    local bun_cache_path="" cache_rc=0 bun_project_dir=""
    bun_project_dir=$(_bun_pm_project_dir) || return 0
    if [[ -t 1 ]]; then start_section_spinner "Checking bun cache path..."; fi
    bun_cache_path=$(cd "$bun_project_dir" && run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" bun pm cache 2> /dev/null) || cache_rc=$?
    if [[ -t 1 ]]; then stop_section_spinner; fi
    mole_rc_signal "$cache_rc" && return "$cache_rc"
    # `bun pm cache rm` clears bun's configured root. A failed lookup is not
    # permission to check the default path and let bun clear a different one.
    [[ $cache_rc -eq 0 && "$bun_cache_path" == /* && "$bun_cache_path" != *$'\n'* ]] || return 0
    bun_cache_path="${bun_cache_path%/}"
    # "/" strips to empty, and clean_tool_cache skips root policy for an empty path.
    [[ -n "$bun_cache_path" ]] || return 0

    local _MOLE_CLEAN_GUARD_REASON="" bun_root_rc=0
    _bun_cache_root_is_bun_only "$bun_cache_path" || bun_root_rc=$?
    mole_rc_signal "$bun_root_rc" && return "$bun_root_rc"
    if [[ $bun_root_rc -ne 0 ]]; then
        : # Not only bun's folder; the default root below is still looked at.
    elif ! is_path_whitelisted "$bun_cache_path" &&
        ! mole_clean_process_guard bun_process_state "bun started"; then
        mole_report_guard_stop "bun cache" mole_defer_cleanup_family "bun"
    else
        clean_tool_cache "bun cache" "$bun_cache_path" \
            _bun_pm_cache_rm "$bun_project_dir" run_with_timeout "$MOLE_TIMEOUT_PKG_LIST_SEC" bun pm cache rm || return $?
    fi

    local bun_cache_physical="$bun_cache_path" bun_default_physical="$bun_default_cache"
    if [[ -d "$bun_cache_physical" ]]; then
        bun_cache_physical=$(cd "$bun_cache_physical" 2> /dev/null && pwd -P) || bun_cache_physical="$bun_cache_path"
    fi
    if [[ -d "$bun_default_physical" ]]; then
        bun_default_physical=$(cd "$bun_default_physical" 2> /dev/null && pwd -P) || bun_default_physical="$bun_default_cache"
    fi
    if [[ "$bun_cache_physical" != "$bun_default_physical" ]]; then
        # Another bun environment may still use the default root.
        _clean_bun_default_cache "Orphaned bun cache"
        return $?
    fi
    return 0
}

# nvm stores the archive separately from the installed Node executable.
# Keep the last copy of any version that could be needed by an offline install.
_nvm_download_is_stale() {
    local archive="$1" root="$HOME/.nvm"
    local parent="${archive%/*}" slug version installed locks metadata format arch
    slug="${parent##*/}"
    version="${slug#node-}"
    version="${version%%-*}"
    [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    [[ "$archive" == "$parent/$slug.tar.xz" || "$archive" == "$parent/$slug.tar.gz" ]] || return 1
    [[ ! -L "$root" && ! -L "$root/.cache" && ! -L "${parent%/*}" && ! -L "$parent" ]] || return 1
    [[ ! -L "$archive" && -f "$archive" && -O "$archive" ]] || return 1
    metadata=$("$STAT_BSD" -f '%l:%m' "$archive" 2> /dev/null) || return 1
    [[ "$metadata" =~ ^1:[1-9][0-9]*$ && ${metadata#*:} -le $_MOLE_NVM_CUTOFF ]] || return 1

    installed="$root/versions/node/$version"
    [[ ! -L "$root/versions" && ! -L "$root/versions/node" && ! -L "$installed" && ! -L "$installed/bin" ]] || return 1
    [[ ! -L "$installed/bin/node" && -f "$installed/bin/node" && -x "$installed/bin/node" ]] || return 1
    [[ ! -L "$installed/bin/npm" || -e "$installed/bin/npm" ]] || return 1
    # An Intel archive may be the only copy kept for Rosetta on an ARM Mac.
    # Check the installed binary without starting it or invoking Xcode tools.
    format=$(LC_ALL=C /usr/bin/file -b "$installed/bin/node" 2> /dev/null) || return 1
    case "$format" in
        'Mach-O 64-bit executable arm64') arch=arm64 ;;
        'Mach-O 64-bit executable x86_64') arch=x64 ;;
        *) return 1 ;;
    esac
    [[ "$parent" == "$root/.cache/src/node-$version" || "$parent" == "$root/.cache/bin/node-$version-darwin-$arch" ]] || return 1

    locks="$root/.cache/locks"
    [[ ! -L "$locks" && ! -e "$locks/$version" && ! -L "$locks/$version" ]] || return 1
    [[ ! -e "$locks" || (-d "$locks" && -x "$locks") ]]
}

_nvm_download_guard_state() {
    # nvm is a shell function. Its subprocesses use the cache path directly.
    local state=0
    mole_pgrep_any -f '/[.]nvm/[.]cache/(bin|src)/node-v' -f '(^|[[:space:]])nvm[[:space:]]+(install|uninstall|cache)' || state=$?
    [[ $state -eq 1 ]] || return "$state"
    if [[ -n "${_MOLE_DEV_GUARDED_PATH:-}" ]]; then
        _nvm_download_is_stale "$_MOLE_DEV_GUARDED_PATH" || return 2
    fi
    return 1
}

# Derive exact archive names from installed versions instead of walking source
# builds or running nvm cache clear, which also removes locks and offline copies.
clean_nvm_downloads() {
    local root="$HOME/.nvm"
    [[ "${NVM_DIR:-$root}" == "$root" && "${NVM_OFFLINE:-0}" != 1 ]] || return 0
    [[ ! -L "$root" && ! -L "$root/.cache" && -d "$root/.cache" ]] || return 0
    [[ ! -L "$root/versions" && ! -L "$root/versions/node" && -d "$root/versions/node" ]] || return 0
    local now installed versions version slug dir archive rc=0
    local -a downloads=()
    now=$(get_epoch_seconds)
    [[ "$now" =~ ^[1-9][0-9]*$ ]] || return 0
    local _MOLE_NVM_CUTOFF=$((now - 30 * 86400))
    local deadline=$((SECONDS + MOLE_TIMEOUT_HINT_SCAN_SEC))
    versions=$(run_with_timeout "$MOLE_TIMEOUT_HINT_SCAN_SEC" "$FIND_BSD" -E "$root/versions/node" \
        -mindepth 1 -maxdepth 1 -type d -regex '.*/v[0-9]+\.[0-9]+\.[0-9]+' -print 2> /dev/null) || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 && -n "$versions" ]] || return 0
    while IFS= read -r installed; do
        [[ $SECONDS -lt $deadline ]] || return 0
        version="${installed##*/}"
        for dir in "src/node-$version" "bin/node-$version-darwin-arm64" "bin/node-$version-darwin-x64"; do
            slug="${dir##*/}"
            for archive in "$root/.cache/$dir/$slug.tar."{xz,gz}; do
                _nvm_download_is_stale "$archive" && downloads+=("$archive")
            done
        done
    done <<< "$versions"
    [[ ${#downloads[@]} -gt 0 ]] || return 0
    local _MOLE_DEV_PROCESS_GUARD_UNKNOWN_REASON="process or cache path state unknown"
    _dev_safe_clean_owner_absent_cache _nvm_download_guard_state "nvm" "${downloads[@]}" "nvm downloads"
}

clean_dev_npm() {
    local npm_default_cache="$HOME/.npm"
    local npm_cache_path="$npm_default_cache"

    if command -v npm > /dev/null 2>&1; then
        start_section_spinner "Checking npm cache path..."
        local npm_cache_rc=0
        npm_cache_path=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" npm config get cache 2> /dev/null) || npm_cache_rc=$?
        stop_section_spinner
        mole_rc_signal "$npm_cache_rc" && return "$npm_cache_rc"

        if [[ $npm_cache_rc -eq 0 ]] && npm_cache_path=$(_mole_validate_custom_tool_root "$npm_cache_path"); then
            clean_tool_cache "npm cache" "$npm_cache_path" run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" npm cache clean --force || return $?
        else
            # Known default residuals below retain their own safe-clean guards;
            # do not run an owner command against an unresolved or unsafe root.
            npm_cache_path="$npm_default_cache"
        fi
    fi

    # Keep _npx: running commands can still read its installed packages.
    local -a npm_residual_dirs=("_cacache" "_logs" "_prebuilds")
    local -a npm_descriptions=("npm cache directory" "npm logs" "npm prebuilds")

    # Clean default npm cache path
    local i
    for i in "${!npm_residual_dirs[@]}"; do
        safe_clean "$npm_default_cache/${npm_residual_dirs[$i]}"/* "${npm_descriptions[$i]}"
    done

    # Normalize paths for comparison (remove trailing slash + resolve symlinked dirs)
    local npm_cache_path_normalized="${npm_cache_path%/}"
    local npm_default_cache_normalized="${npm_default_cache%/}"
    if [[ -d "$npm_cache_path_normalized" ]]; then
        npm_cache_path_normalized=$(cd "$npm_cache_path_normalized" 2> /dev/null && pwd -P) || npm_cache_path_normalized="${npm_cache_path%/}"
    fi
    if [[ -d "$npm_default_cache_normalized" ]]; then
        npm_default_cache_normalized=$(cd "$npm_default_cache_normalized" 2> /dev/null && pwd -P) || npm_default_cache_normalized="${npm_default_cache%/}"
    fi

    # Clean custom npm cache path (if different from default)
    if [[ "$npm_cache_path_normalized" != "$npm_default_cache_normalized" ]]; then
        for i in "${!npm_residual_dirs[@]}"; do
            safe_clean "$npm_cache_path/${npm_residual_dirs[$i]}"/* "${npm_descriptions[$i]} (custom path)"
        done
    fi

    clean_pnpm_stores || return $?
    # dlx is hard-safety whitelisted, which takes the whole pnpm root out of
    # the generic ~/Library/Caches sweep; name the rebuildable metadata here.
    safe_clean "$HOME/Library/Caches/pnpm"/metadata*/* "pnpm metadata cache"
    clean_corepack_cache || return $?
    clean_bun_cache || return $?
    clean_nvm_downloads || return $?

    note_activity
    safe_clean ~/.tnpm/_cacache/* "tnpm cache directory"
    safe_clean ~/.tnpm/_logs/* "tnpm logs"
    # Berry's global archives are installed dependencies loaded directly by
    # Plug'n'Play projects; keep them even when Yarn and Node are not running.
    # Keep the separate Classic download-cache target.
    safe_clean ~/Library/Caches/Yarn/* "Yarn v1 cache"
}
# Resolve a cache root to its physical location and prove that it remains a
# descendant of its owner container. Both directories must be ordinary,
# invoking-user-owned directories; user-managed redirect symlinks are kept.
guarded_dev_cache_root_physical_path() {
    local container_root="${1%/}"
    local cache_root="${2%/}"

    [[ "$container_root" == /* && "$cache_root" == /* ]] || return 1
    [[ ! "$container_root" =~ [[:cntrl:]] && ! "$cache_root" =~ [[:cntrl:]] ]] || return 1
    case "$container_root" in
        *'/../'* | */.. | *'/./'* | */. | *'//'*) return 1 ;;
    esac
    case "$cache_root" in
        *'/../'* | */.. | *'/./'* | */. | *'//'*) return 1 ;;
    esac
    [[ -d "$container_root" && ! -L "$container_root" ]] || return 1
    [[ -d "$cache_root" && ! -L "$cache_root" ]] || return 1

    local physical_container physical_root invoking_uid container_uid root_uid
    physical_container=$(cd -P "$container_root" 2> /dev/null && pwd -P) || return 1
    physical_root=$(cd -P "$cache_root" 2> /dev/null && pwd -P) || return 1
    [[ "$physical_container" != "/" ]] || return 1
    case "$physical_root" in
        "$physical_container"/*) ;;
        *) return 1 ;;
    esac

    invoking_uid=$(get_invoking_uid 2> /dev/null) || return 1
    [[ "$invoking_uid" =~ ^[0-9]+$ ]] || return 1
    container_uid=$($STAT_BSD -f%u "$physical_container" 2> /dev/null) || return 1
    root_uid=$($STAT_BSD -f%u "$physical_root" 2> /dev/null) || return 1
    [[ "$container_uid" == "$invoking_uid" && "$root_uid" == "$invoking_uid" ]] || return 1
    should_protect_path "$cache_root" && return 1
    should_protect_path "$physical_root" && return 1

    printf '%s\n' "$physical_root"
}

# Compound sink-time guard for rebuildable developer caches. It rechecks both
# process ownership and the container/root/leaf identities immediately before
# safe_remove, so a path swap after discovery cannot redirect deletion.
guarded_dev_cache_cleanup_state() {
    local process_state=0
    "$_MOLE_DEV_CACHE_PROCESS_PROBE" || process_state=$?
    [[ $process_state -eq 1 ]] || return "$process_state"

    local physical_now=""
    physical_now=$(guarded_dev_cache_root_physical_path \
        "$_MOLE_DEV_CACHE_CONTAINER" "$_MOLE_DEV_CACHE_ROOT") || return 2
    [[ "$physical_now" == "$_MOLE_DEV_CACHE_PHYSICAL" ]] || return 2
    _mole_path_matches_identity \
        "$_MOLE_DEV_CACHE_CONTAINER" \
        "$_MOLE_DEV_CACHE_CONTAINER_PARENT" \
        "$_MOLE_DEV_CACHE_CONTAINER_PARENT_ID" \
        "$_MOLE_DEV_CACHE_CONTAINER_TARGET_ID" || return 2
    _mole_path_matches_identity \
        "$_MOLE_DEV_CACHE_ROOT" \
        "$_MOLE_DEV_CACHE_ROOT_PARENT" \
        "$_MOLE_DEV_CACHE_ROOT_PARENT_ID" \
        "$_MOLE_DEV_CACHE_ROOT_TARGET_ID" || return 2

    local guarded_path="${_MOLE_DEV_GUARDED_PATH:-}"
    if [[ -n "$guarded_path" ]]; then
        [[ ! -L "$guarded_path" ]] || return 2
        _mole_snapshot_path_identity "$guarded_path" || return 2
        [[ "$_MOLE_PATH_SNAPSHOT_PARENT" == "$physical_now" ]] || return 2

        local leaf_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
        local leaf_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
        local leaf_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
        physical_now=$(guarded_dev_cache_root_physical_path \
            "$_MOLE_DEV_CACHE_CONTAINER" "$_MOLE_DEV_CACHE_ROOT") || return 2
        [[ "$physical_now" == "$_MOLE_DEV_CACHE_PHYSICAL" ]] || return 2
        _mole_path_matches_identity \
            "$_MOLE_DEV_CACHE_ROOT" \
            "$_MOLE_DEV_CACHE_ROOT_PARENT" \
            "$_MOLE_DEV_CACHE_ROOT_PARENT_ID" \
            "$_MOLE_DEV_CACHE_ROOT_TARGET_ID" || return 2

        _MOLE_SAFE_CLEAN_BOUND_PATH="$guarded_path"
        _MOLE_SAFE_CLEAN_EXPECTED_PARENT="$leaf_parent"
        _MOLE_SAFE_CLEAN_EXPECTED_PARENT_ID="$leaf_parent_id"
        _MOLE_SAFE_CLEAN_EXPECTED_TARGET_ID="$leaf_target_id"
    fi
    return 1
}

clean_guarded_dev_cache_root() {
    local container_root="${1%/}"
    local cache_root="${2%/}"
    local process_probe="$3"
    local family="$4"
    local display_name="$5"
    shift 5
    [[ $# -gt 0 ]] || return 0
    mole_cleanup_targets_exist "$@" || return 0

    local _MOLE_CLEAN_GUARD_REASON=""
    if ! mole_clean_process_guard "$process_probe" "$family started"; then
        mole_report_guard_stop "$display_name" mole_defer_cleanup_family "$family"
        return 0
    fi

    local physical_root=""
    if ! physical_root=$(guarded_dev_cache_root_physical_path "$container_root" "$cache_root"); then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (cache path unsafe)"
        note_activity
        return 0
    fi

    if ! _mole_snapshot_path_identity "$container_root"; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (cache path unsafe)"
        note_activity
        return 0
    fi
    local container_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
    local container_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    local container_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
    if ! _mole_snapshot_path_identity "$cache_root"; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (cache path unsafe)"
        note_activity
        return 0
    fi
    local root_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
    local root_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    local root_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"

    local _MOLE_DEV_CACHE_CONTAINER="$container_root"
    local _MOLE_DEV_CACHE_ROOT="$cache_root"
    local _MOLE_DEV_CACHE_PHYSICAL="$physical_root"
    local _MOLE_DEV_CACHE_CONTAINER_PARENT="$container_parent"
    local _MOLE_DEV_CACHE_CONTAINER_PARENT_ID="$container_parent_id"
    local _MOLE_DEV_CACHE_CONTAINER_TARGET_ID="$container_target_id"
    local _MOLE_DEV_CACHE_ROOT_PARENT="$root_parent"
    local _MOLE_DEV_CACHE_ROOT_PARENT_ID="$root_parent_id"
    local _MOLE_DEV_CACHE_ROOT_TARGET_ID="$root_target_id"
    local _MOLE_DEV_CACHE_PROCESS_PROBE="$process_probe"
    local _MOLE_DEV_PROCESS_GUARD_UNKNOWN_REASON="process or cache path state unknown"
    local clean_rc=0
    _dev_safe_clean_process_guarded \
        guarded_dev_cache_cleanup_state \
        "$family" \
        "$display_name" \
        "$@" \
        "$display_name" || clean_rc=$?
    [[ $clean_rc -eq 1 ]] && return 0
    return "$clean_rc"
}

pyinstaller_build_process_state() {
    mole_pgrep_any \
        -x pyinstaller \
        -f "[p]yinstaller" \
        -f "[P]yInstaller"
}

clean_pyinstaller_bincache() {
    local container_root="$HOME/Library/Application Support"
    local cache_root="$container_root/pyinstaller"
    [[ -d "$cache_root" || -L "$cache_root" ]] || return 0

    local -a candidates=()
    local candidate
    for candidate in "$cache_root"/bincache*; do
        [[ -e "$candidate" || -L "$candidate" ]] || continue
        [[ ! -L "$candidate" ]] || continue
        candidates+=("$candidate")
    done
    [[ ${#candidates[@]} -gt 0 ]] || return 0

    clean_guarded_dev_cache_root \
        "$container_root" \
        "$cache_root" \
        pyinstaller_build_process_state \
        "PyInstaller" \
        "PyInstaller binary cache" \
        "${candidates[@]}"
}

clang_module_cache_process_state() {
    local xcode_state=0
    xcode_build_tooling_process_state || xcode_state=$?
    [[ $xcode_state -eq 1 ]] || return "$xcode_state"
    mole_pgrep_any \
        -x clang \
        -x clangd \
        -x swiftc \
        -x sourcekit-lsp \
        -x SourceKitService
}

clean_clang_module_cache() {
    local darwin_user_cache=""
    local resolver_rc=0
    darwin_user_cache=$(mole_darwin_user_cache_root) || resolver_rc=$?
    if [[ $resolver_rc -ne 0 ]]; then
        if mole_rc_timeout "$resolver_rc"; then
            debug_log "Skipping Clang module cache: DARWIN_USER_CACHE_DIR lookup timed out"
            return 0
        fi
        mole_rc_signal "$resolver_rc" && return "$resolver_rc"
        return 0
    fi

    local cache_root="$darwin_user_cache/clang"
    [[ -d "$cache_root" || -L "$cache_root" ]] || return 0
    local -a candidates=()
    local candidate
    for candidate in "$cache_root"/* "$cache_root"/.[!.]* "$cache_root"/..?*; do
        [[ -e "$candidate" || -L "$candidate" ]] || continue
        [[ ! -L "$candidate" ]] || continue
        candidates+=("$candidate")
    done
    [[ ${#candidates[@]} -gt 0 ]] || return 0

    clean_guarded_dev_cache_root \
        "$darwin_user_cache" \
        "$cache_root" \
        clang_module_cache_process_state \
        "Clang" \
        "Clang module cache" \
        "${candidates[@]}"
}

# Python/pip ecosystem caches.
clean_dev_python() {
    # Check pip3 is functional and resolve its cache dir in a single Python launch
    if command -v pip3 > /dev/null 2>&1; then
        local pip_cache_path pip_cache_rc=0
        pip_cache_path=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" pip3 cache dir 2> /dev/null) || pip_cache_rc=$?
        mole_rc_signal "$pip_cache_rc" && return "$pip_cache_rc"
        if [[ $pip_cache_rc -eq 0 && "$pip_cache_path" == /* && "$pip_cache_path" != *$'\n'* ]]; then
            clean_tool_cache "pip cache" "$pip_cache_path" run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" pip3 cache purge || return $?
        fi
    fi
    safe_clean ~/.pyenv/cache/* "pyenv cache"
    safe_clean ~/.cache/poetry/* "Poetry cache"
    # ~/Library/Caches/pypoetry is Poetry's macOS cache root, and its
    # virtualenvs child holds the live interpreters every project points at, so
    # that child is hard-safety whitelisted. Whitelisting a nested path also
    # protects its parent, which takes the whole root out of the generic
    # user-cache sweep and the rebuildable siblings with it. Name those
    # siblings here: artifacts holds built wheels and cache holds repository
    # downloads, both of which Poetry refetches, while virtualenvs stays.
    safe_clean ~/Library/Caches/pypoetry/artifacts/* "Poetry artifacts cache"
    safe_clean ~/Library/Caches/pypoetry/cache/* "Poetry package cache"
    # PDM's installed packages and project plugins are whitelisted the same
    # way, so name the caches `pdm cache clear` empties.
    safe_clean ~/Library/Caches/pdm/hashes/* ~/Library/Caches/pdm/http/* \
        ~/Library/Caches/pdm/wheels/* ~/Library/Caches/pdm/metadata/* "PDM cache"
    clean_uv_cache || return $?
    safe_clean ~/.cache/ruff/* "Ruff cache"
    safe_clean ~/.cache/mypy/* "MyPy cache"
    safe_clean ~/.pytest_cache/* "Pytest cache"
    clean_pyinstaller_bincache
    # Jupyter runtime files hold active kernel/server connections, not caches.
    # Hugging Face, PyTorch, TensorFlow and Weights & Biases keep downloaded
    # model weights, datasets and run artifacts here. Their roots are not
    # blanket caches: Hugging Face's own prune warns that interruption can
    # corrupt its cache, while the other roots mix reusable payloads with run
    # state. Keep all four off the automatic delete path.
    clean_conda_metadata_caches || return $?
    clean_micromamba_caches
}

go_cache_process_state() {
    local cache_kind="${1:-GOMODCACHE}"
    # Go documents GOCACHE as safe for multiple local processes. The module
    # cache's whole-root RemoveAll has no equivalent operation-wide lock, so
    # only that root needs the active owner-process gate.
    [[ "$cache_kind" == "GOCACHE" ]] && return 1
    mole_pgrep_any -x go -x gopls
}

# Modules sit in <path>@v<version> folders, everything else below cache/.
_go_modcache_root_is_go_only() {
    _owner_root_holds_only "$1" "$HOME/go/pkg/mod" \
        -type d -regex '\./(cache/(download|vcs)|([^/]+/)*[^/]+@v[0-9][^/]*)' -prune \
        -o -type f -regex '\./cache/lock'
}

# Resolve an owner-reported Go cache root to a stable physical directory. A
# custom Go root is allowed, but broad home/cache parents, protected paths, and
# directories not owned by the invoking user fail closed. A leaf symlink is
# accepted only because the owner command receives the resolved physical root
# and both identities are rebound immediately before it runs.
go_cache_root_physical_path() {
    local cache_root="${1%/}"
    [[ -d "$cache_root" ]] || return 1

    local physical_root=""
    physical_root=$(cd -P "$cache_root" 2> /dev/null && pwd -P) || return 1
    case "$physical_root" in
        / | "$HOME" | "$HOME/Library" | "$HOME/Library/Caches" | \
            "$HOME/.cache" | "$HOME/go")
            return 1
            ;;
    esac

    validate_path_for_deletion "$cache_root" > /dev/null 2>&1 || return 1
    validate_path_for_deletion "$physical_root" > /dev/null 2>&1 || return 1
    should_protect_path "$cache_root" 2> /dev/null && return 1
    should_protect_path "$physical_root" 2> /dev/null && return 1

    local invoking_uid=""
    local root_uid=""
    invoking_uid=$(get_invoking_uid 2> /dev/null) || return 1
    root_uid=$($STAT_BSD -f%u "$physical_root" 2> /dev/null) || return 1
    [[ "$invoking_uid" =~ ^[0-9]+$ && "$root_uid" == "$invoking_uid" ]] || return 1

    printf '%s\n' "$physical_root"
}

_run_go_cache_clean_bound() {
    local cache_root="$1"
    local physical_root="$2"
    local lexical_parent="$3"
    local lexical_parent_id="$4"
    local lexical_target_id="$5"
    local physical_parent="$6"
    local physical_parent_id="$7"
    local physical_target_id="$8"
    local cache_kind="$9"
    local clean_flag="${10}"
    local owner_dry_run="${11}"
    local clean_budget="${12:-$MOLE_TIMEOUT_PKG_CLEANUP_SEC}"

    _MOLE_GO_CACHE_BOUND_REASON=""

    # The entry check only proves the root was not a symlink when the caller
    # looked. A directory swapped for a link afterwards survives the identity
    # comparison below, and `go clean -modcache` would then remove whatever the
    # link resolves to instead of the module root. Re-read the link bit here,
    # at the last hop before the owner command runs.
    if [[ "$cache_kind" == "GOMODCACHE" && -L "$cache_root" ]]; then
        _MOLE_GO_CACHE_BOUND_REASON="symlinked module root"
        return 1
    fi

    local process_state=0
    go_cache_process_state "$cache_kind" || process_state=$?
    if [[ $process_state -eq 0 ]]; then
        _MOLE_GO_CACHE_BOUND_REASON="Go started"
        return 1
    elif [[ $process_state -ne 1 ]]; then
        _MOLE_GO_CACHE_BOUND_REASON="process state unknown"
        return 1
    fi

    if ! _mole_path_matches_identity \
        "$cache_root" "$lexical_parent" "$lexical_parent_id" "$lexical_target_id" ||
        ! _mole_path_matches_identity \
            "$physical_root" "$physical_parent" "$physical_parent_id" "$physical_target_id"; then
        _MOLE_GO_CACHE_BOUND_REASON="cache path state unknown"
        return 1
    fi

    # GOFLAGS is pinned to the harmless -modcacherw because `go clean` honors
    # it: a `-modcache` or `-fuzzcache` exported or saved with `go env -w` would
    # empty a cache whose root was never checked above, and an empty value does
    # not override the saved one.
    #
    # GOTOOLCHAIN=local keeps cleanup on the Go that is already installed: a
    # `toolchain` line in the caller's go.mod or a user setting must not start a
    # download, and a local Go older than that line skips this row instead of
    # fetching another toolchain.
    local -a command_args=(env GOFLAGS=-modcacherw GOTOOLCHAIN=local "$cache_kind=$physical_root" go clean)
    if [[ "$owner_dry_run" == "true" ]]; then
        command_args+=(-n)
    fi
    command_args+=("$clean_flag")
    run_with_timeout "$clean_budget" "${command_args[@]}" > /dev/null 2>&1
}

clean_go_cache_root() {
    local cache_root="$1"
    local cache_kind="$2"
    local clean_flag="$3"
    local display_name="$4"
    [[ -e "$cache_root" || -L "$cache_root" ]] || return 0

    # `go clean -modcache` removes the module root itself, not just its
    # contents, so handing it the resolved physical path of a symlinked
    # GOMODCACHE deletes the target directory and leaves the owner's own root a
    # dangling link that the next build cannot use. GOCACHE is safe here
    # because `go clean -cache` empties the cache subdirectories and leaves the
    # root in place.
    if [[ "$cache_kind" == "GOMODCACHE" && -L "$cache_root" ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (symlinked module root)"
        note_activity
        return 0
    fi

    local physical_root=""
    if ! physical_root=$(go_cache_root_physical_path "$cache_root"); then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (cache path unsafe)"
        note_activity
        return 0
    fi

    local whitelist_path=""
    if is_path_whitelisted "$cache_root"; then
        whitelist_path="$cache_root"
    elif is_path_whitelisted "$physical_root"; then
        whitelist_path="$physical_root"
    fi
    if [[ -n "$whitelist_path" ]]; then
        clean_tool_cache "$display_name" "$whitelist_path" : || return $?
        return 0
    fi

    if [[ "$cache_kind" == "GOMODCACHE" ]]; then
        local own_rc=0
        _go_modcache_root_is_go_only "$cache_root" || own_rc=$?
        if mole_rc_signal "$own_rc"; then
            _mole_record_clean_cancellation "$own_rc" "$display_name"
            return "$own_rc"
        fi
        [[ $own_rc -eq 0 ]] || return 0
    fi

    local process_state=0
    go_cache_process_state "$cache_kind" || process_state=$?
    if [[ $process_state -eq 0 ]]; then
        mole_defer_cleanup_family "Go"
        return 0
    elif [[ $process_state -ne 1 ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (process state unknown)"
        note_activity
        return 0
    fi

    if ! _mole_snapshot_path_identity "$cache_root"; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (cache path unsafe)"
        note_activity
        return 0
    fi
    local lexical_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
    local lexical_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    local lexical_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
    if ! _mole_snapshot_path_identity "$physical_root"; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (cache path unsafe)"
        note_activity
        return 0
    fi
    local physical_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
    local physical_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    local physical_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"

    local _MOLE_GO_CACHE_BOUND_REASON=""
    local command_status=0
    local size_before_kb="" size_rc=0 freed_kb=0
    if [[ "$DRY_RUN" != "true" ]]; then
        [[ -t 1 ]] && start_section_spinner "Cleaning $display_name..."
        # Same before/after measurement as clean_tool_cache.
        size_before_kb=$(_owner_cache_size_kb "$cache_root") || size_rc=$?
        if mole_rc_signal "$size_rc"; then
            [[ -t 1 ]] && stop_section_spinner
            _mole_record_clean_cancellation "$size_rc" "$display_name"
            return "$size_rc"
        fi
        [[ $size_rc -eq 0 ]] || size_before_kb=""
    fi
    # A dry run's `go clean -n` deletes nothing and keeps the flat budget.
    local clean_budget=""
    clean_budget=$(_owner_clean_budget_sec "$size_before_kb")
    _run_go_cache_clean_bound \
        "$cache_root" "$physical_root" \
        "$lexical_parent" "$lexical_parent_id" "$lexical_target_id" \
        "$physical_parent" "$physical_parent_id" "$physical_target_id" \
        "$cache_kind" "$clean_flag" "$DRY_RUN" "$clean_budget" || command_status=$?
    # Record the completed cleanup before measuring the remaining cache.
    if [[ "$DRY_RUN" != "true" && $command_status -eq 0 ]]; then
        log_operation "${MOLE_CURRENT_COMMAND:-clean}" "REMOVED" "$cache_root" "owner command: $display_name"
    fi
    local after_rc=0
    if [[ "$DRY_RUN" != "true" && $command_status -eq 0 && -n "$size_before_kb" ]]; then
        local size_after_kb=0
        if [[ -e "$cache_root" ]]; then
            size_after_kb=$(_owner_cache_size_kb "$cache_root") || after_rc=$?
            [[ $after_rc -eq 0 ]] || size_after_kb=""
        fi
        if [[ -n "$size_after_kb" ]] && ((size_before_kb > size_after_kb)); then
            freed_kb=$((size_before_kb - size_after_kb))
        fi
    fi
    if [[ "$DRY_RUN" != "true" && -t 1 ]]; then
        stop_section_spinner
    fi

    if [[ $command_status -eq 0 ]]; then
        if [[ "$DRY_RUN" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} $display_name · would clean"
        elif ((freed_kb > 0)); then
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $display_name · $(colorize_human_size "$(bytes_to_human_kb "$freed_kb")")"
            mole_add_cleaned_row 0 "$freed_kb"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $display_name"
        fi
        note_activity
        if mole_rc_signal "$after_rc"; then
            _mole_record_clean_cancellation "$after_rc" "$display_name"
            return "$after_rc"
        fi
        return 0
    fi
    if mole_rc_timeout "$command_status"; then
        # A timed-out `go clean` skips this one cache instead of cancelling
        # unrelated cleanup, as clean_tool_cache does for its owner commands.
        # Go may already have removed part of the root, so say it stopped.
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (timed out)"
        note_activity
        log_warning_to_file "$display_name timed out after ${clean_budget}s and was skipped: go clean $clean_flag $physical_root"
        return 0
    fi
    if mole_rc_signal "$command_status"; then
        _mole_record_clean_cancellation "$command_status" "$display_name"
        return "$command_status"
    fi

    if [[ "$_MOLE_GO_CACHE_BOUND_REASON" == "Go started" ]]; then
        mole_defer_cleanup_family "Go"
    elif [[ -n "$_MOLE_GO_CACHE_BOUND_REASON" ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (${_MOLE_GO_CACHE_BOUND_REASON})"
        note_activity
    else
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (owner cleanup failed)"
        note_activity
    fi
    return 0
}

# Go explicitly documents both roots as caches and provides the removal
# command. Re-download cost is an acceptable clean tradeoff; the effective
# roots remain independently whitelistable and are rebound at the command
# boundary before the owner command runs.
clean_dev_go() {
    command -v go > /dev/null 2>&1 || return 0

    local go_mod_cache=""
    local go_build_cache=""
    local resolver_rc=0
    go_mod_cache=$(mole_go_cache_root GOMODCACHE) || resolver_rc=$?
    # A slow `go env` leaves the roots unknown and nothing was deleted, so it
    # skips the Go caches only; a signal still stops the run.
    if mole_rc_timeout "$resolver_rc"; then
        debug_log "Skipping Go caches: go env GOMODCACHE timed out"
        return 0
    elif mole_rc_timeout_or_signal "$resolver_rc"; then
        return "$resolver_rc"
    fi
    resolver_rc=0
    go_build_cache=$(mole_go_cache_root GOCACHE) || resolver_rc=$?
    if mole_rc_timeout "$resolver_rc"; then
        debug_log "Skipping Go caches: go env GOCACHE timed out"
        return 0
    elif mole_rc_timeout_or_signal "$resolver_rc"; then
        return "$resolver_rc"
    fi

    if [[ -n "$go_mod_cache" ]]; then
        clean_go_cache_root \
            "$go_mod_cache" GOMODCACHE -modcache "Go module cache" || return $?
    fi
    if [[ -n "$go_build_cache" ]]; then
        clean_go_cache_root \
            "$go_build_cache" GOCACHE -cache "Go build cache" || return $?
    fi
}

get_mise_cache_path() {
    if [[ -n "${MISE_CACHE_DIR:-}" ]]; then
        local validated=""
        validated=$(_mole_validate_custom_tool_root "$MISE_CACHE_DIR") || return 1
        printf '%s\n' "$validated"
        return 0
    fi

    if command -v mise > /dev/null 2>&1; then
        local mise_cache_path mise_cache_rc=0
        mise_cache_path=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" mise cache path 2> /dev/null) || mise_cache_rc=$?
        [[ $mise_cache_rc -eq 0 ]] || return "$mise_cache_rc"
        local validated=""
        validated=$(_mole_validate_custom_tool_root "$mise_cache_path") || return 1
        printf '%s\n' "$validated"
        return 0
    fi

    echo "$HOME/Library/Caches/mise"
}

mise_process_state() {
    mole_pgrep_any -x mise
}

# mise names a folder after every tool it knows, so a tool folder counts as its
# own only while every file in it is one of mise's metadata files. Folders with
# names only mise uses are not opened. Names from mise 2026.12.
_mise_cache_root_is_mise_only() {
    local infra='aqua-registry|config-includes|downloads-cas|go-meta|install-tree|invocation-downloads|lock-provenance|mise-registry|nix-evaluations|nix-inputs|npm-meta|npm/aube|packslip-generated|python/pyenv|remote-(git|http|oci|zip)-tasks-cache|ruby/ruby-(build|install)|task-artifacts|tool-stubs|uv-install-identity|versions-index|wrapper-plans|[^/]+/published_at'
    _owner_root_holds_only "$1" "$HOME/Library/Caches/mise" \
        -type d -regex "\\./($infra)" -prune \
        -o -type f -regex '\./(.*\.msgpack\.z|[^/]+/[^/]+/(incomplete|postinstall-token)|\.auto_prune|auto-update(-last-check)?|latest-version(-[0-9a-f]+)?(\.releases-v[0-9]+)?|patrons\.json|rust/rustup-init|lockfiles/[0-9a-f]{16})'
}

clean_dev_mise() {
    local mise_cache_path mise_cache_rc=0
    mise_cache_path=$(get_mise_cache_path) || mise_cache_rc=$?
    mole_rc_signal "$mise_cache_rc" && return "$mise_cache_rc"
    [[ $mise_cache_rc -eq 0 ]] || return 0
    _mise_cache_root_is_mise_only "$mise_cache_path" || mise_cache_rc=$?
    mole_rc_signal "$mise_cache_rc" && return "$mise_cache_rc"
    [[ $mise_cache_rc -eq 0 ]] || return 0

    if command -v mise > /dev/null 2>&1; then
        if [[ "${DRY_RUN:-false}" != "true" ]]; then
            clean_tool_cache "mise cache" "$mise_cache_path" run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" mise cache clear || return $?
        elif is_path_whitelisted "$mise_cache_path"; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} mise cache · would skip (whitelist)"
            note_activity
        else
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} mise cache · would clean"
            note_activity
        fi
        # The owner command is authoritative, including failure and timeout.
        # Do not bypass its result with direct deletion of the same root.
        return 0
    fi

    _dev_safe_clean_owner_absent_cache mise_process_state "mise" "$mise_cache_path"/* "mise cache"
}

# Validate an environment- or tool-supplied cache/home root before using it.
# Prints the normalized path and returns 0 when safe; returns 1 on relative
# paths, traversal, control characters, symlinks, system roots, HOME itself,
# or known user top-level folders (including APFS case and physical aliases).
_mole_validate_custom_tool_root() {
    local raw="${1:-}"
    [[ -n "$raw" && "$raw" == /* ]] || return 1
    case "$raw" in
        *'/../'* | */.. | .. | *$'\n'* | *$'\r'*) return 1 ;;
    esac
    [[ ! "$raw" =~ [[:cntrl:]] ]] || return 1

    local candidate="$raw"
    if declare -F _mole_normalize_deletion_policy_path > /dev/null 2>&1; then
        candidate=$(_mole_normalize_deletion_policy_path "$candidate")
    else
        local _slash="/" _double_slash="//"
        while [[ "$candidate" == *"$_double_slash"* ]]; do
            candidate="${candidate//$_double_slash/$_slash}"
        done
        while [[ "$candidate" == *"/./"* ]]; do
            candidate="${candidate//\/\.\//$_slash}"
        done
        while [[ "$candidate" == */. ]]; do
            candidate="${candidate%/.}"
            [[ -n "$candidate" ]] || candidate="/"
        done
        candidate="${candidate%/}"
    fi
    [[ -n "$candidate" && "$candidate" == /* ]] || return 1
    # Reject dangling symlinks (a link to an existing safe cache directory is
    # still checked by its physical target below and by owner_cache_root_is_safe).
    if [[ -L "$candidate" && ! -d "$candidate" ]]; then
        return 1
    fi

    local -a forms=("$candidate")
    if [[ -d "$candidate" ]]; then
        local phys_candidate=""
        phys_candidate=$(cd -P "$candidate" 2> /dev/null && pwd -P) || return 1
        [[ -n "$phys_candidate" ]] || return 1
        forms+=("${phys_candidate%/}")
    fi

    local lower_home="" lower_phys_home=""
    _mole_lower_home lower_home
    if [[ -d "$HOME" ]]; then
        local phys_home=""
        phys_home=$(cd -P "$HOME" 2> /dev/null && pwd -P) || phys_home=""
        [[ -n "$phys_home" ]] && mole_ascii_lowercase lower_phys_home "${phys_home%/}"
    fi

    local form lower_candidate home_root
    for form in "${forms[@]}"; do
        lower_candidate=""
        mole_ascii_lowercase lower_candidate "$form"
        case "$lower_candidate" in
            "" | / | /system | /system/* | /library | /applications | /users | /volumes | \
                /tmp | /private/tmp | /var | /private/var | /etc | /etc/* | \
                /private/etc | /private/etc/* | /usr | /bin | /sbin | /opt)
                return 1
                ;;
        esac
        for home_root in "$lower_home" "$lower_phys_home"; do
            [[ -n "$home_root" ]] || continue
            case "$lower_candidate" in
                "$home_root" | "$home_root"/desktop | "$home_root"/documents | \
                    "$home_root"/downloads | "$home_root"/library | \
                    "$home_root"/applications | "$home_root"/pictures | \
                    "$home_root"/movies | "$home_root"/music | "$home_root"/public | \
                    "$home_root"/.ssh | "$home_root"/.ssh/* | \
                    "$home_root"/.gnupg | "$home_root"/.gnupg/* | \
                    "$home_root"/.aws | "$home_root"/.aws/* | \
                    "$home_root"/.config | "$home_root"/.local | \
                    "$home_root"/.local/share | "$home_root"/.local/state | \
                    "$home_root"/.local/bin | "$home_root"/.cache | \
                    "$home_root"/.claude | "$home_root"/.codex)
                    return 1
                    ;;
            esac
            # A direct child of ~/Library (Application Support, Caches,
            # Containers, Preferences...) is shared by every app, never one
            # tool's own cache or home.
            case "$lower_candidate" in
                "$home_root"/library/?*)
                    [[ "${lower_candidate#"$home_root"/library/}" == */* ]] || return 1
                    ;;
            esac
        done
    done

    printf '%s\n' "$candidate"
    return 0
}

# Resolve a tool home from an optional env value plus default.
# Only absolute paths without ".." / control characters and not naming root,
# HOME, known user top-level folders or system roots are accepted from env;
# anything else falls back to the default so a poisoned CARGO_HOME/RUSTUP_HOME
# cannot redirect cleanup into ~/Downloads or user folders (issue #1378).
# shellcheck disable=SC2329
resolve_tool_home() {
    local env_value="${1:-}"
    local default_home="$2"
    local validated=""

    if validated=$(_mole_validate_custom_tool_root "$env_value"); then
        printf '%s\n' "$validated"
        return 0
    fi
    printf '%s\n' "${default_home%/}"
}

# Cargo and rustc read registry sources throughout builds. Returns the shared
# process tri-state: 0 active, 1 idle, 2 unknown.
rust_build_process_state() {
    mole_pgrep_any \
        -x cargo \
        -x rustc \
        -x rustdoc \
        -x clippy-driver \
        -x cargo-nextest
}

# rustup writes to $RUSTUP_HOME/downloads while installing/updating toolchains.
# The first install runs as rustup-init, and cargo, rustc and the other proxies
# install a toolchain a rust-toolchain.toml names before exec'ing it, so each
# of those names counts as a writer. Returns tri-state: 0 active, 1 idle,
# 2 unknown.
rustup_process_state() {
    mole_pgrep_any \
        -x rustup \
        -x rustup-init \
        -x cargo \
        -x rustc \
        -x rustdoc \
        -x rustfmt \
        -x cargo-clippy \
        -x clippy-driver
}

rustup_downloads_cleanup_state() {
    local process_state=0
    rustup_process_state || process_state=$?
    [[ $process_state -eq 1 ]] || return "$process_state"

    local physical_now
    physical_now=$(rust_cache_root_physical_path \
        "$_MOLE_RUST_CARGO_HOME" "$_MOLE_RUST_CACHE_ROOT") || return 2
    [[ "$physical_now" == "$_MOLE_RUST_CACHE_PHYSICAL" ]] || return 2

    local guarded_path="${_MOLE_DEV_GUARDED_PATH:-}"
    if [[ -n "$guarded_path" ]]; then
        _mole_snapshot_path_identity "$guarded_path" || return 2
        [[ "$_MOLE_PATH_SNAPSHOT_PARENT" == "$physical_now" ]] || return 2

        local physical_after
        physical_after=$(rust_cache_root_physical_path \
            "$_MOLE_RUST_CARGO_HOME" "$_MOLE_RUST_CACHE_ROOT") || return 2
        [[ "$physical_after" == "$physical_now" ]] || return 2

        _MOLE_SAFE_CLEAN_BOUND_PATH="$guarded_path"
        _MOLE_SAFE_CLEAN_EXPECTED_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
        _MOLE_SAFE_CLEAN_EXPECTED_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
        _MOLE_SAFE_CLEAN_EXPECTED_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
    fi
    return 1
}

# Resolve a Cargo cache root and prove it remains physically contained by the
# selected CARGO_HOME. The home itself may be symlinked by a version manager,
# but a nested cache root must not escape it.
rust_cache_root_physical_path() {
    local cargo_home="$1"
    local cache_root="$2"
    [[ -d "$cargo_home" && -d "$cache_root" ]] || return 1

    local physical_home physical_root
    physical_home=$(cd -P "$cargo_home" 2> /dev/null && pwd -P) || return 1
    physical_root=$(cd -P "$cache_root" 2> /dev/null && pwd -P) || return 1
    [[ "$physical_home" != "/" ]] || return 1
    case "$physical_root" in
        "$physical_home"/*)
            printf '%s\n' "$physical_root"
            return 0
            ;;
    esac
    return 1
}

# Combine the process state with the physical root identity for the final
# safe_clean_guarded boundary. Returns 0 active, 1 idle/safe, 2 unknown/changed.
rust_cache_cleanup_state() {
    local process_state=0
    rust_build_process_state || process_state=$?
    [[ $process_state -eq 1 ]] || return "$process_state"

    local physical_now
    physical_now=$(rust_cache_root_physical_path \
        "$_MOLE_RUST_CARGO_HOME" "$_MOLE_RUST_CACHE_ROOT") || return 2
    [[ "$physical_now" == "$_MOLE_RUST_CACHE_PHYSICAL" ]] || return 2

    # Production safe_clean_guarded supplies the exact leaf it is about to
    # remove. Bind that object and its physical parent to safe_remove's final
    # identity check so replacing registry/src (or another Cargo cache root)
    # after this guard cannot redirect the pathname outside CARGO_HOME.
    local guarded_path="${_MOLE_DEV_GUARDED_PATH:-}"
    if [[ -n "$guarded_path" ]]; then
        _mole_snapshot_path_identity "$guarded_path" || return 2
        [[ "$_MOLE_PATH_SNAPSHOT_PARENT" == "$physical_now" ]] || return 2

        local physical_after
        physical_after=$(rust_cache_root_physical_path \
            "$_MOLE_RUST_CARGO_HOME" "$_MOLE_RUST_CACHE_ROOT") || return 2
        [[ "$physical_after" == "$physical_now" ]] || return 2

        _MOLE_SAFE_CLEAN_BOUND_PATH="$guarded_path"
        _MOLE_SAFE_CLEAN_EXPECTED_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
        _MOLE_SAFE_CLEAN_EXPECTED_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
        _MOLE_SAFE_CLEAN_EXPECTED_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
    fi
    return 1
}

clean_rust_dependency_cache_root() {
    local cargo_home="$1"
    local cache_root="$2"
    local display_name="$3"
    [[ -d "$cache_root" ]] || return 0

    local physical_root
    if ! physical_root=$(rust_cache_root_physical_path "$cargo_home" "$cache_root"); then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (cache path leaves CARGO_HOME)"
        note_activity
        return 0
    fi

    local _MOLE_RUST_CARGO_HOME="$cargo_home"
    local _MOLE_RUST_CACHE_ROOT="$cache_root"
    local _MOLE_RUST_CACHE_PHYSICAL="$physical_root"
    local _MOLE_DEV_PROCESS_GUARD_UNKNOWN_REASON="process or cache path state unknown"
    _dev_safe_clean_process_guarded \
        rust_cache_cleanup_state \
        "Rust" \
        "$display_name" \
        "$cache_root"/* \
        "$display_name"
}

# Instruments leaves instruments<token>.ktrace in the per-user Darwin temp
# root when a recording is closed without saving (one report: 14 files, 9.0
# GB). Only that exact name directly in the getconf temp root, a regular file
# with one link owned by the user, a day old, and only while Instruments is
# not running; an unknown process state keeps them. Mole Mac's
# InstrumentsTracePolicy uses the same shape and age.
clean_instruments_unsaved_traces() {
    local root resolved entry name token mtime now links
    root=$(_mole_darwin_user_temp_dir) || return 0
    [[ -n "$root" && -d "$root" && ! -L "${root%/}" ]] || return 0
    resolved=$(cd -P "$root" 2> /dev/null && pwd) || return 0
    local -a traces=()
    now=$(get_epoch_seconds)
    [[ "$now" =~ ^[0-9]+$ ]] || return 0
    for entry in "$resolved"/instruments*.ktrace; do
        [[ -f "$entry" && ! -L "$entry" && -O "$entry" ]] || continue
        name="${entry##*/}"
        token="${name#instruments}"
        token="${token%.ktrace}"
        [[ ${#token} -ge 1 && ${#token} -le 64 && "$token" =~ ^[A-Za-z0-9]+$ ]] || continue
        links=$("$STAT_BSD" -f %l "$entry" 2> /dev/null) || continue
        [[ "$links" == "1" ]] || continue
        mtime=$(get_file_mtime "$entry")
        [[ "$mtime" =~ ^[0-9]+$ && $mtime -gt 0 && $mtime -le $now && $((now - mtime)) -ge 86400 ]] || continue
        traces+=("$entry")
    done
    [[ ${#traces[@]} -gt 0 ]] || return 0
    local state=0
    _instruments_running || state=$?
    if [[ $state -ne 1 ]]; then
        debug_log "Keeping Instruments traces, Instruments is running or its state is unknown"
        return 0
    fi
    # The guard asks again after sizing and at the final sink.
    local rc=0
    _dev_safe_clean_process_guarded _instruments_running "Instruments" "Instruments unsaved traces" \
        "${traces[@]}" "Instruments unsaved traces" || rc=$?
    [[ $rc -eq 1 ]] && return 0
    return "$rc"
}

_instruments_running() {
    mole_pgrep_any -x Instruments -f '/Instruments[.]app/'
}

# Rust/cargo caches. Honor CARGO_HOME / RUSTUP_HOME when they point at a
# validated absolute path (mise and other version managers relocate these).
# Scope stays redundant download copies only: registry/cache and rustup
# downloads. Keep bin, toolchains, registry/src, registry/index, and git.
#
# registry/src is deliberately excluded. It holds the extracted crate sources
# cargo builds against, so with it present a project still builds after
# registry/cache is emptied; removing both turns every previously working
# offline build into a crates.io round trip. rust-analyzer also reads it
# continuously and is not part of rust_build_process_state, so a deletion
# would break IDE navigation for an editor Mole cannot see. Cargo 1.88+ owns
# age-aware garbage collection for registry sources and git dependencies, so
# Mole does not race that store with a second whole-tree policy.
clean_dev_rust() {
    local default_cargo_home="${HOME%/}/.cargo"
    local default_rustup_home="${HOME%/}/.rustup"
    local cargo_home rustup_home
    cargo_home=$(resolve_tool_home "${CARGO_HOME:-}" "$default_cargo_home")
    rustup_home=$(resolve_tool_home "${RUSTUP_HOME:-}" "$default_rustup_home")

    local cargo_home_ok=true
    if [[ "$cargo_home" != "$default_cargo_home" && ! -d "${cargo_home}/registry/index" ]]; then
        cargo_home_ok=false
    fi
    if [[ "$cargo_home_ok" == "true" ]] && mole_cleanup_targets_exist \
        "${cargo_home}/registry/cache"/*; then
        local rust_state=0
        rust_build_process_state || rust_state=$?
        if [[ $rust_state -eq 0 ]]; then
            mole_defer_cleanup_family "Rust"
        elif [[ $rust_state -eq 1 ]]; then
            clean_rust_dependency_cache_root \
                "$cargo_home" \
                "${cargo_home}/registry/cache" \
                "Rust cargo cache" || return 0
        else
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Rust dependency cache · stopped (process state unknown)"
            note_activity
        fi
    fi

    local rustup_home_ok=true
    if [[ "$rustup_home" != "$default_rustup_home" && ! -d "${rustup_home}/toolchains" && ! -f "${rustup_home}/settings.toml" ]]; then
        rustup_home_ok=false
    fi
    if [[ "$rustup_home_ok" == "true" && -d "${rustup_home}/downloads" ]] && mole_cleanup_targets_exist \
        "${rustup_home}/downloads"/*; then
        local rustup_state=0
        rustup_process_state || rustup_state=$?
        if [[ $rustup_state -eq 0 ]]; then
            mole_defer_cleanup_family "Rustup"
        elif [[ $rustup_state -eq 1 ]]; then
            local rustup_downloads_root="${rustup_home}/downloads"
            local physical_rustup_downloads
            if ! physical_rustup_downloads=$(rust_cache_root_physical_path "$rustup_home" "$rustup_downloads_root"); then
                echo -e "  ${GRAY}${ICON_WARNING}${NC} Rustup downloads cache · stopped (cache path leaves RUSTUP_HOME)"
                note_activity
                return 0
            fi
            local _MOLE_RUST_CARGO_HOME="$rustup_home"
            local _MOLE_RUST_CACHE_ROOT="$rustup_downloads_root"
            local _MOLE_RUST_CACHE_PHYSICAL="$physical_rustup_downloads"
            local _MOLE_DEV_PROCESS_GUARD_UNKNOWN_REASON="process or cache path state unknown"
            local rustup_clean_rc=0
            _dev_safe_clean_process_guarded \
                rustup_downloads_cleanup_state \
                "Rustup" \
                "Rustup downloads cache" \
                "${rustup_downloads_root}"/* \
                "Rustup downloads cache" || rustup_clean_rc=$?
            [[ $rustup_clean_rc -le 1 ]] || return "$rustup_clean_rc"
        else
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Rustup downloads cache · stopped (process state unknown)"
            note_activity
        fi
    fi
}
# Ruby/gem ecosystem caches (not installed versions).
clean_dev_ruby() {
    safe_clean ~/.rbenv/cache/* "rbenv download cache"
    safe_clean ~/.gem/specs/* "gem spec cache"
    safe_clean ~/.gem/ruby/*/cache/*.gem "gem package cache"
    safe_clean ~/.bundle/cache/* "Ruby Bundler cache"
}
# Perl ecosystem caches (not installed modules).
clean_dev_perl() {
    # ~/.cpan/sources is the distribution store CPAN installs from and reuses
    # across installs, so it stays. Only the throwaway build tree goes.
    safe_clean ~/.cpan/build/* "CPAN build artifacts"
}

# Version folder names other than the one in use, host triple dropped
# ("nightly and 1.95.0"), so the row names the candidates by itself.
# Prints nothing when nothing besides the kept version is installed.
_version_dirs_besides() {
    local dir="$1" keep="${2:-}"
    local -a others=()
    local entry name
    for entry in "$dir"/*; do
        [[ -d "$entry" && ! -L "$entry" ]] || continue
        name="${entry##*/}"
        name="${name%-aarch64-apple-darwin}"
        name="${name%-x86_64-apple-darwin}"
        [[ "$name" == "$keep" ]] && continue
        others+=("$name")
    done
    [[ ${#others[@]} -gt 0 ]] || return 0
    mole_join_names "${others[@]}"
}

# Helper: report a folder holding several installed versions.
# Args: $1=directory, $2=row label, $3=version kept in use (may be empty)
check_multiple_versions() {
    local dir="$1"
    local tool_name="$2"
    local keep="${3:-}"

    if [[ ! -d "$dir" ]]; then
        return 0
    fi

    local count
    count=$(find "$dir" -mindepth 1 -maxdepth 1 -type d 2> /dev/null | wc -l | tr -d ' ')

    if [[ "$count" -gt 1 ]]; then
        note_activity
        local fact=""
        if [[ -n "$keep" ]]; then
            fact=$(_version_dirs_besides "$dir" "$keep")
            [[ -n "$fact" ]] && fact+=" besides $keep"
        fi
        mole_review_row "$tool_name" "$dir" "$count" "$fact"
    fi
}

# Check for multiple Rust toolchains.
check_rust_toolchains() {
    command -v rustup > /dev/null 2>&1 || return 0

    local rustup_home
    rustup_home=$(resolve_tool_home "${RUSTUP_HOME:-}" "${HOME}/.rustup")

    # The default toolchain from rustup's own settings file, read without
    # running rustup, which may try to sync a toolchain.
    local default_toolchain=""
    if [[ -f "${rustup_home}/settings.toml" ]]; then
        default_toolchain=$(sed -n -E 's/^default_toolchain[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
            "${rustup_home}/settings.toml" 2> /dev/null | head -1) || default_toolchain=""
        default_toolchain="${default_toolchain%-aarch64-apple-darwin}"
        default_toolchain="${default_toolchain%-x86_64-apple-darwin}"
    fi

    check_multiple_versions \
        "${rustup_home}/toolchains" \
        "Rust toolchains" \
        "$default_toolchain"
}
# Docker caches (guarded by daemon check).
find_orbstack_data_dir() {
    local candidate
    for candidate in "$HOME"/Library/Group\ Containers/*dev.orbstack/data; do
        [[ -d "$candidate" ]] || continue
        printf '%s\n' "$candidate"
        return 0
    done
    return 1
}

# Bytes from the "Total reclaimed space: 1.2GB" (image prune) or "Total:
# 1.2GB" (builder prune) line of a docker prune. Docker prints decimal units.
# Prints nothing when no such line parses.
_docker_prune_reclaimed_bytes() {
    awk '
        /^Total( reclaimed space)?:[ \t]/ {
            v = $NF
            if (match(v, /^[0-9.]+/) == 0) next
            n = substr(v, 1, RLENGTH) + 0
            u = substr(v, RLENGTH + 1)
            m = 0
            if (u == "B") m = 1
            else if (u == "kB" || u == "KB") m = 1000
            else if (u == "MB") m = 1000000
            else if (u == "GB") m = 1000000000
            else if (u == "TB") m = 1000000000000
            if (m == 0) next
            printf "%.0f\n", n * m
            exit
        }'
}

# Docker's own prune for what the engine rebuilds on demand: BuildKit cache no
# build used in the last 7 days, and dangling images (untagged layers a
# rebuild left behind). Containers, volumes, networks and tagged images are
# never touched. It runs only against a local engine that already answers,
# so Mole never starts Docker Desktop or reaches a remote context (#1922).
# The engine serialises prune against running builds and keeps cache records
# in use, so no process guard is needed. Docker Desktop's data folder is the
# whitelist row that turns it off.
clean_docker_unused_data() {
    command -v docker > /dev/null 2>&1 || return 0
    local description="Docker build cache and dangling images"
    local whitelist_path="$HOME/Library/Containers/com.docker.docker/Data"

    local probe_rc=0
    mole_docker_endpoint_is_local || probe_rc=$?
    if mole_rc_signal "$probe_rc"; then
        _mole_record_clean_cancellation "$probe_rc" "$description"
        return "$probe_rc"
    fi
    if [[ $probe_rc -ne 0 ]]; then
        debug_log "$description skipped: Docker endpoint is not local (state $probe_rc)"
        return 0
    fi

    if is_path_whitelisted "$whitelist_path"; then
        if [[ "${DRY_RUN:-false}" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} $description · would skip (whitelist)"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $description · skipped (whitelist)"
        fi
        note_activity
        log_operation "${MOLE_CURRENT_COMMAND:-clean}" "SKIPPED" "$whitelist_path" "whitelist"
        return 0
    fi

    # A stopped engine stays stopped: the probe fails fast and nothing runs.
    probe_rc=0
    run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" docker info --format '{{.ServerVersion}}' > /dev/null 2>&1 || probe_rc=$?
    if mole_rc_signal "$probe_rc"; then
        _mole_record_clean_cancellation "$probe_rc" "$description"
        return "$probe_rc"
    fi
    if [[ $probe_rc -ne 0 ]]; then
        debug_log "$description skipped: Docker engine not answering (exit $probe_rc)"
        return 0
    fi

    # `docker builder` is `docker buildx` once the plugin is installed, and it
    # prunes the selected buildx builder, which can be a cloud or remote one
    # while the context is local. Pin the builder the local context owns,
    # named after it; the legacy builder ignores the variable.
    local context_name="" steps="image"
    probe_rc=0
    context_name=$(run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" docker context show 2> /dev/null) || probe_rc=$?
    if mole_rc_signal "$probe_rc"; then
        _mole_record_clean_cancellation "$probe_rc" "$description"
        return "$probe_rc"
    fi
    if [[ $probe_rc -eq 0 && "$context_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        steps="builder image"
    else
        debug_log "$description: build cache skipped, Docker context name unknown"
    fi

    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        if [[ "$steps" == "image" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} $description · would prune dangling images"
        else
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} $description · would prune, build cache unused for 7 days"
        fi
        note_activity
        return 0
    fi

    [[ -t 1 ]] && start_section_spinner "Pruning Docker build cache..."
    local total_bytes=0 step output rc bytes
    for step in $steps; do
        output="" rc=0
        if [[ "$step" == "builder" ]]; then
            output=$(run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" env BUILDX_BUILDER="$context_name" docker builder prune -f --filter until=168h 2> /dev/null) || rc=$?
        else
            output=$(run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" docker image prune -f 2> /dev/null) || rc=$?
        fi
        if mole_rc_signal "$rc"; then
            [[ -t 1 ]] && stop_section_spinner
            debug_log "$description: docker $step prune interrupted (exit $rc)"
            _mole_record_clean_cancellation "$rc" "$description"
            return "$rc"
        fi
        if [[ $rc -ne 0 ]]; then
            debug_log "$description: docker $step prune exited $rc"
            if mole_rc_timeout "$rc"; then
                log_warning_to_file "$description: docker $step prune timed out and was skipped"
            fi
            continue
        fi
        bytes=$(printf '%s\n' "$output" | _docker_prune_reclaimed_bytes)
        # A prune can drop image records whose layers stay shared (0B), and
        # an unparsed total still changed the Mac, so every success is logged.
        if [[ "$bytes" =~ ^[0-9]+$ ]]; then
            total_bytes=$((total_bytes + bytes))
            log_operation "${MOLE_CURRENT_COMMAND:-clean}" "REMOVED" "docker $step prune" "owner command: $(bytes_to_human "$bytes")"
        else
            log_operation "${MOLE_CURRENT_COMMAND:-clean}" "REMOVED" "docker $step prune" "owner command"
        fi
    done
    [[ -t 1 ]] && stop_section_spinner

    # Nothing reclaimed prints nothing, like a 0B cleanup row.
    ((total_bytes > 0)) || return 0
    local freed_kb=$(((total_bytes + 1023) / 1024))
    echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $description · $(colorize_human_size "$(bytes_to_human_kb "$freed_kb")")"
    mole_add_cleaned_row 0 "$freed_kb"
    note_activity
    return 0
}

clean_dev_docker() {
    clean_docker_unused_data || return $?

    local orb_data=""
    orb_data=$(find_orbstack_data_dir 2> /dev/null || true)
    if [[ -n "$orb_data" ]]; then
        local orb_size="" size_rc=0
        orb_size=$(get_path_size_kb "$orb_data" 2> /dev/null) || size_rc=$?
        # The row is advisory and never deletes: a timed-out or failed size
        # drops the row, while a signal still stops the run.
        if [[ $size_rc -ge 128 ]]; then
            _mole_record_clean_cancellation "$size_rc"
            return "$size_rc"
        fi
        if [[ $size_rc -eq 0 && "$orb_size" =~ ^[0-9]+$ && "$orb_size" -gt 0 ]]; then
            note_activity
            echo -e "  ${GRAY}${ICON_REVIEW}${NC} OrbStack container data · $(bytes_to_human $((orb_size * 1024)))"
            debug_log "OrbStack daemon-managed data left for manual prune ($orb_size KB)"
        fi
    fi
    safe_clean ~/.docker/buildx/cache/* "Docker BuildX cache"
}
# Nix store garbage collection.
# `nix-store --gc` removes only store paths no GC root references, so profile
# and home-manager generations stay as rollback points. Deleting generations
# (`nix-collect-garbage --delete-older-than`) is the user's decision, not a
# cache cleanup.
clean_dev_nix() {
    command -v nix-store > /dev/null 2>&1 || return 0
    clean_tool_cache "Nix store garbage" "/nix/store" run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" nix-store --gc || return $?
}
# Cloud CLI caches. ~/.aws/cli/cache stays: it holds the temporary credentials
# of assumed roles and SSO sessions, and removing it signs the user out. For
# the same reason only kubectl's own discovery and HTTP caches go from
# ~/.kube/cache: credential plugins keep their tokens beside them (kubelogin's
# oidc-login, Azure kubelogin, aws-iam-authenticator).
clean_dev_cloud() {
    clean_github_cli_cache || return $?
    safe_clean ~/.kube/cache/discovery ~/.kube/cache/http "Kubernetes cache"
    safe_clean ~/.local/share/containers/storage/tmp/* "Container storage temp"
    safe_clean ~/.config/gcloud/logs/* "Google Cloud logs"
    safe_clean ~/.azure/logs/* "Azure CLI logs"
}
# TypeScript's shared global typings cache (~/Library/Caches/typescript and
# ~/.cache/typescript) is written by tsserver inside VS Code family editors,
# Zed, Trae, or standalone language servers. Returns tri-state:
# 0 active, 1 idle, 2 unknown.
typescript_cache_process_state() {
    mole_pgrep_any \
        -x "Code" \
        -x "Code - Insiders" \
        -x "Cursor" \
        -x "Windsurf" \
        -x "VSCodium" \
        -x "Zed" \
        -x "Zed Preview" \
        -x "Trae" \
        -x "tsserver" \
        -x "typescript-language-server" \
        -x "vtsls" \
        -f '(/Visual Studio Code( - Insiders)?|/Cursor|/Windsurf|/VSCodium|/Zed( Preview)?|/Trae)[.]app/' \
        -f '(^|[[:space:]/])(tsserver([.]js)?|typescript-language-server|vtsls)([[:space:]]|$)'
}

clean_dev_typescript() {
    local -a ts_targets=()
    local ts_root ts_entry
    for ts_root in "$HOME/Library/Caches/typescript" "$HOME/.cache/typescript"; do
        [[ -d "$ts_root" && ! -L "$ts_root" ]] || continue
        for ts_entry in "$ts_root"/*; do
            [[ -e "$ts_entry" || -L "$ts_entry" ]] && ts_targets+=("$ts_entry")
        done
    done
    [[ ${#ts_targets[@]} -gt 0 ]] || return 0
    local ts_rc=0
    _dev_safe_clean_process_guarded \
        typescript_cache_process_state \
        "TypeScript" \
        "TypeScript cache" \
        "${ts_targets[@]}" \
        "TypeScript cache" || ts_rc=$?
    [[ $ts_rc -le 1 ]] || return "$ts_rc"
    return 0
}

# Frontend build caches.
clean_dev_frontend() {
    clean_dev_typescript
    safe_clean ~/.cache/electron/* "Electron cache"
    safe_clean ~/.cache/node-gyp/* "node-gyp cache"
    safe_clean ~/.node-gyp/* "node-gyp build cache"
    safe_clean ~/.turbo/cache/* "Turbo cache"
    safe_clean ~/.vite/cache/* "Vite cache"
    safe_clean ~/.cache/vite/* "Vite global cache"
    safe_clean ~/.cache/webpack/* "Webpack cache"
    safe_clean ~/.parcel-cache/* "Parcel cache"
    safe_clean ~/.cache/eslint/* "ESLint cache"
    safe_clean ~/.cache/prettier/* "Prettier cache"
}
# Check for multiple Android NDK versions.
check_android_ndk() {
    local ndk_dir="$HOME/Library/Android/sdk/ndk" newest=""
    if [[ -d "$ndk_dir" ]]; then
        newest=$(find "$ndk_dir" -mindepth 1 -maxdepth 1 -type d 2> /dev/null |
            sed 's#.*/##' | sort -V | tail -1) || newest=""
    fi
    check_multiple_versions "$ndk_dir" "Android NDK versions" "$newest"
}

_xcode_ensure_sudo_session() {
    has_sudo_session && return 0
    local auth_rc=0
    mole_report_program_status blocked auth
    ensure_sudo_session "$1" || auth_rc=$?
    mole_report_program_status working
    return "$auth_rc"
}

clean_xcode_documentation_cache() {
    # Honor the command-wide choice before scanning or requesting credentials.
    [[ "${SYSTEM_CLEAN:-true}" == "true" ]] || return 0
    local doc_cache_root
    doc_cache_root=$(mole_test_path_override MOLE_XCODE_DOCUMENTATION_CACHE_DIR /Library/Developer/Xcode/DocumentationCache)
    [[ -d "$doc_cache_root" ]] || return 0

    local -a index_entries=()
    while IFS= read -r -d '' entry; do
        [[ ! -L "$entry" ]] || continue
        index_entries+=("$entry")
    done < <(command find "$doc_cache_root" -mindepth 1 -maxdepth 1 \( -name "DeveloperDocumentation.index" -o -name "DeveloperDocumentation*.index" \) -print0 2> /dev/null)

    if [[ ${#index_entries[@]} -le 1 ]]; then
        return 0
    fi

    local -a index_mtimes=()
    local entry mtime
    for entry in "${index_entries[@]}"; do
        mtime=$("$STAT_BSD" -f%m "$entry" 2> /dev/null || echo "0")
        [[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
        index_mtimes+=("$mtime")
    done

    # Keep pathnames byte-exact; index names can legally contain newlines.
    local i j key_mtime key_entry
    for ((i = 1; i < ${#index_entries[@]}; i++)); do
        key_entry="${index_entries[$i]}"
        key_mtime="${index_mtimes[$i]}"
        j=$((i - 1))
        while [[ $j -ge 0 && ${index_mtimes[$j]} -lt $key_mtime ]]; do
            index_entries[j + 1]="${index_entries[$j]}"
            index_mtimes[j + 1]="${index_mtimes[$j]}"
            j=$((j - 1))
        done
        index_entries[j + 1]="$key_entry"
        index_mtimes[j + 1]="$key_mtime"
    done

    local -a stale_entries=()
    local idx=0
    for entry in "${index_entries[@]}"; do
        if [[ $idx -eq 0 ]]; then
            idx=$((idx + 1))
            continue
        fi
        stale_entries+=("$entry")
        idx=$((idx + 1))
    done

    if [[ ${#stale_entries[@]} -eq 0 ]]; then
        return 0
    fi

    # Form the same eligible set as the deletion loop before consulting
    # process state. Protected-only work must stay silent instead of promising
    # an Xcode defer that can never be cleaned.
    local -a eligible_stale_entries=()
    local pre_skipped_count=0
    for entry in "${stale_entries[@]}"; do
        [[ ! -L "$entry" ]] || continue
        # Whitelisted entries stay silent, as safe_clean keeps them; only
        # entries Mole itself refuses count as skipped protected items.
        if is_path_whitelisted "$entry"; then
            continue
        fi
        if should_protect_path "$entry" || holds_compiled_model_cache "$entry"; then
            pre_skipped_count=$((pre_skipped_count + 1))
            continue
        fi
        eligible_stale_entries+=("$entry")
    done
    [[ ${#eligible_stale_entries[@]} -gt 0 ]] || return 0
    stale_entries=("${eligible_stale_entries[@]}")

    local process_state=0
    _xcode_xctest_devices_process_running || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $pre_skipped_count -gt 0 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode documentation cache · skipped ${pre_skipped_count} protected items"
            note_activity
        fi
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode documentation cache · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Xcode"
        fi
        return 0
    fi

    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        _xcode_safe_clean_guarded \
            _xcode_delete_guard_allows \
            "Xcode documentation cache" \
            "${stale_entries[@]}" \
            "Xcode documentation cache (old indexes)" || return 0
        return 0
    fi

    if ! _xcode_ensure_sudo_session "Cleaning Xcode documentation cache requires admin access"; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode documentation cache · skipped (sudo denied)"
        note_activity
        return 0
    fi

    local removed_count=0
    local removed_size_kb=0
    local skipped_count=$pre_skipped_count
    local failed_count=0
    local stop_reason=""
    local stale_entry
    for stale_entry in "${stale_entries[@]}"; do
        if is_path_whitelisted "$stale_entry"; then
            continue
        fi
        if should_protect_path "$stale_entry" || holds_compiled_model_cache "$stale_entry"; then
            skipped_count=$((skipped_count + 1))
            continue
        fi
        local stale_size_kb=0
        stale_size_kb=$(_sim_runtime_size_kb "$stale_entry")

        process_state=0
        _xcode_xctest_devices_process_running || process_state=$?
        if [[ $process_state -ne 1 ]]; then
            stop_reason="Xcode or build tools started"
            [[ $process_state -eq 2 ]] && stop_reason="process state unknown"
            break
        fi
        if safe_sudo_remove "$stale_entry" "$stale_size_kb"; then
            removed_count=$((removed_count + 1))
            removed_size_kb=$((removed_size_kb + stale_size_kb))
        else
            failed_count=$((failed_count + 1))
        fi
    done

    if [[ $removed_count -gt 0 ]]; then
        echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Xcode documentation cache · removed ${removed_count} old indexes"
        mole_add_cleaned_row "$removed_count" "$removed_size_kb"
        if [[ $skipped_count -gt 0 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode documentation cache · skipped ${skipped_count} protected items"
        fi
        if [[ $failed_count -gt 0 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode documentation cache · could not remove ${failed_count} old indexes"
        fi
        note_activity
    elif [[ $failed_count -gt 0 ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode documentation cache · could not remove ${failed_count} old indexes"
        if [[ $skipped_count -gt 0 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode documentation cache · skipped ${skipped_count} protected items"
        fi
        note_activity
    elif [[ $skipped_count -gt 0 ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode documentation cache · skipped ${skipped_count} protected items"
        note_activity
    elif [[ -z "$stop_reason" ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode documentation cache · no items removed"
        note_activity
    fi
    if [[ -n "$stop_reason" ]]; then
        if [[ "$stop_reason" == "process state unknown" ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode documentation cache · stopped (${stop_reason})"
            note_activity
        else
            mole_defer_cleanup_family "Xcode"
        fi
    fi
}

_MOLE_XCODE_PROCESS_MATCH=""

# Return 0 when a foreground owner is active, 1 when none is present, and 2
# when the process state cannot be established. Short-lived build and simulator
# tools stay guarded because they can mutate these caches before a device is
# fully booted. CoreSimulatorService and simdiskimaged are
# launchd-managed services that can remain alive after Simulator exits, so
# their existence alone is not evidence that a simulator is active (#1319).
_coresimulator_cache_process_running() {
    local name pid running listing probe_status=0
    _MOLE_XCODE_PROCESS_MATCH=""

    mole_pgrep_any -x Xcode -x Simulator -x xcodebuild -x xctest \
        -x XCTRunner -x simctl || probe_status=$?
    if [[ $probe_status -eq 1 ]]; then
        return 1
    elif [[ $probe_status -ne 0 ]]; then
        debug_log "CoreSimulator process check failed (exit=$probe_status)"
        return 2
    fi

    # Name the first running owner in probe order for the skip message.
    local label_status=0
    listing=$(pgrep -lx 'Xcode|Simulator|xcodebuild|xctest|XCTRunner|simctl' 2> /dev/null) || label_status=$?
    debug_log "CoreSimulator owner name probe exit=$label_status"
    for name in Xcode Simulator xcodebuild xctest XCTRunner simctl; do
        while read -r pid running; do
            if [[ "$running" == "$name" ]]; then
                _MOLE_XCODE_PROCESS_MATCH="$name"
                break 2
            fi
        done <<< "$listing"
    done
    _MOLE_XCODE_PROCESS_MATCH="${_MOLE_XCODE_PROCESS_MATCH:-Xcode or Simulator tools}"
    debug_log "CoreSimulator process detected: $_MOLE_XCODE_PROCESS_MATCH"
    return 0
}

# Return 0 when simctl reports a booted device, 1 for a valid empty result, and
# 2 when the active state cannot be established. Unknown must fail closed
# before system CoreSimulator or XCTest data is removed.
_coresimulator_booted_device_state() {
    if [[ "$_MOLE_SIMCTL_RESOLUTION_STATUS" != "ready" ]]; then
        command -v xcrun > /dev/null 2>&1 || return 2
        local resolve_rc=0
        _resolve_simctl_developer_dir || resolve_rc=$?
        mole_rc_signal "$resolve_rc" && return "$resolve_rc"
        if [[ $resolve_rc -ne 0 ]]; then
            debug_log "Unable to resolve simctl for booted-device check"
            return 2
        fi
    fi

    local booted_output=""
    local probe_status=0
    booted_output=$(_run_simctl "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" list devices booted -j 2> /dev/null) || probe_status=$?
    if [[ $probe_status -ne 0 ]]; then
        debug_log "Booted simulator probe failed (exit=$probe_status)"
        return 2
    fi
    if [[ "$booted_output" != *'"devices"'* ]]; then
        debug_log "Booted simulator probe returned an unexpected response"
        return 2
    fi
    if [[ "$booted_output" == *'"udid"'* ]]; then
        _MOLE_XCODE_PROCESS_MATCH="booted simulator"
        debug_log "CoreSimulator active state detected: booted simulator"
        return 0
    fi

    return 1
}

# Bracket the booted-device probe with the same process check on both sides.
# That structured probe can take several seconds, which is long enough for
# simctl or xcodebuild to start; without the second check the guard would
# authorize a deletion on evidence gathered before the build began.
# Returns the probe tri-state: 0 running, 1 not running, 2 unknown.
_probe_simulator_activity() {
    local process_probe="$1"
    local state=0
    "$process_probe" || state=$?
    [[ $state -eq 1 ]] || return "$state"

    state=0
    _coresimulator_booted_device_state || state=$?
    [[ $state -eq 1 ]] || return "$state"

    state=0
    "$process_probe" || state=$?
    return "$state"
}

_coresimulator_activity_state() {
    _probe_simulator_activity _coresimulator_cache_process_running
}

# Why the probe above answered unknown. Without a usable simctl it cannot ask
# for booted devices, so the skip repeats on every run until Xcode changes:
# name that cause, and "process state unknown" only for a probe that failed.
# -runFirstLaunch is what the xcodebuild man page gives for a pending setup.
_simulator_unknown_reason() {
    case "$_MOLE_SIMCTL_RESOLUTION_STATUS" in
        first-launch-pending) printf 'Xcode setup unfinished, run xcodebuild -runFirstLaunch\n' ;;
        clt-only) printf 'no Xcode app found\n' ;;
        *) printf 'process state unknown\n' ;;
    esac
}

_xcode_xctest_devices_process_running() {
    local match_mode match_pattern match_label probe_status=0

    xcode_build_tooling_process_state || probe_status=$?
    if [[ $probe_status -eq 0 ]]; then
        _MOLE_XCODE_PROCESS_MATCH="Xcode/build tooling"
        return 0
    fi
    [[ $probe_status -eq 1 ]] || return 2

    probe_status=0
    if _coresimulator_cache_process_running; then
        return 0
    else
        probe_status=$?
    fi
    [[ $probe_status -eq 1 ]] || return 2

    while IFS='|' read -r match_mode match_pattern match_label; do
        [[ -n "$match_pattern" ]] || continue
        if pgrep "$match_mode" "$match_pattern" > /dev/null 2>&1; then
            _MOLE_XCODE_PROCESS_MATCH="$match_label"
            debug_log "XCTest process detected: $match_label"
            return 0
        else
            probe_status=$?
        fi
        if [[ $probe_status -ne 1 ]]; then
            debug_log "XCTest process check failed: $match_label (exit=$probe_status)"
            return 2
        fi
    done << 'EOF'
-f|com.apple.dt.XCTest|com.apple.dt.XCTest
-f|XCTest|XCTest
EOF

    return 1
}

_xcode_delete_guard_allows() {
    mole_clean_process_guard _xcode_xctest_devices_process_running "Xcode or build tools started"
}

_coresimulator_delete_guard_allows() {
    mole_clean_process_guard _coresimulator_activity_state "CoreSimulator started"
}

_xctest_devices_activity_state() {
    _probe_simulator_activity _xcode_xctest_devices_process_running
}

_xctest_devices_delete_guard_allows() {
    mole_clean_process_guard _xctest_devices_activity_state "Xcode, XCTest, or Simulator started"
}

_dev_clean_service_worker_process_guarded() {
    local probe="$1"
    local family="$2"
    local display_name="$3"
    local browser_name="$4"
    local cache_path="$5"
    local _MOLE_DEV_PROCESS_GUARD_PROBE="$probe"
    local _MOLE_DEV_PROCESS_GUARD_FAMILY="$family"
    local _MOLE_CLEAN_GUARD_REASON="${family} started"
    local guarded_rc=0

    clean_service_worker_cache \
        "$browser_name" \
        "$cache_path" \
        _dev_process_delete_guard_allows || guarded_rc=$?
    if [[ $guarded_rc -eq 75 ]]; then
        _dev_report_process_guard_stop "$display_name" "$family" "$_MOLE_CLEAN_GUARD_REASON"
        return 1
    fi
    return "$guarded_rc"
}

# Production safe_clean_guarded binds the process probe to its internal
# post-size deletion boundary. Unit-level callers that source this module
# without bin/clean.sh keep the historical safe_clean surface.
_xcode_safe_clean_guarded() {
    local delete_guard="$1"
    local display_name="$2"
    shift 2
    local _MOLE_CLEAN_GUARD_REASON="process state changed"

    if ! declare -f safe_clean_guarded > /dev/null 2>&1; then
        if ! "$delete_guard"; then
            if [[ "$_MOLE_CLEAN_GUARD_REASON" == "process state unknown" ]]; then
                echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (${_MOLE_CLEAN_GUARD_REASON})"
                note_activity
            elif [[ "$delete_guard" == "_coresimulator_delete_guard_allows" ]]; then
                mole_defer_cleanup_family "Simulator"
            else
                mole_defer_cleanup_family "Xcode"
            fi
            return 1
        fi
        safe_clean "$@"
        return $?
    fi

    local guarded_rc=0
    safe_clean_guarded "$delete_guard" "$@" || guarded_rc=$?
    if [[ $guarded_rc -eq 75 ]]; then
        if [[ "$_MOLE_CLEAN_GUARD_REASON" == "process state unknown" ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (${_MOLE_CLEAN_GUARD_REASON})"
            note_activity
        elif [[ "$delete_guard" == "_coresimulator_delete_guard_allows" ]]; then
            mole_defer_cleanup_family "Simulator"
        else
            mole_defer_cleanup_family "Xcode"
        fi
        return 1
    fi
    return "$guarded_rc"
}

clean_xcode_xctest_devices() {
    local xctest_devices_dir
    xctest_devices_dir=$(mole_test_path_override MOLE_XCODE_XCTEST_DEVICES_DIR "$HOME/Library/Developer/XCTestDevices")
    [[ -d "$xctest_devices_dir" ]] || return 0

    # Preserve safe_clean's skip accounting while checking eligibility before
    # the process gate. This avoids a false defer for policy-excluded roots.
    local policy_reason=""
    if should_protect_path "$xctest_devices_dir"; then
        policy_reason="protected"
    elif is_path_whitelisted "$xctest_devices_dir"; then
        policy_reason="whitelist"
    elif declare -f holds_compiled_model_cache > /dev/null 2>&1 && holds_compiled_model_cache "$xctest_devices_dir"; then
        policy_reason="compiled model cache"
    fi
    if [[ -n "$policy_reason" ]]; then
        if declare -p whitelist_skipped_count > /dev/null 2>&1; then
            whitelist_skipped_count=$((whitelist_skipped_count + 1))
        fi
        if declare -f log_operation > /dev/null 2>&1; then
            log_operation "clean" "SKIPPED" "$xctest_devices_dir" "$policy_reason"
        fi
        return 0
    fi

    # Test clones accumulate one UUID directory per test run, so the root
    # grows without bound and a single-tree removal can exceed the per-item
    # removal budget after deleting only part of it. Delete each entry
    # separately so the budget, sink guard, and sizing apply per clone. The
    # root itself stays: Xcode recreates clones inside it. List them before
    # the process gate so an empty root never reports a skip.
    local -a device_entries=()
    local device_entry
    while IFS= read -r -d '' device_entry; do
        device_entries+=("$device_entry")
    done < <(command find "$xctest_devices_dir" -mindepth 1 -maxdepth 1 -print0 2> /dev/null)
    [[ ${#device_entries[@]} -gt 0 ]] || return 0

    local process_state=0
    _xctest_devices_activity_state || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode XCTestDevices · skipped ($(_simulator_unknown_reason))"
            note_activity
        else
            mole_defer_cleanup_family "Xcode"
        fi
        return 0
    fi

    _xcode_safe_clean_guarded \
        _xctest_devices_delete_guard_allows \
        "Xcode XCTestDevices" \
        "${device_entries[@]}" \
        "Xcode XCTestDevices test data" || true
}

clean_xcode_system_coresimulator_caches() {
    # Honor the command-wide choice before scanning or requesting credentials.
    [[ "${SYSTEM_CLEAN:-true}" == "true" ]] || return 0
    local cache_root
    cache_root=$(mole_test_path_override MOLE_XCODE_SYSTEM_CORESIMULATOR_CACHE_DIR /Library/Developer/CoreSimulator/Caches)
    [[ -d "$cache_root" ]] || return 0

    local -a cache_entries=()
    local entry
    while IFS= read -r -d '' entry; do
        cache_entries+=("$entry")
    done < <(command find "$cache_root" -mindepth 1 -maxdepth 1 -print0 2> /dev/null)

    [[ ${#cache_entries[@]} -gt 0 ]] || return 0

    # Match the privileged removal loop before the process gate. Otherwise a
    # protected-only cache root is incorrectly advertised as deferred work.
    local -a eligible_cache_entries=()
    local pre_skipped_count=0
    for entry in "${cache_entries[@]}"; do
        [[ ! -L "$entry" ]] || continue
        # Whitelisted entries stay silent, as safe_clean keeps them; only
        # entries Mole itself refuses count as skipped protected items.
        if is_path_whitelisted "$entry"; then
            continue
        fi
        if should_protect_path "$entry" || holds_compiled_model_cache "$entry"; then
            pre_skipped_count=$((pre_skipped_count + 1))
            continue
        fi
        eligible_cache_entries+=("$entry")
    done
    [[ ${#eligible_cache_entries[@]} -gt 0 ]] || return 0
    cache_entries=("${eligible_cache_entries[@]}")

    local process_state=0
    _coresimulator_activity_state || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode Simulator system cache · skipped ($(_simulator_unknown_reason))"
            note_activity
        else
            mole_defer_cleanup_family "Simulator"
        fi
        return 0
    fi

    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        local total_size_kb=0
        local cleanable_count=0
        local stop_reason=""
        for entry in "${cache_entries[@]}"; do
            process_state=0
            _coresimulator_activity_state || process_state=$?
            if [[ $process_state -ne 1 ]]; then
                stop_reason="CoreSimulator started"
                [[ $process_state -eq 2 ]] && stop_reason="process state unknown"
                break
            fi
            if should_protect_path "$entry" || is_path_whitelisted "$entry" || holds_compiled_model_cache "$entry"; then
                continue
            fi
            local entry_size_kb=""
            local size_rc=0
            entry_size_kb=$(get_path_size_kb "$entry" "" readable 2> /dev/null) || size_rc=$?
            mole_item_size_continues "$size_rc" || return $?
            local size_known=true
            [[ $size_rc -eq 0 && "$entry_size_kb" =~ ^[0-9]+$ ]] || {
                entry_size_kb=0
                size_known=false
            }

            process_state=0
            _coresimulator_activity_state || process_state=$?
            if [[ $process_state -ne 1 ]]; then
                stop_reason="CoreSimulator started"
                [[ $process_state -eq 2 ]] && stop_reason="process state unknown"
                break
            fi
            if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                record_dry_run_cleanup_target "$entry" "$entry_size_kb" 1 "$size_known" || continue
            fi
            total_size_kb=$((total_size_kb + entry_size_kb))
            cleanable_count=$((cleanable_count + 1))
        done
        if [[ "$cleanable_count" -gt 0 ]]; then
            local total_size_human
            total_size_human=$(bytes_to_human "$((total_size_kb * 1024))")
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Xcode Simulator system cache · would remove ${cleanable_count} entries (${total_size_human})"
            note_activity
        fi
        if [[ -n "$stop_reason" ]]; then
            if [[ "$stop_reason" == "process state unknown" ]]; then
                echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode Simulator system cache · stopped (${stop_reason})"
                note_activity
            else
                mole_defer_cleanup_family "Simulator"
            fi
        fi
        return 0
    fi

    if ! _xcode_ensure_sudo_session "Cleaning Xcode Simulator system cache requires admin access"; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Xcode Simulator system cache · skipped (sudo denied)"
        note_activity
        return 0
    fi

    local removed_count=0
    local removed_size_kb=0
    local skipped_count=$pre_skipped_count
    local failed_count=0
    local stop_reason=""
    for entry in "${cache_entries[@]}"; do
        process_state=0
        _coresimulator_activity_state || process_state=$?
        if [[ $process_state -ne 1 ]]; then
            stop_reason="CoreSimulator started"
            [[ $process_state -eq 2 ]] && stop_reason="process state unknown"
            break
        fi
        if is_path_whitelisted "$entry"; then
            continue
        fi
        if should_protect_path "$entry" || holds_compiled_model_cache "$entry"; then
            skipped_count=$((skipped_count + 1))
            continue
        fi
        local entry_size_kb=""
        local size_rc=0
        entry_size_kb=$(get_path_size_kb "$entry" "" readable 2> /dev/null) || size_rc=$?
        mole_item_size_continues "$size_rc" || return $?
        [[ $size_rc -eq 0 && "$entry_size_kb" =~ ^[0-9]+$ ]] || entry_size_kb=0

        # A bounded size probe can still overlap Simulator startup. Recheck
        # immediately before the privileged deletion sink.
        process_state=0
        _coresimulator_activity_state || process_state=$?
        if [[ $process_state -ne 1 ]]; then
            stop_reason="CoreSimulator started"
            [[ $process_state -eq 2 ]] && stop_reason="process state unknown"
            break
        fi
        if safe_sudo_remove "$entry" "$entry_size_kb"; then
            removed_count=$((removed_count + 1))
            removed_size_kb=$((removed_size_kb + entry_size_kb))
        else
            failed_count=$((failed_count + 1))
        fi
    done

    if [[ $removed_count -gt 0 ]]; then
        local removed_human
        removed_human=$(bytes_to_human "$((removed_size_kb * 1024))")
        local line_color
        line_color=$(cleanup_result_color_kb "$removed_size_kb")
        if [[ $skipped_count -gt 0 ]]; then
            echo -e "  ${line_color}${ICON_SUCCESS}${NC} Xcode Simulator system cache · removed ${removed_count} ($(colorize_human_size "${removed_human}")), skipped ${skipped_count} protected"
        else
            echo -e "  ${line_color}${ICON_SUCCESS}${NC} Xcode Simulator system cache · removed ${removed_count} ($(colorize_human_size "${removed_human}"))"
        fi
        if [[ $failed_count -gt 0 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode Simulator system cache · could not remove ${failed_count} entries"
        fi
        mole_add_cleaned_row "$removed_count" "$removed_size_kb"
        note_activity
    elif [[ $failed_count -gt 0 ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode Simulator system cache · could not remove ${failed_count} entries"
        if [[ $skipped_count -gt 0 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Xcode Simulator system cache · skipped ${skipped_count} protected"
        fi
        note_activity
    elif [[ $skipped_count -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Xcode Simulator system cache · skipped ${skipped_count} protected, none removed"
        note_activity
    fi
    if [[ -n "$stop_reason" ]]; then
        if [[ "$stop_reason" == "process state unknown" ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode Simulator system cache · stopped (${stop_reason})"
            note_activity
        else
            mole_defer_cleanup_family "Simulator"
        fi
    fi
}

# Clean old Xcode DeviceSupport versions, keeping the most recent ones.
# Each version holds debug symbols (1-3 GB) for a specific OS build of a device.
# Symbols regenerate automatically when a device running that version is connected.
# Args: $1=directory path, $2=display name (e.g. "iOS DeviceSupport")
clean_xcode_device_support() {
    local ds_dir="$1"
    local display_name="$2"
    local keep_count="${MOLE_XCODE_DEVICE_SUPPORT_KEEP:-2}"
    local -a preview_stale_dirs=()
    [[ "$keep_count" =~ ^[0-9]+$ ]] || keep_count=2

    [[ -d "$ds_dir" ]] || return 0

    local candidate
    local -a preflight_dirs=()
    while IFS= read -r -d '' candidate; do
        preflight_dirs+=("$candidate")
    done < <(command find "$ds_dir" -mindepth 1 -maxdepth 1 -type d -print0 2> /dev/null || true)
    local has_inner_cleanup_target=false
    mole_cleanup_targets_exist \
        "$ds_dir"/*/Symbols/System/Library/Caches/* \
        "$ds_dir"/*.log && has_inner_cleanup_target=true

    local has_stale_cleanup_target=false
    if [[ ${#preflight_dirs[@]} -gt $keep_count ]]; then
        local -a preflight_mtimes=()
        local preflight_mtime=""
        for candidate in "${preflight_dirs[@]}"; do
            if ! preflight_mtime=$("$STAT_BSD" -f%m "$candidate" 2> /dev/null) || [[ ! "$preflight_mtime" =~ ^[0-9]+$ ]]; then
                echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · skipped (metadata unavailable)"
                note_activity
                return 0
            fi
            preflight_mtimes+=("$preflight_mtime")
        done

        local -a preflight_pending_dirs=("${preflight_dirs[@]}")
        local -a preflight_pending_mtimes=("${preflight_mtimes[@]}")
        local preflight_rank=0 preflight_index preflight_best_index
        while [[ ${#preflight_pending_dirs[@]} -gt 0 ]]; do
            preflight_best_index=0
            for ((preflight_index = 1; preflight_index < ${#preflight_pending_dirs[@]}; preflight_index++)); do
                if [[ ${preflight_pending_mtimes[$preflight_index]} -gt ${preflight_pending_mtimes[$preflight_best_index]} ]]; then
                    preflight_best_index=$preflight_index
                fi
            done
            if [[ $preflight_rank -ge $keep_count ]] &&
                ! should_protect_path "${preflight_pending_dirs[$preflight_best_index]}" &&
                ! is_path_whitelisted "${preflight_pending_dirs[$preflight_best_index]}" &&
                ! holds_compiled_model_cache "${preflight_pending_dirs[$preflight_best_index]}"; then
                has_stale_cleanup_target=true
                break
            fi
            preflight_rank=$((preflight_rank + 1))
            unset "preflight_pending_dirs[$preflight_best_index]" "preflight_pending_mtimes[$preflight_best_index]"
            if [[ ${#preflight_pending_dirs[@]} -gt 0 ]]; then
                preflight_pending_dirs=("${preflight_pending_dirs[@]}")
                preflight_pending_mtimes=("${preflight_pending_mtimes[@]}")
            fi
        done
    fi

    if [[ "$has_stale_cleanup_target" != "true" && "$has_inner_cleanup_target" != "true" ]]; then
        return 0
    fi

    # DeviceSupport contains symbols used by active builds, tests, and device
    # debugging. Keep every version when any Xcode tooling is active.
    local process_state=0
    _xcode_xctest_devices_process_running || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Xcode"
        fi
        return 0
    fi

    # Collect version directories (each is a platform version like "17.5 (21F79)")
    local -a version_dirs=()
    local scan_file=""
    scan_file=$(mktemp "${TMPDIR:-/tmp}/mole-device-support.XXXXXX") || {
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · skipped (scan unavailable)"
        note_activity
        return 0
    }
    if ! command find "$ds_dir" -mindepth 1 -maxdepth 1 -print0 > "$scan_file" 2> /dev/null; then
        rm -f "$scan_file" # SAFE: exact temporary file created by mktemp above
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · skipped (scan unavailable)"
        note_activity
        return 0
    fi
    while IFS= read -r -d '' entry; do
        # Skip non-directories (e.g. .log files at the top level)
        [[ -d "$entry" ]] || continue
        version_dirs+=("$entry")
    done < "$scan_file"
    rm -f "$scan_file" # SAFE: exact temporary file created by mktemp above

    if [[ ${#version_dirs[@]} -gt 0 ]]; then
        local -a version_mtimes=()
        local mtime=""
        for entry in "${version_dirs[@]}"; do
            if ! mtime=$("$STAT_BSD" -f%m "$entry" 2> /dev/null) || [[ ! "$mtime" =~ ^[0-9]+$ ]]; then
                echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · skipped (metadata unavailable)"
                note_activity
                return 0
            fi
            version_mtimes+=("$mtime")
        done

        # Sort by modification time (most recent first) without serializing
        # pathnames through newline-delimited text. DeviceSupport is writable by
        # the invoking user, so even unusual names must stay byte-exact.
        local -a sorted_dirs=()
        local -a pending_dirs=("${version_dirs[@]}")
        local -a pending_mtimes=("${version_mtimes[@]}")
        local index best_index
        while [[ ${#pending_dirs[@]} -gt 0 ]]; do
            best_index=0
            for ((index = 1; index < ${#pending_dirs[@]}; index++)); do
                if [[ ${pending_mtimes[$index]} -gt ${pending_mtimes[$best_index]} ]]; then
                    best_index=$index
                fi
            done
            sorted_dirs+=("${pending_dirs[$best_index]}")
            unset "pending_dirs[$best_index]" "pending_mtimes[$best_index]"
            if [[ ${#pending_dirs[@]} -gt 0 ]]; then
                pending_dirs=("${pending_dirs[@]}")
                pending_mtimes=("${pending_mtimes[@]}")
            fi
        done

        # Get stale versions (everything after keep_count)
        local -a stale_dirs=("${sorted_dirs[@]:$keep_count}")

        if [[ ${#stale_dirs[@]} -gt 0 ]]; then
            local stale_size_kb=0 entry_size_kb
            local stale_size_human=""

            if [[ "$DRY_RUN" == "true" ]]; then
                local dry_run_count=0
                local dry_stop_reason=""
                stale_size_kb=0
                for stale_entry in "${stale_dirs[@]}"; do
                    process_state=0
                    _xcode_xctest_devices_process_running || process_state=$?
                    if [[ $process_state -ne 1 ]]; then
                        dry_stop_reason="Xcode or build tools started"
                        [[ $process_state -eq 2 ]] && dry_stop_reason="process state unknown"
                        break
                    fi
                    if should_protect_path "$stale_entry" || is_path_whitelisted "$stale_entry" || holds_compiled_model_cache "$stale_entry"; then
                        continue
                    fi
                    local size_rc=0
                    entry_size_kb=$(get_path_size_kb "$stale_entry" "" readable 2> /dev/null) || size_rc=$?
                    mole_item_size_continues "$size_rc" || return $?
                    local size_known=true
                    [[ $size_rc -eq 0 && "$entry_size_kb" =~ ^[0-9]+$ ]] || {
                        entry_size_kb=0
                        size_known=false
                    }

                    process_state=0
                    _xcode_xctest_devices_process_running || process_state=$?
                    if [[ $process_state -ne 1 ]]; then
                        dry_stop_reason="Xcode or build tools started"
                        [[ $process_state -eq 2 ]] && dry_stop_reason="process state unknown"
                        break
                    fi
                    if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                        mole_record_user_sink_dry_run_target "$stale_entry" "$entry_size_kb" 1 "$size_known" || continue
                    fi
                    preview_stale_dirs+=("$stale_entry")
                    stale_size_kb=$((stale_size_kb + entry_size_kb))
                    dry_run_count=$((dry_run_count + 1))
                done
                if [[ "$dry_run_count" -gt 0 ]]; then
                    stale_size_human=$(bytes_to_human "$((stale_size_kb * 1024))")
                    echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} ${display_name} · would remove ${dry_run_count} old versions (${stale_size_human}), keeping ${keep_count} most recent"
                    note_activity
                fi
                if [[ -n "$dry_stop_reason" ]]; then
                    if [[ "$dry_stop_reason" == "process state unknown" ]]; then
                        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (${dry_stop_reason})"
                        note_activity
                    else
                        mole_defer_cleanup_family "Xcode"
                    fi
                    return 0
                fi
            else
                # Remove old versions
                local removed_count=0
                local removed_size_kb=0
                local stop_reason=""
                for stale_entry in "${stale_dirs[@]}"; do
                    process_state=0
                    _xcode_xctest_devices_process_running || process_state=$?
                    if [[ $process_state -ne 1 ]]; then
                        stop_reason="Xcode or build tools started"
                        [[ $process_state -eq 2 ]] && stop_reason="process state unknown"
                        break
                    fi
                    if should_protect_path "$stale_entry" || is_path_whitelisted "$stale_entry" || holds_compiled_model_cache "$stale_entry"; then
                        continue
                    fi
                    local size_rc=0
                    entry_size_kb=$(get_path_size_kb "$stale_entry" "" readable 2> /dev/null) || size_rc=$?
                    mole_item_size_continues "$size_rc" || return $?
                    [[ $size_rc -eq 0 && "$entry_size_kb" =~ ^[0-9]+$ ]] || entry_size_kb=0

                    # The size probe may consume the full disk-verification
                    # budget. Bind authorization to the deletion boundary by
                    # checking active Xcode tooling again after it completes.
                    process_state=0
                    _xcode_xctest_devices_process_running || process_state=$?
                    if [[ $process_state -ne 1 ]]; then
                        stop_reason="Xcode or build tools started"
                        [[ $process_state -eq 2 ]] && stop_reason="process state unknown"
                        break
                    fi
                    if safe_remove "$stale_entry" "true" "$entry_size_kb"; then
                        removed_count=$((removed_count + 1))
                        removed_size_kb=$((removed_size_kb + entry_size_kb))
                    fi
                done

                if [[ $removed_count -gt 0 ]]; then
                    stale_size_human=$(bytes_to_human "$((removed_size_kb * 1024))")
                    local line_color
                    line_color=$(cleanup_result_color_kb "$removed_size_kb")
                    echo -e "  ${line_color}${ICON_SUCCESS}${NC} ${display_name} · removed ${removed_count} old versions, $(colorize_human_size "${stale_size_human}")"
                    mole_add_cleaned_row "$removed_count" "$removed_size_kb"
                    note_activity
                fi
                if [[ -n "$stop_reason" ]]; then
                    if [[ "$stop_reason" == "process state unknown" ]]; then
                        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (${stop_reason})"
                        note_activity
                    else
                        mole_defer_cleanup_family "Xcode"
                    fi
                    return 0
                fi
            fi
        fi
    fi

    # Clean caches/logs inside kept versions. In dry-run, stale versions still
    # exist on disk but their whole directories are already in the preview
    # ledger, so exclude their children to avoid double-counting.
    local -a inner_cache_targets=()
    local -a log_targets=()
    local stale_dir skip_inner
    for candidate in "$ds_dir"/*/Symbols/System/Library/Caches/*; do
        skip_inner=false
        if [[ "${DRY_RUN:-false}" == "true" && ${#preview_stale_dirs[@]} -gt 0 ]]; then
            for stale_dir in "${preview_stale_dirs[@]}"; do
                case "$candidate" in
                    "$stale_dir"/*)
                        skip_inner=true
                        break
                        ;;
                esac
            done
        fi
        [[ "$skip_inner" == "true" ]] && continue
        mole_cleanup_targets_exist "$candidate" && inner_cache_targets+=("$candidate")
    done
    for candidate in "$ds_dir"/*.log; do
        mole_cleanup_targets_exist "$candidate" && log_targets+=("$candidate")
    done
    if [[ ${#inner_cache_targets[@]} -eq 0 && ${#log_targets[@]} -eq 0 ]]; then
        return 0
    fi

    if [[ "${DRY_RUN:-false}" != "true" ]]; then
        process_state=0
        _xcode_xctest_devices_process_running || process_state=$?
        if [[ $process_state -ne 1 ]]; then
            local stop_reason="Xcode or build tools started"
            [[ $process_state -eq 2 ]] && stop_reason="process state unknown"
            if [[ "$stop_reason" == "process state unknown" ]]; then
                echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (${stop_reason})"
                note_activity
            else
                mole_defer_cleanup_family "Xcode"
            fi
            return 0
        fi
    fi
    if [[ ${#inner_cache_targets[@]} -gt 0 ]]; then
        _xcode_safe_clean_guarded \
            _xcode_delete_guard_allows \
            "$display_name symbol cache" \
            "${inner_cache_targets[@]}" \
            "$display_name symbol cache" || return 0
    fi
    if [[ ${#log_targets[@]} -gt 0 ]]; then
        _xcode_safe_clean_guarded \
            _xcode_delete_guard_allows \
            "$display_name logs" \
            "${log_targets[@]}" \
            "$display_name logs" || return 0
    fi
}

_sim_runtime_size_kb() {
    local target_path="$1"
    local size_kb=0
    if [[ "${SYSTEM_CLEAN:-true}" == "true" ]] && has_sudo_session; then
        size_kb=$(run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" sudo -n du -skP "$target_path" 2> /dev/null | command awk 'NR==1 {print $1; exit}' || echo "0")
    else
        size_kb=$(run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" du -skP "$target_path" 2> /dev/null | command awk 'NR==1 {print $1; exit}' || echo "0")
    fi

    [[ "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0
    echo "$size_kb"
}

_MOLE_SIMCTL_DEVELOPER_DIR=""
_MOLE_SIMCTL_RESOLUTION_STATUS="unavailable"
_MOLE_SIMCTL_XCODE_APP_ROOTS=(
    "/Applications"
    "$HOME/Applications"
)

# Both checks below can start xcodebuild: `xcrun --find` runs `xcodebuild
# -find` whenever its lookup cache (xcrun_db) misses, and the first-launch check
# is xcodebuild itself. On an Intel Mac (i5-5350U, macOS 12.7.6, Xcode 14.2) a
# cold xcodebuild start took 12.1s, and an xcrun lookup with its cache cleared
# took 1.3s warm, so the old 2s and 5s bounds failed every check in a cold mo
# clean: XCTestDevices and the simulator caches were skipped as "process state
# unknown", the unavailable-simulator step said simctl could not be resolved,
# and a 1.3GB CoreSimulator dyld cache stayed. Warm, each takes about a second;
# a timeout still keeps simctl off.
_MOLE_XCODEBUILD_PROBE_SEC=30

_simctl_developer_dir_is_usable() {
    local developer_dir="$1"
    [[ -d "$developer_dir" ]] || return 1

    run_with_timeout "$_MOLE_XCODEBUILD_PROBE_SEC" \
        env "DEVELOPER_DIR=$developer_dir" xcrun --find simctl > /dev/null 2>&1
}

# simctl on an Xcode whose first-launch packages (CoreSimulator among them) are
# not installed asks macOS to install them behind an administrator prompt. A
# cleanup run must never be what installs Xcode components, least of all for
# users pinned to a simulator version, so check with the owner's read-only
# status query first and leave simctl alone until Xcode itself finishes setup.
# A developer dir without its own xcodebuild cannot be checked and is used as
# before; a timeout or any other status keeps simctl off, and a signal is
# returned so the run cancels. The bound is the xcodebuild start bound above,
# because a cold xcodebuild start is far slower than the warm 0.1 s.
_simctl_first_launch_complete() {
    local developer_dir="$1"
    local xcodebuild_bin="$developer_dir/usr/bin/xcodebuild"
    [[ -x "$xcodebuild_bin" ]] || return 0
    run_with_timeout "$_MOLE_XCODEBUILD_PROBE_SEC" \
        env "DEVELOPER_DIR=$developer_dir" "$xcodebuild_bin" -checkFirstLaunchStatus > /dev/null 2>&1
}

_simctl_accept_developer_dir() {
    local developer_dir="$1"
    local first_launch_rc=0
    _simctl_first_launch_complete "$developer_dir" || first_launch_rc=$?
    if [[ $first_launch_rc -ne 0 ]]; then
        _MOLE_SIMCTL_RESOLUTION_STATUS="first-launch-pending"
        mole_rc_signal "$first_launch_rc" && return "$first_launch_rc"
        mole_rc_timeout "$first_launch_rc" && _MOLE_SIMCTL_RESOLUTION_STATUS="first-launch-unknown"
        debug_log "Xcode first-launch setup is unfinished; leaving simctl alone: $developer_dir"
        return 1
    fi
    _MOLE_SIMCTL_DEVELOPER_DIR="$developer_dir"
    _MOLE_SIMCTL_RESOLUTION_STATUS="ready"
}

# Resolve simctl without changing the machine-wide xcode-select setting.
# An explicit DEVELOPER_DIR is authoritative: if it is invalid, do not
# silently switch the caller to a different Xcode installation.
_resolve_simctl_developer_dir() {
    _MOLE_SIMCTL_DEVELOPER_DIR=""
    _MOLE_SIMCTL_NEEDS_DEVELOPER_DIR=false
    _MOLE_SIMCTL_RESOLUTION_STATUS="unavailable"

    if [[ -n "${DEVELOPER_DIR:-}" ]]; then
        if _simctl_developer_dir_is_usable "$DEVELOPER_DIR"; then
            _simctl_accept_developer_dir "$DEVELOPER_DIR"
            return
        fi

        _MOLE_SIMCTL_RESOLUTION_STATUS="explicit-invalid"
        debug_log "Explicit DEVELOPER_DIR does not provide simctl: $DEVELOPER_DIR"
        return 1
    fi

    local selected_developer_dir=""
    local selected_is_clt=false
    if command -v xcode-select > /dev/null 2>&1; then
        selected_developer_dir=$(xcode-select -p 2> /dev/null || true)
    fi
    case "$selected_developer_dir" in
        /Library/Developer/CommandLineTools | /Library/Developer/CommandLineTools/)
            selected_is_clt=true
            ;;
        "")
            return 1
            ;;
        *)
            if _simctl_developer_dir_is_usable "$selected_developer_dir"; then
                _simctl_accept_developer_dir "$selected_developer_dir"
                return
            fi
            debug_log "Selected Xcode does not provide simctl: $selected_developer_dir"
            return 1
            ;;
    esac

    local -a candidates=()
    local app_root candidate_app candidate_developer_dir
    local xcode_app_found=false
    local nullglob_was_set=0
    shopt -q nullglob && nullglob_was_set=1
    shopt -s nullglob
    for app_root in "${_MOLE_SIMCTL_XCODE_APP_ROOTS[@]}"; do
        [[ -d "$app_root" ]] || continue
        for candidate_app in "$app_root"/Xcode*.app; do
            [[ -d "$candidate_app" ]] || continue
            xcode_app_found=true
            candidate_developer_dir="$candidate_app/Contents/Developer"
            if _simctl_developer_dir_is_usable "$candidate_developer_dir"; then
                candidates+=("$candidate_developer_dir")
            fi
        done
    done
    if [[ $nullglob_was_set -eq 0 ]]; then
        shopt -u nullglob
    fi

    if [[ "$selected_is_clt" == true && "$xcode_app_found" == false ]]; then
        _MOLE_SIMCTL_RESOLUTION_STATUS="clt-only"
        debug_log "Standalone Command Line Tools selected; no Xcode app is installed"
        return 1
    fi

    if [[ ${#candidates[@]} -eq 1 ]]; then
        _simctl_accept_developer_dir "${candidates[0]}" || return 1
        _MOLE_SIMCTL_NEEDS_DEVELOPER_DIR=true
        debug_log "Using detected Xcode for simctl: ${candidates[0]%/Contents/Developer}"
        return 0
    fi

    if [[ ${#candidates[@]} -gt 1 ]]; then
        _MOLE_SIMCTL_RESOLUTION_STATUS="ambiguous"
        for candidate_developer_dir in "${candidates[@]}"; do
            debug_log "simctl Xcode candidate: ${candidate_developer_dir%/Contents/Developer}"
        done
    fi

    return 1
}

_run_simctl() {
    local timeout_seconds="$1"
    shift

    [[ "$_MOLE_SIMCTL_RESOLUTION_STATUS" == "ready" ]] || return 127
    run_with_timeout "$timeout_seconds" \
        env "DEVELOPER_DIR=$_MOLE_SIMCTL_DEVELOPER_DIR" xcrun simctl "$@"
}

_simctl_debug_excerpt() {
    local value="$1"
    value=$(printf '%s' "$value" | LC_ALL=C tr '\r\n\t' '   ' | LC_ALL=C tr -cd '[:print:] ') || value=""

    if [[ -n "${HOME:-}" ]]; then
        local prefix suffix
        while [[ "$value" == *"$HOME"* ]]; do
            prefix=${value%%"$HOME"*}
            suffix=${value#*"$HOME"}
            value="${prefix}~${suffix}"
        done
    fi

    if [[ ${#value} -gt 240 ]]; then
        value="${value:0:240}..."
    fi
    printf '%s' "$value"
}

_debug_simctl_probe_stderr() {
    local attempt="$1"
    local raw_stderr="$2"
    local excerpt
    excerpt=$(_simctl_debug_excerpt "$raw_stderr")
    [[ -n "$excerpt" ]] || return 0
    debug_log "simctl probe $attempt stderr: $excerpt"
}

# Installed simulator runtimes that no device uses. Distinct from
# unavailable-simulator cleanup (devices orphaned by a removed runtime):
# this is the inverse, a runtime left behind after its last device went
# away. The runtime volume and cryptex roots under /Library/Developer/
# CoreSimulator are Apple-owned and never touched or listed; mount absence
# proves nothing about ownership or obsolescence. Nothing in macOS or Xcode reports it, so an 8GB download can sit
# unreferenced indefinitely.
#
# Review-only by design. A runtime is a toolchain payload that only Apple
# can serve again, so it stays off the blanket delete path the same way
# other downloaded toolchain roots do; the value here is naming the exact
# orphan and the owner command, which is information the user cannot get
# from simctl directly.
#
# The join keys on runtimeIdentifier from `-j` output, never on the printed
# runtime name. The two human-readable listings disagree by design: `runtime
# list` heads each image with the image version ("iOS 26.4.1") while `list
# devices` groups under the runtime's short name ("iOS 26.4"), so a name join
# calls every point release an orphan and tells the user to delete a runtime
# its simulators are still bound to.

# One tab-separated row per orphaned runtime image: id, platform, version,
# build, sizeBytes. Reads both `-j` payloads in a single awk pass, devices
# first, then joins on runtimeIdentifier.
#
# A row survives only on complete evidence. The image must be Ready and
# deletable, so nothing mid-download or owned by Xcode itself is offered. Its
# runtime identifier must be served by exactly one installed image, because
# the device list keys on the identifier and cannot say which of two images
# the devices belong to. And udid entries are counted rather than trusting how
# an empty array happens to be rendered.
_simctl_orphan_runtime_rows() {
    printf '%s\n=== MOLE RUNTIME PAYLOAD ===\n%s\n' "$1" "$2" | awk '
        function val(line,   v) {
            v = line
            sub(/^ *"[^"]+" *: */, "", v)
            sub(/,$/, "", v)
            gsub(/^"|"$/, "", v)
            return v
        }
        function key(line,   k) {
            k = line
            sub(/^ *"/, "", k)
            sub(/" *:.*$/, "", k)
            return k
        }
        function flush_device_group() {
            if (group != "" && members > 0) used[group] = 1
            group = ""
            members = 0
        }
        function flush_runtime_image() {
            if (id == "" || rid == "") return
            n++
            r_id[n] = id
            r_rid[n] = rid
            r_ver[n] = ver
            r_build[n] = build
            r_size[n] = size
            r_del[n] = del
            r_state[n] = state
            served[rid]++
            id = ""; rid = ""; ver = ""; build = ""; size = ""; del = ""; state = ""
        }
        /^=== MOLE RUNTIME PAYLOAD ===$/ { flush_device_group(); phase = 2; next }
        phase != 2 {
            if (!in_devices) { if ($0 ~ /^  "devices" *:/) in_devices = 1; next }
            if ($0 ~ /^    "/) { flush_device_group(); group = key($0); next }
            if ($0 ~ /^  \}/) { flush_device_group(); in_devices = 0; next }
            if ($0 ~ /"udid"/) members++
            next
        }
        /^  "[^"]+" *: *\{/ { flush_runtime_image(); id = key($0); next }
        /^    "runtimeIdentifier" *:/ { rid = val($0); next }
        /^    "version" *:/ { ver = val($0); next }
        /^    "build" *:/ { build = val($0); next }
        /^    "sizeBytes" *:/ { size = val($0); next }
        /^    "deletable" *:/ { del = val($0); next }
        /^    "state" *:/ { state = val($0); next }
        END {
            flush_runtime_image()
            for (i = 1; i <= n; i++) {
                if (r_state[i] != "Ready" || r_del[i] != "true") continue
                if (served[r_rid[i]] != 1) continue
                if (r_rid[i] in used) continue
                platform = r_rid[i]
                sub(/^.*\./, "", platform)
                sub(/-.*$/, "", platform)
                if (platform == "") platform = "Simulator"
                printf "%s\t%s\t%s\t%s\t%s\n", r_id[i], platform, r_ver[i], r_build[i], r_size[i]
            }
        }'
}

# Review-only: prints a hint naming the owner command, never deletes. A
# simctl timeout here (cold CoreSimulatorService) only costs this run its
# hint, so it is a debug-logged skip rather than a run-wide cancellation.
# Signals (>=128) still propagate so Ctrl-C stays sticky.
check_orphaned_simulator_runtimes() {
    command -v xcrun > /dev/null 2>&1 || return 0
    [[ "${_MOLE_SIMCTL_RESOLUTION_STATUS:-}" == "ready" ]] || return 0

    local runtime_json="" device_json="" probe_status=0
    runtime_json=$(_run_simctl "$MOLE_TIMEOUT_PKG_LIST_SEC" runtime list -j 2> /dev/null) || probe_status=$?
    if [[ $probe_status -ne 0 ]]; then
        [[ $probe_status -ge 128 ]] && return "$probe_status"
        debug_log "Orphaned runtime review skipped: runtime probe failed (exit=$probe_status)"
        return 0
    fi

    probe_status=0
    device_json=$(_run_simctl "$MOLE_TIMEOUT_PKG_LIST_SEC" list devices -j 2> /dev/null) || probe_status=$?
    if [[ $probe_status -ne 0 ]]; then
        [[ $probe_status -ge 128 ]] && return "$probe_status"
        debug_log "Orphaned runtime review skipped: device probe failed (exit=$probe_status)"
        return 0
    fi
    # Without a recognizable device payload there is no evidence of absence,
    # only absence of evidence.
    [[ "$device_json" == *'"devices"'* ]] || return 0

    local combined_device_json="$device_json"
    local previews_set="${HOME:+${HOME%/}/Library/Developer/Xcode/UserData/Previews/Simulator Devices}"
    if [[ -n "$previews_set" && -d "$previews_set" && ! -L "$previews_set" ]]; then
        local previews_device_json=""
        probe_status=0
        previews_device_json=$(_run_simctl "$MOLE_TIMEOUT_PKG_LIST_SEC" --set "$previews_set" list devices -j 2> /dev/null) || probe_status=$?
        if [[ $probe_status -ne 0 ]]; then
            [[ $probe_status -ge 128 ]] && return "$probe_status"
            debug_log "Orphaned runtime review skipped: Previews device probe failed (exit=$probe_status)"
            return 0
        fi
        [[ "$previews_device_json" == *'"devices"'* ]] || return 0
        combined_device_json+=$'\n'"$previews_device_json"
    fi

    local id platform version build size_bytes size_note build_note command_hint
    # Rows print below the caller's spinner line, so clear it first.
    stop_section_spinner
    while IFS=$'\t' read -r id platform version build size_bytes; do
        [[ -n "$id" && -n "$platform" ]] || continue
        size_note=""
        [[ "$size_bytes" =~ ^[0-9]+$ ]] && size_note=", $(bytes_to_human "$size_bytes")"
        build_note="${build:+ ($build)}"
        if [[ "${_MOLE_SIMCTL_NEEDS_DEVELOPER_DIR:-false}" == "true" && -n "${_MOLE_SIMCTL_DEVELOPER_DIR:-}" ]]; then
            printf -v command_hint 'env DEVELOPER_DIR=%q xcrun simctl runtime delete %q' "$_MOLE_SIMCTL_DEVELOPER_DIR" "$id"
        else
            printf -v command_hint 'xcrun simctl runtime delete %q' "$id"
        fi
        printf '  %s%s%s Orphaned simulator runtime · %s %s%s%s · no devices in default set · remove with %s%s%s\n' "$GRAY" "$ICON_REVIEW" "$NC" "$platform" "$version" "$build_note" "$size_note" "$GRAY" "$command_hint" "$NC"
        note_activity
    done < <(_simctl_orphan_runtime_rows "$combined_device_json" "$runtime_json")
    return 0
}

clean_dev_mobile() {
    check_android_ndk
    clean_xcode_documentation_cache || return $?
    clean_xcode_system_coresimulator_caches || return $?
    clean_xcode_xctest_devices || return $?

    if command -v xcrun > /dev/null 2>&1; then
        local resolve_rc=0
        _resolve_simctl_developer_dir || resolve_rc=$?
        mole_rc_signal "$resolve_rc" && return "$resolve_rc"
        if [[ "$_MOLE_SIMCTL_RESOLUTION_STATUS" == "ambiguous" ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode unavailable simulators · multiple Xcode apps found; set DEVELOPER_DIR"
            note_activity
        elif [[ "$_MOLE_SIMCTL_RESOLUTION_STATUS" == "explicit-invalid" ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode unavailable simulators · DEVELOPER_DIR has no simctl"
            note_activity
        elif [[ "$_MOLE_SIMCTL_RESOLUTION_STATUS" == "clt-only" ]]; then
            debug_log "Skipping unavailable simulator cleanup without a full Xcode installation"
        elif [[ "$_MOLE_SIMCTL_RESOLUTION_STATUS" == first-launch-* ]]; then
            debug_log "Skipping simulator cleanup until Xcode finishes its first-launch setup"
        elif [[ "$_MOLE_SIMCTL_RESOLUTION_STATUS" == "ready" ]]; then
            debug_log "Checking for unavailable Xcode simulators"
            debug_log "Resolved simctl DEVELOPER_DIR: $_MOLE_SIMCTL_DEVELOPER_DIR"
            local unavailable_before=0
            local unavailable_after=0
            local removed_unavailable=0
            local unavailable_size_kb=0
            local unavailable_size_human="0B"
            local -a unavailable_udids=()
            local unavailable_udid=""
            local unavailable_devices_output=""

            # The unavailable-device listing is both the capability probe and
            # the data this cleanup needs. A separate `list devices` launch
            # made every successful clean wait for CoreSimulator twice.
            # CoreSimulatorService can still need a warm-up retry (#890).
            local simctl_available=true
            local simctl_probe_ok=false
            local simctl_probe_first_status=0
            local simctl_probe_retry_status=0
            local simctl_probe_first_stderr=""
            local simctl_probe_retry_stderr=""
            local simctl_probe_stderr_file=""
            local simctl_probe_stderr_target="/dev/null"
            if ensure_mole_temp_root && [[ -n "${MOLE_RESOLVED_TMPDIR:-}" ]]; then
                simctl_probe_stderr_file=$(mktemp "$MOLE_RESOLVED_TMPDIR/mole-simctl-probe.XXXXXX" 2> /dev/null || true)
            fi
            if [[ -n "$simctl_probe_stderr_file" ]]; then
                simctl_probe_stderr_target="$simctl_probe_stderr_file"
            else
                debug_log "Unable to create simctl probe stderr capture file"
            fi

            # A cold CoreSimulatorService can take seconds per probe; without a
            # spinner the last printed row looks like the run has stopped.
            start_section_spinner "Checking Xcode simulators..."
            if unavailable_devices_output=$(_run_simctl \
                "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" list devices unavailable \
                2> "$simctl_probe_stderr_target"); then
                simctl_probe_ok=true
            else
                simctl_probe_first_status=$?
                unavailable_devices_output=""
                if [[ -n "$simctl_probe_stderr_file" ]]; then
                    simctl_probe_first_stderr=$(< "$simctl_probe_stderr_file")
                    : > "$simctl_probe_stderr_file"
                fi
                if unavailable_devices_output=$(_run_simctl \
                    "$MOLE_TIMEOUT_PKG_LIST_SEC" list devices unavailable \
                    2> "$simctl_probe_stderr_target"); then
                    simctl_probe_ok=true
                    simctl_probe_retry_status=0
                    debug_log "simctl probe succeeded on retry (CoreSimulatorService warmup)"
                else
                    simctl_probe_retry_status=$?
                    unavailable_devices_output=""
                fi
                if [[ -n "$simctl_probe_stderr_file" ]]; then
                    simctl_probe_retry_stderr=$(< "$simctl_probe_stderr_file")
                fi
                debug_log "simctl probe statuses: first=$simctl_probe_first_status retry=$simctl_probe_retry_status"
                _debug_simctl_probe_stderr "first" "$simctl_probe_first_stderr"
                _debug_simctl_probe_stderr "retry" "$simctl_probe_retry_stderr"
            fi
            if [[ -n "$simctl_probe_stderr_file" ]]; then
                rm -f -- "$simctl_probe_stderr_file" 2> /dev/null || true # SAFE: exact temporary file created by mktemp above
            fi
            if [[ "$simctl_probe_ok" != "true" ]]; then
                stop_section_spinner
                if mole_rc_timeout "$simctl_probe_first_status" && mole_rc_timeout "$simctl_probe_retry_status"; then
                    echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode unavailable simulators · simctl probe timed out"
                else
                    local simctl_probe_exit_code=$simctl_probe_retry_status
                    if mole_rc_timeout "$simctl_probe_exit_code"; then
                        simctl_probe_exit_code=$simctl_probe_first_status
                    fi
                    echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode unavailable simulators · simctl probe failed (exit=${simctl_probe_exit_code})"
                fi
                note_activity
                simctl_available=false
            fi

            if [[ "$simctl_available" == "true" ]]; then
                unavailable_before=$(printf '%s\n' "$unavailable_devices_output" | command awk '/\(unavailable/ { count++ } END { print count+0 }')
                [[ "$unavailable_before" =~ ^[0-9]+$ ]] || unavailable_before=0
                while IFS= read -r unavailable_udid; do
                    [[ -n "$unavailable_udid" ]] && unavailable_udids+=("$unavailable_udid")
                done < <(
                    printf '%s\n' "$unavailable_devices_output" |
                        command sed -nE 's/.*\(([0-9A-Fa-f-]{36})\).*\(unavailable.*/\1/p' || true
                )
                local -a unavailable_sizes_kb=() unavailable_sizes_known=()
                if [[ ${#unavailable_udids[@]} -gt 0 ]]; then
                    local udid idx=0
                    for udid in "${unavailable_udids[@]}"; do
                        local simulator_device_path="$HOME/Library/Developer/CoreSimulator/Devices/$udid"
                        local simulator_size_kb="" size_known="true" size_rc=0
                        if [[ -d "$simulator_device_path" ]]; then
                            simulator_size_kb=$(get_path_size_kb "$simulator_device_path" "" readable) || size_rc=$?
                            mole_item_size_continues "$size_rc" || return $?
                            if [[ $size_rc -ne 0 || ! "$simulator_size_kb" =~ ^[0-9]+$ ]]; then
                                simulator_size_kb=0
                                size_known="false"
                            fi
                            unavailable_size_kb=$((unavailable_size_kb + simulator_size_kb))
                        else
                            simulator_size_kb=0
                            size_known="false"
                        fi
                        unavailable_sizes_kb[idx]="$simulator_size_kb"
                        unavailable_sizes_known[idx]="$size_known"
                        idx=$((idx + 1))
                    done
                fi
                unavailable_size_human=$(bytes_to_human "$((unavailable_size_kb * 1024))")

                if [[ "$DRY_RUN" == "true" ]]; then
                    if ((unavailable_before > 0)); then
                        local idx=0
                        for unavailable_udid in "${unavailable_udids[@]}"; do
                            local unavailable_path="$HOME/Library/Developer/CoreSimulator/Devices/$unavailable_udid"
                            if [[ -d "$unavailable_path" ]] && declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                                record_dry_run_cleanup_target "$unavailable_path" \
                                    "${unavailable_sizes_kb[$idx]:-0}" 1 "${unavailable_sizes_known[$idx]:-false}" || true
                            fi
                            idx=$((idx + 1))
                        done
                        stop_section_spinner
                        echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Xcode unavailable simulators · would clean ${unavailable_before}, ${unavailable_size_human}"
                        note_activity
                    else
                        debug_log "Xcode unavailable simulators already clean"
                    fi
                else
                    # Skip if no unavailable simulators
                    if ((unavailable_before == 0)); then
                        debug_log "Xcode unavailable simulators already clean"
                    else
                        start_section_spinner "Checking unavailable simulators..."

                        # Capture error output for diagnostics
                        local delete_output
                        local delete_exit_code=0
                        delete_output=$(_run_simctl "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" delete unavailable 2>&1) || delete_exit_code=$?

                        if [[ $delete_exit_code -eq 0 ]]; then
                            # Record the successful deletion before the recount can be interrupted.
                            log_operation "${MOLE_CURRENT_COMMAND:-clean}" "REMOVED" "simctl delete unavailable" "owner command"
                            local recount_exit_code=0
                            unavailable_devices_output=$(_run_simctl "$MOLE_TIMEOUT_PKG_LIST_SEC" list devices unavailable 2> /dev/null) || recount_exit_code=$?
                            stop_section_spinner
                            if [[ $recount_exit_code -ne 0 ]]; then
                                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Xcode unavailable simulators · cleanup completed, unable to verify remaining devices"
                                debug_log "simctl recount returned $recount_exit_code"
                            else
                                unavailable_after=$(printf '%s\n' "$unavailable_devices_output" | command awk '/\(unavailable/ { count++ } END { print count+0 }')
                                [[ "$unavailable_after" =~ ^[0-9]+$ ]] || unavailable_after=0

                                removed_unavailable=$((unavailable_before - unavailable_after))
                                if ((removed_unavailable < 0)); then
                                    removed_unavailable=0
                                fi

                                local line_color
                                line_color=$(cleanup_result_color_kb "$unavailable_size_kb")
                                if ((removed_unavailable > 0)); then
                                    echo -e "  ${line_color}${ICON_SUCCESS}${NC} Xcode unavailable simulators · removed ${removed_unavailable}, $(colorize_human_size "${unavailable_size_human}")"
                                    mole_add_cleaned_row "$removed_unavailable" "$unavailable_size_kb"
                                else
                                    echo -e "  ${line_color}${ICON_SUCCESS}${NC} Xcode unavailable simulators · cleanup completed, $(colorize_human_size "${unavailable_size_human}")"
                                fi
                            fi
                        else
                            stop_section_spinner

                            if mole_rc_signal "$delete_exit_code"; then
                                debug_log "simctl delete unavailable interrupted (exit $delete_exit_code)"
                                _mole_record_clean_cancellation "$delete_exit_code" "Xcode unavailable simulators"
                                return "$delete_exit_code"
                            fi

                            # Analyze error and provide helpful message
                            local error_hint=""
                            # simctl reports a macOS privacy refusal as "You don't
                            # have permission" / "Operation not permitted" (NSCocoa
                            # 513), never as "permission denied".
                            if grep -qi "permission denied\|have permission\|operation not permitted" <<< "$delete_output"; then
                                error_hint=" (macOS denied access)"
                            elif grep -qi "in use\|busy" <<< "$delete_output"; then
                                error_hint=" (device in use)"
                            elif grep -qi "unable to boot\|failed to boot" <<< "$delete_output"; then
                                error_hint=" (boot failure)"
                            elif grep -qi "service" <<< "$delete_output"; then
                                error_hint=" (CoreSimulator service issue)"
                            fi

                            # Native simctl owns simulator state. A nonzero result can
                            # mean the device became active after the list, so never
                            # bypass it with direct directory removal.
                            if mole_rc_timeout "$delete_exit_code"; then
                                echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode unavailable simulators · cleanup timed out"
                                debug_log "simctl delete unavailable timed out"
                            else
                                echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode unavailable simulators cleanup failed${error_hint}"
                                debug_log "simctl delete error: $delete_output"
                            fi
                        fi
                        note_activity
                    fi
                fi # Close if ((unavailable_before == 0))
            fi     # End of simctl_available check
            # The review reads the same service the listing above just failed
            # to reach; two more bounded waits would not warm it any faster.
            if [[ "$simctl_available" == "true" ]]; then
                start_section_spinner "Checking simulator runtimes..."
                local orphan_review_status=0
                check_orphaned_simulator_runtimes || orphan_review_status=$?
                stop_section_spinner
                ((orphan_review_status == 0)) || return "$orphan_review_status"
            else
                debug_log "Orphaned runtime review skipped: unavailable-simulator probe failed"
            fi
        else
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Xcode unavailable simulators · simctl could not be resolved"
            note_activity
        fi
    fi
    # Old DeviceSupport versions (debug symbols for connected devices), one
    # folder per OS build. Each creates a 1-3 GB folder of debug symbols. Only the
    # versions matching currently used devices are needed; older ones regenerate
    # on device connect. xrOS is the older name for visionOS.
    # Keep this list covering every platform find_app_files sweeps on uninstall.
    clean_xcode_device_support ~/Library/Developer/Xcode/iOS\ DeviceSupport "iOS DeviceSupport" || return $?
    clean_xcode_device_support ~/Library/Developer/Xcode/macOS\ DeviceSupport "macOS DeviceSupport" || return $?
    clean_xcode_device_support ~/Library/Developer/Xcode/watchOS\ DeviceSupport "watchOS DeviceSupport" || return $?
    clean_xcode_device_support ~/Library/Developer/Xcode/tvOS\ DeviceSupport "tvOS DeviceSupport" || return $?
    clean_xcode_device_support ~/Library/Developer/Xcode/visionOS\ DeviceSupport "visionOS DeviceSupport" || return $?
    clean_xcode_device_support ~/Library/Developer/Xcode/xrOS\ DeviceSupport "xrOS DeviceSupport" || return $?
    # Simulator runtime caches.
    _xcode_safe_clean_guarded \
        _coresimulator_delete_guard_allows \
        "Simulator runtime cache" \
        ~/Library/Developer/CoreSimulator/Profiles/Runtimes/*/Contents/Resources/RuntimeRoot/System/Library/Caches/* \
        "Simulator runtime cache" || return 0
    _dev_safe_clean_owner_absent_cache _android_studio_process_state "Android Studio" \
        ~/Library/Caches/Google/AndroidStudio*/* "Android Studio cache" || return $?
    # safe_clean ~/Library/Caches/CocoaPods/* "CocoaPods cache"
    # safe_clean ~/.cache/flutter/* "Flutter cache"
    safe_clean ~/.android/build-cache/* "Android build cache"
    safe_clean ~/.android/cache/* "Android SDK cache"
    _xcode_safe_clean_guarded \
        _xcode_delete_guard_allows \
        "Xcode Interface Builder cache" \
        ~/Library/Developer/Xcode/UserData/IB\ Support/* \
        "Xcode Interface Builder cache" || return 0
    safe_clean ~/.cache/swift-package-manager/* "Swift package manager cache"
    safe_clean ~/Library/Caches/org.swift.swiftpm/* "Swift package manager library cache"
    # Expo/React Native caches (preserve state.json which contains auth tokens).
    safe_clean ~/.expo/expo-go/* "Expo Go cache"
    safe_clean ~/.expo/android-apk-cache/* "Expo Android APK cache"
    safe_clean ~/.expo/ios-simulator-app-cache/* "Expo iOS simulator app cache"
    safe_clean ~/.expo/native-modules-cache/* "Expo native modules cache"
    safe_clean ~/.expo/schema-cache/* "Expo schema cache"
    safe_clean ~/.expo/template-cache/* "Expo template cache"
    safe_clean ~/.expo/versions-cache/* "Expo versions cache"
}
# Gradle rebuilds this API jar locally, even offline. Its mtime alone says
# nothing about use: Gradle checks fileHashes.lock for version inactivity.
_gradle_api_jar_is_stale() {
    local jar="$1" caches="$HOME/.gradle/caches" version root entry now metadata
    version=${jar#"$caches/"}
    version=${version%%/*}
    [[ "$version" =~ ^[0-9]+[.][0-9]+([.][0-9]+)?$ ]] || return 1
    root="$caches/$version"
    [[ "$jar" == "$root/generated-gradle-jars/gradle-api-$version.jar" ]] || return 1
    for entry in "$HOME/.gradle" "$caches" "$root" "$root/fileHashes" "$root/generated-gradle-jars"; do
        [[ ! -L "$entry" && -d "$entry" && -O "$entry" ]] || return 1
    done
    now=$(get_epoch_seconds)
    [[ "$now" =~ ^[1-9][0-9]*$ ]] || return 1
    for entry in "$root/fileHashes/fileHashes.lock" "$root/generated-gradle-jars/generated-gradle-jars.lock" "$jar"; do
        [[ ! -L "$entry" && -f "$entry" && -O "$entry" ]] || return 1
        metadata=$("$STAT_BSD" -f '%l:%m' "$entry" 2> /dev/null) || return 1
        [[ "$metadata" =~ ^1:[1-9][0-9]*$ && ${metadata#*:} -lt $((now - 30 * 86400)) ]] || return 1
    done
}

_gradle_build_cache_state() {
    local item="${_MOLE_DEV_GUARDED_PATH:-}" state=0
    gradle_daemon_running || state=$?
    [[ $state -eq 1 ]] || return "$state"
    if [[ "$item" == "$HOME/.gradle/caches/"[0-9]* ]]; then
        _gradle_api_jar_is_stale "$item" || return 2
    fi
    return 1
}

# JVM ecosystem caches.
# Gradle: Respects whitelist, cleaned when not protected via: mo clean --whitelist
clean_dev_jvm() {
    # Excluded on purpose, all for the same reason: ~/.m2/repository and
    # ~/.ivy2/cache are the stores Maven, sbt and Ivy resolve dependencies
    # from, and ~/.sbt/boot with ~/.sbt/launchers hold the Scala compiler and
    # sbt launcher jars themselves. check_large_file_candidates in
    # lib/clean/user.sh reports the Maven and Ivy stores for review; the sbt
    # payloads are simply left alone.
    # Maven used to be cleaned here and relied on DEFAULT_WHITELIST_PATTERNS to
    # stay safe, which stops applying as soon as a user saves any whitelist
    # entry of their own, so the delete path is gone rather than guarded.
    local gradle_root="$HOME/.gradle"
    [[ -d "$gradle_root" && ! -L "$gradle_root" ]] || return 0
    local scan_dir scan_rc=0 scan_start
    scan_dir=$(create_temp_dir) || return 0
    local scan_deadline=$((SECONDS + MOLE_TIMEOUT_HINT_SCAN_SEC))
    debug_log "Starting Gradle candidate listing"
    debug_timer_start scan_start
    start_section_spinner "Scanning Gradle caches..."
    # Shell globs expand before a function can show progress or enforce a
    # deadline. Materialize this narrow listing in one bounded worker instead;
    # a partial result never reaches a guard, preview, or deletion boundary.
    # The build cache lists last: it can hold thousands of entries, so it is the
    # only group that may spend the filtering budget below.
    # shellcheck disable=SC2016 # Positional arguments expand inside the worker.
    run_with_timeout "$MOLE_TIMEOUT_HINT_SCAN_SEC" /bin/bash --noprofile --norc -c '
        set -euo pipefail
        root="$1"; scratch="$2"
        for name in notifications daemon workers; do
            if [[ -d "$root/$name" && ! -L "$root/$name" ]]; then
                find "$root/$name" -mindepth 1 -maxdepth 1 ! -name ".*" -print0
            fi
        done
        if [[ -d "$root/caches" && ! -L "$root/caches" ]]; then
            find "$root/caches" -mindepth 1 -maxdepth 1 -type d \( -name "build-cache-*" -o -name "[0-9]*" \) -print0 > "$scratch/roots"
            while IFS= read -r -d "" cache; do
                version=${cache##*/}
                if [[ "$version" == [0-9]* ]]; then
                    printf "%s\0" "$cache/generated-gradle-jars/gradle-api-$version.jar"
                    continue
                fi
                find "$cache" -mindepth 1 -maxdepth 1 ! -name ".*" -print0
            done < "$scratch/roots"
        fi
    ' _ "$gradle_root" "$scan_dir" > "$scan_dir/targets" 2> /dev/null < /dev/null || scan_rc=$?
    debug_timer_end "Gradle candidate listing" scan_start
    if [[ $scan_rc -ne 0 ]]; then
        stop_section_spinner
        rm -rf "$scan_dir" # SAFE: exact mktemp-created Gradle scan scratch directory
        debug_log "Gradle candidate listing incomplete (status $scan_rc); targets kept"
        [[ $scan_rc -lt 128 ]] || return "$scan_rc"
        return 0
    fi

    local -a build_targets=() notification_targets=() daemon_targets=()
    local target
    while IFS= read -r -d '' target; do
        if [[ $SECONDS -ge $scan_deadline ]]; then
            if [[ "$target" == "$gradle_root/caches/"* ]]; then
                # Only build cache entries remain. An unfinished group is kept
                # whole; the other groups were filtered on their own evidence.
                build_targets=()
                debug_log "Gradle build cache filtering exceeded its budget; build cache targets kept"
                break
            fi
            stop_section_spinner
            rm -rf "$scan_dir" # SAFE: exact mktemp-created Gradle scan scratch directory
            debug_log "Gradle candidate filtering exceeded its budget; targets kept"
            return 0
        fi
        # should_protect_path costs about 10 ms per path while the whitelist is
        # a pattern match, and the default whitelist covers the whole build
        # cache. Settle whitelisted entries first; the eligible set is unchanged.
        if declare -f is_path_whitelisted > /dev/null 2>&1 && is_path_whitelisted "$target" 2> /dev/null; then
            continue
        fi
        if [[ "$target" == "$gradle_root/caches/"[0-9]* ]]; then
            _gradle_api_jar_is_stale "$target" || continue
        fi
        mole_cleanup_targets_exist "$target" || continue
        case "$target" in
            "$gradle_root/caches/"*) build_targets+=("$target") ;;
            "$gradle_root/notifications/"*) notification_targets+=("$target") ;;
            *) daemon_targets+=("$target") ;;
        esac
    done < "$scan_dir/targets"
    # The scan spinner ends with the scan, before any deferral, warning row,
    # or cleanup output.
    stop_section_spinner
    rm -rf "$scan_dir" # SAFE: exact mktemp-created Gradle scan scratch directory
    debug_log "Gradle eligible targets: build=${#build_targets[@]}, notifications=${#notification_targets[@]}, daemon/workers=${#daemon_targets[@]}"
    if [[ $((${#build_targets[@]} + ${#notification_targets[@]} + ${#daemon_targets[@]})) -gt 0 ]]; then
        local gradle_state=0
        debug_log "Checking Gradle daemon state"
        gradle_daemon_running || gradle_state=$?
        if [[ $gradle_state -eq 0 ]]; then
            mole_defer_cleanup_family "Gradle"
        elif [[ $gradle_state -eq 1 ]]; then
            # Each group rechecks the probe at its deletion boundary; any
            # refusal stops the remaining Gradle cleanup.
            if [[ ${#build_targets[@]} -gt 0 ]]; then
                debug_log "Starting Gradle build cache cleanup"
                _dev_safe_clean_process_guarded \
                    _gradle_build_cache_state \
                    "Gradle" \
                    "Gradle build cache" \
                    "${build_targets[@]}" \
                    "Gradle build cache" || return 0
            fi
            if [[ ${#notification_targets[@]} -gt 0 ]]; then
                debug_log "Starting Gradle notifications cleanup"
                _dev_safe_clean_process_guarded \
                    gradle_daemon_running \
                    "Gradle" \
                    "Gradle notifications cache" \
                    "${notification_targets[@]}" \
                    "Gradle notifications cache" || return 0
            fi
            if [[ ${#daemon_targets[@]} -gt 0 ]]; then
                debug_log "Starting Gradle daemon/workers cleanup"
                _dev_safe_clean_process_guarded \
                    gradle_daemon_running \
                    "Gradle" \
                    "Gradle daemon/workers" \
                    "${daemon_targets[@]}" \
                    "Gradle daemon/workers" || return 0
            fi
        else
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Gradle targets · skipped (process state unknown)"
            note_activity
        fi
    fi
}
# JetBrains Toolbox old IDE versions (keep current + recent backup).
clean_dev_jetbrains_toolbox() {
    local toolbox_root="$HOME/Library/Application Support/JetBrains/Toolbox/apps"
    [[ -d "$toolbox_root" ]] || return 0

    local keep_previous="${MOLE_JETBRAINS_TOOLBOX_KEEP:-1}"
    [[ "$keep_previous" =~ ^[0-9]+$ ]] || keep_previous=1

    # Save and filter whitelist patterns for toolbox path
    local whitelist_overridden="false"
    local -a original_whitelist=()
    if [[ ${#WHITELIST_PATTERNS[@]} -gt 0 ]]; then
        original_whitelist=("${WHITELIST_PATTERNS[@]}")
        local -a filtered_whitelist=()
        local pattern
        for pattern in "${WHITELIST_PATTERNS[@]}"; do
            [[ "$toolbox_root" == "$pattern" || "$pattern" == "$toolbox_root"* ]] && continue
            filtered_whitelist+=("$pattern")
        done
        WHITELIST_PATTERNS=("${filtered_whitelist[@]+${filtered_whitelist[@]}}")
        whitelist_overridden="true"
    fi

    # Helper to restore whitelist on exit
    _restore_whitelist() {
        [[ "$whitelist_overridden" == "true" ]] && WHITELIST_PATTERNS=("${original_whitelist[@]}")
        return 0
    }

    local -a product_dirs=()
    while IFS= read -r -d '' product_dir; do
        product_dirs+=("$product_dir")
    done < <(command find "$toolbox_root" -mindepth 1 -maxdepth 1 -type d -print0 2> /dev/null)

    if [[ ${#product_dirs[@]} -eq 0 ]]; then
        _restore_whitelist
        return 0
    fi

    local product_dir
    for product_dir in "${product_dirs[@]}"; do
        while IFS= read -r -d '' channel_dir; do
            local current_link=""
            local current_real=""
            if [[ -L "$channel_dir/current" ]]; then
                current_link=$(readlink "$channel_dir/current" 2> /dev/null || true)
                if [[ -n "$current_link" ]]; then
                    if [[ "$current_link" == /* ]]; then
                        current_real="$current_link"
                    else
                        current_real="$channel_dir/$current_link"
                    fi
                fi
            elif [[ -d "$channel_dir/current" ]]; then
                current_real="$channel_dir/current"
            fi

            local -a version_dirs=()
            while IFS= read -r -d '' version_dir; do
                local name
                name=$(basename "$version_dir")

                [[ "$name" == "current" ]] && continue
                [[ "$name" == .* ]] && continue
                [[ "$name" == "plugins" || "$name" == "plugins-lib" || "$name" == "plugins-libs" ]] && continue
                [[ -n "$current_real" && "$version_dir" == "$current_real" ]] && continue
                [[ ! "$name" =~ ^[0-9] ]] && continue

                version_dirs+=("$version_dir")
            done < <(command find "$channel_dir" -mindepth 1 -maxdepth 1 -type d -print0 2> /dev/null)

            [[ ${#version_dirs[@]} -eq 0 ]] && continue

            local -a sorted_dirs=()
            while IFS= read -r line; do
                local dir_path="${line#* }"
                sorted_dirs+=("$dir_path")
            done < <(
                for version_dir in "${version_dirs[@]}"; do
                    local mtime
                    mtime=$("$STAT_BSD" -f%m "$version_dir" 2> /dev/null || echo "0")
                    printf '%s %s\n' "$mtime" "$version_dir"
                done | sort -rn
            )

            if [[ ${#sorted_dirs[@]} -le "$keep_previous" ]]; then
                continue
            fi

            local idx=0
            local dir_path
            for dir_path in "${sorted_dirs[@]}"; do
                if [[ $idx -lt $keep_previous ]]; then
                    idx=$((idx + 1))
                    continue
                fi
                safe_clean "$dir_path" "JetBrains Toolbox old IDE version"
                note_activity
                idx=$((idx + 1))
            done
        done < <(command find "$product_dir" -mindepth 1 -maxdepth 1 -type d -name "ch-*" -print0 2> /dev/null)
    done

    _restore_whitelist
}

# JetBrains IDE logs are safe to rebuild, unlike some cache subtrees that can
# invalidate IDE indexes and trigger expensive reindexing.
clean_dev_jetbrains_logs() {
    safe_clean ~/Library/Logs/JetBrains/* "JetBrains IDE logs"
}

# AI coding agents (Claude Code, Cursor Agent, etc.) auto-update but never
# remove previous versions, so ~/.local/share/<agent>/versions accumulates
# hundreds of MB per release. Keep the most recently modified N entries
# plus the version pointed at by the active CLI symlink (mtime alone is
# unreliable: Claude Code pre-downloads the next version before flipping
# the symlink, so newest mtime is not always the active version).
_MOLE_VERSIONED_AGENT_CLEANUP_TARGETS=()
_MOLE_VERSIONED_AGENT_RETENTION_TARGETS=()
_MOLE_VERSIONED_AGENT_ACTIVE_PATH=""

_versioned_agent_scan_deadline() {
    local timeout_seconds="${1:-$MOLE_TIMEOUT_DISK_VERIFY_SEC}"
    [[ "$timeout_seconds" =~ ^[0-9]+(\.[0-9]+)?$ ]] || timeout_seconds="$MOLE_TIMEOUT_DISK_VERIFY_SEC"
    local timeout_whole="${timeout_seconds%%.*}"
    local timeout_budget=$((10#$timeout_whole))
    if [[ "$timeout_seconds" == *.* && "${timeout_seconds#*.}" =~ [1-9] ]]; then
        timeout_budget=$((timeout_budget + 1))
    fi
    [[ $timeout_budget -gt 0 ]] || timeout_budget=1
    printf '%s\n' "$((SECONDS + timeout_budget))"
}

_materialize_versioned_agent_entries() {
    local versions_root="$1"
    local output_file="$2"
    local timeout_seconds="${3:-$MOLE_TIMEOUT_DISK_VERIFY_SEC}"
    : > "$output_file" || return 1

    local scan_rc=0
    run_with_timeout "$timeout_seconds" find "$versions_root" -mindepth 1 -maxdepth 1 \
        \( -type f -o -type d \) -print0 \
        < /dev/null > "$output_file" 2> /dev/null || scan_rc=$?
    if [[ $scan_rc -ne 0 ]]; then
        : > "$output_file" || true
        return "$scan_rc"
    fi
    return 0
}

_versioned_agent_entry_mtime() {
    local entry="$1"
    local timeout_seconds="$2"
    run_with_timeout "$timeout_seconds" "$STAT_BSD" \
        -f%m "$entry" < /dev/null 2> /dev/null
}

_plan_versioned_agent_cleanup_targets() {
    local versions_root="$1"
    local keep_previous="$2"
    local active_path="${3:-}"

    _MOLE_VERSIONED_AGENT_CLEANUP_TARGETS=()
    _MOLE_VERSIONED_AGENT_RETENTION_TARGETS=()

    [[ -d "$versions_root" ]] || return 0

    local -a entries=()
    local -a entry_mtimes=()
    local scan_deadline=""
    scan_deadline=$(_versioned_agent_scan_deadline)
    local scan_timeout=""
    local deadline_rc=0
    scan_timeout=$(_mole_timeout_with_deadline \
        "$MOLE_TIMEOUT_DISK_VERIFY_SEC" "$scan_deadline") || deadline_rc=$?
    [[ $deadline_rc -eq 0 ]] || return "$deadline_rc"
    local scan_file=""
    scan_file=$(create_temp_file) || return 1
    local scan_rc=0
    _materialize_versioned_agent_entries \
        "$versions_root" "$scan_file" "$scan_timeout" || scan_rc=$?
    if [[ $scan_rc -ne 0 ]]; then
        rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return "$scan_rc"
    fi

    local entry
    local inventory_rc=0
    while IFS= read -r -d '' entry; do
        local name
        name=$(basename "$entry")
        [[ "$name" == .* ]] && continue
        [[ ! "$name" =~ ^[0-9] ]] && continue
        entries+=("$entry")
        local mtime=""
        local stat_rc=0
        local stat_timeout=""
        stat_timeout=$(_mole_timeout_with_deadline \
            "$MOLE_TIMEOUT_DISK_VERIFY_SEC" "$scan_deadline") || stat_rc=$?
        if [[ $stat_rc -eq 0 ]]; then
            mtime=$(_versioned_agent_entry_mtime \
                "$entry" "$stat_timeout") || stat_rc=$?
        fi
        if [[ $stat_rc -ne 0 || ! "$mtime" =~ ^[0-9]+$ ]]; then
            inventory_rc=$stat_rc
            [[ $inventory_rc -ne 0 ]] || inventory_rc=1
            break
        fi
        entry_mtimes+=("$mtime")
    done < "$scan_file"
    rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    if [[ $inventory_rc -ne 0 ]]; then
        _MOLE_VERSIONED_AGENT_CLEANUP_TARGETS=()
        _MOLE_VERSIONED_AGENT_RETENTION_TARGETS=()
        return "$inventory_rc"
    fi

    [[ ${#entries[@]} -le "$keep_previous" ]] && return 0

    # Sort the parallel arrays by mtime without serializing pathnames through
    # newline-delimited text. Version directories can legally contain newlines.
    local i j key_mtime key_path
    for ((i = 1; i < ${#entries[@]}; i++)); do
        key_path="${entries[$i]}"
        key_mtime="${entry_mtimes[$i]}"
        j=$((i - 1))
        while [[ $j -ge 0 && ${entry_mtimes[$j]} -lt $key_mtime ]]; do
            entries[j + 1]="${entries[$j]}"
            entry_mtimes[j + 1]="${entry_mtimes[$j]}"
            j=$((j - 1))
        done
        entries[j + 1]="$key_path"
        entry_mtimes[j + 1]="$key_mtime"
    done

    local idx=0
    local target
    for target in "${entries[@]}"; do
        if [[ -n "$active_path" && "$target" == "$active_path" ]]; then
            continue
        fi
        if [[ $idx -lt $keep_previous ]]; then
            idx=$((idx + 1))
            continue
        fi
        _MOLE_VERSIONED_AGENT_RETENTION_TARGETS+=("$target")
        if mole_cleanup_targets_exist "$target"; then
            _MOLE_VERSIONED_AGENT_CLEANUP_TARGETS+=("$target")
        fi
        idx=$((idx + 1))
    done
}

_resolve_versioned_agent_active_path() {
    local versions_root="$1"
    local active_symlink="$2"
    _MOLE_VERSIONED_AGENT_ACTIVE_PATH=""

    [[ -L "$active_symlink" ]] || return 1
    [[ -e "$active_symlink" ]] || return 2

    local target
    # Command substitution strips trailing newlines. Keep a sentinel until
    # after capture so a sibling with a shorter name cannot take the pin.
    target=$(/usr/bin/readlink -n -- "$active_symlink" 2> /dev/null && printf x) || return 2
    target="${target%x}"
    [[ -n "$target" ]] || return 2
    case "$target" in
        /*) ;;
        *)
            local launcher_dir="${active_symlink%/*}"
            [[ "$launcher_dir" != "$active_symlink" ]] || launcher_dir=.
            target="$launcher_dir/$target"
            ;;
    esac

    # Resolve dot segments and symlinked parent directories before comparing.
    # Launchers commonly use ../../relative targets, and a lexical comparison
    # would fail to pin the active version.
    local target_parent target_name
    target_parent="${target%/*}"
    target_name="${target##*/}"
    target_parent=$(CDPATH='' cd -P -- "${target_parent:-/}" 2> /dev/null && printf '%sx' "$PWD") || return 2
    target_parent="${target_parent%x}"
    target="$target_parent/$target_name"

    local scan_deadline=""
    scan_deadline=$(_versioned_agent_scan_deadline)
    local scan_timeout=""
    local deadline_rc=0
    scan_timeout=$(_mole_timeout_with_deadline \
        "$MOLE_TIMEOUT_DISK_VERIFY_SEC" "$scan_deadline") || deadline_rc=$?
    [[ $deadline_rc -eq 0 ]] || return "$deadline_rc"
    local scan_file=""
    scan_file=$(create_temp_file) || return 2
    local scan_rc=0
    _materialize_versioned_agent_entries \
        "$versions_root" "$scan_file" "$scan_timeout" || scan_rc=$?
    if [[ $scan_rc -ne 0 ]]; then
        rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return "$scan_rc"
    fi

    local entry entry_resolved entry_parent entry_name
    local found_active=false
    while IFS= read -r -d '' entry; do
        if [[ -d "$entry" ]]; then
            entry_resolved=$(CDPATH='' cd -P -- "$entry" 2> /dev/null && printf '%sx' "$PWD") || continue
            entry_resolved="${entry_resolved%x}"
        else
            entry_parent="${entry%/*}"
            entry_name="${entry##*/}"
            entry_parent=$(CDPATH='' cd -P -- "$entry_parent" 2> /dev/null && printf '%sx' "$PWD") || continue
            entry_parent="${entry_parent%x}"
            entry_resolved="$entry_parent/$entry_name"
        fi
        case "$target/" in
            "$entry_resolved"/*)
                _MOLE_VERSIONED_AGENT_ACTIVE_PATH="$entry"
                found_active=true
                break
                ;;
        esac
    done < "$scan_file"
    rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above

    [[ "$found_active" == "true" ]] && return 0
    return 2
}

_MOLE_VERSIONED_AGENT_GUARD_ROOT=""
_MOLE_VERSIONED_AGENT_GUARD_ACTIVE_SYMLINK=""
_MOLE_VERSIONED_AGENT_GUARD_ACTIVE_REQUIRED=false
_MOLE_VERSIONED_AGENT_GUARD_KEEP=1
_MOLE_CLEAN_GUARD_REASON=""

_versioned_agent_delete_guard_allows() {
    local target="${1:-}"
    local active_path=""
    local active_status=0

    if [[ -n "$_MOLE_VERSIONED_AGENT_GUARD_ACTIVE_SYMLINK" ]]; then
        _resolve_versioned_agent_active_path \
            "$_MOLE_VERSIONED_AGENT_GUARD_ROOT" \
            "$_MOLE_VERSIONED_AGENT_GUARD_ACTIVE_SYMLINK" || active_status=$?
        if mole_rc_timeout_or_signal "$active_status"; then
            _MOLE_CLEAN_GUARD_REASON="inventory interrupted"
            return "$active_status"
        fi
        if [[ $active_status -eq 0 ]]; then
            active_path="$_MOLE_VERSIONED_AGENT_ACTIVE_PATH"
        elif [[ $active_status -eq 1 && "$_MOLE_VERSIONED_AGENT_GUARD_ACTIVE_REQUIRED" != "true" ]]; then
            : # This agent currently has no active launcher symlink to preserve.
        elif [[ $active_status -eq 1 ]]; then
            _MOLE_CLEAN_GUARD_REASON="active version changed"
            return 1
        else
            _MOLE_CLEAN_GUARD_REASON="active version unknown"
            return "$active_status"
        fi
    fi

    # An updater can switch the launcher or install a newer version while size
    # is being measured. Re-plan and authorize this exact target at the delete
    # boundary so neither the active version nor the new retention set is lost.
    local plan_rc=0
    _plan_versioned_agent_cleanup_targets \
        "$_MOLE_VERSIONED_AGENT_GUARD_ROOT" \
        "$_MOLE_VERSIONED_AGENT_GUARD_KEEP" \
        "$active_path" || plan_rc=$?
    if [[ $plan_rc -ne 0 ]]; then
        _MOLE_CLEAN_GUARD_REASON="inventory unknown"
        mole_rc_timeout_or_signal "$plan_rc" && return "$plan_rc"
        return 1
    fi

    if [[ -n "$_MOLE_VERSIONED_AGENT_GUARD_ACTIVE_SYMLINK" ]]; then
        local verified_active_path=""
        local verified_active_status=0
        _resolve_versioned_agent_active_path \
            "$_MOLE_VERSIONED_AGENT_GUARD_ROOT" \
            "$_MOLE_VERSIONED_AGENT_GUARD_ACTIVE_SYMLINK" || verified_active_status=$?
        if mole_rc_timeout_or_signal "$verified_active_status"; then
            _MOLE_CLEAN_GUARD_REASON="inventory interrupted"
            return "$verified_active_status"
        fi
        [[ $verified_active_status -ne 0 ]] || verified_active_path="$_MOLE_VERSIONED_AGENT_ACTIVE_PATH"
        if [[ $verified_active_status -ne 0 && $verified_active_status -ne 1 ]]; then
            _MOLE_CLEAN_GUARD_REASON="active version unknown"
            return "$verified_active_status"
        fi
        if [[ $verified_active_status -eq 1 && "$_MOLE_VERSIONED_AGENT_GUARD_ACTIVE_REQUIRED" == "true" ]]; then
            _MOLE_CLEAN_GUARD_REASON="active version changed"
            return 1
        fi
        if [[ $verified_active_status -ne $active_status || "$verified_active_path" != "$active_path" ]]; then
            _MOLE_CLEAN_GUARD_REASON="active version changed"
            return 1
        fi
    fi

    local planned_target planned=false
    if [[ ${#_MOLE_VERSIONED_AGENT_CLEANUP_TARGETS[@]} -gt 0 ]]; then
        for planned_target in "${_MOLE_VERSIONED_AGENT_CLEANUP_TARGETS[@]}"; do
            [[ "$planned_target" == "$target" ]] && planned=true && break
        done
    fi
    if [[ "$planned" != "true" ]]; then
        _MOLE_CLEAN_GUARD_REASON="retention changed"
        return 1
    fi

    # A Claude Code session keeps running the version it started from, so a
    # release older than the kept ones can still be executing: on 2026-10-31
    # a session was found running 2.1.311 from the Trash. Keep a version any
    # process has open, and keep it when lsof cannot tell; either concerns
    # this version alone, so the rest of the family still goes. Mole Mac holds
    # the same releases (embeddedAgentReleases).
    local open_rc=0
    _mole_container_cache_has_open_handle "$target" || open_rc=$?
    [[ $open_rc -eq 1 ]] && return 0
    if [[ $open_rc -gt 2 ]] && mole_rc_timeout_or_signal "$open_rc"; then
        return "$open_rc"
    fi
    if [[ $open_rc -eq 0 ]]; then
        debug_log "Versioned agent release kept, a process has it open: $target"
    else
        debug_log "Versioned agent release kept, open-file state unknown: $target"
    fi
    _MOLE_SAFE_CLEAN_SKIP_PATH="$target"
    return 1
}

_report_versioned_agent_guard_stop() {
    local label="$1"
    echo -e "  ${GRAY}${ICON_WARNING}${NC} ${label} · stopped (${_MOLE_CLEAN_GUARD_REASON})"
    note_activity
}

clean_versioned_agent_root() {
    local versions_root="$1"
    local label="$2"
    local keep_previous="$3"
    local active_path="${4:-}"
    local active_symlink="${5:-}"

    local plan_rc=0
    _plan_versioned_agent_cleanup_targets \
        "$versions_root" "$keep_previous" "$active_path" || plan_rc=$?
    if [[ $plan_rc -ne 0 ]]; then
        _MOLE_CLEAN_GUARD_REASON="inventory unknown"
        mole_rc_timeout_or_signal "$plan_rc" && return "$plan_rc"
        # An unknown inventory keeps this family, like a guard stop below; its
        # status must not reach the strict developer step and cancel every
        # later developer cleanup.
        _report_versioned_agent_guard_stop "$label"
        return 0
    fi
    [[ ${#_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]} -gt 0 ]] || return 0

    _MOLE_VERSIONED_AGENT_GUARD_ROOT="$versions_root"
    _MOLE_VERSIONED_AGENT_GUARD_ACTIVE_SYMLINK="$active_symlink"
    _MOLE_VERSIONED_AGENT_GUARD_ACTIVE_REQUIRED=false
    [[ -n "$active_path" ]] && _MOLE_VERSIONED_AGENT_GUARD_ACTIVE_REQUIRED=true
    _MOLE_VERSIONED_AGENT_GUARD_KEEP="$keep_previous"
    _MOLE_CLEAN_GUARD_REASON="retention changed"

    if declare -f safe_clean_guarded > /dev/null 2>&1; then
        local guarded_rc=0
        safe_clean_guarded \
            _versioned_agent_delete_guard_allows \
            "${_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]}" \
            "$label" || guarded_rc=$?
        if [[ $guarded_rc -eq 75 ]]; then
            _report_versioned_agent_guard_stop "$label"
            return 0
        fi
        return "$guarded_rc"
    fi

    local target
    for target in "${_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]}"; do
        local guard_rc=0
        _MOLE_SAFE_CLEAN_SKIP_PATH=""
        _versioned_agent_delete_guard_allows "$target" || guard_rc=$?
        if [[ $guard_rc -ne 0 ]]; then
            mole_rc_timeout_or_signal "$guard_rc" && return "$guard_rc"
            # The same contract as safe_clean_guarded: a refusal that names
            # this target keeps it alone.
            [[ "$_MOLE_SAFE_CLEAN_SKIP_PATH" == "$target" ]] && continue
            _report_versioned_agent_guard_stop "$label"
            return 0
        fi
        safe_clean "$target" "$label"
        note_activity
    done
}

count_versioned_agent_entries() {
    local versions_root="$1"
    local count=0
    local entry

    [[ -d "$versions_root" ]] || {
        echo 0
        return 0
    }

    local scan_timeout="$MOLE_TIMEOUT_DISK_VERIFY_SEC"
    local scan_file=""
    scan_file=$(create_temp_file) || return 1
    local scan_rc=0
    _materialize_versioned_agent_entries \
        "$versions_root" "$scan_file" "$scan_timeout" || scan_rc=$?
    if [[ $scan_rc -ne 0 ]]; then
        rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return "$scan_rc"
    fi

    while IFS= read -r -d '' entry; do
        local name
        name=$(basename "$entry")
        [[ "$name" == .* ]] && continue
        [[ ! "$name" =~ ^[0-9] ]] && continue
        count=$((count + 1))
    done < "$scan_file"
    rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above

    echo "$count"
}

claude_desktop_sdk_version_is_safe() {
    local sdk_version="${1:-}"

    [[ -n "$sdk_version" ]] || return 1
    [[ "$sdk_version" == .* ]] && return 1
    [[ "$sdk_version" == *"/"* ]] && return 1
    [[ "$sdk_version" == *".."* ]] && return 1
    [[ "$sdk_version" =~ ^[0-9] ]] || return 1
    return 0
}

claude_desktop_running() {
    mole_pgrep_any \
        -x "Claude" \
        -f "/Claude.app/"
}

# Preserve the named Electron process check, then recheck the installation
# in both halves of the existing guarded developer-cache cleanup.
_claude_electron_cache_running() {
    local rc=0
    _mole_named_app_cache_running || rc=$?
    [[ $rc -eq 1 ]] || return "$rc"
    _mole_claude_desktop_can_clean || return 2
    return 1
}

claude_desktop_sdk_version() {
    local claude_support="$1"
    local sdk_file="$claude_support/claude-code-vm/.sdk-version"
    [[ -f "$sdk_file" ]] || return 1

    local sdk_version
    sdk_version=$(head -n 1 "$sdk_file" 2> /dev/null | LC_ALL=C tr -d '[:space:]' || true)
    claude_desktop_sdk_version_is_safe "$sdk_version" || return 1

    printf '%s\n' "$sdk_version"
}

_MOLE_CLAUDE_DESKTOP_GUARD_SUPPORT=""
_MOLE_CLAUDE_DESKTOP_GUARD_SDK_VERSION=""
_MOLE_CLAUDE_DESKTOP_GUARD_VERSIONS_ROOT=""
_MOLE_CLAUDE_DESKTOP_GUARD_CLI_ROOT=""
_MOLE_CLAUDE_DESKTOP_GUARD_VM_ROOT=""
_MOLE_CLAUDE_DESKTOP_GUARD_KEEP=1
_MOLE_CLEAN_GUARD_REASON=""

_claude_desktop_delete_guard_allows() {
    local target="${1:-}"
    mole_clean_process_guard claude_desktop_running "Claude Desktop started" || return 1

    local current_sdk=""
    current_sdk=$(claude_desktop_sdk_version "$_MOLE_CLAUDE_DESKTOP_GUARD_SUPPORT" || true)
    if [[ -z "$current_sdk" || "$current_sdk" != "$_MOLE_CLAUDE_DESKTOP_GUARD_SDK_VERSION" ]]; then
        _MOLE_CLEAN_GUARD_REASON="active version changed"
        return 1
    fi

    local active_root active_entry
    for active_root in \
        "$_MOLE_CLAUDE_DESKTOP_GUARD_CLI_ROOT" \
        "$_MOLE_CLAUDE_DESKTOP_GUARD_VM_ROOT"; do
        [[ -n "$active_root" ]] || continue
        active_entry="$active_root/$current_sdk"
        if [[ -L "$active_entry" || (! -f "$active_entry" && ! -d "$active_entry") ]]; then
            _MOLE_CLEAN_GUARD_REASON="active version changed"
            return 1
        fi
    done

    # A staged update can change which previous version retention should keep
    # while size is being measured. Re-plan and authorize this exact target.
    local plan_rc=0
    _plan_versioned_agent_cleanup_targets \
        "$_MOLE_CLAUDE_DESKTOP_GUARD_VERSIONS_ROOT" \
        "$_MOLE_CLAUDE_DESKTOP_GUARD_KEEP" \
        "$_MOLE_CLAUDE_DESKTOP_GUARD_VERSIONS_ROOT/$current_sdk" || plan_rc=$?
    if [[ $plan_rc -ne 0 ]]; then
        _MOLE_CLEAN_GUARD_REASON="inventory unknown"
        mole_rc_timeout_or_signal "$plan_rc" && return "$plan_rc"
        return 1
    fi

    # Re-read the SDK marker and active entries after retention planning. The
    # planner walks and stats every version, which gives an updater time to
    # switch the active SDK after the first evidence check.
    local verified_sdk=""
    verified_sdk=$(claude_desktop_sdk_version "$_MOLE_CLAUDE_DESKTOP_GUARD_SUPPORT" || true)
    if [[ -z "$verified_sdk" || "$verified_sdk" != "$current_sdk" ]]; then
        _MOLE_CLEAN_GUARD_REASON="active version changed"
        return 1
    fi
    for active_root in \
        "$_MOLE_CLAUDE_DESKTOP_GUARD_CLI_ROOT" \
        "$_MOLE_CLAUDE_DESKTOP_GUARD_VM_ROOT"; do
        [[ -n "$active_root" ]] || continue
        active_entry="$active_root/$verified_sdk"
        if [[ -L "$active_entry" || (! -f "$active_entry" && ! -d "$active_entry") ]]; then
            _MOLE_CLEAN_GUARD_REASON="active version changed"
            return 1
        fi
    done

    local planned_target
    if [[ ${#_MOLE_VERSIONED_AGENT_CLEANUP_TARGETS[@]} -gt 0 ]]; then
        for planned_target in "${_MOLE_VERSIONED_AGENT_CLEANUP_TARGETS[@]}"; do
            if [[ "$planned_target" == "$target" ]]; then
                if [[ -z "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]] || _mole_claude_desktop_can_clean; then
                    return 0
                fi
                _MOLE_CLEAN_GUARD_REASON="installation changed"
                return 1
            fi
        done
    fi

    _MOLE_CLEAN_GUARD_REASON="retention changed"
    return 1
}

_claude_desktop_safe_clean_guarded() {
    local display_name="$1"
    shift
    _MOLE_CLEAN_GUARD_REASON="process state changed"

    if ! declare -f safe_clean_guarded > /dev/null 2>&1; then
        local -a cleanup_args=("$@")
        local cleanup_arg_count=${#cleanup_args[@]}
        [[ $cleanup_arg_count -gt 1 ]] || return 0
        local description="${cleanup_args[$((cleanup_arg_count - 1))]}"
        local index target
        for ((index = 0; index < cleanup_arg_count - 1; index++)); do
            target="${cleanup_args[$index]}"
            local guard_rc=0
            _claude_desktop_delete_guard_allows "$target" || guard_rc=$?
            if [[ $guard_rc -ne 0 ]]; then
                mole_rc_timeout_or_signal "$guard_rc" && return "$guard_rc"
                if [[ "$_MOLE_CLEAN_GUARD_REASON" == "Claude Desktop started" ]]; then
                    mole_defer_cleanup_family "Claude Desktop"
                else
                    echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (${_MOLE_CLEAN_GUARD_REASON})"
                    note_activity
                fi
                return 1
            fi
            safe_clean "$target" "$description" || return $?
        done
        return 0
    fi

    if [[ -n "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]]; then
        local _MOLE_CLAUDE_PREVIOUS_FINAL_GUARD="${_MOLE_SAFE_REMOVE_FINAL_GUARD:-}"
        local _MOLE_SAFE_REMOVE_FINAL_GUARD=_mole_claude_desktop_final_guard
    fi
    local guarded_rc=0
    safe_clean_guarded _claude_desktop_delete_guard_allows "$@" || guarded_rc=$?
    if [[ $guarded_rc -eq 75 ]]; then
        if [[ "$_MOLE_CLEAN_GUARD_REASON" == "Claude Desktop started" ]]; then
            mole_defer_cleanup_family "Claude Desktop"
        else
            echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · stopped (${_MOLE_CLEAN_GUARD_REASON})"
            note_activity
        fi
        return 1
    fi
    return "$guarded_rc"
}

_deny_versioned_agent_delete() {
    return 1
}

clean_claude_desktop_bundled_versions() {
    local keep_previous="$1"
    local claude_support="$HOME/Library/Application Support/Claude"
    [[ -d "$claude_support" ]] || return 0
    if [[ -n "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]]; then
        _mole_claude_desktop_can_clean || return 0
    fi
    _MOLE_CLAUDE_DESKTOP_GUARD_CLI_ROOT=""
    _MOLE_CLAUDE_DESKTOP_GUARD_VM_ROOT=""

    local -a desktop_specs=(
        "$claude_support/claude-code|Claude Desktop bundled Claude Code old version"
        "$claude_support/claude-code-vm|Claude Desktop bundled Claude Code VM old version"
    )

    local has_multiple_versions=false
    local spec
    for spec in "${desktop_specs[@]}"; do
        local versions_root="${spec%%|*}"
        [[ -d "$versions_root" ]] || continue

        local version_count=""
        local count_rc=0
        version_count=$(count_versioned_agent_entries "$versions_root") || count_rc=$?
        [[ $count_rc -eq 0 ]] || return "$count_rc"
        [[ "$version_count" =~ ^[0-9]+$ ]] || return 1
        if [[ "$version_count" -gt 1 ]]; then
            has_multiple_versions=true
            break
        fi
    done

    [[ "$has_multiple_versions" == "true" ]] || return 0

    local sdk_version=""
    sdk_version=$(claude_desktop_sdk_version "$claude_support" || true)
    # Unknown active version keeps every bundled version. That is a routine
    # skip with nothing for the user to do, so it stays out of the summary.
    if [[ -z "$sdk_version" ]]; then
        debug_log "Claude Desktop bundled Claude Code kept: active version unknown"
        return 0
    fi

    for spec in "${desktop_specs[@]}"; do
        local versions_root="${spec%%|*}"
        local label="${spec#*|}"
        [[ -d "$versions_root" ]] || continue

        local active_entry="$versions_root/$sdk_version"
        if [[ -L "$active_entry" || (! -f "$active_entry" && ! -d "$active_entry") ]]; then
            debug_log "$label kept: active version $sdk_version not found in $versions_root"
            return 0
        fi
    done

    [[ -d "$claude_support/claude-code" ]] && _MOLE_CLAUDE_DESKTOP_GUARD_CLI_ROOT="$claude_support/claude-code"
    [[ -d "$claude_support/claude-code-vm" ]] && _MOLE_CLAUDE_DESKTOP_GUARD_VM_ROOT="$claude_support/claude-code-vm"

    # Confirm at least one exact, unprotected stale version exists before the
    # process gate. Multiple directories alone are insufficient when retention
    # keeps them all or policy excludes every old entry.
    local has_cleanup_target=false
    local has_retention_target=false
    for spec in "${desktop_specs[@]}"; do
        local versions_root="${spec%%|*}"
        [[ -d "$versions_root" ]] || continue
        local plan_rc=0
        _plan_versioned_agent_cleanup_targets \
            "$versions_root" "$keep_previous" "$versions_root/$sdk_version" || plan_rc=$?
        [[ $plan_rc -eq 0 ]] || return "$plan_rc"
        if [[ ${#_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]} -gt 0 ]]; then
            has_retention_target=true
        fi
        if [[ ${#_MOLE_VERSIONED_AGENT_CLEANUP_TARGETS[@]} -gt 0 ]]; then
            has_cleanup_target=true
            break
        fi
    done
    [[ "$has_retention_target" == "true" ]] || return 0

    # Preserve safe_clean's skip logging/counters for retention-selected paths
    # even when policy currently excludes every target. The deny guard prevents
    # a policy-changing race from turning this accounting pass into deletion.
    if [[ "$has_cleanup_target" != "true" ]]; then
        for spec in "${desktop_specs[@]}"; do
            local versions_root="${spec%%|*}"
            local label="${spec#*|}"
            [[ -d "$versions_root" ]] || continue
            local plan_rc=0
            _plan_versioned_agent_cleanup_targets \
                "$versions_root" "$keep_previous" "$versions_root/$sdk_version" || plan_rc=$?
            [[ $plan_rc -eq 0 ]] || return "$plan_rc"
            [[ ${#_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]} -gt 0 ]] || continue
            if declare -f safe_clean_guarded > /dev/null 2>&1; then
                safe_clean_guarded \
                    _deny_versioned_agent_delete \
                    "${_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]}" \
                    "$label" > /dev/null || true
            else
                safe_clean "${_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]}" "$label"
            fi
        done
        return 0
    fi

    local process_state=0
    claude_desktop_running || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Claude Desktop bundled Claude Code · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Claude Desktop"
        fi
        return 0
    fi

    for spec in "${desktop_specs[@]}"; do
        local versions_root="${spec%%|*}"
        local label="${spec#*|}"
        [[ -d "$versions_root" ]] || continue

        local version_count=""
        local count_rc=0
        version_count=$(count_versioned_agent_entries "$versions_root") || count_rc=$?
        [[ $count_rc -eq 0 ]] || return "$count_rc"
        [[ "$version_count" =~ ^[0-9]+$ ]] || return 1
        [[ "$version_count" -le 1 ]] && continue

        local plan_rc=0
        _plan_versioned_agent_cleanup_targets \
            "$versions_root" "$keep_previous" "$versions_root/$sdk_version" || plan_rc=$?
        [[ $plan_rc -eq 0 ]] || return "$plan_rc"
        [[ ${#_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]} -gt 0 ]] || continue

        _MOLE_CLAUDE_DESKTOP_GUARD_SUPPORT="$claude_support"
        _MOLE_CLAUDE_DESKTOP_GUARD_SDK_VERSION="$sdk_version"
        _MOLE_CLAUDE_DESKTOP_GUARD_VERSIONS_ROOT="$versions_root"
        _MOLE_CLAUDE_DESKTOP_GUARD_KEEP="$keep_previous"
        local clean_rc=0
        _claude_desktop_safe_clean_guarded \
            "$label" \
            "${_MOLE_VERSIONED_AGENT_RETENTION_TARGETS[@]}" \
            "$label" || clean_rc=$?
        [[ $clean_rc -eq 0 || $clean_rc -eq 1 ]] || return "$clean_rc"
    done
}

# Headless browser trees leaked by dead Playwright/agent automation sessions.
# When an MCP server or agent harness dies without cleanup, its browser
# reparents to launchd (ppid 1) and the Chrome tree keeps running headless,
# holding RSS; the ephemeral temp profiles keep disk.
#
# Only browser processes tied to playwright_chromiumdev_profile-* automation
# profiles are ever touched, never a user's real browser, and the evidence of
# a leak is ppid 1: the node process that launched this browser is gone. That
# is a fact about the session rather than a guess from age, so it protects a
# live automation run of any length (its parent is still alive) while catching
# a leak minutes after it happens. The one-hour floor only keeps the scan away
# from a browser that is mid-handoff between two parents.
#
# The playwright-cli session daemon (cliDaemon.js) is deliberately not a
# target: cli-client spawns it detached and unrefs it, so ppid 1 is its normal
# state for the whole life of an active session, not evidence of a leak.
#
# Chrome helper processes keep the main browser as their parent, so this
# matches roots only and the tree follows them down.
_automation_browser_process_records() {
    local wanted_pid="${1:-}"
    awk -v wanted_pid="$wanted_pid" '
        NF < 9 { next }
        $1 !~ /^[0-9]+$/ { next }
        wanted_pid != "" && $1 != wanted_pid { next }
        $2 != 1 { next }
        # ps prints mm:ss below an hour and hh:mm:ss or dd-hh:mm:ss above it.
        $3 !~ /-/ && $3 !~ /^[0-9]+:[0-9][0-9]:[0-9][0-9]$/ { next }
        {
            command = $9
            for (i = 10; i <= NF; i++) command = command " " $i
        }
        command ~ /(playwright_chromiumdev_profile|puppeteer_dev_chrome_profile|puppeteer_dev_firefox_profile|agent-browser-chrome-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-)/ {
            print $1 "|" $4 " " $5 " " $6 " " $7 " " $8
        }'
}

_automation_browser_process_matches_record() {
    local pid="$1"
    local expected_start="$2"
    [[ "$pid" =~ ^[0-9]+$ && -n "$expected_start" ]] || return 1

    local process_row=""
    local ps_rc=0
    process_row=$(LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        ps -p "$pid" -o pid=,ppid=,etime=,lstart=,command= -ww 2> /dev/null) || ps_rc=$?
    [[ $ps_rc -eq 0 ]] || return "$ps_rc"

    local current_record=""
    current_record=$(printf '%s\n' "$process_row" |
        _automation_browser_process_records "$pid") || return 1
    [[ "$current_record" == "$pid|$expected_start" ]]
}

clean_dev_automation_browsers() {
    local -a leaked_processes=()
    local process_rows=""
    local ps_rc=0
    process_rows=$(LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        ps -Ao pid=,ppid=,etime=,lstart=,command= -ww 2> /dev/null) || ps_rc=$?
    if mole_rc_timeout_or_signal "$ps_rc"; then
        return "$ps_rc"
    elif [[ $ps_rc -eq 0 ]]; then
        local process_record
        while IFS= read -r process_record; do
            [[ -n "$process_record" ]] && leaked_processes+=("$process_record")
        done < <(printf '%s\n' "$process_rows" | _automation_browser_process_records | sort -n)
    fi

    # Ephemeral automation profiles: stale after 2h, and never one that a
    # live process still references. Only a clean "no match" (exit 1) proves
    # that; any other pgrep status is an unknown state and keeps the profile.
    local -a stale_profiles=()
    local tmpdir
    tmpdir=$(getconf DARWIN_USER_TEMP_DIR 2> /dev/null) || tmpdir=""
    if [[ -n "$tmpdir" ]]; then
        local d now age_hours
        now=$(date +%s)
        for d in "$tmpdir"playwright_chromiumdev_profile-* \
            "$tmpdir"puppeteer_dev_chrome_profile-* \
            "$tmpdir"puppeteer_dev_firefox_profile-* \
            "$tmpdir"agent-browser-chrome-????????-????-????-????-????????????; do
            [[ -d "$d" ]] || continue
            age_hours=$(((now - $("$STAT_BSD" -f %m "$d" 2> /dev/null || echo "$now")) / 3600))
            [[ "$age_hours" -ge 2 ]] || continue
            local pgrep_rc=0
            pgrep -qf "$d" 2> /dev/null || pgrep_rc=$?
            [[ $pgrep_rc -eq 1 ]] || continue
            stale_profiles+=("$d")
        done
    fi

    # A test that reaches this step without stubbing it would signal real host
    # processes, so test mode keeps the signal path shut unless the test opts
    # in (its kill is then a recording stub). It still shows the preview row,
    # so a MOLE_TEST_NO_AUTH repro on a real Mac sees what a real run would do.
    local preview_only="$DRY_RUN"
    if [[ ${#leaked_processes[@]} -gt 0 && "$DRY_RUN" != "true" ]] &&
        [[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]] &&
        [[ "${MOLE_TEST_ALLOW_PROCESS_SIGNALS:-0}" != "1" ]]; then
        debug_log "Leaked automation browsers: test mode, ${#leaked_processes[@]} processes left unsignalled"
        preview_only=true
    fi

    if [[ ${#leaked_processes[@]} -gt 0 ]]; then
        if [[ "$preview_only" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Leaked automation browsers · would stop ${#leaked_processes[@]} processes ${YELLOW}dry${NC}"
        else
            local stopped=0
            local -a term_processes=()
            local pid expected_start match_rc
            for process_record in "${leaked_processes[@]}"; do
                pid="${process_record%%|*}"
                expected_start="${process_record#*|}"
                match_rc=0
                _automation_browser_process_matches_record \
                    "$pid" "$expected_start" || match_rc=$?
                if mole_rc_timeout_or_signal "$match_rc"; then
                    return "$match_rc"
                elif [[ $match_rc -ne 0 ]]; then
                    continue
                fi
                if kill -TERM "$pid" 2> /dev/null; then
                    stopped=$((stopped + 1))
                    term_processes+=("$process_record")
                fi
            done
            if [[ ${#term_processes[@]} -gt 0 ]]; then
                sleep 1
                # Escalate only when the same process still owns the PID and
                # still has the orphaned automation-browser evidence.
                for process_record in "${term_processes[@]}"; do
                    pid="${process_record%%|*}"
                    expected_start="${process_record#*|}"
                    match_rc=0
                    _automation_browser_process_matches_record \
                        "$pid" "$expected_start" || match_rc=$?
                    if mole_rc_timeout_or_signal "$match_rc"; then
                        return "$match_rc"
                    elif [[ $match_rc -eq 0 ]]; then
                        kill -9 "$pid" 2> /dev/null || true
                    fi
                done
            fi
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Leaked automation browsers · stopped ${stopped} processes"
        fi
        note_activity
    fi

    if [[ ${#stale_profiles[@]} -gt 0 ]]; then
        safe_clean "${stale_profiles[@]}" "Leaked browser profiles" || return $?
    fi
    return 0
}

# Dev servers and emulators left running after the agent or terminal that
# started them went away.
#
# A candidate needs three facts, never age alone:
#   1. ppid 1 and the current user's uid: the launching shell or agent is gone;
#   2. a known dev-server or emulator command line (the awk table below);
#   3. an abandoned working directory: folder deleted (stat reports ENOENT or
#      ENOTDIR, or a different inode), agent worktree, temp folder, or
#      go-build temp binary.
# Every candidate is one mole_review_row and nothing is signalled, in dry runs
# and real runs alike (maintainer 2026-12-08: mo clean stops no process other
# than leaked automation browsers), so nothing reaches operations.log.
# An unreadable/EPERM path, a stat that times out, and a missing folder under
# /Volumes (an unmounted share answers ENOENT too) are unknown, never deleted.
# A ps or lsof timeout skips the whole report and a stat timeout skips only
# that process, neither cancelling mo clean; a signal still cancels.
# A server run from an ordinary project folder is never reported.
# The one-hour floor keeps the scan off a process mid-handoff between parents.
# adb's fork-server is ppid 1 for its whole normal life, so it is not a target.
#
# stdin: ps -Ao pid=,ppid=,uid=,etime=,rss=,lstart=,command= -ww
# stdout: pid|rss_kb|etime|label|command
_orphan_dev_server_records() {
    local uid="$1"
    awk -v uid="$uid" '
        NF < 11 { next }
        $1 !~ /^[0-9]+$/ || $2 != 1 || $3 != uid { next }
        $4 !~ /-/ && $4 !~ /^[0-9]+:[0-9][0-9]:[0-9][0-9]$/ { next }
        {
            command = $11
            for (i = 12; i <= NF; i++) command = command " " $i
            label = ""
            if (command ~ /\/go-build[0-9]+\/.*\/exe\//) label = "go run"
            else if (command ~ /(^|[ \/])vite(\.js)?( |$)/) label = "vite"
            else if (command ~ /(^|[ \/])next(\.js)? (dev|start)( |$)|next-server/) label = "next"
            else if (command ~ /(^|[ \/])(webpack(-dev-server)?|storybook|nodemon|astro|nuxt|nuxi)( |$)/) label = "node dev server"
            else if (command ~ /python[0-9.]* +(-[A-Za-z]+ +)*-m +http\.server( |$)/) label = "http.server"
            else if (command ~ /(^|[ \/])(uvicorn|gunicorn)( |$)|manage\.py runserver( |$)|flask run( |$)/) label = "python dev server"
            else if (command ~ /(^|\/)tilt up( |$)/) label = "tilt up"
            else if (command ~ /qemu-system-[A-Za-z0-9_]+ .*-no-window|(^|\/)emulator[0-9]* .*-no-window/) label = "headless emulator"
            if (label == "") next
            print $1 "|" $5 "|" $4 "|" label "|" command
        }'
}

# stdin: lsof -Fpin output for cwd descriptors. stdout: pid|inode|path
_orphan_dev_server_cwds() {
    awk '
        /^p/ { pid = substr($0, 2); inode = ""; next }
        /^i/ { inode = substr($0, 2); next }
        /^n\// && pid != "" { print pid "|" inode "|" substr($0, 2) }'
}

# Decode LC_ALL=C lsof -F n escape sequences (\xHH, \\, \n, \r, \t, \b, \f) into
# _ORPHAN_DEV_SERVER_UNESCAPE_REPLY in pure Bash without forks or newline stripping.
_ORPHAN_DEV_SERVER_UNESCAPE_REPLY=""
_orphan_dev_server_unescape_lsof_path() {
    local raw="$1"
    _ORPHAN_DEV_SERVER_UNESCAPE_REPLY="$raw"
    [[ "$raw" == *\\* ]] || return 0

    local LC_ALL=C
    local out="" rest="$raw" prefix="" next="" hex="" byte=""
    while [[ "$rest" == *\\* ]]; do
        prefix="${rest%%\\*}"
        out+="$prefix"
        rest="${rest#*\\}"
        if [[ -z "$rest" ]]; then
            out+="\\"
            break
        fi
        next="${rest:0:1}"
        case "$next" in
            \\)
                out+="\\"
                rest="${rest:1}"
                ;;
            n)
                out+=$'\n'
                rest="${rest:1}"
                ;;
            r)
                out+=$'\r'
                rest="${rest:1}"
                ;;
            t)
                out+=$'\t'
                rest="${rest:1}"
                ;;
            b)
                out+=$'\b'
                rest="${rest:1}"
                ;;
            f)
                out+=$'\f'
                rest="${rest:1}"
                ;;
            x)
                hex="${rest:1:2}"
                if [[ ${#hex} -eq 2 && "$hex" == [0-9A-Fa-f][0-9A-Fa-f] && "$hex" != "00" ]]; then
                    printf -v byte '%b' "\\x$hex"
                    out+="$byte"
                    rest="${rest:3}"
                else
                    out+='\x'
                    rest="${rest:1}"
                fi
                ;;
            *)
                out+="\\${next}"
                rest="${rest:1}"
                ;;
        esac
    done
    out+="$rest"
    _ORPHAN_DEV_SERVER_UNESCAPE_REPLY="$out"
}

# macOS lsof renders ASCII control bytes (0x01-0x1f, other than \b/\f/\n/\r/\t)
# in caret notation (^A..^_, including ^[ for ESC and ^\ for FS), colliding with
# literal ^X names so a missing or mismatched inode cannot prove deletion.
_orphan_dev_server_has_caret_escape() {
    local LC_ALL=C
    local rest="$1" next=""
    [[ "$rest" == *^* ]] || return 1
    while [[ "$rest" == *^* ]]; do
        rest="${rest#*^}"
        [[ -n "$rest" ]] || return 1
        next="${rest:0:1}"
        case "$next" in
            [A-Z] | '@' | '[' | "\\" | ']' | '^' | '_' | '?') return 0 ;;
        esac
    done
    return 1
}

# Prints why a cwd counts as abandoned and returns 0; returns 1 when it does
# not or the answer is unknown, and a signal status unchanged.
# Uses a bounded stat under LC_ALL=C rather than `[[ ! -d ]]` so TCC/EPERM
# errors and a hung network mount stay unknown instead of reading as deleted.
_orphan_dev_server_cwd_reason() {
    local cwd="$1" inode="$2" command="$3" raw_cwd="${4:-$1}"
    [[ "$cwd" == /* ]] || return 1

    local stat_out="" stat_rc=0 deleted=false caret_ambiguous=false
    if _orphan_dev_server_has_caret_escape "$cwd" ||
        _orphan_dev_server_has_caret_escape "$raw_cwd"; then
        caret_ambiguous=true
    fi
    stat_out=$(LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        "$STAT_BSD" -f %i "$cwd" 2>&1) || stat_rc=$?
    if mole_rc_signal "$stat_rc"; then
        return "$stat_rc"
    elif [[ $stat_rc -ne 0 ]]; then
        case "$stat_out" in
            *"No such file or directory"* | *"Not a directory"*) deleted=true ;;
            *) return 1 ;;
        esac
    elif [[ -n "$inode" && "$stat_out" =~ ^[0-9]+$ && "$inode" != "$stat_out" ]]; then
        deleted=true
    fi
    if [[ "$deleted" == "true" ]]; then
        # An unmounted or remounted share looks the same as a deleted folder.
        [[ "$cwd" == /Volumes/* ]] && return 1
        [[ "$caret_ambiguous" == "true" ]] && return 1
        echo "folder deleted"
        return 0
    fi
    if [[ "$caret_ambiguous" == "true" ]]; then
        # A caret-notation path collides with literal ^X siblings; require a
        # confirmed matching inode before trusting the path for any classification.
        [[ -n "$inode" && "$stat_out" =~ ^[0-9]+$ && "$inode" == "$stat_out" ]] || return 1
    fi
    case "$cwd/" in
        "$HOME"/.t3/worktrees/* | "$HOME"/.codex/worktrees/* | */.claude/worktrees/*)
            echo "agent worktree"
            return 0
            ;;
        "$HOME"/*)
            # Ordinary folders under HOME stay out of the temp-folder rule
            # even when HOME itself lives under /var/folders or /tmp (e.g. CI).
            ;;
        /private/tmp/* | /tmp/* | /private/var/folders/* | /var/folders/*)
            echo "temp folder"
            return 0
            ;;
    esac
    if [[ "$command" =~ /go-build[0-9]+/ ]]; then
        echo "temp build"
        return 0
    fi
    return 1
}

clean_dev_orphan_servers() {
    local process_rows="" ps_rc=0
    process_rows=$(LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        ps -Ao pid=,ppid=,uid=,etime=,rss=,lstart=,command= -ww 2> /dev/null) || ps_rc=$?
    # Read-only probe: a timeout is unknown and skips the report, a signal
    # still cancels the run.
    if mole_rc_signal "$ps_rc"; then
        return "$ps_rc"
    fi
    [[ $ps_rc -eq 0 && -n "$process_rows" ]] || return 0

    local uid
    uid=$(id -u)
    local -a records=()
    local record pid_list=""
    while IFS= read -r record; do
        [[ -n "$record" ]] || continue
        records+=("$record")
        pid_list+="${pid_list:+,}${record%%|*}"
    done < <(printf '%s\n' "$process_rows" | _orphan_dev_server_records "$uid" | sort -n)
    [[ ${#records[@]} -gt 0 ]] || return 0

    # One lsof call for every candidate. lsof exits 1 when one of the PIDs
    # exited meanwhile, so its status is not trusted, only its records: a
    # process with no cwd record is unknown and stays unreported. A timed-out
    # lsof may have printed a cut-off path, so its records are dropped.
    local cwd_rows="" lsof_rc=0
    cwd_rows=$(LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        lsof -a -d cwd -p "$pid_list" -Fpin 2> /dev/null) || lsof_rc=$?
    if mole_rc_signal "$lsof_rc"; then
        return "$lsof_rc"
    fi
    mole_rc_timeout "$lsof_rc" && return 0
    [[ -n "$cwd_rows" ]] || return 0

    local parsed_cwds=""
    parsed_cwds=$(printf '%s\n' "$cwd_rows" | _orphan_dev_server_cwds)
    [[ -n "$parsed_cwds" ]] || return 0

    local -a review_rows=()
    local rest pid rss_kb etime label command cwd_row raw_cwd cwd inode reason reason_rc age
    for record in "${records[@]}"; do
        pid="${record%%|*}"
        rest="${record#*|}"
        rss_kb="${rest%%|*}"
        rest="${rest#*|}"
        etime="${rest%%|*}"
        rest="${rest#*|}"
        label="${rest%%|*}"
        command="${rest#*|}"
        cwd_row=""
        while IFS= read -r cwd_row; do
            [[ "${cwd_row%%|*}" == "$pid" ]] && break
            cwd_row=""
        done <<< "$parsed_cwds"
        [[ -n "$cwd_row" ]] || continue
        inode="${cwd_row#*|}"
        raw_cwd="${inode#*|}"
        inode="${inode%%|*}"
        _orphan_dev_server_unescape_lsof_path "$raw_cwd"
        cwd="$_ORPHAN_DEV_SERVER_UNESCAPE_REPLY"
        reason_rc=0
        reason=$(_orphan_dev_server_cwd_reason "$cwd" "$inode" "$command" "$raw_cwd") || reason_rc=$?
        if mole_rc_signal "$reason_rc"; then
            return "$reason_rc"
        fi
        [[ $reason_rc -eq 0 && -n "$reason" ]] || continue
        [[ "$rss_kb" =~ ^[0-9]+$ ]] || rss_kb=0
        # ps etime: dd-hh:mm:ss or hh:mm:ss; show the largest unit only.
        if [[ "$etime" == *-* ]]; then
            age="$((10#${etime%%-*}))d"
        else
            age="$((10#${etime%%:*}))h"
        fi
        review_rows+=("${label}|${rss_kb}|${pid}|${age}|${reason}|${cwd}")
    done

    [[ ${#review_rows[@]} -gt 0 ]] || return 0
    stop_section_spinner 2> /dev/null || true
    local row display_cwd
    for row in "${review_rows[@]}"; do
        label="${row%%|*}"
        rest="${row#*|}"
        rss_kb="${rest%%|*}"
        rest="${rest#*|}"
        pid="${rest%%|*}"
        rest="${rest#*|}"
        age="${rest%%|*}"
        rest="${rest#*|}"
        reason="${rest%%|*}"
        cwd="${rest#*|}"
        display_cwd="$cwd"
        if ! is_ansi_supported 2> /dev/null; then
            mole_terminal_safe_text_into display_cwd "$display_cwd"
        fi
        mole_review_row "Orphaned ${label}" "$display_cwd" \
            "$(bytes_to_human "$((rss_kb * 1024))")" \
            "pid ${pid} · ${age} · ${reason}"
    done
    note_activity
    return 0
}

clean_dev_ai_agents() {
    local keep_previous="${MOLE_AI_AGENTS_KEEP:-1}"
    [[ "$keep_previous" =~ ^[0-9]+$ ]] || keep_previous=1

    local -a agent_specs=(
        "$HOME/.local/share/claude/versions|Claude Code old version|$HOME/.local/bin/claude"
        "$HOME/.local/share/cursor-agent/versions|Cursor Agent old version|$HOME/.local/bin/cursor-agent"
        "$HOME/Library/Application Support/Cursor/User/globalStorage/anysphere.cursor-agent-worker/agent-cli/.local/share/cursor-agent/versions|Cursor Agent old version|$HOME/Library/Application Support/Cursor/User/globalStorage/anysphere.cursor-agent-worker/agent-cli/.local/bin/cursor-agent"
        "$HOME/.copilot/pkg/universal|GitHub Copilot CLI old version|$HOME/.local/bin/copilot"
    )

    local spec
    for spec in "${agent_specs[@]}"; do
        local versions_root="${spec%%|*}"
        local rest="${spec#*|}"
        local label="${rest%%|*}"
        local active_symlink="${rest#*|}"
        [[ "$active_symlink" == "$rest" ]] && active_symlink=""
        [[ -d "$versions_root" ]] || continue

        local active_path=""
        if [[ -n "$active_symlink" && -L "$active_symlink" ]]; then
            local active_status=0
            _resolve_versioned_agent_active_path "$versions_root" "$active_symlink" || active_status=$?
            if [[ $active_status -ne 0 ]]; then
                mole_rc_timeout_or_signal "$active_status" && return "$active_status"
                # Without the active version every entry is kept; the reason
                # belongs in --debug, not in the summary.
                if [[ ! -e "$active_symlink" ]]; then
                    debug_log "$label kept: active symlink broken"
                else
                    debug_log "$label kept: active version unknown"
                fi
                continue
            fi
            active_path="$_MOLE_VERSIONED_AGENT_ACTIVE_PATH"
            if [[ -z "$active_path" ]]; then
                debug_log "$label kept: active symlink broken"
                continue
            fi
        fi

        clean_versioned_agent_root \
            "$versions_root" "$label" "$keep_previous" "$active_path" "$active_symlink" || return $?
    done

    clean_claude_desktop_bundled_versions "$keep_previous"
}

dart_analysis_process_state() {
    # The analyzer can run as a VM snapshot or an AOT executable. Keep the
    # cache while any Dart runtime runs, including copies outside PATH.
    mole_pgrep_any \
        -x dart \
        -x dartvm \
        -x dartaotruntime \
        -x dart_aot_runtime \
        -x analysis_server \
        -f '(^|/)analysis_server(_aot)?[.]dart[.]snapshot([[:space:]]|$)'
}

# Dart's createByteStore uses this leaf for rebuildable analysis data.
# Keep .dartServer and its other children, including plugins and .analysis-cache.
clean_dart_analysis_cache() {
    local container_root="$HOME/.dartServer"
    local cache_root="$container_root/.analysis-driver"
    [[ -d "$container_root" && ! -L "$container_root" &&
        -d "$cache_root" && ! -L "$cache_root" ]] || return 0

    local -a candidates=()
    local candidate
    for candidate in "$cache_root"/* "$cache_root"/.[!.]* "$cache_root"/..?*; do
        [[ -e "$candidate" || -L "$candidate" ]] || continue
        [[ ! -L "$candidate" ]] || continue
        candidates+=("$candidate")
    done
    [[ ${#candidates[@]} -gt 0 ]] || return 0

    clean_guarded_dev_cache_root \
        "$container_root" \
        "$cache_root" \
        dart_analysis_process_state \
        "Dart" \
        "Dart analysis cache" \
        "${candidates[@]}"
}

# Other language tool caches.
nuget_process_state() {
    # dotnet runs restores and its MSBuild nodes; mono runs nuget.exe and the
    # older msbuild.
    mole_pgrep_any -x dotnet -x msbuild -x mono
}

_nuget_cache_ancestors_safe() {
    local nuget_data="$HOME/.local/share/NuGet"
    [[ -d "$nuget_data" && ! -L "$nuget_data" && ! -L "$HOME/.local" && ! -L "$HOME/.local/share" ]]
}

_nuget_cache_guard_state() {
    local item="${_MOLE_DEV_GUARDED_PATH:-}"
    if [[ -n "$item" ]]; then
        _nuget_cache_ancestors_safe || return 2
        local nuget_data="$HOME/.local/share/NuGet"
        local parent="${item%/*}"
        case "$parent" in
            "$nuget_data/http-cache" | "$nuget_data/plugin-cache")
                [[ -d "$parent" && ! -L "$parent" ]] || return 2
                ;;
            "$nuget_data")
                [[ ! -L "$item" ]] || return 2
                ;;
            *)
                return 2
                ;;
        esac
    fi
    nuget_process_state
}

# NuGet's download caches outside ~/.nuget. On macOS NuGet keeps them under
# ~/.local/share/NuGet: http-cache holds a copy of every downloaded .nupkg
# (restores extract into ~/.nuget/packages, which stays) and plugin-cache the
# credential providers' answers. NuGet before the http-cache rename used
# v3-cache and plugins-cache, and its own migration deletes those whole.
# Removed directly, like the Windows CLI's NuGet rows, and only while no .NET
# process runs, since a restore in progress reads and writes the cache.
clean_nuget_http_cache() {
    local nuget_data="$HOME/.local/share/NuGet"
    _nuget_cache_ancestors_safe || return 0
    local -a http_targets=()
    [[ ! -L "$nuget_data/http-cache" ]] && http_targets+=("$nuget_data"/http-cache/*)
    [[ ! -L "$nuget_data/v3-cache" ]] && http_targets+=("$nuget_data/v3-cache")
    if [[ ${#http_targets[@]} -gt 0 ]]; then
        _dev_safe_clean_owner_absent_cache _nuget_cache_guard_state "dotnet" \
            "${http_targets[@]}" "NuGet HTTP cache" || return $?
    fi
    _nuget_cache_ancestors_safe || return 0
    local -a plugin_targets=()
    [[ ! -L "$nuget_data/plugin-cache" ]] && plugin_targets+=("$nuget_data"/plugin-cache/*)
    [[ ! -L "$nuget_data/plugins-cache" ]] && plugin_targets+=("$nuget_data/plugins-cache")
    if [[ ${#plugin_targets[@]} -gt 0 ]]; then
        _dev_safe_clean_owner_absent_cache _nuget_cache_guard_state "dotnet" \
            "${plugin_targets[@]}" "NuGet plugins cache"
    fi
}

arduino_process_state() {
    # Arduino IDE 2.x spawns arduino-cli as a daemon; Arduino IDE 1.x runs as
    # Arduino. Check exact process names and app bundle paths so an active
    # board or library download is never touched.
    mole_pgrep_any \
        -x "Arduino IDE" \
        -x "Arduino" \
        -x "arduino-cli" \
        -f '/Arduino( IDE)?[.]app/'
}

_arduino_staging_ancestors_safe() {
    local staging_root="$HOME/Library/Arduino15/staging"
    [[ -d "$staging_root" && ! -L "$staging_root" && ! -L "$HOME/Library" && ! -L "$HOME/Library/Arduino15" ]]
}

_arduino_staging_guard_state() {
    local item="${_MOLE_DEV_GUARDED_PATH:-}"
    if [[ -n "$item" ]]; then
        _arduino_staging_ancestors_safe || return 2
        local staging_root="$HOME/Library/Arduino15/staging"
        local parent="${item%/*}"
        case "$parent" in
            "$staging_root/packages" | "$staging_root/libraries")
                [[ -d "$parent" && ! -L "$parent" ]] || return 2
                ;;
            *)
                return 2
                ;;
        esac
    fi
    arduino_process_state
}

# Arduino IDE and arduino-cli download board/tool and library archives into
# ~/Library/Arduino15/staging/{packages,libraries} and leave them behind after
# extracting into ~/Library/Arduino15/packages and ~/Documents/Arduino.
# Installed cores, config files, and user sketches stay untouched. Removed
# only while Arduino IDE and arduino-cli are not running.
clean_arduino_staging_cache() {
    local staging_root="$HOME/Library/Arduino15/staging"
    _arduino_staging_ancestors_safe || return 0
    local -a targets=()
    [[ -d "$staging_root/packages" && ! -L "$staging_root/packages" ]] && targets+=("$staging_root"/packages/*)
    [[ -d "$staging_root/libraries" && ! -L "$staging_root/libraries" ]] && targets+=("$staging_root"/libraries/*)
    if [[ ${#targets[@]} -gt 0 ]]; then
        _dev_safe_clean_owner_absent_cache _arduino_staging_guard_state "Arduino" \
            "${targets[@]}" "Arduino staging cache"
    fi
}

clean_dev_other_langs() {
    safe_clean ~/.composer/cache/* "PHP Composer cache (legacy)"
    safe_clean ~/Library/Caches/composer/* "PHP Composer cache"
    # ~/.nuget/packages is NuGet's global packages folder, the restore target
    # itself rather than an HTTP cache, so it is the .NET equivalent of
    # ~/.m2/repository: emptying it forces a full re-download on the next
    # build. Both stay off the delete path and are surfaced by
    # `check_large_file_candidates` (lib/clean/user.sh) for review instead.
    clean_nuget_http_cache || return $?
    # safe_clean ~/.pub-cache/* "Dart Pub cache"
    clean_dart_analysis_cache || return $?
    safe_clean ~/.cache/bazel/* "Bazel cache"
    safe_clean ~/.cache/zig/* "Zig cache"
    # DENO_DIR mixes remote imports with origin storage and downloaded runtime
    # payloads. The owner clean command resets the whole root, so Mole keeps it
    # review-only and the generic user-cache sweep excludes it as well.
    clean_clang_module_cache || return $?
    clean_arduino_staging_cache || return $?
}
# CI/CD and DevOps caches.
clean_dev_cicd() {
    safe_clean ~/.cache/terraform/* "Terraform cache"
    safe_clean ~/.grafana/cache/* "Grafana cache"
    # Prometheus WAL holds committed samples needed after an unclean exit.
    # No open writer does not mean those samples have reached a data block.
    safe_clean ~/.jenkins/workspace/*/target/* "Jenkins workspace cache"
    safe_clean ~/.cache/gitlab-runner/* "GitLab Runner cache"
    safe_clean ~/.github/cache/* "GitHub Actions cache"
    safe_clean ~/.circleci/cache/* "CircleCI cache"
    # ~/.sonar is the SonarScanner user home: its downloads live in cache/,
    # while ssl/ holds the truststore and keystore the user created.
    safe_clean ~/.sonar/cache/* "SonarQube cache"
}
# Database tool caches.
clean_dev_database() {
    safe_clean ~/Library/Caches/com.sequel-ace.sequel-ace/* "Sequel Ace cache"
    safe_clean ~/Library/Caches/com.eggerapps.Sequel-Pro/* "Sequel Pro cache"
    safe_clean ~/Library/Caches/redis-desktop-manager/* "Redis Desktop Manager cache"
    safe_clean ~/Library/Caches/com.navicat.* "Navicat cache"
    safe_clean ~/Library/Caches/com.dbeaver.* "DBeaver cache"
    safe_clean ~/Library/Caches/com.redis.RedisInsight "Redis Insight cache"
}
postman_desktop_process_state() {
    mole_pgrep_any \
        -x Postman \
        -f '/Postman[.]app/' \
        -f '(^|/)Postman Helper([[:space:](]|$)'
}

# Retain the identities from discovery across owner probes and the final sink.
postman_partition_cache_state() {
    local process_state=0
    postman_desktop_process_state || process_state=$?
    [[ $process_state -eq 1 ]] || return "$process_state"

    local guarded_path="${_MOLE_DEV_GUARDED_PATH:-}"
    [[ -n "$guarded_path" ]] || return 1
    local entry_index cache_index index
    for entry_index in "${!_MOLE_POSTMAN_ENTRIES[@]}"; do
        [[ "$guarded_path" == "${_MOLE_POSTMAN_ENTRIES[$entry_index]}" ]] || continue
        cache_index="${_MOLE_POSTMAN_ENTRY_ROOTS[$entry_index]}"
        codex_staging_physical_path "${_MOLE_POSTMAN_PATHS[$cache_index]}" "$_MOLE_POSTMAN_ROOT" any > /dev/null || return 2
        for index in 0 "${_MOLE_POSTMAN_CONTAINERS[$cache_index]}" "$cache_index"; do
            guarded_dev_cache_root_physical_path \
                "${_MOLE_POSTMAN_PARENTS[$index]}" "${_MOLE_POSTMAN_PATHS[$index]}" > /dev/null || return 2
            _mole_path_matches_identity "${_MOLE_POSTMAN_PATHS[$index]}" \
                "${_MOLE_POSTMAN_PARENTS[$index]}" "${_MOLE_POSTMAN_PARENT_IDS[$index]}" \
                "${_MOLE_POSTMAN_IDS[$index]}" || return 2
        done
        _mole_path_matches_identity "$guarded_path" "${_MOLE_POSTMAN_ENTRY_PARENTS[$entry_index]}" \
            "${_MOLE_POSTMAN_IDS[$cache_index]}" "${_MOLE_POSTMAN_ENTRY_IDS[$entry_index]}" || return 2
        _MOLE_SAFE_CLEAN_BOUND_PATH="$guarded_path"
        _MOLE_SAFE_CLEAN_EXPECTED_PARENT="${_MOLE_POSTMAN_ENTRY_PARENTS[$entry_index]}"
        _MOLE_SAFE_CLEAN_EXPECTED_PARENT_ID="${_MOLE_POSTMAN_IDS[$cache_index]}"
        _MOLE_SAFE_CLEAN_EXPECTED_TARGET_ID="${_MOLE_POSTMAN_ENTRY_IDS[$entry_index]}"
        return 1
    done
    return 2
}

# Each Postman partition is a Chromium session. Keep cookies, IndexedDB,
# Local Storage, Service Worker data and every sibling outside these two caches.
clean_postman_partition_caches() {
    local _MOLE_POSTMAN_ROOT="$HOME/Library/Application Support/Postman"
    local partitions="$_MOLE_POSTMAN_ROOT/Partitions"
    codex_staging_physical_path "$partitions" "$_MOLE_POSTMAN_ROOT" any > /dev/null || return 0
    guarded_dev_cache_root_physical_path "$_MOLE_POSTMAN_ROOT" "$partitions" > /dev/null || return 0
    _mole_snapshot_path_identity "$partitions" || return 0
    local -a _MOLE_POSTMAN_PATHS=("$partitions")
    local -a _MOLE_POSTMAN_PARENTS=("$_MOLE_PATH_SNAPSHOT_PARENT")
    local -a _MOLE_POSTMAN_PARENT_IDS=("$_MOLE_PATH_SNAPSHOT_PARENT_ID")
    local -a _MOLE_POSTMAN_IDS=("$_MOLE_PATH_SNAPSHOT_TARGET_ID")
    local -a _MOLE_POSTMAN_CONTAINERS=()
    local -a _MOLE_POSTMAN_ENTRIES=()
    local -a _MOLE_POSTMAN_ENTRY_IDS=()
    local -a _MOLE_POSTMAN_ENTRY_PARENTS=()
    local -a _MOLE_POSTMAN_ENTRY_ROOTS=()

    local partition cache_root candidate partition_index cache_index
    for partition in "$partitions"/* "$partitions"/.[!.]* "$partitions"/..?*; do
        [[ -d "$partition" && ! -L "$partition" ]] || continue
        _mole_snapshot_path_identity "$partition" || continue
        partition_index=${#_MOLE_POSTMAN_PATHS[@]}
        _MOLE_POSTMAN_PATHS+=("$partition")
        _MOLE_POSTMAN_PARENTS+=("$_MOLE_PATH_SNAPSHOT_PARENT")
        _MOLE_POSTMAN_PARENT_IDS+=("$_MOLE_PATH_SNAPSHOT_PARENT_ID")
        _MOLE_POSTMAN_IDS+=("$_MOLE_PATH_SNAPSHOT_TARGET_ID")

        for cache_root in "$partition/Cache" "$partition/Code Cache"; do
            codex_staging_physical_path "$cache_root" "$_MOLE_POSTMAN_ROOT" any > /dev/null || continue
            _mole_snapshot_path_identity "$cache_root" || continue
            cache_index=${#_MOLE_POSTMAN_PATHS[@]}
            _MOLE_POSTMAN_PATHS+=("$cache_root")
            _MOLE_POSTMAN_PARENTS+=("$_MOLE_PATH_SNAPSHOT_PARENT")
            _MOLE_POSTMAN_PARENT_IDS+=("$_MOLE_PATH_SNAPSHOT_PARENT_ID")
            _MOLE_POSTMAN_IDS+=("$_MOLE_PATH_SNAPSHOT_TARGET_ID")
            _MOLE_POSTMAN_CONTAINERS[cache_index]=$partition_index
            for candidate in "$cache_root"/* "$cache_root"/.[!.]* "$cache_root"/..?*; do
                [[ -e "$candidate" || -L "$candidate" ]] || continue
                [[ ! -L "$candidate" ]] || continue
                # Bind before sizing so a replacement entry cannot inherit approval.
                _mole_snapshot_path_identity "$candidate" || continue
                [[ "$_MOLE_PATH_SNAPSHOT_PARENT_ID" == "${_MOLE_POSTMAN_IDS[$cache_index]}" ]] || continue
                _MOLE_POSTMAN_ENTRIES+=("$candidate")
                _MOLE_POSTMAN_ENTRY_IDS+=("$_MOLE_PATH_SNAPSHOT_TARGET_ID")
                _MOLE_POSTMAN_ENTRY_PARENTS+=("$_MOLE_PATH_SNAPSHOT_PARENT")
                _MOLE_POSTMAN_ENTRY_ROOTS+=("$cache_index")
            done
        done
    done
    [[ ${#_MOLE_POSTMAN_ENTRIES[@]} -gt 0 ]] || return 0
    local _MOLE_DEV_PROCESS_GUARD_UNKNOWN_REASON="process or cache path state unknown"
    local clean_rc=0
    _dev_safe_clean_process_guarded postman_partition_cache_state "Postman" "Postman partition caches" \
        "${_MOLE_POSTMAN_ENTRIES[@]}" "Postman partition caches" || clean_rc=$?
    [[ $clean_rc -eq 1 ]] && return 0
    return "$clean_rc"
}

# API/debugging tool caches.
clean_dev_api_tools() {
    safe_clean ~/Library/Caches/com.postmanlabs.mac/* "Postman cache"
    clean_postman_partition_caches || return $?
    safe_clean ~/Library/Caches/com.konghq.insomnia/* "Insomnia cache"
    safe_clean ~/Library/Caches/com.tinyapp.TablePlus/* "TablePlus cache"
    safe_clean ~/Library/Caches/com.getpaw.Paw/* "Paw API cache"
    safe_clean ~/Library/Caches/com.charlesproxy.charles/* "Charles Proxy cache"
    safe_clean ~/Library/Caches/com.proxyman.NSProxy/* "Proxyman cache"
}

codex_desktop_process_state() {
    command -v pgrep > /dev/null 2>&1 || return 2

    local mode pattern probe_status
    while IFS='|' read -r mode pattern; do
        if pgrep "$mode" "$pattern" > /dev/null 2>&1; then
            return 0
        else
            probe_status=$?
            [[ $probe_status -eq 1 ]] || return 2
        fi
    done << 'EOF'
-x|Codex
-x|ChatGPT
-f|/Codex.app/
-f|/ChatGPT.app/
EOF
    return 1
}

codex_runtime_process_state() {
    local cli_state=0
    local desktop_state=0
    mole_pgrep_any -x "codex" || cli_state=$?
    codex_desktop_process_state || desktop_state=$?

    if [[ $cli_state -eq 0 || $desktop_state -eq 0 ]]; then
        return 0
    fi
    if [[ $cli_state -eq 1 && $desktop_state -eq 1 ]]; then
        return 1
    fi
    return 2
}

_codex_desktop_cache_delete_guard_allows() {
    mole_clean_process_guard codex_desktop_process_state "Codex started"
}

_codex_desktop_safe_clean_guarded() {
    local display_name="$1"
    shift
    local _MOLE_CLEAN_GUARD_REASON="process state changed"

    if ! declare -f safe_clean_guarded > /dev/null 2>&1; then
        if ! _codex_desktop_cache_delete_guard_allows; then
            mole_report_guard_stop "$display_name" mole_defer_cleanup_family "Codex"
            return 1
        fi
        safe_clean "$@"
        return $?
    fi

    local guarded_rc=0
    safe_clean_guarded _codex_desktop_cache_delete_guard_allows "$@" || guarded_rc=$?
    if [[ $guarded_rc -eq 75 ]]; then
        mole_report_guard_stop "$display_name" mole_defer_cleanup_family "Codex"
        return 1
    fi
    return "$guarded_rc"
}

clean_codex_desktop_caches() {
    local cache_root="$HOME/Library/Caches/Codex"
    [[ -d "$cache_root" ]] || return 0

    if ! codex_staging_physical_path "$cache_root" "$cache_root" any > /dev/null; then
        debug_log "Codex Desktop caches skipped: unsafe cache root"
        return 0
    fi

    # Measured on ChatGPT 26.727.40816: these Chromium leaves reclaimed
    # hundreds of megabytes. Dynamic webview partitions (codex-browser-app,
    # MCP sandboxes) live under Default/Partitions/. Local Storage, IndexedDB,
    # cookies, sessions, preferences, and every Application Support sibling
    # are deliberate non-targets because they can hold durable state rather
    # than rebuildable cache data.
    local -a profiles=(
        "$cache_root/Default"
        "$cache_root/codex-browser-app"
    )
    if [[ -d "$cache_root/Default/Partitions" ]]; then
        local partition_dir
        for partition_dir in "$cache_root/Default/Partitions"/*; do
            [[ -d "$partition_dir" && ! -L "$partition_dir" ]] || continue
            profiles+=("$partition_dir")
        done
    else
        profiles+=("$cache_root/Default/Partitions/codex-browser-app")
    fi
    # Every profile and partition shares one row, so a Mac with many MCP
    # sandboxes still reads as one Codex Desktop line, not one per partition.
    local -a cache_targets=()
    local profile leaf physical_leaf
    for profile in "${profiles[@]}"; do
        for leaf in "Cache" "Code Cache"; do
            physical_leaf=""
            if physical_leaf=$(codex_staging_physical_path "$profile/$leaf" "$cache_root" any); then
                if mole_cleanup_targets_exist "$physical_leaf"/*; then
                    cache_targets+=("$physical_leaf"/*)
                fi
            else
                debug_log "Codex Desktop cache leaf skipped: $profile/$leaf"
            fi
        done
    done
    [[ ${#cache_targets[@]} -gt 0 ]] || return 0

    local process_state=0
    codex_desktop_process_state || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex Desktop caches · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Codex"
        fi
        return 0
    fi

    _codex_desktop_safe_clean_guarded \
        "Codex Desktop caches" \
        "${cache_targets[@]}" \
        "Codex Desktop cache" || return 0
}

codex_sparkle_updater_running() {
    mole_pgrep_any \
        -f "org[.]sparkle-project[.]Sparkle" \
        -f "Sparkle[.]framework/.*/(Autoupdate|Installer|Downloader|Updater)"
}

codex_sparkle_staging_has_open_files() {
    local staging_root="$1"
    local visibility_rc=0
    _mole_complete_lsof_mode || visibility_rc=$?
    if mole_rc_timeout_or_signal "$visibility_rc"; then
        return "$visibility_rc"
    fi
    [[ $visibility_rc -eq 0 ]] || return 2

    local lsof_output=""
    local lsof_error_file=""
    local lsof_rc=0
    lsof_error_file=$(create_temp_file 2> /dev/null || true)
    [[ -n "$lsof_error_file" && -f "$lsof_error_file" && ! -L "$lsof_error_file" ]] || return 2

    # MO_DEBUG=0 because the stderr file is evidence below: under --debug,
    # run_with_timeout writes its own trace line there and every idle staging
    # root would read as "could not tell".
    if lsof_output=$(MO_DEBUG=0 _mole_run_complete_lsof "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        -Fn +D "$staging_root" 2> "$lsof_error_file"); then
        [[ -n "$lsof_output" ]]
        return
    else
        lsof_rc=$?
    fi

    # An inconclusive read keeps this staging root without cancelling other cleanup.
    mole_rc_timeout "$lsof_rc" && return 2
    if mole_rc_timeout_or_signal "$lsof_rc"; then
        return "$lsof_rc"
    fi

    # `lsof +D` returns 1 when no open files match. Timeouts or other failures
    # are different. Some probe errors also return 1, so stderr must contain no
    # real diagnostic (ignoring harmless unreachable SMB/NFS mount warnings)
    # before treating that status as a reliable no-match.
    [[ "$lsof_rc" -eq 1 ]] && ! _mole_lsof_stderr_has_error "$lsof_error_file" && return 1
    return 2
}

# Physical-path gate for a directory under a fixed, app-owned root below HOME.
# Depth "1" (the default) requires the candidate to be the root or sit exactly
# one level under it; depth "any" accepts any descendant. Prints the resolved
# physical path, or fails when the candidate is outside the root, is not a
# directory, sits too deep, or reaches the root through a symlink. No component
# below HOME may be a link: these are fixed app-owned paths, and accepting one
# would let a lexical root be redirected into ordinary user data. This is
# deliberately local to Codex: global deletion validation still permits
# legitimate platform aliases such as /tmp -> /private/tmp.
codex_staging_physical_path() {
    local candidate="$1"
    local staging_root="$2"
    local depth="${3:-1}"
    local home_prefix="${HOME%/}/"

    [[ "$depth" == "1" || "$depth" == "any" ]] || return 1
    case "$candidate" in
        "$staging_root" | "$staging_root"/*) ;;
        *) return 1 ;;
    esac
    [[ -d "$candidate" ]] || return 1
    if [[ "$depth" == "1" && "$candidate" != "$staging_root" && "${candidate%/*}" != "$staging_root" ]]; then
        return 1
    fi

    local relative="${candidate#"$home_prefix"}"
    local old_ifs="$IFS"
    local -a components=()
    IFS='/' read -r -a components <<< "$relative"
    IFS="$old_ifs"
    [[ ${#components[@]} -gt 0 ]] || return 1

    local probe="$HOME"
    local component
    for component in "${components[@]}"; do
        [[ -n "$component" ]] || return 1
        probe="$probe/$component"
        [[ -L "$probe" ]] && return 1
    done

    local physical_root=""
    local physical_candidate=""
    physical_root=$(cd -P "$staging_root" 2> /dev/null && pwd -P) || return 1
    physical_candidate=$(cd -P "$candidate" 2> /dev/null && pwd -P) || return 1
    if [[ "$candidate" == "$staging_root" ]]; then
        [[ "$physical_candidate" == "$physical_root" ]] || return 1
    elif [[ "$depth" == "1" ]]; then
        [[ "${physical_candidate%/*}" == "$physical_root" ]] || return 1
    else
        [[ "$physical_candidate" == "$physical_root"/* ]] || return 1
    fi

    printf '%s\n' "$physical_candidate"
}

# Sparkle's staging root is fixed, so it only supplies the root.
codex_sparkle_staging_physical_path() {
    codex_staging_physical_path \
        "$1" "$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
}

_MOLE_CODEX_STAGING_ROOT=""
_MOLE_CODEX_STAGING_ENTRY=""
_MOLE_CLEAN_GUARD_REASON=""

_codex_staging_entry_is_still_stale() {
    local staging_root="$_MOLE_CODEX_STAGING_ROOT"
    local stale_entry="$_MOLE_CODEX_STAGING_ENTRY"
    [[ -n "$staging_root" && -n "$stale_entry" ]] || return 1
    [[ "${stale_entry%/*}" == "$staging_root" ]] || return 1
    [[ -d "$stale_entry" && ! -L "$stale_entry" ]] || return 1

    local physical_before=""
    local physical_after=""
    physical_before=$(codex_sparkle_staging_physical_path "$stale_entry") || return 1

    # The boundary must re-verify the same evidence that made the entry
    # eligible. A version-superseded entry re-reads its staged build and
    # compares against the installed build captured at scan time; an
    # age-eligible entry re-checks its age. Mixing them would let a young
    # superseded entry be refused here, or an aged-out check authorize an
    # entry whose staged build was swapped after the scan.
    if [[ "${_MOLE_CODEX_STAGING_MODE:-age}" == "superseded" ]]; then
        local installed_build="${_MOLE_CODEX_INSTALLED_BUILD:-}"
        [[ "$installed_build" =~ ^[0-9]+$ ]] || return 1
        # The scan-time verdict rested on the installed set being unique and
        # at this build. Re-resolve at the boundary: a copy installed or
        # swapped since the scan (say an older one whose pending update is
        # exactly this staged build) must void the supersession, not ride
        # a stale snapshot into a deletion.
        local installed_now=""
        installed_now=$(_codex_installed_build_version) || return 1
        [[ "$installed_now" == "$installed_build" ]] || return 1
        local staged_build=""
        staged_build=$(_codex_staged_build_version "$stale_entry") || return 1
        [[ "$staged_build" -le "$installed_build" ]] || return 1
        physical_after=$(codex_sparkle_staging_physical_path "$stale_entry") || return 1
        [[ "$physical_after" == "$physical_before" ]] || return 1
        return 0
    fi

    local stale_match=""
    while IFS= read -r -d '' stale_match; do
        physical_after=$(codex_sparkle_staging_physical_path "$stale_entry") || return 1
        [[ "$physical_after" == "$physical_before" ]] || return 1
        return 0
    done < <(command find -P "$stale_entry" -maxdepth 0 -type d -mtime +"$MOLE_ORPHAN_AGE_DAYS" -print0 2> /dev/null)
    return 1
}

_codex_staging_delete_guard_allows() {
    _MOLE_CLEAN_GUARD_REASON="staging entry changed"
    _codex_staging_entry_is_still_stale || return 1

    mole_clean_process_guard codex_desktop_process_state "Codex started" || return 1

    mole_clean_process_guard codex_sparkle_updater_running "Sparkle updater started" "updater state unknown" || return 1

    local open_file_state=0
    if codex_sparkle_staging_has_open_files "$_MOLE_CODEX_STAGING_ROOT"; then
        _MOLE_CLEAN_GUARD_REASON="staging files opened"
        return 1
    else
        open_file_state=$?
    fi
    if mole_rc_timeout_or_signal "$open_file_state"; then
        _mole_record_clean_cancellation "$open_file_state"
        _MOLE_CLEAN_GUARD_REASON="open-file check unavailable"
        return 1
    fi
    if [[ $open_file_state -eq 2 ]]; then
        _MOLE_CLEAN_GUARD_REASON="open-file check unavailable"
        return 1
    fi

    # Process and open-file probes add another race window after the first path
    # check. Bind the same physical first-level entry and age again immediately
    # before safe_clean reaches its deletion sink.
    _codex_staging_entry_is_still_stale || return 1

    return 0
}

_codex_staging_safe_clean_guarded() {
    local staging_root="$1"
    local stale_entry="$2"
    _MOLE_CODEX_STAGING_ROOT="$staging_root"
    _MOLE_CODEX_STAGING_ENTRY="$stale_entry"
    _MOLE_CODEX_STAGING_MODE="${3:-age}"

    if ! declare -f safe_clean_guarded > /dev/null 2>&1; then
        if ! _codex_staging_delete_guard_allows; then
            return 75
        fi
        safe_clean "$stale_entry" "Codex Desktop stale update staging"
        return $?
    fi

    safe_clean_guarded \
        _codex_staging_delete_guard_allows \
        "$stale_entry" \
        "Codex Desktop stale update staging"
}

# Installed Codex Desktop build number, or failure. Two sources, per the
# single-probe rule: the fixed install paths first, a bounded mdfind second,
# both verified against the exact bundle id, and a strict bounded-decimal
# gate so prose or error text can never win a version comparison.
# Build number of one verified Codex install, or failure. Identity and
# version both come from the same plist, both gated.
_codex_app_build_version() {
    local candidate="$1"
    [[ -d "$candidate" ]] || return 1
    local cand_id=""
    cand_id=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        /usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" \
        "$candidate/Contents/Info.plist" 2> /dev/null) || return 1
    [[ "$cand_id" == "com.openai.codex" ]] || return 1
    local build=""
    build=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" \
        "$candidate/Contents/Info.plist" 2> /dev/null) || return 1
    [[ "$build" =~ ^[0-9]+$ && ${#build} -le 10 ]] || return 1
    # Normalize to base 10 before anyone compares these. `[[ a -le b ]]` reads a
    # leading zero as octal, so a CFBundleVersion of 0123 would rank below 100
    # and a newer staged build could be called superseded; 08 and 09 are not
    # even valid octal and abort the test with a bash error on stderr.
    printf '%s\n' "$((10#$build))"
}

_codex_installed_build_version() {
    # All copies share one bundle id and therefore one staging cache, so a
    # staged build can belong to any of them. Supersession is only provable
    # against a UNIQUE installed version: two copies disagreeing on their
    # build make ownership ambiguous, and the caller falls back to the age
    # rule rather than deleting what may be the other copy's pending update.
    local resolved_build="" candidate build
    for candidate in "/Applications/Codex.app" "$HOME/Applications/Codex.app"; do
        build=$(_codex_app_build_version "$candidate") || continue
        if [[ -n "$resolved_build" && "$resolved_build" != "$build" ]]; then
            return 1
        fi
        resolved_build="$build"
    done
    # A failed or timed-out mdfind is an unanswered question, not an empty
    # answer: an unindexed extra copy elsewhere could be the owner of a
    # staged build we are about to call superseded. Fail the resolution and
    # let the caller fall back to the age rule; only a clean rc 0 with no
    # rows may mean "no other copies".
    local mdfind_out="" line
    mdfind_out=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" mdfind \
        "kMDItemCFBundleIdentifier == 'com.openai.codex'" 2> /dev/null) || return 1
    while IFS= read -r line; do
        [[ -d "$line" && "$line" == *.app ]] || continue
        case "$line" in
            "/Applications/Codex.app" | "$HOME/Applications/Codex.app") continue ;;
            "$HOME/Library/Caches/"*) continue ;;
        esac
        build=$(_codex_app_build_version "$line") || continue
        if [[ -n "$resolved_build" && "$resolved_build" != "$build" ]]; then
            return 1
        fi
        resolved_build="$build"
    done <<< "$mdfind_out"
    [[ -n "$resolved_build" ]] || return 1
    printf '%s\n' "$resolved_build"
}

# Build number of the app staged inside one first-level Installation entry.
# Only immediate .app children count, and two children disagreeing on the
# version is ambiguous and fails, so the caller falls back to the age rule.
_codex_staged_build_version() {
    local entry="$1"
    local staged_build="" staged_app build
    for staged_app in "$entry"/*.app; do
        [[ -d "$staged_app" ]] || continue
        # The staged app must prove the same identity as the installed one:
        # a version comparison across two different apps authorizes nothing,
        # and _codex_app_build_version gates id and version from one plist.
        build=$(_codex_app_build_version "$staged_app") || return 1
        if [[ -n "$staged_build" && "$staged_build" != "$build" ]]; then
            return 1
        fi
        staged_build="$build"
    done
    [[ -n "$staged_build" ]] || return 1
    printf '%s\n' "$staged_build"
}

clean_codex_desktop_staging() {
    local staging_root="$HOME/Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation"
    [[ -d "$staging_root" ]] || return 0
    if ! codex_sparkle_staging_physical_path "$staging_root" > /dev/null; then
        debug_log "Codex Desktop staging skipped: unsafe staging root"
        return 0
    fi

    # Version-aware eligibility (#1359): a staged build at or below the
    # installed one is superseded and removable at any age, a staged build
    # above it is a pending update and kept at any age, and an entry whose
    # versions cannot be read exactly keeps the original age-only rule.
    # Every guard between here and deletion is unchanged.
    local installed_build=""
    installed_build=$(_codex_installed_build_version) || installed_build=""
    _MOLE_CODEX_INSTALLED_BUILD="$installed_build"

    local -a stale_entries=()
    local -a stale_entry_modes=()
    local stale_entry
    while IFS= read -r -d '' stale_entry; do
        if ! codex_sparkle_staging_physical_path "$stale_entry" > /dev/null; then
            continue
        fi
        if ! mole_cleanup_targets_exist "$stale_entry"; then
            continue
        fi
        local staged_build=""
        if [[ -n "$installed_build" ]]; then
            staged_build=$(_codex_staged_build_version "$stale_entry") || staged_build=""
        fi
        if [[ -n "$installed_build" && -n "$staged_build" ]]; then
            if [[ "$staged_build" -le "$installed_build" ]]; then
                stale_entries+=("$stale_entry")
                stale_entry_modes+=("superseded")
            fi
            continue
        fi
        if [[ -n "$(command find -P "$stale_entry" -maxdepth 0 -type d \
            -mtime +"$MOLE_ORPHAN_AGE_DAYS" 2> /dev/null)" ]]; then
            stale_entries+=("$stale_entry")
            stale_entry_modes+=("age")
        fi
    done < <(command find -P "$staging_root" -mindepth 1 -maxdepth 1 -type d -print0 2> /dev/null)
    [[ ${#stale_entries[@]} -gt 0 ]] || return 0

    if is_path_whitelisted "$staging_root"; then
        if [[ "${DRY_RUN:-false}" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Codex Desktop update staging · would skip (whitelist)"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Codex Desktop update staging · skipped (whitelist)"
        fi
        note_activity
        return 0
    fi

    local process_state=0
    codex_desktop_process_state || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex Desktop update staging · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Codex"
        fi
        return 0
    fi

    local updater_state=0
    codex_sparkle_updater_running || updater_state=$?
    if [[ $updater_state -ne 1 ]]; then
        if [[ $updater_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex Desktop update staging · skipped (updater state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Codex"
        fi
        return 0
    fi

    local open_file_state=0
    if codex_sparkle_staging_has_open_files "$staging_root"; then
        mole_defer_cleanup_family "Codex"
        return 0
    else
        open_file_state=$?
    fi
    if mole_rc_timeout_or_signal "$open_file_state"; then
        _mole_record_clean_cancellation "$open_file_state"
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex Desktop update staging · skipped (open-file check unavailable)"
        note_activity
        return 0
    fi
    if [[ "$open_file_state" -eq 2 ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex Desktop update staging · skipped (open-file check unavailable)"
        note_activity
        return 0
    fi

    local stale_entry_idx=0
    for stale_entry in "${stale_entries[@]}"; do
        local guarded_rc=0
        _codex_staging_safe_clean_guarded "$staging_root" "$stale_entry" \
            "${stale_entry_modes[$stale_entry_idx]}" || guarded_rc=$?
        stale_entry_idx=$((stale_entry_idx + 1))
        if [[ $guarded_rc -eq 75 ]]; then
            case "$_MOLE_CLEAN_GUARD_REASON" in
                "process state unknown" | "updater state unknown" | "open-file check unavailable")
                    echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex Desktop update staging · stopped (${_MOLE_CLEAN_GUARD_REASON})"
                    note_activity
                    ;;
                "staging entry changed")
                    debug_log "Codex Desktop staging entry changed before cleanup: $stale_entry"
                    ;;
                *) mole_defer_cleanup_family "Codex" ;;
            esac
            return 0
        fi
    done
}

# --- Codex app-server daemon releases (#1704) ---------------------------------
# Codex unpacks every daemon update into releases/<version>-<target>, moves
# `current` to it, and never removes the earlier releases (about 320 MB each).
# The installer holds install.lock with POSIX lockf while it unpacks a release
# and switches current/auto-update-version. macOS keeps flock and lockf in one
# lock table, so the pruner holds that lock from the keep-set read through the
# last removal and skips the step while an install holds it. Non-targets: the
# release `current` resolves to, the release named in auto-update-version, any
# release with an open file, install.lock, the marker, `current` itself and the
# legacy standalone/ layout beside releases/.
_MOLE_CODEX_DAEMON_ROOT=""
_MOLE_CODEX_DAEMON_RELEASES=""
_MOLE_CODEX_DAEMON_RELEASES_PHYSICAL=""
_MOLE_CODEX_DAEMON_KEEP=""

# Stable installs are <version>-<target>; every other install Codex prepares is
# local-<package digest>-<target>.
_codex_daemon_release_name_ok() {
    [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+[-A-Za-z0-9._]*$ || "$1" =~ ^local-[0-9a-f]{8,}-[A-Za-z0-9._-]+$ ]]
}

# Sets _MOLE_CODEX_DAEMON_KEEP to "|current|marker|". Fails closed when
# `current` is missing, dangling or points outside releases/, or when the
# marker exists but does not name a release.
_codex_daemon_resolve_keep() {
    local root="$1"
    local releases_physical="$2"
    _MOLE_CODEX_DAEMON_KEEP=""

    [[ -L "$root/current" ]] || return 1
    local current_physical=""
    current_physical=$(cd -P "$root/current" 2> /dev/null && pwd -P) || return 1
    [[ "${current_physical%/*}" == "$releases_physical" ]] || return 1
    local current_name="${current_physical##*/}"
    _codex_daemon_release_name_ok "$current_name" || return 1
    local keep="|${current_name}|"

    local marker="$root/auto-update-version"
    if [[ -e "$marker" || -L "$marker" ]]; then
        [[ -f "$marker" && ! -L "$marker" ]] || return 1
        local marker_name=""
        # Codex writes the name without a trailing newline.
        IFS= read -r marker_name < "$marker" || true
        marker_name="${marker_name%$'\r'}"
        _codex_daemon_release_name_ok "$marker_name" || return 1
        keep="${keep}${marker_name}|"
    fi
    _MOLE_CODEX_DAEMON_KEEP="$keep"
}

# Takes install.lock on fd 9 without blocking. 0 = held until
# _codex_daemon_lock_release, 1 = an install holds it, 2 = could not tell;
# a signal status passes through.
# The lock lives on bash's open file description, so it outlasts the short
# perl call that takes it.
_codex_daemon_lock_acquire() {
    local lock_file="$1"
    [[ -f "$lock_file" && ! -L "$lock_file" && -x /usr/bin/perl ]] || return 2
    { exec 9<> "$lock_file"; } 2> /dev/null || return 2
    local lock_rc=0
    /usr/bin/perl -e 'use Fcntl qw(:flock); open(my $fh, "+<&=9") or exit 2;
        exit(flock($fh, LOCK_EX | LOCK_NB) ? 0 : ($!{EWOULDBLOCK} ? 1 : 2))' 2> /dev/null || lock_rc=$?
    if [[ $lock_rc -ne 0 ]]; then
        exec 9>&-
        if [[ $lock_rc -eq 1 ]] || mole_rc_signal "$lock_rc"; then
            return "$lock_rc"
        fi
        return 2
    fi
    return 0
}

_codex_daemon_lock_release() {
    exec 9>&-
}

# 0 = a process has a file in the release open, 1 = idle, 2 = could not tell;
# signal statuses pass through.
_codex_daemon_release_open_state() {
    local rc=0
    codex_sparkle_staging_has_open_files "$1" || rc=$?
    if [[ $rc -eq 0 || $rc -eq 1 ]] || mole_rc_signal "$rc"; then
        return "$rc"
    fi
    return 2
}

# safe_clean_guarded callback, run with install.lock still held: reread the
# keep set, recheck the path and open files, then bind the approved directory
# for safe_remove. A refusal skips only this release unless `current` broke.
_codex_daemon_release_delete_guard() {
    local path="$1"
    _MOLE_SAFE_CLEAN_SKIP_PATH=""
    _MOLE_CLEAN_GUARD_REASON="daemon pointer changed"
    _codex_daemon_resolve_keep "$_MOLE_CODEX_DAEMON_ROOT" "$_MOLE_CODEX_DAEMON_RELEASES_PHYSICAL" || return 1

    _MOLE_SAFE_CLEAN_SKIP_PATH="$path"
    [[ "$_MOLE_CODEX_DAEMON_KEEP" != *"|${path##*/}|"* ]] || return 1
    codex_staging_physical_path "$path" "$_MOLE_CODEX_DAEMON_RELEASES" > /dev/null || return 1
    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        _MOLE_SAFE_CLEAN_SKIP_PATH=""
        return 0
    fi

    _mole_snapshot_path_identity "$path" || return 1
    [[ "$_MOLE_PATH_SNAPSHOT_PARENT" == "$_MOLE_CODEX_DAEMON_RELEASES_PHYSICAL" ]] || return 1
    local expected_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
    local expected_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    local expected_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
    local open_rc=0
    _codex_daemon_release_open_state "$path" || open_rc=$?
    if mole_rc_signal "$open_rc"; then
        return "$open_rc"
    fi
    [[ $open_rc -eq 1 ]] || return 1
    _mole_path_matches_identity "$path" "$expected_parent" \
        "$expected_parent_id" "$expected_target_id" || return 1

    _MOLE_SAFE_CLEAN_BOUND_PATH="$path"
    _MOLE_SAFE_CLEAN_EXPECTED_PARENT="$expected_parent"
    _MOLE_SAFE_CLEAN_EXPECTED_PARENT_ID="$expected_parent_id"
    _MOLE_SAFE_CLEAN_EXPECTED_TARGET_ID="$expected_target_id"
    _MOLE_SAFE_CLEAN_SKIP_PATH=""
    return 0
}

_clean_codex_daemon_releases_locked() {
    local root="$1"
    local releases_dir="$2"
    local releases_physical="$3"

    if ! _codex_daemon_resolve_keep "$root" "$releases_physical"; then
        debug_log "Codex daemon releases skipped: current or auto-update-version unreadable"
        return 0
    fi

    local -a candidates=()
    local entry open_rc open_unknown=false
    while IFS= read -r -d '' entry; do
        _codex_daemon_release_name_ok "${entry##*/}" || continue
        [[ "$_MOLE_CODEX_DAEMON_KEEP" != *"|${entry##*/}|"* ]] || continue
        codex_staging_physical_path "$entry" "$releases_dir" > /dev/null || continue
        mole_cleanup_targets_exist "$entry" || continue
        open_rc=0
        _codex_daemon_release_open_state "$entry" || open_rc=$?
        if mole_rc_signal "$open_rc"; then
            _mole_record_clean_cancellation "$open_rc"
            return "$open_rc"
        fi
        if [[ $open_rc -ne 1 ]]; then
            [[ $open_rc -eq 0 ]] || open_unknown=true
            debug_log "Codex daemon release kept (in use or unknown): $entry"
            continue
        fi
        candidates+=("$entry")
    done < <(command find -P "$releases_dir" -mindepth 1 -maxdepth 1 -type d -print0 2> /dev/null)
    # Without a complete lsof view (no sudo yet) nothing can be called idle;
    # say so instead of letting the preview look like there is nothing to do.
    if [[ "$open_unknown" == "true" ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex daemon old releases · skipped (open-file check unavailable)"
        note_activity
    fi
    [[ ${#candidates[@]} -gt 0 ]] || return 0

    _MOLE_CODEX_DAEMON_ROOT="$root"
    _MOLE_CODEX_DAEMON_RELEASES="$releases_dir"
    _MOLE_CODEX_DAEMON_RELEASES_PHYSICAL="$releases_physical"
    local clean_rc=0
    safe_clean_guarded _codex_daemon_release_delete_guard \
        "${candidates[@]}" "Codex daemon old releases" || clean_rc=$?
    if mole_rc_signal "$clean_rc"; then
        return "$clean_rc"
    fi
    [[ $clean_rc -eq 75 ]] && debug_log "Codex daemon releases stopped: ${_MOLE_CLEAN_GUARD_REASON:-guard refused}"
    return 0
}

clean_codex_daemon_releases() {
    local root="$HOME/.codex/packages/app-server-daemon"
    local releases_dir="$root/releases"
    [[ -d "$releases_dir" ]] || return 0

    local releases_physical=""
    if ! releases_physical=$(codex_staging_physical_path "$releases_dir" "$releases_dir"); then
        debug_log "Codex daemon releases skipped: unsafe releases root"
        return 0
    fi

    # Only the current release on disk is the common case; skip the lock and
    # lsof work when no other release directory exists.
    local entry release_count=0
    while IFS= read -r -d '' entry; do
        _codex_daemon_release_name_ok "${entry##*/}" && release_count=$((release_count + 1))
    done < <(command find -P "$releases_dir" -mindepth 1 -maxdepth 1 -type d -print0 2> /dev/null)
    [[ $release_count -gt 1 ]] || return 0

    if is_path_whitelisted "$releases_dir"; then
        if [[ "${DRY_RUN:-false}" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Codex daemon old releases · would skip (whitelist)"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Codex daemon old releases · skipped (whitelist)"
        fi
        note_activity
        return 0
    fi

    # Platforms without lockf or flock use an install.lock.d ownership
    # protocol instead; never guess at it.
    if [[ -e "$root/install.lock.d" || -L "$root/install.lock.d" ]]; then
        debug_log "Codex daemon releases skipped: install.lock.d present"
        return 0
    fi
    local lock_rc=0
    _codex_daemon_lock_acquire "$root/install.lock" || lock_rc=$?
    if mole_rc_signal "$lock_rc"; then
        _mole_record_clean_cancellation "$lock_rc"
        return "$lock_rc"
    fi
    if [[ $lock_rc -ne 0 ]]; then
        debug_log "Codex daemon releases skipped: install lock busy or unavailable ($lock_rc)"
        return 0
    fi
    local rc=0
    _clean_codex_daemon_releases_locked "$root" "$releases_dir" "$releases_physical" || rc=$?
    _codex_daemon_lock_release
    return "$rc"
}

# --- Codex Crashpad pending crash reports (#1490) -----------------------------
# Crash reports parked in Crashpad's pending queue are disposable diagnostics,
# and a wedged uploader can grow the queue pathologically (measured on a real
# install: 623,385 files, ~50 GiB). Candidates are stale DIRECT regular-file
# children of the exact pending directory only; the queue directory itself and
# every Crashpad sibling (new, completed, attachments, settings.dat) keep the
# blanket Application Support/Codex protection, and should_protect_path carves
# out exactly this one level and nothing deeper.

# Crashpad handlers name their database on the command line, so one argument
# probe covers the helper regardless of its binary name or a future app rename.
codex_crashpad_handler_process_state() {
    command -v pgrep > /dev/null 2>&1 || return 2
    local probe_status=0
    pgrep -f "Application Support/Codex/Crashpad" > /dev/null 2>&1 || probe_status=$?
    [[ $probe_status -eq 0 ]] && return 0
    [[ $probe_status -eq 1 ]] && return 1
    return 2
}

clean_codex_crashpad_pending() {
    local pending_root="$HOME/Library/Application Support/Codex/Crashpad/pending"
    [[ -d "$pending_root" ]] || return 0

    local physical_root=""
    if ! physical_root=$(codex_staging_physical_path "$pending_root" "$pending_root"); then
        debug_log "Codex Crashpad pending skipped: unsafe pending root"
        return 0
    fi

    # Age-bounded by design: a report Crashpad has not uploaded within the
    # orphan window is a stale backlog entry, while younger reports may still
    # be queued for a genuine upload and stay.
    local first_candidate=""
    first_candidate=$(command find -P "$physical_root" -mindepth 1 -maxdepth 1 -type f \
        -mtime +"$MOLE_ORPHAN_AGE_DAYS" -print 2> /dev/null | head -1) || true
    [[ -n "$first_candidate" ]] || return 0

    local display_name="Codex crash reports"
    local process_state=0
    codex_desktop_process_state || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Codex"
        fi
        return 0
    fi
    local handler_state=0
    codex_crashpad_handler_process_state || handler_state=$?
    if [[ $handler_state -ne 1 ]]; then
        if [[ $handler_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · skipped (crash handler state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Codex"
        fi
        return 0
    fi

    # One open-file probe over the queue before the loop: lsof +D walks the
    # whole tree, so a per-file probe on a six-figure backlog would multiply a
    # minutes-long scan. Path facts are re-bound per file below, and the
    # process question is re-asked periodically inside the loop.
    local open_file_state=0
    if codex_sparkle_staging_has_open_files "$physical_root"; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · skipped (reports in use)"
        note_activity
        return 0
    else
        open_file_state=$?
    fi
    if mole_rc_timeout_or_signal "$open_file_state"; then
        _mole_record_clean_cancellation "$open_file_state"
        return "$open_file_state"
    fi
    if [[ $open_file_state -eq 2 ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} ${display_name} · skipped (open-file check unavailable)"
        note_activity
        return 0
    fi

    local dry_run_mode=false
    [[ "${DRY_RUN:-false}" == "true" || "${MOLE_DRY_RUN:-0}" == "1" ]] && dry_run_mode=true

    local count=0 cleaned_kb=0 file_path file_size_kb size_rc remove_rc
    local guard_interval=1000 since_guard=0
    while IFS= read -r -d '' file_path; do
        # Re-bind the path facts at the sink: still a direct child of the
        # physical root, still a regular file, never a symlink.
        [[ "${file_path%/*}" == "$physical_root" ]] || continue
        [[ -f "$file_path" && ! -L "$file_path" ]] || continue

        if [[ $since_guard -ge $guard_interval ]]; then
            since_guard=0
            if ! mole_clean_process_guard codex_desktop_process_state "Codex started" ||
                ! mole_clean_process_guard codex_crashpad_handler_process_state "crash handler started"; then
                mole_report_guard_stop "$display_name" mole_defer_cleanup_family "Codex"
                break
            fi
        fi
        since_guard=$((since_guard + 1))

        size_rc=0
        file_size_kb=$(get_path_size_kb "$file_path") || size_rc=$?
        if [[ $size_rc -ne 0 ]]; then
            if [[ $size_rc -lt 128 ]]; then
                debug_log "Codex crash report sizing failed (rc=$size_rc), skipping: $file_path"
                continue
            fi
            _mole_record_clean_cancellation "$size_rc"
            return "$size_rc"
        fi
        remove_rc=1
        if [[ "$dry_run_mode" == "true" ]]; then
            if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                mole_record_user_sink_dry_run_target "$file_path" "$file_size_kb" 1 true || continue
            fi
            MOLE_DRY_RUN=1 safe_remove "$file_path" true "$file_size_kb" && remove_rc=0
        elif safe_remove "$file_path" true "$file_size_kb"; then
            remove_rc=0
        fi
        if [[ $remove_rc -eq 0 ]]; then
            count=$((count + 1))
            cleaned_kb=$((cleaned_kb + file_size_kb))
        fi
    done < <(command find -P "$physical_root" -mindepth 1 -maxdepth 1 -type f \
        -mtime +"$MOLE_ORPHAN_AGE_DAYS" -print0 2> /dev/null || true)

    if [[ $count -gt 0 ]]; then
        local cleaned_mb
        cleaned_mb=$(echo "$cleaned_kb" | awk '{printf "%.1f", $1/1024}' || echo "0.0")
        if [[ "$dry_run_mode" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Would clean $count stale Codex crash reports older than ${MOLE_ORPHAN_AGE_DAYS}d, about ${cleaned_mb}MB"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Cleaned $count stale Codex crash reports older than ${MOLE_ORPHAN_AGE_DAYS}d, about ${cleaned_mb}MB"
        fi
        note_activity
    fi
}

antigravity_or_gemini_running() {
    mole_pgrep_any \
        -x "Antigravity" \
        -f "/Antigravity.app/" \
        -x "gemini" \
        -f "antigravity-browser-profile"
}

chrome_devtools_mcp_running() {
    mole_pgrep_any -f "chrome-devtools-mcp"
}

is_codex_runtime_active() {
    local runtime_dir="$1"
    [[ -d "$runtime_dir" ]] || return 1
    [[ -f "$runtime_dir/runtime.json" ]] || return 1
    [[ -d "$runtime_dir/dependencies/node" || -d "$runtime_dir/dependencies/python" ]] || return 1
    return 0
}

is_codex_runtime_stale() {
    local runtime_dir="$1"
    [[ -d "$runtime_dir" ]] || return 1

    local runtime_name
    runtime_name="$(basename "$runtime_dir")"
    case "$runtime_name" in
        tmp* | temp* | *.tmp | incomplete* | *.incomplete | *-incomplete | partial* | *.partial)
            return 0
            ;;
    esac

    if [[ ! -e "$runtime_dir/runtime.json" && ! -e "$runtime_dir/dependencies" ]]; then
        return 0
    fi

    return 1
}

_codex_runtime_delete_guard_allows() {
    mole_clean_process_guard codex_runtime_process_state "Codex started" || return 1

    if is_codex_runtime_active "$_MOLE_CODEX_RUNTIME_GUARD_PATH" ||
        ! is_codex_runtime_stale "$_MOLE_CODEX_RUNTIME_GUARD_PATH"; then
        _MOLE_CLEAN_GUARD_REASON="runtime state changed"
        return 1
    fi
    return 0
}

_codex_runtime_safe_clean_guarded() {
    local runtime_dir="$1"
    local _MOLE_CODEX_RUNTIME_GUARD_PATH="$runtime_dir"
    local _MOLE_CLEAN_GUARD_REASON="Codex started"
    local guarded_rc=0

    if ! declare -f safe_clean_guarded > /dev/null 2>&1; then
        if ! _codex_runtime_delete_guard_allows; then
            guarded_rc=75
        else
            safe_clean "$runtime_dir" "Codex CLI runtimes"
            return $?
        fi
    else
        safe_clean_guarded \
            _codex_runtime_delete_guard_allows \
            "$runtime_dir" \
            "Codex CLI runtimes" || guarded_rc=$?
    fi

    if [[ $guarded_rc -eq 75 ]]; then
        if [[ "$_MOLE_CLEAN_GUARD_REASON" == "Codex started" ]]; then
            mole_defer_cleanup_family "Codex"
        else
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex runtimes · stopped (${_MOLE_CLEAN_GUARD_REASON})"
            note_activity
        fi
        return 1
    fi
    return "$guarded_rc"
}

clean_codex_runtimes() {
    local runtime_root="$HOME/.cache/codex-runtimes"
    [[ -d "$runtime_root" ]] || return 0

    if declare -f is_path_whitelisted > /dev/null 2>&1 && is_path_whitelisted "$runtime_root"; then
        if [[ "${DRY_RUN:-false}" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Codex runtimes · would skip (whitelist)"
            note_activity
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Codex runtimes · skipped (whitelist)"
        fi
        note_activity
        return 0
    fi

    local has_stale_runtime=false
    local runtime_dir
    while IFS= read -r -d '' runtime_dir; do
        if ! is_codex_runtime_active "$runtime_dir" &&
            is_codex_runtime_stale "$runtime_dir" &&
            mole_cleanup_targets_exist "$runtime_dir"; then
            has_stale_runtime=true
            break
        fi
    done < <(command find "$runtime_root" -mindepth 1 -maxdepth 1 -type d -print0 2> /dev/null)

    local process_state=0
    codex_runtime_process_state || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ "$has_stale_runtime" != "true" ]]; then
            return 0
        elif [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex runtimes · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Codex"
        fi
        return 0
    fi

    while IFS= read -r -d '' runtime_dir; do
        if declare -f is_path_whitelisted > /dev/null 2>&1 && is_path_whitelisted "$runtime_dir"; then
            if [[ "${DRY_RUN:-false}" == "true" ]]; then
                echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Codex runtimes · would skip (whitelist)"
                note_activity
            else
                echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Codex runtimes · skipped (whitelist)"
            fi
            note_activity
            continue
        fi

        if is_codex_runtime_active "$runtime_dir"; then
            debug_log "Codex runtime left for manual review: $runtime_dir"
            continue
        fi

        if is_codex_runtime_stale "$runtime_dir"; then
            local cleanup_rc=0
            _codex_runtime_safe_clean_guarded "$runtime_dir" || cleanup_rc=$?
            if mole_rc_timeout_or_signal "$cleanup_rc"; then
                _mole_record_clean_cancellation "$cleanup_rc"
                return "$cleanup_rc"
            elif [[ $cleanup_rc -ne 0 ]]; then
                break
            fi
        else
            debug_log "Codex runtime left for manual review: $runtime_dir"
        fi
    done < <(command find "$runtime_root" -mindepth 1 -maxdepth 1 -type d -print0 2> /dev/null)

    # A successful safe_clean may still keep a protected or unwritable target.
    # Measure after cleanup so the review includes every actual survivor.
    [[ -n "$(command find "$runtime_root" -mindepth 1 -maxdepth 1 -print -quit 2> /dev/null)" ]] || return 0
    local review_size=""
    if [[ "${DRY_RUN:-false}" != "true" && "${MOLE_DRY_RUN:-0}" != "1" ]]; then
        local review_kb=0 size_rc=0
        review_kb=$(get_path_size_kb "$runtime_root" 2> /dev/null) || size_rc=$?
        # The row is advisory and never deletes: a timed-out or failed size
        # drops only the size, while a signal still stops the run.
        if [[ $size_rc -ge 128 ]]; then
            _mole_record_clean_cancellation "$size_rc"
            return "$size_rc"
        fi
        if [[ $size_rc -eq 0 && "$review_kb" =~ ^[0-9]+$ ]]; then
            review_size=" ($(bytes_to_human "$((review_kb * 1024))"))"
        fi
    fi
    # A preview cannot establish which removals will succeed, so omit its size.
    echo -e "  ${GRAY}${ICON_REVIEW}${NC} Codex runtimes · manual review${review_size}"
    note_activity
}

# Codex CLI and Desktop share state under ~/.codex. Keep it out of default
# cleanup so app indexes, sessions, credentials, and local thread state survive.
clean_codex_cli() {
    local codex_root="$HOME/.codex"
    [[ -d "$codex_root" ]] || return 0

    debug_log "Codex CLI state left intact by default: $codex_root"
}

_MOLE_CODEX_MARKETPLACE_STAGING_ROOT=""

_codex_marketplace_staging_entry_is_still_stale() {
    local staging_root="$_MOLE_CODEX_MARKETPLACE_STAGING_ROOT"
    local stale_entry="$1"
    [[ -n "$staging_root" && -n "$stale_entry" ]] || return 1
    [[ "${stale_entry%/*}" == "$staging_root" ]] || return 1
    [[ -d "$stale_entry" && ! -L "$stale_entry" ]] || return 1

    local physical_before=""
    local physical_after=""
    physical_before=$(codex_staging_physical_path "$stale_entry" "$staging_root") || return 1

    if [[ -z "$(command find -P "$stale_entry" -maxdepth 0 -type d \
        -mtime +"$MOLE_ORPHAN_AGE_DAYS" 2> /dev/null)" ]]; then
        return 1
    fi

    physical_after=$(codex_staging_physical_path "$stale_entry" "$staging_root") || return 1
    [[ "$physical_before" == "$physical_after" ]] || return 1
    return 0
}

# Called by safe_clean_guarded with each entry right before its removal. An
# entry that changed is skipped alone; an unknown or live Codex stops the batch.
# The open-file probe covers only the entry being removed: the whole root was
# probed once before the batch, and a fresh write elsewhere does not touch it.
_codex_marketplace_staging_delete_guard_allows() {
    local stale_entry="$1"
    if ! _codex_marketplace_staging_entry_is_still_stale "$stale_entry"; then
        _MOLE_SAFE_CLEAN_SKIP_PATH="$stale_entry"
        return 1
    fi
    mole_clean_process_guard codex_runtime_process_state "Codex started" || return 1
    if codex_sparkle_staging_has_open_files "$stale_entry"; then
        _MOLE_CLEAN_GUARD_REASON="open files"
        return 1
    else
        local open_file_state=$?
        if mole_rc_timeout_or_signal "$open_file_state"; then
            _mole_record_clean_cancellation "$open_file_state"
            _MOLE_CLEAN_GUARD_REASON="open-file check unavailable"
            return 1
        fi
        if [[ "$open_file_state" -eq 2 ]]; then
            _MOLE_CLEAN_GUARD_REASON="open-file check unavailable"
            return 1
        fi
    fi
    if ! _codex_marketplace_staging_entry_is_still_stale "$stale_entry"; then
        _MOLE_SAFE_CLEAN_SKIP_PATH="$stale_entry"
        return 1
    fi
    return 0
}

_codex_marketplace_staging_safe_clean_guarded() {
    local staging_root="$1"
    shift
    _MOLE_CODEX_MARKETPLACE_STAGING_ROOT="$staging_root"
    local _MOLE_CLEAN_GUARD_REASON="staging entry changed"

    # No engine-absent fallback here on purpose: a second, degraded copy of the
    # delete guard is a place the guarded and unguarded verdicts can disagree,
    # and the audit in `tests/clean_core.bats` caps how many of those exist.
    # Standalone callers provide `safe_clean_guarded` instead.
    local guarded_rc=0
    safe_clean_guarded _codex_marketplace_staging_delete_guard_allows \
        "$@" || guarded_rc=$?
    return "$guarded_rc"
}

# Abandoned Codex marketplace staging leftovers (#1389). Completes marketplaces
# such as openai-bundled and configured marketplace dirs are never candidates;
# only exact staging prefixes under fixed roots, aged by MOLE_ORPHAN_AGE_DAYS.
# marketplace-backup-* stays out of scope until recovery semantics are clear.
clean_codex_marketplace_staging() {
    local tmp_root="$HOME/.codex/.tmp"
    [[ -d "$tmp_root" ]] || return 0

    local -a staging_roots=(
        "$tmp_root/bundled-marketplaces"
        "$tmp_root/marketplaces/.staging"
    )
    local -a staging_prefixes=(
        "openai-bundled.staging-"
        "marketplace-upgrade-"
        "marketplace-add-"
    )

    local -a stale_entries=()
    local -a stale_roots=()
    local staging_root prefix stale_entry
    for staging_root in "${staging_roots[@]}"; do
        [[ -d "$staging_root" ]] || continue
        if ! codex_staging_physical_path "$staging_root" "$staging_root" > /dev/null; then
            debug_log "Codex marketplace staging skipped: unsafe root $staging_root"
            continue
        fi
        while IFS= read -r -d '' stale_entry; do
            local base
            base=$(basename "$stale_entry")
            local matched=false
            for prefix in "${staging_prefixes[@]}"; do
                case "$base" in
                    "$prefix"*)
                        matched=true
                        break
                        ;;
                esac
            done
            [[ "$matched" == "true" ]] || continue
            if ! codex_staging_physical_path "$stale_entry" "$staging_root" > /dev/null; then
                continue
            fi
            if ! mole_cleanup_targets_exist "$stale_entry"; then
                continue
            fi
            if [[ -n "$(command find -P "$stale_entry" -maxdepth 0 -type d \
                -mtime +"$MOLE_ORPHAN_AGE_DAYS" 2> /dev/null)" ]]; then
                stale_entries+=("$stale_entry")
                stale_roots+=("$staging_root")
            fi
        done < <(command find -P "$staging_root" -mindepth 1 -maxdepth 1 -type d -print0 2> /dev/null)
    done
    [[ ${#stale_entries[@]} -gt 0 ]] || return 0

    if is_path_whitelisted "$tmp_root" || is_path_whitelisted "$HOME/.codex"; then
        if [[ "${DRY_RUN:-false}" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Codex marketplace staging · would skip (whitelist)"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Codex marketplace staging · skipped (whitelist)"
        fi
        note_activity
        return 0
    fi

    local process_state=0
    codex_runtime_process_state || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex marketplace staging · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Codex"
        fi
        return 0
    fi

    # One open-file probe per root and one cleanup row per root: a Codex that
    # left a hundred upgrade folders must not print a hundred rows or probe
    # the whole root once per folder (#1742).
    local -a root_entries=()
    local idx open_file_state guarded_rc
    for staging_root in "${staging_roots[@]}"; do
        root_entries=()
        idx=0
        for stale_entry in "${stale_entries[@]}"; do
            if [[ "${stale_roots[$idx]}" == "$staging_root" ]] && ! is_path_whitelisted "$stale_entry"; then
                root_entries+=("$stale_entry")
            fi
            idx=$((idx + 1))
        done
        [[ ${#root_entries[@]} -gt 0 ]] || continue

        open_file_state=0
        if codex_sparkle_staging_has_open_files "$staging_root"; then
            mole_defer_cleanup_family "Codex"
            return 0
        else
            open_file_state=$?
        fi
        if mole_rc_timeout_or_signal "$open_file_state"; then
            _mole_record_clean_cancellation "$open_file_state"
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex marketplace staging · skipped (open-file check unavailable)"
            note_activity
            return 0
        fi
        if [[ "$open_file_state" -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex marketplace staging · skipped (open-file check unavailable)"
            note_activity
            return 0
        fi

        guarded_rc=0
        _codex_marketplace_staging_safe_clean_guarded \
            "$staging_root" "${root_entries[@]}" \
            "Codex marketplace staging" || guarded_rc=$?
        if [[ $guarded_rc -eq 75 ]]; then
            case "${_MOLE_CLEAN_GUARD_REASON:-}" in
                "process state unknown" | "open-file check unavailable")
                    echo -e "  ${GRAY}${ICON_WARNING}${NC} Codex marketplace staging · stopped (${_MOLE_CLEAN_GUARD_REASON})"
                    note_activity
                    ;;
                "staging entry changed")
                    debug_log "Codex marketplace staging changed before cleanup: $staging_root"
                    ;;
                *) mole_defer_cleanup_family "Codex" ;;
            esac
            return 0
        fi
    done
}

# Shared Chromium Default profile caches that are safe to regenerate.
clean_chromium_default_caches() {
    local profile_root="$1"
    local label="$2"
    local running_probe="${3:-}"
    local family="${4:-$label}"

    [[ -d "$profile_root" ]] || return 0

    if [[ -z "$running_probe" ]]; then
        safe_clean "$profile_root/Default/Cache"/* "$label browser cache"
        safe_clean "$profile_root/Default/Code Cache"/* "$label code cache"
        safe_clean "$profile_root/Default/GPUCache"/* "$label GPU cache"
        safe_clean "$profile_root/Default/DawnGraphiteCache"/* "$label Dawn cache"
        safe_clean "$profile_root/Default/DawnWebGPUCache"/* "$label WebGPU cache"
        return 0
    fi

    _dev_safe_clean_process_guarded "$running_probe" "$family" "$label browser cache" \
        "$profile_root/Default/Cache"/* "$label browser cache" || return 1
    _dev_safe_clean_process_guarded "$running_probe" "$family" "$label code cache" \
        "$profile_root/Default/Code Cache"/* "$label code cache" || return 1
    _dev_safe_clean_process_guarded "$running_probe" "$family" "$label GPU cache" \
        "$profile_root/Default/GPUCache"/* "$label GPU cache" || return 1
    _dev_safe_clean_process_guarded "$running_probe" "$family" "$label Dawn cache" \
        "$profile_root/Default/DawnGraphiteCache"/* "$label Dawn cache" || return 1
    _dev_safe_clean_process_guarded "$running_probe" "$family" "$label WebGPU cache" \
        "$profile_root/Default/DawnWebGPUCache"/* "$label WebGPU cache" || return 1
}

# Antigravity (Gemini) keeps a full Chromium profile under
# ~/.gemini/antigravity-browser-profile. Clean its regenerable browser
# caches, mirroring the Antigravity Electron cache cleanup in clean_dev_misc.
clean_antigravity_caches() {
    local ag_profile="$HOME/.gemini/antigravity-browser-profile"
    [[ -d "$ag_profile" ]] || return 0

    mole_cleanup_targets_exist \
        "$ag_profile/Default/Cache"/* \
        "$ag_profile/Default/Code Cache"/* \
        "$ag_profile/Default/GPUCache"/* \
        "$ag_profile/Default/DawnGraphiteCache"/* \
        "$ag_profile/Default/DawnWebGPUCache"/* \
        "$ag_profile/GraphiteDawnCache"/* \
        "$ag_profile/component_crx_cache"/* \
        "$ag_profile/extensions_crx_cache"/* \
        "$ag_profile/Default/Service Worker/CacheStorage"/* || return 0

    local process_state=0
    antigravity_or_gemini_running || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Antigravity/Gemini caches · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Antigravity/Gemini"
        fi
        return 0
    fi

    clean_chromium_default_caches \
        "$ag_profile" \
        "Antigravity" \
        antigravity_or_gemini_running \
        "Antigravity/Gemini" || return 0
    _dev_safe_clean_process_guarded antigravity_or_gemini_running "Antigravity/Gemini" \
        "Antigravity Graphite cache" "$ag_profile/GraphiteDawnCache"/* "Antigravity Graphite cache" || return 0
    _dev_safe_clean_process_guarded antigravity_or_gemini_running "Antigravity/Gemini" \
        "Antigravity component cache" "$ag_profile/component_crx_cache"/* "Antigravity component cache" || return 0
    _dev_safe_clean_process_guarded antigravity_or_gemini_running "Antigravity/Gemini" \
        "Antigravity extension cache" "$ag_profile/extensions_crx_cache"/* "Antigravity extension cache" || return 0
    _dev_clean_service_worker_process_guarded \
        antigravity_or_gemini_running \
        "Antigravity/Gemini" \
        "Antigravity Service Worker" \
        "Antigravity" \
        "$ag_profile/Default/Service Worker/CacheStorage" || return 0
    # Never clean ~/.gemini/tmp: despite the name it stores gemini-cli
    # conversation checkpoints and prompt history (AI chat state, not temp).
}

t3code_desktop_process_state() {
    mole_pgrep_any -f "/T3 Code[^/]*[.]app/"
}

# T3 Code embeds a browser for previews, one Chromium partition per browser profile.
# Measured on T3 Code 0.1.6: these leaves held 120 MiB in the current profile
# and 937 MiB in the Alpha profile that earlier builds left behind. Cookies,
# Local Storage, IndexedDB, Service Worker data and every other sibling can hold
# sign-ins or site state, and ~/.t3 holds thread history and credentials, so all
# of them are deliberate non-targets. The app's own profile cache stays too.
clean_t3code_desktop_caches() {
    local support_root="$HOME/Library/Application Support"
    local -a profiles=(
        "$support_root/t3code-v2"
        "$support_root/T3 Code (Alpha)"
    )
    local -a leaves=("Cache" "Code Cache")
    local -a physical_leaves=()
    local profile partition leaf physical_leaf
    for profile in "${profiles[@]}"; do
        [[ -d "$profile/Partitions" ]] || continue
        for partition in "$profile/Partitions"/t3code-preview-*; do
            for leaf in "${leaves[@]}"; do
                physical_leaf=""
                if physical_leaf=$(codex_staging_physical_path "$partition/$leaf" "$profile" any); then
                    if mole_cleanup_targets_exist "$physical_leaf"/*; then
                        physical_leaves+=("$physical_leaf")
                    fi
                else
                    debug_log "T3 Code cache leaf skipped: $partition/$leaf"
                fi
            done
        done
    done
    [[ ${#physical_leaves[@]} -gt 0 ]] || return 0

    local process_state=0
    t3code_desktop_process_state || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} T3 Code caches · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "T3 Code"
        fi
        return 0
    fi

    # List each folder's contents only now, right before the guarded sink, as
    # the Codex cleanup does, so discovery never hands the sink a stale listing.
    local -a targets=()
    for physical_leaf in "${physical_leaves[@]}"; do
        targets+=("$physical_leaf"/*)
    done

    _dev_safe_clean_process_guarded t3code_desktop_process_state "T3 Code" \
        "T3 Code caches" "${targets[@]}" "T3 Code caches" || return 0
}

clean_chrome_devtools_mcp_caches() {
    local mcp_profile="$HOME/.cache/chrome-devtools-mcp/chrome-profile"
    [[ -d "$mcp_profile" ]] || return 0

    mole_cleanup_targets_exist \
        "$mcp_profile/Default/Cache"/* \
        "$mcp_profile/Default/Code Cache"/* \
        "$mcp_profile/Default/GPUCache"/* \
        "$mcp_profile/Default/DawnGraphiteCache"/* \
        "$mcp_profile/Default/DawnWebGPUCache"/* \
        "$mcp_profile/Default/DawnCache"/* \
        "$mcp_profile/Default/GrShaderCache"/* \
        "$mcp_profile/Default/GraphiteDawnCache"/* \
        "$mcp_profile/GraphiteDawnCache"/* \
        "$mcp_profile/component_crx_cache"/* \
        "$mcp_profile/extensions_crx_cache"/* \
        "$mcp_profile/Default/Service Worker/CacheStorage"/* || return 0

    local process_state=0
    chrome_devtools_mcp_running || process_state=$?
    if [[ $process_state -ne 1 ]]; then
        if [[ $process_state -eq 2 ]]; then
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Chrome DevTools MCP caches · skipped (process state unknown)"
            note_activity
        else
            mole_defer_cleanup_family "Chrome DevTools MCP"
        fi
        return 0
    fi

    clean_chromium_default_caches \
        "$mcp_profile" \
        "Chrome DevTools MCP" \
        chrome_devtools_mcp_running \
        "Chrome DevTools MCP" || return 0
    _dev_safe_clean_process_guarded chrome_devtools_mcp_running "Chrome DevTools MCP" \
        "Chrome DevTools MCP Dawn cache" "$mcp_profile/Default/DawnCache"/* "Chrome DevTools MCP Dawn cache" || return 0
    _dev_safe_clean_process_guarded chrome_devtools_mcp_running "Chrome DevTools MCP" \
        "Chrome DevTools MCP shader cache" "$mcp_profile/Default/GrShaderCache"/* "Chrome DevTools MCP shader cache" || return 0
    _dev_safe_clean_process_guarded chrome_devtools_mcp_running "Chrome DevTools MCP" \
        "Chrome DevTools MCP Graphite cache" "$mcp_profile/Default/GraphiteDawnCache"/* \
        "$mcp_profile/GraphiteDawnCache"/* "Chrome DevTools MCP Graphite cache" || return 0
    _dev_safe_clean_process_guarded chrome_devtools_mcp_running "Chrome DevTools MCP" \
        "Chrome DevTools MCP component cache" "$mcp_profile/component_crx_cache"/* "Chrome DevTools MCP component cache" || return 0
    _dev_safe_clean_process_guarded chrome_devtools_mcp_running "Chrome DevTools MCP" \
        "Chrome DevTools MCP extension cache" "$mcp_profile/extensions_crx_cache"/* "Chrome DevTools MCP extension cache" || return 0

    if declare -f clean_service_worker_cache > /dev/null 2>&1; then
        _dev_clean_service_worker_process_guarded \
            chrome_devtools_mcp_running \
            "Chrome DevTools MCP" \
            "Chrome DevTools MCP Service Worker" \
            "Chrome DevTools MCP" \
            "$mcp_profile/Default/Service Worker/CacheStorage" || return 0
    fi
}

# Playwright MCP (@playwright/mcp) keeps one persistent Chromium profile per
# client under ~/Library/Caches/ms-playwright-mcp/mcp-<browser>-<hash>, so
# cookies and sign-ins survive between sessions. should_protect_path keeps
# every profile and lets only its Default cache leaves through; this cleans
# those leaves. Measured with Chrome 148 on four idle profiles: 737 MB of
# HTTP and code cache. Several MCP clients can each run a Chrome on their own
# profile at once, so a busy profile is left out instead of deferring all of
# them: a Chrome started with that --user-data-dir, or a SingletonLock naming
# a live pid, keeps it. The idle ones share one row and one guard, which asks
# again right before each delete, only for the profile that owns the entry:
# asking for every profile made the probes grow with entries times profiles.
_MOLE_PLAYWRIGHT_MCP_PROFILES=()

_playwright_mcp_profile_state() {
    local profile="$1"
    app_support_dir_in_use "$profile" && return 0
    local escaped=""
    escaped=$(_mole_regex_escape "$profile") || return 2
    mole_pgrep_any -f "user-data-dir=${escaped}( |\$)"
}

playwright_mcp_profiles_process_state() {
    [[ ${#_MOLE_PLAYWRIGHT_MCP_PROFILES[@]} -gt 0 ]] || return 2
    local item="${_MOLE_DEV_GUARDED_PATH:-}"
    if [[ -n "$item" ]]; then
        local mcp_root="$HOME/Library/Caches/ms-playwright-mcp"
        local leaf_dir="${item%/*}"
        local default_dir="${leaf_dir%/*}"
        [[ -d "$mcp_root" && ! -L "$mcp_root" && -d "$leaf_dir" && ! -L "$leaf_dir" ]] || return 2
        codex_staging_physical_path "$default_dir" "$mcp_root" any > /dev/null || return 2
        local owner="${default_dir%/*}" candidate
        for candidate in "${_MOLE_PLAYWRIGHT_MCP_PROFILES[@]}"; do
            [[ "$candidate" == "$owner" ]] || continue
            _playwright_mcp_profile_state "$owner"
            return
        done
        return 2
    fi
    local profile state aggregate=1
    for profile in "${_MOLE_PLAYWRIGHT_MCP_PROFILES[@]}"; do
        state=0
        _playwright_mcp_profile_state "$profile" || state=$?
        [[ $state -ne 0 ]] || return 0
        [[ $state -eq 1 ]] || aggregate=2
    done
    return "$aggregate"
}

clean_playwright_mcp_caches() {
    local mcp_root="$HOME/Library/Caches/ms-playwright-mcp"
    [[ -d "$mcp_root" && ! -L "$mcp_root" ]] || return 0

    local -a leaves=("Cache" "Code Cache" "GPUCache" "DawnGraphiteCache" "DawnWebGPUCache")
    local -a idle_profiles=()
    local profile leaf linked state busy=false unknown=false
    for profile in "$mcp_root"/mcp-*; do
        [[ -d "$profile" && ! -L "$profile" ]] || continue
        # Refuse a profile whose path or Default folder is a link, and any
        # linked cache leaf, so the sweep never follows one out of the root.
        if ! codex_staging_physical_path "$profile/Default" "$mcp_root" any > /dev/null; then
            debug_log "Playwright MCP profile skipped: $profile"
            continue
        fi
        linked=false
        for leaf in "${leaves[@]}"; do
            [[ -L "$profile/Default/$leaf" ]] && linked=true
        done
        if [[ "$linked" == "true" ]]; then
            debug_log "Playwright MCP profile skipped, linked cache leaf: $profile"
            continue
        fi
        mole_cleanup_targets_exist \
            "$profile/Default/Cache"/* \
            "$profile/Default/Code Cache"/* \
            "$profile/Default/GPUCache"/* \
            "$profile/Default/DawnGraphiteCache"/* \
            "$profile/Default/DawnWebGPUCache"/* || continue

        state=0
        _playwright_mcp_profile_state "$profile" || state=$?
        case "$state" in
            1) idle_profiles+=("$profile") ;;
            0)
                busy=true
                debug_log "Playwright MCP profile in use, kept: $profile"
                ;;
            *) unknown=true ;;
        esac
    done

    [[ "$busy" == "true" ]] && mole_defer_cleanup_family "Playwright MCP"
    if [[ "$unknown" == "true" ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Playwright MCP caches · skipped (process state unknown)"
        note_activity
    fi
    [[ ${#idle_profiles[@]} -gt 0 ]] || return 0

    # List the leaves' contents only now, right before the guarded sink.
    local -a targets=()
    for profile in "${idle_profiles[@]}"; do
        for leaf in "${leaves[@]}"; do
            if mole_cleanup_targets_exist "$profile/Default/$leaf"/*; then
                targets+=("$profile/Default/$leaf"/*)
            fi
        done
    done
    [[ ${#targets[@]} -gt 0 ]] || return 0

    local -a _MOLE_PLAYWRIGHT_MCP_PROFILES=("${idle_profiles[@]}")
    local rc=0
    _dev_safe_clean_process_guarded playwright_mcp_profiles_process_state "Playwright MCP" \
        "Playwright MCP caches" "${targets[@]}" "Playwright MCP cache" || rc=$?
    [[ $rc -le 1 ]] || return "$rc"
}

# agent-browser (vercel-labs/agent-browser) downloads a full Chrome for Testing
# build on each `agent-browser install` into ~/.agent-browser/browsers and never
# removes the previous ones, about 360 MB each (#1748). It launches the chrome-*
# folder that sorts last by name among those holding a Chrome binary
# (`find_installed_chrome`), byte order rather than version order, so that
# folder stays. So does any folder without a binary (an install still
# extracting), one written within a day, and one named in
# ~/.agent-browser/config.json or AGENT_BROWSER_EXECUTABLE_PATH. A project-level
# agent-browser.json is not visible here; a build it pins downloads again from
# Chrome for Testing. Config, sessions and profiles under ~/.agent-browser are
# never targets, and nothing moves while a Chrome from this folder runs.
_MOLE_AGENT_BROWSER_TARGETS=()
_MOLE_AGENT_BROWSER_GUARD_ROOT=""

agent_browser_chrome_process_state() {
    mole_pgrep_any -f "/.agent-browser/browsers/"
}

_agent_browser_has_chrome() {
    local dir="$1"
    local app="Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"
    [[ -e "$dir/$app" || -e "$dir/chrome-mac-arm64/$app" || -e "$dir/chrome-mac-x64/$app" ]]
}

# Physical path of a pinned Chrome executable: follow every symlink hop with
# plain readlink (readlink -f needs macOS 12.3) and resolve the directory with
# cd -P, so a pin like ~/bin/chrome that leads into browsers/chrome-120.x still
# names that build. Fails for a dangling or looping link.
_agent_browser_physical_path() {
    local path="$1" target="" dir="" hops=0
    while [[ -L "$path" ]]; do
        [[ $hops -lt 32 ]] || return 1
        target=$(/usr/bin/readlink "$path" 2> /dev/null) || return 1
        [[ "$target" == /* ]] || target="${path%/*}/$target"
        path="$target"
        hops=$((hops + 1))
    done
    dir=$(cd -P "${path%/*}" 2> /dev/null && pwd -P) || return 1
    printf '%s/%s\n' "$dir" "${path##*/}"
}

_plan_agent_browser_chrome_targets() {
    local root="$1"
    _MOLE_AGENT_BROWSER_TARGETS=()
    [[ -d "$root" && ! -L "$root" && ! -L "${root%/*}" ]] || return 0

    local scan_file=""
    scan_file=$(create_temp_file) || return 1
    local scan_rc=0
    run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" find "$root" -mindepth 1 -maxdepth 1 \
        -name 'chrome-*' -print0 < /dev/null > "$scan_file" 2> /dev/null || scan_rc=$?
    local -a names=()
    local entry name
    if [[ $scan_rc -eq 0 ]]; then
        while IFS= read -r -d '' entry; do
            name="${entry##*/}"
            if [[ "$name" == *$'\n'* ]]; then
                scan_rc=1
                break
            fi
            names+=("$name")
        done < "$scan_file"
    fi
    rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    [[ $scan_rc -eq 0 ]] || return "$scan_rc"
    [[ ${#names[@]} -gt 1 ]] || return 0

    local selected=""
    while IFS= read -r name; do
        if _agent_browser_has_chrome "$root/$name"; then
            selected="$name"
            break
        fi
    done < <(printf '%s\n' "${names[@]}" | LC_ALL=C sort -r)
    [[ -n "$selected" ]] || return 0

    local config="${root%/*}/config.json"
    local config_text=""
    if [[ -e "$config" || -L "$config" ]]; then
        local read_rc=0
        config_text=$(run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" cat -- "$config" < /dev/null 2> /dev/null) || read_rc=$?
        [[ $read_rc -eq 0 ]] || return "$read_rc"
    fi
    local pinned="${AGENT_BROWSER_EXECUTABLE_PATH:-}"
    # Text naming a build is not the only way to pin one: the env var or a
    # config path may reach it through a symlink. Resolve every absolute path
    # the pin sources hold and keep any build one of them lands in.
    local -a pinned_physical=()
    local pin_source pin_resolved
    while IFS= read -r pin_source; do
        [[ "$pin_source" == /* ]] || continue
        pin_resolved=$(_agent_browser_physical_path "$pin_source") || continue
        pinned_physical+=("$pin_resolved")
    done < <(
        printf '%s\n' "$pinned"
        printf '%s' "$config_text" | LC_ALL=C grep -oE '"/[^"]+"' | LC_ALL=C tr -d '"' || true
    )

    local dir recent pin_hit
    for name in "${names[@]}"; do
        [[ "$name" != "$selected" ]] || continue
        [[ "$name" =~ ^chrome-[0-9]+(\.[0-9]+)+$ ]] || continue
        dir="$root/$name"
        [[ -d "$dir" && ! -L "$dir" ]] || continue
        _agent_browser_has_chrome "$dir" || continue
        [[ "$config_text" != *"$name"* ]] || continue
        [[ -z "$pinned" || "$pinned" != *"/$name/"* ]] || continue
        pin_hit=false
        for pin_resolved in ${pinned_physical[@]+"${pinned_physical[@]}"}; do
            [[ "$pin_resolved/" != *"/$name/"* ]] || pin_hit=true
        done
        [[ "$pin_hit" == false ]] || continue
        recent=""
        local age_rc=0
        recent=$(run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" find "$dir" -maxdepth 0 -mtime -1 -print < /dev/null 2> /dev/null) || age_rc=$?
        [[ $age_rc -eq 0 ]] || return "$age_rc"
        [[ -z "$recent" ]] || continue
        _MOLE_AGENT_BROWSER_TARGETS+=("$dir")
    done
    return 0
}

_agent_browser_delete_guard_allows() {
    local target="${1:-}"
    mole_clean_process_guard agent_browser_chrome_process_state "agent-browser started" || return 1

    local plan_rc=0
    _plan_agent_browser_chrome_targets "$_MOLE_AGENT_BROWSER_GUARD_ROOT" || plan_rc=$?
    if [[ $plan_rc -ne 0 ]]; then
        _MOLE_CLEAN_GUARD_REASON="inventory unknown"
        mole_rc_signal "$plan_rc" && return "$plan_rc"
        return 1
    fi
    local planned
    for planned in ${_MOLE_AGENT_BROWSER_TARGETS[@]+"${_MOLE_AGENT_BROWSER_TARGETS[@]}"}; do
        [[ "$planned" != "$target" ]] || return 0
    done
    _MOLE_CLEAN_GUARD_REASON="retention changed"
    return 1
}

clean_agent_browser_old_chrome() {
    local root="$HOME/.agent-browser/browsers"
    [[ -d "$root" ]] || return 0
    local label="agent-browser old Chrome"

    local plan_rc=0
    _plan_agent_browser_chrome_targets "$root" || plan_rc=$?
    if [[ $plan_rc -ne 0 ]]; then
        mole_rc_signal "$plan_rc" && return "$plan_rc"
        debug_log "$label kept: inventory unknown"
        return 0
    fi
    [[ ${#_MOLE_AGENT_BROWSER_TARGETS[@]} -gt 0 ]] || return 0
    local -a targets=("${_MOLE_AGENT_BROWSER_TARGETS[@]}")

    _MOLE_AGENT_BROWSER_GUARD_ROOT="$root"
    local _MOLE_CLEAN_GUARD_REASON="agent-browser started"
    local guarded_rc=0
    safe_clean_guarded _agent_browser_delete_guard_allows \
        "${targets[@]}" "$label" || guarded_rc=$?

    if [[ $guarded_rc -eq 75 ]]; then
        # Only a running or unknown process is a "skipped while active" family;
        # a plan that changed or could not be re-read says so on its own row.
        case "$_MOLE_CLEAN_GUARD_REASON" in
            "agent-browser started" | "process state unknown")
                mole_report_guard_stop "$label" mole_defer_cleanup_family "agent-browser"
                ;;
            *)
                echo -e "  ${GRAY}${ICON_WARNING}${NC} ${label} · stopped (${_MOLE_CLEAN_GUARD_REASON})"
                note_activity
                ;;
        esac
        return 0
    fi
    return "$guarded_rc"
}

# Misc dev tool caches.
clean_dev_misc() {
    safe_clean ~/Library/Caches/com.unity3d.*/* "Unity cache"
    safe_clean ~/Library/Caches/com.mongodb.compass/* "MongoDB Compass cache"
    safe_clean ~/Library/Caches/com.github.GitHubDesktop/* "GitHub Desktop cache"
    safe_clean ~/Library/Caches/SentryCrash/* "Sentry crash reports"
    safe_clean ~/Library/Caches/KSCrash/* "KSCrash reports"
    safe_clean ~/Library/Caches/com.crashlytics.data/* "Crashlytics data"
    if [[ -d ~/Library/Application\ Support/Antigravity ]]; then
        mole_safe_clean_app_cache "Antigravity" \
            ~/Library/Application\ Support/Antigravity/Cache/* \
            ~/Library/Application\ Support/Antigravity/Code\ Cache/* \
            ~/Library/Application\ Support/Antigravity/GPUCache/* \
            ~/Library/Application\ Support/Antigravity/DawnGraphiteCache/* \
            ~/Library/Application\ Support/Antigravity/DawnWebGPUCache/* \
            "Antigravity cache"
    fi
    # Antigravity browser profile caches (~/.gemini)
    clean_antigravity_caches
    # agent-browser's superseded Chrome for Testing builds (#1748)
    clean_agent_browser_old_chrome
    # Filo (Electron)
    if [[ -d ~/Library/Application\ Support/Filo ]]; then
        mole_safe_clean_app_cache "Filo" \
            ~/Library/Application\ Support/Filo/production/Cache/* \
            ~/Library/Application\ Support/Filo/production/Code\ Cache/* \
            ~/Library/Application\ Support/Filo/production/GPUCache/* \
            ~/Library/Application\ Support/Filo/production/DawnGraphiteCache/* \
            ~/Library/Application\ Support/Filo/production/DawnWebGPUCache/* \
            "Filo cache"
    fi
    # Claude (Electron)
    if [[ -d ~/Library/Application\ Support/Claude ]]; then
        local -a claude_cache_targets=(
            ~/Library/Application\ Support/Claude/Cache/*
            ~/Library/Application\ Support/Claude/Code\ Cache/*
            ~/Library/Application\ Support/Claude/GPUCache/*
            ~/Library/Application\ Support/Claude/DawnGraphiteCache/*
            ~/Library/Application\ Support/Claude/DawnWebGPUCache/*
            ~/Library/Application\ Support/Claude/sentry/*
            "Claude cache"
        )
        if [[ -z "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]]; then
            mole_safe_clean_app_cache "Claude" "${claude_cache_targets[@]}"
        elif _mole_claude_desktop_can_clean; then
            local _MOLE_NAMED_APP_CACHE_PATTERN=Claude claude_cache_rc=0
            _dev_safe_clean_process_guarded _claude_electron_cache_running "Claude" "Claude cache" \
                "${claude_cache_targets[@]}" || claude_cache_rc=$?
            [[ $claude_cache_rc -le 1 ]] || return "$claude_cache_rc"
        fi
    fi
    # Qoder (VS Code fork, Electron)
    if [[ -d ~/Library/Application\ Support/Qoder ]]; then
        mole_safe_clean_app_cache "Qoder" \
            ~/Library/Application\ Support/Qoder/Cache/* \
            ~/Library/Application\ Support/Qoder/CachedData/* \
            ~/Library/Application\ Support/Qoder/CachedExtensionVSIXs/* \
            ~/Library/Application\ Support/Qoder/Code\ Cache/* \
            ~/Library/Application\ Support/Qoder/GPUCache/* \
            ~/Library/Application\ Support/Qoder/DawnGraphiteCache/* \
            ~/Library/Application\ Support/Qoder/DawnWebGPUCache/* \
            ~/Library/Application\ Support/Qoder/logs/* \
            "Qoder cache"
    fi
    # Prisma ORM engine binaries cache
    safe_clean ~/.cache/prisma/* "Prisma cache"
    # OpenCode AI tool cache
    safe_clean ~/.cache/opencode/* "OpenCode cache"
    # OpenCode snapshots back restore/revert, while diagnostic JSONL logs can
    # contain prompts and transcript events. Neither is default-cleanable.
    # Codex Chromium runtime caches are separate from its protected Application
    # Support profile and are restricted to measured fixed leaves.
    clean_codex_desktop_caches
    # T3 Code preview browser caches; its data directory is never a target.
    clean_t3code_desktop_caches
    # Codex Desktop runtimes contain active Node/Python dependencies.
    clean_codex_runtimes
    # Sparkle uses random first-level directories for each update installation.
    clean_codex_desktop_staging
    # Superseded app-server daemon releases (#1704), under the installer lock.
    clean_codex_daemon_releases
    # Stale Crashpad pending crash reports (#1490); age, process, crash-handler,
    # and open-file gated, direct children of the pending queue only.
    clean_codex_crashpad_pending
    # Abandoned marketplace staging under ~/.codex/.tmp (completed marketplaces stay).
    clean_codex_marketplace_staging
    # Codex CLI working-directory caches (~/.codex)
    clean_codex_cli
    # Cursor Agent session logs (versions cleaned separately in clean_dev_ai_agents)
    if [[ -d "$HOME/.local/share/cursor-agent" ]]; then
        local cursor_logs_rc=0
        safe_find_delete "$HOME/.local/share/cursor-agent" "*.log" "$MOLE_LOG_AGE_DAYS" "f" "Cursor Agent logs" || cursor_logs_rc=$?
        if mole_rc_signal "$cursor_logs_rc"; then
            return "$cursor_logs_rc"
        fi
    fi
    local cursor_worker_dir="$HOME/Library/Application Support/Cursor/User/globalStorage/anysphere.cursor-agent-worker"
    if [[ -d "$cursor_worker_dir" && ! -L "$cursor_worker_dir" ]]; then
        local cursor_worker_logs_rc=0
        safe_find_delete "$cursor_worker_dir" "cursor-agent-worker-*.log" "$MOLE_LOG_AGE_DAYS" "f" "Cursor Agent worker logs" || cursor_worker_logs_rc=$?
        if mole_rc_signal "$cursor_worker_logs_rc"; then
            return "$cursor_worker_logs_rc"
        fi
    fi
    # Playwright browser revisions are hard-protected by should_protect_path,
    # so no safe_clean call here can ever remove them. They cost a 100-500 MB
    # CDN re-download and a stale registry link does not prove the user is done
    # with the revision. Keep this surface read-only.
    # Chrome DevTools MCP keeps a Chromium profile; clean only rebuildable caches.
    clean_chrome_devtools_mcp_caches
    # Playwright MCP keeps persistent profiles; clean only their cache leaves.
    clean_playwright_mcp_caches || return $?
    # Claude Code state under ~/.claude can include persistent memory,
    # plugin registry data, hooks, and session context. Do not clean it
    # automatically; users can remove specific paths manually if needed.
    # Wondershare orphan installer payload (bundle ID differs from live app)
    safe_clean ~/Library/Application\ Support/com.wondershare.Installer/* "Wondershare installer payload"
}
# Shell and VCS leftovers.
clean_dev_shell() {
    # Git owns its transaction lock; config and history backups can be the
    # only remaining copy of user state. Neither is an automatic cache target.
    # completions/ is on fpath: an open shell autoloads _gh or _docker from it
    # on the first Tab, so removing it breaks completion there (#2110).
    local omz_entry
    local -a omz_targets=()
    for omz_entry in "$HOME/.oh-my-zsh/cache"/*; do
        [[ -e "$omz_entry" || -L "$omz_entry" ]] || continue
        [[ "${omz_entry##*/}" == "completions" ]] && continue
        omz_targets+=("$omz_entry")
    done
    if [[ ${#omz_targets[@]} -gt 0 ]]; then
        safe_clean "${omz_targets[@]}" "Oh My Zsh cache"
    fi
    safe_clean ~/.cache/pre-commit/* "pre-commit cache"
}
# Network tool caches.
clean_dev_network() {
    safe_clean ~/.cache/curl/* "curl cache"
    safe_clean ~/.cache/wget/* "wget cache"
    safe_clean ~/Library/Caches/curl/* "macOS curl cache"
    safe_clean ~/Library/Caches/wget/* "macOS wget cache"
}
# Elixir/Erlang ecosystem.
# Note: ~/.mix/archives contains installed Mix tools - excluded from cleanup
clean_dev_elixir() {
    safe_clean ~/.hex/cache/* "Hex cache"
}
# Haskell has no cleanup stage: ~/.stack/programs holds Stack-installed GHC
# compilers and ~/.cabal/packages is the downloaded source-tarball store cabal
# resolves builds against, so both are toolchain or dependency state rather
# than a redundant copy Mole can drop.
# OCaml ecosystem.
clean_dev_ocaml() {
    safe_clean ~/.opam/download-cache/* "Opam cache"
}

_run_developer_cleanup_step() {
    local strict=false
    if [[ "${1:-}" == "--strict" ]]; then
        strict=true
        shift
    fi

    local pending_clean_cancel="${MOLE_CLEAN_CANCEL_STATUS:-0}"
    if mole_rc_timeout_or_signal "$pending_clean_cancel"; then
        return "$pending_clean_cancel"
    fi

    local step_name="${1:-developer cleanup step}"
    debug_log "Starting developer cleanup step: $step_name"
    local _perf_step_start
    debug_timer_start _perf_step_start
    local step_rc=0
    "$@" || step_rc=$?
    debug_timer_end "developer cleanup step: $step_name" _perf_step_start
    if mole_rc_timeout_or_signal "$step_rc"; then
        _mole_record_clean_cancellation "$step_rc" "$step_name"
        return "$step_rc"
    fi

    pending_clean_cancel="${MOLE_CLEAN_CANCEL_STATUS:-0}"
    if mole_rc_timeout_or_signal "$pending_clean_cancel"; then
        _mole_note_clean_cancel_source "$step_name"
        return "$pending_clean_cancel"
    fi
    [[ "$strict" == "true" && $step_rc -ne 0 ]] && return "$step_rc"
    return 0
}

# Main developer tools cleanup sequence.
clean_developer_tools() {
    stop_section_spinner

    # CLI tools and languages
    _run_developer_cleanup_step clean_dev_npm || return $?
    _run_developer_cleanup_step clean_dev_python || return $?
    _run_developer_cleanup_step clean_dev_go || return $?
    _run_developer_cleanup_step clean_dev_mise || return $?
    _run_developer_cleanup_step clean_dev_rust || return $?
    _run_developer_cleanup_step check_rust_toolchains || return $?
    _run_developer_cleanup_step clean_dev_ruby || return $?
    _run_developer_cleanup_step clean_dev_perl || return $?
    _run_developer_cleanup_step clean_dev_docker || return $?
    _run_developer_cleanup_step clean_dev_cloud || return $?
    _run_developer_cleanup_step clean_dev_nix || return $?
    _run_developer_cleanup_step clean_dev_shell || return $?
    _run_developer_cleanup_step clean_dev_frontend || return $?
    _run_developer_cleanup_step clean_project_caches || return $?
    _run_developer_cleanup_step --strict clean_dev_mobile || return $?
    _run_developer_cleanup_step clean_dev_jvm || return $?
    _run_developer_cleanup_step clean_dev_jetbrains_toolbox || return $?
    _run_developer_cleanup_step clean_dev_jetbrains_logs || return $?
    _run_developer_cleanup_step --strict clean_dev_ai_agents || return $?
    _run_developer_cleanup_step clean_dev_automation_browsers || return $?
    _run_developer_cleanup_step clean_dev_orphan_servers || return $?
    _run_developer_cleanup_step clean_dev_other_langs || return $?
    _run_developer_cleanup_step clean_dev_cicd || return $?
    _run_developer_cleanup_step clean_dev_database || return $?
    _run_developer_cleanup_step clean_dev_api_tools || return $?
    _run_developer_cleanup_step clean_dev_network || return $?
    _run_developer_cleanup_step clean_dev_misc || return $?
    _run_developer_cleanup_step clean_dev_elixir || return $?
    _run_developer_cleanup_step clean_dev_ocaml || return $?

    # GUI developer applications
    _run_developer_cleanup_step --strict clean_xcode_tools || return $?
    _run_developer_cleanup_step clean_instruments_unsaved_traces || return $?
    _run_developer_cleanup_step clean_code_editors || return $?

    # Homebrew: only blanket-clean downloads/. Wiping api/ (JSON that needs a
    # network re-download) and bootsnap/ (recompiled Ruby) leaves brew silent
    # for ~94s before its first output on the next run.
    _run_developer_cleanup_step \
        safe_clean ~/Library/Caches/Homebrew/downloads/* "Homebrew cache" || return $?
    # Homebrew's lock directory is deliberately not swept. Every file in it is
    # zero bytes, so the whole directory reclaims nothing measurable, while
    # deleting a lock a running `brew fetch` still holds makes that fetch fail
    # with `No such file or directory @ dir_s_rmdir` (#1594). `brew cleanup`
    # below already prunes what is genuinely stale, under Homebrew's own locking.
    _run_developer_cleanup_step clean_homebrew || return $?
    # Stale service logs in <prefix>/var/log, a tree brew cleanup never touches.
    _run_developer_cleanup_step clean_homebrew_service_logs || return $?
}
