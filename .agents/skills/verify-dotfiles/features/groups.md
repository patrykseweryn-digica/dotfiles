# Install groups

`config/install-tree.toml` declares the install tree. A machine selects
paths in it: `DOTFILES_SELECTION` in the local env file. `install`,
`sync`, `upgrade`, `status`, `core-tools.sh`, `agent-tools.sh`,
`managed-links.sh`, `state-plan.sh`, and `sync-agents.sh` select every
step, phase, category, tool, link, skill, plugin, and MCP server by
install tree path via one shared `install-tree.py resolve` call and
report skipped elements with `<path>` and their reason.

## Sub-features

- `setting` reads `DOTFILES_SELECTION` only from the local env file
  (`DOTFILES_ENV_FILE`, default `.env`): comma-separated paths, and
  `-<path>` for an exclusion. `.env.example` omits `DOTFILES_SELECTION=`:
  a missing key triggers first-install choice, while a present empty
  `DOTFILES_SELECTION=` installs required nodes only.
- `first-install`: when `install` runs without a `DOTFILES_SELECTION` (or
  legacy `DOTFILES_GROUPS`) key, on an interactive terminal it runs
  `scripts/install-tree.py pick --first-install` (exit `0` writes the
  normalized selection and installs; exit `2` writes nothing and exits `1`;
  exit `1` on `InvalidTree`/`PickerUnavailable` writes nothing and exits `1`).
  Non-interactively, it writes `DOTFILES_SELECTION=` and installs required
  nodes only. When `DOTFILES_SELECTION=` is already present, the picker does
  not open and only required nodes install.
- `rules`: `scripts/install-tree.py` resolves the selection (SELECTION
  RULES in its source). A selected branch selects its descendants, also
  elements added later. An exclusion removes a descendant. The most
  specific path wins. Required nodes are always selected, cannot be
  excluded, and are never stored. A branch whose elements are all required
  counts as required.
- `old groups`: core is always selected; `agents` when an element below
  `agents` is selected; `desktop` when an element below `editors/vscode`
  or `apps` is selected.
- `migration`: without `DOTFILES_SELECTION`, the old `DOTFILES_GROUPS`
  setting is translated: `core` or none -> `dev/lint,dev/hooks`; `agents`
  -> `agents,dev`; `desktop` -> `editors/vscode,apps`; every old setting
  also `work/identity`. `install`, `sync`, `enable` and `disable` write it
  once and print `[INFO] Migrated ... to DOTFILES_SELECTION=...`.
  `groups` and `status` translate it without writing.
- `commands`: `just groups` shows the tree: marks ✓ ○ ~ !, "n of m" per
  branch, and a reason for skipped nodes (`needs a screen`, `needs sudo`,
  `macOS only`, `Linux only`, `requires <path>`). It expands a branch only
  when its descendants differ in status. `just enable <path>` writes the
  path, drops exclusions below it, and runs install. `just disable <path>`
  excludes the path and keeps its installed elements. Required paths cannot
  be disabled.
- `picker`: without a path, `enable` and `disable` open the full-screen
  stdlib Python `curses` tree picker (`scripts/install-tree.py pick`).
  Keys are arrows (move), Right/Left (expand/collapse), Space (toggle),
  Enter (save), and `q`/Ctrl-C (cancel). Rows show `[x]`/`[ ]`/`[~]`,
  `n of m` counts, `required` nodes (which cannot be toggled off), unmet
  conditions, and `requires <path>` dependencies. Saving writes normalized
  `DOTFILES_SELECTION` (and `enable` then runs install; `disable` does not).
  Cancelling exits `2` from `install-tree.py pick` with
  `[INFO] Selection cancelled`; `enable`/`disable` convert that to exit `0`
  without writing `.env` or running install. Without a TTY, `pick` fails
  with exit `1` and `[ERROR]` (`PickerUnavailable`). `enable` of a path
  that is already selected prints one `[INFO]` line and still runs install.
- `validation` rejects an unknown path, a path both selected and excluded,
  an excluded required node, or an invalid old setting before any change:
  before install steps, the sync fetch, status planning and env writes.
