#!/bin/bash
# Verify install-tree conditions (screen, sudo, platform, retired links),
# dependencies (VS Code extensions), and element-level agent selection
# (skills, plugins, MCP servers, harness exclusions, new author skills).
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${DOTFILES_DIR}/scripts/host-tools.sh"

# Hook-local Git state must not redirect fixture repositories.
# shellcheck disable=SC2046
unset $(git -C "$DOTFILES_DIR" rev-parse --local-env-vars)
unset DOTFILES_FIRSTMATE_HOME CODEX_HOME CLAUDE_SETTINGS_FILE

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

MAKE_BIN="$(command -v make)"
REAL_UV_BIN="$(command -v uv)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
set_smoke_base_path "$tmp_dir"
git_id_template="${tmp_dir}/git-id-template"
smoke_git_fixture_init "$git_id_template" master --identity
repo_dir="$DOTFILES_DIR"

stub_dir="${tmp_dir}/stubs"
single_stubs="${tmp_dir}/single-stubs"
elem_stubs="${tmp_dir}/elem-stubs"
fixture_dir="${tmp_dir}/fixture"
mkdir -p "$stub_dir" "$single_stubs" "$elem_stubs" "$fixture_dir"

for command_name in npm curl gh; do
    cat >"${stub_dir}/${command_name}" <<'STUB'
#!/bin/bash
if [ "$(basename "$0")" = gh ] && [ "${1:-}" = dash ] &&
    [ "${2:-}" = --version ]; then
    echo "gh-dash 4.0.0"
    exit 0
fi
printf 'network %s %s\n' "$(basename "$0")" "$*" >>"$CALLS_LOG"
exit 99
STUB
    chmod +x "${stub_dir}/${command_name}"
done
for tool_cmd in yt-dlp ast-grep cmake-format pylint fallow; do
    printf '#!/bin/sh\necho "%s 1.0.0"\n' "$tool_cmd" >"${stub_dir}/${tool_cmd}"
    chmod +x "${stub_dir}/${tool_cmd}"
done
cat >"${stub_dir}/core-tools" <<'STUB'
#!/bin/bash
printf 'core-tools %s\n' "$*" >>"$CALLS_LOG"
case "$1" in
plan) printf 'PASS\ttools\tnone\tCore tool is available\n' ;;
install | update) ;;
*) exit 1 ;;
esac
STUB
cat >"${stub_dir}/agent-tools" <<'STUB'
#!/bin/bash
printf 'agent-tools %s\n' "$*" >>"$CALLS_LOG"
case "$*" in
plan) printf 'PASS\ttools\tnone\tCodex is available\n' ;;
esac
exit 0
STUB
chmod +x "${stub_dir}/core-tools" "${stub_dir}/agent-tools"

cp "${DOTFILES_DIR}/Makefile" "${fixture_dir}/Makefile"
cat >"${fixture_dir}/install.sh" <<'STUB'
#!/bin/bash
set -eu
source "$GROUPS_TEST_REPO/install.sh"
step() { printf 'step %s\n' "$1" >>"$CALLS_LOG"; }
setup_repo_git() { :; }
install_uv() { step uv; }
install_zsh() { step zsh; }
install_oh_my_zsh() { step oh-my-zsh; }
install_tools() { step cli-tools; }
install_fonts() { step fonts; }
install_node() { step node; }
activate_node() { step node-activation; }
install_developer_tools() { step developer-tools; }
install_terminal_colors() { step terminal-colors; }
install_macos_apps() { step macos-apps; }
install_tmux_plugins() { step tmux-plugins; }
setup_firstmate() { step firstmate; }
configure_agent_apps() { step agent-apps; }
sync_agent_config() { step agent-config; }
main
STUB
chmod +x "${fixture_dir}/install.sh"

cp "${stub_dir}/curl" "${stub_dir}/npm" "$single_stubs"/
for tool_cmd in pi claude skills summarize acpx backpass lavish-axi gh-axi \
    chrome-devtools-axi tasks-axi quota-axi typescript-language-server \
    herdr treehouse no-mistakes agent grok yt-dlp ast-grep cmake-format \
    pylint fallow; do
    printf '#!/bin/sh\necho "%s 1.0.0"\n' "$tool_cmd" >"${single_stubs}/${tool_cmd}"
    chmod +x "${single_stubs}/${tool_cmd}"
done
cat >"${single_stubs}/mise" <<'STUB'
#!/bin/bash
set -eu
if [ "${1:-}" = --cd ]; then shift 2; fi
case "${1:-}" in
which)
    if [ "${2:-}" = node ]; then
        printf '%s\n' "$HOME/.local/bin/node"
    else
        exit 1
    fi
    ;;
env) printf 'export PATH="%s:$PATH"\n' "$HOME/.local/bin" ;;
*) exit 0 ;;
esac
STUB
cat >"${single_stubs}/gh" <<'STUB'
#!/bin/bash
if [ "${1:-}" = dash ] && [ "${2:-}" = --version ]; then
    echo "gh-dash 4.26.3"
    exit 0
fi
exit 0
STUB
cat >"${single_stubs}/sync-agents" <<'STUB'
#!/bin/bash
printf 'sync-agents %s\n' "$*" >>"$CALLS_LOG"
case "$*" in
'--quiet state-plan')
    printf 'PASS\tsettings:codex\tnone\tCodex settings match\n'
    printf 'PASS\tsettings:claude\tnone\tClaude settings match\n'
    printf 'PASS\tsettings:pi\tnone\tPi settings match\n'
    printf 'PASS\thooks\tnone\tHerdr hook is available\n'
    printf 'PASS\tmcp\tnone\tMCP matches\n'
    printf 'PASS\tskills\tnone\tSkills match\n'
    printf 'PASS\tplugins\tnone\tPlugins match\n'
    ;;
esac
exit 0
STUB
chmod +x "${single_stubs}/mise" "${single_stubs}/gh" "${single_stubs}/sync-agents"

# Shared base clean Git remote + checkout (cloned per parallel sync case).
base_git="${tmp_dir}/base-git"
mkdir -p "$base_git"
git init --bare --quiet --initial-branch=master "${base_git}/remote.git"
smoke_git_fixture_clone "$git_id_template" "${base_git}/checkout"
touch "${base_git}/checkout/base"
git -C "${base_git}/checkout" add base
git -C "${base_git}/checkout" commit --quiet -m "test: initialize fixture"
git -C "${base_git}/checkout" remote add origin "${base_git}/remote.git"
git -C "${base_git}/checkout" push --quiet --set-upstream origin master

write_env() {
    local file="$1"
    shift
    printf '%s\n' 'EMAIL=test@example.com' 'WORK_EMAIL=work@example.com' \
        'EDITOR=vim' "$@" >"$file"
}

expect_log_file() {
    grep -F -- "$2" "$1" >/dev/null ||
        fail "$3 (missing '$2' in $1)"
}

reject_log_file() {
    if grep -F -- "$2" "$1" >/dev/null; then
        fail "$3 (unexpected '$2' in $1)"
    fi
}

# Element-level agent selection metadata derived once from the tree & manifest.
elem_tree="${tmp_dir}/elem-tree.json"
"$DOTFILES_PYTHON" "${DOTFILES_DIR}/scripts/install-tree.py" json >"$elem_tree"
elem_manifest="${DOTFILES_DIR}/.agents/plugin-manifest.json"
skill_author_branch="$(jq -r '
    [.nodes[] | select(.skill != null) | .path | split("/")[:-1] | join("/")] |
    group_by(.) | max_by(length) | .[0]
