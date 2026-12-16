local M = {}
local api = vim.api
local storage = require("omp.storage")
local surface = require("omp.surface")
local conflict = require("omp.conflict")
local document = require("omp.document")
local saves = require("omp.saves")
local reset_saves
local conflicts
local opts, session, peer, root
local files, requests = {}, {}
local serial, compact = 0, false
local references, reference_timer = {}, nil

local function take_references()
  if reference_timer then
    reference_timer:stop()
    reference_timer:close()
    reference_timer = nil
  end
  local pending = references
  references = {}
  return pending
end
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

local function workspace(path)
  root = path
  storage.setup(root)
end
local function refresh()
  surface.refresh(files, conflicts.summary())
end
local function publish()
  storage.save(session, files)
  refresh()
end
local function load(id)
  session, files = storage.restore(id)
  for _, f in pairs(files) do
    document.refresh(f)
  end
  refresh()
end
local queued
local function flush()
  if queued then
    queued = nil
    storage.save(session, files)
  end
end

local function sync(path, disk)
  if storage.sync(path, disk) then
    conflicts.capture(path, disk)
    return true
  end
  return false
end
local function update(path, f, background)
  document.refresh(f)
  if not document.pending(f) then
    files[path] = nil
  else
    files[path] = f
  end
  if not background then
    queued = nil
    publish()
  elseif not queued then
    local token = {}
    queued = token
    vim.schedule(function()
      if queued == token then
        queued = nil
        publish()
      end
    end)
  end
end
local function change(event)
  local path = event.file
  if not storage.inside(path)
      or (type(event.old) ~= "string" and event.old ~= false)
      or (type(event.new) ~= "string" and event.new ~= false)
      or type(event.mode) ~= "number"
      or (event.issue ~= nil and type(event.issue) ~= "string") then
    return
  end
  local f = files[path]
  local disk = storage.read(path)
  if event.origin == "user" and not event.issue and disk == event.new then
    if f and f.disk ~= disk then
      document.user_saved(f, event.old, disk)
      update(path, f, true)
    end
    return
  end
  if f and f.disk == disk and (event.new ~= disk or not event.issue) then
    return
  end
  -- Delayed observations are not authority for the current disk revision.
  local issue = event.issue
  if disk ~= event.new then
    issue = issue or "disk changed after observation"
  elseif event.origin and event.origin ~= "agent" then
    issue = issue or "unattributed write"
  end
  local origin = not issue and "agent" or "unknown"
  f = document.observe(f, event.old, event.new, event.mode, origin, issue)
  if disk ~= nil then
    conflicts.observe(path, disk)
  end
  if not conflicts.pending(path) and disk ~= nil and disk == f.disk then
    sync(path, disk)
  end
  update(path, f, true)
end

local function user_written(path, before, result)
  if result ~= nil then
    conflicts.capture(path, result)
  end
  local f = files[path]
  if f and result ~= nil and result ~= f.disk then
    document.user_saved(f, before, result)
    update(path, f, true)
  end
end

local function excerpt(s)
  if s == false then
    return "<absent>"
  end
  return vim.fn.strcharpart(s, 0, 600)
