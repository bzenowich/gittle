-- `rev-list` -- walk history and list what it reaches.
--
-- The most important plumbing command there is: `log` is this with a format
-- in front of it, and `fetch`, `push` and `gc` all ask this same question --
-- *which objects are on this side and not that one* -- with `--objects`.
--
-- Its walk options belong to the shared group in docs/04, parsed in
-- `revision.lua` so that `log` gets the identical surface; what is left here
-- is output.
--
-- `--objects` prints commits first, all of them, and only then the trees and
-- blobs they reach (`list-objects.c:traverse_commit_list`), each with the
-- **path it was found at** -- which is why every root tree prints with an
-- empty name.  Exclusions apply to objects too: `rev-list --objects HEAD
-- ^origin/main` is exactly the set the other side is missing.

local cli, oid, pretty = require "cli", require "oid", require "pretty"
local repository, revision, revwalk = require "repository", require "revision", require "revwalk"
local str, util = require "str", require "util"

local echo = util.echo
local stdout = io.stdout

local M = {}

local synopsis = "[<options>] <commit>… [[--] <path>…]"
local options = {
  cli.opt { "--oneline", help = "one line per commit: abbreviated ID and subject" },
  cli.opt { "--abbrev-commit|--no-abbrev-commit", "refused", help = "docs/minimize-2.md §B4" },
  cli.opt { "--abbrev", "value", arg = "<n>", help = "abbreviate object IDs to <n> digits" },
  cli.opt { "--date", "value", arg = "<format>", help = "the date format" },
  cli.opt { "--pretty|--format", "optValue", key = "format", arg = "[=<format>]",
            noValue = "medium",
            help = "print commits through a format, not as bare IDs" },
}

---The command's rows followed by the shared walk rows.
local function allOptions()
  local t = {}
  util.extend(t, options)
  util.extend(t, revision.walkOptions)
  return t
end

---Entry point: parse, replay the walk options and revisions in order,
---then walk and print IDs, counts, or formatted commits.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdRevList(c, args)
  if #args == 0 then
    io.stderr:write(cli.usage("rev-list", synopsis, allOptions()), "\n")
    return 129
  end
  local repo = cli.repo(c)
  local p = cli.parse(allOptions(), args, "rev-list", synopsis, true, false)
  local w = revwalk.newRevWalk(repo)
  local ri = revision.initRevInput()
  ---@type PrettyOpts
  local opts = { kind = "oneline", format = "", dateMode = { kind = "default", ["local"] = false },
                 abbrev = 0, abbrevCommit = false, decorate = false, showParents = false,
                 nulTerminate = false, now = util.dateNow() }
  local isPretty, showParents, abbrevLen = false, false, 0
  for k, v in p:occurrences() do
    if k == "" then revision.addRevisionArg(w, ri, v)
    elseif k == "--" then ri.seenDashDash = true
    elseif revision.applyWalkOpt(w, ri, k, v) then -- consumed
    elseif k == "parents" then showParents = true
    elseif k == "oneline" then
      isPretty = true; opts.kind = "oneline"; opts.abbrevCommit = true
    elseif k == "abbrev" then
      abbrevLen = cli.abbrevArg(v)
    elseif k == "date" then opts.dateMode = pretty.parseDateMode(v)
    elseif k == "format" then
      isPretty = true; pretty.parsePretty(v, opts)
    end
  end
  opts.abbrev = abbrevLen > 0 and abbrevLen or repository.autoAbbrev(repo)
  revision.finishRevInput(w, ri, false)

  local seen = {}            -- objects already listed, or deliberately not
  local lines, commits = {}, {}
  local shown, skipped, left = 0, 0, 0
  for e in revwalk.walk(w) do
    if skipped < ri.skip then
      skipped = skipped + 1
    else
      if ri.maxCount >= 0 and shown >= ri.maxCount then break end
      shown = shown + 1
      if e.left then left = left + 1 end
      commits[#commits + 1] = e.oid
      if not ri.count then
        local line = {}
        if ri.leftRight then line[#line + 1] = e.left and "<" or ">" end
        if isPretty then
          -- `rev-list` puts a `commit <oid>` line above a *user* format, the
          -- visible difference from `log --format`; the built-in formats
          -- print their own header (`builtin/rev-list.c:show_commit`).
          if opts.kind == "format" or opts.kind == "tFormat" then
            line[#line + 1] = "commit " .. pretty.headerName(repo, e.oid, opts) .. "\n"
          end
          line[#line + 1] = pretty.formatOne(repo, e.oid, e.commit, opts)
          if opts.kind ~= "oneline" and opts.kind ~= "tFormat" then line[#line + 1] = "\n" end
        else
          line[#line + 1] = pretty.headerName(repo, e.oid, opts)
          -- The parents are never abbreviated.
          if showParents then
            for _, q in ipairs(e.parents) do line[#line + 1] = " " .. oid.hex(q) end
          end
          line[#line + 1] = "\n"
        end
        lines[#lines + 1] = table.concat(line)
      end
    end
  end

  if ri.count then
    -- `--left-right --count` is the ahead/behind pair, tab separated.
    echo(ri.leftRight and (left .. "\t" .. (shown - left)) or tostring(shown))
    return 0
  end
  if ri.reverse then
    for k = 1, math.floor(#lines / 2) do
      lines[k], lines[#lines + 1 - k] = lines[#lines + 1 - k], lines[k]
    end
    for k = 1, math.floor(#commits / 2) do
      commits[k], commits[#commits + 1 - k] = commits[#commits + 1 - k], commits[k]
    end
  end
  for _, l in ipairs(lines) do stdout:write(l) end
  if ri.objects then
    revwalk.edgeTrees(repo, w, commits, seen)
    -- Tags first, named as the tag object names *itself*, then every
    -- commit's tree in the order the commits came out
    -- (`revision.c:prepare_revision_walk`).
    local excludedTips = {}
    for _, q in ipairs(ri.points) do
      if q.uninteresting then excludedTips[q.oid] = true end
    end
    for _, q in ipairs(ri.points) do
      if not excludedTips[q.oid] and not seen[q.oid]
         and repository.objectInfo(repo, q.oid) == "tag" then
        seen[q.oid] = true
        local _, data = repository.readObject(repo, q.oid)
        echo(oid.hex(q.oid) .. " " .. repository.headerField(data, "tag"))
      end
    end
    local function emit(x, path) echo(oid.hex(x) .. " " .. path) end
    for _, o in ipairs(commits) do
      revwalk.walkObjects(repo, revwalk.readCommit(repo, o).tree, "", seen, emit)
    end
  end
  stdout:flush()
  return 0
end

return M
