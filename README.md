# dotfiles

Personal macOS and Linux machine setup for shell, Git, SSH, developer tools,
and AI agent harnesses. Use this guide to bootstrap a machine, manage install
groups, run daily syncs, and configure optional integrations.

## Prerequisites

- **Base tools**: Bash, `curl`, Git, CA certificates, `tar`, `unzip`, and
  `rsync`.
- **Linux without sudo**: C compiler, `make`, XZ, and ncurses headers to build
  Zsh from source.
- **Bootstrapped automatically**: `jq` and `uv`. Resolving the install tree
  needs Python 3.11+ or `uv`; `install` installs `uv` first when both are
  missing.
- **GitHub authentication**: set `GITHUB_TOKEN`, set `GH_TOKEN`, or log in
  with `gh`. Anonymous requests share a 60/hour limit that one skill sync
  exhausts.

## Install

Run the installer from the repository checkout to bootstrap tools, links, SSH,
and agent configs. On a new machine, `install` creates `.env` from
`.env.example`, requires `EMAIL`, and requires `WORK_EMAIL` only when
`work/identity` is selected. If `DOTFILES_SELECTION` is absent from `.env`,
`install` opens the full-screen tree picker on a terminal (or writes
`DOTFILES_SELECTION=` non-interactively to install the defaults).

```bash
# just
just install  # bootstrap tools, links, SSH, and agent config

# GNU Make (without just)
make install

# Direct script (without just or make)
./install.sh
```

### Install groups

`config/install-tree.toml` defines groups, subgroups, and elements as
slash-separated paths such as `agents/mcp/exa`. Each machine stores its
selection in `.env` as `DOTFILES_SELECTION` (for example,
`DOTFILES_SELECTION=dev,agents,-agents/mcp/exa`):

- A selected branch selects all descendants, including elements added later.
- `-<path>` excludes a descendant of a selected branch.
- The most specific path wins.
- A node that `requires` another path skips with `requires <path>` until
  that path is selected and usable. Excluding a harness, such as
  `-agents/harness/codex`, skips its config, MCP, plugins, and skill
  directory; `~/.agents/skills` stays while `agents/skills` is selected.
- Required nodes (shell, Git tools, SSH, CLI tools, nvim, language runtimes) stay
  selected, cannot be excluded, and are not stored.
- An unknown path or excluded required node stops `install`, `sync`, `status`,
  `enable`, and `disable` before any change.

Inspect or update your machine's selection with these commands:

```bash
# just
just groups                  # show install tree status of this machine
just groups agents           # show every path under agents
just configure               # review and save a selection without installing
just enable agents           # install the new paths and their dependencies
just disable agents/mcp/exa  # exclude a path; keep installed elements
just enable                  # open the interactive full-screen tree picker

# GNU Make (without just)
make groups
make groups path=agents
make configure
make enable path=agents
make disable path=agents/mcp/exa
```

After setup, use `configure` to change several paths. Toggle paths with Space,
press Enter to review, then type `y` to save. Esc cancels in the picker.
Run `status` to check the selection, then `install` to apply it.

Without a path, `enable` and `disable` open the full-screen terminal tree
picker. Use arrows to move, expand or collapse. Space adds paths in `enable`
and removes them from the selection in `disable`. Enter applies the change.
Press `q` or Ctrl-C to cancel. Without a terminal, pass a path.

`enable` installs only newly selected paths and their dependencies. If the
path is already selected, nothing runs. If installation fails, the selection
stays unchanged, but completed installation steps are not undone.
`disable` stops managing paths without removing installed files.

`groups` shows top-level groups and expands branches whose elements differ in
status. Marks: `✓` selected, `○` not selected, `~` partly selected, `!`
selected but skipped (with a reason such as `needs a screen`, `needs sudo`,
`macOS only`, `Linux only`, or `requires apps/dev/vscode`). Branches show
`n of m` selected elements. Colors appear only on a terminal; set `NO_COLOR` or
`JUST_COLOR=never` to disable them.

### Git links per machine

Each machine starts with three links in `~/.config/git/`. Use these paths
in the picker or in `DOTFILES_SELECTION`:

| Install path | File |
| --- | --- |
| `git/config/main` | `config` |
| `git/config/personal` | `config-personal` |
| `git/config/ignore` | `ignore` |