' "$elem_tree")"
excl_skill_path="$(jq -r --arg branch "$skill_author_branch" '
    [.nodes[] | select(.skill != null and .parent == $branch)] | .[0].path
' "$elem_tree")"
kept_skill_path="$(jq -r --arg branch "$skill_author_branch" '
    [.nodes[] | select(.skill != null and .parent == $branch)] | .[1].path
' "$elem_tree")"
excl_skill_name="${excl_skill_path##*/}"
kept_skill_name="${kept_skill_path##*/}"
excl_author_skill="$(jq -r --arg branch "$skill_author_branch" '
    [.nodes[] | select(.skill != null and .parent != $branch)] | .[0].skill
' "$elem_tree")"
excl_plugin_spec="$(jq -r '
    (.codexPlugins // []) as $codex |
    [.plugins | to_entries[] | .value.claude // empty |
        select(. as $spec | $codex | index($spec))] | .[0] // empty
' "$elem_manifest")"
[ -n "$excl_plugin_spec" ] ||
    fail "plugin manifest has no plugin for both Claude and Codex"
excl_plugin_name="${excl_plugin_spec%@*}"
excl_plugin_market="${excl_plugin_spec##*@}"
kept_plugin_spec="$(jq -r --arg market "$excl_plugin_market" '
    [.plugins[] | select(.codex == null) | .claude // empty |
        select(endswith("@" + $market) | not)] | .[0] // empty
' "$elem_manifest")"
[ -n "$kept_plugin_spec" ] ||
    fail "plugin manifest has no Claude-only plugin in another marketplace"
kept_plugin_name="${kept_plugin_spec%@*}"
plugins_branch="$(jq -r '
    [.nodes[] | select(.plugin != null) | .path | split("/")[:-2] | join("/")] |
    .[0]
' "$elem_tree")"
excl_plugin_branch="${plugins_branch}/${excl_plugin_market}"
excl_plugin_path="${excl_plugin_branch}/${excl_plugin_name}"
kept_plugin_path="${plugins_branch}/${kept_plugin_spec##*@}/${kept_plugin_name}"
excl_mcp_path="$(jq -r '[.nodes[] | select(.mcp != null)] | .[0].path' "$elem_tree")"
kept_mcp_path="$(jq -r '[.nodes[] | select(.mcp != null)] | .[1].path' "$elem_tree")"
excl_mcp_name="${excl_mcp_path##*/}"
kept_mcp_name="${kept_mcp_path##*/}"
mcp_branch="${excl_mcp_path%/*}"
for elem_path in "$excl_skill_path" "$kept_skill_path" "$excl_plugin_path" \
    "$kept_plugin_path" "$excl_mcp_path" "$kept_mcp_path"; do
    jq -e --arg path "$elem_path" 'any(.nodes[]; .path == $path)' \
        "$elem_tree" >/dev/null || fail "test element ${elem_path} is not a tree node"
done
elem_harnesses="agents/harness/claude-code,agents/harness/codex,agents/harness/pi"
elem_selection="${elem_harnesses},agents/config,-agents/config/pi-packages"
elem_selection="${elem_selection},${skill_author_branch}"
elem_selection="${elem_selection},${excl_plugin_branch},${kept_plugin_path}"
elem_selection="${elem_selection},${mcp_branch}"
elem_exclusions="-${excl_skill_path},-${excl_plugin_path},-${excl_mcp_path}"

cat >"${elem_stubs}/skills" <<'STUB'
#!/bin/bash
set -eu
collect=false
names=()
for arg in "$@"; do
    case "$arg" in
    --skill) collect=true; continue ;;
    --*) collect=false ;;
    esac
    [ "$collect" = true ] && names+=("$arg")
done
mkdir -p "$HOME/.agents/skills"
lock="$HOME/.agents/.skill-lock.json"
[ -f "$lock" ] || printf '{"version":3,"skills":{},"dismissed":{}}\n' >"$lock"
for name in "${names[@]}"; do
    mkdir -p "$HOME/.agents/skills/$name"
    printf -- '---\nname: %s\n---\n' "$name" >"$HOME/.agents/skills/$name/SKILL.md"
done
if [ "${#names[@]}" -gt 0 ]; then
    jq --slurpfile src "$ELEM_SKILL_LOCK" '
        reduce $ARGS.positional[] as $n (.;
            .skills[$n] = ($src[0].skills[$n] // {
                source: "fixture/skills",
                sourceType: "github",
                sourceUrl: "https://github.com/fixture/skills.git",
                skillPath: ("skills/" + $n + "/SKILL.md")
            })
        )
    ' "$lock" --args "${names[@]}" >"${lock}.tmp"
    mv "${lock}.tmp" "$lock"
fi
STUB
cat >"${elem_stubs}/claude" <<'STUB'
#!/bin/bash
set -eu
printf 'claude %s\n' "$*" >>"$ELEM_CLAUDE_LOG"
mkdir -p "$HOME/.claude/plugins"
mp_file="$HOME/.claude/plugins/known_marketplaces.json"
pl_file="$HOME/.claude/plugins/installed_plugins.json"
[ -f "$mp_file" ] || printf '{}\n' >"$mp_file"
[ -f "$pl_file" ] || printf '{"plugins":{}}\n' >"$pl_file"
case "${1:-} ${2:-} ${3:-}" in
'plugin marketplace add')
    repo="$4"
    name="$(jq -r --arg r "$repo" '.marketplaces | to_entries[] | select((.value.repo // .value.url) == $r) | .key' "$ELEM_PLUGIN_MANIFEST" | head -n 1)"
    [ -n "$name" ] || name="${repo##*/}"
    jq --arg n "$name" --arg r "$repo" '.[$n] = {source: {source: "github", repo: $r}}' "$mp_file" >"${mp_file}.tmp"
    mv "${mp_file}.tmp" "$mp_file"
    ;;
'plugin install '*)
    jq --arg s "$3" '.plugins[$s] = [{version: "1.0.0"}]' "$pl_file" >"${pl_file}.tmp"
    mv "${pl_file}.tmp" "$pl_file"
    ;;
'plugin uninstall '*)
    jq --arg s "$3" 'del(.plugins[$s])' "$pl_file" >"${pl_file}.tmp"
    mv "${pl_file}.tmp" "$pl_file"
    ;;
'plugin marketplace remove')
    jq --arg n "$4" 'del(.[$n])' "$mp_file" >"${mp_file}.tmp"
    mv "${mp_file}.tmp" "$mp_file"
    ;;
esac
STUB
cat >"${elem_stubs}/codex" <<'STUB'
#!/bin/bash
set -eu
printf 'codex %s\n' "$*" >>"$ELEM_CODEX_LOG"
case "${1:-} ${2:-} ${3:-}" in
'plugin list --json') cat "$ELEM_CODEX_PLUGINS" ;;
'plugin marketplace list') cat "$ELEM_CODEX_MARKETS" ;;
'plugin marketplace add')
    src="$4"
    name="$(jq -r --arg s "$src" '.codexMarketplaces | to_entries[] | select(.value == $s) | .key' "$ELEM_PLUGIN_MANIFEST" | head -n 1)"
    [ -n "$name" ] || name="${src##*/}"
    jq --arg n "$name" --arg s "$src" \
        '.marketplaces += [{name: $n, marketplaceSource: {sourceType: "git", source: $s}}]' \
        "$ELEM_CODEX_MARKETS" >"${ELEM_CODEX_MARKETS}.tmp"
    mv "${ELEM_CODEX_MARKETS}.tmp" "$ELEM_CODEX_MARKETS"
    ;;
