# shellcheck shell=bash
# Shared plugin manifest validation, provider guards, parallel refresh lanes, and plan.

foreign_marketplaces() {
    local runtime="$1"
    jq -sr --arg runtime "$runtime" '
        if length != 1 then error("Expected one marketplace inventory")
        else .[0] end |
        [.[] |
        (.name | ascii_downcase) as $name |
        ((.source // "") | ascii_downcase) as $source |
        (if ($name == "claude-plugins-official" or
             $name == "anthropic-agent-skills" or
             ($source | test("(^|github[.]com[:/])anthropics/"))) then
            "claude"
         elif (($name | startswith("openai-")) or
               ($source | test("(^|github[.]com[:/])openai/"))) then
            "codex"
         else $runtime end) as $owner |
        select($owner != $runtime) | .name] | unique | .[]
    '
}

check_marketplace_provider() {
    local runtime="$1" show_repair="${2:-false}" foreign marketplace
    foreign="$(foreign_marketplaces "$runtime")" || return 1
    [ -n "$foreign" ] || return 0
    echo "[ERROR] Provider-specific marketplaces do not belong in $runtime:" >&2
    printf '%s\n' "$foreign" >&2
    if [ "$show_repair" = true ]; then
        while IFS= read -r marketplace; do
            [ -n "$marketplace" ] || continue
            echo "Run: $runtime plugin marketplace remove $marketplace" >&2
        done <<<"$foreign"
    fi
    return 1
}

VALIDATED_MANIFEST_PATH=""

VALIDATED_MANIFEST_BODY=""

validate_plugin_manifest() {
    local manifest_file="$1" body="" result="" line foreign_codex="" foreign_claude=""

    if [ -n "${PLAN_VALIDATED_MANIFEST:-}" ] &&
        [ "$manifest_file" = "$PLAN_VALIDATED_MANIFEST" ]; then
        return 0
    fi

    [ -f "$manifest_file" ] || {
        echo "[ERROR] Manifest not found: $manifest_file" >&2
        return 1
    }

    body="$(<"$manifest_file")"
    if [ -n "$VALIDATED_MANIFEST_PATH" ] &&
        [ "$manifest_file" = "$VALIDATED_MANIFEST_PATH" ] &&
        [ "$body" = "$VALIDATED_MANIFEST_BODY" ]; then
        return 0
    fi

    result="$(jq -r '
        def foreign_names($runtime; $items):
            [$items[] |
            (.name | ascii_downcase) as $name |
            ((.source // "") | ascii_downcase) as $source |
            (if ($name == "claude-plugins-official" or
                 $name == "anthropic-agent-skills" or
                 ($source | test("(^|github[.]com[:/])anthropics/"))) then
                "claude"
             elif (($name | startswith("openai-")) or
                   ($source | test("(^|github[.]com[:/])openai/"))) then
                "codex"
             else $runtime end) as $owner |
            select($owner != $runtime) | .name] | unique | .[];
        ([.plugins[].claude] | map(select(. != null))) as $claude |
        ([.plugins[].codex] | map(select(. != null))) as $codex |
        (.codexMarketplaces // {}) as $codex_marketplaces |
        if (
            (.marketplaces | type) == "object" and
            ($codex_marketplaces | type) == "object" and
            all($codex_marketplaces | to_entries[];
                (.key | type) == "string" and (.key | length) > 0 and
                (.value | type) == "string" and (.value | length) > 0
            ) and
            ((.codexMarketplaceSparsePaths // {}) | type) == "object" and
            all((.codexMarketplaceSparsePaths // {}) | to_entries[];
                .key as $name |
                ($name | test("^[A-Za-z0-9_-]+$")) and
                ($codex_marketplaces | has($name)) and
                (.value | type) == "array" and (.value | length) > 0 and
                (.value | length) == (.value | unique | length) and
                all(.value[];
                    type == "string" and length > 0 and
                    (startswith("/") | not) and
                    (split("/") | index("..") == null)
                )
            ) and
            ((.codexPlugins // []) | type) == "array" and
            all((.codexPlugins // [])[];
                type == "string" and contains("@")
            ) and
            (((.codexPlugins // []) | length) ==
             ((.codexPlugins // []) | unique | length)) and
            (.plugins | type) == "object" and
            all(.plugins | to_entries[];
                (.key | type) == "string" and (.key | length) > 0 and
                (.value | type) == "object" and
                ((.value | keys) - ["claude", "codex"] | length) == 0 and
                (.value | length) > 0 and
                (
                    .value.claude == null or
                    ((.value.claude | type) == "string" and
                     (.value.claude | contains("@")))
                ) and
                (
                    .value.codex == null or
                    ((.value.codex | type) == "string" and
                     (.value.codex | startswith("plugin_")))
                )
            ) and
            (($claude | length) == ($claude | unique | length)) and
            (($codex | length) == ($codex | unique | length))
        ) then
            (foreign_names("codex"; [
                ($codex_marketplaces | to_entries[] | {name: .key, source: .value}),
                ((.codexPlugins // [])[] | {name: split("@")[-1]})
            ]) | "CODEX\t" + .),
            (foreign_names("claude"; [
                (.marketplaces | to_entries[] | {name: .key, source: (.value.repo // .value.url // "")}),
                (.plugins[].claude // empty | {name: split("@")[-1]})
            ]) | "CLAUDE\t" + .)
        else
            "INVALID"
        end
    ' "$manifest_file" 2>/dev/null)" || {
        echo "[ERROR] Invalid shared plugin manifest: $manifest_file" >&2
        return 1
    }

    if [ "$result" = INVALID ]; then
        echo "[ERROR] Invalid shared plugin manifest: $manifest_file" >&2
        return 1
    fi
    if [ -n "$result" ]; then
        while IFS= read -r line; do
            case "$line" in
            CODEX$'\t'*) foreign_codex="${foreign_codex:+${foreign_codex}$'\n'}${line#CODEX$'\t'}" ;;
            CLAUDE$'\t'*) foreign_claude="${foreign_claude:+${foreign_claude}$'\n'}${line#CLAUDE$'\t'}" ;;
            esac
        done <<<"$result"
        if [ -n "$foreign_codex" ]; then
            echo "[ERROR] Provider-specific marketplaces do not belong in codex:" >&2
            printf '%s\n' "$foreign_codex" >&2
            return 1
        fi
        if [ -n "$foreign_claude" ]; then
            echo "[ERROR] Provider-specific marketplaces do not belong in claude:" >&2
            printf '%s\n' "$foreign_claude" >&2
            return 1
        fi
    fi
    VALIDATED_MANIFEST_PATH="$manifest_file"
    VALIDATED_MANIFEST_BODY="$body"
}

marketplace_refresh_lanes() {
    local lanes="${MARKETPLACE_REFRESH_LANES:-4}"
    case "$lanes" in
    '' | *[!0-9]* | 0*) lanes=4 ;;
    esac
    printf '%s\n' "$lanes"
}

# Run WORKER <work_root>/<index> for indices 1..COUNT across at most LANES
# concurrent subshells. Every item runs even when an earlier item fails.
run_marketplace_lanes() {
    local work_root="$1" count="$2" worker="$3"
    local lanes lane pid lane_pids="" status=0
    lanes="$(marketplace_refresh_lanes)"
    [ "$count" -gt 0 ] || return 0
    lane=1
    while [ "$lane" -le "$lanes" ] && [ "$lane" -le "$count" ]; do
        (
            local index=1 claim
            while [ "$index" -le "$count" ]; do
                claim="${work_root}/${index}/claimed"
                if (set -C && : >"$claim") 2>/dev/null; then
                    "$worker" "${work_root}/${index}" || true
                fi
                index=$((index + 1))
            done
        ) &
        lane_pids="${lane_pids} $!"
        lane=$((lane + 1))
    done
    for pid in $lane_pids; do
        wait "$pid" || status=1
    done
    return "$status"
}

# Replace TARGET directory with SOURCE directory safely. If moving SOURCE into
# TARGET fails, restore the previous TARGET from BACKUP.
replace_directory_from_stage() {
    local source_dir="$1" target_dir="$2" backup_dir="$3"
    local had_target=false

    mkdir -p "$(dirname "$target_dir")" || return 1
    if [ -e "$target_dir" ] || [ -L "$target_dir" ]; then
        mv "$target_dir" "$backup_dir" || return 1
        had_target=true
    fi
    if ! mv "$source_dir" "$target_dir"; then
        if [ "$had_target" = true ]; then
            mv "$backup_dir" "$target_dir" || true
        fi
        return 1
    fi
    if [ "$had_target" = true ]; then
        rm -rf "$backup_dir" || true
    fi
}

# Replay one finished marketplace worker's buffered logs and diagnostics in the
# parent process so no two workers write shared logs or failure records at once.
replay_marketplace_item_logs() {
    local item_dir="$1" log log_dir
    if [ -s "${item_dir}/operation.log" ]; then
        log="$(operation_log_path)"
        case "$log" in
        */*) log_dir="${log%/*}/" ;;
        *) log_dir=./ ;;
        esac
        if [ -d "$log_dir" ] || mkdir -p "$log_dir" 2>/dev/null; then
            cat "${item_dir}/operation.log" >>"$log" 2>/dev/null || true
        fi
    fi
    if [ -n "${DOTFILES_OPERATION_FAILURES:-}" ] &&
        [ -s "${item_dir}/failures.tsv" ]; then
        cat "${item_dir}/failures.tsv" >>"$DOTFILES_OPERATION_FAILURES" 2>/dev/null || true
    fi
    [ ! -s "${item_dir}/stdout" ] || cat "${item_dir}/stdout"
    [ ! -s "${item_dir}/stderr" ] || cat "${item_dir}/stderr" >&2
}

cmd_plugin_provider_preflight() {
    validate_plugin_manifest "$PLUGIN_MANIFEST" || return 1
    ! runtime_active claude || check_claude_plugin_providers || return 1
    if runtime_active codex; then
        read_codex_plugin_state >/dev/null || return 1
        read_codex_marketplace_state >/dev/null || return 1
    fi
    log_info "Plugin provider ownership preflight passed"
}

# Plugin commands act on Codex and Claude when their harness is active.
cmd_plugins_check() {
    local failed=false
    ! runtime_active codex || cmd_codex_plugins_check || failed=true
    ! runtime_active claude || cmd_claude_plugins_export --check || failed=true
    [ "$failed" = false ]
}

cmd_plugins_export() {
    ! runtime_active codex || cmd_codex_plugins_export || return 1
    ! runtime_active claude || cmd_claude_plugins_export || return 1
}

cmd_plugins_update() {
    log_skipped_agent_elements plugin
    local failed=false
    ! runtime_active codex || cmd_codex_plugins_update || failed=true
    ! runtime_active claude || cmd_claude_plugins_update || failed=true
    [ "$failed" = false ]
}

cmd_pull_plugins() {
    [ "$#" -eq 0 ] || {
        echo "[ERROR] pull-plugins takes no arguments" >&2
        return 1
    }
    validate_plugin_manifest "$PLUGIN_MANIFEST" || return 1

    local claude_plugins candidate reply requested_quiet
    claude_plugins="${HOME}/.claude/plugins/installed_plugins.json"
    if ! codex_remote_plugin_state_available &&
        ! codex_marketplace_plugin_state_available &&
        ! claude_plugin_state_available "$claude_plugins"; then
        echo "[ERROR] No supported live plugin state found" >&2
        return 1
    fi

    candidate="$(mktemp)"
    requested_quiet="$QUIET"
    QUIET=true
    if ! build_plugin_candidate "$candidate"; then
        QUIET="$requested_quiet"
        rm -f "$candidate"
        return 1
    fi
    QUIET="$requested_quiet"

    if cmp -s "$PLUGIN_MANIFEST" "$candidate"; then
        rm -f "$candidate"
        log_info "Shared plugin manifest already matches live state"
        return 0
    fi

    diff -u "$PLUGIN_MANIFEST" "$candidate" || true
    printf 'Apply this plugin inventory? [y/N] '
    read -r reply || reply=""
    case "$reply" in
    y | Y | yes | YES)
        cp "$candidate" "$PLUGIN_MANIFEST"
        rm -f "$candidate"
        log_info "Updated shared plugin manifest from live state"
        ;;
    *)
        rm -f "$candidate"
        echo "[ERROR] Plugin pull cancelled; repository unchanged" >&2
        return 1
        ;;
    esac
}

build_plugin_candidate() {
    local candidate="$1"
    cp "$PLUGIN_MANIFEST" "$candidate" || return 1
    # Dynamic scope for cmd_plugins_export across plugin adapter modules.
    # shellcheck disable=SC2034
    local CODEX_PLUGIN_MANIFEST="$candidate"
    # shellcheck disable=SC2034
    local CLAUDE_MANIFEST="$candidate"
    cmd_plugins_export || return 1
    validate_plugin_manifest "$candidate"
}

cmd_push_plugins() {
    log_skipped_agent_elements plugin
    local failed=false
    ! runtime_active codex || cmd_codex_plugins_push || failed=true
    ! runtime_active claude || cmd_claude_plugins_push || failed=true
    [ "$failed" = false ]
}

write_plugin_memberships() {
    jq -r '
        (.plugins | to_entries[] as $plugin | $plugin.value | to_entries[] |
            ["plugin", .key, $plugin.key, (.value | tojson)] | @tsv),
        (.marketplaces | to_entries[] |
            ["marketplace", "claude", .key, (.value | tojson)] | @tsv),
        ((.codexMarketplaces // {}) | to_entries[] |
            ["marketplace", "codex", .key, (.value | tojson)] | @tsv),
        ((.codexPlugins // [])[] |
            ["plugin", "codex-marketplace", ., .] | @tsv)
    ' "$1" | sort -u >"$2"
}

# Keep the plugin membership rows of write_plugin_memberships that belong
# to an excluded repository plugin or marketplace (hit), or the others (miss).
unselected_plugin_rows() {
    jq -R -r --arg mode "$1" \
        --argjson claude "$(excluded_agent_json claudePlugins)" \
        --argjson codex "$(excluded_agent_json codexPlugins)" \
        --argjson codex_remote "$(excluded_agent_json codexRemotePlugins)" \
        --argjson markets "$(excluded_agent_json marketplaces)" \
        --argjson codex_markets "$(excluded_agent_json codexMarketplaces)" '
        split("\t") as $row |
        ({
            "plugin claude": $claude,
            "plugin codex": $codex_remote,
            "plugin codex-marketplace": $codex,
            "marketplace claude": $markets,
            "marketplace codex": $codex_markets
        }[$row[0] + " " + $row[1]] // []) as $excluded |
        (if $row[0] == "plugin" and ($row[1] == "claude" or $row[1] == "codex")
         then $row[3] | fromjson else $row[2] end) as $element |
        (($excluded | index($element)) != null) as $hit |
        select(if $mode == "hit" then $hit else ($hit | not) end) |
        $row | join("\t")
    '
}

cmd_plugins_plan() {
    local candidate wanted actual extra missing requested_quiet unselected
    local status=PASS claude_plugins plugin_error detail=""
    local codex_plan_json="${codex_plan:-}"
    [ -n "$codex_plan_json" ] || codex_plan_json='{}'
    if plugin_error="$(jq -er '.pluginError' <<<"$codex_plan_json")"; then
        emit_state_plan FAIL plugins none "$plugin_error"
        return 0
    fi
    candidate="$(mktemp)"
    wanted="$(mktemp)"
    actual="$(mktemp)"
    claude_plugins="${HOME}/.claude/plugins/installed_plugins.json"

    if ! validate_plugin_manifest "$PLUGIN_MANIFEST" >/dev/null 2>&1; then
        rm -f "$candidate" "$wanted" "$actual"
        emit_category_plan FAIL plugins Plugins "" "invalid plugin manifest"
        return 0
    fi
    if ! { runtime_active codex &&
        { codex_remote_plugin_state_available ||
            codex_marketplace_plugin_state_available; }; } &&
        ! { runtime_active claude &&
            claude_plugin_state_available "$claude_plugins"; }; then
        rm -f "$candidate" "$wanted" "$actual"
        emit_category_plan FAIL plugins Plugins "" "no local plugin provider state"
        return 0
    fi

    cp "$PLUGIN_MANIFEST" "$candidate"
    # Dynamic scope for cmd_plugins_export across plugin adapter modules.
    # shellcheck disable=SC2034
    local CODEX_PLUGIN_MANIFEST="$candidate"
    # shellcheck disable=SC2034
    local CLAUDE_MANIFEST="$candidate"
    local PLAN_VALIDATED_MANIFEST="$candidate"
    requested_quiet="$QUIET"
    QUIET=true
    if ! cmd_plugins_export >/dev/null 2>&1; then
        QUIET="$requested_quiet"
        rm -f "$candidate" "$wanted" "$actual"
        emit_category_plan FAIL plugins Plugins "" "could not read live plugin state"
        return 0
    fi
    QUIET="$requested_quiet"

    write_plugin_memberships "$PLUGIN_MANIFEST" "$wanted"
    write_plugin_memberships "$candidate" "$actual"
    # Live excluded repository plugins are drift for apply to remove, not
    # local additions to export. Codex remote plugins belong to the account:
    # apply cannot remove them, so status does not report them either.
    if ! unselected="$(comm -13 "$wanted" "$actual" | unselected_plugin_rows hit |
        awk -F '\t' '!($1 == "plugin" && $2 == "codex")')" ||
        ! extra="$(comm -13 "$wanted" "$actual" | unselected_plugin_rows miss)"; then
        rm -f "$candidate" "$wanted" "$actual"
        return 1
    fi
    missing="$(comm -23 "$wanted" "$actual")"
    if [ -n "$missing" ]; then
        status=UPDATE
        detail="missing: $(format_plan_list "$(cut -f3 <<<"$missing")")"
    fi
    if [ -n "$unselected" ]; then
        status=UPDATE
        detail="${detail:+${detail}; }not selected: $(format_plan_list "$(cut -f3 <<<"$unselected")")"
    fi
    [ -z "$extra" ] || status=EXPORT
    rm -f "$candidate" "$wanted" "$actual"
    emit_category_plan "$status" plugins Plugins "$(cut -f3 <<<"$extra")" "$detail"
}
