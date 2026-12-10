# shellcheck shell=bash
# Codex (OpenAI) remote and marketplace plugin adapter.

render_codex_remote_plugins() {
    local target_file="$1"
    local -a markers=()
    local marker

    if [ -d "$CODEX_REMOTE_PLUGIN_CACHE" ]; then
        for marker in "$CODEX_REMOTE_PLUGIN_CACHE"/*/.codex-remote-plugin-install.json; do
            [ -f "$marker" ] || continue
            markers+=("$marker")
        done
    fi

    if [ "${#markers[@]}" -eq 0 ]; then
        printf '[]\n' >"$target_file"
        return 0
    fi

    if jq -n '
        [inputs | {
            cacheName: (input_filename | split("/") | .[-2]),
            remotePluginId: (
                .remote_plugin_id |
                if type == "string" then . else error("invalid remote_plugin_id") end
            )
        }] | sort_by(.remotePluginId)
    ' "${markers[@]}" >"$target_file" 2>/dev/null; then
        return 0
    fi

    for marker in "${markers[@]}"; do
        jq -er '.remote_plugin_id | strings' "$marker" >/dev/null 2>&1 || {
            echo "[ERROR] Invalid Codex plugin marker: $marker" >&2
            return 1
        }
    done
    return 1
}

codex_remote_plugin_state_available() {
    [ -d "$CODEX_REMOTE_PLUGIN_CACHE" ]
}

# Print "name<TAB>remote id" for manifest plugins absent from the local cache.
missing_codex_remote_plugins() {
    local live wanted
    live="$(mktemp)"
    wanted="$(mktemp)"
    render_codex_remote_plugins "$live" || {
        rm -f "$live" "$wanted"
        return 1
    }
    jq '[.plugins | to_entries[] |
        select(.value.codex != null) | {
            name: .key,
            remotePluginId: .value.codex
        }
    ] | sort_by(.remotePluginId)' "$CODEX_PLUGIN_MANIFEST" >"$wanted"

    local status=0
    jq -rn \
        --slurpfile wanted "$wanted" \
        --slurpfile live "$live" '
        ($live[0] | map(.remotePluginId)) as $live_ids |
        $wanted[0][] as $plugin |
        select(($live_ids | index($plugin.remotePluginId)) | not) |
        [$plugin.name, $plugin.remotePluginId] | @tsv
    ' || status=$?
    rm -f "$live" "$wanted"
    return "$status"
}

cmd_codex_remote_plugins_check() {
    validate_plugin_manifest "$CODEX_PLUGIN_MANIFEST" || return 1
    if [ "${DOTFILES_SKIP_CODEX_REMOTE_PLUGINS:-false}" = true ]; then
        log_info "Skipping Codex remote plugins: accountless environment"
        return 0
    fi

    local missing
    missing="$(missing_codex_remote_plugins)" || return 1

    if [ -z "$missing" ]; then
        log_info "Codex remote plugins match manifest"
        return 0
    fi

    echo "[ERROR] Codex remote plugin drift detected:" >&2
    if [ -n "$missing" ]; then
        echo "Missing plugins:" >&2
        echo "$missing" | awk -F '\t' \
            '{ print "  - " $1 " (" $2 ")" }' >&2
    fi
    echo "" >&2
    echo "Manual Codex steps:" >&2
    echo "  - Open Codex and enter: /plugins" >&2
    if [ -n "$missing" ]; then
        echo "  - Install the missing plugins listed above" >&2
        echo "  - Complete OAuth when prompted" >&2
    fi
    echo "  - Run again: ${DOTFILES_RUNNER:-just} sync" >&2
    return 1
}

cmd_codex_remote_plugins_export() {
    validate_plugin_manifest "$CODEX_PLUGIN_MANIFEST" || return 1

    if ! codex_remote_plugin_state_available; then
        log_info "No Codex remote plugin state found; skipping export"
        return 0
    fi

    local live tmp
    live="$(mktemp)"
    tmp="$(mktemp)"
    render_codex_remote_plugins "$live" || {
        rm -f "$live" "$tmp"
        return 1
    }

    jq -S --slurpfile live "$live" '
        (.plugins | to_entries |
            map(select(.value.codex != null) | {
                key: .value.codex,
                value: .key
            }) | from_entries
        ) as $names |
        ($live[0] | map({
            key: ($names[.remotePluginId] // .cacheName),
            value: .remotePluginId
        }) | from_entries) as $codex |
        .plugins as $plugins |
        .plugins = reduce (
            (($plugins | keys) + ($codex | keys) | unique)[]
        ) as $name ({};
            (($plugins[$name] // {}) | del(.codex)) as $other |
            ($other + (
                if $codex[$name] != null then
                    {codex: $codex[$name]}
                else
                    {}
                end
            )) as $entry |
            if ($entry | length) > 0 then
                .[$name] = $entry
            else
                .
            end
        )
    ' "$CODEX_PLUGIN_MANIFEST" >"$tmp"
    rm -f "$live"

    if cmp -s "$tmp" "$CODEX_PLUGIN_MANIFEST"; then
        rm -f "$tmp"
        log_info "Codex plugin manifest already in sync"
        return 0
    fi

    if ! mv "$tmp" "$CODEX_PLUGIN_MANIFEST"; then
        rm -f "$tmp"
        return 1
    fi
    log_info "Updated Codex remote plugin manifest from live state"
}

codex_marketplace_plugin_state_available() {
    [ -n "${codex_plan:-}" ] ||
        { [ -n "${CODEX_PLUGIN_LIST_FILE:-}" ] &&
            [ -n "${CODEX_MARKETPLACE_LIST_FILE:-}" ]; } ||
        [ -d "${CODEX_HOME}/.tmp/marketplaces" ]
}

raw_codex_plugin_state() {
    if [ -n "${CODEX_PLUGIN_LIST_FILE:-}" ]; then
        cat "$CODEX_PLUGIN_LIST_FILE"
    elif [ -n "${codex_plan:-}" ]; then
        jq -e '.installed | arrays | {installed: .}' <<<"$codex_plan"
    else
        codex plugin list --json
    fi
}

raw_codex_marketplace_state() {
    if [ -n "${CODEX_MARKETPLACE_LIST_FILE:-}" ]; then
        cat "$CODEX_MARKETPLACE_LIST_FILE"
    elif [ -n "${codex_plan:-}" ]; then
        jq -e '.marketplaces | arrays | {marketplaces: .}' <<<"$codex_plan"
    else
        codex plugin marketplace list --json
    fi
}

repair_codex_marketplace_providers() {
    local plugins marketplaces foreign marketplace failed=false
    plugins="$(raw_codex_plugin_state)" || return 1
    marketplaces="$(raw_codex_marketplace_state)" || return 1
    foreign="$(jq -n --argjson plugins "$plugins" \
        --argjson marketplaces "$marketplaces" '[
            $plugins.installed[]? | {
                name: (.marketplaceName // (.pluginId | split("@")[-1])),
                source: (.marketplaceSource.source // "")
            },
            $marketplaces.marketplaces[]? | {
                name, source: (.marketplaceSource.source // "")
            }
        ] | unique_by([.name, .source])' | foreign_marketplaces codex)" || return 1
    while IFS= read -r marketplace; do
        [ -n "$marketplace" ] || continue
        log_info "Removing provider-specific Codex marketplace: $marketplace"
        operation_run "Codex marketplace $marketplace" remove query -- \
            codex plugin marketplace remove "$marketplace" || failed=true
    done <<<"$foreign"
    [ "$failed" = false ]
}

read_codex_plugin_state() {
    local state
    state="$(raw_codex_plugin_state)" || return 1
    printf '%s\n' "$state" | jq '[.installed[]? |
        select(.installed == true) |
        {name: (.marketplaceName // (.pluginId | split("@")[-1])),
         source: (.marketplaceSource.source // "")}
    ]' | check_marketplace_provider codex true || return 1
    printf '%s\n' "$state"
}

read_codex_marketplace_state() {
    local state
    state="$(raw_codex_marketplace_state)" || return 1
    printf '%s\n' "$state" | jq '[.marketplaces[]? |
        {name, source: (.marketplaceSource.source // "")}
    ]' | check_marketplace_provider codex true || return 1
    printf '%s\n' "$state"
}

render_codex_plugins() {
    local state
    state=$(read_codex_plugin_state) || return 1
    printf '%s\n' "$state" | jq -e -S '
        [.installed[] |
            select(
                .installed == true and
                .enabled == true and
                .marketplaceSource.sourceType == "git"
            ) |
            .pluginId
        ] | unique
    '
}

render_codex_marketplaces() {
    local state
    state=$(read_codex_marketplace_state) || return 1
    printf '%s\n' "$state" | jq -e -S '
        [.marketplaces[] |
            select(.marketplaceSource.sourceType == "git") |
            {
                key: .name,
                value: .marketplaceSource.source
            }
        ] | from_entries
    '
}

cmd_codex_marketplace_plugins_check() {
    validate_plugin_manifest "$CODEX_PLUGIN_MANIFEST" || return 1
    codex_marketplace_plugin_state_available || {
        echo "[ERROR] Required Codex marketplace plugin state missing" >&2
        echo "Run: ./install.sh, then ${DOTFILES_RUNNER:-just} sync" >&2
        return 1
    }

    local live_plugins live_marketplaces wanted_plugins wanted_marketplaces
    local failed=false unselected
    live_plugins="$(mktemp)"
    live_marketplaces="$(mktemp)"
    wanted_plugins="$(mktemp)"
    wanted_marketplaces="$(mktemp)"

    render_codex_plugins >"$live_plugins" || failed=true
    render_codex_marketplaces >"$live_marketplaces" || failed=true
    jq -S '.codexPlugins // [] | unique' "$CODEX_PLUGIN_MANIFEST" \
        >"$wanted_plugins"
    jq -S '.codexMarketplaces // {}' "$CODEX_PLUGIN_MANIFEST" \
        >"$wanted_marketplaces"

    if [ "$failed" = false ] &&
        ! jq -e --slurpfile live "$live_plugins" \
            '(. - $live[0]) | length == 0' "$wanted_plugins" >/dev/null; then
        echo "[ERROR] Codex marketplace plugin drift detected" >&2
        diff -u "$wanted_plugins" "$live_plugins" >&2 || true
        failed=true
    fi
    if [ "$failed" = false ]; then
        unselected="$(jq -r --argjson excluded "$(excluded_agent_json codexPlugins)" '
            .[] | select(. as $plugin | $excluded | index($plugin))
        ' "$live_plugins")" || failed=true
        if [ -n "$unselected" ]; then
            echo "[ERROR] Codex has plugins that the selection excludes:" >&2
            printf '%s\n' "$unselected" | awk '{ print "  - " $0 }' >&2
            failed=true
        fi
    fi
    if [ "$failed" = false ] &&
        ! jq -e --slurpfile live "$live_marketplaces" \
            'to_entries | all(.[]; .value == $live[0][.key])' \
            "$wanted_marketplaces" >/dev/null; then
        echo "[ERROR] Codex marketplace drift detected" >&2
        diff -u "$wanted_marketplaces" "$live_marketplaces" >&2 || true
        failed=true
    fi

    rm -f "$live_plugins" "$live_marketplaces" \
        "$wanted_plugins" "$wanted_marketplaces"
    [ "$failed" = false ] &&
        log_info "Codex marketplace plugins match manifest"
    [ "$failed" = false ]
}

cmd_codex_marketplace_plugins_export() {
    validate_plugin_manifest "$CODEX_PLUGIN_MANIFEST" || return 1
    codex_marketplace_plugin_state_available || {
        log_info "No Codex marketplace plugin state found; skipping export"
        return 0
    }

    local plugins marketplaces tmp
    plugins="$(mktemp)"
    marketplaces="$(mktemp)"
    tmp="$(mktemp)"
    if ! render_codex_plugins >"$plugins" ||
        ! render_codex_marketplaces >"$marketplaces"; then
        rm -f "$plugins" "$marketplaces" "$tmp"
        return 1
    fi
    jq -S --slurpfile plugins "$plugins" \
        --slurpfile marketplaces "$marketplaces" '
        .codexPlugins = $plugins[0]
        | .codexMarketplaces = $marketplaces[0]
        | .codexMarketplaceSparsePaths =
            ((.codexMarketplaceSparsePaths // {}) |
                with_entries(select($marketplaces[0][.key] != null)))
    ' "$CODEX_PLUGIN_MANIFEST" >"$tmp"
    rm -f "$plugins" "$marketplaces"

    if cmp -s "$tmp" "$CODEX_PLUGIN_MANIFEST"; then
        rm -f "$tmp"
        log_info "Codex marketplace plugin manifest already in sync"
    else
        if ! mv "$tmp" "$CODEX_PLUGIN_MANIFEST"; then
            rm -f "$tmp"
            return 1
        fi
        log_info "Updated Codex marketplace plugin manifest from live state"
    fi
}

cmd_codex_plugins_check() {
    local failed=false
    cmd_codex_remote_plugins_check || failed=true
    cmd_codex_marketplace_plugins_check || failed=true
    [ "$failed" = false ]
}

cmd_codex_plugins_export() {
    cmd_codex_marketplace_plugins_export || return 1
    cmd_codex_remote_plugins_export
}

stage_codex_marketplace_refresh_item() {
    local item_dir="$1" marketplace sparse_paths copy_from="" staged_mp
    local result=0
    local -a upgrade_args

    marketplace="$(cat "${item_dir}/name")" || {
        printf '1\n' >"${item_dir}/status"
        return 1
    }
    sparse_paths="$(cat "${item_dir}/sparse_paths")" || {
        printf '1\n' >"${item_dir}/status"
        return 1
    }
    if [ -f "${item_dir}/copy_from" ]; then
        copy_from="$(cat "${item_dir}/copy_from")"
    fi
    if [ -n "$copy_from" ] && [ -d "$copy_from" ]; then
        staged_mp="${item_dir}/codex_home/.tmp/marketplaces/${marketplace}"
        mkdir -p "$(dirname "$staged_mp")" || {
            printf '[ERROR] Failed to stage Codex marketplace: %s\n' \
                "$marketplace" >"${item_dir}/stderr"
            printf '1\n' >"${item_dir}/status"
            return 1
        }
        cp -a "$copy_from" "$staged_mp" || {
            printf '[ERROR] Failed to copy Codex marketplace for staging: %s\n' \
                "$marketplace" >"${item_dir}/stderr"
            printf '1\n' >"${item_dir}/status"
            return 1
        }
    fi

    upgrade_args=(plugin marketplace upgrade "$marketplace")
    if [ "$sparse_paths" != '[]' ]; then
        upgrade_args+=(--config \
            "marketplaces.${marketplace}.sparse_paths=${sparse_paths}")
    fi

    DOTFILES_OPERATION_LOG_SINK="${item_dir}/operation.log" \
    DOTFILES_OPERATION_FAILURES="${item_dir}/failures.tsv" \
    operation_run "Codex marketplace $marketplace" upgrade install -- \
        env CODEX_HOME="${item_dir}/codex_home" codex "${upgrade_args[@]}" \
        >"${item_dir}/stdout" 2>"${item_dir}/stderr" || result=$?
    printf '%s\n' "$result" >"${item_dir}/status"
    return "$result"
}

cmd_codex_marketplace_plugins_push() {
    validate_plugin_manifest "$CODEX_PLUGIN_MANIFEST" || return 1
    command -v codex >/dev/null 2>&1 || {
        echo "[ERROR] codex CLI not found; cannot reconcile plugins" >&2
        return 1
    }
    repair_codex_marketplace_providers || return 1

    local live_plugins live_marketplaces wanted_plugins wanted_marketplaces
    local plugin marketplace source sparse_path failed=false
    local -a add_args
    live_plugins="$(mktemp)"
    live_marketplaces="$(mktemp)"
    wanted_plugins="$(mktemp)"
    wanted_marketplaces="$(mktemp)"
    if ! render_codex_plugins >"$live_plugins" ||
        ! render_codex_marketplaces >"$live_marketplaces"; then
        rm -f "$live_plugins" "$live_marketplaces" \
            "$wanted_plugins" "$wanted_marketplaces"
        return 1
    fi
    jq -r '.codexPlugins // [] | unique[]' "$CODEX_PLUGIN_MANIFEST" \
        >"$wanted_plugins"
    jq -r '.codexMarketplaces // {} | keys[]' "$CODEX_PLUGIN_MANIFEST" \
        >"$wanted_marketplaces"

    while IFS= read -r marketplace; do
        [ -n "$marketplace" ] || continue
        source="$(jq -r --arg name "$marketplace" \
            '.codexMarketplaces[$name]' "$CODEX_PLUGIN_MANIFEST")"
        if jq -e --arg name "$marketplace" 'has($name)' \
            "$live_marketplaces" >/dev/null; then
            if ! jq -e --arg name "$marketplace" --arg source "$source" \
                '.[$name] == $source' "$live_marketplaces" >/dev/null; then
                echo "[ERROR] Codex marketplace $marketplace has a different source; expected $source" >&2
                failed=true
            fi
            continue
        fi
        log_info "Adding Codex marketplace: $marketplace"
        add_args=(plugin marketplace add "$source")
        while IFS= read -r sparse_path; do
            [ -n "$sparse_path" ] || continue
            add_args+=(--sparse "$sparse_path")
        done < <(jq -r --arg name "$marketplace" \
            '.codexMarketplaceSparsePaths[$name] // [] | .[]' \
            "$CODEX_PLUGIN_MANIFEST")
        operation_run "Codex marketplace $marketplace" "add $source" install -- \
            codex "${add_args[@]}" || {
            echo "[ERROR] Failed to prepare Codex marketplace: $marketplace ($source)" >&2
            failed=true
        }
    done <"$wanted_marketplaces"

    if [ "$failed" = true ]; then
        rm -f "$live_plugins" "$live_marketplaces" \
            "$wanted_plugins" "$wanted_marketplaces"
        return 1
    fi

    while IFS= read -r plugin; do
        [ -n "$plugin" ] || continue
        jq -e --arg plugin "$plugin" 'index($plugin) != null' \
            "$live_plugins" >/dev/null && continue
        log_info "Adding Codex plugin: $plugin"
        operation_run "Codex plugin $plugin" add install -- \
            codex plugin add "$plugin" &&
            operation_record_change plugins "$plugin" || {
            echo "[ERROR] Failed to install Codex plugin: $plugin" >&2
            failed=true
        }
    done <"$wanted_plugins"

    # A repository plugin that the selection excludes leaves this machine.
    while IFS= read -r plugin; do
        [ -n "$plugin" ] || continue
        jq -e --arg plugin "$plugin" 'index($plugin) != null' \
            "$live_plugins" >/dev/null || continue
        log_info "Removing Codex plugin not selected: $plugin"
        operation_run "Codex plugin $plugin" remove install -- \
            codex plugin remove "$plugin" &&
            operation_record_change plugins "${plugin} (removed)" || {
            echo "[ERROR] Failed to remove Codex plugin: $plugin" >&2
            failed=true
        }
    done < <(excluded_agent_elements codexPlugins)
    [ "$failed" = false ] &&
        while IFS= read -r marketplace; do
            [ -n "$marketplace" ] || continue
            jq -e --arg name "$marketplace" 'has($name)' \
                "$live_marketplaces" >/dev/null || continue
            log_info "Removing Codex marketplace not selected: $marketplace"
            operation_run "Codex marketplace $marketplace" remove install -- \
                codex plugin marketplace remove "$marketplace" || {
                echo "[ERROR] Failed to remove Codex marketplace: $marketplace" >&2
                failed=true
            }
        done < <(excluded_agent_elements codexMarketplaces)

    rm -f "$live_plugins" "$live_marketplaces" \
        "$wanted_plugins" "$wanted_marketplaces"
    [ "$failed" = false ]
}

# Remote plugins belong to the Codex account. `codex plugin add` installs a
# missing plugin, or only fills the local cache when the account has it.
cmd_codex_remote_plugins_push() {
    validate_plugin_manifest "$CODEX_PLUGIN_MANIFEST" || return 1
    if [ "${DOTFILES_SKIP_CODEX_REMOTE_PLUGINS:-false}" = true ]; then
        log_info "Skipping Codex remote plugins: accountless environment"
        return 0
    fi

    local missing catalog name remote_id plugin_id
    missing="$(missing_codex_remote_plugins)" || return 1
    if [ -n "$missing" ] && command -v codex >/dev/null 2>&1; then
        catalog="$(operation_run "Codex remote plugin catalog" list query \
            --stdout -- codex plugin list --marketplace openai-curated-remote \
            --available --json)" || catalog='{}'
        while IFS=$'\t' read -r name remote_id; do
            [ -n "$remote_id" ] || continue
            plugin_id="$(printf '%s\n' "$catalog" | jq -r --arg id "$remote_id" '
                first((.installed // []) + (.available // []) | .[] |
                    select(.source.id == $id) | .pluginId) // empty
            ' 2>/dev/null)" || plugin_id=""
            if [ -z "$plugin_id" ]; then
                echo "[WARN] Codex remote plugin not in catalog: $name ($remote_id)" >&2
                continue
            fi
            log_info "Adding Codex remote plugin: $plugin_id"
            operation_run "Codex plugin $plugin_id" add install -- \
                codex plugin add "$plugin_id" ||
                echo "[WARN] Failed to add Codex remote plugin: $plugin_id" >&2
        done <<<"$missing"
    fi
    cmd_codex_remote_plugins_check
}

cmd_codex_plugins_push() {
    local failed=false
    cmd_codex_remote_plugins_push || failed=true
    cmd_codex_marketplace_plugins_push || failed=true
    [ "$failed" = false ]
}

cmd_codex_plugins_update() {
    validate_plugin_manifest "$CODEX_PLUGIN_MANIFEST" || return 1
    command -v codex >/dev/null 2>&1 || {
        echo "[ERROR] codex CLI not found; cannot update plugin marketplaces" >&2
        return 1
    }

    cmd_codex_marketplace_plugins_push || return 1

    read_codex_plugin_state >/dev/null || return 1
    read_codex_marketplace_state >/dev/null || return 1

    local refresh_root marketplace sparse_paths item_dir
    local count=0 index item_status phase_started phase_elapsed
    local live_mp staged_mp staged_cache failed=false

    if [ -d "${CODEX_HOME}/.tmp" ]; then
        refresh_root="$(mktemp -d "${CODEX_HOME}/.tmp/marketplace-refresh.XXXXXX")" || return 1
    elif [ -d "$CODEX_HOME" ]; then
        refresh_root="$(mktemp -d "${CODEX_HOME}/.marketplace-refresh.XXXXXX")" || return 1
    else
        refresh_root="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-codex-marketplaces.XXXXXX")" || return 1
    fi
    MARKETPLACE_REFRESH_TMPDIR="$refresh_root"

    while IFS= read -r marketplace; do
        [ -n "$marketplace" ] || continue
        sparse_paths="$(jq -c --arg name "$marketplace" \
            '.codexMarketplaceSparsePaths[$name] // []' \
            "$CODEX_PLUGIN_MANIFEST")" || {
            failed=true
            continue
        }
        count=$((count + 1))
        item_dir="${refresh_root}/${count}"
        mkdir -p "${item_dir}/codex_home" || {
            rm -rf "$refresh_root"
            MARKETPLACE_REFRESH_TMPDIR=""
            return 1
        }
        printf '%s\n' "$marketplace" >"${item_dir}/name"
        printf '%s\n' "$sparse_paths" >"${item_dir}/sparse_paths"
        if [ -f "${CODEX_HOME}/config.toml" ]; then
            cp "${CODEX_HOME}/config.toml" "${item_dir}/codex_home/config.toml" || {
                rm -rf "$refresh_root"
                MARKETPLACE_REFRESH_TMPDIR=""
                return 1
            }
        fi
        live_mp="${CODEX_HOME}/.tmp/marketplaces/${marketplace}"
        if [ -d "$live_mp" ]; then
            printf '%s\n' "$live_mp" >"${item_dir}/copy_from"
        fi
    done < <(jq -r '.codexMarketplaces // {} | keys[]' \
        "$CODEX_PLUGIN_MANIFEST")

    if [ "$count" -gt 0 ]; then
        phase_started=$SECONDS
        run_marketplace_lanes "$refresh_root" "$count" \
            stage_codex_marketplace_refresh_item || failed=true

        # One parent process commits logs and staged Codex state after all lanes finish.
        index=1
        while [ "$index" -le "$count" ]; do
            item_dir="${refresh_root}/${index}"
            marketplace="$(cat "${item_dir}/name")"
            log_info "Updating Codex plugin marketplace: $marketplace"
            replay_marketplace_item_logs "$item_dir"
            item_status=1
            [ ! -f "${item_dir}/status" ] || item_status="$(cat "${item_dir}/status")"
            if [ "$item_status" -ne 0 ]; then
                failed=true
            else
                staged_mp="${item_dir}/codex_home/.tmp/marketplaces/${marketplace}"
                if [ -d "$staged_mp" ]; then
                    replace_directory_from_stage "$staged_mp" \
                        "${CODEX_HOME}/.tmp/marketplaces/${marketplace}" \
                        "${item_dir}/backup-marketplace" || {
                        echo "[ERROR] Failed to commit Codex marketplace: $marketplace" >&2
                        failed=true
                    }
                fi
                staged_cache="${item_dir}/codex_home/plugins/cache/${marketplace}"
                if [ -d "$staged_cache" ]; then
                    replace_directory_from_stage "$staged_cache" \
                        "${CODEX_HOME}/plugins/cache/${marketplace}" \
                        "${item_dir}/backup-cache" || {
                        echo "[ERROR] Failed to commit Codex plugin cache: $marketplace" >&2
                        failed=true
                    }
                fi
            fi
            index=$((index + 1))
        done

        phase_elapsed=$((SECONDS - phase_started))
        log_info "Refreshed ${count} Codex plugin marketplace(s) in ${phase_elapsed} s"
        operation_log_note \
            "Codex plugin marketplaces refresh: ${count} marketplace(s) (${phase_elapsed} s)"
    fi

    rm -rf "$refresh_root"
    # Read by EXIT trap in sync-agents.sh.
    # shellcheck disable=SC2034
    MARKETPLACE_REFRESH_TMPDIR=""
    [ "$failed" = false ]
}
