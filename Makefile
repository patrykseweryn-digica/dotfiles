# GNU Make runs the same scripts without requiring just.
.DEFAULT_GOAL := menu
.NOTPARALLEL:
.PHONY: menu help install status sync upgrade configure groups enable disable export \
	export-skills test architecture

export DOTFILES_RUNNER := make
export path
export SYNC_AGENTS ?= ./sync-agents.sh
unexport BASH_ENV ENV

runner := $(MAKE)
menu:
	@bash scripts/menu.sh "$(runner)"

help:
	@bash scripts/menu.sh --help

install:
	@./install.sh

status:
	@./scripts/doctor.sh $(ARGS)

sync:
	@./scripts/sync-local.sh $(ARGS)

upgrade:
	@./scripts/sync-local.sh --upgrade $(ARGS)

configure:
	@bash scripts/groups.sh configure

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
