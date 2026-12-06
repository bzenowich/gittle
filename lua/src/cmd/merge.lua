-- `merge` -- join another history into this one.
--
-- In scope (docs/07, docs/05 `merge-options`): `<commit>`, `-m`, `--no-ff`,
-- `--ff-only`, `--no-commit`, `-e`/`--edit`/`--no-edit`, `-q`, and the three
-- state verbs `--abort`, `--quit`, `--continue`.  `--ff`, `--commit`, `-v`
-- only restated a default and are refused (docs/minimize-2.md B4), as is
-- `-s`: git spells `--strategy` `-s`, and gittle has one strategy.
--
-- | | |
-- |---|---|
-- | theirs is already an ancestor of ours | `Already up to date.` |
-- | ours is an ancestor of theirs | **fast-forward**: move the branch, no commit |
-- | neither | a three-way merge, and a commit with two parents |
--
-- Cut: `--strategy`/`-X` (R4), `--squash`, `--log`, `--autostash`,
-- `--allow-unrelated-histories`, `-F`, and the octopus case.  No hook fires
-- (plan.md decision 1).  src/cmd/merge.nim has the long version.

local cli, commitobj, diffcore = require "cli", require "commitobj", require "diffcore"
local ident, index, mergetree = require "ident", require "index", require "mergetree"
local oid, pathspec, refs = require "oid", require "pathspec", require "refs"
local repository, revision, revwalk = require "repository", require "revision", require "revwalk"
local sequencer, str, util = require "sequencer", require "str", require "util"
local worktree = require "worktree"

local fail, failIf = util.fail, util.failIf

local M = {}

local editTemplate = [[
# Please enter a commit message to explain why this merge is necessary,
# especially if it merges an updated upstream into a topic branch.
#
# Lines starting with '#' will be ignored, and an empty message aborts
# the commit.
]]

