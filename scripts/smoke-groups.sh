#!/bin/bash
# Drive public Make commands with these selections: no setting (migrates to
# required nodes, dev/lint, dev/hooks and work/identity), required nodes
# only, all groups, single-element exclusions, an unknown path, and an
# excluded required node. Old DOTFILES_GROUPS settings migrate once. Install,
# sync, upgrade, status, and agent plans skip by install tree path.
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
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
PYTHON_BIN="$(command -v python3)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
set_smoke_base_path "$tmp_dir"
git_template="${tmp_dir}/git-template"
git_id_template="${tmp_dir}/git-id-template"
smoke_git_fixture_init "$git_template" master
smoke_git_fixture_init "$git_id_template" master --identity
stub_dir="${tmp_dir}/stubs"
calls="${tmp_dir}/calls.log"
mkdir -p "$stub_dir" "${tmp_dir}/fixture"
: >"$calls"

# Network clients must never run; each call is recorded as a failure.
# Offline `gh dash --version` is allowed because git/gh-dash is required.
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

write_env() {
    local file="$1"
    shift
    printf '%s\n' 'EMAIL=test@example.com' 'WORK_EMAIL=work@example.com' \
        'EDITOR=vim' "$@" >"$file"
}
write_env "${tmp_dir}/none.env"
write_env "${tmp_dir}/core.env" 'DOTFILES_SELECTION='
write_env "${tmp_dir}/all.env" 'DOTFILES_SELECTION=editors,dev,agents,apps,work'
write_env "${tmp_dir}/unknown.env" 'DOTFILES_SELECTION="dev, gaming"'
write_env "${tmp_dir}/required.env" 'DOTFILES_SELECTION=agents,-cli/files/bat'
write_env "${tmp_dir}/old-unknown.env" 'DOTFILES_GROUPS="core, gaming"'
write_env "${tmp_dir}/old-no-core.env" 'DOTFILES_GROUPS=agents'

case "$(uname -s)" in
Darwin)
    ghostty_target='Library/Application Support/com.mitchellh.ghostty/config.ghostty'
    vscode_settings_target='Library/Application Support/Code/User/settings.json'
    ;;
*)
    ghostty_target=''
    vscode_settings_target='.config/Code/User/settings.json'
    ;;
esac

# Install: the real main flow with external installers replaced by loggers.
cp "${DOTFILES_DIR}/Makefile" "${tmp_dir}/fixture/Makefile"
cp "${DOTFILES_DIR}/justfile" "${tmp_dir}/fixture/justfile"
cat >"${tmp_dir}/fixture/install.sh" <<'STUB'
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
chmod +x "${tmp_dir}/fixture/install.sh"

run_install() {
    local case_name="$1"
    HOME="${tmp_dir}/${case_name}-home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE="$case_name" \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="${tmp_dir}/${case_name}.env" \
        DOTFILES_SCREEN="${DOTFILES_SCREEN:-yes}" \
        DOTFILES_SKIP_SSH=true \
        "$MAKE_BIN" --no-print-directory -C "${tmp_dir}/fixture" install \
        >"${tmp_dir}/install.log" 2>&1
}

expect_log() {
    grep -F -- "$2" "${tmp_dir}/$1.log" >/dev/null ||
        fail "$3 (missing '$2' in $1.log)"
}

reject_log() {
    if grep -F -- "$2" "${tmp_dir}/$1.log" >/dev/null; then
        fail "$3 (unexpected '$2' in $1.log)"
    fi
}

if [ "$(uname -s)" = Darwin ]; then
    all_steps='uv zsh oh-my-zsh cli-tools fonts node node-activation developer-tools
macos-apps tmux-plugins firstmate agent-apps agent-config'
    core_steps='uv zsh oh-my-zsh cli-tools fonts node node-activation developer-tools
tmux-plugins'
else
    all_steps='uv zsh oh-my-zsh cli-tools fonts node node-activation developer-tools
terminal-colors macos-apps tmux-plugins firstmate agent-apps agent-config'
    core_steps='uv zsh oh-my-zsh cli-tools fonts node node-activation developer-tools
terminal-colors tmux-plugins'
fi

for case_name in none core all unknown required old-unknown old-no-core; do
    mkdir -p "${tmp_dir}/${case_name}-home"
done

# All groups install every step and link.
run_install all || {
    cat "${tmp_dir}/install.log" >&2
    fail "install with all groups failed"
}
for name in $all_steps; do
    grep -Fx "step $name" "$calls" >/dev/null ||
        fail "install with all groups skipped step: $name"
done
for target in .zshrc .claude/CLAUDE.md "$vscode_settings_target"; do
    [ -L "${tmp_dir}/all-home/${target}" ] ||
        fail "install with all groups omitted link: $target"
done
if [ -n "$ghostty_target" ]; then
    [ -L "${tmp_dir}/all-home/${ghostty_target}" ] ||
        fail "install with all groups omitted link: $ghostty_target"
else
    [ ! -e "${tmp_dir}/all-home/.config/ghostty/config" ] &&
        [ ! -L "${tmp_dir}/all-home/.config/ghostty/config" ] ||
        fail "Linux install unexpectedly created .config/ghostty/config"
fi
reject_log install 'not selected' "install with all groups skipped a path"
echo "[INFO] install: all groups install every element"

# Required nodes only, and no setting, run required steps (including Node
# under dev/runtimes/node) and skip unselected paths by install tree path.
for case_name in core none; do
    : >"$calls"
    run_install "$case_name" || {
        cat "${tmp_dir}/install.log" >&2
        fail "$case_name install failed"
    }
    for name in $all_steps; do
        if grep -Fx "step $name" "$calls" >/dev/null; then
            case " $(echo $core_steps) " in
            *" $name "*) ;;
            *) fail "$case_name install ran unselected step: $name" ;;
            esac
        else
            case " $(echo $core_steps) " in
            *" $name "*) fail "$case_name install skipped required step: $name" ;;
            esac
        fi
    done
    home="${tmp_dir}/${case_name}-home"
    [ -L "${home}/.zshrc" ] || fail "$case_name install omitted .zshrc"
    if [ -n "$ghostty_target" ]; then
        [ -L "${home}/${ghostty_target}" ] || fail "$case_name install omitted ${ghostty_target}"
    else
        [ ! -e "${home}/.config/ghostty/config" ] &&
            [ ! -L "${home}/.config/ghostty/config" ] ||
            fail "$case_name Linux install created .config/ghostty/config"
    fi
    for target in .claude/CLAUDE.md .codex/AGENTS.md "$vscode_settings_target"; do
        [ ! -e "${home}/${target}" ] && [ ! -L "${home}/${target}" ] ||
            fail "$case_name install created unselected link: $target"
    done
    [ ! -e "${home}/.config/ruff" ] && [ ! -L "${home}/.config/ruff" ] ||
        fail "$case_name install created optional dev/lint/ruff link"
    [ ! -d "${home}/.claude" ] ||
        fail "$case_name install created agent directories"
    expect_log install '[SKIP] macOS apps (apps): not selected' \
        "$case_name install did not name the skipped apps path"
    expect_log install '[SKIP] Firstmate setup (agents/firstmate): not selected' \
        "$case_name install did not name the skipped firstmate path"
    expect_log install '[SKIP] agent config (agents): not selected' \
        "$case_name install did not name the skipped agents config path"
    grep -E "^\[INFO\] +skipped \(apps\): macOS apps$" \
        "${tmp_dir}/install.log" >/dev/null ||
        fail "$case_name install summary omitted the skipped path"
    grep -F 'network ' "$calls" && fail "$case_name install used the network"
done
expect_log install '[INFO] Non-interactive first install: wrote DOTFILES_SELECTION= (required nodes only)' \
    "non-interactive install without a setting did not log required-only selection"
grep -Fx 'DOTFILES_SELECTION=' \
    "${tmp_dir}/none.env" >/dev/null ||
    fail "non-interactive install without a setting did not write DOTFILES_SELECTION="
echo "[INFO] install: required only runs dev/runtimes/node and skips optional paths"

# End-to-end tool selection through public install with real agent-tools.sh.
tool_fixture="${tmp_dir}/tool-fixture"
tool_stubs="${tmp_dir}/tool-stubs"
tool_log="${tmp_dir}/tool-install.log"
mkdir -p "$tool_fixture" "$tool_stubs"
cp "${DOTFILES_DIR}/Makefile" "${tool_fixture}/Makefile"
cat >"${tool_fixture}/install.sh" <<'STUB'
#!/bin/bash
set -eu
source "$GROUPS_TEST_REPO/install.sh"
step() { printf 'step %s\n' "$1" >>"$CALLS_LOG"; }
setup_repo_git() { :; }
ensure_jq() { step jq; }
install_uv() { step uv; }
install_zsh() { step zsh; }
install_oh_my_zsh() { step oh-my-zsh; }
install_tools() { step cli-tools; }
install_fonts() { step fonts; }
install_node() { step node; }
activate_node() { step node-activation; }
install_terminal_colors() { step terminal-colors; }
install_macos_apps() { step macos-apps; }
install_tmux_plugins() { step tmux-plugins; }
setup_firstmate() { step firstmate; }
configure_agent_apps() { step agent-apps; }
sync_agent_config() { step agent-config; }
main
STUB
chmod +x "${tool_fixture}/install.sh"

cat >"${tool_stubs}/mise" <<'STUB'
#!/bin/bash
set -eu
if [ "${1:-}" = --cd ]; then shift 2; fi
case "${1:-}" in
which)
    printf '%s\n' "$HOME/.local/bin/node"
    ;;
env)
    printf 'export PATH="%s:$PATH"\n' "$HOME/.local/bin"
    ;;
install | upgrade)
    printf 'mise %s\n' "$*" >>"$TOOL_INSTALL_LOG"
    ;;
*) exit 0 ;;
esac
STUB
cat >"${tool_stubs}/uv" <<'STUB'
#!/bin/bash
if [ "${1:-}" = run ]; then
    exec "$REAL_UV_BIN" "$@"
fi
printf 'uv %s\n' "$*" >>"$TOOL_INSTALL_LOG"
STUB
cat >"${tool_stubs}/gh" <<'STUB'
#!/bin/bash
printf 'gh %s\n' "$*" >>"$TOOL_INSTALL_LOG"
STUB
for native_cmd in claude agent grok herdr treehouse no-mistakes; do
    printf '#!/bin/sh\necho "%s 1.0.0"\n' "$native_cmd" >"${tool_stubs}/${native_cmd}"
    chmod +x "${tool_stubs}/${native_cmd}"
done
chmod +x "${tool_stubs}/mise" "${tool_stubs}/uv" "${tool_stubs}/gh"
REAL_UV_BIN="$(command -v uv)"

run_tool_install() {
    local case_name="$1" selection="$2"
    local home="${tmp_dir}/tool-${case_name}-home"
    mkdir -p "${home}/.local/bin"
    ln -sf "${tool_stubs}/mise" "${home}/.local/bin/mise"
    printf '#!/bin/sh\necho "v24.0.0"\n' >"${home}/.local/bin/node"
    printf '#!/bin/sh\necho "codex 1.0.0"\n' >"${home}/.local/bin/codex"
    chmod +x "${home}/.local/bin/node" "${home}/.local/bin/codex"
    write_env "${tmp_dir}/tool-${case_name}.env" "DOTFILES_SELECTION=${selection}"
    : >"$calls"
    : >"$tool_log"
    HOME="$home" \
        PATH="${tool_stubs}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" TOOL_INSTALL_LOG="$tool_log" \
        REAL_UV_BIN="$REAL_UV_BIN" \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="${tmp_dir}/tool-${case_name}.env" \
        DOTFILES_SKIP_SSH=true \
        "$MAKE_BIN" --no-print-directory -C "$tool_fixture" install \
        >"${tmp_dir}/tool-${case_name}.log" 2>&1
}

# test_install_skips_single_excluded_tool_with_path
run_tool_install no-gnhf 'agents,-agents/tools/gnhf' || {
    cat "${tmp_dir}/tool-no-gnhf.log" >&2
    fail "install with agents,-agents/tools/gnhf failed"
}
expect_log tool-no-gnhf '[SKIP] gnhf (agents/tools/gnhf): not selected' \
    "install did not report excluded agents/tools/gnhf with path and reason"
[ -f "${tmp_dir}/tool-no-gnhf-home/.config/mise/conf.d/20-agent-tools.toml" ] || {
    cat "${tmp_dir}/tool-no-gnhf.log" >&2
    fail "install did not write 20-agent-tools.toml"
}
if grep -F 'gnhf' "$tool_log" "${tmp_dir}/tool-no-gnhf-home/.config/mise/conf.d/20-agent-tools.toml"; then
    fail "install provisioned excluded tool gnhf"
fi
grep -F 'npm:acpx' "$tool_log" >/dev/null ||
    fail "install skipped sibling tool acpx when only gnhf was excluded"

# test_install_runs_node_without_agents_selected
run_tool_install required-only '' || {
    cat "${tmp_dir}/tool-required-only.log" >&2
    fail "install with empty DOTFILES_SELECTION failed"
}
grep -Fx 'step node' "$calls" >/dev/null ||
    fail "install with empty DOTFILES_SELECTION skipped dev/runtimes/node"
expect_log tool-required-only '[SKIP] gnhf (agents/tools/gnhf): not selected' \
    "install with empty selection did not skip agent tools with path"
if grep -F 'npm:acpx' "$tool_log"; then
    fail "install with empty selection provisioned optional agent tool acpx"
fi
echo "[INFO] install: single excluded tool skips by path and Node runs without agents"

# Invalid selections and old settings fail before any machine change.
for case_name in unknown required old-unknown old-no-core; do
    : >"$calls"
    cp "${tmp_dir}/${case_name}.env" "${tmp_dir}/before.env"
    if run_install "$case_name"; then
        fail "$case_name selection passed install"
    fi
    [ ! -s "$calls" ] || fail "$case_name selection changed the machine"
    [ -z "$(ls -A "${tmp_dir}/${case_name}-home")" ] ||
        fail "$case_name selection changed HOME"
    cmp -s "${tmp_dir}/${case_name}.env" "${tmp_dir}/before.env" ||
        fail "$case_name selection changed the env file"
done
run_install unknown || true
expect_log install '[ERROR] Unknown install tree path "gaming" in DOTFILES_SELECTION' \
    "unknown path error is unclear"
expect_log install 'Run: make groups' \
    "unknown path error omitted the groups command"
run_install required || true
expect_log install '[ERROR] cli/files/bat is required; it cannot be excluded' \
    "excluded required node error is unclear"
run_install old-unknown || true
expect_log install '[ERROR] Unknown install group "gaming" in DOTFILES_GROUPS' \
    "unknown old group error is unclear"
expect_log install 'Use: core, agents, desktop' \
    "unknown old group error omitted valid groups"
run_install old-no-core || true
expect_log install '[ERROR] DOTFILES_GROUPS must include core' \
    "old setting without core error is unclear"
echo "[INFO] install: invalid selections fail before changes"

# Each old group setting migrates once, keeps its install steps, and prints
# the new selection.
while IFS='|' read -r old selection steps; do
    case_name="old-${old//,/-}"
    write_env "${tmp_dir}/${case_name}.env" "DOTFILES_GROUPS=${old}"
    mkdir -p "${tmp_dir}/${case_name}-home"
    : >"$calls"
    run_install "$case_name" || {
        cat "${tmp_dir}/install.log" >&2
        fail "install with DOTFILES_GROUPS=${old} failed"
    }
    expect_log install "[INFO] Migrated DOTFILES_GROUPS=${old} to DOTFILES_SELECTION=${selection}" \
        "DOTFILES_GROUPS=${old} did not print the migrated selection"
    [ "$(grep -E '^DOTFILES_(GROUPS|SELECTION)=' "${tmp_dir}/${case_name}.env")" = \
        "DOTFILES_SELECTION=${selection}" ] ||
        fail "DOTFILES_GROUPS=${old} did not migrate to ${selection}"
    for name in $steps; do
        grep -Fx "step $name" "$calls" >/dev/null ||
            fail "DOTFILES_GROUPS=${old} lost install step: $name"
    done
    cp "${tmp_dir}/${case_name}.env" "${tmp_dir}/before.env"
    run_install "$case_name" || fail "second install after migration failed"
    reject_log install 'Migrated' "install migrated DOTFILES_GROUPS=${old} twice"
    cmp -s "${tmp_dir}/${case_name}.env" "${tmp_dir}/before.env" ||
        fail "second install rewrote the migrated env file"
