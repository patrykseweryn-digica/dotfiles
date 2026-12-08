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
# Read by smoke-disk-cleanup-inspect.sh after this file is sourced.
# shellcheck disable=SC2034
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

probe_dir="${tmp_dir}/opaque-probe"
mkdir -p "$probe_dir"
probe_line="$(python3 "${DOTFILES_DIR}/scripts/process-usage.py" --mode proc -- "$probe_dir" 2>/dev/null || true)"
case "$probe_line" in
UNKNOWN*) live_opaque=true ;;
*) live_opaque=false ;;
esac
if [ "$live_opaque" = true ]; then
    printf '[INFO] same-uid unreadable process keeps unverified versions\n'
else
    printf '[INFO] process evidence is complete\n'
fi

# FREE paths are removed. UNKNOWN paths stay when a same-uid process hides its fds.
expect_old_gone() {
    path="$1"
    label="$2"
    if [ "$live_opaque" = true ]; then
        [ -e "$path" ] ||
            fail "${label} was removed while process evidence was incomplete: ${path}"
        return 0
    fi
    [ ! -e "$path" ] || fail "${label} was not removed: ${path}"
}

