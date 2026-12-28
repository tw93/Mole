#!/bin/bash
# Mole - Common Functions Library
# Main entry point that loads all core modules

set -euo pipefail

# Prevent multiple sourcing
if [[ -n "${MOLE_COMMON_LOADED:-}" ]]; then
    return 0
fi
readonly MOLE_COMMON_LOADED=1

_mole_src="${BASH_SOURCE[0]}"
_mole_dir="${_mole_src%/*}"
[[ "$_mole_dir" == "$_mole_src" ]] && _mole_dir="."
_MOLE_CORE_DIR="$(cd "$_mole_dir" && pwd)"
unset _mole_src _mole_dir

# Load core modules
source "$_MOLE_CORE_DIR/base.sh"
prepare_mole_tmpdir > /dev/null
source "$_MOLE_CORE_DIR/log.sh"

source "$_MOLE_CORE_DIR/timeout.sh"
source "$_MOLE_CORE_DIR/timeouts.sh"
source "$_MOLE_CORE_DIR/file_ops.sh"
source "$_MOLE_CORE_DIR/help.sh"
source "$_MOLE_CORE_DIR/ui.sh"
source "$_MOLE_CORE_DIR/app_protection.sh"
source "$_MOLE_CORE_DIR/bundle_resolver.sh"
source "$_MOLE_CORE_DIR/pkg_receipts.sh"
source "$_MOLE_CORE_DIR/codex_process.sh"

# Load sudo management if available
if [[ -f "$_MOLE_CORE_DIR/sudo.sh" ]]; then
    source "$_MOLE_CORE_DIR/sudo.sh"
fi

# Normalize a path for comparisons while preserving root.
mole_normalize_path() {
    local path="$1"
    local normalized="${path%/}"
    [[ -n "$normalized" ]] && printf '%s\n' "$normalized" || printf '%s\n' "$path"
}

# Return a stable identity for an existing path. Prefer dev+inode so aliased
# paths on case-insensitive filesystems or symlinks collapse to one identity.
mole_path_identity() {
    local normalized="$1" fs_id="" _path_identity
    # Ordinary file paths already have their normalized spelling. Preserve the
    # original command substitution for trailing slashes and literal newlines.
    case "$normalized" in
        */ | *$'\n') normalized=$(mole_normalize_path "$normalized") ;;
    esac

    _path_identity="path:$normalized"
    if [[ -e "$normalized" || -L "$normalized" ]] && command -v stat > /dev/null 2>&1; then
        fs_id=$("$STAT_BSD" -L -f '%d:%i' "$normalized" 2> /dev/null) ||
            fs_id=$("$STAT_BSD" -f '%d:%i' "$normalized" 2> /dev/null || true)
        if [[ "$fs_id" =~ ^[0-9]+:[0-9]+$ ]]; then
            _path_identity="inode:$fs_id"
        fi
    fi
    if [[ -n "${2:-}" ]]; then
        printf -v "$2" '%s' "$_path_identity"
    else
        printf '%s\n' "$_path_identity"
    fi
}

mole_identity_in_list() {
    local needle="$1"
    shift

    local existing
    for existing in "$@"; do
        [[ "$existing" == "$needle" ]] && return 0
    done
    return 1
}

