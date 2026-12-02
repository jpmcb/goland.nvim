--- Minimal config for trying the plugin by hand with `make e2e`.
---
--- The `nvim --clean` command doesn't use your config and plugins. This init file
--- then loads only this checkout. `make e2e` also points XDG_DATA_HOME and
--- XDG_STATE_HOME at `.e2e/` in the checkout, so the server state it installs
--- and the license agreement it records stay apart from your everyday Neovim.
local repo =
  vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, 'S').source:sub(2))))))

vim.opt.runtimepath:prepend(repo)

-- A bare Neovim only underlines a problem and marks its line.
-- This shows the message next to the code.
vim.diagnostic.config({ virtual_text = true })

require('goland').setup({})
