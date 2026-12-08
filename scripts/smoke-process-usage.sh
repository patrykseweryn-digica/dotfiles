#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSPECTOR="${DOTFILES_DIR}/scripts/process-usage.py"
# shellcheck source=scripts/disk-cleanup.sh
source "${DOTFILES_DIR}/scripts/disk-cleanup.sh"

failures=0
fail() {
    failures=$((failures + 1))
    printf '[ERROR] %s\n' "$*" >&2
}

hard_fail() {
    printf '[ERROR] %s\n' "$*" >&2
    exit 1
}
command -v python3 >/dev/null 2>&1 || hard_fail "python3 is required"
command -v ps >/dev/null 2>&1 || hard_fail "ps is required"
have_lsof=false
if command -v lsof >/dev/null 2>&1; then
    have_lsof=true
fi
if [ "$(uname -s)" != Linux ] && [ "${have_lsof}" = false ]; then
    hard_fail "lsof is required when /proc is unavailable"
fi
if [ "${have_lsof}" = false ]; then
    printf '[INFO] skipped lsof checks; lsof is absent\n'
fi

tmp="$(mktemp -d)"
sleeper_pid=""
cleanup() {
    if [ -n "${sleeper_pid}" ]; then
    kill -9 "${sleeper_pid}" 2>/dev/null || true
    wait "${sleeper_pid}" 2>/dev/null || true
    fi
    rm -rf "${tmp}"
}
trap cleanup EXIT

ver="${tmp}/versions/old-tool"
mkdir -p "${ver}/bin"
printf 'payload\n' >"${ver}/bin/tool"
cp /bin/bash "${ver}/bin/bash"

cat >"${tmp}/inspect.sh" <<'EOF'
#!/bin/bash
set -eu
exec 7<&- 2>/dev/null || true
cd /
target="${USAGE_TARGET:?}"
repo="${DOTFILES_DIR:?}"
result="${RESULT:?}"
# shellcheck source=scripts/disk-cleanup.sh
source "${repo}/scripts/disk-cleanup.sh"
python3 "${repo}/scripts/process-usage.py" --mode proc -- "${target}" >"${result}.py-proc"
python3 "${repo}/scripts/process-usage.py" --mode lsof -- "${target}" >"${result}.py-lsof"
disk_inspect_processes_proc_shell "${result}.sh-proc" "${target}"
disk_inspect_processes_lsof_shell "${result}.sh-lsof" "${target}"
{
    printf 'PARENT=%s\n' "${PPID}"
    printf 'py-proc\t%s\n' "$(cat "${result}.py-proc")"
    printf 'py-lsof\t%s\n' "$(cat "${result}.py-lsof")"
    printf 'sh-proc\t%s\n' "$(cat "${result}.sh-proc")"
    printf 'sh-lsof\t%s\n' "$(cat "${result}.sh-lsof")"
} >"${result}"
EOF

cat >"${tmp}/parent-fd.sh" <<'EOF'
#!/bin/bash
set -eu
exec 7<"${HOLD_FILE:?}"
cd /
bash "${CHILD:?}"
true
EOF

cat >"${tmp}/parent-cwd.sh" <<'EOF'
#!/bin/bash
set -eu
cd "${HOLD_DIR:?}"
bash "${CHILD:?}"
true
EOF

cat >"${tmp}/parent-exe.sh" <<'EOF'
#!/bin/bash
set -eu
cd /
exec -a toolholder "${COPIED_BASH:?}" -c 'bash "$1"; true' _ "${CHILD:?}"
EOF

cat >"${tmp}/parent-argv.sh" <<'EOF'
#!/bin/bash
set -eu
cd /
bash "${CHILD:?}"
true
EOF

export DOTFILES_DIR USAGE_TARGET="${ver}" CHILD="${tmp}/inspect.sh"

assert_mode() {
    result="$1"
    mode="$2"
    want="$3"
    pid="$4"
    if ! awk -F '\t' -v mode="${mode}" -v want="${want}" -v pid="${pid}" '
        $1 == mode {
            found = 1
            if ($2 != want) bad = 1
            if (want == "IN_USE" && index($0, "PID " pid) == 0) bad = 1
        }
        END { if (!found || bad) exit 1 }
    ' "${result}"; then
        got="$(awk -F '\t' -v mode="${mode}" '$1 == mode { print; }' "${result}")"
        fail "${mode} expected ${want} for parent ${pid}, got: ${got:-missing}"
    fi
}

