#!/bin/bash
# Check the install tree through its public commands:
#   - `install-tree.py json` gives jq the tree, with derived skill paths;
#   - `install-tree.py check` passes on this checkout and fails on fixture
#     checkouts where an inventory entry has no tree node, or a tree node has
#     no inventory entry;
#   - `install-tree.py resolve` returns every path with typed state, reason,
#     and branch counts, and rejects invalid selections;
#   - `make groups` on a fixture selects an element added to a selected
#     branch.
set -eu -o pipefail

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${DOTFILES_DIR}/scripts/host-tools.sh"

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

tree_python="${DOTFILES_PYTHON:-}"

install_tree() {
    if [ -n "$tree_python" ]; then
        "$tree_python" "${DOTFILES_DIR}/scripts/install-tree.py" "$@"
    else
        uv run --quiet --no-project --script \
            "${DOTFILES_DIR}/scripts/install-tree.py" "$@"
    fi
}

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
# Name the failed line; a failed command alone ends the script silently.
trap 'echo "[ERROR] smoke-install-tree.sh line ${LINENO} failed" >&2' ERR

# Copy the checkout files that Git sees once; each fault case gets a CoW clone.
base="${tmp_dir}/base"
if [ -n "$tree_python" ]; then
    copy_py=("$tree_python")
else
    copy_py=(uv run --quiet --no-project)
fi
"${copy_py[@]}" - "${DOTFILES_DIR}" "${base}" <<'PY'
import os
import shutil
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])
base = Path(sys.argv[2])
base.mkdir(parents=True, exist_ok=True)
raw = subprocess.check_output(
    ["git", "-C", str(root), "ls-files", "-z", "--cached", "--others", "--exclude-standard"]
)
for entry in raw.split(b"\0"):
    if not entry:
        continue
    rel = entry.decode("utf-8", errors="surrogateescape")
    src = root / rel
    if not src.is_symlink() and not src.is_file():
        continue
    dst = base / rel
    dst.parent.mkdir(parents=True, exist_ok=True)
    if src.is_symlink():
        os.symlink(os.readlink(src), dst)
    else:
        shutil.copy2(src, dst)
PY

author="$(jq -r '[.skills[] | select(.skillPath | startswith("harness/") | not)]
    | first | .source | split("/") | first' "${base}/.agents/skill-lock.json")"
marketplace="$(jq -r '.codexPlugins[0] | split("@") | last' \
    "${base}/.agents/plugin-manifest.json")"
server="$(jq -r 'keys | first' "${base}/.agents/mcp-servers.json")"