local mergeState = { "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "AUTO_MERGE" }

---`fmt-merge-msg`'s title line.  The kind of ref decides the wording, and
---`into <branch>` is appended unless the branch is `main` or `master`
---(git's default `merge.suppressDest`, `fmt-merge-msg.c`).  An annotated
---tag's own message is quoted underneath (`fmt_tag_signature`).
---@param repo Repository
---@param target string
---@param o Oid
---@return string
local function defaultMessage(repo, target, o)
  -- `@{-<n>}` (`merge -`) is named here by what it stands for; the conflict
  -- labels and the reflog keep it as typed (`builtin/merge.c:merge_name`).
  local prior = revision.priorCheckout(repo, target)
  if prior ~= "" then target = prior end
  local found, full = refs.dwimRef(repository.refs(repo), target)
  local what = "commit '" .. target .. "'"
  if found then
    for _, k in ipairs({ { "refs/heads/", "branch '" }, { "refs/tags/", "tag '" },
                         { "refs/remotes/", "remote-tracking branch '" } }) do
      if str.startsWith(full, k[1]) then
        what = k[2] .. full:sub(#k[1] + 1) .. "'"
        break
      end
    end
  end
  local result = "Merge " .. what
  local heads = refs.refsPrefix .. "heads/"
  local head = repository.headRefName(repo)
  if str.startsWith(head, heads) then
    local branch = head:sub(#heads + 1)
    if branch ~= "main" and branch ~= "master" then result = result .. " into " .. branch end
  end
  result = result .. "\n"

  local kind, data = repository.readObject(repo, o)
  if kind == "tag" then
    local sep = data:find("\n\n", 1, true)
    if sep then
      local body = commitobj.stripSignature(data:sub(sep + 2))
      if #body > 0 and body:sub(-1) ~= "\n" then body = body .. "\n" end
      result = result .. "\n" .. body
    end
  end
  return result
end

---Write the merge commit and move HEAD; shared by a clean merge and by
---`--continue`.  The reflog line is the prefix plus `reflogTail`, or plus
---the message's subject when no tail is given.
---@param repo Repository
---@param idx Index
---@param parents Oid[]
---@return Oid
local function commitMerge(repo, idx, parents, msg0, useEditor, reflogPrefix, reflogTail)
  local msg = sequencer.finalMessage(repo, msg0, useEditor, editTemplate)
  local o = sequencer.commitOnHead(repo, idx, parents, ident.getIdent(repo.cfg, "AUTHOR"),
    msg, reflogPrefix .. ((reflogTail or "") ~= "" and reflogTail or commitobj.subject(msg)))
  sequencer.removeState(repo, unpack(mergeState))
  return o
end

---The diffstat between two trees, as `merge` prints it.
---@param repo Repository
local function printStat(repo, oldTree, newTree)
  io.stdout:write(diffcore.mergeSummary(repo,
    diffcore.pairsTreeTree(repo, oldTree, newTree, pathspec.parsePathspec({}))))
  io.stdout:flush()
end

local function treeOf(repo, o) return (repository.peelTo(repo, o, "tree")) end

local synopsis = "[-m <msg>] [--no-ff|--ff-only] [--no-commit] [-e|--no-edit] [-q] <commit>\n--abort | --quit | --continue"
local options = {
  cli.opt { "-m|--message", "value", arg = "<msg>", help = "the merge commit's message" },
  cli.opt { "--no-ff", help = "always make a merge commit" },
  cli.opt { "--ff-only", help = "refuse anything but a fast-forward" },
  cli.opt { "--no-commit", help = "stop before committing" },
  cli.opt { "-e|--edit", help = "open the editor on the message" },
  cli.opt { "--no-edit", help = "never open the editor" },
  cli.opt { "-q|--quiet", help = "print no summary" },
  cli.opt { "--abort", help = "undo an unfinished merge" },
  cli.opt { "--quit", help = "forget an unfinished merge, keeping the tree as it is" },
  cli.opt { "--continue", help = "conclude a merge whose conflicts are resolved" },
  cli.opt { "--ff|--commit|-v|--verbose", "refused",
            help = "each only restates a default: fast-forward when possible, commit, print the summary" },
  cli.opt { "-s|--signoff|--no-signoff", "refused",
            help = "sign off in 'gittle commit -s'; git spells --strategy -s, and gittle has one strategy" },
  cli.opt { "-F|--file|--into-name|--overwrite-ignore|--no-overwrite-ignore|--cleanup|" ..
            "--strategy|-X|--strategy-option|--squash|--no-squash|--log|--no-log|--stat|-n|" ..
            "--no-stat|--compact-summary|--summary|--no-summary|--verify|--no-verify|" ..
            "--verify-signatures|--no-verify-signatures|--autostash|--no-autostash|" ..
            "--allow-unrelated-histories|--progress|--no-progress|--rerere-autoupdate",
            "refused", help = "docs/07" },
}

---Entry point: abort/quit/continue a stopped merge, or merge the target --
---fast-forward when allowed, else the three-way merge and a commit unless
---`--no-commit` or a conflict stops it.
---@param c Ctx
---@param argv string[]
---@return integer
function M.cmdMerge(c, argv)
  local o = cli.parse(options, argv, "merge", synopsis)
  local ff = o:has("no-ff") and "never" or o:has("ff-only") and "only" or "auto"
  local noCommit, quiet = o:has("no-commit"), o:has("quiet")
  local messages = o:vals("message")
  local forceEdit, noEdit = o:has("edit"), o:has("no-edit")
  local abort, quit0, cont = o:has("abort"), o:has("quit"), o:has("continue")
  local targets = o.args
  local repo = cli.repo(c)
  failIf(repo.workTree == "", "merge is not possible in a bare repository")
  local idx = index.readIndex(repository.indexPath(repo))
  local store = repository.refs(repo)
  local headFound, _, headOid = refs.resolveRef(store, refs.headRef)

  -- ---- the three state verbs, each of which ignores <commit> entirely
  if abort or quit0 or cont then
    failIf(sequencer.currentOp(repo) ~= "merge",
      cont and "There is no merge in progress (MERGE_HEAD missing)."
      or "There is no merge to " .. (abort and "abort" or "quit") .. " (MERGE_HEAD missing).")
    if quit0 then
      sequencer.removeState(repo, unpack(mergeState))
      return 0
    end
    if abort then
      sequencer.restoreTo(repo, idx, headOid)
      -- git aborts with a real `reset --hard HEAD`, which logs even though
      -- HEAD did not move.
      refs.updateRef(store, refs.headRef, headOid, { msg = "reset: moving to HEAD" })
      sequencer.removeState(repo, unpack(mergeState))
      return 0
    end
    for _, e in ipairs(idx.entries) do
      if index.stage(e) ~= 0 then sequencer.dieResolveConflict(repo, "commit", idx) end
    end
    local parents = { headOid }
    util.extend(parents, sequencer.mergeHeads(repo))
    local made = commitMerge(repo, idx, parents, sequencer.readState(repo, "MERGE_MSG"),
                             not noEdit, "commit (merge): ")
    if not quiet then sequencer.summarizeCommit(repo, made) end
    return 0
  end

  sequencer.refuseIfInProgress(repo, idx, "merge")
  failIf(#targets == 0, "no commit specified\n" .. o.use)
  failIf(#targets > 1, "merge one commit at a time: the octopus strategy is cut (docs/05)")
  failIf(not headFound, "merge into an unborn branch is out of scope for " ..
         "gittle v1; use 'gittle checkout' or 'gittle reset'")
  -- `merge -` is `@{-1}`, the branch you were on before (`builtin/merge.c`).
  local target = targets[1] == "-" and "@{-1}" or targets[1]
  local ours = headOid
  if not revision.looksLikeRev(repo, target) then
    -- git's `help_unknown_ref`: no `error:`, status 1.
    io.stderr:write("merge: " .. target .. " - not something we can merge\n")
    return 1
  end
  local named = revision.resolveRevish(repo, target)
  local theirs = revision.resolveCommittish(repo, target)

  -- ORIG_HEAD before anything is decided, "Already up to date" included.
  sequencer.writeState(repo, "ORIG_HEAD", oid.hex(ours) .. "\n")

  -- ---- already up to date, and fast-forward
  if revwalk.isAncestor(repo, theirs, ours) then
    if not quiet then util.echo("Already up to date.") end
    return 0
  end
  if revwalk.isAncestor(repo, ours, theirs) and ff ~= "never" then
    local oldTree, newTree = treeOf(repo, ours), treeOf(repo, theirs)
    local newMap = worktree.flatten(repo, newTree)
    -- "Updating" comes first, refused or not, and a refusal is a plain 1: a
    -- fast-forward is a checkout (`builtin/merge.c`, `checkout_fast_forward`).
    -- Not flushed, as git does not: into a pipe, the refusal lands first.
    if not quiet then
      local ab = repository.autoAbbrev(repo)
      io.stdout:write("Updating " .. repository.uniqueAbbrev(repo, ours, ab) .. ".." ..
                      repository.uniqueAbbrev(repo, theirs, ab) .. "\n")
    end
    local plan = worktree.planTwoWay(repo, idx, worktree.flatten(repo, oldTree), newMap, false)
    if worktree.refused(plan, "merge") then return 1 end
    if not quiet then util.echo("Fast-forward") end
    worktree.applyPlan(repo, idx, plan, newMap)
    index.writeIndex(idx)
    refs.updateRef(store, refs.headRef, theirs, { oldOid = ours, checkOld = true,
      msg = (c.reflogAction ~= "" and c.reflogAction or "merge " .. target) .. ": Fast-forward" })
    if not quiet then printStat(repo, oldTree, newTree) end
    return 0
  end
  if ff == "only" then
    if require("config").getBool(repo.cfg, "advice.diverging", true) then
      io.stderr:write("hint: Diverging branches cannot be fast-forwarded: " ..
        "use 'gittle merge --no-ff' " ..
        "(advice.diverging false turns this off)\n")
    end
    fail("Not possible to fast-forward, aborting.")
  end

  -- ---- the real thing
  local oursTree = treeOf(repo, ours)
  -- A three-way merge starts from an index that matches HEAD; git's paths
  -- are on one line and the status is the strategy's 2
  -- (`merge-ort-wrappers.c:unclean`).  A fast-forward has no such rule.
  local staged = worktree.stagedChanges(idx, worktree.flatten(repo, oursTree))
  if #staged > 0 then
    io.stderr:write("error: Your local changes to the following files would be " ..
                    "overwritten by merge:\n  " .. table.concat(staged, " ") ..
                    "\nMerge with strategy ort failed.\n")
    return 2
  end
  local res = sequencer.mergeIntoWorkTree(repo, idx,
    worktree.flatten(repo, mergetree.virtualBase(repo, ours, theirs)),
    worktree.flatten(repo, oursTree),
    worktree.flatten(repo, treeOf(repo, theirs)),
    { labelOurs = "HEAD", labelTheirs = target })
  if res.refused then
    -- 2, not 1: the strategy could not run, as opposed to ran and conflicted.
    io.stderr:write("Merge with strategy ort failed.\n")
    return 2
  end
  sequencer.reportMerge(res)
  index.writeIndex(idx)

  local msg = commitobj.joinMessages(messages)
  if msg == "" then msg = defaultMessage(repo, target, named) end
  sequencer.writeState(repo, "ORIG_HEAD", oid.hex(ours) .. "\n")
  sequencer.writeState(repo, "MERGE_HEAD", oid.hex(theirs) .. "\n")
  sequencer.writeState(repo, "MERGE_MSG", msg .. sequencer.conflictComments(res))
  sequencer.writeState(repo, "MERGE_MODE", ff == "never" and "no-ff\n" or "")

  if res.conflicts > 0 then
    util.echo("Automatic merge failed; fix conflicts and then commit the result.")
    return 1
  end
  -- `--no-commit`: the state files stay so `commit` records two parents.
  if noCommit then return 0 end

  -- An editor only on request (`-e`), never for `-m`.  The reflog says what
  -- the merge did, not what its message said.
  local made = "Merge made by the 'ort' strategy."
  local newOid = commitMerge(repo, idx, { ours, theirs }, msg, forceEdit and not noEdit,
    (c.reflogAction ~= "" and c.reflogAction or "merge " .. target) .. ": ", made)
  if not quiet then
    util.echo(made)
    printStat(repo, oursTree, treeOf(repo, newOid))
  end
  return 0
end

return M
