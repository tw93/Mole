#!/usr/bin/env bats

load helpers

purge_run() {
    run bash -c 'SCRIPT_DIR="$MOLE_TEST_REPO"; source "$MOLE_TEST_REPO/bin/purge.sh"
'"$1"
}

# A node project whose node_modules npm can put back: package.json, a
# lockfile, npm's own install record, all older than a week.
make_node_project() {
    local p="$1"
    mkdir -p "$p/node_modules/left-pad"
    echo '{}' > "$p/package.json"
    echo '{}' > "$p/package-lock.json"
    echo '{}' > "$p/node_modules/.package-lock.json"
    head -c 65536 /dev/zero > "$p/node_modules/left-pad/index.js"
    age "$p"
}

age() { find "$1" -exec touch -h -d '30 days ago' {} +; }

@test "a folder needs the project file of the tool that made it" {
    p="$HOME/www/app"
    make_node_project "$p"
    git -C "$p" init -q
    git -C "$HOME/www/cs" init -q 2> /dev/null || { mkdir -p "$HOME/www/cs"; git -C "$HOME/www/cs" init -q; }
    mkdir -p "$p/build" "$p/vendor" "$p/bin" "$p/.venv" "$HOME/www/notes/build" "$HOME/www/cs/bin/Debug" "$HOME/www/py/.venv"
    echo x > "$HOME/www/cs/app.csproj"
    echo x > "$HOME/www/py/requirements.txt"
    touch "$HOME/www/py/.venv/pyvenv.cfg"
    purge_run 'for d in app/node_modules app/build app/vendor app/bin app/.venv notes/build cs/bin py/.venv; do
        r=$(mole_purge_refusal "$HOME/www/$d"); echo "$d=$r"; done'
    [[ "$output" == *"app/node_modules=ok"* ]]
    [[ "$output" == *"app/build=ok"* ]]
    [[ "$output" == *"app/vendor=no project file beside it"* ]]
    [[ "$output" == *"app/bin=no project file beside it"* ]]
    [[ "$output" == *"app/.venv=no project file beside it"* ]]
    [[ "$output" == *"notes/build=no project file beside it"* ]]
    [[ "$output" == *"cs/bin=ok"* ]]
    [[ "$output" == *"py/.venv=ok"* ]]
}

@test "a .venv without pyvenv.cfg and a bin without Debug or Release are not build output" {
    mkdir -p "$HOME/www/py/.venv" "$HOME/www/cs/bin/scripts"
    echo x > "$HOME/www/py/pyproject.toml"
    echo x > "$HOME/www/cs/app.csproj"
    git -C "$HOME/www/cs" init -q
    purge_run 'echo "venv=$(mole_purge_refusal "$HOME/www/py/.venv")"; echo "bin=$(mole_purge_refusal "$HOME/www/cs/bin")"'
    [[ "$output" == *"venv=not build output"* ]]
    [[ "$output" == *"bin=not build output"* ]]
}

@test "unresolved Git markers cannot fall through to a parent repository" {
    local repo="$HOME/www/outer"
    mkdir -p "$repo"/{broken,normal}/target
    git -C "$repo" init -q
    touch "$repo"/{broken,normal}/Cargo.toml
    ln -s "$HOME/missing" "$repo/broken/.git"
    purge_run '
        for project in broken normal; do
            echo "$project=$(mole_purge_refusal "$HOME/www/outer/$project/target")"
        done
    '
    [ "$status" -eq 0 ]
    [ "$output" = $'broken=could not be checked in time\nnormal=ok' ]
}

@test "purge repository probes discard partial roots and keep scanning other projects" {
    local project stage
    for project in slow other; do
        mkdir -p "$HOME/www/$project/target"
        touch "$HOME/www/$project/Cargo.toml"
        git -C "$HOME/www/$project" init -q
    done
    export REAL_TIMEOUT
    REAL_TIMEOUT=$(command -v timeout)
    fake_command timeout '
        if [[ "$1" == 7 ]]; then
            case "$STAGE:$2:$3:$4:$5" in
                "git:git:-C:$HOME/www/slow:rev-parse" | "path:readlink:-e:--:$HOME/www/slow")
                    # The prefix alone is a valid repository, but the probe timed out.
                    echo "$HOME/www/slow"
                    exit 124
                    ;;
            esac
        fi
        exec "$REAL_TIMEOUT" "$@"'
    for stage in git path; do
        export STAGE="$stage"
        purge_run '
            MOLE_PURGE_PROBE_TIMEOUT=7
            for project in slow other; do
                echo "$project=$(mole_purge_refusal "$HOME/www/$project/target")"
            done
        '
        [ "$status" -eq 0 ]
        [ "$output" = $'slow=could not be checked in time\nother=ok' ] || { echo "$stage: $output"; return 1; }
    done
}

@test "authored content keeps a folder: a repository, keypairs, files git tracks" {
    for n in a b c; do mkdir -p "$HOME/www/$n/target/x"; echo x > "$HOME/www/$n/Cargo.toml"; done
    mkdir -p "$HOME/www/a/target/x/.git"
    echo '[]' > "$HOME/www/b/target/deploy-keypair.json"
    git -C "$HOME/www/c" init -q
    echo src > "$HOME/www/c/target/x/main.rs"
    git -C "$HOME/www/c" add -f target/x/main.rs
    mkdir -p "$HOME/www/d/target/debug"
    echo x > "$HOME/www/d/Cargo.toml"
    git -C "$HOME/www/d" init -q
    echo '/target' > "$HOME/www/d/.gitignore"
    # A worktree whose main repository moved: git cannot answer, so it is kept.
    mkdir -p "$HOME/www/e/build/out"
    echo '{}' > "$HOME/www/e/package.json"
    echo "gitdir: $TEST_ROOT/gone/.git/worktrees/e" > "$HOME/www/e/.git"
    purge_run 'for n in a b c d; do r=$(mole_purge_refusal "$HOME/www/$n/target"); echo "$n=$r"; done
        echo "e=$(mole_purge_refusal "$HOME/www/e/build")"'
    [[ "$output" == *"e=could not be checked in time"* ]]
    [[ "$output" == *"a=holds tracked or authored files"* ]]
    [[ "$output" == *"b=holds tracked or authored files"* ]]
    [[ "$output" == *"c=holds tracked or authored files"* ]]
    [[ "$output" == *"d=ok"* ]]
}

