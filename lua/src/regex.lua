-- Regular expressions: the libc ones, through the FFI.
--
-- git itself uses libc's `regcomp`/`regexec` wherever libc has
-- `REG_STARTEND` (`compat/regex/` is only for platforms without it), so this
-- is the whole engine: a binding, not an implementation (plan.md §6.4).
--
-- Two callers: `log --grep/--author/--committer` match a whole message or
-- identity (`matches`); `grep --color` asks where in a selected line the
-- match sits (`matchLine`), and both need an invalid pattern refused with
-- libc's own message, which is git's.
--
-- **`REG_STARTEND`** passes the subject as pointer + length, so a line need
-- not be copied out and NUL-terminated.  **`REG_NEWLINE`** makes `.` and
-- negated classes stop at a newline, as in `grep.c:compile_regexp`.
--
-- The trap: under `REG_STARTEND`, `^` anchors to the true start of the
-- buffer, not to `rm_so`.  So the pointer handed over *is* the start of the
-- slice and the offsets are `0 .. len`, which is what git does too.
--
-- The layout is glibc x86-64, checked with a C compiler against <regex.h>:
-- `sizeof(regex_t)` 64, `regoff_t` int, REG_EXTENDED 1, REG_ICASE 2,
-- REG_NEWLINE 4, REG_STARTEND 4 (an eflag), REG_NOMATCH 1.  The Lua differs
-- from the Nim in one way: the compiled pattern is freed (`regfree`) by the
-- garbage collector rather than leaked.

local ffi, util = require "ffi", require "util"

ffi.cdef [[
typedef struct { uint64_t opaque[8]; } gittle_regex_t;
typedef struct { int rm_so, rm_eo; } gittle_regmatch_t;
int gittle_regcomp(gittle_regex_t *preg, const char *pattern, int cflags) __asm__("regcomp");
int gittle_regexec(const gittle_regex_t *preg, const char *s, size_t nmatch,
                   gittle_regmatch_t *pmatch, int eflags) __asm__("regexec");
size_t gittle_regerror(int errcode, const gittle_regex_t *preg, char *buf,
                       size_t size) __asm__("regerror");
void gittle_regfree(gittle_regex_t *preg) __asm__("regfree");
]]
local C = ffi.C
assert(ffi.sizeof("gittle_regex_t") == 64, "regex_t layout")

local REG_EXTENDED, REG_ICASE, REG_NEWLINE = 1, 2, 4
local REG_STARTEND, REG_NOMATCH = 4, 1

local M = {}

---@class Regex
---@field re ffi.cdata*  the compiled libc `regex_t`

---`-F`: the ERE that matches `s` and nothing else -- every metacharacter
---backslashed, `\` included (`grep.c:is_fixed` skips the engine instead;
---gittle keeps one search routine).
local function ereQuote(s) return (s:gsub("[%.%[%]{}()%*%+%?%^%$|\\]", "\\%0")) end

---The first backslashed BRE operator in `pattern` (`\|`, `\+`, `\?`, `\(`,
---`\)`, `\{`, `\}`), or "".  git's default dialect reads these as operators,
---gittle's (always ERE) as literals -- the one way the two read a pattern
---differently without an error.  Inside a bracket expression a backslash is
---ordinary in both, so `[\|]` is skipped.
local function breOperator(pattern)
  local i, n = 1, #pattern
  while i <= n do
    local c = pattern:sub(i, i)
    if c == "\\" then
      local nx = pattern:sub(i + 1, i + 1)
      if nx ~= "" and ("|+?(){}"):find(nx, 1, true) then return pattern:sub(i, i + 1) end
      i = i + 2
    elseif c == "[" then
      -- `]` straight after `[` or `[^` is a member, not the end.
      i = i + 1
      if pattern:sub(i, i) == "^" then i = i + 1 end
      if pattern:sub(i, i) == "]" then i = i + 1 end
      while i <= n and pattern:sub(i, i) ~= "]" do i = i + 1 end
      i = i + 1
    else
      i = i + 1
    end
  end
  return ""
end

---Compile, or fail with libc's own message (exactly what git prints after
---its prefix, because git calls the same function).  `extended` says the
---user passed `-E`; without it a pattern whose meaning differs between BRE
---and ERE is refused (`breOperator`).
---@param pattern string
---@param icase? boolean
---@param fixed? boolean
---@param extended? boolean
---@return Regex
function M.compileRegex(pattern, icase, fixed, extended)
  if not fixed and not extended then
    local op = breOperator(pattern)
    if op ~= "" then
      util.fail("'" .. op .. "' in '" .. pattern .. "' is a basic-regexp operator, " ..
                "and gittle's patterns are extended (plan.md §6.4): write it " ..
                "without the backslash and pass -E, or use '[" .. op:sub(2, 2) ..
                "]' for the literal character")
    end
  end
  local re = ffi.new("gittle_regex_t")
  local flags = REG_EXTENDED + REG_NEWLINE
  if icase then flags = flags + REG_ICASE end
  local pat = fixed and ereQuote(pattern) or pattern
  local rc = C.gittle_regcomp(re, pat, flags)
  if rc ~= 0 then
    local buf = ffi.new("char[1024]")
    C.gittle_regerror(rc, re, buf, 1024)
    util.fail("invalid regular expression '" .. pattern .. "': " .. ffi.string(buf))
  end
  ffi.gc(re, C.gittle_regfree)
  return { re = re }
end

---@class RegMatch: ffi.cdata*
---@field rm_so integer
---@field rm_eo integer
local match = ffi.new("gittle_regmatch_t") --[[@as RegMatch]]

---Where does the pattern first match inside `data:sub(start, stop)`
---(1-based, inclusive, as `string.sub`)?  Returns `hit, so, eo`, with `so`
---and `eo` 0-based offsets *relative to `start`* -- the matched text is
---`data:sub(start + so, start + eo - 1)`.  The subject begins at `start`, so
---`^` anchors there; a slice past the end is the empty subject.
---@param re Regex
---@param data string
---@param start integer
---@param stop integer
---@return boolean hit, integer so, integer eo
function M.matchLine(re, data, start, stop)
  match.rm_so = 0
  match.rm_eo = stop - start + 1
  local base
  if start > #data then base = ffi.cast("const char *", "")
  else base = ffi.cast("const char *", data) + (start - 1) end
  if C.gittle_regexec(re.re, base, 1, match, REG_STARTEND) == REG_NOMATCH then
    return false, 0, 0
  end
  return true, match.rm_so, match.rm_eo
end

---The whole string as one subject -- `log --grep` and `--author`.
---`REG_NEWLINE` keeps a multi-line message line-oriented, so `^Signed-off-by`
---finds a trailer.
---@param re Regex
---@param s string
---@return boolean
function M.matches(re, s) return (M.matchLine(re, s, 1, #s)) end

return M
