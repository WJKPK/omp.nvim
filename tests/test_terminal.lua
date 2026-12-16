local api, uv = vim.api, vim.uv
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
vim.env.XDG_RUNTIME_DIR = dir
local omp = require("omp")
vim.cmd.cd(dir)
omp.setup({ terminal = { cmd = { "cat" }, floating = true }, review = { enabled = false } })

local function wait_for(predicate, message)
  assert(vim.wait(2000, predicate), message)
end

local file = dir .. "/source.lua"
vim.fn.writefile({ "one", "two", "three", "four" }, file)
vim.cmd.edit(file)
local tab, editor = api.nvim_get_current_tabpage(), api.nvim_get_current_win()
local function select_reverse()
  api.nvim_win_set_cursor(0, { 4, 0 })
  vim.cmd.normal({ args = { "V2k" }, bang = true })
  assert(vim.fn.mode() == "V")
  omp.reference()
end

-- A reference made before the extension connects starts the same terminal
-- used for subsequent references and waits for the session handshake.
select_reverse()
local float = api.nvim_get_current_win()
local buf = api.nvim_get_current_buf()
local job = vim.b[buf].terminal_job_id
assert(job and api.nvim_win_get_config(float).relative == "editor")
assert(api.nvim_get_current_tabpage() == tab and vim.fn.mode() == "n")

local socket = omp._sockets_dir .. "/terminal-test.sock"
local server = uv.new_pipe(false)
assert(server:bind(socket))
local seen, client = {}, nil
server:listen(1, function()
  client = uv.new_pipe(false)
  server:accept(client)
  local pending = ""
  client:read_start(function(err, data)
    assert(not err, err)
    if not data then
      return
    end
    pending = pending .. data
    while true do
      local newline = pending:find("\n", 1, true)
      if not newline then
        break
      end
      local msg = vim.json.decode(pending:sub(1, newline - 1))
      pending = pending:sub(newline + 1)
      if msg.type == "subscribe" then
        client:write(vim.json.encode({ type = "session", cwd = dir, session = "terminal-test" }) .. "\n")
      elseif msg.type == "reference" then
        seen[#seen + 1] = msg
      end
    end
  end)
end)
vim.fn.writefile({ vim.json.encode({ cwd = dir }) }, socket .. ".info")
wait_for(function()
  return #seen == 1
end, "startup reference did not reach OMP")
assert(seen[1].file == file and seen[1].first == 2 and seen[1].last == 4)

vim.cmd.close()
assert(not api.nvim_win_is_valid(float) and vim.fn.jobwait({ job }, 0)[1] == -1)
assert(api.nvim_get_current_win() == editor)
vim.cmd("1,2OmpReference")
wait_for(function()
  return #seen == 2
end, "existing session did not receive the reference")
assert(seen[2].first == 1 and seen[2].last == 2)
assert(api.nvim_get_current_buf() == buf and vim.b[buf].terminal_job_id == job)
omp.fullscreen()
assert(api.nvim_get_current_tabpage() ~= tab and api.nvim_get_current_buf() == buf)
vim.cmd.OmpFloat()
assert(api.nvim_get_current_tabpage() == tab and api.nvim_get_current_buf() == buf)
assert(vim.b[buf].terminal_job_id == job)
vim.fn.jobstop(job)
wait_for(function()
  return api.nvim_get_current_win() == editor
end, "exiting OMP should close its floating window")
omp.float()
assert(vim.b.terminal_job_id ~= job and api.nvim_win_get_config(0).relative == "editor")
local terminal = require("omp.terminal")
terminal.shutdown()
for _, mode in ipairs({ "split", "float", "fullscreen", "hidden" }) do
  for _, status in ipairs({ 0, 7 }) do
    terminal.setup({ cmd = { "sh", "-c", "read -r line; exit " .. status } })
    if mode == "float" or mode == "fullscreen" then
      terminal[mode]()
    else
      terminal.focus()
    end
    local win, term_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
    local term_job = vim.b[term_buf].terminal_job_id
    local term_tab = api.nvim_get_current_tabpage()
    if mode == "hidden" then
      terminal.hide()
    end
    api.nvim_chan_send(term_job, "\n")
    wait_for(function()
      return not api.nvim_buf_is_valid(term_buf)
    end, mode .. " terminal buffer remained after exit " .. status)
    assert(not api.nvim_win_is_valid(win), mode .. " terminal window remained")
    assert(mode ~= "fullscreen" or not api.nvim_tabpage_is_valid(term_tab))
    assert(api.nvim_get_current_win() == editor)
  end
end

client:close()
server:close()
vim.fn.delete(socket .. ".info")
vim.fn.delete(socket)
vim.fn.delete(dir, "rf")
print("PASS: managed terminal references and floating lifecycle")
