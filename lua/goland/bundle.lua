--- Finds, downloads and installs the GoLand language server bundle.
---
--- JetBrains does not allow redistributing the server, so nothing is vendored here. The published
--- "Go by GoLand" extension on Open VSX carries a `server-bundle.json` that names the matching
--- server archive on download.jetbrains.com and its SHA-256. Installing therefore means: ask Open
--- VSX for the latest extension of this platform, read that one file out of it, then download,
--- verify and unpack the archive it names. Running it again later is the update path, which the
--- preview needs because each build expires about 30 days after its release.
local M = {}

local uv = vim.uv

local REGISTRY = 'https://open-vsx.org/api/JetBrains/goland-server/%s/latest'
local PROGRESS_INTERVAL_MS = 3000
local BYTES_PER_MB = 1024 * 1024

---@class Goland.Bundle
---@field version string build number of the server, also the directory name
---@field extension_version? string version of the Open VSX extension it came from
---@field url? string where the archive was downloaded from
---@field installed_at integer unix time of the install; 0 when unknown
---@field dir string root of the bundle, the parent of `bin/`
---@field launcher string absolute path to `bin/intellij-server`
---@field fresh? boolean set by `install()` when this run downloaded the build

--- Where everything this plugin downloads lives.
---@return string
function M.root()
  return vim.fs.joinpath(vim.fn.stdpath('data'), 'goland')
end

---@return string
local function servers_dir()
  return vim.fs.joinpath(M.root(), 'servers')
end

---@return string
local function manifest_path()
  return vim.fs.joinpath(M.root(), 'current.json')
end

--- The Open VSX target platform of this machine, such as `darwin-arm64`.
---@return string|nil target, string|nil err
function M.target()
  local uname = uv.os_uname()
  local os_name = ({ Darwin = 'darwin', Linux = 'linux' })[uname.sysname]
  local arch = ({ arm64 = 'arm64', aarch64 = 'arm64', x86_64 = 'x64', amd64 = 'x64' })[uname.machine]
  if not os_name or not arch then return nil, ('unsupported platform %s/%s'):format(uname.sysname, uname.machine) end
  return os_name .. '-' .. arch
end

--- `bin/intellij-server` of a bundle directory.
---@param dir string
---@return string
function M.launcher_in(dir)
  return vim.fs.joinpath(dir, 'bin', 'intellij-server')
end

--- The bundle root that owns a launcher, the value the EULA and manifest live in.
---@param launcher string
---@return string
function M.server_dir(launcher)
  return vim.fs.dirname(vim.fs.dirname(launcher))
end

--- Reads and validates the manifest. Neither a missing file nor malformed JSON is an error: the
--- plugin simply behaves as if nothing were installed.
---@return table|nil
local function read_manifest()
  local file = io.open(manifest_path(), 'r')
  if not file then return nil end
  local content = file:read('*a')
  file:close()
  local ok, manifest = pcall(vim.json.decode, content)
  if not ok or type(manifest) ~= 'table' or type(manifest.version) ~= 'string' then return nil end
  -- The version names a directory, so never let a manifest point outside `servers/`.
  if not manifest.version:match('^[%w._%-]+$') then return nil end
  -- Older or hand-edited manifests may lack a timestamp; report that instead of doing math on nil.
  if type(manifest.installed_at) ~= 'number' then manifest.installed_at = 0 end
  return manifest
end

--- The installed bundle, or nil when none is installed or its launcher is gone.
---@return Goland.Bundle|nil
function M.current()
  local manifest = read_manifest()
  if not manifest then return nil end
  manifest.dir = vim.fs.joinpath(servers_dir(), manifest.version)
  manifest.launcher = M.launcher_in(manifest.dir)
  if vim.fn.executable(manifest.launcher) ~= 1 then return nil end
  return manifest
end

--- The launcher to run: the configured path when there is one, else the downloaded bundle.
---
--- `path` may be a bundle directory or its `bin/intellij-server`.
---@param path? string
---@return string|nil
function M.launcher(path)
  if path then
    path = vim.fs.normalize(path)
    if vim.fn.isdirectory(path) == 1 then path = M.launcher_in(path) end
    return vim.fn.executable(path) == 1 and path or nil
  end
  local current = M.current()
  return current and current.launcher or nil
end

--- The router that shares one server between editors, next to the launcher.
---
--- `INTELLIJ_LSP_ROUTER` overrides it, as in the VS Code extension, which is how a self-built
--- server can pair with its own router.
---@param launcher string
---@return string|nil
function M.router(launcher)
  local override = vim.env.INTELLIJ_LSP_ROUTER
  if override and override ~= '' then
    override = vim.fs.normalize(override)
    if vim.fn.executable(override) == 1 then return override end
  end
  local path = vim.fs.joinpath(vim.fs.dirname(launcher), 'lsp-router')
  return vim.fn.executable(path) == 1 and path or nil
end

--- Decodes a JSON document the plugin depends on, with an error that names the document.
---@param text string
---@param what string
---@return table
local function decode(text, what)
  local ok, value = pcall(vim.json.decode, text)
  if not ok or type(value) ~= 'table' then error(('invalid %s'):format(what), 0) end
  return value
