--- End-to-end smoke test: starts the real server on a throwaway Go module and checks that the
--- everyday LSP requests answer.
---
---   nvim --headless --clean -l test/smoke.lua
---
--- The JetBrains license agreement must already be accepted: run `:GolandEula` in Neovim once.
--- GOLAND_SERVER_PATH points at an unpacked bundle to skip the download. Exits 0 when every check
--- passed.
local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, 'S').source:sub(2))))
vim.opt.runtimepath:prepend(repo)
vim.cmd('filetype plugin on')

local function say(...)
  io.stdout:write(table.concat({ ... }, ' '), '\n')
end

local failures = 0
local function check(name, ok, detail)
  if not ok then failures = failures + 1 end
  say(ok and 'PASS' or 'FAIL', name, detail and ('- ' .. detail) or '')
end

local function finish()
  local stopped = false
  require('goland').server_stop(function()
    stopped = true
  end)
  vim.wait(40000, function()
    return stopped
  end, 100)
  say(failures == 0 and 'ALL CHECKS PASSED' or (failures .. ' CHECK(S) FAILED'))
  os.exit(failures == 0 and 0 or 1)
end

-- A project with a second file to jump into, an interface with one implementation, and one error.
local project = vim.fn.tempname() .. '-goland-smoke'
vim.fn.mkdir(project, 'p')
project = vim.uv.fs_realpath(project)
local function write(name, lines)
  local file = assert(io.open(project .. '/' .. name, 'w'))
  file:write(table.concat(lines, '\n'), '\n')
  file:close()
end
write('go.mod', { 'module example.com/smoke', '', 'go 1.22' })
write('greet.go', {
  'package main',
  '',
  '// Greeter says hello.',
  'type Greeter interface {',
  '\tGreet(name string) string',
  '}',
  '',
  'type english struct{}',
  '',
  '// Greet returns an English greeting.',
  'func (english) Greet(name string) string {',
  '\treturn "hello, " + name',
  '}',
})
write('main.go', {
  'package main',
  '',
  'import "fmt"',
  '',
  'func main() {',
  '\tvar g Greeter = english{}',
  '\tfmt.Println(g.Greet("nvim"))',
  '\tfmt.Println(missing)',
  '}',
})

local goland = require('goland')
goland.setup({ server_path = vim.env.GOLAND_SERVER_PATH })

if not goland.launcher() then
  say('installing the server (about 280 MB)')
  local installed, install_err = false, nil
  goland.install(function(err)
    installed, install_err = true, err
  end)
  vim.wait(20 * 60 * 1000, function()
    return installed
  end, 500)
  if install_err then say('install failed:', install_err) end
end
check('server installed', goland.launcher() ~= nil, goland.launcher())
if not goland.launcher() then finish() end

local bundle_dir = vim.fs.dirname(vim.fs.dirname(goland.launcher()))
local eula_accepted = require('goland.eula').accepted(bundle_dir)
check('license agreement accepted', eula_accepted, not eula_accepted and 'run :GolandEula in Neovim first' or nil)
if not eula_accepted then finish() end

local import_finished = false
vim.api.nvim_create_autocmd('User', {
  pattern = 'GolandImport',
  callback = function(args)
    say('import state:', vim.inspect(args.data, { newline = ' ', indent = '' }))
    if args.data and args.data.phase == 'FINISHED' then import_finished = true end
  end,
})

