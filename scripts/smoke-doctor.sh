#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${DOTFILES_DIR}/scripts/host-tools.sh"
public_recipe_command "$DOTFILES_DIR"
STATE_PLAN="${DOTFILES_DIR}/scripts/state-plan.sh"
UV_BIN="$(command -v uv)"
export UV_CACHE_DIR="${UV_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/uv}"
export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-$("$UV_BIN" python dir)}"
unset XDG_CONFIG_HOME
unset CODEX_PLUGIN_LIST_FILE CODEX_MARKETPLACE_LIST_FILE

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

if grep -Eq \
    'agent-plugin-check|claude-settings-check|mcp-config-check' \
    "${DOTFILES_DIR}/.pre-commit-config.yaml"; then
    fail "prek hooks still contain live machine checks"
fi

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
set_smoke_base_path "$tmp_dir"
# The machine group setting must not change fixture results.
use_full_selection "$tmp_dir"

stub_dir="${tmp_dir}/stubs"
mkdir -p "$stub_dir"
export DOCTOR_UV_BIN="$UV_BIN"
export PI_AGENTS_SOURCE="${DOTFILES_DIR}/config/pi/AGENTS.md"
export PI_SETTINGS_TEMPLATE="${DOTFILES_DIR}/config/pi/settings.json"
export SKILLS_CLI="${stub_dir}/skills"

cat >"${stub_dir}/uv" <<'STUB'
#!/bin/bash
if [ -n "${DOCTOR_UV_LOG:-}" ]; then
    printf '%s %s\n' "${1:-}" "${2:-}" >>"$DOCTOR_UV_LOG"
fi
exec "$DOCTOR_UV_BIN" "$@"
STUB

cat >"${stub_dir}/sync-agents" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$DOCTOR_CHECK_LOG"
[ "$*" = '--quiet state-plan' ] || exit 1
if [ "${PLAN_SCENARIO:-normal}" = planner-fail ]; then
    printf '%s\n' '+ "PASSWORD": "private-doctor-sentinel"'
    for ((i=0; i<100; i++)); do echo "[ERROR] Test diagnostic $i"; done
    exit 1
fi
case "${PLAN_SCENARIO:-normal}" in
normal) printf 'PASS\tsettings:codex\tnone\tCodex settings match\n' ;;
update) printf 'UPDATE\tsettings:codex\tupdate\tCodex settings need repository state\n' ;;
export) printf 'EXPORT\tsettings:codex\texport\tCodex settings have portable changes\n' ;;
fail) printf 'FAIL\tsettings:codex\tupdate\tCodex settings are invalid\n' ;;
esac
printf 'PASS\tsettings:claude\tnone\tClaude settings match\n'
printf 'PASS\tsettings:pi\tnone\tPi settings match\n'
printf 'PASS\tmcp\tnone\tMCP matches\n'
printf 'PASS\tskills\tnone\tSkills match\n'
printf 'PASS\tplugins\tnone\tPlugins match\n'
STUB

cat >"${stub_dir}/agent-tools" <<'STUB'
#!/bin/bash
[ "$1" = plan ] || exit 1
case "${PLAN_MODE:-normal}" in
contract)
    printf 'PASS\ttools\tnone\thealthy\n'
    printf 'WARN\tdisk\tnone\tlow space\n'
    printf 'UPDATE\tsettings\tupdate\tdrift\n'
    printf 'EXPORT\tskills\texport\tlocal addition\n'
    printf 'FAIL\ttools\tupdate\tmissing\n'
    ;;
invalid) printf 'BROKEN\ttools\tnone\tbad status\n' ;;
invalid-skip) printf 'SKIP\ttools\tupdate\tbad action\n' ;;
invalid-warn) printf 'WARN\tdisk\tupdate\tbad action\n' ;;
skip) printf 'PASS\ttools\tnone\tAgent tool is available\n' ;;
normal)
    if [ "${TOOL_DRIFT:-false}" = false ]; then
        printf 'PASS\ttools\tnone\tTool 1.2.3 is available\n'
    else
        printf 'FAIL\ttools\tupdate\tTool is missing or not runnable\n'
    fi
    ;;
esac
STUB

cat >"${stub_dir}/core-tools" <<'STUB'
#!/bin/bash
[ "$1" = plan ] || exit 1
case "${PLAN_MODE:-normal}" in
contract) printf 'SKIP\ttools\tnone\tsystem tool requires sudo\n' ;;
skip)
    printf 'SKIP\ttools\tnone\txclip requires sudo on linux-arm64\n'
    printf 'SKIP\ttools\tnone\tdemo requires a system package\n'
    ;;
*) printf 'PASS\ttools\tnone\tCore tool is available\n' ;;
esac
STUB

cat >"${stub_dir}/gui-apps" <<'STUB'
#!/bin/bash
[ "$1" = plan ] || exit 1
printf 'PASS\tapps\tnone\tApps match\n'
STUB

cat >"${stub_dir}/node" <<'STUB'
#!/bin/bash
[ "$*" = --version ] || exit 1
printf 'v%s\n' "${NODE_TEST_VERSION:-99.0.0}"
STUB

for command_name in npm curl gh codex; do
    cat >"${stub_dir}/${command_name}" <<'STUB'
#!/bin/bash
printf '%s %s\n' "$(basename "$0")" "$*" >>"$NETWORK_LOG"
exit 99
STUB
    chmod +x "${stub_dir}/${command_name}"
done
chmod +x "${stub_dir}/uv" "${stub_dir}/sync-agents" "${stub_dir}/agent-tools" \
    "${stub_dir}/core-tools" "${stub_dir}/gui-apps" "${stub_dir}/node"

# Build one seeded healthy home template (managed links + real agent installs) once.
base_dir="${tmp_dir}/base"
base_home="${base_dir}/home with spaces"
mkdir -p \
    "${base_home}/.agents/skills" \
    "${base_home}/.claude/skills" \
    "${base_home}/.claude/hooks" \
    "${base_home}/.claude/plugins" \
    "${base_home}/.codex" \
    "${base_home}/.pi/agent" \
    "${base_home}/.local/bin"
