-- `worktree` -- a second checkout of the same repository.
--
-- In scope (docs/08): `add`, `list`, `move`, `prune`, `remove`, and
-- `-f`/`--force`, `-b`/`-B`, `-d`/`--detach`, `-q`/`--quiet`.  `lock`,
-- `unlock`, `repair`, `--porcelain`, `-z`, `--expire`, `--orphan`,
-- `--guess-remote`, `--track`, `--relative-paths` are cut.  worktrees.lua has
-- the on-disk layout; this file is the five verbs over it.
--
-- `add` is three writes and a checkout: the admin directory, the two files
-- that point at each other, HEAD -- then what `reset --hard` does, in the new
-- worktree.  git runs `git reset --hard` as a child with `GIT_DIR` and
-- `GIT_WORK_TREE` set (`builtin/worktree.c:checkout_worktree`); gittle opens
-- a second Repository on the new directory and calls the same procs.
--
-- | given | HEAD becomes | branch created |
-- |---|---|---|
-- | `add <path>`, basename is a branch | that branch | — |
-- | `add <path>`, basename is not | a new branch | named for the basename |
-- | `add <path> <branch>` | that branch | — |
-- | `add <path> <commit>` | detached | — |
-- | `add -b <new> <path> [<start>]` | the new branch | `<new>` from `<start>` |
-- | `add --detach <path> [<rev>]` | detached | — |
--
-- Underneath, the invariant: a branch is checked out in at most one
-- worktree, so anything that would break it is refused unless `-f`.

local cli, config, index, path = require "cli", require "config", require "index", require "path"
local pathspec, refs, repository = require "pathspec", require "refs", require "repository"
local revision, revwalk, status = require "revision", require "revwalk", require "status"
local str, sys, util, worktree = require "str", require "sys", require "util", require "worktree"
local worktrees = require "worktrees"

local fail, failIf = util.fail, util.failIf

local M = {}

local heads = refs.refsPrefix .. "heads/"

-- ---------------------------------------------------------------------------
-- Shared helpers
-- ---------------------------------------------------------------------------

---A path or a unique trailing path component (`worktree.c:find_worktree`).
---@param repo Repository
---@return Worktree?
local function findWorktree(repo, arg, startDir)
  local all = worktrees.allWorktrees(repo)
  local hit, hits = nil, 0
  for _, w in ipairs(all) do
    local start = #w.path - #arg     -- 0-based offset of the suffix
    if #arg > 0 and start >= 0 and (start == 0 or w.path:sub(start, start) == "/") and
       w.path:sub(start + 1) == arg then
      hit = w
      hits = hits + 1
    end
  end
  if hits == 1 then return hit end
  local want = path.absNorm(arg, startDir)
  for _, w in ipairs(all) do
    if w.path == want then return w end
  end
  return nil
end

---The worktree `move` or `remove` was aimed at: it has to exist, may not be
---the main one, and a locked one takes a second `-f`.
---@param repo Repository
---@return Worktree
local function linkedWorktree(repo, arg, startDir, force, verb)
  local w = findWorktree(repo, arg, startDir)
  if not w then fail("'" .. arg .. "' is not a working tree") end
  ---@cast w Worktree
  failIf(w.isMain, "'" .. arg .. "' is a main working tree")
  failIf(force < 2 and w.locked,
         "cannot " .. verb .. " a locked working tree;\n" ..
         "use '" .. verb .. " -f -f' to override or unlock first")
  return w
end

local function emptyDir(p) return #sys.listDir(p) == 0 end

---Can a worktree be made here?  A non-empty directory is refused; a
---registered path whose directory has gone is refused with the way out.
---@param repo Repository
local function checkCandidatePath(repo, p, shown, force, verb)
  failIf((sys.fileExists(p) or sys.dirExists(p)) and not (sys.dirExists(p) and emptyDir(p)),
         "'" .. shown .. "' already exists")
  for _, w in ipairs(worktrees.allWorktrees(repo)) do
    if w.path == p and not w.isMain then
      if (not w.locked and force >= 1) or (w.locked and force >= 2) then
        worktrees.removeAdminDir(repo, w.id)
        return
      end
      if w.locked then
        fail("'" .. shown .. "' is a missing but locked worktree;\n" ..
             "use '" .. verb .. " -f -f' to override, or 'unlock' and 'prune' " ..
             "or 'remove' to clear")
      end
      fail("'" .. shown .. "' is a missing but already registered worktree;\n" ..
           "use '" .. verb .. " -f' to override, or 'prune' or 'remove' to clear")
    end
  end
end

