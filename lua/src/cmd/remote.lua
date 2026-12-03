-- `remote` -- the named remotes, and the refspecs that go with them.
--
-- In scope (docs/11): `add`, `remove`/`rm`, `get-url`, `set-url`, `-v`, and
-- the bare listing.  `rename`, `set-head`, `set-branches`, `show`, `prune`
-- and `update` are cut.
--
-- There is no state here beyond the configuration file: a remote *is* a
-- `remote.<name>.url` and one or more `remote.<name>.fetch` lines, which is
-- why `add` is two `config` writes and `remove` is a section deletion plus
-- the remote-tracking refs it owned.

local cli, config, path = require "cli", require "config", require "path"
local refname, refs, refspec = require "refname", require "refs", require "refspec"
local remotes, repository, str = require "remotes", require "repository", require "str"
local util = require "util"

local fail, failIf = util.fail, util.failIf

local M = {}

local synopsis = "[-v]\nadd <name> <url>\nremove <name>\nget-url <name>\nset-url <name> <newurl>"
local options = { cli.opt { "-v|--verbose", help = "show the URL beside each name" } }

local cut = { rename = true, ["set-head"] = true, ["set-branches"] = true, show = true,
              prune = true, update = true }

---Entry point: parse, then the sub-verb -- a listing, or one edit of
---`remote.<name>.*` in the config.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdRemote(c, args)
  local o = cli.parse(options, args, "remote", synopsis)
  local verbose = o:has("verbose")
  local rest = o.args

  local repo = cli.repo(c)
  local cfgPath = path.join(repo.commonDir, "config")
  local verb = rest[1] or ""

  if verb == "" then
    for _, n in ipairs(remotes.remoteNames(repo)) do
      if verbose then
        -- git prints each remote twice, once per direction, because the two
        -- can differ (`remote.<name>.pushurl`); gittle has no `pushurl`.
        local url = config.get(repo.cfg, "remote." .. n .. ".url")
        util.echo(n .. "\t" .. url .. " (fetch)")
        util.echo(n .. "\t" .. url .. " (push)")
      else
        util.echo(n)
      end
    end
  elseif verb == "add" then
    failIf(#rest ~= 3, o.use)
    local name = rest[2]
    failIf(not refname.isValidRefname(refs.refsPrefix .. "remotes/" .. name .. "/x"),
           "'" .. name .. "' is not a valid remote name")
    if config.has(repo.cfg, "remote." .. name .. ".url") then
      io.stderr:write("error: remote " .. name .. " already exists.\n")
      return 3
    end
    config.setConfigValue(cfgPath, "remote." .. name .. ".url", rest[3])
    config.setConfigValue(cfgPath, "remote." .. name .. ".fetch",
                          refspec.defaultFetchRefspec(name))
  elseif verb == "remove" or verb == "rm" then
    failIf(#rest ~= 2, o.use)
    local name = rest[2]
    if not config.has(repo.cfg, "remote." .. name .. ".url") then
      io.stderr:write("error: No such remote: '" .. name .. "'\n")
      return 2
    end
    for _, key in ipairs { "url", "fetch", "push", "uploadpack", "receivepack" } do
      config.unsetConfigValue(cfgPath, "remote." .. name .. "." .. key, true)
    end
    -- The tracking refs the remote owned go with it, and so does any
    -- branch's record of following it.
    local store = repository.refs(repo)
    for _, r in ipairs(refs.allRefs(store, "refs/remotes/" .. name .. "/")) do
      refs.deleteRef(store, r.name, { noDeref = true })
    end
    local branches = {}
    for _, e in ipairs(config.withPrefix(repo.cfg, "branch")) do
      if str.endsWith(str.lower(e.key), ".remote") and e.value == name then
        branches[#branches + 1] = e.key:sub(#"branch." + 1, #e.key - #".remote")
      end
    end
    for _, b in ipairs(branches) do
      config.unsetConfigValue(cfgPath, "branch." .. b .. ".remote", true)
      config.unsetConfigValue(cfgPath, "branch." .. b .. ".merge", true)
    end
  elseif verb == "get-url" then
    failIf(#rest ~= 2, o.use)
    local url = config.get(repo.cfg, "remote." .. rest[2] .. ".url")
    if #url == 0 then
      io.stderr:write("error: No such remote '" .. rest[2] .. "'\n")
      return 2
    end
    util.echo(url)
  elseif verb == "set-url" then
    failIf(#rest ~= 3, o.use)
    if not config.has(repo.cfg, "remote." .. rest[2] .. ".url") then
      io.stderr:write("error: No such remote '" .. rest[2] .. "'\n")
      return 2
    end
    config.setConfigValue(cfgPath, "remote." .. rest[2] .. ".url", rest[3])
  elseif cut[verb] then
    fail("gittle remote " .. verb .. " is out of scope for v1 (docs/11)")
  else
    fail("unknown subcommand: " .. verb .. "\n" .. o.use)
  end
  return 0
end

return M