case_checkout_checks() {
    local work="${tmp_dir}/checkout-checks"
    mkdir -p "$work"
    # The real tree converts to JSON that jq reads.
    install_tree json >"${work}/tree.json"
    node_field() {
        jq -er --arg path "$1" \
            ".nodes[] | select(.path == \$path) | $2" "${work}/tree.json"
    }
    # The lock owns skill membership: read the pstack skills from it.
    local pstack_skills skill generate_check_out generated_links brewfile_check_out generated_brewfile
    pstack_skills="$(jq -r '.skills | to_entries[]
        | select(.value.skillPath | startswith("harness/pstack/")) | .key' \
        "${DOTFILES_DIR}/.agents/skill-lock.json")"
    [ -n "$pstack_skills" ] || fail "the skill lock must list pstack skills"
    for skill in $pstack_skills; do
        [ "$(node_field "agents/skills/pstack/${skill}" .skill)" = "$skill" ] ||
            fail "pstack skill ${skill} must resolve to agents/skills/pstack/${skill}"
    done
    [ "$(node_field shell/zsh .required)" = true ] ||
        fail "shell/zsh must be required"

    install_tree check >/dev/null || fail "check must pass on this checkout"

    # Managed links manifest matches the install tree and prints nothing on match.
    generate_check_out="$(install_tree generate links --check)" ||
        fail "generate links --check must pass on this checkout"
    [ -z "$generate_check_out" ] ||
        fail "generate links --check must print nothing on match: ${generate_check_out}"
    generated_links="$(install_tree generate links)" ||
        fail "generate links failed on this checkout"
    grep -qF 'shell/terminal/ghostty|darwin|config/ghostty/config.ghostty|' <<<"$generated_links" ||
        fail "generate links must keep the macOS Ghostty link"
    if grep -qF '|linux|config/ghostty/config.ghostty|' <<<"$generated_links"; then
        fail "generate links must omit the Linux Ghostty link"
    fi

    # Brewfile matches the install tree and prints nothing on match.
    brewfile_check_out="$(install_tree generate brewfile --check)" ||
        fail "generate brewfile --check must pass on this checkout"
    [ -z "$brewfile_check_out" ] ||
        fail "generate brewfile --check must print nothing on match: ${brewfile_check_out}"
    generated_brewfile="$(install_tree generate brewfile)" ||
        fail "generate brewfile failed on this checkout"
    grep -qFx 'cask "visual-studio-code"' <<<"$generated_brewfile" ||
        fail "generate brewfile must include visual-studio-code"
    grep -qFx 'cask "spotify"' <<<"$generated_brewfile" ||
        fail "generate brewfile must include spotify"

    # Resolve every node once through the public JSON boundary.
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=no HAS_SUDO=false \
        install_tree resolve \
        --selection 'agents,-agents/tools/gnhf' --env-file fixture.env \
        >"${work}/resolved.json"
    jq -e --slurpfile tree "${work}/tree.json" '
        (keys | sort) == ["facts", "nodes", "selection"]
        and .selection == "agents,-agents/tools/gnhf"
        and .facts == {screen: false, sudo: false, platform: "linux"}
        and ([.nodes[].path] == [$tree[0].nodes[].path])
        and all(.nodes[];
            (.state | IN("selected", "not_selected", "condition_unmet",
                "dependency_unmet"))
            and (.reason | type == "string")
            and (if .state == "selected" then .reason == ""
                elif .state == "not_selected" then .reason == "not selected"
                elif .state == "condition_unmet" then .reason != ""
                else .reason | startswith("requires ") end)
            and (.chosen_elements | type == "number")
            and (.total_elements | type == "number"))
    ' "${work}/resolved.json" >/dev/null ||
        fail "resolve must return every typed node, facts, reason and branch count"
    jq -e '
        .nodes[] | select(.path == "agents/tools/gnhf")
        | .state == "not_selected" and .reason == "not selected"
            and .chosen_elements == 0 and .total_elements == 0
    ' "${work}/resolved.json" >/dev/null ||
        fail "resolve did not exclude agents/tools/gnhf"
    jq -e '
        .nodes[] | select(.path == "agents")
        | .state == "selected"
            and .chosen_elements + 1 == .total_elements
    ' "${work}/resolved.json" >/dev/null ||
        fail "resolve did not return the partial agents branch counts"
    jq -e '
        .nodes[] | select(.path == "shell/terminal")
        | .state == "condition_unmet" and .reason == "needs a screen"
    ' "${work}/resolved.json" >/dev/null ||
        fail "resolve did not return the unmet screen condition"
    jq -e '
        .nodes[] | select(.path == "cli/utils/gnupg")
        | .admin_command as $cmd
        | .state == "condition_unmet"
            and ($cmd | type == "string" and startswith("sudo "))
            and (.reason | contains("needs sudo") and contains($cmd))
    ' "${work}/resolved.json" >/dev/null ||
        fail "resolve did not return admin_command for Linux gnupg without sudo"
    jq -e '
        .nodes[] | select(.path == "cli/utils/xclip")
        | .admin_command as $cmd
        | .state == "condition_unmet"
            and ($cmd | type == "string" and startswith("sudo "))
            and (.reason | contains("needs sudo") and contains($cmd))
    ' "${work}/resolved.json" >/dev/null ||
        fail "resolve did not return admin_command for Linux xclip without sudo"

    DOTFILES_PLATFORM=darwin DOTFILES_SCREEN=yes HAS_SUDO=false \
        install_tree resolve --selection 'apps' \
        >"${work}/darwin.json"
    jq -e '
        (.nodes[] | select(.path == "cli/utils/gnupg") | .state == "selected")
        and (.nodes[] | select(.path == "apps/dev/vscode")
            | .state == "selected" and .casks == ["visual-studio-code"])
        and (.nodes[] | select(.path == "apps/hardware/qmk-toolbox")
            | .state == "selected")
        and (.nodes[] | select(.path == "cli/utils/xclip")
            | .state == "condition_unmet" and .reason == "Linux only"
                and (has("admin_command") | not))
        and (.nodes[] | select(.path == "shell/terminal/gnome-terminal")
            | .state == "condition_unmet" and .reason == "Linux only")
    ' "${work}/darwin.json" >/dev/null ||
        fail "resolve did not enforce Darwin conditions cleanly"

    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
        install_tree resolve --selection 'apps,-apps/media' \
        >"${work}/linux-apps-nosudo.json"
    jq -e '
        (.nodes[] | select(.path == "apps/dev/vscode")
            | .admin_command as $cmd
            | .state == "condition_unmet"
                and ($cmd | type == "string" and startswith("sudo "))
                and (.reason | contains("needs sudo") and contains($cmd)))
        and (.nodes[] | select(.path == "apps/media/spotify")
            | .state == "not_selected" and .reason == "not selected")
        and (.nodes[] | select(.path == "apps/dev/ghostty")
            | .state == "condition_unmet" and .reason == "macOS only"
                and (has("admin_command") | not))
        and (.nodes[] | select(.path == "apps/hardware/qmk-toolbox")
            | .state == "condition_unmet" and .reason == "macOS only"
                and (has("admin_command") | not))
    ' "${work}/linux-apps-nosudo.json" >/dev/null ||
        fail "resolve did not enforce Linux app sudo, exclusion, and darwin-only conditions"

    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
        install_tree resolve --selection editors/vscode \
        >"${work}/dependency.json"
    jq -e '
        .nodes[] | select(.path == "editors/vscode/extensions")
        | .state == "dependency_unmet" and .reason == "requires apps/dev/vscode"
    ' "${work}/dependency.json" >/dev/null ||
        fail "resolve did not return the unmet VS Code dependency"

    expect_resolve_error() {
        local selection="$1" expected="$2" output
        if output="$(install_tree resolve --selection "$selection" 2>&1)"; then
            fail "resolve must reject ${selection}"
        fi
        [[ "$output" == "[ERROR]"* ]] ||
            fail "resolve error must start with [ERROR]: ${output}"
        grep -qF -- "$expected" <<<"$output" ||
            fail "resolve error must name ${expected}: ${output}"
    }
    expect_resolve_error ghost/path ghost/path
    expect_resolve_error -shell/zsh shell/zsh

    # Every selection-taking command accepts a leading exclusion value,
    # and legacy --groups is gone.
    install_tree select --selection -agents/tools/gnhf >/dev/null ||
        fail "select must accept a leading exclusion"
    if install_tree resolve --groups core >/dev/null 2>&1; then
        fail "resolve must reject removed --groups flag"
    fi

    # test_picker_without_tty_fails_with_picker_unavailable
    local pick_out pick_first_rc=0 pick_first_out pick_bad
    if pick_out="$(install_tree pick --selection '' </dev/null 2>&1)"; then
        fail "pick without a TTY must fail"
    fi
    [[ "$pick_out" == "[ERROR]"* ]] ||
        fail "pick without a TTY must print [ERROR]: ${pick_out}"
    pick_first_out="$(install_tree pick --first-install </dev/null 2>&1)" || pick_first_rc=$?
    [ "$pick_first_rc" -eq 1 ] ||
        fail "pick --first-install without a TTY must exit 1 (got ${pick_first_rc})"
    [[ "$pick_first_out" == "[ERROR]"* ]] ||
        fail "pick --first-install without a TTY must print [ERROR]: ${pick_first_out}"
    if install_tree pick --selection '' --first-install </dev/null >/dev/null 2>&1; then
        fail "pick must reject both --selection and --first-install together"
    fi
    if pick_bad="$(install_tree pick --selection ghost/path </dev/null 2>&1)"; then
        fail "pick with an unknown path must fail"
    fi
    [[ "$pick_bad" == "[ERROR]"* ]] && grep -qF -- 'ghost/path' <<<"$pick_bad" ||
        fail "pick error must name ghost/path: ${pick_bad}"
}

