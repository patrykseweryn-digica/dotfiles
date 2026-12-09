# shellcheck shell=bash
# Put real mise tool directories before shims, as `mise activate` does in an
# interactive shell, and cache a native Python >= 3.11 for child checks.
host_tools_mise="$(command -v mise 2>/dev/null || printf '%s' "${HOME}/.local/bin/mise")"
if [ -x "$host_tools_mise" ] &&
    host_tools_bins="$("$host_tools_mise" bin-paths 2>/dev/null)" &&
    [ -n "$host_tools_bins" ]; then
    PATH="$(printf '%s\n' "$host_tools_bins" | paste -sd: -):${PATH}"
    export PATH
fi
unset host_tools_mise host_tools_bins

# Print the absolute path of a host Python that reads the install tree.
host_tree_python() {
    if [ -n "${DOTFILES_PYTHON:-}" ] && [ -x "$DOTFILES_PYTHON" ]; then
        printf '%s\n' "$DOTFILES_PYTHON"
        return 0
    fi
    local candidate
    for candidate in python3.14 python3.13 python3.12 python3.11 python3; do
        candidate="$(command -v "$candidate" 2>/dev/null)" || continue
        if "$candidate" -S -c 'import tomllib' >/dev/null 2>&1; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    if command -v uv >/dev/null 2>&1; then
        candidate="$(
            uv python find --no-project --no-config --no-cache --offline \
                --no-python-downloads '>=3.11' 2>/dev/null ||
                uv python find '>=3.11' 2>/dev/null || true
        )"
        if [ -n "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi
    return 1
}

if [ -z "${DOTFILES_PYTHON:-}" ] || [ ! -x "$DOTFILES_PYTHON" ]; then
    if host_tools_python="$(host_tree_python)"; then
        DOTFILES_PYTHON="$host_tools_python"
        export DOTFILES_PYTHON
    fi
    unset host_tools_python
fi
