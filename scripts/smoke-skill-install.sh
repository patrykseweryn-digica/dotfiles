#!/bin/bash
set -Eeu
on_error() {
    local status=$?
    echo "[ERROR] Skill install smoke failed at line ${BASH_LINENO[0]} (exit ${status}): ${BASH_COMMAND}" >&2
    exit "$status"
}
trap on_error ERR

merge_log() {
    local log="$1" dir="${1}.d" part
    [ -d "$dir" ] || return 0
    for part in "$dir"/call.*; do
        [ -f "$part" ] || continue
        cat "$part" >>"$log"
    done
    rm -rf "$dir"
}

reset_log() {
    rm -rf "${1}.d"
    : >"$1"
}

fail_log() {
    local log="$1" label="$2"
    if [ -s "$log" ]; then
        cat "$log" >&2
    else
        echo "[ERROR] ${label} failed and wrote no output" >&2
    fi
    exit 1
}

repo="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${repo}/scripts/host-tools.sh"
task_dir="$(mktemp -d)"
trap 'rm -rf "$task_dir"' EXIT
use_full_selection "${task_dir}"
mkdir -p "$task_dir/bin"
real_git="$(command -v git)"
# Keep simulated upstream skills independent of the installed inventory.
cat > "$task_dir/fixture-lock.json" <<'JSON'
{
  "skills": {
    "control-cli": {
      "ref": "main",
      "skillPath": "team-kit/skills/control-cli/SKILL.md",
      "source": "example/plugins",
      "sourceType": "github",
      "sourceUrl": "https://github.com/example/plugins.git"
    },
    "poteto-mode": {
      "installName": "poteto-mode",
      "ref": "main",
      "runtimeName": "Poteto Mode",
      "skillPath": "harness/pstack/claude-code/skills/poteto-mode/SKILL.md",
      "source": "example/plugins",
      "sourceType": "github",
      "sourceUrl": "https://github.com/example/plugins.git"
    }
  }
}
JSON
cat > "$task_dir/bin/skills" <<'STUB'
#!/bin/bash
set -eu
mkdir -p "${SKILL_TEST_LOG}.d"
call_file="$(mktemp "${SKILL_TEST_LOG}.d/call.XXXXXX")"
printf '%s\n' "$*" >"$call_file"
[ "${FAIL_SKILL:-false}" = false ] || { echo 'download interrupted' >&2; exit 1; }
skills=()
collect=false
for arg in "$@"; do
    if [ "$arg" = --skill ]; then
        collect=true
        continue
    fi
    if [ "$arg" = --agent ]; then
        collect=false
    fi
    [ "$collect" = true ] && skills+=("$arg")
done
for skill in "${skills[@]}"; do
    case "$skill" in
    'poteto-mode')
        folder=poteto-mode
        ;;
    'control-cli')
        folder=control-cli
        ;;
    'Second Skill')
        folder=second-skill
        ;;
    group-*)
        folder=$skill
        ;;
    silent-skip-*)
        continue
        ;;
    *)
        echo "No matching skills found for: $skill" >&2
        exit 1
        ;;
    esac
    mkdir -p "$HOME/.agents/skills/$folder"
    printf '%s\n' '---' "name: $skill" 'version: current' '---' \
        > "$HOME/.agents/skills/$folder/SKILL.md"
    # The real CLI records the upstream path it resolved in the lock.
    if [ -n "${RESOLVED_SKILL_PATH:-}" ] && [ "$folder" = poteto-mode ]; then
        [ -f "$SKILL_LOCK_LIVE" ] || echo '{"version": 3, "skills": {}}' >"$SKILL_LOCK_LIVE"
        jq --arg path "$RESOLVED_SKILL_PATH" \
            '.skills["poteto-mode"].skillPath = $path' \
            "$SKILL_LOCK_LIVE" >"$SKILL_LOCK_LIVE.next"
        mv "$SKILL_LOCK_LIVE.next" "$SKILL_LOCK_LIVE"
    fi
    if [ -n "${SHARED_LOCK_KEY:-}" ]; then
        [ -f "$SKILL_LOCK_LIVE" ] || echo '{"version": 3, "skills": {}}' >"$SKILL_LOCK_LIVE"
        jq --arg key "$SHARED_LOCK_KEY" --arg skill "$skill" \
            '.skills[$key] = {source: $skill}' \
            "$SKILL_LOCK_LIVE" >"$SKILL_LOCK_LIVE.next"
        mv "$SKILL_LOCK_LIVE.next" "$SKILL_LOCK_LIVE"
    fi
