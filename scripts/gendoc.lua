--- Renders README.md into a Vim help file, so the README stays the only source of the docs.
---
---   nvim --headless --clean -l scripts/gendoc.lua README.md doc/goland.nvim.txt
---
--- Runs on Neovim alone. It understands the Markdown this README uses: `#`/`##`/`###` headings,
--- paragraphs, `-` lists, fenced code blocks, pipe tables and inline links. A two-column table
--- whose first column holds `:Commands` becomes command entries with `*:Command*` tags, so
--- `:help :GolandInstall` works.
local input, output = arg[1], arg[2]
if not input or not output then
  io.stderr:write('usage: nvim -l scripts/gendoc.lua <README.md> <doc/project.txt>\n')
  os.exit(2)
end

local WIDTH = 78
local project = vim.fs.basename(output):gsub('%.txt$', '')
local RULE = string.rep('=', WIDTH)

local function slug(text)
  return (text:lower():gsub('`', ''):gsub('[^%w]+', '-'):gsub('^%-+', ''):gsub('%-+$', ''))
end

local function tag_for(...)
  return project .. '-' .. table.concat(vim.tbl_map(slug, { ... }), '-')
end

--- `left` and `right` on one line, pushed apart to the text width.
local function spread(left, right)
  return left .. string.rep(' ', math.max(1, WIDTH - #left - #right)) .. right
end

--- Markdown inline markup to help markup. Code spans stay as they are: help files render them.
local function inline(text)
  text = text:gsub('%[([^%]]+)%]%(#([^%)]+)%)', function(label, anchor)
    return ('%s |%s|'):format(label, tag_for(anchor))
  end)
  text = text:gsub('%[([^%]]+)%]%(([^%)]+)%)', '%1 <%2>')
  return text
end

--- Wraps to the text width without breaking inside a code span.
local function wrap(text, first_prefix, rest_prefix)
  local glue = '\1'
  text = text:gsub('`[^`]*`', function(span)
    return (span:gsub(' ', glue))
  end)
  local lines, current = {}, first_prefix
  local empty = true
  for word in text:gmatch('%S+') do
    if not empty and #current + 1 + #word > WIDTH then
      lines[#lines + 1] = current
      current, empty = rest_prefix, true
    end
    current = current .. (empty and '' or ' ') .. word
    empty = false
  end
  lines[#lines + 1] = current
  return vim.tbl_map(function(line)
    return (line:gsub(glue, ' '))
  end, lines)
end

local function cells_of(row)
  local cells = {}
  for cell in row:gsub('^%s*|', ''):gsub('|%s*$', ''):gmatch('[^|]+') do
    cells[#cells + 1] = inline(vim.trim(cell))
  end
  return cells
end

local function render_table(rows)
  local header, body = rows[1], vim.list_slice(rows, 3)
  local commands = #header == 2
  for _, row in ipairs(body) do
    commands = commands and row[1]:match('^`:%u[%w]*`$') ~= nil
  end
  local lines = {}
  if commands then
    for _, row in ipairs(body) do
      local name = row[1]:sub(2, -2)
      lines[#lines + 1] = spread(name, '*' .. name .. '*')
      vim.list_extend(lines, wrap(row[2], '    ', '    '))
      lines[#lines + 1] = ''
    end
    lines[#lines] = nil
    return lines
  end
  local widths = {}
  for _, row in ipairs({ header, unpack(body) }) do
    for column = 1, #row - 1 do
      widths[column] = math.max(widths[column] or 0, #row[column])
    end
  end
  local function render_row(row)
    local prefix = ''
    for column = 1, #row - 1 do
      prefix = prefix .. row[column] .. string.rep(' ', widths[column] - #row[column] + 2)
    end
    vim.list_extend(lines, wrap(row[#row], prefix, string.rep(' ', #prefix)))
  end
  render_row(header)
  lines[#lines + 1] = string.rep('-', WIDTH)
  for _, row in ipairs(body) do
    render_row(row)
  end
  return lines
end

local source = {}
for line in io.lines(input) do
  source[#source + 1] = line
end

local function is_list_item(line)
  return line:match('^%s*[-*]%s') ~= nil
end

local function starts_block(line)
  return line:match('^%s*$') or line:match('^```') or line:match('^#+%s') or line:match('^|') or is_list_item(line)
end

local intro, body, sections = {}, {}, {}
local out = intro
local current_section

local function emit(lines)
  vim.list_extend(out, lines)
  out[#out + 1] = ''
end

local i = 1
while i <= #source do
  local line = source[i]
  local level, title = line:match('^(#+)%s+(.*)$')
  if level then
    title = inline(title)
    if #level == 1 then
      out = intro
    elseif #level == 2 then
      out = body
      current_section = title
      local tag = tag_for(title)
      sections[#sections + 1] = { title = title, tag = tag }
      emit({ RULE, spread(('%d. %s'):format(#sections, title), '*' .. tag .. '*') })
    else
      emit({ spread(title:upper(), '*' .. tag_for(current_section or '', title) .. '*') })
    end
    i = i + 1
  elseif line:match('^```') then
    local block = { '>' .. line:match('^```(%S*)') }
    i = i + 1
    while i <= #source and not source[i]:match('^```') do
      block[#block + 1] = source[i] == '' and '' or ('    ' .. source[i])
      i = i + 1
    end
    block[#block + 1] = '<'
    emit(block)
    i = i + 1
  elseif line:match('^|') then
    local rows = {}
    while i <= #source and source[i]:match('^|') do
      rows[#rows + 1] = cells_of(source[i])
      i = i + 1
    end
    emit(render_table(rows))
  elseif is_list_item(line) then
    local items = {}
    while i <= #source and not source[i]:match('^%s*$') and (is_list_item(source[i]) or not starts_block(source[i])) do
      if is_list_item(source[i]) then
        items[#items + 1] = source[i]:gsub('^%s*[-*]%s+', '')
      else
        items[#items] = items[#items] .. ' ' .. vim.trim(source[i])
      end
      i = i + 1
    end
    local lines = {}
    for _, item in ipairs(items) do
      vim.list_extend(lines, wrap(inline(item), '- ', '  '))
    end
    emit(lines)
  elseif line:match('^%s*$') then
    i = i + 1
  else
    local paragraph = {}
    while i <= #source and not starts_block(source[i]) do
      paragraph[#paragraph + 1] = vim.trim(source[i])
      i = i + 1
    end
    emit(wrap(inline(table.concat(paragraph, ' ')), '', ''))
  end
end

local doc = { spread(('*%s.txt*'):format(project), project .. ' docs'), '' }
vim.list_extend(doc, intro)
vim.list_extend(doc, { RULE, spread('Table of Contents', ('*%s-table-of-contents*'):format(project)), '' })
for index, section in ipairs(sections) do
  doc[#doc + 1] = spread(('%d. %s'):format(index, section.title), '|' .. section.tag .. '|')
end
doc[#doc + 1] = ''
vim.list_extend(doc, body)
vim.list_extend(doc, {
  ('Generated from %s by scripts/gendoc.lua. Do not edit: run `make doc`.'):format(vim.fs.basename(input)),
  '',
  'vim:tw=78:ts=8:noet:ft=help:norl:',
})

vim.fn.mkdir(vim.fs.dirname(output), 'p')
local file = assert(io.open(output, 'w'))
file:write(table.concat(doc, '\n'), '\n')
file:close()

-- Also the check that no tag is defined twice: `:helptags` fails on a duplicate.
vim.cmd.helptags(vim.fs.dirname(output))
io.stdout:write(('wrote %s (%d lines, %d sections)\n'):format(output, #doc, #sections))
