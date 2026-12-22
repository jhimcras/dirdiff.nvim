-- Public API and orchestration for dirdiff.nvim.
local config = require("dirdiff.config")
local path = require("dirdiff.path")
local scan = require("dirdiff.scan")
local diff = require("dirdiff.diff")
local content = require("dirdiff.content")
local group = require("dirdiff.group")
local ui = require("dirdiff.ui")

local M = {}

-- Soft lock: reject overlapping comparison/refresh requests (spec 2.2).
local is_comparing = false
-- One session per comparison/result list (each normally in its own tab):
-- { root_a, root_b, entries, ui }. `entries` are the full resolved entries
-- (incl. "equal") from the last completed compare, kept so sort/grouping
-- toggles can re-render without re-scanning; `ui` is the per-list UI state
-- owned by dirdiff.ui. Most recently rendered is last.
local sessions = {}

function M.setup(opts)
  config.setup(opts)
  ui.setup_highlights(config.options.highlights)
end

local function session_open(session)
  return session.ui.buf ~= nil and vim.api.nvim_buf_is_valid(session.ui.buf)
end

-- Drops sessions whose result buffer is gone and returns the live ones.
local function live_sessions()
  local live = {}
  for _, session in ipairs(sessions) do
    if session_open(session) then
      live[#live + 1] = session
    end
  end
  sessions = live
  return live
end

-- Session whose result list or diff panes are in the current tab, or nil.
local function current_session()
  local tabpage = vim.api.nvim_get_current_tabpage()
  for _, session in ipairs(live_sessions()) do
    if session.ui.tabpage == tabpage then
      return session
    end
  end
end

-- The comparison in the current tab, else the most recently rendered one.
local function default_session()
  local session = current_session()
  if session then
    return session
  end
  local live = live_sessions()
  return live[#live]
end

-- Reuses the window currently showing the session's result buffer if it's
-- still open (so :DirDiff again, and refresh/toggle re-renders, stay in
-- place); otherwise opens a fresh tab for the result list.
local function target_list_window(session)
  if session_open(session) then
    local win = vim.fn.win_findbuf(session.ui.buf)[1]
    if win then
      return win
    end
  end
  vim.cmd("tabnew")
  return vim.api.nvim_get_current_win()
end

-- Longest stretch of result processing before yielding to the event loop.
local SLICE_NS = 10 * 1000 * 1000

-- Runs fn(step) in a coroutine; step() yields to the event loop (resuming
-- via vim.schedule) once the current slice is used up, so processing a large
-- result keeps the editor responsive. Calls done(result) when fn returns.
local function sliced(fn, done)
  local deadline
  local co = coroutine.create(fn)
  local function step()
    if vim.uv.hrtime() > deadline then
      coroutine.yield()
    end
  end
  local function resume()
    deadline = vim.uv.hrtime() + SLICE_NS
    local ok, res = coroutine.resume(co, step)
    if not ok then
      is_comparing = false
      error(debug.traceback(co, res))
    end
    if coroutine.status(co) == "dead" then
      done(res)
    else
      vim.schedule(resume)
    end
  end
  resume()
end

local function render_ctx(session, win)
  return {
    state = session.ui,
    root_a = session.root_a,
    root_b = session.root_b,
    entries = session.entries,
    warnings = session.warnings,
    sort = config.options.sort,
    keymaps = config.options.keymaps,
    layout = config.options.layout,
    win = win,
    on_refresh = function()
      M.refresh(session)
    end,
    on_toggle_separation = M.toggle_separation,
    on_toggle_equal = M.toggle_equal,
    on_toggle_diff_first = M.toggle_diff_first,
  }
end

local function mark_rendered(session)
  session.stale = false
  if not vim.tbl_contains(sessions, session) then
    sessions[#sessions + 1] = session
  end
end

-- Runs fn with Lua's garbage collector paused, so a burst of allocations
-- (rendering a large list) does not also pay for collecting the rest of the
-- heap while the user waits; the collector catches up gradually afterwards.
local function without_gc(fn)
  -- Lua 5.1 has no "isrunning"; there the collector is assumed running.
  local known, running = pcall(collectgarbage, "isrunning")
  running = not known or running
  collectgarbage("stop")
  local ok, err = pcall(fn)
  if running then
    collectgarbage("restart")
  end
  if not ok then
    error(err, 0)
  end
end

-- Renders session.entries into win (or the current window if win is nil),
-- using the current sort/keymaps config. Supersedes a pending
-- render_session_sliced of the same session.
local function render_session(session, win)
  session.render_gen = (session.render_gen or 0) + 1
  local ctx = render_ctx(session, win)
  ctx.toggling = true
  without_gc(function()
    if ui.render(ctx) then
      mark_rendered(session)
    end
  end)
end

-- Like render_session, but builds the list over several event loop ticks and
-- shows it in target_list_window(session) once done. The result is dropped
-- if another render of the session happened meanwhile (it already shows the
-- same entries) or, for a refresh, if the list was closed. done() is called
-- either way.
local function render_session_sliced(session, refreshing, done)
  session.render_gen = (session.render_gen or 0) + 1
  local gen = session.render_gen
  local ctx = render_ctx(session)
  sliced(function(step)
    return ui.build(ctx, step)
  end, function(view)
    if session.render_gen ~= gen or (refreshing and not session_open(session)) then
      ui.discard(view)
      done(true)
      return
    end
    ctx.win = target_list_window(session)
    ctx.refreshing = refreshing
    local shown = ui.show(ctx, view)
    if shown then
      mark_rendered(session)
    end
    done(shown)
  end)
end

-- Mutates config.options.sort (so the change persists as the session
-- default) and re-renders the result list the user is looking at (the one in
-- the current tab, else the most recent) in place, without a re-scan. Rendering
-- a large list is costly, so every other open list is only marked stale and is
-- re-rendered when its tab is entered. Never hijacks an unrelated window.
local function apply_toggle(mutate)
  local visible = default_session()
  if visible and not ui.can_replace_result(vim.fn.win_findbuf(visible.ui.buf)) then
    return
  end
  mutate()
  local rendered = false
  for _, session in ipairs(live_sessions()) do
    local winid = vim.fn.win_findbuf(session.ui.buf)[1]
    if winid then
      if session == visible then
        render_session(session, winid)
      else
        session.stale = true
      end
      rendered = true
    end
  end
  if not rendered then
    vim.notify("dirdiff: setting saved for the next :DirDiff", vim.log.levels.INFO)
  end
end

-- Re-renders a list left stale by a toggle once its tab is shown.
vim.api.nvim_create_autocmd("TabEnter", {
  group = vim.api.nvim_create_augroup("dirdiff_stale", { clear = true }),
  callback = function()
    local session = current_session()
    if session and session.stale then
      local winid = vim.fn.win_findbuf(session.ui.buf)[1]
      if winid and vim.api.nvim_win_get_tabpage(winid) == vim.api.nvim_get_current_tabpage() then
        render_session(session, winid)
      end
    end
  end,
})

function M.toggle_separation()
  apply_toggle(function()
    config.options.sort.separation = group.next_separation(config.options.sort.separation)
  end)
end

function M.toggle_equal()
  apply_toggle(function()
    config.options.sort.equal = group.next_equal(config.options.sort.equal)
  end)
end

function M.toggle_diff_first()
  apply_toggle(function()
    config.options.sort.diff_first = not config.options.sort.diff_first
  end)
end

-- Jumps focus to the window showing the result list of the comparison in
-- the current tab (else the most recent one), if it's still open. Used by
-- :DirDiffGotoList.
function M.goto_list()
  local session = default_session()
  if session then
    ui.goto_list(session.ui)
  end
end

local function under(rel, prefix)
  return prefix == "" or rel == prefix or rel:sub(1, #prefix + 1) == prefix .. "/"
end

-- Drops entries whose other side could not be listed (unreadable directory):
-- their absence there is unknown, so they must not show as one-sided. Returns
-- the remaining entries and display lines describing each failed directory.
local function apply_scan_errors(entries, errs_a, errs_b, root_a, root_b)
  local warnings = {}
  for _, side in ipairs({ { "A", root_a, errs_a }, { "B", root_b, errs_b } }) do
    for _, e in ipairs(side[3]) do
      local where = e.rel == "" and side[2] or (side[2] .. "/" .. e.rel)
      warnings[#warnings + 1] = string.format("%s: cannot read %s (%s)", side[1], where, e.err)
    end
  end
  if #warnings == 0 then
    return entries, warnings
  end
  local kept = {}
  for _, entry in ipairs(entries) do
    local unknown = false
    -- "added" is only in A, so B's failures make it unknown; "deleted" the reverse.
    local errs = entry.status == "added" and errs_b or (entry.status == "deleted" and errs_a or {})
    for _, e in ipairs(errs) do
      if under(path.compare_key(entry.rel), path.compare_key(e.rel)) then
        unknown = true
        break
      end
    end
    if not unknown then
      kept[#kept + 1] = entry
    end
  end
  table.sort(warnings)
  return kept, warnings
end

local function compare(session, root_a, root_b, refreshing)
  if is_comparing then
    vim.notify("dirdiff: a scan is already in progress", vim.log.levels.INFO)
    return
  end
  if vim.fn.isdirectory(root_a) == 0 then
    vim.notify("dirdiff: not a directory: " .. root_a, vim.log.levels.ERROR)
    return
  end
  if vim.fn.isdirectory(root_b) == 0 then
    vim.notify("dirdiff: not a directory: " .. root_b, vim.log.levels.ERROR)
    return
  end

  -- Highlight groups are idempotent + default=true, so this is safe to call
  -- even when the user never invoked setup().
  ui.setup_highlights(config.options.highlights)

  is_comparing = true
  session.root_a = root_a
  session.root_b = root_b

  local snap_a, snap_b, errs_a, errs_b
  local function try_render()
    if snap_a and snap_b then
      -- Confirm same-size/different-mtime candidates by content before
      -- rendering; is_comparing is released once the list is rendered.
      sliced(function(step)
        return diff.compute(snap_a, snap_b, config.options.compare, step)
      end, function(computed)
        content.resolve(computed, config.options.compare, function(entries)
          -- A refresh whose list was closed meanwhile must not reopen it.
          if refreshing and not session_open(session) then
            is_comparing = false
            return
          end
          local previous_entries, previous_warnings = session.entries, session.warnings
          session.entries, session.warnings = apply_scan_errors(entries, errs_a, errs_b, root_a, root_b)
          if #session.warnings > 0 then
            vim.notify("dirdiff: incomplete comparison\n" .. table.concat(session.warnings, "\n"), vim.log.levels.WARN)
          end
          render_session_sliced(session, refreshing, function(shown)
            if not shown then
              session.entries, session.warnings = previous_entries, previous_warnings
            end
            is_comparing = false
          end)
        end)
      end)
    end
  end

  scan.scan(root_a, config.options, function(s, errs)
    snap_a, errs_a = s, errs
    try_render()
  end)
  scan.scan(root_b, config.options, function(s, errs)
    snap_b, errs_b = s, errs
    try_render()
  end)
end

-- dir1 defaults to the current working directory when only one path is given (spec 3.3).
function M.open(dir1, dir2)
  local function root(p)
    local n, unresolved = path.normalize(p)
    if unresolved then
      vim.notify("dirdiff: not a directory: " .. p, vim.log.levels.ERROR)
      return nil
    end
    return path.absolute(n)
  end
  local root_a, root_b
  if dir2 then
    root_a = root(dir1)
    root_b = root_a and root(dir2)
  else
    root_a = path.absolute(vim.fn.getcwd())
    root_b = root(dir1)
  end
  if not root_b then
    return
  end
  compare(current_session() or { ui = ui.new_state() }, root_a, root_b)
end

-- Rescans the roots of `session` (default: the comparison in the current
-- tab, else the most recent one) and re-renders it in place.
function M.refresh(session)
  session = session or default_session()
  if not session then
    return
  end
  compare(session, session.root_a, session.root_b, true)
end

return M
