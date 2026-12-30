#!/usr/bin/env bats

load helpers/common
load helpers/purge

setup_file() {
	export MOLE_PURGE_YES=1
	mole_test_setup_home purge-home
}

teardown_file() {
	mole_test_teardown_home
}

setup() {
	purge_test_setup_case
}

@test "purge Git probe never invokes the Apple shim without developer tools" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
unset DEVELOPER_DIR
ln -s /usr/bin/git "$HOME/git-shim-alias"
command() {
    if [[ "$*" == '-v git' ]]; then echo "$git_command"; else builtin command "$@"; fi
}

run_with_timeout() {
    shift
    case "$1" in
        /usr/bin/xcode-select) return 1 ;;
        env) echo UNEXPECTED_GIT_SHIM; return 0 ;;
        *) "$@" ;;
    esac
}
for git_command in /usr/bin/git "$HOME/git-shim-alias"; do
    rc=0
    mole_git_ls_files "$HOME" '' "$HOME" || rc=$?
    [[ $rc -ne 0 ]] || exit 1
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" != *UNEXPECTED_GIT_SHIM* ]]
}

@test "purge Git probes ask xcode-select once and never keep a failed answer" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
unset DEVELOPER_DIR
mkdir -p "$HOME/repo/.git" "$HOME/repo/build" "$HOME/repo/dist" "$HOME/dev/usr/bin"
printf '#!/bin/sh\nexit 0\n' > "$HOME/dev/usr/bin/git"
chmod +x "$HOME/dev/usr/bin/git"
command() {
    if [[ "$*" == '-v git' ]]; then echo /usr/bin/git; else builtin command "$@"; fi
}
xcode_select_state=fail
run_with_timeout() {
    shift
    case "$1" in
        /usr/bin/xcode-select)
            echo asked >> "$HOME/xcode-select.calls"
            [[ "$xcode_select_state" == ok ]] || return 1
            echo "$HOME/dev"
            ;;
        *) "$@" ;;
    esac
}
rc=0
mole_path_has_git_tracked_files "$HOME/repo/build" || rc=$?
[[ $rc -eq 2 ]] || exit 1
xcode_select_state=ok
for path in build dist build; do
    rc=0
    mole_path_has_git_tracked_files "$HOME/repo/$path" || rc=$?
    [[ $rc -eq 1 ]] || exit 1
done
(mole_git_ls_files "$HOME/repo" '' "$HOME/repo" > /dev/null) || exit 1
wc -l < "$HOME/xcode-select.calls" | tr -d ' '
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$output" = "2" ]
}

@test "purge filter asks xcode-select once for its workers and never without a repository" {
    # Outside the checkout, so plain/build is not inside Mole's own repository.
    local filter_home="$BATS_TEST_TMPDIR/filter-home"
    mkdir -p "$filter_home"
    run env HOME="$filter_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
unset DEVELOPER_DIR
mkdir -p "$HOME/repo/.git" "$HOME/repo/a" "$HOME/repo/b" "$HOME/repo/c" "$HOME/plain/build"
command() {
    if [[ "$*" == '-v git' ]]; then echo /usr/bin/git; else builtin command "$@"; fi
}
run_with_timeout() {
    shift
    case "$1" in
        /usr/bin/xcode-select) echo asked >> "$HOME/xcode-select.calls"; echo "$HOME/dev" ;;
        *) "$@" ;;
    esac
}
_purge_take_lsof_snapshots() { :; }
is_protected_purge_artifact() {
    # Like the real probe, only a path inside a repository asks.
    if mole_find_git_repo_root "$1"; then mole_git_selected_developer_dir ''; fi
    return 1
}
calls() { [[ -f "$HOME/xcode-select.calls" ]] && wc -l < "$HOME/xcode-select.calls" | tr -d ' ' || echo 0; }
: | filter_protected_artifacts > /dev/null
printf '%s\n' "$HOME/plain/build" | filter_protected_artifacts > /dev/null
echo "outside=$(calls)"
printf '%s\n' "$HOME/repo/a" "$HOME/repo/b" "$HOME/repo/c" | filter_protected_artifacts > /dev/null
echo "repo=$(calls)"
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"outside=0"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"repo=1"* ]]
}

@test "purge node_modules requires an install record and preserves modified packages" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
project="$HOME/www/rebuildable"
mkdir -p "$project/node_modules/example"
touch "$project/package.json" "$project/package-lock.json"
touch -t 202001010000 "$project/node_modules/example/index.js"
is_protected_purge_artifact "$project/node_modules" || exit 1
touch -t 202001020000 "$project/node_modules/.package-lock.json"
purge_node_project_running() { return 1; }
if is_protected_purge_artifact "$project/node_modules"; then exit 1; fi
touch -t 202001030000 "$project/node_modules/example/index.js"
is_protected_purge_artifact "$project/node_modules" || exit 1
touch -t 202001010000 "$project/node_modules/example/index.js"
purge_node_project_running() { return 0; }
is_protected_purge_artifact "$project/node_modules" || exit 1
purge_node_project_running() { return 2; }
is_protected_purge_artifact "$project/node_modules" || exit 1
[[ "$PURGE_PROTECTION_UNVERIFIED" == true ]]
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "purge node_modules ignores Finder metadata as a package edit (#2157)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_artifact_in_use() { return 1; }
purge_node_project_running() { return 1; }

project="$HOME/www/finder-metadata"
artifact="$project/node_modules"
mkdir -p "$artifact/pkg"
git init -q "$project"
touch "$project/package.json" "$project/package-lock.json"
touch -t 202001010000 "$artifact/pkg/index.js" "$artifact/pkg/.DS_Store"
touch -t 202001020000 "$artifact/.package-lock.json"

report_protection() {
    local rc=0
    is_protected_purge_artifact "$artifact" || rc=$?
    printf '%s=%s\n' "$1" "$rc"
}

report_protection baseline
touch "$artifact/pkg/.DS_Store"
report_protection finder-only
touch "$artifact/pkg/index.js"
report_protection package-edit
touch -t 202001010000 "$artifact/pkg/index.js"
git -C "$project" add -f -- node_modules/pkg/.DS_Store
report_protection tracked-finder-file
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'baseline=1\nfinder-only=1\npackage-edit=0\ntracked-finder-file=0' ]] || { echo "$output"; return 1; }
}

@test "purge node_modules ignores Vite and vitest caches as package edits" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_artifact_in_use() { return 1; }
purge_node_project_running() { return 1; }

project="$HOME/www/vitest-project"
artifact="$project/node_modules"
mkdir -p "$artifact/example"
touch "$project/package.json" "$project/package-lock.json"
touch -t 202001010000 "$artifact/example/index.js"
touch -t 202001020000 "$artifact/.package-lock.json"

report_protection() {
    local rc=0
    is_protected_purge_artifact "$artifact" || rc=$?
    printf '%s=%s\n' "$1" "$rc"
}
fresh() { mkdir -p "$(dirname "$1")" && touch "$1"; }
old() { touch -t 202001010000 "$1"; }

report_protection baseline
# What `vitest run` leaves behind with Vite 8 and vitest 5 defaults.
fresh "$artifact/.vite/deps/_metadata.json"
fresh "$artifact/.vite/vitest/da39a3ee5e6b4b0d3255bfef95601890afd80709/results.json"
fresh "$artifact/.vite-temp/vite.config.ts.timestamp-1764600000000.mjs"
fresh "$artifact/.vitest-cache/CACHEDIR.TAG"
fresh "$artifact/.vitest-cache/2f3d4cc4495037a372de305eb40ef11d745f00f7"
report_protection vite-caches
fresh "$artifact/example/.vite/deps/chunk.js"
report_protection nested-vite-dir
old "$artifact/example/.vite/deps/chunk.js"
fresh "$artifact/.vite-extra/patched.js"
report_protection look-alike-name
old "$artifact/.vite-extra/patched.js"
touch "$artifact/example/index.js"
report_protection package-edit
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'baseline=1\nvite-caches=1\nnested-vite-dir=0\nlook-alike-name=0\npackage-edit=0' ]] || { echo "$output"; return 1; }
}

@test "purge node_modules ignores the files pnpm writes after its install record" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_artifact_in_use() { return 1; }
purge_node_project_running() { return 1; }

# Runs the full guard, then the node_modules check on its own walk.
report_protection() {
    local full=0 alone=0
    is_protected_purge_artifact "$artifact" || full=$?
    _PURGE_NODE_MODULES_NEWER_CLEAN=""
    _PURGE_NODE_MODULES_NEWER_DIRTY=""
    purge_node_modules_is_protected "$artifact" || alone=$?
    printf '%s=%s,%s\n' "$1" "$full" "$alone"
}
install_project() {
    artifact="$1/node_modules"
    package="$artifact/.pnpm/example@1.0.0/node_modules/example"
    mkdir -p "$package" "$artifact/.bin"
    touch "$1/package.json" "$1/$2"
    touch -t 202001010000 "$package/index.js"
    touch -t 202001020000 "$artifact/$3"
}
after_record() { mkdir -p "$(dirname "$1")" && touch -t 202001020001 "$1"; }
shim() { after_record "$1" && chmod +x "$1"; }

# Brackets are glob characters to find -path.
install_project "$HOME/www/pnpm[1]" pnpm-lock.yaml .modules.yaml
# pnpm 9 writes the first two, pnpm 10 all three, pnpm 12 the first and last.
after_record "$artifact/.pnpm/lock.yaml"
shim "$artifact/.bin/example"
after_record "$artifact/.pnpm-workspace-state-v1.json"
report_protection install
for edit in "$package/index.js" "$artifact/.pnpm/lock.yaml.bak" "$artifact/.bin/store/example/index.js" \
    "$artifact/example/.bin/example" "$artifact/example/.pnpm-workspace-state-v1.json"; do
    shim "$edit"
    report_protection "${edit#"$artifact/"}"
    touch -t 202001010000 "$edit"
done
after_record "$artifact/.bin/notes.txt"
report_protection .bin/notes.txt
touch -t 202001010000 "$artifact/.bin/notes.txt"
report_protection restored

# npm links its .bin entries, so a newer regular file there is not its own.
install_project "$HOME/www/npm" package-lock.json .package-lock.json
report_protection npm-install
shim "$artifact/.bin/example"
report_protection npm-bin
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    local expected='install=1,1
.pnpm/example@1.0.0/node_modules/example/index.js=0,0
.pnpm/lock.yaml.bak=0,0
.bin/store/example/index.js=0,0
example/.bin/example=0,0
example/.pnpm-workspace-state-v1.json=0,0
.bin/notes.txt=0,0
restored=1,1
npm-install=1,1
npm-bin=0,0'
    [[ "$output" == "$expected" ]] || { echo "$output"; return 1; }
}

@test "mole_purge_is_cloud_synced_path matches only exact cloud roots and descendants" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
physical_home="$HOME/cloud-home-physical"
logical_home="$HOME/cloud-home-link"
mkdir -p "$physical_home"
ln -s "$physical_home" "$logical_home"
HOME="$logical_home"
source "$PROJECT_ROOT/lib/clean/purge_shared.sh"

mole_purge_is_cloud_synced_path "$HOME/Library/CloudStorage"
mole_purge_is_cloud_synced_path "$HOME/Library/CloudStorage/Provider/project/target"
mole_purge_is_cloud_synced_path "$HOME/Library/Mobile Documents"
mole_purge_is_cloud_synced_path "$HOME/Library/Mobile Documents/com~apple~CloudDocs/project/node_modules"
mole_purge_is_cloud_synced_path "$physical_home/Library/CloudStorage/Provider/project/target"
mole_purge_is_cloud_synced_path "$physical_home/Library/Mobile Documents/com~apple~CloudDocs/project/node_modules"

if mole_purge_is_cloud_synced_path "$HOME/Library/CloudStorageBackup/project/target"; then
	exit 1
fi
if mole_purge_is_cloud_synced_path "$HOME/Library/Mobile Documents-old/project/target"; then
	exit 1
fi
if mole_purge_is_cloud_synced_path "$physical_home/Library/CloudStorageBackup/project/target"; then
	exit 1
fi
if mole_purge_is_cloud_synced_path "$physical_home/Library/Mobile Documents-old/project/target"; then
	exit 1
fi
EOF

	[ "$status" -eq 0 ] || return 1
}

@test "is_safe_project_artifact: rejects shallow paths (protection against accidents)" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact '$HOME/www/node_modules' '$HOME/www'; then
            echo 'UNSAFE'
        else
            echo 'SAFE'
        fi
    ")
	[[ "$result" == "SAFE" ]]
}

@test "is_safe_project_artifact: allows proper project artifacts" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact '$HOME/www/myproject/node_modules' '$HOME/www'; then
            echo 'ALLOWED'
        else
            echo 'BLOCKED'
        fi
    ")
	[[ "$result" == "ALLOWED" ]]
}

@test "is_safe_project_artifact: rejects non-absolute paths" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact 'relative/path/node_modules' '$HOME/www'; then
            echo 'UNSAFE'
        else
            echo 'SAFE'
        fi
    ")
	[[ "$result" == "SAFE" ]]
}

@test "is_safe_project_artifact: validates depth calculation" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact '$HOME/www/project/subdir/node_modules' '$HOME/www'; then
            echo 'ALLOWED'
        else
            echo 'BLOCKED'
        fi
    ")
	[[ "$result" == "ALLOWED" ]]
}

@test "is_safe_project_artifact: allows direct child when search path is project root" {
	mkdir -p "$HOME/single-project/node_modules"
	touch "$HOME/single-project/package.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact '$HOME/single-project/node_modules' '$HOME/single-project'; then
            echo 'ALLOWED'
        else
            echo 'BLOCKED'
        fi
    ")

	[[ "$result" == "ALLOWED" ]]
}

@test "is_safe_project_artifact: accepts physical path under symlinked search root" {
	mkdir -p "$HOME/www/real/proj/node_modules"
	touch "$HOME/www/real/proj/package.json"
	ln -s "$HOME/www/real" "$HOME/www/link"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_safe_project_artifact '$HOME/www/real/proj/node_modules' '$HOME/www/link/proj'; then
            echo 'ALLOWED'
        else
            echo 'BLOCKED'
        fi
    ")

	[[ "$result" == "ALLOWED" ]]
}

@test "is_safe_configured_purge_artifact rejects paths outside configured roots" {
	mkdir -p "$HOME/www/project/node_modules" "$HOME/dev/other/node_modules"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        PURGE_SEARCH_PATHS=('$HOME/www')
        if is_safe_configured_purge_artifact '$HOME/dev/other/node_modules'; then
            echo 'UNSAFE'
        else
            echo 'BLOCKED'
        fi
    ")

	[[ "$result" == "BLOCKED" ]]
}

