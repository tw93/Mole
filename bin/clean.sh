#!/bin/bash
# Mole CLI (Linux) - clean: remove regenerable caches from an allowlist, empty
# the Trash, and trim the package cache and journal through their own tools.

set -euo pipefail

SCRIPT_DIR="${SCRIPT_DIR:-$(cd "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.." && pwd)}"
source "$SCRIPT_DIR/lib/core/common.sh"
source "$SCRIPT_DIR/lib/clean/rules.sh"
source "$SCRIPT_DIR/lib/clean/whitelist.sh"
source "$SCRIPT_DIR/lib/purge/scan.sh"
mole_check_user

DRY_RUN=false
WHITELIST_MODE=false
GPU_SHADERS=false
for arg in "$@"; do
    case "$arg" in
        --dry-run | -n) DRY_RUN=true ;;
        --whitelist) WHITELIST_MODE=true ;;
        --gpu-shaders) GPU_SHADERS=true ;;
        --debug) export MO_DEBUG=1 ;;
        -h | --help)
            echo "Usage: mo clean [OPTIONS]"
            echo ""
            echo "Remove caches that apps rebuild by themselves, empty the Trash, and trim"
            echo "old package files and journal logs through pacman's, apt's and systemd's own tools."
            echo ""
            echo "Options:"
            echo "  --dry-run, -n     Preview cleanup without making changes"
            echo "  --whitelist       Choose what clean keeps"
            echo "  --gpu-shaders     Also clean GPU shader caches (games compile them again on next launch)"
            echo "  --debug           Show detailed operation logs"
            echo "  -h, --help        Show this help message"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            echo "Use 'mo clean --help' for supported options." >&2
            exit 1
            ;;
    esac
done
export DRY_RUN

TOTAL_KB=0
TOTAL_ITEMS=0
SYSTEM_READY=false

CLEAN_SCRATCH=""
drop_scratch() {
    [[ -z "$CLEAN_SCRATCH" ]] || rm -rf --one-file-system -- "$CLEAN_SCRATCH" 2> /dev/null || true # SAFE: clean_pnpm_store's own mktemp folder.
    CLEAN_SCRATCH=""
}
trap 'stop_inline_spinner; drop_scratch; show_cursor; mole_sudo_end; echo ""; exit 130' INT TERM

report_line() {
    local label="$1" kb="$2" count="$3" note="${4:-}"
    local size count_note=""
    stop_section_spinner
    size=$(bytes_to_human_kb "$kb")
    [[ "$count" -gt 1 ]] && count_note="$(mole_count_label "$count" item), "
    if [[ "$DRY_RUN" == "true" ]]; then
        echo -e "  ${YELLOW}${ICON_DRY_RUN}${NC} $label · ${count_note}$(colorize_human_size "$size")${note} ${YELLOW}dry${NC}"
    else
        echo -e "  ${GREEN}${ICON_SUCCESS}${NC} $label · ${count_note}$(colorize_human_size "$size")${note}"
    fi
    note_activity
}

skip_line() {
    stop_section_spinner
    echo -e "  ${GRAY}${ICON_EMPTY} $1${NC}"
    note_activity
}

# Something Mole leaves for the user, with the command that would act on it.
review_line() {
    stop_section_spinner
    echo -e "  ${YELLOW}${ICON_REVIEW}${NC} $1"
    note_activity
}

add_total() {
    TOTAL_KB=$((TOTAL_KB + $1))
    TOTAL_ITEMS=$((TOTAL_ITEMS + $2))
}