@test "node_modules stays without a lockfile record or when changed after install" {
    make_node_project "$HOME/www/ok"
    make_node_project "$HOME/www/nolock"
    rm "$HOME/www/nolock/package-lock.json"
    make_node_project "$HOME/www/patched"
    echo patched > "$HOME/www/patched/node_modules/left-pad/index.js"
    purge_run 'for n in ok nolock patched; do r=$(mole_purge_refusal "$HOME/www/$n/node_modules"); echo "$n=$r"; done'
    [[ "$output" == *"ok=ok"* ]]
    [[ "$output" == *"nolock=no lockfile record, or changed after install"* ]]
    [[ "$output" == *"patched=no lockfile record, or changed after install"* ]]
}

@test "purge git pathspec settings cannot hide tracked files or select a sibling" {
    local repo="$HOME/www/app"
    mkdir -p "$repo/pkg[1]/target" "$repo/pkg1/target"
    git -C "$repo" init -q
    touch "$repo/pkg[1]/target/source" "$repo/pkg1/target/cache"
    git -C "$repo" add -f -- ':(literal)pkg[1]/target/source'
    local mode
    for mode in GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS; do
        export "$mode=1"
        purge_run '
            for dir in "pkg[1]" pkg1; do
                rc=0
                mole_purge_has_authored "$HOME/www/app/$dir/target" || rc=$?
                echo "$dir=$rc"
            done
        '
        unset "$mode"
        [ "$status" -eq 0 ]
        [ "$output" = $'pkg[1]=0\npkg1=1' ] || { echo "$mode: $output"; return 1; }
    done
}

@test "node_modules ignores Finder metadata timestamps and protects tracked files (#2157)" {
    make_node_project "$HOME/www/app"
    touch "$HOME/www/app/node_modules/left-pad/.DS_Store"
    age "$HOME/www/app"
    git -C "$HOME/www/app" init -q
    purge_run '
        project="$HOME/www/app"
        artifact="$project/node_modules"
        metadata="$artifact/left-pad/.DS_Store"
        source_file="$artifact/left-pad/index.js"
        touch "$metadata"
        echo "finder-only=$(mole_purge_refusal "$artifact")"
        touch "$source_file"
        echo "package-edit=$(mole_purge_refusal "$artifact")"
        touch -d "31 days ago" "$source_file"
        git -C "$project" add -f node_modules/left-pad/.DS_Store
        echo "tracked=$(mole_purge_refusal "$artifact")"
    '
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'finder-only=ok\npackage-edit=no lockfile record, or changed after install\ntracked=holds tracked or authored files' ]] || { echo "$output"; return 1; }
}

@test "activity: one file changed this week makes the folder recent" {
    make_node_project "$HOME/www/old"
    make_node_project "$HOME/www/new"
    touch "$HOME/www/new/node_modules/left-pad/index.js"
    purge_run 'echo "old=$(mole_purge_activity "$HOME/www/old/node_modules")"; echo "new=$(mole_purge_activity "$HOME/www/new/node_modules")"'
    [[ "$output" == *"old=old"* ]]
    [[ "$output" == *"new=recent"* ]]
}

@test "activity ignores regular Finder metadata files and counts directory changes (#2157)" {
    make_node_project "$HOME/www/app"
    touch "$HOME/www/app/node_modules/left-pad/.DS_Store"
    mkdir "$HOME/www/app/node_modules/.DS_Store"
    age "$HOME/www/app/node_modules"
    purge_run '
        artifact="$HOME/www/app/node_modules"
        touch "$artifact/left-pad/.DS_Store"
        echo "finder-only=$(mole_purge_activity "$artifact")"
        touch "$artifact/.DS_Store"
        echo "directory=$(mole_purge_activity "$artifact")"
    '
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == $'finder-only=old\ndirectory=recent' ]] || { echo "$output"; return 1; }
}

@test "an activity timeout keeps node_modules with only recent Finder metadata (#2157)" {
    make_node_project "$HOME/www/app"
    local artifact="$HOME/www/app/node_modules"
    touch "$artifact/left-pad/.DS_Store"
    age "$artifact"
    touch "$artifact/left-pad/.DS_Store"
    mkdir -p "$HOME/proc/self"

    export REAL_TIMEOUT
    REAL_TIMEOUT=$(command -v timeout)
    fake_command timeout '
        if [[ "${TIME_OUT_ACTIVITY:-}" == yes && "$2" == find && "$3" == "$HOME/www/app/node_modules" ]]; then
            for arg in "$@"; do
                if [[ "$arg" == -mtime ]]; then
                    printf "activity timeout\n" >> "$HOME/probe.log"
                    exit 124
                fi
            done
        fi
        exec "$REAL_TIMEOUT" "$@"
    '

    purge_run '
        _MOLE_PROC_ROOT="$HOME/proc"
        mole_purge_proc_snapshot || exit 2
        P_PATH=("$HOME/www/app/node_modules")
        P_ROOT=("$HOME/www")
        P_STATE=("$(mole_purge_activity "${P_PATH[0]}")")
        echo "before=${P_STATE[0]}"
        recheck 0 || exit 2
        export TIME_OUT_ACTIVITY=yes
        echo "timed-out=$(mole_purge_activity "${P_PATH[0]}")"
        recheck 0
    '
    [ "$status" -eq 1 ] || {
        echo "$output"
        return 1
    }
    [[ "$output" == $'before=old\ntimed-out=unknown\nchanged since the scan' ]] || {
        echo "$output"
        return 1
    }
    [[ $(cat "$HOME/probe.log") == $'activity timeout\nactivity timeout' ]]
    [ -f "$artifact/left-pad/.DS_Store" ]
}

@test "a process working in the project marks it busy; Mole's own shells do not" {
    make_node_project "$HOME/www/busy"
    make_node_project "$HOME/www/idle"
    (cd "$HOME/www/busy" && exec sleep 30) &
    OWNER_PID=$!
    sleep 0.2
    mkdir -p "$HOME/www/mono/packages/web"
    echo '{}' > "$HOME/www/mono/package.json"
    make_node_project "$HOME/www/mono/packages/web"
    (cd "$HOME/www" && exec sleep 30) &
    SHELF_PID=$!
    (cd "$HOME/www/mono" && exec sleep 30) &
    MONO_PID=$!
    make_node_project "$HOME/www/py"
    (cd / && VIRTUAL_ENV="$HOME/www/py/.venv" exec sleep 30) &
    VENV_PID=$!
    sleep 0.2
    purge_run 'cd "$HOME/www/idle"; mole_purge_proc_snapshot
        for n in busy idle mono/packages/web py; do mole_purge_project_busy "$HOME/www/$n" "$HOME/www" && echo "$n=busy" || echo "$n=free"; done
        mole_purge_project_busy "$HOME/www/mono/packages/web" "$HOME/www/mono" && echo "mono-as-root=busy"
        MOLE_PURGE_PROC_OK=false; mole_purge_project_busy "$HOME/www/idle" "$HOME/www" && echo "noproc=busy"'
    kill "$MONO_PID" "$VENV_PID" "$SHELF_PID" 2> /dev/null || true
    [[ "$output" == *"mono-as-root=busy"* ]]
    [[ "$output" == *"busy=busy"* ]]
    [[ "$output" == *"idle=free"* ]]
    [[ "$output" == *"mono/packages/web=busy"* ]]
    [[ "$output" == *"py=busy"* ]]
    [[ "$output" == *"noproc=busy"* ]]
}

