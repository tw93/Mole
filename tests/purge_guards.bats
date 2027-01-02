#!/usr/bin/env bats

load helpers/common
load helpers/purge

setup_file() {
	export MOLE_PURGE_YES=1
	mole_test_setup_home purge-guards-home
}

teardown_file() {
	mole_test_teardown_home
}

setup() {
	purge_test_setup_case
}

assert_purge_final_owner_guard() {
    run env HOME="$BATS_TEST_TMPDIR/purge-home" PROJECT_ROOT="$PROJECT_ROOT" \
        scenario="$1" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
HOME=$(cd "$HOME" && pwd -P)
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture_project="$HOME/projects/app"
fixture_entry="$fixture_project/node_modules"
mkdir -p "$fixture_entry/pkg"
printf '{}' > "$fixture_project/package.json"
printf '{}' > "$fixture_project/package-lock.json"
printf payload > "$fixture_entry/pkg/index.js"
touch -t 202001010000 "$fixture_entry/pkg/index.js"
printf '{}' > "$fixture_entry/.package-lock.json"
touch -t 202001020000 "$fixture_entry/.package-lock.json"
touch -t 202001020000 "$fixture_entry" "$fixture_entry/pkg"
PURGE_SEARCH_PATHS=("$HOME/projects")
purge_node_project_running() {
    echo PROJECT_PROBE >&2
    [[ "$scenario" != initial-running ]] || return 0
    if [[ -f "$HOME/started" ]]; then
        case "$scenario" in
            final-running) return 0 ;;
            final-unknown) return 2 ;;
            final-signal) return 130 ;;
        esac
    fi
    return 1
}
# Keep the real activity classifier and real bounded find. Switch owner state
# during the real activity walk, which must precede the final owner probe.
eval "$(declare -f run_with_timeout | sed '1s/run_with_timeout/_original_timeout/')"
run_with_timeout() {
    if [[ "${2:-}" == find && "$*" == *' -mtime '* ]]; then
        echo ACTIVITY_SCAN >&2
        touch "$HOME/started"
    fi
    _original_timeout "$@"
}
_MOLE_PURGE_FINAL_ACTIVITY_STATE=old
_mole_snapshot_path_identity "$HOME/projects"
_MOLE_PURGE_FINAL_SCAN_ROOT="$HOME/projects"
_MOLE_PURGE_FINAL_SCAN_ROOT_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL="$_MOLE_PURGE_FINAL_SCAN_ROOT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_mole_snapshot_path_identity "$fixture_entry"
_MOLE_PURGE_FINAL_EXPECTED_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_EXPECTED_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_EXPECTED_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_MOLE_SAFE_REMOVE_FINAL_GUARD=_mole_purge_final_remove_guard
rc=0
safe_remove "$fixture_entry" true 1 '' "$_MOLE_PURGE_FINAL_EXPECTED_PARENT" "$_MOLE_PURGE_FINAL_EXPECTED_PARENT_ID" "$_MOLE_PURGE_FINAL_EXPECTED_TARGET_ID" || rc=$?
case "$scenario" in
    idle) [[ ! -e "$fixture_entry" && "$rc" == 0 ]] || exit 1 ;;
    *) [[ -d "$fixture_entry" && "$rc" != 0 ]] || exit 1 ;;
esac
if [[ "$scenario" == final-signal ]]; then
    [[ "$rc" == 130 ]] || exit 1
fi
[[ "$scenario" == initial-running || -f "$HOME/started" ]] || exit 1
printf 'PASS\n'
EOF
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *PASS* ]]
}


_purge_unit_flow_script() {
	cat <<'EOF_FLOW'
# These tests judge walk coverage. The open-file and authored-content probes
# run under the scan deadline and an unknown answer keeps a target silently, so
# on a loaded CI runner one candidate went missing at random; the probes have
# their own tests.
purge_artifact_in_use() { return 1; }
purge_artifact_has_authored_content() { return 1; }
get_dir_size_kb() { echo 4; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
purge_target_activity_still_safe() { return 0; }
safe_remove() { printf 'REMOVE:%s\n' "$1"; }
export MOLE_DRY_RUN=1
clean_rc=0
clean_project_artifacts </dev/null || clean_rc=$?
printf 'RC=%s OUTCOME=%s\n' "$clean_rc" "$PURGE_RUN_OUTCOME"
EOF_FLOW
}

@test "purge falls back to child units when a container root times out and keeps completed siblings (#1666)" {
	local root="$HOME/sites-1666"
	local name
	for name in a-fast b-slow c-fast; do
		mkdir -p "$root/$name/node_modules"
		touch "$root/$name/package.json"
	done
	local stub="$HOME/find-1666-slow"
	cat > "$stub" <<'STUB'
#!/bin/bash
# A walk that enters b-slow never finishes in time: the child walk itself, or
# any deep walk started at the container root.
if [[ "$1" == "$ROOT/b-slow" ]]; then exec /bin/sleep 20; fi
if [[ "$1" == "$ROOT" && " $* " != *" -maxdepth 1 "* ]]; then exec /bin/sleep 20; fi
exec /usr/bin/find "$@"
STUB
	chmod +x "$stub"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" STUB="$stub" FLOW="$(_purge_unit_flow_script)" \
		MO_USE_FIND=1 MO_PURGE_SCAN_TIMEOUT_SEC=3 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
_MOLE_PURGE_FIND="$STUB"  # route the purge walk through the stub
PURGE_SEARCH_PATHS=("$ROOT")
get_optimal_parallel_jobs() { echo 2; }
eval "$FLOW"
EOF

	rm -rf "$root" "$stub"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/a-fast/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/c-fast/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/b-slow/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Skipped 1 project scan root because scanning did not complete"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"~/sites-1666/b-slow"*"(status 124)"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"OUTCOME=incomplete"* ]] || { echo "$output"; return 1; }
}

@test "purge scans a container root that completes as one unit with one find call (#1666)" {
	local root="$HOME/sites-1666-calls"
	mkdir -p "$root/a/node_modules" "$root/b/.cache"
	touch "$root/a/package.json" "$root/b/package.json"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n' > "$root/b/.cache/CACHEDIR.TAG"
	local stub="$HOME/find-1666-calls" log="$HOME/find-1666-calls.log"
	cat > "$stub" <<'STUB'
#!/bin/bash
printf '%s\t%s\n' "$1" "$*" >> "$LOG"
exec /usr/bin/find "$@"
STUB
	chmod +x "$stub"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" STUB="$stub" LOG="$log" FLOW="$(_purge_unit_flow_script)" \
		MO_USE_FIND=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
_MOLE_PURGE_FIND="$STUB"  # route the purge walk through the stub
PURGE_SEARCH_PATHS=("$ROOT")
eval "$FLOW"
EOF

	local root_calls a_calls b_calls root_deep
	root_calls=$(awk -F'\t' -v r="$root" '$1 == r' "$log" | wc -l | tr -d ' ')
	root_deep=$(awk -F'\t' -v r="$root" '$1 == r && $2 !~ / -maxdepth 1 /' "$log" | wc -l | tr -d ' ')
	a_calls=$(awk -F'\t' -v r="$root/a" '$1 == r' "$log" | wc -l | tr -d ' ')
	b_calls=$(awk -F'\t' -v r="$root/b" '$1 == r' "$log" | wc -l | tr -d ' ')
	rm -rf "$root" "$stub" "$log"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/a/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/b/.cache"* ]] || { echo "$output"; return 1; }
	[[ "$root_calls" == 1 && "$root_deep" == 1 ]] || { echo "ROOT=$root_calls DEEP=$root_deep"; return 1; }
	[[ "$a_calls" == 0 && "$b_calls" == 0 ]] || { echo "A=$a_calls B=$b_calls"; return 1; }
}

@test "purge keeps target and CACHEDIR.TAG depth coverage when walking scan units (#1666)" {
	# Cargo's own tag: a bare tag proves nothing under a name that is no target.
	local sig=$'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.'
	local box="$HOME/parity-1666"
	local container="$box/container" project="$box/project"
	# Container root: targets at depth 1, 2, 6 and 7; tags at depth 2, 3, 7 and 8.
	mkdir -p "$container/node_modules" "$container/x/node_modules" \
		"$container/x/a/b/c/d/node_modules" "$container/x/a/b/c/d/e/node_modules" \
		"$container/t" "$container/x/k" "$container/x/a/b/c/d/cachy" "$container/x/a/b/c/d/e/cachy"
	touch "$container/x/package.json"
	printf '%s\n' "$sig" > "$container/t/CACHEDIR.TAG"
	printf '%s\n' "$sig" > "$container/x/k/CACHEDIR.TAG"
	printf '%s\n' "$sig" > "$container/x/a/b/c/d/cachy/CACHEDIR.TAG"
	printf '%s\n' "$sig" > "$container/x/a/b/c/d/e/cachy/CACHEDIR.TAG"
	# Project root: direct-child target, tags at depth 1 and 2.
	mkdir -p "$project/node_modules" "$project/c"
	touch "$project/package.json"
	printf '%s\n' "$sig" > "$project/CACHEDIR.TAG"
	printf '%s\n' "$sig" > "$project/c/CACHEDIR.TAG"

	# Force a timeout on the second pass so child units exercise shifted depth
	# limits. This checks coverage, not elapsed time: leave the ordinary scans
	# their normal budget instead of racing a two-second deadline under CI load.
	local stub="$HOME/find-1666-parity"
	cat > "$stub" <<'STUB'
#!/bin/bash
printf '%s\n' "$1" >> "$BOX/walks-$FALLBACK"
if [[ "$FALLBACK" == 1 && "$1" == "$BOX/container" && " $* " != *" -maxdepth 1 "* && " $* " != *" -maxdepth 0 "* ]]; then
	exit 124
fi
exec /usr/bin/find "$@"
STUB
	chmod +x "$stub"

	local expected="container/x/a/b/c/d/cachy,container/x/a/b/c/d/node_modules,container/x/k,container/x/node_modules,project/c,project/node_modules"
	local fallback removed
	for fallback in 0 1; do
		run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BOX="$box" STUB="$stub" FALLBACK="$fallback" FLOW="$(_purge_unit_flow_script)" \
			MO_USE_FIND=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
_MOLE_PURGE_FIND="$STUB"  # route the purge walk through the stub
PURGE_SEARCH_PATHS=("$BOX/container" "$BOX/project")
eval "$FLOW"
EOF
		[ "$status" -eq 0 ] || { echo "$output"; rm -rf "$box" "$stub"; return 1; }
		removed=$(printf '%s\n' "$output" | sed -n "s|^REMOVE:$box/||p" | LC_ALL=C sort | paste -sd, -)
		[[ "$removed" == "$expected" ]] || { echo "FALLBACK=$fallback GOT=$removed"; echo "$output"; rm -rf "$box" "$stub"; return 1; }
		[[ "$output" != *"Skipped"* ]] || { echo "$output"; rm -rf "$box" "$stub"; return 1; }
	done
	grep -Fxq -- "$container/x" "$box/walks-1" || { rm -rf "$box" "$stub"; return 1; }
	rm -rf "$box" "$stub"
}

@test "purge never offers a CACHEDIR.TAG directory inside a depth-one .git or Library (#1666)" {
	# Cargo's own tag, so only the prune can keep these folders out.
	local sig=$'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.'
	local root="$HOME/git-tag-1666"
	mkdir -p "$root/node_modules" "$root/Library/cache"
	touch "$root/package.json"
	git -C "$root" init -q
	mkdir -p "$root/.git/lfs-cache"
	printf '%s\n' "$sig" > "$root/.git/lfs-cache/CACHEDIR.TAG"
	printf '%s\n' "$sig" > "$root/Library/cache/CACHEDIR.TAG"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" FLOW="$(_purge_unit_flow_script)" \
		MO_USE_FIND=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$ROOT")
eval "$FLOW"
EOF

	rm -rf "$root"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/.git/"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/Library/"* ]] || { echo "$output"; return 1; }
}

