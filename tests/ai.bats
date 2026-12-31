#!/usr/bin/env bats

load helpers/common

setup_file() {
	mole_test_setup_project_root
	mole_test_setup_home ai-home

	ORIGINAL_GOCACHE="$(go env GOCACHE 2>/dev/null || true)"
	ORIGINAL_GOPATH="$(go env GOPATH 2>/dev/null || true)"
	ORIGINAL_GOMODCACHE="$(go env GOMODCACHE 2>/dev/null || true)"
	export ORIGINAL_GOCACHE ORIGINAL_GOPATH ORIGINAL_GOMODCACHE

	AI_TEST_BIN=""
	if command -v go > /dev/null 2>&1; then
		AI_TEST_BIN="$(mktemp "${TMPDIR:-/tmp}/ai-go.XXXXXX")"
		GOPATH="${ORIGINAL_GOPATH}" GOMODCACHE="${ORIGINAL_GOMODCACHE}" \
			GOCACHE="${ORIGINAL_GOCACHE}" \
			go build -o "$AI_TEST_BIN" "$PROJECT_ROOT/cmd/ai" 2>/dev/null || AI_TEST_BIN=""
	fi
	export AI_TEST_BIN
}

teardown_file() {
	mole_test_teardown_home
	if [[ -n "${AI_TEST_BIN:-}" ]]; then
		rm -f "$AI_TEST_BIN"
	fi
}

@test "bin/ai.sh exists, is executable, and has valid bash syntax" {
	[ -f "$PROJECT_ROOT/bin/ai.sh" ]
	[ -x "$PROJECT_ROOT/bin/ai.sh" ]
	run bash -n "$PROJECT_ROOT/bin/ai.sh"
	[ "$status" -eq 0 ]
}

@test "mole --help lists the ai subcommand" {
	run env HOME="$HOME" "$PROJECT_ROOT/mole" --help
	[ "$status" -eq 0 ]
	[[ "$output" == *"mo ai"* ]] || return 1
}

@test "completion scripts include ai subcommand across bash, zsh, and fish" {
	run "$PROJECT_ROOT/bin/completion.sh" bash
	[ "$status" -eq 0 ]
	[[ "$output" == *"ai)"* ]] || return 1
	[[ "$output" == *"--quit-locked"* ]] || return 1

	run "$PROJECT_ROOT/bin/completion.sh" zsh
	[ "$status" -eq 0 ]
	[[ "$output" == *"ai)"* ]] || return 1

	run "$PROJECT_ROOT/bin/completion.sh" fish
	[ "$status" -eq 0 ]
	[[ "$output" == *"__fish_seen_subcommand_from ai"* ]] || return 1
}

@test "mo ai scan --json and clean --dry-run protect allowlisted files" {
	if [[ -z "${AI_TEST_BIN:-}" || ! -x "$AI_TEST_BIN" ]]; then
		skip "ai-go helper binary unavailable"
	fi

	local fake_home="$HOME/fixture"
	mkdir -p "$fake_home/.claude/cache"
	printf 'cache-data' > "$fake_home/.claude/cache/blob.tmp"
	printf '{"keep":true}' > "$fake_home/.claude/settings.json"

	run env HOME="$fake_home" MOLE_TEST_NO_AUTH=1 "$AI_TEST_BIN" scan --apps claude --tier 1 --json
	[ "$status" -eq 0 ]
	[[ "$output" == *"blob.tmp"* ]] || return 1
	[[ "$output" != *"settings.json"* ]] || return 1

	run env HOME="$fake_home" MOLE_TEST_NO_AUTH=1 "$AI_TEST_BIN" clean --apps claude --tier 1 --dry-run --json
	[ "$status" -eq 0 ]
	[[ "$output" == *'"dry_run": true'* ]] || return 1
	[ -f "$fake_home/.claude/cache/blob.tmp" ]
	[ -f "$fake_home/.claude/settings.json" ]
}

@test "show_main_menu renders option 6 for AI cleaner and shortcut 6 launches bin/ai.sh" {
	run /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
HOME="$(mktemp -d)"
export HOME MOLE_TEST_MODE=1 MOLE_SKIP_MAIN=1
source "$PROJECT_ROOT/mole"
show_brand_banner() { printf 'banner\n'; }
show_menu_option() { printf '%s:%s\n' "$1" "$2"; }
MAIN_MENU_BANNER=""
MAIN_MENU_UPDATE_MESSAGE=""
MAIN_MENU_SHOW_UPDATE=false
show_main_menu 6 true
EOF
	[ "$status" -eq 0 ]
	[[ "$output" == *"6:AI           Audit and clean local AI tool bloat"* ]] || return 1

	run /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
HOME="$(mktemp -d)"
export HOME MOLE_TEST_MODE=1 MOLE_SKIP_MAIN=1
source "$PROJECT_ROOT/mole"
show_main_menu() { :; }
hide_cursor() { :; }
show_cursor() { :; }
drain_pending_input() { :; }
read_key() { printf 'CHAR:6\n'; }
run_mole_command() { printf 'LAUNCHED:%s\n' "$1"; exit 0; }
interactive_main_menu
EOF
	[ "$status" -eq 0 ]
	[[ "$output" == *"LAUNCHED:"*"/bin/ai.sh"* ]] || return 1
}
