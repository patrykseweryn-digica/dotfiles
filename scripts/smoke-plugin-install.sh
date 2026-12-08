#!/bin/bash
set -eu
repo="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${repo}/scripts/host-tools.sh"
task_dir="$(mktemp -d)"
trap 'rm -rf "$task_dir"' EXIT
set_smoke_base_path "$task_dir"
# The machine group setting must not change fixture results.
use_full_selection "$task_dir"
just_bin="$(command -v just)"
uv_bin="$(command -v uv)"
# Disposable HOMEs share uv caches; a fresh Python download per HOME is flaky.
UV_CACHE_DIR="${UV_CACHE_DIR:-$("$uv_bin" cache dir)}"
UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-$("$uv_bin" python dir)}"
export UV_CACHE_DIR UV_PYTHON_INSTALL_DIR
mkdir -p "$task_dir/fixture/scripts" "$task_dir/stubs"
cp "$repo/justfile" "$task_dir/fixture/justfile"
cat > "$task_dir/manifest.json" <<'JSON'
{"plugins":{},"marketplaces":{},"codexPlugins":["required@official"],
 "codexMarketplaces":{"official":"https://example.test/official.git"}}
JSON
cat > "$task_dir/codex" <<'STUB'
#!/bin/bash
set -eu
state="$HOME/.codex"
printf '%s\n' "$*" >> "$state/calls"
case "$*" in
'--version') echo 'codex 0.154.0' ;;
'plugin list --json') cat "$state/plugins.json" ;;
'plugin marketplace list --json') cat "$state/marketplaces.json" ;;
'plugin marketplace add https://example.test/official.git')
    mkdir -p "$state/.tmp/marketplaces"
    jq '.marketplaces += [{name:"official",marketplaceSource:{sourceType:"git",
        source:"https://example.test/official.git"}}]' "$state/marketplaces.json" > "$state/next"
    mv "$state/next" "$state/marketplaces.json" ;;
'plugin add required@official')
    jq -e '.marketplaces | any(.[]; .name == "official")' "$state/marketplaces.json" >/dev/null
    [ "${FAIL_PLUGIN:-false}" = false ] || { echo 'download interrupted' >&2; exit 22; }
    jq '.installed |= (map(select(.pluginId != "required@official")) +
        [{pluginId:"required@official",installed:true,enabled:true,
          marketplaceSource:{sourceType:"git"}}])' "$state/plugins.json" > "$state/next"
    mv "$state/next" "$state/plugins.json" ;;
*) echo "Unexpected codex command: $*" >&2; exit 1 ;;
esac
STUB
cat > "$task_dir/fixture/scripts/agent-tools.sh" <<'STUB'
#!/bin/bash
set -eu
[ "$(node --version)" = fixture-node ]
cp "$PLUGIN_TEST_DIR/codex" "$HOME/.local/bin/codex"
chmod +x "$HOME/.local/bin/codex"
STUB
cat > "$task_dir/fixture/install.sh" <<'STUB'
#!/bin/bash
set -eu
source "$PLUGIN_TEST_REPO/install.sh"
# Keep the full main flow; replace unrelated external installers.
load_env() { :; }
setup_repo_git() { :; }
install_uv() { :; }
install_zsh() { :; }
install_oh_my_zsh() { :; }
install_tools() { :; }
install_fonts() { :; }
install_terminal_colors() { :; }
install_macos_apps() { :; }
install_tmux_plugins() { :; }
prek() { return 1; }
install_node() {
    mkdir -p "$HOME/.local/share/mise/node/bin"
    printf '#!/bin/sh\necho fixture-node\n' \
        > "$HOME/.local/share/mise/node/bin/node"
    chmod +x "$HOME/.local/share/mise/node/bin/node"
}
activate_node() { export PATH="$HOME/.local/share/mise/node/bin:$PATH"; }
setup_dotfiles() { "$PLUGIN_TEST_REPO/sync-agents.sh" install; }
DOTFILES_DIR="$PLUGIN_TEST_DIR/fixture"
main
STUB
cat > "$task_dir/stubs/uname" <<'STUB'
#!/bin/sh
if [ "$1" = -s ]; then echo "$TEST_OS"; else echo "$TEST_ARCH"; fi
STUB
printf '#!/bin/sh\nexit 0\n' > "$task_dir/stubs/pi"
ln -s "$uv_bin" "$task_dir/stubs/uv"
chmod +x "$task_dir/fixture/install.sh" "$task_dir/fixture/scripts/agent-tools.sh" "$task_dir/stubs/pi" "$task_dir/stubs/uname"
printf '{"skills":{}}\n' > "$task_dir/skills.json"
printf 'local MCP state\n' > "$task_dir/mcp-sentinel"
export PI_MCP_CONFIG="$task_dir/mcp-sentinel"
export PLUGIN_TEST_DIR="$task_dir" PLUGIN_TEST_REPO="$repo"

