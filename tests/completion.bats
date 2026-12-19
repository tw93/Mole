#!/usr/bin/env bats

load helpers/common

setup_file() {
	void_test_setup_home completion-home

	ORIGINAL_PATH="${PATH:-}"
	export ORIGINAL_PATH

	PATH="$PROJECT_ROOT:$PATH"
	export PATH
}

teardown_file() {
	void_test_teardown_home
	if [[ -n "${ORIGINAL_PATH:-}" ]]; then
		export PATH="$ORIGINAL_PATH"
	fi
}

setup() {
	# Safety: refuse to operate on a real home directory.
	if [[ "$HOME" != "${BATS_TEST_DIRNAME}/tmp-"* ]]; then
		printf 'FATAL: HOME is not a test temp dir: %s\n' "$HOME" >&2
		return 1
	fi
	rm -rf "$HOME/.config"
	rm -rf "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile"
	mkdir -p "$HOME"
}

@test "completion script exists and is executable" {
	[ -f "$PROJECT_ROOT/bin/completion.sh" ]
	[ -x "$PROJECT_ROOT/bin/completion.sh" ]
}

@test "completion script has valid bash syntax" {
	run bash -n "$PROJECT_ROOT/bin/completion.sh"
	[ "$status" -eq 0 ]
}

@test "completion --help shows usage" {
	run "$PROJECT_ROOT/bin/completion.sh" --help
	[ "$status" -eq 0 ]
	[[ "$output" == *"Usage: void completion"* ]] || return 1
	[[ "$output" == *"Auto-install"* ]]
}

@test "completion bash generates valid bash script" {
	run "$PROJECT_ROOT/bin/completion.sh" bash
	[ "$status" -eq 0 ]
	[[ "$output" == *"_void_completions"* ]] || return 1
	[[ "$output" == *"complete -F _void_completions void vo"* ]]
}

@test "completion bash script includes all commands" {
	run "$PROJECT_ROOT/bin/completion.sh" bash
	[ "$status" -eq 0 ]
	[[ "$output" == *"optimize"* ]] || return 1
	[[ "$output" == *"clean"* ]] || return 1
	[[ "$output" == *"uninstall"* ]] || return 1
	[[ "$output" == *"analyze"* ]] || return 1
	[[ "$output" == *"status"* ]] || return 1
	[[ "$output" == *"history"* ]] || return 1
	[[ "$output" == *"purge"* ]] || return 1
	[[ "$output" == *"touchid"* ]] || return 1
	[[ "$output" == *"completion"* ]]
}

@test "completion bash script supports vo command" {
	run "$PROJECT_ROOT/bin/completion.sh" bash
	[ "$status" -eq 0 ]
	[[ "$output" == *"complete -F _void_completions void vo"* ]]
}

@test "completion bash includes current clean, analyze, history, and purge options only" {
	run "$PROJECT_ROOT/bin/completion.sh" bash
	[ "$status" -eq 0 ]
	[[ "$output" == *"--dry-run -n --external --whitelist --debug --help -h"* ]] || return 1
	[[ "$output" == *"--json --help -h"* ]] || return 1
	[[ "$output" == *"--json --limit --help -h"* ]] || return 1
	[[ "$output" == *"--paths --dry-run -n --yes --include-empty --debug --help -h"* ]] || return 1
	[[ "$output" != *"--select"* ]] || return 1
	[[ "$output" != *"--categories"* ]] || return 1
	[[ "$output" != *"--exclude-paths"* ]]
}

@test "completion bash can be loaded in bash" {
	run /bin/bash -c "eval \"\$(\"$PROJECT_ROOT/bin/completion.sh\" bash)\" && complete -p void"
	[ "$status" -eq 0 ]
	[[ "$output" == *"_void_completions"* ]]
}

@test "completion zsh generates valid zsh script" {
	run "$PROJECT_ROOT/bin/completion.sh" zsh
	[ "$status" -eq 0 ]
	[[ "$output" == *"#compdef void vo"* ]] || return 1
	[[ "$output" == *"_void()"* ]]
}

@test "completion zsh includes command descriptions" {
	run "$PROJECT_ROOT/bin/completion.sh" zsh
	[ "$status" -eq 0 ]
	[[ "$output" == *"optimize:Refresh caches and services"* ]] || return 1
	[[ "$output" == *"clean:Free up disk space"* ]] || return 1
	[[ "$output" == *"history:Review cleanup activity"* ]]
}

