#!/bin/bash
# Install selection: the install tree paths this machine selects. The local
# environment file sets DOTFILES_SELECTION, for example:
#   DOTFILES_SELECTION=agents,dev,-agents/tools/gnhf
# scripts/install-tree.py resolves it; see SELECTION RULES there. Required
# nodes are always selected and never stored.
# An old DOTFILES_GROUPS setting migrates once on install, sync, enable and
# disable; other commands translate it without writing.
# Install, sync, upgrade, status, and agent plans read resolved install tree
# paths from one `install-tree.py resolve` call. Run as a script to show or
# change the selection: groups_main.

# Old groups; scripts that source this file and the architecture map read it.
# shellcheck disable=SC2034
DOTFILES_GROUP_NAMES="core agents desktop"
# The resolver reads the tree of this checkout, even when DOTFILES_DIR names
# another one (sync tests use a fixture checkout).
INSTALL_TREE_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-tree.py"
DOTFILES_SELECTED_GROUPS=""
DOTFILES_SELECTION_VALUE=""
DOTFILES_GROUPS_LOADED_KEY=""
DOTFILES_RESOLVED_JSON=""
DOTFILES_RESOLVED_STATES=""
DOTFILES_RESOLVED_CACHE_KEY=""
DOTFILES_RESOLVED_FILE_OWNER=false
_DFS_G=0
_PATH_STATE=""
_PATH_REASON=""
DOTFILES_ENV_SIG=""
SELECTION_ARGS=()
SELECTION_MIGRATE=false
SELECTION_MISSING=false
SELECTION_OLD=""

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

# jq filters for inventory entries; pass --arg groups and --arg names.
# shellcheck disable=SC2034
GROUP_SELECTED_JQ='(.group as $group |
    $groups | split(" ") | index($group) != null)'
# shellcheck disable=SC2034
GROUP_VALID_JQ='(.group as $group |
    $names | split(" ") | index($group) != null)'
# jq: a resolved node is active when its state is "selected": the machine
# selects it, its conditions are met and its dependencies are usable. Every
# other state skips it with its reason.
# shellcheck disable=SC2034
ACTIVE_NODE_JQ='def active: .state == "selected";'
# jq helpers for tool inventories; pass --argjson resolved "$DOTFILES_RESOLVED_JSON"
# and --arg groups "$DOTFILES_SELECTED_GROUPS". Tools declared in the install tree
# select by install tree path; synthetic test fixtures fall back to legacy groups.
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
        else (.group as $group | $groups | split(" ") | index($group) != null)
        end;
'

groups_env_file() {
    printf '%s\n' "${DOTFILES_ENV_FILE:-${DOTFILES_DIR}/.env}"
}

# Read only the environment file, so every entry point uses one source, and
# set SELECTION_ARGS for scripts/install-tree.py. Without DOTFILES_SELECTION,
# an old DOTFILES_GROUPS setting is translated (SELECTION_MIGRATE=true); when
# neither key is present, SELECTION_MISSING=true marks a first install.
# A file that cannot be sourced fails instead of selecting anything.
selection_read() {
    local env_file values is_set="" selection="" old_is_set="" old=""
    env_file="$(groups_env_file)"
    if [ -f "$env_file" ]; then
        values="$(
            unset DOTFILES_SELECTION DOTFILES_GROUPS
            set +eu
            # shellcheck disable=SC1090
            . "$env_file" >/dev/null 2>&1 || exit 1
            printf '%s\n%s\n%s\n%s\n' "${DOTFILES_SELECTION+set}" \
                "${DOTFILES_SELECTION-}" "${DOTFILES_GROUPS+set}" \
                "${DOTFILES_GROUPS-}"
        )" || {
            echo "[ERROR] Could not read DOTFILES_SELECTION from ${env_file}" >&2
            return 1
        }
        {
            IFS= read -r is_set
            IFS= read -r selection
            IFS= read -r old_is_set
            IFS= read -r old
        } <<<"$values"
    fi
    SELECTION_OLD=""
    SELECTION_MISSING=false
    if [ "$is_set" = set ]; then
        SELECTION_MIGRATE=false
        SELECTION_ARGS=("--selection=${selection}")
    elif [ "$old_is_set" = set ]; then
        SELECTION_MIGRATE=true
        SELECTION_OLD="$old"
        SELECTION_ARGS=("--groups=${old}")
    else
        SELECTION_MISSING=true
        SELECTION_MIGRATE=true
        SELECTION_OLD=""
        SELECTION_ARGS=("--groups=")
    fi
    SELECTION_ARGS+=("--env-file=${env_file}")
}

