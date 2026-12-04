local ignore = require("dirdiff.ignore")

-- Build a single-frame stack rooted at the scan root from gitignore text.
local function frame(text, base)
  local f = ignore.compile(".gitignore", text, base or "")
  return f and { f } or {}
end

local function ignored(text, rel, is_dir)
  return ignore.matches(frame(text), rel, is_dir or false)
end

describe("dirdiff.ignore", function()
  it("skips comments and blank lines", function()
    assert.is_nil(ignore.compile(".gitignore", "# comment\n\n   \n", ""))
  end)

  it("treats backslash escapes inside a class like git", function()
    assert.is_true(ignored("[a\\]].log\n", "].log"))
    assert.is_true(ignored("[a\\]].log\n", "a.log"))
    assert.is_false(ignored("[a\\]].log\n", "b.log"))
    assert.is_true(ignored("[\\\\].log\n", "\\.log"))
    assert.is_false(ignored("[\\\\].log\n", "a.log"))
    assert.is_true(ignored("[\\a-c].log\n", "b.log"))
    assert.is_true(ignored("[a-\\c].log\n", "b.log"))
    assert.is_false(ignored("[!\\-].log\n", "-.log"))
    assert.is_true(ignored("[!\\-].log\n", "x.log"))
  end)

  it("handles class ranges with escaped or Lua-special endpoints like git", function()
    -- Expectations taken from `git check-ignore --no-index` (git 2.56.0).
    local names = { "-.log", "+.log", ",.log", "..log", "%.log", "&.log", "'.log", "*.log", "$.log", "#.log", "a.log" }
    local cases = {
      ["[\\--/].log"] = { "-.log", "..log" },
      ["[+-\\-].log"] = { "-.log", "+.log", ",.log" },
      ["[%-+].log"] = { "+.log", "%.log", "&.log", "'.log", "*.log" },
      ["[\\%-+].log"] = { "+.log", "%.log", "&.log", "'.log", "*.log" },
      ["[$-%].log"] = { "%.log", "$.log" },
      ["[#-\\%].log"] = { "%.log", "$.log", "#.log" },
      ["[!%-+].log"] = { "-.log", ",.log", "..log", "$.log", "#.log", "a.log" },
    }
    for rule, want in pairs(cases) do
      local got = {}
      for _, name in ipairs(names) do
        if ignored(rule .. "\n", name) then
          got[#got + 1] = name
        end
      end
      table.sort(got)
      table.sort(want)
      assert.same(want, got, rule)
    end
    -- A leading ] can start a range; a reversed range matches only its start.
    assert.is_true(ignored("[]-a].log\n", "^.log"))
    assert.is_false(ignored("[]-a].log\n", "-.log"))
    assert.is_true(ignored("[z-a].log\n", "z.log"))
    assert.is_false(ignored("[z-a].log\n", "b.log"))
    -- A slash inside a class does not split the pattern, but still anchors it.
    assert.is_true(ignored("[a/b].log\n", "b.log"))
    assert.is_false(ignored("[a/b].log\n", "x/a.log"))
  end)

  it("skips a UTF-8 BOM at the start of the file", function()
    assert.is_true(ignored("\239\187\191first.txt\nsecond.txt\n", "first.txt"))
    assert.is_true(ignored("\239\187\191first.txt\nsecond.txt\n", "second.txt"))
  end)

  it("matches a basename at any depth", function()
    assert.is_true(ignored("node_modules\n", "node_modules", true))
    assert.is_true(ignored("node_modules\n", "a/b/node_modules", true))
    assert.is_false(ignored("node_modules\n", "a/node_modules_x", false))
  end)

  it("anchors patterns that contain a slash", function()
    assert.is_true(ignored("/build\n", "build", true))
    assert.is_false(ignored("/build\n", "sub/build", true))
    assert.is_true(ignored("a/b\n", "a/b", false))
    assert.is_false(ignored("a/b\n", "x/a/b", false))
  end)

  it("honors directory-only patterns", function()
    assert.is_true(ignored("dist/\n", "dist", true))
    assert.is_false(ignored("dist/\n", "dist", false))
    assert.is_true(ignored("dist/\n", "pkg/dist", true))
  end)

  it("supports wildcards", function()
    assert.is_true(ignored("*.log\n", "app.log", false))
    assert.is_true(ignored("*.log\n", "logs/app.log", false))
    assert.is_false(ignored("*.log\n", "app.txt", false))
    assert.is_true(ignored("**/tmp\n", "a/b/tmp", true))
    assert.is_true(ignored("**/tmp\n", "tmp", true))
  end)

  it("re-includes with negation, last match wins", function()
    local text = "*.log\n!keep.log\n"
    assert.is_true(ignored(text, "app.log", false))
    assert.is_false(ignored(text, "keep.log", false))
  end)

  it("keeps file order between literal-start and wildcard-start rules", function()
    assert.is_true(ignored("!keep.log\n*.log\n", "keep.log", false))
    assert.is_false(ignored("*.log\n!keep.log\n", "keep.log", false))
    assert.is_true(ignored("!k*.log\n[k]eep.log\n", "keep.log", false))
    assert.is_false(ignored("[k]eep.log\n!k*.log\n", "keep.log", false))
    assert.is_true(ignored("!\\*.log\n?.log\n", "*.log", false))
    assert.is_false(ignored("?.log\n!\\*.log\n", "*.log", false))
    assert.is_false(ignored("*.log\n!keep.log\nkeep.log/\n", "keep.log", false))
    assert.is_true(ignored("build/\n!b*\n/build/out\n", "build/out", false))
  end)

  it("lets a deeper file override a shallower one", function()
    local shallow = ignore.compile(".gitignore", "*.log\n", "")
    local deep = ignore.compile(".gitignore", "!debug.log\n", "sub")
    local stack = { shallow, deep }
    assert.is_true(ignore.matches(stack, "sub/app.log", false))
    assert.is_false(ignore.matches(stack, "sub/debug.log", false))
  end)
end)