done
if [ "${INSTALL_EXTRA:-false}" = true ]; then
    mkdir -p "$HOME/.agents/skills/unexpected"
    printf '%s\n' '---' 'name: unexpected' '---' \
        > "$HOME/.agents/skills/unexpected/SKILL.md"
fi
STUB
cat > "$task_dir/bin/cp" <<'STUB'
#!/bin/bash
exec /bin/cp "$@"
STUB
cat > "$task_dir/bin/mv" <<'STUB'
#!/bin/bash
if [ -n "${FAIL_APPLY_TARGET:-}" ] && [ "${2:-}" = "$FAIL_APPLY_TARGET" ] &&
    [ ! -e "$FAIL_APPLY_MARKER" ]; then
    : >"$FAIL_APPLY_MARKER"
    echo 'apply failed' >&2
    exit 1
fi
if [ -n "${FAIL_ROLLBACK_TARGET:-}" ] &&
    [ "${2:-}" = "$FAIL_ROLLBACK_TARGET" ] &&
    [[ "${1:-}" == */skill-sync.*/claude ]]; then
    echo 'rollback failed' >&2
    exit 1
fi
exec /bin/mv "$@"
STUB
cat > "$task_dir/bin/git" <<'STUB'
#!/bin/bash
set -eu
if [ "${1:-}" = ls-remote ]; then
    mkdir -p "${SKILL_REF_LOG}.d"
    ref_file="$(mktemp "${SKILL_REF_LOG}.d/call.XXXXXX")"
    printf '%s\n' "$*" >"$ref_file"
    [ "$2" != "${MISSING_SKILL_SOURCE:-}" ] || exit 0
    printf '%s\t%s\n' "${SKILL_SOURCE_SHA:-1111111}" "${3:-HEAD}"
    exit 0
fi
exec "$REAL_GIT" "$@"
STUB
cat > "$task_dir/bin/mise" <<'STUB'
#!/bin/bash
set -eu
[ "${1:-}" = which ] && [ "${2:-}" = skills ] || exit 1
printf '%s\n' "$REAL_SKILLS"
STUB
chmod +x "$task_dir/bin/skills" "$task_dir/bin/cp" \
    "$task_dir/bin/mv" "$task_dir/bin/git" "$task_dir/bin/mise"
export REAL_GIT="$real_git"

jq 'del(.skills["control-cli"])' \
    "$task_dir/fixture-lock.json" > "$task_dir/single-lock.json"
jq 'del(.skills["poteto-mode"].sourceUrl)' \
    "$task_dir/single-lock.json" > "$task_dir/single-no-url-lock.json"

case_preflight_and_lanes() {
    local cdir="$task_dir/preflight"
    local preflight_home="$cdir/preflight home"
    mkdir -p "$preflight_home/.local/share/mise/shims"
    cat > "$preflight_home/.local/share/mise/shims/skills" <<'STUB'
#!/bin/bash
echo 'mise shim ran after HOME changed' >&2
exit 97
STUB
    chmod +x "$preflight_home/.local/share/mise/shims/skills"
    env -u CODEX_HOME -u PI_CODING_AGENT_DIR \
        -u PI_SKILLS_DIR HOME="$preflight_home" \
        SKILL_LOCK_LIVE="$preflight_home/.agents/.skill-lock.json" \
        SKILL_LOCK_REPO="$task_dir/fixture-lock.json" \
        PATH="$preflight_home/.local/share/mise/shims:$task_dir/bin:$PATH" \
        SKILLS_CLI=skills REAL_SKILLS="$task_dir/bin/skills" \
        SKILL_TEST_LOG="$cdir/preflight-calls" \
        "$repo/sync-agents.sh" skills-preflight >"$cdir/preflight-output" 2>&1 ||
        fail_log "$cdir/preflight-output" "skills-preflight"
    test ! -e "$preflight_home/.agents"
    local tree='https://github.com/example/plugins/tree/main'
    merge_log "$cdir/preflight-calls"
    rg -qxF \
        "add -g $tree/team-kit --skill control-cli --agent codex -y --full-depth" \
        "$cdir/preflight-calls"
    rg -qxF \
        "add -g $tree/harness/pstack/claude-code --skill poteto-mode --agent codex -y --full-depth" \
        "$cdir/preflight-calls"

    # More source groups than parallel lanes all stage and join.
    jq -n '{skills: ([range(1; 7)] | map({
        key: "group-\(.)",
        value: {ref: "main", skillPath: "pkg\(.)/skills/group-\(.)/SKILL.md",
            source: "example/plugins", sourceType: "github",
            sourceUrl: "https://github.com/example/plugins.git"}
    }) | from_entries)}' >"$cdir/lanes-lock.json"
    # uutils mkdir 0.10 (Ubuntu 26.04) succeeds on an existing directory, so a
    # lane claim must not depend on mkdir failing.
    mkdir -p "$cdir/loose-mkdir"
    cat > "$cdir/loose-mkdir/mkdir" <<'STUB'