# Store the lines of `install-tree.py select`: the old groups and the
# selection. SELECTION_BEFORE holds the selection before a change.
selection_parse() {
    local key value
    while IFS=$'\t' read -r key value; do
        case "$key" in
        groups) DOTFILES_SELECTED_GROUPS="$value" ;;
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
            *DOTFILES_SELECTION=* | *DOTFILES_GROUPS=*)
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
    if [ "$SELECTION_MIGRATE" = true ]; then
        SELECTION_ARGS=("--groups=${SELECTION_OLD}" "--env-file=${env_file}")
    else
        SELECTION_ARGS=("--selection=${DOTFILES_SELECTION_VALUE}" "--env-file=${env_file}")
    fi
}

# Validate the selection and store the old groups it selects. An invalid
# path stops here, before any change.
groups_load() {
    local output env_file gkey
    env_file="${DOTFILES_ENV_FILE:-${DOTFILES_DIR}/.env}"
    env_file_sig "$env_file"
    gkey="${INSTALL_TREE_SCRIPT}|${env_file}|${DOTFILES_ENV_SIG}"
    if [ "$DOTFILES_GROUPS_LOADED_KEY" = "$gkey" ] &&
        [ -n "$DOTFILES_SELECTED_GROUPS" ]; then
        selection_args_from_loaded "$env_file"
        return 0
    fi
    if [ -n "${DOTFILES_GROUPS_CACHE_ENV:-}" ] &&
        [ "$DOTFILES_GROUPS_CACHE_ENV" = "$env_file" ] &&
        [ "${DOTFILES_GROUPS_CACHE_SIG:-}" = "$gkey" ] &&
        [ -n "${DOTFILES_GROUPS_CACHE_GROUPS:-}" ]; then
        DOTFILES_SELECTED_GROUPS="$DOTFILES_GROUPS_CACHE_GROUPS"
        DOTFILES_SELECTION_VALUE="${DOTFILES_GROUPS_CACHE_VALUE:-}"
        SELECTION_MIGRATE="${DOTFILES_GROUPS_CACHE_MIGRATE:-false}"
        SELECTION_OLD="${DOTFILES_GROUPS_CACHE_OLD:-}"
        DOTFILES_GROUPS_LOADED_KEY="$gkey"
        selection_args_from_loaded "$env_file"
        return 0
    fi
    install_tree_ensure_python
    selection_read || return 1
    output="$(install_tree select "${SELECTION_ARGS[@]}")" || return 1
    selection_parse "$output"
    DOTFILES_GROUPS_LOADED_KEY="$gkey"
}

groups_export_cache() {
    local env_file gkey
    env_file="${DOTFILES_ENV_FILE:-${DOTFILES_DIR}/.env}"
    env_file_sig "$env_file"
    gkey="${INSTALL_TREE_SCRIPT}|${env_file}|${DOTFILES_ENV_SIG}"
    export DOTFILES_GROUPS_CACHE_ENV="$env_file"
    export DOTFILES_GROUPS_CACHE_SIG="$gkey"
    export DOTFILES_GROUPS_CACHE_GROUPS="$DOTFILES_SELECTED_GROUPS"
    export DOTFILES_GROUPS_CACHE_VALUE="$DOTFILES_SELECTION_VALUE"
    export DOTFILES_GROUPS_CACHE_MIGRATE="$SELECTION_MIGRATE"
    export DOTFILES_GROUPS_CACHE_OLD="$SELECTION_OLD"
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

# Extract top-level selection and legacy groups from resolved JSON without forks.
paths_parse_meta() {
    local line
    while IFS= read -r line; do
        case "$line" in
        '  "selection": "'*)
            line="${line#  \"selection\": \"}"
            DOTFILES_SELECTION_VALUE="${line%\",}"
            ;;
        '  "groups": "'*)
            line="${line#  \"groups\": \"}"
            DOTFILES_SELECTED_GROUPS="${line%\",}"
            return 0
            ;;
        esac
    done <<<"$DOTFILES_RESOLVED_JSON"
}

