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
holder_pids=()
cleanup() {
    local pid
    for pid in ${holder_pids[@]+"${holder_pids[@]}"}; do
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    rm -rf "$tmp_dir"
}
trap cleanup EXIT

set_smoke_base_path "$tmp_dir"
export DOTFILES_ENV_FILE="${tmp_dir}/all-groups.env"
printf 'DOTFILES_SELECTION=editors,dev,agents,apps,work\n' >"$DOTFILES_ENV_FILE"

remote_dir="${tmp_dir}/remote.git"
sync_repo="${tmp_dir}/sync-repo"
git init --bare --quiet --initial-branch=master "$remote_dir"
git init --quiet --initial-branch=master "$sync_repo"
git -C "$sync_repo" config user.name "Smoke Test"
git -C "$sync_repo" config user.email "smoke@example.com"
touch "${sync_repo}/base"
git -C "$sync_repo" add base
git -C "$sync_repo" commit --quiet -m "test: initialize fixture"
git -C "$sync_repo" remote add origin "$remote_dir"
git -C "$sync_repo" push --quiet --set-upstream origin master

stub_dir="${tmp_dir}/stubs"
mkdir -p "$stub_dir"
action_log="${tmp_dir}/actions.log"
download_log="${tmp_dir}/downloads.log"
order_log="${tmp_dir}/order.log"
network_log="${tmp_dir}/network.log"

# Stub network-capable commands to prove status never uses the network.
for net_cmd in npm curl gh; do
    cat >"${stub_dir}/${net_cmd}" <<'STUB'
#!/bin/bash
printf '%s %s\n' "$(basename "$0")" "$*" >>"${NETWORK_LOG:-/dev/null}"
exit 99
STUB
    chmod +x "${stub_dir}/${net_cmd}"
done

# Stub state-plan for sync/upgrade scenarios.
cat >"${tmp_dir}/state-plan.sh" <<'STUB'
#!/bin/bash
set -eu
[ "$1" = all ]
row() { printf '%s\t%s\t%s\t%s\n' "$@"; }
row PASS settings:codex none "Codex settings match"
row PASS settings:claude none "Claude settings match"
row PASS settings:pi none "Pi settings match"
row PASS mcp none "MCP matches"
row PASS links none "Links match"
row PASS hooks none "Hooks match"
row PASS shell none "Login shells find mise tools"
row PASS shell:auto-zsh none "SSH auto-zsh startup files match repository intent"
row PASS skills none "Skills match"
row PASS plugins none "Plugins match"
if [ "${PENDING_TOOLS:-false}" = true ]; then
    row FAIL tools update "managed tool is missing"
else
    row PASS tools none "Tools match"
fi
row PASS node none "Node matches"
row PASS platform none "Platform supported"
STUB

cat >"${tmp_dir}/sync-agents.sh" <<'STUB'
#!/bin/bash
set -eu
printf 'sync-agents %s\n' "$*" >>"$ACTION_LOG"
STUB

cat >"${tmp_dir}/install.sh" <<'STUB'
#!/bin/bash
ensure_install_dirs() { mkdir -p "$HOME/.local/bin"; }
update_managed_links() { printf 'links\n' >>"$ACTION_LOG"; }
configure_herdr_hook() { printf 'hooks\n' >>"$ACTION_LOG"; }
configure_mise_env_profile() { printf 'shell\n' >>"$ACTION_LOG"; }
configure_ssh_auto_zsh() { printf 'shell:auto-zsh\n' >>"$ACTION_LOG"; }
STUB
printf 'source %q\n' "${DOTFILES_DIR}/bootstrap.d/07-node.sh" >>"${tmp_dir}/install.sh"

cat >"${tmp_dir}/gui-apps.sh" <<'STUB'
#!/bin/bash
set -eu
printf 'gui-apps %s\n' "$*" >>"$ACTION_LOG"
STUB

# Helper to create an executable tool binary that logs launch checks and can fail on demand.
write_tool_bin() {
    local path="$1" label="$2" version="$3" broken="${4:-false}"
    mkdir -p "$(dirname "$path")"
    cat >"$path" <<EOF
#!/bin/sh
if [ -n "\${ORDER_LOG:-}" ]; then
    printf 'launch:%s:%s\n' "$label" "$version" >>"\$ORDER_LOG"
fi
if [ "$broken" = true ]; then
    exit 1
fi
printf '%s\n' "$version"
EOF
    chmod +x "$path"
}

