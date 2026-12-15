local M = {}
local api = vim.api
local storage = require("omp.storage")
local surface = require("omp.surface")
local opts, session, peer, root
local files, requests = {}, {}
local serial, compact = 0, false
local function warn(msg)
  vim.notify("OMP: " .. msg, vim.log.levels.WARN)
end
local function send(pipe, data)
  if not pipe or pipe:is_closing() then
    return false
  end
  data.session = session
  return pipe:write(vim.json.encode(data) .. "\n") ~= nil
end

-- vim.diff indices use zero-based original/new slices. Do not fabricate a
-- deletion for an empty-file insertion; it would reverse into empty content.
local function diff(f)
  if f.issue and f.issue ~= "unattributed write" then
    f.hunks = {}
    return
  end
  f.hunks = vim.diff(f.old or "", f.new or "", { result_type = "indices", algorithm = "histogram" })
end
local function publish()
  storage.save(session, files)
  surface.refresh(files)
end
local function load(id)
  session, files = storage.restore(id)
  for _, f in pairs(files) do
    diff(f)
  end
  surface.refresh(files)
end
local queued = false
local function update(path, f, background)
  if f.old == f.new and (not f.issue or f.issue == "unattributed write") then
    files[path] = nil
  else
    diff(f)
    files[path] = f
  end
  if not background then
    publish()
  elseif not queued then
    queued = true
    vim.schedule(function()
      queued = false
      if opts and opts.enabled then
        publish()
      end
    end)
  end
end
local function change(event)
  local path = event.file
  if not storage.inside(path) then
    return
  end
  local f = files[path] or { old = event.old, new = event.old, mode = event.mode }
  if files[path] and f.new == event.new and event.old ~= event.new then
    return
  end
  if f.new ~= event.old then
    f.issue = "overlapping revisions"
  end
  f.issue = f.issue or event.issue
  f.new = event.new
  if (not f.issue or f.issue == "unattributed write") and storage.read(path) == f.new then
    storage.sync(path, f.new)
  end
  update(path, f, true)
end

-- Line-based hunk reconstruction. Decisions are applied one at a time and
-- f.hunks is re-diffed after every decision, so indices are always fresh
-- relative to f.old/f.new. vim.diff indices are converted in decision().
local function split_lines(text)
  if not text or text == "" then
    return {}, false
  end
  local eol = text:sub(-1) == "\n"
  local lines = vim.split(text, "\n", { plain = true })
  if eol then
    table.remove(lines)
  end
  return lines, eol
end
local function join_lines(lines, eol)
  if #lines == 0 then
    return ""
  end
  local text = table.concat(lines, "\n")
  return eol and text .. "\n" or text
