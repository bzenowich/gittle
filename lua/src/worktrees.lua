-- Linked working trees: one repository, several checkouts.
--
-- A linked worktree is two directories that point at each other.  Under the
-- repository, one administrative directory per worktree:
--
--     .git/worktrees/<id>/
--         gitdir      /abs/path/to/<worktree>/.git   (and a newline)
--         commondir   ../..
--         HEAD        ref: refs/heads/topic
--         index, refs/, logs/HEAD, locked (while being made)
--
-- and in the worktree a `.git` *file*: `gitdir: /abs/.git/worktrees/<id>`.
-- `<id>` is a label only; `move` does not change it.
--
-- History (objects, refs/heads, refs/tags) is shared; a checkout (HEAD, the
-- index, in-progress markers, logs/HEAD) is per worktree -- a split already
-- built into `refs.isPerWorktreeRef` and `Repository.commonDir`.  This module
-- creates, lists and removes them.
--
-- The invariant: **a branch is checked out in at most one worktree.**
-- `checkedOutAt` is asked by `worktree add`, `checkout`, `switch` and
-- `branch`.
--
-- Lua shapes: a `Worktree` is a table with the Nim fields; `readHeadFile`
-- returns `refName, oid`.

local sys, oidm, path, str = require "sys", require "oid", require "path", require "str"
local util, config, refs = require "util", require "config", require "refs"
local repository = require "repository"
local sub = string.sub

local M = {}

---@class Worktree
---@field path string        absolute; for a bare main worktree, the repository
---@field id string          the directory under `worktrees/`; "" for the main one
---@field gitDir string      where its HEAD, index and reflogs live
---@field isMain boolean
---@field isBare boolean
---@field headRef string     the branch HEAD names; "" when detached
---@field headOid Oid
---@field locked boolean
---@field lockReason string

---@return Worktree
local function newWorktree()
  return { path = "", id = "", gitDir = "", isMain = false, isBare = false, headRef = "",
           headOid = oidm.null, locked = false, lockReason = "" }
end

---`<commonDir>/worktrees`.
---@param repo Repository
---@return string
function M.worktreesDir(repo) return path.join(repo.commonDir, "worktrees") end

---A linked worktree's admin directory.
---@param repo Repository
---@param id string
---@return string
function M.adminDir(repo, id) return path.join(M.worktreesDir(repo), id) end

