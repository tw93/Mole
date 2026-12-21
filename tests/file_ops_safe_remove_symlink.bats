#!/usr/bin/env bats

load helpers/common

# Tests for safe_remove_symlink in lib/core/file_ops.sh.
# The helper removes a symlink itself (never its target), refuses anything
# that is not a symlink, runs the deletion validator, and honours dry-run.

setup_file() {
    mole_test_setup_project_root
}

setup() {
    SANDBOX="$(mktemp -d "${BATS_TEST_DIRNAME}/tmp-symlink.XXXXXX")"
    export SANDBOX
    export MOLE_DELETE_LOG="$SANDBOX/deletions.log"
    export MOLE_TEST_NO_AUTH=1
    unset MOLE_DRY_RUN
}

teardown() {
    rm -rf "$SANDBOX"
}

prelude() {
    cat <<EOF
set -euo pipefail
export MOLE_DELETE_LOG="$MOLE_DELETE_LOG"
export MOLE_TEST_NO_AUTH=1
source "$PROJECT_ROOT/lib/core/common.sh"
EOF
}

@test "safe_remove_symlink removes the link but preserves its target" {
    local target="$SANDBOX/real_dir"
    local link="$SANDBOX/link_to_dir"
    mkdir -p "$target"
    printf 'keep me' > "$target/data.txt"
    ln -s "$target" "$link"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
safe_remove_symlink "$link"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ ! -L "$link" ]] || { echo "link survived"; return 1; }
    # The critical safety property: the target and its contents are untouched.
    [[ -d "$target" && -f "$target/data.txt" ]] || { echo "target was damaged"; return 1; }
}

@test "safe_remove_symlink refuses a regular file" {
    local victim="$SANDBOX/not_a_link"
    printf 'data' > "$victim"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
safe_remove_symlink "$victim"
EOF

    [ "$status" -ne 0 ] || { echo "should have refused a non-symlink"; return 1; }
    [[ -f "$victim" ]] || { echo "non-symlink was deleted"; return 1; }
}

@test "safe_remove_symlink honours dry-run and keeps the link" {
    local target="$SANDBOX/dry_target"
    local link="$SANDBOX/dry_link"
    mkdir -p "$target"
    ln -s "$target" "$link"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
export MOLE_DRY_RUN=1
safe_remove_symlink "$link"
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ -L "$link" ]] || { echo "dry-run deleted the link"; return 1; }
}

@test "safe_remove_symlink honours the cleanup whitelist" {
    local target="$SANDBOX/whitelist_target"
    local link="$SANDBOX/whitelist_link"
    mkdir -p "$target"
    ln -s "$target" "$link"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
is_path_whitelisted() { [[ "\$1" == "$link" ]]; }
safe_remove_symlink "$link"
EOF

    [ "$status" -ne 0 ] || { echo "whitelisted link reported removal success"; return 1; }
    [[ -L "$link" ]] || { echo "whitelisted link was deleted"; return 1; }
    [[ -d "$target" ]] || { echo "symlink target was damaged"; return 1; }
}

@test "safe_remove unlinks dangling symlinks including missing relative dirs" {
    local abs_link="$SANDBOX/dangling_abs"
    local rel_link="$SANDBOX/dangling_rel"
    ln -s "$SANDBOX/nonexistent/target" "$abs_link"
    ln -s "missing_dir/System" "$rel_link"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
safe_remove "$abs_link" true
safe_remove "$rel_link" true
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ ! -L "$abs_link" && ! -e "$abs_link" ]] || { echo "absolute dangling link survived"; return 1; }
    [[ ! -L "$rel_link" && ! -e "$rel_link" ]] || { echo "relative dangling link survived"; return 1; }
}

@test "safe_remove returns 0 cleanly for a non-existent path" {
    local missing="$SANDBOX/does_not_exist"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
safe_remove "$missing" true
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ ! -e "$missing" && ! -L "$missing" ]] || { echo "unexpected path created"; return 1; }
}

