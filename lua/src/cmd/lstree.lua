-- `ls-tree` -- list a tree object's entries.
--
-- In scope (docs/09): `<tree-ish>`, `[<path>…]`, `-d`, `-r`, `-t`, `-l`,
-- `-z`, `--name-only`, `--abbrev`.
--
-- The default line is `<mode> <type> <oid>\t<name>`, with the mode padded to
-- six octal digits -- the *display* form, not the form stored in the tree
-- (see `trees.lua:formatTree`).  `-l` inserts the object's size, right-aligned
-- in a seven-column field, with `-` for anything that is not a blob.

local cli, objects, oid = require "cli", require "objects", require "oid"
local repository, revision, str = require "repository", require "revision", require "str"
local trees, util = require "trees", require "util"

local failIf = util.failIf
local stdout = io.stdout

local M = {}

local synopsis = "[-d] [-r] [-t] [-l] [-z] [--name-only] [--abbrev[=<n>]] <tree-ish> [<path>…]"
local options = {
  cli.opt { "-d", help = "trees only" },
  cli.opt { "-r", help = "recurse into subtrees" },
  cli.opt { "-t", help = "show trees even when recursing" },
  cli.opt { "-l|--long", help = "add the object size" },
  cli.opt { "-z", help = "NUL after each entry, and no quoting" },
  cli.opt { "--name-only|--name-status", help = "names only" },
  cli.opt { "--abbrev", "optValue", arg = "[=<n>]", help = "abbreviate object IDs" },
}

---Does this entry match one of the path arguments?
---
---**`ls-tree` does no wildcard matching** (`builtin/ls-tree.c:420` allows
---only `literal` and `top` magic): exact paths and directory prefixes, and a
---`*` is a literal asterisk.  A directory also matches on the way *down* to
---something that matches, so that `-t` can print the trees leading to a file.
---@param name string
---@param mode integer
---@param paths string[]
---@return boolean
local function matchesPaths(name, mode, paths)
  if #paths == 0 then return true end
  for _, p in ipairs(paths) do
    local pat = (p:gsub("/+$", ""))
    if name == pat then return true end
    if str.startsWith(name, pat .. "/") then return true end
    if mode == objects.modeTree and str.startsWith(pat, name .. "/") then return true end
  end
  return false
end

---Entry point: parse, then walk the tree, descending only where `-r`
---or a path argument reaches.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdLsTree(c, args)
  local o = cli.parse(options, args, "ls-tree", synopsis)
  local recurse, dirsOnly, long, nameOnly, nulTerminated =
    o:has("r"), o:has("d"), o:has("long"), o:has("name-only"), o:has("z")
  local showTrees = o:has("t")
  -- `--abbrev` with no number is resolved below, once the repo is open.
  local abbrevLen = 0
  if o:has("abbrev") then
    abbrevLen = o:val("abbrev") == "" and -1 or
      cli.intArg(o:val("abbrev"), "option `abbrev' expects a numerical value")
  end
  local rest = o.args
  failIf(#rest < 1, o.use)
  local repo = cli.repo(c)
  local root = revision.resolveTree(repo, rest[1])
  local paths = { unpack(rest, 2) }
  if abbrevLen < 0 then abbrevLen = repository.autoAbbrev(repo) end

  -- `-d -r` together imply `-t`, since otherwise they would print nothing.
  if dirsOnly and recurse then showTrees = true end

  -- Descend into a directory when `-r` says so, or when a path argument names
  -- something strictly below it (`builtin/ls-tree.c:show_recursive`).  The
  -- *raw* argument, trailing slash and all: `ls-tree HEAD -- t/` descends
  -- into `t` where `-- t` does not.
  local function descend(e)
    if recurse then return true end
    for _, p in ipairs(paths) do
      if #p > #e.name and str.startsWith(p, e.name) and p:byte(#e.name + 1) == 47 then
        return true
      end
    end
    return false
  end

  for e in trees.walkTree(repo, root, nil, descend) do
    local kind = objects.modeType(e.mode)
    -- git's two filters, exactly (`show_tree_common`): `-d` drops **blobs**
    -- -- not everything that is not a tree, so a gitlink still shows -- and a
    -- tree is dropped when it was descended into unless `-t` asks for it.
    if not (dirsOnly and kind == "blob")
       and not (kind == "tree" and descend(e) and not showTrees)
       and matchesPaths(e.name, e.mode, paths) then
      -- `util.pathField` holds the `-z` rule: NUL terminator and no quoting.
      local shown = util.pathField(e.name, nulTerminated)
      if nameOnly then
        stdout:write(shown)
      else
        stdout:write(objects.formatMode(e.mode), " ", kind, " ")
        stdout:write(abbrevLen > 0 and repository.uniqueAbbrev(repo, e.oid, abbrevLen)
                     or oid.hex(e.oid))
        if long then
          local size = kind == "blob" and tostring(select(2, repository.objectInfo(repo, e.oid)))
                       or "-"
          stdout:write(" ", str.align(size, 7))
        end
        stdout:write("\t", shown)
      end
    end
  end
  stdout:flush()
  return 0
end

return M
