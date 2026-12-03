-- The in-progress operation, on disk.
--
-- A conflicted merge is not a state in a running program -- the program has
-- exited.  It is a set of files in `$GIT_DIR`, written so the *next* command
-- can pick up: `status` reads them, `commit` learns the second parent from
-- them, and `--continue`/`--abort` are "read them and finish/undo".
--
-- | file | written by | says |
-- |---|---|---|
-- | `MERGE_HEAD` | `merge` | the other parent(s), one ID per line |
-- | `MERGE_MSG` | all | the prepared message, conflicts as comments |
-- | `MERGE_MODE` | `merge` | empty, or `no-ff` |
-- | `ORIG_HEAD` | all | HEAD before, for `--abort` |
-- | `CHERRY_PICK_HEAD` / `REVERT_HEAD` | `cherry-pick` / `revert` | the commit |
-- | `sequencer/todo`, `sequencer/head` | `cherry-pick`, `revert` | what is left, where HEAD was |
-- | `rebase-merge/…` | `rebase` | the same, plus the branch being moved |
--
-- The names and contents are git's, so either tool can conclude what the
-- other started.  `AUTO_MERGE` and `sequencer/opts` are not written (nothing
-- gittle has would read them; see src/sequencer.nim).
--
-- Lua-specific: `Operation` is a string -- "none", "merge", "cherryPick",
-- "revert", "rebase" (DESIGN.md §2.5).

local util, str, sys, pathm = require "util", require "str", require "sys", require "path"
local oidm, commitobj, config = require "oid", require "commitobj", require "config"

local function repository() return require "repository" end
local function refs() return require "refs" end
local function worktree() return require "worktree" end
local function stage(e) return require("index").stage(e) end

local M = {}

---@alias Operation "none"|"merge"|"cherryPick"|"revert"|"rebase"

M.rebaseDir = "rebase-merge"
M.sequencerDir = "sequencer"

---A state file's path under `.git`.
---@param repo Repository
---@param name string
---@return string
function M.statePath(repo, name) return pathm.join(repo.gitDir, name) end

---A state file's contents, or "" when there is none (absence is normal).
---@param repo Repository
---@param name string
---@return string
function M.readState(repo, name) return util.readIfExists(M.statePath(repo, name)) end

---Write a state file, creating its directory.
---@param repo Repository
---@param name string
---@param data string
function M.writeState(repo, name, data)
  local p = M.statePath(repo, name)
  sys.mkdirAll(pathm.parentDir(p))
  sys.writeFile(p, data)
end

---Remove state files or directories; missing ones are fine.
---@param repo Repository
---@param ... string
function M.removeState(repo, ...)
  for i = 1, select("#", ...) do
    local p = M.statePath(repo, (select(i, ...)))
    if sys.dirExists(p) then sys.removeAll(p) else sys.unlink(p) end
  end
end

---A state file holding one object ID, or `oid.null`.
---@param repo Repository
---@param name string
---@return Oid
function M.stateOid(repo, name)
  local s = str.strip(M.readState(repo, name))
  if #s == oidm.hexLen then return oidm.parse(s) end
  return oidm.null
end

---`MERGE_HEAD` is a list: an octopus git started has several.
---@param repo Repository
---@return Oid[]
function M.mergeHeads(repo)
  local out = {}
  for _, line in ipairs(str.splitLines(M.readState(repo, "MERGE_HEAD"))) do
    local s = str.strip(line)
    if #s == oidm.hexLen then out[#out + 1] = oidm.parse(s) end
  end
  return out
end

---Which operation is in progress, tested in git's order
---(`wt-status.c:wt_status_get_state`): the specific markers first.
---@param repo Repository
---@return Operation
function M.currentOp(repo)
  if sys.dirExists(M.statePath(repo, M.rebaseDir)) then return "rebase" end
  if sys.fileExists(M.statePath(repo, "CHERRY_PICK_HEAD")) then return "cherryPick" end
  if sys.fileExists(M.statePath(repo, "REVERT_HEAD")) then return "revert" end
  if sys.fileExists(M.statePath(repo, "MERGE_HEAD")) then return "merge" end
  return "none"
