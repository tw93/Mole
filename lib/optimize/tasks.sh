#!/bin/bash
# Optimization Tasks

set -euo pipefail

if [[ -n "${MOLE_OPTIMIZE_TASKS_LOADED:-}" ]]; then
    return 0
fi
readonly MOLE_OPTIMIZE_TASKS_LOADED=1

_MOLE_OPTIMIZE_TASKS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly _MOLE_OPTIMIZE_TASKS_DIR
source "$_MOLE_OPTIMIZE_TASKS_DIR/catalog.sh"
source "$_MOLE_OPTIMIZE_TASKS_DIR/outcomes.sh"

# Config constants (override via env).
readonly MOLE_SQLITE_MAX_SIZE=104857600 # 100MB

# Dry-run aware output.
opt_msg() {
    local message="$1"
    if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
        echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} $message"
    else
        echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $message"
    fi
}

opt_numeric_kb() {
    local size_kb="${1:-0}"
    [[ "$size_kb" =~ ^[0-9]+$ ]] && echo "$size_kb" || echo "0"
}

# Whether the current optimize run can use sudo without re-prompting.
# Set by bin/optimize.sh after the upfront ensure_sudo_session call.
# Test-mode env vars hard-deny so ad-hoc task calls under MOLE_TEST_NO_AUTH=1
# (e.g. ./scripts/test.sh, manual repro) cannot reach a real sudo invocation
# even when this helper is invoked outside the optimize entrypoint.
optimize_sudo_available() {
    if [[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]]; then
        return 1
    fi
    [[ "${MOLE_OPTIMIZE_SUDO_AVAILABLE:-true}" == "true" ]]
}

opt_existing_path_size_kb() {
    local path="$1"
    [[ -e "$path" ]] || {
        echo "0"
        return 0
    }

    local size_kb=0
    local size_rc=0
    size_kb=$(get_path_size_kb "$path" 2> /dev/null) || size_rc=$?
    mole_rc_signal "$size_rc" && return "$size_rc"
    [[ $size_rc -eq 0 ]] || size_kb=0
    opt_numeric_kb "$size_kb"
}

opt_existing_file_size_kb_strict() {
    local path="$1"
    local bytes=""
    bytes=$($STAT_BSD -f%z "$path" 2> /dev/null) || return 1
    [[ "$bytes" =~ ^[0-9]+$ ]] || return 1
    echo "$(((bytes + 1023) / 1024))"
}

needs_permissions_repair() {
    local owner
    owner=$($STAT_BSD -f %Su "$HOME" 2> /dev/null || echo "")
    if [[ -n "$owner" && "$owner" != "$USER" ]]; then
        return 0
    fi

    local -a paths=(
        "$HOME"
        "$HOME/Library"
        "$HOME/Library/Preferences"
    )
    local path
    for path in "${paths[@]}"; do
        if [[ -e "$path" && ! -w "$path" ]]; then
            return 0
        fi
    done

    return 1
}

is_ac_power() {
    pmset -g batt 2> /dev/null | grep "AC Power" > /dev/null
}

# Return 0 when a VPN is active, 1 when probes completed without finding one,
# and 2 when the VPN state could not be determined safely.
has_active_vpn_interface() {
    case "${MOLE_ASSUME_VPN_ACTIVE:-}" in
        1 | true | TRUE | yes | YES)
            return 0
            ;;
        0 | false | FALSE | no | NO)
            return 1
            ;;
    esac

    # macOS creates utun* interfaces for many non-VPN features (iCloud
    # Private Relay, Continuity, Handoff, AirDrop, Apple Watch sync, Personal
    # Hotspot). Bare interface presence therefore over-reports active VPNs and
    # caused the Network Stack Refresh skip in #959. Use two narrower signals:
    #
    #   1. scutil --nc list flags Connected for system-managed VPN connections
    #      (L2TP, IPsec, IKEv2, Cisco IPSec).
    #   2. The default route's interface is utun* when a full-tunnel third-party
    #      VPN (WireGuard, OpenVPN, Tunnelblick, etc.) is routing all traffic.
    #
    # Split-tunnel third-party VPNs that do not own the default route will not
    # be detected; route flushing may briefly disrupt their explicit routes,
    # which the VPN client re-establishes on its next reconcile.
    if ! command -v scutil > /dev/null 2>&1; then
        return 2
    fi
    local scutil_output=""
    local scutil_status=0
    scutil_output=$(LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" scutil --nc list 2> /dev/null) || scutil_status=$?
    if [[ $scutil_status -ne 0 ]]; then
        return 2
    fi
    if grep -Eq '^\* \(Connected\)' <<< "$scutil_output"; then
        return 0
    fi

    if ! command -v route > /dev/null 2>&1; then
        return 2
    fi
    local route_output=""
    local route_status=0
    route_output=$(LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" route -n get default 2>&1) || route_status=$?
    if [[ $route_status -ne 0 ]]; then
        # No default route at all (offline): no full-tunnel VPN can be
        # routing traffic, so that is a known "none", not an unknown state.
        if [[ "$route_output" == *"not in table"* ]]; then
            return 1
        fi
        return 2
    fi
    local default_iface
    default_iface=$(printf '%s\n' "$route_output" |
        awk -F': ' '$1 ~ /^[[:space:]]*interface$/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
    if [[ "$default_iface" =~ ^utun[0-9]+$ ]]; then
        return 0
    fi

    return 1
}

# Return 0 when the DNS cache was flushed (or would be in dry-run), 1 when the
# flush failed or admin access is missing, 2 when an active VPN skipped it, 3
# when the VPN state is unknown, and 4 when the directory cache was flushed but
# macOS refused the mDNSResponder signal. SIGHUP makes mDNSResponder drop its cache,
# and VPN clients that watch DNS configuration (WireGuard and similar) treat
# that as a network change and reconnect. An unknown state also skips, like
# opt_network_stack_optimize, because the probe could not rule a VPN out.
flush_dns_cache() {
    local vpn_status=0
    has_active_vpn_interface || vpn_status=$?
    case "$vpn_status" in
        0) return 2 ;;
        1) ;;
        *) return 3 ;;
    esac

    if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
        return 0
    fi

    if ! optimize_sudo_available; then
        return 1
    fi

    # Newer macOS keeps the same system plist but names the service .reloaded.
    # Read only that SIP-protected plist; never discover a target by process name or PID.
    local service_label=""
    service_label=$(/usr/bin/plutil -extract Label raw -o - \
        /System/Library/LaunchDaemons/com.apple.mDNSResponder.plist 2> /dev/null) || return 1
    case "$service_label" in
        com.apple.mDNSResponder | com.apple.mDNSResponder.reloaded) ;;
        *) return 1 ;;
    esac

    sudo dscacheutil -flushcache 2> /dev/null || return 1
    local signal_error="" signal_status=0
    { signal_error=$(sudo /bin/launchctl kill SIGHUP "system/$service_label" 2>&1 >&3); } 3>&1 || signal_status=$?
    [[ $signal_status -eq 0 ]] && return 0
    # macOS 27 refuses this signal to every caller, root included (#1867).
    # Root-level killall stays off the table: it could signal any process that
    # shares the name. Run as the service account instead, where the kernel
    # only lets it signal processes that account owns, and -u narrows the match
    # to them too. If that is refused as well, the OS is withholding the action,
    # which is a skip, not a failed refresh.
    if [[ "$signal_error" == *"Not privileged to signal service"* ]]; then
        sudo -u _mdnsresponder /usr/bin/killall -u _mdnsresponder -HUP mDNSResponder > /dev/null 2>&1 && return 0
        return 4
    fi
    return 1
}

