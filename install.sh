#!/bin/bash

# Enable shell script strictness
set -eu

# Detect if sudo is available (preserve an explicit HAS_SUDO=true|false)
case "${HAS_SUDO:-}" in
true | false) ;;
*)
    HAS_SUDO=false
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        HAS_SUDO=true
    fi
    ;;
esac
export HAS_SUDO

# Detect OS and architecture
OS="${OS:-$(uname -s)}" # "Linux" or "Darwin"
case "${DOTFILES_PLATFORM:-}" in
darwin) OS="Darwin" ;;
linux) OS="Linux" ;;
esac
ARCH="$(uname -m)" # "x86_64" or "arm64"
export ARCH
export IS_MACOS=false
export IS_LINUX=false
if [ "$OS" = "Darwin" ]; then
    IS_MACOS=true
elif [ "$OS" = "Linux" ]; then
    IS_LINUX=true
fi

# Installation directory for user-local installs
INSTALL_DIR="${HOME}/.local"
BIN_DIR="${INSTALL_DIR}/bin"
OPT_DIR="${INSTALL_DIR}/opt"

# Source installation modules
DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_TEMPLATE="${DOTFILES_DIR}/.env.example"
ENV_FILE="${DOTFILES_ENV_FILE:-${DOTFILES_DIR}/.env}"

# shellcheck source=scripts/managed-links.sh
source "${DOTFILES_DIR}/scripts/managed-links.sh"
# shellcheck source=scripts/work-identity.sh
source "${DOTFILES_DIR}/scripts/work-identity.sh"

ensure_install_dirs() {
    mkdir -p "${BIN_DIR}" "${OPT_DIR}"

    if [[ ":$PATH:" != *":${BIN_DIR}:"* ]]; then
        export PATH="${BIN_DIR}:${PATH}"
    fi
}

ensure_env_file() {
    if [ ! -f "$ENV_TEMPLATE" ]; then
        echo "[ERROR] Missing environment template at $ENV_TEMPLATE" >&2
        exit 1
    fi

    if [ ! -f "$ENV_FILE" ]; then
        cp "$ENV_TEMPLATE" "$ENV_FILE"
        echo "[INFO] Created $ENV_FILE from template"
    fi
}

load_env() {
    ensure_env_file

    if [ ! -f "$ENV_FILE" ]; then
        echo "[ERROR] Environment file $ENV_FILE not found" >&2
        exit 1
    fi

    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a

    if [ -z "${EMAIL:-}" ]; then
        echo "[ERROR] EMAIL is not set in $ENV_FILE" >&2
        exit 1
    fi

    if [ -z "${EDITOR:-}" ]; then
        EDITOR="vim"
    fi

    export EMAIL
    if [ -n "${WORK_EMAIL:-}" ]; then
        export WORK_EMAIL
    fi
    export EDITOR
    echo "[INFO] Loaded environment from $ENV_FILE"
}

DEBUG=false

usage() {
    echo "Usage: $0 [--sudo] [--debug]"
    echo
    echo "  --sudo, -s     Force enable sudo (skip auto-detection)"
    echo "  --debug        Enable verbose shell tracing"
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
        -s | --sudo)
            HAS_SUDO=true
            export HAS_SUDO
            ;;
        --debug)
            DEBUG=true
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
        esac
        shift
    done
}

deploy_symlink_target() {
    local source_path="$1"
    local target_path="$2"
    local target_dir="${target_path%/*}"

    [ -d "$target_dir" ] || mkdir -p "$target_dir"
    link_file "$source_path" "$target_path"
}

deploy_plain_absent_target() {
    local target_path="$1"

    if [ -L "$target_path" ]; then
        rm "$target_path"
        echo "[INFO] Removed legacy symlink: $target_path"
    fi
}

RUN_STEP_RESULTS=()
LAST_RUN_STEP_STATUS=0

record_step_result() {
    local label="$1"
    local result="$2"

    RUN_STEP_RESULTS+=("${result}|${label}")
}

print_step_summary() {
    local result label

    echo "[INFO] Installation step summary:"
    for entry in "${RUN_STEP_RESULTS[@]}"; do
        IFS='|' read -r result label <<<"$entry"
        echo "[INFO]   ${result}: ${label}"
    done
}

run_required_step() {
    local label="$1"
    shift

    echo "[INFO] Running required step: ${label}"
    set +e
    (
        set -e
        "$@"
    )
    LAST_RUN_STEP_STATUS=$?
    set -e

    if [ "$LAST_RUN_STEP_STATUS" -eq 0 ]; then
        record_step_result "$label" "ok"
    else
        record_step_result "$label" "failed"
        echo "[ERROR] Required step failed: ${label}" >&2
    fi

    return 0
}

