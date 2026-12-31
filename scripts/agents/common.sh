# shellcheck shell=bash
# Shared runtime selection, JSON config, and state-plan helpers for sync-agents.sh.

AGENT_INVENTORIES_PREPARED=false
AGENT_EXCLUDED_FILE=""
# The runtimes whose harness is active. Apply and check commands narrow
# this in prepare_selected_agent_inventories; export, pull and preflight
# commands see all runtimes.
AGENT_RUNTIMES="codex claude pi"

log_info() {
    [ "$QUIET" = true ] && return
    echo "[INFO] $*"
}

# Private skill sources. A machine may have no access to them, so sync skips
# them there. Any other source that Git cannot read stops the sync.
PRIVATE_SKILL_SOURCES="p-severin/skills-private"

# Record the private sources this machine cannot read, one per line. Status is
# offline and reads this record. Git answers the same for a missing repository
# and for no access.
check_private_skill_access() {
    local source url answer denied=""
    for source in $PRIVATE_SKILL_SOURCES; do
        url="$(jq -r --arg source "$source" \
            'first(.skills[] | select(.source == $source) | .sourceUrl) // empty' \
            "$SKILL_LOCK_REPO" 2>/dev/null)" || url=""
        [ -n "$url" ] || continue
        # shellcheck disable=SC2016 # The child shell expands $1.
        answer="$(operation_run "skill source $source" "check access" query \
            --stdout --optional -- env LC_ALL=C GIT_TERMINAL_PROMPT=0 \
            bash -c 'git ls-remote "$1" HEAD 2>&1' _ "$url")" && continue
        case "$answer" in
        *"Repository not found"* | *"could not read Username"*)
            denied+="${source}"$'\n'
            [ "$QUIET" = true ] ||
                echo "[WARN] No access to ${source}; its skills are skipped" >&2
            ;;
        esac
    done
    if [ -n "$denied" ]; then
        mkdir -p "${SKILL_NO_ACCESS%/*}" && printf '%s' "$denied" >"$SKILL_NO_ACCESS"
    else
        rm -f "$SKILL_NO_ACCESS"
    fi
}