# Build a cache key combining tree checkout, env file, env signature, selection,
# and machine fact overrides.
paths_cache_key() {
    env_file_sig "$1"
    printf '%s|%s|%s|%s|%s|%s|%s\n' \
        "$INSTALL_TREE_SCRIPT" "$1" "$DOTFILES_ENV_SIG" "$2" \
        "${DOTFILES_PLATFORM:-}" "${DOTFILES_SCREEN:-}" "${HAS_SUDO:-}"
}

# Succeed when an exported resolved JSON cache already matches current inputs.
paths_cache_valid() {
    local env_file gkey pkey
    env_file="${DOTFILES_ENV_FILE:-${DOTFILES_DIR}/.env}"
    env_file_sig "$env_file"
    gkey="${INSTALL_TREE_SCRIPT}|${env_file}|${DOTFILES_ENV_SIG}"
    pkey="${gkey}|${DOTFILES_GROUPS_CACHE_VALUE:-}|${DOTFILES_PLATFORM:-}|${DOTFILES_SCREEN:-}|${HAS_SUDO:-}"
    [ -n "${DOTFILES_RESOLVED_JSON_FILE:-}" ] &&
        [ -f "$DOTFILES_RESOLVED_JSON_FILE" ] &&
        [ "${DOTFILES_GROUPS_CACHE_ENV:-}" = "$env_file" ] &&
        [ "${DOTFILES_GROUPS_CACHE_SIG:-}" = "$gkey" ] &&
        [ -n "${DOTFILES_GROUPS_CACHE_GROUPS:-}" ] &&
        [ "${DOTFILES_RESOLVED_CACHE_ENV:-}" = "$pkey" ]
}

# Resolve every install tree node once and cache the JSON and state table.
paths_load() {
    local env_file gkey cache_key states_sh
    env_file="${DOTFILES_ENV_FILE:-${DOTFILES_DIR}/.env}"
    env_file_sig "$env_file"
    gkey="${INSTALL_TREE_SCRIPT}|${env_file}|${DOTFILES_ENV_SIG}"

    if [ "$DOTFILES_GROUPS_LOADED_KEY" = "$gkey" ] &&
        [ -n "$DOTFILES_SELECTED_GROUPS" ] &&
        [ -n "$DOTFILES_RESOLVED_STATES" ] &&
        [ -n "$DOTFILES_RESOLVED_JSON" ]; then
        cache_key="${gkey}|${DOTFILES_SELECTION_VALUE}|${DOTFILES_PLATFORM:-}|${DOTFILES_SCREEN:-}|${HAS_SUDO:-}"
        if [ "$DOTFILES_RESOLVED_CACHE_KEY" = "$cache_key" ]; then
            return 0
        fi
    fi

    if [ -n "${DOTFILES_GROUPS_CACHE_ENV:-}" ] &&
        [ "$DOTFILES_GROUPS_CACHE_ENV" = "$env_file" ] &&
        [ "${DOTFILES_GROUPS_CACHE_SIG:-}" = "$gkey" ] &&
        [ -n "${DOTFILES_GROUPS_CACHE_GROUPS:-}" ]; then
        DOTFILES_SELECTED_GROUPS="$DOTFILES_GROUPS_CACHE_GROUPS"
        DOTFILES_SELECTION_VALUE="${DOTFILES_GROUPS_CACHE_VALUE:-}"
        SELECTION_MIGRATE="${DOTFILES_GROUPS_CACHE_MIGRATE:-false}"
        SELECTION_OLD="${DOTFILES_GROUPS_CACHE_OLD:-}"
        DOTFILES_GROUPS_LOADED_KEY="$gkey"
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
    if [ "$DOTFILES_GROUPS_LOADED_KEY" = "$gkey" ] &&
        [ -n "$DOTFILES_SELECTED_GROUPS" ]; then
        DOTFILES_RESOLVED_JSON="$(install_tree resolve \
            "--selection=${DOTFILES_SELECTION_VALUE}" \
            "--env-file=${env_file}")" || return 1
    else
        selection_read || return 1
        DOTFILES_RESOLVED_JSON="$(install_tree resolve "${SELECTION_ARGS[@]}")" || return 1
        paths_parse_meta
        DOTFILES_GROUPS_LOADED_KEY="$gkey"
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

# An invalid selection stops the process; it never means "not selected".
group_selected() {
    [ -n "$DOTFILES_SELECTED_GROUPS" ] || groups_load || exit 1
    case " $DOTFILES_SELECTED_GROUPS " in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
    esac
}

group_skip_reason() {
    printf 'group %s is not selected\n' "$1"
}

# Print a state plan row for an element of an unselected group.
group_skip_row() {
    local category="$1" element="$2" group="$3"
    printf 'SKIP\t%s\tnone\t%s skipped: %s\n' \
        "$category" "$element" "$(group_skip_reason "$group")"
}

# Print the paths that select an old group: agents -> agents.
group_paths() {
    case "$1" in
    agents) echo agents ;;
    desktop) echo editors/vscode apps ;;
    esac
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
    install_tree show "$1" "${SELECTION_ARGS[@]}" \
        ${GROUPS_COLOR_ARGS[@]+"${GROUPS_COLOR_ARGS[@]}"}
}

