#!/bin/bash
# Drive public Make commands with these selections: no setting (migrates to
# required nodes, dev/lint, dev/hooks and work/identity), required nodes
# only, all groups, an unknown path, and an excluded required node. Old
# DOTFILES_GROUPS settings migrate once. Install and sync still skip by the
# old groups core, agents and desktop, which the resolver answers.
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
    ghostty_target='.config/ghostty/config'
    vscode_settings_target='.config/Code/User/settings.json'
    ;;
esac

# Install: the real main flow with external installers replaced by loggers.
cp "${DOTFILES_DIR}/Makefile" "${tmp_dir}/fixture/Makefile"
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

all_steps='uv zsh oh-my-zsh cli-tools fonts node node-activation developer-tools
terminal-colors macos-apps tmux-plugins firstmate agent-apps agent-config'
core_steps='uv zsh oh-my-zsh cli-tools fonts node node-activation developer-tools
terminal-colors tmux-plugins'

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
for target in .zshrc .claude/CLAUDE.md "$ghostty_target" "$vscode_settings_target"; do
    [ -L "${tmp_dir}/all-home/${target}" ] ||
        fail "install with all groups omitted link: $target"
done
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
    for target in .zshrc "$ghostty_target"; do
        [ -L "${home}/${target}" ] || fail "$case_name install omitted ${target}"
    done
    for target in .claude/CLAUDE.md .codex/AGENTS.md "$vscode_settings_target"; do
        [ ! -e "${home}/${target}" ] && [ ! -L "${home}/${target}" ] ||
            fail "$case_name install created unselected link: $target"
    done
    if [ "$case_name" = core ]; then
        [ ! -e "${home}/.config/ruff" ] && [ ! -L "${home}/.config/ruff" ] ||
            fail "core install created optional dev/lint/ruff link"
    else
        [ -L "${home}/.config/ruff" ] ||
            fail "migrated none install omitted dev/lint/ruff link"
    fi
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
expect_log install '[INFO] Migrated no DOTFILES_GROUPS setting to DOTFILES_SELECTION=dev/lint,dev/hooks,work/identity' \
    "install without a setting did not print the migrated selection"
grep -Fx 'DOTFILES_SELECTION=dev/lint,dev/hooks,work/identity' \
    "${tmp_dir}/none.env" >/dev/null ||
    fail "install without a setting did not write the migrated selection"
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
update) ;;
*) exit 1 ;;
esac
STUB
# Agent adapters log every call. With all groups, plans are fixture rows.
# Otherwise plans come from the real scripts, which must skip by group.
for adapter in sync-agents agent-tools; do
    case "$adapter" in
    sync-agents)
        real="${DOTFILES_DIR}/sync-agents.sh"
        rows='PASS\tsettings:codex\tnone\tCodex settings match\nPASS\thooks\tnone\tHerdr hook is available\n'
        ;;
    agent-tools)
        real="${DOTFILES_DIR}/scripts/agent-tools.sh"
        rows='PASS\ttools\tnone\tCodex is available\n'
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
    "${stub_dir}/agent-tools"

# Run doctor with a group setting, in its own HOME or in another case's HOME.
run_doctor() {
    local case_name="$1" home_case="${2:-$1}"
    HOME="${tmp_dir}/${home_case}-home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE="$case_name" \
        DOTFILES_ENV_FILE="${tmp_dir}/${case_name}.env" \
        DOTFILES_VERBOSE=1 \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${stub_dir}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" status \
        >"${tmp_dir}/doctor.log" 2>&1
}

: >"$calls"
run_doctor core || {
    cat "${tmp_dir}/doctor.log" >&2
    fail "core-only doctor failed with only skipped groups"
}
for category in settings:codex settings:claude \
    settings:pi mcp skills plugins hooks node; do
    grep -E "^\[SKIP\] ${category}: .*group agents is not selected$" \
        "${tmp_dir}/doctor.log" >/dev/null ||
        fail "core-only doctor did not skip $category with its group"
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
reject_log doctor '[FAIL]' "core-only doctor reported a failure"
reject_log doctor '[UPDATE]' "core-only doctor requested an update"
reject_log doctor '[EXPORT]' "core-only doctor requested an export"
grep -F 'network ' "$calls" && fail "core-only doctor used the network"
echo "[INFO] doctor: core only passes with SKIP rows"

