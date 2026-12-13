# Setup and synchronization

Install or apply dotfiles while preserving runtime credentials and sessions.

## Sub-features

- `setup` creates links and invokes the agent adapters of active harnesses
  ([groups](groups.md) `harnesses`).
- `sync` applies repository config and detects drift on a second read.
- `sync` and `upgrade` fast-forward the checkout before `update` plans local
  changes. An `EXPORT` row or a blocking failure stops local application
  without undoing the pull. Otherwise `update` applies MCP, settings, links,
  shell and hook changes, then checks the final state.
- `export` prepares settings, MCP, skills, plugins, and recognized tools in one
  transaction. `export skills` lets the user select global skill additions,
  removals, and source changes without changing installed skills.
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
- `just export` for one confirmed portable export into a clean checkout.
- `just export skills` for a searchable list of global skill changes.
- With GNU Make, use `make install`, `make sync`, `make upgrade`,
  `make status`, `make export`, or `make export-skills`.

## Verification

- **Installation results.** Run `bash scripts/check-cli.sh` with Make and
  just installed. Optional failures allow later steps but fail the command.
  Required failures stop immediately. Skipped steps do not count as failures.
- **Link backups.** Run `bash scripts/check-install-tree.sh`. A replacement
  reports both paths, never file contents, even in the verbose sync log.
  A failed backup leaves the original intact.
- **Skill export and sync.** Run `bash scripts/check-skills.sh` to verify local
  changes, pending repository updates, and Rex preservation in a temporary home.
- **Upstream skills preflight.** Run `./sync-agents.sh skills-preflight` to
  validate `.agents/skill-lock.json` against current upstream repositories.

## Gotchas

- If a selected link belongs to another worktree, run install, sync or
  upgrade from the directory in the error. Sync and upgrade stop before
  fetching. See [Link ownership](machine.md#verification).
- `just install`, `just sync`, and `just upgrade` can replace local
  preferences and skills. Back up and review before live application.
