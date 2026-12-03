-- `fetch` -- bring a remote's refs and objects up to date here.
--
-- In scope (docs/05 `fetch-options`, docs/07): `<repository>`, `<refspec>`,
-- `-t`/`--tags`, `--no-tags`, `-f`/`--force`, `-p`/`--prune`,
-- `--upload-pack`, `-q`, `-v`.  Everything shallow, everything partial,
-- `--all`, `--multiple`, `--atomic`, `--dry-run` and `--porcelain` are cut.
--
-- The command is thin because the work is in remotes.lua; what is here is
-- the decision of *which refspecs apply*, which has three cases and no
-- fourth:
--
-- * refspecs on the command line -- exactly those, and every ref they fetch
--   is a merge candidate in `FETCH_HEAD` (that is what makes
--   `gittle pull origin main` work);
-- * a configured remote and no refspecs -- `remote.<name>.fetch`, all of them;
-- * a bare URL -- no refspec at all, so nothing but `FETCH_HEAD` is written,
--   which is what git does.

local cli, refspec, remotes = require "cli", require "refspec", require "remotes"
local str = require "str"

local M = {}

local synopsis = "[<options>] [<repository> [<refspec>…]]"

---The option rows, exported: `pull` parses them alongside its own.
M.fetchOptions = {
  cli.opt { "-t|--tags", help = "fetch all tags" },
  cli.opt { "--no-tags", help = "do not follow tags at all" },
  cli.opt { "-f|--force", help = "allow a non-fast-forward update of a local ref" },
  cli.opt { "-p|--prune", help = "delete remote-tracking refs the remote no longer has" },
  cli.opt { "--upload-pack", "value", arg = "<exec>", help = "the command to run on the far end" },
  cli.opt { "-q|--quiet", help = "report nothing but errors" },
  cli.opt { "-v|--verbose", help = "also report refs that were already up to date" },
  cli.opt { "--all|--multiple|--atomic|--dry-run|--porcelain|--refetch|--unshallow|" ..
            "--set-upstream|--append|-a", "refused", help = "docs/05" },
  cli.opt { "--depth|--deepen|--shallow-since|--shallow-exclude|--filter", "refused",
            help = "gittle has no shallow or partial clone (plan.md §1)" },
}

---A FetchOpts with every field initialised.
---@param reflogAction string
---@return FetchOpts
function M.newFetchOpts(reflogAction)
  return { tags = false, noTags = false, prune = false, force = false, quiet = false,
           verbose = false, uploadPack = "", explicitSpecs = false, report = false,
           writeFetchHead = false, reflogAction = reflogAction, autoTags = false,
           configured = {}, noReflog = false }
end

---The fetch half of a parse; `pull` parses `fetchOptions` alongside its
---own and hands the result here.
---@param o Opts
---@param opt FetchOpts
function M.applyFetchOpts(o, opt)
  opt.tags = o:has("tags")
  opt.noTags = o:has("no-tags")
  opt.force = o:has("force")
  opt.prune = o:has("prune")
  opt.quiet = o:has("quiet")
  opt.verbose = o:has("verbose")
  opt.uploadPack = o:val("upload-pack")
end

---Resolve the remote and its refspecs, then fetch.  Returns the remote so
---that `pull` can name it in its own messages, and whether a ref was refused.
---@param c Ctx
---@param positional string[]
---@param opt FetchOpts
---@return Remote remote, boolean failed
function M.runFetch(c, positional, opt)
  local repo = cli.repo(c)
  local name = positional[1] or remotes.defaultRemote(repo)
  local remote = remotes.lookupRemote(repo, name)
  opt.configured = remote.specs
  opt.autoTags = false
  for _, s in ipairs(remote.specs) do
    if s.hasDst then opt.autoTags = true end
  end
  if #positional > 1 then
    opt.explicitSpecs = true
    opt.autoTags = false
    remote.specs = {}
    for i = 2, #positional do
      local rs = refspec.parseRefspec(positional[i], false)
      if rs.hasDst then opt.autoTags = true end
      remote.specs[#remote.specs + 1] = rs
    end
  end
  opt.report = not opt.quiet
  opt.writeFetchHead = true
  local _, _, failed = remotes.fetchFrom(repo, remote, opt)
  return remote, failed
end

---Entry point: parse into `FetchOpts`, then `runFetch`.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdFetch(c, args)
  -- git's reflog action is the command line as typed -- `fetch --tags
  -- origin`, not `fetch` (`builtin/fetch.c`, `default_rla`).
  local opt = M.newFetchOpts(str.strip("fetch " .. table.concat(args, " ")))
  local o = cli.parse(M.fetchOptions, args, "fetch", synopsis)
  M.applyFetchOpts(o, opt)
  local _, failed = M.runFetch(c, o.args, opt)
  return failed and 1 or 0
end

return M
