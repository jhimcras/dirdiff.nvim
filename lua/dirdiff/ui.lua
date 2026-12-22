-- Scratch-buffer result view: rendering, highlighting, and buffer-local keymaps.
local group = require("dirdiff.group")

local M = {}

local ns = vim.api.nvim_create_namespace("dirdiff")
local hl_ns = vim.api.nvim_create_namespace("dirdiff_lines")

-- Per result buffer: the highlight group of each entry/header line. Dropped
-- when the buffer is wiped out.
local views = {}

-- Entry and header lines are highlighted as they are drawn rather than with
-- an extmark per line, so a large list is not slowed down by marking every
-- line each time it is rebuilt.
vim.api.nvim_set_decoration_provider(hl_ns, {
  on_win = function(_, _, buf)
    return views[buf] ~= nil
  end,
  on_line = function(_, _, buf, row)
    local hl_group = views[buf].hl[row + 1]
    if hl_group then
      vim.api.nvim_buf_set_extmark(buf, hl_ns, row, 0, {
        end_row = row,
        end_col = #vim.api.nvim_buf_get_lines(buf, row, row + 1, true)[1],
        hl_group = hl_group,
        ephemeral = true,
      })
    end
  end,
})

local SYMBOLS = { added = "+ ", deleted = "- ", modified = "~ ", equal = "= " }
local GROUPS = {
  added = "DirDiffAdded",
  deleted = "DirDiffDeleted",
  modified = "DirDiffModified",
  equal = "DirDiffEqual",
}

local HEADER_GROUPS = { DirDiffGroupHeader = true, DirDiffSubHeader = true }

local FOLD_OPEN = "\u{25bc}" -- ▼
local FOLD_CLOSED = "\u{25b6}" -- ▶

-- Define the plugin highlight groups, linked to the configured groups.
function M.setup_highlights(highlights)
  local links = {
    DirDiffAdded = highlights.added,
    DirDiffDeleted = highlights.deleted,
    DirDiffModified = highlights.modified,
    DirDiffEqual = highlights.equal,
  }
  for hl_group, link in pairs(links) do
    vim.api.nvim_set_hl(0, hl_group, { link = link, default = true })
  end
  vim.api.nvim_set_hl(0, "DirDiffGroupHeader", { link = "Title", default = true })
  vim.api.nvim_set_hl(0, "DirDiffSubHeader", { link = "NonText", default = true })
  vim.api.nvim_set_hl(0, "DirDiffCurrent", { link = "QuickFixLine", default = true })
end

-- Result lines can't contain a literal newline (valid in Linux file names),
-- and other control characters would be drawn as blanks (a tab) or as a
-- "^X" that a plain name can spell too. Backslashes are escaped too, so a
-- name with a literal "\n" stays distinct.
local ESCAPES = { ["\\"] = "\\\\", ["\n"] = "\\n", ["\t"] = "\\t", ["\r"] = "\\r" }
-- A named function rather than a new closure per call: LuaJIT cannot
-- compile a loop that creates closures.
local function escape(c)
  return ESCAPES[c] or string.format("\\x%02x", c:byte())
end
local function display(s)
  return (s:gsub("[\\%c]", escape))
end

-- A path that can be shown as a file: a directory (e.g. a file replaced by a
-- same-named folder since the scan) would open a netrw listing instead.
local function exists(p)
  local stat = p ~= nil and vim.uv.fs_stat(p) or nil
  return stat ~= nil and stat.type ~= "directory"
end

-- Per-comparison UI state (created by init.lua, one per result list):
--   buf      current result buffer (a re-render swaps it)
--   tabpage  tabpage the result list lives in
--   diff_wins  winids of the open diff pane(s) (one for single-side entries,
--            two when both sides exist), so the next selection can reuse or
--            replace them instead of accumulating splits
--   pane_bufs  winid -> buffer put in that diff pane (see pane_wins)
--   mark     { buf, id } extmark of the line currently shown in the panes
--   current_rel  rel of the entry shown in the panes (re-marked on re-render)
--   current_roots  root_a .. "\0" .. root_b of the comparison current_rel
--            belongs to: another comparison in the same list has its own
--            entry with that rel, which the panes don't show
--   line_map  current buffer's line -> entry (to keep the cursor's entry)
--   qf_before  set of quickfix winids open when the diff panes first opened
--            (nil before any opened): left open when the list closes
--   mapped   buf -> lhs -> previous buffer-local mapping (or false) that the
--            goto-list binding on a diff pane buffer replaced
-- Keeping this per comparison (not module-global) stops one comparison's
-- panes/cleanup from touching another tab's.

