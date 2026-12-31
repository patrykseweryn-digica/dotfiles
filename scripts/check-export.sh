#!/bin/bash
# Exercise the real export transaction, not the live settings or checkout.
set -euo pipefail
unset CDPATH
# A Git hook exports GIT_DIR, which would point the fixtures at the real repo.
# shellcheck disable=SC2046 # Variable names contain no spaces.
unset $(git rev-parse --local-env-vars)
DOTFILES_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# Real tools before mise shims, which fail under the scratch HOME below.
# shellcheck source=scripts/host-tools.sh
source "$DOTFILES_DIR/scripts/host-tools.sh"
# shellcheck source=scripts/agents/export.sh
source "$DOTFILES_DIR/scripts/agents/export.sh"
sandbox="$(mktemp -d)"
trap 'rm -rf "$sandbox"' EXIT
export HOME="$sandbox"
cd "$sandbox"

# Replace only the interactive input and live providers. Unmarked entries and
# entire skipped files must survive, even between two marked files.
# shellcheck disable=SC2034 # Sourced export functions read the fixture paths.
(
    QUIET=false
    mark=''
    CODEX_CONFIG=missing
    MCP_SERVERS=mcp.json
    PLUGIN_MANIFEST=plugins.json
    TOOL_INVENTORY=tools.json
    SKILL_LOCK_REPO=skills.json
    CODEX_SETTINGS_TEMPLATE=codex.toml
    CLAUDE_TEMPLATE_FILE=claude.json
    PI_SETTINGS_TEMPLATE=pi.json
    CLAUDE_SETTINGS_FILE="live-claude.json"
    PI_SETTINGS_FILE="live-pi.json"
    source "$DOTFILES_DIR/scripts/agents/common.sh"
    source "$DOTFILES_DIR/scripts/agents/plugins.sh"
    source "$DOTFILES_DIR/scripts/agents/pi.sh"
    require_clean_export_checkout() { :; }
    require_export_picker() { :; }
    resume_export_branch() { :; }
    prepare_export_publish() { :; }
    # Match "id action kind name" rows, as the menu writes them.
    pick_export_changes() {
        jq -r '.[] | [.id, .action, .kind, .name] | @tsv' "$1/rows.json" >"$1/all"
        grep -E "$mark" "$1/all" >"$1/selected" || true
        grep -E "${undo:-^$}" "$1/all" >"$1/undone" || true
        [ -s "$1/selected" ] || [ -s "$1/undone" ] || rm "$1/selected"
    }
    codex_toml() { command cp codex.toml "$2"; }
    build_mcp_candidate() {
        [ "$2" = true ] || return 1
        echo '{"one":{},"two":{}}' >"$1"
    }
    validate_mcp_candidate() { :; }
    build_plugin_candidate() {
        echo '{"plugins":{"one":{"claude":"one@store"},"two":{"codex":"plugin_two"}},"marketplaces":{"store":{"repo":"test/store"}}}' >"$1"
    }
    build_skill_export_candidate() { echo '{"skills":{"other":{}}}' >"$1"; }
    preflight_skill_candidate() { exit 1; } # Unmarked skills must not trigger a fetch.
    AGENT_TOOLS=test_tools
    test_tools() { echo '{"tools":[{"name":"one","command":"a"},{"name":"two","command":"b"}]}' >"$2"; : >"$3"; }
    touch codex.toml
    echo '{}' >mcp.json
    echo '{"marketplaces":{},"plugins":{}}' >plugins.json
    echo '{"tools":[]}' >tools.json
    echo '{"skills":{}}' >skills.json
    for runtime in pi claude; do
        echo '{"one":false,"two":false}' >"$runtime.json"
        echo '{"one":true,"two":true,"extra":true}' >"live-$runtime.json"
    done

    if cmd_export wrong 2>/dev/null || cmd_export mcp plugins 2>/dev/null; then exit 1; fi
    mark=absent cmd_export mcp <<<y >log
    mark=one cmd_export mcp <<<n >log
    jq -e '. == {}' mcp.json >/dev/null
    mark=one cmd_export mcp <<<y >log
    jq -e 'keys == ["one"]' mcp.json >/dev/null
    mark=one cmd_export settings <<<y >log
    jq -es 'all(.[]; . == {one:true,two:false})' pi.json claude.json >/dev/null
    if mark=one cmd_export plugins <<<y >log 2>&1; then exit 1; fi
    grep -q 'needs store' log
    mark='one|store' cmd_export plugins <<<y >log
    jq -e '.plugins == {one:{claude:"one@store"}}' plugins.json >/dev/null
    mark=two cmd_export tools <<<y >log
    jq -e '[.tools[].name] == ["two"]' tools.json >/dev/null
    # Exercise selection across categories without requiring a terminal in CI.
    root="$sandbox/staging"
    command mkdir "$root"
    EXPORT_TARGETS=() EXPORT_CANDIDATES=() EXPORT_LABELS=()
    plan_export "$root" ''
    mark=$'^(pi|tools):' select_export_changes "$root"
    [[ "${EXPORT_TARGETS[*]}" == 'pi.json tools.json' ]] || exit 1
    [ "$UNDO_COUNT" = 0 ]
    rm -rf "$root"
    # Save one change and undo another. The third stays as it is.
    echo '{"one":false,"two":false,"three":false}' >pi.json
    echo '{"one":true,"two":true,"three":true,"extra":true}' >live-pi.json
    cp live-claude.json claude.json
    PI_AGENT_DIR="$sandbox" mark=$'\tone$' undo=$'\ttwo$' cmd_export settings <<<y >log
    jq -e '. == {one:true,two:false,three:false}' pi.json >/dev/null
    jq -e '. == {one:true,two:false,three:true,extra:true}' live-pi.json >/dev/null
    grep -q 'undo 1 on this machine; save 1 to the checkout only' log
    # An undo alone needs no repository change. Cancelling changes nothing.
    mark=absent undo=$'\tthree$' cmd_export settings <<<n >log
    jq -e '.three' live-pi.json >/dev/null
    mark=absent undo=$'\tthree$' cmd_export settings <<<y >log
    jq -e '.three == false and .extra' live-pi.json >/dev/null
    jq -e '.three == false' pi.json >/dev/null
    jq -e '.three' "$(find .dotfiles-backup -name live-pi.json -newer pi.json | tail -1)" >/dev/null
    # Never remove a marketplace that a remaining plugin needs.
    echo '{"marketplaces":{},"plugins":{}}' >plugins.json
    if mark=absent undo=store cmd_export plugins <<<y >log 2>&1; then exit 1; fi
    grep -q 'needs store' log
    if mark=absent undo='two.codex' cmd_export plugins <<<y >log 2>&1; then exit 1; fi
    grep -q 'Codex account' log
    # Before the first install no live settings exist. Skip them, change nothing.
    (
        codex_toml() { exit 1; }
        CODEX_CONFIG=none CLAUDE_SETTINGS_FILE=none PI_SETTINGS_FILE=none
        cat pi.json claude.json codex.toml >before
        cmd_export settings >log
        [ "$(grep -c '^\[SKIP\] .* settings: none does not exist$' log)" = 3 ]
        cat pi.json claude.json codex.toml | cmp - before
    )
    echo 'Selective export passed'
)

