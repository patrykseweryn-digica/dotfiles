#!/bin/bash
# Install selection: the install tree paths this machine selects. The local
# environment file sets DOTFILES_SELECTION, for example:
#   DOTFILES_SELECTION=agents,dev,-agents/tools/gnhf
# scripts/install-tree.py resolves it; see SELECTION RULES there. Required
# nodes are always selected and never stored.
# Install, sync, upgrade, status, and agent plans read resolved install tree
# paths from one `install-tree.py resolve` call. Run as a script to show or
# change the selection: groups_main.

# The resolver reads the tree of this checkout, even when DOTFILES_DIR names
# another one (sync tests use a fixture checkout).
INSTALL_TREE_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-tree.py"
DOTFILES_SELECTION_VALUE=""
DOTFILES_SELECTION_LOADED_KEY=""
DOTFILES_RESOLVED_JSON=""
DOTFILES_RESOLVED_STATES=""
DOTFILES_RESOLVED_CACHE_KEY=""
DOTFILES_RESOLVED_FILE_OWNER=false
_DFS_G=0
_PATH_STATE=""
_PATH_REASON=""
DOTFILES_ENV_SIG=""
SELECTION_ARGS=()
SELECTION_MISSING=false

# Print an absolute path to Python 3.11+ (with tomllib) for scripts/install-tree.py.
install_tree_python() {
    if [ -n "${DOTFILES_PYTHON:-}" ] && [ -x "$DOTFILES_PYTHON" ]; then
        printf '%s\n' "$DOTFILES_PYTHON"
        return 0
    fi
    local candidate resolved
    for candidate in python3.14 python3.13 python3.12 python3.11 python3; do
        resolved="$(command -v "$candidate" 2>/dev/null)" || continue
        if "$resolved" -S -c 'import tomllib' >/dev/null 2>&1; then
            printf '%s\n' "$resolved"
            return 0
        fi
    done
    if command -v uv >/dev/null 2>&1; then
        resolved="$(
            uv python find --no-project --no-config --no-cache --offline \
                --no-python-downloads '>=3.11' 2>/dev/null ||
                uv python find '>=3.11' 2>/dev/null || true
        )"
        if [ -n "$resolved" ] && [ -x "$resolved" ] &&
            "$resolved" -S -c 'import tomllib' >/dev/null 2>&1; then
            printf '%s\n' "$resolved"
            return 0
        fi
    fi
    return 1
}

# Resolve and export DOTFILES_PYTHON once in the current shell before subshells run.
install_tree_ensure_python() {
    [ -z "${INSTALL_TREE_PYTHON:-}" ] || return 0
    if [ -n "${DOTFILES_PYTHON:-}" ] && [ -x "$DOTFILES_PYTHON" ]; then
        export DOTFILES_PYTHON
        return 0
    fi
    local resolved
    if resolved="$(install_tree_python)"; then
        DOTFILES_PYTHON="$resolved"
        export DOTFILES_PYTHON
    fi
    return 0
}

# Run scripts/install-tree.py with such a Python, else through uv, which
# provides one. install.sh installs uv first when neither exists.
install_tree() {
    local script="$INSTALL_TREE_SCRIPT"
    if [ -n "${INSTALL_TREE_PYTHON:-}" ]; then
        export INSTALL_TREE_PYTHON
        "$INSTALL_TREE_PYTHON" "$script" "$@"
        return
    fi
    install_tree_ensure_python
    if [ -n "${DOTFILES_PYTHON:-}" ] && [ -x "$DOTFILES_PYTHON" ]; then
        "$DOTFILES_PYTHON" "$script" "$@"
    elif command -v uv >/dev/null 2>&1; then
        uv run --quiet --no-project --script "$script" "$@"
    else
        echo "[ERROR] The install tree needs Python 3.11 or newer, or uv." \
            "Run: ./install.sh" >&2
        return 1
    fi
}

install_tree_runtime() {
    install_tree_ensure_python
    { [ -n "${DOTFILES_PYTHON:-}" ] && [ -x "$DOTFILES_PYTHON" ]; } ||
        command -v uv >/dev/null 2>&1
}

