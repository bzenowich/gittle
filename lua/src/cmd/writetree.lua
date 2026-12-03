-- `write-tree` -- write the index out as a tree.
--
-- In scope (docs/10): no options at all. `--missing-ok` and `--prefix` are cut.
-- The whole command is one line of work; the algorithm, and why it is a
-- single pass, is in `trees.lua`.

local cli, index, oid = require "cli", require "index", require "oid"
local repository, trees, util = require "repository", require "trees", require "util"

local M = {}

---Entry point: write the index as a tree and print its ID.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdWriteTree(c, args)
  local o = cli.parse({}, args, "write-tree", "")
  util.failIf(#o.args > 0, o.use)
  local repo = cli.repo(c)
  util.echo(oid.hex(trees.writeTree(repo, index.readIndex(repository.indexPath(repo)))))
  return 0
end

return M
