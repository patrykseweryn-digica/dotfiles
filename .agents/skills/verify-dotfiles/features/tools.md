# Tool inventory and updates

Plan and install core and developer tools from one inventory. Update moving
developer releases without editing that inventory.

## Sub-features

- `outdated` shows only tools with version drift or a missing command.
- `report` shows all installed and expected CLI versions for diagnostics.
- `plan` checks every platform-applicable inventory entry offline.
  `core-tools.sh plan` and `agent-tools.sh plan` each check their own
  scope; `state-plan.sh tools` joins them.
- `install` provisions portable core tools through mise. Make skips just.
  Other runners install just through uv when selected.
- `update` resolves current stable releases and preserves explicit release pins.
  When `dev/runtimes/node` is not active, `upgrade` skips Node and agent
  tools in one `SKIP` row.
- `system` installs gnupg and xclip with the OS package manager. It reports
  `SKIP` with a reason when Linux has no sudo or macOS has no Homebrew.
- `brewfile` holds only desktop casks; gh, shellcheck and pnpm come from mise.
- `completions` writes the zsh completion of each mise tool that declares
  `zshCompletion` to `~/.zfunc/_<command>`. Plan reports missing or outdated
  files; a failed generator keeps the old file and fails the update.
- `groups` installs and plans only tools whose install tree node is active
  (state `selected`). Other tools report `SKIP` with path and reason
  ([groups](groups.md)).
- The core tool refresh removes the retired Bitwarden CLI and its completion
  when the previous generated mise config still lists the tool.
- `failure` retains previous Node and stops when downloads fail.
- `cleanup` verifies each active managed version can launch before removing
  unused old versions, keeps versions held by running processes or blocked by
  process-inspection obstacles, and checks free disk space before installs.

## How to get to it (user POV)

- `just upgrade` or `make upgrade` to update tools to current releases.
- `just sync` or `make sync` to install only missing or drifted tools.
- `just install` or `make install` for setup including missing tools.

## Verification

- **Live report.** Run `./scripts/agent-tools.sh outdated`; capture the exit
  code. This queries npm metadata but does not install tools. It omits current
  tools and reports only drift or missing commands. Claude native releases
  use npm metadata; other native updater versions remain unchecked.
  One bounded message reports that limitation.
- **Offline plan.** Run `just status` to check installed tools against the
  inventory without network access.

## Gotchas

- Moving latest can introduce upstream regressions. Check real CLI startup
  after a requested live update and compare machine results with the baseline.
- Pi extension packages and dependency locks have a separate update policy.
- A registry/network error is an incomplete check, not a missing tool.
