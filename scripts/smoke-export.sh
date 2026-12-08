#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${DOTFILES_DIR}/scripts/host-tools.sh"
SYNC="${DOTFILES_DIR}/sync-agents.sh"
MAKE_BIN="$(command -v make)"
UV_BIN="$(command -v uv)"
REAL_GIT="$(command -v git)"
UV_CACHE_REAL="${UV_CACHE_DIR:-$("$UV_BIN" cache dir)}"
UV_PYTHON_REAL="${UV_PYTHON_INSTALL_DIR:-$("$UV_BIN" python dir)}"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
# The machine group setting must not change fixture results.
use_full_selection "$tmp_dir"

stub_dir="${tmp_dir}/stubs"
mkdir -p "$stub_dir"

cat >"${stub_dir}/codex" <<'STUB'
#!/bin/bash
set -eu
echo "export should read Codex state locally without invoking codex CLI: $*" >&2
exit 1
STUB
cat >"${stub_dir}/cp" <<'STUB'
#!/bin/bash
set -eu
destination=""
for argument in "$@"; do destination="$argument"; done
if [ -n "${FAIL_COPY_TARGET:-}" ] && [ "$destination" = "$FAIL_COPY_TARGET" ] &&
    [ ! -e "$FAIL_COPY_MARKER" ]; then
    : >"$FAIL_COPY_MARKER"
    exit 1
fi
exec /bin/cp "$@"
STUB
cat >"${stub_dir}/skills" <<'STUB'
#!/bin/bash
set -eu
printf '%s\n' "$*" >>"$SKILL_TEST_LOG"
[ "${SKILL_STAGE_FAIL:-false}" = false ] || exit 1
skills=()
collect=false
for argument in "$@"; do
    if [ "$argument" = --skill ]; then
        collect=true
        continue
    fi
    if [ "$argument" = --agent ]; then
        collect=false
    fi
    [ "$collect" = true ] && skills+=("$argument")
done
for skill in "${skills[@]}"; do
    mkdir -p "$HOME/.agents/skills/$skill"
    printf '%s\n' '---' "name: $skill" '---' \
        >"$HOME/.agents/skills/$skill/SKILL.md"
done
STUB
cat >"${stub_dir}/git" <<'STUB'
#!/bin/bash
set -eu
if [ "$1" = clone ]; then
    checkout="${*: -1}"
    mkdir -p "$checkout/moved/new-managed"
    printf '%s\n' '---' 'name: new-managed' '---' \
        >"$checkout/moved/new-managed/SKILL.md"
    if [ "${SKILL_UPSTREAM_REMOVED:-false}" != true ]; then
        mkdir -p "$checkout/moved/managed-skill"
        printf '%s\n' '---' 'name: managed-skill' '---' \
            >"$checkout/moved/managed-skill/SKILL.md"
    fi
    exit 0
fi
exec "$REAL_GIT" "$@"
STUB
# The real GitHub CLI writes state into HOME; export must not change HOME.
printf '#!/bin/sh\necho "not logged in" >&2\nexit 1\n' >"${stub_dir}/gh"
cat >"${stub_dir}/fzf" <<'STUB'
#!/bin/bash
[ "${SKILL_SELECTION:-}" != cancel ] || exit 130
tee "$SKILL_MENU_LOG" | awk -F '\t' -v names="${SKILL_SELECTION:-}" '
    BEGIN { split(names, selected, ",") }
    { for (i in selected) if ($1 == selected[i]) print }
'
STUB
chmod +x "${stub_dir}/codex" "${stub_dir}/cp" "${stub_dir}/skills" \
    "${stub_dir}/git" "${stub_dir}/gh" "${stub_dir}/fzf"

# Build one seeded base fixture (checkout + home + git commit) once.
base_dir="${tmp_dir}/base"
base_checkout="${base_dir}/checkout"
base_home="${base_dir}/home"
mkdir -p \
    "${base_checkout}/config/codex" \
    "${base_checkout}/config/claude" \
    "${base_checkout}/config/pi" \
    "${base_checkout}/.agents" \
    "${base_home}/.codex" \
    "${base_home}/.claude" \
    "${base_home}/.claude/plugins" \
    "${base_home}/.pi/agent" \
    "${base_home}/.agents/skills" \
    "${base_home}/tool-bin" \
    "${base_home}/lib/node_modules/portable-cli/bin"

cat >"${base_checkout}/config/codex/settings.toml" <<'TOML'
model = "repo-codex"
[tui]
status_line = ["model"]
TOML
cat >"${base_checkout}/config/claude/settings.json" <<'JSON'
{
  "env": {"SAFE": "repo"},
  "hooks": {"SessionStart": [{"hooks": [{
    "command": "bash \"$HOME/.claude/hooks/herdr-agent-state.sh\" session",
    "timeout": 10, "type": "command"}], "matcher": "*"}]},
  "model": "repo-claude",
  "permissions": {"allow": ["Read"]}
}
JSON
cat >"${base_checkout}/config/pi/settings.json" <<'JSON'
{
  "packages": ["npm:example@1"],
  "terminal": {"trueColor": false},
  "theme": "repo-theme"
}
JSON
cat >"${base_checkout}/.agents/mcp-servers.json" <<'JSON'
{
  "shared": {"type": "http", "url": "https://repo.test/mcp"}
}
JSON
printf 'clean\n' >"${base_checkout}/marker"

