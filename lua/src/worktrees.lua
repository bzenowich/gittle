-- Linked working trees: one repository, several checkouts -- read, not made.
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
--
-- History (objects, refs/heads, refs/tags) is shared; a checkout (HEAD, the
-- index, in-progress markers, logs/HEAD) is per worktree -- a split already
-- built into `refs.isPerWorktreeRef` and `Repository.commonDir`, which is how
-- gittle *runs* inside a linked worktree.
--
-- gittle no longer *makes* them: the `worktree` command was cut in the third
-- minimisation pass (docs/minimize-3.md), and a second checkout is a second
-- `clone file://`.  But git makes them -- so do the tools that drive git --
-- and a repository gittle works in may have several.
--
-- The invariant: **a branch is checked out in at most one worktree.**
-- `checkedOutAt` is asked by `checkout` and `switch`, and by `branch -d` and
-- `branch -f` -- one question, asked wherever a branch could move under
-- another worktree.

local sys, path, str = require "sys", require "path", require "str"
local util, config = require "util", require "config"
local sub = string.sub

local M = {}

---The branch some worktree's HEAD names, or "" when it is detached.
local function headRefIn(gitDir)
  local text = str.strip(util.readIfExists(path.join(gitDir, "HEAD")))
  if str.startsWith(text, "ref:") then return str.strip(sub(text, 5)) end
  return ""
end

---Which worktree has this branch checked out, or "" -- the current one
---included (`branch.c:branch_checked_out`).
---
---The main worktree first, then the linked ones in directory order -- the
---order does not matter, since at most one can match.  A bare repository's
---HEAD names no checkout, and a linked worktree's path is its `gitdir` file
---less the trailing `/.git` (`worktree.c:get_worktrees`).
---@param repo Repository
---@param refName string
---@return string
function M.checkedOutAt(repo, refName)
  if not config.getBool(repo.cfg, "core.bare", false) and
     headRefIn(repo.commonDir) == refName then
    local p = path.absNorm(repo.commonDir)
    if str.endsWith(p, "/.git") then p = sub(p, 1, #p - 5) end
    return p
  end
  local wdir = path.join(repo.commonDir, "worktrees")
  local names, kinds = sys.listDir(wdir)
  for i, n in ipairs(names) do
    local dir = path.join(wdir, n)
    local isDir = kinds[i] == "dir" or (kinds[i] == "link" and sys.dirExists(dir))
    if isDir and headRefIn(dir) == refName then
      local target = str.strip(util.readIfExists(path.join(dir, "gitdir")))
      if target ~= "" then
        if not path.isAbsolute(target) then target = path.normalize(path.join(dir, target)) end
        if str.endsWith(target, "/.git") then target = sub(target, 1, #target - 5) end
        return target
      end
    end
  end
  return ""
end

return M