#!/bin/bash
exec /bin/mkdir -p "$@"
STUB
    chmod +x "$cdir/loose-mkdir/mkdir"
    env -u CODEX_HOME -u PI_CODING_AGENT_DIR \
        -u PI_SKILLS_DIR HOME="$preflight_home" \
        SKILL_LOCK_LIVE="$preflight_home/.agents/.skill-lock.json" \
        SKILL_LOCK_REPO="$cdir/lanes-lock.json" \
        PATH="$cdir/loose-mkdir:$task_dir/bin:$PATH" \
        SKILLS_CLI="$task_dir/bin/skills" \
        SKILL_TEST_LOG="$cdir/lanes-calls" \
        "$repo/sync-agents.sh" skills-preflight >"$cdir/lanes-output" 2>&1 ||
        fail_log "$cdir/lanes-output" "skill lanes"
    merge_log "$cdir/lanes-calls"
    local lane_count
    lane_count="$(wc -l <"$cdir/lanes-calls" | tr -d ' ')"
    [ "$lane_count" = 6 ] || {
        echo "[ERROR] Parallel skill lanes recorded ${lane_count} calls, want 6" >&2
        cat "$cdir/lanes-calls" >&2
        exit 1
    }
    test ! -e "$preflight_home/.agents"

    if env -u CODEX_HOME -u PI_CODING_AGENT_DIR \
        -u PI_SKILLS_DIR HOME="$preflight_home" \
        SKILL_LOCK_LIVE="$preflight_home/.agents/.skill-lock.json" \
        SKILL_LOCK_REPO="$task_dir/fixture-lock.json" \
        PATH="$task_dir/bin:$PATH" SKILLS_CLI="$task_dir/bin/skills" \
        SKILL_TEST_LOG="$cdir/shared-calls" SHARED_LOCK_KEY=shared \
        "$repo/sync-agents.sh" skills-preflight >"$cdir/shared-output" 2>&1; then
        echo 'Shared lock entry passed' >&2
        exit 1
    fi
    rg -qF 'Skill lock entries staged by more than one source: shared' \
        "$cdir/shared-output"
    test ! -e "$preflight_home/.agents"
}