cat >"${base_checkout}/.agents/skill-lock.json" <<'JSON'
{
  "dismissed": {},
  "skills": {
    "managed-skill": {
      "skillPath": "package/skills/managed-skill/SKILL.md",
      "source": "example/skills",
      "sourceType": "github",
      "sourceUrl": "https://github.com/example/skills.git"
    }
  }
}
JSON
# Live records an older upstream path; the repository decides how to install.
cat >"${base_home}/.agents/.skill-lock.json" <<'JSON'
{
  "dismissed": {},
  "skills": {
    "managed-skill": {
      "installedAt": "local",
      "skillFolderHash": "local",
      "skillPath": "old/managed-skill/SKILL.md",
      "source": "example/skills",
      "sourceType": "github",
      "sourceUrl": "https://github.com/example/skills.git"
    },
    "new-managed": {
      "commit": "0123456789abcdef0123456789abcdef01234567",
      "installedAt": "local",
      "skillFolderHash": "local",
      "skillPath": "package/skills/new-managed/SKILL.md",
      "source": "example/skills",
      "sourceType": "github",
      "sourceUrl": "https://github.com/example/skills.git"
    }
  }
}
JSON
for skill in managed-skill new-managed; do
    mkdir -p "${base_home}/.agents/skills/${skill}"
    printf '%s\n' '---' "name: $skill" '---' \
        >"${base_home}/.agents/skills/${skill}/SKILL.md"
done

cat >"${base_checkout}/.agents/plugin-manifest.json" <<'JSON'
{
  "codexMarketplaces": {
    "third": "https://github.com/example/plugins.git"
  },
  "codexPlugins": ["keep-market@third"],
  "marketplaces": {
    "third": {"repo": "example/plugins", "source": "github"}
  },
  "plugins": {
    "keep": {"claude": "keep@third", "codex": "plugin_keep"}
  }
}
JSON
cat >"${base_checkout}/.agents/tool-versions.json" <<'JSON'
{
  "tools": [
    {
      "channel": "latest",
      "command": "known-cli",
      "group": "agents",
      "installer": "npm",
      "name": "known-cli",
      "package": "known-cli"
    }
  ]
}
JSON
cat >"${base_home}/lib/node_modules/portable-cli/package.json" <<'JSON'
{
  "name": "portable-cli",
  "bin": {"portable-cli": "bin/portable-cli.js"}
}
JSON
printf '#!/bin/sh\nexit 0\n' \
    >"${base_home}/lib/node_modules/portable-cli/bin/portable-cli.js"
chmod +x "${base_home}/lib/node_modules/portable-cli/bin/portable-cli.js"
ln -s ../lib/node_modules/portable-cli/bin/portable-cli.js \
    "${base_home}/tool-bin/portable-cli"
printf '#!/bin/sh\nexit 0\n' >"${base_home}/tool-bin/manual-tool"
chmod +x "${base_home}/tool-bin/manual-tool"

mkdir -p "${base_home}/.codex/plugins/cache/keep" "${base_home}/.codex/plugins/cache/new-codex"
printf '%s\n' '{"schema_version":1,"remote_plugin_id":"plugin_keep"}' \
    >"${base_home}/.codex/plugins/cache/keep/.codex-remote-plugin-install.json"
printf '%s\n' '{"schema_version":1,"remote_plugin_id":"plugin_new"}' \
    >"${base_home}/.codex/plugins/cache/new-codex/.codex-remote-plugin-install.json"
cat >"${base_dir}/codex-plugins.json" <<'JSON'
{"installed":[
  {"enabled":true,"installed":true,"pluginId":"keep-market@third",
   "marketplaceName":"third",
   "marketplaceSource":{"source":"https://github.com/example/plugins.git",
                        "sourceType":"git"}},
  {"enabled":true,"installed":true,"pluginId":"new-market@third",
   "marketplaceName":"third",
   "marketplaceSource":{"source":"https://github.com/example/plugins.git",
                        "sourceType":"git"}}
]}
JSON
cat >"${base_dir}/codex-marketplaces.json" <<'JSON'
{"marketplaces":[
  {"name":"third","marketplaceSource":{
    "source":"https://github.com/example/plugins.git","sourceType":"git"}}
]}
JSON
cat >"${base_home}/.claude/plugins/installed_plugins.json" <<'JSON'
{"plugins":{
  "keep@third":[{"scope":"user"}],
  "new-claude@third":[{"scope":"user"}]
}}
JSON
cat >"${base_home}/.claude/plugins/known_marketplaces.json" <<'JSON'
{"third":{"source":{"repo":"example/plugins","source":"github"}}}
JSON

cat >"${base_home}/.codex/config.toml" <<'TOML'
model = "live-codex"
oauth_token = "must-not-enter-repo"
[tui]
status_line = ["git-branch", "model"]
[projects."/Users/local/project"]
trust_level = "trusted"
[mcp_servers.codex-only]
command = "/Users/local/bin/codex-server"
args = []
[mcp_servers.codex-portable]
command = "codex-server"
args = ["--stdio"]
[mcp_servers.shared]
url = "https://shared.test/mcp"
TOML
cat >"${base_home}/.claude/settings.json" <<'JSON'
{
  "cacheDir": "/Users/local/cache",
  "env": {"SAFE": "live", "SECRET_TOKEN": "must-not-enter-repo"},
  "model": "live-claude",
  "oauthToken": "must-not-enter-repo",
  "permissions": {"allow": ["Read", "mcp__shared__*"]}
}
JSON
cat >"${base_home}/.claude.json" <<'JSON'
{
  "mcpServers": {
    "claude-only": {
      "args": [],
      "command": "claude-server",
      "env": {"SECRET_TOKEN": "must-not-enter-repo"},
      "type": "stdio"
    },
    "shared": {"type": "http", "url": "https://shared.test/mcp"}
  },
  "oauthAccount": {"token": "must-not-enter-repo"}
}
JSON
cat >"${base_home}/.pi/agent/settings.json" <<'JSON'
{
  "apiKeys": {"fixture": "must-not-enter-repo"},
  "authToken": "must-not-enter-repo",
  "deviceId": "local-device",
  "packages": ["npm:example@2"],
  "terminal": {"trueColor": true},
  "theme": "live-theme",
  "trackingId": "local-tracking"
}
JSON
cat >"${base_home}/.agents/mcp.json" <<'JSON'
{
  "mcpServers": {
    "pi-only": {
      "args": [],
      "command": "pi-server",
      "env": {"SECRET_TOKEN": "must-not-enter-repo"}
    },
    "shared": {"url": "https://shared.test/mcp"}
  }
}
JSON