# Undo each kind against fixture files. Only agent CLIs and downloads are fake.
# shellcheck disable=SC2030,SC2031,SC2034 # The subshell holds every fixture.
(
    export HOME="$sandbox/undo"
    command mkdir -p "$HOME"/{bin,.agents/skills/{new,kept},.claude/{skills,plugins},lib/node_modules/pkg}
    cd "$HOME"
    QUIET=false
    AGENT_SKILLS_DIR="$HOME/.agents/skills"
    CLAUDE_SKILLS_DIR="$HOME/.claude/skills"
    AGENT_DOCS_DIR="$HOME/.agents/docs"
    SKILL_LOCK_LIVE="$HOME/.agents/.skill-lock.json"
    CLAUDE_SETTINGS_FILE="$HOME/.claude/settings.json"
    CLAUDE_USER_CONFIG="$HOME/.claude.json"
    PI_SETTINGS_FILE="$HOME/pi.json"
    PI_MCP_CONFIG="$HOME/pi-mcp.json"
    CODEX_CONFIG="$HOME/config.toml"
    CODEX_SETTINGS_TEMPLATE="$HOME/template.toml"
    MCP_SERVERS=/dev/null
    PLUGIN_MANIFEST="$HOME/plugins.json"
    source "$DOTFILES_DIR/scripts/agents/common.sh"
    source "$DOTFILES_DIR/scripts/agents/skills.sh"
    source "$DOTFILES_DIR/scripts/agents/plugins-claude.sh"
    # Keep the real renderer, but use a Python that already has tomlkit.
    codex_toml() {
        uv run --quiet --no-project --script "$DOTFILES_DIR/scripts/codex-toml.py" \
            "$1" "$CODEX_CONFIG" "$CODEX_SETTINGS_TEMPLATE" "$MCP_SERVERS" "$2"
    }
    operation_run() { while [ "$1" != -- ]; do shift; done; shift; "$@"; }
    for cli in claude codex npm; do
        printf '#!/bin/sh\necho "%s $*" >>"$HOME/calls"\n' "$cli" >"bin/$cli"
        chmod +x "bin/$cli"
    done
    PATH="$HOME/bin:$PATH"
    cleanup_staged_skills() { :; }
    stage_locked_skills() {
        [ ! -e offline ] || return 1
        STAGED_SKILLS_ROOT="$HOME/stage"
        STAGED_SKILLS_HOME="$STAGED_SKILLS_ROOT/home"
        STAGED_SKILL_LOCK="$STAGED_SKILLS_ROOT/lock.json"
        command mkdir -p "$STAGED_SKILLS_HOME/.agents/skills/gone"
        touch "$STAGED_SKILLS_HOME/.agents/skills/gone/SKILL.md"
        jq '.skills[].skillFolderHash = "abc"' "$SKILL_LOCK_REPO" >"$STAGED_SKILL_LOCK"
    }
    touch .agents/skills/{new,kept}/SKILL.md
    ln -s "$AGENT_SKILLS_DIR/new" .claude/skills/new
    echo '{"skills":{"new":{"source":"a/b"},"kept":{"source":"a/b"}}}' >"$SKILL_LOCK_LIVE"
    echo '{"skills":{"gone":{"source":"a/c"}}}' >"$APPLIED_SKILL_LOCK"
    echo '{"permissions":{"allow":["Bash(new)","mcp__mine__*","mcp__other__*"],"deny":["x"]},"model":"local"}' >"$CLAUDE_SETTINGS_FILE"
    echo '{"secret":"keep","mcpServers":{"mine":{},"other":{}}}' >"$CLAUDE_USER_CONFIG"
    echo '{"mcpServers":{"mine":{},"other":{}}}' >"$PI_MCP_CONFIG"
    echo '{"plugins":{"local@store":[{"scope":"user"}]}}' >.claude/plugins/installed_plugins.json
    echo '{}' >plugins.json
    printf 'model = "repo"\n[tui]\nnotify = true\n' >template.toml
    cat >config.toml <<'TOML'
# mine
model = "local"
[tui]
notify = false # note
extra = 1
[mcp_servers.mine]
command = "a"
[projects."/x"]
trust = "yes"
[mcp_servers.other]
command = "b"
TOML
    ln -s ../lib/node_modules/pkg/cli.js bin/tool
    touch lib/node_modules/pkg/cli.js
    chmod +x lib/node_modules/pkg/cli.js
    cat >undo.json <<'JSON'
[{"kind":"claude","action":"CHANGE","name":"permissions","path":["permissions"],"before":{"allow":["Bash(old)"]}},
 {"kind":"codex","action":"CHANGE","name":"tui","path":["tui"],"before":null},
 {"kind":"mcp","action":"ADD","name":"mine","path":["mine"],"before":null},
 {"kind":"plugins","action":"ADD","name":"marketplaces.store","path":["marketplaces","store"],"before":null,"after":{"source":"github","repo":"a/store"}},
 {"kind":"plugins","action":"ADD","name":"local.claude","path":["plugins","local","claude"],"before":null,"after":"local@store"},
 {"kind":"plugins","action":"REMOVE","name":"codexPlugins.p@m","path":["codexPlugins","p@m"],"before":"p@m","after":null},
 {"kind":"skills","action":"ADD","name":"new","path":["skills","new"],"before":null},
 {"kind":"skills","action":"REMOVE","name":"gone","path":["skills","gone"],"before":{"source":"a/c"}},
 {"kind":"tools","action":"ADD","name":"pkg (tool)","path":["tools","pkg","tool"],"before":null}]
JSON
    UNDO_COUNT=9
    undo_export_changes undo.json >log 2>&1 || { cat log; exit 1; }
    jq -e '. == {model:"local",permissions:{allow:["Bash(old)","mcp__other__*"],deny:["x"]}}' "$CLAUDE_SETTINGS_FILE" >/dev/null
    jq -e '. == {secret:"keep",mcpServers:{other:{}}}' "$CLAUDE_USER_CONFIG" >/dev/null
    jq -e '.mcpServers == {other:{}}' "$PI_MCP_CONFIG" >/dev/null
    ! grep -q mcp_servers.mine config.toml || exit 1
    for text in '# mine' 'model = "local"' 'notify = true' 'extra = 1' 'mcp_servers.other' 'trust = "yes"'; do
        grep -qF "$text" config.toml
    done
    [ ! -e .agents/skills/new ]
    [ ! -L .claude/skills/new ]
    [ -e .agents/skills/kept/SKILL.md ]
    [ -f .claude/skills/gone/SKILL.md ]
    jq -e '(.skills | keys) == ["gone","kept"]' "$SKILL_LOCK_LIVE" >/dev/null
    # Recorded as applied from the repo, so sync does not report it again.
    jq -e '.skills == {gone:{source:"a/c"}}' "$APPLIED_SKILL_LOCK" >/dev/null
    printf '%s\n' 'claude plugin uninstall local@store --scope user --keep-data -y' \
        'codex plugin add p@m' "npm uninstall --global --prefix $HOME pkg" \
        'claude plugin marketplace remove store' | cmp - calls
    backup="$(echo .dotfiles-backup/export-undo.*)$HOME"
    [ -f "$backup/.agents/skills/new/SKILL.md" ]
    jq -e '.mcpServers.mine' "$backup/.claude.json" >/dev/null
    grep -q 'model = "local"' "$backup/config.toml"
    # A failed download leaves the installed skill, and the rest still runs.
    touch offline
    echo '[{"kind":"skills","action":"CHANGE","name":"kept","path":["skills","kept"],"before":{"source":"a/d"}},
        {"kind":"mcp","action":"ADD","name":"other","path":["other"],"before":null}]' >undo.json
    if UNDO_COUNT=2 undo_export_changes undo.json >log 2>&1; then exit 1; fi
    grep -q 'Could not undo skills: kept' log
    [ -f .agents/skills/kept/SKILL.md ]
    jq -e '.mcpServers == {}' "$CLAUDE_USER_CONFIG" >/dev/null
    echo 'Undo passed'
)

