--- Wiring between Neovim's LSP client and the GoLand server launcher.
---
--- The launch recipe mirrors the VS Code extension:
---
---   bin/lsp-router --server-launcher bin/intellij-server -- --eula <hash>
---
--- `lsp-router` speaks LSP on stdio and attaches to (or starts) one shared server per workspace,
--- which it identifies by the `workspaceId` initialization option. A buffer outside any project
--- gets a private `intellij-server --stdio` instead.
local Bundle = require('goland.bundle')
local Config = require('goland.config')
local Eula = require('goland.eula')
local Log = require('goland.log')
local Util = require('goland.util')

local M = {}

--- The name of the client, and of the `vim.lsp.config()` entry it is built from.
M.client_name = 'goland'

--- The package name of the VS Code extension, which names the workspace for the router.
local PRODUCT = 'goland-server'

--- The server exits with this when its build expired or its license does not cover it.
local LICENSING_EXIT_CODE = 7

--- Inherited values would bypass the options below, and the launcher's debug log would go to
--- stdout, which is the protocol channel.
local CLEARED_ENV = { 'IJ_LAUNCHER_DEBUG', 'INTELLIJ_DATA_SHARING', 'INTELLIJ_REGION' }

--- Values the server uses to pick the build target of the code it analyzes.
local BUILD_TARGET_ENV = { 'GOOS', 'GOARCH', 'CGO_ENABLED', 'GOFLAGS' }

--- The server's own language ids differ from Neovim's filetypes for the module files.
local LANGUAGE_IDS = { gomod = 'go.mod', gowork = 'go.work' }

local STOP_REQUEST_TIMEOUT_MS = 10000
local STOP_TIMEOUT_MS = 30000
local STOP_POLL_INTERVAL_MS = 200

---@param options Goland.Config
---@return table<string, string>
local function server_env(options)
  local env = {}
  if options.region then env.INTELLIJ_REGION = options.region end
  if options.data_sharing ~= 'none' then env.INTELLIJ_DATA_SHARING = options.data_sharing end
  if #options.jvm_args > 0 then
    local extra = table.concat(vim.tbl_map(Util.shell_quote, options.jvm_args), ' ')
    local inherited = vim.env.IJ_JAVA_OPTIONS
    env.IJ_JAVA_OPTIONS = inherited and inherited ~= '' and (inherited .. ' ' .. extra) or extra
  end
  return env
end

--- Runs `fn` with `names` removed from the environment, restoring them afterwards.
---
--- `vim.system` merges `env` over Neovim's own environment and cannot remove a variable, so the
--- ones to drop are unset around the spawn. The spawn is synchronous, so nothing observes the gap.
---@param names string[]
---@param fn fun():any
---@return any
local function without_env(names, fn)
  local hidden = {}
  for _, name in ipairs(names) do
    hidden[name] = vim.env[name]
    vim.env[name] = nil
  end
  local ok, result = pcall(fn)
  for name, value in pairs(hidden) do
    vim.env[name] = value
  end
  if not ok then error(result, 0) end
  return result
end

--- The environment of the current build target, as the server expects it.
---@return table<string, string>
local function client_env()
  local env = vim.empty_dict()
  for _, name in ipairs(BUILD_TARGET_ENV) do
    if vim.env[name] then env[name] = vim.env[name] end
  end
  return env
end

--- `init_options` of the LSP config. Absent options are omitted rather than encoded as null.
---@param options Goland.Config
---@return table
local function initialization_options(options)
  local init = {
    -- Quick-fixes arrive as commands the server performs when asked, instead of precomputed edits.
    lazyIntentions = true,
    importInspectionProfile = true,
    goBuildTarget = {
      buildFlags = options.build_flags,
      buildTags = options.build_tags,
      clientEnv = client_env(),
    },
  }
  if options.goroot then init.goSdkRoot = vim.fs.normalize(options.goroot) end
  return init
end

--- `cmd` of the LSP config: starts the router for a project, or a private server without one.
---@param dispatchers vim.lsp.rpc.Dispatchers
---@param config vim.lsp.ClientConfig
---@return vim.lsp.rpc.PublicClient
local function spawn(dispatchers, config)
  local options = Config.get()
  local launcher = Bundle.launcher(options.server_path)
  if not launcher then error('goland.nvim: no language server is installed', 0) end

  local _, hash = Eula.accepted(Bundle.server_dir(launcher))
  local root_dir = config and config.root_dir
  local router = root_dir and Bundle.router(launcher)
  local argv = router and { router, '--server-launcher', launcher, '--' } or { launcher, '--stdio' }
  if hash then vim.list_extend(argv, { '--eula', hash }) end

  return without_env(CLEARED_ENV, function()
    return vim.lsp.rpc.start(argv, dispatchers, { cwd = root_dir, env = server_env(options) })
  end)
