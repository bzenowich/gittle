-- The structural merge: three trees in, one index out.
--
-- `mergefile` merges the *contents* of one path; this decides, for every
-- path in the three trees, whether a content merge is even the question.
-- It is the engine behind `merge`, `cherry-pick`, `revert`, `rebase` and
-- `stash apply`, which differ only in which three trees they hand it.
--
-- With *base*, *ours*, *theirs* each a Version (mode 0 = absent):
--
-- | ours == theirs | take it |
-- | base == ours | take theirs |
-- | base == theirs | take ours |
-- | both changed, both regular files | merge the contents |
-- | one deleted, the other changed | modify/delete conflict |
-- | the sides disagree about the type | distinct-types conflict |
--
-- A conflicted path is three index entries at stages 1-3; the marked file
-- in the working tree is a convenience, the index is the state.
--
-- Several merge bases are merged with each other, recursively, into a
-- virtual base (`merge-ort.c:merge_ort_internal`).  Cut: rename detection
-- (plan.md §8), submodule merging, `-X ours/theirs`,
-- `--allow-unrelated-histories`.
--
-- Representation: a `TreeMap` is a Lua table path -> Version
-- (`{mode=, oid=}`, as `worktree.flatten` returns); `Merged.stages` is a
-- 1-based array of three Versions, base/ours/theirs, where Nim's was
-- `array[0..2]`.

local index, mergefile, objects = require "index", require "mergefile", require "objects"
local oid, path, repository = require "oid", require "path", require "repository"
local revwalk, trees, util = require "revwalk", require "trees", require "util"
local worktree = require "worktree"

local M = {}

---@class MergeOpts
---@field labelOurs string
---@field labelTheirs string

---@class Merged
---@field path string
---@field origPath string      the tree path, when a D/F conflict moved it ("" otherwise)
---@field clean boolean
---@field version Version      what goes into the working tree and a tree object
---@field stages Version[]     [1] base, [2] ours, [3] theirs; all absent when clean
---@field messages string[]    what to print, in git's words

---@class MergeResult
---@field paths Merged[]       sorted by path
---@field conflicts integer
---@field refused? boolean     not applied: it would have destroyed work

local function absent() return { mode = 0, oid = oid.null } end

---Is there a path on this side at all?
local function exists(v) return v.mode ~= 0 end

---`S_ISREG` -- not "is a blob": a symlink is a blob too.
local function isRegular(v) return v.mode - v.mode % 4096 == 32768 end

