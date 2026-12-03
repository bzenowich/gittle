-- Refspecs: which remote ref becomes which local one.
--
-- `[+]<src>:<dst>`.  The default a `clone` writes is
-- `+refs/heads/*:refs/remotes/origin/*`: every remote branch, stored under
-- `refs/remotes/origin/` with the same trailing name, forced.  Three shapes
-- only: one named ref, a `*` pattern (once per side, both sides), and a bare
-- source with no colon (fetched into FETCH_HEAD only, or pushed to the same
-- name).  Negative refspecs are out of scope (`refspec.c:check_refspec`).

local str, util = require "str", require "util"
local sub = string.sub

local M = {}

---@class Refspec
---@field force boolean
---@field src string
---@field dst string
---@field pattern boolean  both sides end in `*`
---@field hasDst boolean

---`refspec.c:verify_refspec`, minus the negative and the `@` forms.
---@param text string
---@param forPush boolean
---@return Refspec
function M.parseRefspec(text, forPush)
  local r = { force = false, src = "", dst = "", pattern = false, hasDst = false }
  local s = text
  if str.startsWith(s, "+") then r.force = true; s = sub(s, 2) end
  util.failIf(str.startsWith(s, "^"),
    "negative refspecs are out of scope for gittle v1: " .. text)
  local colon = str.rfind(s, ":")
  if not colon then
    r.src = s
  else
    r.src = sub(s, 1, colon - 1)
    r.dst = sub(s, colon + 1)
    r.hasDst = true
  end
  local srcStar, dstStar = str.contains(r.src, "*"), str.contains(r.dst, "*")
  if srcStar or dstStar then
    util.failIf(str.countByte(r.src, "*") > 1 or str.countByte(r.dst, "*") > 1,
      "invalid refspec '" .. text .. "': at most one '*' per side")
    util.failIf(r.hasDst and (not srcStar or not dstStar),
      "invalid refspec '" .. text .. "': '*' must appear on both sides")
    r.pattern = true
  end
  -- An empty source means "delete the destination", and only on a push.
  util.failIf(r.src == "" and not forPush,
    "invalid refspec '" .. text .. "': no source")
  return r
end

---The parts before and after the one `*` of a pattern.
local function splitStar(pat)
  local star = str.find(pat, "*") --[[@as integer]]
  return sub(pat, 1, star - 1), sub(pat, star + 1)
end

---Does this refspec take `name`, and what does it become locally?  "No
---match" (false) and "matched, but goes nowhere" (true, "") are different.
---@param rs Refspec
---@param name string
---@return boolean matched, string dst
function M.mapRef(rs, name)
  if not rs.pattern then
    if name ~= rs.src then return false, "" end
    return true, rs.dst
  end
  local pre, post = splitStar(rs.src)
  if not str.startsWith(name, pre) or not str.endsWith(name, post) then return false, "" end
  if #name < #pre + #post then return false, "" end
  local middle = sub(name, #pre + 1, #name - #post)
  if not rs.hasDst then return true, "" end
  local dpre, dpost = splitStar(rs.dst)
  return true, dpre .. middle .. dpost
end

---What `clone` configures: every branch into `refs/remotes/<name>/`.
---@param remote string
---@return string
function M.defaultFetchRefspec(remote) return "+refs/heads/*:refs/remotes/" .. remote .. "/*" end

return M
