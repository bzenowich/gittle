-- `branch` -- list, create, rename and delete branches.
--
-- A branch is a file in `refs/heads/` holding one object ID; everything here
-- is bookkeeping around that.  git lists branches through a `for-each-ref`
-- format (`builtin/branch.c:build_format`); gittle has no format engine
-- (docs/minimize-3.md), so the listing renders its own columns and borrows
-- only the *selection* (`collectRefs`, `RefFilter` in reflist).
--
-- Besides the ref, a branch is its reflog, its `branch.<name>.*` config and
-- possibly HEAD; a rename moves all four.  `-d` asks whether the tip is
-- reachable from HEAD or from the branch's own upstream; `-D` does it anyway
-- and prints the ID so the work can be found again.
--
-- Trimmed (docs/minimize.md §3, minimize-2.md B4), each refused by name:
-- `--sort`, `--format`, `--points-at`, `--no-contains`, `--merged`,
-- `--no-merged`, `--edit-description`, `-u`, `--unset-upstream`.

local cli, color, commitobj = require "cli", require "color", require "commitobj"
local config, refname, refs = require "config", require "refname", require "refs"
local repository, revision, revwalk = require "repository", require "revision", require "revwalk"
local sequencer, util, worktrees = require "sequencer", require "util", require "worktrees"
local str, sys, pathm = require "str", require "sys", require "path"

local M = {}

local heads = refs.refsPrefix .. "heads/"
local remotes = refs.refsPrefix .. "remotes/"

-- ---------------------------------------------------------------------------
-- Upstream configuration
-- ---------------------------------------------------------------------------