# Helper to initialize an isolated HOME with managed mise + native tools and unmanaged user files.
setup_home() {
    local home_dir="$1"
    local mise_root="${home_dir}/.local/share/mise"
    local claude_dir="${home_dir}/.local/share/claude/versions"
    local cursor_dir="${home_dir}/.local/share/cursor-agent/versions"
    rm -rf "$home_dir"
    mkdir -p "${home_dir}/.local/bin" "$mise_root/installs" "$claude_dir" "$cursor_dir" \
        "${home_dir}/.local/share/my-custom-app/1.0.0"

    # Initial versions: Node 24.11.1, bat 0.24.0, Summarize 0.1.0, Claude 2.1.330, Cursor 2026.10.14-aaa
    write_tool_bin "${mise_root}/installs/node/24.11.1/bin/node" node v24.11.1
    write_tool_bin "${mise_root}/installs/bat/0.24.0/bin/bat" bat "bat 0.24.0"
    write_tool_bin "${mise_root}/installs/npm-steipete-summarize/0.1.0/bin/summarize" summarize "0.1.0"
    write_tool_bin "${claude_dir}/2.1.330" claude "2.1.330 (Claude Code)"
    ln -sf "${claude_dir}/2.1.330" "${home_dir}/.local/bin/claude"
    write_tool_bin "${cursor_dir}/2026.10.14-aaa/cursor-agent" agent "2026.10.14-aaa"
    ln -sf "${cursor_dir}/2026.10.14-aaa/cursor-agent" "${home_dir}/.local/bin/agent"

    # Unmanaged mise tool and arbitrary user files that cleanup must NEVER delete.
    write_tool_bin "${mise_root}/installs/java/17.0.0/bin/java" java "17.0.0"
    write_tool_bin "${mise_root}/installs/java/21.0.0/bin/java" java "21.0.0"
    printf 'keep me\n' >"${claude_dir}/user-notes.txt"
    printf 'keep me too\n' >"${home_dir}/.local/share/my-custom-app/1.0.0/data.txt"

    printf '24.11.1\n' >"${mise_root}/active-node"
    printf '0.24.0\n' >"${mise_root}/active-bat"
    printf '0.1.0\n' >"${mise_root}/active-summarize"
    printf '21.0.0\n' >"${mise_root}/active-java"

    # Realistic mise stub supporting which, env, ls --offline --installed --json, uninstall.
    cat >"${home_dir}/.local/bin/mise" <<'STUB'
#!/bin/bash
set -eu
if [ "${1:-}" = --cd ]; then
    shift 2
fi
root="$HOME/.local/share/mise"
node_ver="$(cat "$root/active-node")"
bat_ver="$(cat "$root/active-bat")"
sum_ver="$(cat "$root/active-summarize")"
java_ver="$(cat "$root/active-java")"

case "$1" in
which)
    case "$2" in
    node) printf '%s/installs/node/%s/bin/node\n' "$root" "$node_ver" ;;
    bat) printf '%s/installs/bat/%s/bin/bat\n' "$root" "$bat_ver" ;;
    summarize) printf '%s/installs/npm-steipete-summarize/%s/bin/summarize\n' "$root" "$sum_ver" ;;
    *) exit 1 ;;
    esac
    ;;
env)
    [ "$2" = -s ] && [ "$3" = bash ]
    printf 'export PATH="%s/installs/node/%s/bin:%s/installs/bat/%s/bin:%s/installs/npm-steipete-summarize/%s/bin:$PATH"\n' \
        "$root" "$node_ver" "$root" "$bat_ver" "$root" "$sum_ver"
    ;;
