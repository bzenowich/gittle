-- Fetching: the ref map, the pack, and the report.
--
-- `clone`, `fetch` and `pull` are one operation with three sets of
-- arguments, in five steps that `fetchFrom` calls in order:
--
-- 1. **Ask what is there** -- in v0 the advertisement came with the
--    handshake (transport.lua).
-- 2. **Decide what each becomes here** -- the *ref map*.  Git's rules: a
--    refspec with no destination fetches into `FETCH_HEAD` only; a refspec
--    typed by hand does not repeal the remote-tracking layout (the
--    "opportunistic" updates); a short name resolves against the *remote's*
--    namespace.
-- 3. **Ask for what is missing** -- one round of wants and haves.
-- 4. **Check it, then install it** -- index-pack `--fix-thin`, then the
--    connectivity walk, and only then does any ref move (indexpack.lua).
-- 5. **Move the refs, and say so** -- one transaction, deletions first.
--
-- Tags follow rather than being fetched: `include-tag` asks the server to
-- put annotated tags that point into the sent history into the pack, and
-- any remote tag whose object we now have and whose name we lack becomes a
-- local tag.  A remote-tracking ref may be rewound (`+`); a local tag is
-- never moved without `--force` (`builtin/fetch.c:update_local_ref`, which
-- `decideUpdate` follows case for case).  `src/remotes.nim` has the long
-- form.
--
-- Lua shape: `Remote`, `FetchOpts`, `RefReport` and the private `Mapped`
-- are tables with the Nim field names -- except that `Mapped.local` is
-- `localName`, `local` being a Lua keyword.  `fetchFrom`'s tuple is three
-- return values.

local sys, util, oidm, str = require "sys", require "util", require "oid", require "str"
local path, transport, indexpack = require "path", require "transport", require "indexpack"
local repository, config, refs = require "repository", require "config", require "refs"
local refname, refspec, revwalk = require "refname", require "refspec", require "revwalk"

local sub = string.sub
local failIf = util.failIf

local M = {}

---@class Remote
---@field name string     "" when the argument was a URL rather than a name
---@field url string
---@field specs Refspec[]

---@class FetchOpts
---@field tags boolean
---@field noTags boolean
---@field prune boolean
---@field force boolean
---@field quiet boolean
---@field verbose boolean
---@field uploadPack string
---@field explicitSpecs boolean  refspecs came from the command line
---@field report boolean         print the `From <url>` block; `clone` does not
---@field writeFetchHead boolean
---@field reflogAction string    what the reflog calls this; "fetch <args>"
---@field autoTags boolean       follow tags into the fetched history
---@field configured Refspec[]   `remote.<name>.fetch`, when the specs are explicit
---@field noReflog boolean       populating a new repository (`clone`)

---@class Mapped
---@field remote RemoteRef
---@field localName string  "" -- fetched, but only into FETCH_HEAD
---@field force boolean
---@field fetchHead boolean  contributes a line to FETCH_HEAD
---@field merge boolean      ...and that line is a merge candidate
---@field oppo boolean       an opportunistic remote-tracking update
---@field old Oid
---@field isNew boolean

---A ref-map line with every field initialised.
---@return Mapped
local function mapped(remote, localName, t)
  local m = { remote = remote, localName = localName or "", force = false,
              fetchHead = false, merge = false, oppo = false, old = oidm.null,
              isNew = false }
  for k, v in pairs(t or {}) do m[k] = v end
  return m
end

