#!/bin/bash
# Test public commands with real selection rules and no live installers.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home" DOTFILES_ENV_FILE="$scratch/env"
export HAS_SUDO=false DOTFILES_PLATFORM=linux DOTFILES_SCREEN=no
mkdir -p "$HOME" "$scratch/repo/scripts"
cd "$scratch/repo"
cp "$root"/{Makefile,justfile,.env.example} .
cp "$root/install.sh" installer.sh
ln -s "$root"/scripts/{groups.sh,managed-links.sh,work-identity.sh,install-tree.py} scripts/
cat >install.sh <<'EOF'
#!/bin/bash
source ./installer.sh
ensure_jq() { return "${JQ_EXIT:-0}"; }
install_tools() { return "${TOOLS_EXIT:-0}"; }
install_uv() { :; }
install_zsh() { :; }
install_oh_my_zsh() { :; }
install_node() { :; }
activate_node() { :; }
install_developer_tools() { :; }
install_tmux_plugins() { :; }
setup_dotfiles() { echo "Reached setup"; }
main "$@"
EOF
chmod +x install.sh
printf 'EMAIL=test@example.org\nDOTFILES_SELECTION=dev/hooks/repository\n' >"$DOTFILES_ENV_FILE"

for runner in make just; do
    command -v "$runner" >/dev/null || continue
    output="$("$runner" install)"
    [[ "$output" == *"Installation complete!"* ]]
    [[ "$output" == *"needs a screen"* && "$output" == *"requires dev/hooks/prek"* ]]
    if output="$(TOOLS_EXIT=42 "$runner" install 2>&1)"; then exit 1; fi
    [[ "$output" == *"Reached setup"* && "$output" == *"failed: CLI tools"* ]]
    [[ "$output" == *"Installation incomplete"* && "$output" != *"Installation complete!"* ]]
    if output="$(JQ_EXIT=43 "$runner" install 2>&1)"; then exit 1; fi
    [[ "$output" == *"failed: jq"* && "$output" != *"Running optional step"* ]]
    [[ "$output" != *"Reached setup"* && "$output" != *"Installation complete!"* ]]
done

# Exercise the real entry points against a separate, offline Git checkout.
cd "$root"
export DOTFILES_DIR="$scratch/checkout" EXPORT_GIT_DIR="$scratch/checkout"
export STATE_PLAN="$scratch/plan" UPDATE_SCRIPT="$scratch/apply"
git init -q "$DOTFILES_DIR"
printf 'base\n' >"$DOTFILES_DIR/tracked"
touch "$DOTFILES_DIR/unchanged"
git -C "$DOTFILES_DIR" add .
git -C "$DOTFILES_DIR" -c user.name=test -c user.email=test@example.org commit -qm base
printf '#!/bin/bash\ntouch "%s/applied"\n' "$scratch" >"$UPDATE_SCRIPT"
chmod +x "$UPDATE_SCRIPT"
printf '#!/bin/bash\ncat "%s/rows"\n' "$scratch" >"$scratch/plan"
chmod +x "$scratch/plan"
check_status() {
    DOTFILES_RUNNER='make' DOTFILES_VERBOSE=0 "$root/scripts/doctor.sh" "$@"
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

printf 'UPDATE\tshell\tupdate\tDrift\n' >"$scratch/rows"
for state in unstaged staged untracked; do
    case "$state" in
    unstaged) echo change >>"$DOTFILES_DIR/tracked" ;;
    staged) git -C "$DOTFILES_DIR" add tracked ;;
    untracked)
        git -C "$DOTFILES_DIR" restore --staged --worktree tracked
        echo change >"$DOTFILES_DIR/new"
        ;;
    esac
    # Change inode without changing content: a normal git status refreshes the index.
    rm "$DOTFILES_DIR/unchanged"
    touch "$DOTFILES_DIR/unchanged"
    cp "$DOTFILES_DIR/.git/index" "$scratch/index"
    cp "$DOTFILES_DIR/tracked" "$scratch/expected"
    for runner in make just; do
        command -v "$runner" >/dev/null || continue
        summary="$("$runner" status)"
        [[ "$summary" == *"Drift"* && "$summary" == *"Next: git status"* ]]
        [[ "$summary" != *"Next: $runner sync"* ]]
        for action in sync upgrade export; do
            if output="$("$runner" "$action" </dev/null 2>&1)"; then exit 1; fi
            [[ "$output" == *"git status"* && "$output" == *"commit"* && "$output" == *"stash"* ]]
            [[ "$output" != *"or export"* ]]
        done
    done
    cmp "$scratch/index" "$DOTFILES_DIR/.git/index"
    cmp "$scratch/expected" "$DOTFILES_DIR/tracked"
    [ ! -e "$scratch/applied" ] && [ ! -e "$DOTFILES_DIR/.git/FETCH_HEAD" ] || exit 1
done
grep -qx change "$DOTFILES_DIR/new"
printf 'EXPORT\tplugins\texport\tNew plugin\n' >>"$scratch/rows"
[[ "$(check_status)" == *"Next: git status"* ]]
printf 'PASS\ttools\tnone\tOK\n' >"$scratch/rows"
[[ "$(check_status)" == *"No action needed"* ]]
