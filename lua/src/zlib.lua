-- zlib, through the FFI: the one linked dependency, as in the Nim build.
--
-- Every object git stores is a zlib stream, loose or packed, and the pack
-- format adds one requirement the convenience functions do not meet: an
-- object in a pack has no stored compressed length, so the reader has to
-- learn *where the stream ended* from zlib itself.  That is why inflation is
-- done through a `z_stream` and its `avail_in`, and why every entry point
-- takes a pointer and a length -- a memory-mapped pack or a Lua string,
-- neither copied.

local ffi, util = require "ffi", require "util"

ffi.cdef [[
typedef struct gittle_z_stream {
  const uint8_t *next_in; unsigned avail_in; unsigned long total_in;
  uint8_t *next_out; unsigned avail_out; unsigned long total_out;
  const char *msg; void *state; void *zalloc; void *zfree; void *opaque;
  int data_type; unsigned long adler; unsigned long reserved;
} gittle_z_stream;
int inflateInit2_(gittle_z_stream *s, int windowBits, const char *version, int size);
int inflate(gittle_z_stream *s, int flush);
int inflateEnd(gittle_z_stream *s);
int inflateReset(gittle_z_stream *s);
unsigned long compressBound(unsigned long n);
int compress2(uint8_t *dest, unsigned long *destLen, const uint8_t *src,
              unsigned long srcLen, int level);
unsigned long crc32(unsigned long crc, const uint8_t *buf, unsigned len);
]]

local Z = ffi.load("z")
local Z_OK, Z_STREAM_END, Z_BUF_ERROR = 0, 1, -5

local M = {}
M.BEST_SPEED = 1

-- One inflater, reset between uses: `inflateInit` allocates a 32 KiB window
-- and a pack read does it per object, so reusing it matters.
---@class ZStream: ffi.cdata*
---@field next_in ffi.cdata*
---@field avail_in integer
---@field next_out ffi.cdata*
---@field avail_out integer
---@field msg ffi.cdata*

local strm = ffi.new("gittle_z_stream") --[[@as ZStream]]
local live = false

local function failZ(code, what)
  local m = strm.msg ~= nil and (": " .. ffi.string(strm.msg)) or ""
  util.fail(what .. " failed (" .. code .. ")" .. m)
end

local function reset()
  if live then
    Z.inflateReset(strm)
  else
    local rc = Z.inflateInit2_(strm, 15, "1.2.11", ffi.sizeof(strm))
    if rc ~= Z_OK then failZ(rc, "inflateInit2") end
    live = true
  end
end

local outbuf, outcap = nil, 0

---Inflate from `src`/`srcLen`.  `limit` < 0 means everything; otherwise
---stop after that many bytes.  `drain` insists the stream end right there
---(the declared size is exact).  Returns the data and the bytes consumed.
---@return string data, integer consumed, boolean finished
local function inflateInto(src, srcLen, limit, drain)
  reset()
  local cap = limit >= 0 and limit or math.max(srcLen * 4, 4096)
  if cap < 1 then cap = 1 end
  if outcap < cap then outbuf = ffi.new("uint8_t[?]", cap); outcap = cap end
  local buf = outbuf
  strm.next_in = ffi.cast("const uint8_t *", src)
  strm.avail_in = srcLen
  local outPos, finished = 0, false
  while not finished and (limit < 0 or outPos < limit) do
    if outPos == cap then
      local nb = ffi.new("uint8_t[?]", cap * 2)
      ffi.copy(nb, buf, outPos)
      buf, cap = nb, cap * 2
      outbuf, outcap = nb, cap
    end
    strm.next_out = buf + outPos
    strm.avail_out = cap - outPos
    local inBefore = strm.avail_in
    local rc = Z.inflate(strm, 0)
    local produced = (cap - outPos) - strm.avail_out
    outPos = outPos + produced
    if rc == Z_STREAM_END then finished = true
    elseif rc ~= Z_OK and rc ~= Z_BUF_ERROR then failZ(rc, "inflate") end
    if produced == 0 and strm.avail_in == inBefore then break end
  end
  if drain and not finished then
    local scratch = ffi.new("uint8_t[1]")
    while not finished do
      strm.next_out = scratch
      strm.avail_out = 1
      local inBefore = strm.avail_in
      local rc = Z.inflate(strm, 0)
      util.failIf(strm.avail_out == 0, "zlib stream is longer than its declared size")
      if rc == Z_STREAM_END then finished = true
      elseif rc ~= Z_OK and rc ~= Z_BUF_ERROR then failZ(rc, "inflate") end
      util.failIf(not finished and strm.avail_in == inBefore, "truncated zlib stream")
    end
  end
  return ffi.string(buf, outPos), srcLen - strm.avail_in, finished
end

---At most `maxOut` bytes from the front of a stream: a loose header.
---@return string
function M.inflatePrefix(src, srcLen, maxOut) return (inflateInto(src, srcLen, maxOut, false)) end

---The whole stream.
---@return string
function M.inflateAll(src, srcLen) return (inflateInto(src, srcLen, -1, false)) end

-- A second output buffer, for `inflateExactBuf`: its result is read in place
-- by the caller (a pack reader hashing or delta-applying it), so it must not
-- be the one `inflateInto` reuses.
local exbuf, excap = nil, 0

---`inflateExact` without making a Lua string: inflate exactly `outLen` bytes
---into an internal buffer and return a pointer to it, valid until the next
---call, and the compressed bytes consumed.  The pack reader's hot path --
---a delta is applied and a fresh object hashed straight from here.
---
---One `inflate` call with `Z_FINISH` and one spare byte of output: a stream
---that ends exactly at `outLen` reports `Z_STREAM_END` with the spare byte
---unused, and one that is longer fills it.
---@return ffi.cdata* data, integer consumed
function M.inflateExactBuf(src, srcLen, outLen)
  reset()
  if srcLen > 0xFFFFFFFF then srcLen = 0xFFFFFFFF end -- `avail_in` is 32 bits
  if excap < outLen + 1 then
    excap = math.max(outLen + 1, 2 * excap, 65536)
    exbuf = ffi.new("uint8_t[?]", excap)
  end
  strm.next_in = ffi.cast("const uint8_t *", src)
  strm.avail_in = srcLen
  strm.next_out = exbuf
  strm.avail_out = outLen + 1
  while true do
    local rc = Z.inflate(strm, 4 --[[Z_FINISH]])
    local produced = outLen + 1 - strm.avail_out
    if rc == Z_STREAM_END then
      util.failIf(produced ~= outLen, "truncated zlib stream")
      break
    end
    util.failIf(produced > outLen, "zlib stream is longer than its declared size")
    if rc == Z_BUF_ERROR then util.fail("truncated zlib stream") end
    if rc ~= Z_OK then failZ(rc, "inflate") end
  end
  return exbuf, srcLen - strm.avail_in
end

---Compress a Lua string at `level`.
---@param s string
---@param level integer
---@return string
function M.deflate(s, level)
  local bound = Z.compressBound(#s)
  local out = ffi.new("uint8_t[?]", bound)
  local len = ffi.new("unsigned long[1]", bound)
  local rc = Z.compress2(out, len, s, #s, level)
  util.failIf(rc ~= Z_OK, "compress2 failed (" .. rc .. ")")
  return ffi.string(out, len[0])
end

---CRC-32 of `len` bytes at `p` (a pointer or a string), continuing `crc`.
---@return integer
function M.crc32(p, len, crc)
  return tonumber(Z.crc32(crc or 0, ffi.cast("const uint8_t *", p), len))
end

return M
