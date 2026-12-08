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

## Driving it with Bash smoke scripts

Preconditions: dependencies from SKILL.md; run from the checkout root.

- **Install and repeat.** Run `bash scripts/smoke-install-dotfiles.sh` and
  `bash scripts/smoke-plugin-install.sh`. They drive install helpers with an
  isolated HOME through fresh, partial, converged, failed and repeated states
  on the platform matrix. The plugin smoke runs every state on Linux x86_64
  and one fresh install on each other uname fixture. External installers
  are stubbed. The install smoke also runs real prek in a fixture checkout:
  fixture commits must run prek once, never an old pre-commit or prek
  shim, and keep running a custom hook. With Git 2.54+ and prek 0.6.1+
  no hook shim may remain; prek registers a Git config hook. prek and the
  version check must use the same git binary.
- **Plan and update.** Run `bash scripts/smoke-update-local.sh`. It drives
  public `just sync` and `just upgrade` in an isolated HOME and checkout.
  A stalled fetch, a local addition, and an unreadable plugin plan stop sync
  before changes. Require the plugin failure to name the unreadable
  marketplace. In `upgrade`, a stalled operation stops with its
  child process; independent phases continue and dependent phases report
  `NOT RUN` with a reason. The test then
  checks repeat orchestration and unchanged HOME with updater stubs.
  This does not prove real download reuse or installer idempotence.
  The caller starts with an older Node; the final check after `upgrade`
  must see the Node and npm CLIs that the refresh installed, and `upgrade`
  must clean up the unused older Node. A converged `sync` makes no upstream
  refresh. It also drives `just sync` and `just upgrade` in an 80-column PTY
  and without a terminal: a single overwritten phase line without installer
  chatter in TTY, one timed result line when nothing changes, grouped concrete
  changes, restrained color with `NO_COLOR=1`, 80-column wrapping of long
  names, named pre-update blocks, named incomplete cleanup with holding PID,
  explicit `unknown cause` and log pointers on failures, zero CR/ANSI in
  non-TTY output, and phase timings plus redacted diagnostics in
  `DOTFILES_OPERATION_LOG`.
- **Disk space and old-version cleanup.** Run
  `bash scripts/smoke-disk-cleanup.sh`. It drives public `just sync`,
  `just upgrade`, and `just status` in isolated HOME fixtures. Verify:
  insufficient free space on the target filesystem blocks `sync` and `upgrade`
  before installs and names the mountpoint/filesystem; new versions pass a
  launch check before old versions are deleted; successful `upgrade` leaves
  only the active version of managed mise tools (Node, core, npm) and native
  versioned tools (Claude Code, Cursor CLI) while leaving unmanaged tools and
  user files intact; failed upgrades or broken new binaries preserve the
  previous working version; old versions held by a running process (or when
  process inspection hits an obstacle) stay intact, processes are never killed,
  independent phases continue, the report names tool, version, process+PID or
  obstacle, and next step, and the command exits non-zero; a follow-up `sync`
  or `upgrade` after process exit removes the leftover version without
  re-downloading; `status` warns on low local disk space without network.
- **Block on a local Codex plugin.** Run `bash scripts/smoke-doctor.sh`.
  The public `just sync` fetches from a local Git checkout and uses the real
  planner. Require `EXPORT`, the plugin name, and no changes to fixture HOME,
  even if the plan contains an independent repair. Sync logs go outside HOME.
- **Bounded operations.** Run `bash scripts/smoke-operation.sh`. It stalls a
  command with a child process under a 1 s limit, without GNU `timeout`, and
  on Linux also without `ps`. Both processes must stop. The report must name
  the element, operation, cause, exit code, tool output, next step, and log.
  A quick successful operation must not call `ps` or leave a watchdog
  `sleep`. Concurrent quick operations must return before the timeout.
  Run this case on macOS CI to cover the system Bash 3.2.
- **Export once.** Run `bash scripts/smoke-export.sh`. It checks the clean-tree
  gate, one confirmation, settings allowlists, MCP conflict/privacy rejection,
  skill upstream/rename gates, plugin providers, recognized and unknown tools,
  rollback, and absence of staging, commits, pushes, or live mutations.
  A live Herdr hook with an absolute path must export as one `$HOME` hook.
  It also drives `make export-skills` in a terminal with a stubbed selector.
  Require unmarked and unrestorable skills to stay out of the export plan.
  Check the real selector with several differences in an isolated HOME.
  Press Enter without marking; require no review. Filter to a subset, mark
  with Ctrl+A, and review with Enter. Require only matching changes.
  Repeat without a filter; require all changes. Refuse the write both times.
  Verify Tab still marks one change and Esc cancels.
- **Stage and apply skills.** Run `bash scripts/smoke-skill-install.sh`.
  Require current content in every active runtime, no live changes after
  staging or network failures, rollback after apply failures, and no new
  backup on an unchanged repeated push. Deleting a skill from the shared
  directory must remove its entry from Pi without leaving a broken link.
  The script also runs public `just sync` with a real Git fast-forward and
  installed skills.
  Require repository removals to apply. Unknown and locally replaced skills
  must stop sync before downloads, name the skill, and suggest `just export`.
  A failed swap must preserve the last applied inventory for retry.
  The test stubs skill downloads and unrelated categories.
