local M = {}

function M.diff(before, after)
  return vim.diff(before, after, { result_type = "indices", algorithm = "histogram" })
end

local function offsets(text)
  local rows = { 1 }
  for pos in text:gmatch("\n()") do
    rows[#rows + 1] = pos
  end
  return function(row)
    return rows[row + 1] or #text + 1
  end
end

local function span(offset, line, count)
  local row = count == 0 and line or line - 1
  return offset(row), offset(row + count)
end

function M.slice(text, line, count)
  local first, last = span(offsets(text), line, count)
  return text:sub(1, first - 1), text:sub(first, last - 1), text:sub(last)
end

local function changes(base, variant, at, side, output)
  local other = offsets(variant)
  for _, hunk in ipairs(M.diff(base, variant)) do
    local first, last = span(at, hunk[1], hunk[2])
    local a, b = span(other, hunk[3], hunk[4])
    output[#output + 1] = { first = first, last = last, text = variant:sub(a, b - 1), side = side }
  end
end

function M.apply(text, edits)
  local result, cursor = {}, 1
  for _, edit in ipairs(edits) do
    result[#result + 1] = text:sub(cursor, edit.first - 1)
    result[#result + 1] = edit.text
    cursor = edit.last
  end
  result[#result + 1] = text:sub(cursor)
  return table.concat(result)
end

local function project(base, first, last, edits)
  local result, cursor = {}, first
  for _, edit in ipairs(edits) do
    result[#result + 1] = base:sub(cursor, edit.first - 1)
    result[#result + 1] = edit.text
    cursor = edit.last
  end
  result[#result + 1] = base:sub(cursor, last - 1)
  return table.concat(result)
end

-- Separate touching nonempty ranges. An insertion has no lines of its own;
-- treat a shared boundary with an insertion as ambiguous rather than guessing.
function M.plan(base, mine, disk)
  local all, at = {}, offsets(base)
  changes(base, mine, at, 1, all)
  changes(base, disk, at, 2, all)
  table.sort(all, function(a, b)
    if a.first == b.first then
      return a.last < b.last
    end
    return a.first < b.first
  end)
  local edits, conflicts = {}, {}
  local i, delta = 1, 0
  while i <= #all do
    local first, last = all[i].first, all[i].last
    local gap = first == last
    local sides = { {}, {} }
    repeat
      local edit = all[i]
      sides[edit.side][#sides[edit.side] + 1] = edit
      if edit.last > last then
        last, gap = edit.last, false
      end
      i = i + 1
      edit = all[i]
      if not edit or edit.first > last or (edit.first == last and not gap and edit.first ~= edit.last) then
        break
      end
    until false
    if #sides[2] > 0 then
      local ours = project(base, first, last, sides[1])
      local theirs = project(base, first, last, sides[2])
      if ours ~= theirs then
        local target = #sides[1] > 0 and conflicts or edits
        target[#target + 1] = { first = first + delta, last = first + delta + #ours, text = theirs }
      end
    end
    for _, edit in ipairs(sides[1]) do
      delta = delta + #edit.text - (edit.last - edit.first)
    end
  end
  return edits, conflicts
end

return M
