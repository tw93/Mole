#!/bin/bash
# Mole CLI (Linux) - who may run Mole.
# A desktop user always may. root may only as root itself, on a server where
# root is the account (HOME is /root, not reached through sudo), and then clean
# and purge stay inside /root. `sudo mo` is refused: it would act on a user's
# files with root's rights. install.sh carries the same check, since it runs
# before this file exists on the machine; tests/root.bats compares the two.

set -euo pipefail

# Plain `su` keeps the user's exported folders, which would send root's own
# writes, and what `mo remove` deletes, into that user's home. Dropped before
# base.sh reads them, for the tools Mole starts too.
if [[ "$EUID" -eq 0 ]]; then
    unset XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_RUNTIME_DIR TMPDIR
fi

# 0 when this is root signed in as itself. The variables are what sudo, doas
# and pkexec leave behind; /root must be a real folder only root can change.
mole_root_login() {
    [[ "$EUID" -eq 0 && "${HOME:-}" == /root ]] || return 1
    [[ "${SUDO_UID:-0}" == 0 && "${PKEXEC_UID:-0}" == 0 && "${DOAS_USER:-root}" == root ]] || return 1
    [[ -d /root && ! -L /root && -O /root ]] || return 1
    local mode
    mode=$(stat -c %a /root 2> /dev/null) || return 1
    [[ "$mode" =~ ^[0-7]+$ ]] && ((!(8#$mode & 8#22)))
}

# For every command that also works for root in /root.
mole_check_user() {
    [[ "$EUID" -ne 0 ]] && return 0
    mole_root_login && return 0
    printf '%s\n' 'Run Mole without sudo; it asks for sudo itself when a step needs it.' \
        "On a server where you work as root, sign in as root; Mole then cleans only /root." >&2
    exit 1
}

# For commands about a desktop user's apps and settings.
mole_refuse_root() {
    [[ "$EUID" -ne 0 ]] && return 0
    mole_check_user
    printf '%s\n' "mo $1 is for a desktop user's apps. As root, use mo clean, purge, analyze or status." >&2
    exit 1
}