cat >"${base_home}/.local/bin/mise" <<'STUB'
#!/bin/bash
[ "$1" = which ] && [ "$2" = node ] || exit 1
printf '%s\n' "$DOCTOR_NODE_BIN"
STUB
chmod +x "${base_home}/.local/bin/mise"
printf '#!/bin/bash\n' >"${base_home}/.claude/hooks/herdr-agent-state.sh"
printf '{"plugins":{}}\n' >"${base_home}/.claude/plugins/installed_plugins.json"
printf '{}\n' >"${base_home}/.claude/plugins/known_marketplaces.json"
cp "${DOTFILES_DIR}/config/claude/settings.json" "${base_dir}/claude-settings.json"
cp "${DOTFILES_DIR}/config/codex/settings.toml" "${base_dir}/codex-settings.toml"
printf '{}\n' >"${base_dir}/mcp.json"
printf '%s\n' \
    '{"plugins":{},"marketplaces":{},"codexPlugins":[],"codexMarketplaces":{}}' \
    >"${base_dir}/plugins.json"
printf '{"skills":{},"dismissed":{}}\n' >"${base_dir}/skills.json"
cp "${base_dir}/skills.json" "${base_home}/.agents/.skill-lock.json"

(
    export HOME="$base_home"
    # shellcheck source=/dev/null
    source "${DOTFILES_DIR}/install.sh"
    update_managed_links >/dev/null
    work_identity_apply_git >/dev/null
    configure_mise_env_profile >/dev/null
)

(
    export HOME="$base_home"
    export PATH="${stub_dir}:${SMOKE_BASE_PATH}"
    export CODEX_CONFIG="${base_home}/.codex/config.toml"
    export CODEX_SETTINGS_TEMPLATE="${base_dir}/codex-settings.toml"
    export CODEX_REMOTE_PLUGIN_CACHE="${base_home}/.codex/plugins/cache/openai-curated-remote"
    export CLAUDE_SETTINGS_FILE="${base_home}/.claude/settings.json"
    export CLAUDE_USER_CONFIG="${base_home}/.claude.json"
    export CLAUDE_TEMPLATE_FILE="${base_dir}/claude-settings.json"
    export CLAUDE_CONFIG_DIR="${base_home}/.claude"
    export PI_CODING_AGENT_DIR="${base_home}/.pi/agent"
    export PI_SETTINGS_FILE="${PI_CODING_AGENT_DIR}/settings.json"
    export PI_SKILLS_DIR="${PI_CODING_AGENT_DIR}/skills"
    export PI_MCP_CONFIG="${base_home}/.agents/mcp.json"
    export MCP_SERVERS="${base_dir}/mcp.json"
    export PLUGIN_MANIFEST="${base_dir}/plugins.json"
    export CLAUDE_MANIFEST="$PLUGIN_MANIFEST"
    export CODEX_PLUGIN_MANIFEST="$PLUGIN_MANIFEST"
    export SKILL_LOCK_REPO="${base_dir}/skills.json"
    export SKILL_LOCK_LIVE="${base_home}/.agents/.skill-lock.json"
    for component in codex pi claude; do
        env -u CODEX_HOME "$DOTFILES_DIR/sync-agents.sh" "${component}-install" \
            >"${base_dir}/seed.log" 2>&1 || {
            cat "${base_dir}/seed.log" >&2
            fail "seed install $component"
        }
    done
    env -u CODEX_HOME "$DOTFILES_DIR/sync-agents.sh" push-mcp \
        >"${base_dir}/seed.log" 2>&1 || {
        cat "${base_dir}/seed.log" >&2
        fail "seed push-mcp"
    }
)

# Per-case initialization helper: clones base_dir and binds all env paths inside cdir.
init_case() {
    cdir="$1"
    smoke_copy_tree "$base_dir" "$cdir"
    home_dir="${cdir}/home with spaces"
    case_stub_dir="${cdir}/stubs"
    smoke_copy_tree "$stub_dir" "$case_stub_dir"
    check_log="${cdir}/checks.log"
    network_log="${cdir}/network.log"
    check_cache="${cdir}/empty-uv-cache"
    mkdir -p "$check_cache"
    : >"$check_log"
    : >"$network_log"
    ln -snf "${home_dir}/.agents/skills" "${home_dir}/.pi/agent/skills"

    export DOCTOR_UV_LOG="${cdir}/uv.log"
    export CODEX_CONFIG="${home_dir}/.codex/config.toml"
    export CODEX_SETTINGS_TEMPLATE="${cdir}/codex-settings.toml"
    export CODEX_REMOTE_PLUGIN_CACHE="${home_dir}/.codex/plugins/cache/openai-curated-remote"
    export CLAUDE_SETTINGS_FILE="${home_dir}/.claude/settings.json"
    export CLAUDE_USER_CONFIG="${home_dir}/.claude.json"
    export CLAUDE_TEMPLATE_FILE="${cdir}/claude-settings.json"
    export CLAUDE_CONFIG_DIR="${home_dir}/.claude"
    export PI_CODING_AGENT_DIR="${home_dir}/.pi/agent"
    export PI_SETTINGS_FILE="${PI_CODING_AGENT_DIR}/settings.json"
    export PI_SKILLS_DIR="${PI_CODING_AGENT_DIR}/skills"
    export PI_MCP_CONFIG="${home_dir}/.agents/mcp.json"
    export MCP_SERVERS="${cdir}/mcp.json"
    export PLUGIN_MANIFEST="${cdir}/plugins.json"
    export CLAUDE_MANIFEST="$PLUGIN_MANIFEST"
    export CODEX_PLUGIN_MANIFEST="$PLUGIN_MANIFEST"
    export SKILL_LOCK_REPO="${cdir}/skills.json"
    export SKILL_LOCK_LIVE="${home_dir}/.agents/.skill-lock.json"
}

