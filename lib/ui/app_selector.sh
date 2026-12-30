#!/bin/bash
# App selection functionality

set -euo pipefail

# Note: get_display_width() is now defined in lib/core/ui.sh

# Sets the variable named by $1 to one selector row for display name $2, size
# $3 and last-used text $4, in a terminal $5 columns wide with an optional
# precomputed name column width $6. The in-place helpers keep this free of
# subshells: the selector formats every installed app before the menu opens.
_mole_format_app_display_into() {
    local _fad_dest="$1" _fad_name="$2" _fad_size="$3" _fad_last_used="$4"

    # Display names come from app bundles and can carry terminal control bytes.
    # This row is a rendering site only: apps_data keeps the stored name, and
    # matching, sizes and removal plans are untouched.
    mole_terminal_safe_text_into _fad_name "$_fad_name"

    local _fad_last="" _fad_width=0
    _mole_format_last_used_summary_into _fad_last "$_fad_last_used"
    if [[ -z "$_fad_last" || "$_fad_last" == "Never" ]]; then
        _fad_last="Unknown"
    fi
    _mole_get_display_width_into _fad_width "$_fad_last"
    if [[ $_fad_width -gt 9 ]]; then
        _mole_truncate_by_display_width_into _fad_last "$_fad_last" 9
    fi

    # Format size. The selector column is %9s; list/json keep the long
    # Steam-managed label, but that 19-column string wraps the menu row.
    local size_str="--"
    if [[ "$_fad_size" == "N/A (Steam-managed)" ]]; then
        size_str="Steam"
    elif [[ "$_fad_size" != "0" && "$_fad_size" != "" && "$_fad_size" != "Unknown" && "$_fad_size" != "N/A" && "$_fad_size" != "--" ]]; then
        size_str="$_fad_size"
    fi

    # Calculate available width for app name based on terminal width
    # Accept pre-calculated max_name_width (6th param) to avoid recalculation in loops
    local terminal_width="${5:-}"
    [[ -n "$terminal_width" ]] || terminal_width=$(tput cols 2> /dev/null || echo 80)
    local max_name_width="${6:-}"
    local available_width

    if [[ -n "$max_name_width" ]]; then
        # Use pre-calculated width from caller
        available_width=$max_name_width
    else
        # Fallback: calculate it (slower, but works for standalone calls)
        # Fixed elements: prefix (up to 6) + " " (1) + size (9) + " | " (3) + max_last (9) = 28
        local fixed_width=28
        local max_available=$((terminal_width - fixed_width))
        available_width=$max_available

        # Dynamic minimum for better spacing on wide terminals
        local min_width=18
        if [[ $terminal_width -ge 120 ]]; then
            min_width=48
        elif [[ $terminal_width -ge 100 ]]; then
            min_width=38
        elif [[ $terminal_width -ge 80 ]]; then
            min_width=25
        fi

        [[ $available_width -lt $min_width ]] && available_width=$min_width
        # min_width must not push the row past the reserved budget.
        [[ $available_width -gt $max_available ]] && available_width=$max_available
        [[ $available_width -gt 60 ]] && available_width=60
        ((available_width < 1)) && available_width=1
    fi

    # Truncate long names if needed (based on display width, not char count)
    local _fad_truncated=""
    _mole_truncate_by_display_width_into _fad_truncated "$_fad_name" "$available_width"

    # Get actual display width after truncation
    local _fad_name_width=0
    _mole_get_display_width_into _fad_name_width "$_fad_truncated"

    # Calculate padding needed
    # printf counts bytes (in LC_ALL=C), not display width or char count.
    # Get byte count for printf width calculation.
    local old_lc="${LC_ALL:-}"
    export LC_ALL=C
    local byte_count=${#_fad_truncated}
    if [[ -n "$old_lc" ]]; then
        export LC_ALL="$old_lc"
    else
        unset LC_ALL
    fi

    local padding_needed=$((available_width - _fad_name_width))
    local printf_width=$((byte_count + padding_needed))

    # Use dynamic column width with corrected padding
    printf -v "$_fad_dest" "%-*s %9s | %s" "$printf_width" "$_fad_truncated" "$size_str" "$_fad_last"
}

# Format app info for display
format_app_display() {
    local _fad_row=""
    _mole_format_app_display_into _fad_row "$@"
    printf '%s' "$_fad_row"
}

# Global variable to store selection result (bash 3.2 compatible)
MOLE_SELECTION_RESULT=""

# Main app selection function
# shellcheck disable=SC2154  # apps_data is set by caller
select_apps_for_uninstall() {
    if [[ ${#apps_data[@]} -eq 0 ]]; then
        log_warning "No applications available for uninstallation"
        return 1
    fi

    # Build menu options
    # Show loading for large lists (formatting can be slow due to width calculations)
    local app_count=${#apps_data[@]}
    # A row ends two columns short of the width it is laid out for.
    local terminal_width=$(mole_menu_columns 2)
    # The uninstall scan already left a "Preparing app list..." line on its
    # alternate screen.
    if [[ $app_count -gt 100 && "${MOLE_ALT_SCREEN_ACTIVE:-}" != "1" ]]; then
        if [[ -t 2 ]]; then
            printf "\rPreparing %d applications...    " "$app_count" >&2
        fi
    fi

    # Pre-scan to get actual max name width
    local max_name_width=0
    for app_data in "${apps_data[@]}"; do
        IFS='|' read -r _ _ display_name _ _ _ _ <<< "$app_data"
        mole_strip_invisible_marks display_name "$display_name"
        local name_width=0
        _mole_get_display_width_into name_width "$display_name"
        [[ $name_width -gt $max_name_width ]] && max_name_width=$name_width
    done
    # Constrain based on terminal width: fixed=28 (prefix 4-6 + space 1 + size 9 + sep 3 + max_last 9)
    local fixed_width=28
    local available=$((terminal_width - fixed_width))

    # Dynamic minimum: wider terminals get larger minimum for better spacing
    local min_width=18
    if [[ $terminal_width -ge 120 ]]; then
        min_width=48 # Wide terminals: very generous spacing
    elif [[ $terminal_width -ge 100 ]]; then
        min_width=38 # Medium-wide terminals: generous spacing
    elif [[ $terminal_width -ge 80 ]]; then
        min_width=25 # Standard terminals
    fi

    [[ $max_name_width -lt $min_width ]] && max_name_width=$min_width
    [[ $available -lt $max_name_width ]] && max_name_width=$available
    [[ $max_name_width -gt 60 ]] && max_name_width=60
    ((max_name_width < 1)) && max_name_width=1

    local -a menu_options=()
    local epochs_csv=""
    local sizekb_csv=""
    local -a names_arr=()
    local has_epoch_metadata=false
    local has_size_metadata=false
    local idx=0
    local has_size_normalizer=false has_size_normalizer_into=false
    declare -f uninstall_normalize_size_display > /dev/null 2>&1 && has_size_normalizer=true
    declare -f uninstall_normalize_size_display_into > /dev/null 2>&1 && has_size_normalizer_into=true
    for app_data in "${apps_data[@]}"; do
        local app_path size_display
        IFS='|' read -r epoch app_path display_name _ size last_used size_kb <<< "$app_data"
        size_display="$size"
        if [[ "$has_size_normalizer_into" == true ]]; then
            uninstall_normalize_size_display_into size_display "$size" "$app_path"
        elif [[ "$has_size_normalizer" == true ]]; then
            size_display=$(uninstall_normalize_size_display "$size" "$app_path")
        fi
        local menu_row=""
        _mole_format_app_display_into menu_row "$display_name" "$size_display" "$last_used" "$terminal_width" "$max_name_width"
        menu_options+=("$menu_row")
        [[ "${epoch:-0}" =~ ^[0-9]+$ && "${epoch:-0}" -gt 0 ]] && has_epoch_metadata=true
        [[ "${size_kb:-0}" =~ ^[0-9]+$ && "${size_kb:-0}" -gt 0 ]] && has_size_metadata=true
        if [[ $idx -eq 0 ]]; then
            epochs_csv="${epoch:-0}"
            sizekb_csv="${size_kb:-0}"
        else
            epochs_csv+=",${epoch:-0}"
            sizekb_csv+=",${size_kb:-0}"
        fi
        names_arr+=("$display_name")
        idx=$((idx + 1))
    done
    # Use newline separator for names (safe for names with commas)
    local names_newline
    names_newline=$(printf '%s\n' "${names_arr[@]}")

    # Clear loading message. On the uninstall alternate screen the menu header
    # clears this line itself, so erasing it here would only blank the screen.
    if [[ $app_count -gt 100 && "${MOLE_ALT_SCREEN_ACTIVE:-}" != "1" ]]; then
        if [[ -t 2 ]]; then
            printf "\r\033[K" >&2
        fi
    fi

    drain_pending_input

    # Expose metadata for the paginated menu (optional inputs)
    # - MOLE_MENU_META_EPOCHS: numeric last_used_epoch per item
    # - MOLE_MENU_META_SIZEKB: numeric size in KB per item
    # The menu will gracefully fallback if these are unset or malformed.
    if [[ $has_epoch_metadata == true ]]; then
        export MOLE_MENU_META_EPOCHS="$epochs_csv"
    else
        unset MOLE_MENU_META_EPOCHS
    fi
    if [[ $has_size_metadata == true ]]; then
        export MOLE_MENU_META_SIZEKB="$sizekb_csv"
    else
        unset MOLE_MENU_META_SIZEKB
    fi
    export MOLE_MENU_FILTER_NAMES="$names_newline"
    export MOLE_MENU_IGNORE_INITIAL_ENTER=1

    # The uninstall scan hands its "Preparing app list..." line to an inline
    # spinner; stop it just before the menu draws over that line.
    if declare -f stop_inline_spinner > /dev/null 2>&1; then
        stop_inline_spinner
    fi

    # Use paginated menu - result will be stored in MOLE_SELECTION_RESULT
    # Note: paginated_multi_select enters alternate screen and handles clearing
    MOLE_SELECTION_RESULT=""
    paginated_multi_select "Select Apps to Remove" "${menu_options[@]}"
    local exit_code=$?

    # Clean env leakage for safety
    unset MOLE_MENU_META_EPOCHS MOLE_MENU_META_SIZEKB MOLE_MENU_FILTER_NAMES MOLE_MENU_IGNORE_INITIAL_ENTER

    if [[ $exit_code -ne 0 ]]; then
        return 1
    fi

    if [[ -z "$MOLE_SELECTION_RESULT" ]]; then
        echo "No apps selected"
        return 1
    fi

    # Build selected apps array (global variable in bin/uninstall.sh)
    selected_apps=()

    # Parse indices and build selected apps array
    IFS=',' read -r -a indices_array <<< "$MOLE_SELECTION_RESULT"

    for idx in "${indices_array[@]}"; do
        if [[ "$idx" =~ ^[0-9]+$ ]] && [[ $idx -ge 0 ]] && [[ $idx -lt ${#apps_data[@]} ]]; then
            selected_apps+=("${apps_data[idx]}")
        fi
    done

    return 0
}

# Export function for external use
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This is a library file. Source it from other scripts." >&2
    exit 1
fi