# jq: a resolved node is active when its state is "selected": the machine
# selects it, its conditions are met and its dependencies are usable. Every
# other state skips it with its reason.
# shellcheck disable=SC2034
ACTIVE_NODE_JQ='def active: .state == "selected";'
# jq helpers for tool inventories; pass --argjson resolved "$DOTFILES_RESOLVED_JSON".
# Tools declared in the install tree select by install tree path; synthetic
# fixture tools not in the tree stay active.
# shellcheck disable=SC2034
TOOL_TREE_JQ="$ACTIVE_NODE_JQ"'
    ($resolved.nodes | map(select(.tools) | . as $n | .tools[] |
        {key: ., value: {
            path: $n.path,
            state: $n.state,
            reason: $n.reason,
            admin_command: ($n.admin_command // null)
        }})
        | from_entries) as $tool_map |
    def tool_node: ($tool_map[.name] // null);
    def tool_active:
        if tool_node != null then (tool_node | active)
        else true
        end;
'

# A disabled tool keeps its existing mise entry. Never add it on a fresh host.
keep_inactive_mise_entries() {
    local previous="$1" candidate="$2" inventory="$3"
    [ -f "$previous" ] || return 0
    jq -r --argjson resolved "$DOTFILES_RESOLVED_JSON" '
        '"$TOOL_TREE_JQ"'
        .tools[] | select(tool_active | not) |
        if .scope == "core" then (.mise // .name)
        elif .installer == "npm" then ("npm:" + .package)
        else empty end | @json
    ' "$inventory" | awk 'FILENAME == "-" {keep[$0] = 1; next}
        $1 in keep && $2 == "=" {print}' - "$previous" >>"$candidate"
}

groups_env_file() {
    printf '%s\n' "${DOTFILES_ENV_FILE:-${DOTFILES_DIR}/.env}"
}

# Read only the environment file, so every entry point uses one source, and
# set SELECTION_ARGS for scripts/install-tree.py. When DOTFILES_SELECTION is
# absent, SELECTION_MISSING=true marks a first install and non-install commands
# resolve the default selection. A file that cannot be sourced fails instead of
# selecting anything.
selection_read() {
    local env_file values is_set="" selection=""
    env_file="$(groups_env_file)"
    if [ -f "$env_file" ]; then
        values="$(
            unset DOTFILES_SELECTION
            set +eu
            # shellcheck disable=SC1090
            . "$env_file" >/dev/null 2>&1 || exit 1
            printf '%s\n%s\n' "${DOTFILES_SELECTION+set}" \
                "${DOTFILES_SELECTION-}"
        )" || {
            echo "[ERROR] Could not read DOTFILES_SELECTION from ${env_file}" >&2
            return 1
        }
        {
            IFS= read -r is_set
            IFS= read -r selection
        } <<<"$values"
    fi
    if [ -n "${DOTFILES_ENABLE_SELECTION+x}" ]; then
        selection="$DOTFILES_ENABLE_SELECTION"
        is_set="set"
    fi
    if [ "$is_set" = set ]; then
        SELECTION_MISSING=false
        SELECTION_ARGS=("--selection=${selection}")
    else
        SELECTION_MISSING=true
        SELECTION_ARGS=("--selection=")
    fi
    SELECTION_ARGS+=("--env-file=${env_file}")
}

# Fail when the env file has only the retired group key. The default selection
# would skip the agents that key selected and still report success.
selection_reject_legacy() {
    local env_file
    env_file="$(groups_env_file)"
    [ -f "$env_file" ] || return 0
    grep -Eq '^[[:space:]]*(export[[:space:]]+)?DOTFILES_GROUPS=' "$env_file" || return 0
    selection_read || return 1
    [ "$SELECTION_MISSING" = true ] || return 0
    echo "[ERROR] ${env_file} sets DOTFILES_GROUPS, which is no longer read." \
        "Run: ${DOTFILES_RUNNER:-just} configure to save DOTFILES_SELECTION" >&2
    return 1
}

# Store the lines of `install-tree.py select`. SELECTION_BEFORE holds the
# selection before a change.
selection_parse() {
    local key value
    while IFS=$'\t' read -r key value; do
        case "$key" in
        before) SELECTION_BEFORE="$value" ;;
        selection) DOTFILES_SELECTION_VALUE="$value" ;;
        esac
    done <<<"$1"
}

