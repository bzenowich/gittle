-- Shell-style glob matching -- **the** pattern matcher, for all of gittle.
--
-- `.gitignore` rules, command-line pathspecs and `for-each-ref` patterns are
-- one matcher with three thin adapters in front of it (ignore.lua,
-- pathspec.lua, reffilter.lua).  This is git's `wildmatch.c` cut down to the
-- syntax git's documentation promises:
--
--   `?`        one character
--   `*`        any run of characters
--   `**`       any run *including* `/`, in pathname mode, when it is a whole
--              component: `**/x`, `a/**/b`, `a/**`
--   `[abc]`    one of a set; `[a-z]` ranges, `[[:alpha:]]` POSIX classes,
--              `[!abc]` or `[^abc]` negated
--   `\x`       a literal `x`
--
-- Two flags distinguish the dialects, passed as a set table:
-- `{pathname = true}` makes `*` and `?` refuse to cross a `/` (`**` is the
-- opt-out); `{ignoreCase = true}` folds ASCII case on every comparison.
--
-- Matching is recursive with a backtracking `*`, as git's own matcher is.
--
-- Lua note: positions below are **0-based offsets**, as in the Nim, and every
-- byte is read as `byte(s, i + 1)`.  Keeping the Nim's arithmetic verbatim
-- was judged safer than re-deriving every boundary test 1-based.

local byte, find = string.byte, string.find

local M = {}

---@alias GlobFlags {pathname: boolean?, ignoreCase: boolean?}

local SLASH, STAR, QUES, LBRACK, RBRACK, BSLASH, BANG, CARET, DASH, COLON =
  47, 42, 63, 91, 93, 92, 33, 94, 45, 58

---The byte lower-cased when matching case-insensitively.
local function foldIf(c, fold)
  if fold and c >= 65 and c <= 90 then return c + 32 end
  return c
end

local function inr(c, lo, hi) return c >= lo and c <= hi end

-- git's locale-free ASCII classes (`sane-ctype.h`): `space` is \t \n \r and
-- the space (no \v, \f), and nothing at or above 0x80 is in any class.
local CLASSES = {
  alnum = function(t) return inr(t, 48, 57) or inr(t, 65, 90) or inr(t, 97, 122) end,
  alpha = function(t) return inr(t, 65, 90) or inr(t, 97, 122) end,
  blank = function(t) return t == 32 or t == 9 end,
  cntrl = function(t) return t <= 31 or t == 127 end,
  digit = function(t) return inr(t, 48, 57) end,
  graph = function(t) return inr(t, 33, 126) end,
  lower = function(t) return inr(t, 97, 122) end,
  print = function(t) return inr(t, 32, 126) end,
  punct = function(t) return inr(t, 33, 47) or inr(t, 58, 64) or inr(t, 91, 96) or inr(t, 123, 126) end,
  space = function(t) return t == 9 or t == 10 or t == 13 or t == 32 end,
  upper = function(t, fold) return inr(t, 65, 90) or (fold and inr(t, 97, 122)) end,
  xdigit = function(t) return inr(t, 48, 57) or inr(t, 65, 70) or inr(t, 97, 102) end,
}