@test "safe_remove unlinks a live symlink without touching its target" {
    local target="$SANDBOX/live_dir"
    local link="$SANDBOX/live_link"
    mkdir -p "$target"
    printf 'keep me' > "$target/data.txt"
    ln -s "$target" "$link"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
safe_remove "$link" true
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ ! -L "$link" && ! -e "$link" ]] || { echo "live symlink survived"; return 1; }
    [[ -d "$target" && -f "$target/data.txt" ]] || { echo "symlink target was damaged"; return 1; }
}

@test "safe_remove honours dry-run for a dangling symlink" {
    local link="$SANDBOX/dry_dangling"
    ln -s "$SANDBOX/missing_target" "$link"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
export MOLE_DRY_RUN=1
record_dry_run_cleanup_target() { printf 'RECORDED:%s\n' "\$1"; }
safe_remove "$link" true
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ "$output" == *"RECORDED:$link"* ]] || { echo "dry-run did not record dangling symlink: $output"; return 1; }
    [[ -L "$link" ]] || { echo "dry-run deleted dangling symlink"; return 1; }
}

@test "safe_remove refuses a dangling symlink pointing into a protected system path" {
    local abs_link="$SANDBOX/sys_dangling_abs"
    local rel_link="$SANDBOX/sys_dangling_rel"
    local rel_missing_prefix="$SANDBOX/sys_dangling_rel_missing_prefix"
    ln -s "/System/Library/missing_dir/missing" "$abs_link"
    # Reach the filesystem root even in a deeply nested checkout.
    local parent="$SANDBOX" up=""
    while [[ -n "$parent" && "$parent" != "/" ]]; do
        up="../$up"
        parent="${parent%/*}"
    done
    ln -s "${up}System/Library/missing_dir/missing" "$rel_link"
    ln -s "missing_intermediate/../${up}System/Library/missing_dir/missing" "$rel_missing_prefix"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
if safe_remove "$abs_link" true; then echo "ABS_ALLOWED"; exit 1; fi
if safe_remove "$rel_link" true; then echo "REL_ALLOWED"; exit 1; fi
if safe_remove "$rel_missing_prefix" true; then echo "REL_MISSING_ALLOWED"; exit 1; fi
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ -L "$abs_link" ]] || { echo "absolute protected-target dangling symlink was deleted"; return 1; }
    [[ -L "$rel_link" ]] || { echo "relative protected-target dangling symlink was deleted"; return 1; }
    [[ -L "$rel_missing_prefix" ]] || { echo "relative missing-prefix protected-target dangling symlink was deleted"; return 1; }
}

@test "safe_remove resolves relative dangling symlinks from physical parent when parent is symlinked" {
    local real_parent="$SANDBOX/real"
    local deep_holder="$SANDBOX/a/b/c/d"
    local sym_parent="$deep_holder/parent_link"
    local special_dir="$SANDBOX/-dir with spaces [1]"
    local special_sym_parent="$SANDBOX/special_parent_link"
    mkdir -p "$real_parent" "$deep_holder" "$special_dir"
    ln -s "$real_parent" "$sym_parent"
    ln -s "$special_dir" "$special_sym_parent"

    # Compute the exact depth of real_parent from / so the relative target hits
    # /System/Library/missing_dir/missing from the physical parent, while a
    # lexical resolution from sym_parent (4 levels deeper) would NOT reach /.
    local physical_real_parent ups="" rest=""
    physical_real_parent=$(CDPATH='' cd -P -- "$real_parent" && pwd -P)
    rest="${physical_real_parent#/}"
    while [[ -n "$rest" ]]; do
        ups+="../"
        if [[ "$rest" == */* ]]; then
            rest="${rest#*/}"
        else
            rest=""
        fi
    done

    ln -s -- "${ups}System/Library/missing_dir/missing" "$real_parent/to_system"
    ln -s -- "-missing * dir/leaf [2]" "$special_dir/safe_special_link"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
if safe_remove "$sym_parent/to_system" true; then
    echo "SYMLINK_PARENT_TO_SYSTEM_ALLOWED"
    exit 1
fi
safe_remove "$special_sym_parent/safe_special_link" true
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ -L "$real_parent/to_system" ]] || { echo "symlink to /System inside symlinked parent was deleted"; return 1; }
    [[ ! -L "$special_dir/safe_special_link" && ! -e "$special_dir/safe_special_link" ]] || {
        echo "ordinary relative dangling symlink inside symlinked parent survived"
        return 1
    }
}

