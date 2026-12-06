-- The ref listing `branch` and `tag` share: every ref under some prefixes,
-- narrowed by name patterns and by `--contains`.
--
-- git's `ref-filter.c` is around three thousand lines because one engine
-- serves `for-each-ref`, `branch`, `tag` and `ls-remote`, with a format
-- vocabulary of its own.  gittle had a `for-each-ref` over a slice of it until
-- the third minimisation pass (docs/minimize-3.md), which cut the command:
-- `branch -a` and `tag -l` answer what it was used for.  What is left is the
-- selection those two still print.
--
-- ## `--contains`
--
-- `--contains X` keeps refs whose history includes X: a walk per ref, over a
-- memo shared by the whole listing (`Reach`, below).  With the memo a thousand
-- refs cost about one walk over the history, and without it a thousand; git
-- keeps exactly this cache for exactly this reason
-- (`ref-filter.c:contains_tag_algo`).

local glob, refname, refs = require "glob", require "refname", require "refs"
local repository, revwalk, util = require "repository", require "revwalk", require "util"

local M = {}

---One ref of a listing, and the object it finally names.  A symbolic ref
---reports the object at the end of the chain, while `rf.symTarget` still says
---what it pointed at.
---@class RefRow
---@field rf Ref
---@field oid Oid

---What `branch` and `tag` narrow a listing with.  An absent list is empty.
---@class RefFilter
---@field patterns string[]?
---@field contains Oid[]?      `--contains`

---`branch` and `tag` match the **short** name with an ordinary glob, which is
---why `tag -l 'v*'` works and `tag -l 'refs/tags/v*'` does not
---(`ref-filter.c:filter_pattern_match`).
---@param name string
---@param patterns string[]
---@return boolean
local function matchesPattern(name, patterns)
  if #patterns == 0 then return true end
  local short = refname.shortenRefname(name)
  for _, p in ipairs(patterns) do
    if glob.globMatch(p, short) then return true end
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

---Every ref under one of `prefixes` that survives the filters, in name
---order.  `prefixes` is a list because `branch -a` lists two namespaces and
---must not read the whole of `refs/` to do it; `allRefs` sorts each.
---@param repo Repository
---@param prefixes string[]
---@param f RefFilter
---@return RefRow[]
function M.collectRefs(repo, prefixes, f)
  local patterns, wanted = f.patterns or {}, f.contains or {}
  local result = {}
  local store = repository.refs(repo)
  local reach = #wanted > 0 and newReach(repo, wanted) or nil
  for _, prefix in ipairs(prefixes) do
    for _, rf in ipairs(refs.allRefs(store, prefix)) do
      if not matchesPattern(rf.name, patterns) then goto continue end
      local o = rf.oid
      if refs.isSymbolic(rf) then
        local found, _, x = refs.resolveRef(store, rf.name)
        if not found then goto continue end
        o = x
      end
      if reach then
        -- A ref that does not lead to a commit -- a tag of a blob -- cannot
        -- be an ancestor of anything, so it fails the filter.
        local ok, tip = util.catch(repository.peelTo, repo, o, "commit")
        if not ok or not reaches(repo, reach, tip) then goto continue end
      end
      result[#result + 1] = { rf = rf, oid = o }
      ::continue::
    end
  end
  return result
end

return M
