# Commit hooks

The installed prek hook (prek 0.5.4 or newer) selects checks from staged paths.
The configured hooks are `check-json`, `check-toml`, `check-yaml`,
`check-symlinks`, `destroyed-symlinks`, `ruff-check`, `shellcheck`,
`no-shims`, `install-tree-check`, `pi-config-check`, `architecture-map`, and
`picker-boundary-check`. `architecture-map` always runs, even on docs-only
commits.

`just test`, `make test`, and CI `schedule`/`workflow_dispatch` runs (or PRs
changing `.pre-commit-config.yaml`, `.github/workflows/check.yml`,
`scripts/test.sh`, or `scripts/host-tools.sh`) run all hooks, independent of
staged paths. Other PR CI runs use `prek run --from-ref <base> --to-ref HEAD`
inside `ghcr.io/p-severin/dotfiles-ci:latest` (falling back to cached host
setup) and path-filter `Clean install` and `upstream-skills`.

Pass `--timings` to `just test` or `scripts/test.sh` to report sorted per-hook
and total wall-clock durations.

## Verification

- Run `prek validate-config .pre-commit-config.yaml` and `just test`.
- Use `prek run --dry-run --no-hide-status --verbose` to inspect staged
  selection without mutating the checkout.
