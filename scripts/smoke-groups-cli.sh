#!/bin/bash
# Verify group CLI commands (`groups`, `enable`, `disable`), the full-screen
# curses picker (save, cancel, no-TTY), invalid group commands, and
# first-install selection (.env.example, TTY picker, non-TTY required-only).
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${DOTFILES_DIR}/scripts/host-tools.sh"

# Hook-local Git state must not redirect fixture repositories.
# shellcheck disable=SC2046
unset $(git -C "$DOTFILES_DIR" rev-parse --local-env-vars)
unset DOTFILES_FIRSTMATE_HOME CODEX_HOME CLAUDE_SETTINGS_FILE

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

MAKE_BIN="$(command -v make)"
PYTHON_BIN="$(command -v python3)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
set_smoke_base_path "$tmp_dir"
stub_dir="${tmp_dir}/stubs"
fixture_dir="${tmp_dir}/fixture"
mkdir -p "$stub_dir" "${fixture_dir}/scripts"

for command_name in npm curl gh; do
    cat >"${stub_dir}/${command_name}" <<'STUB'
#!/bin/bash
if [ "$(basename "$0")" = gh ] && [ "${1:-}" = dash ] &&
    [ "${2:-}" = --version ]; then
    echo "gh-dash 4.0.0"
    exit 0
fi
printf 'network %s %s\n' "$(basename "$0")" "$*" >>"$CALLS_LOG"
exit 99
STUB
    chmod +x "${stub_dir}/${command_name}"
done

cp "${DOTFILES_DIR}/Makefile" "${fixture_dir}/Makefile"
cp "${DOTFILES_DIR}/justfile" "${fixture_dir}/justfile"
for script in groups.sh managed-links.sh install-tree.py; do
    ln -s "${DOTFILES_DIR}/scripts/${script}" \
        "${fixture_dir}/scripts/${script}"
done
cat >"${fixture_dir}/install.sh" <<'STUB'
#!/bin/bash
set -eu
source "$GROUPS_TEST_REPO/install.sh"
step() { printf 'step %s\n' "$1" >>"$CALLS_LOG"; }
setup_repo_git() { :; }
install_uv() { step uv; }
install_zsh() { step zsh; }
install_oh_my_zsh() { step oh-my-zsh; }
install_tools() { step cli-tools; }
install_fonts() { step fonts; }
install_node() { step node; }
activate_node() { step node-activation; }
install_developer_tools() { step developer-tools; }
install_terminal_colors() { step terminal-colors; }
install_macos_apps() { step macos-apps; }
install_tmux_plugins() { step tmux-plugins; }
setup_firstmate() { step firstmate; }
configure_agent_apps() { step agent-apps; }
sync_agent_config() { step agent-config; }
main
STUB
chmod +x "${fixture_dir}/install.sh"

# Run a command inside a real pseudo-terminal, driving the curses picker.
cat >"${tmp_dir}/pty-picker.py" <<'PY'
import fcntl
import os
import pty
import re
import select
import struct
import subprocess
import sys
import termios
import time

ANSI_RE = re.compile(r"\x1b(?:\[[0-9;?]*[A-Za-z]|\([A-Za-z0-9]|[@-Z\\-_])")
KEYS = {
    "UP": b"\x1b[A",
    "DOWN": b"\x1b[B",
    "RIGHT": b"\x1b[C",
    "LEFT": b"\x1b[D",
    "SPACE": b" ",
    "ENTER": b"\r",
    "Q": b"q",
    "CTRL_C": b"\x03",
}

log_path = sys.argv[1]
steps = [KEYS[name] for name in sys.argv[2].split(",") if name]
cmd = sys.argv[3:]

master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 110, 0, 0))
env = dict(os.environ, TERM="xterm-256color")
proc = subprocess.Popen(
    cmd, stdin=slave, stdout=slave, stderr=slave, env=env, close_fds=True
)
os.close(slave)
buf = bytearray()


