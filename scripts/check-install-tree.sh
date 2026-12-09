#!/bin/bash
# Verify install-tree.toml matches all inventories and generated artifacts.
set -euo pipefail

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tree_script="${DOTFILES_DIR}/scripts/install-tree.py"

run_tree() {
    if [ -n "${DOTFILES_PYTHON:-}" ] && [ -x "$DOTFILES_PYTHON" ]; then
        "$DOTFILES_PYTHON" "$tree_script" "$@"
    else
        uv run --no-project --script "$tree_script" "$@"
    fi
}

run_tree check
run_tree generate links --check
run_tree generate brewfile --check
