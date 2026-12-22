-- Asynchronous recursive directory scan using vim.uv (libuv).
--
-- libuv performs the actual filesystem I/O on its threadpool, so the main UI
-- thread stays responsive even for very large trees (spec 2.1). The callback
-- runs on the main loop via vim.schedule once every outstanding operation has
-- completed.
local path = require("dirdiff.path")
local ignore = require("dirdiff.ignore")

local M = {}

-- Longest stretch of entry processing before yielding to the event loop.
local SLICE_NS = 10 * 1000 * 1000

-- Read a (small) file synchronously via libuv. Safe in a fast event context
-- because it only calls vim.uv, not the Vim API. Returns nil on any failure.
local function read_file_sync(fpath)
  local uv = vim.uv
  -- Opening a FIFO (or device) blocks until a peer shows up, which would freeze
  -- the editor, so only regular files are ever opened. lstat also skips a
  -- symlinked ignore file, which git does not follow in the working tree.
  local st = uv.fs_lstat(fpath)
  if not st or st.type ~= "file" then
    return nil
  end
  local fd = uv.fs_open(fpath, "r", 420) -- 0644
  if not fd then
    return nil
  end
  local stat = uv.fs_fstat(fd)
  local data
  if stat and stat.size > 0 then
    -- fs_read may return fewer bytes than requested, so keep reading until
    -- the whole file (as sized by fstat) is in or EOF is hit.
    local parts, offset = {}, 0
    while offset < stat.size do
      local chunk = uv.fs_read(fd, stat.size - offset, offset)
      if not chunk then
        parts = nil
        break
      end
      if chunk == "" then
        break
      end
      parts[#parts + 1] = chunk
      offset = offset + #chunk
    end
    data = parts and table.concat(parts) or nil
  end
  uv.fs_close(fd)
  return data
end

-- Translate a shell glob into an anchored Lua pattern. Pure Lua so it can be
-- matched inside the vim.uv callback (a fast event context), where vim.regex /
-- vim.fn are unsafe and abort Neovim under load. `[...]` is a character class
-- as in Bash; a `[` that does not start a valid class matches literally. A
-- backslash makes the next character literal; a trailing one matches itself.
local function glob_to_pattern(glob)
  local out = { "^" }
  local i = 1
  while i <= #glob do
    local c = glob:sub(i, i)
    local cls, nxt
    if c == "[" then
      cls, nxt = ignore.parse_class(glob, i)
    end
    if cls then
      out[#out + 1] = cls
      i = nxt
    elseif c == "\\" and i < #glob then
      out[#out + 1] = glob:sub(i + 1, i + 1):gsub("%p", "%%%0")
      i = i + 2
    else
      out[#out + 1] = c == "*" and ".*" or c == "?" and "." or c:gsub("[%(%)%.%%%+%-%^%$%[%]]", "%%%0")
      i = i + 1
    end
  end
  return table.concat(out) .. "$"
end

-- Compile a list of shell-glob exclude patterns, matched against each entry's
-- basename.
local function compile_excludes(globs)
  local res = {}
  for _, g in ipairs(globs or {}) do
    res[#res + 1] = glob_to_pattern(g)
  end
  return res
end

-- root: directory to scan. opts.exclude: list of glob patterns.
-- on_done(snapshot, errors) is called once, on the main loop. `errors` lists
-- directories that could not be listed as { rel = <path relative to root, ""
-- for the root>, err = <message> }; files below them are missing from the
-- snapshot without being known to be absent.
function M.scan(root, opts, on_done)
  local uv = vim.uv
  root = path.absolute(root)
  local excludes = compile_excludes(opts and opts.exclude)

  local ignore_names = {}
  local ignore_enabled = false
  for _, name in ipairs(opts and opts.ignore_files or {}) do
    ignore_names[name] = true
    ignore_enabled = true
  end

  local snapshot = {}
  local errors = {}
  local pending = 0
  local done = false

  local function finish()
    if pending == 0 and not done then
      done = true
      vim.schedule(function()
        on_done(snapshot, errors)
      end)
    end
  end

  local function is_excluded(name)
    for _, pat in ipairs(excludes) do
      if name:find(pat) then
        return true
      end
    end
    return false
  end

  local function record_file(rel, abs, stat)
    snapshot[path.compare_key(rel)] = {
      rel = rel,
      abs = abs,
      size = stat.size,
      mtime = stat.mtime.sec,
      mtime_nsec = stat.mtime.nsec or 0,
    }
  end

  local walk
  walk = function(dir, rel_prefix, stack)
    pending = pending + 1
    uv.fs_scandir(dir, function(err, handle)
      if err or not handle then
        errors[#errors + 1] = { rel = rel_prefix, err = err or "cannot read directory" }
        pending = pending - 1
        return finish()
      end

      -- Collect entries first: an ignore file affects its sibling entries, and
      -- scandir order is not guaranteed, so we must read it before applying.
      local entries = {}
      while true do
        local name, typ = uv.fs_scandir_next(handle)
        if not name then
          break
        end
        entries[#entries + 1] = { name = name, typ = typ }
      end

      -- Load any ignore files in this directory and extend the rule stack for
      -- this subtree (a fresh table, so sibling directories are unaffected).
      if ignore_enabled then
        for _, e in ipairs(entries) do
          if ignore_names[e.name] and e.typ ~= "directory" then
            local text = read_file_sync(dir .. "/" .. e.name)
            local frame = text and ignore.compile(e.name, text, rel_prefix)
            if frame then
              local extended = {}
              for _, f in ipairs(stack) do
                extended[#extended + 1] = f
              end
              extended[#extended + 1] = frame
              stack = extended
            end
          end
        end
      end

      -- Classify entries in time slices, yielding to the event loop between
      -- them: matching many entries against many ignore rules can otherwise
      -- block input for seconds. `pending` still counts this directory, so the
      -- scan cannot finish until the last slice is done.
      local i = 1
      local function process()
        local deadline = uv.hrtime() + SLICE_NS
        while i <= #entries do
          local name, typ = entries[i].name, entries[i].typ
          i = i + 1
          if not is_excluded(name) then
            local rel = rel_prefix == "" and name or (rel_prefix .. "/" .. name)
            local is_dir = typ == "directory"
            if not ignore.matches(stack, rel, is_dir) then
              local abs = dir .. "/" .. name
              if is_dir then
                walk(abs, rel, stack)
              else
                -- file, symlink, or unknown type: stat to obtain metadata and
                -- resolve. Only regular files are recorded; symlinked/unknown
                -- directories are not followed (spec: symlink loops out of scope).
                pending = pending + 1
                uv.fs_stat(abs, function(serr, stat)
                  if not serr and stat and stat.type == "file" then
                    record_file(rel, abs, stat)
                  end
                  pending = pending - 1
                  finish()
                end)
              end
            end
          end
          if i <= #entries and uv.hrtime() > deadline then
            return vim.schedule(process)
          end
        end
        pending = pending - 1
        finish()
      end
      process()
    end)
  end

  walk(root, "", {})
end

return M
