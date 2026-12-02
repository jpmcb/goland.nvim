--- Minimal config for trying the plugin by hand against the Go module in `test/e2e`.
---
---   make e2e
---
--- `--clean` keeps your own config and plugins out; this file then loads only this checkout.
--- `make e2e` also points XDG_DATA_HOME and XDG_STATE_HOME at `.e2e/` in the checkout, so the
--- server it installs and the license agreement it records stay apart from your everyday Neovim.
local repo =
  vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, 'S').source:sub(2))))))
vim.opt.runtimepath:prepend(repo)

require('goland').setup({})