: >"$calls"
run_doctor all || true
reject_log doctor 'is not selected' "doctor with all groups skipped a group"
grep -Fx 'agent-tools plan' "$calls" >/dev/null ||
    fail "doctor with all groups skipped agent tools"
for category in hooks node; do
    grep -E "^\[(PASS|UPDATE|FAIL)\] ${category}:" \
        "${tmp_dir}/doctor.log" >/dev/null ||
        fail "doctor with all groups did not check $category"
done
reject_log doctor '] groups:' "doctor with all groups printed a group notice"
echo "[INFO] doctor: all groups plan every group"

# A machine without a setting that has agent and desktop links installed
# gets one notice per group and keeps passing.
: >"$calls"
run_doctor none all || {
    cat "${tmp_dir}/doctor.log" >&2
    fail "doctor failed for installed groups that are not selected"
}
for notice in 'agents is installed but not selected; dotfiles do not update it. Run: make enable path=agents' \
    'desktop is installed but not selected; dotfiles do not update it. Run: make enable path=editors/vscode; make enable path=apps'; do
    grep -Fx "[SKIP] groups: Group ${notice}" "${tmp_dir}/doctor.log" >/dev/null ||
        fail "doctor did not name the installed group: ${notice}"
done
[ "$(grep -c '] groups:' "${tmp_dir}/doctor.log")" -eq 2 ] ||
    fail "doctor printed an unexpected number of group notices"
reject_log doctor '[FAIL]' "an installed unselected group failed doctor"
: >"$calls"
run_doctor none || true
reject_log doctor '] groups:' "doctor named a group that is not installed"
echo "[INFO] doctor: installed unselected groups get one notice each"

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
git init --quiet --initial-branch=master "$checkout"
git -C "$checkout" config user.name "Smoke Test"
git -C "$checkout" config user.email "smoke@example.com"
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
        UPDATE_SCRIPT="${repo_dir}/scripts/update-local.sh" \
        INSTALL_SCRIPT="${repo_dir}/install.sh" \
        STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${stub_dir}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        "$MAKE_BIN" --no-print-directory -C "$repo_dir" "$recipe" \
        >"${tmp_dir}/sync.log" 2>&1
}

: >"$calls"
if run_sync unknown; then fail "sync accepted an unknown path"; fi
expect_log sync '[ERROR] Unknown install tree path "gaming"' \
    "sync did not explain the unknown path"
expect_log sync '[RESULT] FAIL' "sync omitted its failed result"
[ ! -e "${checkout}/upstream" ] || fail "sync pulled before selection validation"
[ ! -s "$calls" ] || fail "sync changed the machine with an unknown path"
echo "[INFO] sync: unknown path fails before fetch"

: >"$calls"
run_sync core || {
    cat "${tmp_dir}/sync.log" >&2
    fail "core-only sync failed with only skipped groups"
}
[ -e "${checkout}/upstream" ] || fail "core-only sync did not pull"
grep -Fx 'core-tools update' "$calls" >/dev/null ||
    fail "core-only sync did not refresh core tools"
if grep -vE '^(core-tools (plan|update)|sync-agents --quiet state-plan|agent-tools plan)$' \
    "$calls"; then
    fail "core-only sync called an unselected adapter"
fi
for phase in 'Node and agent tools' 'Pi packages' skills \
    'plugin versions'; do
    expect_log sync "[SKIP] ${phase}: group agents is not selected" \
        "core-only sync did not skip $phase with its group"
done
expect_log sync '[RESULT] PASS' "core-only sync did not pass"
echo "[INFO] sync: core only refreshes core and passes"

git -C "$publisher" commit --quiet --allow-empty -m "test: next upstream"
git -C "$publisher" push --quiet
: >"$calls"
run_sync all || true
reject_log sync 'is not selected' "sync with all groups skipped a group"
grep -Fx 'agent-tools update' "$calls" >/dev/null ||
    fail "sync with all groups skipped agent tools"
echo "[INFO] sync: all groups refresh every group"

git -C "$publisher" commit --quiet --allow-empty -m "test: last upstream"
git -C "$publisher" push --quiet
write_env "${tmp_dir}/none.env"
: >"$calls"
run_sync none || {
    cat "${tmp_dir}/sync.log" >&2
    fail "sync without a setting failed"
}
expect_log sync '[SKIP] Node and agent tools: group agents is not selected' \
    "sync without a setting did not skip agents"
