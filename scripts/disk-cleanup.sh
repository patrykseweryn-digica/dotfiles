#!/bin/bash
# Old managed tool version cleanup.
# Works with Bash 3.2 (macOS) and Linux without GNU-only flags.

DISK_CLEANUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

disk_cleanup_dotfiles_dir() {
    printf '%s\n' "${DOTFILES_DIR:-$DISK_CLEANUP_DIR}"
}

disk_cleanup_tool_inventory() {
    local root candidate
    if [ -n "${TOOL_INVENTORY:-}" ] && [ -f "$TOOL_INVENTORY" ]; then
        printf '%s\n' "$TOOL_INVENTORY"
        return 0
    fi
    root="$(disk_cleanup_dotfiles_dir)"
    candidate="${root}/.agents/tool-versions.json"
    if [ -f "$candidate" ]; then
        printf '%s\n' "$candidate"
    else
        printf '%s\n' "${DISK_CLEANUP_DIR}/.agents/tool-versions.json"
    fi
}

disk_cleanup_record_failure() {
    if declare -F operation_record_failure >/dev/null 2>&1; then
        operation_record_failure "$@"
    fi
}

disk_cleanup_record_change() {
    if declare -F operation_record_change >/dev/null 2>&1; then
        operation_record_change "$@"
    fi
}

disk_canonical_path() {
    local target="$1" depth=0 link dir base
    [ -n "$target" ] || return 1
    while [ -L "$target" ]; do
        depth=$((depth + 1))
        [ "$depth" -le 40 ] || return 1
        link="$(readlink "$target")" || return 1
        case "$link" in
        /*) target="$link" ;;
        *) target="$(dirname "$target")/${link}" ;;
        esac
    done
    if [ -d "$target" ]; then
        (cd -P "$target" 2>/dev/null && pwd -P)
        return $?
    fi
    dir="$(dirname "$target")"
    base="$(basename "$target")"
    dir="$(cd -P "$dir" 2>/dev/null && pwd -P)" || return 1
    if [ "$dir" = "/" ]; then
        printf '/%s\n' "$base"
    else
        printf '%s/%s\n' "$dir" "$base"
    fi
}

# True when DIR contains at least one child directory.
disk_dir_has_subdirs() {
    local dir="$1" child
    [ -d "$dir" ] || return 1
    for child in "$dir"/*; do
        [ -d "$child" ] && return 0
    done
    return 1
}

# shellcheck source=scripts/disk-versions.sh
source "${DISK_CLEANUP_DIR}/scripts/disk-versions.sh"

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -euo pipefail
    # shellcheck source=scripts/operation.sh
    source "${DISK_CLEANUP_DIR}/scripts/operation.sh"
    DOTFILES_DIR="$DISK_CLEANUP_DIR"
    source "$DOTFILES_DIR/scripts/groups.sh"
    paths_load
    case "${1:-}" in
    cleanup) disk_cleanup_old_versions ;;
    has-old) disk_has_old_versions ;;
    *)
        echo "Usage: $0 {cleanup|has-old}" >&2
        exit 1
        ;;
    esac
fi
