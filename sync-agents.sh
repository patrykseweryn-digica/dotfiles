#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Shared paths and runtime config read by sourced scripts/agents/*.sh modules.
# shellcheck disable=SC2034
{
    AGENTS_FILE="${DOTFILES_DIR}/.agents/AGENTS.md"
    MCP_SERVERS="${MCP_SERVERS:-${DOTFILES_DIR}/.agents/mcp-servers.json}"
    CODEX_AGENTS_SOURCE="${DOTFILES_DIR}/config/codex/AGENTS.md"
    CLAUDE_AGENTS_SOURCE="${DOTFILES_DIR}/config/claude/CLAUDE.md"
    PI_AGENTS_SOURCE="${PI_AGENTS_SOURCE:-${DOTFILES_DIR}/config/pi/AGENTS.md}"
    ANTIGRAVITY_AGENTS_SOURCE="${ANTIGRAVITY_AGENTS_SOURCE:-${DOTFILES_DIR}/config/antigravity/GEMINI.md}"
    ANTIGRAVITY_HOME="${ANTIGRAVITY_HOME:-${HOME}/.gemini}"
    ANTIGRAVITY_MCP_CONFIG="${ANTIGRAVITY_MCP_CONFIG:-${ANTIGRAVITY_HOME}/config/mcp_config.json}"
    CURSOR_HOME="${CURSOR_HOME:-${HOME}/.cursor}"
    CURSOR_MCP_CONFIG="${CURSOR_MCP_CONFIG:-${CURSOR_HOME}/mcp.json}"
    KIMI_HOME="${KIMI_CODE_HOME:-${HOME}/.kimi-code}"
    KIMI_MCP_CONFIG="${KIMI_HOME}/mcp.json"
    PI_SETTINGS_TEMPLATE="${PI_SETTINGS_TEMPLATE:-${DOTFILES_DIR}/config/pi/settings.json}"
    CODEX_HOME="${CODEX_HOME:-${HOME}/.codex}"
    CODEX_CONFIG="${CODEX_CONFIG:-${CODEX_HOME}/config.toml}"
    CODEX_SETTINGS_TEMPLATE="${CODEX_SETTINGS_TEMPLATE:-${DOTFILES_DIR}/config/codex/settings.toml}"
    CODEX_AGENTS_FILE="${CODEX_HOME}/AGENTS.md"
    CLAUDE_AGENTS_FILE="${HOME}/.claude/CLAUDE.md"
    CLAUDE_SKILLS_DIR="${HOME}/.claude/skills"
    AGENT_SKILLS_DIR="${HOME}/.agents/skills"
    # Skills link support docs as ../../docs/<path>; ~/.agents/docs holds them.
    AGENT_DOCS_DIR="${AGENT_SKILLS_DIR%/*}/docs"
    PI_AGENT_DIR="${PI_CODING_AGENT_DIR:-${HOME}/.pi/agent}"
    PI_AGENTS_FILE="${PI_AGENT_DIR}/AGENTS.md"
    PI_SETTINGS_FILE="${PI_SETTINGS_FILE:-${PI_AGENT_DIR}/settings.json}"
    PI_SKILLS_DIR="${PI_SKILLS_DIR:-${PI_AGENT_DIR}/skills}"
    # Each runtime links its docs directory to ~/.agents/docs.
    CLAUDE_DOCS_DIR="${CLAUDE_SKILLS_DIR%/*}/docs"
    PI_DOCS_DIR="${PI_SKILLS_DIR%/*}/docs"
    PI_MCP_CONFIG="${PI_MCP_CONFIG:-${PI_AGENT_DIR}/mcp.json}"
    PLUGIN_MANIFEST="${PLUGIN_MANIFEST:-${DOTFILES_DIR}/.agents/plugin-manifest.json}"
    PLAIN_TALK_CACHE_DIR="${PLAIN_TALK_CACHE_DIR:-${HOME}/.agents/plugins/plain-talk}"
    CLAUDE_MANIFEST="${CLAUDE_MANIFEST:-${PLUGIN_MANIFEST}}"
    CODEX_PLUGIN_MANIFEST="${CODEX_PLUGIN_MANIFEST:-${PLUGIN_MANIFEST}}"
    CLAUDE_TEMPLATE_FILE="${CLAUDE_TEMPLATE_FILE:-${DOTFILES_DIR}/config/claude/settings.json}"
    CLAUDE_SETTINGS_FILE="${CLAUDE_SETTINGS_FILE:-${HOME}/.claude/settings.json}"
    CLAUDE_USER_CONFIG="${CLAUDE_USER_CONFIG:-${HOME}/.claude.json}"
    SKILL_LOCK_REPO="${SKILL_LOCK_REPO:-${DOTFILES_DIR}/.agents/skill-lock.json}"
    SKILL_LOCK_LIVE="${SKILL_LOCK_LIVE:-${HOME}/.agents/.skill-lock.json}"
    SKILL_SOURCE_REFS="${SKILL_SOURCE_REFS:-${HOME}/.agents/.skill-source-refs.json}"
    SKILL_NO_ACCESS="${HOME}/.agents/.skill-no-access"
    SKILLS_CLI="${SKILLS_CLI:-skills}"
    EXPORT_GIT_DIR="${EXPORT_GIT_DIR:-${DOTFILES_DIR}}"
    AGENT_TOOLS="${AGENT_TOOLS:-${DOTFILES_DIR}/scripts/agent-tools.sh}"
    TOOL_INVENTORY="${TOOL_INVENTORY:-${DOTFILES_DIR}/.agents/tool-versions.json}"
    QUIET=false
    MARKETPLACE_REFRESH_LANES="${MARKETPLACE_REFRESH_LANES:-4}"
    AGENT_FILTER_TMPDIR=""
    MARKETPLACE_REFRESH_TMPDIR=""
}
# shellcheck source=scripts/operation.sh
source "${DOTFILES_DIR}/scripts/operation.sh"
# shellcheck source=scripts/groups.sh
source "${DOTFILES_DIR}/scripts/groups.sh"
# shellcheck source=scripts/managed-links.sh
source "${DOTFILES_DIR}/scripts/managed-links.sh"

