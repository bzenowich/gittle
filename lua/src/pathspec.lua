-- Pathspecs: the argument type nearly every command's `<path>…` really is.
--
-- Four things happen to one before it matches anything:
--
-- 1. **It is relative to the current directory**, not the working-tree root;
--    the prefix is applied once, here, and everything downstream is
--    root-relative.
-- 2. **Magic may be attached**, long -- `:(glob,icase)*.c` -- or short:
--    `:/` for `top`, `:!` or `:^` for `exclude`.
-- 3. **A bare name matches the directory's whole subtree.**
-- 4. **Wildcards cross `/` by default.**  `:(glob)` is what makes `*` stop at
--    a separator -- it is glob.lua's `pathname` flag, and `:(icase)` its
--    `ignoreCase`, and nothing else.
--
-- Magic implemented: `literal`, `glob`, `icase`, `top`, `exclude`.  An unknown
-- word is refused rather than ignored -- silently matching more than was
-- asked for is how a `clean` deletes the wrong thing.
--
-- **Exclusion is a filter, not a pattern**: `:!pat` removes what other items
-- matched, so a pathspec of nothing but exclusions matches everything else.
--
-- Lua shapes: a `Pathspec` is `{items = {...}, prefix = ""}`; `PathMatch` is
-- a string ("none" < "recursive" < "fnmatch" < "exact", ranked by
-- `M.matchRank`); `itemRaw` takes a **1-based** item number.

local glob, util, str, pathm = require "glob", require "util", require "str", require "path"
local sub, byte, find, lower = string.sub, string.byte, string.find, string.lower
local fail, failIf = util.fail, util.failIf
local globMatch = glob.globMatch

local M = {}

---@class PathspecItem
---@field raw string        as typed, for `--error-unmatch` and error messages
---@field pattern string    root-relative, after the prefix and magic are applied
---@field flags GlobFlags   `:(glob)` is `pathname`, `:(icase)` is `ignoreCase`
---@field exclude boolean
---@field top boolean       `:(top)` / `:/`: root-relative, no prefix applied
---@field literal boolean   no wildcards; the bytes mean themselves
---@field wildcardAt integer  length of the literal prefix (0-based offset of the first wildcard)

---@class Pathspec
---@field items PathspecItem[]
---@field prefix string     the current directory, root-relative, "" or "sub/"

---@alias PathMatch "none"|"recursive"|"fnmatch"|"exact"

-- git's order: a stronger match outranks a weaker one (`ce_path_match`).
M.matchRank = { none = 0, recursive = 1, fnmatch = 2, exact = 3 }

---`foo/` and `foo` name the same thing, and a leading `/` is not an anchor
---in a pathspec -- git strips it.
local function stripSlashes(s) return (s:gsub("^/+", ""):gsub("/+$", "")) end

---Resolve a pathspec against the directory it was typed in.  `..` is honored
---and a result above the working tree refused.  A `:(top)` item means its
---bytes: `:(top).` is the literal path `.`, not the whole tree.
local function applyPrefix(pattern, prefix, top)
  if top then return stripSlashes(pattern) end
  local result = stripSlashes(pathm.normalize(prefix .. pattern))
  failIf(result == ".." or str.startsWith(result, "../"),
         "'" .. pattern .. "' is outside the repository")
  if result == "." then result = "" end
  return result
end