@test "completion zsh includes current clean, analyze, history, and purge options only" {
	run "$PROJECT_ROOT/bin/completion.sh" zsh
	[ "$status" -eq 0 ]
	[[ "$output" == *"--dry-run"* ]] || return 1
	[[ "$output" == *"--external"* ]] || return 1
	[[ "$output" == *"--whitelist"* ]] || return 1
	[[ "$output" == *"--json"* ]] || return 1
	[[ "$output" == *"--limit"* ]] || return 1
	[[ "$output" == *"--include-empty"* ]] || return 1
	[[ "$output" == *"--yes[Confirm unattended cleanup of eligible artifacts]"* ]] || return 1
	[[ "$output" != *"--select"* ]] || return 1
	[[ "$output" != *"--categories"* ]] || return 1
	[[ "$output" != *"--exclude-paths"* ]]
}

@test "completion fish generates valid fish script" {
	run "$PROJECT_ROOT/bin/completion.sh" fish
	[ "$status" -eq 0 ]
	[[ "$output" == *"complete -f -c void"* ]] || return 1
	[[ "$output" == *"complete -f -c vo"* ]]
}

@test "completion fish includes both void and vo commands" {
	output="$("$PROJECT_ROOT/bin/completion.sh" fish)"
	void_count=$(echo "$output" | grep -c "complete -f -c void")
	mo_count=$(echo "$output" | grep -c "complete -f -c vo")

	[ "$void_count" -gt 0 ]
	[ "$mo_count" -gt 0 ]
}

@test "completion fish includes current clean, analyze, history, and purge options only" {
	run "$PROJECT_ROOT/bin/completion.sh" fish
	[ "$status" -eq 0 ]
	[[ "$output" == *"-l dry-run"* ]] || return 1
	[[ "$output" == *"-l external"* ]] || return 1
	[[ "$output" == *"-l whitelist"* ]] || return 1
	[[ "$output" == *"-l json"* ]] || return 1
	[[ "$output" == *"-l limit"* ]] || return 1
	[[ "$output" == *"-l include-empty"* ]] || return 1
	[[ "$output" != *"-l select"* ]] || return 1
	[[ "$output" != *"-l categories"* ]] || return 1
	[[ "$output" != *"-l exclude-paths"* ]]
}

@test "completion auto-install detects zsh" {
	# shellcheck disable=SC2030,SC2031
	export SHELL=/bin/zsh

	# Simulate auto-install (no interaction)
	run /bin/bash -c "echo 'y' | \"$PROJECT_ROOT/bin/completion.sh\""

	if [[ "$output" == *"Already configured"* ]]; then
		skip "Already configured from previous test"
	fi

	[ -f "$HOME/.zshrc" ] || skip "Auto-install didn't create .zshrc"

	run grep -E "void[[:space:]]+completion" "$HOME/.zshrc"
	[ "$status" -eq 0 ]
}

@test "completion auto-install detects already installed" {
	mkdir -p "$HOME"
	# shellcheck disable=SC2016
	echo 'eval "$(void completion zsh)"' >"$HOME/.zshrc"

	run env SHELL=/bin/zsh "$PROJECT_ROOT/bin/completion.sh"
	[ "$status" -eq 0 ]
	[[ "$output" == *"updated"* ]]
}

@test "completion --dry-run previews changes without writing config" {
	run env SHELL=/bin/zsh "$PROJECT_ROOT/bin/completion.sh" --dry-run
	[ "$status" -eq 0 ]
	[[ "$output" == *"DRY RUN MODE"* ]] || return 1
	[ ! -f "$HOME/.zshrc" ]
}

@test "completion script handles invalid shell argument" {
	run "$PROJECT_ROOT/bin/completion.sh" invalid-shell
	[ "$status" -ne 0 ]
}

@test "completion subcommand supports bash/zsh/fish" {
	run "$PROJECT_ROOT/void" completion bash
	[ "$status" -eq 0 ]
	[[ "$output" == *"_void_completions"* ]] || return 1

	run "$PROJECT_ROOT/void" completion zsh
	[ "$status" -eq 0 ]
	[[ "$output" == *"#compdef void vo"* ]] || return 1

	run "$PROJECT_ROOT/void" completion fish
	[ "$status" -eq 0 ]
	[[ "$output" == *"__fish_void_no_subcommand"* ]]
}

@test "completion fish includes explicit unattended purge consent" {
    run "$PROJECT_ROOT/bin/completion.sh" fish
    [ "$status" -eq 0 ]
    [[ "$output" == *'__fish_seen_subcommand_from purge" -l yes -d "Confirm unattended cleanup of eligible artifacts"'* ]]
}

