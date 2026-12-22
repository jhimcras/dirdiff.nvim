local dirdiff = require("dirdiff")
local config = require("dirdiff.config")

-- Creates two temp dirs with one "modified" pair per entry in `pairs_spec`
-- ({ rel, content_a, content_b }). Different byte lengths so the entries are
-- unambiguously "modified" -- same-size files short-circuit to "equal"
-- without content comparison and get hidden by the default sort.equal="skip".
local function make_roots(pairs_spec)
  local base = vim.fn.tempname()
  vim.fn.mkdir(base .. "/a", "p")
  vim.fn.mkdir(base .. "/b", "p")
  for _, p in ipairs(pairs_spec) do
    vim.fn.mkdir(vim.fn.fnamemodify(base .. "/a/" .. p.rel, ":h"), "p")
    vim.fn.mkdir(vim.fn.fnamemodify(base .. "/b/" .. p.rel, ":h"), "p")
    vim.fn.writefile({ p.content_a }, base .. "/a/" .. p.rel)
    vim.fn.writefile({ p.content_b }, base .. "/b/" .. p.rel)
  end
  return base .. "/a", base .. "/b"
end

local function open_dirdiff(pairs_spec)
  config.setup({})
  local root_a, root_b = make_roots(pairs_spec)
  dirdiff.open(root_a, root_b)
  vim.wait(500, function()
    return vim.bo.filetype == "dirdiff"
  end, 10)
  return vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
end

-- Finds the buffer line for a "~ <rel>" (modified) entry.
local function modified_lnum(buf, rel)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line == "~ " .. rel then
      return i
    end
  end
  error("no modified entry line for " .. rel)
end

local function press_enter_on(list_win, list_buf, rel)
  vim.api.nvim_set_current_win(list_win)
  vim.api.nvim_win_set_cursor(list_win, { modified_lnum(list_buf, rel), 0 })
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
  vim.wait(200)
end

local function press_close(list_win)
  vim.api.nvim_set_current_win(list_win)
  vim.api.nvim_feedkeys("q", "x", false)
  vim.wait(200)
end