end

--- Runs a command and returns its result, raising on a non-zero exit.
---
--- `vim.system` cannot block, so this yields to the event loop and resumes from the callback.
--- That keeps download progress timers alive. `M.install` runs the whole install in a coroutine
--- and wraps it in `pcall`, so an error raised after the yield still reaches `done`.
---@param cmd string[]
---@return vim.SystemCompleted
local function run(cmd)
  local co = coroutine.running()
  assert(co, 'goland.nvim: bundle commands must run inside a coroutine')
  vim.system(cmd, { text = true }, function(result)
    vim.schedule(function()
      coroutine.resume(co, result)
    end)
  end)
  local result = coroutine.yield()
  if result.code ~= 0 then
    local detail = vim.trim(result.stderr or '')
    local reason = (result.signal or 0) ~= 0 and ('signal %d'):format(result.signal)
      or ('exit code %d'):format(result.code)
    error(('%s failed (%s)%s'):format(cmd[1], reason, detail ~= '' and (': ' .. detail) or ''), 0)
  end
  return result
end

---@param names string[]
---@return string|nil
local function first_executable(names)
  for _, name in ipairs(names) do
    if vim.fn.executable(name) == 1 then return name end
  end
end

---@param path string
---@return string
local function sha256_of(path)
  local tool = first_executable({ 'sha256sum', 'shasum' })
  if not tool then error('neither sha256sum nor shasum is on PATH', 0) end
  local cmd = tool == 'shasum' and { 'shasum', '-a', '256', path } or { 'sha256sum', path }
  return (run(cmd).stdout:match('^(%x+)') or ''):lower()
end

--- A tar that reads zip archives: bsdtar does, GNU tar does not.
---
--- macOS ships bsdtar as `/usr/bin/tar`, but `tar` on PATH can be GNU tar there, as in a Nix
--- shell or with Homebrew's gnu-tar, so the system one is named by its path.
---@return string|nil
local function zip_capable_tar()
  if uv.os_uname().sysname == 'Darwin' and vim.fn.executable('/usr/bin/tar') == 1 then return '/usr/bin/tar' end
  if vim.fn.executable('bsdtar') == 1 then return 'bsdtar' end
end

--- Reads one file out of a zip archive. bsdtar (macOS) reads zip; GNU tar does not, so `unzip`
--- comes first and tar is only the fallback.
---@param archive string
---@param member string
---@return string
local function read_from_zip(archive, member)
  if vim.fn.executable('unzip') == 1 then return run({ 'unzip', '-p', archive, member }).stdout end
  local bsdtar = zip_capable_tar()
  if not bsdtar then error('unzip is not on PATH, so the extension cannot be read', 0) end
  return run({ bsdtar, '-xOf', archive, member }).stdout
end

--- Finds the bundle inside an unpacked archive. Depending on the archive it is either the
--- destination itself or its single top-level directory.
---@param root string
---@return string|nil
local function find_bundle(root)
  if vim.fn.executable(M.launcher_in(root)) == 1 then return root end
  for name, kind in vim.fs.dir(root) do
    local dir = vim.fs.joinpath(root, name)
    if kind == 'directory' and vim.fn.executable(M.launcher_in(dir)) == 1 then return dir end
  end
end

--- Unpacks the server archive into `dest` and returns the bundle directory inside it.
---
--- `.tar.gz` is the Linux distribution and `.sit` the macOS one, which is a zip archive.
---@param archive string
---@param dest string
---@return string
local function extract(archive, dest)
  vim.fn.mkdir(dest, 'p')
  local lower = archive:lower()
  if lower:match('%.tar%.gz$') or lower:match('%.tgz$') then
    run({ 'tar', '-xzf', archive, '-C', dest })
  elseif zip_capable_tar() then
    run({ zip_capable_tar(), '-xf', archive, '-C', dest })
  elseif vim.fn.executable('unzip') == 1 then
    run({ 'unzip', '-q', archive, '-d', dest })
  else
    error('neither bsdtar nor unzip is on PATH, so a .sit archive cannot be unpacked', 0)
  end
  local bundle = find_bundle(dest)
  if not bundle then error('the archive holds no bin/intellij-server', 0) end
  return bundle
end

--- Writes the manifest atomically, so a crash mid-write leaves the previous one intact.
---@param manifest table
local function write_manifest(manifest)
  local path = manifest_path()
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local tmp = path .. '.tmp'
  vim.fn.writefile({ vim.json.encode(manifest) }, tmp)
  local ok, err = uv.fs_rename(tmp, path)
  if not ok then
    vim.fn.delete(tmp)
    error(('could not write %s: %s'):format(path, err or 'rename failed'), 0)
  end
end