git_template="${tmp_dir}/git-template"
smoke_git_fixture_init "$git_template" master --identity
smoke_git_fixture_clone "$git_template" "$base_checkout"
git -C "$base_checkout" add .
git -C "$base_checkout" commit -qm initial
initial_head="$(git -C "$base_checkout" rev-parse HEAD)"

export UV_CACHE_DIR="$UV_CACHE_REAL"
export UV_PYTHON_INSTALL_DIR="$UV_PYTHON_REAL"
export REAL_GIT
export PATH="${stub_dir}:$PATH"
export SYNC_AGENTS="$SYNC"
export SKILLS_CLI="${stub_dir}/skills"

init_export_case() {
    cdir="$1"
    smoke_copy_tree "$base_dir" "$cdir"
    checkout="${cdir}/checkout"
    home_dir="${cdir}/home"
    codex_template="${checkout}/config/codex/settings.toml"
    claude_template="${checkout}/config/claude/settings.json"
    pi_template="${checkout}/config/pi/settings.json"
    repo_mcp="${checkout}/.agents/mcp-servers.json"
    codex_live="${home_dir}/.codex/config.toml"
    claude_live="${home_dir}/.claude/settings.json"
    claude_user="${home_dir}/.claude.json"
    pi_live="${home_dir}/.pi/agent/settings.json"
    pi_mcp="${home_dir}/.agents/mcp.json"
    skill_lock_repo="${checkout}/.agents/skill-lock.json"
    skill_lock_live="${home_dir}/.agents/.skill-lock.json"
    plugin_manifest="${checkout}/.agents/plugin-manifest.json"
    tool_manifest="${checkout}/.agents/tool-versions.json"
    tool_bin="${home_dir}/tool-bin"
    codex_cache="${home_dir}/.codex/plugins/cache"
    codex_plugins="${cdir}/codex-plugins.json"
    codex_marketplaces="${cdir}/codex-marketplaces.json"
    claude_plugins="${home_dir}/.claude/plugins/installed_plugins.json"
    skill_test_log="${cdir}/skill-calls.log"
    : >"$skill_test_log"

    # Herdr appends its own absolute-path hook next to the portable one.
    jq --slurpfile repo "$claude_template" \
        --arg hook "${home_dir}/.claude/hooks/herdr-agent-state.sh" '
        .hooks.SessionStart = $repo[0].hooks.SessionStart + [{
            hooks: [{command: "bash '"'"'\($hook)'"'"' session",
                timeout: 10, type: "command"}],
            matcher: "^(startup|resume|clear|compact|fork)$"}]
    ' "$claude_live" >"${claude_live}.tmp"
    mv "${claude_live}.tmp" "$claude_live"

    export HOME="$home_dir"
    export EXPORT_GIT_DIR="$checkout"
    export CODEX_HOME="${home_dir}/.codex"
    export CODEX_CONFIG="$codex_live"
    export CODEX_SETTINGS_TEMPLATE="$codex_template"
    export CLAUDE_SETTINGS_FILE="$claude_live"
    export CLAUDE_USER_CONFIG="$claude_user"
    export CLAUDE_TEMPLATE_FILE="$claude_template"
    export PI_CODING_AGENT_DIR="${home_dir}/.pi/agent"
    export PI_SETTINGS_FILE="$pi_live"
    export PI_SETTINGS_TEMPLATE="$pi_template"
    export PI_MCP_CONFIG="$pi_mcp"
    export MCP_SERVERS="$repo_mcp"
    export SKILL_LOCK_REPO="$skill_lock_repo"
    export SKILL_LOCK_LIVE="$skill_lock_live"
    export SKILL_TEST_LOG="$skill_test_log"
    export PLUGIN_MANIFEST="$plugin_manifest"
    export CLAUDE_MANIFEST="$plugin_manifest"
    export CODEX_PLUGIN_MANIFEST="$plugin_manifest"
    export CODEX_REMOTE_PLUGIN_CACHE="$codex_cache"
    export CODEX_PLUGIN_LIST_FILE="$codex_plugins"
    export CODEX_MARKETPLACE_LIST_FILE="$codex_marketplaces"
    export TOOL_INVENTORY="$tool_manifest"
    export TOOL_EXPORT_BIN_DIRS="$tool_bin"
}