For example, append `-git/config/personal` to skip the personal identity.
Use `-git/config,git/config/ignore` to manage only the ignore file.
Disabling a link leaves it in place. Git still reads it until you remove it.

To use a different file on one machine, put it in the checkout, for example
`config/git/variants/laptop/ignore`. Set `DOTFILES_GIT_VARIANT=laptop` in
that machine's `.env`. Missing files use the shared versions in `config/git/`.
Use regular files, not symlinks. Run `just status` to check the plan.
If you replace `config`, keep its include rules for the identities you use.

Install and sync migrate the old directory link into `~/.dotfiles-backup/`.
The new directory keeps `config-work` and `includes` local to the machine.

### Optional highlights

- **`work/identity`**: opt-in employer Git identity (`~/.config/git/config-work`
  and `includes`) and work SSH key/host (`~/.ssh/id_ed25519_work`,
  `~/.ssh/config.d/work.conf`); requires `WORK_EMAIL`.
  Set `WORK_GITHUB_USER` to make `gh` use that account in shells and agents
  started in `~/apps/digica`. Other directories keep your default account.
  An agent keeps the account of the directory it started in.
- **`apps`**: opt-in graphical applications installed from the generated
  `Brewfile` on macOS and via `apt-get` or `snap` (`config/linux-apps.json`) on
  screened Linux machines with `sudo`.

## Usage

Run `just` or `make` to open the menu. Both run the same scripts. Make works
without `just` or sudo.

- **Sync**: check this machine against the local repo, save local changes
  to the repo or apply repo changes to this machine.
- **Setup**: choose components, upgrade installed versions or repair the machine.
- **Repository**: run checks, rebuild the architecture map or review Git changes.

Use ↑/↓ to preview a task and ←/→ to change its scope where shown. Type a
component name on the first screen to search. Press `?` for the direct command.
**Choose components** lists groups; Enter opens one and Esc goes back. Groups
hide required components, which only search shows.

Enter runs the highlighted action. The menu adds no confirmation. Commands
keep their own prompts, including the export diff review. The menu refreshes
after each operation. Use Ctrl-R after changing files outside the menu.
Esc clears the search, goes back or exits. Full command output stays in the
terminal when you exit.

The preview is offline. Sync and upgrade pull the repo and check again
before applying changes. After an export, commit or stash your changes
before syncing. The menu never does this for you.

Run `just help` or `make help` to list commands and options. For help with
one command, use `just install --help` or `make install ARGS=--help`.

Run one command at a time. With Make, put options in `ARGS`. For `groups`,
`enable` and `disable`, use either `path` or `ARGS`, not both.

```sh
just install --sudo        # make install ARGS=--sudo
just test --timings        # make test ARGS=--timings
just architecture --check  # make architecture ARGS=--check
```

`--sudo` skips sudo detection. `--timings` shows how long each check took.
`--check` reports stale architecture files without rewriting them.

```bash
# just
just status         # inspect local state offline without writes
just sync           # pull repo and converge local state (repo -> machine)
just upgrade        # pull repo and upgrade tools, skills, and plugins
just install        # prepare or repair a machine
just export           # pick across all categories (machine -> repo)
just export settings  # pick top-level settings by runtime
just export mcp       # pick new portable servers
just export skills    # pick global skill changes to save in the lock
just export plugins   # pick plugin and marketplace changes
just export tools     # pick recognized global npm commands

# GNU Make (without just)
make status
make sync
make upgrade
make install
make export
make export-skills  # likewise export-settings, export-mcp, export-plugins, export-tools
```

### Sync direction

```mermaid
flowchart LR
  Repo["dotfiles repo"] -->|"just sync"| Machine["Local machine"]
  Machine -->|"just export"| Repo
  Upstream["Upstream releases"] -->|"just upgrade"| Machine
```

Give `status`, `sync` or `upgrade` one scope to limit checks and changes:
`settings` (including Pi packages and hooks), `mcp`, `skills`, `plugins`,
`tools` (including Node) or `apps`. Without a scope they cover the whole
selection. Scoped sync and upgrade still pull the whole checkout.

```sh
just status mcp --verbose    # make status ARGS='mcp --verbose'
just sync tools              # make sync ARGS=tools
just upgrade skills          # make upgrade ARGS=skills
```

