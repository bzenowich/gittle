-- The diff engine: `diff(1)`, and the hunks that come out of it.
--
-- gittle asks the system's `diff` for the edit script and does the rest
-- itself (docs/minimize.md §5):
--
--     diff -a -d -U0 <old> <new>
--
-- `-a` text whatever the bytes, `-d` a *minimal* script (git's `--minimal`,
-- the one configuration gittle ever produced), `-U0` no context.  Only the
-- `@@ -a,b +c,d @@` lines are read back: each one *is* an edit.  Context,
-- hunk grouping and the `@@` function name are rebuilt here from the texts.
--
-- `-w` and `--ignore-cr-at-eol` are gittle's own normalisation
-- (`xutils.c:xdl_recmatch`): the rewritten lines are what `diff` sees, the
-- original lines are what is printed.  Under the exact mode the texts go to
-- `diff` unchanged, so a missing final newline is a difference, as in git.
--
-- Indexing in this port: line numbers in `Change`/`Edit` and the side
-- accessors are **0-based**, as in the Nim (they are arithmetic, not string
-- positions); `Records.a`/`.b` are ordinary 1-based Lua arrays, so record
-- `i` of the script is `recs[i + 1]`.  `Hunk.s1`/`.s2` are 1-based, as in `@@`.

local sys, util, str = require "sys", require "util", require "str"

local byte, sub, find, concat = string.byte, string.sub, string.find, table.concat
local min, max = math.min, math.max

local M = {}

---@alias WsMode "exact"|"ignoreCr"|"ignoreAll"

-- 1. Lines, whitespace -------------------------------------------------------

---The bytes two lines are compared *as*: `-w` drops every whitespace byte
---(`XDL_ISSPACE`), `--ignore-cr-at-eol` one trailing `\r`.
---@param line string
---@param ws WsMode
---@return string
local function normalize(line, ws)
  if ws == "exact" then return line end
  if ws == "ignoreCr" then
    if byte(line, -1) == 13 then return sub(line, 1, -2) end
    return line
  end
  return (line:gsub("[ \t\n\v\f\r]", ""))
end

---@class DiffSide
---@field text string
---@field lo integer[]   1-based start position of line k (array index k = line + 1)
---@field hi integer[]   1-based position one past the line's last byte (its newline, or #text+1)
---@field n integer      number of lines

---git's line splitting: a line ends at `\n` or at the end of the buffer, and
---the newline is not part of it -- so "\ No newline" is a property of the
---last line, not a line of its own.
---@return DiffSide
local function splitLines(text)
  local lo, hi, n = {}, {}, 0
  local i, len = 1, #text
  while i <= len do
    local e = find(text, "\n", i, true) or len + 1
    n = n + 1
    lo[n], hi[n] = i, e
    i = e + 1
  end
  return { text = text, lo = lo, hi = hi, n = n }
end

---Line `i` (0-based) of a side, newline excluded.
local function line(s, i) return sub(s.text, s.lo[i + 1], s.hi[i + 1] - 1) end

-- 2. The edit script, from diff(1) --------------------------------------------

---@class Edit
---@field i1 integer  0-based first old line
---@field i2 integer  0-based first new line
---@field c1 integer  old lines removed
---@field c2 integer  new lines added

---The bytes `diff` compares for one side.
local function forDiff(s, ws)
  if ws == "exact" then return s.text end
  local parts = {}
  for i = 0, s.n - 1 do parts[i + 1] = normalize(line(s, i), ws) .. "\n" end
  return concat(parts)
end

local tmpSeq = 0

