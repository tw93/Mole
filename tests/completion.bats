#!/usr/bin/env bats

load helpers/common

setup_file() {
	mole_test_setup_home completion-home

	ORIGINAL_PATH="${PATH:-}"
	export ORIGINAL_PATH

	PATH="$PROJECT_ROOT:$PATH"
	export PATH
}

teardown_file() {
	mole_test_teardown_home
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
	[[ "$output" == *"Usage: mole completion"* ]] || return 1
	[[ "$output" == *"Auto-install"* ]]
}

@test "completion bash generates valid bash script" {
	run "$PROJECT_ROOT/bin/completion.sh" bash
	[ "$status" -eq 0 ]
	[[ "$output" == *"_mole_completions"* ]] || return 1
	[[ "$output" == *"complete -F _mole_completions mole mo"* ]]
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

@test "completion bash script supports mo command" {
	run "$PROJECT_ROOT/bin/completion.sh" bash
	[ "$status" -eq 0 ]
	[[ "$output" == *"complete -F _mole_completions mole mo"* ]]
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
	run /bin/bash -c "eval \"\$(\"$PROJECT_ROOT/bin/completion.sh\" bash)\" && complete -p mole"
	[ "$status" -eq 0 ]
	[[ "$output" == *"_mole_completions"* ]]
}

@test "completion zsh generates valid zsh script" {
	run "$PROJECT_ROOT/bin/completion.sh" zsh
	[ "$status" -eq 0 ]
	[[ "$output" == *"#compdef mole mo"* ]] || return 1
	[[ "$output" == *"_mole()"* ]]
}

@test "completion zsh registers with no compinit, or with one later in zshrc" {
	run "$PROJECT_ROOT/bin/completion.sh" zsh
	[ "$status" -eq 0 ]
	local rc="$HOME/zsh-rc" compinit_line
	mkdir -p "$rc/site"
	printf '#compdef foo\n' >"$rc/site/_foo"

	for compinit_line in "" "autoload -Uz compinit; compinit" "fpath=($rc/site \$fpath); autoload -Uz compinit; compinit"; do
		printf '%s\n%s\n' "$output" "$compinit_line" >"$rc/.zshrc"
		# An interactive shell runs precmd before each prompt.
		# Without +Z it reads the commands from a controlling terminal, not the pipe.
		# shellcheck disable=SC2016 # zsh expands ${_comps[...]} inside the interactive shell.
		registered=$(printf 'print -r -- "mo=${_comps[mo]} foo=${_comps[foo]}"\n' | ZDOTDIR="$rc" /bin/zsh -d -i +Z 2>&1)
		[[ "$registered" != *"not found"* ]] || return 1
		[[ "$registered" == *"mo=_mole"* ]] || return 1
		[[ "$compinit_line" != fpath* || "$registered" == *"foo=_foo"* ]] || return 1
	done
	rm -rf "$rc"
}

@test "completion zsh offers command names only as the first argument" {
	run env -u ZDOTDIR "$PROJECT_ROOT/bin/completion.sh" zsh
	[ "$status" -eq 0 ]
	printf '%s\n' "$output" >"$HOME/mole-completion.zsh"

	# _describe is where the command names are offered.
	# shellcheck disable=SC2016 # zsh expands $HOME and $words inside the subshell.
	run env -u ZDOTDIR /bin/zsh -f -c '
		compdef() { :; }
		_describe() { print -r -- "offered: $words"; }
		eval "$(<"$HOME/mole-completion.zsh")"
		words=(mo cl) CURRENT=2; _mole
		words=(mo uninstall cl) CURRENT=3; _mole
		words=(mo --debug cl) CURRENT=3; _mole
	'
	rm -f "$HOME/mole-completion.zsh"
	[ "$status" -eq 0 ]
	[ "$output" = $'offered: mo cl\noffered: --debug cl' ]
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
	[[ "$output" == *"complete -f -c mole"* ]] || return 1
	[[ "$output" == *"complete -f -c mo"* ]]
}

@test "completion fish includes both mole and mo commands" {
	output="$("$PROJECT_ROOT/bin/completion.sh" fish)"
	mole_count=$(echo "$output" | grep -c "complete -f -c mole")
	mo_count=$(echo "$output" | grep -c "complete -f -c mo")

	[ "$mole_count" -gt 0 ]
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

	run grep -E "mole[[:space:]]+completion" "$HOME/.zshrc"
	[ "$status" -eq 0 ]
}

@test "completion auto-install detects already installed" {
	mkdir -p "$HOME"
	# shellcheck disable=SC2016
	echo 'eval "$(mole completion zsh)"' >"$HOME/.zshrc"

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
	run "$PROJECT_ROOT/mole" completion bash
	[ "$status" -eq 0 ]
	[[ "$output" == *"_mole_completions"* ]] || return 1

	run "$PROJECT_ROOT/mole" completion zsh
	[ "$status" -eq 0 ]
	[[ "$output" == *"#compdef mole mo"* ]] || return 1

	run "$PROJECT_ROOT/mole" completion fish
	[ "$status" -eq 0 ]
	[[ "$output" == *"__fish_mole_no_subcommand"* ]]
}

@test "completion prints each script without sourcing common.sh" {
    local fake_root="$HOME/no-core-root" shell
    mkdir -p "$fake_root/bin" "$fake_root/lib/core"
    cp "$PROJECT_ROOT/bin/completion.sh" "$fake_root/bin/"
    cp "$PROJECT_ROOT/lib/core/commands.sh" "$fake_root/lib/core/"
    echo 'echo "common.sh was sourced"; exit 99' > "$fake_root/lib/core/common.sh"

    for shell in bash zsh fish; do
        run env MO_DEBUG=0 "$fake_root/bin/completion.sh" "$shell"
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    done

    # --debug still loads it: its notice names the session log.
    run env MO_DEBUG=1 "$fake_root/bin/completion.sh" zsh
    [ "$status" -eq 99 ]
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
	grep -Eq '(mole|mo)[[:space:]]+completion' "$HOME/dotfiles/zshrc"
}

@test "completion auto-install does not mistake another tool's completion line for Mole" {
	printf 'gizmo completion zsh\n' >"$HOME/.zshrc"

	run env SHELL=/bin/zsh "$PROJECT_ROOT/bin/completion.sh" --dry-run
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" != *"Would normalize completion entry"* ]] || return 1
	[ "$(cat "$HOME/.zshrc")" = "gizmo completion zsh" ]
}

@test "completion normalization keeps user lines mentioning Mole completion" {
    cat > "$HOME/expected-user-lines" <<'RC'
export NOTE="mo completion zsh"
alias setup='mo completion zsh; echo keep'
if command -v mole; then source <(mole completion zsh); export KEEP=yes; fi
# Run mole completion zsh to inspect the script
RC
    cat "$HOME/expected-user-lines" > "$HOME/.zshrc"
    # shellcheck disable=SC2016 # Assert literal shell configuration, not execution.
    printf '%s\n' '# Mole shell completion' 'eval "$(mole completion zsh)"' >> "$HOME/.zshrc"
    run env SHELL=/bin/zsh "$PROJECT_ROOT/bin/completion.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    while IFS= read -r line; do
        grep -Fxq "$line" "$HOME/.zshrc" || return 1
    done < "$HOME/expected-user-lines"
    # shellcheck disable=SC2016 # Assert literal shell configuration.
    ! grep -Fxq 'eval "$(mole completion zsh)"' "$HOME/.zshrc" || return 1
    # shellcheck disable=SC2016 # Assert literal shell configuration.
    grep -Fxq 'if output="$(mole completion zsh 2>/dev/null)"; then eval "$output"; fi' "$HOME/.zshrc" || return 1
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
	[ ! -f "$HOME/.config/fish/completions/mole.fish" ]
	[ ! -f "$HOME/.config/fish/completions/mo.fish" ]
}

@test "completion fish completes shell names only under completion subcommand" {
	run "$PROJECT_ROOT/bin/completion.sh" fish
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }

	local cmd shell_name expected
	for cmd in mole mo; do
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
# Mole shell completion
eval "$(mole completion zsh)"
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
# Mole shell completion
eval "$(mole completion zsh)"
RC
    cp "$HOME/expected-zshrc" "$HOME/.zshrc"
    # The redirect then fails with status 1, the same status as a grep that kept no line.
    mkdir -p "$HOME/readonly-bin"
    cat > "$HOME/readonly-bin/mktemp" <<'SH'
#!/bin/bash
file=$(/usr/bin/mktemp "$@") || exit
[[ "$file" != */.mole-completion.* ]] || chmod 400 "$file"
printf '%s\n' "$file"
SH
    chmod +x "$HOME/readonly-bin/mktemp"
    run env SHELL=/bin/zsh PATH="$HOME/readonly-bin:$PATH" "$PROJECT_ROOT/bin/completion.sh"
    [ "$status" -ne 0 ] || { echo "$output"; return 1; }
    cmp -s "$HOME/expected-zshrc" "$HOME/.zshrc" || { cat "$HOME/.zshrc"; return 1; }
}