assert_usage() {
    label="$1"
    result="$2"
    parent="$(awk -F= '$1 == "PARENT" { print $2; }' "${result}")"
    [ -n "${parent}" ] || fail "${label}: missing parent pid"
    printf '[INFO] %s parent=%s\n' "${label}" "${parent}"
    if [ "$(uname -s)" = Linux ]; then
        assert_mode "${result}" py-proc IN_USE "${parent}"
        assert_mode "${result}" sh-proc IN_USE "${parent}"
    fi
    if [ "${have_lsof}" = true ]; then
        assert_mode "${result}" py-lsof IN_USE "${parent}"
        assert_mode "${result}" sh-lsof IN_USE "${parent}"
    fi
}

run_holder() {
    label="$1"
    script="$2"
    shift 2
    result="${tmp}/result-${label}"
    export RESULT="${result}"
    bash "${script}" "$@"
    assert_usage "${label}" "${result}"
}

accept_self_argv() {
    label="$1"
    text="$2"
    case "${text}" in
    "FREE	"*)
        printf '[INFO] %s argv alone is FREE\n' "${label}"
        ;;
    "UNKNOWN	"*)
        printf '[INFO] %s argv alone is UNKNOWN\n' "${label}"
        ;;
    *) fail "${label} treated its own argv as usage: ${text}" ;;
    esac
}

if [ "${have_lsof}" = true ]; then
    self_out="${tmp}/self-lsof"
    disk_inspect_processes_lsof_shell "${self_out}" "${ver}"
    accept_self_argv "shell lsof" "$(cat "${self_out}")"
    accept_self_argv "python lsof" "$(python3 "${INSPECTOR}" --mode lsof -- "${ver}")"
fi
if [ "$(uname -s)" = Linux ]; then
    accept_self_argv "python proc" "$(python3 "${INSPECTOR}" --mode proc -- "${ver}")"
fi

export HOLD_FILE="${ver}/bin/tool"
run_holder fd "${tmp}/parent-fd.sh"
export HOLD_DIR="${ver}"
run_holder cwd "${tmp}/parent-cwd.sh"
if [ "$(uname -s)" = Linux ]; then
    export COPIED_BASH="${ver}/bin/bash"
    run_holder exe "${tmp}/parent-exe.sh"
fi
run_holder argv "${tmp}/parent-argv.sh" "${ver}"

python3 -c 'import time; time.sleep(60)' "${ver}" >/dev/null 2>&1 &
sleeper_pid=$!
sleep 0.2
kill -0 "${sleeper_pid}" 2>/dev/null || fail "argv sleeper exited early"
argv_ok=true
if [ "${have_lsof}" = true ]; then
    argv_py="$(python3 "${INSPECTOR}" --mode lsof -- "${ver}")"
    case "${argv_py}" in
    "IN_USE	"*"PID ${sleeper_pid}"*) ;;
    *)
        argv_ok=false
        fail "python lsof missed argv-only PID ${sleeper_pid}: ${argv_py}"
        ;;
    esac
    argv_out="${tmp}/argv-lsof"
    disk_inspect_processes_lsof_shell "${argv_out}" "${ver}"
    argv_sh="$(cat "${argv_out}")"
    case "${argv_sh}" in
    "IN_USE	"*"PID ${sleeper_pid}"*) ;;
    *)
        argv_ok=false
        fail "shell lsof missed argv-only PID ${sleeper_pid}: ${argv_sh}"
        ;;
    esac
elif [ "$(uname -s)" = Linux ]; then
    argv_proc="$(python3 "${INSPECTOR}" --mode proc -- "${ver}")"
    case "${argv_proc}" in
    "IN_USE	"*"PID ${sleeper_pid}"*) ;;
    *)
        argv_ok=false
        fail "python proc missed argv-only PID ${sleeper_pid}: ${argv_proc}"
        ;;
    esac
fi
if [ "${argv_ok}" = true ]; then
    printf '[INFO] argv-only process %s is IN_USE\n' "${sleeper_pid}"
fi
kill -9 "${sleeper_pid}" 2>/dev/null || true
wait "${sleeper_pid}" 2>/dev/null || true

assert_pid() {
    label="$1"
    mode="$2"
    text="$3"
    pid="$4"
    case "${text}" in
    "IN_USE	"*"PID ${pid}"*)
        printf '[INFO] %s %s sees PID %s\n' "${label}" "${mode}" "${pid}"
        ;;
    *)
        fail "${label} ${mode} expected IN_USE PID ${pid}, got: ${text}"
        ;;
    esac
}

