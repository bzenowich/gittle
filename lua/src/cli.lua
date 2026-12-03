-- What every command shares: the repository it was pointed at, and the way
-- it reads its options.  (cli.nim has the long explanation; the rules are
-- git's `parse-options.c`, reduced to what gittle's commands use.)
--
-- The repository is opened lazily, on first `cli.repo(c)`: `hash-object`
-- without `-w`, `config --global` and `version` must work outside one.
--
-- An option is a row in a table; `parse` returns every occurrence in order
-- plus the positionals, and the usage text is generated from the same rows.
--
-- Lua shapes: a row is written as a table constructor,
-- `cli.opt{"-m|--message", "value", arg = "<msg>", help = "..."}` -- Nim's
-- named arguments become named fields.  An option kind is its name as a
-- string.  `Opts` is the one object in the port with methods (`o:has`,
-- `o:val`, ...), because every command calls them and `o:val("x")` reads as
-- the Nim did.

local util, str = require "util", require "str"
local fail, failIf = util.fail, util.failIf

local M = {}

---@class Ctx
---@field startDir string
---@field gitDirOpt string
---@field workTreeOpt string
---@field bare boolean
---@field overrides Config
---@field reflogAction string
---@field cached Repository?

---A fresh context.
---@return Ctx
function M.newCtx(startDir)
  return { startDir = startDir, gitDirOpt = "", workTreeOpt = "", bare = false,
           overrides = { entries = {} }, reflogAction = "" }
end

---The repository, opened on first use.
---@param c Ctx
---@return Repository
function M.repo(c)
  if not c.cached then
    c.cached = require("repository").openRepository(c.gitDirOpt, c.workTreeOpt,
      c.startDir, c.bare, c.overrides)
  end
  return c.cached --[[@as Repository]]
end

---@alias OptKind "flag"|"count"|"value"|"optValue"|"optNext"|"refused"

---@class Opt
---@field names string[]
---@field kind OptKind
---@field key string
---@field arg string
---@field help string
---@field noValue string   optValue: what a long option without `=` records

---One row: `{names, kind?, key=, arg=, help=, noValue=}`.  The key defaults to the
---first long name without its dashes, or the short letter.
---@param t table
---@return Opt
function M.opt(t)
  local names = str.split(t[1], "|")
  local key = t.key or ""
  if key == "" then
    for _, n in ipairs(names) do
      if str.startsWith(n, "--") then key = n:sub(3); break end
    end
    if key == "" then key = (names[1]:gsub("^%-+", "")) end
  end
  return { names = names, kind = t[2] or "flag", key = key, arg = t.arg or "",
           help = t.help or "", noValue = t.noValue or "" }
end

---@class Opts
---@field seen {key: string, value: string}[]
---@field args string[]
---@field dashDash boolean
---@field dashDashAt integer  positionals before `--` (0-based count); -1 if none
---@field use string
local Opts = {}
Opts.__index = Opts

---Was the option given at all?
function Opts:has(key)
  for _, s in ipairs(self.seen) do if s.key == key then return true end end
  return false
end

---How many times it was given.
function Opts:count(key)
  local n = 0
  for _, s in ipairs(self.seen) do if s.key == key then n = n + 1 end end
  return n
end