# Fingerprint selection lines of an env file without forks or reading secrets.
env_file_sig() {
    local file="$1" line sig
    if [ -f "$file" ]; then
        sig="f:"
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
            *DOTFILES_SELECTION=*)
                sig="${sig}${line}|"
                ;;
            esac
        done <"$file"
    else
        sig="missing"
    fi
    DOTFILES_ENV_SIG="$sig"
}

# Populate SELECTION_ARGS from already-loaded selection variables.
selection_args_from_loaded() {
    local env_file="$1"
    SELECTION_ARGS=("--selection=${DOTFILES_SELECTION_VALUE}" "--env-file=${env_file}")
}

# Validate the selection and store the normalized value. An invalid path stops
# here, before any change.
groups_load() {
    local output env_file gkey
    env_file="${DOTFILES_ENV_FILE:-${DOTFILES_DIR}/.env}"
    env_file_sig "$env_file"
    gkey="${INSTALL_TREE_SCRIPT}|${env_file}|${DOTFILES_ENV_SIG}"
    if [ "$DOTFILES_SELECTION_LOADED_KEY" = "$gkey" ]; then
        selection_args_from_loaded "$env_file"
        return 0
    fi
    if [ -n "${DOTFILES_SELECTION_CACHE_ENV:-}" ] &&
        [ "$DOTFILES_SELECTION_CACHE_ENV" = "$env_file" ] &&
        [ "${DOTFILES_SELECTION_CACHE_SIG:-}" = "$gkey" ]; then
        DOTFILES_SELECTION_VALUE="${DOTFILES_SELECTION_CACHE_VALUE:-}"
        DOTFILES_SELECTION_LOADED_KEY="$gkey"
        selection_args_from_loaded "$env_file"
        return 0
    fi
    install_tree_ensure_python
    selection_read || return 1
    output="$(install_tree select "${SELECTION_ARGS[@]}")" || return 1
    selection_parse "$output"
    DOTFILES_SELECTION_LOADED_KEY="$gkey"
}

groups_export_cache() {
    local env_file gkey
    env_file="${DOTFILES_ENV_FILE:-${DOTFILES_DIR}/.env}"
    env_file_sig "$env_file"
    gkey="${INSTALL_TREE_SCRIPT}|${env_file}|${DOTFILES_ENV_SIG}"
    export DOTFILES_SELECTION_CACHE_ENV="$env_file"
    export DOTFILES_SELECTION_CACHE_SIG="$gkey"
    export DOTFILES_SELECTION_CACHE_VALUE="$DOTFILES_SELECTION_VALUE"
    if [ "$DOTFILES_RESOLVED_FILE_OWNER" = true ] &&
        [ -n "${DOTFILES_RESOLVED_JSON_FILE:-}" ] &&
        [ -f "$DOTFILES_RESOLVED_JSON_FILE" ] &&
        [ -n "$DOTFILES_RESOLVED_CACHE_KEY" ]; then
        export DOTFILES_RESOLVED_JSON_FILE
        export DOTFILES_RESOLVED_CACHE_ENV="$DOTFILES_RESOLVED_CACHE_KEY"
        if [ -n "${DOTFILES_RESOLVED_STATES_FILE:-}" ] &&
            [ -f "$DOTFILES_RESOLVED_STATES_FILE" ]; then
            export DOTFILES_RESOLVED_STATES_FILE
        else
            unset DOTFILES_RESOLVED_STATES_FILE
        fi
    else
        unset DOTFILES_RESOLVED_JSON_FILE DOTFILES_RESOLVED_STATES_FILE \
            DOTFILES_RESOLVED_CACHE_ENV
    fi
}

