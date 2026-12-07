# shellcheck shell=bash
# Smoke tests replace HOME. A mise shim then searches the test HOME, finds no
# tools and fails. Put the real tool directories before the shims, as
# `mise activate` does in an interactive shell. Source this before HOME changes.
host_tools_mise="$(command -v mise 2>/dev/null || printf '%s' "${HOME}/.local/bin/mise")"
if [ -x "$host_tools_mise" ] &&
    host_tools_bins="$("$host_tools_mise" bin-paths 2>/dev/null)" &&
    [ -n "$host_tools_bins" ]; then
    PATH="$(printf '%s\n' "$host_tools_bins" | paste -sd: -):${PATH}"
    export PATH
fi
unset host_tools_mise host_tools_bins

# Print the absolute path of a host Python that reads the install tree.
smoke_tree_python() {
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

# Cache a native Python >= 3.11 once for this test run and all child processes.
if [ -z "${DOTFILES_PYTHON:-}" ] || [ ! -x "$DOTFILES_PYTHON" ]; then
    if host_tools_python="$(smoke_tree_python)"; then
        DOTFILES_PYTHON="$host_tools_python"
        export DOTFILES_PYTHON
    fi
    unset host_tools_python
fi

# Smoke tests drive the public interface through just. A machine without just
# uses GNU Make, which runs the same scripts. Set SMOKE_RUNNER to choose one.
if [ -z "${SMOKE_RUNNER:-}" ]; then
    SMOKE_RUNNER="make"
    ! command -v just >/dev/null 2>&1 || SMOKE_RUNNER="just"
fi
case "$SMOKE_RUNNER" in
just | make) ;;
*)
    echo "[ERROR] SMOKE_RUNNER must be just or make; found '${SMOKE_RUNNER}'" >&2
    exit 1
    ;;
esac
SMOKE_RUNNER_BIN="$(command -v "$SMOKE_RUNNER")" || {
    echo "[ERROR] smoke tests need just or make" >&2
    exit 1
}

# Set PUBLIC_RECIPE to the command that runs a recipe of the checkout in DIR.
# Append the recipe: "${PUBLIC_RECIPE[@]}" sync. It also works after env.
# shellcheck disable=SC2034 # The sourcing smoke test reads PUBLIC_RECIPE.
public_recipe_command() {
    if [ "$SMOKE_RUNNER" = just ]; then
        PUBLIC_RECIPE=("$SMOKE_RUNNER_BIN" --justfile "$1/justfile")
    else
        PUBLIC_RECIPE=("$SMOKE_RUNNER_BIN" --no-print-directory -C "$1")
    fi
}

# Tests narrow PATH to stubs and SMOKE_BASE_PATH. Ubuntu 22.04 ships jq 1.6 in
# /usr/bin, about ten times slower per call, and Python 3.10, which cannot
# read the install tree. Call this after creating the test scratch directory:
# it links only the host jq and a Python 3.11 or newer there, before
# /usr/bin:/bin.
set_smoke_base_path() {
    local jq_dir="$1/host-jq" jq_bin python_bin version
    jq_bin="$(command -v jq 2>/dev/null || true)"
    mkdir -p "$jq_dir"
    [ -z "$jq_bin" ] || ln -sf "$jq_bin" "${jq_dir}/jq"
    python_bin="$(smoke_tree_python)" || {
        echo "[ERROR] smoke tests need Python 3.11 or newer, or uv" >&2
        exit 1
    }
    DOTFILES_PYTHON="$python_bin"
    export DOTFILES_PYTHON
    ln -sf "$python_bin" "${jq_dir}/python3"
    SMOKE_BASE_PATH="${jq_dir}:/usr/bin:/bin"
    export SMOKE_BASE_PATH
    version="$(PATH="$SMOKE_BASE_PATH" jq --version 2>/dev/null || true)"
    version="${version#jq-}"
    if [ "$(printf '1.7\n%s\n' "$version" | sort -V | head -n 1)" != 1.7 ]; then
        echo "[ERROR] smoke tests need jq 1.7 or newer in narrowed PATH; found '${version}'" >&2
        exit 1
    fi
}

# Select every top-level group, so that agent sync keeps every element of
# the test inventories. Write the env file in DIR and export its path.
use_full_selection() {
    DOTFILES_ENV_FILE="$1/all.env"
    export DOTFILES_ENV_FILE
    printf 'WORK_EMAIL=work@example.com\nDOTFILES_SELECTION=editors,dev,agents,apps,work\n' >"$DOTFILES_ENV_FILE"
}

# Copy a directory tree into an isolated path using CoW clones when supported.
smoke_copy_tree() {
    local src="$1" dst="$2"
    if [ "$(uname -s)" = Darwin ]; then
        cp -Rc "$src" "$dst" 2>/dev/null || cp -Rp "$src" "$dst"
    else
        cp -a --reflink=auto "$src" "$dst" 2>/dev/null || cp -Rp "$src" "$dst"
    fi
}

# Build one read-only Git repo template (cached by path) to avoid repeated
# `git init` runs across test cases. Pass --identity to seed smoke author info.
smoke_git_fixture_init() {
    local template_dir="$1" branch="${2:-master}" mode="${3:-}" empty_home
    if [ -d "${template_dir}/.git" ]; then
        return 0
    fi
    empty_home="${template_dir}.home"
    mkdir -p "$template_dir" "$empty_home"
    HOME="$empty_home" GIT_CONFIG_NOSYSTEM=1 \
        git -C "$template_dir" init --quiet -b "$branch"
    if [ "$mode" = --identity ]; then
        HOME="$empty_home" GIT_CONFIG_NOSYSTEM=1 \
            git -C "$template_dir" config user.name "Smoke Test"
        HOME="$empty_home" GIT_CONFIG_NOSYSTEM=1 \
            git -C "$template_dir" config user.email "smoke@example.test"
        HOME="$empty_home" GIT_CONFIG_NOSYSTEM=1 \
            git -C "$template_dir" config commit.gpgsign false
    fi
    rm -rf "$empty_home"
}

# Clone a template built by smoke_git_fixture_init into a disposable directory.
# If DEST already exists with staged files, copy only the template's .git dir.
smoke_git_fixture_clone() {
    local template_dir="$1" dest_dir="$2"
    if [ -d "$dest_dir" ]; then
        smoke_copy_tree "${template_dir}/.git" "${dest_dir}/.git"
    else
        mkdir -p "$(dirname "$dest_dir")"
        smoke_copy_tree "$template_dir" "$dest_dir"
    fi
}
