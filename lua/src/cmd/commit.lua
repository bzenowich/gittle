-- `commit` -- record the staged content as a new commit.
--
-- In scope (docs/06): `<pathspec>...`, `-a`, `-m`, `-F`, `-e`/`--no-edit`,
-- `-s`, `--author`, `--date`, `--amend`, `--allow-empty`,
-- `--allow-empty-message`, `-n`, `-q`, `--`.
--
-- The order of operations: (1) `pre-commit`, before a message exists, so a
-- hook that rejects the content never makes the user write one; (2) the
-- message from `-m`/`-F`/`MERGE_MSG`/the amended commit, written to
-- `COMMIT_EDITMSG`, and the editor if one is needed; (3) `commit-msg` on that
-- file, which may rewrite it; (4) read back and cleaned up, an empty result
-- aborting; (5) the tree, the commit, then HEAD.
--
-- Cleanup depends on the editor (`sequencer.c:get_cleanup_mode`): with one,
-- comment lines are stripped because the template put them there; without,
-- only whitespace, because a `-m` message beginning with `#` means it.

local cli, commitobj, config = require "cli", require "commitobj", require "config"
local dir, hooks, ident, index = require "dir", require "hooks", require "ident", require "index"
local oid, pathspec, refs = require "oid", require "pathspec", require "refs"
local repository, sequencer, status = require "repository", require "sequencer", require "status"
local trees, util, worktree = require "trees", require "util", require "worktree"
local sys, pathm = require "sys", require "path"

local M = {}

local editTemplate = [[
# Please enter the commit message for your changes.  Lines starting with '#'
# will be ignored, and an empty message aborts the commit.
]]

---Resolve one side of the authorship.  `--amend` (and a concluded
---cherry-pick) keeps the original author unless the command line overrides
---it, which is why the fallback is threaded through.
---@param cfg Config
---@param role IdentRole
---@param override string
---@param dateOverride string
---@param fallback Ident?
---@return Ident
local function identFor(cfg, role, override, dateOverride, fallback)
  local r
  if fallback then
    r = ident.newIdent(fallback.name, fallback.email, fallback.when0, fallback.tzOffset)
  else
    r = ident.getIdent(cfg, role)
  end
  if #override > 0 then
    local o = ident.parseIdentLine(override)
    util.failIf(#o.email == 0, "malformed --author '" .. override ..
                "': it must look like A U Thor <author@example.com>")
    r.name, r.email = o.name, o.email
    if o.when0 ~= 0 then r.when0, r.tzOffset = o.when0, o.tzOffset end
  end
  if #dateOverride > 0 then r.when0, r.tzOffset = ident.parseDate(dateOverride) end
  return r
end

---Stage the working-tree version of a path into `into`, or drop the entry
---when the file is gone.
local function stageOrRemove(repo, into, p)
  if not dir.stageWorkingPath(repo, into, p) then index.removePath(into, p) end
end