# Print the install tree status of this machine.
groups_show() {
    groups_load || return 1
    groups_colors
    groups_view tree || return 1
    if [ "$SELECTION_MIGRATE" = true ] && [ -f "$(groups_env_file)" ]; then
        printf '[INFO] %s migrates on the next install or sync to:\n' \
            "$(selection_old_name "$SELECTION_OLD")"
        printf '[INFO]   DOTFILES_SELECTION=%s\n' "$DOTFILES_SELECTION_VALUE"
    fi
}

# Write DOTFILES_SELECTION=<value> into the env file. The first selection
# or old group line keeps its position, other such lines go, and other
# lines stay. Without such a line, the setting goes at the end.
selection_write() {
    local env_file tmp
    env_file="$(groups_env_file)"
    tmp="$(mktemp "${env_file}.XXXXXX")" || return 1
    if ! awk -v line="DOTFILES_SELECTION=$1" '
        /^[[:space:]]*(export[[:space:]]+)?DOTFILES_(SELECTION|GROUPS)=/ {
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
    unset DOTFILES_GROUPS_CACHE_ENV DOTFILES_GROUPS_CACHE_SIG \
        DOTFILES_GROUPS_CACHE_GROUPS DOTFILES_GROUPS_CACHE_VALUE \
        DOTFILES_GROUPS_CACHE_MIGRATE DOTFILES_GROUPS_CACHE_OLD \
        DOTFILES_RESOLVED_JSON_FILE DOTFILES_RESOLVED_STATES_FILE \
        DOTFILES_RESOLVED_CACHE_ENV
    DOTFILES_GROUPS_LOADED_KEY=""
    DOTFILES_RESOLVED_JSON=""
    DOTFILES_RESOLVED_STATES=""
    DOTFILES_RESOLVED_CACHE_KEY=""
    DOTFILES_RESOLVED_FILE_OWNER=false
    groups_load
}

# Name an old group setting: DOTFILES_GROUPS=<value>, or its absence.
selection_old_name() {
    if [ -n "$1" ]; then
        printf 'DOTFILES_GROUPS=%s\n' "$1"
    else
        printf 'no DOTFILES_GROUPS setting\n'
    fi
}

# Print the migration of an old group setting $1 into the selection $2.
selection_migrated_info() {
    printf '[INFO] Migrated %s to DOTFILES_SELECTION=%s\n' \
        "$(selection_old_name "$1")" "$2"
    echo "[INFO] Required nodes are always selected. Review: $(dotfiles_command groups)"
}

# Choose the first-install selection when the env file omits DOTFILES_SELECTION
# (and any legacy DOTFILES_GROUPS key). On a TTY, open the picker (cancel exits
# 1 without writing); non-interactively, write DOTFILES_SELECTION= (required
# nodes only).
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
        echo "[INFO] Selection: ${DOTFILES_SELECTION_VALUE:-required nodes only}"
    else
        install_tree select --selection= "--env-file=${env_file}" >/dev/null ||
            return 1
        selection_write "" || return 1
        echo "[INFO] Non-interactive first install: wrote DOTFILES_SELECTION= (required nodes only)"
    fi
}

