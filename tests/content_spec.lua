local content = require("dirdiff.content")

local function tmpfile(text)
  local p = vim.fn.tempname()
  local fd = assert(io.open(p, "w"))
  fd:write(text)
  fd:close()
  return p
end

local function resolve(entries, opts)
  local out
  content.resolve(entries, opts or {}, function(r)
    out = r
  end)
  vim.wait(2000, function()
    return out ~= nil
  end, 20)
  return out
end

describe("dirdiff.content", function()
  it("retags a verify candidate whose contents are identical as equal", function()
    local a = tmpfile("hello world")
    local b = tmpfile("hello world")
    local out = resolve({
      { rel = "x.txt", status = "modified", abs_a = a, abs_b = b, verify = true },
    })
    assert.equals(1, #out)
    assert.equals("equal", out[1].status)
    assert.is_nil(out[1].verify)
  end)

  it("keeps a verify candidate whose contents differ and strips verify", function()
    -- Same byte length, so this is the same-size / different-mtime case.
    local a = tmpfile("hello")
    local b = tmpfile("world")
    local out = resolve({
      { rel = "x.txt", status = "modified", abs_a = a, abs_b = b, verify = true },
    })
    assert.equals(1, #out)
    assert.equals("modified", out[1].status)
    assert.is_nil(out[1].verify)
  end)

  it("passes non-verify entries through untouched and in order", function()
    local out = resolve({
      { rel = "add.txt", status = "added", abs_a = "/x/add.txt" },
      { rel = "del.txt", status = "deleted", abs_b = "/y/del.txt" },
    })
    assert.equals(2, #out)
    assert.equals("add.txt", out[1].rel)
    assert.equals("del.txt", out[2].rel)
  end)

  it("keeps a candidate as modified when a side cannot be read", function()
    local out = resolve({
      {
        rel = "x.txt",
        status = "modified",
        abs_a = "/no/such/a",
        abs_b = "/no/such/b",
        verify = true,
      },
    })
    assert.equals(1, #out)
    assert.equals("modified", out[1].status)
  end)

  it("resolves a mix, preserving surviving order", function()
    local same_a = tmpfile("dup")
    local same_b = tmpfile("dup")
    local diff_a = tmpfile("aaa")
    local diff_b = tmpfile("bbb")
    local out = resolve({
      { rel = "a.txt", status = "added", abs_a = "/x/a.txt" },
      { rel = "b.txt", status = "modified", abs_a = same_a, abs_b = same_b, verify = true },
      { rel = "c.txt", status = "modified", abs_a = diff_a, abs_b = diff_b, verify = true },
    })
    -- b.txt (identical) is retagged as equal, not dropped; order is preserved.
    assert.equals(3, #out)
    assert.equals("a.txt", out[1].rel)
    assert.equals("b.txt", out[2].rel)
    assert.equals("equal", out[2].status)
    assert.equals("c.txt", out[3].rel)
  end)

  it("treats CRLF vs LF as equal only when ignore_newline is set", function()
    local crlf = tmpfile("line1\r\nline2\r\n")
    local lf = tmpfile("line1\nline2\n")
    local entry = function()
      return { rel = "x.txt", status = "modified", abs_a = crlf, abs_b = lf, verify = true }
    end
    assert.equals("modified", resolve({ entry() })[1].status)
    assert.equals("equal", resolve({ entry() }, { ignore_newline = true })[1].status)
  end)

  it("treats a lone CR (classic Mac) vs LF as equal with ignore_newline", function()
    local cr = tmpfile("a\rb")
    local lf = tmpfile("a\nb")
    local out = resolve({
      { rel = "x.txt", status = "modified", abs_a = cr, abs_b = lf, verify = true },
    }, { ignore_newline = true })
    assert.equals("equal", out[1].status)
  end)

  it("treats a BOM difference as equal only when ignore_encoding is set", function()
    local with_bom = tmpfile("\239\187\191hello")
    local without = tmpfile("hello")
    local entry = function()
      return { rel = "x.txt", status = "modified", abs_a = with_bom, abs_b = without, verify = true }
    end
    assert.equals("modified", resolve({ entry() })[1].status)
    assert.equals("equal", resolve({ entry() }, { ignore_encoding = true })[1].status)
  end)

  it("keeps genuinely different content as modified even with both options on", function()
    local a = tmpfile("\239\187\191alpha\r\n")
    local b = tmpfile("beta\n")
    local out = resolve({
      { rel = "x.txt", status = "modified", abs_a = a, abs_b = b, verify = true },
    }, { ignore_newline = true, ignore_encoding = true })
    assert.equals("modified", out[1].status)
  end)
  it("collapses a CRLF split across read chunks with ignore_newline", function()
    -- 64 KiB is the read chunk size; put the CR last in the first chunk.
    local head = string.rep("x", 64 * 1024 - 1)
    local crlf = tmpfile(head .. "\r\ntail\r")
    local lf = tmpfile(head .. "\ntail\n")
    local out = resolve({
      { rel = "x.txt", status = "modified", abs_a = crlf, abs_b = lf, verify = true },
    }, { ignore_newline = true })
    assert.equals("equal", out[1].status)
  end)

  it("keeps a candidate modified when one side is a prefix of the other", function()
    local a = tmpfile(string.rep("y", 200 * 1024))
    local b = tmpfile(string.rep("y", 200 * 1024) .. "z")
    local out = resolve({
      { rel = "x.txt", status = "modified", abs_a = a, abs_b = b, verify = true },
    }, { ignore_newline = true })
    assert.equals("modified", out[1].status)
  end)

  it("lets editor callbacks run while comparing large LF vs CRLF files", function()
    -- 12 MB LF vs 18 MB CRLF, as in the reported stall.
    local lf = tmpfile(string.rep("1\n", 6000000))
    local crlf = tmpfile(string.rep("1\r\n", 6000000))
    local out
    local ticks, max_gap = 0, 0
    local last = vim.uv.hrtime()
    local function tick()
      local now = vim.uv.hrtime()
      max_gap = math.max(max_gap, (now - last) / 1e6)
      last = now
    end
    local timer = vim.uv.new_timer()
    timer:start(5, 5, function()
      vim.schedule(function()
        if not out then
          tick()
          ticks = ticks + 1
        end
      end)
    end)
    content.resolve({
      { rel = "log.txt", status = "modified", abs_a = lf, abs_b = crlf, verify = true },
    }, { ignore_newline = true }, function(r)
      tick()
      out = r
    end)
    vim.wait(30000, function()
      return out ~= nil
    end, 5)
    timer:stop()
    timer:close()
    os.remove(lf)
    os.remove(crlf)
    assert.equals("equal", out[1].status)
    -- Scheduled callbacks ran during the compare, and no single stretch of
    -- compare work held the main loop for long (the old gsub took ~700ms).
    assert.is_true(ticks > 1, "scheduled callbacks did not run before completion")
    assert.is_true(max_gap < 200, ("main loop blocked for %.0fms"):format(max_gap))
  end)
end)