---Match one `[...]` expression at 0-based `pi` against byte `ch`.  Returns
---whether it matched and the offset just past the `]`.  A transcription of
---the `case '['` arm of `wildmatch.c:dowild`, quirks included: `]` first and
---`-` first, last or after a range are literals; `[:name:]` is a POSIX class
---(a `[:` with no `:]` is a literal `[`, an unknown name matches nothing);
---case folding folds the text and not the set, so `[a]` matches `A` and `[A]`
---matches neither, while a range also tries the text's upper case.  An
---unterminated class or trailing `\` matches nothing (nil).
---@return boolean matched, integer? next
local function matchClass(pat, pi, ch, fold)
  local n = #pat
  local function at(k) if k < n then return byte(pat, k + 1) end return 0 end
  local t = foldIf(ch, fold)
  local i = pi + 1
  local negated = at(i) == BANG or at(i) == CARET
  if negated then i = i + 1 end
  local matched, prev = false, 0   -- prev: the last literal member, a range's low end
  local c = at(i)
  while true do
    if c == 0 then return false, nil end
    if c == BSLASH then
      i = i + 1
      c = at(i)
      if c == 0 then return false, nil end
      if t == c then matched = true end
    elseif c == DASH and prev ~= 0 and at(i + 1) ~= 0 and at(i + 1) ~= RBRACK then
      i = i + 1
      c = at(i)
      if c == BSLASH then
        i = i + 1
        c = at(i)
        if c == 0 then return false, nil end
      end
      if prev <= t and t <= c then
        matched = true
      elseif fold and t >= 97 and t <= 122 and prev <= t - 32 and t - 32 <= c then
        matched = true
      end
      c = 0                          -- a range cannot be the low end of another
    elseif c == LBRACK and at(i + 1) == COLON then
      local e = i + 2
      while at(e) ~= 0 and at(e) ~= RBRACK do e = e + 1 end
      if at(e) == 0 then return false, nil end
      if e - (i + 2) - 1 < 0 or byte(pat, e) ~= COLON then
        if t == LBRACK then matched = true end   -- no `:]`: a literal `[`
      else
        local cls = CLASSES[pat:sub(i + 3, e - 1)]
        if not cls then return false, nil end
        if cls(t, fold) then matched = true end
        i = e
        c = 0
      end
    elseif t == c then
      matched = true
    end
    prev = c
    i = i + 1
    c = at(i)
    if c == RBRACK then break end
  end
  return matched ~= negated, i + 1
end

---Match `pat[pi..]` against the whole of `s[si..]` (0-based offsets).
local function matchFrom(pat, pi, s, si, pathname, fold)
  local pn, sn = #pat, #s
  local p, i = pi, si
  while p < pn do
    local pc = byte(pat, p + 1)
    if pc == STAR then
      -- A run of stars is one wildcard; two or more (`**`) may cross a `/` in
      -- pathname mode only as a whole component.  `***` behaves like `**`.
      local star = p
      while p < pn and byte(pat, p + 1) == STAR do p = p + 1 end
      local nextc = byte(pat, p + 1)
      local component = (star == 0 or byte(pat, star) == SLASH) and
        (p >= pn or nextc == SLASH or
         (nextc == BSLASH and p + 1 < pn and byte(pat, p + 2) == SLASH))
      local crossSlash = not pathname or (p - star >= 2 and component)
      -- `**/` is "zero or more directories", and zero is tried apart
      -- (`wildmatch.c:dowild`, the `<star star slash>` comment).
      if pathname and crossSlash and p < pn and nextc == SLASH and
         matchFrom(pat, p + 1, s, i, pathname, fold) then
        return true
      end
      -- A trailing star takes the whole rest, provided it is allowed to.
      if p >= pn then return crossSlash or find(s, "/", i + 1, true) == nil end
      local j = i
      while true do
        if matchFrom(pat, p, s, j, pathname, fold) then return true end
        if j >= sn then return false end
        if not crossSlash and byte(s, j + 1) == SLASH then return false end
        j = j + 1
      end
    elseif pc == QUES or pc == LBRACK then
      -- Exactly one character, never a `/` in pathname mode.
      if i >= sn or (pathname and byte(s, i + 1) == SLASH) then return false end
      if pc == QUES then
        p = p + 1
      else
        local ok, nxt = matchClass(pat, p, byte(s, i + 1), fold)
        if not ok then return false end
        p = nxt
      end
      i = i + 1
    else
      local c = pc
      if c == BSLASH then
        p = p + 1
        if p >= pn then return false end    -- a trailing backslash matches nothing
        c = byte(pat, p + 1)
      end
      if i >= sn or foldIf(c, fold) ~= foldIf(byte(s, i + 1), fold) then return false end
      p = p + 1
      i = i + 1
    end
  end
  return i == sn
end

---Does the whole of `s` match `pattern`?
---@param pattern string
---@param s string
---@param flags? GlobFlags
---@return boolean
function M.globMatch(pattern, s, flags)
  local pathname, fold = false, false
  if flags then pathname, fold = flags.pathname == true, flags.ignoreCase == true end
  return matchFrom(pattern, 0, s, 0, pathname, fold)
end

return M
