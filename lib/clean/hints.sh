#!/bin/bash
# Hint notices used by `mo clean` (non-destructive guidance only).

set -euo pipefail

_mole_src="${BASH_SOURCE[0]}"
_mole_dir="${_mole_src%/*}"
[[ "$_mole_dir" == "$_mole_src" ]] && _mole_dir="."
mole_hints_dir="$(cd "$_mole_dir" && pwd)"
unset _mole_src _mole_dir
# shellcheck disable=SC1090
source "$mole_hints_dir/purge_shared.sh"

# shellcheck disable=SC2329
hint_get_path_size_kb_with_timeout() {
    local path="$1"
    local timeout_seconds="${2:-0.8}"
    local du_output="" du_status=0

    if du_output=$(run_with_timeout "$timeout_seconds" du -skP "$path" 2> /dev/null); then
        du_status=0
    else
        du_status=$?
    fi

    [[ $du_status -eq 0 ]] || return 1

    local size_kb="${du_output%%$'\n'*}"
    size_kb="${size_kb%%[[:space:]]*}"

    [[ "$size_kb" =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$size_kb"
}

# shellcheck disable=SC2329
hint_find_local_dirs() {
    local timeout_seconds="$1" skip_dataless="$2" print_arg="$3"
    shift 3

    local -a prune=()
    if [[ "$skip_dataless" == true ]]; then
        prune=(-type d -flags +dataless -prune -o)
    fi
    run_with_timeout "$timeout_seconds" "$FIND_BSD" "$@" ${prune[@]+"${prune[@]}"} \
        -type d "$print_arg" < /dev/null 2> /dev/null
}

# Follow a configured root or artifact symlink just as [[ -d ]] does.
# shellcheck disable=SC2329
hint_is_local_dir() {
    local path="$1" timeout_seconds="$2" skip_dataless="$3"
    local found
    found=$(hint_find_local_dirs "$timeout_seconds" "$skip_dataless" -print -H -f "$path" -- -maxdepth 0) || return $?
    [[ -n "$found" ]]
}

# Scan direct child directories without letting GLOBIGNORE hide non-artifact
# folders. Restoring a nonempty GLOBIGNORE enables dotglob in Bash, so the
# wrapper below restores glob options outside this variable scope (#2583).
_hint_dir_has_non_artifact_child_scan() {
    local dir="$1"
    # Fall back to the full nested scan if GLOBIGNORE cannot be localized.
    local GLOBIGNORE="" || return 0
    shopt -s nullglob
    shopt -u failglob
    shopt -u dotglob

    local child name
    for child in "$dir"/*/; do
        [[ -d "$child" ]] || continue
        name="${child%/}"
        name="${name##*/}"
        case "$name" in
            .* | node_modules | target | build | dist | DerivedData | Pods) continue ;;
            *) return 0 ;;
        esac
    done
    return 1
}

# Fast local precheck so projects that only hold build artifacts or dotfiles skip
# spawning a per-project mktemp + find + rm subprocess pass.
_hint_dir_has_non_artifact_child() {
    local had_dotglob=false had_nullglob=false had_failglob=false rc=0
    if shopt -q dotglob; then had_dotglob=true; fi
    if shopt -q nullglob; then had_nullglob=true; fi
    if shopt -q failglob; then had_failglob=true; fi
    _hint_dir_has_non_artifact_child_scan "$1" || rc=$?
    if [[ "$had_dotglob" == true ]]; then shopt -s dotglob; else shopt -u dotglob; fi
    if [[ "$had_nullglob" == true ]]; then shopt -s nullglob; else shopt -u nullglob; fi
    if [[ "$had_failglob" == true ]]; then shopt -s failglob; else shopt -u failglob; fi
    return "$rc"
}

# shellcheck disable=SC2329
hint_collect_child_dirs_with_timeout() {
    local parent="$1"
    local output_file="$2"
    local timeout_seconds="${3:-1}"
    local skip_dataless="${4:-false}"

    # Keep online-only children out of the list before the caller checks paths
    # inside them. Skip a listing that stalls on a cloud or network root.
    hint_find_local_dirs "$timeout_seconds" "$skip_dataless" -print0 "$parent" -mindepth 1 -maxdepth 1 > "$output_file"
}

