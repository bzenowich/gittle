-- `ls-files` -- list index and working-tree files.
--
-- In scope: `<file>`, `-c`, `-s`, `-o`, `-u`, `--exclude-standard`,
-- `--error-unmatch`, `-z`, `--`.  docs/minimize.md §3 trims `-d`, `-m`, `-k`
-- and `-i` -- the working-tree comparisons `status` already makes -- and they
-- are refused by name.
--
-- One pass over the index in index order (`builtin/ls-files.c:show_files`),
-- then under `-o` the untracked walk `status` and `add` share, so untracked
-- files come after the tracked ones.  Paths are relative to where you are
-- standing; that, and a `:(top)` pathspec printing `../x`, is the pathspec
-- layer's work.

local cli, dir, ignore, index = require "cli", require "dir", require "ignore", require "index"
local objects, oid, pathspec = require "objects", require "oid", require "pathspec"
local repository, util = require "repository", require "util"

local stdout = io.stdout

local M = {}

local synopsis = "[-c] [-s] [-o] [-u] [--exclude-standard] [--error-unmatch] [-z] [--] [<file>…]"
local options = {
  cli.opt { "-c|--cached", help = "tracked files (the default)" },
  cli.opt { "-s|--stage", help = "mode, object ID and stage beside each name" },
  cli.opt { "-o|--others", help = "untracked files" },
  cli.opt { "-u|--unmerged", help = "unmerged entries only" },
  cli.opt { "--exclude-standard", help = "with -o, leave ignored files out" },
  cli.opt { "--error-unmatch", help = "exit 1 when a named path is not tracked" },
  cli.opt { "-z", help = "NUL after each name, and no quoting" },
  cli.opt { "-d|--deleted|-m|--modified|-k|--killed|-i|--ignored", "refused", help = "docs/minimize.md §3" },
  cli.opt { "--directory|--deduplicate|--resolve-undo|--sparse|--recurse-submodules", "refused", help = "docs/09" },
}

---Entry point: parse, then the cached pass over the index and, under
---`-o`, the walk for untracked files.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdLsFiles(c, args)
  local o = cli.parse(options, args, "ls-files", synopsis)
  local showCached = o:has("cached")
  local showStage = o:has("stage")
  local showOthers = o:has("others")
  local showUnmerged = o:has("unmerged")
  local excludeStandard = o:has("exclude-standard")
  local errorUnmatch = o:has("error-unmatch")
  local nulTerminated = o:has("z")
  if showUnmerged then showStage = true end
  -- With no selector at all, `-c` is the default.
  if not (showCached or showStage or showOthers) then showCached = true end

  local repo = cli.repo(c)
  local ps = pathspec.parsePathspec(o.args, repo.prefix, true)
  local idx = index.readIndex(repository.indexPath(repo))
  local matched = {}

  if showCached or showStage then
    for _, e in ipairs(idx.entries) do
      local stage = index.stage(e)
      if pathspec.matches(ps, e.path) and not (showUnmerged and stage == 0) then
        -- `--error-unmatch` is satisfied by the cached pass alone, which is
        -- where git records a pathspec as matched (`show_ce`).
        matched[#matched + 1] = e.path
        if showStage then
          stdout:write(objects.formatMode(e.mode), " ", oid.hex(e.oid), " ", stage, "\t")
        end
        stdout:write(util.pathField(pathspec.displayPath(ps, e.path), nulTerminated))
      end
    end
  end

  if showOthers and repo.workTree ~= "" then
    -- Without `--exclude-standard` nothing is excluded: the plumbing default.
    local ig = excludeStandard and ignore.newIgnore(repo) or nil
    for _, p in ipairs(dir.walkWorkTree(repo, idx, ig, ps, { untracked = true })) do
      stdout:write(util.pathField(pathspec.displayPath(ps, p), nulTerminated))
    end
  end

  -- `--error-unmatch` is a status code, not a fatal error: git prints the
  -- complaint and exits 1, where a `fail` here would exit 128.
  if errorUnmatch then
    local missed = pathspec.firstUnmatched(ps, matched)
    if missed ~= "" then
      stdout:flush()
      io.stderr:write("error: pathspec '", missed, "' did not match any file(s) known to git\n")
      return 1
    end
  end
  stdout:flush()
  return 0
end

return M
