-- Pure re-grouping/sorting layer between resolved diff entries (added /
-- deleted / modified / equal) and the renderer. No vim.* API calls, so
-- toggling any option is an instant re-render over already-known entries,
-- never a re-scan.
--
-- M.build(entries, opts[, step]) -> items, folds
--   items: ordered list of
--     { kind = "header", text = <string>, level = 1|2, count = <int> }
--     { kind = "entry", entry = <diff entry> }
--     { kind = "blank" }
--   Entry and blank items are shared by every build of the same entries:
--   read them, don't change them.
--   folds: list of { first, last, closed } -- 1-based indices into `items`
--     (not buffer line numbers), one per header (both levels), spanning the
--     header line itself through its last descendant. `closed` is true only
--     for the Equal group when opts.equal == "hidden"; every other fold
--     starts open.
--
-- opts = { separation = "folder_diff"|"diff_folder"|"diff_only"|"folder_only",
--          equal = "skip"|"show"|"hidden", diff_first = boolean }
local M = {}

M.SEPARATIONS = { "folder_diff", "diff_folder", "diff_only", "folder_only" }
M.EQUAL_MODES = { "skip", "show", "hidden" }

local STATUS_LABEL = { added = "A only", deleted = "B only", modified = "Diff", equal = "Equal" }
local ROOT_LABEL = "(root)"

-- Immediate parent directory of rel, or "" for root-level files. "" sorts
-- before any non-empty string, so root-level groups naturally come first.
local function dirname(rel)
  return rel:match("^(.*)/[^/]+$") or ""
end

local function folder_label(dir)
  return dir == "" and ROOT_LABEL or (dir .. "/")
end

local function rel_lt(x, y)
  return x.rel < y.rel
end

local BLANK = { kind = "blank" }

