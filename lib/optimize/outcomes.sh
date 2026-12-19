#!/bin/bash
# Canonical runtime outcomes for optimize tasks.

set -euo pipefail

if [[ -n "${VOID_OPTIMIZE_OUTCOMES_LOADED:-}" ]]; then
    return 0
fi
readonly VOID_OPTIMIZE_OUTCOMES_LOADED=1

# A task reports exactly one of these outcomes during a dispatched run:
# applied: a change completed, or would complete in dry-run mode.
# unchanged: inspection completed and no change was needed.
# skipped: policy or run context intentionally prevented execution.
# unavailable: the host does not provide the required capability.
# attention: inspection completed and found an issue requiring user action.
# failed: an eligible operation could not complete.
readonly VOID_OPTIMIZE_OUTCOME_APPLIED="applied"
readonly VOID_OPTIMIZE_OUTCOME_UNCHANGED="unchanged"
readonly VOID_OPTIMIZE_OUTCOME_SKIPPED="skipped"
readonly VOID_OPTIMIZE_OUTCOME_UNAVAILABLE="unavailable"
readonly VOID_OPTIMIZE_OUTCOME_ATTENTION="attention"
readonly VOID_OPTIMIZE_OUTCOME_FAILED="failed"
readonly -a VOID_OPTIMIZE_OUTCOME_VALUES=(
    "$VOID_OPTIMIZE_OUTCOME_APPLIED"
    "$VOID_OPTIMIZE_OUTCOME_UNCHANGED"
    "$VOID_OPTIMIZE_OUTCOME_SKIPPED"
    "$VOID_OPTIMIZE_OUTCOME_UNAVAILABLE"
    "$VOID_OPTIMIZE_OUTCOME_ATTENTION"
    "$VOID_OPTIMIZE_OUTCOME_FAILED"
)

declare -a VOID_OPTIMIZE_RESULT_ACTIONS=()
declare -a VOID_OPTIMIZE_RESULT_OUTCOMES=()
VOID_OPTIMIZE_TASK_ACTIVE=0
VOID_OPTIMIZE_TASK_OUTCOME=""

_optimize_outcome_is_valid() {
    local candidate
    for candidate in "${VOID_OPTIMIZE_OUTCOME_VALUES[@]}"; do
        [[ "$candidate" == "$1" ]] && return 0
    done
    return 1
}

optimize_outcomes_reset() {
    VOID_OPTIMIZE_RESULT_ACTIONS=()
    VOID_OPTIMIZE_RESULT_OUTCOMES=()
    VOID_OPTIMIZE_TASK_ACTIVE=0
    VOID_OPTIMIZE_TASK_OUTCOME=""
}

optimize_task_start() {
    if [[ "$VOID_OPTIMIZE_TASK_ACTIVE" == "1" ]]; then
        echo "Previous optimize task was not finished" >&2
        return 1
    fi
    VOID_OPTIMIZE_TASK_ACTIVE=1
    VOID_OPTIMIZE_TASK_OUTCOME=""
}

optimize_task_result() {
    local outcome="$1"

    if ! _optimize_outcome_is_valid "$outcome"; then
        echo "Invalid optimize task outcome: $outcome" >&2
        return 1
    fi
    if [[ "$VOID_OPTIMIZE_TASK_ACTIVE" != "1" ]]; then
        echo "Optimize task was not started" >&2
        return 1
    fi
    if [[ -n "$VOID_OPTIMIZE_TASK_OUTCOME" ]]; then
        echo "Optimize task outcome is already set: $VOID_OPTIMIZE_TASK_OUTCOME" >&2
        return 1
    fi
    VOID_OPTIMIZE_TASK_OUTCOME="$outcome"
}

