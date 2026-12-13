# Machine check

Build one offline, read-only plan without installing tools or copying
credentials. Every category reports `PASS`, `SKIP`, `WARN`, `UPDATE`, `EXPORT`,
or `FAIL`. `SKIP` records why no action applies. `WARN` records local
warnings without failing the command. A `FAIL` row makes the
command fail. An invalid selection, a malformed plan row, or a planner error
also make it fail.

## Sub-features

- `baseline` identifies existing drift before changes.
- `regression` catches new missing links, config and required tools.
- `diagnostics` bounds output and omits raw config diffs.
- `skip` records constraints without failing status, sync, or upgrade.
  Element rows use `<element> (<path>): <reason>` to distinguish
  unselected paths (`not selected`) from unmet machine conditions
  (`needs a screen`, `needs sudo (run: ...)`, `macOS only`, `Linux only`)
  and unusable dependencies (`requires <path>`) via `links`, `tools`,
  `node`, `hooks`, `settings:*`, agent element, `conditions`, and
  `dependencies` rows ([groups](groups.md)). An excluded
  harness adds one `mcp`, `skills`, or `plugins` row per skipped runtime,
  such as `Codex MCP (agents/harness/codex): not selected`, and status
  plans no state of that runtime. `doctor.sh` resolves the selection once
  before planning and fails with exit 1 and stderr naming any invalid path
  before running adapters.
- Short status shows `SKIP` rows with a `Run:` hint. For an installed but
  unselected link, check the `groups` row and the runner-specific enable
  command in both reports ([groups](groups.md#sub-features)).

## How to get to it (user POV)

- `just status` or `make status` for a summary and one next step.
- `just status --verbose` or `make status ARGS=--verbose` for all rows.
  Resolve blocking failures such as worktree conflicts first. Otherwise,
  mixed `EXPORT` and `UPDATE` rows recommend export on a clean checkout
  and `git status` on a dirty checkout.
  Run `bash scripts/check-cli.sh` to check staged, unstaged and untracked
  files, including byte-for-byte index preservation.

## Verification

Preconditions: repository dependencies; retain before/after evidence.

- **Live baseline and result.** Run `just status` before and after the
  change, with output paths from SKILL.md. Compare failed categories. For
  changed check code, run `cksum` on affected live files before and after;
  the checksums must match. Investigate every new failure.
- **Link ownership.** Run `env -i PATH="$PATH" bash scripts/check-cli.sh`.
  In a second worktree, status names the owning worktree instead of
  recommending sync. Install, enable, sync and upgrade preserve both links.
  Without a conflict, install repairs missing and broken links.
- **Proof.** Retain both logs and exit codes. A nonzero live machine means
  unresolved drift; do not report the machine as fully verified.
  `UPDATE` and `EXPORT` return zero but still report differences.
  Inspect the category statuses for the next step.

## Gotchas

- Existing local config may intentionally differ from repository defaults.
  Review it before any apply command; do not erase it to make status green.
- Doctor filters raw diffs; do not add an unredacted verbose log path.
- Native latest and upstream Node freshness are not checked by status.