---`branch.<name>.remote` names *where*; `.merge` names the ref **as the
---remote calls it**, not the local remote-tracking ref.
---@param c Ctx
---@param branch string
---@param upstream string
---@param quiet boolean
function M.setBranchUpstream(c, branch, upstream, quiet)
  local repo = cli.repo(c)
  local store = repository.refs(repo)
  local found, full = refs.dwimRef(store, upstream)
  util.failIf(not found, "the requested upstream branch '" .. upstream .. "' does not exist")
  local remote, merge = ".", full
  if str.startsWith(full, remotes) then
    local rest = full:sub(#remotes + 1)
    local slash = str.find(rest, "/")
    util.failIf(not slash or slash <= 1,
                "'" .. upstream .. "' is not a valid remote-tracking branch")
    remote = rest:sub(1, slash - 1)
    merge = "refs/heads/" .. rest:sub(slash + 1)
  end
  local cfgPath = pathm.join(repo.gitDir, "config")
  config.setConfigValue(cfgPath, "branch." .. branch .. ".remote", remote)
  config.setConfigValue(cfgPath, "branch." .. branch .. ".merge", merge)
  if not quiet then
    util.echo("branch '" .. branch .. "' set up to track '" .. refs.shortenRef(store, full) .. "'.")
  end
end

---Should a new branch started here track?  `branch.autoSetupMerge` defaults
---to "track when the start point is a remote-tracking branch".
---@return boolean
local function trackingFor(repo, startRef)
  local mode = config.get(repo.cfg, "branch.autoSetupMerge")
  if mode == "false" or mode == "no" then return false end
  if mode == "always" then return #startRef > 0 end
  return str.startsWith(startRef, remotes)
end

-- ---------------------------------------------------------------------------
-- The listing
-- ---------------------------------------------------------------------------

---`[ahead 3, behind 1]`, `[gone]`, or "" when level or untracked
---(`ref-filter.c:stat_tracking_info`).
---@return string
local function trackText(repo, refName, brackets)
  local up = repository.upstreamRef(repo, refName)
  if #up == 0 then return "" end
  local store = repository.refs(repo)
  local thereFound, _, there = refs.resolveRef(store, up)
  if not thereFound then return brackets and "[gone]" or "gone" end
  local hereFound, _, here = refs.resolveRef(store, refName)
  if not hereFound then return "" end
  local ahead = revwalk.countRange(repo, here, there)
  local behind = revwalk.countRange(repo, there, here)
  if ahead == 0 and behind == 0 then return "" end
  local inner = ahead == 0 and ("behind " .. behind)
                or behind == 0 and ("ahead " .. ahead)
                or ("ahead " .. ahead .. ", behind " .. behind)
  return brackets and ("[" .. inner .. "]") or inner
end

---The subject of the tip, signature stripped first
---(`gpg-interface.c:parse_signed_buffer`): the last column of `-v`.
---@return string
local function tipSubject(repo, o)
  return commitobj.subject(commitobj.stripSignature(revwalk.readCommit(repo, o).message))
end

---`kinds` is which namespaces to list: `{local=, remote=}`.
---@return integer
local function listBranches(c, f, kinds, verbose, useColor)
  local repo = cli.repo(c)
  local store = repository.refs(repo)
  local prefixes = {}
  if kinds["local"] then prefixes[#prefixes + 1] = heads end
  if kinds.remote then prefixes[#prefixes + 1] = remotes end
  -- With both namespaces shown, remote rows wear `remotes/`.
  local remotePrefix = (kinds.remote and not kinds["local"]) and "" or "remotes/"

  local headBranch = repository.headRefName(repo)
  local rows = require("reflist").collectRefs(repo, prefixes, f)

  local function shownName(r)
    if str.startsWith(r.rf.name, heads) then return r.rf.name:sub(#heads + 1) end
    return remotePrefix .. r.rf.name:sub(#remotes + 1)
  end

  -- A detached HEAD is not a ref, but git shows it first as a row of its own.
  local detached = ""
  local hFound, _, hOid = refs.resolveRef(store, refs.headRef)
  if kinds["local"] and headBranch == refs.headRef and #f.patterns == 0 and hFound then
    -- Mid-rebase, name the branch being moved
    -- (`builtin/branch.c:get_head_description`).
    local moving = str.strip(sequencer.readState(repo, pathm.join(sequencer.rebaseDir, "head-name")))
    if sequencer.currentOp(repo) ~= "rebase" then
      detached = "(" .. revision.headDescription(repo) .. ")"
    elseif str.startsWith(moving, heads) then
      detached = "(no branch, rebasing " .. moving:sub(#heads + 1) .. ")"
    else
      detached = "(no branch, rebasing detached HEAD " ..
                 repository.uniqueAbbrev(repo, hOid) .. ")"
    end
  end

  local width = #detached
  for _, r in ipairs(rows) do width = math.max(width, #shownName(r)) end

  -- One row.  `refName` is "" for the detached-HEAD row.  The `*` row is
  -- green and remote rows red, the name column only, padded before colouring.
  local function line(mark, name, o, refName, symTarget)
    local padded = verbose > 0 and str.alignLeft(name, width) or name
    local shown = padded
    if useColor then
      if mark == "* " then shown = color.cGreen .. padded .. color.cReset
      elseif str.startsWith(refName, remotes) then shown = color.cRed .. padded .. color.cReset end
    end
    local out = { mark, shown }
    if #symTarget > 0 then return mark .. shown .. " -> " .. refs.shortenRef(store, symTarget) end
    if verbose == 0 then return table.concat(out) end
    out[#out + 1] = " " .. repository.uniqueAbbrev(repo, o) .. " "
    -- `-vv` names the other worktree a branch is checked out in.
    if verbose > 1 and #refName > 0 and refName ~= headBranch then
      local wtPath = worktrees.checkedOutAt(repo, refName)
      if #wtPath > 0 then out[#out + 1] = "(" .. wtPath .. ") " end
    end
    local up = #refName > 0 and repository.upstreamRef(repo, refName) or ""
    if verbose > 1 and #up > 0 then
      local t = trackText(repo, refName, false)
      out[#out + 1] = "[" .. refs.shortenRef(store, up) .. (#t > 0 and (": " .. t) or "") .. "] "
    elseif verbose == 1 and #refName > 0 then
      local t = trackText(repo, refName, true)
      if #t > 0 then out[#out + 1] = t .. " " end
    end
    out[#out + 1] = tipSubject(repo, o)
    return table.concat(out)
  end

  if #detached > 0 then util.echo(line("* ", detached, hOid, "", "")) end
  for _, r in ipairs(rows) do
    -- `+` marks a branch some other worktree has checked out.
    local mark = r.rf.name == headBranch and "* "
                 or #worktrees.checkedOutAt(repo, r.rf.name) > 0 and "+ "
                 or "  "
    util.echo(line(mark, shownName(r), r.oid, r.rf.name, r.rf.symTarget))
  end
  return 0
end

-- ---------------------------------------------------------------------------
-- Creating, deleting, renaming
-- ---------------------------------------------------------------------------

---`branch <name> [<start>]`: refuse a bad or taken name, write the ref with
---a reflog line naming where it came from, and set up tracking when
---`branch.autoSetupMerge` says to.
---@param c Ctx
---@param name string
---@param startPoint string
---@param force boolean
---@param quiet boolean
---@param track boolean
---@param trackGiven boolean
function M.createBranch(c, name, startPoint, force, quiet, track, trackGiven)
  local repo = cli.repo(c)
  local store = repository.refs(repo)
  util.failIf(not refname.isValidRefname(heads .. name, {}),
              "'" .. name .. "' is not a valid branch name")
  local full = heads .. name
  local existing = refs.found(refs.readRef(store, full))
  util.failIf(existing and not force, "a branch named '" .. name .. "' already exists")
  -- Any worktree, not only this one (worktrees.lua).
  if existing then
    local where = worktrees.checkedOutAt(repo, full)
    util.failIf(#where > 0, "cannot force update the branch '" .. name ..
                "' used by worktree at '" .. where .. "'")
  end

  -- With no start point the reflog records the branch the new one came from.
  local headName = repository.headRefName(repo)
  local start = #startPoint > 0 and startPoint
                or str.startsWith(headName, heads) and headName:sub(#heads + 1)
                or "HEAD"
  local o = revision.resolveCommittish(repo, start)
  local dFound, dFull = refs.dwimRef(store, start)
  local startRef = dFound and dFull or ""

  refs.updateRef(store, full, o,
    { msg = (existing and "branch: Reset to " or "branch: Created from ") .. start })
  if trackGiven and not track then return end
  if (trackGiven and track) or trackingFor(repo, startRef) then
    if #startRef > 0 then M.setBranchUpstream(c, name, startRef, quiet) end
  end
end

---`-d`/`-D` over several names: every refusal but "not merged" is an
---`error:` and exit 1, so the others are still tried.
---@return integer
local function deleteBranches(c, names, force, quiet, remote)
  local repo = cli.repo(c)
  local store = repository.refs(repo)
  local prefix = remote and remotes or heads
  local headFound, _, headOid = refs.resolveRef(store, refs.headRef)
  local result = 0
  for _, name in ipairs(names) do
    local full = str.startsWith(name, refs.refsPrefix) and name or prefix .. name
    local r = refs.readRef(store, full)
    local usedAt = (refs.found(r) and not remote) and worktrees.checkedOutAt(repo, full) or ""
    if not refs.found(r) then
      io.stderr:write("error: branch '", name, "' not found\n")
      result = 1
    elseif #usedAt > 0 then
      io.stderr:write("error: cannot delete branch '", name, "' used by worktree at '",
                      usedAt, "'\n")
      result = 1
    else
      if not force then
        -- "Merged": reachable from HEAD, or already pushed to its upstream.
        local merged = headFound and revwalk.isAncestor(repo, r.oid, headOid)
        local up = repository.upstreamRef(repo, full)
        if not merged and #up > 0 then
          local thereFound, _, there = refs.resolveRef(store, up)
          merged = thereFound and revwalk.isAncestor(repo, r.oid, there)
        end
        util.failIf(not merged, "the branch '" .. name .. "' is not fully merged; " ..
                    "'gittle branch -D " .. name .. "' deletes it anyway")
      end
      refs.deleteRef(store, full, { msg = "branch: deleted" })
      if not quiet then
        util.echo("Deleted " .. (remote and "remote-tracking " or "") .. "branch " .. name ..
                  " (was " .. repository.uniqueAbbrev(repo, r.oid) .. ").")
      end
    end
  end
  return result
end

---A rename moves the ref, its reflog, its configuration section, and HEAD if
---it was pointing here -- in git's order
---(`refs/files-backend.c:files_copy_or_rename_ref`): the reflog first,
---because deleting the old ref takes its log; HEAD last, so its log records
---the branch going and arriving.
local function renameBranch(c, oldName, newName, force)
  local repo = cli.repo(c)
  local store = repository.refs(repo)
  local old, dest = heads .. oldName, heads .. newName
  util.failIf(not refname.isValidShortName(heads, newName), "'" .. newName .. "' is not a valid branch name")
  local r = refs.readRef(store, old)
  util.failIf(not refs.found(r), "no branch named '" .. oldName .. "'")
  util.failIf(refs.found(refs.readRef(store, dest)) and not force,
              "a branch named '" .. newName .. "' already exists")

  local logmsg = "Branch: renamed " .. old .. " to " .. dest
  local wasHead = repository.headRefName(repo) == old
  local oldLog = refs.reflogPath(store, old)
  if sys.fileExists(oldLog) then
    local newLog = refs.reflogPath(store, dest)
    sys.mkdirAll(pathm.parentDir(newLog))
    local ok, err = sys.rename(oldLog, newLog)
    util.failIf(not ok, "cannot move '" .. oldLog .. "': " .. tostring(err))
  end
  refs.deleteRef(store, old, { msg = logmsg })
  -- The new name has no previous value, but its log must say where the
  -- branch came from: the old value is forced to the branch's own.
  refs.updateRef(store, dest, r.oid, { msg = logmsg, logOld = r.oid, haveLogOld = true })
  if wasHead then refs.writeSymRef(store, refs.headRef, dest, logmsg) end

  local cfgPath = pathm.join(repo.gitDir, "config")
  for _, key in ipairs({ "remote", "merge", "rebase", "description" }) do
    local v = config.get(repo.cfg, "branch." .. oldName .. "." .. key)
    if #v > 0 then
      config.setConfigValue(cfgPath, "branch." .. newName .. "." .. key, v)
      config.unsetConfigValue(cfgPath, "branch." .. oldName .. "." .. key, true)
    end
  end
end

-- ---------------------------------------------------------------------------
-- Entry point
-- ---------------------------------------------------------------------------

local synopsis = "[<options>] [<pattern>…]\n[-f] <branch> [<start-point>]\n" ..
  "(-d | -D) [-r] <branch>…\n(-m | -M) [<old-branch>] <new-branch>"
local options = {
  cli.opt { "-l|--list", help = "list branches (the default)" },
  cli.opt { "-a|--all", help = "list local and remote-tracking branches" },
  cli.opt { "-r|--remotes", help = "list remote-tracking branches" },
  cli.opt { "-v|--verbose", "count", help = "show the tip commit, and with -vv the upstream" },
  cli.opt { "--show-current", help = "print the branch HEAD is on" },
  cli.opt { "-d|--delete", help = "delete a branch" },
  cli.opt { "-D", help = "delete a branch even if it is not merged" },
  cli.opt { "-m|--move", help = "rename a branch" },
  cli.opt { "-M", help = "rename over an existing branch" },
  cli.opt { "-f|--force", help = "overwrite an existing branch" },
  cli.opt { "-q|--quiet", help = "say nothing on success" },
  cli.opt { "-t|--track", help = "set up upstream tracking from the start point" },
  cli.opt { "--no-track", help = "do not set up tracking" },
  cli.opt { "--contains", "optNext", arg = "[<commit>]",
            help = "list only branches containing <commit> (HEAD by default)" },
  cli.opt { "--color", "optValue", arg = "[=<when>]",
            help = "colour the current and remote-tracking branches" },
  cli.opt { "--no-color" },
  cli.opt { "-c|--copy|-C|--create-reflog", "refused", help = "docs/06" },
  cli.opt { "-u|--set-upstream-to|--unset-upstream", "refused",
            help = "trimmed (docs/minimize-2.md B4); an upstream is branch.<name>.remote and .merge, and push -u writes them" },
  cli.opt { "--sort|--format|--points-at|--no-contains|--merged|--no-merged|--edit-description",
            "refused", help = "trimmed (docs/minimize.md §3, B4)" },
}

---Entry point: parse, then dispatch on which job the options and
---positionals add up to -- show-current, delete, rename, create, or list.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdBranch(c, args)
  local o = cli.parse(options, args, "branch", synopsis)
  local f = { patterns = {}, contains = {} }
  for _, v in ipairs(o:vals("contains")) do
    f.contains[#f.contains + 1] = revision.resolveCommittish(cli.repo(c), v == "" and "HEAD" or v)
  end
  local kinds = nil
  local track, trackGiven = false, false
  local useColor = color.isTty()   -- git's `color.ui=auto`
  for k, v in o:occurrences() do   -- the last of -a/-r, and of -t/--no-track, wins
    if k == "all" then kinds = { ["local"] = true, remote = true }
    elseif k == "remotes" then kinds = { remote = true }
    elseif k == "track" then track, trackGiven = true, true
    elseif k == "no-track" then track, trackGiven = false, true
    elseif k == "no-color" then useColor = false
    elseif k == "color" then useColor = color.resolveColor(v)
    end
  end
  local verbose = o:count("verbose")
  local list, quiet = o:has("list"), o:has("quiet")
  local force = o:has("force") or o:has("D") or o:has("M")
  local del = o:has("delete") or o:has("D")
  local move = o:has("move") or o:has("M")
  local rest = {}
  for i, a in ipairs(o.args) do rest[i] = a end
  local repo = cli.repo(c)
  kinds = kinds or { ["local"] = true }

  if o:has("show-current") then
    local name = repository.headRefName(repo)
    if str.startsWith(name, heads) then util.echo(name:sub(#heads + 1)) end
    return 0
  end

  if del then
    util.failIf(#rest == 0, "branch name required")
    return deleteBranches(c, rest, force, quiet, kinds.remote == true)
  end

  if move then
    util.failIf(#rest == 0 or #rest > 2, o.use)
    -- The last argument is the new name; the old, if given, precedes it.
    local dest = table.remove(rest)
    local src = #rest > 0 and rest[1] or repository.headRefName(repo)
    if #rest == 0 then
      util.failIf(not str.startsWith(src, heads), "cannot rename a detached HEAD")
      src = src:sub(#heads + 1)
    end
    renameBranch(c, src, dest, force)
    return 0
  end

  -- A bare name creates; otherwise list, with the leftovers as patterns.
  if #rest > 0 and not list and verbose == 0 and #f.patterns == 0 then
    util.failIf(#rest > 2, o.use)
    M.createBranch(c, rest[1], rest[2] or "", force, quiet, track, trackGiven)
    return 0
  end

  for _, a in ipairs(rest) do f.patterns[#f.patterns + 1] = a end
  return listBranches(c, f, kinds, verbose, useColor)
end

return M
