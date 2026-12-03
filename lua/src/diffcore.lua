-- What gets diffed against what, and how the result is printed.
--
-- `diff.lua` compares two blobs.  This is everything around it: the option
-- set eight commands share (docs/03), the four sources of *file pairs*, and
-- the output formats.
--
-- | invocation | old side | new side |
-- |---|---|---|
-- | `diff` | the index | the working tree |
-- | `diff --cached [<commit>]` | a tree | the index |
-- | `diff <commit>` | a tree | the working tree |
-- | `diff <a> <b>` | a tree | a tree |
-- | `diff --no-index <p1> <p2>` | a file | a file |
--
-- Each side is a sorted list of `(path, mode, oid)` and the pairing is one
-- merge join (R7).  The working tree has no IDs of its own: an entry whose
-- `stat` still matches borrows the index's, any other is hashed when
-- needed.  `--raw` records the null ID for such a side, as git does: it
-- reports what the *index* knows.
--
-- Not here: rename/copy detection (plan.md §4; the oracle passes
-- `--no-renames`), combined diffs for merges (docs/03), and the display
-- options cut in docs/minimize-2.md §B4, which refuse by name.
--
-- Lua shapes: `DiffOpts.formats` is a set table (`{patch = true}`), a
-- `DiffPair` is a table with the Nim fields (modes are numbers, IDs 20-byte
-- strings), and the "no repository" of `--no-index` is `repo == nil`.

local cli, color, diff, index = require "cli", require "color", require "diff", require "index"
local objects, oid, path = require "objects", require "oid", require "path"
local pathspec, repository, str = require "pathspec", require "repository", require "str"
local sys, trees, util = require "sys", require "trees", require "util"

local concat, rep, format = table.concat, string.rep, string.format
local quotePath, quoteBody, needsQuote = util.quotePath, util.quoteBody, util.needsQuote

local M = {}

---@alias DiffFormat "patch"|"raw"|"stat"|"numstat"|"nameOnly"|"nameStatus"|"none"

---@class DiffOpts
---@field formats table<DiffFormat, boolean>  several may be asked for at once
---@field ctxLen integer
---@field ws WsMode
---@field abbrev integer
---@field nulTerminate boolean   `-z`
---@field filter string          `--diff-filter=`, upper-cased
---@field pickaxe string         `-S`
---@field color boolean
---@field exitCode boolean
---@field quiet boolean
---@field statWidth integer      `--stat=<width>`; 0 is the 80-column default

---One path, before and after; a mode of 0 is "absent on that side".
---@class DiffPair
---@field path string
---@field oldPath string        only `--no-index` names the two sides apart ("" otherwise)
---@field oldMode integer
---@field newMode integer
---@field oldOid string
---@field newOid string
---@field oldValid boolean      is the recorded ID the real content hash?
---@field newValid boolean
---@field oldFromWork boolean   read that side from a file, not an object
---@field newFromWork boolean
---@field unmerged boolean      the index holds stages here, not one entry

---A DiffPair with every field given a value; `t` overrides any of them.
---@param t? table
---@return DiffPair
function M.newDiffPair(t)
  local p = { path = "", oldPath = "", oldMode = 0, newMode = 0, oldOid = oid.null,
              newOid = oid.null, oldValid = false, newValid = false,
              oldFromWork = false, newFromWork = false, unmerged = false }
  if t then for k, v in pairs(t) do p[k] = v end end
  return p
end
local newPair = M.newDiffPair

local function copyPair(p)
  local q = {}
  for k, v in pairs(p) do q[k] = v end
  return q
end

---The path on the old side.
local function oldName(p) return p.oldPath ~= "" and p.oldPath or p.path end

---The options with nothing given: three lines of context, exact whitespace,
---automatic abbreviation, no colour (`commit`'s diffstat is never coloured;
---`diff`, `log`, `show` set `color` themselves).
---@return DiffOpts
function M.defaultDiffOpts()
  return { formats = {}, ctxLen = 3, ws = "exact", abbrev = 0, nulTerminate = false,
           filter = "", pickaxe = "", color = false, exitCode = false, quiet = false,
           statWidth = 0 }
end