# Write a translated old group setting once and print the new selection.
# Install and sync call this before any other change.
selection_migrate() {
    groups_load || return 1
    local old="$SELECTION_OLD"
    [ "$SELECTION_MIGRATE" = true ] && [ -f "$(groups_env_file)" ] || return 0
    selection_write "$DOTFILES_SELECTION_VALUE" || return 1
    selection_migrated_info "$old" "$DOTFILES_SELECTION_VALUE"
}

# Select (enable) or exclude (disable) one path in the env file. The path
# is validated before any write; an old group setting migrates with it.
groups_change() {
    local command="$1" path="$2" env_file output migrate old before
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
    migrate="$SELECTION_MIGRATE" old="$SELECTION_OLD" before="$SELECTION_BEFORE"
    if [ "$before" = "$DOTFILES_SELECTION_VALUE" ] && [ "$migrate" = false ]; then
        if [ "$command" = enable ]; then
            echo "[INFO] ${path} is already selected"
        else
            echo "[INFO] ${path} is not selected"
        fi
        return 0
    fi
    selection_write "$DOTFILES_SELECTION_VALUE" || return 1
    [ "$migrate" = false ] || selection_migrated_info "$old" "$before"
    echo "[INFO] Selection: ${DOTFILES_SELECTION_VALUE:-required nodes only}"
    if [ "$command" = disable ]; then
        echo "[INFO] Installed elements of ${path} stay on this machine;" \
            "dotfiles no longer install or update them"
    fi
}

# Open the full-screen terminal picker for `enable` or `disable` without a
# path. Enter writes the normalized selection (and runs install for `enable`);
# cancel (exit 2 from the picker) leaves the env file unchanged and exits 0.
groups_pick() {
    local command="$1" env_file picked status=0 migrate old before
    env_file="$(groups_env_file)"
    [ -f "$env_file" ] || {
        echo "[ERROR] ${env_file} does not exist. Run: ${DOTFILES_RUNNER:-just} install" >&2
        return 1
    }
    groups_load || return 1
    migrate="$SELECTION_MIGRATE" old="$SELECTION_OLD" before="$DOTFILES_SELECTION_VALUE"
    picked="$(install_tree pick \
        "--selection=${DOTFILES_SELECTION_VALUE}" \
        "--env-file=${env_file}")" || status=$?
    if [ "$status" -eq 2 ]; then
        return 0
    fi
    if [ "$status" -ne 0 ]; then
        return "$status"
    fi
    selection_write "$picked" || return 1
    [ "$migrate" = false ] || selection_migrated_info "$old" "$before"
    echo "[INFO] Selection: ${DOTFILES_SELECTION_VALUE:-required nodes only}"
    if [ "$command" = disable ]; then
        echo "[INFO] Installed elements stay on this machine;" \
            "dotfiles no longer install or update them"
        return 0
    fi
    "$(dirname "${BASH_SOURCE[0]}")/../install.sh"
}

# Change the selection. Enable then installs the elements of the selection.
groups_apply() {
    groups_change "$1" "$2" || return 1
    [ "$1" = disable ] || "$(dirname "${BASH_SOURCE[0]}")/../install.sh"
}

groups_main() {
    case "${1:-}:${2:-}" in
    show:) groups_show ;;
    enable: | disable:)
        groups_pick "$1"
        ;;
    enable:?* | disable:?*) groups_apply "$1" "$2" ;;
    *)
        if [ "${DOTFILES_RUNNER:-just}" = make ]; then
            echo "Usage: make groups | make enable [path=PATH] | make disable [path=PATH]" >&2
        else
            echo "Usage: $0 show | enable [path] | disable [path]" >&2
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
