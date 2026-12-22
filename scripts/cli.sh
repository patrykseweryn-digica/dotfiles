# shellcheck shell=bash
# Shared by status and the two operations that pull before applying a plan.
parse_plan_args() {
    local command="$1" scope="" arg
    shift
    export DOTFILES_VERBOSE="${DOTFILES_VERBOSE:-0}"
    for arg in "$@"; do
        case "$arg" in
        -v | --verbose) DOTFILES_VERBOSE=1 ;;
        settings | mcp | skills | plugins | tools | apps)
            if [ -n "$scope" ]; then
                echo "[ERROR] Choose only one scope for $command" >&2
                return 1
            fi
            scope="$arg"
            ;;
        -h | --help)
            echo "Usage: $command [settings|mcp|skills|plugins|tools|apps] [--verbose|-v]"
            exit 0
            ;;
        *)
            echo "[ERROR] Unknown argument for $command: $arg" >&2
            return 1
            ;;
        esac
    done
    export DOTFILES_SCOPE="${scope:-all}"
}