---The letter `--raw` and `--name-status` print: `U`, `A`, `D`, `T` (the
---`S_IFMT` bits differ -- a file became a symlink), else `M`.
---@param p DiffPair
---@return string
function M.status(p)
  if p.unmerged then return "U" end
  if p.oldMode == 0 then return "A" end
  if p.newMode == 0 then return "D" end
  if p.oldMode - p.oldMode % 4096 ~= p.newMode - p.newMode % 4096 then return "T" end
  return "M"
end
local status = M.status

-- Option parsing, shared by diff, log and show ----------------------------------

---docs/03: the `diff-options` family `diff`, `log` and `show` share.  A
---command appends this to its own table and hands the parse to `applyDiffOpts`.
M.diffOptions = {
  cli.opt { "-p|-u|--patch", help = "the patch (the default)" },
  cli.opt { "-s|--no-patch", help = "no patch; cancels every format given before it" },
  cli.opt { "--raw", help = "the raw format" },
  cli.opt { "--stat", "optValue", arg = "[=<width>]", help = "the diffstat" },
  cli.opt { "--numstat", help = "added and deleted line counts per file" },
  cli.opt { "--name-only", help = "changed paths" },
  cli.opt { "--name-status", help = "changed paths with their status letter" },
  cli.opt { "-z", help = "NUL after each path" },
  cli.opt { "--exit-code", help = "exit 1 when there were differences" },
  cli.opt { "--quiet", help = "no output; implies --exit-code" },
  cli.opt { "-w|--ignore-all-space", help = "ignore whitespace entirely" },
  cli.opt { "--ignore-cr-at-eol", help = "ignore a carriage return at the end of a line" },
  cli.opt { "-U|--unified", "value", arg = "<n>", help = "lines of context" },
  cli.opt { "--diff-filter", "value", arg = "<letters>", help = "only these kinds of change: A D M T" },
  cli.opt { "-S", "value", arg = "<string>", help = "changes that add or remove the string" },
  cli.opt { "--abbrev", "value", arg = "<n>", help = "abbreviate object IDs to <n> digits" },
  cli.opt { "--color", "optValue", arg = "[=<when>]", help = "colour: always, never or auto" },
  cli.opt { "--no-color" },
  -- Implemented and then cut (docs/minimize-2.md §B4): refused, because
  -- `-b` and `-R` accepted and ignored would print a different diff silently.
  cli.opt { "--shortstat|--full-index|--no-prefix|-a|--text|-R|" ..
            "-b|--ignore-space-change|--ignore-space-at-eol",
            "refused", help = "docs/minimize-2.md §B4" },
  -- Never implemented.  `--no-renames` is here because gittle never detects
  -- renames: accepting it would imply the other setting exists.
  cli.opt { "-M|--find-renames|-C|--find-copies|--find-copies-harder|-B|--break-rewrites|-D|--irreversible-delete|--diff-algorithm|--minimal|--patience|--histogram|--anchored|--indent-heuristic|--no-indent-heuristic|-c|--cc|--dd|--diff-merges|--remerge-diff|--combined-all-paths|--word-diff|--color-words|--word-diff-regex|--color-moved|--dirstat|-X|--cumulative|--compact-summary|--summary|--binary|--check|--ws-error-highlight|--ignore-blank-lines|-I|--ignore-matching-lines|--function-context|-W|--inter-hunk-context|--src-prefix|--dst-prefix|--default-prefix|--relative|--no-relative|--textconv|--no-textconv|--ext-diff|--no-ext-diff|--submodule|--ignore-submodules|-G|--pickaxe-regex|--pickaxe-all|--find-object|-O|--skip-to|--rotate-to|--output|--line-prefix|--ita-invisible-in-index|--no-renames|--rename-empty|-t|--patch-with-raw|--patch-with-stat|--no-stat",
            "refused", help = "docs/03" },
}

---The one combination git rejects rather than resolves, checked once after
---parsing as git does (`diff.c:diff_setup_done`).
---@param o DiffOpts
function M.checkDiffOpts(o)
  util.failIf(o.formats.none and (o.formats.nameOnly or o.formats.nameStatus),
              "options '--name-only', '--name-status' and '-s' cannot be used together")
end

