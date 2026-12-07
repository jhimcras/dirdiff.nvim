-- Pure comparison of two snapshots into a sorted list of diff entries.
--
-- A snapshot is a table keyed by comparison key:
--   snapshot[key] = { rel = <display path>, abs = <absolute path>,
--                     size = <bytes>, mtime = <seconds>,
--                     mtime_nsec = <sub-second part, optional> }
--
-- An entry is:
--   { rel = <display path>, status = "added"|"deleted"|"modified"|"equal",
--     abs_a = <path or nil>, abs_b = <path or nil> }
--
-- Semantics (spec 3.1): A is the "new" side, B the "base" side.
--   only in A -> added, only in B -> deleted.
-- For a file present on both sides:
--   size differs                 -> modified (content unread, certain), unless
--                                   a normalize option is on, in which case a
--                                   CRLF/BOM-only difference can change the byte
--                                   size, so the pair is verified by content
--   size equal, mtime equal      -> status=equal, assumed identical without
--                                   reading content (fast path; mtime is only
--                                   trusted to say "same", never "modified",
--                                   so this fast path is never re-verified)
--   size equal, mtime differs    -> modified with verify=true, meaning the
--                                   content module must confirm by reading both
--                                   files; identical content retags the entry
--                                   as status=equal instead of dropping it.
local M = {}

local function rel_lt(x, y)
  return x.rel < y.rel
end

-- Merge sort by rel that calls step() as it goes, so a caller running it in
-- a coroutine can yield between slices (table.sort cannot be interrupted).
-- Runs of RUN entries are sorted with table.sort, then merged pairwise.
local RUN = 1024
local function sort_sliced(list, step)
  local n = #list
  for lo = 1, n, RUN do
    local run = {}
    for i = lo, math.min(lo + RUN - 1, n) do
      run[#run + 1] = list[i]
    end
    table.sort(run, rel_lt)
    for i, e in ipairs(run) do
      list[lo + i - 1] = e
    end
    step()
  end
  local src, dst = list, {}
  local width = RUN
  while width < n do
    for lo = 1, n, 2 * width do
      local mid, hi = math.min(lo + width, n + 1), math.min(lo + 2 * width, n + 1)
      local i, j = lo, mid
      for k = lo, hi - 1 do
        if j >= hi or (i < mid and not rel_lt(src[j], src[i])) then
          dst[k], i = src[i], i + 1
        else
          dst[k], j = src[j], j + 1
        end
        if k % RUN == 0 then
          step()
        end
      end
    end
    src, dst = dst, src
    width = width * 2
  end
  if src ~= list then
    for i = 1, n do
      list[i] = src[i]
    end
  end
end

-- step: optional; when given, it is called periodically while sorting (see
-- sort_sliced) so a large comparison can be spread over several ticks.
function M.compute(snap_a, snap_b, compare_opts, step)
  local entries = {}
  -- When on, a size difference no longer proves the files differ (it may just
  -- be CRLF/BOM), so those pairs are content-verified instead of assumed.
  local normalize = compare_opts
    and (compare_opts.ignore_newline or compare_opts.ignore_encoding)

  for key, a in pairs(snap_a) do
    local b = snap_b[key]
    if b == nil then
      entries[#entries + 1] =
        { rel = a.rel, status = "added", abs_a = a.abs }
    elseif a.size ~= b.size then
      entries[#entries + 1] = {
        rel = a.rel,
        status = "modified",
        abs_a = a.abs,
        abs_b = b.abs,
        verify = normalize or nil,
      }
    elseif a.mtime ~= b.mtime or (a.mtime_nsec or 0) ~= (b.mtime_nsec or 0) then
      entries[#entries + 1] = {
        rel = a.rel,
        status = "modified",
        abs_a = a.abs,
        abs_b = b.abs,
        verify = true,
      }
    else
      entries[#entries + 1] =
        { rel = a.rel, status = "equal", abs_a = a.abs, abs_b = b.abs }
    end
  end

  for key, b in pairs(snap_b) do
    if snap_a[key] == nil then
      entries[#entries + 1] =
        { rel = b.rel, status = "deleted", abs_b = b.abs }
    end
  end

  if step then
    sort_sliced(entries, step)
  else
    table.sort(entries, rel_lt)
  end

  return entries
end

return M