end

local opNames = { none = "", merge = "merge", cherryPick = "cherry-pick",
                  revert = "revert", rebase = "rebase" }

---The command an operation belongs to, for messages.
---@param op Operation
---@return string
function M.opName(op) return opNames[op] end

local gerunds = { commit = "Committing", merge = "Merging",
                  ["cherry-pick"] = "Cherry-picking", revert = "Reverting",
                  rebase = "Rebasing", pull = "Pulling" }

---`advice.c:die_resolve_conflict`.  With an index (from `commit`), each
---unmerged path is listed as `U\t<path>` on stdout first, left unflushed
---so the error reaches a shared stream first, as from git.
---@param repo Repository
---@param me string
---@param idx? Index
function M.dieResolveConflict(repo, me, idx)
  if idx then
    local last = ""
    for _, e in ipairs(idx.entries) do
      if stage(e) ~= 0 and e.path ~= last then
        last = e.path
        io.stdout:write("U\t" .. e.path .. "\n")
      end
    end
  end
  local what = gerunds[me] or me
  io.stderr:write("error: " .. what .. " is not possible because you have unmerged files.\n")
  if config.getBool(repo.cfg, "advice.resolveConflict", true) then
    io.stderr:write("hint: Fix them up in the work tree, then 'gittle add/rm " ..
                    "<file>' to mark them resolved, and commit.\n")
  end
  util.fail("Exiting because of an unresolved conflict.")
end

local markers = { none = "", merge = "MERGE_HEAD", cherryPick = "CHERRY_PICK_HEAD",
                  revert = "REVERT_HEAD", rebase = "rebase-merge" }

---One operation at a time; the message names the file that proves it.
---Outstanding conflicts are reported first, differently.
---@param repo Repository
---@param idx Index
---@param verb string
function M.refuseIfInProgress(repo, idx, verb)
  for _, e in ipairs(idx.entries) do
    if stage(e) ~= 0 then M.dieResolveConflict(repo, verb) end
  end
  local op = M.currentOp(repo)
  if op == "none" then return end
  local msg = "You have not concluded your " .. M.opName(op) .. " (" ..
              markers[op] .. " exists)."
  if config.getBool(repo.cfg, "advice.resolveConflict", true) then
    msg = msg .. "\nPlease, commit your changes before you " .. verb .. "."
  end
  util.fail(msg)
end

-- ---------------------------------------------------------------------------
-- The message
-- ---------------------------------------------------------------------------

---The `# Conflicts:` block git appends to `MERGE_MSG` when a merge stops;
---"" when every path merged cleanly.
---@param res MergeResult
---@return string
function M.conflictComments(res)
  local cc = commitobj.commentChar
  local out = {}
  for _, m in ipairs(res.paths) do
    if not m.clean then out[#out + 1] = cc .. "\t" .. m.path .. "\n" end
  end
  if #out == 0 then return "" end
  return "\n" .. cc .. " Conflicts:\n" .. table.concat(out)
end

-- ---------------------------------------------------------------------------
-- Running one merge into the working tree
-- ---------------------------------------------------------------------------

---Merge three flattened trees, refuse if it would destroy work -- the
---two-way check between *ours* and the result, before any write -- and apply
---it.  The refusal's words always say "merge" (merge-ort's checkout,
---`merge-ort.c:checkout`), whichever command asked; what follows them is the
---caller's (`merge` exits 2, a pick dies, `stash` lists `status`), so a
---refusal comes back as `res.refused` rather than ending the process here.
---@param repo Repository
---@param idx Index
---@param base table TreeMap
---@param ours table TreeMap
---@param theirs table TreeMap
---@param opts table MergeOpts {labelOurs, labelTheirs}
---@return MergeResult
function M.mergeIntoWorkTree(repo, idx, base, ours, theirs, opts)
  local mergetree = require "mergetree"
  local W = worktree()
  local res = mergetree.mergeTrees(repo, base, ours, theirs, opts)
  local plan = W.planTwoWay(repo, idx, ours, mergetree.resultTreeMap(res), false)
  if W.refused(plan, "merge") then
    res.refused = true
    return res
  end
  mergetree.applyMerge(repo, idx, res, ours)
  return res
