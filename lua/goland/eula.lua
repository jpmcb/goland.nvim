--- The JetBrains license agreement that ships inside the server bundle.
---
--- The server refuses to start until whoever launches it passes `--eula <hash>`, where the hash is
--- the first 16 hex digits of the SHA-256 of the bundle's `EULA.txt`. That flag *is* the acceptance,
--- so this module only produces it after the user accepted this exact text on the screen `show()`
--- opens (`:GolandEula`). There is deliberately no config option that accepts it unseen. A new
--- bundle with a changed agreement has a new hash and asks again.
local M = {}

local Util = require('goland.util')

---@class Goland.Eula
---@field text string the agreement as it is on disk
---@field hash string first 16 hex digits of its SHA-256, the value `--eula` expects
---@field path string where the text was read from

---@return string
local function record_path()
  return vim.fs.joinpath(vim.fn.stdpath('state'), 'goland', 'eula-accepted')
end

--- Reads the agreement of a bundle.
---
--- The file is read as bytes because the hash has to match what the VS Code extension computes,
--- and a line-based read would change the trailing newline.
---@param server_dir string bundle root, the parent of `bin/`
---@return Goland.Eula|nil nil for a bundle without an agreement
function M.read(server_dir)
  local path = vim.fs.joinpath(server_dir, 'EULA.txt')
  local file = io.open(path, 'rb')
  if not file then return nil end
  local text = file:read('*a')
  file:close()
  if type(text) ~= 'string' then return nil end
  return { text = text, hash = vim.fn.sha256(text):sub(1, 16), path = path }
end

--- The hash the user accepted, from the state directory.
---@return string|nil
local function recorded_hash()
  local path = record_path()
  if vim.fn.filereadable(path) ~= 1 then return nil end
  local hash = vim.trim(vim.fn.readfile(path)[1] or '')
  return hash ~= '' and hash or nil
end

--- Whether the server may be started, and the hash to start it with.
---@param server_dir string
---@return boolean accepted, string|nil hash nil hash with `true` means the bundle has no agreement
function M.accepted(server_dir)
  local doc = M.read(server_dir)
  if not doc then return true, nil end
  if recorded_hash() == doc.hash then return true, doc.hash end
  return false, nil
end

--- Records the acceptance of `hash` in the state directory.
---@param hash string
local function record(hash)
  local path = record_path()
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile({ hash }, path)
end

--- Forgets the acceptance, so the agreement has to be accepted again before a server starts.
---@return boolean ok, string|nil err
function M.forget()
  local path = record_path()
  if vim.uv.fs_stat(path) and vim.fn.delete(path) ~= 0 then return false, 'could not remove ' .. path end
  -- Only the record is this module's; the directory goes when nothing else is left in it.
  vim.uv.fs_rmdir(vim.fs.dirname(path))
  return true
end

--- Shows the agreement and records the acceptance when the user presses `a`.
---
--- Closing the tab without accepting leaves the server unstartable, so nothing is recorded.
---@param server_dir string
---@param on_accept? fun() called after the acceptance is recorded
function M.show(server_dir, on_accept)
  local doc = M.read(server_dir)
  if not doc then
    Util.notify('this server bundle ships no EULA.txt', vim.log.levels.INFO)
    return
  end

  vim.cmd.tabnew()
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(doc.text, '\r?\n'))
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].buflisted = false
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = 'text'
  vim.wo.wrap = true
  vim.wo.linebreak = true
  vim.wo.winbar = '%#Title# JetBrains license agreement for the GoLand language server %*'
    .. '  a: accept   q: close without accepting'

  local function close()
    vim.cmd.tabclose()
  end

  local function accept()
    record(doc.hash)
    close()
    Util.notify('license agreement accepted')
    if on_accept then on_accept() end
  end

  vim.keymap.set('n', 'a', accept, { buffer = buf, nowait = true, desc = 'Accept the JetBrains license agreement' })
  vim.keymap.set('n', 'q', close, { buffer = buf, nowait = true, desc = 'Close without accepting' })
  vim.keymap.set('n', '<Esc>', close, { buffer = buf, nowait = true, desc = 'Close without accepting' })
end

return M
