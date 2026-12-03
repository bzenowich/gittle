-- The revision grammar: turning `HEAD~3`, `v1.0^{}`, `A..B` and `:0:file`
-- into object IDs.  Three layers, as git's `object-name.c` has them:
--
-- 1. **A name**: a full or abbreviated ID, a ref through the DWIM rules, `@`,
--    `<ref>@{<n>}` (the reflog) and `@{upstream}`.
-- 2. **A `<rev>`**: a name with suffix operators applied right to left --
--    `^<n>`, `~<n>`, `^{<type>}`, `^{}`, `<tree-ish>:<path>`, `:<n>:<path>`
--    (`object-name.c:get_oid_1` scans from the right, recursively).
-- 3. **A revision argument**: `^A`, `A..B`, `A...B`, `A^@`, `A^!`, `A^-<n>`,
--    and the walk options `log` and `rev-list` share.
--
-- Refused by name, not implemented: `:/<text>`, `^{/<text>}`, `@{<date>}`,
-- `@{-<n>}`, `@{push}` (src/revision.nim explains each).
--
-- Lua-specific:
--
-- * Nim's `tuple[ok: bool, oid: Oid]` "try" results return **the oid or
--   nil** (DESIGN.md §2.7): `tryResolveRev(repo, spec) -> Oid?`.
-- * `RevRefused` (a GittleError subtype in Nim) is a GittleError table with
--   `refused = true`; `isRefused(e)` tests a caught error.  `util.catch`
--   still catches it as an ordinary GittleError, as Nim's
--   `except GittleError` did.  `looksLikeRev` rethrows it.
-- * `RevPseudo` is a string: "all", "branches", "tags", "remotes".

local oidm, util, str, sys = require "oid", require "util", require "str", require "sys"
local pathm, objects, cli = require "path", require "objects", require "cli"
local revwalk, globMatch = require "revwalk", require("glob").globMatch
local sub, byte, find = string.sub, string.byte, string.find
local fail, failIf = util.fail, util.failIf

local function repository() return require "repository" end
local function refs() return require "refs" end

local M = {}

-- ---------------------------------------------------------------------------
-- Refusing a syntax, as opposed to failing to resolve one
-- ---------------------------------------------------------------------------

---Raise a refusal: a GittleError marked `refused`, so `looksLikeRev` can
---let it through rather than read the argument as a path.
---@param msg string
local function refuse(msg)
  local _, e = pcall(fail, msg)
  ---@cast e table
  e.refused = true
  error(e, 0)
end

---Is this caught error a refused revision spelling?
---@param e any
---@return boolean
function M.isRefused(e) return util.isGittleError(e) and e.refused == true end

-- ---------------------------------------------------------------------------
-- The reflog, read back
-- ---------------------------------------------------------------------------

---@class ReflogEntry
---@field oldOid Oid
---@field newOid Oid
---@field who string       the identity, verbatim, with its timestamp
---@field message string

