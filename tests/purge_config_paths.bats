#!/usr/bin/env bats

load helpers/common

setup_file() {
    export MOLE_PURGE_YES=1
    mole_test_setup_home purge-config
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
    rm -rf "$HOME/.config"
    mkdir -p "$HOME/.config/mole"
}

@test "load_purge_config loads default paths when config file is missing" {
    run env HOME="$HOME" /bin/bash -c "source '$PROJECT_ROOT/lib/clean/project.sh'; echo \"\${PURGE_SEARCH_PATHS[*]}\""
    
    [ "$status" -eq 0 ]
    
    [[ "$output" == *"$HOME/Projects"* ]] || return 1
    [[ "$output" == *"$HOME/GitHub"* ]] || return 1
    [[ "$output" == *"$HOME/dev"* ]]
}

@test "load_purge_config loads custom paths from config file" {
    local config_file="$HOME/.config/mole/purge_paths"
    
    cat > "$config_file" << EOF
$HOME/custom/projects
$HOME/work
EOF

    run env HOME="$HOME" /bin/bash -c "source '$PROJECT_ROOT/lib/clean/project.sh'; echo \"\${PURGE_SEARCH_PATHS[*]}\""
    
    [ "$status" -eq 0 ]
    
    [[ "$output" == *"$HOME/custom/projects"* ]] || return 1
    [[ "$output" == *"$HOME/work"* ]] || return 1
    [[ "$output" != *"$HOME/GitHub"* ]]
}

@test "load_purge_config can exclude default cloud storage roots" {
    local config_file="$HOME/.config/mole/purge_paths"

    cat > "$config_file" << EOF
$HOME/custom/projects
EOF

    run env HOME="$HOME" /bin/bash -c "source '$PROJECT_ROOT/lib/clean/project.sh'; printf '%s\n' \"\${PURGE_SEARCH_PATHS[@]}\""

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == "$HOME/custom/projects" ]] || return 1
    [[ "$output" != *"$HOME/Library/CloudStorage"* ]] || return 1
    [[ "$output" != *"$HOME/Library/Mobile Documents"* ]] || return 1
}

@test "purge paths preserves a single custom path without a final newline" {
    local config_file="$HOME/.config/mole/purge_paths"
    local expected_file="$BATS_TEST_TMPDIR/expected-purge-paths"
    mkdir -p "$HOME/Projects" "$HOME/custom projects"
    printf '%s' "$HOME/custom projects" > "$config_file"
    cp "$config_file" "$expected_file"

    run env HOME="$HOME" EDITOR=/usr/bin/true MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" purge --paths

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"Using custom config with 1 paths"* ]] || return 1
    cmp "$expected_file" "$config_file"
}

@test "load_purge_config includes the final custom path without a newline" {
    local config_file="$HOME/.config/mole/purge_paths"
    printf '%s\n%s' "$HOME/first" "$HOME/second project" > "$config_file"

    run env HOME="$HOME" /bin/bash -c "source '$PROJECT_ROOT/lib/clean/project.sh'; printf '%s\\n' \"\${PURGE_SEARCH_PATHS[@]}\""

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == "$HOME/first"$'\n'"$HOME/second project" ]]
}

@test "purge refuses unreadable custom paths without replacing them with discovered roots" {
    local option
    for option in --paths --dry-run; do
        local fixture_home="$BATS_TEST_TMPDIR/home-$option"
        local config_file="$fixture_home/.config/mole/purge_paths"
        local expected_file="$BATS_TEST_TMPDIR/expected-$option"
        mkdir -p "$fixture_home/.config/mole" "$fixture_home/custom projects" "$fixture_home/Projects/demo"
        touch "$fixture_home/Projects/demo/package.json"
        printf '%s\n' "$fixture_home/custom projects" > "$config_file"
        cp "$config_file" "$expected_file"
        chmod 000 "$config_file"
        if [[ -r "$config_file" ]]; then
            chmod 600 "$config_file"
            skip "requires a user that cannot read mode-000 files"
        fi

        run env HOME="$fixture_home" EDITOR=/usr/bin/true MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" purge "$option"

        chmod 600 "$config_file"
        cmp "$expected_file" "$config_file" || return 1
        [ "$status" -ne 0 ] || return 1
        [[ "$output" == *"Cannot read your purge paths:"* ]] || return 1
        [[ "$output" == *"chmod u+r"* ]] || return 1
        [[ "$output" != *"purge_shared.sh"* ]] || return 1
        [[ "$output" != *"Configuration updated"* ]] || return 1
    done
}

