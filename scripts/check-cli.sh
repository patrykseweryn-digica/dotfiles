#!/bin/bash
# Test public commands with real selection rules and no live installers.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home" DOTFILES_ENV_FILE="$scratch/env"
export HAS_SUDO=false DOTFILES_PLATFORM=linux DOTFILES_SCREEN=no
mkdir -p "$HOME" "$scratch/repo/scripts"
cd "$scratch/repo"
cp "$root"/{Makefile,justfile,.env.example} .
cp "$root/install.sh" installer.sh
ln -s "$root"/scripts/{cli.sh,groups.sh,managed-links.sh,work-identity.sh,install-tree.py} scripts/
cat >install.sh <<'EOF'
#!/bin/bash
source ./installer.sh
ensure_jq() { return "${JQ_EXIT:-0}"; }
install_tools() { return "${TOOLS_EXIT:-0}"; }
install_uv() { :; }
install_zsh() { :; }
install_oh_my_zsh() { :; }
install_node() { :; }
activate_node() { :; }
install_developer_tools() { :; }
install_tmux_plugins() { :; }
sync_agent_config() { return "${AGENTS_EXIT:-0}"; }
setup_dotfiles() {
    echo "Reached setup"
    if [ -n "${TEST_LINKS:-}" ]; then update_managed_links; fi
}
main "$@"
EOF
chmod +x install.sh
printf 'EMAIL=test@example.org\nDOTFILES_SELECTION=dev/hooks/repository\n' >"$DOTFILES_ENV_FILE"

# Help and bad arguments must not even start the installer or test hooks.
(
    mkdir -p "$scratch/cli/scripts"
    cd "$scratch/cli"
    cp "$root"/{Makefile,justfile} .
    ln -s "$root"/scripts/{cli,menu,doctor,sync-local,groups,checkout}.sh scripts/
    for cmd in install.sh sync-agents.sh scripts/test.sh; do
        printf '%s\n' '#!/bin/bash' 'echo "${0##*/} $*" >>"$HOME/dispatch"' >"$cmd"
        chmod +x "$cmd"
    done
    cat >scripts/build-architecture.py <<'PY'
import sys
from pathlib import Path
if sys.argv[1:] != ["--check"]:
    Path("map").write_text("rewritten")
PY
    echo stale >map
    cp "$DOTFILES_ENV_FILE" "$scratch/before"
    invoke() {
        if [ "$runner" = make ]; then
            make "$1" "ARGS=$2"
        else
            just "$1" "$2"
        fi
    }
    reject() {
        if "$@" </dev/null >"$scratch/rejected" 2>&1; then
            echo "Unexpected success: $*" >&2
            exit 1
        fi
    }
    for runner in make just; do
        command -v "$runner" >/dev/null || continue
        : >"$HOME/dispatch"
        output="$("$runner" help)"
        [[ "$output" == *"--timings"* && "$output" == *"--check"* && "$output" == *"--verbose"* ]]
        for action in install status sync upgrade configure groups enable disable export test architecture; do
            output="$(invoke "$action" --help)"
            [[ "$output" == *"Usage:"* && "$output" == *"$action"* ]]
            reject invoke "$action" --unknown
        done
        reject invoke sync --upgrade
        reject invoke install --debug
        reject invoke disable '$(touch unexpected)'
        reject invoke install '$(shell touch unexpected)'
        reject invoke install '; touch unexpected'
        if [ "$runner" = make ]; then
            reject make enable path=agents ARGS=apps
            reject make install path=agents
            reject make install ARG=--help
            reject make export-skills ARGS=--unknown
            reject make install extra
            reject make disable 'path=$(shell touch unexpected)'
        else
            reject just install --sudo extra
            reject just enable agents apps
        fi
        [ ! -e unexpected ] && [ ! -s "$HOME/dispatch" ] || exit 1
        cmp "$scratch/before" "$DOTFILES_ENV_FILE"
        invoke architecture --check
        grep -qx stale map
        invoke install --sudo
        invoke test --timings
        invoke export skills
        [[ "$(<"$HOME/dispatch")" == $'install.sh --sudo\ntest.sh --timings\nsync-agents.sh export skills' ]]
    done
)

