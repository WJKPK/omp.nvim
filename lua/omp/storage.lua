local M = {}
local uv, api = vim.uv, vim.api
local root, dir

function M.setup(workspace)
  root = workspace
  dir = vim.fn.stdpath("state") .. "/omp-review/" .. vim.fn.sha256(root)
end

function M.inside(path)
  return type(path) == "string"
    and vim.startswith(path, root .. "/")
    and vim.fs.normalize(path, { expand_env = false }) == path
    and not path:find("[%c]")
end

function M.read(path)
  if not M.inside(path) or uv.fs_realpath(vim.fs.dirname(path)) ~= vim.fs.dirname(path) then
    return nil
  end
  local st, _, err = uv.fs_lstat(path)
  if not st then
    if err == "ENOENT" then
      return false
    end
    return nil
  end
  if st.type ~= "file" or st.size > 524288 or st.nlink ~= 1 then
    return nil
  end
  local fd = uv.fs_open(path, "r", 0)
  if not fd then
    return nil
  end
  local data = uv.fs_read(fd, st.size, 0)
  uv.fs_close(fd)
  if data and #data == st.size then
    return data, st.mode
  end
end

local function stage(path, data, mode)
  local fd, tmp = uv.fs_mkstemp(path .. ".XXXXXX")
  if not fd then
    return
  end
  local ok = uv.fs_write(fd, data, 0) == #data and uv.fs_fchmod(fd, bit.band(mode, 511))
  uv.fs_close(fd)
  if ok then
    return tmp
  end
  uv.fs_unlink(tmp)
end

-- Recheck after staging. link, unlike rename, cannot replace a concurrent creation.
function M.replace(path, f, data, deadline)
  local current, mode = M.read(path)
  if current ~= f.disk then
    return false
  end
  local tmp
  if data ~= false then
    tmp = stage(path, data, mode or f.mode)
    if not tmp then
      return false
    end
  end
  local ok = false
  if M.read(path) == f.disk and os.time() * 1000 + 1000 < deadline then
    if data == false then
      ok = uv.fs_unlink(path)
    elseif current == false then
      ok = uv.fs_link(tmp, path)
    else
      ok = uv.fs_rename(tmp, path)
    end
  end
  if tmp and (not ok or current == false) then
    uv.fs_unlink(tmp)
  end
  return ok and M.read(path) == data
end

local function buffer(path)
  local found
  for _, b in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(b) then
      local name = api.nvim_buf_get_name(b)
      if name == path or (vim.bo[b].buftype == "" and uv.fs_realpath(name) == path) then
        if found or vim.bo[b].modified or vim.bo[b].buftype ~= "" or not vim.bo[b].modifiable then
          return false
        end
        found = b
      end
    end
  end
  return found
end

function M.clean(path)
  return buffer(path) ~= false
end

-- Reload an existing clean file through Neovim so it knows the current
-- disk timestamp. A deleted file has no native reload result.
function M.sync(path, data)
  local b = buffer(path)
  if b == false or M.read(path) ~= data then
    return false
  end
  if not b then
    return true
  end
  if data ~= false then
    local ok = pcall(api.nvim_buf_call, b, function()
      vim.cmd("silent keepalt keepjumps noautocmd edit")
    end)
    return ok and M.read(path) == data
  end
  if not vim.deep_equal({ "" }, api.nvim_buf_get_lines(b, 0, -1, false)) then
    api.nvim_buf_set_lines(b, 0, -1, false, { "" })
  end
  vim.bo[b].fileformat = "unix"
  vim.bo[b].endofline = false
  vim.bo[b].modified = false
  return true
end

local function statefile(id)
  return dir .. "/" .. vim.fn.sha256(id) .. ".json"
end
function M.save(id, files)
  if not id then
    return
  end
  local dest = statefile(id)
  if not next(files) then
    uv.fs_unlink(dest)
    return
  end
  vim.fn.mkdir(dir, "p", 448)
  local records = {}
  for path, f in pairs(files) do
    records[path] = {
      baseline = f.baseline,
      disk = f.disk,
      origin = f.origin,
      mode = f.mode,
      issue = f.issue,
      blocked = f.blocked,
    }
  end
  local body = vim.json.encode({ version = 2, root = root, id = id, files = records })
  local tmp = stage(dest, vim.fn.sha256(body) .. "\n" .. body, 384)
  if not tmp or not uv.fs_rename(tmp, dest) then
    if tmp then
      uv.fs_unlink(tmp)
    end
    vim.notify("OMP: could not persist review", vim.log.levels.ERROR)
  end
end

local function content(v)
  return type(v) == "string" or v == false
end
function M.restore(id)
  local dest = id and statefile(id)
  if not dest and uv.fs_stat(dir) then
    local newest = 0
    for name in vim.fs.dir(dir) do
      local file = dir .. "/" .. name
      local st = uv.fs_lstat(file)
      if name:match("^%x+%.json$") and st and st.type == "file" and st.mtime.sec >= newest then
        newest = st.mtime.sec
        dest = file
      end
    end
  end
  if not dest then
    return id, {}
  end
  local fd = io.open(dest, "rb")
  if not fd then
    return id, {}
  end
  local hash, body = fd:read("*l", "*a")
  fd:close()
  local ok, state = pcall(function()
    assert(body and hash == vim.fn.sha256(body))
    local s = vim.json.decode(body)
    assert((s.version == 1 or s.version == 2) and s.root == root and type(s.id) == "string" and dest == statefile(s.id))
    assert(type(s.files) == "table")
    for path, f in pairs(s.files) do
      assert(M.inside(path) and type(f) == "table")
      if s.version == 1 then
        f.baseline, f.disk = f.old, f.new
        f.origin, f.blocked = nil, nil
        f.old, f.new = nil, nil
      end
      assert(
        content(f.baseline)
          and content(f.disk)
          and type(f.mode) == "number"
          and (f.origin == nil or type(f.origin) == "string")
          and (f.issue == nil or type(f.issue) == "string")
          and (f.blocked == nil or type(f.blocked) == "string")
      )
      if M.read(path) ~= f.disk then
        f.issue = "changed since snapshot"
        f.origin = "unknown"
      end
    end
    return s
  end)
  if ok then
    return state.id, state.files
  end
  vim.notify("OMP: ignored invalid review snapshot", vim.log.levels.WARN)
  return id, {}
end
return M
