#!/bin/bash
# Drive public Make commands with these selections: no setting (required
# nodes only), required nodes only, all groups, stale DOTFILES_GROUPS beside
# DOTFILES_SELECTION, single-element exclusions, an unknown path, and an
# excluded required node. Install, sync, upgrade, status, and agent plans
# skip by install tree path, and zero legacy group references remain.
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
stub_dir="${tmp_dir}/stubs"
mkdir -p "$stub_dir" "${tmp_dir}/fixture"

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
cat >"${stub_dir}/core-tools" <<'STUB'
#!/bin/bash
printf 'core-tools %s\n' "$*" >>"$CALLS_LOG"
case "$1" in
plan) printf 'PASS\ttools\tnone\tCore tool is available\n' ;;
install | update) ;;
*) exit 1 ;;
esac
STUB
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

write_env() {
    local file="$1"
    shift
    printf '%s\n' 'EMAIL=test@example.com' 'WORK_EMAIL=work@example.com' \
        'EDITOR=vim' "$@" >"$file"
}

case "$(uname -s)" in
Darwin)
    ghostty_target='Library/Application Support/com.mitchellh.ghostty/config.ghostty'
    vscode_settings_target='Library/Application Support/Code/User/settings.json'
    all_steps='uv zsh oh-my-zsh cli-tools fonts node node-activation developer-tools
macos-apps tmux-plugins firstmate agent-apps agent-config'
    core_steps='uv zsh oh-my-zsh cli-tools fonts node node-activation developer-tools
tmux-plugins'
    ;;
*)
    ghostty_target=''
    vscode_settings_target='.config/Code/User/settings.json'
    all_steps='uv zsh oh-my-zsh cli-tools fonts node node-activation developer-tools
terminal-colors macos-apps tmux-plugins firstmate agent-apps agent-config'
    core_steps='uv zsh oh-my-zsh cli-tools fonts node node-activation developer-tools
terminal-colors tmux-plugins'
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

# End-to-end tool selection fixture with real agent-tools.sh.
tool_fixture="${tmp_dir}/tool-fixture"
tool_stubs="${tmp_dir}/tool-stubs"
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
which) printf '%s\n' "$HOME/.local/bin/node" ;;
env) printf 'export PATH="%s:$PATH"\n' "$HOME/.local/bin" ;;
install | upgrade) printf 'mise %s\n' "$*" >>"$TOOL_INSTALL_LOG" ;;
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

tree_python="$(PATH="$SMOKE_BASE_PATH" bash -c 'source "$1"; install_tree_python' \
    _ "${DOTFILES_DIR}/scripts/groups.sh")" ||
    fail "could not find Python 3.11+ for resolve counter"

# Shared base Git remote + checkout + publisher (cloned per parallel sync case).
base_git="${tmp_dir}/base-git"
mkdir -p "$base_git"
git init --bare --quiet --initial-branch=master "${base_git}/remote.git"
smoke_git_fixture_clone "$git_id_template" "${base_git}/checkout"
touch "${base_git}/checkout/base"
git -C "${base_git}/checkout" add base
git -C "${base_git}/checkout" commit --quiet -m "test: initialize fixture"
git -C "${base_git}/checkout" remote add origin "${base_git}/remote.git"
git -C "${base_git}/checkout" push --quiet --set-upstream origin master
git clone --quiet "${base_git}/remote.git" "${base_git}/publisher"
git -C "${base_git}/publisher" config user.name "Smoke Test"
git -C "${base_git}/publisher" config user.email "smoke@example.com"
touch "${base_git}/publisher/upstream"
git -C "${base_git}/publisher" add upstream
git -C "${base_git}/publisher" commit --quiet -m "test: add upstream change"
git -C "${base_git}/publisher" push --quiet

expect_log_file() {
    grep -F -- "$2" "$1" >/dev/null ||
        fail "$3 (missing '$2' in $1)"
}

reject_log_file() {
    if grep -F -- "$2" "$1" >/dev/null; then
        fail "$3 (unexpected '$2' in $1)"
    fi
}

make_resolve_counter() {
    local wrapper="$1" log_path="$2"
    cat >"$wrapper" <<PYWRAP
#!/bin/bash
if [ "\${2:-}" = resolve ]; then
    printf '%s\n' "\$*" >>"${log_path}"
fi
exec "${tree_python}" "\$@"
PYWRAP
    chmod +x "$wrapper"
}

seed_node_home() {
    local home="$1"
    mkdir -p "${home}/.local/bin"
    ln -sf "${tool_stubs}/mise" "${home}/.local/bin/mise"
    printf '#!/bin/sh\necho "v24.0.0"\n' >"${home}/.local/bin/node"
    chmod +x "${home}/.local/bin/node"
}

