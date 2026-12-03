-- `config` -- read and write configuration.
--
-- In scope (docs/11): the `list`, `get`, `set` and `unset` subcommands;
-- `--local`, `--global`, `--file`; `--all`.
--
-- ## Scopes
--
-- git merges system, global, the repository's file, per-worktree and `-c`,
-- later ones winning.  `--system` is out of scope (no install prefix), so
-- gittle merges global, local, worktree and `-c`.  Reading with no scope uses
-- that merged view; *writing* always needs exactly one file and defaults to
-- the repository's, so `set` can never touch `~/.gitconfig` by accident.
--
-- ## Exit status
--
-- `get` exits 1 when the key is not set, and `set`/`unset` exit 5 when they
-- refuse to guess which of several values is meant.  Both match git.
--
-- ## The older spelling
--
-- Before 2.46 there were no subcommands: `config <key>` read, `config <key>
-- <value>` wrote, and `--get`, `--get-all`, `-l`, `--unset` and
-- `--unset-all` were the verbs (`builtin/config.c:cmd_config_actions`).  Each
-- is one of the four subcommands under another name, translated here.  A key
-- always has a dot in it, so `config list` cannot be a key.

local cli, config, path, util = require "cli", require "config", require "path", require "util"

local fail, failIf, echo = util.fail, util.failIf, util.echo

local M = {}

---@alias ConfigScope "default"|"local"|"global"|"file"

---The file a `set` or `unset` edits under this scope.
---@param c Ctx
---@param scope ConfigScope
---@param file string
---@return string
local function writeTarget(c, scope, file)
  if scope == "file" then return file end
  if scope == "global" then return config.globalConfigPath() end
  return path.join(cli.repo(c).commonDir, "config")
end

---The configuration a `get` or `list` reads under this scope.
---@param c Ctx
---@param scope ConfigScope
---@param file string
---@return Config
local function readConfigFor(c, scope, file)
  if scope == "file" then return config.loadConfig(file) end
  if scope == "global" then return config.loadConfig(config.globalConfigPath()) end
  if scope == "local" then return config.loadConfig(path.join(cli.repo(c).commonDir, "config")) end
  return cli.repo(c).cfg     -- already merged, including any -c overrides
end

local synopsis = "list [--local | --global | --file <file>]\nget [--all] [<scope>] <key>\nset [<scope>] <key> <value>\nunset [--all] [<scope>] <key>"
local options = {
  cli.opt { "--local", help = "the repository's own file" },
  cli.opt { "--global", help = "the user's file" },
  cli.opt { "-f|--file", "value", arg = "<file>", help = "a named file" },
  cli.opt { "--all", help = "every value of a multi-valued key" },
  -- The pre-2.46 verbs.  No help: the usage text teaches the subcommands.
  cli.opt { "-l|--list" }, cli.opt { "--get" }, cli.opt { "--get-all" }, cli.opt { "--unset" },
  cli.opt { "--unset-all" },
}

local subcommands = { list = true, get = true, set = true, unset = true }

---Entry point: parse the scope options, then the sub-verb.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdConfig(c, args)
  local o = cli.parse(options, args, "config", synopsis)
  ---@type ConfigScope
  local scope = "default"
  local file = ""
  local all = o:has("all")
  local legacy = ""
  for k, v in o:occurrences() do    -- the last scope given wins
    if k == "local" then scope = "local"
    elseif k == "global" then scope = "global"
    elseif k == "file" then scope = "file"; file = v
    -- The older spelling, translated into the subcommand it means.
    elseif k == "list" then legacy = "list"
    elseif k == "get" then legacy = "get"
    elseif k == "get-all" then legacy = "get"; all = true
    elseif k == "unset" then legacy = "unset"
    elseif k == "unset-all" then legacy = "unset"; all = true
    end
  end
  local rest = { unpack(o.args) }
  if legacy ~= "" then table.insert(rest, 1, legacy)
  elseif (#rest == 1 or #rest == 2) and not subcommands[rest[1]] then
    table.insert(rest, 1, #rest == 1 and "get" or "set")
  end
  failIf(#rest == 0, o.use)
  local sub = rest[1]
  local rem = { unpack(rest, 2) }

  if sub == "list" then
    failIf(#rem ~= 0, o.use)
    for _, e in ipairs(readConfigFor(c, scope, file).entries) do
      -- A variable written with no `=` is an implicit true, listed as a bare
      -- key: "present" is not "set to the string true".
      if e.isBool then echo(e.key) else echo(e.key .. "=" .. e.value) end
    end
    return 0

  elseif sub == "get" then
    failIf(#rem ~= 1, o.use)
    local cfg = readConfigFor(c, scope, file)
    local key = rem[1]:lower()
    local values = {}
    for _, e in ipairs(cfg.entries) do
      if e.key:lower() == key then values[#values + 1] = e.value end
    end
    if #values == 0 then return 1 end    -- unset: the script's "no"
    if all then
      for _, v in ipairs(values) do echo(v) end
    else
      echo(values[#values])              -- last one wins, as everywhere else
    end
    return 0

  elseif sub == "set" then
    failIf(#rem ~= 2, o.use)
    local ok, msg = util.catch(config.setConfigValue, writeTarget(c, scope, file), rem[1], rem[2])
    if not ok then
      -- The same exit 5 as `unset` below, for the same refusal to guess.
      io.stderr:write("warning: ", msg, "\n")
      return 5
    end
    return 0

  elseif sub == "unset" then
    failIf(#rem ~= 1, o.use)
    local ok, removed = util.catch(config.unsetConfigValue, writeTarget(c, scope, file), rem[1], all)
    if not ok then
      -- git warns and exits 5 rather than failing outright, so a script can
      -- tell "refused to guess" apart from "no such key".
      io.stderr:write("warning: ", removed, "\n")
      return 5
    end
    return removed > 0 and 0 or 5
  end
  fail("unknown subcommand '" .. sub .. "'\n" .. o.use)
  return 128
end

return M
