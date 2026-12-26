#!/usr/bin/env bats

# Guidance and source-ban gates (AGENTS.md, Test environment). They read the
# repository only, so they need no HOME of their own.

REPO="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"

@test "agent guidance stays within its budget and every rule is routed" {
    command -v python3 > /dev/null 2>&1 || skip "python3 not available"
    run python3 "$REPO/scripts/check_guidance_budget.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "every guidance budget check catches its own defect" {
    command -v python3 > /dev/null 2>&1 || skip "python3 not available"
    run python3 "$REPO/scripts/check_guidance_budget.py" --self-test
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "shell source keeps clear of the banned package-manager, BSD and environment forms" {
    command -v python3 > /dev/null 2>&1 || skip "python3 not available"
    run python3 "$REPO/scripts/check_source_bans.py"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "every source ban catches its sample and passes the clean lines" {
    command -v python3 > /dev/null 2>&1 || skip "python3 not available"
    run python3 "$REPO/scripts/check_source_bans.py" --self-test
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