case_install_and_doctor() {
    local cdir="${tmp_dir}/case-install-doctor"
    local calls="${cdir}/calls.log"
    mkdir -p "$cdir"
    : >"$calls"
    write_env "${cdir}/none.env"
    write_env "${cdir}/core.env" 'DOTFILES_SELECTION='
    write_env "${cdir}/all.env" 'DOTFILES_SELECTION=editors,dev,agents,apps,work'
    write_env "${cdir}/unknown.env" 'DOTFILES_SELECTION="dev, gaming"'
    local case_name name target home entry category label path tool
    for case_name in none core all unknown; do
        mkdir -p "${cdir}/${case_name}-home"
    done

    run_install_in() {
        local cn="$1"
        HOME="${cdir}/${cn}-home" \
            PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
            CALLS_LOG="$calls" GROUPS_CASE="$cn" \
            GROUPS_TEST_REPO="$DOTFILES_DIR" \
            DOTFILES_ENV_FILE="${cdir}/${cn}.env" \
            DOTFILES_SCREEN="${DOTFILES_SCREEN:-yes}" \
            DOTFILES_SKIP_SSH=true \
            "$MAKE_BIN" --no-print-directory -C "${tmp_dir}/fixture" install \
            >"${cdir}/install.log" 2>&1
    }

    # All groups install every step and link.
    run_install_in all || {
        cat "${cdir}/install.log" >&2
        fail "install with all groups failed"
    }
    for name in $all_steps; do
        grep -Fx "step $name" "$calls" >/dev/null ||
            fail "install with all groups skipped step: $name"
    done
    for target in .zshrc .claude/CLAUDE.md "$vscode_settings_target"; do
        [ -L "${cdir}/all-home/${target}" ] ||
            fail "install with all groups omitted link: $target"
    done
    if [ -n "$ghostty_target" ]; then
        [ -L "${cdir}/all-home/${ghostty_target}" ] ||
            fail "install with all groups omitted link: $ghostty_target"
    else
        [ ! -e "${cdir}/all-home/.config/ghostty/config" ] &&
            [ ! -L "${cdir}/all-home/.config/ghostty/config" ] ||
            fail "Linux install unexpectedly created .config/ghostty/config"
    fi
    reject_log_file "${cdir}/install.log" 'not selected' "install with all groups skipped a path"
    echo "[INFO] install: all groups install every element"

    # Required nodes only, and no setting, run required steps (including Node
    # under dev/runtimes/node) and skip unselected paths by install tree path.
    for case_name in core none; do
        : >"$calls"
        run_install_in "$case_name" || {
            cat "${cdir}/install.log" >&2
            fail "$case_name install failed"
        }
        for name in $all_steps; do
            if grep -Fx "step $name" "$calls" >/dev/null; then
                # shellcheck disable=SC2086
                case " $(echo $core_steps) " in
                *" $name "*) ;;
                *) fail "$case_name install ran unselected step: $name" ;;
                esac
            else
                # shellcheck disable=SC2086
                case " $(echo $core_steps) " in
                *" $name "*) fail "$case_name install skipped required step: $name" ;;
                esac
            fi
        done
        home="${cdir}/${case_name}-home"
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
        expect_log_file "${cdir}/install.log" '[SKIP] macOS apps (apps): not selected' \
            "$case_name install did not name the skipped apps path"
        expect_log_file "${cdir}/install.log" '[SKIP] Firstmate setup (agents/firstmate): not selected' \
            "$case_name install did not name the skipped firstmate path"
        expect_log_file "${cdir}/install.log" '[SKIP] agent config (agents): not selected' \
            "$case_name install did not name the skipped agents config path"
        grep -E "^\[INFO\] +skipped \(apps\): macOS apps$" \
            "${cdir}/install.log" >/dev/null ||
            fail "$case_name install summary omitted the skipped path"
        grep -F 'network ' "$calls" && fail "$case_name install used the network"
    done
    expect_log_file "${cdir}/install.log" '[INFO] Non-interactive first install: wrote DOTFILES_SELECTION= (required nodes only)' \
        "non-interactive install without a setting did not log required-only selection"
    grep -Fx 'DOTFILES_SELECTION=' \
        "${cdir}/none.env" >/dev/null ||
        fail "non-interactive install without a setting did not write DOTFILES_SELECTION="
    echo "[INFO] install: required only runs dev/runtimes/node and skips optional paths"

    # Doctor: real planners. Core tools are simulated without mise.
    for case_name in core none all; do
        seed_node_home "${cdir}/${case_name}-home"
    done
    run_doctor_in() {
        local cn="$1" hc="${2:-$1}"
        HOME="${cdir}/${hc}-home" \
            PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
            CALLS_LOG="$calls" GROUPS_CASE="$cn" \
            DOTFILES_ENV_FILE="${cdir}/${cn}.env" \
            DOTFILES_SKIP_SSH=true \
            DOTFILES_VERBOSE=1 \
            CORE_TOOLS="${stub_dir}/core-tools" \
            SYNC_AGENTS="${stub_dir}/sync-agents" \
            AGENT_TOOLS="${stub_dir}/agent-tools" \
            GUI_APPS="${stub_dir}/gui-apps" \
            "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" status \
            >"${cdir}/doctor.log" 2>&1
    }

    local resolve_log="${cdir}/resolve-calls.log"
    make_resolve_counter "${cdir}/python-resolve-counter" "$resolve_log"
    : >"$calls"
    : >"$resolve_log"
    INSTALL_TREE_PYTHON="${cdir}/python-resolve-counter" run_doctor_in core || {
        cat "${cdir}/doctor.log" >&2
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
        expect_log_file "${cdir}/doctor.log" "[SKIP] ${category}: ${label} (${path}): not selected" \
            "core-only doctor did not skip ${category} with its install tree path"
    done
    for entry in 'Pi|agents/harness/pi' 'Cursor CLI|agents/harness/cursor-cli' \
        'Claude Code|agents/harness/claude-code'; do
        IFS='|' read -r tool path <<<"$entry"
        expect_log_file "${cdir}/doctor.log" "[SKIP] tools: ${tool} (${path}): not selected" \
            "core-only doctor did not skip agent tool $tool by path"
    done
    expect_log_file "${cdir}/doctor.log" "[SKIP] links: ${vscode_settings_target} (editors/vscode/settings): not selected" \
        "core-only doctor did not skip the VS Code settings link by path"
    expect_log_file "${cdir}/doctor.log" '[PASS] links:' "core-only doctor did not check core links"
    expect_log_file "${cdir}/doctor.log" '[PASS] node:' "core-only doctor did not check required dev/runtimes/node"
    reject_log_file "${cdir}/doctor.log" 'group agents is not selected' "core-only doctor reported a legacy group skip"
    reject_log_file "${cdir}/doctor.log" '[FAIL]' "core-only doctor reported a failure"
    reject_log_file "${cdir}/doctor.log" '[UPDATE]' "core-only doctor requested an update"
    reject_log_file "${cdir}/doctor.log" '[EXPORT]' "core-only doctor requested an export"
    grep -F 'network ' "$calls" && fail "core-only doctor used the network"
    echo "[INFO] doctor: core only passes with path-based SKIP rows and one resolve"

    : >"$calls"
    run_doctor_in all || true
    reject_log_file "${cdir}/doctor.log" 'not selected' "doctor with all groups skipped a path"
    grep -Fx 'agent-tools plan' "$calls" >/dev/null ||
        fail "doctor with all groups skipped agent tools"
    for category in hooks node; do
        grep -E "^\[(PASS|UPDATE|FAIL)\] ${category}:" \
            "${cdir}/doctor.log" >/dev/null ||
            fail "doctor with all groups did not check $category"
    done
    reject_log_file "${cdir}/doctor.log" '] groups:' "doctor with all groups printed a group notice"
    echo "[INFO] doctor: all groups plan every group"

    # A machine with required-only selection that has optional links installed gets
    # one path notice per unselected installed path and keeps passing.
    : >"$calls"
    run_doctor_in none all || {
        cat "${cdir}/doctor.log" >&2
        fail "doctor failed for installed paths that are not selected"
    }
    for path in editors/vscode/settings editors/vscode/keybindings dev/lint/ruff \
        agents/config/claude agents/config/codex agents/config/pi \
        agents/config/summarize; do
        grep -Fx "[SKIP] groups: ${path}: installed but not selected; dotfiles do not update it. Run: make enable path=${path}" \
            "${cdir}/doctor.log" >/dev/null ||
            fail "doctor did not name the installed path: ${path}"
    done
    [ "$(grep -c '] groups:' "${cdir}/doctor.log")" -eq 7 ] ||
        fail "doctor printed an unexpected number of path notices"
    reject_log_file "${cdir}/doctor.log" '[FAIL]' "an installed unselected path failed doctor"
    : >"$calls"
    run_doctor_in none || true
    reject_log_file "${cdir}/doctor.log" '] groups:' "doctor named a path that is not installed"
    echo "[INFO] doctor: installed unselected paths get one notice each"

    : >"$calls"
    if run_doctor_in unknown; then fail "doctor accepted an unknown path"; fi
    expect_log_file "${cdir}/doctor.log" '[ERROR] Unknown install tree path "gaming"' \
        "doctor did not explain the unknown path"
    [ ! -s "$calls" ] || fail "doctor planned with an unknown path"
    echo "[INFO] doctor: unknown path fails clearly"
}

