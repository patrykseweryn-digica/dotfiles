# Drop inherited startup-file hooks before -u enables nounset (e.g. Ubuntu
# /etc/bash.bashrc reading $PS1 under BASH_ENV or SSH_SOURCE_BASHRC).
set shell := ["env", "-u", "BASH_ENV", "-u", "ENV", "bash", "--noprofile", "--norc", "-eu", "-o", "pipefail", "-c"]
set quiet
set positional-arguments
export DOTFILES_RUNNER := "just"

[private]
default:
    bash scripts/cli.sh menu "{{ just_executable() }}"

# List commands and options. Use COMMAND --help for details.
[group('start')]
help *args:
    bash scripts/cli.sh "$0" "$@"

# Install the selection. Use --sudo or -s to force sudo.
[group('start')]
install *args:
    bash scripts/cli.sh "$0" "$@"

# Compare with the local repo: status [SCOPE] [--verbose|-v].
[group('start')]
status *args:
    bash scripts/cli.sh "$0" "$@"

# Pull and repair missing items: sync [SCOPE] [--verbose|-v].
[group('daily')]
sync *args:
    bash scripts/cli.sh "$0" "$@"

# Pull and upgrade selected items: upgrade [SCOPE] [--verbose|-v].
[group('daily')]
upgrade *args:
    bash scripts/cli.sh "$0" "$@"

# Apply repository local state while preserving additions that need export.
[private]
update *args:
    ./scripts/update-local.sh "$@"

# Choose what to install without applying changes.
[group('install groups')]
configure *args:
    bash scripts/cli.sh "$0" "$@"

# Show the install tree or expand a branch: groups [PATH].
[group('install groups')]
groups *args:
    bash scripts/cli.sh "$0" "$@"

# Install new paths and dependencies: enable [PATH].
[group('install groups')]
enable *args:
    bash scripts/cli.sh "$0" "$@"

# Stop updates without removing installed items: disable [PATH].
[group('install groups')]
disable *args:
    bash scripts/cli.sh "$0" "$@"

# Pick changes to save: export [settings|mcp|skills|plugins|tools].
[group('export')]
export *args:
    bash scripts/cli.sh "$0" "$@"

# Run repository checks. Use --timings for per-hook times.
[group('dev')]
test *args:
    bash scripts/cli.sh "$0" "$@"

# Rebuild the map. Use --check to verify it without writing.
[group('dev')]
architecture *args:
    bash scripts/cli.sh "$0" "$@"