# Extract path, state, and reason from install-tree.py resolve JSON into
# Bash 3.2-portable O(1) lookup assignments plus DOTFILES_RESOLVED_STATES,
# without requiring jq (install.sh runs before jq is installed).
paths_extract_states_sh() {
    awk -v q="'" '
        function sq(s) {
            gsub(q, q "\\" q q, s)
            return s
        }
        /"path": "/ {
            p = $0
            sub(/.*"path": "/, "", p)
            sub(/".*/, "", p)
        }
        /"state": "/ {
            s = $0
            sub(/.*"state": "/, "", s)
            sub(/".*/, "", s)
        }
        /"reason": "/ {
            r = $0
            sub(/.*"reason": "/, "", r)
            sub(/".*/, "", r)
            states = states p "\t" s "\t" r "\n"
            k = p
            gsub(/_/, "_u", k)
            gsub(/\//, "_s", k)
            gsub(/-/, "_d", k)
            gsub(/\./, "_p", k)
            if (k ~ /^[A-Za-z0-9_]+$/) {
                printf "_DFS_%s=\"${_DFS_G}\t\"%s%s\t%s%s\n", k, q, sq(s), sq(r), q
            }
        }
        END {
            sub(/\n$/, "", states)
            printf "DOTFILES_RESOLVED_STATES=%s%s%s\n", q, sq(states), q
        }
    '
}

# Extract top-level selection from resolved JSON without forks.
paths_parse_meta() {
    local line
    while IFS= read -r line; do
        case "$line" in
        '  "selection": "'*)
            line="${line#  \"selection\": \"}"
            DOTFILES_SELECTION_VALUE="${line%\",}"
            return 0
            ;;
        esac
    done <<<"$DOTFILES_RESOLVED_JSON"
}

# Succeed when an exported resolved JSON cache already matches current inputs.
paths_cache_valid() {
    local env_file gkey pkey
    env_file="${DOTFILES_ENV_FILE:-${DOTFILES_DIR}/.env}"
    env_file_sig "$env_file"
    gkey="${INSTALL_TREE_SCRIPT}|${env_file}|${DOTFILES_ENV_SIG}"
    pkey="${gkey}|${DOTFILES_SELECTION_CACHE_VALUE:-}|${DOTFILES_PLATFORM:-}|${DOTFILES_SCREEN:-}|${HAS_SUDO:-}"
    [ -n "${DOTFILES_RESOLVED_JSON_FILE:-}" ] &&
        [ -f "$DOTFILES_RESOLVED_JSON_FILE" ] &&
        [ "${DOTFILES_SELECTION_CACHE_ENV:-}" = "$env_file" ] &&
        [ "${DOTFILES_SELECTION_CACHE_SIG:-}" = "$gkey" ] &&
        [ "${DOTFILES_RESOLVED_CACHE_ENV:-}" = "$pkey" ]
}

# Allocate a shared resolved-JSON cache file when no valid inherited cache exists.
paths_init_shared_cache() {
    DOTFILES_SHARED_CACHE_FILE=""
    if paths_cache_valid; then
        return 0
    fi
    DOTFILES_SHARED_CACHE_FILE="$(mktemp)" || return 1
    unset DOTFILES_RESOLVED_CACHE_ENV
    export DOTFILES_RESOLVED_JSON_FILE="$DOTFILES_SHARED_CACHE_FILE"
}

# Remove the shared cache files created by paths_init_shared_cache in this shell.
paths_cleanup_shared_cache() {
    [ -n "${DOTFILES_SHARED_CACHE_FILE:-}" ] || return 0
    rm -f "$DOTFILES_SHARED_CACHE_FILE" "${DOTFILES_SHARED_CACHE_FILE}.states"
}

# Resolve every install tree node once and cache the JSON and state table.
paths_load() {
    local env_file gkey cache_key states_sh
    env_file="${DOTFILES_ENV_FILE:-${DOTFILES_DIR}/.env}"
    env_file_sig "$env_file"
    gkey="${INSTALL_TREE_SCRIPT}|${env_file}|${DOTFILES_ENV_SIG}"

    if [ "$DOTFILES_SELECTION_LOADED_KEY" = "$gkey" ] &&
        [ -n "$DOTFILES_RESOLVED_STATES" ] &&
        [ -n "$DOTFILES_RESOLVED_JSON" ]; then
        cache_key="${gkey}|${DOTFILES_SELECTION_VALUE}|${DOTFILES_PLATFORM:-}|${DOTFILES_SCREEN:-}|${HAS_SUDO:-}"
        if [ "$DOTFILES_RESOLVED_CACHE_KEY" = "$cache_key" ]; then
            return 0
        fi
    fi

    if [ -n "${DOTFILES_SELECTION_CACHE_ENV:-}" ] &&
        [ "$DOTFILES_SELECTION_CACHE_ENV" = "$env_file" ] &&
        [ "${DOTFILES_SELECTION_CACHE_SIG:-}" = "$gkey" ]; then
        DOTFILES_SELECTION_VALUE="${DOTFILES_SELECTION_CACHE_VALUE:-}"
        DOTFILES_SELECTION_LOADED_KEY="$gkey"
        cache_key="${gkey}|${DOTFILES_SELECTION_VALUE}|${DOTFILES_PLATFORM:-}|${DOTFILES_SCREEN:-}|${HAS_SUDO:-}"
        if [ "${DOTFILES_RESOLVED_CACHE_ENV:-}" = "$cache_key" ] &&
            [ -n "${DOTFILES_RESOLVED_JSON_FILE:-}" ] &&
            [ -f "$DOTFILES_RESOLVED_JSON_FILE" ]; then
            DOTFILES_RESOLVED_JSON="$(<"$DOTFILES_RESOLVED_JSON_FILE")" || return 1
            _DFS_G=$((_DFS_G + 1))
            if [ -n "${DOTFILES_RESOLVED_STATES_FILE:-}" ] &&
                [ -f "$DOTFILES_RESOLVED_STATES_FILE" ]; then
                # shellcheck disable=SC1090
                . "$DOTFILES_RESOLVED_STATES_FILE" || return 1
            else
                states_sh="$(paths_extract_states_sh <<<"$DOTFILES_RESOLVED_JSON")" || return 1
                eval "$states_sh"
            fi
            DOTFILES_RESOLVED_CACHE_KEY="$cache_key"
            DOTFILES_RESOLVED_FILE_OWNER=true
            return 0
        fi
    fi

    install_tree_ensure_python
    if [ "$DOTFILES_SELECTION_LOADED_KEY" = "$gkey" ]; then
        DOTFILES_RESOLVED_JSON="$(install_tree resolve \
            "--selection=${DOTFILES_SELECTION_VALUE}" \
            "--env-file=${env_file}")" || return 1
    else
        selection_read || return 1
        DOTFILES_RESOLVED_JSON="$(install_tree resolve "${SELECTION_ARGS[@]}")" || return 1
        paths_parse_meta
        DOTFILES_SELECTION_LOADED_KEY="$gkey"
    fi
    DOTFILES_RESOLVED_FILE_OWNER=false
    states_sh="$(paths_extract_states_sh <<<"$DOTFILES_RESOLVED_JSON")" || return 1
    _DFS_G=$((_DFS_G + 1))
    if [ -n "${DOTFILES_RESOLVED_JSON_FILE:-}" ] &&
        [ -z "${DOTFILES_RESOLVED_CACHE_ENV:-}" ]; then
        printf '%s\n' "$DOTFILES_RESOLVED_JSON" >"$DOTFILES_RESOLVED_JSON_FILE" ||
            return 1
        DOTFILES_RESOLVED_STATES_FILE="${DOTFILES_RESOLVED_JSON_FILE}.states"
        printf '%s\n' "$states_sh" >"$DOTFILES_RESOLVED_STATES_FILE" ||
            return 1
        # shellcheck disable=SC1090
        . "$DOTFILES_RESOLVED_STATES_FILE" || return 1
        DOTFILES_RESOLVED_FILE_OWNER=true
    else
        eval "$states_sh"
    fi
    DOTFILES_RESOLVED_CACHE_KEY="${gkey}|${DOTFILES_SELECTION_VALUE}|${DOTFILES_PLATFORM:-}|${DOTFILES_SCREEN:-}|${HAS_SUDO:-}"
}

# Look up one install tree path in O(1) without forks and store its state and
# reason in _PATH_STATE and _PATH_REASON.
_path_lookup() {
    local target="$1" k var val rest p s r
    paths_load || exit 1
    k="${target//_/_u}"
    k="${k//\//_s}"
    k="${k//-/_d}"
    k="${k//./_p}"
    case "$k" in
    '' | *[!A-Za-z0-9_]*)
        while IFS=$'\t' read -r p s r; do
            if [ "$p" = "$target" ]; then
                _PATH_STATE="$s"
                _PATH_REASON="$r"
                return 0
            fi
        done <<<"$DOTFILES_RESOLVED_STATES"
        return 1
        ;;
    esac
    var="_DFS_${k}"
    val="${!var-}"
    case "$val" in
    "${_DFS_G}"$'\t'*)
        rest="${val#"${_DFS_G}"$'\t'}"
        _PATH_STATE="${rest%%$'\t'*}"
        _PATH_REASON="${rest#*$'\t'}"
        return 0
        ;;
    esac
    return 1
}

# Print the resolution state for one install tree path.
path_state() {
    _path_lookup "$1" || return 1
    printf '%s\n' "$_PATH_STATE"
}

# Print the resolution reason for one install tree path.
path_reason() {
    _path_lookup "$1" || return 1
    printf '%s\n' "$_PATH_REASON"
}

# Succeed when the install tree path is active: selected, with its machine
# conditions met and its dependencies usable (ACTIVE_NODE_JQ).
path_active() {
    if ! _path_lookup "$1"; then
        echo "[ERROR] Unknown install tree path: $1" >&2
        exit 1
    fi
    [ "$_PATH_STATE" = selected ]
}

# Print a skip message naming the install tree path and reason.
path_skip_reason() {
    local path="$1" reason=""
    if _path_lookup "$path"; then
        reason="$_PATH_REASON"
    fi
    printf '%s: %s\n' "$path" "${reason:-not selected}"
}

# Print a state plan row for an element skipped by its install tree path.
path_skip_row() {
    local category="$1" element="$2" path="$3" reason=""
    if _path_lookup "$path"; then
        reason="$_PATH_REASON"
    fi
    printf 'SKIP\t%s\tnone\t%s (%s): %s\n' \
        "$category" "$element" "$path" "${reason:-not selected}"
}

# Print a public command in the syntax of the runner that called us:
#   dotfiles_command enable apps -> just enable apps
#                                -> make enable path=apps
dotfiles_command() {
    local runner="${DOTFILES_RUNNER:-just}"
    if [ "$runner" = make ] && [ $# -gt 1 ]; then
        printf 'make %s path=%s\n' "$1" "$2"
    else
        printf '%s %s\n' "$runner" "$*"
    fi
}

# Set ANSI styles for stdout. NO_COLOR or JUST_COLOR=never turns them off,
# JUST_COLOR=always turns them on, and otherwise only a terminal gets them.
groups_colors() {
    GROUPS_BOLD="" GROUPS_RESET="" GROUPS_COLOR_ARGS=()
    [ -z "${NO_COLOR:-}" ] || return 0
    case "${JUST_COLOR:-auto}" in
    always) ;;
    never) return 0 ;;
    *) [ -t 1 ] || return 0 ;;
    esac
    # menu.sh prints its own titles with these styles.
    # shellcheck disable=SC2034
    GROUPS_BOLD=$'\033[1m' GROUPS_RESET=$'\033[0m' GROUPS_COLOR_ARGS=(--color)
}