---A plain path name, as typed in the directory `prefix`, made root-relative
---(`mv`, `rm`, `check-ignore` name files outright; git's `prefix_path`).
---@param p string
---@param prefix string
---@return string
function M.inPrefix(p, prefix) return applyPrefix(p, prefix, false) end

---One pathspec into its parts: the magic, the prefix-relative path, and the
---length of the literal prefix a directory walk prunes on.
---@return PathspecItem
local function parseItem(spec, prefix)
  local it = { raw = spec, pattern = "", flags = {}, exclude = false, top = false,
               literal = false, wildcardAt = 0 }
  local top = false
  local pattern = spec
  if byte(spec, 1) == 58 then                         -- ':'
    local i = 2                                       -- 1-based, after the ':'
    if byte(spec, i) == 40 then                       -- '('
      local close = find(spec, ")", i, true)
      if not close then
        fail("missing ')' at the end of pathspec magic in '" .. spec .. "'")
      end
      ---@cast close integer
      for _, word in ipairs(str.split(sub(spec, i + 1, close - 1), ",")) do
        local w = str.strip(word)
        if w == "" then -- nothing
        elseif w == "top" then top = true
        elseif w == "literal" then it.literal = true
        elseif w == "glob" then it.flags.pathname = true
        elseif w == "icase" then it.flags.ignoreCase = true
        elseif w == "exclude" then it.exclude = true
        else
          fail("Invalid pathspec magic '" .. word .. "' in '" .. spec .. "'\n" ..
               "  gittle understands top, literal, glob, icase and exclude")
        end
      end
      i = close + 1
    else
      -- The short form: one-character signatures up to `:` or a non-signature.
      while i <= #spec do
        local sig = sub(spec, i, i)
        if sig ~= "/" and sig ~= "!" and sig ~= "^" and sig ~= ":" then break end
        i = i + 1
        if sig == ":" then break end
        if sig == "/" then top = true else it.exclude = true end
      end
    end
    pattern = sub(spec, i)
  end
  failIf(it.literal and it.flags.pathname,
         "'literal' and 'glob' are incompatible in '" .. spec .. "'")
  it.top = top
  it.pattern = applyPrefix(pattern, prefix, top)
  local w = find(it.pattern, "[%*%?%[\\]")
  it.wildcardAt = (it.literal or not w) and #it.pattern or w - 1
  return it
end

---Parse the command line's pathspecs.  `implicitPrefix` is git's
---`PATHSPEC_PREFER_CWD`: with no pathspec, the current directory becomes one.
---@param specs string[]
---@param prefix? string
---@param implicitPrefix? boolean
---@return Pathspec
function M.parsePathspec(specs, prefix, implicitPrefix)
  prefix = prefix or ""
  local ps = { items = {}, prefix = prefix }
  if #specs == 0 then
    if implicitPrefix and #prefix > 0 then ps.items[1] = parseItem(".", prefix) end
    return ps
  end
  for i, s in ipairs(specs) do ps.items[i] = parseItem(s, prefix) end
  return ps
end

---No items: matches everything.
---@param ps Pathspec
function M.isEmpty(ps) return #ps.items == 0 end

---One item against one root-relative path, and *how* it matched.  The subtree
---rule applies except under `:(glob)`; `rm` needs the kind to tell `rm dir`
---from `rm 'dir/*'` (`dir.c:match_pathspec_item`).
---@param it PathspecItem
---@param p string
---@return PathMatch
local function matchItem(it, p)
  local pat = it.pattern
  local n = #pat
  if n == 0 then return "recursive" end
  local icase = it.flags.ignoreCase
  if p == pat or (icase and lower(p) == lower(pat)) then return "exact" end
  if not it.flags.pathname and #p > n and byte(p, n + 1) == 47 then
    local head = sub(p, 1, n)
    if head == pat or (icase and lower(head) == lower(pat)) then return "recursive" end
  end
  if it.literal then return "none" end
  if globMatch(pat, p, it.flags) then return "fnmatch" end
  return "none"
end

local function matchesItem(it, p) return matchItem(it, p) ~= "none" end

---Does the path match?  An empty pathspec matches everything.
---@param ps Pathspec
---@param p string
---@return boolean
function M.matches(ps, p)
  local items = ps.items
  local sawPositive, matched = false, false
  for k = 1, #items do
    local it = items[k]
    if it.exclude then
      if matchesItem(it, p) then return false end
    else
      sawPositive = true
      if not matched and matchesItem(it, p) then matched = true end
    end
  end
  return matched or not sawPositive
end

---Is it worth walking into this directory?  Purely an optimisation; it must
---never say false for a directory that could contain a match.
---@param ps Pathspec
---@param dir string
---@return boolean
function M.mightMatchDir(ps, dir)
  if #ps.items == 0 then return true end
  for _, it in ipairs(ps.items) do
    if not it.exclude then
      local pat = it.pattern
      if #pat == 0 or #dir == 0 or matchesItem(it, dir) or
         str.startsWith(pat, dir .. "/") or
         (it.wildcardAt < #pat and
          str.countByte(sub(pat, 1, it.wildcardAt), "/") <= str.countByte(dir, "/") + 1) then
        return true
      end
    end
  end
  return false
end

---The items that name a path outright, with no wildcard and no exclusion:
---`for p in pathspec.literalPaths(ps) do`.
---@param ps Pathspec
---@return fun(): string?
function M.literalPaths(ps)
  local k = 0
  return function()
    while true do
      k = k + 1
      local it = ps.items[k]
      if not it then return nil end
      if not it.exclude and it.wildcardAt >= #it.pattern and #it.pattern > 0 then
        return it.pattern
      end
    end
  end
end

---An item as git spells it under `PATHSPEC_PREFIX_ORIGIN`: its magic and how
---much of the pattern the current directory supplied, `:(glob,prefix:4)sub/n*`
---(`pathspec.c:prefix_magic`, magic in its table's order).
---@param it PathspecItem
---@param prefix string
---@return string
local function originSpelling(it, prefix)
  local magic = {}
  if it.top then magic[#magic + 1] = "top" end
  if it.literal then magic[#magic + 1] = "literal" end
  if it.flags.pathname then magic[#magic + 1] = "glob" end
  if it.flags.ignoreCase then magic[#magic + 1] = "icase" end
  local n = (not it.top and #prefix > 0 and sub(it.pattern, 1, #prefix) == prefix)
            and #prefix or 0
  magic[#magic + 1] = "prefix:" .. n
  return ":(" .. table.concat(magic, ",") .. ")" .. it.pattern
end

---The first positive item that matched nothing in `paths`, as the user spelled
---it (or, with `origin`, as `originSpelling` does), or "" when they all
---matched something.
---@param ps Pathspec
---@param paths string[]
---@param origin? boolean
---@return string
function M.firstUnmatched(ps, paths, origin)
  for _, it in ipairs(ps.items) do
    if not it.exclude then
      local any = false
      for i = 1, #paths do
        if matchesItem(it, paths[i]) then any = true; break end
      end
      if not any then return origin and originSpelling(it, ps.prefix) or it.raw end
    end
  end
  return ""
end

---@param ps Pathspec
function M.itemCount(ps) return #ps.items end
---The raw spelling of item `i` (**1-based**).
---@param ps Pathspec
---@param i integer
function M.itemRaw(ps, i) return ps.items[i].raw end

---For each item (1-based, parallel to `items`), the strongest way it matched
---any of `paths`.  `rm` asks per argument "did this name a directory".
---@param ps Pathspec
---@param paths string[]
---@return PathMatch[]
function M.matchKinds(ps, paths)
  local rank = M.matchRank
  local result = {}
  for i, it in ipairs(ps.items) do
    local best = "none"
    if not it.exclude then
      for k = 1, #paths do
        local m = matchItem(it, paths[k])
        if rank[m] > rank[best] then best = m end
      end
    end
    result[i] = best
  end
  return result
end

---A root-relative path as the user should see it: relative to the directory
---the command ran in (`../abspath.c` above it, no leading `./`).
---@param p string
---@param prefix string
---@return string
function M.relativeTo(p, prefix)
  if #prefix == 0 then return p end
  if str.startsWith(p, prefix) then return sub(p, #prefix + 1) end
  return pathm.relative(p, (prefix:gsub("/+$", "")))
end

---The path as a command should print it: relative to where it was run.
---@param ps Pathspec
---@param p string
function M.displayPath(ps, p) return M.relativeTo(p, ps.prefix) end

return M