-- Buffer-local goto-list bindings, shared by every comparison that shows the
-- same buffer in a diff pane (two tabs can diff the same file):
--   goto_binds[buf][lhs] = { saved = previous buffer-local mapping or false,
--                            owners = { [state] = true } }
-- The mapping is made once; each owner only registers itself, and the last
-- owner to leave restores the mapping the user had on that key.
local goto_binds = {}

-- Undo state's goto-list bindings on diff pane buffers. Bindings another
-- comparison still uses stay in place.
local function unbind_goto(state)
  for buf, keys in pairs(state.mapped) do
    local binds = goto_binds[buf]
    for lhs in pairs(keys) do
      local entry = binds and binds[lhs]
      if entry then
        entry.owners[state] = nil
        if next(entry.owners) == nil then
          binds[lhs] = nil
          if vim.api.nvim_buf_is_valid(buf) then
            pcall(vim.api.nvim_buf_del_keymap, buf, "n", lhs)
            if entry.saved then
              vim.api.nvim_buf_call(buf, function()
                vim.fn.mapset("n", false, entry.saved)
              end)
            end
          end
        end
      end
    end
    if binds and next(binds) == nil then
      goto_binds[buf] = nil
    end
  end
  state.mapped = {}
end

-- The open windows that are still state's diff panes. One the user took out of
-- the comparison (diff mode off and another buffer shown) is an ordinary window
-- of theirs: it is not closed, reused or checked for unsaved changes.
local function pane_wins(state)
  local out = {}
  for _, win in ipairs(state.diff_wins) do
    if
      vim.api.nvim_win_is_valid(win)
      and (vim.wo[win].diff or vim.api.nvim_win_get_buf(win) == state.pane_bufs[win])
    then
      out[#out + 1] = win
    end
  end
  return out
end

local function close_diff_wins(state)
  unbind_goto(state)
  for _, win in ipairs(pane_wins(state)) do
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  state.diff_wins = {}
end

-- A buffer in wins that closing them all would abandon with unsaved changes
-- under 'nohidden' (what :close refuses with E37), or nil.
local function unsaved_buf_in(wins)
  for _, win in ipairs(wins) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[buf].modified and not vim.o.hidden and vim.bo[buf].bufhidden ~= "hide" then
      local elsewhere = vim.iter(vim.fn.win_findbuf(buf)):any(function(w)
        return not vim.tbl_contains(wins, w)
      end)
      if not elsewhere then
        return buf
      end
    end
  end
end

-- The quickfix windows open in tabpage (as a set of winids).
local function quickfix_wins(tabpage)
  local out = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
    local info = vim.fn.getwininfo(win)[1]
    if info and info.quickfix == 1 and info.loclist == 0 then
      out[win] = true
    end
  end
  return out
end

-- Windows in tabpage that "belong to" the diff panes: a loclist opened
-- from win_a/win_b, or a quickfix window opened while diff panes were
-- shown (one already open before them is the user's own and stays).
-- Closed together with the diff panes when the result list itself closes.
local function related_windows(state, tabpage)
  local related = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
    local info = vim.fn.getwininfo(win)[1]
    if info and info.loclist == 1 then
      local owner = vim.fn.getloclist(win, { filewinid = 0 }).filewinid
      for _, dwin in ipairs(pane_wins(state)) do
        if owner == dwin then
          related[#related + 1] = win
          break
        end
      end
    elseif info and info.quickfix == 1 and state.qf_before and not state.qf_before[win] then
      related[#related + 1] = win
    end
  end
  return related
end

-- Closes the diff panes (and any loclist/quickfix window opened from
-- them) when the result list buffer closes. Closes the whole tab too,
-- unless some unrelated window is also open there.
local function cleanup_on_close(state, tabpage)
  -- The list is already gone (:bdelete, :bwipeout), so this can't refuse
  -- like the close key: leave the diff panes open rather than hide unsaved
  -- changes under 'nohidden'.
  local unsaved = unsaved_buf_in(pane_wins(state))
  if unsaved then
    unbind_goto(state)
    state.diff_wins = {}
    vim.notify(
      "dirdiff: kept the diff panes open, the changed file is not saved: " .. vim.api.nvim_buf_get_name(unsaved),
      vim.log.levels.WARN
    )
    return
  end
  local related = related_windows(state, tabpage)
  close_diff_wins(state)
  for _, win in ipairs(related) do
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  if vim.api.nvim_tabpage_is_valid(tabpage) then
    local remaining = vim.api.nvim_tabpage_list_wins(tabpage)
    if #remaining <= 1 and #vim.api.nvim_list_tabpages() > 1 then
      vim.cmd("tabclose " .. vim.api.nvim_tabpage_get_number(tabpage))
    end
  end
end

-- lhs may be a string, a list of strings (bound to the same fn), or false
-- to disable that binding (config.lua's `keymaps` option).
local function bind(buf, lhs, fn)
  if lhs == false or lhs == nil then
    return
  end
  if type(lhs) == "table" then
    for _, k in ipairs(lhs) do
      bind(buf, k, fn)
    end
    return
  end
  vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
end

-- Does what lhs did before the goto-list binding replaced it: runs the saved
-- buffer-local mapping (maparg() dict), or lhs's own meaning when there was
-- none. Used where the buffer is shown outside a diff pane.
local function fall_through(saved, lhs)
  local count = vim.v.count > 0 and tostring(vim.v.count) or ""
  local keys, remap = nil, false
  if not saved then
    keys = vim.keycode(lhs)
  else
    remap = saved.noremap ~= 1
    if saved.callback then
      local result = saved.callback()
      if saved.expr ~= 1 then
        return
      end
      keys = result or ""
      if saved.replace_keycodes == 1 then
        keys = vim.keycode(keys)
      end
    else
      local rhs = saved.rhs:gsub("<[Ss][Ii][Dd]>", "<SNR>" .. saved.sid .. "_")
      if saved.expr == 1 then
        keys = vim.api.nvim_eval(rhs)
      else
        keys = vim.keycode(rhs)
      end
    end
  end
  vim.api.nvim_feedkeys(count .. keys, remap and "im" or "in", false)
end

-- Binds the goto-list key on a diff pane buffer, remembering the user's own
-- buffer-local mapping of that key so unbind_goto can restore it. The mapping
-- jumps to the list of whichever comparison owns the window it is pressed in;
-- in any other window showing the buffer the key keeps its usual meaning.
local function bind_goto(state, buf, lhs)
  if lhs == false or lhs == nil then
    return
  end
  if type(lhs) == "table" then
    for _, k in ipairs(lhs) do
      bind_goto(state, buf, k)
    end
    return
  end
  local binds = goto_binds[buf] or {}
  goto_binds[buf] = binds
  local entry = binds[lhs]
  if not entry then
    local prev = vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg(lhs, "n", false, true)
    end)
    entry = { saved = prev.buffer == 1 and prev or false, owners = {} }
    binds[lhs] = entry
    bind(buf, lhs, function()
      local win = vim.api.nvim_get_current_win()
      for owner in pairs(entry.owners) do
        if vim.tbl_contains(owner.diff_wins, win) then
          return M.goto_list(owner)
        end
      end
      fall_through(entry.saved, lhs)
    end)
  end
  entry.owners[state] = true
  state.mapped[buf] = state.mapped[buf] or {}
  state.mapped[buf][lhs] = true
end

-- Extmark marking which difflist line is currently shown in the diff
-- split, so the marker moves (not accumulates) as the user selects new
-- entries.
local function mark_current_line(state, buf, lnum, len)
  local opts = {
    end_row = lnum - 1,
    end_col = len,
    hl_group = "DirDiffCurrent",
    hl_mode = "combine",
    priority = 4097,
  }
  local mark = state.mark
  if mark and mark.buf == buf then
    opts.id = mark.id
  end
  state.mark = { buf = buf, id = vim.api.nvim_buf_set_extmark(buf, ns, lnum - 1, 0, opts) }
end

-- Once the last of state's diff panes closes (however: :close, :q, ...),
-- nothing is shown any more, so the list stops marking an entry as shown.
local function unmark_when_closed(state, win)
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if not vim.tbl_contains(state.diff_wins, win) then
        return
      end
      for _, other in ipairs(pane_wins(state)) do
        if other ~= win then
          return
        end
      end
      local mark = state.mark
      if mark and vim.api.nvim_buf_is_valid(mark.buf) then
        vim.api.nvim_buf_del_extmark(mark.buf, ns, mark.id)
      end
      state.mark = nil
      state.current_rel = nil
      state.current_roots = nil
    end,
  })
end

-- Shows path in win via its buffer (not `:edit <path>`, which can't take
-- file names containing a newline).
local function show_file(win, path)
  vim.api.nvim_win_set_buf(win, vim.fn.bufadd(path))
end

-- Splits list_win, inside the same tab, to show the given file(s) as diff
-- pane(s): three vertical splits (list | A | B) when the tab is wider
-- than it is tall, or a fixed-height list strip on top with A/B
-- side-by-side below when it's taller than wide (config.lua's `layout`
-- option). Sizes are set *after* splitting so Neovim auto-grows the
-- sibling window to fill whatever space is left.
local function open_pair(state, list_win, abs_a, abs_b, layout, goto_list_lhs)
  vim.api.nvim_set_current_win(list_win)
  -- list_win's own size (not the editor's) is what's actually available to
  -- split, since other windows already in the tab (e.g. a loclist/quickfix
  -- window) aren't touched by splitting list_win.
  local avail_w = vim.api.nvim_win_get_width(list_win)
  local avail_h = vim.api.nvim_win_get_height(list_win)
  local wide = avail_w > avail_h

  -- With 'equalalways' on (Neovim's default), each split below triggers a
  -- re-equalization across *every* window in the tab, not just the ones
  -- being split -- so other windows (e.g. a loclist/quickfix pane) get
  -- resized too, and win_b's auto-grow absorbs whatever that leaves
  -- behind instead of just list_win's own space. Disable it for the
  -- split sequence so only list_win's own area is redistributed.
  local saved_equalalways = vim.o.equalalways
  vim.o.equalalways = false

  local win_a, win_b
  local created = {}
  local function split(cmd, file)
    vim.cmd(cmd)
    local win = vim.api.nvim_get_current_win()
    created[#created + 1] = win
    show_file(win, file)
    return win
  end

  -- A split can fail (e.g. E36 when there is no room): undo what was made and
  -- put 'equalalways' back so a failed attempt leaves the layout untouched.
  local ok, err = pcall(function()
    win_a = split(wide and "belowright vsplit" or "belowright split", abs_a)
    if abs_b then
      win_b = split("belowright vsplit", abs_b)
    end
  end)
  if not ok then
    for _, win in ipairs(created) do
      if vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
    vim.o.equalalways = saved_equalalways
    if vim.api.nvim_win_is_valid(list_win) then
      vim.api.nvim_set_current_win(list_win)
    end
    return false, err
  end

  -- Restore equalalways before resizing: doing it afterwards would trigger an
  -- immediate re-equalize pass that undoes the sizes set below.
  vim.o.equalalways = saved_equalalways
  if wide then
    local cfg = layout.wide
    local list_w = math.floor(avail_w * cfg.list / (cfg.list + cfg.a + cfg.b))
    vim.api.nvim_win_set_width(list_win, list_w)
    if win_b then
      local a_w = math.floor((avail_w - list_w) * cfg.a / (cfg.a + cfg.b))
      vim.api.nvim_win_set_width(win_a, a_w)
    end
  else
    local cfg = layout.tall
    vim.api.nvim_win_set_height(list_win, cfg.list_height)
    if win_b then
      local a_w = math.floor(avail_w * cfg.a / (cfg.a + cfg.b))
      vim.api.nvim_win_set_width(win_a, a_w)
    end
  end

  -- win_a/win_b were split off of list_win, so they inherit its window-local
  -- 'foldtext' override; clear it so they fall back to the (global) default
  -- instead of showing dirdiff's group-fold text on the user's own files.
  vim.api.nvim_win_call(win_a, function()
    vim.cmd("setlocal foldtext<")
  end)
  if win_b then
    vim.api.nvim_win_call(win_b, function()
      vim.cmd("setlocal foldtext<")
    end)
  end

  if win_b then
    vim.api.nvim_win_call(win_a, function()
      vim.cmd("diffthis")
    end)
    vim.api.nvim_win_call(win_b, function()
      vim.cmd("diffthis")
    end)
    state.diff_wins = { win_a, win_b }
  else
    state.diff_wins = { win_a }
  end

  state.pane_bufs = {}
  for _, win in ipairs(state.diff_wins) do
    state.pane_bufs[win] = vim.api.nvim_win_get_buf(win)
    bind_goto(state, vim.api.nvim_win_get_buf(win), goto_list_lhs)
    unmark_when_closed(state, win)
  end

  -- B is created last and would otherwise keep focus; always land in A.
  vim.api.nvim_set_current_win(win_a)
  return true
end

-- Reuses already-open diff windows for a new entry instead of closing and
-- re-splitting: swaps each window's buffer and re-diffs in place. Avoids
-- re-triggering open_pair's split/resize (and the size-squeeze it can
-- suffer from other tab windows) on every navigation.
local function reuse_pair(state, wins, paths, goto_list_lhs)
  -- Swap the buffers first: a pane can refuse to leave its buffer (E37,
  -- unsaved changes with 'nohidden'). Then the panes already swapped go back
  -- and the current diff and its mappings are left as they were.
  local prev = {}
  for i, win in ipairs(wins) do
    prev[i] = vim.api.nvim_win_get_buf(win)
    local ok, err = pcall(show_file, win, paths[i])
    if not ok then
      for j = 1, i - 1 do
        vim.api.nvim_win_set_buf(wins[j], prev[j])
      end
      return false, err
    end
  end

  -- Restore mappings on the buffers that left the panes.
  unbind_goto(state)
  -- Window-local `diffoff` on our panes only: `diffoff!` would also turn
  -- off diff mode in unrelated windows of the same tab.
  for _, win in ipairs(wins) do
    vim.api.nvim_win_call(win, function()
      vim.cmd("diffoff")
    end)
  end

  if #wins == 2 then
    for _, win in ipairs(wins) do
      vim.api.nvim_win_call(win, function()
        vim.cmd("diffthis")
      end)
    end
  end

  state.pane_bufs = {}
  for _, win in ipairs(wins) do
    state.pane_bufs[win] = vim.api.nvim_win_get_buf(win)
    bind_goto(state, vim.api.nvim_win_get_buf(win), goto_list_lhs)
  end

  vim.api.nvim_set_current_win(wins[1])
  return true
end

-- Open the diff/file for an entry inside list_win's tab, re-validating
-- existence first (spec 2.3). Reuses the currently open diff windows when
-- there are exactly as many as this entry needs; otherwise replaces
-- whatever diff panes are open. Returns true if a diff pane was actually
-- opened.
local function open_entry(state, list_win, entry, layout, goto_list_lhs)
  local a_ok = exists(entry.abs_a)
  local b_ok = exists(entry.abs_b)

  local paths, warning
  if entry.status == "modified" or entry.status == "equal" then
    if a_ok and b_ok then
      paths = { entry.abs_a, entry.abs_b }
    elseif a_ok then
      paths = { entry.abs_a }
      warning = "dirdiff: other side no longer exists"
    elseif b_ok then
      paths = { entry.abs_b }
      warning = "dirdiff: other side no longer exists"
    end
  else
    local target = a_ok and entry.abs_a or (b_ok and entry.abs_b or nil)
    if target then
      paths = { target }
    end
  end

  local existing = pane_wins(state)
  if not paths then
    local unsaved = unsaved_buf_in(existing)
    if unsaved then
      vim.notify(
        "dirdiff: file no longer exists; save the changed file to close the diff: "
          .. vim.api.nvim_buf_get_name(unsaved),
        vim.log.levels.WARN
      )
      return false
    end
    close_diff_wins(state)
    vim.notify("dirdiff: file no longer exists", vim.log.levels.WARN)
    return false
  end

  if #existing == #paths then
    state.diff_wins = existing
    local switched, err = reuse_pair(state, existing, paths, goto_list_lhs)
    if not switched then
      local msg = "dirdiff: save the changed file before opening another one: " .. tostring(err)
      if tostring(err):find("E1513", 1, true) then
        msg = "dirdiff: a diff window is fixed to its buffer; run :setlocal nowinfixbuf there first"
      end
      vim.notify(msg, vim.log.levels.WARN)
      return false
    end
  else
    local unsaved = unsaved_buf_in(existing)
    if unsaved then
      vim.notify(
        "dirdiff: save the changed file before opening another one: " .. vim.api.nvim_buf_get_name(unsaved),
        vim.log.levels.WARN
      )
      return false
    end
    -- Quickfix windows already open before the first diff pane are not
    -- the diff panes' own (kept while the panes are only being replaced).
    if #existing == 0 then
      state.qf_before = quickfix_wins(vim.api.nvim_win_get_tabpage(list_win))
    end
    close_diff_wins(state)
    local opened, err = open_pair(state, list_win, paths[1], paths[2], layout, goto_list_lhs)
    if not opened then
      vim.notify("dirdiff: cannot open the diff: " .. tostring(err), vim.log.levels.ERROR)
      return false
    end
  end

  if warning then
    vim.notify(warning, vim.log.levels.WARN)
  end
  return true
end

function M.new_state()
  return { diff_wins = {}, pane_bufs = {}, mapped = {} }
end

-- Focuses the window showing state's result list, if it is still open.
function M.goto_list(state)
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    local win = vim.fn.win_findbuf(state.buf)[1]
    if win then
      vim.api.nvim_set_current_win(win)
    end
  end
end

-- Whether win is one of state's open diff panes.
function M.owns_win(state, win)
  return vim.tbl_contains(state.diff_wins, win)
end

-- foldtext for closed dirdiff group folds: swap the trailing "▼" baked into
-- the (open-state) header line for "▶".
function M.foldtext()
  local line = vim.fn.getline(vim.v.foldstart)
  local view = views[vim.api.nvim_get_current_buf()]
  if view and HEADER_GROUPS[view.hl[vim.v.foldstart]] then
    line = line:sub(1, -#FOLD_OPEN - 2)
  end
  return line .. " " .. FOLD_CLOSED
end

local function noop() end

-- new_table(narr, nhash): a table with room for narr array items (LuaJIT's
-- table.new; a plain table elsewhere).
local ok_new_table, new_table = pcall(require, "table.new")
if not ok_new_table then
  new_table = function()
    return {}
  end
end

-- Per entries list, the escaped text of each entry line (by entry) and of
-- each header label (by label): neither depends on the grouping, so they are
-- made once, in the first (sliced) build, and re-rendering the same entries
-- after a toggle does not escape every name again.
local text_cache = setmetatable({}, { __mode = "k" })
local function texts_of(entries, step)
  local texts = text_cache[entries]
  if texts then
    return texts
  end
  texts = { entries = {}, headers = {} }
  for i, e in ipairs(entries) do
    texts.entries[e] = SYMBOLS[e.status] .. display(e.rel)
    if i % 1024 == 0 then
      step()
    end
  end
  for i, text in ipairs(group.header_texts(entries, step)) do
    texts.headers[text] = display(text)
    if i % 1024 == 0 then
      step()
    end
  end
  text_cache[entries] = texts
  return texts
end

-- First half of M.render: fills a new, not yet shown result buffer. step()
-- is called periodically so a caller running this in a coroutine can yield
-- to the event loop while a large list is built. Returns the view for
-- M.show (or M.discard if it is no longer wanted).
function M.build(ctx, step)
  step = step or noop
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "dirdiff"

  local sort_line = string.format(
    "Sort: %s | Equal: %s | Diff-first: %s",
    ctx.sort.separation,
    ctx.sort.equal,
    tostring(ctx.sort.diff_first)
  )
  local lines = {
    "A: " .. display(ctx.root_a),
    "B: " .. display(ctx.root_b),
    sort_line,
  }
  -- Scan failures: the comparison is incomplete for these directories.
  local warnings = ctx.warnings or {}
  if #warnings > 0 then
    lines[#lines + 1] = "Incomplete comparison:"
    for _, w in ipairs(warnings) do
      lines[#lines + 1] = "  " .. display(w)
    end
  end
  lines[#lines + 1] = ""
  -- Lines before the first grouped item.
  local PRELUDE = #lines
  local items, folds = group.build(ctx.entries, ctx.sort, step)
  -- By line; sized up front, since filling large sparse tables is slow.
  local line_map = new_table(PRELUDE + #items, 0) -- 1-indexed buffer line -> entry
  local hl = new_table(PRELUDE + #items, 0) -- 1-indexed buffer line -> highlight group
  -- Header line -> its group's key (its label under its top-level label's).
  local fold_keys = {}

  if #items == 0 then
    lines[#lines + 1] = "No differences."
  else
    local texts = texts_of(ctx.entries, step)
    local entry_texts, header_texts = texts.entries, texts.headers
    local n = #lines
    local top
    for _, item in ipairs(items) do
      n = n + 1
      local kind = item.kind
      if kind == "entry" then
        local e = item.entry
        lines[n] = entry_texts[e]
        line_map[n] = e
        hl[n] = GROUPS[e.status]
      elseif kind == "header" then
        local text = header_texts[item.text]
        local indent = item.level == 2 and "  " or ""
        local unit = item.count == 1 and "file" or "files"
        lines[n] = indent .. text .. " (" .. item.count .. " " .. unit .. ") " .. FOLD_OPEN
        hl[n] = item.level == 2 and "DirDiffSubHeader" or "DirDiffGroupHeader"
        if item.level == 1 then
          top = item.text
          fold_keys[n] = top
        else
          fold_keys[n] = top .. "\0" .. item.text
        end
      else
        lines[n] = ""
      end
      -- Not on every item: LuaJIT cannot compile a yield from step(), and
      -- hitting one too often leaves the loop interpreted for good, slowing
      -- every later synchronous rebuild too.
      if n % 1024 == 0 then
        step()
      end
    end
  end

  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  views[buf] = { hl = hl }
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      views[buf] = nil
    end,
  })

  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false

  return { buf = buf, lines = lines, line_map = line_map, folds = folds, fold_keys = fold_keys, prelude = PRELUDE }
end

-- Drops a view from M.build that will not be shown.
function M.discard(view)
  if vim.api.nvim_buf_is_valid(view.buf) then
    vim.api.nvim_buf_delete(view.buf, { force = true })
  end
end

local function show_in_window(state, old_buf, target_win, view, refreshing)
  local buf, line_map, folds, PRELUDE = view.buf, view.line_map, view.folds, view.prelude
  -- A re-render (sort toggle, refresh) keeps the cursor on the entry it was on.
  -- On a group header, it stays on that group's header.
  local cursor_rel, cursor_key
  if state.line_map and vim.api.nvim_win_get_buf(target_win) == old_buf then
    local lnum = vim.api.nvim_win_get_cursor(target_win)[1]
    local old = state.line_map[lnum]
    cursor_rel = old and old.rel
    cursor_key = state.fold_keys and state.fold_keys[lnum]
  end
  -- A refresh keeps each group the user folded or unfolded as it was.
  local was_closed
  if refreshing and state.fold_keys and vim.api.nvim_win_get_buf(target_win) == old_buf then
    was_closed = {}
    local old_keys = state.fold_keys
    local lnums = vim.tbl_keys(old_keys)
    table.sort(lnums)
    vim.api.nvim_win_call(target_win, function()
      -- A top-level header comes before its sub-headers: opening its fold
      -- (the old buffer is being replaced anyway) reveals theirs.
      for _, lnum in ipairs(lnums) do
        local closed = vim.fn.foldclosed(lnum) == lnum
        was_closed[old_keys[lnum]] = closed
        if closed then
          vim.cmd(lnum .. "foldopen")
        end
      end
    end)
  end
  vim.api.nvim_win_set_buf(target_win, buf)

  -- Native folds so every group (not just "hidden" equal blocks) is
  -- user-collapsible with zo/za; the header's baked-in "▼"/"▶" (via
  -- M.foldtext) tracks the open/closed state automatically.
  vim.wo[target_win].foldmethod = "manual"
  vim.wo[target_win].foldenable = true
  -- Use scope="local" (not vim.wo, which also sets the hidden global default
  -- for this window-local option) so this custom foldtext doesn't become the
  -- default for every window Neovim creates afterwards, including win_a/win_b.
  vim.api.nvim_set_option_value("foldtext", "v:lua.require'dirdiff.ui'.foldtext()", {
    scope = "local",
    win = target_win,
  })
  if #folds > 0 then
    -- One batch: a command call per fold is slow on a large list.
    local parts, n = {}, 0
    local function add(r, cmd)
      parts[n + 1], parts[n + 2], parts[n + 3], parts[n + 4] = PRELUDE + r.first, ",", PRELUDE + r.last, cmd
      n = n + 4
    end
    for _, r in ipairs(folds) do
      add(r, "fold\n")
    end
    parts[n + 1], n = "normal! zR\n", n + 1
    for _, r in ipairs(folds) do
      local closed = r.closed
      local kept = was_closed and was_closed[view.fold_keys[PRELUDE + r.first]]
      if kept ~= nil then
        closed = kept
      end
      if closed then
        add(r, "foldclose\n")
      end
    end
    vim.api.nvim_win_call(target_win, function()
      vim.api.nvim_exec2(table.concat(parts), {})
    end)
  end

  if cursor_key then
    for lnum, key in pairs(view.fold_keys) do
      if key == cursor_key then
        vim.api.nvim_win_set_cursor(target_win, { lnum, 0 })
        break
      end
    end
  end
  for lnum, e in pairs(line_map) do
    if e.rel == cursor_rel then
      vim.api.nvim_win_set_cursor(target_win, { lnum, 0 })
    end
  end
end

function M.can_replace_result(wins)
  for _, win in ipairs(wins) do
    if vim.wo[win].winfixbuf then
      vim.notify("dirdiff: a result window is fixed to its buffer; run :setlocal nowinfixbuf there first",
        vim.log.levels.WARN)
      return false
    end
  end
  return true
end

-- Second half of M.render: shows a built view in ctx.win (or the current
-- window) and binds its keymaps.
function M.show(ctx, view)
  local state = ctx.state
  local buf, lines, line_map = view.buf, view.lines, view.line_map
  local target_win = ctx.win or vim.api.nvim_get_current_win()
  local old_buf = state.buf
  local wins = (ctx.refreshing or ctx.toggling) and vim.fn.win_findbuf(old_buf) or { target_win }
  if not M.can_replace_result(wins) then
    M.discard(view)
    return
  end

  -- Make buf the current result buffer *before* it replaces the old one in
  -- the window: the old buffer's wipeout is then recognised as a re-render
  -- (not a close) and leaves the diff panes alone.
  state.buf = buf
  state.tabpage = vim.api.nvim_win_get_tabpage(target_win)
  for _, win in ipairs(wins) do
    show_in_window(state, old_buf, win, view, ctx.refreshing)
  end
  state.fold_keys = view.fold_keys
  state.line_map = line_map

  -- Fires however the result buffer goes away (the `close` keymap, :bd,
  -- :bwipeout) since bufhidden=wipe means it always ends in a wipeout.
  local tabpage = state.tabpage
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      if state.buf ~= buf then
        return
      end
      cleanup_on_close(state, tabpage)
    end,
  })

  -- The entry still shown in the diff panes stays marked at its new line.
  local roots = ctx.root_a .. "\0" .. ctx.root_b
  local shown = #pane_wins(state) > 0 and state.current_roots == roots
  for lnum, e in pairs(line_map) do
    if shown and e.rel == state.current_rel then
      mark_current_line(state, buf, lnum, #lines[lnum])
    end
  end

  local function map(lhs, fn)
    bind(buf, lhs, fn)
  end

  local keymaps = ctx.keymaps or {}

  map(keymaps.open, function()
    local lnum = vim.api.nvim_win_get_cursor(0)[1]
    local entry = line_map[lnum]
    if entry then
      local opened = open_entry(state, vim.api.nvim_get_current_win(), entry, ctx.layout, keymaps.goto_list)
      if opened then
        mark_current_line(state, buf, lnum, #lines[lnum])
        state.current_rel = entry.rel
        state.current_roots = roots
      end
    end
  end)

  local function refresh()
    if ctx.on_refresh then
      ctx.on_refresh()
    end
  end
  map(keymaps.refresh, refresh)

  map(keymaps.close, function()
    -- Closing the comparison closes the diff panes too: like :close, refuse
    -- while that would abandon unsaved changes under 'nohidden'.
    local unsaved = unsaved_buf_in(pane_wins(state))
    if unsaved then
      vim.notify(
        "dirdiff: save the changed file before closing the comparison: " .. vim.api.nvim_buf_get_name(unsaved),
        vim.log.levels.WARN
      )
      return
    end
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  map(keymaps.toggle_separation, function()
    if ctx.on_toggle_separation then
      ctx.on_toggle_separation()
    end
  end)

  map(keymaps.toggle_equal, function()
    if ctx.on_toggle_equal then
      ctx.on_toggle_equal()
    end
  end)

  map(keymaps.toggle_diff_first, function()
    if ctx.on_toggle_diff_first then
      ctx.on_toggle_diff_first()
    end
  end)

  return buf
end

-- ctx = { state (from M.new_state), root_a, root_b, entries, sort, keymaps, win, on_refresh,
--         on_toggle_separation, on_toggle_equal, on_toggle_diff_first, refreshing, toggling }
function M.render(ctx)
  return M.show(ctx, M.build(ctx))
end

return M
