-- `log` -- show commit history.
--
-- The walk and git's `rev-list` option surface live in `revision.lua`;
-- what is left here is what a bare walk does not do: the pretty formats and
-- the patch underneath each commit (log.nim has the long version).
--
-- * Between a commit and its diff goes one blank line, none after `oneline`,
--   and `---` on that line when `--stat` and `-p` are both asked for
--   (`log-tree.c:log_tree_diff_flush`).
-- * A merge commit gets no diff: the combined formats are cut (docs/03),
--   which leaves `--diff-merges=off`.
-- * `gittle log foo` is a revision if `foo` names an object, else a path if
--   it is a file, else an error naming both; `--` settles it.

local cli, color, diffcore, oid = require "cli", require "color", require "diffcore", require "oid"
local pretty, repository = require "pretty", require "repository"
local revision, revwalk, str = require "revision", require "revwalk", require "str"
local util = require "util"

local M = {}

---Patterns are **fixed strings** (docs/minimize-3.md §7.4): git's are regular
---expressions, and for a pattern with no operator in it the two select the
---same commits.  A pattern that has one is refused unless `-F` says it is
---meant literally -- matching it as a string would quietly answer a different
---question than git does.
---@class Limiters
---@field grep string[]
---@field author string[]
---@field committer string[]
---@field icase boolean

---Check one pattern: without `-F`, a regex operator means the user wanted a
---regular expression, which gittle no longer has.  A `.` is let through and
---matched literally: it is in every e-mail address, and git's `.` matches a
---superset of what a literal one does.
---@param pat string
---@param literal boolean
---@return string
local function fixedPattern(pat, literal)
  util.failIf(not literal and pat:find("[%[%]%(%)%*%+%?{}|%^%$\\]") ~= nil,
              "'" .. pat .. "' contains a regular-expression operator; gittle matches " ..
              "fixed strings only (docs/minimize-3.md), so add -F to search for it literally")
  return pat
end

---Does any pattern occur in `s` (ASCII case folded under `-i`)?
---@param l Limiters
local function anyMatch(l, pats, s)
  local hay = l.icase and str.lower(s) or s
  for _, p in ipairs(pats) do
    if hay:find(l.icase and str.lower(p) or p, 1, true) then return true end
  end
  return false
end

---Patterns of different kinds are AND-ed, repeats of one kind OR-ed (R8).
---The identity matched is `Name <email>` (`grep.c:strip_timestamp`).
---@param l Limiters
---@param c Commit
local function selects(l, c)
  if #l.author > 0 and
     not anyMatch(l, l.author, c.author.name .. " <" .. c.author.email .. ">") then
    return false
  end
  if #l.committer > 0 and
     not anyMatch(l, l.committer, c.committer.name .. " <" .. c.committer.email .. ">") then
    return false
  end
  if #l.grep > 0 and not anyMatch(l, l.grep, c.message) then return false end
  return true
end