def drain(wait_s: float) -> None:
    deadline = time.monotonic() + wait_s
    while time.monotonic() < deadline:
        ready, _, _ = select.select([master], [], [], 0.02)
        if ready:
            try:
                chunk = os.read(master, 8192)
            except OSError:
                break
            if not chunk:
                break
            buf.extend(chunk)
        elif proc.poll() is not None:
            break


deadline = time.monotonic() + 10.0
while (
    time.monotonic() < deadline
    and b"Install tree -" not in buf
    and proc.poll() is None
):
    drain(0.05)
for key in steps:
    if proc.poll() is not None:
        break
    os.write(master, key)
    drain(0.08)
deadline = time.monotonic() + 10.0
while proc.poll() is None and time.monotonic() < deadline:
    drain(0.05)
drain(0.05)
os.close(master)
rc = proc.wait(timeout=5)
text = ANSI_RE.sub("", buf.decode("utf-8", errors="replace")).replace("\r", "")
with open(log_path, "w", encoding="utf-8") as fh:
    fh.write(text)
sys.exit(rc)
PY

write_env() {
    local file="$1"
    shift
    printf '%s\n' 'EMAIL=test@example.com' 'WORK_EMAIL=work@example.com' \
        'EDITOR=vim' "$@" >"$file"
}

expect_log_file() {
    grep -F -- "$2" "$1" >/dev/null ||
        fail "$3 (missing '$2' in $1)"
}

reject_log_file() {
    if grep -F -- "$2" "$1" >/dev/null; then
        fail "$3 (unexpected '$2' in $1)"
    fi
}

group_lines_of() {
    grep -E '^[[:space:]]*(export[[:space:]]+)?DOTFILES_(GROUPS|SELECTION)=' "$1"
}

expect_row_in() {
    grep -Ex "    $2" "$1" >/dev/null ||
        fail "make groups has no row '$2' for $3"
}

run_group_cmd_in() {
    local home="$1" env_file="$2" calls="$3" log="$4"
    shift 4
    HOME="$home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE=command \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$env_file" \
        DOTFILES_SCREEN="${DOTFILES_SCREEN:-yes}" \
        DOTFILES_SKIP_SSH=true \
        "$MAKE_BIN" --no-print-directory -C "$fixture_dir" "$@" \
        </dev/null >"$log" 2>&1
}

run_pty_in() {
    local home="$1" env_file="$2" calls="$3" log="$4" keys="$5" runner="$6"
    shift 6
    local -a cmd
    if [ "$runner" = public ]; then
        public_recipe_command "$fixture_dir"
        cmd=("${PUBLIC_RECIPE[@]}" "$@")
    elif [ "$runner" = direct ]; then
        cmd=("${fixture_dir}/install.sh")
    else
        cmd=("$MAKE_BIN" --no-print-directory -C "$fixture_dir" "$@")
    fi
    HOME="$home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE=command \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$env_file" \
        DOTFILES_PLATFORM="${DOTFILES_PLATFORM:-linux}" \
        DOTFILES_SCREEN="${DOTFILES_SCREEN:-yes}" \
        HAS_SUDO="${HAS_SUDO:-false}" \
        DOTFILES_SKIP_SSH=true \
        "$PYTHON_BIN" "${tmp_dir}/pty-picker.py" "$log" "$keys" "${cmd[@]}"
}

