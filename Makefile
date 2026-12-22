# GNU Make runs the same scripts without requiring just.
.DEFAULT_GOAL := menu
.NOTPARALLEL:
exports := export-settings export-mcp export-skills export-plugins export-tools
commands := help install status sync upgrade configure groups enable disable export \
	$(exports) test architecture
.PHONY: menu $(commands)

# Reject stray goals and misspellings such as ARG=--help before any recipe.
ifneq ($(word 2,$(MAKECMDGOALS)),)
$(error Run one command at a time. Use ARGS=... or path=...)
endif
assignments := $(foreach v,$(.VARIABLES),$(if $(filter command line,$(origin $(v))),$(v)))
unknown := $(filter-out ARGS path SYNC_AGENTS DOTFILES_%,$(assignments))
ifneq ($(strip $(unknown)),)
$(error Unknown argument: $(unknown). Use ARGS=... or path=...)
endif

# Pass literal values through the environment, never through a shell command.
override ARGS := $(value ARGS)
override path := $(value path)
export ARGS path
export DOTFILES_RUNNER := make
unexport BASH_ENV ENV
MAKEOVERRIDES :=

menu:
	@bash scripts/cli.sh menu "$(MAKE)"

$(commands):
	@bash scripts/cli.sh "$@"
