-- `for-each-ref` -- list refs, filtered, through a format string.
--
-- git's `ref-filter.c` is three thousand lines because one engine serves
-- `for-each-ref`, `branch`, `tag` and `ls-remote` with an atom vocabulary
-- that reaches into messages, dates and conditionals.  gittle deleted its
-- mirror of that (`docs/minimize-2.md` B5): the logs the scope was drawn from
-- use four atoms.  So there is no atom grammar -- no `:lstrip=`, no
-- `*`-deref, no `--sort` -- just the six spellings below, and anything else
-- fails by name rather than printing an empty column.
--
--   %(refname)         the full name, `refs/heads/main`
--   %(refname:short)   the shortest unambiguous form, `main`
--   %(objectname)      the object ID the ref names, in full
--   %(objecttype)      commit, tree, blob or tag -- the default format uses it
--   %(upstream)        the configured upstream, from `branch.<n>.merge`
--   %(upstream:short)
--
-- `%%` and `%xx` are `util.interpolate`'s.
--
-- ## The reachability filters
--
-- `--merged X` is a **membership test**: the set X reaches is one walk for
-- the whole listing (`revwalk.ancestry`).  `--contains X` cannot be turned
-- round like that, so it is a walk per ref over a memo shared by the whole
-- listing (`Reach`, below) -- the memo is what makes `--contains v2.30.0
-- refs/tags` a second on git.git rather than twenty minutes, and git keeps
-- the same cache for the same reason (`ref-filter.c:contains_tag_algo`).
--
-- The selection (`RefFilter`, `collectRefs`, `applyFilterOpts`) is shared
-- with `branch` and `tag`; the format is not.

local cli, glob, refname, refs = require "cli", require "glob", require "refname", require "refs"
local repository, revision, revwalk = require "repository", require "revision", require "revwalk"
local str, oid, util = require "str", require "oid", require "util"

local fail = util.fail

local M = {}

-- `builtin/for-each-ref.c`.  A script reads this, so it is byte-exact (R1).
local defaultFormat = "%(objectname) %(objecttype)\t%(refname)"

---One ref of a listing, and the object it finally names.  A symbolic ref
---reports the object at the end of the chain, while `rf.symTarget` still says
---what it pointed at.
---@class RefRow
---@field rf Ref
---@field oid Oid

---What `for-each-ref`, `branch` and `tag` all narrow a listing with.  Every
---field is optional: an absent list is an empty one.
---@class RefFilter
---@field patterns string[]?
---@field contains Oid[]?      `--contains`
---@field noContains Oid[]?    `--no-contains`
---@field merged Oid[]?        `--merged`
---@field noMerged Oid[]?      `--no-merged`
---@field pointsAt Oid[]?      `--points-at`
---@field matchAsPath boolean? for-each-ref's matching, below
---@field count integer?       `--count`; 0 is no limit

---A RefFilter with every field filled in, overlaid with `t`.
---@param t? table
---@return RefFilter
function M.newRefFilter(t)
  local f = { patterns = {}, contains = {}, noContains = {}, merged = {}, noMerged = {},
              pointsAt = {}, matchAsPath = false, count = 0 }
  for k, v in pairs(t or {}) do f[k] = v end
  return f
end

-- ---------------------------------------------------------------------------
-- Selecting the refs
-- ---------------------------------------------------------------------------