end

---A pick, a revert or a rebase step starts only from an index that matches
---HEAD: the result is committed from the index (`sequencer.c:do_pick_commit`,
---`index_differs_from`; `error_dirty_index` for the words).  Returns whether
---it refused; the caller says which command failed.
---@param repo Repository
---@param idx Index
---@param verb string
---@return boolean
function M.refuseDirtyIndex(repo, idx, verb)
  local R, F, W = repository(), refs(), worktree()
  local found, _, head = F.resolveRef(R.refs(repo), F.headRef)
  local tree = found and W.flatten(repo, (R.peelTo(repo, head, "tree"))) or {}
  if #W.stagedChanges(idx, tree) == 0 then return false end
  io.stderr:write("error: your local changes would be overwritten by " .. verb .. ".\n")
  if config.getBool(repo.cfg, "advice.commitBeforeMerge", true) then
    io.stderr:write("hint: commit your changes or stash them to proceed.\n")
  end
  return true
end

---Replay one change on HEAD: merge `baseTree -> theirTree` into HEAD's tree.
---A pick, a revert and a rebase step are all this.  `ontoIndex` is
---`cherry-pick -n`, which merges into what the index holds rather than into
---HEAD, so staged changes and earlier picks of the same run are kept
---(`sequencer.c:do_pick_commit` writes the index as a tree for *ours*).
---@param repo Repository
---@param idx Index
---@param baseTree Oid
---@param theirTree Oid
---@param labelTheirs string
---@param ontoIndex? boolean
---@return MergeResult
function M.applyThreeWay(repo, idx, baseTree, theirTree, labelTheirs, ontoIndex)
  local R, F, W = repository(), refs(), worktree()
  local ours
  if ontoIndex then
    ours = require("trees").writeTree(repo, idx)
  else
    local _, _, head = F.resolveRef(R.refs(repo), F.headRef)
    ours = (R.peelTo(repo, head, "tree"))
  end
  return M.mergeIntoWorkTree(repo, idx, W.flatten(repo, baseTree),
    W.flatten(repo, ours), W.flatten(repo, theirTree),
    { labelOurs = "HEAD", labelTheirs = labelTheirs })
end

---The three ways forward after a conflict (`sequencer.c:print_advice`).
---@param repo Repository
---@param verb string
function M.conflictAdvice(repo, verb)
  if not config.getBool(repo.cfg, "advice.mergeConflict", true) then return end
  io.stderr:write("hint: fix the conflicts and \"gittle add\" them, then \"gittle " ..
                  verb .. " --continue\"; or --skip this commit, or --abort\n")
end

---Everything the merge decided, in path order
---(`merge-ort.c:merge_display_update_messages`).
---@param res MergeResult
function M.reportMerge(res)
  for _, m in ipairs(res.paths) do
    for _, msg in ipairs(m.messages) do util.echo(msg) end
  end
end

-- ---------------------------------------------------------------------------
-- Making the commit
-- ---------------------------------------------------------------------------

---The message a replayed commit will carry, always through `COMMIT_EDITMSG`
---(the interface the editor and the `commit-msg` hook share).  `tmpl` is
---the commented text only an editor is shown.
---@param repo Repository
---@param msg0 string
---@param useEditor boolean
---@param signoff boolean
---@param tmpl? string
---@return string
function M.finalMessage(repo, msg0, useEditor, signoff, tmpl)
  local msg = msg0
  if signoff then
    msg = commitobj.appendSignoff(commitobj.cleanupMessage(msg, false),
                                  require("ident").getIdent(repo.cfg, "COMMITTER"))
  end
  local msgFile = pathm.join(repo.gitDir, "COMMIT_EDITMSG")
  sys.writeFile(msgFile, msg .. (useEditor and (tmpl or "") or ""))
  if useEditor then require("hooks").launchEditor(repo.cfg, msgFile) end
  local result = commitobj.cleanupMessage(util.readWholeFile(msgFile), true)
  util.failIf(result == "", "Aborting commit due to empty commit message.")
  return result