seed_retired_skill() {
    cat >"${home_dir}/.agents/.dotfiles-applied-skill-lock.json" <<'JSON'
{
  "dismissed": {},
  "skills": {
    "managed-skill": {
      "skillPath": "package/skills/managed-skill/SKILL.md",
      "source": "example/skills",
      "sourceType": "github",
      "sourceUrl": "https://github.com/example/skills.git"
    },
    "retired-skill": {
      "skillPath": "package/skills/retired-skill/SKILL.md",
      "source": "example/skills",
      "sourceType": "github",
      "sourceUrl": "https://github.com/example/skills.git"
    }
  }
}
JSON
    jq '.skills["retired-skill"] = {
          installedAt: "local",
          skillFolderHash: "local",
          skillPath: "package/skills/retired-skill/SKILL.md",
          source: "example/skills",
          sourceType: "github",
          sourceUrl: "https://github.com/example/skills.git"
        }' "$skill_lock_live" >"${cdir}/live-with-retired.json"
    mv "${cdir}/live-with-retired.json" "$skill_lock_live"
    mkdir -p "${home_dir}/.agents/skills/retired-skill"
    printf '%s\n' '---' 'name: retired-skill' '---' \
        >"${home_dir}/.agents/skills/retired-skill/SKILL.md"
}

run_export() {
    local answer="$1" output="$2"
    shift 2
    printf '%s\n' "$answer" | env "$@" \
        "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" export \
        >"$output" 2>&1
}

run_skill_export() {
    local answer="$1" output="$2"
    shift 2
    env "$@" python3 - "$answer" "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" export-skills >"$output" 2>&1 <<'PY'
import errno
import os
import pty
import select
import signal
import sys
import time

answer, *command = sys.argv[1:]
pid, terminal = pty.fork()
if pid == 0:
    os.execv(command[0], command)

deadline = time.monotonic() + 30
output = bytearray()
while time.monotonic() < deadline:
    if not select.select([terminal], [], [], 0.25)[0]:
        continue
    try:
        chunk = os.read(terminal, 4096)
    except OSError as exc:
        if exc.errno != errno.EIO:
            raise
        break
    if not chunk:
        break
    sys.stdout.buffer.write(chunk)
    output.extend(chunk)
    if answer and b"Apply selected skill changes" in output:
        os.write(terminal, (answer + "\n").encode())
        answer = ""
else:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)
    sys.exit("interactive skill export timed out")
_, status = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(status))
PY
}

case_dirty_cancel_and_mcp() {
    local cdir checkout home_dir codex_template claude_template pi_template repo_mcp
    local codex_live claude_live claude_user pi_live pi_mcp skill_lock_repo skill_lock_live
    local plugin_manifest tool_manifest tool_bin codex_cache codex_plugins codex_marketplaces
    local claude_plugins skill_test_log label
    init_export_case "${tmp_dir}/case-dirty-mcp"

    # Dirty checkout wins before any live candidate is parsed.
    printf 'dirty\n' >"${checkout}/marker"
    cp "$codex_live" "${cdir}/codex-live.saved"
    printf 'not valid toml\n' >"$codex_live"
    if run_export y "${cdir}/dirty.log"; then
        fail "export accepted a dirty checkout"
    fi
    grep -F 'clean checkout' "${cdir}/dirty.log" >/dev/null ||
        fail "dirty checkout error missing"
    printf 'clean\n' >"${checkout}/marker"
    mv "${cdir}/codex-live.saved" "$codex_live"

    # One refusal changes neither the checkout nor live state.
    find "$home_dir" -type f -exec cksum {} + | sort >"${cdir}/live.before"
    if run_export n "${cdir}/cancel.log"; then
        fail "export ignored cancelled confirmation"
    fi
    [ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ] ||
        fail "cancelled export changed checkout"
    for label in 'Codex settings' 'Claude settings' \
        'Pi settings' 'MCP inventory' 'Skill inventory' \
        'Plugin membership' 'Tool inventory'; do
        grep -F "[PLAN] $label:" "${cdir}/cancel.log" >/dev/null ||
            { cat "${cdir}/cancel.log" >&2; fail "export plan omitted: $label"; }
    done
    grep -F '[CANDIDATE] Tool manual-tool needs a source and installer' \
        "${cdir}/cancel.log" >/dev/null ||
        fail "unknown binary was not reported for manual description"
    find "$home_dir" -type f -exec cksum {} + | sort >"${cdir}/live.after"
    cmp "${cdir}/live.before" "${cdir}/live.after" ||
        fail "cancelled export changed live state"

    # Conflicting unmanaged MCP definitions stop the whole transaction.
    jq '.mcpServers["runtime-conflict"] = {
          type: "http", url: "https://claude-conflict.test/mcp"
        }' "$claude_user" \
        >"${cdir}/claude-conflict.json"
    mv "${cdir}/claude-conflict.json" "$claude_user"
    jq '.mcpServers["runtime-conflict"] = {
          url: "https://pi-conflict.test/mcp"
        }' "$pi_mcp" >"${cdir}/pi-conflict.json"
    mv "${cdir}/pi-conflict.json" "$pi_mcp"
    if run_export y "${cdir}/conflict.log"; then
        fail "export accepted conflicting MCP definitions"
    fi
    grep -F 'Conflicting MCP definitions' "${cdir}/conflict.log" >/dev/null ||
        fail "MCP conflict was not reported"
    [ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ] ||
        fail "MCP conflict changed checkout"
    jq 'del(.mcpServers["runtime-conflict"])' "$claude_user" \
        >"${cdir}/claude-restored.json"
    mv "${cdir}/claude-restored.json" "$claude_user"
    jq 'del(.mcpServers["runtime-conflict"])' "$pi_mcp" \
        >"${cdir}/pi-conflict-restored.json"
    mv "${cdir}/pi-conflict-restored.json" "$pi_mcp"

    # Unmanaged local MCP paths stay local and do not block the export plan.
    jq --arg command "$HOME/bin/pi-server" \
        '.mcpServers["pi-only"].command = $command' "$pi_mcp" \
        >"${cdir}/pi-local.json"
    mv "${cdir}/pi-local.json" "$pi_mcp"
    if run_export n "${cdir}/local-path.log"; then
        fail "cancelled export with local MCP state succeeded"
    fi
    grep -F '[PLAN] MCP inventory:' "${cdir}/local-path.log" >/dev/null ||
        fail "local MCP state blocked the export plan"
    if grep -F 'local path or secret' "${cdir}/local-path.log" >/dev/null; then
        fail "unmanaged local MCP state was treated as export data"
    fi
}