---`commit <pathspec>` commits the working tree for those paths and HEAD's
---content for everything else, ignoring whatever else is staged -- so the
---tree comes from a scratch index seeded with HEAD, which is also what the
---hooks see.  Only tracked paths can be named, refused before anything is
---written.
---@return Oid tree, Index scratch, string[] paths
local function partialCommit(repo, idx, ps, headTree, haveHead)
  local paths = {}
  for _, e in ipairs(idx.entries) do
    if index.stage(e) == 0 and pathspec.matches(ps, e.path) then paths[#paths + 1] = e.path end
  end
  local missed = pathspec.firstUnmatched(ps, paths)
  util.failIf(#missed > 0, "pathspec '" .. missed .. "' did not match any file(s) known to gittle")
  local scratch = index.newIndex("", 2)
  if haveHead then trees.readTreeInto(repo, scratch, headTree) end
  for _, p in ipairs(paths) do stageOrRemove(repo, scratch, p) end
  return trees.writeTree(repo, scratch), scratch, paths
end

---git prints the whole of `status` here, not a one-line refusal
---(`builtin/commit.c:prepare_to_commit`).
---@return integer
local function reportNothingToCommit(repo, idx)
  local st = status.computeStatus(repo, idx, pathspec.parsePathspec({}, repo.prefix), "normal")
  io.stdout:write(status.longStatus(st, "normal",
    config.getBool(repo.cfg, "status.relativePaths", true) and repo.prefix or ""))
  io.stdout:flush()
  return 1
end

---Step 2: assemble the message and put it where `commit-msg` can rewrite it.
---Sources in order: `-m`/`-F`, `MERGE_MSG` of an operation in progress, the
---amended commit.  Returns the *file*.
---@return string
local function prepareMessage(repo, messages, op, amended, signoff, useEditor)
  local msg = commitobj.joinMessages(messages)
  -- A source that is *given* wins even when empty: `-m ""` on an amend is an
  -- empty message (`builtin/commit.c:prepare_to_commit` tests `have_option_m`).
  if #messages == 0 and op ~= "none" then msg = sequencer.readState(repo, "MERGE_MSG") end
  if #messages == 0 and #msg == 0 then msg = amended end
  if signoff then
    msg = commitobj.appendSignoff(commitobj.cleanupMessage(msg, false),
                                  ident.getIdent(repo.cfg, "COMMITTER"))
  end
  local file = pathm.join(repo.gitDir, "COMMIT_EDITMSG")
  sys.writeFile(file, msg .. (useEditor and editTemplate or ""))
  if useEditor then hooks.launchEditor(repo.cfg, file) end
  return file
end

local synopsis = "[-a] [-m <msg>] [-F <file>] [--amend] [--author=<author>] [--date=<date>]\n" ..
  "[-s] [-q] [--allow-empty] [--allow-empty-message] [--no-verify] [-e|--no-edit] [--] [<pathspec>…]"
local options = {
  cli.opt { "-a|--all", help = "stage every tracked change first" },
  cli.opt { "-m|--message", "value", arg = "<msg>", help = "the message; repeatable, paragraphs joined" },
  cli.opt { "-F|--file", "value", arg = "<file>", help = "read the message from a file, `-` for stdin" },
  cli.opt { "--amend", help = "replace the tip commit" },
  cli.opt { "--allow-empty", help = "record a commit with no change" },
  cli.opt { "--allow-empty-message", help = "record a commit whose message is empty" },
  cli.opt { "-s|--signoff", help = "add a Signed-off-by trailer" },
  cli.opt { "-q|--quiet", help = "print no summary" },
  cli.opt { "-n|--no-verify", help = "skip the pre-commit and commit-msg hooks" },
  cli.opt { "-e|--edit", help = "open the editor even when a message was given" },
  cli.opt { "--no-edit", help = "never open the editor" },
  cli.opt { "--author", "value", arg = "<author>", help = "override the author, `A U Thor <a@b>`" },
  cli.opt { "--date", "value", arg = "<date>", help = "override the author date" },
  cli.opt { "--verify|--no-signoff", "refused",
            help = "nothing to negate: the hooks run and no trailer is added unless -n or -s says so" },
  cli.opt { "-p|--patch|-i|--include|-o|--only|-v|--verbose|--dry-run|--short|--porcelain|" ..
            "-C|--reuse-message|--fixup|--squash|--cleanup|--reset-author", "refused", help = "docs/06" },
}

---The parsed commit HEAD (or any commit) names.
local function readCommit(repo, o)
  local _, data = repository.readObject(repo, o)
  return commitobj.parseCommit(data)
end

---Entry point: parse, build the tree to commit (the index, `-a`'s refresh of
---it, or a partial tree for named paths), take the message through the hooks
---and the editor, and write the commit.
---@param c Ctx
---@param argv string[]
---@return integer
function M.cmdCommit(c, argv)
  local o = cli.parse(options, argv, "commit", synopsis)
  local messages = {}
  for k, v in o:occurrences() do          -- -m and -F accumulate, in order
    if k == "message" then messages[#messages + 1] = v
    elseif k == "file" then
      messages[#messages + 1] = v == "-" and io.stdin:read("*a") or util.readWholeFile(v)
    end
  end
  local all, amend, quiet, noVerify = o:has("all"), o:has("amend"), o:has("quiet"), o:has("no-verify")
  local specs = o.args
  local repo = cli.repo(c)
  util.failIf(#repo.workTree == 0, "cannot commit in a bare repository: there is no working tree")
  util.failIf(all and #specs > 0, "paths with -a does not make sense: -a stages " ..
              "every tracked change, naming paths commits those paths only")

  local idx = index.readIndex(repository.indexPath(repo))
  for _, e in ipairs(idx.entries) do
    if index.stage(e) ~= 0 then sequencer.dieResolveConflict(repo, "commit", idx) end
  end

  local store = repository.refs(repo)
  local headFound, _, headOid = refs.resolveRef(store, refs.headRef)
  -- A merge stopped on a conflict is concluded here: `MERGE_HEAD` names the
  -- other parents, `MERGE_MSG` the message `merge` prepared.
  local op = sequencer.currentOp(repo)
  local extraParents = op == "merge" and sequencer.mergeHeads(repo) or {}
  -- A concluded cherry-pick keeps the picked commit's author
  -- (`builtin/commit.c` reuses `CHERRY_PICK_HEAD`).
  local pickedAuthor = nil
  local havePicked = op == "cherryPick"
  if havePicked then
    pickedAuthor = readCommit(repo, sequencer.stateOid(repo, "CHERRY_PICK_HEAD")).author
  end

  local parents = {}
  local oldCommit = nil
  if amend then
    -- The operation in progress is about to make a new commit on top of the
    -- one amending would replace: there is no sensible meaning for both.
    util.failIf(op ~= "none",
                "You are in the middle of a " .. sequencer.opName(op) .. " -- cannot amend.")
    util.failIf(not headFound, "you have nothing to amend")
    oldCommit = readCommit(repo, headOid)
    parents = oldCommit.parents
  elseif headFound then
    parents = { headOid }
    for _, p in ipairs(extraParents) do parents[#parents + 1] = p end
  end

  -- `-a` is `add`'s index pass over the whole tree, in place.
  local indexDirty = all and worktree.restageTracked(repo, idx, idx, pathspec.parsePathspec({}, ""))

  local ps = pathspec.parsePathspec(specs, repo.prefix)
  local treeOid
  local partialPaths = {}
  -- The index the commit is made from, which the hooks must see.
  local effective = idx
  if #specs > 0 then
    local headTree = oldCommit and oldCommit.tree or
                     (headFound and readCommit(repo, headOid).tree or oid.null)
    treeOid, effective, partialPaths = partialCommit(repo, idx, ps, headTree, headFound)
  else
    treeOid = trees.writeTree(repo, idx)
  end

  -- Nothing to commit: the tree is the parent's.  `--amend` is exempt (the
  -- message alone is its commonest use), and so is a merge, whose second
  -- parent is the point of it.
  if not o:has("allow-empty") and not amend and #extraParents == 0 then
    local parentTree = #parents == 1 and readCommit(repo, parents[1]).tree or oid.null
    local _, treeData = repository.readObject(repo, treeOid)
    if (#parents == 1 and parentTree == treeOid) or (#parents == 0 and #treeData == 0) then
      return reportNothingToCommit(repo, idx)
    end
  end

  -- The hooks are shown the index being committed: under `-a` or a pathspec
  -- that is not the file on disk, so it is written beside it and removed
  -- afterwards (git's `next-index-<pid>`).
  local hookIndex = repository.indexPath(repo)
  if all or #specs > 0 then
    hookIndex = pathm.join(repo.gitDir, "next-index-" .. sys.getpid())
    sys.writeFile(hookIndex, index.serializeIndex(effective))
  end

  local status0 = util.finally(function()
    -- 1. pre-commit, before a message exists.
    if not noVerify then
      local rc = hooks.runHook(repo.cfg, repo.gitDir, repo.workTree, hookIndex, "pre-commit")
      if rc ~= 0 then return rc end
    end

    -- 2. the message.
    local useEditor = (#messages == 0 and not o:has("no-edit")) or o:has("edit")
    local msgFile = prepareMessage(repo, messages, op, oldCommit and oldCommit.message or "",
                                   o:has("signoff"), useEditor)

    -- 3. commit-msg, which may rewrite the file.
    if not noVerify then
      local rc = hooks.runHook(repo.cfg, repo.gitDir, repo.workTree, hookIndex, "commit-msg", msgFile)
      if rc ~= 0 then return rc end
    end

    -- 4. read back and clean up.
    local msg = commitobj.cleanupMessage(util.readWholeFile(msgFile), useEditor)
    -- A plain line and status 1, not a fatal (`builtin/commit.c:cmd_commit`,
    -- `message_is_empty`); nothing is written, so `-a` leaves the index alone.
    if #msg == 0 and not o:has("allow-empty-message") then
      io.stderr:write("Aborting commit due to empty commit message.\n")
      return 1
    end

    -- 5. the commit, then the ref.
    local author = identFor(repo.cfg, "AUTHOR", o:val("author"), o:val("date"),
                            oldCommit and oldCommit.author or pickedAuthor)
    local newOid = repository.writeObject(repo, "commit",
      commitobj.buildCommit(treeOid, parents, author, ident.getIdent(repo.cfg, "COMMITTER"), msg))

    -- git names the operation in the reflog only for the two it recognises
    -- as in progress: a revert concluded by hand records a plain `commit:`.
    local what = amend and "commit (amend): "
                 or #parents == 0 and "commit (initial): "
                 or #extraParents > 0 and "commit (merge): "
                 or havePicked and "commit (cherry-pick): "
                 or "commit: "
    refs.updateRef(store, refs.headRef, newOid, { oldOid = headFound and headOid or oid.null,
                   checkOld = true, msg = what .. commitobj.subject(msg) })
    -- The operation is over the moment its commit exists.
    sequencer.removeState(repo, "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "AUTO_MERGE",
                          "CHERRY_PICK_HEAD", "REVERT_HEAD")

    -- A partial commit stages what it committed -- after the commit, so a
    -- commit that failed leaves the staging area alone.
    for _, p in ipairs(partialPaths) do
      stageOrRemove(repo, idx, p)
      indexDirty = true
    end
    if indexDirty then index.writeIndex(idx) end

    -- An amended or replayed commit prints its date, because that date is
    -- not this moment (`builtin/commit.c:author_date_is_interesting`).
    if not quiet then
      -- "(root-commit)": no HEAD before, so not an amended root (`!current_head`)
      sequencer.summarizeCommit(repo, newOid, #parents == 0 and not amend,
                                amend or havePicked)
    end
    return 0
  end, function()
    if hookIndex ~= repository.indexPath(repo) then sys.unlink(hookIndex) end
  end)
  return status0 --[[@as integer]]
end

return M
