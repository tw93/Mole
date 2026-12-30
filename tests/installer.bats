#!/usr/bin/env bats

load helpers/common

setup_file() {
	mole_test_setup_home installers-home
}

teardown_file() {
	mole_test_teardown_home
}

setup() {
	# Safety: refuse to operate on a real home directory.
	if [[ "$HOME" != "${BATS_TEST_DIRNAME}/tmp-"* ]]; then
		printf 'FATAL: HOME is not a test temp dir: %s\n' "$HOME" >&2
		return 1
	fi
	export TERM="xterm-256color"
	export MO_DEBUG=0

	# Create standard scan directories
	mkdir -p "$HOME/Downloads"
	mkdir -p "$HOME/Desktop"
	mkdir -p "$HOME/Documents"
	mkdir -p "$HOME/Public"
	mkdir -p "$HOME/Library/Downloads"

	# Clear previous test files
	rm -rf "${HOME:?}/Downloads"/*
	rm -rf "${HOME:?}/Desktop"/*
	rm -rf "${HOME:?}/Documents"/*
}

@test "installer collection probes terminal width once for all rows" {
    touch "$HOME/Downloads/first.dmg" "$HOME/Downloads/second.pkg" "$HOME/Downloads/third.iso"
    export INSTALLER_WIDTH_TRACE="$BATS_TEST_TMPDIR/terminal-width"
    # shellcheck disable=SC2016 # The fake command runs in a child shell.
    mole_test_fake_command tput 'if [[ "$1" == cols ]]; then printf "%s\n" cols >> "$INSTALLER_WIDTH_TRACE"; echo 61; fi'

    run env MOLE_TEST_MODE=1 /bin/bash -euo pipefail -s -- "$PROJECT_ROOT/bin/installer.sh" << 'EOF'
source "$1"
collect_installers
printf "%s\n" "${DISPLAY_NAMES[@]}"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *first.dmg* && "$output" == *second.pkg* && "$output" == *third.iso* ]] || return 1
    [ "$(cat "$INSTALLER_WIDTH_TRACE")" = cols ]
}

@test "installer menu fits its width and clears the header on every draw" {
    local name width
    for name in one two three; do
        /bin/dd if=/dev/zero of="$HOME/Downloads/a-rather-long-installer-name-$name.dmg" \
            bs=1000 count=0 seek=1000 2> /dev/null
    done

    # The totals grow on "a" and shrink again on "i". The header needs one row
    # at 80 columns and two at 40.
    local cl=$'\r\033[2K' title="Select Installers to Remove" totals expected frames
    for width in 40 80; do
        mole_test_fake_command tput "if [[ \"\$1\" == cols ]]; then echo $width; fi"

        # shellcheck disable=SC2016
        run env MOLE_TEST_MODE=1 WIDTH="$width" /bin/bash -euo pipefail -c '
            source "$1"
            scan_all_installers() { scan_installers_in_path "$HOME/Downloads" "$1"; }
            collect_installers
            for row in "${DISPLAY_NAMES[@]}"; do
                # Cursor, checkbox and two spaces take four columns.
                (($(get_display_width "$row") + 4 <= WIDTH)) || { echo "row wraps: $row"; exit 1; }
            done
            show_installer_menu || true
        ' bash "$PROJECT_ROOT/bin/installer.sh" < <(printf aiq)
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }

        expected=""
        for totals in "0B, 0 selected" "3.0MB, 3 selected" "0B, 0 selected"; do
            if ((width == 40)); then
                expected+="$cl$title"$'\n'"$cl$totals"$'\n'
            else
                expected+="$cl$title · $totals"$'\n'"$cl"$'\n'
            fi
        done
        # The two header rows of each draw, colors removed.
        frames=$(printf '%s\n' "$output" | LC_ALL=C sed $'s/\033\\[[0-9;]*m//g' |
            LC_ALL=C awk 'index($0, "\033[H") { sub(/.*\033\[H/, ""); print; getline; print }')
        [ "$frames"$'\n' = "$expected" ] || { printf '%q\n' "$frames"; return 1; }
    done
}

@test "installer menu keeps the position and huge totals inside a 36-column window" {
    # shellcheck disable=SC2016 # The fake command runs in a child shell.
    mole_test_fake_command tput 'if [[ "$1" == cols ]]; then echo 36; fi'

    # Title and "[100/100]" together are 37 columns, and so is the second row
    # once 100 files of 100 TB are all selected.
    local downs
    downs=$(printf '\033[B%.0s' {1..99})
    # shellcheck disable=SC2016
    run env MOLE_TEST_MODE=1 /bin/bash -euo pipefail -c '
        source "$1"
        names=()
        for ((i = 0; i < 100; i++)); do
            names+=("file-$i")
            INSTALLER_SIZES+=(100000000000000)
        done
        select_installers "${names[@]}" || true
    ' bash "$PROJECT_ROOT/bin/installer.sh" < <(printf '%saq' "$downs")
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }

    local cl=$'\r\033[2K' frames
    frames=$(printf '%s\n' "$output" | LC_ALL=C sed $'s/\033\\[[0-9;]*m//g' |
        LC_ALL=C awk 'index($0, "\033[H") { sub(/.*\033\[H/, ""); print; getline; print }')
    [[ "$frames" == *"${cl}Select Installers to Remove"$'\n'"${cl}[100/100] 0B, 0 selected"$'\n'* &&
        "$frames" == *$'\n'"${cl}[100/100] 10000000.00GB, 100 sel" ]] ||
        { printf '%q\n' "${frames: -120}"; return 1; }
    printf '%s\n' "$frames" | LC_ALL=C awk '{ gsub(/\r|\033\[2K/, ""); if (length($0) > 36) exit 1 }'
}

@test "installer rows fit narrow windows and keep both ends of a name" {
    # shellcheck disable=SC2016
    run env MOLE_TEST_MODE=1 /bin/bash -euo pipefail -c '
        source "$1"
        # Cursor, checkbox and two spaces take four columns.
        for width in 36 40 66; do
            row=$(format_installer_display DesktopTool-universal-installer-arm64.dmg 1000.00GB Downloads "$width")
            (($(get_display_width "$row") + 4 <= width)) || { echo "row wraps at $width: $row"; exit 1; }
        done
        format_installer_display DesktopTool-arm64.dmg 30MB Downloads 40; echo
        format_installer_display DesktopTool-intel.dmg 30MB Downloads 40; echo
        format_installer_display DesktopTool-universal-arm64.dmg 30MB Downloads 45; echo
        format_installer_display DesktopTool-universal-arm64.dmg 30MB Downloads 46; echo
    ' bash "$PROJECT_ROOT/bin/installer.sh"

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"…arm64.dmg "* && "$output" == *"…intel.dmg "* ]] || { echo "$output"; return 1; }
    # The middle is cut under 20 columns of name; from 20 on, the end, as before.
    [[ "$output" == *"Deskto…al-arm64.dmg "* && "$output" == *"DesktopTool-unive... "* ]] ||
        { echo "$output"; return 1; }
}

@test "installer menu reads the real terminal width for its header and rows" {
    command -v python3 > /dev/null 2>&1 || skip "python3 not available"
    printf x > "$HOME/Downloads/a-rather-long-installer-name.dmg"

    # tput in a command substitution answers 80 here, so this needs a real pty.
    # shellcheck disable=SC2016
    local menu='source "$1"
        scan_all_installers() { scan_installers_in_path "$HOME/Downloads" "$1"; }
        collect_installers
        ! show_installer_menu'
    run env -u COLUMNS MOLE_TEST_MODE=1 python3 - /bin/bash -c "$menu" bash "$PROJECT_ROOT/bin/installer.sh" << 'EOF'
import fcntl, os, pty, re, select, signal, struct, sys, termios, time

pid, fd = pty.fork()
if pid == 0:
    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 14, 40, 0, 0))
    os.execv(sys.argv[1], sys.argv[1:])

# One deadline covers drawing and quitting, so a stuck menu cannot hang the run.
out, status, sent, deadline = b"", None, False, time.monotonic() + 30
try:
    while status is None:
        if time.monotonic() > deadline:
            raise AssertionError("menu did not finish: %r" % out)
        if select.select([fd], [], [], 0.1)[0]:
            try:
                out += os.read(fd, 65536)
            except OSError:
                pass  # the child closed the pty
        if not sent and b"Q Quit" in out:
            os.write(fd, b"q")
            sent = True
        done, code = os.waitpid(pid, os.WNOHANG)
        if done:
            status = code
finally:
    if status is None:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
    os.close(fd)

if status != 0:
    raise AssertionError("menu exited with wait status %d: %r" % (status, out))
lines = [re.sub(r"\x1b\[[0-9;?]*[A-Za-z]|\r", "", line) for line in out.decode().split("\n")]
# On one row the header is 44 columns, so it has to take two.
top = next((i for i, line in enumerate(lines) if "Select Installers" in line), 0)
if lines[top:top + 2] != ["Select Installers to Remove", "0B, 0 selected"]:
    raise AssertionError(lines)
rows = [line for line in lines if "| Download" in line]
if not rows or any(len(row) > 40 for row in rows):
    raise AssertionError(rows)
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# Test arguments

@test "installer.sh rejects unknown options" {
	run "$PROJECT_ROOT/bin/installer.sh" --unknown-option

	[ "$status" -eq 1 ]
	[[ "$output" == *"Unknown option"* ]]
}

@test "installer.sh accepts --dry-run option" {
	run env HOME="$HOME" TERM="xterm-256color" "$PROJECT_ROOT/bin/installer.sh" --dry-run

	[[ "$status" -eq 0 || "$status" -eq 2 ]] || return 1
	[[ "$output" == *"DRY RUN MODE"* ]]
}

@test "installer dry-run without a terminal lists the installers instead of drawing the menu" {
	printf 'dmg' > "$HOME/Downloads/Foo-1.2.dmg"
	printf 'pkg' > "$HOME/Downloads/bar.pkg"

	run env HOME="$HOME" TERM="xterm-256color" "$PROJECT_ROOT/bin/installer.sh" --dry-run < /dev/null

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Foo-1.2.dmg"* ]] || return 1
	[[ "$output" == *"bar.pkg"* ]] || return 1
	[[ "$output" != *"Select Installers"* ]] || return 1
	[[ "$output" != *$'\033[2K'* ]] || return 1
	[[ -f "$HOME/Downloads/Foo-1.2.dmg" && -f "$HOME/Downloads/bar.pkg" ]]
}

@test "installer without a terminal lists, asks for a terminal and removes nothing" {
	printf 'dmg' > "$HOME/Downloads/Foo-1.2.dmg"

	run env HOME="$HOME" TERM="xterm-256color" "$PROJECT_ROOT/bin/installer.sh" < /dev/null

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Foo-1.2.dmg"* ]] || return 1
	[[ "$output" == *"Run mo installer in a terminal to choose files."* ]] || return 1
	[[ "$output" != *"Select Installers"* ]] || return 1
	[[ -f "$HOME/Downloads/Foo-1.2.dmg" ]]
}

@test "installer without a terminal reports an empty scan once" {
	run env HOME="$HOME" TERM="xterm-256color" "$PROJECT_ROOT/bin/installer.sh" --dry-run < /dev/null

	[ "$status" -eq 0 ] || return 1
	local empty_lines
	empty_lines=$(grep -c "No installer files to clean" <<< "$output" || true)
	[ "$empty_lines" -eq 1 ]
}

# Test scan_installers_in_path function directly

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# Tests using find (forced fallback by hiding fd)
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

@test "scan_installers_in_path (fallback find): finds .dmg files" {
	touch "$HOME/Downloads/Chrome.dmg"

	run env PATH="/usr/bin:/bin" /bin/bash -euo pipefail -c "
        export MOLE_TEST_MODE=1
        source \"\$1\"
        scan_installers_in_path \"\$2\"
    " bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

	[ "$status" -eq 0 ]
	[[ "$output" == *"Chrome.dmg"* ]]
}

@test "scan_installers_in_path (fallback find): finds multiple installer types" {
	touch "$HOME/Downloads/App1.dmg"
	touch "$HOME/Downloads/App2.pkg"
	touch "$HOME/Downloads/App3.iso"
	touch "$HOME/Downloads/App.mpkg"

	run env PATH="/usr/bin:/bin" /bin/bash -euo pipefail -c "
        export MOLE_TEST_MODE=1
        source \"\$1\"
        scan_installers_in_path \"\$2\"
    " bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

	[ "$status" -eq 0 ]
	[[ "$output" == *"App1.dmg"* ]] || return 1
	[[ "$output" == *"App2.pkg"* ]] || return 1
	[[ "$output" == *"App3.iso"* ]] || return 1
	[[ "$output" == *"App.mpkg"* ]]
}

@test "scan_installers_in_path (fallback find): respects max depth" {
	mkdir -p "$HOME/Downloads/level1/level2/level3"
	touch "$HOME/Downloads/shallow.dmg"
	touch "$HOME/Downloads/level1/mid.dmg"
	touch "$HOME/Downloads/level1/level2/deep.dmg"
	touch "$HOME/Downloads/level1/level2/level3/too-deep.dmg"

	run env PATH="/usr/bin:/bin" /bin/bash -euo pipefail -c "
        export MOLE_TEST_MODE=1
        source \"\$1\"
        scan_installers_in_path \"\$2\"
    " bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

	[ "$status" -eq 0 ]
	# Default max depth is 2 (INSTALLER_SCAN_MAX_DEPTH_DEFAULT), so level2 and below
	# must be excluded. Assert on the containing path, not the bare filename:
	# *"deep.dmg"* also matches too-deep.dmg, which hid the boundary entirely.
	[[ "$output" == *"/shallow.dmg"* ]] || return 1
	[[ "$output" == *"/level1/mid.dmg"* ]] || return 1
	[[ "$output" != *"/level1/level2/deep.dmg"* ]] || return 1
	[[ "$output" != *"/level1/level2/level3/too-deep.dmg"* ]]
}

@test "scan_installers_in_path (fallback find): honors MOLE_INSTALLER_SCAN_MAX_DEPTH" {
	mkdir -p "$HOME/Downloads/level1"
	touch "$HOME/Downloads/top.dmg"
	touch "$HOME/Downloads/level1/nested.dmg"

	run env PATH="/usr/bin:/bin" MOLE_INSTALLER_SCAN_MAX_DEPTH=1 /bin/bash -euo pipefail -c "
        export MOLE_TEST_MODE=1
        source \"\$1\"
        scan_installers_in_path \"\$2\"
    " bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

	[ "$status" -eq 0 ]
	[[ "$output" == *"top.dmg"* ]] || return 1
	[[ "$output" != *"nested.dmg"* ]]
}

@test "scan_installers_in_path (fallback find): handles non-existent directory" {
	run env PATH="/usr/bin:/bin" /bin/bash -euo pipefail -c "
        export MOLE_TEST_MODE=1
        source \"\$1\"
        scan_installers_in_path \"\$2\"
    " bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/NonExistent"

	[ "$status" -eq 0 ]
	[[ -z "$output" ]]
}

@test "scan_installers_in_path (fallback find): ignores non-installer files" {
	touch "$HOME/Downloads/document.pdf"
	touch "$HOME/Downloads/image.jpg"
	touch "$HOME/Downloads/archive.tar.gz"
	touch "$HOME/Downloads/Installer.dmg"

	run env PATH="/usr/bin:/bin" /bin/bash -euo pipefail -c "
        export MOLE_TEST_MODE=1
        source \"\$1\"
        scan_installers_in_path \"\$2\"
    " bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

	[ "$status" -eq 0 ]
	[[ "$output" != *"document.pdf"* ]] || return 1
	[[ "$output" != *"image.jpg"* ]] || return 1
	[[ "$output" != *"archive.tar.gz"* ]] || return 1
	[[ "$output" == *"Installer.dmg"* ]]
}

@test "scan_all_installers: handles missing paths gracefully" {
	# Don't create all scan directories, some may not exist
	# Only create Downloads, delete others if they exist
	rm -rf "$HOME/Desktop"
	rm -rf "$HOME/Documents"
	rm -rf "$HOME/Public"
	rm -rf "$HOME/Public/Downloads"
	rm -rf "$HOME/Library/Downloads"
	mkdir -p "$HOME/Downloads"

	# Add an installer to the one directory that exists
	touch "$HOME/Downloads/test.dmg"

	run /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"
        scan_all_installers
    ' bash "$PROJECT_ROOT/bin/installer.sh"

	# Should succeed even with missing paths
	[ "$status" -eq 0 ]
	# Should still find the installer in the existing directory
	[[ "$output" == *"test.dmg"* ]]
}

# Test edge cases

@test "scan_installers_in_path (fallback find): handles filenames with spaces" {
	touch "$HOME/Downloads/My App Installer.dmg"

	run env PATH="/usr/bin:/bin" /bin/bash -euo pipefail -c "
        export MOLE_TEST_MODE=1
        source \"\$1\"
        scan_installers_in_path \"\$2\"
    " bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

	[ "$status" -eq 0 ]
	[[ "$output" == *"My App Installer.dmg"* ]]
}

@test "scan_installers_in_path (fallback find): handles filenames with special characters" {
	touch "$HOME/Downloads/App-v1.2.3_beta.pkg"

	run env PATH="/usr/bin:/bin" /bin/bash -euo pipefail -c "
        export MOLE_TEST_MODE=1
        source \"\$1\"
        scan_installers_in_path \"\$2\"
    " bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

	[ "$status" -eq 0 ]
	[[ "$output" == *"App-v1.2.3_beta.pkg"* ]]
}

@test "scan_installers_in_path (fallback find): returns empty for directory with no installers" {
	# Create some non-installer files
	touch "$HOME/Downloads/document.pdf"
	touch "$HOME/Downloads/image.png"

	run env PATH="/usr/bin:/bin" /bin/bash -euo pipefail -c "
        export MOLE_TEST_MODE=1
        source \"\$1\"
        scan_installers_in_path \"\$2\"
    " bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

	[ "$status" -eq 0 ]
	[[ -z "$output" ]]
}

# Symlink handling tests

@test "scan_installers_in_path (fallback find): skips symlinks to regular files" {
	touch "$HOME/Downloads/real.dmg"
	ln -s "$HOME/Downloads/real.dmg" "$HOME/Downloads/symlink.dmg"
	ln -s /nonexistent "$HOME/Downloads/dangling.lnk"

	run env PATH="/usr/bin:/bin" /bin/bash -euo pipefail -c "
        export MOLE_TEST_MODE=1
        source \"\$1\"
        scan_installers_in_path \"\$2\"
    " bash "$PROJECT_ROOT/bin/installer.sh" "$HOME/Downloads"

	[ "$status" -eq 0 ]
	[[ "$output" == *"real.dmg"* ]] || return 1
	[[ "$output" != *"symlink.dmg"* ]] || return 1
	[[ "$output" != *"dangling.lnk"* ]]
}

@test "installer selection EOF never confirms the menu or deletion" {
	printf fixture > "$HOME/Downloads/Fixture.dmg"
	# shellcheck disable=SC2016
	run env HOME="$HOME" TERM="$TERM" MOLE_TEST_MODE=1 /bin/bash -c '
		source "$1"
		INSTALLER_PATHS=("$HOME/Downloads/Fixture.dmg")
		INSTALLER_SIZES=(7)
		DISPLAY_NAMES=(Fixture.dmg)
		execute_installer_delete_plan() { echo SINK_REACHED; }
		if show_installer_menu; then
			delete_selected_installers
		else
			echo MENU_CANCELLED
		fi
	' bash "$PROJECT_ROOT/bin/installer.sh" < <(printf a)
	[ "$status" -eq 0 ]
	[[ "$output" == *MENU_CANCELLED* ]] || return 1
	[[ "$output" != *SINK_REACHED* ]]
}

@test "installer final confirmation refuses EOF after a valid selection" {
	printf fixture > "$HOME/Downloads/Fixture.dmg"
	# shellcheck disable=SC2016
	run env HOME="$HOME" TERM="$TERM" MOLE_TEST_MODE=1 /bin/bash -c '
		source "$1"
		INSTALLER_PATHS=("$HOME/Downloads/Fixture.dmg")
		INSTALLER_SIZES=(7)
		MOLE_SELECTION_RESULT=0
		execute_installer_delete_plan() { echo SINK_REACHED; }
		delete_selected_installers </dev/null
	' bash "$PROJECT_ROOT/bin/installer.sh"
	[ "$status" -ne 0 ]
	[[ "$output" != *SINK_REACHED* ]]
}

@test "delete_selected_installers removes selected files and records successes" {
	local first="$HOME/Downloads/First.dmg"
	local second="$HOME/Downloads/Second.pkg"
	printf 'one' > "$first"
	printf 'two' > "$second"

	# shellcheck disable=SC2016
	run env HOME="$HOME" TERM="$TERM" /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        export MOLE_TEST_NO_AUTH=1
        export MOLE_DELETE_LOG="$HOME/deletions.log"
        source "$1"

        INSTALLER_PATHS=("$2" "$3")
        INSTALLER_SIZES=(3 3)
        MOLE_SELECTION_RESULT="0,1"

        delete_selected_installers < <(printf "\n")
        printf "deleted=%s failed=%s freed=%s\n" "$total_deleted" "${total_delete_failed:-0}" "$estimated_freed_bytes"
        [[ ! -e "$2" ]] || return 1
        [[ ! -e "$3" ]] || return 1
        grep -F "[installer] REMOVED $2" "$HOME/Library/Logs/mole/operations.log" > /dev/null
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$first" "$second"

	[ "$status" -eq 0 ]
	[[ "$output" == *"deleted=2 failed=0"* ]]
}

@test "delete_selected_installers records protected-path failures" {
	local removable="$HOME/Downloads/Good.dmg"
	printf 'good' > "$removable"

	# shellcheck disable=SC2016
	run env HOME="$HOME" TERM="$TERM" /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        export MOLE_TEST_NO_AUTH=1
        export MOLE_DELETE_LOG="$HOME/deletions.log"
        source "$1"

        system_size=$(get_file_size "/System")
        INSTALLER_PATHS=("$2" "/System")
        INSTALLER_SIZES=(4 "$system_size")
        MOLE_SELECTION_RESULT="0,1"

        set +e
        delete_selected_installers < <(printf "\n")
        rc=$?
        set -e
        printf "rc=%s deleted=%s failed=%s\n" "$rc" "$total_deleted" "${total_delete_failed:-0}"
        if [[ ${total_delete_failed:-0} -gt 0 ]]; then
            printf "failure=%s\n" "${INSTALLER_DELETE_FAILURES[0]}"
        fi
        [[ ! -e "$2" ]] || return 1
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$removable"

	[ "$status" -eq 0 ]
	[[ "$output" == *"rc=3 deleted=1 failed=1"* ]] || return 1
	[[ "$output" == *"failure=/System (delete failed)"* ]]
}

@test "execute_installer_delete_plan refuses replaced files" {
	local target="$HOME/Downloads/Replaced.dmg"
	local replacement="$HOME/Downloads/Replacement.dmg"
	printf 'one' > "$target"
	printf 'one' > "$replacement"

	# shellcheck disable=SC2016
	run env HOME="$HOME" TERM="$TERM" /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        export MOLE_TEST_NO_AUTH=1
        source "$1"

        INSTALLER_PATHS=("$2")
        INSTALLER_SIZES=("$(get_file_size "$2")")
        build_installer_delete_plan 0
        mv "$2" "$2.old"
        mv "$3" "$2"

        set +e
        execute_installer_delete_plan
        rc=$?
        set -e

        printf "rc=%s deleted=%s failed=%s failure=%s\n" "$rc" "$total_deleted" "$total_delete_failed" "${INSTALLER_DELETE_FAILURES[0]}"
        [[ -e "$2" ]] || return 1
        [[ -e "$2.old" ]] || return 1
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$target" "$replacement"

	[ "$status" -eq 0 ]
	[[ "$output" == *"rc=3 deleted=0 failed=1"* ]] || return 1
	[[ "$output" == *"Replaced.dmg (changed since scan)"* ]]
}

@test "execute_installer_delete_plan refuses size drift" {
	local target="$HOME/Downloads/Grew.dmg"
	printf 'one' > "$target"

	# shellcheck disable=SC2016
	run env HOME="$HOME" TERM="$TERM" /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        export MOLE_TEST_NO_AUTH=1
        source "$1"

        INSTALLER_PATHS=("$2")
        INSTALLER_SIZES=("$(get_file_size "$2")")
        build_installer_delete_plan 0
        printf "two" >> "$2"

        set +e
        execute_installer_delete_plan
        rc=$?
        set -e

        printf "rc=%s deleted=%s failed=%s failure=%s\n" "$rc" "$total_deleted" "$total_delete_failed" "${INSTALLER_DELETE_FAILURES[0]}"
        [[ -e "$2" ]] || return 1
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$target"

	[ "$status" -eq 0 ]
	[[ "$output" == *"rc=3 deleted=0 failed=1"* ]] || return 1
	[[ "$output" == *"Grew.dmg (changed since scan)"* ]]
}

@test "installer dry run estimates disk allocation for a sparse image" {
    local disk="$HOME/Downloads/Sparse.iso"
    local expected_bytes
    /bin/dd if=/dev/zero of="$disk" bs=4096 count=1 seek=262143 2>/dev/null
    expected_bytes=$(( $(/usr/bin/stat -f %b "$disk") * 512 ))
    [ "$expected_bytes" -gt 0 ] || return 1
    [ "$expected_bytes" -lt 1048576 ] || return 1

    # shellcheck disable=SC2016 # The child shell reads positional arguments and its fixture HOME.
    run env HOME="$HOME" NO_COLOR=1 MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 MOLE_DRY_RUN=1 /bin/bash -euo pipefail -c '
        source "$1"
        INSTALLER_PATHS=("$2")
        INSTALLER_SIZES=(1073741824)
        MOLE_SELECTION_RESULT=0
        delete_selected_installers < <(printf "\n")
        show_summary
        printf "expected allocation: %s\n" "$(bytes_to_human "$3")"
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$disk" "$expected_bytes"

    [ "$status" -eq 0 ]
    local expected="${output##*expected allocation: }"
    [[ "$output" == *"Would remove 1 installers, free $expected"* ]] || { echo "$output"; return 1; }
    [ -f "$disk" ]
}

@test "installer preview counts ordinary allocation and excludes a shared inode" {
    local ordinary="$HOME/Downloads/Ordinary.iso"
    local linked="$HOME/Downloads/Shared.iso"
    local kept="$HOME/Documents/StillHere.iso"
    /bin/dd if=/dev/zero of="$ordinary" bs=4096 count=4 2>/dev/null
    /bin/dd if=/dev/zero of="$linked" bs=4096 count=4 2>/dev/null
    /bin/ln "$linked" "$kept"
    local expected_bytes
    expected_bytes=$(( $(/usr/bin/stat -f %b "$ordinary") * 512 ))
    [ "$expected_bytes" -gt 0 ] || return 1

    # shellcheck disable=SC2016 # The child shell reads positional arguments.
    run env MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 MOLE_DRY_RUN=1 /bin/bash -euo pipefail -c '
        source "$1"
        INSTALLER_PATHS=("$2" "$3")
        INSTALLER_SIZES=(16384 16384)
        MOLE_SELECTION_RESULT="0,1"
        delete_selected_installers < <(printf "\n")
        [[ $total_deleted -eq 2 && $estimated_freed_bytes -eq $4 ]]
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$ordinary" "$linked" "$expected_bytes"

    [ "$status" -eq 0 ] || return 1
    [ -f "$ordinary" ] && [ -f "$linked" ] && [ -f "$kept" ]
}

@test "show_summary reports installer delete failures" {
	# shellcheck disable=SC2016
	run env HOME="$HOME" TERM="$TERM" /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        source "$1"

        total_deleted=1
        estimated_freed_bytes=1
        total_delete_failed=2
        INSTALLER_DELETE_FAILURES=("$HOME/Downloads/Blocked.dmg (protected path)" "$HOME/Downloads/Stale.pkg (still exists)")

        show_summary
    ' bash "$PROJECT_ROOT/bin/installer.sh"

	[ "$status" -eq 0 ]
	[[ "$output" == *"Installer cleanup incomplete"* ]] || return 1
	[[ "$output" == *"Failed to remove"* ]] || return 1
	[[ "$output" == *"Blocked.dmg"* ]] || return 1
	[[ "$output" == *"protected path"* ]] || return 1
	[[ "$output" == *"Stale.pkg"* ]] || return 1
	[[ "$output" == *"still exists"* ]] || return 1
	[[ "$output" != *"Your Mac is cleaner now!"* ]]
}

@test "main exits nonzero after real incomplete installer cleanup" {
	local removable="$HOME/Downloads/MainGood.dmg"
	printf 'good' > "$removable"

	# shellcheck disable=SC2016
	run env HOME="$HOME" TERM="$TERM" /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        export MOLE_TEST_NO_AUTH=1
        export MOLE_DELETE_LOG="$HOME/deletions.log"
        source "$1"
        test_removable="$2"

        collect_installers() {
            local system_size
            system_size=$(get_file_size "/System")
            INSTALLER_PATHS=("$test_removable" "/System")
            INSTALLER_SIZES=(4 "$system_size")
            DISPLAY_NAMES=("MainGood.dmg" "System")
            return 0
        }

        show_installer_menu() {
            MOLE_SELECTION_RESULT="0,1"
            return 0
        }

        set +e
        main < <(printf "\n")
        rc=$?
        set -e
        printf "rc=%s removed=%s\n" "$rc" "$([[ ! -e "$test_removable" ]] && echo yes || echo no)"
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$removable"

	[ "$status" -eq 0 ]
	[[ "$output" == *"Installer cleanup incomplete"* ]] || return 1
	[[ "$output" == *"rc=1"* ]] || return 1
	[[ "$output" == *"removed=yes"* ]]
}

@test "main reports incomplete cleanup under errexit" {
	local removable="$HOME/Downloads/ErrexitGood.dmg"
	printf 'good' > "$removable"

	# Production runs installer.sh with set -euo pipefail active, so main must
	# not let a nonzero perform_installers status trip errexit before the
	# incomplete-cleanup summary is printed.
	# shellcheck disable=SC2016
	run env HOME="$HOME" TERM="$TERM" /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        export MOLE_TEST_NO_AUTH=1
        export MOLE_DELETE_LOG="$HOME/deletions.log"
        source "$1"
        test_removable="$2"

        collect_installers() {
            local system_size
            system_size=$(get_file_size "/System")
            INSTALLER_PATHS=("$test_removable" "/System")
            INSTALLER_SIZES=(4 "$system_size")
            DISPLAY_NAMES=("ErrexitGood.dmg" "System")
            return 0
        }

        show_installer_menu() {
            MOLE_SELECTION_RESULT="0,1"
            return 0
        }

        main < <(printf "\n")
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$removable"

	[ "$status" -eq 1 ]
	[[ "$output" == *"Installer cleanup incomplete"* ]] || return 1
	[[ "$output" == *"Failed to remove"* ]] || return 1
	[[ ! -e "$removable" ]]
}

@test "main reports a delete-phase timeout instead of ending silently" {
	local first="$HOME/Downloads/TimeoutFirst.dmg"
	local second="$HOME/Downloads/TimeoutSecond.dmg"
	printf 'first' > "$first"
	printf 'second' > "$second"

	# shellcheck disable=SC2016
	run env HOME="$HOME" TERM="$TERM" /bin/bash -euo pipefail -c '
        export MOLE_TEST_MODE=1
        export MOLE_TEST_NO_AUTH=1
        export MOLE_DELETE_LOG="$HOME/deletions.log"
        source "$1"
        test_first="$2"
        test_second="$3"

        collect_installers() {
            INSTALLER_PATHS=("$test_first" "$test_second")
            INSTALLER_SIZES=(5 6)
            DISPLAY_NAMES=("TimeoutFirst.dmg" "TimeoutSecond.dmg")
            return 0
        }

        show_installer_menu() {
            MOLE_SELECTION_RESULT="0,1"
            return 0
        }

        mole_delete() {
            [[ "$1" == "$test_second" ]] && return 124
            /bin/rm -f -- "$1"
        }

        set +e
        main < <(printf "\n")
        rc=$?
        set -e
        printf "rc=%s\n" "$rc"
    ' bash "$PROJECT_ROOT/bin/installer.sh" "$first" "$second"

	[ "$status" -eq 0 ]
	[[ "$output" == *"rc=124"* ]] || return 1
	[[ "$output" == *"Installer cleanup incomplete"* ]] || return 1
	[[ "$output" == *"Removed "* ]] || return 1
	[[ "$output" == *"TimeoutSecond.dmg (delete failed)"* ]] || return 1
	[[ "$output" == *"A file check timed out"* ]] || return 1
	[[ ! -e "$first" ]] || return 1
	[[ -e "$second" ]]
}

@test "installer deletion binds the confirmed identity at the final sink" {
    local mode
    for mode in real dry; do
        local fixture_root="$BATS_TEST_TMPDIR/identity-$mode"
        mkdir -p "$fixture_root"
        printf 'old' > "$fixture_root/selected.dmg"
        printf 'new' > "$fixture_root/replacement.dmg"
        # shellcheck disable=SC2016 # The child shell evaluates this script.
        run /bin/bash --noprofile --norc -c '
            export MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 MOLE_DELETE_MODE=permanent
            source "$1"
            target="$2/selected.dmg"
            export MOLE_DELETE_LOG="$2/deletions.log"
            INSTALLER_PATHS=("$target")
            INSTALLER_SIZES=(3)
            build_installer_delete_plan 0
            [[ "$3" != dry ]] || export MOLE_DRY_RUN=1
            installer_file_stat() {
                /bin/mv "$target" "${target}.original"
                /bin/mv "${target%/*}/replacement.dmg" "$target"
                printf "3 8 1\n"
            }
            rc=0
            execute_installer_delete_plan || rc=$?
            [[ $rc -eq $INSTALLER_EXIT_INCOMPLETE ]] || exit 1
            [[ $total_deleted -eq 0 && $estimated_freed_bytes -eq 0 && $total_delete_failed -eq 1 ]] || exit 1
            [[ -f "$target" && -f "${target}.original" ]] || exit 1
            [[ "$(cat "$target")" == new ]] || exit 1
            [[ "$(cat "${target}.original")" == old ]] || exit 1
            grep -F "identity-changed" "$MOLE_DELETE_LOG" >/dev/null
        ' bash "$PROJECT_ROOT/bin/installer.sh" "$fixture_root" "$mode"
        [ "$status" -eq 0 ] || return 1
    done
}

@test "select_installers preserves caller EXIT, INT, and TERM traps" {
    local key
    for key in $'\n' q; do
        # shellcheck disable=SC2016
        run env HOME="$HOME" TERM="$TERM" MOLE_TEST_MODE=1 /bin/bash -c '
            source "$1"
            INSTALLER_SIZES=(7)
            caller_exit() { echo CALLER_EXIT_RAN; }
            caller_int() { echo CALLER_INT_RAN; }
            caller_term() { echo CALLER_TERM_RAN; }
            trap caller_exit EXIT
            trap caller_int INT
            trap caller_term TERM
            select_installers "Fixture.dmg" || true
            trap -p EXIT
            trap -p INT
            trap -p TERM
        ' bash "$PROJECT_ROOT/bin/installer.sh" < <(printf '%s' "$key")
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"caller_exit"* ]] || { echo "missing EXIT trap: $output"; return 1; }
        [[ "$output" == *"caller_int"* ]] || { echo "missing INT trap: $output"; return 1; }
        [[ "$output" == *"caller_term"* ]] || { echo "missing TERM trap: $output"; return 1; }
        [[ "$output" == *"CALLER_EXIT_RAN"* ]] || { echo "EXIT trap did not run: $output"; return 1; }
    done
}