@test "a project bound into a container is in use, the home under another name too, a namespace's own copies hold nothing" {
    P="$TEST_ROOT/proc"
    mkdir -p "$P/self/ns" "$P/50/ns" "$P/51/ns" "$P/52/ns"
    ln -s 'mnt:[1]' "$P/self/ns/mnt"; ln -s 'mnt:[1]' "$P/50/ns/mnt"; ln -s 'mnt:[2]' "$P/51/ns/mnt"; ln -s 'mnt:[3]' "$P/52/ns/mnt"
    # The home sits on its own partition here, so the table's paths start at /u.
    printf '%s\n' "1 0 8:1 / / rw - ext4 a rw" "2 1 8:2 /u $HOME rw - ext4 b rw" > "$P/self/mountinfo"
    printf '%s\n' '3 0 0:50 / / rw - overlay o rw' '4 3 8:2 /u/my\040bot /app rw - ext4 b rw' '5 3 8:2 /u/group /g rw - ext4 b rw' \
        '6 3 8:1 /u/other /x rw - ext4 a rw' > "$P/51/mountinfo"
    printf '%s\n' '7 0 8:1 / / ro - ext4 a rw' "8 7 8:2 /u $HOME ro - ext4 b rw" "9 7 8:1 / /host ro - ext4 a rw" \
        "10 7 8:2 /u/other /var/lib/snapd/hostfs/u/other rw - ext4 b rw" > "$P/52/mountinfo"
    purge_run '_MOLE_PROC_ROOT="'"$P"'"; mole_purge_proc_snapshot || true; printf "bind=%s\n" "${MOLE_PURGE_BIND_PATHS[@]}"
        MOLE_PURGE_PROC_OK=true
        for n in "my bot" group/a other "my bot2"; do mole_purge_project_busy "$HOME/$n" "$HOME" && echo "$n=busy" || echo "$n=free"; done'
    [[ "$output" == *"bind=$HOME/my bot"* ]]
    [[ "$output" != *"bind=$HOME"$'\n'* ]]
    [[ "$output" == *"my bot=busy"*"group/a=busy"*"other=free"*"my bot2=free"* ]]
    printf '%s\n' '3 0 0:50 / / rw - overlay o rw' '4 3 8:2 /u /workspace rw - ext4 b rw' > "$P/51/mountinfo"
    purge_run '_MOLE_PROC_ROOT="'"$P"'"; mole_purge_bind_snapshot; MOLE_PURGE_PROC_OK=true
        mole_purge_project_busy "$HOME/other" "$HOME" && echo "other=busy"'
    [ "$output" = "other=busy" ]
    # A linked home that a container mounts under its own name is a copy too.
    ln -s "$HOME" "$TEST_ROOT/linked"
    printf '%s\n' '3 0 0:50 / / rw - overlay o rw' "4 3 8:2 /u $TEST_ROOT/linked rw - ext4 b rw" > "$P/51/mountinfo"
    purge_run '_MOLE_PROC_ROOT="'"$P"'"; HOME="'"$TEST_ROOT"'/linked"; mole_purge_bind_snapshot; echo "n=${#MOLE_PURGE_BIND_PATHS[@]}"'
    [ "$output" = "n=0" ]
}

@test "a path argument through a linked home still makes its project busy" {
    mkdir -p "$HOME/www/bot"
    ln -s "$HOME" "$TEST_ROOT/linked"
    bash -c 'sleep 30; :' bash "$TEST_ROOT/linked/www/bot/server.js" &
    SVC=$!
    sleep 0.2
    purge_run 'HOME="'"$TEST_ROOT"'/linked"; mole_purge_proc_snapshot
        mole_purge_project_busy "'"$HOME"'/www/bot" "'"$HOME"'/www" && echo busy || echo free'
    pkill -P "$SVC" 2> /dev/null || true
    kill "$SVC" 2> /dev/null || true
    [ "$output" = busy ]
}

@test "a server in the repository does not hold its agent worktrees, one in the worktree does" {
    repo="$HOME/www/bot"
    for w in old live; do make_node_project "$repo/.claude/worktrees/$w"; done
    echo '{"workspaces":["packages/*"]}' > "$repo/package.json"
    (cd "$repo" && exec sleep 30) &
    REPO_PID=$!
    (cd "$repo/.claude/worktrees/live" && exec sleep 30) &
    LIVE_PID=$!
    sleep 0.2
    purge_run 'mole_purge_proc_snapshot
        for n in .claude/worktrees/old .claude/worktrees/live packages/ui; do
            mole_purge_project_busy "$HOME/www/bot/$n" "$HOME/www" && echo "$n=busy" || echo "$n=free"
        done'
    kill "$REPO_PID" "$LIVE_PID" 2> /dev/null || true
    [ "$output" = $'.claude/worktrees/old=free\n.claude/worktrees/live=busy\npackages/ui=busy' ]
}

@test "a dev server in one workspace package keeps the other packages' node_modules" {
    mkdir -p "$HOME/www/ws/apps/docs" "$HOME/www/ws/packages/ui"
    echo 'packages: [apps/*, packages/*]' > "$HOME/www/ws/pnpm-workspace.yaml"
    make_node_project "$HOME/www/ws/packages/ui"
    make_node_project "$HOME/www/plain/a"
    mkdir -p "$HOME/www/plain/b"
    echo '{}' > "$HOME/www/plain/package.json"
    (cd "$HOME/www/ws/apps/docs" && exec sleep 30) &
    DOCS_PID=$!
    (cd "$HOME/www/plain/b" && exec sleep 30) &
    B_PID=$!
    sleep 0.2
    purge_run 'mole_purge_proc_snapshot
        mole_purge_project_busy "$HOME/www/ws/packages/ui" "$HOME/www" && echo ui=busy || echo ui=free
        mole_purge_project_busy "$HOME/www/plain/a" "$HOME/www" && echo a=busy || echo a=free'
    kill "$DOCS_PID" "$B_PID" 2> /dev/null || true
    [[ "$output" == *"ui=busy"* ]]
    [[ "$output" == *"a=free"* ]]
}

