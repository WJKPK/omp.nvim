local merge = require("omp.merge")
local M = {}

function M.id(content)
  if type(content) == "string" then
    return vim.fn.sha256(content)
  end
  return content -- false: absent; nil: not verified
end

function M.refresh(doc)
  doc.revision = {} -- Opaque decision token; never serialized.
  doc.disk_id = M.id(doc.disk)
  doc.baseline_id = M.id(doc.baseline)
  if doc.issue and doc.issue ~= "unattributed write" then
    doc.hunks = {}
  else
    doc.hunks = merge.diff(doc.baseline or "", doc.disk or "")
    if #doc.hunks == 0 and doc.baseline ~= doc.disk then
      doc.hunks[1] = { 0, 0, 0, 0 } -- Empty file creation or deletion.
    end
  end
end

function M.pending(doc)
  return doc.baseline ~= doc.disk or doc.blocked or (doc.issue and doc.issue ~= "unattributed write")
end

function M.observe(doc, before, after, mode, origin, issue)
  if not doc then
    return { baseline = before, disk = after, mode = mode, origin = origin, issue = issue }
  end
  if doc.disk ~= before then
    doc.issue = "overlapping revisions"
  end
  doc.disk, doc.issue = after, doc.issue or issue
  return doc
end

-- Carry independent user changes into the baseline. Drop the inverse patch
-- where it intersects an edit by the user; that region is not safe to reject.
function M.user_saved(doc, before, after)
  if doc.disk == after then
    return
  end
  if doc.disk == before and not doc.issue and type(before) == "string"
      and type(after) == "string" and type(doc.baseline) == "string" then
    local edits, conflicts = merge.plan(before, after, doc.baseline)
    doc.baseline = merge.apply(after, edits)
    if #conflicts > 0 then
      doc.blocked = "overlapping user edits cannot be rejected"
    end
  else
    doc.issue = "write attribution unavailable"
  end
  doc.disk = after
end

function M.decision(doc, hunk, accept)
  local baseline, disk = doc.baseline, doc.disk
  if not hunk or #doc.hunks == 1 then
    if accept then
      return disk, disk, baseline
    end
    return baseline, baseline, disk
  end
  local before, old, after = merge.slice(baseline, hunk[1], hunk[2])
  local prefix, new, suffix = merge.slice(disk, hunk[3], hunk[4])
  if accept then
    return before .. new .. after, new, old
  end
  return prefix .. old .. suffix, old, new
end

return M