---The last value given (git's rule), or `dflt` (default "").
---@return string
function Opts:val(key, dflt)
  local r = dflt or ""
  for _, s in ipairs(self.seen) do if s.key == key then r = s.value end end
  return r
end

---The positionals before `--` and those after it (all before, without one).
---@return string[] before, string[] after
function Opts:splitArgs()
  local before, after = {}, {}
  for i, a in ipairs(self.args) do
    if self.dashDashAt < 0 or i <= self.dashDashAt then before[#before + 1] = a
    else after[#after + 1] = a end
  end
  return before, after
end

---Every value given, in order.
---@return string[]
function Opts:vals(key)
  local r = {}
  for _, s in ipairs(self.seen) do if s.key == key then r[#r + 1] = s.value end end
  return r
end

-- An option value is a string; the commands that want a number ask one of
-- these two, because git reads numbers two ways and a value it accepts must
-- not be one gittle refuses (or the other way round).

---A count, read as strictly as `git-compat-util.h:strtol_i` reads one:
---leading blanks and a sign, then digits and nothing else.  Anything else
---fails with `msg`, by default `revision.c:parse_count`'s wording -- the
---other wordings are the option parsers' (`parse-options.c`, `diff.c`),
---passed in by the command whose option it is.
---@param v string
---@param msg string?
---@return integer
function M.intArg(v, msg)
  local n = str.parseInt((v:gsub("^%s+", "")))
  if not n then util.fail(msg or ("'" .. v .. "': not an integer")) end
  return n --[[@as integer]]
end

---`--abbrev=<n>` / `--short=<n>`, read as git reads them (`revision.c`,
---`builtin/rev-parse.c`, `diff.c`): `strtoul`, so the leading digits count
---and anything after them is ignored -- `x` is 0 -- and the result is
---clamped to the 4 to 40 an abbreviation can be (`MINIMUM_ABBREV`).
---@param v string
---@return integer
function M.abbrevArg(v)
  local n = tonumber(v:match("^%s*(%d*)"):sub(1, 4)) or 0
  return math.max(4, math.min(40, n))
end

---In command-line order: `for key, value in o:occurrences()`.  Positionals
---are there under the key "", and `--` under its own.
function Opts:occurrences()
  local i = 0
  return function()
    i = i + 1
    local s = self.seen[i]
    if s then return s.key, s.value end
  end
end

---`usage: gittle <cmd> <line>`, `or:` for each further synopsis line, then
---one line per option with help.
---@param spec Opt[]
function M.usage(cmd, synopsis, spec)
  local out, first = {}, true
  for _, line in ipairs(str.splitLines(synopsis)) do
    out[#out + 1] = (first and "usage: gittle " or "\n   or: gittle ") .. cmd ..
                    (line ~= "" and (" " .. line) or "")
    first = false
  end
  local rows = false
  for _, o in ipairs(spec) do
    if o.help ~= "" and o.kind ~= "refused" then
      if not rows then out[#out + 1] = "\n"; rows = true end
      local left = table.concat(o.names, ", ")
      if o.arg ~= "" then left = left .. " " .. o.arg end
      out[#out + 1] = "\n   " .. left .. str.spaces(math.max(1, 26 - #left)) .. o.help
    end
  end
  return table.concat(out)
end

---Read `argv` against the table.  `numeric` admits `-<digits>` as the key
---`n` (`log -5`); `abbrev` (default true) admits a unique prefix of a long
---option.
---@param spec Opt[]
---@param argv string[]
---@return Opts
function M.parse(spec, argv, cmd, synopsis, numeric, abbrev)
  if abbrev == nil then abbrev = true end
  local use = M.usage(cmd, synopsis, spec)
  local r = setmetatable({ seen = {}, args = {}, dashDash = false, dashDashAt = -1,
                           use = use }, Opts)
  local byName = {}
  for i, o in ipairs(spec) do
    for _, n in ipairs(o.names) do byName[n] = byName[n] or i end
  end
  local function findPrefix(name)
    local res, first = nil, ""
    if not abbrev then return nil end
    for i, o in ipairs(spec) do
      for _, n in ipairs(o.names) do
        if str.startsWith(n, "--") and str.startsWith(n, name) then
          if res and res ~= i then
            fail("ambiguous option: " .. name .. " (could be " .. first .. " or " .. n .. ")")
          end
          if not res then first = n end
          res = i
        end
      end
    end
    return res
  end
  local seen = r.seen
  local function record(i, name, value)
    if spec[i].kind == "refused" then
      fail(name .. " is out of scope for gittle" ..
           (spec[i].help ~= "" and (": " .. spec[i].help) or " (docs/minimize.md)"))
    end
    seen[#seen + 1] = { key = spec[i].key, value = value or "" }
  end

  local i, n = 1, #argv
  while i <= n do
    local a = argv[i]
    i = i + 1
    if r.dashDash or #a < 2 or a:sub(1, 1) ~= "-" then
      r.args[#r.args + 1] = a
      seen[#seen + 1] = { key = "", value = a }
    elseif a == "--" then
      r.dashDash = true
      r.dashDashAt = #r.args
      seen[#seen + 1] = { key = "--", value = "" }
    elseif a == "--help" or (a == "-h" and not byName["-h"]) then
      io.stdout:write(use, "\n")
      util.exitWith(0)
    elseif a:sub(2, 2) == "-" then
      local eq = a:find("=", 1, true)
      local name = eq and a:sub(1, eq - 1) or a
      local k = byName[name] or findPrefix(name)
      if not k then fail("unknown option '" .. name .. "'\n" .. use) end
      local kind = spec[k].kind
      if kind == "value" then
        if eq then record(k, name, a:sub(eq + 1))
        else
          failIf(i > n, "option '" .. name .. "' requires a value")
          record(k, name, argv[i]); i = i + 1
        end
      elseif kind == "optValue" then
        record(k, name, eq and a:sub(eq + 1) or spec[k].noValue)
      elseif kind == "optNext" then
        if eq then record(k, name, a:sub(eq + 1))
        elseif i <= n and (argv[i] == "" or argv[i]:sub(1, 1) ~= "-") then
          record(k, name, argv[i]); i = i + 1
        else record(k, name) end
      elseif kind == "refused" then
        record(k, a)
      else
        failIf(eq, "option '" .. name .. "' takes no value")
        record(k, name)
      end
    elseif numeric and a:sub(2, 2):match("%d") then
      seen[#seen + 1] = { key = "n", value = a:sub(2) }
    else
      local j = 2
      while j <= #a do
        local name = "-" .. a:sub(j, j)
        local k = byName[name]
        if not k then fail("unknown option '" .. name .. "'\n" .. use) end
        j = j + 1
        local kind = spec[k].kind
        if kind == "value" then
          if j <= #a then record(k, name, a:sub(j))
          else
            failIf(i > n, "option '" .. name .. "' requires a value")
            record(k, name, argv[i]); i = i + 1
          end
          break
        elseif kind == "optValue" or kind == "optNext" then
          if j <= #a then record(k, name, a:sub(j)) else record(k, name) end
          break
        elseif kind == "refused" then
          record(k, "-" .. a:sub(j - 1))
        else
          record(k, name)
        end
      end
    end
  end
  return r
end

return M
