-- `cherry-pick` and `revert` -- replay a commit, or undo one.
--
-- One file, because they are one command with the three trees swapped:
--
-- | | base | ours | theirs |
-- |---|---|---|---|
-- | `cherry-pick C` | C's parent | HEAD | C |
-- | `revert C` | C | HEAD | C's parent |
--
-- What is left differs only in the message (a pick keeps the original's
-- message and author, a revert writes `Revert "..."`) and in which state file
-- names the commit in progress.  The base is the parent, not a merge base:
-- the change replayed is exactly `parent -> commit`
-- (`sequencer.c:do_recursive_merge`).
--
-- A single commit leaves no `sequencer/` directory; two or more create one,
-- because stopping halfway means `--abort` has to undo committed picks
-- (`sequencer/head`) and `--continue` has to know what is left
-- (`sequencer/todo`).
--
-- In scope: `<commit>...` and ranges, `--no-edit`, `-x`, `-n`, and
-- `--continue`/`--skip`/`--quit`/`--abort`.  `-e` is refused
-- (docs/minimize-2.md B4) and `-s`/`--signoff` (docs/minimize-3.md); `-m`, `--ff`, `--allow-empty`, strategies
-- and rerere are cut (docs/06).

local cli, color, commitobj = require "cli", require "color", require "commitobj"
local ident, index, oid, path = require "ident", require "index", require "oid", require "path"
local refs, repository, revision = require "refs", require "repository", require "revision"
local revwalk, sequencer, str = require "revwalk", require "sequencer", require "str"
local sys, util = require "sys", require "util"

local fail, failIf = util.fail, util.failIf
local subject = commitobj.subject
local sequencerDir = sequencer.sequencerDir

local M = {}

---@alias PickKind "cherry"|"revert"

local function verb(k) return k == "cherry" and "cherry-pick" or "revert" end
---The pseudo-ref that marks a stopped operation.
local function headFile(k) return k == "cherry" and "CHERRY_PICK_HEAD" or "REVERT_HEAD" end

---What the replayed commit will say.  A revert names the full ID
---(`sequencer.c:sequencer_format_revert_message`); `-x` appends the origin.
---@param k PickKind
---@param c Commit
---@param o Oid
---@param recordOrigin boolean
---@return string
local function pickMessage(k, c, o, recordOrigin)
  if k == "revert" then
    return "Revert \"" .. subject(c.message) .. "\"\n\nThis reverts commit " ..
           oid.hex(o) .. ".\n"
  end
  local result = c.message
  if recordOrigin then
    if #result > 0 and result:sub(-1) ~= "\n" then result = result .. "\n" end
    result = result .. "\n(cherry picked from commit " .. oid.hex(o) .. ")\n"
  end
  return result
end

---One line of `sequencer/todo`: `pick <abbrev> <subject>`.
local function todoLine(repo, k, o, msg)
  return (k == "cherry" and "pick " or "revert ") .. repository.uniqueAbbrev(repo, o) .. " " .. subject(msg) .. "\n"
end

---An `error:` naming the commit that could not be applied, then the advice.
local function reportStopped(repo, k, o, subj)
  io.stderr:write("error: could not " .. (k == "cherry" and "apply " or "revert ") ..
                  repository.uniqueAbbrev(repo, o) .. "... " .. subj .. "\n")
  sequencer.conflictAdvice(repo, verb(k))
end

