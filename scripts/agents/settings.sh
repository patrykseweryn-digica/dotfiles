# shellcheck shell=bash
# Codex TOML and Claude Code settings rendering, check, install, and Herdr hook plan.

codex_toml() {
    local action="$1"
    shift
    command -v uv >/dev/null 2>&1 || {
        echo "[ERROR] uv is required for Codex settings; run ./install.sh" >&2
        return 1
    }
    operation_run "Codex settings" "$action with uv" fetch --stdout -- \
        uv run --quiet --no-project --script \
        "${DOTFILES_DIR}/scripts/codex-toml.py" \
        "$action" "$CODEX_CONFIG" "$CODEX_SETTINGS_TEMPLATE" "$MCP_SERVERS" "$@"
}

cmd_pull_codex_settings() {
    [ -f "$CODEX_CONFIG" ] || {
        echo "[ERROR] Codex config not found: $CODEX_CONFIG" >&2
        return 1
    }

    local candidate reply
    candidate="$(mktemp "${CODEX_SETTINGS_TEMPLATE}.XXXXXX")"
    codex_toml import "$candidate" || {
        rm -f "$candidate"
        return 1
    }
    if cmp -s "$CODEX_SETTINGS_TEMPLATE" "$candidate"; then
        rm -f "$candidate"
        log_info "Codex settings already match live state"
        return 0
    fi

    diff -u "$CODEX_SETTINGS_TEMPLATE" "$candidate" || true
    printf 'Apply these Codex settings? [y/N] '
    read -r reply || reply=""
    case "$reply" in
    y | Y | yes | YES)
        mv "$candidate" "$CODEX_SETTINGS_TEMPLATE"
        log_info "Updated $CODEX_SETTINGS_TEMPLATE from live state"
        ;;
    *)
        rm -f "$candidate"
        echo "[ERROR] Codex settings pull cancelled" >&2
        return 1
        ;;
    esac
}

sync_codex_mcp_config() {
    codex_toml install
}

cmd_codex_install() {
    log_info "Installing Codex agent config..."
    sync_codex_mcp_config || return 1
    link_file "$CODEX_AGENTS_SOURCE" "$CODEX_AGENTS_FILE"
}

CODEX_CHECK_ENV_ERROR='Codex settings check requires uv and a locally installed Python 3.11 or newer; run ./install.sh'

codex_check_python() {
    uv python find --no-project --no-config --no-cache --offline \
        --no-python-downloads '>=3.11' 2>/dev/null
}

cmd_codex_check() {
    local python status=0
    [ -f "$CODEX_CONFIG" ] || {
        echo "[ERROR] Required Codex config missing: $CODEX_CONFIG" >&2
        echo "Run: ./sync-agents.sh codex-install" >&2
        return 1
    }
    if python="$(codex_check_python)"; then
        "$python" -IB "${DOTFILES_DIR}/scripts/codex-toml.py" \
            check "$CODEX_CONFIG" "$CODEX_SETTINGS_TEMPLATE" "$MCP_SERVERS" || status=$?
    else
        status=4
    fi
    case "$status" in
    0) log_info "Codex config in sync" ;;
    4 | 126 | 127) echo "[ERROR] $CODEX_CHECK_ENV_ERROR" >&2; return 4 ;;
    *) return "$status" ;;
    esac
}