@test "completion auto-install preserves a symlinked zshrc" {
	mkdir -p "$HOME/dotfiles"
	printf '# user zsh setting\n' >"$HOME/dotfiles/zshrc"
	ln -s "$HOME/dotfiles/zshrc" "$HOME/.zshrc"

	run /bin/bash -c "echo 'y' | SHELL=/bin/zsh \"$PROJECT_ROOT/bin/completion.sh\""
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[ -L "$HOME/.zshrc" ] || return 1
	[ "$(readlink "$HOME/.zshrc")" = "$HOME/dotfiles/zshrc" ] || return 1
	grep -Fq '# user zsh setting' "$HOME/dotfiles/zshrc" || return 1
	grep -Eq '(void|vo)[[:space:]]+completion' "$HOME/dotfiles/zshrc"
}

@test "completion auto-install does not mistake another tool's completion line for Void" {
	printf 'gizmo completion zsh\n' >"$HOME/.zshrc"

	run env SHELL=/bin/zsh "$PROJECT_ROOT/bin/completion.sh" --dry-run
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" != *"Would normalize completion entry"* ]] || return 1
	[ "$(cat "$HOME/.zshrc")" = "gizmo completion zsh" ]
}

@test "completion normalization keeps user lines mentioning Void completion" {
    cat > "$HOME/expected-user-lines" <<'RC'
export NOTE="vo completion zsh"
alias setup='vo completion zsh; echo keep'
if command -v void; then source <(void completion zsh); export KEEP=yes; fi
# Run void completion zsh to inspect the script
RC
    cat "$HOME/expected-user-lines" > "$HOME/.zshrc"
    # shellcheck disable=SC2016 # Assert literal shell configuration, not execution.
    printf '%s\n' '# Void shell completion' 'eval "$(void completion zsh)"' >> "$HOME/.zshrc"
    run env SHELL=/bin/zsh "$PROJECT_ROOT/bin/completion.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    while IFS= read -r line; do
        grep -Fxq "$line" "$HOME/.zshrc" || return 1
    done < "$HOME/expected-user-lines"
    # shellcheck disable=SC2016 # Assert literal shell configuration.
    ! grep -Fxq 'eval "$(void completion zsh)"' "$HOME/.zshrc" || return 1
    # shellcheck disable=SC2016 # Assert literal shell configuration.
    grep -Fxq 'if output="$(void completion zsh 2>/dev/null)"; then eval "$output"; fi' "$HOME/.zshrc" || return 1
}

@test "completion confirmation cancels on closed input (#1837)" {
	run /bin/bash -c "SHELL=/bin/zsh \"$PROJECT_ROOT/bin/completion.sh\" </dev/null"
	[ "$status" -ne 0 ]
	[[ "$output" == *"Cancelled"* ]] || return 1
	[ ! -f "$HOME/.zshrc" ]
}

@test "completion fish confirmation cancels on closed input (#1837)" {
	run /bin/bash -c "SHELL=/bin/fish \"$PROJECT_ROOT/bin/completion.sh\" </dev/null"
	[ "$status" -ne 0 ]
	[[ "$output" == *"Cancelled"* ]] || return 1
	[ ! -f "$HOME/.config/fish/completions/void.fish" ]
	[ ! -f "$HOME/.config/fish/completions/vo.fish" ]
}

@test "completion fish completes shell names only under completion subcommand" {
	run "$PROJECT_ROOT/bin/completion.sh" fish
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }

	local cmd shell_name expected
	for cmd in void vo; do
		for shell_name in bash zsh fish; do
			expected="complete -f -c $cmd -n \"__fish_seen_subcommand_from completion; and not __fish_seen_subcommand_from bash zsh fish\" -a $shell_name -d \"generate $shell_name completion\""
			[[ "$output" == *"$expected"* ]] || return 1
		done
	done

	! grep -qE 'complete .* -n .* -n ' <<< "$output" || return 1
	[[ "$output" != *"__fish_see_subcommand_path"* ]]
}

@test "completion leaves the shell config unchanged when rewriting it fails" {
    cat > "$HOME/expected-zshrc" <<'RC'
export KEEP_FIRST=yes
export KEEP_LAST=yes
# Void shell completion
eval "$(void completion zsh)"
RC
    cp "$HOME/expected-zshrc" "$HOME/.zshrc"
    # A grep that stops after one line and fails, like a copy cut short by a
    # full disk. Every other grep call goes to the real one.
    mkdir -p "$HOME/failing-bin"
    cat > "$HOME/failing-bin/grep" <<'SH'
#!/bin/bash
if [[ "${1:-}" == "-Ev" ]]; then
    /usr/bin/head -n 1 "$3"
    exit 2
fi
exec /usr/bin/grep "$@"
SH
    chmod +x "$HOME/failing-bin/grep"
    run env SHELL=/bin/zsh PATH="$HOME/failing-bin:$PATH" "$PROJECT_ROOT/bin/completion.sh"
    [ "$status" -ne 0 ] || { echo "$output"; return 1; }
    cmp -s "$HOME/expected-zshrc" "$HOME/.zshrc" || { cat "$HOME/.zshrc"; return 1; }
}

