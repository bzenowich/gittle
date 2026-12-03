-- `show` -- display objects.
--
-- In scope (docs/08): `<object>…`, defaulting to HEAD, the pretty and date
-- options `log` takes, and a pathspec after them limiting each commit's diff.
-- Four commands under one name, chosen by the type of what it is given:
--
-- | type | what is printed |
-- |---|---|
-- | commit | `log -1` for it, and its diff against its first parent |
-- | tag | the tag header and message, then the object it points at |
-- | tree | `tree <what you typed>`, a blank line, the entry names (`/` after a directory) |
-- | blob | the bytes, unaltered |
--
-- A merge gets no patch (`--diff-merges=off`, docs/03).  The tree header
-- echoes the name asked with, not the ID: `tree HEAD:Documentation`.

local cli, color, commitobj = require "cli", require "color", require "commitobj"
local diffcore, ident, objects = require "diffcore", require "ident", require "objects"
local oid, pathspec, pretty = require "oid", require "pathspec", require "pretty"
local repository, revision, revwalk = require "repository", require "revision", require "revwalk"
local str, util = require "str", require "util"

local M = {}

local out = io.stdout

---`show` on a tree: its name, then one entry per line as git prints it.
local function showTree(repo, name, tree)
  local _, data = repository.readObject(repo, tree)
  local t = { "tree ", name, "\n\n" }
  for _, mode, ename in objects.treeEntries(data) do
    t[#t + 1] = ename
    t[#t + 1] = objects.modeType(mode) == "tree" and "/\n" or "\n"
  end
  out:write(table.concat(t))
end

---A tag object's headers, its message, then whatever it points at.  Which
---lines appear depends on the format (`builtin/log.c:show_tagger`):
---`oneline` no identity; `medium` adds `Date:`, `fuller` `TaggerDate:` with
---the label padded; the rest `Tagger:` alone.
---@param data string
---@param opts PrettyOpts
local function showTag(data, opts)
  local tagger = repository.headerField(data, "tagger")
  util.echo("tag " .. repository.headerField(data, "tag"))
  if tagger ~= "" and opts.kind ~= "oneline" then
    local id = ident.parseIdentLine(tagger)
    local pad = opts.kind == "fuller" and "    " or ""
    util.echo("Tagger: " .. pad .. id.name .. " <" .. id.email .. ">")
    if opts.kind == "medium" then
      util.echo("Date:   " .. pretty.formatDate(id.when0, id.tzOffset, opts.dateMode, opts.now))
    elseif opts.kind == "fuller" then
      util.echo("TaggerDate: " .. pretty.formatDate(id.when0, id.tzOffset, opts.dateMode, opts.now))
    end
  end
  util.echo("")
  local blank = data:find("\n\n", 1, true)
  if blank then out:write(data:sub(blank + 2)) end
end

local synopsis = "[<options>] [<object>…] [[--] <path>…]"
local options = {
  cli.opt { "--oneline", help = "one line per commit: abbreviated ID and subject" },
  cli.opt { "--abbrev-commit|--no-abbrev-commit", "refused",
            help = "docs/minimize-2.md §B4" },
  cli.opt { "--relative-date", "refused", help = "docs/minimize.md §3" },
  cli.opt { "--decorate", "optValue", arg = "[=short]", help = "show the refs at each commit" },
  cli.opt { "--no-decorate" },
  cli.opt { "--abbrev", "value", arg = "<n>", help = "abbreviate object IDs to <n> digits" },
  cli.opt { "--date", "value", arg = "<format>", help = "the date format" },
  cli.opt { "--pretty|--format", "optValue", key = "format", arg = "[=<format>]",
            noValue = "medium",
            help = "the commit format: oneline, medium, full, fuller, raw, format:<fmt>" },
}

---Entry point: parse, then show each object by type.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdShow(c, args)
  local p = cli.parse(require("cmd.log").allOptions(options, diffcore.diffOptions),
                      args, "show", synopsis, false, false)
  ---@type PrettyOpts
  local opts = { kind = "medium", format = "", dateMode = pretty.parseDateMode(""),
                 abbrev = 0, abbrevCommit = false, decorate = false,
                 showParents = false, nulTerminate = false, now = util.dateNow() }
  local dopts = diffcore.defaultDiffOpts()
  dopts.color = color.isTty()   -- `color.ui=auto`; `--color`/`--no-color` override
  diffcore.applyDiffOpts(p, dopts)
  local abbrevLen = 0
  for k, v in p:occurrences() do
    if k == "oneline" then opts.kind = "oneline"; opts.abbrevCommit = true
    elseif k == "abbrev" then
      abbrevLen = cli.abbrevArg(v)
    elseif k == "date" then opts.dateMode = pretty.parseDateMode(v)
    elseif k == "decorate" then opts.decorate = true
    elseif k == "format" then pretty.parsePretty(v, opts)
    end
  end
  local repo = cli.repo(c)
  -- Objects, then paths, by `log`'s rule: before a `--` everything is an
  -- object; without one, the first argument naming nothing but a file starts
  -- the paths.
  local names, specs = {}, {}
  for i, a in ipairs(p.args) do
    if #specs > 0 or (p.dashDashAt >= 0 and i - 1 >= p.dashDashAt) then specs[#specs + 1] = a
    elseif p.dashDashAt >= 0 or revision.tryResolveRev(repo, a) then names[#names + 1] = a
    else
      revision.failAmbiguous(repo, a)
      specs[#specs + 1] = a
    end
  end
  if #names == 0 then names[1] = "HEAD" end
  -- `show` patches by default; `log` does not.
  if next(dopts.formats) == nil then dopts.formats = { patch = true } end
  diffcore.checkDiffOpts(dopts)
  opts.nulTerminate = dopts.nulTerminate

  opts.abbrev = abbrevLen > 0 and abbrevLen or repository.autoAbbrev(repo)
  if abbrevLen > 0 then dopts.abbrev = abbrevLen end
  local ps = pathspec.parsePathspec(specs, repo.prefix)
  local onlyNone = dopts.formats.none and next(dopts.formats, next(dopts.formats)) == nil
  local bothFormats = dopts.formats.stat and dopts.formats.patch

  ---A commit's text, then its diff against its first parent.
  local function withDiff(o, commit)
    local s = pretty.formatOne(repo, o, commit, opts)
    if onlyNone or #commit.parents > 1 then return s end
    local text, changed = require("cmd.log").diffOf(repo, commit, ps, dopts)
    if not changed then return s end
    if opts.kind ~= "oneline" and not pretty.emptyFormat(opts) then
      s = s .. (bothFormats and "---\n" or "\n")
    end
    return s .. text
  end

  local shownOne = false
  for _, name in ipairs(names) do
    -- A tag of a tag unwraps all the way down, hence a loop.
    local o = revision.resolveRevish(repo, name)
    local label = name
    while true do
      local kind, data = repository.readObject(repo, o)
      if kind == "commit" then
        -- A blank before every commit but the first (`log-tree.c`, `shown_one`).
        local commit = commitobj.parseCommit(data)
        if not revwalk.changesPaths(repo, commit, ps) then break end
        if shownOne then out:write(pretty.entrySeparator(opts.kind, dopts.nulTerminate)) end
        out:write(withDiff(o, commit))
      elseif kind == "tag" then
        -- A bare newline whatever the format: `builtin/log.c` prints a tag
        -- directly, not through the pretty machinery.
        if shownOne then out:write("\n") end
        showTag(data, opts)
      elseif kind == "tree" then showTree(repo, label, o)
      elseif kind == "blob" then out:write(data)
      else util.fail("cannot show " .. kind .. " object " .. oid.hex(o)) end
      shownOne = true
      if kind ~= "tag" then break end
      o = oid.parse(repository.headerField(data, "object"))
      label = oid.hex(o)
    end
  end
  out:flush()
  return 0
end

return M
