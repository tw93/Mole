#!/bin/bash
# Mole - Bundle ID resolution.
# Resolves whether a bundle ID belongs to an installed application on this system.
# Spotlight (mdfind) is unreliable: indexing can be off for /Applications, Homebrew
# installs sometimes skip metadata importers, and Spotlight rarely indexes helpers
# embedded inside .app bundles. This resolver falls back to a direct filesystem
# scan that reads each app's Info.plist and checks SMJobBless-registered helpers.

if [[ -n "${_MOLE_BUNDLE_RESOLVER_LOADED:-}" ]]; then
    return 0
fi
readonly _MOLE_BUNDLE_RESOLVER_LOADED=1

if [[ -z "${MOLE_TIMEOUTS_LOADED:-}" ]]; then
    _mole_src="${BASH_SOURCE[0]}"
    _mole_dir="${_mole_src%/*}"
    [[ "$_mole_dir" == "$_mole_src" ]] && _mole_dir="."
    _MOLE_BUNDLE_RESOLVER_DIR="$(cd "$_mole_dir" && pwd)"
    unset _mole_src _mole_dir
    # shellcheck source=lib/core/timeouts.sh
    source "$_MOLE_BUNDLE_RESOLVER_DIR/timeouts.sh"
fi

# Standard locations for installed apps on macOS. Overridable from tests.
_MOLE_BUNDLE_RESOLVER_APP_ROOTS=(
    "/Applications"
    "/Applications/Setapp"
    "/Applications/Utilities"
    "/System/Applications"
    "/System/Applications/Utilities"
    "$HOME/Applications"
    "$HOME/Library/Application Support/Setapp/Applications"
    "/opt/homebrew/Caskroom"
    "/usr/local/Caskroom"
    "/Library/Input Methods"
    "$HOME/Library/Input Methods"
)

