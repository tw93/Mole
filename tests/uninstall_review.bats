#!/usr/bin/env bats

load helpers/common

setup_file() { mole_test_setup_home uninstall-review; }
teardown_file() { mole_test_teardown_home; }

run_review_fixture() {
    run env HOME="$HOME/$1" PROJECT_ROOT="$PROJECT_ROOT" REVIEW_CHOICE="$1" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
cache="$HOME/Library/Caches/com.example.app"
data="$HOME/Library/Application Support/Example"
app="$HOME/Applications/Example.app"
mkdir -p "$cache" "$data" "$app"
encoded=$(printf '%s\n' "$cache" "$data" | base64 | tr -d '\n')
app_details=("Example|$app|com.example.app|12|$encoded||true|false|false|||||none||||")
running_apps=() sudo_apps=() brew_cask_apps=() leftover_notes=()
total_estimated_size=12
get_path_size_kb() { printf '10\n'; }
calculate_total_size() { if [[ -n "$1" ]]; then printf '1\n'; else printf '0\n'; fi; }
drain_pending_input() { :; }
paginated_multi_select() {
    [[ "$*" == *"Application Support/Example"* ]] || return 9
    [[ "${MOLE_PRESELECTED_INDICES:-}" == "" ]] || return 9
    MOLE_SELECTION_RESULT=""
    [[ "$REVIEW_CHOICE" != selected ]] || MOLE_SELECTION_RESULT=0
    return 0
}
if [[ "$REVIEW_CHOICE" == default ]]; then input=$'\n'; else input=$'d\n'; fi
MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< "$input"
IFS='|' read -r _ _ _ _ result _ <<< "${app_details[0]}"
files=$(decode_file_list "$result" Example)
[[ "$files" == *"$cache"* ]] || exit 1
if [[ "$REVIEW_CHOICE" == selected ]]; then
    [[ "$files" == *"$data"* ]] || exit 1
else
    [[ "$files" != *"$data"* ]] || exit 1
fi
[[ -d "$cache" && -d "$data" && -d "$app" ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "uninstall preview keeps personal data by default without losing cache targets" { run_review_fixture default; }
@test "uninstall preview includes only explicitly selected personal data" { run_review_fixture selected; }
@test "uninstall personal-data selection can remain empty" { run_review_fixture empty; }

@test "configuration hints match removed paths and expose no configuration contents" {
    run env HOME="$HOME/config-references" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
mkdir -p "$HOME/.cursor" "$HOME/.config/paseo" "$HOME/.config/fish"
app="$HOME/Applications/Example.app"
removed="$HOME/.config/removed-tool"
# shellcheck disable=SC2016  # Literal forms stored by third-party installers.
printf '%s\n' 'alias example=Example' 'TOKEN=private-value' \
    "TOKEN=private-value command=\"$app/Contents/MacOS/example\"" \
    "command=\"${app}Helper/run\"" \
    'hook="$HOME/.config/removed-tool/run"' \
    'hook="${HOME}/.config/removed-tool/run"' \
    'hook="~/.config/removed-tool/run"' > "$HOME/.zshrc"
printf '{"command":"%s/Contents/MacOS/example"}\n' "$app" > "$HOME/.cursor/mcp.json"
printf '%s\n' "set -gx EXAMPLE_BIN \"$app/Contents/MacOS/example\"" > "$HOME/.config/fish/config.fish"
cp "$HOME/.zshrc" "$HOME/config-before"
uninstall_configuration_references "$app" "$removed" "$HOME/.config/paseo"
cmp "$HOME/.zshrc" "$HOME/config-before" || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"~/.zshrc:3"* && "$output" == *"~/.zshrc:5"* && "$output" == *"~/.zshrc:6"* && "$output" == *"~/.zshrc:7"* ]] || return 1
    [[ "$output" == *"~/.cursor/mcp.json:1"* ]] || return 1
    [[ "$output" == *"~/.config/fish/config.fish:1"* ]] || return 1
    [[ "$output" != *"private-value"* && "$output" != *"~/.zshrc:4"* && "$output" != *"~/.zshrc:1"* ]] || return 1
}

@test "configuration hints keep live owners and skip links binary and oversized files" {
    run env HOME="$HOME/config-protection" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
mkdir -p "$HOME/Applications/Live.app" "$HOME/outside" "$HOME/.cursor"
app="$HOME/Applications/Gone.app"
printf '%s\n' "$app/run" > "$HOME/outside/settings"
ln -s "$HOME/outside/settings" "$HOME/.zshrc"
printf '%s\0' "$app/run" > "$HOME/.bashrc"
/usr/bin/perl -e 'print "x" x 1048577' > "$HOME/.profile"
printf '%s\n' "$app/run" >> "$HOME/.profile"
printf '%s\n' "$HOME/Applications/Live.app/run" > "$HOME/.cursor/mcp.json"
uninstall_configuration_references "$app" "$HOME/Applications/Live.app"
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"Configuration references"* ]] || return 1
}

@test "configuration hint failures discard partial output and signals propagate" {
    run env HOME="$HOME/config-timeout" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
run_with_timeout() { cat > /dev/null; printf 'PARTIAL_SECRET\n'; return 124; }
uninstall_configuration_references /Applications/Gone.app
run_with_timeout() { cat > /dev/null; return 130; }
rc=0
uninstall_configuration_references /Applications/Gone.app || rc=$?
[[ $rc -eq 130 ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"PARTIAL_SECRET"* ]] || return 1
}