# Agent runtimes that shared steps (MCP, skills, plugins) write to: name,
# label, and the install tree harness each needs. Codex, Grok Build
# and Kimi Code read skills from ~/.agents/skills, which belongs to
# agents/skills, not to a harness.
# shellcheck disable=SC2034
AGENT_RUNTIME_TABLE='codex Codex agents/harness/codex
claude Claude agents/harness/claude-code
pi Pi agents/harness/pi
antigravity Antigravity agents/harness/antigravity
cursor Cursor agents/harness/cursor-cli
grok Grok agents/harness/grok-build
kimi Kimi agents/harness/kimi-code'
trap 'rm -rf ${AGENT_FILTER_TMPDIR:+"$AGENT_FILTER_TMPDIR"} ${MARKETPLACE_REFRESH_TMPDIR:+"$MARKETPLACE_REFRESH_TMPDIR"}; paths_cleanup_shared_cache' EXIT

if ! command -v jq >/dev/null 2>&1; then
    echo "[ERROR] jq is required but not installed" >&2
    exit 1
fi

if [ ! -f "$AGENTS_FILE" ]; then
    echo "[ERROR] Agent instructions not found: $AGENTS_FILE" >&2
    exit 1
fi

if [ ! -f "$MCP_SERVERS" ]; then
    echo "[ERROR] MCP servers file not found: $MCP_SERVERS" >&2
    exit 1
fi

if [ ! -e "$CODEX_AGENTS_SOURCE" ] || [ ! -e "$CLAUDE_AGENTS_SOURCE" ] ||
    [ ! -e "$PI_AGENTS_SOURCE" ] || [ ! -e "$ANTIGRAVITY_AGENTS_SOURCE" ]; then
    echo "[ERROR] Tool-specific agent instruction symlinks are missing" >&2
    exit 1
fi

if [ ! -f "$PI_SETTINGS_TEMPLATE" ]; then
    echo "[ERROR] Pi settings template not found: $PI_SETTINGS_TEMPLATE" >&2
    exit 1