case_tool_install_and_invalids() {
    local cdir="${tmp_dir}/case-tool-invalid"
    local calls="${cdir}/calls.log"
    local tool_log="${cdir}/tool-install.log"
    mkdir -p "$cdir"
    : >"$calls"

    run_tool_install() {
        local case_name="$1" selection="$2"
        local home="${cdir}/tool-${case_name}-home"
        mkdir -p "${home}/.local/bin"
        ln -sf "${tool_stubs}/mise" "${home}/.local/bin/mise"
        printf '#!/bin/sh\necho "v24.0.0"\n' >"${home}/.local/bin/node"
        printf '#!/bin/sh\necho "codex 1.0.0"\n' >"${home}/.local/bin/codex"
        chmod +x "${home}/.local/bin/node" "${home}/.local/bin/codex"
        write_env "${cdir}/tool-${case_name}.env" "DOTFILES_SELECTION=${selection}"
        : >"$calls"
        : >"$tool_log"
        HOME="$home" \
            PATH="${tool_stubs}:${SMOKE_BASE_PATH}" \
            CALLS_LOG="$calls" TOOL_INSTALL_LOG="$tool_log" \
            REAL_UV_BIN="$REAL_UV_BIN" \
            GROUPS_TEST_REPO="$DOTFILES_DIR" \
            DOTFILES_ENV_FILE="${cdir}/tool-${case_name}.env" \
            DOTFILES_SKIP_SSH=true \
            "$MAKE_BIN" --no-print-directory -C "$tool_fixture" install \
            >"${cdir}/tool-${case_name}.log" 2>&1
    }

    # test_install_skips_single_excluded_tool_with_path
    run_tool_install no-gnhf 'agents,-agents/tools/gnhf' || {
        cat "${cdir}/tool-no-gnhf.log" >&2
        fail "install with agents,-agents/tools/gnhf failed"
    }
    expect_log_file "${cdir}/tool-no-gnhf.log" '[SKIP] gnhf (agents/tools/gnhf): not selected' \
        "install did not report excluded agents/tools/gnhf with path and reason"
    [ -f "${cdir}/tool-no-gnhf-home/.config/mise/conf.d/20-agent-tools.toml" ] || {
        cat "${cdir}/tool-no-gnhf.log" >&2
        fail "install did not write 20-agent-tools.toml"
    }
    if grep -F 'gnhf' "$tool_log" "${cdir}/tool-no-gnhf-home/.config/mise/conf.d/20-agent-tools.toml"; then
        fail "install provisioned excluded tool gnhf"
    fi
    grep -F 'npm:acpx' "$tool_log" >/dev/null ||
        fail "install skipped sibling tool acpx when only gnhf was excluded"

    # test_install_runs_node_without_agents_selected
    run_tool_install required-only '' || {
        cat "${cdir}/tool-required-only.log" >&2
        fail "install with empty DOTFILES_SELECTION failed"
    }
    grep -Fx 'step node' "$calls" >/dev/null ||
        fail "install with empty DOTFILES_SELECTION skipped dev/runtimes/node"
    expect_log_file "${cdir}/tool-required-only.log" '[SKIP] gnhf (agents/tools/gnhf): not selected' \
        "install with empty selection did not skip agent tools with path"
    if grep -F 'npm:acpx' "$tool_log"; then
        fail "install with empty selection provisioned optional agent tool acpx"
    fi
    echo "[INFO] install: single excluded tool skips by path and Node runs without agents"

    # Invalid selections fail before any machine change.
    write_env "${cdir}/unknown.env" 'DOTFILES_SELECTION="dev, gaming"'
    write_env "${cdir}/required.env" 'DOTFILES_SELECTION=agents,-cli/files/bat'
    run_bad_install() {
        local cn="$1"
        HOME="${cdir}/${cn}-home" \
            PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
            CALLS_LOG="$calls" GROUPS_CASE="$cn" \
            GROUPS_TEST_REPO="$DOTFILES_DIR" \
            DOTFILES_ENV_FILE="${cdir}/${cn}.env" \
            DOTFILES_SCREEN="${DOTFILES_SCREEN:-yes}" \
            DOTFILES_SKIP_SSH=true \
            "$MAKE_BIN" --no-print-directory -C "${tmp_dir}/fixture" install \
            >"${cdir}/${cn}.log" 2>&1
    }
    local case_name
    for case_name in unknown required; do
        mkdir -p "${cdir}/${case_name}-home"
        : >"$calls"
        cp "${cdir}/${case_name}.env" "${cdir}/before.env"
        if run_bad_install "$case_name"; then
            fail "$case_name selection passed install"
        fi
        [ ! -s "$calls" ] || fail "$case_name selection changed the machine"
        [ -z "$(ls -A "${cdir}/${case_name}-home")" ] ||
            fail "$case_name selection changed HOME"
        cmp -s "${cdir}/${case_name}.env" "${cdir}/before.env" ||
            fail "$case_name selection changed the env file"
    done
    expect_log_file "${cdir}/unknown.log" '[ERROR] Unknown install tree path "gaming" in DOTFILES_SELECTION' \
        "unknown path error is unclear"
    expect_log_file "${cdir}/unknown.log" 'Run: make groups' \
        "unknown path error omitted the groups command"
    expect_log_file "${cdir}/required.log" '[ERROR] cli/files/bat is required; it cannot be excluded' \
        "excluded required node error is unclear"
    echo "[INFO] install: invalid selections fail before changes"
}

