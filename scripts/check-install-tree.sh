#!/bin/bash
# Verify install-tree.toml matches all inventories and generated artifacts.
set -euo pipefail

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tree_script="${DOTFILES_DIR}/scripts/install-tree.py"
# Real tools before mise shims, which fail under the scratch HOME below. A commit
# hook gets the caller's PATH, not the one that scripts/test.sh prepares.
# shellcheck source=scripts/host-tools.sh
source "$DOTFILES_DIR/scripts/host-tools.sh"

run_tree() {
    if [ -n "${DOTFILES_PYTHON:-}" ] && [ -x "$DOTFILES_PYTHON" ]; then
        "$DOTFILES_PYTHON" "$tree_script" "$@"
    else
        uv run --no-project --script "$tree_script" "$@"
    fi
}

run_tree check
run_tree generate links --check
run_tree generate brewfile --check
env -i PATH="$PATH" bash "$DOTFILES_DIR/scripts/check-cli.sh"

# Exercise real planning and deployment without touching the user's checkout or HOME.
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
# Keep the uv cache: the scratch HOME has none.
UV_CACHE_DIR="$(uv cache dir)"
UV_PYTHON_INSTALL_DIR="$(uv python dir)"
export UV_CACHE_DIR UV_PYTHON_INSTALL_DIR
export HOME="$scratch/home" DOTFILES_ENV_FILE="$scratch/env"
# Validate the complete proposed lock, including removal-only exports.
(
    source "$DOTFILES_DIR/scripts/groups.sh"
    source "$DOTFILES_DIR/scripts/agents/common.sh"
    export HOME="$scratch/skill-export" QUIET=false
    export AGENT_SKILLS_DIR="$HOME/.agents/skills"
    source "$DOTFILES_DIR/scripts/agents/skills.sh"
    SKILL_LOCK_REPO="$DOTFILES_DIR/.agents/skill-lock.json"
    candidate="$scratch/candidate.json"
    # Derive membership from the tree instead of pinning a particular author.
    run_tree json | jq '[.nodes[] | select(.skill)] | group_by(.parent)' >"$scratch/authors"
    jq --slurpfile authors "$scratch/authors" '
        del(.skills[$authors[0][0][].skill])
    ' "$SKILL_LOCK_REPO" >"$candidate"
    if preflight_skill_candidate "$candidate" 2>"$scratch/error"; then
        echo 'Export accepted an empty skill author branch' >&2
        exit 1
    fi
    grep -q 'no skill has this author' "$scratch/error"

    # A new author must fail before any upstream download or checkout write.
    export SKILL_LOCK_LIVE="$HOME/.agents/.skill-lock.json"
    mkdir -p "$AGENT_SKILLS_DIR/new-skill"
    touch "$AGENT_SKILLS_DIR/new-skill/SKILL.md"
    printf '%s\n' '{"skills":{"new-skill":{"source":"new-author/test","sourceType":"github",
        "sourceUrl":"https://github.com/new-author/test","skillPath":"skills/new-skill/SKILL.md"}}}' >"$SKILL_LOCK_LIVE"
    cp "$SKILL_LOCK_REPO" "$scratch/base.json"
    if SKILL_LOCK_REPO="$scratch/base.json" bash "$DOTFILES_DIR/sync-agents.sh" skills-export 2>"$scratch/error"; then
        echo 'Export accepted an undeclared skill author' >&2
        exit 1
    fi
    grep -q 'declare agents/skills/new-author' "$scratch/error"
    cmp "$SKILL_LOCK_REPO" "$scratch/base.json"

    jq --slurpfile authors "$scratch/authors" '
        del(.skills[($authors[0] | map(select(length > 1)) | first)[0].skill])
    ' "$SKILL_LOCK_REPO" >"$candidate"
    preflight_skill_candidate "$candidate"
)
# Turning a managed Codex server off is a local choice, not drift.
(
    source "$DOTFILES_DIR/scripts/agents/common.sh"
    source "$DOTFILES_DIR/scripts/agents/mcp.sh"
    export MCP_SERVERS="$scratch/servers.json" AGENT_RUNTIMES=codex codex_plan
    CODEX_CONFIG="$scratch/codex.toml"
    excluded_agent_json() { echo '[]'; }
    printf '{"shared":{"type":"stdio","command":"shared"}}' >"$MCP_SERVERS"
    printf '[mcp_servers.%s]\ncommand = "%s"\nenabled = false\n' \
        shared shared local local >"$CODEX_CONFIG"
    codex_plan="$(uv run --quiet --no-project --script "$DOTFILES_DIR/scripts/codex-toml.py" \
        plan "$CODEX_CONFIG" /dev/null "$MCP_SERVERS" "$scratch")"
    [[ "$(cmd_mcp_plan)" == PASS* ]]
    # The Codex CLI reports the same servers in its own format.
    unset codex_plan
    codex() {
        jq -n '["shared", "local"] | map({name: ., enabled: false,
            transport: {type: "stdio", command: ., args: []}})'
    }
    [ "$(collect_codex_mcp | jq -r .name)" = shared ]
)
# A token in a server definition must keep that server out of the repository.
(
    source "$DOTFILES_DIR/scripts/agents/common.sh"
    source "$DOTFILES_DIR/scripts/agents/mcp.sh"
    export MCP_SERVERS="$DOTFILES_DIR/.agents/mcp-servers.json"
    jq -c 'to_entries[] | {name: .key, server: .value}' "$MCP_SERVERS" >"$scratch/rows"
    jq -nc '
        (["--header", "Authorization: Bearer EXAMPLE"], ["--header=Authorization: Basic EXAMPLE"],
         ["Authorization:", "EXAMPLE"], ["bearer EXAMPLE"], ["--token", "EXAMPLE"],
         ["--token=EXAMPLE"], ["GITHUB_TOKEN=EXAMPLE"], ["--api-key", "EXAMPLE"],
         ["https://example.com/mcp?token=EXAMPLE"] |
         {name: "secret", server: {type: "stdio", command: "npx", args: .}}),
        ("token", "api_key", "access_token" |
         {name: "secret", server: {type: "http", url: "https://example.com/mcp?\(.)=EXAMPLE"}}),
        (["-y", "token-counter@latest"], ["--max-tokens", "5"], ["bearer-docs"] |
         {name: "plain", server: {type: "stdio", command: "npx", args: .}})
    ' >>"$scratch/rows"
    classify_mcp_rows "$scratch/rows" "$scratch/classified"
    jq -ces 'map(select(.portable == (.name == "secret"))) | if . == [] then true else ., false end' \
        "$scratch/classified"
) >&2
# Drop retired servers on sync without exporting them first.
(
    source "$DOTFILES_DIR/scripts/agents/common.sh"
    source "$DOTFILES_DIR/scripts/agents/mcp.sh"
    export MCP_SERVERS="$DOTFILES_DIR/.agents/mcp-servers.json"
    export AGENT_RUNTIMES="pi claude"
    PI_MCP_CONFIG="$scratch/pi.json"
    CLAUDE_USER_CONFIG="$scratch/claude.json"
    log_info() { :; }
    for config in "$PI_MCP_CONFIG" "$CLAUDE_USER_CONFIG"; do
        printf '%s\n' '{"mcpServers":{"playwright":{"type":"stdio","command":"npx"},"garmin-givemydata":{"type":"stdio","command":"uvx"},"local":{"type":"stdio","command":"local"}}}' >"$config"
    done
    build_mcp_candidate "$scratch/export.json" true
    sync_pi_mcp_config
    sync_claude_mcp_config
    for config in "$scratch/export.json" "$PI_MCP_CONFIG" "$CLAUDE_USER_CONFIG"; do
        jq -e '(.mcpServers // .) | .garmin and .local and
            (has("garmin-givemydata") or has("playwright") | not)' "$config" >/dev/null
    done
    printf '[mcp_servers.%s]\ncommand = "%s"\n' playwright npx local local >"$scratch/retired.toml"
    codex_retired() {
        uv run --quiet --no-project --script "$DOTFILES_DIR/scripts/codex-toml.py" \
            "$1" "$scratch/retired.toml" /dev/null "$MCP_SERVERS" "$scratch"
    }
    codex_retired plan | jq -e '.settings == 2' >/dev/null
    codex_retired install
    codex_retired plan | jq -e '.settings == 0 and
        ([.mcp[].name] | index("local") and index("garmin") and (index("playwright") | not))' >/dev/null
)
# A model chosen in Codex must warn without making sync replace it.
python3 - "$DOTFILES_DIR/scripts/codex-toml.py" <<'PYTHON'
import runpy
import sys
from pathlib import Path

