#!/bin/bash
# A skill that links ../../docs/<path> must find that file in every runtime.
# Upstream pstack skills link their Claude Code adapter this way.
set -eu
repo="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${repo}/scripts/host-tools.sh"

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

task_dir="$(mktemp -d)"
trap 'rm -rf "$task_dir"' EXIT
use_full_selection "${task_dir}"
mkdir -p "$task_dir/bin"
# A fixture lock entry; the doc lives next to skills/ in its package.
doc_url='https://api.github.com/repos/example/kit/contents/pack/docs/'
doc_url="${doc_url}harness/claude-code.md?ref=main"
cat >"$task_dir/lock.json" <<'JSON'
{"skills": {"maintain-verification-skill": {
  "ref": "main",
  "skillPath": "pack/skills/maintain-verification-skill/SKILL.md",
  "source": "example/kit", "sourceType": "github",
  "sourceUrl": "https://github.com/example/kit.git"}}}
JSON

# The skills CLI copies only the skill folder, as upstream does.
cat >"$task_dir/bin/skills" <<'STUB'
#!/bin/bash
set -eu
collect=false
for arg in "$@"; do
    case "$arg" in
    --skill) collect=true; continue ;;
    --*) collect=false ;;
    esac
    [ "$collect" = true ] || continue
    mkdir -p "$HOME/.agents/skills/$arg"
    printf '%s\n' '---' "name: $arg" '---' \
        "In Claude Code, read [the adapter](../../docs/${DOC_LINK_PATH}) once." \
        >"$HOME/.agents/skills/$arg/SKILL.md"
done
STUB
cat >"$task_dir/bin/curl" <<'STUB'
#!/bin/bash
set -eu
output="" url="" auth=false retry="" retry_max="" max_time="" http1=false
while [ "$#" -gt 0 ]; do
    case "$1" in
    -o) output="$2"; shift ;;
    --retry) retry="$2"; shift ;;
    --retry-max-time) retry_max="$2"; shift ;;
    --max-time) max_time="$2"; shift ;;
    # curl 8.7 skips --retry for HTTP/2 429 responses.
    --http1.1) http1=true ;;
    --connect-timeout | -w) shift ;;
    -H)
        case "$2" in
        Authorization:*)
            [ "$2" = "Authorization: Bearer ${GITHUB_TOKEN:-}" ] || exit 98
            auth=true
            ;;
        esac
        shift
        ;;
    -*) ;;
    *) url="$1" ;;
    esac
    shift
