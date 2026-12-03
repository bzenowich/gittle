-- `reset` -- move HEAD, and optionally what follows it.
--
-- The three modes are how far down the stack the change goes:
--
-- | | HEAD | index | working tree |
-- |---|---|---|---|
-- | `--soft` | moves | untouched | untouched |
-- | `--mixed` (default) | moves | reset to the commit | untouched |
-- | `--hard` | moves | reset to the commit | reset to the commit |
--
-- The pathspec form is a fourth thing: `reset <tree> -- <paths>` does not
-- move HEAD; it copies those paths from the tree into the index (which is how
-- `reset <path>` unstages), so git refuses a mode with paths.
--
-- Every mode that moves HEAD writes the old value to `ORIG_HEAD` first: the
-- only undo this command has.

local cli, index, pathspec = require "cli", require "index", require "pathspec"
local refs, repository, revision = require "refs", require "repository", require "revision"
local revwalk, util, worktree = require "revwalk", require "util", require "worktree"

local M = {}

local synopsis = "[--soft | --mixed | --hard] [-q] [<commit>]\n[<tree-ish>] [--] <pathspec>…"
local options = {
  cli.opt { "--soft", help = "move HEAD only" },
  cli.opt { "--mixed", help = "move HEAD and reset the index (the default)" },
  cli.opt { "--hard", help = "move HEAD and reset the index and the working tree" },
  cli.opt { "-q|--quiet", help = "report only errors" },
  cli.opt { "--merge|--keep|-N|-p|--patch|--refresh|--no-refresh", "refused", help = "docs/08" },
}

---Entry point: parse, tell a revision from a path, then either the path
---form (unstage) or the mode form (move HEAD, and the index and tree as the
---mode says).
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdReset(c, args)
  local o = cli.parse(options, args, "reset", synopsis)
  local mode, modeGiven = "mixed", false
  for k in o:occurrences() do
    if k == "soft" or k == "mixed" or k == "hard" then mode = k; modeGiven = true end
  end
  local quiet = o:has("quiet")
  -- Before `--` a word may be a revision or a path; after it, only a path.
  local rest, specs = o:splitArgs()
  local repo = cli.repo(c)
  -- A leading argument is the commit only if it names one; otherwise it, and
  -- everything after it, is a path.
  local rev = "HEAD"
  if #rest > 0 and (o.dashDash or revision.looksLikeRev(repo, rest[1])) then
    rev = table.remove(rest, 1)
  elseif #rest > 0 and not o.dashDash then
    -- A revision or an existing path; anything else is a mistake.
    revision.failAmbiguous(repo, rest[1])
  end
  for _, s in ipairs(specs) do rest[#rest + 1] = s end
  specs = rest

  local idx = index.readIndex(repository.indexPath(repo))

  -- What `refreshIndex` could not refresh: the work this reset has just left
  -- uncommitted, in git's porcelain form.
  local function report(paths)
    if quiet or #paths == 0 then return end
    util.echo("Unstaged changes after reset:")
    for _, p in ipairs(paths) do util.echo("M\t" .. p) end
  end

  if #specs > 0 then
    -- The pathspec form: the index only, and HEAD stays where it is.
    util.failIf(modeGiven, "Cannot do a " .. mode .. " reset with paths")
    local ps = pathspec.parsePathspec(specs, repo.prefix)
    local tree = worktree.flatten(repo, revision.resolveTree(repo, rev))
    -- Both directions: a path in the tree is copied in, and one in the index
    -- but not the tree is removed -- which unstages a newly added file.
    local gone = {}
    for _, e in ipairs(idx.entries) do
      if index.stage(e) == 0 and pathspec.matches(ps, e.path) and tree[e.path] == nil then
        gone[#gone + 1] = e.path
      end
    end
    for _, p in ipairs(gone) do index.removePath(idx, p) end
    for p, v in pairs(tree) do
      if pathspec.matches(ps, p) and
         (not index.find(idx, p) or not worktree.sameVersion(worktree.versionOf(idx, p), v)) then
        index.addEntry(idx, index.newEntry(p, v.mode, v.oid))
      end
    end
    report(worktree.refreshIndex(repo, idx))
    index.writeIndex(idx)
    return 0
  end

  local target = revision.resolveCommittish(repo, rev)
  local store = repository.refs(repo)
  local found, _, head = refs.resolveRef(store, refs.headRef)
  if found then
    -- The only undo this command has.  Written before anything else moves.
    refs.updateRef(store, "ORIG_HEAD", head, { noDeref = true })
  end

  if mode ~= "soft" then
    local newTree = worktree.flatten(repo, (repository.peelTo(repo, target, "tree")))
    if mode == "hard" then worktree.resetWorkTree(repo, idx, newTree) end
    worktree.resetIndexTo(repo, idx, newTree)
    local stale = worktree.refreshIndex(repo, idx)
    index.writeIndex(idx)
    if mode == "mixed" then report(stale) end
  end

  refs.updateRef(store, refs.headRef, target, { msg = "reset: moving to " .. rev })

  if mode == "hard" and not quiet then util.echo(revwalk.headLine(repo, target)) end
  return 0
end

return M