@test "roots: config paths with ~, never / or the home itself, nested roots folded, unreadable file refused" {
    mkdir -p "$HOME/www/inner" "$HOME/work" "$HOME/.config/mole"
    printf '%s\n' '# comment' '~/www' '~/www/inner' "$HOME/work" '/' '~' '~/missing' "$(dirname "$HOME")" > "$HOME/.config/mole/purge_paths"
    purge_run 'mole_purge_load_roots; printf "root=%s\n" "${MOLE_PURGE_ROOTS[@]}"; echo "config=$MOLE_PURGE_ROOTS_FROM_CONFIG"'
    [ "$status" -eq 0 ]
    [ "$(grep -c '^root=' <<< "$output")" -eq 2 ]
    [[ "$output" == *"root=$HOME/www"* ]]
    [[ "$output" == *"root=$HOME/work"* ]]
    [[ "$output" == *"config=true"* ]]
    chmod 000 "$HOME/.config/mole/purge_paths"
    purge_run 'rc=0; mole_purge_load_roots || rc=$?; echo "rc=$rc"'
    [[ "$output" == *"rc=2"* ]]
}

@test "roots: discovery finds project folders in home and skips media, GOPATH and dot folders" {
    mkdir -p "$HOME/stuff/app" "$HOME/go/pkg/mod/x" "$HOME/Music/band" "$HOME/.hidden/app"
    echo '{}' > "$HOME/stuff/app/package.json"
    echo x > "$HOME/go/pkg/mod/x/go.mod"
    echo '{}' > "$HOME/Music/band/package.json"
    echo '{}' > "$HOME/.hidden/app/package.json"
    purge_run 'mole_purge_load_roots; printf "root=%s\n" "${MOLE_PURGE_ROOTS[@]}"'
    [[ "$output" == *"root=$HOME/stuff"* ]]
    [[ "$output" != *"root=$HOME/go"* ]]
    [[ "$output" != *"root=$HOME/Music"* ]]
    [[ "$output" != *".hidden"* ]]
}

@test "walk: worktrees inside a repository's .claude and .codex are scanned, the rest of those folders is not" {
    mkdir -p "$HOME/www/app/.claude/worktrees/a/node_modules" "$HOME/www/app/.codex/worktrees/b/target" \
        "$HOME/www/app/.claude/skills/x/node_modules" "$HOME/www/app/.claude/plugins/target" "$HOME/www/app/.other/worktrees/c/target"
    purge_run 'mole_purge_walk "$HOME/www" | sort'
    [ "$status" -eq 0 ]
    [ "$output" = "$HOME/www/app/.claude/worktrees/a/node_modules"$'\n'"$HOME/www/app/.codex/worktrees/b/target" ]
    mkdir -p "$HOME/.claude/worktrees/w/target" "$HOME/.openclaw/workspace/bot/node_modules" "$HOME/.openclaw/other/target"
    purge_run 'mole_purge_load_roots; for r in "${MOLE_PURGE_ROOTS[@]}"; do mole_purge_walk "$r"; done'
    [[ "$output" == *"$HOME/.claude/worktrees/w/target"* ]]
    [[ "$output" == *"$HOME/.openclaw/workspace/bot/node_modules"* ]]
    [[ "$output" != *".openclaw/other"* ]]
}

@test "purge path records never split a project across lines" {
    mkdir -p "$HOME/www/"$'first\nsecond'"/target" "$HOME/www/normal app/target"
    purge_run 'mole_purge_walk "$HOME/www"'
    [ "$status" -eq 0 ]
    [ "$output" = "$HOME/www/normal app/target" ]
}

@test "purge path records never redirect a resolved root to a shorter sibling" {
    mkdir -p "$HOME/.config/mole" "$HOME/code" "$HOME/code"$'\n' "$HOME/other"
    ln -s "$HOME/code"$'\n' "$HOME/alias"
    printf '%s\n' "$HOME/alias" "$HOME/other" > "$HOME/.config/mole/purge_paths"
    purge_run 'mole_purge_load_roots; printf "%s\n" "${MOLE_PURGE_ROOTS[@]}"'
    [ "$status" -eq 0 ]
    [ "$output" = "$HOME/other" ]
}

@test "walk: stops at matched folders and skips dot folders that are not targets" {
    make_node_project "$HOME/www/app"
    mkdir -p "$HOME/www/app/node_modules/pkg/node_modules" "$HOME/www/app/.github/build" "$HOME/www/app/.next"
    purge_run 'mole_purge_walk "$HOME/www" | sort'
    [[ "$output" == *"$HOME/www/app/node_modules"* ]]
    [[ "$output" == *"$HOME/www/app/.next"* ]]
    [[ "$output" != *"pkg/node_modules"* ]]
    [[ "$output" != *".github"* ]]
}

@test "a hand-named folder outside a git repository is never offered" {
    mkdir -p "$HOME/tools/cli/dist" "$HOME/tools/cli/node_modules"
    echo '{}' > "$HOME/tools/cli/package.json"
    # Dotfiles kept as a repository at the home itself do not count.
    git -C "$HOME" init -q
    purge_run 'echo "dist=$(mole_purge_refusal "$HOME/tools/cli/dist")"'
    [[ "$output" == *"dist=not in a git repository"* ]]
}

@test "the removal sink checks identity, root, links and ownership again" {
    make_node_project "$HOME/www/app"
    root="$HOME/www"
    mkdir -p "$TEST_ROOT/elsewhere/app"
    make_node_project "$TEST_ROOT/elsewhere/app"
    ln -s "$TEST_ROOT/elsewhere" "$HOME/www/link"
    purge_run 'p="$HOME/www/app/node_modules"; id=$(mole_purge_identity "$p")
        mole_artifact_path_ok "$p" "$HOME/www" "1:1" && echo wrong-id=ok || echo wrong-id=refused
        mole_artifact_path_ok "$p" "$HOME/other" "$id" && echo wrong-root=ok || echo wrong-root=refused
        l="$HOME/www/link/app/node_modules"; lid=$(mole_purge_identity "$l")
        mole_artifact_path_ok "$l" "$HOME/www" "$lid" && echo link=ok || echo link=refused
        mole_artifact_path_ok "$p" "$HOME/www" "$id" && echo right=ok || echo right=refused'
    [[ "$output" == *"wrong-id=refused"* ]]
    [[ "$output" == *"wrong-root=refused"* ]]
    [[ "$output" == *"link=refused"* ]]
    [[ "$output" == *"right=ok"* ]]
    [ -d "$TEST_ROOT/elsewhere/app/node_modules" ]
}

