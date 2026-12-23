#!/bin/bash
# Keep plain help available even before Python or just is installed.
set -uo pipefail
DOTFILES_DIR="${DOTFILES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=scripts/groups.sh
source "${DOTFILES_DIR}/scripts/groups.sh"

runner="${DOTFILES_RUNNER:-just}"
prefix="export "
[ "$runner" != make ] || prefix=export-
# Plain help must also work before a compatible Python is installed.
items=(
    'Sync'
    'Check for changes|status'
    'Save local changes to the repo|export'
    "  Settings|${prefix}settings"
    "  MCP servers|${prefix}mcp"
    "  Skills|${prefix}skills"
    "  Plugins|${prefix}plugins"
    "  Tools|${prefix}tools"
    'Apply repo changes|sync'
    'Setup'
    'Review install groups|groups'
    'Configure selection|configure'
    'Enable paths|enable'
    'Disable paths|disable'
    'Update installed versions|upgrade'
    'Set up or repair this machine|install'
    'Repository'
    'Run repository checks|test'
    'Rebuild architecture map|architecture'
)

title='dotfiles   ·   Start with install on a new machine'
if [ "${1:-}" != --help ] && install_tree_runtime && selection_read && summary="$(groups_view menu)"; then
    title="$summary"
    if [ "$SELECTION_MISSING" = true ]; then
        title+="   ·   New machine? Run $runner install"
    fi
    if [ -t 0 ] && [ -t 1 ] && [ -t 2 ] &&
        [ "${TERM:-dumb}" != dumb ] && [ -n "${DOTFILES_PYTHON:-}" ]; then
        "$DOTFILES_PYTHON" scripts/menu.py "${1:-$runner}" "$runner"
        result=$?
        [ "$result" = 125 ] || exit "$result"
    fi
fi

groups_colors
printf '%s%s%s\n' "$GROUPS_BOLD" "$title" "$GROUPS_RESET"
for item in "${items[@]}"; do
    IFS='|' read -r label target <<<"$item"
    if [ -z "$target" ]; then
        printf '\n%s%s%s\n' "$GROUPS_BOLD" "$label" "$GROUPS_RESET"
    else
        printf '  %-33s %s %s\n' "$label" "$runner" "$target"
    fi
done
printf '\nSingle path: %s  ·  %s\n' \
    "$(dotfiles_command enable PATH)" "$(dotfiles_command disable PATH)"
printf 'Options: install [--sudo|-s]  ·  test [--timings]  ·  architecture [--check]\n'
printf 'Scope: status, sync, upgrade [settings|mcp|skills|plugins|tools|apps] [--verbose|-v]\n'
if [ "$runner" = make ]; then
    echo "Use make groups path=PATH or make COMMAND ARGS='...'. Example: make status ARGS=--help"
else
    echo 'Use just groups PATH or just COMMAND --help.'
fi