---Every entry for a ref, oldest first; `{}` when it has no log.  Malformed
---lines are skipped.  Line format: `<old> SP <new> SP <who> TAB <message>`.
---@param s RefStore
---@param name string
---@return ReflogEntry[]
function M.readReflog(s, name)
  local out = {}
  for _, line in ipairs(str.splitLines(util.readIfExists(refs().reflogPath(s, name)))) do
    if #line >= 82 then
      local old = oidm.tryParse(sub(line, 1, 40))
      local new = oidm.tryParse(sub(line, 42, 81))
      if old and new then
        local rest = sub(line, 83)
        local e = { oldOid = old, newOid = new, who = rest, message = "" }
        local tab = find(rest, "\t", 1, true)
        if tab then
          e.who = sub(rest, 1, tab - 1)
          e.message = sub(rest, tab + 1)
        end
        out[#out + 1] = e
      end
    end
  end
  return out
end

---What `status` and `branch` call a detached HEAD: the name it was
---detached at, from HEAD's reflog, if that still names the same commit
---(`wt-status.c:wt_status_get_detached_from`).
---@param repo Repository
---@return string
function M.headDescription(repo)
  local R, F = repository(), refs()
  local marker = "checkout: moving from "
  local store = R.refs(repo)
  local _, _, headOid = F.resolveRef(store, F.headRef)
  local name = R.uniqueAbbrev(repo, headOid)
  local detachedAt = headOid

  local log = M.readReflog(store, F.headRef)
  for i = #log, 1, -1 do
    local m = log[i].message
    if str.startsWith(m, marker) then
      local sep = find(m, " to ", #marker + 1, true)
      if not sep then break end
      local target = sub(m, sep + 4)
      detachedAt = log[i].newOid
      local found, full, doid = F.dwimRef(store, target)
      local sameCommit = found and doid == detachedAt
      if found and not sameCommit then
        local ok, peeled = util.catch(R.peelTo, repo, doid, "commit")
        if ok then sameCommit = peeled == detachedAt end
      end
      if sameCommit then
        name = full
        for _, p in ipairs({ "refs/tags/", "refs/remotes/" }) do
          if str.startsWith(name, p) then name = sub(name, #p + 1) end
        end
      else
        name = R.uniqueAbbrev(repo, detachedAt)
      end
      break
    end
  end
  return (headOid == detachedAt and "HEAD detached at " or "HEAD detached from ") .. name
end

-- ---------------------------------------------------------------------------
-- Layer 1: a name
-- ---------------------------------------------------------------------------

---A name with no suffix operators, plus the `@{…}` forms.
---@return Oid?
local function resolveName(repo, name)
  local R, F = repository(), refs()
  local store = R.refs(repo)
  if name == "@" then
    local found, _, o = F.resolveRef(store, F.headRef)
    return found and o or nil
  end

  local at = str.rfind(name, "@{")
  if at and str.endsWith(name, "}") then
    local head = sub(name, 1, at - 1)
    local arg = sub(name, at + 2, -2)

    if head == "" and byte(arg, 1) == 45 then   -- '-'
      refuse("'@{" .. arg .. "}' is out of scope for gittle: name the branch, " ..
             "or find it in `gittle reflog`")
    end

    local refName
    if head == "" then refName = R.headRefName(repo)
    else
      local found, full = F.dwimRef(store, head)
      failIf(not found, "unknown revision: " .. head)
      refName = full
    end

    if arg == "u" or arg == "upstream" then
      local up = R.upstreamRef(repo, refName)
      failIf(up == "", "no upstream configured for branch '" ..
             F.shortenRef(store, refName) .. "'")
      local found, _, o = F.resolveRef(store, up)
      failIf(not found, "upstream branch '" .. up .. "' does not exist")
      return o
    end
    if arg == "push" then
      refuse("@{push} is out of scope for gittle v1 (docs/09): no push refspecs")
    end
    if not str.allDigits(arg) then
      refuse("'@{" .. arg .. "}' is not a reflog entry number, and gittle has " ..
             "no @{<date>}: give a number, or a date to --since/--until")
    end
    local n = tonumber(arg)
    local log = M.readReflog(store, refName)
    local shown = head ~= "" and head or F.shortenRef(store, refName)
    failIf(#log == 0, "log for '" .. shown .. "' is empty")
    failIf(n >= #log, "log for '" .. shown .. "' only has " .. #log .. " entries")
    -- Oldest first in the file, newest first in the syntax.
    return log[#log - n].newOid
  end

  local full = oidm.tryParse(name)
  if full then return full end
  local found, _, o = F.dwimRef(store, name)
  if found then return o end

  local pre = oidm.tryParsePrefix(name)
  if not pre or #pre < R.minAbbrev then return nil end
  local hits = R.objectsMatching(repo, pre)
  if #hits == 0 then return nil end
  if #hits > 1 then
    table.sort(hits)
    local msg = { "short object ID " .. name .. " is ambiguous; candidates are:" }
    for _, h in ipairs(hits) do msg[#msg + 1] = "  " .. oidm.hex(h) end
    fail(table.concat(msg, "\n"))
  end
  return hits[1]
end

-- ---------------------------------------------------------------------------
-- Layer 2: a <rev>
-- ---------------------------------------------------------------------------

local tryResolveRev

---`<rev>^<n>`; `^0` is "this, as a commit".  A missing parent is not fatal.
local function nthParent(repo, spec, n)
  local base = tryResolveRev(repo, spec)
  if not base then return nil end
  local commit = repository().peelTo(repo, base, "commit")
  if n == 0 then return commit end
  return revwalk.readCommit(repo, commit).parents[n]
end

---`<rev>~<n>`: n steps back along first parents.
local function nthAncestor(repo, spec, n)
  local cur = tryResolveRev(repo, spec)
  if not cur then return nil end
  local o = repository().peelTo(repo, cur, "commit")
  for _ = 1, n do
    o = revwalk.readCommit(repo, o).parents[1]
    if not o then return nil end
  end
  return o
end

-- `^{<type>}`, as a table.
local onionTypes = { commit = "commit", tree = "tree", blob = "blob", tag = "tag" }

---`<rev>^{}`, `<rev>^{<type>}`, `<rev>^{object}` (`object-name.c:peel_onion`).
local function peelOnion(repo, spec)
  if #spec < 4 or sub(spec, -1) ~= "}" then return nil end
  local open = str.rfind(spec, "^{")
  if not open or open <= 1 then return nil end
  local inner = sub(spec, open + 2, -2)
  local base = tryResolveRev(repo, sub(spec, 1, open - 1))
  if not base then return nil end
  if byte(inner, 1) == 47 then   -- '/'
    refuse("^{/<text>} is out of scope for gittle v1 (docs/09): no commit search")
  end
  local R = repository()
  if inner == "" then return R.peelTags(repo, base) end
  if inner == "object" then return base end
  local want = onionTypes[inner]
  if want then return (R.peelTo(repo, base, want)) end
  return nil
end

---`<tree-ish>:<path>`: walk the components down; a missing path is "does
---not resolve", not fatal.
local function lookupInTree(repo, root, p)
  local R = repository()
  local cur = R.peelTo(repo, root, "tree")
  if p == "" then return cur end
  local parts = str.split(p, "/")
  for k, part in ipairs(parts) do
    local hit = false
    local _, data = R.readObject(repo, cur)
    for _, mode, name, o in objects.treeEntries(data) do
      if name == part then
        if k < #parts and objects.modeType(mode) ~= "tree" then return nil end
        cur = o
        hit = true
        break
      end
    end
    if not hit then return nil end
  end
  return cur
end

---`:<n>:<path>` and `:<path>`: the index, not the working tree.
local function fromIndex(repo, stage, p)
  local index = require "index"
  local idx = index.readIndex(repository().indexPath(repo))
  local k = index.find(idx, p, stage)
  if not k or k < 1 then return nil end
  return idx.entries[k].oid
end

---The 1-based position of the `:` separating a tree-ish from a path, or
---nil.  A `:` inside `^{…}` is not one.
local function splitColon(spec)
  local depth = 0
  for i = 1, #spec do
    local c = byte(spec, i)
    if c == 123 then depth = depth + 1
    elseif c == 125 and depth > 0 then depth = depth - 1
    elseif c == 58 and depth == 0 then return i end
  end
  return nil
end

---`./` and `../` are relative to where the command was run; anything else
---to the root of the working tree.
local function relPath(repo, p)
  if str.startsWith(p, "./") or str.startsWith(p, "../") then
    return pathm.normalize(repo.prefix .. p)
  end
  return p
end

---A whole `<rev>`, or nil when it does not resolve.  (Nim returned
---`(ok, oid)`.)  Raises for a refused spelling or an ambiguous abbreviation.
---@param repo Repository
---@param spec string
---@return Oid?
function tryResolveRev(repo, spec)
  if spec == "" then return nil end
  -- A trailing `^` or `~` and its optional count (default 1) is an operator;
  -- greedy `.+` makes it the last one, so `A~2^3` is `(A~2)^3`.
  local base, op, count = spec:match("^(.+)([~^])(%d*)$")
  if base then
    return (op == "^" and nthParent or nthAncestor)(repo, base, tonumber(count) or 1)
  end
  local n = #spec
  local last = byte(spec, n)

  if last == 125 then
    local peeled = peelOnion(repo, spec)
    if peeled then return peeled end
  end

  if byte(spec, 1) == 58 then   -- ':'
    if n > 2 and byte(spec, 2) == 47 then
      refuse(":/<text> is out of scope for gittle v1 (docs/09): no commit search")
    end
    local stage, p = 0, sub(spec, 2)
    local d = byte(spec, 2)
    if n > 2 and d and d >= 48 and d <= 51 and byte(spec, 3) == 58 then
      stage = d - 48
      p = sub(spec, 4)
    end
    return fromIndex(repo, stage, relPath(repo, p))
  end

  local colon = splitColon(spec)
  if colon and colon > 1 then
    local base = tryResolveRev(repo, sub(spec, 1, colon - 1))
    if not base then return nil end
    return lookupInTree(repo, base, relPath(repo, sub(spec, colon + 1)))
  end

  return resolveName(repo, spec)
end
M.tryResolveRev = tryResolveRev

---A `<rev>`, or a fatal error naming it.
---@param repo Repository
---@param spec string
---@return Oid
function M.resolveRevish(repo, spec)
  local o = tryResolveRev(repo, spec)
  if not o then fail("not a valid object name: " .. spec) end
  return o --[[@as Oid]]
end

---A `<commit-ish>`: a `<rev>` peeled to a commit.
---@param repo Repository
---@param spec string
---@return Oid
function M.resolveCommittish(repo, spec)
  return (repository().peelTo(repo, M.resolveRevish(repo, spec), "commit"))
end

---A `<tree-ish>`: a `<rev>` peeled to a tree.
---@param repo Repository
---@param spec string
---@return Oid
function M.resolveTree(repo, spec)
  return (repository().peelTo(repo, M.resolveRevish(repo, spec), "tree"))
end

---Does this argument name something?  Never fatal for "does not resolve";
---a refusal is re-raised.
---@param repo Repository
---@param spec string
---@return boolean
function M.looksLikeRev(repo, spec)
  local ok, r = pcall(tryResolveRev, repo, spec)
  if ok then return r ~= nil end
  if util.isGittleError(r) and not M.isRefused(r) then return false end
  error(r, 0)
end

---As `looksLikeRev`, but it must peel to a commit (`A^!` on a tree is not
---the shorthand: `builtin/rev-parse.c:try_parent_shorthands`).
local function looksLikeCommittish(repo, spec)
  local ok, r = pcall(function()
    local o = tryResolveRev(repo, spec)
    return o ~= nil and repository().peelTo(repo, o, "commit") ~= oidm.null
  end)
  if ok then return r end
  if util.isGittleError(r) and not M.isRefused(r) then return false end
  error(r, 0)
end

-- ---------------------------------------------------------------------------
-- Layer 3: a revision argument
-- ---------------------------------------------------------------------------

---@class RevPoint
---@field oid Oid
---@field uninteresting boolean  `^A`
---@field left boolean           the left side of `A...B`
---@field name string            the spelling that produced it ("" if none)

---@alias RevPseudo "all"|"branches"|"tags"|"remotes"

---@param o Oid
---@param uninteresting boolean
---@param left boolean?
---@param name string?
---@return RevPoint
local function point(o, uninteresting, left, name)
  return { oid = o, uninteresting = uninteresting, left = left or false,
           name = name or "" }
end

---The namespace each pseudo-ref option stands for.
M.pseudoPrefix = { all = "refs/", branches = "refs/heads/", tags = "refs/tags/",
                   remotes = "refs/remotes/" }

---`--all`, `--branches[=<glob>]`, `--tags`, `--remotes`: append to `dest`
---every ref under the namespace that peels to a commit
---(`revision.c:handle_one_ref`); `--all` adds HEAD too.  A pattern is a
---glob over the full name with no pathname flag, so `*` crosses `/`; one
---with no glob character names a directory: `--branches=topic` is
---`refs/heads/topic/*` (`refs.c:refs_for_each_glob_ref_in`).
---@param repo Repository
---@param which RevPseudo
---@param pattern string
---@param notMode boolean
---@param dest RevPoint[]
function M.addPseudo(repo, which, pattern, notMode, dest)
  local R, F = repository(), refs()
  local store = R.refs(repo)
  local prefix = M.pseudoPrefix[which]
  local want = ""
  if pattern ~= "" then
    want = prefix .. pattern
    if not pattern:find("[*?[\\]") then   -- has_glob_specials
      if not str.endsWith(want, "/") then want = want .. "/" end
      want = want .. "*"
    end
  end
  for _, r in ipairs(F.allRefs(store, prefix)) do
    if want == "" or globMatch(want, r.name) then
      local found, _, o = F.resolveRef(store, r.name)
      if found and util.catch(R.peelTo, repo, o, "commit") then
        dest[#dest + 1] = point(o, notMode, false, r.name)
      end
    end
  end
  if which == "all" then
    local found, _, o = F.resolveRef(store, F.headRef)
    if found then dest[#dest + 1] = point(o, notMode) end
  end
end

---Neither a revision nor an existing path: refuse it, as git does.  The
---message is git's bytes on purpose (`p6ro rev-parse` compares it).
---@param repo Repository
---@param arg string
function M.failAmbiguous(repo, arg)
  local p = repository().workTreePath(repo, repo.prefix .. arg)
  if sys.fileExists(p) or sys.dirExists(p) then return end
  fail("ambiguous argument '" .. arg .. "': unknown revision or path not in " ..
       "the working tree.\nUse '--' to separate paths from revisions, like " ..
       "this:\n'gittle <command> [<revision>...] -- [<file>...]'")
end

---One non-option argument (`revision.c:handle_revision_arg`), appended to
---`dest`; false if it names nothing (the caller then treats it as a path).
---`notMode` is `--not`; a `^` prefix flips it again for this argument.
---@param repo Repository
---@param arg string
---@param notMode boolean
---@param dest RevPoint[]
---@return boolean
function M.addRevArg(repo, arg, notMode, dest)
  -- A..B and A...B.  Either side may be empty, meaning HEAD.
  local dots = find(arg, "..", 1, true)
  if dots and arg ~= ".." then
    local symmetric = byte(arg, dots + 2) == 46
    local lhs = dots == 1 and "HEAD" or sub(arg, 1, dots - 1)
    local rhsAt = dots + (symmetric and 3 or 2)
    local rhs = rhsAt > #arg and "HEAD" or sub(arg, rhsAt)
    if M.looksLikeRev(repo, lhs) and M.looksLikeRev(repo, rhs) then
      -- Unpeeled, so `v1..main` prints the tag's own ID on the `^` side.
      local a = M.resolveRevish(repo, lhs)
      local b = M.resolveRevish(repo, rhs)
      -- Right side first, then left (`builtin/rev-parse.c:try_difference`).
      dest[#dest + 1] = point(b, notMode, false, rhs)
      if symmetric then
        dest[#dest + 1] = point(a, notMode, true, lhs)
        local R = repository()
        for _, m in ipairs(revwalk.mergeBases(repo, (R.peelTo(repo, a, "commit")),
                                              { (R.peelTo(repo, b, "commit")) })) do
          dest[#dest + 1] = point(m, not notMode)
        end
      else
        dest[#dest + 1] = point(a, not notMode, false, lhs)
      end
      return true
    end
  end

  -- `A^@` (A's parents), `A^!` (A without them), `A^-<n>` (A without its
  -- n-th parent): one shape, three rows.  Positions here are 1-based.
  local mark = find(arg, "^!", 1, true)
  local includeRev = mark ~= nil
  local includeParents = false
  local only = 0               -- 0 = every parent, n = only the n-th
  if not mark then
    mark = find(arg, "^@", 1, true)
    includeParents = mark ~= nil
  end
  if mark and mark ~= #arg - 1 then mark = nil end   -- `A^!x` is not it
  if not mark then
    mark = find(arg, "^-", 1, true)
    if mark then
      local tail = sub(arg, mark + 2)
      if tail ~= "" and not str.allDigits(tail) then mark = nil
      else
        only = tail == "" and 1 or tonumber(tail)
        includeRev = true
        if only == 0 then mark = nil end
      end
    end
  end
  if mark and mark > 1 and looksLikeCommittish(repo, sub(arg, 1, mark - 1)) then
    local base = sub(arg, 1, mark - 1)
    local o = M.resolveCommittish(repo, base)
    local parents = revwalk.readCommit(repo, o).parents
    if only <= #parents then
      if includeRev then dest[#dest + 1] = point(o, notMode, false, base) end
      for k, p in ipairs(parents) do
        if only == 0 or k == only then
          dest[#dest + 1] = point(p, includeParents == notMode, false, base .. "^" .. k)
        end
      end
      return true
    end
  end

  local uninteresting = notMode
  if #arg > 1 and byte(arg, 1) == 94 then
    uninteresting = not notMode
    arg = sub(arg, 2)
  end
  -- Not peeled: `rev-parse v1` prints the tag object.
  local r = tryResolveRev(repo, arg)
  if not r then return false end
  dest[#dest + 1] = point(r, uninteresting, false, arg)
  return true
end

-- ---------------------------------------------------------------------------
-- The shared option surface (docs/04)
-- ---------------------------------------------------------------------------

---@class RevInput
---@field notMode boolean       `--not` is in effect
---@field pathsStarted boolean  the first non-revision has been seen
---@field points RevPoint[]
---@field specs string[]
---@field seenDashDash boolean
---@field maxCount integer      -1 = no limit
---@field skip integer
---@field reverse boolean
---@field leftRight boolean
---@field count boolean
---@field objects boolean
---@field inputGiven boolean   a revision or ref option was seen (`rev_input_given`)

---A fresh RevInput.
---@return RevInput
function M.initRevInput()
  return { notMode = false, pathsStarted = false, points = {}, specs = {},
           seenDashDash = false, maxCount = -1, skip = 0, reverse = false,
           leftRight = false, count = false, objects = false,
           inputGiven = false }
end

---`--since` / `--until`: seconds since the epoch, from a raw count or
---`ident.parseDate`'s spellings.  Not approxidate, refused by name.
---@param s string
---@return integer
function M.parseTimestamp(s)
  if str.allDigits(s) then return tonumber(s) --[[@as integer]] end
  local ok, when0 = util.catch(require("ident").parseDate, s)
  if ok then return when0 end
  fail("invalid date '" .. s .. "': gittle takes an ISO-8601 date or a raw " ..
       "seconds count, not a relative date such as '2 weeks ago'")
  return 0
end

-- The four spellings that stand for a namespace.
local pseudoOpt = { all = "--all", branches = "--branches", tags = "--tags",
                    remotes = "--remotes" }

---docs/04: the options `log` and `rev-list` share.  The command replays
---`o:occurrences()` in order and hands each to `applyWalkOpt`.
M.walkOptions = {
  cli.opt { "--first-parent", help = "follow only the first parent of a merge" },
  cli.opt { "--not", help = "negate every revision after it" },
  cli.opt { "--merges", help = "merge commits only" },
  cli.opt { "--no-merges", help = "no merge commits" },
  cli.opt { "--topo-order", help = "children before parents, branches kept together" },
  cli.opt { "--date-order", help = "children before parents, by date" },
  cli.opt { "--reverse", help = "oldest first" },
  cli.opt { "--left-right", help = "mark which side of a symmetric difference each commit is on" },
  cli.opt { "--count", help = "print how many commits, not which" },
  cli.opt { "--objects", help = "list the trees and blobs reached, too" },
  cli.opt { "--stdin", help = "read revisions from standard input as well" },
  cli.opt { "--all", help = "every ref" },
  cli.opt { "--branches", "optValue", arg = "[=<glob>]", help = "every branch" },
  cli.opt { "--tags", "optValue", arg = "[=<glob>]", help = "every tag" },
  cli.opt { "--remotes", "optValue", arg = "[=<glob>]", help = "every remote-tracking branch" },
  cli.opt { "-n|--max-count", "value", key = "n", arg = "<n>", help = "stop after <n> commits; -<n> says the same" },
  cli.opt { "--skip", "value", arg = "<n>", help = "leave out the first <n>" },
  cli.opt { "--since|--after", "value", key = "since", arg = "<date>", help = "commits after the date" },
  cli.opt { "--until|--before", "value", key = "until", arg = "<date>", help = "commits before the date" },
  cli.opt { "--no-walk", "optValue", arg = "[=unsorted]", help = "the named commits only, no ancestry" },
  cli.opt { "--do-walk" },
  cli.opt { "--parents", help = "print each commit's parents too" },
}

---One occurrence from a parse against `walkOptions`, by key; false when the
---command should take it (`--parents` is both).
---@param w RevWalk
---@param ri RevInput
---@param k string
---@param v string
---@return boolean
function M.applyWalkOpt(w, ri, k, v)
  local repo = w.repo
  if k == "first-parent" then w.firstParent = true
  elseif k == "not" then ri.notMode = true
  elseif k == "merges" then w.minParents = 2
  elseif k == "no-merges" then w.maxParents = 1
  elseif k == "topo-order" then w.order = "topo"
  elseif k == "date-order" then w.order = "date"
  elseif k == "reverse" then ri.reverse = true
  elseif k == "left-right" then ri.leftRight = true
  elseif k == "count" then ri.count = true
  elseif k == "objects" then ri.objects = true
  elseif k == "stdin" then
    -- One revision, or one long option, per line.
    for _, line in ipairs(str.splitLines(io.stdin:read("*a") or "")) do
      if line ~= "" then
        local handled = false
        if str.startsWith(line, "--") then
          local eq = find(line, "=", 1, true)
          local key = eq and eq > 1 and sub(line, 3, eq - 1) or sub(line, 3)
          handled = M.applyWalkOpt(w, ri, key, eq and eq > 1 and sub(line, eq + 1) or "")
        end
        if not handled and M.addRevArg(repo, line, ri.notMode, ri.points) then
          ri.inputGiven = true
        end
      end
    end
  elseif pseudoOpt[k] then
    ri.inputGiven = true   -- `revision.c:init_all_refs_cb`
    M.addPseudo(repo, k --[[@as RevPseudo]], v, ri.notMode, ri.points)
  elseif k == "n" then ri.maxCount = cli.intArg(v)
  elseif k == "skip" then ri.skip = cli.intArg(v)
  elseif k == "since" then w.maxAge = M.parseTimestamp(v)
  elseif k == "until" then w.minAge = M.parseTimestamp(v)
  elseif k == "no-walk" then
    w.noWalk = true
    w.noWalkSorted = v ~= "unsorted"
  elseif k == "do-walk" then w.noWalk = false
  elseif k == "parents" then
    -- Both sides want it: the walk rewrites parents, the command prints them.
    w.rewriteParents = true
    return false
  else return false end
  return true
end

---One non-option argument: a revision until proven otherwise; the first
---that names nothing is a path, and so is everything after it
---(`revision.c:setup_revisions`).
---@param w RevWalk
---@param ri RevInput
---@param arg string
function M.addRevisionArg(w, ri, arg)
  if ri.seenDashDash or ri.pathsStarted then
    ri.specs[#ri.specs + 1] = arg
    return
  end
  if M.addRevArg(w.repo, arg, ri.notMode, ri.points) then
    ri.inputGiven = true
    return
  end
  failIf(byte(arg, 1) == 94, "bad revision '" .. arg .. "'")
  ri.pathsStarted = true
  M.failAmbiguous(w.repo, arg)
  ri.specs[#ri.specs + 1] = arg
end

---Seed the walk from what the pass collected.  `defaultHead` (default
---true) starts at HEAD when no revision or ref option was given at all
---(`revs->rev_input_given`; `log ^v1.0` prints nothing), as `log` does and
---`rev-list` does not.
---@param w RevWalk
---@param ri RevInput
---@param defaultHead? boolean
function M.finishRevInput(w, ri, defaultHead)
  if defaultHead == nil then defaultHead = true end
  local R, F = repository(), refs()
  if defaultHead and not ri.inputGiven then
    local found, _, o = F.resolveRef(R.refs(w.repo), F.headRef)
    failIf(not found, "your current branch '" .. R.headRefName(w.repo) ..
           "' does not have any commits yet")
    table.insert(ri.points, 1, point(o, false, false, F.headRef))
  end
  for _, p in ipairs(ri.points) do
    -- Tags are peeled here; only `--objects` wants the tag object itself.
    revwalk.start(w, (R.peelTo(w.repo, p.oid, "commit")), p.uninteresting, p.left)
  end
  local pathspec = require "pathspec"
  w.paths = pathspec.parsePathspec(ri.specs, w.repo.prefix)
  w.limiting = not pathspec.isEmpty(w.paths)
end

return M
