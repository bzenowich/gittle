-- Errors, exit status, and the small helpers every module needs.
--
-- Everything gittle can explain to a user is a `GittleError`: a table raised
-- with `error`, carrying the message.  `main` catches it, prints
-- `gittle: <message>` and exits 128, which is git's status for a fatal error.
-- Anything else that escapes to `main` -- a string error from Lua itself -- is
-- a bug and gets its traceback.
--
-- A raised table rather than a string because Lua's own errors are strings
-- too, and "is this one ours?" has to be answerable: `catch` below rethrows
-- everything that is not a GittleError, which is what Nim's
-- `except GittleError` did.

local sys = require "sys"
local byte, char, sub, find, concat = string.byte, string.char, string.sub,
  string.find, table.concat

local M = {}

---@class GittleError
---@field msg string
local GittleError = {}
GittleError.__index = GittleError
GittleError.__tostring = function(e) return e.msg end

---A fatal error: printed as `gittle: <msg>`, exit status 128, as git's `die`.
---@param msg string
function M.fail(msg) error(setmetatable({ msg = msg }, GittleError), 0) end
local fail = M.fail

---`fail` when the condition holds.
---@param cond any
---@param msg string
function M.failIf(cond, msg)
  if cond then fail(msg) end
end

---Is this value a GittleError?
function M.isGittleError(e) return getmetatable(e) == GittleError end

---Run `fn(...)`; a GittleError comes back as `false, msg`, anything else is
---rethrown.  On success, `true` followed by `fn`'s results.  This is Nim's
---`try ... except GittleError`.
---@return boolean ok, any ...
function M.catch(fn, ...)
  local r = { pcall(fn, ...) }
  if r[1] then return unpack(r, 1, table.maxn(r)) end
  local e = r[2]
  if getmetatable(e) == GittleError then return false, e.msg end
  error(e, 0)
end

---Run `fn(...)`, then `cleanup()` whether or not it raised: Nim's `defer` and
---`finally`.  Errors are rethrown unchanged after the cleanup.
function M.finally(fn, cleanup, ...)
  local r = { pcall(fn, ...) }
  cleanup()
  if not r[1] then error(r[2], 0) end
  return unpack(r, 2, table.maxn(r))
end

---Exit with a status, flushing stdio first.  `os.exit` goes through C's
---`exit`, so 128 stays 128.
function M.exitWith(code)
  io.stdout:flush(); io.stderr:flush()
  os.exit(code)
end

-- -- output -------------------------------------------------------------------

local stdout = io.stdout
-- The file method as it was before gittle.lua wraps it (see there): `echo`
-- writes through this so that it does not trigger the wrapper's flush.
local rawWrite = getmetatable(io.stdout).__index.write

---True while stdout's buffer ends in `echo`ed text -- text Nim's `echo` would
---already have flushed (`system.nim:echoBinSafe` calls `fflush`).  gittle.lua's
---write wrapper flushes it before the next write to either stream, which
---orders the two streams as Nim does without a flush per line.
M.echoed = false

---Nim's `echo`: the arguments, concatenated, and a newline.
function M.echo(...)
  local n = select("#", ...)
  if n == 1 then rawWrite(stdout, (...), "\n")
  else rawWrite(stdout, concat({ ... }), "\n") end
  M.echoed = true
end

---Write a line to stderr.
function M.warn(s) io.stderr:write(s, "\n") end

-- -- quoting --------------------------------------------------------------------

-- The escapes git's `quote_c_style` writes, byte -> letter.
local cEscape = { [7] = "a", [8] = "b", [12] = "f", [10] = "n", [13] = "r",
                  [9] = "t", [11] = "v", [34] = '"', [92] = "\\" }

---Would `quotePath` wrap this in quotes?  A control byte, a byte above
---ASCII, a quote or a backslash.
---@param s string
function M.needsQuote(s) return find(s, '[%z\1-\31\127-\255"\\]') ~= nil end

---The escaped bytes, without the surrounding quotes.  A byte with no letter
---is three octal digits, always: `\3` followed by a digit would reparse as a
---different byte.
function M.quoteBody(s)
  return (s:gsub('[%z\1-\31\127-\255"\\]', function(c)
    local b = byte(c)
    local l = cEscape[b]
    if l then return "\\" .. l end
    return string.format("\\%03o", b)
  end))
end

---A path the way git prints one (`quote.c:quote_c_style`).
function M.quotePath(path)
  if not M.needsQuote(path) then return path end
  return '"' .. M.quoteBody(path) .. '"'
end

---A 32-bit field, big-endian, as four bytes; wraps mod 2^32 like git's
---`put_be32` (index stat fields can be wider than 32 bits).
---@param v integer
---@return string
function M.be32(v)
  return string.char(math.floor(v / 16777216) % 256, math.floor(v / 65536) % 256,
                     math.floor(v / 256) % 256, v % 256)
end

---A path as an output field, terminator included: `-z` makes the
---terminator a NUL *and* turns quoting off, as a pair.
function M.pathField(path, nulTerminated)
  if nulTerminated then return path .. "\0" end
  return M.quotePath(path) .. "\n"
end

-- hex digit value by byte, -1 for anything else
local hexv = {}
for i = 0, 255 do hexv[i] = -1 end
for i = 0, 9 do hexv[48 + i] = i end
for i = 0, 5 do hexv[97 + i] = 10 + i; hexv[65 + i] = 10 + i end

M.hexv = hexv