for runner in make just; do
    command -v "$runner" >/dev/null || continue
    for category in settings mcp skills plugins tools; do
        args=(export "$category")
        [ "$runner" != make ] || args=("export-$category")
        output="$(SYNC_AGENTS=/bin/echo "$runner" "${args[@]}")"
        [[ "$output" == "export $category" ]] || exit 1
    done
    output="$("$runner" install)"
    [[ "$output" == *"Installation complete!"* ]]
    [[ "$output" == *"needs a screen"* && "$output" == *"requires dev/hooks/prek"* ]] || exit 1
    if [ "$runner" = make ]; then
        # The PyPI package named just is not the command runner.
        mkdir -p "$scratch/wrong-just" "$scratch/right-just"
        printf '#!/bin/sh\necho ModuleNotFoundError >&2\nexit 1\n' >"$scratch/wrong-just/just"
        printf '#!/bin/sh\necho just 1.60.0\n' >"$scratch/right-just/just"
        chmod +x "$scratch"/{wrong,right}-just/just
        output="$(PATH="$scratch/wrong-just:$PATH" make install)"
        [[ "$output" == *"uv tool install rust-just"* && "$output" == *"wrong-just/just is not"* ]] || exit 1
        output="$(PATH="$scratch/right-just:$PATH" make install)"
        [[ "$output" != *"rust-just"* ]] || exit 1
    fi
    if output="$(TOOLS_EXIT=42 "$runner" install 2>&1)"; then exit 1; fi
    [[ "$output" == *"Reached setup"* && "$output" == *"failed: CLI tools"* ]] || exit 1
    [[ "$output" == *"Installation incomplete"* && "$output" != *"Installation complete!"* ]] || exit 1
    # An external agent provider must not stop the steps after it.
    printf 'EMAIL=test@example.org\nDOTFILES_SELECTION=dev/hooks/repository,agents/config\n' >"$DOTFILES_ENV_FILE"
    if output="$(AGENTS_EXIT=44 "$runner" install 2>&1)"; then exit 1; fi
    [[ "$output" == *"failed: agent config"* && "$output" == *"ok: tmux plugins"* ]] || exit 1
    printf 'EMAIL=test@example.org\nDOTFILES_SELECTION=dev/hooks/repository\n' >"$DOTFILES_ENV_FILE"
    if output="$(JQ_EXIT=43 "$runner" install 2>&1)"; then exit 1; fi
    [[ "$output" == *"failed: jq"* && "$output" != *"Running optional step"* ]] || exit 1
    [[ "$output" != *"Reached setup"* && "$output" != *"Installation complete!"* ]] || exit 1
done

