#!/bin/bash
# In-use holder cases. Sourced by scripts/smoke-disk-cleanup.sh.
# shellcheck disable=SC2154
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
expect_old_gone "${home_inuse}/.local/share/claude/versions/2.1.330" \
    "unused old Claude Code"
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
grep -Eq '^\[RESULT\] FAIL( |$)' "${tmp_dir}/run.log" >/dev/null ||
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
if [ "$live_opaque" = true ]; then
    if run_public "$home_inuse" sync; then
        fail "follow-up sync exited 0 while a same-uid process was unreadable"
    fi
    [ -e "${home_inuse}/.local/share/mise/installs/node/24.11.1" ] ||
        fail "follow-up sync removed released Node despite unreadable process"
    grep -F 'unreadable process' "${tmp_dir}/run.log" >/dev/null ||
        fail "follow-up sync did not name the unreadable process"
else
    run_public "$home_inuse" sync || {
        cat "${tmp_dir}/run.log" >&2
        fail "follow-up sync after process exit failed"
    }
    [ ! -e "${home_inuse}/.local/share/mise/installs/node/24.11.1" ] ||
        fail "follow-up sync did not remove released old Node"
    grep -Fx '[CLEANUP] Removed old Node 24.11.1' "${tmp_dir}/run.log" >/dev/null ||
        fail "follow-up sync did not log removal of old Node"
    grep -Eq '^\[RESULT\] PASS( |$)' "${tmp_dir}/run.log" >/dev/null ||
        fail "follow-up sync omitted [RESULT] PASS"
fi
[ -x "${home_inuse}/.local/share/mise/installs/node/26.13.0/bin/node" ] ||
    fail "follow-up sync removed active Node"
[ ! -s "$action_log" ] ||
    fail "follow-up sync ran installers instead of cleanup only: $(cat "$action_log")"
[ ! -s "$download_log" ] ||
    fail "follow-up sync re-downloaded packages: $(cat "$download_log")"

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
if [ "$live_opaque" = true ]; then
    if run_public "$home_inuse" upgrade; then
        fail "follow-up upgrade exited 0 while a same-uid process was unreadable"
    fi
    [ -e "${home_inuse}/.local/share/claude/versions/2.1.331" ] ||
        fail "follow-up upgrade removed released Claude despite unreadable process"
    grep -F 'unreadable process' "${tmp_dir}/run.log" >/dev/null ||
        fail "follow-up upgrade did not name the unreadable process"
else
    run_public "$home_inuse" upgrade || {
        cat "${tmp_dir}/run.log" >&2
        fail "follow-up upgrade after Claude process exit failed"
    }
    [ ! -e "${home_inuse}/.local/share/claude/versions/2.1.331" ] ||
        fail "follow-up upgrade did not remove released old Claude 2.1.331"
fi
[ ! -s "$download_log" ] ||
    fail "follow-up upgrade re-downloaded already-current tools: $(cat "$download_log")"

