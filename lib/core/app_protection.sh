#!/bin/bash
# Mole - Application Protection
# System critical and data-protected application lists

set -euo pipefail

if [[ -n "${MOLE_APP_PROTECTION_LOADED:-}" ]]; then
    return 0
fi
readonly MOLE_APP_PROTECTION_LOADED=1

if [[ -z "${_MOLE_CORE_DIR:-}" ]]; then
    _mole_src="${BASH_SOURCE[0]}"
    _mole_dir="${_mole_src%/*}"
    [[ "$_mole_dir" == "$_mole_src" ]] && _mole_dir="."
    _MOLE_CORE_DIR="$(cd "$_mole_dir" && pwd)"
    unset _mole_src _mole_dir
fi
[[ -z "${MOLE_BASE_LOADED:-}" ]] && source "$_MOLE_CORE_DIR/base.sh"
if [[ -z "${MOLE_TIMEOUT_LOADED:-}" ]]; then
    # shellcheck source=lib/core/timeout.sh
    source "$_MOLE_CORE_DIR/timeout.sh"
fi
if [[ -z "${MOLE_TIMEOUTS_LOADED:-}" ]]; then
    # shellcheck source=lib/core/timeouts.sh
    source "$_MOLE_CORE_DIR/timeouts.sh"
fi

# Declare WHITELIST_PATTERNS if not already set (used by is_path_whitelisted)
if ! declare -p WHITELIST_PATTERNS &> /dev/null; then
    declare -a WHITELIST_PATTERNS=()
fi

# Bundle ID / pattern data is sourced from a sibling file so this file
# stays focused on logic. See app_protection_data.sh for the lists.
# shellcheck source=lib/core/app_protection_data.sh
source "$_MOLE_CORE_DIR/app_protection_data.sh"

# Each protected list joined once into an @(a|b|...) alternation. Clean
# checks every candidate against about 480 patterns; one [[ == ]] on the
# alternation runs that loop in bash's matcher instead of in shell code.
# [[ == ]] reads @(...) without the extglob option. The patterns contain no
# |, ( or ), so the alternation matches exactly what each pattern would.
_MOLE_DATA_PROTECTED_GLOB=""
_MOLE_CLEAN_PROTECTED_GLOB=""
_mole_build_protected_globs() {
    local IFS='|'
    _MOLE_DATA_PROTECTED_GLOB="@(${DATA_PROTECTED_BUNDLES[*]})"
    _MOLE_CLEAN_PROTECTED_GLOB="@(${SYSTEM_CRITICAL_BUNDLES[*]}|${DATA_PROTECTED_BUNDLES[*]})"
}
_mole_build_protected_globs

# True when $1 matches the alternation $2. Bash 3.2 matches in wide
# characters under a UTF-8 locale, which for this pattern costs about 1 MiB
# of peak memory; the patterns are ASCII, so the C locale's byte matching
# gives the same answer. A caller with nocasematch keeps its own locale,
# because case folding of non-ASCII letters depends on it.
_mole_matches_protected_glob() {
    local value="$1"
    local alternation="$2"
    shopt -q nocasematch || local LC_ALL=C
    # shellcheck disable=SC2053 # unquoted RHS is the glob alternation
    [[ "$value" == $alternation ]]
}

# Return 0 when Xcode/build tooling is active, 1 after reliable no-match
# results, and 2 when process ownership cannot be established.
xcode_build_tooling_process_state() {
    mole_pgrep_any -x Xcode -x xcodebuild -x xctest -x XCTRunner \
        -x XCBBuildService -x swift-frontend
}

# Centralized check for critical system components (case-insensitive).
# nocasematch instead of a lowercasing tr: clean asks this once per
# candidate, so a subprocess here cost seconds per run.
is_critical_system_component() {
    local token="$1"
    [[ -z "$token" ]] && return 1

    local restore_nocasematch=false
    if ! shopt -q nocasematch; then
        shopt -s nocasematch
        restore_nocasematch=true
    fi
    local critical=1
    case "$token" in
        *backgroundtaskmanagement* | *loginitems* | *systempreferences* | *systemsettings* | *settings* | *preferences* | *controlcenter* | *biometrickit* | *sfl* | *tcc*)
            critical=0
            ;;
    esac
    if [[ "$restore_nocasematch" == "true" ]]; then
        shopt -u nocasematch
    fi
    return "$critical"
}

# Check if bundle ID matches pattern (glob support)
bundle_matches_pattern() {
    local bundle_id="$1"
    local pattern="$2"

    [[ -z "$pattern" ]] && return 1

    # Use bash [[  ]] for glob pattern matching (works with variables in bash 3.2+)
    # shellcheck disable=SC2053  # allow glob pattern matching
    if [[ "$bundle_id" == $pattern ]]; then
        return 0
    fi
    return 1
}

# Helper to build regex from array (Bash 3.2 compatible - no namerefs)
# $1: Variable name to store result
# $2...: Array elements (passed as expanded list)
build_regex_var() {
    local var_name="$1"
    shift
    local regex=""
    for pattern in "$@"; do
        # Escape dots . -> \.
        local p="${pattern//./\\.}"
        # Convert * to .*
        p="${p//\*/.*}"
        # Start and end anchors
        p="^${p}$"

        if [[ -z "$regex" ]]; then
            regex="$p"
        else
            regex="$regex|$p"
        fi
    done
    # eval: indirect write by name; bash 3.2 has no nameref
    eval "$var_name=\"\$regex\""
}

# Lazy-loaded regex (only built when needed)
APPLE_UNINSTALLABLE_REGEX=""
SYSTEM_CRITICAL_REGEX=""

_ensure_uninstall_regex() {
    if [[ -z "$SYSTEM_CRITICAL_REGEX" ]]; then
        build_regex_var APPLE_UNINSTALLABLE_REGEX "${APPLE_UNINSTALLABLE_APPS[@]}"
        build_regex_var SYSTEM_CRITICAL_REGEX "${SYSTEM_CRITICAL_BUNDLES[@]}"
    fi
}

# Check if application is a protected system component
should_protect_from_uninstall() {
    local bundle_id="$1"

    _ensure_uninstall_regex

    if [[ "$bundle_id" =~ $APPLE_UNINSTALLABLE_REGEX ]]; then
        return 1
    fi

    if [[ "$bundle_id" =~ $SYSTEM_CRITICAL_REGEX ]]; then
        return 0
    fi

    return 1
}

# Print the vendor name when an app must be removed through its official
# uninstaller instead of Mole's generic Trash/delete path.
official_uninstaller_vendor() {
    local bundle_id="${1:-}"
    local display_name="${2:-}"
    local app_path="${3:-}"
    local normalized_bundle normalized_name normalized_path
    normalized_bundle=$(printf '%s' "$bundle_id" | LC_ALL=C tr '[:upper:]' '[:lower:]')
    # The vendor's Mac uninstaller does not cover its iPhone or iPad app, which
    # cannot install the daemons and extensions these id rules are about.
    mole_ios_wrapper_info_plist "$app_path" > /dev/null && normalized_bundle=""
    normalized_name=$(printf '%s' "$display_name" | LC_ALL=C tr '[:upper:]' '[:lower:]')
    normalized_path=$(basename "${app_path:-}")
    normalized_path="${normalized_path%.[aA][pP][pP]}"
    normalized_path=$(printf '%s' "$normalized_path" | LC_ALL=C tr '[:upper:]' '[:lower:]')

    local rule vendor prefixes fragments prefix fragment
    local -a _prefixes _fragments
    for rule in "${OFFICIAL_UNINSTALLER_RULES[@]}"; do
        IFS='|' read -r vendor prefixes fragments <<< "$rule"
        IFS=',' read -r -a _prefixes <<< "$prefixes"
        # A rule may leave a field empty; bash 3.2 under set -u rejects an empty "${arr[@]}".
        for prefix in "${_prefixes[@]+"${_prefixes[@]}"}"; do
            [[ -n "$prefix" && "$normalized_bundle" == "$prefix"* ]] && {
                printf '%s\n' "$vendor"
                return 0
            }
        done

        IFS=',' read -r -a _fragments <<< "$fragments"
        for fragment in "${_fragments[@]+"${_fragments[@]}"}"; do
            if [[ -n "$fragment" ]] &&
                { [[ "$normalized_name" == *"$fragment"* ]] || [[ "$normalized_path" == *"$fragment"* ]]; }; then
                printf '%s\n' "$vendor"
                return 0
            fi
        done
    done

    return 1
}

# Check if application data should be protected during cleanup
should_protect_data() {
    local bundle_id="$1"

    case "$bundle_id" in
        com.apple.* | loginwindow | dock | systempreferences | finder | safari | SiriEntityCache)
            return 0
            ;;
        # CUPS is an OS-provided subsystem with no user-facing app; without this
        # guard `~/Library/Preferences/org.cups.PrintingPrefs.plist` (which holds
        # the default printer and recent printers) looks orphaned. See #731.
        org.cups.*)
            return 0
            ;;
        backgroundtaskmanagement* | keychain* | security* | bluetooth* | wifi* | network* | tcc)
            return 0
            ;;
        notification* | accessibility* | universalaccess* | HIToolbox*)
            return 0
            ;;
        *inputmethod* | *InputMethod* | *IME | textinput* | TextInput*)
            return 0
            ;;
        keyboard* | Keyboard* | inputsource* | InputSource* | keylayout* | KeyLayout*)
            return 0
            ;;
        GlobalPreferences | .GlobalPreferences | org.pqrs.Karabiner*)
            return 0
            ;;
        com.1password.* | com.agilebits.* | com.lastpass.* | com.dashlane.* | com.bitwarden.*)
            return 0
            ;;
        com.jetbrains.* | JetBrains* | com.microsoft.* | com.visualstudio.*)
            return 0
            ;;
        com.sublimetext.* | com.sublimehq.* | Cursor | Claude | ChatGPT | com.openai.codex | Codex | codex-runtimes | Ollama)
            return 0
            ;;
        # Specific match to avoid ShellCheck redundancy warning with com.clash.*
        com.clash.app)
            return 0
            ;;
        com.nssurge.* | com.v2ray.* | com.clash.* | ClashX* | Surge* | Shadowrocket* | Quantumult*)
            return 0
            ;;
        clash-* | Clash-* | *-clash | *-Clash | clash.* | Clash.* | clash_* | *clash-verge* | *Clash-Verge* | clashverge* | ClashVerge*)
            return 0
            ;;
        com.docker.* | com.getpostman.* | com.insomnia.*)
            return 0
            ;;
        com.tencent.* | com.sogou.* | com.baidu.* | com.googlecode.* | im.rime.*)
            # These might have wildcards, check detailed list
            _mole_matches_protected_glob "$bundle_id" "$_MOLE_DATA_PROTECTED_GLOB"
            return
            ;;
    esac

    # Fallback: check against the full DATA_PROTECTED_BUNDLES list
    _mole_matches_protected_glob "$bundle_id" "$_MOLE_DATA_PROTECTED_GLOB"
}

# Endpoint security / EDR / MDM agents (CrowdStrike Falcon, SentinelOne, ESET,
# Jamf, GlobalProtect, Cisco Secure Client) tamper-protect their on-disk state.
# Deleting anything that belongs to them under the per-user Darwin folder -- a
# rebuildable Metal/GPU shader cache (.../C/...), a code-signature clone
# (.../X/<bundle-id>.code_sign_clone), or temp (.../T/...) -- trips sensor tamper
# detection (e.g. CrowdStrike "MacFalconSensorTamper", MITRE T1562.001) that
# corporate security reports as malware. Reclaim is only a few MB, so never touch
# these. The vendor prefixes live in ENDPOINT_SECURITY_BUNDLE_PREFIXES
# (app_protection_data.sh); matching a vendor id anywhere under var/folders is
# protection-only, so a wide match is safe. Shared by should_protect_path() and
# the cache/clone sweeps in lib/clean/system.sh and lib/clean/user.sh.
is_endpoint_security_cache_path() {
    local path="$1"
    # Fast reject: only the per-user Darwin folders are in scope (the real
    # /private/var/folders and its /var/folders symlink form). Anchored to the
    # absolute root so an unrelated ".../var/folders/..." path cannot match.
    case "$path" in
        /private/var/folders/* | /var/folders/*) ;;
        *)
            if ! declare -f _mole_path_is_within_existing_root > /dev/null 2>&1 ||
                ! _mole_path_is_within_existing_root "$path" "/private/var/folders"; then
                return 1
            fi
            ;;
    esac
    local restore_nocasematch=false
    if ! shopt -q nocasematch; then
        shopt -s nocasematch
        restore_nocasematch=true
    fi
    local prefix
    for prefix in "${ENDPOINT_SECURITY_BUNDLE_PREFIXES[@]}"; do
        if [[ "$path" == *"$prefix"* ]]; then
            [[ "$restore_nocasematch" == "true" ]] && shopt -u nocasematch
            return 0
        fi
    done
    [[ "$restore_nocasematch" == "true" ]] && shopt -u nocasematch
    return 1
}

# Licence and activation state that Native Instruments, Avid and PACE (iLok)
# keep in their per-user Darwin cache containers. Shared by should_protect_path()
# and validate_path_for_deletion(), whose /private allowlist returns before the
# general protection check and would otherwise let these through.
is_licence_darwin_cache_path() {
    # Fast reject before lowercasing: this runs for every protection check.
    [[ "$1" == /[Pp][Rr][Ii][Vv][Aa][Tt][Ee]/* ]] || return 1
    local lower_path=""
    mole_ascii_lowercase lower_path "$1"
    case "$lower_path" in
        /private/var/folders/*/c/com.native-instruments* | \
            /private/var/folders/*/c/com.avid.mediacomposer* | \
            /private/var/folders/*/c/com.paceap.eden.iloklicensemanager*)
            return 0
            ;;
    esac
    return 1
}

is_orbstack_runtime_path() {
    local path="$1"
    local restore_nocasematch=false
    if ! shopt -q nocasematch; then
        shopt -s nocasematch
        restore_nocasematch=true
    fi

    local matched=false
    case "$path" in
        */Library/Group\ Containers/*dev.orbstack | */Library/Group\ Containers/*dev.orbstack/* | */.orbstack | */.orbstack/*)
            matched=true
            ;;
    esac

    [[ "$restore_nocasematch" == "true" ]] && shopt -u nocasematch
    [[ "$matched" == "true" ]]
}

# E5RT (Apple's Espresso runtime, behind Vision/TextRecognition) keeps compiled
# model bundles in a com.apple.e5rt.e5bundlecache directory, usually one level
# below the owning app's or daemon's cache directory. A process that already
# resolved that cache does not rebuild it: deleting it under a running app makes
# every later recognition call fail with E5RT Code 13 until the app restarts.
# Reclaims little, breaks visibly, so treat the directory and its immediate
# parent as off limits. Shared by safe_clean() and process_container_cache().
#
# Args: $1 - path to check
# Returns: 0 if the path is or directly holds a compiled model cache
holds_compiled_model_cache() {
    local path="$1"
    [[ -z "$path" ]] && return 1
    if [[ "${path%/}" == *"/com.apple.e5rt.e5bundlecache" ]]; then
        return 0
    fi
    if [[ -d "$path/com.apple.e5rt.e5bundlecache" ]]; then
        return 0
    fi
    return 1
}

# Lowercased HOME with redundant `//` and `/./` folded the way paths are
# before they are compared, so a HOME spelled `/Users/x//` still anchors every
# home-relative arm. Memoized on the HOME value: should_protect_path runs once
# per candidate in hot loops, and this keeps it fork-free.
_MOLE_LOWER_HOME_KEY=""
_MOLE_LOWER_HOME_VALUE=""
_MOLE_LOWER_HOME_SET=false
_mole_lower_home() {
    if [[ "$_MOLE_LOWER_HOME_SET" != true || "$_MOLE_LOWER_HOME_KEY" != "${HOME:-}" ]]; then
        local _home="${HOME:-}" _slash="/" _double_slash="//"
        while [[ "$_home" == *"$_double_slash"* ]]; do
            _home="${_home//$_double_slash/$_slash}"
        done
        while [[ "$_home" == *"/./"* ]]; do
            _home="${_home//\/\.\//$_slash}"
        done
        while [[ "$_home" == */. ]]; do
            _home="${_home%/.}"
        done
        _home="${_home%/}"
        mole_ascii_lowercase _MOLE_LOWER_HOME_VALUE "$_home"
        _MOLE_LOWER_HOME_KEY="${HOME:-}"
        _MOLE_LOWER_HOME_SET=true
    fi
    printf -v "$1" '%s' "$_MOLE_LOWER_HOME_VALUE"
}

# Shared XDG and user-local roots contain state owned by many unrelated tools.
# App display names such as "Local", "Config", or "Cache" can spell these
# roots with different casing, which still resolves to the same directory on a
# default case-insensitive APFS volume. Protect the shared roots themselves but
# not app-specific children such as ~/.config/zed or ~/.local/share/firefox.
_mole_is_shared_home_state_root() {
    local lower_path="" lower_home=""
    mole_ascii_lowercase lower_path "${1%/}"
    _mole_lower_home lower_home
    case "$lower_path" in
        "$lower_home"/.cache | \
            "$lower_home"/.config | \
            "$lower_home"/.local | \
            "$lower_home"/.local/bin | \
            "$lower_home"/.local/lib | \
            "$lower_home"/.local/share | \
            "$lower_home"/.local/state | \
            "$lower_home/library/unity" | "$lower_home/library/application support/epic")
            return 0
            ;;
    esac
    return 1
}

# Steam keeps the user's whole game library (steamapps/common) and per-account
# userdata under this one root, so an uninstall must never offer the root or
# anything inside it, whichever app is being removed. Exact root only: ASCII
# lowercasing covers case-insensitive APFS spellings of the same directory,
# not similarly named siblings. mo clean still reaches the rebuildable caches
# inside it, so callers apply this in uninstall mode only.
_mole_is_steam_library_path() {
    local lower_path="" lower_home=""
    mole_ascii_lowercase lower_path "${1%/}"
    _mole_lower_home lower_home
    case "$lower_path" in
        "$lower_home/library/application support/steam" | \
            "$lower_home/library/application support/steam/"*)
            return 0
            ;;
    esac
    return 1
}

# WeChat's built-in browser keeps one Chromium profile per tab group under
# radium/web/profiles. Only entries inside a profile's HTTP cache and Service
# Worker CacheStorage are regenerable; IndexedDB, WebStorage and the profile
# itself stay protected with the rest of the container.
_is_wechat_web_profile_cache_child() {
    local path="$1"
    local root="$HOME/Library/Containers/com.tencent.xinWeChat/Data/Documents/app_data/radium/web/profiles/"
    local relative="${path#"$root"}"
    [[ "$relative" != "$path" ]] || return 1
    local profile="${relative%%/*}"
    [[ -n "$profile" && "$profile" != "$relative" ]] || return 1
    case "${relative#*/}" in
        Cache/?* | "Service Worker/CacheStorage/"?*) return 0 ;;
    esac
    return 1
}

