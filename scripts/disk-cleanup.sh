#!/bin/bash
# Disk space preflight, offline status check, and safe old-version cleanup.
# Works with Bash 3.2 (macOS) and Linux without GNU-only flags.

DISK_CLEANUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/disk-space.sh
source "${DISK_CLEANUP_DIR}/scripts/disk-space.sh"
# shellcheck source=scripts/disk-proc.sh
source "${DISK_CLEANUP_DIR}/scripts/disk-proc.sh"
# shellcheck source=scripts/disk-lsof.sh
source "${DISK_CLEANUP_DIR}/scripts/disk-lsof.sh"
# shellcheck source=scripts/disk-versions.sh
source "${DISK_CLEANUP_DIR}/scripts/disk-versions.sh"

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -euo pipefail
    # shellcheck source=scripts/operation.sh
    source "${DISK_CLEANUP_DIR}/scripts/operation.sh"
    case "${1:-}" in
    plan-disk) plan_disk_space ;;
    preflight) disk_preflight_check ;;
    cleanup) disk_cleanup_old_versions ;;
    has-old) disk_has_old_versions ;;
    *)
        echo "Usage: $0 {plan-disk|preflight|cleanup|has-old}" >&2
        exit 1
        ;;
    esac
fi