# Parse LaunchAgent plist in a single plutil XML1 pass and populate:
#   _HINT_PLIST_PROGRAM, _HINT_PLIST_HAS_MACH (0/1), _HINT_PLIST_ASSOCIATED
# shellcheck disable=SC2329
_hint_parse_launch_agent_plist() {
    local plist="$1"
    _HINT_PLIST_PROGRAM=""
    _HINT_PLIST_HAS_MACH="0"
    _HINT_PLIST_ASSOCIATED=""

    local xml_out=""
    xml_out=$(plutil -convert xml1 -o - "$plist" 2> /dev/null) || return 1

    local parsed=""
    parsed=$(LC_ALL=C awk '
        function unescape(s) {
            gsub(/&lt;/, "<", s)
            gsub(/&gt;/, ">", s)
            gsub(/&quot;/, "\"", s)
            gsub(/&apos;/, "\x27", s)
            gsub(/&amp;/, "\\&", s)
            return s
        }
        function tag_text(line, tag,    open_tag, close_tag, start, rest, end_pos) {
            open_tag = "<" tag ">"
            close_tag = "</" tag ">"
            start = index(line, open_tag)
            if (start == 0) return ""
            rest = substr(line, start + length(open_tag))
            end_pos = index(rest, close_tag)
            if (end_pos == 0) return ""
            return substr(rest, 1, end_pos - 1)
        }
        BEGIN {
            dict_depth = 0
            array_depth = 0
            pending_key = ""
            prog = ""
            prog_arg0 = ""
            has_mach = 0
            assoc = ""
        }
        {
            line = $0
            sub(/^[ \t\r]+/, "", line)
            sub(/[ \t\r]+$/, "", line)
            if (line == "" || line ~ /^<\?/ || line ~ /^<!DOCTYPE/ || line ~ /^<\/?plist/) next

            if (line == "<dict>") {
                if (dict_depth == 1 && array_depth == 0 && pending_key == "MachServices") {
                    has_mach = 1
                    pending_key = ""
                } else if (dict_depth == 1 && array_depth == 1) {
                    pending_key = ""
                }
                dict_depth++
                next
            }
            if (line == "</dict>") {
                dict_depth--
                if (dict_depth == 1 && array_depth == 0) pending_key = ""
                next
            }
            if (line == "<dict/>") {
                if (dict_depth == 1 && array_depth == 0 && pending_key == "MachServices") {
                    has_mach = 1
                }
                if (dict_depth == 1 && array_depth <= 1) pending_key = ""
                next
            }
            if (line == "<array>") {
                if (dict_depth == 1 && array_depth == 0 && pending_key == "MachServices") {
                    has_mach = 1
                    pending_key = ""
                }
                array_depth++
                next
            }
            if (line == "</array>") {
                array_depth--
                if (dict_depth == 1 && array_depth == 0) pending_key = ""
                next
            }
            if (line == "<array/>") {
                if (dict_depth == 1 && array_depth == 0 && pending_key == "MachServices") {
                    has_mach = 1
                }
                if (dict_depth == 1 && array_depth <= 1) pending_key = ""
                next
            }

            if (dict_depth == 1 && array_depth == 0) {
                if (index(line, "<key>") == 1) {
                    pending_key = unescape(tag_text(line, "key"))
                    if (pending_key == "MachServices") {
                        has_mach = 1
                    }
                    next
                }
                if (pending_key != "") {
                    if (index(line, "<string>") == 1) {
                        val = unescape(tag_text(line, "string"))
                        if (pending_key == "Program" && prog == "") {
                            prog = val
                        } else if (pending_key == "AssociatedBundleIdentifiers" && assoc == "") {
                            assoc = val
                        }
                    }
                    pending_key = ""
                }
                next
            }

            if (dict_depth == 1 && array_depth == 1 && pending_key != "") {
                if (index(line, "<string>") == 1) {
                    val = unescape(tag_text(line, "string"))
                    if (pending_key == "ProgramArguments" && prog_arg0 == "") {
                        prog_arg0 = val
                    } else if (pending_key == "AssociatedBundleIdentifiers" && assoc == "") {
                        assoc = val
                    }
                }
                pending_key = ""
            }
        }
        END {
            if (prog == "") prog = prog_arg0
            printf "%s\034%d\034%s\n", prog, has_mach, assoc
        }
    ' <<< "$xml_out") || return 1

    local sep=$'\034'
    _HINT_PLIST_PROGRAM="${parsed%%"$sep"*}"
    local rest="${parsed#*"$sep"}"
    _HINT_PLIST_HAS_MACH="${rest%%"$sep"*}"
    _HINT_PLIST_ASSOCIATED="${rest#*"$sep"}"
    return 0
}

_hint_extract_launch_agent_field() {
    local plist="$1" field="$2"
    if _hint_parse_launch_agent_plist "$plist"; then
        if [[ "$field" == "associated" ]]; then
            printf '%s\n' "$_HINT_PLIST_ASSOCIATED"
        else
            printf '%s\n' "$_HINT_PLIST_PROGRAM"
        fi
        return 0
    fi
    printf '\n'
}

# shellcheck disable=SC2329
hint_extract_launch_agent_program_path() {
    _hint_extract_launch_agent_field "$1" program
}

# shellcheck disable=SC2329
hint_launch_agent_has_mach_services() {
    local plist="$1"
    if _hint_parse_launch_agent_plist "$plist"; then
        [[ "$_HINT_PLIST_HAS_MACH" == "1" ]]
        return $?
    fi
    return 1
}

# shellcheck disable=SC2329
hint_extract_launch_agent_associated_bundle() {
    _hint_extract_launch_agent_field "$1" associated
}

# shellcheck disable=SC2329
hint_is_app_scoped_launch_target() {
    local program="$1"

    case "$program" in
        /Applications/Setapp/*.app/* | \
            /Applications/*.app/* | \
            "$HOME"/Applications/*.app/* | \
            "$HOME"/Library/Application\ Support/*.app/* | \
            /Library/Input\ Methods/*.app/* | \
            /Library/PrivilegedHelperTools/*)
            return 0
            ;;
    esac

    return 1
}

# shellcheck disable=SC2329
hint_is_system_binary() {
    local program="$1"

    case "$program" in
        /bin/* | /sbin/* | /usr/bin/* | /usr/sbin/* | /usr/libexec/*)
            return 0
            ;;
    esac

    return 1
}

# shellcheck disable=SC2329
hint_launch_agent_bundle_exists() {
    local bundle_id="$1"

    [[ -z "$bundle_id" ]] && return 1

    # Delegate to the shared resolver so Spotlight misses (e.g. KeePassXC
    # installed via Homebrew) fall back to a direct /Applications scan. See #732.
    bundle_has_installed_app "$bundle_id"
}

# shellcheck disable=SC2329
record_project_artifact_hint() {
    local path="$1"

    PROJECT_ARTIFACT_HINT_COUNT=$((PROJECT_ARTIFACT_HINT_COUNT + 1))

    if [[ ${#PROJECT_ARTIFACT_HINT_EXAMPLES[@]} -lt 2 ]]; then
        PROJECT_ARTIFACT_HINT_EXAMPLES+=("$(mole_tilde_path "$path")")
    fi

    local sample_max=3
    if [[ $PROJECT_ARTIFACT_HINT_COUNT -gt $sample_max ]]; then
        PROJECT_ARTIFACT_HINT_ESTIMATE_PARTIAL=true
        return 0
    fi

    local timeout_seconds="0.8"
    local size_kb=""
    if size_kb=$(hint_get_path_size_kb_with_timeout "$path" "$timeout_seconds"); then
        if [[ "$size_kb" =~ ^[0-9]+$ ]]; then
            PROJECT_ARTIFACT_HINT_ESTIMATED_KB=$((PROJECT_ARTIFACT_HINT_ESTIMATED_KB + size_kb))
            PROJECT_ARTIFACT_HINT_ESTIMATE_SAMPLES=$((PROJECT_ARTIFACT_HINT_ESTIMATE_SAMPLES + 1))
        else
            PROJECT_ARTIFACT_HINT_ESTIMATE_PARTIAL=true
        fi
    else
        PROJECT_ARTIFACT_HINT_ESTIMATE_PARTIAL=true
    fi

    return 0
}

# shellcheck disable=SC2329
hint_record_project_dir_artifacts() {
    local directory="$1" skip_dataless="$2" scan_deadline="$3"
    shift 3
    local target_name candidate probe_rc

    for target_name in "$@"; do
        if [[ $SECONDS -ge $scan_deadline ]]; then
            PROJECT_ARTIFACT_HINT_TRUNCATED=true
            PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=true
            break
        fi
        candidate="$directory/$target_name"
        [[ -d "$candidate" ]] || continue
        if [[ "$skip_dataless" == true ]]; then
            # du would enter a dataless artifact even if its parent is local.
            probe_rc=0
            hint_is_local_dir "$candidate" 1 true || probe_rc=$?
            if mole_rc_timeout "$probe_rc"; then
                PROJECT_ARTIFACT_HINT_TRUNCATED=true
                PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=true
            fi
            [[ $probe_rc -eq 0 ]] || continue
        fi
        record_project_artifact_hint "$candidate"
    done
}

# Shallow, read-only reminder for build artifacts handled by `mo purge`.
# shellcheck disable=SC2329
probe_project_artifact_hints() {
    PROJECT_ARTIFACT_HINT_DETECTED=false
    PROJECT_ARTIFACT_HINT_COUNT=0
    PROJECT_ARTIFACT_HINT_TRUNCATED=false
    PROJECT_ARTIFACT_HINT_EXAMPLES=()
    PROJECT_ARTIFACT_HINT_ESTIMATED_KB=0
    PROJECT_ARTIFACT_HINT_ESTIMATE_SAMPLES=0
    PROJECT_ARTIFACT_HINT_ESTIMATE_PARTIAL=false
    PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=false

    local max_projects=200
    local max_projects_per_root=0
    local max_nested_per_project=120
    local max_matches=12
    local list_timeout_seconds=1

    # Wall-clock ceiling for the whole walk. Per-listing finds are already
    # capped at 1s, but with up to max_projects roots the cumulative scan can
    # stretch into minutes on busy machines and look hung (#1053). Checked
    # between iterations so the section degrades gracefully instead of stalling.
    local hint_budget_seconds="${MOLE_TIMEOUT_HINT_SCAN_SEC:-15}"
    [[ "$hint_budget_seconds" =~ ^[0-9]+$ ]] || hint_budget_seconds=15
    local scan_deadline=$((SECONDS + hint_budget_seconds))

    local -a target_names=()
    while IFS= read -r target_name; do
        [[ -n "$target_name" ]] && target_names+=("$target_name")
    done < <(mole_purge_quick_hint_target_names)

    local -a scan_roots=()
    local configured_roots=true
    while IFS= read -r path; do
        [[ -n "$path" ]] && scan_roots+=("$path")
    done < <(mole_purge_read_paths_config "$HOME/.config/mole/purge_paths" literal 2> /dev/null)
    if [[ ${#scan_roots[@]} -eq 0 ]]; then
        scan_roots=("${MOLE_PURGE_DEFAULT_SEARCH_PATHS[@]}")
        configured_roots=false
    fi

    # As in purge, keep scanning on macOS versions whose find lacks dataless.
    local skip_dataless=false
    if [[ $SECONDS -lt $scan_deadline ]] &&
        run_with_timeout "$list_timeout_seconds" "$FIND_BSD" / -maxdepth 0 -flags +dataless < /dev/null > /dev/null 2>&1; then
        skip_dataless=true
    fi

    # Fairness: avoid one very large root exhausting the entire scan budget.
    if [[ $max_projects_per_root -le 0 ]]; then
        max_projects_per_root=$(((max_projects + ${#scan_roots[@]} - 1) / ${#scan_roots[@]}))
        [[ $max_projects_per_root -lt 25 ]] && max_projects_per_root=25
    fi
    [[ $max_projects_per_root -gt $max_projects ]] && max_projects_per_root=$max_projects

    local scanned_projects=0
    local stop_scan=false
    local root project_dir nested_dir root_probe_rc
    local project_dirs_file nested_dirs_file

    for root in "${scan_roots[@]}"; do
        if [[ $SECONDS -ge $scan_deadline ]]; then
            PROJECT_ARTIFACT_HINT_TRUNCATED=true
            PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=true
            break
        fi
        if [[ "$configured_roots" == false ]] && mole_purge_agent_root_redirected "$root"; then
            continue
        fi
        root_probe_rc=0
        hint_is_local_dir "$root" "$list_timeout_seconds" "$skip_dataless" || root_probe_rc=$?
        if mole_rc_timeout "$root_probe_rc"; then
            PROJECT_ARTIFACT_HINT_TRUNCATED=true
            PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=true
        fi
        [[ $root_probe_rc -eq 0 ]] || continue
        if [[ "$configured_roots" == true ]]; then
            root=$(mole_purge_resolve_path_case "$root")
        else
            mole_path_in_home_sync_folder "$root" && continue
            root=$(mole_resolve_path_case_only "$root")
        fi
        # In-place spinner text swap per root: a multi-second walk with a
        # static label reads as a hang, a moving path reads as progress.
        start_section_spinner "Scanning projects · $(mole_tilde_path "$root")"
        local root_projects_scanned=0

        if mole_purge_is_project_root "$root"; then
            scanned_projects=$((scanned_projects + 1))
            root_projects_scanned=$((root_projects_scanned + 1))
            if [[ $scanned_projects -gt $max_projects ]]; then
                PROJECT_ARTIFACT_HINT_TRUNCATED=true
                stop_scan=true
                break
            fi

            hint_record_project_dir_artifacts "$root" "$skip_dataless" "$scan_deadline" "${target_names[@]}"
        fi
        [[ "$stop_scan" == "true" ]] && break

        if [[ $root_projects_scanned -ge $max_projects_per_root ]]; then
            PROJECT_ARTIFACT_HINT_TRUNCATED=true
            continue
        fi

        project_dirs_file=$(mktemp_file "project_artifact_dirs") || {
            PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=true
            PROJECT_ARTIFACT_HINT_TRUNCATED=true
            continue
        }
        if ! hint_collect_child_dirs_with_timeout "$root" "$project_dirs_file" "$list_timeout_seconds" "$skip_dataless"; then
            PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=true
            PROJECT_ARTIFACT_HINT_TRUNCATED=true
            rm -f "$project_dirs_file"
            continue
        fi

        while IFS= read -r -d '' project_dir; do
            if [[ $SECONDS -ge $scan_deadline ]]; then
                PROJECT_ARTIFACT_HINT_TRUNCATED=true
                PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=true
                stop_scan=true
                break
            fi
            [[ -d "$project_dir" ]] || continue

            local project_name="${project_dir%/}"
            project_name="${project_name##*/}"
            [[ "$project_name" == .* ]] && continue

            if [[ $root_projects_scanned -ge $max_projects_per_root ]]; then
                PROJECT_ARTIFACT_HINT_TRUNCATED=true
                break
            fi

            scanned_projects=$((scanned_projects + 1))
            root_projects_scanned=$((root_projects_scanned + 1))
            if [[ $scanned_projects -gt $max_projects ]]; then
                PROJECT_ARTIFACT_HINT_TRUNCATED=true
                stop_scan=true
                break
            fi

            hint_record_project_dir_artifacts "$project_dir" "$skip_dataless" "$scan_deadline" "${target_names[@]}"
            [[ "$stop_scan" == "true" ]] && break

            if [[ $SECONDS -ge $scan_deadline ]]; then
                PROJECT_ARTIFACT_HINT_TRUNCATED=true
                PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=true
                stop_scan=true
                break
            fi

            if [[ -r "$project_dir" && -x "$project_dir" ]] && ! _hint_dir_has_non_artifact_child "$project_dir"; then
                continue
            fi

            local nested_count=0
            nested_dirs_file=$(mktemp_file "project_artifact_nested") || {
                PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=true
                PROJECT_ARTIFACT_HINT_TRUNCATED=true
                continue
            }
            if ! hint_collect_child_dirs_with_timeout "$project_dir" "$nested_dirs_file" "$list_timeout_seconds" "$skip_dataless"; then
                PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=true
                PROJECT_ARTIFACT_HINT_TRUNCATED=true
                rm -f "$nested_dirs_file"
                continue
            fi

            while IFS= read -r -d '' nested_dir; do
                if [[ $SECONDS -ge $scan_deadline ]]; then
                    PROJECT_ARTIFACT_HINT_TRUNCATED=true
                    PROJECT_ARTIFACT_HINT_SCAN_SKIPPED=true
                    stop_scan=true
                    break
                fi
                [[ -d "$nested_dir" ]] || continue

                local nested_name="${nested_dir%/}"
                nested_name="${nested_name##*/}"
                [[ "$nested_name" == .* ]] && continue

                case "$nested_name" in
                    node_modules | target | build | dist | DerivedData | Pods)
                        continue
                        ;;
                esac

                nested_count=$((nested_count + 1))
                if [[ $nested_count -gt $max_nested_per_project ]]; then
                    break
                fi

                hint_record_project_dir_artifacts "$nested_dir" "$skip_dataless" "$scan_deadline" "${target_names[@]}"
            done < "$nested_dirs_file"
            rm -f "$nested_dirs_file"

            [[ "$stop_scan" == "true" ]] && break
        done < "$project_dirs_file"
        rm -f "$project_dirs_file"

        [[ "$stop_scan" == "true" ]] && break
    done

    if [[ $PROJECT_ARTIFACT_HINT_COUNT -gt 0 ]]; then
        PROJECT_ARTIFACT_HINT_DETECTED=true
    fi

    # Preserve a compact display hint if candidate count is large, but do not
    # stop scanning early solely because we exceeded this threshold.
    if [[ $PROJECT_ARTIFACT_HINT_COUNT -gt $max_matches ]]; then
        PROJECT_ARTIFACT_HINT_TRUNCATED=true
    fi

    return 0
}