@test "the removal sink refuses a folder holding a bind mount from the same filesystem" {
    make_node_project "$HOME/www/app"
    make_node_project "$HOME/www/other"
    mkdir -p "$HOME/www/app/node_modules/.cache/data"
    printf '41 1 259:2 / / rw - ext4 /dev/vda2 rw\n41 1 259:2 /victim %s rw - ext4 /dev/vda2 rw\n' \
        "$(readlink -f -- "$HOME/www/app/node_modules/.cache/data")" > "$TEST_ROOT/mountinfo"
    purge_run '_MOLE_MOUNTINFO="'"$TEST_ROOT"'/mountinfo"
        p="$HOME/www/app/node_modules"; id=$(mole_purge_identity "$p")
        mole_artifact_path_ok "$p" "$HOME/www" "$id" && echo bound=ok || echo bound=refused
        rc=0; mole_remove_artifact "$p" "$HOME/www" "$id" || rc=$?; echo "bound-rc=$rc"
        q="$HOME/www/other/node_modules"; qid=$(mole_purge_identity "$q")
        mole_artifact_path_ok "$q" "$HOME/www" "$qid" && echo plain=ok || echo plain=refused'
    [[ "$output" == *"bound=refused"* ]]
    [[ "$output" == *"bound-rc=1"* ]]
    [[ "$output" == *"plain=ok"* ]]
    [ -d "$HOME/www/app/node_modules/.cache/data" ]
}

@test "mo purge --paths names a default folder that exists and no listed folder covers" {
    mkdir -p "$HOME/work/client" "$HOME/dev" "$HOME/Projects/app" "$HOME/.config/mole"
    printf '%s\n' '~/work' '~/Projects' > "$HOME/.config/mole/purge_paths"
    purge_run 'show_paths < /dev/null'
    [ "$status" -eq 0 ]
    [[ "$output" == *"~/work"* ]]
    [[ "$output" == *"~/dev, not in your config"* ]]
    # A default the config lists, and one that does not exist, get no note.
    [[ "$output" != *"Projects, not in your config"* ]]
    [[ "$output" != *"~/www"* ]]
}

@test "mo purge --paths adds no note while the folders are found automatically" {
    mkdir -p "$HOME/dev"
    purge_run 'show_paths < /dev/null'
    [ "$status" -eq 0 ]
    [[ "$output" != *"not in your config"* ]]
}

@test "mo purge: outside a terminal it needs --yes or --dry-run" {
    make_node_project "$HOME/www/app"
    run bash "$REPO/mole" purge < /dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *"needs a terminal"* ]]
    [ -d "$HOME/www/app/node_modules" ]
}

@test "mo purge --dry-run lists what would go and keeps everything" {
    make_node_project "$HOME/www/old"
    make_node_project "$HOME/www/new"
    touch "$HOME/www/new/node_modules"
    run bash "$REPO/mole" purge --dry-run < /dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"~/www/old"*"node_modules"*"dry"* ]]
    [[ "$output" == *"~/www/new"*"changed this week, kept unless picked"* ]]
    [[ "$output" == *"Would free:"*"1 folder"* ]]
    [ -d "$HOME/www/old/node_modules" ]
    [ ! -s "$HOME/.local/state/mole/operations.log" ]
}

@test "a refusal probe that prints nothing keeps the folder" {
    make_node_project "$HOME/www/app"
    purge_run 'mole_purge_refusal() { return 0; }; P_PATH=("$HOME/www/app/node_modules"); P_ROOT=("$HOME/www"); P_STATE=(old)
        mole_purge_proc_snapshot; r=$(recheck 0) || echo "kept=$r"'
    [[ "$output" == *"kept=could not be checked"* ]]
}

@test "mo purge --yes removes old build output, keeps recent and busy projects, logs each" {
    make_node_project "$HOME/www/old"
    make_node_project "$HOME/www/new"
    make_node_project "$HOME/www/busy"
    touch "$HOME/www/new/node_modules/left-pad/index.js" "$HOME/www/new/node_modules/.package-lock.json"
    (cd "$HOME/www/busy" && exec sleep 30) &
    OWNER_PID=$!
    sleep 0.2
    run bash "$REPO/mole" purge --yes < /dev/null
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/www/old/node_modules" ]
    [ -f "$HOME/www/old/package.json" ]
    [ -d "$HOME/www/new/node_modules" ]
    [ -d "$HOME/www/busy/node_modules" ]
    [[ "$output" == *"Purge complete"* ]]
    grep -q "\[purge run=[0-9-]*\] REMOVED $HOME/www/old/node_modules (" "$HOME/.local/state/mole/operations.log"
    run bash "$REPO/mole" history --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"command": "purge"'*'"removed": 1'* ]]
}

@test "mo purge --yes: a folder that changed after the scan is kept" {
    make_node_project "$HOME/www/app"
    # A busy or incomplete process snapshot would short-circuit the age recheck.
    purge_run 'mole_purge_other_pids() { echo "$MOLE_PURGE_PIDS_DONE"; }
        DRY_RUN=false; ASSUME_YES=true; scan
        [[ "${P_STATE[0]}" == old ]] || exit 1
        touch "$HOME/www/app/node_modules/.package-lock.json" "$HOME/www/app/node_modules/left-pad/index.js"
        mole_purge_proc_snapshot; r=$(recheck 0) || echo "kept=$r"'
    [[ "$output" == *"kept=changed since the scan"* ]]
    [ -d "$HOME/www/app/node_modules" ]
}

@test "a process elsewhere holding one file of a project keeps the project busy" {
    mkdir -p "$HOME/www/held/dist" "$HOME/www/idle/dist" "$HOME/elsewhere"
    : > "$HOME/www/held/dist/server.log"
    (cd "$HOME/elsewhere" && exec 3< "$HOME/www/held/dist/server.log" && exec sleep 30) &
    local holder=$!
    sleep 0.2
    purge_run 'mole_purge_proc_snapshot
        for n in held idle; do mole_purge_project_busy "$HOME/www/$n" "$HOME/www" && echo "busy $n"; done; true'
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [ "$status" -eq 0 ]
    [[ "$output" == *"busy held"* ]]
    [[ "$output" != *"busy idle"* ]]
}

