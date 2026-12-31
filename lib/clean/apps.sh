#!/bin/bash
# Application Data Cleanup Module
set -euo pipefail

readonly ORPHAN_AGE_THRESHOLD=${MOLE_ORPHAN_AGE_DAYS:-30}
readonly CLAUDE_VM_ORPHAN_AGE_THRESHOLD=7
readonly ORPHAN_AGE_WALK_BUDGET_SEC=60
readonly INSTALLED_APPS_CACHE_COMPLETE_MARKER="# mole-installed-apps-cache:v4:complete"
# Args: $1=target_dir, $2=label, optional $3=scan stderr file, $4...=find exclusions
clean_ds_store_tree() {
    local target="$1"
    local label="$2"
    local scan_errors="${3:-/dev/null}"
    if [[ $# -ge 3 ]]; then
        shift 3
    else
        shift 2
    fi
    [[ -d "$target" ]] || return 0
    local file_count=0
    local total_bytes=0
    local spinner_active="false"
    if [[ -t 1 ]]; then
        MOLE_SPINNER_PREFIX="  "
        start_inline_spinner "Cleaning Finder metadata..."
        spinner_active="true"
    fi
    local -a exclude_paths=(
        -path "*/Library/Application Support/MobileSync" -prune -o
        -path "*/Library/Developer" -prune -o
        -path "*/.Trash" -prune -o
        -path "*/node_modules" -prune -o
        -path "*/.git" -prune -o
        -path "*/Library/Caches" -prune -o
    )
    local -a find_cmd=("find" "-P" "$target")
    if [[ "$target" == "$HOME" ]]; then
        find_cmd+=("-maxdepth" "5")
    fi
    find_cmd+=("$@" "${exclude_paths[@]}" "-type" "f" "-name" ".DS_Store" "-print0")
    local scan_file=""
    scan_file=$(create_temp_file) || return 1
    local scan_rc=0
    run_with_timeout "$MOLE_TIMEOUT_HINT_SCAN_SEC" "${find_cmd[@]}" \
        > "$scan_file" 2> "$scan_errors" || scan_rc=$?
    if [[ $scan_rc -ne 0 ]]; then
        rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        [[ "$spinner_active" == "true" ]] && stop_section_spinner
        mole_rc_timeout_or_signal "$scan_rc" && return "$scan_rc"
        return 1
    fi

    local delete_rc=0
    while IFS= read -r -d '' ds_file; do
        if ! _mole_snapshot_path_identity "$ds_file"; then
            continue
        fi
        local ds_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
        local ds_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
        local ds_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
        local size
        size=$(get_file_size "$ds_file")
        local size_kb=$(((size + 1023) / 1024))
        if [[ "$DRY_RUN" == "true" ]] && declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
            if ! _mole_path_matches_identity \
                "$ds_file" "$ds_parent" "$ds_parent_id" "$ds_target_id"; then
                continue
            fi
            local preview_rc=0
            mole_record_user_sink_dry_run_target "$ds_file" "$size_kb" 1 true || preview_rc=$?
            if mole_rc_timeout_or_signal "$preview_rc"; then
                delete_rc=$preview_rc
                break
            elif [[ $preview_rc -ne 0 ]]; then
                continue
            fi
        fi
        if [[ "$DRY_RUN" != "true" ]]; then
            local remove_rc=0
            safe_remove "$ds_file" true "$size_kb" "" \
                "$ds_parent" "$ds_parent_id" "$ds_target_id" \
                2> /dev/null || remove_rc=$?
            if mole_rc_timeout_or_signal "$remove_rc"; then
                delete_rc=$remove_rc
                break
            elif [[ $remove_rc -ne 0 ]]; then
                continue
            fi
        fi
        total_bytes=$((total_bytes + size))
        file_count=$((file_count + 1))
        if [[ $file_count -ge $MOLE_MAX_DS_STORE_FILES ]]; then
            break
        fi
    done < "$scan_file"
    rm -f -- "$scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
    if [[ "$spinner_active" == "true" ]]; then
        stop_section_spinner
    fi
    if [[ $file_count -gt 0 ]]; then
        local size_human
        size_human=$(bytes_to_human "$total_bytes")
        local size_kb=$(((total_bytes + 1023) / 1024))
        if [[ "$DRY_RUN" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} $label${NC} · ${YELLOW}$file_count files, $size_human dry${NC}"
        else
            local line_color
            line_color=$(cleanup_result_color_kb "$size_kb")
            echo -e "  ${line_color}${ICON_SUCCESS}${NC} $label${NC} · ${line_color}$file_count files, $(colorize_human_size "${size_human}")"
        fi
        mole_add_cleaned_row "$file_count" "$size_kb"
        note_activity
    fi
    if [[ $delete_rc -ne 0 ]]; then
        return "$delete_rc"
    fi
    return 0
}
publish_installed_apps_cache() {
    local installed_bundles="$1"
    local cache_file="$2"
    local cache_dir
    cache_dir=$(dirname "$cache_file")

    ensure_user_dir "$cache_dir"
    [[ -d "$cache_dir" ]] || return 1

    # The staging file must share the cache filesystem so rename is atomic.
    local cache_stage=""
    if ! cache_stage=$(mktemp "${cache_file}.tmp.XXXXXX" 2> /dev/null); then
        return 1
    fi
    if ! command cat "$installed_bundles" > "$cache_stage" 2> /dev/null; then
        command rm -f "$cache_stage" 2> /dev/null || true # SAFE: This function created the same-directory cache staging file.
        return 1
    fi
    if ! printf '%s\n' "$INSTALLED_APPS_CACHE_COMPLETE_MARKER" >> "$cache_stage"; then
        command rm -f "$cache_stage" 2> /dev/null || true # SAFE: This function created the same-directory cache staging file.
        return 1
    fi
    if ! mv -f "$cache_stage" "$cache_file" 2> /dev/null; then
        command rm -f "$cache_stage" 2> /dev/null || true # SAFE: This function created the same-directory cache staging file.
        return 1
    fi
    ensure_user_file "$cache_file"
    return 0
}

# A LaunchAgent plist's name claims that bundle id's data for the orphan scan
# only while its job can still run. A dead agent kept its app's leftovers out
# of `mo clean` forever, as the Mac app found with an agent that opened a
# deleted helper through /usr/bin/open. Every doubt keeps the claim: a plist
# that cannot be read or is not understood, a program named without an
# absolute path (launchd resolves it through PATH), a path on /Volumes (an
# unplugged disk reads as gone), a path behind a link, inside a folder whose
# lookup can raise a privacy prompt, or behind a folder that cannot be searched.

# Prints the strings a plist key holds, one per line, in
# _MOLE_LAUNCH_AGENT_STRINGS. Returns 1 when the key is absent, unreadable, or
# holds anything but plain one-line strings (a value with "&" is XML-escaped and
# is not decoded here, so it counts as not understood).
_mole_launch_agent_plist_strings() {
    local plist="$1" key="$2" expect="$3"
    _MOLE_LAUNCH_AGENT_STRINGS=()
    local xml="" rc=0
    xml=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" /usr/bin/plutil \
        -extract "$key" xml1 -expect "$expect" -o - "$plist" < /dev/null 2> /dev/null) || rc=$?
    [[ $rc -eq 0 && -n "$xml" ]] || return 1
    local line="" string_re='^[[:space:]]*<string>(.*)</string>$'
    local empty_re='^[[:space:]]*<string/>$'
    while IFS= read -r line; do
        case "$line" in
            '<?xml '* | '<!DOCTYPE '* | '<plist version='* | '</plist>' | \
                '<array>' | '</array>' | '<array/>') continue ;;
        esac
        if [[ "$line" =~ $string_re ]]; then
            [[ "${BASH_REMATCH[1]}" != *'&'* ]] || return 1
            _MOLE_LAUNCH_AGENT_STRINGS+=("${BASH_REMATCH[1]}")
        elif [[ "$line" =~ $empty_re ]]; then
            _MOLE_LAUNCH_AGENT_STRINGS+=("")
        else
            return 1
        fi
    done <<< "$xml"
    return 0
}

_mole_launch_agent_is_interpreter() {
    case "$1" in
        sh | bash | zsh | fish | env | node | npx | npm | bun | bunx | deno | \
            python | python3 | uv | uvx | ruby | perl | java | osascript) return 0 ;;
    esac
    return 1
}

# Interpreter options whose next argument is a value, never the script.
_mole_launch_agent_takes_value() {
    case "$1:$2" in
        sh:-o | sh:+o | sh:-O | sh:+O | sh:--rcfile | sh:--init-file) return 0 ;;
        bash:-o | bash:+o | bash:-O | bash:+O | bash:--rcfile | bash:--init-file) return 0 ;;
        zsh:-o | zsh:+o | zsh:-O | zsh:+O | zsh:--rcfile | zsh:--init-file) return 0 ;;
        fish:-C | fish:--init-command) return 0 ;;
        python:-X | python:-W | python:--check-hash-based-pycs) return 0 ;;
        python3:-X | python3:-W | python3:--check-hash-based-pycs) return 0 ;;
        ruby:-I | ruby:-r | ruby:-C | ruby:-E | ruby:--encoding) return 0 ;;
        perl:-I | osascript:-l | osascript:-s) return 0 ;;
        java:-cp | java:-classpath | java:--class-path | java:-p | java:--module-path | \
            java:--upgrade-module-path | java:--add-modules) return 0 ;;
        node:-r | node:--require | node:--import | node:--loader | node:--experimental-loader | \
            node:-C | node:--conditions | node:--env-file | node:--inspect-port | node:--title | \
            node:--input-type) return 0 ;;
        open:-i | open:--stdin | open:-o | open:--stdout | open:--stderr | open:--env | \
            open:-s | open:-u | open:--url | open:--arch) return 0 ;;
    esac
    return 1
}

# Options known to take no value and to leave the script (or the app `open`
# runs) as the next argument; `open --args` and `open -b` are not listed. Anything else before the script is not
# understood and keeps the claim: an unknown option may take a value that
# would be judged as the script, and inline code (-c, -e, --eval, perl's -E), a
# module (-m), stdin (the shells' -s, a bare "-") and printed code (-p) are
# never listed. Python's -s and -E are listed on purpose: there they mean
# "no user site" and "ignore the environment" and take no value.
# npm, npx, bun, bunx, deno, uv and uvx have no list, so any option keeps.
_mole_launch_agent_flag_known() {
    local runner="$1" arg="$2" letters="" long=""
    case "$runner" in
        sh | bash | zsh) letters="lxvuf" long="--login --noprofile --norc --posix --noediting" ;;
        fish) letters="lNP" long="--login --no-config --private" ;;
        python | python3) letters="uBEsSOqIbd" ;;
        ruby) letters="wWd" ;;
        perl) letters="wWTtX" ;;
        node)
            # `--name=value` is one argument, so nothing after it shifts; only
            # the forms known to leave the script as the next argument pass.
            # --eval=, --print= and --run= run inline code or a package
            # script, and any other spelling is not understood.
            case "$arg" in
                --max-old-space-size=* | --max-semi-space-size=* | --stack-size=* | \
                    --inspect=* | --inspect-brk=* | --inspect-port=* | --title=* | \
                    --require=* | --import=* | --loader=* | --experimental-loader=* | \
                    --conditions=* | --env-file=* | --input-type=*) return 0 ;;
                --*=*) return 1 ;;
            esac
            long="--no-warnings --no-deprecation --enable-source-maps --trace-warnings"
            long="$long --trace-uncaught --expose-gc --abort-on-uncaught-exception"
            long="$long --preserve-symlinks --inspect --inspect-brk --use-strict"
            ;;
        java)
            case "$arg" in -D?* | -X?*) return 0 ;; esac
            long="-jar -server -ea -da -esa -dsa --enable-preview -verbose"
            ;;
        open) long="-n -g -j -F -W -R -e -t --new --background --hide --fresh --wait-apps --reveal" ;;
    esac
    case " $long " in *" $arg "*) return 0 ;; esac
    [[ -n "$letters" && "$arg" == -?* && "$arg" != --* ]] || return 1
    local cluster="${arg#-}"
    while [[ -n "$cluster" ]]; do
        [[ "$letters" == *"${cluster:0:1}"* ]] || return 1
        cluster="${cluster:1}"
    done
    return 0
}

