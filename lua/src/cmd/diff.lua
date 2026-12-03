-- `diff` -- show changes between trees, the index, and the working tree.
--
-- Everything it does lives in `diffcore.lua`; what is left is deciding
-- **which two things are compared**, which the arguments imply:
--
-- | arguments | old side | new side |
-- |---|---|---|
-- | none | the index | the working tree |
-- | `--cached` | `HEAD` | the index |
-- | `--cached <commit>` | that commit's tree | the index |
-- | `<commit>` | that commit's tree | the working tree |
-- | `<commit> <commit>` | the first tree | the second |
-- | `--no-index <a> <b>` | a file | a file |
--
-- A leading argument that names an object is a revision and anything after
-- it a path, as in `log`; `--` settles it.

local cli, color, diffcore = require "cli", require "color", require "diffcore"
local index, pathspec, refs = require "index", require "pathspec", require "refs"
local repository, revision, revwalk = require "repository", require "revision", require "revwalk"
local util = require "util"

local M = {}

local failIf = util.failIf

---Two plain files, both read from the filesystem; the names are kept apart
---because `diff --no-index x y` says `diff --git a/x b/y`.
---@return DiffPair
local function noIndexPair(a, b)
  local aSt, bSt = index.statPath(a), index.statPath(b)
  failIf(not aSt, "cannot read '" .. a .. "'")
  failIf(not bSt, "cannot read '" .. b .. "'")
  return diffcore.newDiffPair { oldPath = a, path = b,
                                oldMode = index.modeForFile(aSt), newMode = index.modeForFile(bSt),
                                oldFromWork = true, newFromWork = true }
end

local synopsis = "[<options>] [<commit>] [<commit>] [--] [<path>…]\n--no-index [<options>] <path> <path>"
local options = {
  cli.opt { "--cached|--staged", help = "the index against a commit (HEAD by default)" },
  cli.opt { "--no-index", help = "two files, outside any repository" },
}

---`resolveTree`, or nil when the argument is not one.  A *refusal* is
---re-raised: it is not "try it as a path" (docs/minimize-2.md §B3).
local function tryTree(repo, r)
  local ok, t = pcall(revision.resolveTree, repo, r)
  if ok then return t end
  if util.isGittleError(t) and not revision.isRefused(t) then return nil end
  error(t, 0)
end

---Entry point: parse, work out which two of the three things are compared,
---and render.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdDiff(c, args)
  local p = cli.parse(require("cmd.log").allOptions(options, diffcore.diffOptions),
                      args, "diff", synopsis, false, false)
  local o = diffcore.defaultDiffOpts()
  o.color = color.isTty()   -- `color.ui=auto`; `--color`/`--no-color` override
  diffcore.applyDiffOpts(p, o)
  local cached = p:has("cached")
  local noIndex = p:has("no-index")
  local seenDashDash = p.dashDash
  -- Before `--` a word is a revision; after it, a path.
  local revs, specs = p:splitArgs()
  if next(o.formats) == nil then o.formats = { patch = true } end
  diffcore.checkDiffOpts(o)

  if noIndex then
    failIf(#revs ~= 2, "--no-index needs exactly two paths")
    local text, changed = diffcore.renderDiff(nil, { noIndexPair(revs[1], revs[2]) }, o)
    io.stdout:write(text)
    -- `--no-index` is `diff(1)`: its status always reports a difference.
    return changed and 1 or 0
  end

  local repo = cli.repo(c)

  -- `A..B` is `A B`; `A...B` is the merge base against B.  Without `--`, a
  -- non-revision is a path, and so is everything after it.
  local trees = {}
  for _, r in ipairs(revs) do
    local handled = false
    local dots = r:find("..", 1, true)
    if dots and r ~= ".." and (seenDashDash or #specs == 0) then
      local symmetric = r:byte(dots + 2) == 46
      local lhs = dots == 1 and "HEAD" or r:sub(1, dots - 1)
      local rhsAt = dots + (symmetric and 3 or 2)
      local rhs = rhsAt > #r and "HEAD" or r:sub(rhsAt)
      if revision.looksLikeRev(repo, lhs) and revision.looksLikeRev(repo, rhs) then
        local b = revision.resolveCommittish(repo, rhs)
        local a = symmetric and revwalk.mergeBase(repo, revision.resolveCommittish(repo, lhs), b)
                  or revision.resolveCommittish(repo, lhs)
        failIf(symmetric and require("oid").isNull(a),
               "fatal: " .. lhs .. " and " .. rhs .. " have no merge base")
        trees[#trees + 1] = (repository.peelTo(repo, a, "tree"))
        trees[#trees + 1] = (repository.peelTo(repo, b, "tree"))
        handled = true
      end
    end
    if not handled then
      local t = tryTree(repo, r)
      if t and (seenDashDash or #specs == 0) then trees[#trees + 1] = t
      else
        revision.failAmbiguous(repo, r)
        specs[#specs + 1] = r
      end
    end
  end

  failIf(#trees > 2, "gittle diff takes at most two commits")
  local ps = pathspec.parsePathspec(specs, repo.prefix)
  local idx = index.readIndex(repository.indexPath(repo))

  ---HEAD's tree, or a clear refusal on an unborn branch.
  local function headTree()
    local found, _, h = refs.resolveRef(repository.refs(repo), refs.headRef)
    failIf(not found, "no commits yet on '" .. repository.headRefName(repo) .. "'")
    return (repository.peelTo(repo, h, "tree"))
  end

  local pairs0
  if #trees == 2 then pairs0 = diffcore.pairsTreeTree(repo, trees[1], trees[2], ps)
  elseif cached then
    pairs0 = diffcore.pairsTreeIndex(repo, #trees == 1 and trees[1] or headTree(), idx, ps)
  elseif #trees == 1 then pairs0 = diffcore.pairsTreeWork(repo, trees[1], idx, ps)
  else pairs0 = diffcore.pairsIndexWork(repo, idx, ps) end

  local text, changed = diffcore.renderDiff(repo, pairs0, o)
  io.stdout:write(text)
  io.stdout:flush()
  return (o.exitCode and changed) and 1 or 0
end

return M
