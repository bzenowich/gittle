-- String helpers: the parts of Nim's `strutils` gittle uses, on Lua strings.
--
-- Everything here is byte-oriented and pattern-free on its inputs: a path
-- or a ref name containing `%` or `.` must never be read as a Lua pattern,
-- so every search is a *plain* `find`.  Positions are 1-based, as Lua's are;
-- a search that fails returns nil, not -1.

local byte, sub, find, rep, concat = string.byte, string.sub, string.find,
  string.rep, table.concat

local M = {}

---Does `s` begin with `p`?
---@param s string
---@param p string
function M.startsWith(s, p) return sub(s, 1, #p) == p end

---Does `s` end with `p`?
---@param s string
---@param p string
function M.endsWith(s, p) return p == "" or sub(s, -#p) == p end

---Plain find of a substring, from `init`; the start index or nil.
---@return integer?
function M.find(s, needle, init) return (find(s, needle, init or 1, true)) end

---The last occurrence of a plain substring, or nil.
---@return integer?
function M.rfind(s, needle)
  local last, i = nil, 1
  while true do
    local p = find(s, needle, i, true)
    if not p then return last end
    last, i = p, p + 1
  end
end

---Does `s` contain the plain substring?
function M.contains(s, needle) return find(s, needle, 1, true) ~= nil end

---Strip ASCII whitespace from both ends (Nim's `strip`); `chars` is an
---optional Lua character-class body, e.g. "%-" to strip dashes.
function M.strip(s, chars)
  local c = chars or "%s"
  return (s:gsub("^[" .. c .. "]+", ""):gsub("[" .. c .. "]+$", ""))
end
function M.rstrip(s) return (s:gsub("%s+$", "")) end

---Split on a plain separator (Nim's `split(s, sep)`): "a,,b" gives
---{"a", "", "b"} and "" gives {""}.
---@return string[]
function M.split(s, sep)
  local out, i, n = {}, 1, #sep
  while true do
    local p = find(s, sep, i, true)
    if not p then out[#out + 1] = sub(s, i); return out end
    out[#out + 1] = sub(s, i, p - 1)
    i = p + n
  end
end

---Split on runs of whitespace, dropping empty fields (Nim's `splitWhitespace`).
---@return string[]
function M.splitWhitespace(s)
  local out = {}
  for w in s:gmatch("%S+") do out[#out + 1] = w end
  return out
end

---Nim's `splitLines`: on "\n", "\r\n" or "\r"; "a\n" gives {"a", ""}.
---@return string[]
function M.splitLines(s)
  local out, i = {}, 1
  while true do
    local p = find(s, "[\r\n]", i)
    if not p then out[#out + 1] = sub(s, i); return out end
    out[#out + 1] = sub(s, i, p - 1)
    if byte(s, p) == 13 and byte(s, p + 1) == 10 then i = p + 2 else i = p + 1 end
  end
end

---Iterate the lines of `s` split on "\n" only, without the terminator; a
---trailing newline does not produce an empty last line.
---@return fun(): string?
function M.lines(s)
  local i, n = 1, #s
  return function()
    if i > n then return nil end
    local p = find(s, "\n", i, true)
    local line
    if p then line = sub(s, i, p - 1); i = p + 1
    else line = sub(s, i); i = n + 1 end
    return line
  end
end

M.join = concat

---Replace every plain occurrence of `a` with `b`.
function M.replace(s, a, b)
  if a == "" then return s end
  local out, i, n = {}, 1, #a
  while true do
    local p = find(s, a, i, true)
    if not p then out[#out + 1] = sub(s, i); break end
    out[#out + 1] = sub(s, i, p - 1)
    out[#out + 1] = b
    i = p + n
  end
  return concat(out)
end

M.lower = string.lower
M.upper = string.upper

---ASCII digits only, possibly with a sign; nil otherwise (Nim's `parseInt`
---raising becomes a nil).
---@return integer?
function M.parseInt(s)
  if not s:match("^[+-]?%d+$") then return nil end
  return tonumber(s)
end

---Is every byte an ASCII digit (and there is at least one)?
function M.allDigits(s) return s:match("^%d+$") ~= nil end

---Pad on the right to `width` (Nim's `alignLeft`).
function M.alignLeft(s, width, pad)
  if #s >= width then return s end
  return s .. rep(pad or " ", width - #s)
end

---Pad on the left to `width` (Nim's `align`).
function M.align(s, width, pad)
  if #s >= width then return s end
  return rep(pad or " ", width - #s) .. s
end

---`n` spaces.
function M.spaces(n) if n <= 0 then return "" end return rep(" ", n) end

---Count the plain occurrences of a single byte.
function M.countByte(s, c)
  local n, i = 0, 1
  while true do
    local p = find(s, c, i, true)
    if not p then return n end
    n, i = n + 1, p + 1
  end
end

return M
