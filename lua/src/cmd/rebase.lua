-- `rebase` -- replay a branch onto a different base.
--
-- In scope (docs/08): `<upstream>`, `<branch>`, `--onto`, `-q`/`-v`, and
-- `--continue`/`--skip`/`--abort`/`--quit`.
--
-- It is cherry-pick in a loop, with a branch label moved at the end:
--
-- | | |
-- |---|---|
-- | 1 | the commits to replay: `<upstream>..<branch>`, oldest first, merges dropped |
-- | 2 | detach HEAD at `<onto>` -- so a rebase that dies leaves the branch untouched |
-- | 3 | replay each commit, exactly as `cherry-pick` does |
-- | 4 | point `<branch>` at the result and re-attach HEAD to it |
--
-- The state is `$GIT_DIR/rebase-merge/` with git's file names (`head-name`,
-- `onto`, `orig-head`, `git-rebase-todo`, `done`, `msgnum`, `end`,
-- `interactive`, and `message`/`author-script`/`stopped-sha` for the pick
-- that stopped), so either tool can continue what the other started.
-- `interactive` is written for a plain rebase too: since git 2.26 the merge
-- backend runs every rebase through that machinery, and `status` keys off it
-- (`wt-status.c:show_rebase_information`).
--
-- Cut: `-i`, `--exec`, `--autosquash`, `--rebase-merges`, `--autostash`,
-- `--keep-base`, `--root`, `--fork-point`, `--apply`, strategies -- and
-- patch-id equivalence: a commit already upstream is dropped when it
-- replays to an unchanged tree, not when the todo list is made, so only the
-- `Rebasing (n/m)` count differs from git.

local cli, commitobj, diffcore = require "cli", require "commitobj", require "diffcore"
local ident, index, oid, path = require "ident", require "index", require "oid", require "path"
local pathspec, refs, repository = require "pathspec", require "refs", require "repository"
local revision, revwalk, sequencer = require "revision", require "revwalk", require "sequencer"
local str, sys, trees, util = require "str", require "sys", require "trees", require "util"
local worktree = require "worktree"

local failIf = util.failIf
local subject = commitobj.subject
local rebaseDir = sequencer.rebaseDir

local M = {}

local heads = refs.refsPrefix .. "heads/"

---`rebase-merge/`, read back.
---@class RebaseState
---@field headName string    `refs/heads/topic`, or `detached HEAD`
---@field onto Oid
---@field origHead Oid
---@field todo string[]      whole todo lines, current pick first
---@field done string[]
---@field quiet boolean

local function rd(name) return path.join(rebaseDir, name) end

local function treeOf(repo, o) return (repository.peelTo(repo, o, "tree")) end

---git's instruction format: the full ID, and the subject behind a `#`
---(`sequencer.c:sequencer_make_script`).
local function todoLine(o, msg) return "pick " .. oid.hex(o) .. " # " .. subject(msg) end

---The object ID field of a todo line.
local function todoOid(line)
  local f = str.splitWhitespace(line)
  return #f >= 2 and f[2] or ""
end

---Everything after the object ID -- `# t1` -- quoted in `Could not apply`.
local function todoRest(line)
  local f = str.splitWhitespace(line)
  if #f < 3 then return "" end
  return table.concat(f, " ", 3)
end