@test "purge paths preserves custom paths when the editor makes the configuration unreadable" {
    local fixture_home="$BATS_TEST_TMPDIR/editor-home"
    local config_file="$fixture_home/.config/mole/purge_paths"
    local expected_file="$BATS_TEST_TMPDIR/expected-editor-paths"
    mkdir -p "$fixture_home/.config/mole" "$fixture_home/custom projects" "$fixture_home/Projects/demo"
    touch "$fixture_home/Projects/demo/package.json"
    printf '%s\n' "$fixture_home/custom projects" > "$config_file"
    cp "$config_file" "$expected_file"
    chmod 000 "$config_file"
    if [[ -r "$config_file" ]]; then
        chmod 600 "$config_file"
        skip "requires a user that cannot read mode-000 files"
    fi
    chmod 600 "$config_file"

    run env HOME="$fixture_home" EDITOR="/bin/chmod 000" MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" purge --paths

    chmod 600 "$config_file"
    cmp "$expected_file" "$config_file" || return 1
    [ "$status" -ne 0 ] || return 1
    [[ "$output" == *"Cannot read your purge paths:"* ]] || return 1
    [[ "$output" == *"chmod u+r"* ]] || return 1
    [[ "$output" != *"purge_shared.sh"* ]] || return 1
    [[ "$output" != *"Configuration updated"* ]]
}

@test "purge refuses a config path that is not a readable file without discovering or rewriting" {
    local kind
    for kind in broken-link link-loop directory unsearchable-parent; do
        local fixture_home="$BATS_TEST_TMPDIR/home-$kind"
        local config_file="$fixture_home/.config/mole/purge_paths"
        mkdir -p "$fixture_home/.config/mole" "$fixture_home/Projects/demo"
        touch "$fixture_home/Projects/demo/package.json"
        case "$kind" in
            broken-link) ln -s "$fixture_home/unmounted/purge_paths" "$config_file" ;;
            link-loop) ln -s "$config_file" "$config_file" ;;
            directory) mkdir "$config_file" ;;
            unsearchable-parent)
                printf '%s\n' "$fixture_home/custom" > "$config_file"
                chmod 000 "$fixture_home/.config/mole"
                if [[ -x "$fixture_home/.config/mole" ]]; then
                    chmod 700 "$fixture_home/.config/mole"
                    skip "requires a user that cannot search mode-000 directories"
                fi
                ;;
        esac

        run env HOME="$fixture_home" MOLE_TEST_NO_AUTH=1 "$PROJECT_ROOT/mole" purge --dry-run

        [[ "$kind" != "unsearchable-parent" ]] || chmod 700 "$fixture_home/.config/mole"
        [ "$status" -ne 0 ] || return 1
        case "$kind" in
            broken-link | directory)
                [[ "$output" == *"Cannot read your purge paths: invalid path or broken link:"* ]] || return 1
                ;;
            link-loop)
                [[ "$output" == *"Cannot inspect your purge paths path:"* ]] || return 1
                ;;
            unsearchable-parent)
                [[ "$output" == *"Cannot access your purge paths directory:"* ]] || return 1
                [[ "$output" == *"chmod u+rx"* ]] || return 1
                ;;
        esac
        case "$kind" in
            directory)
                [[ -d "$config_file" ]] || return 1
                [[ -z "$(ls -A "$config_file")" ]] || return 1
                ;;
            unsearchable-parent)
                [[ "$(cat "$config_file")" == "$fixture_home/custom" ]] || return 1
                ;;
            *)
                [[ -L "$config_file" ]] || return 1
                ;;
        esac
    done
}

