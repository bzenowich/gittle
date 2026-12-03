-- `push` -- send refs and the objects they need to a remote.
--
-- In scope (docs/08): `<repository>`, `<refspec>`, `--tags`, `-d`/`--delete`,
-- `-f`/`--force`, `--force-with-lease`, `-n`/`--dry-run`,
-- `--receive-pack`/`--exec`, `-u`/`--set-upstream`, `-q`, `-v`.  `--all`,
-- `--mirror`, `--prune`, `--atomic`, `--porcelain`, `--thin`, the signing and
-- hook options and `--no-force-with-lease` are cut -- that last because it
-- exists to take back a `--force-with-lease` an *alias* supplied, and gittle
-- has no aliases (docs/minimize-2.md §B4).
--
-- What is safe to overwrite is decided *here*, not by the server, which will
-- do as it is told.  Every check in `decidePush` protects the user from a
-- command they did not mean: an existing ref moves only to a descendant
-- unless `--force`; `--force-with-lease` narrows that to "unless the remote
-- has moved since I last looked" (compared against the remote-tracking ref,
-- so a `fetch` in between defeats it, exactly as in git); a deletion is
-- spelled `:<ref>` or `--delete` and never happens by accident.
--
-- Each refusal carries **one sentence** naming the cause and the way past
-- it, and the last one wins: git prints a paragraph of `hint:` lines per
-- reason (`transport.c:transport_push`), and the minimisation passes kept
-- the cause and the remedy and nothing else (docs/minimize.md §3 tier 3).
-- The one thing the client cannot check is a hook on the far side saying
-- no; that comes back in the status report as `[remote rejected]`.
--
-- Lua shape: `Update` and the held-back report `Line` are tables.

local cli, config, oid = require "cli", require "config", require "oid"
local packwrite, path, refs = require "packwrite", require "path", require "refs"
local refspec, remotes, repository = require "refspec", require "remotes", require "repository"
local revwalk, str, transport = require "revwalk", require "str", require "transport"
local util = require "util"

local failIf = util.failIf
local sub = string.sub

local M = {}

---@class PushUpdate
---@field src string      full local ref name
---@field dst string      full remote ref name
---@field shown string    the source *as typed*: `HEAD:main` reports `HEAD`
---@field newOid Oid
---@field oldOid Oid      what the remote advertised
---@field force boolean
---@field delete boolean
---@field lease boolean
---@field leaseOid Oid

---@class PushLine  one report line, held back: the server has the last word
---@field code string
---@field summary string
---@field reason string
---@field src string
---@field dst string

local synopsis = "[<options>] [<repository> [<refspec>…]]"
local options = {
  cli.opt { "--tags", help = "also push every tag" },
  cli.opt { "-d|--delete", help = "delete the named refs on the remote" },
  cli.opt { "-f|--force", help = "allow a non-fast-forward update" },
  cli.opt { "--force-with-lease", "optValue", help = "force only if the remote is where we last saw it" },
  cli.opt { "--no-force-with-lease", "refused",
            help = "gittle has no aliases, so there is no --force-with-lease to take back" },
  cli.opt { "-n|--dry-run", help = "do everything except send" },
  cli.opt { "--receive-pack|--exec", "value", arg = "<exec>", help = "the command to run on the far end" },
  cli.opt { "-u|--set-upstream", help = "record the pushed branch as this branch's upstream" },
  cli.opt { "-q|--quiet", help = "report nothing but errors" },
  cli.opt { "-v|--verbose", help = "also report refs that were already up to date" },
  cli.opt { "--all|--branches|--mirror|--prune|--atomic|--porcelain|--follow-tags|--signed|" ..
            "--thin|--no-thin|--force-if-includes", "refused", help = "docs/08" },
}

---An Update with every field initialised.
---@return PushUpdate
local function newUpdate(t)
  local u = { src = "", dst = "", shown = "", newOid = oid.null, oldOid = oid.null,
              force = false, delete = false, lease = false, leaseOid = oid.null }
  for k, v in pairs(t) do u[k] = v end
  return u
end

