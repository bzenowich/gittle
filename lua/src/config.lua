-- The configuration file subset: a flat INI parser, and line-editing writer.
--
-- Sections and variable names are case-insensitive and folded to lower case;
-- a subsection keeps its case.  Keys are stored as
-- `section.subsection.variable`, exactly the name `git config` takes.  Not
-- supported: `include.path` / `includeIf`.
--
-- Reading and editing share one scan of the lines (`scanLines`): which line
-- is a section header, which a variable, and which section is in force.  A
-- variable the reader sees and the editor does not would be a `config set`
-- that silently adds a duplicate.
--
-- Setting a variable is a *line edit*, not a re-serialisation: comments,
-- indentation and ordering are somebody's, and survive.
--
-- Lua shapes: `Config` is `{entries = {ConfigEntry...}}`; `getAll` and
-- `withPrefix` return arrays (which can also be iterated directly with
-- `for v in config.getAll(c, k) do`, see `iterArray`).

local sys, str, path, util = require "sys", require "str", require "path", require "util"
local byte, sub, lower = string.byte, string.sub, string.lower
local fail, failIf = util.fail, util.failIf

local M = {}

---@class ConfigEntry
---@field key string
---@field value string
---@field isBool boolean  the variable appeared with no `=`, meaning true

---@class Config
---@field entries ConfigEntry[]

---@class ScannedLine
---@field kind "other"|"section"|"variable"|"continuation"  the last: a line a backslash-continued value runs onto
---@field section string     the section in force, lowercased
---@field subsection string  case preserved
---@field hasSub boolean
---@field name string        lkVariable: the lowercased variable name
---@field indent string
---@field keyText string     the name exactly as written
---@field valueAt integer    1-based start of the value, or -1 for implicit true
---@field value string       variable with a value: the value parsed
---@field lastLine integer   the last line the variable occupies (continuations)

---A new, empty configuration.
---@return Config
function M.newConfig() return { entries = {} } end

-- May the byte appear in a variable name?  (`config.c:iskeychar`)
local function isNameChar(b)
  return b ~= nil and ((b >= 48 and b <= 57) or (b >= 65 and b <= 90) or
                       (b >= 97 and b <= 122) or b == 45)
end

local function isBlank(b) return b == 32 or b == 9 end

local escapes = { n = "\n", t = "\t", b = "\b", ["\\"] = "\\", ['"'] = '"' }

