#!/bin/bash
# Shared Codex runtime process probes for clean and optimize.

set -euo pipefail

if [[ -n "${MOLE_CODEX_PROCESS_LOADED:-}" ]]; then
    return 0
fi
readonly MOLE_CODEX_PROCESS_LOADED=1

codex_desktop_process_state() {
    command -v pgrep > /dev/null 2>&1 || return 2

    local mode pattern probe_status
    while IFS='|' read -r mode pattern; do
        if pgrep "$mode" "$pattern" > /dev/null 2>&1; then
            return 0
        else
            probe_status=$?
            [[ $probe_status -eq 1 ]] || return 2
        fi
    done << 'EOF'
-x|Codex
-x|ChatGPT
-f|/Codex.app/
-f|/ChatGPT.app/
EOF
    return 1
}

codex_runtime_process_state() {
    local cli_state=0
    local desktop_state=0
    mole_pgrep_any -x "codex" || cli_state=$?
    codex_desktop_process_state || desktop_state=$?

    if [[ $cli_state -eq 0 || $desktop_state -eq 0 ]]; then
        return 0
    fi
    if [[ $cli_state -eq 1 && $desktop_state -eq 1 ]]; then
        return 1
    fi
    return 2
}