plan = runpy.run_path(sys.argv[1])["plan_state"]
repo = {"model": "a", "model_reasoning_effort": "low"}
home = Path("/nonexistent")
changed = plan("config", {**repo, "model": "b"}, dict(repo), home, {})
assert changed["settings"] == 0, changed
assert changed["modelDrift"] == ["model b, repo a"], changed
assert "modelDrift" not in plan("config", dict(repo), dict(repo), home, {})
PYTHON
# Setup must leave every category that is off as it is.
(
    export HOME="$scratch/off" PATH="$scratch/off/bin:$PATH"
    mkdir -p "$HOME/bin" "$HOME/.codex"
    for tool in claude codex npx pi skills; do
        printf '#!/bin/bash\necho "%s $*" >>"%s/calls"\n' "$tool" "$HOME" >"$HOME/bin/$tool"
        chmod +x "$HOME/bin/$tool"
    done
    # Print the live server names and whether repository settings arrived.
    install_codex() {
        printf 'DOTFILES_SELECTION=agents/harness/codex,%s\n' "$1" >"$DOTFILES_ENV_FILE"
        printf '[mcp_servers.local]\ncommand = "local"\n' >"$HOME/.codex/config.toml"
        bash "$DOTFILES_DIR/sync-agents.sh" install >"$scratch/out" 2>&1 || {
            cat "$scratch/out" >&2
            return 1
        }
        [ ! -e "$HOME/calls" ] || { cat "$HOME/calls" >&2; return 1; }
        grep -c '^personality = ' "$HOME/.codex/config.toml" || true
        grep -c '^\[mcp_servers\.exa\]' "$HOME/.codex/config.toml" || true
        grep -q '^\[mcp_servers\.local\]' "$HOME/.codex/config.toml"
    }
    [ "$(install_codex agents/config/codex)" = $'1\n0' ]
    [ "$(install_codex agents/mcp)" = $'0\n1' ]
)
# Jev shares a local runtime but not a credential or blanket tool approval.
(
    export HOME="$scratch/jev" DOTFILES_SCOPE=mcp
    unset GROK_HOME KIMI_CODE_HOME CODEX_HOME PI_CODING_AGENT_DIR
    sync="$DOTFILES_DIR/sync-agents.sh"
    mkdir -p "$HOME/.grok" "$HOME/.kimi-code"
    printf 'model = "local"\n[mcp_servers.extra]\ncommand = "other"\n' >"$HOME/.grok/config.toml"
    echo '{"mcpServers":{"extra":{"command":"other"}}}' >"$HOME/.kimi-code/mcp.json"
    echo 'DOTFILES_SELECTION=agents/harness,agents/mcp/jev' >"$DOTFILES_ENV_FILE"
    bash "$sync" --quiet push-mcp
    plan="$(bash "$sync" --quiet state-plan)"
    [[ "$plan" == PASS* ]]
    if [ "$(uname -s)" = Linux ]; then
        [[ "$plan" == *$'WARN\tmcp\tnone\tJev:'* ]]
        mkdir -p "$HOME/.config/jev-mcp"
        printf 'offline-test-key' >"$HOME/.config/jev-mcp/api-key"
        chmod 600 "$HOME/.config/jev-mcp/api-key"
        plan="$(bash "$sync" --quiet state-plan)"
        [[ "$plan" != *"Jev:"* && "$plan" != *offline-test-key* ]]
        rm "$HOME/.config/jev-mcp/api-key"
    fi
    grep -q '^\[mcp_servers.jev\]' "$HOME/.codex/config.toml"
    grep -q '^\[mcp_servers.jev\]' "$HOME/.grok/config.toml"
    grep -q 'command = "other"' "$HOME/.grok/config.toml"
    jq -e '.mcpServers.jev.command == "sh"' "$HOME/.claude.json" >/dev/null
    jq -e '.mcpServers | keys == ["extra","jev"]' "$HOME/.kimi-code/mcp.json" >/dev/null
    jq -e 'all(.permissions.allow[]; contains("jev") | not)' "$HOME/.claude/settings.json" >/dev/null
    jq -e '.mcpServers | has("jev") | not' "$HOME/.pi/agent/mcp.json" >/dev/null
    "$HOME/.local/share/jev-mcp/.venv/bin/python" -B "$DOTFILES_DIR/scripts/jev/test_server.py"
    printf '{bad' >"$HOME/.kimi-code/mcp.json"
    [[ "$(bash "$sync" --quiet state-plan 2>/dev/null)" == FAIL* ]]
    if bash "$sync" --quiet push-mcp 2>/dev/null; then exit 1; fi
    [ "$(cat "$HOME/.kimi-code/mcp.json")" = '{bad' ]
    echo '{}' >"$HOME/.kimi-code/mcp.json"
    [[ "$(bash "$sync" --quiet state-plan)" == UPDATE* ]]
    echo 'DOTFILES_SELECTION=agents/harness,agents/mcp/jev,-agents/harness/kimi-code' >"$DOTFILES_ENV_FILE"
    bash "$sync" --quiet push-mcp
    [ "$(cat "$HOME/.kimi-code/mcp.json")" = '{}' ]
    [[ "$(bash "$sync" --quiet state-plan)" == PASS* ]]
    echo 'DOTFILES_SELECTION=agents/harness,agents/mcp,-agents/mcp/jev' >"$DOTFILES_ENV_FILE"
    echo '# intentionally offline' >"$HOME/.grok/config.toml"
    bash "$sync" --quiet push-mcp
    [ "$(cat "$HOME/.grok/config.toml")" = '# intentionally offline' ]
    plan="$(bash "$sync" --quiet state-plan)"
    [[ "$plan" == PASS* && "$plan" != *"Jev:"* ]]
    echo 'DOTFILES_SELECTION=agents/harness/pi,agents/mcp/jev' >"$DOTFILES_ENV_FILE"
    plan="$(bash "$sync" --quiet state-plan)"
    [[ "$plan" == PASS* && "$plan" != *"Jev:"* ]]
)
# A machine with an old copy of a marketplace refreshes it once, then installs.
(
    export HOME="$scratch/old-market" PATH="$scratch/old-market/bin:$PATH"
    export PLUGIN_MANIFEST="$scratch/old-market.json"
    mkdir -p "$HOME/bin" "$HOME/.claude/plugins"
    printf 'DOTFILES_SELECTION=agents/harness/claude-code,agents/plugins\n' >"$DOTFILES_ENV_FILE"
    echo '{"marketplaces":{"store":{"source":"github","repo":"test/store"}},
        "plugins":{"one":{"claude":"one@store"},"two":{"claude":"two@store"}}}' >"$PLUGIN_MANIFEST"
    echo '{"store":{"source":{"source":"github","repo":"test/store"}}}' \
        >"$HOME/.claude/plugins/known_marketplaces.json"
    cat >"$HOME/bin/claude" <<'STUB'
