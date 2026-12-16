local M = {}
local api, uv = vim.api, vim.uv
local storage = require("omp.storage")
local document = require("omp.document")

local function owned_path(ev)
  if vim.bo[ev.buf].buftype ~= "" then
    return
  end
  local path = uv.fs_realpath(ev.match) or vim.fn.fnamemodify(ev.match, ":p")
  local name = api.nvim_buf_get_name(ev.buf)
  if storage.inside(path) and (name == path or uv.fs_realpath(name) == path) then
    return path
  end
end

local function matches_buffer(buf, disk)
  local bo = vim.bo[buf]
  if type(disk) ~= "string" or bo.binary or bo.bomb or bo.fileformat == "mac"
      or (bo.fileencoding ~= "" and bo.fileencoding ~= "utf-8") then
    return false
  end
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local sep = bo.fileformat == "dos" and "\r\n" or "\n"
  local text = table.concat(lines, sep)
  if #lines == 1 and text == "" and disk == "" then
    return true
  end
  return disk == text .. ((bo.endofline or bo.fixendofline) and sep or "")
end

function M.new(group, send, relative, written)
  local serial, batch, writes = 0, nil, {}
  local function notify(path)
    local name = relative(path)
    if not name or name:match("^%.git/") then
      return
    end
    if not batch then
      local pending = {}
      batch = pending
      vim.defer_fn(function()
        if batch == pending then
          batch = nil
          local files = vim.tbl_keys(pending)
          table.sort(files)
          send({ type = "saved", files = files })
        end
      end, 250)
    end
    batch[name] = true
  end

  local function before_write(ev)
    writes[ev.buf] = nil
    local path = owned_path(ev)
    if not path or not relative(path) then
      return
    end
    local before = storage.read(path)
    if before == nil then
      return
    end
    serial = serial + 1
    writes[ev.buf] = { path = path, before = before, operation = serial }
    send({ type = "write_started", file = path, operation = serial, before = document.id(before) })
  end

  local function after_write(ev)
    local write = writes[ev.buf]
    writes[ev.buf] = nil
    local path = owned_path(ev)
    if not path or not relative(path) then
      return
    end
    if write and write.path == path then
      local disk = storage.read(path)
      if not matches_buffer(ev.buf, disk) then
        disk = nil
      end
      send({
        type = "write_finished",
        file = path,
        operation = write.operation,
        before = document.id(write.before),
        after = document.id(disk),
      })
      written(path, write.before, disk)
    end
    notify(path)
  end

  api.nvim_create_autocmd("BufWritePre", { group = group, callback = before_write })
  api.nvim_create_autocmd("BufWritePost", { group = group, callback = after_write })
  api.nvim_create_autocmd("BufUnload", {
    group = group,
    callback = function(ev)
      writes[ev.buf] = nil
    end,
  })
  return function()
    batch, writes = nil, {}
  end
end

return M
