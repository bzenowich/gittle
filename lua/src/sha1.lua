-- SHA-1, in LuaJIT.
--
-- R4: one hash.  The digest names every object, so it is on the hot path of
-- `hash-object`, `write-tree`, `index-pack` and every pack checksum.  It is
-- written for the JIT: the block is read through an FFI `uint8_t *` (no
-- per-byte `string.byte` calls), the message schedule lives in an `int32_t`
-- array, and all arithmetic is `bit` ops on 32-bit values -- `bit.tobit`
-- after an addition is the wrap-around Nim's `uint32` got for free.  The
-- state words are signed in Lua's view and unsigned in SHA-1's; only the
-- final big-endian serialisation cares, and `bit.band(x, 0xff)` does not.
--
-- A digest is returned as a 20-byte Lua string, which is also exactly what
-- an object ID is (oid.lua).

local ffi, bit = require "ffi", require "bit"
local band, bor, bxor, bnot, rol, tobit, rshift, bswap =
  bit.band, bit.bor, bit.bxor, bit.bnot, bit.rol, bit.tobit, bit.rshift, bit.bswap
local char = string.char

local M = {}

-- The compression function is generated as source and `load`ed once: all 80
-- rounds unrolled, the variable rotation done by renaming instead of moving,
-- and the message schedule kept in 16 rolling locals instead of an array.
-- Trace-compiled, that is straight-line register code -- 2.7x the looped
-- version (430 MB/s against 160), which matters because index-pack hashes
-- every byte of a clone.  f() for rounds 0-19 and 40-59 uses the usual
-- bitwise identities; the constants for 40-79 are written signed.
local function generate()
  local L = { "local band, bor, bxor, rol, tobit, bswap = ...",
              "return function(h, p32)" }
  for i = 0, 15 do L[#L + 1] = ("local w%d = bswap(p32[%d])"):format(i, i) end
  L[#L + 1] = "local a, b, c, d, e = h[0], h[1], h[2], h[3], h[4]"
  local v = { "a", "b", "c", "d", "e" }
  for i = 0, 79 do
    local A, B, C, D, E = v[1], v[2], v[3], v[4], v[5]
    local w = "w" .. (i % 16)
    if i >= 16 then
      L[#L + 1] = ("%s = rol(bxor(w%d, w%d, w%d, %s), 1)")
        :format(w, (i - 3) % 16, (i - 8) % 16, (i - 14) % 16, w)
    end
    local f, k
    if i < 20 then f, k = ("bxor(%s, band(%s, bxor(%s, %s)))"):format(D, B, C, D), "0x5A827999"
    elseif i < 40 then f, k = ("bxor(%s, %s, %s)"):format(B, C, D), "0x6ED9EBA1"
    elseif i < 60 then f, k = ("bor(band(%s, %s), band(%s, bor(%s, %s)))"):format(B, C, D, B, C), "-0x70E44324"
    else f, k = ("bxor(%s, %s, %s)"):format(B, C, D), "-0x359D3E2A" end
    L[#L + 1] = ("%s = tobit(rol(%s, 5) + %s + %s + %s + %s); %s = rol(%s, 30)")
      :format(E, A, f, E, k, w, B, B)
    v = { E, A, B, C, D }
  end
  L[#L + 1] = ("h[0] = tobit(h[0] + %s); h[1] = tobit(h[1] + %s); h[2] = tobit(h[2] + %s);"
    .. " h[3] = tobit(h[3] + %s); h[4] = tobit(h[4] + %s)"):format(v[1], v[2], v[3], v[4], v[5])
  L[#L + 1] = "end"
  local chunk = assert(load(table.concat(L, "\n"), "=sha1-compress"))
  return chunk(band, bor, bxor, rol, tobit, bswap)
end

local block = generate()

---Compress one 64-byte block at `p` into the state array `h`.
---@param h ffi.cdata*  int32_t[5]
---@param p ffi.cdata*  const uint8_t *
local function compress(h, p)
  block(h, ffi.cast("const int32_t *", p)) -- x86-64 tolerates unaligned loads
end

---@class Sha1Ctx
---@field h ffi.cdata*    int32_t[5]
---@field buf ffi.cdata*  uint8_t[64], a partial block
---@field used integer    bytes in `buf`
---@field total integer   message length so far
local Ctx = {}
Ctx.__index = Ctx

---A fresh context.
---@return Sha1Ctx
function M.new()
  local h = ffi.new("int32_t[5]")
  h[0], h[1], h[2], h[3], h[4] =
    tobit(0x67452301), tobit(0xEFCDAB89), tobit(0x98BADCFE),
    tobit(0x10325476), tobit(0xC3D2E1F0)
  return setmetatable({ h = h, buf = ffi.new("uint8_t[64]"), used = 0, total = 0 }, Ctx)
end

---Feed `len` bytes at pointer `p`: the form a memory-mapped pack wants.
---@param p ffi.cdata*
---@param len integer
function Ctx:updatePtr(p, len)
  p = ffi.cast("const uint8_t *", p)
  self.total = self.total + len
  local i = 0
  local used, buf = self.used, self.buf
  if used > 0 then
    local n = math.min(64 - used, len)
    ffi.copy(buf + used, p, n)
    used, i = used + n, n
    if used == 64 then compress(self.h, buf); used = 0 end
  end
  local h = self.h
  while len - i >= 64 do
    compress(h, p + i)
    i = i + 64
  end
  if i < len then
    ffi.copy(buf + used, p + i, len - i)
    used = used + (len - i)
  end
  self.used = used
end

---Feed a Lua string.
---@param s string
function Ctx:update(s) self:updatePtr(ffi.cast("const uint8_t *", s), #s) end

---The digest, as a 20-byte string.  The context is spent afterwards.
---@return string
function Ctx:finish()
  local bits = self.total * 8
  local padLen = self.used < 56 and 56 - self.used or 120 - self.used
  local pad = ffi.new("uint8_t[72]")
  pad[0] = 0x80
  -- 64-bit big-endian length; a double holds it exactly up to 2^53 bits
  for i = 7, 0, -1 do
    pad[padLen + i] = bits % 256
    bits = math.floor(bits / 256)
  end
  self:updatePtr(pad, padLen + 8)
  local h, out = self.h, {}
  for i = 0, 4 do
    local x = h[i]
    out[i + 1] = char(band(rshift(x, 24), 255), band(rshift(x, 16), 255),
                      band(rshift(x, 8), 255), band(x, 255))
  end
  return table.concat(out)
end

---The digest of one string.
---@param s string
---@return string
function M.digest(s)
  local c = M.new()
  c:update(s)
  return c:finish()
end

return M