case_stale_groups_and_no_legacy_refs() {
    local cdir="${tmp_dir}/case-stale-and-legacy"
    local calls="${cdir}/calls.log"
    local repo_dir="$DOTFILES_DIR"
    mkdir -p "$cdir"

    # test_no_legacy_group_setting_or_desktop_group_remains
    "$tree_python" - "$DOTFILES_DIR" <<'PY' || fail "legacy group references remain in runtime files"
import json
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])
tracked = subprocess.check_output(
    ["git", "-C", str(root), "ls-files", "-z"], text=True
).split("\0")

runtime_files = []
for rel in tracked:
    if not rel:
        continue
    if rel.startswith("scripts/smoke-"):
        continue
    if rel in {
        "install.sh",
        "sync-agents.sh",
        "ssh.sh",
        "Makefile",
        "justfile",
        ".env.example",
        "config/install-tree.toml",
        "config/managed-links.tsv",
        "config/linux-apps.json",
    } or rel.startswith(("bootstrap.d/", "scripts/install_tree/")) or (
        rel.startswith("scripts/") and rel.endswith((".sh", ".py"))
    ) or (rel.startswith(".agents/") and rel.endswith(".json")):
        runtime_files.append(rel)

forbidden = (
    "DOTFILES_GROUPS",
    "DOTFILES_GROUP_NAMES",
    "group_selected",
    "old_groups",
    "selection_migrate",
    "GROUP_BRANCHES",
    "OLD_GROUPS",
    "OLD_SETTING",
    "DOTFILES_SELECTED_GROUPS",
)

errors = []
if (root / "scripts/install_tree/legacy.py").exists():
    errors.append("scripts/install_tree/legacy.py still exists")

for rel in sorted(runtime_files):
    text = (root / rel).read_text(encoding="utf-8", errors="replace")
    for token in forbidden:
        if token in text:
            errors.append(f"{rel}: contains legacy symbol {token}")

tools_data = json.loads((root / ".agents/tool-versions.json").read_text(encoding="utf-8"))
for entry in tools_data.get("tools", []):
    if "group" in entry:
        errors.append(f".agents/tool-versions.json: tool {entry.get('name')} still declares legacy group")

if errors:
    sys.stderr.write("\n".join(errors) + "\n")
    sys.exit(1)