local synopsis = "[<options>] [<commit>…] [[--] <path>…]"
local options = {
  cli.opt { "--full-diff|--follow|--graph|--min-parents|--max-parents|--ancestry-path|--cherry-pick|--cherry-mark|--boundary|--simplify-by-decoration|--simplify-merges|--objects|--walk-reflogs|--author-date-order|--topo-order|--date-order|--parents|--no-walk|--do-walk|--children|--source", "refused", help = "docs/04, docs/07, docs/minimize-3.md" },
  cli.opt { "--oneline", help = "one line per commit: abbreviated ID and subject" },
  cli.opt { "--abbrev-commit|--no-abbrev-commit|--all-match|--invert-grep",
            "refused", help = "docs/minimize-2.md §B4" },
  cli.opt { "--relative-date", "refused", help = "docs/minimize.md §3" },
  cli.opt { "--decorate", "optValue", arg = "[=short|no|auto]", help = "show the refs at each commit" },
  cli.opt { "--no-decorate" },
  cli.opt { "--abbrev", "value", arg = "<n>", help = "abbreviate object IDs to <n> digits" },
  cli.opt { "--date", "value", arg = "<format>", help = "the date format" },
  cli.opt { "--pretty|--format", "optValue", key = "format", arg = "[=<format>]",
            noValue = "medium",
            help = "the commit format: oneline, medium, full, fuller, raw, format:<fmt>" },
  cli.opt { "--grep", "value", arg = "<string>", help = "commits whose message contains it; repeatable" },
  cli.opt { "--author", "value", arg = "<string>", help = "commits whose author contains it" },
  cli.opt { "--committer", "value", arg = "<string>", help = "commits whose committer contains it" },
  cli.opt { "-i|--regexp-ignore-case", help = "match case-insensitively" },
  cli.opt { "-F|--fixed-strings", help = "take a pattern with regex operators literally" },
  cli.opt { "-E|--extended-regexp|-G|--basic-regexp|-P|--perl-regexp", "refused",
            help = "patterns are fixed strings (docs/minimize-3.md)" },
}

---The three option tables, concatenated as Nim's `@a & @b & @c`.
local function allOptions(...)
  local r = {}
  for _, t in ipairs({ ... }) do util.extend(r, t) end
  return r
end
M.allOptions = allOptions

---The diff of one commit against its first parent, nothing for a merge;
---a root commit is diffed against the empty tree (the null ID).
---@return string text, boolean changed
local function diffOf(repo, commit, ps, dopts)
  if #commit.parents > 1 then return "", false end
  local old = #commit.parents == 1 and
              (repository.peelTo(repo, commit.parents[1], "tree")) or oid.null
  return diffcore.renderDiff(repo, diffcore.pairsTreeTree(repo, old, commit.tree, ps), dopts)
end
M.diffOf = diffOf