@test "is_safe_configured_purge_artifact checks a lexical owner before unrelated roots" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
PURGE_SEARCH_PATHS=("$HOME/unrelated" "$HOME/projects")
is_safe_project_artifact() {
	printf '%s\n' "$2" >> "$HOME/safety-roots"
	[[ "$2" == "$HOME/projects" ]]
}
is_safe_configured_purge_artifact "$HOME/projects/app/node_modules"
printf 'CALLS=%s ROOT=%s\n' \
	"$(wc -l < "$HOME/safety-roots" | tr -d ' ')" \
	"$(cat "$HOME/safety-roots")"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "CALLS=1 ROOT=$HOME/projects" ]] || return 1
}

@test "is_safe_configured_purge_artifact preserves physical alias fallback" {
	mkdir -p "$HOME/www/real/proj/node_modules"
	touch "$HOME/www/real/proj/package.json"
	ln -s "$HOME/www/real" "$HOME/www/link"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        PURGE_SEARCH_PATHS=('$HOME/www/link/proj')
        if is_safe_configured_purge_artifact '$HOME/www/real/proj/node_modules'; then
            echo 'ALLOWED'
        else
            echo 'BLOCKED'
        fi
    ")

	[[ "$result" == "ALLOWED" ]]
}

@test "compact_purge_scan_path keeps the tail of long purge paths visible" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_SKIP_MAIN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"
compact_purge_scan_path "$HOME/projects/team/service/very/deep/component/node_modules" 32
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == ".../deep/component/node_modules" ]]
}

@test "compact_purge_menu_path keeps the project tail visible" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
compact_purge_menu_path "$HOME/projects/team/service/very/deep/component/node_modules" 32
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == ".../deep/component/node_modules" ]]
}

@test "compact_purge_menu_path respects display width for a long CJK segment" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
result=$(compact_purge_menu_path '/项目项目项目项目项目项目项目项目项目项目项目项目' 10)
printf '%s\n' "$result"
[[ $(get_display_width "$result") -le 10 ]]
EOF

	[ "$status" -eq 0 ] || return 1
}

@test "format_purge_display preserves the cloud marker while compacting paths" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
result=$(format_purge_display '[cloud] ~/Library/CloudStorage/Provider/company/team/very/deep/project' node_modules 1GB 48)
printf '%s\n' "$result"
[[ "$result" == "[cloud] "* ]] || exit 1
[[ $(get_display_width "$result") -le 48 ]]
EOF

	[ "$status" -eq 0 ] || return 1
}

@test "format_purge_target_path rewrites home with tilde" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
format_purge_target_path "$HOME/www/app/node_modules"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == \~/www/app/node_modules ]]
}

@test "find_purge_project_root_for_artifact prefers the owning monorepo" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

artifact="$HOME/www/obelisk/apps/web/node_modules"
mkdir -p "$artifact"
touch "$HOME/www/obelisk/pnpm-workspace.yaml"
touch "$HOME/www/obelisk/apps/web/package.json"

find_purge_project_root_for_artifact "$artifact"
EOF

	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$HOME/www/obelisk" ] || return 1
}

@test "find_purge_project_root_for_artifact prefers a worktree over its nested package" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

artifact="$HOME/.codex/worktrees/obelisk/apps/web/node_modules"
mkdir -p "$artifact"
touch "$HOME/.codex/worktrees/obelisk/.git"
touch "$HOME/.codex/worktrees/obelisk/apps/web/package.json"

find_purge_project_root_for_artifact "$artifact"
EOF

	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$HOME/.codex/worktrees/obelisk" ] || return 1
}

@test "filter_nested_artifacts: removes nested node_modules" {
	mkdir -p "$HOME/www/project/node_modules/package/node_modules"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        printf '%s\n' '$HOME/www/project/node_modules' '$HOME/www/project/node_modules/package/node_modules' | \
        filter_nested_artifacts | wc -l | tr -d ' '
    ")

	[[ "$result" == "1" ]]
}

@test "filter_nested_artifacts: keeps independent artifacts" {
	mkdir -p "$HOME/www/project1/node_modules"
	mkdir -p "$HOME/www/project2/target"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        printf '%s\n' '$HOME/www/project1/node_modules' '$HOME/www/project2/target' | \
        filter_nested_artifacts | wc -l | tr -d ' '
    ")

	[[ "$result" == "2" ]]
}

@test "filter_nested_artifacts: removes Xcode build subdirectories (Mac projects)" {
	# Simulate Mac Xcode project with nested .build directories:
	# ~/www/testapp/build
	# ~/www/testapp/build/Framework.build
	# ~/www/testapp/build/Package.build
	mkdir -p "$HOME/www/testapp/build/Framework.build"
	mkdir -p "$HOME/www/testapp/build/Package.build"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        printf '%s\n' \
            '$HOME/www/testapp/build' \
            '$HOME/www/testapp/build/Framework.build' \
            '$HOME/www/testapp/build/Package.build' | \
        filter_nested_artifacts | wc -l | tr -d ' '
    ")

	# Should only keep the top-level 'build' directory, filtering out nested .build dirs
	[[ "$result" == "1" ]]
}

@test "purge content probes share the result-filter deadline (#1679)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture="$HOME/deadline-probes"
mkdir -p "$fixture/project/build"
touch "$fixture/project/.git"
run_with_timeout() {
    printf '%s\n' "$1" >> "$fixture/budgets"
    return 0
}
SECONDS=0
printf '%s\n' "$fixture/project/build" | filter_protected_artifacts 4
[[ $(wc -l < "$fixture/budgets") -ge 2 ]] || exit 1
while IFS= read -r budget; do
    [[ "$budget" -gt 0 && "$budget" -le 4 ]] || exit 1
done < "$fixture/budgets"
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"deadline-probes/project/build"* ]] || return 1
}

@test "purge discards a root when its final content probe exhausts the budget (#1679)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MO_USE_FIND=1 MO_PURGE_SCAN_TIMEOUT_SEC=2 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture="$HOME/deadline-root"
mkdir -p "$fixture/project/node_modules"
touch "$fixture/project/package.json"
purge_artifact_has_authored_content() {
    printf 'CONTENT_PROBE\n' >> "$fixture/trace"
    sleep 3
    return 1
}
result=0
scan_purge_targets "$fixture" "$fixture/result" || result=$?
[[ $(cat "$fixture/trace") == CONTENT_PROBE ]] || exit 1
mole_rc_timeout "$result" || exit 1
[[ ! -s "$fixture/result" ]] || exit 1
[[ ! -e "$fixture/result.processed" ]] || exit 1
printf 'INCOMPLETE_ROOT_KEPT\n'
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"INCOMPLETE_ROOT_KEPT"* ]] || return 1
}

# Vendor protection unit tests
@test "is_rails_project_root: detects valid Rails project" {
	mkdir -p "$HOME/www/test-rails/config"
	mkdir -p "$HOME/www/test-rails/bin"
	touch "$HOME/www/test-rails/config/application.rb"
	touch "$HOME/www/test-rails/Gemfile"
	touch "$HOME/www/test-rails/bin/rails"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_rails_project_root '$HOME/www/test-rails'; then
            echo 'YES'
        else
            echo 'NO'
        fi
    ")

	[[ "$result" == "YES" ]]
}

@test "is_rails_project_root: rejects non-Rails directory" {
	mkdir -p "$HOME/www/not-rails"
	touch "$HOME/www/not-rails/package.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_rails_project_root '$HOME/www/not-rails'; then
            echo 'YES'
        else
            echo 'NO'
        fi
    ")

	[[ "$result" == "NO" ]]
}

@test "is_go_project_root: detects valid Go project" {
	mkdir -p "$HOME/www/test-go"
	touch "$HOME/www/test-go/go.mod"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_go_project_root '$HOME/www/test-go'; then
            echo 'YES'
        else
            echo 'NO'
        fi
    ")

	[[ "$result" == "YES" ]]
}

@test "is_php_project_root: detects valid PHP Composer project" {
	mkdir -p "$HOME/www/test-php"
	touch "$HOME/www/test-php/composer.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_php_project_root '$HOME/www/test-php'; then
            echo 'YES'
        else
            echo 'NO'
        fi
    ")

	[[ "$result" == "YES" ]]
}

@test "is_protected_vendor_dir: protects Rails vendor" {
	mkdir -p "$HOME/www/rails-app/vendor"
	mkdir -p "$HOME/www/rails-app/config"
	touch "$HOME/www/rails-app/config/application.rb"
	touch "$HOME/www/rails-app/Gemfile"
	touch "$HOME/www/rails-app/config/environment.rb"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_vendor_dir '$HOME/www/rails-app/vendor'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	[[ "$result" == "PROTECTED" ]]
}

@test "is_protected_vendor_dir: does not protect PHP vendor" {
	mkdir -p "$HOME/www/php-app/vendor"
	touch "$HOME/www/php-app/composer.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_vendor_dir '$HOME/www/php-app/vendor'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	[[ "$result" == "NOT_PROTECTED" ]]
}

@test "is_project_container detects project indicators" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/Workspace2/project"
touch "$HOME/Workspace2/project/package.json"
if is_project_container "$HOME/Workspace2" 2; then
    echo "yes"
fi
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"yes"* ]]
}

@test "is_project_container rejects purge targets so artifacts are never scanned into (#1459)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

# Every npm package ships package.json, the first project indicator, so a
# stray ~/node_modules matches the container probe unless targets are rejected.
mkdir -p "$HOME/node_modules/markdown-it/dist"
printf '{"name":"markdown-it"}' > "$HOME/node_modules/markdown-it/package.json"
mkdir -p "$HOME/vendor/acme/lib"
printf '{"name":"acme/lib"}' > "$HOME/vendor/acme/composer.json"
mkdir -p "$HOME/Pods/SomePod"
printf 'x' > "$HOME/Pods/SomePod/Package.swift"

for artifact in node_modules vendor Pods; do
    if is_project_container "$HOME/$artifact" 2; then
        echo "FAIL: $artifact classified as container"
        exit 1
    fi
done

# A directory that is not a purge target still works.
mkdir -p "$HOME/Sources/app"
touch "$HOME/Sources/app/package.json"
is_project_container "$HOME/Sources" 2 || exit 1
echo ok
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"ok"* ]]
}

@test "purge emits no candidates inside a stray home-level node_modules (#1459)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

mkdir -p "$HOME/node_modules/markdown-it/dist" "$HOME/node_modules/khroma/build"
printf '{"name":"markdown-it"}' > "$HOME/node_modules/markdown-it/package.json"
printf '{"name":"khroma"}' > "$HOME/node_modules/khroma/package.json"

# Deleting node_modules/<pkg>/dist leaves the package half-installed and needs
# a network restore, so the container must never be discovered as a scan root.
discovered=$(discover_project_dirs)
if grep -Fxq "$HOME/node_modules" <<< "$discovered"; then
    echo "FAIL: stray node_modules discovered as a purge search path"
    exit 1
fi
echo ok
EOF

	[ "$status" -eq 0 ] || {
		echo "$output"
		return 1
	}
	[[ "$output" == *"ok"* ]]
}

@test "discover_project_dirs includes detected containers" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/CustomProjects/app"
touch "$HOME/CustomProjects/app/go.mod"
discover_project_dirs | grep -Fx "$HOME/CustomProjects"
EOF

	[ "$status" -eq 0 ]
}

@test "discover_project_dirs includes agent worktree containers" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.codex/worktrees/checkout/node_modules"
discover_project_dirs | grep -Fx "$HOME/.codex/worktrees"
EOF

	[ "$status" -eq 0 ]
}

@test "discover_project_dirs includes the T3 Code worktree container" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.t3/worktrees/project/checkout/node_modules"
discover_project_dirs | grep -Fx "$HOME/.t3/worktrees"
EOF

	[ "$status" -eq 0 ]
}

@test "T3 Code worktree discovery leaves the rest of its data directory out of scope" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.t3/worktrees/project/checkout" "$HOME/.t3/userdata" "$HOME/.t3/scratch"
discover_project_dirs | grep -F "$HOME/.t3"
EOF

	[[ "$status" -eq 0 ]] || return 1
	[ "$output" = "$HOME/.t3/worktrees" ] || return 1
}

