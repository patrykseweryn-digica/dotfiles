#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPERATION_LIB="${DOTFILES_DIR}/scripts/operation.sh"

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

# A GNU timeout stand-in proves the limit does not depend on it.
fake_bin="${tmp_dir}/fake-bin"
mkdir -p "$fake_bin"
printf '#!/bin/sh\nexit 99\n' >"${fake_bin}/timeout"
chmod +x "${fake_bin}/timeout"

run_case() {
    local case_dir="$1" name="$2" path="$3"
    shift 3
    : >"$DOTFILES_OPERATION_FAILURES"
    status=0
    # Real callers run with errexit and nounset.
    PATH="$path" bash -c '
        set -eu
        source "$1"
        shift
        operation_run "$@"
    ' operation-smoke "$OPERATION_LIB" "$@" \
        >"${case_dir}/${name}.out" 2>"${case_dir}/${name}.err" || status=$?
}

expect_line() {
    local case_dir="$1" name="$2" text="$3"
    grep -F -- "$text" "${case_dir}/${name}.err" >/dev/null ||
        fail "$name report omitted: $text"
}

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

hang_case() {
    local name="$1" path="$2"
    local case_dir="${tmp_dir}/${name}"
    mkdir -p "$case_dir"
    export DOTFILES_OPERATION_LOG="${case_dir}/sync.log"
    export DOTFILES_OPERATION_FAILURES="${case_dir}/failures.tsv"
    DOTFILES_OPERATION_TIMEOUT=1 run_case "$case_dir" "$name" "$path" \
        "skills example/agent-skills" "stage skills" fetch -- \
        bash -c '
            echo $$ >"$1/parent.pid"
            sleep 300 &
            echo $! >"$1/child.pid"
            echo "Cloning into staging" >&2
            wait
        ' hang "$case_dir"
    [ "$status" -eq 124 ] || fail "$name returned $status, expected 124"
    assert_stopped "${case_dir}/parent.pid"
    assert_stopped "${case_dir}/child.pid"
    expect_line "$case_dir" "$name" "[ERROR] skills example/agent-skills: stage skills failed"
    expect_line "$case_dir" "$name" "cause: timed out after 1 s"
    expect_line "$case_dir" "$name" "exit: 124"
    expect_line "$case_dir" "$name" "Cloning into staging"
    expect_line "$case_dir" "$name" "next: Check the network connection, then run: just sync"
    expect_line "$case_dir" "$name" "log: ${DOTFILES_OPERATION_LOG}"
    grep -F "Cloning into staging" "$DOTFILES_OPERATION_LOG" >/dev/null ||
        fail "$name tool output missing from log"
    [ "$(wc -l <"$DOTFILES_OPERATION_FAILURES")" -eq 1 ] ||
        fail "$name did not record exactly one failure"
    awk -F '\t' '$1 == "skills example/agent-skills" &&
        $2 == "stage skills" && $3 ~ /^timed out after 1 s/ &&
        $4 == 124 && $5 ~ /^Check the network/' \
        "$DOTFILES_OPERATION_FAILURES" | grep . >/dev/null ||
        fail "$name failure record is incomplete"
}

case_quick_modes() {
    local case_dir="${tmp_dir}/quick"
    mkdir -p "$case_dir"
    export DOTFILES_OPERATION_LOG="${case_dir}/sync.log"
    export DOTFILES_OPERATION_FAILURES="${case_dir}/failures.tsv"

    run_case "$case_dir" dns "$PATH" "dotfiles repo" "fetch upstream" fetch -- \
        bash -c 'echo "fatal: unable to access: Could not resolve host: github.com" >&2
                 exit 128'
    [ "$status" -eq 128 ] || fail "dns returned $status, expected 128"
    expect_line "$case_dir" dns "[ERROR] dotfiles repo: fetch upstream failed"
    expect_line "$case_dir" dns "cause: DNS lookup failed"
    expect_line "$case_dir" dns "exit: 128"
    expect_line "$case_dir" dns "Could not resolve host: github.com"

    run_case "$case_dir" unknown "$PATH" "Pi packages" "update extensions" install -- \
        bash -c 'echo "something odd" >&2; exit 3'
    [ "$status" -eq 3 ] || fail "unknown returned $status, expected 3"
    expect_line "$case_dir" unknown "cause: unknown cause"
    expect_line "$case_dir" unknown "exit: 3"
    expect_line "$case_dir" unknown "next: Read the tool output in the log: ${DOTFILES_OPERATION_LOG}"

    run_case "$case_dir" value "$PATH" "claude-code" "resolve latest version" query \
        --stdout -- bash -c 'echo 2.1.0; echo "npm notice" >&2'
    [ "$status" -eq 0 ] || fail "value returned $status"
    [ "$(cat "${case_dir}/value.out")" = 2.1.0 ] ||
        fail "--stdout did not pass the value through"
    [ ! -s "${case_dir}/value.err" ] || fail "successful operation wrote a report"
    [ ! -s "$DOTFILES_OPERATION_FAILURES" ] || fail "success recorded a failure"
    grep -F "npm notice" "$DOTFILES_OPERATION_LOG" >/dev/null ||
        fail "stderr of a successful operation missing from log"

    run_case "$case_dir" optional "$PATH" "tldr pages" "update cache" fetch --optional -- \
        bash -c 'echo "cache offline" >&2; exit 4'
    [ "$status" -eq 4 ] || fail "optional returned $status, expected 4"
    [ ! -s "${case_dir}/optional.err" ] || fail "optional failure wrote a report"
    [ ! -s "$DOTFILES_OPERATION_FAILURES" ] ||
        fail "optional failure was recorded as a sync problem"

    run_case "$case_dir" quiet "$PATH" "core tools" "upgrade" install -- \
        bash -c 'echo "installer progress"'
    [ "$status" -eq 0 ] || fail "quiet returned $status"
    [ ! -s "${case_dir}/quiet.out" ] || fail "tool output reached the terminal"
    grep -F "installer progress" "$DOTFILES_OPERATION_LOG" >/dev/null ||
        fail "tool stdout missing from log"
}