@test "completion leaves the shell config unchanged when the temporary file cannot be written" {
    cat > "$HOME/expected-zshrc" <<'RC'
export KEEP_FIRST=yes
# Void shell completion
eval "$(void completion zsh)"
RC
    cp "$HOME/expected-zshrc" "$HOME/.zshrc"
    # The redirect then fails with status 1, the same status as a grep that kept no line.
    mkdir -p "$HOME/readonly-bin"
    cat > "$HOME/readonly-bin/mktemp" <<'SH'
#!/bin/bash
file=$(/usr/bin/mktemp "$@") || exit
[[ "$file" != */.void-completion.* ]] || chmod 400 "$file"
printf '%s\n' "$file"
SH
    chmod +x "$HOME/readonly-bin/mktemp"
    run env SHELL=/bin/zsh PATH="$HOME/readonly-bin:$PATH" "$PROJECT_ROOT/bin/completion.sh"
    [ "$status" -ne 0 ] || { echo "$output"; return 1; }
    cmp -s "$HOME/expected-zshrc" "$HOME/.zshrc" || { cat "$HOME/.zshrc"; return 1; }
}

@test "completion keeps the shell config when noclobber is inherited" {
    # shellcheck disable=SC2016 # Literal shell configuration, not execution.
    printf '%s\n' 'export KEEP_FIRST=yes' 'export KEEP_LAST=yes' '# Void shell completion' 'eval "$(void completion zsh)"' > "$HOME/.zshrc"
    run env SHELL=/bin/zsh SHELLOPTS=noclobber "$PROJECT_ROOT/bin/completion.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -Fxq 'export KEEP_FIRST=yes' "$HOME/.zshrc" || { cat "$HOME/.zshrc"; return 1; }
    grep -Fxq 'export KEEP_LAST=yes' "$HOME/.zshrc" || { cat "$HOME/.zshrc"; return 1; }
    # shellcheck disable=SC2016 # Assert literal shell configuration.
    grep -Fxq 'if output="$(void completion zsh 2>/dev/null)"; then eval "$output"; fi' "$HOME/.zshrc"
}

@test "completion fish updates existing completion files when noclobber is inherited" {
    local fish_dir="$HOME/.config/fish/completions"
    mkdir -p "$fish_dir"
    printf 'stale void completion\n' > "$fish_dir/void.fish"
    printf 'stale vo completion\n' > "$fish_dir/vo.fish"

    run env SHELL=/bin/fish SHELLOPTS=noclobber "$PROJECT_ROOT/bin/completion.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -Fq '# Completions for void' "$fish_dir/void.fish" || { cat "$fish_dir/void.fish"; return 1; }
    grep -Fxq "source $fish_dir/void.fish" "$fish_dir/vo.fish" || { cat "$fish_dir/vo.fish"; return 1; }
}

@test "bash analyze completion suggests literal paths after the terminator" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'INNER'
set -e
cd "$HOME"
mkdir './--json folder'
eval "$("$PROJECT_ROOT/bin/completion.sh" bash)"

COMP_WORDS=(vo analyze --j)
COMP_CWORD=2
_void_completions
[[ ${#COMPREPLY[@]} -eq 1 && "${COMPREPLY[0]}" == "--json" ]] || exit 1

COMP_WORDS=(vo analyse --json -- --j)
COMP_CWORD=4
_void_completions
printf 'completion=<%s>\n' "${COMPREPLY[@]}"
[[ ${#COMPREPLY[@]} -eq 1 && "${COMPREPLY[0]}" == '--json\ folder' ]] || exit 1

COMP_WORDS=(vo history -- --j)
COMP_CWORD=3
_void_completions
[[ ${#COMPREPLY[@]} -eq 0 ]]
INNER
    [ "$status" -eq 0 ]
}

@test "zsh analyze completion suggests literal paths after the terminator" {
    run python3 "$PROJECT_ROOT/tests/zsh_completion_pty.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "completion accepts its shell operand after the terminator and rejects a flag-shaped operand" {
    run "$PROJECT_ROOT/void" completion -- bash
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"_void_completions"* ]] || return 1

    run "$PROJECT_ROOT/void" completion bash -- --dry-run
    [ "$status" -eq 1 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Usage: vo completion"* ]] || return 1
    [[ "$output" != *"_void_completions"* ]]
}