PY
    echo "[INFO] static: zero runtime legacy group settings or migration symbols remain"

    # test_sync_ignores_stale_dotfiles_groups_when_selection_is_set
    smoke_copy_tree "$base_git" "${cdir}/git"
    local checkout="${cdir}/git/checkout"
    local publisher="${cdir}/git/publisher"
    git -C "$checkout" remote set-url origin "${cdir}/git/remote.git"
    git -C "$publisher" remote set-url origin "${cdir}/git/remote.git"

    local stale_env="${cdir}/stale.env"
    local stale_only_env="${cdir}/stale-only.env"
    local stale_home="${cdir}/stale-home"
    write_env "$stale_env" 'DOTFILES_SELECTION=' 'DOTFILES_GROUPS=core,agents,desktop'
    write_env "$stale_only_env" 'DOTFILES_GROUPS=core,agents,desktop'
    cp "$stale_env" "${cdir}/stale-before.env"
    cp "$stale_only_env" "${cdir}/stale-only-before.env"
    seed_node_home "$stale_home"
    (
        export HOME="$stale_home" DOTFILES_ENV_FILE="$stale_env"
        export PATH="${stub_dir}:${SMOKE_BASE_PATH}" DOTFILES_SKIP_SSH=true
        # shellcheck source=/dev/null
        source "${DOTFILES_DIR}/install.sh"
        update_managed_links >/dev/null
        configure_mise_env_profile >/dev/null
    )

    run_stale_cmd() {
        local env_file="$1" recipe="$2" log_file="$3" target_dir="$checkout"
        [ "$recipe" != status ] || target_dir="$repo_dir"
        HOME="$stale_home" \
            PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
            CALLS_LOG="$calls" GROUPS_CASE=stale \
            DOTFILES_DIR="$target_dir" \
            DOTFILES_ENV_FILE="$env_file" \
            DOTFILES_SKIP_SSH=true \
            DOTFILES_VERBOSE=1 \
            UPDATE_SCRIPT="${repo_dir}/scripts/update-local.sh" \
            INSTALL_SCRIPT="${repo_dir}/install.sh" \
            STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
            CORE_TOOLS="${stub_dir}/core-tools" \
            SYNC_AGENTS="${stub_dir}/sync-agents" \
            AGENT_TOOLS="${stub_dir}/agent-tools" \
            GUI_APPS="${stub_dir}/gui-apps" \
            "$MAKE_BIN" --no-print-directory -C "$repo_dir" "$recipe" \
            >"$log_file" 2>&1
    }

    : >"$calls"
    run_stale_cmd "$stale_env" status "${cdir}/status.log" || {
        cat "${cdir}/status.log" >&2
        fail "status with DOTFILES_SELECTION= and stale DOTFILES_GROUPS failed"
    }
    expect_log_file "${cdir}/status.log" '[SKIP] mcp: MCP (agents/mcp): not selected' \
        "status did not ignore stale DOTFILES_GROUPS when DOTFILES_SELECTION= is set"
    expect_log_file "${cdir}/status.log" '[SKIP] apps: Applications (apps): not selected' \
        "status did not skip apps under DOTFILES_SELECTION="
    expect_log_file "${cdir}/status.log" "[SKIP] links: ${vscode_settings_target} (editors/vscode/settings): not selected" \
        "status did not skip desktop editor link under DOTFILES_SELECTION="
    reject_log_file "${cdir}/status.log" 'Migrated' "status printed legacy migration output"
    cmp -s "$stale_env" "${cdir}/stale-before.env" || fail "status modified .env"

    : >"$calls"
    run_stale_cmd "$stale_env" sync "${cdir}/sync.log" || {
        cat "${cdir}/sync.log" >&2
        fail "sync with DOTFILES_SELECTION= and stale DOTFILES_GROUPS failed"
    }
    expect_log_file "${cdir}/sync.log" '[RESULT] PASS' "sync with stale DOTFILES_GROUPS did not pass"
    reject_log_file "${cdir}/sync.log" 'Migrated' "sync printed legacy migration output"
    if grep -vE '^(core-tools plan|sync-agents --quiet state-plan|agent-tools plan|gui-apps plan)$' "$calls"; then
        fail "sync ran an unselected adapter from stale DOTFILES_GROUPS"
    fi
    cmp -s "$stale_env" "${cdir}/stale-before.env" || fail "sync modified .env"

    git -C "$publisher" commit --quiet --allow-empty -m "test: stale groups upgrade"
    git -C "$publisher" push --quiet
    : >"$calls"
    run_stale_cmd "$stale_env" upgrade "${cdir}/upgrade.log" || {
        cat "${cdir}/upgrade.log" >&2
        fail "upgrade with DOTFILES_SELECTION= and stale DOTFILES_GROUPS failed"
    }
    expect_log_file "${cdir}/upgrade.log" '[SKIP] Pi packages (agents/config/pi-packages): not selected' \
        "upgrade did not ignore stale DOTFILES_GROUPS"
    expect_log_file "${cdir}/upgrade.log" '[SKIP] apps (apps): not selected' \
        "upgrade did not skip apps with stale DOTFILES_GROUPS"
    expect_log_file "${cdir}/upgrade.log" '[RESULT] PASS' "upgrade with stale DOTFILES_GROUPS did not pass"
    reject_log_file "${cdir}/upgrade.log" 'Migrated' "upgrade printed legacy migration output"
    if grep -vE '^(core-tools (plan|update)|sync-agents --quiet state-plan|agent-tools (plan|update)|gui-apps plan)$' "$calls"; then
        fail "upgrade ran an unselected adapter from stale DOTFILES_GROUPS"
    fi
    cmp -s "$stale_env" "${cdir}/stale-before.env" || fail "upgrade modified .env"

    # Even without DOTFILES_SELECTION, a stale DOTFILES_GROUPS key is ignored.
    : >"$calls"
    run_stale_cmd "$stale_only_env" status "${cdir}/stale-only-status.log" || {
        cat "${cdir}/stale-only-status.log" >&2
        fail "status with only stale DOTFILES_GROUPS failed"
    }
    expect_log_file "${cdir}/stale-only-status.log" '[SKIP] mcp: MCP (agents/mcp): not selected' \
        "status acted on stale DOTFILES_GROUPS without DOTFILES_SELECTION"
    reject_log_file "${cdir}/stale-only-status.log" 'Migrated' \
        "status migrated stale DOTFILES_GROUPS"
    cmp -s "$stale_only_env" "${cdir}/stale-only-before.env" ||
        fail "status rewrote stale-only .env"
    echo "[INFO] status/sync/upgrade: stale DOTFILES_GROUPS is ignored when DOTFILES_SELECTION governs"
}

