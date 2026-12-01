--- Small helpers shared by the goland.nvim modules.
local M = {}

local PREFIX = 'goland.nvim: '

--- Notifies with the plugin prefix, so messages are attributable in `:messages`.
---@param message string
---@param level? integer
function M.notify(message, level)
  vim.notify(PREFIX .. message, level or vim.log.levels.INFO)
end

--- Progress that repeats, such as download sizes, so it does not fill the message history.
---@param message string
function M.echo(message)
  vim.api.nvim_echo({ { PREFIX .. message } }, false, {})
end

--- Quotes one argument for a POSIX shell, as the VM options are parsed by a shell script.
---@param arg string
---@return string
function M.shell_quote(arg)
  if arg:match('^[a-zA-Z0-9._=:/@-]+$') then return arg end
  return '"' .. arg:gsub('(["\\$`])', '\\%1') .. '"'
end

--- Copies text to the system clipboard, falling back to the unnamed register.
---
--- The server's `intellij/copyToClipboard` notification is how the VS Code extension copies
--- text, so it should reach the system clipboard even when the user does not set `clipboard`.
---@param text any
function M.copy_to_clipboard(text)
  if type(text) ~= 'string' then return end
  local function set(register)
    local ok, result = pcall(vim.fn.setreg, register, text)
    return ok and result == 0
  end
  if vim.fn.has('clipboard') == 1 and set('+') then return end
  set('"')
end

return M