---Expand a git-style format string: `%(name)` calls `atom`, `%%` is a per
---cent, `%xx` is a byte in hex.
---@param format string
---@param atom fun(name: string): string
function M.interpolate(format, atom)
  local out, i, n = {}, 1, #format
  while i <= n do
    local p = find(format, "%", i, true)
    if not p then out[#out + 1] = sub(format, i); break end
    if p > i then out[#out + 1] = sub(format, i, p - 1) end
    local c = byte(format, p + 1)
    if c == 37 then
      out[#out + 1] = "%"; i = p + 2
    elseif c == 40 then
      local close = find(format, ")", p + 2, true)
      M.failIf(not close, "unterminated %( in format string")
      out[#out + 1] = atom(sub(format, p + 2, close - 1))
      i = close + 1
    else
      M.failIf(p + 2 > n, "unterminated % in format string")
      local hi, lo = hexv[byte(format, p + 1)], hexv[byte(format, p + 2)]
      M.failIf(hi < 0 or lo < 0,
        "bad %-escape '%" .. sub(format, p + 1, p + 2) .. "' in format string")
      out[#out + 1] = char(hi * 16 + lo)
      i = p + 3
    end
  end
  return concat(out)
end

---"Now", for every relative and human date; `GIT_TEST_DATE_NOW` overrides
---it (`date.c:get_time`).
function M.dateNow()
  local x = os.getenv("GIT_TEST_DATE_NOW")
  if x and x ~= "" then
    local n = tonumber((x:gsub("^%s+", ""):gsub("%s+$", "")))
    if n then return math.floor(n) end
  end
  return (sys.now())
end

-- -- files ----------------------------------------------------------------------

---Like `readFile`, but reports the path when it fails.
function M.readWholeFile(path)
  local data = sys.readFile(path)
  -- Nim's `readFile` says "cannot open: <path>" for any failure, a directory
  -- included (it fails at open there, where Lua's `io.open` succeeds).
  if not data then fail("cannot read '" .. path .. "': cannot open: " .. path) end
  return data
end

---The file's contents, or "" when there is no such file.  Most files under
---`.git` are optional and absence is their ordinary state.
function M.readIfExists(path) return sys.readFile(path) or "" end

local tmpSeq = 0

---Write via a temporary in the same directory plus `rename`, so a reader
---sees the old file or the complete new one.  `mode` defaults to 0444: a
---loose object never changes in place.
function M.writeFileAtomic(path, data, mode)
  local dir = path:match("^(.*)/[^/]*$") or "."
  tmpSeq = tmpSeq + 1
  local tmp = dir .. "/tmp_gittle_" .. sys.getpid() .. "_" .. tmpSeq
  local ok, err = pcall(function()
    sys.writeFile(tmp, data)
    sys.chmod(tmp, mode or 292)
    local rok, rerr = sys.rename(tmp, path)
    if not rok then error(rerr, 0) end
  end)
  if not ok then
    sys.unlink(tmp)
    if M.isGittleError(err) then error(err, 0) end
    fail("cannot write '" .. path .. "': " .. tostring(err))
  end
end

-- -- collections ---------------------------------------------------------------

---A stable sort, in place.  `table.sort` is not stable, and git's output
---orders are often "by key, then as found" -- Nim's `sort` is a merge sort,
---and so is this.  `lt(a, b)` is a strict less-than; default `<`.
---@generic T
---@param t T[]
---@param lt? fun(a: T, b: T): boolean
---@return T[]
function M.sortStable(t, lt)
  local n = #t
  if n < 2 then return t end
  lt = lt or function(a, b) return a < b end
  -- Already in order is the common case (a tree walked depth first is
  -- byte-sorted by full path; an index is sorted on disk): one pass and done.
  local sorted = true
  for i = 2, n do
    if lt(t[i], t[i - 1]) then sorted = false; break end
  end
  if sorted then return t end
  -- insertion sort for runs of 16, then bottom-up merges through a scratch array
  for lo = 1, n, 16 do
    local hi = math.min(lo + 15, n)
    for i = lo + 1, hi do
      local v, j = t[i], i - 1
      while j >= lo and lt(v, t[j]) do t[j + 1] = t[j]; j = j - 1 end
      t[j + 1] = v
    end
  end
  local src, dst = t, {}
  local width = 16
  while width < n do
    for lo = 1, n, 2 * width do
      local mid, hi = math.min(lo + width, n + 1), math.min(lo + 2 * width, n + 1)
      local i, j, k = lo, mid, lo
      while i < mid and j < hi do
        if lt(src[j], src[i]) then dst[k] = src[j]; j = j + 1
        else dst[k] = src[i]; i = i + 1 end
        k = k + 1
      end
      while i < mid do dst[k] = src[i]; i = i + 1; k = k + 1 end
      while j < hi do dst[k] = src[j]; j = j + 1; k = k + 1 end
    end
    src, dst = dst, src
    width = width * 2
  end
  if src ~= t then for i = 1, n do t[i] = src[i] end end
  return t
end

---Is `x` in the array?
function M.contains(t, x)
  for i = 1, #t do if t[i] == x then return true end end
  return false
end

---Append every element of `b` to `a`.
function M.extend(a, b)
  local n = #a
  for i = 1, #b do a[n + i] = b[i] end
  return a
end

---Binary search a sorted array: the first index whose element is not less
---than `x` (`#t + 1` when there is none).
function M.lowerBound(t, x, lt)
  local lo, hi = 1, #t + 1
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if (lt and lt(t[mid], x)) or (not lt and t[mid] < x) then lo = mid + 1
    else hi = mid end
  end
  return lo
end

return M