---A second Repository on a linked worktree.  `core.bare` is overridden: the
---shared config may say bare, and a linked worktree of a bare repo is not.
---@param c Ctx
---@return Repository
local function openLinked(c, admin, p)
  local ov = config.newConfig()
  ov.entries[#ov.entries + 1] = { key = "core.bare", value = "false", isBool = false }
  config.add(ov, c.overrides)
  return repository.openRepository(admin, p, p, false, ov)
end

---The two files that point at each other, both absolute (`--relative-paths`
---is cut).
local function linkFiles(admin, p)
  sys.writeFile(path.join(p, ".git"), "gitdir: " .. admin .. "\n")
  sys.writeFile(path.join(admin, "gitdir"), path.join(p, ".git") .. "\n")
end

-- ---------------------------------------------------------------------------
-- add
-- ---------------------------------------------------------------------------

---The basename made into a legal refname component
---(`refs.c:sanitize_refname_component`): bad characters are dropped.
---@param name string
---@return string
local function sanitizeId(name)
  local r = name:gsub("[%z\1- ~^:?*%[\\\127]", "")
  r = r:gsub("^%.+", "")
  if str.endsWith(r, ".lock") then r = r:sub(1, #r - 5) end
  if r == "" then r = "worktree" end
  return r
end

---Give the new worktree a HEAD and populate it -- `reset --hard`, in there.
---@param c Ctx
---@param repo Repository
local function worktreeCheckout(c, repo, admin, p, branch, o, isBranch)
  local wt = openLinked(c, admin, p)
  local store = repository.refs(wt)
  -- The first HEAD write is the parent's, made where a bare repository has
  -- `core.logAllRefUpdates` off; everything after it is the new worktree's.
  if isBranch then
    refs.writeSymRef(store, refs.headRef, heads .. branch, { noLog = repo.bare })
  else
    refs.updateRef(store, refs.headRef, o, { noDeref = true, noLog = repo.bare })
  end

  local idx = index.readIndex(repository.indexPath(wt))
  local tree = worktree.flatten(wt, (repository.peelTo(wt, o, "tree")))
  refs.updateRef(store, "ORIG_HEAD", o, { noDeref = true })
  worktree.resetWorkTree(wt, idx, tree)
  worktree.resetIndexTo(wt, idx, tree)
  worktree.refreshIndex(wt, idx)
  index.writeIndex(idx)
  refs.updateRef(store, refs.headRef, o, { msg = "reset: moving to HEAD" })
end

local synopsis = "add [-f] [-b <branch> | -B <branch>] [-d] [-q] <path> [<commit-ish>]\nlist\nmove <worktree> <new-path>\nremove [-f] <worktree>\nprune"
local addOptions = {
  cli.opt { "-f|--force", "count", help = "add over a branch another worktree has; -ff over a locked one" },
  cli.opt { "-d|--detach", help = "detach HEAD in the new worktree" },
  cli.opt { "-q|--quiet", help = "say nothing" },
  cli.opt { "-b", "value", arg = "<branch>", help = "create the branch first" },
  cli.opt { "-B", "value", arg = "<branch>", help = "create or reset the branch first" },
  cli.opt { "--orphan|--lock|--reason|--track|--no-track|--guess-remote|--relative-paths|--no-checkout",
            "refused", help = "docs/08" },
}
local forceOption = { cli.opt { "-f|--force", "count", help = "remove even when dirty or locked" } }

---`worktree add`: validate the path and the branch, write the admin
---directory and the `.git` file, then check the tree out.
---@param c Ctx
---@param args string[]
---@return integer
local function worktreeAdd(c, args)
  local o = cli.parse(addOptions, args, "worktree", synopsis)
  local force = o:count("force")
  local detach, quiet = o:has("detach"), o:has("quiet")
  local newBranch, newBranchForce = o:val("b"), o:val("B")
  local rest = o.args
  failIf((detach and 1 or 0) + (newBranch ~= "" and 1 or 0) + (newBranchForce ~= "" and 1 or 0) > 1,
         "options '-b', '-B', and '--detach' cannot be used together")
  failIf(#rest < 1 or #rest > 2, o.use)

  local repo = cli.repo(c)
  local store = repository.refs(repo)
  local p = path.absNorm(rest[1], c.startDir)
  -- git quotes the path back as typed (`prefix_filename`).
  local shown = path.isAbsolute(rest[1]) and rest[1] or repo.prefix .. rest[1]
  local function branchFound(name) return refs.found(refs.readRef(store, heads .. name)) end
  local function abbrev(x) return repository.uniqueAbbrev(repo, x) end

  local branch = rest[2] or refs.headRef
  local creating = newBranch
  if newBranchForce ~= "" then
    creating = newBranchForce
    if force == 0 then
      local where = worktrees.checkedOutAt(repo, heads .. newBranchForce)
      failIf(where ~= "", "'" .. newBranchForce .. "' is already used by worktree at '" ..
             where .. "'")
    end
  elseif not detach and #rest < 2 and newBranch == "" then
    -- The basename names the branch, existing or about to exist.
    local guess = path.lastPart(p)
    if branchFound(guess) then branch = guess else creating = guess end
  end

  local ok, res = util.catch(revision.resolveCommittish, repo, branch)
  if not ok then fail("invalid reference: " .. branch) end
  local o1 = res

  if not quiet then
    if newBranchForce ~= "" and branchFound(creating) then
      io.stderr:write("Preparing worktree (resetting branch '" .. creating .. "'; was at " ..
                      abbrev(refs.readRef(store, heads .. creating).oid) .. ")\n")
    elseif creating ~= "" then
      io.stderr:write("Preparing worktree (new branch '" .. creating .. "')\n")
    elseif not detach and branchFound(branch) then
      io.stderr:write("Preparing worktree (checking out '" .. branch .. "')\n")
    else
      io.stderr:write("Preparing worktree (detached HEAD " .. abbrev(o1) .. ")\n")
    end
  end

  if creating ~= "" then
    -- git runs `git branch` as a child here; its failure makes `add` return
    -- -1, exit 255.
    local bok, msg = util.catch(require("cmd.branch").createBranch, c, creating, branch,
                                newBranchForce ~= "", quiet, false, false)
    if not bok then
      io.stderr:write("gittle: " .. msg .. "\n")
      return 255
    end
    branch = creating
  end

  -- Checked after the branch is created, as git does.
  checkCandidatePath(repo, p, shown, force, "add")

  local isBranch = not detach and branchFound(branch)
  if isBranch and force == 0 then
    local where = worktrees.checkedOutAt(repo, heads .. branch)
    failIf(where ~= "", "'" .. branch .. "' is already used by worktree at '" .. where .. "'")
  end
  o1 = revision.resolveCommittish(repo, branch)

  -- A number is appended until the id is free; the id is only a label.
  local base = sanitizeId(path.lastPart(p))
  local id, n = base, 0
  while sys.dirExists(worktrees.adminDir(repo, id)) do
    n = n + 1
    id = base .. n
  end
  local admin = worktrees.adminDir(repo, id)
  sys.mkdirAll(admin)

  -- `locked` while half-built, so a concurrent `prune` leaves it alone.
  sys.writeFile(path.join(admin, "locked"), "initializing\n")
  sys.mkdirAll(p)
  linkFiles(admin, p)
  sys.writeFile(path.join(admin, "commondir"), "../..\n")
  sys.mkdirAll(path.join(admin, "refs"))

  -- Junk if anything fails from here (`builtin/worktree.c:remove_junk`);
  -- the directory was absent or empty, so everything in it is ours.
  local cok, err = pcall(worktreeCheckout, c, repo, admin, p, branch, o1, isBranch)
  if not cok then
    sys.removeAll(p)
    sys.removeAll(admin)
    error(err, 0)
  end

  sys.unlink(path.join(admin, "locked"))
  if not quiet then util.echo(revwalk.headLine(repo, o1)) end
  return 0
end

-- ---------------------------------------------------------------------------
-- list
-- ---------------------------------------------------------------------------

---`worktree list`: the main worktree first, then each linked one.  Both
---column widths are measured over every row first.
---@param c Ctx
---@param args string[]
---@return integer
local function worktreeList(c, args)
  cli.parse({}, args, "worktree", synopsis)
  local repo = cli.repo(c)
  local store = repository.refs(repo)
  local all = worktrees.allWorktrees(repo)
  local auto = repository.autoAbbrev(repo)
  local pathWidth, abbrevLen = 0, auto
  for _, w in ipairs(all) do
    pathWidth = math.max(pathWidth, #w.path)
    if not w.isBare then
      abbrevLen = math.max(abbrevLen, #repository.uniqueAbbrev(repo, w.headOid, auto))
    end
  end
  for _, w in ipairs(all) do
    local line = { w.path, str.spaces(1 + pathWidth - #w.path) }
    if w.isBare then
      line[#line + 1] = "(bare)"
    else
      line[#line + 1] = str.alignLeft(repository.uniqueAbbrev(repo, w.headOid, auto), abbrevLen) .. " "
      line[#line + 1] = w.headRef == "" and "(detached HEAD)"
                        or "[" .. refs.shortenRef(store, w.headRef) .. "]"
    end
    if w.locked then line[#line + 1] = " locked" end
    if not w.isMain and worktrees.pruneReason(repo, w.id) ~= "" then
      line[#line + 1] = " prunable"
    end
    util.echo(table.concat(line))
  end
  return 0
end

-- ---------------------------------------------------------------------------
-- move, remove, prune
-- ---------------------------------------------------------------------------

---The `.git` file and the `gitdir` file must still agree
---(`worktree.c:validate_worktree`); `remove` tolerates the directory gone.
---@param repo Repository
---@param w Worktree
local function validateWorktree(repo, w, verb)
  local dotGit = path.join(w.path, ".git")
  local why = "validation failed, cannot " .. verb .. " working tree: "
  if verb == "remove" and not sys.dirExists(w.path) and not sys.fileExists(w.path) then return end
  failIf(not sys.fileExists(dotGit), why .. "'" .. dotGit .. "' does not exist")
  local text = str.strip(util.readWholeFile(dotGit))
  local target = str.startsWith(text, "gitdir:") and str.strip(text:sub(8)) or ""
  failIf(path.normalize(target) ~= path.normalize(worktrees.adminDir(repo, w.id)),
         why .. "'" .. w.path .. "' does not point back to '" ..
         worktrees.adminDir(repo, w.id) .. "'")
end

---`move` and `remove` share `-f` (countable: `-ff` means "though locked")
---and take a fixed number of paths.
---@return integer force, string[] rest
local function forceAndPaths(args, want)
  local o = cli.parse(forceOption, args, "worktree", synopsis)
  failIf(#o.args ~= want, o.use)
  return o:count("force"), o.args
end

---`worktree move`: rename the directory and fix the two files.
---@param c Ctx
---@return integer
local function worktreeMove(c, args)
  local force, rest = forceAndPaths(args, 2)
  local repo = cli.repo(c)
  local w = linkedWorktree(repo, rest[1], c.startDir, force, "move")

  local dst = path.absNorm(rest[2], c.startDir)
  local shown = path.isAbsolute(rest[2]) and rest[2] or repo.prefix .. rest[2]
  if sys.dirExists(dst) then
    dst = path.join(dst, path.lastPart(w.path))
    shown = path.join(shown, path.lastPart(w.path))
  end
  checkCandidatePath(repo, dst, shown, force, "move")
  validateWorktree(repo, w, "move")

  local ok, err = sys.rename(w.path, dst)
  failIf(not ok, "failed to move '" .. w.path .. "' to '" .. shown .. "': " .. tostring(err))
  linkFiles(worktrees.adminDir(repo, w.id), dst)
  return 0
end

---`worktree remove`: refuse a dirty tree without `-f`, delete the directory
---and the admin directory.
---@param c Ctx
---@return integer
local function worktreeRemove(c, args)
  local force, rest = forceAndPaths(args, 1)
  local repo = cli.repo(c)
  local w = linkedWorktree(repo, rest[1], c.startDir, force, "remove")
  validateWorktree(repo, w, "remove")

  if sys.dirExists(w.path) then
    if force == 0 then
      -- git runs `status --porcelain` in there and refuses on any output.
      local other = openLinked(c, worktrees.adminDir(repo, w.id), w.path)
      local st = status.computeStatus(other, index.readIndex(repository.indexPath(other)),
                                      pathspec.parsePathspec({}), "normal")
      failIf(#st.entries > 0 or #st.untracked > 0, "'" .. rest[1] ..
             "' contains modified or untracked files, use --force to delete it")
    end
    sys.removeAll(w.path)
    failIf(sys.lexists(w.path), "failed to delete '" .. w.path .. "'")
  end
  worktrees.removeAdminDir(repo, w.id)
  local wdir = worktrees.worktreesDir(repo)
  if sys.dirExists(wdir) and emptyDir(wdir) then sys.rmdir(wdir) end
  return 0
end

---Entry point: the sub-verb is the first argument; each has its own parse.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdWorktree(c, args)
  local use = cli.usage("worktree", synopsis, {})
  failIf(#args == 0, use)
  local verb = args[1]
  local rest = { unpack(args, 2) }
  if verb == "add" then return worktreeAdd(c, rest)
  elseif verb == "list" then return worktreeList(c, rest)
  elseif verb == "move" then return worktreeMove(c, rest)
  elseif verb == "remove" then return worktreeRemove(c, rest)
  elseif verb == "prune" then
    failIf(#rest > 0, use)
    worktrees.pruneWorktrees(cli.repo(c), false, false)
    return 0
  elseif verb == "lock" or verb == "unlock" or verb == "repair" then
    fail("gittle worktree " .. verb .. " is out of scope for v1 (docs/08)")
  elseif verb == "-h" or verb == "--help" then
    util.echo(use)
    return 0
  end
  fail("unknown subcommand: " .. verb .. "\n" .. use)
  return 1
end

return M