end

--- The markers that find a project root when the file is not part of a dependency.
local DEFAULT_ROOT_MARKERS = { 'go.work', '.git', 'go.mod' }

---@class Goland.GoDirs
---@field GOMODCACHE? string
---@field GOROOT? string

--- The module cache and Go installation, used to tell dependency files from project files.
---@type Goland.GoDirs?
local go_dirs = nil

--- Callbacks waiting for the first `go env` lookup.
---@type fun(dirs: Goland.GoDirs)[]
local go_dirs_waiting = {}

local go_dirs_pending = false

--- The locations `go env` would report when it cannot be run.
---@return Goland.GoDirs
local function fallback_go_dirs()
  local dirs = {}
  local gopath = vim.env.GOPATH
  if not gopath or gopath == '' then gopath = vim.env.HOME and vim.fs.joinpath(vim.env.HOME, 'go') or '' end
  -- GOPATH may be a list; the module cache lives under its first entry.
  local separator = vim.fn.has('win32') == 1 and ';' or ':'
  local first = vim.split(gopath, separator, { plain = true })[1]
  if first and first ~= '' then dirs.GOMODCACHE = vim.fs.joinpath(first, 'pkg', 'mod') end
  if vim.env.GOROOT and vim.env.GOROOT ~= '' then dirs.GOROOT = vim.env.GOROOT end
  return dirs
end

--- The configured SDK replaces the GOROOT of the `go` on PATH, because that is what the server
--- analyzes with.
---@param dirs Goland.GoDirs
---@return Goland.GoDirs
local function with_configured_goroot(dirs)
  local goroot = Config.get().goroot
  if not goroot then return dirs end
  return { GOMODCACHE = dirs.GOMODCACHE, GOROOT = goroot }
end

---@param dirs Goland.GoDirs
local function finish_go_dirs(dirs)
  go_dirs = dirs
  go_dirs_pending = false
  local waiting = go_dirs_waiting
  go_dirs_waiting = {}
  for _, callback in ipairs(waiting) do
    callback(dirs)
  end
end