@test "load_purge_config keeps signal statuses silent and reports other read failures" {
    run env HOME="$HOME" /bin/bash --noprofile --norc -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        printf '%s\\n' '$HOME/custom' > \"\$PURGE_CONFIG_FILE\"
        mole_purge_read_paths_config() { return 130; }
        load_purge_config && echo 'signal=0' || echo \"signal=\$?\"
        mole_purge_read_paths_config() { return 1; }
        load_purge_config && echo 'failure=0' || echo \"failure=\$?\"
        cat \"\$PURGE_CONFIG_FILE\"
    "

    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"signal=130"* ]] || return 1
    [[ "$output" == *"failure=1"* ]] || return 1
    [ "$(grep -c 'Cannot read your purge paths' <<< "$output")" -eq 1 ] || return 1
    [[ "$output" == *"$HOME/custom"* ]] || return 1
}

@test "mo clean readers of an unreadable purge config print no shell error" {
    local config_file="$HOME/.config/mole/purge_paths"
    mkdir -p "$HOME/.config/mole"
    printf '%s\n' "$HOME/custom" > "$config_file"
    chmod 000 "$config_file"
    if [[ -r "$config_file" ]]; then
        chmod 600 "$config_file"
        skip "requires a user that cannot read mode-000 files"
    fi

    run env HOME="$HOME" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc -c "
        source '$PROJECT_ROOT/bin/clean.sh'
        discover_project_cache_roots > /dev/null
        probe_project_artifact_hints > /dev/null
        echo finished
    "

    chmod 600 "$config_file"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"finished"* ]] || return 1
    [[ "$output" != *"Permission denied"* ]] || return 1
    [[ "$output" != *"purge_shared.sh"* ]] || return 1
}

@test "load_purge_config expands tilde in paths" {
    local config_file="$HOME/.config/mole/purge_paths"
    
    cat > "$config_file" << EOF
~/tilde/expanded
~/another/one
EOF

    run env HOME="$HOME" /bin/bash -c "source '$PROJECT_ROOT/lib/clean/project.sh'; echo \"\${PURGE_SEARCH_PATHS[*]}\""
    
    [ "$status" -eq 0 ]
    
    [[ "$output" == *"$HOME/tilde/expanded"* ]] || return 1
    [[ "$output" == *"$HOME/another/one"* ]] || return 1
    [[ "$output" != *"~"* ]]
}

@test "load_purge_config ignores comments and empty lines" {
    local config_file="$HOME/.config/mole/purge_paths"
    
    cat > "$config_file" << EOF
$HOME/valid/path

   
$HOME/another/path
EOF

    run env HOME="$HOME" /bin/bash -c "source '$PROJECT_ROOT/lib/clean/project.sh'; echo \"\${#PURGE_SEARCH_PATHS[@]}\"; echo \"\${PURGE_SEARCH_PATHS[*]}\""
    
    [ "$status" -eq 0 ]
    
    local lines
    read -r -a lines <<< "$output"
    local count="${lines[0]}"
    
    [ "$count" -eq 2 ]
    [[ "$output" == *"$HOME/valid/path"* ]] || return 1
    [[ "$output" == *"$HOME/another/path"* ]]
}

@test "load_purge_config falls back to defaults if config file is empty" {
    local config_file="$HOME/.config/mole/purge_paths"
    touch "$config_file"

    run env HOME="$HOME" /bin/bash -c "source '$PROJECT_ROOT/lib/clean/project.sh'; echo \"\${PURGE_SEARCH_PATHS[*]}\""
    
    [ "$status" -eq 0 ]
    
    [[ "$output" == *"$HOME/Projects"* ]]
}

@test "load_purge_config falls back to defaults if config file has only comments" {
    local config_file="$HOME/.config/mole/purge_paths"
    echo "# Just a comment" > "$config_file"

    run env HOME="$HOME" /bin/bash -c "source '$PROJECT_ROOT/lib/clean/project.sh'; echo \"\${PURGE_SEARCH_PATHS[*]}\""

    [ "$status" -eq 0 ]

    [[ "$output" == *"$HOME/Projects"* ]]
}

@test "a config with no active paths uses defaults without discovering or rewriting (#1953)" {
    local config_file="$HOME/.config/mole/purge_paths" content
    mkdir -p "$HOME/demo-1953"
    touch "$HOME/demo-1953/package.json"

    for content in "" "# Notes only"; do
        printf '%s' "$content" > "$config_file"

        run env HOME="$HOME" /bin/bash -c "source '$PROJECT_ROOT/lib/clean/project.sh'; echo \"\${PURGE_SEARCH_PATHS[*]}\""

        [ "$status" -eq 0 ] || return 1
        [[ "$output" == *"$HOME/Projects"* ]] || return 1
        [[ "$output" != *"demo-1953"* ]] || return 1
        [ "$(cat "$config_file")" = "$content" ] || return 1
    done
    rm -rf "$HOME/demo-1953"
}