---The two commands match their patterns against different things
---(`ref-filter.c:filter_pattern_match`):
---
---* `for-each-ref` matches the **full** name as a path -- a prefix ending at
---  a `/` matches, and a glob does not cross a `/`;
---* `branch` and `tag` match the **short** name with an ordinary glob, which
---  is why `tag -l 'v*'` works and `tag -l 'refs/tags/v*'` does not.
---@param name string
---@param patterns string[]
---@param asPath boolean
---@return boolean
function M.matchesPattern(name, patterns, asPath)
  if #patterns == 0 then return true end
  if not asPath then
    local short = refname.shortenRefname(name)
    for _, p in ipairs(patterns) do
      if glob.globMatch(p, short) then return true end
    end
    return false
  end
  for _, p in ipairs(patterns) do
    if #p <= #name and str.startsWith(name, p) and
       (#p == #name or name:byte(#p + 1) == 47 or p:byte(#p) == 47) then
      return true
    end
    if glob.globMatch(p, name, { pathname = true }) then return true end
  end
  return false
end

---One `--contains <commit>…`, answered for a whole listing.  `no` is every
---commit proved unable to reach a wanted one and `yes` every tip that could;
---both survive from ref to ref.  `cutoff` is the oldest wanted commit's date:
---nothing older can reach it (`ref-filter.c:contains_tag_algo`'s cutoff, clock
---skew and all -- agreeing with git is the point, R8).
---@class Reach
---@field wanted table<Oid, boolean>
---@field cutoff number
---@field yes table<Oid, boolean>
---@field no table<Oid, boolean>

---The wanted commits and the oldest of their dates.
---@return Reach
local function newReach(repo, wanted)
  local r = { wanted = {}, cutoff = math.huge, yes = {}, no = {} }
  for _, o in ipairs(wanted) do
    r.wanted[o] = true
    r.cutoff = math.min(r.cutoff, revwalk.readCommit(repo, o).committer.when0)
  end
  return r
end

---Does `tip`'s history include a wanted commit?  Depth first with an explicit
---stack.  A walk that **finds** one records only the tip (the commits passed
---are undecided); a walk that **finishes** without one has proved every
---commit it touched cannot reach a wanted commit, and records them all.
---@param r Reach
---@return boolean
local function reaches(repo, r, tip)
  local stack, walked = { tip }, {}
  while #stack > 0 do
    local o = stack[#stack]
    stack[#stack] = nil
    if not r.no[o] and not walked[o] then
      if r.wanted[o] or r.yes[o] then
        r.yes[tip] = true
        return true
      end
      local cm = revwalk.readCommit(repo, o)
      if cm.committer.when0 < r.cutoff then
        r.no[o] = true
      else
        walked[o] = true
        for _, p in ipairs(cm.parents) do stack[#stack + 1] = p end
      end
    end
  end
  for o in pairs(walked) do r.no[o] = true end
  return false
end

local function contains(list, x)
  for _, y in ipairs(list) do if y == x then return true end end
  return false
end

---Every ref under one of `prefixes` that survives the filters, in name
---order.  `prefixes` is a list because `branch -a` lists two namespaces and
---must not read the whole of `refs/` to do it; `allRefs` sorts each.
---@param repo Repository
---@param prefixes string[]
---@param f RefFilter
---@return RefRow[]
function M.collectRefs(repo, prefixes, f)
  f = M.newRefFilter(f)
  local result = {}
  local store = repository.refs(repo)
  local wantsReach = #f.contains + #f.noContains + #f.merged + #f.noMerged > 0
  -- One walk each, for the whole listing.
  local merged = #f.merged > 0 and revwalk.ancestry(repo, f.merged) or {}
  local noMerged = #f.noMerged > 0 and revwalk.ancestry(repo, f.noMerged) or {}
  local hasCon = #f.contains > 0 and newReach(repo, f.contains) or nil
  local noCon = #f.noContains > 0 and newReach(repo, f.noContains) or nil
  for _, prefix in ipairs(prefixes) do
    for _, rf in ipairs(refs.allRefs(store, prefix)) do
      if not M.matchesPattern(rf.name, f.patterns, f.matchAsPath) then goto continue end
      local o = rf.oid
      if refs.isSymbolic(rf) then
        local found, _, x = refs.resolveRef(store, rf.name)
        if not found then goto continue end
        o = x
      end
      -- `--points-at` matches the ref's own object *or* what it fully peels
      -- to (`ref-filter.c:match_points_at`).
      if #f.pointsAt > 0 and not contains(f.pointsAt, o) then
        local ok, peeled = util.catch(repository.peelTags, repo, o)
        if not ok then peeled = o end
        if peeled == o or not contains(f.pointsAt, peeled) then goto continue end
      end
      if wantsReach then
        -- A ref that does not lead to a commit -- a tag of a blob -- fails
        -- every reachability filter.
        local ok, tip = util.catch(repository.peelTo, repo, o, "commit")
        if not ok then goto continue end
        if hasCon and not reaches(repo, hasCon, tip) then goto continue end
        if noCon and reaches(repo, noCon, tip) then goto continue end
        if #f.merged > 0 and not merged[tip] then goto continue end
        if #f.noMerged > 0 and noMerged[tip] then goto continue end
      end
      result[#result + 1] = { rf = rf, oid = o }
      -- `--count` stops the walk rather than trimming afterwards.
      if f.count > 0 and #result >= f.count then return result end
      ::continue::
    end
  end
  return result
end

-- ---------------------------------------------------------------------------
-- The format
-- ---------------------------------------------------------------------------

---The format with every `%(atom)` replaced for this ref.
---@param repo Repository
---@param r RefRow
---@param format string
---@return string
local function expandRow(repo, r, format)
  local store = repository.refs(repo)
  return util.interpolate(format, function(atom)
    if atom == "refname" then return r.rf.name
    elseif atom == "refname:short" then return refs.shortenRef(store, r.rf.name)
    elseif atom == "objectname" then return oid.hex(r.oid)
    elseif atom == "objecttype" then return (repository.objectInfo(repo, r.oid))
    elseif atom == "upstream" or atom == "upstream:short" then
      -- Empty, not an error, when the branch has no upstream.
      local up = repository.upstreamRef(repo, r.rf.name)
      if up == "" or atom == "upstream" then return up end
      return refs.shortenRef(store, up)
    end
    fail("%(" .. atom .. ") is out of scope for gittle: for-each-ref has " ..
         "refname[:short], objectname, objecttype and upstream[:short]")
    return ""
  end)
end

-- ---------------------------------------------------------------------------
-- Entry point
-- ---------------------------------------------------------------------------

local options = {
  cli.opt { "--count", "value", arg = "<n>", help = "show at most <n> refs" },
  cli.opt { "--format", "value", arg = "<fmt>", help = "print each ref through a format string" },
  -- The ref-filter family (`ref-filter.c`): each takes an optional commit,
  -- HEAD when none is given.
  cli.opt { "--contains", "optNext", arg = "[<commit>]", help = "only refs containing the commit" },
  cli.opt { "--no-contains", "optNext", arg = "[<commit>]", help = "only refs not containing it" },
  cli.opt { "--merged", "optNext", arg = "[<commit>]", help = "only refs reachable from the commit" },
  cli.opt { "--no-merged", "optNext", arg = "[<commit>]", help = "only refs not reachable from it" },
  cli.opt { "--points-at", "optNext", arg = "[<object>]", help = "only refs pointing at the object" },
  cli.opt { "--sort", "refused",
            help = "trimmed with the atom grammar (docs/minimize-2.md B5); refs come in name order" },
}

---The filter half of a parse, for any command whose table includes the
---ref-filter rows above (or a subset of them, as `branch`'s does).
---@param c Ctx
---@param o Opts
---@param f RefFilter  updated in place; its lists must exist (`newRefFilter`)
function M.applyFilterOpts(c, o, f)
  local repo = cli.repo(c)
  for k, v in o:occurrences() do
    local at = v == "" and "HEAD" or v
    if k == "contains" then f.contains[#f.contains + 1] = revision.resolveCommittish(repo, at)
    elseif k == "no-contains" then f.noContains[#f.noContains + 1] = revision.resolveCommittish(repo, at)
    elseif k == "merged" then f.merged[#f.merged + 1] = revision.resolveCommittish(repo, at)
    elseif k == "no-merged" then f.noMerged[#f.noMerged + 1] = revision.resolveCommittish(repo, at)
    elseif k == "points-at" then f.pointsAt[#f.pointsAt + 1] = revision.resolveRevish(repo, at)
    end
  end
end

---Entry point: parse, collect the refs through the filter, expand each
---through the format.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdForEachRef(c, args)
  local o = cli.parse(options, args, "for-each-ref", "[<options>] [<pattern>…]")
  local f = M.newRefFilter { matchAsPath = true, patterns = o.args }
  M.applyFilterOpts(c, o, f)
  if o:has("count") then
    f.count = cli.intArg(o:val("count"),
      "option `count' expects an integer value with an optional k/m/g suffix")
  end
  local format = o:val("format", defaultFormat)
  local repo = cli.repo(c)
  for _, row in ipairs(M.collectRefs(repo, { refs.refsPrefix }, f)) do
    io.stdout:write(expandRow(repo, row, format), "\n")
  end
  io.stdout:flush()
  return 0
end

return M