# Check if a path is protected from deletion
# Centralized logic to protect system settings, control center, and critical apps
#
# In uninstall mode (MOLE_UNINSTALL_MODE=1), only system-critical components are protected.
# Data-protected apps (VPNs, dev tools, etc.) can be uninstalled when user explicitly chooses to.
#
# Args: $1 - path to check
# Returns: 0 if protected, 1 if safe to delete
should_protect_path() {
    local path="$1"
    [[ -z "$path" ]] && return 1

    # Normalize redundant slashes / dot components and lowercase once so APFS
    # case-folding or unnormalized callers cannot bypass path-policy arms.
    local norm_path="$path"
    if [[ "$norm_path" == *"//"* ]]; then
        local _slash="/" _double_slash="//"
        while [[ "$norm_path" == *"$_double_slash"* ]]; do
            norm_path="${norm_path//$_double_slash/$_slash}"
        done
    fi
    if [[ "$norm_path" == *"/./"* || "$norm_path" == */. ]]; then
        local _slash="/"
        while [[ "$norm_path" == *"/./"* ]]; do
            norm_path="${norm_path//\/\.\//$_slash}"
        done
        while [[ "$norm_path" == */. ]]; do
            norm_path="${norm_path%/.}"
            [[ -n "$norm_path" ]] || norm_path="/"
        done
    fi
    local lower_path="" lower_home=""
    mole_ascii_lowercase lower_path "${norm_path%/}"
    [[ -n "$lower_path" ]] || lower_path="/"
    _mole_lower_home lower_home

    # Credential stores never belong in any automated cleanup or uninstall sweep.
    case "$lower_path" in
        */.ssh | */.ssh/* | */.gnupg | */.gnupg/* | */.aws | */.aws/*)
            return 0
            ;;
    esac

    # Local database/session state, installed dependencies and recovery copies are not rebuildable caches.
    # Explicit uninstall retains its separate reviewed-data policy.
    if [[ "${MOLE_UNINSTALL_MODE:-0}" != "1" ]]; then
        case "$lower_path" in
            "$lower_home/.prometheus/data" | "$lower_home/.prometheus/data/"* | \
                "$lower_home/.jupyter/runtime" | "$lower_home/.jupyter/runtime/"* | \
                "$lower_home/.yarn/berry/cache" | "$lower_home/.yarn/berry/cache/"* | \
                "$lower_home/.gitconfig.lock" | "$lower_home/.gitconfig.bak"* | \
                "$lower_home/.config/fish/fish_history.bak"* | \
                "$lower_home/.bash_history.bak"* | "$lower_home/.zsh_history.bak"*)
                return 0
                ;;
            # Chromium extension storage: settings, state, declarative rules and
            # the MV3 service worker scripts. Mole Mac once offered Service
            # Worker/ScriptCache and broke MV3 extensions. No rule lists these;
            # this keeps a future glob from reaching them (Mole CLI (Windows)
            # e4e29c99). Service Worker/CacheStorage stays cleanable.
            */"local extension settings" | */"local extension settings/"* | \
                */"sync extension settings" | */"sync extension settings/"* | \
                */"managed extension settings" | */"managed extension settings/"* | \
                */"extension state" | */"extension state/"* | \
                */"extension rules" | */"extension rules/"* | \
                */"extension scripts" | */"extension scripts/"* | \
                */"service worker/scriptcache" | */"service worker/scriptcache/"* | \
                */"service worker/database" | */"service worker/database/"*)
                return 0
                ;;
        esac
    fi

    if _mole_is_shared_home_state_root "$norm_path"; then
        return 0
    fi

    if [[ "${MOLE_UNINSTALL_MODE:-0}" == "1" ]] && _mole_is_steam_library_path "$norm_path"; then
        return 0
    fi

    local _container_cache_path=false
    local _known_rebuildable_cache_path=false

    # Codex Desktop keeps durable state under Application Support, but these
    # exact Chromium cache leaves under Library/Caches are rebuildable. Only
    # their children are eligible; the profile and leaf directories stay.
    case "$norm_path" in
        "$HOME/Library/Caches/Codex/Default/Cache/"* | \
            "$HOME/Library/Caches/Codex/Default/Code Cache/"* | \
            "$HOME/Library/Caches/Codex/codex-browser-app/Cache/"* | \
            "$HOME/Library/Caches/Codex/codex-browser-app/Code Cache/"*)
            _known_rebuildable_cache_path=true
            ;;
        "$HOME/Library/Caches/ms-playwright-mcp/mcp-"*/Default/*)
            # Playwright MCP profiles hold sign-ins; only the Default cache
            # leaves of exactly one profile segment are rebuildable.
            local _pw_mcp_rest="${norm_path#"$HOME/Library/Caches/ms-playwright-mcp/"}"
            local _pw_mcp_leaf="${_pw_mcp_rest#*/}"
            case "$_pw_mcp_leaf" in
                "Default/Cache/"* | "Default/Code Cache/"* | "Default/GPUCache/"* | \
                    "Default/DawnGraphiteCache/"* | "Default/DawnWebGPUCache/"*)
                    _known_rebuildable_cache_path=true
                    ;;
            esac
            ;;
        "$HOME/Library/Caches/Codex/Default/Partitions/"*/*)
            # One webview partition per MCP app sandbox plus codex-browser-app.
            # Strip exactly one partition segment, so a Cache folder nested
            # deeper, such as under Local Storage, keeps its protection.
            local _codex_partition_leaf="${norm_path#"$HOME/Library/Caches/Codex/Default/Partitions/"*/}"
            case "$_codex_partition_leaf" in
                "Cache/"* | "Code Cache/"*) _known_rebuildable_cache_path=true ;;
            esac
            ;;
    esac

    if is_orbstack_runtime_path "$norm_path"; then
        return 0
    fi

    # 1. Keyword-based matching for system components (case-insensitive via lower_path)
    case "$lower_path" in
        *systemsettings* | *systempreferences* | *controlcenter*)
            return 0
            ;;
        *com.apple.settings* | *com.apple.notes*)
            return 0
            ;;
    esac

    # 2. Protect caches critical for system UI rendering
    # These caches are essential for modern macOS (Sonoma/Sequoia) system UI rendering
    case "$lower_path" in
        # System Settings and Control Center caches (CRITICAL - prevents blank panel bug)
        *com.apple.systempreferences.cache* | *com.apple.settings.cache* | *com.apple.controlcenter.cache*)
            return 0
            ;;
        # Finder and Dock (system essential)
        *com.apple.finder.cache* | *com.apple.dock.cache*)
            return 0
            ;;
        # System XPC services and sandboxed containers
        */library/containers/com.apple.settings* | */library/containers/com.apple.systemsettings* | */library/containers/com.apple.controlcenter*)
            return 0
            ;;
        */library/group\ containers/com.apple.systempreferences* | */library/group\ containers/com.apple.settings*)
            return 0
            ;;
        # OrbStack group containers hold live container filesystem images.
        */library/group\ containers/*dev.orbstack | */library/group\ containers/*dev.orbstack/* | */.orbstack | */.orbstack/*)
            return 0
            ;;
        # Shared file lists for System Settings (macOS Sequoia) - Issue #136
        */com.apple.sharedfilelist/*com.apple.settings* | */com.apple.sharedfilelist/*com.apple.systemsettings* | */com.apple.sharedfilelist/*systempreferences*)
            return 0
            ;;
    esac

    # 3. Extract bundle ID from sandbox paths
    # Matches: .../Library/Containers/bundle.id/...
    # Matches: .../Library/Group Containers/group.id/...
    local _restore_nocasematch=false
    if ! shopt -q nocasematch; then
        shopt -s nocasematch
        _restore_nocasematch=true
    fi
    local _matched_container=false
    local bundle_id=""
    if [[ "$norm_path" =~ /Library/Containers/([^/]+) ]] || [[ "$norm_path" =~ /Library/Group\ Containers/([^/]+) ]]; then
        bundle_id="${BASH_REMATCH[1]}"
        _matched_container=true
    fi
    [[ "$_restore_nocasematch" == "true" ]] && shopt -u nocasematch
    if [[ "$_matched_container" == "true" ]]; then
        # Cache and tmp directories inside containers are regenerable by definition.
        # safe_clean calls explicitly target these; let them through instead of
        # blocking on the blanket com.apple.* match in should_protect_data.
        if [[ "$norm_path" == */Data/Library/Caches/* || "$norm_path" == */Data/tmp/* ||
            "$norm_path" == "$HOME/Library/Containers/com.tencent.xinWeChat/Data/Documents/app_data/log/"* ||
            "$norm_path" == "$HOME/Library/Containers/com.tencent.xinWeChat/Data/.wxapplet/WMPF/"* ]] ||
            _is_wechat_web_profile_cache_child "$norm_path"; then
            _container_cache_path=true
        elif [[ "${MOLE_UNINSTALL_MODE:-0}" != "1" ]] && should_protect_data "$bundle_id"; then
            return 0
        fi
    fi

    # 4. Check for specific hardcoded critical patterns
    case "$lower_path" in
        *com.apple.settings* | *com.apple.systemsettings* | *com.apple.controlcenter* | *com.apple.finder* | *com.apple.dock*)
            return 0
            ;;
        */library/containers/com.apple.mediaanalysisd | */library/containers/com.apple.mediaanalysisd/* | \
            *com.apple.visualintelligence* | \
            */library/caches/sirientitycache | */library/caches/sirientitycache/* | \
            */library/suggestions | */library/suggestions/*)
            return 0
            ;;
    esac

    # 4b. Endpoint security / EDR agent caches (CrowdStrike Falcon, SentinelOne,
    # etc.). Dedicated predicate so the same vendor list is reused by the
    # GPU-cache sweep in lib/clean/system.sh and matches deterministically.
    if is_endpoint_security_cache_path "$norm_path"; then
        return 0
    fi

    # 4c. Licence caches under var/folders, same predicate as the deletion funnel.
    if is_licence_darwin_cache_path "$norm_path"; then
        return 0
    fi

    # 5. Protect critical preference files and user data
    case "$lower_path" in
        */library/preferences/com.apple.dock.plist | */library/preferences/com.apple.finder.plist)
            return 0
            ;;
        # Protect Mole's own runtime logs so cleanup cannot delete its active log targets.
        */library/logs/mole | */library/logs/mole/*)
            return 0
            ;;
        # Codex Crashpad pending crash reports are disposable diagnostics and
        # can accumulate pathologically (measured 623k files / ~50 GiB, #1490).
        # ONLY direct children of the exact pending directory fall through to
        # ordinary policy; anything nested deeper stays protected, and the
        # pending directory itself, its Crashpad siblings (new, completed,
        # attachments, settings.dat), and every other Codex path keep the
        # blanket protection below. The one cleaner for this level is
        # clean_codex_crashpad_pending, which adds age, process, handler,
        # and open-file gates on top.
        */library/application\ support/codex/crashpad/pending/*/*)
            return 0
            ;;
        */library/application\ support/codex/crashpad/pending/?*) ;;
        # Codex Desktop and CLI keep conversation indexes and app state in cache-
        # shaped paths. Default cleanup must not remove those records.
        */library/application\ support/codex | */library/application\ support/codex/* | \
            */library/logs/com.openai.codex | */library/logs/com.openai.codex/* | \
            */.codex/sessions | */.codex/sessions/* | \
            */.codex/auth.json | */.codex/history.jsonl | \
            */.codex/state_*.sqlite | */.codex/logs_*.sqlite | \
            */.codex/session_index.jsonl | */.codex/cache/session_index.jsonl | \
            */.codex/cache/codex_app_directory | */.codex/cache/codex_app_directory/*)
            return 0
            ;;
        # Claude Code keeps every conversation transcript, its file snapshots
        # and the prompt history under ~/.claude. V1.36.3 aged out whole
        # ~/.claude/projects folders as if they were logs; nothing there is
        # rebuildable. Same three entries the Windows CLI protects, plus the
        # exact ~/.claude root so a delete one level up cannot take them along;
        # its other children (~/.claude/worktrees for purge) stay reachable.
        "$lower_home/.claude" | \
            */.claude/projects | */.claude/projects/* | \
            */.claude/file-history | */.claude/file-history/* | \
            */.claude/history.jsonl)
            return 0
            ;;
        # The other AI tool stores Mole Mac's PathGuard refuses: plans, tasks,
        # plugins, skills, memories, attachments, generated images and session
        # archives are user data, not caches. No rule reaches them today.
        */.claude/plans | */.claude/plans/* | */.claude/tasks | */.claude/tasks/* | \
            */.claude/plugins | */.claude/plugins/* | */.claude/skills | */.claude/skills/* | \
            */.claude/backups | */.claude/backups/* | */.claude/paste-cache | */.claude/paste-cache/* | \
            */.codex/archived_sessions | */.codex/archived_sessions/* | \
            */.codex/sqlite | */.codex/sqlite/* | */.codex/memories | */.codex/memories/* | \
            */.codex/attachments | */.codex/attachments/* | \
            */.codex/generated_images | */.codex/generated_images/* | \
            */.codex/computer-use | */.codex/computer-use/* | */.codex/plugins | */.codex/plugins/* | \
            */.grok/sessions | */.grok/sessions/* | \
            */.gemini/antigravity | */.gemini/antigravity/* | */.gemini/tmp | */.gemini/tmp/*)
            return 0
            ;;
        # Bluetooth and WiFi configurations
        */byhost/com.apple.bluetooth.* | */byhost/com.apple.wifi.*)
            return 0
            ;;
        # NetworkExtension stores VPN tunnel state and provider preferences.
        */library/preferences/com.apple.networkextension*.plist)
            return 0
            ;;
        # iCloud Drive - protect user's cloud synced data
        */library/mobile\ documents* | */mobile\ documents*)
            return 0
            ;;
        # High-risk cleanup denylist: these cache/preferences paths are known
        # to contain license, account, plugin, MDM, or system-service state
        # despite cache-like names. Keep this as a protection overlay only; it
        # is not a cleanup allowlist.
        */library/accounts | */library/accounts/* | \
            */library/keychains | */library/keychains/* | \
            */library/mail | */library/mail/* | \
            */library/calendars | */library/calendars/* | \
            */library/contacts | */library/contacts/*)
            return 0
            ;;
        /library/audio/plug-ins/components | /library/audio/plug-ins/components/* | \
            /library/audio/plug-ins/vst | /library/audio/plug-ins/vst/* | \
            /library/audio/plug-ins/vst3 | /library/audio/plug-ins/vst3/* | \
            /library/application\ support/izotope | /library/application\ support/izotope/* | \
            */library/application\ support/izotope | */library/application\ support/izotope/* | \
            /library/application\ support/lasersoft\ imaging | /library/application\ support/lasersoft\ imaging/*)
            return 0
            ;;
        */library/preferences/com.native-instruments* | \
            */library/preferences/com.avid.mediacomposer*.plist | \
            */library/preferences/com.fabfilter.*.[0-9].plist | \
            */library/preferences/com.fabfilter.*.[0-9][0-9].plist | \
            */library/preferences/com.paceap.*.plist)
            return 0
            ;;
        # Playwright MCP keeps persistent browser profiles here, with sign-ins;
        # only the cache leaves marked rebuildable above may go.
        */library/caches/ms-playwright-mcp | */library/caches/ms-playwright-mcp/*)
            [[ "$_known_rebuildable_cache_path" == "true" ]] || return 0
            ;;
        # Browser builds (ms-playwright) and the playwright-go driver
        # (ms-playwright-go) are what Playwright launches, not caches.
        # Coursier keeps sbt's dependency store (v1) and the JDK that
        # `cs setup` points JAVA_HOME at (arc; jvm before Coursier 2.1).
        # Cua Driver's daemon listens on cua-driver.sock here and records its
        # pid beside it; its CLI finds the daemon by that socket, so sweeping
        # the folder leaves a running daemon that `cua-driver status` reports
        # as not running.
        # Zellij serializes every session (contract_version_N/session_info)
        # so an exited or crashed one can be resurrected, and keeps the
        # permissions the user granted each plugin in permissions.kdl.
        # Docker's Secrets Engine listens on a socket here (engine.sock under
        # Docker Desktop, daemon.sock standalone); its clients find it by
        # that path, so sweeping the folder removes it while the engine runs.
        */library/caches/ms-playwright* | \
            */library/caches/camoufox | */library/caches/camoufox/* | \
            */library/caches/cypress | */library/caches/cypress/* | \
            */.cache/puppeteer | */.cache/puppeteer/* | \
            */library/caches/coursier | */library/caches/coursier/* | \
            */library/caches/cua-driver | */library/caches/cua-driver/* | \
            */library/caches/org.zellij-contributors.zellij | */library/caches/org.zellij-contributors.zellij/* | \
            */library/caches/docker-secrets-engine | */library/caches/docker-secrets-engine/* | \
            */library/caches/app.cotypist.cotypist | */library/caches/app.cotypist.cotypist/* | \
            */library/caches/com.displaylink.displaylinkuseragent | */library/caches/com.displaylink.displaylinkuseragent/* | \
            */library/caches/com.lasersoft-imaging.silverfast9 | */library/caches/com.lasersoft-imaging.silverfast9/* | \
            */library/caches/com.lasersoft-imaging.silverfast-9-installer | */library/caches/com.lasersoft-imaging.silverfast-9-installer/* | \
            */library/caches/adobe\ * | \
            */library/caches/*\ adobe* | \
            */library/caches/com.apple.containermanagerd | */library/caches/com.apple.containermanagerd/* | \
            */library/caches/com.apple.homed | */library/caches/com.apple.homed/* | \
            */library/caches/com.apple.ap.adprivacyd | */library/caches/com.apple.ap.adprivacyd/* | \
            */library/caches/familycircle | */library/caches/familycircle/* | \
            */library/caches/com.apple.homekit | */library/caches/com.apple.homekit/* | \
            */library/caches/com.apple.workflowkit.backgroundshortcutrunner.shortcutssandboxcache | */library/caches/com.apple.workflowkit.backgroundshortcutrunner.shortcutssandboxcache/* | \
            */library/caches/com.apple.siriactionsd.shortcutssandboxcache | */library/caches/com.apple.siriactionsd.shortcutssandboxcache/* | \
            */library/caches/com.apple.siri.*)
            return 0
            ;;
        # Google ID store and Clearcut queue. Deleting them while Gemini runs
        # starts an unbounded write loop (#1607).
        */library/caches/gippseudonymousid | */library/caches/gippseudonymousid/* | \
            */library/caches/cctclearcutlogger | */library/caches/cctclearcutlogger/*)
            return 0
            ;;
        # Wallpaper and aerial screen saver assets are user-selected content.
        # Their download-time mtime does not indicate whether they are active,
        # and deleting them forces a large re-download and selection reset.
        */library/application\ support/com.apple.idleassetsd | */library/application\ support/com.apple.idleassetsd/* | \
            */library/application\ support/com.apple.wallpaper | */library/application\ support/com.apple.wallpaper/*)
            return 0
            ;;
        # CoreAudio and audio subsystem caches (issue #553)
        # Cleaning these can cause audio output loss on Intel Macs
        *com.apple.coreaudio* | *com.apple.audio.* | *coreaudiod*)
            return 0
            ;;
    esac

    # 6. Match full path against protected patterns
    # This catches things like /Users/tw93/Library/Caches/Claude when pattern is *Claude*
    # Skip for container cache/tmp paths: bundle ID was already checked in step 3,
    # and critical containers are caught by steps 1/4/5.
    if [[ "$_container_cache_path" != "true" && "$_known_rebuildable_cache_path" != "true" ]]; then
        if [[ "${MOLE_UNINSTALL_MODE:-0}" == "1" ]]; then
            # Uninstall mode: first check if it's an uninstallable Apple app
            for pattern in "${APPLE_UNINSTALLABLE_APPS[@]}"; do
                # shellcheck disable=SC2053 # unquoted RHS is the glob, as in bundle_matches_pattern
                if [[ -n "$pattern" && "$path" == $pattern ]]; then
                    return 1 # Can be uninstalled
                fi
            done
            # Then check system-critical components
            for pattern in "${SYSTEM_CRITICAL_BUNDLES[@]}"; do
                # shellcheck disable=SC2053 # unquoted RHS is the glob, as in bundle_matches_pattern
                if [[ -n "$pattern" && "$path" == $pattern ]]; then
                    return 0
                fi
            done
        else
            # Normal mode (cleanup): protect both system-critical and data-protected bundles
            if _mole_matches_protected_glob "$path" "$_MOLE_CLEAN_PROTECTED_GLOB"; then
                return 0
            fi
        fi

        # 7. Check if the filename itself matches any protected patterns
        # Skip in uninstall mode - user explicitly chose to remove this app
        if [[ "${MOLE_UNINSTALL_MODE:-0}" != "1" ]]; then
            local filename="${path##*/}"
            if should_protect_data "$filename"; then
                return 0
            fi
        fi
    fi

    return 1
}