@test "load_purge_config deduplicates case variants on case-insensitive FS" {
    # Create a real directory so mole_purge_resolve_path_case can cd into it
    mkdir -p "$HOME/code"

    local config_file="$HOME/.config/mole/purge_paths"
    cat > "$config_file" << EOF
$HOME/code
$HOME/Code
EOF

    run env HOME="$HOME" /bin/bash -c "source '$PROJECT_ROOT/lib/clean/project.sh'; echo \"\${#PURGE_SEARCH_PATHS[@]}\""

    [ "$status" -eq 0 ]

    # On case-insensitive FS (macOS default) both resolve to the same path,
    # so count should be 1. On case-sensitive FS, Code doesn't exist, so
    # resolve_path_case returns it unchanged, count may be 2 which is correct
    # since they really are different directories. /bin/pwd queries the
    # filesystem (getcwd) so the case-folding test actually fires here,
    # unlike the bash builtin `pwd -P` which reuses the cd argument's
    # casing and makes this guard a no-op on APFS (#1416).
    if [[ -d "$HOME/Code" && "$(cd "$HOME/Code" && /bin/pwd -P)" == "$(cd "$HOME/code" && /bin/pwd -P)" ]]; then
        [ "$output" = "1" ]
    fi
}

@test "discover_project_dirs deduplicates default Code vs actual code" {
    # Simulate: $HOME/code exists (actual dir), $HOME/Code is in defaults
    mkdir -p "$HOME/code/myproject"
    touch "$HOME/code/myproject/package.json"

    # No config file, triggers discovery
    run env HOME="$HOME" /bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        discover_project_dirs
    "

    [ "$status" -eq 0 ]

    # On case-insensitive FS, $HOME/code should appear only once. See the
    # load_purge_config test above for why the guard uses /bin/pwd -P.
    if [[ -d "$HOME/Code" && "$(cd "$HOME/Code" && /bin/pwd -P)" == "$(cd "$HOME/code" && /bin/pwd -P)" ]]; then
        local count
        count=$(echo "$output" | grep -c "$HOME/code" || true)
        [ "$count" -le 1 ]
    fi
}

@test "discover_project_dirs shows a Workspace default once when the on-disk dir is workspace (#1416)" {
    # The default search paths include ~/Workspace (capital W). When the
    # real on-disk directory is ~/workspace (lowercase) on a
    # case-insensitive APFS volume, mole_purge_resolve_path_case used to
    # return ~/Workspace (bash's `pwd -P` reuses the cd argument's casing
    # instead of querying the filesystem), so the string dedup failed and
    # the project appeared twice in `mo purge` output.
    mkdir -p "$HOME/workspace/myproject"
    touch "$HOME/workspace/myproject/package.json"

    run env HOME="$HOME" /bin/bash -c "
        source '$PROJECT_ROOT/lib/clean/project.sh'
        discover_project_dirs
    "

    [ "$status" -eq 0 ]

    # Only run the count assertion where ~/Workspace folds onto
    # ~/workspace. On a case-sensitive FS ~/Workspace genuinely does not
    # exist and is correctly absent, so there is nothing to dedup.
    if [[ -d "$HOME/Workspace" && "$(cd "$HOME/Workspace" && /bin/pwd -P)" == "$(cd "$HOME/workspace" && /bin/pwd -P)" ]]; then
        local workspace_count
        workspace_count=$(printf '%s\n' "$output" | grep -c -iE "${HOME//\//\\/}/[Ww]orkspace$" || true)
        [ "$workspace_count" -eq 1 ]
    fi
}