case_groups_show_and_rules() {
    local cdir="${tmp_dir}/groups-show"
    local home="${cdir}/home"
    local group_env="${cdir}/group.env"
    local calls="${cdir}/calls.log"
    local log="${cdir}/group.log"
    mkdir -p "$home"
    : >"$calls"

    # Without a setting, groups shows the translated selection and writes nothing.
    write_env "$group_env"
    cp "$group_env" "${cdir}/before.env"
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" groups ||
        fail "make groups failed without a setting"
    expect_log_file "$log" 'Install tree - ' "make groups printed no title"
    local row
    for row in '✓ shell +[0-9]+ of [0-9]+ +required' '○ agents +0 of [0-9]+ +AI agents' \
        '○ apps +0 of [0-9]+ +Applications' '✓   work/identity +Employer.*'; do
        expect_row_in "$log" "$row" "no setting"
    done
    expect_log_file "$log" '[INFO] no DOTFILES_GROUPS setting migrates on the next install or sync to:' \
        "make groups did not announce the migration"
    cmp -s "$group_env" "${cdir}/before.env" || fail "make groups wrote the env file"
    echo "[INFO] groups: the tree shows the translated old setting"

    # Selection rules: a branch selects its descendants, an exclusion removes
    # one, and the most specific path wins.
    write_env "$group_env" 'DOTFILES_SELECTION=agents'
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" groups ||
        fail "make groups failed for a branch"
    expect_row_in "$log" '✓ agents +[0-9]+ of [0-9]+ +AI agents' "a selected branch"
    write_env "$group_env" 'DOTFILES_SELECTION=agents,-agents/mcp/exa'
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" groups ||
        fail "make groups failed for an exclusion"
    for row in '~ agents .*' '~   agents/mcp .*' '○     agents/mcp/exa +exa' \
        '✓     agents/mcp/playwright +playwright' '✓   agents/tools .*'; do
        expect_row_in "$log" "$row" "an exclusion"
    done
    write_env "$group_env" 'DOTFILES_SELECTION=agents,-agents/mcp,agents/mcp/exa'
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" groups ||
        fail "make groups failed for a nested selection"
    for row in '~   agents/mcp .*' '✓     agents/mcp/exa +exa' \
        '○     agents/mcp/playwright +playwright'; do
        expect_row_in "$log" "$row" "the most specific path"
    done
    # A condition the machine does not meet, and a dependency that is not
    # selected, name their reason.
    write_env "$group_env" 'DOTFILES_SELECTION=editors/vscode'
    DOTFILES_SCREEN=no DOTFILES_PLATFORM=linux \
        run_group_cmd_in "$home" "$group_env" "$calls" "$log" groups ||
        fail "make groups failed without a screen"
    expect_row_in "$log" '!   shell/terminal +[0-9]+ of [0-9]+ +needs a screen' "no screen"
    DOTFILES_SCREEN=yes DOTFILES_PLATFORM=linux \
        run_group_cmd_in "$home" "$group_env" "$calls" "$log" groups ||
        fail "make groups failed with a screen"
    expect_row_in "$log" '!     editors/vscode/extensions +requires apps/dev/vscode' \
        "a missing dependency"
    expect_row_in "$log" '!     shell/terminal/ghostty +macOS only' "another platform"
    echo "[INFO] groups: branch, exclusion and most specific path resolve"
}