ls)
    emit_tool() {
        local key="$1" dir_name="$2" active_v="$3"
        local first=true dir ver active
        printf '"%s":[' "$key"
        for dir in "$root/installs/$dir_name"/*; do
            [ -d "$dir" ] || continue
            ver="$(basename "$dir")"
            active=false
            [ "$ver" != "$active_v" ] || active=true
            [ "$first" = true ] || printf ','
            first=false
            printf '{"version":"%s","install_path":"%s","installed":true,"active":%s}' \
                "$ver" "$dir" "$active"
        done
        printf ']'
    }
    printf '{'
    emit_tool "node" "node" "$node_ver"
    printf ','
    emit_tool "bat" "bat" "$bat_ver"
    printf ','
    emit_tool "npm:@steipete/summarize" "npm-steipete-summarize" "$sum_ver"
    printf ','
    emit_tool "java" "java" "$java_ver"
    printf '}\n'
    ;;
uninstall)
    spec="$2"
    tool="${spec%@*}"
    ver="${spec##*@}"
    if [ -n "${ORDER_LOG:-}" ]; then
        printf 'uninstall:%s@%s\n' "$tool" "$ver" >>"$ORDER_LOG"
    fi
    case "$tool" in
    node) dir_name=node ;;
    bat) dir_name=bat ;;
    npm:@steipete/summarize) dir_name=npm-steipete-summarize ;;
    *) exit 1 ;;
    esac
    rm -rf "$root/installs/$dir_name/$ver"
    ;;
*) exit 90 ;;
esac
STUB
    chmod +x "${home_dir}/.local/bin/mise"
}

cat >"${tmp_dir}/core-tools.sh" <<'STUB'
#!/bin/bash
set -eu
printf 'core-tools %s\n' "$*" >>"$ACTION_LOG"
[ "${FAIL_CORE_UPGRADE:-false}" = false ] || exit 1
if [ "$1" = update ]; then
    root="$HOME/.local/share/mise"
    target="${TARGET_BAT_VER:-0.25.0}"
    if [ ! -d "$root/installs/bat/$target" ]; then
        printf 'download:bat:%s\n' "$target" >>"$DOWNLOAD_LOG"
        mkdir -p "$root/installs/bat/$target/bin"
        cat >"$root/installs/bat/$target/bin/bat" <<EOF
#!/bin/sh
if [ -n "\${ORDER_LOG:-}" ]; then
    printf 'launch:bat:%s\n' "bat $target" >>"\$ORDER_LOG"
fi
[ "${BREAK_NEW_BAT:-false}" = false ] || exit 1
printf 'bat %s\n' "$target"
EOF
        chmod +x "$root/installs/bat/$target/bin/bat"
    fi
    printf '%s\n' "$target" >"$root/active-bat"
fi
STUB

cat >"${tmp_dir}/agent-tools.sh" <<'STUB'
#!/bin/bash
set -eu
printf 'agent-tools %s\n' "$*" >>"$ACTION_LOG"
[ "${FAIL_AGENT_UPGRADE:-false}" = false ] || exit 1
if [ "$1" = update ]; then
    root="$HOME/.local/share/mise"
    claude_dir="$HOME/.local/share/claude/versions"
    cursor_dir="$HOME/.local/share/cursor-agent/versions"
    node_target="${TARGET_NODE_VER:-26.13.0}"
    sum_target="${TARGET_SUM_VER:-0.2.0}"
    claude_target="${TARGET_CLAUDE_VER:-2.1.336}"
    cursor_target="${TARGET_CURSOR_VER:-2026.11.22-bbb}"

    if [ ! -d "$root/installs/node/$node_target" ]; then
        printf 'download:node:%s\n' "$node_target" >>"$DOWNLOAD_LOG"
        mkdir -p "$root/installs/node/$node_target/bin"
        cat >"$root/installs/node/$node_target/bin/node" <<EOF
#!/bin/sh
if [ -n "\${ORDER_LOG:-}" ]; then
    printf 'launch:node:v%s\n' "$node_target" >>"\$ORDER_LOG"
fi
[ "${BREAK_NEW_NODE:-false}" = false ] || exit 1
printf 'v%s\n' "$node_target"
EOF
        chmod +x "$root/installs/node/$node_target/bin/node"
    fi
    printf '%s\n' "$node_target" >"$root/active-node"

    if [ ! -d "$root/installs/npm-steipete-summarize/$sum_target" ]; then
        printf 'download:summarize:%s\n' "$sum_target" >>"$DOWNLOAD_LOG"
        mkdir -p "$root/installs/npm-steipete-summarize/$sum_target/bin"
        cat >"$root/installs/npm-steipete-summarize/$sum_target/bin/summarize" <<EOF
#!/bin/sh
if [ -n "\${ORDER_LOG:-}" ]; then
    printf 'launch:summarize:%s\n' "$sum_target" >>"\$ORDER_LOG"
fi
printf '%s\n' "$sum_target"
EOF
        chmod +x "$root/installs/npm-steipete-summarize/$sum_target/bin/summarize"
    fi
    printf '%s\n' "$sum_target" >"$root/active-summarize"

    if [ ! -e "$claude_dir/$claude_target" ]; then
        printf 'download:claude:%s\n' "$claude_target" >>"$DOWNLOAD_LOG"
        cat >"$claude_dir/$claude_target" <<EOF
#!/bin/sh
if [ -n "\${ORDER_LOG:-}" ]; then
    printf 'launch:claude:%s\n' "$claude_target" >>"\$ORDER_LOG"
fi
[ "${BREAK_NEW_CLAUDE:-false}" = false ] || exit 1
printf '%s (Claude Code)\n' "$claude_target"
EOF
        chmod +x "$claude_dir/$claude_target"
    fi
    ln -sf "$claude_dir/$claude_target" "$HOME/.local/bin/claude"

    if [ ! -d "$cursor_dir/$cursor_target" ]; then
        printf 'download:cursor:%s\n' "$cursor_target" >>"$DOWNLOAD_LOG"
        mkdir -p "$cursor_dir/$cursor_target"
        cat >"$cursor_dir/$cursor_target/cursor-agent" <<EOF
#!/bin/sh
if [ -n "\${ORDER_LOG:-}" ]; then
    printf 'launch:agent:%s\n' "$cursor_target" >>"\$ORDER_LOG"
fi
printf '%s\n' "$cursor_target"
EOF
        chmod +x "$cursor_dir/$cursor_target/cursor-agent"
    fi
    ln -sf "$cursor_dir/$cursor_target/cursor-agent" "$HOME/.local/bin/agent"
fi
STUB

chmod +x "${tmp_dir}/state-plan.sh" "${tmp_dir}/sync-agents.sh" \
    "${tmp_dir}/core-tools.sh" "${tmp_dir}/agent-tools.sh" "${tmp_dir}/gui-apps.sh"

run_public() {
    local home_dir="$1" recipe="$2"
    local repo_inventory="${DOTFILES_DIR}/.agents/tool-versions.json"
    shift 2
    HOME="$home_dir" \
        PATH="${home_dir}/.local/bin:${SMOKE_BASE_PATH}" \
        DOTFILES_DIR="$sync_repo" \
        DOTFILES_SCREEN=yes \
        TOOL_INVENTORY="$repo_inventory" \
        UPDATE_SCRIPT="$UPDATE_SCRIPT" \
        STATE_PLAN="${tmp_dir}/state-plan.sh" \
        SYNC_AGENTS="${tmp_dir}/sync-agents.sh" \
        CORE_TOOLS="${tmp_dir}/core-tools.sh" \
        AGENT_TOOLS="${tmp_dir}/agent-tools.sh" \
        GUI_APPS="${tmp_dir}/gui-apps.sh" \
        INSTALL_SCRIPT="${tmp_dir}/install.sh" \
        ACTION_LOG="$action_log" \
        DOWNLOAD_LOG="$download_log" \
        ORDER_LOG="$order_log" \
        env "$@" "${PUBLIC_RECIPE[@]}" "$recipe" \
        >"${tmp_dir}/run.log" 2>&1
}

# 1. Success: launch check runs BEFORE deletion, only current version remains, unmanaged items stay.
home_ok="${tmp_dir}/home-success"
setup_home "$home_ok"
: >"$action_log"
: >"$download_log"
: >"$order_log"
run_public "$home_ok" upgrade || {
    cat "${tmp_dir}/run.log" >&2
    fail "successful upgrade with old-version cleanup failed"
}
grep -Fx '[RESULT] PASS' "${tmp_dir}/run.log" >/dev/null ||
    fail "successful upgrade omitted [RESULT] PASS"
for removed in \
    "${home_ok}/.local/share/mise/installs/node/24.11.1" \
    "${home_ok}/.local/share/mise/installs/bat/0.24.0" \
    "${home_ok}/.local/share/mise/installs/npm-steipete-summarize/0.1.0" \
    "${home_ok}/.local/share/claude/versions/2.1.330" \
    "${home_ok}/.local/share/cursor-agent/versions/2026.10.14-aaa"; do
    [ ! -e "$removed" ] || fail "old version was not removed: $removed"
done
for kept in \
    "${home_ok}/.local/share/mise/installs/node/26.13.0/bin/node" \
    "${home_ok}/.local/share/mise/installs/bat/0.25.0/bin/bat" \
    "${home_ok}/.local/share/mise/installs/npm-steipete-summarize/0.2.0/bin/summarize" \
    "${home_ok}/.local/share/claude/versions/2.1.336" \
    "${home_ok}/.local/share/cursor-agent/versions/2026.11.22-bbb/cursor-agent" \
    "${home_ok}/.local/share/mise/installs/java/17.0.0/bin/java" \
    "${home_ok}/.local/share/mise/installs/java/21.0.0/bin/java" \
    "${home_ok}/.local/share/claude/versions/user-notes.txt" \
    "${home_ok}/.local/share/my-custom-app/1.0.0/data.txt"; do
    [ -e "$kept" ] || fail "current or unmanaged path was unexpectedly deleted: $kept"
done
# Verify launch check happened strictly BEFORE uninstall for Node, bat, Summarize.
for pair in 'launch:node:v26.13.0|uninstall:node@24.11.1' \
    'launch:bat:bat 0.25.0|uninstall:bat@0.24.0' \
    'launch:summarize:0.2.0|uninstall:npm:@steipete/summarize@0.1.0'; do
    first="${pair%%|*}"
    second="${pair#*|}"
    l1="$(grep -Fn "$first" "$order_log" | head -n 1 | cut -d: -f1)"
    l2="$(grep -Fn "$second" "$order_log" | head -n 1 | cut -d: -f1)"
    [ -n "$l1" ] && [ -n "$l2" ] && [ "$l1" -lt "$l2" ] ||
        fail "launch check ($first @ $l1) did not precede uninstall ($second @ $l2)"
done
grep -Fx 'launch:claude:2.1.336' "$order_log" >/dev/null ||
    fail "active Claude Code was not launch-checked before cleanup"
grep -Fx 'launch:agent:2026.11.22-bbb' "$order_log" >/dev/null ||
    fail "active Cursor CLI was not launch-checked before cleanup"

# 2a. Failed upgrade keeps previous working installation intact.
home_fail="${tmp_dir}/home-failed-upgrade"
setup_home "$home_fail"
: >"$action_log"
if run_public "$home_fail" upgrade FAIL_AGENT_UPGRADE=true; then
    fail "upgrade passed despite failed agent tool upgrade"
fi
[ -x "${home_fail}/.local/share/mise/installs/node/24.11.1/bin/node" ] ||
    fail "failed upgrade removed previous working Node"
[ -x "${home_fail}/.local/share/claude/versions/2.1.330" ] ||
    fail "failed upgrade removed previous working Claude Code"
[ "$(readlink "${home_fail}/.local/bin/claude")" = "${home_fail}/.local/share/claude/versions/2.1.330" ] ||
    fail "failed upgrade broke previous Claude symlink"
# Independent core tool (bat) still upgraded and cleaned up its unused old version.
[ -x "${home_fail}/.local/share/mise/installs/bat/0.25.0/bin/bat" ] ||
    fail "independent core tool did not upgrade"
[ ! -e "${home_fail}/.local/share/mise/installs/bat/0.24.0" ] ||
    fail "independent core tool old version was not cleaned up"

# 2b. Broken new binary fails launch check and keeps previous working installation.
home_broken="${tmp_dir}/home-broken-new"
setup_home "$home_broken"
if run_public "$home_broken" upgrade BREAK_NEW_BAT=true BREAK_NEW_CLAUDE=true; then
    fail "upgrade passed when new binaries failed launch check"
fi
[ -x "${home_broken}/.local/share/mise/installs/bat/0.24.0/bin/bat" ] ||
    fail "old bat was deleted even though new bat failed launch check"
[ -x "${home_broken}/.local/share/claude/versions/2.1.330" ] ||
    fail "old Claude Code was deleted even though new Claude failed launch check"
grep -F 'failed launch check' "${tmp_dir}/run.log" >/dev/null ||
    fail "broken new version launch failure was not reported"
# Healthy tools (Node) still cleaned up normally.
[ ! -e "${home_broken}/.local/share/mise/installs/node/24.11.1" ] ||
    fail "healthy tool cleanup did not continue beside a broken tool"

# 3. Insufficient disk space in temp HOME blocks BOTH sync and upgrade before any install.
home_full="${tmp_dir}/home-full-fs"
setup_home "$home_full"
cat >"${tmp_dir}/full-df" <<'STUB'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake-full 29000000 29000000 0 100%% /mnt/full-home\n'
STUB
chmod +x "${tmp_dir}/full-df"

for recipe in sync upgrade; do
    : >"$action_log"
    : >"$download_log"
    if run_public "$home_full" "$recipe" PENDING_TOOLS=true DOTFILES_DF_BIN="${tmp_dir}/full-df"; then
        fail "$recipe passed on a full filesystem"
    fi
    [ ! -s "$action_log" ] || fail "$recipe invoked installers on a full filesystem: $(cat "$action_log")"
    [ ! -s "$download_log" ] || fail "$recipe downloaded packages on a full filesystem"
    grep -F '/mnt/full-home' "${tmp_dir}/run.log" >/dev/null ||
        fail "$recipe omitted the full mountpoint"
    grep -F '/dev/fake-full' "${tmp_dir}/run.log" >/dev/null ||
        fail "$recipe omitted the full filesystem"
    grep -F '0 MB available' "${tmp_dir}/run.log" >/dev/null ||
        fail "$recipe omitted available MB on full filesystem"
    grep -Fx '[RESULT] FAIL' "${tmp_dir}/run.log" >/dev/null ||
        fail "$recipe omitted [RESULT] FAIL on full filesystem"
done

# Also verify real host `df -Pk` parser against actual temp HOME filesystem.
real_df_mount="$(df -Pk "$home_full" | awk 'NR == 2 { m = $6; for (i = 7; i <= NF; i++) m = m " " $i; print m }')"
real_df_kb="$(df -Pk "$home_full" | awk 'NR == 2 { print $4 }')"
real_df_too_high=$(( (real_df_kb / 1024) + 5000 ))
: >"$action_log"
if run_public "$home_full" sync PENDING_TOOLS=true DOTFILES_MIN_FREE_MB="$real_df_too_high"; then
    fail "sync passed when real df -Pk free space was below DOTFILES_MIN_FREE_MB"
fi
[ ! -s "$action_log" ] || fail "sync invoked installers despite insufficient real free space"
grep -F "$real_df_mount" "${tmp_dir}/run.log" >/dev/null ||
    fail "real df -Pk preflight did not report mountpoint $real_df_mount"

# 4. Old version in use by a running process: kept, process NOT killed, independent phases continue, exit non-zero.
home_inuse="${tmp_dir}/home-in-use"
setup_home "$home_inuse"
old_node_bin="${home_inuse}/.local/share/mise/installs/node/24.11.1/bin/node"
# Replace old node with a holder script that keeps an open fd to itself and execs sleep.
cat >"${home_inuse}/.local/share/mise/installs/node/24.11.1/bin/holder.sh" <<'SH'
#!/bin/sh
exec 3<"$1"
exec sleep 300
SH
chmod +x "${home_inuse}/.local/share/mise/installs/node/24.11.1/bin/holder.sh"
"${home_inuse}/.local/share/mise/installs/node/24.11.1/bin/holder.sh" "$old_node_bin" &
node_holder_pid=$!
holder_pids+=("$node_holder_pid")
sleep 0.2

: >"$action_log"
: >"$download_log"
if run_public "$home_inuse" upgrade; then
    fail "upgrade exited 0 despite incomplete old-version cleanup"
fi
kill -0 "$node_holder_pid" 2>/dev/null ||
    fail "cleanup killed the running process holding old Node"
[ -e "${home_inuse}/.local/share/mise/installs/node/24.11.1/bin/node" ] ||
    fail "cleanup deleted old Node while in use by a process"
[ ! -e "${home_inuse}/.local/share/claude/versions/2.1.330" ] ||
    fail "unused old Claude Code was not removed beside in-use old Node"
# Independent phases after cleanup still ran.
for phase_action in 'sync-agents pi-packages-update' 'sync-agents skills-update' \
    'sync-agents plugins-update' 'gui-apps update'; do
    grep -Fx "$phase_action" "$action_log" >/dev/null ||
        fail "independent phase did not continue after incomplete cleanup: $phase_action"
done
grep -F 'Node 24.11.1' "${tmp_dir}/run.log" >/dev/null ||
    fail "incomplete cleanup report omitted tool and version"
grep -F "PID ${node_holder_pid}" "${tmp_dir}/run.log" >/dev/null ||
    fail "incomplete cleanup report omitted holding process PID ${node_holder_pid}"
grep -F "Next: Stop " "${tmp_dir}/run.log" >/dev/null ||
    fail "incomplete cleanup report omitted next step"
grep -Fx '[RESULT] FAIL' "${tmp_dir}/run.log" >/dev/null ||
    fail "incomplete cleanup omitted [RESULT] FAIL"

# On Linux, if host has lsof, also confirm the lsof inspector detects the same running process.
if [ "$(uname -s)" = Linux ] && command -v lsof >/dev/null 2>&1; then
    if run_public "$home_inuse" sync DOTFILES_PROCESS_INSPECTOR=lsof; then
        fail "sync with lsof inspector exited 0 while old Node was in use"
    fi
    [ -e "${home_inuse}/.local/share/mise/installs/node/24.11.1/bin/node" ] ||
        fail "lsof inspector deleted old Node while in use"
    grep -F "PID ${node_holder_pid}" "${tmp_dir}/run.log" >/dev/null ||
        fail "lsof inspector omitted holding PID ${node_holder_pid}"
fi

# 5a. After process stops, subsequent `just sync` removes leftover old Node with ZERO downloads/re-installs.
kill "$node_holder_pid" 2>/dev/null || true
wait "$node_holder_pid" 2>/dev/null || true
: >"$action_log"
: >"$download_log"
run_public "$home_inuse" sync || {
    cat "${tmp_dir}/run.log" >&2
    fail "follow-up sync after process exit failed"
}
[ ! -e "${home_inuse}/.local/share/mise/installs/node/24.11.1" ] ||
    fail "follow-up sync did not remove released old Node"
[ -x "${home_inuse}/.local/share/mise/installs/node/26.13.0/bin/node" ] ||
    fail "follow-up sync removed active Node"
[ ! -s "$action_log" ] ||
    fail "follow-up sync ran installers instead of cleanup only: $(cat "$action_log")"
[ ! -s "$download_log" ] ||
    fail "follow-up sync re-downloaded packages: $(cat "$download_log")"
grep -Fx '[CLEANUP] Removed old Node 24.11.1' "${tmp_dir}/run.log" >/dev/null ||
    fail "follow-up sync did not log removal of old Node"
grep -Fx '[RESULT] PASS' "${tmp_dir}/run.log" >/dev/null ||
    fail "follow-up sync omitted [RESULT] PASS"

# 5b. Subsequent `just upgrade` after an old Claude process stops removes it without re-downloading Claude.
write_tool_bin "${home_inuse}/.local/share/claude/versions/2.1.331" claude "2.1.331 (Claude Code)"
cat >"${tmp_dir}/hold-claude.sh" <<'SH'
#!/bin/sh
exec 3<"$1"
exec sleep 300
SH
chmod +x "${tmp_dir}/hold-claude.sh"
"${tmp_dir}/hold-claude.sh" "${home_inuse}/.local/share/claude/versions/2.1.331" &
claude_holder_pid=$!
holder_pids+=("$claude_holder_pid")
sleep 0.2
if run_public "$home_inuse" upgrade; then
    fail "upgrade exited 0 while old Claude 2.1.331 was in use"
fi
[ -e "${home_inuse}/.local/share/claude/versions/2.1.331" ] ||
    fail "upgrade deleted in-use old Claude 2.1.331"
grep -F "PID ${claude_holder_pid}" "${tmp_dir}/run.log" >/dev/null ||
    fail "upgrade omitted Claude holder PID"
kill "$claude_holder_pid" 2>/dev/null || true
wait "$claude_holder_pid" 2>/dev/null || true
: >"$download_log"
run_public "$home_inuse" upgrade || {
    cat "${tmp_dir}/run.log" >&2
    fail "follow-up upgrade after Claude process exit failed"
}
[ ! -e "${home_inuse}/.local/share/claude/versions/2.1.331" ] ||
    fail "follow-up upgrade did not remove released old Claude 2.1.331"
[ ! -s "$download_log" ] ||
    fail "follow-up upgrade re-downloaded already-current tools: $(cat "$download_log")"

# 6. Unknown process-usage obstacle keeps old versions, reports concrete obstacle, exits non-zero.
home_obs="${tmp_dir}/home-obstacle"
setup_home "$home_obs"
if run_public "$home_obs" upgrade \
    DOTFILES_PROCESS_INSPECTOR=lsof \
    DOTFILES_LSOF_BIN=/nonexistent/lsof; then
    fail "upgrade exited 0 when process usage could not be inspected"
fi
[ -e "${home_obs}/.local/share/mise/installs/node/24.11.1" ] ||
    fail "cleanup guessed and deleted old Node despite missing lsof"
[ -e "${home_obs}/.local/share/claude/versions/2.1.330" ] ||
    fail "cleanup guessed and deleted old Claude despite missing lsof"
grep -F 'lsof is unavailable' "${tmp_dir}/run.log" >/dev/null ||
    fail "cleanup omitted concrete obstacle (lsof is unavailable)"
grep -Fx '[RESULT] FAIL' "${tmp_dir}/run.log" >/dev/null ||
    fail "obstacle run omitted [RESULT] FAIL"

cat >"${tmp_dir}/failing-lsof" <<'STUB'
#!/bin/sh
echo "lsof: Permission denied inspecting process table" >&2
exit 1
STUB
chmod +x "${tmp_dir}/failing-lsof"
if run_public "$home_obs" sync \
    DOTFILES_PROCESS_INSPECTOR=lsof \
    DOTFILES_LSOF_BIN="${tmp_dir}/failing-lsof"; then
    fail "sync exited 0 when lsof failed with Permission denied"
fi
[ -e "${home_obs}/.local/share/mise/installs/node/24.11.1" ] ||
    fail "cleanup deleted old Node despite failing lsof"
grep -F 'Permission denied' "${tmp_dir}/run.log" >/dev/null ||
    fail "cleanup omitted concrete lsof failure obstacle"

if [ "$(uname -s)" = Linux ]; then
    if run_public "$home_obs" sync \
        DOTFILES_PROCESS_INSPECTOR=auto \
        DOTFILES_PROC_ROOT=/nonexistent/proc \
        DOTFILES_LSOF_BIN=/nonexistent/lsof; then
        fail "Linux auto inspector exited 0 when both /proc and lsof were unavailable"
    fi
    [ -e "${home_obs}/.local/share/mise/installs/node/24.11.1" ] ||
        fail "Linux auto inspector deleted old Node without /proc or lsof"
    grep -F '/nonexistent/proc is unavailable and lsof is unavailable' "${tmp_dir}/run.log" >/dev/null ||
        fail "Linux auto inspector omitted concrete obstacle"

    # 6b. Linux /proc inspection works without python3 on PATH (minimal containers).
    nopy_bin="${tmp_dir}/nopy-bin"
    mkdir -p "$nopy_bin"
    for cmd in bash sh awk sed tr grep cat ls readlink mktemp rm dirname basename uname id env jq sleep; do
        resolved="$(PATH="$SMOKE_BASE_PATH" command -v "$cmd" 2>/dev/null || true)"
        [ -n "$resolved" ] && ln -sf "$resolved" "${nopy_bin}/${cmd}"
    done
    if PATH="$nopy_bin" command -v python3 >/dev/null 2>&1; then
        fail "nopy_bin fixture unexpectedly exposed python3"
    fi
    home_nopy="${tmp_dir}/home-nopy"
    setup_home "$home_nopy"
    # Install active Node 26.13.0 alongside old Node 24.11.1.
    write_tool_bin "${home_nopy}/.local/share/mise/installs/node/26.13.0/bin/node" node v26.13.0
    printf '26.13.0\n' >"${home_nopy}/.local/share/mise/active-node"
    nopy_old_node="${home_nopy}/.local/share/mise/installs/node/24.11.1/bin/node"
    cat >"${home_nopy}/.local/share/mise/installs/node/24.11.1/bin/holder.sh" <<'SH'
#!/bin/sh
exec 3<"$1"
exec sleep 300
SH
    chmod +x "${home_nopy}/.local/share/mise/installs/node/24.11.1/bin/holder.sh"
    "${home_nopy}/.local/share/mise/installs/node/24.11.1/bin/holder.sh" "$nopy_old_node" &
    nopy_holder_pid=$!
    holder_pids+=("$nopy_holder_pid")
    sleep 0.2

    nopy_repo="$DOTFILES_DIR"
    nopy_inventory="${DOTFILES_DIR}/.agents/tool-versions.json"
    nopy_script="${DOTFILES_DIR}/scripts/disk-cleanup.sh"

    if HOME="$home_nopy" PATH="${home_nopy}/.local/bin:${nopy_bin}" \
        DOTFILES_DIR="$nopy_repo" \
        TOOL_INVENTORY="$nopy_inventory" \
        bash "$nopy_script" cleanup >"${tmp_dir}/nopy.log" 2>&1; then
        fail "no-python3 /proc cleanup exited 0 while old Node was in use"
    fi
    kill -0 "$nopy_holder_pid" 2>/dev/null ||
        fail "no-python3 /proc cleanup killed holder process"
    [ -e "$nopy_old_node" ] ||
        fail "no-python3 /proc cleanup deleted in-use old Node"
    grep -F "PID ${nopy_holder_pid}" "${tmp_dir}/nopy.log" >/dev/null ||
        fail "no-python3 /proc cleanup omitted holder PID ${nopy_holder_pid}"

    kill "$nopy_holder_pid" 2>/dev/null || true
    wait "$nopy_holder_pid" 2>/dev/null || true
    HOME="$home_nopy" PATH="${home_nopy}/.local/bin:${nopy_bin}" \
        DOTFILES_DIR="$nopy_repo" \
        TOOL_INVENTORY="$nopy_inventory" \
        bash "$nopy_script" cleanup >"${tmp_dir}/nopy.log" 2>&1 || {
        cat "${tmp_dir}/nopy.log" >&2
        fail "no-python3 /proc cleanup failed after holder process stopped"
    }
    [ ! -e "${home_nopy}/.local/share/mise/installs/node/24.11.1" ] ||
        fail "no-python3 /proc cleanup did not remove released old Node"
    [ -x "${home_nopy}/.local/share/mise/installs/node/26.13.0/bin/node" ] ||
        fail "no-python3 /proc cleanup removed active Node"

    # Without python3 and with both /proc and lsof unavailable, still fails closed.
    write_tool_bin "${home_nopy}/.local/share/mise/installs/node/24.11.1/bin/node" node v24.11.1
    if HOME="$home_nopy" PATH="${home_nopy}/.local/bin:${nopy_bin}" \
        DOTFILES_DIR="$nopy_repo" \
        TOOL_INVENTORY="$nopy_inventory" \
        DOTFILES_PROC_ROOT=/nonexistent/proc \
        DOTFILES_LSOF_BIN=/nonexistent/lsof \
        bash "$nopy_script" cleanup >"${tmp_dir}/nopy-obs.log" 2>&1; then
        fail "no-python3 cleanup exited 0 without /proc or lsof"
    fi
    [ -e "${home_nopy}/.local/share/mise/installs/node/24.11.1/bin/node" ] ||
        fail "no-python3 cleanup guessed and deleted old Node without /proc or lsof"

    # 6c. Synthetic /proc: total sibling EACCES fails closed; single non-dumpable
    # process beside readable own-UID processes (like ubuntu-latest) does not false-fail.
    synth_proc="${tmp_dir}/synth-proc"
    python3 - "$DOTFILES_DIR/scripts/process-usage.py" "$synth_proc" "${tmp_dir}/target-probe" <<'PY'
import os, shutil, subprocess, sys

script, proc_root, target = sys.argv[1], sys.argv[2], sys.argv[3]
os.makedirs(target, exist_ok=True)

def make_proc_entry(pid, restricted=False):
    d = os.path.join(proc_root, str(pid))
    os.makedirs(os.path.join(d, "fd"), exist_ok=True)
    with open(os.path.join(d, "comm"), "w") as fh:
        fh.write("demo\n")
    with open(os.path.join(d, "cmdline"), "wb") as fh:
        fh.write(b"demo\x00")
    with open(os.path.join(d, "maps"), "w") as fh:
        fh.write("")
    with open(os.path.join(d, "stat"), "w") as fh:
        fh.write(f"{pid} (demo) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 0 0 0\n")
    os.symlink("/bin/sh", os.path.join(d, "exe"))
    os.symlink("/", os.path.join(d, "cwd"))
    if restricted:
        os.chmod(os.path.join(d, "fd"), 0o000)
        os.chmod(os.path.join(d, "maps"), 0o000)
        os.unlink(os.path.join(d, "exe"))
        os.unlink(os.path.join(d, "cwd"))

def run_check():
    # Spawn inspector with a wrapper that creates its own /proc/<pid> entry first.
    code = (
        "import os, sys; "
        f"proc_root = {proc_root!r}; "
        "d = os.path.join(proc_root, str(os.getpid())); "
        "os.makedirs(os.path.join(d, 'fd'), exist_ok=True); "
        "os.symlink('/bin/sh', os.path.join(d, 'exe')); "
        "open(os.path.join(d, 'maps'), 'w').close(); "
        "open(os.path.join(d, 'stat'), 'w').write(f'{os.getpid()} (py) S 1 1 1\\n'); "
        "import importlib.util; "
        f"spec = importlib.util.spec_from_file_location('pu', {script!r}); "
        "mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod); "
        f"raise SystemExit(mod.main(['--mode', 'proc', '--proc-root', proc_root, {target!r}]))"
    )
    return subprocess.check_output([sys.executable, "-c", code], text=True).strip()

try:
    os.makedirs(proc_root, exist_ok=True)
    # Case A: only restricted own-UID sibling -> must fail closed with UNKNOWN.
    make_proc_entry(999901, restricted=True)
    out_a = run_check()
    assert out_a.startswith("UNKNOWN\t") and "Permission denied" in out_a, f"Case A failed: {out_a!r}"

    # Case B: restricted own-UID sibling + readable own-UID sibling -> must succeed FREE.
    make_proc_entry(999902, restricted=False)
    out_b = run_check()
    assert out_b == f"FREE\t{target}", f"Case B failed: {out_b!r}"
finally:
    for root, dirs, files in os.walk(proc_root, topdown=False):
        for name in files + dirs:
            p = os.path.join(root, name)
            try:
                if not os.path.islink(p):
                    os.chmod(p, 0o700)
            except OSError:
                pass
    shutil.rmtree(proc_root, ignore_errors=True)
PY
fi

# 7. `just status` warns about low local disk space without network access and exits 0.
home_status="${tmp_dir}/home-status"
mkdir -p "$home_status/.local/bin"
cat >"${tmp_dir}/low-df" <<'STUB'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake-rpi 29000000 28848448 151552 99%% /mnt/rpi-home\n'
STUB
chmod +x "${tmp_dir}/low-df"
cat >"${tmp_dir}/status-sync-agents" <<'STUB'
#!/bin/bash
[ "$*" = '--quiet state-plan' ] || exit 1
printf 'PASS\tsettings:codex\tnone\tCodex settings match\n'
printf 'PASS\tsettings:claude\tnone\tClaude settings match\n'
printf 'PASS\tsettings:pi\tnone\tPi settings match\n'
printf 'PASS\tmcp\tnone\tMCP matches\n'
printf 'PASS\tskills\tnone\tSkills match\n'
printf 'PASS\tplugins\tnone\tPlugins match\n'
STUB
cat >"${tmp_dir}/status-pass-tools" <<'STUB'
#!/bin/bash
[ "$1" = plan ] || exit 1
printf 'PASS\ttools\tnone\tTools match\n'
STUB
cat >"${tmp_dir}/status-pass-apps" <<'STUB'
#!/bin/bash
[ "$1" = plan ] || exit 1
printf 'PASS\tapps\tnone\tApps match\n'
STUB
cat >"${stub_dir}/node" <<'STUB'
#!/bin/sh
printf 'v26.13.0\n'
STUB
cat >"${home_status}/.local/bin/mise" <<'STUB'
#!/bin/sh
[ "$1" = which ] && [ "$2" = node ] || exit 1
printf '%s\n' "$STATUS_NODE_BIN"
STUB
chmod +x "${tmp_dir}/status-sync-agents" "${tmp_dir}/status-pass-tools" \
    "${tmp_dir}/status-pass-apps" "${stub_dir}/node" "${home_status}/.local/bin/mise"
(
    export HOME="$home_status"
    export DOTFILES_ENV_FILE="${tmp_dir}/all-groups.env"
    export WORK_EMAIL="work@example.com"
    # shellcheck source=/dev/null
    source "${DOTFILES_DIR}/install.sh"
    update_managed_links >/dev/null
    work_identity_apply_git >/dev/null
    configure_mise_env_profile >/dev/null
)
: >"$network_log"
HOME="$home_status" \
    PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
    DOTFILES_DIR="$DOTFILES_DIR" \
    DOTFILES_DF_BIN="${tmp_dir}/low-df" \
    SYNC_AGENTS="${tmp_dir}/status-sync-agents" \
    CORE_TOOLS="${tmp_dir}/status-pass-tools" \
    AGENT_TOOLS="${tmp_dir}/status-pass-tools" \
    GUI_APPS="${tmp_dir}/status-pass-apps" \
    STATUS_NODE_BIN="${stub_dir}/node" \
    NETWORK_LOG="$network_log" \
    DOTFILES_SKIP_SSH=true \
    WORK_EMAIL="work@example.com" \
    "${PUBLIC_RECIPE[@]}" status >"${tmp_dir}/status.log" 2>&1 || {
    cat "${tmp_dir}/status.log" >&2
    fail "just status failed on low disk space warning"
}
grep -F '[WARN] disk: Low disk space on /mnt/rpi-home (/dev/fake-rpi): 148 MB available, 2048 MB recommended' \
    "${tmp_dir}/status.log" >/dev/null ||
    fail "just status omitted low disk space warning"
[ ! -s "$network_log" ] || fail "just status contacted the network"

echo "[INFO] disk space and old-version cleanup smoke test passed"