'plugin marketplace remove')
    jq --arg n "$4" '.marketplaces |= map(select(.name != $n))' \
        "$ELEM_CODEX_MARKETS" >"${ELEM_CODEX_MARKETS}.tmp"
    mv "${ELEM_CODEX_MARKETS}.tmp" "$ELEM_CODEX_MARKETS"
    ;;
'plugin add '*)
    spec="$3"
    mkt="${spec##*@}"
    src="$(jq -r --arg m "$mkt" '.codexMarketplaces[$m] // ""' "$ELEM_PLUGIN_MANIFEST")"
    jq --arg s "$spec" --arg m "$mkt" --arg u "$src" \
        '.installed += [{pluginId: $s, installed: true, enabled: true, marketplaceName: $m, marketplaceSource: {sourceType: "git", source: $u}}]' \
        "$ELEM_CODEX_PLUGINS" >"${ELEM_CODEX_PLUGINS}.tmp"
    mv "${ELEM_CODEX_PLUGINS}.tmp" "$ELEM_CODEX_PLUGINS"
    ;;
'plugin remove '*)
    jq --arg s "$3" '.installed |= map(select(.pluginId != $s))' \
        "$ELEM_CODEX_PLUGINS" >"${ELEM_CODEX_PLUGINS}.tmp"
    mv "${ELEM_CODEX_PLUGINS}.tmp" "$ELEM_CODEX_PLUGINS"
    ;;