repair_managed_links() {
    (
        export HOME="$home_dir"
        # shellcheck source=/dev/null
        source "${DOTFILES_DIR}/install.sh"
        update_managed_links >/dev/null
        work_identity_apply_git >/dev/null
        configure_mise_env_profile >/dev/null
    )
}

run_doctor() {
    HOME="$home_dir" \
        PATH="${case_stub_dir}:${SMOKE_BASE_PATH}" \
        SYNC_AGENTS="${1:-${case_stub_dir}/sync-agents}" \
        AGENT_TOOLS="${case_stub_dir}/agent-tools" \
        CORE_TOOLS="${case_stub_dir}/core-tools" \
        GUI_APPS="${case_stub_dir}/gui-apps" \
        NETWORK_LOG="$network_log" \
        DOCTOR_NODE_BIN="${case_stub_dir}/node" \
        DOCTOR_CHECK_LOG="$check_log" \
        PLAN_SCENARIO="${PLAN_SCENARIO:-normal}" \
        PLAN_MODE="${PLAN_MODE:-normal}" \
        NODE_TEST_VERSION="${NODE_TEST_VERSION:-}" \
        TOOL_DRIFT="${TOOL_DRIFT:-false}" \
        DOTFILES_SKIP_SSH=true \
        env -u CODEX_HOME DOTFILES_DIR="$DOTFILES_DIR" \
        "${PUBLIC_RECIPE[@]}" status \
        >"${cdir}/doctor.log" 2>&1
}

snapshot_state() {
    local output="$1"
    {
        find "$home_dir" -print | LC_ALL=C sort
        find "$home_dir" -type f -exec cksum {} + | LC_ALL=C sort
        git -C "$DOTFILES_DIR" status --short --untracked-files=all
    } >"$output"
}

real_plan() {
    HOME="$home_dir" PATH="${case_stub_dir}:${SMOKE_BASE_PATH}" \
        UV_CACHE_DIR="$check_cache" UV_OFFLINE=1 UV_PYTHON_DOWNLOADS=never \
        NETWORK_LOG="$network_log" \
        env -u CODEX_HOME "$DOTFILES_DIR/sync-agents.sh" --quiet state-plan \
        >"${cdir}/real-plan" 2>"${cdir}/real-plan.err"
}

machine_offline() {
    UV_CACHE_DIR="$check_cache" UV_OFFLINE=1 UV_PYTHON_DOWNLOADS=never \
        run_doctor "$DOTFILES_DIR/sync-agents.sh"
}

case_contract_and_healthy() {
    local cdir home_dir case_stub_dir check_log network_log check_cache
    init_case "${tmp_dir}/case-healthy"

    PLAN_MODE=contract AGENT_TOOLS="${case_stub_dir}/agent-tools" \
        CORE_TOOLS="${case_stub_dir}/core-tools" \
        "$STATE_PLAN" tools >"${cdir}/contract-plan"
    [ "$(wc -l <"${cdir}/contract-plan" | tr -d ' ')" -eq 6 ] ||
        fail "state plan does not support every status"
    if PLAN_MODE=invalid AGENT_TOOLS="${case_stub_dir}/agent-tools" \
        CORE_TOOLS="${case_stub_dir}/core-tools" \
        "$STATE_PLAN" tools >/dev/null 2>&1; then
        fail "state plan accepted an invalid status"
    fi
    if PLAN_MODE=invalid-skip AGENT_TOOLS="${case_stub_dir}/agent-tools" \
        CORE_TOOLS="${case_stub_dir}/core-tools" \
        "$STATE_PLAN" tools >/dev/null 2>&1; then
        fail "state plan accepted an actionable SKIP"
    fi
    if PLAN_MODE=invalid-warn AGENT_TOOLS="${case_stub_dir}/agent-tools" \
        CORE_TOOLS="${case_stub_dir}/core-tools" \
        "$STATE_PLAN" tools >/dev/null 2>&1; then
        fail "state plan accepted an actionable WARN"
    fi

    snapshot_state "${cdir}/before"
    run_doctor || fail "doctor rejected a healthy plan"
    cp "${cdir}/doctor.log" "${cdir}/clean-doctor.log"
    grep -Fxq '[INFO] Live machine matches repository intent' "${cdir}/doctor.log" ||
        fail "doctor did not confirm a healthy machine"
    grep -Fq '[PASS] tools: 2 checks passed' "${cdir}/doctor.log" ||
        fail "doctor did not collapse multi-row PASS tools"
    grep -Fq 'Summary: ' "${cdir}/doctor.log" ||
        fail "doctor omitted the summary line"
    cat >"${cdir}/bash.bashrc" <<'RC'
# Mirrors Ubuntu /etc/bash.bashrc line 7 under set -u, plus a marker for
# runners that start bash without CLI -u.
[ -z "$PS1" ] && printf '%s\n' 'startup-file-sourced' >&2 && return
RC
    (
        unset PS1 SSH_CLIENT SSH_CONNECTION
        export BASH_ENV="${cdir}/bash.bashrc"
        export ENV="${cdir}/bash.bashrc"
        run_doctor
    ) || fail "doctor failed with BASH_ENV reading PS1"
    cmp "${cdir}/clean-doctor.log" "${cdir}/doctor.log" || {
        cat "${cdir}/doctor.log" >&2
        fail "doctor output included bash startup-file noise under BASH_ENV"
    }
    (
        unset PS1 BASH_ENV ENV
        export SHLVL=0
        export SSH_CLIENT='127.0.0.1 12345 22'
        run_doctor
    ) || fail "doctor failed under SSH startup conditions"
    cmp "${cdir}/clean-doctor.log" "${cdir}/doctor.log" || {
        cat "${cdir}/doctor.log" >&2
        fail "doctor output included bash startup-file noise under SSH_CLIENT"
    }
    DOTFILES_VERBOSE=1 run_doctor || fail "verbose doctor rejected a healthy plan"
    grep -Fq '[PASS] tools: Core tool is available' "${cdir}/doctor.log" ||
        fail "verbose doctor did not expand PASS tools"
    snapshot_state "${cdir}/after"
    cmp "${cdir}/before" "${cdir}/after" ||
        fail "doctor changed HOME or checkout"
    [ ! -s "$network_log" ] || fail "doctor attempted network access"
    grep -Fx -- '--quiet state-plan' "$check_log" >/dev/null ||
        fail "doctor skipped the shared state plan"
}

