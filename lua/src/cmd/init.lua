-- `init` -- create a repository.
--
-- In scope (docs/07): `-q`, `--bare`, `-b`/`--initial-branch`, `[<directory>]`.
-- `--template` is cut, the one visible difference from git: no
-- `hooks/*.sample`, no `description`, no `info/exclude`.  Nothing reads any of
-- the three, so git opens the result without noticing.
--
-- `--object-format`, `--ref-format`, `--separate-git-dir` and `--shared` are
-- out of scope by decision: sha256 and reftable are refused by the extension
-- gate (plan.md 6.1), and the other two are layout variants nothing needs.

local cli, config, path = require "cli", require "config", require "path"
local refname, refs, sys, util = require "refname", require "refs", require "sys", require "util"

local failIf = util.failIf

local M = {}

local synopsis = "[-q] [--bare] [-b <branch-name>] [<directory>]"
local options = {
  cli.opt { "-q|--quiet", help = "say nothing" },
  cli.opt { "--bare", help = "no working tree: the directory is the repository" },
  cli.opt { "-b|--initial-branch", "value", arg = "<name>",
            help = "the name of the first branch; init.defaultBranch, else master" },
  cli.opt { "--object-format|--ref-format|--template|--separate-git-dir|--shared",
            "refused", help = "gittle creates a sha1, 'files'-backend repository at the given path" },
}

-- Byte-identical to what git writes with an empty template directory.
-- `filemode` is written true rather than probed: gittle is Linux-only.
local bareConfig = "[core]\n\trepositoryformatversion = 0\n" ..
                   "\tfilemode = true\n\tbare = true\n"
local workConfig = "[core]\n\trepositoryformatversion = 0\n" ..
                   "\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n"

---Lay out a repository, and report whether one was already there.  Shared
---with `clone`, which must produce exactly the same directory.
---
---A repository already here is re-initialised, not replaced: whatever is
---missing is created and HEAD, the config and every ref are left alone.
---@param gitDir string
---@param bare boolean
---@param branch string
---@return boolean existed
function M.createRepository(gitDir, bare, branch)
  local existed = sys.fileExists(path.join(gitDir, "HEAD"))
  for _, d in ipairs { "objects/info", "objects/pack", "refs/heads", "refs/tags" } do
    sys.mkdirAll(path.join(gitDir, d))
  end
  if not existed then
    sys.writeFile(path.join(gitDir, "HEAD"), "ref: refs/heads/" .. branch .. "\n")
    sys.writeFile(path.join(gitDir, "config"), bare and bareConfig or workConfig)
  end
  return existed
end

---`init.defaultBranch` from the *user's* configuration (there is no
---repository yet to read one from), else `master`, as git 2.55 still does.
---@return string
function M.defaultInitialBranch()
  local b = config.get(config.loadConfig(config.globalConfigPath()), "init.defaultBranch")
  return b ~= "" and b or "master"
end

---Entry point: parse, resolve the directory and initial branch, create
---the layout.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdInit(c, args)
  local o = cli.parse(options, args, "init", synopsis)
  failIf(#o.args > 1, "too many arguments\n" .. o.use)
  local quiet = o:has("quiet")
  local bare = c.bare or o:has("bare")
  local branch = o:val("initial-branch")
  local dirArg = o.args[1] or ""
  local root = dirArg ~= "" and path.absNorm(dirArg, c.startDir) or c.startDir
  local gitDir = bare and root or path.join(root, ".git")

  if branch == "" then branch = M.defaultInitialBranch() end
  failIf(not refname.isValidRefname(refs.refsPrefix .. "heads/" .. branch),
         "invalid initial branch name: '" .. branch .. "'")
  local existed = M.createRepository(gitDir, bare, branch)

  if not quiet then
    -- git prints the git directory with a trailing slash, and says which of
    -- the two things it did.
    util.echo((existed and "Reinitialized existing" or "Initialized empty") ..
              " Git repository in " .. gitDir .. "/")
  end
  return 0
end

return M
