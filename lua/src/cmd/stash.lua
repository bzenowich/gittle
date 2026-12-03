-- `stash` -- set aside uncommitted work and get a clean tree back.
--
-- In scope (docs/08): `push` (the default), `list`, `pop`, `apply`, `drop`,
-- `clear`, `<stash>`, `-u`, `-m <message>`, `-q`, and a pathspec for `push`.
-- Cut: `show`, `-k`, `save`, `branch`, `create`, `store`, `-p`, `-S`, `-a`,
-- `--index`.
--
-- A stash entry is a commit with two or three parents:
--
--     w_commit   the working tree            "WIP on main: 1234567 subject"
--      |  |  \
--      |  |   u_commit   the untracked files (only with -u)
--      |  i_commit       the index at the time
--      HEAD
--
-- The stack is `refs/stash`'s reflog: `stash@{2}` is reflog entry 2, so
-- pushing is an ordinary ref update and `drop` rewrites the log, re-chaining
-- the old-value column.
--
-- Applying is a merge -- base: the stash's HEAD; ours: the index now;
-- theirs: the stashed working tree -- after which the index is put back,
-- except for paths it did not have (`unstage_changes_unless_new`).

local cli, commitobj, config = require "cli", require "commitobj", require "config"
local dir, ident, ignore, index = require "dir", require "ident", require "ignore", require "index"
local oid, pathspec, refs = require "oid", require "pathspec", require "refs"
local repository, revision, revwalk = require "repository", require "revision", require "revwalk"
local sequencer, status, str = require "sequencer", require "status", require "str"
local sys, trees, util = require "sys", require "trees", require "util"
local worktree = require "worktree"

local failIf = util.failIf

local M = {}

local stashRef = refs.refsPrefix .. "stash"

---One stash, as its commit describes it.
---@class StashEntry
---@field oid Oid        the `w_commit`
---@field base Oid       its first parent
---@field workTree Oid   its tree
---@field indexTree Oid  the second parent's tree
---@field untracked Oid  the third parent's tree, or null
---@field message string