# Every docker command talks to the endpoint the current context or
# DOCKER_HOST names, which can be a remote engine over TCP or SSH. Mole reports
# and prunes this Mac only, so each Docker query asks first; `docker context
# inspect` reads local configuration and never dials the engine (#1922).
# Returns 0 for a local unix socket, 1 for docker missing or any other
# endpoint, 2 when the answer is unknown, and a signal status unchanged.
mole_docker_endpoint_is_local() {
    command -v docker > /dev/null 2>&1 || return 1
    # Asked on every call: a docker context use during the run must not leave
    # a later prune trusting an earlier local answer.
    local host="" rc=0
    host=$(run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" docker context inspect --format '{{.Endpoints.docker.Host}}' 2> /dev/null) || rc=$?
    if [[ $rc -ne 0 ]]; then
        mole_rc_signal "$rc" && return "$rc"
        return 2
    fi
    [[ -n "$host" && "$host" != *$'\n'* ]] || return 2
    [[ "$host" == unix:///* ]] && return 0
    return 1
}

# True when a launcher entry provably belongs to a REMOVED Homebrew keg: a
# dangling symlink into Cellar/mole, or a regular file whose brew-written
# SCRIPT_DIR line names a Cellar/mole path that no longer exists (the #1488
# shape: a stale copy survived an upgrade, ran, and failed sourcing its libs).
# A healthy brew link, a healthy brew wrapper, and a manual install (whose
# SCRIPT_DIR points at the config dir, never Cellar) all return 1.
_mole_brew_entry_references_dead_cellar() {
    local entry="$1"
    [[ -n "$entry" ]] || return 1
    local referenced=""
    if [[ -L "$entry" ]]; then
        referenced=$(readlink "$entry" 2> /dev/null) || return 1
        [[ "$referenced" == *"Cellar/mole"* ]] || return 1
        # A resolvable link is healthy; only a dangling link into a removed
        # keg is evidence.
        [[ -e "$entry" ]] && return 1
        return 0
    fi
    [[ -f "$entry" ]] || return 1
    referenced=$(LC_ALL=C sed -n "s|^SCRIPT_DIR='\(.*/Cellar/mole/[^']*\)'.*$|\1|p" "$entry" 2> /dev/null | head -1)
    [[ -n "$referenced" ]] || return 1
    [[ ! -d "$referenced" ]]
}

# After a brew update/upgrade, make sure the launchers in brew's own bin still
# resolve. `brew upgrade` happily reports success (or "already installed")
# while a stale foreign entry keeps shadowing the real one, because brew never
# overwrites files it does not own; only evidence of a DEAD keg authorizes the
# forced relink, so a live manual install is never touched (#1488).
_mole_repair_stale_brew_entries() {
    command -v brew > /dev/null 2>&1 || return 0
    local brew_prefix=""
    brew_prefix=$(brew --prefix 2> /dev/null) || return 0
    [[ -n "$brew_prefix" && -d "$brew_prefix/bin" ]] || return 0

    local entry stale=false
    for entry in "$brew_prefix/bin/mole" "$brew_prefix/bin/mo"; do
        _mole_brew_entry_references_dead_cellar "$entry" && stale=true
    done
    [[ "$stale" == "true" ]] || return 0

    local relink_rc=0
    HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 NONINTERACTIVE=1 \
        run_with_timeout 120 \
        brew link --overwrite mole > /dev/null 2>&1 || relink_rc=$?
    if [[ $relink_rc -eq 0 ]]; then
        echo -e "${GREEN}${ICON_SUCCESS}${NC} Repaired stale launcher, now pointing at the current Homebrew install"
    else
        log_warning "Launcher still points at a removed Homebrew version"
        printf 'Run: brew link --overwrite mole\n' >&2
    fi
}

# The first items of a release's "### Changelog" list, each cut to its title:
# the release notes write every item as "Title: detail".
mole_release_highlight_titles() {
    local body="$1" limit="${2:-4}" line item in_list=false count=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if [[ "$line" == "### Changelog"* ]]; then
            in_list=true
            continue
        fi
        [[ "$in_list" == true ]] || continue
        [[ "$line" == "### "* ]] && break
        [[ "$line" =~ ^[0-9]+\.[[:space:]]+(.+)$ ]] || continue
        item="${BASH_REMATCH[1]}"
        item="${item%%: *}"
        printf '%s\n' "$item"
        count=$((count + 1))
        if [[ $count -ge $limit ]]; then
            break
        fi
    done <<< "$body"
}

# After a stable update, a few lines on what the new version changed, read from
# its published release (maintainer 2026-11-01). Best effort and terminal only:
# offline, a rate limit or a body without the list prints nothing.
mole_print_release_highlights() {
    local version="${1#[Vv]}" body titles title
    [[ -t 1 ]] || return 0
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
    body=$(curl -fsSL --connect-timeout "${MOLE_LOOKUP_CONNECT_TIMEOUT:-2}" --max-time "${MOLE_LOOKUP_MAX_TIME:-3}" \
        "https://api.github.com/repos/tw93/mole/releases/tags/V${version}" 2> /dev/null |
        /usr/bin/plutil -extract body raw -o - - 2> /dev/null) || return 0
    titles=$(mole_release_highlight_titles "$body" 4)
    [[ -n "$titles" ]] || return 0
    printf "What's new in %s\n" "$version"
    while IFS= read -r title; do
        printf '  %s %s\n' "$ICON_LIST" "$title"
    done <<< "$titles"
    printf '  %s\n\n' "${GRAY}https://github.com/tw93/Mole/releases/tag/V${version}${NC}"
}

_mole_homebrew_update_abort() {
    stop_inline_spinner 2> /dev/null
    rm -f "$@" # SAFE: own mktemp scratch files
    echo ""
    exit 130
}

# Show why brew update failed and what to do next; brew upgrade then worked
# from the formula data already on disk.
_mole_print_brew_refresh_failure() {
    local output="$1" status="$2"
    if [[ -n "$output" ]]; then
        printf '%s\n' "$output"
    else
        printf 'brew update exited with status %s\n' "$status"
    fi
    printf 'Fix what brew update reports, then run mo update again.\n'
}

# Update via Homebrew
update_via_homebrew() {
    local current_version="$1"
    local temp_update temp_upgrade
    temp_update=$(mktemp_file "brew_update")
    temp_upgrade=$(mktemp_file "brew_upgrade")

    # Set up trap for interruption (Ctrl+C) with inline cleanup
    trap '_mole_homebrew_update_abort "$temp_update" "$temp_upgrade"' INT TERM

    # Update Homebrew
    if [[ -t 1 ]]; then
        start_inline_spinner "Updating Homebrew..."
    else
        echo "Updating Homebrew..."
    fi

    # Ctrl-C must stop brew at once. When the terminal was handed to brew, the
    # shell sees no SIGINT, only brew's 130, so that status ends the run too.
    local brew_update_timeout=120
    local update_status=0
    HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 NONINTERACTIVE=1 \
        run_with_interruptible_timeout "$brew_update_timeout" brew update > "$temp_update" 2>&1 || update_status=$?
    [[ "$update_status" -ne 130 ]] || _mole_homebrew_update_abort "$temp_update" "$temp_upgrade"

    if [[ -t 1 ]]; then
        stop_inline_spinner
    fi

    # Upgrade Mole
    if [[ -t 1 ]]; then
        start_inline_spinner "Upgrading Mole..."
    else
        echo "Upgrading Mole..."
    fi

    local brew_upgrade_timeout=120
    local upgrade_status=0
    HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 NONINTERACTIVE=1 \
        run_with_interruptible_timeout "$brew_upgrade_timeout" brew upgrade mole > "$temp_upgrade" 2>&1 || upgrade_status=$?
    [[ "$upgrade_status" -ne 130 ]] || _mole_homebrew_update_abort "$temp_update" "$temp_upgrade"

    local upgrade_output update_output=""
    upgrade_output=$(cat "$temp_upgrade")
    # brew upgrade runs with HOMEBREW_NO_AUTO_UPDATE, so after a failed
    # refresh it compares against the formula data already on disk and cannot
    # tell whether a newer Mole was released.
    if [[ "$update_status" -ne 0 ]]; then
        update_output=$(cat "$temp_update" 2> /dev/null || true)
    fi

    if [[ -t 1 ]]; then
        stop_inline_spinner
    fi

    # Clear trap
    trap - INT TERM

    # Cleanup temp files
    # Own mktemp scratch files: safe_remove would log them as cleanup rows.
    rm -f "$temp_update" "$temp_upgrade" # SAFE: own mktemp scratch files

    if [[ "$upgrade_status" -ne 0 ]]; then
        log_error "Homebrew upgrade failed"
        if [[ -n "$upgrade_output" ]]; then
            printf '%s\n' "$upgrade_output" >&2
        else
            printf 'brew upgrade mole exited with status %s\n' "$upgrade_status" >&2
        fi
        return 1
    elif grep -q "already installed" <<< "$upgrade_output"; then
        local installed_version
        installed_version=$(HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 \
            run_with_timeout "$MOLE_TIMEOUT_PKG_LIST_SEC" brew list --versions mole 2> /dev/null | awk '{print $2}')
        [[ -z "$installed_version" ]] && installed_version=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
            mo --version 2> /dev/null | awk '/Mole version/ {print $3; exit}' || true)
        # A failed refresh is reported but does not fail the update: brew
        # update also exits non-zero when an unrelated tap cannot be fetched.
        if [[ "$update_status" -ne 0 ]]; then
            log_warning "Could not refresh Homebrew, so Mole could not check for a version newer than ${installed_version:-$current_version}"
            _mole_print_brew_refresh_failure "$update_output" "$update_status"
        else
            echo ""
            echo -e "${GREEN}${ICON_SUCCESS}${NC} Already on latest version, ${installed_version:-$current_version}"
            echo ""
        fi
    else
        echo "$upgrade_output" | grep -Ev "^(==>|Updating Homebrew|Warning:)" || true
        local new_version
        new_version=$(HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 \
            run_with_timeout "$MOLE_TIMEOUT_PKG_LIST_SEC" brew list --versions mole 2> /dev/null | awk '{print $2}')
        [[ -z "$new_version" ]] && new_version=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
            mo --version 2> /dev/null | awk '/Mole version/ {print $3; exit}' || true)
        echo ""
        if [[ "$update_status" -ne 0 ]]; then
            echo -e "${GREEN}${ICON_SUCCESS}${NC} Updated to ${new_version:-$current_version}"
            log_warning "Could not refresh Homebrew, so this may not be the latest version"
            _mole_print_brew_refresh_failure "$update_output" "$update_status"
        else
            echo -e "${GREEN}${ICON_SUCCESS}${NC} Updated to latest version, ${new_version:-$current_version}"
        fi
        echo ""
        # Record the update before the network highlights fetch, so Ctrl-C
        # during that fetch cannot drop the row for a change already made.
        log_operation "update" "REBUILT" "Homebrew mole" "updated to ${new_version:-unknown}"
        mole_print_release_highlights "${new_version:-}"
    fi

    # Both success shapes can leave a stale foreign launcher shadowing the
    # fresh keg (brew never overwrites files it does not own); heal it while
    # the user is right here asking for an update.
    _mole_repair_stale_brew_entries

    # Clear update cache (suppress errors if cache doesn't exist or is locked)
    rm -f "$HOME/.cache/mole/version_check" "$HOME/.cache/mole/update_message" 2> /dev/null || true
}

# Remove applications from Dock
_mole_dock_sync_cfprefsd() {
    local plist="$1"
    [[ -z "${BATS_TEST_TMPDIR:-}" && "${MOLE_TEST_MODE:-0}" != "1" && "${MOLE_TEST_NO_AUTH:-0}" != "1" ]] || return 0
    [[ -x /usr/bin/defaults ]] || return 0
    /usr/bin/defaults import com.apple.dock "$plist" 2> /dev/null || true
}

_mole_normalize_dock_path() {
    local path="$1"
    path="${path%/}"
    if [[ "$path" == file://localhost/* ]]; then
        path="/${path#file://localhost/}"
        printf -v path '%b' "${path//\%/\\x}"
    elif [[ "$path" == file://* ]]; then
        path="${path#file://}"
        printf -v path '%b' "${path//\%/\\x}"
    fi
    path="${path%/}"
    if [[ "$path" == /System/Volumes/Data/* ]]; then
        path="/${path#/System/Volumes/Data/}"
    fi
    printf '%s' "$path"
}

remove_apps_from_dock() {
    if [[ $# -eq 0 ]]; then
        return 0
    fi

    local -a targets=()
    for arg in "$@"; do
        [[ -n "$arg" ]] && targets+=("$arg")
    done

    if [[ ${#targets[@]} -eq 0 ]]; then
        return 0
    fi

    # Use pure shell (PlistBuddy) to remove items from Dock
    # This avoids dependencies on Python 3 or osascript (AppleScript)
    local plist="$HOME/Library/Preferences/com.apple.dock.plist"
    [[ -f "$plist" ]] || return 0

    # PlistBuddy is at /usr/libexec/PlistBuddy on macOS
    [[ -x /usr/libexec/PlistBuddy ]] || return 0

    local changed=false
    for target in "${targets[@]}"; do
        local app_path="$target"
        local bundle_id=""
        local full_path=""

        if [[ "$target" == *"|"* ]]; then
            app_path="${target%%|*}"
            bundle_id="${target#*|}"
        fi

        if [[ "$app_path" =~ [[:cntrl:]] ]]; then
            debug_log "Skipping dock removal for path with control chars: $app_path"
            continue
        fi

        if [[ -e "$app_path" ]]; then
            if full_path=$(cd "$(dirname "$app_path")" 2> /dev/null && pwd); then
                full_path="$full_path/$(basename "$app_path")"
            else
                continue
            fi
        else
            case "$app_path" in
                ~/*) full_path="$HOME/${app_path#~/}" ;;
                /*) full_path="$app_path" ;;
                *) continue ;;
            esac
        fi

        full_path=$(_mole_normalize_dock_path "$full_path")
        [[ -z "$full_path" ]] && continue

        local dock_array
        for dock_array in persistent-apps persistent-others recent-apps; do
            local i=0
            while true; do
                /usr/libexec/PlistBuddy -c "Print :$dock_array:$i" "$plist" > /dev/null 2>&1 || break

                local url dock_bundle_id
                url=$(/usr/libexec/PlistBuddy -c "Print :$dock_array:$i:tile-data:file-data:_CFURLString" "$plist" 2> /dev/null || echo "")
                dock_bundle_id=$(/usr/libexec/PlistBuddy -c "Print :$dock_array:$i:tile-data:bundle-identifier" "$plist" 2> /dev/null || echo "")

                # Compare whole paths: /Applications/Foo.app is also a substring
                # of ~/Applications/Foo.app. Dock stores percent-encoded URLs.
                local tile_path
                tile_path=$(_mole_normalize_dock_path "$url")

                # A bundle ID match covers a tile left at an older location, but
                # not one that still opens another installed copy of the app.
                if [[ "$tile_path" == "$full_path" ]] ||
                    { [[ -n "$bundle_id" && "$dock_bundle_id" == "$bundle_id" ]] &&
                        [[ -z "$tile_path" || ! -e "$tile_path" ]]; }; then
                    if /usr/libexec/PlistBuddy -c "Delete :$dock_array:$i" "$plist" 2> /dev/null; then
                        changed=true
                        log_operation "${MOLE_CURRENT_COMMAND:-uninstall}" "REMOVED" "$full_path" "dock entry"
                        # After deletion, current index i now points to the next item.
                        continue
                    fi
                fi
                i=$((i + 1))
            done
        done
    done

    if [[ "$changed" == "true" ]]; then
        # Push the updated plist into cfprefsd before restarting Dock so its
        # in-memory cache does not resurrect deleted tiles.
        _mole_dock_sync_cfprefsd "$plist"
        killall Dock 2> /dev/null || true
    fi
}