# Print the tree status (`tree`) or the top-level groups (`menu`).
# Call groups_load and groups_colors first.
groups_view() {
    install_tree show "$1" --path "${2:-}" "${SELECTION_ARGS[@]}" \
        ${GROUPS_COLOR_ARGS[@]+"${GROUPS_COLOR_ARGS[@]}"}
}

# Print the install tree status of this machine.
groups_show() {
    groups_load || return 1
    groups_colors
    groups_view tree "${1:-}"
}

# Write DOTFILES_SELECTION=<value> into the env file. The first selection
# line keeps its position, duplicate lines go, and other lines stay. Without
# such a line, the setting goes at the end.
selection_write() {
    local env_file tmp
    env_file="$(groups_env_file)"
    tmp="$(mktemp "${env_file}.XXXXXX")" || return 1
    if ! awk -v line="DOTFILES_SELECTION=$1" '
        /^[[:space:]]*(export[[:space:]]+)?DOTFILES_SELECTION=/ {
            if (!written) print line
            written = 1
            next
        }
        { print }
        END { if (!written) print line }
    ' "$env_file" >"$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    # Copy into the file so its mode and any symlink stay unchanged.
    cat "$tmp" >"$env_file" || {
        rm -f "$tmp"
        return 1
    }
    rm -f "$tmp"
    unset DOTFILES_SELECTION_CACHE_ENV DOTFILES_SELECTION_CACHE_SIG \
        DOTFILES_SELECTION_CACHE_VALUE \
        DOTFILES_RESOLVED_JSON_FILE DOTFILES_RESOLVED_STATES_FILE \
        DOTFILES_RESOLVED_CACHE_ENV
    DOTFILES_SELECTION_LOADED_KEY=""
    DOTFILES_RESOLVED_JSON=""
    DOTFILES_RESOLVED_STATES=""
    DOTFILES_RESOLVED_CACHE_KEY=""
    DOTFILES_RESOLVED_FILE_OWNER=false
    groups_load
}

