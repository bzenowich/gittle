-- Repository discovery, the configuration a command needs before it runs,
-- the extension gate (plan.md §6.1), and object lookup across loose files,
-- packs and alternates.
--
-- Lua shapes: a `Repository` is a table with the Nim fields; Nim's
-- `r.refs` is `repository.refs(r)`.  An object comes back as two values
-- (`readObject` -> `kind, data`; `objectInfo` -> `kind, size`), `findPacked`
-- as `pack, offset` (`nil, 0` when absent) and `peelTo` as `oid, kind, data`.
-- An abbreviation (`OidPrefix`) is its lowercase hex string.  Nim's
-- re-export of refs/refname/config/oid/objects is not reproduced: require
-- those modules directly.

local sys, oidm, objects, config = require "sys", require "oid", require "objects", require "config"
local refs, ident, path, str = require "refs", require "ident", require "path", require "str"
local util = require "util"
local sub, lower = string.sub, string.lower
local fail, failIf = util.fail, util.failIf

-- packfile requires modules that may require this one; load it on first use.
local packfile
local function pk()
  packfile = packfile or require "packfile"
  return packfile
end

local M = {}

---@class Repository
---@field gitDir string      the per-worktree directory
---@field commonDir string   where objects/ and most refs live
---@field workTree string    "" when bare
---@field prefix string      the start directory relative to workTree, ending `/`; "" at the root
---@field bare boolean
---@field cfg Config
---@field objDirs string[]   the main object directory first, then alternates
---@field packsLoaded boolean
---@field packs Pack[]
---@field refStoreCache RefStore?
---@field abbrevCache integer  0 = not computed yet

-- -- discovery -----------------------------------------------------------------

---A repository in its own right: it owns the object database.
local function looksLikeGitDir(dir)
  return sys.fileExists(path.join(dir, "HEAD")) and sys.dirExists(path.join(dir, "objects")) and
    sys.dirExists(path.join(dir, "refs"))
end

---A linked worktree's git directory: HEAD and a `commondir`, no objects.
local function looksLikeWorktreeDir(dir)
  return sys.fileExists(path.join(dir, "HEAD")) and sys.fileExists(path.join(dir, "commondir"))
end

---A `.git` *file*: "gitdir: <path>".
local function readGitLink(p)
  local text = str.strip(util.readWholeFile(p))
  if not str.startsWith(text, "gitdir:") then fail("invalid gitfile format: " .. p) end
  local target = str.strip(sub(text, 8))
  failIf(target == "", "invalid gitfile format: " .. p)
  if path.isAbsolute(target) then return target end
  return path.join(path.parentDir(p), target)
end

---Walk up looking for `.git`, or a bare repository at the directory itself.
---@return string gitDir, string workTree
local function discoverGitDir(startDir)
  local dir = path.absNorm(startDir)
  while true do
    local dotGit = path.join(dir, ".git")
    if sys.dirExists(dotGit) then
      if looksLikeGitDir(dotGit) then return dotGit, dir end
    elseif sys.fileExists(dotGit) then
      local target = readGitLink(dotGit)
      failIf(not looksLikeGitDir(target) and not looksLikeWorktreeDir(target),
        "not a git repository: " .. target .. " (from " .. dotGit .. ")")
      return target, dir
    end
    if looksLikeGitDir(dir) then return dir, "" end
    local parent = path.parentDir(dir)
    if parent == "" or parent == dir then break end
    dir = parent
  end
  fail("not a git repository (or any of the parent directories): .git")
  return "", ""
end

-- -- the extension gate (plan.md 6.1) ------------------------------------------

local anyValue = ""      -- understood whatever it is set to
local noValue = "\0"     -- understood, but no value of it can be honoured

