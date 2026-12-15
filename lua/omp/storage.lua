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
  if current ~= f.new then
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
  if M.read(path) == current and os.time() * 1000 + 1000 < deadline then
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

-- Update even an unmodified buffer for a deleted file, without :edit! or a write autocmd.
function M.sync(path, data)
  local b = buffer(path)
  if not b then
    return
  end
  local text = data or ""
  local dos = text:find("\r\n", 1, true) and not text:find("[^\r]\n")
  if dos then
    text = text:gsub("\r\n", "\n")
  end
  local eol = text:sub(-1) == "\n"
  if eol then
    text = text:sub(1, -2)
  end
  local lines = vim.split(text, "\n", { plain = true })
  if not vim.deep_equal(lines, api.nvim_buf_get_lines(b, 0, -1, false)) then
    api.nvim_buf_set_lines(b, 0, -1, false, lines)
  end
  vim.bo[b].fileformat = dos and "dos" or "unix"
  vim.bo[b].endofline = eol
  vim.bo[b].modified = false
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
    records[path] = { old = f.old, new = f.new, mode = f.mode, issue = f.issue }
  end
  local body = vim.json.encode({ version = 1, root = root, id = id, files = records })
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
    assert(s.version == 1 and s.root == root and type(s.id) == "string" and dest == statefile(s.id))
    for path, f in pairs(s.files) do
      assert(
        M.inside(path)
          and content(f.old)
          and content(f.new)
          and type(f.mode) == "number"
          and (not f.issue or type(f.issue) == "string")
      )
      if not f.issue and M.read(path) ~= f.new then
        f.issue = "changed since snapshot"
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
