-- Object types, the loose object framing, and loose read/write.
--
-- R1 lives here.  The framing `"<type> <size>\0"` is what gets hashed, so a
-- byte out of place produces a different object ID.  The header parser is as
-- strict as git's `parse_loose_header` (object-file.c): canonical decimal
-- size, no leading zeros, terminated by NUL.
--
-- Lua-centric shapes:
--
-- * **An object type is its name**: "commit", "tree", "blob", "tag", plus
--   the pack-only "ofs-delta" and "ref-delta", and "bad".  Nim needed an enum
--   and a `$`; an interned string is both, compares by pointer, and prints
--   as itself.  `packTypes` maps the pack header's three-bit number to it.
-- * **An object is two return values**, `kind, data`, not a record.  Most
--   reads are consumed on the spot (parse a commit, list a tree), and a
--   multiple return costs no allocation where a `{kind=, data=}` table would
--   cost one per object.
-- * **A tree is iterated, not materialised**: `treeEntries` is a stateless
--   generic-`for` iterator yielding `pos, mode, name, oid`, so walking a tree
--   allocates only the name and ID strings.

local sys, oidm, sha1, zlib = require "sys", require "oid", require "sha1", require "zlib"
local util = require "util"
local byte, sub, find, format = string.byte, string.sub, string.find, string.format
local band = require("bit").band
local fail, failIf = util.fail, util.failIf

local M = {}

---@alias ObjectType "commit"|"tree"|"blob"|"tag"|"ofs-delta"|"ref-delta"|"bad"

-- The pack header's type numbers (git's own; 5 is unused).
M.packTypes = { [1] = "commit", [2] = "tree", [3] = "blob", [4] = "tag",
                [6] = "ofs-delta", [7] = "ref-delta" }
M.typeNumber = { commit = 1, tree = 2, blob = 3, tag = 4,
                 ["ofs-delta"] = 6, ["ref-delta"] = 7 }

local realTypes = { commit = true, tree = true, blob = true, tag = true }

---The type a name on the command line means; "bad" when it is none.
---@return ObjectType
function M.parseType(s)
  if realTypes[s] then return s end
  return "bad"
end

---git's guess without attributes: a NUL in the first 8000 bytes
---(`xdiff-interface.c:buffer_is_binary`).
---@param s string
function M.isBinary(s) return find(sub(s, 1, 8000), "\0", 1, true) ~= nil end

---The `<type> <size>\0` header.
function M.header(kind, size) return kind .. " " .. size .. "\0" end

