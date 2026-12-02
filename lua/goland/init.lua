--- goland.nvim: runs JetBrains' GoLand language server ("Go by GoLand") under Neovim's built-in
--- LSP client.
---
--- `setup()` registers the commands and filetype autocmds. The server is only started when a
--- configured buffer appears, so nothing is downloaded or launched at startup. The modules keep
--- their concerns apart: this file is the public API and the orchestration.
local Bundle = require('goland.bundle')
local Config = require('goland.config')
local Eula = require('goland.eula')
local Log = require('goland.log')
local Lsp = require('goland.lsp')
local Util = require('goland.util')

local M = {}

--- Messages that are useful once per session, not once per Go buffer.
local warned = {}
--- An automatic download is attempted once, so opening several buffers cannot start several.
local auto_install_started = false
--- Set by `M.stop()` so a FileType autocmd cannot restart the client while it is stopping.
local stopped = false

---@param key string
---@param message string
---@param level integer
local function notify_once(key, message, level)
  if warned[key] then return end
  warned[key] = true
  Util.notify(message, level)
end

---@return boolean
local function has_clients()
  return #vim.lsp.get_clients({ name = Lsp.client_name }) > 0
end

local function warn_no_client()
  Util.notify('no GoLand client is attached; run :GolandStart first to reach the shared server', vim.log.levels.WARN)
end

--- The launcher to run, or nil when no server is available yet.
---@return string|nil
function M.launcher()
  return Bundle.launcher(Config.get().server_path)
end

--- A copy of the options `setup()` was called with.
---@return Goland.Config
function M.options()
  return vim.deepcopy(Config.get())
end

--- Starts the client, or explains what is missing. `once` keeps repeated buffer events quiet.
---@param once boolean
local function start(once)
  local function notify(key, message, level)
    if once then
      notify_once(key, message, math.min(level, vim.log.levels.WARN))
    else
      Util.notify(message, level)
    end
  end

  local launcher = M.launcher()
  if not launcher then
    local options = Config.get()
    if options.server_path then
      notify('server_path', 'no executable server at ' .. options.server_path, vim.log.levels.ERROR)
    elseif options.auto_install then
      if not auto_install_started then
        auto_install_started = true
        M.install()
      end
    else
      notify('missing', 'no language server is installed. Run :GolandInstall.', vim.log.levels.ERROR)
    end
    return
  end

  local server_dir = Bundle.server_dir(launcher)
  if not Eula.accepted(server_dir) then
    notify(
      'eula:' .. server_dir,
      'the server needs you to accept the JetBrains license agreement. Run :GolandEula to read it.',
      vim.log.levels.WARN
    )
    return
  end

  Lsp.start()
end

--- Starts serving configured buffers, installing the server or asking for the agreement first.
function M.start()
  stopped = false
  start(false)
end

--- Downloads the latest server build, then starts or restarts on it.
---@param done? fun(err: string|nil)
function M.install(done)
  -- User commands pass their options table here; only a real callback is used.
  if type(done) ~= 'function' then done = nil end
  Bundle.install(Util.echo, function(err, installed)
    if err then
      Util.notify('could not install the language server: ' .. err, vim.log.levels.ERROR)
    elseif not installed then
      Util.notify('the install finished without a server bundle', vim.log.levels.ERROR)
    elseif installed.fresh then
      Util.notify(('installed language server %s'):format(installed.version))
      if has_clients() then
        M.server_restart()
      else
        M.start()
      end
    else
      Util.notify(('language server %s is already the latest'):format(installed.version))
      if not has_clients() then M.start() end
    end
    if done then done(err) end
  end)
end

--- Detaches this editor's clients and leaves the shared servers running for other editors.
---@param done? fun()
function M.stop(done)
  if type(done) ~= 'function' then done = nil end
  stopped = true
  Lsp.detach(done)
end

--- Stops the shared servers and this editor's clients. Other editors on those workspaces lose them.
---
--- The stop request travels over an attached client, so this warns and does nothing when this
--- editor is detached.
---@param done? fun()
function M.server_stop(done)
  if type(done) ~= 'function' then done = nil end
  if not has_clients() then
    warn_no_client()
    if done then done() end
    return
  end
  stopped = true
  Lsp.stop(done)
end

--- Restarts the shared servers and this editor's clients. Other editors lose the old servers.
---
--- The shared server can only be stopped through an attached client, so this warns and does
--- nothing when this editor is detached.
function M.server_restart()
  if not has_clients() then
    warn_no_client()
    return
  end
  M.server_stop(M.start)
end

