# shellcheck shell=bash
# Claude Code (Anthropic) plugin and marketplace adapter.

claude_plugin_state_available() {
    [ -f "$1" ] || command -v claude >/dev/null 2>&1
}

read_claude_plugin_state() {
    local file
    for file in "${HOME}/.claude/plugins/installed_plugins.json" \
        "${HOME}/.claude/plugins/known_marketplaces.json"; do
        if [ -e "$file" ] || [ -L "$file" ]; then
            read_json_config "$file" || return 1
        else
            printf '{}\n'
        fi
    done
}

check_claude_plugin_providers() {
    local state
    if [ "$#" -gt 0 ]; then
        state="$1"
    else
        state="$(read_claude_plugin_state)" || return 1
    fi
    jq -s '[
        (.[0].plugins // {} | keys[] | {name: split("@")[-1]}),
        (.[1] | to_entries[] | {name: .key,
            source: (.value.source.repo // .value.source.url // "")})
    ]' <<<"$state" | check_marketplace_provider claude true
}

repair_claude_plugin_providers() {
    local installed_json="${HOME}/.claude/plugins/installed_plugins.json"
    local known_mp="${HOME}/.claude/plugins/known_marketplaces.json"
    local foreign marketplace failed=false
    foreign="$(jq -n \
        --slurpfile installed <(cat "$installed_json" 2>/dev/null || echo '{}') \
        --slurpfile known <(cat "$known_mp" 2>/dev/null || echo '{}') '[
            ((($installed[0].plugins // {}) | keys[]) as $plugin |
                {name: ($plugin | split("@")[-1])}),
            ((($known[0] // {}) | to_entries[]) |
                {name: .key,
                 source: (.value.source.repo // .value.source.url // "")})
        ]' | foreign_marketplaces claude)" || return 1
    while IFS= read -r marketplace; do
        [ -n "$marketplace" ] || continue
        log_info "Removing provider-specific Claude marketplace: $marketplace"
        operation_run "Claude marketplace $marketplace" remove query -- \
            env CLAUDECODE='' claude plugin marketplace remove "$marketplace" ||
            failed=true
    done <<<"$foreign"
    [ "$failed" = false ]
}

cmd_claude_plugins_export() {
    local check_only=false
    [ "${1:-}" = "--check" ] && check_only=true

    validate_plugin_manifest "$CLAUDE_MANIFEST" || return 1
    local state
    state="$(read_claude_plugin_state)" || return 1
    check_claude_plugin_providers "$state" || return 1

    local installed_json="${HOME}/.claude/plugins/installed_plugins.json"
    local known_mp="${HOME}/.claude/plugins/known_marketplaces.json"

    if [ "$check_only" = true ]; then
        if [ ! -f "$installed_json" ] && jq -e \
            'any(.plugins[]; .claude != null)' "$CLAUDE_MANIFEST" >/dev/null; then
            echo "[ERROR] Claude plugin state missing: $installed_json" >&2
            echo "Run: ./sync-agents.sh push-plugins" >&2
            return 1
        fi
        if [ ! -f "$known_mp" ] && jq -e \
            '.marketplaces | length > 0' "$CLAUDE_MANIFEST" >/dev/null; then
            echo "[ERROR] Claude marketplace state missing: $known_mp" >&2
            echo "Run: ./sync-agents.sh push-plugins" >&2
            return 1
        fi
    fi

    if [ "$check_only" != true ] && ! claude_plugin_state_available "$installed_json"; then
        log_info "No installed_plugins.json found, nothing to export"
        return 0
    fi

    local tmp
    tmp=$(mktemp) || return 1
    jq -S --slurpfile state <(printf '%s\n' "$state") \
        --argjson plugins_off "$(excluded_agent_json claudePlugins)" \
        --argjson markets_off "$(excluded_agent_json marketplaces)" '
        ($state | .[0].plugins |= delpaths($plugins_off | map([.]))
            | .[1] |= delpaths($markets_off | map([.]))) as $state |
        (($state[0].plugins // {}) | keys) as $installed |
        (.plugins | to_entries |
            map(select(.value.claude != null) | {
                key: .value.claude,
                value: .key
            }) | from_entries
        ) as $names |
        (reduce $installed[] as $plugin ({};
            ($names[$plugin] // ($plugin | split("@")[0])) as $preferred |
            (if .[$preferred] == null then $preferred else $plugin end) as $name |
            .[$name] = $plugin
        )) as $claude |
        ($state[1] | to_entries |
            map(select(.value.source != null) | {
                key: .key,
                value: .value.source
            }) | from_entries
        ) as $marketplaces |
        .plugins as $plugins |
        .plugins = reduce (
            (($plugins | keys) + ($claude | keys) | unique)[]
        ) as $name ({};
            (($plugins[$name] // {}) | del(.claude)) as $other |
            ($other + (
                if $claude[$name] != null then
                    {claude: $claude[$name]}
                else
                    {}
                end
            )) as $entry |
            if ($entry | length) > 0 then
                .[$name] = $entry
            else
                .
            end
        ) |
        .marketplaces = $marketplaces
    ' "$CLAUDE_MANIFEST" >"$tmp" || {
        rm -f "$tmp"
        echo "[ERROR] export failed" >&2
        return 1
    }

    if cmp -s "$tmp" "$CLAUDE_MANIFEST"; then
        rm -f "$tmp"
        log_info "Manifest already in sync with installed plugins"
        return 0
    fi

    if [ "$check_only" = true ]; then
        echo "[ERROR] Installed Claude plugins/marketplaces differ from manifest:" >&2
        diff <(jq -S '{plugins, marketplaces}' "$CLAUDE_MANIFEST") \
            <(jq -S '{plugins, marketplaces}' "$tmp") >&2 || true
        echo "" >&2
        echo "Run: ${DOTFILES_RUNNER:-just} export to review local state, or ${DOTFILES_RUNNER:-just} sync to restore it" >&2
        rm -f "$tmp"
        return 1
    fi

    if ! mv "$tmp" "$CLAUDE_MANIFEST"; then
        rm -f "$tmp"
        return 1
    fi
    log_info "Updated manifest from installed Claude plugins/marketplaces"
}

try_claude_plugin_update() {
    local plugin="$1"
    local scope="$2"
    local project_path="$3"

    if [ -n "$project_path" ]; then
        [ -d "$project_path" ] || {
            echo "[ERROR] Claude plugin project path not found: $project_path" >&2
            return 1
        }
        operation_run "Claude plugin $plugin" "update ($scope)" install -- \
            run_in_dir "$project_path" env CLAUDECODE='' \
            claude plugin update "$plugin" --scope "$scope"
    else
        operation_run "Claude plugin $plugin" "update ($scope)" install -- \
            env CLAUDECODE='' claude plugin update "$plugin" --scope "$scope"
    fi
}

stage_claude_marketplace_refresh_item() {
    local item_dir="$1" marketplace copy_from="" staged_loc
    local result=0

    marketplace="$(cat "${item_dir}/name")" || {
        printf '1\n' >"${item_dir}/status"
        return 1
    }
    staged_loc="${item_dir}/claude_dir/plugins/marketplaces/${marketplace}"
    if [ -f "${item_dir}/copy_from" ]; then
        copy_from="$(cat "${item_dir}/copy_from")"
    fi
    if [ -n "$copy_from" ] && [ -d "$copy_from" ]; then
        mkdir -p "$(dirname "$staged_loc")" || {
            printf '[ERROR] Failed to stage Claude marketplace: %s\n' \
                "$marketplace" >"${item_dir}/stderr"
            printf '1\n' >"${item_dir}/status"
            return 1
        }
        cp -a "$copy_from" "$staged_loc" || {
            printf '[ERROR] Failed to copy Claude marketplace for staging: %s\n' \
                "$marketplace" >"${item_dir}/stderr"
            printf '1\n' >"${item_dir}/status"
            return 1
        }
    fi

    DOTFILES_OPERATION_LOG_SINK="${item_dir}/operation.log" \
    DOTFILES_OPERATION_FAILURES="${item_dir}/failures.tsv" \
    operation_run "Claude marketplace $marketplace" update fetch -- \
        env CLAUDECODE='' CLAUDE_CONFIG_DIR="${item_dir}/claude_dir" \
        claude plugin marketplace update "$marketplace" \
        >"${item_dir}/stdout" 2>"${item_dir}/stderr" || result=$?
    printf '%s\n' "$result" >"${item_dir}/status"
    return "$result"
}

cmd_claude_plugins_update() {
    validate_plugin_manifest "$CLAUDE_MANIFEST" || return 1
    command -v claude >/dev/null 2>&1 || {
        echo "[ERROR] claude CLI not found; cannot update plugins" >&2
        return 1
    }

    repair_claude_plugin_providers || return 1
    check_claude_plugin_providers || return 1

    local known_mp="${HOME}/.claude/plugins/known_marketplaces.json"
    local live_mp_root="${HOME}/.claude/plugins/marketplaces"
    local refresh_root marketplace item_dir live_loc staged_loc target_loc
    local staged_known merged_known merged_updates
    local count=0 index item_status phase_started phase_elapsed
    local failed=false

    if [ -d "${HOME}/.claude/plugins" ]; then
        refresh_root="$(mktemp -d "${HOME}/.claude/plugins/.marketplace-refresh.XXXXXX")" || return 1
    else
        refresh_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-claude-marketplaces.XXXXXX")" || return 1
    fi
    MARKETPLACE_REFRESH_TMPDIR="$refresh_root"

    while IFS= read -r marketplace; do
        [ -n "$marketplace" ] || continue
        count=$((count + 1))
        item_dir="${refresh_root}/${count}"
        mkdir -p "${item_dir}/claude_dir/plugins/marketplaces" || {
            rm -rf "$refresh_root"
            MARKETPLACE_REFRESH_TMPDIR=""
            return 1
        }
        printf '%s\n' "$marketplace" >"${item_dir}/name"
        staged_loc="${item_dir}/claude_dir/plugins/marketplaces/${marketplace}"
        staged_known="${item_dir}/claude_dir/plugins/known_marketplaces.json"
        if [ -f "$known_mp" ] &&
            jq -e --arg mp "$marketplace" 'has($mp)' "$known_mp" >/dev/null; then
            live_loc="$(jq -r --arg mp "$marketplace" \
                '.[$mp].installLocation // empty' "$known_mp")"
            printf '%s\n' "$live_loc" >"${item_dir}/live_install_location"
            jq --arg mp "$marketplace" --arg loc "$staged_loc" '
                {
                    ($mp): (
                        .[$mp] |
                        if has("installLocation") then
                            .installLocation = $loc
                        else
                            .
                        end
                    )
                }
            ' "$known_mp" >"$staged_known" || {
                rm -rf "$refresh_root"
                MARKETPLACE_REFRESH_TMPDIR=""
                return 1
            }
            if [ -n "$live_loc" ] && [ -d "$live_loc" ]; then
                printf '%s\n' "$live_loc" >"${item_dir}/copy_from"
            fi
        else
            printf '{}\n' >"$staged_known"
        fi
    done < <(jq -r '.marketplaces // {} | keys[]' "$CLAUDE_MANIFEST")

    if [ "$count" -gt 0 ]; then
        phase_started=$SECONDS
        run_marketplace_lanes "$refresh_root" "$count" \
            stage_claude_marketplace_refresh_item || failed=true

        # One parent process commits logs, marketplace directories, and
        # known_marketplaces.json after all lanes finish.
        merged_updates="${refresh_root}/merged-updates.jsonl"
        : >"$merged_updates"
        index=1
        while [ "$index" -le "$count" ]; do
            item_dir="${refresh_root}/${index}"
            marketplace="$(cat "${item_dir}/name")"
            log_info "Updating Claude plugin marketplace: $marketplace"
            replay_marketplace_item_logs "$item_dir"
            item_status=1
            [ ! -f "${item_dir}/status" ] || item_status="$(cat "${item_dir}/status")"
            if [ "$item_status" -ne 0 ]; then
                failed=true
            else
                live_loc=""
                [ ! -f "${item_dir}/live_install_location" ] ||
                    live_loc="$(cat "${item_dir}/live_install_location")"
                staged_loc="${item_dir}/claude_dir/plugins/marketplaces/${marketplace}"
                target_loc="${live_loc:-${live_mp_root}/${marketplace}}"
                if [ -d "$staged_loc" ]; then
                    if ! replace_directory_from_stage "$staged_loc" "$target_loc" \
                        "${item_dir}/backup-marketplace"; then
                        echo "[ERROR] Failed to commit Claude marketplace: $marketplace" >&2
                        failed=true
                        index=$((index + 1))
                        continue
                    fi
                fi
                staged_known="${item_dir}/claude_dir/plugins/known_marketplaces.json"
                if [ -f "$staged_known" ] &&
                    jq -e --arg mp "$marketplace" 'has($mp)' "$staged_known" >/dev/null; then
                    jq -c --arg mp "$marketplace" --arg live "$live_loc" \
                        --arg staged "$staged_loc" --arg target "$target_loc" '
                        {
                            ($mp): (
                                .[$mp] |
                                if has("installLocation") and
                                   ($live != "" or .installLocation == $staged) then
                                    .installLocation = $target
                                else
                                    .
                                end
                            )
                        }
                    ' "$staged_known" >>"$merged_updates" || {
                        echo "[ERROR] Failed to read refreshed Claude marketplace metadata: $marketplace" >&2
                        failed=true
                    }
                fi
            fi
            index=$((index + 1))
        done

        if [ -s "$merged_updates" ]; then
            mkdir -p "$(dirname "$known_mp")" || {
                rm -rf "$refresh_root"
                MARKETPLACE_REFRESH_TMPDIR=""
                return 1
            }
            merged_known="$(mktemp "${known_mp}.XXXXXX")" || {
                rm -rf "$refresh_root"
                MARKETPLACE_REFRESH_TMPDIR=""
                return 1
            }
            if [ -f "$known_mp" ]; then
                if jq -s '.[0] + (.[1:] | add // {})' \
                    "$known_mp" "$merged_updates" >"$merged_known"; then
                    if ! jq -ne --slurpfile current "$known_mp" \
                        --slurpfile next "$merged_known" \
                        '$current[0] == $next[0]' >/dev/null; then
                        mv "$merged_known" "$known_mp" || {
                            rm -f "$merged_known"
                            echo "[ERROR] Failed to update $known_mp" >&2
                            failed=true
                        }
                    else
                        rm -f "$merged_known"
                    fi
                else
                    rm -f "$merged_known"
                    echo "[ERROR] Failed to merge $known_mp" >&2
                    failed=true
                fi
            else
                if jq -s 'add // {}' "$merged_updates" >"$merged_known"; then
                    mv "$merged_known" "$known_mp" || {
                        rm -f "$merged_known"
                        echo "[ERROR] Failed to write $known_mp" >&2
                        failed=true
                    }
                else
                    rm -f "$merged_known"
                    echo "[ERROR] Failed to render $known_mp" >&2
                    failed=true
                fi
            fi
        fi

        phase_elapsed=$((SECONDS - phase_started))
        log_info "Refreshed ${count} Claude plugin marketplace(s) in ${phase_elapsed} s"
        operation_log_note \
            "Claude plugin marketplaces refresh: ${count} marketplace(s) (${phase_elapsed} s)"
    fi

    rm -rf "$refresh_root"
    # Read by EXIT trap in sync-agents.sh.
    # shellcheck disable=SC2034
    MARKETPLACE_REFRESH_TMPDIR=""

    local installed_json="${HOME}/.claude/plugins/installed_plugins.json"
    if [ ! -f "$installed_json" ]; then
        log_info "No installed Claude plugins to update"
        [ "$failed" = false ] || return 1
        return 0
    fi

    local installed
    installed=$(jq -r --slurpfile manifest "$CLAUDE_MANIFEST" '
        [$manifest[0].plugins[].claude // empty] as $wanted |
        [
            (.plugins // {} | to_entries[] |
                .key as $plugin |
                .value[]? |
                select($wanted | index($plugin) != null) |
                [$plugin, (.scope // "user"), (.projectPath // "")]
            )
        ] | unique[] | @tsv
    ' "$installed_json") || {
        echo "[ERROR] Failed to parse $installed_json" >&2
        return 1
    }

    local plugin scope project_path
    while IFS=$'\t' read -r plugin scope project_path; do
        [ -n "$plugin" ] || continue
        log_info "Updating Claude plugin: $plugin (scope: $scope)"
        try_claude_plugin_update "$plugin" "$scope" "$project_path" ||
            failed=true
    done <<<"$installed"

    [ "$failed" = false ]
}

try_claude_plugin_uninstall() {
    local plugin="$1"
    local scope="$2"
    local project_path="$3"
    local output_file
    output_file="$(mktemp)"

    if [ -n "$project_path" ] && [ -d "$project_path" ]; then
        if (cd "$project_path" && CLAUDECODE='' claude plugin uninstall "$plugin" --scope "$scope" --keep-data -y) >"$output_file" 2>&1; then
            rm -f "$output_file"
            return 0
        fi
    elif CLAUDECODE='' claude plugin uninstall "$plugin" --scope "$scope" --keep-data -y >"$output_file" 2>&1; then
        rm -f "$output_file"
        return 0
    fi

    if [ "$scope" != "user" ]; then
        log_info "Retrying plugin uninstall in user scope: $plugin"
        if CLAUDECODE='' claude plugin uninstall "$plugin" --scope user --keep-data -y >>"$output_file" 2>&1; then
            rm -f "$output_file"
            return 0
        fi
    fi

    cat "$output_file" >&2
    rm -f "$output_file"
    return 1
}

# Invoked with optional --check from sync-agents.sh CLI dispatch.
# shellcheck disable=SC2120
cmd_claude_plugins_prune() {
    local check_only=false
    [ "${1:-}" = "--check" ] && check_only=true

    validate_plugin_manifest "$CLAUDE_MANIFEST" || return 1

    local plugins_json="${HOME}/.claude/plugins/installed_plugins.json"
    local known_mp="${HOME}/.claude/plugins/known_marketplaces.json"

    if [ ! -f "$plugins_json" ] && [ ! -f "$known_mp" ]; then
        log_info "No Claude plugin state found; nothing to prune"
        return 0
    fi

    local extra_plugins=""
    if [ -f "$plugins_json" ]; then
        extra_plugins=$(jq -r --slurpfile m "$CLAUDE_MANIFEST" '
            ([$m[0].plugins[].claude] | map(select(. != null))) as $wanted |
            [
                (.plugins // {} | to_entries[] |
                    .key as $plugin |
                    select(($wanted | index($plugin)) | not) |
                    .value[]? |
                    [$plugin, (.scope // "user"), (.projectPath // "")]
                )
            ] | unique[] | @tsv
        ' "$plugins_json") || {
            echo "[ERROR] Failed to parse $plugins_json" >&2
            return 1
        }
    fi

    local extra_marketplaces=""
    if [ -f "$known_mp" ]; then
        extra_marketplaces=$(jq -r --slurpfile m "$CLAUDE_MANIFEST" '
            ($m[0].marketplaces // {} | keys) as $wanted |
            keys[] as $marketplace |
            select(($wanted | index($marketplace)) | not) |
            $marketplace
        ' "$known_mp") || {
            echo "[ERROR] Failed to parse $known_mp" >&2
            return 1
        }
    fi

    if [ -z "$extra_plugins" ] && [ -z "$extra_marketplaces" ]; then
        log_info "Claude plugins and marketplaces match manifest"
        return 0
    fi

    if [ "$check_only" = true ]; then
        echo "[ERROR] Claude plugin state has entries outside manifest:" >&2
        if [ -n "$extra_plugins" ]; then
            echo "Extra plugins:" >&2
            echo "$extra_plugins" | awk -F '\t' '{ print "  - " $1 " (scope: " $2 (($3 != "") ? ", path: " $3 : "") ")" }' >&2
        fi
        if [ -n "$extra_marketplaces" ]; then
            echo "Extra marketplaces:" >&2
            echo "$extra_marketplaces" | sed 's/^/  - /' >&2
        fi
        echo "" >&2
        echo "Run: ./sync-agents.sh claude-prune" >&2
        return 1
    fi

    command -v claude >/dev/null 2>&1 || {
        echo "[ERROR] claude CLI not found; cannot prune live plugins" >&2
        return 1
    }

    local failed=false
    local plugin scope project_path
    while IFS=$'\t' read -r plugin scope project_path; do
        [ -n "$plugin" ] || continue
        log_info "Uninstalling plugin outside manifest: $plugin (scope: $scope)"
        try_claude_plugin_uninstall "$plugin" "$scope" "$project_path" || failed=true
    done <<<"$extra_plugins"

    if [ "$failed" = true ]; then
        echo "[ERROR] Failed to uninstall one or more Claude plugins; skipping marketplace prune" >&2
        return 1
    fi

    local marketplace
    while IFS= read -r marketplace; do
        [ -n "$marketplace" ] || continue
        log_info "Removing marketplace outside manifest: $marketplace"
        operation_run "Claude marketplace $marketplace" remove query -- \
            env CLAUDECODE='' claude plugin marketplace remove "$marketplace" ||
            failed=true
    done <<<"$extra_marketplaces"

    [ "$failed" = false ] || return 1
    log_info "Claude plugin prune complete"
}

cmd_claude_plugins_push() {
    validate_plugin_manifest "$CLAUDE_MANIFEST" || return 1
    command -v claude >/dev/null 2>&1 || {
        log_info "Claude CLI not installed; skipping plugin push"
        return 0
    }
    repair_claude_plugin_providers || return 1

    local plugins_json="${HOME}/.claude/plugins/installed_plugins.json"
    if [ -L "$plugins_json" ] && [ ! -e "$plugins_json" ]; then
        rm "$plugins_json"
    fi

    local known_mp_file="${HOME}/.claude/plugins/known_marketplaces.json"
    local known_mp_keys=""
    [ -f "$known_mp_file" ] &&
        known_mp_keys=$(jq -r 'keys[]' "$known_mp_file")

    local failed=false mp_name mp_source mp_arg
    while IFS= read -r mp_name; do
        [ -n "$mp_name" ] || continue
        echo "$known_mp_keys" | grep -qxF "$mp_name" && continue
        mp_source=$(jq -r ".marketplaces[\"$mp_name\"].source" \
            "$CLAUDE_MANIFEST")
        case "$mp_source" in
        github)
            mp_arg=$(jq -r ".marketplaces[\"$mp_name\"].repo" \
                "$CLAUDE_MANIFEST")
            ;;
        git)
            mp_arg=$(jq -r ".marketplaces[\"$mp_name\"].url" \
                "$CLAUDE_MANIFEST")
            ;;
        *)
            echo "[ERROR] Unknown marketplace source: $mp_source" >&2
            failed=true
            continue
            ;;
        esac
        log_info "Adding marketplace: $mp_name"
        operation_run "Claude marketplace $mp_name" "add $mp_arg" install -- \
            env CLAUDECODE='' claude plugin marketplace add "$mp_arg" ||
            failed=true
    done < <(jq -r '.marketplaces | keys[]' "$CLAUDE_MANIFEST")

    local installed_keys="" plugin refreshed=$'\n'
    [ -f "$plugins_json" ] &&
        installed_keys=$(jq -r '.plugins | keys[]' "$plugins_json")
    while IFS= read -r plugin; do
        [ -n "$plugin" ] || continue
        echo "$installed_keys" | grep -qxF "$plugin" && continue
        # An old local copy of the marketplace does not list newer plugins.
        mp_name="${plugin##*@}"
        if grep -qxF "$mp_name" <<<"$known_mp_keys" &&
            [[ "$refreshed" != *$'\n'"$mp_name"$'\n'* ]]; then
            refreshed+="${mp_name}"$'\n'
            log_info "Refreshing marketplace: $mp_name"
            operation_run "Claude marketplace $mp_name" update fetch -- \
                env CLAUDECODE='' claude plugin marketplace update "$mp_name" ||
                failed=true
        fi
        log_info "Installing plugin: $plugin"
        if operation_run "Claude plugin $plugin" install install -- \
            env CLAUDECODE='' claude plugin install "$plugin"; then
            operation_record_change plugins "$plugin"
        else
            failed=true
        fi
    done < <(jq -r '.plugins[].claude // empty' "$CLAUDE_MANIFEST")

    [ "$failed" = false ]
}
