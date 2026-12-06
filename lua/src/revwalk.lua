-- The revision walk: which commits, in which order.
--
-- git's default order -- and gittle's -- is **commit-date order**: a priority
-- queue keyed by committer timestamp, newest first, seeded with the starting
-- commits, popping each commit's parents in as it goes.  `--topo-order` and
-- `--date-order` were cut in the third minimisation pass (docs/minimize-3.md),
-- so the only order is the streaming one.
--
-- **Exclusion is not filtering**: `^B` paints B and its whole ancestry
-- uninteresting as it is met, and the walk stops when nothing interesting is
-- left, plus five more pops for skewed clocks (`revision.c:limit_list`,
-- `SLOP`).  **Path limiting is history simplification**
-- (`revision.c:simplify_commit`): a commit whose tree matches some parent's
-- under the pathspec is hidden and only that parent followed.  The long-form
-- explanation is in src/revwalk.nim.
--
-- Lua-specific shapes, chosen for `log --all` over ~80k commits:
--
-- * **Flags** (`Table[Oid, set[WalkFlag]]`) are one table oid -> integer
--   bitmask (`bit.bor`/`bit.band`): a number per commit, no set objects.
-- * **CommitMeta** (tree, parents, date) is three *parallel* tables keyed by
--   the interned oid -- `mTree`, `mParents`, `mDate` -- so caching a commit
--   costs no record table of its own, only its parents array.  It is read
--   with `commitobj.parseMeta`, which never builds identities or copies the
--   message.
-- * **The heap** is a binary heap over three parallel arrays (date, order,
--   oid) written here: a push allocates nothing.  It pops the newest date
--   first and, within a date, the earliest insertion, as the Nim's `<` does.
-- * **Iterators** (`walk`) are closures for a generic `for`.

local bit, objects, commitobj = require "bit", require "objects", require "commitobj"
local oidm, util = require "oid", require "util"
local band, bor = bit.band, bit.bor

local function repository() return require "repository" end
local function pathspec() return require "pathspec" end

local M = {}

local slopSize = 5   -- `revision.c:SLOP`

-- WalkFlag, as bits.  fAdded: its parents have been queued (`revision.c:ADDED`).
local fSeen, fUninteresting, fLeft, fAdded = 1, 2, 4, 8

-- ---------------------------------------------------------------------------
-- The heap
-- ---------------------------------------------------------------------------

---@class RevHeap
---@field n integer
---@field d number[]    dates
---@field o integer[]   insertion order
---@field k Oid[]       the commits

---An empty heap.
---@return RevHeap
local function newHeap() return { n = 0, d = {}, o = {}, k = {} } end

-- Does slot i come out before slot j?  Newest date first; insertion order
-- within a tie.
local function before(h, i, j)
  local di, dj = h.d[i], h.d[j]
  if di ~= dj then return di > dj end
  return h.o[i] < h.o[j]
end

local function swap(h, i, j)
  local d, o, k = h.d, h.o, h.k
  d[i], d[j] = d[j], d[i]
  o[i], o[j] = o[j], o[i]
  k[i], k[j] = k[j], k[i]
end

---Add an item.
---@param h RevHeap
---@param date number
---@param order integer
---@param o Oid
local function heapPush(h, date, order, o)
  local i = h.n + 1
  h.n = i
  h.d[i], h.o[i], h.k[i] = date, order, o
  while i > 1 do
    local p = math.floor(i / 2)
    if not before(h, i, p) then break end
    swap(h, i, p)
    i = p
  end
end

---Remove and return the first item: oid, date, order.
---@param h RevHeap
---@return Oid, number, integer
local function heapPop(h)
  local d, o, k = h.d, h.o, h.k
  local rk, rd, ro = k[1], d[1], o[1]
  local n = h.n
  d[1], o[1], k[1] = d[n], o[n], k[n]
  d[n], o[n], k[n] = nil, nil, nil
  n = n - 1
  h.n = n
  local i = 1
  while true do
    local l = 2 * i
    if l > n then break end
    local c = l
    if l + 1 <= n and before(h, l + 1, l) then c = l + 1 end
    if not before(h, c, i) then break end
    swap(h, i, c)
    i = c
  end
  return rk, rd, ro
