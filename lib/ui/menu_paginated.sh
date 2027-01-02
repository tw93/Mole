#!/bin/bash
# Paginated menu with arrow key navigation

set -euo pipefail

# Terminal control functions
enter_alt_screen() {
    if command -v tput > /dev/null 2>&1 && [[ -t 1 ]]; then
        tput smcup 2> /dev/null || true
    fi
}
leave_alt_screen() {
    if command -v tput > /dev/null 2>&1 && [[ -t 1 ]]; then
        tput rmcup 2> /dev/null || true
    fi
}

# Get terminal height with fallback
_pm_get_terminal_height() {
    local height=0

    # Try stty size first (most reliable, real-time)
    # Use </dev/tty to ensure we read from terminal even if stdin is redirected
    if [[ -t 0 ]] || [[ -t 2 ]]; then
        height=$(stty size < /dev/tty 2> /dev/null | awk '{print $1}')
    fi

    # Fallback to tput
    if [[ -z "$height" || $height -le 0 ]]; then
        if command -v tput > /dev/null 2>&1; then
            height=$(tput lines 2> /dev/null || echo "24")
        else
            height=24
        fi
    fi

    echo "$height"
}

# Calculate dynamic items per page based on terminal height
_pm_calculate_items_per_page() {
    local term_height="${2:-$(_pm_get_terminal_height)}"
    # Header, two blank rows and a cursor row, plus the measured controls.
    local reserved=$((4 + ${1:-2}))
    local available=$((term_height - reserved))

    # Ensure minimum and maximum bounds
    if [[ $available -lt 1 ]]; then
        echo 1
    elif [[ $available -gt 50 ]]; then
        echo 50
    else
        echo "$available"
    fi
}

# Parse CSV into newline list (Bash 3.2)
_pm_parse_csv_to_array() {
    local csv="${1:-}"
    if [[ -z "$csv" ]]; then
        return 0
    fi
    local IFS=','
    for _tok in $csv; do
        printf "%s\n" "$_tok"
    done
}