@test "agent checkout roots reach purge and project caches without exposing neighbouring app data" {
    run env HOME="$HOME/checkouts-$BATS_TEST_NUMBER" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
roots=(".cursor/worktrees" ".local/share/opencode/worktree" ".paradev/worktrees" ".superset/worktrees")
for root in "${roots[@]}"; do
    mkdir -p "$HOME/$root/project/topic/target" "$HOME/${root%/*}/sessions/project/build"
    touch "$HOME/$root/project/topic/Cargo.toml" "$HOME/${root%/*}/sessions/project/package.json"
done
source "$PROJECT_ROOT/lib/clean/caches.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
discover_project_dirs > "$HOME/discovered"
discover_project_cache_roots > "$HOME/caches"
for list in discovered caches; do
    for root in "${roots[@]}"; do
        grep -Fxq "$HOME/$root" "$HOME/$list" || { echo "$list missed $root"; exit 1; }
    done
    [[ $(wc -l < "$HOME/$list") -eq 4 ]] || { cat "$HOME/$list"; exit 1; }
done
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "agent checkout roots skip linked containers, linked parents and a migrated Superset alias" {
    run env HOME="$HOME/checkouts-$BATS_TEST_NUMBER" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME/.paradev/worktrees/example" "$HOME/.cursor" "$HOME/.state/share/opencode/worktree"
ln -s "$HOME/.paradev" "$HOME/.superset"
ln -s "$HOME/.state" "$HOME/.local"
ln -s "$HOME/.state/share" "$HOME/.cursor/worktrees"
source "$PROJECT_ROOT/lib/clean/project.sh"
source "$PROJECT_ROOT/lib/clean/caches.sh"
for root in "${DEFAULT_PURGE_SEARCH_PATHS[@]}"; do
    case "$root" in
        "$HOME"/.cursor/* | "$HOME"/.local/* | "$HOME"/.superset/*) echo "$root"; exit 1 ;;
    esac
done
[[ "$(discover_project_dirs)" == "$HOME/.paradev/worktrees" ]] || exit 1
[[ "$(discover_project_cache_roots)" == "$HOME/.paradev/worktrees" ]] || exit 1
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "a linked agent folder listed in purge_paths is still searched" {
    run env HOME="$HOME/linked" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
mkdir -p "$HOME/dot/cursor/worktrees/app/topic/target" "$HOME/Projects/other/target" "$HOME/.config/mole"
HOME=$(cd "$HOME" && pwd -P)
ln -s "$HOME/dot/cursor" "$HOME/.cursor"
printf '%s\n' '~/.cursor/worktrees' > "$HOME/.config/mole/purge_paths"
source "$PROJECT_ROOT/lib/clean/project.sh"
source "$PROJECT_ROOT/lib/clean/caches.sh"
source "$PROJECT_ROOT/lib/clean/hints.sh"
real="$HOME/dot/cursor/worktrees"
[[ "${PURGE_SEARCH_PATHS[*]}" == "$real" ]] || { echo "purge: ${PURGE_SEARCH_PATHS[*]}"; exit 2; }
[[ "$(discover_project_cache_roots)" == "$real" ]] || { discover_project_cache_roots; exit 3; }
hint_is_local_dir() { printf '%s\n' "$1" >> "$HOME/hint-probed"; return 1; }
probe_project_artifact_hints
[[ "$(cat "$HOME/hint-probed")" == "$HOME/.cursor/worktrees" ]] || exit 4
scan_purge_targets() { printf '%s\n' "$1" >> "$HOME/scanned"; }
MOLE_DRY_RUN=1 clean_project_artifacts < /dev/null
[[ "$(sort -u "$HOME/scanned")" == "$real" ]] || exit 5
EOF
    [ "$status" -eq 0 ] || { echo "$status $output"; return 1; }
}

@test "discover_project_dirs still ignores unlisted dot directories" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.local/share/app"
touch "$HOME/.local/share/app/package.json"
discovered=$(discover_project_dirs)
if grep -Fq "$HOME/.local" <<< "$discovered"; then
	echo "leaked"
fi
EOF

	[[ "$status" -eq 0 ]] || return 1
	[[ "$output" != *"leaked"* ]] || return 1
}

@test "agent worktree container does not allow direct-child artifact removal" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" bash --noprofile --norc << 'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/.codex/worktrees/node_modules"
mkdir -p "$HOME/.codex/worktrees/checkout/node_modules"
if is_safe_project_artifact "$HOME/.codex/worktrees/node_modules" "$HOME/.codex/worktrees"; then
	echo "direct-child-allowed"
fi
if is_safe_project_artifact "$HOME/.codex/worktrees/checkout/node_modules" "$HOME/.codex/worktrees"; then
	echo "nested-allowed"
fi
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"nested-allowed"* ]] || return 1
	[[ "$output" != *"direct-child-allowed"* ]] || return 1
}

@test "save_discovered_paths writes config with tilde" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
save_discovered_paths "$HOME/Projects"
grep -q "^~/" "$HOME/.config/mole/purge_paths"
EOF

	[ "$status" -eq 0 ]
}

@test "write_purge_config rewrites the config when noclobber is inherited" {
	mkdir -p "$HOME/.config/mole"
	printf '%s\n' "$HOME/Old" > "$HOME/.config/mole/purge_paths"
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" SHELLOPTS=noclobber /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
save_discovered_paths "$HOME/Projects"
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	# shellcheck disable=SC2088  # the config stores a literal ~ path
	grep -Fxq '~/Projects' "$HOME/.config/mole/purge_paths" || { cat "$HOME/.config/mole/purge_paths"; return 1; }
	! grep -Fq "$HOME/Old" "$HOME/.config/mole/purge_paths" || { cat "$HOME/.config/mole/purge_paths"; return 1; }
}

@test "purge terminal preserves focus across resize and supports project navigation" {
	command -v python3 >/dev/null 2>&1 || skip "python3 not available"
	run python3 "$PROJECT_ROOT/tests/purge_menu_pty.py"
	[ "$status" -eq 0 ]
}

@test "select_purge_categories returns failure on empty input" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
if select_purge_categories; then
    exit 1
fi
EOF

	[ "$status" -eq 0 ]
}

@test "select_purge_categories restores caller EXIT/INT/TERM traps" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
trap 'echo parent-exit' EXIT
trap 'echo parent-int' INT
trap 'echo parent-term' TERM

before_exit=$(trap -p EXIT)
before_int=$(trap -p INT)
before_term=$(trap -p TERM)

PURGE_CATEGORY_SIZES="1"
PURGE_RECENT_CATEGORIES="false"
select_purge_categories "demo" <<< $'\n' > /dev/null 2>&1 || true

after_exit=$(trap -p EXIT)
after_int=$(trap -p INT)
after_term=$(trap -p TERM)

if [[ "$before_exit" == "$after_exit" && "$before_int" == "$after_int" && "$before_term" == "$after_term" ]]; then
    echo "PASS"
else
    echo "FAIL"
    echo "before_exit=$before_exit"
    echo "after_exit=$after_exit"
    echo "before_int=$before_int"
    echo "after_int=$after_int"
    echo "before_term=$before_term"
    echo "after_term=$after_term"
    exit 1
fi
EOF

    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS"* ]]
}

@test "select_purge_categories keeps the caller's handle_interrupt for later signals" {
    # bin/purge.sh arms `trap handle_interrupt INT TERM` before the menu and
    # relies on it through the removal phase that follows the menu.
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
handle_interrupt() {
    echo OUTER_INTERRUPT_MARKER
    exit 130
}
trap handle_interrupt INT TERM
original_interrupt=$(declare -f handle_interrupt)

PURGE_CATEGORY_SIZES="1"
PURGE_RECENT_CATEGORIES="false"
select_purge_categories "demo" <<< $'\n' > /dev/null 2>&1 || true

current_interrupt=$(declare -f handle_interrupt)
[[ "$current_interrupt" == "$original_interrupt" ]] || {
    printf 'caller handle_interrupt function was replaced:\n%s\n' "$current_interrupt" >&2
    exit 1
}
kill -TERM $$
echo AFTER_SIGNAL
EOF

    [ "$status" -eq 130 ] || { echo "status=$status $output"; return 1; }
    [[ "$output" == *OUTER_INTERRUPT_MARKER* ]] || return 1
    [[ "$output" != *AFTER_SIGNAL* ]] || return 1
}

@test "select_purge_categories names the destructive choice and keeps project skip visible when narrow" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

tput() {
	[[ "${1:-}" == "cols" ]] && printf '32\n'
}
PURGE_CATEGORY_SIZES="1"
PURGE_RECENT_CATEGORIES="false"
if select_purge_categories "~/work/obelisk 4KB | node_modules" <<< $'q\n'; then
	exit 1
fi
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Select Artifacts to Purge"* ]] || return 1
	[[ "$output" == *"X Skip"* ]] || return 1
	[[ "$output" != *"Select Categories to Clean"* ]] || return 1
}

@test "select_purge_categories shows exact project boundaries and selection feedback" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

tput() {
	case "${1:-}" in
		cols) printf '100\n' ;;
		lines) printf '24\n' ;;
	esac
}
PURGE_CATEGORY_SIZES="100,50,25"
PURGE_CATEGORY_PROJECT_IDS_ARRAY=("project-a" "project-a" "project-b")
PURGE_CATEGORY_PROJECT_PATHS_ARRAY=("~/work/obelisk" "~/work/obelisk" "~/work/atlas")
PURGE_CATEGORY_SIZE_UNKNOWN_FLAGS_ARRAY=("false" "false" "false")
select_purge_categories "A node_modules" "A dist" "B target" <<< $'x\n'
printf 'RESULT=%s\n' "$PURGE_SELECTION_RESULT"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"┌ ~/work/obelisk"* ]] || return 1
	[[ "$output" == *"└ ~/work/obelisk"* ]] || return 1
	[[ "$output" == *"─ ~/work/atlas"* ]] || return 1
	[[ "$output" == *"~/work/obelisk · 154KB · 2/2 selected"* ]] || return 1
	[[ "$output" == *"~/work/atlas · 26KB · 1/1 selected"* ]] || return 1
	[[ "$output" == *"RESULT=2"* ]] || return 1
}

@test "select_purge_categories skips every artifact with the current project ID" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

PURGE_CATEGORY_SIZES="1,2,3"
PURGE_CATEGORY_PROJECT_IDS_ARRAY=("project-a" "project-a" "project-b")
select_purge_categories "A node_modules" "A dist" "B target" <<< $'x\n' > /dev/null
printf 'RESULT=%s\n' "$PURGE_SELECTION_RESULT"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"RESULT=2"* ]] || return 1
}

@test "select_purge_categories skips only the current row without a project ID" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

PURGE_CATEGORY_SIZES="1,2"
PURGE_CATEGORY_PROJECT_IDS_ARRAY=("" "project-a")
select_purge_categories "Unknown node_modules" "A dist" <<< $'x\n' > /dev/null
printf 'RESULT=%s\n' "$PURGE_SELECTION_RESULT"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"RESULT=1"* ]] || return 1
}

@test "select_purge_categories does not group same-named projects" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

PURGE_CATEGORY_SIZES="1,2"
PURGE_CATEGORY_PROJECT_IDS_ARRAY=("inode:1:10" "inode:1:20")
select_purge_categories "~/client-a/obelisk node_modules" "~/client-b/obelisk dist" <<< $'x\n' > /dev/null
printf 'RESULT=%s\n' "$PURGE_SELECTION_RESULT"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"RESULT=1"* ]] || return 1
}

@test "purge search jumps by exact project path without changing other selections" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
PURGE_CATEGORY_SIZES="1,2,3"
PURGE_CATEGORY_PROJECT_IDS_ARRAY=("a" "b" "c")
PURGE_CATEGORY_PROJECT_PATHS_ARRAY=("~/client-a/obelisk" "~/client-b/obelisk" "~/client-c/atlas")
# Search is case-insensitive and accepts vim navigation letters as query text.
select_purge_categories "node_modules" "dist" "target" <<< $'/CLIENT-B\n \n' >/dev/null
[[ "$PURGE_SELECTION_RESULT" == "0,2" ]] || exit 1
# Searching must restore the caller's shell matching mode.
if shopt -q nocasematch; then exit 1; fi
PURGE_CATEGORY_PROJECT_PATHS_ARRAY[1]="~/client-b/项目"
LC_ALL=C select_purge_categories "node_modules" "dist" "target" <<< $'/项目\n \n' >/dev/null
[[ "$PURGE_SELECTION_RESULT" == "0,2" ]]
EOF
	[ "$status" -eq 0 ]
}

@test "purge selection and final confirmation cancel when input closes" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
PURGE_CATEGORY_SIZES="1"
PURGE_RECENT_CATEGORIES="false"
if select_purge_categories "node_modules" </dev/null; then exit 91; fi
if confirm_purge_cleanup 1 1 0 0 </dev/null; then exit 92; fi
EOF
	[ "$status" -eq 0 ]
}

@test "confirm_purge_cleanup accepts Enter" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
drain_pending_input() { :; }
confirm_purge_cleanup 2 1024 0 0 <<< ''
EOF

	[ "$status" -eq 0 ]
}

@test "confirm_purge_cleanup shows selected paths" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
drain_pending_input() { :; }
confirm_purge_cleanup 2 1024 0 0 "~/www/app/node_modules" "~/www/app/dist" <<< ''
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"Selected paths:"* ]] || return 1
	[[ "$output" == *"~/www/app/node_modules"* ]] || return 1
	[[ "$output" == *"~/www/app/dist"* ]]
}

@test "confirm_purge_cleanup warns once before confirming cloud-synced artifacts" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
drain_pending_input() { :; }
confirm_purge_cleanup 2 1024 0 1 "[cloud] ~/Library/CloudStorage/Provider/app/target" "~/www/app/dist" <<< ''
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Cloud-synced artifacts may also be removed from other devices."* ]] || return 1
	[[ "$output" == *"mo purge --paths"* ]] || return 1
	local warning_count
	warning_count=$(printf '%s\n' "$output" | grep -cF "Cloud-synced artifacts may also be removed from other devices.")
	[ "$warning_count" -eq 1 ] || return 1
	local warning_line prompt_line
	warning_line=$(printf '%s\n' "$output" | grep -nF "Cloud-synced artifacts may also be removed from other devices." | cut -d: -f1)
	prompt_line=$(printf '%s\n' "$output" | grep -nF "Remove 2 artifacts" | cut -d: -f1)
	[ "$warning_line" -lt "$prompt_line" ] || return 1
}

@test "confirm_purge_cleanup cancels on ESC" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
drain_pending_input() { :; }
confirm_purge_cleanup 2 1024 0 0 <<< $'\033'
EOF

    [ "$status" -eq 1 ]
}

@test "is_protected_vendor_dir: protects Go vendor" {
	mkdir -p "$HOME/www/go-app/vendor"
	touch "$HOME/www/go-app/go.mod"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_vendor_dir '$HOME/www/go-app/vendor'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	[[ "$result" == "PROTECTED" ]]
}

@test "is_protected_vendor_dir: protects unknown vendor (conservative)" {
	mkdir -p "$HOME/www/unknown-app/vendor"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_vendor_dir '$HOME/www/unknown-app/vendor'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	[[ "$result" == "PROTECTED" ]]
}

@test "is_protected_purge_artifact: handles vendor directories correctly" {
	mkdir -p "$HOME/www/php-app/vendor"
	touch "$HOME/www/php-app/composer.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_purge_artifact '$HOME/www/php-app/vendor'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	# PHP vendor should not be protected
	[[ "$result" == "NOT_PROTECTED" ]]
}

@test "is_protected_purge_artifact: preserves node_modules without reinstall evidence" {
	mkdir -p "$HOME/www/app/node_modules"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_protected_purge_artifact '$HOME/www/app/node_modules'; then
            echo 'PROTECTED'
        else
            echo 'NOT_PROTECTED'
        fi
    ")

	# A directory name alone is not reinstall evidence.
	[[ "$result" == "PROTECTED" ]]
}

@test "is_protected_purge_artifact avoids basename and dirname subprocesses" {
	mkdir -p "$HOME/dotnet-app/bin/Debug"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
basename() { return 99; }
dirname() { return 99; }
is_protected_purge_artifact "$HOME/dotnet-app/bin"
EOF

	[ "$status" -eq 0 ]
}

# Integration tests
@test "scan_purge_targets: skips Rails vendor directory" {
	mkdir -p "$HOME/www/rails-app/vendor/javascript"
	mkdir -p "$HOME/www/rails-app/config"
	touch "$HOME/www/rails-app/config/application.rb"
	touch "$HOME/www/rails-app/Gemfile"
	mkdir -p "$HOME/www/rails-app/bin"
	touch "$HOME/www/rails-app/bin/rails"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/rails-app/vendor' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'SKIPPED'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "SKIPPED" ]]
}

@test "scan_purge_targets: cleans PHP Composer vendor directory" {
	mkdir -p "$HOME/www/php-app/vendor"
	touch "$HOME/www/php-app/composer.json"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/php-app/vendor' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'MISSING'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: skips Go vendor directory" {
	mkdir -p "$HOME/www/go-app/vendor"
	touch "$HOME/www/go-app/go.mod"
	touch "$HOME/www/go-app/go.sum"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/go-app/vendor' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'SKIPPED'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "SKIPPED" ]]
}

@test "scan_purge_targets: skips unknown vendor directory" {
	# Create a vendor directory without any project file
	mkdir -p "$HOME/www/unknown-app/vendor"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/unknown-app/vendor' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'SKIPPED'
        fi
    ")

	rm -f "$scan_output"

	# Unknown vendor should be protected (conservative approach)
	[[ "$result" == "SKIPPED" ]]
}

@test "scan_purge_targets: finds direct-child artifacts in project root with find mode" {
	mkdir -p "$HOME/single-project/node_modules"
	touch "$HOME/single-project/package.json"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
purge_node_modules_is_protected() { return 1; }
        MO_USE_FIND=1 scan_purge_targets '$HOME/single-project' '$scan_output'
        if grep -q '$HOME/single-project/node_modules' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'MISSING'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: includes Terragrunt cache in project root with find mode" {
	mkdir -p "$HOME/terragrunt-project/.terragrunt-cache"
	touch "$HOME/terragrunt-project/terragrunt.hcl"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        MO_USE_FIND=1 scan_purge_targets '$HOME/terragrunt-project' '$scan_output'
        if grep -q '$HOME/terragrunt-project/.terragrunt-cache' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'MISSING'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: supports trailing slash search path in find mode" {
	mkdir -p "$HOME/single-project/node_modules"
	touch "$HOME/single-project/package.json"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
purge_node_modules_is_protected() { return 1; }
        MO_USE_FIND=1 scan_purge_targets '$HOME/single-project/' '$scan_output'
        if grep -q '$HOME/single-project/node_modules' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'MISSING'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: includes valid CACHEDIR.TAG directories in find mode" {
	mkdir -p "$HOME/www/python-app/.custom-cache"
	touch "$HOME/www/python-app/pyproject.toml"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n' > "$HOME/www/python-app/.custom-cache/CACHEDIR.TAG"

	scan_output=$(mktemp)
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        MO_USE_FIND=1 scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/python-app/.custom-cache' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")
	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: a backup tool's CACHEDIR.TAG proves nothing outside a build output name" {
	mkdir -p "$HOME/www/python-app/VMs" "$HOME/www/python-app/build" "$HOME/www/python-app/cargo-out"
	touch "$HOME/www/python-app/pyproject.toml"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n# restic\n' > "$HOME/www/python-app/VMs/CACHEDIR.TAG"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n' > "$HOME/www/python-app/build/CACHEDIR.TAG"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n' > "$HOME/www/python-app/cargo-out/CACHEDIR.TAG"

	scan_output=$(mktemp)
	run /bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        MO_USE_FIND=1 scan_purge_targets '$HOME/www' '$scan_output'
        cat '$scan_output'
    "
	rm -f "$scan_output"

	[ "$status" -eq 0 ]
	[[ "$output" != *"/python-app/VMs"* ]] || return 1
	[[ "$output" == *"/python-app/build"* ]] || return 1
	[[ "$output" == *"/python-app/cargo-out"* ]] || return 1
}

@test "scan_purge_targets: ignores invalid CACHEDIR.TAG signatures" {
	mkdir -p "$HOME/www/python-app/.custom-cache"
	touch "$HOME/www/python-app/pyproject.toml"
	printf 'Signature: invalid\n' > "$HOME/www/python-app/.custom-cache/CACHEDIR.TAG"

	scan_output=$(mktemp)
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        MO_USE_FIND=1 scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/python-app/.custom-cache' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")
	rm -f "$scan_output"

	[[ "$result" == "NOT_FOUND" ]]
}

@test "scan_purge_targets: keeps CACHEDIR.TAG under Library out of purge scans" {
	mkdir -p "$HOME/www/python-app/Library/fontconfig-cache"
	touch "$HOME/www/python-app/pyproject.toml"
	printf 'Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n' > "$HOME/www/python-app/Library/fontconfig-cache/CACHEDIR.TAG"

	scan_output=$(mktemp)
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        MO_USE_FIND=1 scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/python-app/Library/fontconfig-cache' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")
	rm -f "$scan_output"

	[[ "$result" == "NOT_FOUND" ]]
}

@test "scan_purge_targets: trusts empty fd result without falling back to find" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/empty-project"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-bin"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/fd" <<'EOF'
#!/bin/bash
exit 0
EOF
	chmod +x "$mock_bin/fd"
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
echo find-called >> "$HOME/find-called"
exit 0
EOF
	chmod +x "$mock_bin/find"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" /bin/bash --noprofile --norc <<EOF
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
scan_purge_targets "$HOME/www" "$scan_output"
MO_DEBUG=1 scan_purge_targets "$HOME/www" "$scan_output"
[[ ! -e "$HOME/find-called" ]] || exit 1
[[ -f "$scan_output" ]] || exit 1
[[ ! -s "$scan_output" ]] || exit 1
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ]
}

@test "scan_purge_targets: prunes matched artifacts from target and tag scans" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-pruned-fd"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/fd" <<'EOF'
#!/bin/bash
args=" $* "
case "$args" in
    *" --type d "*)
        [[ "$args" == *" --prune "* ]] || exit 9
        printf '%s\0' "$HOME/www/test-project/node_modules"
        ;;
    *" --type f "*)
        [[ "$args" == *" --exclude node_modules "* ]] || exit 10
        ;;
    *) exit 11 ;;
esac
EOF
	chmod +x "$mock_bin/fd"
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
printf 'find-called\n' >> "$HOME/find-called"
exit 12
EOF
	chmod +x "$mock_bin/find"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
scan_purge_targets "$HOME/www" "$SCAN_OUTPUT"
[[ ! -e "$HOME/find-called" ]] || exit 1
grep -Fx "$HOME/www/test-project/node_modules" "$SCAN_OUTPUT"
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "$HOME/www/test-project/node_modules" ]] || return 1
}

@test "scan_purge_targets: removes nested candidates before physical safety checks" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules/nested/dist"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-nested-fd"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/fd" <<'EOF'
#!/bin/bash
args=" $* "
if [[ "$args" == *" --type d "* ]]; then
    printf '%s\0' \
        "$HOME/www/test-project/node_modules" \
        "$HOME/www/test-project/node_modules/nested/dist"
fi
EOF
	chmod +x "$mock_bin/fd"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
is_safe_project_artifact() {
    printf '%s\n' "$1" >> "$HOME/safety-calls"
    return 0
}
scan_purge_targets "$HOME/www" "$SCAN_OUTPUT"
grep -Fx "$HOME/www/test-project/node_modules" "$SCAN_OUTPUT"
[[ "$(wc -l < "$HOME/safety-calls" | tr -d ' ')" -eq 1 ]]
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "$HOME/www/test-project/node_modules" ]] || return 1
}

@test "scan_purge_targets: discards a failed find target scan prefix" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-find-target-failure"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
printf '%s\n' "$HOME/www/test-project/node_modules"
exit 7
EOF
	chmod +x "$mock_bin/find"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
_MOLE_PURGE_FIND=find  # route the purge walk through the stub

scan_status=0
MO_USE_FIND=1 scan_purge_targets "$HOME/www" "$SCAN_OUTPUT" || scan_status=$?
printf 'STATUS=%s\n' "$scan_status"
[[ ! -s "$SCAN_OUTPUT" ]] || exit 1
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"STATUS=7"* ]] || return 1
}

@test "scan_purge_targets: discards target results when the tag scan fails" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-find-tag-failure"
	mkdir -p "$mock_bin"
	# One walk lists targets and tags (#1666); it fails after printing both.
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
args=" $* "
[[ "$args" == *" -type f "* ]] || exit 8
printf '%s\n' "$HOME/www/test-project/node_modules"
printf '%s\n' "$HOME/www/test-project/.cache/CACHEDIR.TAG"
exit 9
EOF
	chmod +x "$mock_bin/find"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
_MOLE_PURGE_FIND=find  # route the purge walk through the stub

scan_status=0
MO_USE_FIND=1 scan_purge_targets "$HOME/www" "$SCAN_OUTPUT" || scan_status=$?
printf 'STATUS=%s\n' "$scan_status"
[[ ! -s "$SCAN_OUTPUT" ]] || exit 1
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"STATUS=9"* ]] || return 1
}

@test "scan_purge_targets: shares one deadline across fd stages and fallback" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-shared-scan-deadline"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/fd" <<'EOF'
#!/bin/bash
printf '%s\0' "$HOME/www/test-project/node_modules"
EOF
	chmod +x "$mock_bin/fd"
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
printf 'find-called\n' >> "$HOME/find-called"
exit 0
EOF
	chmod +x "$mock_bin/find"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		/bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"

_mole_timeout_with_deadline() {
	local calls=0
	[[ -f "$HOME/deadline-calls" ]] && calls="$(cat "$HOME/deadline-calls")"
	calls=$((calls + 1))
	printf '%s\n' "$calls" > "$HOME/deadline-calls"
	if [[ $calls -gt 1 ]]; then
		return 124
	fi
	printf '5\n'
}

scan_status=0
scan_purge_targets "$HOME/www" "$SCAN_OUTPUT" || scan_status=$?
printf 'STATUS=%s CALLS=%s\n' "$scan_status" "$(cat "$HOME/deadline-calls")"
[[ "$scan_status" -eq 124 ]] || exit 1
[[ ! -s "$SCAN_OUTPUT" ]] || exit 1
[[ ! -e "$HOME/find-called" ]] || exit 1
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "STATUS=124 CALLS=3" ]] || return 1
}

@test "scan_purge_targets: does not rediscover completed fd results after filtering fails" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/filter-failure.XXXXXX")
mkdir -p "$fixture/project/node_modules" "$fixture/bin"
cat > "$fixture/bin/fd" <<'STUB'
#!/bin/bash
case " $* " in
    *" --type d "*) printf '%s\0' "$FIXTURE/project/node_modules" ;;
esac
exit 0
STUB
cat > "$fixture/bin/find" <<'STUB'
#!/bin/bash
printf 'FIND_CALLED\n' >> "$FIXTURE/find-called"
exit 0
STUB
chmod +x "$fixture/bin/fd" "$fixture/bin/find"
export FIXTURE="$fixture" PATH="$fixture/bin:$PATH"
filter_protected_artifacts() {
    printf 'FILTER_CALLED\n' >> "$fixture/filter-called"
    return 124
}
result=0
MO_DEBUG=1 scan_purge_targets "$fixture" "$fixture/output" || result=$?
printf 'STATUS=%s\n' "$result"
[[ -s "$fixture/filter-called" ]] || exit 1
[[ ! -e "$fixture/find-called" ]] || exit 1
[[ ! -s "$fixture/output" ]] || exit 1
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"STATUS=124"* ]] || return 1
	[[ "$output" == *"Purge result filtering failed (status 124)"* ]] || return 1
	[[ "$output" != *"fd scan failed"* ]] || return 1
}

@test "scan_purge_targets: reports find result filtering failure as its own stage" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
fixture=$(mktemp -d "$HOME/find-filter-failure.XXXXXX")
mkdir -p "$fixture/project/node_modules"
filter_protected_artifacts() { printf 'FILTER_CALLED\n' >&2; return 7; }
result=0
MO_DEBUG=1 MO_USE_FIND=1 scan_purge_targets "$fixture" "$fixture/output" || result=$?
printf 'STATUS=%s\n' "$result"
[[ ! -s "$fixture/output" ]] || exit 1
EOF
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"FILTER_CALLED"* ]] || return 1
	[[ "$output" == *"STATUS=7"* ]] || return 1
	[[ "$output" == *"Purge result filtering failed (status 7)"* ]] || return 1
	[[ "$output" != *"find scan failed"* ]] || return 1
}

@test "scan_purge_targets: bounds nested filtering within the shared deadline" {
	mkdir -p "$HOME/.config/mole" "$HOME/www/test-project/node_modules"
	printf '%s\n' "$HOME/www" > "$HOME/.config/mole/purge_paths"

	local mock_bin="$HOME/mock-slow-nested-filter"
	mkdir -p "$mock_bin"
	cat > "$mock_bin/find" <<'EOF'
#!/bin/bash
printf '%s\n' "$HOME/www/test-project/node_modules"
EOF
	chmod +x "$mock_bin/find"
	cat > "$mock_bin/sort" <<'EOF'
#!/bin/bash
sleep 4
/usr/bin/sort "$@"
EOF
	chmod +x "$mock_bin/sort"

	local scan_output
	scan_output="$(mktemp)"

	run env HOME="$HOME" PATH="$mock_bin:$PATH" PROJECT_ROOT="$PROJECT_ROOT" SCAN_OUTPUT="$scan_output" \
		MO_USE_FIND=1 MO_PURGE_SCAN_TIMEOUT_SEC=2 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
SECONDS=0
scan_status=0
scan_purge_targets "$HOME/www" "$SCAN_OUTPUT" || scan_status=$?
printf 'STATUS=%s ELAPSED=%s BYTES=%s\n' \
	"$scan_status" "$SECONDS" "$(wc -c < "$SCAN_OUTPUT" | tr -d ' ')"
EOF

	rm -f "$scan_output"
	[ "$status" -eq 0 ] || return 1
	local elapsed
	elapsed=$(printf '%s\n' "$output" | sed -n 's/.*ELAPSED=\([0-9][0-9]*\).*/\1/p')
	[[ "$output" == STATUS=124*" BYTES=0" ]] || return 1
	[[ "$elapsed" =~ ^[0-9]+$ ]] || return 1
	((elapsed < 4))
}

@test "is_recently_modified: detects recent projects" {
	mkdir -p "$HOME/www/project/node_modules"
	touch "$HOME/www/project/package.json"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_recently_modified '$HOME/www/project/node_modules'; then
            echo 'RECENT'
        else
            echo 'OLD'
        fi
    ")
	[[ "$result" == "RECENT" ]]
}

@test "is_recently_modified: detects recent contained files under an old artifact directory" {
	mkdir -p "$HOME/www/active-project/node_modules"
	touch "$HOME/www/active-project/node_modules/active.js"
	touch -t 202001010000 "$HOME/www/active-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
is_recently_modified "$HOME/www/active-project/node_modules"
EOF

	[ "$status" -eq 0 ]
}

@test "purge activity ignores contained Finder metadata timestamps (#2157)" {
    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
artifact="$HOME/www/finder-activity/target"
mkdir -p "$artifact/debug"
touch -t 202001010000 "$artifact/debug/.DS_Store" "$artifact/debug/.DS_Store.backup" "$artifact"

report_activity() {
    classify_purge_activity "$artifact"
    printf '%s=%s\n' "$1" "$_PURGE_ACTIVITY_STATE"
}

report_activity baseline
touch "$artifact/debug/.DS_Store"
report_activity finder-only
touch "$artifact/debug/.DS_Store.backup"
report_activity other-file
touch -t 202001010000 "$artifact/debug/.DS_Store.backup"
touch "$artifact"
report_activity directory
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'baseline=old\nfinder-only=old\nother-file=recent\ndirectory=recent' ]] || { echo "$output"; return 1; }
}