end
local function apply(req, deadline)
  local path, f, h = req.path, req.file, req.hunk
  if files[path] ~= f or req.revision ~= f.revision then
    return "stale selection"
  end
  if conflicts.pending(path) then
    return "resolve and save the write conflict first"
  end
  if not storage.clean(path) then
    return "unsaved or non-editable buffer"
  end
  if f.issue and (not req.accept or h) then
    return f.issue
  end
  if not f.issue and storage.read(path) ~= f.disk then
    f.issue = "disk changed"
    update(path, f)
    return f.issue
  end
  if not req.accept and not h and f.blocked and #f.hunks == 0 then
    return f.blocked
  end
  local result, restored, rejected = document.decision(f, h, req.accept)
  if req.accept then
    f.baseline = result
    if not h then
      f.issue, f.blocked = nil, nil
    end
  else
    if not storage.replace(path, f, result, deadline) then
      return "unsafe or failed write"
    end
    f.disk = result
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
    sync(path, result)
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
      return done(apply({ path = path, file = f, hunk = h, revision = f.revision, accept = true }))
    end
    return done("resume this OMP session before rejecting")
  end
  serial = serial + 1
  local id = serial
  requests[id] = {
    path = path,
    file = f,
    hunk = h,
    revision = f.revision,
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
  local rev = f.revision
  local row = vim.fn.line(".")
  for _, h in ipairs(f.hunks) do
    local first = surface.row(f, h)
    if row >= first and row < first + math.max(1, h[4]) then
      if reason then
        vim.ui.input({ prompt = "Reject reason: " }, function(value)
          if value == nil then
            return
          end
          if files[path] ~= f or rev ~= f.revision then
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
    pending[path] = f.revision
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
    if not files[path] or files[path].revision ~= rev then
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
    if f.issue or f.blocked then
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
        refresh()
      end
    end)
  end
end
function M.reference(path, first, last)
  local message = { type = "reference", file = path, first = first, last = last }
  if send(peer, message) then
    return
  end
  references[#references + 1] = message
  if not reference_timer then
    reference_timer = vim.defer_fn(function()
      reference_timer = nil
      references = {}
      warn("could not attach file reference: OMP did not connect")
    end, 10000)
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
  if reset_saves then
    reset_saves()
  end
  for id in pairs(requests) do
    complete(id)
  end
end
function M.receive(pipe, msg)
  if not opts or type(msg) ~= "table" or type(msg.session) ~= "string" then
    return
  end
  if msg.type == "session" then
    local next_root = type(msg.cwd) == "string" and vim.uv.fs_realpath(msg.cwd)
    if opts.enabled and not next_root then
      return
    end
    flush()
    if peer then
      M.disconnect(peer)
    end
    peer = pipe
    if opts.enabled and (msg.session ~= session or next_root ~= root) then
      if next_root ~= root then
        conflicts.clear()
        workspace(next_root)
        conflicts.reseed()
      end
      load(msg.session)
    else
      session = msg.session
      if opts.enabled then
        for path, f in pairs(files) do
          local disk = storage.read(path)
          if disk ~= f.disk then
            f.issue, f.origin = "changed while disconnected", "unknown"
            if disk ~= nil then
              conflicts.observe(path, disk)
            end
            document.refresh(f)
          end
        end
        publish()
      end
    end
    for _, message in ipairs(take_references()) do
      send(peer, message)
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
  take_references()
  if peer then
    M.disconnect(peer)
  end
  if reset_saves then
    reset_saves()
    reset_saves = nil
  end
  if opts and opts.enabled then
    flush()
    conflicts.clear()
    conflicts = nil
    surface.shutdown()
  end
  opts = nil
  session, root, files = nil, nil, {}
end
function M.setup(config, actions, group)
  M.shutdown()
  opts = config
  if not opts.enabled then
    return
  end
  workspace(vim.uv.fs_realpath(vim.fn.getcwd()))
  surface.setup(opts, actions)
  local instance, redraw_pending
  instance = conflict.new(opts, group, function()
    if not redraw_pending then
      redraw_pending = true
      vim.schedule(function()
        redraw_pending = false
        if conflicts == instance then
          refresh()
        end
      end)
    end
  end, sync)
  conflicts = instance
  load(nil)
  reset_saves = saves.new(group, function(message)
    return send(peer, message)
  end, function(path)
    return root and vim.fs.relpath(root, path)
  end, user_written)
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
          if f and not f.issue and storage.read(path) ~= f.disk then
            f.issue = "disk changed"
            document.refresh(f)
            publish()
          else
            refresh()
          end
        end)
      end
    end,
  })
end
return M