Repository state is authoritative for `sync` and `upgrade`. Portable machine
additions enter the repository only through `export`.

- **`just status`**: compares this machine with the local checkout, not GitHub.
  It writes nothing. It shows problems and one next step. If local additions
  and repo updates coexist, review the additions first. Use
  `just status --verbose` or `make status ARGS=--verbose` for all checks and
  skip reasons. Status warns when Codex's model or reasoning
  choice differs; `sync` replaces it only when it updates Codex settings or MCP.
- **`just sync`**: requires a clean checkout. It fetches upstream,
  fast-forwards, applies settings, managed links, MCP, and the Herdr hook, and
  installs missing tools, skills, and plugins without upgrading installed
  versions. On a branch that lacks commits from `master`, `sync` and `upgrade`
  list them and stop before changing this machine. Merge `master`, or set
  `DOTFILES_ALLOW_STALE=1` to apply the branch as it is.
- **`just upgrade`**: applies the repo configuration and updates tools,
  Node LTS, Pi packages, skills, plugins and apps. Only `upgrade` removes
  older unused tool versions, after checking the active version starts.
- **Sync results**: pass `--verbose` to `sync` or `upgrade` to show unchanged
  `PASS` rows. Final results are `PASS`, `EXPORT`,
  or `FAIL`. `SKIP` rows keep the result at `PASS` and explain why no action
  ran. Neither `sync` nor `upgrade` exports, commits, or pushes.
- **`just export`**: requires a clean checkout and builds a plan for
  allowlisted settings, normalized MCP, skills, plugin membership, and
  unambiguous global npm CLIs. In a terminal, a menu lists each change with
  what differs. Move with the arrows and press a key to decide:
  `S` saves it to the repo, `U` restores the repo version on this machine and
  `X` skips it. On a group name the key applies to the whole group, and `A`
  saves everything. Press `Enter` to review the diff,
  then `y` to publish. Export commits the change on an `export/` branch,
  opens a pull request, waits until GitHub merges it after the checks, and
  returns to `master`. `Ctrl+C` during the wait is safe: GitHub still merges,
  and the next `export` or `sync` returns to `master`. If the checks fail, you
  get the link and stay on the export branch. If the commit fails or you stop
  it, export restores the repo files. Your changes stay on this machine, so
  you can fix the reason and export again. Off the default branch, with
  unpushed commits or without GitHub access, export only saves the files and
  says why. Press `Esc` in the menu to cancel. Without a terminal,
  the full export asks for confirmation without a menu and only saves files.
  After confirmation, it validates changed skills against upstream before
  writing and rolls back on failure. Only undo edits this machine, and it
  first copies the old files to `~/.dotfiles-backup/export-undo.*`.
  Credentials, env values, HTTP headers, OAuth state, unsupported transports,
  and local paths stay local.
- **`just export <category>`**: opens the same menu for one category.
  Skipped entries stay different. For a new marketplace,
  save its entry along with its plugins. MCP export keeps existing server
  definitions. Use `just export skills` for intentional removals (such as
  `npx skills remove -g`) and source changes.

If rollback fails, export lists the affected files and keeps the backups
in a temporary directory. Recover the files from the printed paths before
the system clears temporary files.

Both export modes compare local skills with the last successful sync.
They preserve pending repository changes. A missing skill is a removal
only if this machine previously applied the same entry. Without a recorded
sync, export preserves missing entries.

<details>
<summary>Dual-remote Git synchronization</summary>

This checkout tracks `origin` (`p-severin/dotfiles`) and `work`
(`patrykseweryn-digica/dotfiles`). Installation configures merge pulls in this
repo while other repos keep global rebase.

Inspect `git remote -v` on a fresh clone and add any missing remote:

```bash
git remote add origin git@github-personal:p-severin/dotfiles.git
git remote add work git@github-work:patrykseweryn-digica/dotfiles.git
```

Combine both published histories from a clean working tree and verify all
three SHAs match:

```bash
git switch master
git fetch origin
git fetch work
git merge origin/master
git merge work/master
git push origin HEAD:master
git push work HEAD:master
git rev-parse HEAD
git ls-remote origin refs/heads/master
git ls-remote work refs/heads/master
```