# Exercise the real entry points against a separate, offline Git checkout.
cd "$root"
export DOTFILES_DIR="$scratch/checkout" EXPORT_GIT_DIR="$scratch/checkout"
export STATE_PLAN="$scratch/plan" UPDATE_SCRIPT="$scratch/apply"
git init -q "$DOTFILES_DIR"
printf 'base\n' >"$DOTFILES_DIR/tracked"
touch "$DOTFILES_DIR/unchanged"
git -C "$DOTFILES_DIR" add .
git -C "$DOTFILES_DIR" -c user.name=test -c user.email=test@example.org commit -qm base
printf '#!/bin/bash\ntouch "%s/applied"\n' "$scratch" >"$UPDATE_SCRIPT"
chmod +x "$UPDATE_SCRIPT"
printf '#!/bin/bash\ncat "%s/rows"\n' "$scratch" >"$scratch/plan"
chmod +x "$scratch/plan"
check_status() {
    DOTFILES_RUNNER='make' DOTFILES_VERBOSE=0 "$root/scripts/doctor.sh" "$@"
}
check_report() {
    PYTHONPATH="$root/scripts" python3 - "$1" "$2" <<'PY'
import sys
from machine_status import inspect_machine
report = inspect_machine()
assert report is not None
assert (report.next_step, report.checkout) == tuple(sys.argv[1:]), report
assert any(row.category == 'tools' for row in report.checks) or report.checkout == 'dirty'
PY
}
printf 'PASS\ttools\tnone\tOK\nSKIP\tapps\tnone\tLinux only\n' >"$scratch/rows"
check_report none clean
summary="$(check_status)"
[[ "$summary" == *"No action needed"* && "$summary" != *"[PASS]"* && "$summary" != *"[SKIP]"* ]] || exit 1
details="$(check_status --verbose)"
[[ "$details" == *"[PASS] tools:"* && "$details" == *"[SKIP] apps:"* ]] || exit 1
printf 'UPDATE\tshell\tupdate\tDrift\n' >>"$scratch/rows"
[[ "$(check_status)" == *"Next: make sync"* ]]
check_report sync clean
printf 'EXPORT\tplugins\texport\tNew plugin\n' >>"$scratch/rows"
check_report export clean
summary="$(check_status)"
[[ "$summary" == *"Next: make export"* && "$summary" != *"make sync"* ]] || exit 1
printf 'FAIL\twork\tnone\tMissing setting\n' >>"$scratch/rows"
check_report resolve clean
if summary="$(check_status)"; then exit 1; fi
[[ "$summary" == *"[FAIL] work:"* && "$summary" != *"Next: make export"* ]] || exit 1

printf 'UPDATE\tshell\tupdate\tDrift\n' >"$scratch/rows"
for state in unstaged staged untracked; do
    case "$state" in
    unstaged) echo change >>"$DOTFILES_DIR/tracked" ;;
    staged) git -C "$DOTFILES_DIR" add tracked ;;
    untracked)
        git -C "$DOTFILES_DIR" restore --staged --worktree tracked
        echo change >"$DOTFILES_DIR/new"
        ;;
    esac
    # Change inode without changing content: a normal git status refreshes the index.
    rm "$DOTFILES_DIR/unchanged"
    touch "$DOTFILES_DIR/unchanged"
    cp "$DOTFILES_DIR/.git/index" "$scratch/index"
    cp "$DOTFILES_DIR/tracked" "$scratch/expected"
    for runner in make just; do
        command -v "$runner" >/dev/null || continue
        summary="$("$runner" status)"
        [[ "$summary" == *"Drift"* && "$summary" == *"Next: git status"* ]] || exit 1
        [[ "$summary" != *"Next: $runner sync"* ]]
        for action in sync upgrade export; do
            if output="$("$runner" "$action" </dev/null 2>&1)"; then exit 1; fi
            [[ "$output" == *"git status"* && "$output" == *"commit"* && "$output" == *"stash"* ]] || exit 1
            [[ "$output" != *"or export"* ]]
        done
    done
    check_report git dirty
    cmp "$scratch/index" "$DOTFILES_DIR/.git/index"
    cmp "$scratch/expected" "$DOTFILES_DIR/tracked"
    [ ! -e "$scratch/applied" ] && [ ! -e "$DOTFILES_DIR/.git/FETCH_HEAD" ] || exit 1
done
grep -qx change "$DOTFILES_DIR/new"
printf 'EXPORT\tplugins\texport\tNew plugin\n' >>"$scratch/rows"
[[ "$(check_status)" == *"Next: git status"* ]]
printf 'PASS\ttools\tnone\tOK\n' >"$scratch/rows"
[[ "$(check_status)" == *"No action needed"* ]]

