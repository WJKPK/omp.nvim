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
local saves, write_events = {}, {}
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
        if msg.type == "saved" then
          saves[#saves + 1] = msg
        end
        if msg.type == "write_started" or msg.type == "write_finished" then
          write_events[#write_events + 1] = msg
        end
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

local ns = api.nvim_get_namespaces()["omp.review"]
local hint = "za Accept · co Reject · cr Reject with reason · ]x Next"
local function hints()
  local found = {}
  for _, mark in ipairs(api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
    local lines = mark[4].virt_lines
    if lines and lines[1][1][2] == "Comment" then
      found[#found + 1] = { mark[2] + 1, mark[4].virt_lines_above, lines[1][1][1] }
    end
  end
  return found
end

omp.setup({
  terminal = { cmd = { "true" } },
  review = { mappings = { accept_hunk = "za", prev_hunk = false } },
})
vim.cmd.cd(dir) -- Session discovery happens after Neovim starts elsewhere.

-- T1: sequential hunks, accept one, reject the other.
local a = dir .. "/a"
write_disk(a, "base\nuser\nmiddle\nend\n")
vim.cmd.edit(a)
start_session()
edit(a, "base\nuser\nmiddle\nend\n", "agent\nuser\nmiddle\nend\n")
edit(a, "agent\nuser\nmiddle\nend\n", "agent\nuser\nagent-middle\nend\n")
eq(review.status().hunks, 2, "two pending hunks")
wait(function()
  return #hints() == 2
end)
eq(hints(), { { 1, false, hint }, { 3, true, hint } }, "one hint per hunk with configured shortcuts")
api.nvim_win_set_cursor(0, { 1, 0 })
review.accept_hunk()
wait(function()
  return review.status().hunks == 1
end)
eq(read_disk(a), "agent\nuser\nagent-middle\nend\n", "accept leaves disk unchanged")
eq(hints(), { { 3, true, hint } }, "accepted hunk loses its hint")
api.nvim_win_set_cursor(0, { 3, 0 })
review.reject_hunk()
wait(function()
  return review.status().files == 0
end)
eq(read_disk(a), "agent\nuser\nmiddle\nend\n", "only second hunk reversed")
eq(hints(), {}, "resolved file loses all hints")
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
  { "changed\ntwo\nthree\nfour\nfive\n", nil, 5, "changed\ntwo\nthree\nfour\nfive\nsix\n", true },
  { "changed\ntwo\nthree\nfour\nfive\nsix", nil, 6, "changed\ntwo\nthree\nfour\nfive\nsix\n" },
}
for _, case in ipairs(cases) do
  local observed, accept_row, reject_row, expected, eof = unpack(case, 1, 5)
  edit(gap, base, observed)
  focus(gap)
  eq(review.status().hunks, 2, "independent hunks")
  if accept_row then
    eq(hints()[1], { accept_row, true, hint }, "pure insertion has a hint")
  else
    local index = reject_row == 3 and 1 or 2
    eq(hints()[index], { reject_row, not eof, hint }, "hint follows deletion or replacement, including EOF")
  end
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
  eq(hints(), { { 1, false, hint } }, "empty-file change has a hint")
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
eq(hints(), {}, "unattributed write has no hunk actions")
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
local review_win = vim.fn.getqflist({ winid = 0 }).winid
eq(api.nvim_win_get_height(review_win), 2, "quickfix opens at entry count")
local rows = {}
for i = 1, 12 do
  rows[dir .. "/quickfix-size-" .. i] = { row = 1, count = 1 }
end
surface.refresh({}, rows)
eq(api.nvim_win_get_height(review_win), 10, "quickfix height is capped")
eq(vim.fn.getqflist({ size = 0 }).size, 12, "cap does not truncate entries")
surface.refresh({}, { [q1] = { row = 1, count = 1 } })
eq(api.nvim_win_get_height(review_win), 1, "quickfix shrinks")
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

-- Independent edits merge in the buffer, without saving the user's changes.
local clash = dir .. "/clash"
local original = "import\ncontext\nfunction\n"
local on_disk = "import\ncontext\nagent function\n"
write_disk(clash, original)
focus(clash)
api.nvim_buf_set_lines(0, 0, 1, false, { "my import" })
edit(clash, original, on_disk)
local conflict_ns = api.nvim_get_namespaces()["omp.write_conflict"]
local function conflict_marks()
  return api.nvim_buf_get_extmarks(0, conflict_ns, 0, -1, { details = true })
end
eq(#conflict_marks(), 0, "disjoint edits are not presented as conflicts")
eq(api.nvim_buf_get_lines(0, 0, -1, false), { "my import", "context", "agent function" }, "merged buffer")
eq(read_disk(clash), on_disk, "automatic merge does not save")
ok(vim.bo.modified, "local edits are still unsaved")
vim.cmd.OmpConflictWrite()
eq(read_disk(clash), "my import\ncontext\nagent function\n", "save preserves both choices")
eq(review.status().hunks, 1, "only agent change remains pending")
api.nvim_win_set_cursor(0, { 3, 0 })
review.reject_hunk()
wait(function()
  return review.status().files == 0
end)
eq(read_disk(clash), "my import\ncontext\nfunction\n", "reject preserves user's edit")

-- A genuine overlap retains the user's text and offers a guarded disk choice.
local overlap_before = read_disk(clash)
local overlap_disk = "my import\ncontext\nagent function\n"
api.nvim_buf_set_lines(0, 2, 3, false, { "my function" })
edit(clash, overlap_before, overlap_disk)
ok(#conflict_marks() > 0, "overlap has inline marks")
eq(conflict_marks()[1][4].virt_lines[1][1][2], "WarningMsg", "inline conflict action hint")
local function blocked_write()
  local saved_ok, err = pcall(vim.cmd.write)
  ok(not saved_ok and tostring(err):find("OMP:", 1, true), tostring(err))
end
blocked_write()
eq(read_disk(clash), overlap_disk, "blocked write preserves the agent revision")
api.nvim_win_set_cursor(0, { 3, 0 })
vim.cmd.OmpConflictUseDisk()
eq(#conflict_marks(), 0, "overlap choice resolved")
vim.cmd.OmpConflictWrite()
eq(review.status().hunks, 1, "using disk does not accept review")
clear()

-- A normal save rebases pending review without claiming the local edit.
local ordinary = dir .. "/ordinary"
write_disk(ordinary, original)
focus(ordinary)
edit(ordinary, original, on_disk)
api.nvim_buf_set_lines(0, 0, 1, false, { "user import" })
vim.cmd.write()
api.nvim_win_set_cursor(0, { 3, 0 })
review.reject_hunk()
wait(function()
  return review.status().files == 0
end)
eq(read_disk(ordinary), "user import\ncontext\nfunction\n", "reject after a normal save keeps user change")

local partial = dir .. "/partial-user"
local partial_agent = "agent import\ncontext\nagent function\n"
write_disk(partial, original)
focus(partial)
edit(partial, original, partial_agent)
api.nvim_buf_set_lines(0, 0, 1, false, { "user import" })
vim.cmd.write()
eq(review.status().issues, 1, "overlap is informational")
eq(review.status().hunks, 1, "independent agent hunk remains actionable")
api.nvim_win_set_cursor(0, { 3, 0 })
review.reject_hunk()
wait(function()
  return review.status().hunks == 0
end)
eq(read_disk(partial), "user import\ncontext\nfunction\n", "reject leaves the overlap untouched")
clear()
focus(clash)

-- Concurrent disk replacement invalidates an already confirmed resolution.
local previous = read_disk(clash)
api.nvim_buf_set_lines(0, 2, 3, false, { "my function" })
local conflicting_disk = "my import\ncontext\nconflicting function\n"
edit(clash, previous, conflicting_disk)
vim.cmd.OmpConflictManual()
local newer_disk = "my import\ncontext\nnewer function\n"
write_disk(clash, newer_disk)
blocked_write()
eq(read_disk(clash), newer_disk, "disk change invalidates a manual resolution")
api.nvim_buf_set_lines(0, 2, 3, false, { "merged function" })
vim.cmd.OmpConflictManual()
vim.cmd.OmpConflictWrite()
eq(read_disk(clash), "my import\ncontext\nmerged function\n", "manual resolution saved explicitly")
eq(review.status().hunks, 0, "ambiguous result not offered for rejection")
eq(review.status().issues, 1, "ambiguous result remains informational")
clear()

previous = read_disk(clash)
vim.cmd("let &undolevels = &undolevels") -- Start a separate undo block in this scripted test.
api.nvim_buf_set_lines(0, 2, 3, false, { "discard this edit" })
edit(clash, previous, overlap_disk)
vim.cmd.undo()
wait(function()
  return #conflict_marks() == 0 and api.nvim_buf_get_lines(0, 2, 3, false)[1] == "agent function"
end)
clear()

-- A write before the observer catches up is still guarded by the buffer base.
local unseen = dir .. "/unseen"
write_disk(unseen, original)
focus(unseen)
api.nvim_buf_set_lines(0, 0, -1, false, { "user import", "context", "user function" })
local unseen_disk = "disk import\ncontext\ndisk function\n"
write_disk(unseen, unseen_disk)
local wrote, failure = pcall(vim.cmd.write, { bang = true })
ok(not wrote and tostring(failure):find("OMP:", 1, true), "guard catches a write before the observer")
eq(read_disk(unseen), unseen_disk, "unobserved disk revision is preserved")
api.nvim_win_set_cursor(0, { 1, 0 })
surface.next_hunk()
eq(vim.fn.line("."), 3, "next jumps to the second conflict")
vim.cmd.OmpConflictUseDisk()
surface.prev_hunk()
eq(vim.fn.line("."), 1, "previous jumps to the remaining conflict")
vim.cmd.OmpConflictKeep()
vim.cmd.OmpConflictWrite()
eq(read_disk(unseen), "user import\ncontext\ndisk function\n", "independent conflict choices are saved")

local new_path = dir .. "/concurrent-create"
focus(new_path)
api.nvim_buf_set_lines(0, 0, -1, false, { "user created" })
write_disk(new_path, "disk created\n")
wrote, failure = pcall(vim.cmd.write, { bang = true })
ok(not wrote and tostring(failure):find("OMP:", 1, true), "guard catches a concurrent creation")
eq(read_disk(new_path), "disk created\n", "a concurrent creation is not overwritten")
vim.cmd.OmpConflictUseDisk()
vim.cmd.OmpConflictWrite()

-- A newer agent revision with the same hunk coordinates invalidates a decision.
local stale = dir .. "/stale"
write_disk(stale, "old\n")
focus(stale)
edit(stale, "old\n", "first\n")
local original_input, reply = vim.ui.input
vim.ui.input = function(_, callback)
  reply = callback
end
review.reject_with_reason()
vim.ui.input = original_input
ok(reply, "rejection prompt captured the original revision")
edit(stale, "first\n", "second\n")
reply("old decision")
vim.wait(100)
eq(read_disk(stale), "second\n", "stale decision cannot revert a same-shaped hunk")
eq(review.status().hunks, 1, "newer revision is still available for review")
clear()
vim.wait(350)
saves, write_events = {}, {}
local saved_path = dir .. "/saved file"
write_disk(saved_path, "original\n")
focus(saved_path)
for _, value in ipairs({ "first", "second" }) do
  api.nvim_buf_set_lines(0, 0, -1, false, { value })
  vim.cmd.write()
end
wait(function()
  return #saves > 0
end)
eq(saves, { { type = "saved", files = { "saved file" }, session = id } }, "batched paths only")
eq(#write_events, 4, "technical write events are not batched")
for i, pair in ipairs({ { "original\n", "first\n" }, { "first\n", "second\n" } }) do
  local start, finish = write_events[i * 2 - 1], write_events[i * 2]
  eq(start.type, "write_started", "technical start precedes finish")
  eq(start.operation, finish.operation, "save operation identity")
  eq(start.file, saved_path, "canonical technical path")
  eq(start.before, vim.fn.sha256(pair[1]), "expected previous revision")
  eq(finish.after, vim.fn.sha256(pair[2]), "observed saved revision")
end
vim.cmd.write()
review.disconnect(peer)
vim.wait(350)
eq(#saves, 1, "disconnect drops pending saves")

if peer and not peer:is_closing() then
  peer:close()
end
if server then
  server:close()
end
vim.fn.delete(dir, "rf")
vim.fn.delete(state, "rf")
print("PASS: review regression tests")