@test "completion keeps the shell config when noclobber is inherited" {
    # shellcheck disable=SC2016 # Literal shell configuration, not execution.
    printf '%s\n' 'export KEEP_FIRST=yes' 'export KEEP_LAST=yes' '# Mole shell completion' 'eval "$(mole completion zsh)"' > "$HOME/.zshrc"
    run env SHELL=/bin/zsh SHELLOPTS=noclobber "$PROJECT_ROOT/bin/completion.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -Fxq 'export KEEP_FIRST=yes' "$HOME/.zshrc" || { cat "$HOME/.zshrc"; return 1; }
    grep -Fxq 'export KEEP_LAST=yes' "$HOME/.zshrc" || { cat "$HOME/.zshrc"; return 1; }
    # shellcheck disable=SC2016 # Assert literal shell configuration.
    grep -Fxq 'if output="$(mole completion zsh 2>/dev/null)"; then eval "$output"; fi' "$HOME/.zshrc"
}

@test "completion fish updates existing completion files when noclobber is inherited" {
    local fish_dir="$HOME/.config/fish/completions"
    mkdir -p "$fish_dir"
    printf 'stale mole completion\n' > "$fish_dir/mole.fish"
    printf 'stale mo completion\n' > "$fish_dir/mo.fish"

    run env SHELL=/bin/fish SHELLOPTS=noclobber "$PROJECT_ROOT/bin/completion.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -Fq '# Completions for mole' "$fish_dir/mole.fish" || { cat "$fish_dir/mole.fish"; return 1; }
    grep -Fxq "source $fish_dir/mole.fish" "$fish_dir/mo.fish" || { cat "$fish_dir/mo.fish"; return 1; }
}