case_fast_no_ps() {
    local case_dir="${tmp_dir}/fast"
    mkdir -p "$case_dir"
    export DOTFILES_OPERATION_LOG="${case_dir}/sync.log"
    export DOTFILES_OPERATION_FAILURES="${case_dir}/failures.tsv"
    # A quick success must not scan the process table or leave its watchdog.
    # The sleep spy keeps its PID through exec. Extend a watchdog sleep so a
    # leaked process cannot disappear while operation_run writes its log.
    local real_sleep spy_bin
    real_sleep="$(command -v sleep)"
    spy_bin="${case_dir}/spy-bin"
    mkdir -p "$spy_bin"
    printf '#!/bin/sh\necho "$*" >>"%s/ps-calls"\n' "$case_dir" >"${spy_bin}/ps"
    printf '#!/bin/sh\necho $$ >"%s/sleep.pid"\nexec %s 300\n' \
        "$case_dir" "$real_sleep" >"${spy_bin}/sleep"
    chmod +x "${spy_bin}/ps" "${spy_bin}/sleep"
    run_case "$case_dir" fast "${spy_bin}:${PATH}" "core tools" "check" query -- \
        "$real_sleep" 0.3
    [ "$status" -eq 0 ] || fail "fast returned $status"
    [ ! -e "${case_dir}/ps-calls" ] || fail "successful operation listed processes"
    if [ -s "${case_dir}/sleep.pid" ]; then
        assert_stopped "${case_dir}/sleep.pid"
    fi
}

case_burst() {
    local case_dir="${tmp_dir}/burst"
    mkdir -p "$case_dir"
    export DOTFILES_OPERATION_LOG="${case_dir}/sync.log"
    export DOTFILES_OPERATION_FAILURES="${case_dir}/failures.tsv"
    # Bash 3.2 (macOS) could delay or lose the TERM that cancels the watchdog of a
    # quick success, so the operation waited for its whole limit. Concurrent
    # calls, as under prek, widen that window.
    local burst_started=$SECONDS
    local burst_pids=() pid
    for _ in 1 2 3 4; do
        DOTFILES_OPERATION_TIMEOUT=10 bash -c '
            set -eu
            source "$1"
            for ((i = 0; i < 25; i++)); do
                operation_run "core tools" check query -- true
            done
        ' operation-smoke "$OPERATION_LIB" &
        burst_pids+=("$!")
    done
    for pid in "${burst_pids[@]}"; do
        wait "$pid" || fail "a quick operation failed"
    done
    [ $((SECONDS - burst_started)) -lt 10 ] ||
        fail "a quick success waited for its time limit"
}

