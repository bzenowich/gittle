-- `.gitignore`: deciding whether an untracked path should be seen at all.
--
-- Five commands' engine (`add`, `status`, `clean`, `ls-files`,
-- `check-ignore`).  The matching is glob.lua; this is the adapter that adds
-- what git's `dir.c` adds: negation, anchoring, the basename rule, and the
-- precedence between files.
--
-- Sources, consulted in this order -- the **first list with any matching
-- pattern decides** (`dir.c:last_matching_pattern_from_lists`):
--
-- 1. the `.gitignore` in the path's own directory, then its parent's, up to
--    the root -- deepest first;
-- 2. `$GIT_COMMON_DIR/info/exclude` (shared by linked worktrees);
-- 3. `core.excludesFile`, default `~/.config/git/ignore`.
--
-- Within one list the **last** matching line decides, so a later `!pat`
-- re-includes.  A pattern with no `/` matches a **basename** at any depth
-- (`PATTERN_FLAG_NODIR` + `match_basename`); one with a `/` is anchored to
-- its file's directory, in pathname mode.
--
-- **The trap**: a file whose parent directory is excluded cannot be
-- re-included -- git never descends into an excluded directory.  A walk gets
-- that by pruning; for a path handed over directly, `decide` tests every
-- ancestor top down first.
--
-- `clean -x` means "there are no ignore files": `newEmptyIgnore`.
--
-- Lua shapes: an `Ignore` is a table; a `nil` Ignore excludes nothing.
-- `decide` returns a `Decision` table -- when nothing matched it is a shared
-- read-only `{found = false, ignored = false, ...}`, so do not mutate one.

local util, str, pathm = require "util", require "str", require "path"
local sub, byte, find = string.sub, string.byte, string.find
local globMatch = require("glob").globMatch

local M = {}

---@class IgnorePattern
---@field pat string       `!`, a trailing `/` and an anchoring `/` already gone
---@field raw string       the line as written, which `check-ignore -v` prints
---@field negated boolean
---@field mustBeDir boolean
---@field noDir boolean    no `/` in it: matches a basename at any depth
---@field lineNo integer

---@class PatternList
---@field base string      root-relative directory, "" or ending in `/`
---@field src string       the file it was read from, as `check-ignore -v` names it
---@field patterns IgnorePattern[]

---@class Ignore
---@field workTree string
---@field noFiles boolean            `clean -x`: consult no pattern file at all
---@field fileLists PatternList[]    excludesFile, then info/exclude
---@field dirLists table<string, PatternList>

---@class Decision
---@field found boolean     did any pattern match?
---@field ignored boolean   ... and was it not a `!`?
---@field src string        the pattern file
---@field lineNo integer    1-based, counting every line including blanks
---@field text string       as written, `!` and trailing `/` included

---@type Decision
local notFound = { found = false, ignored = false, src = "", lineNo = 0, text = "" }

local PATHNAME = { pathname = true }

---`dir.c:trim_trailing_spaces`: trailing spaces go unless escaped.
local function trimTrailingSpaces(line)
  local lastSpace, i, n = -1, 1, #line
  while i <= n do
    local c = byte(line, i)
    if c == 92 then                     -- '\\'
      i = i + 1
      if i > n then return line end
      lastSpace = -1
    elseif c == 32 then
      if lastSpace < 0 then lastSpace = i end
    else
      lastSpace = -1
    end
    i = i + 1
  end
  if lastSpace >= 0 then return sub(line, 1, lastSpace - 1) end
  return line
end

---One line into a pattern.  NODIR is decided *after* the trailing `/` is
---removed (so `sub/` matches at any depth) and *before* the anchoring one
---(so `/sub` is anchored).
---@return IgnorePattern
local function parsePattern(raw)
  local p = { raw = raw, negated = false, mustBeDir = false, lineNo = 0 }
  local s = raw
  if byte(s, 1) == 33 then p.negated = true; s = sub(s, 2) end
  if byte(s, -1) == 47 then p.mustBeDir = true; s = sub(s, 1, -2) end
  p.noDir = find(s, "/", 1, true) == nil
  if byte(s, 1) == 47 then s = sub(s, 2) end
  p.pat = s
  return p
end