-- name, the one value accepted, and why not otherwise.  `worktreeConfig` and
-- `relativeWorktrees` matter: a naive gate would refuse an ordinary
-- repository because someone once ran `git config --worktree`.
local knownExtensions = {
  { "noop", anyValue, "" },
  { "preciousobjects", anyValue, "" },
  { "worktreeconfig", anyValue, "" },
  { "relativeworktrees", anyValue, "" },
  { "objectformat", "sha1", "gittle implements SHA-1 only (plan.md R4)." },
  { "refstorage", "files",
    "gittle supports only the 'files' ref backend; convert with " ..
    "'git refs migrate --ref-format=files', which needs no worktrees" },
  { "compatobjectformat", noValue, "gittle cannot read a dual-hash repository." },
  { "partialclone", noValue, "gittle has no promisor remotes; every object must be present." },
  { "submodulepathconfig", noValue, "gittle does not support submodules." },
}

local function gateRefusal(key, value, why)
  return "cannot operate on this repository\n  " .. key .. " = " .. value .. "\n  " .. why
end

---`repository-version.adoc`: an extension key *or value* not understood
---means the repository must not be touched.
local function checkExtensions(r)
  local version = config.getInt(r.cfg, "core.repositoryFormatVersion", 0)
  failIf(version > 1, gateRefusal("core.repositoryFormatVersion", tostring(version),
    "gittle understands repository format versions 0 and 1."))
  for _, e in ipairs(config.withPrefix(r.cfg, "extensions")) do
    local name = lower(sub(e.key, #"extensions." + 1))
    local known = false
    for _, k in ipairs(knownExtensions) do
      if k[1] == name then
        known = true
        failIf(k[2] ~= anyValue and k[2] ~= lower(e.value), gateRefusal(e.key, e.value, k[3]))
        break
      end
    end
    failIf(not known and version >= 1, gateRefusal(e.key, e.value,
      "gittle does not know this repository extension."))
  end
end

-- -- opening -------------------------------------------------------------------

---This repository's object directory, then any `objects/info/alternates`
---(relative to objects/), which `git clone --shared` writes.
local function loadObjDirs(r)
  local main = path.join(r.commonDir, "objects")
  r.objDirs = { main }
  for _, line in ipairs(str.splitLines(util.readIfExists(main .. "/info/alternates"))) do
    local s = str.strip(line)
    if s ~= "" and sub(s, 1, 1) ~= "#" then
      r.objDirs[#r.objDirs + 1] = path.isAbsolute(s) and s or path.join(main, s)
    end
  end
end

---Open the repository.  `gitDirOpt` / `workTreeOpt` come from `--git-dir` /
---`--work-tree` or the environment; empty means discover.
---@param gitDirOpt string
---@param workTreeOpt string
---@param startDir string
---@param bareOpt boolean
---@param overrides Config
---@return Repository
function M.openRepository(gitDirOpt, workTreeOpt, startDir, bareOpt, overrides)
  ---@type Repository
  local r = { gitDir = "", commonDir = "", workTree = "", prefix = "", bare = false,
              cfg = config.newConfig(), objDirs = {}, packsLoaded = false, packs = {},
              refStoreCache = nil, abbrevCache = 0 }
  local gitDir = gitDirOpt
  if gitDir == "" then gitDir = os.getenv("GIT_DIR") or "" end
  local workTree = workTreeOpt
  if workTree == "" then workTree = os.getenv("GIT_WORK_TREE") or "" end

  if gitDir ~= "" then
    r.gitDir = path.absNorm(gitDir, startDir)
    failIf(not sys.dirExists(r.gitDir), "not a git repository: '" .. gitDir .. "'")
    r.workTree = workTree ~= "" and path.absNorm(workTree, startDir) or ""
  else
    local g, w = discoverGitDir(startDir)
    r.gitDir = g
    r.workTree = workTree ~= "" and path.absNorm(workTree, startDir) or w
  end

  -- A linked worktree keeps objects and most refs in the common directory.
  r.commonDir = r.gitDir
  local t = str.strip(util.readIfExists(path.join(r.gitDir, "commondir")))
  if t ~= "" then
    r.commonDir = path.normalize(path.isAbsolute(t) and t or path.join(r.gitDir, t))
  end

  -- Later files win: global, repository, worktree, then `-c`.  `--system`
  -- is out of scope (docs/11).
  r.cfg = config.loadConfig(config.globalConfigPath())
  config.add(r.cfg, config.loadConfig(path.join(r.commonDir, "config")))
  if config.getBool(r.cfg, "extensions.worktreeConfig", false) then
    config.add(r.cfg, config.loadConfig(path.join(r.gitDir, "config.worktree")))
  end
  config.add(r.cfg, overrides)

  checkExtensions(r)

  r.bare = bareOpt or config.getBool(r.cfg, "core.bare", r.workTree == "")
  if r.bare then r.workTree = "" end
  if r.workTree ~= "" then
    local here = path.absNorm(startDir)
    if here == r.workTree then r.prefix = ""
    elseif str.startsWith(here, r.workTree .. "/") then
      r.prefix = sub(here, #r.workTree + 2) .. "/"
    end
  end
  loadObjDirs(r)
  return r
end

-- -- object lookup -------------------------------------------------------------

---Open every pack in every object directory, once.
local function loadPacks(r)
  if r.packsLoaded then return end
  r.packsLoaded = true
  for _, objDir in ipairs(r.objDirs) do
    local packDir = path.join(objDir, "pack")
    if sys.dirExists(packDir) then
      local idxs = {}
      local names = sys.listDir(packDir)
      for _, n in ipairs(names) do
        local full = path.join(packDir, n)
        if str.endsWith(n, ".idx") and sys.fileExists(full) then idxs[#idxs + 1] = full end
      end
      table.sort(idxs)
      for _, i in ipairs(idxs) do r.packs[#r.packs + 1] = pk().openPack(i) end
    end
  end
end

---Forget the open packs and look again: `fetch` adds one mid-run.
---@param r Repository
function M.reopenPacks(r)
  for _, p in ipairs(r.packs) do pk().close(p) end
  r.packs = {}
  r.packsLoaded = false
  r.abbrevCache = 0
end

---Which pack holds the object, and where in it; `nil, 0` if none.
---@param r Repository
---@param o Oid
---@return Pack?, integer
function M.findPacked(r, o)
  loadPacks(r)
  local P = pk()
  for _, p in ipairs(r.packs) do
    local i = P.find(p, o)
    if i >= 0 then return p, P.offsetAt(p, i) end
  end
  return nil, 0
end

---The loose file holding the object, or "".
local function findLoose(r, o)
  for _, d in ipairs(r.objDirs) do
    local p = objects.loosePath(d, o)
    if sys.fileExists(p) then return p end
  end
  return ""
end

---Is the object anywhere, loose or packed?
---@param r Repository
---@param o Oid
---@return boolean
function M.hasObject(r, o) return findLoose(r, o) ~= "" or M.findPacked(r, o) ~= nil end

---Loose first, then packs -- git's order, so a freshly written object is
---visible before the next repack.  A ref-delta base may live in another
---pack, so the resolver reaches back in here.
---@param r Repository
---@param o Oid
---@return ObjectType kind, string data
function M.readObject(r, o)
  local lp = findLoose(r, o)
  if lp ~= "" then return objects.readLooseAt(lp) end
  local p, offset = M.findPacked(r, o)
  if p then
    return pk().readAt(p, offset, function(b) return M.readObject(r, b) end)
  end
  fail("object not found: " .. oidm.hex(o))
  return "bad", ""
end

---Type and size without materialising the object.
---@param r Repository
---@param o Oid
---@return ObjectType kind, integer size
function M.objectInfo(r, o)
  local lp = findLoose(r, o)
  if lp ~= "" then return objects.readLooseHeaderAt(lp) end
  local p, offset = M.findPacked(r, o)
  if p then
    return pk().typeAndSizeAt(p, offset, function(b) return M.readObject(r, b) end)
  end
  fail("object not found: " .. oidm.hex(o))
  return "bad", 0
end

---Write an object unless it is already here, packed included -- or every
---`commit` would litter loose copies of packed trees
---(`freshen_packed_object`).
---@param r Repository
---@param kind ObjectType
---@param data string
---@return Oid
function M.writeObject(r, kind, data)
  local o = objects.hash(kind, data)
  if M.hasObject(r, o) then return o end
  objects.writeLoose(r.objDirs[1], kind, data)
  return o
end

-- -- the ref store ---------------------------------------------------------------

---`core.logAllRefUpdates` is a tri-state: unset is "normal unless bare",
---`always` is every ref.
---@return LogRefsPolicy
local function logRefsPolicy(cfg, bare)
  if not config.has(cfg, "core.logAllRefUpdates") then return bare and "none" or "normal" end
  local v = lower(config.get(cfg, "core.logAllRefUpdates"))
  if v == "always" then return "always" end
  if v == "false" or v == "no" or v == "off" or v == "0" then return "none" end
  return "normal"
end

---The ref store for this repository, created on first use.
---@param r Repository
---@return RefStore
function M.refs(r)
  if r.refStoreCache == nil then
    local cfg = r.cfg
    r.refStoreCache = refs.newRefStore(r.gitDir, r.commonDir, logRefsPolicy(cfg, r.bare),
      function() return ident.getIdent(cfg, "COMMITTER") end,
      function(o)
        -- "bad" means "not in this database": no ref may point at it.
        local ok, kind = util.catch(M.objectInfo, r, o)
        if ok then return kind end
        return "bad"
      end)
  end
  return r.refStoreCache --[[@as RefStore]]
end

---The remote-tracking ref a branch follows (`remote.c:branch_get_upstream`):
---`branch.<b>.merge`, `branch.<b>.remote` and the remote's fetch refspec must
---all be there; "" otherwise.
---@param r Repository
---@param refname string
---@return string
function M.upstreamRef(r, refname)
  if not str.startsWith(refname, "refs/heads/") then return "" end
  local branch = sub(refname, #"refs/heads/" + 1)
  local merge = config.get(r.cfg, "branch." .. branch .. ".merge")
  local remote = config.get(r.cfg, "branch." .. branch .. ".remote")
  if merge == "" or remote == "" then return "" end
  if remote == "." then return merge end
  if config.get(r.cfg, "remote." .. remote .. ".fetch") == "" then return "" end
  if not str.startsWith(merge, "refs/heads/") then return "" end
  return "refs/remotes/" .. remote .. "/" .. sub(merge, #"refs/heads/" + 1)
end

---The value of a leading `<name> <value>` header line of a commit or tag;
---stops at the blank line, so never scans the message.
---@param data string
---@param name string
---@return string
function M.headerField(data, name)
  local want = name .. " "
  local i, n = 1, #data
  while i <= n do
    local eol = str.find(data, "\n", i)
    local line = eol and sub(data, i, eol - 1) or sub(data, i)
    if line == "" then break end
    if str.startsWith(line, want) then return str.strip(sub(line, #want + 1)) end
    if not eol then break end
    i = eol + 1
  end
  return ""
end

---Follow tag objects to whatever is not a tag.
---@param r Repository
---@param start Oid
---@return Oid
function M.peelTags(r, start)
  local o = start
  for _ = 0, 15 do
    if M.objectInfo(r, o) ~= "tag" then return o end
    local _, data = M.readObject(r, o)
    o = oidm.parse(M.headerField(data, "object"))
  end
  fail(oidm.hex(start) .. ": tag chain too deep")
  return o
end

---Follow a name to the type wanted: a tag to its target, a commit to its
---tree.  This is what makes `<tree-ish>` an argument type.
---@param r Repository
---@param start Oid
---@param want ObjectType
---@return Oid oid, ObjectType kind, string data
function M.peelTo(r, start, want)
  local o = start
  for _ = 0, 15 do
    local kind, data = M.readObject(r, o)
    if kind == want then return o, kind, data end
    local nxt
    if kind == "tag" then nxt = M.headerField(data, "object")
    elseif kind == "commit" and want == "tree" then nxt = M.headerField(data, "tree")
    else break end
    failIf(nxt == "", "invalid " .. kind .. " object " .. oidm.hex(o))
    o = oidm.parse(nxt)
  end
  fail(oidm.hex(start) .. ": not a " .. want)
  return o, "bad", ""
end

---Where an index entry's file lives; in a bare repository, the path as given.
---@param r Repository
---@param p string
---@return string
function M.workTreePath(r, p)
  if r.workTree ~= "" then return path.join(r.workTree, p) end
  return p
end

---The index: per-worktree, overridden by `GIT_INDEX_FILE`.
---@param r Repository
---@return string
function M.indexPath(r)
  local env = os.getenv("GIT_INDEX_FILE") or ""
  if env ~= "" then return env end
  return path.join(r.gitDir, "index")
end

---The branch HEAD names, whether or not it exists yet; "HEAD" when detached.
---@param r Repository
---@return string
function M.headRefName(r)
  local rf = refs.readRef(M.refs(r), refs.headRef)
  if rf.name ~= "" and rf.symTarget ~= "" then return rf.symTarget end
  return refs.headRef
end

---Every object whose name begins with `pre` (lowercase hex), loose and
---packed, each once.
---@param r Repository
---@param pre string
---@return Oid[]
function M.objectsMatching(r, pre)
  local result, seen = {}, {}
  local subdirs = {}
  if #pre == 1 then
    for c in ("0123456789abcdef"):gmatch(".") do subdirs[#subdirs + 1] = pre .. c end
  else
    subdirs[1] = sub(pre, 1, 2)
  end
  for _, d in ipairs(r.objDirs) do
    for _, sd in ipairs(subdirs) do
      for _, name in ipairs((sys.listDir(path.join(d, sd)))) do
        local o = oidm.tryParse(sd .. name)
        if o and oidm.matches(pre, o) and not seen[o] then
          seen[o] = true
          result[#result + 1] = o
        end
      end
    end
  end
  loadPacks(r)
  for _, p in ipairs(r.packs) do
    for o in pk().matching(p, pre) do
      if not seen[o] then
        seen[o] = true
        result[#result + 1] = o
      end
    end
  end
  return result
end

-- -- abbreviated object names ------------------------------------------------

M.minAbbrev = 4        -- git refuses anything shorter
M.fallbackAbbrev = 7   -- `FALLBACK_DEFAULT_ABBREV`

---Packed objects exactly, loose estimated as git does (`odb.c`): one fan-out
---directory times 256.
local function approximateObjectCount(r)
  loadPacks(r)
  local n = 0
  for _, p in ipairs(r.packs) do n = n + p.nObjects end
  for _, d in ipairs(r.objDirs) do n = n + #sys.listDir(path.join(d, "17")) * 256 end
  return n
end

---How long an abbreviation must be before collisions are likely:
---ceil((msb + 1) / 2), at least seven (`odb.c`).  Cached per command.
---@param r Repository
---@return integer
function M.autoAbbrev(r)
  if r.abbrevCache > 0 then return r.abbrevCache end
  local count = approximateObjectCount(r)
  local msb = -1
  while count > 0 do
    msb = msb + 1
    count = math.floor(count / 2)
  end
  r.abbrevCache = math.max(math.floor((msb + 2) / 2), M.fallbackAbbrev)
  return r.abbrevCache
end

---The shortest prefix of `o`, at least `minLen` digits, naming no other
---object (`odb.c:repo_find_unique_abbrev`): `--abbrev` is a minimum, and
---without one the minimum is `autoAbbrev`'s, as `core.abbrev=auto` has it.
---@param r Repository
---@param o Oid
---@param minLen? integer
---@return string
function M.uniqueAbbrev(r, o, minLen)
  minLen = minLen or M.autoAbbrev(r)
  local full = oidm.hex(o)
  local n = math.min(math.max(minLen, M.minAbbrev), oidm.hexLen)
  while n < oidm.hexLen do
    if #M.objectsMatching(r, sub(full, 1, n)) <= 1 then break end
    n = n + 1
  end
  return sub(full, 1, n)
end

return M