case_staging_failures() {
    local cdir="$task_dir/staging-failures"
    local multi_home="$cdir/multi failure home"
    local preflight_home="$cdir/preflight home"
    local extra_home="$cdir/extra inventory home"
    local variant_home="$cdir/variant home"
    mkdir -p "$multi_home/.agents/skills/preserve" "$preflight_home" \
        "$extra_home/.agents/skills/preserve" "$variant_home/.agents/skills/preserve"
    printf '%s\n' 'preserve me' >"$multi_home/.agents/skills/preserve/SKILL.md"
    jq '
        .skills["missing-skill"] = (
            .skills["poteto-mode"] |
            .installName = "Missing Skill"
        )
    ' "$task_dir/fixture-lock.json" >"$cdir/multi-lock.json"
    if env -u CODEX_HOME -u PI_CODING_AGENT_DIR \
        -u PI_SKILLS_DIR HOME="$multi_home" \
        SKILL_LOCK_LIVE="$multi_home/.agents/.skill-lock.json" \
        SKILL_LOCK_REPO="$cdir/multi-lock.json" \
        PATH="$task_dir/bin:$PATH" SKILLS_CLI="$task_dir/bin/skills" \
        SKILL_TEST_LOG="$cdir/multi-calls" \
        "$repo/sync-agents.sh" push-skills >"$cdir/multi-output" 2>&1; then
        echo 'Missing second skill passed' >&2
        exit 1
    fi
    merge_log "$cdir/multi-calls"
    rg -q 'No matching skills found for: Missing Skill' "$cdir/multi-output" || {
        echo "[ERROR] Missing skill did not fail with the CLI message" >&2
        cat "$cdir/multi-output" >&2
        exit 1
    }
    rg -q -- \
        '--skill poteto-mode Missing Skill --agent codex -y --full-depth' \
        "$cdir/multi-calls" || {
        echo "[ERROR] Missing skill was not requested with the installed skill" >&2
        cat "$cdir/multi-calls" >&2
        exit 1
    }
    rg -q '^preserve me$' "$multi_home/.agents/skills/preserve/SKILL.md"
    test ! -e "$multi_home/.agents/.skill-lock.json"

    # skills CLI can exit 0 while silently skipping missing upstream skills.
    jq '
        .skills["silent-skip-a"] = (
            .skills["poteto-mode"] |
            .installName = "silent-skip-a" |
            del(.runtimeName)
        ) |
        .skills["silent-skip-b"] = (
            .skills["poteto-mode"] |
            .installName = "silent-skip-b" |
            del(.runtimeName)
        )
    ' "$task_dir/fixture-lock.json" >"$cdir/silent-skip-lock.json"
    if env -u CODEX_HOME -u PI_CODING_AGENT_DIR \
        -u PI_SKILLS_DIR HOME="$preflight_home" \
        SKILL_LOCK_LIVE="$preflight_home/.agents/.skill-lock.json" \
        SKILL_LOCK_REPO="$cdir/silent-skip-lock.json" \
        PATH="$task_dir/bin:$PATH" SKILLS_CLI="$task_dir/bin/skills" \
        SKILL_TEST_LOG="$cdir/silent-skip-calls" \
        DOTFILES_OPERATION_LOG="$cdir/silent-skip-ops.log" \
        "$repo/sync-agents.sh" skills-preflight >"$cdir/silent-skip-output" 2>&1; then
        echo 'Silently skipped upstream skills passed' >&2
        exit 1
    fi
    local expected_text
    for expected_text in \
        'Staged skills missing from https://github.com/example/plugins/tree/main/harness/pstack/claude-code:' \
        '  - silent-skip-a' \
        '  - silent-skip-b' \
        'cause: skills CLI exited 0 without installing them' \
        'next: ' \
        "log: $cdir/silent-skip-ops.log"; do
        rg -qF -- "$expected_text" "$cdir/silent-skip-output" || {
            echo "[ERROR] Missing silent-skip diagnostic: $expected_text" >&2
            cat "$cdir/silent-skip-output" >&2
            exit 1
        }
    done
    test ! -e "$preflight_home/.agents"

    printf '%s\n' 'preserve me' >"$extra_home/.agents/skills/preserve/SKILL.md"
    if env -u CODEX_HOME -u PI_CODING_AGENT_DIR \
        -u PI_SKILLS_DIR HOME="$extra_home" \
        SKILL_LOCK_LIVE="$extra_home/.agents/.skill-lock.json" \
        SKILL_LOCK_REPO="$task_dir/fixture-lock.json" \
        PATH="$task_dir/bin:$PATH" SKILLS_CLI="$task_dir/bin/skills" \
        SKILL_TEST_LOG="$cdir/extra-calls" INSTALL_EXTRA=true \
        "$repo/sync-agents.sh" push-skills >"$cdir/extra-output" 2>&1; then
        echo 'Unexpected staged skill passed' >&2
        exit 1
    fi
    rg -q 'Staged skill inventory differs' "$cdir/extra-output" || {
        echo "[ERROR] Unexpected staged skill did not fail the inventory check" >&2
        cat "$cdir/extra-output" >&2
        exit 1
    }
    rg -q '^preserve me$' "$extra_home/.agents/skills/preserve/SKILL.md"
    test ! -e "$extra_home/.agents/.skill-lock.json"

    # Upstream can hold two copies of a skill; the CLI may pick the other one.
    printf '%s\n' 'preserve me' >"$variant_home/.agents/skills/preserve/SKILL.md"
    local other_path='pstack/skills/poteto-mode/SKILL.md' expected_path
    if env -u CODEX_HOME -u PI_CODING_AGENT_DIR \
        -u PI_SKILLS_DIR HOME="$variant_home" \
        SKILL_LOCK_LIVE="$variant_home/.agents/.skill-lock.json" \
        SKILL_LOCK_REPO="$task_dir/fixture-lock.json" \
        PATH="$task_dir/bin:$PATH" SKILLS_CLI="$task_dir/bin/skills" \
        SKILL_TEST_LOG="$cdir/variant-calls" \
        RESOLVED_SKILL_PATH="$other_path" \
        "$repo/sync-agents.sh" push-skills >"$cdir/variant-output" 2>&1; then
        echo 'Skill from another upstream path passed' >&2
        exit 1
    fi
    expected_path="$(jq -r '.skills["poteto-mode"].skillPath' "$task_dir/fixture-lock.json")"
    rg -qF "Skill poteto-mode resolved from $other_path; inventory expects $expected_path" \
        "$cdir/variant-output" || {
        echo "[ERROR] Skill from another upstream path was not rejected" >&2
        cat "$cdir/variant-output" >&2
        exit 1
    }
    rg -q '^preserve me$' "$variant_home/.agents/skills/preserve/SKILL.md"
    test ! -e "$variant_home/.agents/.skill-lock.json"
}

