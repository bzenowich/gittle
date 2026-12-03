-- `status`: what is different, in four output formats.
--
-- The computation is two diffs and a walk: **staged** is HEAD's tree against
-- the index, **unstaged** the index against the working tree, **untracked**
-- the working tree minus the index and the ignore rules.  The diffs come from
-- diffcore and the walk from dir.lua, so this module is about presentation.
--
-- Every path gets two letters `XY`: X what the index did since HEAD, Y what
-- the working tree did since the index (` M`, `M `, `MM`…).  With `-u normal`
-- a directory holding nothing tracked collapses to `dir/`.  A conflicted path
-- has no stage-0 entry, so both diffs skip it and it is read straight from
-- the index; which stages exist is the whole report, a table indexed by
-- bitmask (`wt-status.c:wt_shortstatus_unmerged`).
--
-- Lua shapes: `Entry.x`/`.y` are one-character strings; `stageModes` and
-- `stageOids` are 1-based arrays of three (index s for stage s).  Enums are
-- strings: UntrackedMode "no"|"normal"|"all"; StatusFormat
-- "long"|"short"|"porcelainV1"|"porcelainV2"; `op` is sequencer's Operation
-- ("none"|"merge"|"cherryPick"|"revert"|"rebase").
--
-- diffcore, sequencer, revision, revwalk, refs and color are required lazily:
-- diffcore → diff → status is a load-time cycle.

local util, str, oidm, objects = require "util", require "str", require "oid", require "objects"
local index, pathspec, ignore = require "index", require "pathspec", require "ignore"
local dir, pathm, bit = require "dir", require "path", require "bit"
local sub, find, concat = string.sub, string.find, table.concat

local M = {}

---@class Tracking
---@field upstream string   the short name, or "" when none is configured
---@field gone boolean      configured, but the remote-tracking ref is absent
---@field ahead integer
---@field behind integer

---@alias UntrackedMode "no"|"normal"|"all"
---@alias StatusFormat "long"|"short"|"porcelainV1"|"porcelainV2"

---@class StatusEntry
---@field path string
---@field x string          index-vs-HEAD; " " is "same"
---@field y string          worktree-vs-index
---@field headMode integer
---@field indexMode integer
---@field workMode integer
---@field headOid Oid
---@field indexOid Oid
---@field stagemask integer   bit s-1 set when stage s exists; 0 when merged
---@field stageModes integer[]  [1..3]
---@field stageOids Oid[]       [1..3]

---@class Status
---@field entries StatusEntry[]
---@field untracked string[]
---@field branch string
---@field detached boolean
---@field headDesc string
---@field tracking Tracking
---@field headOid Oid
---@field initial boolean
---@field op string
---@field opHead string
---@field opBranch string
---@field opOnto string
---@field opDone string[]
---@field opTodo string[]

local headsPrefix = "refs/heads/"

---A fresh Entry (Nim's `Entry(path: …)`, whose chars default to NUL; every
---caller sets x and y).
---@return StatusEntry
local function newEntry(p, x, y)
  return { path = p, x = x or "\0", y = y or "\0", headMode = 0, indexMode = 0,
           workMode = 0, headOid = oidm.null, indexOid = oidm.null, stagemask = 0,
           stageModes = { 0, 0, 0 }, stageOids = { oidm.null, oidm.null, oidm.null } }
end

---A Tracking with nothing configured.
---@return Tracking
local function noTracking() return { upstream = "", gone = false, ahead = 0, behind = 0 } end

-- Which stages exist, as a bitmask, and the short and long names
-- (`wt-status.c:wt_shortstatus_unmerged`, `wt_status_unmerged_status_string`).
local unmergedTable = {
  [1] = { "DD", "both deleted:" }, [2] = { "AU", "added by us:" },
  [3] = { "UD", "deleted by them:" }, [4] = { "UA", "added by them:" },
  [5] = { "DU", "deleted by us:" }, [6] = { "AA", "both added:" },
  [7] = { "UU", "both modified:" } }

---The two letters and the long label for an unmerged mask.
---@return string letters, string label
local function unmergedRow(mask)
  local r = unmergedTable[mask]
  if r then return r[1], r[2] end
  return "UU", "unmerged:"