@test "purge container expansion keeps the root's safety rules for its children (#1666)" {
	local root="$HOME/expand-safety-1666"
	local outside="$HOME/outside-1666"
	mkdir -p "$root/node_modules" "$root/ok/node_modules" "$root/OnlineOnly/app/node_modules" \
		"$outside/app/node_modules"
	touch "$root/ok/package.json" "$root/OnlineOnly/app/package.json" "$outside/app/package.json"
	ln -s "$outside" "$root/linked"
	local stub="$HOME/find-1666-dataless" log="$HOME/find-1666-dataless.log"
	# A real dataless flag needs a File Provider; the stub turns the flag into a
	# name match on OnlineOnly and records where every walk started. The deep
	# walk of the root never finishes, so the root falls back to child units.
	cat > "$stub" <<'STUB'
#!/bin/bash
printf '%s\n' "$1" >> "$LOG"
if [[ "$1" == "$ROOT" && " $* " != *" -maxdepth 1 "* && " $* " != *" -maxdepth 0 "* ]]; then exec /bin/sleep 20; fi
args=()
while [[ $# -gt 0 ]]; do
	if [[ "$1" == "-flags" && "${2:-}" == "+dataless" ]]; then
		args+=(-name OnlineOnly)
		shift 2
		continue
	fi
	args+=("$1")
	shift
done
exec /usr/bin/find "${args[@]}"
STUB
	chmod +x "$stub"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" STUB="$stub" LOG="$log" FLOW="$(_purge_unit_flow_script)" \
		MO_USE_FIND=1 MO_PURGE_SCAN_TIMEOUT_SEC=2 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
_MOLE_PURGE_FIND="$STUB"  # route the purge walk through the stub
PURGE_SEARCH_PATHS=("$ROOT")
eval "$FLOW"
EOF

	local starts
	starts=$(cat "$log" 2> /dev/null || true)
	rm -rf "$root" "$outside" "$stub" "$log"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/ok/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"OnlineOnly"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"$outside"* && "$output" != *"REMOVE:$root/linked"* ]] || { echo "$output"; return 1; }
	[[ "$starts" == *"$root/ok"* ]] || { echo "$starts"; return 1; }
	[[ "$starts" != *"$root/OnlineOnly"* && "$starts" != *"$root/linked"* ]] || { echo "$starts"; return 1; }
	[[ "$starts" != *"$root/node_modules"* ]] || { echo "$starts"; return 1; }
}

@test "purge removes every scan unit temp file when one unit is cancelled (#1666)" {
	local box="$HOME/cancel-1666"
	local root="$box/sites"
	local name
	for name in a b c d; do
		mkdir -p "$root/$name/node_modules"
		touch "$root/$name/package.json"
	done
	mkdir -p "$box/tmp"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" TMPDIR="$box/tmp" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$ROOT")
get_optimal_parallel_jobs() { echo 2; }
scan_purge_targets() {
	local unit="${4:-$1}"
	printf '%s/node_modules\n' "$unit" > "$2"
	: > "$2.targets"; : > "$2.verified"; : > "$2.verified.probes"
	[[ "$unit" == "$ROOT" ]] && return 124
	printf '%s\n' "$unit" >> "$HOME/cancel-1666-units"
	[[ "$unit" == "$ROOT/b" ]] && return 130
	# The peer is still running when b is cancelled.
	sleep 1
	return 0
}
safe_remove() { printf 'UNEXPECTED_REMOVE:%s\n' "$1"; }
export MOLE_DRY_RUN=1
clean_rc=0
clean_project_artifacts </dev/null || clean_rc=$?
printf 'RC=%s\n' "$clean_rc"
printf 'UNITS=%s\n' "$(paste -sd, "$HOME/cancel-1666-units")"
# mole.registry.* is the process-wide temp registry that bin/purge.sh removes on exit.
printf 'LEFT=%s\n' "$(find "$TMPDIR" -type f ! -name 'mole.registry.*' | wc -l | tr -d ' ')"
EOF

	rm -rf "$box" "$HOME/cancel-1666-units"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"RC=130"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"LEFT=0"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"UNEXPECTED_REMOVE"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"UNITS="*"$root/a"* && "$output" == *"UNITS="*"$root/b"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"$root/c"* && "$output" != *"$root/d"* ]] || { echo "$output"; return 1; }
}

@test "purge reports container children left unscanned at the root cap by path (#1666)" {
	local root="$HOME/cap-1666"
	local name
	for name in a b c; do
		mkdir -p "$root/$name/node_modules"
		touch "$root/$name/package.json"
	done

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" FLOW="$(_purge_unit_flow_script)" \
		MO_PURGE_SCAN_TIMEOUT_SEC=2 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
mkdir -p "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$ROOT")
get_optimal_parallel_jobs() { echo 1; }
# The root's single scan times out at once. One job and a 2 s budget give its
# fallback a 2 s cap. Unit a takes 2.5 s, so the cap has expired before b and
# c can start.
scan_purge_targets() {
	local unit="${4:-$1}"
	[[ "$unit" == "$ROOT" ]] && return 124
	printf '%s %s\n' "${unit##*/}" "$MO_PURGE_SCAN_TIMEOUT_SEC" >> "$HOME/cap-1666-units"
	sleep 2.5
	printf '%s/node_modules\n' "$unit" > "$2"
}
eval "$FLOW"
printf 'UNITS=%s\n' "$(paste -sd, "$HOME/cap-1666-units")"
EOF

	rm -rf "$root" "$HOME/cap-1666-units"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REMOVE:$root/a/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/b/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REMOVE:$root/c/node_modules"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"UNITS=a 2" ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Skipped 2 project scan roots because scanning did not complete"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"~/cap-1666/b"*"(status 124)"*"~/cap-1666/c"*"(status 124)"* ]] || { echo "$output"; return 1; }
	local listed
	listed=$(printf '%s\n' "$output" | grep -c '(status ' || true)
	[[ "$listed" == 2 ]] || { echo "$output"; return 1; }
}

@test "purge stops running scan units when a later root listing is interrupted (#1666)" {
	local box="$HOME/listing-signal-1666"
	mkdir -p "$box/first/a/node_modules" "$box/second/b/node_modules" "$box/tmp"
	touch "$box/first/a/package.json" "$box/second/b/package.json"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BOX="$box" TMPDIR="$box/tmp" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$BOX/first" "$BOX/second")
get_optimal_parallel_jobs() { echo 2; }
scan_purge_targets() {
	[[ "${4:-$1}" == "$1" ]] && return 124
	printf '%s/node_modules\n' "${4:-$1}" > "$2"
	: > "$2.verified"
	sleep 3
	touch "$BOX/unit-finished"
}
_purge_list_scan_units() {
	if [[ "$1" == "$BOX/second" ]]; then
		sleep 0.3
		return 130
	fi
	_PURGE_SCAN_UNITS=("$1/a")
}
rc=0
clean_project_artifacts </dev/null || rc=$?
printf 'RC=%s\n' "$rc"
sleep 3.5
printf 'FINISHED=%s\n' "$([[ -e "$BOX/unit-finished" ]] && echo yes || echo no)"
printf 'LEFT=%s\n' "$(find "$TMPDIR" -type f ! -name 'mole.registry.*' | wc -l | tr -d ' ')"
EOF

	rm -rf "$box"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"RC=130"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"FINISHED=no"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"LEFT=0"* ]] || { echo "$output"; return 1; }
}

@test "purge prints at most ten skipped child paths and keeps the full count (#1666)" {
	local root="$HOME/many-skipped-1666"
	local i
	for i in 01 02 03 04 05 06 07 08 09 10 11 12 13; do
		mkdir -p "$root/p$i/node_modules"
		touch "$root/p$i/package.json"
	done

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ROOT="$root" FLOW="$(_purge_unit_flow_script)" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$ROOT")
scan_purge_targets() { : > "$2"; return 124; }
eval "$FLOW"
EOF

	rm -rf "$root"
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"Skipped 13 project scan roots because scanning did not complete"* ]] || { echo "$output"; return 1; }
	local listed
	listed=$(printf '%s\n' "$output" | grep -c '(status 124)' || true)
	[[ "$listed" == 10 ]] || { echo "$output"; return 1; }
	[[ "$output" == *"~/many-skipped-1666/p10"*"(status 124)"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"~/many-skipped-1666/p11"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"and 3 more"* ]] || { echo "$output"; return 1; }
}

@test "purge node_modules proves npm pnpm and yarn installs and preserves scan uncertainty" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_project_running() { return 1; }
for pair in 'package-lock.json:.package-lock.json' 'pnpm-lock.yaml:.modules.yaml' 'yarn.lock:.yarn-integrity' 'yarn.lock:.yarn-state.yml'; do
    project="$HOME/www/${pair#*:}"
    mkdir -p "$project/node_modules/example" "$project/node_modules/.cache/tool"
    touch "$project/package.json" "$project/${pair%%:*}"
    touch -t 202001010000 "$project/node_modules/example/index.js"
    touch -t 202001020000 "$project/node_modules/${pair#*:}"
    touch "$project/node_modules/.cache/tool/rebuildable"
    rc=0
    is_protected_purge_artifact "$project/node_modules" || rc=$?
    [[ $rc -eq 1 ]] || exit 1
    selected=$(printf '%s\n' "$project/node_modules" | filter_protected_artifacts)
    [[ "$selected" == "$project/node_modules" ]] || exit 1
done
for probe_status in 124 1 143; do
    run_with_timeout() { return "$probe_status"; }
    rc=0
    purge_node_modules_is_protected "$project/node_modules" || rc=$?
    if [[ $probe_status -eq 143 ]]; then [[ $rc -eq 143 ]]; else [[ $rc -eq 2 ]]; fi
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge node project process checks distinguish cwd arguments and incomplete visibility" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project="$HOME/www/name[1]"
# Each mode is a later second, so it reaches lsof instead of the last listing.
unset SECONDS
SECONDS=0
for mode in cwd args idle error partial signal; do
    SECONDS=$((SECONDS + 1))
    run_with_timeout() {
        shift
        if [[ "$1" == /usr/sbin/lsof ]]; then
            case "$mode" in
                cwd) printf 'p123\nfcwd\nn%s/src\n' "$project" ;;
                error) return 1 ;;
                partial) printf 'p123\nfcwd\nn/unrelated\n'; echo 'lsof: incomplete visibility' >&2 ;;
                signal) return 143 ;;
                *) printf 'p123\nfcwd\nn/unrelated\n' ;;
            esac
        else
            [[ "$1" == pgrep && "${!#}" == *'name\[1\]'* ]] || return 2
            [[ "$mode" == args ]]
        fi
    }
    rc=0
    purge_node_project_running "$project" || rc=$?
    case "$mode" in
        cwd|args) [[ $rc -eq 0 ]] ;;
        idle) [[ $rc -eq 1 ]] ;;
        error|partial) [[ $rc -eq 2 ]] ;;
        signal) [[ $rc -eq 143 ]] ;;
    esac
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge node project process check sees a real process in a non-ASCII project under LC_ALL=C" {
    local project="$HOME/www/项目 é"
    mkdir -p "$project"
    (cd "$project" && exec sleep 30) &
    local holder=$!
    sleep 0.3
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" LC_ALL=C \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$(cd "$PROJECT_PATH" && /bin/pwd -P)" || rc=$?
echo "RC=$rc"
SCRIPT
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check ignores Mole's own process tree" {
    local project="$HOME/www/own-tree"
    mkdir -p "$project"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project=$(cd "$PROJECT_PATH" && /bin/pwd -P)
# Started from the project, as `cd project && mo purge` is.
cd "$project"
rc=0
purge_node_project_running "$project" || rc=$?
echo "SELF_CWD_RC=$rc"
# A worker of this run walking the project and naming it in its arguments.
(cd "$project" && exec /bin/sh -c 'sleep 8; : '"$project"'/dist') &
worker=$!
sleep 0.3
cd /
rc=0
purge_node_project_running "$project" || rc=$?
echo "WORKER_RC=$rc"
kill "$worker" 2> /dev/null || true
wait "$worker" 2> /dev/null || true
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SELF_CWD_RC=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"WORKER_RC=1"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check still sees an outside process with the same cwd" {
    local project="$HOME/www/outside-holder"
    mkdir -p "$project"
    (cd "$project" && exec sleep 30) &
    local holder=$!
    sleep 0.3
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project=$(cd "$PROJECT_PATH" && /bin/pwd -P)
cd "$project"
rc=0
purge_node_project_running "$project" || rc=$?
echo "RC=$rc"
SCRIPT
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check sees a real process in a path holding a backslash" {
    local name project holder
    for name in 'bs\x' '项\目'; do
        project="$HOME/www/$name"
        mkdir -p "$project"
        (cd "$project" && exec sleep 30) &
        holder=$!
        sleep 0.3
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" LC_ALL=C \
            /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$(cd "$PROJECT_PATH" && /bin/pwd -P)" || rc=$?
echo "RC=$rc"
SCRIPT
        kill "$holder" 2> /dev/null || true
        wait "$holder" 2> /dev/null || true
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"RC=0"* ]] || { echo "$name: $output"; return 1; }
    done
}

