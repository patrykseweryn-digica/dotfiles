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
# shellcheck source=scripts/agents/export-publish.sh
source "$DOTFILES_DIR/scripts/agents/export-publish.sh"
# shellcheck source=scripts/agents/export-undo.sh
source "$DOTFILES_DIR/scripts/agents/export-undo.sh"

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

require_export_picker() {
    if [ ! -t 0 ] || [ ! -t 1 ]; then
        echo '[ERROR] Selective export requires an interactive terminal' >&2
        return 1
    fi
    install_tree_ensure_python
    [ -x "${DOTFILES_PYTHON:-}" ] || {
        echo '[ERROR] Interactive export requires Python 3.11 or newer' >&2
        return 1
    }
}

# Read rows.json. Write the rows to save and to undo, or neither on cancel.
pick_export_changes() {
    local root="$1" status=0
    "$DOTFILES_PYTHON" -B "$DOTFILES_DIR/scripts/export_menu.py" "$root" || status=$?
    case "$status" in
    0) ;;
    130) log_info 'Export cancelled; nothing changed'; return 0 ;;
    *) echo '[ERROR] Export selection failed' >&2; return 1 ;;
    esac
}

# Name everything that follows a yes.
export_question() {
    local saves="$1" save="" undo=""
    [ "$UNDO_COUNT" -eq 0 ] || undo="undo $UNDO_COUNT on this machine"
    if [ "$saves" -gt 0 ]; then
        save="save $saves to the checkout only"
        [ -z "$EXPORT_BASE" ] || save="save $saves, then commit, push and merge"
    fi
    echo "Continue: ${undo}${undo:+${save:+; }}${save}?"
}

queue_export() {
    local target="$1" candidate="$2" label="$3"
    cmp -s "$target" "$candidate" && return 0
    cp "$target" "$candidate.base" || return 1
    EXPORT_TARGETS+=("$target")
    EXPORT_CANDIDATES+=("$candidate")
    EXPORT_LABELS+=("$label")
}

plan_settings_export() {
    local root="$1" candidate="$1/codex.toml" label target runtime live
    # Before the first install a machine has no settings to export.
    if [ -f "$CODEX_CONFIG" ]; then
        codex_toml import "$candidate" || return 1
        validate_settings_candidate "Codex settings" "$candidate" || return 1
        queue_export "$CODEX_SETTINGS_TEMPLATE" "$candidate" "Codex settings" || return 1
    else
        echo "[SKIP] Codex settings: $CODEX_CONFIG does not exist"
    fi

    while IFS='|' read -r label target candidate runtime live; do
        if [ ! -f "$live" ]; then
            echo "[SKIP] ${label}: $live does not exist"
            continue
        fi
        build_json_settings_candidate "$runtime" "$live" "$target" "$candidate" || return 1
        validate_settings_candidate "$label" "$candidate" || return 1
        if ! jq -e --slurpfile candidate "$candidate" '. == $candidate[0]' "$target" >/dev/null; then
            queue_export "$target" "$candidate" "$label" || return 1
        fi
    done <<EOF
Claude settings|$CLAUDE_TEMPLATE_FILE|$root/claude.json|claude|$CLAUDE_SETTINGS_FILE
Pi settings|$PI_SETTINGS_TEMPLATE|$root/pi.json|pi|$PI_SETTINGS_FILE
EOF
}

