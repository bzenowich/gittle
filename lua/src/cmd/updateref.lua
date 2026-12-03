-- `update-ref` -- create, update and delete one reference.
--
-- In scope: `<ref> <new> [<old>]`, `-d <ref> [<old>]`, `-m <reason>`.
--
-- The `--stdin` transaction language was removed in the minimization pass
-- (docs/minimize.md §3, tier 1); the transaction *engine* is still refs.lua's,
-- which `fetch` drives.  What is left is the compare-and-swap in its simplest
-- spelling: a new value, and optionally the old one it must currently hold --
-- an empty old value, or the null object ID, meaning "must not exist yet".

local cli, oid, refs = require "cli", require "oid", require "refs"
local repository, revision, util = require "repository", require "revision", require "util"

local failIf = util.failIf

local M = {}

local synopsis = "[-m <reason>] <ref> <new-oid> [<old-oid>]\n[-m <reason>] -d <ref> [<old-oid>]"
local options = {
  cli.opt { "-d|--delete", help = "delete the ref" },
  cli.opt { "-m", "value", arg = "<reason>", help = "the reflog message" },
  cli.opt { "--stdin|-z", "refused", help = "removed in the minimization pass (docs/minimize.md §3)" },
}

---Entry point: parse, then one delete or one compare-and-swap.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdUpdateRef(c, args)
  local o = cli.parse(options, args, "update-ref", synopsis)
  local del = o:has("delete")
  local msg = o:val("m")
  local rest = o.args
  local repo = cli.repo(c)
  local store = repository.refs(repo)
  if del then
    failIf(#rest < 1 or #rest > 2, o.use)
    if #rest == 2 then
      refs.deleteRef(store, rest[1], { oldOid = revision.resolveRevish(repo, rest[2]),
                                       checkOld = true, msg = msg })
    else
      refs.deleteRef(store, rest[1], { msg = msg })
    end
    return 0
  end

  failIf(#rest < 2 or #rest > 3, o.use)
  local newOid = revision.resolveRevish(repo, rest[2])
  if #rest == 3 then
    -- An empty old value, or the null OID, both mean "must not exist".
    local oldOid = rest[3] == "" and oid.null or revision.resolveRevish(repo, rest[3])
    refs.updateRef(store, rest[1], newOid, { oldOid = oldOid, checkOld = true, msg = msg })
  else
    refs.updateRef(store, rest[1], newOid, { msg = msg })
  end
  return 0
end

return M