---Entry point: parse, replay the walk options and revisions in order, then
---walk and print each commit the limiters admit.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdLog(c, args)
  local repo = cli.repo(c)
  local p = cli.parse(allOptions(options, revision.walkOptions, diffcore.diffOptions),
                      args, "log", synopsis, true, false)
  local w = revwalk.newRevWalk(repo)
  local ri = revision.initRevInput()
  ---@type PrettyOpts
  local opts = { kind = "medium", format = "", dateMode = pretty.parseDateMode(""),
                 abbrev = 0, abbrevCommit = false, decorate = false, now = util.dateNow() }
  local decorateMode = "auto"
  local abbrevLen = 0
  local dopts = diffcore.defaultDiffOpts()
  dopts.color = color.isTty()   -- `color.ui=auto`; `--color`/`--no-color` override
  diffcore.applyDiffOpts(p, dopts)
  ---@type Limiters
  local lim = { grep = {}, author = {}, committer = {}, icase = false }
  local greps, authors, committers = {}, {}, {}
  local fixed = false
  -- In order: a revision, a walk option and `--not` depend on what preceded.
  for k, v in p:occurrences() do
    if k == "" then revision.addRevisionArg(w, ri, v)
    elseif k == "--" then ri.seenDashDash = true
    elseif revision.applyWalkOpt(w, ri, k, v) then -- consumed
    elseif k == "oneline" then opts.kind = "oneline"; opts.abbrevCommit = true
    elseif k == "no-decorate" then decorateMode = "no"
    elseif k == "decorate" then decorateMode = v == "" and "short" or v
    elseif k == "abbrev" then abbrevLen = cli.abbrevArg(v)
    elseif k == "date" then opts.dateMode = pretty.parseDateMode(v)
    elseif k == "format" then pretty.parsePretty(v, opts)
    elseif k == "grep" then greps[#greps + 1] = v
    elseif k == "author" then authors[#authors + 1] = v
    elseif k == "committer" then committers[#committers + 1] = v
    elseif k == "regexp-ignore-case" then lim.icase = true
    elseif k == "fixed-strings" then fixed = true
    end
  end
  for _, g in ipairs(greps) do lim.grep[#lim.grep + 1] = fixedPattern(g, fixed) end
  for _, g in ipairs(authors) do lim.author[#lim.author + 1] = fixedPattern(g, fixed) end
  for _, g in ipairs(committers) do lim.committer[#lim.committer + 1] = fixedPattern(g, fixed) end

  util.failIf(not (decorateMode == "short" or decorateMode == "full" or
                   decorateMode == "auto" or decorateMode == "no"),
              "invalid --decorate argument: " .. decorateMode)
  util.failIf(decorateMode == "full",
              "--decorate=full is out of scope for gittle v1 (docs/07)")
  opts.decorate = decorateMode == "short" or (decorateMode == "auto" and color.isTty())

  -- A minimum that `uniqueAbbrev` lengthens; the default scales with the
  -- repository.  One `--abbrev` serves the header and the diff's `index` line.
  opts.abbrev = abbrevLen > 0 and abbrevLen or repository.autoAbbrev(repo)
  if abbrevLen > 0 then dopts.abbrev = abbrevLen end

  revision.finishRevInput(w, ri)
  local ps = w.paths

  -- `log` shows no diff unless asked; `-s --stat` *is* asking, and `-s`
  -- alone is not (no diff, and no blank line to introduce one).
  local wantDiff = false
  for f in pairs(dopts.formats) do wantDiff = wantDiff or f ~= "none" end
  diffcore.checkDiffOpts(dopts)

  -- `-S` and `--diff-filter` limit the commits too: one with no surviving
  -- pair is not shown (`log-tree.c:log_tree_commit`), and a merge never is.
  local diffLimits = dopts.pickaxe ~= "" or (dopts.filter ~= "" and dopts.filter ~= "*")
  local bothFormats = dopts.formats.stat and dopts.formats.patch

  ---One commit, and its diff `text` under it if a format was asked for.  The
  ---parents handed in are the pruned ones under a pathspec.
  local function render(o, commit, parents, left, text, changed)
    local cc = {}
    for k, v in pairs(commit) do cc[k] = v end
    cc.parents = parents
    -- `<`/`>` then a space, right before the name (`log-tree.c:put_revision_mark`).
    local mark = not ri.leftRight and "" or (left and "< " or "> ")
    local s = pretty.formatOne(repo, o, cc, opts, "", mark)
    if not wantDiff or not changed then return s end
    -- no blank line after a oneline header or an empty format
    -- (`log-tree.c:log_tree_diff_flush`)
    if opts.kind ~= "oneline" and not pretty.emptyFormat(opts) then
      s = s .. (bothFormats and "---\n" or "\n")
    end
    return s .. text
  end

  local entries = {}
  local shown, skipped = 0, 0
  for e in revwalk.walk(w) do
    if selects(lim, e.commit) then
      -- `--skip` is spent before any diff, `-n` counts only what is shown --
      -- except under `--reverse`, where the walk handed over its `-n` first.
      if skipped < ri.skip then
        skipped = skipped + 1
      else
        if ri.maxCount >= 0 and shown >= ri.maxCount then break end
        local text, changed = "", false
        if wantDiff or diffLimits then text, changed = diffOf(repo, e.commit, ps, dopts) end
        if diffLimits and not changed then
          if ri.reverse then shown = shown + 1 end
        else
          shown = shown + 1
          entries[#entries + 1] = render(e.oid, e.commit, e.parents, e.left, text, changed)
        end
      end
    end
  end

  local n = #entries
  if ri.reverse then
    for k = 1, math.floor(n / 2) do
      entries[k], entries[n + 1 - k] = entries[n + 1 - k], entries[k]
    end
  end

  local sep = pretty.entrySeparator(opts.kind)
  local out = io.stdout
  for k, e in ipairs(entries) do
    if k > 1 then out:write(sep) end
    out:write(e)
  end
  out:flush()
  return 0
end

return M
