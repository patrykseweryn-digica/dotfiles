# Drop inherited startup-file hooks before -u enables nounset (e.g. Ubuntu
# /etc/bash.bashrc reading $PS1 under BASH_ENV or SSH_SOURCE_BASHRC).
set shell := ["env", "-u", "BASH_ENV", "-u", "ENV", "bash", "--noprofile", "--norc", "-eu", "-o", "pipefail", "-c"]
# Do not echo recipe lines; the scripts print their own progress.
set quiet

sync_agents := env_var_or_default("SYNC_AGENTS", "./sync-agents.sh")

# Show the install group status and the public commands. Keep Makefile help
# in the same order. scripts/menu.sh adds the colors: it follows NO_COLOR and
# JUST_COLOR, but cannot see the --color option of this just process.
[private]
default:
    "{{ just_executable() }}" --justfile "{{ justfile() }}" --list --unsorted \
        --list-heading '' --color never | bash scripts/menu.sh

# Install tools, links, agent config, SSH and hooks.
[group('start')]
install:
    ./install.sh

# Check this machine against the repo; read-only.
[group('start')]
[positional-arguments]
status *args:
    ./scripts/doctor.sh "$@"

# Pull repo changes and align this machine.
[group('daily')]
[positional-arguments]
sync *args:
    ./scripts/sync-local.sh "$@"

# Pull repo and upgrade tools, skills, and plugins.
[group('daily')]
[positional-arguments]
upgrade *args:
    ./scripts/sync-local.sh --upgrade "$@"

# Apply repository local state while preserving additions that need export.
[private]
[positional-arguments]
update *args:
    ./scripts/update-local.sh "$@"

# Show the install tree status of this machine.
[group('install groups')]
groups:
    bash scripts/groups.sh show

# Select a tree path, then install the selection.
[group('install groups')]
enable path="":
    bash scripts/groups.sh enable "{{ path }}"

# Stop updating a tree path; keep its elements.
[group('install groups')]
disable path="":
    bash scripts/groups.sh disable "{{ path }}"

# Save local additions; `export skills` picks skills.
[group('export')]
[positional-arguments]
export *args:
    "{{ sync_agents }}" export "$@"

# Run all repository checks; required before commits.
[group('dev')]
[positional-arguments]
test *args:
    bash scripts/test.sh "$@"

# Regenerate the architecture SVG and JSON.
[group('dev')]
architecture:
    python3 scripts/build-architecture.py