run_plugin_case() {
    local platform="$1" state="$2"
    local TEST_OS="${platform%-*}" TEST_ARCH="${platform#*-}"
    export TEST_OS TEST_ARCH
    local runs='1 2'
    [ "$platform" = Linux-x86_64 ] || runs=1
    local case_dir="$task_dir/case-${platform}-${state}"
    local task_home="$case_dir/$platform $state home"
    local output="$case_dir/output"
    mkdir -p "$task_home/.codex"
    printf '{"installed":[]}\n' > "$task_home/.codex/plugins.json"
    printf '{"marketplaces":[]}\n' > "$task_home/.codex/marketplaces.json"
    if [ "$state" = partial ] || [ "$state" = complete ]; then
        printf '{"installed":[{"pluginId":"required@official","installed":true,"enabled":%s,"marketplaceSource":{"sourceType":"git"}},{"pluginId":"extra@extra","installed":true,"enabled":true,"marketplaceSource":{"sourceType":"git"}}]}\n' \
            "$([ "$state" = complete ] && echo true || echo false)" > "$task_home/.codex/plugins.json"
    fi
    run_install() {
        env -u XDG_CONFIG_HOME \
            -u CODEX_PLUGIN_LIST_FILE -u CODEX_MARKETPLACE_LIST_FILE \
            -u PI_MCP_CONFIG \
            -u PI_CODING_AGENT_DIR -u PI_SKILLS_DIR -u PI_SETTINGS_FILE \
            -u CLAUDE_SETTINGS_FILE -u CLAUDE_USER_CONFIG \
            HOME="$task_home" CODEX_HOME="$task_home/.codex" \
            CODEX_REMOTE_PLUGIN_CACHE="$task_home/.codex/remote" \
            CODEX_CONFIG="$task_home/.codex/config.toml" \
            SKILL_LOCK_LIVE="$task_home/.agents/.skill-lock.json" \
            SKILL_LOCK_REPO="$task_dir/skills.json" \
            CODEX_PLUGIN_MANIFEST="$task_dir/manifest.json" \
            CLAUDE_MANIFEST="$task_dir/manifest.json" \
            PATH="$task_dir/stubs:${SMOKE_BASE_PATH}" \
            "$just_bin" --justfile "$task_dir/fixture/justfile" install \
            > "$output" 2>&1
    }
    if [ "$state" = retry ]; then
        if FAIL_PLUGIN=true run_install; then echo 'Failed install passed' >&2; exit 1; fi
        rg -q 'required@official' "$output"
        rg -q 'download interrupted' "$output"
    fi
    local _run
    for _run in $runs; do
        run_install || { cat "$output" >&2; exit 1; }
        jq -e '.installed | any(.[]; .pluginId == "required@official" and .enabled)' \
            "$task_home/.codex/plugins.json" >/dev/null
    done
    if [ "$state" = partial ] || [ "$state" = complete ]; then
        jq -e '.installed | any(.[]; .pluginId == "extra@extra")' "$task_home/.codex/plugins.json" >/dev/null
    fi
    [ "$(rg -c '^plugin add required@official$' "$task_home/.codex/calls" || true)" = \
        "$([ "$state" = complete ] && echo '' || { [ "$state" = retry ] && echo 2 || echo 1; })" ]
}

# All states and a repeat run on one platform; uname only differs elsewhere.
smoke_parallel_init "$task_dir/parallel" 7
for test_case in 'Linux-x86_64 empty' 'Linux-x86_64 partial' \
    'Linux-x86_64 complete' 'Linux-x86_64 retry' \
    'Linux-arm64 empty' 'Darwin-x86_64 empty' 'Darwin-arm64 empty'; do
    platform="${test_case% *}"
    state="${test_case#* }"
    smoke_parallel_add "${platform}-${state}" run_plugin_case "$platform" "$state"
done
smoke_parallel_wait

[ "$(cat "$task_dir/mcp-sentinel")" = 'local MCP state' ]
echo '[INFO] Full install plugin smoke test passed (external installers simulated)'
