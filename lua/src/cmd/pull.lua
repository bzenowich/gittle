-- `pull` -- `fetch`, then `merge FETCH_HEAD`.
--
-- In scope: `<repository>`, `<refspec>`, `--no-rebase`, `-q`, and every
-- option `fetch` takes, passed through.  `--rebase` went with `rebase`
-- (docs/minimize-3.md), and so does `pull.rebase=true`: both refuse by name
-- rather than quietly merge where a rebase was asked for.
--
-- `git-pull.sh` was exactly this until it was translated to C in 2015.
-- `FETCH_HEAD` is the interface, not a private channel: `fetch` writes the
-- merge candidates before the `not-for-merge` lines precisely so that
-- `FETCH_HEAD` as a revision names the thing to merge
-- (`builtin/fetch.c:store_updated_refs`).
--
-- The one decision of its own is git's since 2.27: when `pull.rebase` is set
-- neither in the configuration nor on the command line and the two histories
-- have diverged, refuse rather than pick (`builtin/pull.c`, "divergent").
-- gittle keeps the refusal so that it agrees with git about when a pull
-- needs to be told; `--no-rebase` or `pull.rebase=false` is the answer.

local cli, config, oid, path = require "cli", require "config", require "oid", require "path"
local refs, repository, revision = require "refs", require "repository", require "revision"
local revwalk, str, util = require "revwalk", require "str", require "util"
local cmdfetch = require "cmd.fetch"

local fail, failIf = util.fail, util.failIf

local M = {}

local synopsis = "[--no-rebase] [-q] [<fetch options>] [<repository> [<refspec>…]]"
local options = {
  cli.opt { "--no-rebase", help = "merge what was fetched (what gittle always does)" },
  cli.opt { "-r|--rebase", "refused", help = "rebase is cut (docs/minimize-3.md)" },
  cli.opt { "--ff-only|--squash|--autostash|--no-ff|--ff|-i", "refused", help = "docs/05, docs/08" },
}

---Entry point: parse, fetch, then merge `FETCH_HEAD`.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdPull(c, args)
  local spec = {}
  util.extend(spec, cmdfetch.fetchOptions)
  util.extend(spec, options)
  local o = cli.parse(spec, args, "pull", synopsis)
  local cfg = cli.repo(c).cfg
  local chosen = config.has(cfg, "pull.rebase") or o:has("no-rebase")
  failIf(not o:has("no-rebase") and config.getBool(cfg, "pull.rebase", false),
         "pull.rebase is set, and gittle has no rebase (docs/minimize-3.md); " ..
         "pass --no-rebase to merge instead")
  local opt = cmdfetch.newFetchOpts(str.strip("pull " .. table.concat(args, " ")))
  cmdfetch.applyFetchOpts(o, opt)
  c.reflogAction = opt.reflogAction
  local _, failed = cmdfetch.runFetch(c, o.args, opt)
  failIf(failed, "some refs could not be updated")

  local repo = cli.repo(c)
  local first = str.splitLines(util.readWholeFile(path.join(repo.gitDir, "FETCH_HEAD")))[1] or ""
  failIf(str.contains(first, "not-for-merge"),
         "nothing to merge: this branch has no upstream, so name one as " ..
         "'gittle pull <repository> <refspec>'")
  local _, _, head = refs.resolveRef(repository.refs(repo), refs.headRef)
  local other = revision.resolveRevish(repo, "FETCH_HEAD")
  if not chosen and head ~= oid.null and not revwalk.isAncestor(repo, head, other) and
     not revwalk.isAncestor(repo, other, head) then
    -- Two lines, deliberately: the sentence stays git's word for word, and
    -- the remedy rides on a `hint:` line, which the oracle drops on both
    -- sides.
    io.stderr:write("hint: pass --no-rebase, or set pull.rebase=false, " ..
                    "to merge\n")
    fail("Need to specify how to reconcile divergent branches.")
  end
  local argv = opt.quiet and { "-q" } or {}
  argv[#argv + 1] = "FETCH_HEAD"
  return require("cmd.merge").cmdMerge(c, argv)
end

return M
