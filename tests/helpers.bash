# Shared setup for the bats suites. Each test gets its own HOME; the code under
# test runs in a child bash (it sets -euo pipefail, which must not leak into
# bats itself).

REPO="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"

setup() {
    TEST_ROOT="$(mktemp -d "${BATS_TMPDIR:-/tmp}/mole-test.XXXXXX")"
    export HOME="$TEST_ROOT/home"
    mkdir -p "$HOME" "$TEST_ROOT/bin"
    unset XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME
    export PATH="$TEST_ROOT/bin:$PATH"
    export MOLE_TEST_REPO="$REPO"
}

teardown() {
    # hide_host_command's folders live in TEST_ROOT, removed below.
    [[ -n "${MOLE_TEST_ORIG_PATH:-}" ]] && export PATH="$MOLE_TEST_ORIG_PATH"
    [[ -n "${OWNER_PID:-}" ]] && kill "$OWNER_PID" 2> /dev/null || true
    chmod -R u+w "$TEST_ROOT" 2> /dev/null || true
    rm -rf -- "$TEST_ROOT"
}

# Run bash code with Mole's libraries loaded. $1 is one of: core, clean, uninstall, optimize.
mole_run() {
    local what="$1" code="$2" prelude
    case "$what" in
        core) prelude='SCRIPT_DIR="$MOLE_TEST_REPO"; source "$MOLE_TEST_REPO/lib/core/common.sh"' ;;
        clean) prelude='SCRIPT_DIR="$MOLE_TEST_REPO"; source "$MOLE_TEST_REPO/bin/clean.sh"' ;;
        uninstall) prelude='SCRIPT_DIR="$MOLE_TEST_REPO"; source "$MOLE_TEST_REPO/bin/uninstall.sh"' ;;
        optimize) prelude='SCRIPT_DIR="$MOLE_TEST_REPO"; source "$MOLE_TEST_REPO/lib/core/common.sh"; source "$MOLE_TEST_REPO/lib/uninstall/inventory.sh"; source "$MOLE_TEST_REPO/lib/optimize/tasks.sh"' ;;
    esac
    run bash -c "$prelude
$code"
}

# A stand-in for an external command, first on PATH.
fake_command() {
    local name="$1" body="$2"
    printf '#!/bin/bash\n%s\n' "$body" > "$TEST_ROOT/bin/$name"
    chmod +x "$TEST_ROOT/bin/$name"
}

# Paths ending in /$1 sit on another device, for stat and for find's %D.
fake_other_device() {
    local name="$1" real_stat real_find
    real_stat="$(command -v stat)"
    real_find="$(command -v find)"
    fake_command stat 'if [[ "${!#}" == */'"$name"' ]]; then echo 98; echo 99; else exec '"$real_stat"' "$@"; fi'
    fake_command find "set -o pipefail; $real_find"' "$@" | sed -z "s|^[0-9][0-9]* \\(.*/'"$name"'\\)\$|99 \\1|"'
}