---The values of an iterator, or an array as it is.  Nim's `iterator`s
---(`config.getAll`, `config.withPrefix`) may be ported either way
---(DESIGN.md §2.8); this accepts both, taking an iterator's first value.
local function list(a, b, c)
  if type(a) == "table" then return a end
  local out = {}
  for v in a, b, c do out[#out + 1] = v end
  return out
end

---Has `readRef` found the ref?  (Nim's `found`; tolerant of a nil result.)
local function found(r) return r ~= nil and r.name ~= nil and r.name ~= "" end
local function isSymbolic(r) return r.symTarget ~= nil and r.symTarget ~= "" end

---`refs.c:prettify_refname` -- one strip helper for the tree
---(docs/minimize.md §7.1).
---@param name string
---@return string
function M.prettify(name) return refname.shortenRefname(name) end

-- -- the report, shared by fetch and push ---------------------------------------

---@class RefReport
---@field header string  "From" for a fetch, "To" for a push
---@field url string
---@field shown boolean

---A report on stderr, header printed lazily before the first line.  gittle
---prints each line as it is decided, one space between fields, where git
---aligns columns across the batch (docs/minimize.md tier 3).
---@param header string
---@param url string
---@return RefReport
function M.newRefReport(header, url) return { header = header, url = url, shown = false } end

---The URL as the report names it: a trailing "/" or ".git" is noise.
---@param url string
---@return string
function M.displayUrl(url)
  local r = url:gsub("/+$", "")
  if #r > 4 and str.endsWith(r, ".git") then r = sub(r, 1, -5) end
  return r
end

---One ref: ` <code> <summary> <src> -> <dst> (<reason>)`.  An empty `src`
---drops the arrow (a push deleting a remote ref).
---@param r RefReport
---@param code string  one character
function M.reportRefUpdate(r, code, summary, reason, src, dst)
  if not r.shown then
    io.stderr:write(r.header, " ", r.url, "\n")
    r.shown = true
  end
  local line = { " ", code, " ", summary }
  if #src > 0 then line[#line + 1] = " " .. M.prettify(src) .. " ->" end
  line[#line + 1] = " " .. M.prettify(dst)
  if #reason > 0 then line[#line + 1] = " (" .. reason .. ")" end
  line[#line + 1] = "\n"
  io.stderr:write(table.concat(line))
end

-- -- which remote, with which refspecs --------------------------------------------

---Every remote the config names, sorted.
---@param repo Repository
---@return string[]
function M.remoteNames(repo)
  local out, seen = {}, {}
  for _, e in ipairs(list(config.withPrefix(repo.cfg, "remote"))) do
    local rest = sub(e.key, 8)
    local dot = str.rfind(rest, ".")
    if dot and dot > 1 then
      local n = sub(rest, 1, dot - 1)
      if not seen[n] then seen[n] = true; out[#out + 1] = n end
    end
  end
  table.sort(out)
  return out
end

---A configured name, or a URL used directly; a URL has no configured
---refspec, so fetching through one moves no ref.
---@param repo Repository
---@param arg string
---@return Remote
function M.lookupRemote(repo, arg)
  local url = config.get(repo.cfg, "remote." .. arg .. ".url") or ""
  if #url > 0 then
    local specs = {}
    for _, s in ipairs(list(config.getAll(repo.cfg, "remote." .. arg .. ".fetch"))) do
      specs[#specs + 1] = refspec.parseRefspec(s, false)
    end
    return { name = arg, url = url, specs = specs }
  end
  failIf(#arg == 0, "no remote configured")
  return { name = "", url = arg, specs = {} }
end

---`git fetch` with no argument: the current branch's remote, else `origin`
---(`remote.c:remote_get`).
---@param repo Repository
---@return string
function M.defaultRemote(repo)
  local head = repository.headRefName(repo)
  if str.startsWith(head, "refs/heads/") then
    local r = config.get(repo.cfg, "branch." .. sub(head, 12) .. ".remote") or ""
    if #r > 0 and r ~= "." then return r end
  end
  local names = M.remoteNames(repo)
  if #names == 0 or util.contains(names, "origin") then return "origin" end
  return names[1]
end

-- -- the ref map -------------------------------------------------------------------

---Resolve short names against what the *remote* advertised
---(`remote.c:get_fetch_map`), then map every advertised ref through the
---first refspec that takes it.  A typed name matching nothing is fatal.
---@param adverts RemoteRef[]
---@param inSpecs Refspec[]
---@return Mapped[]
local function buildRefMap(adverts, inSpecs, fetchHead, explicit)
  -- Nim's seq of objects is copied by value; the copies are what is edited.
  local specs = {}
  for i, s0 in ipairs(inSpecs) do
    local s = {}
    for k, v in pairs(s0) do s[k] = v end
    specs[i] = s
  end
  for _, s in ipairs(specs) do
    if not (s.pattern or #s.src == 0 or str.startsWith(s.src, refs.refsPrefix)) then
      local hit = ""
      for _, rule in ipairs(refs.revParseRules) do
        -- `expandRule`, not concatenation: the last rule is
        -- `refs/remotes/@/HEAD` (`remote.c:find_ref_by_name_abbrev`).
        local want = refs.expandRule(rule, s.src)
        for _, r in ipairs(adverts) do
          if r.name == want then hit = r.name; break end
        end
        if #hit > 0 then break end
      end
      failIf(explicit and #hit == 0, "couldn't find remote ref " .. s.src)
      if #hit > 0 then
        if s.hasDst and not str.startsWith(s.dst, refs.refsPrefix) then
          s.dst = (str.startsWith(hit, "refs/tags/") and "refs/tags/" or "refs/heads/") .. s.dst
        end
        s.src = hit
      end
    end
  end
  local out = {}
  for _, r in ipairs(adverts) do
    if r.name ~= "HEAD" then
      for _, s in ipairs(specs) do
        local matched, localName = refspec.mapRef(s, r.name)
        if matched then
          failIf(#localName > 0 and not refname.isValidRefname(localName),
                 "refusing to fetch into '" .. localName .. "': not a valid ref name")
          out[#out + 1] = mapped(r, localName, { force = s.force, fetchHead = fetchHead })
          break
        end
      end
    end
  end
  return out
end

---Every ref a hand-typed refspec fetched is also written where
---`remote.<name>.fetch` would put it -- reported, not added to FETCH_HEAD
---(`builtin/fetch.c:get_ref_map`, "opportunistically-updated references").
---@param map Mapped[]
---@param configured Refspec[]
---@return Mapped[]
local function opportunistic(map, configured)
  local out, taken = {}, {}
  for _, e in ipairs(map) do taken[e.localName] = true end
  for _, e in ipairs(map) do
    for _, s in ipairs(configured) do
      local matched, localName = refspec.mapRef(s, e.remote.name)
      if matched and #localName > 0 and localName ~= e.localName and not taken[localName] then
        taken[localName] = true
        out[#out + 1] = mapped(e.remote, localName, { force = s.force, oppo = true })
      end
    end
  end
  return out
end

---Tags join the map: `--tags` (`all`) takes every advertised tag, still
---refusing to clobber an existing one; following takes only those the
---pack brought whose names we do not have yet.
---@param map Mapped[]
---@param adverts RemoteRef[]
---@param repo Repository
local function addTags(map, adverts, all, repo)
  local have = {}
  for _, e in ipairs(map) do have[e.remote.name] = true end
  local store = repository.refs(repo)
  for _, r in ipairs(adverts) do
    if str.startsWith(r.name, "refs/tags/") and not have[r.name] then
      if all or (repository.hasObject(repo, r.oid) and not found(refs.readRef(store, r.name))) then
        have[r.name] = true
        map[#map + 1] = mapped(r, r.name, { isNew = not all, fetchHead = true })
      end
    end
  end
end

-- -- FETCH_HEAD ----------------------------------------------------------------------

---`branch 'main' of <url>`; a bare `HEAD` is just the URL.
local function fetchHeadNote(name, url)
  if name == "HEAD" then return url end
  if str.startsWith(name, "refs/heads/") then
    return "branch '" .. sub(name, 12) .. "' of " .. url
  elseif str.startsWith(name, "refs/tags/") then
    return "tag '" .. sub(name, 11) .. "' of " .. url
  elseif str.startsWith(name, "refs/remotes/") then
    return "remote-tracking branch '" .. sub(name, 14) .. "' of " .. url
  end
  return "'" .. name .. "' of " .. url
end

---Merge candidates first, then the rest, which is what lets `pull` use
---`FETCH_HEAD` as a revision (`builtin/fetch.c:store_updated_refs`).
---@param repo Repository
---@param map Mapped[]
local function storeFetchHead(repo, map, url)
  local text = {}
  for _, wantMerge in ipairs { true, false } do
    for _, e in ipairs(map) do
      if e.fetchHead and e.merge == wantMerge then
        text[#text + 1] = oidm.hex(e.remote.oid) .. "\t" .. (e.merge and "" or "not-for-merge") ..
                          "\t" .. fetchHeadNote(e.remote.name, url) .. "\n"
      end
    end
  end
  sys.writeFile(path.join(repo.gitDir, "FETCH_HEAD"), table.concat(text))
end

-- -- the operation -----------------------------------------------------------------

---Take the packfile and install it only if it survives every check.  The
---temporary lives in `objects/pack/` so the installing rename never crosses
---a filesystem.  Returns the installed pack's name, or the null ID when
---nothing new arrived.  `thin` is always true now: the one caller that
---wanted a pack standing on its own was `gc` (docs/minimize.md §3.4), cut
---in docs/minimize-3.md.
---@param repo Repository
---@param conn Conn
---@param wants Oid[]
---@param haves Oid[]
---@param includeTag boolean
---@param quiet boolean
---@param thin? boolean
---@return Oid
local function receivePack(repo, conn, wants, haves, includeTag, quiet, thin)
  if thin == nil then thin = true end
  local dir = path.join(repo.objDirs[1], "pack")
  sys.mkdirAll(dir)
  local tmp = path.join(dir, "tmp_gittle_" .. sys.getpid() .. ".pack")
  local f = io.open(tmp, "wb")
  failIf(not f, "cannot create '" .. tmp .. "'")
  ---@cast f file*
  local bytes = 0
  util.finally(function()
    transport.fetchPack(conn, wants, haves, thin, includeTag, quiet, function(data)
      if #data > 0 then
        failIf(not f:write(data), "short write to " .. tmp)
        bytes = bytes + #data
      end
    end)
  end, function() f:close() end)
  if bytes == 0 then
    sys.unlink(tmp)
    return oidm.null
  end
  local hash, n = indexpack.installPack(repo, tmp, thin)
  repository.reopenPacks(repo)
  if n == 0 then
    -- An empty pack in the store is a file every later command would open.
    local base = path.join(dir, "pack-" .. oidm.hex(hash))
    sys.unlink(base .. ".pack")
    sys.unlink(base .. ".idx")
    repository.reopenPacks(repo)
    return oidm.null
  end
  return hash
end

---What to offer as already present: every local ref's tip, capped.
---@param repo Repository
---@return Oid[]
local function negotiationHaves(repo)
  local out, seen = {}, {}
  for _, r in ipairs(refs.allRefs(repository.refs(repo), refs.refsPrefix)) do
    if not (oidm.isNull(r.oid) or isSymbolic(r)) and not seen[r.oid]
       and repository.hasObject(repo, r.oid) then
      seen[r.oid] = true
      out[#out + 1] = r.oid
      if #out >= transport.haveLimit then return out end
    end
  end
  return out
end

---What one mapped ref becomes: the report's code, summary and reason, and
---the reflog's word.  A "!" code is a refusal
---(`builtin/fetch.c:update_local_ref`).
---@param repo Repository
---@param e Mapped
---@return string code, string summary, string reason, string act
local function decideUpdate(repo, e, force)
  local isTag = str.startsWith(e.remote.name, "refs/tags/")
  if e.isNew then
    local summary = isTag and "[new tag]" or
      (str.startsWith(e.remote.name, "refs/heads/") and "[new branch]" or "[new ref]")
    return "*", summary, "", isTag and "storing tag" or "storing head"
  end
  if isTag then
    if not force then return "!", "[rejected]", "would clobber existing tag", "" end
    return "t", "[tag update]", "", "updating tag"
  end
  local n = repository.autoAbbrev(repo)
  local a = repository.uniqueAbbrev(repo, e.old, n)
  local b = repository.uniqueAbbrev(repo, e.remote.oid, n)
  if revwalk.isAncestor(repo, e.old, e.remote.oid) then
    return " ", a .. ".." .. b, "", "fast-forward"
  end
  if force then return "+", a .. "..." .. b, "forced update", "forced-update" end
  return "!", "[rejected]", "non-fast-forward", ""
end

---A RefUpdate with every field initialised.
local function refUpdate(t)
  local u = { kind = "set", name = "", newOid = oidm.null, newTarget = "",
              oldOid = oidm.null, haveOldOid = false, logOld = oidm.null,
              haveLogOld = false, noDeref = false, forceLog = false, noLog = false,
              msg = "" }
  for k, v in pairs(t) do u[k] = v end
  return u
end

---Delete the remote-tracking refs the remote no longer has -- first in the
---transaction, so that `topic` going and `topic/2` arriving can trade places.
---@param repo Repository
---@param specs Refspec[]
---@param map Mapped[]
---@param rep RefReport
local function pruneStale(repo, specs, map, tx, reflogMsg, rep, report)
  local live = {}
  for _, e in ipairs(map) do live[e.localName] = true end
  for _, s in ipairs(specs) do
    if s.pattern and s.hasDst then
      local star = string.find(s.dst, "*", 1, true) or (#s.dst + 1)
      for _, r in ipairs(refs.allRefs(repository.refs(repo), sub(s.dst, 1, star - 1))) do
        -- `origin/HEAD` names the remote's default branch; nothing upstream
        -- corresponds to it.
        if not isSymbolic(r) and not live[r.name] then
          refs.add(tx, refUpdate { kind = "delete", name = r.name, oldOid = r.oid,
                                   haveOldOid = true, msg = reflogMsg .. "prune" })
          if report then M.reportRefUpdate(rep, "-", "[deleted]", "", "(none)", r.name) end
        end
      end
    end
  end
end

---Do the whole thing.  Returns every ref the remote advertised, what its
---HEAD points at (`clone` needs both), and whether any ref was refused --
---the exit status, not an error: the refs that could be updated were.
---@param repo Repository
---@param rem Remote
---@param opt FetchOpts
---@return RemoteRef[] refs, string head, boolean failed
function M.fetchFrom(repo, rem, opt)
  -- Emptied first, as git opens it at the start: a failed fetch leaves an
  -- empty FETCH_HEAD, not the previous answer.
  if opt.writeFetchHead then sys.writeFile(path.join(repo.gitDir, "FETCH_HEAD"), "") end
  local program = opt.uploadPack or ""
  if #program == 0 then
    program = config.get(repo.cfg, "remote." .. rem.name .. ".uploadpack") or ""
  end
  local conn = transport.connect(rem.url, #program > 0 and program or "git-upload-pack")
  local adverts, head, failed = util.finally(function()
    transport.handshake(conn)
    local adverts = conn.adverts
    local head, failed = "", false
    for _, r in ipairs(adverts) do
      if r.name == "HEAD" then head = r.symTarget end
    end
    -- An empty remote cannot say what its HEAD names in v0; git falls back
    -- to the branch a fresh repository would use, which `init` already put
    -- in HEAD (`builtin/clone.c`).
    if #adverts == 0 then head = repository.headRefName(repo) end

    local map = {}
    if #rem.specs > 0 then
      map = buildRefMap(adverts, rem.specs, true, opt.explicitSpecs)
      if opt.explicitSpecs then
        -- Everything named on the command line is a merge candidate.
        for _, e in ipairs(map) do e.merge = true end
        util.extend(map, opportunistic(map, opt.configured or {}))
      end
    elseif not opt.tags then
      -- A bare URL: the remote's HEAD into FETCH_HEAD, no ref moves.
      for _, r in ipairs(adverts) do
        if r.name == "HEAD" then
          map[#map + 1] = mapped(r, "", { fetchHead = true, merge = true })
          break
        end
      end
    end

    -- A branch's configured upstream is a merge candidate even when a
    -- pattern fetched it (`add_merge_config`).
    if not opt.explicitSpecs then
      local h = repository.headRefName(repo)
      if str.startsWith(h, "refs/heads/") then
        local b = sub(h, 12)
        if (config.get(repo.cfg, "branch." .. b .. ".remote") or "") == rem.name then
          local want = config.get(repo.cfg, "branch." .. b .. ".merge") or ""
          for _, e in ipairs(map) do
            if e.remote.name == want then e.merge = true end
          end
        end
      end
    end

    if opt.tags then addTags(map, adverts, true, repo) end

    -- What we do not have yet; a ref whose object is here needs no transfer.
    local store = repository.refs(repo)
    local wants, seen = {}, {}
    for _, e in ipairs(map) do
      local cur = #e.localName > 0 and refs.readRef(store, e.localName) or nil
      local f = found(cur)
      e.old = oidm.null
      if f and cur and not isSymbolic(cur) then e.old = cur.oid end
      e.isNew = not f
      local o = e.remote.oid
      if not repository.hasObject(repo, o) and not seen[o] then
        seen[o] = true
        wants[#wants + 1] = o
      end
    end

    if #wants > 0 then
      -- Progress only when there is a terminal to draw it on.
      receivePack(repo, conn, wants, negotiationHaves(repo), not opt.noTags,
                    opt.quiet or not sys.isatty(2))
      indexpack.checkConnected(repo, wants)
    end

    -- Tags that came along -- only when some refspec had a destination.
    if not opt.noTags and not opt.tags and opt.autoTags then addTags(map, adverts, false, repo) end

    -- Opportunistic entries go last, after the followed tags (a stable
    -- partition; `get_ref_map`).
    local ordered = {}
    for _, e in ipairs(map) do if not e.oppo then ordered[#ordered + 1] = e end end
    for _, e in ipairs(map) do if e.oppo then ordered[#ordered + 1] = e end end
    map = ordered

    -- ---- move the refs, reporting each one ----
    local rep = M.newRefReport("From", M.displayUrl(rem.url))
    local tx = refs.newTransaction(store)
    local action = opt.reflogAction or ""
    local reflogMsg = (#action > 0 and action or "fetch") .. ": "

    if opt.prune then pruneStale(repo, rem.specs, map, tx, reflogMsg, rep, opt.report) end

    for _, e in ipairs(map) do
      if #e.localName == 0 then
        -- Into FETCH_HEAD only; git still says so.
        if opt.report and opt.writeFetchHead then
          M.reportRefUpdate(rep, "*", str.startsWith(e.remote.name, "refs/tags/") and "tag"
                            or "branch", "", e.remote.name, "FETCH_HEAD")
        end
      elseif e.old == e.remote.oid then
        if opt.verbose and opt.report then
          M.reportRefUpdate(rep, "=", "[up to date]", "", e.remote.name, e.localName)
        end
      else
        local code, summary, reason, act = decideUpdate(repo, e, opt.force or e.force)
        if opt.report then
          M.reportRefUpdate(rep, code, summary, reason, e.remote.name, e.localName)
        end
        if code == "!" then
          failed = true
        else
          refs.add(tx, refUpdate { kind = "set", name = e.localName, newOid = e.remote.oid,
                                   oldOid = e.old, haveOldOid = true, msg = reflogMsg .. act,
                                   noLog = opt.noReflog or false })
        end
      end
    end

    refs.prepare(tx)
    refs.commit(tx)
    if opt.writeFetchHead then storeFetchHead(repo, map, rep.url) end
    return adverts, head, failed
  end, function() transport.finish(conn) end)
  return adverts --[[@as RemoteRef[] ]], head --[[@as string]], failed --[[@as boolean]]
end

return M
