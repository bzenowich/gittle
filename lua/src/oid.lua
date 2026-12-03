-- Object IDs: 20 raw bytes, as a Lua string, with hex only at the edges.
--
-- This is the first and most consequential Lua-centric choice in the port.
-- Nim held an ID as `array[20, byte]` in an object, and needed its own `==`,
-- `cmp`, `hash` and `$` to make it usable.  A Lua string of 20 bytes gets all
-- of that from the VM:
--
-- * **Equality is a pointer compare.**  Lua interns strings, so two equal IDs
--   are the same object; `a == b` costs nothing whatever their bytes.
-- * **It is a table key as it stands.**  `Table[Oid, T]` and `HashSet[Oid]`
--   become plain Lua tables indexed by the ID, using the hash computed once
--   when the string was interned.
-- * **`<` is byte order.**  LuaJIT compares strings with a byte-wise
--   `memcmp`-style loop (not `strcoll`), which is the order pack indexes and
--   `packed-refs` use.
-- * **It crosses the FFI for free.**  A string converts to `const char *`, so
--   the pack index search hands the ID straight to `memcmp` against mapped
--   memory.
--
-- Binary rather than hex because 420,000 of them sit in a pack index and
-- most never need printing.  `hex` converts at the edge.
--
-- An abbreviation (`OidPrefix`) is simply its lowercase hex string: odd
-- lengths need no special half-byte handling when the comparison is done on
-- hex, and `lowerBound` gives the binary search its starting point.

local ffi, sha1, bit = require "ffi", require "sha1", require "bit"
local band, rshift = bit.band, bit.rshift
local util = require "util"
local byte, char, sub, format, rep = string.byte, string.char, string.sub,
  string.format, string.rep

local M = {}

M.len = 20
M.hexLen = 40

---@alias Oid string  20 raw bytes

---The all-zero ID: a ref that does not exist, a side of a diff that is absent.
---@type Oid
M.null = rep("\0", 20)

---@param o Oid
function M.isNull(o) return o == M.null end

-- Hex goes through a reused 40-byte FFI buffer: every loose-object path
-- and every line of `rev-list` output needs one, and this is 11x a `gsub`.
local hexOf = {}
for i = 0, 255 do hexOf[char(i)] = format("%02x", i) end
local hexBuf = ffi.new("char[40]")
local digits = ffi.new("const char[16]", "0123456789abcdef")

---Forty lowercase hex digits (Nim's `$`); two per byte for a shorter string.
---@param o Oid
---@return string
function M.hex(o)
  local p, n = ffi.cast("const uint8_t *", o), #o   -- a prefix may be shorter
  for i = 0, n - 1 do
    local b = p[i]
    hexBuf[2 * i] = digits[rshift(b, 4)]
    hexBuf[2 * i + 1] = digits[band(b, 15)]
  end
  return ffi.string(hexBuf, 2 * n)
end

local hexv = util.hexv

---Strict: exactly 40 hex digits, else nil.
---@param s string
---@return Oid?
function M.tryParse(s)
  if #s ~= 40 then return nil end
  local out = {}
  for i = 1, 20 do
    local hi, lo = hexv[byte(s, 2 * i - 1)], hexv[byte(s, 2 * i)]
    if hi < 0 or lo < 0 then return nil end
    out[i] = hi * 16 + lo
  end
  return char(unpack(out))
end

---Forty hex digits or a fatal error.
---@param s string
---@return Oid
function M.parse(s)
  local o = M.tryParse(s)
  if not o then util.fail("not a valid object name: " .. s) end
  return o
end

---An abbreviation of 1..40 hex digits, lowercased; nil if it is not one.
---@param s string
---@return string?
function M.tryParsePrefix(s)
  if #s == 0 or #s > 40 or s:find("[^0-9a-fA-F]") then return nil end
  return s:lower()
end

---Does `o` begin with the abbreviation `p` (lowercase hex)?
---@param p string
---@param o Oid
function M.matches(p, o)
  local whole = math.floor(#p / 2)
  if whole > 0 and sub(M.hex(sub(o, 1, whole)), 1, 2 * whole) ~= sub(p, 1, 2 * whole) then
    return false
  end
  if #p % 2 == 1 then return sub(hexOf[sub(o, whole + 1, whole + 1)], 1, 1) == sub(p, -1) end
  return true
end

---The smallest ID the abbreviation can name; the pack index searches from
---here.
---@param p string
---@return Oid
function M.lowerBound(p)
  local padded = p .. rep("0", 40 - #p)
  return M.tryParse(padded) --[[@as Oid]]
end

M.sha1 = sha1
return M