case_clean_and_ui() {
    local case_dir="${tmp_dir}/clean-ui"
    mkdir -p "$case_dir"
    export DOTFILES_OPERATION_LOG="${case_dir}/sync.log"
    export DOTFILES_OPERATION_FAILURES="${case_dir}/failures.tsv"

    local raw="${case_dir}/raw.txt"
    printf 'plain\nspin1\rspin2\rfinal\nerased\r\033[2K\n\033[32mcolored\033[0m \033]0;title\007ok\nab\bc\nAuthorization: Bearer topsecret123456\nGH_TOKEN=ghp_1234567890abcdef123456\n"api_key": "mysecretkey999"\n' >"$raw"

    local cleaned="${case_dir}/cleaned.txt"
    bash -c '
        set -eu
        source "$1"
        operation_clean_output "$2" >"$3"
        operation_log_phase "demo phase" 0 3 "$2"
    ' operation-smoke "$OPERATION_LIB" "$raw" "$cleaned"

    if grep -q $'\r' "$cleaned" || grep -q $'\033' "$cleaned"; then
        fail "operation_clean_output left CR or ANSI in cleaned output"
    fi
    if grep -qE 'spin1|spin2|erased|topsecret123456|ghp_1234567890abcdef123456|mysecretkey999' "$cleaned"; then
        fail "operation_clean_output left spinner frames or secrets: $(cat "$cleaned")"
    fi
    grep -Fx 'final' "$cleaned" >/dev/null || fail "operation_clean_output dropped CR final text"
    grep -Fx 'colored ok' "$cleaned" >/dev/null || fail "operation_clean_output dropped ANSI-stripped text"
    grep -Fx 'ac' "$cleaned" >/dev/null || fail "operation_clean_output failed backspace collapse"
    grep -Fx 'Authorization: [REDACTED]' "$cleaned" >/dev/null ||
        fail "operation_clean_output did not redact Authorization header"

    if grep -q $'\r' "$DOTFILES_OPERATION_LOG" || grep -q $'\033' "$DOTFILES_OPERATION_LOG"; then
        fail "operation_log_phase wrote CR or ANSI to log"
    fi
    grep -F 'phase demo phase (exit 0, 3 s)' "$DOTFILES_OPERATION_LOG" >/dev/null ||
        fail "operation_log_phase omitted phase duration"
    if grep -qE 'topsecret123456|ghp_1234567890abcdef123456|mysecretkey999' "$DOTFILES_OPERATION_LOG"; then
        fail "operation_log_phase leaked secrets to log"
    fi

    bash -c '
        set -eu
        source "$1"
        [ "$(operation_format_duration 0)" = "0s" ]
        [ "$(operation_format_duration 59)" = "59s" ]
        [ "$(operation_format_duration 65)" = "1m 5s" ]
        [ "$(operation_format_duration 3723)" = "1h 2m 3s" ]
        [ "$(operation_truncate "short" 10)" = "short" ]
        [ "$(operation_truncate "abcdefghijkl" 8)" = "abcde..." ]
        OPERATION_UI_TTY=true
        OPERATION_UI_COLS=80
        out="$(operation_wrap_print "[PROBLEM] " "[PROBLEM] " \
            "extremely-long-element-name-for-80-column-wrapping-verification-test@marketplace: install plugin - timed out after 120 s (exit 124)" "  ")"
        while IFS= read -r line; do
            [ "${#line}" -le 80 ] || exit 1
        done <<<"$out"
    ' operation-smoke "$OPERATION_LIB" || fail "duration/truncate/wrap helper check failed"
}

# Run the timeout, no-ps, fast, quick, burst, and clean-ui scenarios concurrently.
pids=()
labels=()
logs=()
start_job() {
    local label="$1"
    shift
    local idx="${#pids[@]}"
    local log_file="${tmp_dir}/job-${idx}.log"
    labels+=("$label")
    logs+=("$log_file")
    (
        "$@"
    ) >"$log_file" 2>&1 &
    pids+=("$!")
}

start_job "hang" hang_case hang "${fake_bin}:${PATH}"
if [ -r /proc/self/stat ]; then
    no_ps_bin="${tmp_dir}/no-ps-bin"
    mkdir -p "$no_ps_bin"
    for command_name in bash sh sleep cat mktemp mkfifo awk tail sed rm tr \
        mkdir wc date grep dirname; do
        ln -s "$(command -v "$command_name")" "${no_ps_bin}/${command_name}"
    done
    start_job "hang-no-ps" hang_case hang-no-ps "$no_ps_bin"
fi
start_job "quick-modes" case_quick_modes
start_job "fast-no-ps" case_fast_no_ps
start_job "burst" case_burst
start_job "clean-ui" case_clean_and_ui

rc_all=0
for ((i = 0; i < ${#pids[@]}; i++)); do
    rc=0
    wait "${pids[$i]}" || rc=$?
    if [ "$rc" -ne 0 ]; then
        [ "$rc_all" -ne 0 ] || rc_all="$rc"
        echo "[ERROR] operation-smoke '${labels[$i]}' failed (exit ${rc}):" >&2
        cat "${logs[$i]}" >&2
    fi
done
[ "$rc_all" -eq 0 ] || exit "$rc_all"

echo "[INFO] operation smoke test passed"
