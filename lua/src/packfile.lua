-- Packfiles: `.idx` v2 lookup, `.pack` object reading, and delta application.
--
-- A pack is how git stores almost every object (the repository next door
-- keeps 420,111 of its 420,113 in one 322 MiB pack), so reading one is the
-- ordinary case, not an optimisation.  `src/packfile.nim` has the long-form
-- description of both files; the short one:
--
--     .pack   "PACK", version, count; the objects back to back; SHA-1 trailer
--     .idx    "\377tOc", 2; 256-entry fan-out; N sorted IDs; N CRC32s;
--             N 31-bit offsets (top bit: index into the 64-bit table);
--             the 64-bit offsets; pack checksum; index checksum
--
-- The fan-out entry for byte `b` counts the objects whose first byte is
-- <= `b`, so a lookup starts already narrowed to 1/256th of the table.
--
-- Three varints that look alike and are not interchangeable: the object
-- header's size (4 bits in the first byte, then 7 per byte, little-endian),
-- the ofs-delta distance (7 bits per byte, big-endian, +1 per continuation so
-- no value has two spellings), and the delta header's sizes (plain 7-bit
-- little-endian, `patch-delta.c`).
--
-- Lua shape: both files are `mmap`ed (`sys.mmap`) and read through
-- `const uint8_t *`; nothing in them becomes a Lua string unless it is an
-- object being returned.  The ID table is binary-searched in place with
-- `memcmp` against the 20-byte Oid string.  Big-endian fields are assembled
-- with plain arithmetic (a double holds a uint32 exactly, `bit` would sign
-- it).  A delta is inflated into zlib's reusable buffer, applied into a
-- reusable FFI result buffer, and becomes a Lua string once, at the end.
--
-- **Index positions** (`find`, `oidAt`, `offsetAt`) are **0-based**, as in
-- the file and the Nim; pack offsets are 0-based byte offsets (data, rule 9).
--
-- **PackEntry** (Nim's header record) is five return values:
-- `kind, size, dataAt, baseOffset, baseOid` -- `size` is the *stored* size
-- (a delta's own length), `baseOffset` is set for an ofs-delta and `baseOid`
-- for a ref-delta, the other being nil.
--
-- **Resolvers** (Nim's `findExternal: proc (o: Oid): GitObject`) are Lua
-- functions `fn(oid) -> kind, data`; returning nil (or "bad") means absent.

local ffi, bit, sys, util = require "ffi", require "bit", require "sys", require "util"
local oidm, objects, zlib = require "oid", require "objects", require "zlib"

local band, rshift, bor = bit.band, bit.rshift, bit.bor
local byte, char, floor, concat = string.byte, string.char, math.floor, table.concat
local memcmp = sys.memcmp
local fail, failIf = util.fail, util.failIf
local inflateExactBuf = zlib.inflateExactBuf
local packTypes = objects.packTypes
local ffistring, fficopy, cast = ffi.string, ffi.copy, ffi.cast

local M = {}

local FANOUT_AT = 8
local FANOUT_BYTES = 256 * 4
local PACK_HEADER_LEN = 12
local TRAILER_LEN = 20
local MAX_DELTA_DEPTH = 200 -- a guard against a cycle; git's pack.depth is 50
local BASE_CACHE_LIMIT = 64 * 1024 * 1024
  -- Delta bases resolved on the way to an object, kept for the next one:
  -- adjacent objects share nearly all of their chain.  In-process only (R3).

---@class Pack
---@field packPath string
---@field idxPath string
---@field nObjects integer
---@field pack ffi.cdata*     const uint8_t *, the mapped .pack
---@field packLen integer
---@field idx ffi.cdata*      const uint8_t *, the mapped .idx
---@field idxLen integer
---@field oidsAt integer      byte offsets of the .idx tables
---@field crcAt integer
---@field ofsAt integer
---@field bigOfsAt integer
---@field byOffset table<integer, integer>?  pack offset -> index, on demand
---@field cacheKind table<integer, string>   the base cache, by pack offset
---@field cacheData table<integer, string>
---@field cacheOrder integer[]  FIFO of cached offsets, `cacheHead`..`cacheTail`
---@field cacheHead integer
---@field cacheTail integer
---@field cacheBytes integer
---@field unmapPack function?
---@field unmapIdx function?

-- -- big-endian readers --------------------------------------------------------

---A big-endian uint32 of mapped memory, as a non-negative number.
local function be32(b, at)
  return b[at] * 16777216 + b[at + 1] * 65536 + b[at + 2] * 256 + b[at + 3]
end

-- -- opening -------------------------------------------------------------------

---Unmap both files; safe to call twice.
---@param p Pack
function M.close(p)
  if p.unmapPack then p.unmapPack(); p.unmapPack = nil end
  if p.unmapIdx then p.unmapIdx(); p.unmapIdx = nil end
end

---Open a pack by its `.idx` path; the `.pack` beside it must exist.
---@param idxPath string
---@return Pack
function M.openPack(idxPath)
  local packPath = idxPath:sub(1, #idxPath - 4) .. ".pack"
  failIf(not sys.fileExists(packPath), "no packfile for index " .. idxPath)
  local idx, idxLen, unmapIdx = sys.mmap(idxPath)
  failIf(idx == nil, "cannot open '" .. idxPath .. "'")
  ---@cast idx ffi.cdata*
  local p = { idxPath = idxPath, packPath = packPath, idx = idx, idxLen = idxLen,
              unmapIdx = unmapIdx, cacheKind = {}, cacheData = {}, cacheOrder = {},
              cacheHead = 1, cacheTail = 0, cacheBytes = 0, nObjects = 0,
              oidsAt = 0, crcAt = 0, ofsAt = 0, bigOfsAt = 0, packLen = 0 }
  ---@cast p Pack
  local ok, err = pcall(function()
    failIf(idxLen < FANOUT_AT + FANOUT_BYTES + 2 * TRAILER_LEN,
           "pack index too short: " .. idxPath)
    failIf(idx[0] ~= 0xFF or idx[1] ~= 0x74 or idx[2] ~= 0x4F or idx[3] ~= 0x63,
           "pack index " .. idxPath .. " is version 1; regenerate it with " ..
           "`git index-pack` (gittle reads version 2 only)")
    local version = be32(idx, 4)
    failIf(version ~= 2, "unsupported pack index version " .. version ..
                         " in " .. idxPath)
    local n = be32(idx, FANOUT_AT + 255 * 4)
    p.nObjects = n
    p.oidsAt = FANOUT_AT + FANOUT_BYTES
    p.crcAt = p.oidsAt + n * 20
    p.ofsAt = p.crcAt + n * 4
    p.bigOfsAt = p.ofsAt + n * 4
    failIf(p.bigOfsAt + 2 * TRAILER_LEN > idxLen, "pack index truncated: " .. idxPath)

    local pk, packLen, unmapPack = sys.mmap(packPath)
    failIf(pk == nil, "cannot open '" .. packPath .. "'")
    ---@cast pk ffi.cdata*
    p.pack, p.packLen, p.unmapPack = pk, packLen, unmapPack
    failIf(packLen < PACK_HEADER_LEN + TRAILER_LEN, "packfile too short: " .. packPath)
    failIf(ffistring(pk, 4) ~= "PACK", "bad packfile signature in " .. packPath)
    local pv = be32(pk, 4)
    failIf(pv ~= 2 and pv ~= 3, "unsupported pack version " .. pv)
  end)
  if not ok then M.close(p); error(err, 0) end
  return p
end

-- -- index lookup --------------------------------------------------------------

---The `i`th object ID of the index (0-based), in sorted order.
---@param p Pack
---@param i integer
---@return Oid
function M.oidAt(p, i) return ffistring(p.idx + p.oidsAt + i * 20, 20) end

---The pack offset of entry `i` (0-based): the 32-bit table, or the 64-bit
---one when the high bit says so.
---@param p Pack
---@param i integer
---@return integer
function M.offsetAt(p, i)
  local idx = p.idx
  local v = be32(idx, p.ofsAt + i * 4)
  if v < 0x80000000 then return v end
  local big = v - 0x80000000
  failIf(p.bigOfsAt + (big + 1) * 8 + 2 * TRAILER_LEN > p.idxLen,
         "large-offset table overrun in " .. p.idxPath)
  local at = p.bigOfsAt + big * 8
  return be32(idx, at) * 4294967296 + be32(idx, at + 4)
end

---Index position (0-based) of `o`, or -1.  The fan-out table narrows the
---binary search to the IDs sharing `o`'s first byte; each probe is one
---`memcmp` of the Oid string against the mapped table.
---@param p Pack
---@param o Oid
---@return integer
function M.find(p, o)
  local idx = p.idx
  local b0 = byte(o, 1)
  local lo = b0 == 0 and 0 or be32(idx, FANOUT_AT + (b0 - 1) * 4)
  local hi = be32(idx, FANOUT_AT + b0 * 4)
  local base = idx + p.oidsAt
  while lo < hi do
    local mid = rshift(lo + hi, 1)
    local c = memcmp(base + mid * 20, o, 20)
    if c == 0 then return mid end
    if c < 0 then lo = mid + 1 else hi = mid end
  end
  return -1
end
local find = M.find

---Is the object in this pack?
---@param p Pack
---@param o Oid
function M.contains(p, o) return find(p, o) >= 0 end

---Every object whose name starts with the abbreviation `pre` (lowercase
---hex, `oid.tryParsePrefix`), in order: `for o in packfile.matching(p, pre)`.
---@param p Pack
---@param pre string
---@return fun(): Oid?
function M.matching(p, pre)
  local idx = p.idx
  local bound = oidm.lowerBound(pre)
  -- A one-nybble prefix spans sixteen fan-out buckets; anything longer pins
  -- the first byte exactly.
  local firstLo = byte(bound, 1)
  local firstHi = #pre == 1 and bor(firstLo, 0x0F) or firstLo
  local lo = firstLo == 0 and 0 or be32(idx, FANOUT_AT + (firstLo - 1) * 4)
  local hi = be32(idx, FANOUT_AT + firstHi * 4)
  local last = hi
  local base = idx + p.oidsAt
  while lo < hi do
    local mid = rshift(lo + hi, 1)
    if memcmp(base + mid * 20, bound, 20) < 0 then lo = mid + 1 else hi = mid end
  end
  local i = lo
  return function()
    if i >= last then return nil end
    local o = M.oidAt(p, i)
    if not oidm.matches(pre, o) then i = last; return nil end
    i = i + 1
    return o
  end
end

-- -- pack object headers -------------------------------------------------------

---Parse the object header at `offset` of a mapped pack; inflates nothing.
---Takes the mapping rather than a Pack because `index-pack` reads these
---headers from a pack that has no index yet.  Returns the PackEntry as
---`kind, size, dataAt, baseOffset, baseOid` (see the top of the file).
---@param pack ffi.cdata*
---@param packLen integer
---@param offset integer
---@param name string
---@return ObjectType kind, integer size, integer dataAt, integer? baseOffset, Oid? baseOid
function M.readEntryAt(pack, packLen, offset, name)
  if offset < PACK_HEADER_LEN or offset >= packLen - TRAILER_LEN then
    fail("offset " .. offset .. " is outside " .. name)
  end
  local at = offset
  local c = pack[at]
  at = at + 1
  local kind = packTypes[band(rshift(c, 4), 7)]
  if not kind then fail("bad object type in " .. name .. " at " .. offset) end
  -- The size varint: four bits here, then seven per byte, little-endian.
  -- Arithmetic rather than `bit`, so sizes past 2^31 stay exact.
  local size, mul = band(c, 15), 16
  while c >= 128 do
    if at >= packLen then fail("truncated object header in " .. name) end
    c = pack[at]
    at = at + 1
    size = size + band(c, 127) * mul
    mul = mul * 128
  end
  if kind == "ofs-delta" then
    -- Big-endian groups of seven; each continuation adds one.
    local b = pack[at]
    at = at + 1
    local ofs = band(b, 127)
    while b >= 128 do
      if at >= packLen then fail("truncated ofs-delta base in " .. name) end
      b = pack[at]
      at = at + 1
      ofs = (ofs + 1) * 128 + band(b, 127)
    end
    if ofs <= 0 or ofs > offset - PACK_HEADER_LEN then
      fail("ofs-delta base out of range in " .. name)
    end
    return kind, size, at, offset - ofs, nil
  elseif kind == "ref-delta" then
    if at + 20 > packLen then fail("truncated ref-delta base in " .. name) end
    return kind, size, at + 20, nil, ffistring(pack + at, 20)
  end
  return kind, size, at, nil, nil
end
local readEntryAt = M.readEntryAt

---An entry's stored bytes -- the content, or the delta -- and how many
---compressed bytes they occupied, which is the only way to find where the
---next object begins.  (Nim took the PackEntry; this takes its two fields.)
---@param pack ffi.cdata*
---@param packLen integer
---@param dataAt integer
---@param size integer
---@return string data, integer consumed
function M.inflateEntryAt(pack, packLen, dataAt, size)
  local d, consumed = inflateExactBuf(pack + dataAt, packLen - dataAt, size)
  return ffistring(d, size), consumed
end

---The header of the entry at `offset` (the PackEntry returns above).
---@param p Pack
---@param offset integer
---@return ObjectType kind, integer size, integer dataAt, integer? baseOffset, Oid? baseOid
function M.readEntry(p, offset) return readEntryAt(p.pack, p.packLen, offset, p.packPath) end

-- -- deltas --------------------------------------------------------------------

---The delta header's varint at 0-based `at` of a `len`-byte buffer: plain
---seven bits per byte, little-endian.  Returns the value and the next `at`.
local function deltaVarint(d, at, len)
  local v, mul = 0, 1
  while true do
    if at >= len then fail("truncated delta header") end
    local c = d[at]
    at = at + 1
    v = v + band(c, 127) * mul
    if c < 128 then return v, at end
    mul = mul * 128
  end
end

local rbuf, rcap = ffi.new("uint8_t[?]", 65536), 65536

---Apply the delta at pointer `d` (`len` bytes) to the string `base`
---(`patch-delta.c`).  Two instructions: **copy** (top bit set; the low four
---bits say which offset bytes follow, the next three which size bytes; size
---0 means 65536) and **insert** (1..127 literal bytes; 0 is reserved).  The
---result is built in a reusable FFI buffer, every write bounds-checked
---against the size the header promised, and copied out once.
---@param base string
---@param d ffi.cdata*  const uint8_t *
---@param len integer
---@return string
function M.applyDeltaBuf(base, d, len)
  local baseSize, at = deltaVarint(d, 0, len)
  local resultSize
  resultSize, at = deltaVarint(d, at, len)
  local baseLen = #base
  if baseSize ~= baseLen then
    fail("delta base size mismatch: delta says " .. baseSize .. ", base is " .. baseLen)
  end
  if rcap < resultSize then
    rcap = math.max(resultSize, rcap * 2)
    rbuf = ffi.new("uint8_t[?]", rcap)
  end
  local out = rbuf
  local bp = cast("const uint8_t *", base)
  local outPos = 0
  while at < len do
    local op = d[at]
    at = at + 1
    if op >= 128 then
      local cpOff, cpSize = 0, 0
      if band(op, 1) ~= 0 then
        if at >= len then fail("truncated delta copy") end
        cpOff = d[at]; at = at + 1
      end
      if band(op, 2) ~= 0 then
        if at >= len then fail("truncated delta copy") end
        cpOff = cpOff + d[at] * 256; at = at + 1
      end
      if band(op, 4) ~= 0 then
        if at >= len then fail("truncated delta copy") end
        cpOff = cpOff + d[at] * 65536; at = at + 1
      end
      if band(op, 8) ~= 0 then
        if at >= len then fail("truncated delta copy") end
        cpOff = cpOff + d[at] * 16777216; at = at + 1
      end
      if band(op, 16) ~= 0 then
        if at >= len then fail("truncated delta copy") end
        cpSize = d[at]; at = at + 1
      end
      if band(op, 32) ~= 0 then
        if at >= len then fail("truncated delta copy") end
        cpSize = cpSize + d[at] * 256; at = at + 1
      end
      if band(op, 64) ~= 0 then
        if at >= len then fail("truncated delta copy") end
        cpSize = cpSize + d[at] * 65536; at = at + 1
      end
      if cpSize == 0 then cpSize = 0x10000 end
      if cpOff + cpSize > baseLen then fail("delta copy runs past the base") end
      if outPos + cpSize > resultSize then fail("delta produced too many bytes") end
      fficopy(out + outPos, bp + cpOff, cpSize)
      outPos = outPos + cpSize
    elseif op ~= 0 then
      if at + op > len then fail("truncated delta insert") end
      if outPos + op > resultSize then fail("delta produced too many bytes") end
      fficopy(out + outPos, d + at, op)
      outPos = outPos + op
      at = at + op
    else
      fail("delta opcode 0 is reserved")
    end
  end
  if outPos ~= resultSize then
    fail("delta produced " .. outPos .. " bytes, header said " .. resultSize)
  end
  return ffistring(out, resultSize)
end
local applyDeltaBuf = M.applyDeltaBuf

-- -- writing headers -----------------------------------------------------------
--
-- The two encodings `readEntryAt` decodes, written back out, beside the
-- reader that has to agree with them.

---Type and size: three type bits and the low four size bits in the first
---byte, then seven size bits per byte, little-endian.
---@param kind ObjectType
---@param size integer
---@return string
function M.packEntryHeader(kind, size)
  local n = floor(size / 16)
  local first = objects.typeNumber[kind] * 16 + size % 16
  local out = { char(n > 0 and first + 128 or first) }
  while n > 0 do
    local c = n % 128
    n = floor(n / 128)
    out[#out + 1] = char(n > 0 and c + 128 or c)
  end
  return concat(out)
end

---The distance back to an ofs-delta's base: most significant group first,
---each continuation biased by one.
---@param distance integer
---@return string
function M.ofsDeltaHeader(distance)
  local n = distance
  local rev = { char(n % 128) }
  while floor(n / 128) > 0 do
    n = floor(n / 128) - 1
    rev[#rev + 1] = char(128 + n % 128)
  end
  local out = {}
  for i = #rev, 1, -1 do out[#out + 1] = rev[i] end
  return concat(out)
end

-- -- reading objects -----------------------------------------------------------

---Remember a resolved base, bounded in bytes, evicting oldest first.
---@param p Pack
local function cacheBase(p, offset, kind, data)
  local n = #data
  if n > BASE_CACHE_LIMIT / 4 or p.cacheKind[offset] then return end
  local kinds, datas, order = p.cacheKind, p.cacheData, p.cacheOrder
  kinds[offset], datas[offset] = kind, data
  local tail = p.cacheTail + 1
  p.cacheTail = tail
  order[tail] = offset
  local bytes = p.cacheBytes + n
  local head = p.cacheHead
  while bytes > BASE_CACHE_LIMIT and head <= tail do
    local victim = order[head]
    order[head] = nil
    head = head + 1
    bytes = bytes - #datas[victim]
    kinds[victim], datas[victim] = nil, nil
  end
  -- Keep the FIFO's keys small: slide it down once the dead prefix is large.
  if head > 4096 and head * 2 > tail then
    local j = 0
    for i = head, tail do j = j + 1; order[j] = order[i]; order[i] = nil end
    head, tail = 1, j
    p.cacheTail = tail
  end
  p.cacheHead, p.cacheBytes = head, bytes
end

---The base of a ref-delta: this pack if it has it, else the resolver.
---Returns `kind, data` -- or, when it is in this pack, nil and its offset.
local function refBase(p, baseOid, ext)
  local i = find(p, baseOid)
  if i >= 0 then return nil, M.offsetAt(p, i) end
  if ext then
    local k, d = ext(baseOid)
    if k and k ~= "bad" then return k, d end
  end
  fail("missing delta base " .. oidm.hex(baseOid) .. " for " .. p.packPath)
end

---Read the object at `offset`, applying any delta chain; a ref-delta base
---this pack lacks comes from `ext(oid) -> kind, data`.
---
---Iterative rather than Nim's recursion: walk down the chain to something
---whole (a non-delta, a cached base, or an external object), then apply the
---deltas back up, caching every intermediate result (depth > 0) on the way.
---@param p Pack
---@param offset integer
---@param ext? fun(o: Oid): ObjectType?, string?
---@return ObjectType kind, string data
function M.readAt(p, offset, ext)
  local pack, packLen, name = p.pack, p.packLen, p.packPath
  local cacheKind = p.cacheKind
  local chain -- offsets of the deltas walked through, outermost first
  local depth = 0
  local kind, data
  local at = offset
  while true do
    if depth > 0 then
      local hk = cacheKind[at]
      if hk then kind, data = hk, p.cacheData[at]; break end
    end
    local k, size, dataAt, baseOffset, baseOid = readEntryAt(pack, packLen, at, name)
    if k == "ofs-delta" or k == "ref-delta" then
      chain = chain or {}
      chain[depth + 1] = at
      depth = depth + 1
      if depth > MAX_DELTA_DEPTH then fail("delta chain too deep in " .. name) end
      if baseOffset then
        at = baseOffset
      else
        ---@cast baseOid Oid
        local ek, ed = refBase(p, baseOid, ext)
        if ek then kind, data = ek, ed; break end
        at = ed --[[@as integer]]
      end
    else
      local d = inflateExactBuf(pack + dataAt, packLen - dataAt, size)
      kind, data = k, ffistring(d, size)
      if depth > 0 then cacheBase(p, at, kind, data) end
      break
    end
  end
  for j = depth, 1, -1 do
    local o = chain[j]
    local _, size, dataAt = readEntryAt(pack, packLen, o, name)
    local d = inflateExactBuf(pack + dataAt, packLen - dataAt, size)
    data = applyDeltaBuf(data, d, size)
    if j > 1 then cacheBase(p, o, kind, data) end
  end
  return kind, data
end

---Which object in the index lives at this pack offset (0-based), or -1.
---The map is built once, on demand -- the `.rev` file is what git has for
---this, and R3 says gittle does not read one.
---@param p Pack
---@param offset integer
---@return integer
local function offsetToIndex(p, offset)
  local m = p.byOffset
  if not m then
    m = {}
    for i = 0, p.nObjects - 1 do m[M.offsetAt(p, i)] = i end
    p.byOffset = m
  end
  return m[offset] or -1
end

---The object at `offset` exactly as it lies in the pack, when it lies there
---as a delta: the base's name and the delta's still-compressed bytes.  An
---empty `raw` means there is nothing to reuse (R2: gittle never searches
---for a delta, it only passes on one somebody else found).
---@param p Pack
---@param offset integer
---@return Oid base, string raw
function M.storedDelta(p, offset)
  local kind, size, dataAt, baseOffset, baseOid = M.readEntry(p, offset)
  local base
  if kind == "ofs-delta" then
    local i = offsetToIndex(p, baseOffset --[[@as integer]])
    if i < 0 then return oidm.null, "" end
    base = M.oidAt(p, i)
  elseif kind == "ref-delta" then
    base = baseOid
  else
    return oidm.null, ""
  end
  local _, n = inflateExactBuf(p.pack + dataAt, p.packLen - dataAt, size)
  return base, ffistring(p.pack + dataAt, n)
end

---Type and size without materialising the object (`cat-file -t`/`-s`): a
---delta carries its result size in its header, and the type needs only
---the headers down the chain.
---@param p Pack
---@param offset integer
---@param ext? fun(o: Oid): ObjectType?, string?
---@return ObjectType kind, integer size
function M.typeAndSizeAt(p, offset, ext)
  local pack, packLen, name = p.pack, p.packLen, p.packPath
  local kind, size, dataAt, baseOffset, baseOid = readEntryAt(pack, packLen, offset, name)
  if kind ~= "ofs-delta" and kind ~= "ref-delta" then return kind, size end

  -- The second varint of this delta's header, from its first few bytes.
  local prefix = zlib.inflatePrefix(pack + dataAt, packLen - dataAt, math.min(32, size))
  local pp = cast("const uint8_t *", prefix)
  local _, at = deltaVarint(pp, 0, #prefix)
  local resultSize = deltaVarint(pp, at, #prefix)

  local depth = 0
  while kind == "ofs-delta" or kind == "ref-delta" do
    depth = depth + 1
    if depth > MAX_DELTA_DEPTH then fail("delta chain too deep in " .. name) end
    local next
    if kind == "ofs-delta" then
      next = baseOffset
    else
      ---@cast baseOid Oid
      local ek, eo = refBase(p, baseOid, ext)
      if ek then return ek, resultSize end
      next = eo
    end
    kind, size, dataAt, baseOffset, baseOid = readEntryAt(pack, packLen, next, name)
  end
  return kind, resultSize
end

return M
