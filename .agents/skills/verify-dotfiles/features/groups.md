# Install groups

`config/install-tree.toml` declares the install tree. A machine selects
paths in it: `DOTFILES_SELECTION` in the local env file. Install and sync
still install by the old groups `core`, `agents` and `desktop`; the
resolver answers which old groups the selection selects. The plan reports
other elements as `SKIP ... skipped: group <name> is not selected`.

## Sub-features

- `setting` reads `DOTFILES_SELECTION` only from the local env file
  (`DOTFILES_ENV_FILE`, default `.env`): comma-separated paths, and
  `-<path>` for an exclusion. The template stores an empty value: required
  nodes only.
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
  `groups` and `machine` translate it without writing.
- `commands`: `just groups` shows the tree: marks ✓ ○ ~ !, "n of m" per
  branch, and a reason for skipped nodes (`needs a screen`, `needs sudo`,
  `macOS only`, `Linux only`, `requires <path>`). It expands a branch only
  when its descendants differ in status. `just enable <path>` writes the
  path, drops exclusions below it, and runs install. `just disable <path>`
  excludes the path and keeps its installed elements. Required paths cannot
  be disabled.
- `choice`: without a path, `enable` offers top-level groups that are not
  fully selected, and `disable` offers top-level groups with a selected
  optional element, as a numbered list on a terminal. An empty answer, or
  nothing to choose, prints one `[INFO]` line, changes nothing and exits 0;
  `enable` then skips install. A wrong number, or no terminal, fails and
  changes nothing. `enable` of a path that is already selected prints one
  `[INFO]` line and still runs install.
- `validation` rejects an unknown path, a path both selected and excluded,
  an excluded required node, or an invalid old setting before any change:
  before install steps, the sync fetch, machine planning and env writes.
- `facts`: `screen` means an installed graphical session
  (`/usr/share/xsessions` or `/usr/share/wayland-sessions`); macOS always
  has one. `sudo` uses `HAS_SUDO` or `sudo -n true`. Tests replace them
  with `DOTFILES_SCREEN=yes|no`, `HAS_SUDO=true|false` and
  `DOTFILES_PLATFORM=linux|darwin`. Facts change only the status display
  so far.
- `runtime`: the resolver needs Python 3.11 or newer, or `uv`. `install`
  installs `uv` first on a machine with neither. Smoke tests link a host
  Python 3.11 or newer into `SMOKE_BASE_PATH`.
- `menu`: the `just` and `make` menu header shows the nine top-level
  groups with "n of m" below 80 columns.
- `install` skips install steps of unselected old groups and names the
  group in the step summary.
- `plan` reports skipped tools, links, settings, MCP, skills, plugins, hooks
  and Node as `SKIP` with the group name. Sync and machine pass when only
  `SKIP` rows remain.
- `sync` skips refresh phases of unselected groups; core tools still update.
- `tree`: `uv run --no-project --script scripts/install-tree.py json`
  prints the tree as JSON for jq. The same command with `check` compares
  the tree with the inventories. `--root <dir>` checks another checkout.
  It fails when an inventory entry has no tree node, or a tree node has no
  inventory entry. The `resolve --selection <value>` command prints the
  normalized selection, machine facts, and every node's typed state, reason,
  selected element count, and total element count as one JSON payload.
- `notice`: when managed links of an unselected old group remain, the plan
  adds `SKIP groups: Group <name> is installed but not selected; ...` with
  the commands that select its paths, for example
  `Run: just enable editors/vscode; just enable apps`
  (`make enable path=<path>` under Make). Sync and machine still pass.

## How to get to it (user POV)

- Run `just groups`, `just enable agents` or `just disable agents/mcp/exa`.
- Run `just` or `make` alone: the menu header shows the group status
  ([command menu](README.md)).
- Run `just install`, `just sync` or `just machine`.
- With Make, use `make groups`, `make enable path=agents`, or
  `make disable path=agents/mcp/exa`.

## Driving it with Bash smoke scripts

Preconditions: dependencies from SKILL.md; run from the checkout root.

- **Public commands.** Run `bash scripts/smoke-groups.sh`. In disposable
  HOME directories it drives `make install`, `make machine` and `make sync`
  with no setting, required nodes only, all groups, an unknown path and an
  excluded required node. No setting and required nodes only must skip
  agent and desktop steps, links and phases, and pass. Install and sync
  without a setting must write the migrated selection. Each old setting
  (`core`, `core,agents`, `core,desktop`, all three) must migrate as
  listed, keep its install steps, and migrate only once. Invalid old
  settings must fail. Doctor without a setting in a HOME with all groups
  installed must print one `groups` notice per group and pass.
  It also drives `make groups`, `make enable` and `make disable` on a
  fixture env file: branch selection, exclusion, the most specific path,
  conditions and dependencies, in-place writes, tree order, duplicate
  lines, and invalid commands that leave the file unchanged, also with an
  old setting waiting for migration.
  A Python pseudo-terminal answers the group choice of `make enable` and
  `make disable`: a cancel and nothing to choose must pass without a make
  error; a wrong number and no terminal must fail.
  Invalid settings must leave HOME, the checkout, the env file and the call
  log unchanged.
  The real planners run; external installers and core tools are simulated.
- **Menu.** Run `bash scripts/smoke-menu.sh`. It checks the nine
  top-level rows, "n of m" alignment, the 80-column limit, colors, an
  invalid selection, and Make parity with `just --list`.
- **Tool groups.** Run `bash scripts/smoke-tool-plan.sh`. It rejects a tool
  without a group, skips a desktop-group core tool on a required-only
  machine, and requires `gh` in core.
- **Install tree.** Run `bash scripts/smoke-install-tree.sh`. It converts
  the real tree to JSON and checks the pstack skill paths. Then it runs
  `check` on this checkout, which must pass. It runs `resolve` with a branch
  exclusion and checks every node, typed states, reasons, facts, and branch
  counts. Unknown paths and excluded required nodes must fail with `[ERROR]`.
  Next, it runs `check` on fixture copies with one fault each.
  Faults cover tools, links, applications, files, skills, plugins and MCP.
  Each fault is an entry without a node or a node without an entry.
  Other faults are a missing dependency, an unknown key or condition, and
  a child before its parent. Each fixture must fail with its error.
  Last, `make groups` on a fixture with a new element below a selected
  branch must show the element selected.
- **Proof.** Capture stdout/stderr and exit codes; each script must exit zero.

## Gotchas

- `just disable` does not remove installed elements or links.
- Until each install step reads its own node, an excluded element of a
  selected old group still installs, and enabling one element of `agents`
  installs the whole `agents` group.
- The fixtures do not prove real downloads on a Raspberry Pi. Run
  `just sync` and `just machine` on the machine and record the result.
- Smoke scripts that call real planners must set `DOTFILES_ENV_FILE` to a
  fixture path; otherwise the machine's own selection changes their results.
