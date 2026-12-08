#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENTS_FILE="${DOTFILES_DIR}/.agents/AGENTS.md"
MCP_SERVERS="${MCP_SERVERS:-${DOTFILES_DIR}/.agents/mcp-servers.json}"
CODEX_AGENTS_SOURCE="${DOTFILES_DIR}/config/codex/AGENTS.md"
CLAUDE_AGENTS_SOURCE="${DOTFILES_DIR}/config/claude/CLAUDE.md"
PI_AGENTS_SOURCE="${PI_AGENTS_SOURCE:-${DOTFILES_DIR}/config/pi/AGENTS.md}"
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
PI_MCP_CONFIG="${PI_MCP_CONFIG:-${HOME}/.agents/mcp.json}"
PLUGIN_MANIFEST="${PLUGIN_MANIFEST:-${DOTFILES_DIR}/.agents/plugin-manifest.json}"
CLAUDE_MANIFEST="${CLAUDE_MANIFEST:-${PLUGIN_MANIFEST}}"
CODEX_PLUGIN_MANIFEST="${CODEX_PLUGIN_MANIFEST:-${PLUGIN_MANIFEST}}"
CODEX_REMOTE_PLUGIN_CACHE="${CODEX_REMOTE_PLUGIN_CACHE:-${CODEX_HOME}/plugins/cache/openai-curated-remote}"
CLAUDE_TEMPLATE_FILE="${CLAUDE_TEMPLATE_FILE:-${DOTFILES_DIR}/config/claude/settings.json}"
CLAUDE_SETTINGS_FILE="${CLAUDE_SETTINGS_FILE:-${HOME}/.claude/settings.json}"
CLAUDE_USER_CONFIG="${CLAUDE_USER_CONFIG:-${HOME}/.claude.json}"
SKILL_LOCK_REPO="${SKILL_LOCK_REPO:-${DOTFILES_DIR}/.agents/skill-lock.json}"
SKILL_LOCK_LIVE="${SKILL_LOCK_LIVE:-${HOME}/.agents/.skill-lock.json}"
SKILL_SOURCE_REFS="${SKILL_SOURCE_REFS:-${HOME}/.agents/.skill-source-refs.json}"
APPLIED_SKILL_LOCK="${AGENT_SKILLS_DIR%/*}/.dotfiles-applied-skill-lock.json"
SKILLS_CLI="${SKILLS_CLI:-skills}"
# The skills CLI owns these lock fields; the repository owns all others.
SKILL_LOCK_RUNTIME_FIELDS='def runtime_fields:
    {skillFolderHash, installedAt, updatedAt, pluginName}
    | with_entries(select(.value != null));'
EXPORT_GIT_DIR="${EXPORT_GIT_DIR:-${DOTFILES_DIR}}"
AGENT_TOOLS="${AGENT_TOOLS:-${DOTFILES_DIR}/scripts/agent-tools.sh}"
TOOL_INVENTORY="${TOOL_INVENTORY:-${DOTFILES_DIR}/.agents/tool-versions.json}"
# shellcheck source=scripts/operation.sh
source "${DOTFILES_DIR}/scripts/operation.sh"
# shellcheck source=scripts/groups.sh
source "${DOTFILES_DIR}/scripts/groups.sh"

QUIET=false
MARKETPLACE_REFRESH_LANES="${MARKETPLACE_REFRESH_LANES:-4}"
# Set by prepare_selected_agent_inventories.
AGENT_INVENTORIES_PREPARED=false
AGENT_FILTER_TMPDIR=""
AGENT_EXCLUDED_FILE=""
SYNC_RESOLVED_FILE=""
# Set during parallel marketplace refreshes.
MARKETPLACE_REFRESH_TMPDIR=""
# Agent runtimes that shared steps (MCP, skills, plugins) write to: name,
# label, and the install tree harness each needs. Codex, Cursor CLI and
# Grok Build read skills from ~/.agents/skills, which belongs to
# agents/skills, not to a harness.
AGENT_RUNTIME_TABLE='codex Codex agents/harness/codex
claude Claude agents/harness/claude-code
pi Pi agents/harness/pi'
# The runtimes whose harness is active. Apply and check commands narrow
# this in prepare_selected_agent_inventories; export, pull and preflight
# commands see all runtimes.
AGENT_RUNTIMES="codex claude pi"
trap 'rm -rf ${AGENT_FILTER_TMPDIR:+"$AGENT_FILTER_TMPDIR"} ${MARKETPLACE_REFRESH_TMPDIR:+"$MARKETPLACE_REFRESH_TMPDIR"} ${SYNC_RESOLVED_FILE:+"$SYNC_RESOLVED_FILE" "${SYNC_RESOLVED_FILE}.states"}' EXIT
STAGED_SKILLS_ROOT=""
STAGED_SKILLS_HOME=""
STAGED_SKILL_LOCK=""
SKILL_TX_TARGETS=()
SKILL_TX_BACKUPS=()
SKILL_TX_HAD_ORIGINAL=()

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

if [ ! -e "$CODEX_AGENTS_SOURCE" ] || [ ! -e "$CLAUDE_AGENTS_SOURCE" ] || [ ! -e "$PI_AGENTS_SOURCE" ]; then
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

log_info() {
    [ "$QUIET" = true ] && return
    echo "[INFO] $*"
}

# Return 0 when at least one active agent category excludes an element.
agent_inventories_need_filtering() {
    local skills_on=false mcp_on=false plugins_on=false line
    ! path_active agents/skills || skills_on=true
    ! path_active agents/mcp || mcp_on=true
    ! path_active agents/plugins || plugins_on=true
    while IFS= read -r line; do
        case "$line" in
        agents/skills/*$'\t'*)
            [ "$skills_on" = true ] || continue
            case "$line" in *$'\t'selected$'\t'*) ;; *) return 0 ;; esac
            ;;
        agents/mcp/*$'\t'*)
            [ "$mcp_on" = true ] || continue
            case "$line" in *$'\t'selected$'\t'*) ;; *) return 0 ;; esac
            ;;
        agents/plugins/*$'\t'*)
            [ "$plugins_on" = true ] || continue
            case "$line" in *$'\t'selected$'\t'*) ;; *) return 0 ;; esac
            ;;
        esac
    done <<<"$DOTFILES_RESOLVED_STATES"
    return 1
}

# Point the inventory variables at copies that keep only the selected
# skills, plugins and MCP servers. Record the excluded ones in
# AGENT_EXCLUDED_FILE, so apply removes them and status reports them.
# install-tree.py owns the element rules. An invalid inventory stays as it
# is, so that its own check reports it.
prepare_selected_agent_inventories() {
    [ "$AGENT_INVENTORIES_PREPARED" = false ] || return 0
    if ! paths_cache_valid; then
        SYNC_RESOLVED_FILE="$(mktemp)" || return 1
        unset DOTFILES_RESOLVED_CACHE_ENV
        export DOTFILES_RESOLVED_JSON_FILE="$SYNC_RESOLVED_FILE"
    fi
    paths_load || return 1
    groups_export_cache
    AGENT_RUNTIMES="$(active_agent_runtimes)" || return 1
    if ! agent_inventories_need_filtering; then
        AGENT_EXCLUDED_FILE=""
        AGENT_INVENTORIES_PREPARED=true
        return 0
    fi
    AGENT_FILTER_TMPDIR="$(mktemp -d)" || return 1
    local dir="$AGENT_FILTER_TMPDIR"
    local claude_shared=false codex_shared=false
    [ "$CLAUDE_MANIFEST" != "$PLUGIN_MANIFEST" ] || claude_shared=true
    [ "$CODEX_PLUGIN_MANIFEST" != "$PLUGIN_MANIFEST" ] || codex_shared=true
    local resolved_input="${dir}/resolved.json"
    if [ -n "${DOTFILES_RESOLVED_JSON_FILE:-}" ] &&
        [ -f "$DOTFILES_RESOLVED_JSON_FILE" ]; then
        resolved_input="$DOTFILES_RESOLVED_JSON_FILE"
    else
        printf '%s\n' "$DOTFILES_RESOLVED_JSON" >"$resolved_input" || return 1
    fi
    local -a args=(
        --resolved "$resolved_input" --excluded "${dir}/excluded.json"
        --skills "$SKILL_LOCK_REPO" "${dir}/skill-lock.json"
        --mcp "$MCP_SERVERS" "${dir}/mcp-servers.json"
        --plugins "$PLUGIN_MANIFEST" "${dir}/plugin-manifest.json"
    )
    [ "$claude_shared" = true ] ||
        args+=(--plugins "$CLAUDE_MANIFEST" "${dir}/claude-manifest.json")
    [ "$codex_shared" = true ] ||
        args+=(--plugins "$CODEX_PLUGIN_MANIFEST" "${dir}/codex-manifest.json")
    install_tree agents "${args[@]}" || return 1

    AGENT_EXCLUDED_FILE="${dir}/excluded.json"
    [ ! -f "${dir}/skill-lock.json" ] || SKILL_LOCK_REPO="${dir}/skill-lock.json"
    [ ! -f "${dir}/mcp-servers.json" ] || MCP_SERVERS="${dir}/mcp-servers.json"
    [ ! -f "${dir}/plugin-manifest.json" ] ||
        PLUGIN_MANIFEST="${dir}/plugin-manifest.json"
    if [ "$claude_shared" = true ]; then
        CLAUDE_MANIFEST="$PLUGIN_MANIFEST"
    elif [ -f "${dir}/claude-manifest.json" ]; then
        CLAUDE_MANIFEST="${dir}/claude-manifest.json"
    fi
    if [ "$codex_shared" = true ]; then
        CODEX_PLUGIN_MANIFEST="$PLUGIN_MANIFEST"
    elif [ -f "${dir}/codex-manifest.json" ]; then
        CODEX_PLUGIN_MANIFEST="${dir}/codex-manifest.json"
    fi
    AGENT_INVENTORIES_PREPARED=true
}

# Print the agent runtimes whose harness is active.
active_agent_runtimes() {
    local name title harness
    while read -r name title harness; do
        ! path_active "$harness" || printf '%s ' "$name"
    done <<<"$AGENT_RUNTIME_TABLE"
}

runtime_active() {
    case " $AGENT_RUNTIMES " in
    *" $1 "*) return 0 ;;
    esac
    return 1
}

# Print a state plan SKIP row for each RUNTIME of CATEGORY whose harness is
# not active: "<runtime label> LABEL (<harness path>): <reason>".
skipped_runtime_rows() {
    local category="$1" label="$2" runtime name title harness
    shift 2
    for runtime in "$@"; do
        ! runtime_active "$runtime" || continue
        while read -r name title harness; do
            [ "$name" != "$runtime" ] ||
                path_skip_row "$category" "${title} ${label}" "$harness"
        done <<<"$AGENT_RUNTIME_TABLE"
    done
}

# Print the excluded repository elements of one kind as a JSON array.
# Kinds: skills, mcp, claudePlugins, codexPlugins, codexRemotePlugins,
# marketplaces, codexMarketplaces.
excluded_agent_json() {
    if [ -n "$AGENT_EXCLUDED_FILE" ]; then
        jq -c --arg kind "$1" '.[$kind]' "$AGENT_EXCLUDED_FILE"
    else
        echo '[]'
    fi
}

# Print the excluded repository elements of one kind, one per line.
excluded_agent_elements() {
    excluded_agent_json "$1" | jq -r '.[]'
}

# Print each skipped element of FIELD (skill, plugin, mcp) with its path and
# reason: as status TSV rows when CATEGORY is given, else as [SKIP] lines.
skipped_agent_elements() {
    local field="$1" category="${2:-}"
    jq -r --arg field "$field" --arg category "$category" "$ACTIVE_NODE_JQ"'
        .nodes[] |
        select(.[$field] != null and (active | not)) |
        (.[$field] + " (" + .path + "): " +
            (if (.reason // "") != "" then .reason else "not selected" end)) |
        if $category == "" then "[SKIP] " + .
        else "SKIP\t" + $category + "\tnone\t" + . end
    ' <<<"$DOTFILES_RESOLVED_JSON"
}

log_skipped_agent_elements() {
    [ "$QUIET" = false ] || return 0
    skipped_agent_elements "$1"
}

# Run a command from another directory inside one bounded operation.
run_in_dir() {
    cd "$1" || return 1
    shift
    "$@"
}

read_json_config() {
    local config="$1" repair="${2:-}"
    if { [ "$config" != - ] && [ ! -f "$config" ]; } ||
        ! jq -ces 'if length == 1 and (.[0] | type == "object") then .[0]
            else error("expected one JSON object") end' "$config" 2>/dev/null; then
        echo "[ERROR] Invalid JSON config; expected exactly one object: $config" >&2
        [ -z "$repair" ] || echo "Run: ./sync-agents.sh $repair" >&2
        return 1
    fi
}

validate_json_config() {
    read_json_config "$@" >/dev/null
}

# Print runtime|directory for each skill directory: the shared store, then
# the Claude and Pi directories when their harness is active.
skill_runtime_rows() {
    printf 'Shared|%s\n' "$AGENT_SKILLS_DIR"
    ! runtime_active claude || printf 'Claude|%s\n' "$CLAUDE_SKILLS_DIR"
    ! runtime_active pi || printf 'Pi|%s\n' "$PI_SKILLS_DIR"
}

# Print label|candidate|target for each path that applying the staged
# skills in CANDIDATES replaces: the skill and docs directories of
# skill_runtime_rows, then the skill locks.
skill_apply_rows() {
    local candidates="$1"
    printf '%s|%s|%s\n' codex "${candidates}/codex" "$AGENT_SKILLS_DIR" \
        docs "${candidates}/docs" "$AGENT_DOCS_DIR"
    ! runtime_active claude ||
        printf '%s|%s|%s\n' claude "${candidates}/claude" "$CLAUDE_SKILLS_DIR" \
            docs-claude "${candidates}/docs-claude" "$CLAUDE_DOCS_DIR"
    ! runtime_active pi ||
        printf '%s|%s|%s\n' pi "${candidates}/pi" "$PI_SKILLS_DIR" \
            docs-pi "${candidates}/docs-pi" "$PI_DOCS_DIR"
    printf '%s|%s|%s\n' \
        skill-lock "${STAGED_SKILLS_ROOT}/live-lock.json" "$SKILL_LOCK_LIVE" \
        applied-lock "${STAGED_SKILLS_ROOT}/applied-lock.json" "$APPLIED_SKILL_LOCK"
}

link_file() {
    local source_path="$1"
    local target_path="$2"
    local backup_dir="${HOME}/.dotfiles-backup"

    if [ -L "$target_path" ] && [ "$(readlink "$target_path")" = "$source_path" ]; then
        return
    fi

    if [ -e "$target_path" ] || [ -L "$target_path" ]; then
        mkdir -p "$backup_dir" || return 1
        local backup_path
        backup_path=$(mktemp -d "${backup_dir}/$(basename "$target_path").XXXXXX") || return 1
        backup_path="${backup_path}/$(basename "$target_path")"
        cp -rP "$target_path" "$backup_path" || return 1
        rm -rf "$target_path" || return 1
        log_info "Backed up $target_path to $backup_path"
    fi

    mkdir -p "$(dirname "$target_path")" || return 1
    ln -s "$source_path" "$target_path" || return 1
    log_info "Linked $target_path -> $source_path"
}

normalize_skill_lock() {
    jq -e -S '
        select((.skills | type) == "object")
        | {
            # Remote skills track upstream, so drop the installer commit pin.
            skills: (.skills | map_values(
                del(.skillFolderHash, .installedAt, .updatedAt, .pluginName,
                    .commit)
            )),
            dismissed: (.dismissed // {})
        }
    ' "$1"
}

normalize_live_skill_lock() {
    local source_file="$1"
    local target_file="$2"
    local normalized installed_names
    normalized="$(mktemp)"
    installed_names="$(mktemp)"

    normalize_skill_lock "$source_file" >"$normalized" || {
        rm -f "$normalized" "$installed_names"
        return 1
    }
    write_live_skill_names "$AGENT_SKILLS_DIR" "$installed_names" || {
        rm -f "$normalized" "$installed_names"
        return 1
    }
    local status=0
    jq -e -S --rawfile installed "$installed_names" '
        ($installed | split("\n") | map(select(length > 0))) as $installed
        | .skills |= (
            to_entries
            | map(
                .key as $key
                | (.value.skillPath // "" | split("/")) as $parts
                | if ($installed | index($key)) != null then
                    .
                  elif ($parts | length) >= 2 and
                       ($installed | index($parts[-2])) != null then
                    .key = $parts[-2]
                  else
                    empty
                  end
            )
            | group_by(.key)
            | if any(.[]; length > 1) then
                error("normalized skill names collide")
              else
                map(.[0]) | from_entries
              end
        )
    ' "$normalized" >"$target_file" || status=$?
    rm -f "$normalized" "$installed_names"
    return "$status"
}

# Every managed skill comes from an upstream lock entry. A live skill without
# one has no source to install it from on another machine.
build_live_skill_inventory() {
    local lock_target="$1"
    local unmanaged_target="$2"

    [ -f "$SKILL_LOCK_LIVE" ] || {
        echo "[ERROR] Missing live skill lock: $SKILL_LOCK_LIVE" >&2
        return 1
    }
    [ -d "$AGENT_SKILLS_DIR" ] || {
        echo "[ERROR] Missing live skill directory: $AGENT_SKILLS_DIR" >&2
        return 1
    }

    local live skill_path repo_lock="$SKILL_LOCK_REPO"
    if ! live="$(read_json_config "$SKILL_LOCK_LIVE")" ||
        ! normalize_live_skill_lock - "$lock_target" <<<"$live"; then
        echo "[ERROR] Invalid live skill lock: $SKILL_LOCK_LIVE" >&2
        return 1
    fi
    [ -f "$repo_lock" ] || repo_lock=/dev/null
    for skill_path in "$AGENT_SKILLS_DIR"/*; do
        if { [ -d "$skill_path" ] && [ -f "${skill_path}/SKILL.md" ]; } ||
            { [ -f "$skill_path" ] && [[ "$skill_path" == *.skill ]]; }; then
            printf '%s\0' "${skill_path##*/}"
        fi
    done | jq -Rrs --slurpfile normalized "$lock_target" \
        --slurpfile live <(printf '%s\n' "$live") --slurpfile repo "$repo_lock" '
        split("\u0000")[] | select(length > 0) |
        select($normalized[0].skills[.] == null and
            $live[0].skills[.] == null and $repo[0].skills[.] == null)
    ' >"$unmanaged_target"
}