---Version equality (Nim's `==` on the object).
local function same(a, b) return a.mode == b.mode and a.oid == b.oid end

---@return Merged
local function newMerged(p, clean, version, stages)
  return { path = p, origPath = "", clean = clean, version = version,
           stages = stages or { absent(), absent(), absent() }, messages = {} }
end

-- One path --------------------------------------------------------------------

---`merge-ort.c:handle_content_merge`: both sides changed a regular file.
local function contentMerge(repo, p, b, o, t, opts)
  local version = { mode = 0, oid = oid.null }
  local res = newMerged(p, true, version, { b, o, t })
  local msgs = res.messages

  -- The mode merges separately and can conflict on its own.
  if o.mode == t.mode or o.mode == b.mode then
    version.mode = t.mode
  else
    version.mode = o.mode
    res.clean = t.mode == b.mode
  end

  if o.oid == t.oid or o.oid == b.oid then
    version.oid = t.oid
  elseif t.oid == b.oid then
    version.oid = o.oid
  else
    -- A base of another type (absent, or a symlink) is treated as empty.
    local baseText = ""
    if isRegular(b) then local _, d = repository.readObject(repo, b.oid); baseText = d end
    local _, ourText = repository.readObject(repo, o.oid)
    local _, theirText = repository.readObject(repo, t.oid)
    if objects.isBinary(baseText) or objects.isBinary(ourText) or
       objects.isBinary(theirText) then
      msgs[#msgs + 1] = "warning: Cannot merge binary files: " .. p ..
                        " (" .. opts.labelOurs .. " vs. " .. opts.labelTheirs .. ")"
      version.oid = o.oid
      res.clean = false
    else
      local text, conflicts = mergefile.mergeText(baseText, ourText, theirText,
                                                  opts.labelOurs, opts.labelTheirs)
      version.oid = repository.writeObject(repo, "blob", text)
      if conflicts > 0 then res.clean = false end
    end
    msgs[#msgs + 1] = "Auto-merging " .. p
  end

  if not res.clean then
    local reason = exists(b) and "content" or "add/add"
    msgs[#msgs + 1] = "CONFLICT (" .. reason .. "): Merge conflict in " .. p
  end
  return res
end

---The rule in the module header, in the order the header states it.
---@return Merged
local function mergePath(repo, p, b, o, t, opts)
  if same(o, t) or same(b, o) or same(b, t) then
    return newMerged(p, true, (same(o, t) or same(b, o)) and t or o)
  end
  if exists(o) and exists(t) and isRegular(o) and isRegular(t) then
    return contentMerge(repo, p, b, o, t, opts)
  end
  local res = newMerged(p, false, o, { b, o, t })
  if exists(o) and exists(t) then
    -- A symlink against a file, or a gitlink against either: keep ours.
    res.messages[1] = "CONFLICT (distinct types): " .. p ..
                      " had different types on each side; kept the " ..
                      opts.labelOurs .. " version."
  else
    -- Modify/delete: the surviving version stays in the tree.
    local ourSide = exists(o)
    res.version = ourSide and o or t
    local modified = ourSide and opts.labelOurs or opts.labelTheirs
    local deleted = ourSide and opts.labelTheirs or opts.labelOurs
    res.messages[1] = "CONFLICT (modify/delete): " .. p .. " deleted in " ..
                      deleted .. " and modified in " .. modified ..
                      ".  Version " .. modified .. " of " .. p .. " left in tree."
  end
  return res
end

-- The whole tree ----------------------------------------------------------------

---`merge-ort.c:unique_path`: `<path>~<branch>`, `_<n>` appended until free;
---`/` in the label is flattened so it does not make a directory.
local function uniquePath(taken, p, label)
  local suffix = label:gsub("/", "_")
  local result = p .. "~" .. suffix
  local n = 0
  while taken[result] do
    n = n + 1
    result = p .. "~" .. suffix .. "_" .. n
  end
  return result
end

---A path that is a file on one side and a directory on the other: the
---directory keeps the name and the file moves to `a~<branch>`
---(`merge-ort.c:process_entry`).
---@param res MergeResult
local function resolveDirFileConflicts(res, ours, opts)
  local dirs, taken = {}, {}
  for _, m in ipairs(res.paths) do
    if exists(m.version) then
      taken[m.path] = true
      local d = path.parentDir(m.path)
      while #d > 0 do
        dirs[d] = true
        d = path.parentDir(d)
      end
    end
  end
  for _, m in ipairs(res.paths) do
    if exists(m.version) and dirs[m.path] then
      -- The side that has it as a file contributed the file.
      local branch = ours[m.path] and opts.labelOurs or opts.labelTheirs
      local moved = uniquePath(taken, m.path, branch)
      taken[moved] = true
      m.messages[#m.messages + 1] = "CONFLICT (file/directory): directory in the " ..
        "way of " .. m.path .. " from " .. branch .. "; moving it to " .. moved ..
        " instead."
      if m.clean then
        m.clean = false
        -- A clean path turned conflicted needs a stage: the side with the file.
        m.stages[branch == opts.labelOurs and 2 or 3] = m.version
      end
      m.origPath = m.path
      m.path = moved
    end
  end
end

---Three flattened trees (path -> Version tables) in, a decision per path out.
---@param repo Repository
---@param base table<string, Version>
---@param ours table<string, Version>
---@param theirs table<string, Version>
---@param opts MergeOpts
---@return MergeResult
function M.mergeTrees(repo, base, ours, theirs, opts)
  local seen, sorted = {}, {}
  for _, t in ipairs({ base, ours, theirs }) do
    for p in pairs(t) do
      if not seen[p] then seen[p] = true; sorted[#sorted + 1] = p end
    end
  end
  table.sort(sorted)

  local res = { paths = {}, conflicts = 0 }
  local none = absent()
  for _, p in ipairs(sorted) do
    res.paths[#res.paths + 1] = mergePath(repo, p, base[p] or none, ours[p] or none,
                                          theirs[p] or none, opts)
  end
  resolveDirFileConflicts(res, ours, opts)
  -- Counted after the D/F pass, which can make a clean path conflicted, and
  -- re-sorted because that pass renames paths.
  for _, m in ipairs(res.paths) do
    if not m.clean then res.conflicts = res.conflicts + 1 end
  end
  util.sortStable(res.paths, function(a, b) return a.path < b.path end)
  return res
end

---Write the decision into the index and the working tree.  A path the merge
---leaves at *ours* is left strictly alone, index and working tree: its
---working copy may hold the user's uncommitted edit, which git keeps
---(`unpack-trees.c:threeway_merge` keeps the current entry when it is the
---result).  The caller has made sure the index *is* ours (`stagedChanges`),
---or chose the index as ours, so the entry needs no rewriting either.
---@param repo Repository
---@param idx Index
---@param res MergeResult
---@param ours table TreeMap
function M.applyMerge(repo, idx, res, ours)
  -- Paths moved aside by a D/F conflict go first: `a` sorts before `a/b`,
  -- and the directory cannot be made while the file is there.
  for _, m in ipairs(res.paths) do
    -- Only when the file is ours, so on disk; theirs leaves our directory.
    if #m.origPath > 0 and index.isTracked(idx, m.origPath) then
      worktree.removeWorkingPath(repo, m.origPath, worktree.isGitlink(idx, m.origPath))
      index.removePath(idx, m.origPath)
    end
  end

  for _, m in ipairs(res.paths) do
    if m.clean and #m.origPath == 0 and
       worktree.sameVersion(m.version, ours[m.path] or worktree.noVersion) then
      -- left at ours: nothing to do
    elseif not exists(m.version) then
      worktree.removeWorkingPath(repo, m.path, worktree.isGitlink(idx, m.path))
      index.removePath(idx, m.path)
    else
      if objects.modeType(m.version.mode) ~= "commit" then   -- a gitlink is another repo
        if not (m.clean and worktree.upToDate(repo, idx, m.path, m.version)) then
          worktree.writeWorkingPath(repo, m.path, m.version)
        end
      end
      if m.clean then
        worktree.applyToIndex(repo, idx, m.path, m.version)
      else
        -- A stage only for a side that has the path (`ls-files -u`).
        local stages = {}
        for s = 1, 3 do
          local v = m.stages[s]
          if exists(v) then
            local e = index.newEntry(m.path, v.mode, v.oid)
            index.setStage(e, s)
            stages[#stages + 1] = e
          end
        end
        index.addUnmerged(idx, stages)
      end
    end
  end
end

---The merge as a tree object; conflicted paths contribute their marked
---content, which is what a virtual merge base carries.
---@return string
local function resultTree(repo, res)
  local idx = index.newIndex("", 2)
  for _, m in ipairs(res.paths) do
    if exists(m.version) then
      index.addEntry(idx, index.newEntry(m.path, m.version.mode, m.version.oid))
    end
  end
  return trees.writeTree(repo, idx)
end

---The merge as a flat path map: what the working tree is about to become.
---@param res MergeResult
---@return table<string, Version>
function M.resultTreeMap(res)
  local t = {}
  for _, m in ipairs(res.paths) do
    if exists(m.version) then t[m.path] = m.version end
  end
  return t
end

---The tree two commits should be merged against: the merge base's, or with
---several bases, their pairwise merge (`merge-ort.c:merge_ort_internal`).
---For a third base and beyond git folds against a virtual commit; gittle
---uses the last real base instead (recorded, not built).
---@param repo Repository
---@param ours string
---@param theirs string
---@return string
function M.virtualBase(repo, ours, theirs)
  local found = revwalk.mergeBases(repo, ours, { theirs })
  util.failIf(#found == 0, "refusing to merge unrelated histories")
  local bases = {}
  for i = #found, 1, -1 do bases[#bases + 1] = found[i] end   -- youngest last

  local result = (repository.peelTo(repo, bases[1], "tree"))
  local prev = bases[1]
  for k = 2, #bases do
    local inner = M.mergeTrees(repo,
      worktree.flatten(repo, M.virtualBase(repo, prev, bases[k])),
      worktree.flatten(repo, result),
      worktree.flatten(repo, (repository.peelTo(repo, bases[k], "tree"))),
      { labelOurs = "Temporary merge branch 1", labelTheirs = "Temporary merge branch 2" })
    result = resultTree(repo, inner)
    prev = bases[k]
  end
  return result
end

return M
