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
