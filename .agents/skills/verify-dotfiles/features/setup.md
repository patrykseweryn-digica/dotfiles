# Setup and synchronization

Install or apply dotfiles while preserving runtime credentials and sessions.

## Sub-features

- `setup` creates links and invokes the agent adapters of active harnesses
  ([groups](groups.md) `harnesses`).
- `sync` applies repository config and detects drift on a second read.
- `sync` and `upgrade` fast-forward the checkout before `update` plans local
  changes. A blocking failure stops local application without undoing the
  pull. An `EXPORT` row holds back only its own category; a settings row also
  holds MCP and hooks, which write the same files. `update` applies the rest,
  then checks the final state. Undeclared plugins only warn. Both stop after
  the pull if the branch lacks commits from `origin/HEAD`, unless
  `DOTFILES_ALLOW_STALE=1` is set.
- `export` prepares settings, MCP, skills, plugins, and recognized tools in one
  transaction. In a terminal, users can mark changes across all categories
  or limit the picker to one category.
- `portable-shell` starts Zsh on simulated macOS/Linux layouts.
- `groups` limits install, sync, upgrade, and status to active install tree
  paths ([groups](groups.md)). First `just install` without
  `DOTFILES_SELECTION` opens the picker on a TTY or writes
  `DOTFILES_SELECTION=` non-interactively. Cancelling exits 1 without saving
  a selection. Install can create `.env` and bootstrap `uv` before the picker.
- `apps` installs selected GUI applications via filtered `Brewfile` on
  macOS and `apt-get`/`snap` on screened Linux with `sudo` (`scripts/apps.sh`).

## How to get to it (user POV)

- `just install` for full setup.
- `just sync` for a fast-forward pull and local convergence.
  The checkout must be clean.
- `just upgrade` for the same pull plus upstream tool, skill, and plugin
  updates.
- `just update` applies local state without pulling the checkout. This
  private recipe does not appear in the menu.
- `just export` for one confirmed portable export from a clean checkout,
  merged through a pull request (`scripts/agents/export-publish.sh`).
- `just export <category>` for `settings`, `mcp`, `skills`, `plugins` or `tools`.
- With GNU Make, use `make install`, `make sync`, `make upgrade`,
  `make status`, `make export`, or `make export-<category>`.

## Verification

- **Installation results.** Run `bash scripts/check-cli.sh` with Make and
  just installed. Optional failures allow later steps but fail the command.
  Required failures stop immediately. Skipped steps do not count as failures.
- **Link backups.** Run `bash scripts/check-install-tree.sh`. A replacement
  reports both paths, never file contents, even in the verbose sync log.
  A failed backup leaves the original intact.
- **Export transaction.** Check [export rollback](#export-rollback) for all
  export commands. The `skills-check` hook also runs this check.
- **Export publishing.** `scripts/check-export.sh` also publishes to a local
  bare origin with a fake `gh`. It covers the merge, a failed commit and its
  cleanup, a failed push, pull request and check, and the return to the default branch. Only a real
  export proves the GitHub side.
- **Export menu and undo.** `scripts/check-menu.py` drives the menu on a
  terminal. `scripts/check-export.sh` undoes each kind of change on fixture
  files with fake agent CLIs, so it does not prove real plugin or npm removal.
- **Skill export and sync.** Run `bash scripts/check-skills.sh` to verify local
  changes, pending repository updates, and preservation of Rex stubs and Claude
  app synced skills in a temporary home.
- **Upstream skills preflight.** Run `./sync-agents.sh skills-preflight` to
  validate `.agents/skill-lock.json` against current upstream repositories.
  It needs access to the private skill sources. Sync does not: it warns, skips
  them and keeps their installed skills. The next sync checks access again.

### Export rollback

If one write fails and recovery works, every target must retain its original
bytes or remain absent. A partial export can mix old and new settings.

Run `bash scripts/check-export.sh` from the checkout (tested with Bash 3.2.57).
It calls the real Bash functions in a temporary directory, not a model.
Expect 189 passing cases:

- For 1-3 targets, try every combination of existing and missing files.
  For 4-7, use existing files only. Seven is the full export plan.
- For each layout, check a successful write, then fail each `mkdir` or `cp`
  once in execution order. Failed copies leave partial bytes.
- In two more cases, fail the third target's directory creation or copy,
  then fail the first restore. Check the warning, target, retained backup
  and remaining files after staging cleanup.
- Assume distinct regular files and no concurrent writers. The check does
  not cover crashes, metadata, candidate generation or all recovery failures.

Compare the covered code with the last verified commit:

```bash
base=64df2168e38e50185eed33169a682d9a35b70582
git diff "$base" -- scripts/agents/export.sh scripts/agents/skills.sh
```

- `scripts/agents/export.sh`: check the target list in `plan_export` and
  the writes in `apply_export_candidates` and `rollback_export_targets`.
- `scripts/agents/skills.sh`: `cmd_export_skills` passes one lock file
  to the same transaction.

On failure, read the target count, presence mask (bit 0 is target 0),
failed call and mismatched file. Check whether the call still represents
a real write. If the sequence changed intentionally, update the injection
points and bounds. If a target differs after recovery, report the sequence
as a bug. Do not relax the assertion.

In a scratch checkout, remove the rollback call after a failed candidate
copy. The check must fail. Restore the call and rerun. Advance the sync
commit only after checking that the harness still matches the code.

## Gotchas

- If a selected link belongs to another worktree, run install, sync or
  upgrade from the directory in the error. Sync and upgrade stop before
  fetching. See [Link ownership](machine.md#verification).
- `just install`, `just sync`, and `just upgrade` can replace local
  preferences and skills. Back up and review before live application.
