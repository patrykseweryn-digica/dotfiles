# Dotfiles verification map

Use the checkout root and the evidence directory from SKILL.md.
Run the affected recipes after each change; `just test` runs all repository
hooks (`check-json`, `check-toml`, `check-yaml`, `check-symlinks`,
`destroyed-symlinks`, `ruff-check`, `shellcheck`, `no-shims`,
`install-tree-check`, `rex-skill-check`, `pi-config-check`,
`architecture-map`,
`picker-boundary-check`).

- [Setup and synchronization](setup.md): live sync and upstream skill preflight.
- [Tool inventory and updates](tools.md): latest tools without repo rewrites.
- [Machine check](machine.md): live drift, safe diagnostics and read-only checks.
- [Install groups](groups.md): install tree declaration, resolver, and picker.
- [Commit hooks](hooks.md): staged-file selection and full-suite coverage.
- Command menu: run `just` and `make` on an 80-column terminal, with
  `NO_COLOR=1`, piped, and `PATH=/usr/bin:/bin make help` without `just`.
- Architecture map: run `just architecture` or `make architecture`. Then run
  `prek run architecture-map --all-files` to check both generated files.

Record the feature, command, platform, exit code and observable result.
An unexecuted Linux CI job is not Linux verification.
