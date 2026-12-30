#!/bin/bash
# Mole - Homebrew Cask Uninstallation Support
# Detects Homebrew-managed casks via Caskroom linkage and uninstalls them via brew

set -euo pipefail

# Prevent multiple sourcing
if [[ -n "${MOLE_BREW_UNINSTALL_LOADED:-}" ]]; then
    return 0
fi
readonly MOLE_BREW_UNINSTALL_LOADED=1

# Resolve a path to its absolute real path (follows symlinks)
# Args: $1 - path to resolve
# Returns: Absolute resolved path, or empty string on failure
resolve_path() {
    local p="$1"
    [[ -e "$p" ]] || return 1

    # macOS 12.3+ and Linux have realpath
    if realpath "$p" 2> /dev/null; then
        return 0
    fi

    # Fallback when realpath is unavailable: follow symlink chains and resolve
    # ancestor directories physically so symlink escapes cannot keep their link path.
    _mole_resolve_physical_link_target "$p"
}

# Check if Homebrew is installed and accessible
# Returns: 0 if brew is available, 1 otherwise
is_homebrew_available() {
    command -v brew > /dev/null 2>&1
}

# Run a read-only Homebrew probe under a hard deadline. The bash wrapper keeps
# exported test doubles working while production still resolves the real brew
# executable from PATH. More importantly, timeout/signal statuses remain
# distinguishable from a legitimate "not installed" result.
_mole_brew_probe() {
    local duration="$1"
    shift

    if declare -F brew > /dev/null 2>&1; then
        export -f brew
    fi

    # brew info downloads each cask's install counts, which no caller reads.
    HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_ANALYTICS=1 run_with_timeout "$duration" \
        /bin/bash --noprofile --norc -c 'brew "$@"' mole-brew-probe "$@"
}

# First line Homebrew printed when `brew list --cask` itself failed, so an
# aborted scan names the real cause (an unaccepted Xcode license fails every
# brew command) instead of blaming one cask. Prints nothing when brew lists
# cleanly, timed out, or is not installed.
_mole_brew_failure_line() {
    is_homebrew_available || return 1
    local err="" rc=0
    err=$(_mole_brew_probe "$MOLE_TIMEOUT_PKG_LIST_SEC" list --cask 2>&1 > /dev/null) || rc=$?
    [[ $rc -ne 0 ]] && ! mole_rc_timeout_or_signal "$rc" || return 1
    err=$(printf '%s\n' "$err" | sed -e 's/^Error: //' -e '/^[[:space:]]*$/d' | head -n 1)
    [[ -n "$err" ]] || return 1
    printf '%s\n' "$err"
}

_mole_brew_caskroom_roots() {
    local room
    for room in /opt/homebrew/Caskroom /usr/local/Caskroom; do
        [[ ! -d "$room" ]] || printf '%s\n' "$room"
    done
    return 0
}

