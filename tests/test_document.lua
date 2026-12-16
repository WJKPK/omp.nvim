local merge = require("omp.merge")
local document = require("omp.document")
local function eq(actual, expected)
  assert(vim.deep_equal(actual, expected), vim.inspect({ actual = actual, expected = expected }))
end

local base = "left\ncommon\nright\n"
for _, pair in ipairs({ { "LEFT\ncommon\nright\n", "left\ncommon\nRIGHT\n" },
    { "left\ncommon\nRIGHT\n", "LEFT\ncommon\nright\n" } }) do
  local edits, conflicts = merge.plan(base, pair[1], pair[2])
  eq(conflicts, {})
  eq(merge.apply(pair[1], edits), "LEFT\ncommon\nRIGHT\n")
end

local mine = "start\na\nmine\nb\nlast\n"
base = "start\na\nbase\nb\nlast\n"
local disk = "new start\na\ntheirs\nb\nlast\n"
local edits, conflicts = merge.plan(base, mine, disk)
eq(merge.apply(mine, edits), "new start\na\nmine\nb\nlast\n")
eq(merge.apply(mine, conflicts), "start\na\ntheirs\nb\nlast\n")

-- A shared insertion is applied once; competing insertions remain a conflict.
edits, conflicts = merge.plan("a\n", "x\na\n", "x\na\n")
eq({ edits, conflicts }, { {}, {} })
edits, conflicts = merge.plan("a\n", "x\na\n", "y\na\n")
eq(edits, {})
eq(merge.apply("x\na\n", conflicts), "y\na\n")

-- Preserve bytes, including CRLF and end-of-file changes without a terminator.
base, mine, disk = "a\r\nb\r\nc", "A\r\nb\r\nc", "a\r\nb\r\nC"
edits, conflicts = merge.plan(base, mine, disk)
eq(conflicts, {})
eq(merge.apply(mine, edits), "A\r\nb\r\nC")

-- Deterministic combinations of deletions, insertions and replacements in
-- independent regions must commute even when the first change shifts lines.
local variants = { "", "left replaced\n", "left\nextra\n", "first\nsecond\nthird\n" }
for _, left in ipairs(variants) do
  for _, right in ipairs({ "", "right replaced\n", "extra\nright\n", "last" }) do
    local common = "stable one\nstable two\nstable three\n"
    base = "left\n" .. common .. "right\n"
    mine, disk = left .. common .. "right\n", "left\n" .. common .. right
    edits, conflicts = merge.plan(base, mine, disk)
    eq(conflicts, {})
    eq(merge.apply(mine, edits), left .. common .. right)
    edits, conflicts = merge.plan(base, disk, mine)
    eq(conflicts, {})
    eq(merge.apply(disk, edits), left .. common .. right)
  end
end

local old = "old\ncontext\noriginal\n"
local agent = "agent start\ncontext\nagent end\n"
local user = "manual start\ncontext\nagent end\n"
local doc = document.observe(nil, old, agent, 420, "agent")
document.refresh(doc)
local rev = doc.revision
local h = doc.hunks[1]
document.user_saved(doc, agent, user)
document.refresh(doc)
assert(doc.revision ~= rev and doc.blocked)
eq(#doc.hunks, 1)
eq(document.decision(doc, doc.hunks[1], false), "manual start\ncontext\noriginal\n")
eq(h, { 1, 1, 1, 1 })
assert(document.id("") ~= document.id(false))
print("PASS: document and three-way merge")
