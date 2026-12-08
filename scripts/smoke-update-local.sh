#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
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
export DOTFILES_ENV_FILE="${tmp_dir}/all-groups.env"
printf 'DOTFILES_SELECTION=editors,dev,agents,apps,work\n' >"$DOTFILES_ENV_FILE"
home_dir="${tmp_dir}/home"
state_dir="${home_dir}/.state"
action_log="${tmp_dir}/actions.log"
mutation_log="${tmp_dir}/mutations.log"
remote_dir="${tmp_dir}/remote.git"
sync_repo="${tmp_dir}/sync-repo"
publisher_repo="${tmp_dir}/publisher"
mkdir -p "$state_dir"
: >"$action_log"
: >"$mutation_log"

git init --bare --quiet --initial-branch=master "$remote_dir"
git init --quiet --initial-branch=master "$sync_repo"
git -C "$sync_repo" config user.name "Smoke Test"
git -C "$sync_repo" config user.email "smoke@example.com"
touch "${sync_repo}/base"
git -C "$sync_repo" add base
git -C "$sync_repo" commit --quiet -m "test: initialize fixture"
git -C "$sync_repo" remote add origin "$remote_dir"
git -C "$sync_repo" push --quiet --set-upstream origin master

git clone --quiet "$remote_dir" "$publisher_repo"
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
mise_root="${home_dir}/.local/share/mise"
old_node_bin="${mise_root}/installs/node/24.0.0/bin"
mkdir -p "$old_node_bin" "${home_dir}/.local/bin"
printf '#!/bin/sh\necho v24.0.0\n' >"${old_node_bin}/node"
chmod +x "${old_node_bin}/node"
printf '24.0.0\n' >"${mise_root}/current-node"
cat >"${home_dir}/.local/bin/mise" <<'STUB'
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
chmod +x "${home_dir}/.local/bin/mise"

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
touch "${state_dir}/export" "${state_dir}/export-skills" \
    "${state_dir}/export-plugins"

export OPERATION_LIB="${DOTFILES_DIR}/scripts/operation.sh"
export SCENARIO_DIR="$tmp_dir"
export HANG_PLUGIN_MEMBERSHIP=false
operation_log="${home_dir}/.local/state/dotfiles/sync.log"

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

expect_log() {
    grep -F -- "$1" "${tmp_dir}/update.log" >/dev/null || fail "$2"
}

run_recipe() {
    local recipe="$1" fail_agent="${2:-false}" node_path="${3:-$old_node_bin}"
    HOME="$home_dir" ACTION_LOG="$action_log" MUTATION_LOG="$mutation_log" \
        PATH="${node_path}:$PATH" \
        DOTFILES_DIR="$sync_repo" \
        UPDATE_SCRIPT="$UPDATE_SCRIPT" \
        FAIL_AGENT_UPDATE="$fail_agent" \
        STATE_PLAN="${tmp_dir}/state-plan.sh" \
        SYNC_AGENTS="${tmp_dir}/sync-agents.sh" \
        AGENT_TOOLS="${tmp_dir}/agent-tools.sh" \
        CORE_TOOLS="${tmp_dir}/core-tools.sh" \
        GUI_APPS="${tmp_dir}/gui-apps.sh" \
        INSTALL_SCRIPT="${tmp_dir}/install.sh" \
        "${PUBLIC_RECIPE[@]}" "$recipe" \
        >"${tmp_dir}/update.log" 2>&1
}

run_sync() {
    run_recipe sync false "${1:-$old_node_bin}"
}

run_upgrade() {
    run_recipe upgrade "${1:-false}" "${2:-$old_node_bin}"
}

touch "${sync_repo}/dirty"
if run_sync; then
    fail "sync accepted a dirty checkout"
fi
[ ! -e "${sync_repo}/upstream" ] || fail "dirty sync pulled changes"
[ ! -s "$action_log" ] || fail "dirty sync started the update"
grep -Fx '[RESULT] FAIL' "${tmp_dir}/update.log" >/dev/null ||
    fail "dirty sync omitted its result"
rm "${sync_repo}/dirty"