end

-- ---------------------------------------------------------------------------
-- The walk's state
-- ---------------------------------------------------------------------------

---@class RevEntry
---@field oid Oid
---@field commit Commit?   nil until the walk yields it to a caller
---@field left boolean     for `--left-right`
---@field show boolean     survived simplification and the commit filters
---@field parents Oid[]    pruned by simplification

---@class RevWalk
---@field repo table
---@field queue RevHeap
---@field flags table<Oid, integer>
---@field mTree table<Oid, Oid>
---@field mParents table<Oid, Oid[]>
---@field mDate table<Oid, number>
---@field simplified table<Oid, table>   {show = bool, follow = Oid[]}
---@field counter integer
---@field firstParent boolean
---@field paths table          Pathspec
---@field limiting boolean
---@field minParents integer
---@field maxParents integer   -1 = no limit
---@field maxAge number        `--since`; -1 = none
---@field minAge number        `--until`; -1 = none

---A walk over the repository with nothing queued and no limits.
---@param repo table
---@return RevWalk
function M.newRevWalk(repo)
  return {
    repo = repo, queue = newHeap(), flags = {}, mTree = {}, mParents = {},
    mDate = {}, simplified = {}, counter = 0,
    firstParent = false, paths = pathspec().parsePathspec({}, ""),
    limiting = false, minParents = 0, maxParents = -1, maxAge = -1, minAge = -1,
  }
end

---Read and parse a commit object.
---@param repo table
---@param o Oid
---@return Commit
function M.readCommit(repo, o)
  local _, data = repository().readObject(repo, o)
  return commitobj.parseCommit(data)
end

---`HEAD is now at 1630431 The subject`, for `checkout --detach` and
---`reset --hard`.
---@param repo table
---@param o Oid
---@return string
function M.headLine(repo, o)
  local r = repository()
  return "HEAD is now at " .. r.uniqueAbbrev(repo, o) .. " " ..
    commitobj.subject(M.readCommit(repo, o).message)
end

---A commit's tree, parents and date, read once and cached.
---@param w RevWalk
---@param o Oid
---@return Oid tree, Oid[] parents, number date
local function meta(w, o)
  local t = w.mTree[o]
  if t then return t, w.mParents[o], w.mDate[o] end
  local _, data = repository().readObject(w.repo, o)
  local tree, parents, date = commitobj.parseMeta(data)
  w.mTree[o], w.mParents[o], w.mDate[o] = tree, parents, date
  return tree, parents, date
end

---Just the parents (cached).
local function parentsOf(w, o)
  local p = w.mParents[o]
  if p then return p end
  local _, ps = meta(w, o)
  return ps
end

---Add a commit to the queue, or add to what is known about it.  The flags
---belong to the commit, not the queue entry: that is how a commit queued as
---interesting becomes uninteresting before it is popped.
---@param w RevWalk
---@param o Oid
---@param uninteresting? boolean
---@param left? boolean
function M.push(w, o, uninteresting, left)
  local f = w.flags[o] or 0
  if uninteresting then f = bor(f, fUninteresting) end
  if left then f = bor(f, fLeft) end
  if band(f, fSeen) ~= 0 then w.flags[o] = f; return end
  w.flags[o] = bor(f, fSeen)
  w.counter = w.counter + 1
  local _, _, date = meta(w, o)
  heapPush(w.queue, date, w.counter, o)
end

---Was this commit excluded?
---@param w RevWalk
---@param o Oid
---@return boolean
function M.isUninteresting(w, o) return band(w.flags[o] or 0, fUninteresting) ~= 0 end

