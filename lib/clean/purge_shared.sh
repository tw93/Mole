#!/bin/bash
# Shared purge configuration and helpers (side-effect free).

set -euo pipefail

if [[ -n "${MOLE_PURGE_SHARED_LOADED:-}" ]]; then
    return 0
fi
readonly MOLE_PURGE_SHARED_LOADED=1

MOLE_PURGE_PHYSICAL_HOME="$HOME"
if [[ -d "$HOME" ]]; then
    MOLE_PURGE_PHYSICAL_HOME=$(cd "$HOME" 2> /dev/null && pwd -P) || MOLE_PURGE_PHYSICAL_HOME="$HOME"
fi
readonly MOLE_PURGE_PHYSICAL_HOME

# Canonical purge targets (heavy project build artifacts).
readonly MOLE_PURGE_TARGETS=(
    "node_modules"
    "target"            # Rust, Maven
    "build"             # Gradle, various
    "dist"              # JS builds
    "venv"              # Python
    ".venv"             # Python
    ".pytest_cache"     # Python (pytest)
    ".mypy_cache"       # Python (mypy)
    ".tox"              # Python (tox virtualenvs)
    ".nox"              # Python (nox virtualenvs)
    ".ruff_cache"       # Python (ruff)
    ".gradle"           # Gradle local
    ".terragrunt-cache" # Terragrunt downloaded modules/providers
    "__pycache__"       # Python
    ".next"             # Next.js
    ".nuxt"             # Nuxt.js
    ".output"           # Nuxt.js
    "vendor"            # PHP Composer
    "bin"               # .NET build output (guarded; see is_protected_purge_artifact)
    "obj"               # C# / Unity
    ".turbo"            # Turborepo cache
    ".parcel-cache"     # Parcel bundler
    ".dart_tool"        # Flutter/Dart build cache
    ".zig-cache"        # Zig
    "zig-out"           # Zig
    ".angular"          # Angular
    ".svelte-kit"       # SvelteKit
    ".astro"            # Astro
    "coverage"          # Code coverage reports
    "DerivedData"       # Xcode
    "Pods"              # CocoaPods
    ".cxx"              # React Native Android NDK build cache
    ".expo"             # Expo
    ".build"            # Swift Package Manager
)