# Choose the first-install selection when the env file omits DOTFILES_SELECTION.
# On a TTY, open the picker (cancel exits 1 without writing); non-interactively,
# write DOTFILES_SELECTION= (default selection).
selection_first_install() {
    local env_file picked status=0
    env_file="$(groups_env_file)"
    [ -f "$env_file" ] || return 0
    selection_read || return 1
    [ "$SELECTION_MISSING" = true ] || return 0
    install_tree_ensure_python
    if [ -t 0 ] && [ -t 1 ] && [ -t 2 ]; then
        picked="$(install_tree pick --first-install)" || status=$?
        if [ "$status" -eq 2 ]; then
            return 1
        fi
        if [ "$status" -ne 0 ]; then
            return "$status"
        fi
        selection_write "$picked" || return 1
        echo "[INFO] Selection: ${DOTFILES_SELECTION_VALUE:-default selection}"
    else
        install_tree select --selection= "--env-file=${env_file}" >/dev/null ||
            return 1
        selection_write "" || return 1
        echo "[INFO] Non-interactive first install: wrote DOTFILES_SELECTION= (default selection)"
    fi
}

# Keep the real env file untouched until the installer has succeeded.
install_selection_delta() {
    local before="$1" after="$2" harness destinations=""
    paths_load || return 1
    for harness in agents/harness/{claude-code,codex,pi,antigravity,cursor-cli,grok-build,kimi-code}; do
        if path_active "$harness"; then destinations+=" $harness"; fi
    done
    DOTFILES_ENABLE_SELECTION="$after" DOTFILES_ENABLE_BEFORE="$before" \
        DOTFILES_ENABLE_DESTINATIONS="$destinations" \
        "$(dirname "${BASH_SOURCE[0]}")/../install.sh"
}