# Match one path segment $1 against glob/escaped pattern segment $2 without
# letting Bash 3.2 extglob syntax like @(foo) reinterpret literal parentheses.
# With _mole_glob_fold_plain set (is_path_whitelisted does, for an entry with a
# bracket expression), a pattern segment without "[" ignores ASCII letter case.
_mole_glob_segment_matches() {
    local t_seg="$1"
    local p_seg="$2"
    if [[ -n "${_mole_glob_fold_plain:-}" && "$p_seg" != *\[* ]]; then
        mole_ascii_lowercase t_seg "$t_seg"
        mole_ascii_lowercase p_seg "$p_seg"
    fi
    case "$p_seg" in
        *\** | *\?* | *\[* | *\\*) ;;
        *)
            [[ "$t_seg" == "$p_seg" ]]
            return
            ;;
    esac
    [[ "$p_seg" != *\\* && "$t_seg" == "$p_seg" ]] && return 0
    if [[ "$p_seg" == *"("* ]]; then
        local out="" i=0 len=${#p_seg} ch j close_idx
        while ((i < len)); do
            ch="${p_seg:i:1}"
            if [[ "$ch" == "\\" && $((i + 1)) -lt len ]]; then
                out+="${p_seg:i:2}"
                i=$((i + 2))
                continue
            fi
            if [[ "$ch" == "[" ]]; then
                # Only treat "[" as opening a bracket class when an unescaped
                # closing "]" exists later in the segment; otherwise "[" is
                # literal and later "(" characters must still be escaped.
                j=$((i + 1))
                if ((j < len)) && [[ "${p_seg:j:1}" == "!" || "${p_seg:j:1}" == "^" ]]; then
                    j=$((j + 1))
                fi
                if ((j < len)) && [[ "${p_seg:j:1}" == "]" ]]; then
                    j=$((j + 1))
                fi
                close_idx=-1
                while ((j < len)); do
                    if [[ "${p_seg:j:1}" == "\\" && $((j + 1)) -lt len ]]; then
                        j=$((j + 2))
                        continue
                    fi
                    if [[ "${p_seg:j:1}" == "]" ]]; then
                        close_idx=$j
                        break
                    fi
                    j=$((j + 1))
                done
                if ((close_idx >= 0)); then
                    out+="${p_seg:i:close_idx-i+1}"
                    i=$((close_idx + 1))
                    continue
                fi
            fi
            if [[ "$ch" == "(" ]]; then
                out+="\\("
            else
                out+="$ch"
            fi
            i=$((i + 1))
        done
        p_seg="$out"
    fi
    # shellcheck disable=SC2053
    [[ "$t_seg" == $p_seg ]]
}

# Unescape odd backslashes before "/" (e.g. folder\/keep*.dat -> folder/keep*.dat)
# while preserving even backslashes (folder\\/keep*.dat -> literal \ + / separator).
_mole_glob_unescape_slashes() {
    local raw="$1"
    local out="" i=0 len=${#raw} ch
    while ((i < len)); do
        ch="${raw:i:1}"
        if [[ "$ch" == "\\" && $((i + 1)) -lt len ]]; then
            if [[ "${raw:i+1:1}" == "/" ]]; then
                out+="/"
            else
                out+="${raw:i:2}"
            fi
            i=$((i + 2))
            continue
        fi
        out+="$ch"
        i=$((i + 1))
    done
    local _s="/" _d="//"
    while [[ "$out" == *"$_d"* ]]; do
        out="${out//$_d/$_s}"
    done
    [[ "$out" != "/" ]] && out="${out%/}"
    printf '%s\n' "$out"
}

# Match segment arrays _mole_glob_t_segs[ti..] against _mole_glob_p_segs[pi..]
# (exact, parent, or child), resolving "**" across 0+ segments while still
# requiring any trailing suffix segments after "**" to match.
_mole_glob_match_from() {
    local ti="$1"
    local pi="$2"
    local t_len="${#_mole_glob_t_segs[@]}"
    local p_len="${#_mole_glob_p_segs[@]}"

    while ((ti < t_len && pi < p_len)); do
        if [[ "${_mole_glob_p_segs[pi]}" == "**" ]]; then
            while ((pi < p_len)) && [[ "${_mole_glob_p_segs[pi]}" == "**" ]]; do
                pi=$((pi + 1))
            done
            ((pi >= p_len)) && return 0
            local k
            for ((k = ti; k < t_len; k++)); do
                if _mole_glob_match_from "$k" "$pi"; then
                    return 0
                fi
            done
            return 1
        fi

        _mole_glob_segment_matches "${_mole_glob_t_segs[ti]}" "${_mole_glob_p_segs[pi]}" || return 1
        ti=$((ti + 1))
        pi=$((pi + 1))
    done

    return 0
}

# Match normalized absolute path $1 against normalized absolute glob/escaped
# whitelist pattern $2 (exact, parent, or child) segment by segment so "*"
# never crosses "/" and escaped wildcards like keep\* keep child protection.
_mole_glob_path_matches() {
    local target="$1"
    local pattern="$2"
    local p_before_meta="${pattern%%[*?\\[]*}"
    local p_lit_dir="${p_before_meta%/*}"
    local t_rest p_rest

    if [[ -n "$p_lit_dir" ]]; then
        if [[ "$p_lit_dir" == "$target" || "$p_lit_dir" == "$target"/* ]]; then
            return 0
        fi
        [[ "$target" == "$p_lit_dir"/* ]] || return 1
        t_rest="${target#"$p_lit_dir"/}"
        p_rest="${pattern#"$p_lit_dir"/}"
    else
        t_rest="${target#/}"
        p_rest="${pattern#/}"
    fi

    if [[ "/$p_rest/" == *"/**/"* ]]; then
        local -a _mole_glob_t_segs=()
        local -a _mole_glob_p_segs=()
        while [[ "$t_rest" == */* ]]; do
            _mole_glob_t_segs+=("${t_rest%%/*}")
            t_rest="${t_rest#*/}"
        done
        _mole_glob_t_segs+=("$t_rest")
        while [[ "$p_rest" == */* ]]; do
            _mole_glob_p_segs+=("${p_rest%%/*}")
            p_rest="${p_rest#*/}"
        done
        _mole_glob_p_segs+=("$p_rest")
        _mole_glob_match_from 0 0
        return
    fi

    local t_seg p_seg t_done p_done
    while :; do
        if [[ "$p_rest" == */* ]]; then
            p_seg="${p_rest%%/*}"
            p_rest="${p_rest#*/}"
            p_done=0
        else
            p_seg="$p_rest"
            p_done=1
        fi

        if [[ "$t_rest" == */* ]]; then
            t_seg="${t_rest%%/*}"
            t_rest="${t_rest#*/}"
            t_done=0
        else
            t_seg="$t_rest"
            t_done=1
        fi

        _mole_glob_segment_matches "$t_seg" "$p_seg" || return 1

        ((t_done || p_done)) && return 0
    done
}

# WHITELIST_PATTERNS with ASCII letters lowercased, for is_path_whitelisted.
# An entry with a bracket expression stays as written: folding [!A-Z] or
# [[:upper:]] would change what it matches, not just its case. The matcher
# folds its other folders, segment by segment, at match time. Callers assign
# WHITELIST_PATTERNS directly in several places, so the copy is keyed on the
# array's contents: the entries joined with the unit separator, which the
# whitelist loaders reject inside an entry. A list holding one anyway is
# folded again on every call, since its key could match another list.
#
# The first ${#WHITELIST_PATTERNS[@]} items are the entries as written. With $1
# non-empty, the composed spellings of the non-ASCII entries follow them; those
# are built only then, so an ASCII target starts no process.
_MOLE_WHITELIST_FOLD_KEY=""
_MOLE_WHITELIST_FOLD_COMPOSED=""
_MOLE_WHITELIST_FOLDED_PATTERNS=()
_mole_fold_whitelist_patterns() {
    local want_composed="${1:-}"
    local IFS=$'\x1f'
    local key="${#WHITELIST_PATTERNS[@]}"$'\x1f'"${WHITELIST_PATTERNS[*]}"
    [[ -n "$_MOLE_WHITELIST_FOLD_KEY" && "$key" == "$_MOLE_WHITELIST_FOLD_KEY" &&
        (-z "$want_composed" || -n "$_MOLE_WHITELIST_FOLD_COMPOSED") ]] && return 0
    _MOLE_WHITELIST_FOLDED_PATTERNS=()
    local entry folded composed cacheable=1
    local -a composed_entries=()
    for entry in "${WHITELIST_PATTERNS[@]}"; do
        [[ "$entry" == *$'\x1f'* ]] && cacheable=0
        _mole_fold_whitelist_entry folded "$entry"
        _MOLE_WHITELIST_FOLDED_PATTERNS+=("$folded")
        if [[ -n "$want_composed" && "$entry" == *[![:ascii:]]* ]] &&
            _mole_compose_unicode composed "$entry"; then
            _mole_fold_whitelist_entry folded "$composed"
            composed_entries+=("$folded")
        fi
    done
    if [[ ${#composed_entries[@]} -gt 0 ]]; then
        _MOLE_WHITELIST_FOLDED_PATTERNS+=("${composed_entries[@]}")
    fi
    _MOLE_WHITELIST_FOLD_COMPOSED="$want_composed"
    _MOLE_WHITELIST_FOLD_KEY=""
    [[ $cacheable -eq 1 ]] && _MOLE_WHITELIST_FOLD_KEY="$key"
    return 0
}

# Set the variable named $1 to entry $2 as the matcher compares it.
_mole_fold_whitelist_entry() {
    if [[ "$2" == *\[* ]]; then
        printf -v "$1" '%s' "$2"
    else
        mole_ascii_lowercase "$1" "$2"
    fi
}

# Set the variable named $1 to the composed (NFC) spelling of $2. Fails for a
# name that is not valid UTF-8. Not iconv: its UTF-8-MAC rejects a whole path
# that holds an emoji. -C0 keeps an inherited PERL_UNICODE from decoding twice.
_mole_compose_unicode() {
    local _composed_value
    _composed_value=$(printf '%s' "$2" | /usr/bin/perl -C0 -MUnicode::Normalize=NFC -0777 -ne \
        'utf8::decode($_) or exit 1; $_ = NFC($_); utf8::encode($_); print' 2> /dev/null) || return 1
    printf -v "$1" '%s' "$_composed_value"
}

# Check if a path is protected by whitelist patterns
# Args: $1 - path to check
# Returns: 0 if whitelisted, 1 if not
#
# /tmp, /var and /etc are links into /private, and scans report either
# spelling, so such a target is asked under both. The target is respelled
# rather than the entry, whose glob may sit in the very segment that differs
# (/private/*, /v*/log/keep).
is_path_whitelisted() {
    _mole_spelling_whitelisted "$1" && return 0
    case "$1" in
        /[Tt][Mm][Pp] | /[Tt][Mm][Pp]/* | /[Vv][Aa][Rr] | /[Vv][Aa][Rr]/* | /[Ee][Tt][Cc] | /[Ee][Tt][Cc]/*)
            _mole_spelling_whitelisted "/private$1"
            ;;
        /[Pp][Rr][Ii][Vv][Aa][Tt][Ee]/[Tt][Mm][Pp] | /[Pp][Rr][Ii][Vv][Aa][Tt][Ee]/[Tt][Mm][Pp]/* | \
            /[Pp][Rr][Ii][Vv][Aa][Tt][Ee]/[Vv][Aa][Rr] | /[Pp][Rr][Ii][Vv][Aa][Tt][Ee]/[Vv][Aa][Rr]/* | \
            /[Pp][Rr][Ii][Vv][Aa][Tt][Ee]/[Ee][Tt][Cc] | /[Pp][Rr][Ii][Vv][Aa][Tt][Ee]/[Ee][Tt][Cc]/*)
            _mole_spelling_whitelisted "${1:8}"
            ;;
        *) return 1 ;;
    esac
}

_mole_spelling_whitelisted() {
    local target_path="$1"
    [[ -z "$target_path" ]] && return 1

    # Empty whitelist means nothing is protected
    [[ ${#WHITELIST_PATTERNS[@]} -eq 0 ]] && return 1

    # APFS ignores letter case, so ~/code and ~/Code are one folder, and a
    # scan can reach it under a spelling the user never typed (the default
    # project roots list ~/Code). Entries without a bracket expression are
    # matched with ASCII case folded on both sides, as should_protect_path
    # does (I-158). In an entry with a bracket expression, each folder without
    # one ignores case and each folder with one matches exactly. Every path the
    # exact match keeps is still kept, so for a keep rule this only keeps more.
    #
    # APFS also ignores whether a name is composed or decomposed, so a non-ASCII
    # target is compared again, composed, with the composed entries.
    local non_ascii_target=""
    [[ "$target_path" == *[![:ascii:]]* ]] && non_ascii_target=1
    _mole_fold_whitelist_patterns "$non_ascii_target"

    # Normalize path (collapse consecutive slashes, remove trailing slash while
    # preserving "/"). Callers sometimes concat a glob expansion that already
    # ends in `/` with a sub-path that begins with `/`, producing
    # `.../Default//Service Worker/...`. Without collapsing, those never match
    # a whitelist entry written with single separators. See #724.
    #
    # Note: on bash 3.2 (macOS default), `${var//\/\//\/}` leaves a literal
    # backslash in the replacement. Indirect variables sidestep that.
    local _slash_single="/"
    local _slash_double="//"
    local normalized_target="$target_path"
    while [[ "$normalized_target" == *"$_slash_double"* ]]; do
        normalized_target="${normalized_target//$_slash_double/$_slash_single}"
    done
    normalized_target="${normalized_target%/}"
    local exact_target="$normalized_target" folded_target="$normalized_target"
    # Most targets are already lowercase; skip the 26 substitutions for them.
    # The letters are listed, not ranged, so no locale widens the test.
    if [[ "$normalized_target" == *[ABCDEFGHIJKLMNOPQRSTUVWXYZ]* ]]; then
        mole_ascii_lowercase folded_target "$normalized_target"
    fi
    local pattern
    if [[ -z "$normalized_target" ]]; then
        for pattern in "${_MOLE_WHITELIST_FOLDED_PATTERNS[@]}"; do
            [[ "$pattern" == /* ]] && return 0
        done
        return 1
    fi

    local target_prefix
    local target_is_abs=0
    [[ "$normalized_target" == /* ]] && target_is_abs=1

    local check_pattern lit folded_lit folded_head composed_target
    local _mole_glob_fold_plain="" index=0
    for pattern in "${_MOLE_WHITELIST_FOLDED_PATTERNS[@]}"; do
        # The composed entries start here and only meet the composed target.
        if ((index++ == ${#WHITELIST_PATTERNS[@]})); then
            [[ -n "$non_ascii_target" ]] || break
            _mole_compose_unicode composed_target "$exact_target" || break
            exact_target="$composed_target"
            mole_ascii_lowercase folded_target "$composed_target"
        fi
        _mole_glob_fold_plain=""
        if [[ "$pattern" == *\[* ]]; then
            normalized_target="$exact_target"
        else
            normalized_target="$folded_target"
        fi
        target_prefix="${normalized_target}/"
        case "$pattern" in
            "")
                continue
                ;;
            *\?* | *\[* | *\**?*)
                # General glob pattern (?, [, mid-path *, **, or * before suffix).
                check_pattern="$pattern"
                [[ "$check_pattern" == *"\\/"* ]] && check_pattern=$(_mole_glob_unescape_slashes "$check_pattern")
                while [[ "$check_pattern" == *"$_slash_double"* ]]; do
                    check_pattern="${check_pattern//$_slash_double/$_slash_single}"
                done
                check_pattern="${check_pattern%/}"
                if ((target_is_abs)); then
                    [[ "$check_pattern" == /* ]] || continue
                    if [[ "$pattern" == *\[* ]]; then
                        # A folder literally named with brackets (e.g.
                        # "<root>/[client] work/keep") must still protect its
                        # parents and itself even when APFS letter case differs.
                        local folded_literal_pattern
                        mole_ascii_lowercase folded_literal_pattern "$check_pattern"
                        if [[ "$folded_literal_pattern" == "$folded_target" ||
                            "$folded_literal_pattern" == "$folded_target"/* ||
                            "$folded_target" == "$folded_literal_pattern"/* ]]; then
                            return 0
                        fi
                        # Folders without a bracket expression ignore case, as
                        # in a plain entry. The plain folders before the first
                        # wildcard are compared as one prefix, so fold them and
                        # the same length of the target here; the segment
                        # matcher folds the later ones.
                        lit="${check_pattern%%[*?\\[]*}"
                        lit="${lit%/*}"
                        if [[ -n "$lit" ]]; then
                            mole_ascii_lowercase folded_lit "$lit"
                            # folded_target is the whole target folded, so its
                            # head is the target's prefix folded. A target that
                            # is neither under the prefix nor above it can't match.
                            folded_head="${folded_target:0:${#lit}}"
                            if [[ "$folded_head" != "$folded_lit" ]]; then
                                [[ "$folded_lit" == "$folded_target"/* ]] && return 0
                                continue
                            fi
                            check_pattern="$folded_lit${check_pattern:${#lit}}"
                            normalized_target="$folded_head${normalized_target:${#lit}}"
                        fi
                        _mole_glob_fold_plain=1
                        _mole_glob_path_matches "$normalized_target" "$check_pattern" && return 0
                        continue
                    fi
                    if [[ "$check_pattern" != *\\* ]]; then
                        lit="${check_pattern%%[*?[]*}"
                        [[ "$lit" == "$target_prefix"* ]] && return 0
                        [[ "$normalized_target" == "$lit"* ]] || continue
                    fi
                    _mole_glob_path_matches "$normalized_target" "$check_pattern" && return 0
                else
                    [[ "$check_pattern" == /* ]] && continue
                    _mole_glob_segment_matches "$normalized_target" "$check_pattern" && return 0
                fi
                ;;
            *\*)
                # Single trailing "*": handle escaped \* via segment matcher, and
                # common <literal>* rules inline with zero function calls.
                if [[ "$pattern" == *\\* ]]; then
                    check_pattern="$pattern"
                    [[ "$check_pattern" == *"\\/"* ]] && check_pattern=$(_mole_glob_unescape_slashes "$check_pattern")
                    while [[ "$check_pattern" == *"$_slash_double"* ]]; do
                        check_pattern="${check_pattern//$_slash_double/$_slash_single}"
                    done
                    if ((target_is_abs)); then
                        [[ "$check_pattern" == /* ]] || continue
                        _mole_glob_path_matches "$normalized_target" "$check_pattern" && return 0
                    else
                        [[ "$check_pattern" == /* ]] && continue
                        _mole_glob_segment_matches "$normalized_target" "$check_pattern" && return 0
                    fi
                    continue
                fi
                lit="${pattern%\*}"
                while [[ "$lit" == *"$_slash_double"* ]]; do
                    lit="${lit//$_slash_double/$_slash_single}"
                done
                if ((target_is_abs)); then
                    [[ "$lit" == /* ]] || continue
                    if [[ "$normalized_target" == "$lit"* || "$lit" == "$target_prefix"* ]]; then
                        return 0
                    fi
                else
                    [[ "$lit" == /* ]] && continue
                    [[ "$normalized_target" == "$lit"* ]] && return 0
                fi
                ;;
            *)
                # Hot non-glob fast path (including literal backslashes like foo\ or escaped\/item.dat).
                check_pattern="$pattern"
                while [[ "$check_pattern" == *"$_slash_double"* ]]; do
                    check_pattern="${check_pattern//$_slash_double/$_slash_single}"
                done
                check_pattern="${check_pattern%/}"
                if [[ -z "$check_pattern" ]]; then
                    ((target_is_abs)) && return 0
                    continue
                fi
                if [[ "$normalized_target" == "$check_pattern" ||
                    "$check_pattern" == "$target_prefix"* ||
                    "$normalized_target" == "$check_pattern"/* ]]; then
                    return 0
                fi
                ;;
        esac
    done

    return 1
}

_mole_uninstall_lower() {
    # bin/uninstall.sh exports LC_ALL=C, where only ASCII letters change.
    # Avoid starting tr for every name in a shared folder.
    if [[ "${LC_ALL:-}" == C ]]; then
        local lowered
        mole_ascii_lowercase lowered "${1:-}"
        printf '%s' "$lowered"
        return
    fi
    printf '%s' "${1:-}" | /usr/bin/tr '[:upper:]' '[:lower:]'
}

_mole_uninstall_is_common_app_name() {
    local lower_name
    lower_name=$(_mole_uninstall_lower "${1:-}")
    case "$lower_name" in
        music | notes | photos | finder | safari | preview | calendar | contacts | messages | \
            reminders | clock | weather | stocks | books | news | podcasts | voice | files | \
            store | system | helper | agent | daemon | service | update | sync | backup | \
            cloud | manager | monitor | server | client | worker | runner | launcher | \
            driver | plugin | extension | widget | utility)
            return 0
            ;;
    esac
    return 1
}

_mole_uninstall_vendor_product_tokens() {
    local bundle_id="${1:-}"
    mole_is_reverse_dns_bundle_id "$bundle_id" || return 1

    local product_token="${bundle_id##*.}"
    local without_product="${bundle_id%.*}"
    local vendor_token="${without_product##*.}"

    [[ "$vendor_token" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{2,}$ ]] || return 1
    [[ "$product_token" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{2,}$ ]] || return 1

    printf '%s|%s\n' "$vendor_token" "$product_token"
}

_mole_uninstall_name_variant_matches() {
    local candidate_lower="$1"
    shift

    local variant
    for variant in "$@"; do
        [[ -n "$variant" ]] || continue
        if [[ "$candidate_lower" == "$variant" ||
            "$candidate_lower" == "$variant "* ||
            "$candidate_lower" == "$variant-"* ||
            "$candidate_lower" == "${variant}_"* ||
            "$candidate_lower" == "$variant."* ]]; then
            return 0
        fi
    done

    return 1
}

# IDEs glue a year and version to their product name. A bare prefix also
# claims sibling products and backups, which an uninstall does not own.
_mole_uninstall_versioned_product_matches() {
    local leaf="$1" product="$2"
    [[ -n "$product" ]] || return 1
    [[ "$leaf" == "$product" ]] && return 0
    [[ "$leaf" == "$product"* ]] || return 1
    local version="${leaf#"$product"}"
    [[ "$version" =~ ^[0-9]{4}(\.[0-9]+)+$ ]]
}

# Materialize a completed, bounded find before any uninstall plan consumes it.
# Process substitution hides the producer status and can expose a partial
# prefix after timeout. A failed ordinary find therefore contributes no
# candidates for that root, while timeout/signal cancellation still aborts the
# whole plan. This keeps an unreadable best-effort leftovers root from blocking
# removal of the exact app the user selected without ever consuming partial
# discovery output.
_mole_uninstall_materialize_find0() {
    local output_file="$1"
    shift

    : > "$output_file" || return 1
    local scan_timeout="$MOLE_TIMEOUT_MEDIUM_PROBE_SEC"
    if [[ -n "${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-}" ]]; then
        scan_timeout=$(_mole_timeout_with_deadline "$scan_timeout" \
            "$_MOLE_UNINSTALL_DISCOVERY_DEADLINE") || return $?
    fi
    local scan_rc=0
    run_with_timeout "$scan_timeout" find \
        "$@" < /dev/null > "$output_file" 2> /dev/null || scan_rc=$?
    if [[ $scan_rc -ne 0 ]]; then
        : > "$output_file" || true
        if mole_rc_timeout_or_signal "$scan_rc"; then
            return "$scan_rc"
        fi
        debug_log "Skipping incomplete uninstall discovery root: ${1:-unknown}"
        return 0
    fi
    return 0
}

# Exact bundle-ID filenames identify the app's own agent. Other labels need a
# readable plist whose launchd program resolves inside the selected bundle;
# name matches and text mentions do not establish that ownership. Callers
# recheck before teardown and removal. Returns 0 for owned, 1 for unproven,
# or the timeout/signal status of a bounded plist probe.
mole_uninstall_launch_agent_owned_by_app() {
    local plist="$1"
    local bundle_id="$2"
    local app_path="$3"

    case "${plist%/*}" in
        "$HOME"/Library/LaunchAgents | /Library/LaunchAgents | /Library/LaunchDaemons) ;;
        *) return 1 ;;
    esac
    [[ "$plist" == *.plist ]] || return 1
    [[ -f "$plist" && ! -L "$plist" ]] || return 1
    [[ "${plist##*/}" != com.apple.* ]] || return 1
    if mole_is_reverse_dns_bundle_id "$bundle_id" &&
        [[ "${plist##*/}" == "$bundle_id.plist" ]]; then
        return 0
    fi
    [[ "$app_path" == /* && "$app_path" != / ]] || return 1

    local deadline="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_QUICK_DETECT_SEC))}"
    local timeout=""
    timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        "$deadline") || return $?
    local program="" probe_rc=0
    program=$(run_with_timeout "$timeout" plutil -extract Program raw \
        "$plist" 2> /dev/null) || probe_rc=$?
    mole_rc_timeout_or_signal "$probe_rc" && return "$probe_rc"
    if [[ $probe_rc -ne 0 ]]; then
        timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
            "$deadline") || return $?
        probe_rc=0
        program=$(run_with_timeout "$timeout" plutil -extract \
            ProgramArguments.0 raw "$plist" 2> /dev/null) || probe_rc=$?
        mole_rc_timeout_or_signal "$probe_rc" && return "$probe_rc"
        [[ $probe_rc -eq 0 ]] || return 1
    fi

    [[ "$program" == "$app_path"/* &&
        ! "$program" =~ (^|/)\.\.(\/|$) &&
        ! "$program" =~ [[:cntrl:]] ]] || return 1
    if [[ -d "$app_path" ]]; then
        [[ -f "$program" && ! -L "$program" ]] || return 1
        local app_root="" program_parent=""
        app_root=$(cd -P "$app_path" 2> /dev/null && pwd -P) || return 1
        program_parent=$(cd -P "${program%/*}" 2> /dev/null && pwd -P) || return 1
        [[ "$program_parent" == "$app_root" ||
            "$program_parent" == "$app_root"/* ]] || return 1
    fi
    return 0
}

find_vendor_nested_app_paths() {
    local bundle_id="$1"
    local app_name="$2"
    shift 2
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"

    [[ -n "$app_name" && ${#app_name} -ge 4 ]] || return 0
    _mole_uninstall_is_common_app_name "$app_name" && return 0

    local token_pair
    token_pair=$(_mole_uninstall_vendor_product_tokens "$bundle_id" 2> /dev/null) || return 0
    local vendor_token product_token
    IFS='|' read -r vendor_token product_token <<< "$token_pair"

    local domain_vendor="" domain_vendor_lower="" domain_vendor_compact=""
    local after_tld="${bundle_id#*.}"
    if [[ "$after_tld" == *.* ]]; then
        domain_vendor="${after_tld%%.*}"
        if [[ "$domain_vendor" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{2,}$ ]]; then
            domain_vendor_lower=$(_mole_uninstall_lower "$domain_vendor")
            domain_vendor_compact="${domain_vendor_lower//[ -]/}"
        fi
    fi

    local vendor_lower vendor_compact product_lower app_lower nospace_lower hyphen_lower underscore_lower
    vendor_lower=$(_mole_uninstall_lower "$vendor_token")
    vendor_compact="${vendor_lower//[ -]/}"
    product_lower=$(_mole_uninstall_lower "$product_token")
    app_lower=$(_mole_uninstall_lower "$app_name")
    nospace_lower=$(_mole_uninstall_lower "${app_name// /}")
    hyphen_lower=$(_mole_uninstall_lower "${app_name// /-}")
    underscore_lower=$(_mole_uninstall_lower "${app_name// /_}")

    local scan_file=""
    scan_file=$(create_temp_file) || return 1
    local -a matched_paths=()
    local root candidate parent_dir parent_base parent_lower parent_compact child_base child_lower product_variant
    for root in "$@"; do
        [[ -d "$root" ]] || continue
        local scan_rc=0
        _mole_uninstall_materialize_find0 "$scan_file" "$root" \
            -mindepth 2 -maxdepth 2 -type d -print0 || scan_rc=$?
        if [[ $scan_rc -ne 0 ]]; then
            rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$scan_rc"
        fi
        while IFS= read -r -d '' candidate; do
            parent_dir="${candidate%/*}"
            parent_base="${parent_dir##*/}"
            mole_ascii_lowercase parent_lower "$parent_base"
            parent_compact="${parent_lower//[ -]/}"
            # The bundle id's last word names the product only under the word
            # before it. Under the domain's folder that word may be another
            # app's name (com.acme.writer.studio beside com.acme.studio), so
            # that match rests on the app's own name alone.
            if [[ "$parent_lower" == "$vendor_lower" ]] ||
                [[ ${#vendor_compact} -ge 4 && "$parent_compact" == "$vendor_compact" ]]; then
                product_variant="$product_lower"
            elif [[ -n "$domain_vendor_lower" && "$parent_lower" == "$domain_vendor_lower" ]] ||
                [[ ${#domain_vendor_compact} -ge 4 && "$parent_compact" == "$domain_vendor_compact" ]]; then
                product_variant=""
            else
                continue
            fi

            child_base="${candidate##*/}"
            # The result is one path per line: a newline in a name splits it,
            # and a name that is only a newline leaves the vendor folder itself.
            [[ "$child_base" != *$'\n'* ]] || continue
            child_lower=$(_mole_uninstall_lower "$child_base")
            # A name that failed to lowercase would equal an empty variant.
            [[ -n "$child_lower" ]] || continue
            # Whole names only: a longer name can belong to a sibling product
            # ("MAMP PRO" beside "MAMP"), even after that product was removed.
            if [[ "$child_lower" == "$app_lower" || "$child_lower" == "$nospace_lower" ||
                "$child_lower" == "$hyphen_lower" || "$child_lower" == "$underscore_lower" ||
                "$child_lower" == "$product_variant" ]]; then
                matched_paths+=("$candidate")
            fi
        done < "$scan_file"
    done
    rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    if [[ ${#matched_paths[@]} -gt 0 ]]; then
        printf '%s\n' "${matched_paths[@]}" | sort -u
    fi
}

find_shared_app_paths() {
    local bundle_id="$1"
    local app_name="$2"
    shift 2
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"

    local product_token=""
    local token_pair
    if token_pair=$(_mole_uninstall_vendor_product_tokens "$bundle_id" 2> /dev/null); then
        IFS='|' read -r _ product_token <<< "$token_pair"
    fi

    # A localized display name can be short or non-Latin ("UU远程", four
    # characters) while the folder carries the unlocalized product name
    # (/Users/Shared/UURemote, bundle id com.netease.uuremote), which an
    # English locale already reached through the name. Such a name still
    # reaches the folder through the product token alone, held to the same
    # length and common-name gate (Mole Mac alternateIdentityPatterns).
    # A common display name ("Music", "Files") stops discovery instead: its
    # product token is just as generic and /Users/Shared/Audio is not its own.
    _mole_uninstall_is_common_app_name "$app_name" && return 0
    local name_usable=true
    if [[ -z "$app_name" || ${#app_name} -lt 5 ]]; then
        name_usable=false
    fi
    if [[ "$name_usable" != "true" ]]; then
        [[ ${#product_token} -ge 5 ]] || return 0
        _mole_uninstall_is_common_app_name "$product_token" && return 0
        # Platform words name no product on their own (com.thebrowser.Browser,
        # com.vendor.desktop), so they never stand in for the display name.
        case "$(_mole_uninstall_lower "$product_token")" in
            browser | desktop | macos | application | mac-app | macapp | osx-app) return 0 ;;
        esac
    fi

    local app_lower="" nospace_lower="" hyphen_lower="" underscore_lower="" product_lower
    if [[ "$name_usable" == "true" ]]; then
        app_lower=$(_mole_uninstall_lower "$app_name")
        nospace_lower=$(_mole_uninstall_lower "${app_name// /}")
        hyphen_lower=$(_mole_uninstall_lower "${app_name// /-}")
        underscore_lower=$(_mole_uninstall_lower "${app_name// /_}")
    fi
    product_lower=$(_mole_uninstall_lower "$product_token")

    local scan_file=""
    scan_file=$(create_temp_file) || return 1
    local -a matched_paths=()
    local root candidate base lower_base
    for root in "$@"; do
        [[ -d "$root" ]] || continue
        local scan_rc=0
        _mole_uninstall_materialize_find0 "$scan_file" "$root" \
            -mindepth 1 -maxdepth 1 -print0 || scan_rc=$?
        if [[ $scan_rc -ne 0 ]]; then
            rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$scan_rc"
        fi
        while IFS= read -r -d '' candidate; do
            base="${candidate##*/}"
            lower_base=$(_mole_uninstall_lower "$base")
            if [[ "$name_usable" != "true" ]]; then
                # The product token alone names only its exact folder, never
                # "<token> Data" or "<token>-cache" (com.vendor.player).
                [[ "$lower_base" == "$product_lower" ]] && matched_paths+=("$candidate")
                continue
            fi
            if _mole_uninstall_name_variant_matches "$lower_base" \
                "$app_lower" "$nospace_lower" "$hyphen_lower" "$underscore_lower" "$product_lower"; then
                matched_paths+=("$candidate")
            fi
        done < "$scan_file"
    done
    rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    if [[ ${#matched_paths[@]} -gt 0 ]]; then
        printf '%s\n' "${matched_paths[@]}" | sort -u
    fi
}

# Return 0 when `path` looks like a dotdir / XDG state directory belonging to
# a standalone CLI tool shipped independently of any same-named GUI app.
# find_app_files uses this to skip candidates that would otherwise nuke
# unrelated CLI state when uninstalling a same-named GUI app (#993).
#
# Lowercase comparison so case-insensitive APFS (~/.Claude vs ~/.claude) is
# handled. Scope is restricted to four well-known parents so we never skip
# legitimate non-dotdir locations.
#
# The deny-list is inlined rather than read from an array because bats 1.x
# does not carry readonly arrays from setup() into the @test body, and a
# regression in any of these names is destructive enough that we never want
# the safeguard to silently no-op in a fresh subshell.
_path_belongs_to_independent_cli() {
    local path="$1"
    [[ -z "$path" ]] && return 1

    local base parent lc_name
    base="${path##*/}"
    parent="${path%/*}"
    lc_name=$(printf '%s' "${base#.}" | /usr/bin/tr '[:upper:]' '[:lower:]')
    [[ -z "$lc_name" ]] && return 1

    case "$lc_name" in
        # Standalone CLI tools shipped independently of a same-named GUI app:
        # never delete their dotdirs when uninstalling the GUI namesake.
        # Issue #993: uninstalling Claude.app wiped ~/.claude (Claude Code CLI),
        # OpenCode.app wiped ~/.local/share/opencode. Kiro IDE shares ~/.kiro
        # and XDG kiro folders with Kiro Crew and kiro-cli. Case-insensitive
        # APFS makes the collision worse. Add new GUI/CLI namesakes here.
        claude | opencode | codex | gemini | kiro) ;;
        *) return 1 ;;
    esac

    case "$parent" in
        "$HOME" | "$HOME/.config" | "$HOME/.local/share" | "$HOME/.cache")
            return 0
            ;;
    esac
    return 1
}

# Metadata-backed leftovers use the same bounded owner probe at discovery
# and immediately before their individual sink. A missing answer never owns it.
mole_uninstall_jetbrains_selector() {
    local app_path="$1" bundle_id="$2" selector="" rc=0 timeout=""
    mole_ascii_lowercase bundle_id "$bundle_id"
    [[ "$bundle_id" == com.jetbrains.* && -f "$app_path/Contents/Info.plist" &&
        ! -L "$app_path/Contents/Info.plist" ]] || return 1
    timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        "${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_QUICK_DETECT_SEC))}") || return 1
    selector=$(run_with_timeout "$timeout" /usr/libexec/PlistBuddy \
        -c 'Print :JVMOptions:Properties:idea.paths.selector' \
        "$app_path/Contents/Info.plist" 2> /dev/null) || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 && "$selector" =~ ^[A-Za-z][A-Za-z0-9]*[0-9]{4}\.[0-9]+([.][0-9]+)?$ ]] || return 1
    printf '%s\n' "$selector"
}

mole_uninstall_uuid_container_owned() {
    local path="$1" bundle_id="$2" name="${1##*/}"
    [[ "${path%/*}" == "$HOME/Library/Containers" && -d "$path" && ! -L "$path" ]] || return 1
    [[ "$name" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || return 1
    mole_is_reverse_dns_bundle_id "$bundle_id" || return 1
    local metadata="$path/.com.apple.containermanagerd.metadata.plist"
    [[ -f "$metadata" && ! -L "$metadata" ]] || return 1
    local owner="" timeout="" rc=0
    timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        "${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_QUICK_DETECT_SEC))}") || return 1
    owner=$(run_with_timeout "$timeout" /usr/bin/plutil -extract MCMMetadataIdentifier raw "$metadata" 2> /dev/null) || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 && "$owner" == "$bundle_id" ]]
}

mole_uninstall_native_manifest_owned() {
    local path="$1" app_path="$2"
    [[ "${path%/*}" == "$HOME/Library/Application Support/"*/NativeMessagingHosts &&
        "$path" == *.json && -f "$path" && ! -L "$path" &&
        "$app_path" == /*.app && ! "$app_path" =~ [[:cntrl:]] ]] || return 1
    local bytes="" host="" timeout="" rc=0
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_QUICK_DETECT_SEC))}"
    timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        "$_MOLE_UNINSTALL_DISCOVERY_DEADLINE") || return 1
    bytes=$(run_with_timeout "$timeout" "$STAT_BSD" -f%z "$path" 2> /dev/null) || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 && "$bytes" =~ ^[0-9]+$ && ${#bytes} -le 5 && "$bytes" -le 65536 ]] || return 1
    timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        "$_MOLE_UNINSTALL_DISCOVERY_DEADLINE") || return 1
    host=$(run_with_timeout "$timeout" /usr/bin/plutil -extract path raw "$path" 2> /dev/null) || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 && "$host" == "$app_path"/* &&
        ! "$host" =~ (^|/)\.\.(/|$) && ! "$host" =~ [[:cntrl:]] ]] || return 1
    # While the bundle exists, prove the executable's physical parent too.
    # After its move the reviewed manifest hash pins this same launch target.
    if [[ -d "$app_path" ]]; then
        [[ -f "$host" && ! -L "$host" ]] || return 1
        local app_root="" host_parent=""
        app_root=$(cd -P "$app_path" 2> /dev/null && pwd -P) || return 1
        host_parent=$(cd -P "${host%/*}" 2> /dev/null && pwd -P) || return 1
        [[ "$host_parent" == "$app_root" || "$host_parent" == "$app_root"/* ]] || return 1
    fi
}

_mole_uninstall_embedded_bundle_ids() {
    local app_path="${1:-}"
    local primary_bundle_id="${2:-}"
    local max_info_plists=128
    local scanned=0
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"

    [[ -n "$app_path" && -d "$app_path/Contents" ]] || return 0
    [[ "$app_path" == /* && "$app_path" != *$'\n'* && "$app_path" != *"/.."* ]] || return 0

    local scan_file=""
    scan_file=$(create_temp_file) || return 1
    local scan_rc=0
    _mole_uninstall_materialize_find0 "$scan_file" "$app_path/Contents" \
        -maxdepth 12 -type f -path "*/Contents/Info.plist" -print0 || scan_rc=$?
    if [[ $scan_rc -ne 0 ]]; then
        rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return "$scan_rc"
    fi

    local -a embedded_ids=()
    local info bundle_root bundle_name ext embedded_id own_helper_only own_lower id_lower
    mole_ascii_lowercase own_lower "$primary_bundle_id"
    while IFS= read -r -d '' info; do
        scanned=$((scanned + 1))
        [[ $scanned -le $max_info_plists ]] || break

        bundle_root="${info%/Contents/Info.plist}"
        [[ "$bundle_root" != "$app_path" ]] || continue
        bundle_name="${bundle_root##*/}"
        # Extensions are ASCII; an unexpected byte only fails the match below.
        mole_ascii_lowercase ext "${bundle_name##*.}"

        # A helper app anywhere else (Electron keeps them in Frameworks) counts
        # only under the app's own <bundle id>.helper name: an app may embed
        # another product whole.
        own_helper_only=false
        case "$ext" in
            xpc | appex) ;;
            app)
                case "$bundle_root" in
                    "$app_path/Contents/Library/LoginItems/"* | "$app_path/Contents/Preferences/"*) ;;
                    *) own_helper_only=true ;;
                esac
                ;;
            *) continue ;;
        esac

        embedded_id=$(plutil -extract CFBundleIdentifier raw "$info" 2> /dev/null || true)
        mole_is_reverse_dns_bundle_id "$embedded_id" || continue
        [[ "$embedded_id" == "$primary_bundle_id" ]] && continue
        if [[ "$own_helper_only" == true ]]; then
            mole_ascii_lowercase id_lower "$embedded_id"
            [[ "$id_lower" == "$own_lower.helper" || "$id_lower" == "$own_lower.helper."* ]] || continue
        fi
        # Shared framework services are not owned by every app that embeds them.
        case "$embedded_id" in
            org.sparkle-project.*)
                continue
                ;;
        esac
        embedded_ids+=("$embedded_id")
    done < "$scan_file"
    rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    if [[ ${#embedded_ids[@]} -gt 0 ]]; then
        printf '%s\n' "${embedded_ids[@]}" | sort -u
    fi
}

# Locate files associated with an application
# PlayCover installs each iOS app as a flat bundle named <bundle-id>.app inside
# its own container, and links a launcher alias into ~/Applications/PlayCover
# whose every entry is a symlink back into that bundle (#1715).
mole_playcover_apps_dir() {
    printf '%s\n' "$HOME/Library/Containers/io.playcover.PlayCover/Applications"
}

# 0 when app_path is an installed PlayCover bundle: a real directory directly
# in PlayCover's Applications dir with a root Info.plist and no Contents/.
mole_is_playcover_app() {
    local app_path="$1"
    [[ "${app_path%/*}" == "$HOME/Library/Containers/io.playcover.PlayCover/Applications" ]] || return 1
    [[ -d "$app_path" && ! -L "$app_path" ]] || return 1
    [[ -f "$app_path/Info.plist" && ! -L "$app_path/Info.plist" ]] || return 1
    [[ ! -e "$app_path/Contents" && ! -L "$app_path/Contents" ]]
}

# Print the Info.plist of an iPhone or iPad app from the App Store. The bundle
# has no Contents/; the real app sits at Wrapper/<name>.app (#1339). Two wrapped
# apps would leave the identity ambiguous, so that shape stays unknown.
mole_ios_wrapper_info_plist() {
    local app_path="$1" wrapped="" found=""
    [[ -n "$app_path" && ! -e "$app_path/Contents" && ! -L "$app_path/Contents" ]] || return 1
    for wrapped in "$app_path"/Wrapper/*.[aA][pP][pP]/Info.plist; do
        [[ -f "$wrapped" ]] || continue
        [[ -z "$found" ]] || return 1
        found="$wrapped"
    done
    [[ -n "$found" ]] || return 1
    printf '%s\n' "$found"
}

# Prints the installed bundle a PlayCover launcher alias points at. Only a real
# directory directly in ~/Applications/PlayCover qualifies, and every link in it
# must point at the same-named entry of one installed bundle. Info.plist is a
# link in older aliases and a copy since PlayCover's macOS 27 change
# (LaunchServices refuses to open the alias while it is a link); a copy must
# carry the bundle's id. A Finder .DS_Store is the other regular file tolerated.
mole_playcover_alias_target() {
    local alias_path="$1"
    [[ "${alias_path%/*}" == "$HOME/Applications/PlayCover" ]] || return 1
    [[ -d "$alias_path" && ! -L "$alias_path" && -e "$alias_path/Info.plist" ]] || return 1

    local target="" entry link name
    for entry in "$alias_path"/* "$alias_path"/.[!.]* "$alias_path"/..?*; do
        [[ -L "$entry" ]] || continue
        link=$(readlink "$entry" 2> /dev/null) || return 1
        name="${entry##*/}"
        [[ "$link" == /*"/$name" ]] || return 1
        if [[ -z "$target" ]]; then
            target="${link%/"$name"}"
        elif [[ "$link" != "$target/$name" ]]; then
            return 1
        fi
    done
    [[ -n "$target" ]] && mole_is_playcover_app "$target" || return 1

    local alias_id="" bundle_id=""
    for entry in "$alias_path"/* "$alias_path"/.[!.]* "$alias_path"/..?*; do
        [[ -e "$entry" && ! -L "$entry" ]] || continue
        case "${entry##*/}" in
            .DS_Store) [[ -f "$entry" ]] && continue ;;
            Info.plist)
                if [[ -f "$entry" ]]; then
                    alias_id=$(plutil -extract CFBundleIdentifier raw "$entry" 2> /dev/null || echo "")
                    bundle_id=$(plutil -extract CFBundleIdentifier raw "$target/Info.plist" 2> /dev/null || echo "")
                    [[ -n "$alias_id" && "$alias_id" == "$bundle_id" ]] && continue
                fi
                ;;
        esac
        return 1
    done
    printf '%s\n' "$target"
}

# Whether another build of an app family is installed: the stable app
# ("Zed.app"), a channel ("Zed Nightly.app") or a second copy of the same name
# in /Applications or ~/Applications, other than the app being removed. Its
# name-derived folders ("Application Support/Zed") are that build's data too,
# so an uninstall must not take them (Mole Mac RemnantScanner
# markingDefaultSelectableData). Only ever narrows what is removed.
_mole_app_family_sibling_installed() {
    local family="$1"
    local app_path="${2:-}"
    local suffixes="$3"
    [[ -n "$family" ]] || return 1
    local -a roots=("/Applications" "$HOME/Applications")
    # Test-only: Bats exports BATS_TEST_FILENAME, so a suite never reads the
    # host's /Applications (tests/helpers/common.bash sets an empty root).
    if [[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ||
        -n "${BATS_TEST_FILENAME:-}" ]] && [[ -n "${MOLE_TEST_APP_FAMILY_ROOT:-}" ]]; then
        roots=("$MOLE_TEST_APP_FAMILY_ROOT")
    fi
    local root candidate stem channel
    for root in "${roots[@]}"; do
        [[ -d "$root" ]] || continue
        for candidate in "$root/$family".[aA][pP][pP] "$root/$family "*.[aA][pP][pP]; do
            [[ -d "$candidate" ]] || continue
            if [[ -n "$app_path" && -e "$app_path" && "$candidate" -ef "$app_path" ]]; then
                continue
            fi
            stem="${candidate##*/}"
            stem="${stem%.*}"
            [[ "$stem" == "$family" ]] && return 0
            channel="${stem#"$family" }"
            [[ "$channel" != "$stem" && "$channel" =~ ^(${suffixes})$ ]] && return 0
        done
    done
    return 1
}

# The base name an app's family shares: "Zed Nightly" and "Zed" are both "Zed",
# and so are "Alfred 4" and "Alfred 5" (#2027). This list only narrows what an
# uninstall takes, so a release number counts without bundle evidence.
_mole_app_family_suffixes="Nightly|Beta|Alpha|Dev|Canary|Preview|Insider|Edge|Stable|Release|RC|LTS"
_mole_app_family_suffixes+="|Developer Edition|Technology Preview|[0-9]+"

# Print the lowercase name leaves ("zed", "zed-nightly"...) of the family that
# another installed build still uses, or nothing when no other build is
# installed. While one is, those name-derived leaves are its data too.
_mole_app_family_shared_leaves() {
    local app_name="$1" app_path="${2:-}"
    local base_name="$app_name"
    if [[ "$app_name" =~ ^(.+)[[:space:]]+(${_mole_app_family_suffixes})$ ]]; then
        base_name="${BASH_REMATCH[1]}"
    fi
    _mole_app_family_sibling_installed "$base_name" "$app_path" "$_mole_app_family_suffixes" || return 0
    local variant
    for variant in "$base_name" "${base_name// /}" "${base_name// /-}" "${base_name// /_}"; do
        printf '%s\n' "$variant" | /usr/bin/tr '[:upper:]' '[:lower:]'
    done
}

# 0 when the path's leaf, minus .plist or .savedState, is one of the leaves.
_mole_path_is_family_leaf() {
    local candidate_leaf="${1%/}"
    shift
    candidate_leaf="${candidate_leaf##*/}"
    candidate_leaf="${candidate_leaf%.plist}"
    candidate_leaf="${candidate_leaf%.savedState}"
    candidate_leaf=$(printf '%s' "$candidate_leaf" | /usr/bin/tr '[:upper:]' '[:lower:]')
    local family_leaf
    for family_leaf in "$@"; do
        [[ "$candidate_leaf" == "$family_leaf" ]] && return 0
    done
    return 1
}

# Scan writable /Applications and ~/Applications for small plain Finder alias
# files (*.app, 1..65536 bytes, owned by the user) whose bookmark points
# strictly inside the outgoing app bundle (e.g. DoubaoWork's helper browser
# alias). An alias whose stored path is not inside the bundle or ~/.Trash, by
# string comparison alone, is skipped before any disk call, so an alias into
# ~/Documents or onto a network share never raises a privacy prompt or waits on
# a dead mount. Never mounts volumes or shows UI, and skips if any resolved
# target still exists outside the outgoing bundle.
_mole_find_app_finder_aliases() {
    local app_path="${1%/}"
    [[ -n "$app_path" && "$app_path" == *.[aA][pP][pP] ]] || return 0

    local sys_apps_dir="/Applications"
    if [[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]] && [[ -n "${MOLE_UNINSTALL_SYSTEM_APPS_DIR:-}" ]]; then
        sys_apps_dir="$MOLE_UNINSTALL_SYSTEM_APPS_DIR"
    fi
    local -a roots=()
    [[ -d "$sys_apps_dir" && -w "$sys_apps_dir" ]] && roots+=("${sys_apps_dir%/}")
    if [[ -d "$HOME/Applications" && -w "$HOME/Applications" && "${HOME%/}/Applications" != "${sys_apps_dir%/}" ]]; then
        roots+=("${HOME%/}/Applications")
    fi
    [[ ${#roots[@]} -gt 0 ]] || return 0

    local -a candidates=()
    local root candidate size_bytes
    local nullglob_was_set=0
    shopt -q nullglob && nullglob_was_set=1
    shopt -s nullglob
    for root in "${roots[@]}"; do
        for candidate in "$root"/*.[aA][pP][pP]; do
            [[ "$candidate" != "$app_path" ]] || continue
            [[ -f "$candidate" && ! -L "$candidate" && -O "$candidate" ]] || continue
            size_bytes=$("$STAT_BSD" -f %z "$candidate" 2> /dev/null) || continue
            [[ "$size_bytes" =~ ^[0-9]+$ && $size_bytes -ge 1 && $size_bytes -le 65536 ]] || continue
            if declare -f should_protect_path > /dev/null 2>&1 && MOLE_UNINSTALL_MODE=1 should_protect_path "$candidate"; then
                continue
            fi
            candidates+=("$candidate")
        done
    done
    [[ $nullglob_was_set -eq 1 ]] || shopt -u nullglob
    [[ ${#candidates[@]} -gt 0 ]] || return 0

    local jxa_script
    jxa_script=$(
        cat << 'JXA'
ObjC.import("Foundation");
function canon(p) {
    if (!p) return "";
    var s = $(p).stringByStandardizingPath.stringByResolvingSymlinksInPath.js;
    if (s.length > 1 && s.endsWith("/")) s = s.slice(0, -1);
    return s;
}
function lexical(p) {
    if (!p) return "";
    var s = p.replace(/\/+/g, "/").replace(/^\/private\/(tmp|var|etc)(\/|$)/, "/$1$2");
    if (s.length > 1 && s.endsWith("/")) s = s.slice(0, -1);
    return s;
}
function hasTraversal(p) {
    return !p || !p.startsWith("/") || p.indexOf("/../") !== -1 || p.endsWith("/..") || p === "..";
}
function isInside(child, parent) {
    var cl = child.toLowerCase();
    var pl = parent.toLowerCase();
    return cl.startsWith(pl + "/");
}
function run(argv) {
    if (argv.length < 3) return "";
    var appPath = canon(argv[0]);
    var trashDir = canon(argv[1]);
    var appPathRaw = lexical(argv[0]);
    var trashRaw = lexical(argv[1]);
    var fm = $.NSFileManager.defaultManager;
    var out = [];
    for (var i = 2; i < argv.length; i++) {
        var candidate = argv[i];
        var url = $.NSURL.fileURLWithPath(candidate);
        var isAlias = Ref();
        if (!url.getResourceValueForKeyError(isAlias, $.NSURLIsAliasFileKey, $())) continue;
        if (!ObjC.unwrap(isAlias[0])) continue;
        var data = $.NSURL.bookmarkDataWithContentsOfURLError(url, $());
        if (!data || data.isNil()) continue;
        var values = $.NSURL.resourceValuesForKeysFromBookmarkData($([$.NSURLPathKey]), data);
        if (!values || values.isNil()) continue;
        var rawStored = values.objectForKey($.NSURLPathKey);
        if (!rawStored || rawStored.isNil()) continue;
        var storedStr = ObjC.unwrap(rawStored);
        if (hasTraversal(storedStr)) continue;
        var lex = lexical(storedStr);
        if (!(isInside(lex, appPathRaw) || isInside(lex, appPath) ||
            (trashRaw && isInside(lex, trashRaw)) || (trashDir && isInside(lex, trashDir)))) continue;
        var stored = canon(storedStr);
        var targets = [stored];
        if (isInside(stored, appPath) || (trashDir && isInside(stored, trashDir))) {
            var stale = Ref();
            var resolved = $.NSURL.URLByResolvingBookmarkDataOptionsRelativeToURLBookmarkDataIsStaleError(
                data, (1 << 8) | (1 << 9), $(), stale, $()
            );
            if (resolved && !resolved.isNil()) {
                var resPath = ObjC.unwrap(resolved.path);
                if (!hasTraversal(resPath)) {
                    targets.push(canon(resPath));
                }
            }
        }
        var pointsInside = false;
        var existsOutside = false;
        for (var j = 0; j < targets.length; j++) {
            var t = targets[j];
            if (isInside(t, appPath)) {
                pointsInside = true;
            } else if (fm.fileExistsAtPath(t)) {
                existsOutside = true;
            }
        }
        if (pointsInside && !existsOutside) {
            out.push(candidate);
        }
    }
    return out.join("\n");
}
JXA
    )
    local probe_out="" probe_rc=0
    probe_out=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        /usr/bin/osascript -l JavaScript -e "$jxa_script" "$app_path" "$HOME/.Trash" "${candidates[@]}" 2> /dev/null) || probe_rc=$?
    [[ $probe_rc -eq 0 && -n "$probe_out" ]] || return 0
    printf '%s\n' "$probe_out"
}

# Match a ~/Library/Preferences/ByHost/<bundle_id>.<HOST_ID>.plist file only
# when its owner prefix before the trailing host UUID/MAC segment equals the
# exact bundle ID (case-insensitively), preventing prefix overlap such as
# com.x.app claiming com.x.app.ce.<UUID>.plist.
_mole_byhost_plist_matches_bundle_id() {
    local path="$1"
    local bundle_id="$2"
    [[ -n "$bundle_id" ]] || return 1
    local base="${path##*/}"
    [[ "$base" == *.plist ]] || return 1
    local stem="${base%.plist}"
    local host_suffix="${stem##*.}"
    [[ "$host_suffix" != "$stem" ]] || return 1
    local owner="${stem%.*}"
    # Host identifier is a hardware UUID (or hex MAC / fixture hex id), never
    # a product word such as "helper" or "pro".
    if [[ ! "$host_suffix" =~ ^[0-9A-Fa-f-]+$ ]]; then
        return 1
    fi
    local lower_owner lower_id
    mole_ascii_lowercase lower_owner "$owner"
    mole_ascii_lowercase lower_id "$bundle_id"
    [[ "$lower_owner" == "$lower_id" ]]
}

# The sibling scan and both leftover lists must agree on which bundle is
# already selected. Input Methods is both an app root and a leftover root.
_uninstall_live_candidate_is_selected() {
    local candidate="$1"
    local selected_path="$2"
    [[ "$candidate" == "$selected_path" ]] && return 0
    if [[ (-e "$candidate" || -L "$candidate") &&
        (-e "$selected_path" || -L "$selected_path") &&
        "$candidate" -ef "$selected_path" ]]; then
        return 0
    fi
    return 1
}

# Folder names Raycast itself writes. A "*raycast*" sweep also took separate
# products such as Raycast Agents (com.raycast.agents).
_MOLE_RAYCAST_FOLDER_NAMES=(
    -iname "Raycast" -o -iname "Raycast Accessibility"
    -o -iname "com.raycast.macos" -o -iname "com.raycast.macos.*"
    -o -iname "*.com.raycast.macos" -o -iname "*.com.raycast.macos.*"
    -o -iname "com.raycast.shared"
)

# The folder under Application Support and Caches that a Feishu or Lark build
# keeps its data in, worked out from its exact bundle id: Feishu writes
# LarkShell, the international Lark writes LarkInternational, and a company's
# private build com.dancesuite.dance.ka.<company>.mac writes
# LarkShell-ka-<company>. The Mac App Store builds use their containers.
# Mole Mac parity: RemnantScanner.larkDataFolder.
mole_lark_data_folder() {
    case "$1" in
        com.electron.lark) printf 'LarkShell\n' ;;
        com.larksuite.larkApp) printf 'LarkInternational\n' ;;
        com.dancesuite.dance.ka.*.mac)
            local company="${1#com.dancesuite.dance.ka.}"
            company="${company%.mac}"
            [[ "$company" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || return 1
            printf 'LarkShell-ka-%s\n' "$company"
            ;;
        *) return 1 ;;
    esac
}

find_app_files() {
    local bundle_id="$1"
    local app_name="$2"
    local app_path="${3:-}"
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"

    # Early validation: require at least one valid identifier
    # Skip scanning if both bundle_id and app_name are invalid
    if [[ -z "$bundle_id" || "$bundle_id" == "unknown" ]] &&
        [[ -z "$app_name" || ${#app_name} -lt 2 ]]; then
        return 0 # Silent return to avoid invalid scanning
    fi

    local -a files_to_clean=()
    local discovery_scan_file=""
    discovery_scan_file=$(create_temp_file) || return 1
    local discovery_scan_rc=0

    # Normalize app name for matching - generate all common naming variants
    # Apps use inconsistent naming: "Maestro Studio" vs "maestro-studio" vs "MaestroStudio"
    # Note: Using tr for lowercase conversion (Bash 3.2 compatible, no ${var,,} support)
    local nospace_name="${app_name// /}"                                                        # "Maestro Studio" -> "MaestroStudio"
    local underscore_name="${app_name// /_}"                                                    # "Maestro Studio" -> "Maestro_Studio"
    local hyphen_name="${app_name// /-}"                                                        # "Maestro Studio" -> "Maestro-Studio"
    local lowercase_name=$(echo "$app_name" | /usr/bin/tr '[:upper:]' '[:lower:]')              # "Zed Nightly" -> "zed nightly"
    local lowercase_nospace=$(echo "$nospace_name" | /usr/bin/tr '[:upper:]' '[:lower:]')       # "MaestroStudio" -> "maestrostudio"
    local lowercase_hyphen=$(echo "$hyphen_name" | /usr/bin/tr '[:upper:]' '[:lower:]')         # "Maestro-Studio" -> "maestro-studio"
    local lowercase_underscore=$(echo "$underscore_name" | /usr/bin/tr '[:upper:]' '[:lower:]') # "Maestro_Studio" -> "maestro_studio"

    # Extract base name by removing common version/channel suffixes
    # "Zed Nightly" -> "Zed", "Firefox Developer Edition" -> "Firefox"
    local base_name="$app_name"
    local version_suffixes="Nightly|Beta|Alpha|Dev|Canary|Preview|Insider|Edge|Stable|Release|RC|LTS"
    version_suffixes+="|Developer Edition|Technology Preview"
    if [[ "$app_name" =~ ^(.+)[[:space:]]+(${version_suffixes})$ ]]; then
        base_name="${BASH_REMATCH[1]}"
    fi
    # "Alfred 4.app" writes to "Application Support/Alfred", its CFBundleName
    # (#2027). A trailing release number is dropped only when the bundle itself
    # names the shorter product; a file name alone proves nothing.
    if [[ "$base_name" == "$app_name" && -n "$app_path" &&
        "$app_name" =~ ^(.+)[[:space:]]+[0-9]+$ ]]; then
        local numbered_base="${BASH_REMATCH[1]}" bundle_short_name=""
        if [[ -f "$app_path/Contents/Info.plist" ]]; then
            bundle_short_name=$(/usr/bin/plutil -extract CFBundleName raw \
                "$app_path/Contents/Info.plist" 2> /dev/null) || bundle_short_name=""
        fi
        if [[ "$bundle_short_name" == "$numbered_base" ]] &&
            ! _mole_uninstall_is_common_app_name "$numbered_base"; then
            base_name="$numbered_base"
        fi
    fi
    local base_lowercase=$(echo "$base_name" | /usr/bin/tr '[:upper:]' '[:lower:]') # "Zed" -> "zed"

    # Only use bundle_id in literal paths or find patterns after reverse-DNS
    # validation. A malformed Info.plist should not be able to traverse out of
    # Library subtrees or broaden matches with glob metacharacters.
    local bundle_id_valid="false"
    if mole_is_reverse_dns_bundle_id "$bundle_id"; then
        bundle_id_valid="true"
    fi

    # Standard path patterns for user-level files. App-name templates must never
    # be built from an empty display name, otherwise dotdir/XDG paths collapse to
    # broad roots like "$HOME/." or "$HOME/.config/". Do not derive a top-level
    # dotdir (or dotfile ending in rc) from the display name: names such as Local
    # and Docker collide with shared CLI/config roots on case-insensitive APFS.
    # App-specific top-level dotdirs require an explicit product rule below.
    local -a user_patterns=()
    if [[ -n "$app_name" && ${#app_name} -ge 2 ]]; then
        user_patterns+=(
            "$HOME/Library/Application Support/$app_name"
            "$HOME/Library/Caches/$app_name"
            "$HOME/Library/Logs/$app_name"
            "$HOME/Library/Preferences/$app_name"
            "$HOME/Library/Preferences/$app_name.plist"
            "$HOME/Library/Saved Application State/$app_name.savedState"

            "$HOME/Library/Services/$app_name.workflow"
            "$HOME/Library/QuickLook/$app_name.qlgenerator"
            "$HOME/Library/Internet Plug-Ins/$app_name.plugin"
            "$HOME/Library/Audio/Plug-Ins/Components/$app_name.component"
            "$HOME/Library/Audio/Plug-Ins/VST/$app_name.vst"
            "$HOME/Library/Audio/Plug-Ins/VST3/$app_name.vst3"
            "$HOME/Library/Audio/Plug-Ins/Digidesign/$app_name.dpm"
            "$HOME/Library/PreferencePanes/$app_name.prefPane"
            "$HOME/Library/Input Methods/$app_name.app"
            "$HOME/Library/Screen Savers/$app_name.saver"
            "$HOME/Library/Frameworks/$app_name.framework"
            "$HOME/Library/Contextual Menu Items/$app_name.plugin"
            "$HOME/Library/Spotlight/$app_name.mdimporter"
            "$HOME/Library/ColorPickers/$app_name.colorPicker"
            "$HOME/Library/Workflows/$app_name.workflow"
            "$HOME/.config/$app_name"
            "$HOME/.cache/$app_name"
            "$HOME/.cache/$lowercase_name"
            "$HOME/.local/share/$app_name"
            "$HOME/Library/Address Book Plug-Ins/$app_name.bundle"
            "$HOME/Library/Accessibility/$app_name.bundle"
            "$HOME/Library/Mail/Bundles/$app_name.mailbundle"
        )
    fi

    if [[ "$bundle_id_valid" == "true" ]]; then
        user_patterns+=(
            "$HOME/Library/Application Support/$bundle_id"
            "$HOME/Library/Caches/$bundle_id"
            "$HOME/Library/Logs/$bundle_id"
            "$HOME/Library/Saved Application State/$bundle_id.savedState"
            "$HOME/Library/Containers/$bundle_id"
            "$HOME/Library/WebKit/$bundle_id"
            "$HOME/Library/WebKit/com.apple.WebKit.WebContent/$bundle_id"
            "$HOME/Library/HTTPStorages/$bundle_id"
            "$HOME/Library/HTTPStorages/$bundle_id.binarycookies"
            "$HOME/Library/Cookies/$bundle_id.binarycookies"
            "$HOME/Library/Application Scripts/$bundle_id"
            "$HOME/Library/Input Methods/$bundle_id.app"
            "$HOME/Library/Autosave Information/$bundle_id"
            "$HOME/Library/SyncedPreferences/$bundle_id.plist"
            # PLCrashReporter keeps one folder per bundle id under its own root (#1736).
            "$HOME/Library/Caches/com.plausiblelabs.crashreporter.data/$bundle_id"
            "$HOME/Library/Caches/$bundle_id.ShipIt"
            "$HOME/Library/Caches/com.crashlytics.data/$bundle_id"
            "$HOME/Library/Application Support/com.bugsnag.Bugsnag/$bundle_id"
        )
        # Some apps name their data folder by the bundle id plus a release
        # channel: Qoder (com.qoder.app) writes Application Support/
        # com.qoder.app.stable (#2603). Only the version_suffixes channel words
        # above are taken, as exact leaves; any other suffix after the dot can
        # be another product (com.jetbrains.intellij.ce), which a dot boundary
        # alone does not tell apart.
        local release_channel
        for release_channel in nightly beta alpha dev canary preview insider edge stable release rc lts; do
            user_patterns+=("$HOME/Library/Application Support/$bundle_id.$release_channel")
        done
    fi

    # A bundle claiming WebKit's own identifier cannot own a shared service root.
    local darwin_id
    mole_ascii_lowercase darwin_id "$bundle_id"
    if [[ "$bundle_id_valid" == true && "$darwin_id" != com.apple.webkit && "$darwin_id" != com.apple.webkit.* ]]; then
        # Darwin keeps both the bundle directory and app-specific WebKit
        # directories in C and T. Resolve each independently, never via TMPDIR.
        local darwin_cache_root=""
        local darwin_kind darwin_root darwin_rc darwin_leaf darwin_path helper
        local -a darwin_leaves=("$bundle_id")
        for helper in "${UNINSTALL_WEBKIT_HELPERS[@]}"; do
            darwin_leaves+=("$helper+$bundle_id")
        done
        for darwin_kind in C T; do
            darwin_rc=0
            if [[ "$darwin_kind" == C ]]; then
                darwin_root=$(mole_darwin_user_cache_root) || darwin_rc=$?
            else
                darwin_root=$(_mole_darwin_user_temp_dir) || darwin_rc=$?
            fi
            if mole_rc_signal "$darwin_rc"; then
                rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$darwin_rc"
            fi
            darwin_root="${darwin_root%/}"
            [[ $darwin_rc -eq 0 && "$darwin_root" == /*/"$darwin_kind" &&
                ! -L "$darwin_root" && -d "$darwin_root" && -O "$darwin_root" ]] || continue
            [[ "$darwin_kind" != C ]] || darwin_cache_root="$darwin_root"
            for darwin_leaf in "${darwin_leaves[@]}"; do
                darwin_path="$darwin_root/$darwin_leaf"
                [[ ! -L "$darwin_path" && -d "$darwin_path" && -O "$darwin_path" ]] || continue
                user_patterns+=("$darwin_path")
            done
        done
    fi

    # Exact product leaves only; framework parents belong to many apps.
    # Shared runtime names cannot establish an updater or crash-folder owner.
    if [[ ${#app_name} -ge 3 && "$app_name" != *[/\\]* &&
        ! "$app_name" =~ [[:cntrl:]] ]] &&
        ! _mole_uninstall_is_common_app_name "$app_name" &&
        [[ "$lowercase_name" != electron ]]; then
        user_patterns+=(
            "$HOME/Library/Caches/SentryCrash/$app_name"
            "$HOME/Library/Caches/KSCrash/$app_name"
        )
        local updater_name
        for updater_name in "$hyphen_name" "$lowercase_hyphen" "$nospace_name" "$lowercase_nospace"; do
            user_patterns+=(
                "$HOME/Library/Caches/$updater_name-updater"
                "$HOME/Library/Application Support/Caches/$updater_name-updater"
            )
        done
    fi

    # A bundle id's last segment often names the data directory more precisely
    # than the display name: tdesktop forks ship as "AyuGram" with bundle
    # one.ayugram.AyuGramDesktop and write to "Application Support/AyuGram
    # Desktop", which no display-name variant reaches. The leaf alone is NOT
    # enough evidence: a wrapper carrying com.wrapper.GoogleChrome or a fork
    # named 64Gram carrying org.fork.TelegramDesktop would synthesize another
    # product's live data directory. So the derivation requires the leaf to
    # EXTEND the display name itself: a valid reverse-DNS id, a leaf of eight
    # or more characters with a camel transition, starting with the no-space
    # display name (case-insensitive, APFS is too) and continuing at an
    # uppercase-or-digit word boundary. Only two literal-path variants come
    # out: the raw leaf and the split that keeps the display name intact.
    if [[ "$bundle_id_valid" == "true" && ${#app_name} -ge 3 ]]; then
        local bundle_leaf="${bundle_id##*.}"
        local app_name_nospace="${app_name// /}"
        local bundle_leaf_lower app_name_nospace_lower
        bundle_leaf_lower=$(printf '%s' "$bundle_leaf" | /usr/bin/tr '[:upper:]' '[:lower:]')
        app_name_nospace_lower=$(printf '%s' "$app_name_nospace" | /usr/bin/tr '[:upper:]' '[:lower:]')
        if [[ ${#bundle_leaf} -ge 8 && ${#app_name_nospace} -ge 3 &&
            "$bundle_leaf" != "$app_name" &&
            "$bundle_leaf" =~ [a-z][A-Z] &&
            "$bundle_leaf_lower" == "$app_name_nospace_lower"?* ]]; then
            local bundle_leaf_rest="${bundle_leaf:${#app_name_nospace}}"
            if [[ "$bundle_leaf_rest" =~ ^[A-Z0-9] ]]; then
                local bundle_leaf_rest_spaced
                bundle_leaf_rest_spaced=$(printf '%s' "$bundle_leaf_rest" |
                    sed -E 's/([A-Z]+)([A-Z][a-z])/\1 \2/g; s/([a-z0-9])([A-Z])/\1 \2/g')
                local bundle_leaf_variant
                for bundle_leaf_variant in "$bundle_leaf" "$app_name $bundle_leaf_rest_spaced"; do
                    [[ "$bundle_leaf_variant" != "$app_name" ]] || continue
                    user_patterns+=(
                        "$HOME/Library/Application Support/$bundle_leaf_variant"
                        "$HOME/Library/Caches/$bundle_leaf_variant"
                        "$HOME/Library/Logs/$bundle_leaf_variant"
                        "$HOME/Library/Preferences/$bundle_leaf_variant.plist"
                        "$HOME/Library/Saved Application State/$bundle_leaf_variant.savedState"
                    )
                done
            fi
        fi
    fi

    # Add all naming variants to cover inconsistent app directory naming
    # Issue #377: Apps create directories with various naming conventions
    if [[ ${#app_name} -gt 3 && "$app_name" =~ [[:space:]] ]]; then
        user_patterns+=(
            # Compound naming (MaestroStudio, Maestro_Studio, Maestro-Studio)
            "$HOME/Library/Application Support/$nospace_name"
            "$HOME/Library/Caches/$nospace_name"
            "$HOME/Library/Logs/$nospace_name"
            "$HOME/Library/Preferences/$nospace_name"
            "$HOME/Library/Preferences/$nospace_name.plist"
            "$HOME/Library/Saved Application State/$nospace_name.savedState"
            "$HOME/Library/Application Support/$underscore_name"
            "$HOME/Library/Application Support/$hyphen_name"
            "$HOME/Library/Preferences/$underscore_name"
            "$HOME/Library/Preferences/$underscore_name.plist"
            "$HOME/Library/Preferences/$hyphen_name"
            "$HOME/Library/Preferences/$hyphen_name.plist"
            # Lowercase variants (maestrostudio, maestro-studio, maestro_studio)
            "$HOME/.config/$lowercase_nospace"
            "$HOME/.config/$lowercase_hyphen"
            "$HOME/.config/$lowercase_underscore"
            "$HOME/.cache/$lowercase_nospace"
            "$HOME/.cache/$lowercase_hyphen"
            "$HOME/.cache/$lowercase_underscore"
            "$HOME/.local/share/$lowercase_nospace"
            "$HOME/.local/share/$lowercase_hyphen"
            "$HOME/.local/share/$lowercase_underscore"
        )
    fi

    # Add base name variants for versioned apps (e.g., "Zed Nightly" -> check for "zed")
    if [[ "$base_name" != "$app_name" && ${#base_name} -gt 2 ]]; then
        user_patterns+=(
            "$HOME/Library/Application Support/$base_name"
            "$HOME/Library/Caches/$base_name"
            "$HOME/Library/Logs/$base_name"
            "$HOME/Library/Preferences/$base_name"
            "$HOME/Library/Preferences/$base_name.plist"
            "$HOME/Library/Saved Application State/$base_name.savedState"
            "$HOME/.config/$base_lowercase"
            "$HOME/.cache/$base_lowercase"
            "$HOME/.local/share/$base_lowercase"
        )
    fi

    # Issue #422: Zed channel builds can leave data under another channel bundle id.
    # Example: uninstalling dev.zed.Zed-Nightly should also detect dev.zed.Zed-Preview leftovers.
    if [[ "$bundle_id_valid" == "true" && "$bundle_id" =~ ^dev\.zed\.Zed- ]] && [[ -d "$HOME/Library/HTTPStorages" ]]; then
        discovery_scan_rc=0
        _mole_uninstall_materialize_find0 "$discovery_scan_file" \
            "$HOME/Library/HTTPStorages" -maxdepth 1 \
            -name "dev.zed.Zed-*" -print0 || discovery_scan_rc=$?
        if [[ $discovery_scan_rc -ne 0 ]]; then
            rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$discovery_scan_rc"
        fi
        while IFS= read -r -d '' zed_http_storage; do
            files_to_clean+=("$zed_http_storage")
        done < "$discovery_scan_file"
    fi

    # Process standard patterns. user_patterns can be empty when app_name is
    # too short and bundle_id is invalid; bash 3.2 under set -u treats an empty
    # "${arr[@]}" expansion as an unbound variable, so use the +-guard idiom.
    for p in "${user_patterns[@]+"${user_patterns[@]}"}"; do
        local expanded_path="${p/#\~/$HOME}"
        # Skip if path doesn't exist
        [[ ! -e "$expanded_path" ]] && continue

        # Safety check: Skip if path ends with a common directory name (indicates empty app_name/bundle_id)
        # This prevents deletion of entire Library subdirectories when bundle_id is empty
        case "$expanded_path" in
            */Library/Application\ Support | */Library/Application\ Support/ | \
                */Library/Caches | */Library/Caches/ | \
                */Library/Logs | */Library/Logs/ | \
                */Library/Preferences | */Library/Preferences/ | \
                */Library/Preferences/ByHost | */Library/Preferences/ByHost/ | \
                */Library/Containers | */Library/Containers/ | \
                */Library/WebKit | */Library/WebKit/ | \
                */Library/HTTPStorages | */Library/HTTPStorages/ | \
                */Library/Application\ Scripts | */Library/Application\ Scripts/ | \
                */Library/Autosave\ Information | */Library/Autosave\ Information/ | \
                */Library/Group\ Containers | */Library/Group\ Containers/ | \
                */.config | */.config/ | \
                */.cache | */.cache/ | \
                */.local/share | */.local/share/ | \
                "$HOME" | "$HOME"/ | "$HOME"/.)
                continue
                ;;
        esac

        # Skip XDG dotdirs that belong to independent CLI tools sharing a name
        # with the GUI app being uninstalled (issue #993).
        if _mole_is_shared_home_state_root "$expanded_path"; then
            debug_log "Skipping shared home state root: $expanded_path"
            continue
        fi
        if _mole_is_steam_library_path "$expanded_path"; then
            debug_log "Skipping Steam library root: $expanded_path"
            continue
        fi

        if _path_belongs_to_independent_cli "$expanded_path"; then
            debug_log "Skipping independent CLI dotdir: $expanded_path"
            continue
        fi

        files_to_clean+=("$expanded_path")
    done

    # Vendor-nested support directories, e.g.:
    #   ~/Library/Application Support/Avid/Sibelius
    # Many professional apps store the product under a vendor folder rather
    # than directly under Application Support. Match only when the vendor token
    # comes from the bundle id to avoid broad name-only deletion.
    if [[ "$bundle_id_valid" == "true" ]]; then
        local vendor_nested_path vendor_nested_output=""
        discovery_scan_rc=0
        vendor_nested_output=$(find_vendor_nested_app_paths "$bundle_id" "$app_name" \
            "$HOME/Library/Application Support" \
            "$HOME/Library/Caches" \
            "$HOME/Library/Logs") || discovery_scan_rc=$?
        if [[ $discovery_scan_rc -ne 0 ]]; then
            rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$discovery_scan_rc"
        fi
        while IFS= read -r vendor_nested_path; do
            [[ -n "$vendor_nested_path" && -e "$vendor_nested_path" ]] && files_to_clean+=("$vendor_nested_path")
        done <<< "$vendor_nested_output"
    fi

    # Handle Preferences and ByHost variants (only if bundle_id is valid).
    # Reverse-DNS check rejects malformed bundle ids before they reach any
    # find -name pattern. Without this, a bundle id containing glob metachars
    # (* ? [) or path separators could over-match unrelated user containers.
    if [[ "$bundle_id_valid" == "true" ]]; then
        [[ -f ~/Library/Preferences/"$bundle_id".plist ]] && files_to_clean+=("$HOME/Library/Preferences/$bundle_id.plist")
        [[ -d ~/Library/Preferences/"$bundle_id" ]] && files_to_clean+=("$HOME/Library/Preferences/$bundle_id")
        if [[ -d ~/Library/Preferences/ByHost ]]; then
            discovery_scan_rc=0
            _mole_uninstall_materialize_find0 "$discovery_scan_file" \
                "$HOME/Library/Preferences/ByHost" -maxdepth 1 -type f \
                -name "*.plist" -print0 || discovery_scan_rc=$?
            if [[ $discovery_scan_rc -ne 0 ]]; then
                rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$discovery_scan_rc"
            fi
            while IFS= read -r -d '' pref; do
                if _mole_byhost_plist_matches_bundle_id "$pref" "$bundle_id"; then
                    files_to_clean+=("$pref")
                fi
            done < "$discovery_scan_file"
        fi

        # NSURLSession download caches
        local nsurlsession_dl="$HOME/Library/Caches/com.apple.nsurlsessiond/Downloads/$bundle_id"
        [[ -d "$nsurlsession_dl" ]] && files_to_clean+=("$nsurlsession_dl")

        # Keep the validated bundle ID filter case-insensitive so Bash still
        # decides case and dot boundaries, even with nocasematch enabled.
        if [[ -d ~/Library/Group\ Containers ]]; then
            discovery_scan_rc=0
            _mole_uninstall_materialize_find0 "$discovery_scan_file" \
                "$HOME/Library/Group Containers" -maxdepth 1 -type d \
                -iname "*$bundle_id*" -print0 || discovery_scan_rc=$?
            if [[ $discovery_scan_rc -ne 0 ]]; then
                rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$discovery_scan_rc"
            fi
            while IFS= read -r -d '' container; do
                if mole_name_has_bundle_id_boundary "$container" "$bundle_id"; then
                    files_to_clean+=("$container")
                fi
            done < "$discovery_scan_file"
        fi

        # App extensions often use bundle-id-derived directories rather than the
        # main bundle id exactly, for example share extensions or file providers.
        local -a derived_bundle_roots=(
            "$HOME/Library/Application Scripts"
            "$HOME/Library/Containers"
            "$HOME/Library/Application Support/FileProvider"
        )
        local derived_root=""
        local derived_path=""
        local existing_path=""
        local already_added=false
        for derived_root in "${derived_bundle_roots[@]}"; do
            [[ -d "$derived_root" ]] || continue
            discovery_scan_rc=0
            _mole_uninstall_materialize_find0 "$discovery_scan_file" \
                "$derived_root" -maxdepth 1 -type d \
                -iname "*$bundle_id*" -print0 || discovery_scan_rc=$?
            if [[ $discovery_scan_rc -ne 0 ]]; then
                rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$discovery_scan_rc"
            fi
            while IFS= read -r -d '' derived_path; do
                mole_name_has_bundle_id_boundary "$derived_path" "$bundle_id" || continue
                already_added=false
                if [[ ${#files_to_clean[@]} -gt 0 ]]; then
                    for existing_path in "${files_to_clean[@]}"; do
                        if [[ "$existing_path" == "$derived_path" ]]; then
                            already_added=true
                            break
                        fi
                    done
                fi
                [[ "$already_added" == "true" ]] || files_to_clean+=("$derived_path")
            done < "$discovery_scan_file"
        done
    fi

    # Match only the UUID shape here. The ownership check still validates
    # the hex digits and reads the container's owner from its metadata.
    if [[ "$bundle_id_valid" == true && -d "$HOME/Library/Containers" ]]; then
        discovery_scan_rc=0
        _mole_uninstall_materialize_find0 "$discovery_scan_file" \
            "$HOME/Library/Containers" -mindepth 1 -maxdepth 1 -type d \
            -name '????????-????-????-????-????????????' -print0 || discovery_scan_rc=$?
        if [[ $discovery_scan_rc -ne 0 ]]; then
            rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$discovery_scan_rc"
        fi
        local candidate owner_rc
        # shellcheck disable=SC2094 # On failure remove the tracked scan after its last read.
        while IFS= read -r -d '' candidate; do
            owner_rc=0
            mole_uninstall_uuid_container_owned "$candidate" "$bundle_id" || owner_rc=$?
            if mole_rc_timeout_or_signal "$owner_rc"; then
                rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$owner_rc"
            fi
            [[ $owner_rc -ne 0 ]] || files_to_clean+=("$candidate")
        done < "$discovery_scan_file"
    fi

    # Only manifests launching into this exact app are owned. Inspect host
    # registries directly, without traversing unrelated browser profile data.
    if [[ "$bundle_id_valid" == true && "$app_path" == /*.app ]]; then
        local hosts_root manifest manifest_rc
        for hosts_root in "$HOME/Library/Application Support/"*/NativeMessagingHosts \
            "$HOME/Library/Application Support/"*/*/NativeMessagingHosts; do
            [[ -d "$hosts_root" && ! -L "$hosts_root" ]] || continue
            discovery_scan_rc=0
            _mole_uninstall_materialize_find0 "$discovery_scan_file" \
                "$hosts_root" -mindepth 1 -maxdepth 1 -type f -name '*.json' -print0 || discovery_scan_rc=$?
            if [[ $discovery_scan_rc -ne 0 ]]; then
                rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$discovery_scan_rc"
            fi
            # shellcheck disable=SC2094 # On failure remove the tracked scan after its last read.
            while IFS= read -r -d '' manifest; do
                manifest_rc=0
                mole_uninstall_native_manifest_owned "$manifest" "$app_path" || manifest_rc=$?
                if mole_rc_timeout_or_signal "$manifest_rc"; then
                    rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                    return "$manifest_rc"
                fi
                [[ $manifest_rc -ne 0 ]] || files_to_clean+=("$manifest")
            done < "$discovery_scan_file"
        done
    fi

    # Shared file lists (recent documents etc.). Keep the root exact: only
    # per-app ApplicationRecentDocuments files named by bundle id are owned by
    # the uninstall target.
    if [[ "$bundle_id_valid" == "true" ]] &&
        [[ -d "$HOME/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments" ]]; then
        discovery_scan_rc=0
        _mole_uninstall_materialize_find0 "$discovery_scan_file" \
            "$HOME/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments" \
            -maxdepth 1 -type f \
            \( -name "${bundle_id}.sfl2" -o -name "${bundle_id}.sfl3" -o -name "${bundle_id}.sfl4" \) \
            -print0 || discovery_scan_rc=$?
        if [[ $discovery_scan_rc -ne 0 ]]; then
            rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$discovery_scan_rc"
        fi
        while IFS= read -r -d '' sfl_file; do
            files_to_clean+=("$sfl_file")
        done < "$discovery_scan_file"
    fi

    # Helper extensions and XPC services can persist their own bundle-id keyed
    # user data. Read only bounded embedded bundle ids from the selected app,
    # then map them to exact ~/Library paths. Keep this stricter than the Mac
    # app's review-only scanner because CLI leftovers are deletable after the
    # single uninstall confirmation.
    if [[ "$bundle_id_valid" == "true" && -n "$app_path" ]]; then
        local embedded_id embedded_candidate embedded_ids_output=""
        discovery_scan_rc=0
        embedded_ids_output=$(_mole_uninstall_embedded_bundle_ids \
            "$app_path" "$bundle_id") || discovery_scan_rc=$?
        if [[ $discovery_scan_rc -ne 0 ]]; then
            rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$discovery_scan_rc"
        fi
        while IFS= read -r embedded_id; do
            [[ -n "$embedded_id" ]] || continue
            # The helper keeps a shader cache beside the app's in the user's
            # Darwin cache root; the prefix keeps a shared service's out.
            if [[ -n "${darwin_cache_root:-}" && "$embedded_id" == "$bundle_id".* &&
                -e "$darwin_cache_root/$embedded_id" && ! -L "$darwin_cache_root/$embedded_id" ]]; then
                files_to_clean+=("$darwin_cache_root/$embedded_id")
            fi
            for embedded_candidate in \
                "$HOME/Library/Application Scripts/$embedded_id" \
                "$HOME/Library/Application Support/FileProvider/$embedded_id" \
                "$HOME/Library/Caches/$embedded_id" \
                "$HOME/Library/Containers/$embedded_id" \
                "$HOME/Library/HTTPStorages/$embedded_id" \
                "$HOME/Library/HTTPStorages/$embedded_id.binarycookies" \
                "$HOME/Library/Preferences/$embedded_id.plist" \
                "$HOME/Library/WebKit/$embedded_id"; do
                [[ -e "$embedded_candidate" ]] && files_to_clean+=("$embedded_candidate")
            done
            if [[ -d "$HOME/Library/Preferences/ByHost" ]]; then
                discovery_scan_rc=0
                _mole_uninstall_materialize_find0 "$discovery_scan_file" \
                    "$HOME/Library/Preferences/ByHost" -maxdepth 1 -type f \
                    -name "${embedded_id}.*.plist" -print0 || discovery_scan_rc=$?
                if [[ $discovery_scan_rc -ne 0 ]]; then
                    rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                    return "$discovery_scan_rc"
                fi
                while IFS= read -r -d '' embedded_candidate; do
                    if _mole_byhost_plist_matches_bundle_id "$embedded_candidate" "$embedded_id"; then
                        files_to_clean+=("$embedded_candidate")
                    fi
                done < "$discovery_scan_file"
            fi
        done <<< "$embedded_ids_output"
    fi

    # Exact app-path ownership also covers agents with unrelated labels. Scan
    # once, but probe familiar labels first so a crowded directory cannot use
    # the shared deadline before the likely candidates are checked.
    if [[ -d ~/Library/LaunchAgents ]]; then
        local search_agent_name=false
        if [[ ${#app_name} -ge 5 ]] &&
            ! [[ "$app_name" =~ ^(${LAUNCH_AGENT_NAME_COMMON_WORDS})$ ]]; then
            search_agent_name=true
        fi
        discovery_scan_rc=0
        _mole_uninstall_materialize_find0 "$discovery_scan_file" \
            "$HOME/Library/LaunchAgents" -maxdepth 1 -type f \
            -name '*.plist' -print0 || discovery_scan_rc=$?
        if [[ $discovery_scan_rc -ne 0 ]]; then
            rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$discovery_scan_rc"
        fi
        local -a agent_phases=(named)
        [[ "$app_path" == /* && "$app_path" != / ]] && agent_phases+=(other)
        local agent_phase agent_scan_rc=0
        for agent_phase in "${agent_phases[@]}"; do
            while IFS= read -r -d '' plist; do
                local plist_name="${plist##*/}"
                local named_candidate=false
                if [[ "$bundle_id_valid" == true &&
                    ("$plist_name" == "$bundle_id.plist" ||
                    "$plist_name" == "$bundle_id."*.plist) ]]; then
                    named_candidate=true
                fi
                if [[ "$search_agent_name" == true &&
                    "$plist_name" == *"$app_name"* ]]; then
                    named_candidate=true
                fi
                [[ "$agent_phase" == named && "$named_candidate" != true ]] && continue
                [[ "$agent_phase" == other && "$named_candidate" == true ]] && continue
                local agent_rc=0
                mole_uninstall_launch_agent_owned_by_app "$plist" \
                    "$bundle_id" "$app_path" || agent_rc=$?
                if mole_rc_timeout_or_signal "$agent_rc"; then
                    agent_scan_rc=$agent_rc
                    break
                fi
                [[ $agent_rc -eq 0 ]] && files_to_clean+=("$plist")
            done < "$discovery_scan_file"
            [[ $agent_scan_rc -ne 0 ]] && break
        done
        if [[ $agent_scan_rc -ne 0 ]]; then
            rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$agent_scan_rc"
        fi
    fi

    # Handle specialized toolchains and development environments.
    # IMPORTANT: never auto-collect user project source, signing keys, OAuth
    # tokens, AVD images, SDK installs, or other manually-curated data. Only
    # regenerable cache/derived paths belong here. If a toolchain dir is mixed
    # (config + cache), skip the whole tree rather than guess.
    #
    # MOLE_UNINSTALL_SIBLING_SURVIVES=1 skips the whole heuristic section
    # below (through Raycast). The batch uninstall sibling guard sets it when
    # another install sharing this bundle id stays on disk, because every path
    # these blocks collect is a toolchain cache the surviving install still uses.
    #
    # Each block keys on the product's own bundle id, never on a word in the app
    # name: DockerBar, Godots or a PyCharm helper carry the word, and the folders
    # here belong to Docker, Godot and PyCharm.
    local collect_toolchain_leftovers=true
    if [[ "${MOLE_UNINSTALL_SIBLING_SURVIVES:-0}" == "1" ]]; then
        collect_toolchain_leftovers=false
    fi

    # 1. DevEco-Studio (Huawei)
    if [[ "$collect_toolchain_leftovers" == "true" && "$bundle_id" == com.huawei.devecostudio.* ]]; then
        # Skipped: ~/DevEcoStudioProjects, ~/HarmonyOS, ~/Huawei (project
        # source); ~/DevEco-Studio (IDE config + license state); ~/Library/
        # Application Support/Huawei, ~/Library/Huawei, ~/.huawei, ~/.ohos
        # (Huawei account tokens, signed device profiles, SDK config). Only
        # sweep DevEco's own cache and log leaves; the Huawei roots are shared
        # with other Huawei products.
        for d in ~/Library/Caches/Huawei/DevEcoStudio* ~/Library/Logs/Huawei/DevEcoStudio*; do
            [[ -d "$d" && ! -L "$d" ]] && files_to_clean+=("$d")
        done
    fi

    # 2. Android Studio (Google)
    # Preview builds share the id; some of their files carry an -EAP suffix.
    if [[ "$collect_toolchain_leftovers" == "true" ]] &&
        [[ "$bundle_id" == "com.google.android.studio" || "$bundle_id" == "com.google.android.studio-EAP" ]]; then
        # Skipped: ~/AndroidStudioProjects (project source), ~/Library/Android
        # (SDK installs, multi-GB), ~/.android root (debug.keystore signing
        # key, adbkey device pairing, avd/ images). Only sweep regenerable
        # caches under ~/.android.
        for d in ~/.android/cache ~/.android/build-cache ~/.android/breakpad; do
            [[ -d "$d" ]] && files_to_clean+=("$d")
        done
        if [[ -d ~/Library/Application\ Support/Google ]]; then
            discovery_scan_rc=0
            _mole_uninstall_materialize_find0 "$discovery_scan_file" \
                "$HOME/Library/Application Support/Google" -maxdepth 1 \
                -name "AndroidStudio*" -print0 || discovery_scan_rc=$?
            if [[ $discovery_scan_rc -ne 0 ]]; then
                rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$discovery_scan_rc"
            fi
            while IFS= read -r -d '' d; do
                _mole_uninstall_versioned_product_matches "${d##*/}" "AndroidStudio" || continue
                files_to_clean+=("$d")
            done < "$discovery_scan_file"
        fi
    fi

    # 3. Xcode (Apple)
    # By bundle id only: Xcodes or Copilot for Xcode carry the name, and these
    # caches belong to Xcode.
    if [[ "$collect_toolchain_leftovers" == "true" && "$bundle_id" == "com.apple.dt.Xcode" ]]; then
        # Skipped: ~/Library/Developer root (Toolchains, Archives, UserData,
        # CoreSimulator/Devices, provisioning profiles). Only sweep
        # regenerable build/device caches.
        for d in \
            "$HOME/Library/Developer/Xcode/DerivedData" \
            "$HOME/Library/Developer/Xcode/iOS DeviceSupport" \
            "$HOME/Library/Developer/Xcode/macOS DeviceSupport" \
            "$HOME/Library/Developer/Xcode/watchOS DeviceSupport" \
            "$HOME/Library/Developer/Xcode/tvOS DeviceSupport" \
            "$HOME/Library/Developer/Xcode/xrOS DeviceSupport" \
            "$HOME/Library/Developer/Xcode/visionOS DeviceSupport" \
            "$HOME/Library/Developer/CoreSimulator/Caches"; do
            [[ -d "$d" ]] && files_to_clean+=("$d")
        done
        [[ -d ~/.Xcode ]] && files_to_clean+=("$HOME/.Xcode")
    fi

    # 4. JetBrains (IDE settings)
    local selector_bundle_id
    mole_ascii_lowercase selector_bundle_id "$bundle_id"
    if [[ "$collect_toolchain_leftovers" == "true" && "$selector_bundle_id" == com.jetbrains.* ]]; then
        for base in ~/Library/Application\ Support/JetBrains ~/Library/Caches/JetBrains ~/Library/Logs/JetBrains; do
            [[ -d "$base" ]] || continue
            discovery_scan_rc=0
            _mole_uninstall_materialize_find0 "$discovery_scan_file" \
                "$base" -maxdepth 1 -name "${app_name}*" -print0 || discovery_scan_rc=$?
            if [[ $discovery_scan_rc -ne 0 ]]; then
                rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$discovery_scan_rc"
            fi
            while IFS= read -r -d '' d; do
                _mole_uninstall_versioned_product_matches "${d##*/}" "$app_name" || continue
                files_to_clean+=("$d")
            done < "$discovery_scan_file"
        done
    fi

    if [[ "$collect_toolchain_leftovers" == true && "$selector_bundle_id" == com.jetbrains.* && -n "$app_path" ]]; then
        local selector="" selector_rc=0
        if [[ "$app_path" == "${_MOLE_UNINSTALL_SELECTOR_APP:-}" ]]; then
            selector="${_MOLE_UNINSTALL_SELECTED_SELECTOR:-}"
            [[ -n "$selector" ]] || selector_rc=1
        else
            selector=$(mole_uninstall_jetbrains_selector "$app_path" "$bundle_id") || selector_rc=$?
        fi
        if mole_rc_timeout_or_signal "$selector_rc"; then
            rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$selector_rc"
        fi
        if [[ $selector_rc -eq 0 ]]; then
            local selector_root
            for selector_root in "$HOME/Library/Application Support/JetBrains" \
                "$HOME/Library/Caches/JetBrains" "$HOME/Library/Logs/JetBrains" \
                "$HOME/Library/Preferences"; do
                [[ ! -d "$selector_root/$selector" ]] || files_to_clean+=("$selector_root/$selector")
            done
        fi
    fi

    # Unity and Epic roots hold shared engines, assets and licence state.
    # An app uninstall cannot claim them; exact per-app caches above remain.
    # 5. Godot
    # The .NET build (Godot_mono.app) shares the id and this folder. It also
    # holds app_userdata/<Game>, the saves of every game made with Godot, so
    # _uninstall_data_preselect_holdback never starts with it selected.
    if [[ "$collect_toolchain_leftovers" == "true" && "$bundle_id" == "org.godotengine.godot" ]]; then
        [[ -d "$HOME/Library/Application Support/Godot" ]] && files_to_clean+=("$HOME/Library/Application Support/Godot")
    fi

    # 6. Tools
    # VS Code stores user data under folder names that don't match the app name
    # ("Visual Studio Code") or bundle id ("com.microsoft.VSCode"). The folder is
    # named "Code" (stable) or "Code - Insiders". Cover both channels explicitly
    # so uninstall removes them. Issue #850.
    # The per-id cache and ShipIt folders come from the bundle-id patterns above.
    if [[ "$bundle_id" == "com.microsoft.VSCodeInsiders" ]]; then
        [[ -d "$HOME/.vscode-insiders" ]] && files_to_clean+=("$HOME/.vscode-insiders")
        [[ -d "$HOME/Library/Application Support/Code - Insiders" ]] && files_to_clean+=("$HOME/Library/Application Support/Code - Insiders")
    elif [[ "$bundle_id" == "com.microsoft.VSCode" ]]; then
        [[ -d "$HOME/.vscode" ]] && files_to_clean+=("$HOME/.vscode")
        [[ -d "$HOME/Library/Application Support/Code" ]] && files_to_clean+=("$HOME/Library/Application Support/Code")
    fi
    # Docker: ~/.docker holds config.json (Docker Hub auth tokens), contexts/
    # (kubeconfig-style endpoints, possibly with credentials), and cli-plugins.
    # Only sweep regenerable cache subtrees, never the whole tree.
    if [[ "$collect_toolchain_leftovers" == "true" && "$bundle_id" == "com.docker.docker" ]]; then
        for d in ~/.docker/buildx ~/.docker/scan; do
            [[ -d "$d" ]] && files_to_clean+=("$d")
        done
    fi

    # 6.1 Maestro Studio
    if [[ "$collect_toolchain_leftovers" == "true" ]] &&
        [[ "$bundle_id" == "com.maestro.studio" || "$lowercase_nospace" == "maestrostudio" ]]; then
        [[ -d ~/.mobiledev ]] && files_to_clean+=("$HOME/.mobiledev")
    fi

    # Anki's profile directory (Anki2) contains decks, media, and backups.
    # Only collect the launcher-managed support files here. The launcher that
    # writes them is net.ankiweb.launcher; the app is net.ankiweb.anki.
    if [[ "$collect_toolchain_leftovers" == "true" && "$bundle_id" == net.ankiweb.* ]]; then
        [[ -d "$HOME/Library/Application Support/AnkiProgramFiles" ]] && files_to_clean+=("$HOME/Library/Application Support/AnkiProgramFiles")
    fi

    # Claude Desktop signed in to a third-party provider (Bedrock, Vertex or a
    # gateway) appends "-3p" to its userData and log folders (2.31226.1), so the
    # display-name patterns never reach them; one uninstall left 436 MB of
    # Application Support/Claude-3p behind. Exact paths only: ~/.claude and
    # ~/.local/share/claude belong to the Claude Code CLI (#993).
    if [[ "$collect_toolchain_leftovers" == "true" && "$bundle_id" == "com.anthropic.claudefordesktop" ]]; then
        local claude_3p_dir
        for claude_3p_dir in "$HOME/Library/Application Support/Claude-3p" "$HOME/Library/Logs/Claude-3p"; do
            [[ -d "$claude_3p_dir" && ! -L "$claude_3p_dir" ]] && files_to_clean+=("$claude_3p_dir")
        done
    fi

    # 哔哩哔哩 is an Electron app whose package.json is named "bilibili", so its
    # userData and logs use a name that no Info.plist field gives; 313 MB stayed
    # without being listed. Exact paths only: com.bilibili.* apps share the word.
    if [[ "$collect_toolchain_leftovers" == "true" && "$bundle_id" == "com.bilibili.bilibiliPC" ]]; then
        local bilibili_dir
        for bilibili_dir in "$HOME/Library/Application Support/bilibili" "$HOME/Library/Logs/bilibili"; do
            [[ -d "$bilibili_dir" && ! -L "$bilibili_dir" ]] && files_to_clean+=("$bilibili_dir")
        done
    fi

    # Feishu and Lark name their data after the code name, not the app or its
    # bundle id, so a 3.3 GB folder outlived every uninstall. The font folder
    # is Feishu's alone.
    if [[ "$collect_toolchain_leftovers" == "true" ]]; then
        local lark_folder lark_dir
        if lark_folder=$(mole_lark_data_folder "$bundle_id"); then
            for lark_dir in "$HOME/Library/Application Support/$lark_folder" \
                "$HOME/Library/Caches/$lark_folder" \
                "$HOME/Library/Application Support/com.electron.lark.font_workaround"; do
                [[ "$lark_dir" != *.font_workaround || "$bundle_id" == "com.electron.lark" ]] || continue
                [[ -d "$lark_dir" && ! -L "$lark_dir" ]] && files_to_clean+=("$lark_dir")
            done
        fi
    fi

    # Antigravity keeps its extensions in ~/.antigravity. The name patterns
    # already reach its Library folders, but a top-level dotdir needs an exact
    # product rule, as ~/.vscode does above. Issue #2165.
    if [[ "$collect_toolchain_leftovers" == "true" && "$bundle_id" == "com.google.antigravity" ]]; then
        [[ -d "$HOME/.antigravity" && ! -L "$HOME/.antigravity" ]] && files_to_clean+=("$HOME/.antigravity")
    fi

    # 7. Raycast
    if [[ "$bundle_id" == "com.raycast.macos" ]]; then
        # Standard user directories
        local raycast_dirs=(
            "$HOME/Library/Application Support"
            "$HOME/Library/Application Scripts"
            "$HOME/Library/Containers"
        )
        for dir in "${raycast_dirs[@]}"; do
            [[ -d "$dir" ]] || continue
            discovery_scan_rc=0
            _mole_uninstall_materialize_find0 "$discovery_scan_file" \
                "$dir" -maxdepth 1 -type d \
                \( "${_MOLE_RAYCAST_FOLDER_NAMES[@]}" \) -print0 || discovery_scan_rc=$?
            if [[ $discovery_scan_rc -ne 0 ]]; then
                rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$discovery_scan_rc"
            fi
            while IFS= read -r -d '' p; do
                files_to_clean+=("$p")
            done < "$discovery_scan_file"
        done

        # Explicit Raycast container directories (hardcoded leftovers)
        [[ -d "$HOME/Library/Containers/com.raycast.macos.BrowserExtension" ]] && files_to_clean+=("$HOME/Library/Containers/com.raycast.macos.BrowserExtension")
        [[ -d "$HOME/Library/Containers/com.raycast.macos.RaycastAppIntents" ]] && files_to_clean+=("$HOME/Library/Containers/com.raycast.macos.RaycastAppIntents")

        # Cache (deeper search)
        if [[ -d "$HOME/Library/Caches" ]]; then
            discovery_scan_rc=0
            _mole_uninstall_materialize_find0 "$discovery_scan_file" \
                "$HOME/Library/Caches" -maxdepth 2 -type d \
                \( "${_MOLE_RAYCAST_FOLDER_NAMES[@]}" \) -print0 || discovery_scan_rc=$?
            if [[ $discovery_scan_rc -ne 0 ]]; then
                rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$discovery_scan_rc"
            fi
            while IFS= read -r -d '' p; do
                files_to_clean+=("$p")
            done < "$discovery_scan_file"
        fi

        # VSCode extension storage, named <publisher>.<extension>: Raycast's own
        # publisher and the Raycast extension its developers use. A name that
        # only contains the word is another publisher's, and Raycast v2
        # (com.raycast-x.macos) is a separate app (#1202).
        local vscode_global="$HOME/Library/Application Support/Code/User/globalStorage"
        if [[ -d "$vscode_global" ]]; then
            discovery_scan_rc=0
            _mole_uninstall_materialize_find0 "$discovery_scan_file" \
                "$vscode_global" -maxdepth 1 -type d \
                \( -iname "raycast.*" -o -iname "tonka3000.raycast" \) \
                -print0 || discovery_scan_rc=$?
            if [[ $discovery_scan_rc -ne 0 ]]; then
                rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$discovery_scan_rc"
            fi
            while IFS= read -r -d '' p; do
                files_to_clean+=("$p")
            done < "$discovery_scan_file"
        fi
    fi

    # CrashReporter plists: named AppName_UUID.plist (not subdirectories)
    local crash_reporter_dir="$HOME/Library/Application Support/CrashReporter"
    if [[ -d "$crash_reporter_dir" && ${#nospace_name} -ge 3 ]]; then
        discovery_scan_rc=0
        _mole_uninstall_materialize_find0 "$discovery_scan_file" \
            "$crash_reporter_dir" -maxdepth 1 -type f \
            \( -name "${app_name}_*.plist" -o -name "${nospace_name}_*.plist" \) \
            -print0 || discovery_scan_rc=$?
        if [[ $discovery_scan_rc -ne 0 ]]; then
            rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$discovery_scan_rc"
        fi
        while IFS= read -r -d '' cr; do
            files_to_clean+=("$cr")
        done < "$discovery_scan_file"
    fi

    # PlayCover keeps per-app settings beside the installed bundle under exact
    # <bundle-id> names, plus the launcher alias (#1715). PlayChain is the
    # app's emulated keychain and stays, like every other keychain store.
    if [[ "$bundle_id_valid" == "true" ]] && mole_is_playcover_app "$app_path" &&
        [[ "${app_path##*/}" == "$bundle_id.app" ]]; then
        local playcover_root="${app_path%/Applications/*}"
        local playcover_file
        for playcover_file in \
            "$playcover_root/App Settings/$bundle_id.plist" \
            "$playcover_root/Keymapping/$bundle_id.plist" \
            "$playcover_root/Entitlements/$bundle_id.plist"; do
            [[ -f "$playcover_file" && ! -L "$playcover_file" ]] && files_to_clean+=("$playcover_file")
        done
        # Current PlayCover keeps each app's key maps in a folder of that name;
        # the .plist above is the older single-file layout.
        [[ -d "$playcover_root/Keymapping/$bundle_id" && ! -L "$playcover_root/Keymapping/$bundle_id" ]] &&
            files_to_clean+=("$playcover_root/Keymapping/$bundle_id")
        local playcover_alias
        for playcover_alias in "$HOME/Applications/PlayCover"/*.[aA][pP][pP]; do
            [[ -d "$playcover_alias" ]] || continue
            [[ "$(mole_playcover_alias_target "$playcover_alias" 2> /dev/null)" == "$app_path" ]] &&
                files_to_clean+=("$playcover_alias")
        done
    fi

    # Finder alias files in /Applications or ~/Applications pointing inside the
    # outgoing bundle (e.g. helper browser aliases) leave with the app.
    if [[ -n "$app_path" ]]; then
        local finder_alias_path=""
        while IFS= read -r finder_alias_path; do
            [[ -n "$finder_alias_path" ]] && files_to_clean+=("$finder_alias_path")
        done < <(_mole_find_app_finder_aliases "$app_path")
    fi

    # While another build of the family is installed, the family's
    # name-derived leaves ("Zed", "zed", ".plist", ".savedState") are its data
    # too: a channel build never takes the stable app's folders, and the stable
    # app never takes folders a channel still uses. Bundle-id leaves stay.
    local family_shared=false
    local -a family_leaves=()
    local family_leaf_line
    while IFS= read -r family_leaf_line; do
        [[ -n "$family_leaf_line" ]] && family_leaves+=("$family_leaf_line")
    done < <(_mole_app_family_shared_leaves "$app_name" "$app_path")
    [[ ${#family_leaves[@]} -gt 0 ]] && family_shared=true

    # Preserve discovery order while collapsing exact duplicates. A leftover
    # can be found first through a bundle-id prefix and again through an
    # embedded extension id; it should be previewed and removed only once.
    if [[ ${#files_to_clean[@]} -gt 0 ]]; then
        local -a unique_files_to_clean=()
        local candidate_path=""
        local seen_path=""
        local duplicate_path=false
        for candidate_path in "${files_to_clean[@]}"; do
            if [[ "$candidate_path" == *.[aA][pP][pP] ]] && _uninstall_live_candidate_is_selected "$candidate_path" "$app_path"; then
                continue
            fi
            duplicate_path=false
            if [[ "$family_shared" == "true" ]] &&
                _mole_path_is_family_leaf "$candidate_path" "${family_leaves[@]}"; then
                continue
            fi
            if [[ ${#unique_files_to_clean[@]} -gt 0 ]]; then
                for seen_path in "${unique_files_to_clean[@]}"; do
                    if [[ "$candidate_path" == "$seen_path" ]]; then
                        duplicate_path=true
                        break
                    fi
                done
            fi
            [[ "$duplicate_path" == "true" ]] || unique_files_to_clean+=("$candidate_path")
        done
        if [[ ${#unique_files_to_clean[@]} -gt 0 ]]; then
            printf '%s\n' "${unique_files_to_clean[@]}"
        fi
    fi
    rm -f -- "$discovery_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    return 0
}

get_diagnostic_report_paths_for_app() {
    local app_path="$1"
    local app_name="$2"
    local directory="$3"
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"
    local prefix=""
    local exec_name=""
    local nospace_name="${app_name// /}"

    [[ -z "$app_path" || -z "$app_name" || -z "$directory" ]] && return 0
    [[ ! -d "$directory" ]] && return 0

    if [[ -f "$app_path/Contents/Info.plist" ]]; then
        # plutil -extract reads one key; defaults read deserializes the whole
        # plist and routes through cfprefsd. Measured on this plist: ~4.1ms vs
        # ~2.3ms per call, and this runs per app inside protection loops.
        exec_name=$(plutil -extract CFBundleExecutable raw "$app_path/Contents/Info.plist" 2> /dev/null || echo "")
        if [[ -z "$exec_name" ]]; then
            exec_name=$(grep -A1 "CFBundleExecutable" "$app_path/Contents/Info.plist" 2> /dev/null | grep "<string>" | sed -n 's/.*<string>\([^<]*\)<\/string>.*/\1/p' | head -1)
        fi
    fi
    # Every unrenamed Electron app reports as Electron-*.ips; that prefix
    # would take other apps' reports, so use the app name instead.
    mole_is_shared_runtime_executable "$exec_name" && exec_name=""
    prefix="${exec_name:-$nospace_name}"
    [[ -z "$prefix" || ${#prefix} -lt 3 ]] && return 0
    # The Electron runtime app itself has no reports of its own to claim.
    mole_is_shared_runtime_executable "$prefix" && return 0
    local -a prefixes=("$prefix")
    if [[ "$prefix" != *" Helper" ]]; then
        prefixes+=("$prefix Helper")
    fi

    local dir_abs
    dir_abs=$(cd "$directory" 2> /dev/null && pwd -P 2> /dev/null) || return 0
    local scan_file=""
    scan_file=$(create_temp_file) || return 1
    local scan_rc=0
    _mole_uninstall_materialize_find0 "$scan_file" "$dir_abs" \
        -maxdepth 1 -type f -print0 || scan_rc=$?
    if [[ $scan_rc -ne 0 ]]; then
        rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return "$scan_rc"
    fi
    while IFS= read -r -d '' f; do
        [[ -z "$f" ]] && continue
        # find -print0 paths never end in a slash.
        local base="${f##*/}"
        local matched_prefix=false
        local report_prefix
        for report_prefix in "${prefixes[@]}"; do
            case "$base" in
                "$report_prefix".* | "$report_prefix"_* | "$report_prefix"-*)
                    matched_prefix=true
                    break
                    ;;
            esac
        done
        [[ "$matched_prefix" == "true" ]] || continue
        case "$base" in
            *.ips | *.crash | *.spin | *.diag) ;;
            *) continue ;;
        esac
        printf '%s\n' "$f"
    done < "$scan_file"
    rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    return 0
}

# Print the installed files of privileged helpers an app declares.
#
# SMJobBless requires the app to list each helper's exact label under
# SMPrivilegedExecutables, and installs it at two fixed paths. The label
# need not share the app's bundle id or name (TG Pro installs
# com.tunabellysoftware.TGFanHelper), so bundle-id and name matching miss it.
# Exact paths only, and the caller keeps system files review-only.
# Usage: _mole_uninstall_declared_helper_files <app_path> [library_root]
_mole_uninstall_declared_helper_files() {
    local app_info="${1:-}/Contents/Info.plist"
    local library_root="${2:-/Library}"
    [[ -n "${1:-}" && -f "$app_info" ]] || return 0

    local labels="" label helper_path
    labels=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        /usr/bin/plutil -extract SMPrivilegedExecutables raw "$app_info" 2> /dev/null) || return 0
    while IFS= read -r label; do
        # Reverse-DNS only, which also rejects slashes, "..", globs and blanks.
        mole_is_reverse_dns_bundle_id "$label" || continue
        # Any case: the system volume is usually case-insensitive.
        [[ "$label" == [Cc][Oo][Mm].[Aa][Pp][Pp][Ll][Ee].* ]] && continue
        for helper_path in "$library_root/LaunchDaemons/$label.plist" \
            "$library_root/PrivilegedHelperTools/$label"; do
            if [[ -e "$helper_path" || -L "$helper_path" ]]; then
                printf '%s\n' "$helper_path"
            fi
        done
    done <<< "$labels"
    return 0
}

# Print the system launch jobs that name the app as their owner.
#
# A job can state its app in AssociatedBundleIdentifiers under a label that
# shares nothing with the bundle id or the app name (Zoom, us.zoom.xos, installs
# us.zoom.updater.plist), so label matching misses it. A job that also names
# another app is not this app's alone and is left out.
# Exact ids only, and the caller keeps system files review-only.
# Usage: _mole_uninstall_associated_launch_jobs <bundle_id> [library_root]
_mole_uninstall_associated_launch_jobs() {
    local bundle_id="${1:-}" library_root="${2:-/Library}"
    mole_is_reverse_dns_bundle_id "$bundle_id" || return 0

    local plist
    local -a plists=()
    for plist in "$library_root/LaunchAgents"/*.plist "$library_root/LaunchDaemons"/*.plist; do
        [[ -f "$plist" && "${plist##*/}" != [Cc][Oo][Mm].[Aa][Pp][Pp][Ll][Ee].* ]] && plists+=("$plist")
    done
    [[ ${#plists[@]} -gt 0 ]] || return 0

    # One grep finds the few jobs that mention the id, so plutil runs only on
    # those. Both plist formats store an ASCII id as plain bytes.
    local mentions="" owners="" line owner owned
    mentions=$(LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        /usr/bin/grep -liF -- "$bundle_id" "${plists[@]}" 2> /dev/null) || true
    mole_ascii_lowercase bundle_id "$bundle_id"
    while IFS= read -r plist; do
        [[ -f "$plist" ]] || continue
        owners=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
            /usr/bin/plutil -extract AssociatedBundleIdentifiers xml1 -o - "$plist" 2> /dev/null) || continue
        owned=false
        # The value is one id or a list of them.
        while IFS= read -r line; do
            [[ "$line" == *"<string>"*"</string>"* ]] || continue
            owner="${line#*<string>}"
            mole_ascii_lowercase owner "${owner%%</string>*}"
            if [[ "$owner" != "$bundle_id" ]]; then
                owned=false
                break
            fi
            owned=true
        done <<< "$owners"
        [[ "$owned" == true ]] && printf '%s\n' "$plist"
    done <<< "$mentions"
    return 0
}

# Locate system-level application files
find_app_system_files() {
    local bundle_id="$1"
    local app_name="$2"
    local app_path="${3:-}"
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"
    local -a system_files=()
    local system_scan_file=""
    system_scan_file=$(create_temp_file) || return 1
    local system_scan_rc=0

    # Generate all naming variants (same as find_app_files for consistency)
    local nospace_name="${app_name// /}"
    local underscore_name="${app_name// /_}"
    local hyphen_name="${app_name// /-}"
    local lowercase_name=$(echo "$app_name" | /usr/bin/tr '[:upper:]' '[:lower:]')
    local lowercase_nospace=$(echo "$nospace_name" | /usr/bin/tr '[:upper:]' '[:lower:]')
    local lowercase_hyphen=$(echo "$hyphen_name" | /usr/bin/tr '[:upper:]' '[:lower:]')
    local lowercase_underscore=$(echo "$underscore_name" | /usr/bin/tr '[:upper:]' '[:lower:]')

    # Standard system path patterns
    local -a system_patterns=(
        "/Library/Application Support/$app_name"
        "/Library/Application Support/$bundle_id"
        "/Library/LaunchAgents/$bundle_id.plist"
        "/Library/LaunchDaemons/$bundle_id.plist"
        "/Library/Preferences/$bundle_id.plist"
        "/Library/Preferences/$app_name"
        "/Library/Preferences/$app_name.plist"
        "/Library/Receipts/$bundle_id.bom"
        "/Library/Receipts/$bundle_id.plist"
        "/Library/Frameworks/$app_name.framework"
        "/Library/Internet Plug-Ins/$app_name.plugin"
        "/Library/Input Methods/$app_name.app"
        "/Library/Input Methods/$bundle_id.app"
        "/Library/Audio/Plug-Ins/Components/$app_name.component"
        "/Library/Audio/Plug-Ins/VST/$app_name.vst"
        "/Library/Audio/Plug-Ins/VST3/$app_name.vst3"
        "/Library/Audio/Plug-Ins/Digidesign/$app_name.dpm"
        "/Library/QuickLook/$app_name.qlgenerator"
        "/Library/PreferencePanes/$app_name.prefPane"
        "/Library/Screen Savers/$app_name.saver"
        "/Library/Caches/$bundle_id"
        "/Library/Caches/$app_name"
        "/Library/Extensions/$app_name.kext"
        "/Library/StartupItems/$app_name"
        "/Library/Logs/$app_name"
        "/Library/Logs/$bundle_id"
    )

    # Add all naming variants for apps with spaces in name
    if [[ ${#app_name} -gt 3 && "$app_name" =~ [[:space:]] ]]; then
        system_patterns+=(
            "/Library/Application Support/$nospace_name"
            "/Library/Caches/$nospace_name"
            "/Library/Logs/$nospace_name"
            "/Library/Application Support/$underscore_name"
            "/Library/Application Support/$hyphen_name"
            "/Library/Preferences/$nospace_name"
            "/Library/Preferences/$nospace_name.plist"
            "/Library/Preferences/$underscore_name"
            "/Library/Preferences/$underscore_name.plist"
            "/Library/Preferences/$hyphen_name"
            "/Library/Preferences/$hyphen_name.plist"
            "/Library/Caches/$hyphen_name"
            "/Library/Caches/$lowercase_hyphen"
        )
    fi

    # Process patterns
    for p in "${system_patterns[@]}"; do
        [[ ! -e "$p" ]] && continue

        # Safety check: Skip if path ends with a common directory name (indicates empty app_name/bundle_id)
        case "$p" in
            /Library/Application\ Support | /Library/Application\ Support/ | \
                /Library/Caches | /Library/Caches/ | \
                /Library/Logs | /Library/Logs/ | \
                /Library/Preferences | /Library/Preferences/)
                continue
                ;;
        esac

        system_files+=("$p")
    done

    # Vendor-nested system support directories, e.g.:
    #   /Library/Application Support/Avid/Sibelius
    local vendor_nested_system_path vendor_nested_system_output=""
    system_scan_rc=0
    vendor_nested_system_output=$(find_vendor_nested_app_paths "$bundle_id" "$app_name" \
        "/Library/Application Support" \
        "/Library/Caches" \
        "/Library/Logs") || system_scan_rc=$?
    if [[ $system_scan_rc -ne 0 ]]; then
        rm -f -- "$system_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return "$system_scan_rc"
    fi
    while IFS= read -r vendor_nested_system_path; do
        [[ -n "$vendor_nested_system_path" && -e "$vendor_nested_system_path" ]] && system_files+=("$vendor_nested_system_path")
    done <<< "$vendor_nested_system_output"

    # Shared sample/support files are usually outside the user's Library but
    # are app-owned data (for example /Users/Shared/Sibelius ...).
    local shared_app_path shared_app_output=""
    system_scan_rc=0
    shared_app_output=$(find_shared_app_paths "$bundle_id" "$app_name" \
        "/Users/Shared") || system_scan_rc=$?
    if [[ $system_scan_rc -ne 0 ]]; then
        rm -f -- "$system_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return "$system_scan_rc"
    fi
    while IFS= read -r shared_app_path; do
        [[ -n "$shared_app_path" && -e "$shared_app_path" ]] && system_files+=("$shared_app_path")
    done <<< "$shared_app_output"

    # System LaunchAgents/LaunchDaemons often use bundle-id-derived helper
    # labels (for example "<bundle>.ProxyConfigHelper.plist"), so scan for
    # validated reverse-DNS bundle-id prefixes before falling back to app name.
    # The two -name patterns are anchored at the dot boundary so that, e.g.,
    # bundle "com.foo" matches "com.foo.plist" and "com.foo.helper.plist" but
    # NOT "com.foobar.plist" from an unrelated vendor.
    if mole_is_reverse_dns_bundle_id "$bundle_id"; then
        for base in /Library/LaunchAgents /Library/LaunchDaemons; do
            [[ -d "$base" ]] || continue
            system_scan_rc=0
            _mole_uninstall_materialize_find0 "$system_scan_file" "$base" \
                -maxdepth 1 \( -name "${bundle_id}.plist" -o \
                -name "${bundle_id}.*.plist" \) -print0 || system_scan_rc=$?
            if [[ $system_scan_rc -ne 0 ]]; then
                rm -f -- "$system_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$system_scan_rc"
            fi
            while IFS= read -r -d '' plist; do
                system_files+=("$plist")
            done < "$system_scan_file"
        done
    fi

    # System jobs are review-only. Keep helper substring matches literal and
    # case-sensitive; only a whole label can differ in case (NetBird ships
    # netbird.plist). A folded substring would also claim netbirdbackup.plist.
    if [[ ${#app_name} -ge 5 ]] && ! _mole_uninstall_is_common_app_name "$app_name"; then
        for base in /Library/LaunchAgents /Library/LaunchDaemons; do
            [[ -d "$base" ]] || continue
            system_scan_rc=0
            _mole_uninstall_materialize_find0 "$system_scan_file" "$base" \
                -maxdepth 1 -name '*.plist' -print0 || system_scan_rc=$?
            if [[ $system_scan_rc -ne 0 ]]; then
                rm -f -- "$system_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$system_scan_rc"
            fi
            while IFS= read -r -d '' plist; do
                local plist_name="${plist##*/}" stem
                [[ "$plist_name" == com.apple.* ]] && continue
                stem="${plist_name%.plist}"
                if [[ "$stem" != *"$app_name"* ]]; then
                    [[ ${#stem} -eq ${#app_name} ]] || continue
                    mole_ascii_lowercase stem "$stem"
                    [[ "$stem" == "$lowercase_name" ]] || continue
                fi
                system_files+=("$plist")
            done < "$system_scan_file"
        done
    fi

    # Privileged Helper Tools and Receipts (special handling)
    # Only search with bundle_id if it's valid (not empty and not "unknown")
    if mole_is_reverse_dns_bundle_id "$bundle_id"; then
        if [[ -d /Library/PrivilegedHelperTools ]]; then
            system_scan_rc=0
            _mole_uninstall_materialize_find0 "$system_scan_file" \
                /Library/PrivilegedHelperTools -maxdepth 1 -print0 || system_scan_rc=$?
            if [[ $system_scan_rc -ne 0 ]]; then
                rm -f -- "$system_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$system_scan_rc"
            fi
            while IFS= read -r -d '' helper; do
                if mole_name_starts_with_bundle_id_boundary "$helper" "$bundle_id"; then
                    system_files+=("$helper")
                fi
            done < "$system_scan_file"
        fi

        if [[ -d /private/var/db/receipts ]]; then
            system_scan_rc=0
            _mole_uninstall_materialize_find0 "$system_scan_file" \
                /private/var/db/receipts -maxdepth 1 -print0 || system_scan_rc=$?
            if [[ $system_scan_rc -ne 0 ]]; then
                rm -f -- "$system_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$system_scan_rc"
            fi
            while IFS= read -r -d '' receipt; do
                if mole_name_starts_with_bundle_id_boundary "$receipt" "$bundle_id"; then
                    system_files+=("$receipt")
                fi
            done < "$system_scan_file"
        fi
    fi

    # Helpers the app declares, and launch jobs that name the app, under a label
    # unrelated to its bundle id or name. The sibling guard passes "unknown"
    # while another copy survives, and that copy still needs its helper, so a
    # demoted id skips this lookup too.
    if mole_is_reverse_dns_bundle_id "$bundle_id"; then
        local declared_file
        while IFS= read -r declared_file; do
            [[ -n "$declared_file" ]] && system_files+=("$declared_file")
        done < <(
            _mole_uninstall_declared_helper_files "$app_path"
            _mole_uninstall_associated_launch_jobs "$bundle_id"
        )
    fi

    # Some vendors name privileged helpers after the product rather than the
    # bundle id. System remnants are review-only in the CLI, but keep
    # conservative name guards to avoid noisy system matches: reject common app
    # words case-insensitively and require each matched variant to be at least
    # 5 characters, since nospace variants can be shorter than app_name itself.
    local -a helper_name_variants=()
    if ! _mole_uninstall_is_common_app_name "$app_name"; then
        local name_variant
        for name_variant in "$lowercase_name" "$lowercase_nospace" "$lowercase_hyphen" "$lowercase_underscore"; do
            if [[ ${#name_variant} -ge 5 ]]; then
                helper_name_variants+=("$name_variant")
            fi
        done
    fi
    if [[ ${#helper_name_variants[@]} -gt 0 && -d /Library/PrivilegedHelperTools ]]; then
        system_scan_rc=0
        _mole_uninstall_materialize_find0 "$system_scan_file" \
            /Library/PrivilegedHelperTools -maxdepth 1 -print0 || system_scan_rc=$?
        if [[ $system_scan_rc -ne 0 ]]; then
            rm -f -- "$system_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$system_scan_rc"
        fi
        while IFS= read -r -d '' helper; do
            local helper_name
            local helper_lower
            helper_name=$(basename "$helper")
            [[ "$helper_name" =~ ^com\.apple\. ]] && continue
            helper_lower=$(_mole_uninstall_lower "$helper_name")
            if _mole_uninstall_name_variant_matches "$helper_lower" "${helper_name_variants[@]}"; then
                system_files+=("$helper")
            fi
        done < "$system_scan_file"
    fi

    # Raycast system-level files (own names only, see find_app_files)
    if [[ "$bundle_id" == "com.raycast.macos" ]]; then
        if [[ -d "/Library/Application Support" ]]; then
            system_scan_rc=0
            _mole_uninstall_materialize_find0 "$system_scan_file" \
                "/Library/Application Support" -maxdepth 1 -type d \
                \( "${_MOLE_RAYCAST_FOLDER_NAMES[@]}" \) -print0 || system_scan_rc=$?
            if [[ $system_scan_rc -ne 0 ]]; then
                rm -f -- "$system_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                return "$system_scan_rc"
            fi
            while IFS= read -r -d '' p; do
                system_files+=("$p")
            done < "$system_scan_file"
        fi
    fi

    local receipt_files=""
    system_scan_rc=0
    receipt_files=$(find_app_receipt_files "$bundle_id") || system_scan_rc=$?
    if [[ $system_scan_rc -ne 0 ]]; then
        rm -f -- "$system_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return "$system_scan_rc"
    fi

    # Same family rule as find_app_files: /Library/Application Support/Firefox
    # stays while Firefox Developer Edition is installed.
    local -a family_leaves=()
    local family_leaf_line
    while IFS= read -r family_leaf_line; do
        [[ -n "$family_leaf_line" ]] && family_leaves+=("$family_leaf_line")
    done < <(_mole_app_family_shared_leaves "$app_name" "$app_path")
    local combined_files="" system_file
    if [[ ${#system_files[@]} -gt 0 ]]; then
        for system_file in "${system_files[@]}"; do
            if [[ "$system_file" == *.[aA][pP][pP] ]] && _uninstall_live_candidate_is_selected "$system_file" "$app_path"; then
                continue
            fi
            if [[ ${#family_leaves[@]} -gt 0 ]] &&
                _mole_path_is_family_leaf "$system_file" "${family_leaves[@]}"; then
                continue
            fi
            combined_files+="${combined_files:+$'\n'}$system_file"
        done
    fi

    if [[ -n "$receipt_files" ]]; then
        if [[ -n "$combined_files" ]]; then
            combined_files+=$'\n'
        fi
        combined_files+="$receipt_files"
    fi

    if [[ -n "$combined_files" ]]; then
        printf '%s\n' "$combined_files" | sort -u
    fi
    rm -f -- "$system_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    return 0
}

# Locate files using installation receipts (BOM)
find_app_receipt_files() {
    local bundle_id="$1"
    local _MOLE_UNINSTALL_DISCOVERY_DEADLINE="${_MOLE_UNINSTALL_DISCOVERY_DEADLINE:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}"

    # Skip if no bundle ID
    [[ -z "$bundle_id" || "$bundle_id" == "unknown" ]] && return 0

    # Validate bundle_id format to prevent wildcard or defaults-domain abuse.
    if ! mole_is_reverse_dns_bundle_id "$bundle_id"; then
        debug_log "Invalid bundle_id format: $bundle_id"
        return 0
    fi

    local -a receipt_files=()
    local -a bom_files=()
    local receipt_scan_file=""
    receipt_scan_file=$(create_temp_file) || return 1

    # Find receipts matching the bundle ID
    # Usually in /var/db/receipts/
    if [[ -d /private/var/db/receipts ]]; then
        local receipt_scan_rc=0
        _mole_uninstall_materialize_find0 "$receipt_scan_file" \
            /private/var/db/receipts -maxdepth 1 -name "*.bom" \
            -print0 || receipt_scan_rc=$?
        if [[ $receipt_scan_rc -ne 0 ]]; then
            rm -f -- "$receipt_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$receipt_scan_rc"
        fi
        while IFS= read -r -d '' bom; do
            if mole_name_starts_with_bundle_id_boundary "$bom" "$bundle_id"; then
                bom_files+=("$bom")
            fi
        done < "$receipt_scan_file"
    fi

    # Process bom files if any found
    if [[ ${#bom_files[@]} -gt 0 ]]; then
        for bom_file in "${bom_files[@]}"; do
            [[ ! -f "$bom_file" ]] && continue

            # Parse bom file
            # lsbom -f: file paths only
            # -s: suppress output (convert to text)
            local bom_content=""
            local bom_rc=0
            local bom_timeout=""
            bom_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
                "$_MOLE_UNINSTALL_DISCOVERY_DEADLINE") || bom_rc=$?
            if [[ $bom_rc -eq 0 ]]; then
                bom_content=$(run_with_timeout "$bom_timeout" lsbom \
                    -f -s "$bom_file" < /dev/null 2> /dev/null) || bom_rc=$?
            fi
            if [[ $bom_rc -ne 0 ]]; then
                if mole_rc_timeout_or_signal "$bom_rc"; then
                    rm -f -- "$receipt_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
                    return "$bom_rc"
                fi
                debug_log "Skipping unreadable uninstall receipt: $bom_file"
                continue
            fi

            while IFS= read -r file_path; do
                # Standardize path (remove leading dot)
                local clean_path="${file_path#.}"

                # Ensure absolute path
                if [[ "$clean_path" != /* ]]; then
                    clean_path="/$clean_path"
                fi

                # Path traversal protection: reject paths containing ..
                if [[ "$clean_path" =~ \.\. ]]; then
                    debug_log "Rejected path traversal in BOM: $clean_path"
                    continue
                fi

                # Normalize path (remove duplicate slashes)
                [[ "$clean_path" != *"//"* ]] || clean_path=$(tr -s "/" <<< "$clean_path")

                if receipt_payload_path_is_allowlisted "$clean_path" "$bundle_id" && [[ -e "$clean_path" ]]; then
                    # Skip top-level directories
                    if [[ "$clean_path" == "/Applications" || "$clean_path" == "/Library" ]]; then
                        continue
                    fi

                    if declare -f should_protect_path > /dev/null 2>&1; then
                        if should_protect_path "$clean_path"; then
                            continue
                        fi
                    fi

                    receipt_files+=("$clean_path")
                fi

            done <<< "$bom_content"
        done
    fi
    if [[ ${#receipt_files[@]} -gt 0 ]]; then
        printf '%s\n' "${receipt_files[@]}"
    fi
    rm -f -- "$receipt_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    return 0
}

receipt_payload_path_is_allowlisted() {
    local clean_path="$1"
    local bundle_id="$2"
    local base="${clean_path##*/}"

    [[ -n "$clean_path" && -n "$bundle_id" ]] || return 1
    mole_is_reverse_dns_bundle_id "$bundle_id" || return 1

    case "$clean_path" in
        /Library/LaunchAgents/*.plist | /Library/LaunchDaemons/*.plist)
            [[ "$base" == "$bundle_id.plist" || "$base" == "$bundle_id."*.plist ]]
            return
            ;;
        /Library/PrivilegedHelperTools/*)
            mole_name_starts_with_bundle_id_boundary "$base" "$bundle_id"
            return
            ;;
        /private/var/db/receipts/*)
            [[ "$base" == "$bundle_id.bom" || "$base" == "$bundle_id.plist" || "$base" == "$bundle_id."* ]]
            return
            ;;
    esac

    return 1
}

# A CFBundleExecutable is attacker-controlled, and pgrep/pkill read their
# argument as an extended regular expression: a crafted ".*" matches nearly
# every process, turning a name-based probe or kill into a machine-wide one.
# Escape the same ERE metacharacters as _mole_regex_escape (a backslash before
# any other byte is undefined in POSIX ERE and GNU grep warns "stray \") and
# reject the shapes a real executable name cannot have, so callers fail closed
# instead of handing pgrep an empty pattern, which matches every process.
_mole_process_pattern_literal() {
    local value="${1:-}"

    [[ -n "$value" ]] || return 1
    [[ ! "$value" =~ [[:cntrl:]] ]] || return 1
    printf '%s' "$value" | LC_ALL=C sed 's/[][(){}.^$*+?|\\]/\\&/g'
}

# Terminate a running application during uninstall.
# The user has already confirmed removal, so after the graceful Quit Apple
# Event we escalate through SIGTERM and SIGKILL (and one sudo retry when
# non-interactive sudo is already cached) to avoid leaving a zombie process
# after "Uninstall complete". Apps that need to flush state get the graceful
# Quit window first; apps that stall past it lose unsaved work, which the
# user has implicitly accepted by confirming.
# Poll after a signal so an already-exited app does not consume the whole
# grace period. Keep the original two-second sleep budget and signal statuses.
# The pattern is a name already escaped by _mole_process_pattern_literal, so
# pgrep matches it as a literal instead of an ERE.
_mole_wait_for_app_exit() {
    local pattern="$1" ticks=20 probe_rc=0 sleep_rc=0
    while :; do
        probe_rc=0
        pgrep -x "$pattern" > /dev/null 2>&1 || probe_rc=$?
        [[ $probe_rc -ge 128 ]] && return "$probe_rc"
        [[ $probe_rc -eq 0 ]] || return 0
        [[ $ticks -gt 0 ]] || return 1
        sleep_rc=0
        sleep 0.1 || sleep_rc=$?
        [[ $sleep_rc -ge 128 ]] && return "$sleep_rc"
        ticks=$((ticks - 1))
    done
}

force_kill_app() {
    local app_name="$1"
    local app_path="${2:-""}"

    if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
        debug_log "[DRY RUN] Would terminate running app: $app_name"
        return 0
    fi

    # Get the executable name and bundle id from Info.plist when available.
    # bundle id is preferred for the AppleScript Quit step because it is more
    # precise than the display name (which may be localized).
    local exec_name=""
    local bundle_id=""
    local info_plist="$app_path/Contents/Info.plist"
    # A flat PlayCover bundle keeps its plist at the root; falling back to the
    # display name there could match a different app with the same name.
    [[ -n "$app_path" ]] && mole_is_playcover_app "$app_path" && info_plist="$app_path/Info.plist"
    local wrapped_plist=""
    wrapped_plist=$(mole_ios_wrapper_info_plist "$app_path") && info_plist="$wrapped_plist"
    if [[ -n "$app_path" && -e "$info_plist" ]]; then
        # Targeted key reads (see the CFBundleExecutable note above): defaults
        # read parses the entire plist for one value.
        exec_name=$(plutil -extract CFBundleExecutable raw "$info_plist" 2> /dev/null || echo "")
        bundle_id=$(plutil -extract CFBundleIdentifier raw "$info_plist" 2> /dev/null || echo "")
    fi

    # Use executable name for precise matching, fallback to app name
    local match_pattern="${exec_name:-$app_name}"

    # Defensive guard: even though should_protect_from_uninstall (bin/uninstall.sh)
    # filters protected bundle IDs out of the selection list, match_pattern comes
    # from CFBundleExecutable (a string a third-party .app can set freely). Refuse
    # to AppleScript-Quit or pkill any pattern that exactly matches a critical
    # system process name. force_kill_app is a public function; future callers
    # must not be able to weaponise a spoofed executable name to take down Finder,
    # Dock, loginwindow, etc.
    case "$match_pattern" in
        Finder | Dock | loginwindow | WindowServer | SystemUIServer | launchd | coreaudiod | NotificationCenter | ControlCenter | Spotlight)
            debug_log "force_kill_app: refusing to operate on system process name '$match_pattern'"
            return 1
            ;;
    esac
    # A shared runtime name such as Electron matches every unrenamed Electron
    # app, so name-based probes and kills would reach apps the user did not
    # select. iPhone and iPad apps share names too: a Flutter one ships its
    # executable as Runner by default. Only Apple Events addressed by bundle id stay exact:
    # quit the app if it runs, and report it as possibly running when it does
    # not exit.
    if [[ -n "$wrapped_plist" ]] || mole_is_shared_runtime_executable "$match_pattern"; then
        debug_log "force_kill_app: no name-based kill for '$match_pattern', whose name can belong to another app"
        [[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]] && return 0
        command -v osascript > /dev/null 2>&1 || return 1
        mole_is_reverse_dns_bundle_id "$bundle_id" || return 1
        local shared_state="" shared_rc=0 shared_wait=20
        while true; do
            shared_rc=0
            shared_state=$(run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" \
                osascript -e "application id \"$bundle_id\" is running" 2>&1 < /dev/null) || shared_rc=$?
            [[ $shared_rc -ge 128 ]] && return "$shared_rc"
            # The answer is the last line; a system warning can precede it.
            shared_state="${shared_state##*$'\n'}"
            [[ $shared_rc -eq 0 && "$shared_state" == "false" ]] && return 0
            # The uninstall already unregistered the bundle, so a closed app no
            # longer resolves (-1728). A running one still does.
            [[ $shared_rc -ne 0 && "$shared_state" == *"(-1728)"* ]] && return 0
            [[ $shared_rc -eq 0 && "$shared_state" == "true" ]] || return 1
            [[ $shared_wait -gt 0 ]] || return 1
            if [[ $shared_wait -eq 20 ]]; then
                run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" \
                    osascript -e "tell application id \"$bundle_id\" to quit" > /dev/null 2>&1 < /dev/null || shared_rc=$?
                [[ $shared_rc -ge 128 ]] && return "$shared_rc"
            fi
            sleep 0.1 || return $?
            shared_wait=$((shared_wait - 1))
        done
    fi

    # match_pattern comes from the bundle, not from Mole: probe and signal its
    # literal name only. A name that cannot be a real process name (empty or
    # holding a control byte) is refused instead of reaching pgrep, whose
    # empty pattern matches every process.
    local escaped_pattern="" pattern_rc=0
    escaped_pattern=$(_mole_process_pattern_literal "$match_pattern") || pattern_rc=$?
    if [[ $pattern_rc -ne 0 ]]; then
        debug_log "force_kill_app: refusing unsafe process pattern '$match_pattern'"
        return 1
    fi

    # Check if process is running using exact match only
    local process_probe_rc=0
    pgrep -x "$escaped_pattern" > /dev/null 2>&1 || process_probe_rc=$?
    [[ $process_probe_rc -ge 128 ]] && return "$process_probe_rc"
    if [[ $process_probe_rc -ne 0 ]]; then
        return 0
    fi

    # Send a graceful Quit Apple Event first. Many Tauri/Electron/SwiftUI GUI
    # apps install an event loop that ignores SIGTERM but responds to the
    # standard "quit" Apple Event by going through their normal terminate
    # flow (including unsaved-state prompts). osascript is best-effort: we
    # cap the wait so a hung app, an automation-permission dialog, or a
    # missing osascript binary can never stall the uninstall.
    if [[ "${MOLE_TEST_MODE:-0}" != "1" && "${MOLE_TEST_NO_AUTH:-0}" != "1" ]] &&
        command -v osascript > /dev/null 2>&1; then
        local quit_target=""
        if mole_is_reverse_dns_bundle_id "$bundle_id"; then
            quit_target="id \"$bundle_id\""
        else
            # Escape embedded double quotes in app_name before passing into
            # the AppleScript literal.
            local escaped_name=""
            mole_applescript_escape escaped_name "$app_name"
            quit_target="\"$escaped_name\""
        fi
        run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" osascript -e "tell application $quit_target to quit" > /dev/null 2>&1 < /dev/null &
        local quit_pid=$!
        # Poll briefly so the kill ladder skips when the app exits cleanly.
        local quit_wait=20
        while [[ $quit_wait -gt 0 ]]; do
            process_probe_rc=0
            pgrep -x "$escaped_pattern" > /dev/null 2>&1 || process_probe_rc=$?
            [[ $process_probe_rc -ge 128 ]] && return "$process_probe_rc"
            [[ $process_probe_rc -eq 0 ]] || break
            local sleep_rc=0
            sleep 0.1 || sleep_rc=$?
            [[ $sleep_rc -ge 128 ]] && return "$sleep_rc"
            ((quit_wait--))
        done
        local quit_rc=0
        wait "$quit_pid" 2> /dev/null || quit_rc=$?
        [[ $quit_rc -ge 128 ]] && return "$quit_rc"
    fi

    # Graceful Quit landed: skip the kill ladder entirely.
    process_probe_rc=0
    pgrep -x "$escaped_pattern" > /dev/null 2>&1 || process_probe_rc=$?
    [[ $process_probe_rc -ge 128 ]] && return "$process_probe_rc"
    if [[ $process_probe_rc -ne 0 ]]; then
        return 0
    fi

    # Escalate: SIGTERM, then SIGKILL, then one sudo SIGKILL retry when a
    # cached sudo session is already available (no new prompt). The user
    # confirmed uninstall, so a still-running process at this point is
    # blocking a clean result and we trade unsaved state for that.
    local kill_rc=0
    pkill -x "$escaped_pattern" 2> /dev/null || kill_rc=$?
    [[ $kill_rc -ge 128 ]] && return "$kill_rc"
    local sleep_rc=0
    _mole_wait_for_app_exit "$escaped_pattern" || sleep_rc=$?
    [[ $sleep_rc -ge 128 ]] && return "$sleep_rc"
    process_probe_rc=0
    pgrep -x "$escaped_pattern" > /dev/null 2>&1 || process_probe_rc=$?
    [[ $process_probe_rc -ge 128 ]] && return "$process_probe_rc"
    if [[ $process_probe_rc -ne 0 ]]; then
        return 0
    fi

    kill_rc=0
    pkill -9 -x "$escaped_pattern" 2> /dev/null || kill_rc=$?
    [[ $kill_rc -ge 128 ]] && return "$kill_rc"
    sleep_rc=0
    _mole_wait_for_app_exit "$escaped_pattern" || sleep_rc=$?
    [[ $sleep_rc -ge 128 ]] && return "$sleep_rc"
    process_probe_rc=0
    pgrep -x "$escaped_pattern" > /dev/null 2>&1 || process_probe_rc=$?
    [[ $process_probe_rc -ge 128 ]] && return "$process_probe_rc"
    if [[ $process_probe_rc -ne 0 ]]; then
        return 0
    fi

    local sudo_probe_rc=1
    if [[ "${MOLE_TEST_MODE:-0}" != "1" && "${MOLE_TEST_NO_AUTH:-0}" != "1" ]]; then
        sudo_probe_rc=0
        sudo -n true 2> /dev/null || sudo_probe_rc=$?
        [[ $sudo_probe_rc -ge 128 ]] && return "$sudo_probe_rc"
    fi
    if [[ $sudo_probe_rc -eq 0 ]]; then
        kill_rc=0
        sudo pkill -9 -x "$escaped_pattern" 2> /dev/null || kill_rc=$?
        [[ $kill_rc -ge 128 ]] && return "$kill_rc"
        sleep_rc=0
        _mole_wait_for_app_exit "$escaped_pattern" || sleep_rc=$?
        [[ $sleep_rc -ge 128 ]] && return "$sleep_rc"
    fi

    # Final retries for stubborn processes (e.g. apps mid-fsync that need a
    # moment to fully exit after SIGKILL).
    local retries=3
    while [[ $retries -gt 0 ]]; do
        process_probe_rc=0
        pgrep -x "$escaped_pattern" > /dev/null 2>&1 || process_probe_rc=$?
        [[ $process_probe_rc -ge 128 ]] && return "$process_probe_rc"
        if [[ $process_probe_rc -ne 0 ]]; then
            return 0
        fi
        sleep_rc=0
        sleep 1 || sleep_rc=$?
        [[ $sleep_rc -ge 128 ]] && return "$sleep_rc"
        ((retries--))
    done

    process_probe_rc=0
    pgrep -x "$escaped_pattern" > /dev/null 2>&1 || process_probe_rc=$?
    [[ $process_probe_rc -ge 128 ]] && return "$process_probe_rc"
    [[ $process_probe_rc -eq 0 ]] && return 1
    return 0
}

# Note: calculate_total_size() is defined in lib/core/file_ops.sh
