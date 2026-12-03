-- How a commit is printed: dates, the built-in formats, `format:` and
-- decoration.  Shared by `log`, `show`, `commit`'s summary and `rev-list`,
-- because the version that lives in one command is the one the next command
-- reimplements.
--
-- ## Dates
--
-- A commit records the instant (seconds since the epoch) and the writer's
-- offset from UTC.  Every format renders the instant in the recorded offset,
-- except `-local`, which uses ours:
--
-- | `--date=` | example |
-- |---|---|
-- | `default` | `Tue Sep 1 14:48:08 2026 -0400` |
-- | `iso8601` | `2026-09-01 14:48:08 -0400` |
-- | `iso8601-strict` | `2026-09-01T14:48:08-04:00` |
-- | `rfc2822` | `Tue, 1 Sep 2026 14:48:08 -0400` |
-- | `short` | `2026-09-01` |
-- | `raw` | `1788288488 -0400` |
-- | `unix` | `1788288488` |
--
-- `relative`, `human` and `format:` were cut (docs/minimize.md §3, tier 3).
-- The calendar arithmetic is done here in UTC on the shifted instant -- no
-- timezone rules are needed because the offset is recorded, not looked up --
-- and the month and weekday names are the C locale's, never `LC_TIME`'s.
--
-- Lua note: `DateMode`'s field `local` is a Lua keyword, so it is spelled
-- `mode["local"]`; the name is kept so the record matches the Nim.

local color, commitobj, ident = require "color", require "commitobj", require "ident"
local oid, refs, repository = require "oid", require "refs", require "repository"
local str, sys, util = require "str", require "sys", require "util"

local floor, format, concat = math.floor, string.format, table.concat

local M = {}

