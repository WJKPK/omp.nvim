local M = {}
local api = vim.api
local ns = api.nvim_create_namespace("omp.review")
local files, mapped = {}, {}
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
  local old = vim.split(f.old or "", "\n", { plain = true })
  for _, h in ipairs(f.hunks) do
    local start = h[4] == 0 and h[3] or h[3] - 1
    if h[4] > 0 and start < count then
      api.nvim_buf_set_extmark(
        buf,
        ns,
        start,
        0,
        { end_row = math.min(count, start + h[4]), hl_group = cfg.highlights.added, hl_eol = true, priority = 120 }
      )
    end
    local lines = {}
    for i = h[1], h[1] + h[2] - 1 do
      table.insert(lines, { { "− " .. (old[i] or ""):gsub("\r$", ""), cfg.highlights.removed } })
    end
    if h[2] + h[4] == 0 then
      lines = {
        {
          {
            f.new == false and "− empty file" or "+ empty file",
            f.new == false and cfg.highlights.removed or cfg.highlights.added,
          },
        },
      }
    end
    if #lines > 0 then
      api.nvim_buf_set_extmark(
        buf,
        ns,
        math.min(start, count - 1),
        0,
        { virt_lines = lines, virt_lines_above = start < count }
      )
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
  local text = f.new or ""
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
  return id and win and list_for_window(win) == id
end
local function update(explicit)
  local info = id and vim.fn.getqflist({ id = id, idx = 0, items = 0, nr = 0, context = 0 })
  if not info or info.id ~= id or type(info.context) ~= "table" or info.context.owner ~= "omp.review" then
    id = nil
    info = nil
  end
  -- A new list necessarily becomes current. Defer creation rather than replacing
  -- the user's active list or truncating its newer history.
  if not id and (not next(files) or (not explicit and vim.fn.getqflist({ id = 0 }).id ~= 0)) then
    return
  end
  local selected = info and info.items[info.idx]
  local items = {}
  local idx = 1
  for path, f in vim.spairs(files) do
    local n = #f.hunks
    table.insert(items, {
      filename = path,
      lnum = M.row(f, f.hunks[1]),
      col = 1,
      text = ("%d hunk%s%s"):format(n, n == 1 and "" or "s", f.issue and " · " .. f.issue or ""),
      user_data = path,
    })
    if selected and selected.user_data == path then
      idx = #items
    end
  end
  local context = { owner = "omp.review", id = id }
  local spec = { items = items, title = "OMP Review", context = context }
  if #items > 0 then
    spec.idx = idx
  end
  vim.fn.setqflist({}, id and "r" or " ", spec)
  local current = vim.fn.getqflist({ id = 0, context = 0 })
  if current.id ~= 0 and type(current.context) == "table" and current.context.owner == "omp.review" then
    id = current.id
  end
end
function M.open()
  if not cfg or not next(files) or require("omp.terminal").is_fullscreen() or visible() then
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
  local pos = cfg.quickfix.position
  local vertical = pos == "left" or pos == "right"
  local previous = api.nvim_get_current_win()
  vim.cmd(
    ((pos == "top" or pos == "left") and "topleft " or "botright ")
      .. (vertical and "vertical " or "")
      .. "copen "
      .. cfg.quickfix.size
  )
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
function M.refresh(state)
  if not cfg then
    return
  end
  files = state
  for buf in pairs(mapped) do
    if not api.nvim_buf_is_loaded(buf) or not files[api.nvim_buf_get_name(buf)] then
      unmap(buf)
    end
  end
  if next(files) then
    for _, buf in ipairs(api.nvim_list_bufs()) do
      local f = files[api.nvim_buf_get_name(buf)]
      if f and api.nvim_buf_is_loaded(buf) then
        decorate(buf, f)
      end
    end
  end
  update(false)
  if not next(files) then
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