# shellcheck disable=SC2329
show_project_artifact_hint_notice() {
    # The probe walks up to 200 project roots and du-samples candidates under
    # a 15s budget; without a loading state the section title just sits there
    # and the result row pops out of nowhere.
    start_section_spinner "Scanning project artifacts..."
    probe_project_artifact_hints
    stop_section_spinner

    if [[ "$PROJECT_ARTIFACT_HINT_DETECTED" != "true" ]]; then
        if [[ "${PROJECT_ARTIFACT_HINT_SCAN_SKIPPED:-false}" == "true" ]]; then
            note_activity
            echo -e "  ${YELLOW}${ICON_WARNING}${NC} Build artifacts · scan skipped · ${GRAY}mo purge${NC}"
        fi
        return 0
    fi

    local hint_count_label="$PROJECT_ARTIFACT_HINT_COUNT"
    [[ "$PROJECT_ARTIFACT_HINT_TRUNCATED" == "true" ]] && hint_count_label="${hint_count_label}+"

    local review_command="mo purge"
    if [[ $PROJECT_ARTIFACT_HINT_ESTIMATE_SAMPLES -gt 0 && $PROJECT_ARTIFACT_HINT_ESTIMATED_KB -eq 0 ]]; then
        review_command="mo purge --include-empty"
    fi

    # A fully measured estimate below the floor is not worth a row: four
    # directories holding 20KB read as "you have something to clean" and cost a
    # `mo purge` round trip to find out they do not. 200MB is where reclaiming
    # build output moves the number the user came for. A constant, not a knob,
    # because this repo counts a new env var as a new setting. A truncated,
    # partial or UNKNOWN measurement still prints: a sizing timeout has to stay
    # visible rather than be rounded down into silence. A measured ZERO is
    # exempt too, because that row is not about size at all: it points at empty
    # candidate directories and the `--include-empty` command that lists them
    # (#869).
    local min_kb=204800
    if [[ $PROJECT_ARTIFACT_HINT_ESTIMATED_KB -gt 0 ]] &&
        [[ $PROJECT_ARTIFACT_HINT_ESTIMATE_SAMPLES -gt 0 ]] &&
        [[ $PROJECT_ARTIFACT_HINT_ESTIMATED_KB -lt $min_kb ]] &&
        [[ "$PROJECT_ARTIFACT_HINT_TRUNCATED" != "true" ]] &&
        [[ "$PROJECT_ARTIFACT_HINT_ESTIMATE_PARTIAL" != "true" ]] &&
        [[ $PROJECT_ARTIFACT_HINT_ESTIMATE_SAMPLES -ge $PROJECT_ARTIFACT_HINT_COUNT ]]; then
        return 0
    fi

    # One compact row: "Build artifacts · 15+ dirs, 985.6MB+ · mo purge".
    local detail="${hint_count_label} dirs"
    if [[ $PROJECT_ARTIFACT_HINT_ESTIMATE_SAMPLES -gt 0 ]]; then
        local estimate_human
        estimate_human=$(bytes_to_human "$((PROJECT_ARTIFACT_HINT_ESTIMATED_KB * 1024))")

        local estimate_is_partial="$PROJECT_ARTIFACT_HINT_ESTIMATE_PARTIAL"
        if [[ "$PROJECT_ARTIFACT_HINT_TRUNCATED" == "true" ]] || [[ $PROJECT_ARTIFACT_HINT_ESTIMATE_SAMPLES -lt $PROJECT_ARTIFACT_HINT_COUNT ]]; then
            estimate_is_partial=true
        fi

        if [[ "$estimate_is_partial" == "true" ]]; then
            detail+=", ${estimate_human}+"
        else
            detail+=", ${estimate_human}"
        fi
    fi

    local partial_note=""
    if [[ "${PROJECT_ARTIFACT_HINT_SCAN_SKIPPED:-false}" == "true" ]]; then
        partial_note=" ${GRAY}(partial scan)${NC}"
    fi

    note_activity
    echo -e "  ${YELLOW}${ICON_REVIEW}${NC} Build artifacts · ${GREEN}${detail}${NC} · ${GRAY}${review_command}${NC}${partial_note}"
}

