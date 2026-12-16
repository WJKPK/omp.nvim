local M = {}

local defaults = {
  position = "bottom",
  size = 0.35,
  fullscreen = false,
  floating = false,
  compact = true,
  cmd = { "omp", "-e", vim.api.nvim_get_runtime_file("src/extension.ts", false)[1] },
}

local opts = vim.deepcopy(defaults)
local on_view
local buffer
local job_id
local fullscreen_tab
local split_win
local float_win
local fullscreen_win
local previous_tab
local visible_mode
local autocmd_group
local closing_window = false
local reported_compact
local reported_fullscreen

local function valid_win(win)
  return win and vim.api.nvim_win_is_valid(win)
end

local function valid_tab(tab)
  return tab and vim.api.nvim_tabpage_is_valid(tab)
end

local function emit_view(compact, fullscreen)
  if compact == reported_compact and fullscreen == reported_fullscreen then
    return
  end
  reported_compact, reported_fullscreen = compact, fullscreen
  if on_view then
    on_view(compact, fullscreen)
  end
end

local function set_visible(mode)
  visible_mode = mode
  emit_view((mode == "split" or mode == "float") and opts.compact or false, mode == "fullscreen")
end

local function ensure_buffer()
  if buffer and vim.api.nvim_buf_is_valid(buffer) then
    return true
  end

  buffer = vim.api.nvim_create_buf(false, false)
  vim.bo[buffer].bufhidden = "hide"
  vim.bo[buffer].swapfile = false
  return true
end

local function start_job()
  if job_id or vim.b[buffer].terminal_job_id then
    job_id = vim.b[buffer].terminal_job_id
    return
  end

  local env = { OMP_NVIM_PID = tostring(vim.fn.getpid()), OMP_NVIM_REVIEW = opts.review and "1" or "0" }
  job_id = vim.fn.jobstart(opts.cmd, {
    term = true,
    env = env,
    on_exit = function(id)
      if job_id == id then
        local exited_buffer = buffer
        job_id, buffer = nil, nil
        split_win, float_win, fullscreen_win, fullscreen_tab, previous_tab = nil, nil, nil, nil, nil
        if exited_buffer and vim.api.nvim_buf_is_valid(exited_buffer) then
          vim.api.nvim_buf_delete(exited_buffer, { force = true })
        end
        set_visible(nil)
      end
    end,
  })
  if job_id <= 0 then
    job_id = nil
    error("omp.nvim: failed to start terminal command")
  end
end

local function split_size(position, size)
  local available = (position == "left" or position == "right") and vim.o.columns or vim.o.lines
  if size < 1 and size > 0 then
    return math.max(1, math.floor(available * size))
  end
  return math.max(1, math.floor(size))
end

local function open_split()
  if valid_win(split_win) then
    vim.api.nvim_set_current_win(split_win)
    set_visible("split")
    return
  end

  ensure_buffer()
  local position = opts.position
  if position == "left" then
    vim.cmd("topleft vertical split")
  elseif position == "right" then
    vim.cmd("botright vertical split")
  elseif position == "top" then
    vim.cmd("topleft split")
  else
    vim.cmd("botright split")
  end
  split_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(split_win, buffer)
  local size = split_size(position, opts.size)
  if position == "left" or position == "right" then
    vim.api.nvim_win_set_width(split_win, size)
  else
    vim.api.nvim_win_set_height(split_win, size)
  end
  start_job()
  set_visible("split")
end

local function open_fullscreen()
  ensure_buffer()
  if valid_tab(fullscreen_tab) then
    vim.api.nvim_set_current_tabpage(fullscreen_tab)
    set_visible("fullscreen")
    return
  end

  previous_tab = vim.api.nvim_get_current_tabpage()
  vim.cmd("tabnew")
  fullscreen_tab = vim.api.nvim_get_current_tabpage()
  fullscreen_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(fullscreen_win, buffer)
  start_job()
  set_visible("fullscreen")
end

local function float_config()
  local columns, lines = vim.o.columns, vim.o.lines - vim.o.cmdheight
  local width, height = math.max(1, math.floor(columns * 0.82)), math.max(1, math.floor(lines * 0.8))
  return {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((lines - height - 2) / 2)),
    col = math.max(0, math.floor((columns - width - 2) / 2)),
    style = "minimal",
    border = "rounded",
  }
end