# A first run can save a real directory which becomes a link on a later
# run. In particular, Superset may migrate ~/.superset to ~/.paradev.
mole_purge_agent_root_redirected() {
    local path="${1%/}" relative
    [[ "$path" == "$HOME"/.*/* ]] || return 1
    relative=${path#"$HOME/"}
    if declare -F mole_ascii_lowercase > /dev/null; then
        mole_ascii_lowercase relative "$relative"
    fi
    case "$relative" in
        .cursor/worktrees | .paradev/worktrees | .superset/worktrees)
            [[ -L "${path%/*}" || -L "$path" ]]
            ;;
        .local/share/opencode/worktree)
            [[ -L "$HOME/.local" || -L "$HOME/.local/share" || -L "${path%/*}" || -L "$path" ]]
            ;;
        *) return 1 ;;
    esac
}

# Use the same fixed directories for purge, project caches and Large files.
MOLE_AGENT_WORKTREE_ROOTS=("$HOME/.codex/worktrees" "$HOME/.t3/worktrees")
for _mole_root in "$HOME/.cursor/worktrees" "$HOME/.paradev/worktrees" "$HOME/.superset/worktrees" "$HOME/.local/share/opencode/worktree"; do
    if ! mole_purge_agent_root_redirected "$_mole_root" && [[ -d "$_mole_root" ]]; then
        MOLE_AGENT_WORKTREE_ROOTS+=("$_mole_root")
    fi
done
unset _mole_root
readonly MOLE_AGENT_WORKTREE_ROOTS

readonly MOLE_PURGE_DEFAULT_SEARCH_PATHS=(
    "$HOME/www"
    "$HOME/dev"
    "$HOME/Projects"
    "$HOME/GitHub"
    "$HOME/Code"
    "$HOME/Workspace"
    "$HOME/Repos"
    "$HOME/Development"
    "$HOME/Developer"
    # File Provider roots (~/Library/CloudStorage) and iCloud Drive stay out of
    # default discovery: provider trees materialize directory inodes while
    # keeping inner files such as .git/index dataless, so automatic walks stall
    # hydrating cloud metadata and risk cross-device cleanup. Users who want a
    # cloud project scanned can still list it in ~/.config/mole/purge_paths,
    # where [cloud] guards remain active.
    # AI agent worktree containers. These sit under dot directories, which
    # discover_project_dirs cannot reach: it globs "$HOME"/*/ and
    # is_project_container rejects any basename starting with a dot. Listing
    # the exact containers keeps the checkouts inside them in scope for
    # rebuildable-artifact cleanup without widening discovery to dot
    # directories in general. The worktrees themselves are never removed.
    "$HOME/.claude/worktrees"
    "${MOLE_AGENT_WORKTREE_ROOTS[@]}"
)

readonly MOLE_PURGE_MONOREPO_INDICATORS=(
    "lerna.json"
    "pnpm-workspace.yaml"
    "nx.json"
    "rush.json"
    # A repository or worktree is the project-wide ownership boundary even
    # when nested packages have their own manifests. Keep .git in the project
    # indicators too because container discovery consumes that list directly.
    ".git"
)

readonly MOLE_PURGE_PROJECT_INDICATORS=(
    "package.json"
    "Cargo.toml"
    "go.mod"
    "pyproject.toml"
    "requirements.txt"
    "pom.xml"
    "build.gradle"
    "terragrunt.hcl"
    "Gemfile"
    "composer.json"
    "pubspec.yaml"
    "Package.swift" # Swift Package Manager
    "Makefile"
    "build.zig"
    "build.zig.zon"
    ".git"
)

readonly MOLE_CACHEDIR_TAG_NAME="CACHEDIR.TAG"
readonly MOLE_CACHEDIR_TAG_SIGNATURE="Signature: 8a477f597d28d172789f06886806bc55"

# Rebuildable compiler and index output directories inside a SwiftPM scratch
# root (.build or --scratch-path). Package checkouts, bare repositories,
# binary-target artifacts, and workspace-state.json are excluded so cleanup
# never deletes nested dependency repositories or requires a network restore.
readonly MOLE_SWIFTPM_BUILD_OUTPUT_DIRS=(
    "out"
    "index-build"
    "arm64-apple-macosx"
    "x86_64-apple-macosx"
    "aarch64-unknown-linux-gnu"
    "x86_64-unknown-linux-gnu"
)

# Normalize an integer or fractional timeout into the whole-second budget used
# by SECONDS. Shared by clean's project-cache scan and purge's size pool so both
# keep fractional overrides without duplicating deadline arithmetic.
mole_purge_timeout_budget_seconds() {
    local fallback_seconds="${2:-30}"
    [[ "$fallback_seconds" =~ ^[1-9][0-9]*$ ]] || fallback_seconds=30
    local timeout_seconds="${1:-$fallback_seconds}"
    if [[ ! "$timeout_seconds" =~ ^[0-9]+(\.[0-9]+)?$ || "$timeout_seconds" =~ ^0+(\.0+)?$ ]]; then
        timeout_seconds="$fallback_seconds"
    fi

    local timeout_whole="${timeout_seconds%%.*}"
    local timeout_budget=$((10#$timeout_whole))
    if [[ "$timeout_seconds" == *.* && "${timeout_seconds#*.}" =~ [1-9] ]]; then
        timeout_budget=$((timeout_budget + 1))
    fi
    [[ $timeout_budget -ge 2 ]] || timeout_budget=2
    printf '%s\n' "$timeout_budget"
}

# High-noise targets intentionally excluded from quick hint scans in mo clean.
readonly MOLE_PURGE_QUICK_HINT_EXCLUDED_TARGETS=(
    "bin"
    "vendor"
)

mole_purge_is_cloud_synced_path() {
    local path="${1:-}"
    [[ -n "$path" ]] || return 1

    case "$path" in
        "$HOME/Library/CloudStorage" | "$HOME/Library/CloudStorage/"* | "$HOME/Library/Mobile Documents" | "$HOME/Library/Mobile Documents/"* | \
            "$MOLE_PURGE_PHYSICAL_HOME/Library/CloudStorage" | "$MOLE_PURGE_PHYSICAL_HOME/Library/CloudStorage/"* | "$MOLE_PURGE_PHYSICAL_HOME/Library/Mobile Documents" | "$MOLE_PURGE_PHYSICAL_HOME/Library/Mobile Documents/"*)
            return 0
            ;;
    esac

    return 1
}

mole_purge_is_project_root() {
    local dir="$1"
    local indicator

    for indicator in "${MOLE_PURGE_MONOREPO_INDICATORS[@]}"; do
        if [[ -e "$dir/$indicator" ]]; then
            return 0
        fi
    done

    for indicator in "${MOLE_PURGE_PROJECT_INDICATORS[@]}"; do
        if [[ -e "$dir/$indicator" ]]; then
            return 0
        fi
    done

    return 1
}

# The repository that owns a physical path: the nearest ancestor holding .git
# (a directory, or a file for linked worktrees and submodules). Sets
# MOLE_GIT_REPO_ROOT without a subshell, for callers that ask per candidate.
mole_find_git_repo_root() {
    local ancestor="${1%/}"
    MOLE_GIT_REPO_ROOT=""
    while [[ "$ancestor" != "/" && -n "$ancestor" ]]; do
        if [[ -e "$ancestor/.git" || -L "$ancestor/.git" ]]; then
            MOLE_GIT_REPO_ROOT="$ancestor"
            return 0
        fi
        ancestor="${ancestor%/*}"
    done
    return 1
}

mole_git_repo_root() {
    mole_find_git_repo_root "$1" || return 1
    printf '%s\n' "$MOLE_GIT_REPO_ROOT"
}

# The developer directory xcode-select names, kept in
# MOLE_GIT_SELECTED_DEVELOPER_DIR without a subshell, so a shell and the
# subshells it starts afterwards ask once instead of once per Git probe.
# Only an answer is kept; a timeout or failure is asked again next time.
# Nothing is asked when Git is not Apple's shim or DEVELOPER_DIR already names
# the tools. A caller that runs probes in subshells calls this first, so they
# all reuse one answer. Returns 0, 2 when xcode-select failed, 124 at the
# deadline, or a signal status.
MOLE_GIT_SELECTED_DEVELOPER_DIR=""
mole_git_selected_developer_dir() {
    local deadline="${1:-}" probe_timeout="" git_bin="" answer="" probe_rc=0
    [[ -z "$MOLE_GIT_SELECTED_DEVELOPER_DIR" && -z "${DEVELOPER_DIR:-}" ]] || return 0
    git_bin=$(command -v git) || return 0
    [[ "$git_bin" == /usr/bin/git || "$git_bin" -ef /usr/bin/git ]] || return 0
    probe_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_HINT_SCAN_SEC" "$deadline") || return 124
    answer=$(run_with_timeout "$probe_timeout" /usr/bin/xcode-select -p 2> /dev/null) || probe_rc=$?
    [[ $probe_rc -le 128 ]] || return "$probe_rc"
    [[ $probe_rc -eq 0 ]] || return 2
    MOLE_GIT_SELECTED_DEVELOPER_DIR="$answer"
}

# Run a bounded `git ls-files` in a repository from directory $3. Inherited Git
# routing and pathspec switches are ignored so the repository's own index
# answers and fsmonitor hooks never run. Callers name a path with
# mole_git_path_spec; a bare name would be read as a glob. Returns git's or the
# timeout's status.
mole_git_ls_files() {
    local repo="$1"
    local deadline="$2"
    local dir="$3"
    shift 3
    local probe_timeout=""
    probe_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_HINT_SCAN_SEC" "$deadline") || return 124
    local git_bin developer_dir
    git_bin=$(command -v git) || return 2
    if [[ "$git_bin" == /usr/bin/git || "$git_bin" -ef /usr/bin/git ]]; then
        # The Apple shim opens the CLT installer when tools are absent. Resolve
        # the real binary without invoking either git or xcrun first.
        developer_dir="${DEVELOPER_DIR:-}"
        if [[ -z "$developer_dir" ]]; then
            mole_git_selected_developer_dir "$deadline" || return $?
            developer_dir="$MOLE_GIT_SELECTED_DEVELOPER_DIR"
        fi
        [[ "$developer_dir" != *.app ]] || developer_dir="$developer_dir/Contents/Developer"
        git_bin="$developer_dir/usr/bin/git"
        [[ "$developer_dir" == /* && -x "$git_bin" && ! -L "$git_bin" ]] || return 2
        probe_timeout=$(_mole_timeout_with_deadline "$MOLE_TIMEOUT_HINT_SCAN_SEC" "$deadline") || return 124
    fi
    run_with_timeout "$probe_timeout" \
        env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
        -u GIT_LITERAL_PATHSPECS -u GIT_GLOB_PATHSPECS -u GIT_NOGLOB_PATHSPECS -u GIT_ICASE_PATHSPECS \
        GIT_OPTIONAL_LOCKS=0 \
        "$git_bin" -c core.fsmonitor=false --git-dir="$repo/.git" --work-tree="$repo" -C "$dir" ls-files "$@" 2> /dev/null
}

# The pathspec for a physical path inside repository $1, set in
# MOLE_GIT_PATH_SPEC without a subshell: the whole path from the work tree top,
# literal so glob characters in a folder name match nothing else, and
# case-blind. The default macOS volume keeps whichever spelling a folder was
# created or renamed with while the index keeps the one Git first saw, so a
# spelling taken from the disk can miss tracked files; matching without case
# can only keep more, never less.
mole_git_path_spec() {
    local repo="$1"
    local path="$2"
    local rel=""
    [[ "$path" == "$repo" ]] || rel="${path#"$repo"/}"
    MOLE_GIT_PATH_SPEC=":(top,literal,icase)$rel"
}

# Whether Git tracks files below a directory, asked of the repository that owns
# it. Names do not prove a directory is disposable: build/ can hold tracked
# source and a cache-named folder a committed fixture. Returns 0 when Git tracks
# files there, 1 when no repository owns the path or it tracks nothing there,
# and 2 when the probe timed out or failed. Signal statuses propagate.
mole_path_has_git_tracked_files() {
    local path="${1%/}"
    local deadline="${2:-}"
    local evidence="" repo=""
    [[ -d "$path" ]] || return 1
    # A configured root can cross a symlink before reaching the candidate.
    # Git ancestry must follow the actual repository, not the alias spelling.
    path=$(cd "$path" 2> /dev/null && /bin/pwd -P) || return 2
    repo=$(mole_git_repo_root "$path") || return 1
    local probe_rc=0
    mole_git_path_spec "$repo" "$path"
    # Out here, not in the subshell below, so later probes reuse the answer.
    mole_git_selected_developer_dir "$deadline" || probe_rc=$?
    [[ $probe_rc -le 128 ]] || return "$probe_rc"
    [[ $probe_rc -eq 0 ]] || return 2
    evidence=$(mole_git_ls_files "$repo" "$deadline" "$repo" -- "$MOLE_GIT_PATH_SPEC") || probe_rc=$?
    [[ $probe_rc -le 128 ]] || return "$probe_rc"
    [[ $probe_rc -eq 0 ]] || return 2
    [[ -n "$evidence" ]] && return 0
    return 1
}

mole_dir_has_cachedir_tag() {
    local dir="$1"
    local tag="$dir/$MOLE_CACHEDIR_TAG_NAME"
    [[ -f "$tag" && ! -L "$tag" ]] || return 1

    local signature
    signature=$(LC_ALL=C dd bs=${#MOLE_CACHEDIR_TAG_SIGNATURE} count=1 < "$tag" 2> /dev/null || true)
    [[ "$signature" == "$MOLE_CACHEDIR_TAG_SIGNATURE" ]]
}

# A cache directory tag says "leave this out of backups", not "this can be
# rebuilt": restic, borg and Kopia users tag a Downloads or VM folder with it.
# So the tag proves build output only under a purge target name, or when the
# tool that wrote it says so (Cargo for a custom target directory, SwiftPM for
# a --scratch-path), as Mole Mac and Mole for Windows read it (2026-11-28).
mole_cachedir_tag_proves_build_output() {
    local dir="${1%/}"
    local base="${dir##*/}"
    local target
    mole_dir_has_cachedir_tag "$dir" || return 1
    for target in "${MOLE_PURGE_TARGETS[@]}"; do
        [[ "$base" != "$target" ]] || return 0
    done
    # The writers put their name in the comment under the signature; a bounded
    # read keeps a huge tag file from holding the scan.
    LC_ALL=C /usr/bin/head -c 1024 "$dir/$MOLE_CACHEDIR_TAG_NAME" 2> /dev/null |
        LC_ALL=C /usr/bin/grep -e 'created by cargo' -e 'Swift Package Manager' > /dev/null
}

mole_purge_quick_hint_target_names() {
    local target
    local excluded
    local is_excluded

    for target in "${MOLE_PURGE_TARGETS[@]}"; do
        is_excluded=false
        for excluded in "${MOLE_PURGE_QUICK_HINT_EXCLUDED_TARGETS[@]}"; do
            if [[ "$target" == "$excluded" ]]; then
                is_excluded=true
                break
            fi
        done
        [[ "$is_excluded" == "true" ]] && continue
        printf '%s\n' "$target"
    done
}

# Resolve a directory path to its canonical filesystem casing.
# On case-insensitive macOS (APFS), ~/Code and ~/code point to the same
# directory but with different display names.  This function returns the
# real (on-disk) path so that string comparisons work correctly for dedup.
#
# Uses the external /bin/pwd rather than the bash builtin: bash's `pwd -P`
# resolves symlink chains in $PWD but reuses the casing of the `cd`
# argument instead of querying the filesystem, so on case-insensitive APFS
# it returns ~/Workspace even when the on-disk directory is ~/workspace.
# That breaks the string dedup in discover_project_dirs and a project
# appears twice (#1416). /bin/pwd calls getcwd(3), which returns the real
# on-disk name.
mole_purge_resolve_path_case() {
    local path="$1"
    if [[ -d "$path" ]]; then
        (cd "$path" 2> /dev/null && /bin/pwd -P) || printf '%s\n' "$path"
    else
        printf '%s\n' "$path"
    fi
}

# The on-disk letter case of a path, and nothing else. The default roots are
# Mole's own spelling (~/Code, ~/dev), and an on-disk ~/code answers to ~/Code
# on case-insensitive APFS, so cleaned paths and the operations log named a
# folder the disk does not have. The physical path is used only when it differs
# from the given one in ASCII letter case alone: a root reached through a link
# keeps the spelling it was reached by rather than becoming the link target
# (on a case-sensitive volume, a link to a sibling spelled in another case does
# resolve to it). The caller's spelling of HOME is kept, so checks against
# "$HOME/" still hold.
mole_resolve_path_case_only() {
    local path="$1" physical folded_path folded_physical
    physical=$(mole_purge_resolve_path_case "$path")
    mole_ascii_lowercase folded_path "$path"
    mole_ascii_lowercase folded_physical "$physical"
    if [[ "$folded_physical" != "$folded_path" ]]; then
        printf '%s\n' "$path"
        return 0
    fi
    # ASCII folding keeps the length, so the HOME prefix lines up character for
    # character.
    if [[ -n "${HOME:-}" && "$path" == "$HOME/"* ]]; then
        physical="$HOME${physical:${#HOME}}"
    fi
    printf '%s\n' "$physical"
}

# Whether BSD find knows the dataless file flag (macOS 10.15 and later). The
# answer is memoized per process. Report a timeout separately so a caller can
# keep a target when support is unknown, and propagate signals.
mole_find_knows_dataless() {
    if [[ -z "${_MOLE_FIND_KNOWS_DATALESS:-}" ]]; then
        local probe_rc=0
        run_with_timeout "$MOLE_TIMEOUT_QUICK_DETECT_SEC" "${FIND_BSD:-/usr/bin/find}" / \
            -maxdepth 0 -flags +dataless < /dev/null > /dev/null 2>&1 || probe_rc=$?
        mole_rc_signal "$probe_rc" && return "$probe_rc"
        if [[ $probe_rc -eq 0 ]]; then
            _MOLE_FIND_KNOWS_DATALESS=yes
        elif mole_rc_timeout "$probe_rc"; then
            _MOLE_FIND_KNOWS_DATALESS="timeout"
        else
            _MOLE_FIND_KNOWS_DATALESS=no
        fi
    fi
    [[ "$_MOLE_FIND_KNOWS_DATALESS" != timeout ]] || return 124
    [[ "$_MOLE_FIND_KNOWS_DATALESS" == yes ]]
}

mole_purge_read_paths_config() {
    local config_file="${1:-$HOME/.config/mole/purge_paths}"
    local path_mode="${2:-resolved}"
    [[ -f "$config_file" ]] || return 0

    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" =~ ^# ]] && continue
        line="${line/#\~/$HOME}"
        # The read-only hint checks the dataless flag before entering a root.
        # Preserve an excluded entry literally. Dropping the only configured
        # root would activate every default instead. Each reader skips it.
        if [[ "$path_mode" != literal ]] && ! mole_purge_agent_root_redirected "$line"; then
            line=$(mole_purge_resolve_path_case "$line")
        fi
        printf '%s\n' "$line"
    done < "$config_file"
}
