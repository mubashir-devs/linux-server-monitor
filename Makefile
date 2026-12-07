# Linux Server Health Monitoring & Automated Administration System
# Run `make help` for the available targets.

SHELL       := /usr/bin/env bash
PREFIX      ?=
SCHEDULER   ?= ask
SHELLCHECK  ?= shellcheck
export SHELLCHECK

SCRIPTS := main.sh install.sh uninstall.sh $(wildcard lib/*.sh scripts/*.sh tests/*.sh tests/lib/*.sh)

.DEFAULT_GOAL := help
.PHONY: help syntax lint test check run health report backup deps install uninstall clean

help: ## Show this help
	@awk 'BEGIN { FS = ":.*## " } /^[a-zA-Z_-]+:.*## / { printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

syntax: ## Bash syntax check (bash -n) on all scripts
	@tests/run_tests.sh --syntax

lint: ## ShellCheck all scripts (SHELLCHECK=/path/to/shellcheck to override)
	@tests/run_tests.sh --lint

test: ## Run the automated test suites
	@tests/run_tests.sh --unit

check: ## syntax + lint + tests
	@tests/run_tests.sh --all

run: ## Run every monitoring module
	@./main.sh --all

health: ## Show the health scoreboard
	@./main.sh --health

report: ## Generate TXT/HTML/CSV reports
	@./main.sh --report

backup: ## Create a backup with the current configuration
	@./main.sh --backup

deps: ## Report required and optional dependencies
	@./main.sh --check-deps

install: ## Install (as root: system install; otherwise user install). PREFIX=, SCHEDULER=
	@./install.sh $(if $(PREFIX),--prefix $(PREFIX)) --scheduler $(SCHEDULER)

uninstall: ## Uninstall (keeps data unless --purge is passed to uninstall.sh)
	@./uninstall.sh $(if $(PREFIX),--prefix $(PREFIX))

clean: ## Remove local runtime data (logs, reports, state); keeps backups
	@find logs reports data -mindepth 1 ! -name .gitkeep -exec rm -rf {} + 2>/dev/null || true
	@echo "Removed local logs, reports and state (backups/ untouched)"
