local scan = require("dirdiff.scan")

local function tmproot()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  return dir
end

local function write_file(p, content)
  vim.fn.mkdir(vim.fn.fnamemodify(p, ":h"), "p")
  local fd = assert(io.open(p, "w"))
  fd:write(content or "")
  fd:close()
end

local function run_scan(root, opts)
  local result
  scan.scan(root, opts or {}, function(snap)
    result = snap
  end)
  vim.wait(2000, function()
    return result ~= nil
  end, 20)
  return result
end

describe("dirdiff.scan", function()
  it("records files recursively with relative keys and metadata", function()
    local root = tmproot()
    write_file(root .. "/top.txt", "hello")
    write_file(root .. "/sub/nested.txt", "hi")

    local snap = run_scan(root)
    assert.is_not_nil(snap)

    assert.is_not_nil(snap["top.txt"])
    assert.is_not_nil(snap["sub/nested.txt"])
    assert.equals("sub/nested.txt", snap["sub/nested.txt"].rel)
    assert.equals(5, snap["top.txt"].size)
    assert.is_number(snap["top.txt"].mtime)
    assert.equals(root .. "/top.txt", snap["top.txt"].abs)
  end)

  it("honors exclude glob patterns", function()
    local root = tmproot()
    write_file(root .. "/keep.txt", "x")
    write_file(root .. "/.git/config", "x")
    write_file(root .. "/build.tmp", "x")

    local snap = run_scan(root, { exclude = { ".git", "*.tmp" } })

    assert.is_not_nil(snap["keep.txt"])
    assert.is_nil(snap[".git/config"])
    assert.is_nil(snap["build.tmp"])
  end)

  it("treats [...] in exclude globs as a character class", function()
    local root = tmproot()
    for _, name in ipairs({ "report1.tmp", "report2.tmp", "reportX.tmp", "report[0-9].tmp", "keep.txt" }) do
      write_file(root .. "/" .. name, "x")
    end

    local snap = run_scan(root, { exclude = { "report[0-9].tmp" } })

    assert.is_nil(snap["report1.tmp"])
    assert.is_nil(snap["report2.tmp"])
    assert.is_not_nil(snap["report[0-9].tmp"])
    assert.is_not_nil(snap["reportX.tmp"])
    assert.is_not_nil(snap["keep.txt"])
  end)

  it("supports negated classes and keeps an unclosed [ literal in exclude globs", function()
    local root = tmproot()
    for _, name in ipairs({ "a1", "ab", "c1", "cb", "x[y", "xy" }) do
      write_file(root .. "/" .. name, "x")
    end

    local snap = run_scan(root, { exclude = { "a[!0-9]", "c[^a-z]", "x[y" } })

    assert.is_not_nil(snap["a1"])
    assert.is_nil(snap["ab"])
    assert.is_nil(snap["c1"])
    assert.is_not_nil(snap["cb"])
    assert.is_nil(snap["x[y"])
    assert.is_not_nil(snap["xy"])
  end)

  it("treats a backslash in exclude globs as escaping the next character", function()
    local root = tmproot()
    local names = { "literal*.txt", "literal-one.txt", "keep.txt", "q?", "qa", "[a]", "a", "b\\c", "end\\" }
    local cases = {
      { [[literal\*.txt]], { "literal*.txt" } },
      { "literal*.txt", { "literal*.txt", "literal-one.txt" } },
      { "literal[*].txt", { "literal*.txt" } },
      { [[q\?]], { "q?" } },
      { "\\[a]", { "[a]" } },
      { [[b\\c]], { "b\\c" } },
      { [[\k\eep.txt]], { "keep.txt" } },
      -- A trailing backslash has nothing to escape and stays literal.
      { "end\\", { "end\\" } },
    }
    for _, name in ipairs(names) do
      write_file(root .. "/" .. name, "x")
    end

    for _, case in ipairs(cases) do
      local snap = run_scan(root, { exclude = { case[1] } })
      local excluded = {}
      for _, name in ipairs(names) do
        if not snap[name] then
          excluded[#excluded + 1] = name
        end
      end
      assert.are.same(case[2], excluded, case[1])
    end
  end)

  it("keeps ? and the default excludes working", function()
    local root = tmproot()
    for _, name in ipairs({ "report1.tmp", "report12.tmp", "node_modules/m.js", ".DS_Store", "a.b+c" }) do
      write_file(root .. "/" .. name, "x")
    end

    local snap = run_scan(root, { exclude = { ".git", "node_modules", ".DS_Store", "report?.tmp", "a.b+c" } })

    assert.is_nil(snap["report1.tmp"])
    assert.is_not_nil(snap["report12.tmp"])
    assert.is_nil(snap["node_modules/m.js"])
    assert.is_nil(snap[".DS_Store"])
    assert.is_nil(snap["a.b+c"])
  end)

  it("applies ignore files recursively, keeping the ignore file itself", function()
    local root = tmproot()
    write_file(root .. "/.gitignore", "*.log\nbuild/\n")
    write_file(root .. "/keep.txt", "x")
    write_file(root .. "/app.log", "x")
    write_file(root .. "/build/out.o", "x")
    -- Nested ignore file applies to its own subtree only.
    write_file(root .. "/sub/.gitignore", "secret.txt\n")
    write_file(root .. "/sub/secret.txt", "x")
    write_file(root .. "/sub/nested.log", "x")
    write_file(root .. "/sub/ok.txt", "x")

    local snap = run_scan(root, { ignore_files = { ".gitignore" } })

    assert.is_not_nil(snap["keep.txt"])
    assert.is_not_nil(snap["sub/ok.txt"])
    -- Ignore files themselves are recorded (not in exclude).
    assert.is_not_nil(snap[".gitignore"])
    assert.is_not_nil(snap["sub/.gitignore"])

    assert.is_nil(snap["app.log"])
    assert.is_nil(snap["build/out.o"])
    -- Root rule reaches subfolders; nested rule is scoped to sub/.
    assert.is_nil(snap["sub/nested.log"])
    assert.is_nil(snap["sub/secret.txt"])
  end)

  it("returns an empty snapshot for an empty directory", function()
    local root = tmproot()
    local snap = run_scan(root)
    assert.same({}, snap)
  end)

  it("records the sub-second part of mtime", function()
    local root = tmproot()
    write_file(root .. "/x.txt", "aaa\n")
    assert(vim.uv.fs_utime(root .. "/x.txt", 1700000000.1, 1700000000.9))
    local snap = run_scan(root)
    assert.equals(1700000000, snap["x.txt"].mtime)
    assert.is_true(snap["x.txt"].mtime_nsec > 800000000)
  end)

  it("keeps a file re-included after a trailing ** rule", function()
    local root = tmproot()
    write_file(root .. "/.gitignore", "cache/**\n!cache/keep.txt\n")
    write_file(root .. "/cache/keep.txt", "k")
    write_file(root .. "/cache/drop.txt", "d")
    local snap = run_scan(root, { ignore_files = { ".gitignore" } })
    assert.is_not_nil(snap["cache/keep.txt"])
    assert.is_nil(snap["cache/drop.txt"])
  end)

  it("treats an escaped * in .gitignore as a literal", function()
    local root = tmproot()
    write_file(root .. "/.gitignore", "literal\\*.txt\n")
    write_file(root .. "/literal*.txt", "x")
    write_file(root .. "/literal-other.txt", "x")
    local snap = run_scan(root, { ignore_files = { ".gitignore" } })
    assert.is_nil(snap["literal*.txt"])
    assert.is_not_nil(snap["literal-other.txt"])
  end)

  it("still applies an unescaped * wildcard", function()
    local root = tmproot()
    write_file(root .. "/.gitignore", "literal*.txt\n")
    write_file(root .. "/literal*.txt", "x")
    write_file(root .. "/literal-other.txt", "x")
    local snap = run_scan(root, { ignore_files = { ".gitignore" } })
    assert.is_nil(snap["literal*.txt"])
    assert.is_nil(snap["literal-other.txt"])
  end)

  it("excludes only the name with a trailing space for an escaped-space rule", function()
    local root = tmproot()
    write_file(root .. "/.gitignore", "name.txt\\ \n")
    write_file(root .. "/name.txt", "plain")
    write_file(root .. "/name.txt ", "spaced")
    local snap = run_scan(root, { ignore_files = { ".gitignore" } })
    assert.is_not_nil(snap["name.txt"])
    assert.is_nil(snap["name.txt "])
  end)

  it("excludes only the plain name when the trailing space is unescaped", function()
    local root = tmproot()
    write_file(root .. "/.gitignore", "name.txt \n")
    write_file(root .. "/name.txt", "plain")
    write_file(root .. "/name.txt ", "spaced")
    local snap = run_scan(root, { ignore_files = { ".gitignore" } })
    assert.is_nil(snap["name.txt"])
    assert.is_not_nil(snap["name.txt "])
  end)

  it("supports POSIX character classes in .gitignore", function()
    for _, rule in ipairs({ "[[:digit:]].log", "[[:digit:]x_].log" }) do
      local root = tmproot()
      write_file(root .. "/.gitignore", rule .. "\n")
      write_file(root .. "/1.log", "x")
      write_file(root .. "/y.log", "x")
      local snap = run_scan(root, { ignore_files = { ".gitignore" } })
      assert.is_nil(snap["1.log"], rule)
      assert.is_not_nil(snap["y.log"], rule)
    end
  end)

  it("treats an escaped - in a .gitignore class as a literal, not a range", function()
    for rule, want in pairs({ ["[a\\-c].log"] = "-.log", ["[a-c].log"] = "b.log" }) do
      local root = tmproot()
      write_file(root .. "/.gitignore", rule .. "\n")
      write_file(root .. "/-.log", "payload\n")
      write_file(root .. "/b.log", "payload\n")
      local snap = run_scan(root, { ignore_files = { ".gitignore" } })
      local keep = want == "-.log" and "b.log" or "-.log"
      assert.is_nil(snap[want], rule)
      assert.is_not_nil(snap[keep], rule)
    end
  end)

  it("ignores a .gitignore rule with an unterminated class, but not its escaped form", function()
    for rule, hidden in pairs({ ["build[1.txt"] = false, ["build\\[1.txt"] = true }) do
      local root = tmproot()
      write_file(root .. "/.gitignore", rule .. "\n")
      write_file(root .. "/build[1.txt", "x")
      write_file(root .. "/keep.txt", "x")
      local snap = run_scan(root, { ignore_files = { ".gitignore" } })
      assert.are.equal(hidden, snap["build[1.txt"] == nil, rule)
      assert.is_not_nil(snap["keep.txt"], rule)
    end
  end)

  it("ignores a .gitignore rule with an unknown POSIX class, but not a known one", function()
    for rule, hidden in pairs({ ["x[[:bogus:]].txt"] = false, ["x[[:alpha:]]].txt"] = true }) do
      local root = tmproot()
      write_file(root .. "/.gitignore", rule .. "\n")
      write_file(root .. "/xb].txt", "x")
      write_file(root .. "/keep.txt", "x")
      local snap = run_scan(root, { ignore_files = { ".gitignore" } })
      assert.are.equal(hidden, snap["xb].txt"] == nil, rule)
      assert.is_not_nil(snap["keep.txt"], rule)
    end
  end)

  it("ignores a .gitignore rule ending in a dangling backslash, but not an escaped one", function()
    for rule, hidden in pairs({ ["report\\"] = false, ["report\\\\"] = true }) do
      local root = tmproot()
      write_file(root .. "/.gitignore", rule .. "\n")
      write_file(root .. "/report\\", "x")
      write_file(root .. "/keep.txt", "x")
      local snap = run_scan(root, { ignore_files = { ".gitignore" } })
      assert.are.equal(hidden, snap["report\\"] == nil, rule)
      assert.is_not_nil(snap["keep.txt"], rule)
    end
  end)

  it("lists only .gitignore as A only for a rule with an escaped or plain slash", function()
    local config = require("dirdiff.config")
    local diff = require("dirdiff.diff")
    for _, rule in ipairs({ "nested\\/skip.txt", "nested/skip.txt" }) do
      local base = tmproot()
      write_file(base .. "/a/.gitignore", rule .. "\n")
      write_file(base .. "/a/nested/skip.txt", "excluded\n")
      vim.fn.mkdir(base .. "/b", "p")
      local opts = vim.deepcopy(config.defaults)
      local snap_a = run_scan(base .. "/a", opts)
      local snap_b = run_scan(base .. "/b", opts)
      local a_only = {}
      for _, e in ipairs(diff.compute(snap_a, snap_b, opts.compare)) do
        if e.status == "added" then
          a_only[#a_only + 1] = e.rel
        end
      end
      assert.same({ ".gitignore" }, a_only, rule)
    end
  end)

  it("excludes only deeper files for a ** rule before an escaped slash", function()
    local config = require("dirdiff.config")
    local diff = require("dirdiff.diff")
    -- git check-ignore: nested/**\/a.txt ignores nested/deep/a.txt, not nested/a.txt.
    local base = tmproot()
    write_file(base .. "/a/.gitignore", "nested/**\\/a.txt\n")
    write_file(base .. "/a/nested/a.txt", "shown\n")
    write_file(base .. "/a/nested/deep/a.txt", "excluded\n")
    vim.fn.mkdir(base .. "/b", "p")
    local opts = vim.deepcopy(config.defaults)
    local snap_a = run_scan(base .. "/a", opts)
    local snap_b = run_scan(base .. "/b", opts)
    local a_only = {}
    for _, e in ipairs(diff.compute(snap_a, snap_b, opts.compare)) do
      if e.status == "added" then
        a_only[#a_only + 1] = e.rel
      end
    end
    table.sort(a_only)
    assert.same({ ".gitignore", "nested/a.txt" }, a_only)
  end)

  it("excludes b.txt at every depth for a *** or ** middle component", function()
    local config = require("dirdiff.config")
    local diff = require("dirdiff.diff")
    -- git check-ignore: src/***/b.txt behaves like src/**/b.txt.
    for _, rule in ipairs({ "src/***/b.txt", "src/**/b.txt" }) do
      local base = tmproot()
      write_file(base .. "/a/.gitignore", rule .. "\n")
      write_file(base .. "/a/src/b.txt", "x\n")
      write_file(base .. "/a/src/one/b.txt", "x\n")
      write_file(base .. "/a/src/one/two/b.txt", "x\n")
      write_file(base .. "/a/src/keep.txt", "x\n")
      vim.fn.mkdir(base .. "/b", "p")
      local opts = vim.deepcopy(config.defaults)
      local snap_a = run_scan(base .. "/a", opts)
      local snap_b = run_scan(base .. "/b", opts)
      local a_only = {}
      for _, e in ipairs(diff.compute(snap_a, snap_b, opts.compare)) do
        if e.status == "added" then
          a_only[#a_only + 1] = e.rel
        end
      end
      table.sort(a_only)
      assert.same({ ".gitignore", "src/keep.txt" }, a_only, rule)
    end
  end)

  it("ignores rules from a symlinked .gitignore but applies a regular one", function()
    local config = require("dirdiff.config")
    local diff = require("dirdiff.diff")
    for _, linked in ipairs({ true, false }) do
      local base = tmproot()
      write_file(base .. "/rules", "candidate.txt\n")
      write_file(base .. "/a/candidate.txt", "x\n")
      if linked then
        assert.is_true(vim.uv.fs_symlink("../rules", base .. "/a/.gitignore"))
      else
        write_file(base .. "/a/.gitignore", "candidate.txt\n")
      end
      vim.fn.mkdir(base .. "/b", "p")
      local opts = vim.deepcopy(config.defaults)
      local snap_a = run_scan(base .. "/a", opts)
      local snap_b = run_scan(base .. "/b", opts)
      local a_only = {}
      for _, e in ipairs(diff.compute(snap_a, snap_b, opts.compare)) do
        if e.status == "added" then
          a_only[#a_only + 1] = e.rel
        end
      end
      table.sort(a_only)
      local expected = linked and { ".gitignore", "candidate.txt" } or { ".gitignore" }
      assert.same(expected, a_only, linked and "symlink" or "regular")
    end
  end)

  it("does not block on a FIFO .gitignore", function()
    local root = tmproot()
    write_file(root .. "/x.txt", "x")
    vim.fn.system({ "mkfifo", root .. "/.gitignore" })
    assert.equals(0, vim.v.shell_error)
    local start = vim.uv.hrtime()
    local snap = run_scan(root, { ignore_files = { ".gitignore" } })
    assert.is_not_nil(snap)
    assert.is_true((vim.uv.hrtime() - start) / 1e6 < 1000)
    assert.is_not_nil(snap["x.txt"])
  end)

  it("runs scheduled editor callbacks while matching many ignore rules", function()
    local root = tmproot()
    local rules = {}
    -- A leading wildcard keeps every rule a candidate for every entry, so
    -- classification is slow enough to span several slices.
    for i = 1, 2000 do
      rules[#rules + 1] = string.format("*generated-%04d-*.txt", i)
    end
    rules[#rules + 1] = "skip-*.txt"
    rules[#rules + 1] = "!skip-keep.txt"
    write_file(root .. "/.gitignore", table.concat(rules, "\n") .. "\n")
    local want = { [".gitignore"] = true, ["skip-keep.txt"] = true }
    for i = 1, 500 do
      local name = string.format("source-%03d.txt", i)
      write_file(root .. "/" .. name, "")
      want[name] = true
    end
    write_file(root .. "/skip-1.txt", "")
    write_file(root .. "/skip-keep.txt", "")

    -- Schedule an editor callback from the first rule match; it must run while
    -- entries are still being classified, not after the whole directory.
    local ignore = require("dirdiff.ignore")
    local orig = ignore.matches
    local calls, calls_at_tick, result = 0, nil, nil
    ignore.matches = function(...)
      calls = calls + 1
      if calls == 1 then
        vim.schedule(function()
          calls_at_tick = calls
        end)
      end
      return orig(...)
    end
    scan.scan(root, { ignore_files = { ".gitignore" } }, function(snap)
      result = snap
    end)
    vim.wait(10000, function()
      return result ~= nil
    end, 10)
    ignore.matches = orig

    assert.is_not_nil(calls_at_tick)
    assert.is_true(calls_at_tick < calls, calls_at_tick .. " of " .. calls)
    local got = {}
    for key in pairs(result) do
      got[key] = true
    end
    assert.same(want, got)
  end)

  -- 16,384 comment lines of 64 bytes each fill exactly 1 MiB.
  local function big_gitignore(rule, rule_first)
    local comment = "#" .. string.rep("c", 62) .. "\n"
    local block = string.rep(comment, 16384)
    if rule_first then
      return rule .. "\n" .. block
    end
    return block .. rule .. "\n"
  end

  it("applies a .gitignore rule placed after the first MiB", function()
    local root = tmproot()
    write_file(root .. "/.gitignore", big_gitignore("scratch.txt", false))
    write_file(root .. "/scratch.txt", "x\n")
    write_file(root .. "/keep.txt", "x\n")
    local snap = run_scan(root, { ignore_files = { ".gitignore" } })
    assert.is_nil(snap["scratch.txt"])
    assert.is_not_nil(snap["keep.txt"])
    assert.is_not_nil(snap[".gitignore"])
  end)

  for _, rule_first in ipairs({ true, false }) do
    local where = rule_first and "before" or "after"
    it("lists only .gitignore as A only with the rule " .. where .. " a 1 MiB comment block", function()
      local config = require("dirdiff.config")
      local diff = require("dirdiff.diff")
      local base = tmproot()
      write_file(base .. "/a/.gitignore", big_gitignore("scratch.txt", rule_first))
      write_file(base .. "/a/scratch.txt", "x\n")
      vim.fn.mkdir(base .. "/b", "p")
      local opts = vim.deepcopy(config.defaults)
      local snap_a = run_scan(base .. "/a", opts)
      local snap_b = run_scan(base .. "/b", opts)
      local a_only = {}
      for _, e in ipairs(diff.compute(snap_a, snap_b, opts.compare)) do
        if e.status == "added" then
          a_only[#a_only + 1] = e.rel
        end
      end
      assert.same({ ".gitignore" }, a_only)
    end)
  end

  it("reports directories that cannot be listed", function()
    local root = tmproot()
    write_file(root .. "/sub/x.txt", "x")
    write_file(root .. "/ok.txt", "x")
    vim.fn.system({ "chmod", "000", root .. "/sub" })
    local result, errors
    scan.scan(root, {}, function(snap, errs)
      result, errors = snap, errs
    end)
    vim.wait(2000, function()
      return result ~= nil
    end, 20)
    vim.fn.system({ "chmod", "755", root .. "/sub" })
    assert.is_not_nil(result["ok.txt"])
    assert.equals(1, #errors)
    assert.equals("sub", errors[1].rel)
  end)
end)
