-- `ls-remote` -- what a remote says it has, without fetching any of it.
--
-- In scope: `[<repository> [<patterns>...]]`, `-b`/`--branches`,
-- `-t`/`--tags`, `--refs`, `--upload-pack`, `-q` and `--exit-code`.
-- `--symref`, `--sort`, `--get-url` and `-o` are refused: v0 names the target
-- of `HEAD` and of no other symbolic ref, so `--symref` could only ever be
-- half of git's answer.
--
-- It is the advertisement every fetch already reads (`transport.handshake`),
-- printed: `<oid> TAB <name>`, **sorted by name** (`builtin/ls-remote.c`,
-- `ref_array_sort` on `refname`), an annotated tag followed by its `^{}`
-- line sorted as a name like any other.  A pattern matches the *tail* of a
-- name at a `/` boundary as a glob without pathname rules
-- (`builtin/ls-remote.c:tail_match`), so `main` finds `refs/heads/main` and
-- `ain` finds nothing.  `-b`, `-t` and `--refs` keep only names under
-- `refs/`, so each also drops `HEAD` (`connect.c:check_ref`), and `--refs`
-- drops the `^{}` lines.

local cli, config, glob, oid = require "cli", require "config", require "glob", require "oid"
local remotes, str, transport = require "remotes", require "str", require "transport"
local util = require "util"

local M = {}

local synopsis = "[--branches] [--tags] [--refs] [--upload-pack=<exec>] [-q] [--exit-code] [<repository> [<patterns>…]]"
local options = {
  cli.opt { "-b|--branches|-h|--heads", key = "branches", help = "show only refs/heads/" },
  cli.opt { "-t|--tags", help = "show only refs/tags/" },
  cli.opt { "--refs", help = "only refs: no HEAD, no peeled ^{} lines" },
  cli.opt { "--upload-pack|--exec", "value", key = "upload-pack", arg = "<exec>",
            help = "the command to run on the far end" },
  cli.opt { "-q|--quiet", help = "do not print the remote's URL on standard error" },
  cli.opt { "--exit-code", help = "exit 2 when nothing matched" },
  cli.opt { "--symref|--sort|--get-url|-o|--server-option", "refused",
            help = "docs/review-10-03.md §2" },
}

---Entry point: name the remote, connect, read the advertisement, print the
---part of it the options and patterns keep.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdLsRemote(c, args)
  local o = cli.parse(options, args, "ls-remote", synopsis)
  local dest = o.args[1] or ""
  local patterns = {}
  for i = 2, #o.args do patterns[#patterns + 1] = "*/" .. o.args[i] end

  -- A URL needs no repository; a *name* has to be looked up somewhere, and
  -- so does the default remote.
  local rem
  local program = o:val("upload-pack")
  local ok, err = util.catch(function()
    local repo = cli.repo(c)
    rem = remotes.lookupRemote(repo, #dest > 0 and dest or remotes.defaultRemote(repo))
    if #program == 0 then program = config.get(repo.cfg, "remote." .. rem.name .. ".uploadpack") end
  end)
  if not ok then
    if #dest == 0 then util.fail(err) end
    rem = { name = "", url = dest, specs = {} }
  end
  -- The URL is echoed only when it was *not* given: the point is to say
  -- which remote the default turned out to be.
  if #dest == 0 and not o:has("quiet") then io.stderr:write("From " .. rem.url .. "\n") end

  local conn = transport.connect(rem.url, #program > 0 and program or "git-upload-pack")
  local lines = {}
  util.finally(function()
    transport.handshake(conn)
    local branches, tags, refsOnly = o:has("branches"), o:has("tags"), o:has("refs")
    ---`connect.c:check_ref`, then `tail_match`.
    local function keep(name, peeled)
      if branches or tags or refsOnly then
        if not str.startsWith(name, "refs/") then return false end
        if refsOnly and peeled then return false end
        if (branches or tags) and
           not ((branches and str.startsWith(name, "refs/heads/")) or
                (tags and str.startsWith(name, "refs/tags/"))) then return false end
      end
      if #patterns == 0 then return true end
      for _, p in ipairs(patterns) do
        if glob.globMatch(p, "/" .. name) then return true end
      end
      return false
    end
    for _, r in ipairs(conn.adverts) do
      if keep(r.name, false) then lines[#lines + 1] = { name = r.name, oid = r.oid } end
      if not oid.isNull(r.peeled) and keep(r.name .. "^{}", true) then
        lines[#lines + 1] = { name = r.name .. "^{}", oid = r.peeled }
      end
    end
  end, function() transport.finish(conn) end)
  util.sortStable(lines, function(a, b) return a.name < b.name end)
  for _, l in ipairs(lines) do util.echo(oid.hex(l.oid) .. "\t" .. l.name) end
  if #lines == 0 and o:has("exit-code") then return 2 end
  return 0
end

return M
