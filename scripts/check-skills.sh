#!/bin/bash
# Exercise export and transactional replacement without touching installed skills.
set -euo pipefail
cd "$(dirname "$0")/.."
# Real tools before mise shims, which fail under the scratch HOME below.
# shellcheck source=scripts/host-tools.sh
source scripts/host-tools.sh
sandbox="$(mktemp -d)"
trap 'rm -rf "$sandbox"' EXIT
export HOME="$sandbox"
unset DOTFILES_OPERATION_CHANGES

# shellcheck disable=SC2034
{
    QUIET=false
    AGENT_SKILLS_DIR="$HOME/.agents/skills"
    CLAUDE_SKILLS_DIR="$HOME/.claude/skills"
    PI_SKILLS_DIR="$HOME/.pi/agent/skills"
    AGENT_DOCS_DIR="$HOME/.agents/docs"
    CLAUDE_DOCS_DIR="$HOME/.claude/docs"
    PI_DOCS_DIR="$HOME/.pi/agent/docs"
    SKILL_LOCK_REPO="$HOME/repo.json"
    SKILL_LOCK_LIVE="$HOME/.agents/.skill-lock.json"
    SKILLS_CLI=skills
}
source scripts/agents/common.sh
source scripts/agents/skills.sh
source scripts/agents/skills-stage.sh

mkdir -p "$AGENT_SKILLS_DIR" "$CLAUDE_SKILLS_DIR"
printf '{"skills":{}}\n' >"$SKILL_LOCK_REPO"
cp "$SKILL_LOCK_REPO" "$SKILL_LOCK_LIVE"
cp "$SKILL_LOCK_REPO" "$APPLIED_SKILL_LOCK"
STAGED_SKILLS_ROOT="$HOME/staged"
STAGED_SKILLS_HOME="$STAGED_SKILLS_ROOT/home"
STAGED_SKILL_LOCK="$STAGED_SKILLS_ROOT/lock.json"
mkdir -p "$STAGED_SKILLS_ROOT/docs" "$STAGED_SKILLS_HOME/.agents/skills"
cp "$SKILL_LOCK_REPO" "$STAGED_SKILL_LOCK"
apply_staged_skills
cmd_skills_check
[ ! -e "$AGENT_SKILLS_DIR/rex" ]

for root in "$AGENT_SKILLS_DIR" "$CLAUDE_SKILLS_DIR"; do
    mkdir "$root/rex"
    printf '%s\n' --- 'name: rex' metadata: '  rex-stub: "2"' --- "$root" >"$root/rex/SKILL.md"
done
build_skill_export_candidate "$HOME/export.json"
jq -e '.skills == {}' "$HOME/export.json" >/dev/null
cmd_skills_plan | grep '^PASS'
# The Claude app's account skills are not managed and survive replacement.
mkdir -p "$CLAUDE_SKILLS_DIR/synced/account/demo"
touch "$CLAUDE_SKILLS_DIR/synced/account/demo/SKILL.md"
# Force replacement rather than the unchanged-state shortcut.
touch "$STAGED_SKILLS_ROOT/docs/updated"
rm -rf "$STAGED_SKILLS_ROOT/candidates"
apply_staged_skills
[ -f "$AGENT_DOCS_DIR/updated" ]
[ -f "$CLAUDE_SKILLS_DIR/synced/account/demo/SKILL.md" ]
for root in "$AGENT_SKILLS_DIR" "$CLAUDE_SKILLS_DIR"; do
    grep -Fxq "$root" "$root/rex/SKILL.md"
done
cmd_skills_check

