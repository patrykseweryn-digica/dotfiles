# Dotfiles instructions

Resolve the following paths from the repository root.

## Agent skills

### Issue tracker

Use GitHub Issues in `p-severin/dotfiles`.
See `docs/agents/issue-tracker.md`.

### Triage labels

Use the five standard roles. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context. See `docs/agents/domain.md`.

## Skill sources

Remote skills intentionally track current upstream. Do not pin them to commits
or retain obsolete copies to keep installation green. Before changing live
skill state, validate every inventory entry against current upstream; reconcile
removed or renamed skills explicitly and fail before modifying runtimes.
Only sources in `PRIVATE_SKILL_SOURCES` (`scripts/agents/common.sh`) may be
skipped with a warning, on machines without access to them.
Every skill installs from an upstream entry in `.agents/skill-lock.json`.
Personal skills live in `p-severin/skills`. Do not copy skills into this
repository; only its own `verify-dotfiles` skill lives here.

## Verification

Before changes, applying config to a machine, or committing, use
`.agents/skills/verify-dotfiles/SKILL.md`. Run its relevant feature recipes
after changes and `just test` before commits. Compare live machine failures
with the baseline; investigate every new failure. Do not bypass failed hooks
or claim Linux verification without a Linux run. Keep proof artifacts local.

## Enforced rules

| Rule | Enforcement |
| --- | --- |
| No shims. Run tools from their install paths (`mise env`, `mise activate`); only shim-removal code may name mise shims. prek uses a Git config hook; a `.git/hooks/pre-commit` shim is allowed only on Git older than 2.54. | `no-shims` hook (`scripts/check-no-shims.sh`). |
| The lock owns skill names and paths. Do not duplicate its membership in tests. | `./sync-agents.sh skills-preflight` checks each lock entry against current upstream. |
| Pi must not mirror individual shared skills. | `sync-agents.sh` links `~/.pi/agent/skills` directly to `~/.agents/skills`. |

## Maintaining this file

Keep this file for knowledge useful to almost every future agent session in this project.
Do not repeat what the codebase already shows; point to the authoritative file or command instead.
Prefer rewriting or pruning existing entries over appending new ones.
When updating this file, preserve this bar for all agents and keep entries concise.