---Read the value that starts on line `lineNo` at 1-based `start`, just after
---its `=`: the value, and the line it ends on.
---
---A transcription of `config.c:parse_value`, whose rules are all in how it
---treats one character at a time, so the port keeps its shape: whitespace
---outside quotes is dropped before the value starts and trimmed after it
---ends, but kept in between; `#` or `;` outside quotes starts a comment that
---runs to the end of the line (a backslash there continues nothing); a
---backslash at the end of a line joins the next one, whose leading whitespace
---is kept if the value has begun; and a quote may stay open across such a
---join, but not across a plain newline.
---@return string value, integer lastLine
local function parseValue(lines, lineNo, start, p)
  local out = {}
  local quote, comment = false, false
  local trimLen = 0                               -- where trailing blanks began
  local n, i = lineNo, start
  local line = lines[n]
  while true do
    if i > #line then                             -- the newline
      failIf(quote, p .. ":" .. n .. ": unterminated quote")
      return table.concat(out, "", 1, trimLen > 0 and trimLen or #out), n
    end
    local c = sub(line, i, i)
    i = i + 1
    if comment then
      -- skip to the newline
    elseif not quote and (c == " " or c == "\t" or c == "\r") then
      if trimLen == 0 then trimLen = #out end
      if #out > 0 then out[#out + 1] = c end
    elseif not quote and (c == "#" or c == ";") then
      comment = true
    else
      trimLen = 0
      if c == "\\" then
        if i > #line then                         -- backslash-newline: join
          if n + 1 > #lines then return table.concat(out), n end  -- end of file
          n, i = n + 1, 1
          line = lines[n]
        else
          local e = sub(line, i, i)
          i = i + 1
          local r = escapes[e]
          if not r then fail(p .. ":" .. n .. ": bad escape '\\" .. e .. "'") end
          out[#out + 1] = r
        end
      elseif c == '"' then
        quote = not quote
      else
        out[#out + 1] = c
      end
    end
  end
end

---Classify every line and carry the current section along.
---@param lines string[]
---@param p string  the file, for messages
---@return ScannedLine[]
local function scanLines(lines, p)
  local section, subsection, hasSub = "", "", false
  local out = {}
  local continuedTo = 0  -- a value continues onto lines up to here
  for lineNo, line in ipairs(lines) do
    local sl = { kind = "other", section = section, subsection = subsection,
                 hasSub = hasSub, name = "", indent = "", keyText = "", valueAt = -1,
                 value = "", lastLine = lineNo }
    local n = #line
    -- A continuation line is part of the value above it, whatever it looks
    -- like -- `two` after `x = one \` is not a variable named `two`.
    if lineNo <= continuedTo then
      sl.kind = "continuation"
      n = 0                                       -- nothing to classify
    end
    local i = 1
    while i <= n and isBlank(byte(line, i)) do i = i + 1 end
    local c = byte(line, i)
    if i <= n and c ~= 35 and c ~= 59 then           -- not '#' or ';'
      if c == 91 then                                -- '['
        i = i + 1
        local nameStart = i
        while i <= n and (isNameChar(byte(line, i)) or byte(line, i) == 46) do i = i + 1 end
        section = lower(sub(line, nameStart, i - 1))
        subsection, hasSub = "", false
        while i <= n and isBlank(byte(line, i)) do i = i + 1 end
        if i <= n and byte(line, i) == 34 then       -- '"'
          i = i + 1
          local buf = {}
          while i <= n and byte(line, i) ~= 34 do
            if byte(line, i) == 92 and i + 1 <= n then i = i + 1 end
            buf[#buf + 1] = sub(line, i, i)
            i = i + 1
          end
          failIf(i > n, p .. ":" .. lineNo .. ": unterminated subsection")
          subsection = table.concat(buf)
          i = i + 1
          hasSub = true
          while i <= n and isBlank(byte(line, i)) do i = i + 1 end
        end
        failIf(i > n or byte(line, i) ~= 93, p .. ":" .. lineNo .. ": bad section header")
        sl = { kind = "section", section = section, subsection = subsection,
               hasSub = hasSub, name = "", indent = "", keyText = "", valueAt = -1,
               value = "", lastLine = lineNo }
      else
        local nameStart = i
        while i <= n and isNameChar(byte(line, i)) do i = i + 1 end
        if i > nameStart then
          sl.kind = "variable"
          sl.keyText = sub(line, nameStart, i - 1)
          sl.name = lower(sl.keyText)
          sl.indent = sub(line, 1, nameStart - 1)
          while i <= n and isBlank(byte(line, i)) do i = i + 1 end
          -- No `=` at all is an implicit true; anything else here is malformed.
          if i <= n then
            failIf(byte(line, i) ~= 61, p .. ":" .. lineNo .. ": bad config line")
            i = i + 1
            sl.valueAt = i
            sl.value, sl.lastLine = parseValue(lines, lineNo, i, p)
            continuedTo = sl.lastLine
          end
        end
      end
    end
    out[#out + 1] = sl
  end
  return out
end

---`section` or `section.subsection`.
local function fullSection(sl)
  if sl.hasSub then return sl.section .. "." .. sl.subsection end
  return sl.section
end

-- -- reading -------------------------------------------------------------------

---The whole parse: `scanLines`, which has already read each value
---(continuation lines joined), then each variable line into an entry.
---@param text string
---@param p string
---@return Config
function M.parseConfig(text, p)
  local result = { entries = {} }
  local entries = result.entries
  for i, sl in ipairs(scanLines(str.splitLines(text), p)) do
    if sl.kind == "variable" then
      failIf(sl.section == "", p .. ":" .. i .. ": variable outside a section")
      local key = fullSection(sl) .. "." .. sl.name
      if sl.valueAt < 0 then
        entries[#entries + 1] = { key = key, value = "true", isBool = true }
      else
        entries[#entries + 1] = { key = key, value = sl.value, isBool = false }
      end
    end
  end
  return result
end

---The user's own file: `GIT_CONFIG_GLOBAL`, else `~/.gitconfig` if it
---exists, else the XDG one if that exists, else `~/.gitconfig`.
---@return string
function M.globalConfigPath()
  local env = os.getenv("GIT_CONFIG_GLOBAL") or ""
  if env ~= "" then return env end
  local home = path.home()
  local classic = path.join(home, ".gitconfig")
  if sys.fileExists(classic) then return classic end
  local xdgHome = os.getenv("XDG_CONFIG_HOME") or path.join(home, ".config")
  local xdg = path.join(path.join(xdgHome, "git"), "config")
  if sys.fileExists(xdg) then return xdg end
  return classic
end

---Parse a file; an absent file is an empty configuration.
---@param p string
---@return Config
function M.loadConfig(p) return M.parseConfig(util.readIfExists(p), p) end

---Append `other`'s entries: later entries win (git's last-one-wins).
---@param c Config
---@param other Config
function M.add(c, other) util.extend(c.entries, other.entries) end

---The last value set for `key`, or "" if unset.
---@param c Config
---@param key string
---@return string
function M.get(c, key)
  local k = lower(key)
  local e = c.entries
  for i = #e, 1, -1 do
    if lower(e[i].key) == k then return e[i].value end
  end
  return ""
end

-- An array that can also be the iterator of a generic `for`: `for v in arr do`
-- walks it (Nim's `iterator`), and `ipairs(arr)` works as on any array.
local IterArray = {}
IterArray.__call = function(t)
  local i = (rawget(t, "__i") or 0) + 1
  if i > #t then rawset(t, "__i", nil); return nil end
  rawset(t, "__i", i)
  return t[i]
end

---Every value set for `key`, in file order (a remote's several `fetch`
---refspecs, say).
---@param c Config
---@param key string
---@return string[]
function M.getAll(c, key)
  local k = lower(key)
  local out = setmetatable({}, IterArray)
  for _, e in ipairs(c.entries) do
    if lower(e.key) == k then out[#out + 1] = e.value end
  end
  return out
end

---Is the key set at all?  An empty value is legal, so this is not `get ~= ""`.
---@param c Config
---@param key string
---@return boolean
function M.has(c, key)
  local k = lower(key)
  for _, e in ipairs(c.entries) do
    if lower(e.key) == k then return true end
  end
  return false
end

local truthy = { ["true"] = true, yes = true, on = true, ["1"] = true, [""] = true }
local falsy = { ["false"] = true, no = true, off = true, ["0"] = true }

---A boolean as git reads one; anything unrecognised is the default.
---@param c Config
---@param key string
---@param default boolean
---@return boolean
function M.getBool(c, key, default)
  if not M.has(c, key) then return default end
  local v = lower(M.get(c, key))
  if truthy[v] then return true end
  if falsy[v] then return false end
  return default
end

---An integer, or the default when unset or malformed.
---@param c Config
---@param key string
---@param default integer
---@return integer
function M.getInt(c, key, default)
  if not M.has(c, key) then return default end
  return str.parseInt(str.strip(M.get(c, key))) or default
end

---Every entry whose key starts with `prefix.` (the extension gate walks
---`extensions.*` with it).
---@param c Config
---@param prefix string
---@return ConfigEntry[]
function M.withPrefix(c, prefix)
  local p = lower(prefix) .. "."
  local out = setmetatable({}, IterArray)
  for _, e in ipairs(c.entries) do
    if str.startsWith(lower(e.key), p) then out[#out + 1] = e end
  end
  return out
end

-- -- writing -------------------------------------------------------------------

---@class SplitKey
---@field section string
---@field subsection string
---@field hasSub boolean
---@field name string

---`section.subsection.name` taken apart: the subsection is everything
---between the first and last dot (`branch.release.2.x.merge`), case kept.
---@param key string
---@return SplitKey
function M.splitKey(key)
  local first = str.find(key, ".")
  failIf(not first or first <= 1, "key does not contain a section: " .. key)
  ---@cast first integer
  local last = str.rfind(key, ".") --[[@as integer]]
  failIf(last == #key, "key does not contain a variable name: " .. key)
  local r = { section = lower(sub(key, 1, first - 1)), name = lower(sub(key, last + 1)),
              subsection = "", hasSub = false }
  if last > first then
    r.subsection = sub(key, first + 1, last - 1)
    r.hasSub = true
  end
  return r
end

---Render a value so the parser reads back exactly what was stored, quoting
---only where needed.
local valueEscapes = { ["\\"] = "\\\\", ['"'] = '\\"', ["\n"] = "\\n", ["\t"] = "\\t" }
local function quoteValue(v)
  local s = v:gsub('[\\"\n\t]', valueEscapes)
  if #v == 0 or isBlank(byte(v, 1)) or isBlank(byte(v, -1)) or v:find('["\n#;]') then
    return '"' .. s .. '"'
  end
  return s
end

---The header line for a section, subsection quoted as git writes it.
local function sectionHeader(k)
  if k.hasSub then
    return "[" .. k.section .. ' "' ..
      str.replace(str.replace(k.subsection, "\\", "\\\\"), '"', '\\"') .. '"]'
  end
  return "[" .. k.section .. "]"
end

---Section names compare case-insensitively, subsections exactly.
local function sameSection(sl, k)
  return sl.section == k.section and sl.hasSub == k.hasSub and
    (not k.hasSub or sl.subsection == k.subsection)
end

---The file as lines, without the empty element a trailing newline makes.
local function fileLines(text)
  if sub(text, -1) == "\n" then text = sub(text, 1, -2) end
  if text == "" then return {} end
  return str.splitLines(text)
end

---Set `key` to `value` in the file, creating the file, the section or the
---variable as needed.  An existing variable keeps its indentation and the
---spelling of its name.  Several existing values is an error, as git's
---`cmd_config_set` ("cannot overwrite multiple values").
---@param p string
---@param key string
---@param value string
function M.setConfigValue(p, key, value)
  local k = M.splitKey(key)
  local lines = fileLines(util.readIfExists(p))
  local scanned = scanLines(lines, p)
  local lastMatch, matches, sectionEnd = -1, 0, -1
  for i, sl in ipairs(scanned) do
    if sl.kind == "variable" and sameSection(sl, k) and sl.name == k.name then
      lastMatch = i
      matches = matches + 1
    end
    if sameSection(sl, k) and sl.kind ~= "other" then sectionEnd = i end
  end
  failIf(matches > 1, key .. " has multiple values")
  if lastMatch > 0 then
    -- The new value replaces the old one's continuation lines too.
    local sl = scanned[lastMatch]
    lines[lastMatch] = sl.indent .. sl.keyText .. " = " .. quoteValue(value)
    for j = sl.lastLine, lastMatch + 1, -1 do table.remove(lines, j) end
  elseif sectionEnd > 0 then
    table.insert(lines, sectionEnd + 1, "\t" .. k.name .. " = " .. quoteValue(value))
  else
    lines[#lines + 1] = sectionHeader(k)
    lines[#lines + 1] = "\t" .. k.name .. " = " .. quoteValue(value)
  end
  sys.mkdirAll(path.parentDir(p))
  sys.writeFile(p, table.concat(lines, "\n") .. "\n")
end

---Remove `key`; the number of lines removed.  Several values without `all`
---is an error.  A section left with nothing in it (not even a comment)
---loses its header too, as git does.
---@param p string
---@param key string
---@param all boolean
---@return integer
function M.unsetConfigValue(p, key, all)
  local k = M.splitKey(key)
  if not sys.fileExists(p) then return 0 end
  local lines = fileLines(util.readWholeFile(p))
  local scanned = scanLines(lines, p)
  local matches = {}
  for i, sl in ipairs(scanned) do
    if sl.kind == "variable" and sameSection(sl, k) and sl.name == k.name then
      matches[#matches + 1] = i
    end
  end
  if #matches == 0 then return 0 end
  failIf(#matches > 1 and not all, key .. " has multiple values")
  for i = #matches, 1, -1 do
    for j = scanned[matches[i]].lastLine, matches[i], -1 do table.remove(lines, j) end
  end

  local after = scanLines(lines, p)
  local drop = {}
  for i, sl in ipairs(after) do
    if sl.kind == "section" and sameSection(sl, k) then
      local empty = true
      for j = i + 1, #after do
        if after[j].kind == "section" then break end
        if after[j].kind == "variable" or str.strip(lines[j]) ~= "" then
          empty = false
          break
        end
      end
      if empty then drop[#drop + 1] = i end
    end
  end
  for i = #drop, 1, -1 do table.remove(lines, drop[i]) end

  sys.writeFile(p, table.concat(lines, "\n") .. "\n")
  return #matches
end

return M
