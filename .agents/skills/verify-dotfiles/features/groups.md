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
  `DOTFILES_SELECTION=` installs the default selection.
- `first-install`: when `install` runs without a `DOTFILES_SELECTION` key,
  on an interactive terminal it runs
  `scripts/install-tree.py pick --first-install` (exit `0` writes the
  normalized selection and installs; cancel or a picker error stops install
  with exit `1` without saving a selection).
  Non-interactively, it writes `DOTFILES_SELECTION=` and installs the defaults.
  An existing empty selection skips the picker and installs the defaults.
- `rules`: `scripts/install-tree.py` resolves the selection (SELECTION
  RULES in its source). A selected branch selects its descendants, also
  elements added later. An exclusion removes a descendant. The most
  specific path wins. Required nodes are always selected, cannot be
  excluded, and are never stored. A branch whose elements are all required
  counts as required. Only `DOTFILES_SELECTION` governs every command.
  If `.env` has `DOTFILES_GROUPS` without it, `status`, `sync` and
  `upgrade` fail and name `just configure` as the fix.
- `commands`: `just groups` shows the tree: marks ✓ ○ ~ !, "n of m" per
  branch, and a reason for skipped nodes (`needs a screen`, `needs sudo`,
  `macOS only`, `Linux only`, `requires <path>`). It expands a branch only
  when its descendants differ in status. `just enable <path>` installs new
  paths and dependencies before saving. On failure check that the original
  selection remains intact. `just disable <path>`
  excludes the path and keeps its installed elements. Required paths cannot
  be disabled.
- `configure`: point `DOTFILES_ENV_FILE` at an existing temporary file.
  Run `just configure` or `make configure`. If the selection matches the
  stored value, Enter prints `Selection unchanged.` without prompting.
  For a new or changed selection, Enter opens review. Save with `y`, `Y`,
  `yes` or `YES`. Check that cancelling preserves the file and saving never
  runs install.
- `picker`: without a path, `enable` and `disable` open the full-screen
  stdlib Python `curses` tree picker (`scripts/install-tree.py pick`).
  Keys are arrows (move), Right/Left (expand/collapse), Space (add in `enable`, remove in `disable`),
  Enter (save), and Esc/`q`/`Q`/Ctrl-C (cancel). Rows show `[x]`/`[ ]`/`[~]`,
  `n of m` counts, `required` nodes (which cannot be toggled off), unmet
  conditions, and `requires <path>` dependencies. Saving writes normalized
  `DOTFILES_SELECTION` after any installation succeeds.
  Cancelling exits `2` from `install-tree.py pick` with
  `[INFO] Selection cancelled`; `enable`/`disable` convert that to exit `0`
  without writing `.env` or running install. Without a TTY, `pick` fails
  with exit `1` and `[ERROR]` (`PickerUnavailable`). `enable` of a path
  that is already selected prints one `[INFO]` line without running install.
- `validation` rejects an unknown path, a path both selected and excluded,
  or an excluded required node before any change: before install steps, the
  sync fetch, status planning and env writes.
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
- `harnesses`: `agents/harness/{claude-code,codex,pi,antigravity,cursor-cli,grok-build,kimi-code}` gate the shared
  steps of `sync-agents.sh` (`AGENT_RUNTIME_TABLE`). Excluding a harness
  skips its MCP config, plugin steps, and skill and docs directories
  (`~/.claude/skills`, `~/.pi/agent/skills`, `~/.gemini/config/skills`, `~/.cursor/skills`); its `agents/config/*` node
  and its plugin marketplace skip with `requires agents/harness/<name>`.
  Without Codex, apply creates nothing under `$CODEX_HOME` and never calls
  the Codex CLI. `~/.agents/skills` belongs to `agents/skills` and stays.
  Codex, Grok Build and Kimi Code read it directly. Status reports each skipped runtime in
  one row, such as `[SKIP] mcp: Codex MCP (agents/harness/codex): not
  selected`: `mcp` for every harness, `skills` for Claude, Pi, Antigravity and Cursor, and
  `plugins` for Codex, Claude, Antigravity and Cursor. When a harness without a marketplace
  (`antigravity`, `cursor-cli` or `kimi-code`) and `agents/plugins/p-severin-skills/plain-talk`
  are active, `sync-agents.sh` also maintains the shared upstream cache at
  `~/.agents/plugins/plain-talk` (`plain-talk-sync` / `plain-talk-check`)
  and skips it without network access when none of those harnesses is active.
  For Antigravity, `sync-agents.sh` links `~/.gemini/GEMINI.md`, links
  `~/.gemini/config/skills` directly to `~/.agents/skills`, removes obsolete
  `~/.gemini/skills` when it has no unmanaged skills, syncs `~/.gemini/config/mcp_config.json`,
  and links `plain-talk` into `~/.gemini/config/plugins/` and every detected
  T3 Code profile (`~/.t3/userdata/providers/antigravity/*/config/plugins/plain-talk`).
  For Cursor CLI, `sync-agents.sh` renders `.agents/AGENTS.md` to
  `~/.cursor/rules/global-preferences.mdc` (`agents/config/cursor`), links
  `~/.cursor/rules/plain-talk.mdc` to the shared cache, links
  `~/.cursor/skills` to `~/.agents/skills` unless it holds a skill missing
  there, and syncs `~/.cursor/mcp.json`. `./sync-agents.sh cursor-check`
  checks the rules and skills.
  For Kimi Code, `sync-agents.sh` renders `.agents/AGENTS.md` plus the cached
  `plain-talk` rules to `$KIMI_CODE_HOME/AGENTS.md` (`agents/config/kimi`,
  default `~/.kimi-code`) and syncs `mcp.json` there. It keeps local servers
  and status does not offer them for export. `./sync-agents.sh kimi-check`
  checks the instructions.