@test "a library mapped from a project keeps the project busy after its handle closed" {
    command -v python3 > /dev/null 2>&1 || skip "python3 not available"
    mkdir -p "$HOME/www/mapped/target" "$HOME/www/idle/target" "$HOME/elsewhere"
    head -c 4096 /dev/zero > "$HOME/www/mapped/target/libheld.so"
    # The executable sits outside the project, the path is in no argument and the
    # file handle is closed, so only the mapping shows it.
    # Python's own mmap keeps a duplicate descriptor, so this calls libc directly.
    (cd "$HOME/elsewhere" && HELD_LIBRARY="$HOME/www/mapped/target/libheld.so" exec python3 -c 'import ctypes,os,time
libc=ctypes.CDLL(None); libc.mmap.restype=ctypes.c_void_p
libc.mmap.argtypes=[ctypes.c_void_p,ctypes.c_size_t,ctypes.c_int,ctypes.c_int,ctypes.c_int,ctypes.c_long]
fd=os.open(os.environ["HELD_LIBRARY"],os.O_RDONLY); libc.mmap(None,4096,1,2,fd,0); os.close(fd); time.sleep(30)') &
    local holder=$!
    sleep 0.5
    grep -q libheld "/proc/$holder/maps"
    run bash -c "find /proc/$holder/fd -mindepth 1 -maxdepth 1 -type l -printf '%l\n' | grep libheld"
    [ "$status" -ne 0 ]
    purge_run 'mole_purge_proc_snapshot; echo "ok=$MOLE_PURGE_PROC_OK"
        for n in mapped idle; do mole_purge_project_busy "$HOME/www/$n" "$HOME/www" && echo "busy $n"; done; true'
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [[ "$output" == *"ok=true"* ]]
    [[ "$output" == *"busy mapped"* ]]
    [[ "$output" != *"busy idle"* ]]
}

@test "relative process arguments use each process cwd and keep sibling projects idle" {
    local proc="$HOME/proc"
    mkdir -p "$proc"/{self,11,12,13} "$HOME/www/tools" "$HOME/other"
    ln -s "$HOME/www" "$proc/11/cwd"
    ln -s "$HOME/www/tools" "$proc/12/cwd"
    printf '%s\0' node './app one/dist/start.js' '--config=lib//config.json' > "$proc/11/cmdline"
    printf '%s\0' python '../web/./main.py' 'https://example.org' > "$proc/12/cmdline"
    # No cwd available for pid 13. Never borrow the previous cwd.
    printf '%s\0' node '../idle/main.js' "$HOME/www/absolute/main.js" > "$proc/13/cmdline"
    purge_run '
        _MOLE_PROC_ROOT="$HOME/proc"
        mole_purge_other_pids() { printf "%s\n" 11 12 13 done; }
        mole_purge_proc_holders() { printf "%s\0" "$MOLE_PURGE_HOLDERS_DONE"; }
        mole_purge_proc_snapshot
        for project in "app one" lib web idle absolute app library; do
            if mole_purge_project_busy "$HOME/www/$project" "$HOME/www"; then
                echo "$project"
            fi
        done
    '
    [ "$status" -eq 0 ]
    [ "$output" = $'app one\nlib\nweb\nabsolute' ]
}

@test "a process that vanished does not lose what the others hold" {
    mkdir -p "$HOME/www/held/dist" "$HOME/elsewhere"
    : > "$HOME/www/held/dist/server.log"
    (cd "$HOME/elsewhere" && exec 3< "$HOME/www/held/dist/server.log" && exec sleep 30) &
    local holder=$!
    sleep 0.2
    purge_run 'mole_purge_other_pids() { printf "%s\n" 4194000 "'"$holder"'" done; }
        mole_purge_proc_snapshot; echo "rc=$? ok=$MOLE_PURGE_PROC_OK"
        mole_purge_project_busy "$HOME/www/held" "$HOME/www" && echo busy; true'
    kill "$holder" 2> /dev/null || true
    wait "$holder" 2> /dev/null || true
    [[ "$output" == *"rc=0 ok=true"* ]]
    [[ "$output" == *busy* ]]
}

@test "an unfinished holder scan fails the snapshot, so every project reads busy" {
    mkdir -p "$HOME/www/idle/dist"
    for tool in xargs timeout sort find cat; do
        printf '#!/bin/sh\nexit 127\n' > "$TEST_ROOT/bin/$tool"
        chmod +x "$TEST_ROOT/bin/$tool"
        purge_run 'set +e; mole_purge_proc_snapshot; echo "rc=$? ok=$MOLE_PURGE_PROC_OK"
            mole_purge_project_busy "$HOME/www/idle" "$HOME/www" && echo busy'
        [[ "$output" == *"rc=2 ok=false"* ]] || { echo "$tool: $output"; return 1; }
        [[ "$output" == *busy* ]]
        rm -f "$TEST_ROOT/bin/$tool"
    done
}

@test "status fields come from one read: Uid and PPid, a missing line, an unreadable file" {
    local proc="$TEST_ROOT/proc"
    mkdir -p "$proc/7" "$proc/8"
    printf 'Name:\tbash\nUmask:\t0022\nState:\tS (sleeping)\nPPid:\t4242\nUid:\t1000\t1001\t1002\t1003\n' > "$proc/7/status"
    printf 'Name:\tsecret\nUid:\t1000\t1000\n' > "$proc/8/status"
    chmod 000 "$proc/8/status"
    purge_run 'set +e
        u=""; mole_proc_status_field "'"$proc"'/7" Uid u; echo "uid=$? [$u]"
        p=""; mole_proc_status_field "'"$proc"'/7" PPid p; echo "ppid=$? [$p]"
        g=""; mole_proc_status_field "'"$proc"'/7" Groups g; echo "missing=$?"
        r=""; mole_proc_status_field "'"$proc"'/8" Uid r; echo "unreadable=$?"'
    chmod 644 "$proc/8/status"
    [[ "$output" == *"uid=0 [1000]"* ]]
    [[ "$output" == *"ppid=0 [4242]"* ]]
    [[ "$output" == *"missing=1"* ]]
    [[ "$output" == *"unreadable=1"* ]]
}

@test "no code reads a /proc status file line by line, only mole_proc_status_field" {
    # A while-read loop seeks back after every line, and /proc rebuilds status
    # on every read, so a running process's Uid: line can be skipped.
    run bash -c "grep -rn '/status\"' '$REPO/lib' '$REPO/bin' | grep -Ev '^[^:]+:[0-9]+:[[:space:]]*#'"
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 1 ]
    [[ "${lines[0]}" == *"/lib/core/base.sh:"*"mapfile -t _lines"* ]]
}