case_enable_disable_cli() {
    local cdir="${tmp_dir}/enable-disable"
    local home="${cdir}/home"
    local group_env="${cdir}/group.env"
    local calls="${cdir}/calls.log"
    local log="${cdir}/group.log"
    mkdir -p "$home"

    # The first old group line keeps its position; other lines stay unchanged.
    printf '%s\n' 'EMAIL=test@example.com' '# Install groups' 'DOTFILES_GROUPS=' \
        'WORK_EMAIL=work@example.com' 'EDITOR=vim' >"$group_env"
    : >"$calls"
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" enable path=agents || {
        cat "$log" >&2
        fail "make enable agents failed"
    }
    [ "$(sed -n 3p "$group_env")" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,agents,work/identity' ] ||
        fail "make enable agents did not migrate and replace the setting in place"
    [ "$(sed -n '1,2p;4,5p' "$group_env")" = "$(printf '%s\n' \
        'EMAIL=test@example.com' '# Install groups' \
        'WORK_EMAIL=work@example.com' 'EDITOR=vim')" ] ||
        fail "make enable changed other env lines"
    expect_log_file "$log" '[INFO] Migrated no DOTFILES_GROUPS setting to DOTFILES_SELECTION=dev/lint,dev/hooks,work/identity' \
        "make enable did not print the migration"
    grep -Fx 'step agent-config' "$calls" >/dev/null ||
        fail "make enable agents did not install the agents group"
    grep -Fx 'step macos-apps' "$calls" >/dev/null &&
        fail "make enable agents installed the apps group"
    echo "[INFO] enable: agents is written in place and installed"

    : >"$calls"
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" enable path=apps ||
        fail "make enable apps failed"
    [ "$(group_lines_of "$group_env")" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,agents,apps,work/identity' ] ||
        fail "make enable apps did not keep the tree order"
    grep -Fx 'step macos-apps' "$calls" >/dev/null ||
        fail "make enable apps did not install the apps group"

    : >"$calls"
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" enable path=agents ||
        fail "enabling a selected path failed"
    expect_log_file "$log" '[INFO] agents is already selected' \
        "make enable did not report a selected path"
    [ "$(group_lines_of "$group_env")" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,agents,apps,work/identity' ] ||
        fail "enabling a selected path changed the setting"
    echo "[INFO] enable: a second path keeps tree order"

    : >"$calls"
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" disable path=agents/mcp/exa ||
        fail "make disable of an element failed"
    [ "$(group_lines_of "$group_env")" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,agents,-agents/mcp/exa,apps,work/identity' ] ||
        fail "make disable did not exclude one element"
    [ ! -s "$calls" ] || fail "make disable ran an install"
    expect_log_file "$log" 'Installed elements of agents/mcp/exa stay on this machine' \
        "make disable did not say that installed elements stay"
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" enable path=agents/mcp ||
        fail "make enable of a subgroup failed"
    [ "$(group_lines_of "$group_env")" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,agents,apps,work/identity' ] ||
        fail "enabling a subgroup did not drop the exclusion below it"
    : >"$calls"
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" disable path=agents ||
        fail "make disable agents failed"
    [ "$(group_lines_of "$group_env")" = 'DOTFILES_SELECTION=dev/lint,dev/hooks,apps,work/identity' ] ||
        fail "make disable agents did not remove the branch"
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" disable path=agents/mcp/exa ||
        fail "disabling an unselected path failed"
    expect_log_file "$log" '[INFO] agents/mcp/exa is not selected' \
        "make disable did not report an unselected path"

    # An exported duplicate setting collapses into the first line.
    printf '%s\n' 'EMAIL=test@example.com' 'WORK_EMAIL=work@example.com' \
        'export DOTFILES_SELECTION="apps"' 'DOTFILES_GROUPS=core' 'EDITOR=vim' \
        'DOTFILES_SELECTION=apps' >"$group_env"
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" disable path=apps ||
        fail "disable with duplicate lines failed"
    [ "$(group_lines_of "$group_env")" = 'DOTFILES_SELECTION=' ] ||
        fail "disable did not collapse duplicate settings"
    [ "$(sed -n 3p "$group_env")" = 'DOTFILES_SELECTION=' ] ||
        fail "disable did not keep the first setting position"
    echo "[INFO] disable: excludes a path and keeps installed elements"
}

case_invalid_group_commands() {
    local cdir="${tmp_dir}/invalid-cmds"
    local home="${cdir}/home"
    local group_env="${cdir}/group.env"
    local calls="${cdir}/calls.log"
    local log="${cdir}/group.log"
    mkdir -p "$home"

    # test_picker_without_tty_fails_with_picker_unavailable
    write_env "$group_env" 'DOTFILES_SELECTION='
    : >"$calls"
    cp "$group_env" "${cdir}/picker-before.env"
    if run_group_cmd_in "$home" "$group_env" "$calls" "$log" enable; then
        fail "make enable without a TTY passed"
    fi
    expect_log_file "$log" '[ERROR]' "make enable without a TTY did not print [ERROR]"
    cmp -s "$group_env" "${cdir}/picker-before.env" ||
        fail "make enable without a TTY modified .env"
    [ ! -s "$calls" ] || fail "make enable without a TTY ran install"
    if run_group_cmd_in "$home" "$group_env" "$calls" "$log" disable; then
        fail "make disable without a TTY passed"
    fi
    expect_log_file "$log" '[ERROR]' "make disable without a TTY did not print [ERROR]"
    cmp -s "$group_env" "${cdir}/picker-before.env" ||
        fail "make disable without a TTY modified .env"
    [ ! -s "$calls" ] || fail "make disable without a TTY ran install"

    # Invalid commands leave the env file and the machine unchanged, also
    # when an old setting waits for migration.
    local setting args
    for setting in 'DOTFILES_SELECTION=agents' 'DOTFILES_GROUPS=core,agents'; do
        write_env "$group_env" "$setting"
        cp "$group_env" "${cdir}/group-before.env"
        for args in 'disable path=git' 'disable path=cli/files/bat' \
            'enable path=gaming' 'disable path=gaming'; do
            : >"$calls"
            # shellcheck disable=SC2086
            if run_group_cmd_in "$home" "$group_env" "$calls" "$log" $args; then
                fail "make $args passed"
            fi
            cmp -s "$group_env" "${cdir}/group-before.env" ||
                fail "make $args changed the env file with ${setting}"
            [ ! -s "$calls" ] || fail "make $args ran an install"
        done
    done
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" disable path=git || true
    expect_log_file "$log" '[ERROR] git is required; it cannot be disabled' \
        "make disable git did not explain the required node"
    run_group_cmd_in "$home" "$group_env" "$calls" "$log" enable path=gaming || true
    expect_log_file "$log" '[ERROR] Unknown install tree path "gaming". Run: make groups' \
        "make enable did not explain the unknown path"
    rm "$group_env"
    if run_group_cmd_in "$home" "$group_env" "$calls" "$log" enable path=agents; then
        fail "make enable passed without an env file"
    fi
    [ ! -e "$group_env" ] || fail "make enable created a partial env file"
    expect_log_file "$log" 'Run: make install' \
        "make enable without an env file did not name the next step"
    echo "[INFO] group commands: invalid commands change nothing"
}

case_picker_enable_save() {
    # test_picker_pty_toggle_expand_partial_required_and_save
    local cdir="${tmp_dir}/picker-enable"
    local home="${cdir}/home"
    local group_env="${cdir}/group.env"
    local calls="${cdir}/calls.log"
    local log="${cdir}/group.log"
    mkdir -p "$home"
    write_env "$group_env" 'DOTFILES_SELECTION='
    : >"$calls"
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=no HAS_SUDO=false \
        run_pty_in "$home" "$group_env" "$calls" "$log" \
        'RIGHT,LEFT,DOWN,DOWN,DOWN,DOWN,RIGHT,DOWN,SPACE,DOWN,RIGHT,DOWN,DOWN,DOWN,SPACE,UP,UP,UP,ENTER' \
        public enable || {
        cat "$log" >&2
        fail "${SMOKE_RUNNER} enable picker save failed"
    }
    expect_log_file "$log" '[~]' "picker did not show partial branch marker [~]"
    expect_log_file "$log" '1 of 3' "picker did not show branch n of m count"
    expect_log_file "$log" 'editors/nvim is required' \
        "picker did not keep required node selected with a warning"
    expect_log_file "$log" 'needs a screen' "picker did not show unmet condition"
    expect_log_file "$log" 'requires apps/dev/vscode' "picker did not show dependency path"
    [ "$(group_lines_of "$group_env")" = 'DOTFILES_SELECTION=editors/vscode/extensions' ] ||
        fail "${SMOKE_RUNNER} enable picker did not write normalized DOTFILES_SELECTION"
    [ -s "$calls" ] || fail "${SMOKE_RUNNER} enable picker did not run install on save"
}

case_picker_disable_save() {
    # Saving from disable updates .env without running install.
    local cdir="${tmp_dir}/picker-disable"
    local home="${cdir}/home"
    local group_env="${cdir}/group.env"
    local calls="${cdir}/calls.log"
    local log="${cdir}/group.log"
    mkdir -p "$home"
    write_env "$group_env" 'DOTFILES_SELECTION=editors/vscode/extensions,apps'
    : >"$calls"
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
        run_pty_in "$home" "$group_env" "$calls" "$log" \
        'DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,SPACE,ENTER' \
        make disable || {
        cat "$log" >&2
        fail "make disable picker save failed"
    }
    [ "$(group_lines_of "$group_env")" = 'DOTFILES_SELECTION=editors/vscode/extensions' ] ||
        fail "make disable picker did not write normalized DOTFILES_SELECTION"
    [ ! -s "$calls" ] || fail "make disable picker ran install"
    expect_log_file "$log" 'Installed elements stay on this machine' \
        "make disable picker did not explain that installed elements stay"
}

case_picker_cancel() {
    local subcmd="$1" cancel_key="$2"
    local cdir="${tmp_dir}/picker-cancel-${subcmd}-${cancel_key}"
    local home="${cdir}/home"
    local group_env="${cdir}/group.env"
    local calls="${cdir}/calls.log"
    local log="${cdir}/group.log"
    mkdir -p "$home"
    write_env "$group_env" 'DOTFILES_SELECTION=apps'
    cp "$group_env" "${cdir}/picker-before.env"
    : >"$calls"
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
        run_pty_in "$home" "$group_env" "$calls" "$log" \
        "DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,SPACE,${cancel_key}" \
        public "$subcmd" || {
        cat "$log" >&2
        fail "${SMOKE_RUNNER} ${subcmd} picker cancel (${cancel_key}) did not exit 0"
    }
    expect_log_file "$log" '[INFO] Selection cancelled' \
        "${SMOKE_RUNNER} ${subcmd} cancel did not report cancellation"
    reject_log_file "$log" 'make: ***' "${SMOKE_RUNNER} ${subcmd} picker cancel printed a make error"
    reject_log_file "$log" '[ERROR]' "${SMOKE_RUNNER} ${subcmd} picker cancel printed an error"
    cmp -s "$group_env" "${cdir}/picker-before.env" ||
        fail "${SMOKE_RUNNER} ${subcmd} picker cancel modified .env"
    [ ! -s "$calls" ] ||
        fail "${SMOKE_RUNNER} ${subcmd} picker cancel ran install"
}

case_first_install_save_and_empty() {
    # test_env_example_omits_dotfiles_selection
    local template="${DOTFILES_DIR}/.env.example"
    [ -f "$template" ] || fail "missing .env.example"
    if grep -Eq '^[[:space:]]*(export[[:space:]]+)?DOTFILES_SELECTION=' "$template"; then
        fail ".env.example must omit any active DOTFILES_SELECTION= assignment"
    fi
    (
        unset DOTFILES_SELECTION
        # shellcheck disable=SC1090
        . "$template"
        [ -z "${DOTFILES_SELECTION+set}" ]
    ) || fail "sourcing .env.example must leave DOTFILES_SELECTION unset"
    echo "[INFO] first-install: .env.example omits DOTFILES_SELECTION="

    # test_first_install_distinguishes_missing_key_from_empty_selection
    local cdir="${tmp_dir}/first-save"
    local missing_home="${cdir}/missing-home"
    local missing_env="${cdir}/missing.env"
    local empty_home="${cdir}/empty-home"
    local empty_env="${cdir}/empty.env"
    local calls="${cdir}/calls.log"
    mkdir -p "$missing_home" "$empty_home"

    # Missing key on TTY opens picker, saves selection to .env, and installs it.
    cp "$template" "$missing_env"
    : >"$calls"
    run_pty_in "$missing_home" "$missing_env" "$calls" "${cdir}/missing.log" \
        'DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,SPACE,ENTER' public install || {
        cat "${cdir}/missing.log" >&2
        fail "first install on PTY with missing DOTFILES_SELECTION failed"
    }
    expect_log_file "${cdir}/missing.log" 'Install tree -' \
        "first install with missing DOTFILES_SELECTION did not open the picker"
    grep -Fx 'DOTFILES_SELECTION=apps' "$missing_env" >/dev/null || {
        cat "$missing_env" >&2
        fail "first install did not write DOTFILES_SELECTION=apps to .env"
    }
    grep -Fx 'step macos-apps' "$calls" >/dev/null ||
        fail "first install did not run the selected apps step"
    [ -L "${missing_home}/.zshrc" ] ||
        fail "first install did not link required .zshrc"

    # Present empty DOTFILES_SELECTION= on TTY does NOT open picker and installs
    # required nodes only (sending Q would abort if the picker opened).
    write_env "$empty_env" 'DOTFILES_SELECTION='
    : >"$calls"
    run_pty_in "$empty_home" "$empty_env" "$calls" "${cdir}/empty.log" \
        'Q' public install || {
        cat "${cdir}/empty.log" >&2
        fail "install on PTY with empty DOTFILES_SELECTION= failed"
    }
    reject_log_file "${cdir}/empty.log" 'Install tree -' \
        "install with empty DOTFILES_SELECTION= unexpectedly opened the picker"
    grep -Fx 'DOTFILES_SELECTION=' "$empty_env" >/dev/null ||
        fail "install with empty DOTFILES_SELECTION= changed the selection"
    grep -Fx 'step node' "$calls" >/dev/null ||
        fail "install with empty DOTFILES_SELECTION= skipped required node step"
    if grep -Fx 'step macos-apps' "$calls" >/dev/null ||
        grep -Fx 'step agent-config' "$calls" >/dev/null; then
        fail "install with empty DOTFILES_SELECTION= ran optional steps"
    fi
    [ -L "${empty_home}/.zshrc" ] ||
        fail "install with empty DOTFILES_SELECTION= omitted required .zshrc"
    [ ! -e "${empty_home}/.config/ruff" ] && [ ! -L "${empty_home}/.config/ruff" ] ||
        fail "install with empty DOTFILES_SELECTION= created optional ruff link"
    echo "[INFO] first-install: missing key opens picker; present empty key installs required only"
}

case_first_install_cancel_and_nontty() {
    # test_first_install_cancel_aborts_without_writing_env_and_non_tty_selects_required
    local cdir="${tmp_dir}/first-cancel"
    local cancel_home="${cdir}/cancel-home"
    local cancel_env="${cdir}/cancel.env"
    local nontty_home="${cdir}/nontty-home"
    local nontty_env="${cdir}/nontty.env"
    local calls="${cdir}/calls.log"
    local rc
    mkdir -p "$cancel_home" "$nontty_home"

    write_env "$cancel_env"
    cp "$cancel_env" "${cdir}/cancel-before.env"
    : >"$calls"
    rc=0
    run_pty_in "$cancel_home" "$cancel_env" "$calls" "${cdir}/cancel-tty.log" \
        'DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,DOWN,SPACE,Q' public install || rc=$?
    if [ "$SMOKE_RUNNER" = just ]; then
        [ "$rc" -eq 1 ] || fail "just install cancel exited ${rc}; expected 1"
    else
        [ "$rc" -ne 0 ] || fail "make install cancel succeeded; expected failure"
    fi
    expect_log_file "${cdir}/cancel-tty.log" '[INFO] Selection cancelled' \
        "first-install cancel did not report cancellation"
    cmp -s "$cancel_env" "${cdir}/cancel-before.env" ||
        fail "first-install cancel modified .env"
    if grep -Eq '^[[:space:]]*(export[[:space:]]+)?DOTFILES_SELECTION=' "$cancel_env"; then
        fail "first-install cancel wrote DOTFILES_SELECTION to .env"
    fi
    [ ! -s "$calls" ] || fail "first-install cancel ran install steps"
    [ -z "$(ls -A "$cancel_home")" ] || fail "first-install cancel modified HOME"

    # Also verify direct install.sh cancel exits exactly 1 (even under Make).
    rc=0
    run_pty_in "$cancel_home" "$cancel_env" "$calls" "${cdir}/cancel-direct.log" \
        'Q' direct install || rc=$?
    [ "$rc" -eq 1 ] || fail "direct install.sh first-install cancel exited ${rc}; expected 1"
    cmp -s "$cancel_env" "${cdir}/cancel-before.env" ||
        fail "direct install.sh first-install cancel modified .env"
    [ -z "$(ls -A "$cancel_home")" ] || fail "direct install.sh first-install cancel modified HOME"

    # Non-TTY first install writes DOTFILES_SELECTION= and installs required only.
    write_env "$nontty_env"
    : >"$calls"
    public_recipe_command "$fixture_dir"
    HOME="$nontty_home" \
        PATH="${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE="first-nontty" \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$nontty_env" \
        DOTFILES_PLATFORM="${DOTFILES_PLATFORM:-linux}" \
        DOTFILES_SCREEN="${DOTFILES_SCREEN:-yes}" \
        HAS_SUDO="${HAS_SUDO:-false}" \
        DOTFILES_SKIP_SSH=true \
        "${PUBLIC_RECIPE[@]}" install </dev/null >"${cdir}/nontty.log" 2>&1 || {
        cat "${cdir}/nontty.log" >&2
        fail "non-TTY first install failed"
    }
    reject_log_file "${cdir}/nontty.log" 'Install tree -' \
        "non-TTY first install tried to open the picker"
    grep -Fx 'DOTFILES_SELECTION=' "$nontty_env" >/dev/null || {
        cat "$nontty_env" >&2
        fail "non-TTY first install did not write DOTFILES_SELECTION="
    }
    grep -Fx 'step node' "$calls" >/dev/null ||
        fail "non-TTY first install skipped required node step"
    if grep -Fx 'step macos-apps' "$calls" >/dev/null ||
        grep -Fx 'step agent-config' "$calls" >/dev/null; then
        fail "non-TTY first install ran optional steps"
    fi
    [ -L "${nontty_home}/.zshrc" ] ||
        fail "non-TTY first install omitted required .zshrc"
    [ ! -e "${nontty_home}/.config/ruff" ] && [ ! -L "${nontty_home}/.config/ruff" ] ||
        fail "non-TTY first install created optional ruff link"
    [ ! -d "${nontty_home}/.claude" ] ||
        fail "non-TTY first install created optional agent directories"
    echo "[INFO] first-install: cancel aborts with exit 1 and no write; non-TTY writes DOTFILES_SELECTION="
}

smoke_parallel_init "${tmp_dir}/parallel" 8
smoke_parallel_add "groups-show" case_groups_show_and_rules
smoke_parallel_add "enable-disable" case_enable_disable_cli
smoke_parallel_add "invalid-cmds" case_invalid_group_commands
smoke_parallel_add "picker-enable-save" case_picker_enable_save
smoke_parallel_add "picker-disable-save" case_picker_disable_save
smoke_parallel_add "picker-cancel-enable-q" case_picker_cancel enable Q
smoke_parallel_add "picker-cancel-disable-q" case_picker_cancel disable Q
smoke_parallel_add "picker-cancel-enable-ctrlc" case_picker_cancel enable CTRL_C
smoke_parallel_add "first-install-save-empty" case_first_install_save_and_empty
smoke_parallel_add "first-install-cancel-nontty" case_first_install_cancel_and_nontty
smoke_parallel_wait

echo "[INFO] group commands: full-screen picker saves, cancels cleanly, and requires a TTY"
echo "[INFO] Install group CLI and picker smoke test passed"
