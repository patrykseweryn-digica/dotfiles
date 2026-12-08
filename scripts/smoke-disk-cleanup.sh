#!/bin/bash
# Disk space and old-version cleanup smoke test.
set -eu
DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/smoke-disk-cleanup-lib.sh
source "${DOTFILES_DIR}/scripts/smoke-disk-cleanup-lib.sh"
# shellcheck source=scripts/smoke-disk-cleanup-upgrade.sh
source "${DOTFILES_DIR}/scripts/smoke-disk-cleanup-upgrade.sh"
# shellcheck source=scripts/smoke-disk-cleanup-hold.sh
source "${DOTFILES_DIR}/scripts/smoke-disk-cleanup-hold.sh"
# shellcheck source=scripts/smoke-disk-cleanup-inspect.sh
source "${DOTFILES_DIR}/scripts/smoke-disk-cleanup-inspect.sh"