end

---Does the index hold anything inside this directory?  Binary search for
---where `dir/` would sort: everything under it is one contiguous run.
---@param idx Index
local function hasTrackedUnder(idx, d)
  local pre = d .. "/"
  local entries = idx.entries
  local lo, hi = 1, #entries + 1
  while lo < hi do
    local mid = bit.rshift(lo + hi, 1)
    if entries[mid].path < pre then lo = mid + 1 else hi = mid end
  end
  return lo <= #entries and str.startsWith(entries[lo].path, pre)
end

---`-u normal`: replace the contents of the *shallowest* wholly-untracked
---directory with the directory itself.
local function collapseUntracked(idx, paths)
  local seen = {}
  for _, p in ipairs(paths) do
    -- A nested repository arrives as `name/` and collapses into the
    -- directories above it like any file (`dir.c:treat_directory`); its own
    -- trailing `/` is the last cut tried, so alone it comes back unchanged.
    local cut
    local at = find(p, "/", 1, true)
    while at do
      if not hasTrackedUnder(idx, sub(p, 1, at - 1)) then cut = at; break end
      at = find(p, "/", at + 1, true)
    end
    local name = cut and sub(p, 1, cut) or p
    if #seen == 0 or seen[#seen] ~= name then seen[#seen + 1] = name end
  end
  return seen
end

---Where a branch stands against its configured upstream: two reachability
---counts, which is why nothing asks twice.
---@param repo Repository
---@param branch string
---@return Tracking
function M.trackingOf(repo, branch)
  local repository, refs = require "repository", require "refs"
  local t = noTracking()
  local up = repository.upstreamRef(repo, branch)
  if #up == 0 then return t end
  local store = repository.refs(repo)
  t.upstream = refs.shortenRef(store, up)
  local hereFound, _, here = refs.resolveRef(store, branch)
  local thereFound, _, there = refs.resolveRef(store, up)
  if not thereFound then
    t.gone = true
  elseif hereFound then
    local revwalk = require "revwalk"
    t.ahead = revwalk.countRange(repo, here, there)
    t.behind = revwalk.countRange(repo, there, here)
  end
  return t
end