# Main paginated multi-select menu function
paginated_multi_select() {
    local title="$1"
    shift
    local -a items=("$@")
    # A deliberate quit and a real failure both leave through return 1, and
    # callers deciding between "user cancelled" and "selection broke" need to
    # tell them apart. Reset here so a stale value from a previous menu can
    # never masquerade as this run's answer.
    _MOLE_MENU_USER_QUIT=0
    local external_alt_screen=false
    if [[ "${MOLE_MANAGED_ALT_SCREEN:-}" == "1" || "${MOLE_MANAGED_ALT_SCREEN:-}" == "true" ]]; then
        external_alt_screen=true
    fi

    # Validation
    if [[ ${#items[@]} -eq 0 ]]; then
        echo "No items provided" >&2
        return 1
    fi

    local total_items=${#items[@]}
    local items_per_page=$(_pm_calculate_items_per_page)
    local cursor_pos=0
    local top_index=0
    local sort_mode="${MOLE_MENU_SORT_MODE:-date}" # date|name|size
    local sort_reverse="${MOLE_MENU_SORT_REVERSE:-false}"
    local filter_text="" # Filter keyword
    local filter_text_lower=""
    local filter_pending="" filter_char=""
    local ignore_initial_enter="${MOLE_MENU_IGNORE_INITIAL_ENTER:-false}"
    # Only callers that opt in get A; selecting every app to remove in one key
    # is not a shortcut the app selector should offer.
    local select_all_enabled="${_MOLE_MENU_SELECT_ALL:-false}"

    # Metadata (optional)
    # epochs[i]   -> last_used_epoch (numeric) for item i
    # sizekb[i]   -> size in KB (numeric) for item i
    # filter_names[i] -> name for filtering (if not set, use items[i])
    local -a epochs=()
    local -a sizekb=()
    local -a filter_names=()
    local has_metadata="false"
    local has_epoch_metadata="false"
    local has_size_metadata="false"
    local has_filter_names="false"
    if [[ -n "${MOLE_MENU_META_EPOCHS:-}" ]]; then
        while IFS= read -r v; do
            epochs+=("${v:-0}")
            [[ "${v:-0}" =~ ^[0-9]+$ && "${v:-0}" -gt 0 ]] && has_epoch_metadata="true"
        done < <(_pm_parse_csv_to_array "$MOLE_MENU_META_EPOCHS")
    fi
    if [[ -n "${MOLE_MENU_META_SIZEKB:-}" ]]; then
        while IFS= read -r v; do
            sizekb+=("${v:-0}")
            [[ "${v:-0}" =~ ^[0-9]+$ && "${v:-0}" -gt 0 ]] && has_size_metadata="true"
        done < <(_pm_parse_csv_to_array "$MOLE_MENU_META_SIZEKB")
    fi
    if [[ "$has_epoch_metadata" == "true" || "$has_size_metadata" == "true" ]]; then
        has_metadata="true"
    fi
    if [[ -n "${MOLE_MENU_FILTER_NAMES:-}" ]]; then
        while IFS= read -r v; do filter_names+=("$v"); done <<< "$MOLE_MENU_FILTER_NAMES"
        has_filter_names="true"
    fi
    local has_sort_controls=false
    if [[ "$has_metadata" == true || "$has_filter_names" == true ]]; then
        has_sort_controls=true
    fi

    sort_mode_available() {
        case "$1" in
            date) [[ "$has_epoch_metadata" == "true" ]] ;;
            size) [[ "$has_size_metadata" == "true" ]] ;;
            name) return 0 ;;
            *) return 1 ;;
        esac
    }

    normalize_sort_mode() {
        sort_mode_available "$sort_mode" && return 0
        if [[ "$has_epoch_metadata" == "true" ]]; then
            sort_mode="date"
        elif [[ "$has_size_metadata" == "true" ]]; then
            sort_mode="size"
        else
            sort_mode="name"
        fi
    }

    cycle_sort_mode() {
        local candidate
        case "$sort_mode" in
            date) set -- name size date ;;
            name) set -- size date name ;;
            size) set -- date name size ;;
            *) set -- date name size ;;
        esac

        for candidate in "$@"; do
            if sort_mode_available "$candidate"; then
                sort_mode="$candidate"
                return 0
            fi
        done
        sort_mode="name"
    }

    # App names alone support name sorting, even before size/date metadata is
    # available. Generic callers without metadata retain their input order.
    if [[ "$has_metadata" == "false" ]]; then
        sort_mode="name"
    else
        normalize_sort_mode
    fi

    # Index mappings
    local -a orig_indices=()
    local -a view_indices=()
    local -a filter_targets=()
    local -a filter_targets_lower=()
    local -a filter_targets_composed=()
    local has_ascii_lowercase=false
    declare -f mole_ascii_lowercase > /dev/null 2>&1 && has_ascii_lowercase=true
    local i
    for ((i = 0; i < total_items; i++)); do
        orig_indices[i]=$i
        view_indices[i]=$i
        local filter_target
        if [[ $has_filter_names == true && -n "${filter_names[i]:-}" ]]; then
            filter_target="${filter_names[i]}"
        else
            filter_target="${items[i]}"
        fi
        filter_targets[i]="$filter_target"
        local filter_target_lower
        # Runs once per item before the first draw; skip the per-item fork
        # when base.sh is loaded. Both produce the bytes LC_ALL=C tr does.
        if [[ $has_ascii_lowercase == true ]]; then
            mole_ascii_lowercase filter_target_lower "$filter_target"
        else
            filter_target_lower=$(printf "%s" "$filter_target" | LC_ALL=C tr '[:upper:]' '[:lower:]')
        fi
        filter_targets_lower[i]="$filter_target_lower"
    done

    # A row that wraps throws off the cursor addressing. Callers whose rows have
    # no layout of their own ask for a cut, made after the search targets above
    # took the whole text.
    if [[ "${_MOLE_MENU_CUT_ROWS:-false}" == true ]]; then
        local window_width
        window_width=$(mole_window_columns)
        if [[ -n "$window_width" ]]; then
            # The cursor and checkbox take 4 columns.
            local room=$((window_width - 4)) row_width keyed="" row full at
            for ((i = 0; i < total_items; i++)); do
                _mole_get_display_width_into row_width "${items[i]}"
                ((row_width > room)) || continue
                row=$(truncate_middle_by_display_width "${items[i]}" "$room")
                keyed+="$row"$'\t'"${items[i]}"$'\t'"$i"$'\n'
                items[i]="$row"
            done
            # Two paths must not be left reading as the same row. Sorted, the
            # closest twin of a row is its neighbor; a blank line ends the list.
            local last_row="" last_full="" last_at="" before="" after
            while IFS=$'\t' read -r row full at; do
                # A tab in a row shifts the fields, and an array index is
                # evaluated as arithmetic.
                [[ "$at" != *[!0-9]* ]] || continue
                after=""
                [[ "$row" != "$last_row" ]] || after="$full"
                [[ -z "$before$after" ]] || items[last_at]=$(mole_recut_menu_row "$room" "$last_full" "$before" "$after")
                before="${after:+$last_full}"
                last_row="$row" last_full="$full" last_at="$at"
            done <<< "$(printf '%s' "$keyed" | LC_ALL=C sort)"$'\n'
        fi
    fi

    local -a selected=()
    local selected_count=0 # Cache selection count to avoid O(n) loops on every draw

    # Initialize selection array
    for ((i = 0; i < total_items; i++)); do
        selected[i]=false
    done

    if [[ -n "${MOLE_PRESELECTED_INDICES:-}" ]]; then
        local cleaned_preselect="${MOLE_PRESELECTED_INDICES//[[:space:]]/}"
        local -a initial_indices=()
        IFS=',' read -ra initial_indices <<< "$cleaned_preselect"
        for idx in "${initial_indices[@]}"; do
            if [[ "$idx" =~ ^[0-9]+$ && $idx -ge 0 && $idx -lt $total_items ]]; then
                # Only count if not already selected (handles duplicates)
                if [[ ${selected[idx]} != true ]]; then
                    selected[idx]=true
                    selected_count=$((selected_count + 1))
                fi
            fi
        done
    fi

    # Preserve original TTY settings so we can restore them reliably
    local original_stty=""
    if [[ -t 0 ]] && command -v stty > /dev/null 2>&1; then
        original_stty=$(stty -g 2> /dev/null || echo "")
    fi

    restore_terminal() {
        show_cursor
        if [[ -n "${original_stty-}" ]]; then
            stty "${original_stty}" 2> /dev/null || stty sane 2> /dev/null || stty echo icanon 2> /dev/null || true
        else
            stty sane 2> /dev/null || stty echo icanon 2> /dev/null || true
        fi
        if [[ "${external_alt_screen:-false}" == false ]]; then
            leave_alt_screen
        fi
    }

    # Save the caller's EXIT/INT/TERM traps before overriding them. Restoring
    # rather than clearing on exit keeps an outer handler alive, e.g.
    # bin/uninstall.sh arms `trap cleanup EXIT` whose only job is writing the
    # session-end operation log; a bare `trap - EXIT` here dropped it silently.
    local _menu_saved_exit _menu_saved_int _menu_saved_term
    _menu_saved_exit=$(trap -p EXIT)
    _menu_saved_int=$(trap -p INT)
    _menu_saved_term=$(trap -p TERM)
    # Uses :- defaults: _pm_cleanup() is the EXIT trap and may fire once more at
    # shell exit after this function has returned and the saved-trap locals
    # are gone. Degrading to `trap -` then is harmless (the caller's trap was
    # already restored on the normal-exit path below).
    # shellcheck disable=SC2329
    _menu_restore_traps() {
        if [[ -n "${_menu_saved_exit:-}" ]]; then eval "${_menu_saved_exit}"; else trap - EXIT; fi
        if [[ -n "${_menu_saved_int:-}" ]]; then eval "${_menu_saved_int}"; else trap - INT; fi
        if [[ -n "${_menu_saved_term:-}" ]]; then eval "${_menu_saved_term}"; else trap - TERM; fi
    }

    # Cleanup function
    _pm_cleanup() {
        _menu_restore_traps
        unset MOLE_READ_KEY_FORCE_CHAR
        export MOLE_MENU_SORT_MODE="${sort_mode:-name}"
        export MOLE_MENU_SORT_REVERSE="${sort_reverse:-false}"
        restore_terminal
    }

    # Interrupt handler
    # shellcheck disable=SC2329
    _pm_handle_interrupt() {
        _pm_cleanup
        exit 130 # Standard exit code for Ctrl+C
    }

    trap _pm_cleanup EXIT
    trap _pm_handle_interrupt INT TERM

    # Setup terminal - preserve interrupt character
    stty -echo -icanon intr ^C 2> /dev/null || true
    if [[ $external_alt_screen == false ]]; then
        enter_alt_screen
        # Clear screen once on entry to alt screen
        printf "\033[2J\033[H" >&2
    else
        printf "\033[H" >&2
    fi
    hide_cursor

    # render_controls uses only GRAY and NC around ASCII and single-cell
    # arrows. Count the arrows as characters even when the caller sets LC_ALL=C.
    _control_width_into() {
        local stripped="$2"
        local LC_ALL=en_US.UTF-8
        if [[ -n "$GRAY" ]]; then
            stripped="${stripped//"$GRAY"/}"
            stripped="${stripped//"$NC"/}"
        fi
        printf -v "$1" '%d' "${#stripped}"
    }

    # Print footer lines wrapping only at separators
    _print_wrapped_controls() {
        local cols sep="$2"
        cols="${1:-$(mole_menu_columns)}"
        shift 2
        local -a segs=("$@")

        local line="" s candidate
        local clear_line=$'\r\033[2K'
        for s in "${segs[@]}"; do
            if [[ -z "$line" ]]; then
                candidate="$s"
            else
                candidate="$line${sep}${s}"
            fi
            local candidate_len
            _control_width_into candidate_len "$candidate"
            if [[ -n "$line" ]] && ((candidate_len > cols)); then
                printf "%s%s\n" "$clear_line" "$line" >&2
                line="$s"
            else
                line="$candidate"
            fi
        done
        printf "%s%s\n" "$clear_line" "$line" >&2
    }

    local sort_cache_key=""
    local -a sorted_indices_cache=()
    local filter_cache_key=""
    local filter_cache_text_lower=""
    local -a filter_cache_indices=()

    ensure_sorted_indices() {
        local requested_key="${sort_mode}:${sort_reverse}:${has_epoch_metadata}:${has_size_metadata}"
        if [[ "$requested_key" == "$sort_cache_key" && ${#sorted_indices_cache[@]} -gt 0 ]]; then
            return
        fi

        if [[ "$has_sort_controls" == "false" ]]; then
            sorted_indices_cache=("${orig_indices[@]}")
            sort_cache_key="$requested_key"
            return
        fi

        # Build sort key once; filtering should reuse this cached order.
        local sort_key
        if [[ "$sort_mode" == "date" ]]; then
            # Date: ascending by default (oldest first)
            sort_key="-k1,1n"
            [[ "$sort_reverse" == "true" ]] && sort_key="-k1,1nr"
        elif [[ "$sort_mode" == "size" ]]; then
            # Size: descending by default (largest first)
            sort_key="-k1,1nr"
            [[ "$sort_reverse" == "true" ]] && sort_key="-k1,1n"
        else
            # Name: ascending by default (A to Z)
            sort_key="-k1,1f"
            [[ "$sort_reverse" == "true" ]] && sort_key="-k1,1fr"
        fi

        local tmpfile
        tmpfile=$(mktemp 2> /dev/null) || tmpfile=""
        if [[ -n "$tmpfile" ]]; then
            local k id
            for id in "${orig_indices[@]}"; do
                case "$sort_mode" in
                    date) k="${epochs[id]:-0}" ;;
                    size) k="${sizekb[id]:-0}" ;;
                    name | *)
                        # Full names, not the truncated, padded display row.
                        k="${filter_targets_lower[id]}"
                        k="${k//$'\t'/ }"
                        # A leading U+200E (WhatsApp) would sort after Z.
                        mole_strip_invisible_marks k "$k"
                        ;;
                esac
                printf "%s\t%s\n" "$k" "$id" >> "$tmpfile"
            done

            sorted_indices_cache=()
            while IFS=$'\t' read -r _key _id; do
                [[ -z "$_id" ]] && continue
                sorted_indices_cache+=("$_id")
            done < <(LC_ALL=C sort -t $'\t' $sort_key -k2,2n -- "$tmpfile" 2> /dev/null)

            rm -f "$tmpfile"
        else
            sorted_indices_cache=("${orig_indices[@]}")
        fi
        sort_cache_key="$requested_key"
    }

    # A folder can keep an accented or Korean character as two code points while
    # the keyboard sends one. Only a non-ASCII search pays for this, once. Line
    # by line, so a name that is not UTF-8 keeps its bytes and spoils no other.
    # If perl fails or returns another number of lines, the stored names stay
    # for this menu, so a narrowed list never changes the names it is read by.
    compose_filter_targets() {
        [[ ${#filter_targets_composed[@]} -eq 0 ]] || return 0
        local text name lower
        local -a names=()
        if text=$(printf '%s\n' "${filter_targets[@]}" | /usr/bin/perl -C0 -MUnicode::Normalize=NFC \
            -pe 'if (utf8::decode(my $n = $_)) { $_ = NFC($n); utf8::encode($_) }' 2> /dev/null); then
            while IFS= read -r name; do
                mole_ascii_lowercase lower "$name"
                names+=("$lower")
            done <<< "$text"
        fi
        [[ ${#names[@]} -eq $total_items ]] || names=("${filter_targets_lower[@]}")
        filter_targets_composed=("${names[@]}")
    }

    # Rebuild the view_indices applying filter over cached sort order
    rebuild_view() {
        ensure_sorted_indices

        if [[ -n "$filter_text_lower" ]]; then
            local composed=false
            if [[ "$filter_text_lower" == *[![:ascii:]]* ]]; then
                composed=true
                compose_filter_targets
            fi
            # A list narrowed without the composed names cannot seed a search
            # that reads them.
            local -a source_indices=()
            if [[ "$filter_cache_key" == "$sort_cache_key" &&
                "$filter_text_lower" == "$filter_cache_text_lower"* &&
                ($composed == false || "$filter_cache_text_lower" == *[![:ascii:]]*) &&
                ${#filter_cache_indices[@]} -gt 0 ]]; then
                source_indices=("${filter_cache_indices[@]}")
            else
                if [[ ${#sorted_indices_cache[@]} -gt 0 ]]; then
                    source_indices=("${sorted_indices_cache[@]}")
                else
                    source_indices=()
                fi
            fi

            # Every word must appear, in any order and read literally. Extending
            # the text only narrows this, so the prefix cache above stays valid.
            local -a filter_words=()
            IFS=$' \t' read -r -a filter_words <<< "$filter_text_lower"
            view_indices=()
            local id word matched haystack
            for id in "${source_indices[@]}"; do
                matched=true
                haystack="${filter_targets_lower[id]:-}"
                [[ $composed == false ]] || haystack+=$'\n'"${filter_targets_composed[id]:-}"
                for word in "${filter_words[@]+"${filter_words[@]}"}"; do
                    if [[ "$haystack" != *"$word"* ]]; then
                        matched=false
                        break
                    fi
                done
                if [[ "$matched" == "true" ]]; then
                    view_indices+=("$id")
                fi
            done

            filter_cache_key="$sort_cache_key"
            filter_cache_text_lower="$filter_text_lower"
            if [[ ${#view_indices[@]} -gt 0 ]]; then
                filter_cache_indices=("${view_indices[@]}")
            else
                filter_cache_indices=()
            fi
        else
            if [[ ${#sorted_indices_cache[@]} -gt 0 ]]; then
                view_indices=("${sorted_indices_cache[@]}")
            else
                view_indices=()
            fi
            filter_cache_key="$sort_cache_key"
            filter_cache_text_lower=""
            if [[ ${#view_indices[@]} -gt 0 ]]; then
                filter_cache_indices=("${view_indices[@]}")
            else
                filter_cache_indices=()
            fi
        fi

        # Clamp cursor into visible range
        local visible_count=${#view_indices[@]}
        local max_top
        if [[ $visible_count -gt $items_per_page ]]; then
            max_top=$((visible_count - items_per_page))
        else
            max_top=0
        fi
        [[ $top_index -gt $max_top ]] && top_index=$max_top
        local current_visible=$((visible_count - top_index))
        [[ $current_visible -gt $items_per_page ]] && current_visible=$items_per_page
        if [[ $cursor_pos -ge $current_visible ]]; then
            cursor_pos=$((current_visible > 0 ? current_visible - 1 : 0))
        fi
        [[ $cursor_pos -lt 0 ]] && cursor_pos=0
    }

    # Initial view (default sort)
    rebuild_view

    render_item() {
        # $1: visible row index (0..items_per_page-1 in current window)
        # $2: is_current flag
        local vrow=$1 is_current=$2
        local idx=$((top_index + vrow))
        local real="${view_indices[idx]:--1}"
        [[ $real -lt 0 ]] && return
        local checkbox="$ICON_EMPTY"
        [[ ${selected[real]} == true ]] && checkbox="$ICON_SOLID"

        if [[ $is_current == true ]]; then
            printf "\r\033[2K${CYAN}${ICON_ARROW} %s %s${NC}\n" "$checkbox" "${items[real]}" >&2
        else
            printf "\r\033[2K  %s %s\n" "$checkbox" "${items[real]}" >&2
        fi
    }

    draw_header() {
        printf "\033[1;1H" >&2
        if [[ -n "$filter_text" ]]; then
            local marker=""
            [[ -n "${MOLE_READ_KEY_FORCE_CHAR:-}" ]] && marker="_"
            local visible_count=${#view_indices[@]}
            local page_current=$((top_index / items_per_page + 1))
            local page_total=$(((visible_count + items_per_page - 1) / items_per_page))
            local cols
            cols="${1:-$(mole_menu_columns)}"
            local base_counts="(${visible_count}/$total_items; $selected_count selected"
            local page_frag=""
            if ((page_total > 1)); then
                page_frag=" | $page_current/$page_total page)"
            else
                page_frag=")"
            fi
            # Reserve room for "/ Search: " (10), two spaces (2) and at least "..." (3).
            if ((10 + 2 + 3 + ${#base_counts} + ${#page_frag} <= cols)); then
                local counts="${base_counts}${page_frag}"
            else
                local counts="${base_counts})"
            fi
            local query_width=$((cols - ${#counts} - ${#marker} - 12))
            ((query_width < 1)) && query_width=1
            # Keep the newest characters of a long query visible while typing.
            local query_display="$filter_text" query_len
            _mole_get_display_width_into query_len "$query_display"
            if ((query_len > query_width)); then
                # Count back from the end, once, keeping what fits beside the
                # "...". In characters, not bytes, under the callers' LC_ALL=C.
                local LC_ALL=en_US.UTF-8
                local start=${#query_display} used=0 char_width
                while ((start > 0)); do
                    _mole_get_display_width_into char_width "${query_display:start-1:1}"
                    # VS16 alone has no width but widens the character before it.
                    [[ "${query_display:start-1:1}" != $'\xef\xb8\x8f' ]] || char_width=1
                    ((used + char_width + 3 <= query_width)) || break
                    used=$((used + char_width))
                    start=$((start - 1))
                done
                query_display="...${query_display:start}"
            fi
            printf "\r\033[2K${YELLOW}/ Search: %s%s${NC}  ${GRAY}%s${NC}\n" "$query_display" "$marker" "$counts" >&2
        elif [[ -n "${MOLE_READ_KEY_FORCE_CHAR:-}" ]]; then
            printf '%b' "\r\033[2K${YELLOW}/ Search: _ ${NC}${GRAY}(type to search)${NC}\n" >&2
        else
            local visible_count=${#view_indices[@]}
            local page_current=$((top_index / items_per_page + 1))
            local page_total=$(((visible_count + items_per_page - 1) / items_per_page))
            local cols
            cols="${1:-$(mole_menu_columns)}"
            local counts="${selected_count}/${total_items} selected"
            local page_frag=""
            if ((page_total > 1)); then
                page_frag=" | ${page_current}/${page_total} page"
            fi
            local base_len
            _mole_get_display_width_into base_len "${title}  ${counts}"
            if ((base_len + ${#page_frag} <= cols)); then
                printf "\r\033[2K${PURPLE_BOLD}%s${NC}  ${GRAY}%s%s${NC}\n" "${title}" "$counts" "$page_frag" >&2
            else
                printf "\r\033[2K${PURPLE_BOLD}%s${NC}  ${GRAY}%s${NC}\n" "${title}" "$counts" >&2
            fi
        fi
    }

    # read_key hands over one byte, so a non-ASCII character waits in
    # filter_pending until all of it is in. Sets filter_char to the finished
    # character, or to nothing for invalid sequences and C1 controls.
    take_filter_byte() {
        local LC_ALL=C code lead second need=2
        filter_char=""
        if [[ "$1" == [[:print:]] ]]; then
            filter_pending=""
            filter_char="$1"
            return 0
        fi
        # Bash 3.2 reports bytes above 127 as negative numbers.
        printf -v code '%d' "'$1"
        code=$((code & 255))
        if ((code >= 0xC0)); then
            filter_pending="$1"
            return 0
        fi
        if ((code < 0x80)) || [[ -z "$filter_pending" ]]; then
            filter_pending=""
            return 0
        fi
        filter_pending+="$1"
        printf -v lead '%d' "'$filter_pending"
        lead=$((lead & 255))
        ((lead < 0xE0)) || need=3
        ((lead < 0xF0)) || need=4
        ((${#filter_pending} >= need)) || return 0
        # The second byte's range rules out overlong forms, surrogates, code
        # points past U+10FFFF and, after C2, the C1 controls.
        printf -v second '%d' "'${filter_pending:1:1}"
        second=$((second & 255))
        if ((lead >= 0xC2 && lead <= 0xF4)) &&
            ((second >= (lead == 0xC2 || lead == 0xE0 ? 0xA0 : lead == 0xF0 ? 0x90 : 0x80))) &&
            ((second <= (lead == 0xED ? 0x9F : lead == 0xF4 ? 0x8F : 0xBF))); then
            filter_char="$filter_pending"
        fi
        filter_pending=""
    }

    # Drop the last character of the variable named $1: its continuation bytes
    # and then its first byte.
    drop_last_char() {
        local LC_ALL=C _value="${!1}" _code
        while [[ -n "$_value" ]]; do
            printf -v _code '%d' "'${_value:${#_value}-1}"
            _value="${_value%?}"
            (((_code & 0xC0) == 0x80)) || break
        done
        printf -v "$1" '%s' "$_value"
    }

    # Handle filter character input (reduces code duplication)
    # Returns 0 if character was handled, 1 if not in filter mode
    handle_filter_char() {
        if [[ -z "${MOLE_READ_KEY_FORCE_CHAR:-}" ]]; then
            return 1
        fi
        take_filter_byte "$1"
        local char="$filter_char"
        if [[ -n "$char" ]]; then
            local char_lower
            char_lower=$(printf "%s" "$char" | LC_ALL=C tr '[:upper:]' '[:lower:]')
            filter_text+="$char"
            filter_text_lower+="$char_lower"
            rebuild_view
            cursor_pos=0
            top_index=0
            need_full_redraw=true
        fi
        return 0
    }

    render_controls() {
        # Build sort status
        local sort_label=""
        case "$sort_mode" in
            date) sort_label="Date" ;;
            name) sort_label="Name" ;;
            size) sort_label="Size" ;;
        esac
        local sort_status="${sort_label}"

        # Keep core actions visible; secondary hints yield when space is tight.
        local sep=" ${GRAY}|${NC} "

        # Common menu items
        local nav="${GRAY}${ICON_NAV_UP}${ICON_NAV_DOWN}${NC}"
        local page_ctrl="${GRAY}h/l Page${NC}"
        local space_select="${GRAY}Space Select${NC}"
        local select_all="${GRAY}A All${NC}"
        local enter="${GRAY}Enter Save${NC}"
        local cancel_label="${GRAY}Q Cancel${NC}"

        local reverse_arrow="↑"
        [[ "$sort_reverse" == "true" ]] && reverse_arrow="↓"
        if [[ "$sort_mode" == "name" ]]; then
            reverse_arrow="A-Z"
            [[ "$sort_reverse" == "true" ]] && reverse_arrow="Z-A"
        fi

        local sort_ctrl="${GRAY}S ${sort_status}${NC}"
        local order_ctrl="${GRAY}O ${reverse_arrow}${NC}"
        local filter_ctrl="${GRAY}/ Search${NC}"

        local term_width
        term_width="${1:-$(mole_menu_columns)}"
        local -a controls=() optional_controls=()
        if [[ -n "${MOLE_READ_KEY_FORCE_CHAR:-}" ]]; then
            local -a _segs_filter=("${GRAY}Enter Apply${NC}" "${GRAY}Backspace${NC}" "${GRAY}Ctrl+U Clear${NC}" "${GRAY}Esc Clear${NC}")
            controls=("${_segs_filter[@]}")
            optional_controls=("${GRAY}Ctrl+U Clear${NC}" "${GRAY}Backspace${NC}")
        else
            local -a _segs=("$nav" "$space_select")
            [[ "$select_all_enabled" == true ]] && _segs+=("$select_all")
            _segs+=("$enter")
            # Q clears an applied search like Esc, so it only cancels without one.
            [[ -z "$filter_text" ]] && _segs+=("$cancel_label")
            local -a _segs_browse=("$filter_ctrl")
            if [[ "$has_sort_controls" == true ]]; then
                _segs_browse=("$sort_ctrl" "$order_ctrl" "$filter_ctrl")
            fi
            [[ -n "$filter_text" ]] && _segs_browse+=("${GRAY}Esc Clear${NC}")
            _segs_browse+=("$page_ctrl")
            controls=("${_segs[@]}" "${_segs_browse[@]}")
            optional_controls=("$page_ctrl" "$nav" "$order_ctrl" "$select_all" "$sort_ctrl" "$filter_ctrl")
        fi

        # Drop only hint text, in priority order. The key handlers stay active.
        local optional joined control joined_len
        local -a kept=()
        for optional in "${optional_controls[@]}"; do
            joined=""
            for control in "${controls[@]}"; do
                joined+="${joined:+$sep}$control"
            done
            _control_width_into joined_len "$joined"
            ((joined_len > term_width)) || break
            kept=()
            for control in "${controls[@]}"; do
                [[ "$control" == "$optional" ]] || kept+=("$control")
            done
            controls=("${kept[@]}")
        done
        _print_wrapped_controls "${1:-}" "$sep" "${controls[@]}"
    }

    # Draw the complete menu
    draw_menu() {
        local controls control_line control_rows=0
        # Share a successful size read for this redraw only. With redirected
        # input the captured controls and the header can see different terminals.
        local frame_cols="" frame_rows="" size
        if [[ -t 0 ]] && size=$(stty size 2> /dev/null < /dev/tty); then
            IFS=$' \t' read -r frame_rows frame_cols _ <<< "$size"
            [[ "$frame_rows" =~ ^[1-9][0-9]{0,4}$ ]] || frame_rows=""
            frame_cols=$(mole_menu_columns 0 "$frame_cols")
        fi
        controls=$(render_controls "$frame_cols" 2>&1)
        while IFS= read -r control_line; do
            control_rows=$((control_rows + 1))
        done <<< "$controls"
        items_per_page=$(_pm_calculate_items_per_page "$control_rows" "$frame_rows")
        local clear_line=$'\r\033[2K'

        printf "\033[H" >&2

        draw_header "$frame_cols"

        # Visible slice
        local visible_total=${#view_indices[@]}
        local visible_count=$((visible_total - top_index))
        [[ $visible_count -gt $items_per_page ]] && visible_count=$items_per_page
        [[ $visible_count -le 0 ]] && visible_count=1
        if [[ $cursor_pos -ge $visible_count ]]; then
            cursor_pos=$((visible_count - 1))
            [[ $cursor_pos -lt 0 ]] && cursor_pos=0
        fi

        printf '%b' "${clear_line}\n" >&2

        # Items for current window
        local start_idx=$top_index
        local end_idx=$((top_index + items_per_page - 1))
        [[ $end_idx -ge $visible_total ]] && end_idx=$((visible_total - 1))

        for ((i = start_idx; i <= end_idx; i++)); do
            [[ $i -lt 0 ]] && continue
            local is_current=false
            [[ $((i - start_idx)) -eq $cursor_pos ]] && is_current=true
            render_item $((i - start_idx)) $is_current
        done

        # Fill empty slots to clear previous content
        local items_shown=$((end_idx - start_idx + 1))
        [[ $items_shown -lt 0 ]] && items_shown=0
        if [[ $visible_total -eq 0 ]]; then
            printf '%b' "${clear_line}No matches\n" >&2
            items_shown=1
        fi
        for ((i = items_shown; i < items_per_page; i++)); do
            printf '%b' "${clear_line}\n" >&2
        done

        printf '%b' "${clear_line}\n" >&2

        printf '%s\n' "$controls" >&2
        printf '%b' "${clear_line}\033[J" >&2
    }

    local need_full_redraw=true

    # Main interaction loop
    while true; do
        if [[ "$need_full_redraw" == "true" ]]; then
            draw_menu
            need_full_redraw=false
        fi

        local key
        # Idle ticks return to this shell once a second, so a TERM or HUP sent
        # to the menu process runs its trap instead of waiting for a keypress.
        if ! key=$(read_key 1); then
            continue
        fi
        if [[ "$ignore_initial_enter" == "true" || "$ignore_initial_enter" == "1" ]]; then
            ignore_initial_enter=false
            if [[ "$key" == "ENTER" ]]; then
                continue
            fi
        fi

        # Any other key, "/" included, ends a half-typed character.
        [[ "$key" == CHAR:[!/]* ]] || filter_pending=""

        case "$key" in
            "QUIT")
                if [[ -n "$filter_text" || -n "${MOLE_READ_KEY_FORCE_CHAR:-}" ]]; then
                    filter_text=""
                    filter_text_lower=""
                    unset MOLE_READ_KEY_FORCE_CHAR
                    rebuild_view
                    cursor_pos=0
                    top_index=0
                    need_full_redraw=true
                else
                    _MOLE_MENU_USER_QUIT=1
                    _pm_cleanup
                    return 1
                fi
                ;;
            "UP")
                if [[ ${#view_indices[@]} -eq 0 ]]; then
                    :
                elif [[ $cursor_pos -gt 0 ]]; then
                    local old_cursor=$cursor_pos
                    ((cursor_pos--))
                    local new_cursor=$cursor_pos

                    if [[ -n "$filter_text" || -n "${MOLE_READ_KEY_FORCE_CHAR:-}" ]]; then
                        draw_header
                    fi

                    local old_row=$((old_cursor + 3))
                    local new_row=$((new_cursor + 3))

                    printf "\033[%d;1H" "$old_row" >&2
                    render_item "$old_cursor" false
                    printf "\033[%d;1H" "$new_row" >&2
                    render_item "$new_cursor" true

                    printf "\033[%d;1H" "$((items_per_page + 4))" >&2

                    continue
                elif [[ $top_index -gt 0 ]]; then
                    ((top_index--))

                    if [[ -n "$filter_text" || -n "${MOLE_READ_KEY_FORCE_CHAR:-}" ]]; then
                        draw_header
                    fi

                    local start_idx=$top_index
                    local end_idx=$((top_index + items_per_page - 1))
                    local visible_total=${#view_indices[@]}
                    [[ $end_idx -ge $visible_total ]] && end_idx=$((visible_total - 1))

                    for ((i = start_idx; i <= end_idx; i++)); do
                        local row=$((i - start_idx + 3))
                        printf "\033[%d;1H" "$row" >&2
                        local is_current=false
                        [[ $((i - start_idx)) -eq $cursor_pos ]] && is_current=true
                        render_item $((i - start_idx)) $is_current
                    done

                    printf "\033[%d;1H" "$((items_per_page + 4))" >&2

                    continue
                fi
                ;;
            "DOWN")
                if [[ ${#view_indices[@]} -eq 0 ]]; then
                    :
                else
                    local absolute_index=$((top_index + cursor_pos))
                    local last_index=$((${#view_indices[@]} - 1))
                    if [[ $absolute_index -lt $last_index ]]; then
                        local visible_count=$((${#view_indices[@]} - top_index))
                        [[ $visible_count -gt $items_per_page ]] && visible_count=$items_per_page

                        if [[ $cursor_pos -lt $((visible_count - 1)) ]]; then
                            local old_cursor=$cursor_pos
                            cursor_pos=$((cursor_pos + 1))
                            local new_cursor=$cursor_pos

                            if [[ -n "$filter_text" || -n "${MOLE_READ_KEY_FORCE_CHAR:-}" ]]; then
                                draw_header
                            fi

                            local old_row=$((old_cursor + 3))
                            local new_row=$((new_cursor + 3))

                            printf "\033[%d;1H" "$old_row" >&2
                            render_item "$old_cursor" false
                            printf "\033[%d;1H" "$new_row" >&2
                            render_item "$new_cursor" true

                            printf "\033[%d;1H" "$((items_per_page + 4))" >&2

                            continue
                        elif [[ $((top_index + visible_count)) -lt ${#view_indices[@]} ]]; then
                            top_index=$((top_index + 1))
                            visible_count=$((${#view_indices[@]} - top_index))
                            [[ $visible_count -gt $items_per_page ]] && visible_count=$items_per_page
                            if [[ $cursor_pos -ge $visible_count ]]; then
                                cursor_pos=$((visible_count - 1))
                            fi

                            if [[ -n "$filter_text" || -n "${MOLE_READ_KEY_FORCE_CHAR:-}" ]]; then
                                draw_header
                            fi

                            local start_idx=$top_index
                            local end_idx=$((top_index + items_per_page - 1))
                            local visible_total=${#view_indices[@]}
                            [[ $end_idx -ge $visible_total ]] && end_idx=$((visible_total - 1))

                            for ((i = start_idx; i <= end_idx; i++)); do
                                local row=$((i - start_idx + 3))
                                printf "\033[%d;1H" "$row" >&2
                                local is_current=false
                                [[ $((i - start_idx)) -eq $cursor_pos ]] && is_current=true
                                render_item $((i - start_idx)) $is_current
                            done

                            printf "\033[%d;1H" "$((items_per_page + 4))" >&2

                            continue
                        fi
                    fi
                fi
                ;;
            "TOP")
                if [[ ${#view_indices[@]} -gt 0 ]]; then
                    cursor_pos=0
                    top_index=0
                    need_full_redraw=true
                fi
                ;;
            "BOTTOM")
                if [[ ${#view_indices[@]} -gt 0 ]]; then
                    local visible_total=${#view_indices[@]}
                    if [[ $visible_total -gt $items_per_page ]]; then
                        top_index=$((visible_total - items_per_page))
                        cursor_pos=$((items_per_page - 1))
                    else
                        top_index=0
                        cursor_pos=$((visible_total - 1))
                    fi
                    need_full_redraw=true
                fi
                ;;
            "LEFT")
                if [[ ${#view_indices[@]} -gt 0 ]]; then
                    if [[ $top_index -gt 0 ]]; then
                        top_index=$((top_index - items_per_page))
                        [[ $top_index -lt 0 ]] && top_index=0
                    fi
                    cursor_pos=0
                    need_full_redraw=true
                fi
                ;;
            "RIGHT")
                if [[ ${#view_indices[@]} -gt 0 ]]; then
                    local visible_total=${#view_indices[@]}
                    if [[ $((top_index + items_per_page)) -lt $visible_total ]]; then
                        top_index=$((top_index + items_per_page))
                        local _remaining=$((visible_total - top_index))
                        if [[ $_remaining -lt $items_per_page ]]; then
                            top_index=$((visible_total - items_per_page))
                            [[ $top_index -lt 0 ]] && top_index=0
                        fi
                    fi
                    cursor_pos=0
                    need_full_redraw=true
                fi
                ;;
            "SPACE")
                if handle_filter_char " "; then
                    continue
                fi
                local idx=$((top_index + cursor_pos))
                if [[ $idx -lt ${#view_indices[@]} ]]; then
                    local real="${view_indices[idx]}"
                    if [[ ${selected[real]} == true ]]; then
                        selected[real]=false
                        ((selected_count--))
                    else
                        selected[real]=true
                        selected_count=$((selected_count + 1))
                    fi

                    # Incremental update: only redraw header (for count) and current row
                    # Header is at row 1
                    draw_header

                    # Redraw current item row (+3: row 1=header, row 2=blank, row 3=first item)
                    local item_row=$((cursor_pos + 3))
                    printf "\033[%d;1H" "$item_row" >&2
                    render_item "$cursor_pos" true

                    # Move cursor to footer to avoid visual artifacts (items + header + 2 blanks)
                    printf "\033[%d;1H" "$((items_per_page + 4))" >&2

                    continue # Skip full redraw
                fi
                ;;
            "CHAR:s" | "CHAR:S")
                if handle_filter_char "${key#CHAR:}"; then
                    : # Handled as filter input
                elif [[ "$has_sort_controls" == "true" ]]; then
                    cycle_sort_mode
                    rebuild_view
                    need_full_redraw=true
                fi
                ;;
            "CHAR:j")
                if handle_filter_char "${key#CHAR:}"; then
                    : # Handled as filter input
                elif [[ ${#view_indices[@]} -gt 0 ]]; then
                    local absolute_index=$((top_index + cursor_pos))
                    local last_index=$((${#view_indices[@]} - 1))
                    if [[ $absolute_index -lt $last_index ]]; then
                        local visible_count=$((${#view_indices[@]} - top_index))
                        [[ $visible_count -gt $items_per_page ]] && visible_count=$items_per_page
                        if [[ $cursor_pos -lt $((visible_count - 1)) ]]; then
                            cursor_pos=$((cursor_pos + 1))
                        elif [[ $((top_index + visible_count)) -lt ${#view_indices[@]} ]]; then
                            top_index=$((top_index + 1))
                        fi
                        need_full_redraw=true
                    fi
                fi
                ;;
            "CHAR:k")
                if handle_filter_char "${key#CHAR:}"; then
                    : # Handled as filter input
                elif [[ ${#view_indices[@]} -gt 0 ]]; then
                    if [[ $cursor_pos -gt 0 ]]; then
                        ((cursor_pos--))
                        need_full_redraw=true
                    elif [[ $top_index -gt 0 ]]; then
                        ((top_index--))
                        need_full_redraw=true
                    fi
                fi
                ;;
            "CHAR:o" | "CHAR:O")
                if handle_filter_char "${key#CHAR:}"; then
                    : # Handled as filter input
                elif [[ "$has_sort_controls" == "true" ]]; then
                    if [[ "$sort_reverse" == "true" ]]; then
                        sort_reverse="false"
                    else
                        sort_reverse="true"
                    fi
                    rebuild_view
                    need_full_redraw=true
                fi
                ;;
            "CHAR:a" | "CHAR:A")
                if handle_filter_char "${key#CHAR:}"; then
                    : # Handled as filter input
                elif [[ "$select_all_enabled" == true && ${#view_indices[@]} -gt 0 ]]; then
                    # Toggle the rows on screen: select them all, or clear them
                    # when every visible row is already selected.
                    local _real _all_selected=true
                    for _real in "${view_indices[@]}"; do
                        if [[ ${selected[_real]} != true ]]; then
                            _all_selected=false
                            break
                        fi
                    done
                    for _real in "${view_indices[@]}"; do
                        if [[ $_all_selected == true ]]; then
                            selected[_real]=false
                            selected_count=$((selected_count - 1))
                        elif [[ ${selected[_real]} != true ]]; then
                            selected[_real]=true
                            selected_count=$((selected_count + 1))
                        fi
                    done
                    need_full_redraw=true
                fi
                ;;
            "CHAR:?")
                if ! handle_filter_char "?"; then
                    export MOLE_READ_KEY_FORCE_CHAR=1
                    need_full_redraw=true
                fi
                ;;
            "CHAR:/")
                if [[ -n "${MOLE_READ_KEY_FORCE_CHAR:-}" ]]; then
                    unset MOLE_READ_KEY_FORCE_CHAR
                else
                    export MOLE_READ_KEY_FORCE_CHAR=1
                fi
                need_full_redraw=true
                ;;
            "DELETE")
                if [[ -n "$filter_text" ]]; then
                    drop_last_char filter_text
                    drop_last_char filter_text_lower
                    if [[ -z "$filter_text" ]]; then
                        filter_text_lower=""
                    fi
                    rebuild_view
                    cursor_pos=0
                    top_index=0
                    need_full_redraw=true
                fi
                ;;
            "CLEAR_LINE")
                if [[ -n "$filter_text" ]]; then
                    filter_text=""
                    filter_text_lower=""
                    rebuild_view
                    cursor_pos=0
                    top_index=0
                    need_full_redraw=true
                fi
                ;;
            "CHAR:"*)
                handle_filter_char "${key#CHAR:}" || true
                ;;
            "ENTER")
                if [[ -n "${MOLE_READ_KEY_FORCE_CHAR:-}" ]]; then
                    unset MOLE_READ_KEY_FORCE_CHAR
                    need_full_redraw=true
                    continue
                fi
                # Enter must not submit selections the search hides. Clear the
                # search instead so every selection is on screen before saving.
                if [[ -n "$filter_text" && $selected_count -gt 0 ]]; then
                    local -a _in_view=()
                    local _v _hidden=false
                    for _v in ${view_indices[@]+"${view_indices[@]}"}; do
                        _in_view[_v]=1
                    done
                    for ((i = 0; i < total_items; i++)); do
                        if [[ ${selected[i]} == true && -z "${_in_view[i]:-}" ]]; then
                            _hidden=true
                            break
                        fi
                    done
                    if [[ "$_hidden" == true ]]; then
                        filter_text=""
                        filter_text_lower=""
                        rebuild_view
                        cursor_pos=0
                        top_index=0
                        need_full_redraw=true
                        continue
                    fi
                fi
                [[ ${#view_indices[@]} -eq 0 ]] && continue
                # Smart Enter behavior
                # 1. Check if any items are already selected
                local has_selection=false
                for ((i = 0; i < total_items; i++)); do
                    if [[ ${selected[i]} == true ]]; then
                        has_selection=true
                        break
                    fi
                done

                # 2. If nothing selected, auto-select current item
                if [[ $has_selection == false && "${_MOLE_MENU_KEEP_EMPTY:-false}" != true ]]; then
                    local idx=$((top_index + cursor_pos))
                    if [[ $idx -lt ${#view_indices[@]} ]]; then
                        local real="${view_indices[idx]}"
                        selected[real]=true
                        selected_count=$((selected_count + 1))
                    fi
                fi

                # 3. Confirm and exit with current selections
                local -a selected_indices=()
                for ((i = 0; i < total_items; i++)); do
                    if [[ ${selected[i]} == true ]]; then
                        selected_indices+=("$i")
                    fi
                done

                local final_result=""
                if [[ ${#selected_indices[@]} -gt 0 ]]; then
                    local IFS=','
                    final_result="${selected_indices[*]}"
                fi

                _menu_restore_traps
                MOLE_SELECTION_RESULT="$final_result"
                unset MOLE_READ_KEY_FORCE_CHAR
                export MOLE_MENU_SORT_MODE="${sort_mode:-name}"
                export MOLE_MENU_SORT_REVERSE="${sort_reverse:-false}"
                restore_terminal
                return 0
                ;;
        esac

        # Drain any accumulated input after processing (e.g., mouse wheel events)
        # This prevents buffered events from causing jumps, without blocking keyboard input.
        # Search typing is that keyboard input: a paste or fast typing arrives as
        # one queued burst, so draining there would keep only its first character.
        # Any other key still drains, so the unread tail of a partly decoded
        # escape sequence (Shift+Arrow, F5) never lands in the search term.
        case "$key" in
            CHAR:* | SPACE | DELETE)
                if [[ -z "${MOLE_READ_KEY_FORCE_CHAR:-}" ]]; then
                    drain_pending_input
                fi
                ;;
            *) drain_pending_input ;;
        esac
    done
}

# Export function for external use
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This is a library file. Source it from other scripts." >&2
    exit 1
fi