@test "is_recently_modified: marks old projects correctly" {
	mkdir -p "$HOME/www/old-project/node_modules"
	touch "$HOME/www/old-project/node_modules/old.js"
	touch -t 202001010000 \
		"$HOME/www/old-project/node_modules/old.js" \
		"$HOME/www/old-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
if is_recently_modified "$HOME/www/old-project/node_modules"; then
	exit 99
fi
EOF

	[ "$status" -eq 0 ]
}

@test "is_recently_modified: treats activity probe timeout as uncertain and protected" {
	mkdir -p "$HOME/www/uncertain-project/node_modules"
	touch -t 202001010000 "$HOME/www/uncertain-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() { return 124; }
result=0
is_recently_modified "$HOME/www/uncertain-project/node_modules" || result=$?
[[ "$result" -eq 124 && "$_PURGE_ACTIVITY_STATE" == uncertain ]]
EOF

	[ "$status" -eq 0 ]
}

@test "is_recently_modified: treats activity probe failure as uncertain and protected" {
	mkdir -p "$HOME/www/unreadable-project/node_modules"
	touch -t 202001010000 "$HOME/www/unreadable-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() { return 2; }
is_recently_modified "$HOME/www/unreadable-project/node_modules"
EOF

	[ "$status" -eq 0 ]
}

