-- Trees: building one from the index, filling the index from one, and
-- walking one recursively.
--
-- **Why writing a tree is a single pass.**  Index entries sort by raw path bytes;
-- tree entries sort by name with an implicit `/` after a directory name (so
-- `foo.txt` < tree `foo`, since `.` is 0x2E and `/` 0x2F).  Under both rules
-- everything under `foo/` is one contiguous run sitting exactly where the tree
-- entry `foo` belongs, so one walk over the sorted index, recursing whenever a
-- path still contains a `/`, emits every tree with nothing to group first
-- (R7).  Only *within* one tree does the implicit `/` need a real sort.
--
-- The `TREE` cache-tree extension is a cache (R3): never read or written;
-- every tree is recomputed every time.
--
-- Lua shapes: a `TreeEntry` is `{mode =, name =, oid =}`; `walkTree` is a
-- closure iterator yielding those tables, `for e in trees.walkTree(r, t) do`.

local util, str, index, objects = require "util", require "str", require "index", require "objects"
local sub, find, concat = string.sub, string.find, table.concat
local failIf = util.failIf

local M = {}

---@class TreeEntry
---@field mode integer
---@field name string
---@field oid Oid

local modeTree = objects.modeTree

---git's tree order: by name, a directory compared as if it ended in `/`.
---@param entries TreeEntry[]
local function sortTreeEntries(entries)
  local key = {}
  for i = 1, #entries do
    local e = entries[i]
    key[e] = e.mode == modeTree and e.name .. "/" or e.name
  end
  util.sortStable(entries, function(a, b) return key[a] < key[b] end)
end

---The bytes of a tree object: `<octal mode> <name>\0<20 raw bytes>` per
---entry, **no leading zero** on the mode (`40000`, not `040000`) -- R1.
---@param entries TreeEntry[]
---@return string
local function formatTree(entries)
  local out = {}
  for i = 1, #entries do
    local e = entries[i]
    out[i] = objects.octalMode(e.mode) .. " " .. e.name .. "\0" .. e.oid
  end
  return concat(out)
end

---Write the tree for everything under `prefix` from 1-based `start`; its ID
---and the position of the first entry beyond it.
---@param repo Repository
---@param entries IndexEntry[]
---@return Oid, integer
local function writeTreeFrom(repo, entries, start, prefix)
  local repository = require "repository"
  local children = {}
  local i, n, plen = start, #entries, #prefix
  while i <= n and sub(entries[i].path, 1, plen) == prefix do
    local rest = sub(entries[i].path, plen + 1)
    local slash = find(rest, "/", 1, true)
    if not slash then
      children[#children + 1] = { mode = entries[i].mode, name = rest, oid = entries[i].oid }
      i = i + 1
    else
      -- A whole subdirectory: recurse over the contiguous run that shares it.
      local dir = sub(rest, 1, slash - 1)
      local o, nxt = writeTreeFrom(repo, entries, i, prefix .. dir .. "/")
      children[#children + 1] = { mode = modeTree, name = dir, oid = o }
      i = nxt
    end
  end
  sortTreeEntries(children)
  return repository.writeObject(repo, "tree", formatTree(children)), i
end

---Write the index out as a tree, and every subtree.  An unmerged entry is
---refused: a path with three stages has no single content.
---@param repo Repository
---@param idx Index
---@return Oid
function M.writeTree(repo, idx)
  for _, e in ipairs(idx.entries) do
    failIf(index.stage(e) ~= 0, "cannot write a tree: '" .. e.path ..
           "' is unmerged; resolve the conflict and stage the result")
    failIf(str.startsWith(e.path, "/") or str.contains(e.path, "//") or
           str.endsWith(e.path, "/"),
           "cannot write a tree: malformed path '" .. e.path .. "'")
  end
  local sorted = {}
  for i, e in ipairs(idx.entries) do sorted[i] = e end
  util.sortStable(sorted, index.entryLess)
  return (writeTreeFrom(repo, sorted, 1, ""))
end

---Every entry in a tree, depth first and in tree order, `name` carrying the
---full path.  A directory is yielded *before* its contents.  `descend(e)`
---decides per directory whether to walk in (nil: always) -- `log -- <path>`
---needs that, to enter only what the pathspec can reach (revwalk.lua).
---Iterative, with an explicit stack: children pushed in reverse so popping
---yields them in order.
---@param repo Repository
---@param root Oid
---@param prefix? string
---@param descend? fun(e: TreeEntry): boolean
---@return fun(): TreeEntry?
function M.walkTree(repo, root, prefix, descend)
  local repository = require "repository"
  local stack, top = {}, 0
  local function pushChildren(o, base)
    local _, data = repository.readObject(repo, o)
    local kids = {}
    for _, mode, name, ko in objects.treeEntries(data) do
      kids[#kids + 1] = { mode = mode, name = base .. name, oid = ko }
    end
    for i = #kids, 1, -1 do top = top + 1; stack[top] = kids[i] end
  end
  pushChildren(root, prefix or "")
  local last = nil   -- the entry yielded last; its children are pushed on resume,
                     -- after the caller has seen it, as the Nim iterator does
  return function()
    if last and last.mode == modeTree and (descend == nil or descend(last)) then
      pushChildren(last.oid, last.name .. "/")
    end
    if top == 0 then last = nil; return nil end
    local e = stack[top]
    stack[top] = nil
    top = top - 1
    last = e
    return e
  end
end

---Replace the index's contents with a tree's.  Stat fields stay zero: no file
---has been checked out, and a zeroed stat is "go and look" to `status`.
---@param repo Repository
---@param idx Index
---@param root Oid
function M.readTreeInto(repo, idx, root)
  local entries = {}
  for e in M.walkTree(repo, root) do
    if e.mode ~= modeTree then        -- trees are implied by their paths
      entries[#entries + 1] = index.newEntry(e.name, e.mode, e.oid)
    end
  end
  util.sortStable(entries, index.entryLess)
  idx.entries = entries
end

return M
