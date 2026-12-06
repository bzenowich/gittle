-- The three-way merge of one file: `xdiff/xmerge.c`.
--
-- Every conflict gittle writes comes out of here, whatever the command.  A
-- three-way merge is **two diffs against the base**, interleaved
-- (`xdl_do_merge`): an edit no edit on the other side comes near is taken;
-- two edits over overlapping base lines are a conflict unless they are the
-- identical edit.  The markers therefore delimit *a region of the base* both
-- sides rewrote, not "lines that differ".
--
-- Then two refinements (`level >= XDL_MERGE_ZEALOUS`): **refine** diffs the
-- two sides of each conflict against each other and keeps only what differs
-- (`xdl_refine_conflicts`); **simplify** swallows a gap of three lines or
-- fewer between two conflicts back into one (`xdl_simplify_non_conflicts`).
-- git's `merge-file` runs at `XDL_MERGE_ZEALOUS_ALNUM`, where a gap with no letter
-- or digit is swallowed whatever its length.
--
-- The diffs are gittle's `--minimal` engine, where git's merge uses the
-- default algorithm; the oracle passes `-Xdiff-algorithm=minimal` for that.
-- Cut: `--diff3`/`--zdiff3`, `--ours`/`--theirs`/`--union`, whitespace flags.
--
-- Indexing: region and edit line numbers are 0-based, as in the Nim and in
-- xdiff; the record arrays are 1-based Lua arrays, so line `i` of a side is
-- `recs[i + 1]`.  The region list itself is an ordinary 1-based array.

local diff = require "diff"

local byte, rep, concat = string.byte, string.rep, table.concat

local M = {}

---`DEFAULT_CONFLICT_MARKER_SIZE` in `xdiff.h`.
M.defaultMarkerSize = 7

---@alias MergeLevel "zealous"|"zealousAlnum"

---One decided stretch of the output in three coordinate systems: `i0` the
---base, `i1` ours, `i2` theirs.  `mode` is git's: 0 conflict, 1 ours,
---2 theirs, 3 both, 4 "refinement found the sides identical, emit nothing".
---@class MergeRegion
---@field mode integer
---@field i0 integer
---@field chg0 integer
---@field i1 integer
---@field chg1 integer
---@field i2 integer
---@field chg2 integer

-- Building the region list ------------------------------------------------------