# Run the real sync and upgrade workflows against a local upstream. Only
# installation, tool execution, the plan and the open-file probe are stubs.
(
    rm "$DOTFILES_DIR/new"
    git clone -q --bare "$DOTFILES_DIR" "$scratch/upstream"
    git -C "$DOTFILES_DIR" remote add origin "$scratch/upstream"
    git -C "$DOTFILES_DIR" fetch -q origin
    branch="$(git -C "$DOTFILES_DIR" branch --show-current)"
    git -C "$DOTFILES_DIR" branch -q -u "origin/$branch"
    export UPDATE_SCRIPT="$root/scripts/update-local.sh" INSTALL_SCRIPT="$scratch/setup"
    echo 'activate_node() { :; }' >"$INSTALL_SCRIPT"
    export CORE_TOOLS="$scratch/core" AGENT_TOOLS="$scratch/agent" SYNC_AGENTS="$scratch/agents"
    export GUI_APPS="$scratch/apps" PATH="$scratch:$PATH" GIT_ALLOW_PROTOCOL=file
    for cmd in "$CORE_TOOLS" "$AGENT_TOOLS" "$SYNC_AGENTS" "$GUI_APPS"; do
        printf '%s\n' '#!/bin/bash' 'echo "${0##*/} $*" >>"$HOME/calls"' >"$cmd"
        chmod +x "$cmd"
    done
    printf '%s\n' '#!/bin/bash' 'case "$*" in *1.8.0) exit 0 ;; *) exit 1 ;; esac' >"$scratch/lsof"
    chmod +x "$scratch/lsof"
    echo DOTFILES_SELECTION=agents >"$DOTFILES_ENV_FILE"
    cat >"$STATE_PLAN" <<'EOF'
#!/bin/bash
case "$1" in
    settings)
        printf 'UPDATE\tsettings\tupdate\tPending repo settings\n'
        printf 'EXPORT\tsettings\texport\tLocal preference\n' ;;
    mcp) printf 'PASS\tmcp\tnone\tMCP only\n' ;;
    tools)
        if grep -qx 'core install' "$HOME/calls"; then
            printf 'PASS\ttools\tnone\tReady\n'
        else
            printf 'UPDATE\ttools\tupdate\tMissing tool\n'
        fi ;;
    all)
        if [ ! -e "$HOME/local-skill" ]; then
            printf 'PASS\tall\tnone\tReady\n'
            exit
        fi
        printf 'FAIL\tskills\tupdate\tStale links\n'
        printf 'EXPORT\tskills\texport\tLocal skill mine\n'
        if grep -qx 'agents push-mcp' "$HOME/calls"; then
            printf 'PASS\tmcp\tnone\tReady\n'
        else
            printf 'UPDATE\tmcp\tupdate\tMissing server\n'
        fi ;;
    skills) printf 'PASS\t%s\tnone\tReady\n' "$1" ;;
    *) exit 1 ;;