local function nonEmptyLines(text)
  local out = {}
  for _, line in ipairs(str.splitLines(text)) do
    if str.strip(line) ~= "" then out[#out + 1] = line end
  end
  return out
end

---@param repo Repository
---@return RebaseState
local function readRebaseState(repo)
  return {
    headName = str.strip(sequencer.readState(repo, rd("head-name"))),
    onto = sequencer.stateOid(repo, rd("onto")),
    origHead = sequencer.stateOid(repo, rd("orig-head")),
    quiet = sys.fileExists(sequencer.statePath(repo, rd("quiet"))),
    todo = nonEmptyLines(sequencer.readState(repo, rd("git-rebase-todo"))),
    done = nonEmptyLines(sequencer.readState(repo, rd("done"))),
  }
end

---`Rebasing (2/5)`, ending in a carriage return so the next overwrites it;
---`-v` makes it a newline.
---@param st RebaseState
local function writeProgress(repo, st, quiet, verbose)
  sequencer.writeState(repo, rd("msgnum"), #st.done .. "\n")
  if quiet then return end
  io.stderr:write("Rebasing (" .. #st.done .. "/" .. (#st.done + #st.todo) .. ")" ..
                  (verbose and "\n" or "\r"))
end

---Point the branch at what was replayed, and re-attach HEAD to it.
---@param st RebaseState
local function finish(repo, st, quiet)
  local store = repository.refs(repo)
  local head = sequencer.headOid(repo)
  if str.startsWith(st.headName, heads) then
    refs.updateRef(store, st.headName, head,
      { msg = "rebase (finish): " .. st.headName .. " onto " .. oid.hex(st.onto) })
    refs.writeSymRef(store, refs.headRef, st.headName,
      "rebase (finish): returning to " .. st.headName)
  end
  sequencer.removeState(repo, rebaseDir)
  if not quiet then
    io.stderr:write("Successfully rebased and updated " ..
                    (st.headName ~= "" and st.headName or "HEAD") .. ".\n")
  end
  return 0
end

---`git-rebase-todo` and `done`: whole lines, newline-terminated, and an
---empty file rather than a missing one when the list is empty.
---@param st RebaseState
local function writeTodo(repo, st)
  for _, f in ipairs({ { "git-rebase-todo", st.todo }, { "done", st.done } }) do
    local lines = f[2]
    sequencer.writeState(repo, rd(f[1]), table.concat(lines, "\n") .. (#lines > 0 and "\n" or ""))
  end
end

---Record everything `--continue` will need, and say so -- two lines, both
---git's: the pick machinery's `error:` and the rebase loop's `Could not apply`.
---@param st RebaseState
---@param author Ident
local function stopHere(repo, st, pick, line, msg, author)
  writeTodo(repo, st)
  sequencer.writeState(repo, rd("message"), msg)
  -- And `MERGE_MSG`, for a user who concludes with `commit`.
  sequencer.writeState(repo, "MERGE_MSG", msg)
  sequencer.writeState(repo, rd("stopped-sha"), oid.hex(pick) .. "\n")
  -- Shell assignments: git's `am` backend sourced this file.
  sequencer.writeState(repo, rd("author-script"),
    "GIT_AUTHOR_NAME='" .. author.name .. "'\n" ..
    "GIT_AUTHOR_EMAIL='" .. author.email .. "'\n" ..
    "GIT_AUTHOR_DATE='@" .. string.format("%d", author.when0) .. " " ..
    ident.formatTz(author.tzOffset) .. "'\n")
  sequencer.writeState(repo, "REBASE_HEAD", oid.hex(pick) .. "\n")
  io.stderr:write("error: could not apply " .. repository.uniqueAbbrev(repo, pick) .. "... " .. subject(msg) .. "\n")
  sequencer.conflictAdvice(repo, "rebase")
  io.stderr:write("Could not apply " .. repository.uniqueAbbrev(repo, pick) .. "... " .. todoRest(line) .. "\n")
end

---Run the todo list until it is empty or something stops it.
---@param c Ctx
---@param st RebaseState
---@return integer
local function replay(c, st, quiet, verbose)
  local repo = cli.repo(c)
  local idx = index.readIndex(repository.indexPath(repo))
  while #st.todo > 0 do
    local line = table.remove(st.todo, 1)
    st.done[#st.done + 1] = line
    local pick = revision.resolveCommittish(repo, todoOid(line))
    local cm = revwalk.readCommit(repo, pick)
    writeProgress(repo, st, quiet, verbose)

    local parentTree = #cm.parents == 1 and treeOf(repo, cm.parents[1]) or oid.null
    local res = sequencer.applyThreeWay(repo, idx, parentTree, cm.tree,
      repository.uniqueAbbrev(repo, pick) .. " (" .. subject(cm.message) .. ")")
    if res.refused then
      -- Only an untracked file in the way gets here; git stops the rebase at
      -- this pick, gittle still gives up as `merge` does (not yet matched).
      io.stderr:write("Merge with strategy ort failed.\n")
      return 2
    end
    sequencer.reportMerge(res)
    index.writeIndex(idx)
    if res.conflicts > 0 then
      stopHere(repo, st, pick, line, cm.message .. sequencer.conflictComments(res), cm.author)
      return 1
    end

    local head = sequencer.headOid(repo)
    -- A change already upstream replays to an unchanged tree; git drops it
    -- and says so (`sequencer.c:allow_empty`).
    if trees.writeTree(repo, idx) == treeOf(repo, head) then
      io.stderr:write("dropping " .. oid.hex(pick) .. " " .. subject(cm.message) ..
                      " -- patch contents already upstream\n")
    else
      sequencer.commitOnHead(repo, idx, { head }, cm.author, cm.message,
                             "rebase (pick): " .. subject(cm.message))
    end
  end
  return finish(repo, st, quiet)
end

local synopsis = "[--onto <newbase>] [-q|-v] [<upstream>] [<branch>]\n--continue | --skip | --abort | --quit"
local options = {
  cli.opt { "--onto", "value", arg = "<newbase>", help = "replay onto this commit rather than <upstream>" },
  cli.opt { "-q|--quiet", help = "say nothing" },
  cli.opt { "-v|--verbose", help = "report each step" },
  cli.opt { "--continue", help = "go on after resolving conflicts" },
  cli.opt { "--skip", help = "drop the current commit and go on" },
  cli.opt { "--abort", help = "undo the rebase entirely" },
  cli.opt { "--quit", help = "forget the rebase, keeping the tree as it is" },
  cli.opt { "-i|--interactive|-r|--rebase-merges|-x|--exec|--autosquash|--no-autosquash|" ..
            "--autostash|--no-autostash|--update-refs|--no-update-refs|--keep-base|--root|" ..
            "--fork-point|--no-fork-point|-m|--merge|--apply|-s|--strategy|-X|--strategy-option|" ..
            "--ignore-whitespace|--whitespace|--empty|--keep-empty|--no-keep-empty|" ..
            "--reapply-cherry-picks|--no-reapply-cherry-picks|--no-ff|--force-rebase|-f|" ..
            "--edit-todo|--show-current-patch|--committer-date-is-author-date|--ignore-date|" ..
            "--reset-author-date|--signoff|--trailer|-S|--gpg-sign|--no-gpg-sign|--verify|" ..
            "--no-verify|--stat|-n|--no-stat|--rerere-autoupdate|--no-rerere-autoupdate",
            "refused", help = "docs/08" },
}

---Entry point: continue/skip/abort/quit a stopped rebase, or start one --
---detach at `onto`, pick each commit, put the branch back.
---@param c Ctx
---@param argv string[]
---@return integer
function M.cmdRebase(c, argv)
  local o = cli.parse(options, argv, "rebase", synopsis)
  local quiet, verbose = false, false
  for k in o:occurrences() do
    if k == "quiet" then quiet, verbose = true, false
    elseif k == "verbose" then verbose, quiet = true, false end
  end
  local onto = o:val("onto")
  local cont, skip, abort, quit0 = o:has("continue"), o:has("skip"), o:has("abort"), o:has("quit")
  local rest = o.args
  local repo = cli.repo(c)
  failIf(repo.workTree == "", "rebase is not possible in a bare repository")
  local idx = index.readIndex(repository.indexPath(repo))
  local store = repository.refs(repo)

  -- ---- the four state verbs
  if cont or skip or abort or quit0 then
    failIf(not sys.dirExists(sequencer.statePath(repo, rebaseDir)), "no rebase in progress")
    local st = readRebaseState(repo)
    if quit0 then
      -- `REBASE_HEAD` survives, as in git.
      sequencer.removeState(repo, rebaseDir, "AUTO_MERGE")
      return 0
    end
    if abort then
      -- The branch never moved before `finish`, so this is a checkout.
      -- ORIG_HEAD already names the tip the rebase started from.
      sequencer.restoreTo(repo, idx, st.origHead)
      if str.startsWith(st.headName, heads) then
        refs.updateRef(store, st.headName, st.origHead)
        refs.writeSymRef(store, refs.headRef, st.headName,
                         "rebase (abort): returning to " .. st.headName)
      else
        refs.updateRef(store, refs.headRef, st.origHead,
          { noDeref = true, msg = "rebase (abort): returning to " .. oid.hex(st.origHead) })
      end
      sequencer.removeState(repo, rebaseDir, "REBASE_HEAD", "AUTO_MERGE", "MERGE_MSG")
      return 0
    end

    if cont then
      -- rebase checks by refreshing the index, and reports that refresh's
      -- own complaint on stdout (`builtin/rebase.c`, ACTION_CONTINUE).
      local unmerged, last = false, ""
      for _, e in ipairs(idx.entries) do
        if index.stage(e) ~= 0 and e.path ~= last then
          last = e.path
          unmerged = true
          util.echo(e.path .. ": needs merge")
        end
      end
      if unmerged then
        util.echo("You must edit all merge conflicts and then\nmark them as " ..
                  "resolved using gittle add")
        return 1
      end
      -- Nothing staged: the user committed the resolution by hand
      -- (`sequencer.c:commit_staged_changes`).
      local stopped = sequencer.stateOid(repo, "REBASE_HEAD")
      if not oid.isNull(stopped) and
         trees.writeTree(repo, idx) ~= treeOf(repo, sequencer.headOid(repo)) then
        local cm = revwalk.readCommit(repo, stopped)
        local newOid = sequencer.commitOnHead(repo, idx, { sequencer.headOid(repo) }, cm.author,
          commitobj.cleanupMessage(sequencer.readState(repo, rd("message")), true),
          "rebase (continue): " .. subject(cm.message))
        sequencer.summarizeCommit(repo, newOid)
      end
    else
      -- `--skip`: throw away the half-applied pick.
      sequencer.restoreTo(repo, idx, sequencer.headOid(repo))
    end
    sequencer.removeState(repo, "REBASE_HEAD", "AUTO_MERGE", "MERGE_MSG")
    return replay(c, st, quiet or st.quiet, verbose)
  end

  sequencer.refuseIfInProgress(repo, idx, "rebase")

  -- ---- a fresh rebase
  -- `<branch>` becomes HEAD for the duration, expanded for `head-name`.
  local branchName = repository.headRefName(repo)
  if #rest > 1 then
    local found, full = refs.dwimRef(store, rest[2])
    branchName = found and full or rest[2]
  end
  local branchTip = #rest > 1 and revision.resolveCommittish(repo, rest[2]) or sequencer.headOid(repo)
  local upstreamName = rest[1] or ""
  if upstreamName == "" then
    local up = repository.upstreamRef(repo, repository.headRefName(repo))
    failIf(up == "", "there is no tracking information for the current " ..
           "branch: name the <upstream> to rebase against")
    upstreamName = up
  end
  local upstream = revision.resolveCommittish(repo, upstreamName)
  local ontoName = onto ~= "" and onto or upstreamName
  local ontoOid = revision.resolveCommittish(repo, ontoName)
  -- Before "is up to date", as git checks it (`builtin/rebase.c`).
  local found0, _, head0 = refs.resolveRef(repository.refs(repo), refs.headRef)
  if worktree.requireCleanWorkTree(repo, idx,
       found0 and worktree.flatten(repo, treeOf(repo, head0)) or {}, "rebase") then
    return 1
  end

  -- Nothing to do (`builtin/rebase.c:can_fast_forward`).
  if revwalk.isAncestor(repo, ontoOid, branchTip) then
    if not quiet then
      if str.startsWith(branchName, heads) then
        util.echo("Current branch " .. branchName:sub(#heads + 1) .. " is up to date.")
      else
        util.echo("HEAD is up to date.")
      end
    end
    return 0
  end

  -- What the branch has that upstream does not, oldest first, no merges.
  local w = revwalk.newRevWalk(repo)
  w.order = "topo"
  w.maxParents = 1
  revwalk.push(w, branchTip)
  revwalk.push(w, upstream, true)
  local picks = {}
  for e in revwalk.walk(w) do picks[#picks + 1] = e.oid end

  ---@type RebaseState
  local st = { headName = str.startsWith(branchName, heads) and branchName or "detached HEAD",
               onto = ontoOid, origHead = branchTip, quiet = quiet, todo = {}, done = {} }
  for k = #picks, 1, -1 do
    st.todo[#st.todo + 1] = todoLine(picks[k], revwalk.readCommit(repo, picks[k]).message)
  end

  -- Detach at `onto` before anything is replayed: everything after this is
  -- undone by putting the branch back, which is what `--abort` does.
  local ontoMap = worktree.flatten(repo, treeOf(repo, ontoOid))
  local plan = worktree.planTwoWay(repo, idx, worktree.flatten(repo, treeOf(repo, sequencer.headOid(repo))),
                                   ontoMap, false)
  if worktree.refused(plan, "checkout") then
    -- The detach is a checkout, and git's refusal says so (`reset_head`).
    io.stderr:write("error: could not detach HEAD\n")
    return 1
  end
  sequencer.writeState(repo, "ORIG_HEAD", oid.hex(branchTip) .. "\n")
  worktree.applyPlan(repo, idx, plan, ontoMap)
  index.writeIndex(idx)
  if verbose then
    -- `-v` implies `--stat`: what the new base brings.
    local mb = revwalk.mergeBase(repo, ontoOid, branchTip)
    util.echo("Changes from " .. oid.hex(mb) .. " to " .. oid.hex(ontoOid) .. ":")
    io.stdout:write(diffcore.mergeSummary(repo, diffcore.pairsTreeTree(repo,
      treeOf(repo, mb), treeOf(repo, ontoOid), pathspec.parsePathspec({}))))
    io.stdout:flush()
  end
  refs.updateRef(store, refs.headRef, ontoOid, { noDeref = true,
    msg = (c.reflogAction ~= "" and c.reflogAction or "rebase") .. " (start): checkout " .. ontoName })

  sequencer.writeState(repo, rd("head-name"), st.headName .. "\n")
  sequencer.writeState(repo, rd("onto"), oid.hex(ontoOid) .. "\n")
  sequencer.writeState(repo, rd("orig-head"), oid.hex(branchTip) .. "\n")
  sequencer.writeState(repo, rd("interactive"), "")
  sequencer.writeState(repo, rd("end"), #st.todo .. "\n")
  sequencer.writeState(repo, rd("msgnum"), "0\n")
  writeTodo(repo, st)
  if quiet then sequencer.writeState(repo, rd("quiet"), "") end
  return replay(c, st, quiet, verbose)
end

return M