@test "mole_resolve_path_case_only takes only letter case from the disk" {
    local fixture_home
    # Upper case in the name, so the HOME-spelling check below always tests something.
    fixture_home="$(cd "$BATS_TEST_TMPDIR" && pwd -P)/Case-Only"
    mkdir -p "$fixture_home/code" "$fixture_home/work/projects"
    ln -s "$fixture_home/work/projects" "$fixture_home/Dev"
    if [[ ! -d "$fixture_home/Code" ]]; then
        skip "volume is case-sensitive"
    fi
    local folded_home
    folded_home=$(printf '%s' "$fixture_home" | LC_ALL=C tr '[:upper:]' '[:lower:]')

    run env HOME="$fixture_home" FOLDED_HOME="$folded_home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/clean/purge_shared.sh"
# Letter case comes from the disk.
[[ "$(mole_resolve_path_case_only "$HOME/Code")" == "$HOME/code" ]] || exit 11
# A link keeps the spelling it was reached by, not its target.
[[ "$(mole_resolve_path_case_only "$HOME/dev")" == "$HOME/dev" ]] || exit 12
# A path that does not exist comes back unchanged.
[[ "$(mole_resolve_path_case_only "$HOME/Missing")" == "$HOME/Missing" ]] || exit 13
# The caller's spelling of HOME is kept, only the part below it is fixed.
HOME="$FOLDED_HOME"
[[ "$(mole_resolve_path_case_only "$HOME/Code")" == "$HOME/code" ]] || exit 14
EOF
    [ "$status" -eq 0 ] || { echo "status $status: $output"; return 1; }
}

@test "incomplete discovery keeps completed roots without saving a partial scope" {
    mkdir -p "$HOME/discovery"
    run env HOME="$HOME/discovery" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/clean/project.sh"
mkdir -p "$HOME/Alpha/app" "$HOME/Slow/app"
touch "$HOME/Alpha/app/package.json"
run_with_timeout() {
    shift
    case "$2" in
        */Slow) return 124 ;;
        *) "$@" ;;
    esac
}
load_purge_config
[[ $PURGE_DISCOVERY_STATUS -eq 124 ]] || exit 1
[[ "${PURGE_SEARCH_PATHS[*]}" == *"$HOME/Alpha"* ]] || exit 1
[[ ! -e "$PURGE_CONFIG_FILE" ]]
EOF
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"discovery was incomplete"* ]] || return 1
}

@test "discover_project_cache_roots fails closed on unreadable or broken purge_paths instead of scanning HOME" {
    mkdir -p "$HOME/Projects/app" "$HOME/.config/mole"
    touch "$HOME/Projects/app/package.json"
    local config_file="$HOME/.config/mole/purge_paths"

    # Case 1: broken symlink at purge_paths must return 0 roots, not HOME/Projects
    ln -s "$HOME/does-not-exist" "$config_file"
    run env HOME="$HOME" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/caches.sh'
        discover_project_cache_roots
    "
    rm -f "$config_file"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ -z "$output" ]] || { echo "expected empty output, got: $output"; return 1; }

    # Case 2: mode-000 purge_paths must also return 0 roots
    printf '%s\n' "$HOME/Projects" > "$config_file"
    chmod 000 "$config_file"
    if [[ -r "$config_file" ]]; then
        chmod 600 "$config_file"
        skip "requires a user that cannot read mode-000 files"
    fi
    run env HOME="$HOME" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/caches.sh'
        discover_project_cache_roots
    "
    chmod 600 "$config_file"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ -z "$output" ]] || { echo "expected empty output, got: $output"; return 1; }
}

@test "discover_project_cache_roots skips home-root sync folders and links into them" {
    local home="$BATS_TEST_TMPDIR/sync-home"
    local name
    for name in Dropbox OneDrive "Google Drive" "坚果云" work; do
        mkdir -p "$home/$name/app"
        touch "$home/$name/app/package.json"
    done
    ln -s "$home/Dropbox" "$home/linked"

    run env HOME="$home" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/caches.sh'
        discover_project_cache_roots
    "
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"$home/work"* ]] || { echo "ordinary project folder missing: $output"; return 1; }
    for name in Dropbox OneDrive "Google Drive" "坚果云" linked; do
        [[ "$output" != *"$home/$name"* ]] || { echo "sync folder admitted: $name in $output"; return 1; }
    done
}

