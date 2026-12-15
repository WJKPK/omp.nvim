local omp = require("omp")
local review = require("omp.review")
local surface = require("omp.surface")
local uv, api = vim.uv, vim.api

local function eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error((msg or "values differ") .. ": expected " .. vim.inspect(expected) .. ", got " .. vim.inspect(actual), 2)
  end
end
local function ok(value, msg)
  if not value then
    error(msg or "expected success", 2)
  end
end
local function wait(value, timeout)
  ok(vim.wait(timeout or 2000, value, 20), "timed out")
end
local function write_disk(path, text)
  if text == false then
    vim.fn.delete(path)
    return
  end
  local fd = uv.fs_open(path, "w", 420)
  ok(fd ~= nil, "open for write")
  uv.fs_write(fd, text, -1)
  uv.fs_close(fd)
end
local function read_disk(path)
  local st = uv.fs_stat(path)
  if not st then
    return false
  end
  local fd = uv.fs_open(path, "r", 0)
  local data = st.size > 0 and uv.fs_read(fd, st.size, 0) or ""
  uv.fs_close(fd)
  return data
end

-- Workspace, state dir and a fake OMP peer that answers lock requests.
local state = vim.fs.normalize(vim.fn.tempname())
vim.env.XDG_STATE_HOME = state
vim.fn.mkdir(state, "p")
local dir = vim.fs.normalize(vim.fn.tempname())
vim.fn.mkdir(dir, "p")

local peer, id, server, accepted
local function start_session()
  if peer and not peer:is_closing() then
    peer:close()
  end
  if server then
    server:close()
  end
  local sock = dir .. "/fake-" .. vim.fn.rand() .. ".sock"
  server = uv.new_pipe(false)
  ok(server:bind(sock) ~= nil, "bind fake socket")
  server:listen(4, function()
    accepted = uv.new_pipe(false)
    server:accept(accepted)
    local buf = ""
    accepted:read_start(function(_err, chunk)
      if not chunk then
        return
      end
      buf = buf .. chunk
      while true do
        local nl = buf:find("\n", 1, true)
        if not nl then
          break
        end
        local line = buf:sub(1, nl - 1)
        buf = buf:sub(nl + 1)
        local msg = vim.json.decode(line)
        if msg.type == "lock" then
          -- Simulate the OMP extension granting the review lease. Defer out
          -- of the fast-event context so Neovim APIs are usable.
          vim.schedule(function()
            review.receive(peer, {
              type = "grant",
              request = msg.request,
              session = msg.session,
              ["until"] = os.time() * 1000 + 4000,
            })
          end)
        end
      end
    end)
  end)
  peer = uv.new_pipe(false)
  ok(peer:connect(sock) ~= nil, "connect fake socket")
  id = "omp-review-test"
  review.receive(peer, { type = "session", session = id, cwd = dir })
  wait(function()
    return review.status().connected and accepted ~= nil
  end)
end

-- Inject a change event and make the disk match the observed content, as a
-- real agent tool call would.
local function edit(path, old, new, issue)
  write_disk(path, new)
  review.receive(peer, {
    type = "change",
    session = id,
    file = path,
    old = old,
    new = new,
    mode = 420,
    issue = issue,
  })
  wait(function()
    return review.status().files > 0 or review.status().issues > 0
  end)
end

-- accept/reject act on the current buffer, so focus the target file first.
local function focus(path)
  vim.cmd.edit(path)
  vim.wait(150) -- let buffer autocmds settle before acting on the file
end

-- Resolve everything pending so later sections start from a clean slate.
local function clear()
  review.accept_all()
  wait(function()
    return review.status().files == 0
  end, 3000)
end

omp.setup({ terminal = { cmd = { "true" } } })
vim.cmd.cd(dir) -- Session discovery happens after Neovim starts elsewhere.

-- T1: sequential hunks, accept one, reject the other.
local a = dir .. "/a"
write_disk(a, "base\nuser\nmiddle\nend\n")
vim.cmd.edit(a)
start_session()
edit(a, "base\nuser\nmiddle\nend\n", "agent\nuser\nmiddle\nend\n")
edit(a, "agent\nuser\nmiddle\nend\n", "agent\nuser\nagent-middle\nend\n")
eq(review.status().hunks, 2, "two pending hunks")
api.nvim_win_set_cursor(0, { 1, 0 })
review.accept_hunk()
wait(function()
  return review.status().hunks == 1
end)
eq(read_disk(a), "agent\nuser\nagent-middle\nend\n", "accept leaves disk unchanged")
api.nvim_win_set_cursor(0, { 3, 0 })
review.reject_hunk()
wait(function()
  return review.status().files == 0
end)
eq(read_disk(a), "agent\nuser\nmiddle\nend\n", "only second hunk reversed")
edit(a, "agent\nuser\nmiddle\nend\n", "agent\nuser\nmiddle\nagent-end\n")
eq(review.status().hunks, 1, "later edit pending")
review.accept_file()
wait(function()
  return review.status().files == 0
end)

local gap = dir .. "/gap"
local base = "one\ntwo\nthree\nfour\nfive\nsix\n"
local cases = {
  { "one\ntwo\n\nthree\nfour\nfive\nchanged\n", 3, 7, "one\ntwo\n\nthree\nfour\nfive\nsix\n" },
  { "one\ntwo\nfour\nfive\nchanged\n", nil, 3, "one\ntwo\nthree\nfour\nfive\nchanged\n" },
  { "changed\ntwo\nthree\nfour\nfive\nsix", nil, 6, "changed\ntwo\nthree\nfour\nfive\nsix\n" },
}
for _, case in ipairs(cases) do
  local observed, accept_row, reject_row, expected = unpack(case, 1, 4)
  edit(gap, base, observed)
  focus(gap)
  eq(review.status().hunks, 2, "independent hunks")
  if accept_row then
    api.nvim_win_set_cursor(0, { accept_row, 0 })
    review.accept_hunk()
    wait(function()
      return review.status().hunks == 1
    end)
  end
  api.nvim_win_set_cursor(0, { reject_row, 0 })
  review.reject_hunk()
  wait(function()
    return read_disk(gap) == expected
  end)
  clear()