# Select (enable) or exclude (disable) one path in the env file. The path
# is validated before any write.
groups_change() {
    local command="$1" path="$2" env_file output before
    env_file="$(groups_env_file)"
    [ -f "$env_file" ] || {
        echo "[ERROR] ${env_file} does not exist. Run: ${DOTFILES_RUNNER:-just} install" >&2
        return 1
    }
    selection_read || return 1
    install_tree_ensure_python
    output="$(install_tree select "${SELECTION_ARGS[@]}" "--${command}=${path}")" ||
        return 1
    selection_parse "$output"
    before="$SELECTION_BEFORE"
    if [ "$before" = "$DOTFILES_SELECTION_VALUE" ]; then
        if [ "$command" = enable ]; then
            echo "[INFO] ${path} is already selected"
        else
            echo "[INFO] ${path} is not selected"
        fi
        return 0
    fi
    local after="$DOTFILES_SELECTION_VALUE"
    if [ "$command" = enable ]; then
        install_selection_delta "$before" "$after" || return $?
    fi
    selection_write "$after" || return 1
    echo "[INFO] Selection: ${DOTFILES_SELECTION_VALUE:-default selection}"
    if [ "$command" = disable ]; then
        echo "[INFO] Installed elements of ${path} stay on this machine;" \
            "dotfiles no longer install or update them"
    fi
}