# Publish to a local origin. Only GitHub itself is replaced.
# shellcheck disable=SC2030,SC2031,SC2034 # Each case is its own subshell.
publish_case() (
    fail="$1"
    export GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=t@example.com
    export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=t@example.com
    case_dir="$sandbox/publish-$fail"
    command mkdir "$case_dir"
    cd "$case_dir"
    git init -q --bare -b main origin.git
    git clone -q origin.git repo 2>/dev/null
    EXPORT_GIT_DIR="$case_dir/repo"
    EXPORT_POLL_SECONDS=0
    EXPORT_WAIT_SECONDS=5
    echo old >repo/pi.json
    git -C repo checkout -q -B main
    # A small map that goes stale with the export, and the hook that refuses it.
    command mkdir -p repo/scripts repo/docs
    printf '%s\n' 'import shutil' 'shutil.copy("pi.json", "docs/architecture.json")' \
        >repo/scripts/build-architecture.py
    echo old | tee repo/docs/architecture.json >repo/docs/architecture.svg
    printf '#!/bin/sh\ncmp -s pi.json docs/architecture.json\n' >repo/.git/hooks/pre-commit
    chmod +x repo/.git/hooks/pre-commit
    git -C repo add .
    git -C repo commit -qm start
    git -C repo push -q origin main
    QUIET=false
    printf 'pi:0\tCHANGE\tpi\tenabledModels\n' >selected
    EXPORT_TARGETS=("$case_dir/repo/pi.json" "$case_dir/repo/new.json")
    EXPORT_CANDIDATES=("$case_dir/pi.json" "$case_dir/new.json")
    squash_merge() {
        git clone -q origin.git github
        git -C github merge -q --squash "origin/$(git -C repo branch --show-current)"
        git -C github commit -qm merged
        git -C github push -q origin main
        touch merged
    }
    gh() {
        case "$1 $2" in
        'repo view') echo main ;;
        'pr create')
            [ "$fail" != create ] || return 1
            printf '%s\n' "$@" >../created
            echo https://example.com/pr/1
            ;;
        'pr view')
            [ "$fail" != checks ] || { echo FAILED; return; }
            [ -e ../merged ] || (cd .. && squash_merge) >/dev/null
            case "$*" in
            *baseRefName*) printf 'MERGED\tmain\thttps://example.com/pr/1\n' ;;
            *) echo MERGED ;;
            esac
            ;;
        esac
    }
    prepare_export_publish
    [ "$EXPORT_BASE" = main ]
    echo new | tee pi.json repo/pi.json new.json >repo/new.json
    echo mine >repo/notes.txt # Never touch a file that export did not write.
    case "$fail" in
    commit) printf '#!/bin/sh\nexit 1\n' >repo/.git/hooks/pre-commit ;;
    edited) printf '#!/bin/sh\necho edited >pi.json\nexit 1\n' >repo/.git/hooks/pre-commit ;;
    push) git -C repo remote set-url --push origin "$case_dir/missing.git" ;;
    esac
    status=0
    publish_export "$case_dir" >log 2>&1 || status=$?
    branch="$(git -C repo branch --show-current)"
    [ "$(cat repo/notes.txt)" = mine ]
    rm repo/notes.txt
    if [ "$fail" = none ]; then
        [ "$status" -eq 0 ]
        [ "$branch" = main ]
        [ "$(git -C repo branch --list | wc -l | tr -d ' ')" = 1 ]
        [ "$(cat repo/docs/architecture.json)" = new ]
        [ -z "$(git -C repo status --porcelain)" ]
        grep -qx auto-merge created
        grep -qx 'chore(export): save pi enabledModels' created
        grep -qx -- '- change pi: enabledModels' created
    else
        [ "$status" -ne 0 ]
        [ ! -e merged ]
        if [ "$fail" = commit ]; then [ "$branch" = main ]; else [[ "$branch" = export/* ]]; fi
        [ "$fail" = edited ] || [ -z "$(git -C repo status --porcelain)" ]
    fi
    case "$fail" in
    commit)
        # The next export starts from a clean checkout again.
        [ "$(cat repo/pi.json)" = old ]
        [ ! -e repo/new.json ]
        [ "$(git -C repo branch --list | wc -l | tr -d ' ')" = 1 ]
        grep -q 'still on this machine' log
        ;;
    edited)
        [ "$(cat repo/pi.json)" = edited ]
        grep -q 'Nothing was removed' log
        ;;
    *) [ "$(cat repo/pi.json)" = new ] ;; # Never lose the exported state.
    esac
    if [ "$fail" = checks ]; then
        # The user fixes the pull request later. The next export must clean up.
        fail=none
        resume_export_branch >/dev/null
        [ "$(git -C repo branch --show-current)" = main ]
        [ "$(cat repo/pi.json)" = new ]
        git -C repo commit -q --allow-empty -m unpublished
        prepare_export_publish 2>log
        [ -z "$EXPORT_BASE" ]
        grep -q 'not on GitHub' log
    fi
)
for fail in none commit edited push create checks; do publish_case "$fail"; done
echo 'Export publishing passed'

# Replay the successful path with one failed write at a time.
inject() {
    step=$((step + 1))
    [ "$step" -eq "$fault" ] || return 1
    injected="$*"
}

mkdir() {
    if inject mkdir "$@"; then return 1; fi
    command mkdir "$@"
}

cp() {
    if [ "$1" = -p ] && [ "$fail_restore" = true ]; then
        if [ "$3" = "target 0" ]; then return 1; fi
        if [ "$3" = "target 2" ] && [[ "$injected" = mkdir* ]]; then
            fail 'restored an untouched target'
        fi
    fi
    if inject cp "$@"; then
        # A failed copy can leave a truncated or newly created file.
        printf 'partial' >"${!#}" || exit 1
        return 1
    fi
    command cp "$@"
}

fail() {
    echo "FAIL targets=$count present=$mask step=$fault ($injected): $*" >&2
    exit 1
}

cases=0
check_case() {
    local fault="$1" fail_restore="${2:-false}" injected=none step=0 rc=0 i target expected backups=0
    cases=$((cases + 1))
    command mkdir "$cases"
    cd "$cases"
    EXPORT_TARGETS=()
    EXPORT_CANDIDATES=()
    for ((i = 0; i < count; i++)); do
        EXPORT_TARGETS+=("target $i")
        EXPORT_CANDIDATES+=("new$i")
        printf 'new %s\n' "$i" >"new$i"
        if ((mask & (1 << i))); then
            backups=$((backups + 1))
            printf 'old %s\n' "$i" >"old$i"
            command cp "old$i" "target $i"
        fi
    done

    command mkdir plan
    apply_export_candidates "$PWD/plan" 2>log || rc=$?
    # Both callers delete the staging directory, even on failure.
    rm -rf plan
    if ((fault == 0)); then
        [ "$rc" -eq 0 ] || { cat log >&2; fail 'clean export failed'; }
        # Do not silently lose coverage if the implementation changes tools.
        steps=$((1 + backups + 2 * count))
        [ "$step" -eq "$steps" ] || fail "expected $steps mkdir/cp calls, got $step"
    else
        [ "$injected" != none ] || fail 'fault not reached'
        [ "$rc" -ne 0 ] || fail 'export reported success'
    fi
    if [ "$fail_restore" = true ]; then
        grep -Fq 'Export rollback incomplete' log || fail 'missing rollback warning'
        grep -Fq "target 0" log || fail 'missing recovery target'
        grep -Fq "$PWD/plan.backups/0" log || fail 'missing recovery path'
        cmp -s old0 plan.backups/0 || fail 'original backup lost'
    else
        [ ! -e plan.backups ] || fail 'unneeded backups retained'
    fi
    for ((i = 0; i < count; i++)); do
        target="target $i"
        if [ "$fail_restore" = true ] && ((i == 0)); then
            cmp -s new0 "$target" || fail 'restore fault not reached'
            continue
        fi
        expected="new$i"
        if ((fault != 0)); then
            if ((!(mask & (1 << i)))); then
                [ ! -e "$target" ] && [ ! -L "$target" ] || fail "$target should be absent"
                continue
            fi
            expected="old$i"
        fi
        cmp -s "$expected" "$target" || fail "$target should match $expected"
    done
    cd ..
}

# cmd_export can select seven files. Exhaust mixed layouts for small plans.
for ((count = 1; count <= 7; count++)); do
    full=$(((1 << count) - 1))
    first=0
    if ((count > 3)); then first=$full; fi
    for ((mask = first; mask <= full; mask++)); do
        check_case 0
        for ((n = 1; n <= steps; n++)); do check_case "$n"; done
    done
done
# Fail the third target's mkdir or copy, then fail the first restore.
count=3
mask=7
check_case 9 true
check_case 10 true
echo "Export transaction: $cases cases passed"
