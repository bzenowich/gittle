-- The `files` reference backend: reading, resolving and safely updating refs.
--
-- R4: one ref backend.  `reftable` is refused by the extension gate in
-- `repository`.
--
-- A name like `refs/heads/main` is, in the order a reader checks:
--
-- 1. a **loose ref** -- `$GIT_DIR/refs/heads/main`, forty hex digits and a
--    newline;
-- 2. a **packed ref** -- a line in `packed-refs`.  A loose ref shadows a
--    packed one of the same name, which is what makes packing safe;
-- 3. a **symbolic ref** -- a file holding `ref: refs/heads/main` (HEAD);
-- 4. **nothing**, which is not an error.
--
-- In a linked worktree, HEAD, the root-level pseudorefs and `refs/worktree/`,
-- `refs/bisect/`, `refs/rewritten/` live in the worktree's own git
-- directory; everything else in the common one (`refs.c:is_per_worktree_ref`).
--
-- Updating is the hard part, and most of this file:
--
-- * a write goes to `<ref>.lock` and is `rename`d into place, so a reader
--   never sees half a ref;
-- * the lock is created `O_CREAT | O_EXCL`, so a second writer fails rather
--   than interleaving (and `.lock` is a forbidden ref-name suffix);
-- * a compare-and-swap reads the old value while holding the lock;
-- * a delete looks in both places, loose and packed.
--
-- Reflogs are written here too: a ref update is the only thing that appends
-- to one.
--
-- Lua shapes: a `Ref` is a table with the Nim fields; an absent ref is one
-- whose `name` is "" (`refs.found(r)`).  `resolveRef` and `dwimRef` return
-- their tuples as multiple values.  `LogRefsPolicy` is "none", "normal" or
-- "always".  The `RefStore`'s `identFn` and `objectKindFn` are plain Lua
-- functions.  The single-update conveniences (`updateRef`, `deleteRef`,
-- `writeSymRef`) take Nim's defaulted arguments either positionally or as
-- one table of named options after the required ones.

local sys, oidm, path, str = require "sys", require "oid", require "path", require "str"
local util, refname, ident = require "util", require "refname", require "ident"
local sub = string.sub
local fail, failIf = util.fail, util.failIf

local M = {}

M.headRef = "HEAD"
M.refsPrefix = "refs/"
local packedRefsFile = "packed-refs"
local lockSuffix = ".lock"
local maxSymrefDepth = 5   -- git's own limit (`refs.c`); longer is a loop

---@class Ref
---@field name string       the full name; "" when the ref is absent
---@field oid Oid           its value; `oid.null` when symbolic
---@field symTarget string  the ref it points at, or "" when direct
---@field peeled Oid        an annotated tag's target, if packed-refs recorded it
---@field hasPeeled boolean
---@field packed boolean    it came from packed-refs

---@alias LogRefsPolicy "none"|"normal"|"always"

---@class RefStore
---@field gitDir string     this worktree's git directory
---@field commonDir string  the shared one
---@field logPolicy LogRefsPolicy
---@field identFn fun(): Ident            asked only when a reflog is written
---@field objectKindFn? fun(o: Oid): ObjectType  "bad" when the object is absent
---@field packed Ref[]
---@field packedLoaded boolean

---An absent ref, or a fresh record to fill in.
---@return Ref
local function newRef(name)
  return { name = name or "", oid = oidm.null, symTarget = "", peeled = oidm.null,
           hasPeeled = false, packed = false }
end

---Does the ref name another ref rather than an object?
---@param r Ref
---@return boolean
function M.isSymbolic(r) return r.symTarget ~= "" end

---Is the ref there at all?  Absence is a ref with no name.
---@param r Ref
---@return boolean
function M.found(r) return r.name ~= "" end

-- -- where things live ---------------------------------------------------------

---Is this ref private to one worktree?  Anything not under `refs/` (HEAD,
---ORIG_HEAD, MERGE_HEAD...) is, and three namespaces under it.
---@param name string
---@return boolean
function M.isPerWorktreeRef(name)
  if not str.startsWith(name, M.refsPrefix) then return true end
  return str.startsWith(name, "refs/worktree/") or str.startsWith(name, "refs/bisect/") or
    str.startsWith(name, "refs/rewritten/")
