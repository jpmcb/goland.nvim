--- Unit tests for the parts of goland.nvim that do not need a server: configuration, the license
--- gate, the bundle layout, the log and the generated LSP config.
---
---   nvim --headless --clean -l test/unit.lua
---
--- Everything happens in a throwaway data and state directory. Exits 0 when every check passed.
local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, 'S').source:sub(2))))
vim.opt.runtimepath:prepend(repo)

local sandbox = vim.fn.tempname() .. '-goland-unit'
vim.fn.mkdir(sandbox, 'p')
vim.env.XDG_DATA_HOME = vim.fs.joinpath(sandbox, 'data')
vim.env.XDG_STATE_HOME = vim.fs.joinpath(sandbox, 'state')
vim.env.INTELLIJ_LSP_ROUTER = nil

local failures = 0

---@param name string
---@param ok boolean
---@param detail? string
local function check(name, ok, detail)
  if not ok then failures = failures + 1 end
  io.stdout:write(ok and 'PASS ' or 'FAIL ', name, not ok and detail and (' - ' .. detail) or '', '\n')
end

---@param name string
---@param actual any
---@param expected any
local function equal(name, actual, expected)
  local ok = vim.deep_equal(actual, expected)
  check(name, ok, ok and nil or ('expected ' .. vim.inspect(expected) .. ', got ' .. vim.inspect(actual)))
end

---@param name string
---@param fn fun()
---@param pattern? string
local function fails(name, fn, pattern)
  local ok, err = pcall(fn)
  err = tostring(err)
  check(name, not ok and (pattern == nil or err:find(pattern, 1, true) ~= nil), err)
end

---@param path string absolute path
---@param content string
local function write(path, content)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local file = assert(io.open(path, 'wb'))
  file:write(content)
  file:close()
  return path
end

local Config = require('goland.config')
local Util = require('goland.util')
local Eula = require('goland.eula')
local Bundle = require('goland.bundle')
local Log = require('goland.log')
local Lsp = require('goland.lsp')
local goland = require('goland')

-- Configuration --------------------------------------------------------------------------------

do
  local defaults = Config.defaults()
  equal('default data sharing is off', defaults.data_sharing, 'none')
  equal('default filetypes', defaults.filetypes, { 'go', 'gomod', 'gowork' })
  equal('default auto install', defaults.auto_install, false)

  local merged = Config.setup({
    filetypes = { 'go' },
    lsp = { root_markers = { 'go.mod' }, on_attach = function() end },
  })
  equal('filetypes replace instead of merging', merged.filetypes, { 'go' })
  equal('lsp root markers replace', merged.lsp.root_markers, { 'go.mod' })
  check('lsp on_attach is kept', type(merged.lsp.on_attach) == 'function')

  fails('unknown region rejected', function()
    Config.setup({ region = 'mars' })
  end, 'region')
  fails('unknown data sharing rejected', function()
    Config.setup({ data_sharing = 'sometimes' })
  end, 'data_sharing')
  fails('filetypes must be a list', function()
    Config.setup({ filetypes = 'go' })
  end, 'filetypes')
  fails('jvm_args must be strings', function()
    Config.setup({ jvm_args = { 1 } })
  end, 'jvm_args')
  fails('lsp must be a table', function()
    Config.setup({ lsp = 'nope' })
  end, 'lsp')
  equal('a failed setup keeps the previous options', Config.get().filetypes, { 'go' })
end

-- Utility --------------------------------------------------------------------------------------

do
  equal('plain shell argument stays plain', Util.shell_quote('-Xmx4g'), '-Xmx4g')
  equal('spaces force quoting', Util.shell_quote('a b'), '"a b"')
  equal('quotes and dollars escape', Util.shell_quote('a"b$c'), '"a\\"b\\$c"')
  Util.copy_to_clipboard(nil)
  check('copy_to_clipboard ignores non-strings', true)
end

-- License agreement ----------------------------------------------------------------------------