@test "purge node project process check counts a non-shell ancestor as the project running" {
    local project="$HOME/www/electron-app"
    mkdir -p "$project"
    cat > "$HOME/probe.sh" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$(cd "$PROJECT_PATH" && /bin/pwd -P)" || rc=$?
echo "RC=$rc"
SCRIPT
    # A dev app in the project whose integrated terminal moved away and runs Mole.
    cat > "$HOME/launch.sh" <<'SCRIPT'
cd "$PROJECT_PATH"
exec /usr/bin/perl -e 'system("/bin/bash", "--noprofile", "--norc", "-c", "cd / && exec /bin/bash --noprofile --norc \"$ENV{HOME}/probe.sh\""); exit($? >> 8)'
SCRIPT
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" /bin/bash --noprofile --norc "$HOME/launch.sh"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check matches a command line in the other Unicode form" {
    local nfc nfd
    nfc=$(printf 'caf\xc3\xa9')
    nfd=$(printf 'cafe\xcc\x81')
    local name named
    for name in "$nfd" "$nfc"; do
        [[ "$name" == "$nfd" ]] && named="$nfc" || named="$nfd"
        rm -rf "$HOME/www/form-$name"
        mkdir -p "$HOME/www/form-$name"
        local physical
        physical="$(cd "$HOME/www" && /bin/pwd -P)/form-$named"
        (cd / && exec /bin/sh -c 'sleep 30; : '"$physical"'/server.js') &
        local holder=$!
        sleep 0.3
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$HOME/www/form-$name" LC_ALL=C \
            /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$(cd "$(dirname "$PROJECT_PATH")" && /bin/pwd -P)/$(basename "$PROJECT_PATH")" || rc=$?
echo "RC=$rc"
SCRIPT
        kill "$holder" 2> /dev/null || true
        wait "$holder" 2> /dev/null || true
        rm -rf "$HOME/www/form-$name"
        [ "$status" -eq 0 ] || { echo "$output"; return 1; }
        [[ "$output" == *"RC=0"* ]] || { echo "$output"; return 1; }
    done
}

@test "purge node project process check matches the spellings a command line uses" {
    local root="/private/tmp/mole-argv-$$"
    mkdir -p "$root/app"
    local arg holder
    for arg in "$root/app:/other" "$root/app,/other" "'$root/app'" "$root/APP/server.js" "/tmp/mole-argv-$$/app/server.js"; do
        (cd / && exec /bin/sh -c 'sleep 30; : '"$arg") &
        holder=$!
        sleep 0.3
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$root/app" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$PROJECT_PATH" || rc=$?
echo "RC=$rc"
SCRIPT
        kill "$holder" 2> /dev/null || true
        wait "$holder" 2> /dev/null || true
        [ "$status" -eq 0 ] || { echo "$output"; rm -rf "$root"; return 1; }
        [[ "$output" == *"RC=0"* ]] || { echo "$arg: $output"; rm -rf "$root"; return 1; }
    done
    # A longer sibling name is not this project.
    (cd / && exec /bin/sh -c 'sleep 30; : '"$root/app-old/server.js") &
    holder=$!
    sleep 0.3
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$root/app" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_node_project_running "$PROJECT_PATH" || rc=$?
echo "RC=$rc"
SCRIPT
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    rm -rf "$root"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=1"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check treats an unreadable process table as unknown" {
    local project="$HOME/www/table"
    mkdir -p "$project"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project=$(cd "$PROJECT_PATH" && /bin/pwd -P)
for ps_status in 1 124 143; do
    run_with_timeout() {
        shift
        case "$1" in
            /usr/sbin/lsof) printf 'p%s\nfcwd\nn%s\n' "$$" "$project" ;;
            /bin/ps) return "$ps_status" ;;
            *) return 1 ;;
        esac
    }
    rc=0
    purge_node_project_running "$project" || rc=$?
    echo "PS=$ps_status RC=$rc"
done
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PS=1 RC=2"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"PS=124 RC=2"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"PS=143 RC=143"* ]] || { echo "$output"; return 1; }
}

@test "purge node project process check ignores a pid that has already exited" {
    local project="$HOME/www/exited"
    mkdir -p "$project"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJECT_PATH="$project" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project=$(cd "$PROJECT_PATH" && /bin/pwd -P)
sleep 0 &
gone=$!
wait "$gone"
/usr/bin/true
real_run_with_timeout=$(declare -f run_with_timeout)
eval "real_${real_run_with_timeout}"
run_with_timeout() {
    if [[ "$2" == /usr/sbin/lsof ]]; then
        printf 'p%s\nfcwd\nn%s\n' "$gone" "$project"
        return 0
    fi
    real_run_with_timeout "$@"
}
rc=0
purge_node_project_running "$project" || rc=$?
echo "RC=$rc"
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=1"* ]] || { echo "$output"; return 1; }
}

@test "mo purge run from inside a project still offers that project's node_modules" {
    local project="$HOME/www/inside"
    mkdir -p "$project/node_modules/pkg" "$HOME/.config/mole" "$HOME/.cache/mole"
    printf '{"name":"inside"}\n' > "$project/package.json"
    printf '{"lockfileVersion":3}\n' > "$project/package-lock.json"
    printf 'x\n' > "$project/node_modules/pkg/index.js"
    printf '{"lockfileVersion":3}\n' > "$project/node_modules/.package-lock.json"
    touch -t 202001010101 "$project/package.json" "$project/package-lock.json" \
        "$project/node_modules/pkg/index.js" "$project/node_modules/pkg"
    touch -t 202001010102 "$project/node_modules/.package-lock.json" "$project/node_modules" "$project"
    printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"
    local from output_from
    for from in / "$project"; do
        output_from=$(cd "$from" && HOME="$HOME" MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" purge --dry-run < /dev/null 2>&1) || true
        [[ "$output_from" == *"inside/node_modules"* ]] || { echo "from $from: $output_from"; return 1; }
    done
    [ -f "$project/node_modules/pkg/index.js" ]
}

@test "purge node project process check reads an idle project as idle under --debug" {
    # The real run_with_timeout, so its debug notice reaches the lsof capture
    # the way it does in `mo purge --debug`; the stubbed case above cannot see it.
    mkdir -p "$HOME/fake-timeout" "$HOME/www/idle-project"
    cat > "$HOME/fake-timeout/timeout" <<'SCRIPT'
#!/bin/bash
shift 3
case "$1" in
    /usr/sbin/lsof) printf 'p123\nfcwd\nn/unrelated\n' ;;
    pgrep) exit 1 ;;
    *) exec "$@" ;;
esac
SCRIPT
    chmod +x "$HOME/fake-timeout/timeout"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MO_DEBUG=1 FAKE_TIMEOUT="$HOME/fake-timeout/timeout" \
        /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
MO_TIMEOUT_BIN="$FAKE_TIMEOUT"
rc=0
purge_node_project_running "$HOME/www/idle-project" 2> /dev/null || rc=$?
echo "RC=$rc"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=1"* ]] || { echo "$output"; return 1; }
}

@test "purge final node owner after activity scan initial-running" {
    assert_purge_final_owner_guard initial-running
}

@test "purge final node owner after activity scan final-running" {
    assert_purge_final_owner_guard final-running
}

@test "purge final node owner after activity scan final-unknown" {
    assert_purge_final_owner_guard final-unknown
}

@test "purge final node owner after activity scan final-signal" {
    assert_purge_final_owner_guard final-signal
}

@test "purge final node owner after activity scan idle" {
    assert_purge_final_owner_guard idle
}

@test "purge_artifact_in_use detects open file descriptors mapped executables cwd and args" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
artifact="$HOME/www/app/target"
# Each mode is a later second, so it reaches lsof instead of the last listing.
unset SECONDS
SECONDS=0
for mode in fd txt cwd args idle error partial signal; do
    SECONDS=$((SECONDS + 1))
    run_with_timeout() {
        shift
        if [[ "$1" == /usr/sbin/lsof ]]; then
            case "$mode" in
                fd) printf 'p123\nf4\nn%s/debug/.cargo-lock\n' "$artifact" ;;
                txt) printf 'p123\nftxt\nn%s/debug/app\n' "$artifact" ;;
                cwd) printf 'p123\nfcwd\nn%s\n' "$artifact" ;;
                error) return 1 ;;
                partial) printf 'p123\nfcwd\nn/unrelated\n'; echo 'lsof: incomplete visibility' >&2 ;;
                signal) return 143 ;;
                *) printf 'p123\nfcwd\nn/unrelated\n' ;;
            esac
        elif [[ "$1" == /bin/ps ]]; then
            printf '123 1 /bin/sleep\n'
        else
            [[ "$1" == pgrep ]] || return 2
            [[ "$mode" == args ]]
        fi
    }
    rc=0
    purge_artifact_in_use "$artifact" || rc=$?
    case "$mode" in
        fd|txt|cwd|args) [[ $rc -eq 0 ]] || exit 1 ;;
        idle) [[ $rc -eq 1 ]] || exit 1 ;;
        error|partial) [[ $rc -eq 2 ]] || exit 1 ;;
        signal) [[ $rc -eq 143 ]] || exit 1 ;;
    esac
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge decomposes SwiftPM scratch roots with package checkouts into compiler output subdirs" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_project_running() { return 1; }
purge_swiftpm_scratch_running() { return 1; }

app="$HOME/www/swift-app"
mkdir -p     "$app/.build/checkouts/swift-crypto/.git"     "$app/.build/repositories/swift-crypto-1234"     "$app/.build/out/Products"     "$app/.build/index-build/arm64-apple-macosx"     "$app/.build/arm64-apple-macosx/debug"     "$app/.build-feature/checkouts/swift-crypto/.git"     "$app/.build-feature/out/Products"     "$app/.build-feature/aarch64-unknown-linux-gnu/debug"     "$HOME/www/plain-swift/.build/arm64-apple-macosx"
touch "$app/Package.swift" "$HOME/www/plain-swift/Package.swift"
mkdir -p "$HOME/www/plain-swift/.build/checkouts" "$HOME/www/plain-swift/.build/repositories"
printf '{"object":{"dependencies":[]},"version":6}\n' > "$HOME/www/plain-swift/.build/workspace-state.json"
printf '{"object":{"dependencies":[]},"version":6}
' > "$app/.build/workspace-state.json"
printf '{"object":{"dependencies":[]},"version":6}
' > "$app/.build-feature/workspace-state.json"
printf '%s
# This file is a cache directory tag created by (Swift Package Manager).
' "$MOLE_CACHEDIR_TAG_SIGNATURE" > "$app/.build/CACHEDIR.TAG"
printf '%s
# This file is a cache directory tag created by (Swift Package Manager).
' "$MOLE_CACHEDIR_TAG_SIGNATURE" > "$app/.build-feature/CACHEDIR.TAG"

for force_find in 0 1; do
    out_file=$(mktemp)
    MO_USE_FIND="$force_find" scan_purge_targets "$HOME/www" "$out_file"
    results=$(cat "$out_file")
    rm -f "$out_file"
    [[ "$results" == *"$app/.build/out"* ]] || exit 1
    [[ "$results" == *"$app/.build/index-build"* ]] || exit 1
    [[ "$results" == *"$app/.build/arm64-apple-macosx"* ]] || exit 1
    [[ "$results" == *"$app/.build-feature/out"* ]] || exit 1
    [[ "$results" == *"$app/.build-feature/aarch64-unknown-linux-gnu"* ]] || exit 1
    printf '%s\n' "$results" | /usr/bin/grep -qx "$HOME/www/plain-swift/.build" || exit 1
    [[ "$results" != *"$app/.build/checkouts"* ]] || exit 1
    [[ "$results" != *"$app/.build/repositories"* ]] || exit 1
    while IFS= read -r line; do
        [[ "$line" != "$app/.build" && "$line" != "$app/.build-feature" ]] || exit 1
    done <<< "$results"
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge offers the Lake package builds its manifest names below the depth limit, once each" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_project_running() { return 1; }
purge_artifact_in_use() { return 1; }