plan_plugin_export() {
    local root="$1" codex_plugin_plan="" codex_plugin_error=""
    if [ -n "$codex_plan" ] && [ -z "${CODEX_PLUGIN_LIST_FILE:-}" ]; then
        if codex_plugin_error="$(jq -er '.pluginError' \
            <<<"$codex_plan" 2>/dev/null)"; then
            echo "[ERROR] $codex_plugin_error" >&2
            return 1
        fi
        if [ -d "${CODEX_HOME}/.tmp/marketplaces" ] ||
            jq -e '(.marketplaces // [] | length > 0) or
                (.installed // [] | length > 0)' \
                <<<"$codex_plan" >/dev/null 2>&1; then
            codex_plugin_plan="$codex_plan"
        fi
    fi
    QUIET=true codex_plan="$codex_plugin_plan" build_plugin_candidate "$root/plugins.json" || return 1
    queue_export "$PLUGIN_MANIFEST" "$root/plugins.json" "Plugin membership"
}

plan_tool_export() {
    local root="$1" candidate
    local tool_candidate="${root}/tools.json"
    local tool_report="${root}/tool-candidates.txt"
    AGENT_TOOL_VERSIONS="$TOOL_INVENTORY" \
        "$AGENT_TOOLS" export-candidate "$tool_candidate" "$tool_report" || return 1
    while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        echo "[CANDIDATE] Tool ${candidate} needs a source and installer"
    done <"$tool_report"
    queue_export "$TOOL_INVENTORY" "$tool_candidate" "Tool inventory"
}

plan_export() {
    local root="$1" scope="$2" codex_plan="" codex_python=""
    if [ -z "$scope" ] || [ "$scope" = settings ]; then
        plan_settings_export "$root" || return 1
    fi
    if [ -z "$scope" ] || [ "$scope" = mcp ] || [ "$scope" = plugins ]; then
        if [ -f "$CODEX_CONFIG" ] && codex_python="$(codex_check_python)"; then
            if ! codex_plan="$("$codex_python" -IB \
                "${DOTFILES_DIR}/scripts/codex-toml.py" plan "$CODEX_CONFIG" \
                "$CODEX_SETTINGS_TEMPLATE" "$MCP_SERVERS" "$CODEX_HOME" \
                2>/dev/null)"; then
                codex_plan=""
            fi
        fi
    fi
    if [ -z "$scope" ] || [ "$scope" = mcp ]; then
        build_mcp_candidate "$root/mcp.json" true || return 1
        validate_mcp_candidate "$root/mcp.json" || return 1
        queue_export "$MCP_SERVERS" "$root/mcp.json" "MCP inventory" || return 1
    fi
    if [ -z "$scope" ]; then
        build_skill_export_candidate "$root/skills.json" || return 1
        queue_export "$SKILL_LOCK_REPO" "$root/skills.json" "Skill inventory" || return 1
    fi
    if [ -z "$scope" ] || [ "$scope" = plugins ]; then
        plan_plugin_export "$root" || return 1
    fi
    if [ -z "$scope" ] || [ "$scope" = tools ]; then
        plan_tool_export "$root" || return 1
    fi
}

select_export_changes() {
    local root="$1" index candidate
    local -a python targets candidates labels
    if [ -f "$root/codex.toml.base" ] || ! command -v python3 >/dev/null; then
        python=(uv run --quiet --no-project --script)
    else
        python=(python3 -I)
    fi
    python+=("$DOTFILES_DIR/scripts/export-changes.py" "$root")
    "${python[@]}" || return 1
    if jq -e 'length == 0' "$root/rows.json" >/dev/null; then
        log_info "No changes to export"
    else
        pick_export_changes "$root" || return 1
    fi
    if [ ! -e "$root/selected" ]; then
        EXPORT_TARGETS=()
        return 0
    fi
    "${python[@]}" || return 1
    UNDO_COUNT="$(jq length "$root/undo.json")" || return 1
    if [ ! -s "$root/selected" ]; then
        EXPORT_TARGETS=()
        return 0
    fi
    for index in "${!EXPORT_TARGETS[@]}"; do
        candidate="${EXPORT_CANDIDATES[$index]}"
        [ -f "$candidate" ] || continue
        if [ "$candidate" = "$root/plugins.json" ]; then
            validate_plugin_manifest "$candidate" || return 1
        fi
        targets+=("${EXPORT_TARGETS[$index]}")
        candidates+=("$candidate")
        labels+=("${EXPORT_LABELS[$index]}")
    done
    [ "${#targets[@]}" -gt 0 ] || { echo "[ERROR] Invalid export selection" >&2; return 1; }
    EXPORT_TARGETS=("${targets[@]}")
    EXPORT_CANDIDATES=("${candidates[@]}")
    EXPORT_LABELS=("${labels[@]}")
}

cmd_export() (
    local scope="${1:-}" root index reply interactive=false
    local EXPORT_BASE="" UNDO_COUNT=0 failed=false
    case "$#:$scope" in
    0: | 1:settings | 1:mcp | 1:plugins | 1:tools) ;;
    1:skills) cmd_export_skills; return ;;
    *)
        echo "Usage: $0 export [settings|mcp|skills|plugins|tools]" >&2
        return 1
        ;;
    esac
    require_clean_export_checkout || return 1
    if [ -n "$scope" ] || { [ -t 0 ] && [ -t 1 ]; }; then
        require_export_picker || return 1
        interactive=true
        resume_export_branch || return 1
    fi
    root="$(mktemp -d)" || return 1
    trap 'rm -rf "$root"' EXIT
    EXPORT_TARGETS=()
    EXPORT_CANDIDATES=()
    EXPORT_LABELS=()
    plan_export "$root" "$scope" || return 1
    if [ "${#EXPORT_TARGETS[@]}" -eq 0 ]; then
        log_info "No changes to export"
        return 0
    fi
    if [ "$interactive" = true ]; then
        select_export_changes "$root" || return 1
        [ $((${#EXPORT_TARGETS[@]} + UNDO_COUNT)) -gt 0 ] || return 0
    fi

    echo "[INFO] Export plan"
    for index in "${!EXPORT_TARGETS[@]}"; do
        echo "[PLAN] ${EXPORT_LABELS[$index]}: ${EXPORT_TARGETS[$index]}"
        diff -u "${EXPORT_TARGETS[$index]}" "${EXPORT_CANDIDATES[$index]}" || [ "$?" -eq 1 ] || return 1
    done
    if [ "$interactive" = true ]; then
        print_undo_plan "$root/undo.json"
        [ "${#EXPORT_TARGETS[@]}" -eq 0 ] || prepare_export_publish
        printf '%s [y/N] ' "$(export_question "$(wc -l <"$root/selected" | tr -d ' ')")"
    else
        printf 'Apply this export plan? [y/N] '
    fi
    read -r reply || reply=""
    case "$reply" in
    y | Y | yes | YES) ;;
    *)
        log_info "Export cancelled; nothing changed"
        [ "$interactive" = true ] || return 1
        return 0
        ;;
    esac
    if [ "${#EXPORT_TARGETS[@]}" -eq 0 ]; then
        undo_export_changes "$root/undo.json"
        return
    fi
    if [ -f "$root/skills.json.base" ] && [ -f "$root/skills.json" ]; then
        log_info "Checking the skills against their sources"
        preflight_skill_candidate "$root/skills.json" || return 1
    fi
    require_clean_export_checkout || return 1
    for index in "${!EXPORT_TARGETS[@]}"; do
        cmp -s "${EXPORT_TARGETS[$index]}" "${EXPORT_CANDIDATES[$index]}.base" || {
            echo "[ERROR] Repository changed during export; retry" >&2
            return 1
        }
    done
    apply_export_candidates "$root" || return 1
    log_info "Exported portable state to the checkout"
    undo_export_changes "$root/undo.json" || failed=true
    [ -z "$EXPORT_BASE" ] || publish_export "$root" || failed=true
    [ "$failed" = false ]
)
