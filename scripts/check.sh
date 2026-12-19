#!/bin/bash
# Code quality checks for Void's engine, installer and helper scripts.
#   ./scripts/check.sh [--format|--no-format]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

MODE="all"

usage() {
    cat << 'EOF'
Usage: ./scripts/check.sh [--format|--no-format]

Options:
  --format     Apply shell and Go formatting, then run the checks
  --no-format  Skip formatting and run checks only
  --help       Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --format) MODE="format" ;;
        --no-format) MODE="check" ;;
        --help | -h)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage
            exit 1
            ;;
    esac
    shift
done

cd "$PROJECT_ROOT"

if [[ -n "${NO_COLOR:-}" ]]; then
    RED='' GREEN='' YELLOW='' BLUE='' NC=''
else
    RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' BLUE='\033[0;34m' NC='\033[0m'
fi

echo -e "${BLUE}=== Void Check, ${MODE} ===${NC}\n"

SHELL_FILES=$(find . -type f \( -name "*.sh" -o -name "void" -o -name "vo" \) \
    -not -path "./.git/*" \
    -not -path "./.build/*" \
    -not -path "./Void.app/*" \
    -not -path "./tests/tmp-*/*" \
    -not -path "*/.*" 2> /dev/null)

run_format() {
    echo -e "${YELLOW}1. Formatting shell and Go sources...${NC}"
    if command -v shfmt > /dev/null 2>&1; then
        echo "$SHELL_FILES" | xargs shfmt -i 4 -ci -sr -w
    else
        echo -e "${YELLOW}shfmt not installed, skipping shell formatting${NC}"
    fi
    if command -v go > /dev/null 2>&1; then
        gofmt -w ./cmd ./internal
    else
        echo -e "${YELLOW}go not installed, skipping Go formatting${NC}"
    fi
}

if [[ "$MODE" == "format" ]]; then
    run_format
    echo -e "${GREEN}=== Format Completed ===${NC}"
    exit 0
fi

if [[ "$MODE" == "all" ]]; then
    run_format
fi

echo -e "${YELLOW}2. Checking shell syntax...${NC}"
while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    bash -n "$file"
done <<< "$SHELL_FILES"
echo -e "${GREEN}Shell syntax passed${NC}\n"

echo -e "${YELLOW}3. Running ShellCheck...${NC}"
if command -v shellcheck > /dev/null 2>&1; then
    shellcheck void vo install.sh bin/*.sh lib/*/*.sh scripts/*.sh
    echo -e "${GREEN}ShellCheck passed${NC}\n"
else
    echo -e "${YELLOW}shellcheck not installed, skipping${NC}\n"
fi

echo -e "${YELLOW}4. Running Go checks...${NC}"
if command -v go > /dev/null 2>&1; then
    if [[ "$(go env GOOS)" == "darwin" ]]; then
        go vet ./...
    else
        # The analyzer package is macOS-only, so vet it for darwin from other
        # hosts. That still type-checks its tests.
        echo "Host is not macOS; vetting the darwin/arm64 target"
        GOOS=darwin GOARCH=arm64 go vet ./...
    fi
    echo -e "${GREEN}Go vet passed${NC}\n"
else
    echo -e "${YELLOW}go not installed, skipping Go checks${NC}\n"
fi

echo -e "${GREEN}=== Checks Completed ===${NC}"