case_links_and_shell() {
    local cdir home_dir case_stub_dir check_log network_log check_cache
    init_case "${tmp_dir}/case-links-shell"

    rm "${home_dir}/.zshrc"
    if run_doctor; then fail "doctor passed with a missing managed link"; fi
    grep -F '[FAIL] links:' "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted the missing managed link"
    grep -F -- '~'"/.zshrc" "${cdir}/doctor.log" >/dev/null ||
        fail "doctor did not name the missing managed link"
    repair_managed_links
    DOTFILES_VERBOSE=1 run_doctor || fail "doctor rejected a repaired managed link"
    [ -L "${home_dir}/.zshrc" ] || fail "sync adapter did not restore .zshrc"

    grep -Fx '[PASS] shell: Login shells find mise tools' \
        "${cdir}/doctor.log" >/dev/null ||
        fail "verbose status did not pass the mise env profile"
    printf 'export LOCAL=1\n' >"${home_dir}/.zprofile"
    run_doctor || fail "doctor failed for a profile without mise env"
    grep -Fx '[UPDATE] shell: Login shells do not find mise tools; ~/.zprofile needs the dotfiles block' \
        "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted the missing mise env block"
    repair_managed_links
    [ "$(head -n 1 "${home_dir}/.zprofile")" = 'export LOCAL=1' ] ||
        fail "repair dropped a local profile line"
    run_doctor || fail "doctor rejected a repaired profile"

    # Legacy and unneeded auto-zsh blocks report UPDATE in status and converge via sync.
    grep -Fx '[PASS] shell:auto-zsh: SSH auto-zsh startup files match repository intent' \
        "${cdir}/doctor.log" >/dev/null ||
        fail "status did not pass clean auto-zsh startup files"
    cat >"${home_dir}/.profile" <<'PROFILE'
# User custom before
export USER_CUSTOM=1
# Auto-start zsh for SSH sessions (dotfiles)
if [ -n "$SSH_CONNECTION" ] && [ -z "$ZSH_VERSION" ] && command -v zsh >/dev/null 2>&1; then
  exec zsh -l
fi
# User custom after
PROFILE
    SHELL=/bin/bash run_doctor || fail "doctor failed for an outdated auto-zsh block"
    grep -Fx '[UPDATE] shell:auto-zsh: Outdated auto-zsh block to update: ~/.profile' \
        "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted the outdated auto-zsh block"
    grep -F "Run: ${SMOKE_RUNNER} sync" "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted sync hint for outdated auto-zsh block"
    (
        export HOME="$home_dir" SHELL=/bin/bash
        # shellcheck source=/dev/null
        source "${DOTFILES_DIR}/install.sh"
        configure_ssh_auto_zsh >/dev/null
    )
    SHELL=/bin/bash run_doctor || fail "doctor rejected a repaired auto-zsh block"
    grep -Fx '[PASS] shell:auto-zsh: SSH auto-zsh startup files match repository intent' \
        "${cdir}/doctor.log" >/dev/null ||
        fail "status did not pass a repaired auto-zsh block"
    grep -Fx 'export USER_CUSTOM=1' "${home_dir}/.profile" >/dev/null ||
        fail "auto-zsh repair dropped user content"
    SHELL=/bin/zsh run_doctor || fail "doctor failed for an unneeded auto-zsh block under zsh"
    grep -Fx '[UPDATE] shell:auto-zsh: Unneeded auto-zsh block to remove: ~/.profile' \
        "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted the unneeded auto-zsh block under zsh"
    (
        export HOME="$home_dir" SHELL=/bin/zsh
        # shellcheck source=/dev/null
        source "${DOTFILES_DIR}/install.sh"
        configure_ssh_auto_zsh >/dev/null
    )
    SHELL=/bin/zsh run_doctor || fail "doctor rejected removed auto-zsh block under zsh"
    grep -Fx '[PASS] shell:auto-zsh: SSH auto-zsh startup files match repository intent' \
        "${cdir}/doctor.log" >/dev/null ||
        fail "status did not pass after removing auto-zsh block under zsh"
    grep -Fx 'export USER_CUSTOM=1' "${home_dir}/.profile" >/dev/null ||
        fail "auto-zsh removal dropped user content"
    if grep -Fq 'exec zsh -l' "${home_dir}/.profile"; then
        fail "auto-zsh removal left exec zsh in ~/.profile"
    fi
}