esac
STUB
cat >"${elem_stubs}/pi" <<'STUB'
#!/bin/bash
set -eu
agent_dir="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
case "${1:-} ${2:-}" in
'install npm:'*)
    package="${2#npm:}"
    case "$package" in
    @*/*@* | [!@]*@*) package="${package%@*}" ;;
    esac
    mkdir -p "${agent_dir}/npm/node_modules/${package}"
    printf '{}\n' >"${agent_dir}/npm/node_modules/${package}/package.json"
    ;;
'install git:'*)
    repo="${2#git:}"
    mkdir -p "${agent_dir}/git/${repo%@*}/.git"
    ;;
'list '* | 'install '*) ;;
*) echo "pi 1.0.0" ;;
esac
STUB
printf '#!/bin/bash\nexit 1\n' >"${elem_stubs}/curl"
ln -sf "$REAL_UV_BIN" "${elem_stubs}/uv"
chmod +x "${elem_stubs}/skills" "${elem_stubs}/claude" "${elem_stubs}/codex" \
    "${elem_stubs}/pi" "${elem_stubs}/curl"
elem_uv_cache="${UV_CACHE_DIR:-$("$REAL_UV_BIN" cache dir)}"
elem_uv_python="${UV_PYTHON_INSTALL_DIR:-$("$REAL_UV_BIN" python dir)}"

elem_prepare_home() {
    local home="$1" env_file="$2" repo="$3"
    mkdir -p "${home}/.local/bin" "${home}/.claude/plugins" "${home}/.codex" \
        "${home}/.pi/agent" "${home}/.agents/skills"
    ln -sf "${single_stubs}/mise" "${home}/.local/bin/mise"
    ln -sf "${elem_stubs}/codex" "${home}/.local/bin/codex"
    printf '#!/bin/sh\necho "v24.0.0"\n' >"${home}/.local/bin/node"
    chmod +x "${home}/.local/bin/node"
    ln -s "${home}/.agents/skills" "${home}/.pi/agent/skills"
    printf '{"plugins":{}}\n' >"${home}/.claude/plugins/installed_plugins.json"
    printf '{}\n' >"${home}/.claude/plugins/known_marketplaces.json"
    printf '{"installed":[]}\n' >"${home}.codex-plugins.json"
    printf '{"marketplaces":[]}\n' >"${home}.codex-markets.json"
    : >"${home}.claude.log"
    : >"${home}.codex.log"
    env HOME="$home" DOTFILES_ENV_FILE="$env_file" DOTFILES_DIR="$repo" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
        PATH="${home}/.local/bin:${elem_stubs}:${single_stubs}:${SMOKE_BASE_PATH}" \
        bash -c '
            source "$1/install.sh" &&
                update_managed_links >/dev/null &&
                configure_mise_env_profile >/dev/null
        ' _ "$repo"
}

elem_make() {
    local recipe="$1" home="$2" env_file="$3" log_file="$4" repo="$5" git_dir="$6"
    local calls_log="${home}.calls.log"
    env HOME="$home" \
        PATH="${home}/.local/bin:${elem_stubs}:${single_stubs}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls_log" \
        REAL_UV_BIN="$REAL_UV_BIN" \
        UV_CACHE_DIR="$elem_uv_cache" \
        UV_PYTHON_INSTALL_DIR="$elem_uv_python" \
        ELEM_SKILL_LOCK="${repo}/.agents/skill-lock.json" \
        ELEM_PLUGIN_MANIFEST="${repo}/.agents/plugin-manifest.json" \
        ELEM_CLAUDE_LOG="${home}.claude.log" \
        ELEM_CODEX_LOG="${home}.codex.log" \
        ELEM_CODEX_PLUGINS="${home}.codex-plugins.json" \
        ELEM_CODEX_MARKETS="${home}.codex-markets.json" \
        CODEX_PLUGIN_LIST_FILE="${home}.codex-plugins.json" \
        CODEX_MARKETPLACE_LIST_FILE="${home}.codex-markets.json" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
        DOTFILES_DIR="$git_dir" DOTFILES_ENV_FILE="$env_file" \
        UPDATE_SCRIPT="${repo}/scripts/update-local.sh" \
        INSTALL_SCRIPT="${repo}/install.sh" \
        STATE_PLAN="${repo}/scripts/state-plan.sh" \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${repo}/sync-agents.sh" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        "$MAKE_BIN" --no-print-directory -C "$repo" "$recipe" \
        >"$log_file" 2>&1
}

elem_expect_harnesses() {
    local home="$1" want="$2" skill="$3" plugin_spec="$4" mcp="$5"
    local -a found=()
    local root
    for root in "${home}/.agents/skills" "${home}/.claude/skills" \
        "${home}/.pi/agent/skills"; do
        [ ! -e "${root}/${skill}" ] || found+=("skill ${skill} in ${root}")
    done
    jq -e --arg spec "$plugin_spec" '.plugins | has($spec)' \
        "${home}/.claude/plugins/installed_plugins.json" >/dev/null &&
        found+=("Claude plugin ${plugin_spec}")
    jq -e --arg spec "$plugin_spec" '.enabledPlugins // {} | has($spec)' \
        "${home}/.claude/settings.json" >/dev/null 2>&1 &&
        found+=("Claude enabled plugin ${plugin_spec}")
    jq -e --arg spec "$plugin_spec" 'any(.installed[]; .pluginId == $spec)' \
        "${home}.codex-plugins.json" >/dev/null &&
        found+=("Codex plugin ${plugin_spec}")
    grep -F "[mcp_servers.${mcp}]" "${home}/.codex/config.toml" >/dev/null &&
        found+=("Codex MCP server ${mcp}")
    jq -e --arg mcp "$mcp" '.mcpServers | has($mcp)' "${home}/.claude.json" \
        >/dev/null 2>&1 && found+=("Claude MCP server ${mcp}")
    jq -e --arg mcp "$mcp" '.mcpServers | has($mcp)' "${home}/.agents/mcp.json" \
        >/dev/null 2>&1 && found+=("Pi MCP server ${mcp}")
    if [ "$want" = absent ] && [ "${#found[@]}" -gt 0 ]; then
        printf '  found: %s\n' "${found[@]}" >&2
        return 1
    fi
    if [ "$want" = present ] && [ "${#found[@]}" -ne 9 ]; then
        printf '  found only: %s\n' "${found[@]}" >&2
        return 1
    fi
}

case_screen_conditions() {
    # test_headless_linux_skips_screen_nodes_and_ssh_with_screen_updates_terminal
    local cdir="${tmp_dir}/case-screen"
    local calls="${cdir}/calls.log"
    local cond_env="${cdir}/conditions.env"
    local cond_home="${cdir}/cond-home"
    mkdir -p "${cond_home}/.local/bin"
    smoke_copy_tree "$base_git" "${cdir}/git"
    local checkout="${cdir}/git/checkout"
    git -C "$checkout" remote set-url origin "${cdir}/git/remote.git"
    write_env "$cond_env" 'DOTFILES_SELECTION=editors/vscode'
    ln -sf "${single_stubs}/mise" "${cond_home}/.local/bin/mise"
    printf '#!/bin/sh\necho "v24.0.0"\n' >"${cond_home}/.local/bin/node"
    chmod +x "${cond_home}/.local/bin/node"
    (
        export HOME="$cond_home" DOTFILES_ENV_FILE="$cond_env"
        export DOTFILES_PLATFORM=linux DOTFILES_SCREEN=no HAS_SUDO=true
        export PATH="${single_stubs}:${SMOKE_BASE_PATH}"
        # shellcheck source=/dev/null
        source "${DOTFILES_DIR}/install.sh"
        update_managed_links >/dev/null
        configure_mise_env_profile >/dev/null
    )
    [ ! -e "${cond_home}/.config/Code/User/settings.json" ] &&
        [ ! -L "${cond_home}/.config/Code/User/settings.json" ] ||
        fail "headless Linux linked screen-only editors/vscode/settings"
    HOME="$cond_home" \
        PATH="${cond_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" REAL_UV_BIN="$REAL_UV_BIN" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=no HAS_SUDO=true \
        DOTFILES_DIR="$repo_dir" DOTFILES_ENV_FILE="$cond_env" \
        STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${single_stubs}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        "$MAKE_BIN" --no-print-directory -C "$repo_dir" status \
        >"${cdir}/headless-status.log" 2>&1 || {
        cat "${cdir}/headless-status.log" >&2
        fail "headless Linux status failed"
    }
    expect_log_file "${cdir}/headless-status.log" \
        '[SKIP] conditions: JetBrains Mono Nerd, JetBrains Mono and FiraCode fonts (shell/terminal/fonts): needs a screen' \
        "headless status did not skip shell/terminal/fonts with needs a screen"
    expect_log_file "${cdir}/headless-status.log" \
        '[SKIP] links: .config/Code/User/settings.json (editors/vscode/settings): needs a screen' \
        "headless status did not skip editors/vscode/settings with needs a screen"
    expect_log_file "${cdir}/headless-status.log" \
        '[SKIP] links: .claude/CLAUDE.md (agents/config/claude): not selected' \
        "headless status did not distinguish not selected from condition_unmet"
    HOME="$cond_home" \
        PATH="${cond_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" REAL_UV_BIN="$REAL_UV_BIN" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=no HAS_SUDO=true \
        DOTFILES_DIR="$checkout" DOTFILES_ENV_FILE="$cond_env" \
        UPDATE_SCRIPT="${repo_dir}/scripts/update-local.sh" \
        INSTALL_SCRIPT="${repo_dir}/install.sh" \
        STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${single_stubs}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        "$MAKE_BIN" --no-print-directory -C "$repo_dir" sync \
        >"${cdir}/headless-sync.log" 2>&1 || {
        cat "${cdir}/headless-sync.log" >&2
        fail "headless Linux sync failed"
    }
    expect_log_file "${cdir}/headless-sync.log" \
        '[SKIP] conditions: JetBrains Mono Nerd, JetBrains Mono and FiraCode fonts (shell/terminal/fonts): needs a screen' \
        "headless sync did not skip shell/terminal/fonts with needs a screen"
    expect_log_file "${cdir}/headless-sync.log" '[RESULT] PASS' "headless sync did not pass"

    # With DOTFILES_SCREEN=yes over SSH (empty DISPLAY), shell/terminal updates normally.
    : >"$calls"
    mkdir -p "${cdir}/ssh-screen-home"
    SSH_CONNECTION="10.0.0.1 12345 10.0.0.2 22" SSH_TTY="/dev/pts/0" DISPLAY="" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes \
        HOME="${cdir}/ssh-screen-home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE=ssh-screen \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$cond_env" \
        DOTFILES_SKIP_SSH=true \
        "$MAKE_BIN" --no-print-directory -C "$fixture_dir" install \
        >"${cdir}/ssh-screen-install.log" 2>&1 || {
        cat "${cdir}/ssh-screen-install.log" >&2
        fail "screened SSH install failed"
    }
    grep -Fx 'step fonts' "$calls" >/dev/null ||
        fail "screened SSH install skipped shell/terminal/fonts"
    grep -Fx 'step terminal-colors' "$calls" >/dev/null ||
        fail "screened SSH install skipped shell/terminal/gnome-terminal"
    [ -L "${cdir}/ssh-screen-home/.config/Code/User/settings.json" ] ||
        fail "screened SSH install did not link editors/vscode/settings"
    echo "[INFO] conditions: headless Linux skips screen nodes; screened SSH updates terminal"
}

case_sudo_platform_retired_and_deps() {
    local cdir="${tmp_dir}/case-sudo-platform"
    local calls="${cdir}/calls.log"
    local nosudo_env="${cdir}/nosudo.env"
    local nosudo_home="${cdir}/nosudo-home"
    local nosudo_inv="${cdir}/nosudo-tools.json"
    local nosudo_mise="${cdir}/nosudo-mise"
    local nosudo_mise_log="${cdir}/nosudo-mise.log"
    mkdir -p "${nosudo_home}/.local/bin" "${cdir}/nosudo-mise-root/completions"
    smoke_copy_tree "$base_git" "${cdir}/git"
    local checkout="${cdir}/git/checkout"
    git -C "$checkout" remote set-url origin "${cdir}/git/remote.git"
    write_env "$nosudo_env" 'DOTFILES_SELECTION='
    jq '(.tools[] | select(.name == "gnupg")).commands = ["gpg-missing-fixture"]
        | (.tools[] | select(.name == "xclip")).commands = ["xclip-missing-fixture"]' \
        "${DOTFILES_DIR}/.agents/tool-versions.json" >"$nosudo_inv"
    : >"$nosudo_mise_log"
    cat >"$nosudo_mise" <<'STUB'
#!/bin/bash
printf 'mise %s\n' "$*" >>"$NOSUDO_MISE_LOG"
while [ "${1:-}" = "--cd" ]; do shift 2; done
case "${1:-}" in
which)
    if [ "${2:-}" = node ]; then
        printf '%s\n' "$HOME/.local/bin/node"
    fi
    exit 0
    ;;
env)
    if [ "${2:-}" = "--json" ]; then
        exit 1
    fi
    printf 'export PATH="%s:$PATH"\n' "$HOME/.local/bin"
    ;;
ls) exit 1 ;;
where) echo "$NOSUDO_MISE_ROOT" ;;
exec)
    shift
    [ "${1:-}" != "--" ] || shift
    case "${1:-}" in
    git | tldr) exit 0 ;;
    *) printf '#compdef %s v1\n' "$1" ;;
    esac
    ;;
*) exit 0 ;;
esac
STUB
    chmod +x "$nosudo_mise"
    printf '#compdef zoxide v1\n' >"${cdir}/nosudo-mise-root/completions/_zoxide"
    ln -sf "$nosudo_mise" "${nosudo_home}/.local/bin/mise"
    printf '#!/bin/sh\necho "v24.0.0"\n' >"${nosudo_home}/.local/bin/node"
    chmod +x "${nosudo_home}/.local/bin/node"
    (
        export HOME="$nosudo_home" DOTFILES_ENV_FILE="$nosudo_env"
        export DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false
        export PATH="${single_stubs}:${SMOKE_BASE_PATH}"
        # shellcheck source=/dev/null
        source "${DOTFILES_DIR}/install.sh"
        update_managed_links >/dev/null
        configure_mise_env_profile >/dev/null
    )
    local action recipe
    for action in install update; do
        : >"$nosudo_mise_log"
        HOME="$nosudo_home" \
            PATH="${nosudo_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
            TOOL_INVENTORY="$nosudo_inv" \
            MISE_BIN="$nosudo_mise" \
            NOSUDO_MISE_LOG="$nosudo_mise_log" \
            NOSUDO_MISE_ROOT="${cdir}/nosudo-mise-root" \
            DOTFILES_ENV_FILE="$nosudo_env" \
            DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
            DOTFILES_RUNNER=make \
            "${DOTFILES_DIR}/scripts/core-tools.sh" "$action" \
            >"${cdir}/nosudo-${action}.log" 2>&1 || {
            cat "${cdir}/nosudo-${action}.log" >&2
            fail "no-sudo core-tools ${action} failed"
        }
        grep -Eq '^\[SKIP\] gnupg \(cli/utils/gnupg\): needs sudo \(run: sudo .+ gnupg2?\)$' \
            "${cdir}/nosudo-${action}.log" ||
            fail "no-sudo ${action} did not print admin command for gnupg"
        grep -Eq '^\[SKIP\] xclip \(cli/utils/xclip\): needs sudo \(run: sudo .+ xclip\)$' \
            "${cdir}/nosudo-${action}.log" ||
            fail "no-sudo ${action} did not print admin command for xclip"
        grep -Fq 'fzf' "$nosudo_mise_log" ||
            fail "no-sudo ${action} did not still process non-sudo tools"
    done
    # HAS_SUDO=false wins over the CORE_TOOLS_HAS_SUDO test seam, as in resolve.
    local nosudo_sudo_dir="${cdir}/nosudo-sudo"
    mkdir -p "$nosudo_sudo_dir"
    printf '#!/bin/sh\necho "sudo $*" >>"%s/calls"\nexit 1\n' "$nosudo_sudo_dir" \
        >"${nosudo_sudo_dir}/sudo"
    chmod +x "${nosudo_sudo_dir}/sudo"
    HOME="$nosudo_home" \
        PATH="${nosudo_sudo_dir}:${nosudo_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
        TOOL_INVENTORY="$nosudo_inv" \
        MISE_BIN="$nosudo_mise" \
        NOSUDO_MISE_LOG="$nosudo_mise_log" \
        NOSUDO_MISE_ROOT="${cdir}/nosudo-mise-root" \
        DOTFILES_ENV_FILE="$nosudo_env" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
        CORE_TOOLS_HAS_SUDO=true DOTFILES_RUNNER=make \
        "${DOTFILES_DIR}/scripts/core-tools.sh" install \
        >"${cdir}/nosudo-seam.log" 2>&1 || {
        cat "${cdir}/nosudo-seam.log" >&2
        fail "core-tools install failed with conflicting sudo settings"
    }
    [ ! -e "${nosudo_sudo_dir}/calls" ] ||
        fail "core-tools ran sudo although HAS_SUDO=false: $(cat "${nosudo_sudo_dir}/calls")"
    expect_log_file "${cdir}/nosudo-seam.log" '[SKIP] gnupg (cli/utils/gnupg): needs sudo' \
        "core-tools did not skip gnupg with conflicting sudo settings"
    for recipe in sync upgrade; do
        HOME="$nosudo_home" \
            PATH="${nosudo_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
            CALLS_LOG="$calls" REAL_UV_BIN="$REAL_UV_BIN" \
            TOOL_INVENTORY="$nosudo_inv" \
            MISE_BIN="$nosudo_mise" \
            NOSUDO_MISE_LOG="$nosudo_mise_log" \
            NOSUDO_MISE_ROOT="${cdir}/nosudo-mise-root" \
            DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
            DOTFILES_DIR="$checkout" DOTFILES_ENV_FILE="$nosudo_env" \
            UPDATE_SCRIPT="${repo_dir}/scripts/update-local.sh" \
            INSTALL_SCRIPT="${repo_dir}/install.sh" \
            STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
            CORE_TOOLS="${repo_dir}/scripts/core-tools.sh" \
            SYNC_AGENTS="${single_stubs}/sync-agents" \
            AGENT_TOOLS="${stub_dir}/agent-tools" \
            "$MAKE_BIN" --no-print-directory -C "$repo_dir" "$recipe" \
            >"${cdir}/nosudo-${recipe}.log" 2>&1 || {
            cat "${cdir}/nosudo-${recipe}.log" >&2
            fail "no-sudo ${recipe} failed"
        }
        grep -Eq 'gnupg \(cli/utils/gnupg\): needs sudo \(run: sudo .+ gnupg2?\)' \
            "${cdir}/nosudo-${recipe}.log" ||
            fail "no-sudo ${recipe} did not print admin command for gnupg"
        grep -Eq 'xclip \(cli/utils/xclip\): needs sudo \(run: sudo .+ xclip\)' \
            "${cdir}/nosudo-${recipe}.log" ||
            fail "no-sudo ${recipe} did not print admin command for xclip"
        expect_log_file "${cdir}/nosudo-${recipe}.log" '[RESULT] PASS' "no-sudo ${recipe} did not pass"
    done
    echo "[INFO] conditions: HAS_SUDO=false skips sudo nodes with admin command and continues"

    # test_platform_nodes_skip_on_other_platform
    local platform_env="${cdir}/platform.env"
    write_env "$platform_env" 'DOTFILES_SELECTION=apps'
    platform_status() {
        HOME="$nosudo_home" \
            PATH="${nosudo_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
            CALLS_LOG="$calls" REAL_UV_BIN="$REAL_UV_BIN" \
            DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
            DOTFILES_DIR="$repo_dir" DOTFILES_ENV_FILE="${2:-$platform_env}" \
            STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
            CORE_TOOLS="${stub_dir}/core-tools" \
            SYNC_AGENTS="${single_stubs}/sync-agents" \
            AGENT_TOOLS="${stub_dir}/agent-tools" \
            "$MAKE_BIN" --no-print-directory -C "$repo_dir" status \
            >"${cdir}/$1.log" 2>&1
    }
    platform_status platform-status || {
        cat "${cdir}/platform-status.log" >&2
        fail "Linux platform status failed"
    }
    expect_log_file "${cdir}/platform-status.log" \
        '[SKIP] conditions: Ghostty config (shell/terminal/ghostty): macOS only' \
        "Linux status did not skip darwin-only Ghostty config with macOS only"
    expect_log_file "${cdir}/platform-status.log" \
        '[SKIP] conditions: Ghostty (apps/dev/ghostty): macOS only' \
        "Linux status did not skip darwin-only apps/dev/ghostty with macOS only"
    reject_log_file "${cdir}/platform-status.log" '.config/ghostty/config' \
        "Linux status planned a Linux Ghostty link"
    echo "[INFO] conditions: platform-only nodes skip with platform reason and no Linux Ghostty link"

    # test_linux_ghostty_link_from_an_earlier_setup_is_reported_and_removed
    local retired_link="${nosudo_home}/.config/ghostty/config"
    mkdir -p "${retired_link%/*}"
    ln -s "${repo_dir}/config/ghostty/config.ghostty" "$retired_link"
    platform_status retired-status || true
    expect_log_file "${cdir}/retired-status.log" \
        '[UPDATE] links: Retired links to remove: ~/.config/ghostty/config' \
        "Linux status did not report the Ghostty link of an earlier setup"
    platform_apply_links() {
        HOME="$nosudo_home" DOTFILES_ENV_FILE="$platform_env" \
            DOTFILES_DIR="$repo_dir" \
            DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
            PATH="${nosudo_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
            bash -c 'source "$1/install.sh" && update_managed_links' _ "$repo_dir" \
            >"${cdir}/$1.log" 2>&1
    }
    platform_apply_links retired-apply || {
        cat "${cdir}/retired-apply.log" >&2
        fail "applying managed links failed"
    }
    [ ! -e "$retired_link" ] && [ ! -L "$retired_link" ] ||
        fail "applying managed links kept the Ghostty link of an earlier setup"
    expect_log_file "${cdir}/retired-apply.log" "[INFO] Removed retired link: ${retired_link}" \
        "applying managed links did not name the removed Ghostty link"
    platform_status retired-status-after || {
        cat "${cdir}/retired-status-after.log" >&2
        fail "Linux status failed after the retired link was removed"
    }
    reject_log_file "${cdir}/retired-status-after.log" 'Retired links' \
        "Linux status still reported a removed retired link"
    ln -s "${cdir}/my-ghostty-config" "$retired_link"
    platform_apply_links retired-apply-user || {
        cat "${cdir}/retired-apply-user.log" >&2
        fail "applying managed links failed with a user Ghostty link"
    }
    [ -L "$retired_link" ] ||
        fail "applying managed links removed a Ghostty link that the user owns"
    rm -f "$retired_link"
    echo "[INFO] links: a Linux Ghostty link from an earlier setup is reported, then removed"

    # Dependency enforcement (#111).
    local deps_env="${cdir}/dependencies.env"
    write_env "$deps_env" 'DOTFILES_SELECTION=editors/vscode'
    platform_status deps-status "$deps_env" || true
    expect_log_file "${cdir}/deps-status.log" \
        '[SKIP] dependencies: VS Code extensions (editors/vscode/extensions): requires apps/dev/vscode' \
        "status did not skip editors/vscode/extensions with requires apps/dev/vscode"
    write_env "$deps_env" 'DOTFILES_SELECTION=editors/vscode,apps/dev/vscode'
    platform_status deps-status-app "$deps_env" || true
    reject_log_file "${cdir}/deps-status-app.log" 'editors/vscode/extensions' \
        "status skipped editors/vscode/extensions although apps/dev/vscode is selected"
    echo "[INFO] dependencies: VS Code extensions skip with requires apps/dev/vscode until it is selected"
}

case_excluded_elements() {
    # test_excluded_skill_plugin_and_mcp_are_omitted_across_harnesses
    local cdir="${tmp_dir}/case-elem-excl"
    local elem_home="${cdir}/elem-home"
    local elem_env="${cdir}/elem.env"
    mkdir -p "$cdir"
    smoke_copy_tree "$base_git" "${cdir}/git"
    local checkout="${cdir}/git/checkout"
    git -C "$checkout" remote set-url origin "${cdir}/git/remote.git"
    write_env "$elem_env" "DOTFILES_SELECTION=${elem_selection},${elem_exclusions}"
    elem_prepare_home "$elem_home" "$elem_env" "$DOTFILES_DIR"
    local remote_plugin_id remote_cache skill_root mcp_config category
    remote_plugin_id="$(jq -r '
        [.plugins[] | select(.codex != null and .claude != null) | .codex] | .[0]
    ' "$elem_manifest")"
    remote_cache="${elem_home}/.codex/plugins/cache/openai-curated-remote/remote-fixture"
    mkdir -p "$remote_cache"
    jq -n --arg id "$remote_plugin_id" '{remote_plugin_id: $id}' \
        >"${remote_cache}/.codex-remote-plugin-install.json"
    elem_make sync "$elem_home" "$elem_env" "${cdir}/elem-sync.log" "$DOTFILES_DIR" "$checkout" || {
        cat "${cdir}/elem-sync.log" >&2
        fail "element-level agent sync failed"
    }
    expect_log_file "${cdir}/elem-sync.log" "[SKIP] skills: ${excl_skill_name} (${excl_skill_path}): not selected" \
        "element sync did not print excluded skill path and not selected"
    expect_log_file "${cdir}/elem-sync.log" "[SKIP] plugins: ${excl_plugin_name} (${excl_plugin_path}): not selected" \
        "element sync did not print excluded plugin path and not selected"
    expect_log_file "${cdir}/elem-sync.log" "[SKIP] mcp: ${excl_mcp_name} (${excl_mcp_path}): not selected" \
        "element sync did not print excluded MCP path and not selected"
    expect_log_file "${cdir}/elem-sync.log" '[RESULT] PASS' "element sync did not pass"
    elem_expect_harnesses "$elem_home" absent "$excl_skill_name" \
        "$excl_plugin_spec" "$excl_mcp_name" ||
        fail "element sync installed an excluded element"
    for skill_root in "${elem_home}/.agents/skills" "${elem_home}/.claude/skills" \
        "${elem_home}/.pi/agent/skills"; do
        [ ! -e "${skill_root}/${excl_author_skill}" ] ||
            fail "excluded author skill ${excl_author_skill} present in ${skill_root}"
        [ -e "${skill_root}/${kept_skill_name}/SKILL.md" ] ||
            fail "selected skill ${kept_skill_name} missing from ${skill_root}"
    done
    jq -e --arg spec "$kept_plugin_spec" '.enabledPlugins | has($spec)' \
        "${elem_home}/.claude/settings.json" >/dev/null ||
        fail "selected plugin ${kept_plugin_spec} missing from Claude settings.json"
    grep -F "[mcp_servers.${kept_mcp_name}]" "${elem_home}/.codex/config.toml" >/dev/null ||
        fail "selected MCP server ${kept_mcp_name} missing from Codex config.toml"
    for mcp_config in "${elem_home}/.claude.json" "${elem_home}/.agents/mcp.json"; do
        jq -e --arg m "$kept_mcp_name" '.mcpServers | has($m)' "$mcp_config" >/dev/null ||
            fail "selected MCP server ${kept_mcp_name} missing from ${mcp_config}"
    done
    if grep -F "$excl_plugin_name" "${elem_home}.claude.log" "${elem_home}.codex.log" \
        >/dev/null; then
        fail "excluded plugin ${excl_plugin_name} was installed in Claude or Codex"
    fi

    elem_make status "$elem_home" "$elem_env" "${cdir}/elem-status.log" "$DOTFILES_DIR" "$DOTFILES_DIR" || {
        cat "${cdir}/elem-status.log" >&2
        fail "element-level status failed"
    }
    expect_log_file "${cdir}/elem-status.log" "[SKIP] skills: ${excl_skill_name} (${excl_skill_path}): not selected" \
        "element status did not skip excluded skill with path"
    expect_log_file "${cdir}/elem-status.log" "[SKIP] plugins: ${excl_plugin_name} (${excl_plugin_path}): not selected" \
        "element status did not skip excluded plugin with path"
    expect_log_file "${cdir}/elem-status.log" "[SKIP] mcp: ${excl_mcp_name} (${excl_mcp_path}): not selected" \
        "element status did not skip excluded MCP with path"
    for category in skills plugins mcp; do
        reject_log_file "${cdir}/elem-status.log" "[UPDATE] ${category}:" \
            "status reported ${category} drift right after sync"
        reject_log_file "${cdir}/elem-status.log" "[EXPORT] ${category}:" \
            "status reported ${category} local additions right after sync"
    done
    echo "[INFO] elements: excluded skill, author, plugin, and MCP omitted across Claude, Codex, and Pi"
}

case_newly_excluded_elements() {
    # test_newly_excluded_elements_leave_every_harness_and_status_reports_them
    local cdir="${tmp_dir}/case-drop"
    local drop_home="${cdir}/drop-home"
    local drop_env="${cdir}/drop.env"
    mkdir -p "$cdir"
    smoke_copy_tree "$base_git" "${cdir}/git"
    local checkout="${cdir}/git/checkout"
    git -C "$checkout" remote set-url origin "${cdir}/git/remote.git"
    write_env "$drop_env" "DOTFILES_SELECTION=${elem_selection}"
    elem_prepare_home "$drop_home" "$drop_env" "$DOTFILES_DIR"
    elem_make sync "$drop_home" "$drop_env" "${cdir}/drop-sync-1.log" "$DOTFILES_DIR" "$checkout" || {
        cat "${cdir}/drop-sync-1.log" >&2
        fail "sync before the exclusion failed"
    }
    elem_expect_harnesses "$drop_home" present "$excl_skill_name" \
        "$excl_plugin_spec" "$excl_mcp_name" ||
        fail "sync before the exclusion did not install the test elements everywhere"
    write_env "$drop_env" "DOTFILES_SELECTION=${elem_selection},${elem_exclusions}"
    elem_make status "$drop_home" "$drop_env" "${cdir}/drop-status-1.log" "$DOTFILES_DIR" "$DOTFILES_DIR" ||
        true
    expect_log_file "${cdir}/drop-status-1.log" "[UPDATE] skills:" \
        "status did not report an installed excluded skill"
    expect_log_file "${cdir}/drop-status-1.log" "not selected: ${excl_skill_name}" \
        "status did not name the installed excluded skill"
    expect_log_file "${cdir}/drop-status-1.log" "[UPDATE] plugins:" \
        "status did not report an installed excluded plugin"
    expect_log_file "${cdir}/drop-status-1.log" "not selected: ${excl_plugin_name}" \
        "status did not name the installed excluded plugin"
    expect_log_file "${cdir}/drop-status-1.log" "[UPDATE] mcp:" \
        "status did not report an installed excluded MCP server"
    expect_log_file "${cdir}/drop-status-1.log" "not selected: ${excl_mcp_name}" \
        "status did not name the installed excluded MCP server"
    local category
    for category in skills plugins mcp; do
        reject_log_file "${cdir}/drop-status-1.log" "[EXPORT] ${category}:" \
            "status offered excluded ${category} for export"
    done
    elem_make sync "$drop_home" "$drop_env" "${cdir}/drop-sync-2.log" "$DOTFILES_DIR" "$checkout" || {
        cat "${cdir}/drop-sync-2.log" >&2
        fail "sync after the exclusion failed"
    }
    elem_expect_harnesses "$drop_home" absent "$excl_skill_name" \
        "$excl_plugin_spec" "$excl_mcp_name" ||
        fail "sync after the exclusion left an excluded element in a harness"
    elem_make status "$drop_home" "$drop_env" "${cdir}/drop-status-2.log" "$DOTFILES_DIR" "$DOTFILES_DIR" || {
        cat "${cdir}/drop-status-2.log" >&2
        fail "status after removing the excluded elements failed"
    }
    for category in skills plugins mcp; do
        reject_log_file "${cdir}/drop-status-2.log" "[UPDATE] ${category}:" \
            "status still reported ${category} drift after sync removed it"
    done
    echo "[INFO] elements: newly excluded skill, plugin, and MCP leave every harness; status reports them first"
}

case_excluding_codex_harness() {
    # test_excluding_codex_harness_skips_codex_config_skills_plugins_and_mcp
    local cdir="${tmp_dir}/case-nocodex"
    local nocodex_home="${cdir}/nocodex-home"
    local nocodex_env="${cdir}/nocodex.env"
    mkdir -p "$cdir"
    smoke_copy_tree "$base_git" "${cdir}/git"
    local checkout="${cdir}/git/checkout"
    git -C "$checkout" remote set-url origin "${cdir}/git/remote.git"
    write_env "$nocodex_env" 'DOTFILES_SELECTION="agents,-agents/harness/codex"'
    elem_prepare_home "$nocodex_home" "$nocodex_env" "$DOTFILES_DIR"
    rm -rf "${nocodex_home}/.codex" "${nocodex_home}/.local/bin/codex"
    printf '#!/bin/sh\necho "gnhf 1.0.0"\n' >"${nocodex_home}/.local/bin/gnhf"
    chmod +x "${nocodex_home}/.local/bin/gnhf"
    mkdir -p "${nocodex_home}/.claude/hooks"
    printf '#!/bin/sh\n' >"${nocodex_home}/.claude/hooks/herdr-agent-state.sh"
    elem_make sync "$nocodex_home" "$nocodex_env" "${cdir}/nocodex-sync.log" "$DOTFILES_DIR" "$checkout" || {
        cat "${cdir}/nocodex-sync.log" >&2
        fail "sync without the Codex harness failed"
    }
    expect_log_file "${cdir}/nocodex-sync.log" '[RESULT] PASS' "sync without the Codex harness did not pass"
    if [ -e "${nocodex_home}/.codex" ] || [ -L "${nocodex_home}/.codex" ]; then
        find "${nocodex_home}/.codex" >&2
        fail "sync without the Codex harness created Codex config, plugin, MCP or skill targets"
    fi
    [ ! -s "${nocodex_home}.codex.log" ] || {
        cat "${nocodex_home}.codex.log" >&2
        fail "sync without the Codex harness ran the Codex CLI"
    }
    jq -r '.skills | keys[]' "${DOTFILES_DIR}/.agents/skill-lock.json" | sort \
        >"${cdir}/nocodex-skills.txt"
    local skill_root codex_plugin_path row category
    for skill_root in "${nocodex_home}/.agents/skills" "${nocodex_home}/.claude/skills" \
        "${nocodex_home}/.pi/agent/skills"; do
        find -L "$skill_root" -mindepth 2 -maxdepth 2 -name SKILL.md |
            awk -F / '{ print $(NF - 1) }' | sort >"${cdir}/nocodex-actual.txt"
        cmp -s "${cdir}/nocodex-skills.txt" "${cdir}/nocodex-actual.txt" || {
            diff "${cdir}/nocodex-skills.txt" "${cdir}/nocodex-actual.txt" >&2 || true
            fail "sync without the Codex harness did not keep every skill in ${skill_root}"
        }
    done
    elem_make status "$nocodex_home" "$nocodex_env" "${cdir}/nocodex-status.log" "$DOTFILES_DIR" "$DOTFILES_DIR" || {
        cat "${cdir}/nocodex-status.log" >&2
        fail "status without the Codex harness failed"
    }
    codex_plugin_path="$(jq -r '
        [.nodes[] | select(.plugin != null and
            (.path | startswith("agents/plugins/openai-curated/")))] | .[0].path
    ' "$elem_tree")"
    for row in \
        '[SKIP] settings:codex: Codex settings (agents/config/codex): requires agents/harness/codex' \
        '[SKIP] links: .codex/AGENTS.md (agents/config/codex): requires agents/harness/codex' \
        '[SKIP] mcp: Codex MCP (agents/harness/codex): not selected' \
        '[SKIP] plugins: Codex plugins (agents/harness/codex): not selected' \
        "[SKIP] plugins: ${codex_plugin_path##*/} (${codex_plugin_path}): requires agents/harness/codex"; do
        expect_log_file "${cdir}/nocodex-status.log" "$row" "status did not report the excluded Codex harness"
    done
    for category in skills plugins mcp settings:claude settings:pi; do
        reject_log_file "${cdir}/nocodex-status.log" "[UPDATE] ${category}:" \
            "status reported ${category} drift right after sync without Codex"
    done
    [ ! -e "${nocodex_home}/.codex" ] || fail "status without the Codex harness created ~/.codex"
    echo "[INFO] harness: excluding Codex skips its config, skills, plugins and MCP; Claude and Pi keep skills"
}

