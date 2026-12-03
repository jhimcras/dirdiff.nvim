-- Asynchronous content verification for "modified" candidates.
--
-- diff.compute marks same-size / different-mtime pairs with verify=true because
-- mtime alone is unreliable (it changes on copy/checkout). This module reads
-- both sides via vim.uv and retags the entry status="equal" when the bytes
-- are equal (keeping it in the output, not dropping it), so files that are
-- actually identical no longer show up as modified but can still be
-- displayed/toggled without a re-scan.
--
-- Reads are async (never blocking the UI) and bounded: at most CONCURRENCY
-- pairs are in flight, each pair is streamed in CHUNK-sized reads, and files
-- larger than MAX_SIZE are left as "modified".
local M = {}

local uv = vim.uv

local MAX_SIZE = 20 * 1024 * 1024 -- 20 MiB; larger pairs are kept as modified
local CONCURRENCY = 16
local CHUNK = 64 * 1024 -- bytes per read; bounds the work done per callback

local UTF8_BOM = "\239\187\191"
local UTF16LE_BOM = "\255\254"
local UTF16BE_BOM = "\254\255"

-- Drop a leading byte-order mark. ignore_encoding only strips the BOM; it does
-- not transcode between encodings (that is left to a future external tool).
local function strip_bom(s)
  if s:sub(1, 3) == UTF8_BOM then
    return s:sub(4)
  elseif s:sub(1, 2) == UTF16LE_BOM or s:sub(1, 2) == UTF16BE_BOM then
    return s:sub(3)
  end
  return s
end

-- Normalize line endings to LF. A CR followed by LF collapses to one LF and
-- any remaining lone CR (classic Mac) becomes LF. Chunks without a CR skip
-- the gsub, which would otherwise copy the whole chunk.
local function normalize_newlines(s)
  if not s:find("\r", 1, true) then
    return s
  end
  return (s:gsub("\r\n?", "\n"))
end

-- Append one chunk read from a side to its pending (normalized) bytes,
-- honoring the compare options. A trailing CR is held back until the next
-- chunk so a CRLF split across chunks still collapses to one LF; the empty
-- read at EOF flushes it.
local function feed(side, data, compare_opts)
  if side.first then
    side.first = false
    if compare_opts.ignore_encoding then
      data = strip_bom(data)
    end
  end
  if compare_opts.ignore_newline then
    data = side.carry .. data
    side.carry = ""
    if not side.eof and data:sub(-1) == "\r" then
      side.carry = "\r"
      data = data:sub(1, -2)
    end
    data = normalize_newlines(data)
  end
  side.pending = side.pending .. data
end

-- Open a file for chunked reading. Calls cb("ok", fd) / cb("toobig") /
-- cb("error"). Never throws; callers treat anything but "ok" as "cannot
-- confirm identical" and keep the entry as modified.
local function open_async(pathname, cb)
  uv.fs_open(pathname, "r", 420, function(oerr, fd) -- 0644
    if oerr or not fd then
      return cb("error")
    end
    uv.fs_fstat(fd, function(serr, stat)
      if serr or not stat then
        uv.fs_close(fd, function() end)
        return cb("error")
      end
      if stat.size > MAX_SIZE then
        uv.fs_close(fd, function() end)
        return cb("toobig")
      end
      cb("ok", fd)
    end)
  end)
end

-- Read both sides of one candidate in CHUNK-sized pieces and report whether
-- they are identical. Each read callback does a bounded amount of work, so
-- the editor keeps handling input between chunks; memory per pair stays
-- around a couple of chunks because the side that is behind is read next
-- and the common prefix is dropped after every chunk.
local function compare_entry(entry, compare_opts, cb)
  open_async(entry.abs_a, function(sa, fa)
    if sa ~= "ok" then
      return cb(false)
    end
    open_async(entry.abs_b, function(sb, fb)
      if sb ~= "ok" then
        uv.fs_close(fa, function() end)
        return cb(false)
      end
      local a = { fd = fa, offset = 0, eof = false, first = true, carry = "", pending = "" }
      local b = { fd = fb, offset = 0, eof = false, first = true, carry = "", pending = "" }

      local function finish(identical)
        uv.fs_close(fa, function() end)
        uv.fs_close(fb, function() end)
        cb(identical)
      end

      local function step()
        local side
        if not a.eof and (b.eof or #a.pending <= #b.pending) then
          side = a
        elseif not b.eof then
          side = b
        else
          return finish(a.pending == b.pending)
        end
        uv.fs_read(side.fd, CHUNK, side.offset, function(rerr, data)
          if rerr or not data then
            return finish(false)
          end
          -- Continue on the main loop rather than chaining reads inside fs
          -- callbacks: back-to-back fs callbacks otherwise keep pending
          -- input from being handled until the whole compare ends.
          vim.schedule(function()
            if data == "" then
              side.eof = true
            else
              side.offset = side.offset + #data
            end
            feed(side, data, compare_opts)
            local n = math.min(#a.pending, #b.pending)
            if n > 0 then
              if a.pending:sub(1, n) ~= b.pending:sub(1, n) then
                return finish(false)
              end
              a.pending = a.pending:sub(n + 1)
              b.pending = b.pending:sub(n + 1)
            end
            -- One side ended while the other still has bytes: they differ.
            if (a.eof and #b.pending > 0) or (b.eof and #a.pending > 0) then
              return finish(false)
            end
            step()
          end)
        end)
      end

      step()
    end)
  end)
end

-- entries: output of diff.compute. Resolves every entry with verify=true by
-- reading content, then calls done(entries) with identical pairs retagged
-- status="equal" and the verify flag stripped. Safe to call on the main loop
-- (all I/O is async).
function M.resolve(entries, compare_opts, done)
  local candidates = {}
  for _, e in ipairs(entries) do
    if e.verify then
      candidates[#candidates + 1] = e
    end
  end

  local function finalize()
    local out = {}
    for _, e in ipairs(entries) do
      e.verify = nil
      if e._identical then
        e._identical = nil
        e.status = "equal"
      end
      out[#out + 1] = e
    end
    -- finalize may run inside a libuv fs callback (fast event context), where the
    -- Vim API used by the renderer is forbidden; hop back to the main loop.
    vim.schedule(function()
      done(out)
    end)
  end

  if #candidates == 0 then
    return finalize()
  end

  local next_i = 0
  local remaining = #candidates
  local active = 0

  local function launch()
    while active < CONCURRENCY and next_i < #candidates do
      next_i = next_i + 1
      active = active + 1
      local entry = candidates[next_i]
      compare_entry(entry, compare_opts, function(identical)
        if identical then
          entry._identical = true
        end
        active = active - 1
        remaining = remaining - 1
        if remaining == 0 then
          finalize()
        else
          launch()
        end
      end)
    end
  end

  launch()
end

return M
