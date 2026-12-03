-- The index: `$GIT_DIR/index`, the `DIRC` format.
--
-- A flat list of every path, sorted by (path bytes, stage), each with the
-- object ID it stages and a copy of the file's `stat` data.  It is the
-- staging area, a cache (the stat data lets `status` skip reading files), and
-- the merge scratchpad (a conflict is up to three entries at stages 1-3).
--
--     12 bytes    "DIRC", a version (2, 3 or 4), and the entry count
--     entries     sorted by (path bytes, stage)
--     extensions  a 4-byte signature, a 4-byte length, and that many bytes
--     20 bytes    SHA-1 of everything above
--
-- An entry is ten big-endian uint32 stat fields, the 20-byte ID, a 16-bit
-- flags word (assume-valid, extended, stage, name length), a second flags
-- word in v3+ when the extended bit is set, then the path NUL-padded to a
-- multiple of eight.  v4 prefix-compresses each path against the previous one
-- and drops the padding.  gittle **reads 2, 3 and 4** and **writes 2, or 3
-- when an entry needs extended flags** -- git's own rule.  R1: git reads this
-- file, so it is written byte-exactly.
--
-- Two things this file exists to get right:
--
-- * **A zeroed checksum is valid** (`index.skipHash` writes one).
-- * **Racily clean entries**: an entry whose mtime is not older than the
--   index file gets its size smudged to 0 on write, forcing the next reader to
--   compare content (`read-cache.c:ce_smudge_racily_clean_entry`).
--
-- Lua shapes: the file is read once as a string and decoded through an FFI
-- `const uint8_t *` cast of it -- no per-field substrings.  An entry is a
-- table with the Nim field names (DESIGN.md §1); stat fields are numbers in
-- [0, 2^32).  `find` returns a **1-based** position or nil.

local ffi, bit, sys, util = require "ffi", require "bit", require "sys", require "util"
local sha1, oidm, objects = require "sha1", require "oid", require "objects"
local band, bor, bnot, rshift, lshift = bit.band, bit.bor, bit.bnot, bit.rshift, bit.lshift
local sub, find, char, concat = string.sub, string.find, string.char, table.concat
local fail, failIf = util.fail, util.failIf

local M = {}

local flagExtended, flagStageMask, flagNameMask = 0x4000, 0x3000, 0x0FFF
local TWO32 = 4294967296

---@class IndexEntry
---@field ctimeSec integer
---@field ctimeNsec integer
---@field mtimeSec integer
---@field mtimeNsec integer
---@field dev integer
---@field ino integer
---@field mode integer
---@field uid integer
---@field gid integer
---@field size integer
---@field oid Oid
---@field flags integer     assume-valid, extended, stage, and the name length
---@field extFlags integer  v3+: skip-worktree, intent-to-add
---@field path string

---@class Index
---@field entries IndexEntry[]
---@field version integer       the version it was read as; writing decides afresh
---@field timestampSec integer  the index file's own mtime; 0 when there was none
---@field path string           where it was read from, and where it is written