@test "is_recently_modified: treats exhausted total activity budget as uncertain and protected" {
	mkdir -p "$HOME/www/budget-project/node_modules"
	touch -t 202001010000 "$HOME/www/budget-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
_PURGE_ACTIVITY_DEADLINE_EPOCH=1
is_recently_modified "$HOME/www/budget-project/node_modules"
[[ "$_PURGE_ACTIVITY_STATE" == "uncertain" ]] || exit 1
EOF

    [ "$status" -eq 0 ]
}

@test "purge_target_activity_still_safe catches activity after menu review" {
    mkdir -p "$HOME/www/changed-project/node_modules"
    touch "$HOME/www/changed-project/node_modules/active.js"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
if purge_target_activity_still_safe "$HOME/www/changed-project/node_modules" false; then
    exit 90
fi
EOF

    [ "$status" -eq 0 ]
}

@test "purge_target_activity_still_safe honors an explicit recent selection" {
    mkdir -p "$HOME/www/recent-project/node_modules"

    run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_target_activity_still_safe "$HOME/www/recent-project/node_modules" true
EOF

    [ "$status" -eq 0 ]
}

@test "purge targets are configured correctly" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        echo \"\${PURGE_TARGETS[@]}\"
    ")
	[[ "$result" == *"node_modules"* ]] || return 1
	[[ "$result" == *"target"* ]] || return 1
	[[ "$result" == *".terragrunt-cache"* ]]
}

@test "get_dir_size_kb: calculates directory size" {
	mkdir -p "$HOME/www/test-project/node_modules"
	dd if=/dev/zero of="$HOME/www/test-project/node_modules/file.bin" bs=1024 count=1024 2>/dev/null

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        get_dir_size_kb '$HOME/www/test-project/node_modules'
    ")

	[[ "$result" -ge 1000 ]] && [[ "$result" -le 1100 ]]
}

@test "get_dir_size_kb: handles non-existent paths gracefully" {
	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        get_dir_size_kb '$HOME/www/non-existent'
    ")
	[[ "$result" == "0" ]]
}

@test "get_dir_size_kb: returns TIMEOUT when size calculation hangs" {
	mkdir -p "$HOME/www/stuck-project/node_modules"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/project.sh'
        run_with_timeout() { return 124; }
        get_dir_size_kb '$HOME/www/stuck-project/node_modules'
    ")

	[[ "$result" == "TIMEOUT" ]]
}

@test "get_dir_size_kb: returns ERROR when du fails without timing out" {
	mkdir -p "$HOME/www/error-project/node_modules"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/project.sh'
        run_with_timeout() { return 2; }
        get_dir_size_kb '$HOME/www/error-project/node_modules'
    ")

	[[ "$result" == "ERROR" ]]
}

@test "get_dir_size_kb: returns TIMEOUT when the shared size budget is exhausted" {
	mkdir -p "$HOME/www/budget-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
_mole_timeout_with_deadline() { return 124; }
run_with_timeout() {
	printf 'unexpected du call\n' >&2
	return 99
}
get_dir_size_kb "$HOME/www/budget-project/node_modules" "$((SECONDS + 30))"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "TIMEOUT" ]] || return 1
}

@test "purge preserves fd cancellation and rejects its partial filesystem-error output" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
_MOLE_PURGE_FIND=find  # route the purge walk through the stub
mkdir -p "$HOME/probe/project/node_modules" "$HOME/.cache/mole"
touch "$HOME/probe/project/package.json"
fd() { :; }
export MO_USE_FIND=0
run_with_timeout() {
    shift
    case "$1" in
        fd)
            if [[ "$probe_mode" == cancelled ]]; then return 130; fi
            printf '%s\0' "$HOME/probe/project/node_modules"
            printf 'Permission denied\n' >&2
            ;;
        find)
            echo find >> "$HOME/find-trace"
            printf '%s\n' "$HOME/probe/project/node_modules"
            return 1
            ;;
    esac
}
probe_mode=cancelled
result=0
scan_purge_targets "$HOME/probe" "$HOME/scan-result" || result=$?
[[ $result -eq 130 && ! -e "$HOME/find-trace" && ! -s "$HOME/scan-result" ]] || exit 1
probe_mode=unreadable
result=0
scan_purge_targets "$HOME/probe" "$HOME/scan-result" || result=$?
[[ $result -eq 1 && -e "$HOME/find-trace" && ! -s "$HOME/scan-result" ]]
EOF
	[ "$status" -eq 0 ]
}

@test "purge_target_activity_still_safe rechecks an uncertain selection" {
	mkdir -p "$HOME/www/uncertain-project/node_modules"
	touch -t 202001010000 "$HOME/www/uncertain-project/node_modules"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
run_with_timeout() { return 124; }
result=0
purge_target_activity_still_safe "$HOME/www/uncertain-project/node_modules" uncertain || result=$?
[[ "$result" -eq 124 ]]
EOF

	[ "$status" -eq 0 ]
}

@test "purge size pass preserves a fractional timeout override" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
printf 'BUDGET=%s\n' "$(_mole_purge_size_budget_seconds 2.5)"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "BUDGET=3" ]] || return 1
}

@test "purge size pass kills active workers when its parent receives TERM" {
	local purge_home="$HOME/terminated-purge-sizes"
	local artifact="$purge_home/www/app/node_modules"
	mkdir -p "$artifact" "$purge_home/.cache/mole"
	touch "$purge_home/www/app/package.json"
	local driver="$purge_home/driver.sh"

	cat > "$driver" <<'EOF'
#!/bin/bash
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
artifact="$HOME/www/app/node_modules"
PURGE_SEARCH_PATHS=("$HOME/www")
get_optimal_parallel_jobs() { printf '1\n'; }
scan_purge_targets() { printf '%s\n' "$artifact" > "$2"; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
get_dir_size_kb() {
	/bin/sh -c 'printf "%s\n" "$PPID" > "$1"' _ "$HOME/size-worker-pid"
	trap 'touch "$HOME/size-worker-terminated"; exit 143' TERM
	while [[ ! -e "$HOME/release-size-worker" ]]; do
		sleep 0.05
	done
	printf '1\n'
}
safe_remove() { return 0; }
MOLE_DRY_RUN=1 clean_project_artifacts </dev/null
EOF
	chmod +x "$driver"

	run env HOME="$purge_home" PROJECT_ROOT="$PROJECT_ROOT" DRIVER="$driver" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
/bin/bash "$DRIVER" &
parent_pid=$!
for _ in {1..100}; do
	[[ -s "$HOME/size-worker-pid" ]] && break
	sleep 0.05
done
[[ -s "$HOME/size-worker-pid" ]] || exit 1
worker_pid=$(< "$HOME/size-worker-pid")
/usr/bin/perl -e '
	my ($done, $fired, $parent, $worker) = @ARGV;
	for (1 .. 10) {
		exit 0 if -e $done;
		sleep 1;
	}
	open my $marker, ">", $fired or exit 2;
	close $marker;
	kill 9, $parent, $worker;
' "$HOME/size-parent-finished" "$HOME/size-watchdog-fired" \
	"$parent_pid" "$worker_pid" &
watchdog_pid=$!
kill -TERM "$parent_pid"
parent_rc=0
wait "$parent_pid" || parent_rc=$?
touch "$HOME/size-parent-finished"
wait "$watchdog_pid" 2> /dev/null || true
worker_alive=no
if kill -0 "$worker_pid" 2> /dev/null; then
	worker_alive=yes
	touch "$HOME/release-size-worker"
	kill -TERM "$worker_pid" 2> /dev/null || true
fi
printf 'PARENT_RC=%s WORKER_ALIVE=%s WORKER_TERMINATED=%s WATCHDOG=%s\n' \
	"$parent_rc" "$worker_alive" \
	"$([[ -e "$HOME/size-worker-terminated" ]] && printf yes || printf no)" \
	"$([[ -e "$HOME/size-watchdog-fired" ]] && printf yes || printf no)"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "PARENT_RC=143 WORKER_ALIVE=no WORKER_TERMINATED=yes WATCHDOG=no" ]] || {
		echo "$output"
		return 1
	}
}

@test "clean_project_artifacts: restores caller INT/TERM traps" {
	result=$(/bin/bash -c "
        set -euo pipefail
        export HOME='$HOME'
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/project.sh'
        mkdir -p '$HOME/www'
        PURGE_SEARCH_PATHS=('$HOME/www')
        trap 'echo parent-int' INT
        trap 'echo parent-term' TERM
        before_int=\$(trap -p INT)
        before_term=\$(trap -p TERM)
        clean_project_artifacts > /dev/null 2>&1 || true
        after_int=\$(trap -p INT)
        after_term=\$(trap -p TERM)
        if [[ \"\$before_int\" == \"\$after_int\" && \"\$before_term\" == \"\$after_term\" ]]; then
            echo 'PASS'
        else
            echo 'FAIL'
            echo \"before_int=\$before_int\"
            echo \"after_int=\$after_int\"
            echo \"before_term=\$before_term\"
            echo \"after_term=\$after_term\"
            exit 1
        fi
    ")

	[[ "$result" == *"PASS"* ]]
}

@test "clean_project_artifacts: handles empty directory gracefully" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
clean_project_artifacts </dev/null
printf 'PURGE_OUTCOME=%s\n' "$PURGE_RUN_OUTCOME"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"PURGE_OUTCOME=no_candidates"* ]] || return 1
}

@test "clean_project_artifacts: keeps completed roots and reports failed roots" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

good_root="$HOME/www"
failed_root="$HOME/dev"
good_artifact="$good_root/good-project/node_modules"
failed_artifact="$failed_root/failed-project/node_modules"
mkdir -p "$good_artifact" "$failed_artifact" "$HOME/.cache/mole"
touch "$good_root/good-project/package.json" "$failed_root/failed-project/package.json"

PURGE_SEARCH_PATHS=("$good_root" "$failed_root")
get_optimal_parallel_jobs() { echo 1; }
scan_purge_targets() {
	if [[ "$1" == "$good_root" ]]; then
		printf '%s\n' "$good_artifact" > "$2"
		return 0
	fi
	printf '%s\n' "$failed_artifact" > "$2"
	return 7
}
get_dir_size_kb() { echo 4; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() {
	printf 'REMOVE:%s\n' "$1"
	return 0
}

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Skipped 1 project scan root because scanning did not complete"* ]] || return 1
	[[ "$output" == *"~/dev"* ]] || return 1
	[[ "$output" == *"(status 7)"* ]] || return 1
	[[ "$output" == *"REMOVE:$HOME/www/good-project/node_modules"* ]] || return 1
	[[ "$output" != *"REMOVE:$HOME/dev/failed-project/node_modules"* ]] || return 1
}

@test "purge refills free scan slots and keeps failure status on the correct root" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for name in slow failed fast; do
    mkdir -p "$HOME/$name/project/node_modules"
    touch "$HOME/$name/project/package.json"
done
PURGE_SEARCH_PATHS=("$HOME/slow" "$HOME/failed" "$HOME/fast")
get_optimal_parallel_jobs() { echo 2; }
scan_purge_targets() {
    printf '%s/project/node_modules\n' "$1" > "$2"
    case "$1" in
        */slow)
            deadline=$((SECONDS + 3))
            until [[ -e "$HOME/fast-started" ]]; do
                [[ $SECONDS -lt $deadline ]] || return 8
                sleep 0.05
            done ;;
        */failed) return 7 ;;
        */fast) touch "$HOME/fast-started" ;;
    esac
}
get_dir_size_kb() { echo 4; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
purge_target_activity_still_safe() { return 0; }
safe_remove() { printf 'REVIEW:%s\n' "$1"; }
MOLE_DRY_RUN=1 clean_project_artifacts </dev/null
EOF
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"REVIEW:$HOME/slow/project/node_modules"* ]] || return 1
	[[ "$output" == *"REVIEW:$HOME/fast/project/node_modules"* ]] || return 1
	[[ "$output" != *"REVIEW:$HOME/failed/project/node_modules"* ]] || return 1
	[[ "$output" == *"~/failed"* && "$output" == *"(status 7)"* ]] || return 1
}

@test "clean_project_artifacts stops launching roots after an interrupted scan" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

first_root="$HOME/root-1"
second_root="$HOME/root-2"
third_root="$HOME/root-3"
mkdir -p "$first_root" "$second_root" "$third_root" "$HOME/.cache/mole"
PURGE_SEARCH_PATHS=("$first_root" "$second_root" "$third_root")
get_optimal_parallel_jobs() { printf '1\n'; }
scan_purge_targets() {
	: > "$2"
	printf '%s\n' "${1##*/}" >> "$HOME/scanned-roots"
	[[ "$1" == "$first_root" ]] && return 130
	return 0
}

clean_rc=0
clean_project_artifacts </dev/null || clean_rc=$?
printf 'RC=%s SCANNED=%s\n' "$clean_rc" "$(paste -sd, "$HOME/scanned-roots")"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == "RC=130 SCANNED=root-1" ]] || return 1
}

@test "clean_project_artifacts preserves nested candidates merged from overlapping roots" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

outer_root="$HOME/projects"
inner_root="$outer_root/app"
parent_artifact="$inner_root/node_modules"
nested_artifact="$parent_artifact/package/.cache"
mkdir -p "$nested_artifact" "$HOME/.cache/mole"
touch "$inner_root/package.json"
PURGE_SEARCH_PATHS=("$outer_root" "$inner_root")
get_optimal_parallel_jobs() { echo 1; }
scan_purge_targets() {
	if [[ "$1" == "$outer_root" ]]; then
		printf '%s\n' "$parent_artifact" > "$2"
	else
		printf '%s\n' "$nested_artifact" > "$2"
	fi
}
get_dir_size_kb() { echo 4; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() { printf 'REMOVE:%s\n' "$1"; }

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"REMOVE:$HOME/projects/app/node_modules"* ]] || return 1
	[[ "$output" == *"REMOVE:$HOME/projects/app/node_modules/package/.cache"* ]] || return 1
}

@test "clean_project_artifacts binds candidates without probing unrelated roots" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