# An excluded skill stays exactly as installed when another skill changes.
(
    AGENT_EXCLUDED_FILE="$HOME/excluded.json"
    echo '{"skills":["leave-alone"]}' >"$AGENT_EXCLUDED_FILE"
    mkdir "$AGENT_SKILLS_DIR/leave-alone"
    echo private >"$AGENT_SKILLS_DIR/leave-alone/SKILL.md"
    ln -s "$AGENT_SKILLS_DIR/leave-alone" "$CLAUDE_SKILLS_DIR/leave-alone"
    echo '{"skills":{"leave-alone":{"source":"local/test","sourceType":"github","sourceUrl":"https://github.com/local/test"}}}' >"$SKILL_LOCK_LIVE"
    rm -rf "$STAGED_SKILLS_ROOT/candidates"
    touch "$STAGED_SKILLS_ROOT/docs/another"
    apply_staged_skills
    grep -qx private "$CLAUDE_SKILLS_DIR/leave-alone/SKILL.md"
    jq -e '.skills["leave-alone"].source == "local/test"' "$SKILL_LOCK_LIVE" >/dev/null
    cmd_skills_check
    cmd_skills_plan | grep '^PASS'
)
rm -rf "$AGENT_SKILLS_DIR/leave-alone" "$CLAUDE_SKILLS_DIR/leave-alone"
cp "$SKILL_LOCK_REPO" "$SKILL_LOCK_LIVE"

# Repair a missing skill without refreshing another from the same source.
(
    mkdir "$AGENT_SKILLS_DIR/current"
    echo original >"$AGENT_SKILLS_DIR/current/SKILL.md"
    stage="$STAGED_SKILLS_HOME/.agents/skills"
    mkdir "$stage/current" "$stage/missing"
    echo upstream >"$stage/current/SKILL.md"
    echo restored >"$stage/missing/SKILL.md"
    echo '{"skills":{"current":{"source":"test/a"},"missing":{"source":"test/a"}}}' >"$SKILL_LOCK_REPO"
    cp "$SKILL_LOCK_REPO" "$STAGED_SKILL_LOCK"
    echo '{"skills":{"current":{"source":"test/a","commit":"before"}}}' >"$SKILL_LOCK_LIVE"
    reuse_installed_skills
    grep -qx original "$stage/current/SKILL.md"
    grep -qx restored "$stage/missing/SKILL.md"
    jq -e '.skills.current.commit == "before"' "$STAGED_SKILL_LOCK" >/dev/null
    rm -rf "$stage/current" "$stage/missing" "$AGENT_SKILLS_DIR/current"
    echo '{"skills":{}}' >"$SKILL_LOCK_REPO"
    cp "$SKILL_LOCK_REPO" "$STAGED_SKILL_LOCK"
    cp "$SKILL_LOCK_REPO" "$SKILL_LOCK_LIVE"
)

# A managed name collision must stop the replacement, not merge directories.
rm -rf "$STAGED_SKILLS_ROOT/candidates"
mkdir "$STAGED_SKILLS_HOME/.agents/skills/rex"
if apply_staged_skills 2>"$HOME/error"; then exit 1; fi
grep -q 'Rex stub conflicts' "$HOME/error"
grep -Fxq "$AGENT_SKILLS_DIR" "$AGENT_SKILLS_DIR/rex/SKILL.md"

# Neither the name alone nor the marker on another skill is an exemption.
mv "$AGENT_SKILLS_DIR/rex" "$AGENT_SKILLS_DIR/other"
mkdir "$AGENT_SKILLS_DIR/rex"
printf '%s\n' --- 'name: rex' --- '  rex-stub: "2"' >"$AGENT_SKILLS_DIR/rex/SKILL.md"
if build_skill_export_candidate "$HOME/export.json" 2>"$HOME/error"; then exit 1; fi
grep -Fxq '  - rex' "$HOME/error"
grep -Fxq '  - other' "$HOME/error"

# Only local changes belong in either export. Use fictional sources, offline.
AGENT_SKILLS_DIR="$HOME/export-skills"
mkdir "$AGENT_SKILLS_DIR"
fixture_lock() {
    jq -n --argjson skills "$1" '{
        skills: ($skills | map_values({
            source: ., sourceType: "github", sourceUrl: ("https://github.com/" + .)
        }))
    }'
}
fixture_lock '{"pending":"test/new","moved":"test/new"}' >"$SKILL_LOCK_REPO"
fixture_lock '{"retired":"test/old","moved":"test/old"}' >"$APPLIED_SKILL_LOCK"
fixture_lock '{"retired":"test/old","moved":"test/old","added":"test/local"}' >"$SKILL_LOCK_LIVE"
for name in retired moved added; do
    mkdir "$AGENT_SKILLS_DIR/$name"
    touch "$AGENT_SKILLS_DIR/$name/SKILL.md"