end

---The directory a ref lives under.
---@param s RefStore
---@param name string
---@return string
function M.baseDir(s, name)
  if M.isPerWorktreeRef(name) then return s.gitDir end
  return s.commonDir
end

---The loose file for `name`, whether or not it exists.
---@param s RefStore
---@param name string
---@return string
function M.refPath(s, name) return path.join(M.baseDir(s, name), name) end

---The reflog file under `logs/`.
---@param s RefStore
---@param name string
---@return string
function M.reflogPath(s, name) return path.join(path.join(M.baseDir(s, name), "logs"), name) end

---Always shared: packed-refs never holds a per-worktree ref.
---@param s RefStore
---@return string
function M.packedRefsPath(s) return path.join(s.commonDir, packedRefsFile) end

-- -- reading -------------------------------------------------------------------

---A loose ref file's contents: `ref: <name>` or an object ID.  Tolerant
---(R1): FETCH_HEAD carries extra columns, and some tools omit the newline.
---@return Ref
local function parseRefContents(text, p)
  local r = newRef()
  if str.startsWith(text, "ref:") then
    r.symTarget = str.strip(sub(text, 5))
    failIf(r.symTarget == "", "empty symbolic ref in " .. p)
    return r
  end
  local body = str.strip(text)
  local sp = body:find("[ \t\n]")
  if sp then body = sub(body, 1, sp - 1) end
  local o = oidm.tryParse(body)
  failIf(not o, "invalid object name in " .. p .. ": '" .. body .. "'")
  r.oid = o --[[@as Oid]]
  return r
end

---A loose ref, or an absent one.  A file that vanishes between the check
---and the read (another process packing refs) is simply absent.
---@return Ref
local function readLooseRef(s, name)
  local p = M.refPath(s, name)
  if not sys.fileExists(p) then return newRef() end
  local raw = sys.readFile(p)
  if not raw then return newRef() end
  local r = parseRefContents(raw, p)
  r.name = name
  return r
end

local function byName(a, b) return a.name < b.name end