--- Removes the downloaded server and the recorded license acceptance, then calls `done`.
---
--- The shared servers this editor is attached to are stopped first, since their files are about to
--- go. Afterwards the plugin stays idle until `:GolandInstall`, also when the removal failed half
--- way: a server must not start from a partly deleted bundle. The index the server keeps in the
--- JetBrains cache directory is not this plugin's and is left alone.
---@param done? fun(err: string|nil)
function M.uninstall(done)
  if type(done) ~= 'function' then done = nil end
  -- Checked before anything is stopped: an install that finishes later would start a server again.
  if Bundle.installing() then
    local err = 'an install is running; wait for it to finish'
    Util.notify('could not uninstall: ' .. err, vim.log.levels.ERROR)
    if done then done(err) end
    return
  end
  stopped = true

  local function remove()
    local removed, err = Bundle.uninstall()
    if not removed then
      Util.notify('could not uninstall: ' .. err, vim.log.levels.ERROR)
    else
      local forgotten
      forgotten, err = Eula.forget()
      Log.clear()
      -- A later Go buffer should say again that nothing is installed.
      warned = {}
      auto_install_started = false
      if forgotten then
        Util.notify('removed the language server and the license acceptance. Run :GolandInstall to start over.')
      else
        Util.notify('removed the language server, but not the license acceptance: ' .. err, vim.log.levels.ERROR)
      end
    end
    if done then done(err) end
  end

  if has_clients() then
    Lsp.stop(remove)
  else
    Lsp.detach(remove)
  end
end

--- Opens the license agreement and starts the server when it is accepted.
local function open_eula()
  local launcher = M.launcher()
  if not launcher then
    Util.notify('no language server is installed. Run :GolandInstall.', vim.log.levels.ERROR)
    return
  end
  Eula.show(Bundle.server_dir(launcher), M.start)
end

--- Registers the commands, which are the only side effect of the plugin besides the server.
local function create_commands()
  local command = vim.api.nvim_create_user_command

  command('GolandInstall', M.install, { desc = 'Install or update the GoLand language server and restart it' })
  command('GolandStart', M.start, { desc = 'Attach the GoLand clients in this editor' })
  command('GolandStop', M.stop, { desc = 'Detach the GoLand clients from this editor' })
  command('GolandServerStop', M.server_stop, { desc = 'Stop the shared GoLand server; requires an attached client' })
  command('GolandServerRestart', M.server_restart, {
    desc = 'Restart the shared GoLand server; requires an attached client',
  })
  command('GolandUninstall', function(args)
    local question = 'Remove the GoLand language server and the license acceptance?'
    if args.bang or vim.fn.confirm(question, '&Yes\n&No', 2) == 1 then M.uninstall() end
  end, { bang = true, desc = 'Remove the GoLand language server and the license acceptance; ! skips the question' })
  command('GolandLog', Log.show, { desc = 'Show project import and build output of the GoLand language server' })
  command('GolandEula', open_eula, { desc = 'Read and accept the JetBrains license agreement' })
end

--- Starts the client for `buf` when it is a configured filetype.
---@param buf integer
local function start_for_buffer(buf)
  if stopped or Lsp.is_enabled() then return end
  if not vim.api.nvim_buf_is_loaded(buf) then return end
  if vim.tbl_contains(Config.get().filetypes, vim.bo[buf].filetype) then start(true) end
end

--- Watches for configured buffers and for a second Go server on the same buffer.
local function create_autocmds()
  local group = vim.api.nvim_create_augroup('goland.nvim', { clear = true })
  local filetypes = Config.get().filetypes
  if #filetypes > 0 then
    vim.api.nvim_create_autocmd('FileType', {
      group = group,
      pattern = filetypes,
      callback = function(args)
        start_for_buffer(args.buf)
      end,
    })
  end

  -- `setup()` can run after a configured file is already open, e.g. when a plugin manager loads
  -- on `ft`, so start for the buffers that are already there.
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.tbl_contains(filetypes, vim.bo[buf].filetype) then
      start_for_buffer(buf)
      break
    end
  end

  -- Two servers on one buffer answer everything twice, so say so once instead of leaving it a puzzle.
  local warned_about_gopls = false
  vim.api.nvim_create_autocmd('LspAttach', {
    group = group,
    callback = function(args)
      if warned_about_gopls then return end
      local attached = {}
      for _, client in ipairs(vim.lsp.get_clients({ bufnr = args.buf })) do
        attached[client.name] = true
      end
      if attached[Lsp.client_name] and attached.gopls then
        warned_about_gopls = true
        Util.notify('gopls is attached too, so results are duplicated. Disable one of them.', vim.log.levels.WARN)
      end
    end,
  })
end

---@param opts? Goland.Config
function M.setup(opts)
  if vim.fn.has('nvim-0.12') ~= 1 then
    Util.notify('Neovim 0.12 or newer is required', vim.log.levels.ERROR)
    return
  end

  Config.setup(opts)
  create_commands()
  create_autocmds()
end

return M
