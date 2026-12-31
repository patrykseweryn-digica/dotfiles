# shellcheck shell=bash
# Antigravity (standalone agy and T3 Code) instructions, skills, plain-talk, and checks.

ANTIGRAVITY_HOME="${ANTIGRAVITY_HOME:-${HOME}/.gemini}"
ANTIGRAVITY_AGENTS_SOURCE="${ANTIGRAVITY_AGENTS_SOURCE:-${DOTFILES_DIR}/config/antigravity/GEMINI.md}"
ANTIGRAVITY_AGENTS_FILE="${ANTIGRAVITY_HOME}/GEMINI.md"
ANTIGRAVITY_CONFIG_DIR="${ANTIGRAVITY_HOME}/config"
ANTIGRAVITY_SKILLS_DIR="${ANTIGRAVITY_SKILLS_DIR:-${ANTIGRAVITY_CONFIG_DIR}/skills}"
ANTIGRAVITY_LEGACY_SKILLS_DIR="${ANTIGRAVITY_LEGACY_SKILLS_DIR:-${ANTIGRAVITY_HOME}/skills}"
ANTIGRAVITY_PLUGINS_DIR="${ANTIGRAVITY_PLUGINS_DIR:-${ANTIGRAVITY_CONFIG_DIR}/plugins}"
ANTIGRAVITY_MCP_CONFIG="${ANTIGRAVITY_MCP_CONFIG:-${ANTIGRAVITY_CONFIG_DIR}/mcp_config.json}"
T3_ANTIGRAVITY_PROFILES_DIR="${T3_ANTIGRAVITY_PROFILES_DIR:-${HOME}/.t3/userdata/providers/antigravity}"

antigravity_instructions_current() {
    [ -L "$ANTIGRAVITY_AGENTS_FILE" ] &&
        [ "$(readlink "$ANTIGRAVITY_AGENTS_FILE")" = "$ANTIGRAVITY_AGENTS_SOURCE" ] &&
        [ -e "$ANTIGRAVITY_AGENTS_FILE" ]
}

antigravity_skills_link_current() {
    [ -L "$ANTIGRAVITY_SKILLS_DIR" ] &&
        [ "$(readlink "$ANTIGRAVITY_SKILLS_DIR")" = "$AGENT_SKILLS_DIR" ]
}

