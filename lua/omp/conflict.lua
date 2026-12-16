local M = {}
local api = vim.api
local storage = require("omp.storage")
local merge = require("omp.merge")
local inline = require("omp.inline")
local ns = api.nvim_create_namespace("omp.write_conflict")

local function text(buf)
  local bo = vim.bo[buf]
  local sep = bo.fileformat == "dos" and "\r\n" or "\n"
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  return table.concat(lines, sep) .. (bo.endofline and sep or "")
end

local function path_of(name)
  local absolute = vim.fn.fnamemodify(name, ":p")
  return vim.uv.fs_realpath(absolute) or absolute
end

local function can_take_disk(buf, disk)
  local bo = vim.bo[buf]
  return type(disk) == "string"
    and not disk:find("\0", 1, true)
    and (bo.fileformat == "dos" and not disk:gsub("\r\n", ""):find("\n", 1, true)
      or bo.fileformat ~= "dos" and not disk:find("\r\n", 1, true))
    and not bo.binary
    and bo.fileformat ~= "mac"
    and (bo.fileencoding == "" or bo.fileencoding == "utf-8")
    and not bo.bomb
end

local function confirmed(buf, state)
  return state.manual == api.nvim_buf_get_changedtick(buf) and state.manual_text == text(buf)
end

local function inspect(buf, state)
  local mine = text(buf)
  local pending, parts = {}, {}
  if can_take_disk(buf, state.disk) then
    local edits, overlaps = merge.plan(state.base or mine, mine, state.disk)
    vim.list_extend(parts, edits)
    vim.list_extend(parts, overlaps)
    table.sort(parts, function(a, b)
      return a.first < b.first
    end)
  else
    parts[1] = { first = 1, last = #mine + 1, text = "" }
  end
  for _, part in ipairs(parts) do
    local local_text = mine:sub(part.first, part.last - 1)
    local key = ("%d:%d:%d:"):format(part.first, part.last, #local_text) .. local_text .. part.text
    if not state.kept[key] then
      pending[#pending + 1] = { key = key, first = part.first, last = part.last, theirs = part.text }
    end
  end
  return pending, mine
end

local function set_text(buf, content)
  local bo = vim.bo[buf]
  if bo.fileformat == "dos" then
    content = content:gsub("\r\n", "\n")
  end
  local eol = content:sub(-1) == "\n"
  local lines = vim.split(eol and content:sub(1, -2) or content, "\n", { plain = true })
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  bo.endofline = eol
end

local function warn(message)
  vim.notify("OMP: " .. message, vim.log.levels.WARN)
end

function M.new(opts, group, changed, clean)
  local baselines, states = {}, {}
  local function matches(buf, path)
    return api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and path_of(api.nvim_buf_get_name(buf)) == path
  end

  local function seed(buf)
    baselines[buf] = nil
    if not api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= "" or vim.bo[buf].modified then
      return
    end
    local name = api.nvim_buf_get_name(buf)
    if name == "" then
      return
    end
    local path, content = path_of(name), text(buf)
    local disk = storage.read(path)
    if (disk == false and (content == "" or content == "\n"))
        or (can_take_disk(buf, disk) and (content == disk or (disk == "" and content == "\n"))) then
      baselines[buf] = { path = path, text = disk }
    end
  end

  for _, buf in ipairs(api.nvim_list_bufs()) do
    seed(buf)
  end
  api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, {
    group = group,
    callback = function(ev)
      seed(ev.buf)
    end,
  })
  local function render(buf, state)
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    if confirmed(buf, state) then
      changed()
      return
    end
    local pending = inspect(buf, state)
    local current = text(buf)
    local count = api.nvim_buf_line_count(buf)
    for _, part in ipairs(pending) do
      local start = inline.row_for_offset(current, part.first)
      local row = math.min(start, count - 1)
      local take = can_take_disk(buf, state.disk) and " · :OmpConflictUseDisk" or ""
      local lines = {
        { { "Write conflict · :OmpConflictKeep" .. take, "WarningMsg" } },
        { { "After manual edits: :OmpConflictManual", "Comment" } },
      }
      if not can_take_disk(buf, state.disk) then
        lines[#lines + 1] = { { "Disk revision cannot be applied as text", opts.highlights.removed } }
      elseif part.theirs == "" then
        lines[#lines + 1] = { { "− (no text on disk)", opts.highlights.removed } }
      else
        for _, line in ipairs(vim.split(part.theirs:gsub("\n$", ""), "\n", { plain = true })) do
          lines[#lines + 1] = { { "+ " .. line:gsub("\r$", ""), opts.highlights.added } }
        end
      end
      inline.mark(buf, ns, row, {
        virt_lines = lines,
        virt_lines_above = start > 0 and start < count,
        priority = 120,
      })
      local stop = math.min(count, inline.row_for_offset(current, math.max(part.first, part.last - 1)) + 1)
      if part.last > part.first and stop > row then
        inline.mark(buf, ns, row, { end_row = stop, hl_group = opts.highlights.removed, hl_eol = true })
      end
    end
    changed()
  end

  local function reset(buf, state, disk)
    state.disk, state.kept, state.manual, state.manual_text = disk, {}, nil, nil
    render(buf, state)
  end

  local function resolve(action)
    local buf = api.nvim_get_current_buf()
    local state = states[buf]
    if not state then
      return warn("no write conflict in this buffer")
    end
    local disk = storage.read(state.path)
    if disk == nil then
      return warn("cannot read the current disk revision")
    end
    if disk ~= state.disk then
      reset(buf, state, disk)
      return warn("disk changed again; review the new conflict")
    end
    if action == "manual" then
      state.manual = api.nvim_buf_get_changedtick(buf)
      state.manual_text = text(buf)
    else
      local row, count = api.nvim_win_get_cursor(0)[1], api.nvim_buf_line_count(buf)
      local pending, mine = inspect(buf, state)
      local selected
      for _, part in ipairs(pending) do
        local start = math.min(count, inline.row_for_offset(mine, part.first) + 1)
        local last = math.min(count, inline.row_for_offset(mine, math.max(part.first, part.last - 1)) + 1)
        if row >= start and row <= last then
          selected = part
          break
        end
      end
      if not selected then
        return warn("cursor is not on an unresolved write conflict")
      end
      if action == "keep" then
        state.kept[selected.key] = true
      else
        if not can_take_disk(buf, disk) then
          return warn("disk text cannot be applied automatically; resolve manually")
        end
        local merged = mine:sub(1, selected.first - 1) .. selected.theirs .. mine:sub(selected.last)
        set_text(buf, merged)
      end
    end
    render(buf, state)
  end

  local function check_write(buf, state)
    local disk = storage.read(state.path)
    if disk == nil then
      error("OMP: cannot verify the current disk revision; write blocked")
    end
    if disk ~= state.disk then
      reset(buf, state, disk)
      error("OMP: disk changed again; review the new conflict before writing")
    end
    if not confirmed(buf, state) then
      local pending = inspect(buf, state)
      if #pending > 0 then
        error("OMP: resolve the inline write conflicts before writing")
      end
    end
  end

  local function finish_write(buf)
    states[buf] = nil
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    changed()
  end

  api.nvim_create_user_command("OmpConflictWrite", function()
    local buf = api.nvim_get_current_buf()
    local state = states[buf]
    if not state or path_of(api.nvim_buf_get_name(buf)) ~= state.path then
      return warn("no write conflict in this buffer")
    end
    check_write(buf, state)
    if vim.bo[buf].readonly or (state.disk ~= false and not vim.uv.fs_access(state.path, "W")) then
      return warn("file is read-only")
    end
    -- Skip Neovim's timestamp prompt; the write guard checks the reviewed bytes.
    vim.cmd.write({ bang = true })
    if states[buf] == state then
      finish_write(buf)
    end
  end, { force = true })
  for name, action in pairs({ Keep = "keep", UseDisk = "disk", Manual = "manual" }) do
    api.nvim_create_user_command("OmpConflict" .. name, function()
      resolve(action)
    end, { force = true })
  end
  local function refresh_later(buf, state)
    if state.queued then
      return
    end
    state.queued = true
    vim.schedule(function()
      state.queued = false
      if states[buf] ~= state or not api.nvim_buf_is_loaded(buf) then
        return
      end
      if not vim.bo[buf].modified then
        local disk = storage.read(state.path)
        if disk ~= nil and clean(state.path, disk) then
          states[buf] = nil
          changed()
          api.nvim_buf_clear_namespace(buf, ns, 0, -1)
          return
        end
      end
      render(buf, state)
    end)
  end

  local function establish(buf, path, disk, base, automatic)
    local state = { path = path, disk = disk, base = base, kept = {} }
    states[buf] = state
    if automatic and base and can_take_disk(buf, disk) and vim.bo[buf].modifiable then
      local mine = text(buf)
      local edits = merge.plan(base, mine, disk)
      if #edits > 0 then
        set_text(buf, merge.apply(mine, edits))
      end
    end
    api.nvim_buf_attach(buf, false, {
      on_lines = function()
        if states[buf] ~= state then
          return true
        end
        refresh_later(buf, state)
      end,
    })
    render(buf, state)
    return state
  end

  api.nvim_create_autocmd("BufModifiedSet", {
    group = group,
    callback = function(ev)
      local state = states[ev.buf]
      if state then
        refresh_later(ev.buf, state)
      end
    end,
  })
  api.nvim_create_autocmd({ "BufWritePre", "FileWritePre", "FileAppendPre" }, {
    group = group,
    callback = function(ev)
      local path = path_of(ev.match)
      local state = states[ev.buf]
      if not state then
        local base = baselines[ev.buf]
        if not base or base.path ~= path then
          return
        end
        local disk = storage.read(path)
        if disk ~= base.text then
          if disk == nil then
            error("OMP: cannot verify the current disk revision; write blocked")
          end
          establish(ev.buf, path, disk, base.text, false)
          error("OMP: disk changed; review the inline differences before writing")
        end
        return
      elseif path ~= state.path then
        return
      end
      if ev.event ~= "BufWritePre" then
        error("OMP: use a whole-buffer write to resolve this conflict")
      end
      check_write(ev.buf, state)
    end,
  })
  api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(ev)
      local state = states[ev.buf]
      if state and path_of(ev.match) == state.path then
        finish_write(ev.buf)
      else
        seed(ev.buf)
      end
    end,
  })
  api.nvim_create_autocmd({ "BufUnload", "BufFilePost" }, {
    group = group,
    callback = function(ev)
      baselines[ev.buf] = nil
      states[ev.buf] = nil
      api.nvim_buf_clear_namespace(ev.buf, ns, 0, -1)
      changed()
    end,
  })
  return {
    capture = function(path, snapshot)
      for _, buf in ipairs(api.nvim_list_bufs()) do
        if matches(buf, path) and not vim.bo[buf].modified then
          if snapshot == false or can_take_disk(buf, snapshot) then
            baselines[buf] = { path = path, text = snapshot }
          else
            baselines[buf] = nil
          end
        end
      end
    end,
    reseed = function()
      for _, buf in ipairs(api.nvim_list_bufs()) do
        seed(buf)
      end
    end,
    summary = function()
      local result = {}
      for buf, state in pairs(states) do
        local marks = api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
        for _, mark in ipairs(marks) do
          if mark[4].virt_lines then
            local item = result[state.path] or { row = mark[2] + 1, count = 0 }
            item.count = item.count + 1
            result[state.path] = item
          end
        end
      end
      return result
    end,
    observe = function(path, disk)
      for _, buf in ipairs(api.nvim_list_bufs()) do
        if matches(buf, path) then
          if states[buf] and states[buf].disk ~= disk then
            reset(buf, states[buf], disk)
          elseif not states[buf] and vim.bo[buf].modified and (disk == false or text(buf) ~= disk) then
            local base = baselines[buf]
            local state = establish(buf, path, disk, base and base.path == path and base.text, true)
            if #inspect(buf, state) > 0 then
              warn("disk changed with unsaved edits; resolve the inline write conflicts before saving")
            end
          end
        end
      end
    end,
    pending = function(path)
      for _, state in pairs(states) do
        if state.path == path then
          return true
        end
      end
      return false
    end,
    clear = function()
      for buf in pairs(states) do
        if api.nvim_buf_is_valid(buf) then
          api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        end
      end
      states, baselines = {}, {}
    end,
  }
end

return M
