#!/bin/bash
# Bundle drift audit.
#
# Enumerates bundle IDs of all apps in /System/Applications and /Applications
# on the current macOS host, then reports any that are NOT covered by
# SYSTEM_CRITICAL_BUNDLES / DATA_PROTECTED_BUNDLES.
#
# Intent: when a new macOS major release adds a system component (e.g. Apple
# Intelligence introduced new daemons), this script surfaces it so we can
# decide whether to add it to the protection list.
#
# This is a HINT, not an enforcement. New bundle IDs in /Applications may be
# legitimately user-installed (Slack, Discord, etc.) and should NOT be in the
# critical list. Review each match by hand.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT"

# shellcheck source=lib/core/common.sh
source "$PROJECT_ROOT/lib/core/common.sh"

list_bundle_ids() {
    local dir="$1"
    [[ -d "$dir" ]] || return 1
    # System apps can sit under several grouping folders. Stop at the
    # bundle itself so nested helpers do not become standalone inventory.
    local -a scope
    if [[ "$dir" == /System/Applications ]]; then
        scope=(-name '*.app' -prune)
    else
        scope=(-maxdepth 2 -name '*.app')
    fi
    find "$dir" "${scope[@]}" -print0 | (
        local app info bundle incomplete=0
        while IFS= read -r -d '' app; do
            info="$app/Contents/Info.plist"
            if [[ -f "$info" ]] && bundle=$(plutil -extract CFBundleIdentifier raw "$info" 2> /dev/null) && [[ -n "$bundle" ]]; then
                printf '%s\n' "$bundle"
            else
                incomplete=1
            fi
        done
        exit "$incomplete"
    )
}

is_covered() {
    local bundle="$1"
    local pattern
    for pattern in "${SYSTEM_CRITICAL_BUNDLES[@]}" "${DATA_PROTECTED_BUNDLES[@]}"; do
        if bundle_matches_pattern "$bundle" "$pattern"; then
            return 0
        fi
    done
    return 1
}

echo "Mole bundle drift audit"
echo "macOS: $(sw_vers -productVersion 2> /dev/null || echo unknown)"
echo

declare -a system_uncovered=()
declare -a apps_uncovered=()

# Process substitution hides producer failures. Keep the IDs that were read,
# but only claim coverage when both enumeration and extraction completed.
system_incomplete=0
system_ids=$(list_bundle_ids /System/Applications | sort -u) || system_incomplete=1
while IFS= read -r bundle; do
    [[ -n "$bundle" ]] || continue
    if ! is_covered "$bundle"; then
        system_uncovered+=("$bundle")
    fi
done <<< "$system_ids"

while IFS= read -r bundle; do
    [[ -n "$bundle" ]] || continue
    if ! is_covered "$bundle"; then
        apps_uncovered+=("$bundle")
    fi
done < <(list_bundle_ids /Applications | sort -u)

echo "=== /System/Applications NOT in protection lists ==="
if [[ ${#system_uncovered[@]} -gt 0 ]]; then
    printf '  %s\n' "${system_uncovered[@]}"
    echo
    echo "ACTION: Add legitimately-system bundle IDs above to SYSTEM_CRITICAL_BUNDLES"
    echo "        in lib/core/app_protection_data.sh after review."
elif [[ "$system_incomplete" -eq 0 ]]; then
    echo "  (none -- all system apps covered)"
fi
if [[ "$system_incomplete" -ne 0 ]]; then
    echo "System app inventory incomplete. Check directory access and bundle identifiers, then rerun the audit."
    exit 1
fi
echo

echo "=== /Applications NOT in protection lists (informational) ==="
if [[ ${#apps_uncovered[@]} -gt 0 ]]; then
    printf '  %s\n' "${apps_uncovered[@]}"
    echo
    echo "NOTE: These are user-installed apps. Most should NOT be protected."
    echo "      Only add if they hold sensitive data that must survive cleanup."
else
    echo "  (none)"
fi

if [[ ${#system_uncovered[@]} -gt 0 ]]; then
    exit 2
fi