- **Skill support docs.** Run `bash scripts/smoke-skill-docs.sh`. A skill
  linking `../../docs/<path>` must get that file in `~/.agents/docs`, with
  each runtime `docs` directory linked to it. Doctor reports a missing doc
  as skills `UPDATE` without network access. A failed download changes
  nothing. Staging rejects unsafe paths. Two packages may ship one doc;
  only different content fails. The test simulates downloads.
  Dangling and looping skill links must fail `skills-check`, which names
  each link path without `find` error text, and set skills `FAIL` in the plan.
  For real upstream, run `skills-update` with a scratch HOME and a lock
  subset, then `skills-check` in that HOME.
- **Upstream skill path.** `smoke-skill-install.sh` also covers a skill that
  the skills CLI resolves from another upstream path than `skillPath`.
  Staging must fail and name both paths. Upstream repositories can hold two
  copies of one skill, for example `cursor/plugins` pstack.
  `./sync-agents.sh skills-preflight` checks every real entry.
- **Plugin marketplace refresh.** Run `bash scripts/smoke-claude-plugin-sync.sh`
  and `bash scripts/smoke-codex-plugin-sync.sh`. Both verify bounded parallel
  marketplace refreshes under `plugins-update` with isolated per-marketplace
  staging (`CLAUDE_CONFIG_DIR` / `CODEX_HOME`), single-parent state commits,
  overlapping timestamps and phase timing in the operation log, and preservation
  of succeeded marketplace results and failure diagnostics when one marketplace
  fails.
- **Sync internals.** Run `bash scripts/smoke-agent-sync-interface.sh`.
  Pull previews, cancellation/conflicts and direct adapter entries are
  exercised without importing or replacing live user preferences.
- **Start shell.** Run `bash scripts/smoke-zshrc-startup.sh`. Require clean
  startup, correct platform paths, Cursor/Grok command precedence, unknown
  terminal fallback, preservation of a known terminal, and `~/.zfunc`
  completions ahead of zsh's own (`delta` maps to `_delta`, not `_sccs`).
  The test runs without carapace on PATH. With carapace, `.zshrc` gives
  carapace the commands it completes, so this test does not cover them.
- **SSH config and work identity.** Run `bash scripts/smoke-ssh-config.sh`.
  It checks SSH config modes (`prepend`, `preserve`, `replace`) and verifies
  `ssh.sh` configures `id_ed25519_work` and `config.d/work.conf` only when
  `work/identity` is active, skips them without `WORK_EMAIL` when unselected,
  and fails clearly when `work/identity` is active without `WORK_EMAIL`.
- **SSH startup.** Run `bash scripts/smoke-ssh-zsh.sh`. Require explicit start
  and end markers on the managed auto-zsh block, replacement of legacy blocks
  while preserving custom user lines, noninteractive `bash -lc` execution with
  `SSH_CONNECTION` set, interactive Zsh startup under non-Zsh login shells, and
  block removal when the default login shell is Zsh. `smoke-doctor.sh` covers
  the `shell:auto-zsh` status row and real `just sync` repair/removal;
  `smoke-update-local.sh` covers its sync/upgrade apply.
- **Login shells.** The same script drives real `zsh -lc` in a fixture HOME:
  the `~/.zprofile` block must put `mise env` tool paths (no shims) ahead
  of a Homebrew line, replace a legacy `--shims` block, keep local lines,
  stay unchanged on repeat, move after a later Homebrew line, and do
  nothing without mise. `smoke-doctor.sh` covers the `shell` row and
  `smoke-update-local.sh` covers its sync apply.
- **GUI applications.** Run `bash scripts/smoke-macos-apps.sh`. Verify
  filtered `Brewfile` installs (`--no-upgrade`), VS Code CLI/extensions and
  Rectangle defaults gating on macOS, plus Linux `apt-get`/`snap` installs
  with `sudo`, administrator-command skips when `HAS_SUDO=false`,
  `macOS only` skips, and headless (`DOTFILES_SCREEN=no`) skips.
- **Clean Linux install.** Build `.github/ci/clean-install.Dockerfile` on the
  native amd64 and arm64 CI runners. The image runs `make install`,
  `make sync`, `make upgrade`, and `make status` without just, as a user
  without sudo or SSH state.
  Use the build command in `.github/workflows/check.yml`; it requires Docker
  with BuildKit, network access, and the `github_token` build secret.
  The image excludes SSH and account-dependent remote Codex plugins.
- **Proof.** Capture stdout/stderr and exit codes; each script must exit zero.

## Gotchas

- `just install`, `just sync`, and `just upgrade` can replace local
  preferences and skills.
  Use fixture scripts for testing; back up and review before live application.
- SSH, sudo and external downloads are simulated by smoke tests. The separate
  upstream CI preflight and a live `./sync-agents.sh skills-preflight` use real
  networks; report which boundary was exercised.
- Darwin/Linux uname fixtures do not replace actual Linux CI execution.
- A local Docker build proves only the host architecture unless emulation is
  requested explicitly.
- The shell fixtures do not prove live Ghostty SSH integration.