---@param report fun(message: string)
---@return Goland.Bundle
local function do_install(report)
  if vim.fn.executable('curl') ~= 1 then error('curl is not on PATH', 0) end
  local target, target_err = M.target()
  if not target then error(target_err, 0) end

  report('looking up the latest Go by GoLand build')
  local listing = decode(run({ 'curl', '-fsSL', REGISTRY:format(target) }).stdout, 'response from Open VSX')
  local vsix_url = listing.files and listing.files.download
  if type(vsix_url) ~= 'string' then error('Open VSX returned no download for ' .. target, 0) end
  if vsix_url:sub(1, 8) ~= 'https://' then error('Open VSX returned a non-HTTPS download', 0) end

  local tmp = vim.fs.joinpath(M.root(), 'tmp-' .. uv.os_getpid())
  vim.fn.delete(tmp, 'rf')
  vim.fn.mkdir(tmp, 'p')
  local ok, result = pcall(function()
    local vsix = vim.fs.joinpath(tmp, 'extension.vsix')
    run({ 'curl', '-fsSL', '-o', vsix, vsix_url })
    local spec = decode(read_from_zip(vsix, 'extension/server-bundle.json'), 'server-bundle.json')
    if type(spec.url) ~= 'string' or type(spec.version) ~= 'string' then
      error('the extension names no server bundle', 0)
    end
    if spec.url:sub(1, 8) ~= 'https://' then error('the extension names a non-HTTPS server archive', 0) end
    if not spec.version:match('^[%w._%-]+$') then error('the extension names an unsafe server version', 0) end
    if type(spec.sha256) ~= 'string' then error('the extension names no SHA-256 for the server archive', 0) end

    local manifest = {
      version = spec.version,
      extension_version = listing.version,
      url = spec.url,
      installed_at = os.time(),
    }
    local dir = vim.fs.joinpath(servers_dir(), spec.version)
    if vim.fn.executable(M.launcher_in(dir)) == 1 then
      -- Already unpacked: keep the original install date so the expiry warning stays honest.
      local previous = M.current()
      if previous and previous.version == spec.version then manifest.installed_at = previous.installed_at end
      write_manifest(manifest)
      return { fresh = false }
    end

    local archive = vim.fs.joinpath(tmp, vim.fs.basename(spec.archiveName or spec.url))
    local timer = assert(uv.new_timer())
    local function report_progress()
      local stat = uv.fs_stat(archive)
      local size = stat and (stat.size / BYTES_PER_MB) or 0
      report(('downloading server %s: %.1f MB'):format(spec.version, size))
    end
    timer:start(0, PROGRESS_INTERVAL_MS, vim.schedule_wrap(report_progress))
    local downloaded, err = pcall(run, { 'curl', '-fsSL', '--retry', '3', '-o', archive, spec.url })
    timer:stop()
    timer:close()
    if not downloaded then error(err, 0) end

    report('verifying checksum')
    local actual = sha256_of(archive)
    if actual ~= spec.sha256:lower() then
      error(('checksum mismatch: expected %s, got %s'):format(spec.sha256, actual), 0)
    end

    report('extracting server')
    local extracted = extract(archive, vim.fs.joinpath(tmp, 'server'))
    vim.fn.mkdir(servers_dir(), 'p')
    vim.fn.delete(dir, 'rf')
    local renamed, rename_err = uv.fs_rename(extracted, dir)
    if not renamed then error(('could not move the server into place: %s'):format(rename_err or 'rename failed'), 0) end
    write_manifest(manifest)
    -- An older build is of no use once a newer one is in place: it has expired or soon will.
    for name in vim.fs.dir(servers_dir()) do
      if name ~= spec.version then vim.fn.delete(vim.fs.joinpath(servers_dir(), name), 'rf') end
    end
    return { fresh = true }
  end)
  vim.fn.delete(tmp, 'rf')
  if not ok then error(result, 0) end

  local current = M.current()
  if not current then error('the installed server has no launcher', 0) end
  current.fresh = result.fresh
  return current
end

local installing = false

--- Removes everything this plugin downloaded: every server build, the manifest and any leftover
--- download. The caller stops the servers first; a running server would lose its files.
---@return boolean
function M.installing()
  return installing
end

---@return boolean ok, string|nil err
function M.uninstall()
  if installing then return false, 'an install is running' end
  local root = M.root()
  -- The directory is deleted recursively, so only ever the one this plugin created.
  if vim.fs.basename(root) ~= 'goland' then return false, 'unexpected data directory ' .. root end
  if not uv.fs_stat(root) then return true end
  if vim.fn.delete(root, 'rf') ~= 0 then return false, 'could not remove ' .. root end
  return true
end

--- Installs the latest published server, or does nothing when it is already installed.
---
--- Only one install runs at a time; a second call reports that instead of racing the first.
---@param report? fun(message: string) progress lines
---@param done? fun(err: string|nil, installed: Goland.Bundle|nil) `installed.fresh` tells if anything was downloaded
function M.install(report, done)
  local progress = type(report) == 'function' and report or function() end
  local finish = type(done) == 'function' and done or nil
  if installing then
    if finish then finish('an install is already running') end
    return
  end
  installing = true
  coroutine.wrap(function()
    local ok, result = pcall(do_install, progress)
    installing = false
    if not finish then return end
    if ok then
      finish(nil, result)
    else
      finish(tostring(result))
    end
  end)()
end

return M
