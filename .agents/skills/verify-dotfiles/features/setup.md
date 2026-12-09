# Setup and synchronization

Install or apply dotfiles while preserving runtime credentials and sessions.

## Sub-features

- `setup` creates links and invokes the agent adapters of active harnesses
  ([groups](groups.md) `harnesses`).
- `sync` applies repository config and detects drift on a second read.
- `update` plans local state and stops before any change when a row needs
  `EXPORT`. Otherwise it applies managed MCP state plus independent
  settings, link, shell and hook categories, and checks the final state.
- `export` prepares settings, MCP, skills, plugins, and recognized tools in one
  transaction. `export skills` lets the user select global skill additions,
  removals, and source changes without changing installed skills.
- `portable-shell` starts Zsh on simulated macOS/Linux layouts.
- `groups` limits install, sync, upgrade, and status to active install tree
  paths ([groups](groups.md)). First `just install` without
  `DOTFILES_SELECTION` opens the picker on a TTY (aborting with exit 1 and
  no write on cancel) or writes `DOTFILES_SELECTION=` non-interactively.
- `apps` installs selected GUI applications via filtered `Brewfile` on
  macOS and `apt-get`/`snap` on screened Linux with `sudo` (`scripts/apps.sh`).

## How to get to it (user POV)

- `just install` for full setup.
- `just sync` for a fast-forward pull and local convergence.
  The checkout must be clean.
- `just upgrade` for the same pull plus upstream tool, skill, and plugin
  updates.
- `just export` for one confirmed portable export into a clean checkout.
- `just export skills` for a searchable list of global skill changes.
- With GNU Make, use `make install`, `make sync`, `make upgrade`,
  `make status`, `make export`, or `make export-skills`.

## Verification

- **Clean Linux install.** Build `.github/ci/clean-install.Dockerfile` on the
  native amd64 and arm64 CI runners. The image runs `make install`,
  `make sync`, `make upgrade`, and `make status` without just, as a user
  without sudo or SSH state.
  Use the build command in `.github/workflows/check.yml`; it requires Docker
  with BuildKit, network access, and the `github_token` build secret.
  The image excludes SSH and account-dependent remote Codex plugins.
- **Upstream skills preflight.** Run `./sync-agents.sh skills-preflight` to
  validate `.agents/skill-lock.json` against current upstream repositories.

## Gotchas

- `just install`, `just sync`, and `just upgrade` can replace local
  preferences and skills. Back up and review before live application.
- A local Docker build proves only the host architecture unless emulation is
  requested explicitly.