local weekdayNames = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
local monthNames = { "Jan", "Feb", "Mar", "Apr", "May", "Jun",
                     "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

---@alias DateKind "default"|"iso"|"isoStrict"|"rfc"|"short"|"raw"|"unix"

---@class DateMode
---@field kind DateKind
---@field local boolean  render in *our* timezone (spelled `mode["local"]`)

local dateKinds = {
  [""] = "default", default = "default", normal = "default",
  iso = "iso", iso8601 = "iso",
  ["iso-strict"] = "isoStrict", ["iso8601-strict"] = "isoStrict",
  rfc = "rfc", rfc2822 = "rfc", short = "short", raw = "raw", unix = "unix",
}

---`--date=<mode>[-local]`.
---@param spec string
---@return DateMode
function M.parseDateMode(spec)
  local s, loc = spec, false
  if str.endsWith(s, "-local") then
    loc = true
    s = s:sub(1, #s - 6)
  end
  local kind = dateKinds[s]
  if s == "local" then loc, kind = true, "default" end
  if not kind then
    if s == "relative" or s == "human" or str.startsWith(s, "format") then
      util.fail("--date=" .. s .. " is out of scope for gittle (docs/minimize.md §3)")
    end
    util.fail("unknown date format '" .. spec .. "'")
  end
  return { kind = kind, ["local"] = loc }
end

---The instant as seen from `tzMinutes` east of UTC: shift the epoch, then
---decompose in UTC (days-from-civil inverted, H. Hinnant's algorithm).
---@return integer year, integer mon0, integer mday, integer hour, integer min, integer sec, integer wday
local function breakDown(when0, tzMinutes)
  local t = when0 + tzMinutes * 60
  local days = floor(t / 86400)
  local secs = t - days * 86400
  local wday = (days + 4) % 7                 -- 1970-01-01 was a Thursday
  local z = days + 719468
  local era = floor(z / 146097)
  local doe = z - era * 146097
  local yoe = floor((doe - floor(doe / 1460) + floor(doe / 36524) - floor(doe / 146096)) / 365)
  local doy = doe - (365 * yoe + floor(yoe / 4) - floor(yoe / 100))
  local mp = floor((5 * doy + 2) / 153)
  local mday = doy - floor((153 * mp + 2) / 5) + 1
  local mon = mp < 10 and mp + 3 or mp - 9    -- 1..12
  local year = yoe + era * 400 + (mon <= 2 and 1 or 0)
  return year, mon - 1, mday, floor(secs / 3600), floor(secs % 3600 / 60), secs % 60, wday
end

---Our own offset at that instant, in minutes east.
local function localOffset(when0)
  local s = sys.localOffset(when0)
  return s >= 0 and floor(s / 60) or -floor(-s / 60)
end

---Render a date.  `now0` is passed in so one `log` renders against one
---instant (and a test can pin it); no remaining mode reads it.
---@param when0 integer
---@param tzMinutes integer
---@param mode DateMode
---@param now0 integer
---@return string
function M.formatDate(when0, tzMinutes, mode, now0)
  local kind = mode.kind
  if kind == "unix" then return format("%d", when0) end
  local tz = tzMinutes
  if mode["local"] then tz = localOffset(when0) end
  local tzs = ident.formatTz(tz)
  if kind == "raw" then return format("%d %s", when0, tzs) end
  local y, mon, mday, h, mi, s, wday = breakDown(when0, tz)
  if kind == "short" then
    return format("%d-%02d-%02d", y, mon + 1, mday)
  elseif kind == "iso" then
    return format("%d-%02d-%02d %02d:%02d:%02d %s", y, mon + 1, mday, h, mi, s, tzs)
  elseif kind == "isoStrict" then
    local stamp = format("%d-%02d-%02dT%02d:%02d:%02d", y, mon + 1, mday, h, mi, s)
    if tz == 0 then return stamp .. "Z" end
    return stamp .. tzs:sub(1, 3) .. ":" .. tzs:sub(4, 5)
  elseif kind == "rfc" then
    return format("%s, %d %s %d %02d:%02d:%02d %s", weekdayNames[wday + 1], mday,
                  monthNames[mon + 1], y, h, mi, s, tzs)
  end
  -- The default, where `-local` also drops the offset
  -- (`date.c:show_date_normal`, `hide.tz = local`).
  return format("%s %s %d %02d:%02d:%02d %d", weekdayNames[wday + 1], monthNames[mon + 1],
                mday, h, mi, s, y) .. (mode["local"] and "" or " " .. tzs)
end

-- Decoration --------------------------------------------------------------------

local decoNamespaces = { "refs/heads/", "refs/tags/", "refs/remotes/" }

---The refs pointing at this commit, as `log --decorate` names them.  git's
---default filter (`refs.c:ref_namespace`): branches, tags, remote-tracking
---refs and `refs/stash`, a symbolic ref counting as what it resolves to (so
---`origin/HEAD` appears).  `HEAD` first, then the rest in reverse name
---order, as `log-tree.c:add_name_decoration` prepends; the branch HEAD names
---becomes `HEAD -> main`.  Anything reached through a tag object is `tag:`.
---The long form is in src/pretty.nim.
---@return string[]
local function decorations(repo, o)
  local store = repository.refs(repo)
  local head = refs.readRef(store, "HEAD")
  local headFound = head ~= nil and head.name ~= ""
  local headBranch = ""
  if headFound and head.symTarget ~= "" then headBranch = head.symTarget end
  local result, current = {}, ""
  for _, r in ipairs(refs.allRefs(store)) do
    local name = r.name
    local short = name
    for _, ns in ipairs(decoNamespaces) do
      if str.startsWith(name, ns) then short = name:sub(#ns + 1) end
    end
    if short ~= name or name == "refs/stash" then
      local target, ok = r.oid, true
      if r.symTarget ~= "" then
        local found, _, t = refs.resolveRef(store, name)
        ok, target = found, t
      end
      local tag = str.startsWith(name, "refs/tags/")
      if ok and target ~= o then
        util.catch(function()
          if repository.objectInfo(repo, target) == "tag" then
            target = (repository.peelTo(repo, target, "commit"))
            tag = true
          end
        end)
      end
      if ok and target == o then
        if name == headBranch then current = short
        else table.insert(result, 1, (tag and "tag: " or "") .. short) end
      end
    end
  end
  -- A detached HEAD decorates as bare `HEAD`.
  if current ~= "" then table.insert(result, 1, "HEAD -> " .. current)
  elseif headBranch == "" and headFound and head.oid == o then
    table.insert(result, 1, "HEAD")
  end
  return result
end

-- Commit formatting -----------------------------------------------------------

---@alias PrettyKind "oneline"|"medium"|"full"|"fuller"|"raw"|"format"|"tFormat"

---@class PrettyOpts
---@field kind PrettyKind
---@field format string        the user string, for "format"/"tFormat"
---@field dateMode DateMode
---@field abbrev integer       how many digits an abbreviation starts at
---@field abbrevCommit boolean abbreviate the object name in the header line
---@field decorate boolean
---@field showParents boolean
---@field nulTerminate boolean `-z`: records end with NUL, not newline
---@field now integer

local builtinPretty = { medium = "medium", oneline = "oneline",
                        full = "full", fuller = "fuller", raw = "raw" }

---`--pretty=<what>`: a built-in, `format:`/`tformat:`, or -- as git does --
---an unknown word taken as an implicit `tformat:` (`--pretty=%h`).
---@param spec string
---@param opts PrettyOpts  updated in place
function M.parsePretty(spec, opts)
  -- An empty value is an empty `tformat:`, which prints no header
  -- (`pretty.c:get_commit_format`, `!*arg`); only `--pretty` without `=` is
  -- medium, which the option rows say with `noValue`.
  if spec == "" then
    opts.kind, opts.format = "tFormat", ""
  elseif str.startsWith(spec, "format:") then
    opts.kind, opts.format = "format", spec:sub(8)
  elseif str.startsWith(spec, "tformat:") then
    opts.kind, opts.format = "tFormat", spec:sub(9)
  elseif builtinPretty[spec] then
    opts.kind = builtinPretty[spec]
  elseif spec == "short" or spec == "reference" or spec == "email" or spec == "mboxrd" then
    util.fail("--pretty=" .. spec .. " is out of scope for gittle v1 (docs/04)")
  else
    opts.format = spec
    opts.kind = "tFormat"
  end
end

---Tabs to spaces, stops counted from the start of the *message* line
---(`pretty.c:strbuf_add_tabexpand`); width in UTF-8 code points.
local function expandTabs(line, tabWidth)
  if not line:find("\t", 1, true) then return line end
  local out, width = {}, 0
  for i = 1, #line do
    local b = line:byte(i)
    if b == 9 then
      local pad = tabWidth - width % tabWidth
      out[#out + 1] = string.rep(" ", pad)
      width = width + pad
    else
      out[#out + 1] = string.char(b)
      if b < 0x80 or b >= 0xC0 then width = width + 1 end
    end
  end
  return concat(out)
end

---The message as `log` shows it (`pretty.c:pp_remainder`): four spaces on
---every line (empty ones included), trailing whitespace dropped, leading
---blank lines skipped.  `tabWidth` 0 (`raw`) keeps tabs.
local function indented(msg, tabWidth)
  local out, first = {}, true
  local i, n = 1, #msg
  while i <= n do
    local eol = msg:find("\n", i, true)
    local stop = eol or n + 1
    local ln = msg:sub(i, stop - 1):gsub("[ \t\v\r\n\f]+$", "")
    i = stop + 1
    if not (ln == "" and first) then
      first = false
      out[#out + 1] = "    " .. (tabWidth > 0 and expandTabs(ln, tabWidth) or ln) .. "\n"
    end
  end
  return concat(out)
end

---The object name in a `commit` or `oneline` line: abbreviated only under
---`--abbrev-commit` (`--abbrev=<n>` sets the length, not whether).
---@param repo Repository
---@param o string
---@param opts PrettyOpts
---@return string
function M.headerName(repo, o, opts)
  if opts.abbrevCommit then return repository.uniqueAbbrev(repo, o, opts.abbrev) end
  return oid.hex(o)
end

local hexv = util.hexv

---The `format:` placeholders; unknown ones are emitted verbatim, as git does.
local function expandFormat(repo, o, c, fmt, opts)
  local out = {}
  local i, n = 1, #fmt
  local function add(s) out[#out + 1] = s end
  while i <= n do
    local p = fmt:find("%", i, true)
    if not p then add(fmt:sub(i)); break end
    if p > i then add(fmt:sub(i, p - 1)) end
    i = p
    if i == n then add("%"); break end
    local used = 2
    local ch = fmt:sub(i + 1, i + 1)
    if ch == "H" then add(oid.hex(o))
    elseif ch == "h" then add(repository.uniqueAbbrev(repo, o, opts.abbrev))
    elseif ch == "T" then add(oid.hex(c.tree))
    elseif ch == "t" then add(repository.uniqueAbbrev(repo, c.tree, opts.abbrev))
    elseif ch == "P" or ch == "p" then
      local ps = {}
      for k, q in ipairs(c.parents) do
        ps[k] = ch == "P" and oid.hex(q) or repository.uniqueAbbrev(repo, q, opts.abbrev)
      end
      add(concat(ps, " "))
    elseif ch == "s" then add(commitobj.subject(c.message))
    elseif ch == "b" then add(commitobj.body(c.message))
    elseif ch == "B" then add(c.message)
    elseif ch == "e" then -- encoding; gittle writes only UTF-8
    elseif ch == "n" then add("\n")
    elseif ch == "%" then add("%")
    elseif ch == "d" then
      local d = decorations(repo, o)
      if #d > 0 then add(" (" .. concat(d, ", ") .. ")") end
    elseif ch == "D" then add(concat(decorations(repo, o), ", "))
    elseif ch == "x" then
      -- Two hex digits after the `x`, or the `%` is literal.
      local hi, lo = hexv[fmt:byte(i + 2) or 0], hexv[fmt:byte(i + 3) or 0]
      if i + 3 <= n and hi >= 0 and lo >= 0 then
        add(string.char(hi * 16 + lo))
        used = 4
      else
        add("%"); used = 1
      end
    elseif ch == "a" or ch == "c" then
      local id = ch == "a" and c.author or c.committer
      if i + 2 > n then
        add("%"); used = 1
      else
        local f = fmt:sub(i + 2, i + 2)
        if f == "n" or f == "N" then add(id.name)
        elseif f == "e" or f == "E" then add(id.email)
        elseif f == "d" then add(M.formatDate(id.when0, id.tzOffset, opts.dateMode, opts.now))
        elseif f == "D" then add(M.formatDate(id.when0, id.tzOffset, { kind = "rfc", ["local"] = false }, opts.now))
        elseif f == "t" then add(format("%d", id.when0))
        elseif f == "i" then add(M.formatDate(id.when0, id.tzOffset, { kind = "iso", ["local"] = false }, opts.now))
        elseif f == "I" then add(M.formatDate(id.when0, id.tzOffset, { kind = "isoStrict", ["local"] = false }, opts.now))
        elseif f == "s" then add(M.formatDate(id.when0, id.tzOffset, { kind = "short", ["local"] = false }, opts.now))
        else add(fmt:sub(i + 1, i + 2)) end
        used = 3
      end
    else
      add("%"); used = 1
    end
    i = i + used
  end
  return concat(out)
end

---`Name <email>` from the bytes as stored, where possible.
local function identLine(id, line)
  local gt = str.rfind(line, ">")
  if gt then return line:sub(1, gt) end
  return id.name .. " <" .. id.email .. ">"
end

---One commit, rendered.  `header` is what `show` puts before a commit it
---reached through a tag; `mark` is `--left-right`'s `<`/`>`, placed right
---before the object name (`log-tree.c:show_log`).
---@param repo Repository
---@param o string
---@param c Commit
---@param opts PrettyOpts
---@param header? string
---@param mark? string
---@return string
function M.formatOne(repo, o, c, opts, header, mark)
  header, mark = header or "", mark or ""
  local dec = opts.decorate and decorations(repo, o) or {}
  local decText = #dec > 0 and " (" .. concat(dec, ", ") .. ")" or ""
  local kind = opts.kind

  if kind == "format" or kind == "tFormat" then
    -- `format:` separates records, `tformat:` terminates them.  An empty one
    -- prints not even the terminator (`log-tree.c:show_log`).
    if opts.format == "" then return "" end
    local s = expandFormat(repo, o, c, opts.format, opts)
    if kind == "tFormat" then s = s .. (opts.nulTerminate and "\0" or "\n") end
    return s
  end
  local out = {}
  local function add(s) out[#out + 1] = s end
  if kind == "oneline" then
    add(mark .. M.headerName(repo, o, opts))
    if opts.showParents then
      for _, p in ipairs(c.parents) do add(" " .. M.headerName(repo, p, opts)) end
    end
    add(decText .. " " .. commitobj.subject(c.message) .. "\n")
    return concat(out)
  end

  add("commit " .. mark .. M.headerName(repo, o, opts) .. decText)
  if opts.showParents then
    for _, p in ipairs(c.parents) do add(" " .. M.headerName(repo, p, opts)) end
  end
  add("\n")
  add(header)
  -- `Merge:` -- not in `raw`, which shows every `parent` header verbatim.
  if #c.parents > 1 and kind ~= "raw" then
    add("Merge:")
    for _, p in ipairs(c.parents) do add(" " .. repository.uniqueAbbrev(repo, p, opts.abbrev)) end
    add("\n")
  end
  if kind == "raw" then
    add(c.headers)       -- every header verbatim, gpgsig and all
  elseif kind == "full" then
    add("Author: " .. identLine(c.author, c.authorLine) .. "\n")
    add("Commit: " .. identLine(c.committer, c.committerLine) .. "\n")
  elseif kind == "fuller" then
    add("Author:     " .. identLine(c.author, c.authorLine) .. "\n")
    add("AuthorDate: " .. M.formatDate(c.author.when0, c.author.tzOffset, opts.dateMode,
                                       opts.now) .. "\n")
    add("Commit:     " .. identLine(c.committer, c.committerLine) .. "\n")
    add("CommitDate: " .. M.formatDate(c.committer.when0, c.committer.tzOffset,
                                       opts.dateMode, opts.now) .. "\n")
  else
    add("Author: " .. identLine(c.author, c.authorLine) .. "\n")
    add("Date:   " .. M.formatDate(c.author.when0, c.author.tzOffset, opts.dateMode,
                                   opts.now) .. "\n")
  end
  add("\n")
  add(indented(c.message, kind == "raw" and 0 or 8))
  -- git right-trims the whole rendering and puts back one newline
  -- (`pretty.c:pretty_print_commit`).
  return (concat(out):gsub("[ \t\v\r\n\f]+$", "")) .. "\n"
end

---`--format=` or `--pretty=format:`: a user format with nothing in it.  No
---record, no terminator, no blank line before a diff
---(`log-tree.c:commit_format_is_empty`); a `format:` one still separates.
---@param opts PrettyOpts
---@return boolean
function M.emptyFormat(opts)
  return (opts.kind == "format" or opts.kind == "tFormat") and opts.format == ""
end

---What goes *between* two rendered commits: nothing after formats that
---terminate their entries, else a blank line, or a NUL under `-z`.
---@param kind PrettyKind
---@param nulTerminate? boolean
---@return string
function M.entrySeparator(kind, nulTerminate)
  if kind == "oneline" or kind == "tFormat" then return "" end
  if nulTerminate then return "\0" end
  return "\n"
end

M.color = color   -- Nim's `export color`

return M
