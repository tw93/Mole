#!/usr/bin/env bash
# shellcheck shell=bash
# Shared setup and PTY helper for tests/purge.bats and tests/purge_extended.bats.

purge_test_setup_case() {
	# Safety: refuse to operate on a real home directory.
	if [[ "$HOME" != "${BATS_TEST_DIRNAME}/tmp-"* ]]; then
		printf 'FATAL: HOME is not a test temp dir: %s\n' "$HOME" >&2
		return 1
	fi
	mkdir -p "$HOME/www"
	mkdir -p "$HOME/dev"
	mkdir -p "$HOME/.cache/mole"

	rm -rf "${HOME:?}/www"/* "${HOME:?}/dev"/* # SAFE: confined to verified tests/tmp-* HOME
	rm -rf "${HOME:?}/Library/CloudStorage" "${HOME:?}/Library/Mobile Documents" # SAFE: confined to verified tests/tmp-* HOME
}

# Run a bash script file under a pseudo-terminal so that [[ -t 0 ]] is true
# inside the script. Required to exercise the interactive branch of
# clean_project_artifacts, which only calls select_purge_categories when
# stdin is a tty.
_run_in_pty() {
	local script_file="$1"
	# A socket-backed runner stdin makes macOS script(1) fail before the child starts.
	script -q /dev/null /bin/bash --noprofile --norc "$script_file" < /dev/null 2>/dev/null
}
