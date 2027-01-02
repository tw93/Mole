#!/bin/bash
# Mole - pkgutil receipt helpers.
# Finds package-installed app bundles outside the standard app locations.

set -euo pipefail

if [[ -n "${MOLE_PKG_RECEIPTS_LOADED:-}" ]]; then
    return 0
fi
readonly MOLE_PKG_RECEIPTS_LOADED=1

# Take every fourth receipt so all workers share the same deadline and
# no worker needs to buffer a file listing. pkg_ids is local to the scan.
_mole_pkg_receipt_worker() {
    local i=$1 n rc=0 batch_size=8
    # With the deadline disabled there is no interruptible timeout wrapper.
    [[ $scan_deadline -gt 0 ]] || batch_size=1
    trap 'printf "\0%d\n" 143; exit 143' TERM
    while ((i < ${#pkg_ids[@]})); do
        # Do not start another batch if the collector has already gone away.
        kill -0 "$collector_pid" 2> /dev/null || return 143
        kill -0 "$owner_pid" 2> /dev/null || return 143
        # pkgutil runs repeated --files commands in order. Bound each batch
        # so the worker still checks cancellation and the shared deadline.
        local -a list_receipt_files=(pkgutil)
        for ((n = 0; n < batch_size && i < ${#pkg_ids[@]}; n++)); do
            list_receipt_files+=(--files "${pkg_ids[i]}")
            i=$((i + readers))
        done
        if [[ $scan_deadline -gt 0 ]]; then
            local remaining=$((scan_deadline - SECONDS))
            if [[ $remaining -le 0 ]]; then
                rc=124
                break
            fi
            # Native timeout binaries put pkgutil in a separate process group,
            # so it could keep reading the rest of a batch after Ctrl-C.
            if ((n > 1)) && declare -f run_with_interruptible_timeout > /dev/null 2>&1; then
                list_receipt_files=(run_with_interruptible_timeout "$remaining" "${list_receipt_files[@]}")
            elif declare -f run_with_timeout > /dev/null 2>&1; then
                list_receipt_files=(run_with_timeout "$remaining" "${list_receipt_files[@]}")
            fi
        fi

        local pkg_extracted="" pkg_files_rc=0
        # Record every /usr/local/.../*.app and /opt/.../*.app whether or not it
        # exists now: the cache can outlive this scan, and an app that is
        # briefly missing must not disappear until its receipt changes.
        # The listing can be several MB, so it never goes into a variable. pipefail
        # keeps the status of a listing that failed or timed out.
        pkg_extracted=$("${list_receipt_files[@]}" 2> /dev/null |
            LC_ALL=C /usr/bin/awk -v usr_prefix="/usr/local/" -v opt_prefix="/opt/" '
            {
                line = $0
                sub(/^\//, "", line)
                if (line == "") next
                cand = "/" line
                if (index(cand, usr_prefix) != 1 && index(cand, opt_prefix) != 1) next
                lc = tolower(cand)
                pos = index(lc, ".app")
                while (pos > 0) {
                    next_ch = substr(lc, pos + 4, 1)
                    if (next_ch == "" || next_ch == "/") {
                        app_path = substr(cand, 1, pos + 3)
                        if (!(app_path in seen)) {
                            seen[app_path] = 1
                            print app_path
                        }
                        break
                    }
                    rest = substr(lc, pos + 4)
                    rest_pos = index(rest, ".app")
                    if (rest_pos == 0) break
                    pos = pos + 3 + rest_pos
                }
            }
        ') || pkg_files_rc=$?
        if [[ $pkg_files_rc -ne 0 ]]; then
            rc=$pkg_files_rc
            [[ $rc -ge 128 || "$require_complete" == "1" ]] && break
        fi
        [[ -z "$pkg_extracted" ]] || printf '%s\n' "$pkg_extracted" || return 2
    done
    # Bash 3.2 cannot wait for process substitutions. A NUL ends the path
    # list, followed by the worker's status. EOF alone never proves success.
    printf '\0%d\n' "$rc"
}

# Bash 3.2 holds process substitutions open until the function returns.
# Drain four fixed pipes, including after a failed listing, without temp files.
_mole_pkg_receipt_collect() {
    local stream paths status rc=0
    [[ $# -eq $readers ]] || return 2
    for stream in "$@"; do
        if ! { IFS= read -r -d '' paths && IFS= read -r status; } < "$stream" ||
            [[ ! "$status" =~ ^(0|[1-9][0-9]{0,2})$ || $status -gt 255 ]]; then
            status=2
            paths=""
        fi
        # A signal cancels the scan. An error takes priority over a
        # deadline, which the sibling guard can handle as a partial scan.
        if [[ $status -ge 128 ]]; then
            return "$status"
        elif [[ $status -ne 0 ]] && { [[ $rc -eq 0 ]] || mole_rc_timeout "$rc"; }; then
            rc=$status
        fi
        printf '%s' "$paths" || return 2
    done
    return "$rc"
}

# Keep the caller's traps intact. Bash 3.2 can report success when the batch
# INT trap returns out of this helper. Only the final assignment certifies
# that the collector actually finished.
_mole_pkg_receipt_scan() {
    local rc=0 readers=4 owner_pid
    # $$ is the top-level shell even in a Bash 3.2 subshell.
    owner_pid=$(exec /bin/sh -c 'echo "$PPID"') || return 2
    app_paths=$(
        trap 'exit 130' INT
        trap 'exit 143' TERM
        local collector_pid
        collector_pid=$(exec /bin/sh -c 'echo "$PPID"') || exit 2
        _mole_pkg_receipt_collect \
            <(_mole_pkg_receipt_worker 0 < /dev/null) \
            <(_mole_pkg_receipt_worker 1 < /dev/null) \
            <(_mole_pkg_receipt_worker 2 < /dev/null) \
            <(_mole_pkg_receipt_worker 3 < /dev/null)
    ) || rc=$?
    [[ -z "$app_paths" ]] || app_paths+=$'\n'
    scan_rc=$rc
}

pkg_receipt_nonstandard_app_paths() {
    if ! command -v pkgutil > /dev/null 2>&1; then
        return 0
    fi

    local require_complete=0
    [[ "${1:-}" == "--require-complete" ]] && require_complete=1
    # v3: v1 and v2 could hold a fingerprinted list with apps missing, from a
    # seen-set that leaked across calls or a failed read that looked like "no apps".
    local cache_file="${MOLE_PKG_RECEIPT_CACHE_FILE:-$HOME/.cache/mole/pkg_receipt_apps_v3}"
    local cache_ttl=3600
    local now_epoch=0
    if declare -f get_epoch_seconds > /dev/null 2>&1; then
        now_epoch=$(get_epoch_seconds)
    else
        now_epoch=$(date +%s 2> /dev/null || echo 0)
    fi

    # `pkgutil --pkgs` is one cheap call; what costs seconds on an Xcode Mac is
    # the per-receipt `--files` walk below (#1383). So the receipt list is read
    # first and doubles as the cache key: installing a package always adds a
    # receipt, which changes the fingerprint and forces a rescan.
    local pkgs_output=""
    local pkgs_rc=0
    if declare -f run_with_timeout > /dev/null 2>&1; then
        pkgs_output=$(run_with_timeout "${MOLE_PKG_RECEIPT_LIST_TIMEOUT:-3}" \
            pkgutil --pkgs 2> /dev/null) || pkgs_rc=$?
    else
        pkgs_output=$(pkgutil --pkgs 2> /dev/null) || pkgs_rc=$?
    fi
    if [[ $pkgs_rc -ne 0 ]]; then
        if [[ "$require_complete" == "1" ]]; then
            mole_rc_timeout_or_signal "$pkgs_rc" && return "$pkgs_rc"
            return 2
        fi
        return 0
    fi
    [[ -n "$pkgs_output" ]] || return 0

    # The list alone misses an upgrade or reinstall that keeps its package id,
    # which can still add an app at a new path. The installer rewrites that
    # receipt's plist every time, so its mtime joins the key. Only a key that
    # covers both may outlive the short TTL.
    local receipts_dir="${MOLE_PKG_RECEIPT_DB_DIR:-/var/db/receipts}"
    local receipt_stamps=""
    receipt_stamps=$(LC_ALL=C "$STAT_BSD" -f '%m %N' "$receipts_dir"/*.plist 2> /dev/null) || receipt_stamps=""
    if [[ -n "$receipt_stamps" ]]; then
        cache_ttl=604800
    fi

    local receipts_fingerprint=""
    receipts_fingerprint=$(printf '%s\n%s\n' "$pkgs_output" "$receipt_stamps" | LC_ALL=C cksum 2> /dev/null |
        LC_ALL=C tr -cd '0-9 ' | LC_ALL=C tr ' ' '-') || receipts_fingerprint=""
    receipts_fingerprint="${receipts_fingerprint%-}"

    # A caller asking for a complete answer is asking for proof, and the TTL
    # alone cannot supply it: a sibling installed since the last write would be
    # missing from a cache that still looks fresh, and uninstall reads that
    # absence as "no other install owns these leftovers". The fingerprint closes
    # that window, so an unfingerprintable cache is unusable to those callers.
    if [[ "${MOLE_PKG_RECEIPT_CACHE_DISABLE:-0}" != "1" && -r "$cache_file" ]] &&
        [[ -n "$receipts_fingerprint" || "$require_complete" != "1" ]]; then
        local cache_mtime=0
        if declare -f get_file_mtime > /dev/null 2>&1; then
            cache_mtime=$(get_file_mtime "$cache_file")
        else
            cache_mtime=$("$STAT_BSD" -f "%m" "$cache_file" 2> /dev/null || echo 0)
        fi
        if [[ "$cache_ttl" =~ ^[0-9]+$ && "$cache_mtime" =~ ^[0-9]+$ &&
            "$now_epoch" =~ ^[0-9]+$ && $cache_ttl -gt 0 &&
            $((now_epoch - cache_mtime)) -ge 0 &&
            $((now_epoch - cache_mtime)) -lt $cache_ttl ]]; then
            local cache_header=""
            IFS= read -r cache_header < "$cache_file" || cache_header=""
            if [[ "$cache_header" == "#receipts:$receipts_fingerprint" ]]; then
                # In a subshell for the same reason as the cache write below.
                (
                    cache_line_no=0
                    while IFS= read -r cached_app_path; do
                        cache_line_no=$((cache_line_no + 1))
                        if [[ $cache_line_no -gt 1 && -d "$cached_app_path" ]]; then
                            printf '%s\n' "$cached_app_path" || exit 2
                        fi
                    done < "$cache_file"
                ) || return 2
                return 0
            fi
        fi
    fi

    local app_paths=""
    # Only a scan that read every receipt may be cached: a complete caller
    # reads a cache hit as proof that no other package owns an app.
    local scan_complete=1
    local scan_timeout="${MOLE_PKG_RECEIPT_SCAN_TIMEOUT:-8}"
    local scan_deadline=0
    if [[ "$scan_timeout" =~ ^[0-9]+$ && $scan_timeout -gt 0 ]]; then
        scan_deadline=$((SECONDS + scan_timeout))
    elif [[ "$require_complete" == "1" ]]; then
        return 2
    fi
    local pkg_id
    local -a pkg_ids=()
    # A here-string needs a temporary file on Bash 3.2. A full disk would
    # make the receipt list look empty and that empty answer cacheable.
    while IFS= read -r pkg_id; do
        [[ -n "$pkg_id" && "$pkg_id" != com.apple.* ]] || continue
        pkg_ids+=("$pkg_id")
    done < <(printf '%s\n' "$pkgs_output")

    if [[ ${#pkg_ids[@]} -gt 0 ]]; then
        local scan_rc=130
        _mole_pkg_receipt_scan || scan_rc=$?
        [[ $scan_rc -lt 128 ]] || return "$scan_rc"
        if [[ $scan_rc -ne 0 ]]; then
            if [[ "$require_complete" == "1" ]]; then
                mole_rc_timeout "$scan_rc" && return "$scan_rc"
                return 2
            fi
            scan_complete=0
        fi
    fi

    if [[ -n "$app_paths" ]]; then
        local app_path
        if ! printf '%s' "$app_paths" | while IFS= read -r app_path; do
            if [[ -d "$app_path" ]]; then
                printf '%s\n' "$app_path"
            fi
        done | sort -u; then
            [[ "$require_complete" == "1" ]] && return 2
        fi
    fi

    # No fingerprint means no verifiable cache entry, so skip the write rather
    # than leave a file that can never match on read.
    if [[ "${MOLE_PKG_RECEIPT_CACHE_DISABLE:-0}" != "1" && -n "$cache_file" &&
        -n "$receipts_fingerprint" && $scan_complete -eq 1 ]]; then
        local cache_dir="${cache_file%/*}"
        if [[ -n "$cache_dir" && "$cache_dir" != "$cache_file" ]]; then
            if declare -f ensure_user_dir > /dev/null 2>&1; then
                ensure_user_dir "$cache_dir"
            else
                mkdir -p "$cache_dir" 2> /dev/null || true
            fi
        fi
        local cache_tmp
        cache_tmp=$(mktemp "${TMPDIR:-/tmp}/mole.pkg_receipts.XXXXXX" 2> /dev/null || true)
        if [[ -n "$cache_tmp" ]]; then
            # A list cut short by a full disk must not become the cache. The
            # subshell is for bash 3.2: after a failed write it keeps the text and
            # prints it into the next output.
            (
                printf '#receipts:%s\n' "$receipts_fingerprint" || exit 1
                printf '%s' "$app_paths" | sort -u
            ) > "$cache_tmp" && mv -f "$cache_tmp" "$cache_file" 2> /dev/null ||
                rm -f "$cache_tmp" 2> /dev/null || true
        fi
    fi
}
