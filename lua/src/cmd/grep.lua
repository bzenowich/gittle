-- `grep` -- search tracked content.
--
-- Three things to search and one way to search them:
--
-- | | |
-- |---|---|
-- | the working tree | the default: every tracked file, read from disk |
-- | the index | `--cached`: the staged blob, which may differ from the file |
-- | a tree | `grep <pattern> <commit>`: paths are prefixed `<what you typed>:` |
--
-- In scope: one pattern, `-i -v -E -F -n -l -L -c -q -z -I`, `--cached`,
-- `--color[=<when>]`, revisions and pathspecs; the rest is refused by name
-- (docs/minimize.md §3).  Patterns are **ERE, always** (plan.md §6.4) where
-- git's default is BRE: `-E` is a no-op, `-G`/`-P` are refused.
--
-- A binary file is never quoted line by line: `Binary file <name> matches`,
-- counting as one match.  `-I` takes it out altogether -- not even `-L`
-- lists it (`grep.c:grep_source_1`, `GREP_BINARY_NOMATCH`).

local cli, color, index = require "cli", require "color", require "index"
local objects, pathspec, regex = require "objects", require "pathspec", require "regex"
local repository, revision, trees = require "repository", require "revision", require "trees"
local util = require "util"

local M = {}

-- `color.grep.*` defaults (`grep.c`); configuring them is out of scope.
local colFile, colSep, colLine, colMatch, colReset =
  "\27[35m", "\27[36m", "\27[32m", "\27[1;31m", "\27[m"

---@class GrepOpts
---@field lineNumbers boolean
---@field invert boolean
---@field quiet boolean
---@field nulTerm boolean
---@field color boolean
---@field filesWith boolean
---@field filesWithout boolean
---@field count boolean
---@field noBinary boolean

---@class GrepBlob
---@field name string  what to print, already prefixed `<tree>:` if any
---@field text string

---Wrap `s` in a colour when colour is on.
local function paint(o, col, s)
  if o.color then return col .. s .. colReset end
  return s
end

local matchLine, find, sub = regex.matchLine, string.find, string.sub