fi

if [ ! -f "$CODEX_SETTINGS_TEMPLATE" ]; then
    echo "[ERROR] Codex settings template not found: $CODEX_SETTINGS_TEMPLATE" >&2
    exit 1
fi


# shellcheck source=scripts/agents/common.sh
source "${DOTFILES_DIR}/scripts/agents/common.sh"
# shellcheck source=scripts/agents/skills.sh
source "${DOTFILES_DIR}/scripts/agents/skills.sh"
# shellcheck source=scripts/agents/skills-stage.sh
source "${DOTFILES_DIR}/scripts/agents/skills-stage.sh"
# shellcheck source=scripts/agents/plugins.sh
source "${DOTFILES_DIR}/scripts/agents/plugins.sh"
# shellcheck source=scripts/agents/plugins-codex.sh
source "${DOTFILES_DIR}/scripts/agents/plugins-codex.sh"
# shellcheck source=scripts/agents/plugins-claude.sh
source "${DOTFILES_DIR}/scripts/agents/plugins-claude.sh"
# shellcheck source=scripts/agents/plain-talk.sh
source "${DOTFILES_DIR}/scripts/agents/plain-talk.sh"
# shellcheck source=scripts/agents/mcp.sh
source "${DOTFILES_DIR}/scripts/agents/mcp.sh"
# shellcheck source=scripts/agents/pi.sh
source "${DOTFILES_DIR}/scripts/agents/pi.sh"
# shellcheck source=scripts/agents/antigravity.sh
source "${DOTFILES_DIR}/scripts/agents/antigravity.sh"
# shellcheck source=scripts/agents/cursor.sh
source "${DOTFILES_DIR}/scripts/agents/cursor.sh"
# shellcheck source=scripts/agents/kimi.sh
source "${DOTFILES_DIR}/scripts/agents/kimi.sh"
# shellcheck source=scripts/agents/settings.sh
source "${DOTFILES_DIR}/scripts/agents/settings.sh"
# shellcheck source=scripts/agents/export.sh
source "${DOTFILES_DIR}/scripts/agents/export.sh"

