#!/bin/bash
# Inspection obstacle cases. Sourced by scripts/smoke-disk-cleanup.sh.
# shellcheck disable=SC2154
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
grep -Eq '^\[RESULT\] FAIL( |$)' "${tmp_dir}/run.log" >/dev/null ||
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
    if [ "$live_opaque" = true ]; then
        if HOME="$home_nopy" PATH="${home_nopy}/.local/bin:${nopy_bin}" \
            DOTFILES_DIR="$nopy_repo" \
            TOOL_INVENTORY="$nopy_inventory" \
            bash "$nopy_script" cleanup >"${tmp_dir}/nopy.log" 2>&1; then
            fail "no-python3 cleanup exited 0 while a same-uid process was unreadable"
        fi
        [ -e "${home_nopy}/.local/share/mise/installs/node/24.11.1" ] ||
            fail "no-python3 cleanup removed released Node despite unreadable process"
        grep -F 'unreadable process' "${tmp_dir}/nopy.log" >/dev/null ||
            fail "no-python3 cleanup did not name the unreadable process"
    else
        HOME="$home_nopy" PATH="${home_nopy}/.local/bin:${nopy_bin}" \
            DOTFILES_DIR="$nopy_repo" \
            TOOL_INVENTORY="$nopy_inventory" \
            bash "$nopy_script" cleanup >"${tmp_dir}/nopy.log" 2>&1 || {
            cat "${tmp_dir}/nopy.log" >&2
            fail "no-python3 /proc cleanup failed after holder process stopped"
        }
        [ ! -e "${home_nopy}/.local/share/mise/installs/node/24.11.1" ] ||
            fail "no-python3 /proc cleanup did not remove released old Node"
    fi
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
    # A same-uid sibling with an unreadable fd is missing evidence, so the
    # target is UNKNOWN. A readable sibling does not turn that into FREE.
    make_proc_entry(999901, restricted=True)
    out_a = run_check()
    assert out_a.startswith("UNKNOWN\t"), f"Case A failed: {out_a!r}"
    assert "unreadable process" in out_a, f"Case A failed: {out_a!r}"

    make_proc_entry(999902, restricted=False)
    out_b = run_check()
    assert out_b.startswith("UNKNOWN\t"), f"Case B failed: {out_b!r}"
    assert "unreadable process" in out_b, f"Case B failed: {out_b!r}"

    locked = os.path.join(proc_root, "999901")
    os.chmod(os.path.join(locked, "fd"), 0o700)
    os.chmod(os.path.join(locked, "maps"), 0o700)
    shutil.rmtree(locked)
    out_c = run_check()
    assert out_c == f"FREE\t{target}", f"Case C failed: {out_c!r}"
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

bash "${DOTFILES_DIR}/scripts/smoke-process-usage.sh"

echo "[INFO] disk space and old-version cleanup smoke test passed"
