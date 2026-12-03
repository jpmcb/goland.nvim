--- Configuration of goland.nvim: the defaults, their validation, and the options `setup()` got.
local M = {}

--- Regions the server understands; `nil` sends none, which lets the server decide.
M.regions = { 'africa', 'americas', 'apac', 'china', 'europe', 'middle_east', 'oceania' }

--- Values of `data_sharing`; `none` keeps the corresponding environment variable unset.
M.data_sharing = { 'full', 'anonymous', 'none' }

---@class Goland.Config
---@field server_path? string a bundle directory or its `bin/intellij-server`
---@field auto_install boolean download on the first configured buffer instead of on `:GolandInstall`
---@field region? 'africa'|'americas'|'apac'|'china'|'europe'|'middle_east'|'oceania'
---@field data_sharing 'full'|'anonymous'|'none' usage statistics sent to JetBrains
---@field jvm_args string[] extra JVM options for the server, e.g. `{ '-Xmx4g' }`
---@field goroot? string Go SDK to analyze with; nil lets the server find `go` on `PATH`
---@field build_tags? string e.g. `'integration,linux'`
---@field build_flags? string[] e.g. `{ '-tags=integration' }`; only `-tags` is read
---@field filetypes string[] buffers the server attaches to
---@field workspace_check boolean warn when a module is not in the active `go.work`
---@field lsp table<string, any> merged over the generated `vim.lsp.config`; `cmd` is rejected

--- A fresh copy of the defaults, so nested tables are never shared between setups.
---@return Goland.Config
function M.defaults()
  return {
    server_path = nil,
    auto_install = false,
    region = nil,
    data_sharing = 'none',
    jvm_args = {},
    goroot = nil,
    build_tags = nil,
    build_flags = nil,
    filetypes = { 'go', 'gomod', 'gowork' },
    workspace_check = true,
    lsp = {},
  }
end

---@type Goland.Config
local options = M.defaults()

---@param value any
---@return boolean
local function is_list_of_strings(value)
  if type(value) ~= 'table' or not vim.islist(value) then return false end
  for _, item in ipairs(value) do
    if type(item) ~= 'string' then return false end
  end
  return true
end

---@param opts Goland.Config
local function validate(opts)
  local function fail(message)
    error('goland.nvim: ' .. message, 0)
  end

  if opts.region ~= nil and not vim.tbl_contains(M.regions, opts.region) then
    fail('region must be one of ' .. table.concat(M.regions, ', '))
  end
  if not vim.tbl_contains(M.data_sharing, opts.data_sharing) then
    fail("data_sharing must be 'full', 'anonymous' or 'none'")
  end
  if opts.server_path ~= nil and type(opts.server_path) ~= 'string' then fail('server_path must be a string') end
  if type(opts.auto_install) ~= 'boolean' then fail('auto_install must be a boolean') end
  if not is_list_of_strings(opts.jvm_args) then fail('jvm_args must be a list of strings') end
  if opts.goroot ~= nil and type(opts.goroot) ~= 'string' then fail('goroot must be a string') end
  if opts.build_tags ~= nil and type(opts.build_tags) ~= 'string' then fail('build_tags must be a string') end
  if opts.build_flags ~= nil and not is_list_of_strings(opts.build_flags) then
    fail('build_flags must be a list of strings')
  end
  if not is_list_of_strings(opts.filetypes) then fail('filetypes must be a list of strings') end
  if type(opts.workspace_check) ~= 'boolean' then fail('workspace_check must be a boolean') end
  if type(opts.lsp) ~= 'table' then fail('lsp must be a table') end
  if opts.lsp.cmd ~= nil then fail('lsp.cmd is not supported; use server_path instead') end
end

--- Merges `opts` over the defaults and validates the result.
---
--- `vim.tbl_deep_extend` replaces lists instead of merging them, so `filetypes` and
--- `lsp.root_markers` keep exactly the value the user passed.
---@param opts? Goland.Config
---@return Goland.Config
function M.setup(opts)
  local merged = vim.tbl_deep_extend('force', M.defaults(), opts or {})
  validate(merged)
  options = merged
  return options
end

--- The current options. Treat them as read-only; use `setup()` to change them.
---@return Goland.Config
function M.get()
  return options
end

return M
