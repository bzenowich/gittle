-- `status` -- report working tree state.
--
-- Argument parsing over `status.lua`, which does the work.  The one decision
-- made here is the format, and the rule is not quite the obvious one: `-z`
-- **implies porcelain v1** rather than merely changing the terminator,
-- because a NUL-terminated long format would be meaningless.

local cli, color, config, index = require "cli", require "color", require "config", require "index"
local pathspec, repository, status = require "pathspec", require "repository", require "status"
local util = require "util"

local M = {}

local synopsis = "[<options>] [--] [<pathspec>…]"
local options = {
  cli.opt { "-s|--short", help = "the two-column short format" },
  cli.opt { "--long", help = "the descriptive format (the default)" },
  cli.opt { "--porcelain", "optValue", arg = "[=<version>]", help = "the stable machine format, v1" },
  cli.opt { "-b|--branch", help = "include branch information" },
  cli.opt { "-z", help = "NUL-terminate records (implies --porcelain=v1)" },
  cli.opt { "-u|--untracked-files", "optValue", arg = "[<mode>]", help = "no, normal (default) or all" },
  cli.opt { "--color", "optValue", arg = "[=<when>]", help = "colour the long format: always, never or auto" },
  cli.opt { "--no-color" },
  cli.opt { "--ignored|--ignore-submodules|--column|--no-column|--ahead-behind|--no-ahead-behind|" ..
            "--renames|--no-renames|--find-renames|--show-stash|-v|--verbose", "refused", help = "docs/08" },
}

local untrackedModes = { [""] = "normal", normal = "normal", no = "no", all = "all" }

---Entry point: parse, compute the status, print it in the format asked.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdStatus(c, args)
  local o = cli.parse(options, args, "status", synopsis)
  local fmt = "long"
  local nulTerm = false
  local untracked = "normal"
  local useColor = color.isTty()   -- `color.ui=auto`; `--color`/`--no-color` override
  for k, v in o:occurrences() do   -- the last format given wins, as in git
    if k == "short" then fmt = "short"
    elseif k == "long" then fmt = "long"
    elseif k == "z" then
      nulTerm = true
      if fmt == "long" then fmt = "porcelainV1" end
    elseif k == "porcelain" then
      -- Version 2 was cut in the third minimisation pass (docs/minimize-3.md):
      -- no use in the recorded sessions, and v1 says the same things.
      util.failIf(v ~= "" and v ~= "1" and v ~= "v1",
        "--porcelain=" .. v .. ": unsupported version; gittle prints v1 only (docs/minimize-3.md)")
      fmt = "porcelainV1"
    elseif k == "untracked-files" then
      untracked = untrackedModes[v] or util.fail("invalid untracked files mode '" .. v .. "'")
    elseif k == "no-color" then useColor = false
    elseif k == "color" then useColor = color.resolveColor(v)
    end
  end
  local branch = o:has("branch")
  local repo = cli.repo(c)
  util.failIf(repo.workTree == "", "this operation must be run in a work tree")
  local ps = pathspec.parsePathspec(o.args, repo.prefix)
  local idx = index.readIndex(repository.indexPath(repo))
  local st = status.computeStatus(repo, idx, ps, untracked)

  -- Relative to where the command ran, unless `status.relativePaths` says
  -- otherwise -- or the format is porcelain v1, whose promise is output that
  -- does not depend on where you stood.
  local relative = config.getBool(repo.cfg, "status.relativePaths", true) and
                   fmt ~= "porcelainV1"
  io.stdout:write(status.renderStatus(st, fmt, untracked, relative and repo.prefix or "",
                                      branch, nulTerm, useColor))
  io.stdout:flush()
  return 0
end

return M