#!/bin/bash
echo "$*" >>"$HOME/calls"
case "$*" in
"plugin marketplace update store") touch "$HOME/fresh" ;;
"plugin install "*) [ -e "$HOME/fresh" ] ;;
*) exit 1 ;;
esac
STUB
    chmod +x "$HOME/bin/claude"
    bash "$DOTFILES_DIR/sync-agents.sh" push-plugins >"$scratch/out" 2>&1 || {
        cat "$scratch/out" >&2
        exit 1
    }
    [ "$(grep -c 'marketplace update' "$HOME/calls")" = 1 ]
    [ "$(grep -c 'plugin install' "$HOME/calls")" = 2 ]
)
# Disabling one server must survive a rewrite for a different server.
for runner in just make; do
    (
        cd "$DOTFILES_DIR"
        export HOME="$scratch/keep-$runner"
        mkdir -p "$HOME/.codex"
        echo 'DOTFILES_SELECTION=agents/harness,agents/mcp' >"$DOTFILES_ENV_FILE"
        bash sync-agents.sh push-mcp
        if [ "$runner" = just ]; then
            just disable agents/mcp/exa
        else
            make disable path=agents/mcp/exa
        fi
        for file in "$HOME/.claude.json" "$HOME/.pi/agent/mcp.json"; do
            jq -e '.mcpServers.exa' "$file" >"$file.expected"
            jq 'del(.mcpServers.telegram)' "$file" >"$file.tmp"
            mv "$file.tmp" "$file"
        done
        bash sync-agents.sh push-mcp
        grep -q '^\[mcp_servers\.exa\]' "$HOME/.codex/config.toml"
        for file in "$HOME/.claude.json" "$HOME/.pi/agent/mcp.json"; do
            jq -e '.mcpServers.exa' "$file" | cmp "$file.expected" -
            jq -e '.mcpServers.telegram' "$file" >/dev/null
        done
        bash sync-agents.sh state-plan | grep '^PASS[[:space:]]mcp[[:space:]]'
    )
done
# An old, logged-out machine: every external provider fails at first. Install
# still applies the local config, and a repeated install changes nothing.
(
    export HOME="$scratch/old-machine" PATH="$scratch/old-machine/bin:$PATH"
    export PLUGIN_MANIFEST="$scratch/old-plugins.json" DOTFILES_RUNNER=just
    export SKILL_LOCK_REPO="$scratch/old-skills.json" SKILLS_CLI="$HOME/bin/skills"
    export GITHUB_TOKEN=test
    mkdir -p "$HOME/bin" "$HOME/state/market"
    printf 'DOTFILES_SELECTION=agents/harness/codex,agents/harness/claude-code,agents/config,agents/skills,agents/plugins,agents/mcp/exa\n' >"$DOTFILES_ENV_FILE"
    echo '{"skills":{"managed":{"source":"test/repo"}}}' >"$SKILL_LOCK_REPO"
    echo '{"marketplaces":{},"plugins":{"one":{"claude":"one@store"}},
        "codexMarketplaces":{},"codexPlugins":["two@market"]}' >"$PLUGIN_MANIFEST"
    cat >"$HOME/bin/skills" <<'STUB'
#!/bin/bash
[ -e "$REAL_HOME/online" ] || { echo "HTTP 403" >&2; exit 1; }
mkdir -p "$HOME/.agents/skills/managed"
touch "$HOME/.agents/skills/managed/SKILL.md"
cp "$SKILL_LOCK_REPO" "$HOME/.agents/.skill-lock.json"
STUB
    cat >"$HOME/bin/claude" <<'STUB'
#!/bin/bash
[ "$*" = "plugin install one@store" ] && [ -e "$HOME/online" ] || exit 1
mkdir -p "$HOME/.claude/plugins"
echo '{"plugins":{"one@store":[{"scope":"user"}]}}' >"$HOME/.claude/plugins/installed_plugins.json"
STUB
    cat >"$HOME/bin/codex" <<'STUB'
#!/bin/bash
case "$*" in
"plugin list --json --disable remote_plugin")
    [ -e "$HOME/state/two" ] || { echo '{"installed":[]}'; exit; }
    echo '{"installed":[{"pluginId":"two@market","installed":true,"enabled":true,"marketplaceSource":{"sourceType":"git"}}]}' ;;
"plugin marketplace list --json") echo '{"marketplaces":[]}' ;;
"plugin add two@market")
    [ -e "$HOME/online" ] || { echo "authentication required" >&2; exit 1; }
    mkdir -p "$HOME/.codex/.tmp/marketplaces"
    touch "$HOME/state/two" ;;
