-- Who is writing, and when.
--
-- Every reflog entry, commit and tag carries an identity line in git's
-- `ident` format:
--
--     Alice Example <alice@example.com> 1788281927 -0400
--
-- seconds since the epoch (UTC) and the writer's local offset, which is
-- display information only.  The name and email come from
-- `GIT_<ROLE>_NAME` / `_EMAIL`, then `user.name` / `user.email`, then
-- nowhere: gittle refuses rather than inventing an identity that would be
-- hashed permanently into objects (`ident.c`).  `GIT_<ROLE>_DATE` overrides
-- the clock, in the three forms git-commit(1) documents -- raw
-- `<epoch> <+hhmm>`, RFC 2822, ISO 8601; git's approxidate is cut (docs/05).
--
-- Lua shapes: an `Ident` is a table `{name, email, when0, tzOffset}` with a
-- metatable whose `__tostring` and `__concat` give the ident line (Nim's
-- `$`), also available as `ident.format(id)`.  `IdentRole` is the string
-- "AUTHOR" or "COMMITTER".  The local offset comes from `os.date`
-- arithmetic and `os.time` (libc's `mktime`), as Nim's comes from posix.

local config, util, str, sys = require "config", require "util", require "str", require "sys"
local sub, format, floor = string.sub, string.format, math.floor
local fail, failIf = util.fail, util.failIf

local M = {}

---@alias IdentRole "AUTHOR"|"COMMITTER"

---@class Ident
---@field name string
---@field email string
---@field when0 integer   seconds since the epoch, UTC
---@field tzOffset integer  minutes east of UTC; -240 prints as `-0400`

---`-240` -> `-0400`: always signed, always four digits.
---@param minutesEast integer
---@return string
function M.formatTz(minutesEast)
  local sign = minutesEast < 0 and "-" or "+"
  local m = math.abs(minutesEast)
  return format("%s%02d%02d", sign, floor(m / 60), m % 60)
end

---The ident line as written into a reflog, a commit or a tag (Nim's `$`).
---@param id Ident
---@return string
function M.format(id)
  return id.name .. " <" .. id.email .. "> " .. format("%d", id.when0) .. " " ..
    M.formatTz(id.tzOffset)
end

local IdentMeta = {
  __tostring = M.format,
  __concat = function(a, b)
    if type(a) == "table" then a = M.format(a) end
    if type(b) == "table" then b = M.format(b) end
    return a .. b
  end,
}

---A new Ident record (with the metatable that prints it).
---@return Ident
function M.newIdent(name, email, when0, tzOffset)
  return setmetatable({ name = name or "", email = email or "", when0 = when0 or 0,
                        tzOffset = tzOffset or 0 }, IdentMeta)
end

---`+0530` / `-0400` -> minutes east of UTC.
local function parseTzOffset(s)
  failIf(not s:match("^[+-]%d%d%d%d$"), "bad timezone offset: " .. s)
  local mag = tonumber(sub(s, 2, 3)) * 60 + tonumber(sub(s, 4, 5))
  if sub(s, 1, 1) == "-" then return -mag end
  return mag
end

-- -- calendar arithmetic -------------------------------------------------------

---Days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's
---`days_from_civil`).  A day past the month's end runs on into the next
---month, as `date.c:tm_to_time_t` lets it: git takes `02-30`.
local function daysFromCivil(y, m, d)
  if m <= 2 then y = y - 1 end
  local era = floor(y / 400)
  local yoe = y - era * 400
  local mp = (m + 9) % 12
  local doy = floor((153 * mp + 2) / 5) + d - 1
  local doe = yoe * 365 + floor(yoe / 4) - floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

---The UTC epoch of a broken-down UTC time.
local function timegm(y, mo, d, h, mi, s)
  return daysFromCivil(y, mo, d) * 86400 + h * 3600 + mi * 60 + s
end

---The local zone's offset from UTC at instant `t`, in minutes east.
local function localOffsetAt(t) return floor(sys.localOffset(t) / 60) end

---The epoch of a *local* wall-clock time (`mktime`, DST resolved by libc).
local function localEpoch(y, mo, d, h, mi, s)
  return os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s })
end

local monthNames = { jan = 1, feb = 2, mar = 3, apr = 4, may = 5, jun = 6,
                     jul = 7, aug = 8, sep = 9, oct = 10, nov = 11, dec = 12 }

