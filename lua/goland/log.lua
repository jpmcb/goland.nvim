--- Import and build output of the server, shown by `:GolandLog`.
local M = {}

--- Enough context for an import that failed deep into a build, without keeping a session's worth.
local MAX_LINES = 5000

---@type string[]
local lines = {}

--- Appends text, which the server may send in blocks with any line endings.
---@param text any
function M.append(text)
  if type(text) ~= 'string' or text == '' then return end
  for line in vim.gsplit(text, '\r?\n') do
    lines[#lines + 1] = line
  end
  if #lines > MAX_LINES then lines = vim.list_slice(lines, #lines - MAX_LINES + 1) end
end

--- Drops the buffered output.
function M.clear()
  lines = {}
end

--- A copy of the buffered output, newest last.
---@return string[]
function M.lines()
  return vim.list_extend({}, lines)
end

--- Shows the buffer in a new scratch window, scrolled to the newest line.
function M.show()
  local body = #lines > 0 and lines or { '(no import or build output yet)' }
  vim.cmd.new()
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, body)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].buflisted = false
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.cmd.normal({ 'G', bang = true })
end

return M