- `facts`: `screen` means an installed graphical session
  (`/usr/share/xsessions` or `/usr/share/wayland-sessions`), ignoring SSH
  session env vars; macOS always has one. `sudo` uses `HAS_SUDO` or
  `sudo -n true` (macOS Homebrew tools such as `gnupg` do not require
  sudo). Tests replace them with `DOTFILES_SCREEN=yes|no`,
  `HAS_SUDO=true|false` and `DOTFILES_PLATFORM=linux|darwin`. `install`,
  `sync`, `upgrade`, and `status` enforce `ConditionUnmet`: screen-only
  nodes skip with `needs a screen`, sudo-only nodes skip with `needs sudo`
  and the administrator command (`admin_command`) when missing while
  continuing with exit 0, and platform-only nodes skip with `macOS only`
  or `Linux only`. Linux omits the Ghostty config link; macOS keeps it.
  `HAS_SUDO` wins over the `CORE_TOOLS_HAS_SUDO` test seam.
- `dependencies`: a node whose `requires` path (its own or an ancestor's)
  is not active skips with `requires <path>` (`DependencyUnmet`). A path
  is active only in state `selected`: `path_active` in `groups.sh`, jq
  `active` (`ACTIVE_NODE_JQ`), and `ACTIVE_STATE` in `install-tree.py`.
  `install`, `sync`, `upgrade`, and `status` use only that predicate.
  One exception: a sudo-only tool with an `admin_command` stays in the
  tool plan in `condition_unmet`, so its row prints that command.
  Status reports a skipped element node that no other `SKIP` row names as
  `SKIP dependencies` (or `conditions`), for example
  `VS Code extensions (editors/vscode/extensions): requires apps/dev/vscode`.
- `harnesses`: `agents/harness/{claude-code,codex,pi}` gate the shared
  steps of `sync-agents.sh` (`AGENT_RUNTIME_TABLE`). Excluding a harness
  skips its MCP config, plugin steps, and skill and docs directories
  (`~/.claude/skills`, `~/.pi/agent/skills`); its `agents/config/*` node
  and its plugin marketplace skip with `requires agents/harness/<name>`.
  Without Codex, apply creates nothing under `$CODEX_HOME` and never calls
  the Codex CLI. `~/.agents/skills` belongs to `agents/skills` and stays.
  Codex, Cursor CLI and Grok Build read it directly; Cursor CLI and Grok
  Build have no other shared step. Status reports each skipped runtime in
  one row, such as `[SKIP] mcp: Codex MCP (agents/harness/codex): not
  selected`: `mcp` for every harness, `skills` for Claude and Pi, and
  `plugins` for Codex and Claude.
- `retired links`: `config/retired-links.tsv` lists links that an earlier
  setup created, such as the Linux Ghostty link and the old `~/.config/git`
  directory link. Applying managed links removes each one that still points
  into the checkout before deploying current symlinks. `status` reports it
  as `UPDATE` until then. A link that points elsewhere stays.
- `work/identity`: employer Git identity (`~/.config/git/config-work` rendered
  with `WORK_EMAIL` and `~/.config/git/includes`), employer SSH key
  (`~/.ssh/id_ed25519_work`), employer SSH host (`~/.ssh/config.d/work.conf`
  -> `config/ssh/work.conf`), and the `WORK_EMAIL` requirement apply only when
  `work/identity` is active. Personal Git (`git/config`) and SSH (`ssh/setup`)
  always install without `WORK_EMAIL`. `status` reports unselected
  `work/identity` as `SKIP work`, missing `WORK_EMAIL` as `FAIL work`, and
  missing/drifted employer Git or SSH state as `UPDATE work` (repaired by
  `sync`). `work/tools` stays an empty branch.
- `runtime`: the resolver needs Python 3.11 or newer, or `uv`. `install`
  installs `uv` first on a machine with neither. `scripts/groups.sh` and
  `scripts/host-tools.sh` resolve a native Python 3.11+ once and export
  `DOTFILES_PYTHON` for child processes; smoke tests also link it into
  `SMOKE_BASE_PATH` and reuse `smoke_git_fixture_init` /
  `smoke_git_fixture_clone` for isolated Git checkouts.
- `menu`: the `just` and `make` menu header shows the nine top-level
  groups with "n of m" below 80 columns.
- `install` selects each step, tool, and managed link by install tree
  path, installs Node via `dev/runtimes/node` even when `agents` is not
  selected, and skips unselected paths with `<path>` and `not selected`.
- `plan` reports skipped tools, managed links, `node` (`dev/runtimes/node`),
  and agent sync categories (`settings:codex`, `settings:claude`,
  `settings:pi`, `hooks`, `mcp`, `skills`, `plugins`) as `SKIP` with their
  install tree path and `not selected`. Status, sync, and upgrade share one
  `install-tree.py resolve` call across child planners and pass when only
  `SKIP` rows remain.
- `sync` and `upgrade` run required `core-tools` and `dev/runtimes/node`
  (`agent-tools`). They print plan `SKIP` rows in default output.
- `sync-agents.sh` selects each skill (`agents/skills/<author>/<skill>`),
  plugin (`agents/plugins/<marketplace>/<plugin>`), and MCP server
  (`agents/mcp/<server>`) by path for each active harness of Claude,
  Codex, and Pi. `install-tree.py agents` writes the selected copies of the
  inventories.
- Apply removes an installed element that the selection excludes.
  Status reports it as `UPDATE` with `not selected: <name>` until then.
- A new skill under a selected author branch installs on the next sync or
  upgrade. `DOTFILES_SELECTION` stays unchanged.
- Skipped branches and elements print `<path>` and their reason.
- `apps`: `apps/*` elements generate `Brewfile` (`install-tree.py generate brewfile [--check]`)
  for macOS and map Linux-supported apps in `config/linux-apps.json`.
  `scripts/apps.sh` (`plan`, `install`, `update`) filters `Brewfile` to
  selected casks on macOS, installs via `apt-get` or `snap` on screened
  Linux with `sudo`, skips Linux apps without `sudo` using the
  administrator command (`admin_command`), and skips `darwin`-only apps
  (`ghostty`, `cmux`, `codexbar`, `rectangle`, `qmk-toolbox`) on Linux
  with `macOS only`.
- `tree`: `uv run --no-project --script scripts/install-tree.py json`
  prints the tree as JSON for jq. The same command with `check` compares
  the tree with the inventories. `--root <dir>` checks another checkout.
  It fails when an inventory entry has no tree node, or a tree node has no
  inventory entry. The `resolve --selection <value>` command prints the
  normalized selection, machine facts, and every node's typed state, reason,
  selected element count, total element count, and node metadata as one
  JSON payload. The `generate links [--check]` and `generate brewfile [--check]`
  commands render `config/managed-links.tsv` and `Brewfile` from the tree
  and fail with exit 1 on drift.
- `notice`: when managed links of an unselected install tree path remain,
  the plan adds `SKIP groups: <path>: installed but not selected; dotfiles do not update it. Run: just enable <path>`
  (`make enable path=<path>` under Make). Status and sync still pass.

## How to get to it (user POV)

- Run `just groups`, `just enable agents` or `just disable agents/mcp/exa`.
- Run `just` or `make` alone: the menu header shows the group status
  ([command menu](README.md)).
- Run `just install`, `just sync`, `just upgrade`, or `just status`.
- With Make, use `make groups`, `make enable path=agents`, or
  `make disable path=agents/mcp/exa`.

## Driving it with Bash smoke scripts

Preconditions: dependencies from SKILL.md; run from the checkout root.

- **Public commands.** Run `bash scripts/smoke-groups.sh`,
  `bash scripts/smoke-groups-cli.sh`, `bash scripts/smoke-groups-elements.sh`,
  and `bash scripts/smoke-groups-work-apps.sh`. In disposable
  HOME directories it drives `make install`, `make status`, `make sync`,
  and `make upgrade` with no setting, required nodes only, all groups,
  single-tool exclusions (`agents,-agents/tools/gnhf`), app exclusions
  (`apps,-apps/media`), per-category agent exclusions
  (`agents,-agents/config/pi-packages,-agents/skills,-agents/plugins,-agents/tools/herdr`),
  unknown paths (`gaming`, `agents/nonexistent`), and an excluded required
  node. Required nodes only must run `dev/runtimes/node`, skip unselected
  paths (`apps`, `agents/firstmate`, `agents`, optional tools, links,
  agent sync categories, and upgrade phases) with `<path>` and
  `not selected`, call `install-tree.py resolve` once per command, and pass.
  App selection (`test_excluding_apps_media_skips_spotify_on_macos_and_linux`
  and `test_linux_apps_install_via_apt_or_snap_and_skip_without_sudo`):
  with `apps,-apps/media`, `make sync` and `make upgrade` skip Spotify with
  `apps/media/spotify` and `not selected` on both macOS and screened Linux
  with sudo; screened Linux installs selected apps (such as `apps/dev/vscode`)
  via `apt-get` or `snap`, skips with the administrator command when
  `HAS_SUDO=false`, and skips `darwin`-only apps with `macOS only`.
  Excluding one tool (`-agents/tools/gnhf`) must print `agents/tools/gnhf`
  and `not selected` in `install`, `status`, `sync`, and `upgrade` without
  installing or updating `gnhf`, while keeping sibling tools. Excluding
  individual agent categories must skip only those categories and phases by
  install tree path. Non-interactive install without a setting writes
  `DOTFILES_SELECTION=` (required nodes only); sync without a setting writes
  the migrated selection. Each old setting (`core`, `core,agents`,
  `core,desktop`, all three) must migrate as listed, keep its install steps,
  and migrate only once. Invalid old settings must fail. Status without a
  setting in a HOME with all groups installed must print one `groups` path
  notice per installed unselected link path and pass.
  Harness exclusion
  (`test_excluding_codex_harness_skips_codex_config_skills_plugins_and_mcp`):
  with `agents,-agents/harness/codex`, real `sync-agents.sh` under
  `make sync` must pass without creating `~/.codex` or calling the Codex
  CLI, install every skill in `~/.agents/skills`, `~/.claude/skills` and
  `~/.pi/agent/skills`, and `make status` must report Codex settings, the
  `.codex/AGENTS.md` link and the OpenAI curated plugins with
  `requires agents/harness/codex`, and Codex MCP and plugins with the
  harness path. The element tests select the Claude Code, Codex and Pi
  harnesses. Dependency skips
  (`test_unselected_vscode_app_skips_vscode_extensions_with_requires`):
  with `editors/vscode` and a screen, status must report
  `SKIP dependencies: VS Code extensions (editors/vscode/extensions): requires apps/dev/vscode`,
  and no such row once `apps/dev/vscode` is selected.
  It also drives `make groups`, `make enable` and `make disable` on a
  fixture env file: branch selection, exclusion, the most specific path,
  conditions and dependencies, in-place writes, tree order, duplicate
  lines, and invalid commands that leave the file unchanged, also with an
  old setting waiting for migration.
  A Python pseudo-terminal drives the full-screen curses picker for
  `enable` and `disable` without a path: expanding branches, toggling a
  child, keeping a required node selected on toggle, showing `[~]`,
  `n of m`, unmet conditions, and `requires <path>`, and saving normalized
  `DOTFILES_SELECTION` (`test_picker_pty_toggle_expand_partial_required_and_save`);
  cancelling with `q` or Ctrl-C exits 0 with `.env` byte-identical and no
  install (`test_picker_cancel_leaves_env_unchanged_and_exits_zero`); and
  running without a TTY fails with `[ERROR]` (`test_picker_without_tty_fails_with_picker_unavailable`).
  First-install selection (`test_env_example_omits_dotfiles_selection`,
  `test_first_install_distinguishes_missing_key_from_empty_selection`,
  `test_first_install_cancel_aborts_without_writing_env_and_non_tty_selects_required`):
  `.env.example` omits `DOTFILES_SELECTION=`; public `just install` without
  `DOTFILES_SELECTION` opens the picker on a pseudo-terminal and writes the
  saved selection before installing, whereas present empty
  `DOTFILES_SELECTION=` skips the picker and installs required nodes only;
  pressing `q` on first install exits `1` without writing `.env` or touching
  `HOME`, and non-TTY first install writes `DOTFILES_SELECTION=` and installs
  required nodes only.
  Invalid settings (`agents/nonexistent`, `gaming`, excluded required nodes)
  must exit 1 with stderr naming the invalid path and leave HOME (including
  operation logs), the checkout, the env file and the call log unchanged.
  Employer identity (`test_work_identity_selected_sets_employer_git_and_ssh`,
  `test_work_identity_excluded_allows_missing_work_email`,
  `test_work_identity_selected_without_work_email_fails_clearly`): with
  `work/identity` selected and `WORK_EMAIL` set, public install configures
  `git config user.email` in `~/apps/digica/` to `WORK_EMAIL`, creates
  `id_ed25519_work` and `config.d/work.conf`, passes `status`, repairs drift
  on `sync`, and migrates a retired `~/.config/git` symlink; with
  `DOTFILES_SELECTION=""` and `WORK_EMAIL` unset, install exits 0 with no
  employer key, host, or Git work include and `status` reports `SKIP work`;
  with `work/identity` selected and `WORK_EMAIL` unset, install and `status`
  fail clearly naming `WORK_EMAIL` and `work/identity` before modifying HOME.
  It also checks `DOTFILES_PYTHON` / `paths_load` memoization (one
  `install-tree.py` call across repeated `path_active`/`path_state`/
  `path_reason` lookups, automatic invalidation on `.env` or fact changes)
  and `smoke_git_fixture_clone` isolation.
  The real planners run; external installers and core tools are simulated.
- **Menu.** Run `bash scripts/smoke-menu.sh`. It checks the nine
  top-level rows, "n of m" alignment, the 80-column limit, colors, an
  invalid selection, and Make parity with `just --list`.
- **Tool groups.** Run `bash scripts/smoke-tool-plan.sh`. It rejects a tool
  without a group, skips a single excluded core tool (`dev,-dev/lint/shellcheck`)
  and unselected optional core tools by install tree path, installs
  required `dev/runtimes/pnpm` completions on required-only machines, and
  requires `gh` in core.
- **Install tree.** Run `bash scripts/smoke-install-tree.sh`. It converts
  the real tree to JSON and checks the pstack skill paths. Then it runs
  `check`, `generate links --check`, and `generate brewfile --check` on
  this checkout, which must pass (with empty stdout on `--check` match). It
  runs `resolve` with a branch exclusion and checks every node, typed
  states, reasons, facts, and branch counts. Unknown paths and excluded
  required nodes must fail with `[ERROR]`.
  It also checks `pick --selection` and `pick --first-install` without a TTY
  (must exit 1 with `[ERROR]`), invalid-tree `pick --first-install` (exit 1),
  `PickerState` unit assertions, and PTY save (exit 0) and cancel (`q`/Ctrl-C
  -> exit 2 with `[INFO] Selection cancelled`) for both modes.
  Next, it runs `check` on fixture copies with one fault each, plus
  `generate links --check` and `generate brewfile --check`
  (`test_generate_brewfile_check_fails_on_drift`) drift fixtures where one
  declared link or cask is missing (must exit 1 and report drift) and
  regenerates them back to green.
  Faults cover tools, links, applications, files, skills, plugins and MCP.
  Each fault is an entry without a node or a node without an entry.
  Other faults are a missing dependency
  (`test_missing_dependency_path_in_tree_fails_check`), an unknown key or
  condition, and a child before its parent. Each fixture must exit 1 and
  name its fault, such as the missing `requires` path.
  Last, `make groups` on a fixture with a new element below a selected
  branch must show the element selected.
- **Proof.** Capture stdout/stderr and exit codes; each script must exit zero.

## Gotchas

- `just disable` does not remove installed elements or links.
- No step installs `config/Code/extensions.txt`; status only reports the
  `editors/vscode/extensions` dependency skip.
- `export` and `pull-*` read every runtime, also one whose harness the
  selection excludes.
- Apply does not remove a Codex remote plugin that the selection excludes.
  The Codex account owns it; remove it in Codex.
- An unselected category (`agents/skills`, `agents/plugins`, `agents/mcp`)
  keeps its installed elements, like `just disable`.
- The fixtures do not prove real downloads on a Raspberry Pi. Run
  `just sync` and `just status` on the machine and record the result.
- Smoke scripts that call real planners must set `DOTFILES_ENV_FILE` to a
  fixture path; otherwise the machine's own selection changes their results.
