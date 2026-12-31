# dotfiles Strategy

## Vision
<!-- vision: author-approved 2026-11-25 -->

`dotfiles` lets its owner set up a consistent, declared development environment with one command.
It serves the owner's macOS and Linux machines, from a Raspberry Pi to a MacBook.
It supports Linux installation with and without `sudo`.
It owns one thing: the portable configuration of the owner's shell, developer tools, graphical applications, and agent harnesses.
An agent harness connects a model to tools and manages an agent session.

### The repository is the source of truth

`sync` applies the repository's declared state without upgrading already-installed upstream versions. `upgrade` also refreshes tools, skills, and plugins from upstream. Only `export` brings portable changes back.
If `sync` or `upgrade` detects a portable local addition, it leaves that category unchanged, applies the rest, and names the next step.
Plugins that the repository does not declare only cause a warning. `sync` never adopts or removes them.
Plugins of a provider account, such as ChatGPT, stay out of the repository because the provider changes them.
`export` writes only reviewed changes from an allowlist. It never stages, commits, or pushes.
Each managed area has one authoritative declaration. Tests and scripts do not duplicate its membership.
The installation mechanism can change if it preserves these rules and the release policy below.

### Follow upstream without keeping copies

Tools, agent harnesses, skills, and plugins follow current upstream releases.
`mise` installs Node LTS through the required `dev/runtimes/node` element.
`upgrade` makes agent CLI releases available on release day. An installer that delays them does not qualify.
A version pin is a reviewed exception recorded in the inventory, not a way to hide a failure.
Skills install from their declared upstream, including personal skills from `p-severin/skills`.
A fetch failure fails the phase. `sync` and `upgrade` do not install a stale copy instead.
The repository reconciles upstream removals and renames before `sync` or `upgrade` changes harness configuration.
`upgrade` removes unused old tool versions after verifying the active version launches, and removes retired tools installed by a previous managed configuration.

### Report the actual state

`status`, `sync`, `upgrade`, and `export` use one plan with six statuses: PASS, UPDATE, EXPORT, FAIL, SKIP, and WARN.
`status` runs offline and does not write, including through tools it calls.
A machine is aligned only when all rows are PASS, SKIP, or WARN.
Errors name the item, operation, cause, and next step. A failed optional step is still a failure.
Unreadable input stops the run instead of widening its scope.
`sync` and `upgrade` do not kill existing processes or restart services, even through installers they call.
If a service needs a restart or holds an old tool version open, `sync` or `upgrade` reports it and the owner handles it manually.

### Keep secrets local

The repository contains no secrets, even encrypted ones. It declares only the names needed in the local environment.
`status` can show those names but never their values.
OAuth state, environment values, HTTP headers, machine-specific paths, and session history stay local.
`export` takes a portable setting from the machine only if its key is declared in the template.
Diagnostics do not print raw configuration that might contain secrets.

### Support few harnesses and keep providers separate

`dotfiles` supports five agent harnesses: Claude Code, Codex, Pi, Cursor CLI, and Grok Build. Only the owner can approve another harness.
An additional harness costs installation time, verification time, and disk space.
Anthropic marketplaces belong to Claude Code. OpenAI marketplaces belong to Codex.
Checks and exports reject packages from the wrong provider instead of converting them.
Shared skills and global agent instructions have one source and link into each active harness.

### Verify changes at a reasonable cost

Repository checks validate shell scripts, Python code, Pi TypeScript, JSON/TOML/YAML syntax, symlinks, install-tree consistency, and the generated architecture map through `just test`.
Live checks compare `just status` before and after a change.
CI runs `just test` on Linux. Pull requests name any platform checks that did not run.
Only a run on the affected operating system verifies behavior on that system.
`sync` does not download or reinstall unchanged items. Each check queries each provider at most once.
The repository generates an architecture diagram from its code and declarations.
The SVG shows how declarations, modules, and supported platforms connect, with visible boundaries between them.
The machine-readable graph preserves those relationships, including commands and install groups.
The graph describes repository state. It does not name device models, query machines, or show their local settings.
CI checks that both outputs match the source. The graph marks dependencies it cannot resolve statically.

### Scope

Each machine chooses its setup from the install tree declared in `config/install-tree.toml` and stores its selection in `DOTFILES_SELECTION`.
Required branches and elements stay selected on every machine; optional branches and elements (`editors/vscode`, `dev`, `agents`, `apps`, `work`) are opt-in and can be excluded down to individual elements.
Conditions (`screen`, `sudo`, `darwin`, `linux`) and dependencies (`requires`) skip inapplicable nodes cleanly instead of failing the run.
The `work` branch isolates employer tools and identity (`work/identity` for employer Git config and SSH key/host) and is never enabled automatically.
The `apps` branch manages graphical applications via a generated `Brewfile` on macOS and `config/linux-apps.json` (`apt`/`snap`) on screened Linux machines with `sudo`.
The `editors/vscode` branch manages VS Code settings and keybindings and gates extension declarations on `apps/dev/vscode`; Rectangle shortcuts stay local to the user.
The repository does not provide per-host configuration overlays.
Forks can set their own owner, remotes, personal skill source, and Git identities.
The main repository supports only the platforms and shells its owner uses. Forks maintain their own extensions, such as fish or WSL.
`dotfiles` does not manage secrets, orchestrate fleets, or set macOS preferences such as Dock or Finder settings.
Homelab provisioning stays out unless the owner can identify a concrete benefit.
The owner runs `sync` or `upgrade` on each machine. Machines do not synchronize automatically.
The main commands are `just install`, `just status`, `just sync`, `just upgrade`, and `just export`.
The install-tree commands `just groups`, `just configure`, `just enable`, and `just disable` are also public.
Internal scripts are not a public interface.

A change aligns when it consolidates declarations, makes results clearer, or removes duplication, unneeded harnesses, or retired tools.
A faster `sync` aligns if it keeps all checks.
Resist changes that duplicate authority, import private state, hide upstream failures, or report alignment despite UPDATE, EXPORT, or FAIL.
Resist changes that delay agent releases, mix provider packages, or expand support without the owner's approval.