# Only the inspection phase owns these snapshots. Execution probes below use
# fresh Homebrew state and exact path/link ownership checks remain authoritative.
_mole_brew_prepare_batch_inventory() {
    _MOLE_BREW_BATCH_LIST_READY=1
    local duration=""
    duration=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_PKG_LIST_SEC" "${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-}") || _MOLE_BREW_BATCH_LIST_RC=$?
    if [[ $_MOLE_BREW_BATCH_LIST_RC -eq 0 ]]; then
        _MOLE_BREW_BATCH_LIST=$(_mole_brew_probe "$duration" list --cask 2> /dev/null) || _MOLE_BREW_BATCH_LIST_RC=$?
    fi
    [[ $_MOLE_BREW_BATCH_LIST_RC -lt 128 ]] || return "$_MOLE_BREW_BATCH_LIST_RC"
    local -a rooms=()
    local room
    while IFS= read -r room; do
        [[ -z "$room" ]] || rooms+=("$room")
    done < <(_mole_brew_caskroom_roots)
    _MOLE_BREW_BATCH_ROOM_READY=1
    : > "$_MOLE_BREW_BATCH_ROOM_FILE" || return 1
    if [[ ${#rooms[@]} -gt 0 ]]; then
        duration=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_PKG_LIST_SEC" "${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-}") || _MOLE_BREW_BATCH_ROOM_RC=$?
        if [[ $_MOLE_BREW_BATCH_ROOM_RC -eq 0 ]]; then
            run_with_timeout "$duration" find "${rooms[@]}" \
                -maxdepth 3 -iname '*.app' -print0 < /dev/null > "$_MOLE_BREW_BATCH_ROOM_FILE" \
                2> /dev/null || _MOLE_BREW_BATCH_ROOM_RC=$?
        fi
    fi
    [[ $_MOLE_BREW_BATCH_ROOM_RC -lt 128 ]] || return "$_MOLE_BREW_BATCH_ROOM_RC"
    return 0
}

_mole_brew_detection_list() {
    if [[ "${_MOLE_BREW_BATCH_LIST_READY:-0}" == 1 ]]; then
        [[ $_MOLE_BREW_BATCH_LIST_RC -eq 0 ]] || return "$_MOLE_BREW_BATCH_LIST_RC"
        printf '%s\n' "$_MOLE_BREW_BATCH_LIST"
        return 0
    fi
    _mole_brew_probe "$MOLE_TIMEOUT_PKG_LIST_SEC" list --cask
}

# `mo uninstall --list` asks `brew info --cask` about one chunk of candidate
# tokens at a time instead of once per Homebrew app (0.1-1.4s each). Each
# token's block is stored in its own file, so an ownership check for one cask
# never reads another cask's output. A chunk whose output does not split into
# exactly its tokens' blocks in request order can be retried in smaller groups
# within one inspection budget. A chunk Homebrew refuses over one cask from an
# untrusted tap is asked again without that cask, which counts as a failed
# lookup. Any other failed chunk leaves its tokens to the per-token probe; a
# signal cancels. A timed-out initial chunk marks its tokens unknown,
# as a timed-out per-token probe would, which `--list` shows as no cask. The
# uninstall scan passes --timeout-to-probe instead: there an unknown owner
# aborts the whole batch, so a chunk that shared one budget across up to 16
# casks leaves each token to its own bounded probe, as before the prefetch.
# Candidates are the tokens the Caskroom-search and brew-list stages could
# ask about, never a vendor or name guess beyond those stages.
readonly MOLE_BREW_INFO_CHUNK_SIZE=16

_mole_brew_info_token_is_storable() {
    [[ "$1" =~ ^[a-z0-9][a-z0-9@._+-]*$ ]]
}

# Store only complete, request-ordered blocks.
_mole_brew_store_info_chunk() {
    local info_output="$1"
    shift
    local -a chunk=("$@")
    local line
    # Split on each requested token's own header, in request order.
    local -a slices=()
    local k=-1 n=${#chunk[@]} split_ok=true next
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ $((k + 1)) -lt $n ]]; then
            next="${chunk[$((k + 1))]}"
            # Homebrew titles a cask outside homebrew/cask as user/tap/token.
            if [[ "$line" =~ ^"==> "([^/[:space:]]+/[^/[:space:]]+/)?"$next"(": "|" (") ]]; then
                k=$((k + 1))
                slices[k]=""
            fi
        fi
        if [[ $k -lt 0 ]]; then
            split_ok=false
            break
        fi
        slices[k]+="$line"$'\n'
    done <<< "$info_output"
    [[ "$split_ok" == true && $((k + 1)) -eq $n ]] || return 2
    k=0
    while [[ $k -lt $n ]]; do
        printf '%s' "${slices[$k]}" > "$_MOLE_BREW_BATCH_INFO_DIR/ok/${chunk[$k]}" || return 1
        k=$((k + 1))
    done
}

_mole_brew_prefetch_cask_info() {
    _MOLE_BREW_BATCH_INFO_READY=0
    local mark_timeouts=true
    if [[ "${1:-}" == "--timeout-to-probe" ]]; then
        mark_timeouts=false
        shift
    fi
    [[ "${_MOLE_BREW_BATCH_LIST_READY:-0}" == 1 && "${_MOLE_BREW_BATCH_LIST_RC:-1}" -eq 0 ]] || return 0
    [[ -n "${_MOLE_BREW_BATCH_INFO_DIR:-}" && -d "$_MOLE_BREW_BATCH_INFO_DIR" ]] || return 0
    mkdir -p "$_MOLE_BREW_BATCH_INFO_DIR/ok" "$_MOLE_BREW_BATCH_INFO_DIR/timeout" \
        "$_MOLE_BREW_BATCH_INFO_DIR/refused" || return 0

    local -a list_tokens=() list_lower=() bundle_names=() base_names=() lower_names=()
    local -a room_names=() room_tokens=() candidates=()
    local line token match app_path bundle i j

    while IFS= read -r line; do
        [[ -n "$line" ]] && list_tokens+=("$line")
    done <<< "$_MOLE_BREW_BATCH_LIST"
    [[ ${#list_tokens[@]} -gt 0 && $# -gt 0 ]] || return 0

    for app_path in "$@"; do
        bundle="${app_path##*/}"
        bundle_names+=("$bundle")
        base_names+=("${bundle%.[aA][pP][pP]}")
    done
    # One tr pass, with the same C-locale mapping the brew-list stage uses.
    while IFS= read -r line; do
        lower_names+=("$line")
    done < <(printf '%s\n' "${base_names[@]}" | LC_ALL=C tr '[:upper:]' '[:lower:]')
    while IFS= read -r line; do
        list_lower+=("$line")
    done < <(printf '%s\n' "${list_tokens[@]}" | LC_ALL=C tr '[:upper:]' '[:lower:]')
    [[ ${#lower_names[@]} -eq ${#bundle_names[@]} && ${#list_lower[@]} -eq ${#list_tokens[@]} ]] || return 0

    if [[ "${_MOLE_BREW_BATCH_ROOM_READY:-0}" == 1 && "${_MOLE_BREW_BATCH_ROOM_RC:-1}" -eq 0 &&
        -f "${_MOLE_BREW_BATCH_ROOM_FILE:-}" ]]; then
        while IFS= read -r -d '' match; do
            token=$(_extract_cask_token_from_path "$match" 2> /dev/null) || continue
            room_names+=("${match##*/}")
            room_tokens+=("$token")
        done < "$_MOLE_BREW_BATCH_ROOM_FILE"
    fi

    _mole_brew_add_info_candidate() {
        local candidate="$1" existing listed=false
        _mole_brew_info_token_is_storable "$candidate" || return 0
        for existing in "${list_tokens[@]}"; do
            [[ "$existing" == "$candidate" ]] && listed=true && break
        done
        [[ "$listed" == true ]] || return 0
        for existing in "${candidates[@]+"${candidates[@]}"}"; do
            [[ "$existing" == "$candidate" ]] && return 0
        done
        candidates+=("$candidate")
    }

    i=0
    while [[ $i -lt ${#bundle_names[@]} ]]; do
        bundle="${bundle_names[$i]}"
        j=0
        while [[ $j -lt ${#room_names[@]} ]]; do
            [[ "${room_names[$j]}" == "$bundle" ]] && _mole_brew_add_info_candidate "${room_tokens[$j]}"
            j=$((j + 1))
        done
        j=0
        while [[ $j -lt ${#list_lower[@]} ]]; do
            [[ "${list_lower[$j]}" == "${lower_names[$i]}" ]] && _mole_brew_add_info_candidate "${list_tokens[$j]}"
            j=$((j + 1))
        done
        i=$((i + 1))
    done
    unset -f _mole_brew_add_info_candidate

    _MOLE_BREW_BATCH_INFO_READY=1
    local start=0 split_deadline="" error_file="$_MOLE_BREW_BATCH_INFO_DIR/error"
    while [[ $start -lt ${#candidates[@]} ]]; do
        local -a chunk=("${candidates[@]:$start:$MOLE_BREW_INFO_CHUNK_SIZE}")
        start=$((start + ${#chunk[@]}))
        local duration="" info_rc=0 info_output=""
        duration=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_PKG_LIST_SEC" "${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-}") || info_rc=$?
        if [[ $info_rc -eq 0 ]]; then
            info_output=$(_mole_brew_probe "$duration" info --cask "${chunk[@]}" 2> "$error_file") || info_rc=$?
        fi
        [[ $info_rc -lt 128 ]] || return "$info_rc"
        if mole_rc_timeout "$info_rc"; then
            [[ "$mark_timeouts" == true ]] || continue
            for token in "${chunk[@]}"; do
                : > "$_MOLE_BREW_BATCH_INFO_DIR/timeout/$token" || return 1
            done
            continue
        fi
        if [[ $info_rc -ne 0 ]]; then
            [[ "$(< "$error_file")" =~ "Refusing to load cask "[^[:space:]]+/([^/[:space:]]+)" from untrusted tap " ]] || continue
            local refused="${BASH_REMATCH[1]}"
            local -a rest=()
            for token in "${chunk[@]}"; do
                if [[ "$token" == "$refused" ]]; then
                    : > "$_MOLE_BREW_BATCH_INFO_DIR/refused/$token" || return 1
                else
                    rest+=("$token")
                fi
            done
            # A name outside this chunk must not queue the same chunk forever.
            if [[ ${#rest[@]} -ge 2 && ${#rest[@]} -lt ${#chunk[@]} ]]; then
                candidates+=("${rest[@]}")
            fi
            continue
        fi

        local store_rc=0
        _mole_brew_store_info_chunk "$info_output" "${chunk[@]}" || store_rc=$?
        [[ $store_rc -ne 1 ]] || return 1
        [[ $store_rc -eq 2 && ${#chunk[@]} -ge 8 ]] || continue
        # The first optional retry starts one budget for the entire listing.
        if [[ -z "$split_deadline" ]]; then
            split_deadline=$((SECONDS + MOLE_TIMEOUT_BREW_INFO_SPLIT_SEC))
            if [[ -n "${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-}" && $_MOLE_UNINSTALL_DISCOVERY_DEADLINE -lt $split_deadline ]]; then
                split_deadline=$_MOLE_UNINSTALL_DISCOVERY_DEADLINE
            fi
        fi
        local half=$((${#chunk[@]} / 2)) offset count
        for offset in 0 "$half"; do
            count=$half
            [[ $offset -eq 0 ]] || count=$((${#chunk[@]} - half))
            local -a part=("${chunk[@]:$offset:$count}")
            duration=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_PKG_LIST_SEC" "$split_deadline") || break
            info_rc=0
            info_output=$(_mole_brew_probe "$duration" info --cask "${part[@]}" 2> /dev/null) || info_rc=$?
            [[ $info_rc -lt 128 ]] || return "$info_rc"
            if mole_rc_timeout "$info_rc"; then
                split_deadline=$SECONDS
                break
            fi
            [[ $info_rc -eq 0 ]] || continue
            store_rc=0
            _mole_brew_store_info_chunk "$info_output" "${part[@]}" || store_rc=$?
            [[ $store_rc -ne 1 ]] || return 1
        done
    done
    return 0
}

# `brew info --cask <token>` for the ownership checks: what the prefetch
# learned (a stored slice, a timeout or an untrusted-tap refusal, which
# Homebrew would repeat), otherwise a fresh bounded probe.
_mole_brew_cask_info() {
    local token="$1"
    if [[ "${_MOLE_BREW_BATCH_INFO_READY:-0}" == 1 ]] && _mole_brew_info_token_is_storable "$token"; then
        if [[ -e "$_MOLE_BREW_BATCH_INFO_DIR/timeout/$token" ]]; then
            return 124
        fi
        [[ ! -e "$_MOLE_BREW_BATCH_INFO_DIR/refused/$token" ]] || return 1
        if [[ -f "$_MOLE_BREW_BATCH_INFO_DIR/ok/$token" ]]; then
            cat -- "$_MOLE_BREW_BATCH_INFO_DIR/ok/$token"
            return
        fi
        # A token the prefetch could not store is asked about by both
        # detection stages and by every app sharing its bundle name.
        local info_output="" info_rc=0
        info_output=$(_mole_brew_probe "$MOLE_TIMEOUT_PKG_LIST_SEC" info --cask "$token") || info_rc=$?
        if [[ $info_rc -eq 0 && -d "$_MOLE_BREW_BATCH_INFO_DIR/ok" ]]; then
            printf '%s\n' "$info_output" > "$_MOLE_BREW_BATCH_INFO_DIR/ok/$token" || true
        fi
        printf '%s\n' "$info_output"
        return "$info_rc"
    fi
    _mole_brew_probe "$MOLE_TIMEOUT_PKG_LIST_SEC" info --cask "$token"
}

# Check whether a cask is still recorded as installed in Homebrew.
# Exit codes:
#   0 - cask is installed
#   1 - cask is not installed
#   2 - install state could not be determined
is_brew_cask_installed() {
    local cask_name="$1"
    [[ -n "$cask_name" ]] || return 2
    is_homebrew_available || return 2

    local cask_list=""
    local list_rc=0
    cask_list=$(_mole_brew_probe "$MOLE_TIMEOUT_PKG_LIST_SEC" \
        list --cask 2> /dev/null) || list_rc=$?
    mole_rc_timeout_or_signal "$list_rc" && return "$list_rc"
    [[ $list_rc -eq 0 ]] || return 2
    grep -qxF "$cask_name" <<< "$cask_list"
}

# Extract cask token from a Caskroom path
# Args: $1 - path (must be inside Caskroom)
# Prints: cask token to stdout
# Returns: 0 if valid token extracted, 1 otherwise
_extract_cask_token_from_path() {
    local path="$1"

    # Check if path is inside Caskroom. Quote literals so Homebrew bottle
    # relocation cannot break parsing when the prefix contains spaces.
    case "$path" in
        "/opt/homebrew/Caskroom/"* | "/usr/local/Caskroom/"*) ;;
        *) return 1 ;;
    esac

    # Reject any parent-directory traversal component (e.g. a raw symlink
    # target escaping Caskroom via /../ after a valid-looking cask token).
    case "/$path/" in
        *"/../"*) return 1 ;;
    esac

    # Extract token from path: /opt/homebrew/Caskroom/<token>/<version>/...
    local token
    token="${path#*/Caskroom/}" # Remove everything up to and including Caskroom/
    token="${token%%/*}"        # Take only the first path component

    # Validate token with the shared Homebrew cask token rules (allows
    # versioned/channel tokens such as visual-studio-code@insiders).
    if [[ -n "$token" ]] && _mole_brew_info_token_is_storable "$token"; then
        echo "$token"
        return 0
    fi

    return 1
}

# Homebrew leaves a link at an app's staged path, pointing where it put the
# app. When cask $1 has such app links and none leads to app $2, its copy is a
# different install, so neither a shared name nor $2's path inside a longer one
# in `brew info` proves anything. The second pattern is for archives that keep
# the app in a folder; a linked folder there can lead into an app, whose own
# links were not staged. A subshell, so inherited glob settings cannot hide links.
_mole_brew_staged_elsewhere() (
    local token="$1" app_path="$2" room link elsewhere=1
    local GLOBIGNORE=""
    set +f
    shopt -u failglob
    while IFS= read -r room; do
        [[ -n "$room" ]] || continue
        for link in "$room/$token"/*/*.[aA][pP][pP] "$room/$token"/*/*/*.[aA][pP][pP]; do
            [[ -L "$link" && ! -L "${link%/*}" ]] || continue
            [[ "$link" -ef "$app_path" ]] && return 1
            elsewhere=0
        done
    done < <(_mole_brew_caskroom_roots)
    return "$elsewhere"
)

# Stage 1: Deterministic detection via fully resolved path
# Fast, no false positives - follows all symlinks
_detect_cask_via_resolved_path() {
    local app_path="$1"
    local resolved
    if resolved=$(resolve_path "$app_path") && [[ -n "$resolved" ]]; then
        [[ "$(basename "$resolved")" == "$(basename "$app_path")" ]] || return 1
        _extract_cask_token_from_path "$resolved" && return 0
    fi
    return 1
}

# Stage 2: Search Caskroom by app bundle name using find
# Catches apps where the .app in /Applications doesn't link to Caskroom
# Only succeeds if exactly one cask matches (avoids wrong uninstall)
_detect_cask_via_caskroom_search() {
    local app_bundle_name="$1"
    local app_path="${2:-}"
    [[ -z "$app_bundle_name" ]] && return 1

    local -a tokens=()
    local room match token
    local exact_app_link="" scan_file="" owns_scan=false
    if [[ "${_MOLE_BREW_BATCH_ROOM_READY:-0}" == 1 ]]; then
        [[ $_MOLE_BREW_BATCH_ROOM_RC -eq 0 ]] || return "$_MOLE_BREW_BATCH_ROOM_RC"
        scan_file="$_MOLE_BREW_BATCH_ROOM_FILE"
        [[ -f "$scan_file" ]] || return 2
    else
        scan_file=$(create_temp_file) || return 1
        owns_scan=true
        local scan_deadline=$((SECONDS + MOLE_TIMEOUT_PKG_LIST_SEC))
        while IFS= read -r room; do
            [[ -n "$room" ]] || continue
            local scan_timeout="" scan_rc=0
            scan_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
                "$scan_deadline") || scan_rc=$?
            if [[ $scan_rc -eq 0 ]]; then
                # App names are compared literally after a complete inventory.
                run_with_timeout "$scan_timeout" find "$room" -maxdepth 3 \
                    -iname '*.app' -print0 < /dev/null >> "$scan_file" \
                    2> /dev/null || scan_rc=$?
            fi
            if [[ $scan_rc -ne 0 ]]; then
                rm -f -- "$scan_file" # SAFE: exact temporary Caskroom scan output allocated above
                return "$scan_rc"
            fi
        done < <(_mole_brew_caskroom_roots)
    fi
    while IFS= read -r -d '' match; do
        [[ "${match##*/}" == "$app_bundle_name" ]] || continue
        token=$(_extract_cask_token_from_path "$match" 2> /dev/null) || continue
        [[ -n "$token" ]] && tokens+=("$token")
        if [[ -n "$app_path" && -L "$match" && -d "$app_path" && "$match" -ef "$app_path" ]]; then
            exact_app_link="$match"
        fi
    done < "$scan_file"
    if [[ "$owns_scan" == true ]]; then
        rm -f -- "$scan_file" # SAFE: exact temporary Caskroom scan output allocated above
    fi

    # Need at least one token
    ((${#tokens[@]} > 0)) || return 1

    # Deduplicate and check count
    local -a uniq=()
    local candidate existing seen
    for candidate in "${tokens[@]}"; do
        seen=false
        for existing in "${uniq[@]+"${uniq[@]}"}"; do
            if [[ "$candidate" == "$existing" ]]; then
                seen=true
                break
            fi
        done
        [[ "$seen" == true ]] || uniq+=("$candidate")
    done

    # Only succeed if exactly one unique token found and it's installed
    if ((${#uniq[@]} == 1)) && [[ -n "${uniq[0]}" ]]; then
        local cask_list=""
        local list_rc=0
        cask_list=$(_mole_brew_detection_list 2> /dev/null) || list_rc=$?
        mole_rc_timeout_or_signal "$list_rc" && return "$list_rc"
        [[ $list_rc -eq 0 ]] || return 2
        grep -qxF "${uniq[0]}" <<< "$cask_list" || return 1

        local info_output=""
        local info_rc=0
        info_output=$(_mole_brew_cask_info "${uniq[0]}" 2> /dev/null) || info_rc=$?
        mole_rc_timeout_or_signal "$info_rc" && return "$info_rc"
        if [[ $info_rc -ne 0 ]]; then
            # Third-party short-token lookup can fail even with an installed
            # cask. Require its actual app symlink, not just a matching name,
            # and recheck after the probe in case the link changed meanwhile.
            if [[ -n "$exact_app_link" && -L "$exact_app_link" && -d "$app_path" &&
                "$exact_app_link" -ef "$app_path" ]]; then
                echo "${uniq[0]}"
                return 0
            fi
            return 2
        fi
        if [[ -n "$app_path" ]]; then
            ! _mole_brew_staged_elsewhere "${uniq[0]}" "$app_path" || return 1
            if grep -qF "$app_path" <<< "$info_output"; then
                :
            elif [[ "$app_path" == "/Applications/$app_bundle_name" ]] && grep -qF "$app_bundle_name" <<< "$info_output"; then
                :
            else
                return 1
            fi
        fi
        echo "${uniq[0]}"
        return 0
    fi

    return 1
}

# Resolve a symlink path to its physical target without requiring `realpath`.
# Follows symlink chains (including dangling leaves) and physically resolves
# the deepest existing or symlinked ancestor directory so a symlinked parent
# inside Caskroom pointing outside cannot keep a Caskroom prefix.
_mole_resolve_physical_link_target() {
    local target="$1"
    [[ -n "$target" ]] || return 1
    [[ "$target" == /* ]] || target="${PWD%/}/$target"
    local hops=0 probe suffix phys_dir resolved_link parent leaf
    while [[ $hops -lt 40 ]]; do
        if declare -F mole_resolve_link_chain > /dev/null 2>&1; then
            target=$(mole_resolve_link_chain "$target" 2> /dev/null) || return 1
        elif [[ -L "$target" ]]; then
            target=$(readlink "$target" 2> /dev/null) || return 1
        fi
        [[ "$target" == /* ]] || return 1
        [[ "$target" != "/" ]] && target="${target%/}"

        probe="$target"
        suffix=""
        while [[ "$probe" != "/" && ! -e "$probe" && ! -L "$probe" ]]; do
            suffix="${probe##*/}${suffix:+/$suffix}"
            probe="${probe%/*}"
            [[ -n "$probe" ]] || probe="/"
        done

        if [[ -L "$probe" ]]; then
            hops=$((hops + 1))
            if declare -F mole_resolve_link_chain > /dev/null 2>&1; then
                resolved_link=$(mole_resolve_link_chain "$probe" 2> /dev/null) || return 1
            else
                return 1
            fi
            target="${resolved_link%/}${suffix:+/$suffix}"
            continue
        fi

        if [[ -d "$probe" ]]; then
            phys_dir=$(cd -P "$probe" 2> /dev/null && pwd -P) || return 1
            target="${phys_dir%/}${suffix:+/$suffix}"
            [[ -n "$target" ]] || target="/"
            if [[ -L "$target" ]]; then
                hops=$((hops + 1))
                continue
            fi
        elif [[ -e "$probe" ]]; then
            parent="${probe%/*}"
            [[ -n "$parent" ]] || parent="/"
            phys_dir=$(cd -P "$parent" 2> /dev/null && pwd -P) || return 1
            leaf="${probe##*/}"
            target="${phys_dir%/}/${leaf}${suffix:+/$suffix}"
        fi
        printf '%s\n' "$target"
        return 0
    done
    return 1
}

# Stage 3: Check if app_path is a direct symlink to Caskroom
_detect_cask_via_symlink_check() {
    local app_path="$1"
    [[ -L "$app_path" ]] || return 1

    local target=""
    target=$(_mole_resolve_physical_link_target "$app_path") || return 1
    [[ "$(basename "$target")" == "$(basename "$app_path")" ]] || return 1
    _extract_cask_token_from_path "$target"
}

# Stage 4: Query brew list --cask and verify with brew info (slowest fallback)
_detect_cask_via_brew_list() {
    local app_path="$1"
    local app_bundle_name="$2"
    local app_base_name
    local app_name_lower
    app_base_name="${app_bundle_name%.[aA][pP][pP]}"
    app_name_lower=$(printf '%s' "$app_base_name" | LC_ALL=C tr '[:upper:]' '[:lower:]')

    local cask_list=""
    local list_rc=0
    cask_list=$(_mole_brew_detection_list 2> /dev/null) || list_rc=$?
    mole_rc_timeout_or_signal "$list_rc" && return "$list_rc"
    [[ $list_rc -eq 0 ]] || return 2

    local cask_name=""
    cask_name=$(grep -Fix "$app_name_lower" <<< "$cask_list") || return 1

    # Verify this cask actually owns this app path or app bundle.
    local info_output=""
    local info_rc=0
    info_output=$(_mole_brew_cask_info "$cask_name" 2> /dev/null) || info_rc=$?
    mole_rc_timeout_or_signal "$info_rc" && return "$info_rc"
    [[ $info_rc -eq 0 ]] || return 2
    ! _mole_brew_staged_elsewhere "$cask_name" "$app_path" || return 1
    if grep -qF "$app_path" <<< "$info_output"; then
        echo "$cask_name"
        return 0
    fi
    if [[ "$app_path" == "/Applications/$app_bundle_name" ]] && grep -qF "$app_bundle_name" <<< "$info_output"; then
        echo "$cask_name"
        return 0
    fi
    return 1
}

# Print the .app names installed cask $1 recorded in its Homebrew install
# receipt. A token that is no installed cask prints nothing and costs no
# brew call.
brew_cask_token_app_names() {
    local token="$1" room receipt count i j name
    [[ "$token" =~ ^[a-z0-9][a-z0-9@._+-]*$ ]] || return 1
    is_homebrew_available || return 1
    while IFS= read -r room; do
        [[ -n "$room" && -d "$room/$token" && ! -L "$room/$token" ]] || continue
        receipt="$room/$token/.metadata/INSTALL_RECEIPT.json"
        [[ -f "$receipt" && ! -L "$receipt" ]] || continue
        count=$(plutil -extract uninstall_artifacts raw -o - "$receipt" 2> /dev/null) || continue
        [[ "$count" =~ ^[0-9]+$ ]] || continue
        i=0
        while [[ $i -lt $count ]]; do
            j=0
            while name=$(plutil -extract "uninstall_artifacts.$i.app.$j" raw -o - "$receipt" 2> /dev/null); do
                [[ -n "$name" ]] && printf '%s\n' "${name##*/}"
                j=$((j + 1))
            done
            i=$((i + 1))
        done
        return 0
    done < <(_mole_brew_caskroom_roots)
    return 1
}

# Get Homebrew cask name for an app
# Uses multi-stage detection (fast to slow, deterministic to heuristic):
#   1. Resolve symlinks fully, check if path is in Caskroom (fast, deterministic)
#   2. Search Caskroom by app bundle name using find
#   3. Check if app is a direct symlink to Caskroom
#   4. Query brew list --cask and verify with brew info (slowest)
#
# Args: $1 - app_path
# Prints: cask token to stdout if brew-managed
# Returns: 0 if Homebrew-managed, 1 otherwise
get_brew_cask_name() {
    local app_path="$1"
    [[ -z "$app_path" || ! -e "$app_path" ]] && return 1
    is_homebrew_available || return 1

    local app_bundle_name
    app_bundle_name=$(basename "$app_path")

    # Try each detection method in order (fast to slow)
    local detect_rc=0
    _detect_cask_via_resolved_path "$app_path" || detect_rc=$?
    [[ $detect_rc -eq 0 ]] && return 0
    [[ $detect_rc -eq 1 ]] || return "$detect_rc"

    detect_rc=0
    _detect_cask_via_caskroom_search "$app_bundle_name" "$app_path" || detect_rc=$?
    [[ $detect_rc -eq 0 ]] && return 0
    [[ $detect_rc -eq 1 ]] || return "$detect_rc"

    detect_rc=0
    _detect_cask_via_symlink_check "$app_path" || detect_rc=$?
    [[ $detect_rc -eq 0 ]] && return 0
    [[ $detect_rc -eq 1 ]] || return "$detect_rc"

    detect_rc=0
    _detect_cask_via_brew_list "$app_path" "$app_bundle_name" || detect_rc=$?
    [[ $detect_rc -eq 0 ]] && return 0
    [[ $detect_rc -eq 1 ]] || return "$detect_rc"

    return 1
}

# Uninstall a Homebrew cask and verify removal
# Args: $1 - cask_name, $2 - app_path (optional, for verification),
#       $3 - zap mode: "nozap" runs a plain uninstall without --zap. Used when
#            another install shares the cask's bundle id: zap stanzas delete
#            bundle-id-keyed prefs/caches that the surviving install still
#            uses (iterm2 and iterm2-beta both zap com.googlecode.iterm2).
# Returns: 0 on success, 1 on ordinary failure, 124 on timeout, or the
# original signal-style status when the operation is interrupted.
brew_uninstall_cask() {
    local cask_name="$1"
    local app_path="${2:-}"
    local zap_mode="${3:-zap}"

    local -a uninstall_args=(uninstall --cask)
    if [[ "$zap_mode" != "nozap" ]]; then
        uninstall_args+=(--zap)
    fi

    if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
        debug_log "[DRY RUN] Would brew ${uninstall_args[*]} $cask_name"
        return 0
    fi

    is_homebrew_available || return 1
    [[ -z "$cask_name" ]] && return 1

    debug_log "Attempting brew ${uninstall_args[*]} $cask_name"

    local uninstall_ok=false
    local brew_exit=0

    # Calculate timeout based on app size (large apps need more time)
    local timeout=300 # Default 5 minutes
    if [[ -n "$app_path" && -d "$app_path" ]]; then
        local size_kb=0
        local size_rc=0
        size_kb=$(get_path_size_kb "$app_path") || size_rc=$?
        mole_rc_timeout_or_signal "$size_rc" && return "$size_rc"
        [[ $size_rc -eq 0 && "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0
        local size_gb=$((size_kb / 1048576))
        if [[ $size_gb -gt 15 ]]; then
            timeout=900 # 15 minutes for very large apps (Xcode, Adobe, etc.)
        elif [[ $size_gb -gt 5 ]]; then
            timeout=600 # 10 minutes for large apps
        fi
        debug_log "App size: ${size_gb}GB, timeout: ${timeout}s"
    fi

    # Nested sudo needs the foreground tty. Use the existing tty-aware Perl
    # supervisor here, keeping process-group cleanup and other callers unchanged.
    local MO_TIMEOUT_BIN="${MO_TIMEOUT_BIN:-}"
    if [[ -t 0 && -x "${MO_TIMEOUT_PERL_BIN:-}" ]]; then
        MO_TIMEOUT_BIN=""
    fi

    # Run with timeout to prevent hangs from problematic cask scripts.
    if [[ -n "${SUDO_USER:-}" ]]; then
        if run_with_timeout "$timeout" sudo -u "$SUDO_USER" env \
            HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 NONINTERACTIVE=1 \
            brew "${uninstall_args[@]}" "$cask_name" 2>&1; then
            uninstall_ok=true
        else
            brew_exit=$?
        fi
    elif HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 NONINTERACTIVE=1 \
        run_with_timeout "$timeout" brew "${uninstall_args[@]}" "$cask_name" 2>&1; then
        uninstall_ok=true
    else
        brew_exit=$?
    fi

    if [[ "$uninstall_ok" != "true" ]]; then
        debug_log "brew uninstall timeout or failed with exit code: $brew_exit"
        # Timeout and signal statuses are cancellation, not evidence that a
        # partially completed cask action can safely fall back to direct app
        # deletion. Preserve them before any verification.
        if mole_rc_timeout "$brew_exit"; then
            debug_log "brew uninstall timed out after ${timeout}s, returning failure"
            return 124
        elif [[ $brew_exit -ge 128 ]]; then
            return "$brew_exit"
        fi
    fi

    # Verify removal (only if not timed out)
    local cask_gone=true app_gone=true
    local cask_state=0
    if is_brew_cask_installed "$cask_name"; then
        cask_gone=false
    else
        cask_state=$?
        [[ $cask_state -ge 128 ]] && return "$cask_state"
        [[ $cask_state -eq 1 ]] || cask_gone=false
    fi
    [[ -n "$app_path" && -e "$app_path" ]] && app_gone=false

    # Success: uninstall worked and both are gone, or already uninstalled
    if $cask_gone && $app_gone; then
        debug_log "Successfully uninstalled cask '$cask_name'"
        # Homebrew removed the bundle, so no Mole sink logged it.
        log_operation "${MOLE_CURRENT_COMMAND:-uninstall}" "REMOVED" \
            "${app_path:-$cask_name}" "brew uninstall $cask_name"
        return 0
    fi

    debug_log "brew uninstall failed: cask_gone=$cask_gone app_gone=$app_gone"
    return 1
}
