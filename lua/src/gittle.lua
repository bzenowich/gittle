-- gittle -- a minimal git, in LuaJIT.
--
-- One entry point, busybox-style: `main` looks at `basename(argv[0])` first,
-- and a `git-<verb>` name dispatches straight to that verb.
--
-- The command table is the dispatch and the help text both.  Each row names
-- the module that implements the verb and the function in it; the module is
-- `require`d only when its verb runs.  That is the Lua-centric half of the
-- Nim's static import list: a cold start of `gittle status` loads the
-- dozen modules `status` needs and not the forty it does not.

local util, path, str, sys = require "util", require "path", require "str", require "sys"
local cli = require "cli"

local version = "gittle version 0.1.0"

local M = {}

-- verb, module, function, summary
local commands = {
  { "add", "cmd.add", "cmdAdd", "stage content into the index" },
  { "branch", "cmd.branch", "cmdBranch", "list, create, rename and delete branches" },
  { "cat-file", "cmd.catfile", "cmdCatFile", "inspect objects" },
  { "check-ignore", "cmd.checkignore", "cmdCheckIgnore", "say why a path is ignored" },
  { "checkout", "cmd.checkout", "cmdCheckout", "switch branches, or restore files" },
  { "cherry-pick", "cmd.cherrypick", "cmdCherryPick", "replay existing commits onto this branch" },
  { "clean", "cmd.clean", "cmdClean", "delete untracked files" },
  { "clone", "cmd.clone", "cmdClone", "copy a repository into a new directory" },
  { "commit", "cmd.commit", "cmdCommit", "record the staged content as a new commit" },
  { "config", "cmd.config", "cmdConfig", "read and write configuration" },
  { "diff", "cmd.diff", "cmdDiff", "show changes between trees, index and working tree" },
  { "fetch", "cmd.fetch", "cmdFetch", "download objects and refs from a remote" },
  { "for-each-ref", "cmd.foreachref", "cmdForEachRef", "list refs through a format string" },
  { "gc", "cmd.gc", "cmdGc", "pack this repository's history, with the remote's help" },
  { "grep", "cmd.grep", "cmdGrep", "search tracked content" },
  { "hash-object", "cmd.hashobject", "cmdHashObject", "compute, and optionally store, an object ID" },
  { "init", "cmd.init", "cmdInit", "create a repository" },
  { "log", "cmd.log", "cmdLog", "show commit history" },
  { "ls-files", "cmd.lsfiles", "cmdLsFiles", "list index and working-tree files" },
  { "ls-remote", "cmd.lsremote", "cmdLsRemote", "list the refs a remote advertises" },
  { "ls-tree", "cmd.lstree", "cmdLsTree", "list a tree object's entries" },
  { "merge", "cmd.merge", "cmdMerge", "join another history into this one" },
  { "merge-base", "cmd.mergebase", "cmdMergeBase", "find the common ancestor of two commits" },
  { "merge-file", "cmd.mergefile", "cmdMergeFile", "three-way merge of three files" },
  { "mv", "cmd.mv", "cmdMv", "move or rename a tracked path" },
  { "pull", "cmd.pull", "cmdPull", "fetch from a remote and integrate" },
  { "push", "cmd.push", "cmdPush", "send refs and objects to a remote" },
  { "rebase", "cmd.rebase", "cmdRebase", "replay commits onto a different base" },
  { "reflog", "cmd.reflog", "cmdReflog", "show where a ref has been" },
  { "remote", "cmd.remote", "cmdRemote", "manage the set of named remotes" },
  { "reset", "cmd.reset", "cmdReset", "move HEAD, the index and the working tree" },
  { "restore", "cmd.checkout", "cmdRestore", "restore working-tree and index files" },
  { "rev-list", "cmd.revlist", "cmdRevList", "walk history and list the objects it reaches" },
  { "rev-parse", "cmd.revparse", "cmdRevParse", "resolve revisions and report repository layout" },
  { "rm", "cmd.rm", "cmdRm", "remove files from the working tree and the index" },
  { "revert", "cmd.cherrypick", "cmdRevert", "undo commits with new commits" },
  { "show", "cmd.show", "cmdShow", "display objects" },
  { "stash", "cmd.stash", "cmdStash", "set aside uncommitted work" },
  { "stage", "cmd.add", "cmdAdd", "stage content into the index (an alias of add)" },
  { "status", "cmd.status", "cmdStatus", "report working tree state" },
  { "switch", "cmd.checkout", "cmdSwitch", "change branches" },
  { "tag", "cmd.tag", "cmdTag", "create, list and delete tags" },
  { "update-ref", "cmd.updateref", "cmdUpdateRef", "create, update and delete refs" },
  { "worktree", "cmd.worktree", "cmdWorktree", "manage linked working trees" },
  { "write-tree", "cmd.writetree", "cmdWriteTree", "write the index out as a tree" },
  { "version", nil, nil, "print the version" },
  { "help", nil, nil, "print this message" },
}