cmd_state_plan() {
    local python codex_status=1 codex_plan='{}' codex_error=''
    local codex_diff_keys="" codex_detail="" codex_models="" claude_settings=""
    local PLAN_VALIDATED_MANIFEST=""
    local want_codex=false want_claude=false want_pi=false want_antigravity=false want_cursor=false
    local want_kimi=false
    local want_herdr=false want_mcp=false want_skills=false want_plugins=false

    paths_load || return 1
    local scope="${DOTFILES_SCOPE:-all}" codex_mcp="$MCP_SERVERS"
    [ "$scope" != settings ] || codex_mcp=/dev/null
    ! path_active agents/config/codex || want_codex=true
    ! path_active agents/config/claude || want_claude=true
    ! path_active agents/config/pi-packages || want_pi=true
    ! path_active agents/config/antigravity || want_antigravity=true
    ! path_active agents/config/cursor || want_cursor=true
    ! path_active agents/config/kimi || want_kimi=true
    ! path_active agents/tools/herdr || want_herdr=true
    ! path_active agents/mcp || want_mcp=true
    ! path_active agents/skills || want_skills=true
    ! path_active agents/plugins || want_plugins=true

    if [ "$scope" != all ] && [ "$scope" != settings ]; then
        want_codex=false
        want_claude=false
        want_pi=false
        want_antigravity=false
        want_cursor=false
        want_kimi=false
        want_herdr=false
    fi
    [ "$scope" = all ] || [ "$scope" = mcp ] || want_mcp=false
    [ "$scope" = all ] || [ "$scope" = plugins ] || want_plugins=false
    if runtime_active codex &&
        { [ "$want_codex" = true ] || [ "$want_mcp" = true ] ||
            [ "$want_plugins" = true ]; }; then
        if [ -f "$CODEX_CONFIG" ]; then
            if python="$(codex_check_python)"; then
                if codex_plan="$("$python" -IB "${DOTFILES_DIR}/scripts/codex-toml.py" \
                    plan "$CODEX_CONFIG" "$CODEX_SETTINGS_TEMPLATE" "$codex_mcp" \
                    "$CODEX_HOME" 2>/dev/null)"; then
                    codex_status="$(jq -er '.settings' <<<"$codex_plan")" || return 1
                    if [ "$codex_status" -eq 2 ]; then
                        codex_diff_keys="$(jq -r '(.settingsDiffKeys // [])[]' \
                            <<<"$codex_plan" 2>/dev/null || true)"
                        [ -z "$codex_diff_keys" ] ||
                            codex_detail="differs in: $(format_plan_list "$codex_diff_keys")"
                    fi
                else
                    codex_plan='{}'
                    codex_error='Codex configuration is invalid or unreadable; check its TOML and the MCP inventory'
                fi
            else
                codex_error="$CODEX_CHECK_ENV_ERROR"
            fi
        else
            codex_detail="Codex settings file is missing: $(short_home_path "$CODEX_CONFIG")"
        fi
    fi

    if [ "$scope" = all ] || [ "$scope" = settings ]; then
        if [ "$want_codex" = false ]; then
            path_skip_row settings:codex "Codex settings" agents/config/codex
        elif [ -n "$codex_error" ]; then
            emit_state_plan FAIL settings:codex none "$codex_error"
        else
            emit_plan_check "$codex_status" settings:codex "Codex settings" "$codex_detail"
            # UPDATE would make every sync replace the model chosen in Codex.
            codex_models="$(jq -r '(.modelDrift // [])[]' <<<"$codex_plan")" || return 1
            [ -z "$codex_models" ] ||
                emit_state_plan WARN settings:codex-model none \
                    "Codex model differs ($(format_plan_list "$codex_models" 5 '; ')); sync replaces it when it updates Codex settings or MCP. Keep it: ./sync-agents.sh pull-codex-settings"
        fi

        if { [ "$want_claude" = true ] || [ "$want_plugins" = true ]; } &&
            [ "$CLAUDE_MANIFEST" = "$PLUGIN_MANIFEST" ] &&
            validate_plugin_manifest "$PLUGIN_MANIFEST" >/dev/null 2>&1; then
            # Read by validate_plugin_manifest in scripts/agents/plugins.sh.
            # shellcheck disable=SC2034
            PLAN_VALIDATED_MANIFEST="$PLUGIN_MANIFEST"
        fi

        if [ "$want_claude" = true ]; then
            # Reuse this value within this plan only.
            claude_settings="$(read_json_config "$CLAUDE_SETTINGS_FILE")" || claude_settings=''
            plan_claude_settings "$claude_settings" || return 1
        else
            path_skip_row settings:claude "Claude settings" agents/config/claude
        fi

        if [ "$want_pi" = true ]; then
            plan_pi_settings || return 1
        else
            path_skip_row settings:pi "Pi settings" agents/config/pi-packages
        fi

        if [ "$want_antigravity" = true ]; then
            plan_antigravity_settings || return 1
        else
            path_skip_row settings:antigravity "Antigravity settings" agents/config/antigravity
        fi

        if [ "$want_cursor" = true ]; then
            plan_cursor_settings || return 1
        else
            path_skip_row settings:cursor "Cursor settings" agents/config/cursor
        fi

        if [ "$want_kimi" = true ]; then
            plan_kimi_settings || return 1
        else
            path_skip_row settings:kimi "Kimi settings" agents/config/kimi
        fi

        if [ "$want_herdr" = false ]; then
            path_skip_row hooks "Herdr hook" agents/tools/herdr
        elif [ "$want_claude" = false ]; then
            path_skip_row hooks "Herdr hook" agents/config/claude
        else
            plan_herdr_hook "$claude_settings" || return 1
        fi
    fi

    # A category plans the runtimes whose harness is active and reports the
    # others. The shared skill store needs no harness.
    if [ "$scope" = all ] || [ "$scope" = mcp ]; then
        if [ "$want_mcp" = true ]; then
            if [ -n "$AGENT_RUNTIMES" ]; then
                cmd_mcp_plan || return 1
            fi
            skipped_runtime_rows mcp MCP codex claude pi antigravity cursor grok kimi
            skipped_agent_elements mcp mcp
        else
            path_skip_row mcp "MCP" agents/mcp
        fi
    fi

    if [ "$scope" = all ] || [ "$scope" = skills ]; then
        if [ "$want_skills" = true ]; then
            cmd_skills_plan || return 1
            plan_antigravity_skills || return 1
            plan_cursor_skills || return 1
            skipped_runtime_rows skills skills claude pi antigravity cursor
            skipped_agent_elements skill skills
            [ ! -s "$SKILL_NO_ACCESS" ] ||
                sed $'s/^/SKIP\tskills\tnone\tno access to /' "$SKILL_NO_ACCESS"
        else
            path_skip_row skills "Skills" agents/skills
        fi
    fi

    if [ "$scope" = all ] || [ "$scope" = plugins ]; then
        if [ "$want_plugins" = true ]; then
            if runtime_active codex || runtime_active claude; then
                cmd_plugins_plan || return 1
            fi
            cmd_plain_talk_plan || return 1
            plan_antigravity_plugins || return 1
            plan_cursor_plugins || return 1
            skipped_runtime_rows plugins plugins codex claude antigravity cursor
            skipped_agent_elements plugin plugins
        else
            path_skip_row plugins "Plugins" agents/plugins
        fi
    fi
}