@test "default purge and project-cache discovery exclude CloudStorage, Mobile Documents, and symlinks into them" {
    local home="$BATS_TEST_TMPDIR/cloud-default-home"
    mkdir -p \
        "$home/Projects/local-app/node_modules" \
        "$home/Library/CloudStorage/GoogleDrive-user/My Drive/cloud-app/node_modules" \
        "$home/Library/Mobile Documents/com~apple~CloudDocs/icloud-app/node_modules"
    touch \
        "$home/Projects/local-app/package.json" \
        "$home/Library/CloudStorage/GoogleDrive-user/My Drive/cloud-app/package.json" \
        "$home/Library/Mobile Documents/com~apple~CloudDocs/icloud-app/package.json"
    ln -s "$home/Library/CloudStorage/GoogleDrive-user/My Drive" "$home/drive-shortcut"
    ln -s "$home/Library/Mobile Documents/com~apple~CloudDocs" "$home/icloud-shortcut"

    run env HOME="$home" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/project.sh'
        discover_project_dirs
    "
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"$home/Projects"* ]] || { echo "expected local Projects root: $output"; return 1; }
    [[ "$output" != *"CloudStorage"* ]] || { echo "CloudStorage admitted in purge discovery: $output"; return 1; }
    [[ "$output" != *"Mobile Documents"* ]] || { echo "Mobile Documents admitted in purge discovery: $output"; return 1; }
    [[ "$output" != *"drive-shortcut"* ]] || { echo "CloudStorage symlink admitted in purge discovery: $output"; return 1; }
    [[ "$output" != *"icloud-shortcut"* ]] || { echo "iCloud symlink admitted in purge discovery: $output"; return 1; }

    run env HOME="$home" MOLE_TEST_MODE=1 MOLE_TEST_NO_AUTH=1 /bin/bash --noprofile --norc -c "
        source '$PROJECT_ROOT/lib/core/common.sh'
        source '$PROJECT_ROOT/lib/clean/caches.sh'
        discover_project_cache_roots
    "
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"$home/Projects"* ]] || { echo "expected local Projects root: $output"; return 1; }
    [[ "$output" != *"CloudStorage"* ]] || { echo "CloudStorage admitted in cache discovery: $output"; return 1; }
    [[ "$output" != *"Mobile Documents"* ]] || { echo "Mobile Documents admitted in cache discovery: $output"; return 1; }
    [[ "$output" != *"drive-shortcut"* ]] || { echo "CloudStorage symlink admitted in cache discovery: $output"; return 1; }
    [[ "$output" != *"icloud-shortcut"* ]] || { echo "iCloud symlink admitted in cache discovery: $output"; return 1; }
}

@test "default project roots skip a link into cloud storage unless explicitly configured" {
    local home
    home=$(mktemp -d "$(cd "$BATS_TEST_TMPDIR" && pwd -P)/cloud-link.XXXXXX")
    run env HOME="$home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
cloud="$HOME/Library/CloudStorage/Provider"
mkdir -p "$cloud/dist" "$HOME/Code/dist"
touch "$cloud/package.json" "$HOME/Code/package.json"
ln -s "$cloud" "$HOME/Projects"
source "$PROJECT_ROOT/lib/clean/project.sh"
source "$PROJECT_ROOT/lib/clean/caches.sh"
source "$PROJECT_ROOT/lib/clean/hints.sh"

# First run persists discovered roots. An empty config uses the defaults directly.
grep '^~/' "$PURGE_CONFIG_FILE"
printf '# use defaults\n' > "$PURGE_CONFIG_FILE"
load_purge_config
for root in "${PURGE_SEARCH_PATHS[@]}"; do
    [[ ! -d "$root" ]] || printf 'purge=%s\n' "${root##*/}"
done
discover_project_cache_roots | while IFS= read -r root; do printf 'cache=%s\n' "${root##*/}"; done
probe_project_artifact_hints
printf 'hints=%s\n' "${PROJECT_ARTIFACT_HINT_EXAMPLES[*]}"

printf '%s\n' '~/Projects' > "$PURGE_CONFIG_FILE"
load_purge_config
[[ "${PURGE_SEARCH_PATHS[*]}" == "$cloud" ]] || exit 1
EOF
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'~/Code\npurge=Code\ncache=Code\nhints=~/Code/dist' ]] || { echo "$output"; return 1; }
}