case_new_author_skill() {
    # test_new_skill_under_selected_author_installs_on_next_sync_and_upgrade
    local cdir="${tmp_dir}/case-author"
    local author_pub="${cdir}/author-pub"
    local author_client="${cdir}/author-client"
    local author_home="${cdir}/author-home"
    local author_env="${cdir}/author.env"
    mkdir -p "$author_pub"
    "$DOTFILES_PYTHON" - "$DOTFILES_DIR" "$author_pub" <<'PY'
import os, shutil, subprocess, sys
from pathlib import Path
root, dst_root = Path(sys.argv[1]), Path(sys.argv[2])
raw = subprocess.check_output(
    ["git", "-C", str(root), "ls-files", "-z", "--cached", "--others", "--exclude-standard"]
)
for entry in raw.split(b"\0"):
    if not entry:
        continue
    rel = entry.decode("utf-8", errors="surrogateescape")
    src = root / rel
    if not src.exists() and not src.is_symlink():
        continue
    if src.is_dir() and not src.is_symlink():
        continue
    dst = dst_root / rel
    dst.parent.mkdir(parents=True, exist_ok=True)
    if src.is_symlink():
        os.symlink(os.readlink(src), dst)
    else:
        shutil.copy2(src, dst)
PY
    smoke_git_fixture_clone "$git_id_template" "$author_pub"
    git -C "$author_pub" add -A
    git -C "$author_pub" commit --quiet -m "test: initial full dotfiles checkout"
    git clone --quiet "$author_pub" "$author_client"
    write_env "$author_env" \
        "DOTFILES_SELECTION=${skill_author_branch},agents/harness/claude-code,agents/harness/pi"
    cp "$author_env" "${cdir}/author-before.env"
    elem_prepare_home "$author_home" "$author_env" "$author_client"
    elem_make sync "$author_home" "$author_env" "${cdir}/author-sync-1.log" \
        "$author_client" "$author_client" || {
        cat "${cdir}/author-sync-1.log" >&2
        fail "initial author sync failed"
    }
    [ -f "${author_home}/.agents/skills/${kept_skill_name}/SKILL.md" ] ||
        fail "initial author sync did not install ${kept_skill_name}"
    [ ! -e "${author_home}/.agents/skills/${excl_author_skill}" ] ||
        fail "initial author sync installed other author's skill ${excl_author_skill}"

    author_publish_skill() {
        local name="$1"
        jq --arg from "$kept_skill_name" --arg name "$name" '
            .skills[$name] = (.skills[$from] |
                .skillPath |= (split("/") | .[:-2] + [$name, "SKILL.md"] | join("/")))
        ' "${author_pub}/.agents/skill-lock.json" >"${author_pub}/.agents/skill-lock.json.tmp"
        mv "${author_pub}/.agents/skill-lock.json.tmp" "${author_pub}/.agents/skill-lock.json"
        git -C "$author_pub" commit --quiet -am "test: add skill ${name}"
    }
    author_expect_skill() {
        local name="$1" recipe="$2" skill_root
        for skill_root in "${author_home}/.agents/skills" "${author_home}/.claude/skills" \
            "${author_home}/.pi/agent/skills"; do
            [ -f "${skill_root}/${name}/SKILL.md" ] ||
                fail "${recipe} did not install new author skill ${name} in ${skill_root}"
        done
    }
    author_publish_skill author-new-sync-fixture
    elem_make sync "$author_home" "$author_env" "${cdir}/author-sync-2.log" \
        "$author_client" "$author_client" || {
        cat "${cdir}/author-sync-2.log" >&2
        fail "follow-up author sync failed"
    }
    expect_log_file "${cdir}/author-sync-2.log" '[RESULT] PASS' "follow-up author sync did not pass"
    author_expect_skill author-new-sync-fixture sync
    author_publish_skill author-new-upgrade-fixture
    elem_make upgrade "$author_home" "$author_env" "${cdir}/author-upgrade.log" \
        "$author_client" "$author_client" || {
        cat "${cdir}/author-upgrade.log" >&2
        fail "author upgrade failed"
    }
    author_expect_skill author-new-upgrade-fixture upgrade
    cmp -s "${cdir}/author-before.env" "$author_env" ||
        fail "sync or upgrade edited DOTFILES_SELECTION to install a new author skill"
    echo "[INFO] elements: new skill under selected author installs on next sync and upgrade"
}

smoke_parallel_init "${tmp_dir}/parallel" 6
smoke_parallel_add "screen-conditions" case_screen_conditions
smoke_parallel_add "sudo-platform-retired-deps" case_sudo_platform_retired_and_deps
smoke_parallel_add "excluded-elements" case_excluded_elements
smoke_parallel_add "newly-excluded-elements" case_newly_excluded_elements
smoke_parallel_add "excluding-codex-harness" case_excluding_codex_harness
smoke_parallel_add "new-author-skill" case_new_author_skill
smoke_parallel_wait

echo "[INFO] Install group conditions and elements smoke test passed"