done <<'CASES'
core|dev/lint,dev/hooks,work/identity|cli-tools
core,agents|dev,agents,work/identity|cli-tools node developer-tools agent-config
core,desktop|editors/vscode,dev/lint,dev/hooks,apps,work/identity|cli-tools fonts macos-apps
core,agents,desktop|editors/vscode,dev,agents,apps,work/identity|cli-tools node fonts agent-config
CASES
echo "[INFO] install: old group settings migrate once"

# Doctor: real planners. Core tools are simulated without mise.
cat >"${stub_dir}/core-tools" <<'STUB'
#!/bin/bash
printf 'core-tools %s\n' "$*" >>"$CALLS_LOG"
case "$1" in
plan) printf 'PASS\ttools\tnone\tCore tool is available\n' ;;
install | update) ;;
*) exit 1 ;;
esac
STUB
# Provide a working mise/node stub in the doctor/sync fixture homes so required
# dev/runtimes/node checks pass without downloading Node.
for case_name in core none all; do
    mkdir -p "${tmp_dir}/${case_name}-home/.local/bin"
    ln -sf "${tool_stubs}/mise" "${tmp_dir}/${case_name}-home/.local/bin/mise"
    printf '#!/bin/sh\necho "v24.0.0"\n' >"${tmp_dir}/${case_name}-home/.local/bin/node"
    chmod +x "${tmp_dir}/${case_name}-home/.local/bin/node"
done
printf '#!/bin/sh\necho "v24.0.0"\n' >"${stub_dir}/node"
chmod +x "${stub_dir}/node"
# Agent adapters log every call. With all groups, plans are fixture rows.
# Otherwise plans come from the real scripts, which must skip by install tree path.
for adapter in sync-agents agent-tools gui-apps; do
    case "$adapter" in
    sync-agents)
        real="${DOTFILES_DIR}/sync-agents.sh"
        rows='PASS\tsettings:codex\tnone\tCodex settings match\nPASS\thooks\tnone\tHerdr hook is available\n'
        ;;
    agent-tools)
        real="${DOTFILES_DIR}/scripts/agent-tools.sh"
        rows='PASS\ttools\tnone\tCodex is available\n'
        ;;
    gui-apps)
        real="${DOTFILES_DIR}/scripts/apps.sh"
        rows='PASS\tapps\tnone\tApps match\n'
        ;;
    esac
    cat >"${stub_dir}/${adapter}" <<STUB
#!/bin/bash
printf '%s %s\n' "$adapter" "\$*" >>"\$CALLS_LOG"
case "\$*" in
'--quiet state-plan' | plan)
    [ "\$GROUPS_CASE" = all ] || exec "$real" "\$@"
    printf '$rows'
    ;;
esac
exit 0
STUB
done
chmod +x "${stub_dir}/core-tools" "${stub_dir}/sync-agents" \
    "${stub_dir}/agent-tools" "${stub_dir}/gui-apps"

# Run doctor with a group setting, in its own HOME or in another case's HOME.
run_doctor() {
    local case_name="$1" home_case="${2:-$1}"
    HOME="${tmp_dir}/${home_case}-home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE="$case_name" \
        DOTFILES_ENV_FILE="${tmp_dir}/${case_name}.env" \
        DOTFILES_SKIP_SSH=true \
        DOTFILES_VERBOSE=1 \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${stub_dir}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        GUI_APPS="${stub_dir}/gui-apps" \
        "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" status \
        >"${tmp_dir}/doctor.log" 2>&1
}

resolve_log="${tmp_dir}/resolve-calls.log"
tree_python="$(PATH="$SMOKE_BASE_PATH" bash -c 'source "$1"; install_tree_python' \
    _ "${DOTFILES_DIR}/scripts/groups.sh")" ||
    fail "could not find Python 3.11+ for resolve counter"
cat >"${tmp_dir}/python-resolve-counter" <<PYWRAP
#!/bin/bash
if [ "\${2:-}" = resolve ]; then
    printf '%s\n' "\$*" >>"${resolve_log}"
fi
exec "${tree_python}" "\$@"
PYWRAP
chmod +x "${tmp_dir}/python-resolve-counter"

: >"$calls"
: >"$resolve_log"
INSTALL_TREE_PYTHON="${tmp_dir}/python-resolve-counter" run_doctor core || {
    cat "${tmp_dir}/doctor.log" >&2
    fail "core-only doctor failed with only skipped paths"
}
[ "$(wc -l <"$resolve_log" | tr -d ' ')" -eq 1 ] ||
    fail "status called install-tree.py resolve $(wc -l <"$resolve_log" | tr -d ' ') times; expected 1"
for entry in \
    'settings:codex|Codex settings|agents/config/codex' \
    'settings:claude|Claude settings|agents/config/claude' \
    'settings:pi|Pi settings|agents/config/pi-packages' \
    'hooks|Herdr hook|agents/tools/herdr' \
    'mcp|MCP|agents/mcp' \
    'skills|Skills|agents/skills' \
    'plugins|Plugins|agents/plugins'; do
    IFS='|' read -r category label path <<<"$entry"
    expect_log doctor "[SKIP] ${category}: ${label} (${path}): not selected" \
        "core-only doctor did not skip ${category} with its install tree path"
done
for entry in 'Pi|agents/harness/pi' 'Cursor CLI|agents/harness/cursor-cli' \
    'Claude Code|agents/harness/claude-code'; do
    IFS='|' read -r tool path <<<"$entry"
    expect_log doctor "[SKIP] tools: ${tool} (${path}): not selected" \
        "core-only doctor did not skip agent tool $tool by path"
done
expect_log doctor "[SKIP] links: ${vscode_settings_target} (editors/vscode/settings): not selected" \
    "core-only doctor did not skip the VS Code settings link by path"
expect_log doctor '[PASS] links:' "core-only doctor did not check core links"
expect_log doctor '[PASS] node:' "core-only doctor did not check required dev/runtimes/node"
reject_log doctor 'group agents is not selected' "core-only doctor reported a legacy group skip"
reject_log doctor '[FAIL]' "core-only doctor reported a failure"
reject_log doctor '[UPDATE]' "core-only doctor requested an update"
reject_log doctor '[EXPORT]' "core-only doctor requested an export"
grep -F 'network ' "$calls" && fail "core-only doctor used the network"
echo "[INFO] doctor: core only passes with path-based SKIP rows and one resolve"

: >"$calls"
run_doctor all || true
reject_log doctor 'not selected' "doctor with all groups skipped a path"
grep -Fx 'agent-tools plan' "$calls" >/dev/null ||
    fail "doctor with all groups skipped agent tools"
for category in hooks node; do
    grep -E "^\[(PASS|UPDATE|FAIL)\] ${category}:" \
        "${tmp_dir}/doctor.log" >/dev/null ||
        fail "doctor with all groups did not check $category"
done
reject_log doctor '] groups:' "doctor with all groups printed a group notice"
echo "[INFO] doctor: all groups plan every group"

# A machine with required-only selection that has optional links installed gets
# one path notice per unselected installed path and keeps passing.
: >"$calls"
run_doctor none all || {
    cat "${tmp_dir}/doctor.log" >&2
    fail "doctor failed for installed paths that are not selected"
}
for path in editors/vscode/settings editors/vscode/keybindings dev/lint/ruff \
    agents/config/claude agents/config/codex agents/config/pi \
    agents/config/summarize; do
    grep -Fx "[SKIP] groups: ${path}: installed but not selected; dotfiles do not update it. Run: make enable path=${path}" \
        "${tmp_dir}/doctor.log" >/dev/null ||
        fail "doctor did not name the installed path: ${path}"
done
[ "$(grep -c '] groups:' "${tmp_dir}/doctor.log")" -eq 7 ] ||
    fail "doctor printed an unexpected number of path notices"
reject_log doctor '[FAIL]' "an installed unselected path failed doctor"
: >"$calls"
run_doctor none || true
reject_log doctor '] groups:' "doctor named a path that is not installed"
echo "[INFO] doctor: installed unselected paths get one notice each"

: >"$calls"
if run_doctor unknown; then fail "doctor accepted an unknown path"; fi
expect_log doctor '[ERROR] Unknown install tree path "gaming"' \
    "doctor did not explain the unknown path"
[ ! -s "$calls" ] || fail "doctor planned with an unknown path"
echo "[INFO] doctor: unknown path fails clearly"

# Sync: a fixture checkout with one upstream commit to fast-forward.
remote_dir="${tmp_dir}/remote.git"
checkout="${tmp_dir}/checkout"
publisher="${tmp_dir}/publisher"
git init --bare --quiet --initial-branch=master "$remote_dir"
smoke_git_fixture_clone "$git_id_template" "$checkout"
touch "${checkout}/base"
git -C "$checkout" add base
git -C "$checkout" commit --quiet -m "test: initialize fixture"
git -C "$checkout" remote add origin "$remote_dir"
git -C "$checkout" push --quiet --set-upstream origin master
git clone --quiet "$remote_dir" "$publisher"
git -C "$publisher" config user.name "Smoke Test"
git -C "$publisher" config user.email "smoke@example.com"
touch "${publisher}/upstream"
git -C "$publisher" add upstream
git -C "$publisher" commit --quiet -m "test: add upstream change"
git -C "$publisher" push --quiet

run_sync() {
    local case_name="$1" recipe="${2:-upgrade}" repo_dir="$DOTFILES_DIR"
    HOME="${tmp_dir}/${case_name}-home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE="$case_name" \
        DOTFILES_DIR="$checkout" \
        DOTFILES_ENV_FILE="${tmp_dir}/${case_name}.env" \
        DOTFILES_SKIP_SSH=true \
        UPDATE_SCRIPT="${repo_dir}/scripts/update-local.sh" \
        INSTALL_SCRIPT="${repo_dir}/install.sh" \
        STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${stub_dir}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        GUI_APPS="${stub_dir}/gui-apps" \
        "$MAKE_BIN" --no-print-directory -C "$repo_dir" "$recipe" \
        >"${tmp_dir}/sync.log" 2>&1
}

# test_sync_stops_before_changes_on_invalid_selection
repo_dir="$DOTFILES_DIR"
invalid_env="${tmp_dir}/nonexistent.env"
invalid_home="${tmp_dir}/nonexistent-home"
write_env "$invalid_env" 'DOTFILES_SELECTION=agents/nonexistent'
cp "$invalid_env" "${tmp_dir}/nonexistent-before.env"
mkdir -p "$invalid_home"
for recipe in status sync upgrade; do
    : >"$calls"
    rc=0
    HOME="$invalid_home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE=nonexistent \
        DOTFILES_DIR="$checkout" \
        DOTFILES_ENV_FILE="$invalid_env" \
        UPDATE_SCRIPT="${repo_dir}/scripts/update-local.sh" \
        INSTALL_SCRIPT="${repo_dir}/install.sh" \
        STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${stub_dir}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        "$MAKE_BIN" --no-print-directory -C "$repo_dir" "$recipe" \
        >"${tmp_dir}/invalid.out" 2>"${tmp_dir}/invalid.err" || rc=$?
    [ "$rc" -ne 0 ] || fail "$recipe accepted invalid selection agents/nonexistent"
    grep -F 'agents/nonexistent' "${tmp_dir}/invalid.err" >/dev/null || {
        cat "${tmp_dir}/invalid.err" >&2
        fail "$recipe did not name agents/nonexistent on stderr"
    }
    [ ! -e "${checkout}/upstream" ] || fail "$recipe fetched before selection validation"
    [ ! -s "$calls" ] || fail "$recipe invoked an adapter on invalid selection"
    [ -z "$(ls -A "$invalid_home")" ] || fail "$recipe wrote to HOME on invalid selection"
    cmp -s "$invalid_env" "${tmp_dir}/nonexistent-before.env" ||
        fail "$recipe rewrote the env file on invalid selection"
done
# Also verify direct script exit code is exactly 1 (Make wraps failures as 2).
for cmd in \
    "${repo_dir}/scripts/doctor.sh" \
    "${repo_dir}/scripts/sync-local.sh" \
    "${repo_dir}/scripts/sync-local.sh --upgrade"; do
    rc=0
    # shellcheck disable=SC2086
    HOME="$invalid_home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" \
        DOTFILES_DIR="$checkout" \
        DOTFILES_ENV_FILE="$invalid_env" \
        UPDATE_SCRIPT="${repo_dir}/scripts/update-local.sh" \
        STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
        $cmd >"${tmp_dir}/invalid.out" 2>"${tmp_dir}/invalid.err" || rc=$?
    [ "$rc" -eq 1 ] || fail "$cmd exited $rc on invalid selection; expected 1"
    grep -F 'agents/nonexistent' "${tmp_dir}/invalid.err" >/dev/null ||
        fail "$cmd did not name agents/nonexistent on stderr"
    [ ! -e "${checkout}/upstream" ] || fail "$cmd fetched before validation"
    [ -z "$(ls -A "$invalid_home")" ] || fail "$cmd wrote to HOME on invalid selection"
done
echo "[INFO] status/sync/upgrade: invalid selection exits 1 with stderr before fetch or write"

: >"$calls"
if run_sync unknown; then fail "sync accepted an unknown path"; fi
expect_log sync '[ERROR] Unknown install tree path "gaming"' \
    "sync did not explain the unknown path"
expect_log sync '[RESULT] FAIL' "sync omitted its failed result"
[ ! -e "${checkout}/upstream" ] || fail "sync pulled before selection validation"
[ ! -s "$calls" ] || fail "sync changed the machine with an unknown path"
echo "[INFO] sync: unknown path fails before fetch"

: >"$calls"
: >"$resolve_log"
INSTALL_TREE_PYTHON="${tmp_dir}/python-resolve-counter" run_sync core || {
    cat "${tmp_dir}/sync.log" >&2
    fail "core-only upgrade failed with only skipped paths"
}
[ "$(wc -l <"$resolve_log" | tr -d ' ')" -eq 1 ] ||
    fail "upgrade called install-tree.py resolve $(wc -l <"$resolve_log" | tr -d ' ') times; expected 1"
[ -e "${checkout}/upstream" ] || fail "core-only upgrade did not pull"
grep -Fx 'core-tools update' "$calls" >/dev/null ||
    fail "core-only upgrade did not refresh core tools"
grep -Fx 'agent-tools update' "$calls" >/dev/null ||
    fail "core-only upgrade did not refresh required dev/runtimes/node and developer tools"
if grep -vE '^(core-tools (plan|update)|sync-agents --quiet state-plan|agent-tools (plan|update)|gui-apps plan)$' \
    "$calls"; then
    fail "core-only upgrade called an unselected agent sync adapter"
fi
for entry in \
    'Pi packages|agents/config/pi-packages' \
    'skills|agents/skills' \
    'plugin membership|agents/plugins' \
    'plugin versions|agents/plugins' \
    'apps|apps'; do
    IFS='|' read -r phase path <<<"$entry"
    expect_log sync "[SKIP] ${phase} (${path}): not selected" \
        "core-only upgrade did not skip $phase with its install tree path"
done
reject_log sync 'group agents is not selected' "core-only upgrade reported a legacy group skip"
expect_log sync '[RESULT] PASS' "core-only upgrade did not pass"
echo "[INFO] upgrade: core only skips unselected agent paths and passes"

git -C "$publisher" commit --quiet --allow-empty -m "test: next upstream"
git -C "$publisher" push --quiet
: >"$calls"
run_sync all || true
reject_log sync 'not selected' "upgrade with all groups skipped a path"
grep -Fx 'agent-tools update' "$calls" >/dev/null ||
    fail "upgrade with all groups skipped agent tools"
echo "[INFO] upgrade: all groups refresh every group"

git -C "$publisher" commit --quiet --allow-empty -m "test: last upstream"
git -C "$publisher" push --quiet
write_env "${tmp_dir}/none.env"
: >"$calls"
run_sync none || {
    cat "${tmp_dir}/sync.log" >&2
    fail "upgrade without a setting failed"
}
expect_log sync '[SKIP] Pi packages (agents/config/pi-packages): not selected' \
    "upgrade without a setting did not skip unselected agent paths"
expect_log sync '[RESULT] PASS' "upgrade without a setting did not pass"
expect_log sync '[INFO] Migrated no DOTFILES_GROUPS setting to DOTFILES_SELECTION=dev/lint,dev/hooks,work/identity' \
    "upgrade without a setting did not migrate it"
