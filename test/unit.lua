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
  equal('default workspace check', defaults.workspace_check, true)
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
  fails('workspace_check must be a boolean', function()
    Config.setup({ workspace_check = 'yes' })
  end, 'workspace_check')
  fails('lsp.cmd is rejected', function()
    Config.setup({ lsp = { cmd = { 'goland' } } })
  end, 'server_path')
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
  check('root_dir finds the workspace', type(config.root_dir) == 'function')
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

  local before_init_calls = 0
  local before_init_params
  local on_exit_code
  Config.setup({
    lsp = {
      before_init = function(params)
        before_init_calls = before_init_calls + 1
        before_init_params = params
      end,
      on_exit = function(code)
        on_exit_code = code
      end,
    },
  })
  config = Lsp.config()
  local params = {}
  config.before_init(params, { root_dir = '/tmp/project/' })
  equal('a user before_init runs once', before_init_calls, 1)
  check('a user before_init sees the same params', before_init_params == params)
  equal(
    'a user before_init keeps the workspace id',
    params.initializationOptions.workspaceId,
    '/tmp/project#goland-server'
  )

  local notifications = {}
  local original_notify = vim.notify
  vim.notify = function(message, level)
    notifications[#notifications + 1] = { message, level }
  end
  config.on_exit(7)
  vim.wait(1000, function()
    return #notifications > 0
  end)
  vim.notify = original_notify
  equal('a user on_exit runs', on_exit_code, 7)
  check('the plugin on_exit still warns', #notifications == 1 and notifications[1][2] == vim.log.levels.ERROR)

  Config.setup({ lsp = {
    get_language_id = function(_, filetype)
      return 'user-' .. filetype
    end,
  } })
  config = Lsp.config()
  equal('a user language id is used for go', config.get_language_id(nil, 'go'), 'user-go')
  equal('the plugin language id for gomod is kept', config.get_language_id(nil, 'gomod'), 'go.mod')

  Config.setup({ server_path = installed_dir })
  local copy = goland.options()
  copy.filetypes[1] = 'mutated'
  equal('options returns a copy', goland.options().filetypes[1], 'go')
  equal('launcher follows server_path', goland.launcher(), installed_launcher)
  Config.setup({})
end

-- Workspace roots ------------------------------------------------------------------------------

do
  local dirs = { GOMODCACHE = '/home/me/go/pkg/mod', GOROOT = '/usr/local/go' }
  check('a module cache root is external', Lsp.is_external(dirs.GOMODCACHE, dirs))
  check('a dependency file is external', Lsp.is_external(dirs.GOMODCACHE .. '/github.com/x/y@v1/file.go', dirs))
  check('the standard library is external', Lsp.is_external('/usr/local/go/src/fmt/print.go', dirs))
  check('GOROOT alone is enough', Lsp.is_external('/usr/local/go/src/fmt/print.go', { GOROOT = '/usr/local/go' }))
  check('a project file is not external', not Lsp.is_external('/home/me/src/app/main.go', dirs))
  check('a path with the same prefix is not external', not Lsp.is_external('/home/me/go/pkg/module/main.go', dirs))
  check(
    'a trailing separator is ignored',
    Lsp.is_external('/usr/local/go/src/fmt/print.go', { GOROOT = '/usr/local/go/' })
  )
  check('missing directories match nothing', not Lsp.is_external('/home/me/src/app/main.go', {}))
  check('an empty path is not external', not Lsp.is_external('', dirs))

  local project_path = vim.fs.joinpath(sandbox, 'project')
  vim.fn.mkdir(vim.fs.joinpath(project_path, '.git'), 'p')
  write(vim.fs.joinpath(project_path, 'main.go'), 'package main\n')
  local project = vim.fs.normalize(vim.fn.resolve(project_path))

  local sdk_path = vim.fs.joinpath(sandbox, 'sdk')
  write(vim.fs.joinpath(sdk_path, 'src', 'go.mod'), 'module std\n')
  local sdk = vim.fs.normalize(vim.fn.resolve(sdk_path))
  local sdk_src = vim.fs.joinpath(sdk, 'src')
  local dependency = write(vim.fs.joinpath(sdk_src, 'fmt', 'print.go'), 'package fmt\n')

  ---@param path string
  ---@return integer
  local function go_buffer(path)
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.bo[buf].filetype = 'go'
    return buf
  end

  ---@param bufnr integer
  ---@return string?
  local function resolve_root(bufnr)
    local done, root = false, nil
    Lsp.root_dir(bufnr, function(value)
      root = value
      done = true
    end)
    vim.wait(5000, function()
      return done
    end)
    return root
  end

  local main_buf = go_buffer(vim.fs.joinpath(project, 'main.go'))
  local dependency_buf = go_buffer(dependency)
  vim.api.nvim_set_current_buf(main_buf)
  vim.api.nvim_set_current_buf(dependency_buf)

  local original_get_clients = vim.lsp.get_clients
  vim.lsp.get_clients = function()
    return {}
  end
  Config.setup({})
  equal('an unconfigured SDK path keeps its own root', resolve_root(dependency_buf), vim.fs.normalize(sdk_src))
  Config.setup({ goroot = sdk })
  equal(
    'a configured goroot reuses the open project without a client',
    resolve_root(dependency_buf),
    vim.fs.normalize(project)
  )
  vim.lsp.get_clients = original_get_clients

  local alternate_client = { id = 1, root_dir = '/client-alternate', attached_buffers = { [main_buf] = 'go' } }
  local newest_client = { id = 9, root_dir = '/client-newest', attached_buffers = {} }
  vim.lsp.get_clients = function()
    return { alternate_client, newest_client }
  end
  equal('the alternate buffer client wins', resolve_root(dependency_buf), '/client-alternate')
  local older_client = { id = 3, root_dir = '/client-older', attached_buffers = {} }
  vim.lsp.get_clients = function()
    return { newest_client, older_client }
  end
  equal('the newest client is the fallback', resolve_root(dependency_buf), '/client-newest')
  vim.lsp.get_clients = original_get_clients

  Config.setup({})
  for _, buf in ipairs({ main_buf, dependency_buf }) do
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
end

-- Workspace membership -------------------------------------------------------------------------

do
  check('a listed module is in the workspace', not Lsp.workspace_mismatch('/src/naja', { '/src/naja', '/src/gpflag' }))
  check('an unlisted module is outside the workspace', Lsp.workspace_mismatch('/src/main', { '/src/flag-precedence' }))
  check('workspace comparisons ignore a trailing slash', not Lsp.workspace_mismatch('/src/naja/', { '/src/naja' }))

  local original_system = vim.system
  local original_notify = vim.notify
  local buffers = {}

  ---@param name string
  ---@return string module
  ---@return integer buf
  local function module_buffer(name)
    local module = vim.fs.joinpath(sandbox, name)
    write(vim.fs.joinpath(module, 'go.mod'), 'module example.com/' .. name .. '\n')
    local buf = vim.fn.bufadd(write(vim.fs.joinpath(module, 'main.go'), 'package main\n'))
    vim.fn.bufload(buf)
    vim.bo[buf].filetype = 'go'
    buffers[#buffers + 1] = buf
    return module, buf
  end

  ---@param gowork string
  ---@param gomod string
  ---@return table
  local function env_ok(gowork, gomod)
    return { code = 0, stdout = vim.json.encode({ GOWORK = gowork, GOMOD = gomod }) }
  end

  ---@param dirs string[]
  ---@return table
  local function list_ok(dirs)
    return { code = 0, stdout = table.concat(dirs, '\n') .. '\n' }
  end

  ---@param buf integer
  ---@param env table
  ---@param listed table
  ---@return table[]
  local function run_check(buf, env, listed)
    local messages = {}
    vim.notify = function(message, level)
      messages[#messages + 1] = { message, level }
    end
    vim.system = function(cmd, _, callback)
      callback(cmd[2] == 'env' and env or listed)
      return {}
    end
    Lsp.check_workspace(buf)
    vim.wait(100, function()
      return false
    end)
    return messages
  end

  local warning_module, warning_buf = module_buffer('workspace-warning')
  local warning_env = env_ok('/workspace/go.work', vim.fs.joinpath(warning_module, 'go.mod'))
  local warning_list = list_ok({ '/workspace/other' })
  local messages = run_check(warning_buf, warning_env, warning_list)
  equal('a module outside the workspace warns', #messages, 1)
  equal('the workspace warning is a warning', messages[1] and messages[1][2], vim.log.levels.WARN)
  check(
    'the workspace warning names the workspace',
    messages[1] and messages[1][1]:find('/workspace/go.work', 1, true) ~= nil
  )
  equal('a workspace mismatch warns once', #run_check(warning_buf, warning_env, warning_list), 0)

  local member_module, member_buf = module_buffer('workspace-member')
  equal(
    'a listed module does not warn',
    #run_check(
      member_buf,
      env_ok('/workspace/go.work', vim.fs.joinpath(member_module, 'go.mod')),
      list_ok({
        member_module,
        '/workspace/other',
      })
    ),
    0
  )

  local symlink_module, symlink_buf = module_buffer('workspace-symlink')
  local linked = vim.fs.joinpath(sandbox, 'workspace-link')
  check('a symlink was created for the workspace test', vim.uv.fs_symlink(symlink_module, linked) ~= nil)
  equal(
    'a symlinked workspace member does not warn',
    #run_check(
      symlink_buf,
      env_ok('/workspace/go.work', vim.fs.joinpath(symlink_module, 'go.mod')),
      list_ok({ linked })
    ),
    0
  )

  local off_module, off_buf = module_buffer('workspace-off')
  equal(
    'GOWORK=off does not warn',
    #run_check(off_buf, env_ok('off', vim.fs.joinpath(off_module, 'go.mod')), list_ok({ '/workspace/other' })),
    0
  )

  local _, failed_buf = module_buffer('workspace-env-failed')
  equal('a go env failure does not warn', #run_check(failed_buf, { code = 1, stdout = '' }, list_ok({})), 0)

  local list_failed_module, list_failed_buf = module_buffer('workspace-list-failed')
  equal(
    'a go list failure does not warn',
    #run_check(
      list_failed_buf,
      env_ok('/workspace/go.work', vim.fs.joinpath(list_failed_module, 'go.mod')),
      { code = 1, stdout = '' }
    ),
    0
  )

  Config.setup({ workspace_check = false })
  local disabled_module, disabled_buf = module_buffer('workspace-disabled')
  equal(
    'workspace_check=false does not warn',
    #run_check(
      disabled_buf,
      env_ok('/workspace/go.work', vim.fs.joinpath(disabled_module, 'go.mod')),
      list_ok({ '/workspace/other' })
    ),
    0
  )
  Config.setup({})

  vim.system = original_system
  vim.notify = original_notify
  for _, buf in ipairs(buffers) do
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
end

-- Startup behavior -----------------------------------------------------------------------------

do
  local original_notify = vim.notify

  local function capture_notifications()
    local notifications = {}
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message, level }
    end
    return notifications, function()
      vim.notify = original_notify
    end
  end

  local function reset_buffers()
    vim.cmd('enew')
    local keep = vim.api.nvim_get_current_buf()
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if buf ~= keep and vim.api.nvim_buf_is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
    end
    vim.bo.filetype = ''
  end

  local function clear_autocmds()
    vim.api.nvim_create_augroup('goland.nvim', { clear = true })
  end

  local function fresh_goland()
    package.loaded['goland'] = nil
    goland = require('goland')
    return goland
  end

  local function set_fake_eula(accepted)
    local text = 'test agreement\n'
    write(vim.fs.joinpath(installed_dir, 'EULA.txt'), text)
    local record = vim.fs.joinpath(vim.fn.stdpath('state'), 'goland', 'eula-accepted')
    vim.fn.mkdir(vim.fs.dirname(record), 'p')
    vim.fn.writefile({ accepted and vim.fn.sha256(text):sub(1, 16) or 'not-the-hash' }, record)
  end

  -- Missing server: quiet setup, one warning for buffers, explicit start still speaks.
  reset_buffers()
  clear_autocmds()
  local notifications, restore = capture_notifications()
  fresh_goland().setup({ auto_install = false })
  equal('setup does not start or notify', #notifications, 0)

  vim.cmd('enew')
  vim.bo.filetype = 'go'
  equal('a configured buffer asks for the server', #notifications, 1)
  equal('a missing server warns on a buffer', notifications[1] and notifications[1][2], vim.log.levels.WARN)
  check(
    'the missing-server message names the command',
    notifications[1] and notifications[1][1]:find('Run :GolandInstall', 1, true) ~= nil
  )

  vim.cmd('enew')
  vim.bo.filetype = 'gomod'
  equal('the missing-server message appears once per session', #notifications, 1)

  goland.start()
  equal('an explicit start is not once-only', #notifications, 2)
  equal('an explicit start reports an error', notifications[2] and notifications[2][2], vim.log.levels.ERROR)
  restore()

  -- setup() with a configured buffer already open.
  reset_buffers()
  clear_autocmds()
  vim.bo.filetype = 'go'
  notifications, restore = capture_notifications()
  fresh_goland().setup({ auto_install = false })
  equal('setup starts for an already open configured buffer', #notifications, 1)
  equal('the existing-buffer message is a warning', notifications[1] and notifications[1][2], vim.log.levels.WARN)
  restore()

  -- Unaccepted agreement: once for buffer events, again for an explicit start.
  reset_buffers()
  clear_autocmds()
  set_fake_eula(false)
  notifications, restore = capture_notifications()
  fresh_goland().setup({ server_path = installed_dir, auto_install = false })
  equal('setup with an unaccepted agreement is quiet', #notifications, 0)

  vim.cmd('enew')
  vim.bo.filetype = 'go'
  equal('an unaccepted agreement warns', #notifications, 1)
  equal('the agreement warning is a warning', notifications[1] and notifications[1][2], vim.log.levels.WARN)
  check(
    'the agreement warning names :GolandEula',
    notifications[1] and notifications[1][1]:find(':GolandEula', 1, true) ~= nil
  )

  vim.cmd('enew')
  vim.bo.filetype = 'gomod'
  equal('the agreement warning appears once per session', #notifications, 1)

  goland.start()
  equal('an explicit start repeats the agreement warning', #notifications, 2)
  restore()

  -- auto_install starts exactly one download, on the first configured buffer.
  reset_buffers()
  clear_autocmds()
  local bundle = require('goland.bundle')
  local original_install = bundle.install
  local installs = 0
  bundle.install = function(_, done)
    installs = installs + 1
    if done then done(nil, { version = 'test', fresh = false }) end
  end
  notifications, restore = capture_notifications()
  fresh_goland().setup({ auto_install = true })
  equal('auto install does not run at setup', installs, 0)

  vim.cmd('enew')
  vim.bo.filetype = 'go'
  equal('auto install runs on the first configured buffer', installs, 1)

  vim.cmd('enew')
  vim.bo.filetype = 'gomod'
  equal('auto install runs once per session', installs, 1)

  local original_server_restart = goland.server_restart
  local original_get_clients = vim.lsp.get_clients
  local shared_restarts = 0
  goland.server_restart = function()
    shared_restarts = shared_restarts + 1
  end
  vim.lsp.get_clients = function(filter)
    if filter and filter.name == 'goland' then return { {} } end
    return original_get_clients(filter)
  end
  bundle.install = function(_, done)
    if done then done(nil, { version = 'new', fresh = true }) end
  end
  goland.install()
  equal('a fresh install restarts the shared server when attached', shared_restarts, 1)
  goland.server_restart = original_server_restart
  vim.lsp.get_clients = original_get_clients
  restore()
  bundle.install = original_install

  -- Once the client is enabled, later buffers do not re-resolve the launcher.
  reset_buffers()
  clear_autocmds()
  fresh_goland().setup({ auto_install = false })
  local original_launcher = goland.launcher
  local launcher_calls = 0
  goland.launcher = function()
    launcher_calls = launcher_calls + 1
    return original_launcher()
  end
  local original_is_enabled = Lsp.is_enabled
  Lsp.is_enabled = function()
    return true
  end
  vim.cmd('enew')
  vim.bo.filetype = 'go'
  equal('an enabled client skips launcher resolution for new buffers', launcher_calls, 0)
  Lsp.is_enabled = original_is_enabled
  goland.launcher = original_launcher

  -- Stop detaches; server commands require an attached client.
  reset_buffers()
  clear_autocmds()
  set_fake_eula(true)
  local original_start, original_detach, original_stop = Lsp.start, Lsp.detach, Lsp.stop
  local original_clients = vim.lsp.get_clients
  local attached = false
  local starts, detaches, forces = 0, 0, 0
  Lsp.start = function()
    starts = starts + 1
  end
  Lsp.detach = function(done)
    detaches = detaches + 1
    if done then vim.defer_fn(done, 50) end
  end
  Lsp.stop = function(done)
    forces = forces + 1
    if done then vim.defer_fn(done, 50) end
  end
  vim.lsp.get_clients = function(filter)
    if filter and filter.name == 'goland' then return attached and { {} } or {} end
    return original_clients(filter)
  end
  notifications, restore = capture_notifications()
  fresh_goland().setup({ server_path = installed_dir, auto_install = false })
  equal('the stop probe starts quiet', #notifications, 0)

  vim.cmd('GolandStop')
  equal('GolandStop detaches this editor', detaches, 1)
  equal('GolandStop leaves the shared server alone', forces, 0)
  vim.cmd('enew')
  vim.bo.filetype = 'go'
  equal('a stopped plugin ignores a configured buffer', starts, 0)

  vim.cmd('GolandServerStop')
  equal('GolandServerStop warns when detached', #notifications, 1)
  equal('GolandServerStop leaves the server alone when detached', forces, 0)

  vim.cmd('GolandServerRestart')
  equal('GolandServerRestart warns when detached', #notifications, 2)
  equal('GolandServerRestart leaves the server alone when detached', forces, 0)
  check(
    'the detached warning names :GolandStart',
    notifications[2] and notifications[2][1]:find(':GolandStart', 1, true) ~= nil
  )

  attached = true
  vim.cmd('GolandStart')
  equal(':GolandStart clears the stop', starts, 1)

  vim.cmd('GolandServerRestart')
  equal('GolandServerRestart stops the shared server', forces, 1)
  vim.cmd('enew')
  vim.bo.filetype = 'go'
  equal('GolandServerRestart does not start before the shared server exits', starts, 1)
  vim.wait(1000, function()
    return starts == 2
  end, 20)
  equal('GolandServerRestart starts after the shared server exits', starts, 2)

  vim.cmd('GolandServerStop')
  equal('GolandServerStop stops the shared server when attached', forces, 2)
  restore()
  Lsp.start, Lsp.detach, Lsp.stop = original_start, original_detach, original_stop
  vim.lsp.get_clients = original_clients
end

-- Uninstall ------------------------------------------------------------------------------------

do
  local data_root = Bundle.root()
  local state_dir = vim.fs.joinpath(vim.fn.stdpath('state'), 'goland')
  local record = vim.fs.joinpath(state_dir, 'eula-accepted')
  local manifest = vim.fs.joinpath(data_root, 'current.json')
  local leftover = vim.fs.joinpath(data_root, 'tmp-1', 'server.zip')

  local function seed()
    write(vim.fs.joinpath(installed_dir, 'EULA.txt'), 'test agreement\n')
    write(installed_launcher, '#!/bin/sh\n')
    vim.uv.fs_chmod(installed_launcher, 493)
    write(manifest, vim.json.encode({ version = '1.2.3', installed_at = 1 }))
    write(leftover, 'partial download')
    write(record, vim.fn.sha256('test agreement\n'):sub(1, 16) .. '\n')
  end

  local original_start, original_detach, original_stop = Lsp.start, Lsp.detach, Lsp.stop
  local original_clients, original_notify = vim.lsp.get_clients, vim.notify
  local attached = false
  local starts, detaches, server_stops = 0, 0, 0
  local notifications = {}
  Lsp.start = function()
    starts = starts + 1
  end
  Lsp.detach = function(done)
    detaches = detaches + 1
    if done then done() end
  end
  Lsp.stop = function(done)
    server_stops = server_stops + 1
    if done then done() end
  end
  vim.lsp.get_clients = function(filter)
    if filter and filter.name == 'goland' then return attached and { {} } or {} end
    return original_clients(filter)
  end
  vim.notify = function(message, level)
    notifications[#notifications + 1] = { message, level }
  end

  vim.cmd('enew')
  vim.api.nvim_create_augroup('goland.nvim', { clear = true })
  package.loaded['goland'] = nil
  goland = require('goland')
  goland.setup({})

  -- Detached: nothing to stop, everything removed.
  seed()
  check('the seeded server is found', goland.launcher() ~= nil)
  local uninstall_err = 'not called'
  goland.uninstall(function(err)
    uninstall_err = err
  end)
  equal('uninstall reports no error', uninstall_err, nil)
  equal('uninstall detaches when no client is attached', { detaches, server_stops }, { 1, 0 })
  equal('uninstall removes the data directory', vim.uv.fs_stat(data_root), nil)
  equal('uninstall removes the license acceptance', vim.uv.fs_stat(state_dir), nil)
  equal('no launcher is left after uninstall', goland.launcher(), nil)

  notifications = {}
  vim.cmd('enew')
  vim.bo.filetype = 'go'
  equal('a Go buffer after uninstall neither starts nor nags', { starts, #notifications }, { 0, 0 })

  goland.start()
  check(
    'an explicit start after uninstall asks for :GolandInstall',
    notifications[1] ~= nil and notifications[1][1]:find(':GolandInstall', 1, true) ~= nil
  )

  -- Attached: the shared servers are stopped before their files go.
  seed()
  attached = true
  vim.cmd('GolandUninstall!')
  equal('GolandUninstall! stops the shared servers when attached', server_stops, 1)
  equal('GolandUninstall! removes the data directory', vim.uv.fs_stat(data_root), nil)
  attached = false

  -- Uninstalling twice is not an error.
  uninstall_err = 'not called'
  goland.uninstall(function(err)
    uninstall_err = err
  end)
  equal('uninstalling with nothing installed succeeds', uninstall_err, nil)

  -- Without the bang the command asks, and "No" keeps everything.
  seed()
  local original_confirm = vim.fn.confirm
  local asked = 0
  vim.fn.confirm = function()
    asked = asked + 1
    return 2
  end
  vim.cmd('GolandUninstall')
  equal('GolandUninstall asks first', asked, 1)
  check('declining keeps the server', vim.uv.fs_stat(data_root) ~= nil)
  check('declining keeps the license acceptance', vim.uv.fs_stat(record) ~= nil)
  vim.fn.confirm = function()
    asked = asked + 1
    return 1
  end
  vim.cmd('GolandUninstall')
  equal('confirming removes the server', vim.uv.fs_stat(data_root), nil)
  vim.fn.confirm = original_confirm

  -- A running install blocks it before anything is stopped.
  seed()
  Log.append('old output')
  local original_installing, original_bundle_uninstall = Bundle.installing, Bundle.uninstall
  local stops_before = detaches + server_stops
  Bundle.installing = function()
    return true
  end
  goland.uninstall(function(err)
    uninstall_err = err
  end)
  check('uninstall refuses during an install', type(uninstall_err) == 'string' and uninstall_err:find('install') ~= nil)
  equal('a refused uninstall stops nothing', detaches + server_stops, stops_before)
  check('a refused uninstall keeps the server', vim.uv.fs_stat(data_root) ~= nil)
  Bundle.installing = original_installing

  -- A failed removal is reported and keeps the acceptance and the log.
  Bundle.uninstall = function()
    return false, 'disk says no'
  end
  notifications = {}
  goland.uninstall(function(err)
    uninstall_err = err
  end)
  equal('a failed removal reaches the callback', uninstall_err, 'disk says no')
  equal('a failed removal is an error', notifications[1] and notifications[1][2], vim.log.levels.ERROR)
  check('a failed removal keeps the license acceptance', vim.uv.fs_stat(record) ~= nil)
  check('a failed removal keeps the log', #Log.lines() > 0)
  Bundle.uninstall = original_bundle_uninstall

  -- Other files in the state directory are not this plugin's to delete.
  local neighbour = write(vim.fs.joinpath(state_dir, 'other'), 'x')
  goland.uninstall()
  equal('uninstall clears the log', Log.lines(), {})
  equal('uninstall removes only the acceptance record', vim.uv.fs_stat(record), nil)
  check('uninstall leaves other state files', vim.uv.fs_stat(neighbour) ~= nil)

  Lsp.start, Lsp.detach, Lsp.stop = original_start, original_detach, original_stop
  vim.lsp.get_clients, vim.notify = original_clients, original_notify
end

vim.fn.delete(sandbox, 'rf')
io.stdout:write(failures == 0 and 'ALL UNIT CHECKS PASSED\n' or (failures .. ' UNIT CHECK(S) FAILED\n'))
os.exit(failures == 0 and 0 or 1)
