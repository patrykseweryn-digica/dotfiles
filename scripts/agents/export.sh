# shellcheck shell=bash
# Clean-checkout export guard, rollback, JSON settings export, and cmd_export orchestrator.

build_json_settings_candidate() {
    local runtime="$1" live="$2" template="$3" target="$4"
    [ -f "$live" ] || {
        echo "[ERROR] ${runtime} settings missing: $live" >&2
        return 1
    }
    validate_json_config "$live" "${runtime}-install" || return 1
    validate_json_config "$template" "${runtime}-install" || return 1
    if [ "$runtime" = pi ]; then
        validate_pi_settings_template "$template" || return 1
    fi

    jq -S -L "${DOTFILES_DIR}/scripts" --arg runtime "$runtime" \
        --slurpfile managed "$template" '
        include "claude-herdr-hook";
        def unpin_pi_package:
            if startswith("npm:") then
                sub("@[^@/]+$"; "")
            elif startswith("git:") and test("/[^@/]+@[^/]+$") then
                sub("@[^@/]+$"; "")
            else . end;
        def import_managed($live; $wanted):
            reduce ($wanted | keys_unsorted[]) as $key ($wanted;
                if ($live | has($key)) then
                    .[$key] = (
                        if (($wanted[$key] | type) == "object" and
                            ($live[$key] | type) == "object") then
                            import_managed($live[$key]; $wanted[$key])
                        else
                            $live[$key]
                        end
                    )
                else . end
            );
        (if $runtime == "claude" then
            normalize_herdr_hook |
            .permissions.allow = ((.permissions.allow // []) |
                map(select(
                    (startswith("mcp__") and endswith("__*")) | not
                )))
         elif $runtime == "pi" then
            .packages = ((.packages // []) | map(
                if type == "object" then .source |= unpin_pi_package
                else unpin_pi_package end
            ))
         else . end) as $live |
        import_managed($live; $managed[0])
    ' "$live" >"$target"
}

validate_settings_candidate() {
    local label="$1" candidate="$2"
    if grep -F "$HOME/" "$candidate" >/dev/null 2>&1 ||
        grep -E '(^|[[:space:]"=])/(Users|home)/' \
            "$candidate" >/dev/null 2>&1; then
        echo "[ERROR] ${label} export contains a local home path" >&2
        return 1
    fi
    case "$candidate" in
    *.json)
        jq -e '
            [paths(scalars) as $path |
                ($path[-1] | tostring | ascii_downcase) |
                select(test(
                    "(^|_)(access_?token|refresh_?token|api_?key|" +
                    "secret|password|oauth|session_?id|cache)(_.*)?$"
                ))
            ] | length == 0
        ' "$candidate" >/dev/null || {
            echo "[ERROR] ${label} export contains local secret state" >&2
            return 1
        }
        ;;
    esac
}

validate_mcp_candidate() {
    local candidate="$1" rows classified
    rows="$(mktemp)"
    classified="$(mktemp)"
    jq -c 'to_entries[] | {
        runtime: "candidate", name: .key, server: .value
    }' "$candidate" >"$rows" || {
        rm -f "$rows" "$classified"
        return 1
    }
    classify_mcp_rows "$rows" "$classified" || {
        rm -f "$rows" "$classified"
        return 1
    }
    if ! jq -es 'all(.[]; .portable)' "$classified" >/dev/null; then
        echo "[ERROR] MCP export contains a local path or secret" >&2
        rm -f "$rows" "$classified"
        return 1
    fi
    rm -f "$rows" "$classified"
}

# shellcheck source=scripts/checkout.sh
source "$DOTFILES_DIR/scripts/checkout.sh"

require_clean_export_checkout() {
    local dirty
    git -C "$EXPORT_GIT_DIR" rev-parse --is-inside-work-tree \
        >/dev/null 2>&1 || {
        echo "[ERROR] Export requires a Git checkout: $EXPORT_GIT_DIR" >&2
        return 1
    }
    dirty="$(checkout_changes "$EXPORT_GIT_DIR")" || {
        echo "[ERROR] Could not inspect export checkout" >&2
        return 1
    }
    if [ -n "$dirty" ]; then
        echo "[ERROR] Export requires a clean checkout. Run: $(checkout_hint)" >&2
        return 1
    fi
}