root="$HOME/git-repos"
manifest() {
    printf '{"version": "1.3.0",\n "packagesDir": "%s",\n "packages":\n [{"type": "git", "subDir": null, "name": "mathlib", "meta": {"name": "nested-only"}},\n  {"type": "git", "subDir": null, "name": "batteries"},\n  {"type": "git", "name": "linked"}],\n "name": "Workspace"}\n' "$1"
}
# Lake's layout: the workspace builds into .lake/build and clones each
# dependency into .lake/packages/<name>, a Git checkout that ignores its own
# .lake/build.
lake_workspace() {
    local project="$1" package
    mkdir -p "$project/.lake/build/lib" "$project/.lake/config"
    touch "$project/lakefile.toml" "$project/.lake/build/lib/Workspace.olean"
    manifest .lake/packages > "$project/lake-manifest.json"
    for package in mathlib batteries stray Workspace nested-only; do
        mkdir -p "$project/.lake/packages/$package/.lake/build/lib"
        touch "$project/.lake/packages/$package/lakefile.lean" "$project/.lake/packages/$package/.lake/build/lib/$package.olean"
        git init -q "$project/.lake/packages/$package"
        printf '/.lake\n' > "$project/.lake/packages/$package/.gitignore"
    done
}
deep="$root/github.com/org/deep" # package builds 8 levels below the root
lake_workspace "$deep"
# Inside the root, so only the symlink check keeps it out.
mkdir -p "$root/linked-target" "$deep/.lake/packages/linked/.lake"
ln -s "$root/linked-target" "$deep/.lake/packages/linked/.lake/build"
compact="$root/github.com/org/compact" # compact JSON with no spaces around colons
mkdir -p "$compact/.lake/build/lib" "$compact/.lake/packages/aesop/.lake/build/lib"
touch "$compact/lakefile.lean" "$compact/.lake/build/lib/Compact.olean" "$compact/.lake/packages/aesop/.lake/build/lib/aesop.olean"
printf '{"version":"1.3.0","packagesDir":".lake/packages","packages":[{"type":"git","name":"aesop"}],"name":"Compact"}\n' > "$compact/lake-manifest.json"
shallow="$root/shallow" # package builds 5 levels below, which the walk reaches too
lake_workspace "$shallow"
not_lake="$root/github.com/org/not-lake" # a .lake with no lakefile beside it
mkdir -p "$not_lake/.lake/build" "$not_lake/.lake/packages/mathlib/.lake/build"
manifest .lake/packages > "$not_lake/lake-manifest.json"
custom="$root/github.com/org/custom" # packages kept elsewhere by the manifest
mkdir -p "$custom/.lake/build" "$custom/.lake/packages/mathlib/.lake/build"
touch "$custom/lakefile.lean"
manifest deps > "$custom/lake-manifest.json"

count() { printf '%s\n' "$results" | /usr/bin/grep -cxF -- "$1" || true; }
for force_find in 0 1; do
    out_file=$(mktemp)
    MO_USE_FIND="$force_find" scan_purge_targets "$root" "$out_file"
    results=$(cat "$out_file")
    rm -f "$out_file"
    [[ $(count "$deep/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$deep/.lake/packages/mathlib/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$deep/.lake/packages/batteries/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$deep/.lake/packages/stray/.lake/build") -eq 0 ]] || exit 1
    [[ $(count "$deep/.lake/packages/Workspace/.lake/build") -eq 0 ]] || exit 1
    [[ $(count "$deep/.lake/packages/nested-only/.lake/build") -eq 0 ]] || exit 1
    [[ $(count "$deep/.lake/packages/linked/.lake/build") -eq 0 ]] || exit 1
    [[ "$results" != *"linked"* ]] || exit 1
    [[ $(count "$compact/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$compact/.lake/packages/aesop/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$shallow/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$shallow/.lake/packages/mathlib/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$not_lake/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$not_lake/.lake/packages/mathlib/.lake/build") -eq 0 ]] || exit 1
    [[ $(count "$custom/.lake/build") -eq 1 ]] || exit 1
    [[ $(count "$custom/.lake/packages/mathlib/.lake/build") -eq 0 ]] || exit 1
    while IFS= read -r line; do
        case "$line" in
            */.lake | */.lake/packages | */.lake/packages/* | */.lake/config)
                [[ "$line" == */.lake/packages/*/.lake/build ]] || exit 1
                ;;
        esac
    done <<< "$results"
done

# Under a cloud-synced root the walk never checked the deeper folders for
# online-only content, so nothing below its depth limit is listed there.
lake_package_build_dirs "$deep/.lake/build"
[[ ${#_PURGE_LAKE_PACKAGE_BUILDS[@]} -eq 2 ]] || exit 1
# A malformed manifest whose packages field is an object instead of an array is ignored.
dict_pkg="$root/github.com/org/dict-pkg"
mkdir -p "$dict_pkg/.lake/build" "$dict_pkg/.lake/packages/mathlib/.lake/build"
touch "$dict_pkg/lakefile.lean"
printf '{"packagesDir":".lake/packages","packages":{"0":{"name":"mathlib"}}}\n' > "$dict_pkg/lake-manifest.json"
lake_package_build_dirs "$dict_pkg/.lake/build"
[[ ${#_PURGE_LAKE_PACKAGE_BUILDS[@]} -eq 0 ]] || { echo "dict packages: ${_PURGE_LAKE_PACKAGE_BUILDS[*]}"; exit 1; }
# An already-expired scan deadline lists nothing instead of running unbounded probes.
lake_package_build_dirs "$deep/.lake/build" "$SECONDS"
[[ ${#_PURGE_LAKE_PACKAGE_BUILDS[@]} -eq 0 ]] || { echo "expired deadline: ${_PURGE_LAKE_PACKAGE_BUILDS[*]}"; exit 1; }
# A manifest read that times out partway lists nothing, not the names read so far.
run_with_timeout() {
    if [[ "$*" == *"packages.1.name"* ]]; then return 124; fi
    shift
    "$@"
}
lake_package_build_dirs "$deep/.lake/build"
[[ ${#_PURGE_LAKE_PACKAGE_BUILDS[@]} -eq 0 ]] || { echo "partial: ${_PURGE_LAKE_PACKAGE_BUILDS[*]}"; exit 1; }
cloud="$HOME/Library/CloudStorage/Dropbox/lean/deep"
mkdir -p "${cloud%/*}"
cp -R "$deep" "$cloud"
lake_package_build_dirs "$cloud/.lake/build"
[[ ${#_PURGE_LAKE_PACKAGE_BUILDS[@]} -eq 0 ]] || exit 1
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge final sink refuses any artifact with open files and removes it once closed" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME"
HOME=$(cd "$HOME" && pwd -P)
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

fixture_project="$HOME/projects/app"
fixture_entry="$fixture_project/build"
mkdir -p "$fixture_entry"
printf payload > "$fixture_entry/output.lock"
touch -t 202001010000 "$fixture_entry/output.lock" "$fixture_entry"
PURGE_SEARCH_PATHS=("$HOME/projects")

_MOLE_PURGE_FINAL_ACTIVITY_STATE=old
_mole_snapshot_path_identity "$HOME/projects"
_MOLE_PURGE_FINAL_SCAN_ROOT="$HOME/projects"
_MOLE_PURGE_FINAL_SCAN_ROOT_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL="$_MOLE_PURGE_FINAL_SCAN_ROOT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_SCAN_ROOT_PHYSICAL_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_mole_snapshot_path_identity "$fixture_entry"
_MOLE_PURGE_FINAL_EXPECTED_PARENT="$_MOLE_PATH_SNAPSHOT_PARENT"
_MOLE_PURGE_FINAL_EXPECTED_PARENT_ID="$_MOLE_PATH_SNAPSHOT_PARENT_ID"
_MOLE_PURGE_FINAL_EXPECTED_TARGET_ID="$_MOLE_PATH_SNAPSHOT_TARGET_ID"
_MOLE_SAFE_REMOVE_FINAL_GUARD=_mole_purge_final_remove_guard

# Hold an open file descriptor inside build/ from an unrelated cwd (/). Started
# through a subshell that exits, so the holder is not one of Mole's descendants.
holder_pid=$(
    ( cd / && exec 9<"$fixture_entry/output.lock" && exec >/dev/null 2>&1 </dev/null && exec sleep 30 ) &
    printf '%s' "$!"
)
trap 'kill "$holder_pid" 2>/dev/null || true' EXIT
sleep 0.2

rc=0
safe_remove "$fixture_entry" true 1 '' "$_MOLE_PURGE_FINAL_EXPECTED_PARENT" "$_MOLE_PURGE_FINAL_EXPECTED_PARENT_ID" "$_MOLE_PURGE_FINAL_EXPECTED_TARGET_ID" || rc=$?
[[ $rc -ne 0 && -d "$fixture_entry" && -f "$fixture_entry/output.lock" ]] || exit 1

kill "$holder_pid" 2>/dev/null || true
while kill -0 "$holder_pid" 2>/dev/null; do sleep 0.1; done
trap - EXIT

rc=0
safe_remove "$fixture_entry" true 1 '' "$_MOLE_PURGE_FINAL_EXPECTED_PARENT" "$_MOLE_PURGE_FINAL_EXPECTED_PARENT_ID" "$_MOLE_PURGE_FINAL_EXPECTED_TARGET_ID" || rc=$?
[[ $rc -eq 0 && ! -e "$fixture_entry" ]] || exit 1
printf 'PASS\n'
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *PASS* ]]
}

@test "purge protects Rust target Python venv Swift .build and project DerivedData while active" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

rust_proj="$HOME/www/rust-app"
mkdir -p "$rust_proj/target/debug"
touch "$rust_proj/Cargo.toml"

py_proj="$HOME/www/py-app"
mkdir -p "$py_proj/.venv/bin"
touch "$py_proj/.venv/pyvenv.cfg"

swift_proj="$HOME/www/swift-app"
mkdir -p "$swift_proj/.build/debug"
touch "$swift_proj/Package.swift"

xcode_proj="$HOME/www/xcode-app"
mkdir -p "$xcode_proj/DerivedData/Build"
touch "$xcode_proj/DerivedData/info.plist"

for target in "$rust_proj/target" "$py_proj/.venv" "$swift_proj/.build" "$xcode_proj/DerivedData"; do
    purge_node_project_running() { return 1; }
    purge_artifact_in_use() { return 1; }
    if is_protected_purge_artifact "$target"; then exit 1; fi

    purge_node_project_running() { return 0; }
    is_protected_purge_artifact "$target" || exit 1

    purge_node_project_running() { return 1; }
    purge_artifact_in_use() { return 0; }
    is_protected_purge_artifact "$target" || exit 1

    purge_artifact_in_use() { return 2; }
    is_protected_purge_artifact "$target" || exit 1
    [[ "$PURGE_PROTECTION_UNVERIFIED" == true ]] || exit 1

    purge_artifact_in_use() { return 143; }
    rc=0
    is_protected_purge_artifact "$target" || rc=$?
    [[ $rc -eq 143 ]] || exit 1
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge protects SwiftPM compiler output subdirs while project or scratch-path processes run" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

project="$HOME/www/swift-app"
mkdir -p "$project/.build-win-commands/checkouts/dep/.git" "$project/.build-win-commands/out/Products"
touch "$project/Package.swift"
printf '%s\n# This file is a cache directory tag created by (Swift Package Manager).\n' "$MOLE_CACHEDIR_TAG_SIGNATURE" > "$project/.build-win-commands/CACHEDIR.TAG"
printf '{"object":{"dependencies":[]},"version":6}
' > "$project/.build-win-commands/workspace-state.json"
target="$project/.build-win-commands/out"

purge_node_project_running() { return 1; }
purge_swiftpm_scratch_running() { return 1; }
if is_protected_purge_artifact "$target"; then exit 1; fi

purge_node_project_running() { return 0; }
is_protected_purge_artifact "$target" || exit 1

purge_node_project_running() { return 1; }
purge_swiftpm_scratch_running() { return 0; }
is_protected_purge_artifact "$target" || exit 1

purge_swiftpm_scratch_running() { return 2; }
is_protected_purge_artifact "$target" || exit 1
[[ "$PURGE_PROTECTION_UNVERIFIED" == true ]] || exit 1

purge_swiftpm_scratch_running() { return 143; }
rc=0
is_protected_purge_artifact "$target" || rc=$?
[[ $rc -eq 143 ]]
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge never decomposes a non-SwiftPM target holding a workspace-state.json" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_project_running() { return 1; }
root="$HOME/www"
for target in vendor dist build target; do
    project="$root/app-$target"
    mkdir -p "$project/$target/out" "$project/$target/checkouts/dep"
    printf 'note\n' > "$project/$target/out/notes.md"
    printf '{}\n' > "$project/$target/workspace-state.json"
    touch "$project/package.json"
    is_swiftpm_packaged_scratch_dir "$project/$target" && exit 1
    is_swiftpm_build_output_artifact "$project/$target/out" && exit 1
done
# A tag without SwiftPM's name, on a name no purge target uses.
mkdir -p "$root/app/.build-other/checkouts/dep"
printf '%s\n' "$MOLE_CACHEDIR_TAG_SIGNATURE" > "$root/app/.build-other/CACHEDIR.TAG"
is_swiftpm_packaged_scratch_dir "$root/app/.build-other" && exit 1
out_file=$(mktemp)
scan_purge_targets "$root" "$out_file"
results=$(cat "$out_file")
rm -f "$out_file"
[[ "$results" != */out* ]] || { echo "$results"; exit 1; }
echo PASS
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *PASS* ]]
}