@test "a process whose owner cannot be read, or a cut pid list, fails the snapshot" {
    local proc="$TEST_ROOT/proc"
    mkdir -p "$proc/self" "$proc/4100"
    printf 'Name:\tsecret\nUid:\t%s\t%s\n' "$(id -u)" "$(id -u)" > "$proc/4100/status"
    chmod 000 "$proc/4100/status"
    purge_run '_MOLE_PROC_ROOT="'"$proc"'"; set +e
        mole_purge_pid_mine "'"$proc"'/4100"; echo "unreadable=$?"
        mole_purge_pid_mine "'"$proc"'/4199"; echo "gone=$?"
        mole_purge_proc_snapshot; echo "rc=$? ok=$MOLE_PURGE_PROC_OK"
        mole_purge_other_pids() { printf "%s\n" 4100; }
        mole_purge_proc_snapshot; echo "cut rc=$? ok=$MOLE_PURGE_PROC_OK"'
    chmod 644 "$proc/4100/status"
    [[ "$output" == *"unreadable=2"* ]]
    [[ "$output" == *"gone=1"* ]]
    [[ "$output" == *"
rc=2 ok=false"* ]]
    [[ "$output" == *"cut rc=2 ok=false"* ]]
}

@test "only an exited or refused process may fail a listing" {
    purge_run 'errors="$HOME/errors"; check() { printf "%s\n" "$1" > "$errors"; mole_purge_listing_finished "$2" "$errors" && echo finished || echo failed; }
        : > "$errors"; mole_purge_listing_finished 123 "$errors" && echo finished || echo failed
        check "find: /proc/9/fd: Permission denied" 123
        check "cat: /proc/9/maps: No such process" 123
        check "find: /proc/9/fd: Too many open files" 123
        check "sh: 1: exec: find: not found" 123
        check "" 0
        check "cat: /proc/9/maps: No such process" 124'
    [ "${lines[0]}" = failed ]
    [ "${lines[1]}" = finished ]
    [ "${lines[2]}" = finished ]
    [ "${lines[3]}" = failed ]
    [ "${lines[4]}" = failed ]
    [ "${lines[5]}" = finished ]
    [ "${lines[6]}" = failed ]
}

@test "menu search matches every word in any order" {
    run python3 "$MOLE_TEST_REPO/tests/menu_search_pty.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "mole_purge_node_modules_kept ignores top-level Vite and vitest caches" {
    local proj="$HOME/vite-proj"
    mkdir -p "$proj/node_modules/.vite" "$proj/node_modules/.vite-temp" "$proj/node_modules/.vitest-cache"
    : > "$proj/package-lock.json"
    touch -t 202601010000 "$proj/node_modules/.package-lock.json"
    touch -t 202606010000 "$proj/node_modules/.vite/deps.js" "$proj/node_modules/.vite-temp/cfg.mjs" "$proj/node_modules/.vitest-cache/mod.json"

    purge_run '
        mole_purge_node_modules_kept "'"$proj"'/node_modules" && echo kept || echo cleanable
        touch -t 202606010000 "'"$proj"'/node_modules/real-edit.js"
        mole_purge_node_modules_kept "'"$proj"'/node_modules" && echo kept || echo cleanable
    '
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "${lines[0]}" = "cleanable" ]
    [ "${lines[1]}" = "kept" ]
}

@test "node_modules ignores the files pnpm writes after its install record (#2827)" {
    local record=202601010000 later=202601010001 name dir edit
    # Brackets are glob characters to find -path.
    for name in 'pnpm[1]' npm; do
        dir="$HOME/$name/node_modules"
        mkdir -p "$dir/.bin/store" "$dir/.pnpm/a@1.0.0/node_modules/a" "$dir/a/.bin"
        echo '{}' > "$HOME/$name/package.json"
        touch -t 202501010000 "$dir/.pnpm/a@1.0.0/node_modules/a/index.js"
    done
    touch "$HOME/pnpm[1]/pnpm-lock.yaml" "$HOME/npm/package-lock.json"
    touch -t "$record" "$HOME/pnpm[1]/node_modules/.modules.yaml" "$HOME/npm/node_modules/.package-lock.json"
    dir="$HOME/pnpm[1]/node_modules"
    printf '%s\n' '#!/bin/sh' 'exec node  "$basedir/../a/index.js" "$@"' > "$dir/.bin/a"
    chmod +x "$dir/.bin/a"
    touch -t "$later" "$dir/.pnpm/lock.yaml" "$dir/.pnpm-workspace-state-v1.json" "$dir/.bin/a"
    purge_run 'mole_purge_refusal "$HOME/pnpm[1]/node_modules"; mole_purge_refusal "$HOME/npm/node_modules"'
    [ "$output" = $'ok\nok' ] || { echo "install: $output"; return 1; }

    # Anything else newer than the record is still an edit: a package file, the
    # user's own program or notes in .bin, a shim elsewhere, a file named like
    # a cache.
    for edit in .pnpm/a@1.0.0/node_modules/a/index.js .pnpm/lock.yaml.bak .bin/local-migrate .bin/log-args .bin/notes.txt \
        .bin/store/a a/.bin/a a/.pnpm-workspace-state-v1.json .vite; do
        if [[ "$edit" == */a || "$edit" == .bin/notes.txt ]]; then
            cp "$dir/.bin/a" "$dir/$edit"
            [[ "$edit" == */a ]] || chmod -x "$dir/$edit"
        elif [[ "$edit" == .bin/local-migrate ]]; then
            printf '%s\n' '#!/bin/sh' 'psql "$@" < "$basedir/saved.sql"' > "$dir/$edit"
            chmod +x "$dir/$edit"
        elif [[ "$edit" == .bin/log-args ]]; then
            printf '%s\n' '#!/bin/sh' 'exec >> "$basedir"/args.log && echo "$@"' > "$dir/$edit"
            chmod +x "$dir/$edit"
        else
            echo mine > "$dir/$edit"
            chmod +x "$dir/$edit"
        fi
        touch -t "$later" "$dir/$edit"
        purge_run 'mole_purge_refusal "$HOME/pnpm[1]/node_modules"'
        [ "$output" = "no lockfile record, or changed after install" ] || { echo "$edit: $output"; return 1; }
        rm "$dir/$edit"
    done
    # npm links its .bin entries, so a newer regular file there is not its own.
    cp "$dir/.bin/a" "$HOME/npm/node_modules/.bin/a"
    touch -t "$later" "$HOME/npm/node_modules/.bin/a"
    purge_run 'mole_purge_refusal "$HOME/npm/node_modules"'
    [ "$output" = "no lockfile record, or changed after install" ] || { echo "npm: $output"; return 1; }
}

@test "mole_purge_load_roots skips home-root cloud sync folders during auto-discovery" {
    local d
    for d in Dropbox OneDrive MEGA Nextcloud "Nutstore Files" pCloudDrive; do
        mkdir -p "$HOME/$d/repo"
        : > "$HOME/$d/repo/package.json"
    done
    mkdir -p "$HOME/MyWork/repo"
    : > "$HOME/MyWork/repo/package.json"

    purge_run '
        mole_purge_load_roots
        printf "%s\n" "${MOLE_PURGE_ROOTS[@]}"
    '
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"$HOME/MyWork"* ]]
    for d in Dropbox OneDrive MEGA Nextcloud "Nutstore Files" pCloudDrive; do
        [[ "$output" != *"$HOME/$d"* ]] || { echo "unexpected sync root: $d"; return 1; }
    done
}