---Paint a commit's whole ancestry uninteresting at once, stopping where the
---mark is already set (`revision.c:mark_parents_uninteresting`).
---@param w RevWalk
---@param o Oid
function M.markUninteresting(w, o)
  local stack = {}
  for i, p in ipairs(parentsOf(w, o)) do stack[i] = p end
  local flags = w.flags
  while #stack > 0 do
    local p = stack[#stack]
    stack[#stack] = nil
    local f = flags[p] or 0
    if band(f, fUninteresting) == 0 then
      flags[p] = bor(f, fUninteresting)
      for _, q in ipairs(parentsOf(w, p)) do stack[#stack + 1] = q end
    end
  end
end

---A starting point named on the command line, as opposed to a parent found
---during the walk.
---@param w RevWalk
---@param o Oid
---@param uninteresting? boolean
---@param left? boolean
function M.start(w, o, uninteresting, left)
  M.push(w, o, uninteresting, left)
  if uninteresting then M.markUninteresting(w, o) end
end

-- ---------------------------------------------------------------------------
-- The object walk
-- ---------------------------------------------------------------------------

---Pre-order, in tree-entry order: the tree, then each entry, a subtree fully
---before its next sibling (`list-objects.c:process_tree`).  `emit = nil`
---only marks everything seen (the excluded side).  Gitlinks are skipped.
---@param repo table
---@param root Oid
---@param path string
---@param seen table<Oid, boolean>
---@param emit? fun(o: Oid, p: string)
local function walkObjects(repo, root, path, seen, emit)
  if seen[root] then return end
  seen[root] = true
  if emit then emit(root, path) end
  local _, data = repository().readObject(repo, root)
  for _, mode, name, o in objects.treeEntries(data) do
    local t = objects.modeType(mode)
    if t == "tree" then
      walkObjects(repo, o, path == "" and name or path .. "/" .. name, seen, emit)
    elseif t ~= "commit" and not seen[o] then
      seen[o] = true
      if emit then emit(o, path == "" and name or path .. "/" .. name) end
    end
  end
end

---The edge: the trees of the shown commits' excluded parents, marked seen
---whole (`list-objects.c:mark_edges_uninteresting`).
---@param repo table
---@param w RevWalk
---@param commits Oid[]
---@param seen table<Oid, boolean>
local function edgeTrees(repo, w, commits, seen)
  for _, o in ipairs(commits) do
    for _, p in ipairs(parentsOf(w, o)) do
      if M.isUninteresting(w, p) then walkObjects(repo, (meta(w, p)), "", seen) end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Comparing two trees under a pathspec
-- ---------------------------------------------------------------------------

---Does this tree contain any path the pathspec matches?  Descends only into
---directories `mightMatchDir` allows (trees.walkTree with that predicate).
local function anyMatchingUnder(repo, tree, prefix, ps)
  local P = pathspec()
  local _, data = repository().readObject(repo, tree)
  for _, mode, name, o in objects.treeEntries(data) do
    local full = prefix .. name
    if objects.modeType(mode) ~= "tree" then
      if P.matches(ps, full) then return true end
    end
    if mode == objects.modeTree and P.mightMatchDir(ps, full) then
      if anyMatchingUnder(repo, o, full .. "/", ps) then return true end
    end
  end
  return false
end

---Read a tree into parallel arrays plus a name -> first index map.
local function collect(repo, t)
  local _, data = repository().readObject(repo, t)
  local modes, names, oids, at = {}, {}, {}, {}
  local n = 0
  for _, mode, name, o in objects.treeEntries(data) do
    n = n + 1
    modes[n], names[n], oids[n] = mode, name, o
    if not at[name] then at[name] = n end
  end
  return modes, names, oids, at
end

---Do these two trees differ anywhere the pathspec reaches?  Identical IDs
---settle a whole subtree in one comparison.
---@param repo table
---@param a Oid
---@param b Oid
---@param ps table
---@param prefix? string
---@return boolean
function M.treesDiffer(repo, a, b, ps, prefix)
  prefix = prefix or ""
  if a == b then return false end
  local P = pathspec()
  if P.isEmpty(ps) then return true end
  local am, an, ao, aAt = collect(repo, a)
  local bm, bn, bo, bAt = collect(repo, b)

  -- One entry with no counterpart: it appeared or vanished.
  local function side(mode, o, path)
    if objects.modeType(mode) == "tree" then
      return P.mightMatchDir(ps, path) and anyMatchingUnder(repo, o, path .. "/", ps)
    end
    return P.matches(ps, path)
  end

  for i = 1, #an do
    local path = prefix .. an[i]
    local j = bAt[an[i]]
    if not j then
      if side(am[i], ao[i], path) then return true end
    elseif not (am[i] == bm[j] and ao[i] == bo[j]) then
      if objects.modeType(am[i]) == "tree" and objects.modeType(bm[j]) == "tree" then
        if P.mightMatchDir(ps, path) and
           M.treesDiffer(repo, ao[i], bo[j], ps, path .. "/") then return true end
      elseif side(am[i], ao[i], path) or side(bm[j], bo[j], path) then
        return true
      end
    end
  end
  for j = 1, #bn do
    if not aAt[bn[j]] and side(bm[j], bo[j], prefix .. bn[j]) then return true end
  end
  return false
end

---Would the walk show this commit under `ps`?  `show <commit> -- <path>`
---asks it with no walk around it.  A merge is shown only if it differs from
---every parent.
---@param repo table
---@param c Commit
---@param ps table
---@return boolean
function M.changesPaths(repo, c, ps)
  if pathspec().isEmpty(ps) then return true end
  if #c.parents == 0 then return anyMatchingUnder(repo, c.tree, "", ps) end
  for _, p in ipairs(c.parents) do
    local pt = repository().peelTo(repo, p, "tree")
    if not M.treesDiffer(repo, c.tree, pt, ps) then return false end
  end
  return true
end

-- ---------------------------------------------------------------------------
-- The walk
-- ---------------------------------------------------------------------------

---History simplification for one commit: show it?  which parents follow?
---Memoised under a pathspec.
---@return boolean show, Oid[] follow
local function simplify(w, o)
  local s = w.simplified[o]
  if s then return s.show, s.follow end
  local tree, parents = meta(w, o)
  if not w.limiting then return true, parents end
  local show, follow = true, parents
  if #parents == 0 then
    show = anyMatchingUnder(w.repo, tree, "", w.paths)
  else
    -- With `--first-parent` only the first parent is compared
    -- (`revision.c:try_to_simplify_commit`).  git's *irrelevant* excluded
    -- parents (`relevant_commit`) are not modelled: gittle paints exclusion
    -- eagerly where git paints only what it has parsed (src/revwalk.nim).
    for k, p in ipairs(parents) do
      if k > 1 and w.firstParent then break end
      if not M.treesDiffer(w.repo, tree, (meta(w, p)), w.paths) then
        show, follow = false, { p }
        break
      end
    end
  end
  w.simplified[o] = { show = show, follow = follow }
  return show, follow
end

---Queue an interesting commit's simplified parents, once
---(`revision.c:process_parents`; the ADDED flag makes it idempotent).  The
---walk calls it on each commit it pops.
---`--first-parent` stops the traversal, not the commit's parent list.
local function processParents(w, o)
  local f = w.flags[o] or 0
  if band(f, bor(fAdded, fUninteresting)) ~= 0 then return end
  w.flags[o] = bor(f, fAdded)
  local _, follow = simplify(w, o)
  local left = band(f, fLeft) ~= 0
  for k, p in ipairs(follow) do
    if w.firstParent and k > 1 then break end
    M.push(w, p, false, left)
  end
end

---Is nothing left in the queue that could still be shown?
local function everybodyUninteresting(w)
  local q, flags = w.queue, w.flags
  for i = 1, q.n do
    if band(flags[q.k[i]] or 0, fUninteresting) == 0 then return false end
  end
  return true
end

---One pass of `revision.c:limit_list`, as a closure returning the next
---RevEntry (shown or not) or nil.
local function rawWalk(w)
  local slop = slopSize
  local lastDate = math.huge
  local q, flags = w.queue, w.flags
  local done = false
  return function()
    while not done and q.n > 0 do
      local o = heapPop(q)
      local _, parents, date = meta(w, o)
      local f = flags[o] or 0

      -- `--since` is a boundary: older commits count as excluded.
      if w.maxAge ~= -1 and date < w.maxAge then
        f = bor(f, fUninteresting)
        flags[o] = f
      end

      if band(f, fUninteresting) ~= 0 then
        for _, p in ipairs(parents) do
          M.push(w, p, true)
          M.markUninteresting(w, p)
        end
        if q.n == 0 then done = true; return nil end
        if lastDate <= q.d[1] or not everybodyUninteresting(w) then
          slop = slopSize
        else
          slop = slop - 1
          if slop <= 0 then done = true; return nil end
        end
      else
        processParents(w, o)
        local show, follow = simplify(w, o)
        local left = band(f, fLeft) ~= 0
        local np = #parents
        if w.minParents > 0 and np < w.minParents then show = false end
        if w.maxParents >= 0 and np > w.maxParents then show = false end
        if show then lastDate = date end
        -- `--until` is a filter, not a boundary.
        if w.minAge ~= -1 and date > w.minAge then show = false end
        -- The parents yielded are the *pruned* ones: what `%P` and `Merge:`
        -- print under a pathspec.  Rewriting them to the nearest shown
        -- ancestor is `--parents`, cut in docs/minimize-3.md.
        return { oid = o, left = left, show = show, parents = follow }
      end
    end
    return nil
  end
end

---The commits, in date order: `for e in revwalk.walk(w) do`.  Each RevEntry
---has `commit` filled in.  It streams: nothing is held, so `log -1` on a
---repository with a hundred thousand commits reads one.
---@param w RevWalk
---@return fun(): RevEntry?
function M.walk(w)
  local repo, source = w.repo, rawWalk(w)
  return function()
    while true do
      local e = source()
      if not e then return nil end
      if e.show then
        e.commit = M.readCommit(repo, e.oid)
        return e
      end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Reachability: merge bases, ancestry, ahead/behind
-- ---------------------------------------------------------------------------
--
-- `commit.c:paint_down_to_common`: walk both sides in date order painting
-- each commit with the side that reached it; one painted by both is a common
-- ancestor, reported and then marked stale.  Stop when only stale commits
-- remain.

local pSide1, pSide2, pStale = 1, 2, 4

---Every common ancestor of `one` and `twos` not below another one (may
---still hold redundant entries when `twos` has several members).
local function paintDownToCommon(repo, one, twos)
  for _, t in ipairs(twos) do if t == one then return { one } end end
  local R = repository()
  local flags, heap, counter = {}, newHeap(), 0
  local mParents, mDate = {}, {}
  local function load(o)
    if not mDate[o] then
      local _, data = R.readObject(repo, o)
      local _, parents, date = commitobj.parseMeta(data)
      mParents[o], mDate[o] = parents, date
    end
  end
  -- Queue whenever the paint *changed*, even if popped before.
  local function enqueue(o, f)
    local had = flags[o] or 0
    if bor(had, f) == had then return end
    flags[o] = bor(had, f)
    counter = counter + 1
    load(o)
    heapPush(heap, mDate[o], counter, o)
  end
  enqueue(one, pSide1)
  for _, t in ipairs(twos) do enqueue(t, pSide2) end

  local result = {}
  while heap.n > 0 do
    local live = false
    for i = 1, heap.n do
      if band(flags[heap.k[i]], pStale) == 0 then live = true; break end
    end
    if not live then break end
    local o = heapPop(heap)
    local f = flags[o]
    if band(f, 3) == 3 and band(f, pStale) == 0 then
      result[#result + 1] = o
      f = bor(f, pStale)
      flags[o] = f
    end
    for _, p in ipairs(mParents[o]) do enqueue(p, f) end
  end
  return result
end

---Every object reachable from `wants` and not from `haves`, tags and commits
---first: what a push sends.
---@param repo table
---@param wants Oid[]
---@param haves Oid[]
---@return Oid[]
function M.objectsBetween(repo, wants, haves)
  local R = repository()
  local w = M.newRevWalk(repo)
  local tags = {}
  for _, h in ipairs(haves) do
    if R.hasObject(repo, h) then M.start(w, (R.peelTo(repo, h, "commit")), true) end
  end
  for _, o in ipairs(wants) do
    if R.objectInfo(repo, o) == "tag" then tags[#tags + 1] = o end
    M.start(w, (R.peelTo(repo, o, "commit")))
  end
  local commits = {}
  for e in M.walk(w) do commits[#commits + 1] = e.oid end

  local seen = {}
  edgeTrees(repo, w, commits, seen)
  local objs = {}
  util.extend(objs, tags)
  util.extend(objs, commits)
  local emit = function(x) objs[#objs + 1] = x end
  for _, o in ipairs(commits) do walkObjects(repo, (meta(w, o)), "", seen, emit) end
  return objs
end

---Is `a` reachable from `b`?  (`commit-reach.c:repo_in_merge_bases`)
---@param repo table
---@param a Oid
---@param b Oid
---@return boolean
function M.isAncestor(repo, a, b)
  if a == b then return true end
  for _, m in ipairs(paintDownToCommon(repo, a, { b })) do
    if m == a then return true end
  end
  return false
end

---The best common ancestors, redundant ones removed (`commit.c:remove_redundant`).
---@param repo table
---@param a Oid
---@param rest Oid[]
---@return Oid[]
function M.mergeBases(repo, a, rest)
  local found = paintDownToCommon(repo, a, rest)
  if #found <= 1 or #rest <= 1 then return found end
  local out = {}
  for i, x in ipairs(found) do
    local redundant = false
    for j, y in ipairs(found) do
      if i ~= j and M.isAncestor(repo, x, y) then redundant = true; break end
    end
    if not redundant then out[#out + 1] = x end
  end
  return out
end

---The single best common ancestor, or `oid.null` when there is none.
---@param repo table
---@param a Oid
---@param b Oid
---@return Oid
function M.mergeBase(repo, a, b) return M.mergeBases(repo, a, { b })[1] or oidm.null end

---Every commit reachable from `tips`, never entering `exclude`: a set
---`{oid = true}`.
---@param repo table
---@param tips Oid[]
---@param exclude? table<Oid, boolean>
---@return table<Oid, boolean>
function M.ancestry(repo, tips, exclude)
  exclude = exclude or {}
  local R = repository()
  local result, stack = {}, {}
  for i, t in ipairs(tips) do stack[i] = t end
  while #stack > 0 do
    local o = stack[#stack]
    stack[#stack] = nil
    if not result[o] and not exclude[o] then
      result[o] = true
      local _, data = R.readObject(repo, o)
      local _, parents = commitobj.parseMeta(data)
      for _, p in ipairs(parents) do stack[#stack + 1] = p end
    end
  end
  return result
end

---How many commits `tip` has that `other` does not (`other..tip`).
---@param repo table
---@param tip Oid
---@param other Oid
---@return integer
function M.countRange(repo, tip, other)
  local n = 0
  for _ in pairs(M.ancestry(repo, { tip }, M.ancestry(repo, { other }))) do n = n + 1 end
  return n
end

return M