---The remaining picks, current one first (`from0` is 1-based).
---@param todo Oid[]
local function writeTodo(repo, k, todo, from0)
  local text = {}
  for i = from0, #todo do
    text[#text + 1] = todoLine(repo, k, todo[i], revwalk.readCommit(repo, todo[i]).message)
  end
  sequencer.writeState(repo, path.join(sequencerDir, "todo"), table.concat(text))
end

---Write the replayed commit from the index -- the same act whether the pick
---applied cleanly or the user resolved it and ran `--continue`.
---@param repo Repository
---@param idx Index
---@param author Ident
local function doCommit(repo, idx, msg0, author, useEditor, reflog, showDate)
  if showDate == nil then showDate = true end
  local msg = sequencer.finalMessage(repo, msg0, useEditor)
  sequencer.summarizeCommit(repo,
    sequencer.commitOnHead(repo, idx, { sequencer.headOid(repo) }, author, msg, reflog .. subject(msg)),
    false, showDate)
  return 0
end

---The commits to replay, in order.  A range is a walk and comes out oldest
---first; a plain name is one commit, in the order written.
---@param repo Repository
---@param args string[]
---@return Oid[]
local function collect(repo, args)
  local result = {}
  for _, a in ipairs(args) do
    if a:find("..", 1, true) or a:sub(1, 1) == "^" then
      local w = revwalk.newRevWalk(repo)
      local ri = revision.initRevInput()
      revision.addRevisionArg(w, ri, a)
      revision.finishRevInput(w, ri, false)
      local walked = {}
      for e in revwalk.walk(w) do walked[#walked + 1] = e.oid end
      for i = #walked, 1, -1 do result[#result + 1] = walked[i] end
    else
      -- `handle_revision_arg`'s complaint is about the revision.
      failIf(not revision.looksLikeRev(repo, a), "bad revision '" .. a .. "'")
      result[#result + 1] = revision.resolveCommittish(repo, a)
    end
  end
  return result
end

---Apply each commit in turn, stopping at the first conflict.  `sequence`
---says `sequencer/` already exists (a `--continue` of a list).
---@param c Ctx
---@param todo Oid[]
---@param k PickKind
---@return integer
local function replay(c, todo, k, recordOrigin, noCommit, useEditor, sequence)
  local repo = cli.repo(c)
  local idx = index.readIndex(repository.indexPath(repo))
  local seq0 = sequence or #todo > 1
  if seq0 and not sys.fileExists(sequencer.statePath(repo, path.join(sequencerDir, "head"))) then
    sequencer.writeState(repo, path.join(sequencerDir, "head"), oid.hex(sequencer.headOid(repo)) .. "\n")
  end

  for i, pick in ipairs(todo) do
    local cm = revwalk.readCommit(repo, pick)
    failIf(#cm.parents > 1, "commit " .. oid.hex(pick) .. " is a merge but no -m option was given.")
    local head = sequencer.headOid(repo)
    local parentTree = #cm.parents == 1 and (repository.peelTo(repo, cm.parents[1], "tree"))
                       or oid.null
    local label = repository.uniqueAbbrev(repo, pick) .. " (" .. subject(cm.message) .. ")"
    -- The whole difference between the two commands, in three lines.
    local baseTree = k == "cherry" and parentTree or cm.tree
    local theirTree = k == "cherry" and cm.tree or parentTree
    local theirLabel = k == "cherry" and label or "parent of " .. label

    local msg = pickMessage(k, cm, pick, recordOrigin)
    -- The todo list is saved before each pick (`sequencer.c:pick_commits`),
    -- so a sequence refused at any step can still be aborted or quit.
    if seq0 then
      writeTodo(repo, k, todo, i)
      sequencer.writeState(repo, path.join(sequencerDir, "abort-safety"), oid.hex(head) .. "\n")
    end
    -- Staged changes refuse a pick that would commit; `-n` merges into the
    -- index instead and keeps them.
    if not noCommit and sequencer.refuseDirtyIndex(repo, idx, verb(k)) then
      fail(verb(k) .. " failed")
    end
    local res = sequencer.applyThreeWay(repo, idx, baseTree, theirTree, theirLabel, noCommit)
    if res.refused then fail(verb(k) .. " failed") end
    sequencer.reportMerge(res)
    index.writeIndex(idx)

    if res.conflicts > 0 or noCommit then
      -- `CHERRY_PICK_HEAD` exists for a later `commit`, so `-n` does not
      -- write it; `REVERT_HEAD` is written exactly under `-n`
      -- (`sequencer.c:do_pick_commit`).  Both when the pick stopped.
      if res.conflicts > 0 or (k == "revert" and noCommit) then
        sequencer.writeState(repo, headFile(k), oid.hex(pick) .. "\n")
      end
      sequencer.writeState(repo, "MERGE_MSG", msg .. sequencer.conflictComments(res))
      if res.conflicts == 0 then return 0 end     -- `-n`: applied, not committed
      reportStopped(repo, k, pick, subject(cm.message))
      return 1
    end

    local author = k == "cherry" and cm.author or ident.getIdent(repo.cfg, "AUTHOR")
    local rc = doCommit(repo, idx, msg, author, useEditor, verb(k) .. ": ")
    if rc ~= 0 then return rc end
  end
  if seq0 then sequencer.removeState(repo, sequencerDir) end
  return 0
end

local synopses = {
  cherry = "[--no-edit] [-x] [-n] <commit>…\n--continue | --skip | --quit | --abort",
  revert = "[--no-edit] [-n] <commit>…\n--continue | --skip | --quit | --abort",
}
-- `-x` is cherry-pick's alone: git's `revert` rejects it.
local xRow = cli.opt { "-x", help = "append `(cherry picked from commit …)` to the message" }
local options = {
  cli.opt { "-n|--no-commit", help = "apply to the index and tree, do not commit" },
  cli.opt { "--no-edit", help = "never open the editor" },
  cli.opt { "-e|--edit", "refused",
            help = "revert opens the editor and cherry-pick never does; --no-edit is the only override" },
  -- Signoff was cut in docs/minimize-3.md: no use in the recorded sessions,
  -- and the trailer can be written into the message by hand.
  cli.opt { "-s|--signoff|--no-signoff", "refused", help = "docs/minimize-3.md" },
  cli.opt { "--continue", help = "go on after resolving conflicts" },
  cli.opt { "--skip", help = "drop the current commit and go on" },
  cli.opt { "--quit", help = "forget the operation, keeping the tree as it is" },
  cli.opt { "--abort", help = "undo the operation entirely" },
  cli.opt { "-m|--mainline|-r|--cleanup|--ff|--allow-empty|--allow-empty-message|--empty|" ..
            "--keep-redundant-commits|--strategy|-X|--strategy-option|--reference|" ..
            "--rerere-autoupdate|--no-rerere-autoupdate|-S|--gpg-sign|--no-gpg-sign",
            "refused", help = "docs/06" },
}

---The one body behind both commands.
---@param c Ctx
---@param argv string[]
---@param k PickKind
---@return integer
local function run(c, argv, k)
  local opts = options
  if k == "cherry" then opts = { xRow }; for _, r in ipairs(options) do opts[#opts + 1] = r end end
  local o = cli.parse(opts, argv, verb(k), synopses[k])
  local recordOrigin = o:has("x")
  local noCommit, noEdit = o:has("no-commit"), o:has("no-edit")
  local cont, skip, quit0, abort = o:has("continue"), o:has("skip"), o:has("quit"), o:has("abort")
  local specs = o.args
  local repo = cli.repo(c)
  failIf(repo.workTree == "", verb(k) .. " is not possible in a bare repository")
  local idx = index.readIndex(repository.indexPath(repo))
  local store = repository.refs(repo)

  -- ---- the four state verbs, none of which takes a commit
  if cont or skip or quit0 or abort then
    if quit0 then
      -- Forgetting an operation that is not running has already succeeded.
      sequencer.removeState(repo, sequencerDir, headFile(k), "MERGE_MSG", "AUTO_MERGE")
      return 0
    end
    local op = sequencer.currentOp(repo)
    if op ~= "cherryPick" and op ~= "revert" and
       not sys.dirExists(sequencer.statePath(repo, sequencerDir)) then
      io.stderr:write("error: no cherry-pick or revert in progress\n")
      util.fail(verb(k) .. " failed")
    end
    if abort then
      -- Back to the sequence's start, or HEAD if a single pick stopped.
      local start = sequencer.stateOid(repo, path.join(sequencerDir, "head"))
      local cur = sequencer.headOid(repo)
      local target = oid.isNull(start) and cur or start
      sequencer.writeState(repo, "ORIG_HEAD", oid.hex(cur) .. "\n")
      sequencer.restoreTo(repo, idx, target)
      refs.updateRef(store, refs.headRef, target, { msg = "reset: moving to " .. oid.hex(target) })
      sequencer.removeState(repo, sequencerDir, headFile(k), "MERGE_MSG", "AUTO_MERGE")
      return 0
    end

    local stopped = sequencer.stateOid(repo, headFile(k))
    if cont then
      for _, e in ipairs(idx.entries) do
        if index.stage(e) ~= 0 then sequencer.dieResolveConflict(repo, "commit", idx) end
      end
      failIf(oid.isNull(stopped), "no " .. verb(k) .. " in progress")
      local cm = revwalk.readCommit(repo, stopped)
      local author = k == "cherry" and cm.author or ident.getIdent(repo.cfg, "AUTHOR")
      -- Concluded through the path `commit` uses: a cherry-pick is named in
      -- the reflog (CHERRY_PICK_HEAD makes it recognisable), a revert is not.
      local rc = doCommit(repo, idx,
        commitobj.cleanupMessage(sequencer.readState(repo, "MERGE_MSG"), true),
        author, false,
        k == "cherry" and "commit (cherry-pick): " or "commit: ", k == "cherry")
      if rc ~= 0 then return rc end
    end
    sequencer.removeState(repo, headFile(k), "MERGE_MSG", "AUTO_MERGE")

    -- What is left, minus the entry just finished or skipped.
    local rest = {}
    for _, line in ipairs(str.splitLines(sequencer.readState(repo, path.join(sequencerDir, "todo")))) do
      local f = str.splitWhitespace(line)
      if #f >= 2 then rest[#rest + 1] = revision.resolveCommittish(repo, f[2]) end
    end
    table.remove(rest, 1)
    if #rest == 0 then
      sequencer.removeState(repo, sequencerDir)
      return 0
    end
    return replay(c, rest, k, false, false, false, true)
  end

  sequencer.refuseIfInProgress(repo, idx, verb(k))
  failIf(#specs == 0, "no commit specified\n" .. o.use)
  -- An editor by default for `revert` only, and only on a terminal
  -- (`builtin/revert.c` asks `isatty`).
  local useEditor = k == "revert" and not noEdit and color.isTty() and sys.isatty(0)
  return replay(c, collect(repo, specs), k, recordOrigin, noCommit, useEditor, false)
end

---Entry point for `cherry-pick`.
---@param c Ctx
---@param argv string[]
---@return integer
function M.cmdCherryPick(c, argv) return run(c, argv, "cherry") end

---Entry point for `revert`.
---@param c Ctx
---@param argv string[]
---@return integer
function M.cmdRevert(c, argv) return run(c, argv, "revert") end

return M