@test "mole_purge_target_of matches mole_purge_target_table and mole_dir_has_cachedir_tag validates tags without head" {
    mkdir -p "$HOME/tag_ok" "$HOME/tag_exact" "$HOME/tag_bad" "$HOME/tag_link"
    printf 'Signature: 8a477f597d28d172789f06886806bc55\n# comment\n' > "$HOME/tag_ok/CACHEDIR.TAG"
    printf 'Signature: 8a477f597d28d172789f06886806bc55' > "$HOME/tag_exact/CACHEDIR.TAG"
    printf 'Signature: 00000000000000000000000000000000\n' > "$HOME/tag_bad/CACHEDIR.TAG"
    ln -s "$HOME/tag_ok/CACHEDIR.TAG" "$HOME/tag_link/CACHEDIR.TAG"

    purge_run '
        while IFS="|" read -r name want; do
            sample="$name"
            [[ "$sample" == "cmake-build-*" ]] && sample="cmake-build-debug"
            mole_purge_target_of "/tmp/$sample" || { echo "missing=$name"; exit 1; }
            [[ "$MOLE_PURGE_EVIDENCE" == "$want" ]] || { echo "mismatch=$name:$MOLE_PURGE_EVIDENCE"; exit 1; }
        done < <(mole_purge_target_table)
        mole_purge_target_of "/tmp/not_a_target" && { echo "unexpected=match"; exit 1; }
        mole_dir_has_cachedir_tag "$HOME/tag_ok" || { echo "tag_ok=fail"; exit 1; }
        mole_dir_has_cachedir_tag "$HOME/tag_exact" || { echo "tag_exact=fail"; exit 1; }
        mole_dir_has_cachedir_tag "$HOME/tag_bad" && { echo "tag_bad=pass"; exit 1; }
        mole_dir_has_cachedir_tag "$HOME/tag_link" && { echo "tag_link=pass"; exit 1; }
        echo "all_ok"
    '
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"all_ok"* ]]
}

@test "purge scan discards failed walks but keeps complete sibling roots" {
    purge_run '
        mole_purge_load_roots() { MOLE_PURGE_ROOTS=(slow good failed); }
        mole_purge_proc_snapshot() { return 1; }
        mole_snapshot_state() { return 1; }
        mole_purge_walk() {
            echo "$1/project/target"
            case "$1" in
                slow) return 124 ;;
                failed) return 127 ;;
            esac
        }
        mole_purge_refusal() { echo ok; }
        mole_purge_identity() { echo identity; }
        mole_purge_size_kb() { echo 42; }
        scan
        echo "paths=${P_PATH[*]} roots=${P_ROOT[*]}"
        echo "slow=${SCAN_INCOMPLETE[*]} failed=${SCAN_WALK_FAILED[*]}"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"paths=good/project/target roots=good"* ]]
    [[ "$output" == *"slow=slow failed=failed"* ]]
}

@test "mole_purge_walk propagates signals and tool failures instead of returning 0" {
    mkdir -p "$HOME/www"
    purge_run '
        for code in 1 124 127 137; do
            timeout() { return "$FAKE_RC"; }
            FAKE_RC=$code
            rc=0
            mole_purge_walk "$HOME/www" || rc=$?
            echo "in=$code out=$rc"
        done
    '
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"in=1 out=0"* ]]
    [[ "$output" == *"in=124 out=124"* ]]
    [[ "$output" == *"in=127 out=127"* ]]
    [[ "$output" == *"in=137 out=137"* ]]
}

@test "mo purge --dry-run exits with signal status instead of misreporting unreadable config" {
    make_node_project "$HOME/www/app"
    mkdir -p "$TEST_ROOT/bin"
    cat > "$TEST_ROOT/bin/timeout" << 'EOF'
#!/bin/bash
exit 137
EOF
    chmod +x "$TEST_ROOT/bin/timeout"
    PATH="$TEST_ROOT/bin:$PATH" run bash "$REPO/mole" purge --dry-run < /dev/null
    [ "$status" -eq 137 ]
    [[ "$output" != *"Cannot read"* ]]
    [[ "$output" != *"No build output to remove"* ]]
}

@test "config IO: an unresolved purge file never enables default discovery" {
    mkdir -p "$HOME/.config/mole" "$HOME/Projects"
    ln -s "$HOME/missing" "$HOME/.config/mole/purge_paths"
    purge_run 'rc=0; mole_purge_load_roots || rc=$?; echo "$rc:${#MOLE_PURGE_ROOTS[@]}"'
    [ "$output" = "2:0" ]
    printf '~/Projects' > "$HOME/missing"
    purge_run 'mole_purge_load_roots; echo "$MOLE_PURGE_ROOTS_FROM_CONFIG:${MOLE_PURGE_ROOTS[0]}"'
    [ "$output" = "true:$HOME/Projects" ]
}

@test "config IO: a failed purge file read never scans a partial list" {
    mkdir -p "$HOME/.config/mole" "$HOME/Projects"
    echo '~/Projects' > "$HOME/.config/mole/purge_paths"
    purge_run '
        cat() { echo "$HOME/Projects"; return 1; }
        rc=0
        mole_purge_load_roots || rc=$?
        echo "$rc:${#MOLE_PURGE_ROOTS[@]}"
    '
    [ "$output" = "2:0" ]
}