-- Every diff/other window in tabpage besides list_win.
local function other_wins(tabpage, list_win)
  local out = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
    if w ~= list_win then
      out[#out + 1] = w
    end
  end
  return out
end

describe("dirdiff.ui diff split sizing", function()
  after_each(function()
    vim.cmd("tabfirst")
    pcall(vim.cmd, "tabonly!")
  end)

  it("sizes list/A/B from list_win's real available width, not vim.o.columns (wide layout)", function()
    vim.o.columns = 160
    vim.o.lines = 40
    local list_win, list_buf = open_dirdiff({
      { rel = "one.txt", content_a = "hello a, a longer line for a", content_b = "hello b" },
    })

    -- Squeeze list_win's real space with a sibling window opened on a real
    -- (unrelated) file -- plain `:vsplit` with no arg would just duplicate
    -- the current buffer instead of being a genuinely separate window.
    local unrelated_file = vim.fn.tempname()
    vim.fn.writefile({ "unrelated" }, unrelated_file)
    vim.cmd("vsplit " .. vim.fn.fnameescape(unrelated_file))
    vim.api.nvim_set_current_win(list_win)

    local avail_w = vim.api.nvim_win_get_width(list_win)
    press_enter_on(list_win, list_buf, "one.txt")

    local cfg = config.options.layout.wide
    local expected = math.floor(avail_w * cfg.list / (cfg.list + cfg.a + cfg.b))
    local buggy = math.floor(vim.o.columns * cfg.list / (cfg.list + cfg.a + cfg.b))
    local actual = vim.api.nvim_win_get_width(list_win)

    assert.is_true(
      math.abs(actual - expected) <= 1,
      string.format("list width %d should match real-space proportion %d (not full-editor-width %d)", actual, expected, buggy)
    )
  end)

  it("gives list_win the configured fixed height and splits A/B by ratio (tall layout)", function()
    vim.o.columns = 80
    vim.o.lines = 100
    local list_win, list_buf = open_dirdiff({
      { rel = "one.txt", content_a = "hello a, a longer line for a", content_b = "hello b" },
    })

    press_enter_on(list_win, list_buf, "one.txt")

    local cfg = config.options.layout.tall
    assert.equals(cfg.list_height, vim.api.nvim_win_get_height(list_win))

    local diff_wins = other_wins(vim.api.nvim_win_get_tabpage(list_win), list_win)
    assert.equals(2, #diff_wins)
    table.sort(diff_wins, function(a, b)
      return vim.api.nvim_win_get_position(a)[2] < vim.api.nvim_win_get_position(b)[2]
    end)
    local win_a, win_b = diff_wins[1], diff_wins[2]
    local total = vim.api.nvim_win_get_width(win_a) + vim.api.nvim_win_get_width(win_b) + 1
    local expected_a = math.floor(total * cfg.a / (cfg.a + cfg.b))
    assert.is_true(math.abs(vim.api.nvim_win_get_width(win_a) - expected_a) <= 2)
  end)
end)

describe("dirdiff.ui diff pane reuse", function()
  after_each(function()
    vim.cmd("tabfirst")
    pcall(vim.cmd, "tabonly!")
  end)

  it("reuses the same diff windows when navigating between two modified entries", function()
    local list_win, list_buf = open_dirdiff({
      { rel = "one.txt", content_a = "hello a, a longer line for a", content_b = "hello b" },
      { rel = "two.txt", content_a = "foo a, a longer line for a", content_b = "foo b" },
    })

    press_enter_on(list_win, list_buf, "one.txt")
    local tabpage = vim.api.nvim_win_get_tabpage(list_win)
    local first = other_wins(tabpage, list_win)
    table.sort(first)
    assert.equals(2, #first)

    press_enter_on(list_win, list_buf, "two.txt")
    local second = other_wins(tabpage, list_win)
    table.sort(second)

    assert.same(first, second)
  end)

  it("keeps diff mode on an unrelated diff window in the same tab when navigating", function()
    local list_win, list_buf = open_dirdiff({
      { rel = "one.txt", content_a = "hello a, a longer line for a", content_b = "hello b" },
      { rel = "two.txt", content_a = "foo a, a longer line for a", content_b = "foo b" },
    })

    local unrelated_file = vim.fn.tempname()
    vim.fn.writefile({ "unrelated" }, unrelated_file)
    vim.cmd("vsplit " .. vim.fn.fnameescape(unrelated_file))
    local unrelated_win = vim.api.nvim_get_current_win()
    vim.cmd("diffthis")

    press_enter_on(list_win, list_buf, "one.txt")
    assert.is_true(vim.wo[unrelated_win].diff)

    press_enter_on(list_win, list_buf, "two.txt")
    assert.is_true(vim.wo[unrelated_win].diff)
  end)

  it("closes and re-splits when the pane count changes (two-sided -> one-sided)", function()
    local list_win, list_buf = open_dirdiff({
      { rel = "one.txt", content_a = "hello a, a longer line for a", content_b = "hello b" },
    })
    press_enter_on(list_win, list_buf, "one.txt")
    local tabpage = vim.api.nvim_win_get_tabpage(list_win)
    assert.equals(2, #other_wins(tabpage, list_win))

    -- Add an "A only" entry (b-side removed) and open it: only one side
    -- exists, so open_entry must fall back to close+resplit with a single pane.
    local base = vim.fn.tempname()
    vim.fn.mkdir(base .. "/a", "p")
    vim.fn.mkdir(base .. "/b", "p")
    vim.fn.writefile({ "only on a side" }, base .. "/a/added.txt")
    config.setup({})
    dirdiff.open(base .. "/a", base .. "/b")
    -- Same tab: the new comparison re-renders in the existing list window
    -- (focus stays where it was).
    vim.wait(500, function()
      return table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(list_win), 0, -1, false), "\n"):find("added.txt", 1, true)
    end, 10)
    list_buf = vim.api.nvim_win_get_buf(list_win)
    vim.api.nvim_set_current_win(list_win)
    local added_lnum
    for i, line in ipairs(vim.api.nvim_buf_get_lines(list_buf, 0, -1, false)) do
      if line == "+ added.txt" then
        added_lnum = i
      end
    end
    assert.is_not_nil(added_lnum)
    vim.api.nvim_win_set_cursor(list_win, { added_lnum, 0 })
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
    vim.wait(200)

    tabpage = vim.api.nvim_win_get_tabpage(list_win)
    assert.equals(1, #other_wins(tabpage, list_win))
  end)
end)

describe("dirdiff.ui cleanup on close", function()
  after_each(function()
    vim.cmd("tabfirst")
    pcall(vim.cmd, "tabonly!")
  end)

  it("closes diff panes and the whole tab when nothing else is open", function()
    local list_win, list_buf = open_dirdiff({
      { rel = "one.txt", content_a = "hello a, a longer line for a", content_b = "hello b" },
    })
    press_enter_on(list_win, list_buf, "one.txt")
    local tabpage = vim.api.nvim_win_get_tabpage(list_win)
    local diff_wins = other_wins(tabpage, list_win)
    assert.equals(2, #diff_wins)

    press_close(list_win)

    assert.is_false(vim.api.nvim_tabpage_is_valid(tabpage))
    for _, w in ipairs(diff_wins) do
      assert.is_false(vim.api.nvim_win_is_valid(w))
    end
  end)

  it("closes a loclist opened from a diff pane, but leaves an unrelated window and its own loclist alone", function()
    local list_win, list_buf = open_dirdiff({
      { rel = "one.txt", content_a = "hello a, a longer line for a", content_b = "hello b" },
    })

    -- A genuinely unrelated window (real file, not a duplicate of the list
    -- buffer) with its own loclist -- not owned by any diff pane, so it must
    -- survive cleanup.
    local unrelated_file = vim.fn.tempname()
    vim.fn.writefile({ "unrelated" }, unrelated_file)
    vim.cmd("vsplit " .. vim.fn.fnameescape(unrelated_file))
    local unrelated_win = vim.api.nvim_get_current_win()
    vim.fn.setloclist(unrelated_win, { { text = "dummy", bufnr = vim.api.nvim_win_get_buf(unrelated_win) } })
    vim.api.nvim_win_call(unrelated_win, function()
      vim.cmd("lopen")
    end)
    vim.wait(100)
    vim.api.nvim_set_current_win(list_win)

    press_enter_on(list_win, list_buf, "one.txt")
    local tabpage = vim.api.nvim_win_get_tabpage(list_win)
    local diff_wins = other_wins(tabpage, list_win)
    local win_a
    for _, w in ipairs(diff_wins) do
      local info = vim.fn.getwininfo(w)[1]
      if info.loclist ~= 1 and w ~= unrelated_win then
        win_a = w
        break
      end
    end
    assert.is_not_nil(win_a)

    -- A loclist opened from inside the diff pane itself: owned by win_a,
    -- so it must close together with the diff panes.
    vim.fn.setloclist(win_a, { { text = "dummy", bufnr = vim.api.nvim_win_get_buf(win_a) } })
    vim.api.nvim_win_call(win_a, function()
      vim.cmd("lopen")
    end)
    vim.wait(100)
    local owned_loclist_win
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
      local info = vim.fn.getwininfo(w)[1]
      if info.loclist == 1 and vim.fn.getloclist(w, { filewinid = 0 }).filewinid == win_a then
        owned_loclist_win = w
      end
    end
    assert.is_not_nil(owned_loclist_win)

    press_close(list_win)

    assert.is_true(vim.api.nvim_tabpage_is_valid(tabpage), "tab stays open because the unrelated window remains")
    assert.is_true(vim.api.nvim_win_is_valid(unrelated_win), "unrelated window survives")
    assert.is_false(vim.api.nvim_win_is_valid(owned_loclist_win), "loclist owned by the diff pane is closed")

    local has_unrelated_loclist = false
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
      if vim.fn.getwininfo(w)[1].loclist == 1 then
        has_unrelated_loclist = true
      end
    end
    assert.is_true(has_unrelated_loclist, "the unrelated window's own loclist survives")
  end)

  for _, opened in ipairs({ false, true }) do
    it("q leaves a quickfix window opened before any diff pane alone"
      .. (opened and " (a diff was opened since)" or ""), function()
      local list_win, list_buf = open_dirdiff({
        { rel = "one.txt", content_a = "hello a, a longer line for a", content_b = "hello b" },
      })
      local tabpage = vim.api.nvim_win_get_tabpage(list_win)
      local notes = vim.fn.tempname()
      vim.fn.writefile({ "TODO: follow up" }, notes)
      vim.cmd("vsplit " .. vim.fn.fnameescape(notes))
      local notes_win = vim.api.nvim_get_current_win()
      vim.cmd("vimgrep /TODO/ " .. vim.fn.fnameescape(notes))
      vim.cmd("copen")
      local qf_win = vim.api.nvim_get_current_win()
      assert.equals(1, vim.fn.getwininfo(qf_win)[1].quickfix)
      local diff_wins = {}
      if opened then
        press_enter_on(list_win, list_buf, "one.txt")
        for _, w in ipairs(other_wins(tabpage, list_win)) do
          if w ~= notes_win and w ~= qf_win then
            diff_wins[#diff_wins + 1] = w
          end
        end
        assert.equals(2, #diff_wins)
      end

      press_close(list_win)

      assert.is_true(vim.api.nvim_tabpage_is_valid(tabpage))
      assert.is_false(vim.api.nvim_win_is_valid(list_win))
      assert.is_true(vim.api.nvim_win_is_valid(notes_win), "notes window survives")
      assert.is_true(vim.api.nvim_win_is_valid(qf_win), "quickfix window survives")
      assert.equals(1, #vim.fn.getqflist())
      for _, w in ipairs(diff_wins) do
        assert.is_false(vim.api.nvim_win_is_valid(w), "diff pane is closed")
      end
    end)
  end

  it("q closes a quickfix window opened while the diff panes are shown", function()
    local list_win, list_buf = open_dirdiff({
      { rel = "one.txt", content_a = "hello a, a longer line for a", content_b = "hello b" },
    })
    press_enter_on(list_win, list_buf, "one.txt")
    vim.fn.setqflist({ { text = "dummy", bufnr = vim.api.nvim_get_current_buf() } })
    vim.cmd("copen")
    local qf_win = vim.api.nvim_get_current_win()
    assert.equals(1, vim.fn.getwininfo(qf_win)[1].quickfix)

    press_close(list_win)

    assert.is_false(vim.api.nvim_win_is_valid(qf_win))
  end)
end)

-- Helpers for the multi-comparison / refresh specs below.

local function list_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function has_line(buf, text)
  return vim.tbl_contains(list_lines(buf), text)
end

-- Runs :DirDiff for the given roots from the current (non-list) tab and
-- returns the new result list's window and buffer.
local function open_roots(root_a, root_b, opts)
  config.setup(opts or {})
  dirdiff.open(root_a, root_b)
  vim.wait(500, function()
    return vim.bo.filetype == "dirdiff"
  end, 10)
  return vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
end

local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
end

local function press_enter_on_line(list_win, list_buf, line)
  for i, l in ipairs(list_lines(list_buf)) do
    if l == line then
      vim.api.nvim_set_current_win(list_win)
      vim.api.nvim_win_set_cursor(list_win, { i, 0 })
      press("<CR>")
      vim.wait(200)
      return
    end
  end
  error("no list line " .. line)
end

-- The diff panes of a list's tab: every window except the list itself,
-- ordered left to right.
local function panes_of(list_win)
  local wins = other_wins(vim.api.nvim_win_get_tabpage(list_win), list_win)
  table.sort(wins, function(a, b)
    return vim.api.nvim_win_get_position(a)[2] < vim.api.nvim_win_get_position(b)[2]
  end)
  return wins
end

local function win_path(win)
  return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
end

local function wait_for_line(buf, text)
  vim.wait(1000, function()
    return vim.api.nvim_buf_is_valid(buf) and has_line(buf, text)
  end, 10)
end

describe("dirdiff refresh and multiple comparisons", function()
  after_each(function()
    vim.cmd("tabfirst")
    pcall(vim.cmd, "tabonly!")
  end)

  for _, key in ipairs({ "gd", "ge", "gs" }) do
    it(key .. " updates both windows showing the same list", function()
      local root_a, root_b = make_roots({ { rel = "old.txt", content_a = "old", content_b = "" } })
      vim.fn.delete(root_b .. "/old.txt")
      local list_win, old_buf = open_roots(root_a, root_b)
      vim.cmd("vsplit")
      local split_win = vim.api.nvim_get_current_win()

      press(key)

      local new_buf = vim.api.nvim_win_get_buf(list_win)
      assert.are_not.equal(old_buf, new_buf)
      assert.equals(new_buf, vim.api.nvim_win_get_buf(split_win))
      assert.is_true(has_line(new_buf, "+ old.txt"))
    end)

    it(key .. " preserves a fixed list and works after it is unfixed", function()
      local root_a, root_b = make_roots({ { rel = "old.txt", content_a = "old", content_b = "" } })
      vim.fn.delete(root_b .. "/old.txt")
      local list_win, old_buf = open_roots(root_a, root_b)
      local before = list_lines(old_buf)
      vim.wo[list_win].winfixbuf = true
      vim.cmd("messages clear")

      press(key)

      local messages = vim.trim(vim.fn.execute("messages"))
      assert.is_truthy(messages:find(":setlocal nowinfixbuf", 1, true))
      assert.equals(1, #vim.split(messages, "\n"))
      assert.equals(old_buf, vim.api.nvim_win_get_buf(list_win))
      assert.same(before, list_lines(old_buf))

      vim.wo[list_win].winfixbuf = false
      press(key)
      assert.are_not.equal(old_buf, vim.api.nvim_win_get_buf(list_win))
      vim.fn.writefile({ "new" }, root_a .. "/new.txt")
      press("R")
      assert.is_true(vim.wait(1000, function()
        return has_line(vim.api.nvim_win_get_buf(list_win), "+ new.txt")
      end, 10))
    end)
  end

  it("R updates both windows showing the same list", function()
    local root_a, root_b = make_roots({ { rel = "old.txt", content_a = "old", content_b = "" } })
    vim.fn.delete(root_b .. "/old.txt")
    local list_win = open_roots(root_a, root_b)
    vim.cmd("vsplit")
    local split_win = vim.api.nvim_get_current_win()

    vim.fn.writefile({ "new" }, root_a .. "/new.txt")
    press("R")
    assert.is_true(vim.wait(1000, function()
      return has_line(vim.api.nvim_win_get_buf(list_win), "+ new.txt")
    end, 10))

    assert.are_not.equal(list_win, split_win)
    for _, win in ipairs({ list_win, split_win }) do
      assert.is_true(vim.api.nvim_win_is_valid(win))
      local shown = vim.api.nvim_win_get_buf(win)
      assert.is_true(has_line(shown, "+ new.txt"))
      assert.is_true(table.concat(list_lines(shown), "\n"):find("A only (2 files)", 1, true) ~= nil)
    end
  end)

  it("R preserves a fixed list and works after it is unfixed", function()
    local root_a, root_b = make_roots({ { rel = "old.txt", content_a = "old", content_b = "" } })
    vim.fn.delete(root_b .. "/old.txt")
    local list_win, list_buf = open_roots(root_a, root_b)
    local before = list_lines(list_buf)
    vim.wo[list_win].winfixbuf = true
    vim.fn.writefile({ "new" }, root_a .. "/aaa.txt")
    vim.cmd("messages clear")

    press("R")
    assert.is_true(vim.wait(1000, function()
      return vim.fn.execute("messages"):find(":setlocal nowinfixbuf", 1, true) ~= nil
    end, 10))
    assert.equals(1, #vim.split(vim.trim(vim.fn.execute("messages")), "\n"))
    assert.equals("n", vim.api.nvim_get_mode().mode)
    assert.equals(list_buf, vim.api.nvim_win_get_buf(list_win))
    assert.same(before, list_lines(list_buf))
    press_enter_on_line(list_win, list_buf, "+ old.txt")
    assert.equals(1, #panes_of(list_win))
    assert.is_true(vim.tbl_contains(vim.tbl_map(win_path, panes_of(list_win)),
      vim.uv.fs_realpath(root_a .. "/old.txt")))

    vim.api.nvim_set_current_win(list_win)
    vim.wo[list_win].winfixbuf = false
    press("R")
    assert.is_true(vim.wait(1000, function()
      return has_line(vim.api.nvim_win_get_buf(list_win), "+ aaa.txt")
    end, 10))
    local buf = vim.api.nvim_win_get_buf(list_win)
    assert.is_true(has_line(buf, "+ old.txt"))
  end)

  it("R keeps the open diff panes (same windows, files and diff mode)", function()
    local root_a, root_b = make_roots({
      { rel = "x.txt", content_a = "left", content_b = "right text" },
    })
    local list_win, list_buf = open_roots(root_a, root_b)
    press_enter_on_line(list_win, list_buf, "~ x.txt")
    local panes = panes_of(list_win)
    assert.equals(2, #panes)
    local paths = { win_path(panes[1]), win_path(panes[2]) }

    vim.fn.writefile({ "a" }, root_a .. "/added.txt")
    vim.api.nvim_set_current_win(list_win)
    press("R")
    wait_for_line(vim.api.nvim_win_get_buf(list_win), "+ added.txt")

    assert.is_true(has_line(vim.api.nvim_win_get_buf(list_win), "+ added.txt"))
    assert.same(panes, panes_of(list_win))
    assert.same(paths, { win_path(panes[1]), win_path(panes[2]) })
    assert.is_true(vim.wo[panes[1]].diff)
    assert.is_true(vim.wo[panes[2]].diff)
  end)

  it("R on the first of two comparisons rescans only that one", function()
    local a1, b1 = make_roots({ { rel = "first.txt", content_a = "one long", content_b = "1" } })
    local a2, b2 = make_roots({ { rel = "second.txt", content_a = "two long", content_b = "2" } })
    vim.cmd("tabfirst")
    local win1, buf1 = open_roots(a1, b1)
    vim.cmd("tabfirst")
    local win2, buf2 = open_roots(a2, b2)
    local tab1 = vim.api.nvim_win_get_tabpage(win1)
    local ntabs = #vim.api.nvim_list_tabpages()
    assert.equals(3, ntabs)
    local before2 = list_lines(buf2)

    vim.api.nvim_set_current_win(win1)
    vim.fn.writefile({ "x" }, a1 .. "/new-first.txt")
    press("R")
    wait_for_line(vim.api.nvim_win_get_buf(win1), "+ new-first.txt")

    assert.is_true(has_line(vim.api.nvim_win_get_buf(win1), "+ new-first.txt"))
    assert.is_true(has_line(vim.api.nvim_win_get_buf(win1), "~ first.txt"))
    assert.equals(tab1, vim.api.nvim_get_current_tabpage())
    assert.equals(win1, vim.api.nvim_get_current_win())
    assert.equals(ntabs, #vim.api.nvim_list_tabpages())
    assert.same(before2, list_lines(buf2))
    assert.is_false(has_line(vim.api.nvim_win_get_buf(win2), "~ first.txt"))
  end)

  it("q before a refresh completes does not reopen the list", function()
    local root_a, root_b = make_roots({ { rel = "x.txt", content_a = "left", content_b = "right text" } })
    local orig_tab = vim.api.nvim_get_current_tabpage()
    local list_win, list_buf = open_roots(root_a, root_b)
    local ntabs = #vim.api.nvim_list_tabpages()
    vim.fn.writefile({ "a" }, root_a .. "/added.txt")
    vim.api.nvim_set_current_win(list_win)
    press("R")
    press("q")
    vim.wait(500)

    assert.is_false(vim.api.nvim_buf_is_valid(list_buf))
    assert.equals(ntabs - 1, #vim.api.nvim_list_tabpages())
    assert.equals(orig_tab, vim.api.nvim_get_current_tabpage())
  end)

  it("q after a refresh completes closes normally, and R shows new entries while open", function()
    local root_a, root_b = make_roots({ { rel = "x.txt", content_a = "left", content_b = "right text" } })
    local orig_tab = vim.api.nvim_get_current_tabpage()
    local list_win = open_roots(root_a, root_b)
    vim.fn.writefile({ "a" }, root_a .. "/added.txt")
    vim.api.nvim_set_current_win(list_win)
    press("R")
    -- A refresh re-renders into a new buffer in the same window.
    wait_for_line(vim.api.nvim_win_get_buf(list_win), "+ added.txt")
    local list_buf = vim.api.nvim_win_get_buf(list_win)
    assert.is_true(has_line(list_buf, "+ added.txt"))
    press("q")
    vim.wait(200)
    assert.is_false(vim.api.nvim_buf_is_valid(list_buf))
    assert.equals(orig_tab, vim.api.nvim_get_current_tabpage())
  end)

  it("R keeps a group folded by hand folded and shows another group's new entry open", function()
    local base = vim.fn.tempname()
    vim.fn.mkdir(base .. "/a", "p")
    vim.fn.mkdir(base .. "/b", "p")
    vim.fn.writefile({ "x" }, base .. "/a/alpha.txt")
    vim.fn.writefile({ "x" }, base .. "/b/beta.txt")
    local list_win, list_buf = open_roots(base .. "/a", base .. "/b")
    local function header_lnum(label)
      for i, l in ipairs(list_lines(vim.api.nvim_win_get_buf(list_win))) do
        if vim.startswith(l, label .. " (") then
          return i
        end
      end
      error("no header " .. label)
    end
    vim.api.nvim_set_current_win(list_win)
    vim.api.nvim_win_set_cursor(list_win, { header_lnum("A only"), 0 })
    press("zc")
    assert.equals(header_lnum("A only"), vim.fn.foldclosed(header_lnum("A only")))

    vim.fn.writefile({ "x" }, base .. "/b/gamma.txt")
    vim.api.nvim_win_set_cursor(list_win, { header_lnum("B only"), 0 })
    press("R")
    wait_for_line(vim.api.nvim_win_get_buf(list_win), "- gamma.txt")

    local new_buf = vim.api.nvim_win_get_buf(list_win)
    assert.are_not.equals(list_buf, new_buf)
    assert.is_true(has_line(new_buf, "- gamma.txt"))
    local a_only, b_only = header_lnum("A only"), header_lnum("B only")
    vim.api.nvim_win_call(list_win, function()
      assert.equals(a_only, vim.fn.foldclosed(a_only))
      assert.equals(-1, vim.fn.foldclosed(b_only))
      for i, l in ipairs(list_lines(new_buf)) do
        if l == "- gamma.txt" or l == "- beta.txt" then
          assert.equals(-1, vim.fn.foldclosed(i))
        end
      end
    end)
  end)

  it("R on a folded group's header keeps the cursor there, so zo opens it with the new entry", function()
    local base = vim.fn.tempname()
    vim.fn.mkdir(base .. "/a", "p")
    vim.fn.mkdir(base .. "/b", "p")
    vim.fn.writefile({ "x" }, base .. "/a/alpha.txt")
    vim.fn.writefile({ "x" }, base .. "/b/beta.txt")
    local list_win = open_roots(base .. "/a", base .. "/b")
    local function header_lnum(label)
      for i, l in ipairs(list_lines(vim.api.nvim_win_get_buf(list_win))) do
        if vim.startswith(l, label .. " (") then
          return i
        end
      end
      error("no header " .. label)
    end
    vim.api.nvim_set_current_win(list_win)
    vim.api.nvim_win_set_cursor(list_win, { header_lnum("B only"), 0 })
    press("zc")
    assert.equals(header_lnum("B only"), vim.fn.foldclosed(header_lnum("B only")))

    vim.fn.writefile({ "x" }, base .. "/b/gamma.txt")
    press("R")
    wait_for_line(vim.api.nvim_win_get_buf(list_win), "- gamma.txt")

    local new_buf = vim.api.nvim_win_get_buf(list_win)
    local b_only = header_lnum("B only")
    assert.is_true(vim.startswith(list_lines(new_buf)[b_only], "B only (2 files)"))
    assert.equals(b_only, vim.api.nvim_win_get_cursor(list_win)[1])
    assert.equals(b_only, vim.fn.foldclosed(b_only))
    press("zo")
    assert.equals(-1, vim.fn.foldclosed(b_only))
    for i, l in ipairs(list_lines(new_buf)) do
      if l == "- gamma.txt" then
        assert.equals(-1, vim.fn.foldclosed(i))
      end
    end
  end)

  it("q on the first of two comparisons leaves the other tab's diff panes alone", function()
    local a1, b1 = make_roots({ { rel = "first.txt", content_a = "one long", content_b = "1" } })
    local a2, b2 = make_roots({ { rel = "second.txt", content_a = "left second", content_b = "right second!" } })
    vim.cmd("tabfirst")
    local win1, buf1 = open_roots(a1, b1)
    vim.cmd("tabfirst")
    local win2, buf2 = open_roots(a2, b2)
    press_enter_on_line(win2, buf2, "~ second.txt")
    local panes2 = panes_of(win2)
    assert.equals(2, #panes2)
    local paths2 = { win_path(panes2[1]), win_path(panes2[2]) }
    local tab1 = vim.api.nvim_win_get_tabpage(win1)
    local tab2 = vim.api.nvim_win_get_tabpage(win2)

    press_close(win1)

    assert.is_false(vim.api.nvim_tabpage_is_valid(tab1))
    assert.is_false(vim.api.nvim_buf_is_valid(buf1))
    assert.is_true(vim.api.nvim_tabpage_is_valid(tab2))
    assert.same(panes2, panes_of(win2))
    assert.same(paths2, { win_path(panes2[1]), win_path(panes2[2]) })
    assert.is_true(vim.wo[panes2[1]].diff and vim.wo[panes2[2]].diff)

    -- Control: closing the second one only closes its own tab.
    local a3, b3 = make_roots({ { rel = "third.txt", content_a = "three long", content_b = "3" } })
    vim.cmd("tabfirst")
    local win3, buf3 = open_roots(a3, b3)
    press_close(win2)
    assert.is_false(vim.api.nvim_tabpage_is_valid(tab2))
    assert.is_true(vim.api.nvim_win_is_valid(win3))
    assert.is_true(vim.api.nvim_buf_is_valid(buf3))
  end)

  it("DirDiffSeparation from another tab re-renders the existing result in place", function()
    local root_a, root_b = make_roots({
      { rel = "sub/x.txt", content_a = "left side", content_b = "r" },
    })
    local list_win, list_buf = open_roots(root_a, root_b)
    local group = require("dirdiff.group")
    local old = config.options.sort.separation
    assert.equals("diff_only", old)
    assert.is_true(vim.api.nvim_buf_get_lines(list_buf, 2, 3, false)[1]:find("diff_only", 1, true) ~= nil)

    vim.cmd("tabfirst")
    assert.not_equals(vim.api.nvim_win_get_tabpage(list_win), vim.api.nvim_get_current_tabpage())
    dirdiff.toggle_separation()

    local expected = group.next_separation(old)
    assert.equals("folder_only", expected)
    assert.is_true(vim.api.nvim_win_is_valid(list_win))
    local buf = vim.api.nvim_win_get_buf(list_win)
    assert.is_true(vim.api.nvim_buf_get_lines(buf, 2, 3, false)[1]:find(expected, 1, true) ~= nil)
    local found = false
    for _, l in ipairs(list_lines(buf)) do
      if l:find("sub", 1, true) and l:find("1 file", 1, true) then
        found = true
      end
    end
    assert.is_true(found, "folder group header for sub is shown")
    assert.is_true(has_line(buf, "~ sub/x.txt"))
    assert.is_false(vim.api.nvim_tabpage_get_number(vim.api.nvim_win_get_tabpage(list_win)) == vim.api.nvim_tabpage_get_number(0))
  end)
end)

describe("dirdiff entries and mappings", function()
  after_each(function()
    vim.cmd("tabfirst")
    pcall(vim.cmd, "tabonly!")
  end)

  it("opens both sides of an Equal entry in diff mode", function()
    local root_a, root_b = make_roots({ { rel = "report.txt", content_a = "same", content_b = "same" } })
    local list_win, list_buf = open_roots(root_a, root_b, { sort = { equal = "show" } })
    press_enter_on_line(list_win, list_buf, "= report.txt")

    local panes = panes_of(list_win)
    assert.equals(2, #panes)
    assert.equals(vim.uv.fs_realpath(root_a .. "/report.txt"), vim.uv.fs_realpath(win_path(panes[1])))
    assert.equals(vim.uv.fs_realpath(root_b .. "/report.txt"), vim.uv.fs_realpath(win_path(panes[2])))
    assert.is_true(vim.wo[panes[1]].diff and vim.wo[panes[2]].diff)
  end)

  it("restores a pre-existing buffer-local gl mapping after the comparison closes", function()
    local root_a, root_b = make_roots({ { rel = "x.txt", content_a = "alpha bravo charlie", content_b = "other side" } })
    vim.cmd("tabfirst")
    vim.cmd("edit " .. vim.fn.fnameescape(root_a .. "/x.txt"))
    vim.cmd("nnoremap <buffer> gl $")
    local normal_win = vim.api.nvim_get_current_win()
    local normal_buf = vim.api.nvim_get_current_buf()

    local list_win, list_buf = open_roots(root_a, root_b)
    press_enter_on_line(list_win, list_buf, "~ x.txt")
    local win_a = panes_of(list_win)[1]
    assert.equals(normal_buf, vim.api.nvim_win_get_buf(win_a))
    assert.equals(win_a, vim.api.nvim_get_current_win())

    -- In the diff pane gl goes to the list (the plugin's mapping wins).
    press("gl")
    assert.equals(list_win, vim.api.nvim_get_current_win())

    press_close(list_win)

    vim.api.nvim_set_current_win(normal_win)
    local map = vim.fn.maparg("gl", "n", false, true)
    assert.equals("$", map.rhs)
    assert.equals(1, map.buffer)
    vim.api.nvim_win_set_cursor(normal_win, { 1, 0 })
    press("0gl")
    assert.equals(18, vim.api.nvim_win_get_cursor(normal_win)[2])
    vim.cmd("bwipeout!")
  end)

  it("lists and opens a file whose name contains a newline", function()
    local base = vim.fn.tempname()
    vim.fn.mkdir(base .. "/a", "p")
    vim.fn.mkdir(base .. "/b", "p")
    local name = "alpha\nbeta.txt"
    vim.fn.writefile({ "payload" }, base .. "/a/" .. name)
    vim.fn.writefile({ "payload" }, base .. "/a/plain.txt")
    local list_win, list_buf = open_roots(base .. "/a", base .. "/b")

    assert.is_true(has_line(list_buf, "+ alpha\\nbeta.txt"))
    press_enter_on_line(list_win, list_buf, "+ alpha\\nbeta.txt")
    local panes = panes_of(list_win)
    assert.equals(1, #panes)
    assert.equals(vim.uv.fs_realpath(base .. "/a/" .. name), vim.uv.fs_realpath(win_path(panes[1])))
    assert.same({ "payload" }, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(panes[1]), 0, -1, false))

    -- Control: an ordinary name still works (and reuses the single pane).
    press_enter_on_line(list_win, list_buf, "+ plain.txt")
    assert.equals(vim.uv.fs_realpath(base .. "/a/plain.txt"), vim.uv.fs_realpath(win_path(panes_of(list_win)[1])))
  end)

  it("shows a newline name and a literal backslash-n name as different lines", function()
    local base = vim.fn.tempname()
    vim.fn.mkdir(base .. "/a", "p")
    vim.fn.mkdir(base .. "/b", "p")
    local lf_name = "report\nnext.txt"
    local bs_name = "report\\nnext.txt"
    vim.fn.writefile({ "newline" }, base .. "/a/" .. lf_name)
    vim.fn.writefile({ "backslash" }, base .. "/a/" .. bs_name)
    local list_win, list_buf = open_roots(base .. "/a", base .. "/b")

    local lf_line, bs_line = "+ report\\nnext.txt", "+ report\\\\nnext.txt"
    assert.is_true(has_line(list_buf, lf_line))
    assert.is_true(has_line(list_buf, bs_line))
    for _, case in ipairs({ { lf_line, lf_name, "newline" }, { bs_line, bs_name, "backslash" } }) do
      press_enter_on_line(list_win, list_buf, case[1])
      local panes = panes_of(list_win)
      assert.equals(1, #panes)
      assert.equals(vim.uv.fs_realpath(base .. "/a/" .. case[2]), vim.uv.fs_realpath(win_path(panes[1])))
      assert.same({ case[3] }, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(panes[1]), 0, -1, false))
    end
  end)

  it("shows a tab name and a two-space name as different lines", function()
    local base = vim.fn.tempname()
    vim.fn.mkdir(base .. "/a", "p")
    vim.fn.mkdir(base .. "/b", "p")
    local tab_name = "item\t.txt"
    local sp_name = "item  .txt"
    vim.fn.writefile({ "T" }, base .. "/a/" .. tab_name)
    vim.fn.writefile({ "S" }, base .. "/a/" .. sp_name)
    vim.fn.writefile({ "K" }, base .. "/a/keep.txt")
    local list_win, list_buf = open_roots(base .. "/a", base .. "/b")

    local tab_line, sp_line = "+ item\\t.txt", "+ item  .txt"
    assert.is_true(has_line(list_buf, tab_line))
    assert.is_true(has_line(list_buf, sp_line))
    -- No control character is left to be drawn as blanks, so the screen shows
    -- the line text as is.
    for _, l in ipairs(list_lines(list_buf)) do
      assert.is_nil(l:find("%c"), "control character in list line " .. l)
    end
    for _, case in ipairs({ { tab_line, tab_name, "T" }, { sp_line, sp_name, "S" } }) do
      press_enter_on_line(list_win, list_buf, case[1])
      local panes = panes_of(list_win)
      assert.equals(1, #panes)
      assert.equals(vim.uv.fs_realpath(base .. "/a/" .. case[2]), vim.uv.fs_realpath(win_path(panes[1])))
      assert.same({ case[3] }, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(panes[1]), 0, -1, false))
    end
  end)

  it("does not list files below an unreadable directory as one-sided, and says so", function()
    local base = vim.fn.tempname()
    for _, side in ipairs({ "a", "b" }) do
      vim.fn.mkdir(base .. "/" .. side .. "/sub", "p")
      vim.fn.writefile({ "same" }, base .. "/" .. side .. "/sub/x.txt")
    end
    vim.fn.system({ "chmod", "000", base .. "/b/sub" })
    local list_win, list_buf = open_roots(base .. "/a", base .. "/b")
    vim.fn.system({ "chmod", "755", base .. "/b/sub" })

    assert.is_false(has_line(list_buf, "+ sub/x.txt"))
    assert.is_true(has_line(list_buf, "Incomplete comparison:"))
    local found = false
    for _, l in ipairs(list_lines(list_buf)) do
      found = found or (l:find("B: cannot read " .. base .. "/b/sub", 1, true) ~= nil)
    end
    assert.is_true(found)
    assert.is_not_nil(list_win)

    -- Control: readable -> no differences and no warning.
    open_roots(base .. "/a", base .. "/b")
    local list_win2 = vim.api.nvim_get_current_win()
    vim.wait(1000, function()
      return not has_line(vim.api.nvim_win_get_buf(list_win2), "Incomplete comparison:")
    end, 10)
    local list_buf2 = vim.api.nvim_win_get_buf(list_win2)
    assert.is_true(has_line(list_buf2, "No differences."))
    assert.is_false(has_line(list_buf2, "Incomplete comparison:"))
    assert.is_not_nil(list_win2)
  end)

  it("keeps a literal $NAME in the cwd when comparing with one argument", function()
    local base = vim.fn.tempname()
    vim.fn.mkdir(base .. "/literal-$UDD_CASE", "p")
    vim.fn.mkdir(base .. "/literal-expanded", "p")
    vim.fn.mkdir(base .. "/b", "p")
    vim.fn.writefile({ "l" }, base .. "/literal-$UDD_CASE/literal.txt")
    vim.fn.writefile({ "e" }, base .. "/literal-expanded/expanded.txt")
    vim.fn.writefile({ "r" }, base .. "/b/right.txt")
    vim.env.UDD_CASE = "expanded"
    local old_cwd = vim.fn.getcwd()
    assert(vim.uv.chdir(base .. "/literal-$UDD_CASE"))
    local ok, err = pcall(function()
      config.setup({})
      dirdiff.open("../b")
      vim.wait(500, function()
        return vim.bo.filetype == "dirdiff"
      end, 10)
      local buf = vim.api.nvim_get_current_buf()
      assert.is_true(has_line(buf, "+ literal.txt"))
      assert.is_false(has_line(buf, "+ expanded.txt"))
      assert.is_true(has_line(buf, "- right.txt"))
    end)
    vim.uv.chdir(old_cwd)
    vim.env.UDD_CASE = nil
    assert(ok, err)
  end)

  it("shows a cwd whose name contains a newline as one A header line", function()
    local base = vim.fn.tempname()
    local left = base .. "/le\nft"
    vim.fn.mkdir(left, "p")
    vim.fn.mkdir(base .. "/right", "p")
    vim.fn.writefile({ "payload" }, left .. "/payload.txt")
    local old_cwd = vim.fn.getcwd()
    assert(vim.uv.chdir(left))
    local ok, err = pcall(function()
      config.setup({})
      dirdiff.open(base .. "/right")
      vim.wait(500, function()
        return vim.bo.filetype == "dirdiff"
      end, 10)
      local list_win, list_buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
      local lines = list_lines(list_buf)
      local shown = vim.uv.fs_realpath(base):gsub("\\", "\\\\")
      assert.equals("A: " .. shown .. "/le\\nft", lines[1])
      assert.equals("B: " .. shown .. "/right", lines[2])
      assert.is_true(has_line(list_buf, "+ payload.txt"))
      press_enter_on_line(list_win, list_buf, "+ payload.txt")
      local panes = panes_of(list_win)
      assert.equals(1, #panes)
      assert.equals(vim.uv.fs_realpath(left .. "/payload.txt"), vim.uv.fs_realpath(win_path(panes[1])))
      assert.same({ "payload" }, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(panes[1]), 0, -1, false))
    end)
    vim.uv.chdir(old_cwd)
    assert(ok, err)
  end)

  it("resolves `..` after a symlink against the link target, like the OS", function()
    if require("dirdiff.path").is_windows() then
      return
    end
    local base = vim.fn.tempname()
    for _, d in ipairs({ "entry", "target/child", "right" }) do
      vim.fn.mkdir(base .. "/fixture/" .. d, "p")
    end
    assert(vim.uv.fs_symlink("../target/child", base .. "/fixture/entry/jump"))
    vim.fn.writefile({ "lexical parent" }, base .. "/fixture/entry/wrong.txt")
    vim.fn.writefile({ "filesystem parent" }, base .. "/fixture/target/actual.txt")
    vim.cmd("runtime plugin/dirdiff.lua")
    local old_cwd = vim.fn.getcwd()
    assert(vim.uv.chdir(base))
    local ok, err = pcall(function()
      local function lines_for(cmd)
        config.setup({})
        vim.cmd(cmd)
        vim.wait(500, function()
          return vim.bo.filetype == "dirdiff"
        end, 10)
        local lines = list_lines(vim.api.nvim_get_current_buf())
        vim.cmd("tabfirst")
        pcall(vim.cmd, "tabonly!")
        return lines
      end
      local via_link = lines_for("DirDiff fixture/entry/jump/.. fixture/right")
      assert.is_true(vim.tbl_contains(via_link, "+ actual.txt"))
      assert.is_false(vim.tbl_contains(via_link, "+ wrong.txt"))
      assert.same(lines_for("DirDiff fixture/target fixture/right"), via_link)
    end)
    vim.uv.chdir(old_cwd)
    assert(ok, err)
  end)

  it("keeps a literal `$` in the parent of a symlink followed by `..`", function()
    if require("dirdiff.path").is_windows() then
      return
    end
    local base = vim.fn.tempname()
    for _, d in ipairs({ "$DDFB_TARGET/child", "expanded", "b" }) do
      vim.fn.mkdir(base .. "/" .. d, "p")
    end
    vim.fn.writefile({ "literal" }, base .. "/$DDFB_TARGET/literal.txt")
    vim.fn.writefile({ "expanded" }, base .. "/expanded/expanded.txt")
    assert(vim.uv.fs_symlink("$DDFB_TARGET/child", base .. "/link"))
    vim.cmd("runtime plugin/dirdiff.lua")
    local old_cwd = vim.fn.getcwd()
    local old_env = vim.env.DDFB_TARGET
    assert(vim.uv.chdir(base))
    local ok, err = pcall(function()
      for _, value in ipairs({ "expanded", vim.NIL }) do
        vim.env.DDFB_TARGET = value
        config.setup({})
        vim.cmd("DirDiff link/../ b")
        vim.wait(500, function()
          return vim.bo.filetype == "dirdiff"
        end, 10)
        local lines = list_lines(vim.api.nvim_get_current_buf())
        vim.cmd("tabfirst")
        pcall(vim.cmd, "tabonly!")
        assert.equals("A: " .. vim.uv.fs_realpath(base) .. "/$DDFB_TARGET", lines[1])
        assert.is_true(vim.tbl_contains(lines, "+ literal.txt"))
        assert.is_false(vim.tbl_contains(lines, "+ expanded.txt"))
      end
    end)
    vim.env.DDFB_TARGET = old_env
    vim.uv.chdir(old_cwd)
    assert(ok, err)
  end)

  it("rejects `..` after a missing directory instead of comparing another path", function()
    if require("dirdiff.path").is_windows() then
      return
    end
    local base = vim.fn.tempname()
    for _, d in ipairs({ "a", "b", "existing" }) do
      vim.fn.mkdir(base .. "/" .. d, "p")
    end
    vim.fn.writefile({ "actual" }, base .. "/a/actual.txt")
    vim.cmd("runtime plugin/dirdiff.lua")
    local old_cwd = vim.fn.getcwd()
    assert(vim.uv.chdir(base))
    local ok, err = pcall(function()
      config.setup({})
      local tabs = #vim.api.nvim_list_tabpages()
      local notified
      local orig_notify = vim.notify
      vim.notify = function(msg, level)
        notified = { msg, level }
      end
      local cmd_ok = pcall(vim.cmd, "DirDiff missing/../a b")
      vim.notify = orig_notify
      assert.is_true(cmd_ok)
      vim.wait(200)
      assert.equals(tabs, #vim.api.nvim_list_tabpages())
      assert.are_not.equal("dirdiff", vim.bo.filetype)
      assert.is_not_nil(notified)
      assert.is_truthy(notified[1]:find("missing/../a", 1, true))
      assert.equals(vim.log.levels.ERROR, notified[2])

      vim.cmd("DirDiff existing/../a b")
      vim.wait(500, function()
        return vim.bo.filetype == "dirdiff"
      end, 10)
      local lines = list_lines(vim.api.nvim_get_current_buf())
      vim.cmd("tabfirst")
      pcall(vim.cmd, "tabonly!")
      assert.is_true(vim.tbl_contains(lines, "+ actual.txt"))
    end)
    vim.uv.chdir(old_cwd)
    assert(ok, err)
  end)

  it("rejects more than two path arguments and accepts a quoted path with a space", function()
    local base = vim.fn.tempname()
    for _, d in ipairs({ "left", "my", "project", "my project" }) do
      vim.fn.mkdir(base .. "/" .. d, "p")
    end
    vim.fn.writefile({ "l" }, base .. "/left/left.txt")
    vim.fn.writefile({ "w" }, base .. "/my/wrong-target.txt")
    vim.fn.writefile({ "t" }, base .. "/project/third.txt")
    vim.fn.writefile({ "i" }, base .. "/my project/intended-target.txt")
    vim.cmd("runtime plugin/dirdiff.lua")
    local old_cwd = vim.fn.getcwd()
    assert(vim.uv.chdir(base))
    local ok, err = pcall(function()
      config.setup({})
      local tabs = #vim.api.nvim_list_tabpages()
      local notified
      local orig_notify = vim.notify
      vim.notify = function(msg, level)
        notified = { msg, level }
      end
      local cmd_ok = pcall(vim.cmd, "DirDiff left my project")
      vim.notify = orig_notify
      assert.is_true(cmd_ok)
      vim.wait(200)
      assert.equals(tabs, #vim.api.nvim_list_tabpages())
      assert.are_not.equal("dirdiff", vim.bo.filetype)
      assert.is_not_nil(notified)
      assert.is_truthy(notified[1]:find("usage", 1, true))
      assert.equals(vim.log.levels.ERROR, notified[2])

      vim.cmd('DirDiff left "my project"')
      vim.wait(500, function()
        return vim.bo.filetype == "dirdiff"
      end, 10)
      local lines = list_lines(vim.api.nvim_get_current_buf())
      vim.cmd("tabfirst")
      pcall(vim.cmd, "tabonly!")
      assert.equals("B: " .. vim.uv.fs_realpath(base) .. "/my project", lines[2])
      assert.is_true(vim.tbl_contains(lines, "- intended-target.txt"))
      assert.is_false(vim.tbl_contains(lines, "- wrong-target.txt"))
    end)
    vim.uv.chdir(old_cwd)
    assert(ok, err)
  end)

  it("opens only the A file and says so when B became a directory", function()
    local root_a, root_b = make_roots({ { rel = "x.txt", content_a = "left", content_b = "right side" } })
    local list_win, list_buf = open_roots(root_a, root_b)
    vim.fn.delete(root_b .. "/x.txt")
    vim.fn.mkdir(root_b .. "/x.txt")
    press_enter_on_line(list_win, list_buf, "~ x.txt")

    local panes = panes_of(list_win)
    assert.equals(1, #panes)
    assert.equals(vim.uv.fs_realpath(root_a .. "/x.txt"), vim.uv.fs_realpath(win_path(panes[1])))
    assert.is_false(vim.wo[panes[1]].diff)
    assert.is_true(vim.fn.execute("messages"):find("other side no longer exists", 1, true) ~= nil)
  end)

  it("gl keeps the user's mapping in an ordinary window that shares a diff pane's file", function()
    local root_a, root_b = make_roots({ { rel = "sample.txt", content_a = "alpha bravo charlie", content_b = "other side" } })
    vim.cmd("tabfirst")
    vim.cmd("edit " .. vim.fn.fnameescape(root_a .. "/sample.txt"))
    vim.cmd("nnoremap <buffer> gl $")
    local normal_win = vim.api.nvim_get_current_win()
    local normal_buf = vim.api.nvim_get_current_buf()
    local normal_tab = vim.api.nvim_get_current_tabpage()

    local list_win, list_buf = open_roots(root_a, root_b)
    press_enter_on_line(list_win, list_buf, "~ sample.txt")
    local win_a = panes_of(list_win)[1]
    assert.equals(normal_buf, vim.api.nvim_win_get_buf(win_a))

    vim.api.nvim_set_current_win(normal_win)
    vim.api.nvim_win_set_cursor(normal_win, { 1, 0 })
    press("0gl")
    assert.equals(normal_win, vim.api.nvim_get_current_win())
    assert.equals(normal_tab, vim.api.nvim_get_current_tabpage())
    assert.equals(18, vim.api.nvim_win_get_cursor(normal_win)[2])

    -- The diff pane's gl still goes to the list, with the comparison kept open.
    vim.api.nvim_set_current_win(win_a)
    press("gl")
    assert.equals(list_win, vim.api.nvim_get_current_win())
    assert.is_true(vim.api.nvim_win_is_valid(win_a))
    assert.is_true(vim.wo[win_a].diff)
    vim.api.nvim_win_set_cursor(normal_win, { 1, 0 })
    vim.api.nvim_set_current_win(normal_win)
    press("0gl")
    assert.equals(normal_win, vim.api.nvim_get_current_win())
    assert.equals(18, vim.api.nvim_win_get_cursor(normal_win)[2])

    press_close(list_win)
    vim.api.nvim_set_current_win(normal_win)
    vim.cmd("bwipeout!")
  end)

  it("gl goes to its own list when two comparisons show the same file", function()
    local base = vim.fn.tempname()
    for _, side in ipairs({ "a", "b", "c" }) do
      vim.fn.mkdir(base .. "/" .. side, "p")
      vim.fn.writefile({ side:rep(vim.fn.char2nr(side) - 96) }, base .. "/" .. side .. "/item.txt")
    end
    local win1, buf1 = open_roots(base .. "/a", base .. "/b")
    press_enter_on_line(win1, buf1, "~ item.txt")
    local tab1 = vim.api.nvim_get_current_tabpage()
    local a1 = panes_of(win1)[1]

    vim.cmd("tabprevious")
    local win2, buf2 = open_roots(base .. "/a", base .. "/c")
    press_enter_on_line(win2, buf2, "~ item.txt")
    local tab2 = vim.api.nvim_get_current_tabpage()
    local a2 = panes_of(win2)[1]
    assert.are_not.equal(tab1, tab2)
    assert.equals(vim.api.nvim_win_get_buf(a1), vim.api.nvim_win_get_buf(a2))

    vim.api.nvim_set_current_win(a1)
    press("gl")
    assert.equals(win1, vim.api.nvim_get_current_win())
    vim.api.nvim_set_current_win(a2)
    press("gl")
    assert.equals(win2, vim.api.nvim_get_current_win())

    -- Closing one comparison keeps gl working for the other.
    press_close(win1)
    vim.api.nvim_set_current_win(a2)
    press("gl")
    assert.equals(win2, vim.api.nvim_get_current_win())
  end)

  describe("when a diff split does not fit", function()
    local saved = {}
    before_each(function()
      saved = { vim.o.columns, vim.o.winminwidth, vim.o.winwidth }
    end)
    after_each(function()
      vim.o.winwidth, vim.o.winminwidth, vim.o.columns = saved[3], saved[2], saved[1]
    end)

    for _, case in ipairs({ { "first", 41 }, { "second", 30 } }) do
      it("keeps equalalways, windows and focus when the " .. case[1] .. " split fails", function()
        vim.o.columns = 80
        vim.o.lines = 40
        local root_a, root_b = make_roots({ { rel = "x.txt", content_a = "left", content_b = "right side" } })
        local list_win, list_buf = open_roots(root_a, root_b)
        vim.o.winwidth = case[2]
        vim.o.winminwidth = case[2]
        vim.o.equalalways = true
        local wins = vim.api.nvim_tabpage_list_wins(0)

        press_enter_on_line(list_win, list_buf, "~ x.txt")

        assert.is_true(vim.o.equalalways)
        assert.same(wins, vim.api.nvim_tabpage_list_wins(0))
        assert.equals(list_win, vim.api.nvim_get_current_win())
        assert.is_true(vim.fn.execute("messages"):find("cannot open the diff", 1, true) ~= nil)

        -- The list keeps working, and with room the pair opens as a diff.
        vim.o.winminwidth = saved[2]
        vim.o.winwidth = saved[3]
        vim.o.columns = 160
        press_enter_on_line(list_win, list_buf, "~ x.txt")
        local panes = panes_of(list_win)
        assert.equals(2, #panes)
        assert.is_true(vim.wo[panes[1]].diff and vim.wo[panes[2]].diff)
      end)
    end
  end)

  it("a sort toggle re-renders the current list at once and other lists when their tab is entered", function()
    local root_a, root_b = make_roots({ { rel = "sub/x.txt", content_a = "left side", content_b = "r" } })
    local win1 = open_roots(root_a, root_b)
    vim.cmd("tabprevious")
    local win2 = open_roots(root_a, root_b)
    local tab1, tab2 = vim.api.nvim_win_get_tabpage(win1), vim.api.nvim_win_get_tabpage(win2)
    assert.are_not.equal(tab1, tab2)
    vim.api.nvim_set_current_win(win2)
    local old = config.options.sort.separation

    dirdiff.toggle_separation()
    local new = require("dirdiff.group").next_separation(old)

    local function sort_line(win)
      return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 2, 3, false)[1]
    end
    assert.is_true(sort_line(win2):find(new, 1, true) ~= nil)

    vim.api.nvim_set_current_tabpage(tab1)
    assert.is_true(sort_line(win1):find(new, 1, true) ~= nil)
    assert.is_true(has_line(vim.api.nvim_win_get_buf(win1), "~ sub/x.txt"))
    assert.equals("dirdiff", vim.bo[vim.api.nvim_win_get_buf(win1)].filetype)
  end)

  it("gd keeps the open entry marked and under the cursor at its new row", function()
    local root_a, root_b = make_roots({ { rel = "x.txt", content_a = "left", content_b = "right side" } })
    vim.fn.writefile({ "A only" }, root_a .. "/extra.txt")
    local list_win, list_buf = open_roots(root_a, root_b)
    press_enter_on_line(list_win, list_buf, "~ x.txt")
    local panes = panes_of(list_win)
    assert.equals(2, #panes)
    local paths = { win_path(panes[1]), win_path(panes[2]) }
    local old_row = modified_lnum(list_buf, "x.txt")

    press("gl")
    assert.equals(list_win, vim.api.nvim_get_current_win())
    vim.api.nvim_win_set_cursor(list_win, { old_row, 0 })
    press("gd")

    local buf = vim.api.nvim_win_get_buf(list_win)
    local row = modified_lnum(buf, "x.txt")
    assert.is_true(row < old_row, "Diff group moved first")
    assert.same(panes, panes_of(list_win))
    assert.same(paths, { win_path(panes[1]), win_path(panes[2]) })
    assert.is_true(vim.wo[panes[1]].diff and vim.wo[panes[2]].diff)
    local current = {}
    local ns = vim.api.nvim_create_namespace("dirdiff")
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      if m[4].hl_group == "DirDiffCurrent" then
        current[#current + 1] = m[2] + 1
      end
    end
    assert.same({ row }, current)
    assert.equals(row, vim.api.nvim_win_get_cursor(list_win)[1])
  end)

  it("keeps the open entry marked while a diff pane is left, and unmarks it when the last one closes", function()
    local root_a, root_b = make_roots({ { rel = "x.txt", content_a = "left", content_b = "right side" } })
    local list_win, list_buf = open_roots(root_a, root_b)
    press_enter_on_line(list_win, list_buf, "~ x.txt")
    local panes = panes_of(list_win)
    assert.equals(2, #panes)
    local tab = vim.api.nvim_win_get_tabpage(list_win)
    local row = modified_lnum(list_buf, "x.txt")
    local ns = vim.api.nvim_create_namespace("dirdiff")
    local function current_rows()
      local rows = {}
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(list_buf, ns, 0, -1, { details = true })) do
        if m[4].hl_group == "DirDiffCurrent" then
          rows[#rows + 1] = m[2] + 1
        end
      end
      return rows
    end
    assert.equals(3, #vim.api.nvim_tabpage_list_wins(tab))
    assert.same({ row }, current_rows())

    vim.api.nvim_set_current_win(panes[1])
    vim.cmd("close")
    assert.same({ list_win, panes[2] }, vim.api.nvim_tabpage_list_wins(tab))
    assert.same({ row }, current_rows())

    vim.api.nvim_set_current_win(panes[2])
    vim.cmd("close")
    assert.same({ list_win }, vim.api.nvim_tabpage_list_wins(tab))
    assert.same({}, current_rows())

    -- A re-render does not mark the closed entry again.
    press("gd")
    local buf = vim.api.nvim_win_get_buf(list_win)
    assert.are_not.equal(list_buf, buf)
    list_buf = buf
    assert.same({}, current_rows())
  end)

  it("a new comparison in the same tab doesn't mark its same-named entry as shown", function()
    local root_a, root_b = make_roots({ { rel = "x.txt", content_a = "left", content_b = "right side" } })
    local root_c, root_d = make_roots({ { rel = "x.txt", content_a = "other", content_b = "other right side" } })
    local list_win, list_buf = open_roots(root_a, root_b)
    press_enter_on_line(list_win, list_buf, "~ x.txt")
    local panes = panes_of(list_win)
    assert.equals(2, #panes)
    local paths = { win_path(panes[1]), win_path(panes[2]) }
    local ns = vim.api.nvim_create_namespace("dirdiff")
    local function current_rows(buf)
      local rows = {}
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
        if m[4].hl_group == "DirDiffCurrent" then
          rows[#rows + 1] = m[2] + 1
        end
      end
      return rows
    end

    press("gl")
    dirdiff.open(root_c, root_d)
    vim.wait(1000, function()
      return vim.api.nvim_win_get_buf(list_win) ~= list_buf
    end, 10)
    local buf = vim.api.nvim_win_get_buf(list_win)
    assert.are_not.equal(list_buf, buf)
    assert.is_true(has_line(buf, "~ x.txt"))
    assert.same(paths, { win_path(panes[1]), win_path(panes[2]) })
    assert.same({}, current_rows(buf))

    press_enter_on_line(list_win, buf, "~ x.txt")
    panes = panes_of(list_win)
    assert.equals(vim.uv.fs_realpath(root_c .. "/x.txt"), vim.uv.fs_realpath(win_path(panes[1])))
    assert.equals(vim.uv.fs_realpath(root_d .. "/x.txt"), vim.uv.fs_realpath(win_path(panes[2])))
    assert.same({ modified_lnum(buf, "x.txt") }, current_rows(buf))
  end)

  it("a switch refused for unsaved changes keeps the current diff, and works after saving", function()
    local root_a, root_b = make_roots({
      { rel = "x.txt", content_a = "left x", content_b = "right side x" },
      { rel = "y.txt", content_a = "left y", content_b = "right side y" },
    })
    local list_win, list_buf = open_roots(root_a, root_b)
    press_enter_on_line(list_win, list_buf, "~ x.txt")
    local panes = panes_of(list_win)
    assert.equals(2, #panes)
    local paths = { win_path(panes[1]), win_path(panes[2]) }
    local saved_hidden = vim.o.hidden
    vim.o.hidden = false
    local ok, err = pcall(function()
      vim.api.nvim_set_current_win(panes[1])
      press("IEDIT <Esc>")
      press("gl")
      assert.equals(list_win, vim.api.nvim_get_current_win())

      vim.cmd("messages clear")
      press_enter_on_line(list_win, list_buf, "~ y.txt")

      local messages = vim.fn.execute("messages")
      assert.is_true(messages:find("dirdiff: save", 1, true) ~= nil)
      assert.is_nil(messages:find("E5108", 1, true))
      assert.same(panes, panes_of(list_win))
      assert.same(paths, { win_path(panes[1]), win_path(panes[2]) })
      assert.is_true(vim.wo[panes[1]].diff and vim.wo[panes[2]].diff)
      assert.equals("EDIT left x", vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(panes[1]), 0, 1, false)[1])
      assert.is_true(vim.bo[vim.api.nvim_win_get_buf(panes[1])].modified)
      for _, w in ipairs(panes) do
        vim.api.nvim_set_current_win(w)
        press("gl")
        assert.equals(list_win, vim.api.nvim_get_current_win())
      end

      vim.api.nvim_win_call(panes[1], function()
        vim.cmd("write")
      end)
      press_enter_on_line(list_win, list_buf, "~ y.txt")
      assert.equals(vim.uv.fs_realpath(root_a .. "/y.txt"), vim.uv.fs_realpath(win_path(panes[1])))
      assert.equals(vim.uv.fs_realpath(root_b .. "/y.txt"), vim.uv.fs_realpath(win_path(panes[2])))
      assert.is_true(vim.wo[panes[1]].diff and vim.wo[panes[2]].diff)
    end)
    vim.o.hidden = saved_hidden
    assert(ok, err)
  end)

  for _, hidden in ipairs({ false, true }) do
    it("a switch to a one-sided entry " .. (hidden and "with" or "without") .. " 'hidden' keeps unsaved diff panes until saved", function()
      local root_a, root_b = make_roots({
        { rel = "shared.txt", content_a = "left shared", content_b = "right side shared" },
      })
      vim.fn.writefile({ "single" }, root_a .. "/single.txt")
      local list_win, list_buf = open_roots(root_a, root_b)
      wait_for_line(list_buf, "+ single.txt")
      press_enter_on_line(list_win, list_buf, "~ shared.txt")
      local panes = panes_of(list_win)
      assert.equals(2, #panes)
      local paths = { win_path(panes[1]), win_path(panes[2]) }
      local saved_hidden = vim.o.hidden
      vim.o.hidden = hidden
      local ok, err = pcall(function()
        vim.api.nvim_set_current_win(panes[1])
        press("IUNSAVED <Esc>")
        local edited = vim.api.nvim_win_get_buf(panes[1])
        press("gl")
        assert.equals(list_win, vim.api.nvim_get_current_win())

        vim.cmd("messages clear")
        press_enter_on_line(list_win, list_buf, "+ single.txt")

        if not hidden then
          local messages = vim.fn.execute("messages")
          assert.is_true(messages:find("dirdiff: save", 1, true) ~= nil)
          assert.is_nil(messages:find("E5108", 1, true))
          assert.same(panes, panes_of(list_win))
          assert.same(paths, { win_path(panes[1]), win_path(panes[2]) })
          assert.is_true(vim.wo[panes[1]].diff and vim.wo[panes[2]].diff)
          assert.equals("UNSAVED left shared", vim.api.nvim_buf_get_lines(edited, 0, 1, false)[1])
          assert.is_true(vim.bo[edited].modified)
          for _, w in ipairs(panes) do
            vim.api.nvim_set_current_win(w)
            press("gl")
            assert.equals(list_win, vim.api.nvim_get_current_win())
          end

          vim.api.nvim_win_call(panes[1], function()
            vim.cmd("write")
          end)
          press_enter_on_line(list_win, list_buf, "+ single.txt")
        end

        local now = panes_of(list_win)
        assert.equals(1, #now)
        assert.equals(vim.uv.fs_realpath(root_a .. "/single.txt"), vim.uv.fs_realpath(win_path(now[1])))
      end)
      vim.o.hidden = saved_hidden
      assert(ok, err)
    end)
  end

  for _, hidden in ipairs({ false, true }) do
    it("opening a vanished entry " .. (hidden and "with" or "without") .. " 'hidden' keeps unsaved diff panes until saved", function()
      local root_a, root_b = make_roots({
        { rel = "shared.txt", content_a = "left shared", content_b = "right side shared" },
      })
      vim.fn.writefile({ "gone" }, root_a .. "/gone.txt")
      local list_win, list_buf = open_roots(root_a, root_b)
      wait_for_line(list_buf, "+ gone.txt")
      press_enter_on_line(list_win, list_buf, "~ shared.txt")
      local panes = panes_of(list_win)
      assert.equals(2, #panes)
      local paths = { win_path(panes[1]), win_path(panes[2]) }
      vim.fn.delete(root_a .. "/gone.txt")
      local saved_hidden = vim.o.hidden
      vim.o.hidden = hidden
      local ok, err = pcall(function()
        vim.api.nvim_set_current_win(panes[1])
        press("IUNSAVED <Esc>")
        local edited = vim.api.nvim_win_get_buf(panes[1])
        press("gl")
        assert.equals(list_win, vim.api.nvim_get_current_win())

        vim.cmd("messages clear")
        press_enter_on_line(list_win, list_buf, "+ gone.txt")
        local messages = vim.fn.execute("messages")
        assert.is_true(messages:find("file no longer exists", 1, true) ~= nil)
        assert.is_nil(messages:find("E5108", 1, true))

        if not hidden then
          assert.is_true(messages:find("save the changed file", 1, true) ~= nil)
          assert.same(panes, panes_of(list_win))
          assert.same(paths, { win_path(panes[1]), win_path(panes[2]) })
          assert.is_true(vim.wo[panes[1]].diff and vim.wo[panes[2]].diff)
          assert.equals("UNSAVED left shared", vim.api.nvim_buf_get_lines(edited, 0, 1, false)[1])
          assert.is_true(vim.bo[edited].modified)
          for _, w in ipairs(panes) do
            vim.api.nvim_set_current_win(w)
            press("gl")
            assert.equals(list_win, vim.api.nvim_get_current_win())
          end

          vim.api.nvim_win_call(panes[1], function()
            vim.cmd("write")
          end)
          press_enter_on_line(list_win, list_buf, "+ gone.txt")
        end

        assert.equals(0, #panes_of(list_win))
      end)
      vim.o.hidden = saved_hidden
      assert(ok, err)
    end)
  end

  for _, hidden in ipairs({ false, true }) do
    it("q " .. (hidden and "with" or "without") .. " 'hidden' keeps unsaved diff panes until saved", function()
      local root_a, root_b = make_roots({
        { rel = "x.txt", content_a = "left x", content_b = "right side x" },
      })
      local list_win, list_buf = open_roots(root_a, root_b)
      press_enter_on_line(list_win, list_buf, "~ x.txt")
      local tabpage = vim.api.nvim_win_get_tabpage(list_win)
      local panes = panes_of(list_win)
      assert.equals(2, #panes)
      local paths = { win_path(panes[1]), win_path(panes[2]) }
      local saved_hidden = vim.o.hidden
      vim.o.hidden = hidden
      local ok, err = pcall(function()
        vim.api.nvim_set_current_win(panes[1])
        press("IEDIT <Esc>")
        local edited = vim.api.nvim_win_get_buf(panes[1])
        press("gl")
        assert.equals(list_win, vim.api.nvim_get_current_win())

        vim.cmd("messages clear")
        press_close(list_win)

        if not hidden then
          local messages = vim.fn.execute("messages")
          assert.is_true(messages:find("dirdiff: save the changed file", 1, true) ~= nil)
          assert.is_nil(messages:find("E5108", 1, true))
          assert.is_true(vim.api.nvim_tabpage_is_valid(tabpage))
          assert.equals(list_buf, vim.api.nvim_win_get_buf(list_win))
          assert.same(panes, panes_of(list_win))
          assert.same(paths, { win_path(panes[1]), win_path(panes[2]) })
          assert.is_true(vim.wo[panes[1]].diff and vim.wo[panes[2]].diff)
          assert.equals("EDIT left x", vim.api.nvim_buf_get_lines(edited, 0, 1, false)[1])
          assert.is_true(vim.bo[edited].modified)

          vim.api.nvim_win_call(panes[1], function()
            vim.cmd("write")
          end)
          press_close(list_win)
        end

        assert.is_false(vim.api.nvim_tabpage_is_valid(tabpage))
        assert.is_false(vim.api.nvim_buf_is_valid(list_buf))
        for _, w in ipairs(panes) do
          assert.is_false(vim.api.nvim_win_is_valid(w))
        end
      end)
      vim.o.hidden = saved_hidden
      assert(ok, err)
    end)
  end

  for _, hidden in ipairs({ false, true }) do
    it(":bdelete of the list " .. (hidden and "with" or "without") .. " 'hidden' closes diff panes only if unsaved changes stay shown or hideable", function()
      local root_a, root_b = make_roots({
        { rel = "x.txt", content_a = "left x", content_b = "right side x" },
      })
      local list_win, list_buf = open_roots(root_a, root_b)
      press_enter_on_line(list_win, list_buf, "~ x.txt")
      local tabpage = vim.api.nvim_win_get_tabpage(list_win)
      local panes = panes_of(list_win)
      assert.equals(2, #panes)
      local saved_hidden = vim.o.hidden
      vim.o.hidden = hidden
      local ok, err = pcall(function()
        vim.api.nvim_set_current_win(panes[1])
        press("IEDIT <Esc>")
        local edited = vim.api.nvim_win_get_buf(panes[1])
        vim.api.nvim_set_current_win(list_win)
        vim.cmd("messages clear")
        vim.cmd("bdelete")

        assert.is_false(vim.api.nvim_buf_is_valid(list_buf))
        assert.is_nil(vim.fn.execute("messages"):find("E5108", 1, true))
        if hidden then
          assert.is_false(vim.api.nvim_tabpage_is_valid(tabpage))
          for _, w in ipairs(panes) do
            assert.is_false(vim.api.nvim_win_is_valid(w))
          end
        else
          assert.is_true(vim.fn.execute("messages"):find("dirdiff: kept the diff panes open", 1, true) ~= nil)
          assert.is_true(vim.api.nvim_tabpage_is_valid(tabpage))
          for _, w in ipairs(panes) do
            assert.is_true(vim.api.nvim_win_is_valid(w))
          end
          assert.same({ panes[1] }, vim.fn.win_findbuf(edited))
          assert.is_true(vim.bo[edited].modified)
          vim.api.nvim_win_call(panes[1], function()
            vim.cmd("write")
          end)
          -- The goto-list mapping went away with the list.
          for _, w in ipairs(panes) do
            vim.api.nvim_win_call(w, function()
              assert.is_not.equals(1, vim.fn.maparg("gl", "n", false, true).buffer)
            end)
          end
        end
      end)
      vim.o.hidden = saved_hidden
      assert(ok, err)
    end)
  end

  -- Opens x.txt's diff next to a y.txt entry, and a notes.txt outside both roots.
  local function open_x_with_notes()
    local root_a, root_b = make_roots({
      { rel = "x.txt", content_a = "left x", content_b = "right side x" },
      { rel = "y.txt", content_a = "left y", content_b = "right side y" },
    })
    local notes = vim.fn.fnamemodify(root_a, ":h") .. "/notes.txt"
    vim.fn.writefile({ "notes" }, notes)
    local list_win, list_buf = open_roots(root_a, root_b)
    press_enter_on_line(list_win, list_buf, "~ x.txt")
    local panes = panes_of(list_win)
    assert.equals(2, #panes)
    return list_win, list_buf, panes, notes, root_a, root_b
  end

  for _, cmd in ipairs({ "edit", "vsplit" }) do
    it("q keeps the window of a file opened with :diffoff and :" .. cmd .. " from a diff pane", function()
      local list_win, list_buf, panes, notes = open_x_with_notes()
      local tabpage = vim.api.nvim_win_get_tabpage(list_win)
      vim.api.nvim_set_current_win(panes[1])
      vim.cmd("diffoff")
      vim.cmd(cmd .. " " .. vim.fn.fnameescape(notes))
      local notes_win = vim.api.nvim_get_current_win()
      assert.is_false(vim.wo[notes_win].diff)

      press_close(list_win)

      assert.is_false(vim.api.nvim_buf_is_valid(list_buf))
      assert.same({ notes_win }, vim.api.nvim_tabpage_list_wins(tabpage))
      assert.equals(vim.uv.fs_realpath(notes), vim.uv.fs_realpath(win_path(notes_win)))
    end)
  end

  it("q still closes a pane whose diff was only turned off", function()
    local list_win, _, panes = open_x_with_notes()
    local tabpage = vim.api.nvim_win_get_tabpage(list_win)
    vim.api.nvim_win_call(panes[1], function()
      vim.cmd("diffoff")
    end)
    press_close(list_win)
    assert.is_false(vim.api.nvim_tabpage_is_valid(tabpage))
  end)

  it("opening another entry leaves a window taken out of the comparison alone", function()
    local list_win, list_buf, panes, notes, root_a, root_b = open_x_with_notes()
    vim.api.nvim_set_current_win(panes[1])
    vim.cmd("diffoff")
    vim.cmd("edit " .. vim.fn.fnameescape(notes))

    press_enter_on_line(list_win, list_buf, "~ y.txt")

    assert.equals(vim.uv.fs_realpath(notes), vim.uv.fs_realpath(win_path(panes[1])))
    local now = vim.tbl_filter(function(w)
      return w ~= panes[1]
    end, panes_of(list_win))
    assert.equals(2, #now)
    assert.equals(vim.uv.fs_realpath(root_a .. "/y.txt"), vim.uv.fs_realpath(win_path(now[1])))
    assert.equals(vim.uv.fs_realpath(root_b .. "/y.txt"), vim.uv.fs_realpath(win_path(now[2])))
    assert.is_true(vim.wo[now[1]].diff and vim.wo[now[2]].diff)
  end)

  for i, side in ipairs({ "A", "B" }) do
    it("a switch refused by 'winfixbuf' in " .. side .. " says so, and works once it is off", function()
      local list_win, list_buf, panes, _, root_a, root_b = open_x_with_notes()
      local paths = { win_path(panes[1]), win_path(panes[2]) }
      vim.api.nvim_win_call(panes[i], function()
        vim.cmd("setlocal winfixbuf")
      end)

      vim.cmd("messages clear")
      press_enter_on_line(list_win, list_buf, "~ y.txt")

      local messages = vim.fn.execute("messages")
      assert.is_true(messages:find("fixed to its buffer", 1, true) ~= nil)
      assert.is_nil(messages:find("save", 1, true))
      assert.equals(1, #vim.split(vim.trim(messages), "\n"))
      assert.same(panes, panes_of(list_win))
      assert.same(paths, { win_path(panes[1]), win_path(panes[2]) })
      assert.is_true(vim.wo[panes[1]].diff and vim.wo[panes[2]].diff)

      vim.api.nvim_win_call(panes[i], function()
        vim.cmd("setlocal nowinfixbuf")
      end)
      press_enter_on_line(list_win, list_buf, "~ y.txt")
      assert.same(panes, panes_of(list_win))
      assert.equals(vim.uv.fs_realpath(root_a .. "/y.txt"), vim.uv.fs_realpath(win_path(panes[1])))
      assert.equals(vim.uv.fs_realpath(root_b .. "/y.txt"), vim.uv.fs_realpath(win_path(panes[2])))
      assert.is_true(vim.wo[panes[1]].diff and vim.wo[panes[2]].diff)
    end)
  end
end)

describe("dirdiff .gitignore with a UTF-8 BOM", function()
  after_each(function()
    vim.cmd("tabfirst")
    pcall(vim.cmd, "tabonly!")
  end)

  for _, bom in ipairs({ "\239\187\191", "" }) do
    it("applies every rule " .. (bom == "" and "without" or "with") .. " a BOM", function()
      local base = vim.fn.tempname()
      vim.fn.mkdir(base .. "/a", "p")
      vim.fn.mkdir(base .. "/b", "p")
      for _, f in ipairs({ "first.txt", "second.txt", "visible.txt" }) do
        vim.fn.writefile({ "payload" }, base .. "/a/" .. f)
      end
      local fd = assert(io.open(base .. "/a/.gitignore", "wb"))
      fd:write(bom .. "first.txt\nsecond.txt\n")
      fd:close()

      local _, list_buf = open_roots(base .. "/a", base .. "/b")
      wait_for_line(list_buf, "+ visible.txt")
      local lines = list_lines(list_buf)
      local start = assert(vim.iter(ipairs(lines)):find(function(_, l)
        return vim.startswith(l, "A only")
      end))
      assert.same({ "+ .gitignore", "+ visible.txt" }, vim.list_slice(lines, start + 1))

      -- The excluded set matches git's own verdict on the same fixture.
      if vim.fn.executable("git") == 1 then
        vim.fn.system({ "git", "-C", base .. "/a", "init", "-q" })
        local out = vim.fn.systemlist({
          "git", "-C", base .. "/a", "check-ignore", "--",
          "first.txt", "second.txt", "visible.txt", ".gitignore",
        })
        assert.same({ "first.txt", "second.txt" }, out)
      end
    end)
  end
end)

describe("dirdiff refresh of a large list", function()
  local N = 20000
  local scan = require("dirdiff.scan")
  local orig_scan = scan.scan

  after_each(function()
    scan.scan = orig_scan
    vim.cmd("tabfirst")
    pcall(vim.cmd, "tabonly!")
  end)

  -- A with N one-sided files (the first named aaa-0), B empty; returns the
  -- roots and the opened list window.
  local function open_large()
    local base = vim.fn.tempname()
    vim.fn.mkdir(base .. "/a", "p")
    vim.fn.mkdir(base .. "/b", "p")
    assert(vim.uv.fs_close(assert(vim.uv.fs_open(base .. "/a/aaa-0", "w", 420))))
    for i = 1, N - 1 do
      assert(vim.uv.fs_close(assert(vim.uv.fs_open(string.format("%s/a/f%06d", base, i), "w", 420))))
    end
    config.setup({})
    dirdiff.open(base .. "/a", base .. "/b")
    vim.wait(10000, function()
      return vim.bo.filetype == "dirdiff"
    end, 10)
    return base .. "/a", base .. "/b", vim.api.nvim_get_current_win()
  end

  -- Calls fn once both scans of the next comparison have reported, from a
  -- callback scheduled after the comparison's own scan handling.
  local function after_scans(fn)
    local left = 2
    scan.scan = function(root, opts, on_done)
      return orig_scan(root, opts, function(...)
        on_done(...)
        left = left - 1
        if left == 0 then
          vim.schedule(fn)
        end
      end)
    end
  end

  local function dirdiff_bufs()
    return vim.tbl_filter(function(b)
      return vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "dirdiff"
    end, vim.api.nvim_list_bufs())
  end

  it("runs scheduled callbacks before the refreshed list is shown, then shows every entry", function()
    local root_a, _, list_win = open_large()
    local old_buf = vim.api.nvim_win_get_buf(list_win)
    assert.is_true(has_line(old_buf, "+ aaa-0"))
    vim.uv.fs_rename(root_a .. "/aaa-0", root_a .. "/aaa-1")

    local ran_before_shown
    after_scans(function()
      ran_before_shown = vim.api.nvim_win_get_buf(list_win) == old_buf
    end)
    vim.api.nvim_set_current_win(list_win)
    press("R")
    vim.wait(10000, function()
      return vim.api.nvim_win_get_buf(list_win) ~= old_buf
    end, 10)

    assert.is_true(ran_before_shown, "a callback scheduled after the scans ran before the list was replaced")
    local lines = list_lines(vim.api.nvim_win_get_buf(list_win))
    local header = assert(vim.iter(ipairs(lines)):find(function(_, l)
      return vim.startswith(l, "A only")
    end))
    assert.equals("A only (" .. N .. " files) \u{25bc}", lines[header])
    assert.equals("+ aaa-1", lines[header + 1])
    assert.equals(N, #lines - header)
    for i = header + 2, #lines do
      assert(lines[i - 1] < lines[i], "entries stay sorted at line " .. i)
    end
    assert.equals(1, #dirdiff_bufs())
  end)

  it("closing the list while the refreshed list is being built does not reopen it", function()
    local _, _, list_win = open_large()
    local list_buf = vim.api.nvim_win_get_buf(list_win)
    local ntabs = #vim.api.nvim_list_tabpages()

    local closed_before_shown
    after_scans(function()
      closed_before_shown = vim.api.nvim_win_get_buf(list_win) == list_buf
      vim.api.nvim_buf_delete(list_buf, { force = true })
    end)
    vim.api.nvim_set_current_win(list_win)
    press("R")
    vim.wait(10000, function()
      return closed_before_shown ~= nil and #dirdiff_bufs() == 0
    end, 10)
    -- A later refresh is not locked out by the dropped one.
    vim.wait(200)

    assert.is_true(closed_before_shown)
    assert.equals(0, #dirdiff_bufs(), "the list built for the closed refresh is dropped")
    assert.equals(ntabs - 1, #vim.api.nvim_list_tabpages())
    local _, _, win2 = open_large()
    assert.equals("dirdiff", vim.bo[vim.api.nvim_win_get_buf(win2)].filetype)
  end)

  it("a sort toggle while the refreshed list is being built shows the new entries in the new sort", function()
    local root_a, _, list_win = open_large()
    local old_buf = vim.api.nvim_win_get_buf(list_win)
    vim.uv.fs_rename(root_a .. "/aaa-0", root_a .. "/aaa-1")

    local toggled_before_shown
    after_scans(function()
      toggled_before_shown = vim.api.nvim_win_get_buf(list_win) == old_buf
      dirdiff.toggle_diff_first()
    end)
    vim.api.nvim_set_current_win(list_win)
    press("R")
    vim.wait(10000, function()
      return toggled_before_shown ~= nil and vim.api.nvim_win_get_buf(list_win) ~= old_buf
    end, 10)
    -- Let a superseded build finish (it must not replace the toggled list).
    vim.wait(2000, function()
      return #dirdiff_bufs() == 1
    end, 10)
    vim.wait(200)

    assert.is_true(toggled_before_shown)
    local buf = vim.api.nvim_win_get_buf(list_win)
    assert.equals(1, #dirdiff_bufs())
    assert.equals("Sort: diff_only | Equal: skip | Diff-first: true", list_lines(buf)[3])
    assert.is_true(has_line(buf, "+ aaa-1"))
    assert.is_false(has_line(buf, "+ aaa-0"))

    -- The comparison lock is released: another refresh goes through.
    vim.uv.fs_rename(root_a .. "/aaa-1", root_a .. "/aaa-2")
    press("R")
    vim.wait(10000, function()
      return has_line(vim.api.nvim_win_get_buf(list_win), "+ aaa-2")
    end, 10)
    assert.is_true(has_line(vim.api.nvim_win_get_buf(list_win), "+ aaa-2"))
  end)
end)

describe("dirdiff sort toggle with a large list in another tab", function()
  local N = 5000

  after_each(function()
    vim.cmd("tabfirst")
    pcall(vim.cmd, "tabonly!")
  end)

  -- N folders d00000.. with a.txt only in A and b.txt only in B.
  local function make_large()
    local base = vim.fn.tempname()
    for _, side in ipairs({ "a", "b" }) do
      for i = 0, N - 1 do
        local dir = string.format("%s/%s/d%05d", base, side, i)
        assert(vim.uv.fs_mkdir(dir, 493) or vim.fn.mkdir(dir, "p") == 1)
        assert(vim.uv.fs_close(assert(vim.uv.fs_open(dir .. "/" .. side .. ".txt", "w", 420))))
      end
    end
    return base .. "/a", base .. "/b"
  end

  it("entering the large list's tab shows the new grouping and then handles the next input", function()
    local root_a, root_b = make_large()
    config.setup({})
    dirdiff.open(root_a, root_b)
    vim.wait(20000, function()
      return vim.bo.filetype == "dirdiff"
    end, 10)
    local big_win, big_buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
    assert.equals("A only (" .. N .. " files) \u{25bc}", list_lines(big_buf)[5])
    vim.cmd("tabfirst")
    local small_a, small_b = make_roots({ { rel = "x.txt", content_a = "left", content_b = "right side" } })
    local small_win = open_roots(small_a, small_b)
    local big_tab = vim.api.nvim_win_get_tabpage(big_win)
    assert.are_not.equal(big_tab, vim.api.nvim_win_get_tabpage(small_win))

    vim.api.nvim_set_current_win(small_win)
    press("gs")
    assert.equals("folder_only", config.options.sort.separation)

    vim.g.dirdiff_probe = nil
    press(vim.api.nvim_tabpage_get_number(big_tab) .. "gt:let g:dirdiff_probe = 1<CR>")

    assert.equals(1, vim.g.dirdiff_probe, "the input after the tab switch ran")
    assert.equals(big_tab, vim.api.nvim_get_current_tabpage())
    local buf = vim.api.nvim_win_get_buf(big_win)
    local lines = list_lines(buf)
    assert.equals("Sort: folder_only | Equal: skip | Diff-first: false", lines[3])
    assert.equals("d00000/ (2 files) \u{25bc}", lines[5])
    assert.equals("+ d00000/a.txt", lines[6])
    assert.equals("- d00000/b.txt", lines[7])
    local last = string.format("d%05d", N - 1)
    assert.same({ last .. "/ (2 files) \u{25bc}", "+ " .. last .. "/a.txt", "- " .. last .. "/b.txt" }, {
      lines[#lines - 2],
      lines[#lines - 1],
      lines[#lines],
    })
    assert.equals(4 + 4 * N - 1, #lines)
    -- Every folder group is its own fold, open.
    vim.api.nvim_win_call(big_win, function()
      assert.equals(1, vim.fn.foldlevel(#lines - 2))
      assert.equals(-1, vim.fn.foldclosed(#lines - 2))
      vim.cmd(tostring(#lines - 2) .. "foldclose")
      assert.equals(#lines - 2, vim.fn.foldclosed(#lines))
      assert.equals(-1, vim.fn.foldclosed(#lines - 3))
    end)
  end)
end)

describe("dirdiff list drawing", function()
  after_each(function()
    vim.cmd("tabfirst")
    pcall(vim.cmd, "tabonly!")
  end)

  local function lnum_of(buf, text)
    for i, l in ipairs(list_lines(buf)) do
      if l == text then
        return i
      end
    end
    error("no list line " .. text)
  end

  it("highlights entry and header lines and shows a closed group with its header text and a right arrow", function()
    local root_a, root_b = make_roots({ { rel = "x.txt", content_a = "left", content_b = "right side" } })
    vim.fn.writefile({ "same" }, root_a .. "/same.txt")
    vim.fn.writefile({ "same" }, root_b .. "/same.txt")
    vim.uv.fs_utime(root_b .. "/same.txt", 1000, 1000)
    vim.uv.fs_utime(root_a .. "/same.txt", 1000, 1000)
    local list_win, list_buf = open_roots(root_a, root_b, { sort = { equal = "hidden" } })

    local header = lnum_of(list_buf, "Equal (1 file) \u{25bc}")
    vim.api.nvim_win_call(list_win, function()
      assert.equals(header, vim.fn.foldclosed(header))
      assert.equals("Equal (1 file) \u{25b6}", vim.fn.foldtextresult(header))
    end)

    vim.cmd("redraw!")
    local function attr(lnum)
      local pos = vim.fn.screenpos(list_win, lnum, 1)
      assert.is_true(pos.row > 0, "line " .. lnum .. " is on screen")
      return vim.fn.screenattr(pos.row, pos.col)
    end
    local plain = attr(1)
    local entry = attr(lnum_of(list_buf, "~ x.txt"))
    local diff_header = attr(lnum_of(list_buf, "Diff (1 file) \u{25bc}"))
    assert.are_not.equal(plain, entry)
    assert.are_not.equal(plain, diff_header)
    assert.are_not.equal(entry, diff_header)
  end)
end)