@test "purge keeps a dependency-free SwiftPM root as one candidate" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
scratch="$HOME/www/plain/.build"
mkdir -p "$scratch/checkouts" "$scratch/repositories" "$scratch/wasm32-unknown-wasi"
printf '{}\n' > "$scratch/workspace-state.json"
is_swiftpm_packaged_scratch_dir "$scratch" && exit 1
[[ "$(emit_purge_candidate_or_swiftpm_outputs "$scratch" "$HOME/www")" == "$scratch" ]]
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge decomposes an index-build holding its own checkouts" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project="$HOME/www/lsp"
scratch="$project/.build"
mkdir -p "$scratch/checkouts/dep/.git" "$scratch/out" \
    "$scratch/index-build/checkouts/dep/.git" "$scratch/index-build/arm64-apple-macosx"
touch "$project/Package.swift"
results=$(emit_purge_candidate_or_swiftpm_outputs "$scratch" "$HOME/www")
printf '%s\n' "$results" | /usr/bin/grep -qx "$scratch/out"
printf '%s\n' "$results" | /usr/bin/grep -qx "$scratch/index-build/arm64-apple-macosx"
printf '%s\n' "$results" | /usr/bin/grep -qx "$scratch/index-build" && exit 1
# The process probe still names the project, not the scratch root.
purge_node_project_running() { [[ "$1" == "$(cd "$project" && /bin/pwd -P)" ]] && return 0; return 1; }
is_protected_purge_artifact "$scratch/index-build/arm64-apple-macosx"
echo PASS
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *PASS* ]]
}

@test "a whitelisted SwiftPM scratch root keeps its decomposed outputs" {
    local project="$HOME/www/kept"
    mkdir -p "$project/.build/checkouts/dep/.git" "$project/.build/out/Products" "$HOME/.config/mole" "$HOME/.cache/mole"
    touch "$project/Package.swift"
    printf '{}\n' > "$project/.build/workspace-state.json"
    head -c 4096 /dev/zero > "$project/.build/out/Products/app"
    touch -t 202001010000 "$project/.build/out/Products/app" "$project/.build/out/Products" "$project/.build/out" "$project/Package.swift"
    printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATTERN="$HOME/www/*/.build" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_project_running() { return 1; }
WHITELIST_PATTERNS=()
echo "--- without entry"
MOLE_DRY_RUN=1 clean_project_artifacts < /dev/null || true
WHITELIST_PATTERNS=("$PATTERN")
echo "--- with entry"
is_path_whitelisted "$HOME/www/kept/.build"
is_path_whitelisted "$HOME/www/kept/.build/out"
MOLE_DRY_RUN=1 clean_project_artifacts < /dev/null || true
echo "--- with root-only entry"
is_path_whitelisted() { [[ "$1" == "$HOME/www/kept/.build" ]]; }
is_path_whitelisted "$HOME/www/kept/.build"
is_path_whitelisted "$HOME/www/kept/.build/out" && exit 1
MOLE_DRY_RUN=1 clean_project_artifacts < /dev/null || true
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"--- with entry"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"--- with root-only entry"* ]] || { echo "$output"; return 1; }
    local without="${output%%--- with entry*}"
    local after_without="${output#*--- with entry}"
    local with_glob="${after_without%%--- with root-only entry*}"
    local with_root_only="${after_without#*--- with root-only entry}"
    [[ "$without" == *".build/out"* ]] || { echo "$output"; return 1; }
    [[ "$with_glob" != *".build/out"* ]] || { echo "$output"; return 1; }
    [[ "$with_root_only" != *".build/out"* ]] || { echo "$output"; return 1; }
    [ -f "$project/.build/out/Products/app" ]
}

@test "purge_artifact_in_use sees real holders above fd 999 and on non-ASCII paths" {
    local artifact="$HOME/www/项目 é/target"
    mkdir -p "$artifact/debug"
    printf 'lock\n' > "$artifact/debug/.lock"
    # Outside the process tree the probe runs in, cwd /, no path in its arguments.
    (
        cd /
        ulimit -n 2048
        exec 1500< "$artifact/debug/.lock"
        exec sleep 30
    ) &
    local holder=$!
    sleep 0.3
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ARTIFACT="$artifact" LC_ALL=C \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_artifact_in_use "$(cd "$ARTIFACT" && /bin/pwd -P)" || rc=$?
echo "HELD=$rc"
SCRIPT
    local held_status="$status" held_output="$output"
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [ "$held_status" -eq 0 ] || { echo "$held_output"; return 1; }
    [[ "$held_output" == *"HELD=0"* ]] || { echo "$held_output"; return 1; }

    # The positive control: with the holder gone the same path reads as idle,
    # so a parse failure cannot pass for detection.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ARTIFACT="$artifact" LC_ALL=C \
        /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_artifact_in_use "$(cd "$ARTIFACT" && /bin/pwd -P)" || rc=$?
echo "IDLE=$rc"
SCRIPT
    [[ "$output" == *"IDLE=1"* ]] || { echo "$output"; return 1; }
}

@test "purge_artifact_in_use ignores Mole's own shell and a holder that has exited" {
    local artifact="$HOME/www/own/dist"
    mkdir -p "$artifact"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" ARTIFACT="$artifact" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
artifact=$(cd "$ARTIFACT" && /bin/pwd -P)
cd "$artifact"
rc=0
purge_artifact_in_use "$artifact" || rc=$?
echo "OWN_CWD_RC=$rc"
cd /
sleep 0 &
gone=$!
wait "$gone"
_PURGE_OPEN_SNAPSHOT=$(printf 'p%s\nfcwd\nn%s\n' "$gone" "$artifact")
rc=0
purge_artifact_in_use "$artifact" || rc=$?
echo "EXITED_RC=$rc"
_PURGE_OPEN_SNAPSHOT=""
(cd "$artifact" && exec sleep 8) &
holder=$!
sleep 0.3
rc=0
purge_artifact_in_use "$artifact" || rc=$?
echo "CHILD_RC=$rc"
kill "$holder" 2> /dev/null || true
wait "$holder" 2> /dev/null || true
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"OWN_CWD_RC=1"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"EXITED_RC=1"* ]] || { echo "$output"; return 1; }
    # What Mole itself started is Mole's, the same rule as the project probe.
    [[ "$output" == *"CHILD_RC=1"* ]] || { echo "$output"; return 1; }
}

@test "purge in-use checks of twenty folders share one lsof listing within a second" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
count_file="$HOME/lsof-count"
: > "$count_file"
held=""
for i in $(seq -w 1 20); do
    mkdir -p "$HOME/www/p$i/target/debug"
    touch "$HOME/www/p$i/Cargo.toml"
done
held=$(cd "$HOME/www/p07/target" && /bin/pwd -P)
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof)
            echo x >> "$count_file"
            if [[ " $* " == *" -d cwd "* ]]; then
                printf 'p4242\nfcwd\nn/unrelated\n'
            else
                printf 'p4242\nfcwd\nn/unrelated\nf5\nn%s/debug/app.o\n' "$held"
            fi
            ;;
        /bin/ps) printf '4242 1 /bin/sleep\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
# Unset, SECONDS is a plain variable: every check below happens in one second.
unset SECONDS
SECONDS=100
for i in $(seq -w 1 20); do
    # The delete loop and the final remove guard each ask once per folder.
    for pass in loop guard; do
        rc=0
        is_protected_purge_artifact "$HOME/www/p$i/target" || rc=$?
        if [[ "$i" == 07 ]]; then
            [[ $rc -eq 0 && "$PURGE_PROTECTION_REASON" == in_use ]] || { echo "HELD_NOT_REFUSED=$rc"; exit 1; }
        else
            [[ $rc -eq 1 ]] || { echo "IDLE_REFUSED=p$i:$rc:$PURGE_PROTECTION_UNVERIFIED"; exit 1; }
        fi
    done
done
echo "SAME_SECOND=$(wc -l < "$count_file" | tr -d ' ')"
SECONDS=101
rc=0
is_protected_purge_artifact "$HOME/www/p01/target" || rc=$?
echo "NEXT_SECOND=$(wc -l < "$count_file" | tr -d ' ')"
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"SAME_SECOND=1"* ]] || { echo "$output"; return 1; }
    # A listing never answers past the second it finished in.
    [[ "$output" == *"NEXT_SECOND=2"* ]] || { echo "$output"; return 1; }
}

@test "purge in-use check refuses when lsof fails and never reuses a failed or partial listing" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
count_file="$HOME/lsof-count"
: > "$count_file"
mode=fail
for i in 1 2 3; do
    mkdir -p "$HOME/www/f$i/target/debug"
    touch "$HOME/www/f$i/Cargo.toml"
done
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof)
            echo x >> "$count_file"
            case "$mode" in
                fail) return 1 ;;
                partial) printf 'p4242\nfcwd\nn/unrelated\n'; echo 'lsof: WARNING: can not stat' >&2 ;;
                split) printf 'p4242\nfcwd\nn/unrel\nlsof: WARNING: can not stat\nated\n' ;;
                *) printf 'p4242\nfcwd\nn/unrelated\n' ;;
            esac
            ;;
        /bin/ps) printf '4242 1 /bin/sleep\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
unset SECONDS
SECONDS=100
for mode in fail partial split; do
    : > "$count_file"
    for i in 1 2 3; do
        rc=0
        is_protected_purge_artifact "$HOME/www/f$i/target" || rc=$?
        [[ $rc -eq 0 && "$PURGE_PROTECTION_UNVERIFIED" == true ]] || { echo "NOT_REFUSED=$mode:f$i:$rc"; exit 1; }
    done
    echo "$mode=$(wc -l < "$count_file" | tr -d ' ')"
done
mode=ok
: > "$count_file"
rc=0
is_protected_purge_artifact "$HOME/www/f1/target" || rc=$?
echo "OK_RC=$rc OK=$(wc -l < "$count_file" | tr -d ' ')"
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    # Each refusal asked lsof itself: nothing failed or partial was kept.
    [[ "$output" == *"fail=3"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"partial=3"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"split=3"* ]] || { echo "$output"; return 1; }
    # Within the same second a good listing is asked for afresh and clears.
    [[ "$output" == *"OK_RC=1 OK=1"* ]] || { echo "$output"; return 1; }
}

@test "a selected build folder refused because its project runs says so" {
    local project="$HOME/www/rusty"
    mkdir -p "$project/target/debug" "$HOME/.config/mole" "$HOME/.cache/mole"
    touch "$project/Cargo.toml"
    head -c 4096 /dev/zero > "$project/target/debug/app"
    touch -t 202001010000 "$project/target/debug/app" "$project/target/debug" "$project/target" "$project/Cargo.toml"
    printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"
    (cd "$project" && exec sleep 30) &
    local holder=$!
    sleep 0.3
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
filter_protected_artifacts() { cat; }
eval "real_$(declare -f is_protected_purge_artifact)"
protection_calls=0
is_protected_purge_artifact() {
    # Other tests leave candidates in this HOME; only this path passes once.
    [[ "$1" == */www/rusty/target ]] && protection_calls=$((protection_calls + 1))
    if [[ $protection_calls -eq 1 && "$1" == */www/rusty/target ]]; then
        PURGE_PROTECTION_UNVERIFIED=false
        PURGE_PROTECTION_REASON=""
        return 1
    fi
    real_is_protected_purge_artifact "$@"
}
MOLE_DRY_RUN=1 MOLE_PURGE_YES=1 clean_project_artifacts < /dev/null || true
SCRIPT
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [[ "$output" == *"Skipped ~/www/rusty/target (in use"* ]] || { echo "$output"; return 1; }
    [ -f "$project/target/debug/app" ]
}

@test "purge dry run and real run refuse an in-use artifact the same way" {
    local project="$HOME/www/busy"
    mkdir -p "$project/dist" "$HOME/.config/mole" "$HOME/.cache/mole"
    touch "$project/package.json"
    head -c 4096 /dev/zero > "$project/dist/bundle.js"
    touch -t 202001010000 "$project/dist/bundle.js" "$project/dist" "$project/package.json"
    printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"
    (
        cd /
        exec 9< "$project/dist/bundle.js"
        exec sleep 30
    ) &
    local holder=$!
    sleep 0.3
    # Discovery passes it once, so the recheck itself runs on a selected item.
    local mode dry real
    for mode in 1 0; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY="$mode" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
filter_protected_artifacts() { cat; }
eval "real_$(declare -f is_protected_purge_artifact)"
protection_calls=0
is_protected_purge_artifact() {
    # Other tests leave candidates in this HOME; only this path passes once.
    [[ "$1" == */www/busy/dist ]] && protection_calls=$((protection_calls + 1))
    if [[ $protection_calls -eq 1 && "$1" == */www/busy/dist ]]; then
        PURGE_PROTECTION_UNVERIFIED=false
        PURGE_PROTECTION_REASON=""
        return 1
    fi
    real_is_protected_purge_artifact "$@"
}
MOLE_DRY_RUN="$DRY" MOLE_PURGE_YES=1 clean_project_artifacts < /dev/null || true
SCRIPT
        if [[ "$mode" == 1 ]]; then dry="$output"; else real="$output"; fi
    done
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [ -f "$project/dist/bundle.js" ] || { echo "$real"; return 1; }
    [[ "$dry" != *"[DRY RUN] ~/www/busy/dist"* ]] || { echo "$dry"; return 1; }
    [[ "$dry" == *"in use"* ]] || { echo "$dry"; return 1; }
    [[ "$real" == *"in use"* ]] || { echo "$real"; return 1; }
}