end

-- T2: creation, deletion, empty files.
local created = dir .. "/created"
local deleted = dir .. "/deleted"
write_disk(deleted, "gone\n")
edit(created, false, "new\n")
eq(review.status().files, 1, "creation pending")
focus(created)
review.reject_file()
wait(function()
  return vim.fn.filereadable(created) == 0
end)
eq(vim.fn.filereadable(created), 0, "creation reversal restores absence")
edit(deleted, "gone\n", false)
focus(deleted)
review.reject_file()
wait(function()
  return read_disk(deleted) == "gone\n"
end)
eq(read_disk(deleted), "gone\n", "deletion reversal restores content")
edit(created, false, "created\n")
focus(created)
review.accept_file()
wait(function()
  return vim.fn.filereadable(created) == 1
end)
eq(vim.fn.filereadable(created), 1, "creation accepted")
edit(deleted, "gone\n", false)
focus(deleted)
review.accept_file()
wait(function()
  return vim.fn.filereadable(deleted) == 0
end)
eq(vim.fn.filereadable(deleted), 0, "deletion accepted")
for _, pair in ipairs({ { false, "" }, { "", false } }) do
  edit(created, pair[1], pair[2])
  focus(created)
  eq(review.status().hunks, 1, "empty-file change is selectable")
  review.reject_hunk()
  wait(function()
    return review.status().files == 0
  end)
  eq(read_disk(created), pair[1], "empty-file reversal preserves existence")
end

-- T3: unsafe concurrent changes are refused without touching content.
clear()
local unsafe = dir .. "/unsafe"
write_disk(unsafe, "base\n")
edit(unsafe, "base\n", "agent\n")
focus(unsafe)
vim.bo.modified = true
local before = read_disk(unsafe)
review.reject_file()
vim.wait(200)
eq(read_disk(unsafe), before, "modified buffer protected")
vim.cmd("bdelete!")
clear()

local newer = dir .. "/newer"
edit(newer, "base\n", "agent\n")
write_disk(newer, "external\n")
focus(newer)
vim.wait(200)
review.reject_file()
vim.wait(200)
eq(read_disk(newer), "external\n", "newer disk revision protected")
focus(newer)
review.accept_file()
vim.wait(200)
clear()

local uncertain = dir .. "/uncertain"
edit(uncertain, false, "uncertain\n", "unattributed write")
focus(uncertain)
vim.wait(200)
local uncertain_before = read_disk(uncertain)
review.reject_file()
vim.wait(200)
eq(read_disk(uncertain), uncertain_before, "uncertain write not reversed")
focus(uncertain)
review.accept_file()
vim.wait(200)
clear()

-- T4: shell/discovered change observed without a native edit event.
clear()
local shell = dir .. "/shell"
edit(shell, false, "shell\n", "unattributed write")
eq(review.status().files, 1, "shell change observed")
focus(shell)
review.accept_file()
wait(function()
  return review.status().files == 0
end)
edit(shell, "shell\n", "second\n")
eq(review.status().files, 1, "later shell edit pending")
focus(shell)
review.accept_file()
wait(function()
  return review.status().files == 0
end)

-- T5: quickfix lifecycle and ownership.
local q1, q2 = dir .. "/q1", dir .. "/q2"
vim.cmd.edit(q1)
vim.fn.setqflist({}, "f")
vim.fn.setqflist({}, " ", { title = "older" })
vim.fn.setqflist({}, " ", { title = "newer" })
local newer = vim.fn.getqflist({ id = 0 }).id
vim.cmd.colder()
edit(q1, false, "one\n")
edit(q2, false, "two\n")
surface.open()
local qf = vim.fn.getqflist({ id = 0, items = 0, title = 0 })
ok(qf.id ~= 0, "owned list created")
eq(#qf.items, 2, "two files listed")
eq(vim.fn.getqflist({ id = newer, title = 0 }).title, "newer", "opening review preserves newer history")
vim.fn.setqflist({}, " ", { title = "unrelated", items = { { filename = q1, lnum = 1, text = "diagnostic" } } })
local unrelated = vim.fn.getqflist({ id = 0 }).id
edit(dir .. "/q3", false, "three\n")
wait(function()
  return #vim.fn.getqflist({ id = qf.id, items = 0 }).items == 3
end)
local current = vim.fn.getqflist({ id = 0, items = 0, title = 0 })
eq(current.id, unrelated, "background review preserves the current list")
eq(current.title, "unrelated", "background review preserves the unrelated title")
eq(current.items[1].text, "diagnostic", "background review preserves unrelated items")
review.accept_all()
wait(function()
  return review.status().files == 0
end)

-- T8: persistence and restoration across engine recreation.
local saved = dir .. "/saved"
write_disk(saved, "old\n")
edit(saved, "old\n", "new\n")
eq(review.status().files, 1, "pending before reload")
vim.wait(300) -- let the debounced publish persist the snapshot
omp.setup({ terminal = { cmd = { "true" } } })
start_session()
local restored = review.status()
eq(restored.files, 1, "pending restored")
focus(saved)
review.accept_file()
wait(function()
  return review.status().files == 0
end)

if peer and not peer:is_closing() then
  peer:close()
end
if server then
  server:close()
end
vim.fn.delete(dir, "rf")
vim.fn.delete(state, "rf")
print("PASS: review regression tests")
