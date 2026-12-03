-- `clone` -- a new repository from an existing one.
--
-- In scope (docs/06): `<repository>`, `<directory>`, `-o`/`--origin`,
-- `-b`/`--branch`, `-n`/`--no-checkout`, `--bare`, `-q`,
-- `-u`/`--upload-pack`.  `-v` is cut and refused by name: a clone creates
-- every ref it writes, and the progress on screen is the *server's*
-- (docs/minimize-2.md §B4).  Everything shallow, partial, submodule,
-- template, sparse or reference-borrowing is cut, and so is `--local`:
-- gittle has one transport and uses it for local paths too.
--
-- `clone` is not a primitive.  It is `init`, then a `remote add`, then a
-- `fetch`, then a `checkout` -- the whole of the transfer is remotes.lua's
-- `fetchFrom`, the same call `fetch` makes.  What is left is the four
-- decisions clone makes that fetch never does:
--
-- * **where** -- the directory name comes off the end of the URL when it is
--   not given, with `.git` and any trailing slashes removed;
-- * **which refspec** -- a bare clone maps the remote's branches onto its own
--   (`+refs/heads/*:refs/heads/*`) and keeps no remote-tracking refs, which
--   is why its config has a `url` and no `fetch`;
-- * **which branch** -- `-b`, or whatever the remote's HEAD points at, and
--   the local branch is created to match and configured to track it;
-- * **no reflogs** for the fetched refs -- they are a copy of what the remote
--   has, not a history of changes made here, so git's initial transaction
--   writes none and gittle passes `noReflog` to say the same.

local cli, config, index, oid = require "cli", require "config", require "index", require "oid"
local path, refname, refs = require "path", require "refname", require "refs"
local refspec, remotes, repository = require "refspec", require "remotes", require "repository"
local str, sys, util, worktree = require "str", require "sys", require "util", require "worktree"
local cmdinit = require "cmd.init"

local fail, failIf = util.fail, util.failIf
local sub = string.sub

local M = {}

