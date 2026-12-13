# Commit hooks

The installed prek hook (prek 0.5.4 or newer) selects checks from staged paths.
The configured hooks are `check-json`, `check-toml`, `check-yaml`,
`check-symlinks`, `destroyed-symlinks`, `ruff-check`, `shellcheck`,
`no-shims`, `install-tree-check`, `skills-check`, `pi-config-check`,
`architecture-map`, and
`picker-boundary-check`. `architecture-map` always runs, even on docs-only
commits.

`just test` and `make test` run every hook, including `pi-config-check`.
CI runs `bash scripts/test.sh` on `pull_request` and `workflow_dispatch`
in one Ubuntu job, with `SKIP=pi-config-check`, so the runner does not
install the Pi npm tree. That job pins `uv` 0.13.13 and `prek` 0.6.1 and
fails if the job exceeds 2 minutes. Before the hooks, CI checks `make help`
without just, then installs just and runs the [menu tests](README.md).

Pass `--timings` to `just test` or `scripts/test.sh` to report sorted per-hook
and total wall-clock durations.

## Verification

- Run `prek validate-config .pre-commit-config.yaml` and `just test`.
- Use `prek run --dry-run --no-hide-status --verbose` to inspect staged
  selection without mutating the checkout.
