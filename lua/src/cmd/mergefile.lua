-- `merge-file` -- run the three-way file merge from the command line.
--
-- In scope (docs/10): `<current> <base> <other>`, `-L`, `-p`, `-q`.  Cut:
-- `--object-id`, `--diff3`/`--zdiff3`, `--ours`/`--theirs`/`--union`,
-- `--diff-algorithm`, `--marker-size`.
--
-- The **base is in the middle** (`<current> <base> <other>`), and the `-L`
-- labels follow the same order.  The exit status is the **number of
-- conflicts**, capped at 127, so `if git merge-file …` reads "merged cleanly".

local cli, mergefile, objects = require "cli", require "mergefile", require "objects"
local sys, util = require "sys", require "util"

local M = {}

local synopsis = "[-p] [-q] [-L <name1> [-L <orig> [-L <name2>]]] <current-file> <base-file> <other-file>"
local options = {
  cli.opt { "-p|--stdout", help = "print the result instead of writing <current-file>" },
  cli.opt { "-q|--quiet", help = "do not warn about conflicts" },
  cli.opt { "-L", "value", arg = "<label>", help = "a name for the next file, in the markers; up to three" },
  cli.opt { "--object-id|--diff3|--zdiff3|--ours|--theirs|--union|--marker-size|--diff-algorithm",
            "refused", help = "docs/10" },
}

---Entry point: parse, read the three files, merge, and write or print the
---result; the exit status is the conflict count.
---@param c Ctx
---@param argv string[]
---@return integer
function M.cmdMergeFile(c, argv)
  local o = cli.parse(options, argv, "merge-file", synopsis)
  local labels = o:vals("L")
  util.failIf(#labels > 3, "too many labels on the command line")
  local toStdout = o:has("stdout")
  local quiet = o:has("quiet")
  local files = o.args
  if #files ~= 3 then
    io.stderr:write(o.use, "\n")
    return 129
  end
  local text = {}
  for k = 1, 3 do
    util.failIf(not sys.fileExists(files[k]), "failed to read file '" .. files[k] .. "'")
    text[k] = util.readWholeFile(files[k])
    if objects.isBinary(text[k]) then
      -- Not fatal: git's status here is the error return, not a count.
      if not quiet then io.stderr:write("error: Cannot merge binary files: ", files[k], "\n") end
      return 255
    end
    if #labels < k then labels[k] = files[k] end
  end

  -- The one caller that runs a level higher: a gap with no letter or digit
  -- is no reason to keep two conflicts apart.
  local merged, conflicts = mergefile.mergeText(text[2], text[1], text[3],
                                                labels[1], labels[3], nil, "zealousAlnum")
  if toStdout then io.stdout:write(merged)
  else
    local f = assert(io.open(files[1], "wb"))
    f:write(merged)
    f:close()
  end
  return math.min(conflicts, 127)
end

return M
