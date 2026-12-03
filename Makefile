# GNU Make alternative to the public just recipes. Keep the scripts shared.
# Make must work without just, so help keeps its own command list and
# scripts/menu.sh adds the install group status. scripts/smoke-menu.sh fails
# when the list drifts from `just --list --unsorted`.
.DEFAULT_GOAL := help
.NOTPARALLEL:
.PHONY: help install status sync upgrade groups enable disable export \
	export-skills test architecture

export DOTFILES_RUNNER := make
export path
export SYNC_AGENTS ?= ./sync-agents.sh
unexport BASH_ENV ENV

help:
	@printf '%s\n' \
		'    [start]' \
		'    install              # Install tools, links, agent config, SSH and hooks.' \
		'    status               # Check this machine against the repo; read-only.' \
		'' \
		'    [daily]' \
		'    sync                 # Pull repo changes and align this machine.' \
		'    upgrade              # Pull repo and upgrade tools, skills, and plugins.' \
		'' \
		'    [install groups]' \
		'    groups               # Show the install tree status of this machine.' \
		'    enable [path=PATH]   # Select a tree path, then install the selection.' \
		'    disable [path=PATH]  # Stop updating a tree path; keep its elements.' \
		'' \
		'    [export]' \
		'    export               # Save local additions; `export-skills` picks skills.' \
		'' \
		'    [dev]' \
		'    test                 # Run all repository checks; required before commits.' \
		'    architecture         # Regenerate the architecture SVG and JSON.' | \
		bash scripts/menu.sh

install:
	@./install.sh

status:
	@./scripts/doctor.sh $(ARGS)

sync:
	@./scripts/sync-local.sh

upgrade:
	@./scripts/sync-local.sh --upgrade

groups:
	@bash scripts/groups.sh show

enable:
	@bash scripts/groups.sh enable "$$path"

disable:
	@bash scripts/groups.sh disable "$$path"

export:
	@"$$SYNC_AGENTS" export

export-skills:
	@"$$SYNC_AGENTS" export skills

# Checks clear the variables exported above; see scripts/test.sh.
test:
	@bash scripts/test.sh

architecture:
	@python3 scripts/build-architecture.py