- Git links default to selected. See [Git links per machine](../../../../README.md#git-links-per-machine)
  for per-file exclusions and `DOTFILES_GIT_VARIANT`.
- `work/identity`: employer Git identity (`~/.config/git/config-work` rendered
  with `WORK_EMAIL` and `~/.config/git/includes`), employer SSH key
  (`~/.ssh/id_ed25519_work`), employer SSH host (`~/.ssh/config.d/work.conf`
  -> `config/ssh/work.conf`), and the `WORK_EMAIL` requirement apply only when
  `work/identity` is active. Personal Git and SSH do not require `WORK_EMAIL`.
  `status` reports unselected `work/identity` as `SKIP work`,
  missing `WORK_EMAIL` as `FAIL work`, and
  missing/drifted employer Git or SSH state as `UPDATE work` (repaired by
  `sync`). `work/tools` stays an empty branch.
  With `WORK_GITHUB_USER`, it also writes `~/.config/gh-work/hosts.yml` and
  `~/.config/mise/conf.d/30-work-gh.toml`, which puts `bin/work` first on
  `PATH`. In one new shell, check `gh api user -q .login` after `cd` to
  `~/apps/digica` and to `~/apps/personal`.
- `runtime`: the resolver needs Python 3.11 or newer, or `uv`. `install`
  installs `uv` first on a machine with neither. `scripts/groups.sh` and
  `scripts/host-tools.sh` resolve a native Python 3.11+ once and export
  `DOTFILES_PYTHON` for child processes.
- `menu`: use `python3 scripts/check-menu.py` for writes. Enter runs the
  action without a menu prompt, so test against the temporary home.
  Check that piped output lists direct commands.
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
- For `agents/mcp/jev`, run `bash scripts/check-install-tree.sh`. Its temporary
  home checks Claude, Codex, Grok and Kimi, skips Pi's native classifier,
  and checks that Claude has no blanket Jev grant. The SDK tests use a mock
  transport. Do not send live requests to verify sync.
- After disabling Exa, apply another MCP change. Check that Codex, Claude
  and Pi keep Exa and status reports no drift for it. Repeat with a skill
  when replacing the shared directory. Only explicit removal should delete it.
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
  commands render `config/managed-links.json` and `Brewfile` from the tree
  and fail with exit 1 on drift.
- `notice`: when managed links of an unselected install tree path remain,
  the plan adds `SKIP groups: <path>: installed but not selected; dotfiles do not update it. Run: just enable <path>`
  (`make enable path=<path>` under Make). Status and sync still pass.

## How to get to it (user POV)

- Run `just groups`, `just enable agents` or `just disable agents/mcp/exa`.
- Run `just` or `make` alone. Type a component name to preview the effect,
  then press Esc to clear the search ([command menu](README.md)).
- Run `just install`, `just sync`, `just upgrade`, or `just status`.
- With Make, use `make groups`, `make enable path=agents`, or
  `make disable path=agents/mcp/exa`.

## Verification

- Run `bash scripts/check-install-tree.sh` for inventory, generated artifacts,
  and Git link migration, selection and variants in a temporary home.
- Run `prek run picker-boundary-check --all-files`.
- Run `just groups` to confirm live tree status renders below 80 columns.

## Gotchas

- `just disable` does not remove installed elements or links.
- No step installs `config/Code/extensions.txt`; status only reports the
  `editors/vscode/extensions` dependency skip.
- `export` and `pull-*` read every runtime, also one whose harness the
  selection excludes.
- Codex account plugins are never in the manifest, the status or an export.
  OpenAI changes them; manage them in Codex with `/plugins`.
- An unselected category (`agents/skills`, `agents/plugins`, `agents/mcp`)
  keeps its installed elements, like `just disable`.
- Run `just sync` and `just status` on the target machine to verify live
  downloads and selection behavior.