case_stubbed_scenarios() {
    local cdir home_dir case_stub_dir check_log network_log check_cache
    init_case "${tmp_dir}/case-stubbed"

    PLAN_SCENARIO=update run_doctor || fail "doctor rejected UPDATE"
    grep -F '[UPDATE] settings:codex:' "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted UPDATE"
    grep -F "Run: ${SMOKE_RUNNER} sync" "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted update action"
    grep -Fxq '[INFO] Live machine differs from repository intent' "${cdir}/doctor.log" ||
        fail "doctor did not report an unaligned machine for UPDATE"

    PLAN_SCENARIO="export" run_doctor || fail "doctor rejected EXPORT"
    grep -F '[EXPORT] settings:codex:' "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted EXPORT"
    grep -F "Run: ${SMOKE_RUNNER} export" "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted export action"
    grep -Fxq '[INFO] Live machine differs from repository intent' "${cdir}/doctor.log" ||
        fail "doctor did not report an unaligned machine for EXPORT"

    PLAN_MODE=skip run_doctor || fail "doctor rejected SKIP-only tool rows"
    local reason
    for reason in \
        'xclip requires sudo on linux-arm64' \
        'demo requires a system package'; do
        grep -F "[SKIP] tools: ${reason}" "${cdir}/doctor.log" >/dev/null ||
            fail "doctor omitted SKIP reason: $reason"
    done

    # Low local disk space emits WARN without network access and keeps exit 0.
    cat >"${cdir}/fake-df" <<'STUB'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake-rpi 29000000 28848448 151552 99%% /mnt/rpi-home\n'
STUB
    chmod +x "${cdir}/fake-df"
    : >"$network_log"
    snapshot_state "${cdir}/disk-before"
    DOTFILES_DF_BIN="${cdir}/fake-df" run_doctor ||
        fail "doctor failed on a low disk space warning"
    grep -F '[WARN] disk: Low disk space on /mnt/rpi-home (/dev/fake-rpi): 148 MB available, 2048 MB recommended' \
        "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted low disk space warning details"
    grep -F '1 warn' "${cdir}/doctor.log" >/dev/null ||
        fail "doctor summary omitted warn count"
    snapshot_state "${cdir}/disk-after"
    cmp "${cdir}/disk-before" "${cdir}/disk-after" ||
        fail "low disk space check changed HOME or checkout"
    [ ! -s "$network_log" ] || fail "low disk space check attempted network access"

    if PLAN_SCENARIO=fail run_doctor; then fail "doctor passed with FAIL"; fi
    grep -F '[FAIL] settings:codex:' "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted FAIL"

    if PLAN_SCENARIO=planner-fail run_doctor; then fail "doctor passed when planning failed"; fi
    if grep -F 'private-doctor-sentinel' "${cdir}/doctor.log"; then
        fail "doctor exposed raw configuration values"
    fi
    [ "$(grep -c '^\[ERROR\] Invalid state plan' "${cdir}/doctor.log")" -eq 20 ] ||
        fail "doctor did not bound diagnostics"

    ln -s "${home_dir}/missing" "${home_dir}/.agents/skills/broken-link"
    if run_doctor; then fail "doctor passed with a broken skill link"; fi
    grep -F -- '~'"/.agents/skills/broken-link" "${cdir}/doctor.log" >/dev/null ||
        fail "doctor did not name the broken skill link"
    rm "${home_dir}/.agents/skills/broken-link"
    if TOOL_DRIFT=true run_doctor; then fail "doctor passed with a missing tool"; fi

    if NODE_TEST_VERSION=invalid run_doctor; then fail "doctor passed with invalid Node"; fi
    grep -F '[FAIL] node:' "${cdir}/doctor.log" >/dev/null ||
        fail "doctor omitted Node failure"
}

