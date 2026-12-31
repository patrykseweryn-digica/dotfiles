#!/bin/bash
set -uo pipefail

default_dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOTFILES_DIR="${DOTFILES_DIR:-$default_dotfiles_dir}"
UPDATE_SCRIPT="${UPDATE_SCRIPT:-${DOTFILES_DIR}/scripts/update-local.sh}"

case "${1:-}" in
sync | upgrade) mode="$1"; shift ;;
*) echo "[ERROR] Expected sync or upgrade" >&2; exit 1 ;;
esac
# shellcheck source=scripts/cli.sh
source "${default_dotfiles_dir}/scripts/cli.sh"
parse_plan_args "$mode" "$@" || exit 1

verbose=false
[ "$DOTFILES_VERBOSE" != 1 ] || verbose=true

# shellcheck source=scripts/operation.sh
source "${default_dotfiles_dir}/scripts/operation.sh"
# shellcheck source=scripts/sync-report.sh
source "${default_dotfiles_dir}/scripts/sync-report.sh"
# shellcheck source=scripts/groups.sh
source "${default_dotfiles_dir}/scripts/groups.sh"
# shellcheck source=scripts/checkout.sh
source "${default_dotfiles_dir}/scripts/checkout.sh"

DOTFILES_RUN_START_EPOCH="${DOTFILES_RUN_START_EPOCH:-$(operation_epoch)}"
export DOTFILES_RUN_START_EPOCH

operation_ui_init
runner="${DOTFILES_RUNNER:-just}"

step_out="$(mktemp)" || exit 1
step_err="$(mktemp)" || {
    rm -f "$step_out"
    exit 1
}
cleanup_sync_local() {
    operation_ui_clear
    rm -f "$step_out" "$step_err"
}
trap cleanup_sync_local EXIT

# Reject an invalid selection before fetching or writing anything.
if ! groups_load; then
    print_sync_fail
    exit 1
fi

# Each run starts a fresh operation log for all its phases.
DOTFILES_OPERATION_LOG="${DOTFILES_OPERATION_LOG:-$(operation_sync_log_path)}"
export DOTFILES_OPERATION_LOG
mkdir -p "$(dirname "$DOTFILES_OPERATION_LOG")" &&
    : >"$DOTFILES_OPERATION_LOG" ||
    echo "[WARN] Could not reset operation log: $DOTFILES_OPERATION_LOG" >&2
operation_log_note "start ${mode}"

operation_ui_phase "Checking repository"
phase_started=$SECONDS
if ! worktree_state="$(checkout_changes "$DOTFILES_DIR" 2>"$step_err")"; then
    operation_log_phase "check repository" 1 "$((SECONDS - phase_started))" "$step_err"
    print_sync_error "dotfiles repo" "inspect checkout" \
        "could not inspect the dotfiles checkout" \
        "Check repository permissions and Git state, then run: ${runner} ${mode}"
    print_sync_fail
    exit 1
fi
operation_log_phase "check repository" 0 "$((SECONDS - phase_started))"

if [ -n "$worktree_state" ]; then
    operation_log_note "blocked: dotfiles repo working tree is not clean"
    print_sync_error "dotfiles repo" "check working tree" \
        "working tree is not clean" \
        "$(checkout_hint)"
    print_sync_fail
    exit 1
fi

# An interrupted export leaves its branch checked out, which never advances.
# shellcheck disable=SC2034 # Read by export-publish.sh.
EXPORT_GIT_DIR="$DOTFILES_DIR"
# shellcheck source=scripts/agents/export-publish.sh
source "${default_dotfiles_dir}/scripts/agents/export-publish.sh"
if ! resume_export_branch; then
    print_sync_fail
    exit 1
fi

# Check before fetching. The state plan checks again after fast-forward.
# shellcheck source=scripts/managed-links.sh
source "${default_dotfiles_dir}/scripts/managed-links.sh"
if ! check_link_worktrees; then
    print_sync_fail
    exit 1
fi

# Only the network fetch is bounded; a fast-forward is never interrupted.
operation_ui_phase "Fetching upstream"
phase_started=$SECONDS
fetch_status=0
operation_run "dotfiles repo" "fetch upstream" fetch -- \
    git -C "$DOTFILES_DIR" fetch --quiet 2>"$step_err" || fetch_status=$?
if [ "$fetch_status" -ne 0 ]; then
    print_sync_wrapped_stderr "$step_err"
    print_sync_fail
    exit 1
fi

operation_ui_phase "Updating repository"
head_before="$(git -C "$DOTFILES_DIR" rev-parse --short HEAD 2>/dev/null || true)"
phase_started=$SECONDS
merge_status=0
git -C "$DOTFILES_DIR" merge --ff-only '@{upstream}' </dev/null >"$step_out" 2>&1 ||
    merge_status=$?
operation_log_phase "fast-forward repository" "$merge_status" \
    "$((SECONDS - phase_started))" "$step_out"
if [ "$merge_status" -ne 0 ]; then
    print_sync_error "dotfiles repo" "fast-forward checkout" \
        "could not fast-forward the dotfiles checkout" \
        "Reconcile local commits with upstream, then run: ${runner} ${mode}"
    print_sync_fail
    exit 1
fi

# A branch without the newest default-branch commits would undo them here.
if [ "${DOTFILES_ALLOW_STALE:-0}" != 1 ]; then
    if ! missing="$(checkout_missing_commits "$DOTFILES_DIR" 2>"$step_err")"; then
        print_sync_error "dotfiles repo" "compare with origin/HEAD" \
            "could not list the commits this branch lacks" \
            "Check: git log HEAD..origin/HEAD"
        print_sync_fail
        exit 1
    fi
    if [ -n "$missing" ]; then
        count="$(wc -l <<<"$missing" | tr -d ' ')"
        base="$(git -C "$DOTFILES_DIR" rev-parse --abbrev-ref origin/HEAD)"
        print_sync_error "dotfiles repo" "check branch" \
            "$(git -C "$DOTFILES_DIR" branch --show-current) lacks ${count} commit(s) from ${base}; ${mode} would undo them on this machine" \
            "git merge ${base}, then run: ${runner} ${mode}  ·  To apply this branch anyway: DOTFILES_ALLOW_STALE=1 ${runner} ${mode}"
        head -n 5 <<<"$missing" | sed 's/^/    /' >&2
        [ "$count" -le 5 ] || echo "    and $((count - 5)) more" >&2
        print_sync_fail
        exit 1
    fi
fi

head_after="$(git -C "$DOTFILES_DIR" rev-parse --short HEAD 2>/dev/null || true)"
if [ -n "$head_before" ] && [ -n "$head_after" ] && [ "$head_before" != "$head_after" ]; then
    export DOTFILES_REPO_CHANGED="${head_before}..${head_after}"
    if [ "${OPERATION_UI_TTY:-false}" != true ]; then
        printf '[PHASE] Updated dotfiles repo (%s)\n' "$DOTFILES_REPO_CHANGED"
    fi
else
    unset DOTFILES_REPO_CHANGED
fi

if [ "${OPERATION_UI_ACTIVE:-false}" = true ]; then
    export DOTFILES_UI_STATUS_ACTIVE=1
else
    unset DOTFILES_UI_STATUS_ACTIVE
fi

rm -f "$step_out" "$step_err"
trap - EXIT

args=(--mode "$mode")
[ "$verbose" != true ] || args+=(--verbose)
exec "$UPDATE_SCRIPT" "${args[@]}"
