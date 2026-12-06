-- `checkout`, `switch` and `restore` -- three commands, two operations.
--
-- `checkout` predates git 2.23's split and does both: given a branch it
-- **switches**, given paths it **restores**.  All three share this code; the
-- difference is which half a command's arguments may reach.
--
-- | | switches HEAD | writes the index | writes the working tree |
-- |---|---|---|---|
-- | `checkout <branch>` | yes | to the new tree | to the new tree |
-- | `checkout <tree> -- <paths>` | no | those paths | those paths |
-- | `checkout -- <paths>` | no | no | from the index |
-- | `switch <branch>` | yes | to the new tree | to the new tree |
-- | `restore <paths>` | no | no | from the index |
-- | `restore --staged <paths>` | no | from HEAD | no |
-- | `restore -s <tree> <paths>` | no | with `--staged` | yes |
--
-- Switching is worktree.lua's two-way update, which refuses rather than
-- overwrites; restoring checks nothing, because the user named the paths.
-- Leaving a branch for a bare commit prints git's detached-HEAD paragraph
-- verbatim: it is the only warning before work becomes unreachable.

local cli, diffcore, index = require "cli", require "diffcore", require "index"
local objects, pathspec, refname = require "objects", require "pathspec", require "refname"
local worktrees, refs, repository = require "worktrees", require "refs", require "repository"
local revision, revwalk, status = require "revision", require "revwalk", require "status"
local util, worktree, str = require "util", require "worktree", require "str"

local M = {}

-- `advice.c:advise_detached_head`, verbatim.
local detachedAdvice = [[

You are in 'detached HEAD' state. You can look around, make experimental
changes and commit them, and you can discard any commits you make in this
state without impacting any branches by switching back to a branch.

If you want to create a new branch to retain commits you create, you may
do so (now or later) by using -c with the switch command. Example:

  gittle switch -c <new-branch-name>

Or undo this operation with:

  gittle switch -

Turn off this advice by setting config variable advice.detachedHead to false
]]

local heads = refs.refsPrefix .. "heads/"