# Sets _MOLE_LAUNCH_AGENT_TARGET to the absolute path an `open` or interpreter
# job runs. $1 is the executable, the rest its arguments after argv[0].
# Returns 1 when there is none to judge: another executable, an option not
# understood, inline code, a module, a relative path, a bundle id.
_mole_launch_agent_target() {
    _MOLE_LAUNCH_AGENT_TARGET=""
    local name="" arg=""
    mole_ascii_lowercase name "${1##*/}"
    shift
    if [[ "$name" == "open" ]]; then
        local expects_app=false skips_value=false
        for arg in "$@"; do
            if [[ "$skips_value" == true ]]; then
                skips_value=false
                continue
            fi
            if [[ "$expects_app" != true && "$arg" == -* ]]; then
                if [[ "$arg" == "-a" ]]; then
                    expects_app=true
                elif _mole_launch_agent_takes_value open "$arg"; then
                    skips_value=true
                else
                    _mole_launch_agent_flag_known open "$arg" || return 1
                fi
                continue
            fi
            [[ "$arg" == /* ]] || return 1
            _MOLE_LAUNCH_AGENT_TARGET="$arg"
            return 0
        done
        return 1
    fi
    _mole_launch_agent_is_interpreter "$name" || return 1
    local runner="$name"
    if [[ "$name" == "env" ]]; then
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --)
                    shift
                    break
                    ;;
                -i | -v | -0) shift ;;
                -u | -P | -L | -U | -C)
                    [[ $# -ge 2 ]] || return 1
                    shift 2
                    ;;
                # Unknown or clustered options can consume the following
                # path as data (e.g. env -iu NAME), not as the executable.
                -*) return 1 ;;
                *) break ;;
            esac
        done
        # After -- or an assignment, keep ambiguous dash-prefixed tokens
        # even when they contain '='. Do not infer a command from their operands.
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -*) return 1 ;;
                *=*) shift ;;
                *) break ;;
            esac
        done
        [[ $# -gt 0 ]] || return 1
        local command="$1"
        shift
        mole_ascii_lowercase runner "${command##*/}"
        [[ "$runner" != env ]] || return 1
        if ! _mole_launch_agent_is_interpreter "$runner"; then
            [[ "$command" == /* ]] || return 1
            _MOLE_LAUNCH_AGENT_TARGET="$command"
            return 0
        fi
    fi
    local skips_value=false
    for arg in "$@"; do
        if [[ "$skips_value" == true ]]; then
            skips_value=false
            continue
        fi
        [[ "$arg" != "--" ]] || continue
        if _mole_launch_agent_takes_value "$runner" "$arg"; then
            skips_value=true
            continue
        fi
        if [[ "$arg" == -* ]]; then
            _mole_launch_agent_flag_known "$runner" "$arg" || return 1
            continue
        fi
        [[ "$arg" == /* ]] || return 1
        _MOLE_LAUNCH_AGENT_TARGET="$arg"
        return 0
    done
    return 1
}

# Sets the variable named $1 to path $2 as the data volume resolves it for a
# comparison: lowercased (APFS is case-insensitive by default), trailing
# slashes dropped, and the /System/Volumes/Data firmlink prefix removed.
_mole_launch_agent_fold_path() {
    local _mole_fold_value=""
    mole_ascii_lowercase _mole_fold_value "$2"
    while [[ "$_mole_fold_value" == */ && "$_mole_fold_value" != / ]]; do
        _mole_fold_value="${_mole_fold_value%/}"
    done
    case "$_mole_fold_value" in
        /system/volumes/data) _mole_fold_value=/ ;;
        /system/volumes/data/*) _mole_fold_value="${_mole_fold_value#/system/volumes/data}" ;;
    esac
    printf -v "$1" '%s' "$_mole_fold_value"
}

# Prints "<format> <file>" for each file whose mount points keep a claim, since
# a disk mounted there reads as gone while unplugged. Tests override it.
_mole_launch_agent_mount_config_files() {
    printf '%s\n' "fstab /etc/fstab" "master /etc/auto_master"
}

# Adds the folded mount points one file names to _MOLE_LAUNCH_AGENT_MOUNT_POINTS.
# Formats: fstab (field 2), master (field 1, with a "/-" direct map read from
# its file), direct (field 1). Returns 1 when a file exists but cannot be read.
_mole_launch_agent_read_mount_file() {
    local format="$1" file="$2"
    # Absent only on a proven ENOENT; a file this user is denied from seeing
    # may name mount points, so it keeps every claim.
    if [[ ! -e "$file" ]]; then
        local stat_error=""
        stat_error=$(LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_HINT_SCAN_SEC" /usr/bin/stat -f %N "$file" 2>&1 > /dev/null) && return 1
        [[ "$stat_error" == *": No such file or directory" ]] || return 1
        return 0
    fi
    [[ -r "$file" ]] || return 1
    local first="" second="" rest="" mount_point="" map="" folded="" rc=0
    while read -r first second rest || [[ -n "$first" ]]; do
        case "$first" in "" | "#"* | "+"*) continue ;; esac
        mount_point="$first"
        [[ "$format" != fstab ]] || mount_point="$second"
        if [[ "$format" == master && "$mount_point" == "/-" ]]; then
            map="$second"
            case "$map" in "" | -*) continue ;; esac
            [[ "$map" == /* ]] || map="/etc/$map"
            _mole_launch_agent_read_mount_file direct "$map" || rc=1
            continue
        fi
        mount_point="${mount_point//\\040/ }"
        [[ "$mount_point" == /* ]] || continue
        _mole_launch_agent_fold_path folded "$mount_point"
        [[ -n "$folded" && "$folded" != / ]] || continue
        _MOLE_LAUNCH_AGENT_MOUNT_POINTS+=("$folded")
    done < "$file"
    return "$rc"
}

# Loads the configured mount points once per scan. Returns 1 when one of the
# files could not be read, which keeps every claim.
_mole_launch_agent_load_mount_points() {
    if [[ "${_MOLE_LAUNCH_AGENT_MOUNTS_LOADED:-}" != true ]]; then
        _MOLE_LAUNCH_AGENT_MOUNTS_LOADED=true
        _MOLE_LAUNCH_AGENT_MOUNTS_RC=0
        _MOLE_LAUNCH_AGENT_MOUNT_POINTS=()
        local format="" file=""
        while read -r format file; do
            [[ -n "$file" ]] || continue
            _mole_launch_agent_read_mount_file "$format" "$file" || _MOLE_LAUNCH_AGENT_MOUNTS_RC=1
        done < <(_mole_launch_agent_mount_config_files)
    fi
    return "$_MOLE_LAUNCH_AGENT_MOUNTS_RC"
}

# Returns 0 only when the path is provably gone: absolute, plainly spelled,
# reached through no link, outside /Volumes and the privacy-prompting folders,
# absent, and its nearest existing ancestor is a folder this user can search.
_mole_launch_agent_path_provably_missing() {
    local path="$1"
    [[ "$path" == /* ]] || return 1
    case "$path" in
        */./* | */../* | */. | */.. | *//*) return 1 ;;
        # /.nofollow/, /.resolve/N/ and /.vol/ are other spellings of the
        # whole tree, so every guard below would be read past.
        /.*) return 1 ;;
    esac
    local lower_path="" lower_home="" folder=""
    _mole_launch_agent_fold_path lower_path "$path"
    _mole_launch_agent_fold_path lower_home "$HOME"
    [[ "$lower_home" != / ]] || lower_home=""
    case "$lower_path" in
        /volumes | /volumes/*) return 1 ;;
    esac
    for folder in Desktop Documents Downloads "Library/Mobile Documents" \
        "Library/CloudStorage" "Library/Containers" "Library/Group Containers"; do
        mole_ascii_lowercase folder "$folder"
        case "$lower_path" in
            "$lower_home/$folder" | "$lower_home/$folder"/*) return 1 ;;
        esac
    done
    _mole_launch_agent_load_mount_points || return 1
    local mount_point=""
    for mount_point in ${_MOLE_LAUNCH_AGENT_MOUNT_POINTS[@]+"${_MOLE_LAUNCH_AGENT_MOUNT_POINTS[@]}"}; do
        case "$lower_path" in
            "$mount_point" | "$mount_point"/*) return 1 ;;
        esac
    done
    # [[ -e ]] reads a denied lookup (a TCC or sandbox EPERM) as missing, so
    # absence is proven by the errno itself. BSD stat is in every macOS base
    # system (perl is a deprecated runtime) and reports through strerror, fixed
    # English under LC_ALL=C; only ENOENT counts. The timeout keeps a stale NFS
    # or autofs path from blocking the scan, and it runs before any builtin
    # test touches the path.
    local stat_error="" stat_rc=0
    stat_error=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" /usr/bin/env LC_ALL=C \
        /usr/bin/stat -f %N -- "$path" 2>&1 > /dev/null < /dev/null) || stat_rc=$?
    [[ $stat_rc -eq 1 && "$stat_error" == *": No such file or directory" ]] || return 1
    local prefix="" component="" rest="${path#/}"
    while [[ -n "$rest" ]]; do
        component="${rest%%/*}"
        if [[ "$rest" == */* ]]; then
            rest="${rest#*/}"
        else
            rest=""
        fi
        prefix="$prefix/$component"
        [[ ! -L "$prefix" ]] || return 1
        [[ -e "$prefix" ]] || break
    done
    [[ ! -e "$path" ]] || return 1
    local parent="${path%/*}"
    while [[ "$parent" == /* ]]; do
        if [[ -e "$parent" ]]; then
            [[ -d "$parent" && -x "$parent" ]] || return 1
            # The nearest existing folder must really list, not only carry the
            # Unix search bit.
            run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" /bin/ls -f -- "$parent" \
                > /dev/null 2>&1 < /dev/null
            return
        fi
        parent="${parent%/*}"
    done
    return 0
}

# Returns 1 only when the agent's job provably cannot run; 0 keeps its claim.
_mole_launch_agent_job_can_run() {
    local plist="$1" executable="" whole="" whole_rc=0
    # launchd runs Program whenever the key exists, so a Program that is there
    # but not understood keeps the claim rather than falling back to
    # ProgramArguments[0]; only a plist that reads whole and names no Program
    # key at all is judged by its arguments.
    whole=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" /usr/bin/plutil \
        -convert xml1 -o - "$plist" < /dev/null 2> /dev/null) || whole_rc=$?
    [[ $whole_rc -eq 0 && -n "$whole" ]] || return 0
    if [[ "$whole" == *"<key>Program</key>"* ]]; then
        _mole_launch_agent_plist_strings "$plist" Program string || return 0
        [[ ${#_MOLE_LAUNCH_AGENT_STRINGS[@]} -eq 1 && -n "${_MOLE_LAUNCH_AGENT_STRINGS[0]}" ]] || return 0
        executable="${_MOLE_LAUNCH_AGENT_STRINGS[0]}"
    fi
    local -a arguments=()
    local arguments_known=false
    if _mole_launch_agent_plist_strings "$plist" ProgramArguments array; then
        arguments_known=true
        if [[ ${#_MOLE_LAUNCH_AGENT_STRINGS[@]} -gt 0 ]]; then
            arguments=("${_MOLE_LAUNCH_AGENT_STRINGS[@]}")
        fi
    fi
    if [[ -z "$executable" && "$arguments_known" == true && ${#arguments[@]} -gt 0 ]]; then
        executable="${arguments[0]}"
    fi
    [[ -n "$executable" ]] || return 0
    ! _mole_launch_agent_path_provably_missing "$executable" || return 1
    [[ "$arguments_known" == true ]] || return 0
    _mole_launch_agent_target "$executable" ${arguments[@]+"${arguments[@]:1}"} || return 0
    ! _mole_launch_agent_path_provably_missing "$_MOLE_LAUNCH_AGENT_TARGET" || return 1
    return 0
}

# Orphaned app data (30+ days inactive). Env: DRY_RUN
# Usage: scan_installed_apps "output_file"
scan_installed_apps() {
    local installed_bundles="$1"
    # Reset the failure detail so a retry cannot report a stale bundle.
    MOLE_APP_SCAN_FAILURE_DETAIL=""
    # Cache installed app scans briefly. Only a current-schema file with the
    # completeness footer can authorize orphan decisions.
    local cache_file="$HOME/.cache/mole/installed_apps_cache"
    local cache_age_seconds=300 # 5 minutes
    if [[ -f "$cache_file" ]]; then
        local cache_mtime=""
        local current_time=""
        local age=""
        cache_mtime=$(get_file_mtime "$cache_file" 2> /dev/null || true)
        current_time=$(get_epoch_seconds)
        if [[ "$cache_mtime" =~ ^[0-9]+$ && "$current_time" =~ ^[0-9]+$ ]]; then
            age=$((current_time - cache_mtime))
        fi
        if [[ "$age" =~ ^[0-9]+$ && $age -ge 0 && $age -lt $cache_age_seconds ]]; then
            debug_log "Using cached app list, age: ${age}s"
            if [[ -r "$cache_file" ]] && [[ -s "$cache_file" ]]; then
                local cache_footer=""
                local cached_bundles=""
                cache_footer=$(tail -n 1 "$cache_file" 2> /dev/null || true)
                if [[ "$cache_footer" != "$INSTALLED_APPS_CACHE_COMPLETE_MARKER" ]]; then
                    debug_log "Warning: Installed app cache is incomplete or from an older schema, rebuilding"
                elif cached_bundles=$(sed '$d' "$cache_file" 2> /dev/null); then
                    if [[ -n "$cached_bundles" ]]; then
                        if ! printf '%s\n' "$cached_bundles" > "$installed_bundles"; then
                            debug_log "Failed to copy installed application cache into scan output"
                            return 1
                        fi
                    else
                        if ! : > "$installed_bundles"; then
                            debug_log "Failed to initialize installed application scan output from cache"
                            return 1
                        fi
                    fi
                    return 0
                else
                    debug_log "Warning: Failed to read cache, rebuilding"
                fi
            else
                debug_log "Warning: Cache file empty or unreadable, rebuilding"
            fi
        fi
    fi
    debug_log "Scanning installed applications, cache expired or missing"
    if ! : > "$installed_bundles"; then
        debug_log "Failed to initialize installed application scan output"
        return 1
    fi
    local -a app_dirs=(
        "/Applications"
        "/System/Applications"
        "$HOME/Applications"
        # Homebrew Cask locations
        "/opt/homebrew/Caskroom"
        "/usr/local/Caskroom"
        # Setapp applications
        "$HOME/Library/Application Support/Setapp/Applications"
    )
    # Temp dir avoids write contention across parallel scans. The temp registry
    # owns cleanup because safe_remove intentionally rejects root's private tree.
    local scan_tmp_dir
    if ! scan_tmp_dir=$(create_temp_dir); then
        debug_log "Failed to create installed application scan temp directory"
        return 1
    fi
    local app_scan_pids=()
    local auxiliary_pids=()
    local dir_idx=0
    local scan_started_at=$SECONDS
    for app_dir in "${app_dirs[@]}"; do
        [[ -d "$app_dir" ]] || continue
        (
            local worker_started_at=$SECONDS
            local worker_deadline=$((scan_started_at + ${MOLE_TIMEOUT_HINT_SCAN_SEC%%.*}))
            local path_bytes=0 expected_bytes probe_timeout
            local app_paths="$scan_tmp_dir/apps_${dir_idx}.nul"
            if ! command find "$app_dir" -maxdepth 3 -iname '*.app' \( -type d -o -type l \) \
                -print0 > "$app_paths" 2> /dev/null; then
                printf '%s\n' "$app_dir" >> "$scan_tmp_dir/scan_failures.list"
                exit 1
            fi
            local -a worker_apps=()
            local -a worker_plists=()
            local -a worker_batch_pos=()
            local -a batch_plists=()
            expected_bytes=$("$STAT_BSD" -f %z "$app_paths") || exit 1
            [[ "$expected_bytes" =~ ^[0-9]+$ ]] || exit 1
            local LC_ALL=C
            while IFS= read -r -d '' app_path; do
                path_bytes=$((path_bytes + ${#app_path} + 1))
                [[ $SECONDS -lt $worker_deadline ]] || exit 1
                # Never follow links during traversal. A trailing slash probes only
                # this app as a directory, including a relative or cross-volume link.
                if [[ -L "$app_path" ]]; then
                    local link_error="" link_rc=0
                    probe_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$worker_deadline") || exit 1
                    link_error=$(run_with_timeout "$probe_timeout" /usr/bin/env LC_ALL=C \
                        "$STAT_BSD" -f %HT -- "$app_path/" 2>&1 < /dev/null) || link_rc=$?
                    # macOS sometimes resolves "file/" to the file instead of
                    # reporting that it is not a directory. Either answer means
                    # the link names no app.
                    [[ $link_rc -eq 0 && "$link_error" == *"Regular File" ]] && continue
                    if [[ $link_rc -ne 0 ]]; then
                        case "$link_rc:$link_error" in
                            1:*": No such file or directory" | 1:*": Not a directory" | 1:*": Too many levels of symbolic links") continue ;;
                        esac
                        printf '%s\n' "$app_path" >> "$scan_tmp_dir/scan_failures.list"
                        exit 1
                    fi
                fi
                # The wrapped payload inside an iOS app is the same install as
                # the bundle containing it, and the outer one already reports
                # that id. Enumerating it separately only produced a bundle
                # whose plist is not under Contents/, which then failed the
                # scan. Helper bundles nested elsewhere are left alone.
                case "$app_path" in
                    */Wrapper/*.[aA][pP][pP]) continue ;;
                esac
                local plist_path="$app_path/Contents/Info.plist"
                # iOS and iPadOS apps installed on Apple Silicon have no
                # Contents/ at all; their plist sits under Wrapper/<name>.app.
                # Reading only the Contents/ path made every one of them look
                # unreadable, and because an incomplete app list cannot
                # authorize orphan decisions, one of them skipped the whole
                # App leftovers section.
                if [[ ! -f "$plist_path" ]]; then
                    local wrapped_plist=""
                    for wrapped_plist in "$app_path"/Wrapper/*.[aA][pP][pP]/Info.plist; do
                        if [[ -f "$wrapped_plist" ]]; then
                            plist_path="$wrapped_plist"
                            break
                        fi
                    done
                fi
                # A PlayCover launcher alias has no Contents/ either; the strict
                # alias check names the installed bundle that owns its id.
                if [[ ! -f "$plist_path" ]]; then
                    local playcover_bundle=""
                    if playcover_bundle=$(mole_playcover_alias_target "$app_path" 2> /dev/null); then
                        plist_path="$playcover_bundle/Info.plist"
                    fi
                fi
                # A flat bundle keeps its plist at the bundle root. Reading only
                # Contents/ failed the scan closed and skipped the whole App
                # leftovers section on Macs with NetBird UI installed.
                if [[ ! -f "$plist_path" ]]; then
                    local flat_plist=""
                    if flat_plist=$(mole_flat_bundle_info_plist "$app_path"); then
                        plist_path="$flat_plist"
                    fi
                fi
                # A plist can become readable during the batch. Only use a
                # result for the app that actually submitted that plist.
                if [[ -f "$plist_path" && -r "$plist_path" ]]; then
                    worker_batch_pos[${#worker_apps[@]}]=${#batch_plists[@]}
                    batch_plists+=("$plist_path")
                fi
                worker_apps+=("$app_path")
                worker_plists+=("$plist_path")
            done < "$app_paths" || exit 1
            [[ $path_bytes -eq $expected_bytes && $SECONDS -lt $worker_deadline ]] || exit 1

            local -a batch_ids=()
            local batch_active=false
            if [[ ${#batch_plists[@]} -gt 0 ]] && declare -F _mole_plutil_batch_extract_cfbundle_ids > /dev/null 2>&1; then
                local batch_out_file="$scan_tmp_dir/apps_${dir_idx}.plutil"
                local batch_rc=0
                _mole_plutil_batch_extract_cfbundle_ids "$batch_out_file" "" "${batch_plists[@]}" || batch_rc=$?
                if [[ $batch_rc -ge 128 ]]; then
                    rm -f "$batch_out_file" # SAFE: exact batch plutil scratch file created inside scan_tmp_dir
                    exit "$batch_rc"
                fi
                if [[ $batch_rc -eq 0 && -f "$batch_out_file" ]]; then
                    local _bid=""
                    while IFS= read -r _bid || [[ -n "$_bid" ]]; do
                        batch_ids+=("$_bid")
                    done < "$batch_out_file"
                    batch_active=true
                fi
                rm -f "$batch_out_file" # SAFE: exact batch plutil scratch file created inside scan_tmp_dir
            fi

            local idx=0 batch_pos
            local total_worker_apps=${#worker_apps[@]}
            while ((idx < total_worker_apps)); do
                app_path="${worker_apps[$idx]}"
                local plist_path="${worker_plists[$idx]}"
                local bundle_id=""
                batch_pos="${worker_batch_pos[$idx]:-}"
                if [[ "$batch_active" == true && -n "$batch_pos" && -f "$plist_path" && -r "$plist_path" ]]; then
                    bundle_id="${batch_ids[$batch_pos]:-}"
                fi
                if [[ -z "$bundle_id" || "$bundle_id" == "missing value" ]]; then
                    if [[ ! -f "$plist_path" || ! -r "$plist_path" ]] ||
                        ! bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$plist_path" 2> /dev/null) ||
                        [[ -z "$bundle_id" || "$bundle_id" == "missing value" ]]; then
                        # A plist that parses and simply carries no
                        # CFBundleIdentifier is an answer, not a failed read.
                        # Vendor uninstallers and Steam launchers ship those, and a
                        # bundle with no id owns no bundle-id-named leftovers, so
                        # leaving it out of the list cannot invent an orphan.
                        # Anything that will not parse still fails the scan closed,
                        # because there the id may exist and simply be unreadable,
                        # which is what would turn a live app's data into an orphan.
                        if [[ -f "$plist_path" ]] && /usr/bin/plutil -lint "$plist_path" > /dev/null 2>&1; then
                            idx=$((idx + 1))
                            continue
                        fi
                        # An iOS wrapper whose WrappedBundle symlink is dangling has
                        # its entire payload, plist included, missing: no identity can
                        # be read anywhere, so like a plist that parses with no id it
                        # cannot own bundle-id-named leftovers and skipping it invents
                        # no orphan. Deliberately narrow: only a dangling WrappedBundle
                        # symlink paired with no plist qualifies, so an app with a
                        # merely unreadable Info.plist still fails the scan closed,
                        # where the id may exist and simply be unreadable.
                        if [[ ! -f "$plist_path" && -L "$app_path/WrappedBundle" &&
                            ! -e "$app_path/WrappedBundle" ]]; then
                            idx=$((idx + 1))
                            continue
                        fi
                        printf '%s\n' "$app_path" >> "$scan_tmp_dir/scan_failures.list"
                        exit 1
                    fi
                fi
                echo "$bundle_id"
                idx=$((idx + 1))
            done
            printf '%s: %ss\n' "$app_dir" "$((SECONDS - worker_started_at))" \
                >> "$scan_tmp_dir/perf.list"
        ) > "$scan_tmp_dir/apps_${dir_idx}.txt" &
        app_scan_pids+=($!)
        dir_idx=$((dir_idx + 1))
    done
    # Collect running apps and LaunchAgents to avoid false orphan cleanup.
    (
        : > "$scan_tmp_dir/running.txt"
        local running_probe_succeeded=0
        # Skip AppleScript during tests to avoid permission dialogs
        if [[ "${MOLE_TEST_MODE:-0}" != "1" && "${MOLE_TEST_NO_AUTH:-0}" != "1" ]]; then
            local running_apps=""
            # On a managed Mac the System Events automation permission is
            # often undetermined or denied, and this probe then burns its
            # whole timeout on every scan; the perf line is what proves it.
            local osascript_started_at=$SECONDS
            if command -v osascript > /dev/null 2>&1 &&
                running_apps=$(run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" osascript -e 'tell application "System Events" to get bundle identifier of every application process' 2> /dev/null); then
                printf '%s\n' "$running_apps" | tr ',' '\n' |
                    sed -e 's/^ *//;s/ *$//' -e '/^$/d' -e '/^missing value$/d' > "$scan_tmp_dir/running.txt"
                running_probe_succeeded=1
                printf 'running-apps osascript: %ss\n' "$((SECONDS - osascript_started_at))" \
                    >> "$scan_tmp_dir/perf.list"
            else
                printf 'running-apps osascript failed after %ss\n' "$((SECONDS - osascript_started_at))" \
                    >> "$scan_tmp_dir/perf.list"
            fi
        else
            running_probe_succeeded=1
        fi
        # Fallback: lsappinfo is more reliable than osascript
        if command -v lsappinfo > /dev/null 2>&1; then
            local lsappinfo_output=""
            local lsappinfo_started_at=$SECONDS
            if lsappinfo_output=$(run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" lsappinfo list 2> /dev/null); then
                printf '%s\n' "$lsappinfo_output" |
                    sed -n 's/.*"CFBundleIdentifier"="\([^"]*\)".*/\1/p' >> "$scan_tmp_dir/running.txt"
                running_probe_succeeded=1
                printf 'running-apps lsappinfo: %ss\n' "$((SECONDS - lsappinfo_started_at))" \
                    >> "$scan_tmp_dir/perf.list"
            fi
        fi
        [[ $running_probe_succeeded -eq 1 ]] || exit 1
    ) < /dev/null &
    auxiliary_pids+=($!)
    (
        : > "$scan_tmp_dir/agents.txt"
        local -a agent_dirs=()
        [[ -d "$HOME/Library/LaunchAgents" ]] && agent_dirs+=("$HOME/Library/LaunchAgents")
        [[ -d /Library/LaunchAgents ]] && agent_dirs+=("/Library/LaunchAgents")
        [[ ${#agent_dirs[@]} -gt 0 ]] || exit 0

        local agent_paths_file="$scan_tmp_dir/agent_paths.nul"
        if ! run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" find "${agent_dirs[@]}" \
            -name "*.plist" -type f -print0 > "$agent_paths_file" 2> /dev/null; then
            exit 1
        fi
        # Judging reads at most a few plutil answers per plist (about 5ms
        # each); past the budget the remaining agents keep their claim.
        local agent_path="" agents_judged=0 agents_dead=0
        local agents_started_at=$SECONDS judge_budget="${MOLE_TIMEOUT_MEDIUM_PROBE_SEC%%.*}"
        [[ "$judge_budget" =~ ^[0-9]+$ ]] || judge_budget=5
        while IFS= read -r -d '' agent_path; do
            if ((SECONDS - agents_started_at < judge_budget)); then
                agents_judged=$((agents_judged + 1))
                if ! _mole_launch_agent_job_can_run "$agent_path"; then
                    agents_dead=$((agents_dead + 1))
                    printf 'launch agent cannot run, claims nothing: %s\n' "$agent_path" \
                        >> "$scan_tmp_dir/perf.list"
                    continue
                fi
            fi
            basename "$agent_path" .plist
        done < "$agent_paths_file" > "$scan_tmp_dir/agents.txt"
        printf 'launch agents: %s judged, %s dead, %ss\n' "$agents_judged" "$agents_dead" \
            "$((SECONDS - agents_started_at))" >> "$scan_tmp_dir/perf.list"
    ) < /dev/null &
    auxiliary_pids+=($!)
    debug_log "Waiting for $((${#app_scan_pids[@]} + ${#auxiliary_pids[@]})) background processes"
    local app_scan_failed=0
    if [[ ${#app_scan_pids[@]} -gt 0 ]]; then
        for pid in "${app_scan_pids[@]}"; do
            if ! wait "$pid" 2> /dev/null; then
                app_scan_failed=1
            fi
        done
    fi
    if [[ ${#auxiliary_pids[@]} -gt 0 ]]; then
        for pid in "${auxiliary_pids[@]}"; do
            if ! wait "$pid" 2> /dev/null; then
                app_scan_failed=1
            fi
        done
    fi
    debug_log "All background processes completed in $((SECONDS - scan_started_at))s"
    if [[ -s "$scan_tmp_dir/perf.list" ]]; then
        local perf_line=""
        while IFS= read -r perf_line; do
            debug_log "PERF [installed-app scan] $perf_line"
        done < "$scan_tmp_dir/perf.list"
    fi
    if [[ $app_scan_failed -ne 0 ]]; then
        # Surface the first unreadable bundle so the skip message is actionable
        # without --debug. Workers append before exiting nonzero. The full
        # path is what makes it actionable: a Caskroom staging copy or a
        # bundle under another scan root cannot be found from its name alone,
        # and /Applications is where a bare basename sends the user.
        MOLE_APP_SCAN_FAILURE_DETAIL=""
        if [[ -s "$scan_tmp_dir/scan_failures.list" ]]; then
            local raw_failure_detail=""
            raw_failure_detail=$(head -1 "$scan_tmp_dir/scan_failures.list")
            MOLE_APP_SCAN_FAILURE_DETAIL=$(mole_terminal_safe_text "$(mole_tilde_path "$raw_failure_detail")")
            local failed_bundle_path=""
            while IFS= read -r failed_bundle_path; do
                [[ -n "$failed_bundle_path" ]] || continue
                debug_log "Unreadable application bundle: $(mole_terminal_safe_text "$failed_bundle_path")"
            done < "$scan_tmp_dir/scan_failures.list"
        fi
        debug_log "Failed to scan one or more installed application directories"
        return 1
    fi
    if ! cat "$scan_tmp_dir"/*.txt >> "$installed_bundles" 2> /dev/null; then
        debug_log "Failed to aggregate installed application scan results"
        return 1
    fi
    if ! sort -u "$installed_bundles" -o "$installed_bundles"; then
        debug_log "Failed to normalize installed application scan results"
        return 1
    fi
    local cache_publish_status=0
    publish_installed_apps_cache "$installed_bundles" "$cache_file" || cache_publish_status=$?
    if [[ $cache_publish_status -ne 0 ]]; then
        debug_log "Warning: Failed to publish installed application cache; using current scan"
    fi
    local app_count=$(wc -l < "$installed_bundles" 2> /dev/null | tr -d ' ')
    debug_log "Scanned $app_count unique applications"
}
# Sensitive data patterns that should never be treated as orphaned
# These patterns protect security-critical application data
readonly ORPHAN_NEVER_DELETE_PATTERNS=(
    "*1password*" "*1Password*"
    "*keychain*" "*Keychain*"
    "*bitwarden*" "*Bitwarden*"
    "*lastpass*" "*LastPass*"
    "*keepass*" "*KeePass*"
    "*dashlane*" "*Dashlane*"
    "*enpass*" "*Enpass*"
    "*buttercup*" "*Buttercup*"
    "*strongbox*" "*Strongbox*"
    "*protonpass*" "*ProtonPass*" "*proton.pass*"
    "*ssh*" "*gpg*" "*gnupg*"
    "com.apple.keychain*"
)

# In-memory mdfind result cache (Bash 3.2 compatible, no associative arrays).
# Newline-delimited strings checked via case glob, no subprocess per lookup.
_MOLE_MDFIND_FOUND=""
_MOLE_MDFIND_NOTFOUND=""

_mdfind_cache_check() {
    local bundle_id="$1"
    local _nl=$'\n'
    case "${_nl}${_MOLE_MDFIND_FOUND}${_nl}" in
        *"${_nl}${bundle_id}${_nl}"*) return 0 ;;
    esac
    case "${_nl}${_MOLE_MDFIND_NOTFOUND}${_nl}" in
        *"${_nl}${bundle_id}${_nl}"*) return 1 ;;
    esac
    return 2
}

_mdfind_cache_store() {
    local bundle_id="$1"
    local found="$2"
    if [[ "$found" == "true" ]]; then
        _MOLE_MDFIND_FOUND="${_MOLE_MDFIND_FOUND:+${_MOLE_MDFIND_FOUND}
}${bundle_id}"
    else
        _MOLE_MDFIND_NOTFOUND="${_MOLE_MDFIND_NOTFOUND:+${_MOLE_MDFIND_NOTFOUND}
}${bundle_id}"
    fi
}

# Usage: is_bundle_orphaned "bundle_id" "directory_path" "installed_bundles_file"
is_bundle_orphaned() {
    local bundle_id="$1"
    local directory_path="$2"
    local installed_bundles="$3"

    # 1. Fast path: check protection list (in-memory, instant)
    if should_protect_data "$bundle_id"; then
        return 1
    fi

    # 2. Fast path: check sensitive data patterns (in-memory, instant)
    local bundle_lower
    mole_ascii_lowercase bundle_lower "$bundle_id"
    for pattern in "${ORPHAN_NEVER_DELETE_PATTERNS[@]}"; do
        # shellcheck disable=SC2053
        if [[ "$bundle_lower" == $pattern ]]; then
            return 1
        fi
    done

    # 3. Fast path: check installed bundles file (file read, fast)
    if grep -Fxq "$bundle_id" "$installed_bundles" 2> /dev/null; then
        return 1
    fi

    # 4. Fast path: hardcoded system components
    case "$bundle_id" in
        loginwindow | dock | systempreferences | systemsettings | settings | controlcenter | finder | safari)
            return 1
            ;;
    esac

    # 5. Nothing inside changed within the threshold (bounded walk)
    local stale_rc=0
    _orphan_path_is_stale "$directory_path" "$ORPHAN_AGE_THRESHOLD" || stale_rc=$?
    [[ $stale_rc -eq 0 ]] || return "$stale_rc"

    # 6. Slow path: mdfind fallback with in-memory caching (Bash 3.2 compatible)
    # This catches apps installed in non-standard locations
    if mole_is_reverse_dns_bundle_id "$bundle_id"; then
        local _cache_rc=0
        _mdfind_cache_check "$bundle_id" || _cache_rc=$?
        if [[ $_cache_rc -eq 0 ]]; then
            return 1
        elif [[ $_cache_rc -eq 2 ]]; then
            # Capture mdfind's own exit code, not head's: on timeout (124)
            # the piped form yielded empty output and was cached as "not
            # installed", so a transient Spotlight stall marked a live app as
            # an orphan and deleted its data. On timeout/error, keep the app
            # and do not poison the cache. Returning 124 here used to cancel
            # the rest of `mo clean` (#1584). A signal still cancels.
            local app_exists _mdfind_rc=0
            app_exists=$(run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" mdfind "kMDItemCFBundleIdentifier == '$bundle_id'" 2> /dev/null) || _mdfind_rc=$?
            if [[ $_mdfind_rc -ge 128 ]]; then
                return "$_mdfind_rc"
            elif [[ $_mdfind_rc -ne 0 ]]; then
                return 1
            elif [[ -n "$app_exists" ]]; then
                _mdfind_cache_store "$bundle_id" "true"
                return 1
            else
                _mdfind_cache_store "$bundle_id" "false"
            fi
        fi
    fi

    # All checks passed - this is an orphan
    return 0
}

# Returns 0 only when the whole path was read and nothing in it changed within
# the given days. Writing a file leaves its directory's own mtime alone, so the
# walk covers every entry. find passes over a directory it cannot search and
# still exits 0, so one counts as a match; only a directory this user does not
# own, has no owner search bit on, or that carries an ACL pays for the test
# process. A walk that fails, times out or finds the section's walk budget spent
# returns 1, keeping the path; an interrupt returns its signal status. Only walk
# time spends the budget, not sizing or removal between walks.
_orphan_path_is_stale() {
    local path="$1"
    local age_days="$2"
    local recent_entry="" walk_rc=0 walk_timeout="" walk_started=$SECONDS
    local budget_left="${_ORPHAN_AGE_WALK_BUDGET_LEFT:-}"
    if ! walk_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
        "${budget_left:+$((SECONDS + budget_left))}"); then
        debug_log "Keeping orphan candidate, age walk budget spent: $path"
        return 1
    fi
    recent_entry=$(run_with_timeout "$walk_timeout" "$FIND_BSD" "$path" \
        \( -mmin "-$((age_days * 1440))" -o \
        \( -type d \( ! -uid "$UID" -o ! -perm -u+x -o -acl \) ! -exec /bin/test -x {} \; \) \) \
        -print -quit 2> /dev/null) || walk_rc=$?
    [[ -z "$budget_left" ]] ||
        _ORPHAN_AGE_WALK_BUDGET_LEFT=$((budget_left - (SECONDS - walk_started)))
    [[ $walk_rc -lt 128 ]] || return "$walk_rc"
    if [[ $walk_rc -ne 0 ]]; then
        debug_log "Keeping orphan candidate, age walk status $walk_rc: $path"
        return 1
    fi
    [[ -z "$recent_entry" ]]
}

is_claude_vm_bundle_orphaned() {
    local vm_bundle_path="$1"
    local installed_bundles="$2"
    local claude_bundle_id="com.anthropic.claudefordesktop"

    [[ -d "$vm_bundle_path" ]] || return 1

    # Extra guard in case the running-app scan missed Claude Desktop. A probe
    # that cannot tell keeps the bundle here too, not only at the final sink.
    local claude_state=0
    mole_pgrep_any -x "Claude" || claude_state=$?
    [[ $claude_state -eq 1 ]] || return 1

    if grep -Fxq "$claude_bundle_id" "$installed_bundles" 2> /dev/null; then
        return 1
    fi

    local stale_rc=0
    _orphan_path_is_stale "$vm_bundle_path" "$CLAUDE_VM_ORPHAN_AGE_THRESHOLD" || stale_rc=$?
    [[ $stale_rc -eq 0 ]] || return "$stale_rc"

    local _cache_rc=0
    _mdfind_cache_check "$claude_bundle_id" || _cache_rc=$?
    if [[ $_cache_rc -eq 0 ]]; then
        return 1
    elif [[ $_cache_rc -eq 2 ]]; then
        # On mdfind timeout/error keep the app (see is_bundle_orphaned).
        local app_exists _mdfind_rc=0
        app_exists=$(run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" mdfind "kMDItemCFBundleIdentifier == '$claude_bundle_id'" 2> /dev/null) || _mdfind_rc=$?
        if [[ $_mdfind_rc -ge 128 ]]; then
            return "$_mdfind_rc"
        elif [[ $_mdfind_rc -ne 0 ]]; then
            return 1
        elif [[ -n "$app_exists" ]]; then
            _mdfind_cache_store "$claude_bundle_id" "true"
            return 1
        fi
        _mdfind_cache_store "$claude_bundle_id" "false"
    fi

    return 0
}

orphan_cleanup_candidate_identity() {
    local path="$1"
    run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        "$STAT_BSD" -f%d:%i:%m "$path" < /dev/null 2> /dev/null
}

# Capture one coherent deletion capability for a candidate. The mtime check
# preserves the existing "unchanged since discovery" contract, while the
# parent and target identities are passed through safe_clean_guarded into
# safe_remove's final sink check.
orphan_cleanup_candidate_snapshot() {
    local path="$1"
    _ORPHAN_CANDIDATE_IDENTITY=""
    _ORPHAN_CANDIDATE_PARENT=""
    _ORPHAN_CANDIDATE_PARENT_ID=""
    _ORPHAN_CANDIDATE_TARGET_ID=""

    _mole_snapshot_path_identity "$path" || return 1
    local snapshot_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
    local snapshot_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
    local snapshot_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
    local identity=""
    local identity_rc=0
    identity=$(orphan_cleanup_candidate_identity "$path") || identity_rc=$?
    mole_rc_timeout_or_signal "$identity_rc" && return "$identity_rc"
    [[ $identity_rc -eq 0 && "${identity%:*}" == "$snapshot_target_id" ]] || return 1

    _ORPHAN_CANDIDATE_IDENTITY="$identity"
    _ORPHAN_CANDIDATE_PARENT="$snapshot_parent"
    _ORPHAN_CANDIDATE_PARENT_ID="$snapshot_parent_id"
    _ORPHAN_CANDIDATE_TARGET_ID="$snapshot_target_id"
}

# Dynamic inputs are set immediately around safe_clean_guarded below. Recheck
# both the exact object and current app presence after every size probe, without
# trusting the negative mdfind cache used during the broad discovery pass.
orphan_cleanup_candidate_still_eligible() {
    local path="$1"
    local age_days="$ORPHAN_AGE_THRESHOLD"

    if [[ "${_ORPHAN_CLEANUP_KIND:-bundle}" == "claude" ]]; then
        local process_rc=0
        pgrep -x "Claude" > /dev/null 2>&1 || process_rc=$?
        mole_rc_timeout_or_signal "$process_rc" && return "$process_rc"
        [[ $process_rc -eq 1 ]] || return 1
        age_days="$CLAUDE_VM_ORPHAN_AGE_THRESHOLD"
    fi
    _orphan_path_is_stale "$path" "$age_days" || return $?

    local resolver_rc=0
    bundle_has_installed_app "${_ORPHAN_CLEANUP_BUNDLE_ID:-}" \
        "$((SECONDS + MOLE_TIMEOUT_MEDIUM_PROBE_SEC))" || resolver_rc=$?
    mole_rc_timeout_or_signal "$resolver_rc" && return "$resolver_rc"
    # Resolver 0 means installed or unknown; only an exact 1 authorizes cleanup.
    [[ $resolver_rc -eq 1 ]] || return 1

    local _ORPHAN_CANDIDATE_IDENTITY=""
    local _ORPHAN_CANDIDATE_PARENT=""
    local _ORPHAN_CANDIDATE_PARENT_ID=""
    local _ORPHAN_CANDIDATE_TARGET_ID=""
    local snapshot_rc=0
    orphan_cleanup_candidate_snapshot "$path" || snapshot_rc=$?
    mole_rc_timeout_or_signal "$snapshot_rc" && return "$snapshot_rc"
    [[ $snapshot_rc -eq 0 ]] || return 1
    [[ "$_ORPHAN_CANDIDATE_IDENTITY" == "${_ORPHAN_CLEANUP_EXPECTED_IDENTITY:-}" ]] || return 1
    [[ "$_ORPHAN_CANDIDATE_PARENT" == "${_ORPHAN_CLEANUP_EXPECTED_PARENT:-}" ]] || return 1
    [[ "$_ORPHAN_CANDIDATE_PARENT_ID" == "${_ORPHAN_CLEANUP_EXPECTED_PARENT_ID:-}" ]] || return 1
    [[ "$_ORPHAN_CANDIDATE_TARGET_ID" == "${_ORPHAN_CLEANUP_EXPECTED_TARGET_ID:-}" ]] || return 1

    _MOLE_SAFE_CLEAN_BOUND_PATH="$path"
    _MOLE_SAFE_CLEAN_EXPECTED_PARENT="$_ORPHAN_CANDIDATE_PARENT"
    _MOLE_SAFE_CLEAN_EXPECTED_PARENT_ID="$_ORPHAN_CANDIDATE_PARENT_ID"
    _MOLE_SAFE_CLEAN_EXPECTED_TARGET_ID="$_ORPHAN_CANDIDATE_TARGET_ID"
    return 0
}

readonly _MOLE_CLAUDE_DESKTOP_ID="com.anthropic.claudefordesktop"
readonly -a _MOLE_CLAUDE_REVIEW_PATHS=(
    "Library/Application Support/Claude"
    "Library/Caches/$_MOLE_CLAUDE_DESKTOP_ID"
    "Library/Logs/Claude"
    "Library/Preferences/$_MOLE_CLAUDE_DESKTOP_ID.plist"
)

# One stat call ties the bundle, plist and executable to the inspected
# generation. Do not run the executable or accept linked bundle members.
readonly _MOLE_CLAUDE_STAT_FORMAT='%d:%i:%.9Fm:%.9Fc:%z:%p'
_mole_claude_bundle_identity() {
    local app="$1" executable="$2" plist="$1/Contents/Info.plist"
    local ancestor="$app"
    while [[ -n "$ancestor" ]]; do
        [[ ! -L "$ancestor" ]] || return 1
        ancestor="${ancestor%/*}"
    done
    [[ -d "$app" && ! -L "$app" && ! -L "$app/Contents" && ! -L "$app/Contents/MacOS" &&
        -f "$plist" && ! -L "$plist" && -f "$executable" && -x "$executable" && ! -L "$executable" ]] || return 1
    "$STAT_BSD" -f "$_MOLE_CLAUDE_STAT_FORMAT" -- "$app" "$plist" "$executable" 2> /dev/null
}

_mole_claude_desktop_can_clean() {
    [[ -n "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]] || return 0
    [[ -n "$_MOLE_CLAUDE_APP" ]] || return 1
    local stamp="" rc=0
    stamp=$(_mole_claude_bundle_identity "$_MOLE_CLAUDE_APP" "$_MOLE_CLAUDE_EXECUTABLE") || rc=$?
    if [[ $rc -eq 0 && -n "$stamp" && "$stamp" == "$_MOLE_CLAUDE_APP_ID" ]]; then
        return 0
    fi
    _MOLE_CLAUDE_APP=""
    mole_rc_signal "$rc" && _mole_record_clean_cancellation "$rc"
    return 1
}

# Exact Claude Desktop roots and descendants in an active clean run.
_mole_claude_desktop_path() {
    [[ -n "${_MOLE_CLAUDE_REVIEW_ROOTS[0]:-}" ]] || return 1
    local lower_path="${1%/}" root
    case "$lower_path" in
        *//* | */./* | */. | /System/Volumes/Data/*)
            lower_path=$(_mole_normalize_deletion_policy_path "$lower_path")
            ;;
    esac
    mole_ascii_lowercase lower_path "$lower_path"
    for root in "${_MOLE_CLAUDE_REVIEW_ROOTS[@]}"; do
        [[ "$lower_path" != "$root" && "$lower_path" != "$root/"* ]] || return 0
    done
    return 1
}

# Used only at Claude-capable business entry points.
_mole_claude_desktop_candidate_allowed() {
    ! _mole_claude_desktop_path "$1" || _mole_claude_desktop_can_clean
}

_mole_claude_desktop_final_guard() {
    local previous="${_MOLE_CLAUDE_PREVIOUS_FINAL_GUARD:-}"
    if [[ -n "$previous" ]] && declare -F "$previous" > /dev/null; then
        "$previous" "$@" || return $?
    fi
    _mole_claude_desktop_can_clean
}

_claude_app_root_stamps() {
    local root stamp rc
    for root in "${_MOLE_BUNDLE_RESOLVER_APP_ROOTS[@]}"; do
        rc=0
        stamp=$(LC_ALL=C run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
            "$STAT_BSD" -f '%HT:%d:%i:%.9Fm:%.9Fc' -- "$root" 2>&1 < /dev/null) || rc=$?
        mole_rc_signal "$rc" && return "$rc"
        case "$rc:$stamp" in
            0:Directory:*) printf '%s\n' "$stamp" ;;
            1:*": No such file or directory") printf '%s\n' missing ;;
            *) return 1 ;;
        esac
    done
}

# Only a physical, unstaged APPL with its declared executable can authorize
# the existing cleanup. A seen ID without this proof still vetoes the report.
_claude_bind_install() {
    local app="$1" plist="$1/Contents/Info.plist"
    local before metadata metadata_id executable stamp
    [[ "$app" == /* ]] || return 1
    case "/${app#"$HOME"/}" in
        */Caskroom/* | */.*/* | */.*.[aA][pP][pP] | */'('* | */'（'* | *.[aA][pP][pP]/*) return 1 ;;
    esac
    [[ $(cd -P -- "$app" 2> /dev/null && pwd -P) == "$app" && ! -L "$app/Contents" && ! -L "$plist" ]] || return 1
    before=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "$STAT_BSD" -f "$_MOLE_CLAUDE_STAT_FORMAT" -- "$app" "$plist") || return $?
    metadata=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
        -c 'Print :CFBundlePackageType' -c 'Print :CFBundleExecutable' "$plist" 2> /dev/null) || return $?
    mole_ascii_lowercase metadata_id "${metadata%%$'\n'*}"
    [[ "$metadata_id" == "$_MOLE_CLAUDE_DESKTOP_ID" && "$metadata" == *$'\nAPPL\n'* ]] || return 1
    executable="${metadata#*$'\nAPPL\n'}"
    case "$executable" in "" | . | .. | */* | *[[:cntrl:]]*) return 1 ;; esac
    executable="$app/Contents/MacOS/$executable"
    stamp=$(_mole_claude_bundle_identity "$app" "$executable") || return $?
    [[ "${stamp%$'\n'*}" == "$before" ]] || return 1
    _MOLE_CLAUDE_APP="$app"
    _MOLE_CLAUDE_EXECUTABLE="$executable"
    _MOLE_CLAUDE_APP_ID="$stamp"
}

prepare_claude_desktop_cleanup() {
    local path lower home rc=0 need_scan=false
    _mole_lower_home home
    for path in "${_MOLE_CLAUDE_REVIEW_PATHS[@]}"; do
        mole_ascii_lowercase lower "$path"
        _MOLE_CLAUDE_REVIEW_ROOTS+=("$home/$lower")
        [[ ! -e "$HOME/$path" || -L "$HOME/$path" ]] || need_scan=true
    done
    [[ "$need_scan" == true ]] || return 0
    local roots_before
    roots_before=$(_claude_app_root_stamps) || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 ]] || return 0

    bundle_has_installed_app "$_MOLE_CLAUDE_DESKTOP_ID" \
        "$((SECONDS + ${MOLE_TIMEOUT_HINT_SCAN_SEC%%.*}))" _claude_bind_install || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -ne 1 ]] || _MOLE_CLAUDE_ROOT_STAMP="$roots_before"
    return 0
}

report_claude_desktop_leftovers() {
    [[ -n "${_MOLE_CLAUDE_ROOT_STAMP:-}" ]] || return 0
    local rc=0 hit running roots_after heading=false path
    hit=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" mdfind \
        "kMDItemCFBundleIdentifier == '$_MOLE_CLAUDE_DESKTOP_ID'c" < /dev/null 2>&1) || rc=$?
    [[ -n "$hit" || $rc -ne 0 ]] || mole_spotlight_answers_bundle_queries || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 && -z "$hit" ]] || return 0
    running=$(run_with_timeout "$MOLE_TIMEOUT_SHORT_QUERY_SEC" lsappinfo list 2> /dev/null < /dev/null) || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 ]] || return 0
    /usr/bin/grep -Fqi -- '"CFBundleIdentifier"="'"$_MOLE_CLAUDE_DESKTOP_ID"'"' <<< "$running" || rc=$?
    [[ $rc -eq 1 ]] || return 0
    rc=0
    roots_after=$(_claude_app_root_stamps) || rc=$?
    mole_rc_signal "$rc" && return "$rc"
    [[ $rc -eq 0 && "$roots_after" == "$_MOLE_CLAUDE_ROOT_STAMP" ]] || return 0

    for path in "${_MOLE_CLAUDE_REVIEW_PATHS[@]}"; do
        path="$HOME/$path"
        [[ -e "$path" && ! -L "$path" ]] || continue
        if [[ "$heading" == false ]]; then
            note_activity
            mole_review_row "Claude Desktop leftovers · Review only"
            heading=true
        fi
        printf '    '
        format_path_link "$path"
        printf '\n'
    done
    return 0
}

# Orphaned app data sweep.
clean_orphaned_app_data() {
    if ! ls "$HOME/Library/Caches" > /dev/null 2>&1; then
        stop_section_spinner
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Skipped: No permission to access Library folders"
        note_activity
        return 0
    fi
    start_section_spinner "Scanning installed apps..."
    local installed_bundles=""
    local scan_status=0
    # Explicit if-not capture keeps the graceful skip below reachable even for
    # a caller running with errexit enabled; a bare call would abort the shell
    # before the skip message prints.
    if ! installed_bundles=$(create_temp_file); then
        scan_status=1
    fi
    if [[ $scan_status -eq 0 && -n "$installed_bundles" ]]; then
        if ! scan_installed_apps "$installed_bundles"; then
            scan_status=1
        fi
    fi
    if [[ $scan_status -ne 0 || -z "$installed_bundles" ]]; then
        stop_section_spinner
        local scan_detail="${MOLE_APP_SCAN_FAILURE_DETAIL:-}"
        if [[ -n "$scan_detail" ]]; then
            printf '  %b Skipped: Unable to scan installed applications (%s)\n' \
                "${GRAY}${ICON_WARNING}${NC}" "$scan_detail"
        else
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Skipped: Unable to scan installed applications"
        fi
        note_activity
        return 0
    fi
    stop_section_spinner
    local app_count=$(wc -l < "$installed_bundles" 2> /dev/null | tr -d ' ')
    debug_log "Found $app_count active/installed apps"
    local orphaned_count=0
    local total_orphaned_kb=0
    local _ORPHAN_AGE_WALK_BUDGET_LEFT="$ORPHAN_AGE_WALK_BUDGET_SEC"
    start_section_spinner "Scanning orphaned app resources..."

    # The bundle name may vary across versions; only vm_bundles holds the VM.
    local claude_vm_root="$HOME/Library/Application Support/Claude/vm_bundles"
    if [[ -d "$claude_vm_root" ]] && ! _mole_claude_desktop_path "$claude_vm_root"; then
        local claude_scan_file=""
        claude_scan_file=$(create_temp_file) || {
            rm -f -- "$installed_bundles" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return 1
        }
        local claude_scan_rc=0
        run_with_timeout "$MOLE_TIMEOUT_HINT_SCAN_SEC" find "$claude_vm_root" \
            -mindepth 1 -maxdepth 1 -name "*.bundle" -type d -print0 \
            > "$claude_scan_file" 2> /dev/null || claude_scan_rc=$?
        if [[ $claude_scan_rc -ge 128 ]]; then
            rm -f -- "$claude_scan_file" 2> /dev/null || true  # SAFE: exact tracked temp file created above
            rm -f -- "$installed_bundles" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$claude_scan_rc"
        fi
        local claude_result_rc=0
        if [[ $claude_scan_rc -eq 0 ]]; then
            while IFS= read -r -d '' claude_vm_bundle; do
                local claude_orphan_rc=0
                is_claude_vm_bundle_orphaned \
                    "$claude_vm_bundle" "$installed_bundles" || claude_orphan_rc=$?
                if [[ $claude_orphan_rc -ge 128 ]]; then
                    claude_result_rc=$claude_orphan_rc
                    break
                elif [[ $claude_orphan_rc -eq 0 ]]; then
                    if is_path_whitelisted "$claude_vm_bundle"; then
                        debug_log "Skipping whitelisted orphan: $claude_vm_bundle"
                        continue
                    fi
                    local _ORPHAN_CANDIDATE_IDENTITY=""
                    local _ORPHAN_CANDIDATE_PARENT=""
                    local _ORPHAN_CANDIDATE_PARENT_ID=""
                    local _ORPHAN_CANDIDATE_TARGET_ID=""
                    local claude_vm_snapshot_rc=0
                    orphan_cleanup_candidate_snapshot \
                        "$claude_vm_bundle" || claude_vm_snapshot_rc=$?
                    if [[ $claude_vm_snapshot_rc -ge 128 ]]; then
                        claude_result_rc=$claude_vm_snapshot_rc
                        break
                    elif [[ $claude_vm_snapshot_rc -ne 0 || -z "$_ORPHAN_CANDIDATE_IDENTITY" ]]; then
                        continue
                    fi
                    local claude_vm_identity="$_ORPHAN_CANDIDATE_IDENTITY"
                    local claude_vm_parent="$_ORPHAN_CANDIDATE_PARENT"
                    local claude_vm_parent_id="$_ORPHAN_CANDIDATE_PARENT_ID"
                    local claude_vm_target_id="$_ORPHAN_CANDIDATE_TARGET_ID"
                    local claude_vm_size_kb
                    local claude_vm_size_rc=0
                    claude_vm_size_kb=$(get_path_size_kb "$claude_vm_bundle") || claude_vm_size_rc=$?
                    if [[ $claude_vm_size_rc -ge 128 ]]; then
                        claude_result_rc=$claude_vm_size_rc
                        break
                    fi
                    if [[ -n "$claude_vm_size_kb" && "$claude_vm_size_kb" != "0" ]]; then
                        local _ORPHAN_CLEANUP_EXPECTED_IDENTITY="$claude_vm_identity"
                        local _ORPHAN_CLEANUP_EXPECTED_PARENT="$claude_vm_parent"
                        local _ORPHAN_CLEANUP_EXPECTED_PARENT_ID="$claude_vm_parent_id"
                        local _ORPHAN_CLEANUP_EXPECTED_TARGET_ID="$claude_vm_target_id"
                        local _ORPHAN_CLEANUP_BUNDLE_ID="com.anthropic.claudefordesktop"
                        local _ORPHAN_CLEANUP_KIND="claude"
                        local claude_clean_rc=0
                        safe_clean_guarded orphan_cleanup_candidate_still_eligible \
                            "$claude_vm_bundle" \
                            "Orphaned Claude workspace VM" || claude_clean_rc=$?
                        if mole_rc_timeout_or_signal "$claude_clean_rc"; then
                            claude_result_rc=$claude_clean_rc
                            break
                        elif [[ $claude_clean_rc -eq 0 ]]; then
                            orphaned_count=$((orphaned_count + 1))
                            total_orphaned_kb=$((total_orphaned_kb + claude_vm_size_kb))
                        fi
                    fi
                fi
            done < "$claude_scan_file"
        fi
        rm -f -- "$claude_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        if [[ $claude_result_rc -ne 0 ]]; then
            rm -f -- "$installed_bundles" 2> /dev/null || true # SAFE: exact tracked temp file created above
            return "$claude_result_rc"
        fi
    fi

    # CRITICAL: NEVER add LaunchAgents or LaunchDaemons (breaks login items/startup apps).
    # CRITICAL: NEVER add Containers/ (managed by containermanagerd, stubs expected).
    # CRITICAL: NEVER add Application Scripts/ (could break Shortcuts/Automator workflows).
    # CRITICAL: NEVER add Group Containers/ (TeamID.BundleID names cause false-positive orphan checks).
    local -a resource_types=(
        "$HOME/Library/Caches|Caches|com.*:org.*:net.*:io.*"
        "$HOME/Library/Logs|Logs|com.*:org.*:net.*:io.*"
        "$HOME/Library/Saved Application State|States|*.savedState"
    )
    for resource_type in "${resource_types[@]}"; do
        IFS='|' read -r base_path label patterns <<< "$resource_type"
        if [[ ! -d "$base_path" ]]; then
            continue
        fi
        if ! ls "$base_path" > /dev/null 2>&1; then
            continue
        fi
        local -a file_patterns=()
        IFS=':' read -ra pattern_arr <<< "$patterns"
        for pat in "${pattern_arr[@]}"; do
            file_patterns+=("$base_path/$pat")
        done
        if [[ ${#file_patterns[@]} -gt 0 ]]; then
            local _nullglob_state
            _nullglob_state=$(shopt -p nullglob || true)
            shopt -s nullglob
            for item_path in "${file_patterns[@]}"; do
                local iteration_count=0
                local old_ifs=$IFS
                IFS=$'\n'
                local -a matches=()
                # shellcheck disable=SC2206
                matches=($item_path)
                IFS=$old_ifs
                if [[ ${#matches[@]} -eq 0 ]]; then
                    continue
                fi
                for match in "${matches[@]}"; do
                    [[ -e "$match" ]] || continue
                    _mole_claude_desktop_path "$match" && continue
                    iteration_count=$((iteration_count + 1))
                    if [[ $iteration_count -gt $MOLE_MAX_ORPHAN_ITERATIONS ]]; then
                        break
                    fi
                    local bundle_id="${match##*/}"
                    bundle_id="${bundle_id%.savedState}"
                    bundle_id="${bundle_id%.binarycookies}"
                    bundle_id="${bundle_id%.plist}"
                    local orphan_rc=0
                    is_bundle_orphaned "$bundle_id" "$match" "$installed_bundles" || orphan_rc=$?
                    if [[ $orphan_rc -ge 128 ]]; then
                        rm -f -- "$installed_bundles" 2> /dev/null || true # SAFE: exact tracked temp file created above
                        return "$orphan_rc"
                    elif [[ $orphan_rc -eq 0 ]]; then
                        if is_path_whitelisted "$match"; then
                            debug_log "Skipping whitelisted orphan: $match"
                            continue
                        fi
                        local _ORPHAN_CANDIDATE_IDENTITY=""
                        local _ORPHAN_CANDIDATE_PARENT=""
                        local _ORPHAN_CANDIDATE_PARENT_ID=""
                        local _ORPHAN_CANDIDATE_TARGET_ID=""
                        local candidate_snapshot_rc=0
                        orphan_cleanup_candidate_snapshot \
                            "$match" || candidate_snapshot_rc=$?
                        if [[ $candidate_snapshot_rc -ge 128 ]]; then
                            rm -f -- "$installed_bundles" 2> /dev/null || true # SAFE: exact tracked temp file created above
                            return "$candidate_snapshot_rc"
                        elif [[ $candidate_snapshot_rc -ne 0 || -z "$_ORPHAN_CANDIDATE_IDENTITY" ]]; then
                            continue
                        fi
                        local candidate_identity="$_ORPHAN_CANDIDATE_IDENTITY"
                        local candidate_parent="$_ORPHAN_CANDIDATE_PARENT"
                        local candidate_parent_id="$_ORPHAN_CANDIDATE_PARENT_ID"
                        local candidate_target_id="$_ORPHAN_CANDIDATE_TARGET_ID"
                        local size_kb
                        local size_rc=0
                        size_kb=$(get_path_size_kb "$match") || size_rc=$?
                        if [[ $size_rc -ge 128 ]]; then
                            rm -f -- "$installed_bundles" 2> /dev/null || true # SAFE: exact tracked temp file created above
                            return "$size_rc"
                        fi
                        if [[ -z "$size_kb" || "$size_kb" == "0" ]]; then
                            continue
                        fi
                        local _ORPHAN_CLEANUP_EXPECTED_IDENTITY="$candidate_identity"
                        local _ORPHAN_CLEANUP_EXPECTED_PARENT="$candidate_parent"
                        local _ORPHAN_CLEANUP_EXPECTED_PARENT_ID="$candidate_parent_id"
                        local _ORPHAN_CLEANUP_EXPECTED_TARGET_ID="$candidate_target_id"
                        local _ORPHAN_CLEANUP_BUNDLE_ID="$bundle_id"
                        local _ORPHAN_CLEANUP_KIND="bundle"
                        local clean_rc=0
                        safe_clean_guarded orphan_cleanup_candidate_still_eligible \
                            "$match" "Orphaned $label: $bundle_id" || clean_rc=$?
                        if mole_rc_timeout_or_signal "$clean_rc"; then
                            rm -f -- "$installed_bundles" 2> /dev/null || true # SAFE: exact tracked temp file created above
                            return "$clean_rc"
                        elif [[ $clean_rc -eq 0 ]]; then
                            orphaned_count=$((orphaned_count + 1))
                            total_orphaned_kb=$((total_orphaned_kb + size_kb))
                        fi
                    fi
                done
            done
            # eval: restore shopt state captured by $(shopt -p)
            eval "$_nullglob_state"
        fi
    done
    stop_section_spinner
    if [[ $orphaned_count -gt 0 ]]; then
        local orphaned_human
        orphaned_human=$(bytes_to_human_kb "$total_orphaned_kb")
        if [[ "${DRY_RUN:-false}" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Would clean $(mole_count_label "$orphaned_count" item), about ${orphaned_human}"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Cleaned $(mole_count_label "$orphaned_count" item), about ${orphaned_human}"
        fi
        note_activity
    fi
    rm -f "$installed_bundles"
}

# The bare-helper pass runs only where this root exists. A function rather
# than an inline test so Bats can reach the pass on runners without the
# folder (GitHub's); the scan root itself stays the literal system path.
_privileged_helper_root_exists() {
    [[ -d /Library/PrivilegedHelperTools ]]
}

# A helper an app shipped validates as Developer ID. One a user built on this
# Mac (clang plus a hand-written LaunchDaemon, an ad-hoc or self-signed
# signature, a personal Apple Development certificate) has no parent app to
# go missing, so it is never an orphan. A Team ID alone is not proof:
# development certificates carry one too. 0 signed, 1 unproven, 124 or a
# signal status when the probe was cut short.
_privileged_helper_is_developer_id_signed() {
    local binary="$1"
    local deadline_seconds="${2:-}"
    local verify_timeout="$MOLE_TIMEOUT_QUICK_DETECT_SEC"
    local verify_rc=0
    verify_timeout=$(_mole_timeout_with_deadline "$verify_timeout" "$deadline_seconds") || verify_rc=$?
    [[ $verify_rc -eq 0 ]] || return "$verify_rc"
    [[ -x /usr/bin/codesign ]] || return 1
    run_with_timeout "$verify_timeout" /usr/bin/codesign --verify \
        -R='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' \
        "$binary" < /dev/null > /dev/null 2>&1 || verify_rc=$?
    if mole_rc_timeout_or_signal "$verify_rc"; then
        return "$verify_rc"
    fi
    [[ $verify_rc -eq 0 ]]
}

_privileged_helper_bundle_id_from_binary() {
    local binary="$1"
    local deadline_seconds="${2:-}"
    local helper_bundle_id=""

    case "$binary" in
        /Library/PrivilegedHelperTools/*.bundle/Contents/MacOS/*)
            local helper_bundle_dir info_plist
            helper_bundle_dir="${binary%/Contents/MacOS/*}"
            info_plist="$helper_bundle_dir/Contents/Info.plist"
            local plist_timeout="$MOLE_TIMEOUT_QUICK_DETECT_SEC"
            local plist_rc=0
            if [[ -n "$deadline_seconds" ]]; then
                plist_timeout=$(_mole_timeout_with_deadline "$plist_timeout" \
                    "$deadline_seconds") || plist_rc=$?
            fi
            if [[ $plist_rc -eq 0 ]]; then
                if declare -F plutil > /dev/null 2>&1; then
                    helper_bundle_id=$(plutil -extract CFBundleIdentifier raw \
                        "$info_plist" 2> /dev/null) || plist_rc=$?
                else
                    helper_bundle_id=$(run_with_timeout "$plist_timeout" plutil \
                        -extract CFBundleIdentifier raw "$info_plist" 2> /dev/null) || plist_rc=$?
                fi
            fi
            mole_rc_timeout_or_signal "$plist_rc" && return "$plist_rc"
            [[ -n "$helper_bundle_id" ]] || helper_bundle_id=$(basename "$helper_bundle_dir" .bundle)
            ;;
        *)
            helper_bundle_id=$(basename "$binary")
            helper_bundle_id="${helper_bundle_id%.plist}"
            ;;
    esac

    printf '%s\n' "$helper_bundle_id"
}

# Device-management, endpoint-security and VPN services keep running when their
# app looks gone (an MDM profile, a half-removed agent, a VPN daemon), and only
# the vendor's own tool may remove them. Never an orphan, matching Mole Mac.
_orphan_service_vendor_protected() {
    local identity token
    for identity in "$@"; do
        [[ -n "$identity" ]] || continue
        mole_ascii_lowercase identity "$identity"
        # The second and third rows are the vendors uninstall sends to their own
        # uninstallers, as Mole Mac's startup markers list them (2026-11-27):
        # Avast and AVG by their hub ids, since a bare "avast" would cover Avast
        # Secure Browser; Trend Micro and Cisco by product id, so Cleaner One
        # Pro and Webex are judged like any other app.
        for token in mdm jamf crowdstrike sentinelone carbonblack defender eset sophos \
            littlesnitch tailscale wireguard protonvpn nordvpn mullvad surge clash mihomo \
            puppetlabs puppethelper com.puppet. com.google.santa com.northpolesec.santa \
            com.objective-see. kandji mosyle addigy com.microsoft.intune malwarebytes \
            com.avast.aafm com.avast.avast com.avast.hub com.avg.hub avgantivirus \
            kaspersky intego com.trendmicro.tmsm com.trendmicro.icore com.alibaba.security. \
            teamviewer com.sentinel-labs. com.paloaltonetworks. com.cisco.anyconnect \
            com.cisco.secureclient; do
            [[ "$identity" == *"$token"* ]] && return 0
        done
    done
    return 1
}

# Clean orphaned system-level services (LaunchDaemons, LaunchAgents, PrivilegedHelperTools)
# These are left behind when apps are uninstalled but their system services remain
clean_orphaned_system_services() {
    [[ "${SYSTEM_CLEAN:-true}" == "true" ]] || return 0
    # Requires sudo
    if [[ "${MOLE_TEST_MODE:-0}" == "1" || "${MOLE_TEST_NO_AUTH:-0}" == "1" ]]; then
        return 0
    fi
    local service_cleanup_deadline=$((SECONDS + 60))
    local service_auth_rc=0
    local service_auth_timeout=""
    service_auth_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
        "$service_cleanup_deadline") || service_auth_rc=$?
    if [[ $service_auth_rc -eq 0 ]]; then
        _mole_bounded_sudo "$service_auth_timeout" \
            -n true < /dev/null 2> /dev/null || service_auth_rc=$?
    fi
    if mole_rc_timeout "$service_auth_rc"; then
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Orphaned system services · ${GRAY}authorization check timed out, skipped cleanup${NC}"
        note_activity
        return 0
    elif [[ $service_auth_rc -ge 128 ]]; then
        return "$service_auth_rc"
    fi
    [[ $service_auth_rc -eq 0 ]] || return 0

    start_section_spinner "Scanning orphaned system services..."

    local orphaned_count=0
    local orphan_spotlight_answers=""
    local -a orphaned_files=()
    local -a orphaned_identities=()
    local -a orphaned_parents=()
    local -a orphaned_parent_ids=()
    local -a orphaned_target_ids=()
    # Force-protect list: if a plist's bundle ID matches one of these patterns AND
    # the associated app IS installed, skip removal even if the binary appears missing.
    # Format: "bundle_id_glob:pipe-separated app paths"
    # NOTE: This list is now purely protective. Generic binary-existence detection
    # (below) handles discovery; this list prevents false positives for known apps.
    local -a known_protect_patterns=(
        # Sogou Input Method
        "com.sogou.*:/Library/Input Methods/SogouInput.app"
        # ClashX
        "com.west2online.ClashX.*:/Applications/ClashX.app"
        # ClashMac
        "com.clashmac.*:/Applications/ClashMac.app"
        # Nektony App Cleaner
        "com.nektony.AC*:/Applications/App Cleaner & Uninstaller.app"
        # i4tools (爱思助手)
        "cn.i4tools.*:/Applications/i4Tools.app"
        # MacPaw CleanMyMac X / CleanMyMac (MAS and direct)
        "com.macpaw.CleanMyMac*:/Applications/CleanMyMac X.app"
        # Wireshark Foundation – ChmodBPF daemon
        "org.wireshark.ChmodBPF:/Applications/Wireshark.app"
        # Zoom Video Communications – daemon, updater agents, PrivilegedHelperTool
        "us.zoom.*:/Applications/zoom.us.app"
        # remot3.it / Remote.It – CLI daemon
        "it.remote.cli:/Applications/Remote.It.app"
        # Docker – system socket and vmnetd helpers (Docker.app manages these)
        "com.docker.*:/Applications/Docker.app"
        # NetBird / Wiretrustee – CLI-managed daemon (binary in /usr/local/bin)
        "netbird:/usr/local/bin/netbird"
        # OpenCore Legacy Patcher – its .pkg installs the app under
        # /Library/Application Support/Dortania and only symlinks it into
        # /Applications, so the installed-app scan misses it. See #2459.
        "com.dortania.opencore-legacy-patcher*:/Applications/OpenCore-Patcher.app|/Library/Application Support/Dortania/OpenCore-Patcher.app"
        # Intego (One, VirusBarrier, NetBarrier) – self-protecting AV whose
        # /Library/Intego tree is root-only readable; never treat its services
        # as orphans while any Intego install evidence exists. See #1188.
        "com.intego.*:/Library/Intego|/Applications/Intego|/Library/Application Support/Intego"
        # Symantec and Broadcom endpoint agents: a half-removed install leaves plists
        # whose program is gone beside daemons that still run, and only the vendor's
        # own uninstaller finishes that. Empty evidence = never an orphan.
        "com.symantec.*:"
        "com.broadcom.*:"
        # Microsoft AutoUpdate serves Edge, Teams, OneDrive and Defender too,
        # and lives outside every app root, so no installed app proves it.
        "com.microsoft.autoupdate.helper:"
        # Homebrew-managed services (managed by brew services, not .app bundles);
        # current Homebrew labels them sh.brew.<formula>, older ones homebrew.mxcl.<formula>
        "homebrew.mxcl.*:"
        "sh.brew.*:"
    )

    # Returns 0 (found/protected) when any app backing a system service is installed.
    # app_path may be a pipe-separated list of candidate .app paths; any match = protected.
    # An empty app_path always returns 0 (unconditionally protected).
    _system_service_app_exists() {
        local bundle_id="$1"
        local app_path_raw="$2"

        # Empty path = unconditionally protected (e.g. homebrew.mxcl.*)
        [[ -z "$app_path_raw" ]] && return 0

        # Split on '|' to support multi-app helpers (e.g. Cindori TEHelper).
        local _IFS_save="$IFS"
        IFS='|'
        # shellcheck disable=SC2206  # intentional word-split on '|' delimiter
        local -a app_paths=($app_path_raw)
        IFS="$_IFS_save"

        local _path
        for _path in "${app_paths[@]}"; do
            [[ -n "$_path" ]] || continue
            # Protect if the app path or binary exists
            [[ -d "$_path" || -e "$_path" ]] && return 0

            local app_name
            app_name=$(basename "$_path")
            case "$_path" in
                /Applications/*)
                    [[ -d "$HOME/Applications/$app_name" ]] && return 0
                    [[ -d "/Applications/Setapp/$app_name" ]] && return 0
                    ;;
                /Library/Input\ Methods/*)
                    [[ -d "$HOME/Library/Input Methods/$app_name" ]] && return 0
                    ;;
            esac
        done

        if mole_is_reverse_dns_bundle_id "$bundle_id"; then
            local _cache_rc=0
            _mdfind_cache_check "$bundle_id" || _cache_rc=$?
            if [[ $_cache_rc -eq 0 ]]; then
                return 0
            elif [[ $_cache_rc -eq 2 ]]; then
                # On mdfind timeout/error assume the app exists (return 0 =
                # installed here) so a transient Spotlight stall never flags a
                # live app's service/container as an orphan; do not cache.
                local app_found _mdfind_rc=0
                local mdfind_timeout=""
                mdfind_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
                    "$service_cleanup_deadline") || _mdfind_rc=$?
                if [[ $_mdfind_rc -eq 0 ]]; then
                    app_found=$(run_with_timeout "$mdfind_timeout" \
                        mdfind "kMDItemCFBundleIdentifier == '$bundle_id'" 2> /dev/null) || _mdfind_rc=$?
                fi
                if [[ $_mdfind_rc -ge 128 ]]; then
                    return "$_mdfind_rc"
                elif [[ $_mdfind_rc -ne 0 ]]; then
                    return 0
                elif [[ -n "$app_found" ]]; then
                    _mdfind_cache_store "$bundle_id" "true"
                    return 0
                fi
                _mdfind_cache_store "$bundle_id" "false"
            fi
        fi

        return 1
    }

    # Read a launchd program path from a system plist.
    # The plist itself was discovered with sudo, so read it with sudo too (the
    # caller already cleared a `sudo -n true` probe, so keep it non-interactive):
    # unreadable root-owned plists make PlistBuddy print a non-path "File Doesn't
    # Exist, Will Create..." message on stdout, which must never be treated as a
    # missing binary path.
    _plist_program_value() {
        local plist="$1"
        local key="$2"
        local value=""
        local plist_probe_rc=0
        local plist_probe_timeout=""
        plist_probe_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
            "$service_cleanup_deadline") || plist_probe_rc=$?
        if [[ $plist_probe_rc -eq 0 ]]; then
            value=$(_mole_bounded_sudo "$plist_probe_timeout" \
                -n /usr/libexec/PlistBuddy -c "Print :$key" "$plist" < /dev/null 2> /dev/null) || plist_probe_rc=$?
        fi

        if mole_rc_timeout_or_signal "$plist_probe_rc"; then
            return "$plist_probe_rc"
        fi
        [[ $plist_probe_rc -eq 0 ]] || return 1

        [[ -z "$value" ]] && return 1
        [[ "$value" != /* ]] && return 2

        printf '%s\n' "$value"
    }

    # Read the program binary from a plist. launchd runs Program when it is
    # present and uses ProgramArguments[0] only without it, so a Program that
    # is not an absolute path returns 2 instead of falling back to argv[0].
    # Prints the path; returns 1 if no usable absolute Program key found.
    _plist_binary_path() {
        local plist="$1"
        local binary=""
        local binary_probe_rc=0
        binary=$(_plist_program_value "$plist" "Program") || binary_probe_rc=$?
        if mole_rc_timeout_or_signal "$binary_probe_rc"; then
            return "$binary_probe_rc"
        fi
        [[ $binary_probe_rc -eq 2 ]] && return 2
        if [[ -z "$binary" ]]; then
            binary_probe_rc=0
            binary=$(_plist_program_value "$plist" "ProgramArguments:0") || binary_probe_rc=$?
            if mole_rc_timeout_or_signal "$binary_probe_rc"; then
                return "$binary_probe_rc"
            fi
        fi
        [[ -z "$binary" ]] && return 1
        printf '%s\n' "$binary"
    }

    # Confirm that a plist can be parsed at all. `_plist_binary_path` returns 1
    # both for a valid plist with no usable Program key and for an ordinary
    # PlistBuddy read failure, which is sufficient for discovery but not for a
    # sink-time proof that no registration references a helper.
    _plist_document_is_readable() {
        local plist="$1"
        local plist_probe_timeout=""
        local plist_probe_rc=0
        plist_probe_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
            "$service_cleanup_deadline") || plist_probe_rc=$?
        if [[ $plist_probe_rc -eq 0 ]]; then
            _mole_bounded_sudo "$plist_probe_timeout" \
                -n /usr/libexec/PlistBuddy -c "Print" "$plist" < /dev/null > /dev/null 2>&1 || plist_probe_rc=$?
        fi
        return "$plist_probe_rc"
    }

    # Returns 0 if the binary path is managed by a package manager or lives in a
    # system directory; these should never be treated as orphans even when missing.
    _is_package_managed_binary() {
        local binary="$1"
        case "$binary" in
            /usr/local/bin/* | /usr/local/sbin/* | \
                /opt/homebrew/bin/* | /opt/homebrew/sbin/* | \
                /opt/homebrew/opt/*/bin/* | /opt/homebrew/opt/*/sbin/* | \
                /usr/bin/* | /usr/sbin/* | /bin/* | /sbin/* | \
                /usr/libexec/*)
                return 0
                ;;
        esac
        return 1
    }

    # 0 when no installed app claims a live helper and Spotlight could have
    # found one outside the scanned roots; 1 when an app claims it or that
    # cannot be ruled out. A Spotlight that cannot find Finder answers no
    # bundle-id query, so its miss proves nothing (asked once per run).
    # Statuses of 128 and above are signals and are passed on.
    # A service named after an installed app is that app's: the label itself,
    # then each reverse-DNS prefix down to three parts
    # (com.bjango.istatmenus.agent, com.bjango.istatmenus). An update that
    # moved the program left iStat Menus' agent reading as an orphan while the
    # app ran (#2111). The answer comes from one installed-app list, read on
    # the first question of a run (warm from the App leftovers step), because
    # asking the resolver per prefix cost over a second each and spent the
    # section's budget. Returns 0 when an app owns the label or the list could
    # not be read, 1 when none does, and a signal status as it came.
    local orphan_app_index=""
    local orphan_app_index_state=""
    _orphan_service_label_has_installed_app() {
        local label="$1"
        if [[ -z "${orphan_app_index_state:-}" ]]; then
            orphan_app_index_state="unavailable"
            local index_rc=0
            if orphan_app_index=$(create_temp_file 2> /dev/null); then
                scan_installed_apps "$orphan_app_index" > /dev/null 2>&1 || index_rc=$?
                [[ $index_rc -ge 128 ]] && return "$index_rc"
                # A scan that succeeded is complete by its own contract, as
                # the App leftovers step reads it.
                [[ $index_rc -ne 0 ]] || orphan_app_index_state="ready"
            fi
        fi
        [[ "${orphan_app_index_state:-}" == "ready" ]] || return 0
        while :; do
            LC_ALL=C grep -Fxqi -- "$label" "${orphan_app_index:-}" 2> /dev/null && return 0
            label="${label%.*}"
            [[ "$label" == *.*.* ]] || return 1
        done
    }

    _live_helper_app_ruled_out() {
        local helper_bundle_id="$1"
        local label_owner_rc=0
        _orphan_service_label_has_installed_app "$helper_bundle_id" || label_owner_rc=$?
        [[ $label_owner_rc -ge 128 ]] && return "$label_owner_rc"
        [[ $label_owner_rc -eq 1 ]] || return 1
        local resolver_rc=0
        bundle_has_installed_app "$helper_bundle_id" \
            "$service_cleanup_deadline" || resolver_rc=$?
        [[ $resolver_rc -ge 128 ]] && return "$resolver_rc"
        [[ $resolver_rc -eq 1 ]] || return 1
        if [[ -z "${orphan_spotlight_answers:-}" ]]; then
            local spotlight_rc=0
            mole_spotlight_answers_bundle_queries "$service_cleanup_deadline" || spotlight_rc=$?
            [[ $spotlight_rc -ge 128 ]] && return "$spotlight_rc"
            orphan_spotlight_answers=$([[ $spotlight_rc -eq 0 ]] && echo yes || echo no)
        fi
        [[ "${orphan_spotlight_answers:-}" == "yes" ]]
    }

    # Generic plist orphan check: returns 0 if the plist is orphaned.
    # A plist is orphaned when:
    #   1. Its Program binary path is known and missing from disk, AND
    #   2. The binary is not in a package-manager / system directory, AND
    #   3. No protect pattern covers this bundle ID.
    _plist_is_orphaned() {
        local plist="$1"
        local bundle_id="$2"

        # Read the binary the plist points to.
        local binary=""
        local binary_path_rc=0
        binary=$(_plist_binary_path "$plist") || binary_path_rc=$?
        if mole_rc_timeout_or_signal "$binary_path_rc"; then
            return "$binary_path_rc"
        fi
        [[ $binary_path_rc -eq 0 ]] || return 1 # no Program key → skip

        # A standalone helper app is an owned service unit even while its
        # updater temporarily swaps the nested executable. Treat the verified
        # absolute Program shape itself as protection: absence of the leaf is
        # not proof that the registration is orphaned. This intentionally
        # prefers a stale plist false negative over deleting a live updater's
        # registration. See #1447.
        case "$binary" in
            /Library/PrivilegedHelperTools/*.[aA][pP][pP]/Contents/MacOS/*)
                return 1
                ;;
        esac

        # Check protect patterns before the binary probes: an installed helper
        # whose app cannot be resolved (Microsoft AutoUpdate serves products
        # outside every app root) would otherwise be called orphaned below.
        # A matching pattern declares the app as installed.
        local pattern_entry
        _orphan_service_vendor_protected "$bundle_id" "${binary##*/}" && return 1
        for pattern_entry in "${known_protect_patterns[@]}"; do
            local file_pattern="${pattern_entry%%:*}"
            local app_path="${pattern_entry#*:}"
            # shellcheck disable=SC2053
            [[ "$bundle_id" == $file_pattern ]] || continue
            local protect_rc=0
            _system_service_app_exists "$bundle_id" "$app_path" || protect_rc=$?
            if [[ $protect_rc -eq 0 ]]; then
                return 1
            elif [[ $protect_rc -ge 128 ]]; then
                return "$protect_rc"
            fi
            # Pattern matched and app is gone → don't protect (fall through).
            break
        done

        # Self-protecting software (Intego and similar antivirus / endpoint
        # agents) makes its install directories root-only readable, so an
        # unprivileged -e probe reports the daemon binary missing even though
        # it exists. The plist was discovered with sudo; re-probe the binary
        # with sudo before treating it as missing. See #1188.
        local binary_exists=false
        if [[ -e "$binary" ]]; then
            binary_exists=true
        else
            local binary_probe_rc=0
            local binary_probe_timeout=""
            binary_probe_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
                "$service_cleanup_deadline") || binary_probe_rc=$?
            if [[ $binary_probe_rc -eq 0 ]]; then
                _mole_bounded_sudo "$binary_probe_timeout" \
                    -n test -e "$binary" < /dev/null 2> /dev/null || binary_probe_rc=$?
            fi
            if [[ $binary_probe_rc -eq 0 ]]; then
                binary_exists=true
            elif [[ $binary_probe_rc -eq 1 ]]; then
                # Status 1 can also mean sudo authorization expired. Only a
                # live follow-up credential proves the path predicate was false.
                local binary_auth_rc=0
                local binary_auth_timeout=""
                binary_auth_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
                    "$service_cleanup_deadline") || binary_auth_rc=$?
                if [[ $binary_auth_rc -eq 0 ]]; then
                    _mole_bounded_sudo "$binary_auth_timeout" \
                        -n true < /dev/null 2> /dev/null || binary_auth_rc=$?
                fi
                if mole_rc_timeout_or_signal "$binary_auth_rc"; then
                    return "$binary_auth_rc"
                elif [[ $binary_auth_rc -ne 0 ]]; then
                    return 1
                fi
            else
                # Timeout/exec failure is unknown, never evidence of absence.
                if mole_rc_timeout_or_signal "$binary_probe_rc"; then
                    return "$binary_probe_rc"
                fi
                return 1
            fi
        fi

        # If the binary still exists, check if it's in PrivilegedHelperTools.
        # If so, verify the parent app is still installed. If the parent app
        # is gone, the binary itself is orphaned, so this plist is too. See #1082.
        if [[ "$binary_exists" == "true" ]]; then
            if [[ "$binary" == /Library/PrivilegedHelperTools/* ]]; then
                local helper_bundle_id
                local helper_id_rc=0
                helper_bundle_id=$(_privileged_helper_bundle_id_from_binary \
                    "$binary" "$service_cleanup_deadline") || helper_id_rc=$?
                if mole_rc_timeout_or_signal "$helper_id_rc"; then
                    return "$helper_id_rc"
                fi
                # Only a reverse-DNS helper id can be asked about its parent
                # app, the rule the bare-helper pass uses. A plain file name
                # (VendorCloudPrintUpdater) is no bundle id, so it always read
                # as "parent app gone" and a live KeepAlive daemon was offered.
                [[ "$helper_bundle_id" =~ ^(com|org|net|io)\. ]] || return 1
                local helper_resolver_rc=0
                _live_helper_app_ruled_out "$helper_bundle_id" || helper_resolver_rc=$?
                if [[ $helper_resolver_rc -ge 128 ]]; then
                    return "$helper_resolver_rc"
                elif [[ $helper_resolver_rc -ne 0 ]]; then
                    return 1 # Parent app installed or not ruled out, plist is healthy
                fi
                # Parent app is gone; only a vendor's signed helper is orphaned.
                local helper_signed_rc=0
                _privileged_helper_is_developer_id_signed "$binary" \
                    "$service_cleanup_deadline" || helper_signed_rc=$?
                if mole_rc_timeout_or_signal "$helper_signed_rc"; then
                    return "$helper_signed_rc"
                fi
                [[ $helper_signed_rc -eq 0 ]] || return 1
                return 0
            fi
            return 1 # Binary exists and not in PrivilegedHelperTools, plist is healthy
        fi

        # A program on /Volumes reads as missing while its disk is unplugged,
        # which proves nothing about the service; the LaunchAgent claim check
        # (_mole_launch_agent_path_provably_missing) keeps it for that reason,
        # along with spellings that hide where a path leads.
        case "$binary" in
            */./* | */../* | */. | */.. | *//* | /.*) return 1 ;;
        esac
        local folded_binary=""
        _mole_launch_agent_fold_path folded_binary "$binary"
        case "$folded_binary" in
            /volumes | /volumes/*) return 1 ;;
        esac

        # If the binary is in a package-manager / system path, skip.
        _is_package_managed_binary "$binary" && return 1

        # The program is gone, but an installed app the label names still owns
        # the registration. Only the installed-app list answers here: an
        # unanswering Spotlight must not hide every orphan whose program is
        # missing.
        local label_owner_rc=0
        _orphan_service_label_has_installed_app "$bundle_id" || label_owner_rc=$?
        [[ $label_owner_rc -eq 1 ]] || {
            [[ $label_owner_rc -ge 128 ]] && return "$label_owner_rc"
            return 1
        }

        return 0 # orphaned
    }

    _orphan_service_identity() {
        local candidate="$1"
        local identity_timeout=""
        local identity=""
        local identity_rc=0
        identity_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_QUICK_DETECT_SEC" \
            "$service_cleanup_deadline") || identity_rc=$?
        if [[ $identity_rc -eq 0 ]]; then
            identity=$(_mole_bounded_sudo "$identity_timeout" \
                -n "$STAT_BSD" -f%d:%i:%m "$candidate" < /dev/null 2> /dev/null) || identity_rc=$?
        fi
        if [[ $identity_rc -ne 0 ]]; then
            return "$identity_rc"
        fi
        [[ "$identity" =~ ^[0-9]+:[0-9]+:[0-9]+$ ]] || return 1
        printf '%s\n' "$identity"
    }

    _orphan_service_snapshot() {
        local candidate="$1"
        _ORPHAN_SERVICE_IDENTITY=""
        _ORPHAN_SERVICE_PARENT=""
        _ORPHAN_SERVICE_PARENT_ID=""
        _ORPHAN_SERVICE_TARGET_ID=""

        _mole_snapshot_path_identity "$candidate" || return 1
        local snapshot_parent="$_MOLE_PATH_SNAPSHOT_PARENT"
        local snapshot_parent_id="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
        local snapshot_target_id="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
        local identity=""
        identity=$(_orphan_service_identity "$candidate") || return $?
        [[ "${identity%:*}" == "$snapshot_target_id" ]] || return 1

        _ORPHAN_SERVICE_IDENTITY="$identity"
        _ORPHAN_SERVICE_PARENT="$snapshot_parent"
        _ORPHAN_SERVICE_PARENT_ID="$snapshot_parent_id"
        _ORPHAN_SERVICE_TARGET_ID="$snapshot_target_id"
    }

    _record_orphan_service_candidate() {
        local candidate="$1"
        local _ORPHAN_SERVICE_IDENTITY=""
        local _ORPHAN_SERVICE_PARENT=""
        local _ORPHAN_SERVICE_PARENT_ID=""
        local _ORPHAN_SERVICE_TARGET_ID=""
        _orphan_service_snapshot "$candidate" || return $?
        orphaned_files+=("$candidate")
        orphaned_identities+=("$_ORPHAN_SERVICE_IDENTITY")
        orphaned_parents+=("$_ORPHAN_SERVICE_PARENT")
        orphaned_parent_ids+=("$_ORPHAN_SERVICE_PARENT_ID")
        orphaned_target_ids+=("$_ORPHAN_SERVICE_TARGET_ID")
        orphaned_count=$((orphaned_count + 1))
    }

    # Every helper asks about every registration at preview and removal.
    # Re-reading each unchanged plist repeatedly exhausted the section's
    # 60-second budget (#2130), so memoize conclusive, stable reads per run.
    _ORPHAN_REFERENCE_MEMO_KEYS=()
    _ORPHAN_REFERENCE_MEMO_VALUES=()

    # Returns 0 only after a complete, bounded scan proves that no surviving
    # LaunchDaemon or LaunchAgent references this helper. A plist removal and
    # its Program helper form one cleanup family: if the registration survives,
    # is replaced, or cannot be read conclusively, the helper must survive too.
    _orphan_service_helper_is_unreferenced() {
        local helper="$1"
        local deadline="$2"
        local service_cleanup_deadline="$deadline"
        local reference_scan_file=""
        local helper_identity=""
        # A same-size rewrite can keep the same whole-second mtime. A
        # symlink's metadata does not describe what PlistBuddy reads.
        local registration_stat_format='%d:%i:%Fm:%Fc:%z:%HT'
        local regular_registration_identity='^[0-9]+:[0-9]+:-?[0-9]+\.[0-9]{9}:-?[0-9]+\.[0-9]{9}:[0-9]+:Regular File$'

        if ! reference_scan_file=$(create_temp_file 2> /dev/null); then
            return 2
        fi

        local reference_scan_rc=0
        local service_root=""
        # Declared here on purpose: `plist` is also the read variable of the two
        # discovery loops in this function's enclosing scope, and bash scoping
        # is dynamic.
        local plist=""
        for service_root in /Library/LaunchDaemons /Library/LaunchAgents; do
            [[ -d "$service_root" ]] || continue
            if [[ $SECONDS -ge $service_cleanup_deadline ]]; then
                reference_scan_rc=124
                break
            fi

            local scan_timeout=""
            local scan_rc=0
            scan_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
                "$service_cleanup_deadline") || scan_rc=$?
            if [[ $scan_rc -eq 0 ]]; then
                _mole_materialize_bounded_sudo_find "$reference_scan_file" \
                    "$scan_timeout" "$service_root" \
                    -maxdepth 1 -name "*.plist" -print0 || scan_rc=$?
            fi
            if [[ $scan_rc -ne 0 ]]; then
                reference_scan_rc=$scan_rc
                break
            fi

            while IFS= read -r -d '' plist; do
                if [[ $SECONDS -ge $service_cleanup_deadline ]]; then
                    reference_scan_rc=124
                    break
                fi
                local referenced_binary=""
                local binary_rc=0
                local memo_key="" memo_identity="" memo_index=0 memo_hit=false
                memo_identity=$(LC_ALL=C "$STAT_BSD" -f "$registration_stat_format" "$plist" 2> /dev/null) || memo_identity=""
                # Only reuse a regular file with a subsecond change time.
                if [[ "$memo_identity" =~ $regular_registration_identity &&
                    ! "$memo_identity" =~ \.000000000:[0-9]+:Regular\ File$ ]]; then
                    memo_key="$plist|$memo_identity"
                    for ((memo_index = 0; memo_index < ${#_ORPHAN_REFERENCE_MEMO_KEYS[@]}; memo_index++)); do
                        if [[ "${_ORPHAN_REFERENCE_MEMO_KEYS[memo_index]}" == "$memo_key" ]]; then
                            referenced_binary="${_ORPHAN_REFERENCE_MEMO_VALUES[memo_index]}"
                            memo_hit=true
                            break
                        fi
                    done
                fi
                if [[ "$memo_hit" == "true" ]]; then
                    [[ -n "$referenced_binary" ]] || continue
                else
                    referenced_binary=$(_plist_binary_path "$plist") || binary_rc=$?
                fi
                if mole_rc_timeout_or_signal "$binary_rc"; then
                    reference_scan_rc=$binary_rc
                    break
                fi
                if [[ $binary_rc -ne 0 ]]; then
                    # A readable plist can lack an absolute program. Retry
                    # the keys after proving the document can be read.
                    local readable_rc=0
                    _plist_document_is_readable "$plist" || readable_rc=$?
                    if mole_rc_timeout_or_signal "$readable_rc"; then
                        reference_scan_rc=$readable_rc
                        break
                    elif [[ $readable_rc -ne 0 ]]; then
                        reference_scan_rc=2
                        break
                    fi

                    binary_rc=0
                    referenced_binary=$(_plist_binary_path "$plist") || binary_rc=$?
                    if mole_rc_timeout_or_signal "$binary_rc"; then
                        reference_scan_rc=$binary_rc
                        break
                    elif [[ $binary_rc -ne 0 && $binary_rc -ne 1 ]]; then
                        reference_scan_rc=2
                        break
                    fi
                fi
                if [[ "$memo_hit" != "true" && -n "$memo_key" ]]; then
                    local confirmed_identity=""
                    confirmed_identity=$(LC_ALL=C "$STAT_BSD" -f "$registration_stat_format" "$plist" 2> /dev/null) || confirmed_identity=""
                    if [[ "$confirmed_identity" != "$memo_identity" ]]; then
                        reference_scan_rc=2
                        break
                    fi
                    _ORPHAN_REFERENCE_MEMO_KEYS+=("$memo_key")
                    _ORPHAN_REFERENCE_MEMO_VALUES+=("$referenced_binary")
                fi

                [[ -n "$referenced_binary" ]] || continue
                if [[ "$referenced_binary" != "$helper" ]]; then
                    # Share a confirmed inode within this scan. Retry a path
                    # fallback so a later alias can still match the helper.
                    if [[ "$helper_identity" != inode:* ]]; then
                        helper_identity=$(mole_path_identity "$helper")
                    fi
                    [[ "$(mole_path_identity "$referenced_binary")" == "$helper_identity" ]] || continue
                fi
                reference_scan_rc=1
                break
            done < "$reference_scan_file"

            [[ $reference_scan_rc -eq 0 ]] || break
        done

        rm -f -- "$reference_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above
        return "$reference_scan_rc"
    }

    _orphan_service_candidate_still_eligible() {
        local candidate="$1"
        local expected_identity="$2"
        [[ $SECONDS -lt $service_cleanup_deadline ]] || return 124

        local current_identity=""
        current_identity=$(_orphan_service_identity "$candidate") || return $?
        [[ "$current_identity" == "$expected_identity" ]] || return 1

        local filename
        filename=$(basename "$candidate")
        local bundle_id="${filename%.plist}"
        if [[ "$candidate" == *.plist ]]; then
            _plist_is_orphaned "$candidate" "$bundle_id" || return $?
        else
            local pattern_entry
            _orphan_service_vendor_protected "$bundle_id" "$filename" && return 1
            for pattern_entry in "${known_protect_patterns[@]}"; do
                local file_pattern="${pattern_entry%%:*}"
                local app_path="${pattern_entry#*:}"
                # shellcheck disable=SC2053
                [[ "$filename" == $file_pattern || "$bundle_id" == $file_pattern ]] || continue
                local protect_rc=0
                _system_service_app_exists "$bundle_id" "$app_path" || protect_rc=$?
                if [[ $protect_rc -eq 0 ]]; then
                    return 1
                elif [[ $protect_rc -ge 128 ]]; then
                    return "$protect_rc"
                fi
                break
            done
            local helper_resolver_rc=0
            _live_helper_app_ruled_out "$bundle_id" || helper_resolver_rc=$?
            if [[ $helper_resolver_rc -ge 128 ]]; then
                return "$helper_resolver_rc"
            elif [[ $helper_resolver_rc -ne 0 ]]; then
                return 1
            fi
            [[ $SECONDS -lt $service_cleanup_deadline ]] || return 124

            if [[ "$candidate" == /Library/PrivilegedHelperTools/* ]]; then
                local reference_rc=0
                _orphan_service_helper_is_unreferenced "$candidate" \
                    "$service_cleanup_deadline" || reference_rc=$?
                if mole_rc_timeout_or_signal "$reference_rc"; then
                    return "$reference_rc"
                elif [[ $reference_rc -ne 0 ]]; then
                    return 1
                fi
            fi
        fi

        # Classification may touch Spotlight and application bundles. Reject a
        # concurrent installer replacement before unload/removal.
        current_identity=$(_orphan_service_identity "$candidate") || return $?
        [[ "$current_identity" == "$expected_identity" ]]
    }

    # Materialize each privileged inventory before consuming it. If any root
    # cannot be scanned completely, keep every candidate from this pass: a
    # partial inventory is not enough evidence for service deletion.
    local service_scan_file=""
    local service_scan_status=0
    if ! service_scan_file=$(create_temp_file 2> /dev/null); then
        stop_section_spinner
        debug_log "Skipping orphaned system services: could not create scan file"
        return 0
    fi

    # Scan system LaunchDaemons
    if [[ -d /Library/LaunchDaemons ]]; then
        local launch_daemon_scan_rc=0
        local launch_daemon_scan_timeout=""
        launch_daemon_scan_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
            "$service_cleanup_deadline") || launch_daemon_scan_rc=$?
        if [[ $launch_daemon_scan_rc -eq 0 ]]; then
            _mole_materialize_bounded_sudo_find "$service_scan_file" \
                "$launch_daemon_scan_timeout" /Library/LaunchDaemons \
                -maxdepth 1 -name "*.plist" -print0 || launch_daemon_scan_rc=$?
        fi
        if [[ $launch_daemon_scan_rc -eq 0 ]]; then
            while IFS= read -r -d '' plist; do
                if [[ $SECONDS -ge $service_cleanup_deadline ]]; then
                    service_scan_status=124
                    break
                fi
                local filename
                filename=$(basename "$plist")

                # Skip Apple system files
                [[ "$filename" == com.apple.* ]] && continue

                local bundle_id="${filename%.plist}"

                # Generic detection: binary-existence check.
                local daemon_orphan_rc=0
                _plist_is_orphaned "$plist" "$bundle_id" || daemon_orphan_rc=$?
                if [[ $daemon_orphan_rc -eq 0 ]]; then
                    local daemon_record_rc=0
                    _record_orphan_service_candidate "$plist" || daemon_record_rc=$?
                    if mole_rc_timeout_or_signal "$daemon_record_rc"; then
                        service_scan_status=$daemon_record_rc
                        break
                    fi
                elif mole_rc_timeout_or_signal "$daemon_orphan_rc"; then
                    service_scan_status=$daemon_orphan_rc
                    break
                fi
            done < "$service_scan_file"
        else
            service_scan_status=$launch_daemon_scan_rc
        fi
    fi

    # Scan system LaunchAgents
    if [[ $service_scan_status -eq 0 && -d /Library/LaunchAgents ]]; then
        local launch_agent_scan_rc=0
        local launch_agent_scan_timeout=""
        launch_agent_scan_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
            "$service_cleanup_deadline") || launch_agent_scan_rc=$?
        if [[ $launch_agent_scan_rc -eq 0 ]]; then
            _mole_materialize_bounded_sudo_find "$service_scan_file" \
                "$launch_agent_scan_timeout" /Library/LaunchAgents \
                -maxdepth 1 -name "*.plist" -print0 || launch_agent_scan_rc=$?
        fi
        if [[ $launch_agent_scan_rc -eq 0 ]]; then
            while IFS= read -r -d '' plist; do
                if [[ $SECONDS -ge $service_cleanup_deadline ]]; then
                    service_scan_status=124
                    break
                fi
                local filename
                filename=$(basename "$plist")

                # Skip Apple system files
                [[ "$filename" == com.apple.* ]] && continue

                local bundle_id="${filename%.plist}"

                # Generic detection: binary-existence check.
                local agent_orphan_rc=0
                _plist_is_orphaned "$plist" "$bundle_id" || agent_orphan_rc=$?
                if [[ $agent_orphan_rc -eq 0 ]]; then
                    local agent_record_rc=0
                    _record_orphan_service_candidate "$plist" || agent_record_rc=$?
                    if mole_rc_timeout_or_signal "$agent_record_rc"; then
                        service_scan_status=$agent_record_rc
                        break
                    fi
                elif mole_rc_timeout_or_signal "$agent_orphan_rc"; then
                    service_scan_status=$agent_orphan_rc
                    break
                fi
            done < "$service_scan_file"
        else
            service_scan_status=$launch_agent_scan_rc
        fi
    fi

    # Scan PrivilegedHelperTools
    if [[ $service_scan_status -eq 0 ]] && _privileged_helper_root_exists; then
        local helper_scan_rc=0
        local helper_scan_timeout=""
        helper_scan_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" \
            "$service_cleanup_deadline") || helper_scan_rc=$?
        if [[ $helper_scan_rc -eq 0 ]]; then
            _mole_materialize_bounded_sudo_find "$service_scan_file" \
                "$helper_scan_timeout" /Library/PrivilegedHelperTools \
                -maxdepth 1 -type f -print0 || helper_scan_rc=$?
        fi
        if [[ $helper_scan_rc -eq 0 ]]; then
            while IFS= read -r -d '' helper; do
                if [[ $SECONDS -ge $service_cleanup_deadline ]]; then
                    service_scan_status=124
                    break
                fi
                local filename
                filename=$(basename "$helper")

                # Skip non-plist data files (configs, JSON, etc.) that are not
                # bundle-ID-named helpers. Only .plist and extensionless files
                # can be orphaned service registrations. See #808.
                case "$filename" in
                    *.json | *.cfg | *.conf | *.me2me_enabled | *.log | *.dat | *.db | *.xml | *.yml | *.yaml | *.ini | *.txt | *.pid | *.sock | *.lock)
                        continue
                        ;;
                esac

                local bundle_id="${filename%.plist}"

                # Skip Apple system files
                [[ "$bundle_id" == com.apple.* ]] && continue

                # Check force-protect list first: if the helper's app is still installed,
                # never flag it as orphaned regardless of what bundle_has_installed_app says.
                local is_protected=false
                local protect_interrupt_rc=0
                local pattern_entry
                _orphan_service_vendor_protected "$bundle_id" "$filename" && is_protected=true
                for pattern_entry in "${known_protect_patterns[@]}"; do
                    local file_pattern="${pattern_entry%%:*}"
                    local app_path="${pattern_entry#*:}"
                    # shellcheck disable=SC2053
                    [[ "$filename" == $file_pattern || "$bundle_id" == $file_pattern ]] || continue
                    local protect_rc=0
                    _system_service_app_exists "$bundle_id" "$app_path" || protect_rc=$?
                    if [[ $protect_rc -eq 0 ]]; then
                        is_protected=true
                        break
                    elif [[ $protect_rc -ge 128 ]]; then
                        protect_interrupt_rc=$protect_rc
                        break
                    fi
                    # Pattern matched but app is absent → not protected; stop searching.
                    break
                done
                if [[ $protect_interrupt_rc -ge 128 ]]; then
                    service_scan_status=$protect_interrupt_rc
                    break
                fi
                [[ "$is_protected" == "true" ]] && continue

                # Generic detection: bundle-ID-style helpers registered via SMJobBless
                # ship inside the parent app bundle (Contents/Library/LaunchServices/<id>),
                # which Spotlight doesn't index directly. Use the shared resolver so we do
                # not falsely flag Adobe / 1Password / Docker helpers when their parent app
                # is installed. See #733.
                if [[ "$bundle_id" =~ ^(com|org|net|io)\. ]]; then
                    local helper_resolver_rc=0
                    _live_helper_app_ruled_out "$bundle_id" || helper_resolver_rc=$?
                    if [[ $helper_resolver_rc -ge 128 ]]; then
                        service_scan_status=$helper_resolver_rc
                        break
                    elif [[ $helper_resolver_rc -eq 0 ]]; then
                        # Judge the binary itself; a helper-root .plist follows
                        # its same-named binary when that binary is present.
                        local helper_binary="$helper"
                        [[ "$filename" == *.plist ]] && helper_binary="${helper%.plist}"
                        if [[ "$helper_binary" != "$helper" && ! -e "$helper_binary" ]]; then
                            helper_binary=""
                        fi
                        if [[ -n "$helper_binary" ]]; then
                            local helper_signed_rc=0
                            _privileged_helper_is_developer_id_signed "$helper_binary" \
                                "$service_cleanup_deadline" || helper_signed_rc=$?
                            if mole_rc_timeout_or_signal "$helper_signed_rc"; then
                                service_scan_status=$helper_signed_rc
                                break
                            fi
                            [[ $helper_signed_rc -eq 0 ]] || continue
                        fi
                        local helper_record_rc=0
                        _record_orphan_service_candidate "$helper" || helper_record_rc=$?
                        if mole_rc_timeout_or_signal "$helper_record_rc"; then
                            service_scan_status=$helper_record_rc
                            break
                        fi
                    fi
                fi
            done < "$service_scan_file"
        else
            service_scan_status=$helper_scan_rc
        fi
    fi

    if [[ $service_scan_status -eq 0 && $SECONDS -ge $service_cleanup_deadline ]]; then
        service_scan_status=124
    fi
    rm -f -- "$service_scan_file" 2> /dev/null || true # SAFE: exact tracked temp file created above

    if [[ $service_scan_status -ne 0 ]]; then
        stop_section_spinner
        debug_log "Skipping orphaned system services: privileged scan incomplete (status $service_scan_status)"
        if [[ $service_scan_status -ge 128 ]]; then
            return "$service_scan_status"
        fi
        echo -e "  ${YELLOW}${ICON_WARNING}${NC} Orphaned system services · ${GRAY}scan incomplete, skipped cleanup${NC}"
        note_activity
        return 0
    fi

    # Drop whitelisted entries before reporting/cleaning.
    if [[ $orphaned_count -gt 0 && ${#WHITELIST_PATTERNS[@]} -gt 0 ]]; then
        local -a kept_files=()
        local -a kept_identities=()
        local -a kept_parents=()
        local -a kept_parent_ids=()
        local -a kept_target_ids=()
        local whitelist_index=0
        for ((whitelist_index = 0; whitelist_index < orphaned_count; whitelist_index++)); do
            local orphan_file="${orphaned_files[$whitelist_index]}"
            if is_path_whitelisted "$orphan_file"; then
                debug_log "Skipping whitelisted orphan service: $orphan_file"
                continue
            fi
            kept_files+=("$orphan_file")
            kept_identities+=("${orphaned_identities[$whitelist_index]}")
            kept_parents+=("${orphaned_parents[$whitelist_index]}")
            kept_parent_ids+=("${orphaned_parent_ids[$whitelist_index]}")
            kept_target_ids+=("${orphaned_target_ids[$whitelist_index]}")
        done
        orphaned_count=${#kept_files[@]}
        # Guard the empty-array expansion: macOS /bin/bash is 3.2, which treats
        # "${empty[@]}" as an unbound variable under `set -u`. When every orphan
        # is whitelisted kept_files is empty, so a bare expansion would abort the
        # whole clean run. See #1127.
        if ((orphaned_count > 0)); then
            orphaned_files=("${kept_files[@]}")
            orphaned_identities=("${kept_identities[@]}")
            orphaned_parents=("${kept_parents[@]}")
            orphaned_parent_ids=("${kept_parent_ids[@]}")
            orphaned_target_ids=("${kept_target_ids[@]}")
        else
            orphaned_files=()
            orphaned_identities=()
            orphaned_parents=()
            orphaned_parent_ids=()
            orphaned_target_ids=()
        fi
    fi

    # Report and clean. Each candidate is resolved again before it is listed
    # or removed, about a second apiece, so keep the spinner up until output.
    if [[ $orphaned_count -eq 0 ]]; then
        stop_section_spinner
    else
        start_section_spinner "Checking orphaned system services..."
        debug_log "Found $orphaned_count orphaned system services"

        local removed_count=0
        local previewed_count=0
        local skipped_protected_count=0
        local failed_count=0
        local removed_kb=0

        local orphan_index=0
        for ((orphan_index = 0; orphan_index < orphaned_count; orphan_index++)); do
            local orphan_file="${orphaned_files[$orphan_index]}"
            local expected_identity="${orphaned_identities[$orphan_index]}"
            local expected_parent="${orphaned_parents[$orphan_index]}"
            local expected_parent_id="${orphaned_parent_ids[$orphan_index]}"
            local expected_target_id="${orphaned_target_ids[$orphan_index]}"
            local eligibility_rc=0
            _orphan_service_candidate_still_eligible "$orphan_file" "$expected_identity" || eligibility_rc=$?
            if mole_rc_timeout "$eligibility_rc"; then
                stop_section_spinner
                echo -e "  ${YELLOW}${ICON_WARNING}${NC} Orphaned system services · ${GRAY}time limit reached, stopped cleanup${NC}"
                debug_log "Orphaned services stopped by deadline at stage: eligibility recheck"
                note_activity
                return 0
            elif [[ $eligibility_rc -ge 128 ]]; then
                stop_section_spinner
                return "$eligibility_rc"
            elif [[ $eligibility_rc -ne 0 ]]; then
                debug_log "Keeping changed or no-longer-orphaned service: $orphan_file"
                continue
            fi
            # Orphans were already verified to have no installed parent app, so
            # bypass the data-protection filename check (which would otherwise block
            # legitimately orphaned files like Docker helpers) for this single call.
            # MOLE_UNINSTALL_MODE is scoped to the call and never leaks to later
            # cleanup sections; SYSTEM_CRITICAL_BUNDLES stay protected. See #1082.
            if MOLE_UNINSTALL_MODE=1 should_protect_path "$orphan_file"; then
                debug_log "Skipping protected orphaned service: $orphan_file"
                skipped_protected_count=$((skipped_protected_count + 1))
                continue
            fi
            if [[ "$DRY_RUN" == "true" ]]; then
                # The real run's sink validates the path once more without
                # uninstall mode, counts a protected refusal and removes nothing
                # on any other; ask the same question here so the preview never
                # lists a file the real run keeps (#2140).
                if ! validate_path_for_deletion "$orphan_file"; then
                    if should_protect_path "$orphan_file"; then
                        debug_log "Skipping protected orphaned service: $orphan_file"
                        skipped_protected_count=$((skipped_protected_count + 1))
                    else
                        debug_log "Keeping orphaned service the removal would refuse: $orphan_file"
                    fi
                    continue
                fi
                debug_log "[DRY RUN] Would remove orphaned service: $orphan_file"
                local orphan_size_kb=0
                local orphan_size_rc=0
                local orphan_size_timeout=""
                orphan_size_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_DISK_VERIFY_SEC" \
                    "$service_cleanup_deadline") || orphan_size_rc=$?
                if [[ $orphan_size_rc -eq 0 ]]; then
                    orphan_size_kb=$(_mole_bounded_sudo "$orphan_size_timeout" \
                        -n du -skP "$orphan_file" < /dev/null 2> /dev/null | awk '{print $1}') || orphan_size_rc=$?
                fi
                if mole_rc_timeout "$orphan_size_rc"; then
                    stop_section_spinner
                    echo -e "  ${YELLOW}${ICON_WARNING}${NC} Orphaned system services · ${GRAY}time limit reached, stopped cleanup${NC}"
                    debug_log "Orphaned services stopped by deadline at stage: dry-run sizing"
                    note_activity
                    return 0
                fi
                if [[ $orphan_size_rc -ge 128 ]]; then
                    stop_section_spinner
                    return "$orphan_size_rc"
                fi
                [[ $orphan_size_rc -eq 0 && "$orphan_size_kb" =~ ^[0-9]+$ ]] || orphan_size_kb=0
                if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                    record_dry_run_cleanup_target "$orphan_file" "$orphan_size_kb" 1 true || continue
                elif [[ -n "${EXPORT_LIST_FILE:-}" && -f "$EXPORT_LIST_FILE" ]]; then
                    # Standalone module tests do not prepare the clean ledger.
                    echo "$orphan_file  # $(bytes_to_human "$((orphan_size_kb * 1024))")" >> "$EXPORT_LIST_FILE"
                fi
                previewed_count=$((previewed_count + 1))
            else
                local file_size_kb=0
                local file_size_rc=0
                local file_size_timeout=""
                file_size_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_DISK_VERIFY_SEC" \
                    "$service_cleanup_deadline") || file_size_rc=$?
                if [[ $file_size_rc -eq 0 ]]; then
                    file_size_kb=$(_mole_bounded_sudo "$file_size_timeout" \
                        -n du -skP "$orphan_file" < /dev/null 2> /dev/null | awk '{print $1}') || file_size_rc=$?
                fi
                if mole_rc_timeout "$file_size_rc"; then
                    stop_section_spinner
                    echo -e "  ${YELLOW}${ICON_WARNING}${NC} Orphaned system services · ${GRAY}time limit reached, stopped cleanup${NC}"
                    debug_log "Orphaned services stopped by deadline at stage: plist removal"
                    note_activity
                    return 0
                fi
                if [[ $file_size_rc -ge 128 ]]; then
                    stop_section_spinner
                    return "$file_size_rc"
                fi
                [[ $file_size_rc -eq 0 && "$file_size_kb" =~ ^[0-9]+$ ]] || file_size_kb=0

                # Removing an orphaned registration is file cleanup, not launchd
                # state management. Legacy load/unload does not report whether a
                # job changed state and selects its domain from the invoking user,
                # so a refused removal could otherwise leave a live service offline.
                # Keep the running job untouched; launchd drops the absent plist on
                # the next boot/login after a successful file removal. See #1447.
                local final_eligibility_rc=0
                _orphan_service_candidate_still_eligible "$orphan_file" \
                    "$expected_identity" || final_eligibility_rc=$?
                if mole_rc_timeout "$final_eligibility_rc"; then
                    stop_section_spinner
                    echo -e "  ${YELLOW}${ICON_WARNING}${NC} Orphaned system services · ${GRAY}time limit reached, stopped cleanup${NC}"
                    debug_log "Orphaned services stopped by deadline at stage: helper binary removal"
                    note_activity
                    return 0
                elif [[ $final_eligibility_rc -ge 128 ]]; then
                    stop_section_spinner
                    return "$final_eligibility_rc"
                elif [[ $final_eligibility_rc -ne 0 ]]; then
                    debug_log "Keeping changed or no-longer-orphaned service before removal: $orphan_file"
                    continue
                fi
                local remove_rc=0
                safe_sudo_remove "$orphan_file" "$file_size_kb" "$service_cleanup_deadline" \
                    "$expected_parent" "$expected_parent_id" "$expected_target_id" || remove_rc=$?
                if [[ $remove_rc -eq 0 ]]; then
                    debug_log "Removed orphaned service: $orphan_file"
                    removed_count=$((removed_count + 1))
                    removed_kb=$((removed_kb + file_size_kb))
                elif [[ $remove_rc -eq $MOLE_ERR_PROTECTED_PATH ]]; then
                    debug_log "Skipping protected orphaned service: $orphan_file"
                    skipped_protected_count=$((skipped_protected_count + 1))
                elif mole_rc_timeout "$remove_rc"; then
                    stop_section_spinner
                    echo -e "  ${YELLOW}${ICON_WARNING}${NC} Orphaned system services · ${GRAY}removal timed out, stopped cleanup${NC}"
                    note_activity
                    return 0
                elif [[ $remove_rc -ge 128 ]]; then
                    stop_section_spinner
                    return "$remove_rc"
                else
                    debug_log "Failed to remove orphaned service: $orphan_file"
                    failed_count=$((failed_count + 1))
                fi
            fi
        done
        stop_section_spinner

        if [[ "${DRY_RUN:-false}" == "true" ]]; then
            if [[ $previewed_count -gt 0 ]]; then
                echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Orphaned services · ${YELLOW}${previewed_count} found dry${NC}"
                note_activity
            fi
        elif [[ $removed_count -gt 0 ]]; then
            local orphaned_kb_display
            orphaned_kb_display=$(bytes_to_human "$((removed_kb * 1024))")
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Orphaned services · cleaned ${removed_count}, ${orphaned_kb_display}"
            mole_add_cleaned_row "$removed_count" "$removed_kb"
            note_activity
        fi
        # Surface protected/failed counts in BOTH dry-run and real-clean so the
        # two modes agree on what gets touched. Before #886, dry-run silently
        # reported protected files under "Would remove" and real-clean then
        # skipped them, leaving the user confused about which files actually
        # disappeared.
        if [[ $skipped_protected_count -gt 0 || $failed_count -gt 0 ]]; then
            local issue_note=""
            if [[ $skipped_protected_count -gt 0 ]]; then
                issue_note="skipped ${skipped_protected_count} protected"
            fi
            if [[ $failed_count -gt 0 ]]; then
                issue_note+="${issue_note:+, }${failed_count} failed"
            fi
            echo -e "  ${GRAY}${ICON_WARNING}${NC} Orphaned services · ${issue_note}"
            note_activity
        fi
    fi

}

# Policy: mo clean does NOT touch user LaunchAgents (~/Library/LaunchAgents),
# they are user-owned automation and not generic cleanup targets.

# ============================================================================
# Orphaned container stubs
# ============================================================================

# Whether a stub container's app is still installed anywhere Mole scans.
# Defined at file scope so callers and tests can pin it deterministically.
_container_stub_app_exists() {
    local bundle_id="$1"
    local app_path="$2"

    [[ -d "$app_path" || -e "$app_path" ]] && return 0

    local app_name
    app_name=$(basename "$app_path")
    case "$app_path" in
        /Applications/*)
            [[ -d "$HOME/Applications/$app_name" ]] && return 0
            [[ -d "/Applications/Setapp/$app_name" ]] && return 0
            [[ -d "$HOME/Library/Application Support/Setapp/Applications/$app_name" ]] && return 0
            ;;
    esac

    if mole_is_reverse_dns_bundle_id "$bundle_id"; then
        local _cache_rc=0
        _mdfind_cache_check "$bundle_id" || _cache_rc=$?
        if [[ $_cache_rc -eq 0 ]]; then
            return 0
        elif [[ $_cache_rc -eq 2 ]]; then
            # On mdfind timeout/error assume the app exists (return 0 =
            # installed here) so a transient Spotlight stall never flags a
            # live app's service/container as an orphan; do not cache.
            local app_found _mdfind_rc=0
            app_found=$(run_with_timeout "$MOLE_TIMEOUT_MEDIUM_PROBE_SEC" mdfind "kMDItemCFBundleIdentifier == '$bundle_id'" 2> /dev/null) || _mdfind_rc=$?
            if [[ $_mdfind_rc -ge 128 ]]; then
                return "$_mdfind_rc"
            elif [[ $_mdfind_rc -ne 0 ]]; then
                return 0
            elif [[ -n "$app_found" ]]; then
                _mdfind_cache_store "$bundle_id" "true"
                return 0
            fi
            _mdfind_cache_store "$bundle_id" "false"
        fi
    fi

    return 1
}

# Remove stub-only ~/Library/Containers directories left by uninstalled apps.
# A stub container contains only .com.apple.containermanagerd.metadata.plist
# with no Data/ subdirectory, it holds no user data and is safe to remove.
# Only targets a hardcoded allowlist of apps known to leave such stubs.
_remove_verified_container_stub() {
    local container_dir="$1"
    local metadata_plist="$2"

    [[ -d "$container_dir" ]] || return 1
    [[ ! -L "$container_dir" ]] || return 1
    [[ "$metadata_plist" == "$container_dir/.com.apple.containermanagerd.metadata.plist" ]] || return 1
    [[ -f "$metadata_plist" ]] || return 1

    # A failed listing is unknown, not empty: keep the metadata plist.
    local sibling_entry="" sibling_rc=0
    sibling_entry=$(find "$container_dir" -mindepth 1 -maxdepth 1 ! -name ".com.apple.containermanagerd.metadata.plist" -print -quit 2> /dev/null) || sibling_rc=$?
    mole_rc_signal "$sibling_rc" && return "$sibling_rc"
    if [[ $sibling_rc -ne 0 || -n "$sibling_entry" ]]; then
        return 1
    fi

    # SAFE: deliberate carve-out from safe_remove, do NOT "unify" this back
    # into the shared helper. should_protect_path blankets ~/Library/Containers
    # (container interiors are user data), so safe_remove refuses BOTH paths and
    # routing through it silently disables this cleaner entirely (verified: both
    # validate_path_for_deletion calls return 1). The removal stays narrow by
    # construction instead: the caller matches a hardcoded app allowlist, and the
    # guards above pin the target to a non-symlink directory whose ONLY entry is
    # the exact containermanagerd metadata plist, i.e. a stub with no Data/ dir
    # and no user content. rmdir (not rm -r) means a container that gains any
    # file between the check and the removal survives untouched.
    command rm -f -- "$metadata_plist" || return 1
    command rmdir -- "$container_dir"
}

clean_orphaned_container_stubs() {
    local containers_dir="$HOME/Library/Containers"
    [[ -d "$containers_dir" ]] || return 0

    # Keep the section spinner alive: the mdfind probes below can take
    # seconds, and without a spinner the section looks hung after the
    # previous step's output (per-step loading feedback).
    start_section_spinner "Scanning orphaned containers..."

    # Format: "bundle_id_glob:app_path_to_check"
    # The app_path_to_check is the canonical .app location; the stub is removed
    # only when no common install location nor mdfind can locate the app.
    local -a stub_patterns=(
        # MacPaw CleanMyMac X (direct and MAS variants, bare bundle ID)
        "com.macpaw.CleanMyMac*:/Applications/CleanMyMac X.app"
        # MacPaw CleanMyMac X TeamID-prefixed helpers (e.g. S8EX82NJP6.com.macpaw.*)
        "*.com.macpaw.CleanMyMac*:/Applications/CleanMyMac X.app"
    )

    local removed_count=0
    local failed_count=0
    local _ng_state
    _ng_state=$(shopt -p nullglob || true)
    shopt -s nullglob

    local pattern_entry
    for pattern_entry in "${stub_patterns[@]}"; do
        local bundle_glob="${pattern_entry%%:*}"
        local app_path="${pattern_entry#*:}"

        local container_dir
        for container_dir in "$containers_dir"/$bundle_glob; do
            [[ -d "$container_dir" ]] || continue
            [[ -L "$container_dir" ]] && continue

            local metadata_plist="$container_dir/.com.apple.containermanagerd.metadata.plist"
            [[ -f "$metadata_plist" ]] || continue
            local sibling_entry=""
            local sibling_scan_rc=0
            sibling_entry=$(run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" find \
                "$container_dir" -mindepth 1 -maxdepth 1 \
                ! -name ".com.apple.containermanagerd.metadata.plist" \
                -print -quit 2> /dev/null) || sibling_scan_rc=$?
            if mole_rc_timeout_or_signal "$sibling_scan_rc"; then
                eval "$_ng_state"
                stop_section_spinner
                return "$sibling_scan_rc"
            elif [[ $sibling_scan_rc -ne 0 ]]; then
                continue
            elif [[ -n "$sibling_entry" ]]; then
                continue
            fi

            local bundle_id="${container_dir##*/}"

            local stub_app_rc=0
            _container_stub_app_exists "$bundle_id" "$app_path" || stub_app_rc=$?
            if [[ $stub_app_rc -eq 0 ]]; then
                continue
            elif mole_rc_timeout_or_signal "$stub_app_rc"; then
                eval "$_ng_state"
                stop_section_spinner
                return "$stub_app_rc"
            fi

            if is_path_whitelisted "$container_dir" 2> /dev/null; then
                debug_log "Skipping whitelisted stub container: $container_dir"
                continue
            fi

            if [[ "$DRY_RUN" != "true" ]]; then
                # These directories have already passed the narrow stub-only
                # checks above. Remove only the exact metadata file, then rmdir,
                # so any new content that appears before deletion is preserved.
                local stub_remove_rc=0
                _remove_verified_container_stub \
                    "$container_dir" "$metadata_plist" > /dev/null 2>&1 || stub_remove_rc=$?
                if mole_rc_timeout_or_signal "$stub_remove_rc"; then
                    eval "$_ng_state"
                    stop_section_spinner
                    return "$stub_remove_rc"
                elif [[ $stub_remove_rc -eq 0 ]]; then
                    removed_count=$((removed_count + 1))
                    log_operation "${MOLE_CURRENT_COMMAND:-clean}" "REMOVED" "$container_dir" "stub-container"
                else
                    debug_log "Failed to remove stub container: $container_dir"
                    failed_count=$((failed_count + 1))
                    log_operation "${MOLE_CURRENT_COMMAND:-clean}" "FAILED" "$container_dir" "stub-container"
                fi
            else
                if declare -f record_dry_run_cleanup_target > /dev/null 2>&1; then
                    local stub_size_kb
                    local stub_size_rc=0
                    stub_size_kb=$(get_path_size_kb "$container_dir" 2> /dev/null) || stub_size_rc=$?
                    mole_rc_timeout_or_signal "$stub_size_rc" && {
                        eval "$_ng_state"
                        stop_section_spinner
                        return "$stub_size_rc"
                    }
                    [[ "$stub_size_kb" =~ ^[0-9]+$ ]] || stub_size_kb=0
                    # The checks above decide a stub, as in the real run, whose
                    # carve-out from the Containers protection the recorder lacks.
                    local _MOLE_DRY_RUN_TARGET_PREVALIDATED=true
                    local stub_record_rc=0
                    record_dry_run_cleanup_target \
                        "$container_dir" "$stub_size_kb" 1 true || stub_record_rc=$?
                    if mole_rc_timeout_or_signal "$stub_record_rc"; then
                        eval "$_ng_state"
                        stop_section_spinner
                        return "$stub_record_rc"
                    elif [[ $stub_record_rc -ne 0 ]]; then
                        continue
                    fi
                fi
                removed_count=$((removed_count + 1))
                log_operation "${MOLE_CURRENT_COMMAND:-clean}" "SKIPPED" "$container_dir" "dry-run stub-container"
            fi
        done
    done

    # eval: restore shopt state captured by $(shopt -p)
    eval "$_ng_state"

    stop_section_spinner
    if [[ $removed_count -gt 0 ]]; then
        if [[ "$DRY_RUN" == "true" ]]; then
            echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} Orphaned app container stubs, ${YELLOW}${removed_count} stubs dry${NC}"
        else
            echo -e "  ${GREEN}${ICON_SUCCESS}${NC} Orphaned app container stubs, ${GREEN}${removed_count} removed${NC}"
        fi
        note_activity
        mole_add_cleaned_row "$removed_count" 0
    fi
    if [[ $failed_count -gt 0 ]]; then
        echo -e "  ${GRAY}${ICON_WARNING}${NC} Orphaned container stubs: $failed_count could not be removed"
        # Keep the warning visible past the idle-section erase.
        note_activity
    fi
}