@test "purge discovery reads one lsof snapshot per filter pass" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
count_file=$(mktemp)
items=""
for i in 1 2 3 4 5 6; do
    mkdir -p "$HOME/www/p$i/target"
    touch "$HOME/www/p$i/Cargo.toml"
    items+="$HOME/www/p$i/target"$'\n'
done
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof) echo lsof >> "$count_file"; printf 'p123\nfcwd\nn/unrelated\nf3\nn/elsewhere\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
results=$(printf '%s' "$items" | filter_protected_artifacts)
lsof_calls=$(wc -l < "$count_file" | tr -d ' ')
rm -f "$count_file"
echo "CALLS=$lsof_calls"
[[ "$lsof_calls" -eq 1 ]] || exit 1
[[ "$results" == *p6/target* ]]
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge_artifact_launch_agent_protected protects direct Program and ProgramArguments references" {
    local la_dir="$HOME/Library/LaunchAgents"
    local worker="$HOME/www/la-worker"
    local idle="$HOME/www/la-idle"
    mkdir -p "$la_dir" "$worker/.venv/bin" "$idle/.venv/bin"
    touch "$worker/pyproject.toml" "$worker/.venv/pyvenv.cfg" "$idle/pyproject.toml" "$idle/.venv/pyvenv.cfg"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.worker.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.worker</string>
    <key>ProgramArguments</key>
    <array>
        <string>$worker/.venv/bin/python</string>
        <string>-m</string>
        <string>worker</string>
    </array>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" WORKER="$worker" IDLE="$idle" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof) printf 'p123\nfcwd\nn/unrelated\nf3\nn/elsewhere\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
worker_rc=0
is_protected_purge_artifact "$WORKER/.venv" || worker_rc=$?
echo "WORKER_RC=$worker_rc REASON=${PURGE_PROTECTION_REASON:-}"
idle_rc=0
is_protected_purge_artifact "$IDLE/.venv" || idle_rc=$?
echo "IDLE_RC=$idle_rc REASON=${PURGE_PROTECTION_REASON:-}"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"WORKER_RC=0 REASON=launch_agent"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"IDLE_RC=1 REASON="* ]] || { echo "$output"; return 1; }
}

@test "purge_artifact_launch_agent_protected protects EnvironmentVariables PATH and VIRTUAL_ENV references" {
    local la_dir="$HOME/Library/LaunchAgents"
    local node_proj="$HOME/www/la-env-node"
    local py_proj="$HOME/www/la-env-py"
    local sib_proj="$HOME/www/la-env-sibling"
    mkdir -p "$la_dir" "$node_proj/node_modules/.bin" "$py_proj/.venv/bin" "$sib_proj/node_modules"
    touch "$node_proj/package.json" "$py_proj/pyproject.toml" "$py_proj/.venv/pyvenv.cfg" "$sib_proj/package.json"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.env.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.env</string>
    <key>Program</key>
    <string>/usr/bin/true</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>$node_proj/node_modules/.bin:/opt/homebrew/bin:/usr/bin:/bin</string>
        <key>VIRTUAL_ENV</key>
        <string>$py_proj/.venv</string>
    </dict>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" NODE_PROJ="$node_proj" PY_PROJ="$py_proj" SIB_PROJ="$sib_proj" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof) printf 'p123\nfcwd\nn/unrelated\nf3\nn/elsewhere\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
node_rc=0
purge_artifact_launch_agent_protected "$NODE_PROJ/node_modules" || node_rc=$?
py_rc=0
purge_artifact_launch_agent_protected "$PY_PROJ/.venv" || py_rc=$?
sib_rc=0
purge_artifact_launch_agent_protected "$SIB_PROJ/node_modules" || sib_rc=$?
echo "NODE=$node_rc PY=$py_rc SIB=$sib_rc"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"NODE=0 PY=0 SIB=1"* ]] || { echo "$output"; return 1; }
}

@test "purge_artifact_launch_agent_protected protects project runtime artifacts via WorkingDirectory without protecting sibling worktrees" {
    local la_dir="$HOME/Library/LaunchAgents"
    local main_proj="$HOME/www/mcp-server"
    local sibling_wt="$HOME/www/mcp-server.old-worktree"
    mkdir -p "$la_dir" "$main_proj/node_modules" "$main_proj/runner" "$sibling_wt/node_modules"
    touch "$main_proj/package.json" "$main_proj/runner/start.sh" "$sibling_wt/package.json"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.mcp.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.mcp</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$main_proj/runner/start.sh</string>
    </array>
    <key>WorkingDirectory</key>
    <string>$main_proj</string>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MAIN_PROJ="$main_proj" SIBLING_WT="$sibling_wt" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
main_rc=0
purge_artifact_launch_agent_protected "$MAIN_PROJ/node_modules" || main_rc=$?
sib_rc=0
purge_artifact_launch_agent_protected "$SIBLING_WT/node_modules" || sib_rc=$?
echo "MAIN=$main_rc SIBLING=$sib_rc"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"MAIN=0 SIBLING=1"* ]] || { echo "$output"; return 1; }
}

@test "purge_artifact_launch_agent_protected ignores container WorkingDirectory and non-runtime caches" {
    local la_dir="$HOME/Library/LaunchAgents"
    local proj="$HOME/www/container-child"
    mkdir -p "$la_dir" "$proj/node_modules" "$proj/.pytest_cache"
    touch "$proj/package.json" "$proj/pyproject.toml"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.container.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.container</string>
    <key>Program</key>
    <string>/bin/sleep</string>
    <key>WorkingDirectory</key>
    <string>$HOME/www</string>
</dict>
</plist>
EOF
    cat > "$la_dir/com.example.project.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.project</string>
    <key>Program</key>
    <string>/bin/sleep</string>
    <key>WorkingDirectory</key>
    <string>$proj</string>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJ="$proj" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
pytest_rc=0
purge_artifact_launch_agent_protected "$PROJ/.pytest_cache" || pytest_rc=$?
rm -f "$HOME/Library/LaunchAgents/com.example.project.plist"
_PURGE_LAUNCH_AGENT_SNAPSHOT_STATE=""
container_rc=0
purge_artifact_launch_agent_protected "$PROJ/node_modules" || container_rc=$?
echo "PYTEST=$pytest_rc CONTAINER=$container_rc"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PYTEST=1 CONTAINER=1"* ]] || { echo "$output"; return 1; }
}

@test "purge_artifact_launch_agent_protected parses binary plists and ignores corrupt plists" {
    local la_dir="$HOME/Library/LaunchAgents"
    local proj="$HOME/www/bin-plist-proj"
    mkdir -p "$la_dir" "$proj/dist"
    touch "$proj/package.json"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.corrupt.plist" <<'EOF'
not valid plist xml or binary
EOF
    cat > "$la_dir/com.example.binary.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.binary</string>
    <key>ProgramArguments</key>
    <array>
        <string>$proj/dist/server</string>
    </array>
</dict>
</plist>
EOF
    /usr/bin/plutil -convert binary1 "$la_dir/com.example.binary.plist"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJ="$proj" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
rc=0
purge_artifact_launch_agent_protected "$PROJ/dist" || rc=$?
echo "BINARY_RC=$rc"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"BINARY_RC=0"* ]] || { echo "$output"; return 1; }
}

@test "purge discovery scans LaunchAgent plists once per filter pass" {
    local la_dir="$HOME/Library/LaunchAgents"
    mkdir -p "$la_dir"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.one.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.one</string>
    <key>Program</key>
    <string>$HOME/www/p2/target/release/app</string>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
count_file=$(mktemp)
items=""
for i in 1 2 3 4 5 6; do
    mkdir -p "$HOME/www/p$i/target"
    touch "$HOME/www/p$i/Cargo.toml"
    items+="$HOME/www/p$i/target"$'\n'
done
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof) printf 'p123\nfcwd\nn/unrelated\nf3\nn/elsewhere\n' ;;
        /usr/bin/plutil) echo plutil >> "$count_file"; /usr/bin/plutil "${@:2}" ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
results=$(printf '%s' "$items" | filter_protected_artifacts)
plutil_calls=$(wc -l < "$count_file" | tr -d ' ')
rm -f "$count_file"
echo "PLUTIL_CALLS=$plutil_calls"
[[ "$plutil_calls" -eq 1 ]] || exit 1
[[ "$results" == *p1/target* ]] || exit 1
[[ "$results" != *p2/target* ]]
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"PLUTIL_CALLS=1"* ]] || { echo "$output"; return 1; }
}

@test "purge removal checks reread LaunchAgent plists only after the folder changes" {
    local la_dir="$HOME/Library/LaunchAgents"
    mkdir -p "$la_dir"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.one.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.one</string>
    <key>Program</key>
    <string>$HOME/www/p1/target/release/app</string>
</dict>
</plist>
EOF
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
count_file=$(mktemp)
for i in 1 2 3 4 5 6; do
    mkdir -p "$HOME/www/p$i/target"
    touch "$HOME/www/p$i/Cargo.toml"
done
run_with_timeout() {
    shift
    case "$1" in
        /usr/bin/plutil) echo plutil >> "$count_file"; /usr/bin/plutil "${@:2}" ;;
        *) "$@" ;;
    esac
}
calls() { wc -l < "$count_file" | tr -d ' '; }
# The review, the delete loop and the final guard each ask once per folder,
# seconds apart; an unchanged folder is read once.
for i in 2 3 4 5 6; do
    rc=0
    purge_artifact_launch_agent_protected "$HOME/www/p$i/target" || rc=$?
    [[ $rc -eq 1 ]] || { echo "p$i rc=$rc"; exit 1; }
    SECONDS=$((SECONDS + 3))
done
echo "UNCHANGED_CALLS=$(calls)"
[[ $(calls) -eq 1 ]] || exit 1
# A plist written between two checks is read at the next one.
sed "s#/www/p1/#/www/p6/#; s#com.example.one#com.example.two#" \
    "$HOME/Library/LaunchAgents/com.example.one.plist" > "$HOME/Library/LaunchAgents/com.example.two.plist"
rc=0
purge_artifact_launch_agent_protected "$HOME/www/p6/target" || rc=$?
[[ $rc -eq 0 ]] || { echo "new reference rc=$rc"; exit 1; }
[[ $(calls) -eq 3 ]] || { echo "after change calls=$(calls)"; exit 1; }
# A plist linked in from elsewhere (a dotfiles checkout) is followed, so an edit
# to its target is seen too.
mkdir -p "$HOME/dotfiles"
sed "s#/www/p1/#/www/p5/#; s#com.example.one#com.example.three#" \
    "$HOME/Library/LaunchAgents/com.example.one.plist" > "$HOME/dotfiles/three.plist"
/usr/bin/sed -i '' "s#/www/p5/#/www/p4/#" "$HOME/dotfiles/three.plist"
ln -s "$HOME/dotfiles/three.plist" "$HOME/Library/LaunchAgents/com.example.three.plist"
rc=0
purge_artifact_launch_agent_protected "$HOME/www/p4/target" || rc=$?
[[ $rc -eq 0 ]] || { echo "linked rc=$rc"; exit 1; }
SECONDS=$((SECONDS + 3))
/usr/bin/sed -i '' "s#/www/p4/#/www/p5/#" "$HOME/dotfiles/three.plist"
rc=0
purge_artifact_launch_agent_protected "$HOME/www/p5/target" || rc=$?
[[ $rc -eq 0 ]] || { echo "edited link target rc=$rc"; exit 1; }
# A stalled stat on a symlinked LaunchAgent fails closed (status 2) instead of
# hanging or reusing the previous snapshot.
run_with_timeout() {
    shift
    case "$1" in
        "$STAT_BSD") return 124 ;;
        *) "$@" ;;
    esac
}
rc=0
purge_artifact_launch_agent_protected "$HOME/www/p2/target" || rc=$?
[[ $rc -eq 2 ]] || { echo "stalled stat rc=$rc"; exit 1; }
rm -f "$count_file"
SCRIPT
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"UNCHANGED_CALLS=1"* ]] || { echo "$output"; return 1; }
}

