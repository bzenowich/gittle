-- `check-ignore` -- why is this path ignored, and by what?
--
-- In scope (docs/13): `<pathname>…`, `-q`/`--quiet`, `-v`/`--verbose`.
-- The engine is `ignore.lua`; this is the one caller that needs the deciding
-- pattern rather than a yes or no.  Three rules that are easy to get wrong:
--
-- * **A tracked path is never ignored**: the pathspec is tested against the
--   index, so `check-ignore build` says nothing when `build/keep.txt` is
--   tracked (`builtin/check-ignore.c`, the `seen` array).
-- * **Without `-v`, a negated pattern is not a match**: `!keep.log` is why
--   the path is *not* ignored.
-- * **The exit status is the answer**: 0 when at least one path is ignored.

local cli, ignore, index = require "cli", require "ignore", require "index"
local pathspec, repository, sys = require "pathspec", require "repository", require "sys"
local util = require "util"

local M = {}

local synopsis = "[-q] [-v] <pathname>…"
local options = {
  cli.opt { "-q|--quiet", help = "say nothing; the exit status is the answer" },
  cli.opt { "-v|--verbose", help = "print the pattern that decided, and where it came from" },
  cli.opt { "--stdin|-z|-n|--non-matching|--no-index", "refused", help = "docs/13" },
}

---Entry point: parse, then ask the ignore engine about each path and report
---the deciding pattern under `-v`.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdCheckIgnore(c, args)
  local o = cli.parse(options, args, "check-ignore", synopsis)
  local quiet = o:has("quiet")
  local verbose = o:has("verbose")
  local names = o.args
  util.failIf(#names == 0, "no path specified")
  util.failIf(quiet and #names > 1, "--quiet is only valid with a single pathname")
  util.failIf(quiet and verbose, "cannot have both --quiet and --verbose")

  local repo = cli.repo(c)
  util.failIf(repo.workTree == "", "This operation must be run in a work tree")
  local idx = index.readIndex(repository.indexPath(repo))
  local ig = ignore.newIgnore(repo)

  local ignored = 0
  for _, name in ipairs(names) do
    -- Each argument is its own pathspec: the answer is per argument.
    local ps = pathspec.parsePathspec({ name }, repo.prefix)
    local tracked = false
    for _, e in ipairs(idx.entries) do
      if pathspec.matches(ps, e.path) then tracked = true; break end
    end
    local d
    if not tracked then
      local p = pathspec.inPrefix(name, repo.prefix)
      d = ignore.decide(ig, p, sys.dirExists(repository.workTreePath(repo, p)))
      -- A `!pat` decided "not ignored": only `-v` reports it (the Decision may
      -- be shared, so it is not mutated).
      if not verbose and d.found and not d.ignored then d = nil end
    end
    if d and d.found then
      ignored = ignored + 1
      if not quiet then
        if verbose then util.echo(d.src .. ":" .. d.lineNo .. ":" .. d.text .. "\t" .. name)
        else util.echo(name) end
      end
    end
  end
  return ignored > 0 and 0 or 1
end

return M