---Every pattern in one file, with its base directory and reporting name.
---@return PatternList
local function readPatternList(file, base, src)
  local pl = { base = base, src = src, patterns = {} }
  local lineNo = 0
  for _, rawLine in ipairs(str.split(util.readIfExists(file), "\n")) do
    lineNo = lineNo + 1
    local line = rawLine
    if byte(line, -1) == 13 then line = sub(line, 1, -2) end
    if #line > 0 and byte(line, 1) ~= 35 then
      line = trimTrailingSpaces(line)
      if #line > 0 then
        local p = parsePattern(line)
        p.lineNo = lineNo
        pl.patterns[#pl.patterns + 1] = p
      end
    end
  end
  return pl
end

---The last matching pattern in one list, scanned backwards.
---@param pl PatternList
---@return Decision
local function lastMatchIn(pl, p, isDir)
  local pats = pl.patterns
  if #pats == 0 then return notFound end
  local slash = p:match("^.*()/")
  local base = slash and sub(p, slash + 1) or p
  local plBase = pl.base
  local nb = #plBase
  for i = #pats, 1, -1 do
    local pt = pats[i]
    local hit
    if pt.mustBeDir and not isDir then hit = false
    elseif pt.noDir then hit = globMatch(pt.pat, base)
    elseif #p > nb and sub(p, 1, nb) == plBase then
      hit = globMatch(pt.pat, sub(p, nb + 1), PATHNAME)
    else hit = false end
    if hit then
      return { found = true, ignored = not pt.negated, src = pl.src,
               lineNo = pt.lineNo, text = pt.raw }
    end
  end
  return notFound
end

---The two whole-repository lists, read once; per-directory lists are read
---lazily and cached.
---@param repo Repository
---@return Ignore
function M.newIgnore(repo)
  local ig = { workTree = repo.workTree, noFiles = false, fileLists = {}, dirLists = {} }
  local config = require "config"
  local excludesFile = config.get(repo.cfg, "core.excludesFile")
  local home = os.getenv("HOME") or ""
  if #excludesFile == 0 then
    excludesFile = pathm.join(pathm.join(
      os.getenv("XDG_CONFIG_HOME") or pathm.join(home, ".config"), "git"), "ignore")
  elseif str.startsWith(excludesFile, "~/") then
    excludesFile = pathm.join(home, sub(excludesFile, 3))
  end
  -- `check-ignore -v` names info/exclude as seen from the top of the tree.
  local info = pathm.join(pathm.join(repo.commonDir, "info"), "exclude")
  local infoName = info
  if #repo.workTree > 0 and str.startsWith(infoName, repo.workTree .. "/") then
    infoName = sub(infoName, #repo.workTree + 2)
  end
  -- Scanned in reverse, so info/exclude is consulted before the global file.
  ig.fileLists[1] = readPatternList(excludesFile, "", excludesFile)
  ig.fileLists[2] = readPatternList(info, "", infoName)
  return ig
end

---An engine with no files behind it: `clean -x`.
---@param repo Repository
---@return Ignore
function M.newEmptyIgnore(repo)
  return { workTree = repo.workTree, noFiles = true, fileLists = {}, dirLists = {} }
end

---The `.gitignore` in `dir` (root-relative, "" or ending in `/`), cached.
---@param ig Ignore
---@return PatternList
local function listFor(ig, dir)
  local pl = ig.dirLists[dir]
  if pl then return pl end
  if ig.noFiles then
    pl = { base = dir, src = "", patterns = {} }
  else
    pl = readPatternList(pathm.join(ig.workTree, dir .. ".gitignore"), dir,
                         dir .. ".gitignore")
  end
  ig.dirLists[dir] = pl
  return pl
end

---What the rules say about this path on its own: deepest `.gitignore` first,
---then the whole-repository lists in reverse.  The first list with any
---opinion wins outright.
---@param ig Ignore?
---@return Decision
local function lastMatch(ig, p, isDir)
  if ig == nil then return notFound end
  local dir = p
  while true do
    local slash = dir:match("^.*()/")
    dir = slash and sub(dir, 1, slash) or ""          -- keeps the trailing '/'
    local d = lastMatchIn(listFor(ig, dir), p, isDir)
    if d.found then return d end
    if #dir == 0 then break end
    dir = sub(dir, 1, -2)
  end
  for i = #ig.fileLists, 1, -1 do
    local d = lastMatchIn(ig.fileLists[i], p, isDir)
    if d.found then return d end
  end
  return notFound
end

---Which pattern settles this path, ancestors included?  Top down: an excluded
---ancestor settles everything beneath it; a `!` on an ancestor says nothing
---about its contents (`dir.c:prep_exclude`).
---@param ig Ignore?
---@param p string
---@param isDir boolean
---@return Decision
function M.decide(ig, p, isDir)
  local at = 1
  while true do
    local slash = find(p, "/", at, true)
    if not slash then break end
    local d = lastMatch(ig, sub(p, 1, slash - 1), true)
    if d.ignored then return d end
    at = slash + 1
  end
  return lastMatch(ig, p, isDir)
end

---Is the path ignored?
---@param ig Ignore?
---@param p string
---@param isDir boolean
---@return boolean
function M.isIgnored(ig, p, isDir)
  if ig == nil then return false end
  return M.decide(ig, p, isDir).ignored
end

return M
