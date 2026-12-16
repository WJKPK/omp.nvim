local storage = require("omp.storage")
local uv = vim.uv

local function eq(actual, expected, message)
  if not vim.deep_equal(actual, expected) then
    error((message or "values differ") .. ": expected " .. vim.inspect(expected) .. ", got " .. vim.inspect(actual), 2)
  end
end
local function ok(value, message)
  if not value then
    error(message or "expected success", 2)
  end
end
local function write(path, data)
  local fd = assert(uv.fs_open(path, "w", 420))
  assert(uv.fs_write(fd, data, 0) == #data)
  uv.fs_close(fd)
end
local function read(path)
  local st = uv.fs_stat(path)
  if not st then
    return false
  end
  local fd = assert(uv.fs_open(path, "r", 0))
  local data = st.size > 0 and uv.fs_read(fd, st.size, 0) or ""
  uv.fs_close(fd)
  return data
end
local function statefile(dir, id)
  return dir .. "/" .. vim.fn.sha256(id) .. ".json"
end
local function envelope(body)
  return vim.fn.sha256(body) .. "\n" .. body
end

local state_dir = vim.fs.normalize(vim.fn.tempname())
vim.env.XDG_STATE_HOME = state_dir
vim.fn.mkdir(state_dir, "p")
local root = vim.fs.normalize(vim.fn.tempname())
vim.fn.mkdir(root, "p")
storage.setup(root)
local id = "storage-test"
local path = root .. "/file.txt"

-- A v2 snapshot round-trips the document state while preserving false (absent) content.
write(path, "disk revision")
local files = {
  [path] = {
    baseline = false,
    disk = "disk revision",
    origin = "agent",
    mode = 420,
    issue = "unattributed write",
    blocked = "overlapping user edits cannot be rejected",
  },
}
storage.save(id, files)
local saved_file = statefile(vim.fn.stdpath("state") .. "/omp-review/" .. vim.fn.sha256(root), id)
local saved_fd = assert(uv.fs_open(saved_file, "r", 0))
local saved_stat = uv.fs_stat(saved_file)
local saved_data = uv.fs_read(saved_fd, saved_stat.size, 0)
uv.fs_close(saved_fd)
local _, body = saved_data:match("^([^\n]+)\n(.*)$")
local saved = vim.json.decode(body)
eq(saved.version, 2, "new snapshot version")
eq(saved.files[path].baseline, false, "persisted baseline")
eq(saved.files[path].disk, "disk revision", "persisted disk")
eq(saved.files[path].blocked, files[path].blocked, "persisted blocked metadata")
local restored_id, restored = storage.restore(id)
eq(restored_id, id, "restored id")
eq(restored[path], files[path], "restored document")

-- Legacy v1 records migrate old/new into baseline/disk and drop legacy keys.
local legacy_id = "legacy-storage-test"
local legacy_path = root .. "/legacy.txt"
write(legacy_path, "legacy disk")
local legacy_body = vim.json.encode({
  version = 1,
  root = root,
  id = legacy_id,
  files = { [legacy_path] = { old = "legacy baseline", new = "legacy disk", mode = 384 } },
})
write(statefile(vim.fn.stdpath("state") .. "/omp-review/" .. vim.fn.sha256(root), legacy_id), envelope(legacy_body))
local migrated_id, migrated = storage.restore(legacy_id)
eq(migrated_id, legacy_id, "migrated id")
eq(migrated[legacy_path].baseline, "legacy baseline", "migrated baseline")
eq(migrated[legacy_path].disk, "legacy disk", "migrated disk")
eq(migrated[legacy_path].old, nil, "removed legacy old key")
eq(migrated[legacy_path].new, nil, "removed legacy new key")

-- A stale file is retained as informational while unrelated pending work restores.
local mixed_id = "mixed-storage-test"
local clean_path = root .. "/clean.txt"
write(path, "before stale")
write(clean_path, "clean disk")
storage.save(mixed_id, {
  [path] = { baseline = "stale baseline", disk = "before stale", mode = 420, origin = "agent" },
  [clean_path] = { baseline = "clean baseline", disk = "clean disk", mode = 420, origin = "agent" },
})
write(path, "changed outside review")
local stale_id, mixed = storage.restore(mixed_id)
eq(stale_id, mixed_id, "stale snapshot id")
eq(mixed[path].disk, "before stale", "stale expected disk remains visible")
eq(mixed[path].issue, "changed since snapshot", "stale file becomes informational")
eq(mixed[path].origin, "unknown", "stale attribution becomes unknown")
eq(mixed[clean_path].disk, "clean disk", "unrelated pending record restores")
eq(mixed[clean_path].issue, nil, "clean record remains actionable")

-- Replacement is guarded against the persisted disk revision, not the baseline.
local replace_path = root .. "/replace.txt"
write(replace_path, "expected")
ok(not storage.replace(replace_path, { disk = "other", mode = 420 }, "result", os.time() * 1000 + 5000), "reject mismatched disk")
ok(storage.replace(replace_path, { disk = "expected", mode = 420 }, "result", os.time() * 1000 + 5000), "replace matching disk")
eq(read(replace_path), "result", "replacement content")

print("PASS: storage persistence tests")