if [ "$(uname -s)" = Linux ]; then
    unused="${tmp}/unused-dir"
    mkdir -p "${unused}"
    unused_err="${tmp}/unused.err"
    unused_out="$(python3 "${INSPECTOR}" --mode proc -- "${unused}" 2>"${unused_err}")"
    case "${unused_out}" in
    "FREE	${unused}" | "UNKNOWN	${unused}	"*)
        printf '[INFO] fresh directory is %s\n' "${unused_out%%	*}"
        ;;
    *) fail "unreadable process blocked an unused directory: ${unused_out}" ;;
    esac
    if grep -F 'unreadable process' "${unused_err}" >/dev/null; then
        printf '[INFO] warned about an unreadable process\n'
    else
        printf '[INFO] no unreadable process on this host\n'
    fi

    # Zombie processes release exe/cwd/fd/maps and must not block cleanup as unreadable.
    zombie_out="${tmp}/zombie.report"
    if ! python3 - "${INSPECTOR}" "${DOTFILES_DIR}/scripts/disk-cleanup.sh" "${unused}" "${tmp}/zombie.sh.out" "${tmp}/zombie.sh.err" >"${zombie_out}" <<'PY'
import subprocess, sys, time
inspector, cleanup_sh, target, sh_out, sh_err = sys.argv[1:6]
child = subprocess.Popen(["/bin/true"])
zombie_pid = child.pid
deadline = time.monotonic() + 5.0
while time.monotonic() < deadline:
    try:
        with open(f"/proc/{zombie_pid}/status", encoding="utf-8", errors="replace") as fh:
            if any(line.startswith("State:") and "Z" in line.split(":", 1)[1] for line in fh):
                break
    except OSError:
        break
    time.sleep(0.02)
try:
    py_res = subprocess.run(
        [sys.executable, inspector, "--mode", "proc", "--", target],
        capture_output=True,
        text=True,
        check=True,
    )
    sh_res = subprocess.run(
        [
            "bash",
            "-eu",
            "-c",
            'source "$1"; disk_inspect_processes_proc_shell "$2" "$3"',
            "_",
            cleanup_sh,
            sh_out,
            target,
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    with open(sh_err, "w", encoding="utf-8") as fh:
        fh.write(sh_res.stderr)
    with open(sh_out, encoding="utf-8") as fh:
        sh_stdout = fh.read()
    needle = f"PID {zombie_pid})"
    errors = []
    if needle in py_res.stdout or needle in py_res.stderr:
        errors.append(f"py-proc flagged zombie {zombie_pid}: out={py_res.stdout!r} err={py_res.stderr!r}")
    if needle in sh_stdout or needle in sh_res.stderr:
        errors.append(f"sh-proc flagged zombie {zombie_pid}: out={sh_stdout!r} err={sh_res.stderr!r}")
    if errors:
        print("\n".join(errors))
        raise SystemExit(1)
    print(f"OK zombie_pid={zombie_pid}")
finally:
    child.wait()
PY
    then
        fail "zombie process check failed: $(cat "${zombie_out}")"
    else
        printf '[INFO] zombie process ignored (%s)\n' "$(cat "${zombie_out}")"
    fi

    bash -c 'sleep 30; echo "'"${ver}"'/bin/tool"' >/dev/null 2>&1 &
    embedded_pid=$!
    sleep 0.2
    embedded_proc="$(python3 "${INSPECTOR}" --mode proc -- "${ver}")"
    assert_pid embedded py-proc "${embedded_proc}" "${embedded_pid}"
    if [ "${have_lsof}" = true ]; then
        embedded_lsof="$(python3 "${INSPECTOR}" --mode lsof -- "${ver}")"
        assert_pid embedded py-lsof "${embedded_lsof}" "${embedded_pid}"
    fi
    kill "${embedded_pid}" 2>/dev/null || true
    wait "${embedded_pid}" 2>/dev/null || true

    PATH="${ver}/bin:${PATH}" /bin/sleep 30 &
    path_pid=$!
    sleep 0.2
    path_proc="$(python3 "${INSPECTOR}" --mode proc -- "${ver}")"
    assert_pid pathenv py-proc "${path_proc}" "${path_pid}"
    kill "${path_pid}" 2>/dev/null || true
    wait "${path_pid}" 2>/dev/null || true

    other="${tmp}/other-dir"
    mkdir -p "${other}"
    HOLD="${ver}/bin/tool" python3 -c 'import os,ctypes,time; os.open(os.environ["HOLD"], os.O_RDONLY); ctypes.CDLL("libc.so.6").prctl(4,0,0,0,0); time.sleep(30)' &
    hidden_pid=$!
    sleep 0.2
    hidden_py="${tmp}/hidden.py"
    python3 "${INSPECTOR}" --mode proc -- "${ver}" "${other}" >"${hidden_py}"
    hidden_py_ver="$(awk -F '\t' -v path="${ver}" '$2 == path { print; exit }' "${hidden_py}")"
    case "${hidden_py_ver}" in
    "FREE	${ver}")
        fail "python proc reported non-dumpable holder FREE: ${hidden_py_ver}"
        ;;
    "UNKNOWN	${ver}	"*)
        printf '[INFO] python proc non-dumpable holder is UNKNOWN\n'
        ;;
    *) fail "python proc non-dumpable holder: ${hidden_py_ver}" ;;
    esac
    hidden_out="${tmp}/hidden.shell"
    disk_inspect_processes_proc_shell "${hidden_out}" "${ver}" "${other}"
    hidden_ver="$(awk -F '\t' -v path="${ver}" '$2 == path { print; exit }' "${hidden_out}")"
    hidden_other="$(awk -F '\t' -v path="${other}" '$2 == path { print; exit }' "${hidden_out}")"
    case "${hidden_ver}" in
    "FREE	${ver}")
        fail "shell proc reported non-dumpable holder FREE: ${hidden_ver}"
        ;;
    "UNKNOWN	${ver}	"*)
        printf '[INFO] shell proc non-dumpable holder is UNKNOWN\n'
        ;;
    *) fail "shell proc non-dumpable holder: ${hidden_ver}" ;;
    esac
    case "${hidden_other}" in
    "FREE	${other}" | "UNKNOWN	${other}	"*)
        printf '[INFO] unrelated directory is %s\n' "${hidden_other%%	*}"
        ;;
    *) fail "non-dumpable holder blocked an unrelated directory: ${hidden_other}" ;;
    esac
    if sudo -n true >/dev/null 2>&1; then
        root_out="${tmp}/hidden.root"
        sudo -n bash -c 'source "$1"; disk_inspect_processes_proc_shell "$2" "$3" "$4"' \
            _ "${DOTFILES_DIR}/scripts/disk-cleanup.sh" "${root_out}" "${ver}" "${other}"
        root_ver="$(awk -F '\t' -v path="${ver}" '$2 == path { print; exit }' "${root_out}")"
        case "${root_ver}" in
        "IN_USE	${ver}	"*"PID ${hidden_pid}"*)
            printf '[INFO] root shell proc sees non-dumpable holder %s\n' "${hidden_pid}"
            ;;
        *) fail "root shell proc missed non-dumpable holder: ${root_ver}" ;;
        esac
    fi
    kill "${hidden_pid}" 2>/dev/null || true
    wait "${hidden_pid}" 2>/dev/null || true

    if sudo -n -u nobody true >/dev/null 2>&1; then
        chmod a+rx "${tmp}"
        chmod -R a+rX "${ver}"
        sudo -n -u nobody env HOLD="${ver}/bin/tool" python3 -c 'import os,time; os.open(os.environ["HOLD"], os.O_RDONLY); time.sleep(30)' >/dev/null 2>&1 &
        sleep 0.8
        nobody_pid=$(ps -u nobody -o pid=,args= | awk '/python3/ { print $1; exit }')
        if [ -n "${nobody_pid}" ]; then
            nobody_out="${tmp}/nobody.proc"
            cat >"${tmp}/as-root.sh" <<EOF
