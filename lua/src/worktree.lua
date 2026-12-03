-- Changing tracked files: the two-way update.
--
-- `checkout`, `switch`, `restore` and `reset --hard` overwrite files somebody
-- may be editing.  git's `unpack-trees.c` is mostly the n-way merge; this is
-- the **two-way** case, `unpack-trees.c:twoway_merge`, one rule per path over
-- *current* (the index), *old* (HEAD's tree) and *new* (the target):
--
-- | current | old | new | what happens |
-- |---|---|---|---|
-- | absent | — | present | take new (refuse if an untracked file is there) |
-- | absent | present | absent | nothing to do |
-- | present | — | absent, old absent | keep: the path is not in this move |
-- | present | any | new == old | keep: this move does not touch the path |
-- | present | any | current == new | keep: already there |
-- | present | old, current == old | absent | delete |
-- | present | old, current == old | new | take new |
-- | present | anything else | | **refuse** |
--
-- The walk happens twice -- decide, then apply only if nothing was refused --
-- because a checkout that wrote half the files before finding a conflict is
-- worse than one that refused.  `force` skips both checks (staged, modified).
--
-- Lua shapes: a `Version` is `{mode =, oid =}` with mode 0 meaning absent
-- (compare with `M.sameVersion`, not `==`); a `TreeMap` is a plain table from
-- path to Version; a `Plan` is a table of five sorted path arrays.

local ffi, sys, util, oidm = require "ffi", require "sys", require "util", require "oid"
local objects, index, pathspec = require "objects", require "index", require "pathspec"
local trees, dir, pathm = require "trees", require "dir", require "path"

local M = {}

---@class Version
---@field mode integer   0 means "not in this tree"
---@field oid Oid

---@alias TreeMap table<string, Version>

---@class Plan
---@field take string[]       paths to write from the new tree
---@field remove string[]     paths to delete
---@field modified string[]   working-tree changes that would be lost
---@field staged string[]     index changes that would be lost
---@field untracked string[]  untracked files that would be lost

---The absent version.  Shared: never mutate it.
---@type Version
M.noVersion = { mode = 0, oid = oidm.null }
local noVersion = M.noVersion

local function exists(v) return v.mode ~= 0 end

---Nim's `==` on two Versions.
---@param a Version
---@param b Version
function M.sameVersion(a, b) return a.mode == b.mode and a.oid == b.oid end
local sameVersion = M.sameVersion

local function repository() return require "repository" end

---Every blob (and gitlink) in a tree, by full path.  Directories are not
---entries: neither the index nor the update has a notion of one.
---@param repo Repository
---@param tree Oid
---@return TreeMap
function M.flatten(repo, tree)
  local result = {}
  if oidm.isNull(tree) then return result end
  for e in trees.walkTree(repo, tree) do
    if objects.modeType(e.mode) ~= "tree" then
      result[e.name] = { mode = objects.canonMode(e.mode), oid = e.oid }
    end
  end
  return result
end

---What the index holds for a path at stage 0, or the absent version.
---@param idx Index
---@param p string
---@return Version
function M.versionOf(idx, p)
  local k = index.find(idx, p)
  if not k then return noVersion end
  local e = idx.entries[k]
  return { mode = objects.canonMode(e.mode), oid = e.oid }
end

---Is the working file what the index says?  The stat cache almost always
---answers; a racily-clean entry (size 0) falls through to the content.
---@param repo Repository
---@param idx Index
---@param p string
---@return boolean
function M.workingMatches(repo, idx, p)
  local k = index.find(idx, p)
  if not k then return false end
  local full = repository().workTreePath(repo, p)
  local st = index.statPath(full)
  if not st then return false end
  local e = idx.entries[k]
  if index.statMatches(e, st) and e.size ~= 0 then return true end
  if index.modeForFile(st) ~= objects.canonMode(e.mode) then return false end
  return objects.hash("blob", index.readWorkingFile(full, st)) == e.oid
end

---Is this path already exactly `v`, in both the index and the working tree?
---Rewriting identical bytes would reset the mtime and miscount updates.
---@param repo Repository
---@param idx Index
---@param p string
---@param v Version
---@return boolean
function M.upToDate(repo, idx, p, v)
  local k = index.find(idx, p)
  if not k then return false end
  local e = idx.entries[k]
  return e.oid == v.oid and objects.canonMode(e.mode) == v.mode and
    M.workingMatches(repo, idx, p)
end

---Decide, and only decide.  Nothing on disk changes here.
---@param repo Repository
---@param idx Index
---@param oldTree TreeMap
---@param newTree TreeMap
---@param force boolean
---@return Plan
function M.planTwoWay(repo, idx, oldTree, newTree, force)
  local plan = { take = {}, remove = {}, modified = {}, staged = {}, untracked = {} }
  local paths = {}
  for p in pairs(oldTree) do paths[p] = true end
  for p in pairs(newTree) do paths[p] = true end
  for _, e in ipairs(idx.entries) do
    if index.stage(e) == 0 then paths[e.path] = true end
  end
  local function add(list, p) list[#list + 1] = p end

  for p in pairs(paths) do
    local old = oldTree[p] or noVersion
    local new = newTree[p] or noVersion
    local cur = M.versionOf(idx, p)
    if not exists(cur) then
      if exists(new) then
        -- New to us: a file already there is somebody's untracked work.
        if not force and sys.fileExists(repository().workTreePath(repo, p)) then
          add(plan.untracked, p)
        else
          add(plan.take, p)
        end
      end
    elseif sameVersion(old, new) or sameVersion(cur, new) then
      -- untouched by this move, or already what we are moving to
    elseif not sameVersion(cur, old) and not force then
      add(plan.staged, p)
    elseif not force and not M.workingMatches(repo, idx, p) then
      add(plan.modified, p)
    elseif exists(new) then
      add(plan.take, p)
    else
      add(plan.remove, p)
    end
  end
  -- distinct paths, so an unstable sort is fine
  table.sort(plan.take); table.sort(plan.remove); table.sort(plan.modified)
  table.sort(plan.staged); table.sort(plan.untracked)
  return plan
end

---Is the index's entry for `p` -- at any stage -- a gitlink?  What
---`removeWorkingPath` needs to know, asked before the entry is dropped.
---@param idx Index
---@param p string
---@return boolean
function M.isGitlink(idx, p)
  for stage = 0, 3 do
    local i = index.find(idx, p, stage)
    if i then return idx.entries[i].mode == objects.modeGitlink end
  end
  return false
end

---Delete a tracked path and any directory it leaves empty, so the next
---`status` does not report an empty directory that is in no tree.  Never
---recursive: `entry.c:remove_or_warn` is an `rmdir` for a gitlink and an
---`unlink` for anything else, so a checked-out submodule, or a tracked file
---replaced by a directory of someone's files, stays -- with git's warning
---(`wrapper.c:warn_if_unremovable`) and nothing pruned.  Already gone is not
---a failure.  Returns whether the path is gone; with `warn == false` the
---caller reports a failure itself, and `ffi.errno()` is left as it was.
---@param repo Repository
---@param p string
---@param gitlink? boolean
---@param warn? boolean  default true
---@return boolean
function M.removeWorkingPath(repo, p, gitlink, warn)
  local full = repository().workTreePath(repo, p)
  if gitlink then
    if not sys.rmdir(full) and ffi.errno() ~= sys.ENOENT then
      if warn ~= false then
        util.warn("warning: unable to rmdir '" .. p .. "': " .. sys.strerror())
      end
      return false
    end
  elseif not sys.unlink(full) then
    if warn ~= false then
      util.warn("warning: unable to unlink '" .. p .. "': " .. sys.strerror())
    end
    return false
  end
  local d = pathm.parentDir(p)
  while #d > 0 do
    local dfull = repository().workTreePath(repo, d)
    local names = sys.listDir(dfull)
    if #names > 0 then break end
    if not sys.rmdir(dfull) and sys.lexists(dfull) then break end
    d = pathm.parentDir(d)
  end
  return true
end

---Put one blob into the working tree with its recorded mode.  The old file is
---removed first: it may be a symlink or read-only.  A gitlink becomes an empty
---directory (`entry.c:write_entry`, `case S_IFGITLINK`).
---@param repo Repository
---@param p string
---@param v Version
function M.writeWorkingPath(repo, p, v)
  local full = repository().workTreePath(repo, p)
  sys.mkdirAll(pathm.parentDir(full))
  if objects.modeType(v.mode) == "commit" then
    sys.mkdirAll(full)
    return
  end
  sys.unlink(full)
  local _, data = repository().readObject(repo, v.oid)
  if v.mode == objects.modeSymlink then
    local ok, err = sys.symlink(data, full)
    if not ok then util.fail("cannot create symlink '" .. full .. "': " .. tostring(err)) end
    return
  end
  local ok, err = pcall(sys.writeFile, full, data)
  if not ok then util.fail("cannot write '" .. full .. "': " .. tostring(err)) end
  sys.chmod(full, v.mode == objects.modeExecutable and 493 or 420)   -- 0755 / 0644
end

---Record the file just written, with stat data read back from disk.
---@param repo Repository
---@param idx Index
---@param p string
---@param v Version
function M.applyToIndex(repo, idx, p, v)
  local e = index.newEntry(p, 0, v.oid)
  local st = index.statPath(repository().workTreePath(repo, p))
  if st then index.fillStat(e, st) end
  e.mode = v.mode
  index.addEntry(idx, e)
end

---Do what was decided, and record it in the index.  `toWorkTree = false` is
---`read-tree -m` without `-u`: the index moves, the files stay.
---@param repo Repository
---@param idx Index
---@param plan Plan
---@param newTree TreeMap
---@param toWorkTree? boolean  default true
function M.applyPlan(repo, idx, plan, newTree, toWorkTree)
  if toWorkTree == nil then toWorkTree = true end
  for _, p in ipairs(plan.remove) do
    if toWorkTree then M.removeWorkingPath(repo, p, M.isGitlink(idx, p)) end
    index.removePath(idx, p)
  end
  for _, p in ipairs(plan.take) do
    local v = newTree[p]
    if not toWorkTree then
      index.addEntry(idx, index.newEntry(p, v.mode, v.oid))
    else
      M.writeWorkingPath(repo, p, v)
      M.applyToIndex(repo, idx, p, v)
    end
  end
end

---The refusals, in git's words (`unpack-trees.c:setup_unpack_trees_porcelain`),
---on stderr.  True when anything was refused: an `error:` and status 1.
---@param plan Plan
---@param verb string
---@return boolean
function M.refused(plan, verb)
  local cases = {
    { plan.modified, "Your local changes to the following files would be overwritten by ",
      "Please commit your changes or stash them before" },
    { plan.staged, "Your local changes to the following files would be overwritten by ",
      "Please commit your changes or stash them before" },
    { plan.untracked, "The following untracked working tree files would be overwritten by ",
      "Please move or remove them before" },
  }
  -- "overwritten by checkout" but "before you switch branches".
  local doing = verb == "checkout" and "switch branches" or verb
  local result = false
  for _, c in ipairs(cases) do
    local paths, lost, advice = c[1], c[2], c[3]
    if #paths > 0 then
      result = true
      io.stderr:write("error: " .. lost .. verb .. ":\n\t" .. table.concat(paths, "\n\t") ..
                      "\n" .. advice .. " you " .. doing .. ".\nAborting\n")
    end
  end
  return result
end

---Every path where the index is not `tree`, sorted: what is staged, when
---`tree` is HEAD's.  An unmerged path counts once.  What `merge`,
---`cherry-pick` and `revert` ask before they start
---(`read-cache.c:repo_index_has_changes`, `sequencer.c:do_pick_commit`): the
---merge builds its result in the index, so anything staged there would be
---overwritten, or folded into the commit.
---@param idx Index
---@param tree TreeMap
---@return string[]
function M.stagedChanges(idx, tree)
  local seen, out = {}, {}
  for _, e in ipairs(idx.entries) do
    if not seen[e.path] then
      local v = tree[e.path]
      if index.stage(e) ~= 0 or not v or
         not sameVersion(v, { mode = objects.canonMode(e.mode), oid = e.oid }) then
        seen[e.path] = true
        out[#out + 1] = e.path
      end
    end
  end
  for p in pairs(tree) do
    if not seen[p] and not index.isTracked(idx, p) then out[#out + 1] = p end
  end
  table.sort(out)
  return out
end

---`rebase` and `pull --rebase` refuse to start with anything uncommitted,
---staged or not (`wt-status.c:require_clean_work_tree`, the same two errors
---and hint).  Returns whether it refused.  Untracked files and gitlinks do
---not count (`ignore_submodules`).
---@param repo Repository
---@param idx Index
---@param head TreeMap
---@param action string
---@return boolean
function M.requireCleanWorkTree(repo, idx, head, action)
  local unstaged = false
  for _, e in ipairs(idx.entries) do
    if e.mode ~= objects.modeGitlink and
       (index.stage(e) ~= 0 or not M.workingMatches(repo, idx, e.path)) then
      unstaged = true
      break
    end
  end
  if unstaged then
    io.stderr:write("error: cannot " .. action .. ": You have unstaged changes.\n")
  end
  local staged = false
  for _, p in ipairs(M.stagedChanges(idx, head)) do
    if M.versionOf(idx, p).mode ~= objects.modeGitlink and
       (head[p] or noVersion).mode ~= objects.modeGitlink then
      staged = true
      break
    end
  end
  if staged then
    io.stderr:write(unstaged and "error: additionally, your index contains uncommitted changes.\n"
                    or "error: cannot " .. action .. ": Your index contains uncommitted changes.\n")
  end
  if unstaged or staged then io.stderr:write("error: Please commit or stash them.\n") end
  return unstaged or staged
end

---`restore` and `checkout -- <paths>`: replace some paths from a source.  The
---user named them, so overwriting is the request.  Returns `matched` (did the
---pathspec find anything) and `written` (the "Updated N paths" count);
---`skipUnchanged` skips files already matching (`checkout_entry`).
---@param repo Repository
---@param idx Index
---@param source TreeMap
---@param ps Pathspec
---@param toWorktree boolean
---@param toIndex boolean
---@param skipUnchanged? boolean
---@return integer matched, integer written
function M.checkoutPaths(repo, idx, source, ps, toWorktree, toIndex, skipUnchanged)
  local matched, written = 0, 0
  for p, v in pairs(source) do
    if pathspec.matches(ps, p) and objects.modeType(v.mode) ~= "commit" then
      matched = matched + 1
      if not (skipUnchanged and M.upToDate(repo, idx, p, v)) then
        if toIndex then M.applyToIndex(repo, idx, p, v) end
        if toWorktree then
          M.writeWorkingPath(repo, p, v)
          -- The file's stat changed; refresh its entry even for worktree-only.
          if index.find(idx, p) then M.applyToIndex(repo, idx, p, M.versionOf(idx, p)) end
        end
        written = written + 1
      end
    end
  end
  return matched, written
end

---Fill in stat data for every entry whose file still matches, and return the
---paths where it does not -- `reset`'s "Unstaged changes after reset:"
---(`read-cache.c:refresh_index`).
---@param repo Repository
---@param idx Index
---@return string[]
function M.refreshIndex(repo, idx)
  local result = {}
  local r = repository()
  for _, e in ipairs(idx.entries) do
    if index.stage(e) == 0 then
      local full = r.workTreePath(repo, e.path)
      local st = index.statPath(full)
      if not st then
        result[#result + 1] = e.path
      elseif index.statMatches(e, st) and e.size ~= 0 then
        -- unchanged
      elseif index.modeForFile(st) ~= objects.canonMode(e.mode) then
        result[#result + 1] = e.path
      else
        -- The stat says nothing; the size rules out the easy no first.
        local _, size = r.objectInfo(repo, e.oid)
        if st.size ~= size then
          result[#result + 1] = e.path
        elseif objects.hash("blob", index.readWorkingFile(full, st)) == e.oid then
          index.fillStat(e, st)
        else
          result[#result + 1] = e.path
        end
      end
    end
  end
  return result
end

---Bring `dst` up to the working tree for every tracked path in `src` the
---pathspec reaches, recording vanished files as removed.  Untracked files are
---never touched (`commit -a`, `stash`).  True when something changed.
---@param repo Repository
---@param src Index
---@param dst Index
---@param ps Pathspec
---@return boolean
function M.restageTracked(repo, src, dst, ps)
  local paths = {}
  for _, e in ipairs(src.entries) do
    if index.stage(e) == 0 and pathspec.matches(ps, e.path) then paths[#paths + 1] = e.path end
  end
  local result = false
  for _, p in ipairs(paths) do
    local before = M.versionOf(dst, p).oid
    if not dir.stageWorkingPath(repo, dst, p) then
      index.removePath(dst, p)
      result = true
    elseif M.versionOf(dst, p).oid ~= before then
      result = true
    end
  end
  return result
end

---Replace the index with a tree, carrying over the stat data of every entry
---that did not change, so `refreshIndex` need not re-read everything.
---@param repo Repository
---@param idx Index
---@param tree TreeMap
function M.resetIndexTo(repo, idx, tree)
  local old = {}
  for _, e in ipairs(idx.entries) do
    if index.stage(e) == 0 then old[e.path] = e end
  end
  -- Nim added one entry at a time with a sort each; the paths are distinct,
  -- so building the array and sorting once gives the same index.
  local entries = {}
  for p, v in pairs(tree) do
    local o = old[p]
    local e
    if o and o.oid == v.oid and objects.canonMode(o.mode) == v.mode then
      e = index.copyEntry(o)
      e.mode = v.mode
    else
      e = index.newEntry(p, v.mode, v.oid)
    end
    entries[#entries + 1] = e
  end
  util.sortStable(entries, index.entryLess)
  idx.entries = entries
end

---`reset --hard`: make the working tree the tree, whatever is in the way --
---git's `oneway_merge`.  Every stage counts as tracked: a path a conflict
---added has stages 1 and 3 and no stage 0.
---@param repo Repository
---@param idx Index
---@param tree TreeMap
function M.resetWorkTree(repo, idx, tree)
  local r = repository()
  local known = {}
  for _, e in ipairs(idx.entries) do
    if #known == 0 or known[#known] ~= e.path then known[#known + 1] = e.path end
  end
  for _, p in ipairs(known) do
    if tree[p] == nil then M.removeWorkingPath(repo, p, M.isGitlink(idx, p)) end
  end
  for p, v in pairs(tree) do
    if objects.modeType(v.mode) == "commit" then
      sys.mkdirAll(r.workTreePath(repo, p))
    else
      local skip = false
      local k = index.find(idx, p)
      if k then
        local e = idx.entries[k]
        if e.oid == v.oid and objects.canonMode(e.mode) == v.mode then
          local st = index.statPath(r.workTreePath(repo, p))
          skip = st ~= nil and index.statMatches(e, st) and e.size ~= 0
        end
      end
      if not skip then M.writeWorkingPath(repo, p, v) end
    end
  end
end

return M