---The object ID: SHA-1 over header and payload, hashed without joining them.
---@param kind ObjectType
---@param data string
---@return Oid
function M.hash(kind, data)
  local c = sha1.new()
  c:update(M.header(kind, #data))
  c:update(data)
  return c:finish()
end

---Type, payload size, and the 1-based index just past the NUL.  Raises
---unless the header is exactly canonical.
---@param buf string
---@return ObjectType kind, integer size, integer bodyAt
function M.parseLooseHeader(buf)
  local sp = find(buf, " ", 1, true)
  local nul = find(buf, "\0", 1, true)
  if not sp or (nul and nul < sp) then fail("malformed loose object header") end
  ---@cast sp integer
  local kind = M.parseType(sub(buf, 1, sp - 1))
  local digits = buf:match("^(%d+)%z", sp + 1)
  if not digits or (#digits > 1 and byte(digits, 1) == 48) then
    fail("malformed loose object header")
  end
  return kind, tonumber(digits) --[[@as integer]], sp + #digits + 2
end

---`objects/ab/cdef…`.
---@param objdir string
---@param o Oid
function M.loosePath(objdir, o)
  local h = oidm.hex(o)
  return objdir .. "/" .. sub(h, 1, 2) .. "/" .. sub(h, 3)
end

---Type and size without inflating the body.
---@return ObjectType kind, integer size
function M.readLooseHeaderAt(path)
  local raw = util.readWholeFile(path)
  failIf(#raw == 0, "loose object file is empty: " .. path)
  local hdr = zlib.inflatePrefix(raw, #raw, 64)
  local kind, size = M.parseLooseHeader(hdr)
  return kind, size
end

---Read and inflate a loose object, checking the declared size.
---@return ObjectType kind, string data
function M.readLooseAt(path)
  local raw = util.readWholeFile(path)
  failIf(#raw == 0, "loose object file is empty: " .. path)
  local all = zlib.inflateAll(raw, #raw)
  local kind, size, bodyAt = M.parseLooseHeader(all)
  if #all - bodyAt + 1 ~= size then
    fail("loose object size mismatch in " .. path .. ": header says " .. size ..
         ", inflated " .. (#all - bodyAt + 1))
  end
  return kind, sub(all, bodyAt)
end

---Write the object if it is not already present.  Level 1, as git's
---`core.loosecompression` default, so the files match byte for byte.
---@return Oid
function M.writeLoose(objdir, kind, data)
  local o = M.hash(kind, data)
  local path = M.loosePath(objdir, o)
  if sys.fileExists(path) then return o end
  local comp = zlib.deflate(M.header(kind, #data) .. data, zlib.BEST_SPEED)
  sys.mkdirAll(sub(path, 1, #path - 39))
  util.writeFileAtomic(path, comp)
  return o
end

-- -- trees ---------------------------------------------------------------------
--
-- A tree entry is `<mode> <name>\0<20 raw bytes>`, the mode in octal ASCII
-- with no leading zero.  A mode is kept as a number.

M.modeRegular, M.modeExecutable, M.modeSymlink, M.modeGitlink, M.modeTree =
  tonumber("100644", 8), tonumber("100755", 8), tonumber("120000", 8),
  tonumber("160000", 8), tonumber("40000", 8)
local S_IFMT = tonumber("170000", 8)

---The object type a tree entry's mode implies.
---@param mode integer
---@return ObjectType
function M.modeType(mode)
  local t = require("bit").band(mode, S_IFMT)
  if t == M.modeTree then return "tree" end
  if t == M.modeGitlink then return "commit" end
  return "blob"
end

---The mode git works with (`cache.h:canon_mode`): 100644 or 100755 by the
---execute bits, everything else its type.  Only the display is canonical;
---the tree keeps its own bytes (R1).
function M.canonMode(mode)
  local t = band(mode, S_IFMT)
  if t == M.modeTree then return M.modeTree end
  if t == M.modeGitlink then return M.modeGitlink end
  if t == M.modeSymlink then return M.modeSymlink end
  if band(mode, 73) ~= 0 then return M.modeExecutable end
  return M.modeRegular
end

---Octal with no leading zero: how a tree *stores* a mode.
function M.octalMode(mode) return format("%o", mode) end

---Six octal digits, zero-padded: how git *displays* a mode.
function M.formatMode(mode) return format("%06o", mode) end

---Iterate a tree's entries: `for _, mode, name, oid in treeEntries(data)`.
---The first variable is the iterator's position in `data` (stateless
---generic-for control variable); ignore it.
---@param data string
---@return fun(d: string, i: integer): integer?, integer?, string?, Oid?
---@return string data
---@return integer start
function M.treeEntries(data)
  return function(d, i)
    if i > #d then return nil end
    local sp = find(d, " ", i, true)
    if not sp then fail("malformed tree: no space after mode") end
    ---@cast sp integer
    local mode = 0
    for k = i, sp - 1 do
      local c = byte(d, k)
      failIf(c < 48 or c > 55, "malformed tree: bad mode")
      mode = mode * 8 + (c - 48)
    end
    local nul = find(d, "\0", sp + 1, true)
    if not nul then fail("malformed tree: unterminated name") end
    ---@cast nul integer
    failIf(nul + 20 > #d, "malformed tree: truncated object id")
    return nul + 21, mode, sub(d, sp + 1, nul - 1), sub(d, nul + 1, nul + 20)
  end, data, 1
end

return M