cmd_settings_install() {
    if [ "$#" -ne 1 ]; then
        echo "Usage: $0 settings-install {codex|claude|pi|antigravity|cursor|kimi}" >&2
        return 1
    fi
    case "${1:-}" in
    codex)
        [ "${DOTFILES_SCOPE:-all}" != settings ] || MCP_SERVERS=/dev/null
        sync_codex_mcp_config
        ;;
    claude)
        generate_claude_settings
        ;;
    pi)
        mkdir -p "$PI_AGENT_DIR" || return 1
        sync_pi_settings || return 1
        pi_resources install || return 1
        pi_models install || return 1
        restore_pi_packages
        ;;
    antigravity)
        install_antigravity_config
        ;;
    cursor)
        install_cursor_config
        ;;
    kimi)
        install_kimi_config
        ;;
    *)
        echo "Usage: $0 settings-install {codex|claude|pi|antigravity|cursor|kimi}" >&2
        return 1
        ;;
    esac
}

# Sync each selected category into the runtimes whose harness is active. The
# categories are independent, so one failure must not keep the others away.
cmd_install() {
    local plugins_ready=true
    local -a failed=()
    if path_active agents/plugins && ! cmd_plugin_provider_preflight; then
        plugins_ready=false
        failed+=(plugins)
    fi
    ! path_active agents/skills || cmd_install_skills || failed+=(skills)
    if runtime_active codex && path_active agents/config/codex; then
        cmd_codex_install || failed+=("Codex config")
    fi
    if runtime_active pi && path_active agents/config/pi-packages; then
        install_pi_config || failed+=("Pi config")
    fi
    if runtime_active claude && path_active agents/config/claude; then
        install_claude_config || failed+=("Claude config")
    fi
    if runtime_active antigravity && path_active agents/config/antigravity; then
        install_antigravity_config || failed+=("Antigravity config")
    elif runtime_active antigravity && path_active agents/skills; then
        sync_antigravity_skills || failed+=("Antigravity skills")
    fi
    if path_active agents/config/cursor; then
        install_cursor_config || failed+=("Cursor config")
    fi
    sync_cursor_skills || failed+=("Cursor skills")
    if path_active agents/config/kimi; then
        install_kimi_config || failed+=("Kimi config")
    fi
    ! path_active agents/mcp || cmd_push_mcp || failed+=(MCP)
    if path_active agents/plugins && [ "$plugins_ready" = true ]; then
        ! runtime_active claude || cmd_claude_plugins_push ||
            failed+=("Claude plugins")
        if runtime_active codex; then
            cmd_codex_marketplace_plugins_push && cmd_codex_marketplace_plugins_check ||
                failed+=("Codex plugins")
        fi
        cmd_plain_talk_sync || failed+=("plain-talk cache")
        ! runtime_active antigravity || sync_antigravity_plain_talk ||
            failed+=("Antigravity plugins")
        sync_cursor_plain_talk || failed+=("Cursor plugins")
    fi

    if [ "${#failed[@]}" -gt 0 ]; then
        echo "[ERROR] Agent config incomplete: $(format_plan_list "$(printf '%s\n' "${failed[@]}")" 0). The rest is applied; see the errors above" >&2
        return 1
    fi
    log_info "Agent config sync complete"
}

