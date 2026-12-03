-- `add` -- stage content into the index.
--
-- In scope (docs/06): `<pathspec>...`, `-n`, `-v`, `-f`, `-u`, `-A`, `--`.
-- Cut: the interactive engines (`-p`, `-i`, `-e`) and the gitattributes ones.
--
-- It is two passes over the same pathspec: the *index pass* re-stages every
-- tracked entry and records the removal of one whose file has gone (ignore
-- rules do not apply to tracked paths); the *walk pass* finds untracked
-- files.  Plain `add <pathspec>` is both (git 2.0: `-A` restricted to the
-- pathspec), `-u` is the first alone, `-A` both over the whole tree.
--
-- An ignored path *named outright* is refused with status 1 before anything
-- is staged; one a wildcard merely reached is skipped.  (add.nim has more.)

local cli, dir, ignore, index = require "cli", require "dir", require "ignore", require "index"
local oid, pathspec, repository = require "oid", require "pathspec", require "repository"
local util, sys, str = require "util", require "sys", require "str"

local M = {}

local synopsis = "[-n] [-v] [-f] [-u] [-A] [--] <pathspec>…"
local options = {
  cli.opt { "-n|--dry-run", help = "report what would be staged, stage nothing" },
  cli.opt { "-v|--verbose", help = "report every path staged or removed" },
  cli.opt { "-f|--force", help = "stage ignored paths too" },
  cli.opt { "-u|--update", help = "tracked paths only: no walk for new files" },
  cli.opt { "-A|--all|--no-ignore-removal", key = "all",
            help = "stage every change under the pathspec, removals included" },
  cli.opt { "-p|--patch|-i|--interactive|-e|--edit", "refused",
            help = "interactive and hunk-level staging are cut (plan.md R6)" },
}

---Entry point: parse, refuse ignored paths named outright, then stage the
---index pass (tracked paths) and the walk pass (new files).
---@param c Ctx
---@param argv string[]
---@return integer
function M.cmdAdd(c, argv)
  local o = cli.parse(options, argv, "add", synopsis)
  local dryRun, verbose, force = o:has("dry-run"), o:has("verbose"), o:has("force")
  local updateOnly, addAll = o:has("update"), o:has("all")
  local specs = o.args

  util.failIf(updateOnly and addAll, "-u and -A are incompatible")
  local repo = cli.repo(c)
  util.failIf(#repo.workTree == 0, "add is not possible in a bare repository")

  if #specs == 0 and not (updateOnly or addAll) then
    -- git treats this as a mistake worth naming but not worth failing over.
    util.echo("Nothing specified, nothing added.")
    io.stderr:write("hint: Maybe you wanted to say 'gittle add .'?\n")
    return 0
  end

  local ps = pathspec.parsePathspec(specs, repo.prefix)
  local idx = index.readIndex(repository.indexPath(repo))
  local ig = ignore.newIgnore(repo)

  -- Refuse before staging anything.
  local refused = {}
  if not force then
    for p in pathspec.literalPaths(ps) do
      local full = repository.workTreePath(repo, p)
      if sys.fileExists(full) or sys.dirExists(full) then
        if dir.pathIsIgnored(repo, idx, ig, p) then refused[#refused + 1] = p end
      end
    end
  end
  if #refused > 0 then
    table.sort(refused)
    io.stderr:write("The following paths are ignored by one of your .gitignore files:\n")
    for _, p in ipairs(refused) do io.stderr:write(p, "\n") end
    io.stderr:write("hint: Use -f if you really want to add them.\n")
    return 1
  end

  local staged, removed, touched = {}, {}, {}

  -- Pass 1: the index.  A copy of the paths, since staging mutates the list;
  -- every stage of a conflicted path is one file, staged once.
  local tracked = {}
  for _, e in ipairs(idx.entries) do
    if pathspec.matches(ps, e.path) and (#tracked == 0 or tracked[#tracked] ~= e.path) then
      tracked[#tracked + 1] = e.path
    end
  end
  for _, p in ipairs(tracked) do
    touched[#touched + 1] = p
    local st = index.statPath(repository.workTreePath(repo, p))
    if not st or sys.isDirMode(st.mode) then
      removed[#removed + 1] = p
      if not dryRun then index.removePath(idx, p) end
    else
      local before = index.find(idx, p)
      -- An unmerged path has no stage 0: staging it is always a change.
      local oidBefore = before and idx.entries[before].oid or oid.null
      if dryRun then
        if not before or not index.statMatches(idx.entries[before], st) then
          staged[#staged + 1] = p
        end
      else
        dir.stageWorkingPath(repo, idx, p)
        if idx.entries[index.find(idx, p)].oid ~= oidBefore then staged[#staged + 1] = p end
      end
    end
  end

  -- Pass 2: the walk.  `-u` is defined as not doing this.
  if not updateOnly then
    local want = force and { untracked = true, ignored = true } or { untracked = true }
    for _, p in ipairs(dir.walkWorkTree(repo, idx, ig, ps, want)) do
      -- A nested repository comes back as `name/`: submodules are cut, so it
      -- is reported and skipped, but still counts as matched.
      touched[#touched + 1] = p
      if str.endsWith(p, "/") then
        io.stderr:write("warning: '", p, "' contains a repository; ",
                        "gittle does not support submodules and is skipping it\n")
      else
        staged[#staged + 1] = p
        if not dryRun then dir.stageWorkingPath(repo, idx, p) end
      end
    end
  end

  -- Every item must have matched something: a typo is fatal, as in git.
  local missed = pathspec.firstUnmatched(ps, touched)
  util.failIf(#missed > 0, "pathspec '" .. missed .. "' did not match any files")

  if verbose or dryRun then
    table.sort(staged)
    table.sort(removed)
    for _, p in ipairs(staged) do util.echo("add '" .. p .. "'") end
    for _, p in ipairs(removed) do util.echo("remove '" .. p .. "'") end
  end

  if not dryRun and (#staged > 0 or #removed > 0) then index.writeIndex(idx) end
  return 0
end

return M