---The todo lines re-rendered with abbreviated IDs
---(`wt-status.c:read_rebase_todolist` calls `format_todo_line`).
local function shortenTodo(repo, lines)
  local repository = require "repository"
  local out = {}
  for _, line in ipairs(lines) do
    local f = str.splitWhitespace(line)
    if #f >= 2 then
      local rest = #f > 2 and " " .. concat(f, " ", 3) or ""
      out[#out + 1] = f[1] .. " " ..
        repository.uniqueAbbrev(repo, oidm.parse(f[2])) .. rest
    end
  end
  return out
end

---The non-blank lines of a state file.
local function stateLines(repo, name)
  local sequencer = require "sequencer"
  local out = {}
  for _, line in ipairs(str.splitLines(sequencer.readState(repo, name))) do
    if #str.strip(line) > 0 then out[#out + 1] = line end
  end
  return out
end

---The whole model, in the order the two letters are defined.
---@param repo Repository
---@param idx Index
---@param ps Pathspec
---@param untracked UntrackedMode
---@return Status
function M.computeStatus(repo, idx, ps, untracked)
  local repository, refs = require "repository", require "refs"
  local diffcore, sequencer = require "diffcore", require "sequencer"
  local st = { entries = {}, untracked = {}, branch = "", detached = false,
               headDesc = "", tracking = noTracking(), headOid = oidm.null,
               initial = false, op = "none", opHead = "", opBranch = "",
               opOnto = "", opDone = {}, opTodo = {} }
  local hFound, _, hOid = refs.resolveRef(repository.refs(repo), "HEAD")
  st.branch = repository.headRefName(repo)
  if str.startsWith(st.branch, headsPrefix) then
    st.branch = sub(st.branch, #headsPrefix + 1)
  else
    st.detached = true
    st.headDesc = require("revision").headDescription(repo)
  end
  st.initial = not hFound
  if hFound then st.headOid = hOid end
  st.tracking = M.trackingOf(repo, repository.headRefName(repo))

  local headTree = oidm.null
  if hFound then headTree = repository.peelTo(repo, hOid, "tree") end

  -- Conflicted paths first, straight out of the index.
  local byPath, slotOf, conflicted = {}, {}, {}
  local u = nil
  for _, e in ipairs(idx.entries) do
    local s = index.stage(e)
    if s ~= 0 and pathspec.matches(ps, e.path) then
      if u == nil or e.path ~= u.path then
        if u then byPath[#byPath + 1] = u end
        u = newEntry(e.path)
        conflicted[e.path] = true
        local wst = index.statPath(repository.workTreePath(repo, e.path))
        if wst then u.workMode = index.modeForFile(wst) end
      end
      u.stagemask = bit.bor(u.stagemask, bit.lshift(1, s - 1))
      u.stageModes[s] = objects.canonMode(e.mode)
      u.stageOids[s] = e.oid
    end
  end
  if u then byPath[#byPath + 1] = u end
  for i, b in ipairs(byPath) do
    local letters = unmergedRow(b.stagemask)
    b.x, b.y = sub(letters, 1, 1), sub(letters, 2, 2)
    slotOf[b.path] = i
  end

  -- The two diffs meet in one entry per path: `MM` is a path in both.
  local function slot(p)
    local i = slotOf[p]
    if i then return byPath[i] end
    local b = newEntry(p, " ", " ")
    byPath[#byPath + 1] = b
    slotOf[p] = #byPath
    return b
  end

  for _, p in ipairs(diffcore.pairsTreeIndex(repo, headTree, idx, ps)) do
    if not conflicted[p.path] and diffcore.changed(repo, p) then
      local b = slot(p.path)
      b.x = diffcore.status(p)
      b.headMode, b.indexMode = p.oldMode, p.newMode
      b.headOid, b.indexOid = p.oldOid, p.newOid
    end
  end

  -- A staged path's working-tree mode is the index's unless the unstaged
  -- pass says otherwise; porcelain v2 prints all three modes.
  for _, b in ipairs(byPath) do
    if b.stagemask == 0 then b.workMode = b.indexMode end
  end

  for _, p in ipairs(diffcore.pairsIndexWork(repo, idx, ps)) do
    if not conflicted[p.path] and diffcore.changed(repo, p) then
      local b = slot(p.path)
      b.y = diffcore.status(p)
      b.workMode = p.newMode
      if b.x == " " then
        -- Not staged: HEAD and the index agree, and this pair's old side is both.
        b.headMode, b.indexMode = p.oldMode, p.oldMode
        b.headOid, b.indexOid = p.oldOid, p.oldOid
      end
    end
  end

  util.sortStable(byPath, function(a, b) return a.path < b.path end)
  st.entries = byPath

  st.op = sequencer.currentOp(repo)
  if st.op == "none" then
    -- A multi-commit pick refused before its first commit has a todo list
    -- and no CHERRY_PICK_HEAD, and is still in progress
    -- (`sequencer.c:sequencer_get_last_command`); opHead stays empty.
    local todo = sequencer.readState(repo, pathm.join(sequencer.sequencerDir, "todo"))
    todo = todo:gsub("^%s+", "")
    if str.startsWith(todo, "pick ") or str.startsWith(todo, "p ") then st.op = "cherryPick"
    elseif str.startsWith(todo, "revert ") then st.op = "revert" end
  end
  if st.op == "cherryPick" or st.op == "revert" then
    local o = sequencer.stateOid(repo, st.op == "cherryPick" and "CHERRY_PICK_HEAD"
                                       or "REVERT_HEAD")
    if o ~= oidm.null then
      st.opHead = repository.uniqueAbbrev(repo, o)
    end
  elseif st.op == "rebase" then
    local rebaseDir = sequencer.rebaseDir
    local name = str.strip(sequencer.readState(repo, pathm.join(rebaseDir, "head-name")))
    if str.startsWith(name, headsPrefix) then st.opBranch = sub(name, #headsPrefix + 1) end
    local onto = str.strip(sequencer.readState(repo, pathm.join(rebaseDir, "onto")))
    if #onto == oidm.hexLen then
      st.opOnto = repository.uniqueAbbrev(repo, oidm.parse(onto))
    end
    st.opDone = shortenTodo(repo, stateLines(repo, pathm.join(rebaseDir, "done")))
    st.opTodo = shortenTodo(repo, stateLines(repo, pathm.join(rebaseDir, "git-rebase-todo")))
  end

  if untracked ~= "no" then
    local ig = ignore.newIgnore(repo)
    local found = dir.walkWorkTree(repo, idx, ig, ps)
    st.untracked = untracked == "all" and found or collapseUntracked(idx, found)
    -- A directory under a name the index has as a file is not shown -- that
    -- file is reported deleted (`read-cache.c:index_name_is_other`).
    local kept = {}
    for _, p in ipairs(st.untracked) do
      if not (str.endsWith(p, "/") and index.isTracked(idx, sub(p, 1, -2))) then
        kept[#kept + 1] = p
      end
    end
    st.untracked = kept
  end
  return st
end

-- ---------------------------------------------------------------------------
-- Rendering: one walk, four formats
-- ---------------------------------------------------------------------------
--
-- Every format is a header, then *sections* (an optional heading and one row
-- per path), then for the long format a closing sentence.  The formats differ
-- in which of four buckets a path lands in:
--
-- | bucket | long | porcelain v2 | short, porcelain v1 |
-- |---|---|---|---|
-- | 1 | staged | every merged path, `1 …` | *every* path, `XY f` |
-- | 2 | unmerged | every unmerged path, `u …` | -- |
-- | 3 | unstaged | -- | -- |
-- | 4 | untracked | untracked, `? f` | untracked, `?? f` |
--
-- (1-based here; the Nim numbers them 0..3.)

local sectionHeadings = { "Changes to be committed", "Unmerged paths",
                          "Changes not staged for commit", "Untracked files" }
-- `wt-status.c:wt_status_diff_status_string`, padded to a column below.
local changeLabels = { A = "new file:", M = "modified:", D = "deleted:",
                       T = "typechange:", U = "unmerged:" }
local labelWidth = 12

---The long format's label for a change letter, padded to the column.
local function labelFor(c) return str.alignLeft(changeLabels[c] or "unknown:", labelWidth) end

---Porcelain v2 spells "unchanged" as `.` so every field is non-blank.
local function dotted(c) return c == " " and "." or c end

---One porcelain-v2 record.  A `u` record has four modes (three stages and the
---worktree) and three IDs; a `1` record three modes and two IDs.  `N...` is
---the rename score: gittle detects no renames.
---@param e StatusEntry
local function v2Row(e, p)
  local u = e.stagemask ~= 0
  local modes = u and { e.stageModes[1], e.stageModes[2], e.stageModes[3], e.workMode }
                  or { e.headMode, e.indexMode, e.workMode }
  local oids = u and e.stageOids or { e.headOid, e.indexOid }
  local f = { u and "u" or "1", dotted(e.x) .. dotted(e.y), "N..." }
  for _, m in ipairs(modes) do f[#f + 1] = objects.formatMode(m) end
  for _, o in ipairs(oids) do f[#f + 1] = oidm.hex(o) end
  f[#f + 1] = p
  return concat(f, " ")
end

---`Your branch is up to date with 'origin/main'.` and its siblings, shared
---with `checkout` (`wt-status.c:wt_status_print_tracking`).  "" when there is
---no upstream.
---@param t Tracking
---@return string
function M.trackingLine(t)
  if #t.upstream == 0 then return "" end
  local name = t.upstream
  if t.gone then return "Your branch is based on '" .. name .. "', but the upstream is gone.\n" end
  local function commits(n) return n .. (n == 1 and " commit" or " commits") end
  if t.ahead == 0 and t.behind == 0 then
    return "Your branch is up to date with '" .. name .. "'.\n"
  elseif t.behind == 0 then
    return "Your branch is ahead of '" .. name .. "' by " .. commits(t.ahead) .. ".\n"
  elseif t.ahead == 0 then
    return "Your branch is behind '" .. name .. "' by " .. commits(t.behind) ..
           ", and can be fast-forwarded.\n"
  end
  -- The plural follows the *sum* (`remote.c`, the `Q_()` around this string).
  return "Your branch and '" .. name .. "' have diverged,\nand have " ..
         t.ahead .. " and " .. t.behind .. " different commit" ..
         (t.ahead + t.behind == 1 and "" or "s") .. " each, respectively.\n"
end

---Which operation is in progress and where it stands
---(`wt-status.c:wt_longstatus_print_state`).
---@param st Status
local function inProgressBlock(st, unmerged)
  local op = st.op
  if op == "none" then return "" end
  local out = {}
  if op == "merge" then
    out[1] = unmerged and "You have unmerged paths.\n"
             or "All conflicts fixed but you are still merging.\n"
  elseif op == "cherryPick" or op == "revert" then
    local noun = op == "cherryPick" and "cherry-picking" or "reverting"
    out[1] = st.opHead == "" and ((op == "cherryPick" and "Cherry-pick" or "Revert")
                                  .. " currently in progress.\n")
             or "You are currently " .. noun .. " commit " .. st.opHead .. ".\n"
  elseif op == "rebase" then
    -- One sentence, two halves, `$` where the plural `s` goes
    -- (`wt-status.c:show_rebase_information`): the *last* two done, the
    -- *next* two to do.
    for _, row in ipairs {
        { st.opDone, true, "Last command$ done", "command$ done" },
        { st.opTodo, false, "Next command$ to do", "remaining command$" } } do
      local lines, isDone, label, noun = row[1], row[2], row[3], row[4]
      local n = #lines
      local s = n == 1 and "" or "s"
      if n == 0 then
        out[#out + 1] = "No commands " .. (isDone and "done" or "remaining") .. ".\n"
      else
        out[#out + 1] = str.replace(label, "$", s) .. " (" .. n .. " " ..
                        str.replace(noun, "$", s) .. "):\n"
        local shown = math.min(2, n)
        local start = isDone and n - shown or 0
        for k = 1, shown do out[#out + 1] = "   " .. lines[start + k] .. "\n" end
      end
    end
    out[#out + 1] = #st.opBranch > 0 and
      ("You are currently rebasing branch '" .. st.opBranch .. "' on '" .. st.opOnto .. "'.\n")
      or "You are currently rebasing.\n"
  end
  out[#out + 1] = "\n"
  return concat(out)
end

---Where HEAD is, in each format's own words.  The machine formats print it
---only under `-b`; the long format always does.
---@param st Status
---@param fmt StatusFormat
local function header(st, fmt, branch, sep)
  if fmt ~= "long" and not branch then return "" end
  local t = st.tracking
  if fmt == "porcelainV2" then
    -- The last two fields are omitted *entirely* with no upstream.
    local fields = {
      { "oid", st.initial and "(initial)" or oidm.hex(st.headOid) },
      { "head", st.detached and "(detached)" or st.branch } }
    if #t.upstream > 0 then
      fields[#fields + 1] = { "upstream", t.upstream }
      if not t.gone then fields[#fields + 1] = { "ab", "+" .. t.ahead .. " -" .. t.behind } end
    end
    local out = {}
    for i, f in ipairs(fields) do out[i] = "# branch." .. f[1] .. " " .. f[2] .. sep end
    return concat(out)
  elseif fmt == "short" or fmt == "porcelainV1" then
    if st.detached then return "## HEAD (no branch)" .. sep end
    if st.initial then return "## No commits yet on " .. st.branch .. sep end
    -- `## main...origin/main [ahead 1, behind 2]`; no bracket when level.
    local ab = {}
    if t.gone then ab[#ab + 1] = "gone" end
    if t.ahead > 0 then ab[#ab + 1] = "ahead " .. t.ahead end
    if t.behind > 0 then ab[#ab + 1] = "behind " .. t.behind end
    return "## " .. st.branch ..
           (#t.upstream > 0 and "..." .. t.upstream or "") ..
           (#ab > 0 and " [" .. concat(ab, ", ") .. "]" or "") .. sep
  end
  local result
  if st.op == "rebase" and #st.opOnto > 0 then
    result = "interactive rebase in progress; onto " .. st.opOnto .. "\n"
  elseif st.detached then
    result = st.headDesc .. "\n"
  else
    result = "On branch " .. st.branch .. "\n"
    local track = M.trackingLine(t)
    if #track > 0 then result = result .. track .. "\n" end
  end
  if st.initial then result = result .. "\nNo commits yet\n\n" end
  return result
end

---The report, in whichever of the four formats was asked for.  `prefix` is
---the directory paths are printed relative to ("" for the root -- porcelain
---v1's promise; `wt-status.c:wt_porcelain_print` clears `relative_paths` for
---v1 and the v2 printer does not).  `branch` is `-b`.
---@param st Status
---@param fmt StatusFormat
---@param untracked UntrackedMode
---@param prefix string
---@param branch? boolean
---@param nulTerm? boolean
---@param color? boolean
---@return string
function M.renderStatus(st, fmt, untracked, prefix, branch, nulTerm, color)
  local long = fmt == "long"
  local v2 = fmt == "porcelainV2"
  local sep = nulTerm and "\0" or "\n"

  -- Relative, and quoted except under `-z`.
  local function pathField(p)
    local rel = pathspec.relativeTo(p, prefix)
    if nulTerm then return rel end
    return util.quotePath(rel)
  end

  local rows = { {}, {}, {}, {} }
  local function add(i, s) local r = rows[i]; r[#r + 1] = s end
  for _, e in ipairs(st.entries) do
    local p = pathField(e.path)
    local u = e.stagemask ~= 0
    if v2 then add(u and 2 or 1, v2Row(e, p))
    elseif not long then add(1, e.x .. e.y .. " " .. p)
    elseif u then
      local _, label = unmergedRow(e.stagemask)
      add(2, str.alignLeft(label, labelWidth + 5) .. p)
    else
      if e.x ~= " " then add(1, labelFor(e.x) .. p) end
      if e.y ~= " " then add(3, labelFor(e.y) .. p) end
    end
  end
  for _, p in ipairs(st.untracked) do
    add(4, (long and "" or v2 and "? " or "?? ") .. pathField(p))
  end

  local out = { header(st, fmt, branch, sep) }
  if long then out[#out + 1] = inProgressBlock(st, #rows[2] > 0) end
  -- git's palette: staged green; unmerged, unstaged and untracked red.  Only
  -- the long format paints.
  local c = (long and color) and require "color" or nil
  local sectionColor = c and { c.cGreen, c.cRed, c.cRed, c.cRed } or {}
  for i, group in ipairs(rows) do
    if #group > 0 then
      if long then out[#out + 1] = sectionHeadings[i] .. ":\n" end
      for _, line in ipairs(group) do
        if not long then out[#out + 1] = line .. sep
        elseif c then out[#out + 1] = "\t" .. sectionColor[i] .. line .. c.cReset .. "\n"
        else out[#out + 1] = "\t" .. line .. "\n" end
      end
      if long then out[#out + 1] = "\n" end
    end
  end
  if long then
    -- The closing sentence, about what was *not* printed above.
    if untracked == "no" and #rows[1] > 0 then out[#out + 1] = "Untracked files not listed\n" end
    if #rows[1] == 0 then
      if #rows[2] > 0 or #rows[3] > 0 then out[#out + 1] = "no changes added to commit\n"
      elseif #st.untracked > 0 then
        out[#out + 1] = "nothing added to commit but untracked files present\n"
      elseif st.initial or untracked == "no" then out[#out + 1] = "nothing to commit\n"
      else out[#out + 1] = "nothing to commit, working tree clean\n" end
    end
  end
  return concat(out)
end

---The long format alone, for `commit` and `stash` editor templates.
---@param st Status
---@param untracked UntrackedMode
---@param prefix string
---@return string
function M.longStatus(st, untracked, prefix)
  return M.renderStatus(st, "long", untracked, prefix)
end

return M
