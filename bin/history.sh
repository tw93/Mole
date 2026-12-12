#!/bin/bash
# Mole CLI (Linux) - history: read operations.log back as recent sessions and
# operations, newest first, as text or JSON. Same report as Mole CLI (macOS)
# and (Windows) `mo history`.

set -euo pipefail

SCRIPT_DIR="${SCRIPT_DIR:-$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.." && pwd)}"
source "$SCRIPT_DIR/lib/core/common.sh"

HISTORY_JSON=false
HISTORY_LIMIT=20

history_help() {
    echo "Usage: mo history [OPTIONS]"
    echo ""
    echo "Review recent Mole cleanup and removal activity."
    echo ""
    echo "Options:"
    echo "  --json           Output history as JSON"
    echo "  --limit N        Show the most recent N entries, 1-200"
    echo "  -h, --help       Show this help message"
}

# A plain decimal from 1 to 200.
history_limit_ok() { [[ "$1" =~ ^[0-9]{1,3}$ ]] && ((10#$1 >= 1 && 10#$1 <= 200)); }

# Parse the log into tab-separated records, oldest first:
# Empty run ids and details are "-" (read with a tab IFS drops empty fields).
#   S <command> <run id> <started at> <removed> <trashed> <skipped> <failed> <other> <count>
#   O <timestamp> <command> <run id> <action> <path> <detail>
# Rows from before run ids existed are grouped while the command stays the
# same. Session marker lines and anything unparsable are skipped.
# Only the newest $1 session records and the newest $1 operation records are
# shown, so the rest never reach the Bash arrays: a log near its 5 MB rotation
# holds about 47,000 operations, and appending them all took most of 1.8 s.
history_keep_newest() {
    LC_ALL=C awk -v n="$1" '
        substr($0, 1, 2) == "S\t" { s[++ns] = $0; next }
        substr($0, 1, 2) == "O\t" { o[++no] = $0; next }
        END {
            for (i = (ns > n ? ns - n + 1 : 1); i <= ns; i++) print s[i]
            for (i = (no > n ? no - n + 1 : 1); i <= no; i++) print o[i]
        }'
}

history_parse() {
    LC_ALL=C awk '
    function bucket(a) {
        if (a == "REMOVED") return 1
        if (a == "TRASHED") return 2
        if (a == "SKIPPED") return 3
        if (a == "FAILED" || a == "TASK_FAILED") return 4
        return 5
    }
    {
        line = $0
        sub(/\r$/, "", line)
        if (substr(line, 1, 1) != "[" || substr(line, 21, 3) != "] [") next
        ts = substr(line, 2, 19)
        if (ts !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/) next
        rest = substr(line, 24)
        i = index(rest, "] ")
        if (i == 0) next
        label = substr(rest, 1, i - 1)
        rest = substr(rest, i + 2)
        cmd = label; run = ""
        j = index(label, " run=")
        if (j > 0) { cmd = substr(label, 1, j - 1); run = substr(label, j + 5) }
        if (cmd !~ /^[a-z][a-z0-9._-]*$/) next
        k = index(rest, " ")
        if (k == 0) next
        action = substr(rest, 1, k - 1)
        if (action !~ /^[A-Z][A-Z_]*$/) next
        body = substr(rest, k + 1)
        path = body; detail = ""
        if (match(body, / \([^()]*\)$/)) {
            path = substr(body, 1, RSTART - 1)
            detail = substr(body, RSTART + 2, RLENGTH - 3)
        }
        if (detail == "-") detail = ""
        if (path == "") next
        if (run != "") key = cmd "|" run
        else if (lastkey != "" && lastcmd == cmd && lastrun == "") key = lastkey
        else { legacy++; key = cmd "|legacy" legacy }
        if (!(key in sid)) {
            n++; sid[key] = n; scmd[n] = cmd; srun[n] = run; sts[n] = ts
            for (b = 1; b <= 5; b++) cnt[n, b] = 0
            total[n] = 0
        }
        s = sid[key]
        cnt[s, bucket(action)]++
        total[s]++
        lastkey = key; lastcmd = cmd; lastrun = run
        printf "O\t%s\t%s\t%s\t%s\t%s\t%s\n", ts, cmd, (run == "" ? "-" : run), action, path, (detail == "" ? "-" : detail)
    }
    END {
        for (s = 1; s <= n; s++)
            printf "S\t%s\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\n", scmd[s], (srun[s] == "" ? "-" : srun[s]), sts[s], cnt[s,1], cnt[s,2], cnt[s,3], cnt[s,4], cnt[s,5], total[s]
    }' "$@"
}

history_json_escape() {
    local value="${1:-}"
    local LC_ALL=C

    if [[ "$value" != *[![:print:]]* && "$value" != *[\"\\]* ]]; then
        printf '%s' "$value"
        return
    fi

    local char code idx width offset byte second_min second_max

    idx=0
    while [[ "$idx" -lt "${#value}" ]]; do
        char="${value:$idx:1}"
        case "$char" in
            "\\") printf '%s' "\\\\" ;;
            "\"") printf '%s' "\\\"" ;;
            $'\b') printf '%s' "\\b" ;;
            $'\f') printf '%s' "\\f" ;;
            $'\n') printf '%s' "\\n" ;;
            $'\r') printf '%s' "\\r" ;;
            $'\t') printf '%s' "\\t" ;;
            *)
                printf -v code '%d' "'$char"
                if [[ "$code" -lt 0 ]]; then
                    code=$((code + 256))
                fi
                if [[ "$code" -lt 32 || "$code" -eq 127 ]]; then
                    printf '\\u%04x' "$code"
                elif [[ "$code" -lt 128 ]]; then
                    printf '%s' "$char"
                else
                    # Bash holds filename bytes, but JSON strings require UTF-8.
                    # Keep canonical scalar sequences; replace each invalid byte.
                    width=0
                    second_min=128
                    second_max=191
                    if [[ "$code" -ge 194 && "$code" -le 223 ]]; then
                        width=2
                    elif [[ "$code" -ge 224 && "$code" -le 239 ]]; then
                        width=3
                        [[ "$code" -ne 224 ]] || second_min=160
                        [[ "$code" -ne 237 ]] || second_max=159
                    elif [[ "$code" -ge 240 && "$code" -le 244 ]]; then
                        width=4
                        [[ "$code" -ne 240 ]] || second_min=144
                        [[ "$code" -ne 244 ]] || second_max=143
                    fi
                    if [[ $((idx + width)) -gt "${#value}" ]]; then
                        width=0
                    fi
                    for ((offset = 1; offset < width; offset++)); do
                        printf -v byte '%d' "'${value:$((idx + offset)):1}"
                        byte=$((byte & 255))
                        if [[ "$byte" -lt 128 || "$byte" -gt 191 ]] ||
                            { [[ "$offset" -eq 1 ]] && [[ "$byte" -lt "$second_min" || "$byte" -gt "$second_max" ]]; }; then
                            width=0
                            break
                        fi
                    done
                    if [[ "$width" -gt 0 ]]; then
                        printf '%s' "${value:$idx:$width}"
                        idx=$((idx + width))
                        continue
                    fi
                    printf '%s' '\ufffd'
                fi
                ;;
        esac
        idx=$((idx + 1))
    done
}

