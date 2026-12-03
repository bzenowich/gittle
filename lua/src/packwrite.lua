-- Writing a packfile: the object order, and R2.
--
-- The format is packfile.lua's -- a 12-byte header, the objects back to back,
-- a SHA-1 of everything before it -- so a packer decides only which objects
-- and in what form.  R2: **never search for a delta; pass on the one you
-- were given.**  Measured on the repository next door (plan.md §3.1), copying
-- existing deltas through gets within 1.6% of git's delta search.  So an
-- object already stored as a delta in a local pack, whose base is also going
-- out, is copied across still compressed; everything else is written whole.
--
-- An ofs-delta names its base by *distance backwards in this pack*, so a
-- copied delta is re-headed with the new distance and its base must be
-- written first: `emit` is that ordering, depth first.

local packfile, repository, sha1 = require "packfile", require "repository", require "sha1"
local util, zlib = require "util", require "zlib"
local failIf = util.failIf

local M = {}

---@alias PackSink fun(data: string)

---@class PackWriter
---@field sink PackSink
---@field ctx Sha1Ctx
---@field written integer
---@field at table<Oid, integer>   where each object was put, for delta offsets
---@field members table<Oid, boolean>  what is going out at all

---Write bytes to the pack: through the running checksum and out.
---@param w PackWriter
local function put(w, data)
  if #data == 0 then return end
  w.ctx:update(data)
  w.written = w.written + #data
  w.sink(data)
end

---Write one object, once: a stored delta is copied through as an ofs-delta
---after its base (R2), anything else goes whole.
---@param w PackWriter
local function emit(w, repo, o, depth)
  if w.at[o] then return end
  failIf(depth > 100, "delta chain too deep while writing a pack")

  local pack, offset = repository.findPacked(repo, o)
  if pack ~= nil then
    local base, raw = packfile.storedDelta(pack, offset)
    if #raw > 0 and w.members[base] then
      emit(w, repo, base, depth + 1)
      local baseAt = w.at[base]
      local here = w.written
      local _, size = packfile.readEntry(pack, offset)
      put(w, packfile.packEntryHeader("ofs-delta", size))
      put(w, packfile.ofsDeltaHeader(here - baseAt))
      put(w, raw)
      w.at[o] = here
      return
    end
  end

  local kind, data = repository.readObject(repo, o)
  local here = w.written
  put(w, packfile.packEntryHeader(kind, #data))
  put(w, zlib.deflate(data, zlib.BEST_SPEED))
  w.at[o] = here
end

---Write a pack containing exactly `oids`, in that order except where a
---reused delta forces its base ahead.  Returns the pack's checksum, which is
---also the name git gives the file.
---@param repo Repository
---@param oids Oid[]
---@param sink PackSink
---@return Oid
function M.writePack(repo, oids, sink)
  local w = { sink = sink, ctx = sha1.new(), written = 0, at = {}, members = {} }
  ---@cast w PackWriter
  local n = 0
  for _, o in ipairs(oids) do
    if not w.members[o] then w.members[o] = true; n = n + 1 end
  end
  put(w, "PACK")
  put(w, util.be32(2))
  put(w, util.be32(n))
  for _, o in ipairs(oids) do emit(w, repo, o, 0) end
  local written = 0
  for _ in pairs(w.at) do written = written + 1 end
  failIf(written ~= n, "pack writer lost an object")
  -- The trailer is not part of what it covers, so it goes out unhashed.
  local digest = w.ctx:finish()
  sink(digest)
  return digest
end

return M
