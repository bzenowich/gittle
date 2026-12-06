-- `rev-parse` -- the revision grammar, exposed.
--
-- Two commands share a name here:
--
-- * **an object-name calculator.** Every argument that resolves is printed as
--   a 40-digit ID, excluded ones prefixed `^`; `--verify` demands exactly one;
--   `--symbolic-full-name` and `--abbrev-ref` print the *ref* instead.
-- * **a repository-layout oracle.** `--git-dir`, `--show-toplevel` and the
--   four `--is-…` predicates, which is how shell scripts find their bearings.
--
-- docs/minimize.md §3 trims `--show-cdup`, `--show-prefix`, `--git-path` and
-- `--sq`; they are refused by name, because the echo-back rule below would
-- otherwise print them as if they were answers.
--
-- Everything it does not understand, it echoes: an unknown `-` argument is
-- printed back unchanged (unless it is spelled like a layout query), and one
-- that resolves to nothing is printed and *then* diagnosed.  `rev-parse`
-- exists to sort a script's own argument list into flags, revisions and
-- paths (`builtin/rev-parse.c:show_file`).

local oid, path, refs = require "oid", require "path", require "refs"
local repository, revision, str = require "repository", require "revision", require "str"
local sys, util = require "sys", require "util"

local fail, failIf, echo = util.fail, util.failIf, util.echo
local startsWith = str.startsWith

local M = {}

local usageText = [[usage: gittle rev-parse [<options>] <args>…

   --verify                  require exactly one argument naming one object
   -q, --quiet               with --verify, fail silently
   --short[=<n>]             abbreviate the printed object names
   --symbolic-full-name      print full ref names, skipping non-refs
   --abbrev-ref[=strict|loose]  print the shortest unambiguous ref name
   --git-dir                 the repository directory
   --show-toplevel           the working tree root
   --is-inside-git-dir, --is-inside-work-tree, --is-bare-repository,
   --is-shallow-repository]]

---Entry point: a streaming interpreter over the arguments, printing each as
---it goes, since `--short` and friends change how the rest render.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdRevParse(c, args)
  local verify, quiet, symbolic, abbrevRef, strictRef, asIs = false, false, false, false, false, false
  local shortLen = 0
  -- Pre-scanned: a `--` anywhere makes an earlier unresolvable argument a
  -- hard error rather than a filename.
  local sawDashDash = util.contains(args, "--")
  local cwd = sys.getcwd()
  local repo = require("cli").repo(c)
  local store = repository.refs(repo)
  local insideGitDir = cwd == repo.gitDir or startsWith(cwd, repo.gitDir .. "/")
  local verified = {}

  ---One resolved point.  `--symbolic-full-name` and `--abbrev-ref` print the
  ---ref the argument named and *nothing at all* when it named no ref.
  local function emit(p)
    local text
    if (symbolic or abbrevRef) and p.name ~= "" then
      local prior = revision.priorCheckout(repo, p.name)
      local found, full = refs.dwimRef(store, prior ~= "" and prior or p.name)
      if not found then return end
      text = abbrevRef and refs.shortenRef(store, full, strictRef) or full
    elseif symbolic or abbrevRef then
      return
    elseif shortLen > 0 then
      text = repository.uniqueAbbrev(repo, p.oid, shortLen)
    else
      text = oid.hex(p.oid)
    end
    echo((p.uninteresting and "^" or "") .. text)
  end

  for _, arg in ipairs(args) do
    if asIs then
      echo(arg)
      if not sawDashDash then revision.failAmbiguous(repo, arg) end
      goto continue
    end
    if arg == "--" then
      asIs = true
      echo("--")
      goto continue
    end
    if arg == "-h" or arg == "--help" then
      echo(usageText)
      return 0
    end

    -- The layout queries: each answers and moves on.
    if arg == "--git-dir" then
      -- Relative when the repository sits under the directory we are
      -- standing in, absolute otherwise.
      local gd = repo.gitDir
      echo(gd == cwd and "." or startsWith(gd, cwd .. "/") and gd:sub(#cwd + 2) or gd)
    elseif arg == "--show-toplevel" then
      failIf(repo.workTree == "", "this operation must be run in a work tree")
      echo(repo.workTree)
    elseif arg == "--is-inside-git-dir" then echo(tostring(insideGitDir))
    elseif arg == "--is-inside-work-tree" then
      echo(tostring(repo.workTree ~= "" and not insideGitDir))
    elseif arg == "--is-bare-repository" then echo(tostring(repo.bare))
    -- gittle cannot make a shallow repository, but can read one git made
    -- (`shallow.c:is_repository_shallow`).
    elseif arg == "--is-shallow-repository" then
      echo(tostring(sys.fileExists(path.join(repo.commonDir, "shallow"))))
    elseif arg == "--verify" then verify = true
    elseif arg == "-q" or arg == "--quiet" then quiet = true
    elseif arg == "--symbolic-full-name" then symbolic = true
    elseif arg == "--symbolic" then
      fail("--symbolic is out of scope for gittle v1 (docs/09); use --symbolic-full-name")
    elseif arg == "--show-cdup" or arg == "--show-prefix" or arg == "--git-path" or arg == "--sq" then
      fail(arg .. " is out of scope for gittle (docs/minimize.md §3)")

    elseif startsWith(arg, "--short") then
      -- `--short` implies `--verify`: an abbreviation is for one object.
      verify = true
      local eq = arg:find("=", 1, true)
      if eq then
        shortLen = require("cli").abbrevArg(arg:sub(eq + 1))
      else
        shortLen = repository.autoAbbrev(repo)
      end
      shortLen = math.min(math.max(shortLen, repository.minAbbrev), oid.hexLen)
    elseif startsWith(arg, "--abbrev-ref") then
      -- git's default here is *strict* (`abbrev_ref_strict` starts from
      -- `warn_ambiguous_refs`, true by default); `refs.shortenRef`'s loose
      -- default is what `branch` and `status` want.
      abbrevRef = true
      strictRef = not str.endsWith(arg, "=loose")

    -- A layout *query* gittle does not have is refused, not echoed.
    elseif startsWith(arg, "--is-") or startsWith(arg, "--show-") or
           startsWith(arg, "--git-") or arg == "--absolute-git-dir" then
      fail(arg .. " is out of scope for gittle")
    elseif #arg > 1 and arg:byte(1) == 45 then
      echo(arg)                     -- an option we do not know: pass it through
      if verify then
        if quiet then return 1 end
        fail("Needed a single revision")
      end
    else
      local points = {}
      if revision.addRevArg(repo, arg, false, points) then
        -- Under `--verify` a single plain revision is held back and printed
        -- at the end, because whether it *is* single is not known until then.
        if verify and #points == 1 then verified[#verified + 1] = points[1]
        else
          for _, p in ipairs(points) do emit(p) end
        end
      else
        if verify then
          if quiet then return 1 end
          fail("Needed a single revision")
        end
        failIf(sawDashDash, "bad revision '" .. arg .. "'")
        asIs = true
        echo(arg)
        revision.failAmbiguous(repo, arg)
      end
    end
    ::continue::
  end

  if verify then
    if #verified ~= 1 then
      if quiet then return 1 end
      fail("Needed a single revision")
    end
    emit(verified[1])
  end
  return 0
end

return M