-- What every grouping needs regardless of the options: the entries in rel
-- order, an entry item for each, and each entry's parent folder as a rank
-- in ascending folder order (dirs lists the folders by rank, labels their
-- header texts). Computed once per entries list, so re-grouping a large
-- list after a toggle skips the sort, the per-entry dirname match and most
-- allocations. The entries list must not change after it was first
-- grouped. step() is called as it goes (see M.build).
local layouts = setmetatable({}, { __mode = "k" })
local function layout(entries, step)
  local l = layouts[entries]
  if l then
    return l
  end
  -- Entries normally arrive already sorted by rel (diff.compute), so check
  -- in one pass before paying for a full sort of a large list.
  local order = entries
  for i = 2, #entries do
    if rel_lt(entries[i], entries[i - 1]) then
      order = {}
      for j, e in ipairs(entries) do
        order[j] = e
      end
      table.sort(order, rel_lt)
      break
    end
  end
  local items, dir_of, dirs, seen = {}, {}, {}, {}
  for i, e in ipairs(order) do
    items[i] = { kind = "entry", entry = e }
    local dir = dirname(e.rel)
    dir_of[i] = dir
    if not seen[dir] then
      seen[dir] = true
      dirs[#dirs + 1] = dir
    end
    step()
  end
  table.sort(dirs)
  local rank, labels = {}, {}
  for r, dir in ipairs(dirs) do
    rank[dir] = r
    labels[r] = folder_label(dir)
  end
  local rank_of = dir_of -- reused in place
  for i, dir in ipairs(dir_of) do
    rank_of[i] = rank[dir]
  end
  l = { order = order, items = items, rank_of = rank_of, dirs = dirs, labels = labels }
  layouts[entries] = l
  return l
end

-- Status order: [added, deleted, modified], or [modified, added, deleted]
-- when diff_first; "equal" appended last iff equal ~= "skip". Any entry
-- whose status isn't in this list is implicitly excluded everywhere.
local function status_order(opts)
  local order = opts.diff_first and { "modified", "added", "deleted" }
    or { "added", "deleted", "modified" }
  if opts.equal ~= "skip" then
    order[#order + 1] = "equal"
  end
  return order
end

-- Positions (into l.order) of the entries of each status in order, each
-- list ascending by rel.
local function by_status(l, order)
  local lists = {}
  for _, s in ipairs(order) do
    lists[s] = {}
  end
  for i, e in ipairs(l.order) do
    local list = lists[e.status]
    if list then
      list[#list + 1] = i
    end
  end
  return lists
end

-- Groups positions (ascending by rel) by folder rank without a table per
-- folder: folder r's positions are flat[first[r] .. first[r] + count[r] - 1],
-- still ascending by rel; count[r] is nil for a folder with none.
local function by_folder(l, positions)
  local rank_of, count = l.rank_of, {}
  for _, i in ipairs(positions) do
    local r = rank_of[i]
    count[r] = (count[r] or 0) + 1
  end
  local first, next_free, n = {}, {}, 1
  for r = 1, #l.dirs do
    local c = count[r]
    if c then
      first[r], next_free[r] = n, n
      n = n + c
    end
  end
  local flat = {}
  for _, i in ipairs(positions) do
    local r = rank_of[i]
    flat[next_free[r]] = i
    next_free[r] = next_free[r] + 1
  end
  return { flat = flat, first = first, count = count }
end

-- Appends the entry items of positions[from .. to] (default: all of them).
local function add_entries(items, l, positions, from, to)
  local n, entry_items = #items - (from or 1) + 1, l.items
  for k = from or 1, to or #positions do
    items[n + k] = entry_items[positions[k]]
  end
end

-- Appends the entry items of folder r in a by_folder grouping.
local function add_folder(items, l, grouped, r)
  local first = grouped.first[r]
  add_entries(items, l, grouped.flat, first, first + grouped.count[r] - 1)
end

-- separation = "diff_only": status groups only, entries listed flat by rel.
local function build_diff_only(l, opts)
  local order = status_order(opts)
  local lists = by_status(l, order)

  local items, folds = {}, {}
  for _, status in ipairs(order) do
    local list = lists[status]
    if #list > 0 then
      if #items > 0 then
        items[#items + 1] = BLANK
      end
      local header_idx = #items + 1
      items[header_idx] = { kind = "header", text = STATUS_LABEL[status], level = 1, count = #list }
      add_entries(items, l, list)
      folds[#folds + 1] =
        { first = header_idx, last = #items, closed = status == "equal" and opts.equal == "hidden" }
    end
  end
  return items, folds
end

-- separation = "folder_diff": folder groups first (ascending), then status
-- sub-groups within each folder (only non-empty ones get a header).
local function build_folder_diff(l, opts)
  local order = status_order(opts)
  local lists = by_status(l, order)
  local per_status = {}
  for _, status in ipairs(order) do
    per_status[status] = by_folder(l, lists[status])
  end

  local items, folds = {}, {}
  for r = 1, #l.dirs do
    local folder_header_idx
    for _, status in ipairs(order) do
      local grouped = per_status[status]
      local count = grouped.count[r]
      if count then
        if not folder_header_idx then
          if #items > 0 then
            items[#items + 1] = BLANK
          end
          folder_header_idx = #items + 1
          items[folder_header_idx] = { kind = "header", text = l.labels[r], level = 1, count = 0 }
        end
        local sub_header_idx = #items + 1
        items[sub_header_idx] = { kind = "header", text = STATUS_LABEL[status], level = 2, count = count }
        add_folder(items, l, grouped, r)
        folds[#folds + 1] = {
          first = sub_header_idx,
          last = #items,
          closed = status == "equal" and opts.equal == "hidden",
        }
        local header = items[folder_header_idx]
        header.count = header.count + count
      end
    end
    if folder_header_idx then
      folds[#folds + 1] = { first = folder_header_idx, last = #items, closed = false }
    end
  end
  return items, folds
end

-- separation = "diff_folder": status groups first, then folder sub-groups
-- (ascending) within each status.
local function build_diff_folder(l, opts)
  local order = status_order(opts)
  local lists = by_status(l, order)

  local items, folds = {}, {}
  for _, status in ipairs(order) do
    local list = lists[status]
    if #list > 0 then
      if #items > 0 then
        items[#items + 1] = BLANK
      end
      local status_header_idx = #items + 1
      items[status_header_idx] = { kind = "header", text = STATUS_LABEL[status], level = 1, count = #list }

      local folders = by_folder(l, list)
      for r = 1, #l.dirs do
        local count = folders.count[r]
        if count then
          local sub_header_idx = #items + 1
          items[sub_header_idx] = { kind = "header", text = l.labels[r], level = 2, count = count }
          add_folder(items, l, folders, r)
          folds[#folds + 1] = {
            first = sub_header_idx,
            last = #items,
            closed = status == "equal" and opts.equal == "hidden",
          }
        end
      end

      folds[#folds + 1] = { first = status_header_idx, last = #items, closed = false }
    end
  end
  return items, folds
end

-- separation = "folder_only": folder groups only (ascending). Non-equal
-- statuses are mixed inline (no sub-header, symbols alone distinguish them).
-- Equal entries always form their own trailing contiguous block per folder,
-- so "Equal always last" and fold ranges stay consistent with the other
-- three modes even though this mode has no other sub-headers.
local function build_folder_only(l, opts)
  local main, equal = {}, {}
  for i, e in ipairs(l.order) do
    if e.status ~= "equal" then
      main[#main + 1] = i
    elseif opts.equal ~= "skip" then
      equal[#equal + 1] = i
    end
  end
  main, equal = by_folder(l, main), by_folder(l, equal)

  local items, folds = {}, {}
  for r = 1, #l.dirs do
    local m, q = main.count[r], equal.count[r]
    if m or q then
      if #items > 0 then
        items[#items + 1] = BLANK
      end
      local folder_header_idx = #items + 1
      items[folder_header_idx] =
        { kind = "header", text = l.labels[r], level = 1, count = (m or 0) + (q or 0) }
      if m then
        add_folder(items, l, main, r)
      end
      if q then
        local equal_header_idx = #items + 1
        items[equal_header_idx] = { kind = "header", text = STATUS_LABEL.equal, level = 2, count = q }
        add_folder(items, l, equal, r)
        folds[#folds + 1] = { first = equal_header_idx, last = #items, closed = opts.equal == "hidden" }
      end
      folds[#folds + 1] = { first = folder_header_idx, last = #items, closed = false }
    end
  end
  return items, folds
end

local BUILDERS = {
  folder_diff = build_folder_diff,
  diff_folder = build_diff_folder,
  diff_only = build_diff_only,
  folder_only = build_folder_only,
}

local function noop() end

-- step: optional; when given, it is called periodically while the
-- option-independent part of a list is prepared, which happens only the
-- first time that list is grouped, so a caller running this in a coroutine
-- can yield then.
function M.build(entries, opts, step)
  local builder = BUILDERS[opts.separation] or build_diff_only
  return builder(layout(entries, step or noop), opts)
end

-- Every header text a grouping of entries can show: the status labels and
-- the folder labels. step: as for M.build.
function M.header_texts(entries, step)
  local texts = {}
  for _, label in pairs(STATUS_LABEL) do
    texts[#texts + 1] = label
  end
  for _, label in ipairs(layout(entries, step or noop).labels) do
    texts[#texts + 1] = label
  end
  return texts
end

local function cycle(list, current)
  for i, v in ipairs(list) do
    if v == current then
      return list[(i % #list) + 1]
    end
  end
  return list[1]
end

function M.next_separation(current)
  return cycle(M.SEPARATIONS, current)
end

function M.next_equal(current)
  return cycle(M.EQUAL_MODES, current)
end

return M
