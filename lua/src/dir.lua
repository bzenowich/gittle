-- Walking the working tree: what is here that the index does not know about.
--
-- The judgement lives here: a directory of build output must not be walked,
-- `.git` must never be entered, and a directory containing a repository of
-- its own is reported as one untracked `name/` and never descended into
-- (submodules are cut; `add` is where staging one is refused).
--
-- **Pruning is not an optimisation**: skipping an ignored directory is what
-- makes `!ignored/keep.txt` do nothing, the documented behavior.  Skipping a
-- directory a pathspec cannot reach *is* only an optimisation, and
-- `pathspec.mightMatchDir` errs toward walking.
--
-- git's `dir.c` is mostly the untracked cache and fsmonitor -- accelerators,
-- discarded by R3.
--
-- Lua shapes: `WalkWant` is a set table, `{untracked = true, ignored = true}`.
-- `sys.listDir`'s kinds come from `d_type` (an `lstat` fallback), so "dir"
-- already means "a directory and not a symlink to one" with no extra stat.

local sys, index, ignore = require "sys", require "index", require "ignore"
local pathspec, pathm = require "pathspec", require "path"

local M = {}

---@alias WalkWant {untracked: boolean?, ignored: boolean?}

local defaultWant = { untracked = true }

---Every working-tree path matching `ps` that the index does not have, sorted
---by path bytes (which a depth-first walk does not produce: `a.txt` sorts
---before `a/b`).  A nested repository is reported as `name/`.
---@param repo Repository
---@param idx Index
---@param ig Ignore?
---@param ps Pathspec
---@param want? WalkWant  default `{untracked = true}`
---@return string[]
function M.walkWorkTree(repo, idx, ig, ps, want)
  want = want or defaultWant
  local result = {}
  if #repo.workTree == 0 then return result end
  local isIgnored, matches, mightMatchDir, isTracked =
    ignore.isIgnored, pathspec.matches, pathspec.mightMatchDir, index.isTracked
  local stack = { "" }        -- root-relative directories, "" or ending in '/'
  while #stack > 0 do
    local dir = table.remove(stack)
    local names, kinds = sys.listDir(pathm.join(repo.workTree, dir))
    local kindOf = {}
    for i = 1, #names do kindOf[names[i]] = kinds[i] end
    table.sort(names)                      -- names in a directory are distinct

    for _, name in ipairs(names) do
      if not (#dir == 0 and name == ".git") then
        local rel = dir .. name
        local full = pathm.join(repo.workTree, rel)
        if kindOf[name] == "dir" then
          local dotgit = full .. "/.git"
          if sys.fileExists(dotgit) or sys.dirExists(dotgit) then
            -- Another repository: `?? name/`, never entered.
            if not isIgnored(ig, rel, true) and matches(ps, rel) then
              result[#result + 1] = rel .. "/"
            end
          else
            -- An ignored directory is entered only when ignored paths are
            -- what was asked for.
            local ignored = isIgnored(ig, rel, true)
            if not (ignored and not want.ignored) and mightMatchDir(ps, rel) then
              stack[#stack + 1] = rel .. "/"
            end
          end
        elseif not isTracked(idx, rel) then  -- tracked: ignore rules do not apply
          local ignored = isIgnored(ig, rel, false)
          if not ((ignored and not want.ignored) or (not ignored and not want.untracked))
             and matches(ps, rel) then
            result[#result + 1] = rel
          end
        end
      end
    end
  end
  table.sort(result)                       -- distinct paths
  return result
end

---For a path named outright rather than found by walking.  A tracked path is
---never ignored, whatever the rules say.
---@param repo Repository
---@param idx Index
---@param ig Ignore?
---@param p string
---@return boolean
function M.pathIsIgnored(repo, idx, ig, p)
  if index.isTracked(idx, p) then return false end
  local repository = require "repository"
  return ignore.isIgnored(ig, p, sys.dirExists(repository.workTreePath(repo, p)))
end

---Stage the working-tree file at `p`; false when it is not there.  An entry
---whose stat still matches is left completely alone -- that is what makes
---`add .` cost an `lstat` per file rather than a read and a SHA-1.
---@param repo Repository
---@param idx Index
---@param p string
---@return boolean
function M.stageWorkingPath(repo, idx, p)
  local repository = require "repository"
  local full = repository.workTreePath(repo, p)
  local st = index.statPath(full)
  if not st or sys.isDirMode(st.mode) then return false end
  local k = index.find(idx, p)
  if k and index.statMatches(idx.entries[k], st) and idx.entries[k].size ~= 0 then return true end
  local e = index.newEntry(p)
  index.fillStat(e, st)
  e.oid = repository.writeObject(repo, "blob", index.readWorkingFile(full, st))
  index.addEntry(idx, e)
  return true
end

return M
