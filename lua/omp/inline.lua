local M = {}
local api = vim.api

function M.mark(buf, ns, row, options)
  local count = api.nvim_buf_line_count(buf)
  row = math.max(0, math.min(row, count - 1))
  return api.nvim_buf_set_extmark(buf, ns, row, 0, options)
end

-- Convert a byte offset to the containing line, including an insertion at EOF.
function M.row_for_offset(text, offset)
  local row = 0
  local limit = math.max(1, math.min(offset, #text + 1))
  for pos in text:sub(1, limit - 1):gmatch("\n()") do
    row = row + 1
  end
  return row
end

function M.next_gap(items, row, forward, get_row)
  local target
  for _, item in ipairs(items) do
    local at = get_row(item)
    if (forward and at > row) or (not forward and at < row) then
      if not target or (forward and at < target) or (not forward and at > target) then
        target = at
      end
    end
  end
  return target
end

return M