case_picker_pty() {
    # Picker state unit checks and parallel PTY CLI boundary checks (exit 0 save, exit 2 cancel).
    local picker_py=()
    if [ -n "$tree_python" ]; then
        picker_py=("$tree_python")
    else
        picker_py=(uv run --quiet --no-project)
    fi
    "${picker_py[@]}" - "${DOTFILES_DIR}" <<'PY'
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
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

root = Path(sys.argv[1])
sys.path.insert(0, str(root / "scripts"))

from install_tree import (
    InstallPath,
    MachineFacts,
    Platform,
    load_tree,
    parse_selection,
)
from install_tree.picker import PickerState

tree = load_tree(root)
facts = MachineFacts(screen=False, sudo=False, platform=Platform.LINUX)
state = PickerState(tree, parse_selection(tree, "", "test.env"), facts)

# Required node cannot be toggled off.
state.toggle()
assert "required" in state.status_message, state.status_message
assert state.by_path[InstallPath("shell")].chosen_elements == state.by_path[InstallPath("shell")].total_elements

# Expand shell -> shell/terminal shows unmet screen condition.
state.expand()
rows = {row.path: row for row in state.rendered_rows()}
assert "needs a screen" in rows[InstallPath("shell/terminal")].note

# Expand editors -> toggle editors/vscode/extensions -> partial state + dependency path.
state.collapse()
for _ in range(4):
    state.move_down()
assert state.current_path() == InstallPath("editors")
state.expand()
state.move_down()
assert state.current_path() == InstallPath("editors/nvim")
state.toggle()
assert "required" in state.status_message
state.move_down()
assert state.current_path() == InstallPath("editors/vscode")
state.expand()
for _ in range(3):
    state.move_down()
assert state.current_path() == InstallPath("editors/vscode/extensions")
state.toggle()
assert state.selection.format() == "editors/vscode/extensions"
rows = {row.path: row for row in state.rendered_rows()}
assert rows[InstallPath("editors/vscode")].mark == "[~]"
assert rows[InstallPath("editors/vscode")].count == "1 of 3"
assert rows[InstallPath("editors")].mark == "[~]"
assert rows[InstallPath("editors")].count == "4 of 6"
assert "needs a screen" in rows[InstallPath("editors/vscode/extensions")].note
assert "requires apps/dev/vscode" in rows[InstallPath("editors/vscode/extensions")].note

# PTY tests against scripts/install-tree.py pick CLI contract.
ANSI_RE = re.compile(r"\x1b(?:\[[0-9;?]*[A-Za-z]|\([A-Za-z0-9]|[@-Z\\-_])")


def run_pick_pty(pick_args: list[str], keys: list[bytes]) -> tuple[int, str, str]:
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 110, 0, 0))
    env = dict(
        os.environ,
        TERM="xterm-256color",
        DOTFILES_PLATFORM="linux",
        DOTFILES_SCREEN="yes",
        HAS_SUDO="false",
    )
    proc = subprocess.Popen(
        [sys.executable, str(root / "scripts" / "install-tree.py"), "pick", *pick_args],
        stdin=slave,
        stdout=subprocess.PIPE,
        stderr=slave,
        env=env,
        close_fds=True,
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

    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline and b"Install tree -" not in buf:
        drain(0.05)
    for key in keys:
        os.write(master, key)
        drain(0.08)
    deadline = time.monotonic() + 5.0
    while proc.poll() is None and time.monotonic() < deadline:
        drain(0.05)
    drain(0.05)
    os.close(master)
    assert proc.stdout is not None
    stdout = proc.stdout.read().decode("utf-8", errors="replace")
    proc.stdout.close()
    rc = proc.wait(timeout=5)
    return rc, stdout, ANSI_RE.sub("", buf.decode("utf-8", errors="replace"))


DOWN, RIGHT, SPACE, ENTER = b"\x1b[B", b"\x1b[C", b" ", b"\r"


def check_save():
    rc, out, screen = run_pick_pty(
        ["--selection", ""],
        [DOWN, DOWN, DOWN, DOWN, RIGHT, DOWN, SPACE, DOWN, RIGHT, DOWN, DOWN, DOWN, SPACE, ENTER],
    )
    assert rc == 0, f"expected exit 0 on save, got {rc}: {screen}"
    assert out.strip() == "editors/vscode/extensions", f"unexpected stdout: {out!r}"
    assert "[~]" in screen and "1 of 3" in screen
    assert "editors/nvim is required" in screen
    assert "requires apps/dev/vscode" in screen


def check_cancel(cancel_key: bytes):
    rc, out, screen = run_pick_pty(["--selection", "apps"], [DOWN, SPACE, cancel_key])
    assert rc == 2, f"expected exit 2 on cancel ({cancel_key!r}), got {rc}"
    assert out == "", f"expected empty stdout on cancel, got {out!r}"
    assert "[INFO] Selection cancelled" in screen, screen


def check_first_install_save():
    rc, out, screen = run_pick_pty(
        ["--first-install", "--root", str(root)],
        [DOWN, DOWN, DOWN, DOWN, DOWN, DOWN, DOWN, SPACE, ENTER],
    )
    assert rc == 0, f"expected exit 0 on --first-install save, got {rc}: {screen}"
    assert out.strip() == "apps", f"unexpected --first-install stdout: {out!r}"


def check_first_install_cancel(cancel_key: bytes):
    rc, out, screen = run_pick_pty(
        ["--first-install", "--root", str(root)],
        [DOWN, DOWN, DOWN, DOWN, DOWN, DOWN, DOWN, SPACE, cancel_key],
    )
    assert rc == 2, f"expected exit 2 on --first-install cancel ({cancel_key!r}), got {rc}"
    assert out == "", f"expected empty stdout on --first-install cancel, got {out!r}"
    assert "[INFO] Selection cancelled" in screen, screen


with ThreadPoolExecutor(max_workers=6) as pool:
    futures = [
        pool.submit(check_save),
        pool.submit(check_cancel, b"q"),
        pool.submit(check_cancel, b"\x03"),
        pool.submit(check_first_install_save),
        pool.submit(check_first_install_cancel, b"q"),
        pool.submit(check_first_install_cancel, b"\x03"),
    ]
    for future in futures:
        future.result()
PY
}

