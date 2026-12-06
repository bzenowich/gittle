-- `cat-file` -- inspect objects.
--
-- In scope (docs/09): `<object>`, `<type>`, `-t`, `-s`, `-e`, `-p`,
-- `--batch[=<format>]`, `--batch-check[=<format>]`.

local cli, objects, oid = require "cli", require "objects", require "oid"
local repository, revision, str = require "repository", require "revision", require "str"
local util = require "util"

local fail, failIf = util.fail, util.failIf
local stdout = io.stdout

local M = {}

local defaultFormat = "%(objectname) %(objecttype) %(objectsize)"

-- -- pretty printing --------------------------------------------------------

---`-p`: a tree as git's `ls-tree` shows it, a commit or tag as its raw text.
local function prettyPrint(kind, data)
  if kind == "tree" then
    -- `<mode> <type> <oid>\t<name>`, with the mode padded to six octal digits.
    for _, mode, name, o in objects.treeEntries(data) do
      stdout:write(objects.formatMode(mode), " ", objects.modeType(mode), " ",
                   oid.hex(o), "\t", name, "\n")
    end
  else
    stdout:write(data)
  end
end

-- -- batch mode -------------------------------------------------------------

---`--batch`'s vocabulary is three atoms wide; the `%(atom)` syntax around
---it is git's `for-each-ref` one (util.lua's `interpolate`).
local function emitFormat(fmt, o, kind, size)
  stdout:write(util.interpolate(fmt, function(atom)
    if atom == "objectname" then return oid.hex(o)
    elseif atom == "objecttype" then return kind
    elseif atom == "objectsize" then return tostring(size)
    end
    fail("unknown format atom '%(" .. atom .. ")'")
    return ""
  end))
  stdout:write("\n")
end

---`--batch`/`--batch-check`: one object name per input line, answered
---through the format; a missing object is reported inline, not fatal.
---@param c Ctx
local function runBatch(c, fmt, withContents)
  local r = cli.repo(c)
  for rawLine in io.stdin:lines() do
    local name = str.strip(rawLine)
    if name ~= "" then
      local ok, o = util.catch(revision.resolveRevish, r, name)
      if ok and not repository.hasObject(r, o) then ok = false end
      if not ok then
        stdout:write(name, " missing\n")
      elseif withContents then
        local kind, data = repository.readObject(r, o)
        emitFormat(fmt, o, kind, #data)
        stdout:write(data, "\n")
      else
        local kind, size = repository.objectInfo(r, o)
        emitFormat(fmt, o, kind, size)
      end
    end
  end
  stdout:flush()
  return 0
end

-- -- entry point ------------------------------------------------------------

local synopsis = "(-t | -s | -e | -p) <object>\n<type> <object>\n(--batch | --batch-check)[=<format>] < <objects>"
local options = {
  cli.opt { "-t", help = "print the object's type" },
  cli.opt { "-s", help = "print the object's size" },
  cli.opt { "-e", help = "exit 0 if the object exists, 1 if not; print nothing" },
  cli.opt { "-p", help = "pretty-print the object" },
  cli.opt { "--batch", "optValue", arg = "[=<format>]", help = "one object per input line, with its content" },
  cli.opt { "--batch-check", "optValue", arg = "[=<format>]", help = "the same, without the content" },
}

---Entry point: parse, then one of the three shapes -- batch, a single
---mode letter, or `<type> <object>`.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdCatFile(c, args)
  local o = cli.parse(options, args, "cat-file", synopsis)
  local mode = ""          -- one of t s e p, or "" for the <type> form
  for _, m in ipairs { "t", "s", "e", "p" } do
    if o:has(m) then
      failIf(mode ~= "", "only one of -t, -s, -e, -p may be given")
      mode = m
    end
  end
  local batch = o:has("batch")
  local batchCheck = o:has("batch-check")
  local format = o:val("batch") ~= "" and o:val("batch")
                 or o:val("batch-check") ~= "" and o:val("batch-check")
                 or defaultFormat
  local rest = o.args
  if batch or batchCheck then
    failIf(batch and batchCheck, "cannot use --batch with --batch-check")
    failIf(#rest > 0, o.use)
    return runBatch(c, format, batch)
  end

  local r = cli.repo(c)
  if mode ~= "" then
    failIf(#rest ~= 1, o.use)
    if mode == "e" then
      -- No output either way; the exit status is the whole answer.
      local ok, x = util.catch(revision.resolveRevish, r, rest[1])
      if not ok then return 1 end
      return repository.hasObject(r, x) and 0 or 1
    end
    local x = revision.resolveRevish(r, rest[1])
    if mode == "t" then util.echo((repository.objectInfo(r, x)))
    elseif mode == "s" then util.echo(tostring(select(2, repository.objectInfo(r, x))))
    elseif mode == "p" then prettyPrint(repository.readObject(r, x))
    end
    stdout:flush()
    return 0
  end

  -- The `<type> <object>` form.
  failIf(#rest ~= 2, o.use)
  local want = objects.parseType(rest[1])
  failIf(want == "bad", "invalid object type '" .. rest[1] .. "'")
  local x = revision.resolveRevish(r, rest[2])
  local _, _, data = repository.peelTo(r, x, want)
  stdout:write(data)
  stdout:flush()
  return 0
end

return M