case_skill_and_plugin_gates() {
    local cdir checkout home_dir codex_template claude_template pi_template repo_mcp
    local codex_live claude_live claude_user pi_live pi_mcp skill_lock_repo skill_lock_live
    local plugin_manifest tool_manifest tool_bin codex_cache codex_plugins codex_marketplaces
    local claude_plugins skill_test_log
    init_export_case "${tmp_dir}/case-gates"

    # Removing or renaming a managed skill cannot become an accidental export.
    mv "${home_dir}/.agents/skills/managed-skill" \
        "${cdir}/managed-skill.saved"
    if run_export y "${cdir}/removed-skill.log"; then
        fail "export accepted a removed managed skill"
    fi
    grep -F 'Removed or renamed managed skills' \
        "${cdir}/removed-skill.log" >/dev/null ||
        fail "removed managed skill was not reported"
    mv "${cdir}/managed-skill.saved" \
        "${home_dir}/.agents/skills/managed-skill"
    [ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ] ||
        fail "removed skill check changed checkout"

    # A live skill without an upstream source has nowhere to be exported to.
    mkdir -p "${home_dir}/.agents/skills/local-only"
    printf '%s\n' '---' 'name: local-only' '---' \
        >"${home_dir}/.agents/skills/local-only/SKILL.md"
    if run_export y "${cdir}/unmanaged-skill.log"; then
        fail "export accepted a skill without an upstream source"
    fi
    grep -F 'Live skills without an upstream source' \
        "${cdir}/unmanaged-skill.log" >/dev/null ||
        fail "skill without an upstream source was not reported"
    grep -F -- '  - local-only' "${cdir}/unmanaged-skill.log" >/dev/null ||
        fail "skill without an upstream source was not named"
    rm -rf "${home_dir}/.agents/skills/local-only"
    [ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ] ||
        fail "unmanaged skill check changed checkout"

    # Export accepts a removal only when the name is absent from current upstream.
    mv "${home_dir}/.agents/skills/managed-skill" \
        "${cdir}/managed-skill.saved"
    if run_export n "${cdir}/upstream-removed-skill.log" SKILL_UPSTREAM_REMOVED=true; then
        fail "cancelled upstream skill export succeeded"
    fi
    grep -F 'Accepting upstream-removed or renamed skill: managed-skill' \
        "${cdir}/upstream-removed-skill.log" >/dev/null ||
        fail "verified upstream skill removal was not accepted"
    grep -F '[PLAN] Skill inventory:' \
        "${cdir}/upstream-removed-skill.log" >/dev/null ||
        fail "verified upstream skill removal omitted the export plan"
    mv "${cdir}/managed-skill.saved" \
        "${home_dir}/.agents/skills/managed-skill"

    # Plugin provider ownership is checked before the transaction can write.
    cp "$claude_plugins" "${cdir}/claude-plugins.saved"
    jq '.plugins["foreign@openai-bundled"] = [{"scope":"user"}]' \
        "$claude_plugins" >"${cdir}/foreign-plugin.json"
    mv "${cdir}/foreign-plugin.json" "$claude_plugins"
    if run_export y "${cdir}/provider.log"; then
        fail "export accepted a plugin from the wrong provider"
    fi
    grep -F 'Provider-specific marketplaces' "${cdir}/provider.log" \
        >/dev/null || fail "plugin provider error was not reported"
    mv "${cdir}/claude-plugins.saved" "$claude_plugins"
    [ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ] ||
        fail "plugin provider check changed checkout"

    seed_retired_skill

    # Non-portable local-source skills fail before the plan prompt.
    cp "$skill_lock_live" "${cdir}/live-before-local-source.json"
    jq '.skills["local-source"] = {
          source: "/Users/local/skills",
          sourceType: "local",
          sourceUrl: "/Users/local/skills"
        }' "$skill_lock_live" >"${cdir}/live-local-source.json"
    mv "${cdir}/live-local-source.json" "$skill_lock_live"
    mkdir -p "${home_dir}/.agents/skills/local-source"
    printf '%s\n' '---' 'name: local-source' '---' \
        >"${home_dir}/.agents/skills/local-source/SKILL.md"
    if run_export y "${cdir}/local-source.log"; then
        fail "export accepted a skill with a local source"
    fi
    grep -F 'Live skills with non-portable sources cannot be exported' \
        "${cdir}/local-source.log" >/dev/null ||
        fail "non-portable local skill error missing"
    grep -F 'local-source (local: /Users/local/skills)' \
        "${cdir}/local-source.log" >/dev/null ||
        fail "non-portable local skill was not named"
    if grep -F 'Apply this export plan?' "${cdir}/local-source.log" >/dev/null; then
        fail "non-portable local skill reached the export confirmation prompt"
    fi
    rm -rf "${home_dir}/.agents/skills/local-source"
    mv "${cdir}/live-before-local-source.json" "$skill_lock_live"
    [ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ] ||
        fail "non-portable local skill check changed checkout"

    # A local replacement sharing a retired skill name from a different source is NOT skipped.
    cp "$skill_lock_live" "${cdir}/live-before-replaced.json"
    jq '.skills["retired-skill"].source = "example/replacement" |
        .skills["retired-skill"].sourceUrl = "https://github.com/example/replacement.git"' \
        "$skill_lock_live" >"${cdir}/live-replaced.json"
    mv "${cdir}/live-replaced.json" "$skill_lock_live"
    if run_export n "${cdir}/replaced-retired.log"; then
        fail "cancelled export with replaced retired skill succeeded"
    fi
    grep -F '"retired-skill"' "${cdir}/replaced-retired.log" >/dev/null ||
        fail "replaced retired skill was wrongly skipped from export plan"
    mv "${cdir}/live-before-replaced.json" "$skill_lock_live"

    # Local Codex marketplace snapshots export without invoking codex CLI.
    cp "$codex_live" "${cdir}/codex-live.saved"
    mkdir -p \
        "${home_dir}/.codex/.tmp/marketplaces/third/.agents/plugins" \
        "${home_dir}/.codex/plugins/cache/third/keep-market/v1" \
        "${home_dir}/.codex/plugins/cache/third/new-market/v1"
    cat >"${home_dir}/.codex/.tmp/marketplaces/third/.agents/plugins/marketplace.json" <<'JSON'
{"name":"third","plugins":[{"name":"keep-market"},{"name":"new-market"}]}
JSON
    cat >>"$codex_live" <<'TOML'
