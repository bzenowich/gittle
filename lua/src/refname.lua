-- Reference names: what counts as one, and how to abbreviate one for display.
--
-- A ref name is a slash-separated path that also becomes a file path under
-- `$GIT_DIR/refs/`, and has to survive being typed next to revision syntax.
-- gittle enforces exactly git's rules (`refs.c:check_refname_format`): no
-- control characters, space, tab, or any of `: ? [ \ ^ ~ *`; no `..`; no
-- `@{`; no component starting with `.` or ending `.lock`; no trailing `.`;
-- no empty component; not `@`; and at least two components unless the
-- caller allows one level (HEAD and the pseudorefs).
--
-- Every glob metacharacter is forbidden, so a ref name is always safe to
-- hand a matcher as a literal (`reffilter` relies on that).
--
-- Lua: the flag set `{rfAllowOneLevel}` is a table; `{allowOneLevel = true}`
-- and `{"allowOneLevel"}` are both accepted.

local str = require "str"
local sub = string.sub

local M = {}

---@alias RefnameFlags table|boolean  `{allowOneLevel = true}`, `{"allowOneLevel"}`, or true

-- `*` is only legal in a refspec pattern, which is never checked here.
local forbiddenPat = "[%z\1-\31\127 \t:%?%[\\%^~%*]"

---One slash-separated component.
local function checkComponent(c)
  if c == "" or sub(c, 1, 1) == "." or str.endsWith(c, ".lock") then return false end
  if c:find(forbiddenPat) then return false end
  if c:find("..", 1, true) or c:find("@{", 1, true) then return false end
  return true
end

local function allowsOneLevel(flags)
  if flags == nil then return false end
  if flags == true then return true end
  if flags.allowOneLevel then return true end
  for _, f in ipairs(flags) do if f == "allowOneLevel" then return true end end
  return false
end

---Is `name` a well-formed reference name?
---@param name string
---@param flags? RefnameFlags
---@return boolean
function M.isValidRefname(name, flags)
  if name == "" or name == "@" or str.endsWith(name, ".") or
     str.startsWith(name, "/") or str.endsWith(name, "/") then return false end
  local parts = str.split(name, "/")
  if #parts < 2 and not allowsOneLevel(flags) then return false end
  for _, p in ipairs(parts) do
    if not checkComponent(p) then return false end
  end
  return true
end

-- The inverse of the DWIM lookup in refs: strip the first prefix that applies.
local shortenPrefixes = { "refs/heads/", "refs/tags/", "refs/remotes/", "refs/" }

---`refs/heads/main` -> `main`, `refs/tags/v1` -> `v1`.
---@param name string
---@return string
function M.shortenRefname(name)
  for _, p in ipairs(shortenPrefixes) do
    if str.startsWith(name, p) and #name > #p then return sub(name, #p + 1) end
  end
  return name
end

return M