---Search one blob, appending output to `out`; returns the number of matching
---lines.  A line ends at a newline or the end of the buffer, so an empty file
---has no lines at all (else `-L` and `-v -l` would list every empty file).
---@param b GrepBlob
---@param re Regex
---@param o GrepOpts
---@param out string[]
---@return integer
local function searchBlob(b, re, o, out)
  local result = 0
  local quote = not (o.quiet or o.filesWith or o.filesWithout or o.count)
  local text = b.text
  local binary = objects.isBinary(text)
  -- `-z` puts a NUL after the name *and* the line number (`grep.c:output_sep`).
  -- The name is always printed: `builtin/grep.c` sets `opt.pathname = 1`.
  local sep = o.nulTerm and "\0" or paint(o, colSep, ":")
  local n = #text
  local i, lno = 1, 0
  local invert = o.invert
  while i <= n do
    local e = find(text, "\n", i, true) or n + 1   -- e: the newline, 1-based
    lno = lno + 1
    if matchLine(re, text, i, e - 1) ~= invert then
      result = result + 1
      if quote and not binary then
        out[#out + 1] = paint(o, colFile, b.name) .. sep
        if o.lineNumbers then out[#out + 1] = paint(o, colLine, tostring(lno)) .. sep end
        local line = sub(text, i, e - 1)
        if o.color and not invert then
          -- Every match on the line is painted, not only the first.
          local at = 1
          while at <= #line do
            local hit, so, eo = matchLine(re, line, at, #line)
            if not hit or so == eo then break end
            out[#out + 1] = sub(line, at, at + so - 1)
            out[#out + 1] = colMatch .. sub(line, at + so, at + eo - 1) .. colReset
            at = at + eo
          end
          out[#out + 1] = sub(line, at)
        else
          out[#out + 1] = line
        end
        out[#out + 1] = "\n"
      end
    end
    i = e + 1
  end
  if binary and result > 0 and quote then
    out[#out + 1] = "Binary file " .. paint(o, colFile, b.name) .. " matches\n"
  end
  -- `-c`: `<name>:<count>`, nothing for a file with none (git's NEEDSWORK in
  -- `grep.c:grep_source_1`).  `-q`, `-l`, `-L` stop before the count.
  if o.count and result > 0 and not (o.quiet or o.filesWith or o.filesWithout) then
    out[#out + 1] = paint(o, colFile, b.name) .. sep .. result .. "\n"
  end
  return result
end

local synopsis = "[<options>] [-e] <pattern> [<tree>…] [--] [<pathspec>…]"
local options = {
  cli.opt { "-e", "value", arg = "<pattern>", help = "the pattern, when it starts with a dash" },
  cli.opt { "-i|--ignore-case", help = "case-insensitive" },
  cli.opt { "-v|--invert-match", help = "lines that do not match" },
  cli.opt { "-F|--fixed-strings", help = "a literal string, not a regular expression" },
  cli.opt { "-E|--extended-regexp", help = "POSIX ERE, which is what gittle always uses (plan.md 6.4)" },
  cli.opt { "-n|--line-number", help = "prefix each line with its number" },
  cli.opt { "-l|--files-with-matches|--name-only", help = "names only" },
  cli.opt { "-L|--files-without-match", help = "names of files with no match" },
  cli.opt { "-c|--count", help = "the number of matching lines in each file" },
  cli.opt { "-q|--quiet", help = "print nothing; the exit status is the answer" },
  cli.opt { "-I", help = "do not search binary files" },
  cli.opt { "-z|--null", help = "NUL after each file name" },
  cli.opt { "--cached", help = "search the index rather than the working tree" },
  cli.opt { "--color", "optValue", arg = "[=<when>]", help = "colour matches: always, never or auto" },
  cli.opt { "--no-color" },
  cli.opt { "-G|--basic-regexp|-P|--perl-regexp", "refused",
            help = "gittle's patterns are POSIX extended regular expressions, always (docs/07)" },
  cli.opt { "-w|--word-regexp|-h|-H|--no-index|--and|--or|--not|-f", "refused",
            help = "docs/minimize.md §3" },
  cli.opt { "-A|-B|-C|--context|--after-context|--before-context", "refused",
            help = "context lines are out of scope (docs/minimize.md §3)" },
}

---Entry point: parse, compile the pattern, choose the blobs (a tree's, the
---index's or the working tree's), and search each.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdGrep(c, args)
  local p = cli.parse(options, args, "grep", synopsis)
  ---@type GrepOpts
  local o = { color = color.isTty(),   -- `color.ui=auto`; the options override
              lineNumbers = p:has("line-number"), invert = p:has("invert-match"),
              quiet = p:has("quiet"), nulTerm = p:has("null"),
              filesWith = p:has("files-with-matches"),
              filesWithout = p:has("files-without-match"),
              count = p:has("count"), noBinary = p:has("I") }
  util.failIf(#p:vals("e") > 1, "gittle grep takes one pattern; a second -e, " ..
              "--and, --or and -f are out of scope (docs/minimize.md §3)")
  local pattern = p:val("e")
  local havePattern = p:has("e")
  local rest = {}
  for i = 1, #p.args do rest[i] = p.args[i] end
  if not havePattern and #rest > 0 then
    pattern = table.remove(rest, 1)
    havePattern = true
  end
  local icase = p:has("ignore-case")
  local fixed = p:has("fixed-strings")
  local cached = p:has("cached")
  for k, v in p:occurrences() do
    if k == "no-color" then o.color = false
    elseif k == "color" then
      local w = v == "" and "always" or v
      if w == "always" then o.color = true
      elseif w == "never" then o.color = false
      elseif w == "auto" then o.color = color.isTty()
      else util.fail("invalid --color argument: " .. v) end
    end
  end
  util.failIf(not havePattern, "no pattern given\n" .. p.use)
  local re = regex.compileRegex(pattern, icase, fixed, p:has("extended-regexp"))
  local repo = cli.repo(c)

  -- Leading arguments that name a tree are revisions; from the first that
  -- does not, everything is a path (`log`'s rule).
  local tlist, specs = {}, {}
  for _, r in ipairs(rest) do
    local isTree = false
    if #specs == 0 then
      local ok, t = util.catch(revision.resolveTree, repo, r)
      if ok then
        tlist[#tlist + 1] = { label = r, oid = t }
        isTree = true
      end
    end
    if not isTree then specs[#specs + 1] = r end
  end
  -- No pathspec means the current directory (`PATHSPEC_PREFER_CWD`), where
  -- `log` and `diff` prefer the top.
  if #specs == 0 and repo.prefix ~= "" then specs[1] = "." end
  local ps = pathspec.parsePathspec(specs, repo.prefix)

  ---@type GrepBlob[]
  local blobs = {}
  if #tlist > 0 then
    for _, t in ipairs(tlist) do
      for e in trees.walkTree(repo, t.oid) do
        if (e.mode == objects.modeRegular or e.mode == objects.modeExecutable)
           and pathspec.matches(ps, e.name) then
          local _, data = repository.readObject(repo, e.oid)
          blobs[#blobs + 1] = { name = t.label .. ":" .. pathspec.displayPath(ps, e.name),
                                text = data }
        end
      end
    end
  else
    local idx = index.readIndex(repository.indexPath(repo))
    for _, e in ipairs(idx.entries) do
      -- Regular files only: `builtin/grep.c:grep_cache` skips anything not
      -- `S_ISREG`, gitlinks and symlinks both.
      if index.stage(e) == 0 and
         (e.mode == objects.modeRegular or e.mode == objects.modeExecutable) and
         pathspec.matches(ps, e.path) then
        local shown = pathspec.displayPath(ps, e.path)
        if cached then
          local _, data = repository.readObject(repo, e.oid)
          blobs[#blobs + 1] = { name = shown, text = data }
        else
          local full = repository.workTreePath(repo, e.path)
          local st = index.statPath(full)
          if st then       -- else deleted from the working tree
            blobs[#blobs + 1] = { name = shown, text = index.readWorkingFile(full, st) }
          end
        end
      end
    end
  end

  local out = {}
  local any = false
  for _, b in ipairs(blobs) do
    if not (o.noBinary and objects.isBinary(b.text)) then
      local n = searchBlob(b, re, o, out)
      if n > 0 then any = true end
      if o.quiet then
        if any then break end
      elseif (o.filesWith and n > 0) or (o.filesWithout and n == 0) then
        out[#out + 1] = b.name .. (o.nulTerm and "\0" or "\n")
      end
    end
  end

  if not o.quiet then
    io.stdout:write(table.concat(out))
    io.stdout:flush()
  end
  -- `diff(1)`'s status: 0 on a match, 1 on none; `-L`'s output *is* the
  -- files that did not match, so it inverts.
  if o.filesWithout then return #out > 0 and 0 or 1 end
  return any and 0 or 1
end

return M