end

---What HEAD resolves to, or nil on an unborn branch.
---@param repo Repository
---@return Oid?
function M.headOid(repo)
  local R = refs()
  local _, _, o = R.resolveRef(repository().refs(repo), R.headRef)
  return o
end

---Write the index as a tree, commit it, move HEAD (checked against
---`parents[1]`), write the index.  Every replay ends here.
---@param repo Repository
---@param idx Index
---@param parents Oid[]
---@param author Ident
---@param msg string
---@param reflog string
---@return Oid
function M.commitOnHead(repo, idx, parents, author, msg, reflog)
  local R, F = repository(), refs()
  local tree = require("trees").writeTree(repo, idx)
  local newOid = R.writeObject(repo, "commit",
    commitobj.buildCommit(tree, parents, author,
                          require("ident").getIdent(repo.cfg, "COMMITTER"), msg))
  F.updateRef(R.refs(repo), F.headRef, newOid, parents[1], true, reflog)
  require("index").writeIndex(idx)
  return newOid
end

-- ---------------------------------------------------------------------------
-- Reporting a commit
-- ---------------------------------------------------------------------------

---`[main abc1234] the subject`, an `Author:` line when it differs from the
---committer, an optional `Date:`, and the diffstat against the first parent
---(none for a merge) -- `sequencer.c:print_commit_summary`.
---@param repo Repository
---@param newOid Oid
---@param rootCommit? boolean
---@param showDate? boolean
function M.summarizeCommit(repo, newOid, rootCommit, showDate)
  local R, F = repository(), refs()
  local _, data = R.readObject(repo, newOid)
  local c = commitobj.parseCommit(data)
  local hr = F.readRef(R.refs(repo), F.headRef)
  local branch = "detached HEAD"
  if hr and hr.name ~= "" and (hr.symTarget or "") ~= "" then
    branch = require("refname").shortenRefname(hr.symTarget)
  end
  local line = { "[" .. branch .. (rootCommit and " (root-commit)" or "") .. " " ..
                 R.uniqueAbbrev(repo, newOid) .. "] " ..
                 commitobj.subject(c.message) }
  if c.author.name ~= c.committer.name or c.author.email ~= c.committer.email then
    line[#line + 1] = " Author: " .. c.author.name .. " <" .. c.author.email .. ">"
  end
  if showDate then
    line[#line + 1] = " Date: " .. require("pretty").formatDate(c.author.when0,
      c.author.tzOffset, { kind = "default", ["local"] = false }, c.author.when0)
  end
  util.echo(table.concat(line, "\n"))
  if #c.parents >= 2 then return end
  local parentTree = oidm.null
  if #c.parents == 1 then
    local _, pdata = R.readObject(repo, c.parents[1])
    parentTree = commitobj.parseCommit(pdata).tree
  end
  local diffcore = require "diffcore"
  io.stdout:write(diffcore.commitSummary(repo,
    diffcore.pairsTreeTree(repo, parentTree, c.tree,
                           require("pathspec").parsePathspec({}))))
  io.stdout:flush()
end

-- ---------------------------------------------------------------------------
-- Undoing
-- ---------------------------------------------------------------------------

---What every `--abort` does: `reset --hard` to `commit` without moving HEAD.
---@param repo Repository
---@param idx Index
---@param commit Oid
function M.restoreTo(repo, idx, commit)
  local W = worktree()
  local tree = W.flatten(repo, (repository().peelTo(repo, commit, "tree")))
  W.resetWorkTree(repo, idx, tree)
  W.resetIndexTo(repo, idx, tree)
  W.refreshIndex(repo, idx)
  require("index").writeIndex(idx)
end

return M