case_sync_and_invalid_selections() {
    local cdir="${tmp_dir}/case-sync"
    local calls="${cdir}/calls.log"
    local repo_dir="$DOTFILES_DIR"
    mkdir -p "$cdir"
    smoke_copy_tree "$base_git" "${cdir}/git"
    local checkout="${cdir}/git/checkout"
    local publisher="${cdir}/git/publisher"
    git -C "$checkout" remote set-url origin "${cdir}/git/remote.git"
    git -C "$publisher" remote set-url origin "${cdir}/git/remote.git"

    write_env "${cdir}/none.env"
    write_env "${cdir}/core.env" 'DOTFILES_SELECTION='
    write_env "${cdir}/all.env" 'DOTFILES_SELECTION=editors,dev,agents,apps,work'
    write_env "${cdir}/unknown.env" 'DOTFILES_SELECTION="dev, gaming"'
    local cn
    for cn in none core all unknown; do
        seed_node_home "${cdir}/${cn}-home"
        (
            export HOME="${cdir}/${cn}-home" DOTFILES_ENV_FILE="${cdir}/${cn}.env"
            export PATH="${stub_dir}:${SMOKE_BASE_PATH}" DOTFILES_SKIP_SSH=true
            if [ "$cn" = core ] || [ "$cn" = all ] || [ "$cn" = none ]; then
                # shellcheck source=/dev/null
                source "${DOTFILES_DIR}/install.sh"
                if [ "$cn" = none ]; then
                    DOTFILES_ENV_FILE="${cdir}/core.env" update_managed_links >/dev/null
                else
                    update_managed_links >/dev/null
                fi
                configure_mise_env_profile >/dev/null
            fi
        )
    done

    run_sync_in() {
        local case_name="$1" recipe="${2:-upgrade}"
        HOME="${cdir}/${case_name}-home" \
            PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
            CALLS_LOG="$calls" GROUPS_CASE="$case_name" \
            DOTFILES_DIR="$checkout" \
            DOTFILES_ENV_FILE="${cdir}/${case_name}.env" \
            DOTFILES_SKIP_SSH=true \
            UPDATE_SCRIPT="${repo_dir}/scripts/update-local.sh" \
            INSTALL_SCRIPT="${repo_dir}/install.sh" \
            STATE_PLAN="${repo_dir}/scripts/state-plan.sh" \
            CORE_TOOLS="${stub_dir}/core-tools" \
            SYNC_AGENTS="${stub_dir}/sync-agents" \
            AGENT_TOOLS="${stub_dir}/agent-tools" \
            GUI_APPS="${stub_dir}/gui-apps" \
            "$MAKE_BIN" --no-print-directory -C "$repo_dir" "$recipe" \
            >"${cdir}/sync.log" 2>&1
    }

    # test_sync_stops_before_changes_on_invalid_selection
    local invalid_env="${cdir}/nonexistent.env"
    local invalid_home="${cdir}/nonexistent-home"
    write_env "$invalid_env" 'DOTFILES_SELECTION=agents/nonexistent'
    cp "$invalid_env" "${cdir}/nonexistent-before.env"
    mkdir -p "$invalid_home"
    local recipe rc cmd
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
            >"${cdir}/invalid.out" 2>"${cdir}/invalid.err" || rc=$?
        [ "$rc" -ne 0 ] || fail "$recipe accepted invalid selection agents/nonexistent"
        grep -F 'agents/nonexistent' "${cdir}/invalid.err" >/dev/null || {
            cat "${cdir}/invalid.err" >&2
            fail "$recipe did not name agents/nonexistent on stderr"
        }
        [ ! -e "${checkout}/upstream" ] || fail "$recipe fetched before selection validation"
        [ ! -s "$calls" ] || fail "$recipe invoked an adapter on invalid selection"
        [ -z "$(ls -A "$invalid_home")" ] || fail "$recipe wrote to HOME on invalid selection"
        cmp -s "$invalid_env" "${cdir}/nonexistent-before.env" ||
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
            $cmd >"${cdir}/invalid.out" 2>"${cdir}/invalid.err" || rc=$?
        [ "$rc" -eq 1 ] || fail "$cmd exited $rc on invalid selection; expected 1"
        grep -F 'agents/nonexistent' "${cdir}/invalid.err" >/dev/null ||
            fail "$cmd did not name agents/nonexistent on stderr"
        [ ! -e "${checkout}/upstream" ] || fail "$cmd fetched before validation"
        [ -z "$(ls -A "$invalid_home")" ] || fail "$cmd wrote to HOME on invalid selection"
    done
    echo "[INFO] status/sync/upgrade: invalid selection exits 1 with stderr before fetch or write"

    : >"$calls"
    if run_sync_in unknown; then fail "sync accepted an unknown path"; fi
    expect_log_file "${cdir}/sync.log" '[ERROR] Unknown install tree path "gaming"' \
        "sync did not explain the unknown path"
    expect_log_file "${cdir}/sync.log" '[RESULT] FAIL' "sync omitted its failed result"
    [ ! -e "${checkout}/upstream" ] || fail "sync pulled before selection validation"
    [ ! -s "$calls" ] || fail "sync changed the machine with an unknown path"
    echo "[INFO] sync: unknown path fails before fetch"

    local resolve_log="${cdir}/resolve-calls.log"
    make_resolve_counter "${cdir}/python-resolve-counter" "$resolve_log"
    : >"$calls"
    : >"$resolve_log"
    INSTALL_TREE_PYTHON="${cdir}/python-resolve-counter" run_sync_in core || {
        cat "${cdir}/sync.log" >&2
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
    local entry phase path
    for entry in \
        'Pi packages|agents/config/pi-packages' \
        'skills|agents/skills' \
        'plugin membership|agents/plugins' \
        'plugin versions|agents/plugins' \
        'apps|apps'; do
        IFS='|' read -r phase path <<<"$entry"
        expect_log_file "${cdir}/sync.log" "[SKIP] ${phase} (${path}): not selected" \
            "core-only upgrade did not skip $phase with its install tree path"
    done
    reject_log_file "${cdir}/sync.log" 'group agents is not selected' "core-only upgrade reported a legacy group skip"
    expect_log_file "${cdir}/sync.log" '[RESULT] PASS' "core-only upgrade did not pass"
    echo "[INFO] upgrade: core only skips unselected agent paths and passes"

    git -C "$publisher" commit --quiet --allow-empty -m "test: next upstream"
    git -C "$publisher" push --quiet
    : >"$calls"
    run_sync_in all || true
    reject_log_file "${cdir}/sync.log" 'not selected' "upgrade with all groups skipped a path"
    grep -Fx 'agent-tools update' "$calls" >/dev/null ||
        fail "upgrade with all groups skipped agent tools"
    echo "[INFO] upgrade: all groups refresh every group"

    git -C "$publisher" commit --quiet --allow-empty -m "test: last upstream"
    git -C "$publisher" push --quiet
    write_env "${cdir}/none.env"
    cp "${cdir}/none.env" "${cdir}/none-before.env"
    : >"$calls"
    run_sync_in none || {
        cat "${cdir}/sync.log" >&2
        fail "upgrade without a setting failed"
    }
    expect_log_file "${cdir}/sync.log" '[SKIP] Pi packages (agents/config/pi-packages): not selected' \
        "upgrade without a setting did not skip unselected agent paths"
    expect_log_file "${cdir}/sync.log" '[RESULT] PASS' "upgrade without a setting did not pass"
    reject_log_file "${cdir}/sync.log" 'Migrated' \
        "upgrade without a setting printed a legacy migration message"
    cmp -s "${cdir}/none.env" "${cdir}/none-before.env" ||
        fail "upgrade without a setting modified the env file"
    echo "[INFO] upgrade: no setting uses required nodes only and skips unselected paths"
}

case_single_excluded_and_partial_agents() {
    local cdir="${tmp_dir}/case-single"
    local repo_dir="$DOTFILES_DIR"
    local calls="${cdir}/calls.log"
    local single_home="${cdir}/single-excl-home"
    local single_env="${cdir}/single-excl.env"
    local single_stubs="${cdir}/single-stubs"
    local single_tool_log="${cdir}/single-tool.log"
    mkdir -p "${single_home}/.local/bin" "$single_stubs"
    smoke_copy_tree "$base_git" "${cdir}/git"
    local checkout="${cdir}/git/checkout"
    git -C "$checkout" remote set-url origin "${cdir}/git/remote.git"
    write_env "$single_env" 'DOTFILES_SELECTION=agents,-agents/tools/gnhf'
    printf '#!/bin/sh\necho "v24.0.0"\n' >"${single_home}/.local/bin/node"
    printf '#!/bin/sh\necho "codex 1.0.0"\n' >"${single_home}/.local/bin/codex"
    chmod +x "${single_home}/.local/bin/node" "${single_home}/.local/bin/codex"
    cp "${stub_dir}/curl" "${stub_dir}/npm" "${tool_stubs}"/* "$single_stubs"/
    local tool_cmd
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
env) printf 'export PATH="%s:$PATH"\n' "$HOME/.local/bin" ;;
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
    cat >"${single_stubs}/gh" <<'STUB'
#!/bin/bash
if [ "${1:-}" = dash ] && [ "${2:-}" = --version ]; then
    echo "gh-dash 4.26.3"
    exit 0
fi
printf 'gh %s\n' "$*" >>"$TOOL_INSTALL_LOG"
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
    chmod +x "${single_stubs}/brew" "${single_stubs}/mise" "${single_stubs}/gh" \
        "${single_stubs}/sync-agents"
    ln -sf "${single_stubs}/mise" "${single_home}/.local/bin/mise"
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
            >"${cdir}/${log_name}.log" 2>&1
    }

    local resolve_log="${cdir}/resolve-calls.log"
    make_resolve_counter "${cdir}/python-resolve-counter" "$resolve_log"

    : >"$calls"
    : >"$single_tool_log"
    run_single status single-status || {
        cat "${cdir}/single-status.log" >&2
        fail "status with agents,-agents/tools/gnhf failed"
    }
    expect_log_file "${cdir}/single-status.log" '[SKIP] tools: gnhf (agents/tools/gnhf): not selected' \
        "status did not report excluded agents/tools/gnhf with path and reason"
    reject_log_file "${cdir}/single-status.log" '[FAIL]' "status failed on excluded agents/tools/gnhf"
    [ ! -s "$single_tool_log" ] || fail "status attempted tool updates"
    grep -F 'network ' "$calls" && fail "single status used the network"

    : >"$calls"
    : >"$single_tool_log"
    : >"$resolve_log"
    INSTALL_TREE_PYTHON="${cdir}/python-resolve-counter" \
        run_single sync single-sync || {
        cat "${cdir}/single-sync.log" >&2
        fail "sync with agents,-agents/tools/gnhf failed"
    }
    [ "$(wc -l <"$resolve_log" | tr -d ' ')" -eq 1 ] ||
        fail "sync called install-tree.py resolve $(wc -l <"$resolve_log" | tr -d ' ') times; expected 1"
    expect_log_file "${cdir}/single-sync.log" '[SKIP] tools: gnhf (agents/tools/gnhf): not selected' \
        "sync did not report excluded agents/tools/gnhf with path and reason"
    expect_log_file "${cdir}/single-sync.log" '[RESULT] PASS' "sync with excluded gnhf did not pass"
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
        cat "${cdir}/single-sync-install.log" >&2
        fail "sync with missing acpx and excluded gnhf failed"
    }
    expect_log_file "${cdir}/single-sync-install.log" '[SKIP] tools: gnhf (agents/tools/gnhf): not selected' \
        "sync install did not report excluded agents/tools/gnhf"
    expect_log_file "${cdir}/single-sync-install.log" '[RESULT] PASS' "sync install did not pass"
    if grep -F 'gnhf' "$single_tool_log" \
        "${single_home}/.config/mise/conf.d/20-agent-tools.toml"; then
        fail "sync installed or configured excluded tool gnhf"
    fi
    grep -F 'npm:acpx' "$single_tool_log" >/dev/null ||
        fail "sync skipped sibling tool acpx when only gnhf was excluded"
    grep -F 'network ' "$calls" && fail "single sync install used the network"

    # Upgrade also skips excluded gnhf while updating sibling npm tools offline.
    local upgrade_tools_env="${cdir}/upgrade-tools.env"
    write_env "$upgrade_tools_env" \
        'DOTFILES_SELECTION=agents/tools,-agents/tools/gnhf,-agents/tools/treehouse'
    : >"$calls"
    : >"$single_tool_log"
    run_single upgrade single-upgrade "$upgrade_tools_env" || {
        cat "${cdir}/single-upgrade.log" >&2
        fail "upgrade with excluded gnhf failed"
    }
    expect_log_file "${cdir}/single-upgrade.log" '[SKIP] gnhf (agents/tools/gnhf): not selected' \
        "upgrade did not report excluded agents/tools/gnhf with path and reason"
    expect_log_file "${cdir}/single-upgrade.log" '[RESULT] PASS' "upgrade with excluded gnhf did not pass"
    if grep -F 'gnhf' "$single_tool_log" \
        "${single_home}/.config/mise/conf.d/20-agent-tools.toml"; then
        fail "upgrade updated excluded tool gnhf"
    fi
    grep -F 'npm:acpx' "$single_tool_log" >/dev/null ||
        fail "upgrade skipped sibling tool acpx when only gnhf was excluded"
    grep -F 'network ' "$calls" && fail "single upgrade used the network"
    echo "[INFO] status/sync/upgrade: single excluded tool skips by path without updating it"

    # Excluding individual agent categories skips only those categories in plans and upgrade.
    local partial_env="${cdir}/partial-agents.env" entry category label path phase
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
        >"${cdir}/partial-status.log" 2>&1 || true
    for entry in \
        'settings:pi|Pi settings|agents/config/pi-packages' \
        'hooks|Herdr hook|agents/tools/herdr' \
        'skills|Skills|agents/skills' \
        'plugins|Plugins|agents/plugins'; do
        IFS='|' read -r category label path <<<"$entry"
        expect_log_file "${cdir}/partial-status.log" "[SKIP] ${category}: ${label} (${path}): not selected" \
            "partial agent status did not skip ${category} by path"
    done
    reject_log_file "${cdir}/partial-status.log" 'group agents is not selected' \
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
        >"${cdir}/partial-upgrade.log" 2>&1 || true
    for entry in \
        'Pi packages|agents/config/pi-packages' \
        'skills|agents/skills' \
        'plugin membership|agents/plugins' \
        'plugin versions|agents/plugins'; do
        IFS='|' read -r phase path <<<"$entry"
        expect_log_file "${cdir}/partial-upgrade.log" "[SKIP] ${phase} (${path}): not selected" \
            "partial agent upgrade did not skip ${phase} by path"
    done
    if grep -E '^sync-agents (pi-packages-update|skills-update|push-plugins|plugins-update)$' \
        "$calls"; then
        fail "partial agent upgrade ran an excluded sync-agents phase"
    fi
    echo "[INFO] status/upgrade: excluded agent categories skip individually by path"
}

case_cache_and_git_isolation() {
    # Caching and fixture isolation checks (#159):
    # 1. DOTFILES_PYTHON caches native Python >= 3.11 without calling uv.
    # 2. paths_load + repeated path_active/path_state/path_reason execute
    #    install-tree.py once, and invalidate when env or facts change.
    # 3. smoke_git_fixture_clone isolates sibling clones from the template.
    local cdir="${tmp_dir}/case-cache"
    mkdir -p "$cdir"
    local cache_test_log="${cdir}/cache-test-calls.log"
    cat >"${cdir}/python-all-counter" <<PYWRAP
#!/bin/bash
printf '%s\n' "\${2:-}" >>"${cache_test_log}"
exec "${tree_python}" "\$@"
PYWRAP
    chmod +x "${cdir}/python-all-counter"
    : >"$cache_test_log"
    local cache_env="${cdir}/cache-test.env"
    write_env "$cache_env" 'DOTFILES_SELECTION=agents'
    (
        export DOTFILES_DIR DOTFILES_ENV_FILE="$cache_env"
        export INSTALL_TREE_PYTHON="${cdir}/python-all-counter"
        export DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false
        unset DOTFILES_SELECTION_CACHE_ENV DOTFILES_SELECTION_CACHE_SIG \
            DOTFILES_SELECTION_CACHE_VALUE \
            DOTFILES_RESOLVED_JSON_FILE DOTFILES_RESOLVED_STATES_FILE \
            DOTFILES_RESOLVED_CACHE_ENV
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
    local iso_a="${cdir}/iso-a"
    local iso_b="${cdir}/iso-b"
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
}

smoke_parallel_init "${tmp_dir}/parallel" 6
smoke_parallel_add "install-and-doctor" case_install_and_doctor
smoke_parallel_add "tool-install-and-invalids" case_tool_install_and_invalids
smoke_parallel_add "stale-groups-and-no-legacy-refs" case_stale_groups_and_no_legacy_refs
smoke_parallel_add "sync-and-invalids" case_sync_and_invalid_selections
smoke_parallel_add "single-excluded-and-partial" case_single_excluded_and_partial_agents
smoke_parallel_add "cache-and-git-isolation" case_cache_and_git_isolation
smoke_parallel_wait

echo "[INFO] Install group smoke test passed (external installers simulated)"
