-- Parsing and matching of per-folder "ignore list" files (currently
-- .gitignore). Everything here is pure Lua so it can run inside the vim.uv scan
-- callback (a fast event context), where vim.regex / vim.fn are unsafe.
--
-- Extension point: to support another format (e.g. .npmignore with different
-- semantics) register a filename in FILE_KINDS and a parser in parsers. A parser
-- takes the file text and returns a list of compiled rules understood by matches.
local M = {}

-- Filename -> parser kind. Names listed in the `ignore_files` option are looked
-- up here; unknown names fall back to gitignore semantics.
M.FILE_KINDS = { [".gitignore"] = "gitignore" }

-- Lua pattern magic characters that must be escaped to match literally.
local MAGIC = "^$()%.[]*+-?"

-- POSIX bracket classes ([:digit:] etc.) usable inside a `[...]` class.
local POSIX_CLASSES = {
  alpha = "%a",
  digit = "%d",
  alnum = "%w",
  upper = "%u",
  lower = "%l",
  space = "%s",
  punct = "%p",
  cntrl = "%c",
  xdigit = "%x",
  blank = " \t",
  graph = "%g",
  print = "%g ",
}

-- Parse the `[...]` class starting at `s[i]` (the `[`). Returns the equivalent
-- Lua class and the index just past the closing `]`, or nil if unterminated or
-- naming an unknown POSIX class.
local function parse_class(s, i)
  local n = #s
  local j = i + 1
  local cls = "["
  if s:sub(j, j) == "!" or s:sub(j, j) == "^" then
    cls = "[^"
    j = j + 1
  end
  local first = j -- a ] right after [ or [! is a literal member
  while j <= n and (j == first or s:sub(j, j) ~= "]") do
    local cc = s:sub(j, j)
    -- Like git's wildmatch, `[:` up to the first `]` is a POSIX class when
    -- that `]` follows a `:` (other than the `[:` one); an unknown name makes
    -- the whole pattern never match.
    local close = cc == "[" and s:sub(j + 1, j + 1) == ":" and s:find("]", j + 2, true)
    if close and close > j + 2 and s:sub(close - 1, close - 1) == ":" then
      local posix = POSIX_CLASSES[s:sub(j + 2, close - 2)]
      if not posix then
        return nil
      end
      cls = cls .. posix
      j = close + 1
    else
      -- One member, optionally a range; either endpoint may be escaped.
      local lo = cc
      if cc == "\\" and j < n then
        j = j + 1
        lo = s:sub(j, j)
      end
      j = j + 1
      local hi = lo
      if s:sub(j, j) == "-" and j < n and s:sub(j + 1, j + 1) ~= "]" then
        j = j + 1
        if s:sub(j, j) == "\\" and j < n then
          j = j + 1
        end
        hi = s:sub(j, j)
        j = j + 1
      end
      -- Expand by byte value: Lua cannot use %x escapes as range endpoints.
      -- A reversed range matches only its start, as in git's wildmatch.
      for b = lo:byte(), math.max(lo:byte(), hi:byte()) do
        local ch = string.char(b)
        cls = cls .. (ch:match("%w") and ch or ("%" .. ch))
      end
    end
  end
  if j > n then
    return nil
  end
  return cls .. "]", j + 1
end

-- Split a gitignore pattern on "/" outside character classes (git lets a
-- class such as `[\--/]` contain a slash). An escaped slash `\/` still only
-- matches "/", so it separates components too. The second result marks the
-- indices of segments that an escaped slash ends.
local function split_segments(line)
  local segs, escaped, start, i, n = {}, {}, 1, 1, #line
  while i <= n do
    local c = line:sub(i, i)
    if c == "\\" and line:sub(i + 1, i + 1) == "/" then
      segs[#segs + 1] = line:sub(start, i - 1)
      escaped[#segs] = true
      start = i + 2
      i = i + 2
    elseif c == "\\" then
      i = i + 2
    elseif c == "[" then
      local _, nxt = parse_class(line, i)
      i = nxt or i + 1
    elseif c == "/" then
      segs[#segs + 1] = line:sub(start, i - 1)
      start = i + 1
      i = i + 1
    else
      i = i + 1
    end
  end
  segs[#segs + 1] = line:sub(start)
  return segs, escaped
end

-- Translate a single gitignore path segment (no "/" outside classes) into an
-- anchored Lua pattern matching one path component. Within a segment `*`
-- matches any run of non-separators, `?` a single non-separator, and `[...]` is
-- a character class (leading `!` negation becomes `^`). Returns nil when git's
-- wildmatch would never match: an unterminated `[` or a dangling `\` at the end.
local function segment_to_lua(seg)
  local out = { "^" }
  local i, n = 1, #seg
  while i <= n do
    local c = seg:sub(i, i)
    if c == "\\" then -- backslash escapes the next character literally
      if i == n then
        return nil
      end
      local nc = seg:sub(i + 1, i + 1)
      out[#out + 1] = MAGIC:find(nc, 1, true) and ("%" .. nc) or nc
      i = i + 2
    elseif c == "*" then
      out[#out + 1] = "[^/]*"
      i = i + 1
    elseif c == "?" then
      out[#out + 1] = "[^/]"
      i = i + 1
    elseif c == "[" then
      local cls, nxt = parse_class(seg, i)
      if not cls then
        return nil
      end
      out[#out + 1] = cls
      i = nxt
    else
      out[#out + 1] = MAGIC:find(c, 1, true) and ("%" .. c) or c
      i = i + 1
    end
  end
  out[#out + 1] = "$"
  return table.concat(out)
end

-- Compile one gitignore line into a rule, or nil for blank/comment lines.
-- A rule is { negate, dir_only, segs } where segs is a list whose members are
-- either the literal "**" (matches zero or more path components) or a Lua
-- pattern matching a single component. Segments are relative to the directory
-- of the ignore file (the enclosing frame's base).
local function compile_line(line)
  line = line:gsub("\r$", "")
  if line == "" or line:sub(1, 1) == "#" then
    return nil
  end
  if line:sub(1, 2) == "\\#" then
    line = line:sub(2)
  end
  -- Trailing spaces are dropped unless escaped with a backslash.
  while line:sub(-1) == " " do
    local slashes = #line:sub(1, -2):match("\\*$")
    if slashes % 2 == 1 then
      break
    end
    line = line:sub(1, -2)
  end
  if line == "" then
    return nil
  end

  local negate = false
  if line:sub(1, 1) == "!" then
    negate = true
    line = line:sub(2)
  elseif line:sub(1, 2) == "\\!" then
    line = line:sub(2)
  end

  local dir_only = false
  if line:sub(-1) == "/" then
    dir_only = true
    line = line:sub(1, -2)
  end
  if line == "" then
    return nil
  end

  -- A slash anywhere (leading or middle) anchors the pattern to the base
  -- directory. Otherwise it matches a basename at any depth, which is the same
  -- as prefixing a "**" component.
  local anchored = line:find("/") ~= nil
  if line:sub(1, 1) == "/" then
    line = line:sub(2)
  end

  local segs = {}
  if not anchored then
    segs[#segs + 1] = "**"
  end
  local raws, escaped = split_segments(line)
  for idx, raw in ipairs(raws) do
    -- Like git's wildmatch, a whole component of two or more stars is "**".
    if not raw:match("^%*%*+$") then
      local pat = segment_to_lua(raw)
      if not pat then
        return nil -- git never matches such a pattern
      end
      segs[#segs + 1] = pat
    elseif escaped[idx] then
      -- git only lets "**" match zero components before a plain "/"; before
      -- "\/" it must consume at least one (`a/**\/b` skips `a/b`).
      segs[#segs + 1] = segment_to_lua("*")
      segs[#segs + 1] = "**"
    else
      segs[#segs + 1] = "**"
    end
  end
  -- A trailing "**" matches everything inside, but not the directory itself
  -- (git: `cache/**` leaves `!cache/keep.txt` able to re-include), so it must
  -- consume at least one component.
  if segs[#segs] == "**" then
    segs[#segs + 1] = segment_to_lua("*")
  end

  -- The last segment always matches the last path component, so a literal
  -- first character there lets matches skip the rule for other basenames.
  local last = raws[#raws]
  local first = last:sub(1, 1)
  if first == "\\" and #last > 1 then
    first = last:sub(2, 2)
  elseif first == "*" or first == "?" or first == "[" then
    first = nil
  end

  return { negate = negate, dir_only = dir_only, segs = segs, first = first }
end

local function parse_gitignore(text)
  local rules = {}
  text = text:gsub("^\239\187\191", "") -- git skips a leading UTF-8 BOM
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    local rule = compile_line(line)
    if rule then
      rules[#rules + 1] = rule
    end
  end
  return rules
end

M.parsers = { gitignore = parse_gitignore }
M.parse_class = parse_class

-- Match path components `parts` (from index j) against compiled segments `segs`
-- (from index i). "**" consumes zero or more components.
local function seg_match(segs, i, parts, j)
  if i > #segs then
    return j > #parts
  end
  local s = segs[i]
  if s == "**" then
    for k = j, #parts + 1 do
      if seg_match(segs, i + 1, parts, k) then
        return true
      end
    end
    return false
  end
  if j > #parts then
    return false
  end
  if parts[j]:match(s) then
    return seg_match(segs, i + 1, parts, j + 1)
  end
  return false
end

-- Build a frame for one ignore file. `name` selects the parser, `text` is the
-- file contents, `base_rel` is the file's directory relative to the scan root
-- ("" at the root). Returns nil when the file yields no usable rules.
function M.compile(name, text, base_rel)
  local kind = M.FILE_KINDS[name] or "gitignore"
  local parser = M.parsers[kind]
  if not parser then
    return nil
  end
  local rules = parser(text)
  if #rules == 0 then
    return nil
  end
  -- Index rules by the literal first character of their basename (rule.first);
  -- rules without one go in `any`. Each list keeps file order.
  local by_first, any = {}, {}
  for idx, rule in ipairs(rules) do
    local list = any
    if rule.first then
      by_first[rule.first] = by_first[rule.first] or {}
      list = by_first[rule.first]
    end
    list[#list + 1] = idx
  end
  return { base = base_rel, rules = rules, by_first = by_first, any = any }
end

-- Highest index in `list` (ascending rule indices) above `best` whose rule
-- matches, else `best`.
local function last_match(rules, list, best, parts, is_dir)
  for k = #list, 1, -1 do
    local idx = list[k]
    if idx <= best then
      break
    end
    local rule = rules[idx]
    if (not rule.dir_only or is_dir) and seg_match(rule.segs, 1, parts, 1) then
      return idx
    end
  end
  return best
end

-- Decide whether `rel` (path relative to the scan root) is ignored given the
-- accumulated `stack` of ancestor frames, shallowest first. Later matches win,
-- so deeper files and later lines take precedence, and a negated rule (`!`)
-- re-includes.
function M.matches(stack, rel, is_dir)
  local ignored = false
  for _, frame in ipairs(stack) do
    local sub = frame.base == "" and rel or rel:sub(#frame.base + 2)
    local parts = vim.split(sub, "/", { plain = true })
    -- Only the last matching rule of a frame counts.
    local best = last_match(frame.rules, frame.any, 0, parts, is_dir)
    local bucket = frame.by_first[parts[#parts]:sub(1, 1)]
    if bucket then
      best = last_match(frame.rules, bucket, best, parts, is_dir)
    end
    if best > 0 then
      ignored = not frame.rules[best].negate
    end
  end
  return ignored
end

return M