local function open_float()
  if valid_win(float_win) then
    vim.api.nvim_set_current_win(float_win)
    return
  end
  ensure_buffer()
  float_win = vim.api.nvim_open_win(buffer, true, float_config())
  start_job()
  set_visible("float")
end

local function open_default()
  if opts.floating then
    open_float()
  elseif opts.fullscreen then
    open_fullscreen()
  else
    open_split()
  end
end

local function close_split()
  if valid_win(split_win) and vim.api.nvim_win_get_buf(split_win) == buffer then
    closing_window = true
    vim.api.nvim_win_close(split_win, false)
    closing_window = false
  end
  split_win = nil
  set_visible(nil)
end

function M.setup(user_opts, callback, enabled)
  if autocmd_group then
    vim.api.nvim_del_augroup_by_id(autocmd_group)
  end

  opts = vim.tbl_deep_extend("force", vim.deepcopy(defaults), user_opts or {})
  opts.review = enabled
  assert(
    opts.position == "top" or opts.position == "bottom" or opts.position == "left" or opts.position == "right",
    "omp.nvim: position must be top, bottom, left, or right"
  )
  assert(type(opts.size) == "number" and opts.size > 0, "omp.nvim: size must be a positive number")
  assert(type(opts.cmd) == "table" and #opts.cmd > 0, "omp.nvim: cmd must be a non-empty list")
  on_view = callback
  reported_compact, reported_fullscreen = nil, nil

  autocmd_group = vim.api.nvim_create_augroup("OmpTerminal", { clear = true })
  vim.api.nvim_create_autocmd("VimResized", {
    group = autocmd_group,
    callback = function()
      if valid_win(float_win) then
        vim.api.nvim_win_set_config(float_win, float_config())
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = autocmd_group,
    callback = function(event)
      if closing_window then
        return
      end
      local closed = tonumber(event.match)
      if closed == split_win then
        split_win = nil
        if visible_mode == "split" then
          set_visible(nil)
        end
      elseif closed == fullscreen_win then
        fullscreen_win, fullscreen_tab = nil, nil
        if visible_mode == "fullscreen" then
          set_visible(nil)
        end
      elseif closed == float_win then
        float_win = nil
        set_visible(nil)
      end
    end,
  })
  set_visible(visible_mode)
end

function M.toggle()
  if visible_mode then
    M.hide()
  else
    open_default()
  end
end

function M.focus()
  if visible_mode == "float" and valid_win(float_win) then
    open_float()
  elseif visible_mode == "split" and valid_win(split_win) then
    vim.api.nvim_set_current_win(split_win)
  elseif visible_mode == "fullscreen" and valid_tab(fullscreen_tab) then
    vim.api.nvim_set_current_tabpage(fullscreen_tab)
  else
    open_default()
  end
end

function M.hide()
  if visible_mode == "split" then
    close_split()
  elseif visible_mode == "float" then
    if valid_win(float_win) then
      vim.api.nvim_win_close(float_win, false)
    end
    float_win = nil
    set_visible(nil)
  elseif visible_mode == "fullscreen" then
    if valid_tab(previous_tab) then
      vim.api.nvim_set_current_tabpage(previous_tab)
    end
    if valid_win(fullscreen_win) and vim.api.nvim_win_get_buf(fullscreen_win) == buffer then
      pcall(vim.api.nvim_win_close, fullscreen_win, false)
    end
    fullscreen_tab, fullscreen_win = nil, nil
    set_visible(nil)
  end
end

function M.fullscreen()
  if visible_mode == "fullscreen" then
    M.hide()
    open_split()
    return
  end
  if visible_mode then
    M.hide()
  end
  open_fullscreen()
end

function M.float()
  if visible_mode and visible_mode ~= "float" then
    M.hide()
  end
  open_float()
end

function M.is_fullscreen()
  return visible_mode == "fullscreen"
end

function M.shutdown()
  if autocmd_group then
    pcall(vim.api.nvim_del_augroup_by_id, autocmd_group)
    autocmd_group = nil
  end
  if visible_mode then
    M.hide()
  end
  if job_id then
    pcall(vim.fn.jobstop, job_id)
  end
  job_id, buffer, split_win, fullscreen_tab, fullscreen_win, previous_tab = nil, nil, nil, nil, nil, nil
  float_win = nil
  visible_mode = nil
end

return M
