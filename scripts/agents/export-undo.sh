# shellcheck shell=bash
# Undo one local change at a time: restore the repository version on this
# machine. Never touch skipped changes, which a full install would overwrite.

UNDO_BACKUP=""

# Keep a copy of every file before the first change to it.
undo_backup() {
    local source="$1" target
    [ -e "$source" ] || return 0
    target="${UNDO_BACKUP}/${source#/}"
    [ ! -e "$target" ] || return 0
    mkdir -p "$(dirname "$target")" && cp -a "$source" "$target"
}

# Rewrite a JSON file with a jq program. Extra arguments go to jq.
undo_json() {
    local file="$1" program="$2" tmp
    shift 2
    [ -f "$file" ] || return 0
    undo_backup "$file" || return 1
    tmp="$(mktemp "${file}.XXXXXX")" || return 1
    if ! jq -S "$@" "$program" "$file" >"$tmp" || ! mv "$tmp" "$file"; then
        rm -f "$tmp"
        return 1
    fi
}

undo_settings() {
    local kind="$1" change="$2" file="$CLAUDE_SETTINGS_FILE"
    [ "$kind" = claude ] || file="$PI_SETTINGS_FILE"
    # Export never reads Claude's MCP permissions, so an undo keeps them.
    # shellcheck disable=SC2016 # jq variables, not shell variables.
    undo_json "$file" '
        ((.permissions.allow // []) |
            map(select(startswith("mcp__") and endswith("__*")))) as $mcp |
        . * {($change.path[0]): $change.before} |
        if $kind == "claude" and $change.path[0] == "permissions" then
            .permissions.allow += ($mcp - .permissions.allow)
        else . end
    ' --arg kind "$kind" --argjson change "$change" || return 1
    if [ "$kind" = pi ] && jq -e '.path[0] == "packages"' <<<"$change" >/dev/null; then
        restore_pi_packages
    fi
}

undo_mcp() {
    local name="$1"
    # shellcheck disable=SC2016 # jq variables, not shell variables.
    undo_json "$CLAUDE_USER_CONFIG" 'del(.mcpServers[$name])' --arg name "$name" &&
        undo_json "$CLAUDE_SETTINGS_FILE" '
            if .permissions.allow then
                .permissions.allow -= ["mcp__" + $name + "__*"]
            else . end' --arg name "$name" &&
        undo_json "$PI_MCP_CONFIG" 'del(.mcpServers[$name])' --arg name "$name" ||
        return 1
    [ ! -f "$CODEX_CONFIG" ] || undo_codex "$(jq -nc --arg name "$name" '{settings: [], mcp: [$name]}')"
}

undo_codex() {
    undo_backup "$CODEX_CONFIG" && codex_toml undo "$1"
}

undo_skill() (
    local name="$1" action="$2" before="$3" lock="$UNDO_BACKUP/skill-lock.json" staged entry
    local path="$AGENT_SKILLS_DIR/$1" link="$CLAUDE_SKILLS_DIR/$1"
    case "$name" in '' | . | .. | */*) return 1 ;; esac
    if [ "$action" != ADD ]; then
        # Download first, so that a network error changes nothing.
        jq -n --arg name "$name" --argjson before "$before" \
            '{skills: {($name): $before}}' >"$lock" || return 1
        # Read by stage_locked_skills in scripts/agents/skills-stage.sh.
        # shellcheck disable=SC2034
        SKILL_LOCK_REPO="$lock"
        trap cleanup_staged_skills EXIT
        stage_locked_skills || return 1
        staged="$STAGED_SKILLS_HOME/.agents/skills/$name"
        [ -f "$staged/SKILL.md" ] || return 1
    fi
    undo_backup "$path" && rm -rf "$path" || return 1
    if [ "$action" = ADD ]; then
        [ ! -L "$link" ] || rm "$link" || return 1
        # The lock can list a skill under another name than its directory.
        # shellcheck disable=SC2016 # jq variables, not shell variables.
        undo_json "$SKILL_LOCK_LIVE" '
            if .skills | has($name) then del(.skills[$name])
            else .skills |= with_entries(select(
                (.value.skillPath // "" | split("/") | .[-2]) != $name)) end
        ' --arg name "$name"
        return
    fi
    cp -a "$staged" "$path" || return 1
    if [ -d "$STAGED_SKILLS_ROOT/docs" ]; then
        mkdir -p "$AGENT_DOCS_DIR" && cp -Rn "$STAGED_SKILLS_ROOT/docs/." "$AGENT_DOCS_DIR/" || true
    fi
    if [ -d "$CLAUDE_SKILLS_DIR" ] && [ ! -e "$link" ]; then
        ln -sfn "$path" "$link" || return 1
    fi
    entry="$(jq -c --arg name "$name" '.skills[$name]' "$STAGED_SKILL_LOCK")" || return 1
    # The applied lock tells sync that this skill came from the repository.
    # shellcheck disable=SC2016 # jq variables, not shell variables.
    undo_json "$SKILL_LOCK_LIVE" '.skills[$name] = $entry' --arg name "$name" --argjson entry "$entry" &&
        undo_json "$APPLIED_SKILL_LOCK" '.skills[$name] = $entry' \
            --arg name "$name" --argjson entry "$before"
)

undo_claude_uninstall() {
    local plugin="$1" scope project
    while IFS=$'\t' read -r scope project; do
        try_claude_plugin_uninstall "$plugin" "$scope" "$project" </dev/null || return 1
    done < <(jq -r --arg plugin "$plugin" '.plugins[$plugin][]? |
        [(.scope // "user"), (.projectPath // "")] | @tsv' \
        "$HOME/.claude/plugins/installed_plugins.json")
}

undo_plugin() {
    local change="$1" group before after name sparse
    local -a args
    group="$(jq -r '.path[0]' <<<"$change")"
    name="$(jq -r '.path[1]' <<<"$change")"
    before="$(jq -r '.before // empty | if type == "object" then .repo // .url else . end' <<<"$change")"
    after="$(jq -r '.after // empty | if type == "object" then .repo // .url else . end' <<<"$change")"
    case "$group" in
    plugins)
        [ -z "$after" ] || undo_claude_uninstall "$after" || return 1
        [ -z "$before" ] || operation_run "Claude plugin $before" install install -- \
            env CLAUDECODE='' claude plugin install "$before"
        ;;
    marketplaces)
        if [ -n "$after" ]; then set -- remove "$name"; else set -- add "$before"; fi
        operation_run "Claude marketplace $name" "$1" install -- \
            env CLAUDECODE='' claude plugin marketplace "$@"
        ;;
    codexPlugins)
        if [ -n "$after" ]; then set -- remove "$after"; else set -- add "$before"; fi
        operation_run "Codex plugin $name" "$1" install -- codex plugin "$@"
        ;;
    codexMarketplaces)
        if [ -n "$after" ]; then
            args=(remove "$name")
        else
            args=(add "$before")
            while IFS= read -r sparse; do
                args+=(--sparse "$sparse")
            done < <(jq -r --arg name "$name" \
                '.codexMarketplaceSparsePaths[$name] // [] | .[]' "$PLUGIN_MANIFEST")
        fi
        operation_run "Codex marketplace $name" "${args[0]}" install -- \
            codex plugin marketplace "${args[@]}"
        ;;
    *) return 1 ;;
    esac
}

# Remove a global npm package from the prefix that provides its command.
undo_tool() {
    local package="$1" command_name="$2" path prefix
    path="$(type -P "$command_name")" || return 1
    prefix="$(cd "$(dirname "$path")/.." && pwd)" || return 1
    [ -d "$prefix/lib/node_modules/$package" ] || {
        echo "[ERROR] $command_name does not come from the npm package $package" >&2
        return 1
    }
    operation_run "npm package $package" uninstall install -- \
        npm uninstall --global --prefix "$prefix" "$package"
}

undo_change() {
    local change="$1" kind action name before
    kind="$(jq -r .kind <<<"$change")"
    action="$(jq -r .action <<<"$change")"
    name="$(jq -r '.path[-1]' <<<"$change")"
    before="$(jq -c .before <<<"$change")"
    case "$kind" in
    claude | pi) undo_settings "$kind" "$change" ;;
    codex) undo_codex "$(jq -nc --arg key "$name" '{settings: [$key], mcp: []}')" ;;
    mcp) undo_mcp "$name" ;;
    skills) undo_skill "$name" "$action" "$before" ;;
    plugins) undo_plugin "$change" ;;
    tools) undo_tool "$(jq -r '.path[1]' <<<"$change")" "$name" ;;
    *) return 1 ;;
    esac
}

print_undo_plan() {
    [ "$UNDO_COUNT" -gt 0 ] || return 0
    echo '[PLAN] Undo on this machine:'
    jq -r '.[] | "  - " + .kind + ": " + .name + (
        if .action == "ADD" then " (remove)"
        elif .action == "REMOVE" then " (bring back)"
        else " (restore the repo version)" end)' "$1"
}

# Plugins leave before their marketplace and return after it.
undo_export_changes() {
    local changes="$1" change label failed=false
    [ "$UNDO_COUNT" -gt 0 ] || return 0
    mkdir -p "$HOME/.dotfiles-backup" &&
        UNDO_BACKUP="$(mktemp -d "$HOME/.dotfiles-backup/export-undo.XXXXXX")" || return 1
    while IFS= read -r change; do
        label="$(jq -r '.kind + ": " + .name' <<<"$change")"
        if undo_change "$change" </dev/null; then
            echo "[INFO] Undone $label"
        else
            echo "[ERROR] Could not undo $label" >&2
            failed=true
        fi
    done < <(jq -c '
        def market: .path[0] | . == "marketplaces" or . == "codexMarketplaces";
        sort_by(if market then (if .action == "REMOVE" then 0 else 2 end) else 1 end)[]
    ' "$changes")
    echo "[INFO] Previous files are in $UNDO_BACKUP"
    [ "$failed" = false ]
}