render_claude_settings() {
    local target_file="$1"

    [ -f "$CLAUDE_TEMPLATE_FILE" ] || {
        echo "[ERROR] Template not found: $CLAUDE_TEMPLATE_FILE" >&2
        return 1
    }
    validate_plugin_manifest "$CLAUDE_MANIFEST" || return 1

    local live=/dev/null
    [ ! -f "$CLAUDE_SETTINGS_FILE" ] || live="$CLAUDE_SETTINGS_FILE"
    jq -S --slurpfile m "$CLAUDE_MANIFEST" --slurpfile mcp "$MCP_SERVERS" \
        --slurpfile live "$live" --slurpfile off "${AGENT_EXCLUDED_FILE:-/dev/null}" '
        def preserved($keys):
            (. // {} | with_entries(select(.key as $k | $keys | index($k))));
        ($off[0].mcp // [] | map("mcp__" + . + "__*")) as $keep |
        ($live[0].permissions.allow // [] | map(select(. as $p | $keep | index($p)))) as $local |
        ($mcp[0] // {} | del(.jev) | keys | map("mcp__" + . + "__*")) as $mcp_permissions |
        .permissions.allow = ((.permissions.allow // []) as $allow |
            $allow + (($local + $mcp_permissions) - $allow)) |
        .enabledPlugins = ($m[0].plugins | to_entries |
            map(select(.value.claude != null) | {
                (.value.claude): true
            }) | add // {}) |
        .extraKnownMarketplaces = ($m[0].marketplaces // {} | to_entries |
            map({(.key): {"source": .value}}) | add // {}) |
        .enabledPlugins += ($live[0].enabledPlugins | preserved($off[0].claudePlugins // [])) |
        .extraKnownMarketplaces += ($live[0].extraKnownMarketplaces | preserved($off[0].marketplaces // [])) |
        # Claude Code saves the effort chosen for each model here, on its own.
        if $live[0].modelSettings then .modelSettings = $live[0].modelSettings else . end
    ' "$CLAUDE_TEMPLATE_FILE" >"$target_file"
}

cmd_claude_settings_check() {
    local settings
    settings="$(read_json_config "$CLAUDE_SETTINGS_FILE" claude-install)" || return 1
    check_claude_settings "$settings"
}

check_claude_settings() {
    local settings="$1" expected
    [ -n "$settings" ] || return 1
    expected="$(mktemp)"
    render_claude_settings "$expected" || {
        rm -f "$expected"
        return 1
    }
    if jq -e --slurpfile expected "$expected" \
        '. == $expected[0]' <<<"$settings" >/dev/null; then
        rm -f "$expected"
        log_info "Claude settings match template"
        return 0
    fi

    echo "[ERROR] Claude settings drift detected: $CLAUDE_SETTINGS_FILE" >&2
    echo "Run: ./sync-agents.sh claude-install" >&2
    diff -u "$expected" <(jq -S . <<<"$settings") >&2 || true
    rm -f "$expected"
    return 2
}

generate_claude_settings() {
    mkdir -p "$(dirname "$CLAUDE_SETTINGS_FILE")" || return 1
    local tmp="${CLAUDE_SETTINGS_FILE}.tmp"

    render_claude_settings "$tmp" || {
        rm -f "$tmp"
        return 1
    }
    if [ -f "$CLAUDE_SETTINGS_FILE" ] &&
        cmp -s "$tmp" "$CLAUDE_SETTINGS_FILE"; then
        rm -f "$tmp" || return 1
    else
        mv "$tmp" "$CLAUDE_SETTINGS_FILE" || return 1
        log_info "Wrote $CLAUDE_SETTINGS_FILE"
    fi
}

plan_claude_settings() {
    local settings="$1" expected diff_keys summary display_path
    display_path="$(short_home_path "$CLAUDE_SETTINGS_FILE")"
    if [ ! -e "$CLAUDE_SETTINGS_FILE" ] && [ ! -L "$CLAUDE_SETTINGS_FILE" ]; then
        emit_state_plan FAIL settings:claude update \
            "Claude settings file is missing: ${display_path}"
        return 0
    fi
    if [ -z "$settings" ]; then
        emit_state_plan FAIL settings:claude update \
            "Claude settings file is unreadable or invalid JSON: ${display_path}"
        return 0
    fi
    expected="$(mktemp)" || return 1
    if ! render_claude_settings "$expected" >/dev/null 2>&1; then
        rm -f "$expected"
        emit_state_plan FAIL settings:claude update \
            'Claude settings template or plugin manifest is invalid'
        return 0
    fi
    diff_keys="$(jq -r --slurpfile expected "$expected" '
        if type != "object" then "(not a JSON object)"
        elif . == $expected[0] then empty
        else
            . as $live | $expected[0] as $want |
            (([($live | keys[]), ($want | keys[])] | unique)[]) |
            select($live[.] != $want[.])
        end
    ' <<<"$settings" 2>/dev/null)" || {
        rm -f "$expected"
        emit_state_plan FAIL settings:claude update \
            "Claude settings file is unreadable or invalid JSON: ${display_path}"
        return 0
    }
    rm -f "$expected"
    if [ -z "$diff_keys" ]; then
        emit_plan_check 0 settings:claude "Claude settings"
    else
        summary="$(format_plan_list "$diff_keys")"
        emit_plan_check 2 settings:claude "Claude settings" "differs in: ${summary}"
    fi
}

plan_herdr_hook() {
    local settings="$1" hook="${HOME}/.claude/hooks/herdr-agent-state.sh"

    if [ -z "$settings" ]; then
        emit_state_plan FAIL hooks update 'Claude hook settings are missing or invalid'
    elif ! jq -e '.disableAllHooks != true and any(.hooks.SessionStart[]?.hooks[]?;
        .type == "command" and ((.command // "") | contains("herdr-agent-state.sh")))' \
        <<<"$settings" >/dev/null; then
        emit_state_plan SKIP hooks none 'Herdr hook is intentionally inactive'
    elif [ -f "$hook" ] && [ -r "$hook" ]; then
        emit_state_plan PASS hooks none 'Herdr hook is available'
    else
        emit_state_plan FAIL hooks update 'Enabled Herdr hook is missing or unreadable'
    fi
}

install_claude_config() {
    log_info "Installing Claude agent config..."
    link_file "$CLAUDE_AGENTS_SOURCE" "$CLAUDE_AGENTS_FILE" || return 1

    log_info "Installing Claude Code config..."
    mkdir -p "$AGENT_SKILLS_DIR" "$CLAUDE_SKILLS_DIR" || return 1

    generate_claude_settings
}

cmd_claude_install() {
    install_claude_config || return 1
    sync_claude_mcp_config || return 1

    cmd_claude_plugins_push || return 1

    log_info "Claude sync complete"
}
