local M = {}
local api = vim.api
local inline = require("omp.inline")
local ns = api.nvim_create_namespace("omp.review")
local files, conflicts, mapped = {}, {}, {}
local cfg, actions, id, win, closed, group

local function unmap(buf)
  if api.nvim_buf_is_valid(buf) then
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    if api.nvim_buf_is_loaded(buf) then
      api.nvim_buf_call(buf, function()
        for lhs, key in pairs(mapped[buf]) do
          local now = vim.fn.maparg(lhs, "n", false, true)
          if now.callback == key.callback then
            vim.keymap.del("n", lhs, { buffer = buf })
            if key.prior.buffer == 1 then
              vim.fn.mapset("n", false, key.prior)
            end
          end
        end
      end)
    end
  end
  mapped[buf] = nil
end
local hunk_actions = {
  { "accept_hunk", "Accept" },
  { "reject_hunk", "Reject" },
  { "reject_with_reason", "Reject with reason" },
  { "prev_hunk", "Prev" },
  { "next_hunk", "Next" },
}

local function hunk_hint(buf)
  local parts = {}
  for _, item in ipairs(hunk_actions) do
    local action, label = unpack(item)
    local lhs = cfg.mappings[action]
    local mapping = lhs and mapped[buf][lhs]
    if mapping and mapping.callback == actions[action] then
      parts[#parts + 1] = lhs .. " " .. label
    end
  end
  if #parts > 0 then
    return { { table.concat(parts, " · "), "Comment" } }
  end
end

local function decorate(buf, f)
  if not mapped[buf] then
    mapped[buf] = {}
    api.nvim_buf_call(buf, function()
      for action, lhs in pairs(cfg.mappings) do
        if lhs and lhs ~= "" and actions[action] then
          mapped[buf][lhs] = { prior = vim.fn.maparg(lhs, "n", false, true), callback = actions[action] }
          vim.keymap.set("n", lhs, actions[action], { buffer = buf, silent = true, desc = "OMP " .. action })
        end
      end
    end)
  end
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  if vim.bo[buf].modified or (f.issue and f.issue ~= "unattributed write") then
    return
  end
  local count = api.nvim_buf_line_count(buf)
  local baseline = f.baseline or ""
  local disk = f.disk
  local old = vim.split(baseline, "\n", { plain = true })
  local hint = not f.issue and hunk_hint(buf)
  for _, h in ipairs(f.hunks) do
    local start = h[4] == 0 and h[3] or h[3] - 1
    if h[4] > 0 and start < count then
      inline.mark(buf, ns, start, {
        end_row = math.min(count, start + h[4]),
        hl_group = cfg.highlights.added,
        hl_eol = true,
        priority = 120,
      })
    end
    local lines = {}
    for i = h[1], h[1] + h[2] - 1 do
      lines[#lines + 1] = { { "− " .. (old[i] or ""):gsub("\r$", ""), cfg.highlights.removed } }
    end
    if h[2] + h[4] == 0 then
      lines = {
        { { disk == false and "− empty file" or "+ empty file", disk == false and cfg.highlights.removed or cfg.highlights.added } },
      }
    end
    if hint then
      if start == 0 then
        inline.mark(buf, ns, 0, { virt_lines = { hint } })
      else
        table.insert(lines, 1, hint)
      end
    end
    if #lines > 0 then
      inline.mark(buf, ns, math.min(start, count - 1), {
        virt_lines = lines,
        virt_lines_above = start < count,
      })
    end
  end
end
function M.row(f, h)
  if not h then
    return 1
  end
  if h[4] > 0 then
    return h[3]
  end
  local text = f.disk or ""
  local _, n = text:gsub("\n", "")
  return math.max(1, math.min(h[3] + 1, n + (text:sub(-1) == "\n" and 0 or 1)))
end
local function owned()
  local info = id and vim.fn.getqflist({ id = 0, context = 0 })
  return info and info.id == id and type(info.context) == "table" and info.context.owner == "omp.review"
end
local function list_for_window(window)
  if window and api.nvim_win_is_valid(window) and vim.fn.getqflist({ winid = 0 }).winid == window then
    return vim.fn.getqflist({ id = 0 }).id
  end
end
local function visible()
  return win and owned() and list_for_window(win) == id
end
local function vertical()
  local position = cfg.quickfix.position
  return position == "left" or position == "right"
end
local function quickfix_height()
  local count = vim.fn.getqflist({ id = id, size = 0 }).size
  return math.max(1, math.min(count, cfg.quickfix.size or 10))
end
local function has_entries()
  return next(files) ~= nil or next(conflicts) ~= nil
end
local function project()
  local view = vim.tbl_extend("force", {}, files)
  for path, f in pairs(conflicts) do
    view[path] = vim.tbl_extend("force", view[path] or { hunks = {} }, {
      conflict_row = f.row,
      conflict_count = f.count,
    })
  end
  return view
end
local function update(explicit)
  local info = id and vim.fn.getqflist({ id = id, idx = 0, items = 0, nr = 0, context = 0 })
  if not info or info.id ~= id or type(info.context) ~= "table" or info.context.owner ~= "omp.review" then
    id = nil
    info = nil
  end
  -- A new list necessarily becomes current. Defer creation rather than replacing
  -- the user's active list or truncating its newer history.
  if not id and (not has_entries() or (not explicit and vim.fn.getqflist({ id = 0 }).id ~= 0)) then
    return
  end
  local selected = info and info.items[info.idx]
  local items = {}
  local idx = 1
  for path, f in vim.spairs(project()) do
    local n = #f.hunks
    table.insert(items, {
      filename = path,
      lnum = f.conflict_row or M.row(f, f.hunks[1]),
      col = 1,
      text = ("%d hunk%s%s%s%s"):format(
        n,
        n == 1 and "" or "s",
        f.issue and " · " .. f.issue or "",
        f.blocked and " · " .. f.blocked or "",
        f.conflict_count and (" · %d write conflict%s"):format(f.conflict_count, f.conflict_count == 1 and "" or "s") or ""
      ),
      user_data = path,
    })
    if selected and selected.user_data == path then
      idx = #items
    end
  end
  local spec = { items = items, title = "OMP Review", context = { owner = "omp.review" }, id = id }
  if not id then
    spec.nr = "$"
  end
  if #items > 0 then
    spec.idx = idx
  end
  if vim.fn.setqflist({}, id and "r" or " ", spec) == 0 and not id then
    id = vim.fn.getqflist({ id = 0 }).id
  end
end
function M.open()
  if not cfg or not has_entries() or require("omp.terminal").is_fullscreen() or visible() then
    return
  end
  -- Never change list history while an unrelated quickfix window is present.
  for _, window in ipairs(api.nvim_list_wins()) do
    local info = vim.fn.getwininfo(window)[1]
    if info and info.quickfix == 1 and list_for_window(window) ~= id then
      return
    end
  end
  update(true)
  if id and not owned() then
    local offset = vim.fn.getqflist({ id = id, nr = 0 }).nr - vim.fn.getqflist({ nr = 0 }).nr
    if offset ~= 0 then
      vim.cmd(("silent %d%s"):format(math.abs(offset), offset > 0 and "cnewer" or "colder"))
    end
  end
  if not owned() or vim.fn.getqflist({ winid = 0 }).winid ~= 0 then
    return
  end
  local placement = { top = "topleft ", bottom = "botright ", left = "topleft vertical ", right = "botright vertical " }
  local prefix = placement[cfg.quickfix.position] or ""
  local size = cfg.quickfix.size
  if not vertical() then
    size = quickfix_height()
  end
  local previous = api.nvim_get_current_win()
  vim.cmd(prefix .. "copen" .. (size and " " .. size or ""))
  win = api.nvim_get_current_win()
  closed = false
  api.nvim_set_current_win(previous)
end
function M.close()
  -- Never close the final window; that would quit the editor.
  if visible() and #api.nvim_list_wins() > 1 then
    api.nvim_win_close(win, false)
  end
  win = nil
  closed = true
end
function M.toggle()
  if visible() then
    M.close()
  else
    M.open()
  end
end
function M.refresh(state, write_conflicts)
  if not cfg then
    return
  end
  files, conflicts = state, write_conflicts or {}
  local view = project()
  for buf in pairs(mapped) do
    if not api.nvim_buf_is_loaded(buf) or not view[api.nvim_buf_get_name(buf)] then
      unmap(buf)
    end
  end
  if has_entries() then
    for _, buf in ipairs(api.nvim_list_bufs()) do
      local f = view[api.nvim_buf_get_name(buf)]
      if f and api.nvim_buf_is_loaded(buf) then
        decorate(buf, f)
      end
    end
  end
  update(false)
  -- Resizing the sole split would grow 'cmdheight' instead of an editor window.
  if visible() and not vertical() and vim.fn.winlayout()[1] ~= "leaf" and (has_entries() or not cfg.quickfix.auto_close) then
    local height = quickfix_height()
    if api.nvim_win_get_height(win) ~= height then
      api.nvim_win_set_height(win, height)
    end
  end
  if not has_entries() then
    if cfg.quickfix.auto_close then
      M.close()
    end
    closed = false
  elseif
    cfg.quickfix.auto_open
    and not closed
    and owned()
    and not visible()
    and vim.fn.getqflist({ winid = 0 }).winid == 0
  then
    M.open()
  end
end
local function navigate(forward)
  local conflict_ns = api.nvim_create_namespace("omp.write_conflict")
  local marks = api.nvim_buf_get_extmarks(0, conflict_ns, 0, -1, { details = true })
  local rows = {}
  for _, mark in ipairs(marks) do
    if mark[4].virt_lines then
      rows[#rows + 1] = mark[2]
    end
  end
  if #rows > 0 then
    local target = inline.next_gap(rows, vim.fn.line(".") - 1, forward, function(value)
      return value
    end)
    if not target then
      target = rows[1]
      for _, at in ipairs(rows) do
        if (forward and at < target) or (not forward and at > target) then
          target = at
        end
      end
    end
    api.nvim_win_set_cursor(0, { target + 1, 0 })
    return
  end
  local path, row = api.nvim_buf_get_name(0), vim.fn.line(".")
  local first, last, target
  for name, f in vim.spairs(files) do
    for _, h in ipairs(f.hunks) do
      local line = M.row(f, h)
      last = { name, line }
      first = first or last
      if forward and not target and (name > path or (name == path and line > row)) then
        target = last
      end
      if not forward and (name < path or (name == path and line < row)) then
        target = last
      end
    end
  end
  target = target or (forward and first or last)
  if not target then
    return
  end
  if target[1] ~= path then
    vim.cmd.edit(vim.fn.fnameescape(target[1]))
  end
  api.nvim_win_set_cursor(0, { math.min(target[2], vim.fn.line("$")), 0 })
end
function M.next_hunk()
  navigate(true)
end
function M.prev_hunk()
  navigate(false)
end
function M.setup(opts, callbacks)
  cfg, actions, closed = opts, callbacks, false
  group = api.nvim_create_augroup("OmpSurface", { clear = true })
  api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      if tonumber(ev.match) == win then
        win = nil
        closed = true
      end
    end,
  })
end
function M.shutdown()
  M.refresh({})
  M.close()
  api.nvim_del_augroup_by_id(group)
  cfg = nil
end
return M
