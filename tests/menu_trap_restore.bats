#!/usr/bin/env bats

load helpers/common

# The paginated/simple selectors override EXIT/INT/TERM while they run.
# They must restore the caller's traps on exit, or an outer handler (e.g.
# bin/uninstall.sh's session-end operation-log writer) is silently dropped.

setup_file() {
    mole_test_setup_project_root
}

@test "paginated_multi_select preserves the caller's EXIT trap" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"

# Neutralize terminal control so the menu runs headless.
enter_alt_screen() { :; }
leave_alt_screen() { :; }
stty() { :; }
tput() { :; }
clear() { :; }
printf_at() { :; }
export MOLE_MANAGED_ALT_SCREEN=1
export MOLE_READ_KEY_FORCE_CHAR=1

# Arm an outer EXIT trap exactly like bin/uninstall.sh does.
trap 'echo OUTER_EXIT_MARKER' EXIT

# A single ENTER confirms the current (empty) selection.
# Feed input via redirection, NOT a pipe: a pipe would run the menu in a
# subshell and hide its trap manipulation from this shell.
paginated_multi_select "Pick" "alpha" "beta" < <(printf '\n') > /dev/null 2>&1 || true

# The caller's EXIT trap must still be armed after the menu returns.
current_exit_trap=$(trap -p EXIT)
[[ "$current_exit_trap" == *OUTER_EXIT_MARKER* ]] || { echo "OUTER EXIT TRAP LOST: $current_exit_trap"; exit 1; }
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # The outer trap should also actually fire when the shell exits.
    [[ "$output" == *OUTER_EXIT_MARKER* ]] || return 1
}

@test "paginated_multi_select restores a caller that had no EXIT trap" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"

enter_alt_screen() { :; }
leave_alt_screen() { :; }
stty() { :; }
tput() { :; }
export MOLE_MANAGED_ALT_SCREEN=1
export MOLE_READ_KEY_FORCE_CHAR=1

# Feed input via redirection, NOT a pipe: a pipe would run the menu in a
# subshell and hide its trap manipulation from this shell.
paginated_multi_select "Pick" "alpha" "beta" < <(printf '\n') > /dev/null 2>&1 || true

# No caller EXIT trap existed; the menu's own cleanup trap must be gone,
# not left dangling.
current_exit_trap=$(trap -p EXIT)
[[ -z "$current_exit_trap" ]] || { echo "STRAY EXIT TRAP: $current_exit_trap"; exit 1; }
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "paginated_multi_select does not replace the caller cleanup function" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"

enter_alt_screen() { :; }
leave_alt_screen() { :; }
stty() { :; }
tput() { :; }
export MOLE_MANAGED_ALT_SCREEN=1

cleanup() { echo OUTER_CLEANUP_MARKER; }
trap cleanup EXIT
original_cleanup=$(declare -f cleanup)

paginated_multi_select "Pick" "alpha" "beta" < <(printf 'q') > /dev/null 2>&1 || true

current_cleanup=$(declare -f cleanup)
[[ "$current_cleanup" == "$original_cleanup" ]] || {
    printf 'caller cleanup function was replaced:\n%s\n' "$current_cleanup" >&2
    exit 1
}
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *OUTER_CLEANUP_MARKER* ]] || return 1
}

@test "simple paginated_multi_select keeps the caller's cleanup and interrupt handlers" {
    # lib/ui/menu_simple.sh backs `mo clean --whitelist`, where bin/clean.sh
    # has already armed `trap 'cleanup EXIT $?' EXIT` with its own cleanup().
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_simple.sh"

enter_alt_screen() { :; }
leave_alt_screen() { :; }
stty() { :; }
tput() { :; }
export MOLE_MANAGED_ALT_SCREEN=1

cleanup() { echo "OUTER_CLEANUP_MARKER $1"; }
handle_interrupt() { echo OUTER_INTERRUPT_MARKER; }
trap 'cleanup EXIT' EXIT
trap handle_interrupt INT TERM
original_cleanup=$(declare -f cleanup)
original_interrupt=$(declare -f handle_interrupt)

paginated_multi_select "Pick" "alpha" "beta" < <(printf 'q') > /dev/null 2>&1 || true

current_cleanup=$(declare -f cleanup)
[[ "$current_cleanup" == "$original_cleanup" ]] || {
    printf 'caller cleanup function was replaced:\n%s\n' "$current_cleanup" >&2
    exit 1
}
current_interrupt=$(declare -f handle_interrupt)
[[ "$current_interrupt" == "$original_interrupt" ]] || {
    printf 'caller handle_interrupt function was replaced:\n%s\n' "$current_interrupt" >&2
    exit 1
}
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"OUTER_CLEANUP_MARKER EXIT"* ]] || return 1
}