while [[ "${1:-}" == --* ]]; do
    case "$1" in
    --quiet)
        # Read by log_info and sourced domain modules.
        # shellcheck disable=SC2034
        QUIET=true
        shift
        ;;
    *)
        echo "[ERROR] Unknown flag: $1" >&2
        exit 1
        ;;
    esac
done

# Commands that apply or check this machine see only the selected skills,
# plugins and MCP servers. Export, pull and preflight commands keep the full
# repository inventories.
case "${1:-}" in
state-plan | settings-install | install | push-mcp | mcp-check | \
    push-skills | skills-check | skills-update | push-plugins | \
    plugins-check | plugins-update | plain-talk-sync | plain-talk-check | \
    codex-install | codex-check | \
    codex-plugins-check | pi-install | pi-check | antigravity-install | \
    antigravity-check | cursor-install | cursor-check | \
    kimi-install | kimi-check | claude-install | \
    claude-prune | claude-settings-check)
    # Ask Git before writing skills. Sync plans ask again only after a refusal,
    # so that new access is noticed; plain status stays offline.
    case "$1:${DOTFILES_UPDATE_MODE:+sync}" in
    install:* | push-skills:* | skills-update:*) private_check=true ;;
    state-plan:sync) [ ! -f "$SKILL_NO_ACCESS" ] || private_check=true ;;
    esac
    if [ "${private_check:-false}" = true ]; then
        paths_load || exit 1
        ! path_active agents/skills || check_private_skill_access || exit 1
    fi
    prepare_selected_agent_inventories || exit 1
    ;;
esac

# Codex keeps settings and MCP servers in one file. An empty source leaves
# the part whose category is off as it is.
case "${1:-}" in
state-plan | install | push-mcp)
    if [ "${DOTFILES_SCOPE:-all}" = mcp ] || ! path_active agents/config/codex; then
        CODEX_SETTINGS_TEMPLATE=/dev/null
    fi
    ;;
esac
case "${1:-}" in
state-plan | install | settings-install)
    path_active agents/mcp || MCP_SERVERS=/dev/null
    ;;
esac

case "${1:-}" in
state-plan)
    cmd_state_plan
    ;;
settings-install)
    shift
    cmd_settings_install "$@"
    ;;
install)
    cmd_install
    ;;
pull-codex-settings)
    cmd_pull_codex_settings
    ;;
pull-mcp)
    shift
    cmd_pull_mcp "$@"
    ;;
push-mcp)
    cmd_push_mcp
    ;;
mcp-check)
    cmd_mcp_check
    ;;
pull-skills)
    shift
    cmd_pull_skills "$@"
    ;;
skills-preflight)
    cmd_skills_preflight
    ;;
push-skills)
    cmd_push_skills
    ;;
skills-check)
    cmd_skills_check
    ;;
pull-plugins)
    shift
    cmd_pull_plugins "$@"
    ;;
push-plugins)
    cmd_push_plugins
    ;;
codex-install)
    cmd_codex_install
    ;;
codex-check)
    cmd_codex_check
    ;;
codex-plugins-check)
    cmd_codex_marketplace_plugins_check
    ;;
codex-plugins-export)
    cmd_codex_marketplace_plugins_export
    ;;
plugins-check)
    cmd_plugins_check
    ;;
plugins-export)
    cmd_plugins_export
    ;;
plugins-update)
    cmd_plugins_update
    ;;
plain-talk-sync)
    shift
    cmd_plain_talk_sync "$@"
    ;;
plain-talk-check)
    cmd_plain_talk_check
    ;;