do
  local content = 'JetBrains license agreement\nsecond line\n'
  local bundle_dir = vim.fs.joinpath(sandbox, 'bundle')
  write(vim.fs.joinpath(bundle_dir, 'EULA.txt'), content)

  local doc = Eula.read(bundle_dir)
  check('EULA is readable', doc ~= nil)
  equal('EULA path', doc and doc.path, vim.fs.joinpath(bundle_dir, 'EULA.txt'))
  equal('EULA hash', doc and doc.hash, vim.fn.sha256(content):sub(1, 16))

  local accepted, hash = Eula.accepted(bundle_dir)
  check('EULA starts unaccepted', accepted == false and hash == nil)

  local record = vim.fs.joinpath(vim.fn.stdpath('state'), 'goland', 'eula-accepted')
  vim.fn.mkdir(vim.fs.dirname(record), 'p')
  vim.fn.writefile({ doc.hash }, record)
  accepted, hash = Eula.accepted(bundle_dir)
  check('EULA accepted after recording', accepted == true and hash == doc.hash)

  vim.fn.writefile({ 'stale-hash' }, record)
  accepted = Eula.accepted(bundle_dir)
  check('a changed agreement asks again', accepted == false)

  local no_eula = vim.fs.joinpath(sandbox, 'no-eula')
  vim.fn.mkdir(no_eula, 'p')
  accepted, hash = Eula.accepted(no_eula)
  check('bundle without an agreement is startable', accepted == true and hash == nil)
  equal('no agreement means no text', Eula.read(no_eula), nil)
end

-- Bundle layout --------------------------------------------------------------------------------

local installed_dir, installed_launcher

do
  equal('bundle root lives in the data directory', Bundle.root(), vim.fs.joinpath(vim.fn.stdpath('data'), 'goland'))

  local target = Bundle.target()
  check('platform target detected', target ~= nil and target:match('^[a-z0-9]+%-[a-z0-9]+$') ~= nil, target)

  local version = '1.2.3'
  local dir = vim.fs.joinpath(Bundle.root(), 'servers', version)
  local launcher = Bundle.launcher_in(dir)
  write(launcher, '#!/bin/sh\n')
  vim.uv.fs_chmod(launcher, 493) -- 0755

  equal('no router next to the launcher', Bundle.router(launcher), nil)
  local router = write(vim.fs.joinpath(vim.fs.dirname(launcher), 'lsp-router'), '#!/bin/sh\n')
  vim.uv.fs_chmod(router, 493)
  equal('router next to the launcher', Bundle.router(launcher), router)
  local override = write(vim.fs.joinpath(sandbox, 'override-router'), '#!/bin/sh\n')
  vim.uv.fs_chmod(override, 493)
  vim.env.INTELLIJ_LSP_ROUTER = override
  equal('router override', Bundle.router(launcher), override)
  vim.env.INTELLIJ_LSP_ROUTER = write(vim.fs.joinpath(sandbox, 'not-executable'), '')
  equal('router override must be executable', Bundle.router(launcher), router)
  vim.env.INTELLIJ_LSP_ROUTER = nil

  installed_dir, installed_launcher = dir, launcher

  local manifest = vim.fs.joinpath(Bundle.root(), 'current.json')
  vim.fn.mkdir(vim.fs.dirname(manifest), 'p')
  vim.fn.writefile({ vim.json.encode({ version = version, extension_version = '0.0.1' }) }, manifest)

  local current = Bundle.current()
  check('installed bundle is found', current ~= nil)
  equal('bundle launcher', current and current.launcher, launcher)
  equal('bundle directory', current and current.dir, dir)
  equal('missing install time defaults to zero', current and current.installed_at, 0)
  equal('server root of a launcher', Bundle.server_dir(launcher), dir)
  equal('launcher from a bundle directory', Bundle.launcher(dir), launcher)
  equal('launcher from an executable', Bundle.launcher(launcher), launcher)
  equal('launcher from the manifest', Bundle.launcher(nil), launcher)
  equal('missing launcher path', Bundle.launcher(vim.fs.joinpath(sandbox, 'missing')), nil)

  vim.fn.writefile({ 'not json' }, manifest)
  equal('corrupt manifest is ignored', Bundle.current(), nil)

  vim.fn.writefile({ vim.json.encode({ version = 42 }) }, manifest)
  equal('manifest without a version is ignored', Bundle.current(), nil)

  vim.fn.writefile({ vim.json.encode({ version = '../escape', installed_at = 1 }) }, manifest)
  equal('manifest with an unsafe version is ignored', Bundle.current(), nil)

  vim.fn.writefile({ vim.json.encode({ version = '9.9.9', installed_at = 1 }) }, manifest)
  equal('manifest without a launcher is ignored', Bundle.current(), nil)

  local old_path = vim.env.PATH
  vim.env.PATH = vim.fs.joinpath(sandbox, 'empty-bin')
  vim.fn.mkdir(vim.env.PATH, 'p')
  local install_err
  Bundle.install(nil, function(err)
    install_err = err
  end)
  vim.env.PATH = old_path
  equal('install reports a missing curl', install_err, 'curl is not on PATH')