# shellcheck disable=SC2329
show_user_launch_agent_hint_notice() {
    local launch_agents_dir="$HOME/Library/LaunchAgents"
    [[ -d "$launch_agents_dir" ]] || return 0

    local max_hits=3
    local -a sources=()
    local -a reasons=()
    local -a targets=()
    local plist

    # Per-plist target probes add up; keep loading feedback on screen.
    start_section_spinner "Checking login items..."

    while IFS= read -r -d '' plist; do
        local filename
        filename=$(basename "$plist")
        [[ "$filename" == com.apple.* ]] && continue

        local reason=""
        local target=""
        local program=""
        local associated=""

        local _HINT_PLIST_PROGRAM=""
        local _HINT_PLIST_HAS_MACH="0"
        local _HINT_PLIST_ASSOCIATED=""
        _hint_parse_launch_agent_plist "$plist" || true
        program="$_HINT_PLIST_PROGRAM"
        if [[ -z "$program" ]] && [[ "$_HINT_PLIST_HAS_MACH" == "1" ]]; then
            continue
        fi
        if [[ -n "$program" ]] && hint_is_system_binary "$program"; then
            continue
        fi
        if [[ "$program" == /* && -f "$program" && -x "$program" ]]; then
            continue
        elif [[ -n "$program" ]] && hint_is_app_scoped_launch_target "$program"; then
            if [[ ! -e "$program" ]]; then
                reason="program missing"
                target=$(mole_tilde_path "$program")
            elif [[ ! -f "$program" || ! -x "$program" ]]; then
                reason="program not executable"
                target=$(mole_tilde_path "$program")
            fi
        else
            associated="$_HINT_PLIST_ASSOCIATED"
            if [[ -n "$associated" ]] && ! hint_launch_agent_bundle_exists "$associated"; then
                reason="app missing"
                target="$associated"
            fi
        fi

        if [[ -n "$reason" ]]; then
            sources+=("$plist")
            reasons+=("$reason")
            targets+=("$target")
            if [[ ${#sources[@]} -ge $max_hits ]]; then
                break
            fi
        fi
    done < <(find "$launch_agents_dir" -maxdepth 1 -name "*.plist" -print0 2> /dev/null)

    stop_section_spinner
    [[ ${#sources[@]} -eq 0 ]] && return 0

    note_activity

    local i
    for i in "${!sources[@]}"; do
        # The target is a long path to something already gone; the plist is
        # what the user can act on.
        debug_log "Stale login item ${sources[$i]}: ${reasons[$i]}, ${targets[$i]}"
        mole_review_row "Stale login item" "${sources[$i]}" "" "${reasons[$i]}" path
    done
}
