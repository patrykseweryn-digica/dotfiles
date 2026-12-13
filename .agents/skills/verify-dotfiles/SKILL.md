---
name: verify-dotfiles
description: Verify dotfiles CLI setup, export rollback, tool updates and machine drift on macOS or Linux before applying configuration or committing changes.
---

# Verify dotfiles

Read [features/README.md](features/README.md), then run the checks listed
for the affected features. Use existing checks, not a new runner.

## Launch

Run from the dotfiles checkout. There is no server or persistent test process.
`scripts/test.sh` lists the required commands and reports missing ones.
The `pi-config-check` hook installs Pi development dependencies itself.

Create a retained evidence directory:

```bash
mkdir -p .agent-runs/verify-dotfiles
proof=$(mktemp -d "$PWD/.agent-runs/verify-dotfiles/run.XXXXXX")
```

Run each command below in Bash with `set -o pipefail`; a successful tee must
not hide a failed check. Never run full setup against the user's HOME just
to test it.

## Machine check

Before changes or machine setup, run the read-only live check:

```bash
just status >"$proof/machine-before.log" 2>&1
```

Record its exit code even when nonzero. Existing drift is a baseline to
investigate, not permission to erase local settings. Doctor omits raw diffs;
never save raw config or credential files as evidence. If sandbox permissions
block uv caches or network, rerun with the required access; do not weaken checks.

## Drive

For every change, run relevant feature checks, then before a commit:

```bash
just test 2>&1 | tee "$proof/test.log"
just status >"$proof/machine-after.log" 2>&1
```

Record both exit codes.
`just test` runs every prek hook (`check-json`, `check-toml`, `check-yaml`,
`check-symlinks`, `destroyed-symlinks`, `ruff-check`, `shellcheck`,
`no-shims`, `install-tree-check`, `skills-check`, `pi-config-check`,
`architecture-map`, and
`picker-boundary-check`); hooks with one `priority` run in parallel. Pass `--timings` (`just test --timings` or
`scripts/test.sh --timings`) to print sorted per-hook wall times and total
wall time without changing default `just test` behavior. Commit-time prek
hooks remain mandatory. Do not disable hooks or force a commit through a new
failure. With existing live drift, state exactly what passed and which checks
still fail. Before applying configuration, compare both sides and back up
valuable local state. A passing repository check does not authorize overwriting
local preferences.

## Evidence

Capture commands, exit codes, platform (`uname -s` and `uname -m`) and
`git diff --stat` in `$proof/result.txt`, plus the transcripts above.
Record machine failures before and after; investigate new failures. For changed
live-check code, checksum the affected live config before and after with
`cksum` and compare, without copying file contents. Claim actual Linux
execution only after the Linux CI job or a real Linux machine passes. Inspect
existing CI results when available; push only if requested.

## Cleanup

No daemon to stop. Remove only scratch state created by this run; keep `$proof`
and its logs. Confirm evidence still exists after all commands finish. Do not
kill processes by name or remove live configuration to make a check pass.

## Helpers

For export writes or rollback changes, run `bash scripts/check-export.sh`.
Follow [export rollback](features/setup.md#export-rollback) to check coverage
and interpret failures. Keep the map current when behavior changes.
