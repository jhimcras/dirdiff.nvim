-- Path normalization and platform-aware comparison helpers.
local M = {}

-- Evaluated once at load (main context). compare_key runs inside vim.uv
-- callbacks (fast event context) where vim.fn calls are unsafe.
local is_win = vim.fn.has("win32") == 1

function M.is_windows()
  return is_win
end

-- Normalize separators and expand `~`. Reuses vim.fs.normalize which turns
-- backslashes into forward slashes on Windows and collapses `.`/`..`.
-- Outside Windows a `..` after a symlink names the link target's parent, so
-- an existing path containing `..` is resolved by the filesystem instead;
-- its result is a real path, so a literal `$` in it is not expanded. The
-- second result is true when such a path cannot be resolved (e.g. a missing
-- component before the `..`), which the OS would refuse too.
function M.normalize(p)
  if not is_win then
    local s = ("/" .. p .. "/"):find("/%.%./")
    if s then
      -- Expand `~`/`$VAR` only in the part before the first `..`.
      local head = p:sub(1, s - 1)
      local real = vim.uv.fs_realpath((head ~= "" and vim.fs.normalize(head) .. "/" or "") .. p:sub(s))
      if real then
        return vim.fs.normalize(real, { expand_env = false })
      end
      return vim.fs.normalize(p), true
    end
  end
  return vim.fs.normalize(p)
end

-- Absolute, normalized path (no trailing slash except root). `$VAR` is not
-- expanded: an already-resolved path may legitimately contain a literal `$`.
function M.absolute(p)
  return vim.fs.normalize(vim.fn.fnamemodify(p, ":p"), { expand_env = false })
end

-- Join two path segments with a forward slash.
function M.join(a, b)
  return vim.fs.joinpath(a, b)
end

-- Characters fnameescape() backslash-escapes in completed file names. On
-- Windows only the space is unescaped, since a backslash there is usually a
-- path separator.
local escaped = is_win and " " or " \t\n*?[{`$\\%#'\"|!<"

-- Splits a raw :DirDiff argument string into fields. A field may be wrapped
-- in matching double or single quotes, which lets Windows paths containing
-- spaces be passed as one argument; the quotes are stripped and backslashes
-- are left untouched (not treated as escapes) so `"C:\Users\a b"` survives
-- intact. Plain nvim fargs splitting only breaks on whitespace and leaves
-- stray quote characters embedded in the path, which then fails
-- isdirectory/fnamemodify checks.
function M.parse_args(argstr)
  local args = {}
  local i, len = 1, #argstr
  while i <= len do
    local c = argstr:sub(i, i)
    if c:match("%s") then
      i = i + 1
    elseif c == '"' or c == "'" then
      local close = argstr:find(c, i + 1, true)
      if close then
        table.insert(args, argstr:sub(i + 1, close - 1))
        i = close + 1
      else
        table.insert(args, argstr:sub(i + 1))
        i = len + 1
      end
    else
      -- Directory completion escapes special characters fnameescape-style
      -- ("\ ", "\'", ...); such a backslash is dropped. Any other backslash
      -- stays as-is (Windows separators).
      local buf = {}
      local j = i
      while j <= len do
        local ch = argstr:sub(j, j)
        local nx = argstr:sub(j + 1, j + 1)
        if ch == "\\" and nx ~= "" and escaped:find(nx, 1, true) then
          buf[#buf + 1] = nx
          j = j + 2
        elseif ch:match("%s") then
          break
        else
          buf[#buf + 1] = ch
          j = j + 1
        end
      end
      table.insert(args, table.concat(buf))
      i = j
    end
  end
  return args
end

-- Comparison key for a relative path. Windows is case-insensitive, other
-- platforms are case-sensitive (spec 3.3).
function M.compare_key(rel)
  if M.is_windows() then
    return rel:lower()
  end
  return rel
end

return M
