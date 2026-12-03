-- `reflog show` -- where a ref has been.
--
-- A reflog is the only record of a value a ref *used* to have: nothing in
-- the object graph points at the commit an amended HEAD left behind.
--
--     <old-oid> SP <new-oid> SP <who> TAB <message> LF
--
-- One line per change, appended, so the file is oldest first and `@{0}` --
-- the current value -- is the last line.  The default output is that of
-- `log --oneline` with the reflog selector in place of the decoration:
--
--     1630431 HEAD@{0}: commit: the subject line
--
-- `expire`, `delete` and `drop` are cut (docs/11): they are the pruning half.

local cli, commitobj, refs = require "cli", require "commitobj", require "refs"
local repository, revision, revwalk = require "repository", require "revision", require "revwalk"
local str, util = require "str", require "util"

local fail, failIf = util.fail, util.failIf

local M = {}

local synopsis = "[show] [-n <count>] [<ref>]"
local options = {
  cli.opt { "-n|--max-count", "value", key = "n", arg = "<count>",
            help = "show only the newest <count> entries; -<count> says the same" },
}

local cut = { expire = true, delete = true, drop = true, exists = true, write = true,
              list = true }

---Only `show` is implemented; `expire`, `delete`, `drop`, `exists` and
---`write` are out of scope (docs/11).
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdReflog(c, args)
  local o = cli.parse(options, args, "reflog", synopsis, true, false)
  local rest = {}
  for _, a in ipairs(o.args) do
    if cut[a] then
      fail("'reflog " .. a .. "' is out of scope for gittle v1 (docs/11)")
    elseif a ~= "show" then rest[#rest + 1] = a end
  end
  local maxCount = -1
  if o:has("n") then maxCount = cli.intArg(o:val("n")) end
  local repo = cli.repo(c)
  local store = repository.refs(repo)
  -- A bare name is a ref, and HEAD is the default.  Expanded, not resolved:
  -- `reflog HEAD` wants HEAD's own log, a different file from the branch's.
  local name = refs.headRef
  if #rest > 0 then
    name = refs.expandRefName(store, rest[1])
    failIf(name == "", "'" .. rest[1] .. "' is not a valid ref")
  end

  local log = revision.readReflog(store, name)
  local short = refs.shortenRef(store, name)
  local abbrev = repository.autoAbbrev(repo)
  local shown = 0
  -- Newest first: the numbering and the listing both run backwards.
  for k = #log, 1, -1 do
    if maxCount >= 0 and shown >= maxCount then break end
    shown = shown + 1
    local e = log[k]
    local line = repository.uniqueAbbrev(repo, e.newOid, abbrev) .. " " ..
                 short .. "@{" .. (#log - k) .. "}: " .. e.message
    -- An entry with no message still names a commit; its subject identifies it.
    if e.message == "" then
      line = line .. commitobj.subject(revwalk.readCommit(repo, e.newOid).message)
    end
    util.echo(line)
  end
  io.stdout:flush()
  return 0
end

return M
