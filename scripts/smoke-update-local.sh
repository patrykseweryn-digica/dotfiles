#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${DOTFILES_DIR}/scripts/host-tools.sh"
public_recipe_command "$DOTFILES_DIR"
UPDATE_SCRIPT="${DOTFILES_DIR}/scripts/update-local.sh"

# Hook-local Git state must not affect fixture repositories.
# shellcheck disable=SC2046
unset $(git -C "$DOTFILES_DIR" rev-parse --local-env-vars)

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
# The machine group setting must not change fixture results.
use_full_selection "$tmp_dir"

base_dir="${tmp_dir}/base"
base_home="${base_dir}/home"
base_state="${base_home}/.state"
base_remote="${base_dir}/remote.git"
base_sync_repo="${base_dir}/sync-repo"
publisher_repo="${tmp_dir}/publisher"
mkdir -p "$base_state"

git init --bare --quiet --initial-branch=master "$base_remote"
git init --quiet --initial-branch=master "$base_sync_repo"
git -C "$base_sync_repo" config user.name "Smoke Test"
git -C "$base_sync_repo" config user.email "smoke@example.com"
touch "${base_sync_repo}/base"
git -C "$base_sync_repo" add base
git -C "$base_sync_repo" commit --quiet -m "test: initialize fixture"
git -C "$base_sync_repo" remote add origin "$base_remote"
git -C "$base_sync_repo" push --quiet --set-upstream origin master

git clone --quiet "$base_remote" "$publisher_repo"
git -C "$publisher_repo" config user.name "Smoke Test"
git -C "$publisher_repo" config user.email "smoke@example.com"
touch "${publisher_repo}/upstream"
git -C "$publisher_repo" add upstream
git -C "$publisher_repo" commit --quiet -m "test: add upstream change"
git -C "$publisher_repo" push --quiet

cat >"${tmp_dir}/state-plan.sh" <<'STUB'
#!/bin/bash
set -eu
[ "$1" = all ]
state="$HOME/.state"
row() { printf '%s\t%s\t%s\t%s\n' "$@"; }
[ -f "$state/settings" ] &&
    row PASS settings:codex none "Codex settings match" ||
    row UPDATE settings:codex update "Codex settings drift"
row PASS settings:claude none "Claude settings match"
row PASS settings:pi none "Pi settings match"
if [ -f "$state/export" ]; then
    row EXPORT mcp export "MCP has a local addition"
elif [ -f "$state/mcp" ]; then
    row PASS mcp none "MCP matches"
else
    row UPDATE mcp update "MCP drift"
fi
[ -f "$state/links" ] && row PASS links none "Links match" ||
    row FAIL links update "Links missing"
[ -f "$state/hooks" ] && row PASS hooks none "Hooks match" ||
    row UPDATE hooks update "Hooks drift"
[ -f "$state/shell" ] && row PASS shell none "Login shells find mise tools" ||
    row UPDATE shell update "Login shells do not find mise tools"
[ -f "$state/shell-auto-zsh" ] &&
    row PASS shell:auto-zsh none "SSH auto-zsh startup files match repository intent" ||
    row UPDATE shell:auto-zsh update "Outdated auto-zsh block to update: ~/.profile"
if [ -f "$state/export-skills" ]; then
    row EXPORT skills export "Skills have a local addition"
elif [ -f "$state/skills" ]; then
    row PASS skills none "Skills match"
else
    row UPDATE skills update "Skills drift"
fi
if [ -f "$state/unreadable-plugins" ]; then
    row FAIL plugins none "Unreadable or invalid Codex marketplace snapshot: demo"
elif [ -f "$state/export-plugins" ]; then
    row EXPORT plugins export "Plugins have a local addition"
elif [ -f "$state/plugins" ]; then
    row PASS plugins none "Plugins match"
else
    row UPDATE plugins update "Plugins drift"
fi
command -v smoke-npm-tool >/dev/null &&
    row PASS tools none "Tools match" ||
    row FAIL tools update "smoke-npm-tool is missing"
row SKIP system-tools none "xclip requires sudo on linux-arm64"
selected=$(cat "$HOME/.local/share/mise/current-node")
[ "$(node --version)" = "v$selected" ] &&
    row PASS node none "Node matches" ||
    row UPDATE node update "Active Node differs from LTS policy"
row PASS platform none "Platform supported"
STUB

# The caller's shell starts with an older Node, as on a long-lived session.
base_mise_root="${base_home}/.local/share/mise"
base_old_node="${base_mise_root}/installs/node/24.0.0/bin"
mkdir -p "$base_old_node" "${base_home}/.local/bin"
printf '#!/bin/sh\necho v24.0.0\n' >"${base_old_node}/node"
chmod +x "${base_old_node}/node"
# The session node must sit outside the old install, or PATH marks that
# version in use and cleanup keeps it.
base_path_node="${base_dir}/path-node"
mkdir -p "$base_path_node"
cp "${base_old_node}/node" "${base_path_node}/node"
printf '24.0.0\n' >"${base_mise_root}/current-node"
cat >"${base_home}/.local/bin/mise" <<'STUB'
#!/bin/bash
set -eu
if [ "${1:-}" = --cd ]; then
    shift 2
fi
root="$HOME/.local/share/mise"
version=$(cat "$root/current-node")
case "$1" in
which) printf '%s/installs/node/%s/bin/node\n' "$root" "$version" ;;
env)
    [ "$2" = -s ] && [ "$3" = bash ]
    printf 'export PATH="%s/installs/node/%s/bin:$PATH"\n' "$root" "$version"
    ;;
