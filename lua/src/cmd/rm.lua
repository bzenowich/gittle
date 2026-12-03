-- `rm` -- take paths out of the index, and usually off the disk too.
--
-- In scope (docs/08): `<pathspec>...`, `-f`, `-n`, `-r`, `--cached`, `-q`,
-- `--`.  Cut: `--ignore-unmatch`, `--sparse`, `--pathspec-from-file`.
--
-- Almost all of it is the refusal (`builtin/rm.c:check_local_mod`), which
-- has three answers because there are three ways content could be lost: the
-- index differs from the file *and* HEAD (only `-f`), from HEAD only, or from
-- the file only (`--cached` or `-f`).  `-r` is about how an argument
-- matched -- as a directory prefix rather than a wildcard -- which is why
-- the pathspec reports a match kind.

local cli, index, pathspec = require "cli", require "index", require "pathspec"
local refs, repository, util = require "refs", require "repository", require "util"
local worktree, sys = require "worktree", require "sys"

local M = {}

local synopsis = "[-f] [-n] [-r] [--cached] [-q] [--] <pathspec>…"
local options = {
  cli.opt { "-f|--force", help = "remove despite local or staged changes" },
  cli.opt { "-n|--dry-run", help = "report what would be removed, remove nothing" },
  cli.opt { "-r", help = "recurse into directories" },
  cli.opt { "--cached", help = "remove from the index only, leave the file" },
  cli.opt { "-q|--quiet", help = "report nothing" },
  cli.opt { "--ignore-unmatch|--sparse|--pathspec-from-file|--pathspec-file-nul",
            "refused", help = "docs/08" },
}

-- The three refusals, in the order git reports them; they differ only in
-- their words, so they are a table.
local useCached = "\n(use --cached to keep the file, or -f to force removal)"
local refusalText = {
  { one = "the following file has staged content different from both the\n" ..
          "file and the HEAD:",
    many = "the following files have staged content different from both the\n" ..
           "file and the HEAD:",
    hint = "\n(use -f to force removal)" },
  { one = "the following file has changes staged in the index:",
    many = "the following files have changes staged in the index:", hint = useCached },
  { one = "the following file has local modifications:",
    many = "the following files have local modifications:", hint = useCached },
}

---git's `print_error_files`: one `error:` per group, the paths indented
---under it, then the advice.  Returns whether there was anything to say.
---@param kind integer
---@param files string[]
---@return boolean
local function report(kind, files)
  if #files == 0 then return false end
  local t = refusalText[kind]
  local msg = { #files == 1 and t.one or t.many }
  for _, f in ipairs(files) do msg[#msg + 1] = "\n    " .. f end
  io.stderr:write("error: ", table.concat(msg), t.hint, "\n")
  return true
end

---Entry point: parse, check every path's safety before removing any, then
---remove from the index and, unless `--cached`, the tree.
---@param c Ctx
---@param argv string[]
---@return integer
function M.cmdRm(c, argv)
  local o = cli.parse(options, argv, "rm", synopsis)
  local force, dryRun, recursive = o:has("force"), o:has("dry-run"), o:has("r")
  local cached, quiet = o:has("cached"), o:has("quiet")
  local specs = o.args
  util.failIf(#specs == 0, "No pathspec was given. Which files should I remove?")

  local repo = cli.repo(c)
  util.failIf(not cached and #repo.workTree == 0, "this operation must be run in a work tree")
  local ps = pathspec.parsePathspec(specs, repo.prefix, true)
  local idx = index.readIndex(repository.indexPath(repo))

  local paths = {}          -- index order, one entry per stage
  for _, e in ipairs(idx.entries) do
    if pathspec.matches(ps, e.path) then paths[#paths + 1] = e.path end
  end

  -- Every argument must have named something, and one that named a
  -- directory must have said `-r`.  Both fatal before anything is removed.
  local kinds = pathspec.matchKinds(ps, paths)
  for i = 1, pathspec.itemCount(ps) do
    local raw = pathspec.itemRaw(ps, i)
    util.failIf(kinds[i] == "none", "pathspec '" .. raw .. "' did not match any files")
    util.failIf(not recursive and kinds[i] == "recursive",
                "not removing '" .. (#raw > 0 and raw or ".") .. "' recursively without -r")
  end

  if not force then
    local head = {}
    local found, _, h = refs.resolveRef(repository.refs(repo), refs.headRef)
    if found then head = worktree.flatten(repo, (repository.peelTo(repo, h, "tree"))) end
    local group = { {}, {}, {} }
    local seen = nil
    for _, p in ipairs(paths) do
      if p ~= seen then
        seen = p
        local st = index.find(idx, p) and index.statPath(repository.workTreePath(repo, p))
        -- unmerged (no stage 0), already gone, or a directory: nothing to lose
        if st and not sys.isDirMode(st.mode) then
          local localChanges = not worktree.workingMatches(repo, idx, p)
          local v = worktree.versionOf(idx, p)
          local stagedChanges = not head[p] or not worktree.sameVersion(head[p], v)
          if localChanges and stagedChanges then group[1][#group[1] + 1] = p
          elseif not cached then
            if stagedChanges then group[2][#group[2] + 1] = p end
            if localChanges then group[3][#group[3] + 1] = p end
          end
        end
      end
    end
    local errs = false
    for k = 1, 3 do errs = report(k, group[k]) or errs end
    if errs then return 1 end
  end

  local gitlinks = {}               -- asked before the entries go
  for _, p in ipairs(paths) do gitlinks[p] = worktree.isGitlink(idx, p) end
  for _, p in ipairs(paths) do
    -- Buffered, not `util.echo`: git's lines sit in stdio until exit, so a
    -- removal that dies below prints its `fatal:` before them.
    if not quiet then io.stdout:write("rm '", p, "'\n") end
    index.removePath(idx, p)
  end
  if dryRun then return 0 end

  -- Never recursive: a tracked file that is now a directory stays.  If the
  -- *first* path cannot go, nothing has happened and the command is abandoned
  -- with the index unwritten; after one success later failures are silent
  -- (`builtin/rm.c:cmd_rm`, the `removed` flag).
  if not cached then
    local removed = false
    for _, p in ipairs(paths) do
      if worktree.removeWorkingPath(repo, p, gitlinks[p], false) then
        removed = true
      elseif not removed then
        util.fail("gittle rm: '" .. p .. "': " .. sys.strerror())
      end
    end
  end
  index.writeIndex(idx)
  return 0
end

return M
