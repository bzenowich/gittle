-- `mv` -- rename a tracked path, on disk and in the index at once.
--
-- In scope: `-f`, and several sources into an existing directory.  Cut:
-- `-n`, `-v`, `-k`, `--sparse`.
--
-- It is `rename(2)`, then the same rename over the index entries, stat data
-- and all (`builtin/mv.c:rename_index_entry_at`) -- deliberately not a
-- rename followed by `add -A`, which would stage unstaged edits, carry
-- untracked files across, and refuse ignored destinations.  Of git's eleven
-- refusal checks two protect data and stay (the source must be tracked, the
-- destination must not exist unless `-f`); the rest are refused by
-- `rename(2)` itself, and its `errno` is the message.

local cli, index, pathspec = require "cli", require "index", require "pathspec"
local repository, util, sys = require "repository", require "util", require "sys"
local str, pathm = require "str", require "path"

local M = {}

local synopsis = "[-f] <source>… <destination>"
local options = {
  cli.opt { "-f|--force", help = "overwrite an existing destination" },
  cli.opt { "-n|--dry-run|-v|--verbose|-k|--sparse", "refused", help = "docs/minimize.md §3.5" },
}

---Is `p` the directory `d` or inside it?
local function under(p, d) return p == d or str.startsWith(p, d .. "/") end

---Entry point: parse, check every move before making any, then rename on
---disk and in the index.
---@param c Ctx
---@param argv string[]
---@return integer
function M.cmdMv(c, argv)
  local o = cli.parse(options, argv, "mv", synopsis)
  local force = o:has("force")
  local rest = o.args
  util.failIf(#rest < 2, o.use)
  local repo = cli.repo(c)
  util.failIf(#repo.workTree == 0, "this operation must be run in a work tree")
  local idx = index.readIndex(repository.indexPath(repo))
  local function full(p) return repository.workTreePath(repo, p) end

  -- Every pair is checked before anything moves.  A trailing `/` on the
  -- destination goes to `rename(2)` and nowhere else.
  local last = rest[#rest]
  local dest = pathspec.inPrefix(last, repo.prefix)
  local intoDir = sys.dirExists(full(dest))
  local slash = (str.endsWith(last, "/") and not intoDir) and "/" or ""
  util.failIf(#rest > 2 and not intoDir, "destination '" .. last .. "' is not a directory")
  local pairs0 = {}
  for i = 1, #rest - 1 do
    local src = pathspec.inPrefix(rest[i], repo.prefix)
    local dst = intoDir and pathm.join(dest, pathm.lastPart(src)) or dest
    local tracked = false
    for _, e in ipairs(idx.entries) do
      if under(e.path, src) then tracked = true; break end
    end
    util.failIf(not tracked, "not under version control, source=" .. src)
    util.failIf(not force and index.statPath(full(dst)) ~= nil,
                "destination exists, source=" .. src .. ", destination=" .. dst)
    pairs0[#pairs0 + 1] = { src, dst }
  end

  for _, pr in ipairs(pairs0) do
    local src, dst = pr[1], pr[2]
    local ok, err = sys.rename(full(src), full(dst) .. slash)
    util.failIf(not ok, "renaming '" .. src .. "' to '" .. dst .. "' failed: " .. tostring(err))
    index.removePath(idx, dst)      -- whatever `-f` just overwrote
    for _, e in ipairs(idx.entries) do
      if under(e.path, src) then e.path = dst .. e.path:sub(#src + 1) end
    end
  end
  util.sortStable(idx.entries, index.entryLess)
  index.writeIndex(idx)
  return 0
end

return M