case_real_offline_and_codex() {
    local cdir home_dir case_stub_dir check_log network_log check_cache
    init_case "${tmp_dir}/case-real-offline"

    local plugin_dir="${home_dir}/.claude/plugins" tool config reads category
    for tool in jq cat cmp; do
        {
            printf '#!/bin/bash\n'
            printf '%s\n' 'if [ -n "${DOCTOR_READ_LOG:-}" ]; then
    for path in "$@"; do
        case "$path" in
        "$HOME"/*) printf "%s\n" "$path" >>"$DOCTOR_READ_LOG" ;;
        esac
    done
fi'
            printf 'exec %q "$@"\n' "$(command -v "$tool")"
        } >"${case_stub_dir}/${tool}"
        chmod +x "${case_stub_dir}/${tool}"
    done

    snapshot_state "${cdir}/real-before"
    local read_log="${cdir}/provider-reads"
    : >"$read_log"
    DOCTOR_READ_LOG="$read_log" DOTFILES_VERBOSE=1 machine_offline || {
        cat "${cdir}/doctor.log"
        fail "offline machine check failed"
    }
    for config in "$CLAUDE_SETTINGS_FILE" "$CLAUDE_USER_CONFIG" \
        "$plugin_dir/installed_plugins.json" "$plugin_dir/known_marketplaces.json" \
        "$PI_SETTINGS_FILE" "$PI_MCP_CONFIG" "$SKILL_LOCK_LIVE"; do
        reads="$(grep -Fxc -- "$config" "$read_log" || true)"
        [ "$reads" = 1 ] || fail "expected one read of ${config#"$home_dir"/}; got $reads"
    done
    grep -E '^\[PASS\] settings:codex:' "${cdir}/doctor.log" ||
        fail "offline machine did not pass matching Codex settings"
    real_plan || fail "real state plan failed"
    for category in settings:codex settings:claude hooks mcp skills plugins; do
        grep -E "^PASS[[:space:]]+${category}[[:space:]]" \
            "${cdir}/real-plan" >/dev/null || fail "real plan omitted PASS: $category"
    done
    snapshot_state "${cdir}/real-after"
    cmp "${cdir}/real-before" "${cdir}/real-after" ||
        fail "real state plan changed HOME or checkout"

    rm "${home_dir}/.claude/hooks/herdr-agent-state.sh"
    if machine_offline; then fail "doctor passed with a missing enabled hook"; fi
    grep -Fq '[FAIL] hooks:' "${cdir}/doctor.log" || fail "doctor omitted hook failure"
    cp "$CLAUDE_SETTINGS_FILE" "${cdir}/claude.hook-before"
    jq '.disableAllHooks = true' "$CLAUDE_SETTINGS_FILE" >"${cdir}/disabled.json"
    mv "${cdir}/disabled.json" "$CLAUDE_SETTINGS_FILE"
    machine_offline || fail "doctor rejected intentionally disabled hooks"
    grep -Fq '[SKIP] hooks: Herdr hook is intentionally inactive' \
        "${cdir}/doctor.log" || fail "doctor omitted inactive hook reason"
    mv "${cdir}/claude.hook-before" "$CLAUDE_SETTINGS_FILE"
    printf '#!/bin/bash\n' >"${home_dir}/.claude/hooks/herdr-agent-state.sh"

    cp "$CODEX_CONFIG" "${cdir}/codex.before"
    printf 'service_tier = "changed"\n' >"$CODEX_CONFIG"
    snapshot_state "${cdir}/real-before"
    machine_offline || { cat "${cdir}/doctor.log"; fail "offline machine rejected Codex drift"; }
    grep -E '^\[UPDATE\] settings:codex:' "${cdir}/doctor.log" ||
        fail "offline machine did not report Codex drift"
    real_plan
    grep -E '^UPDATE[[:space:]]+settings:codex[[:space:]]' "${cdir}/real-plan" >/dev/null ||
        fail "offline sync plan did not report Codex drift"

    # Constrain real uv discovery to a directory with no installed interpreters.
    if UV_MANAGED_PYTHON=1 UV_PYTHON_INSTALL_DIR="${cdir}/no-python" machine_offline; then
        fail "machine passed without a Codex check interpreter"
    fi
    grep -E '^\[FAIL\] settings:codex: .*Python 3\.11' "${cdir}/doctor.log" ||
        fail "machine did not report the missing Codex check interpreter"
    snapshot_state "${cdir}/real-after"
    cmp "${cdir}/real-before" "${cdir}/real-after" ||
        fail "offline Codex checks changed HOME or checkout"
    [ -z "$(ls -A "$check_cache")" ] || fail "offline Codex checks changed the uv cache"
    [ ! -s "$network_log" ] || fail "real state plan attempted network access"
}

case_real_mcp_settings_skills_plugins() {
    local cdir home_dir case_stub_dir check_log network_log check_cache
    init_case "${tmp_dir}/case-real-drift"

    cat >"$MCP_SERVERS" <<'JSON'
{"shared":{"type":"http","url":"https://repo.test/mcp"}}
JSON
    cp "$CODEX_CONFIG" "${cdir}/codex.before-mcp"
    cat >>"$CODEX_CONFIG" <<'TOML'
[mcp_servers.shared]
url = "https://codex-old.test/mcp"
TOML
    cp "$CLAUDE_USER_CONFIG" "${cdir}/claude-user.before-mcp-drift"
    jq '.mcpServers.shared = {
          type: "http", url: "https://claude-old.test/mcp"
        }' "$CLAUDE_USER_CONFIG" >"${cdir}/claude-managed-drift.json"
    mv "${cdir}/claude-managed-drift.json" "$CLAUDE_USER_CONFIG"
    real_plan
    grep -E '^UPDATE[[:space:]]+mcp[[:space:]]' \
        "${cdir}/real-plan" >/dev/null ||
        fail "managed MCP drift is not UPDATE"
    printf '{}\n' >"$MCP_SERVERS"
    cp "${cdir}/codex.before-mcp" "$CODEX_CONFIG"
    mv "${cdir}/claude-user.before-mcp-drift" "$CLAUDE_USER_CONFIG"

    cat >>"$CODEX_CONFIG" <<'TOML'
[mcp_servers.codex-local]
command = "/Users/local/bin/server"
[mcp_servers.disabled]
command = "disabled-server"
enabled = false
TOML
    real_plan
    grep -E '^PASS[[:space:]]+mcp[[:space:]]' \
        "${cdir}/real-plan" >/dev/null ||
        fail "Codex-only local MCP state was not ignored"
    cat >>"$CODEX_CONFIG" <<'TOML'
[mcp_servers.codex-portable]
command = "portable-server"
args = ["--stdio"]
TOML
    real_plan
    grep -E '^EXPORT[[:space:]]+mcp[[:space:]]' \
        "${cdir}/real-plan" >/dev/null ||
        fail "portable Codex-only MCP state is not exportable"
    machine_offline || fail "machine rejected a portable MCP addition"
    grep -Eq '^\[EXPORT\] mcp: .*codex-portable' "${cdir}/doctor.log" ||
        fail "machine did not name the portable MCP addition"
    cp "${cdir}/codex.before-mcp" "$CODEX_CONFIG"

    cp "$CLAUDE_SETTINGS_FILE" "${cdir}/claude-settings.before"
    jq '.model = "changed"' "$CLAUDE_SETTINGS_FILE" >"${cdir}/changed.json"
    mv "${cdir}/changed.json" "$CLAUDE_SETTINGS_FILE"
    real_plan
    grep -E '^UPDATE[[:space:]]+settings:claude[[:space:]].*differs in:.*model' \
        "${cdir}/real-plan" >/dev/null || fail "settings drift did not name changed key"
    mv "${cdir}/claude-settings.before" "$CLAUDE_SETTINGS_FILE"

    mv "$CLAUDE_SETTINGS_FILE" "${cdir}/claude-settings.saved"
    real_plan
    grep -E '^FAIL[[:space:]]+settings:claude[[:space:]]' \
        "${cdir}/real-plan" >/dev/null || fail "missing settings are not FAIL"
    mv "${cdir}/claude-settings.saved" "$CLAUDE_SETTINGS_FILE"

    cp "$PI_MCP_CONFIG" "${cdir}/pi-mcp.before"
    printf '[]\n' >"$PI_MCP_CONFIG"
    if machine_offline; then fail "machine accepted invalid Pi MCP state"; fi
    grep -Fxq '[FAIL] mcp: Pi MCP config is unreadable or invalid' \
        "${cdir}/doctor.log" || fail "machine did not identify invalid Pi MCP state"
    mv "${cdir}/pi-mcp.before" "$PI_MCP_CONFIG"

    cp "$CLAUDE_USER_CONFIG" "${cdir}/claude-user.before-extra"
    jq '.mcpServers.extra = {type: "http", url: "https://extra.test/mcp"}' \
        "$CLAUDE_USER_CONFIG" >"${cdir}/claude-extra.json"
    mv "${cdir}/claude-extra.json" "$CLAUDE_USER_CONFIG"
    real_plan
    grep -E '^EXPORT[[:space:]]+mcp[[:space:]]' \
        "${cdir}/real-plan" >/dev/null || fail "portable MCP addition is not EXPORT"
    mv "${cdir}/claude-user.before-extra" "$CLAUDE_USER_CONFIG"

    mkdir -p "${home_dir}/.agents/skills/local-skill"
    printf '%s\n' '# local' >"${home_dir}/.agents/skills/local-skill/SKILL.md"
    real_plan
    grep -E '^EXPORT[[:space:]]+skills[[:space:]]' \
        "${cdir}/real-plan" >/dev/null || fail "local skill addition is not EXPORT"
    grep -E '^EXPORT[[:space:]]+skills[[:space:]].*local-skill' \
        "${cdir}/real-plan" >/dev/null || fail "plan did not name the local skill"
    ln -s "${home_dir}/missing" "${home_dir}/.agents/skills/dangling-skill"
    real_plan
    grep -E '^FAIL[[:space:]]+skills[[:space:]].*dangling-skill' \
        "${cdir}/real-plan" >/dev/null ||
        fail "stale skill link FAIL was masked by EXPORT or omitted link name"
    rm -rf "${home_dir}/.agents/skills/local-skill" "${home_dir}/.agents/skills/dangling-skill"

    local market="${home_dir}/.codex/.tmp/marketplaces/third/.agents/plugins"
    local cache="${home_dir}/.codex/plugins/cache/third"
    mkdir -p "$market" "$cache/demo/1.0.0" "$cache/disabled/1.0.0"
    printf '%s\n' '{"name":"third","plugins":[{"name":"demo"},{"name":"disabled"}]}' >"$market/marketplace.json"
    cat >>"$CODEX_CONFIG" <<'TOML'
[marketplaces.third]
source_type = "git"
source = "https://github.com/example/plugins"
[plugins."demo@third"]
enabled = true
[plugins."disabled@third"]
enabled = false
TOML
    snapshot_state "${cdir}/plugins-before"
    : >"$DOCTOR_UV_LOG"
    machine_offline || fail "machine rejected an offline plugin addition"
    [ "$(cat "$DOCTOR_UV_LOG")" = 'python find' ] ||
        fail "machine did not build settings, MCP and plugin state in one Codex read"
    snapshot_state "${cdir}/plugins-after"
    cmp "${cdir}/plugins-before" "${cdir}/plugins-after" ||
        fail "plugin plan changed HOME or checkout"
    real_plan
    grep -E '^EXPORT[[:space:]]+plugins[[:space:]]' \
        "${cdir}/real-plan" >/dev/null || fail "portable plugin addition is not EXPORT"
    grep -E '^EXPORT[[:space:]]+plugins[[:space:]].*demo@third' \
        "${cdir}/real-plan" >/dev/null || fail "plan did not name the local plugin"
    if grep -Eq 'https://github.com/example/plugins|disabled@third' "${cdir}/real-plan"; then
        fail "plan exposed a marketplace URL or listed a disabled plugin"
    fi
    [ ! -s "$network_log" ] || fail "machine called a network-capable CLI"

    rm "$market/marketplace.json"
    if machine_offline; then fail "machine accepted a missing marketplace snapshot"; fi
    grep -Eq '^\[FAIL\] plugins: .*marketplace.*third' "${cdir}/doctor.log" ||
        fail "machine did not name the missing marketplace snapshot"

    cp "$SKILL_LOCK_REPO" "${cdir}/skills.before"
    printf 'not JSON\n' >"$SKILL_LOCK_REPO"
    if machine_offline; then fail "machine accepted an incomplete plan"; fi
    grep -Fq '[FAIL] state plan' "${cdir}/doctor.log" ||
        fail "machine omitted the planner failure"
    mv "${cdir}/skills.before" "$SKILL_LOCK_REPO"
}

case_real_sync_and_auto_zsh() {
    local cdir home_dir case_stub_dir check_log network_log check_cache
    init_case "${tmp_dir}/case-real-sync"

    local market="${home_dir}/.codex/.tmp/marketplaces/third/.agents/plugins"
    local cache="${home_dir}/.codex/plugins/cache/third"
    mkdir -p "$market" "$cache/demo/1.0.0" "$cache/disabled/1.0.0"
    printf '%s\n' '{"name":"third","plugins":[{"name":"demo"},{"name":"disabled"}]}' >"$market/marketplace.json"
    cat >>"$CODEX_CONFIG" <<'TOML'
[marketplaces.third]
source_type = "git"
source = "https://github.com/example/plugins"
[plugins."demo@third"]
enabled = true
[plugins."disabled@third"]
enabled = false
TOML

    # Use a real fetch and planner without allowing sync to touch the source checkout.
    # shellcheck disable=SC2046
    unset $(git -C "$DOTFILES_DIR" rev-parse --local-env-vars)
    local upstream="${cdir}/sync-upstream"
    local checkout="${cdir}/sync-checkout"
    git init -q --initial-branch=master "$upstream"
    git -C "$upstream" -c user.name=Smoke -c user.email=smoke@example.test \
        commit -q --allow-empty -m 'Initialize fixture'
    git clone -q "$upstream" "$checkout"

    # The Git fixture only supplies the checkout; the real planner uses this tree.
    local plan="${cdir}/sync-plan"
    printf '#!/bin/bash\nDOTFILES_DIR=%q exec %q "$@"\n' "$DOTFILES_DIR" "$STATE_PLAN" >"$plan"
    chmod +x "$plan"

    rm "${home_dir}/.zshrc"  # Independent repair would write to HOME.
    snapshot_state "${cdir}/sync-before"
    if env -u CODEX_HOME HOME="$home_dir" XDG_STATE_HOME="${cdir}/sync-state" \
        PATH="${case_stub_dir}:${SMOKE_BASE_PATH}" NETWORK_LOG="$network_log" \
        UV_CACHE_DIR="$check_cache" UV_OFFLINE=1 UV_PYTHON_DOWNLOADS=never \
        DOTFILES_DIR="$checkout" STATE_PLAN="$plan" \
        UPDATE_SCRIPT="${DOTFILES_DIR}/scripts/update-local.sh" \
        INSTALL_SCRIPT="${DOTFILES_DIR}/install.sh" \
        SYNC_AGENTS="${DOTFILES_DIR}/sync-agents.sh" \
        AGENT_TOOLS="${case_stub_dir}/agent-tools" CORE_TOOLS="${case_stub_dir}/core-tools" \
        GUI_APPS="${case_stub_dir}/gui-apps" \
        DOCTOR_NODE_BIN="${case_stub_dir}/node" \
        DOTFILES_SKIP_SSH=true \
        "${PUBLIC_RECIPE[@]}" sync \
        >"${cdir}/blocked-sync.log" 2>&1; then
        fail "sync accepted an unexported Codex plugin"
    fi
    if ! grep -Eq '^\[BLOCKED\] plugins: .*demo@third' "${cdir}/blocked-sync.log" ||
        ! grep -Eq '^\[RESULT\] EXPORT( |$)' "${cdir}/blocked-sync.log"; then
        cat "${cdir}/blocked-sync.log" >&2
        fail "sync did not block on the named Codex plugin"
    fi
    grep -Fq '[PLAN] [FAIL] links:' "${cdir}/sync-state/dotfiles/sync.log" ||
        fail "sync fixture did not plan the independent repair"
    grep -Fq "Run: ${SMOKE_RUNNER} export" "${cdir}/blocked-sync.log" ||
        fail "sync omitted the next step"
    if grep -Eq '^\[(APPLY|REFRESH)\]' "${cdir}/blocked-sync.log"; then
        fail "sync attempted a change before export"
    fi
    snapshot_state "${cdir}/sync-after"
    cmp "${cdir}/sync-before" "${cdir}/sync-after" ||
        fail "blocked sync changed HOME or the source checkout"
    [ ! -s "$network_log" ] || fail "blocked sync called a network-capable CLI"

    # Real sync repairs an outdated auto-zsh block under bash and removes it under zsh.
    repair_managed_links
    local zsh_stub_dir="${cdir}/zsh-stub"
    mkdir -p "$zsh_stub_dir"
    printf '#!/bin/sh\nprintf "ZSH_STARTED\\n"\n' >"${zsh_stub_dir}/zsh"
    chmod +x "${zsh_stub_dir}/zsh"
    cat >"${home_dir}/.profile" <<EOF
# User custom before
export PATH="${zsh_stub_dir}:\$PATH"
export USER_BEFORE=kept
# Auto-start zsh for SSH sessions (dotfiles)
if [ -n "\$SSH_CONNECTION" ] && [ -z "\$ZSH_VERSION" ] && command -v zsh >/dev/null 2>&1; then
  exec zsh -l
fi
# User custom after
export USER_AFTER=kept
EOF
    run_auto_zsh_sync() {
        local login_shell="$1"
        env -u CODEX_HOME HOME="$home_dir" SHELL="$login_shell" \
            XDG_STATE_HOME="${cdir}/sync-state" \
            PATH="${case_stub_dir}:${SMOKE_BASE_PATH}" NETWORK_LOG="$network_log" \
            DOTFILES_DIR="$checkout" STATE_PLAN="$plan" \
            UPDATE_SCRIPT="${DOTFILES_DIR}/scripts/update-local.sh" \
            INSTALL_SCRIPT="${DOTFILES_DIR}/install.sh" \
            SYNC_AGENTS="${case_stub_dir}/sync-agents" \
            AGENT_TOOLS="${case_stub_dir}/agent-tools" CORE_TOOLS="${case_stub_dir}/core-tools" \
            GUI_APPS="${case_stub_dir}/gui-apps" \
            DOCTOR_NODE_BIN="${case_stub_dir}/node" \
            DOTFILES_SKIP_SSH=true \
            "${PUBLIC_RECIPE[@]}" sync \
            >"${cdir}/auto-zsh-sync.log" 2>&1
    }
    run_auto_zsh_sync /bin/bash || {
        cat "${cdir}/auto-zsh-sync.log" >&2
        fail "sync failed to repair outdated auto-zsh block"
    }
    grep -Fxq '[APPLY] shell:auto-zsh' "${cdir}/auto-zsh-sync.log" ||
        fail "sync did not apply shell:auto-zsh repair"
    grep -Eq '^\[RESULT\] PASS( |$)' "${cdir}/auto-zsh-sync.log" ||
        fail "sync did not converge after auto-zsh repair"
    local sync_bash_out
    sync_bash_out="$(env -u ZSH_VERSION HOME="$home_dir" SSH_CONNECTION=test \
        bash -lc 'printf "%s:%s:%s\n" ok "${USER_BEFORE:-missing}" "${USER_AFTER:-missing}"' \
        </dev/null 2>"${cdir}/auto-zsh-bash.err")"
    [ "$sync_bash_out" = "ok:kept:kept" ] ||
        fail "bash -lc after sync failed: $sync_bash_out"

    run_auto_zsh_sync /bin/zsh || {
        cat "${cdir}/auto-zsh-sync.log" >&2
        fail "sync failed to remove unneeded auto-zsh block under zsh"
    }
    grep -Fxq '[APPLY] shell:auto-zsh' "${cdir}/auto-zsh-sync.log" ||
        fail "sync did not apply shell:auto-zsh removal"
    grep -Eq '^\[RESULT\] PASS( |$)' "${cdir}/auto-zsh-sync.log" ||
        fail "sync did not converge after auto-zsh removal"
    grep -Fx 'export USER_BEFORE=kept' "${home_dir}/.profile" >/dev/null ||
        fail "sync auto-zsh removal dropped content before block"
    grep -Fx 'export USER_AFTER=kept' "${home_dir}/.profile" >/dev/null ||
        fail "sync auto-zsh removal dropped content after block"
    if grep -Fq 'exec zsh -l' "${home_dir}/.profile"; then
        fail "sync did not remove auto-zsh block under zsh"
    fi
}

smoke_parallel_init "${tmp_dir}/parallel" 6
smoke_parallel_add "contract-and-healthy" case_contract_and_healthy
smoke_parallel_add "links-and-shell" case_links_and_shell
smoke_parallel_add "stubbed-scenarios" case_stubbed_scenarios
smoke_parallel_add "real-offline-and-codex" case_real_offline_and_codex
smoke_parallel_add "real-mcp-settings-skills-plugins" case_real_mcp_settings_skills_plugins
smoke_parallel_add "real-sync-and-auto-zsh" case_real_sync_and_auto_zsh
smoke_parallel_wait

echo "[INFO] doctor smoke test passed"