*) exit 1 ;;
esac
STUB
    chmod +x "$HOME"/bin/*
    export REAL_HOME="$HOME"
    if bash "$DOTFILES_DIR/sync-agents.sh" install >"$scratch/out" 2>&1; then exit 1; fi
    grep -q 'Agent config incomplete: Claude plugins, Codex plugins, skills' "$scratch/out" || {
        cat "$scratch/out" >&2
        exit 1
    }
    [ -s "$HOME/.claude/settings.json" ] && [ -L "$HOME/.claude/CLAUDE.md" ]
    grep -q '^\[mcp_servers\.exa\]' "$HOME/.codex/config.toml"
    jq -e '.mcpServers.exa' "$HOME/.claude.json" >/dev/null

    snapshot() {
        (cd "$HOME" && find .agents .claude .codex .claude.json -type f -exec cksum {} + | LC_ALL=C sort)
    }
    touch "$HOME/online"
    # Claude Code writes this choice itself. No run may report or undo it.
    settings="$HOME/.claude/settings.json"
    jq -S '.modelSettings = {"new-model":{"effortLevel":"low"}}' "$settings" >"$settings.new"
    mv "$settings.new" "$settings"
    DOTFILES_SCOPE=settings bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan >"$scratch/out"
    grep -q '^PASS.settings:claude' "$scratch/out"
    for run in first second; do
        bash "$DOTFILES_DIR/sync-agents.sh" install >"$scratch/out" 2>&1 || {
            cat "$scratch/out" >&2
            exit 1
        }
        snapshot >"$scratch/$run"
    done
    cmp "$scratch/first" "$scratch/second"
    jq -e '.modelSettings["new-model"].effortLevel == "low"' "$settings" >/dev/null
)
# OpenAI adds plugins to the ChatGPT account without asking. A logged-out Codex,
# a new account plugin and an old selection must not stop or change anything.
(
    export HOME="$scratch/account" PATH="$scratch/account/bin:$PATH"
    export PLUGIN_MANIFEST="$scratch/plugins.json"
    cache="$HOME/.codex/plugins/cache/openai-curated-remote/audiogen"
    mkdir -p "$HOME/bin" "$HOME/.codex/.tmp/marketplaces" "$cache"
    echo '{"remote_plugin_id":"plugin_test"}' >"$cache/.codex-remote-plugin-install.json"
    touch "$HOME/.codex/config.toml"
    printf 'DOTFILES_SELECTION=agents/harness/codex,agents/plugins,-agents/plugins/openai-curated/audiogen\n' >"$DOTFILES_ENV_FILE"
    printf '{"marketplaces":{},"plugins":{}}\n' >"$PLUGIN_MANIFEST"
    cat >"$HOME/bin/codex" <<'STUB'
#!/bin/bash
case "$*" in
"plugin list --json --disable remote_plugin") echo '{"installed":[]}' ;;
"plugin marketplace list --json") echo '{"marketplaces":[]}' ;;
*) echo "chatgpt authentication required: codex $*" >&2; exit 1 ;;
esac
STUB
    chmod +x "$HOME/bin/codex"
    sync="$DOTFILES_DIR/sync-agents.sh"
    bash "$sync" install >"$scratch/out" 2>&1 || {
        cat "$scratch/out" >&2
        exit 1
    }
    DOTFILES_SCOPE=plugins bash "$sync" --quiet state-plan >"$scratch/out"
    grep -q '^PASS.plugins' "$scratch/out"
    if grep -q audiogen "$scratch/out"; then exit 1; fi
    bash "$sync" plugins-export >/dev/null
    jq -e '.plugins == {} and (.codexPlugins // []) == []' "$PLUGIN_MANIFEST" >/dev/null
    # A checkout that still lists one gets a reason, not a silent install.
    echo '{"marketplaces":{},"plugins":{"audiogen":{"codex":"plugin_test"}}}' >"$PLUGIN_MANIFEST"
    if bash "$sync" install >"$scratch/out" 2>&1; then exit 1; fi
    grep -q 'Codex account plugin' "$scratch/out"
)
# Use the real installer with one offline source and a disposable HOME.
(
    export SKILL_LOCK_REPO="$scratch/repo.json" SKILL_LOCK_LIVE="$HOME/.agents/.skill-lock.json"
    export SKILLS_CLI="$scratch/skills-cli" GITHUB_TOKEN=test DOTFILES_RUNNER=just
    printf 'DOTFILES_SELECTION=agents/skills\n' >"$DOTFILES_ENV_FILE"
    printf '{"skills":{"managed":{"source":"test/repo"}}}\n' >"$SKILL_LOCK_REPO"
    cat >"$SKILLS_CLI" <<'STUB'
#!/bin/bash
mkdir -p "$HOME/.agents/skills/managed"
touch "$HOME/.agents/skills/managed/SKILL.md" "$SKILLS_CLI.called"
cp "$SKILL_LOCK_REPO" "$SKILL_LOCK_LIVE"
STUB
    chmod +x "$SKILLS_CLI"
    install_skills() { bash "$DOTFILES_DIR/sync-agents.sh" install; }
    root="$HOME/.agents/skills"
    install_skills
    [ -f "$root/managed/SKILL.md" ]
    ln -s "$HOME/missing" "$root/stale"
    install_skills
    [ ! -L "$root/stale" ]
    rm "$SKILLS_CLI.called"
    install_skills
    [ ! -e "$SKILLS_CLI.called" ]

    mkdir "$root/mine"
    echo original >"$root/mine/SKILL.md"
    jq '.skills.mine = {"source":"test/local"}' "$SKILL_LOCK_REPO" >"$SKILL_LOCK_LIVE"
    for problem in none stale-link missing-lock invalid-lock; do
        case "$problem" in
        stale-link) ln -s "$HOME/missing" "$root/stale" ;;
        missing-lock) rm "$SKILL_LOCK_LIVE" ;;
        invalid-lock) echo invalid >"$SKILL_LOCK_LIVE" ;;
        esac
        if install_skills >"$scratch/out" 2>&1; then
            echo "Install did not stop for local skill mine ($problem)" >&2
            exit 1
        fi
        [ ! -e "$SKILLS_CLI.called" ]
        grep -Fxq original "$root/mine/SKILL.md"
        grep -q mine "$scratch/out"
        grep -q 'just export' "$scratch/out"
        case "$problem" in
        stale-link)
            [ -L "$root/stale" ]
            rm "$root/stale"
            ;;
        *-lock) grep -Fq "restore $SKILL_LOCK_LIVE" "$scratch/out" ;;
        esac
    done
    printf 'DOTFILES_SELECTION=agents/harness/codex\n' >"$DOTFILES_ENV_FILE"
    install_skills
    grep -Fxq original "$root/mine/SKILL.md"

    # Skip a private source without access; any other Git failure still stops.
    printf 'DOTFILES_SELECTION=agents/skills\n' >"$DOTFILES_ENV_FILE"
    rm -rf "$root/mine"
    jq 'del(.skills.mine)' "$SKILL_LOCK_REPO" >"$SKILL_LOCK_LIVE"
    jq '.skills.hidden = {"source":"p-severin/skills-private",
        "sourceUrl":"https://github.com/p-severin/skills-private.git"}' \
        "$SKILL_LOCK_REPO" >"$scratch/private-lock"
    export SKILL_LOCK_REPO="$scratch/private-lock"
    git() {
        [ "$1" = ls-remote ] || { command git "$@"; return; }
        echo "$GIT_ANSWER" >&2
        [ -z "$GIT_ANSWER" ]
    }
    export -f git
    export GIT_ANSWER="Could not resolve host: github.com"
    if install_skills >"$scratch/out" 2>&1; then exit 1; fi
    export GIT_ANSWER="remote: Repository not found."
    install_skills >"$scratch/out" 2>&1
    grep -q 'WARN.*p-severin/skills-private' "$scratch/out"
    [ -f "$root/managed/SKILL.md" ] && [ ! -e "$root/hidden" ]
    plan_skills() { DOTFILES_SCOPE=skills bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan; }
    plan_skills >"$scratch/out"
    grep -q '^PASS.skills' "$scratch/out" && grep -q '^SKIP.skills.*skills-private' "$scratch/out"
    # Sync asks again, so new access brings the skills back.
    export GIT_ANSWER=""
    DOTFILES_UPDATE_MODE=sync plan_skills >"$scratch/out"
    grep -q '^UPDATE.skills.*hidden' "$scratch/out"
)
# Shared plain-talk cache fetches upstream into ~/.agents/plugins/plain-talk,
# keeps the previous copy on failure, and skips when no non-marketplace harness is active.
(
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
    export HOME="$scratch/plain-talk-home"
    export DOTFILES_ENV_FILE="$scratch/plain-talk.env"
    export DOTFILES_SCOPE=plugins
    upstream="$scratch/plain-talk-upstream"
    mkdir -p "$HOME" "$upstream/plugins/plain-talk/rules" \
        "$upstream/plugins/plain-talk/cursor-rules" \
        "$upstream/plugins/plain-talk/scripts"
    printf '{"name":"plain-talk"}\n' >"$upstream/plugins/plain-talk/plugin.json"
    printf '{"plain-talk-reminder":{}}\n' >"$upstream/plugins/plain-talk/hooks.json"
    printf '# Plain talk v1\n' >"$upstream/plugins/plain-talk/rules/AGENTS.md"
    printf '%s\n' '---' 'alwaysApply: true' '---' 'v1' \
        >"$upstream/plugins/plain-talk/cursor-rules/plain-talk.mdc"
    printf '#!/usr/bin/env python3\n' >"$upstream/plugins/plain-talk/scripts/agy_reminder.py"
    printf 'Be brief.\n' >"$upstream/plugins/plain-talk/scripts/reminder.txt"
    git -C "$upstream" init -q
    git -C "$upstream" config user.email test@example.org
    git -C "$upstream" config user.name Test
    git -C "$upstream" config core.hooksPath /dev/null
    git -C "$upstream" add .
    git -C "$upstream" commit -q -m "v1"

    # E4: no non-marketplace harness active -> SKIP without network access.
    printf 'DOTFILES_SELECTION=agents/harness/claude-code,agents/plugins\n' >"$DOTFILES_ENV_FILE"
    PLAIN_TALK_SOURCE_URL="file://$scratch/nonexistent-upstream" \
        bash "$DOTFILES_DIR/sync-agents.sh" --quiet plain-talk-sync
    [ ! -e "$HOME/.agents/plugins/plain-talk" ]
    plan="$(bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan)"
    grep -q '^SKIP	plugins	none	plain-talk shared cache:' <<<"$plan"

    # E1: clean HOME without ~/apps/personal/skills populates required files.
    printf 'DOTFILES_SELECTION=agents/harness/cursor-cli,agents/plugins\n' >"$DOTFILES_ENV_FILE"
    plan="$(bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan)"
    grep -q '^UPDATE	plugins	update	Shared plain-talk cache is missing$' <<<"$plan"
    PLAIN_TALK_SOURCE_URL="$upstream" \
        bash "$DOTFILES_DIR/sync-agents.sh" --quiet plain-talk-sync
    cache="$HOME/.agents/plugins/plain-talk"
    for rel in plugin.json hooks.json rules/AGENTS.md cursor-rules/plain-talk.mdc \
        scripts/agy_reminder.py scripts/reminder.txt; do
        [ -s "$cache/$rel" ]
    done
    plan="$(bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan)"
    grep -q '^PASS	plugins	none	Shared plain-talk cache matches repository intent$' <<<"$plan"

    # E3a: failed upstream fetch preserves existing cache.
    if PLAIN_TALK_SOURCE_URL="file://$scratch/missing-repo" \
        bash "$DOTFILES_DIR/sync-agents.sh" --quiet plain-talk-sync --refresh 2>/dev/null; then
        echo "plain-talk-sync succeeded on unreachable upstream" >&2
        exit 1
    fi
    grep -Fxq '# Plain talk v1' "$cache/rules/AGENTS.md"

    # E3b: incomplete upstream (missing rules/AGENTS.md) fails and preserves cache.
    git -C "$upstream" rm -q plugins/plain-talk/rules/AGENTS.md
    git -C "$upstream" commit -q -m "drop rules"
    if PLAIN_TALK_SOURCE_URL="$upstream" \
        bash "$DOTFILES_DIR/sync-agents.sh" --quiet plain-talk-sync --refresh 2>/dev/null; then
        echo "plain-talk-sync accepted incomplete upstream" >&2
        exit 1
    fi
    grep -Fxq '# Plain talk v1' "$cache/rules/AGENTS.md"

    # Refresh succeeds once upstream is valid again.
    mkdir -p "$upstream/plugins/plain-talk/rules"
    printf '# Plain talk v2\n' >"$upstream/plugins/plain-talk/rules/AGENTS.md"
    git -C "$upstream" add plugins/plain-talk/rules/AGENTS.md
    git -C "$upstream" commit -q -m "v2"
    PLAIN_TALK_SOURCE_URL="$upstream" \
        bash "$DOTFILES_DIR/sync-agents.sh" --quiet plain-talk-sync --refresh
    grep -Fxq '# Plain talk v2' "$cache/rules/AGENTS.md"
)
# Antigravity sync: GEMINI.md, direct skills symlink + safe legacy cleanup,
# plain-talk links (standalone + T3 Code), MCP config, and SKIP when excluded.
(
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
    export HOME="$scratch/agy-home"
    export DOTFILES_ENV_FILE="$scratch/agy.env"
    upstream="$scratch/agy-plain-talk-upstream"
    mkdir -p "$HOME/.agents/skills/demo" "$upstream/plugins/plain-talk/rules" \
        "$upstream/plugins/plain-talk/cursor-rules" \
        "$upstream/plugins/plain-talk/scripts"
    printf 'demo\n' >"$HOME/.agents/skills/demo/SKILL.md"
    printf '{"name":"plain-talk"}\n' >"$upstream/plugins/plain-talk/plugin.json"
    printf '{"plain-talk-reminder":{}}\n' >"$upstream/plugins/plain-talk/hooks.json"
    printf '# Plain talk\n' >"$upstream/plugins/plain-talk/rules/AGENTS.md"
    printf '%s\n' '---' 'alwaysApply: true' '---' 'rules' \
        >"$upstream/plugins/plain-talk/cursor-rules/plain-talk.mdc"
    printf '#!/usr/bin/env python3\n' >"$upstream/plugins/plain-talk/scripts/agy_reminder.py"
    printf 'Be brief.\n' >"$upstream/plugins/plain-talk/scripts/reminder.txt"
    git -C "$upstream" init -q
    git -C "$upstream" config user.email test@example.org
    git -C "$upstream" config user.name Test
    git -C "$upstream" config core.hooksPath /dev/null
    git -C "$upstream" add .
    git -C "$upstream" commit -q -m "init"

    # E1: excluding agents/harness/antigravity skips without creating ~/.gemini or T3 links.
    printf 'DOTFILES_SELECTION=agents/harness,-agents/harness/antigravity,agents/config,agents/mcp,agents/plugins\n' >"$DOTFILES_ENV_FILE"
    plan="$(DOTFILES_SCOPE=settings bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan)"
    grep -q '^SKIP	settings:antigravity	none	' <<<"$plan"
    plan="$(DOTFILES_SCOPE=plugins bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan)"
    grep -q '^SKIP	plugins	none	Antigravity plugins ' <<<"$plan"
    [ ! -e "$HOME/.gemini" ]

    # E2 + E3 + E4 (no T3 profiles) + E5 (0-byte mcp_config.json, -exa):
    printf 'DOTFILES_SELECTION=agents/harness/antigravity,agents/config/antigravity,agents/skills,agents/plugins,agents/mcp,-agents/mcp/exa\n' >"$DOTFILES_ENV_FILE"
    mkdir -p "$HOME/.gemini/skills/demo" "$HOME/.gemini/config"
    printf 'old\n' >"$HOME/.gemini/skills/demo/SKILL.md"
    : >"$HOME/.gemini/config/mcp_config.json"

    PLAIN_TALK_SOURCE_URL="$upstream" \
        bash "$DOTFILES_DIR/sync-agents.sh" --quiet antigravity-install
    [ "$(readlink "$HOME/.gemini/GEMINI.md")" = "$DOTFILES_DIR/config/antigravity/GEMINI.md" ]
    grep -q '# Global Preferences' "$HOME/.gemini/GEMINI.md"
    [ "$(readlink "$HOME/.gemini/config/skills")" = "$HOME/.agents/skills" ]
    [ ! -e "$HOME/.gemini/skills" ]
    [ "$(readlink "$HOME/.gemini/config/plugins/plain-talk")" = "$HOME/.agents/plugins/plain-talk" ]
    jq -e '.mcpServers | has("exa") == false and has("playwright") == false and has("todoist") == true and has("jev") == true' \
        "$HOME/.gemini/config/mcp_config.json" >/dev/null
    plan="$(DOTFILES_SCOPE=plugins bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan)"
    grep -q '^SKIP	plugins	none	Antigravity T3 Code plain-talk:' <<<"$plan"
    grep -q '^PASS	plugins	none	Antigravity plain-talk plugin links' <<<"$plan"

    # E4 with T3 Code profile present: links into profile's config/plugins/plain-talk.
    t3_profile="$HOME/.t3/userdata/providers/antigravity/profile-abc"
    mkdir -p "$t3_profile/config/plugins"
    plan="$(DOTFILES_SCOPE=plugins bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan)"
    grep -q '^UPDATE	plugins	update	Antigravity plain-talk plugin links' <<<"$plan"
    PLAIN_TALK_SOURCE_URL="$upstream" \
        bash "$DOTFILES_DIR/sync-agents.sh" --quiet push-plugins
    [ "$(readlink "$t3_profile/config/plugins/plain-talk")" = "$HOME/.agents/plugins/plain-talk" ]
    bash "$DOTFILES_DIR/sync-agents.sh" --quiet antigravity-check
    plan="$(DOTFILES_SCOPE=plugins bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan)"
    grep -q '^PASS	plugins	none	Antigravity plain-talk plugin links' <<<"$plan"

    # E3 safety: unmanaged skill in legacy ~/.gemini/skills blocks removal without data loss.
    mkdir -p "$HOME/.gemini/skills/custom-only"
    printf 'keep\n' >"$HOME/.gemini/skills/custom-only/SKILL.md"
    if PLAIN_TALK_SOURCE_URL="$upstream" \
        bash "$DOTFILES_DIR/sync-agents.sh" --quiet antigravity-install 2>/dev/null; then
        echo "antigravity-install removed unmanaged legacy skill" >&2
        exit 1
    fi
    grep -Fxq 'keep' "$HOME/.gemini/skills/custom-only/SKILL.md"
    rm -rf "$HOME/.gemini/skills"

    # E5: retired playwright removed and MCP state-plan passes (with jev runtime installed).
    jq '.mcpServers.playwright = {"command":"npx","args":[]}' \
        "$HOME/.gemini/config/mcp_config.json" >"$HOME/.gemini/config/mcp_config.json.tmp"
    mv "$HOME/.gemini/config/mcp_config.json.tmp" "$HOME/.gemini/config/mcp_config.json"
    bash "$DOTFILES_DIR/sync-agents.sh" --quiet push-mcp
    jq -e '.mcpServers | has("playwright") == false' "$HOME/.gemini/config/mcp_config.json" >/dev/null
    plan="$(DOTFILES_SCOPE=mcp bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan)"
    grep -q '^PASS	mcp	none	MCP state matches repository intent$' <<<"$plan"
)
# Cursor CLI sync: rendered global rule, plain-talk link, direct skills
# symlink, MCP config, and SKIP when excluded. Local rules, servers and
# skills survive.
(
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
    export HOME="$scratch/cursor-home"
    export DOTFILES_ENV_FILE="$scratch/cursor.env"
    export PLAIN_TALK_SOURCE_URL="$scratch/agy-plain-talk-upstream"
    cursor_agents() { bash "$DOTFILES_DIR/sync-agents.sh" --quiet "$@"; }
    # Capture first: grep -q would end the plan with SIGPIPE under pipefail.
    cursor_plan_has() {
        local plan
        plan="$(DOTFILES_SCOPE="$1" cursor_agents state-plan)" && grep -q "$2" <<<"$plan"
    }
    cursor="$HOME/.cursor"
    rule="$cursor/rules/global-preferences.mdc"
    mkdir -p "$HOME/.agents/skills/demo"
    printf 'demo\n' >"$HOME/.agents/skills/demo/SKILL.md"

    # E5: an excluded harness reports SKIP and leaves ~/.cursor alone.
    printf 'DOTFILES_SELECTION=agents/harness,-agents/harness/cursor-cli,agents/config,agents/mcp,agents/skills,agents/plugins\n' >"$DOTFILES_ENV_FILE"
    cursor_plan_has settings '^SKIP	settings:cursor	none	'
    cursor_plan_has mcp '^SKIP	mcp	none	Cursor MCP '
    cursor_plan_has skills '^SKIP	skills	none	Cursor skills '
    cursor_plan_has plugins '^SKIP	plugins	none	Cursor plugins '
    grep -q '^\[SKIP\] Cursor CLI' <<<"$(cursor_agents cursor-install)"
    [ ! -e "$cursor" ]

    # E1-E4: stale skill copy, local rule, local and retired MCP servers.
    printf 'DOTFILES_SELECTION=agents/harness/cursor-cli,agents/config/cursor,agents/skills,agents/plugins,agents/mcp,-agents/mcp/exa\n' >"$DOTFILES_ENV_FILE"
    mkdir -p "$cursor/rules" "$cursor/skills/demo"
    printf 'mine\n' >"$cursor/rules/custom-local.mdc"
    printf 'old\n' >"$cursor/skills/demo/SKILL.md"
    printf '%s\n' '{"mcpServers":{"playwright":{"command":"npx","args":[]},"mine":{"command":"true"}}}' >"$cursor/mcp.json"
    cursor_plan_has settings '^UPDATE	settings:cursor	update	'
    cursor_plan_has skills '^UPDATE	skills	update	Cursor skills: '
    cursor_plan_has plugins '^UPDATE	plugins	update	Cursor plain-talk rule '
    if cursor_agents cursor-check 2>/dev/null; then
        echo "cursor-check passed before sync" >&2
        exit 1
    fi

    cursor_agents cursor-install
    [ "$(sed -n '1p;3p;4p' "$rule")" = "$(printf '%s\n' '---' 'alwaysApply: true' '---')" ]
    sed '1,5d' "$rule" | cmp - "$DOTFILES_DIR/.agents/AGENTS.md"
    grep -Fxq mine "$cursor/rules/custom-local.mdc"
    [ "$(readlink "$cursor/rules/plain-talk.mdc")" = \
        "$HOME/.agents/plugins/plain-talk/cursor-rules/plain-talk.mdc" ]
    [ "$(readlink "$cursor/skills")" = "$HOME/.agents/skills" ]
    jq -e --slurpfile want "$DOTFILES_DIR/.agents/mcp-servers.json" '
        .mcpServers | (keys == (($want[0] | keys) - ["exa"] + ["mine"] | sort))
        and .todoist.url != null and .jev.command == "sh"
    ' "$cursor/mcp.json" >/dev/null
    cursor_agents cursor-check
    cursor_plan_has settings '^PASS	settings:cursor	'
    cursor_plan_has skills '^PASS	skills	none	Cursor skills '
    cursor_plan_has plugins '^PASS	plugins	none	Cursor plain-talk rule '

    # A second sync changes nothing; drift is reported and repaired.
    before="$(cat "$rule" "$cursor/mcp.json" | cksum)"
    cursor_agents cursor-install
    [ "$(cat "$rule" "$cursor/mcp.json" | cksum)" = "$before" ]
    printf 'edited\n' >>"$rule"
    cursor_plan_has settings '^UPDATE	settings:cursor	update	'
    cursor_agents settings-install cursor
    cursor_plan_has settings '^PASS	settings:cursor	'
    jq 'del(.mcpServers.mine)' "$cursor/mcp.json" >"$cursor/mcp.json.tmp"
    mv "$cursor/mcp.json.tmp" "$cursor/mcp.json"
    cursor_agents push-mcp
    cursor_plan_has mcp '^PASS	mcp	none	MCP state matches repository intent$'

    # E3 safety: a skill that exists only in ~/.cursor/skills blocks the link.
    rm "$cursor/skills"
    mkdir -p "$cursor/skills/custom-only"
    printf 'keep\n' >"$cursor/skills/custom-only/SKILL.md"
    cursor_plan_has skills '^FAIL	skills	none	.*custom-only'
    if cursor_agents cursor-install 2>/dev/null; then
        echo "cursor-install replaced an unmanaged skill" >&2
        exit 1
    fi
    grep -Fxq keep "$cursor/skills/custom-only/SKILL.md"

    # Invalid JSON stops the sync and stays as it is.
    rm -r "$cursor/skills"
    printf '{broken\n' >"$cursor/mcp.json"
    if cursor_agents cursor-install 2>/dev/null; then
        echo "cursor-install accepted invalid mcp.json" >&2
        exit 1
    fi
    grep -Fxq '{broken' "$cursor/mcp.json"
)
# Kimi Code sync: one rendered AGENTS.md, MCP config, and SKIP when excluded.
# Kimi reads ~/.agents/skills itself, so sync adds no skills link.
(
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR KIMI_CODE_HOME
    export HOME="$scratch/kimi-home"
    export DOTFILES_ENV_FILE="$scratch/kimi.env"
    upstream="$scratch/kimi-plain-talk-upstream"
    cp -R "$scratch/agy-plain-talk-upstream" "$upstream"
    export PLAIN_TALK_SOURCE_URL="$upstream"
    kimi_agents() { bash "$DOTFILES_DIR/sync-agents.sh" --quiet "$@"; }
    # Capture first: grep -q would end the plan with SIGPIPE under pipefail.
    kimi_plan_has() {
        local plan
        plan="$(DOTFILES_SCOPE="$1" kimi_agents state-plan)" && grep -q "$2" <<<"$plan"
    }
    kimi="$HOME/.kimi-code"
    mkdir -p "$kimi"
    printf '%s\n' '{"mcpServers":{"playwright":{"command":"npx","args":[]},"todoist":{"transport":"stdio","command":"old"},"mine":{"command":"true"}}}' >"$kimi/mcp.json"
    cp "$kimi/mcp.json" "$scratch/kimi-mcp-before.json"

    # E4: an excluded harness reports SKIP and leaves ~/.kimi-code alone.
    printf 'DOTFILES_SELECTION=agents/harness,-agents/harness/kimi-code,agents/config,agents/mcp,agents/plugins\n' >"$DOTFILES_ENV_FILE"
    kimi_plan_has settings '^SKIP	settings:kimi	none	'
    kimi_plan_has mcp '^SKIP	mcp	none	Kimi MCP '
    grep -q '^\[SKIP\] Kimi Code' <<<"$(kimi_agents kimi-install)"
    [ ! -e "$kimi/AGENTS.md" ]
    cmp "$kimi/mcp.json" "$scratch/kimi-mcp-before.json"

    # E1: one copy of each part; your own file is backed up; repeat is identical.
    printf 'DOTFILES_SELECTION=agents/harness/kimi-code,agents/config/kimi,agents/plugins,agents/mcp,-agents/mcp/exa\n' >"$DOTFILES_ENV_FILE"
    printf 'my own\n' >"$kimi/AGENTS.md"
    kimi_plan_has settings '^UPDATE	settings:kimi	update	'
    kimi_agents kimi-install 2>/dev/null
    [ "$(cat "$HOME"/.dotfiles-backup/kimi-AGENTS.md.*/AGENTS.md)" = 'my own' ]
    [ "$(grep -c '^# Global Preferences$' "$kimi/AGENTS.md")" = 1 ]
    [ "$(grep -c '^# Plain talk' "$kimi/AGENTS.md")" = 1 ]
    cp "$kimi/AGENTS.md" "$scratch/kimi-agents.md"
    kimi_agents kimi-install
    cmp "$kimi/AGENTS.md" "$scratch/kimi-agents.md"
    kimi_agents kimi-check
    kimi_plan_has settings '^PASS	settings:kimi	'
    [ ! -e "$kimi/skills" ]

    # A refreshed plain-talk cache reaches the rendered file.
    printf '# Plain talk v2\n' >"$upstream/plugins/plain-talk/rules/AGENTS.md"
    git -C "$upstream" -c user.name=Test -c user.email=test@example.org \
        -c core.hooksPath=/dev/null commit -qam "v2"
    kimi_agents plain-talk-sync --refresh
    kimi_plan_has settings '^UPDATE	settings:kimi	update	'
    kimi_agents push-plugins
    grep -Fxq '# Plain talk v2' "$kimi/AGENTS.md"

    # E2: shared servers without excluded and retired ones; local ones stay.
    jq -e --slurpfile want "$DOTFILES_DIR/.agents/mcp-servers.json" '
        .mcpServers | (keys == (($want[0] | keys) - ["exa"] + ["mine"] | sort))
        and (.todoist | keys == ["url"]) and .jev.command == "sh"
    ' "$kimi/mcp.json" >/dev/null
    kimi_agents push-mcp
    kimi_agents mcp-check >/dev/null
    kimi_plan_has mcp '^PASS	mcp	none	MCP state matches repository intent$'
    printf '{broken\n' >"$kimi/mcp.json"
    kimi_plan_has mcp '^FAIL	mcp	none	Kimi MCP config' 2>/dev/null
    if kimi_agents kimi-install 2>/dev/null; then
        echo "kimi-install accepted invalid mcp.json" >&2
        exit 1
    fi
    grep -Fxq '{broken' "$kimi/mcp.json"
)
# A plugin that the repository does not declare warns. It never blocks sync.
(
    export HOME="$scratch/unknown" PATH="$scratch/unknown/bin:$PATH"
    export PLUGIN_MANIFEST="$scratch/unknown.json"
    mkdir -p "$HOME/bin" "$HOME/.claude/plugins"
    printf 'DOTFILES_SELECTION=agents/harness/claude-code,agents/plugins\n' >"$DOTFILES_ENV_FILE"
    echo '{"marketplaces":{},"plugins":{}}' >"$PLUGIN_MANIFEST"
    echo '{"plugins":{"surprise@store":[{"scope":"user"}]}}' >"$HOME/.claude/plugins/installed_plugins.json"
    DOTFILES_SCOPE=plugins bash "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan >"$scratch/out"
    grep -q '^PASS.plugins.none' "$scratch/out"
    grep -q '^WARN.plugins.none.*surprise' "$scratch/out"
    if grep -q '^EXPORT' "$scratch/out"; then exit 1; fi
)
# Both runners must keep help usable in pipes.
menu="$(DOTFILES_RUNNER='just' bash "$DOTFILES_DIR/scripts/menu.sh")"
[[ "$menu" == *"just configure"* && "$menu" == *"just export skills"* ]]
menu="$(DOTFILES_RUNNER='make' bash "$DOTFILES_DIR/scripts/menu.sh")"
[[ "$menu" == *"make configure"* && "$menu" == *"make export-skills"* ]]
export MANAGED_LINKS_FILE="$scratch/links.json"
jq '{links: [.links[] | select(.target | startswith(".config/git/"))]}' \
    "$DOTFILES_DIR/config/managed-links.json" >"$MANAGED_LINKS_FILE"