Resolve and commit merge conflicts before pushing. If a remote advances
between pushes, fetch it, merge its `master`, and push `HEAD` to both remotes
again.

</details>

## Configuration

### Tool versions and shell

- **Inventory**: `.agents/tool-versions.json` owns core, system, and developer
  CLIs, while `config/install-tree.toml` assigns each tool to its
  [install tree path](#install-groups). Core pins use `versionPolicy: "pinned"`,
  and system-only tools declare `requires: "sudo"`.
- **Node and mise**: `config/mise/config.toml` tracks Node LTS, and
  `config/mise/conf.d/00-settings.toml` sets `minimum_release_age = "0s"` so
  `mise upgrade` installs same-day releases.
- **Core tools and completions**: `mise` manages portable core tools in
  `~/.config/mise/conf.d/10-core-tools.toml`, including `pypi:pipx`. Core
  entries can declare `zshCompletion` written to `~/.zfunc/_<command>`.
  Carapace handles supported completers (with bash bridge fallback), and
  `fzf-tab` groups headers (`<` and `>` switch groups).
- **Shell PATH**: `.zshrc` activates `mise` for interactive shells. Login
  shells (`zsh -lc`) get tool paths from a managed `mise env` block at the end
  of `~/.zprofile` (after Homebrew, without shims).
- **Python `uv` tools**: `rust-just`, `yt-dlp`, `cmakelang`, and `pylint`
  install via `uv` into `~/.local/bin` (`rust-just` provides `just`; `pylint`
  is not a default check). `upgrade` runs `uv self update` when the official
  installer owns `uv`.
- **npm CLIs and extensions**: npm CLIs install as independent `mise` npm
  tools (including `fallow` with all three executables) so Node upgrades do
  not hide them. `gh-dash` installs as a pinned `gh` extension.

Native and platform CLIs follow their official installers:

| Tool | Installer / channel | Notes |
| --- | --- | --- |
| Claude Code | Anthropic native / `claude install latest` | Platform native |
| Codex | Brew cask (macOS) / `chatgpt.com/codex/install.sh` (Linux) | `~/.local/bin/codex` on Linux |
| Cursor CLI | Official native installer | Command is `~/.local/bin/agent` |
| Grok Build | Official native installer | Links `~/.grok/bin` to `~/.local/bin/grok`; drops Grok `agent` link |
| Herdr | Official native installer | Installs Claude hook relative to `$HOME` |
| Treehouse | Official native installer | Installs into `~/.local/bin` |
| no-mistakes | Official native installer | `~/.no-mistakes/bin`; merges `agent: codex` into `~/.no-mistakes/config.yaml` |

<details>
<summary>Adding an npm CLI to the inventory</summary>

Add one entry to `.agents/tool-versions.json` and declare its node in
`config/install-tree.toml`; `install`, `status`, `sync`, and `upgrade` discover
it automatically:

```json
{
  "name": "Example",
  "command": "example",
  "package": "example-cli",
  "installer": "npm",
  "channel": "latest"
}
```

Use `channel: "latest"` or an explicit release number. `upgrade` preserves
pinned versions without rewriting the inventory.

</details>

### Agent configs, skills, and plugins

- **Shared skills**: `~/.agents/skills` holds the single skill set, installed
  unpinned from `.agents/skill-lock.json` (personal skills live in
  `p-severin/skills`; the repo keeps only `verify-dotfiles`). Codex, Grok
  and Kimi read `~/.agents/skills` directly. Claude Code uses per-skill
  symlinks. Pi
  (`~/.pi/agent/skills`) and Cursor (`~/.cursor/skills`) use one directory
  symlink, so removals leave no stale entries.
- **Cursor CLI**: sync renders `.agents/AGENTS.md` to
  `~/.cursor/rules/global-preferences.mdc`, links `plain-talk.mdc` next to it
  and adds the shared servers to `~/.cursor/mcp.json`. Your other rules and
  servers stay.
- **Kimi Code**: sync renders `.agents/AGENTS.md` and the `plain-talk` rules
  into one `~/.kimi-code/AGENTS.md` and adds the shared servers to
  `~/.kimi-code/mcp.json`. Your other servers stay.
- **Rex**: `rex skill setup` owns the local `rex` skill. Status and export
  ignore its marked stub. Sync and upgrade preserve it without adding it
  to the shared lock. Other skills still need an upstream source.
- **Skill support docs**: sync checks upstream revisions in parallel and skips
  downloads when nothing changed. Linked docs (`../../docs/<path>`, such as
  the `pstack` adapter from `cursor/plugins`) download via GitHub's contents
  API with up to three retries. Files land in `~/.agents/docs`, linked at
  `~/.claude/docs` and `~/.pi/agent/docs`. Staging fails if the skills CLI
  resolves a different `skillPath`.
- **Provider marketplace isolation**: Anthropic marketplaces belong only in
  Claude Code; OpenAI marketplaces belong only in Codex. Checks and exports
  reject cross-provider marketplaces, and `sync` removes them before
  reconciliation. Keep each runtime's plugins explicit in
  `.agents/plugin-manifest.json`; Codex uses native
  `.codex-plugin/plugin.json` plugins rather than converted Claude packages.
- **Codex account plugins**: OpenAI adds and removes plugins in your ChatGPT
  account. They follow the account, not the machine, so status, sync and
  export ignore them. Review them in Codex with `/plugins`.
- **Claude Code**: managed under `config/claude/`. The effort chosen for each
  model (`modelSettings`) stays local.
- **Codex**: `config/codex/settings.toml` owns portable settings. Project
  trust, notices, and hook hashes stay local. Declare new portable keys in the
  template before exporting live values.
- **Pi**: `config/pi/settings.json` owns provider, model, thinking level, and
  unpinned package sources. Pi reads its built-in MCP configuration from
  `~/.pi/agent/mcp.json`.
  `auth.json`, sessions, `trust.json`, `deviceId`, `trackingId`, `apiKeys`,
  changelog, `smartCompact`, and Fast Mode preference stay local. Global
  preferences in `.agents/AGENTS.md` link to `~/.pi/agent/AGENTS.md`.

### Jev classification over MCP

Select `agents/mcp/jev` and the harnesses you use under `agents/harness`:
`claude-code`, `codex`, `grok-build`, or `kimi-code`. Run `just sync`.
Grok gets only this server. Install Kimi Code separately. Pi uses
its native classifier and its own credentials. Sync does not add a blanket
Claude permission for Jev.

Create a separate [TypeSafe key](https://console.typesafe.ai/keys) per
machine. Never put it in Git, agent settings, or a command argument.

- macOS: in Keychain Access, create a password in the login keychain.
  Set the item name to `jev-mcp`, account to `typesafe`, and password to the key.
- Linux: create `~/.config/jev-mcp/` with mode `700`. Save the key alone in
  `api-key`, a regular file owned by you with mode `600`.

If the key is missing, `just status` and `just sync` warn you without
blocking sync. They check the Keychain entry or Linux file metadata,
not the key itself. Run `just status mcp` to check again.

Restart the clients and look for `jev_classify`. Each call sends the state,
questions and any images to TypeSafe and can cost money. Review the inputs
before approving. The server cannot tell which data is private.

Example arguments for one request:

```json
{
  "state": {"listing": "899 PLN per month"},
  "questions": {
    "monthly": {"type": "bool", "instructions": "Is the price monthly?"},
    "price": {
      "type": "choice", "instructions": "What does this price cover?",
      "criteria": {"full": "total price", "rate": "one installment"}
    }
  }
}
```

For `score`, pass an ordered list of labels in `criteria`, lowest first.
Optional `images` take `mimeType` (`image/png` or `image/jpeg`) and base64
`data`, not paths or URLs. Answers use the question IDs. The server also
returns the model and token counts.

Sync installs the server under `~/.local/share/jev-mcp`. To update its SDKs,
edit `scripts/jev/requirements.in` and run the command at the top of
`scripts/jev/requirements.txt` to refresh the pinned versions and hashes.

### Optional integrations

<details>
<summary>Firstmate crew dispatch</summary>

Set `DOTFILES_FIRSTMATE_HOME` in `.env` to the absolute primary Firstmate home
containing `config/`. `install` writes `config/firstmate/crew-dispatch.json`
there as a regular file with native `codex` profiles (`low`, `medium`, `high`,
omitting model pins). Unset targets skip setup; invalid targets or conflicting
existing files fail without overwriting.

Apply only this dispatch config from the checkout:

```bash
bash -c 'source ./install.sh; load_env; setup_firstmate'
```

This writes only the selected home's dispatch file and does not restart agents
or propagate to secondmates.

</details>

<details>
<summary>Herdr sidebar configuration</summary>

`install` merges `config/herdr/config.toml` into `~/.config/herdr/config.toml`
(or `HERDR_CONFIG_PATH`). Agents keep existing rows and gain a raw
`terminal_title` row; other settings, comments, and `rows_by_agent` overrides
stay local.

Apply only the Herdr sidebar config:

```bash
uv run --no-project --script scripts/herdr-config.py
```

Reload config or open a new attachment in existing Herdr clients to see the
updated layout.

</details>

## Architecture

| Path | Purpose |
| --- | --- |
| `justfile` | Public command menu for `just` |
| `Makefile` | Equivalent command menu for GNU Make |
| `install.sh` | Full machine setup orchestrator |
| `bootstrap.d/*` | Install modules sourced by `install.sh` |
| `sync-agents.sh` | Syncs Codex, Claude, Pi, MCP, plugins, and skills |
| `ssh.sh` | SSH keys and `~/.ssh/config` setup |
| `bin/*` | Helper executables linked into `~/.local/bin` |
| `config/*` | App and shell configs linked into `$HOME` |
| `.agents/*` | Shared instructions, MCP, skill lock, tools, and plugins |

The generated [architecture diagram](docs/architecture.svg) shows how
declarations, modules, and platforms connect. The
[architecture graph](docs/architecture.json) lists the corresponding commands,
inventories, and install groups. Both reflect the current checkout, not
[STRATEGY.md](STRATEGY.md).

## Troubleshooting

- **`sync` or `upgrade` ends with `EXPORT`** -> It left the named categories
  unchanged and applied the rest. Run `just export` to save the additions, or
  revert them, and rerun.
- **`[WARN] plugins: Not in the repository`** -> Something other than this
  repository installed them. Uninstall them, or keep them with
  `just export plugins`. They never stop `sync`.
- **`BLOCKED` stops the first `install`** -> Move the listed skills out of
  `~/.claude/skills` and `~/.agents/skills`, then rerun. Export works only
  after an install has finished.
- **Network step fails or times out** -> Check
  `${XDG_STATE_HOME:-~/.local/state}/dotfiles/sync.log` (replaced on each
  run). Independent phases continue; dependent phases print `NOT RUN`.
- **GitHub 60/hour rate limit on skill sync** -> Set `GITHUB_TOKEN`, set
  `GH_TOKEN`, or log in with `gh`.
- **`[SKIP] Herdr` inside a Herdr pane** -> Detach from Herdr and run
  `herdr update`.
- **Another `codex` on `PATH` blocks install** -> Remove the conflicting
  `codex` binary (for example a former `mise` npm install) and rerun
  `just install`.
- **`UPDATE shell` in `just status`** -> Run `just sync` to restore the
  `mise env` block at the end of `~/.zprofile`.
- **`[SKIP] groups` for an unselected group** -> Run `just enable <group>` to
  manage its existing links, or remove the leftover links manually.
- **Missing skill support doc (`UPDATE`)** -> Run `just sync` with GitHub auth
  to download linked `../../docs/<path>` files into `~/.agents/docs`.
- **Conflicting Firstmate dispatch file** -> Diff your file against
  `config/firstmate/crew-dispatch.json` and reconcile manually; setup never
  overwrites conflicts.
- **Herdr sidebar layout does not update** -> Reload config or start a new
  attachment in existing Herdr clients.
- **Disabled Claude hook reports `SKIP`** -> Expected; `status` checks
  readable scripts only for enabled hooks.

## Links

- [Pi configuration](config/pi/README.md) - audit, theme, title lifecycle,
  compaction, and live-test results.
- [Vale template](config/vale/README.md) - shared spelling config, Firstmate
  vocabulary, and pre-commit hook pattern.
- [Architecture diagram](docs/architecture.svg) and
  [architecture graph](docs/architecture.json) - generated map of this
  checkout.
- [Target strategy](STRATEGY.md) - target dotfiles vision.