@test "safe_sudo_remove refuses a dangling symlink instead of returning success" {
    local link="$SANDBOX/sudo_dangling"
    ln -s "$SANDBOX/missing_target" "$link"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
sudo() { return 0; }
log_operation() { echo "OPLOG:\$2:\$4"; }
safe_sudo_remove "$link" 2>&1
EOF

    [ "$status" -eq 1 ] || { echo "expected status 1, got $status: $output"; return 1; }
    [[ "$output" == *"Refusing to sudo remove symlink"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"OPLOG:SKIPPED:symlink"* ]] || { echo "no SKIPPED row: $output"; return 1; }
    [[ -L "$link" ]] || { echo "dangling symlink was deleted"; return 1; }
}

@test "safe_remove refuses a dangling symlink through an intermediate dangling symlink into /etc" {
    local middle="$SANDBOX/middle"
    local outer="$SANDBOX/outer"
    ln -s "/etc/mole-review-missing" "$middle"
    ln -s "middle/child" "$outer"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
safe_remove "$outer" true
EOF

    [ "$status" -ne 0 ] || { echo "should have refused chain through dangling symlink into /etc"; return 1; }
    [[ -L "$outer" ]] || { echo "outer symlink into /etc chain was deleted"; return 1; }
}

@test "safe_remove refuses a symlink loop cleanly without hanging" {
    local loop_a="$SANDBOX/loop_a"
    local loop_b="$SANDBOX/loop_b"
    ln -s "loop_b" "$loop_a"
    ln -s "loop_a" "$loop_b"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
safe_remove "$loop_a" true
EOF

    [ "$status" -ne 0 ] || { echo "should have refused symlink loop"; return 1; }
    [[ -L "$loop_a" && -L "$loop_b" ]] || { echo "loop symlink was deleted"; return 1; }
}

@test "safe_remove preserves trailing newlines in symlink targets and physical parent directories" {
    local nl_target_link="$SANDBOX/etc_with_newline"
    ln -s -- $'/etc\n' "$nl_target_link"

    # A clean symlinked parent pointing to a physical dir whose name ends in \n
    # holds a dangling intermediate symlink `middle -> /etc/mole-review-missing`.
    # Preserving the trailing newline in pwd -P finds `middle` inside the real
    # newline directory instead of looking in the truncated non-newline sibling.
    local nl_dir="$SANDBOX/"$'nl_parent\n'
    local clean_parent="$SANDBOX/clean_parent"
    mkdir -p -- "$nl_dir"
    ln -s -- "$nl_dir" "$clean_parent"
    ln -s -- "/etc/mole-review-missing" "$nl_dir/middle"
    ln -s -- "middle/child" "$nl_dir/link_in_nl_parent"

    run /bin/bash --noprofile --norc <<EOF
$(prelude)
safe_remove "$nl_target_link" true
if safe_remove "$clean_parent/link_in_nl_parent" true; then
    echo "NL_PARENT_CHAIN_ALLOWED"
    exit 1
fi
EOF

    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [[ ! -L "$nl_target_link" && ! -e "$nl_target_link" ]] || {
        echo "symlink targeting /etc<newline> was misclassified as /etc"
        return 1
    }
    [[ -L "$nl_dir/link_in_nl_parent" ]] || {
        echo "symlink inside newline-terminated physical parent bypassed /etc chain check"
        return 1
    }
}