---The date spellings gittle accepts, each the way `date.c:parse_date_basic`
---reads it: git's raw `<epoch> <+hhmm>`, also `@`-prefixed
---(`match_object_header_date`); RFC 2822, `Thu, 07 Apr 2005 22:13:13 +0200`
---(weekday optional); ISO 8601, `2005-04-07T22:13:13+02:00`, with a space for
---the `T`, a fraction, no seconds, or no zone, and the zone `Z`, `UTC`,
---`GMT`, `+hh`, `+hhmm` or `+hh:mm`, spaced off or not.  Returns the epoch
---and the offset in minutes east.
---
---R1: the offset written is the offset *recorded* -- it is part of the
---commit's bytes.  Only a date with no zone (or a bare epoch) takes the
---local one, at that date: git's `mktime` fallback.
---@param s string
---@return integer when0, integer tzOffset
function M.parseDate(s)
  local t = str.strip(s)
  failIf(t == "", "empty date")
  local i = 1
  local function bad() fail("cannot parse date: " .. s) end
  local function skipWs() i = t:match("^%s*()", i) end
  -- `lo` to `hi` digits, or -1 with nothing consumed.
  local function number(lo, hi)
    local ds = t:match("^%d+", i) or ""
    ds = sub(ds, 1, hi)
    if #ds < lo then return -1 end
    i = i + #ds
    return tonumber(ds) --[[@as integer]]
  end
  local function lit(c)
    if sub(t, i, i) == c then i = i + 1; return true end
    return false
  end
  -- `Z`, `UTC`, `GMT`, `+hh`, `+hhmm`, `+hh:mm` -> minutes east, or nil
  -- with nothing consumed (`date.c:match_tz`, and the names it knows).
  local function zone()
    local save = i
    skipWs()
    if lit("Z") then return 0 end
    local name = sub(t, i, i + 2):lower()
    if name == "utc" or name == "gmt" then i = i + 3; return 0 end
    local sign = sub(t, i, i)
    if sign == "+" or sign == "-" then
      i = i + 1
      local h = number(2, 2)
      if h >= 0 then
        lit(":")
        local m = t:match("^%d", i) and number(2, 2) or 0
        if m >= 0 then
          if sign == "-" then return -(h * 60 + m) end
          return h * 60 + m
        end
      end
    end
    i = save
    return nil
  end

  -- The raw form.  At most 18 digits, as Nim's, so both builds refuse the
  -- same absurd epochs.
  lit("@")
  local epoch = t:match("^%d", i) and number(1, 18) or -1
  if epoch >= 0 and (i > #t or t:match("^%s", i)) then
    local z = zone()
    if i > #t then return epoch, z or localOffsetAt(epoch) end
  end

  local y, mo, d, h, mi, sec = 0, 0, 0, 0, 0, 0
  i = 1
  if sub(t, 5, 5) == "-" then                    -- ISO 8601: yyyy-mm-dd
    y = number(4, 4)
    if not lit("-") then bad() end
    mo = number(1, 2)
    if not lit("-") then bad() end
    d = number(1, 2)
    if sub(t, i, i) == "T" or t:match("^%s", i) then i = i + 1 end
  else                                           -- RFC 2822: [Thu,] 7 Apr 2005
    i = t:match("^%a*()", i)
    lit(",")
    skipWs()
    d = number(1, 2)
    skipWs()
    mo = monthNames[sub(t, i, i + 2):lower()] or 0
    i = t:match("^%a*()", i + 3)                 -- `April` as well as `Apr`
    skipWs()
    y = number(4, 4)
    skipWs()
  end
  if i <= #t then                                -- hh:mm[:ss[.fraction]]
    h = number(1, 2)
    if not lit(":") then bad() end
    mi = number(2, 2)
    if lit(":") then
      sec = number(2, 2)
      if lit(".") then i = t:match("^%d*()", i) end
    end
  end
  local z = zone()
  if i <= #t or y < 0 or mo < 1 or mo > 12 or d < 1 or d > 31 or h < 0 or h > 23 or
     mi < 0 or mi > 59 or sec < 0 or sec > 60 then
    bad()
  end
  if z then return timegm(y, mo, d, h, mi, sec) - z * 60, z end
  -- No zone written: the wall-clock time is local, at that date.
  local e = localEpoch(y, mo, d, h, mi, sec)
  return e, floor((timegm(y, mo, d, h, mi, sec) - e) / 60)
end

---The inverse of `format`, over bytes some other tool wrote.  Tolerant (R1,
---`split_ident_line`): no email, a stray `>`, no timestamp -- anything
---unreadable degrades to zero rather than failing a `log`.
---@param line string
---@return Ident
function M.parseIdentLine(line)
  local r = M.newIdent()
  local lt = str.find(line, "<")
  local gt = lt and str.find(line, ">", lt + 1)
  if lt and gt then
    r.name = str.strip(sub(line, 1, lt - 1))
    r.email = sub(line, lt + 1, gt - 1)
    local rest = str.splitWhitespace(sub(line, gt + 1))
    if rest[1] and str.allDigits(rest[1]) then r.when0 = tonumber(rest[1]) end
    if rest[2] and rest[2]:match("^[+-]....$") then
      local ok, tz = util.catch(parseTzOffset, rest[2])
      if ok then r.tzOffset = tz end
    end
  else
    r.name = str.strip(line)
  end
  return r
end

local cachedWhen, cachedTz = 0, 0

---The clock, read once per process: a commit's author and committer must
---not straddle a second boundary (`ident.c:ident_default_date`).
local function nowStamp()
  if cachedWhen == 0 then
    cachedWhen = (sys.now())
    cachedTz = localOffsetAt(cachedWhen)
  end
  return cachedWhen, cachedTz
end

---Resolve the identity to record, or explain what the user has to set.
---@param cfg Config
---@param role IdentRole
---@return Ident
function M.getIdent(cfg, role)
  local prefix = "GIT_" .. role .. "_"
  local name = os.getenv(prefix .. "NAME") or config.get(cfg, "user.name")
  local email = os.getenv(prefix .. "EMAIL") or config.get(cfg, "user.email")
  if name == "" or email == "" then
    fail("unable to auto-detect an identity\n" ..
         "  Set them explicitly:\n" ..
         "    gittle config set --global user.name \"Your Name\"\n" ..
         "    gittle config set --global user.email you@example.com")
  end
  -- Neither may contain angle brackets; git strips them rather than refusing.
  name = name:gsub("[<>]", ""):gsub("\n", " ")
  email = email:gsub("[<>\n]", "")
  local dateEnv = os.getenv(prefix .. "DATE") or ""
  local when0, tz
  if dateEnv ~= "" then when0, tz = M.parseDate(dateEnv) else when0, tz = nowStamp() end
  return M.newIdent(name, email, when0, tz)
end

return M