end
local function region(text, start, count)
  local lines = split_lines(text)
  local out = {}
  for i = start + 1, start + count do
    out[#out + 1] = lines[i] or ""
  end
  return table.concat(out, "\n")
end
-- Replace the 0-based line range [start, start+count) of base with repl.
local function splice(base, start, count, repl)
  local blines, beol = split_lines(base)
  local rlines = split_lines(repl)
  local out = {}
  for i = 1, start do
    out[#out + 1] = blines[i] or ""
  end
  for i = 1, #rlines do
    out[#out + 1] = rlines[i]
  end
  for i = start + count + 1, #blines do
    out[#out + 1] = blines[i]
  end
  return join_lines(out, beol)
end
local function decision(f, h, accept)
  local a, b = f.old, f.new
  if not h or #f.hunks == 1 then
    if accept then
      return b, b, a
    end
    return a, a, b
  end
  -- vim.diff indices are 1-based line numbers; 0 marks an insertion point
  -- before the first line. Convert to the 0-based offsets splice() expects.
  local function zero(i)
    return i == 0 and 0 or i - 1
  end
  local i, ci, j, cj = zero(h[1]), h[2], zero(h[3]), h[4]
  if accept then
    -- Adopt the observed region into the accepted baseline.
    local result = splice(a, i, ci, region(b, j, cj))
    return result, region(b, j, cj), region(a, i, ci)
  end
  -- Reverse the observed region back to the accepted baseline.
  local result = splice(b, j, cj, region(a, i, ci))
  return result, region(a, i, ci), region(b, j, cj)
end
local function excerpt(s)
  if s == false then
    return "<absent>"
  end
  return vim.fn.strcharpart(s, 0, 600)
end
local function apply(req, deadline)
  local path, f, h = req.path, req.file, req.hunk
  if files[path] ~= f or not vim.deep_equal(req.revision, f.hunks) then
    return "stale selection"
  end
  if not storage.clean(path) then
    return "unsaved or non-editable buffer"
  end
  if f.issue and (not req.accept or h) then
    return f.issue
  end
  if not f.issue and storage.read(path) ~= f.new then
    f.issue = "disk changed"
    update(path, f)
    return f.issue
  end
  -- decision() always yields a result (false marks a deletion reversal).
  local result, restored, rejected = decision(f, h, req.accept)
  if req.accept then
    f.old = result
    f.issue = nil
  else
    if not storage.replace(path, f, result, deadline) then
      return "unsafe or failed write"
    end
    f.new = result
    req.changed = true
    req.content = result ~= false and vim.fn.sha256(result) or false
    if opts.feedback then
      req.feedback = ("%s:%d\nRejected: %s\nRestored: %s\nReason: %s"):format(
        path,
        h and math.max(1, h[3]) or 1,
        excerpt(rejected),
        excerpt(restored),
        excerpt(req.reason or "")
      )
    end
    storage.sync(path, result)
  end
  update(path, f)
end
local function complete(id, deadline)
  local req = requests[id]
  if not req then
    return
  end
  requests[id] = nil
  if not req.timer:is_closing() then
    req.timer:stop()
    req.timer:close()
  end
  local err = "busy or disconnected"
  if deadline then
    local _, result = pcall(apply, req, deadline)
    err = result
    send(
      peer,
      { type = "release", request = id, changed = req.changed, content = req.content, feedback = req.feedback }
    )
  end
  req.done(err)
end
local function request(path, h, accept, reason, done)
  local f = files[path]
  if not f then
    return done("no pending change")
  end
  if not peer then
    if accept then
      return done(apply({ path = path, file = f, hunk = h, revision = f.hunks, accept = true }))
    end
    return done("resume this OMP session before rejecting")
  end
  serial = serial + 1
  local id = serial
  requests[id] = {
    path = path,
    file = f,
    hunk = h,
    revision = f.hunks,
    accept = accept,
    reason = reason,
    done = done,
    timer = vim.defer_fn(function()
      complete(id)
    end, 4500),
  }
  if not send(peer, { type = "lock", file = path, request = id }) then
    complete(id)
  end
end
local function report(err)
  if err then
    warn(err)
  end
end
local function current()
  return api.nvim_buf_get_name(0)
end
local function hunk(accept, reason)
  local path = current()
  local f = files[path]
  if not f then
    return warn("no pending change")
  end
  local rev = f.hunks
  local row = vim.fn.line(".")
  for _, h in ipairs(rev) do
    local first = surface.row(f, h)
    if row >= first and row < first + math.max(1, h[4]) then
      if reason then
        vim.ui.input({ prompt = "Reject reason: " }, function(value)
          if value == nil then
            return
          end
          if files[path] ~= f or rev ~= f.hunks then
            return warn("stale selection")
          end
          request(path, h, false, value, report)
        end)
      else
        request(path, h, accept, nil, report)
      end
      return
    end
  end
  warn("cursor is not on a pending hunk")
end
local function all(accept)
  local pending, failed = {}, {}
  for path, f in pairs(files) do
    pending[path] = f.hunks
  end
  local total = vim.tbl_count(pending)
  local function step()
    local path, rev = next(pending)
    if not path then
      vim.notify(
        ("OMP: %d/%d resolved%s"):format(
          total - #failed,
          total,
          #failed > 0 and "\n" .. table.concat(failed, "\n") or ""
        )
      )
      return
    end
    pending[path] = nil
    local function done(err)
      if err then
        table.insert(failed, path .. ": " .. err)
      end
      vim.schedule(step)
    end
    if not files[path] or files[path].hunks ~= rev then
      return done("stale selection")
    end
    request(path, nil, accept, nil, done)
  end
  step()
end
function M.accept_hunk()
  hunk(true)
end
function M.reject_hunk()
  hunk(false)
end
function M.reject_with_reason()
  hunk(false, true)
end
function M.accept_file()
  request(current(), nil, true, nil, report)
end
function M.reject_file()
  request(current(), nil, false, nil, report)
end
function M.accept_all()
  all(true)
end
function M.reject_all()
  all(false)
end
function M.status()
  local n, issues = 0, 0
  for _, f in pairs(files) do
    n = n + #f.hunks
    if f.issue then
      issues = issues + 1
    end
  end
  return { files = vim.tbl_count(files), hunks = n, issues = issues, session = session, connected = peer ~= nil }
end
function M.view(on, fullscreen)
  compact = on
  send(peer, { type = "view", compact = on })
  if opts and opts.enabled and not fullscreen then
    vim.schedule(function()
      if opts and opts.enabled then
        surface.refresh(files)
      end
    end)
  end
end
function M.subscribe(pipe)
  if opts then
    send(pipe, { type = "subscribe", pid = vim.fn.getpid(), enabled = opts.enabled, compact = compact })
  end
end
function M.disconnect(pipe)
  if pipe ~= peer then
    return
  end
  peer = nil
  for id in pairs(requests) do
    complete(id)
  end
end
function M.receive(pipe, msg)
  if not opts or type(msg) ~= "table" or type(msg.session) ~= "string" then
    return
  end
  if msg.type == "session" then
    if queued then
      storage.save(session, files)
    end
    if peer then
      M.disconnect(peer)
    end
    peer = pipe
    if opts.enabled and msg.session ~= session then
      load(msg.session)
    else
      session = msg.session
    end
  elseif peer == pipe and session == msg.session then
    if msg.type == "change" and opts.enabled then
      change(msg)
    elseif msg.type == "warning" then
      warn(msg.message)
    elseif msg.type == "grant" then
      complete(msg.request, msg["until"])
    elseif msg.type == "busy" then
      complete(msg.request)
    end
  end
end
function M.shutdown()
  if peer then
    M.disconnect(peer)
  end
  if opts and opts.enabled then
    if queued then
      storage.save(session, files)
    end
    surface.shutdown()
  end
  opts = nil
  session, files = nil, {}
end
function M.setup(config, actions, group)
  M.shutdown()
  opts = config
  root = vim.uv.fs_realpath(vim.fn.getcwd())
  if not opts.enabled then
    return
  end
  storage.setup(root)
  surface.setup(opts, actions)
  load(nil)
  api.nvim_create_autocmd({ "BufEnter", "BufReadPost", "BufModifiedSet", "BufWritePost" }, {
    group = group,
    callback = function(ev)
      local path = api.nvim_buf_get_name(ev.buf)
      if files[path] then
        vim.schedule(function()
          if not opts or not opts.enabled then
            return
          end
          local f = files[path]
          if f and not f.issue and storage.read(path) ~= f.new then
            f.issue = "disk changed"
            diff(f)
            publish()
          else
            surface.refresh(files)
          end
        end)
      end
    end,
  })
end
return M