--- Resolves the Go directories once, off the main loop, then hands them to `callback`.
---@param callback fun(dirs: Goland.GoDirs)
local function when_go_dirs(callback)
  if go_dirs then return callback(go_dirs) end
  go_dirs_waiting[#go_dirs_waiting + 1] = callback
  if go_dirs_pending then return end
  go_dirs_pending = true

  local fallback = fallback_go_dirs()
  local started = pcall(vim.system, { 'go', 'env', '-json', 'GOMODCACHE', 'GOROOT' }, { text = true }, function(result)
    vim.schedule(function()
      local dirs = vim.deepcopy(fallback)
      if result.code == 0 and result.stdout and result.stdout ~= '' then
        local ok, decoded = pcall(vim.json.decode, result.stdout)
        if ok and type(decoded) == 'table' then
          if type(decoded.GOMODCACHE) == 'string' and decoded.GOMODCACHE ~= '' then
            dirs.GOMODCACHE = decoded.GOMODCACHE
          end
          if type(decoded.GOROOT) == 'string' and decoded.GOROOT ~= '' then dirs.GOROOT = decoded.GOROOT end
        end
      end
      finish_go_dirs(dirs)
    end)
  end)
  if not started then vim.schedule(function()
    finish_go_dirs(fallback)
  end) end
end

---@param dir string
---@param path string
---@return boolean
local function is_under(dir, path)
  dir = vim.fs.normalize(dir):gsub('/+$', '')
  local prefix = path:sub(1, #dir + 1)
  return path == dir or prefix == dir .. '/'
end

--- Whether `path` belongs to the module cache or the Go installation rather than a project.
---
--- Both are full of `go.mod` files, so the normal root markers would turn each dependency into a
--- workspace of its own.
---@param path string
---@param dirs? Goland.GoDirs
---@return boolean
function M.is_external(path, dirs)
  if type(path) ~= 'string' or path == '' then return false end
  dirs = dirs or with_configured_goroot(go_dirs or fallback_go_dirs())
  path = vim.fs.normalize(path)
  for _, key in ipairs({ 'GOMODCACHE', 'GOROOT' }) do
    local dir = dirs[key]
    if type(dir) == 'string' and dir ~= '' and is_under(dir, path) then return true end
  end
  return false
end

---@param path string
---@return string
local function real_path(path)
  local resolved = vim.uv.fs_realpath(path)
  return vim.fs.normalize(resolved or path):gsub('/+$', '')
end

--- Whether `module_dir` is missing from the modules `go list -m` reported.
---
--- `go env GOMOD` reports the real path, while an absolute `use` line may go through a symlink.
---@param module_dir string
---@param listed string[]
---@return boolean
function M.workspace_mismatch(module_dir, listed)
  local normalized = real_path(module_dir)
  for _, dir in ipairs(listed) do
    if type(dir) == 'string' and dir ~= '' and real_path(dir) == normalized then return false end
  end
  return true
end

--- Modules whose workspace membership was already checked this session.
---@type table<string, boolean>
local workspace_checked = {}

--- Workspace/module pairs already warned about this session.
---@type table<string, boolean>
local workspace_warned = {}

---@param path string
---@return string
local function short_path(path)
  return vim.fn.fnamemodify(path, ':~')
end

--- Warns when the buffer's module is not one of the modules in the active Go workspace.
---
--- The server roots at a `go.work` and imports the modules listed there. A second checkout of
--- the same module path, such as another git worktree, is not in that list and is silently left
--- unindexed, which looks like unresolved symbols in otherwise valid code.
---@param bufnr integer
function M.check_workspace(bufnr)
  if not Config.get().workspace_check then return end
  local module_dir = vim.fs.root(bufnr, { 'go.mod' })
  if not module_dir or workspace_checked[module_dir] then return end
  workspace_checked[module_dir] = true

  pcall(vim.system, { 'go', 'env', '-json', 'GOWORK', 'GOMOD' }, { cwd = module_dir, text = true }, function(result)
    vim.schedule(function()
      if result.code ~= 0 or not result.stdout or result.stdout == '' then return end
      local ok, env = pcall(vim.json.decode, result.stdout)
      if not ok or type(env) ~= 'table' then return end

      local gowork, gomod = env.GOWORK, env.GOMOD
      if type(gowork) ~= 'string' or gowork == '' or gowork == 'off' then return end
      if type(gomod) ~= 'string' or gomod == '' or gomod == '/dev/null' or gomod == 'NUL' then return end

      local current = vim.fs.dirname(vim.fs.normalize(gomod))
      pcall(
        vim.system,
        { 'go', 'list', '-m', '-f', '{{.Dir}}' },
        { cwd = current, text = true },
        function(listed_result)
          vim.schedule(function()
            if listed_result.code ~= 0 or not listed_result.stdout then return end
            local listed = vim.split(listed_result.stdout, '\n', { trimempty = true })
            if not M.workspace_mismatch(current, listed) then return end

            local key = gowork .. '\0' .. current
            if workspace_warned[key] then return end
            workspace_warned[key] = true
            Util.notify(
              ('this module (%s) is not in the Go workspace %s. The server will index those workspace modules instead: update the workspace or set GOWORK=off.'):format(
                short_path(current),
                short_path(gowork)
              ),
              vim.log.levels.WARN
            )
          end)
        end
      )
    end)
  end)
end

--- The root of a `goland` client already running, preferring the one attached to the alternate
--- buffer and otherwise the newest one.
---@return string?
local function running_root()
  local clients = vim.lsp.get_clients({ name = M.client_name })
  if #clients == 0 then return nil end

  local alternate = vim.fn.bufnr('#')
  local newest = nil
  for _, client in ipairs(clients) do
    if client.root_dir then
      if alternate > 0 and client.attached_buffers[alternate] then return client.root_dir end
      if not newest or client.id > newest.id then newest = client end
    end
  end
  return newest and newest.root_dir
end

--- The root of a loaded buffer that is a project, preferring the alternate buffer and then the
--- most recently used one.
---@param dirs Goland.GoDirs
---@param markers table
---@return string?
local function open_project_root(dirs, markers)
  local filetypes = Config.get().filetypes
  local checked = {}

  ---@param bufnr integer
  ---@return string?
  local function root_of(bufnr)
    if checked[bufnr] then return nil end
    checked[bufnr] = true
    if not vim.api.nvim_buf_is_loaded(bufnr) then return nil end
    local name = vim.api.nvim_buf_get_name(bufnr)
    if name == '' or M.is_external(name, dirs) then return nil end
    if not vim.tbl_contains(filetypes, vim.bo[bufnr].filetype) then return nil end
    return vim.fs.root(bufnr, markers)
  end

  local alternate = vim.fn.bufnr('#')
  local root = alternate > 0 and root_of(alternate) or nil
  if root then return root end

  local candidates = {}
  for _, info in ipairs(vim.fn.getbufinfo({ bufloaded = 1 })) do
    root = root_of(info.bufnr)
    if root then candidates[#candidates + 1] = { root = root, lastused = info.lastused or 0 } end
  end
  table.sort(candidates, function(a, b)
    return a.lastused > b.lastused
  end)
  return candidates[1] and candidates[1].root
end

--- Finds the workspace root, reusing the running server for files outside any project.
---
--- `gd` into a dependency or the standard library opens a buffer under the module cache or
--- `GOROOT`, where a `go.mod` would make Neovim start a second server just for that module. A
--- restart has no client yet, so that case falls back to the root of an open project buffer.
---@param bufnr integer
---@param on_dir fun(root_dir?: string)
function M.root_dir(bufnr, on_dir)
  if not vim.api.nvim_buf_is_valid(bufnr) then return on_dir(nil) end
  local name = vim.api.nvim_buf_get_name(bufnr)
  when_go_dirs(function(resolved)
    local dirs = with_configured_goroot(resolved)
    local markers = Config.get().lsp.root_markers or DEFAULT_ROOT_MARKERS
    if M.is_external(name, dirs) then
      local root = running_root() or open_project_root(dirs, markers)
      if root then return on_dir(root) end
    end
    local root = vim.fs.root(bufnr, markers)
    if root then M.check_workspace(bufnr) end
    on_dir(root)
  end)
end

--- Names the workspace for the router.
---
--- The product suffix keeps it apart from another JetBrains server (Java, Kotlin) that serves the
--- same folder.
---@param params vim.lsp.InitializeParams
---@param config vim.lsp.ClientConfig
local function before_init(params, config)
  if not config.root_dir then return end
  params.initializationOptions = params.initializationOptions or {}
  local root = config.root_dir:gsub('(.)[\\/]+$', '%1')
  params.initializationOptions.workspaceId = root .. '#' .. PRODUCT
end

---@param params table
local function import_log(_, params)
  if type(params) ~= 'table' then return end
  Log.append(params.message)
  if params.failed then
    Util.notify(('%s import failed, see :GolandLog'):format(params.tool or 'project'), vim.log.levels.ERROR)
  end
end

---@class Goland.BuildOutput
---@field buildId string
---@field category 'stdout'|'stderr'|'system'
---@field line string

---@param params Goland.BuildOutput
local function build_output(_, params)
  if type(params) ~= 'table' or type(params.line) ~= 'string' then return end
  -- stdout is the bulk of a build and stays unprefixed; errors and system lines are worth marking.
  local marked = params.category == 'stderr' or params.category == 'system'
  Log.append((marked and ('[' .. params.category .. '] ') or '') .. params.line)
end

---@param params any
local function copy_to_clipboard(_, params)
  if type(params) ~= 'table' then return end
  Util.copy_to_clipboard(params.content)
end

---@type table<string, fun(err: any, params: any)>
local handlers = {
  ['intellij/importLog'] = import_log,
  ['intellij/buildOutput'] = build_output,
  ['intellij/copyToClipboard'] = copy_to_clipboard,
  ['intellij/workspaceImportState'] = function(_, params)
    vim.api.nvim_exec_autocmds('User', { pattern = 'GolandImport', data = params })
  end,
  -- The server sends this repeatedly; the default handler would only fill the LSP log.
  ['intellij/workspaceImportStatus'] = function() end,
}

---@param code integer
local function on_exit(code)
  if code ~= LICENSING_EXIT_CODE then return end
  vim.schedule(function()
    Util.notify(
      'the server stopped over a licensing problem. A preview build expires 30 days after its '
        .. 'release: run :GolandInstall to get the latest one.',
      vim.log.levels.ERROR
    )
  end)
end

--- The complete `vim.lsp.config()` entry, with `options.lsp` merged over it.
---@return vim.lsp.ClientConfig
function M.config()
  local options = Config.get()
  local config = {
    cmd = spawn,
    filetypes = options.filetypes,
    -- The server imports every module under the root, so the root is the checkout rather than
    -- the nearest go.mod, as a folder opened in VS Code would be. Files in the module cache or
    -- GOROOT reuse the running server instead of starting one for the dependency.
    root_dir = M.root_dir,
    get_language_id = function(_, filetype)
      return LANGUAGE_IDS[filetype] or filetype
    end,
    init_options = initialization_options(options),
    capabilities = { experimental = { copyToClipboard = true } },
    before_init = before_init,
    handlers = handlers,
    on_exit = on_exit,
  }

  local merged = vim.tbl_deep_extend('force', config, options.lsp)

  -- Functions replace instead of composing in `tbl_deep_extend`, so chain the callbacks the
  -- plugin depends on. A user callback must not lose the workspace id or the expiry message.
  local user_before_init = options.lsp.before_init
  if type(user_before_init) == 'function' then
    merged.before_init = function(params, client_config)
      before_init(params, client_config)
      user_before_init(params, client_config)
    end
  end

  local user_on_exit = options.lsp.on_exit
  if type(user_on_exit) == 'function' then
    merged.on_exit = function(code, signal, client_id)
      on_exit(code)
      user_on_exit(code, signal, client_id)
    end
  elseif type(user_on_exit) == 'table' and vim.islist(user_on_exit) then
    merged.on_exit = vim.list_extend({ on_exit }, user_on_exit)
  end

  local user_get_language_id = options.lsp.get_language_id
  if type(user_get_language_id) == 'function' then
    merged.get_language_id = function(bufnr, filetype)
      -- The server's ids for module files replace Neovim's filetypes, a user mapping keeps the rest.
      return LANGUAGE_IDS[filetype] or user_get_language_id(bufnr, filetype) or filetype
    end
  end

  return merged
end

--- Tracks whether this module enabled the config.
local enabled = false

--- Whether this module enabled the config.
---@return boolean
function M.is_enabled()
  return enabled
end

--- Registers the config and enables the client for configured buffers.
function M.start()
  vim.lsp.config(M.client_name, M.config())
  if enabled then return end

  vim.lsp.enable(M.client_name)
  enabled = true
end

---@param pid integer
---@return boolean
local function is_alive(pid)
  local ok, _, err = vim.uv.kill(pid, 0)
  return ok == 0 or (err ~= nil and err ~= 'ESRCH')
end

--- Waits until every server pid is gone, then calls `done`. Polling stops at `STOP_TIMEOUT_MS`.
---@param pids integer[]
---@param done fun()
local function wait_for_exit(pids, done)
  if #pids == 0 then return done() end
  local deadline = vim.uv.now() + STOP_TIMEOUT_MS
  local timer = assert(vim.uv.new_timer())
  timer:start(
    STOP_POLL_INTERVAL_MS,
    STOP_POLL_INTERVAL_MS,
    vim.schedule_wrap(function()
      for index = #pids, 1, -1 do
        if not is_alive(pids[index]) then table.remove(pids, index) end
      end
      if #pids > 0 and vim.uv.now() < deadline then return end
      timer:stop()
      timer:close()
      done()
    end)
  )
end

--- Stops this editor's clients and disables the config, leaving the shared servers running.
---
--- The client processes end, but the daemon the router started keeps serving other editors and
--- holding the workspace index. This is the default `:GolandStop`.
---@param done? fun()
function M.detach(done)
  vim.lsp.enable(M.client_name, false)
  enabled = false
  if not done then return end

  local deadline = vim.uv.now() + STOP_TIMEOUT_MS
  local function check()
    if #vim.lsp.get_clients({ name = M.client_name }) == 0 or vim.uv.now() >= deadline then return done() end
    vim.defer_fn(check, STOP_POLL_INTERVAL_MS)
  end
  check()
end

--- Stops the shared servers, then this editor's clients, and calls `done`.
---
--- `intellij/stopServer` ends the daemon for every editor on the workspace and answers with its
--- pid, whose exit is awaited so a new server can take the index. This is what the `Server`
--- commands and `:GolandInstall` use.
---@param done? fun()
function M.stop(done)
  local clients = vim.lsp.get_clients({ name = M.client_name })
  local pids = {}
  local pending = #clients
  local finished = false

  local function wait()
    -- Only now: disabling stops the clients, and they had to carry the stop request first.
    vim.lsp.enable(M.client_name, false)
    enabled = false
    wait_for_exit(pids, function()
      if finished then return end
      finished = true
      if done then done() end
    end)
  end

  local function client_done(pid)
    if type(pid) == 'number' and pid > 0 then pids[#pids + 1] = pid end
    pending = pending - 1
    if pending == 0 then wait() end
  end

  if pending == 0 then return wait() end
  for _, client in ipairs(clients) do
    local answered = false
    local function finish(pid)
      if answered then return end
      answered = true
      pcall(client.stop, client)
      client_done(pid)
    end
    local sent = client.initialized
      and client:request('intellij/stopServer', nil, function(_, result)
        finish(type(result) == 'table' and result.pid or nil)
      end)
    if sent then
      vim.defer_fn(finish, STOP_REQUEST_TIMEOUT_MS)
    else
      finish()
    end
  end
end

return M