#!/bin/bash
exec python3 "${INSPECTOR}" --mode proc -- "${ver}" "${other}"
EOF
            chmod a+rx "${tmp}/as-root.sh"
            # shellcheck disable=SC2024
            sudo -n "${tmp}/as-root.sh" >"${nobody_out}"
            nobody_ver="$(awk -F '\t' -v path="${ver}" '$2 == path { print; exit }' "${nobody_out}")"
            nobody_other="$(awk -F '\t' -v path="${other}" '$2 == path { print; exit }' "${nobody_out}")"
            case "${nobody_ver}" in
            "IN_USE	${ver}	"*python3*)
                printf '[INFO] root sees nobody open file %s\n' "${nobody_pid}"
                ;;
            *) fail "root missed nobody open file: ${nobody_ver}" ;;
            esac
            case "${nobody_other}" in
            "FREE	${other}") ;;
            *) fail "nobody open file blocked an unrelated directory: ${nobody_other}" ;;
            esac
            kill "${nobody_pid}" 2>/dev/null || true
            wait "${nobody_pid}" 2>/dev/null || true
        else
            printf '[INFO] skipped other-uid check; nobody process did not start\n'
        fi
    else
        printf '[INFO] skipped other-uid check; sudo -n -u nobody is unavailable\n'
    fi
fi

if [ "${failures}" -ne 0 ]; then
    printf '[ERROR] process usage smoke test failed (%s)\n' "${failures}" >&2
    exit 1
fi
printf '[INFO] process usage smoke test passed\n'
