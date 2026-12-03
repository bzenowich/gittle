-- `index-pack`: turn a received packfile into a repository object.
--
-- A `.pack` alone has no table of contents: objects sit in the sender's
-- order and a delta names its base by a backwards offset or by an ID that
-- may not be in the file.  This reads one, checks it, computes every
-- object's name, and writes the v2 `.idx` (format in packfile.lua).
--
-- It is the one place gittle takes bytes from someone else (a fetch), so
-- three checks run in order and nothing is installed until all pass:
-- 1. the pack checksum (the trailing SHA-1 over everything before it);
-- 2. every object's own hash -- names are *computed*, never taken from the
--    sender;
-- 3. connectivity (`checkConnected`, called by `fetch`).
-- Bounds are checked by `packfile.readEntryAt` and `packfile.applyDeltaBuf`.
--
-- Thin packs: a delta's base may be left out because the receiver has it.
-- `--fix-thin` (which `fetch` always asks for) appends the missing bases as
-- whole objects, fixes the count and recomputes the trailer, so the pack on
-- disk is self-contained (`builtin/index-pack.c:fix_unresolved_deltas`).
--
-- No `.rev`, no multi-pack index, no bitmaps (R3); no threads.
--
-- Lua shape: the pack is `mmap`ed; the per-object records (Nim's `Entry`)
-- are **parallel arrays** on the indexer (`offset[i]`, `stored[i]`, ...,
-- 1-based `i`) rather than a table per object -- a clone indexes 400,000
-- of them.  A non-delta is hashed straight from zlib's buffer, never made a
-- Lua string; the `.idx` is assembled in one FFI buffer.

local ffi, sys, util, oidm = require "ffi", require "sys", require "util", require "oid"
local objects, packfile, repository = require "objects", require "packfile", require "repository"
local commitobj, sha1, zlib = require "commitobj", require "sha1", require "zlib"
local path = require "path"

local band, rshift = require("bit").band, require("bit").rshift
local byte = string.byte
local fail, failIf = util.fail, util.failIf
local readEntryAt, inflateExactBuf = packfile.readEntryAt, zlib.inflateExactBuf

local M = {}

local PACK_HEADER_LEN, TRAILER_LEN = 12, 20

---@class Indexer
---@field path string
---@field pack ffi.cdata*?   const uint8_t *, the mapped pack
---@field len integer
---@field unmap function?
---@field offset integer[]   first byte of each object's header
---@field stored string[]    the type as stored: possibly a delta
---@field kind string[]      the type once resolved
---@field base (integer|Oid|false)[]  ofs-delta: base offset; ref-delta: base ID
---@field crc integer[]      CRC32 of the stored bytes
---@field oid (Oid|false)[]  false until resolved
---@field byOffset table<integer, integer>
---@field byOid table<Oid, integer>
---@field ofsChildren table<integer, integer[]>
---@field refChildren table<Oid, integer[]>
---@field pending integer    deltas not yet resolved

local function isDelta(k) return k == "ofs-delta" or k == "ref-delta" end

---The object ID of `n` bytes at pointer `p`, hashed in place.
local function hashPtr(kind, p, n)
  local c = sha1.new()
  c:update(objects.header(kind, n))
  c:updatePtr(p, n)
  return c:finish()
end

-- -- the file ------------------------------------------------------------------

---Map the pack (again, after it grew).
---@param ix Indexer
local function remap(ix)
  if ix.unmap then ix.unmap(); ix.unmap = nil end
  local p, len, unmap = sys.mmap(ix.path)
  failIf(p == nil, "cannot read '" .. ix.path .. "'")
  ix.pack, ix.len, ix.unmap = p, len, unmap
end

---SHA-1 over the whole file except its last 20 bytes, which must be that hash.
---@param ix Indexer
---@return Oid
local function verifyChecksum(ix)
  failIf(ix.len < PACK_HEADER_LEN + TRAILER_LEN, "packfile too short: " .. ix.path)
  local c = sha1.new()
  c:updatePtr(ix.pack, ix.len - TRAILER_LEN)
  local want = c:finish()
  local got = ffi.string(ix.pack + ix.len - TRAILER_LEN, TRAILER_LEN)
  failIf(got ~= want, "pack checksum mismatch in " .. ix.path .. ": it ends with " ..
         oidm.hex(got) .. " and its contents hash to " .. oidm.hex(want))
  return want
end

---Check the signature and version; the object count from the header.
---@param ix Indexer
local function packObjectCount(ix)
  local p = ix.pack --[[@as ffi.cdata*]]
  failIf(ffi.string(p, 4) ~= "PACK", "bad packfile signature in " .. ix.path)
  local function be32(at) return p[at] * 16777216 + p[at + 1] * 65536 + p[at + 2] * 256 + p[at + 3] end
  local v = be32(4)
  failIf(v ~= 2 and v ~= 3, "unsupported pack version " .. v)
  return be32(8)
end

-- -- scanning ------------------------------------------------------------------

---Record one object at `at`; returns where the next begins.  The end is not
---written anywhere: zlib says how much input the stream consumed.  The CRC
---covers the stored bytes -- header, base reference and compressed body.
---@param ix Indexer
local function addEntry(ix, at)
  local pack, len = ix.pack, ix.len
  local kind, size, dataAt, baseOffset, baseOid = readEntryAt(pack, len, at, ix.path)
  local d, consumed = inflateExactBuf(pack + dataAt, len - dataAt, size)
  local endAt = dataAt + consumed
  local i = #ix.offset + 1
  ix.offset[i], ix.stored[i], ix.kind[i] = at, kind, kind
  ix.crc[i] = zlib.crc32(pack + at, endAt - at)
  if isDelta(kind) then
    ix.base[i] = baseOffset or baseOid
    ix.oid[i] = false
    ix.pending = ix.pending + 1
  else
    ix.base[i] = false
    ix.oid[i] = hashPtr(kind, d, size)
  end
  ix.byOffset[at] = i
  return endAt
end

---Walk the objects in file order.
---@param ix Indexer
local function scan(ix, count)
  local at = PACK_HEADER_LEN
  for _ = 1, count do at = addEntry(ix, at) end
  failIf(at ~= ix.len - TRAILER_LEN, "packfile has trailing garbage: " ..
         (ix.len - TRAILER_LEN - at) .. " bytes after the last object")
end

---Index every delta by its base, so resolving a base resolves what hangs
---off it without a second scan.
---@param ix Indexer
local function buildChildLists(ix)
  local ofsC, refC, byOid = {}, {}, {}
  for i = 1, #ix.offset do
    local o = ix.oid[i]
    if o then byOid[o] = i end
    local s, b = ix.stored[i], ix.base[i]
    if isDelta(s) then
      local t = s == "ofs-delta" and ofsC or refC
      local l = t[b --[[@as any]]]
      if not l then l = {}; t[b --[[@as any]]] = l end
      l[#l + 1] = i
    end
  end
  ix.ofsChildren, ix.refChildren, ix.byOid = ofsC, refC, byOid
end

-- -- resolving -----------------------------------------------------------------

---Entry `i`'s stored bytes as a string -- a delta's bytes are the delta.
---@param ix Indexer
local function objectAt(ix, i)
  local _, size, dataAt = readEntryAt(ix.pack, ix.len, ix.offset[i], ix.path)
  return (packfile.inflateEntryAt(ix.pack, ix.len, dataAt, size))
end

local resolveChildren

---Apply delta `i` to its base, name the result, and go on to whatever was
---waiting on it.  Depth first, so only one chain is ever in memory.
---@param ix Indexer
local function resolveOne(ix, i, kind, base)
  local _, size, dataAt = readEntryAt(ix.pack, ix.len, ix.offset[i], ix.path)
  local d = inflateExactBuf(ix.pack + dataAt, ix.len - dataAt, size)
  local content = packfile.applyDeltaBuf(base, d, size)
  ix.kind[i] = kind
  ix.oid[i] = objects.hash(kind, content)
  ix.pending = ix.pending - 1
  resolveChildren(ix, i, kind, content)
end

---Every delta whose base is entry `i`: resolve it, and recurse.
---@param ix Indexer
resolveChildren = function(ix, i, kind, data)
  local l = ix.ofsChildren[ix.offset[i]]
  if l then
    for _, c in ipairs(l) do
      if not ix.oid[c] then resolveOne(ix, c, kind, data) end
    end
  end
  l = ix.refChildren[ix.oid[i]]
  if l then
    for _, c in ipairs(l) do
      if not ix.oid[c] then resolveOne(ix, c, kind, data) end
    end
  end
end

---Append the missing bases to the pack, fix the count in the header and
---recompute the trailer (`fixup_pack_header_footer`).  `resolve` has already
---added them as entries `first ..` with their names; this gives each its
---place in the file.
---@param ix Indexer
---@param objs {kind: ObjectType, data: string}[]
---@param first integer
local function appendObjects(ix, objs, first)
  if ix.unmap then ix.unmap(); ix.unmap = nil end
  ix.pack = nil
  local f = io.open(ix.path, "r+b")
  failIf(not f, "cannot extend " .. ix.path)
  ---@cast f file*
  local oldSize = f:seek("end")
  local parts = {}
  for _, o in ipairs(objs) do
    parts[#parts + 1] = packfile.packEntryHeader(o.kind, #o.data)
    parts[#parts + 1] = zlib.deflate(o.data, zlib.BEST_SPEED)
  end
  local body = table.concat(parts)
  f:seek("set", oldSize - TRAILER_LEN)
  f:write(body)
  -- The count changed, so the checksum over the file did too.
  f:seek("set", 0)
  f:write("PACK", util.be32(2), util.be32(#ix.offset))
  f:seek("set", 0)
  local c = sha1.new()
  local left = oldSize - TRAILER_LEN + #body
  while left > 0 do
    local s = f:read(math.min(1048576, left))
    failIf(not s or #s == 0, "short read on " .. ix.path)
    ---@cast s string
    c:update(s)
    left = left - #s
  end
  f:seek("set", oldSize - TRAILER_LEN + #body)
  f:write(c:finish())
  f:close()
  remap(ix)
  local at = oldSize - TRAILER_LEN
  for k = 0, #objs - 1 do
    local _, size, dataAt = readEntryAt(ix.pack, ix.len, at, ix.path)
    local _, consumed = inflateExactBuf(ix.pack + dataAt, ix.len - dataAt, size)
    local endAt = dataAt + consumed
    ix.offset[first + k] = at
    ix.crc[first + k] = zlib.crc32(ix.pack + at, endAt - at)
    ix.byOffset[at] = first + k
    at = endAt
  end
end

---Resolve every delta: from bases in the pack, and under `fixThin` from
---bases fetched through `ext` and appended.
---@param ix Indexer
---@param ext? fun(o: Oid): ObjectType?, string?
local function resolve(ix, fixThin, ext)
  buildChildLists(ix)
  for i = 1, #ix.offset do
    -- The real bases: whole objects with something hanging off them.
    if ix.oid[i] and not isDelta(ix.stored[i]) and
       (ix.ofsChildren[ix.offset[i]] or ix.refChildren[ix.oid[i]]) then
      resolveChildren(ix, i, ix.kind[i], objectAt(ix, i))
    end
  end
  if ix.pending == 0 then return end

  -- A thin pack: deltas against objects the sender assumed we had.  git
  -- completes it one base at a time, in pack order
  -- (`builtin/index-pack.c:fix_unresolved_deltas`): the first ref-delta still
  -- unresolved has its base appended from the repository and everything
  -- hanging off it resolved, then the next one *still* unresolved.  A base the
  -- sender left out may also be what a later delta in the pack produces;
  -- collecting every missing name up front would append that object as well
  -- as resolve it (the same object twice), or demand it of the repository
  -- when the pack supplies it.  The order also fixes where each base lands,
  -- which the `.idx` records.
  failIf(not fixThin or not ext,
         "this is a thin pack (" .. ix.pending .. " deltas against objects it did " ..
         "not send): index it with --fix-thin, in a repository that has the bases")
  ---@cast ext fun(o: Oid): ObjectType?, string?
  local n = #ix.offset
  local first = n + 1
  local objs, missing = {}, {}
  for i = 1, n do
    if not ix.oid[i] and ix.stored[i] == "ref-delta" then
      local b = ix.base[i] --[[@as Oid]]
      local k, d = ext(b)
      if not k or k == "bad" then
        missing[#missing + 1] = b  -- perhaps a later delta in the pack makes it
      else
        ---@cast d string
        objs[#objs + 1] = { kind = k, data = d }
        -- A name with no place in the file yet: `appendObjects` gives it one.
        -- An offset of -1 is no ofs-delta's base.
        local e = #ix.offset + 1
        ix.offset[e], ix.stored[e], ix.kind[e], ix.base[e] = -1, k, k, false
        ix.crc[e], ix.oid[e] = 0, b
        resolveChildren(ix, e, k, d)
      end
    end
  end
  if ix.pending > 0 then
    local have = {}
    for i = 1, #ix.offset do
      if ix.oid[i] then have[ix.oid[i]] = true end
    end
    for _, o in ipairs(missing) do
      failIf(not have[o], "packfile is missing the delta base " .. oidm.hex(o) ..
             ", and this repository does not have it either")
    end
    fail("packfile has " .. ix.pending .. " unresolved deltas")
  end
  appendObjects(ix, objs, first)
end

-- -- writing the index ---------------------------------------------------------

---`.idx` version 2, built in one buffer and written atomically.
---@param ix Indexer
local function writeIdx(ix, idxPath, packHash)
  local n = #ix.offset
  local sorted, where = {}, {}
  for i = 1, n do
    local o = ix.oid[i] --[[@as Oid]]
    if where[o] then fail("packfile contains " .. oidm.hex(o) .. " twice") end
    where[o] = i
    sorted[i] = o
  end
  table.sort(sorted) -- distinct strings: byte order, which is the index's

  local nbig = 0
  for i = 1, n do if ix.offset[i] >= 0x80000000 then nbig = nbig + 1 end end
  local size = 8 + 1024 + n * 28 + nbig * 8 + 40
  local buf = ffi.new("uint8_t[?]", size)
  local function put32(at, v)
    buf[at], buf[at + 1], buf[at + 2], buf[at + 3] =
      band(rshift(v, 24), 255), band(rshift(v, 16), 255), band(rshift(v, 8), 255), band(v, 255)
  end
  ffi.copy(buf, "\255tOc", 4)
  put32(4, 2)
  local fan = {}
  for b = 0, 255 do fan[b] = 0 end
  for k = 1, n do local b = byte(sorted[k], 1); fan[b] = fan[b] + 1 end
  local running = 0
  for b = 0, 255 do running = running + fan[b]; put32(8 + b * 4, running) end
  local oidsAt = 8 + 1024
  local crcAt, ofsAt = oidsAt + n * 20, oidsAt + n * 24
  local bigAt = oidsAt + n * 28
  local big = 0
  for k = 1, n do
    local o = sorted[k]
    local i = where[o]
    ffi.copy(buf + oidsAt + (k - 1) * 20, o, 20)
    put32(crcAt + (k - 1) * 4, ix.crc[i])
    local ofs = ix.offset[i]
    if ofs < 0x80000000 then
      put32(ofsAt + (k - 1) * 4, ofs)
    else
      -- Past 2 GiB: an index into the 64-bit table, flagged by the top bit.
      put32(ofsAt + (k - 1) * 4, 0x80000000 + big)
      put32(bigAt + big * 8, math.floor(ofs / 4294967296))
      put32(bigAt + big * 8 + 4, ofs % 4294967296)
      big = big + 1
    end
  end
  local tail = bigAt + nbig * 8
  ffi.copy(buf + tail, packHash, 20)
  local c = sha1.new()
  c:updatePtr(buf, tail + 20)
  ffi.copy(buf + tail + 20, c:finish(), 20)
  util.writeFileAtomic(idxPath, ffi.string(buf, size))
end

-- -- the entry point -----------------------------------------------------------

---Check `packPath`, resolve every delta, and write `idxPath`.  Returns the
---pack's checksum -- the name git gives the pair -- and its object count.
---@param packPath string
---@param idxPath string
---@param fixThin boolean
---@param ext? fun(o: Oid): ObjectType?, string?  a base outside the pack
---@return Oid hash, integer nObjects
function M.indexPack(packPath, idxPath, fixThin, ext)
  local ix = { path = packPath, len = 0, offset = {}, stored = {}, kind = {}, base = {},
               crc = {}, oid = {}, byOffset = {}, byOid = {}, ofsChildren = {},
               refChildren = {}, pending = 0 }
  ---@cast ix Indexer
  local hash, n = util.finally(function()
    remap(ix)
    local hash = verifyChecksum(ix)
    local count = packObjectCount(ix)
    scan(ix, count)
    resolve(ix, fixThin, ext)
    -- fix-thin appended objects, so the checksum computed above is stale
    if #ix.offset ~= count then hash = verifyChecksum(ix) end
    writeIdx(ix, idxPath, hash)
    return hash, #ix.offset
  end, function() if ix.unmap then ix.unmap(); ix.unmap = nil end end)
  return hash --[[@as Oid]], n --[[@as integer]]
end

-- -- putting one in a repository -----------------------------------------------

---Index a freshly received pack and move it, with its index, into
---`objects/pack/` under the pack's own checksum.  The `.idx` is renamed
---*after* the `.pack`: a reader that finds an index fails without its pack,
---while a pack with no index is simply invisible (git's order too).
---@param repo Repository
---@param tmpPack string
---@param fixThin boolean
---@return Oid hash, integer nObjects
function M.installPack(repo, tmpPack, fixThin)
  local hash, n = M.indexPack(tmpPack, tmpPack .. ".idx", fixThin, function(o)
    if repository.hasObject(repo, o) then return repository.readObject(repo, o) end
    return nil
  end)
  local dir = path.join(repo.objDirs[1], "pack")
  sys.mkdirAll(dir)
  local base = path.join(dir, "pack-" .. oidm.hex(hash))
  local ok, err = sys.rename(tmpPack, base .. ".pack")
  failIf(not ok, "cannot move '" .. tmpPack .. "': " .. tostring(err))
  ok, err = sys.rename(tmpPack .. ".idx", base .. ".idx")
  failIf(not ok, "cannot move '" .. tmpPack .. ".idx': " .. tostring(err))
  repository.reopenPacks(repo)
  return hash, n
end

---Every object reachable from `tips` is present (check 3).  git runs the
---same walk after a fetch (`connected.c:check_connected`): a ref must not
---move to a history that cannot be read.  Blobs are checked for presence
---but not opened.
---@param repo Repository
---@param tips Oid[]
function M.checkConnected(repo, tips)
  local seen, queue = {}, {}
  local function push(o)
    if not seen[o] then seen[o] = true; queue[#queue + 1] = o end
  end
  for _, t in ipairs(tips) do push(t) end
  while #queue > 0 do
    local o = queue[#queue]
    queue[#queue] = nil
    failIf(not repository.hasObject(repo, o), "the remote did not send " ..
           oidm.hex(o) .. ", which the history it did send refers to")
    local kind = repository.objectInfo(repo, o)
    if kind == "commit" then
      local _, data = repository.readObject(repo, o)
      local c = commitobj.parseCommit(data)
      push(c.tree)
      for _, p in ipairs(c.parents) do push(p) end
    elseif kind == "tree" then
      local _, data = repository.readObject(repo, o)
      for _, mode, _, e in objects.treeEntries(data) do
        -- A gitlink names a commit in a repository that is not this one.
        if mode ~= objects.modeGitlink then push(e) end
      end
    elseif kind == "tag" then
      local _, data = repository.readObject(repo, o)
      push(oidm.parse(repository.headerField(data, "object")))
    end
  end
end

return M