export)
    shift
    cmd_export "$@"
    ;;
pi-install)
    cmd_pi_install
    ;;
pi-packages-update)
    cmd_pi_packages_update
    ;;
pi-check)
    cmd_pi_check
    ;;
antigravity-install)
    cmd_antigravity_install
    ;;
antigravity-check)
    cmd_antigravity_check
    ;;
cursor-install)
    cmd_cursor_install
    ;;
cursor-check)
    cmd_cursor_check
    ;;
kimi-install)
    cmd_kimi_install
    ;;
kimi-check)
    cmd_kimi_check
    ;;
claude-install)
    cmd_claude_install
    ;;
skills-update)
    shift
    cmd_skills_update "$@"
    ;;
claude-export)
    shift
    cmd_claude_plugins_export "$@"
    ;;
claude-prune)
    shift
    cmd_claude_plugins_prune "$@"
    ;;
skills-export)
    cmd_lock_skills_export
    ;;
claude-settings-check)
    cmd_claude_settings_check
    ;;
*)
    echo "Usage: $0 [--quiet] <command>"
    echo
    echo "  state-plan      Print the offline local state plan"
    echo "  settings-install Apply one runtime's repository settings"
    echo "  pull-codex-settings"
    echo "                  Preview and confirm live Codex settings import"
    echo "  pull-mcp         Preview and confirm live MCP import"
    echo "  push-mcp         Render shared MCP state into runtimes"
    echo "  mcp-check        Compare normalized MCP state"
    echo "  pull-skills      Preview and confirm live skill import"
    echo "  skills-preflight Resolve every repository skill from current upstream"
    echo "  push-skills      Update and reconcile current upstream skills"
    echo "  skills-check     Compare runtime skills with shared inventory"
    echo "  pull-plugins     Preview and confirm live plugin import"
    echo "  push-plugins     Apply membership without version updates"
    echo "  install          Sync shared agent config into selected harnesses"
    echo "  plugins-check    Check Codex and Claude against shared plugin manifest"
    echo "  plugins-export   Export Codex and Claude into shared plugin manifest"
    echo "  plugins-update   Update Codex marketplaces and installed Claude plugins"
    echo "  plain-talk-sync  Populate or refresh shared plain-talk cache from upstream"
    echo "  plain-talk-check Validate shared plain-talk cache offline"
    echo "  export [settings|mcp|skills|plugins|tools]  Select portable changes to save"
    echo "  codex-install    Link AGENTS.md and generate Codex config"
    echo "  codex-check      Exit 1 if Codex config is out of sync"
    echo "  codex-plugins-check"
    echo "                  Exit 1 if remote Codex plugins differ from manifest"
    echo "  codex-plugins-export"
    echo "                  Replace manifest with current remote Codex plugins"
    echo "  pi-install       Link instructions, restore settings and packages"
    echo "  pi-packages-update Update installed Pi packages"
    echo "  pi-check         Exit 1 if Pi settings or packages drift"
    echo "  antigravity-install"
    echo "                  Link GEMINI.md, skills, plain-talk, and MCP for Antigravity"
    echo "  antigravity-check"
    echo "                  Exit 1 if Antigravity config drifts"
    echo "  cursor-install   Sync global rule, skills, plain-talk, and MCP for Cursor CLI"
    echo "  cursor-check     Exit 1 if Cursor rules or skills drift"
    echo "  kimi-install     Render AGENTS.md with plain-talk and sync MCP for Kimi Code"
    echo "  kimi-check       Exit 1 if Kimi instructions drift"
    echo "  claude-install   Link AGENTS.md, generate Claude settings, install plugins and skills"
    echo "  skills-update    Update global skills shared by Codex, Claude, and Pi"
    echo "  claude-export    Sync installed Claude plugins/marketplaces into manifest"
    echo "  claude-prune     Remove Claude plugins/marketplaces not listed in manifest"
    echo "  skills-export    Export local skill changes while keeping pending repo updates"
    echo "  claude-settings-check"
    echo "                  Exit 1 if Claude settings differ from the template"
    exit 1
    ;;
esac