[marketplaces.third]
source_type = "git"
source = "https://github.com/example/plugins.git"
[plugins."keep-market@third"]
enabled = true
[plugins."new-market@third"]
enabled = true
TOML
    if run_export n "${cdir}/local-codex-plugins.log" \
        -u CODEX_PLUGIN_LIST_FILE -u CODEX_MARKETPLACE_LIST_FILE; then
        fail "cancelled export with local Codex marketplace state succeeded"
    fi
    grep -F '"new-market@third"' "${cdir}/local-codex-plugins.log" >/dev/null ||
        fail "export did not read Codex marketplace plugins locally from codex-toml.py"
    [ ! -s "$skill_test_log" ] ||
        fail "export staged skills before approval"
}

case_preflight_rollback_and_apply() {
    local cdir checkout home_dir codex_template claude_template pi_template repo_mcp
    local codex_live claude_live claude_user pi_live pi_mcp skill_lock_repo skill_lock_live
    local plugin_manifest tool_manifest tool_bin codex_cache codex_plugins codex_marketplaces
    local claude_plugins skill_test_log
    init_export_case "${tmp_dir}/case-apply"
    seed_retired_skill

    if run_export y "${cdir}/failed-preflight.log" SKILL_STAGE_FAIL=true; then
        fail "export accepted an unavailable skill source"
    fi
    [ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ] ||
        fail "failed skill preflight changed checkout"
    grep -E -- '--skill new-managed --agent codex' \
        "$skill_test_log" >/dev/null ||
        fail "approved export did not preflight added skills"
    if grep -F 'managed-skill' "$skill_test_log" >/dev/null; then
        fail "approved export unnecessarily staged unchanged skills"
    fi
    if grep -F 'retired-skill' "$skill_test_log" >/dev/null; then
        fail "approved export staged a retired managed skill"
    fi
    grep -F 'Skipping retired managed skills pending sync: retired-skill' \
        "${cdir}/failed-preflight.log" >/dev/null ||
        fail "retired managed skill skip was not logged"
    find "$home_dir" -type f -exec cksum {} + | sort \
        >"${cdir}/live.apply-before"

    # An apply failure restores every checkout target.
    if run_export y "${cdir}/rollback.log" \
        FAIL_COPY_TARGET="$claude_template" \
        FAIL_COPY_MARKER="${cdir}/copy-failed"; then
        fail "export ignored an apply failure"
    fi
    grep -F 'rolling back checkout' "${cdir}/rollback.log" >/dev/null ||
        fail "export did not report rollback"
    [ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ] ||
        fail "failed export did not restore checkout"

    # Approval updates only the checkout and leaves Git index/history untouched.
    run_export y "${cdir}/apply.log" || {
        cat "${cdir}/apply.log" >&2
        fail "approved export failed"
    }
    jq -e '
        .model == "live-claude" and
        .env == {SAFE: "live"} and
        .permissions.allow == ["Read"] and
        (has("oauthToken") | not)
    ' "$claude_template" >/dev/null || fail "Claude allowlist export failed"
    jq -e '
        [.hooks.SessionStart[].hooks[].command] ==
            ["bash \"$HOME/.claude/hooks/herdr-agent-state.sh\" session"]
    ' "$claude_template" >/dev/null ||
        fail "Claude export kept a Herdr absolute-path hook"
    jq -e '
        . as $settings |
        $settings.theme == "live-theme" and
        $settings.terminal.trueColor == true and
        $settings.packages == ["npm:example"] and
        (["apiKeys", "authToken", "deviceId", "trackingId"] |
            all(. as $key | $settings | has($key) | not))
    ' "$pi_template" >/dev/null || fail "Pi allowlist export failed"
    grep -F 'model = "live-codex"' "$codex_template" >/dev/null ||
        fail "Codex allowlist export failed"
    jq -e '
        (.skills | keys) == ["managed-skill", "new-managed"] and
        .skills["managed-skill"].skillPath ==
            "package/skills/managed-skill/SKILL.md" and
        (.skills | all(has("commit") | not))
    ' "$skill_lock_repo" >/dev/null || fail "managed skill export failed"
    jq -e '
        .plugins.keep == {claude: "keep@third", codex: "plugin_keep"} and
        .plugins["new-codex"].codex == "plugin_new" and
        .plugins["new-claude"].claude == "new-claude@third" and
        .codexPlugins == ["keep-market@third", "new-market@third"] and
        (.marketplaces | keys) == ["third"] and
        (.codexMarketplaces | keys) == ["third"]
    ' "$plugin_manifest" >/dev/null || fail "plugin membership export failed"
    jq -e '
        [.tools[] | select(.package == "portable-cli")] == [{
          channel: "latest", command: "portable-cli", group: "agents",
          installer: "npm", name: "portable-cli", package: "portable-cli"
        }] and
        ([.tools[].command] | index("manual-tool")) == null
    ' "$tool_manifest" >/dev/null || fail "portable tool export failed"
    if grep -F 'must-not-enter-repo' \
        "$codex_template" "$claude_template" \
        "$pi_template" "$repo_mcp" "$skill_lock_repo" "$plugin_manifest" \
        "$tool_manifest" \
        >/dev/null; then
        fail "export wrote a credential"
    fi
    if grep -F "$HOME/" \
        "$codex_template" "$claude_template" \
        "$pi_template" "$repo_mcp" >/dev/null; then
        fail "export wrote a local path"
    fi
    jq -e '
        keys == [
          "claude-only", "codex-portable", "pi-only", "shared"
        ] and
        .["claude-only"] == {
          type: "stdio", command: "claude-server", args: []
        } and
        .["codex-portable"] == {
          type: "stdio", command: "codex-server", args: ["--stdio"]
        } and
        .shared == {type: "http", url: "https://repo.test/mcp"}
    ' "$repo_mcp" >/dev/null ||
        fail "MCP export mishandled portable or local-only state"
    git -C "$checkout" diff --cached --quiet || fail "export staged changes"
    [ "$(git -C "$checkout" rev-parse HEAD)" = "$initial_head" ] ||
        fail "export created a commit"
    git -C "$checkout" status --porcelain --untracked-files=all |
        awk '{print $2}' | sort \
        >"${cdir}/changed"
    printf '%s\n' \
        .agents/mcp-servers.json \
        .agents/plugin-manifest.json \
        .agents/skill-lock.json \
        .agents/tool-versions.json \
        config/claude/settings.json \
        config/codex/settings.toml \
        config/pi/settings.json | sort >"${cdir}/expected-changed"
    cmp "${cdir}/expected-changed" "${cdir}/changed" ||
        fail "export changed files outside its plan"
    find "$home_dir" -type f -exec cksum {} + | sort >"${cdir}/live.final"
    cmp "${cdir}/live.apply-before" "${cdir}/live.final" ||
        fail "approved export changed live state"

    git -C "$checkout" add -A
    git -C "$checkout" commit -qm 'fixture: exported state'
    : >"$skill_test_log"
    run_export n "${cdir}/unchanged.log" SKILL_STAGE_FAIL=true ||
        fail "unchanged export did not finish without approval"
    [ ! -s "$skill_test_log" ] || fail "unchanged export staged skills"
    [ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ] ||
        fail "unchanged export changed checkout"
}