unrelated_root="$HOME/unrelated"
owner_root="$HOME/projects"
artifact="$owner_root/app/node_modules"
mkdir -p "$unrelated_root" "$artifact" "$HOME/.cache/mole"
touch "$owner_root/app/package.json"
PURGE_SEARCH_PATHS=("$unrelated_root" "$owner_root")
get_optimal_parallel_jobs() { echo 1; }
scan_purge_targets() {
	: > "$2"
	if [[ "$1" == "$owner_root" ]]; then
		printf '%s\n' "$artifact" > "$2"
	fi
	return 0
}
is_safe_project_artifact_under_root() {
	printf '%s\n' "$2" >> "$HOME/safety-roots"
	[[ "$2" == "$owner_root" ]]
}
get_dir_size_kb() { echo 4; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() { return 0; }

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
if grep -Fx "$unrelated_root" "$HOME/safety-roots"; then
	printf 'UNRELATED_PROBED\n'
	exit 1
fi
owner_calls=$(grep -Fxc "$owner_root" "$HOME/safety-roots")
printf 'OWNER_CALLS=%s\n' "$owner_calls"
[[ "$owner_calls" -ge 1 && "$owner_calls" -le 4 ]]
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"OWNER_CALLS="* ]] || return 1
	[[ "$output" != *"UNRELATED_PROBED"* ]] || return 1
}

@test "clean_project_artifacts: bounds concurrent root scans" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

first_root="$HOME/www"
second_root="$HOME/dev"
first_artifact="$first_root/first-project/node_modules"
second_artifact="$second_root/second-project/node_modules"
scan_lock="$HOME/scan-active"
mkdir -p "$first_artifact" "$second_artifact" "$HOME/.cache/mole"
touch "$first_root/first-project/package.json" "$second_root/second-project/package.json"

PURGE_SEARCH_PATHS=("$first_root" "$second_root")
get_optimal_parallel_jobs() { echo 1; }
scan_purge_targets() {
	if ! mkdir "$scan_lock" 2>/dev/null; then
		printf 'OVERLAPPING_SCAN\n'
		return 7
	fi
	if [[ "$1" == "$first_root" ]]; then
		printf '%s\n' "$first_artifact" > "$2"
	else
		printf '%s\n' "$second_artifact" > "$2"
	fi
	sleep 0.05
	rmdir "$scan_lock"
}
get_dir_size_kb() { echo 4; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() { return 0; }

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" != *"OVERLAPPING_SCAN"* ]] || return 1
	[[ "$output" != *"Skipped 1 project scan root"* ]] || return 1
}

@test "clean_project_artifacts: refuses when every configured root scan fails" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

failed_root="$HOME/www"
failed_artifact="$failed_root/failed-project/node_modules"
mkdir -p "$failed_artifact" "$HOME/.cache/mole"
touch "$failed_root/failed-project/package.json"

PURGE_SEARCH_PATHS=("$failed_root")
get_optimal_parallel_jobs() { echo 1; }
scan_purge_targets() {
	printf '%s\n' "$failed_artifact" > "$2"
	return 7
}
safe_remove() {
	printf 'UNEXPECTED_REMOVE:%s\n' "$1"
	return 1
}

clean_project_artifacts </dev/null
printf 'PURGE_OUTCOME=%s\n' "$PURGE_RUN_OUTCOME"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Skipped 1 project scan root because scanning did not complete"* ]] || return 1
	[[ "$output" == *"~/www"* ]] || return 1
	[[ "$output" == *"(status 7)"* ]] || return 1
	[[ "$output" == *"PURGE_OUTCOME=scan_failed"* ]] || return 1
	[[ "$output" != *"No old project artifacts to clean"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_REMOVE:"* ]] || return 1
}

@test "perform_purge: suppresses completion summary for non-completed outcomes" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_SKIP_MAIN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"

clean_project_artifacts() {
	PURGE_RUN_OUTCOME="cancelled"
	return 0
}
print_summary_block() {
	printf 'UNEXPECTED_SUMMARY\n'
}

perform_purge </dev/null
printf 'PERFORM_RETURNED\n'
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"PERFORM_RETURNED"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_SUMMARY"* ]] || return 1
}

@test "perform_purge: preserves errexit for unexpected cleanup failures" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_SKIP_MAIN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"

clean_project_artifacts() { return 7; }

perform_purge </dev/null
printf 'UNEXPECTED_CONTINUATION\n'
EOF

	[ "$status" -eq 7 ] || return 1
	[[ "$output" != *"UNEXPECTED_CONTINUATION"* ]] || return 1
}

@test "perform_purge: incomplete cleanup is a failed command, not an empty inventory" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_SKIP_MAIN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"
clean_project_artifacts() {
    PURGE_RUN_OUTCOME=incomplete
    printf '0\n' > "$HOME/.cache/mole/purge_stats"
    printf '0\n' > "$HOME/.cache/mole/purge_count"
}
perform_purge </dev/null
EOF
	[ "$status" -eq 1 ] || return 1
	[[ "$output" == *"Purge incomplete"* ]] || return 1
	[[ "$output" == *"Some artifacts were skipped or could not be processed"* ]] || return 1
	[[ "$output" != *"No old project artifacts"* ]] || return 1
}

@test "perform_purge: unknown-size successes remain visible in the summary" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_SKIP_MAIN=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"
clean_project_artifacts() {
    PURGE_RUN_OUTCOME=completed
    PURGE_UNKNOWN_SIZE_COUNT=1
    printf '0\n' > "$HOME/.cache/mole/purge_stats"
    printf '1\n' > "$HOME/.cache/mole/purge_count"
}
perform_purge </dev/null
EOF
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"1 unmeasured"* ]] || return 1
	[[ "$output" == *"Items: 1"* ]] || return 1
	[[ "$output" != *"No artifacts were removed"* ]] || return 1
}

@test "purge colors its row and summary sizes by unit, like mo clean" {
	run env -u NO_COLOR HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
# Row colors are under test, not activity: the real probes read the whole
# host's lsof and process table, where any process touching the fresh fixture
# files reads as "in use" and drops a row.
purge_artifact_in_use() { return 1; }
purge_node_project_running() { return 1; }
for project in colors-gb colors-mb colors-kb; do
    artifact="$HOME/www/$project/node_modules"
    mkdir -p "$artifact"
    printf 'payload\n' > "$artifact/file"
    touch "$HOME/www/$project/package.json"
    touch -t 202001010101 "$artifact" "$artifact/file"
done
PURGE_SEARCH_PATHS=("$HOME/www")
get_dir_size_kb() {
    case "$1" in
        */colors-gb/*) printf '2000000\n' ;;
        */colors-mb/*) printf '5000\n' ;;
        *) printf '200\n' ;;
    esac
}
safe_remove() { return 0; }
MOLE_DRY_RUN=1 clean_project_artifacts < /dev/null
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	local rows="$output"
	local esc=$'\033'
	[[ "$rows" == *"colors-gb/node_modules${esc}[0m, ${esc}[0;31m2.05GB${esc}[0m"* ]] || { echo "$rows"; return 1; }
	[[ "$rows" == *"colors-mb/node_modules${esc}[0m, ${esc}[0;33m5.1MB${esc}[0m"* ]] || { echo "$rows"; return 1; }
	[[ "$rows" == *"colors-kb/node_modules${esc}[0m, ${esc}[0;32m205KB${esc}[0m"* ]] || { echo "$rows"; return 1; }

	local dry
	for dry in 1 0; do
		run env -u NO_COLOR HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" MOLE_TEST_MODE=1 MOLE_SKIP_MAIN=1 DRY="$dry" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"
export MOLE_DRY_RUN="$DRY"
clean_project_artifacts() {
    PURGE_RUN_OUTCOME=completed
    printf '5000\n' > "$HOME/.cache/mole/purge_stats"
    printf '1\n' > "$HOME/.cache/mole/purge_count"
}
perform_purge < /dev/null
EOF
		[ "$status" -eq 0 ] || { echo "$output"; return 1; }
		if [[ "$dry" == 1 ]]; then
			[[ "$output" == *"Would free approximately: ${esc}[0;33m5.1MB${esc}[0m"* ]] || { echo "$output"; return 1; }
		else
			[[ "$output" == *"Estimated space freed: ${esc}[0;33m5.1MB${esc}[0m"* ]] || { echo "$output"; return 1; }
		fi
	done
}

@test "clean_project_artifacts: handles empty menu options under set -u" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

mkdir -p "$HOME/www/test-project/node_modules"
touch "$HOME/www/test-project/package.json"

PURGE_SEARCH_PATHS=("$HOME/www")
get_dir_size_kb() { echo 0; }

clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"No artifacts found to purge"* ]]
}

@test "clean_project_artifacts: include-empty exposes zero-size artifacts (#869)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

mkdir -p "$HOME/.cache/mole"
echo "0" > "$HOME/.cache/mole/purge_stats"

mkdir -p "$HOME/www/test-project/node_modules"
touch "$HOME/www/test-project/package.json"
touch -t 202001010101 "$HOME/www/test-project/node_modules" "$HOME/www/test-project/package.json" "$HOME/www/test-project"

PURGE_SEARCH_PATHS=("$HOME/www")
get_dir_size_kb() { echo 0; }

export MOLE_PURGE_INCLUDE_EMPTY=1
export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null

stats_dir="${XDG_CACHE_HOME:-$HOME/.cache}/mole"
echo "COUNT=$(cat "$stats_dir/purge_count" 2> /dev/null || echo missing)"
echo "SIZE=$(cat "$stats_dir/purge_stats" 2> /dev/null || echo missing)"
[[ -d "$HOME/www/test-project/node_modules" ]]
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"COUNT=1"* ]] || return 1
	[[ "$output" == *"SIZE=0"* ]]
}

@test "clean_project_artifacts: reports size errors as incomplete instead of an empty inventory" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

mkdir -p "$HOME/www/test-project/node_modules"
touch "$HOME/www/test-project/package.json"
touch -t 202001010101 "$HOME/www/test-project/node_modules" "$HOME/www/test-project/package.json" "$HOME/www/test-project"

PURGE_SEARCH_PATHS=("$HOME/www")
get_dir_size_kb() { echo ERROR; }

clean_project_artifacts </dev/null
printf 'OUTCOME=%s\n' "$PURGE_RUN_OUTCOME"
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"Could not measure ~/www/test-project/node_modules; skipped"* ]] || return 1
	[[ "$output" == *"OUTCOME=incomplete"* ]] || return 1
	[[ "$output" != *"No artifacts found to purge"* ]] || return 1
}

@test "clean_project_artifacts: preparation does not exhaust the activity evidence budget" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
purge_artifact_in_use() { return 1; }
artifact="$HOME/www/old-project/node_modules"
mkdir -p "$artifact"
printf 'payload\n' > "$artifact/file"
touch "$HOME/www/old-project/package.json"
touch -t 202001010101 "$artifact" "$artifact/file"
PURGE_SEARCH_PATHS=("$HOME/www")
fake_now=$(date +%s)
get_epoch_seconds() { printf '%s\n' "$fake_now"; }
eval "$(declare -f _mole_path_matches_identity | sed '1s/_mole_path_matches_identity/_original_path_matches_identity/')"
_mole_path_matches_identity() {
    fake_now=$((fake_now + 100))
    _original_path_matches_identity "$@"
}
safe_remove() { printf 'DEFAULT_SELECTED:%s\n' "$1"; }
MOLE_DRY_RUN=1 clean_project_artifacts </dev/null
EOF
	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"DEFAULT_SELECTED:$HOME/www/old-project/node_modules"* ]] || return 1
}

@test "clean_project_artifacts: removal cancellation stops the next eligible artifact" {
	for cancellation_status in 130 143; do
		run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" CANCELLATION_STATUS="$cancellation_status" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
purge_artifact_in_use() { return 1; }
for project in first second; do
    artifact="$HOME/www/$project/node_modules"
    mkdir -p "$artifact"
    printf 'payload\n' > "$artifact/file"
    touch "$HOME/www/$project/package.json"
    touch -t 202001010101 "$artifact" "$artifact/file"
done
PURGE_SEARCH_PATHS=("$HOME/www")
export MOLE_DRY_RUN=1
safe_remove() {
    printf 'REMOVE:%s\n' "$1"
    case "$1" in
        */first/node_modules) return "$CANCELLATION_STATUS" ;;
        *) printf 'UNEXPECTED_SECOND_REMOVAL\n'; return 0 ;;
    esac
}
set +e
clean_project_artifacts </dev/null
result=$?
printf 'OUTCOME=%s\n' "$PURGE_RUN_OUTCOME"
exit "$result"
EOF
		[ "$status" -eq "$cancellation_status" ] || return 1
		[[ "$output" == *"REMOVE:$HOME/www/first/node_modules"* ]] || return 1
		[[ "$output" == *"OUTCOME=cancelled"* ]] || return 1
		[[ "$output" != *"UNEXPECTED_SECOND_REMOVAL"* ]] || return 1
	done
}

@test "clean_project_artifacts: final activity cancellation stops before any removal" {
	for cancellation_status in 130 143; do
		run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" CANCELLATION_STATUS="$cancellation_status" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
purge_artifact_in_use() { return 1; }
for project in first second; do
    artifact="$HOME/www/$project/node_modules"
    mkdir -p "$artifact"
    printf 'payload\n' > "$artifact/file"
    touch "$HOME/www/$project/package.json"
    touch -t 202001010101 "$artifact" "$artifact/file"
done
PURGE_SEARCH_PATHS=("$HOME/www")
export MOLE_DRY_RUN=1
purge_target_activity_still_safe() { return "$CANCELLATION_STATUS"; }
safe_remove() {
    printf 'REMOVE:%s\n' "$1"
    case "$1" in
        */first/node_modules) return "$CANCELLATION_STATUS" ;;
        *) printf 'UNEXPECTED_SECOND_REMOVAL\n'; return 0 ;;
    esac
}
set +e
clean_project_artifacts </dev/null
result=$?
printf 'OUTCOME=%s\n' "$PURGE_RUN_OUTCOME"
exit "$result"
EOF
		[ "$status" -eq "$cancellation_status" ] || return 1
		[[ "$output" != *"REMOVE:"* ]] || return 1
		[[ "$output" == *"OUTCOME=cancelled"* ]] || return 1
		[[ "$output" != *"UNEXPECTED_SECOND_REMOVAL"* ]] || return 1
	done
}

