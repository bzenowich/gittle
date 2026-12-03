-- `hash-object` -- compute, and optionally store, an object ID.
--
-- In scope (docs/10): `<file>...`, `-t`, `-w`, `--stdin`.

local cli, objects, sha1, oid = require "cli", require "objects", require "sha1", require "oid"
local util, sys = require "util", require "sys"

local M = {}

local synopsis = "[-t <type>] [-w] [--stdin] [--] <file>..."
local options = {
  cli.opt { "-t", "value", arg = "<type>", help = "the object type; blob by default" },
  cli.opt { "-w", help = "write the object into the repository as well" },
  cli.opt { "--stdin", help = "read the content from standard input" },
}

---Hash one blob, and store it under `-w`.
---@param c Ctx
local function hashOne(c, kind, data, write)
  local o = write and require("repository").writeObject(cli.repo(c), kind, data)
            or objects.hash(kind, data)
  util.echo(oid.hex(o))
end

---Entry point: parse, then hash stdin or each named file.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdHashObject(c, args)
  local o = cli.parse(options, args, "hash-object", synopsis)
  local kind = o:has("t") and objects.parseType(o:val("t")) or "blob"
  util.failIf(kind == "bad", "invalid object type '" .. o:val("t") .. "'")
  local write = o:has("w")
  local fromStdin = o:has("stdin")
  util.failIf(not fromStdin and #o.args == 0, o.use)
  if fromStdin then hashOne(c, kind, io.stdin:read("*a"), write) end
  for _, f in ipairs(o.args) do
    util.failIf(not sys.lexists(f), "could not open '" .. f .. "' for reading")
    if write then
      hashOne(c, kind, util.readWholeFile(f), write)
    else
      -- Hash straight from a mapping: reading the file into a Lua string
      -- would hold it twice at the peak (io's buffer and the string).
      local p, len, unmap = sys.mmap(f)
      if not (p and unmap) then util.fail("could not open '" .. f .. "' for reading"); return 128 end
      local h = sha1.new()
      h:update(objects.header(kind, len))
      h:updatePtr(p, len)
      unmap()
      util.echo(oid.hex(h:finish()))
    end
  end
  return 0
end

return M