# Refresh Finder caches (QuickLook/icon services).
opt_cache_refresh() {
    local cleaned_cache_size=0
    local removed_count=0
    local remove_failed=0
    local refresh_failed=0
    local quicklook_refreshed=0
    local icons_refreshed=0

    local -a cache_targets=(
        "$HOME/Library/Caches/com.apple.QuickLook.thumbnailcache"
        "$HOME/Library/Caches/com.apple.iconservices.store"
        "$HOME/Library/Caches/com.apple.iconservices"
    )
    if [[ "${MO_DEBUG:-}" == "1" ]]; then
        debug_operation_start "Finder Cache Refresh" "Refresh QuickLook thumbnails and icon services"
        debug_operation_detail "Method" "Remove cache files and rebuild via qlmanage"
        debug_operation_detail "Expected outcome" "Faster Finder preview generation, fixed icon display issues"
        debug_risk_level "LOW" "Caches are automatically rebuilt"
    fi

    if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
        quicklook_refreshed=1
        icons_refreshed=1
    else
        if qlmanage -r cache > /dev/null 2>&1; then
            quicklook_refreshed=1
        else
            refresh_failed=$((refresh_failed + 1))
        fi
        if qlmanage -r > /dev/null 2>&1; then
            icons_refreshed=1
        else
            refresh_failed=$((refresh_failed + 1))
        fi
    fi

    local -a removable_targets=()
    local -a removable_sizes=()

    local target_path=""
    for target_path in "${cache_targets[@]}"; do
        [[ -e "$target_path" ]] || continue
        should_protect_path "$target_path" && continue

        local size_kb=0
        local size_rc=0
        size_kb=$(opt_existing_path_size_kb "$target_path") || size_rc=$?
        mole_rc_signal "$size_rc" && return "$size_rc"
        [[ $size_rc -eq 0 ]] || size_kb=0
        removable_targets+=("$target_path")
        removable_sizes+=("$size_kb")
    done

    if [[ "${MO_DEBUG:-}" == "1" ]]; then
        if [[ ${#removable_targets[@]} -eq 0 ]]; then
            debug_operation_detail "Files to be removed" "none"
        else
            debug_operation_detail "Files to be removed" ""
            local index
            for index in "${!removable_targets[@]}"; do
                local size_human="unknown"
                if [[ "${removable_sizes[$index]}" -gt 0 ]]; then
                    size_human=$(bytes_to_human "$((removable_sizes[index] * 1024))")
                fi
                debug_file_action "  Will remove" "${removable_targets[$index]}" "$size_human" ""
            done
        fi
    fi

    local index
    for index in "${!removable_targets[@]}"; do
        local remove_rc=0
        safe_remove "${removable_targets[$index]}" true \
            "${removable_sizes[$index]}" > /dev/null 2>&1 || remove_rc=$?
        if mole_rc_timeout_or_signal "$remove_rc"; then
            return "$remove_rc"
        elif [[ $remove_rc -eq 0 ]]; then
            removed_count=$((removed_count + 1))
            cleaned_cache_size=$((cleaned_cache_size + removable_sizes[index]))
        else
            remove_failed=$((remove_failed + 1))
        fi
    done

    export OPTIMIZE_CACHE_CLEANED_KB="${cleaned_cache_size}"
    if [[ $quicklook_refreshed -eq 1 ]]; then
        opt_msg "QuickLook thumbnails refreshed"
    fi
    if [[ $icons_refreshed -eq 1 ]]; then
        opt_msg "Icon services cache rebuilt"
    fi
    if [[ $remove_failed -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to remove $remove_failed Finder cache target(s)"
    fi
    if [[ $refresh_failed -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to rebuild $refresh_failed Finder cache service(s)"
    fi
    optimize_task_result_from_counts \
        "$((removed_count + quicklook_refreshed + icons_refreshed))" \
        "$((remove_failed + refresh_failed))"
}

# Removed: opt_maintenance_scripts - macOS handles log rotation automatically via launchd

# Removed: opt_radio_refresh - Interrupts active user connections (WiFi, Bluetooth), degrading UX

# Old saved states cleanup.
opt_saved_state_cleanup() {
    if [[ "${MO_DEBUG:-}" == "1" ]]; then
        debug_operation_start "App Saved State Cleanup" "Remove old application saved states"
        debug_operation_detail "Method" "Find and remove .savedState folders older than $MOLE_SAVED_STATE_AGE_DAYS days"
        debug_operation_detail "Location" "$HOME/Library/Saved Application State"
        debug_operation_detail "Expected outcome" "Reduced disk usage, apps start with clean state"
        debug_risk_level "LOW" "Old saved states, apps will create new ones"
    fi

    local state_dir="$HOME/Library/Saved Application State"
    local removed=0
    local scan_failed=0
    local remove_failed=0

    if [[ -d "$state_dir" ]]; then
        local scan_file=""
        if ! scan_file=$(mktemp_file "optimize-saved-states"); then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to prepare saved state scan"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
            return 0
        fi
        local scan_rc=0
        run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" find "$state_dir" \
            -type d -name "*.savedState" \
            -mtime "+$MOLE_SAVED_STATE_AGE_DAYS" -print0 \
            > "$scan_file" 2> /dev/null || scan_rc=$?
        if [[ $scan_rc -ne 0 ]]; then
            : > "$scan_file" || true
            # A scan timeout fails only this task; a signal still cancels.
            mole_rc_signal "$scan_rc" && return "$scan_rc"
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to scan old saved states"
            scan_failed=1
        fi
        while IFS= read -r -d '' state_path; do
            if should_protect_path "$state_path"; then
                continue
            fi
            local remove_rc=0
            safe_remove "$state_path" true > /dev/null 2>&1 || remove_rc=$?
            if mole_rc_timeout_or_signal "$remove_rc"; then
                return "$remove_rc"
            elif [[ $remove_rc -eq 0 ]]; then
                removed=$((removed + 1))
            else
                remove_failed=$((remove_failed + 1))
            fi
        done < "$scan_file"
    fi

    if [[ $scan_failed -eq 0 && $remove_failed -eq 0 ]]; then
        opt_msg "App saved states optimized"
    elif [[ $removed -gt 0 ]]; then
        opt_msg "Removed $removed old saved state(s)"
    fi
    if [[ $remove_failed -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to remove $remove_failed old saved state(s)"
    fi
    optimize_task_result_from_counts "$removed" "$((scan_failed + remove_failed))"
}

# Removed: opt_swap_cleanup - Direct virtual memory operations pose system crash risk

# Removed: opt_startup_cache - Modern macOS has no such mechanism

# Removed: opt_local_snapshots - Deletes user Time Machine recovery points, breaks backup continuity

opt_fix_broken_configs() {
    if [[ "${MO_DEBUG:-}" == "1" ]]; then
        debug_operation_start "Broken Config Repair" "Detect and reset corrupted preference files"
        debug_operation_detail "Method" "Lint third-party plists in ~/Library/Preferences via plutil and remove corrupted ones"
        debug_operation_detail "Expected outcome" "Apps reload with fresh preferences instead of failing on a corrupt plist"
        debug_risk_level "LOW" "Apps regenerate their preference files on next launch"
    fi

    local spinner_started="false"
    if [[ -t 1 ]]; then
        MOLE_SPINNER_PREFIX="  " start_inline_spinner "Checking preferences..."
        spinner_started="true"
    fi

    local broken_prefs=""
    local prefs_rc=0
    broken_prefs=$(fix_broken_preferences) || prefs_rc=$?
    broken_prefs=${broken_prefs:-0}

    if [[ "$spinner_started" == "true" ]]; then
        stop_inline_spinner
    fi

    if mole_rc_signal "$prefs_rc"; then
        return "$prefs_rc"
    fi

    if [[ "${MO_DEBUG:-}" == "1" ]]; then
        debug_operation_detail "Files repaired" "$broken_prefs"
    fi

    export OPTIMIZE_CONFIGS_REPAIRED="${broken_prefs}"
    if [[ $prefs_rc -eq 2 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to validate preference files"
        optimize_task_result_from_counts "$broken_prefs" 1
        return 0
    fi

    local prefs_partial=0
    [[ $prefs_rc -eq 0 ]] || prefs_partial=1
    if [[ $broken_prefs -gt 0 ]]; then
        if [[ $prefs_partial -ne 0 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Preference scan hit its time budget, repaired ${broken_prefs:-0} so far"
        else
            opt_msg "Repaired $broken_prefs corrupted preference files"
        fi
    elif [[ $prefs_partial -ne 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Preference scan hit its time budget, repaired ${broken_prefs:-0} so far"
    else
        opt_msg "All preference files valid"
    fi
    optimize_task_result_from_counts "$broken_prefs" "$prefs_partial"
}

# DNS cache refresh.
opt_network_optimization() {
    if [[ "${MO_DEBUG:-}" == "1" ]]; then
        debug_operation_start "Network Optimization" "Refresh DNS cache"
        debug_operation_detail "Method" "dscacheutil -flushcache, then SIGHUP to mDNSResponder (skipped under an active VPN)"
        debug_operation_detail "Expected outcome" "Faster DNS resolution, fixed network connectivity issues"
        debug_risk_level "LOW" "DNS cache is automatically rebuilt"
    fi

    if [[ "${MOLE_DRY_RUN:-0}" != "1" ]] && ! optimize_sudo_available; then
        opt_msg "Network cache refresh skipped (admin access required)"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
        return 0
    fi

    local dns_status=0
    flush_dns_cache || dns_status=$?
    case "$dns_status" in
        0)
            opt_msg "DNS cache refreshed"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
            ;;
        2)
            opt_msg "DNS cache refresh skipped, active VPN detected"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
            ;;
        3)
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect active VPN state"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
            ;;
        4)
            opt_msg "DNS cache refresh skipped, macOS does not allow signaling mDNSResponder"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
            ;;
        *)
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to refresh DNS cache"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
            ;;
    esac
}

# Quarantine database cleanup (Gatekeeper download history).
opt_quarantine_cleanup() {
    if [[ "${MO_DEBUG:-}" == "1" ]]; then
        debug_operation_start "Quarantine Database Cleanup" "Clear Gatekeeper download tracking history"
        debug_operation_detail "Method" "DELETE + VACUUM on QuarantineEventsV2 SQLite database"
        debug_operation_detail "Safety" "Only clears download tracking metadata, does not affect file quarantine flags"
        debug_operation_detail "Expected outcome" "Reduced database size, cleared download tracking history"
        debug_risk_level "LOW" "Database is automatically recreated by macOS"
    fi

    if ! command -v sqlite3 > /dev/null 2>&1; then
        echo -e "  ${GRAY}-${NC} Quarantine cleanup skipped, sqlite3 unavailable"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
        return 0
    fi

    local quarantine_db="$HOME/Library/Preferences/com.apple.LaunchServices.QuarantineEventsV2"

    if [[ ! -f "$quarantine_db" ]]; then
        opt_msg "Quarantine database already clean"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    if should_protect_path "$quarantine_db"; then
        opt_msg "Quarantine database already clean"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    # Check if database has any entries worth cleaning.
    local row_count=""
    local count_status=0
    row_count=$(run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" sqlite3 "$quarantine_db" "SELECT COUNT(*) FROM LSQuarantineEvent;" 2> /dev/null) || count_status=$?

    if [[ $count_status -ne 0 || ! "$row_count" =~ ^[0-9]+$ ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect quarantine database"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        return 0
    fi
    if [[ "$row_count" -eq 0 ]]; then
        opt_msg "Quarantine database already clean"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
        local exit_code=0
        run_with_timeout "$MOLE_TIMEOUT_PKG_LIST_SEC" sqlite3 "$quarantine_db" "DELETE FROM LSQuarantineEvent; VACUUM;" 2> /dev/null || exit_code=$?

        if [[ $exit_code -eq 0 ]]; then
            opt_msg "Quarantine history cleared ($row_count entries)"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
        else
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to clean quarantine database"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        fi
    else
        opt_msg "Quarantine history cleared ($row_count entries)"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
    fi
}

# SQLite vacuum for Mail/Messages/Safari (safety checks applied).
opt_sqlite_vacuum() {
    if [[ "${MO_DEBUG:-}" == "1" ]]; then
        debug_operation_start "Database Optimization" "Vacuum SQLite databases for Mail, Safari, and Messages"
        debug_operation_detail "Method" "Run VACUUM command on databases after integrity check"
        debug_operation_detail "Safety checks" "Skip if apps are running, verify integrity first, 20s timeout"
        debug_operation_detail "Expected outcome" "Reduced database size, faster app performance"
        debug_risk_level "LOW" "Only optimizes databases, does not delete data"
    fi

    if ! command -v pgrep > /dev/null 2>&1; then
        echo -e "  ${GRAY}-${NC} Database optimization unavailable, process probe unavailable"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
        return 0
    fi

    local -a busy_apps=()
    local -a check_apps=("Mail" "Safari" "Messages")
    local app probe_status
    for app in "${check_apps[@]}"; do
        if pgrep -x "$app" > /dev/null 2>&1; then
            busy_apps+=("$app")
        else
            probe_status=$?
            if [[ $probe_status -ne 1 ]]; then
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect active apps before database optimization"
                optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
                return 0
            fi
        fi
    done

    if [[ ${#busy_apps[@]} -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Close these apps before database optimization: ${busy_apps[*]}"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
        return 0
    fi

    if ! command -v sqlite3 > /dev/null 2>&1; then
        echo -e "  ${GRAY}-${NC} Database optimization already optimal, sqlite3 unavailable"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
        return 0
    fi

    local spinner_started="false"
    if [[ "${MOLE_DRY_RUN:-0}" != "1" && -t 1 ]]; then
        MOLE_SPINNER_PREFIX="  " start_inline_spinner "Optimizing databases..."
        spinner_started="true"
    fi

    local -a db_paths=(
        "$HOME/Library/Mail/V*/MailData/Envelope Index*"
        "$HOME/Library/Messages/chat.db"
        "$HOME/Library/Safari/History.db"
        "$HOME/Library/Safari/TopSites.db"
    )

    local vacuumed=0
    local timed_out=0
    local failed=0
    local policy_skipped=0
    local already_optimal=0
    # Paths held back only by the size ceiling (issue #1367): never claim
    # "all already optimized" when this list is non-empty.
    local -a policy_skipped_paths=()

    for pattern in "${db_paths[@]}"; do
        while IFS= read -r db_file; do
            [[ ! -f "$db_file" ]] && continue
            [[ "$db_file" == *"-wal" || "$db_file" == *"-shm" ]] && continue

            should_protect_path "$db_file" && continue

            case "$(file -b "$db_file" 2> /dev/null || true)" in
                *SQLite*) ;;
                *) continue ;;
            esac

            # Skip large DBs (>100MB).
            local file_size
            file_size=$(get_file_size "$db_file")
            if [[ "$file_size" -gt "$MOLE_SQLITE_MAX_SIZE" ]]; then
                policy_skipped=$((policy_skipped + 1))
                policy_skipped_paths+=("$db_file")
                continue
            fi

            # Skip if freelist is tiny (already compact).
            local page_info=""
            local page_status=0
            page_info=$(run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" sqlite3 "$db_file" "PRAGMA page_count; PRAGMA freelist_count;" 2> /dev/null) || page_status=$?
            if [[ $page_status -ne 0 ]]; then
                failed=$((failed + 1))
                continue
            fi
            local page_count=""
            local freelist_count=""
            page_count="${page_info%%$'\n'*}"
            if [[ "$page_info" == *$'\n'* ]]; then
                freelist_count="${page_info#*$'\n'}"
                freelist_count="${freelist_count%%$'\n'*}"
            fi
            if [[ "$page_count" =~ ^[0-9]+$ && "$freelist_count" =~ ^[0-9]+$ && "$page_count" -gt 0 ]]; then
                if ((freelist_count * 100 < page_count * 5)); then
                    already_optimal=$((already_optimal + 1))
                    continue
                fi
            fi

            # Verify integrity before VACUUM.
            if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
                local integrity_check=""
                local integrity_status=0
                integrity_check=$(run_with_timeout "$MOLE_TIMEOUT_PKG_LIST_SEC" sqlite3 "$db_file" "PRAGMA integrity_check;" 2> /dev/null) || integrity_status=$?

                if [[ $integrity_status -ne 0 || "$integrity_check" != "ok" ]]; then
                    failed=$((failed + 1))
                    continue
                fi
            fi

            local exit_code=0
            if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
                run_with_timeout "$MOLE_TIMEOUT_PKG_CLEANUP_SEC" sqlite3 "$db_file" "VACUUM;" 2> /dev/null || exit_code=$?

                if [[ $exit_code -eq 0 ]]; then
                    vacuumed=$((vacuumed + 1))
                elif mole_rc_timeout "$exit_code"; then
                    timed_out=$((timed_out + 1))
                else
                    failed=$((failed + 1))
                fi
            else
                vacuumed=$((vacuumed + 1))
            fi
        done < <(compgen -G "$pattern" || true)
    done

    if [[ "$spinner_started" == "true" ]]; then
        stop_inline_spinner
    fi

    export OPTIMIZE_DATABASES_COUNT="${vacuumed}"
    # Headline must not say "already optimized" when size policy skipped
    # anything, or when nothing was even compact enough to claim success
    # (issue #1367).
    if [[ $vacuumed -gt 0 ]]; then
        opt_msg "Optimized $vacuumed databases for Mail, Safari, Messages"
    elif [[ $timed_out -ne 0 || $failed -ne 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Database optimization incomplete"
    elif [[ $policy_skipped -gt 0 ]]; then
        opt_msg "No databases compacted"
    elif [[ $already_optimal -gt 0 ]]; then
        opt_msg "All databases already optimized"
    else
        opt_msg "No databases found to optimize"
    fi

    if [[ $already_optimal -gt 0 ]]; then
        opt_msg "Already optimal for $already_optimal databases"
    fi

    if [[ $policy_skipped -gt 0 ]]; then
        opt_msg "Skipped $policy_skipped databases over the 100 MB safety limit"
        local skipped_path skipped_size skipped_display
        for skipped_path in "${policy_skipped_paths[@]}"; do
            skipped_size=$(get_file_size "$skipped_path" 2> /dev/null || echo 0)
            if [[ "$skipped_size" =~ ^[0-9]+$ && "$skipped_size" -gt 0 ]]; then
                skipped_display=$(bytes_to_human "$skipped_size")
            else
                skipped_display="unknown size"
            fi
            echo -e "  ${GRAY}${ICON_SUBLIST}${NC} $(mole_tilde_path "$skipped_path") · ${skipped_display}"
        done
    fi

    if [[ $timed_out -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Timed out on $timed_out databases"
    fi

    if [[ $failed -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed on $failed databases"
    fi

    optimize_task_result_from_counts "$vacuumed" "$((timed_out + failed))" "$policy_skipped"
}

# Removed high-risk optimizations:
# - opt_startup_items_cleanup: Risk of deleting legitimate app helpers
# - opt_dyld_cache_update: Low benefit, time-consuming, auto-managed by macOS
# - opt_system_services_refresh: Risk of data loss when killing system services

# Network stack reset (route + ARP).
opt_network_stack_optimize() {
    local route_flushed="false"
    local arp_flushed="false"

    local vpn_status=0
    if has_active_vpn_interface; then
        vpn_status=0
    else
        vpn_status=$?
    fi
    case "$vpn_status" in
        0)
            opt_msg "Network stack refresh skipped, active VPN detected"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
            return 0
            ;;
        1) ;;
        *)
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect active VPN state"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
            return 0
            ;;
    esac

    local route_ok=true
    local dns_ok=true
    local route_status=0
    local dns_status=0

    if run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" route -n get default > /dev/null 2>&1; then
        route_status=0
    else
        route_status=$?
    fi
    if run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" dscacheutil -q host -a name "example.com" > /dev/null 2>&1; then
        dns_status=0
    else
        dns_status=$?
    fi

    if mole_rc_timeout "$route_status" || mole_rc_timeout "$dns_status"; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Network health check timed out"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        return 0
    fi
    if [[ $route_status -gt 1 || $dns_status -gt 1 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect network health"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        return 0
    fi

    if [[ $route_status -ne 0 ]]; then
        route_ok=false
    fi
    if [[ $dns_status -ne 0 ]]; then
        dns_ok=false
    fi

    if [[ "$route_ok" == "true" && "$dns_ok" == "true" ]]; then
        opt_msg "Network stack already optimal"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
        if ! optimize_sudo_available; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Network stack refresh · skipped (admin access required)"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
            return 0
        fi

        if sudo route -n flush > /dev/null 2>&1; then
            route_flushed="true"
        fi

        if sudo arp -a -d > /dev/null 2>&1; then
            arp_flushed="true"
        fi
    else
        route_flushed="true"
        arp_flushed="true"
    fi

    local applied=0
    local failed=0
    if [[ "$route_flushed" == "true" ]]; then
        opt_msg "Network routing table refreshed"
        applied=$((applied + 1))
    else
        failed=$((failed + 1))
    fi
    if [[ "$arp_flushed" == "true" ]]; then
        opt_msg "ARP cache cleared"
        applied=$((applied + 1))
    else
        failed=$((failed + 1))
    fi

    if [[ $failed -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Network stack refresh incomplete ($failed operation(s) failed)"
    fi
    optimize_task_result_from_counts "$applied" "$failed"
}

# User directory permissions repair.
opt_disk_permissions_repair() {
    if [[ "${MO_DEBUG:-}" == "1" ]]; then
        debug_operation_start "Disk Permissions Repair" "Reset user directory permissions"
        debug_operation_detail "Method" "Run diskutil resetUserPermissions on user home directory"
        debug_operation_detail "Condition" "Only runs if permissions issues are detected"
        debug_operation_detail "Expected outcome" "Fixed file access issues, correct ownership"
        debug_risk_level "MEDIUM" "Requires sudo, modifies permissions"
    fi

    local user_id
    user_id=$(id -u)

    if ! needs_permissions_repair; then
        opt_msg "User directory permissions already optimal"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
        if ! optimize_sudo_available; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Disk permissions repair · skipped (admin access required)"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
            return 0
        fi

        if [[ -t 1 ]]; then
            start_inline_spinner "Repairing disk permissions..."
        fi

        local success=false
        if sudo diskutil resetUserPermissions / "$user_id" > /dev/null 2>&1; then
            success=true
        fi

        if [[ -t 1 ]]; then
            stop_inline_spinner
        fi

        if [[ "$success" == "true" ]]; then
            opt_msg "User directory permissions repaired"
            opt_msg "File access issues resolved"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
        else
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to repair permissions, may not be needed"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        fi
    else
        opt_msg "User directory permissions repaired"
        opt_msg "File access issues resolved"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
    fi
}

# Spotlight index check/rebuild (only if slow).
opt_spotlight_index_optimize() {
    local spotlight_status=""
    local spotlight_status_code=0
    spotlight_status=$(run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" mdutil -s / 2> /dev/null) || spotlight_status_code=$?

    if [[ $spotlight_status_code -ne 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect Spotlight index (exit=$spotlight_status_code)"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        return 0
    fi

    if grep -qi "Indexing disabled" <<< "$spotlight_status"; then
        echo -e "  ${GRAY}${ICON_EMPTY}${NC} Spotlight indexing is disabled"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
        return 0
    fi

    if grep -qi "Indexing enabled" <<< "$spotlight_status" && ! grep -qi "Indexing and searching disabled" <<< "$spotlight_status"; then
        # A rebuild is only offered on AC power, so skip the speed probe on
        # battery instead of measuring a result that would be discarded.
        if ! is_ac_power; then
            opt_msg "Spotlight index already optimal"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
            return 0
        fi

        local slow_threshold="${MOLE_OPTIMIZE_SPOTLIGHT_SLOW_SEC:-3}"
        if [[ ! "$slow_threshold" =~ ^-?[0-9]+$ ]]; then
            slow_threshold=3
        fi

        local spinner_started="false"
        if [[ -t 1 ]]; then
            MOLE_SPINNER_PREFIX="  " start_inline_spinner "Checking Spotlight speed..."
            spinner_started="true"
        fi

        local slow_count=0
        local probe_failed=0
        local test_start test_end test_duration probe probe_status
        for probe in 1 2; do
            test_start=$(get_epoch_seconds)
            # A timeout counts as slow: an mdfind that cannot answer within
            # the probe ceiling is exactly the sluggishness being measured.
            probe_status=0
            run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" mdfind "kMDItemFSName == 'Applications'" > /dev/null 2>&1 || probe_status=$?
            test_end=$(get_epoch_seconds)
            test_duration=$((test_end - test_start))
            if mole_rc_timeout "$probe_status"; then
                slow_count=$((slow_count + 1))
            elif [[ $probe_status -ne 0 ]]; then
                probe_failed=$((probe_failed + 1))
            elif [[ $test_duration -gt $slow_threshold ]]; then
                slow_count=$((slow_count + 1))
            fi
            if [[ "$probe" == "1" ]]; then
                sleep 1
            fi
        done

        if [[ "$spinner_started" == "true" ]]; then
            stop_inline_spinner
        fi

        if [[ $probe_failed -gt 0 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Spotlight speed check failed ($probe_failed probe(s))"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
            return 0
        fi

        if [[ $slow_count -ge 2 ]]; then
            if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
                if ! optimize_sudo_available; then
                    echo -e "  ${YELLOW}${ICON_WARNING}${NC} Spotlight index rebuild · skipped (admin access required)"
                    optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
                    return 0
                fi
                echo -e "  ${BLUE}${ICON_ADMIN}${NC} Spotlight search is slow, rebuilding index, may take 1-2 hours"
                if sudo mdutil -E / > /dev/null 2>&1; then
                    opt_msg "Spotlight index rebuild started"
                    echo -e "  ${GRAY}Indexing will continue in background${NC}"
                    optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
                else
                    echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to rebuild Spotlight index"
                    optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
                fi
            else
                opt_msg "Spotlight index rebuild started"
                optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
            fi
        else
            opt_msg "Spotlight index already optimal"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        fi
    else
        opt_msg "Spotlight index verified"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
    fi
}

# Remove orphaned Spotlight search-rule entries.
# Uninstalling an app (especially Mac App Store apps that synced via iCloud)
# can leave its bundle id behind in com.apple.Spotlight EnabledPreferenceRules,
# showing up as a dead row in System Settings > Spotlight (#1000). macOS never
# prunes these, so we drop entries whose app is no longer installed.
# The domain is spelled in Spotlight's own case: cfprefsd keys domains by the
# exact string, so while Spotlight holds com.apple.Spotlight a lowercase read
# finds no rules and a lowercase write reaches the file but never Spotlight.
opt_prune_spotlight_orphan_rules() {
    local domain="com.apple.Spotlight"
    local plist="$HOME/Library/Preferences/${domain}.plist"

    if ! defaults read "$domain" EnabledPreferenceRules &> /dev/null; then
        opt_msg "Spotlight search rules already clean"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    # Parse one complete immutable snapshot before resolving any apps. An
    # indexed read failure against the live file is not an end-of-array marker.
    local snapshot="" array_xml="" count="" entry="" i=0
    local -a rules=() keep=() removed=()
    if ! snapshot=$(/usr/bin/plutil -convert xml1 -o - "$plist" 2> /dev/null) ||
        ! count=$(printf '%s' "$snapshot" | /usr/bin/plutil -extract EnabledPreferenceRules raw -expect array -o - - 2> /dev/null) ||
        [[ ! "$count" =~ ^[0-9]+$ ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect Spotlight search rules"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        return 0
    fi
    # Stream root EnabledPreferenceRules string items via NUL-delimited process
    # substitution ($(...) strips NUL bytes in Bash), falling back to indexed
    # plutil on extraction failure or non-string entries.
    if [[ $count -gt 0 ]] && [[ -x /usr/bin/perl ]] &&
        array_xml=$(printf '%s' "$snapshot" | /usr/bin/plutil -extract EnabledPreferenceRules xml1 -expect array -o - - 2> /dev/null); then
        while IFS= read -r -d '' entry; do
            rules+=("$entry")
        done < <(
            # shellcheck disable=SC2016 # Perl expands its own variables inside single quotes.
            printf '%s' "$array_xml" | /usr/bin/perl -0777 -ne '
                my $unescape = sub {
                    my ($s) = @_;
                    $s =~ s/&lt;/</g;
                    $s =~ s/&gt;/>/g;
                    $s =~ s/&quot;/"/g;
                    $s =~ s/&apos;/\x27/g;
                    $s =~ s/&#(\d+);/chr($1)/ge;
                    $s =~ s/&#x([0-9a-fA-F]+);/chr(hex($1))/ge;
                    $s =~ s/&amp;/&/g;
                    return $s;
                };
                if (m{<plist\b[^>]*>\s*<array>(.*)</array>\s*</plist>}s) {
                    my $body = $1;
                    my $rest = $body;
                    $rest =~ s{<string>(?:(?!</string>).)*</string>|<string\s*/>}{}gs;
                    if ($rest !~ /\S/) {
                        my @items;
                        while ($body =~ m{<string>((?:(?!</string>).)*)</string>|<string\s*/>}gs) {
                            push @items, defined $1 ? $unescape->($1) : "";
                        }
                        if (@items == '"$count"' && !grep { /\0|\n/ } @items) {
                            print join("\0", @items), "\0";
                        }
                    }
                }
            ' 2> /dev/null
        )
        if [[ ${#rules[@]} -ne $count ]]; then
            rules=()
        fi
    fi

    if [[ $count -gt 0 && ${#rules[@]} -ne $count ]]; then
        for ((i = 0; i < count; i++)); do
            # The sentinel preserves trailing newlines in a stored string.
            if ! entry=$(
                printf '%s' "$snapshot" | /usr/bin/plutil -extract "EnabledPreferenceRules.$i" raw -expect string -o - - 2> /dev/null || exit $?
                printf '\001'
            ); then
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect Spotlight search rules"
                optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
                return 0
            fi
            entry="${entry%$'\001'}"
            entry="${entry%$'\n'}" # plutil's terminating newline, not string content.
            rules+=("$entry")
        done
    fi
    for entry in "${rules[@]+"${rules[@]}"}"; do
        case "$entry" in
            # Never touch system or Apple rules (e.g. System.iphoneApps); these
            # pass the reverse-DNS shape check but are not removable app bundles.
            System.* | com.apple.*)
                keep+=("$entry")
                ;;
            *)
                # Only act on well-formed bundle ids; bundle_has_installed_app
                # double-checks with mdfind and a filesystem scan, so a return of
                # 1 means the app is genuinely gone. Anything else is kept.
                # Spotlight stores its own switches here too, such as
                # Custom.relatedContents (Show Related Content), which pass the
                # reverse-DNS shape but name no app; removing one flips the
                # switch back on (#1878). Only a lowercase first label, the
                # shape Mole Mac's spotlightRuleNamesAnApp accepts, can be an app.
                if ! mole_is_reverse_dns_bundle_id "$entry" ||
                    [[ ! "${entry%%.*}" =~ ^[a-z0-9]+$ ]]; then
                    keep+=("$entry")
                else
                    local resolver_rc=0
                    bundle_has_installed_app "$entry" \
                        "$((SECONDS + MOLE_TIMEOUT_MEDIUM_PROBE_SEC))" || resolver_rc=$?
                    if [[ $resolver_rc -eq 1 ]]; then
                        removed+=("$entry")
                    elif [[ $resolver_rc -ge 128 ]]; then
                        return "$resolver_rc"
                    else
                        keep+=("$entry")
                    fi
                fi
                ;;
        esac
    done

    if [[ ${#removed[@]} -eq 0 ]]; then
        opt_msg "Spotlight search rules already clean"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
        opt_msg "Would remove ${#removed[@]} orphan Spotlight rule(s)"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
        return 0
    fi

    # Rewrite the filtered array through cfprefsd (defaults), not by deleting
    # plist indices in place: this avoids the cfprefsd cache overwriting a direct
    # file edit, and ensures System Settings reflects the change and it persists.
    local current_snapshot=""
    if ! current_snapshot=$(/usr/bin/plutil -convert xml1 -o - "$plist" 2> /dev/null) ||
        [[ "$current_snapshot" != "$snapshot" ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Spotlight search rules changed or could not be read; kept"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        return 0
    fi
    local write_status=0
    if [[ ${#keep[@]} -gt 0 ]]; then
        defaults write "$domain" EnabledPreferenceRules -array "${keep[@]}" 2> /dev/null || write_status=$?
    else
        defaults delete "$domain" EnabledPreferenceRules 2> /dev/null || write_status=$?
    fi

    if [[ $write_status -eq 0 ]]; then
        opt_msg "Removed ${#removed[@]} orphan Spotlight rule(s)"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
    else
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to remove orphan Spotlight rules"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
    fi
}

# Prevent .DS_Store on network and USB volumes.
# Idempotent: writes two user defaults that stop Finder from creating
# .DS_Store files on SMB/AFP/NFS shares and removable USB volumes.
# Reversible with: defaults delete com.apple.desktopservices DSDontWrite{Network,USB}Stores
opt_prevent_network_dsstore() {
    local domain="com.apple.desktopservices"
    local -a keys=("DSDontWriteNetworkStores" "DSDontWriteUSBStores")
    local changed=0
    local already=0
    local failed=0

    for key in "${keys[@]}"; do
        local current
        current=$(defaults read "$domain" "$key" 2> /dev/null || echo "")
        if [[ "$current" == "1" ]]; then
            already=$((already + 1))
            continue
        fi

        if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
            changed=$((changed + 1))
            continue
        fi

        if defaults write "$domain" "$key" -bool true 2> /dev/null; then
            changed=$((changed + 1))
        else
            failed=$((failed + 1))
        fi
    done

    if [[ $changed -eq 0 && $already -gt 0 ]]; then
        opt_msg ".DS_Store prevention already enabled on network & USB volumes"
    fi

    if [[ $changed -gt 0 ]]; then
        opt_msg ".DS_Store prevention enabled on network & USB volumes"
    elif [[ $failed -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to enable .DS_Store prevention"
    fi
    if [[ $changed -gt 0 && $failed -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to enable .DS_Store prevention for $failed volume type(s)"
    fi
    optimize_task_result_from_counts "$changed" "$failed"
}

# Legacy override audit (#1242, #1243): old tweak utilities leave behind
# hidden preferences that silently change safe macOS defaults, and current
# System Settings never surfaces them. Covered overrides: the global App Nap
# kill switch (NSAppSleepDisabled) and the DiskImages skip-verify family.
# Silent when the OS defaults are in effect. Repair deletes only the explicit
# override key, restoring automatic macOS behavior; it never writes a
# replacement preference and never touches the plist file itself.
opt_legacy_overrides_audit() {
    if [[ "${MO_DEBUG:-}" == "1" ]]; then
        debug_operation_start "Legacy Overrides" "Detect App Nap and disk-image verification overrides"
        debug_operation_detail "Method" "defaults read -g NSAppSleepDisabled; defaults read com.apple.frameworks.diskimages skip-verify*"
        debug_operation_detail "Expected outcome" "Overrides removed so macOS defaults apply again"
        debug_risk_level "LOW" "Deletes explicit override keys only; macOS falls back to its default behavior"
    fi

    local -a found_labels=()
    local -a found_domains=()
    local -a found_keys=()
    local -a found_plists=()

    _opt_defaults_is_truthy() {
        [[ "$1" == "1" || "$1" =~ ^([Tt][Rr][Uu][Ee]|[Yy][Ee][Ss])$ ]]
    }

    local value
    value=$(defaults read -g NSAppSleepDisabled 2> /dev/null || echo "")
    if _opt_defaults_is_truthy "$value"; then
        found_labels+=("App Nap disabled globally (NSAppSleepDisabled)")
        found_domains+=("-g")
        found_keys+=("NSAppSleepDisabled")
        found_plists+=("$HOME/Library/Preferences/.GlobalPreferences.plist")
    fi

    local key
    for key in skip-verify skip-verify-locked skip-verify-remote; do
        value=$(defaults read com.apple.frameworks.diskimages "$key" 2> /dev/null || echo "")
        if _opt_defaults_is_truthy "$value"; then
            found_labels+=("Disk-image verification skipped (${key})")
            found_domains+=("com.apple.frameworks.diskimages")
            found_keys+=("$key")
            found_plists+=("$HOME/Library/Preferences/com.apple.frameworks.diskimages.plist")
        fi
    done

    if [[ ${#found_keys[@]} -eq 0 ]]; then
        opt_msg "No legacy App Nap or disk-image overrides found"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    local changed=0 skipped=0 failed=0 idx
    for idx in "${!found_keys[@]}"; do
        if command -v is_path_whitelisted > /dev/null 2>&1 && is_path_whitelisted "${found_plists[$idx]}"; then
            opt_msg "Skipped (whitelisted): ${found_labels[$idx]}"
            skipped=$((skipped + 1))
            continue
        fi
        if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Would remove override: ${found_labels[$idx]}"
            changed=$((changed + 1))
            continue
        fi
        if defaults delete "${found_domains[$idx]}" "${found_keys[$idx]}" 2> /dev/null; then
            opt_msg "Removed override: ${found_labels[$idx]}"
            changed=$((changed + 1))
        else
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Could not remove override: ${found_labels[$idx]}"
            failed=$((failed + 1))
        fi
    done

    optimize_task_result_from_counts "$changed" "$failed" "$skipped"
}

# True unless the path lives on an unmounted /Volumes/<disk>. A LaunchAgent
# program on an external or network volume is not broken while that volume is
# simply unplugged, so it must not be deleted.
launch_agent_volume_mounted() {
    local path="$1"
    case "$path" in
        /Volumes/*)
            local vol="${path#/Volumes/}"
            vol="${vol%%/*}"
            [[ -n "$vol" && -d "/Volumes/$vol" ]]
            ;;
        *) return 0 ;;
    esac
}

# Broken LaunchAgent audit (#1617). Reports each agent whose absolute program
# is missing and leaves it alone: a missing executable does not prove the
# service is unwanted, and the plist is the configuration the user would have
# to rebuild once the program is back. No launchctl unload either, since that
# acts on the label and can stop a live job loaded from another file.
opt_launch_agents_cleanup() {
    local agents_dir="$HOME/Library/LaunchAgents"

    if [[ ! -d "$agents_dir" ]]; then
        opt_msg "Launch Agents all healthy"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    local broken_count=0
    local timed_out_count=0

    for plist in "$agents_dir"/*.plist; do
        [[ -f "$plist" ]] || continue

        local binary=""
        local plist_rc=0
        binary=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
            /usr/libexec/PlistBuddy -c "Print :Program" \
            "$plist" 2> /dev/null) || plist_rc=$?
        mole_rc_signal "$plist_rc" && return "$plist_rc"
        if mole_rc_timeout "$plist_rc"; then
            timed_out_count=$((timed_out_count + 1))
            continue
        fi
        if [[ -z "$binary" ]]; then
            plist_rc=0
            binary=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
                /usr/libexec/PlistBuddy -c "Print :ProgramArguments:0" \
                "$plist" 2> /dev/null) || plist_rc=$?
            mole_rc_signal "$plist_rc" && return "$plist_rc"
            if mole_rc_timeout "$plist_rc"; then
                timed_out_count=$((timed_out_count + 1))
                continue
            fi
        fi

        # Only an absolute path that is genuinely missing counts as broken.
        # Bare names (node, python3) resolve via PATH at launch time, and a
        # path on an unmounted /Volumes/<disk> just means the drive is
        # unplugged -- neither is a broken agent.
        if [[ -n "$binary" && "$binary" == /* && ! -e "$binary" ]] &&
            launch_agent_volume_mounted "$binary"; then
            local label=""
            plist_rc=0
            label=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
                /usr/libexec/PlistBuddy -c "Print :Label" \
                "$plist" 2> /dev/null) || plist_rc=$?
            mole_rc_signal "$plist_rc" && return "$plist_rc"
            [[ -n "$label" ]] || label="$(basename "$plist" .plist)"
            # Label and Program come from a third-party plist, so escape
            # sequences in them must not reach the terminal.
            printf '  %b %s\n' "${YELLOW}${ICON_WARNING}${NC}" \
                "Launch Agent $(mole_terminal_safe_text "$label"): program missing at $(mole_terminal_safe_text "$(mole_tilde_path "$binary")")"
            broken_count=$((broken_count + 1))
        fi
    done

    # A plist that could not be read in time is unknown: it is never called
    # healthy, and the task counts as failed in the summary line.
    if [[ $broken_count -eq 0 && $timed_out_count -eq 0 ]]; then
        opt_msg "Launch Agents all healthy"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    if [[ $broken_count -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} $broken_count Launch Agent(s) point at a missing program · left in ~/Library/LaunchAgents"
    fi
    if [[ $timed_out_count -gt 0 ]]; then
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        return 0
    fi
    optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_ATTENTION"
}

# macOS periodic maintenance scripts (daily/weekly/monthly).
# Log path is configurable via MOLE_PERIODIC_LOG for testing; defaults to /var/log/daily.out.
# A missing log file is treated as stale and triggers maintenance.
opt_periodic_maintenance() {
    # Check if periodic command exists (removed in macOS 26+)
    if ! command -v periodic > /dev/null 2>&1; then
        opt_msg "Periodic maintenance skipped (not available on this macOS version)"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
        return 0
    fi

    local daily_log="${MOLE_PERIODIC_LOG:-/var/log/daily.out}"
    local stale_days=7

    if [[ -f "$daily_log" ]]; then
        local last_mod now age_days
        last_mod=$(get_file_mtime "$daily_log")
        now=$(get_epoch_seconds)
        age_days=$(((now - last_mod) / 86400))

        if [[ $age_days -lt $stale_days ]]; then
            opt_msg "Periodic maintenance already current (${age_days}d ago)"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
            return 0
        fi
    fi

    if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
        if [[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]] || ! optimize_sudo_available; then
            opt_msg "Periodic maintenance skipped (requires sudo)"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
            return 0
        fi
        # Capture stderr so --debug can surface the real failure reason
        # (missing /etc/periodic scripts, SIP, broken launchd, etc.).
        local periodic_output rc
        if periodic_output=$(sudo periodic daily weekly monthly 2>&1); then
            opt_msg "Periodic maintenance triggered"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
        else
            rc=$?
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to run periodic maintenance (exit=$rc)"
            if [[ -n "$periodic_output" ]]; then
                debug_log "periodic stderr: $periodic_output"
            fi
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        fi
    else
        opt_msg "Periodic maintenance triggered"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
    fi
}

# Repair corrupted shared file list databases (Finder favorites, recent docs).
opt_shared_file_list_repair() {
    local sfl_dir="$HOME/Library/Application Support/com.apple.sharedfilelist"
    if [[ ! -d "$sfl_dir" ]]; then
        opt_msg "Shared file lists directory not found"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    local repaired=0
    local scan_failed=0
    local lint_failed=0
    local remove_failed=0
    local scan_file=""
    if ! scan_file=$(mktemp_file "optimize-shared-file-lists"); then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to prepare shared file list scan"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        return 0
    fi
    local scan_rc=0
    local scan_err_file=""
    scan_err_file=$(mktemp_file "optimize-shared-file-lists-errors" 2> /dev/null) || scan_err_file=""
    run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" find "$sfl_dir" \
        \( -name "*.sfl2" -o -name "*.sfl3" -o -name "*.sfl4" \) -type f \
        ! -path "*ApplicationRecentDocuments*" -print0 \
        > "$scan_file" 2> "${scan_err_file:-/dev/null}" || scan_rc=$?
    if [[ $scan_rc -ne 0 ]]; then
        : > "$scan_file" || true
        # A scan timeout fails only this task; a signal still cancels.
        mole_rc_signal "$scan_rc" && return "$scan_rc"
        if mole_rc_timeout "$scan_rc"; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to scan shared file lists"
            scan_failed=1
        else
            # Permission-only errors make the scan unavailable. Mixed errors or
            # an unreadable diagnostic keep the ordinary failed outcome.
            local permission_only=false
            if [[ -n "$scan_err_file" && -s "$scan_err_file" ]]; then
                local permission_pattern='(Permission denied|Operation not permitted)( \(os error [0-9]+\))?\.?$'
                local permission_scan_rc=0
                grep -Ev -e "$permission_pattern" -e '^$' "$scan_err_file" \
                    > /dev/null || permission_scan_rc=$?
                if [[ $permission_scan_rc -eq 1 ]] &&
                    grep -Eq "$permission_pattern" "$scan_err_file"; then
                    permission_only=true
                fi
            fi
            if [[ "$permission_only" == "true" ]]; then
                echo -e "  ${GRAY}-${NC} Shared file lists not readable (check directory permissions and Full Disk Access)"
                optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
                return 0
            fi
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to scan shared file lists"
            scan_failed=1
        fi
    fi
    while IFS= read -r -d '' sfl_file; do
        [[ -f "$sfl_file" ]] || continue
        # Skip recent-documents list (user data, not a cache)
        [[ "$sfl_file" == *"ApplicationRecentDocuments"* ]] && continue
        # An unreadable shared file list is unknown, never corrupt.
        if [[ ! -r "$sfl_file" ]]; then
            debug_log "Kept unreadable shared file list: $sfl_file"
            if declare -f log_operation > /dev/null 2>&1; then
                log_operation "optimize" "SKIPPED" "$sfl_file" "unreadable shared file list"
            fi
            continue
        fi
        if declare -f is_path_whitelisted > /dev/null 2>&1 && is_path_whitelisted "$sfl_file"; then
            continue
        fi
        local lint_rc=0
        if declare -f _mole_plutil_lint > /dev/null 2>&1; then
            _mole_plutil_lint "$sfl_file" > /dev/null 2>&1 || lint_rc=$?
        else
            /usr/bin/plutil -lint "$sfl_file" > /dev/null 2>&1 || lint_rc=$?
        fi
        if mole_rc_signal "$lint_rc"; then
            return "$lint_rc"
        fi
        # plutil -lint exits 1 for an invalid plist; any other nonzero status
        # leaves the file unknown rather than corrupt (#2585).
        if [[ $lint_rc -eq 1 ]]; then
            # A corrupt protected list stays, and is never counted as healthy.
            if declare -f should_protect_path > /dev/null 2>&1 && should_protect_path "$sfl_file"; then
                if declare -f log_operation > /dev/null 2>&1; then
                    log_operation "optimize" "SKIPPED" "$sfl_file" "protected shared file list"
                fi
                remove_failed=$((remove_failed + 1))
                continue
            fi
            local remove_rc=0
            if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
                safe_remove "$sfl_file" true > /dev/null 2>&1 || remove_rc=$?
            fi
            if mole_rc_timeout_or_signal "$remove_rc"; then
                return "$remove_rc"
            elif [[ $remove_rc -eq 0 ]]; then
                repaired=$((repaired + 1))
            else
                remove_failed=$((remove_failed + 1))
            fi
        elif [[ $lint_rc -ne 0 ]]; then
            debug_log "Kept shared file list after plutil lint failure (exit $lint_rc): $sfl_file"
            if declare -f log_operation > /dev/null 2>&1; then
                log_operation "optimize" "SKIPPED" "$sfl_file" "plutil lint failed"
            fi
            lint_failed=$((lint_failed + 1))
        fi
    done < "$scan_file"

    if [[ $repaired -gt 0 ]]; then
        opt_msg "Repaired $repaired corrupted shared file list(s)"
    elif [[ $scan_failed -eq 0 && $lint_failed -eq 0 && $remove_failed -eq 0 ]]; then
        opt_msg "Shared file lists all healthy"
    fi
    if [[ $lint_failed -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to validate $lint_failed shared file list(s)"
    fi
    if [[ $remove_failed -gt 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to repair $remove_failed corrupted shared file list(s)"
    fi
    optimize_task_result_from_counts "$repaired" "$((scan_failed + lint_failed + remove_failed))"
}

# Resolve the live Notification Center SQLite database.
# macOS 15+ (Sequoia and later) stores it under the usernoted group container;
# older systems keep it under DARWIN_USER_DIR. Prefer the path that actually
# exists so we never report "not found" while usernoted holds the real db open
# (issue #1368).
# shellcheck disable=SC2329
resolve_notification_center_db() {
    local group_db="$HOME/Library/Group Containers/group.com.apple.usernoted/db2/db"
    if [[ -f "$group_db" ]]; then
        printf '%s\n' "$group_db"
        return 0
    fi

    local darwin_dir=""
    darwin_dir="$(getconf DARWIN_USER_DIR 2> /dev/null || true)"
    darwin_dir="${darwin_dir%/}"
    if [[ -n "$darwin_dir" && -f "$darwin_dir/com.apple.notificationcenter/db2/db" ]]; then
        printf '%s\n' "$darwin_dir/com.apple.notificationcenter/db2/db"
        return 0
    fi
    return 1
}

# Clean old delivered notifications from NotificationCenter database.
opt_notification_cleanup() {
    local nc_db=""
    if ! nc_db=$(resolve_notification_center_db); then
        # Unavailable, not a healthy empty state: the success "not found" line
        # made a missed Sequoia path look like a no-op (issue #1368).
        echo -e "  ${GRAY}-${NC} Notification Center database unavailable (no supported path)"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
        return 0
    fi
    debug_log "Notification Center database: $nc_db"

    local db_size=""
    if ! db_size=$(opt_existing_file_size_kb_strict "$nc_db"); then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect Notification Center database size"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        return 0
    fi

    # Only clean if database exceeds 50MB (51200 KB)
    if [[ $db_size -lt 51200 ]]; then
        opt_msg "Notification Center database is healthy ($(bytes_to_human $((db_size * 1024))))"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
        if command -v sqlite3 > /dev/null 2>&1; then
            local sql_ok=0
            # delivered_date is a Cocoa timestamp (seconds since 2001-01-01),
            # so a Unix cutoff is about 31 years too late and matches every row.
            sqlite3 "$nc_db" \
                "DELETE FROM record WHERE delivered_date < strftime('%s','now','-30 days') - strftime('%s','2001-01-01'); VACUUM;" \
                2> /dev/null || sql_ok=$?
            if [[ $sql_ok -eq 0 ]]; then
                # Let launchd signal its own service instance, never every process with this name.
                run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" /bin/launchctl kill SIGTERM \
                    "gui/$UID/com.apple.notificationcenterui.agent" > /dev/null 2>&1 || true
                opt_msg "Notification Center database cleaned (was $(bytes_to_human $((db_size * 1024))))"
                optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
            else
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Notification Center cleanup skipped (database busy or locked)"
                optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
            fi
        else
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} sqlite3 not available"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
        fi
    else
        opt_msg "Notification Center database cleaned (was $(bytes_to_human $((db_size * 1024))))"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
    fi
}

# Verify filesystem integrity via diskutil.
# Disabled by default: diskutil verifyVolume triggers kernel-level I/O that
# cannot be interrupted by SIGKILL when the volume has APFS inconsistencies,
# causing the system to freeze. Set MOLE_ENABLE_DISK_VERIFY=1 to opt in.
opt_disk_verify() {
    if [[ "${MOLE_ENABLE_DISK_VERIFY:-0}" != "1" ]]; then
        opt_msg "Disk verify skipped"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
        return 0
    fi

    if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
        opt_msg "Disk verify · skipped in dry-run"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
        return 0
    fi

    if [[ -t 1 ]]; then
        MOLE_SPINNER_PREFIX="  " start_inline_spinner "Verifying disk filesystem..."
    fi
    local output=""
    local verify_status=0
    output=$(run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" diskutil verifyVolume / 2>&1) || verify_status=$?
    if [[ -t 1 ]]; then
        stop_inline_spinner
    fi

    if mole_rc_timeout "$verify_status"; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Disk verification timed out"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
    elif [[ $verify_status -ne 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Disk verification failed (exit=$verify_status)"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
    elif grep -qi "appears to be OK\|volume appears to be ok" <<< "$output"; then
        opt_msg "Disk filesystem verified OK"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
    elif grep -qi "error\|corrupt\|invalid" <<< "$output"; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Disk issues detected · run: sudo diskutil repairVolume /"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_ATTENTION"
    else
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Disk verification result was not recognized"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
    fi
}

# Clean Knowledge/CoreDuet usage tracking databases.
opt_coreduet_cleanup() {
    local knowledge_dir="$HOME/Library/Application Support/Knowledge"
    local knowledge_db="$knowledge_dir/knowledgeC.db"

    if [[ ! -f "$knowledge_db" ]]; then
        opt_msg "Knowledge database not found"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    # Check combined size of WAL/SHM files + database
    local wal_file="$knowledge_db-wal"
    local shm_file="$knowledge_db-shm"
    local total_size=0
    local -a knowledge_files=()

    for f in "$knowledge_db" "$wal_file" "$shm_file"; do
        [[ -f "$f" ]] && knowledge_files+=("$f")
    done

    if [[ ${#knowledge_files[@]} -gt 0 ]]; then
        local size_status=0
        total_size=$(run_with_timeout "$MOLE_TIMEOUT_DISK_VERIFY_SEC" du -skcP "${knowledge_files[@]}" 2> /dev/null | awk 'END {print $1 + 0}') || size_status=$?
        if [[ $size_status -ne 0 || ! "$total_size" =~ ^[0-9]+$ ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect Knowledge database size"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
            return 0
        fi
    fi

    # Skip if combined size < 100MB (102400 KB)
    if [[ $total_size -lt 102400 ]]; then
        opt_msg "Knowledge database is healthy ($(bytes_to_human $((total_size * 1024))))"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    if [[ "${MOLE_DRY_RUN:-0}" != "1" ]]; then
        if ! command -v sqlite3 > /dev/null 2>&1; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} sqlite3 not available"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
            return 0
        fi

        # A stopped owner can leave committed transactions only in its WAL.
        # SQLite must recover/checkpoint its own sidecars; unlinking them first
        # loses recent records even when the open-handle probe says idle.
        # Remove ZOBJECT entries older than 90 days (CoreTime is Mac epoch: seconds since 2001-01-01)
        local sql_applied=0
        local sql_failed=0
        if sqlite3 "$knowledge_db" \
            "DELETE FROM ZOBJECT WHERE ZCREATIONDATE < (strftime('%s','now','-90 days') - strftime('%s','2001-01-01')); VACUUM;" \
            2> /dev/null; then
            sql_applied=1
        else
            sql_failed=1
        fi

        if [[ $sql_failed -gt 0 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Knowledge database cleanup skipped (database busy or locked)"
        else
            opt_msg "Knowledge database cleaned (was $(bytes_to_human $((total_size * 1024))))"
        fi
        optimize_task_result_from_counts "$sql_applied" "$sql_failed"
    else
        opt_msg "Knowledge database cleaned (was $(bytes_to_human $((total_size * 1024))))"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_APPLIED"
    fi
}

# Audit login items for broken entries referencing missing apps.
# Return a tab-separated snapshot: login item display name, then best-effort
# POSIX path. Display names can differ from the on-disk bundle name, so the
# audit needs both pieces before deciding an item is broken.
_login_items_snapshot() {
    local timeout_seconds="${1:-$MOLE_TIMEOUT_MEDIUM_PROBE_SEC}"
    run_with_timeout "$timeout_seconds" osascript << 'APPLESCRIPT'
set oldDelimiters to AppleScript's text item delimiters
set tabChar to ASCII character 9
set linefeedChar to ASCII character 10
set outputLines to {}

tell application "System Events"
    repeat with loginItem in login items
        set itemName to ""
        set itemPath to ""

        try
            set itemName to name of loginItem as text
        end try

        try
            set itemPath to POSIX path of (path of loginItem as alias)
        on error
            try
                set itemPath to path of loginItem as text
            end try
        end try

        set end of outputLines to itemName & tabChar & itemPath
    end repeat
end tell

set AppleScript's text item delimiters to linefeedChar
set outputText to outputLines as text
set AppleScript's text item delimiters to oldDelimiters
return outputText
APPLESCRIPT
}

_login_item_debug() {
    if [[ "${MO_DEBUG:-}" == "1" ]] && declare -f debug_log > /dev/null 2>&1; then
        debug_log "Login item audit: $*"
    fi
}

_login_item_name_matches() {
    local actual="$1"
    local expected="$2"
    local expected_nospace="$3"
    local expected_stripped="$4"

    [[ -z "$actual" ]] && return 1

    local actual_nospace="${actual// /}"
    local nocasematch_state
    nocasematch_state=$(shopt -p nocasematch || true)
    shopt -s nocasematch
    local matched=false
    if [[ "$actual" == "$expected" || "$actual_nospace" == "$expected_nospace" ||
        (-n "$expected_stripped" && "$actual_nospace" == "$expected_stripped") ]]; then
        matched=true
    fi
    eval "$nocasematch_state"
    [[ "$matched" == "true" ]]
}

_login_item_build_metadata_inventory() {
    local app_scan_file="$1"
    local metadata_file="$2"
    local deadline_seconds="$3"
    local probe_timeout=""
    probe_timeout=$(_mole_timeout_with_deadline \
        "$MOLE_TIMEOUT_HINT_SCAN_SEC" "$deadline_seconds") || return $?

    : > "$metadata_file" || return 2
    local metadata_rc=0
    # One bounded worker owns all per-plist subprocesses. Wrapping hundreds of
    # individual plutil calls makes the Perl timeout fallback itself dominate
    # the audit; the outer process-group timeout still kills a stalled child and
    # the caller discards the entire partial record stream on any failure.
    # shellcheck disable=SC2016 # The child expands its own positional data.
    run_with_timeout "$probe_timeout" /bin/bash --noprofile --norc -c '
        _set_extracted() {
            case "$1" in
                _disp) _disp[$2]="$3" ;;
                _bname) _bname[$2]="$3" ;;
                _exec) _exec[$2]="$3" ;;
            esac
        }

        _batch_extract_key() {
            local key="$1" dest_var="$2" start=$3 count=$4
            ((count > 0)) || return 0
            local -a slice=()
            local i
            for ((i = start; i < start + count; i++)); do
                slice+=("${_ready_infos[$i]}")
            done
            local raw="" rc=0
            raw=$(/usr/bin/plutil -extract "$key" raw "${slice[@]}" 2> /dev/null) || rc=$?
            if [[ $rc -eq 0 ]]; then
                local -a vals=()
                local v valid=true
                while IFS= read -r v || [[ -n "$v" ]]; do
                    [[ -n "$v" ]] || { valid=false; break; }
                    vals+=("$v")
                done <<< "$raw"
                if [[ "$valid" == true && ${#vals[@]} -eq $count ]]; then
                    for ((i = 0; i < count; i++)); do
                        _set_extracted "$dest_var" "$((start + i))" "${vals[$i]}"
                    done
                    return 0
                fi
            fi
            # DisplayName is usually absent; one failed batch is enough to
            # justify per-file extraction instead of bisecting to leaves.
            if [[ "$key" != "CFBundleDisplayName" ]] && ((count >= 4)); then
                local half=$((count / 2))
                _batch_extract_key "$key" "$dest_var" "$start" "$half"
                _batch_extract_key "$key" "$dest_var" "$((start + half))" "$((count - half))"
                return 0
            fi
            for ((i = start; i < start + count; i++)); do
                local single=""
                single=$(/usr/bin/plutil -extract "$key" raw "${_ready_infos[$i]}" 2> /dev/null || true)
                _set_extracted "$dest_var" "$i" "$single"
            done
        }

        _apps=() _states=() _lint_infos=() _lint_indices=()
        while IFS= read -r -d "" app_path; do
            idx=${#_apps[@]}
            _apps+=("$app_path")
            info="$app_path/Contents/Info.plist"
            if [[ ! -f "$info" ]]; then
                _states+=("missing")
            elif [[ ! -r "$info" ]]; then
                _states+=("unreadable")
            else
                _states+=("pending")
                _lint_infos+=("$info")
                _lint_indices+=("$idx")
            fi
        done

        _mark_range_mapped() {
            local s=$1 c=$2
            local -a sub=()
            local k
            for ((k = s; k < s + c; k++)); do sub+=("${_lint_infos[$k]}"); done
            if /usr/bin/plutil -lint "${sub[@]}" > /dev/null 2>&1; then
                for ((k = s; k < s + c; k++)); do _states[${_lint_indices[$k]}]=ready; done
                return 0
            fi
            if ((c > 1)); then
                local h=$((c / 2))
                _mark_range_mapped "$s" "$h"
                _mark_range_mapped "$((s + h))" "$((c - h))"
                return 0
            fi
            _states[${_lint_indices[$s]}]=invalid
        }

        total_lint=${#_lint_infos[@]}
        for ((pos = 0; pos < total_lint; pos += 32)); do
            chunk=$((total_lint - pos))
            ((chunk <= 32)) || chunk=32
            # Map dense lint slice results back onto original app indices.
            _mark_range_mapped "$pos" "$chunk"
        done

        _ready_infos=() _ready_slots=()
        for ((idx = 0; idx < ${#_apps[@]}; idx++)); do
            if [[ "${_states[$idx]}" == "ready" ]]; then
                _ready_infos+=("${_apps[$idx]}/Contents/Info.plist")
                _ready_slots+=("$idx")
            fi
        done

        _disp=() _bname=() _exec=()
        nready=${#_ready_infos[@]}
        for ((idx = 0; idx < nready; idx++)); do
            _disp+=("")
            _bname+=("")
            _exec+=("")
        done
        for ((pos = 0; pos < nready; pos += 32)); do
            chunk=$((nready - pos))
            ((chunk <= 32)) || chunk=32
            _batch_extract_key CFBundleDisplayName _disp "$pos" "$chunk"
            _batch_extract_key CFBundleName _bname "$pos" "$chunk"
            _batch_extract_key CFBundleExecutable _exec "$pos" "$chunk"
        done

        _ready_rev=()
        for ((r = 0; r < nready; r++)); do
            _ready_rev[${_ready_slots[$r]}]=$r
        done
        for ((idx = 0; idx < ${#_apps[@]}; idx++)); do
            st="${_states[$idx]}"
            dn="" bn="" ex=""
            if [[ "$st" == "ready" ]]; then
                ri="${_ready_rev[$idx]}"
                dn="${_disp[$ri]}"
                bn="${_bname[$ri]}"
                ex="${_exec[$ri]}"
            fi
            printf "%s\0%s\0%s\0%s\0%s\0" "${_apps[$idx]}" "$st" "$dn" "$bn" "$ex"
        done
    ' < "$app_scan_file" > "$metadata_file" 2> /dev/null || metadata_rc=$?
    if [[ $metadata_rc -ne 0 ]]; then
        : > "$metadata_file" || true
        return "$metadata_rc"
    fi
    return 0
}

_login_item_build_app_inventory() {
    local inventory_file="$1"
    local deadline_seconds="$2"
    local app_scan_file=""
    local root_metadata_file=""
    if ! app_scan_file=$(mktemp_file "optimize-login-item-paths") ||
        ! root_metadata_file=$(mktemp_file "optimize-login-item-root-metadata"); then
        return 2
    fi

    : > "$inventory_file" || return 2
    local -a inventory_roots=("$HOME/Applications" "/Applications")
    if declare -p _MOLE_BUNDLE_RESOLVER_APP_ROOTS > /dev/null 2>&1; then
        local configured_root already_listed
        for configured_root in "${_MOLE_BUNDLE_RESOLVER_APP_ROOTS[@]}"; do
            already_listed=false
            local listed_root
            for listed_root in "${inventory_roots[@]}"; do
                if [[ "$configured_root" == "$listed_root" ]]; then
                    already_listed=true
                    break
                fi
            done
            if [[ "$already_listed" != "true" ]]; then
                inventory_roots+=("$configured_root")
            fi
        done
    fi

    local -a scanned_roots=()
    local roots probe_timeout probe_rc metadata_rc
    # User-installed apps are usually the smaller tree and must not sit behind
    # a large /Applications traversal that can consume the whole shared budget.
    for roots in "${inventory_roots[@]}"; do
        [[ -d "$roots" ]] || continue
        local covered_by_parent=false
        local scanned_root
        if [[ ${#scanned_roots[@]} -gt 0 ]]; then
            for scanned_root in "${scanned_roots[@]}"; do
                if [[ "$roots" == "$scanned_root"/* ]]; then
                    covered_by_parent=true
                    break
                fi
            done
        fi
        [[ "$covered_by_parent" == "true" ]] && continue
        scanned_roots+=("$roots")
        : > "$app_scan_file" || return 2
        probe_timeout=$(_mole_timeout_with_deadline \
            "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" "$deadline_seconds") || return $?
        probe_rc=0
        run_with_timeout "$probe_timeout" find "$roots" -maxdepth 6 \
            -type d -iname "*.app" -print0 > "$app_scan_file" 2> /dev/null || probe_rc=$?
        if [[ $probe_rc -ne 0 ]]; then
            : > "$inventory_file" || true
            if mole_rc_timeout_or_signal "$probe_rc"; then
                return "$probe_rc"
            fi
            return 2
        fi

        metadata_rc=0
        _login_item_build_metadata_inventory \
            "$app_scan_file" "$root_metadata_file" \
            "$deadline_seconds" || metadata_rc=$?
        if [[ $metadata_rc -ne 0 ]]; then
            : > "$inventory_file" || true
            if mole_rc_timeout_or_signal "$metadata_rc"; then
                return "$metadata_rc"
            fi
            return 2
        fi
        if ! command cat "$root_metadata_file" >> "$inventory_file"; then
            : > "$inventory_file" || true
            return 2
        fi
    done
    return 0
}

# Check if a login item name corresponds to an installed app.
# Login item names often differ from .app bundle names (e.g. "AliLangClient" -> "AliLang.app",
# "Top Calendar" -> "TopCalendar.app"), so we try multiple matching strategies.
_login_item_app_exists() {
    local name="$1"
    local item_path="${2:-}"
    local deadline_seconds="${3:-$((SECONDS + MOLE_TIMEOUT_HINT_SCAN_SEC))}"
    local app_inventory_file="${4:-}"

    if [[ -n "$item_path" ]]; then
        if [[ -e "$item_path" || -L "$item_path" ]]; then
            _login_item_debug "'$name' resolved by login item path: $item_path"
            return 0
        fi
        _login_item_debug "'$name' login item path is missing: $item_path"
    else
        _login_item_debug "'$name' has no login item path from System Events"
    fi

    # Display names often need a no-space or helper-suffix variant. Query each
    # through the shared deadline and keep probe failures distinct from a clean
    # no-match result.
    local nospace="${name// /}"
    local stripped
    stripped=$(echo "$nospace" | sed -E 's/(Client|Helper|Agent|Launcher|Service)$//')
    local -a lookup_names=("$name")
    [[ "$nospace" != "$name" ]] && lookup_names+=("$nospace")
    [[ "$stripped" != "$nospace" ]] && lookup_names+=("$stripped")

    local probe_uncertain=false
    local lookup_name spotlight_output probe_timeout probe_rc
    for lookup_name in "${lookup_names[@]}"; do
        [[ "$lookup_name" != *"'"* ]] || continue
        probe_timeout=$(_mole_timeout_with_deadline \
            "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" "$deadline_seconds") || return $?
        spotlight_output=""
        probe_rc=0
        spotlight_output=$(run_with_timeout "$probe_timeout" \
            mdfind "kMDItemFSName == '${lookup_name}.app'" 2> /dev/null) || probe_rc=$?
        if mole_rc_timeout_or_signal "$probe_rc"; then
            return "$probe_rc"
        elif [[ $probe_rc -ne 0 ]]; then
            probe_uncertain=true
        elif [[ -n "$spotlight_output" ]]; then
            _login_item_debug "'$name' resolved by Spotlight app name '$lookup_name'"
            return 0
        fi
    done

    # The audit caller supplies one complete inventory for every unresolved
    # item. Standalone callers build the same plan once for this lookup.
    if [[ -z "$app_inventory_file" ]]; then
        if ! app_inventory_file=$(mktemp_file "optimize-login-item-inventory"); then
            return 2
        fi
        local inventory_rc=0
        _login_item_build_app_inventory \
            "$app_inventory_file" "$deadline_seconds" || inventory_rc=$?
        if [[ $inventory_rc -ne 0 ]]; then
            return "$inventory_rc"
        fi
    elif [[ ! -f "$app_inventory_file" ]]; then
        return 2
    fi

    local app_path app_basename metadata_state display_name bundle_name executable
    local record_complete=true
    while IFS= read -r -d '' app_path; do
        if ! IFS= read -r -d '' metadata_state ||
            ! IFS= read -r -d '' display_name ||
            ! IFS= read -r -d '' bundle_name ||
            ! IFS= read -r -d '' executable; then
            record_complete=false
            break
        fi
        if [[ ! -e "$app_path" && ! -L "$app_path" ]]; then
            probe_uncertain=true
            continue
        fi
        app_basename="${app_path##*/}"
        app_basename="${app_basename%.[aA][pP][pP]}"
        if _login_item_name_matches "$app_basename" "$name" "$nospace" "$stripped"; then
            _login_item_debug "'$name' resolved by filesystem app name: $app_path"
            return 0
        fi
        if [[ "$metadata_state" == "unreadable" || "$metadata_state" == "invalid" ]]; then
            probe_uncertain=true
            continue
        fi
        if _login_item_name_matches "$display_name" "$name" "$nospace" "$stripped" ||
            _login_item_name_matches "$bundle_name" "$name" "$nospace" "$stripped" ||
            _login_item_name_matches "$executable" "$name" "$nospace" "$stripped"; then
            _login_item_debug "'$name' matched bundle metadata at $app_path"
            return 0
        fi
    done < "$app_inventory_file"
    if [[ "$record_complete" != "true" ]]; then
        probe_uncertain=true
    fi

    # Last fallback: check sfltool dumpbtm for the actual on-disk path.
    #    Nested helper apps (e.g. DBnginMenuHelper.app inside DBngin.app) are
    #    invisible to mdfind but still have a valid URL in the BTM database.
    #    Root only: unprivileged dumpbtm pops the macOS "sfltool wants to
    #    make changes" admin-password dialog, so without an active sudo
    #    session this fallback is skipped rather than prompting.
    local btm_path=""
    if [[ "${MOLE_TEST_MODE:-0}" != "1" && "${MOLE_TEST_NO_AUTH:-0}" != "1" ]]; then
        local sudo_ready_rc=0
        probe_timeout=$(_mole_timeout_with_deadline \
            "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$deadline_seconds") || return $?
        run_with_timeout "$probe_timeout" sudo -n true 2> /dev/null || sudo_ready_rc=$?
        if mole_rc_timeout_or_signal "$sudo_ready_rc"; then
            return "$sudo_ready_rc"
        elif [[ $sudo_ready_rc -eq 0 ]]; then
            local btm_output=""
            if [[ "${_MOLE_LOGIN_ITEM_BTM_READY:-0}" == "1" ]]; then
                probe_rc="${_MOLE_LOGIN_ITEM_BTM_RC:-0}"
                btm_output="${_MOLE_LOGIN_ITEM_BTM_OUT:-}"
            else
                probe_timeout=$(_mole_timeout_with_deadline \
                    "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" "$deadline_seconds") || return $?
                probe_rc=0
                btm_output=$(run_with_timeout "$probe_timeout" \
                    sudo -n sfltool dumpbtm 2> /dev/null) || probe_rc=$?
                if ! mole_rc_timeout_or_signal "$probe_rc"; then
                    _MOLE_LOGIN_ITEM_BTM_READY=1
                    _MOLE_LOGIN_ITEM_BTM_RC="$probe_rc"
                    _MOLE_LOGIN_ITEM_BTM_OUT="$btm_output"
                fi
            fi
            if mole_rc_timeout_or_signal "$probe_rc"; then
                return "$probe_rc"
            elif [[ $probe_rc -ne 0 ]]; then
                probe_uncertain=true
            else
                btm_path=$(printf '%s\n' "$btm_output" | awk -v item="$name" '
        BEGIN { IGNORECASE = 1 }
        index($0, item) {
            if (match($0, "/.*\\.app")) {
                print substr($0, RSTART, RLENGTH)
                exit
            }
        }
    ')
            fi
        fi
    fi
    if [[ -n "$btm_path" ]] && [[ -e "$btm_path" ]]; then
        _login_item_debug "'$name' resolved by sfltool BTM path: $btm_path"
        return 0
    fi
    if [[ "$probe_uncertain" == "true" ]]; then
        _login_item_debug "'$name' unresolved because at least one owner probe was incomplete"
        return 2
    fi
    _login_item_debug "'$name' unresolved after path, Spotlight, filesystem, and BTM checks"
    return 1
}

opt_login_items_audit() {
    if [[ "${MOLE_TEST_NO_AUTH:-0}" == "1" ]]; then
        opt_msg "Login items audit · skipped in test mode"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
        return 0
    fi

    local audit_deadline=$((SECONDS + MOLE_TIMEOUT_HINT_SCAN_SEC))
    local snapshot_timeout=""
    local snapshot_status=0
    snapshot_timeout=$(_mole_timeout_with_deadline \
        "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" "$audit_deadline") || snapshot_status=$?
    local items_output=""
    if [[ $snapshot_status -eq 0 ]]; then
        items_output=$(_login_items_snapshot "$snapshot_timeout" 2> /dev/null) || snapshot_status=$?
    fi

    if [[ $snapshot_status -ne 0 ]]; then
        if mole_rc_timeout "$snapshot_status"; then
            echo -e "  ${GRAY}-${NC} Login items unavailable (snapshot timed out)"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
            return 0
        elif [[ $snapshot_status -ge 128 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect login items (snapshot interrupted)"
        else
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect login items"
        fi
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        if [[ $snapshot_status -ge 128 ]]; then
            return "$snapshot_status"
        fi
        return 0
    fi

    if [[ -z "$items_output" ]]; then
        opt_msg "No login items found"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    local -a login_item_names=()
    local -a login_item_paths=()
    local item item_path
    while IFS=$'\t' read -r item item_path; do
        [[ -z "$item" ]] && continue
        login_item_names+=("$item")
        login_item_paths+=("$item_path")
    done <<< "$items_output"

    local app_inventory_file=""
    local inventory_needed=false
    local item_index
    for ((item_index = 0; item_index < ${#login_item_names[@]}; item_index++)); do
        item_path="${login_item_paths[$item_index]:-}"
        if [[ -z "$item_path" || (! -e "$item_path" && ! -L "$item_path") ]]; then
            inventory_needed=true
            break
        fi
    done
    if [[ "$inventory_needed" == "true" ]]; then
        if ! app_inventory_file=$(mktemp_file "optimize-login-item-inventory"); then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Login items audit incomplete (could not prepare app inventory; no conclusions published)"
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
            return 0
        fi
        local inventory_status=0
        _login_item_build_app_inventory \
            "$app_inventory_file" "$audit_deadline" || inventory_status=$?
        if [[ $inventory_status -ne 0 ]]; then
            if mole_rc_timeout "$inventory_status"; then
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Login items audit incomplete (app inventory timed out; no conclusions published)"
                optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
                return 0
            elif [[ $inventory_status -ge 128 ]]; then
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Login items audit incomplete (app inventory interrupted; no conclusions published)"
            else
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Login items audit incomplete (app inventory unavailable; no conclusions published)"
            fi
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
            if [[ $inventory_status -ge 128 ]]; then
                return "$inventory_status"
            fi
            return 0
        fi
    fi

    local _MOLE_LOGIN_ITEM_BTM_READY=0 _MOLE_LOGIN_ITEM_BTM_RC=0 _MOLE_LOGIN_ITEM_BTM_OUT=""
    local broken=0
    local checked=0
    local audit_status=0
    local -a broken_items=()
    local item_status
    for ((item_index = 0; item_index < ${#login_item_names[@]}; item_index++)); do
        item="${login_item_names[$item_index]}"
        item_path="${login_item_paths[$item_index]:-}"
        checked=$((checked + 1))
        item_status=0
        _login_item_app_exists \
            "$item" "$item_path" "$audit_deadline" \
            "$app_inventory_file" || item_status=$?
        if [[ $item_status -eq 0 ]]; then
            continue
        elif [[ $item_status -eq 1 ]]; then
            broken_items+=("$item")
            continue
        fi
        audit_status=$item_status
        break
    done

    if [[ $audit_status -ne 0 ]]; then
        if mole_rc_timeout "$audit_status"; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Login items audit incomplete (time limit reached; no conclusions published)"
            # A time ceiling is not a failed operation: the audit published no
            # conclusions either way. Reporting FAILED here turned one slow or
            # broken login item into a machine-wide failure badge on every run.
            optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
            return 0
        elif [[ $audit_status -ge 128 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Login items audit incomplete (probe interrupted; no conclusions published)"
        else
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Login items audit incomplete (owner state unknown; no conclusions published)"
        fi
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        if [[ $audit_status -ge 128 ]]; then
            return "$audit_status"
        fi
        return 0
    fi

    if [[ ${#broken_items[@]} -gt 0 ]]; then
        for item in "${broken_items[@]}"; do
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Broken login item: $item (app not found)"
            broken=$((broken + 1))
        done
    fi

    if [[ $broken -eq 0 ]]; then
        opt_msg "Login items all healthy ($checked checked)"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
    else
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} $broken broken login item(s) · remove via System Settings > General > Login Items"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_ATTENTION"
    fi
}

_agent_sqlite_probe_bin() {
    local candidate="$1"
    [[ -n "$candidate" && -x "$candidate" ]] || return 1
    local raw=""
    local rc=0
    raw=$(
        local _r=0
        run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$candidate" -init /dev/null -batch -noheader :memory: "SELECT 1;" 2> /dev/null || _r=$?
        printf '<<END>>'
        exit "$_r"
    ) || rc=$?
    [[ $rc -eq 0 && "$raw" == *"<<END>>" ]] || return 1
    local output="${raw%<<END>>}"
    local single_line="${output%$'\n'}"
    [[ "$single_line" != *$'\n'* && "$single_line" == "1" ]]
}

_agent_sqlite_bin() {
    if [[ "${MOLE_TEST_MODE:-0}" == "1" ]]; then
        if declare -F sqlite3 > /dev/null 2>&1; then
            printf '%s\n' "sqlite3"
            return 0
        fi
        command -v sqlite3
        return $?
    fi
    if [[ -x /usr/bin/sqlite3 ]]; then
        printf '%s\n' "/usr/bin/sqlite3"
        return 0
    fi
    local candidate=""
    candidate=$(type -P sqlite3 2> /dev/null) || return 1
    _agent_sqlite_probe_bin "$candidate" || return 1
    printf '%s\n' "$candidate"
}

_agent_sqlite_file_uri_ro() {
    local path="$1"
    local dry_run="${2:-0}"
    local encoded="${path//%/%25}"
    encoded="${encoded//\?/%3F}"
    encoded="${encoded//#/%23}"
    # Only use immutable=1 when all three sidecars (-wal, -shm, -journal) are
    # absent (clean-closed WAL databases fail mode=ro without -shm, error 14).
    if [[ ! -e "${path}-wal" && ! -e "${path}-shm" && ! -e "${path}-journal" ]]; then
        printf 'file:%s?mode=ro&immutable=1\n' "$encoded"
        return 0
    fi
    if [[ "$dry_run" == "1" ]]; then
        return 2
    fi
    printf 'file:%s?mode=ro\n' "$encoded"
}

# Print exact byte size of a database or sidecar file; preserves stat failures.
# When allow_missing_zero=1 and the path does not exist, prints 0 and returns 0.
_agent_sqlite_size_bytes() {
    local path="$1"
    local allow_missing_zero="${2:-0}"
    if [[ ! -e "$path" && ! -L "$path" ]]; then
        if [[ "$allow_missing_zero" == "1" ]]; then
            echo "0"
            return 0
        fi
        return 1
    fi
    if [[ ! -f "$path" || -L "$path" ]]; then
        return 1
    fi
    local size
    size=$(command stat -f%z "$path" 2> /dev/null) || return 1
    [[ "$size" =~ ^[0-9]+$ ]] || return 1
    if [[ "$allow_missing_zero" != "1" && "$size" -le 0 ]]; then
        return 1
    fi
    echo "$size"
}

_agent_sqlite_read_pages() {
    local sqlite_bin="$1"
    local db_file="$2"
    local dry_run="${3:-0}"
    local target
    target=$(_agent_sqlite_file_uri_ro "$db_file" "$dry_run") || return $?
    run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" "$sqlite_bin" -init /dev/null -batch -noheader "$target" "PRAGMA page_count; PRAGMA freelist_count;" 2> /dev/null
}

# Run wal_checkpoint(TRUNCATE) standalone so SQLite cannot continue into VACUUM
# when busy=1 (which silently bloats -wal under lingering readers).
# Preserves trailing blank lines via sentinel suffix.
# Returns 0 when output is strictly 0|-1|-1 or 0|<N>|<N>, 1 when busy/incomplete,
# 2 when execution or output parsing failed.
_agent_sqlite_wal_checkpoint_truncate() {
    local sqlite_bin="$1"
    local db_file="$2"
    local raw=""
    local rc=0
    raw=$(
        local _r=0
        run_with_timeout "$MOLE_TIMEOUT_AGENT_SQLITE_VACUUM_SEC" "$sqlite_bin" -init /dev/null -batch -noheader "$db_file" "PRAGMA wal_checkpoint(TRUNCATE);" 2> /dev/null || _r=$?
        printf '<<END>>'
        exit "$_r"
    ) || rc=$?
    if [[ $rc -ne 0 ]]; then
        return 2
    fi
    if [[ "$raw" != *"<<END>>" ]]; then
        return 2
    fi
    local output="${raw%<<END>>}"
    local single_line="${output%$'\n'}"
    if [[ "$single_line" == *$'\n'* ]]; then
        return 2
    fi
    if [[ "$single_line" == "0|-1|-1" ]]; then
        return 0
    fi
    if [[ "$single_line" =~ ^([0-9]+)\|([0-9]+)\|([0-9]+)$ ]]; then
        local busy="${BASH_REMATCH[1]}"
        local log_frames="${BASH_REMATCH[2]}"
        local checkpointed="${BASH_REMATCH[3]}"
        if [[ "$busy" == "0" && "$log_frames" == "$checkpointed" ]]; then
            return 0
        fi
        return 1
    fi
    return 2
}

_agent_sqlite_volume_id() {
    command df -Pk "$1" 2> /dev/null | awk 'NR==2 {print $1}'
}

# Verify free space on both the database volume and SQLite temp volume.
# Same filesystem requires >= 2x (main + wal); separate volumes require >= 1.2x each.
# Returns 0 if enough space, 1 if insufficient, 2 if df probe failed.
_agent_sqlite_check_free_space() {
    local db_file="$1"
    local total_bytes="$2"
    local db_dir tmp_dir
    db_dir=$(dirname "$db_file")
    tmp_dir="${SQLITE_TMPDIR:-${TMPDIR:-/tmp}}"
    [[ -d "$tmp_dir" ]] || tmp_dir="/tmp"

    local db_avail_kb tmp_avail_kb db_fs tmp_fs
    db_avail_kb=$(get_free_space_kb "$db_dir" 2> /dev/null) || return 2
    tmp_avail_kb=$(get_free_space_kb "$tmp_dir" 2> /dev/null) || return 2
    [[ "$db_avail_kb" =~ ^[0-9]+$ && "$tmp_avail_kb" =~ ^[0-9]+$ ]] || return 2

    db_fs=$(_agent_sqlite_volume_id "$db_dir") || return 2
    tmp_fs=$(_agent_sqlite_volume_id "$tmp_dir") || return 2
    [[ -n "$db_fs" && -n "$tmp_fs" ]] || return 2

    local total_kb=$(((total_bytes + 1023) / 1024))
    if [[ "$db_fs" == "$tmp_fs" ]]; then
        local required_same_kb=$((total_kb * 2))
        if ((db_avail_kb < required_same_kb)); then
            printf '%s|%s|same\n' "$required_same_kb" "$db_avail_kb"
            return 1
        fi
    else
        local required_split_kb=$(((total_kb * 12 + 9) / 10))
        if ((db_avail_kb < required_split_kb)); then
            printf '%s|%s|db\n' "$required_split_kb" "$db_avail_kb"
            return 1
        fi
        if ((tmp_avail_kb < required_split_kb)); then
            printf '%s|%s|tmp\n' "$required_split_kb" "$tmp_avail_kb"
            return 1
        fi
    fi
    return 0
}

# Opt-in VACUUM for Codex runtime SQLite databases under ~/.codex.
# Reclaims free pages without directly unlinking -wal/-shm/-journal sidecars.
opt_agent_databases_vacuum() {
    export OPTIMIZE_AGENT_DATABASES_COUNT=0
    export OPTIMIZE_AGENT_DATABASES_RECLAIMED_BYTES=0

    if [[ "${MO_DEBUG:-}" == "1" ]]; then
        debug_operation_start "Agent Database Optimization" "Opt-in VACUUM for Codex runtime SQLite databases"
        debug_operation_detail "Method" "Standalone wal_checkpoint(TRUNCATE) followed by full VACUUM"
        debug_operation_detail "Safety checks" "Process guard, open-handle probe, free-space check, integrity_check"
        debug_risk_level "LOW" "Reclaims free pages only, does not remove conversations"
    fi

    local proc_state=0
    codex_runtime_process_state || proc_state=$?
    if [[ $proc_state -eq 0 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Close Codex and ChatGPT before agent database optimization"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
        return 0
    elif [[ $proc_state -ne 1 ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect Codex processes before database optimization"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_FAILED"
        return 0
    fi

    local sqlite_bin=""
    if ! sqlite_bin=$(_agent_sqlite_bin); then
        echo -e "  ${GRAY}-${NC} Agent database optimization unavailable, sqlite3 unavailable"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNAVAILABLE"
        return 0
    fi

    local codex_dir="$HOME/.codex"
    if [[ -L "$codex_dir" ]]; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped Codex databases: ~/.codex is a symbolic link"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
        return 0
    fi
    if [[ ! -d "$codex_dir" ]]; then
        opt_msg "No Codex database directory found"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a db_candidates=(
        "$codex_dir"/thread_history_*.sqlite
        "$codex_dir"/logs_*.sqlite
        "$codex_dir"/state_*.sqlite
        "$codex_dir"/memories_*.sqlite
        "$codex_dir"/turn_metadata_*.sqlite
    )
    [[ $had_nullglob -eq 1 ]] || shopt -u nullglob

    if [[ ${#db_candidates[@]} -eq 0 ]]; then
        opt_msg "No Codex databases found to optimize"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_UNCHANGED"
        return 0
    fi

    local wal_checkpoint_threshold_bytes=16777216 # 16 MiB

    local applied=0
    local skipped=0
    local failed=0
    local already_optimal=0
    local reclaimed_total=0
    local db_file ext sidecar

    for db_file in "${db_candidates[@]}"; do
        [[ -n "$db_file" ]] || continue
        if [[ -L "$db_file" ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): symbolic link"
            skipped=$((skipped + 1))
            continue
        fi
        [[ -f "$db_file" ]] || continue

        local has_symlink_sidecar=0
        local -a family_files=("$db_file")
        for ext in -wal -shm -journal; do
            sidecar="${db_file}${ext}"
            if [[ -L "$sidecar" ]]; then
                has_symlink_sidecar=1
                break
            fi
            if [[ -e "$sidecar" ]]; then
                family_files+=("$sidecar")
            fi
        done
        if [[ $has_symlink_sidecar -eq 1 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): sidecar is a symbolic link"
            skipped=$((skipped + 1))
            continue
        fi

        case "$(file -b "$db_file" 2> /dev/null || true)" in
            *SQLite*) ;;
            *) continue ;;
        esac

        local handle_state=0
        if declare -F _mole_paths_have_open_handle > /dev/null 2>&1; then
            MO_DEBUG=0 _mole_paths_have_open_handle "${family_files[@]}" || handle_state=$?
            if [[ $handle_state -eq 0 ]]; then
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): file is open by another process"
                skipped=$((skipped + 1))
                continue
            elif [[ $handle_state -ne 1 ]]; then
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): unable to verify open handles"
                skipped=$((skipped + 1))
                continue
            fi
        fi

        local main_before wal_before total_before
        if ! main_before=$(_agent_sqlite_size_bytes "$db_file" 0); then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): unable to read database size"
            skipped=$((skipped + 1))
            continue
        fi
        if ! wal_before=$(_agent_sqlite_size_bytes "${db_file}-wal" 1); then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): unable to read WAL size"
            skipped=$((skipped + 1))
            continue
        fi
        total_before=$((main_before + wal_before))

        if [[ -e "${db_file}-journal" ]]; then
            if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): rollback journal present (dry-run)"
            else
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): rollback journal present"
            fi
            skipped=$((skipped + 1))
            continue
        fi

        if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
            if [[ -e "${db_file}-wal" || -e "${db_file}-shm" ]]; then
                if [[ -e "${db_file}-wal" && "$wal_before" -ge "$wal_checkpoint_threshold_bytes" ]]; then
                    local dry_space_detail="" dry_space_rc=0
                    dry_space_detail=$(_agent_sqlite_check_free_space "$db_file" "$total_before") || dry_space_rc=$?
                    if [[ $dry_space_rc -eq 1 ]]; then
                        local d_req_kb="${dry_space_detail%%|*}"
                        local d_rest="${dry_space_detail#*|}"
                        local d_avail_kb="${d_rest%%|*}"
                        local d_scope="${d_rest#*|}"
                        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): insufficient free space on ${d_scope} volume (need $(bytes_to_human $((d_req_kb * 1024))), available $(bytes_to_human $((d_avail_kb * 1024))))"
                        skipped=$((skipped + 1))
                    elif [[ $dry_space_rc -ne 0 ]]; then
                        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): unable to verify free disk space"
                        skipped=$((skipped + 1))
                    else
                        opt_msg "Would checkpoint WAL and inspect for vacuum: $(basename "$db_file") (size $(bytes_to_human "$total_before"), WAL $(bytes_to_human "$wal_before"))"
                        applied=$((applied + 1))
                    fi
                elif [[ -e "${db_file}-wal" && "$wal_before" -gt 0 ]]; then
                    echo -e "  ${YELLOW}${ICON_WARNING}${NC} Uncheckpointed WAL present for $(basename "$db_file") (WAL $(bytes_to_human "$wal_before")); run without --dry-run to inspect and compact"
                    skipped=$((skipped + 1))
                else
                    echo -e "  ${YELLOW}${ICON_WARNING}${NC} WAL sidecar present for $(basename "$db_file"); run without --dry-run to inspect"
                    skipped=$((skipped + 1))
                fi
                continue
            fi
        elif [[ -e "${db_file}-wal" && ! -e "${db_file}-shm" ]]; then
            local orphan_space_detail="" orphan_space_rc=0
            orphan_space_detail=$(_agent_sqlite_check_free_space "$db_file" "$total_before") || orphan_space_rc=$?
            if [[ $orphan_space_rc -eq 1 ]]; then
                local o_req_kb="${orphan_space_detail%%|*}"
                local o_rest="${orphan_space_detail#*|}"
                local o_avail_kb="${o_rest%%|*}"
                local o_scope="${o_rest#*|}"
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): insufficient free space on ${o_scope} volume (need $(bytes_to_human $((o_req_kb * 1024))), available $(bytes_to_human $((o_avail_kb * 1024))))"
                skipped=$((skipped + 1))
                continue
            elif [[ $orphan_space_rc -ne 0 ]]; then
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): unable to verify free disk space"
                skipped=$((skipped + 1))
                continue
            fi
        fi

        local page_info="" page_status=0
        page_info=$(_agent_sqlite_read_pages "$sqlite_bin" "$db_file" "${MOLE_DRY_RUN:-0}") || page_status=$?
        if [[ "${MOLE_DRY_RUN:-0}" == "1" && $page_status -eq 2 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): sidecar appeared during dry-run"
            skipped=$((skipped + 1))
            continue
        fi
        if [[ $page_status -ne 0 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to inspect $(basename "$db_file")"
            failed=$((failed + 1))
            continue
        fi

        local page_count="${page_info%%$'\n'*}"
        local freelist_count="0"
        if [[ "$page_info" == *$'\n'* ]]; then
            freelist_count="${page_info#*$'\n'}"
            freelist_count="${freelist_count%%$'\n'*}"
        fi
        if [[ ! "$page_count" =~ ^[0-9]+$ || ! "$freelist_count" =~ ^[0-9]+$ ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed to parse page statistics for $(basename "$db_file")"
            failed=$((failed + 1))
            continue
        fi

        local needs_vacuum=0
        local needs_wal_checkpoint=0
        if ((page_count > 0 && freelist_count * 100 >= page_count * 5)); then
            needs_vacuum=1
        fi
        if ((wal_before >= wal_checkpoint_threshold_bytes)); then
            needs_wal_checkpoint=1
        fi

        if [[ $needs_vacuum -eq 0 && $needs_wal_checkpoint -eq 0 ]]; then
            already_optimal=$((already_optimal + 1))
            continue
        fi

        local space_detail="" space_rc=0
        space_detail=$(_agent_sqlite_check_free_space "$db_file" "$total_before") || space_rc=$?
        if [[ $space_rc -eq 1 ]]; then
            local req_kb="${space_detail%%|*}"
            local rest="${space_detail#*|}"
            local avail_kb="${rest%%|*}"
            local scope="${rest#*|}"
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): insufficient free space on ${scope} volume (need $(bytes_to_human $((req_kb * 1024))), available $(bytes_to_human $((avail_kb * 1024))))"
            skipped=$((skipped + 1))
            continue
        elif [[ $space_rc -ne 0 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): unable to verify free disk space"
            skipped=$((skipped + 1))
            continue
        fi

        if [[ "${MOLE_DRY_RUN:-0}" == "1" ]]; then
            if [[ $needs_vacuum -eq 0 && $needs_wal_checkpoint -eq 1 ]]; then
                opt_msg "Would checkpoint WAL for $(basename "$db_file") (WAL $(bytes_to_human "$wal_before"))"
            else
                opt_msg "Would vacuum $(basename "$db_file") (size $(bytes_to_human "$total_before"), free pages ${freelist_count}/${page_count})"
            fi
            applied=$((applied + 1))
            continue
        fi

        local pre_ro_uri pre_ic="" pre_ic_rc=0
        pre_ro_uri=$(_agent_sqlite_file_uri_ro "$db_file")
        pre_ic=$(run_with_timeout "$MOLE_TIMEOUT_AGENT_SQLITE_INTEGRITY_SEC" "$sqlite_bin" -init /dev/null -batch -noheader "$pre_ro_uri" "PRAGMA integrity_check;" 2> /dev/null) || pre_ic_rc=$?
        if [[ $pre_ic_rc -ne 0 || "$pre_ic" != "ok" ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): pre-vacuum integrity_check failed"
            failed=$((failed + 1))
            continue
        fi

        local ckpt_rc=0
        _agent_sqlite_wal_checkpoint_truncate "$sqlite_bin" "$db_file" || ckpt_rc=$?
        if [[ $ckpt_rc -eq 1 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Skipped $(basename "$db_file"): database held open during WAL checkpoint"
            skipped=$((skipped + 1))
            continue
        elif [[ $ckpt_rc -ne 0 ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed WAL checkpoint for $(basename "$db_file")"
            failed=$((failed + 1))
            continue
        fi

        if [[ $needs_vacuum -eq 0 && $needs_wal_checkpoint -eq 1 ]]; then
            local main_after_ckpt wal_after_ckpt
            if ! main_after_ckpt=$(_agent_sqlite_size_bytes "$db_file" 0) || ! wal_after_ckpt=$(_agent_sqlite_size_bytes "${db_file}-wal" 1); then
                opt_msg "Checkpointed WAL for $(basename "$db_file") (unable to read post-checkpoint size)"
                applied=$((applied + 1))
                continue
            fi
            local total_after_ckpt=$((main_after_ckpt + wal_after_ckpt))
            local reclaimed_ckpt=0
            ((total_before > total_after_ckpt)) && reclaimed_ckpt=$((total_before - total_after_ckpt))
            reclaimed_total=$((reclaimed_total + reclaimed_ckpt))
            opt_msg "Checkpointed WAL for $(basename "$db_file") (reclaimed $(bytes_to_human "$reclaimed_ckpt"))"
            applied=$((applied + 1))
            continue
        fi

        local vac_rc=0
        run_with_timeout "$MOLE_TIMEOUT_AGENT_SQLITE_VACUUM_SEC" "$sqlite_bin" -init /dev/null -batch -noheader "$db_file" "VACUUM;" 2> /dev/null || vac_rc=$?
        if [[ $vac_rc -ne 0 ]]; then
            if mole_rc_timeout "$vac_rc"; then
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Timed out vacuuming $(basename "$db_file")"
            else
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Failed vacuuming $(basename "$db_file")"
            fi
            failed=$((failed + 1))
            continue
        fi

        local post_ro_uri post_ic="" post_ic_rc=0
        post_ro_uri=$(_agent_sqlite_file_uri_ro "$db_file")
        post_ic=$(run_with_timeout "$MOLE_TIMEOUT_AGENT_SQLITE_INTEGRITY_SEC" "$sqlite_bin" -init /dev/null -batch -noheader "$post_ro_uri" "PRAGMA integrity_check;" 2> /dev/null) || post_ic_rc=$?
        if [[ $post_ic_rc -ne 0 || "$post_ic" != "ok" ]]; then
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Post-vacuum integrity_check failed for $(basename "$db_file")"
            failed=$((failed + 1))
            continue
        fi

        local main_after wal_after
        if ! main_after=$(_agent_sqlite_size_bytes "$db_file" 0) || ! wal_after=$(_agent_sqlite_size_bytes "${db_file}-wal" 1); then
            opt_msg "Vacuumed $(basename "$db_file"): unable to read post-vacuum size"
            applied=$((applied + 1))
            continue
        fi
        local total_after=$((main_after + wal_after))
        local reclaimed=0
        ((total_before > total_after)) && reclaimed=$((total_before - total_after))
        reclaimed_total=$((reclaimed_total + reclaimed))
        opt_msg "Vacuumed $(basename "$db_file"): $(bytes_to_human "$total_before") -> $(bytes_to_human "$total_after") (reclaimed $(bytes_to_human "$reclaimed"))"
        applied=$((applied + 1))
    done

    export OPTIMIZE_AGENT_DATABASES_COUNT="$applied"
    export OPTIMIZE_AGENT_DATABASES_RECLAIMED_BYTES="$reclaimed_total"

    if [[ $applied -eq 0 && $failed -eq 0 && $skipped -eq 0 ]]; then
        if [[ $already_optimal -gt 0 ]]; then
            opt_msg "All Codex databases already optimal ($already_optimal checked)"
        else
            opt_msg "No Codex databases found to optimize"
        fi
    elif [[ $already_optimal -gt 0 ]]; then
        opt_msg "Already optimal for $already_optimal Codex database(s)"
    fi

    optimize_task_result_from_counts "$applied" "$failed" "$skipped"
}

execute_agent_databases_optimization() {
    optimize_task_start
    opt_agent_databases_vacuum
    optimize_task_finish "agent_databases_vacuum"
}

# Dispatch optimization by action name.
execute_optimization() {
    local action="$1"

    local handler health_name
    if ! handler=$(optimize_catalog_handler_for "$action"); then
        echo -e "${YELLOW}${ICON_ERROR}${NC} Unknown action: $action"
        return 1
    fi
    health_name=$(optimize_catalog_health_name_for "$action")
    if ! declare -F "$handler" > /dev/null; then
        echo -e "${YELLOW}${ICON_ERROR}${NC} Missing optimization handler: $handler"
        return 1
    fi

    # V1.59 and earlier refreshed DNS in a "DNS & Spotlight Check" task; a
    # saved opt-out for it still keeps DNS untouched.
    local legacy_action=""
    [[ "$action" == "network_optimization" ]] && legacy_action="system_maintenance"
    if command -v is_whitelisted > /dev/null &&
        { is_whitelisted "$action" || { [[ -n "$legacy_action" ]] && is_whitelisted "$legacy_action"; }; }; then
        optimize_task_start
        opt_msg "Skipped (whitelisted): $health_name"
        optimize_task_result "$MOLE_OPTIMIZE_OUTCOME_SKIPPED"
        optimize_task_finish "$action"
        return 0
    fi

    optimize_task_start
    "$handler"
    optimize_task_finish "$action"
}
