#!/bin/bash
# Keep plain help available even before Python or just is installed.
set -uo pipefail
DOTFILES_DIR="${DOTFILES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=scripts/groups.sh
source "${DOTFILES_DIR}/scripts/groups.sh"

runner="${DOTFILES_RUNNER:-just}"
prefix="export "
[ "$runner" != make ] || prefix=export-
# Section headings and task | target | effect. Both views use this list.
items=(
    'Inspect'
    'Check this machine|status|Compare with the local repo. No writes or network access.'
    'Inspect install groups|groups|Show the install tree and explain skipped items.'
    'Repository → Machine'
    'Set up or repair machine|install|Install the selection and configure links, SSH and hooks.'
    'Apply repo changes|sync|Pull from a clean checkout. Install missing tools without upgrades.'
    'Sync and upgrade tools|upgrade|Sync, then upgrade tools, apps, Pi packages, skills and plugins.'
    'Machine → Repository'
    'Save local additions|export|Review changes in a clean checkout. No commit or push.'
    "Choose settings to save|${prefix}settings|Select settings from Codex, Claude Code and Pi."
    "Choose MCP servers to save|${prefix}mcp|Select new portable MCP servers."
    "Choose skills to save|${prefix}skills|Choose global skill changes to record in the repo."
    "Choose plugins to save|${prefix}plugins|Select plugins and their marketplaces."
    "Choose tools to save|${prefix}tools|Select recognized global npm commands."
    'Manage'
    'Choose what to install|configure|Review and save the selection. This does not run install.'
    'Enable paths|enable|Install newly selected paths and their dependencies.'
    'Disable paths|disable|Keep installed items but stop managing them.'
    'Developer commands'
    'Run repository checks|test|Run all pre-commit checks. This may install test dependencies.'
    'Rebuild architecture map|architecture|Rewrite the architecture SVG and JSON in the repo.'
)

title='dotfiles   ·   Start with install on a new machine'
if [ "${1:-}" != --help ] && install_tree_runtime && selection_read && summary="$(groups_view menu)"; then
    title="$summary"
    if [ "$SELECTION_MISSING" = true ]; then
        title+="   ·   New machine? Run $runner install"
    fi
    if [ -t 0 ] && [ -t 1 ] && [ -t 2 ] &&
        [ "${TERM:-dumb}" != dumb ] && [ -n "${DOTFILES_PYTHON:-}" ]; then
        "$DOTFILES_PYTHON" scripts/menu.py "${1:-$runner}" "$runner" "$title" "${items[@]}"
        result=$?
        [ "$result" = 125 ] || exit "$result"
    fi
fi

groups_colors
printf '%s%s%s\n' "$GROUPS_BOLD" "$title" "$GROUPS_RESET"
for item in "${items[@]}"; do
    IFS='|' read -r label target _ <<<"$item"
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