local function usageText()
  local out = { [[usage: gittle [<options>] <command> [<args>]

Options before the command:
   -C <path>             run as if started in <path>
   --git-dir=<path>      set the repository directory
   --work-tree=<path>    set the working tree root
   --bare                treat the repository as bare
   -c <name>=<value>     override a configuration variable
   -P, --no-pager        never page output (gittle never pages)
   -v, --version         print the version
   -h, --help            print this message

Commands:]] }
  for _, cmd in ipairs(commands) do
    out[#out + 1] = "\n   " .. str.alignLeft(cmd[1], 22) .. cmd[4]
  end
  return table.concat(out)
end

---Dispatch a verb through the table.
---@param c Ctx
---@param verb string
---@param args string[]
---@return integer
local function runVerb(c, verb, args)
  for _, cmd in ipairs(commands) do
    if cmd[1] == verb then
      if verb == "version" then util.echo(version); return 0 end
      if verb == "help" then util.echo(usageText()); return 0 end
      local mod = require(cmd[2])
      return mod[cmd[3]](c, args)
    end
  end
  util.fail("'" .. verb .. "' is not a gittle command. See 'gittle help'.")
  return 1
end

---Consume the driver's own options, stopping at the first that is not one.
---@param c Ctx
---@param argv string[]
---@return string verb, string[] rest
local function parseDriver(c, argv)
  local i = 1
  while i <= #argv do
    local a = argv[i]
    if a == "" or a:sub(1, 1) ~= "-" then return a, { unpack(argv, i + 1) } end
    if a == "-v" or a == "--version" then
      util.echo(version); util.exitWith(0)
    elseif a == "-h" or a == "--help" then
      util.echo(usageText()); util.exitWith(0)
    elseif a == "-C" then
      i = i + 1
      util.failIf(i > #argv, "option '-C' requires a value")
      c.startDir = path.absNorm(argv[i], c.startDir)
      util.failIf(not sys.dirExists(c.startDir), "cannot change to '" .. argv[i] .. "'")
    elseif a == "-c" then
      i = i + 1
      util.failIf(i > #argv, "option '-c' requires a value")
      local eq = argv[i]:find("=", 1, true)
      util.failIf(not eq or eq <= 1, "invalid config format: " .. argv[i])
      local e = c.overrides.entries
      e[#e + 1] = { key = argv[i]:sub(1, eq - 1), value = argv[i]:sub(eq + 1), isBool = false }
    elseif a == "--bare" then
      c.bare = true
    elseif a == "-P" or a == "--no-pager" then
      -- gittle never pages
    elseif str.startsWith(a, "--git-dir=") then
      c.gitDirOpt = a:sub(#"--git-dir=" + 1)
    elseif str.startsWith(a, "--work-tree=") then
      c.workTreeOpt = a:sub(#"--work-tree=" + 1)
    elseif str.startsWith(a, "-C") then
      c.startDir = path.absNorm(a:sub(3), c.startDir)
    else
      util.fail("unknown option: " .. a .. "\n" .. usageText())
    end
    i = i + 1
  end
  return "", {}
end

local function run(argv0, argv)
  local c = cli.newCtx(sys.getcwd())
  local self = path.lastPart(argv0)
  if str.startsWith(self, "git-") then return runVerb(c, self:sub(5), argv) end
  local verb, rest = parseDriver(c, argv)
  if verb == "" then util.echo(usageText()); return 1 end
  return runVerb(c, verb, rest)
end

-- Lua block-buffers stdout when it is not a terminal; Nim's `echo` flushed
-- every line and its `stdout.write` did not.  So that `cmd >out 2>&1`
-- interleaves the two streams as the Nim build does, any write to either
-- stream first flushes stdout *if its buffer ends in echoed text*
-- (`util.echoed`).  Text written with `io.stdout:write` alone stays buffered
-- past a later stderr line, as in Nim -- `sequencer.dieResolveConflict`'s
-- `U<TAB>path` lines follow the fatal message, as git's do.  This patches the
-- one `write` method all Lua file handles share, which reaches every
-- `io.stderr:write` in the tree without touching each of them -- and keeps
-- stdout's big-buffer throughput for `log` and `cat-file --batch`.
do
  local methods = getmetatable(io.stderr).__index
  local write, stderr, stdout = methods.write, io.stderr, io.stdout
  methods.write = function(f, ...)
    if util.echoed and (f == stderr or f == stdout) then
      util.echoed = false
      stdout:flush()
    end
    return write(f, ...)
  end
end

---The process entry: run, map a GittleError to `gittle: <msg>` and 128.
---@param argv0 string
---@param argv string[]
function M.main(argv0, argv)
  local args = {}
  for i = 1, #argv do args[i] = argv[i] end
  local ok, res = xpcall(run, function(e)
    if util.isGittleError(e) then return e end
    return debug.traceback(tostring(e), 2)
  end, argv0, args)
  if ok then util.exitWith(type(res) == "number" and res or 0) end
  if util.isGittleError(res) then
    io.stderr:write("gittle: ", tostring(res), "\n")
    util.exitWith(128)
  end
  io.stdout:flush()
  io.stderr:write("gittle: internal error: ", tostring(res), "\n")
  util.exitWith(128)
end

return M
