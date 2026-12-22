# Pi configuration

`settings.json` owns preferences and current-upstream extension sources.
`models.json` sets context-window caps for chat models:
30% of each Anthropic model's maximum, and 272000 for OpenAI-family chat models
whose maximum is at least that. Smaller native maxima stay. Cap means the input
window, not output length. Pi applies overrides to chat models only, so the
`openai/gpt-6-luna` classifier keeps its own 922000 input limit. Sync merges
these settings into local overrides without deleting other models, fields or auth.

For `openai-codex/gpt-6.3-astra`, Pi omits `max_output_tokens` because it can
limit replies to 16 tokens in long sessions.

Themes and local extensions are linked individually. Herdr's extension,
credentials, sessions, caches and Fast Mode state remain unmanaged.

```sh
./sync-agents.sh pi-install
./sync-agents.sh pi-check
# In an already running Pi session:
/reload
```

`pi-check` compares JSON values, not formatting or key order. It also checks
package presence, model overrides and theme/extension files.
Changing a linked theme or extension changes its source in dotfiles.

## Local tool preferences

The model selector follows the read-only digica-99 snapshot from 2026-11-19.
New sessions default to `openai-codex/gpt-5.6-sol` with `high` thinking.
The model selector remains separate from the startup default.
Temporary credit routing and Fast Mode remain local.

`defaultTools: ["+codemode"]` enables the batching tool alongside defaults.
The package list includes `pi-subagents`, `@tifan/pi-inline-skills`, and
`pi-smart-compact`. Sync installs each package by source.
`npm:pi-smart-compact` needs no companion file under `config/pi/`.
Smart Compact 11.1.0 uses its built-in defaults after install.
Optional settings live under the `smartCompact` key in Pi's `settings.json`.
Sync keeps that key local and does not write it into the repository template.
Restart Pi and start a new session after applying the package change.

Pi-lens configuration is live-only: dotfiles does not manage
`~/.pi-lens/config.json`. Keep `{"fallow":{"enabled":true}}` there, merged
with existing local preferences. Fallow's CLI installation is managed in
`.agents/tool-versions.json`; enabling analysis does not install the CLI.
This sync does not overwrite pi-lens settings.

For Markdown checks, use the [Vale template](../vale/README.md).
Pi-lens detects a repository's `.vale.ini` automatically.
Codex, Claude, and Firstmate should run Vale on changed Markdown when
`.vale.ini` exists. CI and pre-commit must share that configuration.

## Interface

Rose Pine Moon's palette and token mapping live in
`themes/rose-pine-moon.json`. `terminal.trueColor=true` keeps that palette
accurate inside the existing RGB-capable tmux setup: autodetection there
otherwise quantizes the surface to an unintended blue. This changes Pi only,
not the terminal's settings or built-in dark theme.

Images remain available to the model but are not rendered in the terminal.
Both queue modes deliver **all queued messages** together; they do not force
parallel task execution. Quiet startup and collapsed changelog apply to Pi;
extensions may still display their own notices.

The title extension shows a braille spinner, `π`, and up to 40 graphemes from
the session name (directory basename otherwise). Control characters are
removed. `idle`, `ended`, `error` and `aborted` are distinct; `ended` does not
claim verified task success. Only `agent_settled` ends an agent run, not
`agent_end`. Tool errors alone do not mark the session failed.

A single TUI-only 120 ms timer reasserts the title even while idle because
Pi writes its default title after asynchronous startup, reload and rename.
Only active work animates. Shutdown/session replacement clears the timer.
RPC, JSON and print do not start it or emit title updates.

## Pull request checks

When the agent opens a GitHub pull request with `gh pr create`, Pi watches
its checks in the background. Pi adds the result and pull request link to
the conversation. If checks fail or are cancelled, Pi names them. The result
does not start another model turn.

Keep the session open until the checks finish. Reloading, switching or
closing the session stops the watch. The watch times out after 90 minutes.

## Built-in MCP

Pi reads `~/.pi/agent/mcp.json` directly. Sync merges the shared servers from
`.agents/mcp-servers.json` into that file. Keep machine-specific commands
such as `browse` and credentials there. Sync no longer writes the adapter's
`~/.agents/mcp.json`. Move any local overrides from that file before switching.

For the Telegram bot, store the Telethon session string, not the bot token,
in `~/.pi/agent/telegram-bot.session-string` with mode `0600`.
Run `./sync-agents.sh pi-install` and `/reload`. If the file exists, Pi reads
the session at startup. An existing `TELEGRAM_SESSION_STRING` setting in
the server's `env` takes precedence. Export omits the session and its path.

For this file-backed session, sync defaults `TELEGRAM_SESSION_LOCK` to
`shared` so several Pi processes on this machine can use the bot at once.
Restart all Pi processes after changing the lock mode. If they reach Telegram
from different public IP addresses, Telegram can invalidate the session.
In that case, set `TELEGRAM_SESSION_LOCK` to `exclusive` in the server's
`env` and use the bot in one process at a time. Sync keeps this choice.

## Verification: 2026-09-15

- Pi **0.85.1** matched npm **latest 0.85.1**. No other CLI was upgraded.
- Actual package install into an isolated HOME, second install with no package
  changes, semantic drift check, then the same checks against the live HOME.
- Effective Luna/Sol/Terra limits: **272000** each.
- TUI in tmux: inspected ordinary message, highlighted code, diff and error;
  selected dark then Moon; modified an isolated theme copy and verified hot
  reload by its actual accent escape sequence. No missing tokens.
- TUI title: observed multiple braille frames, `ended` after a live response,
  `aborted` after Escape, rename and reload. The unchanged Herdr integration
  concurrently reported idle/working/idle to an isolated local socket.
  Actual Herdr desktop-panel rendering was not available in this tmux session.
- Fresh SDK session and reload: all seven MCP server names, OpenAI docs schema
  lookup and read-only `list_api_endpoints` execution passed. No external
  mutations or reauthentication were performed.

## Repository checks

Node 24+ is required. Development dependencies are only for checks; Pi loads
the extension with its own runtime. The development Pi pin records the API
used for type/schema validation, not the CLI installation policy.

```sh
bash scripts/check-pi-config.sh
just test
```

The check script installs the locked development dependencies when they are
missing or older than `package-lock.json`.

Pre-commit runs types, ESLint, Prettier and the deterministic Pi regression
checks. They do not call models or registries. Live checks are separate and
require working provider credentials, quota and MCP connectivity.