report_unmanaged_skills() {
    local unmanaged_file="$1"
    [ -s "$unmanaged_file" ] || return 0
    echo "[ERROR] Live skills without an upstream source:" >&2
    sed 's/^/  - /' "$unmanaged_file" >&2
    echo "Publish each skill upstream and install it with" \
        "'${SKILLS_CLI} add', or remove it." >&2
    return 1
}

write_expected_skill_names() {
    jq -r '.skills | keys[]' "$SKILL_LOCK_REPO" | sort -u >"$1"
}

write_live_skill_names() {
    local root="$1"
    local target_file="$2"
    local skill_path

    : >"$target_file" || return 1
    [ -d "$root" ] || return 1

    for skill_path in "$root"/*; do
        if { [ -L "$skill_path" ] && [ -e "$skill_path" ]; } ||
            { [ -d "$skill_path" ] && [ -f "${skill_path}/SKILL.md" ]; } ||
            { [ -f "$skill_path" ] && [[ "$skill_path" == *.skill ]]; }; then
            printf '%s\n' "${skill_path##*/}"
        fi
    done | sort -u >"$target_file"
}

# Print dangling and looping links in a skill root. The test builtin needs no
# process per link; find errors stay on stderr and do not count as stale links.
list_stale_skill_links() {
    local link
    while IFS= read -r link; do
        [ -e "$link" ] || printf '%s\n' "$link"
    done < <(find -H "$1" -mindepth 1 -maxdepth 1 -type l)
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

    jq -c '
        .[]
        | select(.enabled != false)
        | .name as $name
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
        | select(.value.disabled != true)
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

available_mcp_runtimes() {
    runtime_active codex &&
        { [ -n "${codex_plan:-}" ] || command -v codex >/dev/null 2>&1; } &&
        echo codex
    runtime_active claude && [ -f "$CLAUDE_USER_CONFIG" ] && echo claude
    runtime_active pi && [ -f "$PI_MCP_CONFIG" ] && echo pi
    return 0
}

collect_mcp_rows() {
    ! runtime_active codex || collect_codex_mcp || return 1
    ! runtime_active claude || collect_claude_mcp || return 1
    ! runtime_active pi || collect_pi_mcp || return 1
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
                "(^|[-_])(access[-_]?token|api[-_]?key|secret|" +
                "password|oauth)(=|:|$)";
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
                        "[?&](access_?token|api_?key|secret|" +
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
    mv "$filtered" "$rows"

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

    mcp_rows_to_inventory "$rows" >"$candidate"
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
}

cmd_mcp_check() {
    local rows wanted actual runtime config failed=false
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
    collect_mcp_rows >"$rows" || {
        rm -f "$rows" "$wanted"
        return 1
    }
    normalize_mcp_inventory "$MCP_SERVERS" >"$wanted"

    for runtime in $AGENT_RUNTIMES; do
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
        if cmp -s "$wanted" "$actual"; then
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
            .packages = ((.packages // []) | map(unpin_pi_package))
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

require_clean_export_checkout() {
    local dirty
    git -C "$EXPORT_GIT_DIR" rev-parse --is-inside-work-tree \
        >/dev/null 2>&1 || {
        echo "[ERROR] Export requires a Git checkout: $EXPORT_GIT_DIR" >&2
        return 1
    }
    dirty="$(git -C "$EXPORT_GIT_DIR" status --porcelain \
        --untracked-files=all)" || {
        echo "[ERROR] Could not inspect export checkout" >&2
        return 1
    }
    if [ -n "$dirty" ]; then
        echo "[ERROR] Export requires a clean checkout" >&2
        return 1
    fi
}

rollback_export_targets() {
    local backup_root="$1" failed=false index target
    for index in "${!EXPORT_TARGETS[@]}"; do
        target="${EXPORT_TARGETS[$index]}"
        if [ -f "${backup_root}/${index}" ]; then
            cp -p "${backup_root}/${index}" "$target" || failed=true
        else
            rm -f "$target" || failed=true
        fi
    done
    [ "$failed" = false ]
}

apply_export_candidates() {
    local root="$1"
    local backup_root="${root}/backups"
    local index target candidate
    mkdir -p "$backup_root" || return 1
    for index in "${!EXPORT_TARGETS[@]}"; do
        target="${EXPORT_TARGETS[$index]}"
        [ ! -e "$target" ] || cp -a "$target" "${backup_root}/${index}" ||
            return 1
    done
    for index in "${!EXPORT_TARGETS[@]}"; do
        target="${EXPORT_TARGETS[$index]}"
        candidate="${EXPORT_CANDIDATES[$index]}"
        mkdir -p "$(dirname "$target")" || {
            rollback_export_targets "$backup_root" || true
            return 1
        }
        if ! cp "$candidate" "$target"; then
            echo "[ERROR] Export apply failed; rolling back checkout" >&2
            rollback_export_targets "$backup_root" ||
                echo "[ERROR] Export rollback incomplete" >&2
            return 1
        fi
    done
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

claude_plugin_state_available() {
    [ -f "$1" ] || command -v claude >/dev/null 2>&1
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
    MARKETPLACE_REFRESH_TMPDIR=""
    [ "$failed" = false ]
}

render_pi_mcp_config() {
    local source_file="$1"
    local target_file="$2"

    local excluded
    excluded="$(excluded_agent_json mcp)" || return 1
    jq -S --slurpfile mcp "$MCP_SERVERS" --argjson excluded "$excluded" '
        (. // {})
        | .mcpServers = reduce ($mcp[0] | to_entries[]) as $entry (
            ((.mcpServers // {}) | with_entries(
                select(.key as $name | $excluded | index($name) | not)));
            .[$entry.key] as $live
            | .[$entry.key] = (
                (($live // {}) | del(.command, .args, .url, .type, .enabled, .disabled))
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
    ' < <(
        if [ -f "$source_file" ]; then
            cat "$source_file"
        else
            echo '{}'
        fi
    ) >"$target_file"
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

    jq -S --slurpfile mcp "$MCP_SERVERS" '
        ($mcp[0] | keys | map("mcp__" + . + "__*")) as $wanted
        | .permissions.allow = (
            (.permissions.allow // [])
            | map(select(
                (startswith("mcp__") and endswith("__*")) | not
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

    local excluded
    excluded="$(excluded_agent_json mcp)" || {
        rm -f "$tmp"
        return 1
    }
    jq -S --slurpfile mcp "$MCP_SERVERS" --argjson excluded "$excluded" '
        (. // {})
        | .mcpServers = reduce ($mcp[0] | to_entries[]) as $entry (
            ((.mcpServers // {}) | with_entries(
                select(.key as $name | $excluded | index($name) | not)));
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

cmd_push_mcp() {
    log_skipped_agent_elements mcp
    if runtime_active codex; then
        sync_codex_mcp_config
    fi
    if runtime_active claude; then
        sync_claude_mcp_config
        sync_claude_mcp_permissions
    fi
    if runtime_active pi; then
        sync_pi_mcp_config
    fi
}

render_claude_settings() {
    local target_file="$1"

    [ -f "$CLAUDE_TEMPLATE_FILE" ] || {
        echo "[ERROR] Template not found: $CLAUDE_TEMPLATE_FILE" >&2
        return 1
    }
    validate_plugin_manifest "$CLAUDE_MANIFEST" || return 1

    jq -S --slurpfile m "$CLAUDE_MANIFEST" --slurpfile mcp "$MCP_SERVERS" '
        ($mcp[0] // {} | keys | map("mcp__" + . + "__*")) as $mcp_permissions |
        .permissions.allow = ((.permissions.allow // []) as $allow |
            $allow + ($mcp_permissions - $allow)) |
        .enabledPlugins = ($m[0].plugins | to_entries |
            map(select(.value.claude != null) | {
                (.value.claude): true
            }) | add // {}) |
        .extraKnownMarketplaces = ($m[0].marketplaces // {} | to_entries |
            map({(.key): {"source": .value}}) | add // {})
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

ensure_live_skill_lock() {
    mkdir -p "$(dirname "$SKILL_LOCK_LIVE")"

    if [ -L "$SKILL_LOCK_LIVE" ]; then
        local target
        target=$(readlink "$SKILL_LOCK_LIVE")
        if [ "$target" = "$SKILL_LOCK_REPO" ]; then
            local backup_dir="${HOME}/.dotfiles-backup"
            mkdir -p "$backup_dir"
            local backup
            backup="${backup_dir}/.skill-lock.json.legacy.$(date +%Y%m%d%H%M%S)"
            cp -L "$SKILL_LOCK_LIVE" "$backup"
            rm "$SKILL_LOCK_LIVE"
            log_info "Removed legacy symlink, backup at $backup"
        fi
    fi

    [ -f "$SKILL_LOCK_REPO" ] || {
        echo "[ERROR] Repo skill-lock missing: $SKILL_LOCK_REPO" >&2
        return 1
    }

    local tmp
    tmp=$(mktemp)
    if [ -f "$SKILL_LOCK_LIVE" ]; then
        jq -s "$SKILL_LOCK_RUNTIME_FIELDS"'
          .[0] as $live | .[1] as $repo |
          {
            dismissed: $repo.dismissed,
            skills: ($repo.skills | with_entries(
              .key as $k |
              .value = (($live.skills[$k] // {} | runtime_fields) * .value)
            ))
          } + ($live | del(.skills, .dismissed))
        ' "$SKILL_LOCK_LIVE" "$SKILL_LOCK_REPO" >"$tmp" || {
            rm -f "$tmp"
            echo "[ERROR] Failed to merge live lock" >&2
            return 1
        }
    else
        cp "$SKILL_LOCK_REPO" "$tmp"
    fi

    if [ -f "$SKILL_LOCK_LIVE" ] && cmp -s "$tmp" "$SKILL_LOCK_LIVE"; then
        rm -f "$tmp"
    else
        mv "$tmp" "$SKILL_LOCK_LIVE"
        log_info "Wrote $SKILL_LOCK_LIVE from repo intent"
    fi
}

cleanup_staged_skills() {
    if [ -n "$STAGED_SKILLS_ROOT" ] && [ -d "$STAGED_SKILLS_ROOT" ]; then
        rm -rf "$STAGED_SKILLS_ROOT"
    fi
    STAGED_SKILLS_ROOT=""
    STAGED_SKILLS_HOME=""
    STAGED_SKILL_LOCK=""
}

set_staged_skill_runtime_name() {
    local skill_file="$1"
    local runtime_name="$2"
    local tmp="${skill_file}.tmp"

    if ! awk -v runtime_name="$runtime_name" '
        NR == 1 {
            if ($0 != "---") exit 1
            in_frontmatter = 1
        }
        in_frontmatter && NR > 1 && $0 == "---" {
            if (name_count != 1) exit 1
            in_frontmatter = 0
        }
        in_frontmatter && /^name:[[:space:]]*/ {
            name_count++
            print "name: " runtime_name
            next
        }
        { print }
        END {
            if (in_frontmatter || name_count != 1) exit 1
        }
    ' "$skill_file" >"$tmp"; then
        rm -f "$tmp"
        echo "[ERROR] Invalid skill frontmatter: $skill_file" >&2
        return 1
    fi
    mv "$tmp" "$skill_file"
}

merge_staged_skill_lock() {
    local staged_lock="$1"
    local target_lock="$2"

    jq -e -S --slurpfile staged "$staged_lock" "$SKILL_LOCK_RUNTIME_FIELDS"'
        ($staged[0].skills // {}) as $live
        | {
            dismissed: (.dismissed // {}),
            skills: (
                .skills
                | to_entries
                | map(
                    .key as $key
                    | .value as $repo
                    | ($repo.installName // $key) as $install_name
                    | (($repo.skillPath // "") | split("/") | .[-2]) as $path_name
                    | .value = (
                        ($live[$key] //
                         $live[$install_name] //
                         $live[$path_name] //
                         {} | runtime_fields) * $repo
                    )
                )
                | from_entries
            )
        }
    ' "$SKILL_LOCK_REPO" >"$target_lock"
}

# Upstream can hold two copies of one skill. The skills CLI records the
# path it resolved; fail when that path differs from the inventory.
check_staged_skill_paths() {
    local staged_lock="$1" mismatches

    mismatches=$(jq -r --slurpfile staged "$staged_lock" '
        ($staged[0].skills // {}) as $live
        | .skills | to_entries[]
        | .key as $key
        | .value as $repo
        | ($repo.installName // $key) as $install_name
        | (($repo.skillPath // "") | split("/") | .[-2]) as $path_name
        | ($live[$key] // $live[$install_name] // $live[$path_name] // {})
        | (.skillPath // "") as $resolved
        | select($resolved != "" and $resolved != ($repo.skillPath // ""))
        | "[ERROR] Skill \($key) resolved from \($resolved); " +
          "inventory expects \($repo.skillPath // "no path")"
    ' "$SKILL_LOCK_REPO") || {
        echo "[ERROR] Cannot compare staged skill paths: $staged_lock" >&2
        return 1
    }
    [ -z "$mismatches" ] && return 0
    printf '%s\n' "$mismatches" >&2
    return 1
}

# Print "<skill>\t<path>" for each ../../docs/<path> link in locked skills.
# Fail on a path that leaves the docs directory.
skill_doc_rows() (
    set -o pipefail
    local skills_root="$1" names="${2:-}" name skill_file
    if [ -z "$names" ]; then
        names="$(jq -r '.skills | keys[]' "$SKILL_LOCK_REPO")" || return 1
    fi
    case "$skills_root" in /*) ;; *) skills_root="./$skills_root" ;; esac
    set --
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        skill_file="${skills_root}/${name}/SKILL.md"
        [ -f "$skill_file" ] && set -- "$@" "$skill_file"
    done <<<"$names"
    [ "$#" -gt 0 ] || return 0
    awk '
        BEGIN { prefix = length("](../../docs/") }
        FNR == 1 {
            count = split(FILENAME, parts, "/")
            name = parts[count - 1]
        }
        {
            line = $0
            while (match(line, /\]\(\.\.\/\.\.\/docs\/[^)#[:space:]]+/)) {
                path = substr(line, RSTART + prefix, RLENGTH - prefix)
                line = substr(line, RSTART + RLENGTH)
                if (path ~ /^\// || ("/" path "/") ~ /\/(\.|\.\.)\//) {
                    print "[ERROR] Unsafe support doc path in " name ": docs/" path > "/dev/stderr"
                    failed = 1
                } else {
                    print name "\t" path
                }
            }
        }
        END { if (failed) exit 1 }
    ' "$@" | LC_ALL=C sort -u
)

# Resolve a support doc in the skill's upstream package, next to skills/.
skill_doc_url() {
    local name="$1" path="$2"

    jq -er --arg name "$name" --arg path "$path" '
        .skills[$name] as $skill |
        ($skill.sourceUrl // "") as $url |
        ($skill.skillPath // "" | split("/")) as $parts |
        select($url | test("^https://github\\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")) |
        select(($parts | length) >= 3) |
        ($url | sub("^https://github\\.com/"; "") | sub("\\.git$"; "")) as $repo |
        ($parts[0:-3] + ["docs"] + ($path | split("/")) |
            map(@uri) | join("/")) as $file |
        ($skill.ref // "HEAD" | @uri) as $ref |
        "https://api.github.com/repos/\($repo)/contents/\($file)?ref=\($ref)"
    ' "$SKILL_LOCK_REPO" 2>/dev/null || {
        echo "[ERROR] Cannot resolve support doc docs/${path} for ${name}: the source is not a GitHub skill path" >&2
        return 1
    }
}

# Download every support doc that a staged skill links.
stage_skill_docs() {
    local docs_root="${STAGED_SKILLS_ROOT}/docs"
    local rows="${STAGED_SKILLS_ROOT}/doc-rows"
    local sources="${STAGED_SKILLS_ROOT}/doc-sources"
    local name path url existing target status
    # The raw host can throttle while the contents API still serves the file.
    # GitHub asks clients to wait a minute or more after a secondary rate
    # limit, so the retry window must outlast its Retry-After delay.
    # curl 8.7 (macOS) reports HTTP/2 errors as exit 56 and then skips
    # --retry for HTTP 429; HTTP/1.1 keeps 429 retryable.
    local -a curl_args=(-fsS --http1.1 --retry 3 --retry-max-time 180
        --connect-timeout 10 --max-time 30
        -H 'Accept: application/vnd.github.raw+json')
    # URLs are built for api.github.com only; never follow token-bearing redirects.
    [ -z "${GITHUB_TOKEN:-}" ] ||
        curl_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")

    mkdir -p "$docs_root" || return 1
    : >"$sources"
    skill_doc_rows "${STAGED_SKILLS_HOME}/.agents/skills" >"$rows" || return 1
    while IFS=$'\t' read -r name path; do
        url="$(skill_doc_url "$name" "$path")" || return 1
        existing="$(awk -F '\t' -v path="$path" \
            '$1 == path { print $2; exit }' "$sources")"
        [ "$existing" != "$url" ] || continue
        # Packages may ship the same doc; a second source must match it.
        target="${docs_root}/${path}"
        [ -z "$existing" ] || target="${STAGED_SKILLS_ROOT}/doc-candidate"
        mkdir -p "$(dirname "${docs_root}/${path}")" || return 1
        status="$(operation_run "support doc docs/${path}" "download for ${name}" fetch --stdout -- \
            curl "${curl_args[@]}" -w '%{http_code}' -o "$target" "$url")" || {
            echo "[ERROR] Failed to download support doc docs/${path} for ${name}" >&2
            return 1
        }
        if [ "$status" != 200 ]; then
            echo "[ERROR] Support doc docs/${path} for ${name}: expected HTTP 200, got ${status}" >&2
            return 1
        fi
        if [ -n "$existing" ] && ! cmp -s "$target" "${docs_root}/${path}"; then
            echo "[ERROR] Support doc docs/${path} differs between ${existing} and ${url}" >&2
            return 1
        fi
        printf '%s\t%s\n' "$path" "$url" >>"$sources"
    done <"$rows"
}

# Report support docs that a runtime cannot reach from its skill links.
# A runtime resolves ../../docs lexically from its own skill directory.
# Return 1 for a missing doc and 2 for an unsafe link.
check_skill_docs() {
    local runtime root rows name path failed=false unsafe=false
    local names canonical_root agent_rows="" agent_scanned=false agent_unsafe=false
    local reuse_agent link_target

    names="$(jq -r '.skills | keys[]' "$SKILL_LOCK_REPO")" || return 2
    while IFS='|' read -r runtime root; do
        canonical_root="$root"
        if [ -L "$root" ]; then
            link_target="$(readlink "$root")"
            case "$link_target" in
            /*) canonical_root="$link_target" ;;
            *) canonical_root="$(dirname "$root")/$link_target" ;;
            esac
        fi
        reuse_agent=false
        if [ "$agent_scanned" = true ]; then
            if [ "$canonical_root" = "$AGENT_SKILLS_DIR" ]; then
                reuse_agent=true
            elif [ -d "$root" ]; then
                reuse_agent=true
                while IFS= read -r name; do
                    [ -n "$name" ] || continue
                    if [ -e "${root}/${name}/SKILL.md" ]; then
                        if [ ! -L "${root}/${name}" ] ||
                            [ "$(readlink "${root}/${name}")" != "${AGENT_SKILLS_DIR}/${name}" ]; then
                            reuse_agent=false
                            break
                        fi
                    elif [ -e "${AGENT_SKILLS_DIR}/${name}/SKILL.md" ]; then
                        reuse_agent=false
                        break
                    fi
                done <<<"$names"
            fi
        fi
        if [ "$reuse_agent" = true ]; then
            rows="$agent_rows"
            [ "$agent_unsafe" = false ] || unsafe=true
        else
            if rows="$(skill_doc_rows "$root" "$names")"; then
                if [ "$canonical_root" = "$AGENT_SKILLS_DIR" ]; then
                    agent_rows="$rows"
                    agent_scanned=true
                fi
            else
                unsafe=true
                if [ "$canonical_root" = "$AGENT_SKILLS_DIR" ]; then
                    agent_rows="$rows"
                    agent_scanned=true
                    agent_unsafe=true
                fi
            fi
        fi
        while IFS=$'\t' read -r name path; do
            [ -n "$path" ] || continue
            [ -f "${root%/*}/docs/${path}" ] && continue
            echo "[ERROR] ${runtime} missing support doc: ${name} -> docs/${path}" >&2
            failed=true
        done <<<"$rows"
    done < <(skill_runtime_rows)
    [ "$unsafe" = false ] || return 2
    [ "$failed" = false ]
}

# The skills CLI and support doc downloads call the GitHub API. Without a
# token they share the anonymous limit of 60 requests per hour, which one
# skill sync exhausts. Reuse the GitHub CLI login when no token is set.
ensure_github_token() {
    [ -z "${GITHUB_TOKEN:-}" ] || return 0
    if [ -n "${GH_TOKEN:-}" ]; then
        export GITHUB_TOKEN="$GH_TOKEN"
        return 0
    fi
    command -v gh >/dev/null 2>&1 || return 0
    local token
    token="$(gh auth token --hostname github.com 2>/dev/null)" || return 0
    [ -z "$token" ] || export GITHUB_TOKEN="$token"
}

# Build a PATH without mise shims and with the real Node bin dir first, so
# child processes running under a disposable HOME never trigger mise shims.
stage_skill_path() {
    local shims_dir="${HOME}/.local/share/mise/shims"
    local node_bin="" node_dir="" entry clean_path="" old_ifs="$IFS"

    node_bin="$(command -v node 2>/dev/null || true)"
    case "$node_bin" in
    "" | "${shims_dir}/"*)
        if command -v mise >/dev/null 2>&1; then
            node_bin="$(mise which node 2>/dev/null || true)"
        elif [ -x "${HOME}/.local/bin/mise" ]; then
            node_bin="$("${HOME}/.local/bin/mise" which node 2>/dev/null || true)"
        fi
        ;;
    esac
    if [ -n "$node_bin" ] && [ -x "$node_bin" ]; then
        node_dir="$(dirname "$node_bin")"
    fi

    IFS=':'
    for entry in $PATH; do
        [ -n "$entry" ] || continue
        [ "$entry" != "$shims_dir" ] || continue
        clean_path="${clean_path:+${clean_path}:}${entry}"
    done
    IFS="$old_ifs"

    if [ -n "$node_dir" ]; then
        printf '%s:%s\n' "$node_dir" "$clean_path"
    else
        printf '%s\n' "$clean_path"
    fi
}

# Install one source group into its own HOME and skills CLI lock, so groups
# can run in parallel without sharing state.
stage_skill_group() {
    local group_dir="$1" skills_cli="$2" stage_path="$3"
    local meta tag f1 f2 f3 source="" install_source="" names=""
    local group_skills missing unreadable="" name runtime_name skill_file
    local problems actual_skills=""
    local -a command_args=(add -g)
    local -a expected_names=() item_pairs=()

    meta="$(jq -r '
        "META\t" + .[0].source + "\t" + .[0].installSource + "\t" + (map(.name) | join(", ")),
        (.[] | "ITEM\t" + .name + "\t" + .installName + "\t" + .runtimeName)
    ' "${group_dir}/group.json")" || return 1
    while IFS=$'\t' read -r tag f1 f2 f3; do
        case "$tag" in
        META)
            source="$f1"
            install_source="$f2"
            names="$f3"
            command_args+=("$install_source" --skill)
            ;;
        ITEM)
            command_args+=("$f2")
            expected_names+=("$f1")
            item_pairs+=("${f1}"$'\t'"${f3}")
            ;;
        esac
    done <<<"$meta"
    [ "${DOTFILES_VERBOSE:-0}" != 1 ] ||
        log_info "Staging current skills: $names (from $install_source)"
    command_args+=(--agent codex -y --full-depth)
    # Staging uses a disposable HOME; a stopped clone leaves runtimes intact.
    # The CLI moves its lock to XDG_STATE_HOME when set; keep it in HOME.
    operation_run "skills from $source" "stage $names" fetch -- \
        env -u XDG_STATE_HOME HOME="${group_dir}/home" \
        PATH="$stage_path" \
        SKILL_LOCK_LIVE="${group_dir}/home/.agents/.skill-lock.json" \
        "$skills_cli" "${command_args[@]}" || {
        echo "[ERROR] Failed to stage current skills: $names (from $source)" >&2
        return 1
    }

    group_skills="${group_dir}/home/.agents/skills"
    mkdir -p "$group_skills" || return 1
    if [ "${#expected_names[@]}" -gt 0 ]; then
        printf '%s\n' "${expected_names[@]}" |
            sort -u >"${group_dir}/expected-skills" || return 1
    else
        : >"${group_dir}/expected-skills"
    fi
    write_live_skill_names "$group_skills" "${group_dir}/actual-skills" ||
        return 1
    actual_skills=$'\n'"$(<"${group_dir}/actual-skills")"$'\n'

    missing="$(comm -23 "${group_dir}/expected-skills" \
        "${group_dir}/actual-skills")"
    local pair
    for pair in ${item_pairs[@]+"${item_pairs[@]}"}; do
        name="${pair%%$'\t'*}"
        runtime_name="${pair#*$'\t'}"
        [ -n "$name" ] || continue
        case "$actual_skills" in
        *$'\n'"${name}"$'\n'*) ;;
        *) continue ;;
        esac
        skill_file="${group_skills}/${name}/SKILL.md"
        if [ ! -r "$skill_file" ]; then
            unreadable="${unreadable}${unreadable:+$'\n'}${name}"
            continue
        fi
        if [ -n "$runtime_name" ]; then
            set_staged_skill_runtime_name "$skill_file" "$runtime_name" ||
                return 1
        fi
    done

    if [ -n "$missing" ] || [ -n "$unreadable" ]; then
        problems="$(printf '%s\n%s\n' "$missing" "$unreadable" |
            awk 'NF && !seen[$0]++')"
        echo "[ERROR] Staged skills missing from ${install_source}:" >&2
        printf '%s\n' "$problems" | sed 's/^/  - /' >&2
        echo "  cause: skills CLI exited 0 without installing them" \
            "(removed or renamed upstream, or installName mismatch)" >&2
        echo "  next: verify upstream or remove stale local skills, then retry" >&2
        echo "  log: $(operation_log_path)" >&2
        return 1
    fi
    if ! cmp -s "${group_dir}/expected-skills" \
        "${group_dir}/actual-skills"; then
        echo "[ERROR] Staged skill inventory differs from repository lock (${install_source})" >&2
        diff -u "${group_dir}/expected-skills" \
            "${group_dir}/actual-skills" >&2 || true
        return 1
    fi
}

stage_locked_skills() {
    cleanup_staged_skills
    ensure_github_token
    [ -f "$SKILL_LOCK_REPO" ] || {
        echo "[ERROR] Repo skill-lock missing: $SKILL_LOCK_REPO" >&2
        return 1
    }

    STAGED_SKILLS_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-skills.XXXXXX")" || {
        echo "[ERROR] Failed to create skill staging directory" >&2
        return 1
    }
    STAGED_SKILLS_HOME="${STAGED_SKILLS_ROOT}/home"
    STAGED_SKILL_LOCK="${STAGED_SKILLS_HOME}/.agents/.skill-lock.json"
    mkdir -p "${STAGED_SKILLS_HOME}/.agents/skills" || {
        echo "[ERROR] Failed to create staged skills directory" >&2
        cleanup_staged_skills
        return 1
    }

    local groups group name
    local skills_cli resolved_skills_cli stage_path
    local groups_root="${STAGED_SKILLS_ROOT}/groups" group_count=0
    local group_dir group_skills lane pid lane_pids="" lane_status index claim
    local duplicates
    local failed=false
    groups=$(jq -c '
        def install_source:
            (.source // "") as $source
            | (.sourceUrl // "") as $source_url
            | (.ref // "") as $ref
            | (.skillPath // "") as $skill_path
            | if .sourceType == "github" and
                 ($source_url | startswith("https://github.com/")) and
                 ($ref | length) > 0 and
                 ($skill_path | contains("/skills/"))
              then
                ($skill_path | split("/skills/")[0]) as $package_path
                | ($source_url | sub("\\.git$"; "")) +
                  "/tree/" + $ref + "/" + $package_path
              else
                $source
              end;
        [
            .skills | to_entries[] |
            {
                name: .key,
                source: .value.source,
                sourceUrl: (.value.sourceUrl // ""),
                installSource: (.value | install_source),
                installName: (.value.installName // .key),
                runtimeName: (.value.runtimeName // "")
            }
        ]
        | group_by([.installSource, .sourceUrl])[]
    ' "$SKILL_LOCK_REPO") || {
        cleanup_staged_skills
        echo "[ERROR] Invalid repository skill lock: $SKILL_LOCK_REPO" >&2
        return 1
    }

    if [ -n "$groups" ]; then
        skills_cli=$(command -v "$SKILLS_CLI") || {
            cleanup_staged_skills
            echo "[ERROR] Skills CLI not found: $SKILLS_CLI" >&2
            return 1
        }
        case "$skills_cli" in
        "${HOME}/.local/share/mise/shims/"*)
            resolved_skills_cli=$(mise which "$SKILLS_CLI" 2>/dev/null) || {
                cleanup_staged_skills
                echo "[ERROR] Skills CLI shim has no active tool: $SKILLS_CLI" >&2
                return 1
            }
            skills_cli="$resolved_skills_cli"
            ;;
        esac
        stage_path="$(stage_skill_path)"
    fi

    while IFS= read -r group; do
        [ -n "$group" ] || continue
        group_count=$((group_count + 1))
        { mkdir -p "${groups_root}/${group_count}" &&
            printf '%s\n' "$group" >"${groups_root}/${group_count}/group.json"; } || {
            echo "[ERROR] Failed to record skill source group ${group_count}" >&2
            cleanup_staged_skills
            return 1
        }
    done <<<"$groups"

    # Four lanes claim groups by creating a claim file with noclobber, which
    # Bash opens with O_EXCL: exactly one lane wins. Do not claim with mkdir:
    # uutils mkdir 0.10 (Ubuntu 26.04) succeeds when the directory exists.
    # A failed lane stops the others before their next group; all lanes
    # finish before anything is read.
    for lane in 1 2 3 4; do
        [ "$lane" -le "$group_count" ] || break
        (
            index=1
            while [ "$index" -le "$group_count" ]; do
                [ ! -e "${groups_root}/failed" ] || exit 1
                claim="${groups_root}/${index}/claimed"
                if (set -C && : >"$claim") 2>/dev/null; then
                    stage_skill_group "${groups_root}/${index}" "$skills_cli" \
                        "$stage_path" || {
                        : >"${groups_root}/failed"
                        exit 1
                    }
                fi
                index=$((index + 1))
            done
        ) >"${groups_root}/lane.${lane}.out" 2>&1 &
        lane_pids="${lane_pids} $!"
    done
    for pid in $lane_pids; do
        lane_status=0
        wait "$pid" || lane_status=$?
        if [ "$lane_status" -ne 0 ]; then
            failed=true
        fi
    done
    local seen_errors="${groups_root}/seen-errors" error_lines error_sig skipped_dups=0
    : >"$seen_errors"
    for lane in 1 2 3 4; do
        [ -f "${groups_root}/lane.${lane}.out" ] || continue
        [ -s "${groups_root}/lane.${lane}.out" ] || continue
        error_lines="$(grep -E '^    \| ' "${groups_root}/lane.${lane}.out" || true)"
        error_sig=""
        [ -z "$error_lines" ] || error_sig="$(printf '%s\n' "$error_lines" | cksum)"
        if [ -n "$error_sig" ] && grep -Fqx -- "$error_sig" "$seen_errors"; then
            skipped_dups=$((skipped_dups + 1))
            continue
        fi
        [ -z "$error_sig" ] || printf '%s\n' "$error_sig" >>"$seen_errors"
        cat "${groups_root}/lane.${lane}.out" >&2
    done
    if [ "$skipped_dups" -gt 0 ]; then
        echo "[INFO] Suppressed ${skipped_dups} duplicate skill staging failure(s) with identical tool output" >&2
    fi
    if [ "$failed" = true ] && [ ! -e "${groups_root}/failed" ]; then
        echo "[ERROR] Skill staging lane exited unexpectedly" >&2
    fi

    : >"${STAGED_SKILLS_ROOT}/group-locks"
    index=1
    while [ "$failed" = false ] && [ "$index" -le "$group_count" ]; do
        group_dir="${groups_root}/${index}"
        group_skills="${group_dir}/home/.agents/skills"
        while IFS= read -r name; do
            mv "${group_skills}/${name}" \
                "${STAGED_SKILLS_HOME}/.agents/skills/${name}" || {
                failed=true
                break
            }
        done <"${group_dir}/expected-skills"
        if [ -f "${group_dir}/home/.agents/.skill-lock.json" ]; then
            cat "${group_dir}/home/.agents/.skill-lock.json" \
                >>"${STAGED_SKILLS_ROOT}/group-locks" || failed=true
        fi
        index=$((index + 1))
    done

    if [ "$failed" = false ]; then
        duplicates="$(jq -rs '
            [.[].skills // {} | keys[]] | group_by(.)
            | map(select(length > 1) | .[0]) | join(", ")
        ' "${STAGED_SKILLS_ROOT}/group-locks")" || failed=true
    fi
    if [ "$failed" = false ] && [ -n "$duplicates" ]; then
        echo "[ERROR] Skill lock entries staged by more than one source: $duplicates" >&2
        failed=true
    fi
    if [ "$failed" = false ]; then
        jq -s '{skills: (map(.skills // {}) | add // {})}' \
            "${STAGED_SKILLS_ROOT}/group-locks" >"$STAGED_SKILL_LOCK" || {
            echo "[ERROR] Failed to merge staged skill locks" >&2
            failed=true
        }
    fi
    if [ "$failed" = true ]; then
        echo "[ERROR] Skill staging failed" >&2
        cleanup_staged_skills
        return 1
    fi

    local expected_inventory="${STAGED_SKILLS_ROOT}/expected-skills"
    local actual_inventory="${STAGED_SKILLS_ROOT}/actual-skills"
    jq -r '.skills | keys[]' "$SKILL_LOCK_REPO" |
        sort -u >"$expected_inventory" || {
        cleanup_staged_skills
        return 1
    }
    write_live_skill_names "${STAGED_SKILLS_HOME}/.agents/skills" \
        "$actual_inventory" || {
        cleanup_staged_skills
        return 1
    }
    if ! cmp -s "$expected_inventory" "$actual_inventory"; then
        echo "[ERROR] Staged skill inventory differs from repository lock" >&2
        diff -u "$expected_inventory" "$actual_inventory" >&2 || true
        cleanup_staged_skills
        return 1
    fi

    check_staged_skill_paths "$STAGED_SKILL_LOCK" || {
        cleanup_staged_skills
        return 1
    }

    stage_skill_docs || {
        cleanup_staged_skills
        return 1
    }

    local merged_lock="${STAGED_SKILLS_ROOT}/skill-lock.json"
    merge_staged_skill_lock "$STAGED_SKILL_LOCK" "$merged_lock" || {
        cleanup_staged_skills
        echo "[ERROR] Failed to normalize staged skill lock" >&2
        return 1
    }
    mv "$merged_lock" "$STAGED_SKILL_LOCK" || {
        cleanup_staged_skills
        return 1
    }
}

cmd_skills_preflight() {
    stage_locked_skills || return 1
    cleanup_staged_skills
    log_info "All repository skills resolve from current upstream"
}

prepare_skill_runtime_candidates() {
    local candidates_root="$1"
    local canonical_candidate="${candidates_root}/codex"
    mkdir -p "$canonical_candidate" || return 1
    if [ -d "${STAGED_SKILLS_HOME}/.agents/skills" ]; then
        cp -a "${STAGED_SKILLS_HOME}/.agents/skills/." \
            "$canonical_candidate/" || return 1
    fi

    cp -a "${STAGED_SKILLS_ROOT}/docs" "${candidates_root}/docs" || return 1
    ln -s "$AGENT_DOCS_DIR" "${candidates_root}/docs-claude" || return 1
    ln -s "$AGENT_DOCS_DIR" "${candidates_root}/docs-pi" || return 1

    local claude_candidate skill_path skill_name
    # A directory link follows external removals without leaving stale Pi entries.
    ln -s "$AGENT_SKILLS_DIR" "${candidates_root}/pi" || return 1
    # Claude keeps one symlink per skill. Pi keeps the directory link above.
    claude_candidate="${candidates_root}/claude"
    mkdir -p "$claude_candidate" || return 1
    for skill_path in "$canonical_candidate"/*; do
        [ -e "$skill_path" ] || [ -L "$skill_path" ] || continue
        skill_name="$(basename "$skill_path")"
        ln -s "${AGENT_SKILLS_DIR}/${skill_name}" \
            "${claude_candidate}/${skill_name}" || return 1
    done
}

prepare_staged_live_lock() {
    local target_lock="$1"
    if [ -f "$SKILL_LOCK_LIVE" ]; then
        jq -e -S -s "$SKILL_LOCK_RUNTIME_FIELDS"'
            .[0] as $old | .[1] as $staged |
            $staged
            | .skills |= with_entries(
                .key as $key |
                ($old.skills[$key] // null) as $previous |
                ($previous // {} | runtime_fields) as $runtime |
                .value = (
                    if $previous != null and
                       $previous.skillFolderHash == .value.skillFolderHash
                    then
                        $runtime * (
                            .value |
                            del(.installedAt, .updatedAt, .pluginName)
                        )
                    else
                        $runtime * .value
                    end
                )
            )
            | . + ($old | del(.skills, .dismissed))
        ' "$SKILL_LOCK_LIVE" "$STAGED_SKILL_LOCK" >"$target_lock"
    else
        cp "$STAGED_SKILL_LOCK" "$target_lock"
    fi
}

pi_skills_link_current() {
    [ -L "$PI_SKILLS_DIR" ] && [ "$(readlink "$PI_SKILLS_DIR")" = "$AGENT_SKILLS_DIR" ]
}

# Succeed when each target of skill_apply_rows already matches its
# candidate. The applied lock only records a result, so it never differs.
staged_skills_match_live() {
    local candidates_root="$1" label candidate target
    while IFS='|' read -r label candidate target; do
        case "$label" in
        codex | claude)
            [ -d "$target" ] &&
                diff -qr "$candidate" "$target" >/dev/null 2>&1
            ;;
        docs)
            [ -d "$target" ] && [ ! -L "$target" ] &&
                diff -qr "$candidate" "$target" >/dev/null 2>&1
            ;;
        pi | docs-claude | docs-pi)
            [ -L "$target" ] &&
                [ "$(readlink "$target")" = "$(readlink "$candidate")" ]
            ;;
        skill-lock)
            [ -f "$target" ] && cmp -s "$candidate" "$target"
            ;;
        esac || return 1
    done < <(skill_apply_rows "$candidates_root")
}

apply_staged_skills() {
    [ -n "$STAGED_SKILLS_ROOT" ] && [ -d "$STAGED_SKILLS_ROOT" ] || {
        echo "[ERROR] No staged skills available to apply" >&2
        return 1
    }

    local candidates_root="${STAGED_SKILLS_ROOT}/candidates"
    prepare_skill_runtime_candidates "$candidates_root" || return 1
    prepare_staged_live_lock "${STAGED_SKILLS_ROOT}/live-lock.json" || {
        echo "[ERROR] Failed to prepare staged live skill lock" >&2
        return 1
    }
    normalize_skill_lock "$STAGED_SKILL_LOCK" \
        >"${STAGED_SKILLS_ROOT}/applied-lock.json" || return 1
    if staged_skills_match_live "$candidates_root"; then
        local applied_tmp
        if ! cmp -s "${STAGED_SKILLS_ROOT}/applied-lock.json" "$APPLIED_SKILL_LOCK"; then
            [ ! -d "$APPLIED_SKILL_LOCK" ] || return 1
            applied_tmp="$(mktemp "${APPLIED_SKILL_LOCK}.XXXXXX")" || return 1
            if ! cp "${STAGED_SKILLS_ROOT}/applied-lock.json" "$applied_tmp" ||
                ! mv "$applied_tmp" "$APPLIED_SKILL_LOCK"; then
                rm -f "$applied_tmp"
                return 1
            fi
        fi
        log_info "Runtime skills already match current upstream"
        return 0
    fi

    # Record concrete added, updated, or removed skills before swapping live state.
    local -a changed_skills=()
    if [ -n "${DOTFILES_OPERATION_CHANGES:-}" ]; then
        local staged_codex="${candidates_root}/codex" skill_dir skill_name
        if [ -d "$staged_codex" ]; then
            for skill_dir in "$staged_codex"/*; do
                [ -e "$skill_dir" ] || continue
                skill_name="$(basename "$skill_dir")"
                if [ ! -e "${AGENT_SKILLS_DIR}/${skill_name}" ] ||
                    ! diff -qr "$skill_dir" "${AGENT_SKILLS_DIR}/${skill_name}" >/dev/null 2>&1; then
                    changed_skills+=("$skill_name")
                fi
            done
        fi
        if [ -d "$AGENT_SKILLS_DIR" ]; then
            for skill_dir in "$AGENT_SKILLS_DIR"/*; do
                [ -e "$skill_dir" ] || continue
                skill_name="$(basename "$skill_dir")"
                if [ ! -e "${staged_codex}/${skill_name}" ]; then
                    changed_skills+=("${skill_name} (removed)")
                fi
            done
        fi
    fi

    local backup_root
    mkdir -p "${HOME}/.dotfiles-backup" || return 1
    backup_root="$(mktemp -d "${HOME}/.dotfiles-backup/skill-sync.XXXXXX")" || {
        echo "[ERROR] Failed to create skill backup directory" >&2
        return 1
    }

    local -a labels=() targets=() candidates=()
    local label source_candidate target prepared
    while IFS='|' read -r label source_candidate target; do
        prepared="${backup_root}/next-${label}"
        cp -a "$source_candidate" "$prepared" || {
            echo "[ERROR] Failed to prepare atomic skill replacement" >&2
            rm -rf "$backup_root"
            return 1
        }
        labels+=("$label")
        targets+=("$target")
        candidates+=("$prepared")
    done < <(skill_apply_rows "$candidates_root")

    SKILL_TX_TARGETS=()
    SKILL_TX_BACKUPS=()
    SKILL_TX_HAD_ORIGINAL=()
    local index candidate backup had_original

    for index in "${!targets[@]}"; do
        target="${targets[$index]}"
        candidate="${candidates[$index]}"
        backup="${backup_root}/${labels[$index]}"
        had_original=false
        mkdir -p "$(dirname "$target")" || {
            rollback_skill_transaction
            return 1
        }
        if [ -e "$target" ] || [ -L "$target" ]; then
            mv "$target" "$backup" || {
                echo "[ERROR] Failed to back up skill target: $target" >&2
                rollback_skill_transaction
                return 1
            }
            had_original=true
        fi
        SKILL_TX_TARGETS+=("$target")
        SKILL_TX_BACKUPS+=("$backup")
        SKILL_TX_HAD_ORIGINAL+=("$had_original")
        if ! mv "$candidate" "$target"; then
            echo "[ERROR] Failed to apply staged skill target: $target" >&2
            rollback_skill_transaction || {
                echo "[ERROR] Skill rollback incomplete; backup retained at $backup_root" >&2
            }
            return 1
        fi
    done

    local changed_skill
    for changed_skill in ${changed_skills[@]+"${changed_skills[@]}"}; do
        operation_record_change skills "$changed_skill"
    done
    log_info "Applied current skills; previous state backed up at $backup_root"
}

rollback_skill_transaction() {
    local count="${#SKILL_TX_TARGETS[@]}"
    local index target backup had_original failed=false

    for ((index = count - 1; index >= 0; index--)); do
        target="${SKILL_TX_TARGETS[$index]}"
        backup="${SKILL_TX_BACKUPS[$index]}"
        had_original="${SKILL_TX_HAD_ORIGINAL[$index]}"
        rm -rf "$target" || failed=true
        if [ "$had_original" = true ]; then
            mv "$backup" "$target" || {
                echo "[ERROR] Failed to roll back skill target: $target" >&2
                failed=true
            }
        fi
    done
    [ "$failed" = false ]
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

cmd_plugin_provider_preflight() {
    validate_plugin_manifest "$PLUGIN_MANIFEST" || return 1
    ! runtime_active claude || check_claude_plugin_providers || return 1
    if runtime_active codex; then
        read_codex_plugin_state >/dev/null || return 1
        read_codex_marketplace_state >/dev/null || return 1
    fi
    log_info "Plugin provider ownership preflight passed"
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
    jq -S --slurpfile state <(printf '%s\n' "$state") '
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

cmd_lock_skills_export() {
    [ -f "$SKILL_LOCK_LIVE" ] || {
        log_info "No live skill-lock to export from"
        return 0
    }

    local tmp
    tmp=$(mktemp)
    jq -S '{
        skills: (.skills | map_values(del(.skillFolderHash, .installedAt, .updatedAt, .pluginName))),
        dismissed: .dismissed
    }' "$SKILL_LOCK_LIVE" >"$tmp" || {
        rm -f "$tmp"
        echo "[ERROR] skills export failed" >&2
        return 1
    }

    if [ -f "$SKILL_LOCK_REPO" ] && cmp -s "$tmp" "$SKILL_LOCK_REPO"; then
        rm -f "$tmp"
        log_info "Repo skill-lock already in sync"
    else
        mv "$tmp" "$SKILL_LOCK_REPO"
        log_info "Updated $SKILL_LOCK_REPO from live lock"
    fi
}

resolve_skill_source_ref() {
    local source_url="$1" ref="$2" result revision
    result="$(operation_run "skill source $source_url" "resolve $ref" \
        query --stdout -- git ls-remote "$source_url" "$ref")" || {
        echo "[ERROR] Could not resolve skill source: $source_url $ref" >&2
        return 1
    }
    revision="$(awk 'NR == 1 { print $1 }' <<<"$result")"
    if [ -z "$revision" ]; then
        echo "[ERROR] Skill source ref not found: $source_url $ref" >&2
        return 1
    fi
    printf '%s\t%s\t%s\n' "$source_url" "$ref" "$revision"
}

resolve_skill_source_refs() (
    jq -e '
        .skills | all(.[];
            .sourceType == "github" and
            (.sourceUrl | type == "string" and
                startswith("https://github.com/")) and
            ((.ref // "HEAD") | type == "string" and length > 0)
        )
    ' "$SKILL_LOCK_REPO" >/dev/null || {
        echo "[ERROR] Skill update requires resolvable GitHub sources" >&2
        return 1
    }

    local rows root source_url ref output lock_hash pid _slot failed
    local -a pids
    rows="$(jq -r '
        [.skills[] | {
            sourceUrl,
            ref: (.ref // "HEAD")
        }] | unique_by([.sourceUrl, .ref])[] |
        [.sourceUrl, .ref] | @tsv
    ' "$SKILL_LOCK_REPO")" || return 1
    root="$(mktemp -d)" || return 1
    trap 'rm -rf "$root"' EXIT
    set --
    while :; do
        pids=()
        for _slot in 1 2 3 4; do
            IFS=$'\t' read -r source_url ref || break
            [ -n "$source_url" ] || break
            output="$root/$#"
            resolve_skill_source_ref "$source_url" "$ref" \
                >"$output" 2>"${output}.err" &
            pids+=("$!")
            set -- "$@" "$output"
        done
        [ "${#pids[@]}" -gt 0 ] || break
        failed=false
        for pid in "${pids[@]}"; do
            wait "$pid" || failed=true
        done
        if [ "$failed" = true ]; then
            echo "[ERROR] Skill source ref resolution failed" >&2
            for ref_err in "$root"/*.err; do
                [ -f "$ref_err" ] || continue
                cat "$ref_err" >&2
            done
            return 1
        fi
    done <<<"$rows"

    lock_hash="$(git hash-object "$SKILL_LOCK_REPO")" || return 1
    jq -Rn --arg lock "$lock_hash" '
        {
            lock: $lock,
            sources: ([inputs | split("\t") |
                {key: (.[0] + "#" + .[1]), value: .[2]}] | from_entries)
        }
    ' "$@" </dev/null
)

cmd_skills_update() {
    [ "$#" -eq 0 ] || {
        echo "[ERROR] skills-update takes no arguments" >&2
        return 1
    }
    local current_refs cache_tmp
    current_refs="$(mktemp)" || return 1
    if ! resolve_skill_source_refs >"$current_refs"; then
        rm -f "$current_refs"
        return 1
    fi
    if [ -f "$SKILL_SOURCE_REFS" ] &&
        cmp -s "$current_refs" "$SKILL_SOURCE_REFS" &&
        cmd_skills_check >/dev/null 2>&1; then
        rm -f "$current_refs"
        # cmd_push_skills logs the skipped skills on the other path.
        log_skipped_agent_elements skill
        log_info "Global skills already match current upstream"
        return 0
    fi

    log_info "Updating global skills shared by Codex, Claude, and Pi..."
    if ! cmd_push_skills; then
        rm -f "$current_refs"
        return 1
    fi
    mkdir -p "$(dirname "$SKILL_SOURCE_REFS")" || {
        rm -f "$current_refs"
        return 1
    }
    cache_tmp="${SKILL_SOURCE_REFS}.tmp"
    cp "$current_refs" "$cache_tmp" && mv "$cache_tmp" "$SKILL_SOURCE_REFS"
    local status=$?
    rm -f "$current_refs" "$cache_tmp"
    return "$status"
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

verify_removed_upstream_skills() {
    local missing="$1" root missing_file groups group source_url ref checkout
    local inventory skill_file name install_name still_available=""
    root="$(mktemp -d)" || return 1
    missing_file="${root}/missing"
    printf '%s\n' "$missing" >"$missing_file"
    groups="$(jq -c --rawfile missing "$missing_file" '
        ($missing | split("\n") | map(select(length > 0))) as $missing |
        [.skills | to_entries[] | select(.key as $key |
            $missing | index($key)) | {
                name: .key,
                installName: (.value.installName // .key),
                sourceUrl: .value.sourceUrl,
                ref: (.value.ref // "HEAD")
            }] | group_by([.sourceUrl, .ref])[]
    ' "$SKILL_LOCK_REPO")" || { rm -rf "$root"; return 1; }
    local index=0
    while IFS= read -r group; do
        [ -n "$group" ] || continue
        source_url="$(jq -r '.[0].sourceUrl' <<<"$group")"
        ref="$(jq -r '.[0].ref' <<<"$group")"
        checkout="${root}/source-${index}"
        index=$((index + 1))
        if [ "$ref" = HEAD ]; then
            set -- git clone --quiet --depth 1 "$source_url" "$checkout"
        else
            set -- git clone --quiet --depth 1 --branch "$ref" \
                "$source_url" "$checkout"
        fi
        operation_run "skill source $source_url" "clone $ref" fetch -- "$@" || {
            rm -rf "$root"
            echo "[ERROR] Could not inspect upstream skills: $source_url $ref" >&2
            return 1
        }
        inventory="${checkout}.names"
        while IFS= read -r skill_file; do
            awk '
                NR == 1 && $0 == "---" { frontmatter = 1; next }
                frontmatter && $0 == "---" { exit }
                frontmatter && /^name:[[:space:]]*/ {
                    sub(/^name:[[:space:]]*/, "")
                    gsub(/^["'\'' ]+|["'\'' ]+$/, "")
                    print
                    exit
                }
            ' "$skill_file"
        done < <(find "$checkout" -type f -name SKILL.md -print) |
            sort -u >"$inventory"
        while IFS=$'\t' read -r name install_name; do
            if grep -qxF "$install_name" "$inventory"; then
                still_available="${still_available}${still_available:+$'\n'}${name}"
            else
                log_info "Accepting upstream-removed or renamed skill: $name"
            fi
        done < <(jq -r '.[] | [.name, .installName] | @tsv' <<<"$group")
    done <<<"$groups"
    rm -rf "$root"
    if [ -n "$still_available" ]; then
        echo "[ERROR] Removed or renamed managed skills still available upstream:" >&2
        printf '%s\n' "$still_available" | sed 's/^/  - /' >&2
        return 1
    fi
}

validate_skill_export_continuity() {
    local candidate_lock="$1"
    local repo_names candidate_names missing changed
    repo_names="$(mktemp)"
    candidate_names="$(mktemp)"
    jq -r '.skills | keys[]' "$SKILL_LOCK_REPO" | sort -u >"$repo_names"
    jq -r '.skills | keys[]' "$candidate_lock" | sort -u >"$candidate_names"
    missing="$(comm -23 "$repo_names" "$candidate_names")"
    rm -f "$repo_names" "$candidate_names"
    if [ -n "$missing" ] && ! verify_removed_upstream_skills "$missing"; then
        return 1
    fi

    changed="$(jq -r --slurpfile live "$candidate_lock" '
        .skills | to_entries[] |
        select($live[0].skills[.key] != null) |
        select(
            (.value | {source, sourceType, sourceUrl}) !=
            ($live[0].skills[.key] | {source, sourceType, sourceUrl})
        ) | .key
    ' "$SKILL_LOCK_REPO")"
    if [ -n "$changed" ]; then
        echo "[ERROR] Existing managed skill source changed:" >&2
        printf '%s\n' "$changed" | sed 's/^/  - /' >&2
        return 1
    fi
}

preflight_skill_candidate() {
    local candidate_lock="$1" delta_lock delta_count status=0
    delta_lock="$(mktemp)" || return 1
    if [ -f "$SKILL_LOCK_REPO" ]; then
        jq -S --slurpfile base "$SKILL_LOCK_REPO" '
            ($base[0].skills // {}) as $old |
            {
                dismissed: (.dismissed // {}),
                skills: (
                    .skills | to_entries |
                    map(select($old[.key] != .value)) |
                    from_entries
                )
            }
        ' "$candidate_lock" >"$delta_lock" || {
            rm -f "$delta_lock"
            return 1
        }
    else
        cp "$candidate_lock" "$delta_lock" || {
            rm -f "$delta_lock"
            return 1
        }
    fi
    delta_count="$(jq '.skills | length' "$delta_lock")" || {
        rm -f "$delta_lock"
        return 1
    }
    if [ "$delta_count" -eq 0 ]; then
        rm -f "$delta_lock"
        log_info "No added or changed skills to preflight"
        return 0
    fi
    local SKILL_LOCK_REPO="$delta_lock"
    stage_locked_skills || status=$?
    cleanup_staged_skills
    rm -f "$delta_lock"
    return "$status"
}

report_non_portable_skills() {
    local non_portable_file="$1"
    [ -s "$non_portable_file" ] || return 0
    echo "[ERROR] Live skills with non-portable sources cannot be exported:" >&2
    sed 's/^/  - /' "$non_portable_file" >&2
    echo "Publish each skill to GitHub and reinstall it with" \
        "'${SKILLS_CLI} add', or remove it from ${AGENT_SKILLS_DIR}." >&2
    return 1
}

build_skill_export_candidate() {
    local candidate_lock="$1" unmanaged applied non_portable tmp retired status=0
    unmanaged="$(mktemp)" || return 1
    build_live_skill_inventory "$candidate_lock" "$unmanaged" &&
        report_unmanaged_skills "$unmanaged" || status=$?
    rm -f "$unmanaged"
    [ "$status" -eq 0 ] || return 1

    # Skip managed skills already retired in the repository lock but still
    # present locally until sync removes them.
    applied="$(mktemp)" || return 1
    read_applied_skill_lock >"$applied" 2>/dev/null ||
        printf '{"skills":{}}\n' >"$applied"
    retired="$(jq -r --slurpfile repo "$SKILL_LOCK_REPO" \
        --slurpfile old "$applied" '
        def applied_origin: if . == null then null
            else {source, sourceType, sourceUrl, skillPath, ref} end;
        .skills | to_entries[] |
        select($repo[0].skills[.key] == null) |
        select(($old[0].skills[.key] | applied_origin) == (.value | applied_origin)) |
        .key
    ' "$candidate_lock" | paste -sd, - | sed 's/,/, /g')" || {
        rm -f "$applied"
        return 1
    }
    if [ -n "$retired" ]; then
        log_info "Skipping retired managed skills pending sync: $retired"
        tmp="$(mktemp)" || { rm -f "$applied"; return 1; }
        if ! jq -S --slurpfile repo "$SKILL_LOCK_REPO" \
            --slurpfile old "$applied" '
            def applied_origin: if . == null then null
                else {source, sourceType, sourceUrl, skillPath, ref} end;
            .skills |= with_entries(
                select(
                    $repo[0].skills[.key] != null or
                    ($old[0].skills[.key] | applied_origin) != (.value | applied_origin)
                )
            )
        ' "$candidate_lock" >"$tmp" || ! mv "$tmp" "$candidate_lock"; then
            rm -f "$applied" "$tmp"
            return 1
        fi
    fi
    rm -f "$applied"

    non_portable="$(mktemp)" || return 1
    jq -r '
        def portable_github:
            .sourceType == "github" and
            (.source | type == "string" and
                test("^[a-zA-Z0-9_][a-zA-Z0-9_.-]*/[a-zA-Z0-9_][a-zA-Z0-9_.-]*$")) and
            (((.sourceUrl // "") | sub("\\.git$"; "")) ==
                ("https://github.com/" + .source)) and
            (.installName == null or
                (.installName | type == "string" and
                    test("^[a-zA-Z0-9][a-zA-Z0-9._-]*$"))) and
            (.runtimeName == null or
                (.runtimeName | type == "string" and
                    test("^[a-zA-Z0-9][a-zA-Z0-9 ._-]*$"))) and
            all(.skillPath, .ref; . == null or
                (type == "string" and
                    test("^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$") and
                    (split("/") | all(. != ".." and . != "."))));
        .skills | to_entries[] |
        select((.value | portable_github) | not) |
        "\(.key) (\(.value.sourceType // "unknown"): \(.value.sourceUrl // .value.source // "unknown"))"
    ' "$candidate_lock" >"$non_portable" || {
        rm -f "$non_portable"
        return 1
    }
    report_non_portable_skills "$non_portable" || status=$?
    rm -f "$non_portable"
    [ "$status" -eq 0 ] || return 1

    # Live decides membership. For a skill that the repository already
    # tracks from the same source, the repository decides how to install it.
    tmp="$(mktemp)" || return 1
    jq -S --slurpfile repo "$SKILL_LOCK_REPO" '
        def origin: {source, sourceType, sourceUrl};
        .skills |= with_entries(
            ($repo[0].skills[.key]) as $tracked |
            if $tracked != null and ($tracked | origin) == (.value | origin)
            then .value = $tracked else . end
        )
    ' "$candidate_lock" >"$tmp" && mv "$tmp" "$candidate_lock" || {
        rm -f "$tmp"
        return 1
    }
    validate_skill_export_continuity "$candidate_lock"
}

cmd_export_skills() (
    require_clean_export_checkout || return 1
    if [ ! -t 0 ] || [ ! -t 1 ]; then
        echo '[ERROR] Skill export requires an interactive terminal' >&2
        return 1
    fi
    command -v fzf >/dev/null || {
        echo '[ERROR] fzf is required for interactive skill export' >&2
        return 1
    }

    local root name path status=0 reply
    root="$(mktemp -d)" || return 1
    trap 'rm -rf "$root"' EXIT
    cp "$SKILL_LOCK_REPO" "$root/base" || return 1
    if [ ! -r "$AGENT_SKILLS_DIR" ] || [ ! -x "$AGENT_SKILLS_DIR" ]; then
        echo "[ERROR] Cannot read global skill directory: $AGENT_SKILLS_DIR" >&2
        return 1
    fi
    if ! jq -es 'length == 1 and (.[0].skills | type == "object" and
        all(to_entries[]; (.key | test("^[a-zA-Z0-9][a-zA-Z0-9._-]*$")) and
            (.value | type == "object" and
                all(.source, .sourceType, .sourceUrl;
                    type == "string" and length > 0))))' "$SKILL_LOCK_LIVE" >/dev/null; then
        echo "[ERROR] Invalid live skill lock: $SKILL_LOCK_LIVE" >&2
        return 1
    fi
    build_live_skill_inventory "$root/live" "$root/unmanaged" || return 1
    if [ -s "$root/unmanaged" ]; then
        echo '[WARN] Not exportable: local skills without an upstream source' >&2
        sed 's/^/  - /' "$root/unmanaged" >&2
    fi

    # An installed directory without a usable entry is not a removal.
    local listed
    jq -rs '(.[0].skills + .[1].skills | keys[]) as $name |
        [$name, (.[2].skills | has($name))] | @tsv' \
        "$root/base" "$SKILL_LOCK_LIVE" "$root/live" >"$root/names" || return 1
    while IFS=$'\t' read -r name listed; do
        path="$AGENT_SKILLS_DIR/$name"
        if { [ -e "$path" ] || [ -L "$path" ]; } &&
            { [ ! -f "$path/SKILL.md" ] || [ ! -r "$path/SKILL.md" ] ||
                [ "$listed" != true ]; }; then
            printf '[ERROR] Incomplete local skill: %s\n' "$name" >&2
            return 1
        fi
    done <"$root/names"

    read_applied_skill_lock >"$root/applied" 2>/dev/null ||
        printf '{"skills":{}}\n' >"$root/applied"
    jq -n --slurpfile repo "$root/base" --slurpfile live "$root/live" \
        --slurpfile applied "$root/applied" '
        def origin: {source, sourceType, sourceUrl};
        def applied_origin: if . == null then null
            else {source, sourceType, sourceUrl, skillPath, ref} end;
        $repo[0].skills as $old | $live[0].skills as $new |
        [($old + $new | keys[]) as $name | $old[$name] as $before |
            $new[$name] as $after |
            if $before == null then
                if ($applied[0].skills[$name] | applied_origin) ==
                   ($after | applied_origin)
                then empty
                else {action: "ADD"}
                end
            elif $after == null then {action: "REMOVE"}
            elif ($before | origin) != ($after | origin) then {action: "CHANGE SOURCE"}
            else empty end |
            . + {$name, $before, $after}]
    ' >"$root/changes" || return 1
    jq -r '
        def source: .sourceUrl // .source // "unknown";
        .[] | [.name, .action,
            (if .action == "CHANGE SOURCE" then
                ((.before | source) + " -> " + (.after | source))
             else (.after // .before | source) end)] | @tsv
    ' "$root/changes" >"$root/rows" || return 1
    if [ ! -s "$root/rows" ]; then
        log_info 'No global skill changes to export'
        return 0
    fi

    # Default fzf accept returns the highlighted row if nothing was marked.
    FZF_DEFAULT_OPTS='' FZF_DEFAULT_OPTS_FILE='' SHELL=/bin/sh \
        fzf --multi --layout=reverse --delimiter=$'\t' \
        --with-nth=2,1,3 --header='Tab: mark | Ctrl+A: mark matches | Enter: review | Esc: cancel' \
        --bind 'enter:transform:[ "${FZF_SELECT_COUNT:-0}" -gt 0 ] && echo accept' \
        --bind 'ctrl-a:select-all,double-click:ignore' \
        <"$root/rows" >"$root/selected" || status=$?
    case "$status" in
    0) ;;
    1 | 130) log_info 'Skill export cancelled; checkout unchanged'; return 0 ;;
    *) echo '[ERROR] Skill selection failed' >&2; return 1 ;;
    esac
    [ -s "$root/selected" ] || return 0

    cut -f 1 "$root/selected" >"$root/selected-names" || return 1
    jq -e -S --slurpfile changes "$root/changes" --rawfile selected "$root/selected-names" '
        def portable:
            with_entries(select(.key as $key | ["source", "sourceType",
                "sourceUrl", "skillPath", "ref", "installName", "runtimeName"] |
                index($key) != null)) |
            if .sourceType == "github" and
                (.source | type == "string" and test("^[a-zA-Z0-9_][a-zA-Z0-9_.-]*/[a-zA-Z0-9_][a-zA-Z0-9_.-]*$")) and
                ((.sourceUrl | sub("\\.git$"; "")) == ("https://github.com/" + .source)) and
                (.installName == null or
                    (.installName | type == "string" and test("^[a-zA-Z0-9][a-zA-Z0-9._-]*$"))) and
                (.runtimeName == null or
                    (.runtimeName | type == "string" and test("^[a-zA-Z0-9][a-zA-Z0-9 ._-]*$"))) and
                all(.skillPath, .ref; . == null or
                    (type == "string" and test("^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$") and
                        (split("/") | all(. != ".." and . != "."))))
            then . else error("selected skill has an invalid GitHub source or path") end;
        ($selected | split("\n") | map(select(length > 0))) as $names |
        reduce ($changes[0][] | select(.name as $name | $names | index($name))) as $change
            (. ; if $change.after == null then del(.skills[$change.name])
                 else .skills[$change.name] = ($change.after | portable) end)
    ' "$root/base" >"$root/candidate" || return 1

    echo '[PLAN] Selected skill changes:'
    diff -u "$root/base" "$root/candidate" || true
    printf 'Apply selected skill changes to the checkout? [y/N] '
    read -r reply || reply=''
    case "$reply" in
    y | Y | yes | YES) ;;
    *) log_info 'Skill export cancelled; checkout unchanged'; return 0 ;;
    esac
    preflight_skill_candidate "$root/candidate" || return 1
    require_clean_export_checkout || return 1
    cmp -s "$root/base" "$SKILL_LOCK_REPO" || {
        echo '[ERROR] Repository skill lock changed during export; retry' >&2
        return 1
    }
    EXPORT_TARGETS=("$SKILL_LOCK_REPO")
    EXPORT_CANDIDATES=("$root/candidate")
    apply_export_candidates "$root" || return 1
    log_info 'Exported selected skill changes to the checkout'
)

cmd_pull_skills() {
    [ "$#" -eq 0 ] || {
        echo "[ERROR] pull-skills takes no arguments" >&2
        return 1
    }

    local candidate_dir candidate_lock reply
    candidate_dir="$(mktemp -d)"
    candidate_lock="${candidate_dir}/skill-lock.json"
    build_skill_export_candidate "$candidate_lock" || {
        rm -rf "$candidate_dir"
        return 1
    }

    if cmp -s "$SKILL_LOCK_REPO" "$candidate_lock"; then
        rm -rf "$candidate_dir"
        log_info "Shared skill inventory already matches live state"
        return 0
    fi
    diff -u "$SKILL_LOCK_REPO" "$candidate_lock" || true

    printf 'Apply this skill inventory? [y/N] '
    read -r reply || reply=""
    case "$reply" in
    y | Y | yes | YES)
        if ! preflight_skill_candidate "$candidate_lock" ||
            ! cp "$candidate_lock" "$SKILL_LOCK_REPO"; then
            rm -rf "$candidate_dir"
            return 1
        fi
        rm -rf "$candidate_dir"
        log_info "Updated shared skill inventory from live state"
        ;;
    *)
        rm -rf "$candidate_dir"
        echo "[ERROR] Skill pull cancelled; repository unchanged" >&2
        return 1
        ;;
    esac
}

prune_skill_dir() {
    local root="$1"
    local expected_file="$2"
    local skill_path skill_name

    mkdir -p "$root"
    for skill_path in "$root"/*; do
        [ -L "$skill_path" ] || [ -e "$skill_path" ] || continue
        skill_name="$(basename "$skill_path")"

        if [ -L "$skill_path" ] && [ ! -e "$skill_path" ]; then
            rm "$skill_path"
            log_info "Removed stale skill link: $skill_path"
        elif { [ -L "$skill_path" ] ||
            { [ -d "$skill_path" ] && [ -f "${skill_path}/SKILL.md" ]; } ||
            { [ -f "$skill_path" ] && [[ "$skill_name" == *.skill ]]; }; } &&
            ! grep -qxF "$skill_name" "$expected_file"; then
            rm -rf "$skill_path"
            log_info "Removed skill outside inventory: $skill_path"
        fi
    done
}

cmd_skills_check() {
    local tmp_dir live_lock unmanaged repo_lock expected actual
    local root runtime missing extra stale failed=false
    tmp_dir="$(mktemp -d)"
    live_lock="${tmp_dir}/live-lock.json"
    unmanaged="${tmp_dir}/unmanaged.txt"
    repo_lock="${tmp_dir}/repo-lock.json"
    expected="${tmp_dir}/expected.txt"
    actual="${tmp_dir}/actual.txt"

    build_live_skill_inventory "$live_lock" "$unmanaged" || {
        rm -rf "$tmp_dir"
        return 1
    }
    normalize_skill_lock "$SKILL_LOCK_REPO" >"$repo_lock" || {
        rm -rf "$tmp_dir"
        echo "[ERROR] Invalid repository skill lock: $SKILL_LOCK_REPO" >&2
        return 1
    }

    if ! cmp -s "$repo_lock" "$live_lock"; then
        echo "[ERROR] Live skill lock differs from repository intent" >&2
        diff -u "$repo_lock" "$live_lock" >&2 || true
        failed=true
    fi
    report_unmanaged_skills "$unmanaged" || failed=true
    if runtime_active pi && ! pi_skills_link_current; then
        echo "[ERROR] Pi skill directory must link to $AGENT_SKILLS_DIR: $PI_SKILLS_DIR" >&2
        failed=true
    fi

    write_expected_skill_names "$expected"
    while IFS='|' read -r runtime root; do
        if ! write_live_skill_names "$root" "$actual"; then
            echo "[ERROR] Missing ${runtime} skill directory: $root" >&2
            failed=true
            continue
        fi

        missing="$(comm -23 "$expected" "$actual")"
        extra="$(comm -13 "$expected" "$actual")"
        stale="$(list_stale_skill_links "$root")"
        if [ -n "$missing" ]; then
            echo "[ERROR] ${runtime} missing skills:" >&2
            echo "$missing" | sed 's/^/  - /' >&2
            failed=true
        fi
        if [ -n "$extra" ]; then
            echo "[ERROR] ${runtime} unmanaged skills:" >&2
            echo "$extra" | sed 's/^/  - /' >&2
            failed=true
        fi
        if [ -n "$stale" ]; then
            echo "[ERROR] ${runtime} stale skill links:" >&2
            echo "$stale" | sed 's/^/  - /' >&2
            failed=true
        fi
    done < <(skill_runtime_rows)
    check_skill_docs || failed=true

    rm -rf "$tmp_dir"
    [ "$failed" = false ]
}

cmd_push_skills() {
    log_skipped_agent_elements skill
    stage_locked_skills || return 1
    if ! apply_staged_skills; then
        cleanup_staged_skills
        return 1
    fi
    cleanup_staged_skills
    cmd_skills_check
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
    local CODEX_PLUGIN_MANIFEST="$candidate"
    local CLAUDE_MANIFEST="$candidate"
    cmd_plugins_export || return 1
    validate_plugin_manifest "$candidate"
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

    local installed_keys="" plugin
    [ -f "$plugins_json" ] &&
        installed_keys=$(jq -r '.plugins | keys[]' "$plugins_json")
    while IFS= read -r plugin; do
        [ -n "$plugin" ] || continue
        echo "$installed_keys" | grep -qxF "$plugin" && continue
        log_info "Installing plugin: $plugin"
        if operation_run "Claude plugin $plugin" install install -- \
            env CLAUDECODE='' claude plugin install "$plugin"; then
            operation_record_change plugins "$plugin"
        else
            failed=true
        fi
    done < <(jq -r '.plugins[].claude // empty' "$CLAUDE_MANIFEST")

    [ "$failed" = false ] || return 1
    cmd_claude_plugins_prune
}

cmd_push_plugins() {
    log_skipped_agent_elements plugin
    local failed=false
    ! runtime_active codex || cmd_codex_plugins_push || failed=true
    ! runtime_active claude || cmd_claude_plugins_push || failed=true
    [ "$failed" = false ]
}

# Pi writes these keys for one machine; they never enter the repository.
PI_LOCAL_SETTINGS_KEYS='["lastChangelogVersion", "deviceId", "trackingId",
    "apiKeys", "extensionChangelogVersions"]'

validate_pi_settings_template() {
    local template="$1" key
    key="$(jq -r --argjson local_keys "$PI_LOCAL_SETTINGS_KEYS" '
        . as $settings |
        $local_keys |
        map(select(. as $key | $settings | has($key))) |
        .[0] // empty
    ' "$template")" || return 1
    if [ -n "$key" ]; then
        echo "[ERROR] Pi settings template contains local-only key: $key" >&2
        return 1
    fi
}

render_pi_settings() {
    local source_file="$1"
    local target_file="$2"

    validate_pi_settings_template "$PI_SETTINGS_TEMPLATE" || return 1
    jq -S --slurpfile wanted "$PI_SETTINGS_TEMPLATE" \
        --argjson local_keys "$PI_LOCAL_SETTINGS_KEYS" '
        . as $live |
        reduce $local_keys[] as $key ($wanted[0];
            if ($live | has($key)) then
                .[$key] = $live[$key]
            else .
            end
        )
    ' < <(
        if [ "$source_file" = - ] || [ -f "$source_file" ]; then
            cat -- "$source_file"
        else
            echo '{}'
        fi
    ) >"$target_file"
}

sync_pi_settings() {
    mkdir -p "$PI_AGENT_DIR" || return 1

    local tmp
    tmp="$(mktemp)" || return 1
    render_pi_settings "$PI_SETTINGS_FILE" "$tmp" || {
        rm -f "$tmp"
        return 1
    }

    if [ -f "$PI_SETTINGS_FILE" ] &&
        jq -e --slurpfile wanted "$tmp" '. == $wanted[0]' \
            "$PI_SETTINGS_FILE" >/dev/null; then
        rm -f "$tmp" || return 1
        log_info "Pi settings already in sync"
    else
        mv "$tmp" "$PI_SETTINGS_FILE" || return 1
        log_info "Wrote $PI_SETTINGS_FILE"
    fi
}

pi_package_installed() {
    local source="$1"
    local spec package version repo ref host path target

    case "$source" in
    npm:*)
        spec="${source#npm:}"
        case "$spec" in
        @*/*@*) package="${spec%@*}"; version="${spec##*@}" ;;
        @*/*) package="$spec"; version="" ;;
        *@*) package="${spec%@*}"; version="${spec##*@}" ;;
        *) package="$spec"; version="" ;;
        esac
        if [ -n "$version" ]; then
            jq -e --arg version "$version" '.version == $version' \
                "${PI_AGENT_DIR}/npm/node_modules/${package}/package.json" \
                >/dev/null 2>&1
        else
            [ -f "${PI_AGENT_DIR}/npm/node_modules/${package}/package.json" ]
        fi
        ;;
    git:*)
        spec="${source#git:}"
        case "$spec" in
        *@*) repo="${spec%@*}"; ref="${spec##*@}" ;;
        *) repo="$spec"; ref="" ;;
        esac
        host="${repo%%/*}"
        path="${repo#*/}"
        target="${PI_AGENT_DIR}/git/${host}/${path}"
        [ -d "${target}/.git" ] &&
            { [ -z "$ref" ] ||
                [ "$(git -C "$target" rev-parse HEAD 2>/dev/null)" = "$ref" ]; }
        ;;
    *)
        return 1
        ;;
    esac
}

cmd_pi_packages_update() {
    command -v pi >/dev/null 2>&1 || {
        echo "[ERROR] Pi CLI not found; cannot update packages" >&2
        return 1
    }
    restore_pi_packages || return 1
    operation_run "Pi packages" "update extensions" install -- \
        pi update --extensions
}

restore_pi_packages() {
    command -v pi >/dev/null 2>&1 || {
        log_info "Pi CLI not installed; skipping package restore"
        return 0
    }

    local package
    while IFS= read -r package; do
        [ -n "$package" ] || continue
        if pi_package_installed "$package"; then
            [ "${DOTFILES_VERBOSE:-0}" != 1 ] ||
                log_info "Pi package already installed: $package"
        else
            log_info "Installing Pi package: $package"
            operation_run "Pi package $package" install install -- \
                pi install "$package" || return 1
        fi
    done < <(jq -r '.packages[]' "$PI_SETTINGS_TEMPLATE")
}

pi_models() {
    local action="$1" source target tmp
    source="$(dirname "$PI_SETTINGS_TEMPLATE")/models.json"
    [ -f "$source" ] || return 0
    target="${PI_AGENT_DIR}/models.json"
    if [ "$action" = check ]; then
        jq -es --slurpfile wanted "$source" '
            length == 1 and (.[0] | type == "object" and (. * $wanted[0]) == .)
        ' "$target" >/dev/null 2>&1 || {
            echo "[ERROR] Pi model override drift: $target" >&2
            return 1
        }
        return 0
    fi
    tmp="$(mktemp)"
    if ! jq -S --slurpfile wanted "$source" '. * $wanted[0]' \
        < <(if [ -f "$target" ]; then cat "$target"; else echo '{}'; fi) >"$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if [ -f "$target" ] && jq -e --slurpfile wanted "$tmp" \
        '. == $wanted[0]' "$target" >/dev/null; then
        rm -f "$tmp" || return 1
    else
        mv "$tmp" "$target" || return 1
    fi
}

pi_billion_context() {
    local action="$1" source target merged tmp
    source="$(dirname "$PI_SETTINGS_TEMPLATE")/billion-context.json"
    [ -f "$source" ] || return 0
    target="${XDG_CONFIG_HOME:-$HOME/.config}/billion-context/billion-context.json"
    if ! merged="$(jq -S -s --slurpfile wanted "$source" '
        if length != 1 or (.[0] | type != "object") or
            (.[0].pi | type != "null" and type != "object") then
            error("expected a configuration object")
        else
            .[0] as $local | ($local * $wanted[0]) | select(. != $local)
        end
    ' < <(if [ -e "$target" ] || [ -L "$target" ]; then cat "$target"; else echo '{}'; fi) 2>/dev/null)"; then
        echo "[ERROR] Cannot read Billion Context config as JSON: $target" >&2
        return 1
    fi
    [ -n "$merged" ] || return 0
    if [ "$action" = check ]; then
        echo "[ERROR] Billion Context config drift: $target" >&2
        return 1
    fi
    if [ -L "$target" ]; then
        echo "[ERROR] Update pi.subagents in the linked Billion Context config: $target" >&2
        return 1
    fi
    mkdir -p "$(dirname "$target")" || return 1
    tmp="$(mktemp "${target}.XXXXXX")" || return 1
    if ! printf '%s\n' "$merged" >"$tmp" || ! mv "$tmp" "$target"; then
        rm -f "$tmp"
        return 1
    fi
}

pi_resources() {
    local action="$1" root source target failed=false
    root="$(dirname "$PI_SETTINGS_TEMPLATE")"
    for source in "$root"/themes/*.json "$root"/extensions/*.ts; do
        [ -f "$source" ] || continue
        target="${PI_AGENT_DIR}/${source#"$root"/}"
        if [ "$action" = install ]; then
            mkdir -p "$(dirname "$target")" || return 1
            ln -sfn "$source" "$target" || return 1
        elif [[ "$source" == *.json ]]; then
            jq -e --slurpfile wanted "$source" '. == $wanted[0]' \
                "$target" >/dev/null 2>&1 || failed=true
        elif ! cmp -s "$source" "$target"; then
            failed=true
        fi
        if [ "$failed" = true ]; then
            echo "[ERROR] Pi resource drift: $target" >&2
            return 1
        fi
    done
}

cmd_pi_install() {
    log_info "Installing Pi agent config..."
    mkdir -p "$PI_AGENT_DIR" || return 1
    ln -sfn "$PI_AGENTS_SOURCE" "$PI_AGENTS_FILE" || return 1
    sync_pi_settings || return 1
    pi_resources install || return 1
    pi_models install || return 1
    pi_billion_context install || return 1
    restore_pi_packages || return 1
    sync_pi_mcp_config || return 1
}

cmd_pi_check() {
    [ -f "$PI_SETTINGS_FILE" ] || {
        echo "[ERROR] Pi settings missing: $PI_SETTINGS_FILE" >&2
        echo "Run: ./sync-agents.sh pi-install" >&2
        return 1
    }
    local settings tmp package failed=false
    settings="$(read_json_config "$PI_SETTINGS_FILE" pi-install)" || return 1
    pi_resources check || failed=true
    pi_models check || failed=true
    pi_billion_context check || failed=true
    tmp="$(mktemp)"
    render_pi_settings - "$tmp" <<<"$settings" || {
        rm -f "$tmp"
        return 1
    }
    if ! jq -e --slurpfile wanted "$tmp" '. == $wanted[0]' \
        <<<"$settings" >/dev/null; then
        echo "[ERROR] Pi settings drift detected: $PI_SETTINGS_FILE" >&2
        diff -u "$tmp" <(jq -S . <<<"$settings") >&2 || true
        failed=true
    fi
    rm -f "$tmp"

    while IFS= read -r package; do
        [ -n "$package" ] || continue
        if ! pi_package_installed "$package"; then
            echo "[ERROR] Pi package drift: $package" >&2
            failed=true
        fi
    done < <(jq -r '.packages[]' "$PI_SETTINGS_TEMPLATE")

    [ "$failed" = false ] || return 2
}

emit_state_plan() {
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"
}

short_home_path() {
    case "$1" in
    "$HOME"/*) printf '%s/%s\n' '~' "${1#"$HOME"/}" ;;
    *) printf '%s\n' "$1" ;;
    esac
}

# Deduplicate newline-separated items, strip control characters, and cap length.
format_plan_list() {
    local raw="$1" limit="${2:-5}" sep="${3:-, }"
    local -a items=()
    local item shown="" count=0 idx=0

    while IFS= read -r item; do
        [ -n "$item" ] || continue
        items+=("$item")
    done < <(printf '%s\n' "$raw" | LC_ALL=C tr -d '\000-\011\013-\037\177' |
        LC_ALL=C sort -u)
    count="${#items[@]}"
    [ "$count" -gt 0 ] || return 0
    for item in "${items[@]}"; do
        if [ "$limit" -le 0 ] || [ "$idx" -lt "$limit" ]; then
            shown="${shown:+${shown}${sep}}${item}"
        fi
        idx=$((idx + 1))
    done
    if [ "$limit" -gt 0 ] && [ "$count" -gt "$limit" ]; then
        printf '%s (+%d more)\n' "$shown" "$((count - limit))"
    else
        printf '%s\n' "$shown"
    fi
}

plan_check() {
    local category="$1" label="$2" status=0
    shift 2

    "$@" >/dev/null 2>&1 || status=$?
    emit_plan_check "$status" "$category" "$label"
}

emit_plan_check() {
    local status="$1" category="$2" label="$3" detail="${4:-}"
    case "$status:$category" in
    0:*) emit_state_plan PASS "$category" none "$label state matches repository intent" ;;
    2:*)
        if [ -n "$detail" ]; then
            emit_state_plan UPDATE "$category" update \
                "$label state needs repository state (${detail})"
        else
            emit_state_plan UPDATE "$category" update \
                "$label state needs repository state"
        fi
        ;;
    3:*) emit_state_plan EXPORT "$category" export "$label state has portable local changes" ;;
    4:settings:codex) emit_state_plan FAIL "$category" update "$CODEX_CHECK_ENV_ERROR" ;;
    *)
        if [ -n "$detail" ]; then
            emit_state_plan FAIL "$category" update "$detail"
        else
            emit_state_plan FAIL "$category" update \
                "$label state is missing, invalid, or unreadable"
        fi
        ;;
    esac
}

merge_plan_status() {
    local current="$1" candidate="$2"

    case "$current:$candidate" in
    FAIL:* | *:FAIL) echo FAIL ;;
    EXPORT:* | *:EXPORT) echo EXPORT ;;
    UPDATE:* | *:UPDATE) echo UPDATE ;;
    *) echo PASS ;;
    esac
}

emit_category_plan() {
    local status="$1" category="$2" label="$3" names="${4:-}" detail="${5:-}"

    case "$status" in
    PASS) emit_state_plan PASS "$category" none "$label state matches repository intent" ;;
    UPDATE)
        if [ -n "$detail" ]; then
            emit_state_plan UPDATE "$category" update \
                "$label state needs repository state (${detail})"
        else
            emit_state_plan UPDATE "$category" update \
                "$label state needs repository state"
        fi
        ;;
    EXPORT)
        names="$(printf '%s\n' "$names" | LC_ALL=C sort -u |
            LC_ALL=C tr -d '\000-\011\013-\037\177' | paste -sd, -)"
        emit_state_plan EXPORT "$category" export "${label} local additions or changes: ${names}"
        ;;
    FAIL)
        if [ -n "$detail" ]; then
            emit_state_plan FAIL "$category" update \
                "$label state failed (${detail})"
        else
            emit_state_plan FAIL "$category" update \
                "$label state is missing, invalid, or conflicting"
        fi
        ;;
    esac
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

plan_pi_settings() {
    local settings tmp res_err diff_keys pkg_name missing_pkgs=""
    local display_path
    display_path="$(short_home_path "$PI_SETTINGS_FILE")"
    local -a reasons=()
    local joined="" reason

    if [ ! -e "$PI_SETTINGS_FILE" ] && [ ! -L "$PI_SETTINGS_FILE" ]; then
        emit_state_plan FAIL settings:pi update \
            "Pi settings file is missing: ${display_path}"
        return 0
    fi
    if ! settings="$(read_json_config "$PI_SETTINGS_FILE" pi-install 2>/dev/null)"; then
        emit_state_plan FAIL settings:pi update \
            "Pi settings file is unreadable or invalid JSON: ${display_path}"
        return 0
    fi

    if ! res_err="$(pi_resources check 2>&1)"; then
        res_err="$(sed -n 's/^\[ERROR\] Pi resource drift: //p' <<<"$res_err" |
            awk -F '/' '{ print $(NF-1) "/" $NF }')"
        if [ -n "$res_err" ]; then
            reasons+=("resources: $(format_plan_list "$res_err")")
        else
            reasons+=("resources")
        fi
    fi
    pi_models check >/dev/null 2>&1 || reasons+=("models.json")
    pi_billion_context check >/dev/null 2>&1 || reasons+=("billion-context.json")

    tmp="$(mktemp)" || return 1
    if ! render_pi_settings - "$tmp" <<<"$settings" >/dev/null 2>&1; then
        rm -f "$tmp"
        emit_state_plan FAIL settings:pi update \
            'Pi settings template or live settings JSON is invalid'
        return 0
    fi
    diff_keys="$(jq -r --slurpfile wanted "$tmp" '
        if type != "object" then "(not a JSON object)"
        elif . == $wanted[0] then empty
        else
            . as $live | $wanted[0] as $want |
            (([($live | keys[]), ($want | keys[])] | unique)[]) |
            select($live[.] != $want[.])
        end
    ' <<<"$settings" 2>/dev/null)" || {
        rm -f "$tmp"
        emit_state_plan FAIL settings:pi update \
            "Pi settings file is unreadable or invalid JSON: ${display_path}"
        return 0
    }
    rm -f "$tmp"
    [ -z "$diff_keys" ] ||
        reasons+=("settings.json: $(format_plan_list "$diff_keys")")

    while IFS= read -r pkg_name; do
        [ -n "$pkg_name" ] || continue
        if ! pi_package_installed "$pkg_name"; then
            missing_pkgs="${missing_pkgs:+${missing_pkgs}$'\n'}${pkg_name}"
        fi
    done < <(jq -r '.packages[]' "$PI_SETTINGS_TEMPLATE")
    [ -z "$missing_pkgs" ] ||
        reasons+=("missing packages: $(format_plan_list "$missing_pkgs")")

    if [ "${#reasons[@]}" -eq 0 ]; then
        emit_plan_check 0 settings:pi "Pi settings"
    else
        for reason in "${reasons[@]}"; do
            joined="${joined:+${joined}; }${reason}"
        done
        emit_plan_check 2 settings:pi "Pi settings" "$joined"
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

# Plan the MCP servers of each active runtime against the inventory.
cmd_mcp_plan() {
    local claude_json="" pi_json=""
    local rows filtered wanted conflicts actual runtime names
    local missing_configs="" filter_err non_portable mcp_err drifted=""
    local excluded unselected unselected_runtimes
    local status=PASS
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
    ! runtime_active codex || [ -f "$CODEX_CONFIG" ] ||
        missing_configs="${missing_configs:+${missing_configs}$'\n'}codex"
    ! runtime_active claude || [ -n "$claude_json" ] ||
        missing_configs="${missing_configs:+${missing_configs}$'\n'}claude"
    ! runtime_active pi || [ -n "$pi_json" ] ||
        missing_configs="${missing_configs:+${missing_configs}$'\n'}pi"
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
            { ! runtime_active pi || collect_pi_mcp - <<<"$pi_json"; }
    } >"$rows"; then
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

    # An excluded repository server is drift for apply to remove, not a
    # local addition to export.
    if ! excluded="$(excluded_agent_json mcp)" ||
        ! unselected="$(jq -r -s --argjson excluded "$excluded" '
            map(select(.name as $name | $excluded | index($name)) | .name) |
            unique | .[]
        ' "$rows")" ||
        ! unselected_runtimes="$(jq -r -s --argjson excluded "$excluded" '
            map(select(.name as $name | $excluded | index($name)) | .runtime) |
            unique | .[]
        ' "$rows")"; then
        rm -f "$rows" "$wanted"
        return 1
    fi
    filtered="$(mktemp)"
    if ! jq -c --argjson excluded "$excluded" '
        select(.name as $name | $excluded | index($name) | not)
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

    for runtime in $AGENT_RUNTIMES; do
        actual="$(mktemp)"
        mcp_rows_to_inventory "$rows" "$runtime" >"$actual"
        if ! cmp -s "$wanted" "$actual"; then
            status="$(merge_plan_status "$status" UPDATE)"
            drifted="${drifted:+${drifted}$'\n'}${runtime}"
        fi
        rm -f "$actual"
    done
    rm -f "$rows" "$wanted"
    if [ -n "$unselected" ]; then
        status="$(merge_plan_status "$status" UPDATE)"
        drifted="$(printf '%s\n' "$drifted" "$unselected_runtimes" |
            awk 'NF && !seen[$0]++')"
    fi
    if [ "$status" = UPDATE ] && [ -n "$drifted" ]; then
        local detail
        detail="drifted: $(format_plan_list "$drifted")"
        [ -z "$unselected" ] ||
            detail="${detail}; not selected: $(format_plan_list "$unselected")"
        emit_category_plan "$status" mcp MCP "$names" "$detail"
    else
        emit_category_plan "$status" mcp MCP "$names"
    fi
}

read_applied_skill_lock() {
    if [ -e "$APPLIED_SKILL_LOCK" ] || [ -L "$APPLIED_SKILL_LOCK" ]; then
        normalize_skill_lock "$APPLIED_SKILL_LOCK"
        return
    fi

    # Older syncs recorded the Git blob hash only after skills applied.
    local hash lock
    hash="$(jq -er '.lock | select(test("^[0-9a-f]{40}([0-9a-f]{24})?$"))' \
        "$SKILL_SOURCE_REFS")" || return 1
    lock="$(GIT_NO_LAZY_FETCH=1 git -C "$DOTFILES_DIR" cat-file blob "$hash")" || return 1
    normalize_skill_lock /dev/stdin <<<"$lock"
}

is_retired_skill_entry() {
    local root="$1" name="$2" changes="$3"
    grep -Fxq -- $'retired\t'"$name" "$changes" || return 1
    if [ "$root" = "$AGENT_SKILLS_DIR" ] ||
        { [ "$root" = "$PI_SKILLS_DIR" ] && pi_skills_link_current; }; then
        [ ! -L "$root/$name" ]
    else
        [ -L "$root/$name" ] &&
            [ "$(readlink "$root/$name")" = "$AGENT_SKILLS_DIR/$name" ]
    fi
}

cmd_skills_plan() {
    local tmp_dir live_lock unmanaged repo_lock applied changes expected actual additions
    local runtime root name status=PASS
    local stale_links stale_names="" missing_names="" retired_names=""
    local excluded unselected_names=""
    local docs_err docs_items missing_dirs=""
    local -a fail_reasons=() update_reasons=()
    local detail="" reason
    tmp_dir="$(mktemp -d)"
    live_lock="${tmp_dir}/live-lock.json"
    unmanaged="${tmp_dir}/unmanaged.txt"
    repo_lock="${tmp_dir}/repo-lock.json"
    applied="${tmp_dir}/applied.json"
    changes="${tmp_dir}/changes.tsv"
    expected="${tmp_dir}/expected.txt"
    actual="${tmp_dir}/actual.txt"
    excluded="${tmp_dir}/excluded.txt"

    if ! normalize_skill_lock "$SKILL_LOCK_REPO" >"$repo_lock"; then
        rm -rf "$tmp_dir"
        return 1
    fi
    if ! build_live_skill_inventory "$live_lock" "$unmanaged"; then
        status=FAIL
        if [ -s "$unmanaged" ]; then
            fail_reasons+=("unmanaged: $(format_plan_list "$(cat "$unmanaged")")")
        else
            fail_reasons+=("live skill lock is missing or invalid")
        fi
        printf '{"skills":{}}\n' >"$live_lock"
    fi

    # An unknown baseline must never authorize removal of a local skill.
    # A repository skill that the selection excludes is never a local one.
    read_applied_skill_lock >"$applied" 2>/dev/null ||
        printf '{"skills":{}}\n' >"$applied"
    excluded_agent_elements skills >"$excluded" || {
        rm -rf "$tmp_dir"
        return 1
    }
    if ! jq -r --slurpfile repo "$repo_lock" --slurpfile old "$applied" \
        --rawfile excluded "$excluded" '
        def origin: if . == null then null
            else {source, sourceType, sourceUrl, skillPath, ref} end;
        ($excluded | split("\n")) as $excluded |
        .skills | to_entries[] | .key as $name | (.value | origin) as $live |
        ($repo[0].skills[$name] | origin) as $wanted |
        select($wanted != $live) |
        if $wanted == null and ($excluded | index($name)) != null then
            ["unselected", $name]
        elif ($old[0].skills[$name] | origin) != $live then ["local", $name]
        elif $wanted == null then ["retired", $name]
        else empty end | @tsv
    ' "$live_lock" >"$changes"; then
        rm -rf "$tmp_dir"
        return 1
    fi
    additions="$tmp_dir/additions.txt"
    if ! awk -F '\t' '$1 == "local" {print $2}' "$changes" >"$additions"; then
        rm -rf "$tmp_dir"
        return 1
    fi
    retired_names="$(awk -F '\t' '$1 == "retired" {print $2}' "$changes")"
    if [ -n "$retired_names" ]; then
        update_reasons+=("retired: $(format_plan_list "$retired_names")")
    fi
    unselected_names="$(awk -F '\t' '$1 == "unselected" {print $2}' "$changes")"
    [ -z "$unselected_names" ] || status="$(merge_plan_status "$status" UPDATE)"
    if runtime_active pi && ! pi_skills_link_current; then
        status="$(merge_plan_status "$status" UPDATE)"
        update_reasons+=("Pi skills directory is not linked")
    elif [ "$status" = PASS ] && ! cmp -s "$repo_lock" "$live_lock"; then
        status=UPDATE
    fi

    write_expected_skill_names "$expected"
    while IFS='|' read -r runtime root; do
        if ! write_live_skill_names "$root" "$actual"; then
            status=FAIL
            missing_dirs="${missing_dirs:+${missing_dirs}$'\n'}${runtime}"
            continue
        fi
        local runtime_missing
        runtime_missing="$(comm -23 "$expected" "$actual")"
        if [ -n "$runtime_missing" ]; then
            status="$(merge_plan_status "$status" UPDATE)"
            missing_names="${missing_names:+${missing_names}$'\n'}${runtime_missing}"
        fi
        while IFS= read -r name; do
            if grep -Fxq -- "$name" "$excluded"; then
                status="$(merge_plan_status "$status" UPDATE)"
                unselected_names="${unselected_names:+${unselected_names}$'\n'}${name}"
                continue
            fi
            if ! is_retired_skill_entry "$root" "$name" "$changes" &&
                ! printf '%s\n' "$name" >>"$additions"; then
                rm -rf "$tmp_dir"
                return 1
            fi
        done < <(comm -13 "$expected" "$actual")
        stale_links="$(list_stale_skill_links "$root")"
        if [ -n "$stale_links" ]; then
            status=FAIL
            while IFS= read -r name; do
                [ -n "$name" ] || continue
                stale_names="${stale_names:+${stale_names}$'\n'}${name##*/}"
            done <<<"$stale_links"
        fi
    done < <(skill_runtime_rows)
    [ -z "$missing_dirs" ] ||
        fail_reasons+=("missing skill dir: $(format_plan_list "$missing_dirs")")
    [ -z "$stale_names" ] ||
        fail_reasons+=("stale links: $(format_plan_list "$stale_names")")
    [ -z "$missing_names" ] ||
        update_reasons+=("missing: $(format_plan_list "$missing_names")")
    [ -z "$unselected_names" ] ||
        update_reasons+=("not selected: $(format_plan_list "$unselected_names")")

    local docs_status=0
    docs_err="$(check_skill_docs 2>&1)" || docs_status=$?
    case "$docs_status" in
    0) ;;
    1)
        status="$(merge_plan_status "$status" UPDATE)"
        docs_items="$(sed -n 's/^\[ERROR\] [^ ]* missing support doc: //p' <<<"$docs_err")"
        if [ -n "$docs_items" ]; then
            update_reasons+=("missing docs: $(format_plan_list "$docs_items")")
        else
            update_reasons+=("missing support docs")
        fi
        ;;
    *)
        status=FAIL
        docs_items="$(sed -n 's/^\[ERROR\] Unsafe support doc path in //p' <<<"$docs_err")"
        if [ -n "$docs_items" ]; then
            fail_reasons+=("unsafe support doc: $(format_plan_list "$docs_items")")
        else
            fail_reasons+=("unsafe support doc path")
        fi
        ;;
    esac

    if [ -s "$additions" ]; then
        status="$(merge_plan_status "$status" EXPORT)"
    fi
    if [ "$status" = FAIL ]; then
        for reason in ${fail_reasons[@]+"${fail_reasons[@]}"}; do
            detail="${detail:+${detail}; }${reason}"
        done
    elif [ "$status" = UPDATE ]; then
        if [ "${#update_reasons[@]}" -eq 0 ]; then
            detail="skill lock out of sync"
        else
            for reason in "${update_reasons[@]}"; do
                detail="${detail:+${detail}; }${reason}"
            done
        fi
    fi
    emit_category_plan "$status" skills Skills "$(cat "$additions")" "$detail"
    rm -rf "$tmp_dir"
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
    if plugin_error="$(jq -er '.pluginError' <<<"$codex_plan")"; then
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
    local CODEX_PLUGIN_MANIFEST="$candidate"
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

cmd_state_plan() {
    local python codex_status=1 codex_plan='{}' codex_error=''
    local codex_diff_keys="" codex_detail="" claude_settings=""
    local PLAN_VALIDATED_MANIFEST=""
    local want_codex=false want_claude=false want_pi=false
    local want_herdr=false want_mcp=false want_skills=false want_plugins=false

    paths_load || return 1
    ! path_active agents/config/codex || want_codex=true
    ! path_active agents/config/claude || want_claude=true
    ! path_active agents/config/pi-packages || want_pi=true
    ! path_active agents/tools/herdr || want_herdr=true
    ! path_active agents/mcp || want_mcp=true
    ! path_active agents/skills || want_skills=true
    ! path_active agents/plugins || want_plugins=true

    if runtime_active codex &&
        { [ "$want_codex" = true ] || [ "$want_mcp" = true ] ||
            [ "$want_plugins" = true ]; }; then
        if [ -f "$CODEX_CONFIG" ]; then
            if python="$(codex_check_python)"; then
                if codex_plan="$("$python" -IB "${DOTFILES_DIR}/scripts/codex-toml.py" \
                    plan "$CODEX_CONFIG" "$CODEX_SETTINGS_TEMPLATE" "$MCP_SERVERS" \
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

    if [ "$want_codex" = false ]; then
        path_skip_row settings:codex "Codex settings" agents/config/codex
    elif [ -n "$codex_error" ]; then
        emit_state_plan FAIL settings:codex none "$codex_error"
    else
        emit_plan_check "$codex_status" settings:codex "Codex settings" "$codex_detail"
    fi

    if { [ "$want_claude" = true ] || [ "$want_plugins" = true ]; } &&
        [ "$CLAUDE_MANIFEST" = "$PLUGIN_MANIFEST" ] &&
        validate_plugin_manifest "$PLUGIN_MANIFEST" >/dev/null 2>&1; then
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

    if [ "$want_herdr" = false ]; then
        path_skip_row hooks "Herdr hook" agents/tools/herdr
    elif [ "$want_claude" = false ]; then
        path_skip_row hooks "Herdr hook" agents/config/claude
    else
        plan_herdr_hook "$claude_settings" || return 1
    fi

    # A category plans the runtimes whose harness is active and reports the
    # others. The shared skill store needs no harness.
    if [ "$want_mcp" = true ]; then
        if runtime_active codex || runtime_active claude || runtime_active pi; then
            cmd_mcp_plan || return 1
        fi
        skipped_runtime_rows mcp MCP codex claude pi
        skipped_agent_elements mcp mcp
    else
        path_skip_row mcp "MCP" agents/mcp
    fi

    if [ "$want_skills" = true ]; then
        cmd_skills_plan || return 1
        skipped_runtime_rows skills skills claude pi
        skipped_agent_elements skill skills
    else
        path_skip_row skills "Skills" agents/skills
    fi

    if [ "$want_plugins" = true ]; then
        if runtime_active codex || runtime_active claude; then
            cmd_plugins_plan || return 1
        fi
        skipped_runtime_rows plugins plugins codex claude
        skipped_agent_elements plugin plugins
    else
        path_skip_row plugins "Plugins" agents/plugins
    fi
}

cmd_settings_install() {
    if [ "$#" -ne 1 ]; then
        echo "Usage: $0 settings-install {codex|claude|pi}" >&2
        return 1
    fi
    case "${1:-}" in
    codex)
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
        pi_billion_context install || return 1
        restore_pi_packages
        ;;
    *)
        echo "Usage: $0 settings-install {codex|claude|pi}" >&2
        return 1
        ;;
    esac
}

cmd_claude_install() {
    log_info "Installing Claude agent config..."
    link_file "$CLAUDE_AGENTS_SOURCE" "$CLAUDE_AGENTS_FILE" || return 1

    log_info "Installing Claude Code config..."
    mkdir -p "$AGENT_SKILLS_DIR" "$CLAUDE_SKILLS_DIR" || return 1

    generate_claude_settings || return 1
    sync_claude_mcp_config || return 1

    cmd_claude_plugins_push || return 1

    log_info "Claude sync complete"
}

# Sync shared agent config into each runtime whose harness is active.
cmd_install() {
    cmd_plugin_provider_preflight || return 1
    if cmd_skills_check >/dev/null 2>&1; then
        log_info "Runtime skills already match repository intent"
    else
        cmd_push_skills || return 1
    fi
    ! runtime_active codex || cmd_codex_install || return 1
    ! runtime_active pi || cmd_pi_install || return 1
    ! runtime_active claude || cmd_claude_install || return 1
    if runtime_active codex; then
        cmd_codex_marketplace_plugins_push || return 1
        cmd_codex_plugins_check || return 1
    fi

    log_info "Agent config sync complete"
}

while [[ "${1:-}" == --* ]]; do
    case "$1" in
    --quiet)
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
    plugins-check | plugins-update | codex-install | codex-check | \
    codex-plugins-check | pi-install | pi-check | claude-install | \
    claude-prune | claude-settings-check)
    prepare_selected_agent_inventories || exit 1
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
    cmd_codex_plugins_check
    ;;
codex-plugins-export)
    cmd_codex_plugins_export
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
    echo "  export [skills]  Export portable live state or select global skill changes"
    echo "  codex-install    Link AGENTS.md and generate Codex config"
    echo "  codex-check      Exit 1 if Codex config is out of sync"
    echo "  codex-plugins-check"
    echo "                  Exit 1 if remote Codex plugins differ from manifest"
    echo "  codex-plugins-export"
    echo "                  Replace manifest with current remote Codex plugins"
    echo "  pi-install       Link instructions, restore settings and packages"
    echo "  pi-packages-update Update installed Pi packages"
    echo "  pi-check         Exit 1 if Pi settings or packages drift"
    echo "  claude-install   Link AGENTS.md, generate Claude settings, install plugins and skills"
    echo "  skills-update    Update global skills shared by Codex, Claude, and Pi"
    echo "  claude-export    Sync installed Claude plugins/marketplaces into manifest"
    echo "  claude-prune     Remove Claude plugins/marketplaces not listed in manifest"
    echo "  skills-export    Strip live skill-lock into repo after skills add/update"
    echo "  claude-settings-check"
    echo "                  Exit 1 if Claude settings differ from the template"
    exit 1
    ;;
esac