esac
EOF
    versions="$HOME/.local/share/claude/versions"
    mkdir -p "$versions" "$HOME/.local/bin"
    ln -s "$versions/1.10.0" "$HOME/.local/bin/claude"
    printf '#!/bin/bash\nexit 0\n' >"$versions/1.10.0"
    chmod +x "$versions/1.10.0"
    for runner in make just; do
        command -v "$runner" >/dev/null || continue
        touch "$versions"/{1.8.0,1.9.0,2.0.0,1.5.0-rc}
        : >"$HOME/calls"
        if [ "$runner" = make ]; then
            view=(path=agents/mcp)
            status_args=('ARGS=mcp --verbose')
            sync_args=(ARGS=tools)
            upgrade_args=(ARGS=skills)
        else
            view=(agents/mcp)
            status_args=(mcp --verbose)
            sync_args=(tools)
            upgrade_args=(skills)
        fi
        # A local skill holds back the skills only. The rest still applies.
        touch "$HOME/local-skill"
        for action in sync upgrade; do
            : >"$HOME/calls"
            if output="$("$runner" "$action" 2>&1)"; then exit 1; fi
            [[ "$output" == *"[BLOCKED] skills: Local skill mine"* && "$output" == *"$runner export"* ]] || exit 1
            [[ "$output" == *"[RESULT] EXPORT"* && "$output" != *"[PROBLEM]"* ]] || exit 1
            grep -qx 'agents push-mcp' "$HOME/calls"
            if grep -E 'push-skills|skills-update' "$HOME/calls"; then exit 1; fi
        done
        rm "$HOME/local-skill"
        touch "$versions/1.9.0"
        : >"$HOME/calls"
        # Settings share files with MCP and hooks, so nothing here may run.
        scope=settings
        [ "$runner" != make ] || scope=ARGS=settings
        for action in sync upgrade; do
            if output="$("$runner" "$action" "$scope" 2>&1)"; then exit 1; fi
            [[ "$output" == *"Local preference"* && "$output" == *"$runner export"* ]] || exit 1
            [ ! -s "$HOME/calls" ] || exit 1
        done
        # An old group key must stop the run, not quietly skip its elements.
        echo DOTFILES_GROUPS=core,agents >"$DOTFILES_ENV_FILE"
        for action in status sync upgrade; do
            if output="$("$runner" "$action" 2>&1)"; then exit 1; fi
            [[ "$output" == *DOTFILES_GROUPS* && "$output" == *"$runner configure"* ]] || exit 1
            [ ! -s "$HOME/calls" ] || exit 1
        done
        echo DOTFILES_SELECTION=agents >"$DOTFILES_ENV_FILE"
        output="$("$runner" groups "${view[@]}")"
        [[ "$output" == *agents/mcp/exa* && "$output" != *agents/skills* ]]
        output="$("$runner" status "${status_args[@]}")"
        [[ "$output" == *"MCP only"* ]]
        "$runner" sync "${sync_args[@]}" >/dev/null
        [[ "$(<"$HOME/calls")" == $'core install\nagent install' ]]
        : >"$HOME/calls"
        "$runner" upgrade "${upgrade_args[@]}" >/dev/null
        [[ "$(<"$HOME/calls")" == 'agents skills-update' ]]
        [ -e "$versions/1.9.0" ]
        : >"$HOME/calls"
        "$runner" sync >/dev/null
        [ ! -s "$HOME/calls" ] && [ -e "$versions/1.9.0" ] || exit 1
        "$runner" upgrade >/dev/null
        grep -qx 'core update' "$HOME/calls"
        [ ! -e "$versions/1.9.0" ]
        for ver in 1.8.0 1.10.0 2.0.0 1.5.0-rc; do [ -e "$versions/$ver" ]; done
        # A branch behind the default one must not undo newer settings.
        stale="stale-$runner"
        git -C "$DOTFILES_DIR" switch -q -c "$stale"
        git -C "$DOTFILES_DIR" push -q -u origin "$stale"
        git -C "$DOTFILES_DIR" remote set-head origin "$branch"
        git -C "$DOTFILES_DIR" switch -q "$branch"
        git -C "$DOTFILES_DIR" -c user.name=test -c user.email=test@example.org \
            commit -q --allow-empty -m "newer font"
        git -C "$DOTFILES_DIR" push -q origin "$branch"
        git -C "$DOTFILES_DIR" switch -q "$stale"
        for action in sync upgrade; do
            : >"$HOME/calls"
            if output="$("$runner" "$action" "${sync_args[@]}" 2>&1)"; then exit 1; fi
            [[ "$output" == *"$stale lacks 1 commit"* && "$output" == *"newer font"* ]] || exit 1
            [ ! -s "$HOME/calls" ] || exit 1
        done
        DOTFILES_ALLOW_STALE=1 "$runner" sync "${sync_args[@]}" >/dev/null
        [ -s "$HOME/calls" ] || exit 1
        : >"$HOME/calls"
        git -C "$DOTFILES_DIR" merge -q "origin/$branch"
        "$runner" sync "${sync_args[@]}" >/dev/null
        [ -s "$HOME/calls" ] || exit 1
        git -C "$DOTFILES_DIR" switch -q "$branch"
    done
)
printf 'EMAIL=test@example.org\nDOTFILES_SELECTION=dev/hooks/repository\n' >"$DOTFILES_ENV_FILE"