---`xdl_append_merge`: a region starting at or before the end of the previous
---one is folded into it, and a fusion of different modes is a conflict.
local function append(regions, mode, i0, chg0, i1, chg1, i2, chg2)
  local last = regions[#regions]
  if last and (i1 <= last.i1 + last.chg1 or i2 <= last.i2 + last.chg2) then
    if mode ~= last.mode then last.mode = 0 end
    last.chg0 = i0 + chg0 - last.i0
    last.chg1 = i1 + chg1 - last.i1
    last.chg2 = i2 + chg2 - last.i2
  else
    regions[#regions + 1] = { mode = mode, i0 = i0, chg0 = chg0, i1 = i1, chg1 = chg1,
                              i2 = i2, chg2 = chg2 }
  end
end

---Are `count` lines of the two sides identical from (0-based) `i1` and `i2`?
local function sameLines(ours, theirs, i1, i2, count)
  for k = 0, count - 1 do
    if ours[i1 + k + 1] ~= theirs[i2 + k + 1] then return false end
  end
  return true
end

---`xdl_do_merge`'s first half: walk the two scripts over the base's line
---numbers and classify every edit, reporting each in the other side's
---coordinates too.
---@param d1 Records
---@param d2 Records
---@return MergeRegion[]
local function buildRegions(d1, d2)
  local result = {}
  local s1, s2 = 1, 1
  local n1, n2 = #d1.edits, #d2.edits
  while s1 <= n1 and s2 <= n2 do
    local e1, e2 = d1.edits[s1], d2.edits[s2]
    if e1.i1 + e1.c1 < e2.i1 then
      -- Wholly before the other side's next edit: nobody disagrees.
      append(result, 1, e1.i1, e1.c1, e1.i2, e1.c2, e2.i2 - e2.i1 + e1.i1, e1.c1)
      s1 = s1 + 1
    elseif e2.i1 + e2.c1 < e1.i1 then
      append(result, 2, e2.i1, e2.c1, e1.i2 - e1.i1 + e2.i1, e2.c1, e2.i2, e2.c2)
      s2 = s2 + 1
    else
      -- They touch.  Identical edits of identical base lines are agreement.
      if e1.i1 ~= e2.i1 or e1.c1 ~= e2.c1 or e1.c2 ~= e2.c2 or
         not sameLines(d1.b, d2.b, e1.i2, e2.i2, e1.c2) then
        -- The union of the two edits in all three coordinate systems; `off`
        -- and `ffo` are how far apart they start and end in the base.
        local off = e1.i1 - e2.i1
        local ffo = off + e1.c1 - e2.c1
        local i0, i1, i2 = e1.i1, e1.i2, e2.i2
        if off > 0 then i0 = i0 - off; i1 = i1 - off else i2 = i2 + off end
        local chg0 = e1.i1 + e1.c1 - i0
        local chg1 = e1.i2 + e1.c2 - i1
        local chg2 = e2.i2 + e2.c2 - i2
        if ffo < 0 then chg0 = chg0 - ffo; chg1 = chg1 - ffo else chg2 = chg2 + ffo end
        append(result, 0, i0, chg0, i1, chg1, i2, chg2)
      end
      -- Advance whichever side ends first, or both if they end together.
      local end1, end2 = e1.i1 + e1.c1, e2.i1 + e2.c1
      if end1 >= end2 then s2 = s2 + 1 end
      if end2 >= end1 then s1 = s1 + 1 end
    end
  end
  -- One script ran out; the rest of the other is uncontested.
  while s1 <= n1 do
    local e = d1.edits[s1]
    append(result, 1, e.i1, e.c1, e.i2, e.c2, e.i1 + #d2.b - #d2.a, e.c1)
    s1 = s1 + 1
  end
  while s2 <= n2 do
    local e = d2.edits[s2]
    append(result, 2, e.i1, e.c1, e.i1 + #d1.b - #d1.a, e.c1, e.i2, e.c2)
    s2 = s2 + 1
  end
  return result
end

-- The two refinements ---------------------------------------------------------

---`xdl_refine_conflicts`: diff the two sides of each conflict against each
---other and keep only what differs.  Base coordinates are not recomputed;
---only the cut diff3 styles read them.
---@param regions MergeRegion[]
---@return MergeRegion[]
local function refine(regions, ours, theirs)
  local out = {}
  for _, m in ipairs(regions) do
    if m.mode ~= 0 or m.chg1 == 0 or m.chg2 == 0 then
      out[#out + 1] = m
    else
      local d = diff.diffRecords(concat(ours, "", m.i1 + 1, m.i1 + m.chg1),
                                 concat(theirs, "", m.i2 + 1, m.i2 + m.chg2))
      if #d.edits == 0 then
        -- The two sides wrote the same thing by different routes.
        m.mode = 4
        out[#out + 1] = m
      else
        for k, e in ipairs(d.edits) do
          out[#out + 1] = { mode = 0,
                            i0 = k == 1 and m.i0 or 0, chg0 = k == 1 and m.chg0 or 0,
                            i1 = e.i1 + m.i1, chg1 = e.c1,
                            i2 = e.i2 + m.i2, chg2 = e.c2 }
        end
      end
    end
  end
  return out
end

---Does any of the lines (0-based `start`, `count` of them) hold a letter or
---digit?  What `XDL_MERGE_ZEALOUS_ALNUM` asks of a gap.
local function containsAlnum(lines, start, count)
  for i = start + 1, start + count do
    if lines[i]:find("[%w]") then return true end
  end
  return false
end

---`xdl_simplify_non_conflicts`: swallow a short gap between two conflicts.
local function simplify(regions, ours, alnum)
  local i = 1
  while i + 1 <= #regions do
    local r, nx = regions[i], regions[i + 1]
    local gapStart = r.i1 + r.chg1
    local gapEnd = nx.i1
    if r.mode ~= 0 or nx.mode ~= 0 or
       (gapEnd - gapStart > 3 and
        (not alnum or containsAlnum(ours, gapStart, gapEnd - gapStart))) then
      i = i + 1
    else
      r.chg1 = nx.i1 + nx.chg1 - r.i1
      r.chg2 = nx.i2 + nx.chg2 - r.i2
      table.remove(regions, i + 1)
    end
  end
end

-- Emitting -------------------------------------------------------------------

---Does a record end in CRLF?  1 or 0.
local function crlf(s) return (#s > 1 and byte(s, -2) == 13) and 1 or 0 end

---Does (0-based) line `i` end in CRLF?  1 yes, 0 no, -1 unknowable (no
---lines, or a single unterminated one).  Marker lines must end the way the
---file does.
local function isEolCrlf(recs, i)
  local n = #recs
  if n == 0 then return -1 end
  if i < n - 1 then return crlf(recs[i + 1]) end
  if byte(recs[i + 1], -1) == 10 then return crlf(recs[i + 1]) end
  if i == 0 then return -1 end
  return crlf(recs[i])
end

---`is_cr_needed`: the line before the conflict on each side, then the base's
---first line; "unknowable" keeps asking, hence `~= 0` and not `> 0`.
local function needsCr(ours, theirs, base, m)
  local n = isEolCrlf(ours, m.i1 ~= 0 and m.i1 - 1 or 0)
  if n ~= 0 then n = isEolCrlf(theirs, m.i2 ~= 0 and m.i2 - 1 or 0) end
  if n ~= 0 then n = isEolCrlf(base, 0) end
  return n > 0
end

---Concatenate records (0-based `start`), optionally terminating the last so
---a side without a final newline does not run into the marker after it.
local function copyRecs(recs, start, count, cr, addNl)
  if count < 1 then return "" end
  local s = concat(recs, "", start + 1, start + count)
  if addNl and (#s == 0 or byte(s, -1) ~= 10) then s = s .. (cr and "\r\n" or "\n") end
  return s
end

---One conflict marker line.
local function marker(ch, size, label, cr)
  local s = rep(ch, size)
  if #label > 0 then s = s .. " " .. label end
  return s .. (cr and "\r\n" or "\n")
end

---Three texts in, one text and a conflict count out.  `xdl_merge`.  A side
---that did not change the base short-circuits to the other side's bytes
---verbatim, which is what keeps an unchanged side byte-identical.
---@param base string
---@param ours string
---@param theirs string
---@param labelOurs? string
---@param labelTheirs? string
---@param markerSize? integer  default 7
---@param level? MergeLevel    default "zealous"
---@return string text, integer conflicts
function M.mergeText(base, ours, theirs, labelOurs, labelTheirs, markerSize, level)
  labelOurs, labelTheirs = labelOurs or "", labelTheirs or ""
  markerSize = markerSize or M.defaultMarkerSize
  local d1 = diff.diffRecords(base, ours)
  if #d1.edits == 0 then return theirs, 0 end
  local d2 = diff.diffRecords(base, theirs)
  if #d2.edits == 0 then return ours, 0 end

  local regions = buildRegions(d1, d2)
  regions = refine(regions, d1.b, d2.b)
  simplify(regions, d1.b, level == "zealousAlnum")

  local out, conflicts, i = {}, 0, 0
  for _, m in ipairs(regions) do
    if m.mode ~= 4 then
      out[#out + 1] = copyRecs(d1.b, i, m.i1 - i)   -- the uncontested run before
      if m.mode == 0 then
        conflicts = conflicts + 1
        local cr = needsCr(d1.b, d2.b, d1.a, m)
        out[#out + 1] = marker("<", markerSize, labelOurs, cr)
        out[#out + 1] = copyRecs(d1.b, m.i1, m.chg1, cr, true)
        out[#out + 1] = marker("=", markerSize, "", cr)
        out[#out + 1] = copyRecs(d2.b, m.i2, m.chg2, cr, true)
        out[#out + 1] = marker(">", markerSize, labelTheirs, cr)
      else
        -- Mode 3 only arises from `append` fusing a 1 and a 2, so ours needs
        -- a terminator before theirs begins.
        if m.mode % 2 == 1 then
          out[#out + 1] = copyRecs(d1.b, m.i1, m.chg1, needsCr(d1.b, d2.b, d1.a, m),
                                   m.mode >= 2)
        end
        if m.mode >= 2 then out[#out + 1] = copyRecs(d2.b, m.i2, m.chg2) end
      end
      i = m.i1 + m.chg1
    end
  end
  out[#out + 1] = copyRecs(d1.b, i, #d1.b - i)
  return concat(out), conflicts
end

return M