# A few macOS apps (NetBird UI) ship Info.plist and their executable at the
# bundle root with no Contents/ directory. Accept that layout only with the
# evidence of a real app: the plist names a CFBundleExecutable that sits next
# to it as a regular executable file, not a link. A flat directory holding only
# a plist, or a PlayCover alias whose files link into its container, still
# fails, so the caller keeps failing closed there.
mole_flat_bundle_info_plist() {
    local app="$1"
    local info="$app/Info.plist"
    # Launcher aliases in this folder are decided by the strict alias check only.
    [[ "${app%/*}" != "$HOME/Applications/PlayCover" ]] || return 1
    [[ ! -e "$app/Contents" && ! -L "$app/Contents" && -f "$info" && ! -L "$info" ]] || return 1
    local executable=""
    executable=$(/usr/bin/plutil -extract CFBundleExecutable raw "$info" 2> /dev/null) || return 1
    [[ -n "$executable" && "$executable" != */* && "$executable" != . && "$executable" != .. ]] || return 1
    [[ -f "$app/$executable" && -x "$app/$executable" && ! -L "$app/$executable" ]] || return 1
    printf '%s\n' "$info"
}

# Return 0 when Spotlight answers a bundle-id query at all, proven by finding
# Finder; 1 when it does not (indexing off, a broken store, a timeout). A
# Spotlight miss alone cannot rule out an app installed outside the scanned
# roots, so callers that delete a live service ask this before trusting one.
# Statuses of 128 and above are signals and are passed on.
mole_spotlight_answers_bundle_queries() {
    local deadline_seconds="${1:-}"
    command -v mdfind > /dev/null 2>&1 || return 1
    local probe_timeout="$MOLE_TIMEOUT_QUICK_DETECT_SEC"
    if [[ -n "$deadline_seconds" ]] && declare -f _mole_timeout_with_deadline > /dev/null 2>&1; then
        probe_timeout=$(_mole_timeout_with_deadline "$probe_timeout" "$deadline_seconds") || return 1
    fi
    local answer="" probe_rc=0
    if declare -f run_with_timeout > /dev/null 2>&1; then
        answer=$(run_with_timeout "$probe_timeout" mdfind -onlyin /System/Library/CoreServices \
            "kMDItemCFBundleIdentifier == 'com.apple.finder'" 2> /dev/null) || probe_rc=$?
    else
        answer=$(mdfind -onlyin /System/Library/CoreServices \
            "kMDItemCFBundleIdentifier == 'com.apple.finder'" 2> /dev/null) || probe_rc=$?
    fi
    [[ $probe_rc -ge 128 ]] && return "$probe_rc"
    [[ $probe_rc -eq 0 ]] || return 1
    /usr/bin/grep -qxF /System/Library/CoreServices/Finder.app <<< "$answer"
}

# Return 0 only when an app root is proven gone, as lstat's ENOENT or ENOTDIR
# would say: the nearest visible ancestor is a folder this user can search, or
# is not a folder at all (links before the root are followed, as lstat does).
# A root behind a folder this user cannot search is unknown: its apps may be
# there.
_mole_bundle_app_root_proven_absent() {
    local root="$1"
    [[ "$root" == /* && ! -e "$root" && ! -L "$root" ]] || return 1
    local ancestor="$root"
    while [[ "$ancestor" != / ]]; do
        ancestor="${ancestor%/*}"
        [[ -n "$ancestor" ]] || ancestor=/
        if [[ -e "$ancestor" ]]; then
            [[ ! -d "$ancestor" || -x "$ancestor" ]]
            return
        fi
    done
    return 1
}

# Return 0 if some installed app either has the given CFBundleIdentifier, or
# registers a privileged helper with that ID via SMJobBless
# (Contents/Library/LaunchServices/<id>). Return 1 otherwise.
# An optional verifier receives exact app paths and may record a valid match.
# When supplied, 1 requires a complete miss; 0 can also mean uncertainty.
#
# Intended for orphan/stale detection: answering "is this launchagent or
# privileged helper associated with an app that still exists on disk?"
bundle_has_installed_app() {
    local bundle_id="$1"
    local deadline_seconds="${2:-$((SECONDS + MOLE_TIMEOUT_DISK_VERIFY_SEC))}" verify_match="${3:-}"
    [[ -z "$bundle_id" ]] && return 1
    [[ -z "$verify_match" ]] || declare -F "$verify_match" > /dev/null || return 0

    # Reject malformed IDs to avoid feeding junk into mdfind/find.
    mole_is_reverse_dns_bundle_id "$bundle_id" || return 1

    # Bundle IDs are case-insensitive on macOS and helper suffixes ship in both
    # cases (com.foo.app.helper, com.stclairsoft.AppTamer.Helper), so derive the
    # parent ID and compare identifiers on lowercased copies. See #1210.
    local bundle_id_lower
    bundle_id_lower=$(printf '%s' "$bundle_id" | /usr/bin/tr '[:upper:]' '[:lower:]')

    local parent_id_lower=""
    local suffix
    local spotlight_rc=1 match_rc seen=false app
    for suffix in ".helper" ".daemon" ".agent" ".xpc" ".service"; do
        [[ -z "$verify_match" ]] || break
        if [[ "$bundle_id_lower" == *"$suffix" ]]; then
            parent_id_lower="${bundle_id_lower%"$suffix"}"
            break
        fi
    done

    # Spotlight asks for the parent too: an app installed outside every root
    # below (a Downloads copy, an external disk) answers only to its own id.
    local spotlight_query="kMDItemCFBundleIdentifier == '$bundle_id'c"
    [[ -z "$parent_id_lower" ]] ||
        spotlight_query="$spotlight_query || kMDItemCFBundleIdentifier == '$parent_id_lower'c"

    # Fast path: Spotlight. Gated with a timeout because mdfind has been known
    # to wedge on misconfigured indexes.
    if command -v mdfind > /dev/null 2>&1; then
        # Ordinary lookup failures fall through to the filesystem scan below;
        # signals are propagated so a destructive caller cannot ignore Ctrl-C.
        local hit=""
        if declare -f run_with_timeout > /dev/null 2>&1; then
            local mdfind_timeout="$MOLE_TIMEOUT_QUICK_DETECT_SEC"
            if [[ -n "$deadline_seconds" ]] && declare -f _mole_timeout_with_deadline > /dev/null 2>&1; then
                mdfind_timeout=$(_mole_timeout_with_deadline "$mdfind_timeout" "$deadline_seconds") || return 0
            fi
            local mdfind_rc=0
            hit=$(run_with_timeout "$mdfind_timeout" mdfind \
                "$spotlight_query" 2> /dev/null) || mdfind_rc=$?
            [[ $mdfind_rc -ge 128 ]] && return "$mdfind_rc"
        else
            local mdfind_rc=0
            hit=$(mdfind "$spotlight_query" 2> /dev/null) || mdfind_rc=$?
            [[ $mdfind_rc -ge 128 ]] && return "$mdfind_rc"
        fi
        spotlight_rc=$mdfind_rc
        if [[ -z "$verify_match" ]]; then
            [[ -n "${hit%%$'\n'*}" ]] && return 0
        elif [[ $spotlight_rc -eq 0 && -n "$hit" ]]; then
            seen=true
            while IFS= read -r app; do
                match_rc=0
                "$verify_match" "$app" || match_rc=$?
                [[ $match_rc -ne 0 ]] || return 0
                [[ $match_rc -lt 128 ]] || return "$match_rc"
            done <<< "$hit"
        fi
    fi

    # Slow path: walk known app roots. Reads each Info.plist CFBundleIdentifier
    # and checks for an SMJobBless helper registered under this bundle ID. This
    # covers the two classes of false positive we saw:
    #   - App-owned launch agents whose bundle ID Spotlight failed to index
    #     (e.g. org.keepassxc.KeePassXC from Homebrew) -- issue #732
    #   - Privileged helpers embedded in a parent .app under
    #     Contents/Library/LaunchServices/<helper-bundle-id> (e.g. the Adobe
    #     ARMDC helpers shipped inside Adobe Acrobat DC.app) -- issue #733

    local -a mapped_app_bundles=()
    if [[ "$bundle_id" == "com.microsoft.autoupdate.helper" || "$bundle_id" =~ ^com\.microsoft\.office\.licensingV[0-9]+\.helper$ ]]; then
        # Office renumbers its licensing helper (V2, V3, V10+, #2140);
        # every generation is shared by the same Office apps.
        mapped_app_bundles=(
            "com.microsoft.Word"
            "com.microsoft.Excel"
            "com.microsoft.Powerpoint"
            "com.microsoft.Outlook"
            "com.microsoft.OneNote"
        )
    fi

    local app_root info app_bundle
    for app_root in "${_MOLE_BUNDLE_RESOLVER_APP_ROOTS[@]}"; do
        if [[ -n "$verify_match" && -L "$app_root" ]]; then return 0; fi
        if [[ ! -d "$app_root" ]]; then
            # Behind a folder this user cannot search, [[ -d ]] also reads
            # false, and the parent app may sit there: installed or unknown.
            _mole_bundle_app_root_proven_absent "$app_root" && continue
            return 0
        fi
        if [[ $SECONDS -ge $deadline_seconds ]]; then
            return 0
        fi
        local app_scan_file=""
        if ! app_scan_file=$(create_temp_file 2> /dev/null); then
            return 0
        fi
        local app_scan_timeout="$MOLE_TIMEOUT_MEDIUM_PROBE_SEC"
        local app_scan_rc=0
        local app_scan_depth=1
        case "$app_root" in
            */Caskroom | */Setapp/Applications)
                app_scan_depth=3
                ;;
        esac
        [[ -z "$verify_match" ]] || app_scan_depth=3
        app_scan_timeout=$(_mole_timeout_with_deadline "$app_scan_timeout" \
            "$deadline_seconds") || app_scan_rc=$?
        if [[ $app_scan_rc -eq 0 ]]; then
            run_with_timeout "$app_scan_timeout" /usr/bin/find "$app_root" \
                -maxdepth "$app_scan_depth" -iname "*.app" -print0 \
                < /dev/null > "$app_scan_file" 2> /dev/null || app_scan_rc=$?
        fi
        if [[ $app_scan_rc -ne 0 ]]; then
            rm -f -- "$app_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
            [[ $app_scan_rc -ge 128 ]] && return "$app_scan_rc"
            return 0
        fi
        local app_scan_found_or_unknown=false
        local -a app_infos=()
        while IFS= read -r -d '' app; do
            [[ $SECONDS -lt $deadline_seconds ]] || {
                app_scan_found_or_unknown=true
                break
            }
            if [[ -z "$verify_match" && -e "$app/Contents/Library/LaunchServices/$bundle_id" ]]; then
                app_scan_found_or_unknown=true
                break
            fi
            info="$app/Contents/Info.plist"
            if [[ ! -f "$info" ]]; then
                if [[ -n "$verify_match" ]]; then
                    [[ -d "$app" || -L "$app" ]] || continue
                    info="$app/Info.plist"
                    if [[ ! -r "$info" || ! -f "$info" ]]; then
                        app_scan_found_or_unknown=true
                        break
                    fi
                else
                    info=$(mole_flat_bundle_info_plist "$app") || continue
                fi
            fi
            app_infos+=("$info")
        done < "$app_scan_file"
        rm -f -- "$app_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        [[ "$app_scan_found_or_unknown" == "true" ]] && return 0
        [[ ${#app_infos[@]} -gt 0 ]] || continue

        # One plutil call reads every Info.plist of this root; a call per app
        # cost about 10ms, 1.6s per lookup with 150 apps installed. plutil
        # prints one line per identifier and exits 1 when any file is corrupt,
        # unreadable, or lacks CFBundleIdentifier. When every plist lints clean,
        # ID-less bundles simply have no identifier to match; any corrupt or
        # unreadable plist still stays unknown.
        local plist_timeout=""
        plist_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
            "$deadline_seconds") || return 0
        local plist_probe_rc=0 app_bundles=""
        app_bundles=$(run_with_timeout "$plist_timeout" plutil \
            -extract CFBundleIdentifier raw "${app_infos[@]}" 2> /dev/null) || plist_probe_rc=$?
        [[ $plist_probe_rc -ge 128 ]] && return "$plist_probe_rc"
        local -a app_bundle_list=()
        local expect_all_ids=true
        if [[ $plist_probe_rc -eq 0 ]]; then
            while IFS= read -r app_bundle; do
                app_bundle_list+=("$app_bundle")
            done <<< "$app_bundles"
        elif [[ -n "$verify_match" && $plist_probe_rc -eq 1 ]]; then
            for info in "${app_infos[@]}"; do
                plist_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$deadline_seconds") || return 0
                plist_probe_rc=0
                app_bundle=$(LC_ALL=C run_with_timeout "$plist_timeout" /usr/libexec/PlistBuddy \
                    -c 'Print :CFBundleIdentifier' "$info" 2>&1) || plist_probe_rc=$?
                [[ $plist_probe_rc -ge 128 ]] && return "$plist_probe_rc"
                if [[ $plist_probe_rc -eq 1 ]]; then
                    [[ "$app_bundle" == 'Print: Entry, ":CFBundleIdentifier", Does Not Exist' ]] || return 0
                    app_bundle=""
                    plist_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$deadline_seconds") || return 0
                    plist_probe_rc=0
                    run_with_timeout "$plist_timeout" /usr/bin/plutil -lint "$info" > /dev/null 2>&1 || plist_probe_rc=$?
                    [[ $plist_probe_rc -ge 128 ]] && return "$plist_probe_rc"
                fi
                [[ $plist_probe_rc -eq 0 ]] || return 0
                app_bundle_list+=("${app_bundle:-missing value}")
            done
        elif [[ $plist_probe_rc -eq 1 ]]; then
            plist_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
                "$deadline_seconds") || return 0
            local lint_rc=0
            run_with_timeout "$plist_timeout" /usr/bin/plutil \
                -lint "${app_infos[@]}" > /dev/null 2>&1 || lint_rc=$?
            [[ $lint_rc -ge 128 ]] && return "$lint_rc"
            [[ $lint_rc -eq 0 ]] || return 0
            expect_all_ids=false
            if [[ -n "$app_bundles" ]]; then
                while IFS= read -r app_bundle; do
                    app_bundle_list+=("$app_bundle")
                done <<< "$app_bundles"
            fi
        else
            return 0
        fi
        if [[ "$expect_all_ids" == "true" ]]; then
            [[ ${#app_bundle_list[@]} -eq ${#app_infos[@]} ]] || return 0
        else
            ((${#app_bundle_list[@]} <= ${#app_infos[@]})) || return 0
        fi
        ((${#app_bundle_list[@]} > 0)) || continue
        local index=-1
        for app_bundle in "${app_bundle_list[@]}"; do
            index=$((index + 1))
            if [[ -n "$verify_match" && "$app_bundle" == "missing value" ]]; then continue; fi
            [[ -n "$app_bundle" ]] || return 0
            local app_bundle_lower
            # Pure Bash: a tr pipeline per app cost about 2ms.
            mole_ascii_lowercase app_bundle_lower "$app_bundle"
            if [[ "$app_bundle_lower" == "$bundle_id_lower" ||
                -n "$parent_id_lower" && "$app_bundle_lower" == "$parent_id_lower" ]]; then
                [[ -n "$verify_match" ]] || return 0
                seen=true
                [[ "${app_infos[index]}" == */Contents/Info.plist ]] || continue
                match_rc=0
                "$verify_match" "${app_infos[index]%/Contents/Info.plist}" || match_rc=$?
                [[ $match_rc -ne 0 ]] || return 0
                [[ $match_rc -lt 128 ]] || return "$match_rc"
            fi
            if ((${#mapped_app_bundles[@]} > 0)); then
                local mapped_bundle
                for mapped_bundle in "${mapped_app_bundles[@]}"; do
                    [[ "$app_bundle" != "$mapped_bundle" ]] || return 0
                done
            fi
        done
    done

    if [[ -n "$verify_match" && ($spotlight_rc -ne 0 || "$seen" == true) ]]; then return 0; fi
    return 1
}

# Batch-extract CFBundleIdentifier from existing Info.plist files while handling
# mixed chunks that include broken plists or bundles lacking CFBundleIdentifier.
# Writes one line per input plist path in order to <out_file>; an empty line
# means that plist was not batch-resolved and callers should fall back per-file.
_mole_plutil_batch_extract_chunk() {
    local out_file="$1"
    local deadline_seconds="$2"
    shift 2
    local -a chunk=("$@")
    local count=${#chunk[@]}
    [[ $count -gt 0 ]] || return 0

    local raw="" rc=0 plist_timeout=""
    if [[ -n "$deadline_seconds" ]] && declare -f _mole_timeout_with_deadline > /dev/null 2>&1; then
        plist_timeout=$(_mole_timeout_with_deadline \
            "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$deadline_seconds") || rc=$?
        if [[ $rc -eq 0 ]]; then
            raw=$(run_with_timeout "$plist_timeout" plutil \
                -extract CFBundleIdentifier raw "${chunk[@]}" 2> /dev/null) || rc=$?
        fi
    else
        raw=$(plutil -extract CFBundleIdentifier raw "${chunk[@]}" 2> /dev/null) || rc=$?
    fi

    if declare -f mole_rc_signal > /dev/null 2>&1; then
        mole_rc_signal "$rc" && return "$rc"
    elif [[ $rc -ge 128 ]]; then
        return "$rc"
    fi

    # Chunk timeout: bisect when more than one plist remains so a shared
    # MOLE_TIMEOUT_QUICK_DETECT_SEC budget does not mark every sibling unknown.
    if declare -f mole_rc_timeout > /dev/null 2>&1 && mole_rc_timeout "$rc"; then
        if ((count > 1)); then
            local half=$((count / 2))
            _mole_plutil_batch_extract_chunk "$out_file" "$deadline_seconds" \
                "${chunk[@]:0:$half}" || return $?
            _mole_plutil_batch_extract_chunk "$out_file" "$deadline_seconds" \
                "${chunk[@]:$half}" || return $?
            return 0
        fi
        return "$rc"
    fi

    if [[ $rc -eq 0 ]]; then
        local -a values=()
        local val="" valid=true
        while IFS= read -r val || [[ -n "$val" ]]; do
            if [[ -z "$val" || "$val" == *": Could not extract value"* ]]; then
                valid=false
                break
            fi
            values+=("$val")
        done <<< "$raw"
        if [[ "$valid" == true && ${#values[@]} -eq $count ]]; then
            printf '%s\n' "${values[@]}" >> "$out_file" || return 1
            return 0
        fi
    fi

    if ((count >= 4)); then
        local half=$((count / 2))
        _mole_plutil_batch_extract_chunk "$out_file" "$deadline_seconds" \
            "${chunk[@]:0:$half}" || return $?
        _mole_plutil_batch_extract_chunk "$out_file" "$deadline_seconds" \
            "${chunk[@]:$half}" || return $?
        return 0
    fi

    local i=0
    while ((i < count)); do
        printf '\n' >> "$out_file" || return 1
        i=$((i + 1))
    done
    return 0
}

_mole_plutil_batch_extract_cfbundle_ids() {
    local out_file="$1"
    local deadline_seconds="$2"
    shift 2
    : > "$out_file" || return 1
    [[ $# -gt 0 ]] || return 0

    local -a all_plists=("$@")
    local total=${#all_plists[@]}
    local start=0 chunk_size=32
    while ((start < total)); do
        _mole_plutil_batch_extract_chunk "$out_file" "$deadline_seconds" \
            "${all_plists[@]:$start:$chunk_size}" || return $?
        start=$((start + chunk_size))
    done
    return 0
}
