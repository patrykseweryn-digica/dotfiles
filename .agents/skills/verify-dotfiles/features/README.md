# Dotfiles verification map

Use the checkout root and the evidence directory from SKILL.md.
Run the affected recipes after each change; `just test` runs all repository
hooks (`check-json`, `check-toml`, `check-yaml`, `check-symlinks`,
`destroyed-symlinks`, `ruff-check`, `shellcheck`, `no-shims`,
`install-tree-check`, `skills-check`, `pi-config-check`,
`architecture-map`,
`picker-boundary-check`).

- [Setup and synchronization](setup.md): live sync and upstream skill preflight.
- [Tool inventory and updates](tools.md): latest tools without repo rewrites.
- [Machine check](machine.md): live drift, safe diagnostics and read-only checks.
- [Install groups](groups.md): install tree declaration, resolver, and picker.
- [Commit hooks](hooks.md): staged-file selection and full-suite coverage.
- Command menu: run `python3 scripts/check-menu.py` with Python 3.11+,
  just and GNU Make. It tests both menus and configure in a temporary
  home at 80×24, with NO_COLOR and in a small terminal. Also check
  `PATH=/usr/bin:/bin make help` without just.
- Architecture map: run `just architecture` or `make architecture`. Then run
  `prek run architecture-map --all-files` to check both generated files.

Record the feature, command, platform, exit code and observable result.
An unexecuted Linux CI job is not Linux verification.
