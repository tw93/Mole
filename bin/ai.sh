#!/bin/bash
# Mole - AI command.
# Runs the Go AI tool cleaner TUI, CLI, and MCP server.
# Uses bundled ai-go binary.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GO_BIN="$SCRIPT_DIR/ai-go"
if [[ -x "$GO_BIN" ]]; then
    exec "$GO_BIN" "$@"
fi

echo "Bundled AI cleaner binary not found. Please reinstall Mole or run mo update to restore it." >&2
exit 1