@test "completion fish quotes the sourced path as one literal fish word" {
    # shellcheck disable=SC2016 # Literal folder name, not an expansion.
    local odd_home="$HOME"'/odd $(touch pwned) it'"'"'s \\ home'
    mkdir -p "$odd_home"
    run env HOME="$odd_home" SHELL=/bin/fish "$PROJECT_ROOT/bin/completion.sh" <<< ""
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    # Inside fish single quotes only a backslash and a single quote are escaped.
    # shellcheck disable=SC1003,SC2016 # Same literal.
    local expected="source '$HOME"'/odd $(touch pwned) it\'"'"'s \\\\ home/.config/fish/completions/mole.fish'"'"
    grep -Fxq -- "$expected" "$odd_home/.config/fish/completions/mo.fish" ||
        { echo "want $expected"; cat "$odd_home/.config/fish/completions/mo.fish"; return 1; }
}

@test "bash analyze completion suggests literal paths after the terminator" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'INNER'
set -e
cd "$HOME"
mkdir './--json folder'
eval "$("$PROJECT_ROOT/bin/completion.sh" bash)"

COMP_WORDS=(mo analyze --j)
COMP_CWORD=2
_mole_completions
[[ ${#COMPREPLY[@]} -eq 1 && "${COMPREPLY[0]}" == "--json" ]] || exit 1

COMP_WORDS=(mo analyse --json -- --j)
COMP_CWORD=4
_mole_completions
printf 'completion=<%s>\n' "${COMPREPLY[@]}"
[[ ${#COMPREPLY[@]} -eq 1 && "${COMPREPLY[0]}" == '--json\ folder' ]] || exit 1

COMP_WORDS=(mo history -- --j)
COMP_CWORD=3
_mole_completions
[[ ${#COMPREPLY[@]} -eq 0 ]]
INNER
    [ "$status" -eq 0 ]
}

@test "bash completion offers a path with spaces or shell characters as one word" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" \
        /bin/bash --noprofile --norc << 'INNER'
set -e
mkdir -p "$HOME/paths/Samsung T7" "$HOME/paths/it's \$5 (old)" "$HOME/paths/下载"
cd "$HOME/paths"
eval "$("$PROJECT_ROOT/bin/completion.sh" bash)"

# expect <candidate> <words...>: Tab on the last word offers only <candidate>.
expect() {
    local want="$1"
    shift
    COMP_WORDS=("$@")
    COMP_CWORD=$(($# - 1))
    COMPREPLY=()
    _mole_completions
    [[ ${#COMPREPLY[@]} -eq 1 && "${COMPREPLY[0]}" == "$want" ]] && return 0
    printf '%s: want <%s>, got' "$*" "$want"
    printf ' <%s>' "${COMPREPLY[@]}"
    exit 1
}

expect 'Samsung\ T7' mo clean --external Sam
expect 'Samsung\ T7' mo analyze Sam
expect "it\\'s\\ \\\$5\\ \\(old\\)" mo analyze it

# A home reference and a non-ASCII name stay as typed, and an open quote
# already keeps the name in one word.
expect '~/paths/Samsung\ T7' mo analyze '~/paths/Sam'
expect '下载' mo analyze 下
expect 'Samsung T7' mo clean --external '"Sam'
INNER
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "zsh completion offers options and literal paths on the first Tab" {
    run python3 "$PROJECT_ROOT/tests/zsh_completion_pty.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "completion accepts its shell operand after the terminator and rejects a flag-shaped operand" {
    run "$PROJECT_ROOT/mole" completion -- bash
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"_mole_completions"* ]] || return 1

    run "$PROJECT_ROOT/mole" completion bash -- --dry-run
    [ "$status" -eq 1 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Usage: mo completion"* ]] || return 1
    [[ "$output" != *"_mole_completions"* ]]
}
