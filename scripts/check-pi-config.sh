#!/bin/bash
# Check Pi types, lint, and formatting. Install the locked development
# dependencies first when they are missing or do not match the lockfile.
set -euo pipefail

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pi_dir="${DOTFILES_DIR}/config/pi"
stamp="${pi_dir}/node_modules/.dotfiles-lock-sum"
# Real tools before mise shims, which fail under the scratch HOME below.
# shellcheck source=scripts/host-tools.sh
source "$DOTFILES_DIR/scripts/host-tools.sh"

lock_sum="$(cat "${pi_dir}/package.json" "${pi_dir}/package-lock.json" |
    cksum)"
if [ ! -f "$stamp" ] || [ "$(cat "$stamp")" != "$lock_sum" ]; then
    echo "[INFO] Installing Pi development dependencies from package-lock.json"
    npm --prefix "$pi_dir" ci --ignore-scripts --no-audit --no-fund
    printf '%s\n' "$lock_sum" >"$stamp"
fi

# Run typecheck, lint, and formatting in parallel.
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
bin_dir="${pi_dir}/node_modules/.bin"

# Exercise sync and export without installing packages or using live credentials.
(
    export HOME="$tmp_dir/home"
    source "$DOTFILES_DIR/scripts/agents/common.sh"
    source "$DOTFILES_DIR/scripts/agents/pi.sh"
    source "$DOTFILES_DIR/scripts/agents/mcp.sh"
    source "$DOTFILES_DIR/scripts/agents/export.sh"

    PI_SETTINGS_TEMPLATE="$tmp_dir/settings.json"
    printf '%s\n' '{"packages":["npm:plain",{"source":"npm:filtered","extensions":["+main.js"]}]}' >"$PI_SETTINGS_TEMPLATE"
    [ "$(pi_package_sources)" = $'npm:plain\nnpm:filtered' ]
    jq '.packages[1].source += "@1.0.0"' "$PI_SETTINGS_TEMPLATE" >"$tmp_dir/live.json"
    build_json_settings_candidate pi "$tmp_dir/live.json" "$PI_SETTINGS_TEMPLATE" "$tmp_dir/export.json"
    jq -e --slurpfile expected "$PI_SETTINGS_TEMPLATE" '. == $expected[0]' "$tmp_dir/export.json" >/dev/null

    export MCP_SERVERS="$DOTFILES_DIR/.agents/mcp-servers.json"
    mkdir -p "$HOME/.pi/agent"
    live="$HOME/.pi/agent/mcp.json"
    render_pi_mcp_config "$live" "$tmp_dir/first.json"
    jq -e '.mcpServers.telegram.env == null' "$tmp_dir/first.json" >/dev/null
    printf 'fixture' >"$HOME/.pi/agent/telegram-bot.session-string"
    printf '%s\n' '{"mcpServers":{"local":{"command":"/local/tool"},"telegram":{"enabled":false}}}' >"$live"
    render_pi_mcp_config "$live" "$tmp_dir/second.json"
    jq -e '.mcpServers | .local.command == "/local/tool" and
        .telegram.enabled == false and
        .telegram.env.TELEGRAM_SESSION_LOCK == "shared" and
        .telegram.env.TELEGRAM_SESSION_STRING == "!cat ~/.pi/agent/telegram-bot.session-string"
    ' "$tmp_dir/second.json" >/dev/null
    jq '.mcpServers.telegram.env.TELEGRAM_SESSION_STRING = "local"' "$live" >"$tmp_dir/local.json"
    mv "$tmp_dir/local.json" "$live"
    render_pi_mcp_config "$live" "$tmp_dir/third.json"
    jq -e '.mcpServers.telegram.env == {TELEGRAM_SESSION_STRING: "local"}' "$tmp_dir/third.json" >/dev/null

    # Existing bot sessions need one update, unless the user chose exclusive access.
    export AGENT_RUNTIMES=pi PI_MCP_CONFIG="$live" QUIET=false
    jq 'del(.mcpServers.telegram.env.TELEGRAM_SESSION_LOCK)' "$tmp_dir/second.json" >"$live"
    [[ "$(cmd_mcp_plan)" == UPDATE* ]]
    sync_pi_mcp_config
    cmp "$tmp_dir/second.json" "$live"
    [[ "$(cmd_mcp_plan)" == PASS* ]]
    jq '.mcpServers.telegram.env.TELEGRAM_SESSION_LOCK = "exclusive"' "$tmp_dir/second.json" >"$live"
    render_pi_mcp_config "$live" "$tmp_dir/exclusive.json"
    cmp "$live" "$tmp_dir/exclusive.json"
    [[ "$(cmd_mcp_plan)" == PASS* ]]
    printf '[]' >"$live"
    if render_pi_mcp_config "$live" "$tmp_dir/invalid.json" 2>/dev/null; then exit 1; fi
)

pids=()
labels=()
logs=()

run_check() {
    local label="$1"
    shift
    local idx="${#pids[@]}"
    local log_file="${tmp_dir}/${idx}.log"
    labels+=("$label")
    logs+=("$log_file")
    (
        cd "$DOTFILES_DIR"
        "$@"
    ) >"$log_file" 2>&1 &
    pids+=("$!")
}

run_check "tsc" "$bin_dir/tsc" --project "${pi_dir}/tsconfig.json" --noEmit
run_check "eslint" "$bin_dir/eslint" --config config/pi/eslint.config.mjs \
    config/pi/extensions config/pi/eslint.config.mjs
run_check "prettier" "$bin_dir/prettier" --check \
    'config/pi/*.{json,mjs}' '!config/pi/settings.json' \
    'config/pi/extensions/*.ts' 'config/pi/themes/*.json'

status=0
for ((i = 0; i < ${#pids[@]}; i++)); do
    rc=0
    wait "${pids[$i]}" || rc=$?
    if [ "$rc" -ne 0 ]; then
        [ "$status" -ne 0 ] || status="$rc"
        echo "[ERROR] Pi check '${labels[$i]}' failed (exit ${rc}):" >&2
        cat "${logs[$i]}" >&2
    elif [ -s "${logs[$i]}" ]; then
        cat "${logs[$i]}"
    fi
done
exit "$status"