prepare_interactive_baseline() {
    seed_retired_skill
    export SKILL_MENU_LOG="${cdir}/menu"
    jq '.skills["new-managed"] = {
            skillPath: "package/skills/new-managed/SKILL.md",
            source: "example/skills",
            sourceType: "github",
            sourceUrl: "https://github.com/example/skills.git"
        } | .skills["keep-missing"] = (.skills["managed-skill"] |
            .skillPath = "package/skills/keep-missing/SKILL.md")' \
        "$skill_lock_repo" >"${cdir}/baseline-lock"
    mv "${cdir}/baseline-lock" "$skill_lock_repo"
    git -C "$checkout" add -A
    git -C "$checkout" commit -qm 'fixture: baseline for interactive export'
    interactive_head=$(git -C "$checkout" rev-parse HEAD)
    rm -r "${home_dir}/.agents/skills/managed-skill"
    local skill
    for skill in added local-only; do
        mkdir -p "${home_dir}/.agents/skills/$skill"
        printf '%s\n' '---' "name: $skill" '---' >"${home_dir}/.agents/skills/$skill/SKILL.md"
    done
    jq '.skills["added"] = (.skills["new-managed"] |
        .skillPath = "package/skills/added/SKILL.md" | .deviceId = "local") |
        .skills["new-managed"] |= (.source = "example/replacement" |
            .sourceUrl = "https://github.com/example/replacement.git" |
            .runtimeName = "New Managed")' \
        "$skill_lock_live" >"${cdir}/modified-lock"
    mv "${cdir}/modified-lock" "$skill_lock_live"
    find "$home_dir" -type f -exec cksum {} + | sort >"${cdir}/interactive.before"
}