done
printf '%s\n' "$url" >>"$CURL_LOG"
[ "$auth" = false ] || printf '%s\n' "$GITHUB_TOKEN" >>"$AUTH_LOG"
# Reproduce the real host-specific failure; the API serves the same file.
case "$url" in
https://api.github.com/repos/*) ;;
*) echo 'curl: (22) The requested URL returned error: 429' >&2; exit 22 ;;
esac
[ "$retry:$retry_max:$max_time:$http1" = '3:180:30:true' ] || exit 97
[ -z "${GITHUB_TOKEN:-}" ] || [ "$auth" = true ] || exit 96
[ "${FAIL_DOC:-false}" = false ] || { echo 'HTTP 404' >&2; exit 22; }
status="${DOC_HTTP_STATUS:-200}"
[ "$status" -lt 400 ] || { echo "HTTP $status" >&2; exit 22; }
case "$url" in
*/other/*) printf '%s\n' "${OTHER_DOC_CONTENT:-$DOC_CONTENT}" >"$output" ;;
*) printf '%s\n' "$DOC_CONTENT" >"$output" ;;
esac
printf '%s' "$status"
STUB
# The GitHub CLI login is the token source when no token is set.
cat >"$task_dir/bin/gh" <<'STUB'
#!/bin/bash
[ "$*" = 'auth token --hostname github.com' ] || exit 2
[ -n "${GH_STUB_TOKEN:-}" ] || { echo 'not logged in' >&2; exit 1; }
printf '%s\n' "$GH_STUB_TOKEN"
STUB
chmod +x "$task_dir/bin/skills" "$task_dir/bin/curl" "$task_dir/bin/gh"

run_sync_in() {
    local cdir="$1" home="$2" lock_file="$3"
    shift 3
    env -u CODEX_HOME -u PI_CODING_AGENT_DIR \
        -u PI_SKILLS_DIR -u CLAUDE_SETTINGS_FILE HOME="$home" \
        SKILL_LOCK_LIVE="$home/.agents/.skill-lock.json" \
        SKILL_LOCK_REPO="$lock_file" \
        PATH="$task_dir/bin:$PATH" SKILLS_CLI="$task_dir/bin/skills" \
        CURL_LOG="$cdir/curl.log" AUTH_LOG="$cdir/auth.log" \
        DOC_CONTENT="${DOC_CONTENT:-adapter v1}" \
        DOC_LINK_PATH="${DOC_LINK_PATH:-harness/claude-code.md}" \
        "$repo/sync-agents.sh" "$@" >"$cdir/output" 2>&1
}

skills_plan_status_in() {
    local cdir="$1" home="$2" lock_file="$3"
    run_sync_in "$cdir" "$home" "$lock_file" --quiet state-plan || true
    awk -F '\t' '$2 == "skills" { print $1 }' "$cdir/output"
}

snapshot_home() {
    local home="$1"
    (
        cd "$home"
        find . -type l -exec sh -c 'printf "%s -> %s\n" "$1" "$(readlink "$1")"' _ {} \;
        find . -type f -exec cksum {} +
    ) | LC_ALL=C sort
}

case_preflight_and_http() {
    local cdir="$task_dir/case-preflight"
    local home="$cdir/fresh home"
    mkdir -p "$home"
    : >"$cdir/curl.log"
    GITHUB_TOKEN='fixture-token' run_sync_in "$cdir" "$home" "$task_dir/lock.json" skills-preflight || {
        cat "$cdir/output" >&2
        fail "preflight failed while raw GitHub is rate limited and API is healthy"
    }
    grep -Fx "$doc_url" "$cdir/curl.log" >/dev/null ||
        fail "preflight did not fetch the doc from GitHub API"
    ! grep -F 'fixture-token' "$cdir/output" >/dev/null ||
        fail "preflight printed the token"
    [ ! -e "$home/.agents" ] || fail "preflight changed the live runtime"
    local status
    for status in 401 403 404 429 302; do
        if DOC_HTTP_STATUS="$status" run_sync_in "$cdir" "$home" "$task_dir/lock.json" skills-preflight; then
            fail "preflight accepted HTTP $status for a required support doc"
        fi
        [ ! -e "$home/.agents" ] || fail "failed preflight changed the runtime"
    done
    echo "[INFO] preflight survives raw-host 429 without hiding API failures"
}

case_tokens_and_untrusted() {
    local cdir="$task_dir/case-tokens"
    local home="$cdir/fresh home"
    mkdir -p "$home"
    check_token_source() {
        local source="$1" expected="$2"
        : >"$cdir/auth.log"
        run_sync_in "$cdir" "$home" "$task_dir/lock.json" skills-preflight || {
            cat "$cdir/output" >&2
            fail "preflight failed with a ${source} token"
        }
        grep -Fx "$expected" "$cdir/auth.log" >/dev/null ||
            fail "doc download did not authenticate with ${source}"
        ! grep -F "$expected" "$cdir/output" >/dev/null ||
            fail "preflight printed the ${source} token"
    }
    (
        unset GITHUB_TOKEN GH_TOKEN
        GH_STUB_TOKEN='gh-login-token' check_token_source gh 'gh-login-token'
        GH_TOKEN='gh-env-token' check_token_source GH_TOKEN 'gh-env-token'
        : >"$cdir/auth.log"
        run_sync_in "$cdir" "$home" "$task_dir/lock.json" skills-preflight ||
            fail "preflight failed without any GitHub login"
        [ ! -s "$cdir/auth.log" ] || fail "doc download invented a token"
    )
    echo "[INFO] doc downloads reuse GH_TOKEN or the gh login"

    # A token must never reach a lookalike GitHub host.
    jq '.skills[].sourceUrl = "https://github.com.evil.invalid/example/kit"' \
        "$task_dir/lock.json" >"$cdir/evil-lock.json"
    : >"$cdir/curl.log"
    if GITHUB_TOKEN='fixture-token' run_sync_in "$cdir" "$home" "$cdir/evil-lock.json" skills-preflight; then
        fail "preflight accepted an untrusted doc source"
    fi
    [ ! -s "$cdir/curl.log" ] || fail "untrusted doc source received a request"
}

case_install_stale_repeat_legacy() {
    local cdir="$task_dir/case-install"
    local home="$cdir/fresh home"
    mkdir -p "$home"
    : >"$cdir/curl.log"
    run_sync_in "$cdir" "$home" "$task_dir/lock.json" push-skills || {
        cat "$cdir/output" >&2
        fail "push-skills failed for a skill with a support doc"
    }
    grep -Fx "$doc_url" "$cdir/curl.log" >/dev/null ||
        fail "support doc was not fetched from the skill's source package"
    [ "$(cat "$home/.agents/docs/harness/claude-code.md")" = 'adapter v1' ] ||
        fail "support doc is missing from ~/.agents/docs"
    local runtime_docs
    for runtime_docs in "$home/.claude/docs" "$home/.pi/agent/docs"; do
        [ -L "$runtime_docs" ] &&
            [ "$(readlink "$runtime_docs")" = "$home/.agents/docs" ] ||
            fail "runtime docs do not link to ~/.agents/docs: $runtime_docs"
    done
    local claude_skill="$home/.claude/skills/maintain-verification-skill"
    [ "$(cat "$claude_skill/../../docs/harness/claude-code.md")" = 'adapter v1' ] ||
        fail "Claude skill link does not resolve its support doc"
    run_sync_in "$cdir" "$home" "$task_dir/lock.json" skills-check ||
        fail "skills-check rejected installed docs"
    [ "$(skills_plan_status_in "$cdir" "$home" "$task_dir/lock.json")" = PASS ] ||
        fail "skills plan rejected installed docs"
    echo "[INFO] fresh install provides support docs in every runtime"

    # Dangling and looping skill links both count as stale.
    local stale
    for stale in dangling looping; do
        if [ "$stale" = dangling ]; then
            ln -s "$home/missing" "$home/.agents/skills/$stale"
        else
            ln -s "$stale" "$home/.agents/skills/$stale"
        fi
        if run_sync_in "$cdir" "$home" "$task_dir/lock.json" skills-check; then
            fail "skills-check accepted a $stale skill link"
        fi
        grep -Fx "  - $home/.agents/skills/$stale" "$cdir/output" >/dev/null ||
            fail "skills-check did not name the $stale skill link"
        if grep -F 'find:' "$cdir/output" >/dev/null; then
            fail "skills-check printed find errors for a $stale skill link"
        fi
        [ "$(skills_plan_status_in "$cdir" "$home" "$task_dir/lock.json")" = FAIL ] ||
            fail "skills plan accepted a $stale skill link"
        rm "$home/.agents/skills/$stale"
    done
    echo "[INFO] stale skill links fail the check and the plan"

    local backups_before
    backups_before="$(find "$home/.dotfiles-backup" -mindepth 1 -maxdepth 1 | wc -l)"
    run_sync_in "$cdir" "$home" "$task_dir/lock.json" push-skills ||
        fail "repeated push-skills failed"
    [ "$(find "$home/.dotfiles-backup" -mindepth 1 -maxdepth 1 | wc -l)" = \
        "$backups_before" ] || fail "unchanged support docs created a new backup"
    DOC_CONTENT='adapter v2' run_sync_in "$cdir" "$home" "$task_dir/lock.json" push-skills ||
        fail "push-skills failed for an updated support doc"
    [ "$(cat "$home/.agents/docs/harness/claude-code.md")" = 'adapter v2' ] ||
        fail "updated upstream support doc was not applied"
    echo "[INFO] repeat is unchanged and an upstream change is applied"

    # A complete legacy Pi mirror still needs migration.
    local pi_skills="$home/.pi/agent/skills"
    rm -rf "$pi_skills"
    mkdir "$pi_skills"
    ln -s "$home/.agents/skills/maintain-verification-skill" "$pi_skills/"
    if run_sync_in "$cdir" "$home" "$task_dir/lock.json" skills-check; then
        fail "skills-check accepted a legacy Pi mirror"
    fi
    [ "$(skills_plan_status_in "$cdir" "$home" "$task_dir/lock.json")" = UPDATE ] ||
        fail "skills plan did not request migration of the Pi mirror"
    run_sync_in "$cdir" "$home" "$task_dir/lock.json" push-skills ||
        fail "push-skills did not migrate the Pi mirror"
    [ "$(readlink "$pi_skills")" = "$home/.agents/skills" ] ||
        fail "Pi skills directory does not link to shared skills"
}

case_missing_failed_unsafe() {
    local cdir="$task_dir/case-errors"
    local home="$cdir/fresh home"
    mkdir -p "$home"
    run_sync_in "$cdir" "$home" "$task_dir/lock.json" push-skills || {
        cat "$cdir/output" >&2
        fail "initial push-skills failed"
    }

    # Doctor reports a missing doc as an update, offline.
    rm "$home/.claude/docs"
    : >"$cdir/curl.log"
    if run_sync_in "$cdir" "$home" "$task_dir/lock.json" skills-check; then
        fail "skills-check passed without the Claude support doc"
    fi
    local missing='Claude missing support doc: maintain-verification-skill'
    grep -F "${missing} -> docs/harness/claude-code.md" "$cdir/output" \
        >/dev/null || fail "skills-check did not name the missing doc"
    [ "$(skills_plan_status_in "$cdir" "$home" "$task_dir/lock.json")" = UPDATE ] ||
        fail "skills plan did not request an update for a missing doc"
    [ ! -s "$cdir/curl.log" ] || fail "offline checks downloaded a doc"
    run_sync_in "$cdir" "$home" "$task_dir/lock.json" push-skills ||
        fail "push-skills did not repair a missing doc"
    [ -L "$home/.claude/docs" ] || fail "push-skills did not restore Claude docs"
    echo "[INFO] a missing doc is reported offline and repaired"

    # A failed download changes no runtime.
    snapshot_home "$home" >"$cdir/before"
    if DOC_CONTENT='adapter v3' FAIL_DOC=true run_sync_in "$cdir" "$home" "$task_dir/lock.json" push-skills; then
        fail "push-skills passed after a failed doc download"
    fi
    grep -F 'harness/claude-code.md' "$cdir/output" >/dev/null ||
        fail "failed download did not name the doc"
    snapshot_home "$home" | cmp -s "$cdir/before" - ||
        fail "failed doc download changed the runtime"
    echo "[INFO] a failed download leaves runtimes unchanged"

    # A link outside the docs directory is rejected before any download.
    : >"$cdir/curl.log"
    if DOC_LINK_PATH='../secret.md' run_sync_in "$cdir" "$home" "$task_dir/lock.json" push-skills; then
        fail "push-skills accepted a doc path outside docs"
    fi
    grep -F 'Unsafe support doc path' "$cdir/output" >/dev/null ||
        fail "unsafe doc path was not explained"
    [ ! -s "$cdir/curl.log" ] || fail "unsafe doc path was downloaded"
    echo "[INFO] an unsafe doc path is rejected before any download"
}

case_shared_docs() {
    local cdir="$task_dir/case-shared"
    local home="$cdir/fresh home"
    mkdir -p "$home"
    # Two packages can ship the same doc; only different content conflicts.
    jq '.skills["second-skill"] = (.skills["maintain-verification-skill"] |
        .skillPath = "other/skills/second-skill/SKILL.md")' \
        "$task_dir/lock.json" >"$cdir/lock.json"
    run_sync_in "$cdir" "$home" "$cdir/lock.json" push-skills || {
        cat "$cdir/output" >&2
        fail "identical support docs from two packages were rejected"
    }
    [ "$(cat "$home/.agents/docs/harness/claude-code.md")" = 'adapter v1' ] ||
        fail "shared support doc is wrong"
    snapshot_home "$home" >"$cdir/before"
    if OTHER_DOC_CONTENT='other adapter' run_sync_in "$cdir" "$home" "$cdir/lock.json" push-skills; then
        fail "different support docs from two packages were accepted"
    fi
    grep -F 'Support doc docs/harness/claude-code.md differs between' \
        "$cdir/output" >/dev/null || fail "doc conflict was not explained"
    snapshot_home "$home" | cmp -s "$cdir/before" - ||
        fail "a doc conflict changed the runtime"
}

smoke_parallel_init "$task_dir/parallel" 5
smoke_parallel_add "preflight-http" case_preflight_and_http
smoke_parallel_add "tokens-untrusted" case_tokens_and_untrusted
smoke_parallel_add "install-stale-repeat-legacy" case_install_stale_repeat_legacy
smoke_parallel_add "missing-failed-unsafe" case_missing_failed_unsafe
smoke_parallel_add "shared-docs" case_shared_docs
smoke_parallel_wait

echo "[INFO] skill support doc smoke test passed (network simulated)"
