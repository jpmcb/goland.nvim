--- goland.nvim: runs JetBrains' GoLand language server ("Go by GoLand") under Neovim's built-in
--- LSP client.
---
--- `setup()` installs the server when it is missing, asks for the JetBrains license agreement
--- before anything starts, and then hands the actual LSP wiring to `goland.lsp`. The modules keep
--- their concerns apart: this file is the public API and the orchestration.
local Bundle = require('goland.bundle')
local Config = require('goland.config')
local Eula = require('goland.eula')
local Log = require('goland.log')
local Lsp = require('goland.lsp')
local Util = require('goland.util')

local M = {}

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

--- Starts serving Go buffers, installing the server or asking for the agreement first if needed.
function M.start()
  local launcher = M.launcher()
  if not launcher then
    local options = Config.get()
    if options.server_path then
      Util.notify('no executable server at ' .. options.server_path, vim.log.levels.ERROR)
    elseif options.auto_install then
      M.install()
    else
      Util.notify('no language server is installed. Run :GolandInstall.', vim.log.levels.WARN)
    end
    return
  end

  if not Eula.accepted(Bundle.server_dir(launcher)) then
    Util.notify(
      'the server needs you to accept the JetBrains license agreement. Run :GolandEula to read it.',
      vim.log.levels.WARN
    )
    return
  end

  Lsp.start()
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
      M.restart()
    else
      Util.notify(('language server %s is already the latest'):format(installed.version))
      if #vim.lsp.get_clients({ name = Lsp.client_name }) == 0 then M.start() end
    end
    if done then done(err) end
  end)
end

--- Stops this editor's clients and the shared servers behind them, then calls `done`.
---@param done? fun()
function M.stop(done)
  if type(done) ~= 'function' then done = nil end
  Lsp.stop(done)
end

--- Stops the shared server of this project and starts a new one.
function M.restart()
  M.stop(M.start)
end

--- Opens the license agreement and starts the server when it is accepted.
local function open_eula()
  local launcher = M.launcher()
  if not launcher then
    Util.notify('no language server is installed. Run :GolandInstall.', vim.log.levels.WARN)
    return
  end
  Eula.show(Bundle.server_dir(launcher), M.start)
end

--- Registers the commands, which are the only side effect of the plugin besides the server.
local function create_commands()
  local command = vim.api.nvim_create_user_command

  command('GolandInstall', M.install, { desc = 'Install or update the GoLand language server' })
  command('GolandRestart', M.restart, { desc = 'Restart the GoLand language server' })
  command('GolandStop', M.stop, { desc = 'Stop the GoLand language server' })
  command('GolandLog', Log.show, { desc = 'Show project import and build output of the GoLand language server' })
  command('GolandEula', open_eula, { desc = 'Read and accept the JetBrains license agreement' })
end

--- Two servers on one buffer answer everything twice, so say so once instead of leaving it a puzzle.
local function create_autocmds()
  local warned = false
  vim.api.nvim_create_autocmd('LspAttach', {
    group = vim.api.nvim_create_augroup('goland.nvim', { clear = true }),
    callback = function(args)
      if warned then return end
      local attached = {}
      for _, client in ipairs(vim.lsp.get_clients({ bufnr = args.buf })) do
        attached[client.name] = true
      end
      if attached[Lsp.client_name] and attached.gopls then
        warned = true
        Util.notify('gopls is attached too, so results are duplicated. Disable one of them.', vim.log.levels.WARN)
      end
    end,
  })
end

---@param opts? Goland.Config
function M.setup(opts)
  if vim.fn.has('nvim-0.11') ~= 1 then
    Util.notify('Neovim 0.11 or newer is required', vim.log.levels.ERROR)
    return
  end

  Config.setup(opts)
  create_commands()
  create_autocmds()
  M.start()
end

return M