echo "[INFO] upgrade: no setting migrates and skips unselected paths"

# test_sync_and_machine_skip_single_excluded_element
single_home="${tmp_dir}/single-excl-home"
single_env="${tmp_dir}/single-excl.env"
single_stubs="${tmp_dir}/single-stubs"
single_tool_log="${tmp_dir}/single-tool.log"
mkdir -p "${single_home}/.local/bin" "$single_stubs"
write_env "$single_env" 'DOTFILES_SELECTION=agents,-agents/tools/gnhf'
ln -sf "${tool_stubs}/mise" "${single_home}/.local/bin/mise"
printf '#!/bin/sh\necho "v24.0.0"\n' >"${single_home}/.local/bin/node"
printf '#!/bin/sh\necho "codex 1.0.0"\n' >"${single_home}/.local/bin/codex"
chmod +x "${single_home}/.local/bin/node" "${single_home}/.local/bin/codex"
cp "${stub_dir}/curl" "${stub_dir}/npm" "${tool_stubs}"/* "$single_stubs"/
for tool_cmd in pi claude skills summarize acpx backpass lavish-axi gh-axi \
    chrome-devtools-axi tasks-axi quota-axi typescript-language-server \
    herdr treehouse no-mistakes agent grok yt-dlp ast-grep cmake-format \
    pylint fallow; do
    printf '#!/bin/sh\necho "%s 1.0.0"\n' "$tool_cmd" >"${single_stubs}/${tool_cmd}"
    chmod +x "${single_stubs}/${tool_cmd}"
done
# gnhf is intentionally absent from PATH so any accidental check would FAIL.
cat >"${single_stubs}/brew" <<'STUB'
#!/bin/bash
if [ "${1:-}" = --prefix ]; then
    printf '%s/.local\n' "$HOME"
    exit 0
fi
exit 1
STUB
chmod +x "${single_stubs}/brew"
cat >"${single_stubs}/mise" <<'STUB'
#!/bin/bash
set -eu
if [ "${1:-}" = --cd ]; then shift 2; fi
case "${1:-}" in
which)
    if [ "${2:-}" = node ]; then
        printf '%s\n' "$HOME/.local/bin/node"
    elif [ -x "${SINGLE_STUBS}/${2:-}" ]; then
        printf '%s\n' "${SINGLE_STUBS}/${2:-}"
    else
        exit 1
    fi
    ;;
env)
    printf 'export PATH="%s:$PATH"\n' "$HOME/.local/bin"
    ;;
install | upgrade)
    printf 'mise %s\n' "$*" >>"$TOOL_INSTALL_LOG"
    if [ "${2:-}" = 'npm:acpx' ]; then
        printf '#!/bin/sh\necho "acpx 1.0.0"\n' >"${SINGLE_STUBS}/acpx"
        chmod +x "${SINGLE_STUBS}/acpx"
    fi
    ;;
*) exit 0 ;;
esac
STUB
chmod +x "${single_stubs}/mise"
ln -sf "${single_stubs}/mise" "${single_home}/.local/bin/mise"
cat >"${single_stubs}/gh" <<'STUB'
#!/bin/bash
if [ "${1:-}" = dash ] && [ "${2:-}" = --version ]; then
    echo "gh-dash 4.26.3"
    exit 0
fi
printf 'gh %s\n' "$*" >>"$TOOL_INSTALL_LOG"
STUB
chmod +x "${single_stubs}/gh"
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
chmod +x "${single_stubs}/sync-agents"
(
    export HOME="$single_home" DOTFILES_ENV_FILE="$single_env"
    export PATH="${single_stubs}:${SMOKE_BASE_PATH}"
    # shellcheck source=/dev/null
    source "${DOTFILES_DIR}/install.sh"
    update_managed_links >/dev/null
    configure_mise_env_profile >/dev/null
)

run_single() {
    local recipe="$1" log_name="$2" env_file="${3:-$single_env}" target_dir="$checkout"
    [ "$recipe" != status ] || target_dir="$repo_dir"
    HOME="$single_home" \
        PATH="${single_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" TOOL_INSTALL_LOG="$single_tool_log" \
        SINGLE_STUBS="$single_stubs" \
        REAL_UV_BIN="$REAL_UV_BIN" \
        DOTFILES_DIR="$target_dir" \
        DOTFILES_ENV_FILE="$env_file" \
        UPDATE_SCRIPT="${repo_dir}/scripts/update-local.sh" \
        INSTALL_SCRIPT="${repo_dir}/install.sh" \
        STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${single_stubs}/sync-agents" \
        AGENT_TOOLS="${repo_dir}/scripts/agent-tools.sh" \
        "$MAKE_BIN" --no-print-directory -C "$repo_dir" "$recipe" \
        >"${tmp_dir}/${log_name}.log" 2>&1
}

: >"$calls"
: >"$single_tool_log"
run_single status single-status || {
    cat "${tmp_dir}/single-status.log" >&2
    fail "status with agents,-agents/tools/gnhf failed"
}
expect_log single-status '[SKIP] tools: gnhf (agents/tools/gnhf): not selected' \
    "status did not report excluded agents/tools/gnhf with path and reason"
reject_log single-status '[FAIL]' "status failed on excluded agents/tools/gnhf"
[ ! -s "$single_tool_log" ] || fail "status attempted tool updates"
grep -F 'network ' "$calls" && fail "single status used the network"

: >"$calls"
: >"$single_tool_log"
: >"$resolve_log"
INSTALL_TREE_PYTHON="${tmp_dir}/python-resolve-counter" \
    run_single sync single-sync || {
    cat "${tmp_dir}/single-sync.log" >&2
    fail "sync with agents,-agents/tools/gnhf failed"
}
[ "$(wc -l <"$resolve_log" | tr -d ' ')" -eq 1 ] ||
    fail "sync called install-tree.py resolve $(wc -l <"$resolve_log" | tr -d ' ') times; expected 1"
expect_log single-sync '[SKIP] tools: gnhf (agents/tools/gnhf): not selected' \
    "sync did not report excluded agents/tools/gnhf with path and reason"
expect_log single-sync '[RESULT] PASS' "sync with excluded gnhf did not pass"
if grep -F 'gnhf' "$single_tool_log"; then
    fail "sync ran a gnhf update when agents/tools/gnhf was excluded"
fi
grep -F 'network ' "$calls" && fail "single sync used the network"

# Sync with a missing sibling tool (acpx) runs real agent-tools install,
# installs acpx, and still skips excluded gnhf without touching it.
rm -f "${single_stubs}/acpx"
: >"$calls"
: >"$single_tool_log"
run_single sync single-sync-install || {
    cat "${tmp_dir}/single-sync-install.log" >&2
    fail "sync with missing acpx and excluded gnhf failed"
}
expect_log single-sync-install '[SKIP] tools: gnhf (agents/tools/gnhf): not selected' \
    "sync install did not report excluded agents/tools/gnhf"
expect_log single-sync-install '[RESULT] PASS' "sync install did not pass"
if grep -F 'gnhf' "$single_tool_log" \
    "${single_home}/.config/mise/conf.d/20-agent-tools.toml"; then
    fail "sync installed or configured excluded tool gnhf"
fi
grep -F 'npm:acpx' "$single_tool_log" >/dev/null ||
    fail "sync skipped sibling tool acpx when only gnhf was excluded"
grep -F 'network ' "$calls" && fail "single sync install used the network"

# Upgrade also skips excluded gnhf while updating sibling npm tools offline.
upgrade_tools_env="${tmp_dir}/upgrade-tools.env"
write_env "$upgrade_tools_env" \
    'DOTFILES_SELECTION=agents/tools,-agents/tools/gnhf,-agents/tools/treehouse'
: >"$calls"
: >"$single_tool_log"
run_single upgrade single-upgrade "$upgrade_tools_env" || {
    cat "${tmp_dir}/single-upgrade.log" >&2
    fail "upgrade with excluded gnhf failed"
}
expect_log single-upgrade '[SKIP] gnhf (agents/tools/gnhf): not selected' \
    "upgrade did not report excluded agents/tools/gnhf with path and reason"
expect_log single-upgrade '[RESULT] PASS' "upgrade with excluded gnhf did not pass"
if grep -F 'gnhf' "$single_tool_log" \
    "${single_home}/.config/mise/conf.d/20-agent-tools.toml"; then
    fail "upgrade updated excluded tool gnhf"
fi
grep -F 'npm:acpx' "$single_tool_log" >/dev/null ||
    fail "upgrade skipped sibling tool acpx when only gnhf was excluded"
grep -F 'network ' "$calls" && fail "single upgrade used the network"
echo "[INFO] status/sync/upgrade: single excluded tool skips by path without updating it"

# Excluding individual agent categories skips only those categories in plans and upgrade.
partial_env="${tmp_dir}/partial-agents.env"
write_env "$partial_env" \
    'DOTFILES_SELECTION=agents,-agents/config/pi-packages,-agents/skills,-agents/plugins,-agents/tools/herdr'
: >"$calls"
HOME="$single_home" \
    PATH="${single_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
    CALLS_LOG="$calls" \
    DOTFILES_ENV_FILE="$partial_env" \
    CORE_TOOLS="${stub_dir}/core-tools" \
    SYNC_AGENTS="${DOTFILES_DIR}/sync-agents.sh" \
    AGENT_TOOLS="${DOTFILES_DIR}/scripts/agent-tools.sh" \
    "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" status \
    >"${tmp_dir}/partial-status.log" 2>&1 || true
for entry in \
    'settings:pi|Pi settings|agents/config/pi-packages' \
    'hooks|Herdr hook|agents/tools/herdr' \
    'skills|Skills|agents/skills' \
    'plugins|Plugins|agents/plugins'; do
    IFS='|' read -r category label path <<<"$entry"
    expect_log partial-status "[SKIP] ${category}: ${label} (${path}): not selected" \
        "partial agent status did not skip ${category} by path"
done
reject_log partial-status 'group agents is not selected' \
    "partial agent status reported a legacy group skip"
: >"$calls"
HOME="$single_home" \
    PATH="${single_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
    CALLS_LOG="$calls" TOOL_INSTALL_LOG="$single_tool_log" \
    REAL_UV_BIN="$REAL_UV_BIN" \
    DOTFILES_DIR="$checkout" \
    DOTFILES_ENV_FILE="$partial_env" \
    UPDATE_SCRIPT="${repo_dir}/scripts/update-local.sh" \
    INSTALL_SCRIPT="${repo_dir}/install.sh" \
    STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
    CORE_TOOLS="${stub_dir}/core-tools" \
    SYNC_AGENTS="${single_stubs}/sync-agents" \
    AGENT_TOOLS="${stub_dir}/agent-tools" \
    "$MAKE_BIN" --no-print-directory -C "$repo_dir" upgrade \
    >"${tmp_dir}/partial-upgrade.log" 2>&1 || true
for entry in \
    'Pi packages|agents/config/pi-packages' \
    'skills|agents/skills' \
    'plugin membership|agents/plugins' \
    'plugin versions|agents/plugins'; do
    IFS='|' read -r phase path <<<"$entry"
    expect_log partial-upgrade "[SKIP] ${phase} (${path}): not selected" \
        "partial agent upgrade did not skip ${phase} by path"
done
if grep -E '^sync-agents (pi-packages-update|skills-update|push-plugins|plugins-update)$' \
    "$calls"; then
    fail "partial agent upgrade ran an excluded sync-agents phase"
fi
echo "[INFO] status/upgrade: excluded agent categories skip individually by path"

# Group commands: the fixture checkout runs the real group script and logs
# install runs.
mkdir -p "${tmp_dir}/fixture/scripts"
for script in groups.sh managed-links.sh install-tree.py; do
    ln -s "${DOTFILES_DIR}/scripts/${script}" \
        "${tmp_dir}/fixture/scripts/${script}"
done
group_env="${tmp_dir}/group-command.env"

# Group commands read stdin only to ask for a group. They get no terminal,
# unless run_group_tty types an answer into one.
group_launcher=(env)
run_group_command() {
    HOME="${tmp_dir}/core-home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE=command \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$group_env" \
        DOTFILES_SCREEN="${DOTFILES_SCREEN:-yes}" \
        DOTFILES_SKIP_SSH=true \
        "${group_launcher[@]}" \
        "$MAKE_BIN" --no-print-directory -C "${tmp_dir}/fixture" "$@" \
        </dev/null >"${tmp_dir}/group.log" 2>&1
}

# Run a group command inside a real pseudo-terminal, driving the curses picker.
cat >"${tmp_dir}/pty-picker.py" <<'PY'
import fcntl
import os
import pty
import re
import select
import struct
import subprocess
import sys
import termios
import time

ANSI_RE = re.compile(r"\x1b(?:\[[0-9;?]*[A-Za-z]|\([A-Za-z0-9]|[@-Z\\-_])")
KEYS = {
    "UP": b"\x1b[A",
    "DOWN": b"\x1b[B",
    "RIGHT": b"\x1b[C",
    "LEFT": b"\x1b[D",
    "SPACE": b" ",
    "ENTER": b"\r",
    "Q": b"q",
    "CTRL_C": b"\x03",
}

log_path = sys.argv[1]
steps = [KEYS[name] for name in sys.argv[2].split(",") if name]
cmd = sys.argv[3:]

master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 110, 0, 0))
env = dict(os.environ, TERM="xterm-256color")
proc = subprocess.Popen(
    cmd, stdin=slave, stdout=slave, stderr=slave, env=env, close_fds=True
)
os.close(slave)
buf = bytearray()


def drain(wait_s: float) -> None:
    deadline = time.monotonic() + wait_s
    while time.monotonic() < deadline:
        ready, _, _ = select.select([master], [], [], 0.02)
        if ready:
            try:
                chunk = os.read(master, 8192)
            except OSError:
                break
            if not chunk:
                break
            buf.extend(chunk)
        elif proc.poll() is not None:
            break


deadline = time.monotonic() + 10.0
while (
    time.monotonic() < deadline
    and b"Install tree -" not in buf
    and proc.poll() is None
):
    drain(0.05)
for key in steps:
    if proc.poll() is not None:
        break
    os.write(master, key)
    drain(0.08)
deadline = time.monotonic() + 10.0
while proc.poll() is None and time.monotonic() < deadline:
    drain(0.05)
drain(0.05)
os.close(master)
rc = proc.wait(timeout=5)
text = ANSI_RE.sub("", buf.decode("utf-8", errors="replace")).replace("\r", "")
with open(log_path, "w", encoding="utf-8") as fh:
    fh.write(text)
sys.exit(rc)
PY
run_group_pty() {
    local keys="$1" runner="$2"
    shift 2
    local -a cmd
    if [ "$runner" = public ]; then
        public_recipe_command "${tmp_dir}/fixture"
        cmd=("${PUBLIC_RECIPE[@]}" "$@")
    else
        cmd=("$MAKE_BIN" --no-print-directory -C "${tmp_dir}/fixture" "$@")
    fi
    HOME="${tmp_dir}/core-home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE=command \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$group_env" \
        DOTFILES_PLATFORM="${DOTFILES_PLATFORM:-linux}" \
        DOTFILES_SCREEN="${DOTFILES_SCREEN:-yes}" \
        HAS_SUDO="${HAS_SUDO:-false}" \
        DOTFILES_SKIP_SSH=true \
        "$PYTHON_BIN" "${tmp_dir}/pty-picker.py" "${tmp_dir}/group.log" "$keys" "${cmd[@]}"
}

# Print the selection lines of the command fixture.
group_lines() {
    grep -E '^[[:space:]]*(export[[:space:]]+)?DOTFILES_(GROUPS|SELECTION)=' \
        "$group_env"
}

expect_row() {
    grep -Ex "    $1" "${tmp_dir}/group.log" >/dev/null ||
        fail "make groups has no row '$1' for $2"
}

# Without a setting, groups shows the translated selection and writes
# nothing.
write_env "$group_env"
cp "$group_env" "${tmp_dir}/group-before.env"
run_group_command groups || fail "make groups failed without a setting"
expect_log group 'Install tree - ' "make groups printed no title"
for row in '✓ shell +[0-9]+ of [0-9]+ +required' '○ agents +0 of [0-9]+ +AI agents' \
    '○ apps +0 of [0-9]+ +Applications' '✓   work/identity +Employer.*'; do
    expect_row "$row" "no setting"
done
expect_log group '[INFO] no DOTFILES_GROUPS setting migrates on the next install or sync to:' \
    "make groups did not announce the migration"
cmp -s "$group_env" "${tmp_dir}/group-before.env" || fail "make groups wrote the env file"
echo "[INFO] groups: the tree shows the translated old setting"

# Selection rules: a branch selects its descendants, an exclusion removes
# one, and the most specific path wins.
write_env "$group_env" 'DOTFILES_SELECTION=agents'
run_group_command groups || fail "make groups failed for a branch"
expect_row '✓ agents +[0-9]+ of [0-9]+ +AI agents' "a selected branch"
write_env "$group_env" 'DOTFILES_SELECTION=agents,-agents/mcp/exa'
run_group_command groups || fail "make groups failed for an exclusion"
for row in '~ agents .*' '~   agents/mcp .*' '○     agents/mcp/exa +exa' \
    '✓     agents/mcp/playwright +playwright' '✓   agents/tools .*'; do
    expect_row "$row" "an exclusion"
done
write_env "$group_env" 'DOTFILES_SELECTION=agents,-agents/mcp,agents/mcp/exa'
run_group_command groups || fail "make groups failed for a nested selection"
for row in '~   agents/mcp .*' '✓     agents/mcp/exa +exa' \
    '○     agents/mcp/playwright +playwright'; do
    expect_row "$row" "the most specific path"
done
# A condition the machine does not meet, and a dependency that is not
# selected, name their reason.
write_env "$group_env" 'DOTFILES_SELECTION=editors/vscode'
DOTFILES_SCREEN=no DOTFILES_PLATFORM=linux run_group_command groups ||
    fail "make groups failed without a screen"
expect_row '!   shell/terminal +[0-9]+ of [0-9]+ +needs a screen' "no screen"
DOTFILES_SCREEN=yes DOTFILES_PLATFORM=linux run_group_command groups ||
    fail "make groups failed with a screen"
expect_row '!     editors/vscode/extensions +requires apps/dev/vscode' \
    "a missing dependency"
expect_row '!     shell/terminal/ghostty +macOS only' "another platform"
echo "[INFO] groups: branch, exclusion and most specific path resolve"

# The first old group line keeps its position; other lines stay unchanged.
printf '%s\n' 'EMAIL=test@example.com' '# Install groups' 'DOTFILES_GROUPS=' \
    'WORK_EMAIL=work@example.com' 'EDITOR=vim' >"$group_env"
: >"$calls"
run_group_command enable path=agents || {
    cat "${tmp_dir}/group.log" >&2
    fail "make enable agents failed"
}
[ "$(sed -n 3p "$group_env")" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,agents,work/identity' ] ||
    fail "make enable agents did not migrate and replace the setting in place"
[ "$(sed -n '1,2p;4,5p' "$group_env")" = "$(printf '%s\n' \
    'EMAIL=test@example.com' '# Install groups' \
    'WORK_EMAIL=work@example.com' 'EDITOR=vim')" ] ||
    fail "make enable changed other env lines"
expect_log group '[INFO] Migrated no DOTFILES_GROUPS setting to DOTFILES_SELECTION=dev/lint,dev/hooks,work/identity' \
    "make enable did not print the migration"
grep -Fx 'step agent-config' "$calls" >/dev/null ||
    fail "make enable agents did not install the agents group"
grep -Fx 'step macos-apps' "$calls" >/dev/null &&
    fail "make enable agents installed the apps group"
echo "[INFO] enable: agents is written in place and installed"

: >"$calls"
run_group_command enable path=apps || fail "make enable apps failed"
[ "$(group_lines)" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,agents,apps,work/identity' ] ||
    fail "make enable apps did not keep the tree order"
grep -Fx 'step macos-apps' "$calls" >/dev/null ||
    fail "make enable apps did not install the apps group"

: >"$calls"
run_group_command enable path=agents || fail "enabling a selected path failed"
expect_log group '[INFO] agents is already selected' \
    "make enable did not report a selected path"
[ "$(group_lines)" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,agents,apps,work/identity' ] ||
    fail "enabling a selected path changed the setting"
echo "[INFO] enable: a second path keeps tree order"

: >"$calls"
run_group_command disable path=agents/mcp/exa || fail "make disable of an element failed"
[ "$(group_lines)" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,agents,-agents/mcp/exa,apps,work/identity' ] ||
    fail "make disable did not exclude one element"
[ ! -s "$calls" ] || fail "make disable ran an install"
expect_log group 'Installed elements of agents/mcp/exa stay on this machine' \
    "make disable did not say that installed elements stay"
run_group_command enable path=agents/mcp || fail "make enable of a subgroup failed"
[ "$(group_lines)" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,agents,apps,work/identity' ] ||
    fail "enabling a subgroup did not drop the exclusion below it"
: >"$calls"
run_group_command disable path=agents || fail "make disable agents failed"
[ "$(group_lines)" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,apps,work/identity' ] ||
    fail "make disable agents did not remove the branch"
run_group_command disable path=agents/mcp/exa || fail "disabling an unselected path failed"
expect_log group '[INFO] agents/mcp/exa is not selected' \
    "make disable did not report an unselected path"

# An exported duplicate setting collapses into the first line.
printf '%s\n' 'EMAIL=test@example.com' 'WORK_EMAIL=work@example.com' \
    'export DOTFILES_SELECTION="apps"' 'DOTFILES_GROUPS=core' 'EDITOR=vim' \
    'DOTFILES_SELECTION=apps' >"$group_env"
run_group_command disable path=apps || fail "disable with duplicate lines failed"
[ "$(group_lines)" = 'DOTFILES_SELECTION=' ] ||
    fail "disable did not collapse duplicate settings"
[ "$(sed -n 3p "$group_env")" = 'DOTFILES_SELECTION=' ] ||
    fail "disable did not keep the first setting position"
echo "[INFO] disable: excludes a path and keeps installed elements"

# Without a path, enable and disable open the full-screen curses tree picker.
# Without a terminal they fail with PickerUnavailable. Cancelling with q or
# Ctrl-C leaves .env byte-identical, skips install, and exits 0.
write_env "$group_env" 'DOTFILES_SELECTION='
expect_quiet_pass() {
    reject_log group 'make: ***' "$1 printed a make error"
    reject_log group '[ERROR]' "$1 printed an error"
}

# test_picker_without_tty_fails_with_picker_unavailable
: >"$calls"
cp "$group_env" "${tmp_dir}/picker-before.env"
if run_group_command enable; then fail "make enable without a TTY passed"; fi
expect_log group '[ERROR]' "make enable without a TTY did not print [ERROR]"
cmp -s "$group_env" "${tmp_dir}/picker-before.env" ||
    fail "make enable without a TTY modified .env"
[ ! -s "$calls" ] || fail "make enable without a TTY ran install"
if run_group_command disable; then fail "make disable without a TTY passed"; fi
expect_log group '[ERROR]' "make disable without a TTY did not print [ERROR]"
cmp -s "$group_env" "${tmp_dir}/picker-before.env" ||
    fail "make disable without a TTY modified .env"
[ ! -s "$calls" ] || fail "make disable without a TTY ran install"

# test_picker_pty_toggle_expand_partial_required_and_save
# Expand shell (shows unmet screen condition on shell/terminal), collapse it,
# move to editors, expand it, try toggling required editors/nvim (stays
# selected), expand editors/vscode, toggle editors/vscode/extensions (shows
# [~], n of m, unmet screen condition, and requires apps/dev/vscode), move
# back up to editors/vscode, and save.
write_env "$group_env" 'DOTFILES_SELECTION='
: >"$calls"
DOTFILES_PLATFORM=linux DOTFILES_SCREEN=no HAS_SUDO=false \
    run_group_pty \
    'RIGHT,LEFT,DOWN,DOWN,DOWN,DOWN,RIGHT,DOWN,SPACE,DOWN,RIGHT,DOWN,DOWN,DOWN,SPACE,UP,UP,UP,ENTER' \
    public enable || {
    cat "${tmp_dir}/group.log" >&2
    fail "${SMOKE_RUNNER} enable picker save failed"
}
expect_log group '[~]' "picker did not show partial branch marker [~]"
expect_log group '1 of 3' "picker did not show branch n of m count"
expect_log group 'editors/nvim is required' \
    "picker did not keep required node selected with a warning"
expect_log group 'needs a screen' \
    "picker did not show unmet condition"
expect_log group 'requires apps/dev/vscode' \
    "picker did not show dependency path"
[ "$(group_lines)" = 'DOTFILES_SELECTION=editors/vscode/extensions' ] ||
    fail "${SMOKE_RUNNER} enable picker did not write normalized DOTFILES_SELECTION"
[ -s "$calls" ] || fail "${SMOKE_RUNNER} enable picker did not run install on save"

# Saving from disable updates .env without running install.
write_env "$group_env" 'DOTFILES_SELECTION=editors/vscode/extensions,apps'
: >"$calls"
DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
    run_group_pty 'DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,SPACE,ENTER' \
    make disable || {
    cat "${tmp_dir}/group.log" >&2
    fail "make disable picker save failed"
}
[ "$(group_lines)" = 'DOTFILES_SELECTION=editors/vscode/extensions' ] ||
    fail "make disable picker did not write normalized DOTFILES_SELECTION"
[ ! -s "$calls" ] || fail "make disable picker ran install"
expect_log group 'Installed elements stay on this machine' \
    "make disable picker did not explain that installed elements stay"

# test_picker_cancel_leaves_env_unchanged_and_exits_zero
for runner_cmd in 'enable:Q' 'disable:Q' 'enable:CTRL_C'; do
    IFS=':' read -r subcmd cancel_key <<<"$runner_cmd"
    write_env "$group_env" 'DOTFILES_SELECTION=apps'
    cp "$group_env" "${tmp_dir}/picker-before.env"
    : >"$calls"
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
        run_group_pty "DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,SPACE,${cancel_key}" \
        public "$subcmd" || {
        cat "${tmp_dir}/group.log" >&2
        fail "${SMOKE_RUNNER} ${subcmd} picker cancel (${cancel_key}) did not exit 0"
    }
    expect_log group '[INFO] Selection cancelled' \
        "${SMOKE_RUNNER} ${subcmd} cancel did not report cancellation"
    expect_quiet_pass "${SMOKE_RUNNER} ${subcmd} picker cancel"
    cmp -s "$group_env" "${tmp_dir}/picker-before.env" ||
        fail "${SMOKE_RUNNER} ${subcmd} picker cancel modified .env"
    [ ! -s "$calls" ] ||
        fail "${SMOKE_RUNNER} ${subcmd} picker cancel ran install"
done
echo "[INFO] group commands: full-screen picker saves, cancels cleanly, and requires a TTY"

# Invalid commands leave the env file and the machine unchanged, also
# when an old setting waits for migration.
for setting in 'DOTFILES_SELECTION=agents' 'DOTFILES_GROUPS=core,agents'; do
    write_env "$group_env" "$setting"
    cp "$group_env" "${tmp_dir}/group-before.env"
    for args in 'disable path=git' 'disable path=cli/files/bat' \
        'enable path=gaming' 'disable path=gaming'; do
        : >"$calls"
        # shellcheck disable=SC2086
        if run_group_command $args; then fail "make $args passed"; fi
        cmp -s "$group_env" "${tmp_dir}/group-before.env" ||
            fail "make $args changed the env file with ${setting}"
        [ ! -s "$calls" ] || fail "make $args ran an install"
    done
done
run_group_command disable path=git || true
expect_log group '[ERROR] git is required; it cannot be disabled' \
    "make disable git did not explain the required node"
run_group_command enable path=gaming || true
expect_log group '[ERROR] Unknown install tree path "gaming". Run: make groups' \
    "make enable did not explain the unknown path"
rm "$group_env"
if run_group_command enable path=agents; then
    fail "make enable passed without an env file"
fi
[ ! -e "$group_env" ] || fail "make enable created a partial env file"
expect_log group 'Run: make install' \
    "make enable without an env file did not name the next step"
echo "[INFO] group commands: invalid commands change nothing"

# Condition enforcement (#109): screen, sudo, and platform conditions.
# test_headless_linux_skips_screen_nodes_and_ssh_with_screen_updates_terminal
cond_env="${tmp_dir}/conditions.env"
write_env "$cond_env" 'DOTFILES_SELECTION=editors/vscode'
cond_home="${tmp_dir}/cond-home"
mkdir -p "${cond_home}/.local/bin"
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
    >"${tmp_dir}/headless-status.log" 2>&1 || {
    cat "${tmp_dir}/headless-status.log" >&2
    fail "headless Linux status failed"
}
expect_log headless-status \
    '[SKIP] conditions: JetBrains Mono Nerd, JetBrains Mono and FiraCode fonts (shell/terminal/fonts): needs a screen' \
    "headless status did not skip shell/terminal/fonts with needs a screen"
expect_log headless-status \
    '[SKIP] links: .config/Code/User/settings.json (editors/vscode/settings): needs a screen' \
    "headless status did not skip editors/vscode/settings with needs a screen"
expect_log headless-status \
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
    >"${tmp_dir}/headless-sync.log" 2>&1 || {
    cat "${tmp_dir}/headless-sync.log" >&2
    fail "headless Linux sync failed"
}
expect_log headless-sync \
    '[SKIP] conditions: JetBrains Mono Nerd, JetBrains Mono and FiraCode fonts (shell/terminal/fonts): needs a screen' \
    "headless sync did not skip shell/terminal/fonts with needs a screen"
expect_log headless-sync '[RESULT] PASS' "headless sync did not pass"

# With DOTFILES_SCREEN=yes over SSH (empty DISPLAY), shell/terminal updates normally.
: >"$calls"
mkdir -p "${tmp_dir}/ssh-screen-home"
SSH_CONNECTION="10.0.0.1 12345 10.0.0.2 22" SSH_TTY="/dev/pts/0" DISPLAY="" \
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes \
    HOME="${tmp_dir}/ssh-screen-home" \
    PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
    CALLS_LOG="$calls" GROUPS_CASE=ssh-screen \
    GROUPS_TEST_REPO="$DOTFILES_DIR" \
    DOTFILES_ENV_FILE="$cond_env" \
    DOTFILES_SKIP_SSH=true \
    "$MAKE_BIN" --no-print-directory -C "${tmp_dir}/fixture" install \
    >"${tmp_dir}/ssh-screen-install.log" 2>&1 || {
    cat "${tmp_dir}/ssh-screen-install.log" >&2
    fail "screened SSH install failed"
}
grep -Fx 'step fonts' "$calls" >/dev/null ||
    fail "screened SSH install skipped shell/terminal/fonts"
grep -Fx 'step terminal-colors' "$calls" >/dev/null ||
    fail "screened SSH install skipped shell/terminal/gnome-terminal"
[ -L "${tmp_dir}/ssh-screen-home/.config/Code/User/settings.json" ] ||
    fail "screened SSH install did not link editors/vscode/settings"
echo "[INFO] conditions: headless Linux skips screen nodes; screened SSH updates terminal"

# test_no_sudo_skips_sudo_nodes_with_admin_command
nosudo_env="${tmp_dir}/nosudo.env"
write_env "$nosudo_env" 'DOTFILES_SELECTION='
nosudo_home="${tmp_dir}/nosudo-home"
nosudo_inv="${tmp_dir}/nosudo-tools.json"
jq '(.tools[] | select(.name == "gnupg")).commands = ["gpg-missing-fixture"]
    | (.tools[] | select(.name == "xclip")).commands = ["xclip-missing-fixture"]' \
    "${DOTFILES_DIR}/.agents/tool-versions.json" >"$nosudo_inv"
nosudo_mise="${tmp_dir}/nosudo-mise"
nosudo_mise_log="${tmp_dir}/nosudo-mise.log"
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
    git) exit 0 ;;
    tldr) exit 0 ;;
    *) printf '#compdef %s v1\n' "$1" ;;
    esac
    ;;
*) exit 0 ;;
esac
STUB
chmod +x "$nosudo_mise"
mkdir -p "${nosudo_home}/.local/bin" "${tmp_dir}/nosudo-mise-root/completions"
printf '#compdef zoxide v1\n' >"${tmp_dir}/nosudo-mise-root/completions/_zoxide"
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
for action in install update; do
    : >"$nosudo_mise_log"
    HOME="$nosudo_home" \
        PATH="${nosudo_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
        TOOL_INVENTORY="$nosudo_inv" \
        MISE_BIN="$nosudo_mise" \
        NOSUDO_MISE_LOG="$nosudo_mise_log" \
        NOSUDO_MISE_ROOT="${tmp_dir}/nosudo-mise-root" \
        DOTFILES_ENV_FILE="$nosudo_env" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
        DOTFILES_RUNNER=make \
        "${DOTFILES_DIR}/scripts/core-tools.sh" "$action" \
        >"${tmp_dir}/nosudo-${action}.log" 2>&1 || {
        cat "${tmp_dir}/nosudo-${action}.log" >&2
        fail "no-sudo core-tools ${action} failed"
    }
    grep -Eq '^\[SKIP\] gnupg \(cli/utils/gnupg\): needs sudo \(run: sudo .+ gnupg2?\)$' \
        "${tmp_dir}/nosudo-${action}.log" ||
        fail "no-sudo ${action} did not print admin command for gnupg"
    grep -Eq '^\[SKIP\] xclip \(cli/utils/xclip\): needs sudo \(run: sudo .+ xclip\)$' \
        "${tmp_dir}/nosudo-${action}.log" ||
        fail "no-sudo ${action} did not print admin command for xclip"
    grep -Fq 'fzf' "$nosudo_mise_log" ||
        fail "no-sudo ${action} did not still process non-sudo tools"
done
# HAS_SUDO=false wins over the CORE_TOOLS_HAS_SUDO test seam, as in resolve.
nosudo_sudo_dir="${tmp_dir}/nosudo-sudo"
mkdir -p "$nosudo_sudo_dir"
printf '#!/bin/sh\necho "sudo $*" >>"%s/calls"\nexit 1\n' "$nosudo_sudo_dir" \
    >"${nosudo_sudo_dir}/sudo"
chmod +x "${nosudo_sudo_dir}/sudo"
HOME="$nosudo_home" \
    PATH="${nosudo_sudo_dir}:${nosudo_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
    TOOL_INVENTORY="$nosudo_inv" \
    MISE_BIN="$nosudo_mise" \
    NOSUDO_MISE_LOG="$nosudo_mise_log" \
    NOSUDO_MISE_ROOT="${tmp_dir}/nosudo-mise-root" \
    DOTFILES_ENV_FILE="$nosudo_env" \
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
    CORE_TOOLS_HAS_SUDO=true DOTFILES_RUNNER=make \
    "${DOTFILES_DIR}/scripts/core-tools.sh" install \
    >"${tmp_dir}/nosudo-seam.log" 2>&1 || {
    cat "${tmp_dir}/nosudo-seam.log" >&2
    fail "core-tools install failed with conflicting sudo settings"
}
[ ! -e "${nosudo_sudo_dir}/calls" ] ||
    fail "core-tools ran sudo although HAS_SUDO=false: $(cat "${nosudo_sudo_dir}/calls")"
expect_log nosudo-seam '[SKIP] gnupg (cli/utils/gnupg): needs sudo' \
    "core-tools did not skip gnupg with conflicting sudo settings"
for recipe in sync upgrade; do
    HOME="$nosudo_home" \
        PATH="${nosudo_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" REAL_UV_BIN="$REAL_UV_BIN" \
        TOOL_INVENTORY="$nosudo_inv" \
        MISE_BIN="$nosudo_mise" \
        NOSUDO_MISE_LOG="$nosudo_mise_log" \
        NOSUDO_MISE_ROOT="${tmp_dir}/nosudo-mise-root" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
        DOTFILES_DIR="$checkout" DOTFILES_ENV_FILE="$nosudo_env" \
        UPDATE_SCRIPT="${repo_dir}/scripts/update-local.sh" \
        INSTALL_SCRIPT="${repo_dir}/install.sh" \
        STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
        CORE_TOOLS="${repo_dir}/scripts/core-tools.sh" \
        SYNC_AGENTS="${single_stubs}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        "$MAKE_BIN" --no-print-directory -C "$repo_dir" "$recipe" \
        >"${tmp_dir}/nosudo-${recipe}.log" 2>&1 || {
        cat "${tmp_dir}/nosudo-${recipe}.log" >&2
        fail "no-sudo ${recipe} failed"
    }
    grep -Eq 'gnupg \(cli/utils/gnupg\): needs sudo \(run: sudo .+ gnupg2?\)' \
        "${tmp_dir}/nosudo-${recipe}.log" ||
        fail "no-sudo ${recipe} did not print admin command for gnupg"
    grep -Eq 'xclip \(cli/utils/xclip\): needs sudo \(run: sudo .+ xclip\)' \
        "${tmp_dir}/nosudo-${recipe}.log" ||
        fail "no-sudo ${recipe} did not print admin command for xclip"
    expect_log "nosudo-${recipe}" '[RESULT] PASS' "no-sudo ${recipe} did not pass"
done
echo "[INFO] conditions: HAS_SUDO=false skips sudo nodes with admin command and continues"

# test_platform_nodes_skip_on_other_platform
platform_env="${tmp_dir}/platform.env"
write_env "$platform_env" 'DOTFILES_SELECTION=apps'
HOME="$nosudo_home" \
    PATH="${nosudo_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
    CALLS_LOG="$calls" REAL_UV_BIN="$REAL_UV_BIN" \
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
    DOTFILES_DIR="$repo_dir" DOTFILES_ENV_FILE="$platform_env" \
    STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
    CORE_TOOLS="${stub_dir}/core-tools" \
    SYNC_AGENTS="${single_stubs}/sync-agents" \
    AGENT_TOOLS="${stub_dir}/agent-tools" \
    "$MAKE_BIN" --no-print-directory -C "$repo_dir" status \
    >"${tmp_dir}/platform-status.log" 2>&1 || {
    cat "${tmp_dir}/platform-status.log" >&2
    fail "Linux platform status failed"
}
expect_log platform-status \
    '[SKIP] conditions: Ghostty config (shell/terminal/ghostty): macOS only' \
    "Linux status did not skip darwin-only Ghostty config with macOS only"
expect_log platform-status \
    '[SKIP] conditions: Ghostty (apps/dev/ghostty): macOS only' \
    "Linux status did not skip darwin-only apps/dev/ghostty with macOS only"
reject_log platform-status '.config/ghostty/config' \
    "Linux status planned a Linux Ghostty link"
echo "[INFO] conditions: platform-only nodes skip with platform reason and no Linux Ghostty link"

# test_linux_ghostty_link_from_an_earlier_setup_is_reported_and_removed
retired_link="${nosudo_home}/.config/ghostty/config"
mkdir -p "${retired_link%/*}"
ln -s "${repo_dir}/config/ghostty/config.ghostty" "$retired_link"
# Run status on Linux with a screen; ENV_FILE defaults to the platform one.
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
        >"${tmp_dir}/$1.log" 2>&1
}
platform_status retired-status || true # Drift makes status exit nonzero.
expect_log retired-status \
    '[UPDATE] links: Retired links to remove: ~/.config/ghostty/config' \
    "Linux status did not report the Ghostty link of an earlier setup"
platform_apply_links() {
    HOME="$nosudo_home" DOTFILES_ENV_FILE="$platform_env" \
        DOTFILES_DIR="$repo_dir" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
        PATH="${nosudo_home}/.local/bin:${single_stubs}:${SMOKE_BASE_PATH}" \
        bash -c 'source "$1/install.sh" && update_managed_links' _ "$repo_dir" \
        >"${tmp_dir}/$1.log" 2>&1
}
platform_apply_links retired-apply || {
    cat "${tmp_dir}/retired-apply.log" >&2
    fail "applying managed links failed"
}
[ ! -e "$retired_link" ] && [ ! -L "$retired_link" ] ||
    fail "applying managed links kept the Ghostty link of an earlier setup"
expect_log retired-apply "[INFO] Removed retired link: ${retired_link}" \
    "applying managed links did not name the removed Ghostty link"
platform_status retired-status-after || {
    cat "${tmp_dir}/retired-status-after.log" >&2
    fail "Linux status failed after the retired link was removed"
}
reject_log retired-status-after 'Retired links' \
    "Linux status still reported a removed retired link"
# A link that the user points elsewhere is not the checkout's to remove.
ln -s "${tmp_dir}/my-ghostty-config" "$retired_link"
platform_apply_links retired-apply-user || {
    cat "${tmp_dir}/retired-apply-user.log" >&2
    fail "applying managed links failed with a user Ghostty link"
}
[ -L "$retired_link" ] ||
    fail "applying managed links removed a Ghostty link that the user owns"
rm -f "$retired_link"
echo "[INFO] links: a Linux Ghostty link from an earlier setup is reported, then removed"

# Dependency enforcement (#111).
# test_unselected_vscode_app_skips_vscode_extensions_with_requires
deps_env="${tmp_dir}/dependencies.env"
write_env "$deps_env" 'DOTFILES_SELECTION=editors/vscode'
platform_status deps-status "$deps_env" || true # VS Code links are missing.
expect_log deps-status \
    '[SKIP] dependencies: VS Code extensions (editors/vscode/extensions): requires apps/dev/vscode' \
    "status did not skip editors/vscode/extensions with requires apps/dev/vscode"
write_env "$deps_env" 'DOTFILES_SELECTION=editors/vscode,apps/dev/vscode'
platform_status deps-status-app "$deps_env" || true # VS Code links are missing.
reject_log deps-status-app 'editors/vscode/extensions' \
    "status skipped editors/vscode/extensions although apps/dev/vscode is selected"
echo "[INFO] dependencies: VS Code extensions skip with requires apps/dev/vscode until it is selected"

# Element-level agent selection (#110): individual skills, plugins, and MCP
# servers. The tree and the inventories choose the test elements, so the
# lock stays the only authority for names and paths.
elem_tree="${tmp_dir}/elem-tree.json"
"$REAL_UV_BIN" run --quiet --no-project --script \
    "${DOTFILES_DIR}/scripts/install-tree.py" json >"$elem_tree"
elem_manifest="${DOTFILES_DIR}/.agents/plugin-manifest.json"
# The author branch with the most skills, and one other author branch.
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
# A plugin that both Claude and Codex install, and a Claude-only plugin from
# another marketplace that has no Codex remote plugin.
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
# Selects the Claude Code, Codex and Pi harnesses, the agent config, the
# test author, both test plugins, and MCP.
elem_harnesses="agents/harness/claude-code,agents/harness/codex,agents/harness/pi"
elem_selection="${elem_harnesses},agents/config,-agents/config/pi-packages"
elem_selection="${elem_selection},${skill_author_branch}"
elem_selection="${elem_selection},${excl_plugin_branch},${kept_plugin_path}"
elem_selection="${elem_selection},${mcp_branch}"
elem_exclusions="-${excl_skill_path},-${excl_plugin_path},-${excl_mcp_path}"

elem_stubs="${tmp_dir}/elem-stubs"
mkdir -p "$elem_stubs"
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
    entry="$(jq -c --arg n "$name" '.skills[$n] // {source:"fixture/skills",sourceType:"github",sourceUrl:"https://github.com/fixture/skills.git",skillPath:("skills/"+$n+"/SKILL.md")}' "$ELEM_SKILL_LOCK")"
    jq --arg n "$name" --argjson e "$entry" '.skills[$n] = $e' "$lock" >"${lock}.tmp"
    mv "${lock}.tmp" "$lock"
done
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
# Pi installs a package where pi_package_installed looks for it.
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

# Create an empty machine HOME with agent runtimes, then apply the managed
# links of the checkout REPO for ENV_FILE.
elem_prepare_home() {
    local home="$1" env_file="$2" repo="$3"
    mkdir -p "${home}/.local/bin" "${home}/.claude/plugins" "${home}/.codex" \
        "${home}/.pi/agent" "${home}/.agents/skills"
    ln -sf "${single_stubs}/mise" "${home}/.local/bin/mise"
    # The Codex installer owns this path; the agent tool check expects it.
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

# Run a public make RECIPE of the checkout REPO for one machine HOME.
# GIT_DIR is the checkout that sync fast-forwards. Output goes to LOG.log.
elem_make() {
    local recipe="$1" home="$2" env_file="$3" log="$4" repo="$5" git_dir="$6"
    env HOME="$home" \
        PATH="${home}/.local/bin:${elem_stubs}:${single_stubs}:${SMOKE_BASE_PATH}" \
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
        >"${tmp_dir}/${log}.log" 2>&1
}

# Succeed when HOME has the skill, plugin and MCP server in every harness
# (want=present) or in none (want=absent).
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

# test_excluded_skill_plugin_and_mcp_are_omitted_across_harnesses
elem_home="${tmp_dir}/elem-home"
elem_env="${tmp_dir}/elem.env"
write_env "$elem_env" "DOTFILES_SELECTION=${elem_selection},${elem_exclusions}"
elem_prepare_home "$elem_home" "$elem_env" "$DOTFILES_DIR"
# An installed Codex remote plugin outside the selection belongs to the
# account; sync and status must neither export nor remove it.
remote_plugin_id="$(jq -r '
    [.plugins[] | select(.codex != null and .claude != null) | .codex] | .[0]
' "$elem_manifest")"
remote_cache="${elem_home}/.codex/plugins/cache/openai-curated-remote/remote-fixture"
mkdir -p "$remote_cache"
jq -n --arg id "$remote_plugin_id" '{remote_plugin_id: $id}' \
    >"${remote_cache}/.codex-remote-plugin-install.json"
elem_make sync "$elem_home" "$elem_env" elem-sync "$DOTFILES_DIR" "$checkout" || {
    cat "${tmp_dir}/elem-sync.log" >&2
    fail "element-level agent sync failed"
}
expect_log elem-sync "[SKIP] skills: ${excl_skill_name} (${excl_skill_path}): not selected" \
    "element sync did not print excluded skill path and not selected"
expect_log elem-sync "[SKIP] plugins: ${excl_plugin_name} (${excl_plugin_path}): not selected" \
    "element sync did not print excluded plugin path and not selected"
expect_log elem-sync "[SKIP] mcp: ${excl_mcp_name} (${excl_mcp_path}): not selected" \
    "element sync did not print excluded MCP path and not selected"
expect_log elem-sync '[RESULT] PASS' "element sync did not pass"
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

# Status reports every excluded element with its path and "not selected".
elem_make status "$elem_home" "$elem_env" elem-status "$DOTFILES_DIR" "$DOTFILES_DIR" || {
    cat "${tmp_dir}/elem-status.log" >&2
    fail "element-level status failed"
}
expect_log elem-status "[SKIP] skills: ${excl_skill_name} (${excl_skill_path}): not selected" \
    "element status did not skip excluded skill with path"
expect_log elem-status "[SKIP] plugins: ${excl_plugin_name} (${excl_plugin_path}): not selected" \
    "element status did not skip excluded plugin with path"
expect_log elem-status "[SKIP] mcp: ${excl_mcp_name} (${excl_mcp_path}): not selected" \
    "element status did not skip excluded MCP with path"
for category in skills plugins mcp; do
    reject_log elem-status "[UPDATE] ${category}:" \
        "status reported ${category} drift right after sync"
    reject_log elem-status "[EXPORT] ${category}:" \
        "status reported ${category} local additions right after sync"
done
echo "[INFO] elements: excluded skill, author, plugin, and MCP omitted across Claude, Codex, and Pi"

# test_newly_excluded_elements_leave_every_harness_and_status_reports_them
drop_home="${tmp_dir}/drop-home"
drop_env="${tmp_dir}/drop.env"
write_env "$drop_env" "DOTFILES_SELECTION=${elem_selection}"
elem_prepare_home "$drop_home" "$drop_env" "$DOTFILES_DIR"
elem_make sync "$drop_home" "$drop_env" drop-sync-1 "$DOTFILES_DIR" "$checkout" || {
    cat "${tmp_dir}/drop-sync-1.log" >&2
    fail "sync before the exclusion failed"
}
elem_expect_harnesses "$drop_home" present "$excl_skill_name" \
    "$excl_plugin_spec" "$excl_mcp_name" ||
    fail "sync before the exclusion did not install the test elements everywhere"
write_env "$drop_env" "DOTFILES_SELECTION=${elem_selection},${elem_exclusions}"
elem_make status "$drop_home" "$drop_env" drop-status-1 "$DOTFILES_DIR" "$DOTFILES_DIR" ||
    true # Drift makes status exit nonzero; the log carries the result.
expect_log drop-status-1 "[UPDATE] skills:" \
    "status did not report an installed excluded skill"
expect_log drop-status-1 "not selected: ${excl_skill_name}" \
    "status did not name the installed excluded skill"
expect_log drop-status-1 "[UPDATE] plugins:" \
    "status did not report an installed excluded plugin"
expect_log drop-status-1 "not selected: ${excl_plugin_name}" \
    "status did not name the installed excluded plugin"
expect_log drop-status-1 "[UPDATE] mcp:" \
    "status did not report an installed excluded MCP server"
expect_log drop-status-1 "not selected: ${excl_mcp_name}" \
    "status did not name the installed excluded MCP server"
for category in skills plugins mcp; do
    reject_log drop-status-1 "[EXPORT] ${category}:" \
        "status offered excluded ${category} for export"
done
elem_make sync "$drop_home" "$drop_env" drop-sync-2 "$DOTFILES_DIR" "$checkout" || {
    cat "${tmp_dir}/drop-sync-2.log" >&2
    fail "sync after the exclusion failed"
}
elem_expect_harnesses "$drop_home" absent "$excl_skill_name" \
    "$excl_plugin_spec" "$excl_mcp_name" ||
    fail "sync after the exclusion left an excluded element in a harness"
elem_make status "$drop_home" "$drop_env" drop-status-2 "$DOTFILES_DIR" "$DOTFILES_DIR" || {
    cat "${tmp_dir}/drop-status-2.log" >&2
    fail "status after removing the excluded elements failed"
}
for category in skills plugins mcp; do
    reject_log drop-status-2 "[UPDATE] ${category}:" \
        "status still reported ${category} drift after sync removed it"
done
echo "[INFO] elements: newly excluded skill, plugin, and MCP leave every harness; status reports them first"

# test_excluding_codex_harness_skips_codex_config_skills_plugins_and_mcp
# A machine without Codex has no ~/.codex. Sync must not create it, call the
# Codex CLI, or drop the skills of Claude Code and Pi.
nocodex_home="${tmp_dir}/nocodex-home"
nocodex_env="${tmp_dir}/nocodex.env"
write_env "$nocodex_env" 'DOTFILES_SELECTION="agents,-agents/harness/codex"'
elem_prepare_home "$nocodex_home" "$nocodex_env" "$DOTFILES_DIR"
rm -rf "${nocodex_home}/.codex" "${nocodex_home}/.local/bin/codex"
# gnhf and the Herdr hook belong to other paths of the selection; they are
# installed already, so the sync result depends only on the harnesses.
printf '#!/bin/sh\necho "gnhf 1.0.0"\n' >"${nocodex_home}/.local/bin/gnhf"
chmod +x "${nocodex_home}/.local/bin/gnhf"
mkdir -p "${nocodex_home}/.claude/hooks"
printf '#!/bin/sh\n' >"${nocodex_home}/.claude/hooks/herdr-agent-state.sh"
elem_make sync "$nocodex_home" "$nocodex_env" nocodex-sync "$DOTFILES_DIR" "$checkout" || {
    cat "${tmp_dir}/nocodex-sync.log" >&2
    fail "sync without the Codex harness failed"
}
expect_log nocodex-sync '[RESULT] PASS' "sync without the Codex harness did not pass"
if [ -e "${nocodex_home}/.codex" ] || [ -L "${nocodex_home}/.codex" ]; then
    find "${nocodex_home}/.codex" >&2
    fail "sync without the Codex harness created Codex config, plugin, MCP or skill targets"
fi
[ ! -s "${nocodex_home}.codex.log" ] || {
    cat "${nocodex_home}.codex.log" >&2
    fail "sync without the Codex harness ran the Codex CLI"
}
jq -r '.skills | keys[]' "${DOTFILES_DIR}/.agents/skill-lock.json" | sort \
    >"${tmp_dir}/nocodex-skills.txt"
for skill_root in "${nocodex_home}/.agents/skills" "${nocodex_home}/.claude/skills" \
    "${nocodex_home}/.pi/agent/skills"; do
    find -L "$skill_root" -mindepth 2 -maxdepth 2 -name SKILL.md |
        awk -F / '{ print $(NF - 1) }' | sort >"${tmp_dir}/nocodex-actual.txt"
    cmp -s "${tmp_dir}/nocodex-skills.txt" "${tmp_dir}/nocodex-actual.txt" || {
        diff "${tmp_dir}/nocodex-skills.txt" "${tmp_dir}/nocodex-actual.txt" >&2 || true
        fail "sync without the Codex harness did not keep every skill in ${skill_root}"
    }
done
elem_make status "$nocodex_home" "$nocodex_env" nocodex-status "$DOTFILES_DIR" "$DOTFILES_DIR" || {
    cat "${tmp_dir}/nocodex-status.log" >&2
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
    expect_log nocodex-status "$row" "status did not report the excluded Codex harness"
done
for category in skills plugins mcp settings:claude settings:pi; do
    reject_log nocodex-status "[UPDATE] ${category}:" \
        "status reported ${category} drift right after sync without Codex"
done
[ ! -e "${nocodex_home}/.codex" ] || fail "status without the Codex harness created ~/.codex"
echo "[INFO] harness: excluding Codex skips its config, skills, plugins and MCP; Claude and Pi keep skills"

# test_new_skill_under_selected_author_installs_on_next_sync_and_upgrade
# The fixture repository holds only the tracked and new files of this
# checkout, never ignored build output.
author_pub="${tmp_dir}/author-pub"
author_client="${tmp_dir}/author-client"
author_home="${tmp_dir}/author-home"
author_env="${tmp_dir}/author.env"
mkdir -p "$author_pub"
git -C "$DOTFILES_DIR" ls-files -z --cached --others --exclude-standard |
    while IFS= read -r -d '' tracked; do
        [ -e "${DOTFILES_DIR}/${tracked}" ] && printf '%s\0' "$tracked"
    done |
    tar -C "$DOTFILES_DIR" --null -T - -cf - | tar -C "$author_pub" -xf -
smoke_git_fixture_clone "$git_id_template" "$author_pub"
git -C "$author_pub" add -A
git -C "$author_pub" commit --quiet -m "test: initial full dotfiles checkout"
git clone --quiet "$author_pub" "$author_client"
write_env "$author_env" \
    "DOTFILES_SELECTION=${skill_author_branch},agents/harness/claude-code,agents/harness/pi"
cp "$author_env" "${tmp_dir}/author-before.env"
elem_prepare_home "$author_home" "$author_env" "$author_client"
elem_make sync "$author_home" "$author_env" author-sync-1 \
    "$author_client" "$author_client" || {
    cat "${tmp_dir}/author-sync-1.log" >&2
    fail "initial author sync failed"
}
[ -f "${author_home}/.agents/skills/${kept_skill_name}/SKILL.md" ] ||
    fail "initial author sync did not install ${kept_skill_name}"
[ ! -e "${author_home}/.agents/skills/${excl_author_skill}" ] ||
    fail "initial author sync installed other author's skill ${excl_author_skill}"

# Publish a new skill under the selected author; DOTFILES_SELECTION stays.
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
elem_make sync "$author_home" "$author_env" author-sync-2 \
    "$author_client" "$author_client" || {
    cat "${tmp_dir}/author-sync-2.log" >&2
    fail "follow-up author sync failed"
}
expect_log author-sync-2 '[RESULT] PASS' "follow-up author sync did not pass"
author_expect_skill author-new-sync-fixture sync
author_publish_skill author-new-upgrade-fixture
elem_make upgrade "$author_home" "$author_env" author-upgrade \
    "$author_client" "$author_client" || {
    cat "${tmp_dir}/author-upgrade.log" >&2
    fail "author upgrade failed"
}
author_expect_skill author-new-upgrade-fixture upgrade
cmp -s "${tmp_dir}/author-before.env" "$author_env" ||
    fail "sync or upgrade edited DOTFILES_SELECTION to install a new author skill"
echo "[INFO] elements: new skill under selected author installs on next sync and upgrade"

# Employer identity isolation under work/identity.
work_fixture="${tmp_dir}/work-fixture"
work_stubs="${tmp_dir}/work-stubs"
mkdir -p "$work_fixture" "$work_stubs"
cp "${DOTFILES_DIR}/Makefile" "${DOTFILES_DIR}/justfile" "$work_fixture/"
cat >"${work_fixture}/install.sh" <<'STUB'
#!/bin/bash
set -eu
source "$GROUPS_TEST_REPO/install.sh"
setup_repo_git() { :; }
ensure_jq() { :; }
install_uv() { :; }
install_zsh() { :; }
install_oh_my_zsh() { :; }
install_tools() { :; }
install_fonts() { :; }
install_node() { :; }
activate_node() { :; }
install_developer_tools() { :; }
install_terminal_colors() { :; }
install_macos_apps() { :; }
install_tmux_plugins() { :; }
setup_firstmate() { :; }
configure_agent_apps() { :; }
sync_agent_config() { :; }
main
STUB
chmod +x "${work_fixture}/install.sh"
cat >"${work_stubs}/ssh-keygen" <<'STUB'
#!/bin/sh
key_path=""
comment=""
while [ "$#" -gt 0 ]; do
    case "$1" in
    -f) shift; key_path="$1" ;;
    -C) shift; comment="$1" ;;
    esac
    shift
done
[ -n "$key_path" ] || exit 1
printf 'private key\n' >"$key_path"
printf 'ssh-ed25519 stub %s\n' "$comment" >"${key_path}.pub"
STUB
chmod +x "${work_stubs}/ssh-keygen"
public_recipe_command "$work_fixture"

run_work_install() {
    local home="$1" env_file="$2" log_name="$3"
    env -u WORK_EMAIL -u XDG_CONFIG_HOME \
        HOME="$home" \
        PATH="${work_stubs}:${SMOKE_BASE_PATH}" \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$env_file" \
        DOTFILES_SCREEN=yes \
        DOTFILES_SKIP_SSH=false \
        "${PUBLIC_RECIPE[@]}" install \
        >"${tmp_dir}/${log_name}.log" 2>&1
}

run_work_status() {
    local home="$1" env_file="$2" log_name="$3"
    mkdir -p "${home}/.local/bin"
    ln -sf "${tool_stubs}/mise" "${home}/.local/bin/mise"
    printf '#!/bin/sh\necho "v24.0.0"\n' >"${home}/.local/bin/node"
    chmod +x "${home}/.local/bin/node"
    env -u WORK_EMAIL -u XDG_CONFIG_HOME \
        HOME="$home" \
        PATH="${home}/.local/bin:${work_stubs}:${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE=work \
        DOTFILES_ENV_FILE="$env_file" \
        DOTFILES_VERBOSE=1 \
        DOTFILES_SKIP_SSH=false \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${stub_dir}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" status \
        >"${tmp_dir}/${log_name}.log" 2>&1
}

run_work_sync() {
    local home="$1" env_file="$2" log_name="$3"
    env -u WORK_EMAIL -u XDG_CONFIG_HOME \
        HOME="$home" \
        PATH="${home}/.local/bin:${work_stubs}:${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE=work \
        DOTFILES_DIR="$checkout" \
        DOTFILES_ENV_FILE="$env_file" \
        DOTFILES_SKIP_SSH=false \
        UPDATE_SCRIPT="${DOTFILES_DIR}/scripts/update-local.sh" \
        INSTALL_SCRIPT="${DOTFILES_DIR}/install.sh" \
        STATE_PLAN="${DOTFILES_DIR}/scripts/state-plan.sh" \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${stub_dir}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" sync \
        >"${tmp_dir}/${log_name}.log" 2>&1
}

test_work_identity_selected_sets_employer_git_and_ssh() {
    local home="${tmp_dir}/work-selected-home"
    local env_file="${tmp_dir}/work-selected.env"
    local work_repo="${home}/apps/digica/project"
    local personal_repo="${home}/apps/personal/project"
    local migrated_home="${tmp_dir}/work-migrated-home"

    mkdir -p "$home" "$migrated_home/.config"
    printf '%s\n' \
        'EMAIL=personal@example.com' \
        'WORK_EMAIL=work.alice@digica.test' \
        'EDITOR=vim' \
        'DOTFILES_SELECTION="work/identity"' >"$env_file"

    run_work_install "$home" "$env_file" work-selected-install || {
        cat "${tmp_dir}/work-selected-install.log" >&2
        fail "install with work/identity selected failed"
    }

    smoke_git_fixture_clone "$git_template" "$work_repo"
    smoke_git_fixture_clone "$git_template" "$personal_repo"

    [ "$(env -u XDG_CONFIG_HOME HOME="$home" GIT_CONFIG_NOSYSTEM=1 \
        git -C "$work_repo" config user.email)" = 'work.alice@digica.test' ] ||
        fail "git config user.email in employer directory did not print WORK_EMAIL"
    [ "$(env -u XDG_CONFIG_HOME HOME="$home" GIT_CONFIG_NOSYSTEM=1 \
        git -C "$work_repo" config core.sshCommand)" = \
        'ssh -i ~/.ssh/id_ed25519_work -o IdentitiesOnly=yes' ] ||
        fail "git config core.sshCommand in employer directory did not use work key"
    [ "$(env -u XDG_CONFIG_HOME HOME="$home" GIT_CONFIG_NOSYSTEM=1 \
        git -C "$personal_repo" config user.email)" != 'work.alice@digica.test' ] ||
        fail "personal directory unexpectedly inherited WORK_EMAIL"

    [ -f "${home}/.ssh/id_ed25519" ] || fail "missing personal SSH key"
    [ -f "${home}/.ssh/id_ed25519_work" ] || fail "missing employer SSH key"
    grep -Fq 'work.alice@digica.test' "${home}/.ssh/id_ed25519_work.pub" ||
        fail "employer SSH public key missing WORK_EMAIL comment"
    [ -L "${home}/.ssh/config.d/work.conf" ] || fail "missing employer SSH host link"
    [ "$(readlink "${home}/.ssh/config.d/work.conf")" = "${DOTFILES_DIR}/config/ssh/work.conf" ] ||
        fail "employer SSH host link points elsewhere"
    grep -Fq 'Host github-work' "${home}/.ssh/config.d/work.conf" ||
        fail "employer SSH host config missing Host github-work"
    grep -Fq 'Include config.d/*.conf' "${home}/.ssh/config" ||
        fail "main SSH config missing config.d include"

    run_work_status "$home" "$env_file" work-selected-status || {
        cat "${tmp_dir}/work-selected-status.log" >&2
        fail "status failed for configured work/identity"
    }
    expect_log work-selected-status '[PASS] work: Employer identity matches repository intent' \
        "status did not pass configured work/identity"

    rm -f "${home}/.config/git/config-work" "${home}/.ssh/config.d/work.conf"
    run_work_status "$home" "$env_file" work-drift-status || {
        cat "${tmp_dir}/work-drift-status.log" >&2
        fail "status failed on work/identity drift"
    }
    expect_log work-drift-status '[UPDATE] work: Employer identity needs repository state: employer Git identity, employer SSH host' \
        "status did not report missing employer Git and SSH host"

    run_work_sync "$home" "$env_file" work-drift-sync || {
        cat "${tmp_dir}/work-drift-sync.log" >&2
        fail "sync failed to restore drifted work/identity"
    }
    expect_log work-drift-sync '[RESULT] PASS' "sync did not pass after restoring work/identity"
    [ -f "${home}/.config/git/config-work" ] || fail "sync did not restore employer Git config"
    [ -L "${home}/.ssh/config.d/work.conf" ] || fail "sync did not restore employer SSH host link"

    # Existing machines with the retired ~/.config/git directory symlink migrate cleanly.
    ln -s "${DOTFILES_DIR}/config/git" "${migrated_home}/.config/git"
    run_work_install "$migrated_home" "$env_file" work-migrated-install || {
        cat "${tmp_dir}/work-migrated-install.log" >&2
        fail "install failed migrating retired ~/.config/git symlink"
    }
    [ -d "${migrated_home}/.config/git" ] && [ ! -L "${migrated_home}/.config/git" ] ||
        fail "retired ~/.config/git directory symlink was not replaced with a real directory"
    [ -L "${migrated_home}/.config/git/config" ] ||
        fail "migrated ~/.config/git/config symlink missing"
    [ -f "${migrated_home}/.config/git/includes" ] ||
        fail "migrated ~/.config/git/includes missing"
    [ ! -e "${DOTFILES_DIR}/config/git/includes" ] ||
        fail "migration wrote includes into the dotfiles checkout"
    echo "[INFO] work/identity: selected sets employer Git identity and SSH key/host"
}

test_work_identity_excluded_allows_missing_work_email() {
    local home="${tmp_dir}/work-excluded-home"
    local env_file="${tmp_dir}/work-excluded.env"
    local work_repo="${home}/apps/digica/project"

    mkdir -p "$home"
    printf '%s\n' \
        'EMAIL=personal@example.com' \
        'EDITOR=vim' \
        'DOTFILES_SELECTION=""' >"$env_file"

    run_work_install "$home" "$env_file" work-excluded-install || {
        cat "${tmp_dir}/work-excluded-install.log" >&2
        fail "install failed when work/identity was excluded and WORK_EMAIL unset"
    }

    [ -L "${home}/.config/git/config" ] || fail "personal git config missing"
    [ -f "${home}/.ssh/id_ed25519" ] || fail "personal SSH key missing"
    [ -L "${home}/.ssh/config.d/dotfiles.conf" ] || fail "personal SSH config missing"

    [ ! -e "${home}/.ssh/id_ed25519_work" ] || fail "unexpected employer SSH key"
    [ ! -e "${home}/.ssh/id_ed25519_work.pub" ] || fail "unexpected employer SSH public key"
    [ ! -e "${home}/.ssh/config.d/work.conf" ] && [ ! -L "${home}/.ssh/config.d/work.conf" ] ||
        fail "unexpected employer SSH host link"
    if grep -Rq 'github-work\|id_ed25519_work' "${home}/.ssh"; then
        fail "employer SSH host or key reference present when work/identity excluded"
    fi

    [ ! -e "${home}/.config/git/config-work" ] || fail "unexpected employer Git config-work"
    [ ! -e "${home}/.config/git/includes" ] || fail "unexpected employer Git includes"
    if grep -Rq 'config-work\|digica' "${home}/.config/git"; then
        fail "employer Git work include present when work/identity excluded"
    fi

    smoke_git_fixture_clone "$git_template" "$work_repo"
    [ "$(env -u XDG_CONFIG_HOME HOME="$home" GIT_CONFIG_NOSYSTEM=1 \
        git -C "$work_repo" config user.email)" = 'patryk.seweryn@gmail.com' ] ||
        fail "employer directory did not fall back to personal email when work/identity excluded"

    run_work_status "$home" "$env_file" work-excluded-status || {
        cat "${tmp_dir}/work-excluded-status.log" >&2
        fail "status failed when work/identity was excluded and WORK_EMAIL unset"
    }
    expect_log work-excluded-status \
        '[SKIP] work: Employer Git identity, SSH key and host (work/identity): not selected' \
        "status did not report unselected work/identity as SKIP"
    echo "[INFO] work/identity: excluded allows missing WORK_EMAIL and omits employer Git/SSH"
}

test_work_identity_selected_without_work_email_fails_clearly() {
    local home="${tmp_dir}/work-missing-email-home"
    local env_file="${tmp_dir}/work-missing-email.env"

    mkdir -p "$home"
    printf '%s\n' \
        'EMAIL=personal@example.com' \
        'EDITOR=vim' \
        'DOTFILES_SELECTION="work/identity"' >"$env_file"

    if run_work_install "$home" "$env_file" work-missing-email-install; then
        fail "install succeeded with work/identity selected and WORK_EMAIL unset"
    fi
    expect_log work-missing-email-install 'WORK_EMAIL is required for work/identity' \
        "install did not explain that WORK_EMAIL is required for work/identity"
    [ -z "$(ls -A "$home")" ] ||
        fail "install modified HOME despite missing WORK_EMAIL for work/identity"

    if run_work_status "$home" "$env_file" work-missing-email-status; then
        fail "status passed with work/identity selected and WORK_EMAIL unset"
    fi
    expect_log work-missing-email-status '[FAIL] work: WORK_EMAIL is required for work/identity' \
        "status did not fail clearly when WORK_EMAIL is missing for work/identity"
    echo "[INFO] work/identity: selected without WORK_EMAIL fails clearly"
}

test_work_identity_selected_sets_employer_git_and_ssh
test_work_identity_excluded_allows_missing_work_email
test_work_identity_selected_without_work_email_fails_clearly

# GUI applications (#113): macOS Brewfile filtering, Linux apt/snap install,
# no-sudo skip with admin command, and darwin-only skip.
apps_narrow_bin="${tmp_dir}/apps-narrow-bin"
mkdir -p "$apps_narrow_bin"
for cmd in bash sh cat grep sed awk tr cut head tail paste mktemp mkfifo date tee rm mkdir mv cp ln touch chmod dirname basename uname env jq sort readlink sleep kill ps wc git make cmp diff find; do
    resolved="$(PATH="$SMOKE_BASE_PATH" command -v "$cmd" 2>/dev/null || true)"
    [ -n "$resolved" ] && ln -sf "$resolved" "${apps_narrow_bin}/${cmd}"
done
for py in python3.14 python3.13 python3.12 python3.11 python3; do
    resolved="$(PATH="$SMOKE_BASE_PATH" command -v "$py" 2>/dev/null || true)"
    [ -n "$resolved" ] && ln -sf "$resolved" "${apps_narrow_bin}/${py}"
done
cp "${stub_dir}/yt-dlp" "${stub_dir}/gh" "$apps_narrow_bin"/

# test_excluding_apps_media_skips_spotify_on_macos_and_linux
apps_env="${tmp_dir}/apps-no-media.env"
write_env "$apps_env" 'DOTFILES_SELECTION=apps,-apps/media'
apps_macos_home="${tmp_dir}/apps-macos-home"
apps_linux_home="${tmp_dir}/apps-linux-home"
apps_macos_stubs="${tmp_dir}/apps-macos-stubs"
apps_linux_stubs="${tmp_dir}/apps-linux-stubs"
apps_brew_log="${tmp_dir}/apps-brew.log"
apps_brew_files="${tmp_dir}/apps-brew-files.log"
apps_brew_state="${tmp_dir}/apps-brew.state"
apps_linux_log="${tmp_dir}/apps-linux.log"
apps_linux_state="${tmp_dir}/apps-linux-state"
mkdir -p "$apps_macos_stubs" "$apps_linux_stubs" "$apps_linux_state"

cat >"${apps_macos_stubs}/brew" <<'STUB'
#!/bin/bash
if [ "$1" = --prefix ]; then
    printf '%s/.local\n' "$HOME"
    exit 0
fi
printf 'brew %s\n' "$*" >>"$APPS_BREW_LOG"
file="" prev=""
for arg in "$@"; do
    if [ "$prev" = --file ]; then
        file="$arg"
        break
    fi
    prev="$arg"
done
if [ -n "$file" ] && [ -f "$file" ]; then
    cat "$file" >>"$APPS_BREW_FILES"
    printf -- '---\n' >>"$APPS_BREW_FILES"
fi
if [ "$1 $2" = "bundle check" ]; then
    [ -f "$APPS_BREW_STATE" ]
    exit
fi
if [ "$1 $2" = "bundle install" ]; then
    touch "$APPS_BREW_STATE"
fi
exit 0
STUB
cat >"${apps_macos_stubs}/defaults" <<'STUB'
#!/bin/sh
exit 0
STUB
chmod +x "${apps_macos_stubs}/brew" "${apps_macos_stubs}/defaults"

cat >"${apps_linux_stubs}/sudo" <<'STUB'
#!/bin/bash
printf 'sudo %s\n' "$*" >>"$APPS_LINUX_LOG"
"$@"
STUB
cat >"${apps_linux_stubs}/dpkg-query" <<'STUB'
#!/bin/bash
pkg="${@: -1}"
if [ -f "${APPS_LINUX_STATE}/apt-${pkg}" ]; then
    echo "install ok installed"
    exit 0
fi
exit 1
STUB
cat >"${apps_linux_stubs}/apt-get" <<'STUB'
#!/bin/bash
pkg="${@: -1}"
printf 'apt-get %s\n' "$*" >>"$APPS_LINUX_LOG"
touch "${APPS_LINUX_STATE}/apt-${pkg}"
STUB
cat >"${apps_linux_stubs}/apt-cache" <<'STUB'
#!/bin/bash
[ "$1" = show ] || exit 1
case "$2" in
code | docker.io | google-chrome-stable | brave-browser | telegram-desktop | obsidian | spotify-client)
    exit 0
    ;;
esac
exit 1
STUB
cat >"${apps_linux_stubs}/snap" <<'STUB'
#!/bin/bash
if [ "$1" = list ]; then
    [ -f "${APPS_LINUX_STATE}/snap-${2}" ]
    exit
fi
pkg="${@: -1}"
printf 'snap %s\n' "$*" >>"$APPS_LINUX_LOG"
touch "${APPS_LINUX_STATE}/snap-${pkg}"
STUB
chmod +x "${apps_linux_stubs}/sudo" "${apps_linux_stubs}/dpkg-query" \
    "${apps_linux_stubs}/apt-get" "${apps_linux_stubs}/apt-cache" \
    "${apps_linux_stubs}/snap"

prepare_apps_home() {
    local home="$1" platform="$2"
    mkdir -p "${home}/.local/bin"
    ln -sf "${single_stubs}/mise" "${home}/.local/bin/mise"
    printf '#!/bin/sh\necho "v24.0.0"\n' >"${home}/.local/bin/node"
    chmod +x "${home}/.local/bin/node"
    env HOME="$home" DOTFILES_ENV_FILE="$apps_env" DOTFILES_DIR="$DOTFILES_DIR" \
        DOTFILES_PLATFORM="$platform" DOTFILES_SCREEN=yes HAS_SUDO=true \
        PATH="${home}/.local/bin:${apps_narrow_bin}" \
        bash -c '
            source "$1/install.sh" &&
                update_managed_links >/dev/null &&
                configure_mise_env_profile >/dev/null
        ' _ "$DOTFILES_DIR"
}
prepare_apps_home "$apps_macos_home" darwin
prepare_apps_home "$apps_linux_home" linux

run_apps_recipe() {
    local platform="$1" recipe="$2" home="$3" stubs="$4" log="$5"
    env HOME="$home" \
        PATH="${home}/.local/bin:${stubs}:${apps_narrow_bin}" \
        CALLS_LOG="$calls" GROUPS_CASE=apps \
        APPS_BREW_LOG="$apps_brew_log" \
        APPS_BREW_FILES="$apps_brew_files" \
        APPS_BREW_STATE="$apps_brew_state" \
        APPS_LINUX_LOG="$apps_linux_log" \
        APPS_LINUX_STATE="$apps_linux_state" \
        DOTFILES_PLATFORM="$platform" DOTFILES_SCREEN=yes HAS_SUDO=true \
        DOTFILES_DIR="$checkout" DOTFILES_ENV_FILE="$apps_env" \
        UPDATE_SCRIPT="${DOTFILES_DIR}/scripts/update-local.sh" \
        INSTALL_SCRIPT="${DOTFILES_DIR}/install.sh" \
        STATE_PLAN="${DOTFILES_DIR}/scripts/state-plan.sh" \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${stub_dir}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        GUI_APPS="${DOTFILES_DIR}/scripts/apps.sh" \
        "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" "$recipe" \
        >"${tmp_dir}/${log}.log" 2>&1
}

for recipe in sync upgrade; do
    rm -f "$apps_brew_state"
    : >"$apps_brew_log"
    : >"$apps_brew_files"
    run_apps_recipe darwin "$recipe" "$apps_macos_home" "$apps_macos_stubs" "apps-macos-${recipe}" || {
        cat "${tmp_dir}/apps-macos-${recipe}.log" >&2
        fail "macOS ${recipe} with apps,-apps/media failed"
    }
    expect_log "apps-macos-${recipe}" '[RESULT] PASS' "macOS ${recipe} did not pass"
    expect_log "apps-macos-${recipe}" 'apps/media/spotify' "macOS ${recipe} did not name apps/media/spotify"
    expect_log "apps-macos-${recipe}" 'not selected' "macOS ${recipe} did not report not selected for Spotify"
    grep -Fx 'cask "visual-studio-code"' "$apps_brew_files" >/dev/null ||
        fail "macOS ${recipe} omitted visual-studio-code from Brewfile"
    if grep -Fx 'cask "spotify"' "$apps_brew_files" >/dev/null; then
        fail "macOS ${recipe} passed excluded spotify cask to brew bundle"
    fi

    rm -f "${apps_linux_state}"/*
    : >"$apps_linux_log"
    run_apps_recipe linux "$recipe" "$apps_linux_home" "$apps_linux_stubs" "apps-linux-${recipe}" || {
        cat "${tmp_dir}/apps-linux-${recipe}.log" >&2
        fail "Linux ${recipe} with apps,-apps/media failed"
    }
    expect_log "apps-linux-${recipe}" '[RESULT] PASS' "Linux ${recipe} did not pass"
    expect_log "apps-linux-${recipe}" 'apps/media/spotify' "Linux ${recipe} did not name apps/media/spotify"
    expect_log "apps-linux-${recipe}" 'not selected' "Linux ${recipe} did not report not selected for Spotify"
    grep -Fx 'sudo apt-get install -y code' "$apps_linux_log" >/dev/null ||
        fail "Linux ${recipe} did not install VS Code via apt-get"
    grep -Fx 'sudo snap install slack' "$apps_linux_log" >/dev/null ||
        fail "Linux ${recipe} did not install Slack via snap"
    if grep -F 'spotify' "$apps_linux_log" >/dev/null; then
        fail "Linux ${recipe} installed excluded Spotify"
    fi
    expect_log "apps-linux-${recipe}" 'apps/dev/ghostty' "Linux ${recipe} did not skip darwin-only Ghostty"
    expect_log "apps-linux-${recipe}" 'macOS only' "Linux ${recipe} did not report macOS only reason"
done
echo "[INFO] apps: excluding apps/media skips Spotify with apps/media/spotify and not selected on macOS and Linux"

# test_linux_apps_install_via_apt_or_snap_and_skip_without_sudo
linux_apps_env="${tmp_dir}/linux-apps-only.env"
write_env "$linux_apps_env" 'DOTFILES_SELECTION=apps/dev/vscode,apps/dev/ghostty,apps/hardware/qmk-toolbox'
linux_snap_only="${tmp_dir}/apps-linux-snap-only"
mkdir -p "$linux_snap_only"
cp "${apps_linux_stubs}/sudo" "${apps_linux_stubs}/dpkg-query" "${apps_linux_stubs}/snap" "$linux_snap_only"/

rm -f "${apps_linux_state}"/*
: >"$apps_linux_log"
env HOME="$apps_linux_home" DOTFILES_DIR="$DOTFILES_DIR" \
    DOTFILES_ENV_FILE="$linux_apps_env" \
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
    APPS_LINUX_LOG="$apps_linux_log" APPS_LINUX_STATE="$apps_linux_state" \
    PATH="${apps_linux_stubs}:${apps_narrow_bin}" \
    bash -c 'source "$1/bootstrap.d/10-macos-apps.sh" && IS_LINUX=true install_macos_apps' \
    _ "$DOTFILES_DIR" >"${tmp_dir}/apps-linux-apt-install.log" 2>&1 || {
    cat "${tmp_dir}/apps-linux-apt-install.log" >&2
    fail "Linux apt install of apps/dev/vscode failed"
}
grep -Fx 'sudo apt-get install -y code' "$apps_linux_log" >/dev/null ||
    fail "Linux apt install did not install VS Code via apt-get"
expect_log apps-linux-apt-install '[SKIP] Ghostty (apps/dev/ghostty): macOS only' \
    "Linux apt install did not skip darwin-only Ghostty"
expect_log apps-linux-apt-install '[SKIP] QMK Toolbox (apps/hardware/qmk-toolbox): macOS only' \
    "Linux apt install did not skip darwin-only QMK Toolbox"

rm -f "${apps_linux_state}"/*
: >"$apps_linux_log"
env HOME="$apps_linux_home" DOTFILES_DIR="$DOTFILES_DIR" \
    DOTFILES_ENV_FILE="$linux_apps_env" \
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
    APPS_LINUX_LOG="$apps_linux_log" APPS_LINUX_STATE="$apps_linux_state" \
    PATH="${linux_snap_only}:${apps_narrow_bin}" \
    bash -c 'source "$1/bootstrap.d/10-macos-apps.sh" && IS_LINUX=true install_macos_apps' \
    _ "$DOTFILES_DIR" >"${tmp_dir}/apps-linux-snap-install.log" 2>&1 || {
    cat "${tmp_dir}/apps-linux-snap-install.log" >&2
    fail "Linux snap install of apps/dev/vscode failed"
}
grep -Fx 'sudo snap install --classic code' "$apps_linux_log" >/dev/null ||
    fail "Linux snap install did not install VS Code via snap --classic"

rm -f "${apps_linux_state}"/*
: >"$apps_linux_log"
env HOME="$apps_linux_home" DOTFILES_DIR="$DOTFILES_DIR" \
    DOTFILES_ENV_FILE="$linux_apps_env" \
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
    APPS_LINUX_LOG="$apps_linux_log" APPS_LINUX_STATE="$apps_linux_state" \
    PATH="${apps_linux_stubs}:${apps_narrow_bin}" \
    bash -c 'source "$1/bootstrap.d/10-macos-apps.sh" && IS_LINUX=true install_macos_apps' \
    _ "$DOTFILES_DIR" >"${tmp_dir}/apps-linux-nosudo-install.log" 2>&1 || {
    cat "${tmp_dir}/apps-linux-nosudo-install.log" >&2
    fail "Linux no-sudo install of apps/dev/vscode failed"
}
[ ! -s "$apps_linux_log" ] || fail "Linux no-sudo install ran sudo: $(cat "$apps_linux_log")"
expect_log apps-linux-nosudo-install \
    '[SKIP] VS Code (apps/dev/vscode): needs sudo (run: sudo apt-get install -y code)' \
    "Linux no-sudo install did not print the administrator command"
expect_log apps-linux-nosudo-install '[SKIP] Ghostty (apps/dev/ghostty): macOS only' \
    "Linux no-sudo install did not skip darwin-only Ghostty"
expect_log apps-linux-nosudo-install '[SKIP] QMK Toolbox (apps/hardware/qmk-toolbox): macOS only' \
    "Linux no-sudo install did not skip darwin-only QMK Toolbox"

env HOME="$apps_linux_home" \
    PATH="${apps_linux_home}/.local/bin:${apps_linux_stubs}:${apps_narrow_bin}" \
    CALLS_LOG="$calls" GROUPS_CASE=apps \
    APPS_LINUX_STATE="$apps_linux_state" \
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
    DOTFILES_DIR="$DOTFILES_DIR" DOTFILES_ENV_FILE="$linux_apps_env" \
    STATE_PLAN="${DOTFILES_DIR}/scripts/state-plan.sh" \
    CORE_TOOLS="${stub_dir}/core-tools" \
    SYNC_AGENTS="${stub_dir}/sync-agents" \
    AGENT_TOOLS="${stub_dir}/agent-tools" \
    GUI_APPS="${DOTFILES_DIR}/scripts/apps.sh" \
    "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" status \
    >"${tmp_dir}/apps-linux-nosudo-status.log" 2>&1 || {
    cat "${tmp_dir}/apps-linux-nosudo-status.log" >&2
    fail "Linux no-sudo status for apps failed"
}
expect_log apps-linux-nosudo-status \
    '[SKIP] apps: VS Code (apps/dev/vscode): needs sudo (run: sudo apt-get install -y code)' \
    "Linux no-sudo status did not report the VS Code administrator command"
expect_log apps-linux-nosudo-status \
    '[SKIP] conditions: Ghostty (apps/dev/ghostty): macOS only' \
    "Linux no-sudo status did not skip darwin-only Ghostty"
expect_log apps-linux-nosudo-status \
    '[SKIP] conditions: QMK Toolbox (apps/hardware/qmk-toolbox): macOS only' \
    "Linux no-sudo status did not skip darwin-only QMK Toolbox"
echo "[INFO] apps: Linux apps install via apt or snap with sudo, skip with admin command without sudo, and skip darwin-only apps"

# First-install selection (#131): .env.example omits DOTFILES_SELECTION=,
# missing key opens picker on TTY (aborting with exit 1 and no write on cancel)
# or writes DOTFILES_SELECTION= non-interactively, while empty DOTFILES_SELECTION=
# installs required nodes only without opening the picker.
test_env_example_omits_dotfiles_selection() {
    local template="${DOTFILES_DIR}/.env.example"
    [ -f "$template" ] || fail "missing .env.example"
    if grep -Eq '^[[:space:]]*(export[[:space:]]+)?DOTFILES_SELECTION=' "$template"; then
        fail ".env.example must omit any active DOTFILES_SELECTION= assignment"
    fi
    (
        unset DOTFILES_SELECTION
        # shellcheck disable=SC1090
        . "$template"
        [ -z "${DOTFILES_SELECTION+set}" ]
    ) || fail "sourcing .env.example must leave DOTFILES_SELECTION unset"
    echo "[INFO] first-install: .env.example omits DOTFILES_SELECTION="
}

run_first_install_pty() {
    local home="$1" env_file="$2" keys="$3" log_name="$4" mode="${5:-public}"
    local -a cmd
    if [ "$mode" = public ]; then
        public_recipe_command "${tmp_dir}/fixture"
        cmd=("${PUBLIC_RECIPE[@]}" install)
    else
        cmd=("${tmp_dir}/fixture/install.sh")
    fi
    HOME="$home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE="first-install" \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$env_file" \
        DOTFILES_PLATFORM="${DOTFILES_PLATFORM:-linux}" \
        DOTFILES_SCREEN="${DOTFILES_SCREEN:-yes}" \
        HAS_SUDO="${HAS_SUDO:-false}" \
        DOTFILES_SKIP_SSH=true \
        "$PYTHON_BIN" "${tmp_dir}/pty-picker.py" "${tmp_dir}/${log_name}.log" "$keys" "${cmd[@]}"
}

test_first_install_distinguishes_missing_key_from_empty_selection() {
    local missing_home="${tmp_dir}/first-missing-home"
    local missing_env="${tmp_dir}/first-missing.env"
    local empty_home="${tmp_dir}/first-empty-home"
    local empty_env="${tmp_dir}/first-empty.env"
    mkdir -p "$missing_home" "$empty_home"

    # Missing key on TTY opens picker, saves selection to .env, and installs it.
    cp "${DOTFILES_DIR}/.env.example" "$missing_env"
    : >"$calls"
    run_first_install_pty "$missing_home" "$missing_env" \
        'DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,SPACE,ENTER' first-missing-tty || {
        cat "${tmp_dir}/first-missing-tty.log" >&2
        fail "first install on PTY with missing DOTFILES_SELECTION failed"
    }
    expect_log first-missing-tty 'Install tree -' \
        "first install with missing DOTFILES_SELECTION did not open the picker"
    grep -Fx 'DOTFILES_SELECTION=apps' "$missing_env" >/dev/null || {
        cat "$missing_env" >&2
        fail "first install did not write DOTFILES_SELECTION=apps to .env"
    }
    grep -Fx 'step macos-apps' "$calls" >/dev/null ||
        fail "first install did not run the selected apps step"
    [ -L "${missing_home}/.zshrc" ] ||
        fail "first install did not link required .zshrc"

    # Present empty DOTFILES_SELECTION= on TTY does NOT open picker and installs
    # required nodes only (sending Q would abort if the picker opened).
    write_env "$empty_env" 'DOTFILES_SELECTION='
    : >"$calls"
    run_first_install_pty "$empty_home" "$empty_env" 'Q' first-empty-tty || {
        cat "${tmp_dir}/first-empty-tty.log" >&2
        fail "install on PTY with empty DOTFILES_SELECTION= failed"
    }
    reject_log first-empty-tty 'Install tree -' \
        "install with empty DOTFILES_SELECTION= unexpectedly opened the picker"
    grep -Fx 'DOTFILES_SELECTION=' "$empty_env" >/dev/null ||
        fail "install with empty DOTFILES_SELECTION= changed the selection"
    grep -Fx 'step node' "$calls" >/dev/null ||
        fail "install with empty DOTFILES_SELECTION= skipped required node step"
    if grep -Fx 'step macos-apps' "$calls" >/dev/null ||
        grep -Fx 'step agent-config' "$calls" >/dev/null; then
        fail "install with empty DOTFILES_SELECTION= ran optional steps"
    fi
    [ -L "${empty_home}/.zshrc" ] ||
        fail "install with empty DOTFILES_SELECTION= omitted required .zshrc"
    [ ! -e "${empty_home}/.config/ruff" ] && [ ! -L "${empty_home}/.config/ruff" ] ||
        fail "install with empty DOTFILES_SELECTION= created optional ruff link"
    echo "[INFO] first-install: missing key opens picker; present empty key installs required only"
}

test_first_install_cancel_aborts_without_writing_env_and_non_tty_selects_required() {
    local cancel_home="${tmp_dir}/first-cancel-home"
    local cancel_env="${tmp_dir}/first-cancel.env"
    local nontty_home="${tmp_dir}/first-nontty-home"
    local nontty_env="${tmp_dir}/first-nontty.env"
    local rc
    mkdir -p "$cancel_home" "$nontty_home"

    # Cancel on TTY with q aborts with exit 1, writes nothing to .env, and leaves
    # HOME untouched.
    write_env "$cancel_env"
    cp "$cancel_env" "${tmp_dir}/first-cancel-before.env"
    : >"$calls"
    rc=0
    run_first_install_pty "$cancel_home" "$cancel_env" \
        'DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,SPACE,Q' first-cancel-tty public || rc=$?
    if [ "$SMOKE_RUNNER" = just ]; then
        [ "$rc" -eq 1 ] || fail "just install cancel exited ${rc}; expected 1"
    else
        [ "$rc" -ne 0 ] || fail "make install cancel succeeded; expected failure"
    fi
    expect_log first-cancel-tty '[INFO] Selection cancelled' \
        "first-install cancel did not report cancellation"
    cmp -s "$cancel_env" "${tmp_dir}/first-cancel-before.env" ||
        fail "first-install cancel modified .env"
    if grep -Eq '^[[:space:]]*(export[[:space:]]+)?DOTFILES_SELECTION=' "$cancel_env"; then
        fail "first-install cancel wrote DOTFILES_SELECTION to .env"
    fi
    [ ! -s "$calls" ] || fail "first-install cancel ran install steps"
    [ -z "$(ls -A "$cancel_home")" ] || fail "first-install cancel modified HOME"

    # Also verify direct install.sh cancel exits exactly 1 (even under Make).
    rc=0
    run_first_install_pty "$cancel_home" "$cancel_env" 'Q' first-cancel-direct direct || rc=$?
    [ "$rc" -eq 1 ] || fail "direct install.sh first-install cancel exited ${rc}; expected 1"
    cmp -s "$cancel_env" "${tmp_dir}/first-cancel-before.env" ||
        fail "direct install.sh first-install cancel modified .env"
    [ -z "$(ls -A "$cancel_home")" ] || fail "direct install.sh first-install cancel modified HOME"

    # Non-TTY first install writes DOTFILES_SELECTION= and installs required only.
    write_env "$nontty_env"
    : >"$calls"
    public_recipe_command "${tmp_dir}/fixture"
    HOME="$nontty_home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE="first-nontty" \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$nontty_env" \
        DOTFILES_PLATFORM="${DOTFILES_PLATFORM:-linux}" \
        DOTFILES_SCREEN="${DOTFILES_SCREEN:-yes}" \
        HAS_SUDO="${HAS_SUDO:-false}" \
        DOTFILES_SKIP_SSH=true \
        "${PUBLIC_RECIPE[@]}" install </dev/null >"${tmp_dir}/first-nontty.log" 2>&1 || {
        cat "${tmp_dir}/first-nontty.log" >&2
        fail "non-TTY first install failed"
    }
    reject_log first-nontty 'Install tree -' \
        "non-TTY first install tried to open the picker"
    grep -Fx 'DOTFILES_SELECTION=' "$nontty_env" >/dev/null || {
        cat "$nontty_env" >&2
        fail "non-TTY first install did not write DOTFILES_SELECTION="
    }
    grep -Fx 'step node' "$calls" >/dev/null ||
        fail "non-TTY first install skipped required node step"
    if grep -Fx 'step macos-apps' "$calls" >/dev/null ||
        grep -Fx 'step agent-config' "$calls" >/dev/null; then
        fail "non-TTY first install ran optional steps"
    fi
    [ -L "${nontty_home}/.zshrc" ] ||
        fail "non-TTY first install omitted required .zshrc"
    [ ! -e "${nontty_home}/.config/ruff" ] && [ ! -L "${nontty_home}/.config/ruff" ] ||
        fail "non-TTY first install created optional ruff link"
    [ ! -d "${nontty_home}/.claude" ] ||
        fail "non-TTY first install created optional agent directories"
    echo "[INFO] first-install: cancel aborts with exit 1 and no write; non-TTY writes DOTFILES_SELECTION="
}

test_env_example_omits_dotfiles_selection
test_first_install_distinguishes_missing_key_from_empty_selection
test_first_install_cancel_aborts_without_writing_env_and_non_tty_selects_required

# Caching and fixture isolation checks (#159):
# 1. DOTFILES_PYTHON caches native Python >= 3.11 without calling uv.
# 2. paths_load + repeated path_active/path_state/path_reason execute
#    install-tree.py once, and invalidate when env or facts change.
# 3. smoke_git_fixture_clone isolates sibling clones from the template.
cache_test_log="${tmp_dir}/cache-test-calls.log"
cat >"${tmp_dir}/python-all-counter" <<PYWRAP
#!/bin/bash
printf '%s\n' "\${2:-}" >>"${cache_test_log}"
exec "${tree_python}" "\$@"
PYWRAP
chmod +x "${tmp_dir}/python-all-counter"
: >"$cache_test_log"
cache_env="${tmp_dir}/cache-test.env"
write_env "$cache_env" 'DOTFILES_SELECTION=agents'
(
    export DOTFILES_DIR DOTFILES_ENV_FILE="$cache_env"
    export INSTALL_TREE_PYTHON="${tmp_dir}/python-all-counter"
    export DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false
    unset DOTFILES_GROUPS_CACHE_ENV DOTFILES_GROUPS_CACHE_SIG \
        DOTFILES_GROUPS_CACHE_GROUPS DOTFILES_GROUPS_CACHE_VALUE \
        DOTFILES_GROUPS_CACHE_MIGRATE DOTFILES_GROUPS_CACHE_OLD \
        DOTFILES_RESOLVED_JSON_FILE DOTFILES_RESOLVED_CACHE_ENV
    # shellcheck source=scripts/groups.sh
    source "${DOTFILES_DIR}/scripts/groups.sh"
    paths_load
    path_active agents/skills
    path_active agents/mcp
    [ "$(path_state agents/skills)" = selected ]
    [ "$(path_reason apps)" = "not selected" ]
    [ "$(wc -l <"$cache_test_log" | tr -d ' ')" -eq 1 ] ||
        fail "paths_load + path lookups invoked install-tree.py $(wc -l <"$cache_test_log" | tr -d ' ') times; expected 1"

    # Changing the env file selection invalidates the cache automatically.
    write_env "$cache_env" 'DOTFILES_SELECTION='
    ! path_active agents/skills
    [ "$(wc -l <"$cache_test_log" | tr -d ' ')" -eq 2 ] ||
        fail "env file edit did not invalidate paths_load cache"

    # Changing a machine fact invalidates the cache automatically.
    DOTFILES_PLATFORM=darwin
    paths_load
    [ "$(wc -l <"$cache_test_log" | tr -d ' ')" -eq 3 ] ||
        fail "platform change did not invalidate paths_load cache"
) || fail "groups.sh memoization and invalidation check failed"

# Clones from the read-only git fixture template must stay isolated.
iso_a="${tmp_dir}/iso-a"
iso_b="${tmp_dir}/iso-b"
smoke_git_fixture_clone "$git_id_template" "$iso_a"
smoke_git_fixture_clone "$git_id_template" "$iso_b"
printf 'only-a\n' >"${iso_a}/marker"
git -C "$iso_a" add marker
git -C "$iso_a" commit --quiet -m "test: isolated clone a"
[ ! -e "${iso_b}/marker" ] || fail "git fixture clone leaked working tree file"
[ ! -e "${git_id_template}/marker" ] || fail "git fixture clone mutated template"
if git -C "$iso_b" rev-parse --verify HEAD >/dev/null 2>&1; then
    fail "git fixture clone leaked commit into sibling clone"
fi
if git -C "$git_id_template" rev-parse --verify HEAD >/dev/null 2>&1; then
    fail "git fixture clone leaked commit into template"
fi
echo "[INFO] cache: DOTFILES_PYTHON, memoized resolution, invalidation, and git fixture isolation passed"

echo "[INFO] Install group smoke test passed (external installers simulated)"
