.PHONY: help
help: ## Displays this help.
	@awk 'BEGIN {FS = ":.*?##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z_0-9-]+:.*?##/ { printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)

.PHONY: doc
doc: ## Generate doc/goland.nvim.txt from README.md
	nvim --headless --clean -l scripts/gendoc.lua README.md doc/goland.nvim.txt

.PHONY: test-unit
test-unit: ## Run the unit tests; no server or network needed
	nvim --headless --clean -l test/unit.lua

.PHONY: test
test: test-unit ## Run the unit tests, then the smoke test against the real server
	nvim --headless --clean -l test/smoke.lua

.PHONY: e2e
e2e: ## Open the Go module in test/e2e with only this plugin loaded and its own data in .e2e/
	XDG_DATA_HOME=$(CURDIR)/.e2e/data \
	XDG_STATE_HOME=$(CURDIR)/.e2e/state \
	nvim --clean -u test/e2e/config/init.lua test/e2e/main.go

.PHONY: e2e-clean
e2e-clean: ## Cleans up e2e state and resources
	rm -rf .e2e/

.PHONY: lint
lint: ## Run selene, the Lua linter
	selene lua test scripts

.PHONY: fmt
fmt: ## Format the Lua sources with stylua
	stylua lua test test/e2e/config scripts

.PHONY: fmt-check
fmt-check: ## Check that the Lua sources are formatted with stylua
	stylua --check lua test scripts