# shellcheck source=install.sh
source "$DOTFILES_DIR/install.sh"
install_tree_ensure_python
# shellcheck source=scripts/operation.sh
source "$DOTFILES_DIR/scripts/operation.sh"
# shellcheck source=scripts/sync-report.sh
source "$DOTFILES_DIR/scripts/sync-report.sh"
DOTFILES_DIR="$scratch/repo"
repo_git="$DOTFILES_DIR/config/git"
live="$HOME/.config/git"
mkdir -p "$HOME/.config" "$repo_git/variants/laptop"
touch "$repo_git"/{config,config-personal,ignore} "$repo_git/variants/laptop/ignore"
printf '[user]\n\temail = template\n' >"$repo_git/config-work"
# A failed backup must leave the original intact. Never log either file.
printf 'local-marker-203\n' >"$scratch/original"
printf 'repo-marker-203\n' >"$scratch/source"
cp "$scratch/original" "$HOME/example"
if (cp() { return 1; }; link_file "$scratch/source" "$HOME/example"); then exit 1; fi
cmp "$scratch/original" "$HOME/example"
export DOTFILES_OPERATION_LOG="$scratch/operations"
deploy_symlink_target "$scratch/source" "$HOME/example" >"$scratch/out" 2>"$scratch/err"
DOTFILES_VERBOSE=1 process_phase_output links 0 0 "$scratch/out" "$scratch/warnings" \
    >"$scratch/verbose" 2>>"$scratch/err"