---The repository's own working tree, from the common directory -- inside a
---linked worktree `repo.workTree` is the linked one
---(`worktree.c:get_main_worktree`).
---@param repo Repository
---@return string
function M.mainWorkTree(repo)
  local p = path.absNorm(repo.commonDir)
  if str.endsWith(p, "/.git") then p = sub(p, 1, #p - 5) end
  return p
end

---HEAD as some worktree has it.  A symbolic HEAD is resolved through the
---shared store, so an unborn branch comes back named with a null ID.
---@param repo Repository
---@param gitDir string
---@return string refName, Oid oid
function M.readHeadFile(repo, gitDir)
  local p = path.join(gitDir, "HEAD")
  if not sys.fileExists(p) then return "", oidm.null end
  local text = str.strip(util.readWholeFile(p))
  if str.startsWith(text, "ref:") then
    local name = str.strip(sub(text, 5))
    local r = refs.readRef(repository.refs(repo), name)
    if r.name ~= "" and r.symTarget == "" then return name, r.oid end
    return name, oidm.null
  end
  return "", oidm.tryParse(text) or oidm.null
end

---The subdirectories of `worktrees/` (following links), by name.
local function adminIds(repo, dirsOnly)
  local names, kinds = sys.listDir(M.worktreesDir(repo))
  local out = {}
  for i, n in ipairs(names) do
    if not dirsOnly or kinds[i] == "dir" or
       (kinds[i] == "link" and sys.dirExists(M.adminDir(repo, n))) then
      out[#out + 1] = n
    end
  end
  return out
end

---The main worktree first, then the linked ones sorted by path (git's
---order, and `worktree list`'s).
---@param repo Repository
---@return Worktree[]
function M.allWorktrees(repo)
  local main = newWorktree()
  main.path, main.isMain, main.gitDir = M.mainWorkTree(repo), true, repo.commonDir
  main.isBare = config.getBool(repo.cfg, "core.bare", false)
  if main.isBare then main.path = path.absNorm(repo.commonDir) end
  main.headRef, main.headOid = M.readHeadFile(repo, main.gitDir)
  local result = { main }

  local linked = {}
  for _, id in ipairs(adminIds(repo, true)) do
    local dir = M.adminDir(repo, id)
    local gitdirFile = path.join(dir, "gitdir")
    if sys.fileExists(gitdirFile) then
      local w = newWorktree()
      w.id, w.gitDir = id, dir
      local target = str.strip(util.readWholeFile(gitdirFile))
      if not path.isAbsolute(target) then target = path.normalize(path.join(dir, target)) end
      if str.endsWith(target, "/.git") then target = sub(target, 1, #target - 5) end
      w.path = target
      local lockFile = path.join(dir, "locked")
      if sys.fileExists(lockFile) then
        w.locked = true
        w.lockReason = str.strip(util.readWholeFile(lockFile))
      end
      w.headRef, w.headOid = M.readHeadFile(repo, dir)
      linked[#linked + 1] = w
    end
  end
  util.sortStable(linked, function(a, b) return a.path < b.path end)
  return util.extend(result, linked)
end

---Which worktree has this branch checked out, or "" -- the current one
---included (`branch.c:branch_checked_out`).
---@param repo Repository
---@param refName string
---@return string
function M.checkedOutAt(repo, refName)
  for _, w in ipairs(M.allWorktrees(repo)) do
    if not w.isBare and w.headRef == refName then return w.path end
  end
  return ""
end

-- -- pruning ---------------------------------------------------------------------

---Why this admin directory should go, or "" to keep it
---(`worktree.c:should_prune_worktree`, without `--expire`).
---@param repo Repository
---@param id string
---@return string
function M.pruneReason(repo, id)
  local dir = M.adminDir(repo, id)
  if not sys.dirExists(dir) then return "not a valid directory" end
  if sys.fileExists(path.join(dir, "locked")) then return "" end
  local gitdirFile = path.join(dir, "gitdir")
  if not sys.fileExists(gitdirFile) then return "gitdir file does not exist" end
  local target = str.strip(util.readWholeFile(gitdirFile))
  if target == "" then return "invalid gitdir file" end
  if not path.isAbsolute(target) then target = path.normalize(path.join(dir, target)) end
  if not sys.fileExists(target) and not sys.dirExists(target) then
    return "gitdir file points to non-existent location"
  end
  return ""
end

---Delete a linked worktree's admin directory.
---@param repo Repository
---@param id string
function M.removeAdminDir(repo, id)
  local dir = M.adminDir(repo, id)
  sys.removeAll(dir)
  if sys.lexists(dir) then util.fail("failed to delete '" .. dir .. "'") end
end

---Drop the admin directories of worktrees that are gone (`gc` runs this too).
---@param repo Repository
---@param dryRun boolean
---@param verbose boolean
function M.pruneWorktrees(repo, dryRun, verbose)
  local ids = adminIds(repo, false)
  table.sort(ids)
  for _, id in ipairs(ids) do
    local why = M.pruneReason(repo, id)
    if why ~= "" then
      if dryRun or verbose then
        io.stderr:write("Removing worktrees/" .. id .. ": " .. why .. "\n")
      end
      if not dryRun then M.removeAdminDir(repo, id) end
    end
  end
  local wdir = M.worktreesDir(repo)
  if dryRun or not sys.dirExists(wdir) then return end
  if #sys.listDir(wdir) > 0 then return end   -- not empty; leave it
  sys.rmdir(wdir)
end

return M