# Resolve one task-level outcome from sub-operation counts. Any failed eligible
# operation makes the task failed, even when another sub-operation succeeded.
optimize_task_result_from_counts() {
    local applied="$1"
    local failed="$2"
    local skipped="${3:-0}"
    local count

    for count in "$applied" "$failed" "$skipped"; do
        if [[ ! "$count" =~ ^[0-9]+$ ]]; then
            echo "Invalid optimize task count: $count" >&2
            return 1
        fi
    done

    if [[ "$failed" -gt 0 ]]; then
        optimize_task_result "$VOID_OPTIMIZE_OUTCOME_FAILED"
    elif [[ "$applied" -gt 0 ]]; then
        optimize_task_result "$VOID_OPTIMIZE_OUTCOME_APPLIED"
    elif [[ "$skipped" -gt 0 ]]; then
        optimize_task_result "$VOID_OPTIMIZE_OUTCOME_SKIPPED"
    else
        optimize_task_result "$VOID_OPTIMIZE_OUTCOME_UNCHANGED"
    fi
}

optimize_task_finish() {
    local action="$1"

    if [[ "$VOID_OPTIMIZE_TASK_ACTIVE" != "1" ]]; then
        echo "Optimize task was not started: $action" >&2
        return 1
    fi
    if [[ ! "$action" =~ ^[a-z0-9_]+$ ]]; then
        echo "Invalid optimize task action: $action" >&2
        return 1
    fi
    if [[ -z "$VOID_OPTIMIZE_TASK_OUTCOME" ]]; then
        echo "Optimize task did not report an outcome: $action" >&2
        return 1
    fi

    local existing
    if [[ ${#VOID_OPTIMIZE_RESULT_ACTIONS[@]} -gt 0 ]]; then
        for existing in "${VOID_OPTIMIZE_RESULT_ACTIONS[@]}"; do
            if [[ "$existing" == "$action" ]]; then
                echo "Optimize task outcome is already recorded: $action" >&2
                return 1
            fi
        done
    fi

    VOID_OPTIMIZE_RESULT_ACTIONS+=("$action")
    VOID_OPTIMIZE_RESULT_OUTCOMES+=("$VOID_OPTIMIZE_TASK_OUTCOME")
    VOID_OPTIMIZE_TASK_ACTIVE=0
    VOID_OPTIMIZE_TASK_OUTCOME=""
}

optimize_outcome_count() {
    local requested="$1"
    if ! _optimize_outcome_is_valid "$requested"; then
        echo "Invalid optimize task outcome: $requested" >&2
        return 1
    fi

    local count=0 outcome
    if [[ ${#VOID_OPTIMIZE_RESULT_OUTCOMES[@]} -gt 0 ]]; then
        for outcome in "${VOID_OPTIMIZE_RESULT_OUTCOMES[@]}"; do
            if [[ "$outcome" == "$requested" ]]; then
                count=$((count + 1))
            fi
        done
    fi
    printf '%s\n' "$count"
}

optimize_outcome_total() {
    printf '%s\n' "${#VOID_OPTIMIZE_RESULT_ACTIONS[@]}"
}

# Print the actions that reported <outcome>, in run order.
optimize_actions_with_outcome() {
    local requested="$1" index
    if [[ ${#VOID_OPTIMIZE_RESULT_ACTIONS[@]} -eq 0 ]]; then
        return 0
    fi

    for ((index = 0; index < ${#VOID_OPTIMIZE_RESULT_ACTIONS[@]}; index++)); do
        if [[ "${VOID_OPTIMIZE_RESULT_OUTCOMES[$index]}" == "$requested" ]]; then
            printf '%s\n' "${VOID_OPTIMIZE_RESULT_ACTIONS[$index]}"
        fi
    done
}

optimize_failed_actions() {
    optimize_actions_with_outcome "$VOID_OPTIMIZE_OUTCOME_FAILED"
}

optimize_outcomes_succeeded() {
    [[ "$(optimize_outcome_count "$VOID_OPTIMIZE_OUTCOME_FAILED")" -eq 0 ]]
}