@test "simple menu fits a header that spans several rows" {
    # The whitelist title has two lines and the second one wraps at 80 columns.
    # Drawn as one row, the frame was taller than the screen and every key
    # scrolled the title away.
    run env PROJECT_ROOT="$PROJECT_ROOT" python3 <<'PY'
import os
import re
import subprocess

script = r'''
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_simple.sh"
enter_alt_screen() { :; }
leave_alt_screen() { :; }
stty() { :; }
tput() { if [[ "$1" == cols ]]; then echo "$SIZE_COLS"; else echo 24; fi; }
read_key() { echo QUIT; }
items=()
for ((i=0; i<40; i++)); do items+=("Item $i"); done
paginated_multi_select "$TITLE" "${items[@]}" || true
'''
edit = '\x1b[0;2mEdit: ~/.config/mole/whitelist, any path added there is protected too\x1b[0m'
titles = {'one': 'Pick', 'two': 'Whitelist Manager\n' + edit}
# Header rows and items shown on a 24-row screen.
expected = {('one', 80): (1, 18), ('two', 100): (2, 18), ('two', 80): (3, 17), ('two', 40): (4, 16)}
for (title, cols), (header, shown) in expected.items():
    env = dict(os.environ, TITLE=titles[title], SIZE_COLS=str(cols))
    result = subprocess.run(['/bin/bash', '--noprofile', '--norc', '-c', script], env=env,
                            stdin=subprocess.DEVNULL, capture_output=True, check=True)
    # Bytes, since text mode would read each \r as a line end.
    lines = re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]|\r', '', result.stderr.decode()).split('\n')
    rows = [max(1, -(-len(line) // cols)) for line in lines]
    first_item = next(i for i, line in enumerate(lines) if 'Item 0' in line)
    assert sum(rows[:first_item]) == header + 1, (title, cols, lines[:first_item])
    assert sum('Item ' in line for line in lines) == shown, (title, cols, lines)
    assert sum(rows) <= 24, (title, cols, sum(rows))
PY
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "footer never drops the Space Select hint before secondary controls (#1382)" {
	run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

# The footer is the only place that teaches multi-select. Dropping it on a
# narrow terminal made `mo uninstall` read as single-select (#1382), so every
# control-footer variant except the filter-mode one must keep it.
awk '
    /^[[:space:]]*#/ { next }
    /_segs=\(|_segs_simple=\(/ {
        seen++
        if ($0 !~ /\$space_select/) { bad++; print "missing space_select: " $0 }
    }
    END { exit (!seen || bad) }
' "$PROJECT_ROOT/lib/ui/menu_paginated.sh" || exit 1
echo ok
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"ok"* ]]
}

@test "paginated_multi_select search keeps pasted and fast-typed terms" {
    command -v python3 > /dev/null 2>&1 || skip "python3 not available"
    run python3 "$PROJECT_ROOT/tests/menu_search_pty.py"
    [ "$status" -eq 0 ]
}

@test "menu controls hide secondary hints before wrapping and reserve their actual rows" {
    run env PROJECT_ROOT="$PROJECT_ROOT" python3 <<'PY'
import os
import re
import subprocess

browse_cols = (35, 36, 37, 39, 40, 46, 47, 48, 53, 54, 55, 56, 57, 59, 60, 67, 68, 69, 79, 80, 81, 82, 83, 84, 120)
browse_modes = (('size', 'false'), ('name', 'false'), ('size', 'true'))
search_cols = (23, 24, 34, 35, 36, 39, 40, 49, 50, 51, 54, 80)

# Source common.sh and menu_paginated.sh once and run every layout inside an
# isolated subshell instead of spawning 87 separate bash+source startups.
script = r'''
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
enter_alt_screen() { :; }
leave_alt_screen() { :; }
stty() { :; }
tput() { if [[ "$1" == cols ]]; then echo "$COLUMNS"; else echo "$LINES"; fi; }
read_key() { echo QUIT; }
# Keep the trace out of the rendered controls, even inside command substitutions.
exec 3>&1
awk() { printf '%s\n' "${FUNCNAME[*]}" >&3; command awk "$@"; }
items=()
for ((i=0; i<40; i++)); do items+=("App $i"); done
MOLE_MENU_META_SIZEKB=1
LINES=12
while IFS=$'\t' read -r kind cols mode select_all; do
    printf '===CASE:%s:%s:%s:%s===\n' "$kind" "$cols" "$mode" "$select_all" >&2
    (
        export COLUMNS="$cols" LINES=12 LC_ALL=C
        if [[ "$kind" == browse ]]; then
            export MOLE_MENU_SORT_MODE="$mode" _MOLE_MENU_SELECT_ALL="$select_all"
            unset MOLE_READ_KEY_FORCE_CHAR
        else
            export MOLE_READ_KEY_FORCE_CHAR=1
            unset MOLE_MENU_SORT_MODE _MOLE_MENU_SELECT_ALL
        fi
        paginated_multi_select Pick "${items[@]}" || true
    ) < /dev/null
done
'''
case_lines = []
for columns in browse_cols:
    for mode, select_all in browse_modes:
        case_lines.append(f'browse\t{columns}\t{mode}\t{select_all}')
for columns in search_cols:
    case_lines.append(f'search\t{columns}\t-\t-')

# Exercise the color codes even when running this file directly without a TTY.
env = dict(os.environ, LC_ALL='C', MOLE_TEST_NO_AUTH='1', NO_COLOR='')
result = subprocess.run(['/bin/bash', '--noprofile', '--norc', '-c', script],
                        input='\n'.join(case_lines) + '\n',
                        env=env, capture_output=True, text=True, check=True)
assert 'render_controls' not in result.stdout, 'footer width measurement spawned awk'
ansi = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
chunks = re.split(r'===CASE:(browse|search):(\d+):([^:]+):([^=]+)===\n', result.stderr)
cases = 0
for idx in range(1, len(chunks), 5):
    kind, cols_s, mode, select_all, stderr = chunks[idx:idx + 5]
    columns = int(cols_s)
    if kind == 'browse':
        lines = ansi.sub('', stderr).splitlines()
        controls = [line for line in lines if re.match(
            r'(?:↑↓|Space Select|A All|Enter Save|Q Cancel|S |O |/ Search|h/l Page)', line)]
        footer = ' | '.join(controls)
        for key in ('Space Select', 'Enter Save', 'Q Cancel'):
            assert key in footer, (columns, mode, key, controls)
        for index, line in enumerate(controls):
            assert len(line) <= columns, (columns, line)
            if index + 1 < len(controls):
                next_segment = controls[index + 1].split(' | ')[0]
                assert len(line) + 3 + len(next_segment) > columns, (columns, controls)
        if columns >= 36:
            assert len(controls) == 1, (columns, mode, controls)
        if columns >= 47:
            assert '/ Search' in footer, (columns, controls)
        if columns == 54:
            assert 'S ' not in footer and 'O ' not in footer and 'h/l Page' not in footer, controls
        if columns == 67 and mode == 'size' and select_all == 'false':
            # Exactly fits only when all three arrows count as one cell each.
            assert '↑↓' in footer and 'O ' in footer, controls
        if columns == 120:
            for key in ('↑↓', 'S ', 'O ', '/ Search', 'h/l Page'):
                assert key in footer, (key, controls)
            assert ('A All' in footer) == (select_all == 'true'), controls
        item_rows = [line for line in lines if 'App ' in line]
        assert len(item_rows) == 12 - 4 - len(controls), (columns, mode, len(item_rows), controls)
    else:
        frame = next(frame for frame in stderr.split('\x1b[H') if 'Enter Apply' in frame)
        lines = ansi.sub('', frame).splitlines()
        controls = [line for line in lines if line.startswith('Enter Apply')]
        assert len(controls) == 1 and len(controls[0]) <= columns, (columns, controls)
        assert 'Esc Clear' in controls[0], (columns, controls)
        if columns >= 50:
            assert 'Backspace' in controls[0] and 'Ctrl+U Clear' in controls[0], controls
    cases += 1
assert cases == len(case_lines), (cases, len(case_lines))
print(f'PASS: {cases} browse/search footer layouts under LC_ALL=C')
PY
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