---Move HEAD, and bring the index and the working tree with it.
---@return integer
local function doSwitch(c, target, newBranch, forceBranch, detach, force, quiet)
  local repo = cli.repo(c)
  local store = repository.refs(repo)
  local o = revision.resolveCommittish(repo, target)
  local dFound, dFull = refs.dwimRef(store, target)

  -- Where HEAD will point afterwards: a branch when one was named or
  -- created, the commit itself otherwise.
  local destRef = ""
  if #newBranch > 0 then
    util.failIf(not refname.isValidShortName(heads, newBranch),
                "'" .. newBranch .. "' is not a valid branch name")
    util.failIf(refs.found(refs.readRef(store, heads .. newBranch)) and not forceBranch,
                "a branch named '" .. newBranch .. "' already exists")
    destRef = heads .. newBranch
  elseif not detach and dFound and str.startsWith(dFull, heads) then
    destRef = dFull
  end
  -- A branch in use in another worktree cannot be checked out here; the one
  -- already checked out here is exempt, and so is `-b`, whose branch is new.
  if #destRef > 0 and destRef ~= repository.headRefName(repo) and
     (#newBranch == 0 or forceBranch) then
    local where = worktrees.checkedOutAt(repo, destRef)
    util.failIf(#where > 0, "'" .. destRef:sub(#heads + 1) ..
                "' is already used by worktree at '" .. where .. "'")
  end

  local headFound, _, headOid = refs.resolveRef(store, refs.headRef)
  local idx = index.readIndex(repository.indexPath(repo))
  local oldTree = headFound and
    worktree.flatten(repo, (repository.peelTo(repo, headOid, "tree"))) or {}
  local newTreeOid = repository.peelTo(repo, o, "tree")
  local newTree = worktree.flatten(repo, newTreeOid)
  local plan = worktree.planTwoWay(repo, idx, oldTree, newTree, force)
  -- "checkout" for `switch` too: git hardcodes the word in both entry points.
  if worktree.refused(plan, "checkout") then return 1 end
  worktree.applyPlan(repo, idx, plan, newTree)
  index.writeIndex(idx)

  -- A local change that survived the switch, announced as a name-status
  -- diff of the new commit against the working tree
  -- (`builtin/checkout.c:show_local_changes`).  Deliberately not flushed,
  -- as in the Nim: the stderr "Switched to" line comes first.
  if not force and not quiet then
    local dopts = diffcore.defaultDiffOpts()
    dopts.formats = { nameStatus = true }
    io.stdout:write((diffcore.renderDiff(repo, diffcore.pairsTreeWork(repo, newTreeOid, idx,
                       pathspec.parsePathspec({}, "")), dopts)))
  end

  -- The reflog names both ends, which `@{-1}` reads back -- so it is written
  -- even when the branch does not move; a detached HEAD is the full object ID
  -- (`builtin/checkout.c:update_refs_for_switch`).
  local headName = repository.headRefName(repo)
  local fromName = str.startsWith(headName, heads) and headName:sub(#heads + 1)
                   or require("oid").hex(headOid)
  -- Detaching records the argument as typed: that is what `HEAD@{1}` and the
  -- "detached at" description read back.
  local toName = #destRef > 0 and destRef:sub(#heads + 1) or target
  local msg = "checkout: moving from " .. fromName .. " to " .. toName

  local branchExisted = false
  if #newBranch > 0 then
    branchExisted = refs.found(refs.readRef(store, destRef))
    refs.updateRef(store, destRef, o,
      { msg = (branchExisted and "branch: Reset to " or "branch: Created from ") .. target })
    -- A branch created from a remote-tracking one tracks it: the whole rule.
    if dFound and str.startsWith(dFull, refs.refsPrefix .. "remotes/") then
      require("cmd.branch").setBranchUpstream(c, newBranch, dFull, quiet)
    end
  end

  if #destRef > 0 then
    local already = repository.headRefName(repo) == destRef
    refs.writeSymRef(store, refs.headRef, destRef, msg)
    if not quiet then
      local name = destRef:sub(#heads + 1)
      io.stderr:write((#newBranch > 0 and branchExisted and "Switched to and reset branch '"
                       or #newBranch > 0 and "Switched to a new branch '"
                       or already and "Already on '"
                       or "Switched to branch '") .. name .. "'\n")
      -- The same tracking line `status` prints.
      io.stderr:write(status.trackingLine(status.trackingOf(repo, destRef)))
    end
  else
    local wasAttached = repository.headRefName(repo) ~= refs.headRef
    if not quiet and wasAttached and not detach then
      -- Only the unasked-for detachment gets the lecture.
      io.stderr:write("Note: switching to '" .. target .. "'.\n" .. detachedAdvice .. "\n")
    end
    refs.updateRef(store, refs.headRef, o, { msg = msg, noDeref = true })
    if not quiet then io.stderr:write(revwalk.headLine(repo, o) .. "\n") end
  end
  return 0
end

---Replace paths, and touch nothing else.  `stage` is `--ours` (2) or
---`--theirs` (3): a conflicted path takes that stage.  A path with no such
---stage is an error under `checkout` (overlay mode) and a deletion under
---`restore` (`builtin/checkout.c:checkout_stage`).
---@return integer
local function doRestore(c, source, sourceGiven, specs, toWorktree, toIndex, stage, overlay, report)
  local repo = cli.repo(c)
  local idx = index.readIndex(repository.indexPath(repo))
  local ps = pathspec.parsePathspec(specs, repo.prefix)
  util.failIf(pathspec.isEmpty(ps), "you must specify path(s) to restore")

  local src = {}
  local sourceTree
  if sourceGiven then
    sourceTree = revision.resolveTree(repo, source)
    src = worktree.flatten(repo, sourceTree)
  else
    -- No source: the index is the source ("throw away my edit").
    for _, e in ipairs(idx.entries) do
      if index.stage(e) == 0 then
        src[e.path] = { mode = objects.canonMode(e.mode), oid = e.oid }
      end
    end
  end

  -- Every conflicted path the pathspec reaches is decided before anything is
  -- written (`builtin/checkout.c:checkout_paths`).  A source tree makes it
  -- moot: its version replaces every stage.
  local drop = {}
  local failed = false
  if not sourceGiven then
    local last = ""
    for _, e in ipairs(idx.entries) do
      if index.stage(e) ~= 0 and e.path ~= last then
        last = e.path
        if pathspec.matches(ps, e.path) then
          if stage == 0 then
            io.stderr:write("error: path '", e.path, "' is unmerged\n")
            failed = true
          else
            local k = index.find(idx, e.path, stage)
            if k then
              src[e.path] = { mode = objects.canonMode(idx.entries[k].mode),
                              oid = idx.entries[k].oid }
            elseif overlay then
              io.stderr:write("error: path '", e.path, "' does not have ",
                              stage == 2 and "our" or "their", " version\n")
              failed = true
            else
              drop[#drop + 1] = e.path
            end
          end
        end
      end
    end
  end
  if failed then return 1 end

  local matched, n = worktree.checkoutPaths(repo, idx, src, ps, toWorktree, toIndex,
                                            not sourceGiven)
  -- No-overlay: the file goes, the stages stay (the conflict is unresolved).
  for _, p in ipairs(drop) do
    worktree.removeWorkingPath(repo, p, worktree.isGitlink(idx, p))
    matched, n = matched + 1, n + 1
  end
  if matched == 0 then
    io.stderr:write("error: pathspec '", specs[1], "' did not match any file(s) known to gittle\n")
    return 1
  end
  if report then
    -- `checkout <paths>` counts; `checkout -- <paths>` and `restore` do not
    -- (`count_checkout_paths = !quiet && !has_dash_dash`).
    io.stderr:write("Updated ", tostring(n), " path", n == 1 and "" or "s", " from ",
      sourceGiven and repository.uniqueAbbrev(repo, sourceTree)
      or "the index", "\n")
  end
  index.writeIndex(idx)
  return 0
end

local synopses = {
  checkout = "[<options>] <branch>\n[<options>] [<commit>] [--] <pathspec>…\n-b|-B <new-branch> [<start-point>]",
  switch = "[<options>] <branch>\n-c|-C <new-branch> [<start-point>]\n-d <commit>",
  restore = "[-s <tree-ish>] [-S] [--ours | --theirs] [--] <pathspec>…",
}
-- One body, three tables: each command takes only the options git gives it.
-- `checkout -b` and `switch -c` share a key.
local quietRow = cli.opt { "-q|--quiet", help = "say nothing" }
local detachRow = cli.opt { "-d|--detach", help = "detach HEAD at the commit" }
local oursRow = cli.opt { "--ours", help = "take our side of a conflict" }
local theirsRow = cli.opt { "--theirs", help = "take their side of a conflict" }
local trackRow = cli.opt { "-t|--track|--no-track", "refused",
  help = "a branch created from a remote-tracking one tracks it; there is no other rule" }
local options = {
  checkout = {
    cli.opt { "-f|--force", help = "throw away local changes in the way" },
    quietRow, detachRow,
    cli.opt { "-b", "value", key = "create", arg = "<branch>", help = "create a branch first" },
    cli.opt { "-B", "value", key = "force-create", arg = "<branch>", help = "create or reset a branch first" },
    oursRow, theirsRow, trackRow,
    cli.opt { "-m|--merge|-p|--patch|--orphan|--overlay|--no-overlay|--conflict|--guess|--no-guess",
              "refused", help = "docs/06" },
  },
  switch = {
    cli.opt { "-f|--force|--discard-changes", help = "throw away local changes in the way" },
    quietRow, detachRow,
    cli.opt { "-c|--create", "value", arg = "<branch>", help = "create a branch first" },
    cli.opt { "-C|--force-create", "value", arg = "<branch>", help = "create or reset a branch first" },
    trackRow,
    cli.opt { "-m|--merge|--orphan|--conflict|--guess|--no-guess", "refused", help = "docs/06" },
  },
  restore = {
    cli.opt { "-s|--source", "value", arg = "<tree-ish>", help = "restore from this tree" },
    cli.opt { "-S|--staged", help = "restore the index" },
    quietRow, oursRow, theirsRow,
    cli.opt { "-W|--worktree", "refused",
              help = "restore writes the working tree unless --staged says otherwise" },
    cli.opt { "-m|--merge|-p|--patch|--overlay|--no-overlay|--conflict", "refused", help = "docs/06" },
  },
}

---The one body behind all three: parse against the mode's synopsis, decide
---whether the positionals are a branch or paths, and hand off.
---@param mode "checkout"|"switch"|"restore"
---@return integer
local function run(c, args, mode)
  local o = cli.parse(options[mode], args, mode, synopses[mode])
  -- The `--ours`/`--theirs` written last is the one git acts on.
  local stage = 0
  for k in o:occurrences() do
    if k == "ours" then stage = 2 elseif k == "theirs" then stage = 3 end
  end
  local force, quiet, detach, staged = o:has("force"), o:has("quiet"), o:has("detach"), o:has("staged")
  local forceBranch = o:has("force-create")
  local newBranch = forceBranch and o:val("force-create") or o:val("create")
  local sourceGiven = o:has("source")
  local source = o:val("source")
  local seenDashDash = o.dashDash
  -- Before `--` a word may be a revision or a path; after it, only a path.
  local rest, specs = o:splitArgs()
  local repo = cli.repo(c)
  local function restThenSpecs()
    local all = {}
    for _, a in ipairs(rest) do all[#all + 1] = a end
    for _, a in ipairs(specs) do all[#all + 1] = a end
    return all
  end

  if mode == "restore" then
    -- `--staged` alone is the index only, from HEAD (the index cannot be its
    -- own source); `restore` is the no-overlay one.
    util.failIf(stage ~= 0 and staged, "'--ours' or '--theirs' cannot be used with --staged")
    if staged and not sourceGiven then source, sourceGiven = "HEAD", true end
    return doRestore(c, source, sourceGiven, restThenSpecs(), not staged, staged, stage,
                     false, false)
  end

  -- `checkout -` and `switch -` are `@{-1}`, replaced by the name it stands
  -- for before anything else looks at it; with no such checkout in the
  -- reflog, `checkout -` stays a pathspec, as git leaves it.
  if mode ~= "restore" and #rest > 0 then
    local x = rest[1] == "-" and "@{-1}" or rest[1]
    local prior = revision.priorCheckout(repo, x)
    if prior ~= "" then rest[1] = prior
    elseif mode == "switch" then rest[1] = x end
  end

  -- `checkout` restores as soon as any path is named; `<tree-ish> <paths>`
  -- needs no `--` when the first argument resolves.
  if mode == "checkout" and #newBranch == 0 and (#specs > 0 or #rest > 1 or
      (#rest > 0 and not revision.looksLikeRev(repo, rest[1]))) then
    local tree, given = "", false
    if #rest > 0 and (seenDashDash or revision.looksLikeRev(repo, rest[1])) then
      tree, given = table.remove(rest, 1), true
    end
    return doRestore(c, tree, given, restThenSpecs(), true, given, stage, true,
                     not quiet and not seenDashDash)
  end

  util.failIf(#rest > 1, o.use)
  local target
  if #rest > 0 then target = rest[1]
  elseif #newBranch > 0 or detach then target = "HEAD"
  else
    util.failIf(mode == "checkout", o.use)
    util.fail("you must specify a branch to switch to")
  end
  util.failIf(mode == "switch" and #newBranch == 0 and not revision.looksLikeRev(repo, target),
              "invalid reference: " .. target)
  if mode == "switch" and not detach and #newBranch == 0 then
    -- `switch` refuses to detach by accident, and names what it got
    -- (`builtin/checkout.c:die_expecting_a_branch`).
    local found, full = refs.dwimRef(repository.refs(repo), target)
    if not str.startsWith(full, heads) then
      local what = "commit '" .. target .. "'"
      for _, pl in ipairs({ { "refs/tags/", "tag" }, { "refs/remotes/", "remote branch" } }) do
        if found and str.startsWith(full, pl[1]) then
          what = pl[2] .. " '" .. full:sub(#pl[1] + 1) .. "'"
        end
      end
      if found and str.startsWith(what, "commit") then what = "'" .. full .. "'" end
      util.fail("a branch is expected, got " .. what .. "\nhint: If you want to " ..
                "detach HEAD at the commit, try again with the --detach option.")
    end
  end
  return doSwitch(c, target, newBranch, forceBranch, detach, force, quiet)
end

---Entry point for `checkout`.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdCheckout(c, args) return run(c, args, "checkout") end
---Entry point for `switch`.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdSwitch(c, args) return run(c, args, "switch") end
---Entry point for `restore`.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdRestore(c, args) return run(c, args, "restore") end

return M