rollback_export_targets() {
    local backup_root="$1" last="$2" failed=false index target backup
    for ((index = 0; index <= last; index++)); do
        target="${EXPORT_TARGETS[$index]}"
        backup="${backup_root}/${index}"
        if [ -f "$backup" ]; then
            cp -p "$backup" "$target" || {
                echo "[ERROR] Cannot restore $target from $backup" >&2
                failed=true
            }
        else
            rm -f "$target" || {
                echo "[ERROR] Cannot remove new export target: $target" >&2
                failed=true
            }
        fi
    done
    [ "$failed" = false ]
}

apply_export_candidates() {
    # Both callers delete the staging directory even when recovery fails.
    local backup_root="${1}.backups"
    local index target candidate last=-1
    mkdir -m 700 "$backup_root" || return 1
    for index in "${!EXPORT_TARGETS[@]}"; do
        target="${EXPORT_TARGETS[$index]}"
        if [ -e "$target" ] && ! cp -a "$target" "${backup_root}/${index}"; then
            rm -rf "$backup_root"
            return 1
        fi
    done
    for index in "${!EXPORT_TARGETS[@]}"; do
        target="${EXPORT_TARGETS[$index]}"
        candidate="${EXPORT_CANDIDATES[$index]}"
        if mkdir -p "$(dirname "$target")"; then
            last=$index
            cp "$candidate" "$target" && continue
        fi
        echo "[ERROR] Export apply failed; rolling back checkout" >&2
        if rollback_export_targets "$backup_root" "$last"; then
            rm -rf "$backup_root"
        else
            echo "[ERROR] Export rollback incomplete; backups retained at $backup_root" >&2
        fi
        return 1
    done
    rm -rf "$backup_root"
}