case_interactive_gates() {
    local cdir checkout home_dir codex_template claude_template pi_template repo_mcp
    local codex_live claude_live claude_user pi_live pi_mcp skill_lock_repo skill_lock_live
    local plugin_manifest tool_manifest tool_bin codex_cache codex_plugins codex_marketplaces
    local claude_plugins skill_test_log interactive_head
    init_export_case "${tmp_dir}/case-interactive-gates"
    prepare_interactive_baseline

    assert_clean_skill_export() {
        [ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ] ||
            fail "unapproved skill export changed checkout"
    }

    if "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" export-skills \
            </dev/null >"${cdir}/no-terminal.log" 2>&1; then
        fail "export unexpectedly succeeded without terminal approval"
    fi
    grep -F 'interactive terminal' "${cdir}/no-terminal.log" >/dev/null
    run_skill_export '' "${cdir}/no-selection.log" SKILL_SELECTION='' ||
        fail "interactive export failed with no selection"
    assert_clean_skill_export
    run_skill_export '' "${cdir}/escape.log" SKILL_SELECTION=cancel ||
        fail "interactive export failed on Escape"
    assert_clean_skill_export
    run_skill_export n "${cdir}/declined.log" SKILL_SELECTION=managed-skill ||
        fail "interactive export failed on refusal"
    assert_clean_skill_export
    if run_skill_export y "${cdir}/stage-failure.log" \
        SKILL_SELECTION=added SKILL_STAGE_FAIL=true; then
        fail "interactive export ignored staging failure"
    fi
    grep -F 'Failed to stage current skills' "${cdir}/stage-failure.log" >/dev/null
    assert_clean_skill_export
    : >"$skill_test_log"
    run_skill_export y "${cdir}/remove-only.log" \
        SKILL_SELECTION=managed-skill SKILL_STAGE_FAIL=true || {
        cat "${cdir}/remove-only.log" >&2
        fail "remove-only interactive export unnecessarily staged skills"
    }
    [ ! -s "$skill_test_log" ] ||
        fail "remove-only interactive export invoked skills CLI"
    git -C "$checkout" checkout -- .agents/skill-lock.json
    assert_clean_skill_export

    mv "$skill_lock_live" "${cdir}/saved-live-lock"
    printf 'broken JSON\n' >"$skill_lock_live"
    if run_skill_export y "${cdir}/broken.log" SKILL_SELECTION=managed-skill; then
        fail "interactive export accepted a malformed global lock"
    fi
    grep -F 'Invalid live skill lock' "${cdir}/broken.log" >/dev/null
    jq '.skills["new-managed"].source = 123' "${cdir}/saved-live-lock" >"$skill_lock_live"
    if run_skill_export y "${cdir}/bad-source.log" SKILL_SELECTION=managed-skill; then
        fail "interactive export accepted a global lock with invalid source metadata"
    fi
    grep -F 'Invalid live skill lock' "${cdir}/bad-source.log" >/dev/null
    mv "${cdir}/saved-live-lock" "$skill_lock_live"
    assert_clean_skill_export
}

case_interactive_apply() {
    local cdir checkout home_dir codex_template claude_template pi_template repo_mcp
    local codex_live claude_live claude_user pi_live pi_mcp skill_lock_repo skill_lock_live
    local plugin_manifest tool_manifest tool_bin codex_cache codex_plugins codex_marketplaces
    local claude_plugins skill_test_log interactive_head
    init_export_case "${tmp_dir}/case-interactive-apply"
    prepare_interactive_baseline

    run_skill_export y "${cdir}/interactive.log" \
        SKILL_SELECTION=managed-skill,new-managed,added || {
        cat "${cdir}/interactive.log" >&2
        fail "interactive skill export failed"
    }
    grep -F 'Not exportable: local skills without an upstream source' \
        "${cdir}/interactive.log" >/dev/null
    grep -F 'local-only' "${cdir}/interactive.log" >/dev/null
    grep -Fx $'managed-skill\tREMOVE\thttps://github.com/example/skills.git' "$SKILL_MENU_LOG"
    if grep -F 'retired-skill' "$SKILL_MENU_LOG" >/dev/null; then
        fail "interactive export offered a retired managed skill as an addition"
    fi
    grep -Fx $'added\tADD\thttps://github.com/example/skills.git' "$SKILL_MENU_LOG"
    grep -Fx $'new-managed\tCHANGE SOURCE\thttps://github.com/example/skills.git -> https://github.com/example/replacement.git' "$SKILL_MENU_LOG"
    jq -e --slurpfile before <(git -C "$checkout" show HEAD:.agents/skill-lock.json) '
        (.skills | keys) == ["added", "keep-missing", "new-managed"] and
        .skills["keep-missing"] == $before[0].skills["keep-missing"] and
        .skills["new-managed"].source == "example/replacement" and
        .skills["new-managed"].runtimeName == "New Managed" and
        .skills.added == {skillPath: "package/skills/added/SKILL.md",
            source: "example/skills", sourceType: "github",
            sourceUrl: "https://github.com/example/skills.git"}
    ' "$skill_lock_repo" >/dev/null || fail "interactive export applied the wrong selection"
    [ "$(git -C "$checkout" status --porcelain --untracked-files=all)" = ' M .agents/skill-lock.json' ] ||
        fail "interactive export changed something besides the unstaged lock"
    [ "$(git -C "$checkout" rev-parse HEAD)" = "$interactive_head" ] ||
        fail "interactive export created a commit"
    find "$home_dir" -type f -exec cksum {} + | sort >"${cdir}/interactive.after"
    cmp "${cdir}/interactive.before" "${cdir}/interactive.after" ||
        fail "interactive export changed live state"
}

smoke_parallel_init "${tmp_dir}/parallel" 5
smoke_parallel_add "dirty-cancel-mcp" case_dirty_cancel_and_mcp
smoke_parallel_add "skill-and-plugin-gates" case_skill_and_plugin_gates
smoke_parallel_add "preflight-rollback-apply" case_preflight_rollback_and_apply
smoke_parallel_add "interactive-gates" case_interactive_gates
smoke_parallel_add "interactive-apply" case_interactive_apply
smoke_parallel_wait

echo "[INFO] transactional export smoke test passed"