---`guess_dir_name` in `builtin/clone.c`: the last component of the URL,
---without a trailing slash, a `.git` suffix or a `:` from an scp-like address.
---@param url string
---@return string
local function directoryFor(url)
  local s = url:gsub("/+$", "")
  if str.endsWith(s, ".git") then s = sub(s, 1, -5) end
  s = s:gsub("/+$", "")
  for _, sep in ipairs { "/", ":" } do
    local i = str.rfind(s, sep)
    if i then s = sub(s, i + 1) end
  end
  failIf(#s == 0, "cannot guess a directory name from '" .. url .. "'")
  return s
end

---Everything after `init`: write the remote's configuration, fetch, point
---HEAD where the remote's points, and check out unless told not to.
---@param c Ctx
local function cloneInto(c, gitDir, dir, url, origin, branchArg, uploadPack,
                         bare, noCheckout, quiet)
  local cfgPath = path.join(gitDir, "config")
  -- The remote, before the fetch, so that the fetch reads its refspec from
  -- the configuration like any other -- there is no clone-only code path.
  local fetchSpec = bare and "+refs/heads/*:refs/heads/*" or refspec.defaultFetchRefspec(origin)
  config.setConfigValue(cfgPath, "remote." .. origin .. ".url", url)
  if not bare then config.setConfigValue(cfgPath, "remote." .. origin .. ".fetch", fetchSpec) end

  -- Open it only now: `openRepository` reads the configuration, which is
  -- what has just been written.
  c.gitDirOpt = gitDir
  c.workTreeOpt = bare and "" or dir
  c.bare = bare
  local repo = cli.repo(c)
  local store = repository.refs(repo)

  local rem = { name = origin, url = url, specs = { refspec.parseRefspec(fetchSpec, false) } }
  -- A clone takes the tags too: every tag pointing into the history it
  -- brings comes along with it.
  local opt = require("cmd.fetch").newFetchOpts("")
  opt.quiet, opt.uploadPack, opt.noReflog, opt.autoTags = quiet, uploadPack, true, true
  local fetched, remoteHead = remotes.fetchFrom(repo, rem, opt)

  -- What HEAD should become.  The `symref=HEAD:refs/heads/<name>`
  -- capability is the only way to see through the remote's HEAD; without
  -- one -- a detached remote HEAD -- fall back to the first branch.
  if #remoteHead == 0 then
    for _, r in ipairs(fetched) do
      if str.startsWith(r.name, "refs/heads/") then remoteHead = r.name; break end
    end
  end

  local wanted = #branchArg > 0 and branchArg or remoteHead
  local target, targetRef = oid.null, ""
  if #wanted > 0 then
    for _, r in ipairs(fetched) do
      if r.name == wanted or r.name == "refs/heads/" .. wanted or
         r.name == "refs/tags/" .. wanted then
        target, targetRef = r.oid, r.name
        break
      end
    end
  end
  failIf(#branchArg > 0 and #targetRef == 0,
         "Remote branch " .. branchArg .. " not found in upstream " .. origin)

  local reflog = "clone: from " .. url
  if #targetRef == 0 then
    -- An empty repository: nothing to check out and no branch to create --
    -- but HEAD still has to name the branch the *remote* would create, and
    -- the tracking configuration is written for it in advance.  git says so
    -- even under `--quiet`.
    io.stderr:write("warning: You appear to have cloned an empty repository.\n")
    if str.startsWith(remoteHead, "refs/heads/") then
      if repository.headRefName(repo) ~= remoteHead then
        refs.writeSymRef(store, refs.headRef, remoteHead, { noLog = true })
      end
      if not bare then
        local b = sub(remoteHead, #"refs/heads/" + 1)
        config.setConfigValue(cfgPath, "branch." .. b .. ".remote", origin)
        config.setConfigValue(cfgPath, "branch." .. b .. ".merge", remoteHead)
      end
    end
    return
  end

  local onBranch = str.startsWith(targetRef, "refs/heads/")
  local localBranch = onBranch and targetRef or ""
  if not bare then
    if onBranch then
      refs.updateRef(store, localBranch, target, { msg = reflog })
      -- The message goes on the symref write, not the branch's: HEAD's log
      -- has one entry after a clone, and this is it.
      refs.writeSymRef(store, refs.headRef, localBranch, reflog)
      -- `origin/HEAD` records which branch the remote considers its default.
      if str.startsWith(remoteHead, "refs/heads/") then
        refs.writeSymRef(store, "refs/remotes/" .. origin .. "/HEAD",
                         "refs/remotes/" .. origin .. "/" .. sub(remoteHead, #"refs/heads/" + 1),
                         reflog)
      end
      local b = sub(targetRef, #"refs/heads/" + 1)
      config.setConfigValue(cfgPath, "branch." .. b .. ".remote", origin)
      config.setConfigValue(cfgPath, "branch." .. b .. ".merge", targetRef)
    else
      -- `-b <tag>` leaves HEAD detached, exactly as a checkout of a tag would.
      refs.updateRef(store, refs.headRef, target, { msg = reflog, noDeref = true })
    end
  else
    -- A bare clone has the branches themselves; HEAD only has to name one.
    if onBranch then refs.writeSymRef(store, refs.headRef, localBranch)
    else refs.updateRef(store, refs.headRef, target, { msg = reflog, noDeref = true }) end
  end

  if not bare and not noCheckout then
    local idx = index.readIndex(repository.indexPath(repo))
    local tree = worktree.flatten(repo, (repository.peelTo(repo, target, "tree")))
    worktree.resetWorkTree(repo, idx, tree)
    worktree.resetIndexTo(repo, idx, tree)
    index.writeIndex(idx)
  end
end

local synopsis = "[<options>] <repository> [<directory>]"
local options = {
  cli.opt { "-o|--origin", "value", arg = "<name>", help = "name of the remote to create (default: origin)" },
  cli.opt { "-b|--branch", "value", arg = "<name>", help = "check out this branch (or tag) instead of the remote's HEAD" },
  cli.opt { "-n|--no-checkout", help = "do not check out a working tree" },
  cli.opt { "--bare", help = "create a bare repository" },
  cli.opt { "-u|--upload-pack", "value", arg = "<exec>", help = "the command to run on the far end" },
  cli.opt { "-q|--quiet", help = "report nothing but errors" },
  cli.opt { "-v|--verbose", "refused",
            help = "a clone's progress is the server's, and every ref it writes is new" },
  cli.opt { "--mirror|--sparse|--separate-git-dir|--template|--reference|--dissociate|" ..
            "--recurse-submodules|--single-branch|--no-single-branch|-l|--local|--no-hardlinks|" ..
            "-s|--shared|--revision|--ref-format|--bundle-uri", "refused", help = "docs/06" },
  cli.opt { "--depth|--deepen|--shallow-since|--shallow-exclude|--filter", "refused",
            help = "gittle has no shallow or partial clone (plan.md §1)" },
}

---Entry point: parse, pick the directory, create the repository, then
---`cloneInto` -- and remove the directory again if anything fails.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdClone(c, args)
  local o = cli.parse(options, args, "clone", synopsis)
  local origin = o:val("origin", "origin")
  local branchArg = o:val("branch")
  local uploadPack = o:val("upload-pack")
  local bare = c.bare or o:has("bare")
  local noCheckout = o:has("no-checkout")
  local quiet = o:has("quiet")
  local positional = o.args
  failIf(#positional == 0 or #positional > 2, o.use)
  failIf(not refname.isValidRefname(refs.refsPrefix .. "remotes/" .. origin .. "/x"),
         "'" .. origin .. "' is not a valid remote name")

  local url = positional[1]
  local shown = positional[2] or directoryFor(url)
  local dir = path.absNorm(shown, c.startDir)
  if sys.dirExists(dir) and #sys.listDir(dir) > 0 then
    fail("destination path '" .. path.lastPart(dir) ..
         "' already exists and is not an empty directory.")
  end
  failIf(sys.fileExists(dir), "'" .. dir .. "' exists and is not a directory")

  if not quiet then
    util.echo((bare and "Cloning into bare repository '" or "Cloning into '") .. shown .. "'...")
  end

  local gitDir = bare and dir or path.join(dir, ".git")
  local madeDir = not sys.dirExists(dir)
  sys.mkdirAll(dir)
  cmdinit.createRepository(gitDir, bare, cmdinit.defaultInitialBranch())

  -- Anything that fails from here on has already created a directory, and a
  -- half-cloned repository left where the user asked for a whole one is
  -- worse than the error.  git calls this its "junk" and removes it the same
  -- way.
  local ok, err = pcall(cloneInto, c, gitDir, dir, url, origin, branchArg, uploadPack,
                        bare, noCheckout, quiet)
  if not ok then
    sys.removeAll(gitDir)
    if madeDir then sys.removeAll(dir) end
    error(err, 0)
  end
  return 0
end

return M