cmd_export() {
    if [ "$#" -eq 1 ] && [ "$1" = skills ]; then
        cmd_export_skills
        return
    fi
    [ "$#" -eq 0 ] || {
        echo "Usage: $0 export [skills]" >&2
        return 1
    }
    require_clean_export_checkout || return 1

    local root candidate target label reply index
    local codex_plan="" codex_python="" codex_plugin_error=""
    local codex_plugin_plan=""
    root="$(mktemp -d)" || return 1
    EXPORT_TARGETS=()
    EXPORT_CANDIDATES=()
    EXPORT_LABELS=()

    candidate="${root}/codex-settings.toml"
    codex_toml import "$candidate" || { rm -rf "$root"; return 1; }
    validate_settings_candidate "Codex settings" "$candidate" || {
        rm -rf "$root"
        return 1
    }
    if ! cmp -s "$CODEX_SETTINGS_TEMPLATE" "$candidate"; then
        EXPORT_TARGETS+=("$CODEX_SETTINGS_TEMPLATE")
        EXPORT_CANDIDATES+=("$candidate")
        EXPORT_LABELS+=("Codex settings")
    fi

    if [ -f "$CODEX_CONFIG" ] && codex_python="$(codex_check_python)"; then
        if ! codex_plan="$("$codex_python" -IB \
            "${DOTFILES_DIR}/scripts/codex-toml.py" plan "$CODEX_CONFIG" \
            "$CODEX_SETTINGS_TEMPLATE" "$MCP_SERVERS" "$CODEX_HOME" \
            2>/dev/null)"; then
            codex_plan=""
        fi
    fi
    if [ -n "$codex_plan" ] && [ -z "${CODEX_PLUGIN_LIST_FILE:-}" ]; then
        if codex_plugin_error="$(jq -er '.pluginError' \
            <<<"$codex_plan" 2>/dev/null)"; then
            echo "[ERROR] $codex_plugin_error" >&2
            rm -rf "$root"
            return 1
        fi
        if [ -d "${CODEX_HOME}/.tmp/marketplaces" ] ||
            jq -e '(.marketplaces // [] | length > 0) or
                (.installed // [] | length > 0)' \
                <<<"$codex_plan" >/dev/null 2>&1; then
            codex_plugin_plan="$codex_plan"
        fi
    fi

    while IFS='|' read -r label target candidate runtime live; do
        build_json_settings_candidate "$runtime" "$live" "$target" \
            "$candidate" || { rm -rf "$root"; return 1; }
        validate_settings_candidate "$label" "$candidate" || {
            rm -rf "$root"
            return 1
        }
        if ! jq -e --slurpfile candidate "$candidate" \
            '. == $candidate[0]' "$target" >/dev/null; then
            EXPORT_TARGETS+=("$target")
            EXPORT_CANDIDATES+=("$candidate")
            EXPORT_LABELS+=("$label")
            fi
    done <<EOF
Claude settings|$CLAUDE_TEMPLATE_FILE|${root}/claude.json|claude|$CLAUDE_SETTINGS_FILE
Pi settings|$PI_SETTINGS_TEMPLATE|${root}/pi-settings.json|pi|$PI_SETTINGS_FILE
EOF

    candidate="${root}/mcp-servers.json"
    build_mcp_candidate "$candidate" true || { rm -rf "$root"; return 1; }
    validate_mcp_candidate "$candidate" || { rm -rf "$root"; return 1; }
    if ! cmp -s "$MCP_SERVERS" "$candidate"; then
        EXPORT_TARGETS+=("$MCP_SERVERS")
        EXPORT_CANDIDATES+=("$candidate")
        EXPORT_LABELS+=("MCP inventory")
    fi

    local skill_lock="${root}/skill-lock.json" skill_changed=false
    build_skill_export_candidate "$skill_lock" || {
        rm -rf "$root"
        return 1
    }
    if ! cmp -s "$SKILL_LOCK_REPO" "$skill_lock"; then
        skill_changed=true
        EXPORT_TARGETS+=("$SKILL_LOCK_REPO")
        EXPORT_CANDIDATES+=("$skill_lock")
        EXPORT_LABELS+=("Skill inventory")
    fi

    local plugin_candidate="${root}/plugin-manifest.json"
    local requested_quiet="$QUIET"
    QUIET=true
    if ! codex_plan="$codex_plugin_plan" \
        build_plugin_candidate "$plugin_candidate"; then
        QUIET="$requested_quiet"
        rm -rf "$root"
        return 1
    fi
    QUIET="$requested_quiet"
    if ! cmp -s "$PLUGIN_MANIFEST" "$plugin_candidate"; then
        EXPORT_TARGETS+=("$PLUGIN_MANIFEST")
        EXPORT_CANDIDATES+=("$plugin_candidate")
        EXPORT_LABELS+=("Plugin membership")
    fi

    local tool_candidate="${root}/tool-versions.json"
    local tool_report="${root}/tool-candidates.txt"
    AGENT_TOOL_VERSIONS="$TOOL_INVENTORY" \
        "$AGENT_TOOLS" export-candidate "$tool_candidate" "$tool_report" || {
        rm -rf "$root"
        return 1
    }
    while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        echo "[CANDIDATE] Tool ${candidate} needs a source and installer"
    done <"$tool_report"
    if ! cmp -s "$TOOL_INVENTORY" "$tool_candidate"; then
        EXPORT_TARGETS+=("$TOOL_INVENTORY")
        EXPORT_CANDIDATES+=("$tool_candidate")
        EXPORT_LABELS+=("Tool inventory")
    fi

    if [ "${#EXPORT_TARGETS[@]}" -eq 0 ]; then
        rm -rf "$root"
        log_info "Portable repository state already matches live state"
        return 0
    fi

    echo "[INFO] Export plan"
    for index in "${!EXPORT_TARGETS[@]}"; do
        echo "[PLAN] ${EXPORT_LABELS[$index]}: ${EXPORT_TARGETS[$index]}"
        diff -u "${EXPORT_TARGETS[$index]}" \
            "${EXPORT_CANDIDATES[$index]}" || true
    done
    printf 'Apply this export plan? [y/N] '
    read -r reply || reply=""
    case "$reply" in
    y | Y | yes | YES)
        if [ "$skill_changed" = true ]; then
            preflight_skill_candidate "$skill_lock" || { rm -rf "$root"; return 1; }
        fi
        require_clean_export_checkout || { rm -rf "$root"; return 1; }
        if ! apply_export_candidates "$root"; then
            rm -rf "$root"
            return 1
        fi
        ;;
    *)
        rm -rf "$root"
        echo "[ERROR] Export cancelled; checkout unchanged" >&2
        return 1
        ;;
    esac
    rm -rf "$root"
    log_info "Exported portable state to the checkout"
}