case_state() {
    local state="$1"
    local cdir="$task_dir/state-${state}"
    local lock_file="$task_dir/single-lock.json"
    local extra_path="$task_dir/bin"
    local root run backup_count="" current_backup_count
    mkdir -p "$cdir"
    if [ "$state" = no_url ]; then
        lock_file="$task_dir/single-no-url-lock.json"
    fi
    local task_home="$cdir/$state home"
    if [ "$state" = alias ]; then
        mkdir -p "$cdir/physical home"
        ln -s "$cdir/physical home" "$task_home"
    fi
    mkdir -p "$task_home/.agents/skills" "$task_home/.claude/skills"
    if [ "$state" = partial ] || [ "$state" = complete ]; then
        mkdir -p "$task_home/.claude/skills/poteto-mode"
        printf '%s\n' '---' 'name: Poteto Mode' 'version: stale' '---' \
            > "$task_home/.claude/skills/poteto-mode/SKILL.md"
    fi
    if [ "$state" = complete ]; then
        for root in .agents/skills .pi/agent/skills; do
            mkdir -p "$task_home/$root"
            ln -s "$task_home/.claude/skills/poteto-mode" "$task_home/$root/poteto-mode"
        done
    fi
    if [ "$state" = broken ]; then
        ln -s "$cdir/missing" "$task_home/.agents/skills/poteto-mode"
    fi
    if [ "$state" = apply_failure ] || [ "$state" = rollback_failure ]; then
        for root in .agents/skills .claude/skills .pi/agent/skills; do
            mkdir -p "$task_home/$root/poteto-mode"
            printf '%s\n' '---' 'name: Poteto Mode' 'version: original' '---' \
                > "$task_home/$root/poteto-mode/SKILL.md"
            touch "$task_home/$root/poteto-mode/preserve-me"
        done
    fi
    if [ "$state" = backup_collision ]; then
        mkdir -p "$cdir/old-skill" "$cdir/date-bin"
        printf '%s\n' '---' 'name: local-skill' '---' > "$cdir/old-skill/SKILL.md"
        ln -s "$cdir/old-skill" "$task_home/.claude/skills/local-skill"
        ln -s "$task_home/.claude/skills/local-skill" "$task_home/.agents/skills/local-skill"
        printf '#!/bin/sh\necho 20000101000000\n' > "$cdir/date-bin/date"
        chmod +x "$cdir/date-bin/date"
        extra_path="$cdir/date-bin:$task_dir/bin"
    fi
    run_sync() {
        env -u CODEX_HOME -u PI_CODING_AGENT_DIR \
            -u PI_SKILLS_DIR HOME="$task_home" \
            SKILL_LOCK_LIVE="$task_home/.agents/.skill-lock.json" \
            SKILL_LOCK_REPO="$lock_file" \
            PATH="$extra_path:$PATH" SKILLS_CLI="$task_dir/bin/skills" SKILL_TEST_LOG="$cdir/calls" \
            "$repo/sync-agents.sh" push-skills > "$cdir/output" 2>&1
    }
    if [ "$state" = broken ]; then
        if FAIL_SKILL=true run_sync; then echo 'Failed download passed' >&2; exit 1; fi
        rg -q 'download interrupted' "$cdir/output"
        rg -q 'poteto-mode.*example/plugins' "$cdir/output"
        test -L "$task_home/.agents/skills/poteto-mode"
        [ "$(readlink "$task_home/.agents/skills/poteto-mode")" = "$cdir/missing" ]
        test ! -e "$task_home/.agents/.skill-lock.json"
    fi
    if [ "$state" = apply_failure ]; then
        # Fail after the Pi directory has been replaced by a link.
        if FAIL_APPLY_TARGET="$task_home/.agents/docs" \
            FAIL_APPLY_MARKER="$cdir/apply-failed" run_sync; then
            echo 'Failed apply passed' >&2
            exit 1
        fi
        rg -q 'apply failed' "$cdir/output"
        test ! -L "$task_home/.pi/agent/skills"
        for root in .agents/skills .claude/skills .pi/agent/skills; do
            test -f "$task_home/$root/poteto-mode/preserve-me"
            rg -q '^version: original$' "$task_home/$root/poteto-mode/SKILL.md"
        done
        return 0
    fi
    if [ "$state" = rollback_failure ]; then
        if FAIL_APPLY_TARGET="$task_home/.claude/skills" \
            FAIL_APPLY_MARKER="$cdir/rollback-apply-failed" \
            FAIL_ROLLBACK_TARGET="$task_home/.claude/skills" run_sync; then
            echo 'Incomplete rollback passed' >&2
            exit 1
        fi
        rg -q 'rollback failed' "$cdir/output"
        rg -q 'Skill rollback incomplete' "$cdir/output"
        local backups=("$task_home"/.dotfiles-backup/skill-sync.*/claude)
        [ "${#backups[@]}" -eq 1 ]
        local backup="${backups[0]}"
        test -f "$backup/poteto-mode/preserve-me"
        return 0
    fi
    for run in 1 2; do
        run_sync || fail_log "$cdir/output" "push-skills"
        if rg -q '^diff: .*No such file or directory' "$cdir/output"; then
            echo "[ERROR] Skill comparison exposed a missing-path warning" >&2
            cat "$cdir/output" >&2
            exit 1
        fi
        for root in .agents/skills .claude/skills .pi/agent/skills; do
            test -r "$task_home/$root/poteto-mode/SKILL.md"
            rg -q '^name: Poteto Mode$' "$task_home/$root/poteto-mode/SKILL.md"
            rg -q '^version: current$' "$task_home/$root/poteto-mode/SKILL.md"
        done
        set -- "$task_home"/.dotfiles-backup/skill-sync.*
        current_backup_count=$#
        if [ "$run" = 1 ]; then
            backup_count="$current_backup_count"
        else
            [ "$current_backup_count" = "$backup_count" ] || {
                echo "[ERROR] Skill backup count for ${state} changed from ${backup_count} to ${current_backup_count}" >&2
                exit 1
            }
        fi
    done
    if [ "$state" = complete ]; then
        local live_lock="$task_home/.agents/.skill-lock.json"
        jq '.skills["poteto-mode"].pluginName = "pstack"' "$live_lock" > "$live_lock.next"
        mv "$live_lock.next" "$live_lock"
        run_sync || fail_log "$cdir/output" "push-skills"
        jq -e '.skills["poteto-mode"].pluginName == "pstack"' "$live_lock" >/dev/null
        # A source field removed from the repository must leave the live lock.
        jq '.skills["poteto-mode"].subpath = "old/path"' "$live_lock" \
            > "$live_lock.next"
        mv "$live_lock.next" "$live_lock"
        run_sync || fail_log "$cdir/output" "push-skills"
        jq -e '.skills["poteto-mode"] |
            (has("subpath") | not) and .pluginName == "pstack"' \
            "$live_lock" >/dev/null || {
            echo 'Stale skill source field survived sync' >&2
            exit 1
        }
    fi
}