if grep -Eq '(local|repo)-marker-203' "$scratch"/{out,err,verbose,warnings,operations}; then exit 1; fi
[ "$(readlink "$HOME/example")" = "$scratch/source" ]
for saved in "$HOME"/.dotfiles-backup/example.*/example; do
    cmp "$scratch/original" "$saved"
    grep -F "$HOME/example" "$scratch/out" | grep -Fq "$saved"
    grep -Fq "$saved" "$DOTFILES_OPERATION_LOG"
done

ln -s "$repo_git" "$live"

printf 'DOTFILES_GIT_VARIANT=../git\n' >"$DOTFILES_ENV_FILE"
if update_managed_links 2>/dev/null; then exit 1; fi
[ -L "$live" ]
printf 'DOTFILES_SELECTION=work/identity,-git/config/personal\nWORK_EMAIL=test@example.org\nDOTFILES_GIT_VARIANT=laptop\n' >"$DOTFILES_ENV_FILE"
update_managed_links
work_identity_apply_git
[ ! -L "$live" ]
[ -d "$live" ]
for saved in "$HOME"/.dotfiles-backup/git.*/git; do
    [ "$(readlink "$saved")" = "$repo_git" ]
done
[ "$(readlink "$live/config")" = "$repo_git/config" ]
[ "$(readlink "$live/ignore")" = "$repo_git/variants/laptop/ignore" ]
[ ! -e "$live/config-personal" ]
[ -f "$live/includes" ]
[ ! -e "$repo_git/includes" ]
grep -q template "$repo_git/config-work"
grep -q test@example.org "$live/config-work"