# Print basenames inside DIR that do not exist under $AGENT_SKILLS_DIR.
antigravity_unmanaged_skills_in() {
    local dir="$1" entry name
    [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
    for entry in "$dir"/*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        name="$(basename "$entry")"
        if [ ! -e "${AGENT_SKILLS_DIR}/${name}" ] && [ ! -L "${AGENT_SKILLS_DIR}/${name}" ]; then
            printf '%s\n' "$name"
        fi
    done
}

t3_antigravity_profile_dirs() {
    local entry
    [ -d "$T3_ANTIGRAVITY_PROFILES_DIR" ] || return 0
    for entry in "$T3_ANTIGRAVITY_PROFILES_DIR"/*; do
        [ -d "$entry" ] || continue
        printf '%s\n' "$entry"
    done
}

sync_antigravity_instructions() {
    link_file "$ANTIGRAVITY_AGENTS_SOURCE" "$ANTIGRAVITY_AGENTS_FILE"
}

sync_antigravity_skills() {
    runtime_active antigravity && path_active agents/skills || return 0

    local unique
    mkdir -p "$AGENT_SKILLS_DIR" "$ANTIGRAVITY_CONFIG_DIR" || return 1

    if ! antigravity_skills_link_current; then
        if [ -d "$ANTIGRAVITY_SKILLS_DIR" ] && [ ! -L "$ANTIGRAVITY_SKILLS_DIR" ]; then
            unique="$(antigravity_unmanaged_skills_in "$ANTIGRAVITY_SKILLS_DIR")"
            if [ -n "$unique" ]; then
                echo "[ERROR] Refusing to replace ${ANTIGRAVITY_SKILLS_DIR}: contains skills absent from ${AGENT_SKILLS_DIR}: $(format_plan_list "$unique")" >&2
                return 1
            fi
        fi
        link_file "$AGENT_SKILLS_DIR" "$ANTIGRAVITY_SKILLS_DIR" || return 1
    fi

    if [ -L "$ANTIGRAVITY_LEGACY_SKILLS_DIR" ]; then
        rm -f "$ANTIGRAVITY_LEGACY_SKILLS_DIR" || return 1
        log_info "Removed obsolete Antigravity legacy skills symlink: $ANTIGRAVITY_LEGACY_SKILLS_DIR"
    elif [ -d "$ANTIGRAVITY_LEGACY_SKILLS_DIR" ]; then
        unique="$(antigravity_unmanaged_skills_in "$ANTIGRAVITY_LEGACY_SKILLS_DIR")"
        if [ -n "$unique" ]; then
            echo "[ERROR] Refusing to remove ${ANTIGRAVITY_LEGACY_SKILLS_DIR}: contains skills absent from ${AGENT_SKILLS_DIR}: $(format_plan_list "$unique")" >&2
            return 1
        fi
        rm -rf "$ANTIGRAVITY_LEGACY_SKILLS_DIR" || return 1
        log_info "Removed obsolete Antigravity skills directory: $ANTIGRAVITY_LEGACY_SKILLS_DIR"
    fi
}

sync_antigravity_plain_talk() {
    runtime_active antigravity || return 0
    path_active agents/plugins || return 0
    path_active agents/plugins/p-severin-skills/plain-talk || return 0

    validate_plain_talk_dir "$PLAIN_TALK_CACHE_DIR" || return 1

    mkdir -p "$ANTIGRAVITY_PLUGINS_DIR" || return 1
    link_file "$PLAIN_TALK_CACHE_DIR" "${ANTIGRAVITY_PLUGINS_DIR}/plain-talk" || return 1

    local profile count=0
    while IFS= read -r profile; do
        [ -n "$profile" ] || continue
        count=$((count + 1))
        mkdir -p "${profile}/config/plugins" || return 1
        link_file "$PLAIN_TALK_CACHE_DIR" "${profile}/config/plugins/plain-talk" || return 1
    done < <(t3_antigravity_profile_dirs)

    if [ "$count" -eq 0 ]; then
        [ "$QUIET" = true ] ||
            echo "[SKIP] Antigravity T3 Code plain-talk: no T3 Code profiles found"
    fi
}

install_antigravity_config() {
    log_info "Installing Antigravity agent config..."
    sync_antigravity_instructions || return 1
    if path_active agents/skills; then
        sync_antigravity_skills || return 1
    fi
}

cmd_antigravity_install() {
    install_antigravity_config || return 1
    if path_active agents/mcp; then
        sync_antigravity_mcp_config || return 1
    fi
    if path_active agents/plugins &&
        path_active agents/plugins/p-severin-skills/plain-talk; then
        cmd_plain_talk_sync || return 1
        sync_antigravity_plain_talk || return 1
    fi
    log_info "Antigravity sync complete"
}

plan_antigravity_settings() {
    if antigravity_instructions_current; then
        emit_plan_check 0 settings:antigravity "Antigravity instructions"
    else
        emit_plan_check 2 settings:antigravity "Antigravity instructions" \
            "$(short_home_path "$ANTIGRAVITY_AGENTS_FILE") needs dotfiles link"
    fi
}

plan_antigravity_skills() {
    runtime_active antigravity || return 0
    local unique issues=""

    if ! antigravity_skills_link_current; then
        issues="${issues:+${issues}; }$(short_home_path "$ANTIGRAVITY_SKILLS_DIR") must link to $(short_home_path "$AGENT_SKILLS_DIR")"
    fi
    if [ -e "$ANTIGRAVITY_LEGACY_SKILLS_DIR" ] || [ -L "$ANTIGRAVITY_LEGACY_SKILLS_DIR" ]; then
        unique="$(antigravity_unmanaged_skills_in "$ANTIGRAVITY_LEGACY_SKILLS_DIR")"
        if [ -n "$unique" ]; then
            emit_state_plan FAIL skills none \
                "Antigravity legacy skills has unmanaged entries: $(format_plan_list "$unique")"
            return 0
        fi
        issues="${issues:+${issues}; }remove obsolete $(short_home_path "$ANTIGRAVITY_LEGACY_SKILLS_DIR")"
    fi
    if [ -n "$issues" ]; then
        emit_state_plan UPDATE skills update "Antigravity skills: ${issues}"
    else
        emit_state_plan PASS skills none "Antigravity skills match repository intent"
    fi
}

plan_antigravity_plugins() {
    runtime_active antigravity || return 0
    path_active agents/plugins/p-severin-skills/plain-talk || return 0

    local target="${ANTIGRAVITY_PLUGINS_DIR}/plain-talk"
    local missing="" profile count=0

    if [ ! -L "$target" ] || [ "$(readlink "$target")" != "$PLAIN_TALK_CACHE_DIR" ] ||
        [ ! -e "$target" ]; then
        missing="${missing:+${missing}, }$(short_home_path "$target")"
    fi

    while IFS= read -r profile; do
        [ -n "$profile" ] || continue
        count=$((count + 1))
        target="${profile}/config/plugins/plain-talk"
        if [ ! -L "$target" ] || [ "$(readlink "$target")" != "$PLAIN_TALK_CACHE_DIR" ] ||
            [ ! -e "$target" ]; then
            missing="${missing:+${missing}, }$(short_home_path "$target")"
        fi
    done < <(t3_antigravity_profile_dirs)

    if [ "$count" -eq 0 ]; then
        emit_state_plan SKIP plugins none \
            "Antigravity T3 Code plain-talk: no T3 Code profiles found"
    fi

    if [ -n "$missing" ]; then
        emit_state_plan UPDATE plugins update \
            "Antigravity plain-talk plugin links need update (${missing})"
    else
        emit_state_plan PASS plugins none \
            "Antigravity plain-talk plugin links match repository intent"
    fi
}

cmd_antigravity_check() {
    local failed=false
    if path_active agents/config/antigravity && ! antigravity_instructions_current; then
        echo "[ERROR] Antigravity instructions link drift: $ANTIGRAVITY_AGENTS_FILE" >&2
        failed=true
    fi
    if path_active agents/skills; then
        if ! antigravity_skills_link_current; then
            echo "[ERROR] Antigravity skills must link to ${AGENT_SKILLS_DIR}: $ANTIGRAVITY_SKILLS_DIR" >&2
            failed=true
        fi
        if [ -e "$ANTIGRAVITY_LEGACY_SKILLS_DIR" ] || [ -L "$ANTIGRAVITY_LEGACY_SKILLS_DIR" ]; then
            echo "[ERROR] Obsolete Antigravity skills path still exists: $ANTIGRAVITY_LEGACY_SKILLS_DIR" >&2
            failed=true
        fi
    fi
    if path_active agents/plugins && path_active agents/plugins/p-severin-skills/plain-talk; then
        local target="${ANTIGRAVITY_PLUGINS_DIR}/plain-talk" profile
        if [ ! -L "$target" ] || [ "$(readlink "$target")" != "$PLAIN_TALK_CACHE_DIR" ] ||
            [ ! -e "$target" ]; then
            echo "[ERROR] Antigravity plain-talk plugin link drift: $target" >&2
            failed=true
        fi
        while IFS= read -r profile; do
            [ -n "$profile" ] || continue
            target="${profile}/config/plugins/plain-talk"
            if [ ! -L "$target" ] || [ "$(readlink "$target")" != "$PLAIN_TALK_CACHE_DIR" ] ||
                [ ! -e "$target" ]; then
                echo "[ERROR] T3 Code Antigravity plain-talk link drift: $target" >&2
                failed=true
            fi
        done < <(t3_antigravity_profile_dirs)
    fi
    [ "$failed" = false ]
}