case_skills_update_and_pi() {
    local cdir="$task_dir/update-case"
    local update_home="$cdir/update command home"
    mkdir -p "$update_home"
    local update_refs="$update_home/.agents/.skill-source-refs.json"
    local update_calls="$cdir/update-calls"
    local ref_calls="$cdir/ref-calls"
    run_update() {
        env -u CODEX_HOME -u PI_CODING_AGENT_DIR \
            -u PI_SKILLS_DIR HOME="$update_home" \
            SKILL_LOCK_LIVE="$update_home/.agents/.skill-lock.json" \
            SKILL_LOCK_REPO="${UPDATE_LOCK:-$task_dir/single-lock.json}" \
            SKILL_SOURCE_REFS="$update_refs" \
            PATH="$task_dir/bin:$PATH" SKILLS_CLI="$task_dir/bin/skills" \
            SKILL_TEST_LOG="$update_calls" SKILL_REF_LOG="$ref_calls" \
            "$repo/sync-agents.sh" skills-update \
            >"$cdir/update-output" 2>&1
    }
    run_update
    rg -q '^name: Poteto Mode$' "$update_home/.agents/skills/poteto-mode/SKILL.md"
    rg -q '^version: current$' "$update_home/.agents/skills/poteto-mode/SKILL.md"
    merge_log "$update_calls"
    merge_log "$ref_calls"
    [ "$(wc -l <"$update_calls" | tr -d ' ')" = 1 ]
    run_update
    merge_log "$update_calls"
    merge_log "$ref_calls"
    [ "$(wc -l <"$update_calls" | tr -d ' ')" = 1 ]
    [ "$(wc -l <"$ref_calls" | tr -d ' ')" = 2 ]
    SKILL_SOURCE_SHA=2222222 run_update
    merge_log "$update_calls"
    [ "$(wc -l <"$update_calls" | tr -d ' ')" = 2 ]

    local missing_source=https://github.com/example/missing.git
    jq --arg source "$missing_source" '
        .skills["control-cli"] |= (.source = "example/missing" | .sourceUrl = $source)
    ' "$task_dir/fixture-lock.json" >"$cdir/two-sources.json"
    cp "$update_refs" "$cdir/refs-before-failure.json"
    reset_log "$ref_calls"
    if UPDATE_LOCK="$cdir/two-sources.json" MISSING_SKILL_SOURCE="$missing_source" run_update; then
        echo 'Skills update accepted a missing ref' >&2
        exit 1
    fi
    rg -qF "Skill source ref not found: $missing_source main" "$cdir/update-output" || {
        echo "[ERROR] Skills update accepted a batch with a missing ref" >&2
        cat "$cdir/update-output" >&2
        exit 1
    }
    merge_log "$ref_calls"
    merge_log "$update_calls"
    [ "$(wc -l <"$ref_calls" | tr -d ' ')" = 2 ]
    [ "$(wc -l <"$update_calls" | tr -d ' ')" = 2 ]
    cmp "$cdir/refs-before-failure.json" "$update_refs"

    # External removal of a shared skill must not leave a per-skill link in Pi.
    rm -r "$update_home/.agents/skills/poteto-mode"
    if [ -L "$update_home/.pi/agent/skills/poteto-mode" ]; then
        echo 'Removing a shared skill left a dangling link in Pi' >&2
        exit 1
    fi
    test "$(readlink "$update_home/.pi/agent/skills")" = "$update_home/.agents/skills"
}

