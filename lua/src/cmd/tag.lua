-- `tag` -- create, list and delete tags.
--
-- Two different things share the name:
--
-- * a **lightweight** tag is a ref in `refs/tags/` and nothing more;
-- * an **annotated** tag is an object -- headers, a tagger, a message --
--   that the ref points at instead, and *it* points at the commit:
--
--       object <oid>
--       type <commit|tree|blob|tag>
--       tag <name>
--       tagger <name> <email> <seconds> <tz>
--                             (blank line)
--       <message>
--
-- Listing is `for-each-ref` over `refs/tags/` (`collectRefs`), names only.
-- `--contains`, `--sort`, `--format`, `-n<num>`, `-F` and the rest were
-- trimmed (docs/minimize.md §3, minimize-2.md B4) and refuse by name.

local cli, commitobj, foreachref = require "cli", require "commitobj", require "cmd.foreachref"
local ident, oid, refname, refs = require "ident", require "oid", require "refname", require "refs"
local repository, revision, str = require "repository", require "revision", require "str"
local util = require "util"

local M = {}

local tagsPrefix = refs.refsPrefix .. "tags/"

---The bytes, in this order, with no room for variation (R1).  The tagger is
---the *committer* identity: git has no `GIT_TAGGER_*` (`builtin/tag.c`).
---@return Oid
local function buildTag(repo, target, kind, name, message)
  local data = "object " .. oid.hex(target) .. "\n" ..
               "type " .. kind .. "\n" ..
               "tag " .. name .. "\n" ..
               "tagger " .. ident.format(ident.getIdent(repo.cfg, "COMMITTER")) .. "\n" ..
               "\n" .. message
  return repository.writeObject(repo, "tag", data)
end

local synopsis = "[-a] [-f] [-m <msg>] <tagname> [<commit>]\n-d <tagname>…\n[-l] [<pattern>…]"
local options = {
  cli.opt { "-a|--annotate", help = "make an annotated tag object, not a plain ref" },
  cli.opt { "-f|--force", help = "replace an existing tag" },
  cli.opt { "-d|--delete", help = "delete tags" },
  cli.opt { "-l|--list", help = "list tags, optionally matching patterns" },
  cli.opt { "-m|--message", "value", arg = "<msg>", help = "the message; repeatable, paragraphs joined; implies -a" },
  cli.opt { "-F|--file", "refused",
            help = "trimmed (docs/minimize-2.md B4); pass the text to -m" },
  cli.opt { "-s|--sign|-u|--local-user|-v|--verify", "refused",
            help = "gittle neither makes nor checks signatures (plan.md decision 5)" },
  cli.opt { "-e|--edit|--cleanup|--trailer|--create-reflog", "refused", help = "docs/08" },
  cli.opt { "-n|--sort|--format|--contains|--no-contains|--merged|--no-merged|--points-at",
            "refused", help = "trimmed (docs/minimize.md §3); use for-each-ref refs/tags" },
}

---Entry point: parse, then delete, list, or create -- a plain ref, or a tag
---object first when annotated.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdTag(c, args)
  local o = cli.parse(options, args, "tag", synopsis)
  local force = o:has("force")
  local del = o:has("delete")
  local list = o:has("list")
  local messages = o:vals("message")
  local annotate = o:has("annotate") or #messages > 0
  local rest = o.args
  local repo = cli.repo(c)
  local store = repository.refs(repo)

  if del then
    util.failIf(#rest == 0, "tag name required")
    local result = 0
    for _, name in ipairs(rest) do
      local full = tagsPrefix .. name
      local r = refs.readRef(store, full)
      if not refs.found(r) then
        io.stderr:write("error: tag '", name, "' not found.\n")
        result = 1
      else
        refs.deleteRef(store, full)
        util.echo("Deleted tag '" .. name .. "' (was " ..
                  repository.uniqueAbbrev(repo, r.oid) .. ")")
      end
    end
    return result
  end

  -- A tag name with no `-l` creates; everything else lists, the leftovers
  -- being patterns.
  if #rest > 0 and not list then
    util.failIf(#rest > 2, o.use)
    local name = rest[1]
    util.failIf(not refname.isValidRefname(tagsPrefix .. name, {}),
                "'" .. name .. "' is not a valid tag name.")
    local full = tagsPrefix .. name
    local existing = refs.readRef(store, full)
    util.failIf(refs.found(existing) and not force, "tag '" .. name .. "' already exists")

    local target = revision.resolveRevish(repo, rest[2] or "HEAD")
    local o2 = target
    if annotate then
      -- A commit's cleanup minus comment stripping: `-m` is not an editor
      -- session, so a line beginning with `#` is text.
      local msg = commitobj.cleanupMessage(commitobj.joinMessages(messages), false)
      util.failIf(msg == "", "no tag message?")
      if not str.endsWith(msg, "\n") then msg = msg .. "\n" end
      o2 = buildTag(repo, target, (repository.objectInfo(repo, target)), name, msg)
    end
    refs.updateRef(store, full, o2)
    if refs.found(existing) then
      util.echo("Updated tag '" .. name .. "' (was " ..
                repository.uniqueAbbrev(repo, existing.oid) .. ")")
    end
    return 0
  end

  for _, row in ipairs(foreachref.collectRefs(repo, { tagsPrefix }, { patterns = rest })) do
    util.echo(row.rf.name:sub(#tagsPrefix + 1))
  end
  return 0
end

return M
