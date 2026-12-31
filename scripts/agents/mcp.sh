# shellcheck shell=bash
# MCP server collection (Codex, Claude, Pi), classification, push, check, and plan.

# A retired server must trigger removal, not a local addition on the next export.
export RETIRED_MCP_SERVERS='["garmin-givemydata","playwright"]'
PI_TELEGRAM_SESSION='!cat ~/.pi/agent/telegram-bot.session-string'

selected_mcp_rows() {
    jq -c --argjson disabled "$(excluded_agent_json mcp)" '
        select(.name as $name | $disabled | index($name) | not)
    '
}

normalize_mcp_inventory() {
    jq -S '
        with_entries(
            .value = (
                if (.value.type == "http") then
                    {type: "http", url: .value.url}
                else
                    {
                        type: "stdio",
                        command: .value.command,
                        args: (.value.args // [])
                    }
                end
            )
        )
    ' "$1"
}

collect_codex_mcp() {
    [ -n "${codex_plan:-}" ] || command -v codex >/dev/null 2>&1 || {
        echo "[ERROR] Required codex CLI missing; run ./install.sh" >&2
        return 1
    }

    local raw
    if [ -n "${codex_plan:-}" ]; then
        raw="$(jq -ec '.mcp | arrays' <<<"$codex_plan")" || return 1
    else
        raw="$(codex mcp list --json)" || {
            echo "[ERROR] Failed to read Codex MCP state" >&2
            return 1
        }
    fi

    # A managed server that is off locally is still in sync.
    jq -c --slurpfile managed "$MCP_SERVERS" '
        .[]
        | .name as $name
        | select(.enabled != false or ($managed[0] | has($name)))
        | .transport
        | if .type == "stdio" then
            {
                runtime: "codex",
                name: $name,
                server: {
                    type: "stdio",
                    command: .command,
                    args: (.args // [])
                }
            }
          elif (.type == "streamable_http" or
                .type == "http" or
                .type == "sse") then
            {
                runtime: "codex",
                name: $name,
                server: {type: "http", url: .url}
            }
          else empty
          end
    ' <<<"$raw"
}

collect_claude_mcp() {
    local source_file="${1:-$CLAUDE_USER_CONFIG}"
    [ "$source_file" = - ] || [ -f "$source_file" ] || return 0

    jq -c '
        (.mcpServers // {})
        | to_entries[]
        | .key as $name
        | .value
        | if .type == "stdio" then
            {
                runtime: "claude",
                name: $name,
                server: {
                    type: "stdio",
                    command: .command,
                    args: (.args // [])
                }
            }
          elif (.type == "http" or .type == "sse") then
            {
                runtime: "claude",
                name: $name,
                server: {type: "http", url: .url}
            }
          else empty
          end
    ' "$source_file"
}

collect_pi_mcp() {
    local source_file="${1:-$PI_MCP_CONFIG}"
    [ "$source_file" = - ] || [ -f "$source_file" ] || return 0

    jq -c '
        (.mcpServers // {})
        | to_entries[]
        | select(.key != "jev" and .value.disabled != true)
        | .key as $name
        | .value
        | if .url then
            {
                runtime: "pi",
                name: $name,
                server: {type: "http", url: .url}
            }
          elif .command then
            {
                runtime: "pi",
                name: $name,
                server: {
                    type: "stdio",
                    command: .command,
                    args: (.args // [])
                }
            }
          else empty
          end
    ' "$source_file"
}

collect_json_mcp() {
    local runtime="$1" source_file="$2"
    [ "$source_file" = - ] || [ -s "$source_file" ] || return 0

    jq -c --arg runtime "$runtime" '
        (.mcpServers // {})
        | to_entries[]
        | select(.value.disabled != true)
        | .key as $name
        | .value
        | if .url then
            {
                runtime: $runtime,
                name: $name,
                server: {type: "http", url: .url}
            }
          elif .command then
            {
                runtime: $runtime,
                name: $name,
                server: {
                    type: "stdio",
                    command: .command,
                    args: (.args // [])
                }
            }
          else empty
          end
    ' "$source_file"
}

collect_antigravity_mcp() {
    collect_json_mcp antigravity "${1:-$ANTIGRAVITY_MCP_CONFIG}"
}

collect_cursor_mcp() {
    collect_json_mcp cursor "${1:-$CURSOR_MCP_CONFIG}"
}

# Kimi also holds machine-local servers, so only managed and retired ones count.
collect_kimi_mcp() {
    collect_json_mcp kimi "${1:-$KIMI_MCP_CONFIG}" |
        jq -c --slurpfile mcp "$MCP_SERVERS" --argjson retired "$RETIRED_MCP_SERVERS" '
            select(.name as $n | ($mcp[0] | has($n)) or ($retired | index($n) != null))'
}

available_mcp_runtimes() {
    runtime_active codex &&
        { [ -n "${codex_plan:-}" ] || command -v codex >/dev/null 2>&1; } &&
        echo codex
    runtime_active claude && [ -f "$CLAUDE_USER_CONFIG" ] && echo claude
    runtime_active pi && [ -f "$PI_MCP_CONFIG" ] && echo pi
    runtime_active antigravity && [ -s "$ANTIGRAVITY_MCP_CONFIG" ] && echo antigravity
    runtime_active cursor && [ -s "$CURSOR_MCP_CONFIG" ] && echo cursor
    return 0
}

collect_mcp_rows() {
    ! runtime_active codex || collect_codex_mcp || return 1
    ! runtime_active claude || collect_claude_mcp || return 1
    ! runtime_active pi || collect_pi_mcp || return 1
    ! runtime_active antigravity || collect_antigravity_mcp || return 1
    ! runtime_active cursor || collect_cursor_mcp || return 1
}

mcp_rows_to_inventory() {
    local rows_file="$1"
    local runtime="${2:-}"

    jq -S -s --arg runtime "$runtime" '
        map(select($runtime == "" or .runtime == $runtime))
        | sort_by(.name, .runtime)
        | group_by(.name)
        | map({key: .[0].name, value: .[0].server})
        | from_entries
    ' "$rows_file"
}

classify_mcp_rows() {
    local source="$1" target="$2"
    jq -c -s --arg home "$HOME" --slurpfile wanted "$MCP_SERVERS" '
        def sensitive:
            test(
                "(^|[-_=?&])((access)?token|api[-_]?key|secret|" +
                "password|oauth|authorization)(=|:|$)|\\bbearer\\s";
                "i"
            );
        def portable:
            all(.. | strings;
                (startswith($home + "/") or
                 test("^/(Users|home)/")) | not
            ) and
            if .type == "stdio" then
                (.command | startswith("/") | not) and
                all(.args[]?;
                    type != "string" or
                    ((startswith("/") or sensitive) | not)
                )
            elif .type == "http" then
                (.url |
                    (test("^[a-z][a-z0-9+.-]*://[^/@]+@"; "i") or
                     test(
                        "[?&]((access_?)?token|api_?key|secret|" +
                        "password|oauth)=";
                        "i"
                     )) | not
                )
            else false
            end;
        .[] as $row |
        $row + {
            managed: ($wanted[0] | has($row.name)),
            portable: ($row.server | portable)
        }
    ' "$source" >"$target"
}

filter_portable_mcp_rows() {
    local source="$1" target="$2" classified managed local_names
    classified="$(mktemp)"
    classify_mcp_rows "$source" "$classified" || {
        rm -f "$classified"
        return 1
    }
    managed="$(jq -rs '
        [.[] | select(.managed and (.portable | not)) | .name] |
        unique | .[:20] | join(", ")
    ' "$classified")"
    if [ -n "$managed" ]; then
        echo "[ERROR] Non-portable managed MCP servers: $managed" >&2
        rm -f "$classified"
        return 1
    fi
    local_names="$(jq -rs '
        [.[] | select((.managed | not) and (.portable | not)) | .name] |
        unique | .[:20] | join(", ")
    ' "$classified")"
    [ -z "$local_names" ] ||
        log_info "Keeping non-portable MCP servers local: $local_names"
    jq -c 'select(.managed or .portable) | del(.managed, .portable)' \
        "$classified" >"$target"
    rm -f "$classified"
}

build_mcp_candidate() {
    local candidate="$1"
    local preserve_managed="${2:-false}"
    local rows filtered runtimes conflicts merged
    rows="$(mktemp)"
    runtimes="$(available_mcp_runtimes)"
    [ -n "$runtimes" ] || {
        rm -f "$rows"
        echo "[ERROR] No supported runtime MCP state found" >&2
        return 1
    }
    collect_mcp_rows >"$rows" || {
        rm -f "$rows"
        return 1
    }
    filtered="$(mktemp)"
    filter_portable_mcp_rows "$rows" "$filtered" || {
        rm -f "$rows" "$filtered"
        return 1
    }
    jq -c --argjson retired "$RETIRED_MCP_SERVERS" 'select(.name as $n | $retired | index($n) == null)' \
        "$filtered" >"$rows" || { rm -f "$rows" "$filtered"; return 1; }
    rm -f "$filtered"

    if [ "$preserve_managed" = true ]; then
        conflicts=$(jq -s --slurpfile wanted "$MCP_SERVERS" '
            map(.name as $name | select(($wanted[0] | has($name)) | not))
            | sort_by(.name, .runtime)
            | group_by(.name)
            | map(select((map(.server | tojson) | unique | length) > 1))
            | map({
                name: .[0].name,
                definitions: map({runtime, server})
            })
        ' "$rows")
    else
        conflicts=$(jq -s '
            sort_by(.name, .runtime)
            | group_by(.name)
            | map(select((map(.server | tojson) | unique | length) > 1))
            | map({
                name: .[0].name,
                definitions: map({runtime, server})
            })
        ' "$rows")
    fi
    if [ "$(jq 'length' <<<"$conflicts")" -gt 0 ]; then
        echo "[ERROR] Conflicting MCP definitions; repository unchanged: $(
            jq -r 'map(.name) | unique | .[:20] | join(", ")' \
                <<<"$conflicts"
        )" >&2
        rm -f "$rows"
        return 1
    fi

    # Pi may be the only source of a pull. Its native Jev is not an MCP server.
    mcp_rows_to_inventory "$rows" | jq -S --slurpfile managed "$MCP_SERVERS" '
        if $managed[0].jev then .jev = $managed[0].jev else . end
    ' >"$candidate"
    if [ "$preserve_managed" = true ]; then
        merged="$(mktemp)"
        jq -S --slurpfile wanted "$MCP_SERVERS" '
            with_entries(
                .key as $key | select(($wanted[0] | has($key)) | not)
            ) as $local
            | $wanted[0] + $local
        ' "$candidate" >"$merged" || {
            rm -f "$rows" "$candidate" "$merged"
            return 1
        }
        mv "$merged" "$candidate"
    fi
    rm -f "$rows"
}

cmd_pull_mcp() {
    [ "$#" -eq 0 ] || {
        echo "[ERROR] pull-mcp takes no arguments" >&2
        return 1
    }

    local candidate current reply
    candidate="$(mktemp)"
    current="$(mktemp)"
    if ! build_mcp_candidate "$candidate"; then
        rm -f "$candidate" "$current"
        return 1
    fi
    validate_mcp_candidate "$candidate" || {
        rm -f "$candidate" "$current"
        return 1
    }
    normalize_mcp_inventory "$MCP_SERVERS" >"$current"

    if cmp -s "$current" "$candidate"; then
        rm -f "$current" "$candidate"
        log_info "Shared MCP inventory already matches live state"
        return 0
    fi

    diff -u "$current" "$candidate" || true
    printf 'Apply this MCP inventory? [y/N] '
    read -r reply || reply=""
    case "$reply" in
    y | Y | yes | YES)
        mv "$candidate" "$MCP_SERVERS"
        rm -f "$current"
        log_info "Updated $MCP_SERVERS from live state"
        ;;
    *)
        rm -f "$current" "$candidate"
        echo "[ERROR] MCP pull cancelled; repository unchanged" >&2
        return 1
        ;;
    esac
}

# Print runtime|config for the MCP config of each active runtime.
mcp_config_rows() {
    ! runtime_active codex || printf 'codex|%s\n' "$CODEX_CONFIG"
    ! runtime_active claude || printf 'claude|%s\n' "$CLAUDE_USER_CONFIG"
    ! runtime_active pi || printf 'pi|%s\n' "$PI_MCP_CONFIG"
    ! runtime_active antigravity || printf 'antigravity|%s\n' "$ANTIGRAVITY_MCP_CONFIG"
    ! runtime_active cursor || printf 'cursor|%s\n' "$CURSOR_MCP_CONFIG"
    ! runtime_active kimi || printf 'kimi|%s\n' "$KIMI_MCP_CONFIG"
}

# Jev is native in Pi. Grok only receives Jev, not the shared set.
jev_mcp() {
    local action="$1" python runtime
    local -a targets=()
    jq -e 'has("jev")' "$MCP_SERVERS" >/dev/null || return 0
    for runtime in codex claude antigravity cursor grok kimi; do
        if runtime_active "$runtime"; then targets+=("$runtime"); fi
    done
    [ "${#targets[@]}" -gt 0 ] || return 0
    local script="$DOTFILES_DIR/scripts/jev/sync.py"
    if [ "$action" = install ]; then
        uv run --quiet --no-project --script "$script" install "$MCP_SERVERS" "${targets[@]}"
    else
        python="$(codex_check_python)" || return 1
        "$python" -IB "$script" "$action" "$MCP_SERVERS" "${targets[@]}"
    fi
}

mcp_matches() {
    local runtime="$1" wanted="$2" actual="$3"
    if [ "$runtime" = pi ]; then
        jq -S 'del(.jev)' "$wanted" | cmp -s - "$actual"
    else
        cmp -s "$wanted" "$actual"
    fi
}

cmd_mcp_check() {
    local rows wanted actual runtime config classified failed=false
    if ! jev_mcp check; then
        echo "[ERROR] Jev runtime or Grok MCP config needs attention" >&2
        failed=true
    fi
    while IFS='|' read -r runtime config; do
        if [ ! -f "$config" ]; then
            echo "[ERROR] ${runtime} MCP config missing: $config" >&2
            failed=true
        elif [ "$runtime" != codex ]; then
            validate_json_config "$config" push-mcp || failed=true
        fi
    done < <(mcp_config_rows)
    if [ "$failed" = true ]; then
        echo "Run: ./sync-agents.sh push-mcp" >&2
        return 1
    fi

    rows="$(mktemp)"
    wanted="$(mktemp)"
    {
        collect_mcp_rows && { ! runtime_active kimi || collect_kimi_mcp; }
    } | selected_mcp_rows >"$rows" || {
        rm -f "$rows" "$wanted"
        return 1
    }
    normalize_mcp_inventory "$MCP_SERVERS" >"$wanted"

    for runtime in codex claude pi antigravity cursor kimi; do
        runtime_active "$runtime" || continue
        # The native Pi file also contains machine-local servers.
        if [ "$runtime" = pi ]; then
            classified="$(mktemp)"
            if ! classify_mcp_rows "$rows" "$classified" ||
                ! jq -c 'select(.runtime != "pi" or .managed or .portable)' \
                    "$classified" >"$rows"; then
                rm -f "$rows" "$wanted" "$classified"
                return 1
            fi
            rm -f "$classified"
        fi
        actual="$(mktemp)"
        mcp_rows_to_inventory "$rows" "$runtime" >"$actual"
        if [ "$runtime" = "codex" ]; then
            jq -S --slurpfile wanted "$wanted" '
                with_entries(
                    select(.key as $key | $wanted[0] | has($key))
                )
            ' "$actual" >"${actual}.managed"
            mv "${actual}.managed" "$actual"
        fi
        if mcp_matches "$runtime" "$wanted" "$actual"; then
            log_info "${runtime} MCP state matches shared inventory"
        else
            echo "[ERROR] ${runtime} MCP drift detected" >&2
            diff -u "$wanted" "$actual" >&2 || true
            failed=true
        fi
        rm -f "$actual"
    done

    rm -f "$rows" "$wanted"
    [ "$failed" = false ] || echo "Run: ./sync-agents.sh push-mcp" >&2
    [ "$failed" = false ]
}

# Only share the file-backed bot session. Other sessions keep their own lock policy.
pi_telegram_defaults_needed() {
    [ "$1" = "$HOME/.pi/agent/mcp.json" ] &&
        [ -s "$HOME/.pi/agent/telegram-bot.session-string" ] &&
        jq -e --slurpfile mcp "$MCP_SERVERS" --arg session "$PI_TELEGRAM_SESSION" '
            ($mcp[0] | has("telegram")) and
            (.mcpServers.telegram.env | .TELEGRAM_SESSION_STRING == null or
                (.TELEGRAM_SESSION_STRING == $session and .TELEGRAM_SESSION_LOCK == null))
        ' >/dev/null
}

render_pi_mcp_config() {
    local source_file="$1"
    local target_file="$2"

    local telegram_session="" config='{}'
    if [ -e "$source_file" ] || [ -L "$source_file" ]; then
        config="$(read_json_config "$source_file")" || return 1
    fi
    if pi_telegram_defaults_needed "$source_file" <<<"$config"; then
        telegram_session="$PI_TELEGRAM_SESSION"
    fi
    jq -S --slurpfile mcp "$MCP_SERVERS" --argjson retired "$RETIRED_MCP_SERVERS" \
        --arg telegram_session "$telegram_session" '
        (. // {})
        | .mcpServers = reduce ($mcp[0] | del(.jev) | to_entries[]) as $entry (
            ((.mcpServers // {}) | del(.[$retired[]]));
            .[$entry.key] as $live
            | .[$entry.key] = (
                (($live // {}) | del(.command, .args, .url, .type, .disabled))
                + ($entry.value
                    | if ((.type // "") == "http") then
                        {url}
                      else
                        {command, args: (.args // [])}
                      end)
                + (if (($entry.value.env? // null) | type) == "object" then
                    {env: $entry.value.env}
                  else
                    {}
                  end)
            )
        )
        | if $telegram_session != "" then
            .mcpServers.telegram.env.TELEGRAM_SESSION_STRING //= $telegram_session
            | .mcpServers.telegram.env.TELEGRAM_SESSION_LOCK //= "shared"
          else . end
    ' <<<"$config" >"$target_file"
}

sync_pi_mcp_config() {
    mkdir -p "$(dirname "$PI_MCP_CONFIG")" || return 1

    local tmp
    tmp="$(mktemp)" || return 1
    render_pi_mcp_config "$PI_MCP_CONFIG" "$tmp" || {
        rm -f "$tmp"
        return 1
    }

    if [ -f "$PI_MCP_CONFIG" ] &&
        cmp -s "$tmp" "$PI_MCP_CONFIG"; then
        rm -f "$tmp" || return 1
        log_info "Pi MCP config already in sync"
    else
        mv "$tmp" "$PI_MCP_CONFIG" || return 1
        log_info "Wrote $PI_MCP_CONFIG"
    fi
}

sync_claude_mcp_permissions() {
    local tmp
    tmp="$(mktemp)"
    mkdir -p "$(dirname "$CLAUDE_SETTINGS_FILE")"

    jq -S --slurpfile mcp "$MCP_SERVERS" --argjson disabled "$(excluded_agent_json mcp)" '
        ($disabled | map("mcp__" + . + "__*")) as $keep |
        ($mcp[0] | del(.jev) | keys | map("mcp__" + . + "__*")) as $wanted
        | .permissions.allow = (
            (.permissions.allow // [])
            | map(select(
                . as $rule | ($keep | index($rule)) != null or
                ((startswith("mcp__") and endswith("__*")) | not)
            ))
            | . + $wanted
        )
        | del(.mcpServers)
    ' < <(
        if [ -f "$CLAUDE_SETTINGS_FILE" ]; then
            cat "$CLAUDE_SETTINGS_FILE"
        else
            echo '{}'
        fi
    ) >"$tmp" || {
        rm -f "$tmp"
        echo "[ERROR] Failed to render Claude MCP permissions" >&2
        return 1
    }

    if [ -f "$CLAUDE_SETTINGS_FILE" ] &&
        cmp -s "$tmp" "$CLAUDE_SETTINGS_FILE"; then
        rm -f "$tmp"
        log_info "Claude MCP permissions already in sync"
    else
        mv "$tmp" "$CLAUDE_SETTINGS_FILE"
        log_info "Wrote MCP permissions to $CLAUDE_SETTINGS_FILE"
    fi
}

sync_claude_mcp_config() {
    local tmp
    tmp="$(mktemp)" || return 1
    mkdir -p "$(dirname "$CLAUDE_USER_CONFIG")" || {
        rm -f "$tmp"
        return 1
    }

    jq -S --slurpfile mcp "$MCP_SERVERS" --argjson retired "$RETIRED_MCP_SERVERS" '
        (. // {})
        | .mcpServers = reduce ($mcp[0] | to_entries[]) as $entry (
            ((.mcpServers // {}) | del(.[$retired[]]));
            .[$entry.key] as $live
            | .[$entry.key] = (
                $entry.value
                + if (($entry.value | has("env")) | not) and
                     (($live.env? // null) != null) then
                    {env: $live.env}
                  else {} end
                + if (($entry.value | has("headers")) | not) and
                     (($live.headers? // null) != null) then
                    {headers: $live.headers}
                  else {} end
            )
        )
    ' < <(
        if [ -f "$CLAUDE_USER_CONFIG" ]; then
            cat "$CLAUDE_USER_CONFIG"
        else
            echo '{}'
        fi
    ) >"$tmp" || {
        rm -f "$tmp"
        echo "[ERROR] Failed to render Claude MCP config" >&2
        return 1
    }

    if [ -f "$CLAUDE_USER_CONFIG" ] &&
        cmp -s "$tmp" "$CLAUDE_USER_CONFIG"; then
        rm -f "$tmp" || return 1
        log_info "Claude MCP config already in sync"
    else
        mv "$tmp" "$CLAUDE_USER_CONFIG" || return 1
        log_info "Wrote $CLAUDE_USER_CONFIG"
    fi
}

render_json_mcp_config() {
    local source_file="$1"
    local target_file="$2"
    local config='{}'
    if [ -s "$source_file" ]; then
        config="$(read_json_config "$source_file")" || return 1
    elif [ -L "$source_file" ] && [ ! -e "$source_file" ]; then
        echo "[ERROR] Broken MCP config symlink: $source_file" >&2
        return 1
    fi
    jq -S --slurpfile mcp "$MCP_SERVERS" --argjson retired "$RETIRED_MCP_SERVERS" '
        (. // {})
        | .mcpServers = reduce ($mcp[0] | to_entries[]) as $entry (
            ((.mcpServers // {}) | del(.[$retired[]]));
            .[$entry.key] as $live
            | .[$entry.key] = (
                (($live // {}) | del(.command, .args, .url, .type, .transport, .disabled))
                + ($entry.value
                    | if ((.type // "") == "http") then
                        {url}
                      else
                        {command, args: (.args // [])}
                      end)
                + (if (($entry.value.env? // null) | type) == "object" then
                    {env: $entry.value.env}
                  else
                    {}
                  end)
            )
        )
    ' <<<"$config" >"$target_file"
}

sync_json_mcp_config() {
    local label="$1" config_path="$2" tmp
    mkdir -p "$(dirname "$config_path")" || return 1
    tmp="$(mktemp)" || return 1
    render_json_mcp_config "$config_path" "$tmp" || {
        rm -f "$tmp"
        return 1
    }
    if [ -f "$config_path" ] && cmp -s "$tmp" "$config_path"; then
        rm -f "$tmp" || return 1
        log_info "${label} MCP config already in sync"
    else
        mv "$tmp" "$config_path" || return 1
        log_info "Wrote $config_path"
    fi
}

sync_antigravity_mcp_config() {
    sync_json_mcp_config Antigravity "$ANTIGRAVITY_MCP_CONFIG"
}

sync_cursor_mcp_config() {
    sync_json_mcp_config Cursor "$CURSOR_MCP_CONFIG"
}

sync_kimi_mcp_config() {
    if [ -L "$KIMI_MCP_CONFIG" ]; then
        echo "[ERROR] Refusing to replace a symlink: $KIMI_MCP_CONFIG" >&2
        return 1
    fi
    sync_json_mcp_config Kimi "$KIMI_MCP_CONFIG"
}

cmd_push_mcp() {
    log_skipped_agent_elements mcp
    jev_mcp install || return 1
    if runtime_active codex; then
        sync_codex_mcp_config || return 1
    fi
    if runtime_active claude; then
        sync_claude_mcp_config || return 1
        sync_claude_mcp_permissions || return 1
    fi
    if runtime_active pi; then
        sync_pi_mcp_config || return 1
    fi
    if runtime_active antigravity; then
        sync_antigravity_mcp_config || return 1
    fi
    if runtime_active cursor; then
        sync_cursor_mcp_config || return 1
    fi
    if runtime_active kimi; then
        sync_kimi_mcp_config
    fi
}

# Plan the MCP servers of each active runtime against the inventory.
cmd_mcp_plan() {
    local warning jev_status=0
    warning="$(jev_mcp plan)" || jev_status=$?
    plan_mcp_inventory "$jev_status" || return 1
    if [ -n "$warning" ]; then
        emit_state_plan WARN mcp none "$warning"
    fi
}

plan_mcp_inventory() {
    local claude_json="" pi_json="" antigravity_json="" cursor_json="" kimi_json=""
    local rows filtered wanted conflicts actual runtime names
    local missing_configs="" filter_err non_portable mcp_err drifted=""
    local retired_runtimes status=PASS
    case "$1" in
    0) ;;
    2) drifted="Jev runtime or Grok config" ;;
    *)
        emit_state_plan FAIL mcp none "Cannot check Jev runtime or Grok config"
        return 0
        ;;
    esac
    if runtime_active claude &&
        ! claude_json="$(read_json_config "$CLAUDE_USER_CONFIG")" &&
        { [ -e "$CLAUDE_USER_CONFIG" ] || [ -L "$CLAUDE_USER_CONFIG" ]; }; then
        emit_state_plan FAIL mcp none 'Claude MCP config is unreadable or invalid'
        return 0
    fi
    if runtime_active pi &&
        ! pi_json="$(read_json_config "$PI_MCP_CONFIG")" &&
        { [ -e "$PI_MCP_CONFIG" ] || [ -L "$PI_MCP_CONFIG" ]; }; then
        emit_state_plan FAIL mcp none 'Pi MCP config is unreadable or invalid'
        return 0
    fi
    if runtime_active antigravity && [ -s "$ANTIGRAVITY_MCP_CONFIG" ] &&
        ! antigravity_json="$(read_json_config "$ANTIGRAVITY_MCP_CONFIG")"; then
        emit_state_plan FAIL mcp none 'Antigravity MCP config is unreadable or invalid'
        return 0
    fi
    if runtime_active cursor && [ -s "$CURSOR_MCP_CONFIG" ] &&
        ! cursor_json="$(read_json_config "$CURSOR_MCP_CONFIG")"; then
        emit_state_plan FAIL mcp none 'Cursor MCP config is unreadable or invalid'
        return 0
    fi
    if runtime_active kimi && [ -s "$KIMI_MCP_CONFIG" ] &&
        ! kimi_json="$(read_json_config "$KIMI_MCP_CONFIG")"; then
        emit_state_plan FAIL mcp none 'Kimi MCP config is unreadable or invalid'
        return 0
    fi
    ! runtime_active codex || [ -f "$CODEX_CONFIG" ] ||
        missing_configs="${missing_configs:+${missing_configs}$'\n'}codex"
    ! runtime_active claude || [ -n "$claude_json" ] ||
        missing_configs="${missing_configs:+${missing_configs}$'\n'}claude"
    ! runtime_active pi || [ -n "$pi_json" ] ||
        missing_configs="${missing_configs:+${missing_configs}$'\n'}pi"
    ! runtime_active antigravity || [ -n "$antigravity_json" ] ||
        missing_configs="${missing_configs:+${missing_configs}$'\n'}antigravity"
    ! runtime_active cursor || [ -n "$cursor_json" ] ||
        missing_configs="${missing_configs:+${missing_configs}$'\n'}cursor"
    ! runtime_active kimi || [ -n "$kimi_json" ] ||
        missing_configs="${missing_configs:+${missing_configs}$'\n'}kimi"
    if [ -n "$missing_configs" ]; then
        emit_category_plan FAIL mcp MCP "" \
            "missing config: $(format_plan_list "$missing_configs")"
        return 0
    fi
    rows="$(mktemp)" || return 1
    wanted="$(mktemp)" || { rm -f "$rows"; return 1; }

    if ! normalize_mcp_inventory "$MCP_SERVERS" >"$wanted"; then
        rm -f "$rows" "$wanted"
        emit_category_plan FAIL mcp MCP "" "invalid repository MCP inventory"
        return 0
    fi
    if ! {
        { ! runtime_active codex || collect_codex_mcp; } &&
            { ! runtime_active claude || collect_claude_mcp - <<<"$claude_json"; } &&
            { ! runtime_active pi || collect_pi_mcp - <<<"$pi_json"; } &&
            { ! runtime_active antigravity || collect_antigravity_mcp - <<<"$antigravity_json"; } &&
            { ! runtime_active cursor || collect_cursor_mcp - <<<"$cursor_json"; } &&
            { ! runtime_active kimi || collect_kimi_mcp - <<<"$kimi_json"; }
    } | selected_mcp_rows >"$rows"; then
        rm -f "$rows" "$wanted"
        mcp_err="$(jq -r '.mcpError // empty' <<<"$codex_plan" 2>/dev/null || true)"
        emit_category_plan FAIL mcp MCP "" \
            "${mcp_err:-could not collect MCP servers}"
        return 0
    fi
    filtered="$(mktemp)"
    if ! filter_err="$(filter_portable_mcp_rows "$rows" "$filtered" 2>&1)"; then
        rm -f "$rows" "$filtered" "$wanted"
        non_portable="$(sed -n 's/^\[ERROR\] Managed MCP server '\''\([^'\'']*\)'\''.*/\1/p' \
            <<<"$filter_err")"
        if [ -n "$non_portable" ]; then
            emit_category_plan FAIL mcp MCP "" \
                "non-portable managed servers: $(format_plan_list "$non_portable")"
        else
            emit_category_plan FAIL mcp MCP "" "non-portable managed MCP server"
        fi
        return 0
    fi
    mv "$filtered" "$rows"

    filtered="$(mktemp)"
    if ! retired_runtimes="$(jq -r --argjson retired "$RETIRED_MCP_SERVERS" '
        select(.name as $n | $retired | index($n) != null) | .runtime' "$rows")" ||
        ! jq -c --argjson retired "$RETIRED_MCP_SERVERS" '
            select(.name as $n | $retired | index($n) == null)
        ' "$rows" >"$filtered"; then
        rm -f "$rows" "$wanted" "$filtered"
        return 1
    fi
    mv "$filtered" "$rows"

    conflicts="$(jq -r -s --slurpfile wanted "$wanted" '
        map(.name as $name | select(($wanted[0] | has($name)) | not)) |
        sort_by(.name, .runtime) | group_by(.name) |
        map(select((map(.server | tojson) | unique | length) > 1) | .[0].name) |
        .[]
    ' "$rows" 2>/dev/null)" || conflicts='(unreadable)'
    if [ -n "$conflicts" ]; then
        rm -f "$rows" "$wanted"
        emit_category_plan FAIL mcp MCP "" \
            "conflicting across runtimes: $(format_plan_list "$conflicts")"
        return 0
    fi

    names=$(mcp_rows_to_inventory "$rows" | jq -r --slurpfile wanted "$wanted" '
        keys[] | select(. as $name | $wanted[0] | has($name) | not) |
        [if . == "" then "(unnamed)" else . end] | @tsv
    ') || {
        rm -f "$rows" "$wanted"
        return 1
    }
    [ -z "$names" ] || status=EXPORT

    if [ -n "$drifted" ]; then
        status="$(merge_plan_status "$status" UPDATE)"
    fi
    for runtime in codex claude pi antigravity cursor kimi; do
        runtime_active "$runtime" || continue
        actual="$(mktemp)"
        mcp_rows_to_inventory "$rows" "$runtime" >"$actual"
        if ! mcp_matches "$runtime" "$wanted" "$actual" ||
            { [ "$runtime" = pi ] && pi_telegram_defaults_needed "$PI_MCP_CONFIG" <<<"$pi_json"; }; then
            status="$(merge_plan_status "$status" UPDATE)"
            drifted="${drifted:+${drifted}$'\n'}${runtime}"
        fi
        rm -f "$actual"
    done
    rm -f "$rows" "$wanted"
    if [ -n "$retired_runtimes" ]; then
        status="$(merge_plan_status "$status" UPDATE)"
        drifted="$(printf '%s\n' "$drifted" "$retired_runtimes" |
            awk 'NF && !seen[$0]++')"
    fi
    if [ "$status" = UPDATE ] && [ -n "$drifted" ]; then
        local detail
        detail="drifted: $(format_plan_list "$drifted")"
        emit_category_plan "$status" mcp MCP "$names" "$detail"
    else
        emit_category_plan "$status" mcp MCP "$names"
    fi
}
