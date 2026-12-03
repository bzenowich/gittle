-- `clean` -- delete what is in the working tree and in no tree at all.
--
-- `-d`, `-f`, `-n`, `-q`, `-x`, `--` and pathspecs.  `-e`, `-X`, `-i` and
-- `-ff` are cut (docs/minimize.md §3.5).
--
-- The untracked walk (`dir.walkWorkTree`), then four decisions:
--
-- 1. walk with the ignore files, or with an *empty* ignore list under `-x`:
--    `-x` means "there are no ignore files" (`builtin/clean.c` skips
--    `setup_standard_excludes`), not "delete ignored files too";
-- 2. without `-d`, drop every file whose parent directory has nothing
--    tracked under it -- that is an untracked directory, which git skips.
--    A pathspec implies `-d`;
-- 3. skip nested repositories, as git does without `-ff`;
-- 4. unlink each file, then under `-d` sweep out every directory that is now
--    empty and has nothing tracked below it.  A directory still holding an
--    ignored file fails its `rmdir`, and that failure is git's rule for free.
--    gittle reports one line per file where git may name the directory.
--
-- The sweep is a walk of its own because an empty untracked directory is
-- not in the file walk at all.  It stops at an ignored directory, a nested
-- repository, and anything named `.git` (`dir.c:treat_path`).

local cli, config, dir, ignore = require "cli", require "config", require "dir", require "ignore"
local index, pathspec, repository = require "index", require "pathspec", require "repository"
local util, sys, str, pathm = require "util", require "sys", require "str", require "path"

local M = {}

---Is anything below `d` (which ends in `/`) in the index?  The entries are
---sorted, so the first one at or after `d` settles it.
---@param idx Index
---@param d string
---@return boolean
local function anyTrackedUnder(idx, d)
  local entries = idx.entries
  local lo, hi = 1, #entries + 1
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if entries[mid].path < d then lo = mid + 1 else hi = mid end
  end
  return lo <= #entries and str.startsWith(entries[lo].path, d)
end

---Remove every empty untracked directory under `name` ("" for the root),
---deepest first, and `name` itself when that empties it.  True when `name`
---is gone -- or, dry-running, would be.
---@return boolean
local function sweep(repo, idx, ig, ps, name, dryRun, quiet)
  local full = pathm.join(repo.workTree, name)
  if #name > 0 and (ignore.isIgnored(ig, name, true) or
                    sys.fileExists(full .. "/.git") or sys.dirExists(full .. "/.git")) then
    return false
  end
  local result = #name > 0 and not anyTrackedUnder(idx, name .. "/") and pathspec.matches(ps, name)
  local names, kinds = sys.listDir(full)
  for i, sub in ipairs(names) do
    if kinds[i] ~= "dir" or sub == ".git" or
       not sweep(repo, idx, ig, ps, pathm.join(name, sub), dryRun, quiet) then
      result = false
    end
  end
  result = result and (dryRun or sys.rmdir(full))
  if result and not quiet then
    util.echo((dryRun and "Would remove " or "Removing ") ..
              pathspec.relativeTo(name, ps.prefix) .. "/")
  end
  return result
end

local synopsis = "[-d] [-f] [-n] [-q] [-x] [--] [<pathspec>…]"
local options = {
  cli.opt { "-f|--force", "count", help = "actually delete; required unless clean.requireForce is false" },
  cli.opt { "-d", help = "recurse into untracked directories" },
  cli.opt { "-n|--dry-run", help = "report what would be deleted" },
  cli.opt { "-q|--quiet", help = "report only errors" },
  cli.opt { "-x", help = "as if there were no ignore files at all" },
  cli.opt { "-e|--exclude|-X|-i|--interactive", "refused", help = "docs/minimize.md §3.5" },
}

---Entry point: parse, walk the untracked files, unlink what qualifies, then
---sweep the directories that emptied.
---@param c Ctx
---@param argv string[]
---@return integer
function M.cmdClean(c, argv)
  local o = cli.parse(options, argv, "clean", synopsis)
  util.failIf(o:count("force") > 1, "-ff is cut (docs/minimize.md §3.5)")
  local force, dirs, dryRun = o:has("force"), o:has("d"), o:has("dry-run")
  local quiet, noIgnore = o:has("quiet"), o:has("x")
  local specs = o.args
  local repo = cli.repo(c)
  util.failIf(#repo.workTree == 0, "this operation must be run in a work tree")
  util.failIf(config.getBool(repo.cfg, "clean.requireForce", true) and not force and not dryRun,
              "clean.requireForce is true and -f not given: refusing to clean")
  dirs = dirs or #specs > 0                    -- naming a path says what -d says
  local idx = index.readIndex(repository.indexPath(repo))
  local ig = noIgnore and ignore.newEmptyIgnore(repo) or ignore.newIgnore(repo)
  local ps = pathspec.parsePathspec(specs, repo.prefix, true)
  local verb = dryRun and "Would remove " or "Removing "
  local result = 0

  for _, p in ipairs(dir.walkWorkTree(repo, idx, ig, ps)) do
    local slash = str.rfind(p, "/")
    local parent = slash and p:sub(1, slash) or ""   -- "" at the root
    if str.endsWith(p, "/") then                      -- a nested repository
      if dirs and not quiet then
        util.echo((dryRun and "Would skip repository " or "Skipping repository ") ..
                  pathspec.relativeTo(p, ps.prefix))
      end
    elseif not dirs and #parent > 0 and not anyTrackedUnder(idx, parent) then
      -- inside an untracked directory
    elseif dryRun or sys.unlink(pathm.join(repo.workTree, p)) then
      if not quiet then util.echo(verb .. pathspec.relativeTo(p, ps.prefix)) end
    else
      io.stderr:write("warning: failed to remove ", pathspec.relativeTo(p, ps.prefix), "\n")
      result = 1
    end
  end
  if dirs then sweep(repo, idx, ig, ps, "", dryRun, quiet) end
  return result
end

return M
