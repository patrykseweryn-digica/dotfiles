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

# shellcheck source=scripts/operation.sh
source "${default_dotfiles_dir}/scripts/operation.sh"
# Each run starts a fresh operation log for all its phases.
DOTFILES_OPERATION_LOG="$(operation_sync_log_path)"
export DOTFILES_OPERATION_LOG
mkdir -p "$(dirname "$DOTFILES_OPERATION_LOG")" &&
    : >"$DOTFILES_OPERATION_LOG" ||
    echo "[WARN] Could not reset operation log: $DOTFILES_OPERATION_LOG" >&2

# Reject an invalid selection before fetching or changing the machine, and
# write a translated old group setting once.
# shellcheck source=scripts/groups.sh
source "${default_dotfiles_dir}/scripts/groups.sh"
if ! selection_migrate; then
    echo "[RESULT] FAIL"
    exit 1
fi

if ! worktree_state="$(git -C "$DOTFILES_DIR" status --porcelain)"; then
    echo "[ERROR] Could not inspect the dotfiles checkout" >&2
    echo "[RESULT] FAIL"
    exit 1
fi

if [ -n "$worktree_state" ]; then
    echo "[ERROR] Working tree is not clean" >&2
    echo "Commit, discard, or export local changes before synchronization" >&2
    echo "[RESULT] FAIL"
    exit 1
fi

# Only the network fetch is bounded; a fast-forward is never interrupted.
if ! operation_run "dotfiles repo" "fetch upstream" fetch -- \
    git -C "$DOTFILES_DIR" fetch --quiet; then
    echo "[RESULT] FAIL"
    exit 1
fi

if ! git -C "$DOTFILES_DIR" merge --ff-only '@{upstream}'; then
    echo "[ERROR] Could not fast-forward the dotfiles checkout" >&2
    echo "Reconcile local commits with upstream, then run: ${DOTFILES_RUNNER:-just} sync" >&2
    echo "[RESULT] FAIL"
    exit 1
fi

args=(--mode "$mode")
[ "$verbose" != true ] || args+=(--verbose)
exec "$UPDATE_SCRIPT" "${args[@]}"
