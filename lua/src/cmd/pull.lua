-- `pull` -- `fetch`, then `merge FETCH_HEAD` (or `rebase FETCH_HEAD`).
--
-- In scope: `<repository>`, `<refspec>`, `-r`/`--rebase`, `--no-rebase`,
-- `-q`, and every option `fetch` takes, passed through.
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

local cli, config, oid, path = require "cli", require "config", require "oid", require "path"
local refs, repository, revision = require "refs", require "repository", require "revision"
local revwalk, str, util = require "revwalk", require "str", require "util"
local cmdfetch = require "cmd.fetch"

local fail, failIf = util.fail, util.failIf

local M = {}

local synopsis = "[-r | --rebase | --no-rebase] [-q] [<fetch options>] [<repository> [<refspec>…]]"
local options = {
  cli.opt { "-r|--rebase", "optValue", help = "rebase the current branch onto what was fetched" },
  cli.opt { "--no-rebase", help = "merge it instead (the default)" },
  cli.opt { "--ff-only|--squash|--autostash|--no-ff|--ff|-i", "refused", help = "docs/05, docs/08" },
}

---Entry point: parse, fetch, then merge or rebase onto `FETCH_HEAD`.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdPull(c, args)
  local spec = {}
  util.extend(spec, cmdfetch.fetchOptions)
  util.extend(spec, options)
  local o = cli.parse(spec, args, "pull", synopsis)
  local cfg = cli.repo(c).cfg
  local chosen = config.has(cfg, "pull.rebase")
  local rebase = config.getBool(cfg, "pull.rebase", false)
  -- `--rebase`, `--rebase=true`, `--rebase=false`, `--no-rebase`: the last wins.
  for k, v in o:occurrences() do
    if k == "rebase" then rebase, chosen = v ~= "false", true
    elseif k == "no-rebase" then rebase, chosen = false, true end
  end
  -- `--rebase` refuses an unclean tree before anything is fetched, and as a
  -- fatal (`builtin/pull.c:cmd_pull`, `require_clean_work_tree` not gently).
  if rebase then
    local repo = cli.repo(c)
    local found, _, head = refs.resolveRef(repository.refs(repo), refs.headRef)
    local worktree = require "worktree"
    if found and worktree.requireCleanWorkTree(repo,
         require("index").readIndex(repository.indexPath(repo)),
         worktree.flatten(repo, (repository.peelTo(repo, head, "tree"))), "pull with rebase") then
      util.exitWith(128)
    end
  end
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
    io.stderr:write("hint: pass --rebase or --no-rebase, or set pull.rebase, " ..
                    "to say which to do\n")
    fail("Need to specify how to reconcile divergent branches.")
  end
  local argv = opt.quiet and { "-q" } or {}
  -- `--rebase` with nothing of our own to replay is a fast-forward, and git
  -- runs the merge for it (`builtin/pull.c`: "if (can_ff) ... run_merge()").
  -- The rebase gets the resolved object ID, as git's does, so its reflog
  -- line names what was checked out rather than the file.
  if rebase and not revwalk.isAncestor(repo, head, other) then
    argv[#argv + 1] = oid.hex(other)
    return require("cmd.rebase").cmdRebase(c, argv)
  end
  argv[#argv + 1] = "FETCH_HEAD"
  return require("cmd.merge").cmdMerge(c, argv)
end

return M