vim.cmd.edit(project .. '/main.go') -- the FileType autocmd starts the client
local buf = vim.api.nvim_get_current_buf()
local client
vim.wait(120000, function()
  client = vim.lsp.get_clients({ name = 'goland', bufnr = buf })[1]
  return client ~= nil and client.initialized
end, 200)
check('client attached and initialized', client ~= nil and client.initialized == true)
if not (client and client.initialized) then
  say('lsp log tail:')
  local log = io.open(vim.lsp.log.get_filename(), 'r')
  if log then
    local lines = vim.split(log:read('*a'), '\n')
    for i = math.max(1, #lines - 25), #lines do
      say('  ' .. lines[i])
    end
    log:close()
  end
  finish()
end

local info = client.server_info or {}
say('server:', info.name or '?', info.version or '')
say('root:', client.root_dir)
local provided = {}
for name, value in pairs(client.server_capabilities) do
  if value and name:match('Provider$') then provided[#provided + 1] = (name:gsub('Provider$', '')) end
end
table.sort(provided)
say('capabilities:', table.concat(provided, ', '))

vim.wait(180000, function()
  return import_finished
end, 200)
check('project import finished', import_finished)

local uri = vim.uri_from_bufnr(buf)
local function at(line, character)
  return { textDocument = { uri = uri }, position = { line = line, character = character } }
end

--- Requests until the answer satisfies `accept`: the first answers can come before indexing ends.
---
--- `request_sync` waits on the event loop itself, so it must not run inside a `vim.wait`
--- condition: nesting the waits makes the outer deadline meaningless and the loop spins.
local function eventually(method, params, accept)
  local deadline = vim.uv.hrtime() + 90000 * 1e6
  local result, err
  while true do
    local response = client:request_sync(method, params, 30000, buf)
    result, err = response and response.result, response and response.err
    if result ~= nil and accept(result) then return result end
    if vim.uv.hrtime() >= deadline then break end
    vim.wait(1000)
  end
  return nil, err and err.message or 'no usable answer'
end

local function non_empty(result)
  return type(result) == 'table' and next(result) ~= nil
end

do -- `Println` in `fmt.Println(g.Greet("nvim"))`
  local hover, err = eventually('textDocument/hover', at(6, 6), non_empty)
  local text = hover and vim.inspect(hover.contents) or ''
  check('hover on fmt.Println', text:find('Println') ~= nil, err or text:sub(1, 120):gsub('%s+', ' '))
end

do -- `Greet` in `g.Greet("nvim")` goes to the interface method in greet.go
  local definition, err = eventually('textDocument/definition', at(6, 15), non_empty)
  local first = definition and (definition[1] or definition)
  local target = first and (first.uri or first.targetUri) or ''
  check('definition jumps across files', target:match('greet%.go$') ~= nil, err or target)
end

do
  local implementations, err = eventually('textDocument/implementation', at(6, 15), non_empty)
  check('implementation of the interface method', implementations ~= nil, err or (#implementations .. ' found'))
end

do -- the `Greeter` type, used in main.go and declared in greet.go
  local params = at(5, 8)
  params.context = { includeDeclaration = true }
  local references, err = eventually('textDocument/references', params, non_empty)
  check('references', references ~= nil and #references >= 2, err or (#references .. ' found'))
end

do
  local symbols, err = eventually('textDocument/documentSymbol', { textDocument = { uri = uri } }, non_empty)
  check('document symbols', symbols ~= nil, err or (#symbols .. ' found'))
end

do -- after `fmt.`
  local completion, err = eventually('textDocument/completion', at(6, 5), function(result)
    return non_empty(result.items or result)
  end)
  local items = completion and (completion.items or completion) or {}
  local labels = vim.tbl_map(function(item)
    return item.label
  end, items)
  check('completion after fmt.', vim.tbl_contains(labels, 'Println'), err or (#items .. ' items'))
end

do -- `missing` is undefined
  local diagnostics = {}
  vim.wait(90000, function()
    diagnostics = vim.diagnostic.get(buf)
    return #diagnostics > 0
  end, 500)
  local first = diagnostics[1]
  check('diagnostics', first ~= nil, first and ('line %d: %s'):format(first.lnum + 1, first.message))
end

do
  local params = {
    textDocument = { uri = uri },
    range = { start = { line = 7, character = 13 }, ['end'] = { line = 7, character = 20 } },
    context = { diagnostics = vim.lsp.diagnostic.from(vim.diagnostic.get(buf, { lnum = 7 })) },
  }
  local actions, err = eventually('textDocument/codeAction', params, function(result)
    -- An empty list is a valid answer: the server may have nothing to offer for this error.
    return type(result) == 'table'
  end)
  local titles = vim.tbl_map(function(action)
    return action.title
  end, actions or {})
  check('code actions on the error', actions ~= nil, err or table.concat(titles, ' | '):sub(1, 160))
end

do
  local params = { textDocument = { uri = uri }, options = { tabSize = 4, insertSpaces = false } }
  local response = client:request_sync('textDocument/formatting', params, 30000, buf)
  check(
    'formatting answers',
    response ~= nil and response.err == nil,
    response and response.err and response.err.message
  )
end

finish()