# A stalled repository fetch stops sync before any environment change.
origin_url="$(git -C "$sync_repo" remote get-url origin)"
stall="sh -c echo% \$\$% >${tmp_dir}/fetch.pid;% sleep% 300% &% echo% \$!% >${tmp_dir}/fetch-child.pid;% wait"
git -C "$sync_repo" remote set-url origin "ext::${stall}"
if GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.ext.allow \
    GIT_CONFIG_VALUE_0=always DOTFILES_OPERATION_TIMEOUT=1 run_sync; then
    fail "sync accepted a stalled repository fetch"
fi
git -C "$sync_repo" remote set-url origin "$origin_url"
assert_stopped "${tmp_dir}/fetch.pid"
assert_stopped "${tmp_dir}/fetch-child.pid"
[ ! -e "${sync_repo}/upstream" ] || fail "stalled fetch changed the checkout"
[ ! -s "$action_log" ] || fail "stalled fetch started the update"
expect_log '[ERROR] dotfiles repo: fetch upstream failed' \
    "stalled fetch omitted its element and operation"
expect_log 'cause: timed out after 1 s' "stalled fetch omitted its cause"
grep -Fx '[RESULT] FAIL' "${tmp_dir}/update.log" >/dev/null ||
    fail "stalled fetch omitted its result"

# A local addition stops sync before any environment change.
if run_sync; then
    fail "sync accepted an unexported local addition"
fi
[ -e "${sync_repo}/upstream" ] || fail "sync did not pull upstream changes"
[ ! -s "$action_log" ] || fail "EXPORT sync started changes"
[ ! -s "$mutation_log" ] || fail "EXPORT sync changed the environment"
expect_log '[BLOCKED] mcp: MCP has a local addition' \
    "EXPORT omitted the MCP addition"
expect_log '[BLOCKED] skills: Skills have a local addition' \
    "EXPORT omitted the skill addition"
expect_log "Run: ${SMOKE_RUNNER} export" "EXPORT omitted the next step"
grep -Fx '[RESULT] EXPORT' "${tmp_dir}/update.log" >/dev/null ||
    fail "sync omitted its export result"
rm "${state_dir}/export" "${state_dir}/export-skills" \
    "${state_dir}/export-plugins"

touch "${state_dir}/unreadable-plugins"
if run_sync; then fail "sync accepted unreliable plugin state"; fi
[ ! -s "$action_log" ] || fail "unreadable plugin state started changes"
[ ! -s "$mutation_log" ] || fail "unreadable plugin state changed the environment"
expect_log '[BLOCKED] plugins: Unreadable or invalid Codex marketplace snapshot: demo' \
    "sync did not name the unreadable plugin state"
expect_log '[RESULT] FAIL' "sync omitted its failure result"
rm "${state_dir}/unreadable-plugins"

# A stalled operation and a failed phase do not stop independent phases in upgrade.
: >"$action_log"
: >"$mutation_log"
if HANG_PLUGIN_MEMBERSHIP=true DOTFILES_OPERATION_TIMEOUT=1 run_upgrade true; then
    fail "upgrade accepted failed upstream updates"
fi
assert_stopped "${tmp_dir}/plugin.pid"
assert_stopped "${tmp_dir}/plugin-child.pid"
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
expect_log '[NOT RUN] plugin versions: requires plugin membership, which failed' \
    "dependent phase omitted its reason"
expect_log '[ERROR] claude plugin smoke@market: install plugin failed' \
    "stalled operation omitted its element and operation"
expect_log 'Cloning marketplace' "stalled operation omitted tool output"
expect_log '[PROBLEM] claude plugin smoke@market: install plugin - timed out after 1 s' \
    "summary omitted the stalled operation"
expect_log '[PROBLEM] Node and agent tools: refresh - unknown cause (exit 1)' \
    "summary omitted the unknown phase failure"
expect_log "[LOG] ${operation_log}" "summary omitted the log"
grep -Fx '[FAILED] phases: Node and agent tools; plugin membership;' \
    "${tmp_dir}/update.log" >/dev/null ||
    fail "upgrade summary omitted the failed phases"
grep -Fx '[RESULT] FAIL' "${tmp_dir}/update.log" >/dev/null ||
    fail "failed upgrade omitted its result"
grep -F 'Cloning marketplace' "$operation_log" >/dev/null ||
    fail "operation log omitted tool output"