end

-- Log ------------------------------------------------------------------------------------------

do
  Log.append('one\r\ntwo')
  equal('log splits on either line ending', Log.lines(), { 'one', 'two' })
  Log.append(nil)
  Log.append(42)
  equal('log ignores non-strings', Log.lines(), { 'one', 'two' })

  for i = 1, 6000 do
    Log.append('line ' .. i)
  end
  local lines = Log.lines()
  equal('log keeps a bounded history', #lines, 5000)
  equal('log keeps the newest line', lines[#lines], 'line 6000')
end

-- Generated LSP config -------------------------------------------------------------------------

do
  Config.setup({})
  local config = Lsp.config()
  equal('client filetypes', config.filetypes, { 'go', 'gomod', 'gowork' })
  equal('client root markers', config.root_markers, { 'go.work', '.git', 'go.mod' })
  equal('language id for gomod', config.get_language_id(nil, 'gomod'), 'go.mod')
  equal('language id for go', config.get_language_id(nil, 'go'), 'go')
  check('cmd is the spawn function', type(config.cmd) == 'function')
  check('handlers are registered', type(config.handlers['intellij/importLog']) == 'function')
  local build_output = config.handlers['intellij/buildOutput']
  build_output(nil, { buildId = 'build-1', category = 'stdout', line = 'compiling main.go' })
  build_output(nil, { buildId = 'build-1', category = 'stderr', line = 'main.go:3: undefined: missing' })
  build_output(nil, { buildId = 'build-1', category = 'system', line = 'build finished' })
  local log = Log.lines()
  equal('build output appends stdout lines unchanged', log[#log - 2], 'compiling main.go')
  equal('build output marks stderr lines', log[#log - 1], '[stderr] main.go:3: undefined: missing')
  equal('build output marks system lines', log[#log], '[system] build finished')
  check('clipboard capability is announced', config.capabilities.experimental.copyToClipboard == true)
  equal('unset options are omitted from init_options', config.init_options.goSdkRoot, nil)

  Config.setup({
    goroot = '/tmp/go',
    build_tags = 'integration',
    build_flags = { '-tags=integration' },
    lsp = { capabilities = { experimental = { other = true } } },
  })
  config = Lsp.config()
  equal('goSdkRoot is normalized', config.init_options.goSdkRoot, vim.fs.normalize('/tmp/go'))
  equal('build tags reach the server', config.init_options.goBuildTarget.buildTags, 'integration')
  equal('build flags reach the server', config.init_options.goBuildTarget.buildFlags, { '-tags=integration' })
  check('user capabilities are merged', config.capabilities.experimental.copyToClipboard == true)
  check('user capabilities are kept', config.capabilities.experimental.other == true)

  Config.setup({ server_path = installed_dir })
  local copy = goland.options()
  copy.filetypes[1] = 'mutated'
  equal('options returns a copy', goland.options().filetypes[1], 'go')
  equal('launcher follows server_path', goland.launcher(), installed_launcher)
  Config.setup({})
end

-- Startup behavior -----------------------------------------------------------------------------

do
  local notifications = {}
  local original_notify = vim.notify
  vim.notify = function(message, level)
    notifications[#notifications + 1] = { message, level }
  end

  vim.cmd('enew')
  vim.bo.filetype = ''
  goland.setup({ auto_install = false })
  equal('setup does not start or notify', #notifications, 0)

  vim.cmd('enew')
  vim.bo.filetype = 'go'
  equal('a configured buffer asks for the server', #notifications, 1)
  equal('a missing server is an error', notifications[1] and notifications[1][2], vim.log.levels.ERROR)
  check(
    'the missing-server message names the command',
    notifications[1] and notifications[1][1]:find('Run :GolandInstall', 1, true) ~= nil
  )

  vim.cmd('enew')
  vim.bo.filetype = 'gomod'
  equal('the missing-server message appears once per session', #notifications, 1)

  vim.notify = original_notify
end

vim.fn.delete(sandbox, 'rf')
io.stdout:write(failures == 0 and 'ALL UNIT CHECKS PASSED\n' or (failures .. ' UNIT CHECK(S) FAILED\n'))
os.exit(failures == 0 and 0 or 1)
