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
env -i PATH="$PATH" bash "$DOTFILES_DIR/scripts/check-cli.sh"

# Exercise real planning and deployment without touching the user's checkout or HOME.
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home" DOTFILES_ENV_FILE="$scratch/env"
# Both runners must keep help usable in pipes. A mixed plan must not
# send the user straight to sync before reviewing portable additions.
menu="$(DOTFILES_RUNNER='just' bash "$DOTFILES_DIR/scripts/menu.sh")"
[[ "$menu" == *"just configure"* && "$menu" == *"just export skills"* ]]
menu="$(DOTFILES_RUNNER='make' bash "$DOTFILES_DIR/scripts/menu.sh")"
[[ "$menu" == *"make configure"* && "$menu" == *"make export-skills"* ]]
printf '#!/bin/bash\ncat "%s/rows"\n' "$scratch" >"$scratch/plan"
chmod +x "$scratch/plan"
check_status() {
    STATE_PLAN="$scratch/plan" DOTFILES_RUNNER='make' DOTFILES_VERBOSE=0 "$DOTFILES_DIR/scripts/doctor.sh" "$@"
}
printf 'PASS\ttools\tnone\tOK\nSKIP\tapps\tnone\tLinux only\n' >"$scratch/rows"
summary="$(check_status)"
[[ "$summary" == *"No action needed"* && "$summary" != *"[PASS]"* && "$summary" != *"[SKIP]"* ]]
details="$(check_status --verbose)"
[[ "$details" == *"[PASS] tools:"* && "$details" == *"[SKIP] apps:"* ]]
printf 'UPDATE\tshell\tupdate\tDrift\n' >>"$scratch/rows"
[[ "$(check_status)" == *"Next: make sync"* ]]
printf 'EXPORT\tplugins\texport\tNew plugin\n' >>"$scratch/rows"
summary="$(check_status)"
[[ "$summary" == *"Next: make export"* && "$summary" != *"make sync"* ]]
printf 'FAIL\twork\tnone\tMissing setting\n' >>"$scratch/rows"
if summary="$(check_status)"; then exit 1; fi
[[ "$summary" == *"[FAIL] work:"* && "$summary" != *"Next: make export"* ]]

export MANAGED_LINKS_FILE="$scratch/links.json"
jq '{links: [.links[] | select(.target | startswith(".config/git/"))]}' \
    "$DOTFILES_DIR/config/managed-links.json" >"$MANAGED_LINKS_FILE"
# shellcheck source=install.sh
source "$DOTFILES_DIR/install.sh"
install_tree_ensure_python
# shellcheck source=scripts/operation.sh
source "$DOTFILES_DIR/scripts/operation.sh"
# shellcheck source=scripts/sync-report.sh
source "$DOTFILES_DIR/scripts/sync-report.sh"
DOTFILES_DIR="$scratch/repo"
repo_git="$DOTFILES_DIR/config/git"
live="$HOME/.config/git"
mkdir -p "$HOME/.config" "$repo_git/variants/laptop"
touch "$repo_git"/{config,config-personal,ignore} "$repo_git/variants/laptop/ignore"
printf '[user]\n\temail = template\n' >"$repo_git/config-work"
# A failed backup must leave the original intact. Never log either file.
printf 'local-marker-203\n' >"$scratch/original"
printf 'repo-marker-203\n' >"$scratch/source"
cp "$scratch/original" "$HOME/example"
if (cp() { return 1; }; link_file "$scratch/source" "$HOME/example"); then exit 1; fi
cmp "$scratch/original" "$HOME/example"
export DOTFILES_OPERATION_LOG="$scratch/operations"
deploy_symlink_target "$scratch/source" "$HOME/example" >"$scratch/out" 2>"$scratch/err"
DOTFILES_VERBOSE=1 process_phase_output links 0 0 "$scratch/out" "$scratch/warnings" \
    >"$scratch/verbose" 2>>"$scratch/err"
if grep -Eq '(local|repo)-marker-203' "$scratch"/{out,err,verbose,warnings,operations}; then exit 1; fi
[ "$(readlink "$HOME/example")" = "$scratch/source" ]
for saved in "$HOME"/.dotfiles-backup/example.*/example; do
    cmp "$scratch/original" "$saved"
    grep -F "$HOME/example" "$scratch/out" | grep -Fq "$saved"
    grep -Fq "$saved" "$DOTFILES_OPERATION_LOG"
done

ln -s "$repo_git" "$live"

printf 'DOTFILES_GIT_VARIANT=../git\n' >"$DOTFILES_ENV_FILE"
if update_managed_links 2>/dev/null; then exit 1; fi
[ -L "$live" ]
printf 'DOTFILES_SELECTION=work/identity,-git/config/personal\nWORK_EMAIL=test@example.org\nDOTFILES_GIT_VARIANT=laptop\n' >"$DOTFILES_ENV_FILE"
update_managed_links
work_identity_apply_git
[ ! -L "$live" ]
[ -d "$live" ]
for saved in "$HOME"/.dotfiles-backup/git.*/git; do
    [ "$(readlink "$saved")" = "$repo_git" ]
done
[ "$(readlink "$live/config")" = "$repo_git/config" ]
[ "$(readlink "$live/ignore")" = "$repo_git/variants/laptop/ignore" ]
[ ! -e "$live/config-personal" ]
[ -f "$live/includes" ]
[ ! -e "$repo_git/includes" ]
grep -q template "$repo_git/config-work"
grep -q test@example.org "$live/config-work"

printf 'DOTFILES_SELECTION=-git/config,git/config/personal\n' >"$DOTFILES_ENV_FILE"
[ "$(managed_link_rows installed)" = $'git/config/main\ngit/config/ignore' ]
[ "$(managed_link_rows)" = "$repo_git/config-personal|$live/config-personal" ]
printf 'DOTFILES_SELECTION=\n' >"$DOTFILES_ENV_FILE"
update_managed_links
for name in config config-personal ignore; do
    [ "$(readlink "$live/$name")" = "$repo_git/$name" ]
done
if install_tree select --selection= --disable git/gh >/dev/null 2>&1; then exit 1; fi
[ "$(install_tree select --selection= --disable git/config/ignore | tail -1)" = $'selection\t-git/config/ignore' ]
