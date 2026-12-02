--- Minimal config for trying the plugin by hand against the Go module in `test/e2e`.
---
---   nvim --clean -u test/e2e/config/init.lua test/e2e/main.go
---
--- `--clean` keeps your own config and plugins out; this file then loads only this checkout.
--- The data and state directories are still your normal ones, so the installed server and the
--- accepted license agreement are shared with your everyday Neovim.
local repo =
  vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, 'S').source:sub(2))))))
vim.opt.runtimepath:prepend(repo)

require('goland').setup({})