---A zeroed entry (Nim's `IndexEntry(path: …, mode: …, oid: …)`).  Every field
---not given is 0, and the ID is the null ID.
---@param path string
---@param mode? integer
---@param o? Oid
---@return IndexEntry
function M.newEntry(path, mode, o)
  return { ctimeSec = 0, ctimeNsec = 0, mtimeSec = 0, mtimeNsec = 0, dev = 0,
           ino = 0, mode = mode or 0, uid = 0, gid = 0, size = 0,
           oid = o or oidm.null, flags = 0, extFlags = 0, path = path }
end

---A shallow copy of an entry (Nim copies objects on assignment).
---@param e IndexEntry
---@return IndexEntry
function M.copyEntry(e)
  local c = {}
  for k, v in pairs(e) do c[k] = v end
  return c
end

---An empty index (Nim's `Index(path: …, version: 2)`).
---@param path? string
---@param version? integer
---@return Index
function M.newIndex(path, version)
  return { entries = {}, version = version or 0, timestampSec = 0, path = path or "" }
end

---The merge stage, 0..3.
---@param e IndexEntry
---@return integer
function M.stage(e) return rshift(band(e.flags or 0, flagStageMask), 12) end
local stage = M.stage

---The same order as a strict less-than, for `util.sortStable`.
---@param a IndexEntry
---@param b IndexEntry
function M.entryLess(a, b)
  if a.path ~= b.path then return a.path < b.path end
  return stage(a) < stage(b)
end
local entryLess = M.entryLess

-- ---------------------------------------------------------------------------
-- Reading
-- ---------------------------------------------------------------------------

---The whole file: header, entries, then the extensions, of which only ones
---gittle understands may be *required*.  An empty string is an empty index.
---@param data string
---@param path string
---@return Index
function M.parseIndex(data, path)
  local idx = M.newIndex(path)
  local len = #data
  if len == 0 then return idx end
  failIf(len < 12 + 20, "index file is too short")
  failIf(sub(data, 1, 4) ~= "DIRC", "not an index file (bad signature): " .. path)
  -- `p` aliases the string's bytes; `data` stays referenced for the whole
  -- function, so the pointer stays valid.  Offsets below are 0-based.
  local p = ffi.cast("const uint8_t *", data)
  local function u32(o)
    failIf(o + 4 > len, "index file is truncated")
    return p[o] * 16777216 + p[o + 1] * 65536 + p[o + 2] * 256 + p[o + 3]
  end
  local version = u32(4)
  idx.version = version
  failIf(version < 2 or version > 4,
         "unsupported index version " .. version .. " in " .. path)
  local count = u32(8)
  local entries = idx.entries
  local pos = 12
  local prev = ""
  for k = 1, count do
    local start = pos
    failIf(pos + 62 > len, "index file is truncated")
    local e = {
      ctimeSec = u32(pos), ctimeNsec = u32(pos + 4),
      mtimeSec = u32(pos + 8), mtimeNsec = u32(pos + 12),
      dev = u32(pos + 16), ino = u32(pos + 20), mode = u32(pos + 24),
      uid = u32(pos + 28), gid = u32(pos + 32), size = u32(pos + 36),
      oid = sub(data, pos + 41, pos + 60),
      flags = p[pos + 60] * 256 + p[pos + 61], extFlags = 0, path = "",
    }
    pos = pos + 62
    if band(e.flags, flagExtended) ~= 0 then
      failIf(version < 3, "extended flags in a version 2 index")
      failIf(pos + 2 > len, "index file is truncated")
      e.extFlags = p[pos] * 256 + p[pos + 1]
      pos = pos + 2
    end
    if version >= 4 then
      -- The previous path minus `strip` trailing bytes, plus a NUL-terminated
      -- suffix; no padding.  `strip` is the OFS_DELTA varint: each
      -- continuation adds one, so no value has two spellings.
      failIf(pos + 1 > len, "index file is truncated")
      local b = p[pos]; pos = pos + 1
      local strip = band(b, 0x7F)
      while band(b, 0x80) ~= 0 do
        failIf(pos + 1 > len, "index file is truncated")
        b = p[pos]; pos = pos + 1
        strip = (strip + 1) * 128 + band(b, 0x7F)
      end
      failIf(strip > #prev, "index v4 path prefix is longer than the previous path")
      local nul = find(data, "\0", pos + 1, true)       -- 1-based
      failIf(not nul, "unterminated path in index")
      e.path = sub(prev, 1, #prev - strip) .. sub(data, pos + 1, nul - 1)
      pos = nul                                         -- 0-based, past the NUL
    else
      -- The name length in the flags is only a consistency check (0xFFF
      -- means "long, find the NUL").
      local nul = find(data, "\0", pos + 1, true)
      failIf(not nul, "unterminated path in index")
      ---@cast nul integer
      e.path = sub(data, pos + 1, nul - 1)
      local declared = band(e.flags, flagNameMask)
      failIf(declared ~= flagNameMask and declared ~= #e.path,
             "index entry name length disagrees with the path")
      -- NUL padding to a multiple of eight from the entry's start.
      local nul0 = nul - 1
      pos = start + band((nul0 - start) + 8, bnot(7))
    end
    prev = e.path
    entries[k] = e
  end

  -- Extensions, checked *before* the entries are validated: a split index has
  -- empty paths, and `link` is the better explanation.  Uppercase signatures
  -- are optional caches (R3), skipped and dropped on write; lowercase ones are
  -- required, and gittle understands none of them.
  local endAt = len - 20
  while pos + 8 <= endAt do
    local sig = sub(data, pos + 1, pos + 4)
    local size = u32(pos + 4)
    pos = pos + 8
    failIf(pos + size > endAt, "index extension '" .. sig .. "' overruns the file")
    local c = p[pos - 8]
    if not (c >= 65 and c <= 90) then
      if sig == "link" then
        fail("this index is split; undo it with 'git update-index --no-split-index'")
      elseif sig == "sdir" then
        fail("this index uses sparse directory entries; expand it with " ..
             "'git sparse-checkout disable'")
      else
        fail("unknown required index extension '" .. sig .. "'")
      end
    end
    pos = pos + size
  end
  for i = 1, #entries do failIf(#entries[i].path == 0, "empty path in index: " .. path) end

  -- The trailing checksum, which `index.skipHash` legitimately zeroes.
  local trailer = sub(data, len - 19)
  if trailer ~= oidm.null then
    local c = sha1.new()
    c:updatePtr(p, len - 20)
    failIf(c:finish() ~= trailer, "index checksum mismatch in " .. path)
  end
  return idx
end

---Read the index file, or an empty v2 index when there is none, and remember
---its mtime for the racy-git check.
---@param path string
---@return Index
function M.readIndex(path)
  if not sys.fileExists(path) then return M.newIndex(path, 2) end
  local idx = M.parseIndex(util.readWholeFile(path), path)
  local st = sys.stat(path)
  idx.timestampSec = st and st.mtime or 0
  return idx
end

-- ---------------------------------------------------------------------------
-- Writing
-- ---------------------------------------------------------------------------

local be32 = util.be32

local pads = { "\0", "\0\0", "\0\0\0", "\0\0\0\0", "\0\0\0\0\0", "\0\0\0\0\0\0",
               "\0\0\0\0\0\0\0", "\0\0\0\0\0\0\0\0" }

---The bytes of the index, byte-exact (R1).  Entries are sorted into a copy
---rather than in place, so asking for the bytes never reorders the caller's
---index.  No extensions are written: each is a cache (R3).
---@param idx Index
---@return string
function M.serializeIndex(idx)
  local entries = {}
  for i = 1, #idx.entries do entries[i] = idx.entries[i] end
  util.sortStable(entries, entryLess)
  local version = 2
  for i = 1, #entries do
    if (entries[i].extFlags or 0) ~= 0 then version = 3; break end
  end
  local ts = idx.timestampSec or 0

  local out = { "DIRC", be32(version), be32(#entries) }
  local n = 3
  for i = 1, #entries do
    local e = entries[i]
    local size = e.size or 0
    -- smudgeRacy: an entry the stat cannot settle gets size 0.
    if ts ~= 0 and (e.mtimeSec or 0) >= ts then size = 0 end
    local ext = e.extFlags or 0
    local plen = #e.path
    local flags = band(e.flags or 0, bnot(bor(flagExtended, flagNameMask)))
    flags = bor(flags, plen < flagNameMask and plen or flagNameMask)
    if version >= 3 and ext ~= 0 then flags = bor(flags, flagExtended) end
    local hdr = 62
    local fl = char(band(rshift(flags, 8), 0xFF), band(flags, 0xFF))
    if version >= 3 and ext ~= 0 then
      fl = fl .. char(band(rshift(ext, 8), 0xFF), band(ext, 0xFF))
      hdr = 64
    end
    out[n + 1] = be32(e.ctimeSec or 0) .. be32(e.ctimeNsec or 0) ..
                 be32(e.mtimeSec or 0) .. be32(e.mtimeNsec or 0) ..
                 be32(e.dev or 0) .. be32(e.ino or 0) .. be32(e.mode or 0) ..
                 be32(e.uid or 0) .. be32(e.gid or 0) .. be32(size)
    out[n + 2] = e.oid
    out[n + 3] = fl
    out[n + 4] = e.path
    -- At least one NUL, then padding to a multiple of eight from the start.
    out[n + 5] = pads[8 - (hdr + plen) % 8]
    n = n + 5
  end
  local body = concat(out)
  return body .. sha1.digest(body)
end

---Write through `index.lock` plus `rename`: a reader never sees a half-written
---index, and a crash leaves the old one intact.
---@param idx Index
function M.writeIndex(idx)
  local data = M.serializeIndex(idx)
  local lockPath = idx.path .. ".lock"
  local fd, err = sys.open(lockPath, bit.bor(sys.O_WRONLY, sys.O_CREAT, sys.O_EXCL), 438)
  if not fd then
    if err == sys.EEXIST then
      fail("cannot lock the index: " .. lockPath ..
           " exists -- another process holds it, or one crashed and left it")
    end
    fail("cannot lock the index: " .. sys.strerror(err))
  end
  ---@cast fd integer
  local ok = sys.write(fd, data)
  sys.close(fd)
  local renamed, rerr = false, nil
  if ok then renamed, rerr = sys.rename(lockPath, idx.path) end
  if not renamed then
    sys.unlink(lockPath)
    fail("cannot write the index '" .. idx.path .. "': " .. (rerr or sys.strerror()))
  end
end

-- ---------------------------------------------------------------------------
-- Lookup and mutation
-- ---------------------------------------------------------------------------

---The **1-based** position of an entry, or nil.  Binary search.
---@param idx Index
---@param p string
---@param stg? integer  default 0
---@return integer?
function M.find(idx, p, stg)
  stg = stg or 0
  local entries = idx.entries
  local lo, hi = 1, #entries + 1
  while lo < hi do
    local mid = rshift(lo + hi, 1)
    local e = entries[mid]
    local ep = e.path
    local less
    if ep ~= p then less = ep < p
    else
      local s = stage(e)
      if s == stg then return mid end
      less = s < stg
    end
    if less then lo = mid + 1 else hi = mid end
  end
  return nil
end

---Is the path in the index at *any* stage?  A conflicted path has no stage 0.
---@param idx Index
---@param p string
---@return boolean
function M.isTracked(idx, p)
  for s = 0, 3 do
    if M.find(idx, p, s) then return true end
  end
  return false
end

---Remove every stage of `p`.  Returns whether anything was there.
---@param idx Index
---@param p string
---@return boolean
function M.removePath(idx, p)
  local entries = idx.entries
  local n, k, found = #entries, 0, false
  for i = 1, n do
    local e = entries[i]
    if e.path ~= p then k = k + 1; entries[k] = e else found = true end
  end
  for i = k + 1, n do entries[i] = nil end
  return found
end

---Move an entry to a merge stage, preserving the other flag bits.
---@param e IndexEntry
---@param stg integer
function M.setStage(e, stg)
  e.flags = bor(band(e.flags or 0, bnot(flagStageMask)), lshift(stg, 12))
end

---Insert the stages of one conflicted path together (`addEntry` would
---replace the stage just written).
---@param idx Index
---@param list IndexEntry[]
function M.addUnmerged(idx, list)
  if #list == 0 then return end
  M.removePath(idx, list[1].path)
  for i = 1, #list do idx.entries[#idx.entries + 1] = list[i] end
  util.sortStable(idx.entries, entryLess)
end

---Insert or replace, keeping the list sorted.  Adding an entry replaces every
---stage of its path, which is how resolving a conflict works.
---
---Lua differs in mechanism, not result: Nim appended and re-sorted on every
---call; here, when the list is already sorted (it nearly always is), the
---entry goes straight to its binary-search position.
---@param idx Index
---@param e IndexEntry
function M.addEntry(idx, e)
  local entries = idx.entries
  local n, k, sorted = #entries, 0, true
  local p = e.path
  for i = 1, n do
    local x = entries[i]
    if x.path ~= p then
      if k > 0 and entryLess(x, entries[k]) then sorted = false end
      k = k + 1; entries[k] = x
    end
  end
  for i = k + 1, n do entries[i] = nil end
  if not sorted then
    entries[k + 1] = e
    util.sortStable(entries, entryLess)
    return
  end
  local lo, hi = 1, k + 1
  while lo < hi do
    local mid = rshift(lo + hi, 1)
    if entryLess(e, entries[mid]) then hi = mid else lo = mid + 1 end
  end
  table.insert(entries, lo, e)
end

-- ---------------------------------------------------------------------------
-- The working tree
-- ---------------------------------------------------------------------------

---git records exactly three modes for a file: symlink, executable, regular.
---@param st Stat
---@return integer
function M.modeForFile(st)
  if sys.isLinkMode(st.mode) then return objects.modeSymlink end
  if band(st.mode, 73) ~= 0 then return objects.modeExecutable end   -- 0o111
  return objects.modeRegular
end
local modeForFile = M.modeForFile

---`lstat`: the stat table, or nil when the path is absent (an ordinary answer).
---@param p string
---@return Stat?
function M.statPath(p) return (sys.lstat(p)) end

---Copy stat data into an entry, truncated to 32 bits as git stores it.
---@param e IndexEntry
---@param st Stat
function M.fillStat(e, st)
  e.ctimeSec = st.ctime % TWO32
  e.ctimeNsec = st.ctimeNsec % TWO32
  e.mtimeSec = st.mtime % TWO32
  e.mtimeNsec = st.mtimeNsec % TWO32
  e.dev = st.dev % TWO32
  e.ino = st.ino % TWO32
  e.uid = st.uid % TWO32
  e.gid = st.gid % TWO32
  e.size = st.size % TWO32
  e.mode = modeForFile(st)
end

---Does the stat data say this file is unchanged?  Size, mtime and the
---recorded mode only: ctime, dev and ino move without the content changing.
---@param e IndexEntry
---@param st Stat
---@return boolean
function M.statMatches(e, st)
  return e.size == st.size % TWO32 and
    e.mtimeSec == st.mtime % TWO32 and
    e.mtimeNsec == st.mtimeNsec % TWO32 and
    e.mode == modeForFile(st)
end

---The bytes git would hash for this path: a symlink's *target*.
---@param p string
---@param st Stat
---@return string
function M.readWorkingFile(p, st)
  if sys.isLinkMode(st.mode) then
    local t = sys.readlink(p)
    if not t then fail("cannot read symlink '" .. p .. "'") end
    return t --[[@as string]]
  end
  return util.readWholeFile(p)
end

return M
