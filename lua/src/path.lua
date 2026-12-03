-- Path helpers: the parts of Nim's `std/os` path algebra gittle uses.
--
-- Paths are POSIX byte strings.  These are lexical: nothing here touches the
-- filesystem, which is `sys`'s job.

local sub, find = string.sub, string.find

local M = {}

---Nim's `/`: join two components with exactly one slash between them.
---@param a string
---@param b string
function M.join(a, b)
  if a == "" then return b end
  if b == "" then return a end
  if sub(a, -1) == "/" then
    if sub(b, 1, 1) == "/" then return a .. sub(b, 2) end
    return a .. b
  end
  if sub(b, 1, 1) == "/" then return a .. b end
  return a .. "/" .. b
end

---Is the path absolute?
function M.isAbsolute(p) return sub(p, 1, 1) == "/" end

---Collapse `//`, `.` and `..` lexically (Nim's `normalizedPath`).  A
---trailing slash is dropped; "" stays "", and a relative path that climbs
---above its start keeps its leading `..`s.
function M.normalize(p)
  if p == "" then return "" end
  local abs = sub(p, 1, 1) == "/"
  local parts = {}
  for c in p:gmatch("[^/]+") do
    if c == "." then
      -- nothing
    elseif c == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then parts[#parts] = nil
      elseif not abs then parts[#parts + 1] = ".." end
    else
      parts[#parts + 1] = c
    end
  end
  local s = table.concat(parts, "/")
  if abs then return "/" .. s end
  if s == "" then return "." end
  return s
end

---`p` made absolute against `base` (default the current directory).
function M.absolute(p, base)
  if M.isAbsolute(p) then return p end
  base = base or require("sys").getcwd()
  return M.join(base, p)
end

---`absolute` then `normalize` -- what almost every caller wants.
function M.absNorm(p, base) return M.normalize(M.absolute(p, base)) end

---Nim's `parentDir`: everything before the last component, trailing
---slashes ignored; "" when there is no slash.  `parentDir("/a")` is "/".
function M.parentDir(p)
  p = p:gsub("/+$", "")
  local i = p:match("^.*()/")
  if not i then return "" end
  if i == 1 then return "/" end
  return (sub(p, 1, i - 1):gsub("/+$", ""))
end

---Nim's `lastPathPart`: the last component, trailing slashes ignored.
function M.lastPart(p)
  p = p:gsub("/+$", "")
  return p:match("([^/]*)$")
end

---`p` relative to `base`, both absolute and normalised (Nim's
---`relativePath`).
function M.relative(p, base)
  if base == "/" then base = "" end
  if p == base then return "." end
  if sub(p, 1, #base + 1) == base .. "/" then return sub(p, #base + 2) end
  local pa, pb = {}, {}
  for c in p:gmatch("[^/]+") do pa[#pa + 1] = c end
  for c in base:gmatch("[^/]+") do pb[#pb + 1] = c end
  local i = 1
  while i <= #pa and i <= #pb and pa[i] == pb[i] do i = i + 1 end
  local out = {}
  for _ = i, #pb do out[#out + 1] = ".." end
  for k = i, #pa do out[#out + 1] = pa[k] end
  return table.concat(out, "/")
end

---The directory part and the last part of a root-relative path
---("a/b/c" -> "a/b", "c"; "c" -> "", "c").
function M.split(p)
  local i = p:match("^.*()/")
  if not i then return "", p end
  return sub(p, 1, i - 1), sub(p, i + 1)
end

---The user's home directory.
function M.home() return os.getenv("HOME") or "" end

local _ = find
return M