ls)
    printf '{"node":['
    first=true
    for dir in "$root/installs/node"/*; do
        [ -d "$dir" ] || continue
        ver="$(basename "$dir")"
        active=false
        [ "$ver" != "$version" ] || active=true
        [ "$first" = true ] || printf ','
        first=false
        printf '{"version":"%s","install_path":"%s","installed":true,"active":%s}' \
            "$ver" "$dir" "$active"
    done
    printf ']}\n'
    ;;
uninstall)
    spec="$2"
    ver="${spec#node@}"
    [ "$ver" != "$spec" ]
    rm -rf "$root/installs/node/$ver"
    ;;
*) exit 90 ;;
esac
STUB
chmod +x "${base_home}/.local/bin/mise"

cat >"${tmp_dir}/sync-agents.sh" <<'STUB'
#!/bin/bash
set -eu
printf '%s\n' "$*" >>"$ACTION_LOG"
case "$1" in
settings-install)
    [ "$2" = codex ]
    touch "$HOME/.state/settings"
    echo settings >>"$MUTATION_LOG"
    ;;
push-mcp)
    touch "$HOME/.state/mcp"
    echo mcp >>"$MUTATION_LOG"
    ;;
skills-update | push-skills)
    if [ ! -f "$HOME/.state/skills" ]; then
        touch "$HOME/.state/skills"
        echo skills >>"$MUTATION_LOG"
    fi
    ;;
push-plugins)
    if [ "${HANG_PLUGIN_MEMBERSHIP:-false}" = true ]; then
        # shellcheck source=/dev/null
        source "$OPERATION_LIB"
        operation_run "claude plugin smoke@market" "install plugin" install -- \
            bash -c 'echo $$ >"$1/plugin.pid"
                     sleep 300 &
                     echo $! >"$1/plugin-child.pid"
                     echo "Cloning marketplace" >&2
                     wait' hang "$SCENARIO_DIR"
        exit
    fi
    touch "$HOME/.state/plugins"
    echo plugin-membership >>"$MUTATION_LOG"
    ;;
plugins-update)
    :
    ;;
pi-packages-update)
    printf '%s\n' pi-packages-update >>"$ACTION_LOG"
    ;;
*) exit 1 ;;
esac
STUB

cat >"${tmp_dir}/install.sh" <<'STUB'
#!/bin/bash
ensure_install_dirs() { mkdir -p "$HOME/.local/bin"; }
update_managed_links() {
    printf '%s\n' links >>"$ACTION_LOG"
    touch "$HOME/.state/links"
    echo links >>"$MUTATION_LOG"
}
configure_herdr_hook() {
    printf '%s\n' hooks >>"$ACTION_LOG"
    touch "$HOME/.state/hooks"
    echo hooks >>"$MUTATION_LOG"
}
configure_mise_env_profile() {
    printf '%s\n' shell >>"$ACTION_LOG"
    touch "$HOME/.state/shell"
    echo shell >>"$MUTATION_LOG"
}
configure_ssh_auto_zsh() {
    printf '%s\n' shell:auto-zsh >>"$ACTION_LOG"
    touch "$HOME/.state/shell-auto-zsh"
    echo shell:auto-zsh >>"$MUTATION_LOG"
}
STUB
printf 'source %q\n' "${DOTFILES_DIR}/bootstrap.d/07-node.sh" \
    >>"${tmp_dir}/install.sh"
cat >"${tmp_dir}/core-tools.sh" <<'STUB'
#!/bin/bash
set -eu
printf 'core-tools %s\n' "$*" >>"$ACTION_LOG"
# Record whether sync decides sudo or leaves the detection to core tools.
printf 'core-tools sudo=%s\n' "${CORE_TOOLS_HAS_SUDO-detect}" >>"$ACTION_LOG"
case "$1" in install | update) ;; *) exit 1 ;; esac
if [ ! -f "$HOME/.state/core-tools" ]; then
    touch "$HOME/.state/core-tools"
    echo core-tools >>"$MUTATION_LOG"
fi
STUB
# The tool refresh installs a newer Node and an npm CLI in a child process.
cat >"${tmp_dir}/agent-tools.sh" <<'STUB'
#!/bin/bash
set -eu
printf 'agent-tools %s\n' "$*" >>"$ACTION_LOG"
case "$1" in install | update) ;; *) exit 1 ;; esac
[ "${FAIL_AGENT_UPDATE:-false}" = false ] || exit 1
if [ ! -f "$HOME/.state/agent-tools" ]; then
    node_bin="$HOME/.local/share/mise/installs/node/26.0.0/bin"
    mkdir -p "$node_bin"
    printf '#!/bin/sh\necho v26.0.0\n' >"$node_bin/node"
    printf '#!/bin/sh\n' >"$node_bin/smoke-npm-tool"
    chmod +x "$node_bin/node" "$node_bin/smoke-npm-tool"
    printf '26.0.0\n' >"$HOME/.local/share/mise/current-node"
    touch "$HOME/.state/agent-tools"
    echo agent-tools >>"$MUTATION_LOG"
fi
STUB
cat >"${tmp_dir}/gui-apps.sh" <<'STUB'
#!/bin/bash
set -eu
printf 'gui-apps %s\n' "$*" >>"$ACTION_LOG"
case "$1" in install | update) ;; *) exit 1 ;; esac
STUB
chmod +x "${tmp_dir}/state-plan.sh" "${tmp_dir}/sync-agents.sh" \
    "${tmp_dir}/agent-tools.sh" "${tmp_dir}/core-tools.sh" "${tmp_dir}/gui-apps.sh"

export OPERATION_LIB="${DOTFILES_DIR}/scripts/operation.sh"

assert_stopped() {
    local pid_file="$1" pid
    [ -s "$pid_file" ] || fail "fixture did not record $pid_file"
    pid="$(cat "$pid_file")"
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.2
    done
    kill -9 "$pid" 2>/dev/null || true
    fail "process $pid survived the time limit"
}

expect_log_in() {
    grep -F -- "$2" "$1" >/dev/null || fail "$3"
}

expect_clean_nontty() {
    local file="$1" label="$2"
    if grep -q $'\r' "$file" || grep -q $'\033' "$file"; then
        fail "$label non-TTY output contained CR or ANSI control sequences"
    fi
}

run_case_recipe() {
    local cdir="$1" recipe="$2" fail_agent="${3:-false}"
    local node_path="${4:-${cdir}/path-node}"
    HOME="${cdir}/home" ACTION_LOG="${cdir}/actions.log" MUTATION_LOG="${cdir}/mutations.log" \
        SCENARIO_DIR="$cdir" \
        PATH="${node_path}:$PATH" \
        DOTFILES_DIR="${cdir}/sync-repo" \
        UPDATE_SCRIPT="$UPDATE_SCRIPT" \
        FAIL_AGENT_UPDATE="$fail_agent" \
        STATE_PLAN="${tmp_dir}/state-plan.sh" \
        SYNC_AGENTS="${tmp_dir}/sync-agents.sh" \
        AGENT_TOOLS="${tmp_dir}/agent-tools.sh" \
        CORE_TOOLS="${tmp_dir}/core-tools.sh" \
        GUI_APPS="${tmp_dir}/gui-apps.sh" \
        INSTALL_SCRIPT="${tmp_dir}/install.sh" \
        "${PUBLIC_RECIPE[@]}" "$recipe" \
        >"${cdir}/update.log" 2>&1
}

case_dirty_and_stalled_fetch() {
    local cdir="${tmp_dir}/case-fetch"
    smoke_copy_tree "$base_dir" "$cdir"
    local sync_repo="${cdir}/sync-repo"
    local action_log="${cdir}/actions.log"
    local mutation_log="${cdir}/mutations.log"
    : >"$action_log"
    : >"$mutation_log"

    touch "${sync_repo}/dirty"
    if run_case_recipe "$cdir" sync; then
        fail "sync accepted a dirty checkout"
    fi
    [ ! -e "${sync_repo}/upstream" ] || fail "dirty sync pulled changes"
    [ ! -s "$action_log" ] || fail "dirty sync started the update"
    grep -Eq '^\[RESULT\] FAIL \([0-9]+s\)$' "${cdir}/update.log" >/dev/null ||
        fail "dirty sync omitted its timed result"
    expect_clean_nontty "${cdir}/update.log" "dirty sync"
    rm "${sync_repo}/dirty"

    # A stalled repository fetch stops sync before any environment change.
    local origin_url stall
    origin_url="$(git -C "$sync_repo" remote get-url origin)"
    stall="sh -c echo% \$\$% >${cdir}/fetch.pid;% sleep% 300% &% echo% \$!% >${cdir}/fetch-child.pid;% wait"
    git -C "$sync_repo" remote set-url origin "ext::${stall}"
    if GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.ext.allow \
        GIT_CONFIG_VALUE_0=always DOTFILES_OPERATION_TIMEOUT=1 run_case_recipe "$cdir" sync; then
        fail "sync accepted a stalled repository fetch"
    fi
    git -C "$sync_repo" remote set-url origin "$origin_url"
    assert_stopped "${cdir}/fetch.pid"
    assert_stopped "${cdir}/fetch-child.pid"
    [ ! -e "${sync_repo}/upstream" ] || fail "stalled fetch changed the checkout"
    [ ! -s "$action_log" ] || fail "stalled fetch started the update"
    expect_log_in "${cdir}/update.log" '[ERROR] dotfiles repo: fetch upstream failed' \
        "stalled fetch omitted its element and operation"
    expect_log_in "${cdir}/update.log" 'cause: timed out after 1 s' \
        "stalled fetch omitted its cause"
    grep -Eq '^\[RESULT\] FAIL \([0-9]+s\)$' "${cdir}/update.log" >/dev/null ||
        fail "stalled fetch omitted its timed result"
    expect_clean_nontty "${cdir}/update.log" "stalled fetch"
}

case_stalled_upgrade_plugin() {
    local cdir="${tmp_dir}/case-hang-upgrade"
    smoke_copy_tree "$base_dir" "$cdir"
    local home_dir="${cdir}/home"
    local state_dir="${home_dir}/.state"
    local action_log="${cdir}/actions.log"
    local mutation_log="${cdir}/mutations.log"
    local operation_log="${home_dir}/.local/state/dotfiles/sync.log"
    : >"$action_log"
    : >"$mutation_log"

    # A stalled operation and a failed phase do not stop independent phases in upgrade.
    if HANG_PLUGIN_MEMBERSHIP=true DOTFILES_OPERATION_TIMEOUT=1 \
        run_case_recipe "$cdir" upgrade true; then
        fail "upgrade accepted failed upstream updates"
    fi
    assert_stopped "${cdir}/plugin.pid"
    assert_stopped "${cdir}/plugin-child.pid"
    local marker action
    for marker in settings mcp links hooks shell shell-auto-zsh skills; do
        [ -f "${state_dir}/${marker}" ] ||
            fail "independent category was not applied: $marker"
    done
    for action in 'core-tools update' 'agent-tools update' pi-packages-update \
        skills-update push-plugins; do
        grep -Fx "$action" "$action_log" >/dev/null ||
            fail "independent phase was not attempted: $action"
    done
    # Status check detects sudo in core tools; upgrade must not force "no sudo".
    grep -Fx 'core-tools sudo=detect' "$action_log" >/dev/null ||
        fail "upgrade decided sudo instead of core tools: $(grep -F 'core-tools sudo=' "$action_log")"
    if grep -Fx plugins-update "$action_log" >/dev/null; then
        fail "dependent plugin versions ran after failed membership"
    fi
    expect_log_in "${cdir}/update.log" '[NOT RUN] plugin versions: requires plugin membership, which failed' \
        "dependent phase omitted its reason"
    expect_log_in "${cdir}/update.log" '[ERROR] claude plugin smoke@market: install plugin failed' \
        "stalled operation omitted its element and operation"
    expect_log_in "${cdir}/update.log" 'Cloning marketplace' \
        "stalled operation omitted tool output"
    expect_log_in "${cdir}/update.log" '[PROBLEM] claude plugin smoke@market: install plugin - timed out after 1 s' \
        "summary omitted the stalled operation"
    expect_log_in "${cdir}/update.log" '[PROBLEM] Node and agent tools: refresh - unknown cause (exit 1)' \
        "summary omitted the unknown phase failure"
    expect_log_in "${cdir}/update.log" "[LOG] ${operation_log}" "summary omitted the log"
    grep -Fx '[FAILED] phases: Node and agent tools; plugin membership;' \
        "${cdir}/update.log" >/dev/null ||
        fail "upgrade summary omitted the failed phases"
    grep -Eq '^\[RESULT\] FAIL \([0-9]+s\)$' "${cdir}/update.log" >/dev/null ||
        fail "failed upgrade omitted its timed result"
    expect_clean_nontty "${cdir}/update.log" "stalled upgrade"
    expect_clean_nontty "$operation_log" "stalled upgrade operation log"
    grep -F 'Cloning marketplace' "$operation_log" >/dev/null ||
        fail "operation log omitted tool output"
}

case_export_unreadable_and_converge() {
    local cdir="${tmp_dir}/case-converge"
    smoke_copy_tree "$base_dir" "$cdir"
    local home_dir="${cdir}/home"
    local state_dir="${home_dir}/.state"
    local sync_repo="${cdir}/sync-repo"
    local mise_root="${home_dir}/.local/share/mise"
    local action_log="${cdir}/actions.log"
    local mutation_log="${cdir}/mutations.log"
    : >"$action_log"
    : >"$mutation_log"

    touch "${state_dir}/export" "${state_dir}/export-skills" \
        "${state_dir}/export-plugins"

    # A local addition stops sync before any environment change.
    if run_case_recipe "$cdir" sync; then
        fail "sync accepted an unexported local addition"
    fi
    [ -e "${sync_repo}/upstream" ] || fail "sync did not pull upstream changes"
    [ ! -s "$action_log" ] || fail "EXPORT sync started changes"
    [ ! -s "$mutation_log" ] || fail "EXPORT sync changed the environment"
    expect_log_in "${cdir}/update.log" '[BLOCKED] mcp: MCP has a local addition' \
        "EXPORT omitted the MCP addition"
    expect_log_in "${cdir}/update.log" '[BLOCKED] skills: Skills have a local addition' \
        "EXPORT omitted the skill addition"
    expect_log_in "${cdir}/update.log" "Run: ${SMOKE_RUNNER} export" \
        "EXPORT omitted the next step"
    grep -Eq '^\[RESULT\] EXPORT \([0-9]+s\)$' "${cdir}/update.log" >/dev/null ||
        fail "sync omitted its timed export result"
    expect_clean_nontty "${cdir}/update.log" "export block"
    rm "${state_dir}/export" "${state_dir}/export-skills" \
        "${state_dir}/export-plugins"

    touch "${state_dir}/unreadable-plugins"
    if run_case_recipe "$cdir" sync; then fail "sync accepted unreliable plugin state"; fi
    [ ! -s "$action_log" ] || fail "unreadable plugin state started changes"
    [ ! -s "$mutation_log" ] || fail "unreadable plugin state changed the environment"
    expect_log_in "${cdir}/update.log" '[BLOCKED] plugins: Unreadable or invalid Codex marketplace snapshot: demo' \
        "sync did not name the unreadable plugin state"
    expect_log_in "${cdir}/update.log" '[RESULT] FAIL' "sync omitted its failure result"
    expect_clean_nontty "${cdir}/update.log" "unreadable plugin block"
    rm "${state_dir}/unreadable-plugins"

    # Pre-apply mcp once to match the previous upgrade retry check.
    touch "${state_dir}/mcp"
    : >"$action_log"
    : >"$mutation_log"
    probe="${cdir}/opaque-probe"
    mkdir -p "$probe"
    probe_line="$(python3 "${DOTFILES_DIR}/scripts/process-usage.py" --mode proc -- "$probe" 2>/dev/null || true)"
    case "$probe_line" in
    UNKNOWN*) live_opaque=true ;;
    *) live_opaque=false ;;
    esac
    if [ "$live_opaque" = true ]; then
        if DOTFILES_VERBOSE=1 run_case_recipe "$cdir" upgrade; then
            fail "compatible upgrade exited 0 while a same-uid process was unreadable"
        fi
        [ -e "${mise_root}/installs/node/24.0.0" ] ||
            fail "compatible upgrade removed old Node while process evidence was incomplete"
        expect_log_in "${cdir}/update.log" 'unreadable process' \
            "compatible upgrade did not name the unreadable process"
        # Later sync cases need a tree with no old version left to judge.
        rm -rf "${mise_root}/installs/node/24.0.0"
    else
        DOTFILES_VERBOSE=1 run_case_recipe "$cdir" upgrade || fail "compatible upgrade failed"
        [ ! -e "${mise_root}/installs/node/24.0.0" ] ||
            fail "compatible upgrade did not remove unused old Node 24.0.0"
    fi
    [ -x "${mise_root}/installs/node/26.0.0/bin/node" ] ||
        fail "compatible upgrade did not keep active Node 26.0.0"
    [ -f "${state_dir}/mcp" ] || fail "MCP adapter was not applied"
    if grep -Fx 'push-mcp' "$action_log" >/dev/null; then
        fail "compatible upgrade repeated the MCP apply"
    fi
    local action phase category
    if [ "$live_opaque" = false ]; then
        grep -Eq '^\[RESULT\] PASS \([0-9]+s\)$' "${cdir}/update.log" >/dev/null ||
            fail "compatible upgrade omitted its timed result"
        for phase in PLAN FINAL; do
            grep -Fx "[${phase}] [SKIP] system-tools: xclip requires sudo on linux-arm64" \
                "${cdir}/update.log" >/dev/null ||
                fail "verbose upgrade omitted SKIP reason from $phase"
        done
        for category in node tools; do
            grep -F "[FINAL] [PASS] ${category}:" "${cdir}/update.log" >/dev/null ||
                fail "verbose final check missed the refreshed Node: $category"
        done
    fi

    # Fast sync on an already-converged machine does zero upstream refreshes and stays quiet.
    local current_node_bin="${mise_root}/installs/node/26.0.0/bin"
    find "$home_dir" -path "${home_dir}/.local/state" -prune -o \
        -type f -exec cksum {} + | sort \
        >"${cdir}/home.before"
    git -C "$sync_repo" diff --no-ext-diff HEAD >"${cdir}/repo.before"
    : >"$action_log"
    : >"$mutation_log"
    run_case_recipe "$cdir" sync false "$current_node_bin" || fail "converged fast sync failed"
    [ ! -s "$mutation_log" ] || fail "converged fast sync repeated mutations"
    [ ! -s "$action_log" ] || fail "converged fast sync ran unexpected adapters: $(cat "$action_log")"
    if grep -Fq '[PLAN] [PASS]' "${cdir}/update.log" ||
        grep -Fq '[FINAL] [PASS]' "${cdir}/update.log"; then
        fail "default sync printed verbose PASS rows"
    fi
    grep -Eq '^\[RESULT\] PASS - no changes \([0-9]+s\)$' "${cdir}/update.log" >/dev/null ||
        fail "converged fast sync omitted its single no-change timed result"
    expect_clean_nontty "${cdir}/update.log" "converged fast sync"

    # Fast sync with drifted settings or auto-zsh applies only those categories and skips upstream refresh.
    rm "${state_dir}/settings" "${state_dir}/shell-auto-zsh"
    : >"$action_log"
    : >"$mutation_log"
    run_case_recipe "$cdir" sync false "$current_node_bin" || fail "partial fast sync failed"
    grep -Fx 'settings-install codex' "$action_log" >/dev/null ||
        fail "partial fast sync did not apply drifted settings"
    grep -Fx 'shell:auto-zsh' "$action_log" >/dev/null ||
        fail "partial fast sync did not apply drifted auto-zsh"
    if grep -E '^(core-tools|agent-tools|pi-packages-update|skills-update|plugins-update)' "$action_log" >/dev/null; then
        fail "partial fast sync ran unexpected upstream refresh: $(cat "$action_log")"
    fi
    expect_log_in "${cdir}/update.log" 'config: settings:codex, shell:auto-zsh' \
        "partial fast sync omitted grouped changed config items"
    grep -Eq '^\[RESULT\] PASS \([0-9]+s\)$' "${cdir}/update.log" >/dev/null ||
        fail "partial fast sync omitted its timed result"
    expect_clean_nontty "${cdir}/update.log" "partial fast sync"

    # Idempotent upgrade still queries upstream without changing converged files.
    : >"$action_log"
    : >"$mutation_log"
    run_case_recipe "$cdir" upgrade false "$current_node_bin" || fail "idempotent upgrade failed"
    [ ! -s "$mutation_log" ] || fail "second upgrade repeated mutations"
    for action in 'core-tools update' 'agent-tools update' pi-packages-update skills-update \
        plugins-update; do
        grep -Fx "$action" "$action_log" >/dev/null ||
            fail "second upgrade omitted upstream query: $action"
    done
    if grep -Fx push-plugins "$action_log" >/dev/null; then
        fail "second upgrade repeated plugin membership install"
    fi
    find "$home_dir" -path "${home_dir}/.local/state" -prune -o \
        -type f -exec cksum {} + | sort \
        >"${cdir}/home.after"
    git -C "$sync_repo" diff --no-ext-diff HEAD >"${cdir}/repo.after"
    cmp "${cdir}/home.before" "${cdir}/home.after" ||
        fail "second upgrade changed HOME"
    cmp "${cdir}/repo.before" "${cdir}/repo.after" ||
        fail "second upgrade changed checkout"
    grep -Eq '^\[RESULT\] PASS - no changes \([0-9]+s\)$' "${cdir}/update.log" >/dev/null ||
        fail "idempotent upgrade omitted its no-change timed result"
    expect_clean_nontty "${cdir}/update.log" "idempotent upgrade"
}

case_report_tty_and_nontty() {
    local cdir="${tmp_dir}/case-report"
    smoke_copy_tree "$base_dir" "$cdir"
    local home_dir="${cdir}/home"
    local state_dir="${home_dir}/.state"
    local sync_repo="${cdir}/sync-repo"
    local mise_root="${home_dir}/.local/share/mise"
    local operation_log="${home_dir}/.local/state/dotfiles/sync.log"
    local action_log="${cdir}/actions.log"
    local mutation_log="${cdir}/mutations.log"
    : >"$action_log"
    : >"$mutation_log"

    # Converge fixture repo & state first for clean no-op / change / error checks.
    git -C "$sync_repo" pull --ff-only --quiet
    local node_bin="${mise_root}/installs/node/26.0.0/bin"
    mkdir -p "$node_bin"
    printf '#!/bin/sh\necho v26.0.0\n' >"$node_bin/node"
    printf '#!/bin/sh\n' >"$node_bin/smoke-npm-tool"
    chmod +x "$node_bin/node" "$node_bin/smoke-npm-tool"
    printf '26.0.0\n' >"${mise_root}/current-node"
    rm -rf "${mise_root}/installs/node/24.0.0"
    touch "${state_dir}/settings" "${state_dir}/mcp" "${state_dir}/links" \
        "${state_dir}/hooks" "${state_dir}/shell" "${state_dir}/shell-auto-zsh" \
        "${state_dir}/skills" "${state_dir}/plugins"

    # Dedicated state-plan with zero SKIP rows for clean 1-line no-op verification.
    cat >"${cdir}/clean-plan.sh" <<'STUB'
#!/bin/bash
set -eu
state="$HOME/.state"
row() { printf '%s\t%s\t%s\t%s\n' "$@"; }
if [ -f "$state/export-named" ]; then
    row EXPORT plugins export "Codex plugins local additions: demo-local-addition@third"
else
    row PASS plugins none "Plugins match"
fi
[ -f "$state/settings" ] && row PASS settings:codex none "Codex settings match" ||
    row UPDATE settings:codex update "Codex settings drift"
[ -f "$state/shell-auto-zsh" ] && row PASS shell:auto-zsh none "Auto-zsh matches" ||
    row UPDATE shell:auto-zsh update "Auto-zsh drift"
row PASS tools none "Tools match"
row PASS node none "Node matches"
row PASS skills none "Skills match"
row PASS platform none "Platform supported"
STUB
    # Noisy installer stub that emits ANSI spinners, secrets, and optional changes/errors.
    cat >"${cdir}/noisy-agent-tools.sh" <<'STUB'
#!/bin/bash
set -eu
# shellcheck source=/dev/null
source "$OPERATION_LIB"
printf '\033[33m\r⠋ downloading...\r⠙ installing...\r\033[2K\n'
printf 'Authorization: Bearer secret-bearer-987654321\n'
printf 'GH_TOKEN=ghp_abcdef1234567890abcdef12\n'
printf 'installer diagnostic line\n'
if [ "${RECORD_MANY_CHANGES:-false}" = true ]; then
    operation_record_change tools "extremely-long-tool-name-for-80-column-layout-check-alpha-beta-gamma"
    for n in 1 2 3 4 5 6 7 8 9 10; do
        operation_record_change skills "skill-item-${n}"
    done
fi
if [ "${FAIL_UNKNOWN:-false}" = true ]; then
    exit 3
fi
if [ "${FAIL_OP_LONG:-false}" = true ]; then
    operation_run "extremely-long-element-name-for-80-column-error-wrapping-check@marketplace" \
        "fetch metadata" fetch -- bash -c 'echo "Could not resolve host: registry.example.test" >&2; exit 22'
fi
STUB
    chmod +x "${cdir}/clean-plan.sh" "${cdir}/noisy-agent-tools.sh"

    # Run 80-column PTY and non-TTY checks via Python's pty module.
    python3 - "$cdir" "${PUBLIC_RECIPE[*]}" "$UPDATE_SCRIPT" "$node_bin" "$operation_log" \
        "$tmp_dir" "$OPERATION_LIB" "$DOTFILES_DIR" <<'PY'
import fcntl
import os
import pty
import re
import select
import shlex
import struct
import subprocess
import sys
import termios

cdir, recipe_str, update_script, node_bin, op_log, tmp_dir, op_lib, repo_dir = sys.argv[1:9]
recipe_cmd = shlex.split(recipe_str)
home_dir = os.path.join(cdir, "home")
state_dir = os.path.join(home_dir, ".state")
sync_repo = os.path.join(cdir, "sync-repo")

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[@-Z\\_-]")

def base_env(extra=None):
    env = os.environ.copy()
    env.update({
        "HOME": home_dir,
        "ACTION_LOG": os.path.join(cdir, "actions.log"),
        "MUTATION_LOG": os.path.join(cdir, "mutations.log"),
        "SCENARIO_DIR": cdir,
        "PATH": f"{node_bin}:{env.get('PATH', '')}",
        "DOTFILES_DIR": sync_repo,
        "UPDATE_SCRIPT": update_script,
        "STATE_PLAN": os.path.join(cdir, "clean-plan.sh"),
        "SYNC_AGENTS": os.path.join(tmp_dir, "sync-agents.sh"),
        "AGENT_TOOLS": os.path.join(cdir, "noisy-agent-tools.sh"),
        "CORE_TOOLS": os.path.join(tmp_dir, "core-tools.sh"),
        "GUI_APPS": os.path.join(tmp_dir, "gui-apps.sh"),
        "INSTALL_SCRIPT": os.path.join(tmp_dir, "install.sh"),
        "OPERATION_LIB": op_lib,
        "TERM": "xterm-256color",
        "COLUMNS": "80",
    })
    env.pop("NO_COLOR", None)
    env.pop("DOTFILES_VERBOSE", None)
    if extra:
        env.update(extra)
    return env

def run_pty(recipe, extra_env=None, cols=80):
    master_fd, slave_fd = pty.openpty()
    fcntl.ioctl(slave_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, cols, 0, 0))
    env = base_env(extra_env)
    env["COLUMNS"] = str(cols)
    proc = subprocess.Popen(
        recipe_cmd + [recipe],
        stdin=slave_fd,
        stdout=slave_fd,
        stderr=slave_fd,
        env=env,
        cwd=repo_dir,
        close_fds=True,
    )
    os.close(slave_fd)
    chunks = []
    try:
        while True:
            r, _, _ = select.select([master_fd], [], [], 0.2)
            if master_fd in r:
                try:
                    data = os.read(master_fd, 4096)
                except OSError:
                    break
                if not data:
                    break
                chunks.append(data)
            elif proc.poll() is not None:
                break
    finally:
        os.close(master_fd)
    rc = proc.wait()
    raw = b"".join(chunks).decode("utf-8", errors="replace")
    return rc, raw

def render_tty_lines(raw):
    # Normalize PTY CRLF to LF, then simulate CR + EL (\x1b[2K) overwrites per line.
    normalized = raw.replace("\r\n", "\n")
    rendered = []
    for raw_line in normalized.split("\n"):
        # Process CR overwrites and \x1b[2K line clears sequentially.
        cur = ""
        i = 0
        while i < len(raw_line):
            ch = raw_line[i]
            if ch == "\r":
                cur = ""
                i += 1
            elif raw_line.startswith("\x1b[2K", i):
                cur = ""
                i += 4
            elif ch == "\x1b":
                m = ANSI_RE.match(raw_line, i)
                if m:
                    i = m.end()
                else:
                    i += 1
            else:
                cur += ch
                i += 1
        if cur != "":
            rendered.append(cur)
    return rendered

def run_nontty(recipe, extra_env=None):
    env = base_env(extra_env)
    proc = subprocess.run(
        recipe_cmd + [recipe],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env=env,
        cwd=repo_dir,
        text=True,
    )
    return proc.returncode, proc.stdout

def assert_max_cols(lines, cols=80, label="tty"):
    for ln in lines:
        assert len(ln) <= cols, f"{label}: line exceeds {cols} cols ({len(ln)}): {ln!r}"

# 1. No-op sync & upgrade in 80-col TTY: single overwritten phase line, 1 final line with elapsed time, no installer chatter.
for recipe in ("sync", "upgrade"):
    rc, raw = run_pty(recipe)
    assert rc == 0, f"TTY no-op {recipe} failed (rc={rc}): {raw!r}"
    assert "\r\x1b[2K" in raw, f"TTY no-op {recipe} did not overwrite status line: {raw!r}"
    assert "installer diagnostic line" not in raw, f"TTY {recipe} leaked installer chatter: {raw!r}"
    assert "downloading..." not in raw, f"TTY {recipe} leaked installer spinner: {raw!r}"
    lines = render_tty_lines(raw)
    assert len(lines) == 1, f"TTY no-op {recipe} expected 1 final line, got {len(lines)}: {lines!r}"
    assert re.match(r"^\[RESULT\] PASS - no changes \(\d+s\)$", lines[0]), f"Unexpected TTY no-op line: {lines[0]!r}"
    assert_max_cols(lines, 80, f"TTY no-op {recipe}")

# Verify operation log from upgrade has phase durations, cleaned installer diagnostics, and ZERO CR/ANSI/secrets.
log_text = open(op_log, "r", encoding="utf-8").read()
assert "\r" not in log_text, "Operation log contained CR"
assert "\x1b" not in log_text, "Operation log contained ANSI"
assert "phase Node and agent tools (exit 0," in log_text, f"Operation log missing phase duration:\n{log_text}"
assert "installer diagnostic line" in log_text, f"Operation log missing cleaned installer diagnostic:\n{log_text}"
assert "secret-bearer-987654321" not in log_text, "Operation log leaked Authorization secret"
assert "ghp_abcdef1234567890abcdef12" not in log_text, "Operation log leaked GH_TOKEN secret"

# 2. Non-TTY no-op sync & upgrade: ZERO CR, ZERO ANSI, elapsed time, 1 line for sync, phase lines + 1 result line for upgrade.
rc, out = run_nontty("sync")
assert rc == 0, f"non-TTY no-op sync failed: {out!r}"
assert "\r" not in out and "\x1b" not in out, f"non-TTY no-op sync had CR/ANSI: {out!r}"
nontty_lines = [ln for ln in out.splitlines() if ln]
assert len(nontty_lines) == 1, f"non-TTY no-op sync expected 1 line, got {nontty_lines!r}"
assert re.match(r"^\[RESULT\] PASS - no changes \(\d+s\)$", nontty_lines[0]), f"Unexpected non-TTY sync line: {nontty_lines!r}"

rc, out = run_nontty("upgrade")
assert rc == 0, f"non-TTY no-op upgrade failed: {out!r}"
assert "\r" not in out and "\x1b" not in out, f"non-TTY no-op upgrade had CR/ANSI: {out!r}"
nontty_lines = [ln for ln in out.splitlines() if ln]
assert any(ln.startswith("[REFRESH] ") for ln in nontty_lines), f"non-TTY upgrade omitted plain phase lines: {nontty_lines!r}"
assert re.match(r"^\[RESULT\] PASS - no changes \(\d+s\)$", nontty_lines[-1]), f"Unexpected non-TTY upgrade result: {nontty_lines!r}"

# 3. 80-col TTY with grouped changes, long names, color & NO_COLOR.
os.remove(os.path.join(state_dir, "settings"))
os.remove(os.path.join(state_dir, "shell-auto-zsh"))
rc, raw = run_pty("upgrade", {"RECORD_MANY_CHANGES": "true"})
assert rc == 0, f"TTY changes upgrade failed: {raw!r}"
assert "\x1b[1m" in raw or "\x1b[32m" in raw, "TTY with color omitted ANSI styling"
lines = render_tty_lines(raw)
assert_max_cols(lines, 80, "TTY changes")
joined = "\n".join(lines)
assert "[CHANGES]" in joined, f"Missing [CHANGES] header: {joined}"
assert "settings:codex" in joined and "shell:auto-zsh" in joined, f"Missing config changes: {joined}"
assert "extremely-long-tool-name" in joined, f"Missing long tool name: {joined}"
assert "(+2 more; see log)" in joined, f"Missing compact group cap for 10 skills: {joined}"
assert re.search(r"\[RESULT\] PASS \(\d+s\)", joined), f"Missing timed PASS result: {joined}"

# NO_COLOR=1 in TTY must omit SGR colors (still preserves plain labels and 80-col wrapping).
os.remove(os.path.join(state_dir, "settings"))
rc, raw_nc = run_pty("upgrade", {"RECORD_MANY_CHANGES": "true", "NO_COLOR": "1"})
assert rc == 0, f"TTY NO_COLOR upgrade failed: {raw_nc!r}"
assert not re.search(r"\x1b\[[0-9;]*m", raw_nc), f"TTY NO_COLOR emitted SGR color codes: {raw_nc!r}"
lines_nc = render_tty_lines(raw_nc)
assert_max_cols(lines_nc, 80, "TTY NO_COLOR changes")
assert "[CHANGES]" in "\n".join(lines_nc), "TTY NO_COLOR missing [CHANGES]"

# 4. 80-col TTY pre-update EXPORT block names exact local addition.
open(os.path.join(state_dir, "export-named"), "w").close()
rc, raw_blk = run_pty("sync")
os.remove(os.path.join(state_dir, "export-named"))
assert rc != 0, "TTY blocked sync unexpectedly passed"
lines_blk = render_tty_lines(raw_blk)
assert_max_cols(lines_blk, 80, "TTY EXPORT block")
joined_blk = "\n".join(lines_blk)
assert "demo-local-addition@third" in joined_blk, f"Block omitted exact local addition: {joined_blk}"
assert re.search(r"\[RESULT\] EXPORT \(\d+s\)", joined_blk), f"Block omitted timed EXPORT result: {joined_blk}"

# 5. 80-col TTY + non-TTY errors: known cause (long name) and unknown cause.
rc, raw_err = run_pty("upgrade", {"FAIL_OP_LONG": "true"})
assert rc != 0, "TTY error upgrade unexpectedly passed"
lines_err = render_tty_lines(raw_err)
assert_max_cols(lines_err, 80, "TTY known error")
joined_err = "\n".join(lines_err)
assert "extremely-long-element-name-for-80-column-error-wrapping-check@marketplace" in joined_err, joined_err
assert "fetch metadata" in joined_err and "DNS lookup failed" in joined_err, joined_err
assert "Next:" in joined_err and "[LOG]" in joined_err, joined_err
assert re.search(r"\[RESULT\] FAIL \(\d+s\)", joined_err), joined_err

rc, raw_unk = run_pty("upgrade", {"FAIL_UNKNOWN": "true"})
assert rc != 0, "TTY unknown-error upgrade unexpectedly passed"
lines_unk = render_tty_lines(raw_unk)
assert_max_cols(lines_unk, 80, "TTY unknown error")
joined_unk = "\n".join(lines_unk)
assert "Node and agent tools" in joined_unk and "unknown cause" in joined_unk, joined_unk
assert "Next:" in joined_unk and "[LOG]" in joined_unk, joined_unk

rc, out_err = run_nontty("upgrade", {"FAIL_UNKNOWN": "true"})
assert rc != 0, "non-TTY unknown-error upgrade unexpectedly passed"
assert "\r" not in out_err and "\x1b" not in out_err, f"non-TTY error had CR/ANSI: {out_err!r}"
assert "Node and agent tools: refresh - unknown cause (exit 3)" in out_err, out_err
assert "Next:" in out_err and f"[LOG] {op_log}" in out_err, out_err

# 6. 80-col TTY incomplete old-version cleanup names version, blocking process/PID, and next step.
old_node_dir = os.path.join(home_dir, ".local", "share", "mise", "installs", "node", "24.0.0", "bin")
os.makedirs(old_node_dir, exist_ok=True)
old_node_bin = os.path.join(old_node_dir, "node")
with open(old_node_bin, "w", encoding="utf-8") as fh:
    fh.write("#!/bin/sh\necho v24.0.0\n")
os.chmod(old_node_bin, 0o755)
holder_sh = os.path.join(old_node_dir, "holder.sh")
with open(holder_sh, "w", encoding="utf-8") as fh:
    fh.write("#!/bin/sh\nexec 3<\"$1\"\nexec sleep 300\n")
os.chmod(holder_sh, 0o755)
holder = subprocess.Popen([holder_sh, old_node_bin])
try:
    import time
    time.sleep(0.2)
    rc, raw_hold = run_pty("sync")
    assert rc != 0, "TTY sync passed despite in-use old Node version"
    lines_hold = render_tty_lines(raw_hold)
    assert_max_cols(lines_hold, 80, "TTY incomplete cleanup")
    joined_hold = "\n".join(lines_hold)
    assert "Node 24.0.0" in joined_hold, f"TTY cleanup omitted old version: {joined_hold}"
    assert f"PID {holder.pid}" in joined_hold, f"TTY cleanup omitted blocking PID {holder.pid}: {joined_hold}"
    assert "Next:" in joined_hold and "[LOG]" in joined_hold, joined_hold
finally:
    holder.terminate()
    try:
        holder.wait(timeout=3)
    except subprocess.TimeoutExpired:
        holder.kill()
        holder.wait()
PY
}

smoke_parallel_init "${tmp_dir}/parallel" 4
smoke_parallel_add "dirty-and-stalled-fetch" case_dirty_and_stalled_fetch
smoke_parallel_add "stalled-upgrade-plugin" case_stalled_upgrade_plugin
smoke_parallel_add "export-unreadable-converge" case_export_unreadable_and_converge
smoke_parallel_add "report-tty-and-nontty" case_report_tty_and_nontty
smoke_parallel_wait

echo "[INFO] local sync smoke test passed"
