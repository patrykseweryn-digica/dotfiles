#!/bin/bash
# Public arguments are data. Only the runner chooses the command.
usage() {
    local command="$1" options="" example="" detail
    case "$command" in
    install) options='[--sudo|-s]'; example=--sudo; detail="Install the selection. --sudo skips sudo detection." ;;
    status | sync | upgrade)
        options='[settings|mcp|skills|plugins|tools|apps] [--verbose|-v]'
        example="'tools --verbose'"
        case "$command" in
        status) detail="Compare this machine with the local repo." ;;
        sync) detail="Pull the repo and repair missing items without upgrades." ;;
        upgrade) detail="Pull the repo and upgrade selected items." ;;
        esac
        detail+=" Omit the scope for the whole selection. Use --verbose to see every check."
        ;;
    groups) options='[PATH]'; detail="Show the install tree or expand a branch." ;;
    enable) options='[PATH]'; detail="Install newly selected paths and their dependencies." ;;
    disable) options='[PATH]'; detail="Stop managing paths without removing installed items." ;;
    configure) detail="Save a selection without installing it." ;;
    export) options='[settings|mcp|skills|plugins|tools]'; example=skills; detail="Select local changes to save in the repo." ;;
    test) options='[--timings]'; example=--timings; detail="Run all checks. --timings reports the time per hook." ;;
    architecture) options='[--check]'; example=--check; detail="Rebuild the map. --check reports stale files without writing." ;;
    *) detail="List commands and options." ;;
    esac
    printf 'Usage: just %s%s\n' "$command" "${options:+ $options}"
    case "$options" in
    '[PATH]') printf '       make %s [path=PATH]\n' "$command" ;;
    '') printf '       make %s\n' "$command" ;;
    *) printf 'Example: make %s ARGS=%s\n' "$command" "$example" ;;
    esac
    echo "$detail"
}

# Shared by status and the two operations that pull before applying a plan.
parse_plan_args() {
    local command="$1" scope="" arg help=false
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
        -h | --help) help=true ;;
        *)
            echo "[ERROR] Unknown argument for $command: $arg" >&2
            return 1
            ;;
        esac
    done
    if [ "$help" = true ]; then
        usage "$command"
        exit 0
    fi
    export DOTFILES_SCOPE="${scope:-all}"
}

# doctor and sync-local source the plan parser above.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0; fi
set -euo pipefail

command="$1"
shift
if [ "${DOTFILES_RUNNER:-just}" = make ]; then
    if [ -n "${path:-}" ]; then
        case "$command:${ARGS:-}" in
        groups: | enable: | disable:) set -- "$path" ;;
        *)
            echo "[ERROR] Use path= only with groups, enable or disable, without ARGS." >&2
            exit 1
            ;;
        esac
    elif [ -n "${ARGS:-}" ]; then
        # Split on whitespace only. Never expand globs or evaluate shell syntax.
        set -f
        # shellcheck disable=SC2086
        set -- $ARGS
        if [ "$command" = menu ] || [ "$#" -eq 0 ]; then
            echo "[ERROR] Expected a command and non-empty arguments." >&2
            exit 1
        fi
    fi
    unset ARGS path
fi

case "$command" in
export-*)
    if [ "$#" -eq 0 ]; then
        set -- "${command#export-}"
    elif [ "$#" -ne 1 ] || { [ "$1" != -h ] && [ "$1" != --help ]; }; then
        echo "[ERROR] $command already selects a category." >&2
        exit 1
    fi
    command="export"
    ;;
esac

case "$command" in
status) exec ./scripts/doctor.sh "$@" ;;
sync) exec ./scripts/sync-local.sh sync "$@" ;;
upgrade) exec ./scripts/sync-local.sh upgrade "$@" ;;
esac

if [ "$#" -eq 1 ] && { [ "$1" = -h ] || [ "$1" = --help ]; }; then
    usage "$command"
    exit 0
fi
case "$command:$#:${1:-}" in
menu:1:*) exec bash scripts/menu.sh "$1" ;;
help:0:) exec bash scripts/menu.sh --help ;;
install:0: | install:1:--sudo | install:1:-s) exec ./install.sh "$@" ;;
configure:0:) exec bash scripts/groups.sh configure ;;
groups:0: | groups:1:[[:alnum:]]*) exec bash scripts/groups.sh show "$@" ;;
enable:0: | enable:1:[[:alnum:]]*) exec bash scripts/groups.sh enable "$@" ;;
disable:0: | disable:1:[[:alnum:]]*) exec bash scripts/groups.sh disable "$@" ;;
export:0: | export:1:settings | export:1:mcp | export:1:skills | export:1:plugins | export:1:tools)
    exec "${SYNC_AGENTS:-./sync-agents.sh}" export "$@" ;;
test:0: | test:1:--timings) exec bash scripts/test.sh "$@" ;;
architecture:0: | architecture:1:--check) exec python3 scripts/build-architecture.py "$@" ;;
*)
    echo "[ERROR] Invalid arguments for $command: $*" >&2
    usage "$command" >&2
    exit 1
    ;;
esac
