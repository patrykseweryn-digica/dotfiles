#!/bin/bash
set -uo pipefail

default_dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOTFILES_DIR="${DOTFILES_DIR:-$default_dotfiles_dir}"
UPDATE_SCRIPT="${UPDATE_SCRIPT:-${DOTFILES_DIR}/scripts/update-local.sh}"

mode=sync
verbose=false
[ "${DOTFILES_VERBOSE:-0}" != 1 ] || verbose=true

while [ "$#" -gt 0 ]; do
    case "$1" in
    --upgrade) mode=upgrade ;;
    -v | --verbose) verbose=true ;;
    *)
        echo "Usage: $0 [--upgrade] [--verbose]" >&2
        exit 1
        ;;
    esac
    shift
done

export DOTFILES_VERBOSE
[ "$verbose" = true ] && DOTFILES_VERBOSE=1 || DOTFILES_VERBOSE=0

# shellcheck source=scripts/operation.sh
source "${default_dotfiles_dir}/scripts/operation.sh"
# shellcheck source=scripts/groups.sh
source "${default_dotfiles_dir}/scripts/groups.sh"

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

print_sync_fail() {
    local elapsed dur
    elapsed="$(operation_elapsed_seconds "$DOTFILES_RUN_START_EPOCH")"
    dur="$(operation_format_duration "$elapsed")"
    operation_ui_clear
    operation_log_note "result FAIL (elapsed ${dur})"
    operation_wrap_print "[RESULT] FAIL " \
        "${OP_BOLD}${OP_RED}[RESULT] FAIL${OP_RESET} " "(${dur})"
}

print_sync_error() {
    local element="$1" operation="$2" cause="$3" next="$4" log_disp
    log_disp="$(operation_display_log_path "$DOTFILES_OPERATION_LOG")"
    operation_ui_clear
    operation_wrap_print "[ERROR] " "${OP_RED}[ERROR]${OP_RESET} " \
        "${element}: ${operation} failed" "  " >&2
    operation_wrap_print "  cause: " "  cause: " "$cause" "    " >&2
    operation_wrap_print "  next: " "  next: " "$next" "    " >&2
    operation_wrap_print "  log: " "  log: " "$log_disp" "    " >&2
}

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
if ! worktree_state="$(git -C "$DOTFILES_DIR" status --porcelain 2>"$step_err")"; then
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
        "Commit, discard, or export local changes, then run: ${runner} ${mode}"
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
    operation_ui_clear
    if [ "${OPERATION_UI_TTY:-false}" = true ]; then
        while IFS= read -r err_line; do
            case "$err_line" in
            "[ERROR] "*)
                operation_wrap_print "[ERROR] " "${OP_RED}[ERROR]${OP_RESET} " \
                    "${err_line#"[ERROR] "}" "  " >&2
                ;;
            "  log: "*)
                operation_wrap_print "  log: " "  log: " \
                    "$(operation_display_log_path "${err_line#"  log: "}")" "    " >&2
                ;;
            *)
                operation_wrap_print "" "" "$err_line" "    " >&2
                ;;
            esac
        done < <(operation_clean_output "$step_err")
    else
        operation_clean_output "$step_err" >&2
    fi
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