# Helpers for isolated fault fixtures (each runs in its own subshell).
new_fixture() {
    fixture="${tmp_dir}/case-$1"
    smoke_copy_tree "$base" "$fixture"
}

expect_error() {
    local expected="$1" output status=0
    output="$(install_tree check --root "$fixture" 2>&1)" || status=$?
    [ "$status" -eq 1 ] ||
        fail "check must exit 1 (got ${status}) with: ${expected}"
    grep -qF -- "$expected" <<<"$output" ||
        fail "check must print: ${expected}"$'\n'"Output:"$'\n'"${output}"
}

edit_json() {
    jq "$2" "${fixture}/$1" >"${fixture}/$1.new"
    mv "${fixture}/$1.new" "${fixture}/$1"
}

add_tree() {
    printf '\n%s\n' "$1" >>"${fixture}/config/install-tree.toml"
}

fault_group_tools_links_apps() {
    local fixture drift_out drift_rc
    new_fixture tool-without-node
    edit_json .agents/tool-versions.json \
        '.tools += [{name: "fixture-tool", scope: "core"}]'
    expect_error 'tool "fixture-tool" has no tree node'

    new_fixture tool-node-without-entry
    add_tree '["cli/utils/ghost"]
label = "Ghost"
tools = ["ghost-tool"]'
    expect_error 'cli/utils/ghost: tool "ghost-tool" has no inventory entry'

    new_fixture link-without-node
    printf '%s\n' 'cli/utils/fixture|all|config/fixture|.config/fixture' \
        >>"${fixture}/config/managed-links.tsv"
    expect_error 'managed link "config/fixture" has no tree node'

    # test_generate_links_check_fails_on_drift
    new_fixture links-drift
    grep -Fv '|.aliases|' "${fixture}/config/managed-links.tsv" \
        >"${fixture}/config/managed-links.tsv.new"
    mv "${fixture}/config/managed-links.tsv.new" "${fixture}/config/managed-links.tsv"
    if drift_out="$(install_tree generate links --check --root "$fixture" 2>&1)"; then
        fail "generate links --check must fail when a declared link is missing"
    fi
    [[ "$drift_out" == "[ERROR]"* ]] ||
        fail "generate links drift error must start with [ERROR]: ${drift_out}"
    grep -qF -- 'drifted' <<<"$drift_out" ||
        fail "generate links drift error must report drift: ${drift_out}"
    grep -qF -- '.aliases' <<<"$drift_out" ||
        fail "generate links drift error must name the missing link: ${drift_out}"
    install_tree generate links --root "$fixture" >"${fixture}/config/managed-links.tsv"
    install_tree generate links --check --root "$fixture" >/dev/null ||
        fail "regenerated managed links must pass generate links --check"

    new_fixture link-node-without-entry
    add_tree '["cli/utils/ghost"]
label = "Ghost"
links = ["config/ghost"]'
    expect_error 'cli/utils/ghost: managed link "config/ghost" has no inventory entry'

    # test_generate_brewfile_check_fails_on_drift
    new_fixture brewfile-drift
    grep -Fv 'cask "spotify"' "${fixture}/Brewfile" >"${fixture}/Brewfile.new"
    mv "${fixture}/Brewfile.new" "${fixture}/Brewfile"
    drift_rc=0
    drift_out="$(install_tree generate brewfile --check --root "$fixture" 2>&1)" || drift_rc=$?
    [ "$drift_rc" -eq 1 ] ||
        fail "generate brewfile --check must exit 1 on drift (got ${drift_rc})"
    [[ "$drift_out" == "[ERROR]"* ]] ||
        fail "generate brewfile drift error must start with [ERROR]: ${drift_out}"
    grep -qF -- 'drifted' <<<"$drift_out" ||
        fail "generate brewfile drift error must report drift: ${drift_out}"
    grep -qF -- 'cask "spotify"' <<<"$drift_out" ||
        fail "generate brewfile drift error must name the missing cask: ${drift_out}"
    install_tree generate brewfile --root "$fixture" >"${fixture}/Brewfile"
    install_tree generate brewfile --check --root "$fixture" >/dev/null ||
        fail "regenerated Brewfile must pass generate brewfile --check"
}