---A new, empty, private temporary file (Nim's `createTempFile`); its path.
local function tempFile(suffix)
  local dir = os.getenv("TMPDIR")
  if not dir or dir == "" then dir = "/tmp" end
  while true do
    tmpSeq = tmpSeq + 1
    local p = string.format("%s/gittle-%d-%d-%06d%s", dir, sys.getpid(), tmpSeq,
                            math.random(0, 999999), suffix)
    local fd, e = sys.open(p, sys.O_WRONLY + sys.O_CREAT + sys.O_EXCL, 384)
    if fd then sys.close(fd); return p end
    util.failIf(e ~= sys.EEXIST, "cannot create a temporary file in " .. dir ..
                ": " .. sys.strerror(e))
  end
end

---Parse `A,B` (or `A`) of a hunk header into a 0-based start and a count.
---A count of zero moves the meaning of the start by one: `-5,0` is "after
---old line 5", so the 0-based index is 5 itself, where `-5,2` means 4.
local function parseRange(spec)
  local comma = find(spec, ",", 1, true)
  local count = comma and tonumber(sub(spec, comma + 1)) or 1
  local start = tonumber(comma and sub(spec, 1, comma - 1) or spec)
  return start - (count == 0 and 0 or 1), count
end

---Run `diff -U0` over the two sides and read its hunk headers.
---@return Edit[]
local function externalDiff(a, b, ws)
  local pa = tempFile(".old")
  local pb = tempFile(".new")
  local changes = util.finally(function()
    sys.writeFile(pa, forDiff(a, ws))
    sys.writeFile(pb, forDiff(b, ws))
    local output, status = sys.capture({ "diff", "-a", "-d", "-U0", pa, pb })
    util.failIf(status > 1, "diff failed: " .. str.strip(output))
    local changes = {}
    for hl in str.lines(output) do
      if sub(hl, 1, 4) == "@@ -" then
        local f = str.split(hl, " ")
        local ch = {}
        ch.i1, ch.c1 = parseRange(sub(f[2], 2))
        ch.i2, ch.c2 = parseRange(sub(f[3], 2))
        changes[#changes + 1] = ch
      end
    end
    return changes
  end, function() sys.unlink(pa); sys.unlink(pb) end)
  return changes --[[@as Edit[] ]]
end

-- 3. Hunks: context, grouping, and the function name ---------------------------

---@alias DiffLineKind "context"|"delete"|"add"

---@class DiffLine
---@field kind DiffLineKind
---@field text string
---@field noNewline boolean  this was the last line and had no terminator

---@class Hunk
---@field s1 integer  one-based starts and counts, as in `@@`
---@field c1 integer
---@field s2 integer
---@field c2 integer
---@field funcName string
---@field lines DiffLine[]

---@class DiffResult
---@field hunks Hunk[]
---@field added integer
---@field deleted integer

---git's default "what does a hunk header name" test (`xemit.c:def_ff`): a
---line starting in column one with a letter, `_` or `$`.
local function isFuncLine(s, i)
  local lo = s.lo[i + 1]
  if lo >= s.hi[i + 1] then return false end
  local c = byte(s.text, lo)
  return (c >= 97 and c <= 122) or (c >= 65 and c <= 90) or c == 95 or c == 36
end

---How many leading bytes of `s` are complete, valid UTF-8 characters, by
---git's validator (`utf8.c:pick_one_utf8_char`): overlongs, surrogates,
---U+FFFE/U+FFFF and anything above U+10FFFF are rejected too.
local function validUtf8Prefix(s)
  local i, n = 1, #s
  local function cont(k) local b = byte(s, k); return b and b >= 0x80 and b < 0xC0 end
  while i <= n do
    local c0 = byte(s, i)
    local len
    if c0 < 0x80 then
      len = 1
    elseif c0 >= 0xC0 and c0 < 0xE0 then
      if i + 1 > n or not cont(i + 1) or c0 < 0xC2 then return i - 1 end
      len = 2
    elseif c0 >= 0xE0 and c0 < 0xF0 then
      local c1, c2 = byte(s, i + 1), byte(s, i + 2)
      if i + 2 > n or not cont(i + 1) or not cont(i + 2) or
         (c0 == 0xE0 and c1 < 0xA0) or (c0 == 0xED and c1 >= 0xA0) or
         (c0 == 0xEF and c1 == 0xBF and (c2 == 0xBE or c2 == 0xBF)) then
        return i - 1
      end
      len = 3
    elseif c0 >= 0xF0 and c0 < 0xF8 then
      local c1 = byte(s, i + 1)
      if i + 3 > n or not cont(i + 1) or not cont(i + 2) or not cont(i + 3) or
         (c0 == 0xF0 and c1 < 0x90) or (c0 == 0xF4 and c1 > 0x8F) or c0 > 0xF4 then
        return i - 1
      end
      len = 4
    else
      return i - 1
    end
    i = i + len
  end
  return n
end

---The name on the `@@` line: at most 80 bytes, right-trimmed
---(`xemit.c:def_ff`), then cut back to the last complete UTF-8 character
---(`diff.c:sane_truncate_line`).
local function funcLineText(s, i)
  local lo = s.lo[i + 1]
  local e = min(s.hi[i + 1], lo + 80)          -- exclusive end
  while e > lo and find(sub(s.text, e - 1, e - 1), "^[ \t\n\v\f\r]") do e = e - 1 end
  local raw = sub(s.text, lo, e - 1)
  return sub(raw, 1, validUtf8Prefix(raw))
end

---One output line, marking the last line of a side with no final newline.
---@return DiffLine
local function emitLine(s, i, kind, noNlAtEof)
  return { kind = kind, text = line(s, i), noNewline = noNlAtEof and i == s.n - 1 }
end

---How many bytes to cut off the end of both buffers before diffing at -U0
---(`xdiff-interface.c:trim_common_tail`): whole 1 KiB blocks, then forward to
---a line boundary.  It changes the answer -- a smaller box can settle on a
---different minimal script -- which is the only reason it is here.
local function trimCommonTail(a, b)
  local blk = 1024
  local la, lb = #a, #b
  local smaller = min(la, lb)
  local trimmed = 0
  while blk + trimmed <= smaller and
        sub(a, la - trimmed - blk + 1, la - trimmed) ==
        sub(b, lb - trimmed - blk + 1, lb - trimmed) do
    trimmed = trimmed + blk
  end
  local recovered = 0
  while recovered < trimmed do
    local c = byte(a, la - trimmed + recovered + 1)
    recovered = recovered + 1
    if c == 10 then break end
  end
  return trimmed - recovered
end

---Split, diff, and say whether either side lacked a final newline.
---@return DiffSide a, DiffSide b, Edit[] changes, boolean noNl1, boolean noNl2
local function runDiff(old, new, ws, ctxLen)
  if ctxLen == 0 then
    local cut = trimCommonTail(old, new)
    if cut > 0 then
      old = sub(old, 1, #old - cut)
      new = sub(new, 1, #new - cut)
    end
  end
  local a, b = splitLines(old), splitLines(new)
  local changes = externalDiff(a, b, ws)
  return a, b, changes, #old > 0 and byte(old, -1) ~= 10, #new > 0 and byte(new, -1) ~= 10
end

---The whole engine: two blobs in, hunks out.
---@param oldText string
---@param newText string
---@param ctxLen? integer  default 3
---@param ws? WsMode       default "exact"
---@return DiffResult
function M.diffText(oldText, newText, ctxLen, ws)
  ctxLen = ctxLen or 3
  local a, b, changes, noNl1, noNl2 = runDiff(oldText, newText, ws or "exact", ctxLen)
  local res = { hunks = {}, added = 0, deleted = 0 }
  for _, ch in ipairs(changes) do
    res.deleted = res.deleted + ch.c1
    res.added = res.added + ch.c2
  end

  local funcName, funcPrev = "", -1
  local k, nch = 1, #changes
  while k <= nch do
    -- Everything within twice the context of the previous change shares a
    -- hunk (`xemit.c:xdl_get_hunk`).
    local last = k
    while last + 1 <= nch and
          changes[last + 1].i1 - (changes[last].i1 + changes[last].c1) <= 2 * ctxLen do
      last = last + 1
    end
    local first, final = changes[k], changes[last]
    local s1 = max(first.i1 - ctxLen, 0)
    local s2 = max(first.i2 - ctxLen, 0)
    local lctx = min(ctxLen, min(a.n - (final.i1 + final.c1), b.n - (final.i2 + final.c2)))
    local e1 = final.i1 + final.c1 + lctx
    local e2 = final.i2 + final.c2 + lctx

    -- The nearest preceding definition-looking line of the *old* file,
    -- searched back only as far as the previous hunk looked.
    local i = s1 - 1
    while i >= 0 and i < a.n and i ~= funcPrev do
      if isFuncLine(a, i) then funcName = funcLineText(a, i); break end
      i = i - 1
    end
    funcPrev = s1 - 1

    local lines = {}
    local h = { s1 = s1 + 1, c1 = e1 - s1, s2 = s2 + 1, c2 = e2 - s2,
                funcName = funcName, lines = lines }
    local p2 = s2
    for j = k, last do
      local ch = changes[j]
      while p2 < ch.i2 do
        lines[#lines + 1] = emitLine(b, p2, "context", noNl2)
        p2 = p2 + 1
      end
      for x = ch.i1, ch.i1 + ch.c1 - 1 do lines[#lines + 1] = emitLine(a, x, "delete", noNl1) end
      for x = ch.i2, ch.i2 + ch.c2 - 1 do lines[#lines + 1] = emitLine(b, x, "add", noNl2) end
      p2 = ch.i2 + ch.c2
    end
    while p2 < e2 do
      lines[#lines + 1] = emitLine(b, p2, "context", noNl2)
      p2 = p2 + 1
    end
    res.hunks[#res.hunks + 1] = h
    k = last + 1
  end
  return res
end

---Line counts only, for `--stat` and `--numstat`: the same script, so the
---same counts, without the context.
---@param ws? WsMode
---@return integer added, integer deleted
function M.diffCounts(oldText, newText, ws)
  local _, _, changes = runDiff(oldText, newText, ws or "exact", 3)
  local added, deleted = 0, 0
  for _, ch in ipairs(changes) do
    added = added + ch.c2
    deleted = deleted + ch.c1
  end
  return added, deleted
end

-- 6. The ungrouped script, for the three-way merge ----------------------------

---@class Records
---@field a string[]   the old file's lines, terminators included (1-based array)
---@field b string[]   the new file's
---@field edits Edit[] 0-based line numbers: record `i` is `a[i + 1]`

---The lines of a side as records, terminator included: the merge builds its
---output by concatenating these (`xmerge.c:xdl_recs_copy`).
local function records(s)
  local r, len = {}, #s.text
  for i = 1, s.n do r[i] = sub(s.text, s.lo[i], min(s.hi[i], len)) end
  return r
end

---The engine again, stopping one stage earlier than `diffText`.
---@return Records
function M.diffRecords(oldText, newText)
  local a, b, changes = runDiff(oldText, newText, "exact", 3)
  return { a = records(a), b = records(b), edits = changes }
end

return M
