--- `:checkhealth goland`
local Bundle = require('goland.bundle')
local Config = require('goland.config')
local Eula = require('goland.eula')
local Lsp = require('goland.lsp')

local M = {}

local PREVIEW_LIFETIME_DAYS = 30

---@param name string
---@return boolean
local function executable(name)
  return vim.fn.executable(name) == 1
end

---@param installed Goland.Bundle
local function check_bundle_age(installed)
  local health = vim.health
  local extension = installed.extension_version or '?'
  if installed.installed_at <= 0 then
    return health.info(('build %s (extension %s), install time unknown'):format(installed.version, extension))
  end

  local age = math.max(0, math.floor((os.time() - installed.installed_at) / 86400))
  local line = ('build %s (extension %s), installed %d days ago'):format(installed.version, extension, age)
  if age >= PREVIEW_LIFETIME_DAYS - 5 then
    health.warn(line, { 'Preview builds expire 30 days after their release. Run :GolandInstall to update.' })
  else
    health.ok(line)
  end
end

function M.check()
  local health = vim.health
  local options = Config.get()

  health.start('goland.nvim')
  if vim.fn.has('nvim-0.12') == 1 then
    health.ok('Neovim ' .. tostring(vim.version()))
  else
    health.error('Neovim 0.12 or newer is required')
  end

  local target, target_err = Bundle.target()
  if target then
    health.ok('platform ' .. target)
  else
    health.error(target_err)
  end

  for _, tool in ipairs({ 'curl', 'tar' }) do
    if executable(tool) then
      health.ok(tool .. ' found')
    else
      health.error(tool .. ' is not on PATH; it is needed to install the server')
    end
  end
  if vim.uv.os_uname().sysname == 'Linux' then
    if executable('unzip') then
      health.ok('unzip found')
    else
      health.error('unzip is not on PATH; it is needed to unpack the Linux server archive')
    end
  end
  if executable('sha256sum') or executable('shasum') then
    health.ok('sha256sum or shasum found')
  else
    health.error('neither sha256sum nor shasum is on PATH; one is needed to verify the download')
  end

  if executable('go') then
    health.ok('go found: ' .. vim.fn.exepath('go'))
  elseif options.goroot then
    health.ok('goroot set to ' .. options.goroot)
  else
    health.warn('go is not on PATH, so the server cannot find a Go SDK', { 'Install Go, or set `goroot`.' })
  end

  health.start('goland.nvim: language server')
  local launcher = Bundle.launcher(options.server_path)
  if not launcher then
    health.warn('no language server installed', { 'Run :GolandInstall.' })
    return
  end
  health.ok('launcher ' .. launcher)
  if Bundle.router(launcher) then
    health.ok('lsp-router found: editors on one project share a server')
  else
    health.info('no lsp-router in this bundle: each editor runs its own server')
  end
  if options.server_path then health.info('server_path is set to ' .. options.server_path) end

  local installed = not options.server_path and Bundle.current() or nil
  if installed then check_bundle_age(installed) end

  if Eula.accepted(Bundle.server_dir(launcher)) then
    health.ok('license agreement accepted')
  else
    health.warn('license agreement not accepted, so the server will not start', { 'Run :GolandEula.' })
  end

  local clients = vim.lsp.get_clients({ name = Lsp.client_name })
  if #clients == 0 then health.info('no client running; open a Go file inside a project') end
  for _, client in ipairs(clients) do
    local info = client.server_info or {}
    health.ok(
      ('client %d: %s %s, root %s'):format(client.id, info.name or '?', info.version or '', client.root_dir or '(none)')
    )
  end
  if #vim.lsp.get_clients({ name = 'gopls' }) > 0 then
    health.warn('gopls is running too, so results are duplicated', { 'Disable gopls for Go buffers.' })
  end
end

return M
