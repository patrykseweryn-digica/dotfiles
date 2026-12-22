# GNU Make runs the same scripts without requiring just.
.DEFAULT_GOAL := menu
.NOTPARALLEL:
exports := export-settings export-mcp export-skills export-plugins export-tools
.PHONY: menu help install status sync upgrade configure groups enable disable export \
	$(exports) test architecture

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
	@bash scripts/groups.sh show "$$path"

enable:
	@bash scripts/groups.sh enable "$$path"

disable:
	@bash scripts/groups.sh disable "$$path"

export:
	@"$$SYNC_AGENTS" export

$(exports): export-%:
	@"$$SYNC_AGENTS" export "$*"

# Checks clear the variables exported above; see scripts/test.sh.
test:
	@bash scripts/test.sh

architecture:
	@python3 scripts/build-architecture.py