expect_log sync '[RESULT] PASS' "sync without a setting did not pass"
expect_log sync '[INFO] Migrated no DOTFILES_GROUPS setting to DOTFILES_SELECTION=dev/lint,dev/hooks,work/identity' \
    "sync without a setting did not migrate it"
echo "[INFO] sync: no setting migrates and refreshes core only"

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
        DOTFILES_SKIP_SSH=true \
        "${group_launcher[@]}" \
        "$MAKE_BIN" --no-print-directory -C "${tmp_dir}/fixture" "$@" \
        </dev/null >"${tmp_dir}/group.log" 2>&1
}

# Run a group command with a terminal on stdin that already holds the input.
cat >"${tmp_dir}/tty.py" <<'PY'
import os
import subprocess
import sys

controller, terminal = os.openpty()
os.write(controller, sys.argv[1].encode())
sys.exit(subprocess.call(sys.argv[2:], stdin=terminal))
PY
run_group_tty() {
    local input="$1" status=0
    shift
    group_launcher=("$PYTHON_BIN" "${tmp_dir}/tty.py" "$input")
    run_group_command "$@" || status=$?
    group_launcher=(env)
    return "$status"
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

# Without a path, enable and disable ask for a top-level group on a
# terminal. Without one, or with a wrong answer, they fail. A cancel, or
# nothing to choose, changes nothing and passes without a make error.
write_env "$group_env" 'DOTFILES_SELECTION='
expect_setting() {
    [ "$(group_lines)" = "$1" ] && [ ! -s "$calls" ] ||
        fail "$2 changed the machine"
}
expect_quiet_pass() {
    reject_log group 'make: ***' "$1 printed a make error"
    reject_log group '[ERROR]' "$1 printed an error"
}
: >"$calls"
if run_group_command enable; then fail "make enable without a path passed"; fi
expect_log group 'Usage: make enable path=PATH, where PATH is a group (editors, dev, agents, apps, work) or a path from: make groups' \
    "make enable without a path and terminal did not print the usage"
expect_setting 'DOTFILES_SELECTION=' "make enable without a terminal"
run_group_tty $'\n' enable || fail "a cancelled choice failed"
expect_log group '[INFO] No group chosen; nothing changed' \
    "a cancelled choice did not say that nothing changed"
expect_quiet_pass "a cancelled choice"
expect_setting 'DOTFILES_SELECTION=' "a cancelled choice"
if run_group_tty $'6\n' enable; then fail "make enable accepted 6 of 5 groups"; fi
expect_log group '[ERROR] "6" is not a group number: 1-5' \
    "make enable did not reject a number outside the list"
expect_setting 'DOTFILES_SELECTION=' "a wrong answer"
run_group_tty $'4\n' enable || {
    cat "${tmp_dir}/group.log" >&2
    fail "make enable did not accept a chosen group"
}
expect_log group '    4) apps     Applications' \
    "make enable did not offer the groups that are not fully selected"
[ "$(group_lines)" = 'DOTFILES_SELECTION=apps' ] ||
    fail "make enable did not select the chosen group"
grep -Fx 'step macos-apps' "$calls" >/dev/null ||
    fail "make enable did not install the chosen group"
: >"$calls"
run_group_tty $'1\n' disable || fail "make disable did not accept a chosen group"
expect_log group 'Group number [1, Enter cancels]:' \
    "make disable offered a required or an unselected group"
expect_setting 'DOTFILES_SELECTION=' "make disable"
write_env "$group_env" 'DOTFILES_SELECTION=editors,dev,agents,apps,work'
run_group_command enable || fail "make enable failed with all groups selected"
expect_log group '[INFO] All install groups are already selected' \
    "make enable did not say that all groups are selected"
expect_quiet_pass "make enable with all groups selected"
expect_setting 'DOTFILES_SELECTION=editors,dev,agents,apps,work' "make enable with all groups"
write_env "$group_env" 'DOTFILES_SELECTION='
run_group_command disable || fail "make disable failed with required nodes only"
expect_log group '[INFO] Only required install groups are selected' \
    "make disable did not explain that only required groups are selected"
expect_quiet_pass "make disable with required nodes only"
expect_setting 'DOTFILES_SELECTION=' "make disable with required nodes only"
echo "[INFO] group commands: a missing path is chosen on a terminal"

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

echo "[INFO] Install group smoke test passed (external installers simulated)"