# The employer GitHub account is optional and never stores a token.
gh_env="$HOME/.config/mise/conf.d/30-work-gh.toml"
work_identity_apply_gh
[ ! -e "$HOME/.config/gh-work" ]
[ ! -e "$gh_env" ]
printf 'WORK_GITHUB_USER=octo-work\n' >>"$DOTFILES_ENV_FILE"
[[ "$(DOTFILES_SKIP_SSH=true work_identity_plan)" == *"employer GitHub account"* ]]
work_identity_apply_gh
grep -Fxq '    user: octo-work' "$HOME/.config/gh-work/hosts.yml"
if grep -qi token "$HOME/.config/gh-work/hosts.yml"; then exit 1; fi
[[ "$(DOTFILES_SKIP_SSH=true work_identity_plan)" != *"employer GitHub account"* ]]
if command -v mise >/dev/null; then
    [[ ":$(cd "$HOME" && MISE_CONFIG_DIR="$HOME/.config/mise" \
        MISE_TRUSTED_CONFIG_PATHS="$HOME/.config/mise/conf.d" mise env -s bash |
        sed -n "s/^export PATH=//p" | tr -d "'\""):" == *":$(work_identity_repo_dir)/bin/work:"* ]]
fi
# One process that moves between directories must get the right account each time.
fake_bin="$HOME/fake-bin"
mkdir -p "$fake_bin" "$HOME/apps/digica/repo" "$HOME/apps/digica-old" "$HOME/apps/personal"
printf '#!/bin/bash\necho "${GH_CONFIG_DIR:-default} $*"\n' >"$fake_bin/gh"
chmod +x "$fake_bin/gh"
git init -q "$HOME/apps/digica/repo"
git -C "$HOME/apps/digica/repo" -c user.name=t -c user.email=t@example.org -c core.hooksPath=/dev/null \
    commit -q --allow-empty -m init
git -C "$HOME/apps/digica/repo" worktree add -q "$HOME/wt-work" 2>/dev/null
(
    work_bin="$WORK_IDENTITY_DEFAULT_REPO/bin/work"
    PATH="$work_bin:$work_bin:$fake_bin:$PATH"
    unset GH_CONFIG_DIR
    for row in apps/personal:default apps/digica:work apps/digica/repo:work wt-work:work apps/digica-old:default; do
        cd "$HOME/${row%%:*}"
        expected=default
        [ "${row##*:}" = default ] || expected="$HOME/.config/gh-work"
        [ "$(gh pr view 'a b')" = "$expected pr view a b" ]
    done
    cd "$HOME/apps/digica"
    [ "$(GH_CONFIG_DIR=/custom gh)" = "/custom " ]
)

printf 'DOTFILES_SELECTION=-git/config,git/config/personal\n' >"$DOTFILES_ENV_FILE"
[ "$(managed_link_rows installed)" = $'git/config/main\ngit/config/ignore' ]
[ "$(managed_link_rows)" = "$repo_git/config-personal|$live/config-personal" ]
printf 'DOTFILES_SELECTION=\n' >"$DOTFILES_ENV_FILE"
update_managed_links
for name in config config-personal ignore; do
    [ "$(readlink "$live/$name")" = "$repo_git/$name" ]
done
# A new setting selects its dependency without reinstalling unrelated tools.
after="$(install_tree select --selection=apps --enable agents/config/codex | tail -1 | cut -f2)"
DOTFILES_ENABLE_BEFORE=apps install_tree resolve "--selection=$after" |
    jq -e '[.nodes[] | select(.state == "selected") | .path] |
        sort == (["agents","agents/harness","agents/harness/codex","agents/config","agents/config/codex"] | sort)' >/dev/null
if install_tree select --selection= --disable git/gh >/dev/null 2>&1; then exit 1; fi
[ "$(install_tree select --selection= --disable git/config/ignore | tail -1)" = $'selection\t-git/config/ignore' ]