# A fake /proc entry under $1 for code that reads _MOLE_PROC_ROOT:
# fake_proc <root> <pid> <uid> <comm> <exe or -> [argv...]
fake_proc() {
    local root="$1" pid="$2" uid="$3" comm="$4" exe="$5"
    shift 5
    mkdir -p "$root/self" "$root/$pid"
    printf 'Name:\t%s\nUid:\t%s\t%s\t%s\t%s\n' "$comm" "$uid" "$uid" "$uid" "$uid" > "$root/$pid/status"
    printf '%s\n' "$comm" > "$root/$pid/comm"
    [[ "$exe" != - ]] && ln -s "$exe" "$root/$pid/exe"
    if [[ $# -gt 0 ]]; then printf '%s\0' "$@" > "$root/$pid/cmdline"; else : > "$root/$pid/cmdline"; fi
}

# Copies a sleep that still runs under another name to $1, for tests that need
# a process with a given name. uutils coreutils (Ubuntu 25.10 and later) is one
# multi-call binary that picks the tool from argv[0], so a copy named after an
# app refuses to start ("unknown program"); Ubuntu ships GNU's as gnusleep.
copy_sleep() {
    local dest="$1" cand
    for cand in gnusleep sleep; do
        cand="$(command -v "$cand")" || continue
        cp -- "$cand" "$dest" && "$dest" 0 2> /dev/null && return 0
    done
    rm -f -- "$dest"
    skip "no sleep binary runs under another name (uutils without gnusleep)"
}

# Hides the host's own copy of a command, for tests that need it absent: each
# PATH folder holding it is replaced by a folder of links to everything else.
# teardown puts the original PATH back before it removes those folders.
hide_host_command() {
    local name="$1" dir shadow new="" n=0
    local -a dirs=()
    export MOLE_TEST_ORIG_PATH="${MOLE_TEST_ORIG_PATH:-$PATH}"
    IFS=: read -ra dirs <<< "$PATH"
    for dir in "${dirs[@]}"; do
        if [[ -n "$dir" && "$dir" != "$TEST_ROOT/bin" && -e "$dir/$name" ]]; then
            n=$((n + 1))
            shadow="$TEST_ROOT/path-without-$name.$n"
            mkdir -p "$shadow"
            ln -s "$dir"/* "$shadow/" 2> /dev/null || true
            rm -f -- "$shadow/$name"
            dir="$shadow"
        fi
        new+="${new:+:}$dir"
    done
    export PATH="$new"
    ! command -v "$name" > /dev/null 2>&1
}

# An OSTree system for code that reads MOLE_OSTREE_BOOTED ($TEST_ROOT/ostree-booted)
# and asks rpm-ostree, in the JSON layout rpm-ostree 2026.3 printed on Fedora
# CoreOS 45. fake_ostree <transaction> <deployment>...: the transaction is null or
# a word; a deployment is "<booted> <checksum letter> <layered> <requested>",
# names separated by commas or -, the first one starting at the next boot.
# `db list <commit> <pkg>` answers from $TEST_ROOT/image.<letter>, one name a line.
fake_ostree() {
    local transaction="$1" d booted letter layered wanted n=0 key names name sep
    shift
    [[ "$transaction" == null ]] || transaction='[ "'"$transaction"'" ]'
    : > "$TEST_ROOT/ostree-booted"
    {
        printf '{\n  "deployments" : [\n'
        for d in "$@"; do
            read -r booted letter layered wanted <<< "$d"
            n=$((n + 1))
            printf '    {\n      "unlocked" : "none",\n'
            for key in packages:$layered requested-packages:$wanted; do
                names="${key#*:}"
                if [[ "$names" == - ]]; then
                    printf '      "%s" : [],\n' "${key%%:*}"
                    continue
                fi
                printf '      "%s" : [\n' "${key%%:*}"
                sep=""
                for name in ${names//,/ }; do printf '%b        "%s"' "$sep" "$name"; sep=',\n'; done
                printf '\n      ],\n'
            done
            printf '      "requested-local-packages" : [],\n      "base-commit-meta" : {\n        "version" : "0.0"\n      },\n'
            printf '      "base-checksum" : "%064d",\n      "checksum" : "%s",\n      "version" : "45.%s",\n      "booted" : %s\n    }%s\n' \
                0 "$(printf "%064d" 0 | tr 0 "$letter")" "$letter" "$booted" "$([[ $n -lt $# ]] && echo ,)"
        done
        printf '  ],\n  "transaction" : %s,\n  "cached-update" : null\n}\n' "$transaction"
    } > "$TEST_ROOT/ostree.json"
    fake_command rpm-ostree 'echo "$*" >> "'"$TEST_ROOT"'/ostree.log"
        case "$1" in
            status) cat "'"$TEST_ROOT"'/ostree.json" ;;
            db) echo "ostree commit: $3"; grep -x -- "$4" "'"$TEST_ROOT"'/image.${3:0:1}" 2> /dev/null | sed "s/^/ /; s/$/-1.0-1.fc45.x86_64/" ;;
            uninstall) [[ "$2" == -- ]] && { echo "error: At least one PACKAGE must be specified" >&2; exit 1; }; [[ -e "'"$TEST_ROOT"'/ostree-next.json" ]] && cp "'"$TEST_ROOT"'/ostree-next.json" "'"$TEST_ROOT"'/ostree.json" ;;
        esac
        exit 0'
}

# Code that asks mole_dnf_system sees Fedora, not the host: prepend to the code
# of a mole_run.
fedora_host() {
    printf 'NAME="Fedora Linux"\nID=fedora\n' > "$TEST_ROOT/os-release"
    printf 'MOLE_OS_RELEASE="%s"; MOLE_OSTREE_BOOTED="%s"; ' "$TEST_ROOT/os-release" "$TEST_ROOT/ostree-booted"
}

# Leaves a socket that stands in for snapd's at $TEST_ROOT/snapd.sock.
fake_snapd_socket() {
    command -v python3 > /dev/null 2>&1 || skip "python3 not available"
    python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$TEST_ROOT/snapd.sock"
}
