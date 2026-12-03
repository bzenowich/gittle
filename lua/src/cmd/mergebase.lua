-- `merge-base` -- where two histories last agreed.
--
-- The command is four lines; the algorithm is in `revwalk.lua`, and serves
-- `A...B`, `branch --merged`, `branch -d`, ahead/behind counts and the
-- three-way merge, whose *base* is exactly what this prints.
--
-- Two commits can have **several** best common ancestors (a criss-cross
-- merge): `--all` prints them, and without it the first that came out.  No
-- common ancestor at all is not an error: exit 1 with no message.

local cli, oid, revision = require "cli", require "oid", require "revision"
local revwalk, util = require "revwalk", require "util"

local failIf = util.failIf

local M = {}

local synopsis = "[-a] <commit> <commit>…\n--is-ancestor <commit> <commit>"
local options = {
  cli.opt { "-a|--all", help = "print every best common ancestor, not just one" },
  cli.opt { "--is-ancestor", help = "exit 0 if the first commit is an ancestor of the second" },
  cli.opt { "--octopus|--independent|--fork-point", "refused", help = "docs/09" },
}

---Entry point: parse, resolve the commits, then `--is-ancestor` or the
---merge-base walk.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdMergeBase(c, args)
  local o = cli.parse(options, args, "merge-base", synopsis)
  local all = o:has("all")
  local isAncestor = o:has("is-ancestor")
  local repo = cli.repo(c)
  local oids = {}
  for i, r in ipairs(o.args) do oids[i] = revision.resolveCommittish(repo, r) end

  if isAncestor then
    failIf(#oids ~= 2, "--is-ancestor takes exactly two commits")
    -- Exit status only: this is a *test*.
    return revwalk.isAncestor(repo, oids[1], oids[2]) and 0 or 1
  end

  failIf(#oids < 2, o.use)
  local bases = revwalk.mergeBases(repo, oids[1], { unpack(oids, 2) })
  if #bases == 0 then return 1 end
  for i, b in ipairs(bases) do
    if i > 1 and not all then break end
    util.echo(oid.hex(b))
  end
  return 0
end

return M