json_string() {
    printf '"'
    history_json_escape "${1:-}"
    printf '"'
}

history_main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json) HISTORY_JSON=true ;;
            --limit | --limit=*)
                local value
                if [[ "$1" == --limit=* ]]; then
                    value="${1#--limit=}"
                else
                    shift
                    [[ $# -gt 0 ]] || {
                        echo "Missing value for --limit" >&2
                        return 1
                    }
                    value="$1"
                fi
                history_limit_ok "$value" || {
                    echo "Invalid value for --limit: $value" >&2
                    return 1
                }
                HISTORY_LIMIT=$((10#$value))
                ;;
            --debug) export MO_DEBUG=1 ;;
            -h | --help)
                history_help
                return 0
                ;;
            *)
                echo "Unexpected argument for mo history: $1" >&2
                echo "Run 'mo history --help' for usage." >&2
                return 1
                ;;
        esac
        shift
    done

    local log="$OPERATIONS_LOG_FILE" part
    local -a logs=() sessions=() operations=()
    # Past 5 MB, log_operation renames the log to operations.log.1, so older
    # rows, and the first rows of a run that spans the rename, are read from
    # there first. Both go to one awk: it keeps that run one session, and a
    # file's last row ends at its own end of file even without a newline.
    for part in "$log.1" "$log"; do
        [[ -f "$part" ]] || continue
        if [[ ! -r "$part" ]]; then
            echo "Cannot read $(mole_display_path "$part")." >&2
            return 1
        fi
        logs+=("$part")
    done
    if [[ ${#logs[@]} -gt 0 ]]; then
        local rec records
        # Process substitution hides the pipeline exit status from the reader.
        # The limiter bounds the captured result before we publish anything.
        if ! records=$(history_parse "${logs[@]}" | history_keep_newest "$HISTORY_LIMIT"); then
            printf '%s\n' 'Could not read operation history.' >&2
            return 1
        fi
        while IFS= read -r rec; do
            case "$rec" in
                S$'\t'*) sessions+=("${rec#S$'\t'}") ;;
                O$'\t'*) operations+=("${rec#O$'\t'}") ;;
            esac
        done <<< "$records"
    fi

    # Newest first, at most the limit.
    local -a new_s=() new_o=()
    local i
    for ((i = ${#sessions[@]} - 1; i >= 0 && ${#new_s[@]} < HISTORY_LIMIT; i--)); do new_s+=("${sessions[i]}"); done
    for ((i = ${#operations[@]} - 1; i >= 0 && ${#new_o[@]} < HISTORY_LIMIT; i--)); do new_o+=("${operations[i]}"); done

    local cmd run started removed trashed skipped failed other count ts action path detail
    if [[ "$HISTORY_JSON" == true ]]; then
        printf '{\n  "logs": {"operations": %s},\n  "limit": %d,\n  "sessions": [' "$(json_string "$log")" "$HISTORY_LIMIT"
        local sep=""
        for rec in "${new_s[@]+"${new_s[@]}"}"; do
            IFS=$'\t' read -r cmd run started removed trashed skipped failed other count <<< "$rec"
            [[ "$run" == - ]] && run=""
            printf '%s\n    {"command": %s, "run_id": %s, "started_at": %s, "operation_count": %d, "actions": {"removed": %d, "trashed": %d, "skipped": %d, "failed": %d, "other": %d}}' \
                "$sep" "$(json_string "$cmd")" "$(json_string "$run")" "$(json_string "$started")" "$count" "$removed" "$trashed" "$skipped" "$failed" "$other"
            sep=","
        done
        [[ -n "$sep" ]] && printf '\n  '
        printf '],\n  "operations": ['
        sep=""
        for rec in "${new_o[@]+"${new_o[@]}"}"; do
            IFS=$'\t' read -r ts cmd run action path detail <<< "$rec"
            [[ "$run" == - ]] && run=""
            [[ "$detail" == - ]] && detail=""
            mole_ascii_lowercase action "$action"
            printf '%s\n    {"timestamp": %s, "command": %s, "run_id": %s, "action": %s, "path": %s, "detail": %s}' \
                "$sep" "$(json_string "$ts")" "$(json_string "$cmd")" "$(json_string "$run")" "$(json_string "$action")" "$(json_string "$path")" "$(json_string "$detail")"
            sep=","
        done
        [[ -n "$sep" ]] && printf '\n  '
        printf ']\n}\n'
        return 0
    fi

    echo -e "${PURPLE_BOLD}Mole History${NC}"
    echo ""
    echo -e "${BLUE}Recent sessions${NC}"
    [[ ${#new_s[@]} -gt 0 ]] || echo -e "  ${GRAY}No operation history yet.${NC}"
    local parts name n
    for rec in "${new_s[@]+"${new_s[@]}"}"; do
        IFS=$'\t' read -r cmd run started removed trashed skipped failed other count <<< "$rec"
        parts=""
        for name in removed trashed skipped failed other; do
            n="${!name}"
            ((n > 0)) && parts+="${parts:+, }$name $n"
        done
        printf '  %-10s %s, %s\n' "$cmd" "$started" "${parts:-no file actions}"
    done
    echo ""
    echo -e "${BLUE}Recent operations${NC}"
    [[ ${#new_o[@]} -gt 0 ]] || echo -e "  ${GRAY}No operations recorded yet.${NC}"
    for rec in "${new_o[@]+"${new_o[@]}"}"; do
        IFS=$'\t' read -r ts cmd run action path detail <<< "$rec"
        [[ "$detail" == - ]] && detail=""
        mole_ascii_lowercase action "$action"
        printf '  %s %-11s %s%s\n' "$ts" "$action" "$path" "${detail:+ ($detail)}"
    done
    echo ""
    echo -e "${BLUE}Log${NC}"
    echo "  operations: $(mole_display_path "$log")"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    history_main "$@"
fi