---What to push: the refspecs typed, else `remote.<name>.push`, else the
---current branch.  That last default is `push.default = simple`: the current
---branch to a branch of the same name -- refused when the configured upstream
---has a *different* name, because the two commands the user might have meant
---do different things.
---@param repo Repository
---@param positional string[]
---@return Refspec[]
local function pushSpecs(repo, positional, name, head, delete, pushTags)
  local result = {}
  for i = 2, #positional do
    result[#result + 1] = refspec.parseRefspec((delete and ":" or "") .. positional[i], true)
  end
  if #result == 0 and not delete then
    for _, s in ipairs(config.getAll(repo.cfg, "remote." .. name .. ".push")) do
      result[#result + 1] = refspec.parseRefspec(s, true)
    end
  end
  if pushTags then result[#result + 1] = refspec.parseRefspec("refs/tags/*:refs/tags/*", true) end
  if #result > 0 then return result end
  failIf(not str.startsWith(head, "refs/heads/"),
         "HEAD is detached, so there is no branch to push: name the ref, as " ..
         "'gittle push " .. name .. " HEAD:<branch>'")
  local upstream = config.get(repo.cfg, "branch." .. sub(head, #"refs/heads/" + 1) .. ".merge")
  failIf(#upstream > 0 and upstream ~= head,
         "this branch's upstream has a different name, so which push you meant " ..
         "is ambiguous: say 'gittle push " .. name .. " HEAD:" .. upstream .. "'")
  result[#result + 1] = refspec.parseRefspec(head .. ":" .. head, true)
  return result
end

---The remote ref a short name means *over there*, resolved against the
---advertisement: `push origin :topic` deletes the remote's
---`refs/heads/topic` whether or not anything of that name exists here.
---@param advertised RemoteRef[]
---@param n string
---@return string
local function remoteRefNamed(advertised, n)
  if str.startsWith(n, "refs/") then return n end
  for _, rule in ipairs(refs.revParseRules) do
    for _, r in ipairs(advertised) do
      if r.name == rule .. n then return r.name end
    end
  end
  return ""
end

---Turn every refspec into the ref pair it names.  The second result is true
---when a deletion named something the remote does not have, which is an
---error but not a reason to abandon the other refs.
---@param repo Repository
---@param specs Refspec[]
---@param advertised RemoteRef[]
---@return PushUpdate[] updates, boolean missing
local function resolveUpdates(repo, specs, advertised)
  local result, missing = {}, false
  local store = repository.refs(repo)
  for _, s in ipairs(specs) do
    if s.pattern then
      local star = str.find(s.src, "*") --[[@as integer]]
      for _, r in ipairs(refs.allRefs(store, sub(s.src, 1, star - 1))) do
        local _, dst = refspec.mapRef(s, r.name)
        if #dst > 0 then
          result[#result + 1] = newUpdate { src = r.name, dst = dst, shown = r.name,
                                            newOid = r.oid, force = s.force }
        end
      end
    elseif #s.src == 0 then
      -- `:<ref>` -- a deletion.
      local dst = remoteRefNamed(advertised, s.dst)
      if #dst == 0 then
        io.stderr:write("error: unable to delete '" .. s.dst ..
                        "': remote ref does not exist\n")
        missing = true
      else
        result[#result + 1] = newUpdate { dst = dst, delete = true, force = true }
      end
    else
      local found, full, o = refs.dwimRef(store, s.src)
      failIf(not found, "src refspec " .. s.src .. " does not match any")
      local dst = s.hasDst and s.dst or full
      if not str.startsWith(dst, "refs/") then
        -- `push origin main` puts it where a branch of that name belongs; a
        -- tag source keeps its own namespace (`remote.c:match_explicit`).
        dst = (str.startsWith(full, "refs/tags/") and "refs/tags/" or "refs/heads/") .. dst
      end
      result[#result + 1] = newUpdate { src = full, dst = dst, shown = s.src,
                                        newOid = o, force = s.force }
    end
  end
  return result, missing
end

---What one update becomes: the report's code, summary and reason, and the
---sentence to print afterwards if it was refused.  `=` means already there,
---`!` means refused; anything else is sent.
---@param repo Repository
---@param u PushUpdate
---@param force boolean
---@return string code, string summary, string reason, string advice
local function decidePush(repo, u, force)
  if u.delete then
    if oid.isNull(u.oldOid) then
      return "!", "[remote rejected]", "remote ref does not exist", ""
    end
    return "-", "[deleted]", "", ""
  end
  if u.oldOid == u.newOid then return "=", "[up to date]", "", "" end
  if u.lease and u.oldOid ~= u.leaseOid then
    -- No advice: git's `REF_STATUS_REJECT_STALE` gets no hint.
    return "!", "[rejected]", "stale info", ""
  end
  if not oid.isNull(u.oldOid) and not (force or u.force) then
    -- Without the remote's object we cannot judge a fast-forward; it is
    -- behind something we never fetched, and "non-fast-forward" would send
    -- the user to the wrong remedy.
    if not repository.hasObject(repo, u.oldOid) then
      return "!", "[rejected]", "fetch first",
             "the remote contains work you do not have locally; " ..
             "'gittle pull' first, or push with --force"
    end
    if str.startsWith(u.dst, "refs/tags/") then
      return "!", "[rejected]", "already exists",
             "the tag already exists in the remote; push with --force to replace it"
    end
    if not revwalk.isAncestor(repo, u.oldOid, u.newOid) then
      return "!", "[rejected]", "non-fast-forward",
             "the remote branch has commits yours does not; " ..
             "'gittle pull' first, or push with --force"
    end
  end
  if oid.isNull(u.oldOid) then
    return "*", (str.startsWith(u.dst, "refs/tags/") and "[new tag]"
                 or str.startsWith(u.dst, "refs/heads/") and "[new branch]"
                 or "[new reference]"), "", ""
  end
  local n = repository.autoAbbrev(repo)
  local a = repository.uniqueAbbrev(repo, u.oldOid, n)
  local b = repository.uniqueAbbrev(repo, u.newOid, n)
  if repository.hasObject(repo, u.oldOid) and revwalk.isAncestor(repo, u.oldOid, u.newOid) then
    return " ", a .. ".." .. b, "", ""
  end
  return "+", a .. "..." .. b, "forced update", ""
end

---What the remote is missing: everything the new tips reach, less
---everything every advertised ref reaches.  Deletions alone send no pack.
---@param repo Repository
---@param commands PushCommand[]
---@param advertised RemoteRef[]
---@return string
local function packFor(repo, commands, advertised)
  local wants, haves = {}, {}
  for _, cmd in ipairs(commands) do
    if not oid.isNull(cmd.newOid) then wants[#wants + 1] = cmd.newOid end
  end
  for _, r in ipairs(advertised) do
    if not oid.isNull(r.oid) then haves[#haves + 1] = r.oid end
  end
  if #wants == 0 then return "" end
  local objs = revwalk.objectsBetween(repo, wants, haves)
  if #objs == 0 then return "" end
  local pack = {}
  packwrite.writePack(repo, objs, function(d) pack[#pack + 1] = d end)
  return table.concat(pack)
end

---A successful push means the remote-tracking ref is now known to be right,
---so it moves without a fetch.  A server that sent no report at all (no
---`report-status`) accepted everything.
---@param repo Repository
---@param rem Remote
---@param commands PushCommand[]
---@param results PushResult[]
local function updateTracking(repo, rem, commands, results)
  if #rem.name == 0 then return end
  local store = repository.refs(repo)
  for _, cmd in ipairs(commands) do
    local ok = #results == 0
    for _, r in ipairs(results) do
      if r.name == cmd.name and r.ok then ok = true end
    end
    if ok and str.startsWith(cmd.name, "refs/heads/") then
      local tracking = "refs/remotes/" .. rem.name .. "/" .. sub(cmd.name, #"refs/heads/" + 1)
      if oid.isNull(cmd.newOid) then refs.deleteRef(store, tracking, { msg = "update by push" })
      else refs.updateRef(store, tracking, cmd.newOid, { msg = "update by push" }) end
    end
  end
end

---Entry point: parse, work out the ref updates the refspecs ask for, check
---each against what the remote advertises, send the pack, and report.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdPush(c, args)
  local o = cli.parse(options, args, "push", synopsis)
  local lease = false
  for k, v in o:occurrences() do
    if k == "force-with-lease" then
      failIf(#v > 0, "gittle's --force-with-lease has no <ref>:<expect> form; " ..
             "bare, it compares the remote against our remote-tracking ref (docs/08)")
      lease = true
    end
  end
  local force = o:has("force")
  local dryRun = o:has("dry-run")
  local quiet = o:has("quiet")
  local verbose = o:has("verbose")
  local positional = o.args
  local repo = cli.repo(c)
  local store = repository.refs(repo)
  local head = repository.headRefName(repo)
  local branch = str.startsWith(head, "refs/heads/") and sub(head, #"refs/heads/" + 1) or ""

  -- Which remote: the branch's `pushRemote`, then `remote.pushDefault`, then
  -- the branch's `remote`, then `origin` (`remote.c:pushremote_for_branch`).
  local name = positional[1] or ""
  if #name == 0 then name = config.get(repo.cfg, "branch." .. branch .. ".pushRemote") end
  if #name == 0 then name = config.get(repo.cfg, "remote.pushDefault") end
  if #name == 0 then name = remotes.defaultRemote(repo) end
  local rem = remotes.lookupRemote(repo, name)
  local specs = pushSpecs(repo, positional, name, head, o:has("delete"), o:has("tags"))

  -- Before connecting, so that it is on screen when ssh is what fails.
  if verbose then io.stderr:write("Pushing to " .. rem.url .. "\n") end

  local program = o:val("receive-pack")
  if #program == 0 then program = config.get(repo.cfg, "remote." .. name .. ".receivepack") end
  if #program == 0 then program = "git-receive-pack" end
  local conn = transport.connect(rem.url, program)
  local rejected, commands, ups = false, nil, {}
  util.finally(function()
    transport.handshake(conn)
    local advertised = conn.adverts

    ups, rejected = resolveUpdates(repo, specs, advertised)
    for _, u in ipairs(ups) do
      for _, r in ipairs(advertised) do
        if r.name == u.dst then u.oldOid = r.oid; break end
      end
      if lease and not u.delete then
        u.lease = true
        local t = refs.readRef(store, "refs/remotes/" .. name .. "/" .. remotes.prettify(u.dst))
        u.leaseOid = refs.found(t) and t.oid or oid.null
      end
    end

    -- ---- decide ----
    local cmds, lines, advice = {}, {}, ""
    for _, u in ipairs(ups) do
      local code, summary, reason, adv = decidePush(repo, u, force)
      if code == "=" then
        if verbose then
          lines[#lines + 1] = { code = code, summary = summary, reason = reason,
                                src = u.shown, dst = u.dst }
        end
      else
        lines[#lines + 1] = { code = code, summary = summary, reason = reason,
                              src = u.delete and "" or u.shown, dst = u.dst }
        if code == "!" then
          rejected = true
          if #adv > 0 then advice = adv end
        else
          cmds[#cmds + 1] = { name = u.dst, oldOid = u.oldOid,
                              newOid = u.delete and oid.null or u.newOid }
        end
      end
    end

    ---The `To <url>` block, on stderr like git's, then why it failed.
    local function report()
      if #lines == 0 then
        if not quiet and not rejected then io.stderr:write("Everything up-to-date\n") end
      else
        local rep = remotes.newRefReport("To", rem.url)
        for _, l in ipairs(lines) do
          remotes.reportRefUpdate(rep, l.code, l.summary, l.reason, l.src, l.dst)
        end
      end
      if not rejected then return end
      io.stderr:write("error: failed to push some refs to '" .. rem.url .. "'\n")
      if #advice > 0 then io.stderr:write("hint: " .. advice .. "\n") end
    end

    if dryRun or #cmds == 0 then
      report()
      return
    end

    local results = transport.sendPack(conn, cmds, packFor(repo, cmds, advertised), quiet)
    -- The server has the last word: a hook may have refused one ref while
    -- accepting another, so the report is rewritten from what came back.
    for _, r in ipairs(results) do
      if not r.ok then
        for _, l in ipairs(lines) do
          if l.dst == r.name then
            l.code, l.summary, l.reason = "!", "[remote rejected]", r.reason
          end
        end
        rejected = true
      end
    end
    report()
    updateTracking(repo, rem, cmds, results)
    commands = cmds
  end, function() transport.finish(conn) end)
  if not commands then return rejected and 1 or 0 end

  if o:has("set-upstream") and #rem.name > 0 then
    local cfgPath = path.join(repo.gitDir, "config")
    for _, u in ipairs(ups) do
      if str.startsWith(u.src, "refs/heads/") then
        local b = sub(u.src, #"refs/heads/" + 1)
        config.setConfigValue(cfgPath, "branch." .. b .. ".remote", rem.name)
        config.setConfigValue(cfgPath, "branch." .. b .. ".merge", u.dst)
        if not quiet then
          io.stderr:write("branch '" .. b .. "' set up to track '" ..
                          rem.name .. "/" .. remotes.prettify(u.dst) .. "'.\n")
        end
      end
    end
  end
  if rejected then return 1 end
  -- Automatic housekeeping: the end of a successful push is the moment the
  -- server holds everything worth packing, and the threshold is git's
  -- (`gc.auto`, 6700 by default; 0 turns it off).
  local cmdgc = require "cmd.gc"
  local threshold = config.getInt(repo.cfg, "gc.auto", 6700)
  if #rem.name > 0 and threshold > 0 and cmdgc.looseObjectEstimate(repo) > threshold then
    if not quiet then
      io.stderr:write("Auto packing the repository with " .. rem.name .. "'s help.\n")
    end
    cmdgc.gcRepository(c, rem.name, false, true)
  end
  return 0
end

return M