@test "mo purge removes the remaining artifacts when one removal times out" {
	local mock_bin="$HOME/slow-rm-bin" project
	mkdir -p "$mock_bin"
	cat > "$mock_bin/rm" <<'MOCK'
#!/bin/bash
# Delete part of the tree, then stall, like a large node_modules on a slow disk.
if [[ "$*" == *"/www/slow/node_modules"* ]]; then
    /bin/rm -f "$HOME/www/slow/node_modules/gone"
    exec sleep 10
fi
exec /bin/rm "$@"
MOCK
	chmod +x "$mock_bin/rm"
	for project in slow quick; do
		mkdir -p "$HOME/www/$project/node_modules"
		printf 'payload\n' > "$HOME/www/$project/node_modules/gone"
		printf 'payload\n' > "$HOME/www/$project/node_modules/kept"
		touch "$HOME/www/$project/package.json"
	done
	# The menu lists the largest project first, so the slow one is removed first.
	dd if=/dev/zero of="$HOME/www/slow/node_modules/kept" bs=1024 count=256 2> /dev/null
	touch -t 202001010101 "$HOME"/www/*/node_modules/* "$HOME"/www/*/node_modules
	/bin/rm -f "$HOME/Library/Logs/mole/operations.log"

	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PATH="$mock_bin:$PATH" MOLE_SKIP_MAIN=1 \
		MOLE_TIMEOUT_DISK_VERIFY_SEC=2 /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/bin/purge.sh"
purge_node_modules_is_protected() { return 1; }
PURGE_SEARCH_PATHS=("$HOME/www")
start_purge
perform_purge </dev/null
EOF

	[ "$status" -eq 1 ] || { echo "status=$status $output"; return 1; }
	[[ ! -e "$HOME/www/slow/node_modules/gone" && -e "$HOME/www/slow/node_modules/kept" ]] || return 1
	[[ ! -e "$HOME/www/quick/node_modules" ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Could not finish removing ~/www/slow/node_modules (stopped after 2s, may be partly removed; delete the rest by hand)"* ]] || { echo "$output"; return 1; }
	[[ "$output" == *"Purge incomplete"* && "$output" == *"Items: 1 "* ]] || { echo "$output"; return 1; }
	local oplog
	oplog=$(< "$HOME/Library/Logs/mole/operations.log")
	[[ "$oplog" == *"FAILED $HOME/www/slow/node_modules (removal timed out)"* ]] || { echo "$oplog"; return 1; }
	[[ "$oplog" == *"session ended at "*", 1 items, "* ]] || { echo "$oplog"; return 1; }
}

@test "clean_project_artifacts: an activity check that times out keeps only that artifact" {
	local phase reason
	for phase in recheck sink; do
		reason="activity check timed out"
		[[ "$phase" == recheck ]] || reason="final removal check failed"
		run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" PHASE="$phase" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
for project in first second; do
    artifact="$HOME/www/$project/node_modules"
    mkdir -p "$artifact"
    printf 'payload\n' > "$artifact/file"
    touch "$HOME/www/$project/package.json"
    touch -t 202001010101 "$artifact/file" "$artifact"
done
PURGE_SEARCH_PATHS=("$HOME/www")
checks=0
purge_target_activity_still_safe() {
    [[ "$1" == */first/node_modules ]] || return 0
    checks=$((checks + 1))
    # The delete loop asks first; the final guard inside safe_remove asks again.
    [[ "$PHASE" == sink && $checks -eq 1 ]] || return 124
}
result=0
clean_project_artifacts </dev/null || result=$?
printf 'RESULT=%s OUTCOME=%s CHECKS=%s\n' "$result" "$PURGE_RUN_OUTCOME" "$checks"
EOF
		[ "$status" -eq 0 ] || { echo "$phase: $output"; return 1; }
		[[ "$output" == *"RESULT=0 OUTCOME=incomplete CHECKS=$([[ "$phase" == sink ]] && echo 2 || echo 1)"* ]] || { echo "$phase: $output"; return 1; }
		[[ "$output" == *"Skipped ~/www/first/node_modules ($reason; re-run mo purge to review it again)"* ]] || { echo "$phase: $output"; return 1; }
		[[ -f "$HOME/www/first/node_modules/file" ]] || return 1
		[[ ! -e "$HOME/www/second/node_modules" ]] || { echo "$phase: $output"; return 1; }
	done
}

@test "clean_project_artifacts: manually selected uncertain activity never reaches removal" {
	local script_file
	script_file=$(mktemp "$HOME/uncertain_selection.XXXXXX.sh")

	cat > "$script_file" <<'SCRIPT'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }
artifact="$HOME/www/uncertain-project/node_modules"
mkdir -p "$artifact" "$HOME/.cache/mole"
printf 'payload\n' > "$artifact/file"
touch "$HOME/www/uncertain-project/package.json"
touch -t 202001010101 "$artifact" "$artifact/file"
PURGE_SEARCH_PATHS=("$HOME/www")
get_dir_size_kb() { echo 1; }
is_recently_modified() {
    _PURGE_ACTIVITY_STATE=uncertain
    return 124
}
select_purge_categories() {
    PURGE_SELECTION_RESULT=0
    return 0
}
confirm_purge_cleanup() { return 0; }
safe_remove() {
    printf 'UNEXPECTED_REMOVE:%s\n' "$1"
    return 0
}
set +e
clean_project_artifacts
result=$?
set -e
printf 'RESULT=%s OUTCOME=%s\n' "$result" "$PURGE_RUN_OUTCOME"
SCRIPT

	run _run_in_pty "$script_file"
	rm -f "$script_file"

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"RESULT=0 OUTCOME=incomplete"* ]] || return 1
	[[ "$output" == *"uncertain-project/node_modules (activity check timed out"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_REMOVE:"* ]]
}

@test "clean_project_artifacts: dry-run does not count failed removals" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

mkdir -p "$HOME/.cache/mole"
echo "0" > "$HOME/.cache/mole/purge_stats"
# purge_count must be seeded too: without it this reads a previous test's file
# through the shared HOME, or reports "missing" when run alone.
echo "0" > "$HOME/.cache/mole/purge_count"

mkdir -p "$HOME/www/test-project/node_modules"
echo "test data" > "$HOME/www/test-project/node_modules/file.js"
touch "$HOME/www/test-project/package.json"
# The contained file has to be aged as well. Recency is judged from the newest
# entry inside the artifact, so a fresh file.js marks the whole node_modules as
# recent, the non-interactive branch skips it, and the failed-removal path this
# test exists for is never reached.
touch -t 202001010101 "$HOME/www/test-project/node_modules/file.js" \
    "$HOME/www/test-project/node_modules" "$HOME/www/test-project/package.json" "$HOME/www/test-project"

PURGE_SEARCH_PATHS=("$HOME/www")
safe_remove() { return 1; }

export MOLE_DRY_RUN=1
clean_project_artifacts

stats_dir="${XDG_CACHE_HOME:-$HOME/.cache}/mole"
echo "COUNT=$(cat "$stats_dir/purge_count" 2> /dev/null || echo missing)"
echo "SIZE=$(cat "$stats_dir/purge_stats" 2> /dev/null || echo missing)"
[[ -d "$HOME/www/test-project/node_modules" ]]
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"Skipped ~/www/test-project/node_modules (final removal check failed; re-run mo purge to review it again)"* ]] || return 1
	[[ "$output" == *"COUNT=0"* ]] || return 1
	[[ "$output" == *"SIZE=0"* ]]
}

@test "clean_project_artifacts accepts configured artifacts outside HOME (#1205)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" BATS_TEST_TMPDIR="$BATS_TEST_TMPDIR" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

external_root="$BATS_TEST_TMPDIR/var-www"
artifact="$external_root/site/node_modules"
mkdir -p "$artifact" "$HOME/.cache/mole"
touch "$external_root/site/package.json"

PURGE_SEARCH_PATHS=("$external_root")
scan_purge_targets() { printf '%s\n' "$artifact" > "$2"; }
get_dir_size_kb() { echo 1; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
safe_remove() {
    printf 'REMOVE:%s\n' "$1"
    return 0
}

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ]
	[[ "$output" == *"REMOVE:$BATS_TEST_TMPDIR/var-www/site/node_modules"* ]]
}

@test "clean_project_artifacts refuses a candidate reached through a replaced configured root" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

configured_root="$HOME/www"
original_root="$HOME/www-original"
redirected_root="$HOME/redirected"
artifact="$configured_root/project/node_modules"
redirected_artifact="$redirected_root/project/node_modules"
mkdir -p "$artifact" "$redirected_artifact" "$HOME/.cache/mole"
touch "$configured_root/project/package.json" "$redirected_root/project/package.json"

PURGE_SEARCH_PATHS=("$configured_root")
scan_purge_targets() { printf '%s\n' "$artifact" > "$2"; }
get_dir_size_kb() { echo 1; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() {
	mv "$configured_root" "$original_root"
	ln -s "$redirected_root" "$configured_root"
	return 0
}

clean_project_artifacts </dev/null

original_preserved=false
redirected_preserved=false
[[ -d "$original_root/project/node_modules" ]] && original_preserved=true
[[ -d "$redirected_artifact" ]] && redirected_preserved=true
rm "$configured_root"
mv "$original_root" "$configured_root"
rm -rf "$redirected_root"
[[ "$original_preserved" == "true" ]] || exit 1
[[ "$redirected_preserved" == "true" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || return 1
}

@test "clean_project_artifacts rejects results when a symlink root target is replaced" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

configured_root="$HOME/www"
physical_root="$HOME/www-target"
original_root="$HOME/www-original"
artifact="$configured_root/project/node_modules"
mkdir -p "$physical_root/project/node_modules" "$HOME/.cache/mole"
touch "$physical_root/project/package.json"
/bin/rmdir "$configured_root"
ln -s "$physical_root" "$configured_root"

PURGE_SEARCH_PATHS=("$configured_root")
scan_purge_targets() {
	printf '%s\n' "$artifact" > "$2"
	mv "$physical_root" "$original_root"
	mkdir -p "$physical_root/project/node_modules"
	touch "$physical_root/project/package.json"
}
safe_remove() {
	printf 'UNEXPECTED_REMOVE:%s\n' "$1"
	return 1
}

clean_project_artifacts </dev/null

[[ -L "$configured_root" ]] || exit 1
[[ -d "$original_root/project/node_modules" ]] || exit 1
[[ -d "$physical_root/project/node_modules" ]] || exit 1
/bin/rm "$configured_root"
mv "$physical_root" "$configured_root"
/bin/rm -rf "$original_root"
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Skipped 1 project scan root because scanning did not complete"* ]] || return 1
	[[ "$output" != *"UNEXPECTED_REMOVE:"* ]] || return 1
}

@test "clean_project_artifacts refuses a replacement at the selected artifact leaf" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

configured_root="$HOME/www"
artifact="$configured_root/project/node_modules"
original_artifact="$configured_root/project/node_modules-original"
replacement="$HOME/replacement-node-modules"
mkdir -p "$artifact" "$replacement" "$HOME/.cache/mole"
touch "$configured_root/project/package.json"

PURGE_SEARCH_PATHS=("$configured_root")
scan_purge_targets() { printf '%s\n' "$artifact" > "$2"; }
get_dir_size_kb() { echo 1; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() {
	mv "$artifact" "$original_artifact"
	mv "$replacement" "$artifact"
	return 0
}

clean_project_artifacts </dev/null

[[ -d "$original_artifact" ]] || exit 1
[[ -d "$artifact" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || return 1
}

@test "clean_project_artifacts rechecks identity after the final activity probe" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

configured_root="$HOME/www"
artifact="$configured_root/project/node_modules"
original_artifact="$configured_root/project/node_modules-original"
replacement="$HOME/replacement-node-modules"
mkdir -p "$artifact" "$replacement" "$HOME/.cache/mole"
touch "$configured_root/project/package.json"

PURGE_SEARCH_PATHS=("$configured_root")
scan_purge_targets() { printf '%s\n' "$artifact" > "$2"; }
get_dir_size_kb() { echo 1; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
activity_calls=0
rm_trace="$HOME/target-rm-reached"
purge_target_activity_still_safe() {
	activity_calls=$((activity_calls + 1))
	if [[ $activity_calls -eq 2 ]]; then
		mv "$artifact" "$original_artifact"
		mv "$replacement" "$artifact"
	fi
	return 0
}
rm() {
	if [[ "$*" == *"$artifact"* ]]; then
		printf 'TARGET_RM_REACHED:%s\n' "$*" > "$rm_trace"
		return 0
	fi
	command /bin/rm "$@"
}

clean_project_artifacts </dev/null

printf 'ACTIVITY_CALLS=%s\n' "$activity_calls"
[[ -d "$original_artifact" ]] || exit 1
[[ -d "$artifact" ]] || exit 1
[[ ! -e "$rm_trace" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"ACTIVITY_CALLS=2"* ]] || return 1
}

@test "clean_project_artifacts: non-interactive dry-run shows cloud marker and preserves artifact" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"

cloud_root="$HOME/Library/CloudStorage"
cloud_artifact="$cloud_root/TestProvider/SampleProject/target"
mkdir -p "$cloud_artifact" "$HOME/.cache/mole"
touch "$cloud_root/TestProvider/SampleProject/Cargo.toml"

PURGE_SEARCH_PATHS=("$cloud_root")
scan_purge_targets() { printf '%s\n' "$cloud_artifact" > "$2"; }
get_dir_size_kb() { echo 4; }
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() {
	printf 'REMOVE:%s\n' "$1"
	return 0
}

export MOLE_DRY_RUN=1
clean_project_artifacts </dev/null

[[ -d "$cloud_artifact" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"REMOVE:$HOME/Library/CloudStorage/TestProvider/SampleProject/target"* ]] || return 1
	[[ "$output" == *"[cloud] ~/Library/CloudStorage/TestProvider/SampleProject/target"* ]] || return 1
	[[ "$output" == *"4KB"* ]] || return 1
}

@test "clean_project_artifacts: non-interactive real run skips cloud and keeps local selection aligned after sorting" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/project.sh"
purge_node_modules_is_protected() { return 1; }

cloud_root="$HOME/Library/CloudStorage"
cloud_artifact="$cloud_root/TestProvider/CloudProject/target"
local_root="$HOME/www"
local_artifact="$local_root/LocalProject/node_modules"
mkdir -p "$cloud_artifact" "$local_artifact" "$HOME/.cache/mole"
touch "$cloud_root/TestProvider/CloudProject/Cargo.toml"
touch "$local_root/LocalProject/package.json"

PURGE_SEARCH_PATHS=("$cloud_root" "$local_root")
scan_purge_targets() {
	case "$1" in
		"$cloud_root") printf '%s\n' "$cloud_artifact" > "$2" ;;
		"$local_root") printf '%s\n' "$local_artifact" > "$2" ;;
	esac
}
get_dir_size_kb() {
	case "$1" in
		"$cloud_artifact") echo 4 ;;
		"$local_artifact") echo 8 ;;
	esac
}
is_recently_modified() {
	_PURGE_ACTIVITY_STATE=old
	return 1
}
purge_target_activity_still_safe() { return 0; }
safe_remove() {
	printf 'REMOVE:%s\n' "$1"
	return 0
}