# Return 0 when at least one active agent category excludes an element.
agent_inventories_need_filtering() {
    local skills_on=false mcp_on=false plugins_on=false line
    ! path_active agents/skills || skills_on=true
    ! path_active agents/mcp || mcp_on=true
    ! path_active agents/plugins || plugins_on=true
    if [ "$skills_on" = true ] && [ -s "$SKILL_NO_ACCESS" ]; then return 0; fi
    # Claude settings embed permissions and plugin state from both inventories.
    if path_active agents/config/claude &&
        { [ "$plugins_on" = false ] || [ "$mcp_on" = false ]; }; then
        return 0
    fi
    while IFS= read -r line; do
        case "$line" in
        agents/skills/*$'\t'*)
            [ "$skills_on" = true ] || continue
            case "$line" in *$'\t'selected$'\t'*) ;; *) return 0 ;; esac
            ;;
        agents/mcp/*$'\t'*)
            [ "$mcp_on" = true ] || continue
            case "$line" in *$'\t'selected$'\t'*) ;; *) return 0 ;; esac
            ;;
        agents/plugins/*$'\t'*)
            [ "$plugins_on" = true ] || continue
            case "$line" in *$'\t'selected$'\t'*) ;; *) return 0 ;; esac
            ;;
        esac
    done <<<"$DOTFILES_RESOLVED_STATES"
    return 1
}

# Point the inventory variables at copies that keep only the selected
# skills, plugins and MCP servers. Record the excluded ones in
# AGENT_EXCLUDED_FILE so planners and writers leave them alone.
# install-tree.py owns the element rules. An invalid inventory stays as it
# is, so that its own check reports it.
prepare_selected_agent_inventories() {
    [ "$AGENT_INVENTORIES_PREPARED" = false ] || return 0
    paths_init_shared_cache || return 1
    paths_load || return 1
    groups_export_cache
    AGENT_RUNTIMES="$(active_agent_runtimes)" || return 1
    if ! agent_inventories_need_filtering; then
        AGENT_EXCLUDED_FILE=""
        AGENT_INVENTORIES_PREPARED=true
        return 0
    fi
    AGENT_FILTER_TMPDIR="$(mktemp -d)" || return 1
    local dir="$AGENT_FILTER_TMPDIR"
    local claude_shared=false codex_shared=false source
    [ "$CLAUDE_MANIFEST" != "$PLUGIN_MANIFEST" ] || claude_shared=true
    [ "$CODEX_PLUGIN_MANIFEST" != "$PLUGIN_MANIFEST" ] || codex_shared=true
    local resolved_input="${dir}/resolved.json"
    if [ -n "${DOTFILES_RESOLVED_JSON_FILE:-}" ] &&
        [ -f "$DOTFILES_RESOLVED_JSON_FILE" ]; then
        resolved_input="$DOTFILES_RESOLVED_JSON_FILE"
    else
        printf '%s\n' "$DOTFILES_RESOLVED_JSON" >"$resolved_input" || return 1
    fi
    local -a args=(
        --resolved "$resolved_input" --excluded "${dir}/excluded.json"
        --skills "$SKILL_LOCK_REPO" "${dir}/skill-lock.json"
        --mcp "$MCP_SERVERS" "${dir}/mcp-servers.json"
        --plugins "$PLUGIN_MANIFEST" "${dir}/plugin-manifest.json"
    )
    [ "$claude_shared" = true ] ||
        args+=(--plugins "$CLAUDE_MANIFEST" "${dir}/claude-manifest.json")
    [ "$codex_shared" = true ] ||
        args+=(--plugins "$CODEX_PLUGIN_MANIFEST" "${dir}/codex-manifest.json")
    if [ -f "$SKILL_NO_ACCESS" ]; then
        while IFS= read -r source; do
            args+=(--no-access "$source")
        done <"$SKILL_NO_ACCESS"
    fi
    install_tree agents "${args[@]}" || return 1

    export AGENT_EXCLUDED_FILE="${dir}/excluded.json"
    [ ! -f "${dir}/skill-lock.json" ] || SKILL_LOCK_REPO="${dir}/skill-lock.json"
    [ ! -f "${dir}/mcp-servers.json" ] || MCP_SERVERS="${dir}/mcp-servers.json"
    [ ! -f "${dir}/plugin-manifest.json" ] ||
        PLUGIN_MANIFEST="${dir}/plugin-manifest.json"
    if [ "$claude_shared" = true ]; then
        CLAUDE_MANIFEST="$PLUGIN_MANIFEST"
    elif [ -f "${dir}/claude-manifest.json" ]; then
        CLAUDE_MANIFEST="${dir}/claude-manifest.json"
    fi
    if [ "$codex_shared" = true ]; then
        CODEX_PLUGIN_MANIFEST="$PLUGIN_MANIFEST"
    elif [ -f "${dir}/codex-manifest.json" ]; then
        CODEX_PLUGIN_MANIFEST="${dir}/codex-manifest.json"
    fi
    AGENT_INVENTORIES_PREPARED=true
}

# Print the agent runtimes whose harness is active.
active_agent_runtimes() {
    local name title harness
    while read -r name title harness; do
        if path_active "$harness" || [[ " ${DOTFILES_ENABLE_DESTINATIONS:-} " == *" $harness "* ]]; then
            printf '%s ' "$name"
        fi
    done <<<"$AGENT_RUNTIME_TABLE"
}

runtime_active() {
    case " $AGENT_RUNTIMES " in
    *" $1 "*) return 0 ;;
    esac
    return 1
}

# Print a state plan SKIP row for each RUNTIME of CATEGORY whose harness is
# not active: "<runtime label> LABEL (<harness path>): <reason>".
skipped_runtime_rows() {
    local category="$1" label="$2" runtime name title harness
    shift 2
    for runtime in "$@"; do
        ! runtime_active "$runtime" || continue
        while read -r name title harness; do
            [ "$name" != "$runtime" ] ||
                path_skip_row "$category" "${title} ${label}" "$harness"
        done <<<"$AGENT_RUNTIME_TABLE"
    done
}

# Print the excluded repository elements of one kind as a JSON array.
# Kinds: skills, mcp, claudePlugins, codexPlugins, codexRemotePlugins,
# marketplaces, codexMarketplaces.
excluded_agent_json() {
    if [ -n "$AGENT_EXCLUDED_FILE" ]; then
        jq -c --arg kind "$1" '.[$kind]' "$AGENT_EXCLUDED_FILE"
    else
        echo '[]'
    fi
}

# Print the excluded repository elements of one kind, one per line.
excluded_agent_elements() {
    excluded_agent_json "$1" | jq -r '.[]'
}

# Print each skipped element of FIELD (skill, plugin, mcp) with its path and
# reason: as status TSV rows when CATEGORY is given, else as [SKIP] lines.
skipped_agent_elements() {
    local field="$1" category="${2:-}"
    jq -r --arg field "$field" --arg category "$category" "$ACTIVE_NODE_JQ"'
        .nodes[] |
        select(.[$field] != null and (active | not)) |
        (.[$field] + " (" + .path + "): " +
            (if (.reason // "") != "" then .reason else "not selected" end)) |
        if $category == "" then "[SKIP] " + .
        else "SKIP\t" + $category + "\tnone\t" + . end
    ' <<<"$DOTFILES_RESOLVED_JSON"
}

log_skipped_agent_elements() {
    [ "$QUIET" = false ] || return 0
    skipped_agent_elements "$1"
}

# Run a command from another directory inside one bounded operation.
run_in_dir() {
    cd "$1" || return 1
    shift
    "$@"
}

read_json_config() {
    local config="$1" repair="${2:-}"
    if { [ "$config" != - ] && [ ! -f "$config" ]; } ||
        ! jq -ces 'if length == 1 and (.[0] | type == "object") then .[0]
            else error("expected one JSON object") end' "$config" 2>/dev/null; then
        echo "[ERROR] Invalid JSON config; expected exactly one object: $config" >&2
        [ -z "$repair" ] || echo "Run: ./sync-agents.sh $repair" >&2
        return 1
    fi
}

validate_json_config() {
    read_json_config "$@" >/dev/null
}

emit_state_plan() {
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"
}

short_home_path() {
    case "$1" in
    "$HOME"/*) printf '%s/%s\n' '~' "${1#"$HOME"/}" ;;
    *) printf '%s\n' "$1" ;;
    esac
}

# Deduplicate newline-separated items, strip control characters, and cap length.
format_plan_list() {
    local raw="$1" limit="${2:-5}" sep="${3:-, }"
    local -a items=()
    local item shown="" count=0 idx=0

    while IFS= read -r item; do
        [ -n "$item" ] || continue
        items+=("$item")
    done < <(printf '%s\n' "$raw" | LC_ALL=C tr -d '\000-\011\013-\037\177' |
        LC_ALL=C sort -u)
    count="${#items[@]}"
    [ "$count" -gt 0 ] || return 0
    for item in "${items[@]}"; do
        if [ "$limit" -le 0 ] || [ "$idx" -lt "$limit" ]; then
            shown="${shown:+${shown}${sep}}${item}"
        fi
        idx=$((idx + 1))
    done
    if [ "$limit" -gt 0 ] && [ "$count" -gt "$limit" ]; then
        printf '%s (+%d more)\n' "$shown" "$((count - limit))"
    else
        printf '%s\n' "$shown"
    fi
}

plan_check() {
    local category="$1" label="$2" status=0
    shift 2

    "$@" >/dev/null 2>&1 || status=$?
    emit_plan_check "$status" "$category" "$label"
}

emit_plan_check() {
    local status="$1" category="$2" label="$3" detail="${4:-}"
    case "$status:$category" in
    0:*) emit_state_plan PASS "$category" none "$label state matches repository intent" ;;
    2:*)
        if [ -n "$detail" ]; then
            emit_state_plan UPDATE "$category" update \
                "$label state needs repository state (${detail})"
        else
            emit_state_plan UPDATE "$category" update \
                "$label state needs repository state"
        fi
        ;;
    3:*) emit_state_plan EXPORT "$category" export "$label state has portable local changes" ;;
    4:settings:codex) emit_state_plan FAIL "$category" update "$CODEX_CHECK_ENV_ERROR" ;;
    *)
        if [ -n "$detail" ]; then
            emit_state_plan FAIL "$category" update "$detail"
        else
            emit_state_plan FAIL "$category" update \
                "$label state is missing, invalid, or unreadable"
        fi
        ;;
    esac
}

merge_plan_status() {
    local current="$1" candidate="$2"

    case "$current:$candidate" in
    FAIL:* | *:FAIL) echo FAIL ;;
    EXPORT:* | *:EXPORT) echo EXPORT ;;
    UPDATE:* | *:UPDATE) echo UPDATE ;;
    *) echo PASS ;;
    esac
}

emit_category_plan() {
    local status="$1" category="$2" label="$3" names="${4:-}" detail="${5:-}"

    case "$status" in
    PASS) emit_state_plan PASS "$category" none "$label state matches repository intent" ;;
    UPDATE)
        if [ -n "$detail" ]; then
            emit_state_plan UPDATE "$category" update \
                "$label state needs repository state (${detail})"
        else
            emit_state_plan UPDATE "$category" update \
                "$label state needs repository state"
        fi
        ;;
    EXPORT)
        names="$(printf '%s\n' "$names" | LC_ALL=C sort -u |
            LC_ALL=C tr -d '\000-\011\013-\037\177' | paste -sd, -)"
        emit_state_plan EXPORT "$category" export "${label} local additions or changes: ${names}"
        ;;
    FAIL)
        if [ -n "$detail" ]; then
            emit_state_plan FAIL "$category" update \
                "$label state failed (${detail})"
        else
            emit_state_plan FAIL "$category" update \
                "$label state is missing, invalid, or conflicting"
        fi
        ;;
    esac
}