# Python services need not hold the pip cache. Check interpreter arguments
# as separate tokens, including virtualenv launchers and python -m pip.
pip_python_running() {
    local pids pid arg rc=1
    local -a args=()
    pids=$(pgrep -x -u "$(id -u)" -- 'python([0-9]+([.][0-9]+)?)?|pip[0-9]+[.][0-9]+' 2>/dev/null) || {
        [[ $? -eq 1 ]] && return 1
        return 2
    }
    while IFS= read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] || return 2
        if ! mapfile -d '' -t args 2>/dev/null < "$_MOLE_PROC_ROOT/$pid/cmdline" || ((${#args[@]} == 0)); then
            rc=2
            continue
        fi
        for arg in "${args[@]}"; do
            [[ "${arg##*/}" =~ ^pip([0-9]+([.][0-9]+)?)?$ || "$arg" == -mpip ]] && return 0
            [[ "$arg" == -c ]] && rc=2
        done
    done <<< "$pids"
    return "$rc"
}

# 0 when one of the user's processes is npm, npx, pnpm, Yarn or Corepack and
# started within the last hour, 1 when none is, 2 when it cannot tell. These
# caches are read only while packages install; a server's own node, or the npm
# that started it and stays its parent for weeks, no longer needs them. A
# server that always runs would otherwise keep them from ever being cleaned.
# npm renames itself to "npm install <pkg>" in one argument, so argv[0] is
# split into words too.
readonly CLEAN_JS_PM_SECONDS=3600
js_pm_running() {
    local dir word name comm seconds state rc=1
    local -a args=() words=()
    [[ -d "$_MOLE_PROC_ROOT/self" ]] || return 2
    for dir in "$_MOLE_PROC_ROOT"/[0-9]*; do
        mole_pid_mine "$dir" || continue
        # A bot that never reaps its children leaves dead ones behind; they
        # keep the name and read nothing.
        state=""
        mole_proc_status_field "$dir" State state || true
        [[ "$state" == Z || "$state" == X ]] && continue
        args=()
        mapfile -d '' -t args 2> /dev/null < "$dir/cmdline" || true
        if ((${#args[@]} == 0)); then
            comm=""
            IFS= read -r comm 2> /dev/null < "$dir/comm" || continue
            [[ "$comm" =~ ^(node|npm|npx|pnpm|pnpx|pnx|yarn|corepack)([^a-z]|$) ]] && rc=2
            continue
        fi
        words=()
        read -ra words <<< "${args[0]//$'\n'/ }" || true
        for word in "${words[@]}" "${args[@]:1}"; do
            name="${word##*/}"
            [[ "$name" =~ ^(npm|npx|pn|pnpm|pnpx|pnx|yarn|yarnpkg|corepack)(-cli)?(-[0-9][^/]*)?([.][cm]?js)?$ ]] || continue
            name="${BASH_REMATCH[1]}"
            seconds=$(mole_c ps -o etimes= -p "${dir##*/}" 2> /dev/null) || seconds=""
            seconds="${seconds//[[:space:]]/}"
            # No age for a process that is still there counts as recent.
            [[ -n "$seconds" || -d "$dir" ]] || break
            [[ "$seconds" =~ ^[0-9]+$ ]] && ((seconds >= CLEAN_JS_PM_SECONDS)) && break
            MOLE_MATCHED_PROCESS="$name"
            return 0
        done
    done
    return "$rc"
}

whitelist_note() {
    if [[ "$DRY_RUN" == "true" ]]; then
        printf '%s · would skip (whitelist)' "$1"
    else
        printf '%s · skipped (whitelist)' "$1"
    fi
}

# Node can rewrite both comm and argv[0] (for example, PM2 does).
# Reuse a preview snapshot only. A real cleanup needs a fresh check.
CLEAN_NODE_STATE=""
clean_node_executable() {
    local exes line rc=1
    exes=$(mole_running_exes) || return 2
    while IFS= read -r line; do
        case "$line" in
            comm:*) rc=2 ;;
            */node) return 0 ;;
        esac
    done <<< "$exes"
    return "$rc"
}

# 0 when any owner runs, 1 when none does, 2 when a probe cannot tell.
CLEAN_FLATPAK_PS_STATE=""
CLEAN_FLATPAK_PS=""
rule_owner_state() {
    local owners="$1" token probe rc=1
    MOLE_MATCHED_PROCESS=""
    [[ -n "$owners" ]] || return 1
    if [[ "$owners" == flatpak:* ]]; then
        # A dry run removes nothing, so one flatpak ps answers for all its
        # Flatpak rules; a real run asks again right before each rule.
        if [[ "$DRY_RUN" == "true" ]]; then
            if [[ -z "$CLEAN_FLATPAK_PS_STATE" ]]; then
                CLEAN_FLATPAK_PS_STATE=ok
                CLEAN_FLATPAK_PS=$(mole_flatpak_ps) || CLEAN_FLATPAK_PS_STATE=unknown
            fi
            [[ "$CLEAN_FLATPAK_PS_STATE" == ok ]] || return 2
            mole_flatpak_listed "${owners#flatpak:}" "$CLEAN_FLATPAK_PS" && return 0
            return 1
        fi
        mole_flatpak_running "${owners#flatpak:}"
        return
    fi
    if [[ "$owners" == snap:* ]]; then
        mole_snap_running "${owners#snap:}"
        return
    fi
    local -a tokens=() names=()
    IFS=',' read -ra tokens <<< "$owners"
    for token in "${tokens[@]}"; do
        [[ -n "$token" ]] || continue
        if [[ "$token" == pip-python ]]; then
            probe=0
            pip_python_running || probe=$?
            [[ $probe -eq 0 ]] && return 0
            [[ $probe -eq 1 ]] || rc=2
        elif [[ "$token" == js-pm ]]; then
            probe=0
            js_pm_running || probe=$?
            [[ $probe -eq 0 ]] && return 0
            [[ $probe -eq 1 ]] || rc=2
        elif [[ "$token" == cmd:* ]]; then
            command -v pgrep > /dev/null 2>&1 || return 2
            probe=0
            pgrep -f -u "$(id -u)" -- "${token#cmd:}" > /dev/null 2>&1 || probe=$?
            [[ $probe -eq 0 ]] && return 0
            [[ $probe -eq 1 ]] || rc=2
        else
            names+=("$token")
        fi
    done
    if [[ ${#names[@]} -gt 0 ]]; then
        probe=0
        mole_process_running "${names[@]}" || probe=$?
        [[ $probe -eq 0 ]] && return 0
        [[ $probe -eq 1 ]] || rc=2
    fi
    if [[ ",$owners," == *,node,* ]]; then
        if [[ "$DRY_RUN" == true && -n "$CLEAN_NODE_STATE" ]]; then
            probe=$CLEAN_NODE_STATE
        else
            probe=0
            clean_node_executable || probe=$?
            if [[ "$DRY_RUN" == true ]]; then CLEAN_NODE_STATE=$probe; fi
        fi
        [[ $probe -eq 0 ]] && return 0
        [[ $probe -eq 1 ]] || rc=2
    fi
    return "$rc"
}

# Selectors without an exact process match keep their usual label.
rule_owner_name() {
    local first="${MOLE_MATCHED_PROCESS:-${1%%,*}}"
    [[ "$first" == "$MOLE_SYSTEM_ELECTRON" ]] && first=electron
    first="${first//\[.\]/.}"
    first="${first#flatpak:}"
    first="${first#snap:}"
    printf '%s' "${first#cmd:}"
}

# 0 when the cache folder is not a plain folder of the user's inside $HOME
# (a symlink to another disk, an XDG_CACHE_HOME elsewhere). Every cache rule
# would refuse it anyway; clean says so once instead of reporting nothing.
cache_home_redirected() {
    local c="$MOLE_CACHE_HOME" real home_real
    [[ -e "$c" || -L "$c" ]] || return 1
    [[ "$c" == "$HOME/"* ]] || return 0
    # XDG_CACHE_HOME pointed at the config, data or state home (or a folder in
    # one) would turn "Chromium cache" into the browser profile.
    local base
    for base in "$MOLE_CONFIG_HOME" "$MOLE_DATA_HOME" "$MOLE_STATE_HOME"; do
        [[ "$c" == "$base" || "$c" == "$base/"* || "$base" == "$c/"* ]] && return 0
    done
    real=$(readlink -f -- "$c" 2> /dev/null) || return 0
    home_real=$(readlink -f -- "$HOME" 2> /dev/null) || return 0
    [[ "$real" == "$home_real${c#"$HOME"}" ]] || return 0
    [[ -d "$c" && -O "$c" ]] || return 0
    return 1
}

# A group is one or more consecutive rules sharing a label, reported as one line.
G_LABEL=""
G_KB=0
G_COUNT=0
G_NOTE=""
group_begin() {
    G_LABEL="$1"
    G_KB=0
    G_COUNT=0
    G_NOTE=""
}
group_note() { [[ -n "$G_NOTE" ]] || G_NOTE="$1"; }
group_flush() {
    [[ -n "$G_LABEL" ]] || return 0
    if ((G_COUNT > 0 && G_KB > 0)); then
        report_line "$G_LABEL" "$G_KB" "$G_COUNT"
        add_total "$G_KB" "$G_COUNT"
    elif [[ -n "$G_NOTE" ]]; then
        skip_line "$G_NOTE"
    fi
    G_LABEL=""
    return 0
}

# KB of several paths in one du walk: no process per child (a Bun cache holds
# thousands of package folders, #2120), and a hardlink shared by two children
# counts once, as removing both frees it once. A child gone mid-walk only makes
# du exit nonzero; its total line still holds the others, so the total row
# decides, not the exit status. Fails when du prints no total (an
# implementation without -c or --files0-from), so the caller can fall back.
mole_paths_kb() {
    local output total_line kb
    # mole_c fixes the locale, so the marker of -c's final row is "total".
    output=$(printf '%s\0' "$@" | mole_c du -skxc --files0-from=- 2> /dev/null) || true
    total_line="${output##*$'\n'}"
    [[ "$total_line" == *$'\t'total ]] || return 1
    kb="${total_line%$'\t'total}"
    [[ "$kb" =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$kb"
}

# Keep the old per-path measurement when the batch walk fails.
# Separate du runs can count one shared hardlink twice.
mole_rule_paths_kb() {
    local kb=0 child
    if kb=$(mole_paths_kb "$@"); then
        printf '%s\n' "$kb"
        return 0
    fi
    debug_log "Batch size measurement failed; falling back to per-path measurement"
    kb=0
    for child in "$@"; do
        kb=$((kb + $(mole_path_kb "$child")))
    done
    printf '%s\n' "$kb"
}

# Clean one rule into the current group. Only children mole_remove_cache would
# accept are sized and counted, in a dry run as in a real one.
clean_rule_collect() {
    local label="$1" root="$2" owners="$3" selector="${4:-}"
    if [[ "$selector" == tool:uv ]]; then
        clean_uv_cache "$label" "$root" "$owners"
        return 0
    fi
    if [[ "$selector" == tool:pnpm ]]; then
        clean_pnpm_store "$label" "$root" "$owners"
        return 0
    fi
    if [[ "$selector" == tool:go ]]; then
        clean_go_modcache "$label" "$root" "$owners"
        return 0
    fi
    [[ -n "$root" && -d "$root" && ! -L "$root" ]] || return 0
    local -a children=() eligible=()
    local child
    # Old agent versions whose running one cannot be told: said once, kept.
    if [[ "$selector" == versions:* ]] && ! mole_versions_probe "${selector#versions:}"; then
        local n=0
        for child in "$root"/[0-9]*; do [[ -e "$child" ]] && n=$((n + 1)); done
        ((n > 2)) && group_note "$label · skipped (process state unknown)"
        return 0
    fi
    # Reading to EOF does not mean the producer completed successfully.
    mapfile -d '' -t children < <(mole_rule_children "$root" "$selector") || return 0
    wait "$!" || return 0
    [[ ${#children[@]} -gt 0 ]] || return 0

    if mole_whitelisted "$label" "$root"; then
        group_note "$(whitelist_note "$label")"
        return 0
    fi

    # One mount snapshot for this sizing pass; mole_remove_cache reads the
    # table again right before rm.
    local _MOLE_MOUNT_SNAP_ROOT="" _MOLE_MOUNT_SNAP_PHYS="" _MOLE_MOUNT_SNAP_LIST=""
    mole_mount_snapshot "$root" || true
    local kb=0 kept=0
    for child in "${children[@]}"; do
        if mole_whitelist_keeps_child "$child"; then
            kept=$((kept + 1))
            continue
        fi
        mole_cache_child_ok "$child" "$root" || continue
        eligible+=("$child")
    done
    if [[ ${#eligible[@]} -eq 0 ]]; then
        ((kept > 0)) && group_note "$(whitelist_note "$label")"
        return 0
    fi
    kb=$(mole_rule_paths_kb "${eligible[@]}")
    ((kb >= 8)) || return 0

    # An owner that runs, or a probe that cannot tell, skips the rule.
    local rc=0
    rule_owner_state "$owners" || rc=$?
    if [[ $rc -eq 0 ]]; then
        group_note "$label · skipped while $(rule_owner_name "$owners") is running"
        return 0
    elif [[ $rc -ne 1 ]]; then
        group_note "$label · skipped (process state unknown)"
        return 0
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        G_KB=$((G_KB + kb))
        G_COUNT=$((G_COUNT + ${#eligible[@]}))
        return 0
    fi
    local removed=0 failed=0 left=0
    local -a failed_paths=()
    for child in "${eligible[@]}"; do
        if mole_remove_cache "$child" "$root" clean "$label"; then
            removed=$((removed + 1))
        else
            failed=$((failed + 1))
            failed_paths+=("$child")
        fi
    done
    if ((failed > 0)); then
        left=$(mole_rule_paths_kb "${failed_paths[@]}")
    fi
    G_KB=$((G_KB + (kb > left ? kb - left : 0)))
    G_COUNT=$((G_COUNT + removed))
    ((failed > 0)) && debug_log "$label: $failed item(s) not removed"
    return 0
}

# One rule on its own line (the tests' entry point).
clean_rule() {
    group_begin "$1"
    clean_rule_collect "$@"
    group_flush
}

# uv hardlinks (or symlinks) its cache into every virtualenv, so deleting the
# folder frees little and can break environments. Only uv's own prune runs,
# and only when uv is installed (Mac: lib/clean/dev.sh clean_uv_cache).
# The prune deletes everything in its folder that is not uv's, and uv takes
# that folder from a uv.toml where it runs: a project's `cache-dir = "/data"`
# emptied /data (reproduced 2026-12-27). So both commands run from /, the
# folder must be a plain one in the home, and the prune is told which. The
# user's own setting can still name a folder that holds more than uv's cache
# (UV_CACHE_DIR=~/shared), so one with anything else in it is left alone.
# The bucket names are uv 0.4 to 0.14's; one a later uv adds keeps the cache
# until it is listed here.
uv_cache_only() {
    local entry name
    local buckets='archive|binaries|builds|built-wheels|environments|files|flat-index|git|interpreter|osv|python|sdists|simple|wheels'
    for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        [[ -e "$entry" || -L "$entry" ]] || continue
        name="${entry##*/}"
        [[ "$name" =~ ^(CACHEDIR[.]TAG|[.]gitignore|[.]git|[.]lock|[.]tmp.*|($buckets)-v[0-9]+)$ ]] || return 1
    done
    [[ -r "$1" && -x "$1" ]]
}

clean_uv_cache() {
    local label="$1" root="$2" owners="$3" dir
    command -v uv > /dev/null 2>&1 || return 0
    dir=$(cd / && mole_c timeout 10 uv cache dir 2> /dev/null) || return 0
    [[ "$dir" == "$HOME/"* && "$dir" != *$'\n'* && -d "$dir" && ! -L "$dir" ]] || return 0
    mole_path_is_plain_home_item "$dir" || return 0
    if ! uv_cache_only "$dir"; then
        group_note "$label · left alone, $(mole_display_path "$dir") holds more than uv's cache"
        return 0
    fi
    # uv prunes the entire cache and cannot exclude individual entries.
    if mole_whitelisted "$label" "$dir" || mole_whitelisted "$label" "$root" || mole_whitelist_keeps_child "$dir"; then
        group_note "$(whitelist_note "$label")"
        return 0
    fi
    local rc=0
    rule_owner_state "$owners" || rc=$?
    if [[ $rc -eq 0 ]]; then
        group_note "$label · skipped while uv is running"
        return 0
    elif [[ $rc -ne 1 ]]; then
        group_note "$label · skipped (process state unknown)"
        return 0
    fi
    if [[ "$DRY_RUN" == "true" ]]; then
        group_note "$label · would run uv cache prune"
        return 0
    fi
    # Free space, not du: hardlinked files cost nothing to keep.
    local before after
    before=$(get_free_space_kb "$dir")
    # --foreground here and on clean's other long cleanup commands: plain
    # `timeout` moves its command to a process group of its own, where the
    # terminal's Ctrl-C does not reach, so the INT trap waited until the command
    # had finished. The expiry then signals only the command, not any children.
    if (cd / && UV_LOCK_TIMEOUT=10 mole_c timeout --foreground 300 uv --cache-dir "$dir" cache prune > /dev/null 2>&1); then
        after=$(get_free_space_kb "$dir")
        log_operation clean REMOVED "$dir" "uv cache prune"
        if ((after > before)); then
            G_KB=$((G_KB + after - before))
            G_COUNT=$((G_COUNT + 1))
        fi
    else
        debug_log "uv cache prune failed"
    fi
    return 0
}

# pnpm links its store into every project's node_modules, so only its own
# `pnpm store prune` runs: it removes the packages no project uses any more
# (Mac: lib/clean/dev.sh clean_pnpm_stores). It would also drop the metadata
# cache and expired pnpx packages, which have a rule and owners of their own
# and which a server started with pnpx still runs from, so it is given an empty
# cache folder instead. Both commands run in a scratch folder with a workspace
# file, so no project's package.json or settings pick another pnpm, and the
# folder is writable, which `store path` needs. Corepack may not download, and
# is told where it keeps its pnpm, since it looks in the cache folder too.
# On btrfs, XFS and bcachefs pnpm clones files instead of linking them; prune
# then takes every package for unused and frees little, so it does not run.
clean_pnpm_store() {
    local rc=0
    command -v pnpm > /dev/null 2>&1 || return 0
    mkdir -p "$MOLE_CACHE_HOME/mole" 2> /dev/null || return 0
    CLEAN_SCRATCH=$(mktemp -d "$MOLE_CACHE_HOME/mole/pnpm.XXXXXX" 2> /dev/null) || return 0
    printf 'packages:\n  - .\n' > "$CLEAN_SCRATCH/pnpm-workspace.yaml"
    printf '{}\n' > "$CLEAN_SCRATCH/package.json"
    clean_pnpm_store_in "$CLEAN_SCRATCH" "$@" || rc=$?
    drop_scratch
    return "$rc"
}

clean_pnpm_store_in() {
    local scratch="$1" label="$2" root="$3" owners="$4" dir fs
    local -a offline=(env COREPACK_ENABLE_NETWORK=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0 COREPACK_ENABLE_PROJECT_SPEC=0
        COREPACK_HOME="${COREPACK_HOME:-$MOLE_CACHE_HOME/node/corepack}" XDG_CACHE_HOME="$scratch/cache")
    dir=$(cd "$scratch" && mole_c "${offline[@]}" timeout 20 pnpm store path 2> /dev/null) || {
        debug_log "pnpm store path failed; the store is left alone"
        return 0
    }
    [[ "$dir" == "$HOME/"* && "$dir" != *$'\n'* && -d "$dir" && ! -L "$dir" ]] || return 0
    mole_path_is_plain_home_item "$dir" || return 0
    fs=$(mole_c stat -f -c %T -- "$dir" 2> /dev/null) || return 0
    case "$fs" in btrfs | xfs | bcachefs) return 0 ;; esac
    # pnpm prunes the whole store and cannot leave out single packages.
    if mole_whitelisted "$label" "$dir" || mole_whitelisted "$label" "$root" || mole_whitelist_keeps_child "$dir"; then
        group_note "$(whitelist_note "$label")"
        return 0
    fi
    local rc=0
    rule_owner_state "$owners" || rc=$?
    if [[ $rc -eq 0 ]]; then
        group_note "$label · skipped while ${MOLE_MATCHED_PROCESS:-pnpx} is running"
        return 0
    elif [[ $rc -ne 1 ]]; then
        group_note "$label · skipped (process state unknown)"
        return 0
    fi
    if [[ "$DRY_RUN" == "true" ]]; then
        group_note "$label · would run pnpm store prune"
        return 0
    fi
    # Free space, not du: a package a project still links costs nothing to keep.
    local before after
    before=$(get_free_space_kb "$dir")
    if (cd "$scratch" && mole_c "${offline[@]}" timeout --foreground 300 pnpm --config.cache-dir="$scratch/cache" store prune > /dev/null 2>&1); then
        after=$(get_free_space_kb "$dir")
        log_operation clean REMOVED "$dir" "pnpm store prune"
        if ((after > before)); then
            G_KB=$((G_KB + after - before))
            G_COUNT=$((G_COUNT + 1))
        fi
    else
        debug_log "pnpm store prune failed"
    fi
    return 0
}

# Go leaves its module files read-only, so only `go clean -modcache` can empty
# the cache, and it removes the root itself. It runs only when GOMODCACHE is
# Go's own <first GOPATH entry>/pkg/mod inside the home, owned by this user,
# reached through no link below the home and with nothing mounted in it, and
# when no whitelist entry sits inside it, since the command takes the whole
# tree (Mac: lib/clean/dev.sh clean_go_cache_root). GOTOOLCHAIN=local keeps
# `go env` from downloading a toolchain a go.mod in the folder asks for, and
# GOFLAGS is pinned to the harmless -modcacherw because `go clean` honors it:
# a `-fuzzcache` or `-cache` exported or saved with `go env -w` would empty a
# cache this rule never checked or listed, and an empty value does not
# override the saved one.
clean_go_modcache() {
    local label="$1" root="$2" owners="$3" out dir gopath
    command -v go > /dev/null 2>&1 || return 0
    out=$(cd / && mole_c env GOTOOLCHAIN=local GOFLAGS=-modcacherw timeout 10 go env GOMODCACHE GOPATH 2> /dev/null) || return 0
    [[ "$out" == *$'\n'* ]] || return 0
    dir="${out%%$'\n'*}"
    gopath="${out#*$'\n'}"
    [[ "$gopath" != *$'\n'* && -n "$gopath" ]] || return 0
    gopath="${gopath%%:*}"
    gopath="${gopath%/}"
    [[ "$dir" == "$gopath/pkg/mod" && "$gopath" == "$HOME/"* ]] || return 0
    [[ -d "$dir" && ! -L "$dir" && -O "$dir" ]] || return 0
    mole_rule_root_ok "$dir" || return 0
    mole_path_is_plain_home_item "$dir" || return 0
    if mole_whitelisted "$label" "$dir" || mole_whitelisted "$label" "$root" || mole_whitelist_keeps_child "$dir"; then
        group_note "$(whitelist_note "$label")"
        return 0
    fi
    local kb
    kb=$(mole_path_kb "$dir")
    ((kb >= 8)) || return 0
    local rc=0
    rule_owner_state "$owners" || rc=$?
    if [[ $rc -eq 0 ]]; then
        group_note "$label · skipped while $(rule_owner_name "$owners") is running"
        return 0
    elif [[ $rc -ne 1 ]]; then
        group_note "$label · skipped (process state unknown)"
        return 0
    fi
    if [[ "$DRY_RUN" == "true" ]]; then
        G_KB=$((G_KB + kb))
        G_COUNT=$((G_COUNT + 1))
        return 0
    fi
    # Right before the command: still a plain folder, and no mount inside that
    # Go's own removal would walk into.
    mole_path_is_plain_home_item "$dir" && [[ -d "$dir" && ! -L "$dir" ]] || return 0
    rc=0
    mole_mount_within "$dir" || rc=$?
    if [[ $rc -ne 1 ]]; then
        debug_log "$label: a mount at or below $dir, kept"
        return 0
    fi
    local ok=true
    (cd / && mole_c env GOTOOLCHAIN=local GOFLAGS=-modcacherw GOMODCACHE="$dir" timeout --foreground 300 go clean -modcache > /dev/null 2>&1) || ok=false
    local left=0
    [[ -d "$dir" ]] && left=$(mole_path_kb "$dir")
    if ((kb > left)); then
        if [[ "$ok" == true ]]; then
            log_operation clean REMOVED "$dir" "go clean -modcache"
        else
            log_operation clean REMOVED "$dir" "go clean -modcache, partial"
        fi
        G_KB=$((G_KB + kb - left))
        G_COUNT=$((G_COUNT + 1))
    fi
    [[ "$ok" == true ]] || debug_log "go clean -modcache failed"
    return 0
}

clean_user_rules() {
    local current="" section label root owners selector redirected=false told=false
    cache_home_redirected && redirected=true
    while IFS='|' read -r section label root owners selector; do
        [[ -n "$section" ]] || continue
        [[ "$section" == "GPU shaders" && "$GPU_SHADERS" != true ]] && continue
        if [[ "$section" != "$current" ]]; then
            group_flush
            if [[ -n "$current" ]]; then
                stop_section_spinner
                end_section
            fi
            current="$section"
            start_section "$section"
        fi
        if [[ "$redirected" == true && "$root" == "$MOLE_CACHE_HOME/"* ]]; then
            if [[ "$told" == false ]]; then
                group_flush
                skip_line "Cache folder $(mole_display_path "$MOLE_CACHE_HOME") is redirected elsewhere · left alone"
                told=true
            fi
            continue
        fi
        [[ "$label" == "$G_LABEL" ]] || {
            group_flush
            group_begin "$label"
        }
        start_section_spinner "Scanning $label..."
        clean_rule_collect "$label" "$root" "$owners" "$selector"
    done < <(mole_clean_rules)
    group_flush
    stop_section_spinner
    [[ -n "$current" ]] && end_section
    return 0
}

clean_trash() {
    start_section "Trash"
    local files="$MOLE_TRASH_DIR/files" info="$MOLE_TRASH_DIR/info"
    if [[ ! -d "$files" || -L "$files" ]]; then
        end_section
        return 0
    fi
    local -a entries=() eligible=()
    local e
    mapfile -d '' -t entries < <(find "$files" -mindepth 1 -maxdepth 1 -print0 2> /dev/null)
    if ! wait "$!" || [[ ${#entries[@]} -eq 0 ]]; then
        end_section
        return 0
    fi
    if mole_whitelisted "Trash" "$MOLE_TRASH_DIR"; then
        skip_line "$(whitelist_note Trash)"
        end_section
        return 0
    fi
    # One mount snapshot for this sizing pass; mole_remove_cache reads the
    # table again right before rm.
    local _MOLE_MOUNT_SNAP_ROOT="" _MOLE_MOUNT_SNAP_PHYS="" _MOLE_MOUNT_SNAP_LIST=""
    mole_mount_snapshot "$files" || true
    local kb=0 removed=0 left=0 meta
    for e in "${entries[@]}"; do
        # Keep the payload and its restore record together.
        mole_whitelist_keeps_child "$e" && continue
        mole_whitelist_keeps_child "$info/${e##*/}.trashinfo" && continue
        mole_cache_child_ok "$e" "$files" || continue
        eligible+=("$e")
    done
    if [[ ${#eligible[@]} -gt 0 ]]; then
        kb=$(mole_rule_paths_kb "${eligible[@]}")
    fi
    if [[ "$DRY_RUN" == "true" ]]; then
        if [[ ${#eligible[@]} -gt 0 ]]; then
            report_line "Trash" "$kb" "${#eligible[@]}"
            add_total "$kb" "${#eligible[@]}"
        fi
        end_section
        return 0
    fi
    local -a failed_entries=()
    for e in ${eligible[@]+"${eligible[@]}"}; do
        if mole_remove_cache "$e" "$files" clean "Trash"; then
            removed=$((removed + 1))
            meta="$info/${e##*/}.trashinfo"
            if [[ -f "$meta" ]]; then
                mole_remove_cache "$meta" "$info" clean "Trash info" || true
            fi
        else
            failed_entries+=("$e")
        fi
    done
    if [[ ${#failed_entries[@]} -gt 0 ]]; then
        left=$(mole_rule_paths_kb "${failed_entries[@]}")
    fi
    kb=$((kb > left ? kb - left : 0))
    if ((removed > 0)); then
        report_line "Trash" "$kb" "$removed"
        add_total "$kb" "$removed"
    fi
    end_section
}

# The largest ~/.cache folders no rule knows: listed with their size, never
# selected. Folders that hold a rule's root (JetBrains, mozilla) are left out.
unknown_cache_rows() {
    local c="$MOLE_CACHE_HOME"
    [[ -d "$c" && ! -L "$c" ]] || return 0
    cache_home_redirected && return 0
    local -a roots=()
    local section label root rest
    while IFS='|' read -r section label root rest; do
        [[ -n "$root" ]] && roots+=("$root")
    done < <(mole_clean_rules)
    local rows="" kb path known r
    while IFS=$'\t' read -r -d '' kb path; do
        [[ "$path" == "$c/"* && "${path#"$c/"}" != */* ]] || continue
        [[ "$kb" =~ ^[0-9]+$ ]] || continue
        ((kb >= 102400)) || continue
        known=false
        for r in "${roots[@]}"; do
            [[ "$r" == "$path" || "$r" == "$path/"* ]] && known=true && break
        done
        [[ "$known" == false && "$path" != "$c/mole" ]] || continue
        rows+="$kb"$'\t'"$path"$'\n'
    done < <(mole_c du -xk -d 1 -0 -- "$c" 2> /dev/null)
    printf '%s' "$rows" | sort -t $'\t' -k1,1 -rn | sed -n 1,5p
}

# What coding agents leave outside ~/.cache, listed from 500MB up and never
# removed: worktrees and temp checkouts can hold the only copy of someone's
# work (tw93/Mole#1898, #1248), and OpenCode's database is its chat history.
readonly CLEAN_LEFTOVER_MIN_KB=512000
# Folders of agent worktrees, one per line: the apps' own, then
# <repo>/.claude/worktrees and <repo>/.codex/worktrees below purge's roots.
agent_worktree_folders() {
    local root
    {
        printf '%s\n' "$HOME/.claude/worktrees" "$HOME/.codex/worktrees" "$HOME/.t3/worktrees"
        if mole_purge_load_roots; then
            for root in "${MOLE_PURGE_ROOTS[@]+"${MOLE_PURGE_ROOTS[@]}"}"; do
                mole_c timeout 20 find "$root" -xdev -maxdepth 5 \
                    \( -name $'*\n*' -o -name node_modules -o -name .git -o -name target -o -name .venv -o -name venv \) -prune -o \
                    -type d \( -path '*/.claude/worktrees' -o -path '*/.codex/worktrees' \) -print -prune 2> /dev/null || true
            done
        fi
    } | sort -u
}

# Size in KB, -1 when du did not finish in time. Files du may not read (a
# container's) only make the number smaller.
leftover_kb() {
    local out rc=0
    out=$(mole_c timeout 30 du -skx -- "$1" 2> /dev/null) || rc=$?
    out="${out%%$'\t'*}"
    if [[ $rc -ne 124 && "$out" =~ ^[0-9]+$ ]]; then printf '%s' "$out"; else printf '%s' -1; fi
}

# "<kb>\t<path>\t<command>" per row.
agent_leftover_rows() {
    local dir kb db
    while IFS= read -r dir; do
        [[ -d "$dir" && ! -L "$dir" ]] || continue
        # A folder du cannot finish in time is likely the largest of all.
        kb=$(leftover_kb "$dir")
        ((kb == -1 || kb >= CLEAN_LEFTOVER_MIN_KB)) || continue
        printf '%s\t%s\t%s\n' "$kb" "$dir" "git worktree remove <folder>"
    done < <(agent_worktree_folders)
    db="$MOLE_DATA_HOME/opencode/opencode.db"
    if [[ -f "$db" && ! -L "$db" ]]; then
        kb=$(leftover_kb "$db")
        ((kb >= CLEAN_LEFTOVER_MIN_KB)) && printf '%s\t%s\t%s\n' "$kb" "$db" "OpenCode chat history"
    fi
    return 0
}

# The user's three largest folders and files directly in /tmp. A tmpfs is
# memory, emptied at every boot, so it is not listed.
CLEAN_TEMP_DIR=/tmp
temp_folder_rows() {
    local kb path fs rows rc=0
    [[ -d "$CLEAN_TEMP_DIR" && ! -L "$CLEAN_TEMP_DIR" ]] || return 0
    fs=$(mole_c stat -f -c %T -- "$CLEAN_TEMP_DIR" 2> /dev/null) || return 0
    [[ "$fs" != tmpfs && "$fs" != ramfs ]] || return 0
    rows=$(mole_c timeout 30 du -xak -d 1 -- "$CLEAN_TEMP_DIR" 2> /dev/null) || rc=$?
    ((rc == 124)) && printf '%s\t%s\t\n' -1 "$CLEAN_TEMP_DIR"
    while IFS=$'\t' read -r kb path; do
        [[ "$kb" =~ ^[0-9]+$ && "$path" == "$CLEAN_TEMP_DIR/"* && "$path" != *$'\n'* ]] || continue
        ((kb >= CLEAN_LEFTOVER_MIN_KB)) && [[ ! -L "$path" && -O "$path" ]] || continue
        printf '%s\t%s\t\n' "$kb" "$path"
    done <<< "$rows" | sort -t $'\t' -k1,1 -rn | sed -n 1,3p
}

report_not_cleaned() {
    local rows kb path hint size
    local -a lines=()
    start_section_spinner "Looking for large folders..."
    rows=$(unknown_cache_rows; agent_leftover_rows; temp_folder_rows)
    stop_section_spinner
    while IFS=$'\t' read -r kb path hint; do
        [[ -n "$path" ]] || continue
        mole_whitelisted "" "$path" && continue
        if [[ "$kb" == -1 ]]; then size="size not measured"; else size=$(colorize_human_size "$(bytes_to_human_kb "$kb")"); fi
        lines+=("$(mole_display_path "$path") · $size${hint:+, ${GRAY}$hint${NC}}")
    done < <(sort -t $'\t' -k1,1 -rn <<< "$rows")
    [[ ${#lines[@]} -gt 0 ]] || return 0
    start_section "Not cleaned"
    for path in "${lines[@]}"; do review_line "$path"; done
    end_section
}

# "421.20 MiB" / "225.0M" -> KB
human_to_kb() {
    awk -v v="$1" 'BEGIN {
        n = v + 0; u = v; sub(/^[0-9.]+ */, "", u); u = toupper(substr(u, 1, 1))
        m = 1 / 1024
        if (u == "K") m = 1; else if (u == "M") m = 1024; else if (u == "G") m = 1048576; else if (u == "T") m = 1073741824
        printf "%d", n * m
    }'
}

journal_usage_kb() {
    local usage
    usage=$(mole_c journalctl --disk-usage 2> /dev/null | grep -oE 'take up [0-9.]+[KMGT]?' | awk '{print $3}') || usage=""
    [[ -n "$usage" ]] || return 1
    human_to_kb "$usage"
}

PACMAN_CACHE_DIR=/var/cache/pacman/pkg
have_paccache() { command -v paccache > /dev/null 2>&1 && [[ -d "$PACMAN_CACHE_DIR" ]]; }
have_journal() { command -v journalctl > /dev/null 2>&1; }
# System locations are set here, never from the environment: they decide what
# runs under sudo. Tests that source this file reassign them.
APT_ARCHIVES_DIR=/var/cache/apt/archives
have_apt_cache() { command -v apt-get > /dev/null 2>&1 && command -v dpkg > /dev/null 2>&1 && [[ -d "$APT_ARCHIVES_DIR" ]]; }
SNAPD_SNAPS_DIR=/var/lib/snapd/snaps
DNF4_CACHE_DIR=/var/cache/dnf
DNF5_CACHE_DIR=/var/cache/libdnf5
RPM_OSTREE_CACHE_DIR=/var/cache/rpm-ostree
have_rpm_ostree_cache() { mole_ostree_system && [[ -d "$RPM_OSTREE_CACHE_DIR" ]]; }
have_flatpak() { command -v flatpak > /dev/null 2>&1; }
have_user_flatpak() { have_flatpak && [[ -d "$MOLE_DATA_HOME/flatpak/repo" ]]; }
SYSTEM_FLATPAK_DIR=/var/lib/flatpak
have_system_flatpak() { have_flatpak && [[ -d "$SYSTEM_FLATPAK_DIR/repo" ]]; }

# What the sudo step covers on this machine, for the prompt and skip lines.
sudo_items_label() {
    local -a items=()
    if have_paccache || have_apt_cache || have_rpm_ostree_cache; then items+=("Package cache"); fi
    have_journal && items+=("journal")
    local IFS=','
    local joined="${items[*]}"
    joined="${joined//,/, }"
    # Capitalize the first item only.
    printf '%s' "${joined^}" | sed -E 's/, ([^,]+)$/ and \1/'
}

# The label with its verb: "Journal needs sudo", "Package cache and journal need sudo".
sudo_items_phrase() {
    local what
    what=$(sudo_items_label)
    if [[ "$what" == *" and "* ]]; then echo "$what need sudo"; else echo "$what needs sudo"; fi
}

# Ask for sudo once, before anything is cleaned, like Mole CLI (macOS): Enter
# or any other key asks for the password, Space skips the sudo items, ESC or q
# cancels.
prompt_for_system_clean() {
    [[ "$DRY_RUN" != "true" && "$EUID" -ne 0 ]] || return 0
    have_paccache || have_apt_cache || have_rpm_ostree_cache || have_journal || return 0
    if sudo -n true 2> /dev/null; then
        mole_sudo_ready && SYSTEM_READY=true
        [[ -t 1 ]] && echo -e "${GREEN}${ICON_SUCCESS}${NC} Admin access already available"
        return 0
    fi
    [[ -t 0 ]] || return 0
    local key what
    what=$(sudo_items_phrase)
    while true; do
        echo -ne "${PURPLE}${ICON_ARROW}${NC} $what. ${GREEN}Enter${NC} continue, ${GRAY}Space${NC} skip: "
        key=$(read_key) || key="QUIT"
        case "$key" in
            ENTER)
                printf '\r\033[K'
                mole_sudo_ready && SYSTEM_READY=true
                break
                ;;
            SPACE)
                # Whatever followed the key (a password that starts with a
                # space or q) is dropped too, so it never reaches the shell.
                drain_pending_input
                echo -e "${GRAY}Skipped${NC}"
                break
                ;;
            QUIT)
                drain_pending_input
                echo -e "${GRAY}Cancelled${NC}"
                exit 0
                ;;
            *)
                # Someone typing the password straight away: never a skip
                # (Mole CLI (macOS)'s rule). The keys already typed are dropped
                # so none reach the shell, and sudo's own prompt asks.
                drain_pending_input
                printf '\r\033[K'
                mole_sudo_ready && SYSTEM_READY=true
                break
                ;;
        esac
    done
}

# Unused Flatpak runtimes of the user installation, through flatpak itself
# (pinned runtimes and those an app uses stay); no sudo.
clean_flatpak_unused() {
    local dir="$MOLE_DATA_HOME/flatpak" label="Unused Flatpak runtimes"
    if mole_whitelisted "$label" "$dir"; then
        skip_line "$(whitelist_note "$label")"
        return 0
    fi
    if [[ "$DRY_RUN" == "true" ]]; then
        skip_line "$label · would run flatpak uninstall --user --unused"
        return 0
    fi
    local before after
    before=$(mole_path_kb "$dir")
    if mole_c timeout --foreground 900 flatpak uninstall --user --unused --noninteractive > /dev/null 2>&1; then
        after=$(mole_path_kb "$dir")
        log_operation clean REMOVED "$dir" "flatpak uninstall --user --unused, $(bytes_to_human_kb "$before") before, $(bytes_to_human_kb "$after") after"
        if ((before > after)); then
            report_line "$label" "$((before - after))" 1
            add_total "$((before - after))" 1
        fi
    else
        log_error "flatpak uninstall --user --unused failed"
    fi
}

# Report-only: the system installation's unused runtimes. Under sudo, flatpak
# may not see the desktop user's per-user apps and could remove a system
# runtime they still use, so Mole runs nothing there. No read-only flatpak
# query says which runtimes are unused, so the line names the command only.
report_system_flatpak_unused() {
    local label="Unused Flatpak runtimes (system)"
    mole_whitelisted "$label" "$SYSTEM_FLATPAK_DIR" && return 0
    # Quiet when the system installation holds no runtime at all.
    [[ -n "$(mole_c timeout 20 flatpak list --system --runtime --columns=ref 2> /dev/null)" ]] || return 0
    review_line "$label · ${GRAY}sudo flatpak uninstall --system --unused${NC}"
}

# Report-only: core dumps systemd-coredump kept. Never removed by Mole. Counts
# and sizes the core.* files the printed command removes: coredumpctl lists the
# journal's crash records, which outlive their files and, without journal
# access, cover only this user's programs.
COREDUMP_DIR=/var/lib/systemd/coredump
report_coredumps() {
    [[ -d "$COREDUMP_DIR" ]] || return 0
    local sizes size count=0 kb=0
    sizes=$(mole_c timeout 10 find "$COREDUMP_DIR" -mindepth 1 -maxdepth 1 -type f -name 'core.*' -printf '%k\n' 2> /dev/null) || return 0
    while read -r size; do
        [[ "$size" =~ ^[0-9]+$ ]] || continue
        count=$((count + 1))
        kb=$((kb + size))
    done <<< "$sizes"
    ((kb >= 1024)) || return 0
    review_line "Core dumps · $(mole_count_label "$count" dump), $(colorize_human_size "$(bytes_to_human_kb "$kb")"), ${GRAY}sudo rm /var/lib/systemd/coredump/core.*${NC}"
}

# The system sockets, set here and never from the environment; tests that
# source this file reassign it (CI containers have the host's
# /var/run/docker.sock mounted).
MOLE_DOCKER_SYSTEM_SOCKETS="/var/run/docker.sock /run/docker.sock"

# 0 when a Docker daemon socket exists to ask: DOCKER_HOST's unix path, else
# the system, Docker Desktop (~/.docker/desktop) and rootless sockets. A tcp
# DOCKER_HOST is the user's own choice.
docker_daemon_present() {
    local host="${DOCKER_HOST:-}"
    if [[ -n "$host" ]]; then
        [[ "$host" == unix://* ]] || return 0
        [[ -S "${host#unix://}" ]]
        return
    fi
    local sys
    # shellcheck disable=SC2086  # A space-separated list on purpose.
    for sys in $MOLE_DOCKER_SYSTEM_SOCKETS; do
        [[ -S "$sys" ]] && return 0
    done
    [[ -S "$HOME/.docker/desktop/docker.sock" ]] && return 0
    [[ -n "${XDG_RUNTIME_DIR:-}" && -S "$XDG_RUNTIME_DIR/docker.sock" ]]
}

# Docker system df reports decimal sizes. Keep the existing KiB threshold
# and the binary conversions used by journalctl and Podman.
docker_size_kb() {
    LC_ALL=C awk -v size="$1" 'BEGIN {
        if (size !~ /^[0-9]+([.][0-9]+)?([kKMGTPE]?B)$/) exit
        unit = size
        sub(/^[0-9.]+/, "", unit)
        power = index("KMGTPE", toupper(substr(unit, 1, 1)))
        printf "%.0f", int((size + 0) * (1000 ^ power) / 1024)
    }'
}

# Report-only: what Docker or Podman says it could reclaim, when it answers
# without sudo. Mole never prunes containers, images or volumes. Podman is
# asked only when its storage exists (podman system df would create it), and
# Docker only when a daemon socket is there.
report_container_storage() {
    local tool out type reclaim total kb
    for tool in docker podman; do
        command -v "$tool" > /dev/null 2>&1 || continue
        if [[ "$tool" == podman ]]; then
            [[ -d "$MOLE_DATA_HOME/containers" ]] || continue
        else
            docker_daemon_present || continue
        fi
        out=$(mole_c timeout 10 "$tool" system df --format '{{.Type}}\t{{.Reclaimable}}' 2> /dev/null) || continue
        total=0
        while IFS=$'\t' read -r type reclaim; do
            [[ -n "$type" ]] || continue
            if [[ "$tool" == docker ]]; then
                kb=$(docker_size_kb "${reclaim%% *}")
            else
                kb=$(human_to_kb "${reclaim%% *}")
            fi
            [[ "$kb" =~ ^[0-9]+$ ]] && total=$((total + kb))
        done <<< "$out"
        ((total >= 102400)) || continue
        review_line "${tool^} reclaimable · $(colorize_human_size "$(bytes_to_human_kb "$total")"), ${GRAY}$tool system prune${NC}"
    done
}

clean_system() {
    local have_paccache=false have_apt=false have_journal=false have_ostree=false user_flatpak=false system_flatpak=false
    have_paccache && have_paccache=true
    have_apt_cache && have_apt=true
    have_rpm_ostree_cache && have_ostree=true
    have_journal && have_journal=true
    have_user_flatpak && user_flatpak=true
    have_system_flatpak && system_flatpak=true

    start_section "System"
    [[ "$user_flatpak" == "true" ]] && clean_flatpak_unused

    if [[ "$have_paccache" == "true" || "$have_apt" == "true" || "$have_ostree" == "true" || "$have_journal" == "true" ]]; then
        if [[ "$EUID" -eq 0 ]]; then
            # As root nobody is asked for a password, so nothing outside /root
            # goes without a word: the user runs the command.
            [[ "$have_paccache" == "true" ]] && skip_line "Package cache · left alone as root, paccache -rk2"
            [[ "$have_apt" == "true" ]] && skip_line "Package cache · left alone as root, apt-get autoclean"
            [[ "$have_ostree" == "true" ]] && skip_line "Package cache · left alone as root, rpm-ostree cleanup --base --repomd"
            [[ "$have_journal" == "true" ]] && report_journal
        elif [[ "$DRY_RUN" != "true" && "$SYSTEM_READY" != "true" ]]; then
            skip_line "$(sudo_items_label) · skipped without sudo"
        else
            clean_system_sudo_items "$have_paccache" "$have_journal" "$have_apt" "$have_ostree"
        fi
    fi
    [[ "$system_flatpak" == "true" ]] && report_system_flatpak_unused
    report_snap_revisions
    report_dnf_packages

    report_coredumps
    report_container_storage
    end_section
}

report_journal() {
    local kb
    kb=$(journal_usage_kb) || return 0
    ((kb >= 102400)) || return 0
    mole_whitelisted "Journal logs" /var/log/journal && return 0
    review_line "Journal logs · $(colorize_human_size "$(bytes_to_human_kb "$kb")"), ${GRAY}journalctl --vacuum-time=2weeks${NC}"
}

clean_system_sudo_items() {
    local have_paccache="$1" have_journal="$2" have_apt="${3:-false}" have_ostree="${4:-false}"
    if [[ "$have_paccache" == "true" ]]; then
        if mole_whitelisted "Package cache" "$PACMAN_CACHE_DIR"; then
            skip_line "$(whitelist_note "Package cache")"
        elif [[ -e /var/lib/pacman/db.lck ]]; then
            skip_line "Package cache · skipped while pacman is running"
        else
            local out kb=0 count=0
            out=$(mole_c paccache -dk2 2> /dev/null | tail -1) || out=""
            if [[ "$out" =~ ([0-9]+)\ candidate.*saved:\ ([0-9.]+\ [KMGT]i?B) ]]; then
                count="${BASH_REMATCH[1]}"
                kb=$(human_to_kb "${BASH_REMATCH[2]}")
            fi
            if ((count > 0)); then
                # On a subvolume snapper snapshots (Omarchy snapshots / before
                # each update), the old packages stay in those snapshots: the
                # space comes back only as they rotate, so it is not counted as
                # freed. A probe that cannot tell keeps the plain row.
                local note=" ${GRAY}(keeps 2)${NC}" freed_kb="$kb" state=0
                mole_snapshot_state "$PACMAN_CACHE_DIR" || state=$?
                if ((state == 0)); then
                    note=" ${GRAY}(keeps 2, freed as snapshots rotate)${NC}"
                    freed_kb=0
                fi
                if [[ "$DRY_RUN" == "true" ]]; then
                    report_line "Package cache, older versions" "$kb" "$count" "$note"
                    add_total "$freed_kb" "$count"
                elif mole_c sudo paccache -rk2 > /dev/null 2>&1; then
                    report_line "Package cache, older versions" "$kb" "$count" "$note"
                    log_operation clean REMOVED "$PACMAN_CACHE_DIR" "paccache -rk2, $count files"
                    add_total "$freed_kb" "$count"
                else
                    log_error "paccache -rk2 failed"
                fi
            fi
        fi
    fi

    [[ "$have_apt" == "true" ]] && clean_apt_cache
    [[ "$have_ostree" == "true" ]] && clean_rpm_ostree_cache

    if [[ "$have_journal" == "true" ]]; then
        local before after
        if mole_whitelisted "Journal logs" /var/log/journal; then
            skip_line "$(whitelist_note "Journal logs")"
        else
            before=$(journal_usage_kb) || before=""
            if [[ "$DRY_RUN" == "true" ]]; then
                ((before > 0)) && skip_line "Journal logs older than 2 weeks · journal uses $(bytes_to_human_kb "$before") now"
            elif mole_c sudo journalctl --vacuum-time=2weeks > /dev/null 2>&1; then
                after=$(journal_usage_kb) || after=""
                if [[ -z "$before" || -z "$after" ]]; then
                    log_operation clean REMOVED /var/log/journal "journalctl --vacuum-time=2weeks"
                    return 0
                fi
                # The vacuum ran as root; it is logged even when the size could
                # not be read before and after.
                log_operation clean REMOVED /var/log/journal "journalctl --vacuum-time=2weeks, $(bytes_to_human_kb "$before") before, $(bytes_to_human_kb "$after") after"
                if ((before > after)); then
                    report_line "Journal logs older than 2 weeks" "$((before - after))" 1
                    add_total "$((before - after))" 1
                fi
            fi
        fi
    fi

    return 0
}

# apt's own answer to what autoclean would delete: "Del <pkg> <ver> [<size>]"
# per package file that can no longer be downloaded. Prints "<count> <kb>".
apt_autoclean_preview() {
    # apt prints sizes in powers of 1000 (300 kB is 300000 bytes).
    mole_c apt-get -s autoclean 2> /dev/null | LC_ALL=C awk '
        /^Del [^ ]+ [^ ]+ \[[0-9.,]+ ?[kKMGT]?B\]$/ {
            s = $NF; sub(/\]$/, "", s); v = $(NF - 1); sub(/^\[/, "", v); gsub(/,/, "", v)
            if (v ~ /B\]?$/) { s = v; v = v + 0; sub(/^[0-9.]+/, "", s) }
            u = toupper(substr(s, 1, 1)); m = 1
            if (u == "K") m = 1e3; else if (u == "M") m = 1e6; else if (u == "G") m = 1e9; else if (u == "T") m = 1e12
            n++; bytes += v * m
        }
        END { printf "%d %d\n", n, bytes / 1024 }'
}

# Debian and Ubuntu: apt-get autoclean deletes only the package files apt can
# no longer download, the counterpart of paccache -rk2; apt-get clean, which
# empties the cache, is never run. Skipped while apt or dpkg runs.
clean_apt_cache() {
    if mole_whitelisted "Package cache" "$APT_ARCHIVES_DIR"; then
        skip_line "$(whitelist_note "Package cache")"
        return 0
    fi
    local busy=0
    mole_apt_busy || busy=$?
    if [[ $busy -ne 1 ]]; then
        skip_line "Package cache · skipped while apt or dpkg is running"
        return 0
    fi
    # awk can emit a subtotal even if apt-get exits with an error.
    local count kb preview
    preview=$(apt_autoclean_preview) || return 0
    read -r count kb <<< "$preview" || return 0
    ((count > 0)) || return 0
    local note=" ${GRAY}(no longer downloadable)${NC}" freed_kb="$kb" state=0
    mole_snapshot_state "$APT_ARCHIVES_DIR" || state=$?
    if ((state == 0)); then
        note=" ${GRAY}(no longer downloadable, freed as snapshots rotate)${NC}"
        freed_kb=0
    fi
    if [[ "$DRY_RUN" == "true" ]]; then
        report_line "Package cache, old package files" "$kb" "$count" "$note"
        add_total "$freed_kb" "$count"
    elif mole_c sudo apt-get autoclean > /dev/null 2>&1; then
        report_line "Package cache, old package files" "$kb" "$count" "$note"
        log_operation clean REMOVED "$APT_ARCHIVES_DIR" "apt-get autoclean, $count files"
        add_total "$freed_kb" "$count"
    else
        log_error "apt-get autoclean failed"
    fi
}

# Fedora Atomic: rpm-ostree cleanup --base --repomd removes the repository
# metadata rpm-ostree downloads again when it needs it and temporary files of
# interrupted runs, and leaves every deployment as it is. --pending and
# --rollback, which drop a waiting update or the system to roll back to, are
# never run. Skipped while rpm-ostree works, or when it cannot be asked.
clean_rpm_ostree_cache() {
    local label="rpm-ostree metadata cache" before after
    if mole_whitelisted "$label" "$RPM_OSTREE_CACHE_DIR"; then
        skip_line "$(whitelist_note "$label")"
        return 0
    fi
    before=$(mole_path_kb "$RPM_OSTREE_CACHE_DIR")
    ((before >= 1024)) || return 0
    local idle=0
    mole_ostree_idle || idle=$?
    if [[ $idle -eq 1 ]]; then
        skip_line "$label · skipped while rpm-ostree is running"
        return 0
    elif [[ $idle -ne 0 ]]; then
        skip_line "$label · skipped, rpm-ostree could not be asked"
        return 0
    fi
    if [[ "$DRY_RUN" == "true" ]]; then
        report_line "$label" "$before" 1
        add_total "$before" 1
    elif mole_c sudo rpm-ostree cleanup --base --repomd > /dev/null 2>&1; then
        after=$(mole_path_kb "$RPM_OSTREE_CACHE_DIR")
        log_operation clean REMOVED "$RPM_OSTREE_CACHE_DIR" "rpm-ostree cleanup --base --repomd"
        ((before > after)) || return 0
        report_line "$label" "$((before - after))" 1
        add_total "$((before - after))" 1
    else
        log_error "rpm-ostree cleanup failed"
    fi
}

# dnf deletes downloaded packages itself after each transaction; what stays
# (keepcache, a transaction that was cancelled) can only be emptied whole,
# which Mole does not do, so it is reported with the command.
report_dnf_packages() {
    mole_dnf_system || return 0
    # Each generation cleans only its own folder, and both can be installed;
    # what counts is the one the dnf command runs.
    local label="dnf package cache" root="$DNF4_CACHE_DIR" dir kb=0
    [[ "$(readlink -f -- "$(command -v dnf)")" == */dnf5 ]] && root="$DNF5_CACHE_DIR"
    mole_whitelisted "$label" "$root" && return 0
    for dir in "$root"/*/packages; do
        [[ -d "$dir" && ! -L "$dir" ]] && kb=$((kb + $(mole_path_kb "$dir")))
    done
    ((kb >= 102400)) || return 0
    review_line "${label^} · $(colorize_human_size "$(bytes_to_human_kb "$kb")"), ${GRAY}sudo dnf clean packages${NC}"
}

# Snap keeps the previous revision of each snap (refresh.retain, at least 2)
# so snap revert can roll back; Mole never removes them, it only says how much
# they take and the command, the same choice as keeping two versions in
# paccache. Sizes are the .snap files, which every user can stat.
report_snap_revisions() {
    command -v snap > /dev/null 2>&1 || return 0
    local label="Snap previous revisions"
    mole_whitelisted "$label" "$SNAPD_SNAPS_DIR" && return 0
    local out line name rev notes bytes total=0 apps=0 first=""
    out=$(mole_c timeout 20 snap list --all 2> /dev/null) || return 0
    declare -A seen=()
    while IFS= read -r line; do
        read -r name _ rev _ _ notes <<< "$line"
        [[ "$name" == Name || -z "$rev" ]] && continue
        [[ ",$notes," == *",disabled,"* ]] || continue
        [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ && "$rev" =~ ^x?[0-9]+$ ]] || continue
        bytes=$(stat -c %s -- "$SNAPD_SNAPS_DIR/${name}_${rev}.snap" 2> /dev/null) || continue
        total=$((total + bytes))
        [[ -n "${seen[$name]:-}" ]] || apps=$((apps + 1))
        seen[$name]=1
        [[ -n "$first" ]] || first="$name --revision=$rev"
    done <<< "$out"
    ((total >= 1048576)) || return 0
    review_line "$label · $(colorize_human_size "$(bytes_to_human_kb "$((total / 1024))")"), $(mole_count_label "$apps" app) keep one for snap revert · ${GRAY}sudo snap remove $first${NC}"
}

# Prints the refusal behind an error line, or fails when the line is anything
# else. Only the text after the last ": " counts, since mktemp quotes the path.
_clean_write_refusal() {
    local message="${1##*: }" reason
    # uutils mktemp (Ubuntu 25.10 and later) words it "Permission denied (os
    # error 13) at path ...", while GNU ends the line with the reason itself.
    for reason in "Operation not permitted" "Permission denied" "Read-only file system"; do
        if [[ "$message" == "$reason" || "$1" == *": $reason (os error "* ]]; then
            printf '%s' "$reason"
            return 0
        fi
    done
    return 1
}

# Creates and removes one empty folder in $1. Prints the reason and succeeds only
# when the system refused the write.
_clean_write_check() {
    local output="" path=""
    if ! output=$(LC_ALL=C mktemp -d "$1/.mole-write-check.XXXXXX" 2>&1); then
        _clean_write_refusal "${output##*$'\n'}"
        return
    fi
    path="${output##*$'\n'}"
    if output=$(LC_ALL=C rmdir -- "$path" 2>&1); then
        return 1
    fi
    _clean_write_refusal "${output##*$'\n'}"
}

# A shell that may not write here, such as an agent's sandbox, has every delete
# denied, and a denied delete reads as nothing to clean: the run would end on
# "Cleanup complete" and exit 0 with nothing removed. Only an explicit refusal
# stops the run, and only when every checked folder refuses. Any other failure
# carries on, above all a full disk, which is what people run this for.
refuse_cleanup_without_write_access() {
    [[ "$DRY_RUN" == "true" ]] && return 0
    local target="" reason="" refused_target="" refused_reason=""
    for target in "$HOME/.cache" "$HOME/.local/share"; do
        [[ -d "$target" ]] || continue
        reason=$(_clean_write_check "$target") || return 0
        if [[ -z "$refused_target" ]]; then
            refused_target="$target"
            refused_reason="$reason"
        fi
    done
    [[ -n "$refused_target" ]] || return 0

    printf 'mo clean cannot remove files from this shell: writing to %s was refused (%s).\n' "$(mole_display_path "$refused_target")" "$refused_reason" >&2
    printf 'Nothing was removed.' >&2
    [[ "$refused_reason" == "Read-only file system" ]] || printf ' If this shell runs in a sandbox, run mo clean in your own terminal.' >&2
    printf '\n' >&2
    return 1
}

main() {
    local initial_free
    initial_free=$(get_free_space_kb "$HOME")

    echo -e "${PURPLE_BOLD}Clean Your Linux${NC}"
    echo ""
    if [[ "$DRY_RUN" == "true" ]]; then
        echo -e "${YELLOW}Dry Run Mode${NC}, Preview only, no deletions"
    elif [[ -t 0 ]]; then
        echo -e "${GRAY}${ICON_WARNING} Use --dry-run to preview${NC}"
    fi
    if ! mole_whitelist_load; then
        echo "Cannot read $(mole_display_path "$MOLE_WHITELIST_FILE"); fix or remove it, then run mo clean again." >&2
        exit 1
    fi
    refuse_cleanup_without_write_access || exit 1
    prompt_for_system_clean

    clean_user_rules
    clean_trash
    report_not_cleaned
    clean_system

    local heading size
    local -a details=()
    size=$(bytes_to_human_kb "$TOTAL_KB")
    if [[ "$DRY_RUN" == "true" ]]; then
        heading="Dry run complete - no changes made"
        if ((TOTAL_KB > 0)); then
            details+=("Potential space: $(colorize_human_size "$size") · $(mole_count_label "$TOTAL_ITEMS" item)")
        else
            details+=("No significant reclaimable space detected, system already clean.")
        fi
    else
        heading="Cleanup complete"
        if ((TOTAL_KB > 0)); then
            details+=("Removed: $(colorize_human_size "$size") · $(mole_count_label "$TOTAL_ITEMS" item)")
        else
            details+=("System was already clean; no additional space freed.")
        fi
        local final_free note=""
        final_free=$(get_free_space_kb "$HOME")
        if ((final_free > initial_free)); then
            note=" (+$(bytes_to_human_kb $((final_free - initial_free))))"
        fi
        details+=("Free space: $(bytes_to_human_kb "$final_free")$note")
    fi
    print_summary_block "$heading" "${details[@]}"
    mole_sudo_end
}

# Sourced by the bats tests for its functions; run directly otherwise.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    if [[ "$WHITELIST_MODE" == "true" ]]; then
        source "$SCRIPT_DIR/lib/ui/menu_paginated.sh"
        manage_whitelist
        exit $?
    fi
    main
fi