---Parse packed-refs once per process: a header comment, then
---`<oid> <refname>` lines, each optionally followed by `^<oid>` (what the
---tag peels to).  Sorted here rather than trusting the `sorted` trait.
local function loadPackedRefs(s)
  if s.packedLoaded then return end
  s.packedLoaded = true
  local p = M.packedRefsPath(s)
  local packed = s.packed
  for lineNo, line in ipairs(str.splitLines(util.readIfExists(p))) do
    local c = sub(line, 1, 1)
    if line == "" or c == "#" then
      -- skip
    elseif c == "^" then
      failIf(#packed == 0, p .. ":" .. lineNo .. ": peel line with no ref")
      local o = oidm.tryParse(str.strip(sub(line, 2)))
      failIf(not o, p .. ":" .. lineNo .. ": invalid peeled object name")
      packed[#packed].peeled = o --[[@as Oid]]
      packed[#packed].hasPeeled = true
    else
      local sp = str.find(line, " ")
      failIf(not sp, p .. ":" .. lineNo .. ": malformed packed-refs line")
      ---@cast sp integer
      local r = newRef(str.strip(sub(line, sp + 1)))
      r.packed = true
      local o = oidm.tryParse(sub(line, 1, sp - 1))
      failIf(not o, p .. ":" .. lineNo .. ": invalid object name")
      r.oid = o --[[@as Oid]]
      packed[#packed + 1] = r
    end
  end
  util.sortStable(packed, byName)
end

---Read one ref by full name, not following symbolic refs.  Loose first.
---Absent is a Ref with `name == ""` (see `found`).
---@param s RefStore
---@param name string
---@return Ref
function M.readRef(s, name)
  local r = readLooseRef(s, name)
  if r.name ~= "" then return r end
  loadPackedRefs(s)
  local packed = s.packed
  local lo, hi = 1, #packed + 1
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    local n = packed[mid].name
    if n == name then return packed[mid]
    elseif n < name then lo = mid + 1
    else hi = mid end
  end
  return r
end

---Follow symbolic refs to the object ID at the end of the chain.  A dangling
---symref (HEAD in an empty repository) is `false`, with `finalName` the
---branch that would be created.
---@param s RefStore
---@param name string
---@return boolean found, string finalName, Oid oid
function M.resolveRef(s, name)
  local current = name
  for _ = 1, maxSymrefDepth do
    local r = M.readRef(s, current)
    if r.name == "" then return false, current, oidm.null end
    if r.symTarget ~= "" then
      current = r.symTarget
    else
      return true, current, r.oid
    end
  end
  fail("too many levels of symbolic refs starting at " .. name)
  return false, "", oidm.null
end

-- -- iteration -----------------------------------------------------------------

---Nim's `walkDirRec(dir, relative = true)`: every regular file below `dir`,
---as a path relative to it; directories followed, symlinks neither yielded
---nor followed.
local function walkFiles(dir, rel, out)
  local names, kinds = sys.listDir(dir)
  for i = 1, #names do
    local r = rel == "" and names[i] or rel .. "/" .. names[i]
    if kinds[i] == "file" then out[#out + 1] = r
    elseif kinds[i] == "dir" then walkFiles(dir .. "/" .. names[i], r, out) end
  end
  return out
end

---Every ref under `prefix` (default `refs/`), loose and packed merged,
---sorted by name.  Both worktree-private and shared refs are included.
---@param s RefStore
---@param prefix? string
---@return Ref[]
function M.allRefs(s, prefix)
  prefix = prefix or M.refsPrefix
  local seen, result = {}, {}
  local bases = { s.commonDir }
  if s.gitDir ~= s.commonDir then bases[2] = s.gitDir end
  for _, base in ipairs(bases) do
    for _, rel in ipairs(walkFiles(path.join(base, prefix), "", {})) do
      if not str.endsWith(rel, lockSuffix) then
        local name = prefix .. rel
        if not seen[name] then
          local r = readLooseRef(s, name)
          if r.name ~= "" then
            seen[name] = true
            result[#result + 1] = r
          end
        end
      end
    end
  end
  loadPackedRefs(s)
  for _, r in ipairs(s.packed) do
    if str.startsWith(r.name, prefix) and not seen[r.name] then result[#result + 1] = r end
  end
  return util.sortStable(result, byName)
end

-- -- the DWIM search order -----------------------------------------------------

---`refs.c:ref_rev_parse_rules`, in order; `@` marks where the short name
---goes.  The order is why a tag beats a branch of the same name.
M.revParseRules = { "", M.refsPrefix, "refs/tags/", "refs/heads/",
                    "refs/remotes/", "refs/remotes/@/HEAD" }
local rules = M.revParseRules

local function refExists(s, name) return M.readRef(s, name).name ~= "" end

---One rule with the short name substituted: `refs/remotes/@/HEAD` and
---`origin` make `refs/remotes/origin/HEAD`.  The only place that is written.
---@param rule string
---@param name string
---@return string
function M.expandRule(rule, name)
  if rule == "" then return name end
  if str.endsWith(rule, "/HEAD") then return sub(rule, 1, #rule - 6) .. name .. "/HEAD" end
  return rule .. name
end

---`expandRule` backwards: the short name this rule would have expanded into
---`full`, or "".
local function matchRule(rule, full)
  if str.endsWith(rule, "/HEAD") then
    local head = sub(rule, 1, #rule - 6)
    if str.startsWith(full, head) and str.endsWith(full, "/HEAD") then
      return sub(full, #head + 1, #full - 5)
    end
  elseif str.startsWith(full, rule) then
    return sub(full, #rule + 1)
  end
  return ""
end

---Every full name a short name could mean, in git's order.  A one-level
---candidate must look like a pseudoref, so a stray file `master` in the git
---directory never answers for `master`.
local function refCandidates(name)
  local out = {}
  for _, rule in ipairs(rules) do
    local c = M.expandRule(rule, name)
    if str.startsWith(c, M.refsPrefix) or refname.isValidRefname(c, true) then out[#out + 1] = c end
  end
  return out
end

---The shortest name that still means this ref
---(`refs.c:refs_shorten_unambiguous_ref`): a rule's short name is accepted
---only if no earlier rule (any other rule, under `strict`) turns it into a
---ref that exists.
---@param s RefStore
---@param full string
---@param strict? boolean
---@return string
function M.shortenRef(s, full, strict)
  for i = #rules, 2, -1 do
    local short = matchRule(rules[i], full)
    if short ~= "" then
      local ambiguous = false
      local upto = strict and #rules or i - 1
      for j = 1, upto do
        if j ~= i and refExists(s, M.expandRule(rules[j], short)) then
          ambiguous = true
          break
        end
      end
      if not ambiguous then return short end
    end
  end
  return full
end

---The full name a short name means, without following it (`reflog HEAD`
---needs HEAD's own log); "" when nothing matches.
---@param s RefStore
---@param name string
---@return string
function M.expandRefName(s, name)
  for _, c in ipairs(refCandidates(name)) do
    if refExists(s, c) then return c end
  end
  return ""
end

---A name a human typed, as a full ref name and its value, trying git's
---rules in git's order.
---@param s RefStore
---@param name string
---@return boolean found, string full, Oid oid
function M.dwimRef(s, name)
  for _, c in ipairs(refCandidates(name)) do
    local found, full, o = M.resolveRef(s, c)
    if found then return true, full, o end
  end
  return false, "", oidm.null
end

-- -- reflog --------------------------------------------------------------------

---Collapse whitespace runs to single spaces and trim (`refs.c:copy_reflog_msg`):
---a reflog entry is one line by construction.
---@param msg string
---@return string
function M.normalizeReflogMsg(msg)
  local m = msg:gsub("^[ \t\v\r\n\f]+", ""):gsub("[ \t\v\r\n\f]+", " ")
  return (m:gsub(" $", ""))
end

---`core.logAllRefUpdates`: does a new ref of this name get a log?
local function shouldAutocreateReflog(s, name)
  local p = s.logPolicy
  if p == "always" then return true end
  if p == "none" then return false end
  return str.startsWith(name, "refs/heads/") or str.startsWith(name, "refs/remotes/") or
    str.startsWith(name, "refs/notes/") or name == M.headRef
end

---Would an update to `name` produce a reflog entry?
---@param s RefStore
---@param name string
---@return boolean
function M.willWriteReflog(s, name)
  return sys.fileExists(M.reflogPath(s, name)) or shouldAutocreateReflog(s, name)
end

---Append one entry, creating the log only where the policy (or `force`)
---says to; an existing log is always appended to.
local function appendReflog(s, name, oldOid, newOid, msg, force)
  local p = M.reflogPath(s, name)
  local exists = sys.fileExists(p)
  if not exists and not force and not shouldAutocreateReflog(s, name) then return end
  if not exists then sys.mkdirAll(path.parentDir(p)) end
  local line = oidm.hex(oldOid) .. " " .. oidm.hex(newOid) .. " " .. ident.format(s.identFn())
  local m = M.normalizeReflogMsg(msg)
  if m ~= "" then line = line .. "\t" .. m end
  local f, err = io.open(p, "ab")
  if not f then fail("cannot open '" .. p .. "': " .. tostring(err)) end
  ---@cast f file*
  f:write(line, "\n")
  f:close()
end

-- -- writing -------------------------------------------------------------------
--
-- Every write is a transaction, even a single one: `update-ref --stdin`,
-- fetch and push need all-or-nothing batches, and building the one-ref case
-- on the batch case keeps one code path.
--
--   prepare   take every lock, verify every old value, decide what to write
--   commit    rename every lock into place
--   abort     drop every lock, changing nothing
--
-- Locks are taken in sorted name order, so two processes updating the same
-- pair cannot each hold one (O_EXCL never waits; both would fail).

---@alias RefUpdateKind "set"|"delete"|"setSymbolic"

---@class RefUpdate
---@field kind RefUpdateKind
---@field name string
---@field newOid Oid
---@field newTarget string
---@field oldOid Oid
---@field haveOldOid boolean  an expected value was given (null = must not exist)
---@field logOld Oid          the reflog's old value when not the current one (`branch -m`)
---@field haveLogOld boolean
---@field noDeref boolean     act on this ref itself, not on what it points at
---@field forceLog boolean    write a reflog whatever the policy (`refs/stash`)
---@field noLog boolean       write no reflog (clone populating a repository)
---@field msg string

---@class RefLock
---@field path string
---@field lockPath string
---@field fd integer   -1 once closed
---@field held boolean

---@class RefPlan
---@field target string
---@field logBefore Oid
---@field noop boolean
---@field alias string
---@field before Oid
---@field content string
---@field delete boolean
---@field forceLog boolean
---@field noLog boolean
---@field msg string

---@class RefTransaction
---@field store RefStore
---@field updates RefUpdate[]
---@field locks RefLock[]
---@field plans RefPlan[]
---@field state "open"|"prepared"|"closed"

-- -- locks

---Give a lock up without writing.
local function rollback(l)
  if l.held then
    if l.fd >= 0 then sys.close(l.fd); l.fd = -1 end
    sys.unlink(l.lockPath)
    l.held = false
  end
end

---`refs/heads/a` and `refs/heads/a/b` cannot both exist; say so by name
---rather than as a `mkdir` failure.
local function checkNoDirFileConflict(s, name)
  local prefix = ""
  for _, part in ipairs(str.split(name, "/")) do
    if prefix ~= "" and sys.fileExists(M.refPath(s, prefix)) then
      fail("cannot lock ref '" .. name .. "': '" .. prefix .. "' exists and is not a directory")
    end
    prefix = prefix == "" and part or prefix .. "/" .. part
  end
  if sys.dirExists(M.refPath(s, name)) then
    fail("cannot lock ref '" .. name .. "': there are refs beneath it")
  end
end

---Take `<ref>.lock` with `O_CREAT | O_EXCL`: the entire mutual-exclusion
---mechanism.  It fails at once rather than wait.
---@return RefLock
local function lockRef(s, name)
  checkNoDirFileConflict(s, name)
  local p = M.refPath(s, name)
  local l = { path = p, lockPath = p .. lockSuffix, fd = -1, held = false }
  sys.mkdirAll(path.parentDir(p))
  local fd, e = sys.open(l.lockPath, sys.O_WRONLY + sys.O_CREAT + sys.O_EXCL, 438)
  if not fd then
    if e == sys.EEXIST then
      fail("cannot lock ref '" .. name .. "': another gittle or git holds " ..
           l.lockPath .. ", or one crashed and left it behind")
    end
    fail("cannot lock ref '" .. name .. "': " .. sys.strerror(e))
  end
  l.fd = fd --[[@as integer]]
  l.held = true
  return l
end

---Fill the lock file, leaving it a lock.
local function writeLock(l, content)
  failIf(not sys.write(l.fd, content), "short write to " .. l.lockPath)
  local rc = sys.close(l.fd)
  l.fd = -1
  failIf(rc ~= 0, "cannot close " .. l.lockPath)
end

---`rename` is atomic: a reader sees the old value or the new one.
local function commitLock(l)
  local ok, err = sys.rename(l.lockPath, l.path)
  if not ok then fail("cannot rename " .. l.lockPath .. ": " .. tostring(err)) end
  l.held = false
end

---Release a lock whose ref was just deleted.
local function releaseAfterDelete(l)
  if l.fd >= 0 then sys.close(l.fd); l.fd = -1 end
  sys.unlink(l.lockPath)
  l.held = false
end

-- -- packed-refs and leftovers

---Replace packed-refs wholesale under its own `.lock`: one file holds every
---shared ref, so two unlocked writers would lose one's changes.
local function writePackedRefs(s, text)
  local p = M.packedRefsPath(s)
  local lockPath = p .. lockSuffix
  local fd, e = sys.open(lockPath, sys.O_WRONLY + sys.O_CREAT + sys.O_EXCL, 438)
  if not fd then
    if e == sys.EEXIST then fail("cannot lock " .. p .. ": it is already locked") end
    fail("cannot lock " .. p .. ": " .. sys.strerror(e))
  end
  sys.close(fd)
  local ok, err = pcall(function()
    sys.writeFile(lockPath, text)
    local rok, rerr = sys.rename(lockPath, p)
    if not rok then fail("cannot rename " .. lockPath .. ": " .. tostring(rerr)) end
  end)
  if not ok then
    sys.unlink(lockPath)
    error(err, 0)
  end
end

---Remove `names` from packed-refs.  The header does not claim `peeled`:
---this writer copies peel lines through and never computes one.
local function rewritePackedRefsWithout(s, names)
  loadPackedRefs(s)
  local drop = {}
  for _, n in ipairs(names) do drop[n] = true end
  local keep, removedAny = {}, false
  for _, r in ipairs(s.packed) do
    if drop[r.name] then removedAny = true else keep[#keep + 1] = r end
  end
  if not removedAny then return end
  local text = { "# pack-refs with: sorted \n" }
  for _, r in ipairs(keep) do
    text[#text + 1] = oidm.hex(r.oid) .. " " .. r.name .. "\n"
    if r.hasPeeled then text[#text + 1] = "^" .. oidm.hex(r.peeled) .. "\n" end
  end
  writePackedRefs(s, table.concat(text))
  s.packed = keep
end

---Remove the directories a deleted ref left empty, stopping at `refs/`.
local function pruneEmptyRefDirs(s, name)
  local dir = path.parentDir(M.refPath(s, name))
  local stopAt = path.join(M.baseDir(s, name), "refs")
  while #dir > #stopAt and str.startsWith(dir, stopAt) do
    if #sys.listDir(dir) > 0 then break end
    if not sys.rmdir(dir) then break end
    dir = path.parentDir(dir)
  end
end

-- -- the transaction

---An empty transaction over the store.
---@param s RefStore
---@return RefTransaction
function M.newTransaction(s)
  return { store = s, updates = {}, locks = {}, plans = {}, state = "open" }
end

---A RefUpdate with every field Nim would zero-initialise filled in.
---@param u table
---@return RefUpdate
local function normalizeUpdate(u)
  return {
    kind = u.kind or "set", name = u.name or "", newOid = u.newOid or oidm.null,
    newTarget = u.newTarget or "", oldOid = u.oldOid or oidm.null,
    haveOldOid = u.haveOldOid or false, logOld = u.logOld or oidm.null,
    haveLogOld = u.haveLogOld or false, noDeref = u.noDeref or false,
    forceLog = u.forceLog or false, noLog = u.noLog or false, msg = u.msg or "",
  }
end

---Queue a change (a table with `RefUpdate`'s fields; omitted ones default).
---Nothing is locked or checked until `prepare`.
---@param tx RefTransaction
---@param update table
function M.add(tx, update)
  local u = normalizeUpdate(update)
  failIf(tx.state ~= "open", "ref transaction is no longer open")
  failIf(not refname.isValidRefname(u.name, true), "invalid ref name: '" .. u.name .. "'")
  -- git spells a delete as an update to the null ID (`update-ref --stdin`).
  if u.kind == "set" and u.newOid == oidm.null then u.kind = "delete" end
  if u.kind == "setSymbolic" then
    failIf(not refname.isValidRefname(u.newTarget, true),
      "invalid ref target: '" .. u.newTarget .. "'")
  end
  tx.updates[#tx.updates + 1] = u
end

---Drop every lock.  Safe before `prepare`, and safe twice.
---@param tx RefTransaction
function M.abort(tx)
  for _, l in ipairs(tx.locks) do rollback(l) end
  tx.locks = {}
  tx.plans = {}
  tx.state = "closed"
end

local function isBranch(name) return str.startsWith(name, "refs/heads/") end

---A ref must name an object that exists, and a branch a commit
---(`refs.c:ref_transaction_commit`).
local function checkNewValue(s, u, target)
  if u.kind ~= "set" or s.objectKindFn == nil then return end
  local kind = s.objectKindFn(u.newOid)
  failIf(kind == "bad", "trying to write ref '" .. u.name .. "' with nonexistent object " ..
    oidm.hex(u.newOid))
  failIf(kind ~= "commit" and isBranch(target), "trying to write non-commit object " ..
    oidm.hex(u.newOid) .. " to branch '" .. target .. "'")
end

---The compare half of compare-and-swap, run with the lock held.
local function verifyOld(s, u, name)
  if not u.haveOldOid then return end
  local resolved, _, current = M.resolveRef(s, name)
  if u.oldOid == oidm.null then
    failIf(resolved, "cannot lock ref '" .. u.name .. "': reference already exists")
  else
    failIf(not resolved, "cannot lock ref '" .. u.name .. "': unable to resolve reference '" ..
      u.name .. "'")
    failIf(current ~= u.oldOid, "cannot lock ref '" .. u.name .. "': is at " ..
      oidm.hex(current) .. " but expected " .. oidm.hex(u.oldOid))
  end
end

---Decide one update's plan, taking its lock.
local function planUpdate(tx, s, u)
  local p = { msg = u.msg, target = u.name, forceLog = u.forceLog, noLog = u.noLog,
              logBefore = oidm.null, noop = false, alias = "", before = oidm.null,
              content = "", delete = false }
  -- Following a symref is the default for every kind of update; only
  -- `noDeref` acts on the named ref itself.
  if not u.noDeref then
    local depth = 0
    while true do
      local rf = M.readRef(s, p.target)
      if rf.name == "" or rf.symTarget == "" then break end
      if p.alias == "" then p.alias = p.target end
      depth = depth + 1
      failIf(depth > maxSymrefDepth, "too many levels of symbolic refs starting at " .. u.name)
      p.target = rf.symTarget
    end
  end
  -- git's "special hack" (`files-backend.c:commit_ref_update`,
  -- `refs.c:split_head_update`): any update to the branch HEAD is on is
  -- logged to HEAD as well, however the branch was named.
  if p.alias == "" and p.target ~= M.headRef then
    local _, headTarget = M.resolveRef(s, M.headRef)
    if headTarget == p.target then p.alias = M.headRef end
  end

  local lock = lockRef(s, p.target)
  tx.locks[#tx.locks + 1] = lock
  checkNewValue(s, u, p.target)
  verifyOld(s, u, p.target)
  p.before = select(3, M.resolveRef(s, p.target))
  p.logBefore = u.haveLogOld and u.logOld or p.before

  if u.kind == "set" then
    p.content = oidm.hex(u.newOid) .. "\n"
    -- Writing the value a ref already has is no change and gets no log
    -- (`files-backend.c:lock_ref_for_update`) -- unless the ref is itself
    -- symbolic, when an ID written into it detaches it.
    local cur = M.readRef(s, p.target)
    p.noop = cur.name ~= "" and cur.symTarget == "" and p.before == u.newOid
  elseif u.kind == "setSymbolic" then
    p.content = "ref: " .. u.newTarget .. "\n"
  else
    p.delete = true
  end
  tx.plans[#tx.plans + 1] = p
end

---Take every lock and check every precondition.  Once this returns, `commit`
---cannot fail for any reason gittle can foresee.
---@param tx RefTransaction
function M.prepare(tx)
  failIf(tx.state ~= "open", "ref transaction is no longer open")
  local s = tx.store
  util.sortStable(tx.updates, byName)
  for i = 2, #tx.updates do
    failIf(tx.updates[i].name == tx.updates[i - 1].name,
      "multiple updates for ref '" .. tx.updates[i].name .. "' are not allowed")
  end
  local ok, err = pcall(function()
    for _, u in ipairs(tx.updates) do planUpdate(tx, s, u) end
    -- If anything will write a reflog, resolve the identity now: an unset
    -- `user.email` found after the first rename would half-apply the batch.
    for _, p in ipairs(tx.plans) do
      if not p.delete and not p.noLog and
         (p.forceLog or M.willWriteReflog(s, p.target) or
          (p.alias ~= "" and M.willWriteReflog(s, p.alias))) then
        s.identFn()
        break
      end
    end
    tx.state = "prepared"
  end)
  if not ok then
    M.abort(tx)
    error(err, 0)
  end
end

---Make every prepared change visible, then record it.  Reflogs are appended
---after the renames, so a log never claims a change that did not happen.
---@param tx RefTransaction
function M.commit(tx)
  failIf(tx.state ~= "prepared", "ref transaction has not been prepared")
  local s = tx.store
  local deleted = {}
  for i, p in ipairs(tx.plans) do
    local l = tx.locks[i]
    if p.noop then
      rollback(l)
    elseif p.delete then
      sys.unlink(l.path)
      releaseAfterDelete(l)
      deleted[#deleted + 1] = p.target
    else
      writeLock(l, p.content)
      commitLock(l)
    end
  end
  tx.locks = {}

  -- One rewrite for the whole batch (a `fetch --prune` deletes many).
  if #deleted > 0 then rewritePackedRefsWithout(s, deleted) end

  for _, p in ipairs(tx.plans) do
    if p.delete then
      -- The reflog goes with the ref; HEAD's own log survives and records it.
      sys.unlink(M.reflogPath(s, p.target))
      pruneEmptyRefDirs(s, p.target)
      if p.alias ~= "" then appendReflog(s, p.alias, p.before, oidm.null, p.msg) end
    elseif not p.noLog then
      local after = select(3, M.resolveRef(s, p.target))
      if not p.noop then appendReflog(s, p.target, p.logBefore, after, p.msg, p.forceLog) end
      if p.alias ~= "" then appendReflog(s, p.alias, p.before, after, p.msg) end
    end
  end
  tx.state = "closed"
end

---Run a single change as a transaction of one, aborting on any failure.
local function withTransaction(s, update)
  local tx = M.newTransaction(s)
  local ok, err = pcall(function()
    M.add(tx, update)
    M.prepare(tx)
    M.commit(tx)
  end)
  if not ok then
    M.abort(tx)
    error(err, 0)
  end
end

-- -- single-update conveniences ----------------------------------------------

---Point `name` at `newOid`, following it if it is a symbolic ref; `noDeref`
---detaches HEAD.  The optional arguments may be given positionally (Nim's
---order) or as one table: `updateRef(s, n, o, {msg = "x", noDeref = true})`.
---@param s RefStore
---@param name string
---@param newOid Oid
---@param oldOid? Oid|table  or the options table
---@param checkOld? boolean
---@param msg? string
---@param logOld? Oid
---@param haveLogOld? boolean
---@param noDeref? boolean
---@param forceLog? boolean
---@param noLog? boolean
function M.updateRef(s, name, newOid, oldOid, checkOld, msg, logOld, haveLogOld,
                     noDeref, forceLog, noLog)
  local o
  if type(oldOid) == "table" then o = oldOid
  else
    o = { oldOid = oldOid, checkOld = checkOld, msg = msg, logOld = logOld,
          haveLogOld = haveLogOld, noDeref = noDeref, forceLog = forceLog, noLog = noLog }
  end
  withTransaction(s, { kind = "set", name = name, newOid = newOid, oldOid = o.oldOid,
    haveOldOid = o.checkOld, msg = o.msg, logOld = o.logOld, haveLogOld = o.haveLogOld,
    noDeref = o.noDeref, forceLog = o.forceLog, noLog = o.noLog })
end

---Remove `name` wherever it is stored, loose and packed.  Optional arguments
---positionally or as a table `{oldOid=, checkOld=, noDeref=, msg=}`.
---@param s RefStore
---@param name string
---@param oldOid? Oid|table
---@param checkOld? boolean
---@param noDeref? boolean
---@param msg? string
function M.deleteRef(s, name, oldOid, checkOld, noDeref, msg)
  local o
  if type(oldOid) == "table" then o = oldOid
  else o = { oldOid = oldOid, checkOld = checkOld, noDeref = noDeref, msg = msg } end
  withTransaction(s, { kind = "delete", name = name, oldOid = o.oldOid,
    haveOldOid = o.checkOld, noDeref = o.noDeref, msg = o.msg })
end

---Make `name` itself a symbolic ref to `target` (never dereferenced, or a
---symref could never be repointed).  `msg` may instead be `{msg=, noLog=}`.
---@param s RefStore
---@param name string
---@param target string
---@param msg? string|table
---@param noLog? boolean
function M.writeSymRef(s, name, target, msg, noLog)
  if type(msg) == "table" then msg, noLog = msg.msg, msg.noLog end
  withTransaction(s, { kind = "setSymbolic", name = name, newTarget = target,
    noDeref = true, msg = msg, noLog = noLog })
end

---A store over a repository's ref directories; `identFn` is asked for the
---committer only when a reflog is actually written.
---@param gitDir string
---@param commonDir string
---@param policy LogRefsPolicy
---@param identFn fun(): Ident
---@param objectKindFn? fun(o: Oid): ObjectType
---@return RefStore
function M.newRefStore(gitDir, commonDir, policy, identFn, objectKindFn)
  return { gitDir = gitDir, commonDir = commonDir, logPolicy = policy,
           identFn = identFn, objectKindFn = objectKindFn, packed = {},
           packedLoaded = false }
end

return M