case_public_sync_fast_forward() {
    # Drive the public sync across a real Git fast-forward with installed skills.
    # Only unrelated plan/refresh categories and external skill downloads are stubbed.
    local cdir="$task_dir/public-sync"
    mkdir -p "$cdir"
    # shellcheck disable=SC2046
    unset $(git -C "$repo" rev-parse --local-env-vars)
    local publisher="$cdir/publisher"
    local client="$cdir/client"
    local home="$cdir/upgrade-home"
    local git_template="$cdir/git-id-template"
    smoke_git_fixture_init "$git_template" master --identity
    mkdir -p "$publisher/.agents" "$home"
    smoke_git_fixture_clone "$git_template" "$publisher"
    ln -s "$repo/sync-agents.sh" "$publisher/sync-agents.sh"
    ln -s "$repo/scripts" "$publisher/scripts"
    ln -s "$repo/config" "$publisher/config"
    local file
    for file in AGENTS.md mcp-servers.json plugin-manifest.json; do
        ln -s "$repo/.agents/$file" "$publisher/.agents/$file"
    done
    local lock='.agents/skill-lock.json'
    cp "$task_dir/fixture-lock.json" "$publisher/$lock"
    git -C "$publisher" add .
    git -C "$publisher" commit -qm 'test: manage two skills'
    git clone -q "$publisher" "$client"

    printf 'DOTFILES_SELECTION=dev,agents\n' >"$cdir/groups.env"
    printf 'activate_node() { :; }\n' >"$cdir/upgrade-install.sh"
    printf '#!/bin/bash\nexit 0\n' >"$cdir/upgrade-tools"
    cat >"$cdir/upgrade-plan" <<'STUB'
#!/bin/bash
set -eo pipefail
"$DOTFILES_DIR/sync-agents.sh" --quiet state-plan 2>/dev/null |
    awk -F '\t' '$2 == "skills"'
STUB
    cat >"$cdir/upgrade-agents" <<'STUB'
#!/bin/bash
case "$1" in
pi-packages-update | plugins-update) exit 0 ;;
*) exec "$DOTFILES_DIR/sync-agents.sh" "$@" ;;
esac
STUB
    chmod +x "$cdir/upgrade-plan" "$cdir/upgrade-agents" \
        "$cdir/upgrade-tools"

    unset CODEX_HOME PI_CODING_AGENT_DIR PI_SKILLS_DIR \
        SKILL_LOCK_REPO SKILL_LOCK_LIVE SKILL_SOURCE_REFS
    export HOME="$home" PATH="$task_dir/bin:$PATH" DOTFILES_DIR="$client"
    export DOTFILES_ENV_FILE="$cdir/groups.env"
    smoke_prime_selection_cache "$cdir/selection-cache"
    export SKILLS_CLI="$task_dir/bin/skills" SKILL_TEST_LOG="$cdir/upgrade-calls"
    export SKILL_REF_LOG="$cdir/upgrade-refs" SKILL_SOURCE_SHA=1111111
    export STATE_PLAN="$cdir/upgrade-plan" SYNC_AGENTS="$cdir/upgrade-agents"
    export AGENT_TOOLS="$cdir/upgrade-tools" CORE_TOOLS="$cdir/upgrade-tools"
    export INSTALL_SCRIPT="$cdir/upgrade-install.sh"
    unset UPDATE_SCRIPT
    run_upgrade() {
        just --justfile "$repo/justfile" sync >"$cdir/upgrade.log" 2>&1
    }
    expect_upgrade() {
        grep -F -- "$1" "$cdir/upgrade.log" >/dev/null || {
            cat "$cdir/upgrade.log" >&2
            echo "Missing sync result: $1" >&2
            exit 1
        }
    }

    "$client/sync-agents.sh" skills-update >"$cdir/seed.log" 2>&1
    test -f "$home/.agents/skills/control-cli/SKILL.md"
    local applied="$home/.agents/.dotfiles-applied-skill-lock.json"
    local refs="$home/.agents/.skill-source-refs.json"
    local live="$home/.agents/.skill-lock.json"
    # Before this fix, only the hash from the last successful sync was tracked.
    mv "$applied" "$cdir/old-applied"
    mv "$refs" "$cdir/old-refs"
    jq 'del(.skills["control-cli"])' "$publisher/$lock" >"$cdir/next-lock"
    cp "$cdir/next-lock" "$publisher/$lock"
    git -C "$publisher" commit -qam 'test: retire control-cli'

    expect_export() {
        if run_upgrade; then
            echo 'Sync accepted unknown local skill state' >&2
            exit 1
        fi
        expect_upgrade '[RESULT] EXPORT'
        expect_upgrade "[BLOCKED] skills: Skills local additions or changes: $1"
        expect_upgrade 'Run: just export'
        test -f "$home/.agents/skills/control-cli/SKILL.md"
        merge_log "$SKILL_TEST_LOG"
        test ! -s "$SKILL_TEST_LOG"
    }
    reset_log "$SKILL_TEST_LOG"
    expect_export control-cli  # No trustworthy baseline yet, even after the pull.
    cp "$cdir/old-refs" "$refs"

    local local_skill="$home/.claude/skills/local-skill"
    mkdir "$local_skill"
    printf '%s\n' '# local skill' >"$local_skill/SKILL.md"
    expect_export local-skill
    test -f "$local_skill/SKILL.md"
    rm -r "$local_skill"

    # A local replacement by the same name is not the retired managed skill.
    cp "$live" "$cdir/live-before"
    jq '.skills["control-cli"].sourceUrl = "https://github.com/example/replacement"' \
        "$live" >"$cdir/live-modified"
    cp "$cdir/live-modified" "$live"
    expect_export control-cli
    cmp "$cdir/live-modified" "$live"
    cp "$cdir/live-before" "$live"

    # A successful checkout update followed by a failed skill swap is retryable.
    if FAIL_APPLY_TARGET="$applied" FAIL_APPLY_MARKER="$cdir/upgrade-failed" run_upgrade; then
        echo 'Failed skill swap passed sync' >&2
        exit 1
    fi
    expect_upgrade '[RESULT] FAIL'
    test -f "$cdir/upgrade-failed"
    test -f "$home/.agents/skills/control-cli/SKILL.md"
    test ! -e "$applied"
    cmp "$cdir/old-refs" "$refs"
    cmp "$cdir/live-before" "$live"
    cmp "$client/$lock" "$publisher/$lock"

    run_upgrade || fail_log "$cdir/upgrade.log" "sync"
    expect_upgrade '[RESULT] PASS'
    local root
    for root in .agents/skills .claude/skills .pi/agent/skills; do
        test ! -e "$home/$root/control-cli"
        test ! -L "$home/$root/control-cli"
        test -f "$home/$root/poteto-mode/SKILL.md"
    done

    # Future upgrades do not depend on the old Git blob hash cache.
    rm "$refs"
    printf '{"skills":{}}\n' >"$publisher/$lock"
    git -C "$publisher" commit -qam 'test: retire the last skill'
    run_upgrade || fail_log "$cdir/upgrade.log" "sync"
    expect_upgrade '[RESULT] PASS'
    test ! -e "$home/.agents/skills/poteto-mode"
}

smoke_parallel_init "$task_dir/parallel" 6
smoke_parallel_add "preflight-and-lanes" case_preflight_and_lanes
smoke_parallel_add "staging-failures" case_staging_failures
for state in empty partial complete broken alias no_url apply_failure rollback_failure backup_collision; do
    smoke_parallel_add "state-${state}" case_state "$state"
done
smoke_parallel_add "skills-update-and-pi" case_skills_update_and_pi
smoke_parallel_add "public-sync-fast-forward" case_public_sync_fast_forward
smoke_parallel_wait

echo '[INFO] Skill install smoke test passed'