# Use the stubbed installer but real link deployment and state planning.
unset DOTFILES_DIR STATE_PLAN
cd "$scratch/repo"
owner="$(pwd -P)"
other="$scratch/second worktree"
ln -s "$root"/scripts/{doctor,checkout,state-plan,sync-local,sync-report,operation}.sh scripts/
mkdir scripts/agents
ln -s "$root/scripts/agents/export-publish.sh" scripts/agents/
mkdir bootstrap.d
ln -s "$root/bootstrap.d/02-zsh.sh" bootstrap.d/
mkdir -p config/git "$HOME/.config/git"
touch .zshrc config/git/ignore
git init -q
git add .
git -c user.name=test -c user.email=test@example.org commit -qm base
git worktree add -q --detach "$other"
export TEST_LINKS=1 MANAGED_LINKS_FILE="$scratch/links.json"
jq '{links: [.links[] | select(.target == ".zshrc" or .target == ".config/git/ignore")]}' \
    "$root/config/managed-links.json" >"$MANAGED_LINKS_FILE"
export SYNC_AGENTS=/usr/bin/true AGENT_TOOLS=/usr/bin/true CORE_TOOLS=/usr/bin/true
export GUI_APPS=/usr/bin/true NODE_CHECK=/dev/null
cd "$other"
for runner in make just; do
    command -v "$runner" >/dev/null || continue
    printf 'EMAIL=test@example.org\nDOTFILES_SELECTION=git/config/ignore\n' >"$DOTFILES_ENV_FILE"
    ln -s "$owner/config/git/ignore" "$HOME/.config/git/ignore"
    ln -s "$owner/missing" "$HOME/.zshrc"
    for action in status sync upgrade install enable; do
        args=("$action")
        if [ "$action" = enable ]; then
            printf 'EMAIL=test@example.org\nDOTFILES_SELECTION=-git/config/ignore\n' >"$DOTFILES_ENV_FILE"
            if [ "$runner" = make ]; then args+=(path=git/config/ignore); else args+=(git/config/ignore); fi
        fi
        if output="$("$runner" "${args[@]}" </dev/null 2>&1)"; then exit 1; fi
        [[ "$output" == *"belongs to another worktree"* && "$output" == *"$owner"* ]] || exit 1
        [[ "$output" != *"Next: $runner sync"* && "$output" != *"Reached setup"* ]] || exit 1
        [ "$(readlink "$HOME/.config/git/ignore")" = "$owner/config/git/ignore" ]
        [ "$(readlink "$HOME/.zshrc")" = "$owner/missing" ]
    done
    [ ! -e "$(git rev-parse --git-path FETCH_HEAD)" ]
    grep -qx 'DOTFILES_SELECTION=-git/config/ignore' "$DOTFILES_ENV_FILE"
    rm "$HOME/.config/git/ignore"
    # Enabling a link installs only that link. A second call must not repair it.
    mkdir -p .agents
    cp "$root/.agents/tool-versions.json" .agents/
    "$runner" "${args[@]}" >/dev/null
    [ "$HOME/.config/git/ignore" -ef config/git/ignore ]
    [ "$(readlink "$HOME/.zshrc")" = "$owner/missing" ]
    rm "$HOME/.config/git/ignore"
    "$runner" "${args[@]}" | grep 'already selected'
    [ ! -e "$HOME/.config/git/ignore" ]
    rm .agents/tool-versions.json
    if output="$("$runner" status 2>&1)"; then exit 1; fi
    [[ "$output" == *"missing or broken"* && "$output" == *"Next: $runner sync"* ]] || exit 1
    "$runner" install >/dev/null
    [ "$HOME/.zshrc" -ef .zshrc ] && [ "$HOME/.config/git/ignore" -ef config/git/ignore ] || exit 1
    output="$("$runner" status)"
    [[ "$output" != *"[FAIL] links"* ]] || exit 1
    rm "$HOME/.config/git/ignore" "$HOME/.zshrc"
done