---Replay the diff options in command-line order.  `-s` is an *assignment*
---(`output_format = DIFF_FORMAT_NO_OUTPUT`) that wipes what came before, and
---`-p` after it turns the patch back on: `--stat -s` prints nothing,
---`-s --stat` a stat.
---@param p Opts
---@param o DiffOpts  updated in place
function M.applyDiffOpts(p, o)
  for k, v in p:occurrences() do
    if k == "patch" then o.formats.none = nil; o.formats.patch = true
    elseif k == "no-patch" then o.formats = { none = true }
    elseif k == "raw" then o.formats.raw = true
    elseif k == "stat" then
      o.formats.stat = true
      -- `--stat=<width>[,<name-width>[,<count>]]`: only the width is in scope.
      if v ~= "" then
        local parts = str.split(v, ",")
        util.failIf(#parts > 1, "--stat=<width>,<name-width> is out of scope for gittle v1")
        o.statWidth = cli.intArg(parts[1], "invalid --stat value: " .. v)
      end
    elseif k == "numstat" then o.formats.numstat = true
    elseif k == "name-only" then o.formats.nameOnly = true
    elseif k == "name-status" then o.formats.nameStatus = true
    elseif k == "z" then o.nulTerminate = true
    elseif k == "exit-code" then o.exitCode = true
    elseif k == "quiet" then
      o.quiet, o.exitCode = true, true
      o.formats = { none = true }
    elseif k == "ignore-all-space" then o.ws = "ignoreAll"
    elseif k == "ignore-cr-at-eol" then o.ws = "ignoreCr"
    elseif k == "unified" then
      -- `-U<n>` implies the patch (`diff.c`).
      o.ctxLen = cli.intArg(v, "--unified expects a numerical value")
      o.formats.patch = true
    elseif k == "diff-filter" then
      o.filter = v:upper()
      for i = 1, #o.filter do
        local c = o.filter:sub(i, i)
        util.failIf(not ("ADMT*"):find(c, 1, true),
                    "unsupported --diff-filter character '" .. c ..
                    "': gittle detects no renames or copies, so only A, D, M and T occur")
      end
    elseif k == "S" then o.pickaxe = v
    elseif k == "abbrev" then o.abbrev = cli.abbrevArg(v)
    elseif k == "no-color" then o.color = false
    elseif k == "color" then o.color = color.resolveColor(v)
    end
  end
end

-- The four sources of pairs -------------------------------------------------------

---@class FileEntry
---@field path string
---@field mode integer
---@field oid string
---@field valid boolean    the ID really is this content's hash
---@field fromWork boolean
---@field unmerged boolean a placeholder for a path the index holds in stages

local function newFile(p, mode, o, valid, fromWork, unmerged)
  return { path = p, mode = mode, oid = o or oid.null, valid = valid or false,
           fromWork = fromWork or false, unmerged = unmerged or false }
end

local function byPath(a, b) return a.path < b.path end

---Every blob in a tree, full paths, re-sorted by raw bytes: tree order puts
---`foo/` after `foo.txt` where the index puts it before.  A null ID is the
---empty tree, a root commit's parent side.
---@return FileEntry[]
local function listTree(repo, tree, ps)
  local result = {}
  if oid.isNull(tree) then return result end
  for e in trees.walkTree(repo, tree) do
    if e.mode ~= objects.modeTree and pathspec.matches(ps, e.name) then
      result[#result + 1] = newFile(e.name, objects.canonMode(e.mode), e.oid, true)
    end
  end
  return util.sortStable(result, byPath)
end

---The index's stage-0 entries.  `withUnmerged` adds a zero-mode placeholder
---per conflicted path, so a tree-to-index diff says `U` rather than `D`.
---@return FileEntry[]
local function listIndex(idx, ps, withUnmerged)
  local result, lastUnmerged = {}, ""
  for _, e in ipairs(idx.entries) do
    if pathspec.matches(ps, e.path) then
      if index.stage(e) ~= 0 then
        if withUnmerged and e.path ~= lastUnmerged then
          lastUnmerged = e.path
          result[#result + 1] = newFile(e.path, 0, nil, false, false, true)
        end
      else
        result[#result + 1] = newFile(e.path, objects.canonMode(e.mode), e.oid, true)
      end
    end
  end
  return util.sortStable(result, byPath)
end

---The working tree seen through the index: only tracked files.  A stat
---match keeps the index's ID (valid); anything else is hashed later, only if
---something needs the number.
---@return FileEntry[]
local function listWorkTree(repo, idx, ps)
  local result = {}
  for _, e in ipairs(idx.entries) do
    if index.stage(e) == 0 and pathspec.matches(ps, e.path) then
      if objects.modeType(e.mode) == "commit" then
        -- A gitlink: submodules are cut, so carry it through unchanged.
        result[#result + 1] = newFile(e.path, e.mode, e.oid, true)
      else
        local st = index.statPath(repository.workTreePath(repo, e.path))
        -- Absent, or a directory where a file was tracked, is deleted
        -- (`diff-lib.c:check_removed`: "the blob was removed!").
        if st and not sys.isDirMode(st.mode) then
          local f = newFile(e.path, index.modeForFile(st), nil, false, true)
          if index.statMatches(e, st) and e.size ~= 0 then f.oid, f.valid = e.oid, true end
          result[#result + 1] = f
        end
      end
    end
  end
  return result
end

---The merge join of two path-sorted lists.
---@return DiffPair[]
local function join(old, new)
  local result = {}
  local i, k, no, nn = 1, 1, #old, #new
  while i <= no or k <= nn do
    local c
    if i > no then c = 1
    elseif k > nn then c = -1
    elseif old[i].path < new[k].path then c = -1
    elseif old[i].path > new[k].path then c = 1
    else c = 0 end
    -- Built whole rather than through `newPair`: one table per path, every
    -- field written in one constructor (a template table, so its shape is
    -- fixed), and no `pairs` loop -- the JIT does not compile `next`.
    local a = c <= 0 and old[i] or nil
    local b = c >= 0 and new[k] or nil
    result[#result + 1] = {
      path = (a or b --[[@as FileEntry]]).path, oldPath = "",
      oldMode = a and a.mode or 0, oldOid = a and a.oid or oid.null,
      oldValid = a and a.valid or false, oldFromWork = false,
      newMode = b and b.mode or 0, newOid = b and b.oid or oid.null,
      newValid = b and b.valid or false, newFromWork = b and b.fromWork or false,
      unmerged = b and b.unmerged or false }
    if a then i = i + 1 end
    if b then k = k + 1 end
  end
  return result
end

---The pairs between two trees (`diff A B`).
---@return DiffPair[]
function M.pairsTreeTree(repo, a, b, ps)
  return join(listTree(repo, a, ps), listTree(repo, b, ps))
end

---The pairs between a tree and the index (`diff --cached`).
---@return DiffPair[]
function M.pairsTreeIndex(repo, tree, idx, ps)
  return join(listTree(repo, tree, ps), listIndex(idx, ps, true))
end

---The pairs between the index and the working tree (plain `diff`).
---@return DiffPair[]
function M.pairsIndexWork(repo, idx, ps)
  return join(listIndex(idx, ps, false), listWorkTree(repo, idx, ps))
end

---The pairs between a tree and the working tree (`diff <commit>`).
---@return DiffPair[]
function M.pairsTreeWork(repo, tree, idx, ps)
  return join(listTree(repo, tree, ps), listWorkTree(repo, idx, ps))
end

-- Content -------------------------------------------------------------------------

---A working-tree file, or `--no-index`'s named one ("" when absent).
local function fileText(repo, p)
  local full = (path.isAbsolute(p) or repo == nil) and p or repository.workTreePath(repo, p)
  local st = index.statPath(full)
  if not st then return "" end
  return index.readWorkingFile(full, st)
end

---The old side's content: nothing, a file, or a blob.
local function oldText(repo, p)
  if p.oldMode == 0 then return "" end
  if p.oldFromWork then return fileText(repo, oldName(p)) end
  local _, data = repository.readObject(repo, p.oldOid)
  return data
end

---The new side's content.
local function newText(repo, p)
  if p.newMode == 0 then return "" end
  if p.newFromWork then return fileText(repo, p.path) end
  local _, data = repository.readObject(repo, p.newOid)
  return data
end

---Give a working-tree side its ID, in place.  `-p` needs it for the `index`
---line; `--raw` deliberately does not.
local function fillOid(repo, p)
  if p.newMode ~= 0 and not p.newValid then
    p.newOid = objects.hash("blob", newText(repo, p))
    p.newValid = true
  end
  if p.oldMode ~= 0 and not p.oldValid then
    p.oldOid = objects.hash("blob", oldText(repo, p))
    p.oldValid = true
  end
end

---Is this pair a change at all?  Equal IDs settle it unread; a file whose
---stat moved but content did not is hashed and is *not* a change (`touch`).
---@param repo Repository?
---@param p DiffPair
---@return boolean
function M.changed(repo, p)
  if p.oldMode ~= p.newMode then return true end
  if p.oldValid and p.newValid then return p.oldOid ~= p.newOid end
  local q = copyPair(p)
  fillOid(repo, q)
  return q.oldOid ~= q.newOid
end

-- Filtering -------------------------------------------------------------------------

---Occurrences of `needle` in `hay`, overlapping ones counted (`-S`).
local function countOccurrences(hay, needle)
  if needle == "" then return 0 end
  local n, i = 0, 1
  while true do
    local at = hay:find(needle, i, true)
    if not at then return n end
    n, i = n + 1, at + 1
  end
end

---`--diff-filter`, then `-S`: the pickaxe asks whether the two sides contain
---the string a *different number of times* (`diffcore-pickaxe.c:has_changes`).
local function applyFilters(repo, pairs0, o)
  local result = {}
  for _, p in ipairs(pairs0) do
    local keep = true
    if o.filter ~= "" and o.filter ~= "*" and not o.filter:find(status(p), 1, true) then
      keep = false
    end
    if keep and o.pickaxe ~= "" and
       countOccurrences(oldText(repo, p), o.pickaxe) ==
       countOccurrences(newText(repo, p), o.pickaxe) then
      keep = false
    end
    if keep then result[#result + 1] = p end
  end
  return result
end

-- Output ----------------------------------------------------------------------------

---`a/` and the path quoted as one string when either needs it
---(`quote.c:quote_two_c_style`); a leading `/` (only `--no-index` with an
---absolute path) is dropped first, as `diff.c:builtin_diff` does.
local function quoteTwo(prefix, p)
  if p:sub(1, 1) == "/" then p = p:sub(2) end
  if needsQuote(prefix) or needsQuote(p) then
    return '"' .. quoteBody(prefix) .. quoteBody(p) .. '"'
  end
  return prefix .. p
end

---An abbreviated ID for the `index` line and `--raw`.  Outside a repository
---git truncates to seven digits and hopes (`diff.c:diff_abbrev_oid`).
local function abbrevOf(repo, o, id, valid)
  if repo == nil then
    local n = o.abbrev > 0 and o.abbrev or repository.fallbackAbbrev
    if valid and not oid.isNull(id) then return oid.hex(id):sub(1, n) end
    return rep("0", n)
  end
  local n = o.abbrev > 0 and o.abbrev or repository.autoAbbrev(repo)
  if not valid or oid.isNull(id) then
    return rep("0", math.min(math.max(n, repository.minAbbrev), oid.hexLen))
  end
  return repository.uniqueAbbrev(repo, id, n)
end

local fm = objects.formatMode

---`@@ -a,b +c,d @@`: a count of 1 is omitted, and an empty side names the
---line *before* it.
local function hunkHeader(h)
  return "@@ -" .. (h.c1 == 0 and h.s1 - 1 or h.s1) .. (h.c1 == 1 and "" or "," .. h.c1) ..
         " +" .. (h.c2 == 0 and h.s2 - 1 or h.s2) .. (h.c2 == 1 and "" or "," .. h.c2) .. " @@"
end

---One file's patch, header written in git's order (`diff.c:builtin_diff`,
---`fill_metainfo`).  `a/`/`b/` are constants: every way to move them is cut.
local function writePatch(repo, p0, o, out)
  local function add(s) out[#out + 1] = s end
  if p0.unmerged then
    -- No single "after": git prints a combined diff here, which is cut.
    add("* Unmerged path " .. quotePath(p0.path) .. "\n")
    return
  end
  local p = copyPair(p0)
  fillOid(repo, p)
  local function meta(s)
    if o.color then add(color.cBold .. s .. color.cReset .. "\n") else add(s .. "\n") end
  end

  meta("diff --git " .. quoteTwo("a/", oldName(p)) .. " " .. quoteTwo("b/", p.path))
  if p.oldMode ~= 0 and p.newMode ~= 0 and p.oldMode ~= p.newMode then
    meta("old mode " .. fm(p.oldMode))
    meta("new mode " .. fm(p.newMode))
  elseif p.oldMode == 0 then
    meta("new file mode " .. fm(p.newMode))
  elseif p.newMode == 0 then
    meta("deleted file mode " .. fm(p.oldMode))
  end

  local a, b = oldText(repo, p), newText(repo, p)
  if a == b and p.oldMode ~= p.newMode and p.oldMode ~= 0 and p.newMode ~= 0 then
    return            -- a pure mode change: no index line, no body
  end

  local idx = "index " .. abbrevOf(repo, o, p.oldOid, p.oldValid and p.oldMode ~= 0) ..
              ".." .. abbrevOf(repo, o, p.newOid, p.newValid and p.newMode ~= 0)
  if p.oldMode == p.newMode then idx = idx .. " " .. fm(p.oldMode) end
  meta(idx)

  if objects.isBinary(a) or objects.isBinary(b) then
    local an = p.oldMode == 0 and "/dev/null" or quoteTwo("a/", oldName(p))
    local bn = p.newMode == 0 and "/dev/null" or quoteTwo("b/", p.path)
    add("Binary files " .. an .. " and " .. bn .. " differ\n")
    return
  end

  local d = diff.diffText(a, b, o.ctxLen, o.ws)
  if #d.hunks == 0 then return end      -- an empty creation: header only

  meta("--- " .. (p.oldMode == 0 and "/dev/null" or quoteTwo("a/", oldName(p))))
  meta("+++ " .. (p.newMode == 0 and "/dev/null" or quoteTwo("b/", p.path)))

  local cReset, cRed, cGreen = color.cReset, color.cRed, color.cGreen
  for _, h in ipairs(d.hunks) do
    local hdr = hunkHeader(h)
    add(o.color and color.cCyan .. hdr .. cReset or hdr)
    if h.funcName ~= "" then add(" " .. h.funcName) end
    add("\n")
    for _, l in ipairs(h.lines) do
      -- Three shapes, not symmetric (`diff.c:emit_line_0`): context ends in
      -- a reset, a deletion is one red span, an addition two green spans.
      local kind = l.kind
      if not o.color then
        add((kind == "context" and " " or kind == "delete" and "-" or "+") .. l.text)
      elseif kind == "context" then add(" " .. l.text .. cReset)
      elseif kind == "delete" then add(cRed .. "-" .. l.text .. cReset)
      else
        add(cGreen .. "+" .. cReset)
        if l.text ~= "" then add(cGreen .. l.text .. cReset) end
      end
      add("\n")
      if l.noNewline then
        -- Through the (empty) context colour: bare text plus a reset.
        add("\\ No newline at end of file")
        if o.color then add(cReset) end
        add("\n")
      end
    end
  end
end

---A `T` pair becomes a deletion followed by a creation -- for the patch
---format only.
local function splitTypeChange(pairs0)
  local result = {}
  for _, p in ipairs(pairs0) do
    if status(p) ~= "T" then
      result[#result + 1] = p
    else
      result[#result + 1] = newPair { path = p.path, oldPath = p.oldPath,
        oldMode = p.oldMode, oldOid = p.oldOid, oldValid = p.oldValid,
        oldFromWork = p.oldFromWork }
      result[#result + 1] = newPair { path = p.path, oldPath = p.oldPath,
        newMode = p.newMode, newOid = p.newOid, newValid = p.newValid,
        newFromWork = p.newFromWork }
    end
  end
  return result
end

---` N files changed, X insertions(+), Y deletions(-)`, with git's singulars
---and its rule that a zero count shows only when the other is zero too
---(`diff.c:print_stat_summary_inserts_deletes`).
local function summaryLine(files, insertions, deletions)
  if files == 0 then return " 0 files changed\n" end
  local s = " " .. files .. (files == 1 and " file changed" or " files changed")
  if insertions > 0 or deletions == 0 then
    s = s .. ", " .. insertions .. (insertions == 1 and " insertion(+)" or " insertions(+)")
  end
  if deletions > 0 or insertions == 0 then
    s = s .. ", " .. deletions .. (deletions == 1 and " deletion(-)" or " deletions(-)")
  end
  return s .. "\n"
end

---`--stat`: name, count, and a bar scaled by git's `scale_linear`.  The name
---column is not fitted (docs/minimize.md §3): a long path pushes its bar
---right.  Names are measured in bytes, which is the Nim's code-point count
---because `quotePath` has already escaped every non-ASCII byte.
local function writeStat(repo, pairs0, o, out)
  local rows = {}
  local maxChange, maxLen, numberWidth = 0, 0, 0
  for _, p in ipairs(pairs0) do
    local r = { name = quotePath(p.path), added = 0, deleted = 0, binary = false,
                unmerged = p.unmerged }
    if not p.unmerged then
      local a, b = oldText(repo, p), newText(repo, p)
      if objects.isBinary(a) or objects.isBinary(b) then
        r.binary, r.deleted, r.added = true, #a, #b
        numberWidth = 3          -- the counts line up under "Bin"
      else
        r.added, r.deleted = diff.diffCounts(a, b, o.ws)
        maxChange = math.max(maxChange, r.added + r.deleted)
      end
    end
    maxLen = math.max(maxLen, #r.name)
    rows[#rows + 1] = r
  end
  if #rows == 0 then return end
  numberWidth = math.max(numberWidth, #tostring(maxChange))
  local width = o.statWidth > 0 and o.statWidth or 80
  local graphWidth = math.max(width - 6 - numberWidth - maxLen, 10)
  ---git's `scale_linear`: zero stays zero, anything else takes a column.
  local function scale(it)
    if it == 0 then return 0 end
    return 1 + math.floor(it * (graphWidth - 1) / maxChange)
  end
  local totalAdd, totalDel = 0, 0
  for _, r in ipairs(rows) do
    out[#out + 1] = " " .. r.name .. rep(" ", maxLen - #r.name) .. " | "
    if r.unmerged then
      out[#out + 1] = "Unmerged\n"
    elseif r.binary then
      out[#out + 1] = str.align("Bin", numberWidth)
      if r.added + r.deleted > 0 then
        out[#out + 1] = " " .. r.deleted .. " -> " .. r.added .. " bytes"
      end
      out[#out + 1] = "\n"
    else
      local add, del = r.added, r.deleted
      if graphWidth < maxChange then
        local total = math.max(scale(add + del), (add > 0 and del > 0) and 2 or 0)
        if add < del then add = scale(add); del = total - add
        else del = scale(del); add = total - del end
      end
      totalAdd = totalAdd + r.added
      totalDel = totalDel + r.deleted
      out[#out + 1] = str.align(tostring(r.added + r.deleted), numberWidth) ..
                      (r.added + r.deleted > 0 and " " or "")
      if o.color then
        if add > 0 then out[#out + 1] = color.cGreen .. rep("+", add) .. color.cReset end
        if del > 0 then out[#out + 1] = color.cRed .. rep("-", del) .. color.cReset end
      else
        out[#out + 1] = rep("+", add) .. rep("-", del)
      end
      out[#out + 1] = "\n"
    end
  end
  out[#out + 1] = summaryLine(#rows, totalAdd, totalDel)
end

---`:<oldmode> <newmode> <oldsha> <newsha> <status><TAB><path>`.
local function writeRaw(repo, p, o, out)
  out[#out + 1] = ":" .. fm(p.oldMode) .. " " .. fm(p.newMode) .. " " ..
    abbrevOf(repo, o, p.oldOid, p.oldValid and p.oldMode ~= 0) .. " " ..
    abbrevOf(repo, o, p.newOid, p.newValid and p.newMode ~= 0) .. " " .. status(p) ..
    (o.nulTerminate and "\0" or "\t") .. util.pathField(p.path, o.nulTerminate)
end

---`--numstat`: added, deleted, path; `-` for binary, `0 0` for unmerged.
local function writeNumstat(repo, p, o, out)
  if p.unmerged then
    out[#out + 1] = "0\t0\t" .. util.pathField(p.path, o.nulTerminate)
    return
  end
  local a, b = oldText(repo, p), newText(repo, p)
  if objects.isBinary(a) or objects.isBinary(b) then
    out[#out + 1] = "-\t-\t"
  else
    local added, deleted = diff.diffCounts(a, b, o.ws)
    out[#out + 1] = added .. "\t" .. deleted .. "\t"
  end
  out[#out + 1] = util.pathField(p.path, o.nulTerminate)
end

---`--name-only` and `--name-status`.
local function writeNames(p, o, withStatus, out)
  if withStatus then out[#out + 1] = status(p) .. (o.nulTerminate and "\0" or "\t") end
  out[#out + 1] = util.pathField(p.path, o.nulTerminate)
end

---The `--stat` summary line alone, as `commit` prints it.
local function shortstat(repo, pairs0, o)
  local add, del, files = 0, 0, 0
  for _, p in ipairs(pairs0) do
    if not p.unmerged then      -- counted in neither the files nor the lines
      files = files + 1
      local a, b = oldText(repo, p), newText(repo, p)
      if not (objects.isBinary(a) or objects.isBinary(b)) then
        local x, y = diff.diffCounts(a, b, o.ws)
        add, del = add + x, del + y
      end
    end
  end
  return summaryLine(files, add, del)
end

---Render every requested format; also say whether anything differed (what
---`--exit-code` reports and `log` uses for its `---` separator).  Pairs are
---filtered for actual change first.  A *name* format clears every other
---(`diff_setup_done`); stat and numstat combine, with a blank line before
---the patch (`DIFF_SYMBOL_STAT_SEP`).
---@param repo Repository?
---@param pairs0 DiffPair[]
---@param o DiffOpts
---@return string text, boolean changed
function M.renderDiff(repo, pairs0, o)
  local ps = {}
  for _, p in ipairs(pairs0) do
    if M.changed(repo, p) then ps[#ps + 1] = p end
  end
  ps = applyFilters(repo, ps, o)
  local changed = #ps > 0
  if o.quiet or #ps == 0 then return "", changed end

  local out = {}
  local f = o.formats
  if f.nameStatus then
    for _, p in ipairs(ps) do writeNames(p, o, true, out) end
    return concat(out), changed
  end
  if f.nameOnly then
    for _, p in ipairs(ps) do writeNames(p, o, false, out) end
    return concat(out), changed
  end
  if f.raw then for _, p in ipairs(ps) do writeRaw(repo, p, o, out) end end
  if f.numstat then for _, p in ipairs(ps) do writeNumstat(repo, p, o, out) end end
  if f.stat then writeStat(repo, ps, o, out) end
  if f.patch then
    if #out > 0 and (f.stat or f.numstat) then out[#out + 1] = "\n" end
    for _, p in ipairs(splitTypeChange(ps)) do writePatch(repo, p, o, out) end
  end
  return concat(out), changed
end

---`--summary` lines: created, deleted, or mode-changed files (the option is
---cut, but `commit` and `merge` print these).
---@param repo Repository?
---@param pairs0 DiffPair[]
---@return string
function M.summaryLines(repo, pairs0)
  local out = {}
  for _, p in ipairs(pairs0) do
    if M.changed(repo, p) then
      if p.oldMode == 0 then
        out[#out + 1] = " create mode " .. fm(p.newMode) .. " " .. quotePath(p.path) .. "\n"
      elseif p.newMode == 0 then
        out[#out + 1] = " delete mode " .. fm(p.oldMode) .. " " .. quotePath(p.path) .. "\n"
      elseif p.oldMode ~= p.newMode then
        out[#out + 1] = " mode change " .. fm(p.oldMode) .. " => " .. fm(p.newMode) ..
                        " " .. quotePath(p.path) .. "\n"
      end
    end
  end
  return concat(out)
end

---What `commit` prints under `[main abc1234] subject`: the one-line count,
---then the summary (`builtin/commit.c:print_summary`).
---@param repo Repository
---@param pairs0 DiffPair[]
---@return string
function M.commitSummary(repo, pairs0)
  local ps = {}
  for _, p in ipairs(pairs0) do
    if M.changed(repo, p) then ps[#ps + 1] = p end
  end
  return shortstat(repo, ps, M.defaultDiffOpts()) .. M.summaryLines(repo, ps)
end

---What `merge` prints instead: the histogram (`builtin/merge.c:finish`).
---@param repo Repository
---@param pairs0 DiffPair[]
---@return string
function M.mergeSummary(repo, pairs0)
  local o = M.defaultDiffOpts()
  o.formats = { stat = true }
  return (M.renderDiff(repo, pairs0, o)) .. M.summaryLines(repo, pairs0)
end

return M
