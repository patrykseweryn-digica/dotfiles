#!/bin/bash
# Exercise the real export transaction, not the live settings or checkout.
set -euo pipefail
unset CDPATH
# A Git hook exports GIT_DIR, which would point the fixtures at the real repo.
# shellcheck disable=SC2046 # Variable names contain no spaces.
unset $(git rev-parse --local-env-vars)
DOTFILES_DIR="$(cd "$(dirname "$0")/.." && pwd)"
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
    fzf() { grep -E "$mark" || return 130; }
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
    rm -rf "$root"
    echo 'Selective export passed'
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
    git -C repo add pi.json
    git -C repo commit -qm start
    git -C repo push -q origin main
    printf 'pi:0\tCHANGE\tpi\tenabledModels\n' >selected
    EXPORT_TARGETS=("$case_dir/repo/pi.json")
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
    echo new >repo/pi.json
    case "$fail" in
    commit) printf '#!/bin/sh\nexit 1\n' >repo/.git/hooks/pre-commit; chmod +x repo/.git/hooks/pre-commit ;;
    push) git -C repo remote set-url --push origin "$case_dir/missing.git" ;;
    esac
    status=0
    publish_export "$case_dir" >log 2>&1 || status=$?
    branch="$(git -C repo branch --show-current)"
    if [ "$fail" = none ]; then
        [ "$status" -eq 0 ]
        [ "$branch" = main ]
        [ "$(git -C repo branch --list | wc -l | tr -d ' ')" = 1 ]
        grep -qx auto-merge created
        grep -qx 'chore(export): save pi enabledModels' created
        grep -qx -- '- change pi: enabledModels' created
    else
        [ "$status" -ne 0 ]
        [ ! -e merged ]
        if [ "$fail" = commit ]; then [ "$branch" = main ]; else [[ "$branch" = export/* ]]; fi
        [ "$fail" = commit ] || [ -z "$(git -C repo status --porcelain)" ]
    fi
    [ "$(cat repo/pi.json)" = new ] # Never lose the exported state.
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
for fail in none commit push create checks; do publish_case "$fail"; done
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