@test "purge fails closed when LaunchAgents directory is unreadable" {
    local la_dir="$HOME/Library/LaunchAgents"
    local proj="$HOME/www/unreadable-la"
    mkdir -p "$la_dir" "$proj/target"
    touch "$proj/Cargo.toml"
    chmod 000 "$la_dir"
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PROJ="$proj" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() {
    shift
    case "$1" in
        /usr/sbin/lsof) printf 'p123\nfcwd\nn/unrelated\nf3\nn/elsewhere\n' ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
rc=0
is_protected_purge_artifact "$PROJ/target" || rc=$?
echo "RC=$rc UNVERIFIED=$PURGE_PROTECTION_UNVERIFIED"
SCRIPT
    chmod 755 "$la_dir"
    rm -f "$la_dir"/*.plist
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RC=0 UNVERIFIED=true"* ]] || { echo "$output"; return 1; }
}

@test "a selected build folder refused because a LaunchAgent references it says so" {
    local la_dir="$HOME/Library/LaunchAgents"
    local project="$HOME/www/la-selected"
    mkdir -p "$la_dir" "$project/dist" "$HOME/.config/mole" "$HOME/.cache/mole"
    touch "$project/package.json"
    head -c 4096 /dev/zero > "$project/dist/server.js"
    touch -t 202001010000 "$project/dist/server.js" "$project/dist" "$project/package.json"
    printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"
    rm -f "$la_dir"/*.plist
    cat > "$la_dir/com.example.selected.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.selected</string>
    <key>ProgramArguments</key>
    <array>
        <string>/opt/homebrew/bin/node</string>
        <string>$project/dist/server.js</string>
    </array>
</dict>
</plist>
EOF
    local mode dry real
    for mode in 1 0; do
        run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" DRY="$mode" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
filter_protected_artifacts() { cat; }
eval "real_$(declare -f is_protected_purge_artifact)"
protection_calls=0
is_protected_purge_artifact() {
    [[ "$1" == */www/la-selected/dist ]] && protection_calls=$((protection_calls + 1))
    if [[ $protection_calls -eq 1 && "$1" == */www/la-selected/dist ]]; then
        PURGE_PROTECTION_UNVERIFIED=false
        PURGE_PROTECTION_REASON=""
        return 1
    fi
    real_is_protected_purge_artifact "$@"
}
MOLE_DRY_RUN="$DRY" MOLE_PURGE_YES=1 clean_project_artifacts < /dev/null || true
SCRIPT
        if [[ "$mode" == 1 ]]; then dry="$output"; else real="$output"; fi
    done
    rm -f "$la_dir"/*.plist
    [ -f "$project/dist/server.js" ] || { echo "$real"; return 1; }
    [[ "$dry" != *"[DRY RUN] ~/www/la-selected/dist"* ]] || { echo "$dry"; return 1; }
    [[ "$dry" == *"referenced by a LaunchAgent"* ]] || { echo "$dry"; return 1; }
    [[ "$real" == *"referenced by a LaunchAgent"* ]] || { echo "$real"; return 1; }
}

@test "a LaunchAgent refusal names its reason at the review recheck and at the final removal check" {
    # The final check printed "final removal check failed" for an artifact a
    # LaunchAgent started to reference between review and removal.
    local count
    count=$(grep -c 'referenced by a LaunchAgent; unload or update the plist, then run mo purge again' "$PROJECT_ROOT/lib/clean/project.sh")
    [ "$count" -eq 2 ] || { echo "sites: $count"; return 1; }
    run grep -B2 'final removal check failed; re-run mo purge to review it again' "$PROJECT_ROOT/lib/clean/project.sh"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"referenced by a LaunchAgent"* ]] || { echo "$output"; return 1; }
}

@test "purge lsof snapshot discards stderr and invalidates previous evidence" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mode=clean
run_with_timeout() {
    printf 'p123\nf3\nn/current\n'
    if [[ "$mode" == warning ]]; then
        printf '%s\n' 'lsof: WARNING: incomplete listing' >&2
    fi
}
_PURGE_SINK_LISTING='n/old-cache'
_PURGE_SINK_LISTING_SECOND="$SECONDS"
_purge_take_lsof_snapshots
[[ "$_PURGE_OPEN_SNAPSHOT" == $'p123\nf3\nn/current' ]] || exit 1
[[ "$_PURGE_SINK_LISTING" == 'n/old-cache' ]] || exit 1
mode=warning
_purge_take_lsof_snapshots
[[ -z "$_PURGE_OPEN_SNAPSHOT" ]] || exit 1
_PURGE_SINK_LISTING_SECOND=-1
rc=0
_purge_open_listing || rc=$?
[[ "$rc" -eq 2 && -z "$_PURGE_OPEN_LISTING" ]] || exit 1
[[ -z "$_PURGE_SINK_LISTING" && -z "$_PURGE_SINK_LISTING_SECOND" ]] || exit 1
SCRIPT
    [ "$status" -eq 0 ]
}

@test "LaunchAgent fingerprint tracks chmod changes and tolerates dangling plist symlinks" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
la="$HOME/Library/LaunchAgents"
mkdir -p "$la"
printf '<plist/>' > "$la/com.example.test.plist"
chmod 600 "$la/com.example.test.plist"
fp1=$(_purge_launch_agent_fingerprint)
chmod 644 "$la/com.example.test.plist"
fp2=$(_purge_launch_agent_fingerprint)
[[ -n "$fp1" && -n "$fp2" && "$fp1" != "$fp2" ]] || exit 1

ln -s "$HOME/nonexistent.plist" "$la/com.example.dangling.plist"
fp3=$(_purge_launch_agent_fingerprint)
[[ -n "$fp3" && "$fp3" != "$fp2" ]] || exit 2
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "lake_package_build_dirs rejects manifest names with control characters" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
proj="$HOME/lean-proj"
mkdir -p "$proj/packages/evil"
printf '{"packages":[{"name":"evil\\n../escape","dir":"packages/evil"}]}' > "$proj/lake-manifest.json"
out=$(lake_package_build_dirs "$proj")
[[ -z "$out" ]] || { echo "unexpected: $out"; exit 1; }
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "is_project_container skips home-root cloud sync folders and links into them" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
for name in Dropbox "Dropbox (Personal)" "OneDrive" "Google Drive" "My Drive" "Box Sync" MEGA MEGAsync "Nutstore Files" "坚果云" Nextcloud pCloudDrive; do
    mkdir -p "$HOME/$name/proj"
    printf '{}' > "$HOME/$name/proj/package.json"
    ! is_project_container "$HOME/$name" || { echo "sync folder admitted: $name"; exit 1; }
done
ln -s "$HOME/Dropbox/proj" "$HOME/work-link"
! is_project_container "$HOME/work-link" || { echo "symlink into Dropbox admitted"; exit 1; }
mkdir -p "$HOME/code/proj"
printf '{}' > "$HOME/code/proj/package.json"
is_project_container "$HOME/code" || { echo "normal code folder rejected"; exit 1; }
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "_purge_take_launch_agent_snapshots fails closed on unreadable plist or EACCES link, skips dangling links" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
la=$(mktemp -d "$HOME/la-unreadable.XXXXXX")
_MOLE_PURGE_LAUNCH_AGENTS_DIR="$la"

# Dangling symlink and symlink loop are skipped (launchd cannot load them).
ln -s "$HOME/missing.plist" "$la/com.example.dangling.plist"
ln -s "$la/com.example.loop-b.plist" "$la/com.example.loop-a.plist"
ln -s "$la/com.example.loop-a.plist" "$la/com.example.loop-b.plist"
_purge_take_launch_agent_snapshots
[[ "$_PURGE_LAUNCH_AGENT_SNAPSHOT_STATE" == "ok" ]] || { echo "dangling/loop failed closed"; exit 1; }

# Unreadable regular plist (0000) must fail closed.
printf '<plist/>' > "$la/com.example.secret.plist"
chmod 000 "$la/com.example.secret.plist"
_purge_take_launch_agent_snapshots
state_unreadable="$_PURGE_LAUNCH_AGENT_SNAPSHOT_STATE"
chmod 644 "$la/com.example.secret.plist"
rm -f "$la/com.example.secret.plist"
[[ "$state_unreadable" == "error" ]] || { echo "unreadable plist did not fail closed: $state_unreadable"; exit 1; }

# Symlink into unsearchable directory (EACCES) must fail closed.
locked=$(mktemp -d "$HOME/locked-dir.XXXXXX")
printf '<plist/>' > "$locked/agent.plist"
ln -s "$locked/agent.plist" "$la/com.example.locked.plist"
chmod 000 "$locked"
_purge_take_launch_agent_snapshots
state_eacces="$_PURGE_LAUNCH_AGENT_SNAPSHOT_STATE"
chmod 755 "$locked"
[[ "$state_eacces" == "error" ]] || { echo "EACCES symlink did not fail closed: $state_eacces"; exit 1; }
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "is_protected_purge_artifact filters paths that should_protect_path refuses" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
protected_cache="$HOME/www/repo/.claude/skills/helper/__pycache__"
mkdir -p "$protected_cache"
printf 'x' > "$protected_cache/mod.pyc"
is_protected_purge_artifact "$protected_cache" || { echo "protected .claude/skills/__pycache__ was offered"; exit 1; }
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge keeps a Terragrunt cache that holds local Terraform state or its backups" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_artifact_in_use() { return 1; }
purge_artifact_launch_agent_protected() { return 1; }
for state in terraform.tfstate terraform.tfstate.backup terraform.tfstate.1700000000.backup errored.tfstate \
    prod.tfstate.bak PROD.TFSTATE terraform.tfstate.d/dev/terraform.tfstate \
    .terraform/terraform.tfstate.d/dev/terraform.tfstate; do
    project="$HOME/www/${state//\//-}"
    cache="$project/.terragrunt-cache"
    module="$cache/hash/source"
    mkdir -p "$module/.terraform/providers" "$module/terraform.tfstate.d/dev" "$module/.terraform/terraform.tfstate.d/dev"
    touch "$project/terragrunt.hcl" "$module/.terraform/terraform.tfstate" \
        "$module/.terraform/terraform.tfstate.backup" "$module/.terraform/providers/plugin"
    # The backend record alone is written again by init.
    rc=0
    is_protected_purge_artifact "$cache" || rc=$?
    [[ $rc -eq 1 ]] || { echo "provider cache refused: $rc"; exit 1; }
    touch "$module/$state"
    is_protected_purge_artifact "$cache" || { echo "offered: $state"; exit 1; }
    [[ "$PURGE_PROTECTION_UNVERIFIED" == false ]] || exit 1
done
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "is_protected_purge_artifact checks node_modules authored content and newer edits in one find walk" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc << 'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
find_log="$HOME/find-calls"
: > "$find_log"
proj="$HOME/www/single-walk"
mkdir -p "$proj/node_modules/.vite" "$proj/node_modules/.cache/nested" "$proj/node_modules/pkg"
touch -t 202401010000 "$proj/package.json" "$proj/package-lock.json" "$proj/node_modules/.package-lock.json" "$proj/node_modules/pkg/index.js"
touch -t 202402010000 "$proj/node_modules/.vite/deps.json"
lsof_out=$'p123\nfcwd\nn/unrelated\n'
run_with_timeout() {
    shift
    case "$1" in
        /usr/bin/find)
            echo "find $*" >> "$find_log"
            "$@"
            ;;
        /usr/sbin/lsof) printf '%s' "$lsof_out" ;;
        pgrep) return 1 ;;
        *) "$@" ;;
    esac
}
rc=0
is_protected_purge_artifact "$proj/node_modules" || rc=$?
[[ $rc -eq 1 ]] || { echo "expected idle node_modules rc=1, got $rc"; exit 1; }
find_calls=$(wc -l < "$find_log" | tr -d ' ')
[[ "$find_calls" -eq 1 ]] || { echo "expected 1 merged find walk, got $find_calls"; cat "$find_log"; exit 1; }

# Symlinked project path reuses the resolved physical path and still walks once.
ln -s "$proj" "$HOME/www/single-walk-link"
: > "$find_log"
rc=0
is_protected_purge_artifact "$HOME/www/single-walk-link/node_modules" || rc=$?
[[ $rc -eq 1 ]] || { echo "expected symlinked idle node_modules rc=1, got $rc"; exit 1; }
find_calls=$(wc -l < "$find_log" | tr -d ' ')
[[ "$find_calls" -eq 1 ]] || { echo "expected 1 merged find walk for symlinked path, got $find_calls"; cat "$find_log"; exit 1; }

# Authored content nested inside build caches must still be caught.
touch -t 202401010000 "$proj/node_modules/.cache/nested/errored.tfstate"
is_protected_purge_artifact "$proj/node_modules" || { echo "missed a state file in .cache"; exit 1; }
rm -f "$proj/node_modules/.cache/nested/errored.tfstate"

touch -t 202401010000 "$proj/node_modules/.vite/sol-keypair.json"
: > "$find_log"
rc=0
is_protected_purge_artifact "$proj/node_modules" || rc=$?
[[ $rc -eq 0 ]] || { echo "expected keypair inside .vite to protect node_modules, got $rc"; exit 1; }
rm -f "$proj/node_modules/.vite/sol-keypair.json"

mkdir -p "$proj/node_modules/.cache/nested/.git"
rc=0
is_protected_purge_artifact "$proj/node_modules" || rc=$?
[[ $rc -eq 0 ]] || { echo "expected .git inside .cache to protect node_modules, got $rc"; exit 1; }
rmdir "$proj/node_modules/.cache/nested/.git"

# Newer package edit protects node_modules in one walk without masking in_use.
touch -t 202403010000 "$proj/node_modules/pkg/index.js"
: > "$find_log"
rc=0
is_protected_purge_artifact "$proj/node_modules" || rc=$?
[[ $rc -eq 0 ]] || { echo "expected modified node_modules rc=0, got $rc"; exit 1; }
find_calls=$(wc -l < "$find_log" | tr -d ' ')
[[ "$find_calls" -eq 1 ]] || { echo "expected 1 merged find walk for modified node_modules, got $find_calls"; cat "$find_log"; exit 1; }

phys_nm=$(cd "$proj/node_modules" && /bin/pwd -P)
lsof_out=$'p99999\nfcwd\nn'"$phys_nm"$'\n'
_purge_outside_process_among() { return 0; }
_PURGE_SINK_LISTING=""
_PURGE_SINK_LISTING_SECOND=""
rc=0
is_protected_purge_artifact "$proj/node_modules" || rc=$?
[[ $rc -eq 0 && "$PURGE_PROTECTION_REASON" == "in_use" ]] || {
    echo "expected in_use reason to take precedence, got rc=$rc reason=$PURGE_PROTECTION_REASON"
    exit 1
}
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "_purge_path_regex ASCII fast path matches the escaped reference output" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

# Pre-change body, kept as the byte-identical reference.
_ref_regex() {
    local regex="" path spelling conversion form
    for path in "$@"; do
        for spelling in "$path" "${path#/private}"; do
            case "$spelling" in
                /tmp | /tmp/* | /var | /var/* | /etc | /etc/* | "$path") ;;
                *) continue ;;
            esac
            regex+="${regex:+|}$(_mole_regex_escape "$spelling")"
            [[ -n "$(LC_ALL=C printf '%s' "$spelling" | LC_ALL=C /usr/bin/tr -d ' -~')" ]] || continue
            for conversion in "UTF-8-MAC UTF-8" "UTF-8 UTF-8-MAC"; do
                form=$(printf '%s' "$spelling" | /usr/bin/iconv -f "${conversion% *}" -t "${conversion#* }" 2> /dev/null) || continue
                [[ -z "$form" || "$form" == "$spelling" ]] || regex+="|$(_mole_regex_escape "$form")"
            done
        done
    done
    printf '(%s)([^[:alnum:]._-]|$)' "$regex"
}

_assert_same() {
    local new ref
    new=$(_purge_path_regex "$@")
    ref=$(_ref_regex "$@")
    [[ "$new" == "$ref" ]] || {
        printf 'mismatch for args:'
        printf ' %q' "$@"
        printf '\nnew=%q\nref=%q\n' "$new" "$ref"
        exit 1
    }
}

_assert_same /Users/me/www/app/node_modules
_assert_same /Users/me/my.project/target
_assert_same '/Users/me/a+b (copy)/build'
_assert_same '/Users/me/x[1]/dist'
_assert_same '/Users/me/q?/a|b/$HOME^/c{d}/e*f/g\h'
_assert_same /Users/me/項目/node_modules
_assert_same "/Users/me/caf$(printf '\xc3\xa9')/target"
_assert_same "/Users/me/cafe$(printf '\xcc\x81')/target"
_assert_same /private/tmp/proj/target
_assert_same /private/var/folders/x/target
_assert_same /Users/me/a /Users/me/b.c

re=$(_purge_path_regex "/Users/me/my.project/target")
printf '%s\n' "/Users/me/my.project/target" | grep -Eq "$re"
! printf '%s\n' "/Users/me/myXproject/target" | grep -Eq "$re"
SCRIPT
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge anchors relative project arguments to the matching process cwd" {
    # pgrep sees the whole host, but the cwd snapshot covers only this holder.
    local root="$BATS_TEST_TMPDIR/relative" suffix="$$"
    mkdir -p "$root/tools" "$root/active-$suffix" "$root/other/active-$suffix" "$root/idle-$suffix"
    touch "$root/active-$suffix/server.py"
    (cd "$root/tools" && exec /usr/bin/perl -e 'sleep 20' "../active-$suffix/server.py") &
    local holder=$!
    sleep 0.2
    run env ROOT="$root" SUFFIX="$suffix" HOLDER="$holder" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
root=$(cd "$ROOT" && pwd -P)
_PURGE_OPEN_SNAPSHOT=$(LC_ALL=C /usr/sbin/lsof -a -p "$HOLDER" -d cwd -Fpfn 2> /dev/null)
for project in active other/active idle; do
    rc=0
    purge_node_project_running "$root/$project-$SUFFIX" || rc=$?
    echo "$project=$rc"
done
SCRIPT
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = $'active=0\nother/active=1\nidle=1' ] || { echo "$output"; return 1; }
}

@test "purge anchors relative project arguments below a non-ASCII parent" {
    # lsof spells the parent \xHH in the C locale while pgrep prints the
    # argument raw, so the joined path never matched the project.
    local root="$BATS_TEST_TMPDIR/项目 é" suffix="$$"
    root="${root// /-}"
    mkdir -p "$root/tools" "$root/active-$suffix" "$root/idle-$suffix" "$root/other/active-$suffix" "$root/目录-$suffix"
    (cd "$root" && exec /usr/bin/perl -e 'sleep 20' "active-$suffix/server.py") &
    local holder=$!
    (cd "$root/tools" && exec /usr/bin/perl -e 'sleep 20' "../目录-$suffix/server.py") &
    local second=$!
    sleep 0.2
    run env ROOT="$root" SUFFIX="$suffix" HOLDERS="$holder,$second" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'SCRIPT'
set -euo pipefail
export LC_ALL=C LANG=C
source "$PROJECT_ROOT/lib/clean/project.sh"
root=$(cd "$ROOT" && pwd -P)
for locale in C en_US.UTF-8; do
    _PURGE_OPEN_SNAPSHOT=$(LC_ALL="$locale" /usr/sbin/lsof -a -p "$HOLDERS" -d cwd -Fpfn 2> /dev/null)
    for project in active 目录 other/active idle; do
        rc=0
        purge_node_project_running "$root/$project-$SUFFIX" || rc=$?
        echo "$locale:$project=$rc"
    done
done
SCRIPT
    kill "$holder" "$second" 2> /dev/null || true
    wait "$holder" "$second" 2> /dev/null || true
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = $'C:active=0\nC:目录=0\nC:other/active=1\nC:idle=1\nen_US.UTF-8:active=0\nen_US.UTF-8:目录=0\nen_US.UTF-8:other/active=1\nen_US.UTF-8:idle=1' ] || { echo "$output"; return 1; }
}

@test "purge relative argument check reads only the current user's processes" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
# pgrep over two users' processes. lsof lists only the current user's, so
# another user's process never has a cwd in the evidence.
run_with_timeout() {
    shift
    [[ "$1" == pgrep ]] || return 2
    local found=false
    if [[ " $* " != *" -u $(id -u) "* ]]; then
        echo "201 /usr/sbin/distnoted agent"
        found=true
    fi
    if [[ -n "$own_command" ]]; then
        echo "$own_command"
        found=true
    fi
    [[ "$found" == true ]]
}
_purge_outside_process_among() { [[ "$1" == 456 ]]; }
evidence=$'p456\nfcwd\nn/work/tools'
for own_command in "" "123 node agent/server.js" "456 perl ../agent/server.py"; do
    rc=0
    _purge_relative_project_args "/work/agent" "$evidence" "" || rc=$?
    echo "[$own_command] $rc"
done
SCRIPT
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = $'[] 1\n[123 node agent/server.js] 2\n[456 perl ../agent/server.py] 0' ] || { echo "$output"; return 1; }
}

@test "missing process cwd and ambiguous spaced arguments cannot establish idle" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() { printf '%s\n' "$command_line"; }
for project in "/work/active" "/work/My Project"; do
    command_line="123 perl ../active/server.py"
    evidence=$'p456\nfcwd\nn/work/tools'
    if [[ "$project" == *" "* ]]; then
        command_line="123 perl ../My Project/server.py"
        evidence=$'p123\nfcwd\nn/work/tools'
    fi
    rc=0
    _purge_relative_project_args "$project" "$evidence" "" || rc=$?
    [[ $rc -eq 2 ]] || exit 1
done
command_line="123 perl ../active/server=dev.py"
_purge_outside_process_among() { [[ "$1" == 123 ]]; }
_purge_relative_project_args "/work/active" "$evidence" ""
_purge_relative_project_args "/work/active/" "$evidence" ""
rc=0
_purge_relative_project_args "/" "$evidence" "" || rc=$?
[[ $rc -eq 2 ]] || exit 1
SCRIPT
    [ "$status" -eq 0 ]
}

@test "mo purge explains kept Bun node_modules with no install record on empty and non-empty scans (#2766)" {
    local root="$HOME/bun-purge-notice"
    mkdir -p "$root/bun-hoisted/node_modules/is-odd" "$root/bun-isolated/node_modules/.bun"
    printf '{"name":"bun-hoisted"}\n' > "$root/bun-hoisted/package.json"
    printf '{}\n' > "$root/bun-hoisted/bun.lock"
    printf 'module.exports = 1;\n' > "$root/bun-hoisted/node_modules/is-odd/index.js"
    printf '{"name":"bun-isolated"}\n' > "$root/bun-isolated/package.json"
    printf 'lockb' > "$root/bun-isolated/bun.lockb"
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$root" > "$HOME/.config/mole/purge_paths"

    run env HOME="$HOME" MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" purge --dry-run < /dev/null
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Kept node_modules in projects with a Bun lockfile but no matching install record."* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"No old project artifacts to clean"* ]] || { echo "$output"; return 1; }
    [ -d "$root/bun-hoisted/node_modules" ]
    [ -d "$root/bun-isolated/node_modules" ]

    # With a recent npm project beside the Bun one, --dry-run hits "No items selected"
    # and still explains why the Bun node_modules folders were kept.
    mkdir -p "$root/npm-recent/node_modules/pkg"
    printf '{"name":"npm-recent"}\n' > "$root/npm-recent/package.json"
    printf '{}\n' > "$root/npm-recent/package-lock.json"
    printf '{}\n' > "$root/npm-recent/node_modules/.package-lock.json"
    touch -t 202001010000 "$root/npm-recent/node_modules/pkg"

    run env HOME="$HOME" MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" purge --dry-run < /dev/null
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"Kept node_modules in projects with a Bun lockfile but no matching install record."* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"No items selected"* ]] || { echo "$output"; return 1; }

    rm -rf "$root"
}

@test "mo purge skips Bun notice for mixed npm-installed projects and authored or whitelisted folders (#2766)" {
    local root="$HOME/bun-purge-no-notice"
    mkdir -p "$root/mixed/node_modules/pkg" "$root/authored/node_modules/.git" "$root/whitelisted/node_modules/pkg"
    printf '{"name":"mixed"}\n' > "$root/mixed/package.json"
    printf '{}\n' > "$root/mixed/bun.lock"
    printf '{}\n' > "$root/mixed/package-lock.json"
    printf 'old\n' > "$root/mixed/node_modules/pkg/index.js"
    touch -t 202001010000 "$root/mixed/node_modules/pkg/index.js"
    printf '{}\n' > "$root/mixed/node_modules/.package-lock.json"
    touch -t 202001010100 "$root/mixed/node_modules/.package-lock.json" "$root/mixed/node_modules"

    printf '{"name":"authored"}\n' > "$root/authored/package.json"
    printf '{}\n' > "$root/authored/bun.lock"

    printf '{"name":"whitelisted"}\n' > "$root/whitelisted/package.json"
    printf '{}\n' > "$root/whitelisted/bun.lock"

    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$root" > "$HOME/.config/mole/purge_paths"
    printf '%s\n' "$root/whitelisted/node_modules" > "$HOME/.config/mole/whitelist"

    run env HOME="$HOME" MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" purge --dry-run < /dev/null
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *"Kept node_modules in projects with a Bun lockfile"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"mixed/node_modules"* ]] || { echo "$output"; return 1; }

    rm -rf "$root" "$HOME/.config/mole/whitelist"
}