: >"$action_log"
: >"$mutation_log"
DOTFILES_VERBOSE=1 run_upgrade || fail "compatible upgrade failed"
[ ! -e "${mise_root}/installs/node/24.0.0" ] ||
    fail "compatible upgrade did not remove unused old Node 24.0.0"
[ -x "${mise_root}/installs/node/26.0.0/bin/node" ] ||
    fail "compatible upgrade did not keep active Node 26.0.0"
[ -f "${state_dir}/mcp" ] || fail "MCP adapter was not applied"
if grep -Fx 'push-mcp' "$action_log" >/dev/null; then
    fail "compatible upgrade repeated the MCP apply"
fi
grep -Fx '[RESULT] PASS' "${tmp_dir}/update.log" >/dev/null ||
    fail "compatible upgrade omitted its result"
for phase in PLAN FINAL; do
    grep -Fx "[${phase}] [SKIP] system-tools: xclip requires sudo on linux-arm64" \
        "${tmp_dir}/update.log" >/dev/null ||
        fail "verbose upgrade omitted SKIP reason from $phase"
done
for category in node tools; do
    grep -F "[FINAL] [PASS] ${category}:" "${tmp_dir}/update.log" >/dev/null ||
        fail "verbose final check missed the refreshed Node: $category"
done

# Fast sync on an already-converged machine does zero upstream refreshes and stays quiet.
current_node_bin="${mise_root}/installs/node/26.0.0/bin"
find "$home_dir" -path "${home_dir}/.local/state" -prune -o \
    -type f -exec cksum {} \; | sort \
    >"${tmp_dir}/home.before"
git -C "$sync_repo" diff --no-ext-diff HEAD >"${tmp_dir}/repo.before"
: >"$action_log"
: >"$mutation_log"
run_sync "$current_node_bin" || fail "converged fast sync failed"
[ ! -s "$mutation_log" ] || fail "converged fast sync repeated mutations"
[ ! -s "$action_log" ] || fail "converged fast sync ran unexpected adapters: $(cat "$action_log")"
if grep -Fq '[PLAN] [PASS]' "${tmp_dir}/update.log" ||
    grep -Fq '[FINAL] [PASS]' "${tmp_dir}/update.log"; then
    fail "default sync printed verbose PASS rows"
fi
grep -Fx '[RESULT] PASS' "${tmp_dir}/update.log" >/dev/null ||
    fail "converged fast sync omitted its result"

# Fast sync with drifted settings or auto-zsh applies only those categories and skips upstream refresh.
rm "${state_dir}/settings" "${state_dir}/shell-auto-zsh"
: >"$action_log"
: >"$mutation_log"
run_sync "$current_node_bin" || fail "partial fast sync failed"
grep -Fx 'settings-install codex' "$action_log" >/dev/null ||
    fail "partial fast sync did not apply drifted settings"
grep -Fx 'shell:auto-zsh' "$action_log" >/dev/null ||
    fail "partial fast sync did not apply drifted auto-zsh"
if grep -E '^(core-tools|agent-tools|pi-packages-update|skills-update|plugins-update)' "$action_log" >/dev/null; then
    fail "partial fast sync ran unexpected upstream refresh: $(cat "$action_log")"
fi
grep -Fx '[RESULT] PASS' "${tmp_dir}/update.log" >/dev/null ||
    fail "partial fast sync omitted its result"

# Idempotent upgrade still queries upstream without changing converged files.
: >"$action_log"
: >"$mutation_log"
run_upgrade false "$current_node_bin" || fail "idempotent upgrade failed"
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
    -type f -exec cksum {} \; | sort \
    >"${tmp_dir}/home.after"
git -C "$sync_repo" diff --no-ext-diff HEAD >"${tmp_dir}/repo.after"
cmp "${tmp_dir}/home.before" "${tmp_dir}/home.after" ||
    fail "second upgrade changed HOME"
cmp "${tmp_dir}/repo.before" "${tmp_dir}/repo.after" ||
    fail "second upgrade changed checkout"
grep -Fx '[RESULT] PASS' "${tmp_dir}/update.log" >/dev/null ||
    fail "idempotent upgrade omitted its result"

echo "[INFO] local sync smoke test passed"