done
build_skill_export_candidate "$HOME/export.json"
jq -e --slurpfile repo "$SKILL_LOCK_REPO" '
    .skills.added.source == "test/local" and
    (del(.skills.added) | .skills == $repo[0].skills)
' "$HOME/export.json" >/dev/null

fixture_lock '{"pending":"test/new","moved":"test/old","retired":"test/old"}' >"$APPLIED_SKILL_LOCK"
skill_export_changes "$SKILL_LOCK_REPO" "$SKILL_LOCK_LIVE" |
    jq -e 'map([.action, .name]) == [["ADD","added"],["REMOVE","pending"]]' >/dev/null
# A local removal must not undo a concurrent change in the repo.
fixture_lock '{"pending":"test/old","moved":"test/old","retired":"test/old"}' >"$APPLIED_SKILL_LOCK"
skill_export_changes "$SKILL_LOCK_REPO" "$SKILL_LOCK_LIVE" |
    jq -e 'map(.action) == ["ADD"]' >/dev/null
printf 'invalid\n' >"$APPLIED_SKILL_LOCK"
skill_export_changes "$SKILL_LOCK_REPO" "$SKILL_LOCK_LIVE" |
    jq -e 'all(.[]; .action != "REMOVE") and
        any(.[]; .name == "moved" and .action == "CHANGE SOURCE")' >/dev/null

# Links that sync-claude.sh made before the shared lock existed are not local
# skills. No export can save them, so they must not block the first install.
(
    legacy="$HOME/.cache/claude-skill-repos/resolved/retired-skill"
    AGENT_SKILLS_DIR="$HOME/first/agents/skills"
    CLAUDE_SKILLS_DIR="$HOME/first/claude/skills"
    # shellcheck disable=SC2034
    PI_SKILLS_DIR="$AGENT_SKILLS_DIR"
    SKILL_LOCK_LIVE="$HOME/first/agents/.skill-lock.json"
    APPLIED_SKILL_LOCK="$HOME/first/agents/applied.json"
    mkdir -p "$legacy" "$AGENT_SKILLS_DIR" "$CLAUDE_SKILLS_DIR"
    touch "$legacy/SKILL.md"
    ln -s "$legacy" "$CLAUDE_SKILLS_DIR/retired-skill"
    cmd_push_skills() { echo pushed; }
    cmd_skills_plan >"$HOME/plan"
    grep -q $'^FAIL\tskills\tupdate\t.*stale links: retired-skill' "$HOME/plan"
    if grep '^EXPORT' "$HOME/plan"; then exit 1; fi
    cmd_install_skills | grep -qx pushed

    # A skill of the user still blocks, with advice that works without a lock.
    mkdir "$HOME/mine"
    touch "$HOME/mine/SKILL.md"
    ln -s "$HOME/mine" "$CLAUDE_SKILLS_DIR/mine"
    if cmd_install_skills >"$HOME/log" 2>&1; then exit 1; fi
    grep -q '^\[BLOCKED\].*: mine$' "$HOME/log"
    grep -q '^Move these skills out of ' "$HOME/log"
    if grep -q ' export ' "$HOME/log"; then exit 1; fi

    # Pruning removes the old link only, never the skill it points to.
    : >"$HOME/none"
    rm "$CLAUDE_SKILLS_DIR/mine"
    prune_skill_dir "$CLAUDE_SKILLS_DIR" "$HOME/none"
    [ ! -L "$CLAUDE_SKILLS_DIR/retired-skill" ]
    [ -f "$legacy/SKILL.md" ]
)

# A failed check must not hide local skills: sync would then remove them.
for problem in missing-dir stale-link; do
    case "$problem" in
    missing-dir) mv "$CLAUDE_SKILLS_DIR" "$HOME/claude-skills" ;;
    stale-link) ln -s "$HOME/missing" "$CLAUDE_SKILLS_DIR/stale" ;;
    esac
    cmd_skills_plan >"$HOME/plan"
    grep -q $'^FAIL\tskills\tupdate\t' "$HOME/plan"
    grep -q $'^EXPORT\tskills\texport\t.*added' "$HOME/plan"
    [ "$problem" != missing-dir ] || mv "$HOME/claude-skills" "$CLAUDE_SKILLS_DIR"
done