fault_group_entries_and_derived() {
    local fixture
    new_fixture app-without-node
    printf '%s\n' 'cask "fixture-app"' >>"${fixture}/Brewfile"
    expect_error 'macOS application "fixture-app" has no tree node'

    new_fixture app-node-without-entry
    add_tree '["apps/media/ghost"]
label = "Ghost"
casks = ["ghost-app"]'
    expect_error 'apps/media/ghost: macOS application "ghost-app" has no inventory entry'

    new_fixture file-node-without-file
    add_tree '["cli/utils/ghost"]
label = "Ghost"
files = ["bootstrap.d/ghost.sh"]'
    expect_error 'cli/utils/ghost: file "bootstrap.d/ghost.sh" does not exist'

    new_fixture element-without-entry
    add_tree '["cli/utils/ghost"]
label = "Ghost"'
    expect_error 'cli/utils/ghost: element has no inventory entry'

    new_fixture skill-without-author
    edit_json .agents/skill-lock.json '.skills["fixture-skill"] = {
        skillPath: "skills/fixture-skill/SKILL.md", source: "fixture-owner/skills",
        sourceType: "github",
        sourceUrl: "https://github.com/fixture-owner/skills.git"}'
    expect_error 'skill "fixture-skill" has no tree node: declare agents/skills/fixture-owner'

    new_fixture author-without-skills
    edit_json .agents/skill-lock.json "
        .skills |= with_entries(select(.value.source | startswith(\"${author}/\") | not))"
    expect_error "agents/skills/${author}: no skill has this author"

    new_fixture plugin-without-marketplace
    edit_json .agents/plugin-manifest.json \
        '.plugins["fixture-plugin"] = {claude: "fixture-plugin@fixture-market"}'
    expect_error 'plugin "fixture-plugin" has no tree node: declare agents/plugins/fixture-market'

    new_fixture marketplace-without-plugins
    edit_json .agents/plugin-manifest.json "
        .codexPlugins |= map(select(endswith(\"@${marketplace}\") | not))
        | .plugins |= with_entries(select(
            (.value.claude // \"\") | endswith(\"@${marketplace}\") | not))"
    expect_error "agents/plugins/${marketplace}: no plugin has this marketplace"
}

fault_group_structure_and_shapes() {
    local fixture output pick_invalid_rc=0 pick_invalid_out
    new_fixture mcp-without-branch
    # BSD sed has no GNU-style -i; write a new file instead.
    sed '/^\["agents\/mcp"\]$/,/^$/d' "${fixture}/config/install-tree.toml" \
        >"${fixture}/tree.toml"
    mv "${fixture}/tree.toml" "${fixture}/config/install-tree.toml"
    expect_error "MCP server \"${server}\" has no tree node"

    new_fixture node-below-derived-branch
    add_tree '["agents/mcp/ghost"]
label = "Ghost"'
    expect_error 'agents/mcp/ghost: declare nothing below agents/mcp'

    new_fixture two-mcp-branches
    add_tree '["dev/mcp"]
label = "Ghost"
derive = "mcp"'
    expect_error 'derive "mcp" has more than one branch: agents/mcp, dev/mcp'

    # test_missing_dependency_path_in_tree_fails_check
    new_fixture dependency-without-node
    add_tree '["cli/utils/ghost"]
label = "Ghost"
tools = ["jq"]
requires = ["agents/harness/ghost"]'
    expect_error 'cli/utils/ghost: requires "agents/harness/ghost", which is not a tree node'

    new_fixture tool-with-two-nodes
    add_tree '["cli/utils/ghost"]
label = "Ghost"
tools = ["jq"]'
    expect_error 'tool "jq" has more than one tree node: cli/utils/jq, cli/utils/ghost'

    new_fixture unknown-condition
    add_tree '["cli/utils/ghost"]
label = "Ghost"
tools = ["fixture-tool"]
conditions = ["gpu"]'
    expect_error 'cli/utils/ghost: unknown condition "gpu"'
    if output="$(install_tree resolve --root "$fixture" --selection '' 2>&1)"; then
        fail "resolve must reject an invalid tree"
    fi
    [[ "$output" == "[ERROR]"* ]] ||
        fail "invalid tree error must start with [ERROR]: ${output}"
    grep -qF -- 'cli/utils/ghost: unknown condition "gpu"' <<<"$output" ||
        fail "resolve must name the invalid tree condition: ${output}"
    pick_invalid_out="$(install_tree pick --first-install --root "$fixture" </dev/null 2>&1)" || pick_invalid_rc=$?
    [ "$pick_invalid_rc" -eq 1 ] ||
        fail "pick --first-install on an invalid tree must exit 1 (got ${pick_invalid_rc})"
    [[ "$pick_invalid_out" == "[ERROR]"* ]] ||
        fail "pick --first-install invalid tree error must start with [ERROR]: ${pick_invalid_out}"
    grep -qF -- 'cli/utils/ghost: unknown condition "gpu"' <<<"$pick_invalid_out" ||
        fail "pick --first-install must name the invalid tree condition: ${pick_invalid_out}"

    new_fixture unknown-key
    add_tree '["cli/utils/ghost"]
label = "Ghost"
tool = "jq"'
    expect_error 'cli/utils/ghost: unknown key "tool"'

    new_fixture invalid-skill-lock-shape
    edit_json .agents/skill-lock.json '.skills = []'
    expect_error '.agents/skill-lock.json: invalid JSON structure'

    new_fixture invalid-tool-inventory-shape
    edit_json .agents/tool-versions.json '.tools = {}'
    expect_error '.agents/tool-versions.json: invalid JSON structure'

    new_fixture parent-after-child
    add_tree '["ghost/child"]
label = "Child"
tools = ["fixture-tool"]

["ghost"]
label = "Ghost"'
    expect_error 'ghost/child: declare the parent "ghost" first'
}

case_future_element() {
    local fixture output
    # A selected branch also selects an element added to it later: the stored
    # selection does not change. Drive the fixture checkout's public command.
    new_fixture future-element
    add_tree '["dev/lint/ghost"]
label = "Ghost linter"
files = ["README.md"]'
    printf '%s\n' 'DOTFILES_SELECTION=dev/lint,-dev/lint/shellcheck' \
        >"${tmp_dir}/future.env"
    output="$(DOTFILES_ENV_FILE="${tmp_dir}/future.env" DOTFILES_RUNNER=make \
        make --no-print-directory -C "$fixture" groups 2>&1)" ||
        fail "make groups failed on the fixture: ${output}"
    grep -Eq '^    ✓     dev/lint/ghost +Ghost linter$' <<<"$output" ||
        fail "a new element of a selected branch is not selected:"$'\n'"${output}"
    grep -Eq '^    ○     dev/lint/shellcheck +ShellCheck$' <<<"$output" ||
        fail "the exclusion next to a new element was lost:"$'\n'"${output}"
}

smoke_parallel_init "${tmp_dir}/parallel" 6
smoke_parallel_add "checkout-checks" case_checkout_checks
smoke_parallel_add "picker-pty" case_picker_pty
smoke_parallel_add "faults-tools-links-apps" fault_group_tools_links_apps
smoke_parallel_add "faults-entries-derived" fault_group_entries_and_derived
smoke_parallel_add "faults-structure-shapes" fault_group_structure_and_shapes
smoke_parallel_add "future-element" case_future_element
smoke_parallel_wait

echo "[OK] Install tree converts to JSON and matches the inventories."
