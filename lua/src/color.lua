-- Colour: `--color[=<when>]`, reduced to one on/off switch.
--
-- Every colourable command takes the same three spellings -- `always`,
-- `never`, `auto` -- and `auto` asks whether stdout is a terminal.  The
-- escape sequences are git's own defaults (`diff.c:diff_colors`,
-- `wt-status.c`, `branch.c`); `color.*` configuration is out of scope.

local sys, util = require "sys", require "util"

local M = {}

M.cReset = "\27[m"
M.cBold = "\27[1m"
M.cRed = "\27[31m"
M.cGreen = "\27[32m"
M.cCyan = "\27[36m"

---Is stdout a terminal?  `--decorate=auto` and `--color=auto` both ask.
---@return boolean
function M.isTty() return sys.isatty(1) end

---A bare `--color` is `always`; otherwise `always`, `never` or `auto`.
---@param v string
---@return boolean
function M.resolveColor(v)
  if v == "" then v = "always" end
  if v == "always" then return true end
  if v == "never" then return false end
  if v == "auto" then return M.isTty() end
  util.fail("invalid --color argument: " .. v)
  return false
end

return M