# Run a step only when its install tree path is active; otherwise record the skip.
run_path_step() {
    local path="$1" kind="$2" label="$3"
    shift 3

    LAST_RUN_STEP_STATUS=0
    if ! path_active "$path"; then
        echo "[SKIP] ${label} (${path}): $(path_reason "$path")"
        record_step_result "$label" "skipped (${path})"
        return 0
    fi
    "run_${kind}_step" "$label" "$@"
}

run_optional_step() {
    local label="$1"
    shift

    echo "[INFO] Running optional step: ${label}"
    set +e
    (
        set -e
        "$@"
    )
    LAST_RUN_STEP_STATUS=$?
    set -e

    if [ "$LAST_RUN_STEP_STATUS" -eq 0 ]; then
        record_step_result "$label" "ok"
    else
        record_step_result "$label" "failed"
        OPTIONAL_STEP_FAILED=true
        echo "[WARN] Optional step failed: ${label}"
    fi

    return 0
}

for module in "${DOTFILES_DIR}/bootstrap.d"/*.sh; do
    if [ -f "$module" ]; then
        # shellcheck source=/dev/null
        source "$module"
    fi
done

setup_repo_git() {
    if [ ! -e "${DOTFILES_DIR}/.git" ]; then
        echo "[INFO] Skipping repository Git settings: not a Git checkout"
        return 0
    fi

    # Preserve published commits when combining the two remote histories.
    git -C "$DOTFILES_DIR" config --local pull.rebase false
    git -C "$DOTFILES_DIR" config --local branch.master.rebase false
}

# Shims are banned. prek registers a Git config hook on Git 2.54 or newer and
# writes a hook shim only on older Git, but it updates an existing shim in
# place. Drop any generated shim and restore the user's hook it moved aside,
# so prek decides again and the checks never run twice.
install_git_hooks() {
    local hook
    hook="$(git -C "$DOTFILES_DIR" rev-parse --path-format=absolute \
        --git-path hooks/pre-commit)" || return 1
    if grep -qsE '^# File generated by (pre-commit|prek):' "$hook"; then
        rm -f "$hook"
        if [ -e "${hook}.legacy" ]; then
            mv "${hook}.legacy" "$hook" || return 1
        fi
    fi
    prek --cd "$DOTFILES_DIR" install -c .pre-commit-config.yaml
}

# The retired directory link would redirect variant and work writes into Git.
prepare_git_config_dir() {
    local dir="$HOME/.config/git" backup
    [ -L "$dir" ] || return 0
    path_active git/config || path_active work/identity || return 0
    if [ ! "$dir" -ef "$DOTFILES_DIR/config/git" ]; then
        echo "[ERROR] Refusing to replace unrelated directory link: $dir" >&2
        return 1
    fi
    mkdir -p "$HOME/.dotfiles-backup" || return 1
    backup="$(mktemp -d "$HOME/.dotfiles-backup/git.XXXXXX")" || return 1
    mv "$dir" "$backup/git" || return 1
    if ! mkdir "$dir"; then
        mv "$backup/git" "$dir"
        return 1
    fi
    echo "[INFO] Moved old Git directory link to $backup/git"
}

update_managed_links() {
    local rows source_path target_path

    ensure_install_dirs
    rows="$(managed_link_rows)" || return 1
    [ -n "$rows" ] || return 0
    prepare_git_config_dir || return 1
    while IFS='|' read -r source_path target_path; do
        deploy_symlink_target "$source_path" "$target_path" || return 1
    done <<<"$rows"
}

install_developer_tools() {
    "$DOTFILES_DIR/scripts/agent-tools.sh" install
}

# Merge local agent app settings after tool installation.
configure_agent_apps() {
    if path_active agents/tools/no-mistakes; then
        uv run --no-project --script "$DOTFILES_DIR/scripts/no-mistakes-config.py"
    fi
    if path_active agents/tools/herdr; then
        uv run --no-project --script "$DOTFILES_DIR/scripts/herdr-config.py"
    fi
}

# Sync shared agent config plus tool-specific adapters.
sync_agent_config() {
    "$DOTFILES_DIR/sync-agents.sh" install
}

# Setup and link configuration files
setup_dotfiles() {
    local has_agent_sync=false

    echo "[INFO] Setting up dotfile configurations..."
    paths_load || return 1
    if path_active agents/config || path_active agents/skills ||
        path_active agents/plugins || path_active agents/mcp; then
        has_agent_sync=true
    else
        echo "[SKIP] agent config (agents): not selected"
    fi

    # Fail on dispatch conflicts before changing unrelated configuration.
    if path_active agents/firstmate; then
        setup_firstmate || return $?
    else
        echo "[SKIP] Firstmate setup (agents/firstmate): $(path_reason agents/firstmate)"
    fi
    ensure_install_dirs
    if path_active agents/tools/no-mistakes || path_active agents/tools/herdr; then
        # The update workflow also merges these settings.
        configure_agent_apps || return 1
    fi
    if path_active agents/harness/claude-code &&
        { path_active agents/config/claude || path_active agents/skills ||
            path_active agents/plugins; }; then
        mkdir -p "${HOME}/.claude/plugins" "${HOME}/.claude/output-styles" \
            "${HOME}/.claude/skills"
    fi
    if path_active agents/skills; then
        mkdir -p "${HOME}/.agents/skills"
    fi
    if path_active agents/config/codex; then
        mkdir -p "${HOME}/.codex"
    fi
    if path_active agents/config/summarize; then
        mkdir -p "${HOME}/.summarize"
    fi
    update_managed_links || return 1
    work_identity_apply_git || return 1
    configure_mise_env_profile || return 1
    configure_ssh_auto_zsh || return 1
    if path_active agents/config/claude; then
        deploy_plain_absent_target "$HOME/.claude/settings.json"
    fi

    # Link bin scripts
    for script in "$DOTFILES_DIR/bin"/*; do
        [ -f "$script" ] || continue
        chmod +x "$script"
        deploy_symlink_target "$script" "${BIN_DIR}/$(basename "$script")"
    done

    if [ "$has_agent_sync" = true ]; then
        sync_agent_config || return 1
    fi

    echo "[INFO] Using environment variables defined in $ENV_FILE"

    # Source aliases
    if [ -f "$DOTFILES_DIR/.aliases" ]; then
        source "$DOTFILES_DIR/.aliases"
        echo "[INFO] Loaded aliases"
    else
        echo "[WARN] Aliases file not found"
    fi

    # Setup SSH key
    if [ "${DOTFILES_SKIP_SSH:-false}" = true ]; then
        echo "[INFO] Skipping SSH setup"
    elif [ -f "$DOTFILES_DIR/ssh.sh" ]; then
        echo "[INFO] Setting up SSH key..."
        if path_active work/identity; then
            "$DOTFILES_DIR/ssh.sh" "$EMAIL" "$WORK_EMAIL"
        else
            "$DOTFILES_DIR/ssh.sh" "$EMAIL"
        fi
    else
        echo "[WARN] ssh.sh script not found"
    fi
}

# The resolver has narrowed every adapter to the newly enabled paths.
install_enabled_paths() {
    local scope
    for scope in core agent; do
        if jq -e --arg scope "$scope" --argjson resolved "$DOTFILES_RESOLVED_JSON" '
            '"$TOOL_TREE_JQ"'
            any(.tools[]; (.scope // "agent") == $scope and tool_active)
        ' "$DOTFILES_DIR/.agents/tool-versions.json" >/dev/null; then
            case "$scope" in
            core) "$DOTFILES_DIR/scripts/core-tools.sh" install || return 1 ;;
            agent) install_developer_tools || return 1 ;;
            esac
        else
            [ "$?" = 1 ] || return 1
        fi
    done
    if path_active apps; then
        install_macos_apps || return 1
    elif path_active editors/vscode/extensions; then
        install_vscode_extensions || return 1
    fi
    ! path_active editors/obsidian || install_obsidian_settings || return 1
    ! path_active agents/firstmate || setup_firstmate || return 1
    ! path_active dev/hooks/repository || install_git_hooks || return 1
    update_managed_links || return 1
    ! path_active work/identity || work_identity_apply_all || return 1
    configure_agent_apps || return 1
    if path_active agents/config || path_active agents/skills ||
        path_active agents/plugins || path_active agents/mcp; then
        sync_agent_config || return 1
    fi
    echo "[INFO] Enabled paths installed."
}

# Main installation flow
main() {
    parse_args "$@"

    if [ "$DEBUG" = true ]; then
        set -x
    fi

    load_env
    # The selection resolver needs Python 3.11 or uv. A new machine without
    # either gets uv first; this is the only change before validation.
    if ! install_tree_runtime; then
        echo "[INFO] Installing uv to read the install tree"
        install_uv || return 1
        export PATH="${HOME}/.local/bin:${PATH}"
    fi
    # On first install (missing DOTFILES_SELECTION), choose a selection before
    # any machine change.
    selection_first_install || return 1
    paths_init_shared_cache || return 1
    trap 'paths_cleanup_shared_cache' EXIT
    paths_load || return 1
    groups_export_cache
    check_link_worktrees || return 1
    work_identity_require_email || return 1
    if [ -n "${DOTFILES_ENABLE_BEFORE+x}" ]; then
        install_enabled_paths
        return $?
    fi
    ensure_install_dirs
    setup_repo_git

    echo "[INFO] Starting dotfiles installation..."
    echo "[INFO] Sudo available: ${HAS_SUDO}"
    echo "[INFO] Install directory: ${INSTALL_DIR}"
    echo "[INFO] Selection: ${DOTFILES_SELECTION_VALUE:-default selection}"
    RUN_STEP_RESULTS=()
    OPTIONAL_STEP_FAILED=false

    # Install tools. Required steps abort; optional failures are summarized.
    run_path_step cli/utils/jq required "jq" ensure_jq
    if [ "$LAST_RUN_STEP_STATUS" -ne 0 ]; then
        print_step_summary
        return "$LAST_RUN_STEP_STATUS"
    fi
    run_path_step dev/runtimes/uv optional "uv" install_uv
    if [[ ":$PATH:" != *":${HOME}/.local/bin:"* ]]; then
        export PATH="${HOME}/.local/bin:${PATH}"
    fi
    run_path_step shell/zsh/zsh required "zsh" install_zsh
    if [ "$LAST_RUN_STEP_STATUS" -ne 0 ]; then
        print_step_summary
        return "$LAST_RUN_STEP_STATUS"
    fi
    run_path_step shell/zsh/oh-my-zsh optional "Oh My Zsh" install_oh_my_zsh
    run_optional_step "CLI tools" install_tools
    run_path_step shell/terminal/fonts optional "fonts" install_fonts
    run_path_step dev/runtimes/node required "mise and Node.js LTS" install_node
    if [ "$LAST_RUN_STEP_STATUS" -ne 0 ]; then
        print_step_summary
        return "$LAST_RUN_STEP_STATUS"
    fi
    if path_active dev/runtimes/node; then
        # Step helpers use subshells; activate Node here for all CLIs.
        activate_node || {
            local status=$?
            record_step_result "Node activation" "failed"
            print_step_summary
            return "$status"
        }
    fi
    run_optional_step "developer tools" install_developer_tools
    run_path_step shell/terminal/gnome-terminal optional "terminal colors" install_terminal_colors
    run_path_step editors/obsidian optional "Obsidian settings" install_obsidian_settings
    if declare -f install_macos_apps >/dev/null 2>&1; then
        run_path_step apps optional "macOS apps" install_macos_apps
    fi

    # Setup dotfile configurations
    run_required_step "dotfile links" setup_dotfiles
    if [ "$LAST_RUN_STEP_STATUS" -ne 0 ]; then
        print_step_summary
        return "$LAST_RUN_STEP_STATUS"
    fi
    run_path_step shell/tmux/plugins optional "tmux plugins" install_tmux_plugins

    if ! path_active dev/hooks/repository; then
        run_path_step dev/hooks/repository optional "prek Git hooks" install_git_hooks
    elif prek --version >/dev/null 2>&1; then
        echo "[INFO] Installing prek Git hooks..."
        run_path_step dev/hooks/repository optional "prek Git hooks" install_git_hooks
    fi

    print_step_summary
    if [ "$OPTIONAL_STEP_FAILED" = true ]; then
        echo "[ERROR] Installation incomplete. Review the failed steps above." >&2
        return 1
    fi
    echo "[INFO] Installation complete!"
    if [ -n "${ZSH_VERSION:-}" ]; then
        echo "[INFO] Please restart your shell or run: source ~/.zshrc"
    else
        echo "[INFO] Please restart your shell or run: exec zsh -l"
    fi
    suggest_just
}

# Make installs no just. PyPI also has an unrelated package named just.
suggest_just() {
    [ "${DOTFILES_RUNNER:-just}" = make ] && path_active cli/utils/just || return 0
    [[ "$(just --version 2>/dev/null)" != "just "[0-9]* ]] || return 0
    echo "[INFO] To use just instead of make, run: uv tool install rust-just"
    if command -v just >/dev/null 2>&1; then
        echo "[WARN] $(command -v just) is not the just command runner. If uv installed it, first run: uv tool uninstall just"
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