unset MOLE_DRY_RUN
clean_project_artifacts </dev/null
EOF

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Skipped 1 cloud-synced artifact in non-interactive mode"* ]] || return 1
	[[ "$output" == *"REMOVE:$HOME/www/LocalProject/node_modules"* ]] || return 1
	[[ "$output" != *"REMOVE:$HOME/Library/CloudStorage/TestProvider/CloudProject/target"* ]] || return 1
}

@test "clean_project_artifacts: scans and finds artifacts" {
	if ! command -v gtimeout >/dev/null 2>&1 && ! command -v timeout >/dev/null 2>&1; then
		skip "gtimeout/timeout not available"
	fi

	mkdir -p "$HOME/www/test-project/node_modules/package1"
	echo "test data" >"$HOME/www/test-project/node_modules/package1/index.js"

	mkdir -p "$HOME/www/test-project"

	timeout_cmd="timeout"
	command -v timeout >/dev/null 2>&1 || timeout_cmd="gtimeout"

	run /bin/bash -c "
        export HOME='$HOME'
        exec $timeout_cmd 5 '$PROJECT_ROOT/bin/purge.sh' 2>&1 < /dev/null
    "

	[ "$status" -eq 0 ] || return 1
	[[ "$output" == *"Purge Project Artifacts"* ]] || return 1
	[[ "$output" == *"No items selected"* ]] ||
		[[ "$output" == *"Purge complete"* ]] ||
		[[ "$output" == *"No old"* ]] ||
		[[ "$output" == *"Great"* ]] || return 1
}

@test "mo purge: command exists and is executable" {
	[ -x "$PROJECT_ROOT/mole" ]
	[ -f "$PROJECT_ROOT/bin/purge.sh" ]
}

@test "mo purge: shows in help text" {
	run env HOME="$HOME" "$PROJECT_ROOT/mole" --help
	[ "$status" -eq 0 ]
	[[ "$output" == *"mo purge"* ]]
}

@test "mo purge --help includes include-empty option" {
	run env HOME="$HOME" "$PROJECT_ROOT/mole" purge --help
	[ "$status" -eq 0 ]
	[[ "$output" == *"--include-empty"* ]] || return 1
	[[ "$output" == *"Show zero-size project artifact directories"* ]]
}

@test "mo purge -h shows usage and exits 0" {
	run env HOME="$HOME" "$PROJECT_ROOT/mole" purge -h
	[ "$status" -eq 0 ]
	[[ "$output" == *"Usage:"* && "$output" == *"mo purge [options]"* ]] || return 1
	[[ "$output" == *"-h, --help"* ]]
}

@test "mo purge: accepts --debug flag" {
	if ! command -v gtimeout >/dev/null 2>&1 && ! command -v timeout >/dev/null 2>&1; then
		skip "gtimeout/timeout not available"
	fi

	timeout_cmd="timeout"
	command -v timeout >/dev/null 2>&1 || timeout_cmd="gtimeout"

	run /bin/bash -c "
        export HOME='$HOME'
        $timeout_cmd 10 '$PROJECT_ROOT/mole' purge --debug < /dev/null 2>&1 || true
    "
	true
}

@test "mo purge: accepts --dry-run flag" {
	if ! command -v gtimeout >/dev/null 2>&1 && ! command -v timeout >/dev/null 2>&1; then
		skip "gtimeout/timeout not available"
	fi

	timeout_cmd="timeout"
	command -v timeout >/dev/null 2>&1 || timeout_cmd="gtimeout"

	run /bin/bash -c "
        export HOME='$HOME'
        $timeout_cmd 10 '$PROJECT_ROOT/mole' purge --dry-run < /dev/null 2>&1 || true
    "

	[[ "$output" == *"DRY RUN MODE"* ]] || [[ "$output" == *"Dry run complete"* ]]
}

@test "mo purge: accepts --include-empty flag" {
	if ! command -v gtimeout >/dev/null 2>&1 && ! command -v timeout >/dev/null 2>&1; then
		skip "gtimeout/timeout not available"
	fi

	timeout_cmd="timeout"
	command -v timeout >/dev/null 2>&1 || timeout_cmd="gtimeout"

	run /bin/bash -c "
        export HOME='$HOME'
        $timeout_cmd 10 '$PROJECT_ROOT/mole' purge --include-empty --dry-run < /dev/null 2>&1
    "

	[ "$status" -eq 0 ] || [ "$status" -eq 2 ]
	[[ "$output" != *"Unknown option"* ]]
}

@test "mo purge: creates cache directory for stats" {
	if ! command -v gtimeout >/dev/null 2>&1 && ! command -v timeout >/dev/null 2>&1; then
		skip "gtimeout/timeout not available"
	fi

	timeout_cmd="timeout"
	command -v timeout >/dev/null 2>&1 || timeout_cmd="gtimeout"

	/bin/bash -c "
        export HOME='$HOME'
        $timeout_cmd 10 '$PROJECT_ROOT/mole' purge < /dev/null 2>&1 || true
    "

	[ -d "$HOME/.cache/mole" ] || [ -d "${XDG_CACHE_HOME:-$HOME/.cache}/mole" ]
}

@test "mo purge skips whitelisted project artifacts (#1427)" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

protected="$HOME/www/protected/node_modules"
unprotected="$HOME/www/unprotected/node_modules"
# Stored decomposed, as Foundation writes it, and typed composed in the list.
decomposed="$HOME/www/"$'cafe\xcc\x81'"/node_modules"
composed="$HOME/www/"$'caf\xc3\xa9'"/node_modules"
mkdir -p "$protected" "$unprotected" "$decomposed" "$HOME/.config/mole" "$HOME/.cache/mole"
printf 'keep\n' > "$decomposed/keep.js"
touch "${decomposed%/*}/package.json"
touch -t 202001010101 "$decomposed/keep.js" "$decomposed" "${decomposed%/*}/package.json" "${decomposed%/*}"
printf 'keep\n' > "$protected/keep.js"
printf 'remove\n' > "$unprotected/remove.js"
touch "$HOME/www/protected/package.json" "$HOME/www/unprotected/package.json"
touch -t 202001010101 \
    "$protected/keep.js" "$protected" "$HOME/www/protected/package.json" "$HOME/www/protected" \
    "$unprotected/remove.js" "$unprotected" "$HOME/www/unprotected/package.json" "$HOME/www/unprotected"
printf '%s\n' "$protected" "$composed" > "$HOME/.config/mole/whitelist"

export MOLE_SKIP_MAIN=1
export MOLE_TEST_NO_AUTH=1
source "$PROJECT_ROOT/bin/purge.sh"
purge_node_modules_is_protected() { return 1; }
PURGE_SEARCH_PATHS=("$HOME/www")
scan_purge_targets() {
    printf '%s\n' "$protected" "$unprotected" "$decomposed" > "$2"
}
get_dir_size_kb() {
    [[ "$1" == "$protected" ]] && touch "$HOME/unexpected-protected-size"
    echo 1
}
get_file_mtime() { echo 1577836800; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
purge_target_activity_still_safe() { return 0; }

start_purge
clean_project_artifacts </dev/null

protected_loaded=false
for pattern in "${WHITELIST_PATTERNS[@]}"; do
    if [[ "$pattern" == "$protected" ]]; then
        protected_loaded=true
        break
    fi
done
[[ "$protected_loaded" == "true" ]] || exit 1
[[ ! -e "$HOME/unexpected-protected-size" ]] || exit 1
[[ -d "$protected" ]] || exit 1
[[ -d "$decomposed" ]] || { echo "LOST_DECOMPOSED"; exit 1; }
[[ ! -e "$unprotected" ]] || exit 1
EOF

	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# .NET bin directory detection tests
@test "is_dotnet_bin_dir: finds .NET context in parent directory with Debug dir" {
	mkdir -p "$HOME/www/dotnet-app/bin/Debug"
	touch "$HOME/www/dotnet-app/MyProject.csproj"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_dotnet_bin_dir '$HOME/www/dotnet-app/bin'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")

	[[ "$result" == "FOUND" ]]
}

@test "is_dotnet_bin_dir: requires .csproj AND Debug/Release" {
	mkdir -p "$HOME/www/dotnet-app/bin"
	touch "$HOME/www/dotnet-app/MyProject.csproj"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_dotnet_bin_dir '$HOME/www/dotnet-app/bin'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")

	# Should not find it because Debug/Release directories don't exist
	[[ "$result" == "NOT_FOUND" ]]
}

@test "is_dotnet_bin_dir: rejects non-bin directories" {
	mkdir -p "$HOME/www/dotnet-app/obj"
	touch "$HOME/www/dotnet-app/MyProject.csproj"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        if is_dotnet_bin_dir '$HOME/www/dotnet-app/obj'; then
            echo 'FOUND'
        else
            echo 'NOT_FOUND'
        fi
    ")
	[[ "$result" == "NOT_FOUND" ]]
}

# Integration test for bin scanning
@test "purge drops a failed unit read even when another root covers its partial results" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/www/"{bad,good}/dist
touch "$HOME/www/"{bad,good}/package.json
PURGE_SEARCH_PATHS=("$HOME/www" "$HOME/www/bad")
scan_purge_targets() {
    if [[ "$1" == "$HOME/www" ]]; then
        printf '%s\n' "$1/good/dist" > "$2"
    else
        printf '%s\n' "$1/dist" > "$2"
        printf '%s\n' "$2" > "$HOME/bad-unit"
    fi
}
cat() {
    if [[ -f "$HOME/bad-unit" && "${1:-}" == "$(< "$HOME/bad-unit")" ]]; then
        command cat "$1"
        echo hit > "$HOME/injected"
        return 7
    fi
    command cat "$@"
}
get_dir_size_kb() { echo 4; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
purge_target_activity_still_safe() { return 0; }
safe_remove() { printf 'REVIEW:%s\n' "$1"; }
MOLE_DRY_RUN=1 clean_project_artifacts </dev/null
[[ -s "$HOME/injected" && "$PURGE_RUN_OUTCOME" == incomplete ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
	[[ "$output" == *"REVIEW:$HOME/www/good/dist"* ]] || { echo "$output"; return 1; }
	[[ "$output" != *"REVIEW:$HOME/www/bad/dist"* ]] || { echo "$output"; return 1; }
}

@test "purge rejects partial deduplication output on sort failure" {
	local code
	for code in 7 124 130; do
		run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" FAIL_CODE="$code" XDG_CACHE_HOME="$HOME/cache-$code" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
export MOLE_SKIP_MAIN=1 MOLE_DRY_RUN=1
source "$PROJECT_ROOT/bin/purge.sh"
mkdir -p "$HOME/www/good/dist"
touch "$HOME/www/good/package.json"
PURGE_SEARCH_PATHS=("$HOME/www")
scan_purge_targets() { printf '%s\n' "$1/good/dist" > "$2"; }
sort() {
    if [[ "${1:-}" == -u && "${2:-}" == *mole-purge-dedupe* ]]; then
        command sort "$@"
        echo hit > "$HOME/sort-failed-$FAIL_CODE"
        return "$FAIL_CODE"
    fi
    command sort "$@"
}
get_dir_size_kb() { echo 4; }
is_recently_modified() { _PURGE_ACTIVITY_STATE=old; return 1; }
purge_target_activity_still_safe() { return 0; }
safe_remove() { printf 'REVIEW:%s\n' "$1"; }
log_operation_session_end() { echo "END:$*"; }
start_purge
[[ -f "$XDG_CACHE_HOME/mole/purge_scanning" ]] || exit 2
perform_purge </dev/null
EOF
		[ "$status" -eq "$code" ] || { echo "$output"; return 1; }
		[ -s "$HOME/sort-failed-$code" ]
		[ ! -e "$HOME/cache-$code/mole/purge_scanning" ]
		[[ "$output" != *"REVIEW:"* ]] || { echo "$output"; return 1; }
		[[ "$output" == *"END:purge 0 0"* ]] || { echo "$output"; return 1; }
	done
}

@test "scan_purge_targets: includes .NET bin directories with Debug/Release" {
	mkdir -p "$HOME/www/dotnet-app/bin/Debug"
	touch "$HOME/www/dotnet-app/MyProject.csproj"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/dotnet-app/bin' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'MISSING'
        fi
    ")

	rm -f "$scan_output"

	[[ "$result" == "FOUND" ]]
}

@test "scan_purge_targets: skips generic bin directories (non-.NET)" {
	mkdir -p "$HOME/www/ruby-app/bin"
	touch "$HOME/www/ruby-app/Gemfile"

	local scan_output
	scan_output="$(mktemp)"

	result=$(/bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        scan_purge_targets '$HOME/www' '$scan_output'
        if grep -q '$HOME/www/ruby-app/bin' '$scan_output'; then
            echo 'FOUND'
        else
            echo 'SKIPPED'
        fi
    ")

	rm -f "$scan_output"
	[[ "$result" == "SKIPPED" ]]
}


@test "scan_purge_targets: newline paths never reach line filters as sibling candidates" {
	run env HOME="$HOME" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
root=$(mktemp -d "$HOME/line-scan.XXXXXX")
mkdir -p "$root/normal/node_modules" "$root/bad"$'\n'"/node_modules" "$root/mid"$'\n'"name/node_modules" "$HOME/.cache/mole"
export TRACE="$root/trace"
is_safe_project_artifact() {
    printf '%s\n' "$1" >> "$TRACE"
    return 1
}
MO_USE_FIND=1 scan_purge_targets "$root" "$root/result" || exit 1
[[ "$(cat "$TRACE")" == "$root/normal/node_modules" ]] || { cat "$TRACE"; exit 1; }
mkdir -p "$root/mock"
cat > "$root/mock/fd" <<'STUB'
#!/bin/bash
[[ " $* " == *" --print0 "* ]] || exit 9
if [[ " $* " == *" --type d "* ]]; then
    printf "%s\0" "$FIX/bad"$'\n'"/node_modules" "$FIX/fd-only/node_modules"
fi
echo called >> "$FIX/calls"
STUB
chmod +x "$root/mock/fd"
export FIX="$root" PATH="$root/mock:$PATH"
: > "$TRACE"
MO_USE_FIND=0 scan_purge_targets "$root" "$root/result" || exit 1
[[ "$(cat "$TRACE")" == "$root/fd-only/node_modules" && -s "$root/calls" ]] || exit 1
: > "$TRACE"
cat > "$root/mock/stat" <<'STUB'
#!/bin/bash
if [[ "$*" == *".walk" ]]; then exit 143; fi
exec /usr/bin/stat "$@"
STUB
chmod +x "$root/mock/stat"
rc=0
STAT_BSD="$root/mock/stat" MO_USE_FIND=0 scan_purge_targets "$root" "$root/result" || rc=$?
[[ "$rc" == 143 && ! -s "$TRACE" && ! -s "$root/result" ]] || { echo "status $rc"; exit 1; }
MO_USE_FIND=1 scan_purge_targets "$root/bad"$'\n' "$root/result"
[[ ! -s "$TRACE" && ! -s "$root/result" ]]
EOF
	[ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