# Only enable runs install. Configure reviews the selection before saving.
groups_pick() {
    local command="$1" env_file picked answer status=0
    local -a options=()
    if [ "$command" = configure ]; then
        options=(--review)
    else
        options=(--action "$command")
    fi
    env_file="$(groups_env_file)"
    [ -f "$env_file" ] || {
        echo "[ERROR] ${env_file} does not exist. Run: ${DOTFILES_RUNNER:-just} install" >&2
        return 1
    }
    groups_load || return 1
    picked="$(install_tree pick ${options[@]+"${options[@]}"} \
        "--selection=${DOTFILES_SELECTION_VALUE}" \
        "--env-file=${env_file}")" || status=$?
    if [ "$status" -eq 2 ]; then
        return 0
    fi
    if [ "$status" -ne 0 ]; then
        return "$status"
    fi
    if [ "$command" = configure ]; then
        if [ "$SELECTION_MISSING" = false ] && [ "$picked" = "$DOTFILES_SELECTION_VALUE" ]; then
            echo "Selection unchanged."
            return 0
        fi
        printf 'Current selection: %s\nNew selection:     %s\n' \
            "${DOTFILES_SELECTION_VALUE:-default}" "${picked:-default}" >&2
        printf 'A minus sign excludes a path. No tools will be installed or removed.\nSave selection? [y/N] ' >&2
        IFS= read -r answer || answer=n
        case "$answer" in
        y | Y | yes | YES) ;;
        *) echo "Selection unchanged."; return 0 ;;
        esac
    fi
    if [ "$command" != configure ] && [ "$picked" = "$DOTFILES_SELECTION_VALUE" ]; then
        echo "Selection unchanged."
        return 0
    fi
    if [ "$command" = enable ]; then
        install_selection_delta "$DOTFILES_SELECTION_VALUE" "$picked" || return $?
    fi
    selection_write "$picked" || return 1
    echo "[INFO] Selection: ${DOTFILES_SELECTION_VALUE:-default selection}"
    if [ "$command" = configure ]; then
        echo "Next: $(dotfiles_command status) to check the new selection."
        return 0
    fi
    if [ "$command" = disable ]; then
        echo "[INFO] Installed elements stay on this machine;" \
            "dotfiles no longer install or update them"
        return 0
    fi
}

groups_main() {
    case "${1:-}:${2:-}" in
    show:*) groups_show "${2:-}" ;;
    configure: | enable: | disable:)
        groups_pick "$1"
        ;;
    enable:?* | disable:?*) groups_change "$1" "$2" ;;
    *)
        if [ "${DOTFILES_RUNNER:-just}" = make ]; then
            echo "Usage: make groups | make configure | make enable [path=PATH] | make disable [path=PATH]" >&2
        else
            echo "Usage: $0 show | configure | enable [path] | disable [path]" >&2
        fi
        return 1
        ;;
    esac
}


if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -uo pipefail
    DOTFILES_DIR="${DOTFILES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
    groups_main "$@"
fi