---@param repo Repository
---@param o Oid
---@return StashEntry
local function readEntry(repo, o)
  local c = revwalk.readCommit(repo, o)
  failIf(#c.parents < 2, oid.hex(o) .. " is not a stash-like commit")
  local e = { oid = o, base = c.parents[1], workTree = c.tree,
              indexTree = revwalk.readCommit(repo, c.parents[2]).tree,
              untracked = oid.null, message = c.message }
  if #c.parents > 2 then e.untracked = revwalk.readCommit(repo, c.parents[3]).tree end
  return e
end

---`stash@{2}`, or the top of the stack.  The reflog is stored oldest first
---and numbered newest first.  Returns the ID and its 0-based stack position,
----1 when the commit is not on the stack.
---@param repo Repository
---@param name string
---@return Oid, integer
local function resolveStash(repo, name)
  local log = revision.readReflog(repository.refs(repo), stashRef)
  if #log == 0 then
    -- 128, not 1: since git 786fc39046, 1 means only "applied with conflicts".
    io.stderr:write("No stash entries found.\n")
    util.exitWith(128)
  end
  if name == "" then return log[#log].newOid, 0 end
  local o = revision.resolveRevish(repo, name)
  for i = #log, 1, -1 do
    if log[i].newOid == o then return o, #log - i end
  end
  return o, -1
end

---The branch for the `WIP on <branch>` message, or `(no branch)`.
local function branchName(repo)
  local heads = refs.refsPrefix .. "heads/"
  local h = repository.headRefName(repo)
  return str.startsWith(h, heads) and h:sub(#heads + 1) or "(no branch)"
end

---Remove one reflog entry (0-based stack position), re-chaining the rest:
---each entry's old value is the previous one's new value, and the oldest
---claims to have come from nothing.
---@param repo Repository
---@param pos integer
local function dropEntry(repo, pos)
  local store = repository.refs(repo)
  local log = revision.readReflog(store, stashRef)
  local kept = {}
  for i, e in ipairs(log) do
    if #log - i ~= pos then kept[#kept + 1] = e end
  end
  local logPath = refs.reflogPath(store, stashRef)
  if #kept == 0 then
    refs.deleteRef(store, stashRef)
    sys.unlink(logPath)
    return
  end
  -- The ref moves with its log removed, so the update appends nothing.
  sys.unlink(logPath)
  refs.updateRef(store, stashRef, kept[#kept].newOid)
  local text = {}
  for i, e in ipairs(kept) do
    local prev = i == 1 and oid.null or kept[i - 1].newOid
    text[#text + 1] = oid.hex(prev) .. " " .. oid.hex(e.newOid) .. " " .. e.who .. "\t" ..
                      e.message .. "\n"
  end
  sys.writeFile(logPath, table.concat(text))
end

---A parentless tree of everything the working tree has that the index does
---not.  Returns the tree (null when nothing) and the paths in it.
---@param repo Repository
---@param idx Index
---@param ps Pathspec
---@return Oid, string[]
local function untrackedTree(repo, idx, ps)
  local found = dir.walkWorkTree(repo, idx, ignore.newIgnore(repo), ps)
  local paths = {}
  if #found == 0 then return oid.null, paths end
  local scratch = index.newIndex("", 2)
  for _, p in ipairs(found) do
    -- A trailing `/` is a nested repository, not a file.
    if not str.endsWith(p, "/") and dir.stageWorkingPath(repo, scratch, p) then
      paths[#paths + 1] = p
    end
  end
  if #paths == 0 then return oid.null, paths end
  return trees.writeTree(repo, scratch), paths
end

---The working tree as a tree object: the index with each tracked file the
---pathspec reaches replaced by its current content (a path it does not
---reach keeps its indexed content -- a partial stash).
---@param repo Repository
---@param idx Index
---@param ps Pathspec
---@return Oid tree, boolean dirty
local function workTreeSnapshot(repo, idx, ps)
  local scratch = index.newIndex("", 2)
  for _, e in ipairs(idx.entries) do
    if index.stage(e) == 0 then index.addEntry(scratch, index.copyEntry(e)) end
  end
  local dirty = worktree.restageTracked(repo, idx, scratch, ps)
  return trees.writeTree(repo, scratch), dirty
end

---`stash push`: snapshot the index, the working tree (and with `-u` the
---untracked files) as commits, record them, then reset the tree to HEAD.
---@param c Ctx
---@param specs string[]
---@return integer
local function doPush(c, message, includeUntracked, quiet, specs)
  local repo = cli.repo(c)
  local idx = index.readIndex(repository.indexPath(repo))
  for _, e in ipairs(idx.entries) do
    failIf(index.stage(e) ~= 0, "cannot save the current index state")
  end
  local store = repository.refs(repo)
  local found, _, head = refs.resolveRef(store, refs.headRef)
  failIf(not found, "You do not have the initial commit yet")
  local ps = pathspec.parsePathspec(specs, repo.prefix)
  -- Every item has to name something the index has, unless `-u`; git quotes
  -- it in its prefix-origin spelling and stashes nothing
  -- (`builtin/stash.c:do_push_stash`, `report_path_error`).
  if not includeUntracked and #specs > 0 then
    local known = {}
    for i, e in ipairs(idx.entries) do known[i] = e.path end
    local missed = pathspec.firstUnmatched(ps, known, true)
    if missed ~= "" then
      io.stderr:write("error: pathspec '" .. missed .. "' did not match any file(s) known to gittle\n" ..
                      "Did you forget to 'gittle add'?\n")
      return 128
    end
  end

  local headTree = (repository.peelTo(repo, head, "tree"))
  local headMap = worktree.flatten(repo, headTree)
  local indexTree = trees.writeTree(repo, idx)
  local workOid, dirty = workTreeSnapshot(repo, idx, ps)
  local untrackedOid, untrackedPaths = oid.null, {}
  if includeUntracked then untrackedOid, untrackedPaths = untrackedTree(repo, idx, ps) end
  -- Only changes the pathspec reaches count: a staged edit elsewhere is not a
  -- reason to stash (`check_changes_tracked_files` limits both diffs).
  local staged = false
  for _, p in ipairs(worktree.stagedChanges(idx, headMap)) do
    if pathspec.matches(ps, p) then staged = true; break end
  end
  if not staged and not dirty and oid.isNull(untrackedOid) then
    if not quiet then util.echo("No local changes to save") end
    return 0
  end

  local author = ident.getIdent(repo.cfg, "AUTHOR")
  local committer = ident.getIdent(repo.cfg, "COMMITTER")
  local branch = branchName(repo)
  local headLine = repository.uniqueAbbrev(repo, head) .. " " ..
                   commitobj.subject(revwalk.readCommit(repo, head).message)

  -- The two auxiliary messages end in a newline and the stash's own does
  -- not: git writes them that way, and the bytes are the ID (R1).
  local parents = { head, repository.writeObject(repo, "commit",
    commitobj.buildCommit(indexTree, { head }, author, committer,
      "index on " .. branch .. ": " .. headLine .. "\n")) }
  if not oid.isNull(untrackedOid) then
    parents[#parents + 1] = repository.writeObject(repo, "commit",
      commitobj.buildCommit(untrackedOid, {}, author, committer,
        "untracked files on " .. branch .. ": " .. headLine .. "\n"))
  end
  local msg = message ~= "" and ("On " .. branch .. ": " .. message)
              or ("WIP on " .. branch .. ": " .. headLine)
  local w = repository.writeObject(repo, "commit",
    commitobj.buildCommit(workOid, parents, author, committer, msg))
  refs.updateRef(store, stashRef, w, { msg = msg, forceLog = true })

  -- Put the working tree back.  Untracked files go here and nowhere else.
  for _, p in ipairs(untrackedPaths) do sys.unlink(repository.workTreePath(repo, p)) end
  if #specs > 0 then
    -- A pathspec restores only what it names, back to HEAD.
    local paths = {}
    for _, e in ipairs(idx.entries) do
      if index.stage(e) == 0 and pathspec.matches(ps, e.path) then paths[#paths + 1] = e.path end
    end
    local extra = {}
    for p in pairs(headMap) do
      if pathspec.matches(ps, p) and not index.find(idx, p) then extra[#extra + 1] = p end
    end
    table.sort(extra)
    util.extend(paths, extra)
    for _, p in ipairs(paths) do
      local v = headMap[p]
      if v then
        worktree.writeWorkingPath(repo, p, v)
        worktree.applyToIndex(repo, idx, p, v)
      else
        worktree.removeWorkingPath(repo, p, worktree.isGitlink(idx, p))
        index.removePath(idx, p)
      end
    end
  else
    worktree.resetWorkTree(repo, idx, headMap)
    worktree.resetIndexTo(repo, idx, headMap)
    worktree.refreshIndex(repo, idx)
    -- git runs a real `reset --hard`, which leaves both of its traces.
    sequencer.writeState(repo, "ORIG_HEAD", oid.hex(head) .. "\n")
    refs.updateRef(store, refs.headRef, head, { msg = "reset: moving to HEAD" })
  end
  index.writeIndex(idx)
  if not quiet then util.echo("Saved working directory and index state " .. msg) end
  return 0
end

---`stash apply`/`pop`: the three-way merge, then restore the index, then
---drop the entry for `pop`.
---@param c Ctx
---@return integer
local function doApply(c, name, drop, quiet)
  local repo = cli.repo(c)
  local idx = index.readIndex(repository.indexPath(repo))
  for _, e in ipairs(idx.entries) do
    failIf(index.stage(e) ~= 0, "cannot apply a stash in the middle of a merge")
  end
  local o, pos = resolveStash(repo, name)
  local st = readEntry(repo, o)

  local ours = trees.writeTree(repo, idx)
  -- "Version stash was based on" where it was made, else "Updated upstream".
  local res = sequencer.mergeIntoWorkTree(repo, idx,
    worktree.flatten(repo, (repository.peelTo(repo, st.base, "tree"))),
    worktree.flatten(repo, ours), worktree.flatten(repo, st.workTree),
    { labelOurs = st.base == ours and "Version stash was based on" or "Updated upstream",
      labelTheirs = "Stashed changes" })
  sequencer.reportMerge(res)

  -- A refused merge changed nothing; git still restores untracked files and
  -- lists `status`, then fails with 128 and keeps the entry
  -- (`builtin/stash.c:do_apply_stash`, `goto restore_untracked`).
  if res.conflicts == 0 and not res.refused then
    -- Back to the version the index held, and with no stat data: the file
    -- on disk is the merge's now (index.nim's racy-clean note).  A path the
    -- index did not have stays staged.
    local before = worktree.flatten(repo, ours)
    for i, e in ipairs(idx.entries) do
      local v = before[e.path]
      if v then
        local n = index.newEntry(e.path, v.mode, v.oid)
        n.flags, n.extFlags = e.flags, e.extFlags
        idx.entries[i] = n
      end
    end
  end
  if not oid.isNull(st.untracked) then
    for p, v in pairs(worktree.flatten(repo, st.untracked)) do
      worktree.writeWorkingPath(repo, p, v)
    end
  end
  index.writeIndex(idx)

  if res.conflicts == 0 and not res.refused and drop and pos >= 0 then dropEntry(repo, pos) end
  if not quiet then
    -- git reports by running `status`, conflict or not.
    local s = status.computeStatus(repo, index.readIndex(repository.indexPath(repo)),
                                   pathspec.parsePathspec({}, repo.prefix), "normal")
    io.stdout:write(status.longStatus(s, "normal",
      config.getBool(repo.cfg, "status.relativePaths", true) and repo.prefix or ""))
    io.stdout:flush()
  end
  if res.conflicts > 0 or res.refused then
    -- Not dropped: the entry is the only copy of what did not apply.
    if drop then util.echo("The stash entry is kept in case you need it again.") end
    return res.refused and 128 or 1
  end
  if drop and pos >= 0 then
    util.echo("Dropped " .. (name ~= "" and name or stashRef .. "@{0}") .. " (" .. oid.hex(o) .. ")")
  end
  return 0
end

local synopsis = "[push] [-u] [-q] [-m <message>] [--] [<pathspec>…]\nlist\n(pop|apply|drop) [<stash>]\nclear"
local options = {
  cli.opt { "-u|--include-untracked", help = "stash untracked files as well" },
  cli.opt { "-q|--quiet", help = "say nothing" },
  cli.opt { "-m|--message", "value", arg = "<message>", help = "the stash's description" },
  cli.opt { "--no-include-untracked", "refused",
            help = "untracked files stay in the working tree unless -u says otherwise" },
  cli.opt { "-k|--keep-index|--no-keep-index", "refused", help = "docs/minimize.md §3.5" },
  cli.opt { "-p|--patch|-S|--staged|-a|--all|--only-untracked|--index|--label-ours|" ..
            "--label-theirs|--label-base|--print|--to-ref|--pathspec-from-file|--pathspec-file-nul",
            "refused", help = "docs/08" },
}

local subVerbs = { push = true, list = true, show = true, pop = true, apply = true,
                   drop = true, clear = true }

---Entry point: parse, find the sub-verb, dispatch.
---@param c Ctx
---@param argv string[]
---@return integer
function M.cmdStash(c, argv)
  local o = cli.parse(options, argv, "stash", synopsis)
  local includeUntracked, quiet = o:has("include-untracked"), o:has("quiet")
  local message = o:val("message")
  -- The sub-verb is the first positional, unless it came after `--`.
  local sub = ""
  local rest = { unpack(o.args) }
  if #rest > 0 and o.dashDashAt ~= 0 and subVerbs[rest[1]] then sub = table.remove(rest, 1) end
  local repo = cli.repo(c)
  failIf(repo.workTree == "", "stash is not possible in a bare repository")
  if sub == "" then sub = "push" end

  local store = repository.refs(repo)
  if sub == "push" then
    return doPush(c, message, includeUntracked, quiet, rest)
  elseif sub == "clear" then
    if refs.found(refs.readRef(store, stashRef)) then
      refs.deleteRef(store, stashRef)
      sys.unlink(refs.reflogPath(store, stashRef))
    end
    return 0
  elseif sub == "list" then
    -- `stash@{n}: <message>`, as `%gd: %gs` would format the reflog.
    local log = revision.readReflog(store, stashRef)
    for i = #log, 1, -1 do util.echo("stash@{" .. (#log - i) .. "}: " .. log[i].message) end
    return 0
  elseif sub == "show" then
    util.fail("gittle stash show is not supported; use 'gittle diff stash@{0}^ stash@{0}'")
  elseif sub == "drop" then
    local name = rest[1] or ""
    local o2, pos = resolveStash(repo, name)
    failIf(pos < 0, "'" .. name .. "' is not a stash reference")
    dropEntry(repo, pos)
    util.echo("Dropped " .. (name ~= "" and name or stashRef .. "@{0}") .. " (" .. oid.hex(o2) .. ")")
    return 0
  elseif sub == "pop" or sub == "apply" then
    return doApply(c, rest[1] or "", sub == "pop", quiet)
  end
  util.fail("unknown subcommand '" .. sub .. "'\n" .. o.use)
  return 1
end

return M