@test "uninstall reports direct links and simple CLI wrappers into the removed bundle (#2738)" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
local_bin="$HOME/usr/local/bin"
brew_bin="$HOME/opt/homebrew/bin"
app="$HOME/Applications/Tailscale.app"
target="$app/Contents/MacOS/Tailscale"
mkdir -p "$local_bin" "$brew_bin" "${target%/*}"
printf '#!/bin/sh\nexit 0\n' > "$target"
printf '#!/bin/sh\n%s "$@"\n' "$target" > "$local_bin/tailscale"
chmod +x "$local_bin/tailscale" "$target"
ln -s "$target" "$brew_bin/tailscale"
cp "$local_bin/tailscale" "$HOME/original"
scan() { _uninstall_scan_cli_launchers "$local_bin" "$brew_bin" "$app"; }
result=$(scan)
[[ -z "$result" ]] || exit 1
mv "$app" "$HOME/moved.app"
result=$(scan)
printf '%s\n' "$result"
[[ "$result" == "  $local_bin/tailscale -> $target"$'\n'"  $brew_bin/tailscale -> $target" ]] || exit 1
cmp "$local_bin/tailscale" "$HOME/original" || exit 1
[[ -L "$brew_bin/tailscale" ]] || exit 1
ln -s "$HOME/missing" "$app"
result=$(scan)
[[ -z "$result" ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "CLI hints report direct OrbStack and VS Code aliases only after removal" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
bin="$HOME/local/bin"
brew="$HOME/brew/bin"
orb="$HOME/Applications/OrbStack.app"
editor="$HOME/Applications/Visual Studio Code.app"
mkdir -p "$bin" "$brew" "$orb/Contents/MacOS/bin" "$orb/Contents/MacOS/xbin" \
    "$editor/Contents/Resources/app/bin" "$editor/Contents/MacOS"
link() {
    touch "$2"
    ln -s "$2" "$1"
    printf '  %s -> %s\n' "$1" "$2" >> "$HOME/expected"
}
link "$bin/orb" "$orb/Contents/MacOS/bin/orb"
link "$bin/docker-compose" "$orb/Contents/MacOS/xbin/docker-compose"
link "$bin/kubectl" "$orb/Contents/MacOS/xbin/kubectl"
link "$brew/code" "$editor/Contents/Resources/app/bin/code"
link "$brew/editor" "$editor/Contents/MacOS/Editor"
scan() { _uninstall_scan_cli_launchers "$bin" "$brew" "$orb" "$editor" | sort; }
result=$(scan)
[[ -z "$result" ]] || exit 1
mv "$orb" "$HOME/moved-orb.app"
mv "$editor" "$HOME/moved-editor.app"
result=$(scan)
[[ "$result" == "$(sort "$HOME/expected")" ]] || { printf '%s\n' "$result"; exit 1; }
[[ -L "$bin/kubectl" && -L "$brew/code" ]] || exit 1
ln -s "$HOME/moved-orb.app" "$orb"
result=$(scan)
[[ "$result" != *OrbStack* && "$result" == *"$brew/code -> "* ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "CLI aliases do not widen wrapper reads or accept unrelated or unsafe links" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
bin="$HOME/bin"
app="$HOME/Example.app"
target="$app/Contents/MacOS/bin/tool"
mkdir -p "$bin" "$HOME/linked"
ln -s "$HOME/linked" "$HOME/other-bin"
ln -s "$target" "$HOME/linked/hidden"
ln -s "$target" "$bin/example"
ln -s "$bin/example" "$bin/indirect"
ln -s '../Example.app/Contents/MacOS/bin/tool' "$bin/relative"
ln -s "$HOME/Cellar/tool/bin/tool" "$bin/independent"
ln -s "$app.backup/Contents/MacOS/bin/tool" "$bin/lookalike"
ln -s "$app/Contents/Resources/other/bin/tool" "$bin/other"
ln -s "$app/Contents/MacOS/bin/../tool" "$bin/traversal"
ln -s "$target" "$bin/"$'bad\nname'
printf '#!/bin/sh\nexec "%s" "$@"\n' "$app/Contents/MacOS/Example" > "$bin/wrapper"
chmod +x "$bin/wrapper"
result=$(_uninstall_scan_cli_launchers "$bin" "$HOME/other-bin" "$app")
[[ "$result" == "  $bin/example -> $target" ]] || { printf '%s\n' "$result"; exit 1; }
# Even a same-name script must keep the original Contents/MacOS/<file> rule.
mv "$bin/example" "$bin/alias"
printf '#!/bin/sh\nexec "%s" "$@"\n' "$target" > "$bin/example"
chmod +x "$bin/example"
result=$(_uninstall_scan_cli_launchers "$bin" "$HOME/other-bin" "$app")
[[ "$result" == "  $bin/alias -> $target" ]] || { printf '%s\n' "$result"; exit 1; }
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "CLI launcher hints reject independent tools, indirect scripts and lookalike paths (#2738)" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
bin="$HOME/bin"
mkdir -p "$bin"
app="$HOME/Example.app"
target="$app/Contents/MacOS/Example"
cmd="$bin/example"
scan() { _uninstall_scan_cli_launchers "$bin" "$HOME/other-bin" "$app"; }
printf '#!/bin/sh\nexec "%s" "$@"\n' "$target" > "$cmd"
chmod +x "$cmd"
result=$(scan)
[[ "$result" == "  $cmd -> $target" ]] || exit 1
for line in "$HOME/Cellar/example/bin/example" "$app.backup/Contents/MacOS/Example" \
    "$app/Contents/MacOS/../other" "# $target" "echo $target" "$target; touch $HOME/ran"; do
    printf '#!/bin/sh\n%s "$@"\n' "$line" > "$cmd"
    result=$(scan)
    [[ -z "$result" ]] || exit 1
done
printf '#!/bin/sh\n%s "$@"\ntouch "%s/ran"\n' "$target" "$HOME" > "$cmd"
result=$(scan)
[[ -z "$result" && ! -e "$HOME/ran" ]] || exit 1
printf '#!/bin/sh\n%s "$@"%4096s\n' "$target" '' > "$cmd"
result=$(scan)
[[ -z "$result" ]] || exit 1
printf '#!/bin/sh\n%s "$@"\n' "$target" > "$cmd"
chmod -x "$cmd"
result=$(scan)
[[ -z "$result" ]] || exit 1
# An independent link is not an app launcher, even if its target is a wrapper.
mv "$cmd" "$HOME/independent"
chmod +x "$HOME/independent"
ln -s "$HOME/independent" "$cmd"
result=$(scan)
[[ -z "$result" ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "CLI launcher hints use successful app paths only and discard partial probes (#2738)" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
success_items=("$HOME/Gone.app")
encoded=$(printf '%s' "$HOME/leftover.app" | base64)
app_details=("Gone|$HOME/Gone.app|com.example.gone|0|$encoded|" "Failed|$HOME/Failed.app|com.example.failed|0||")
uninstall_configuration_references() { printf 'config hints\n'; }
_uninstall_scan_cli_launchers() {
    printf '%s\n' "$@" >> "$HOME/probes"
    printf 'launcher hint\n'
    return "$probe_rc"
}
probe_rc=0
result=$(MOLE_DRY_RUN=1 _batch_report_configuration_references)
[[ -z "$result" && ! -e "$HOME/probes" ]] || exit 1
result=$(_batch_report_configuration_references)
[[ "$result" == *"CLI launchers kept (review manually):"*"launcher hint"* ]] || exit 1
[[ "$(< "$HOME/probes")" == $'/usr/local/bin\n/opt/homebrew/bin\n'"$HOME/Gone.app" ]] || exit 1
probe_rc=124
result=$(_batch_report_configuration_references)
[[ "$result" == 'config hints' ]] || exit 1
probe_rc=130
rc=0
result=$(_batch_report_configuration_references) || rc=$?
[[ $rc -eq 130 && "$result" != *"launcher hint"* ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "uninstall keeps unselected preferences at every post-removal side effect" {
    run env HOME="$HOME/keep-preferences" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
source "$PROJECT_ROOT/tests/helpers/uninstall.bash"
mole_test_isolate_uninstall_inventory
app="$HOME/Applications/Example.app"
preferences="$HOME/Library/Preferences/com.example.app.plist"
byhost="$HOME/Library/Preferences/ByHost/com.example.app.fixture.plist"
mkdir -p "$app" "$(dirname "$byhost")"
printf 'settings\n' > "$preferences"
printf 'settings\n' > "$byhost"
brew() { return 1; }
get_brew_cask_name() { return 1; }
pgrep() { return 1; }
pkill() { return 0; }
remove_apps_from_dock() { :; }
refresh_launch_services_after_uninstall() { :; }
defaults() { printf 'DEFAULTS:%s\n' "$*" >> "$HOME/forbidden"; return 0; }
mole_delete() {
    if [[ "$1" == "$app" ]]; then
        mv "$app" "$HOME/removed-app"
    else
        printf '%s\n' "$1" >> "$HOME/forbidden"
    fi
}
selected_apps=("0|$app|Example|com.example.app|0|Never")
files_cleaned=0 total_items=0 total_size_cleaned=0
MOLE_TEST_MODE=1 batch_uninstall_applications <<< ''
[[ ! -e "$app" && -f "$preferences" && -f "$byhost" ]] || exit 1
[[ ! -e "$HOME/forbidden" ]] || { cat "$HOME/forbidden"; exit 1; }
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "personal-data menu keeps empty Enter while app selection keeps its existing default" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
enter_alt_screen() { :; }
leave_alt_screen() { :; }
stty() { :; }
tput() { :; }
clear() { :; }
printf_at() { :; }
export MOLE_MANAGED_ALT_SCREEN=1
read_key() { printf 'ENTER\n'; }
MOLE_PRESELECTED_INDICES=""
_MOLE_MENU_KEEP_EMPTY=true
paginated_multi_select "Data" alpha beta <<< '' > /dev/null || exit $?
[[ -z "$MOLE_SELECTION_RESULT" ]] || exit 1
unset _MOLE_MENU_KEEP_EMPTY
paginated_multi_select "Apps" alpha beta <<< '' > /dev/null || exit $?
[[ "$MOLE_SELECTION_RESULT" == 0 ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "personal-data menu toggles every visible row with A while the app selector ignores it" {
    run env PROJECT_ROOT="$PROJECT_ROOT" KEYS="$BATS_TEST_TMPDIR/keys" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
enter_alt_screen() { :; }
leave_alt_screen() { :; }
stty() { :; }
tput() { :; }
clear() { :; }
printf_at() { :; }
export MOLE_MANAGED_ALT_SCREEN=1 COLUMNS=100
read_key() {
    local first
    first=$(head -n 1 "$KEYS")
    tail -n +2 "$KEYS" > "$KEYS.rest" && mv "$KEYS.rest" "$KEYS"
    printf '%s\n' "$first"
}
pick() {
    local title="$1"
    shift
    printf '%s\n' "$@" > "$KEYS"
    MOLE_SELECTION_RESULT=""
    paginated_multi_select "$title" alpha beta gamma <<< '' 2> "$KEYS.screen" > /dev/null || exit $?
}
MOLE_PRESELECTED_INDICES=""
_MOLE_MENU_KEEP_EMPTY=true
_MOLE_MENU_SELECT_ALL=true
pick Data CHAR:a ENTER
[[ "$MOLE_SELECTION_RESULT" == 0,1,2 ]] || exit 1
grep -q 'A All' "$KEYS.screen" || exit 1
pick Data CHAR:A CHAR:a ENTER
[[ -z "$MOLE_SELECTION_RESULT" ]] || exit 1
MOLE_PRESELECTED_INDICES=1
pick Data CHAR:a ENTER
[[ "$MOLE_SELECTION_RESULT" == 0,1,2 ]] || exit 1
MOLE_PRESELECTED_INDICES=""
# With a search applied, A covers only the rows the search shows.
pick Data CHAR:/ CHAR:m CHAR:m ENTER CHAR:a CLEAR_LINE ENTER
[[ "$MOLE_SELECTION_RESULT" == 2 ]] || exit 1
unset _MOLE_MENU_KEEP_EMPTY _MOLE_MENU_SELECT_ALL
pick Apps CHAR:a ENTER
[[ "$MOLE_SELECTION_RESULT" == 0 ]] || exit 1
if grep -q 'A All' "$KEYS.screen"; then exit 1; fi
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "personal-data rows are cut to the window and search still reads the whole path" {
    run env HOME="$HOME/narrow-picker" PROJECT_ROOT="$PROJECT_ROOT" KEYS="$BATS_TEST_TMPDIR/keys" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
enter_alt_screen() { :; }
leave_alt_screen() { :; }
stty() { :; }
export MOLE_MANAGED_ALT_SCREEN=1 COLUMNS=60
read_key() {
    local first
    first=$(head -n 1 "$KEYS")
    tail -n +2 "$KEYS" > "$KEYS.rest" && mv "$KEYS.rest" "$KEYS"
    # QUIT once the keys run out, so a broken search fails instead of waiting.
    printf '%s\n' "${first:-QUIT}"
}
_uninstall_apply_data_selection() { :; }
recent="$HOME/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments/com.example.app.sfl3"
_review_personal_paths=("$HOME/Library/Containers/com.example.app" "$recent")
_review_selected_paths=()
# The searched word sits in the part of the row that the cut removes.
printf '%s\n' CHAR:/ CHAR:l CHAR:s CHAR:s CHAR:h CHAR:a CHAR:r CHAR:e CHAR:d ENTER SPACE ENTER > "$KEYS"
_uninstall_choose_personal_data <<< '' 2> "$KEYS.screen"
[[ "${_review_selected_paths[*]-}" == "$recent" ]] || { echo "picked: ${_review_selected_paths[*]-}"; exit 1; }
rows=0
while IFS= read -r line; do
    [[ "$line" == *Library/* ]] || continue
    rows=$((rows + 1))
    [[ $(get_display_width "$line") -le 60 ]] || { echo "wider than the window: $line"; exit 1; }
done < <(LC_ALL=C sed $'s/\033\\[[0-9;?]*[A-Za-z]//g; s/\r//g' "$KEYS.screen")
[[ $rows -gt 0 ]] || exit 1
grep -q 'com.example.app.sfl3' "$KEYS.screen" || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "personal-data paths that cut to the same text are told apart" {
    run env HOME="$HOME/twin-picker" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
enter_alt_screen() { :; }
leave_alt_screen() { :; }
stty() { :; }
export MOLE_MANAGED_ALT_SCREEN=1
read_key() { echo QUIT; }
support="$HOME/Library/Application Support"
host="NativeMessagingHosts/com.example.desktop.integration.json"
_review_personal_paths=("$support/Google/Chrome/$host" "$support/Google/Chrome Beta/$host" "$support/Microsoft Edge/$host"
    "$support/Example/Profile/default.sqlite" "$HOME/Library/Application Scripts/Example/Profile/default.sqlite")
_review_selected_paths=()
for width in 40 60 80; do
    export COLUMNS=$width
    screen=$(_uninstall_choose_personal_data <<< '' 2>&1)
    rows=$(printf '%s\n' "$screen" | LC_ALL=C sed $'s/\033\\[[0-9;?]*[A-Za-z]//g; s/\r//g' | sed -n 's/^.*○ //p')
    [[ $(printf '%s\n' "$rows" | grep -c .) -eq 5 && $(printf '%s\n' "$rows" | sort -u | grep -c .) -eq 5 ]] ||
        { printf 'at %s columns:\n%s\n' "$width" "$rows"; exit 1; }
    [[ $width -ne 80 || ("$rows" == *"Chrome/"* && "$rows" == *"Beta/"* && "$rows" == *"Microsoft Edge/"*) ]] ||
        { printf 'browser folder cut out:\n%s\n' "$rows"; exit 1; }
    while IFS= read -r row; do
        [[ $(get_display_width "$row") -le $((width - 4)) ]] || { echo "wider than $width: $row"; exit 1; }
    done <<< "$rows"
done
# Nothing in a row is evaluated, a tab included.
export COLUMNS=40
row=$'one row that is wider than the window\tand\tBASH_VERSINFO[$(touch "$HOME/evaluated")]'
(_MOLE_MENU_CUT_ROWS=true paginated_multi_select "Rows" "$row" "$row" <<< '') > /dev/null 2>&1 || true
[[ ! -e "$HOME/evaluated" ]] || { echo "a row was evaluated"; exit 1; }
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "configuration hints only inspect absent paths from successful non-dry removals" {
    run env HOME="$HOME/config-batch" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
mkdir -p "$HOME/kept" "$HOME/returned.app"
success_items=("$HOME/gone.app" "$HOME/returned.app")
encoded=$(printf '%s\n' "$HOME/kept" "$HOME/gone-data" | base64 | tr -d '\n')
failed=$(printf '%s' "$HOME/failed-data" | base64 | tr -d '\n')
app_details=("Gone|$HOME/gone.app|com.example.gone|0|$encoded|" "Failed|$HOME/failed.app|com.example.failed|0|$failed|")
uninstall_configuration_references() { printf '%s\n' "$@"; }
output=$(_batch_report_configuration_references)
[[ "$output" == *"$HOME/gone-data"* && "$output" != *"$HOME/failed"* && "$output" != *"$HOME/kept"* ]] || exit 1
output=$(MOLE_DRY_RUN=1 _batch_report_configuration_references)
[[ -z "$output" ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "uninstall data review handles real terminal selection empty save and cancel" {
    run python3 "$PROJECT_ROOT/tests/uninstall_review_pty.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "default uninstall review never sizes kept data or remeasures its app bundle" {
    run env HOME="$HOME/single-measure" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
app="$HOME/Applications/Example.app"
cache="$HOME/Library/Caches/com.example.app"
data="$HOME/Library/Application Support/Example"
mkdir -p "$app" "$cache" "$data"
_batch_refresh_selected_app_bundle_id() { printf 'com.example.app\n'; }
official_uninstaller_vendor() { return 1; }
uninstall_live_bundle_has_other_install() {
    _MOLE_UNINSTALL_LIVE_SIBLING_FINGERPRINT=""
    _MOLE_UNINSTALL_LIVE_SIBLING_PATHS=()
    return 1
}
pgrep() { return 1; }
get_brew_cask_name() { return 1; }
get_file_owner() { whoami; }
find_app_files() { printf '%s\n' "$cache" "$data"; }
get_diagnostic_report_paths_for_app() { :; }
find_app_system_files() { :; }
discover_login_item_helper_bundle_ids() { :; }
has_sensitive_data() { return 1; }
get_path_size_kb() { printf '%s\n' "$1" >> "$HOME/measured"; printf '10\n'; }
drain_pending_input() { :; }
selected_apps=("0|$app|Example|com.example.app|0|Never")
running_apps=() sudo_apps=() brew_cask_apps=() blocked_apps=() manual_removal_apps=() app_details=() leftover_notes=()
total_estimated_size=0
_batch_scan_app_details
MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< '' > "$HOME/default.out"
sed $'s/\033\\[[0-9;]*m//g' "$HOME/default.out" > "$HOME/default.txt"
grep -Fq 'Personal data kept, press D to choose:' "$HOME/default.txt" || exit 1
if grep -Fq 'Personal data to remove' "$HOME/default.txt"; then exit 1; fi
# The key hint lives on the heading; the old stray line is gone.
if grep -Fq 'D choose personal data' "$HOME/default.txt"; then exit 1; fi
if grep -Fq 'including personal data' "$HOME/default.out"; then exit 1; fi
[[ $(grep -Fxc "$app" "$HOME/measured") -eq 1 ]] || exit 1
if grep -Fxq "$data" "$HOME/measured"; then exit 1; fi
grep -Fxq "$cache" "$HOME/measured" || exit 1
[[ $total_estimated_size -eq 20 ]] || exit 1
# A new invocation measures again, and selected personal data joins its total.
: > "$HOME/measured"
app_details=()
total_estimated_size=0
_batch_scan_app_details
paginated_multi_select() { MOLE_SELECTION_RESULT=0; }
MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< $'d\n'
[[ $(grep -Fxc "$app" "$HOME/measured") -eq 1 ]] || exit 1
grep -Fxq "$data" "$HOME/measured" || exit 1
[[ $total_estimated_size -eq 30 ]] || exit 1
# Scan, data-review total and the first draw; the redraw after D reuses the
# size the first draw measured within this confirmation.
[[ $(grep -Fxc "$cache" "$HOME/measured") -eq 3 ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "selected personal data has its own preview heading and names itself in the prompt" {
    run env HOME="$HOME/heading" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
cache="$HOME/Library/Caches/com.example.app"
data="$HOME/Library/Application Support/Example"
app="$HOME/Applications/Example.app"
mkdir -p "$cache" "$data" "$app"
encoded=$(printf '%s\n' "$cache" "$data" | base64 | tr -d '\n')
app_details=("Example|$app|com.example.app|12|$encoded||true|false|false|||||none||||")
running_apps=() sudo_apps=() brew_cask_apps=() leftover_notes=()
total_estimated_size=12
get_path_size_kb() { printf '10\n'; }
calculate_total_size() { if [[ -n "$1" ]]; then printf '1\n'; else printf '0\n'; fi; }
drain_pending_input() { :; }
paginated_multi_select() { MOLE_SELECTION_RESULT=0; }
MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< $'d\n'
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local plain
    plain=$(printf '%s' "$output" | sed $'s/\033\\[[0-9;]*m//g')
    local confirmed="${plain##*Files to be removed:}"
    local apps_part="${confirmed%%Personal data to remove, press D to choose:*}"
    local data_part="${confirmed#*Personal data to remove, press D to choose:}"
    # The cache stays beside the app; the chosen data moves under its heading.
    [[ "$confirmed" == *"Personal data to remove, press D to choose:"* ]] || { echo "$output"; return 1; }
    [[ "$apps_part" == *"Caches/com.example.app"* ]] || { echo "$output"; return 1; }
    [[ "$apps_part" != *"Application Support/Example"* ]] || { echo "$output"; return 1; }
    [[ "$data_part" == *"Application Support/Example"* ]] || { echo "$output"; return 1; }
    [[ "$confirmed" != *"Personal data kept"* ]] || { echo "$output"; return 1; }
    [[ "$confirmed" == *"Remove 1 app, "*", including personal data"* ]] || { echo "$output"; return 1; }
}

@test "uninstall preselects only exact app-specific WebKit helpers in Darwin roots" {
    source "$PROJECT_ROOT/lib/core/common.sh"
    source "$PROJECT_ROOT/lib/uninstall/review.sh"
    local id="app.hatoba.desktop" root helper path
    for root in /var/folders/z8/abc/C /private/var/folders/z8/abc/T; do
        for helper in GPU Networking WebContent; do
            path="$root/com.apple.WebKit.$helper+$id"
            _uninstall_own_identifier_data "$path" "$id" || return 1
            # Keep these in the data review so --keep-data can still retain them.
            ! _uninstall_disposable_leftover "$path" || return 1
            ! _uninstall_own_identifier_data "$path.beta" "$id" || return 1
            ! _uninstall_own_identifier_data "$path" app.hatoba.other || return 1
        done
        ! _uninstall_own_identifier_data "$root/com.apple.WebKit.Other+$id" "$id" || return 1
        ! _uninstall_own_identifier_data "$root/com.apple.WebKit.GPU" "$id" || return 1
        ! _uninstall_own_identifier_data "$root/sub/C/com.apple.WebKit.GPU+$id" "$id" || return 1
    done
    ! _uninstall_own_identifier_data "$HOME/Library/WebKit/com.apple.WebKit.GPU+$id" "$id" || return 1
}

@test "a default uninstall starts with the app's own identifier data selected and nothing matched by name" {
    run env HOME="$HOME/own-data-review" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
id="com.google.GeminiMacOS"
lib="$HOME/Library"
app="$HOME/Applications/Gemini.app"
own=(
    "$lib/Application Support/$id" "$lib/WebKit/$id" "$lib/HTTPStorages/$id"
    "$lib/Preferences/$id.plist" "$lib/Containers/$id.WidgetExtension"
    "$lib/Application Scripts/$id.WidgetExtension" "$lib/Saved Application State/$id.savedState"
)
kept=(
    "$lib/Application Support/Gemini" "$HOME/.gemini" "$lib/Preferences/$id.other.plist"
    "$lib/Containers/$id.beta" "$lib/Group Containers/group.$id" "$lib/Application Support/$id/nested"
    "$lib/Containers/com.utmapp.UTM" "$HOME/Documents/$id" "$lib/Application Support/Google/$id"
)
mkdir -p "$app" "$lib/Preferences"
for path in "${own[@]}" "${kept[@]}"; do
    case "$path" in *.plist) touch "$path" ;; *) mkdir -p "$path" ;; esac
done
# The widget is embedded in the app; `.beta` is another product's id.
_mole_uninstall_embedded_bundle_ids() { printf '%s\n' "$id.WidgetExtension"; }
for path in "${own[@]}"; do
    _uninstall_own_identifier_data "$path" "$id" "$id.WidgetExtension" || { echo "not own: $path"; exit 1; }
done
for path in "${kept[@]}"; do
    ! _uninstall_own_identifier_data "$path" "$id" "$id.WidgetExtension" || { echo "taken as own: $path"; exit 1; }
done
! _uninstall_own_identifier_data "$lib/Application Support/Gemini" "Gemini" "" || exit 1
# A service the app embeds under another prefix is shared with its siblings.
shared="com.google.SharedService"
mkdir -p "$lib/Containers/$shared"
! _uninstall_own_identifier_data "$lib/Containers/$shared" "$id" "$shared" || exit 1
# The Darwin folders count at their own depth only, on both spellings.
_uninstall_own_identifier_data "/var/folders/z8/abc/C/$id" "$id" "" || exit 1
_uninstall_own_identifier_data "/private/var/folders/z8/abc/T/$id" "$id" "" || exit 1
! _uninstall_own_identifier_data "/var/folders/z8/abc/deeper/C/$id" "$id" "" || exit 1
_uninstall_own_identifier_data "$lib/Cookies/$id.binarycookies" "$id" "" || exit 1
# Browser profiles keyed by the browser's id are held back like the named ones.
for browser in net.imput.helium company.thebrowser.Browser com.duckduckgo.macos.browser; do
    _uninstall_own_identifier_data "$lib/Application Support/$browser" "$browser" "" || exit 1
    _uninstall_data_preselect_holdback "$lib/Application Support/$browser" || exit 1
    _uninstall_data_preselect_holdback "$lib/Containers/$browser/Data" || exit 1
done
! _uninstall_data_preselect_holdback "$lib/Application Support/$id" || exit 1
# Case folds as APFS does.
_uninstall_own_identifier_data "$lib/WebKit/COM.GOOGLE.GEMINIMACOS" "$id" "" || exit 1

list=("${own[@]}" "${kept[@]:0:5}")
encoded=$(printf '%s\n' "${list[@]}" | base64 | tr -d '\n')
app_details=("Gemini|$app|$id|12|$encoded||true|false|false|||||none||||")
running_apps=() sudo_apps=() brew_cask_apps=() leftover_notes=()
total_estimated_size=12
get_path_size_kb() { printf '10\n'; }
calculate_total_size() { if [[ -n "$1" ]]; then printf '1\n'; else printf '0\n'; fi; }
drain_pending_input() { :; }
paginated_multi_select() { return 9; }
MOLE_UNINSTALL_WITH_DATA=own MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< ''
IFS='|' read -r _ _ _ _ result _ <<< "${app_details[0]}"
files=$(decode_file_list "$result" Gemini)
for path in "${own[@]}"; do
    grep -Fxq -- "$path" <<< "$files" || { echo "not selected: $path"; exit 1; }
done
for path in "${kept[@]:0:5}"; do
    ! grep -Fxq -- "$path" <<< "$files" || { echo "selected: $path"; exit 1; }
done

# The UTM container is its own identifier data and still held back.
utm=$(printf '%s\n' "$lib/Containers/com.utmapp.UTM" | base64 | tr -d '\n')
app_details=("UTM|$app|com.utmapp.UTM|12|$utm||true|false|false|||||none||||")
MOLE_UNINSTALL_WITH_DATA=own MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< ''
IFS='|' read -r _ _ _ _ result _ <<< "${app_details[0]}"
[[ "$(decode_file_list "$result" UTM)" != *"com.utmapp.UTM"* ]] || exit 1

# Ardia keeps its Chromium profiles and session inside its own bundle-ID root.
ardia="$lib/Application Support/com.ardia.browser"
ardia_cache="$lib/Caches/com.ardia.browser"
mkdir -p "$ardia/Chromium/Default" "$ardia_cache" "$HOME/Applications/Ardia.app"
touch "$ardia/session.json"
encoded_ardia=$(printf '%s\n' "$ardia" "$ardia_cache" | base64 | tr -d '\n')
for mode in own 1; do
    app_details=("Ardia|$HOME/Applications/Ardia.app|com.ardia.browser|12|$encoded_ardia||true|false|false|||||none||||")
    MOLE_UNINSTALL_WITH_DATA="$mode" MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< ''
    IFS='|' read -r _ _ _ _ result _ <<< "${app_details[0]}"
    files=$(decode_file_list "$result" Ardia)
    grep -Fxq -- "$ardia_cache" <<< "$files" || exit 1
    ! grep -Fxq -- "$ardia" <<< "$files" || exit 1
done

# --keep-data starts with none of it.
app_details=("Gemini|$app|$id|12|$encoded||true|false|false|||||none||||")
MOLE_UNINSTALL_WITH_DATA=0 MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< ''
IFS='|' read -r _ _ _ _ result _ <<< "${app_details[0]}"
[[ "$(decode_file_list "$result" Gemini)" != *"$lib/WebKit/$id"* ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Personal data to remove"* && "$output" == *"Personal data kept"* ]] || { echo "$output"; return 1; }
}

@test "the Antigravity extension directory is offered as personal data, not removed by default (#2165)" {
    run env HOME="$HOME/antigravity-review" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
id="com.google.antigravity"
app="$HOME/Applications/Antigravity.app"
cache="$HOME/Library/Caches/antigravity-updater"
dotdir="$HOME/.antigravity"
mkdir -p "$app" "$cache" "$dotdir"

encoded=$(printf '%s\n' "$cache" "$dotdir" | base64 | tr -d '\n')
app_details=("Antigravity|$app|$id|12|$encoded||true|false|false|||||none||||")
running_apps=() sudo_apps=() brew_cask_apps=() leftover_notes=()
total_estimated_size=12
get_path_size_kb() { printf '10\n'; }
calculate_total_size() { if [[ -n "$1" ]]; then printf '1\n'; else printf '0\n'; fi; }
drain_pending_input() { :; }
paginated_multi_select() { return 9; }
MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< ''
IFS='|' read -r _ _ _ _ result _ <<< "${app_details[0]}"
files=$(decode_file_list "$result" Antigravity)
grep -Fxq -- "$cache" <<< "$files" || { echo "not selected: $cache"; exit 1; }
! grep -Fxq -- "$dotdir" <<< "$files" || { echo "selected: $dotdir"; exit 1; }
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local plain
    plain=$(printf '%s' "$output" | sed $'s/\033\\[[0-9;]*m//g')
    [[ "$plain" == *"Personal data kept"* && "$plain" == *"/.antigravity"* ]] || { echo "$output"; return 1; }
}

@test "input method preview counts the selected bundle once in every data mode" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
app="$HOME/Library/Input Methods/ExampleIME.app"
cache="$HOME/Library/Caches/org.example.ime"
mkdir -p "$app" "$cache"
encoded=$(find_app_files org.example.ime ExampleIME "$app" | base64 | tr -d '\n')
running_apps=() sudo_apps=() brew_cask_apps=() leftover_notes=()
get_path_size_kb() { printf '10\n'; }
drain_pending_input() { :; }
for mode in own 0 1; do
    app_details=("ExampleIME|$app|org.example.ime|12|$encoded||true|false|false|||||none||||")
    total_estimated_size=12
    MOLE_UNINSTALL_WITH_DATA="$mode" MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< '' > "$HOME/preview"
    [[ $(grep -Fc 'Input Methods/ExampleIME.app' "$HOME/preview") -eq 1 ]] || { sed -n '1,20p' "$HOME/preview"; exit 1; }
    IFS='|' read -r _ _ _ _ selected _ <<< "${app_details[0]}"
    [[ $(decode_file_list "$selected" ExampleIME) == "$cache" && $total_estimated_size -eq 22 ]] || exit 1
done
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "system review excludes the selected input method but keeps other paths" {
    run env HOME="$BATS_TEST_TMPDIR" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
app="$HOME/Library/Input Methods/ExampleIME.app"
other="$HOME/elsewhere/ExampleIME.app"
mkdir -p "$app" "$other"
# Inject system candidates without creating files in /Library.
find_vendor_nested_app_paths() { printf '%s\n' "$app" "$other"; }
find_app_receipt_files() { printf '%s\n' /private/var/db/receipts/org.example.ime.bom; }
result=$(find_app_system_files org.example.ime ExampleIME "$HOME/Library/./Input Methods/ExampleIME.app")
! grep -Fxq -- "$app" <<< "$result" || exit 1
grep -Fxq -- "$other" <<< "$result" || exit 1
grep -Fxq -- /private/var/db/receipts/org.example.ime.bom <<< "$result" || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "a release-channel data folder is kept by a default uninstall and removed with --with-data (#2603)" {
    run env HOME="$HOME/channel-review" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
id="com.qoder.app"
app="$HOME/Applications/Qoder.app"
own="$HOME/Library/Application Support/$id"
channel="$HOME/Library/Application Support/$id.stable"
mkdir -p "$app" "$own" "$channel"
encoded=$(find_app_files "$id" Qoder "$app" | base64 | tr -d '\n')
running_apps=() sudo_apps=() brew_cask_apps=() leftover_notes=()
get_path_size_kb() { printf '10\n'; }
calculate_total_size() { if [[ -n "$1" ]]; then printf '1\n'; else printf '0\n'; fi; }
drain_pending_input() { :; }
paginated_multi_select() { return 9; }
review() {
    app_details=("Qoder|$app|$id|12|$encoded||true|false|false|||||none||||")
    total_estimated_size=12
    MOLE_UNINSTALL_WITH_DATA="$1" MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< ''
    IFS='|' read -r _ _ _ _ result _ <<< "${app_details[0]}"
    printf 'SELECTED:\n'
    decode_file_list "$result" Qoder
}
default_run=$(review own 2>&1)
selected="${default_run##*SELECTED:}"
grep -Fxq -- "$own" <<< "$selected" || { echo "own data not selected"; exit 1; }
! grep -Fxq -- "$channel" <<< "$selected" || { echo "channel folder selected by default"; exit 1; }
preview=$(printf '%s' "${default_run%%SELECTED:*}" | sed $'s/\033\\[[0-9;]*m//g')
[[ "$preview" == *"Personal data kept"* && "$preview" == *"/com.qoder.app.stable"* ]] || { echo "$default_run"; exit 1; }
with_data_run=$(review 1 2>&1)
selected="${with_data_run##*SELECTED:}"
grep -Fxq -- "$channel" <<< "$selected" || { echo "$with_data_run"; exit 1; }
[[ -d "$app" && -d "$own" && -d "$channel" ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "a default uninstall of Feishu selects its LarkShell data and --keep-data keeps it" {
    run env HOME="$HOME/feishu-review" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
support="$HOME/Library/Application Support"
own_check() { _uninstall_own_identifier_data "$1" "$2" ""; }
own_check "$support/LarkInternational" com.larksuite.larkApp || exit 1
own_check "$support/LarkShell-ka-acme1" com.dancesuite.dance.ka.acme1.mac || exit 1
! own_check "$support/LarkShell" com.larksuite.larkApp || exit 1
! own_check "$support/LarkShell-ka-acme1" com.electron.lark || exit 1
! own_check "$support/LarkShell/sdk_storage" com.electron.lark || exit 1
! own_check "$HOME/Library/WebKit/LarkShell" com.electron.lark || exit 1
id="com.electron.lark"
app="$HOME/Applications/Feishu.app"
data=("$support/LarkShell" "$support/$id.font_workaround")
cache="$HOME/Library/Caches/LarkShell"
mkdir -p "$app" "$cache" "${data[@]}" "$support/LarkInternational"
encoded=$(find_app_files "$id" Feishu "$app" | base64 | tr -d '\n')
running_apps=() sudo_apps=() brew_cask_apps=() leftover_notes=()
get_path_size_kb() { printf '10\n'; }
calculate_total_size() { if [[ -n "$1" ]]; then printf '1\n'; else printf '0\n'; fi; }
drain_pending_input() { :; }
paginated_multi_select() { return 9; }
review() {
    app_details=("Feishu|$app|$id|12|$encoded||true|false|false|||||none||||")
    total_estimated_size=12
    MOLE_UNINSTALL_WITH_DATA="$1" MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< ''
    IFS='|' read -r _ _ _ _ result _ <<< "${app_details[0]}"
    printf 'SELECTED:\n'
    decode_file_list "$result" Feishu
}
default_run=$(review own 2>&1)
selected="${default_run##*SELECTED:}"
for path in "${data[@]}" "$cache"; do
    grep -Fxq -- "$path" <<< "$selected" || { echo "not selected: $path"; echo "$default_run"; exit 1; }
done
[[ "$selected" != *LarkInternational* ]] || exit 1
[[ "${default_run%%SELECTED:*}" == *"Personal data to remove"*LarkShell* ]] || { echo "$default_run"; exit 1; }
kept_run=$(review 0 2>&1)
selected="${kept_run##*SELECTED:}"
for path in "${data[@]}"; do
    ! grep -Fxq -- "$path" <<< "$selected" || { echo "kept run selected: $path"; exit 1; }
done
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "--with-data preselects every app's personal data but holds back browser profiles and App Groups" {
    run env HOME="$HOME/with-data-review" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
one_data="$HOME/Library/Application Support/One"
one_group="$HOME/Library/Group Containers/group.com.example.one"
two_data="$HOME/Library/Preferences/com.example.two.plist"
# Upper case on purpose: APFS folds case, so the holdback must too.
two_profile="$HOME/Library/Application Support/GOOGLE/Chrome"
dia_profile="$HOME/Library/Application Support/DIA"
one_app="$HOME/Applications/One.app"
two_app="$HOME/Applications/Two.app"
mkdir -p "$one_data" "$one_group" "$two_profile" "$dia_profile/User Data/Default" "$one_app" "$two_app" "$HOME/Library/Preferences"
touch "$two_data"
one=$(printf '%s\n' "$one_data" "$one_group" | base64 | tr -d '\n')
two=$(printf '%s\n' "$two_data" "$two_profile" "$dia_profile" | base64 | tr -d '\n')
app_details=(
    "One|$one_app|com.example.one|12|$one||true|false|false|||||none||||"
    "Two|$two_app|com.example.two|12|$two||true|false|false|||||none||||"
)
running_apps=() sudo_apps=() brew_cask_apps=() leftover_notes=()
total_estimated_size=24
get_path_size_kb() { printf '10\n'; }
calculate_total_size() { if [[ -n "$1" ]]; then printf '1\n'; else printf '0\n'; fi; }
drain_pending_input() { :; }
paginated_multi_select() { return 9; }
MOLE_UNINSTALL_WITH_DATA=1 MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< ''
IFS='|' read -r _ _ _ _ result _ <<< "${app_details[0]}"
files=$(decode_file_list "$result" One)
[[ "$files" == *"$one_data"* ]] || exit 1
[[ "$files" != *"$one_group"* ]] || exit 1
IFS='|' read -r _ _ _ _ result _ <<< "${app_details[1]}"
files=$(decode_file_list "$result" Two)
[[ "$files" == *"$two_data"* ]] || exit 1
[[ "$files" != *"$two_profile"* ]] || exit 1
[[ "$files" != *"$dia_profile"* ]] || exit 1
[[ -d "$one_data" && -f "$two_data" && -d "$two_profile" ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local kept="${output##*Personal data kept:}"
    [[ "$kept" == *"group.com.example.one"* && "$kept" == *"GOOGLE/Chrome"* && "$kept" == *"Application Support/DIA"* ]] || { echo "$output"; return 1; }
    [[ "$kept" != *"Application Support/One"* && "$kept" != *"com.example.two.plist"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *", including personal data"* ]] || { echo "$output"; return 1; }
}

@test "--with-data holds back CrossOver, Whisky and OpenEmu game libraries" {
    run env HOME="$HOME/with-data-games" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
bottles="$HOME/Library/Application Support/CrossOver"
whisky="$HOME/Library/Containers/com.isaacmarovitz.Whisky"
roms="$HOME/Library/Application Support/OpenEmu"
prefs="$HOME/Library/Preferences/com.codeweavers.CrossOver.plist"
app="$HOME/Applications/CrossOver.app"
mkdir -p "$bottles/Bottles/Steam" "$whisky/Bottles" "$roms/Game Library" "$app" "$HOME/Library/Preferences"
touch "$prefs"
encoded=$(printf '%s\n' "$bottles" "$whisky" "$roms" "$prefs" | base64 | tr -d '\n')
app_details=("CrossOver|$app|com.codeweavers.CrossOver|12|$encoded||true|false|false|||||none||||")
running_apps=() sudo_apps=() brew_cask_apps=() leftover_notes=()
total_estimated_size=12
get_path_size_kb() { printf '10\n'; }
calculate_total_size() { if [[ -n "$1" ]]; then printf '1\n'; else printf '0\n'; fi; }
drain_pending_input() { :; }
paginated_multi_select() { return 9; }
MOLE_UNINSTALL_WITH_DATA=1 MOLE_DRY_RUN=1 MOLE_TEST_MODE=1 _batch_preview_and_confirm <<< ''
IFS='|' read -r _ _ _ _ result _ <<< "${app_details[0]}"
files=$(decode_file_list "$result" CrossOver)
[[ "$files" == *"$prefs"* ]] || exit 1
[[ "$files" != *"$bottles"* ]] || exit 1
[[ "$files" != *"$whisky"* ]] || exit 1
[[ "$files" != *"$roms"* ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local kept="${output##*Personal data kept:}"
    [[ "$kept" == *"CrossOver"* && "$kept" == *"Whisky"* && "$kept" == *"OpenEmu"* ]] || { echo "$output"; return 1; }
}

run_non_tty_confirmation() {
    local input_mode="$1" dry_run="${2:-0}" expected_rc=3 expected_text='interactive terminal'
    if [[ "$dry_run" == 1 ]]; then
        expected_rc=4
        expected_text='Dry run complete'
    fi
    local out="$HOME/no-tty-$input_mode-$dry_run.out"
    # No sudo or Homebrew apps are selected, so the real-mode confirmation
    # path cannot reach a password prompt even when the gate is broken.
    if ! env -u MOLE_TEST_NO_AUTH -u MOLE_TEST_MODE HOME="$HOME/no-tty-$input_mode-$dry_run" \
        PROJECT_ROOT="$PROJECT_ROOT" INPUT_MODE="$input_mode" MOLE_DRY_RUN="$dry_run" EXPECTED_RC="$expected_rc" \
        /bin/bash --noprofile --norc > "$out" 2>&1 <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/ui/menu_paginated.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
app="$HOME/Applications/Example.app"
mkdir -p "$app"
app_details=("Example|$app|com.example.app|12|||false|false|false|||||none||||")
running_apps=() sudo_apps=() brew_cask_apps=() leftover_notes=()
total_estimated_size=12
get_path_size_kb() { printf '0\n'; }
calculate_total_size() { printf '0\n'; }
drain_pending_input() { :; }
rc=0
if [[ "$INPUT_MODE" == null ]]; then
    _batch_preview_and_confirm < /dev/null || rc=$?
else
    printf 'n\n' | _batch_preview_and_confirm || rc=$?
fi
printf 'RC=%s\n' "$rc"
[[ $rc -eq $EXPECTED_RC ]] || exit 1
[[ -d "$app" ]] || exit 1
SH
    then
        cat "$out"
        return 1
    fi
    grep -Fq "$expected_text" "$out" || { cat "$out"; return 1; }
}

@test "real uninstall preview refuses /dev/null without a terminal" {
    run_non_tty_confirmation null
}

@test "real uninstall preview refuses a piped n without a terminal" {
    run_non_tty_confirmation piped
}

@test "dry-run uninstall preview without a terminal ends cleanly after the plan" {
    run_non_tty_confirmation null 1
    run_non_tty_confirmation piped 1
}

@test "with-data emulator holdbacks stay selectable and ordinary data stays selected" {
    run env HOME="$HOME/emulator-holdbacks" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
for name in Dolphin PCSX2 RetroArch PrismLauncher Minecraft Citra Cemu Ryujinx PPSSPP RPCS3 MultiMC ATLauncher; do
    path="$HOME/Library/Application Support/$name"
    mkdir -p "$path"
    found=$(find_app_files "org.example.$name" "$name")
    grep -Fx "$path" <<< "$found" || exit 1
    _uninstall_data_preselect_holdback "$path" || exit 1
    _uninstall_data_preselect_holdback "$path/saves" || exit 1
    if _uninstall_data_preselect_holdback "$path-backup"; then exit 1; fi
done
if _uninstall_data_preselect_holdback "$HOME/Library/Application Support/ExampleChat"; then exit 1; fi
files=$(printf '%s\n' "$HOME/Library/Application Support/PCSX2" "$HOME/Library/Application Support/ExampleChat")
encoded=$(printf '%s' "$files" | base64 | tr -d '\n')
_review_original_details=("PCSX2|$HOME/Applications/PCSX2.app|net.pcsx2.PCSX2|1|$encoded|")
_review_personal_paths=() _review_selected_paths=() _review_auto_files=() _review_personal_files=() _review_app_sizes=()
calculate_total_size() { printf '1\n'; }
MOLE_UNINSTALL_WITH_DATA=1 _uninstall_prepare_data_review
[[ "${_review_personal_paths[*]}" == *PCSX2* ]] || exit 1
[[ "${_review_selected_paths[*]}" != *PCSX2* ]] || exit 1
[[ "${_review_selected_paths[*]}" == *ExampleChat* ]] || exit 1
_review_selected_paths+=("$HOME/Library/Application Support/PCSX2")
_uninstall_apply_data_selection
[[ "$(decode_file_list "$(cut -d '|' -f 5 <<< "${app_details[0]}")" PCSX2)" == *PCSX2* ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "--with-data holds back Godot's folder with the saves of every Godot game" {
    run env HOME="$HOME/godot-holdback" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
godot="$HOME/Library/Application Support/Godot"
mkdir -p "$godot/app_userdata/Example Game" "$HOME/Library/Application Support/ExampleChat"
# A row find_app_files really emits for the app.
grep -Fx "$godot" <<< "$(find_app_files org.godotengine.godot Godot)" || exit 1
for path in "$godot" "$godot/app_userdata/Example Game"; do
    _uninstall_data_preselect_holdback "$path" || { echo "selected: $path"; exit 1; }
done
if _uninstall_data_preselect_holdback "$godot-backup"; then exit 1; fi
files=$(printf '%s\n' "$godot" "$HOME/Library/Application Support/ExampleChat")
encoded=$(printf '%s' "$files" | base64 | tr -d '\n')
_review_original_details=("Godot|$HOME/Applications/Godot.app|org.godotengine.godot|1|$encoded|")
_review_personal_paths=() _review_selected_paths=() _review_auto_files=() _review_personal_files=() _review_app_sizes=()
calculate_total_size() { printf '1\n'; }
MOLE_UNINSTALL_WITH_DATA=1 _uninstall_prepare_data_review
# Still listed, so D can select it.
[[ "${_review_personal_paths[*]}" == *"Application Support/Godot"* ]] || exit 1
[[ "${_review_selected_paths[*]}" != *"Application Support/Godot"* ]] || exit 1
[[ "${_review_selected_paths[*]}" == *ExampleChat* ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "--with-data holds back UTM and VirtualBuddy virtual machine libraries" {
    run env HOME="$HOME/vm-holdbacks" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
utm="$HOME/Library/Containers/com.utmapp.UTM"
buddy="$HOME/Library/Application Support/VirtualBuddy"
mkdir -p "$utm/Data/Documents/Linux.utm" "$buddy/Linux.vbvm" "$HOME/Library/Application Support/ExampleChat"
# Both are rows find_app_files really emits for these apps.
grep -Fx "$utm" <<< "$(find_app_files com.utmapp.UTM UTM)" || exit 1
grep -Fx "$buddy" <<< "$(find_app_files codes.rambo.VirtualBuddy VirtualBuddy)" || exit 1
for path in "$utm" "$utm/Data/Documents/Linux.utm" "$buddy" "$buddy/Linux.vbvm"; do
    _uninstall_data_preselect_holdback "$path" || { echo "selected: $path"; exit 1; }
done
if _uninstall_data_preselect_holdback "$utm-backup"; then exit 1; fi
if _uninstall_data_preselect_holdback "$buddy-backup"; then exit 1; fi
files=$(printf '%s\n' "$utm" "$HOME/Library/Application Support/ExampleChat")
encoded=$(printf '%s' "$files" | base64 | tr -d '\n')
_review_original_details=("UTM|$HOME/Applications/UTM.app|com.utmapp.UTM|1|$encoded|")
_review_personal_paths=() _review_selected_paths=() _review_auto_files=() _review_personal_files=() _review_app_sizes=()
calculate_total_size() { printf '1\n'; }
MOLE_UNINSTALL_WITH_DATA=1 _uninstall_prepare_data_review
[[ "${_review_personal_paths[*]}" == *com.utmapp.UTM* ]] || exit 1
[[ "${_review_selected_paths[*]}" != *com.utmapp.UTM* ]] || exit 1
[[ "${_review_selected_paths[*]}" == *ExampleChat* ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "--with-data holds back the legacy LM Studio home with its models and chats" {
    run env HOME="$HOME/lmstudio-holdback" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SH'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
legacy="$HOME/.cache/lm-studio"
mkdir -p "$legacy/models/example" "$HOME/Library/Application Support/ExampleChat"
# LM Studio 0.3.5 and earlier kept models, presets and chats here, and
# find_app_files really emits it for the app.
grep -Fx "$legacy" <<< "$(find_app_files com.lmstudio.lmstudio "LM Studio")" || exit 1
for path in "$legacy" "$legacy/models"; do
    _uninstall_data_preselect_holdback "$path" || { echo "selected: $path"; exit 1; }
done
if _uninstall_data_preselect_holdback "$legacy-backup"; then exit 1; fi
files=$(printf '%s\n' "$legacy" "$HOME/Library/Application Support/ExampleChat")
encoded=$(printf '%s' "$files" | base64 | tr -d '\n')
_review_original_details=("LM Studio|$HOME/Applications/LM Studio.app|com.lmstudio.lmstudio|1|$encoded|")
_review_personal_paths=() _review_selected_paths=() _review_auto_files=() _review_personal_files=() _review_app_sizes=()
calculate_total_size() { printf '1\n'; }
MOLE_UNINSTALL_WITH_DATA=1 _uninstall_prepare_data_review
# Still listed, so D can select it.
[[ "${_review_personal_paths[*]}" == *.cache/lm-studio* ]] || exit 1
[[ "${_review_selected_paths[*]}" != *.cache/lm-studio* ]] || exit 1
[[ "${_review_selected_paths[*]}" == *ExampleChat* ]] || exit 1
SH
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "without Full Disk Access, other apps' container rows are listed unmeasured" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"
stub="$HOME/du-stub"; log="$HOME/du.log"
rm -rf "$stub" "$log"; mkdir -p "$stub"
cat > "$stub/du" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$log"
printf '8\t%s\n' "\${@: -1}"
STUB
chmod +x "$stub/du"
PATH="$stub:$PATH"
container="$HOME/Library/Containers/com.example.review"
group="$HOME/Library/Group Containers/group.example.review"
support="$HOME/Library/Application Support/ExampleReview"
mkdir -p "$container/Data" "$group/Data" "$support"
files=$(printf '%s\n%s\n%s' "$container" "$group" "$support")

MOLE_HAS_FDA=0
[[ "$(_uninstall_measure_preview_path_line "$container")" != *"· "* ]] || exit 1
[[ "$(_uninstall_measure_preview_path_line "$group")" != *"· "* ]] || exit 2
[[ "$(calculate_total_size "$files")" == 8 ]] || exit 3
[[ "$(_uninstall_measure_preview_path_line "$support")" == *"· "* ]] || exit 4
if grep -F -e "Containers" "$log"; then exit 5; fi

: > "$log"; MOLE_HAS_FDA=unknown
[[ "$(calculate_total_size "$files")" == 8 ]] || exit 6
if grep -F -e "Containers" "$log"; then exit 7; fi

# Through the real sink: the row still goes, its log size reads unknown, and
# only an uninstall skips the probe.
export MOLE_DELETE_LOG="$HOME/deletions.log"
: > "$log"; : > "$MOLE_DELETE_LOG"; MOLE_HAS_FDA=0
MOLE_UNINSTALL_MODE=1 MOLE_DELETE_MODE=permanent mole_delete "$container" false || exit 8
[[ ! -e "$container" ]] || exit 9
if grep -F -e "Containers" "$log"; then exit 10; fi
grep -F "$container" "$MOLE_DELETE_LOG" | grep -qF unknown || exit 15
MOLE_DELETE_MODE=permanent mole_delete "$group" false || exit 11
[[ ! -e "$group" ]] || exit 16
grep -qF "Group Containers" "$log" || exit 12
mkdir -p "$container/Data" "$group/Data"

: > "$log"; MOLE_HAS_FDA=1
[[ "$(calculate_total_size "$files")" == 24 ]] || exit 13
[[ "$(grep -c "Containers" "$log")" == 2 ]] || exit 14
echo ok
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"ok"* ]]
}

@test "Orion and WebKit browser stores are held back in own mode, batch preselect is order-independent, and embedded ids load lazily" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/uninstall/batch.sh"

# 1. Orion + WebKit/HTTPStorages/Cookies holdbacks
mkdir -p \
    "$HOME/Library/Application Support/Orion" \
    "$HOME/Library/Application Support/com.kagi.kagimacos" \
    "$HOME/Library/WebKit/com.kagi.kagimacos" \
    "$HOME/Library/HTTPStorages/com.kagi.kagimacos" \
    "$HOME/Library/Cookies"
: > "$HOME/Library/Cookies/com.kagi.kagimacos.binarycookies"

for p in \
    "$HOME/Library/Application Support/Orion" \
    "$HOME/Library/Application Support/com.kagi.kagimacos" \
    "$HOME/Library/WebKit/com.kagi.kagimacos" \
    "$HOME/Library/HTTPStorages/com.kagi.kagimacos" \
    "$HOME/Library/Cookies/com.kagi.kagimacos.binarycookies"; do
    _uninstall_data_preselect_holdback "$p" || { echo "expected holdback for $p"; exit 1; }
done

# 2. Batch preselect is order-independent in own mode and embedded bundle ids stay lazy
embedded_calls=0
_mole_uninstall_embedded_bundle_ids() { embedded_calls=$((embedded_calls + 1)); }
shared_path="$HOME/Library/Application Support/com.example.second"
mkdir -p "$shared_path"
encoded=$(printf '%s' "$shared_path" | base64 | tr -d '\n')
_review_original_details=(
    "FirstApp|$HOME/Applications/FirstApp.app|com.example.first|1|$encoded|"
    "SecondApp|$HOME/Applications/SecondApp.app|com.example.second|1|$encoded|"
)
_review_personal_paths=() _review_selected_paths=() _review_auto_files=() _review_personal_files=() _review_app_sizes=()
calculate_total_size() { printf '1\n'; }
MOLE_UNINSTALL_WITH_DATA=own _uninstall_prepare_data_review
[[ "$embedded_calls" -eq 0 ]] || { echo "embedded ids called $embedded_calls times"; exit 2; }
[[ "${_review_selected_paths[*]}" == *"$shared_path"* ]] || { echo "selected: ${_review_selected_paths[*]}"; exit 3; }
echo ok
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"ok"* ]]
}
