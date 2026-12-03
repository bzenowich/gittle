-- Hooks, and the editor.
--
-- Exactly two hooks fire, `pre-commit` and `commit-msg`, and
-- `commit --no-verify` bypasses both; a hook that never fires is safer than
-- one that fires at the wrong moment.  A hook is an executable file in
-- `$GIT_DIR/hooks/` (or `core.hooksPath`, honoured because a repository that
-- sets it would otherwise look like its hooks passed; a relative one is read
-- against the top of the working tree, where git has chdir'd before
-- `hook.c:find_hook` `access`es it, so `.git/hooks` means `<top>/.git/hooks`,
-- and the hook runs from there too).  Non-zero exit aborts;
-- stdio is inherited, because a hook that says why it refused is the point.
--
-- Hooks are run by fork/exec with an argument vector, never through a shell,
-- so a path with a space is not a quoting bug.  The editor is the one place
-- a shell is correct: `core.editor` is documented to be a command line
-- (`editor.c:git_editor`).
--
-- Lua: `sys.spawn` has no environment argument, so the two variables a hook
-- gets are set in this process around the spawn and restored after -- the
-- child sees exactly what Nim's `putEnv` in the child gave it.

local sys, path, config, util = require "sys", require "path", require "config", require "util"

local M = {}

---The hook's file, or "" if there is nothing executable there.  `top` is
---what a relative `core.hooksPath` is read against.
local function hookPath(cfg, gitDir, top, name)
  local dir = path.join(gitDir, "hooks")
  if config.has(cfg, "core.hooksPath") then
    dir = config.get(cfg, "core.hooksPath")
    if dir:sub(1, 2) == "~/" then dir = path.join(path.home(), dir:sub(3)) end  -- git_config_pathname
    if not path.isAbsolute(dir) then dir = path.join(top, dir) end
  end
  local p = path.join(dir, name)
  if sys.fileExists(p) and sys.isExecutable(p) then return p end
  return ""
end

---Fork, exec, wait, with `env` ({{name, value}...}) set for the child, in
---`dir` if one is given.  The exit status, or 128 + the signal.
---@return integer
local function runCommand(argv, env, dir)
  local saved = {}
  for i, kv in ipairs(env) do
    saved[i] = os.getenv(kv[1])
    sys.setenv(kv[1], kv[2])
  end
  local ok, res = pcall(sys.run, argv, { dir = dir })
  for i, kv in ipairs(env) do sys.setenv(kv[1], saved[i]) end
  if not ok then error(res, 0) end
  return res
end

---Run a hook if it exists; a missing hook is a pass.  `GIT_INDEX_FILE`
---points the hook at the index about to be committed, which under
---`commit -a` is not the one on disk.  It runs at the top of `workTree` (or
---in `gitDir` when there is none), where git runs it.
---@param cfg Config
---@param gitDir string
---@param workTree string
---@param indexFile string
---@param name string
---@param ... string
---@return integer
function M.runHook(cfg, gitDir, workTree, indexFile, name, ...)
  local top = workTree ~= "" and workTree or gitDir
  local p = hookPath(cfg, gitDir, top, name)
  if p == "" then return 0 end
  local argv = { p, ... }
  return runCommand(argv, { { "GIT_DIR", gitDir }, { "GIT_INDEX_FILE", indexFile } }, top)
end

---`GIT_EDITOR`, `core.editor`, `VISUAL`, `EDITOR`, then `vi`.
local function editorCommand(cfg)
  for _, c in ipairs({ os.getenv("GIT_EDITOR") or "", config.get(cfg, "core.editor"),
                       os.getenv("VISUAL") or "", os.getenv("EDITOR") or "" }) do
    if c ~= "" then return c end
  end
  return "vi"
end

---Open `file` for editing and wait.  Through `sh -c` because the editor is
---a command line; the file is a positional argument, never interpolated.
---@param cfg Config
---@param file string
function M.launchEditor(cfg, file)
  local editor = editorCommand(cfg)
  util.failIf(editor == ":" or editor == "", "no editor is configured")
  local code = runCommand({ "/bin/sh", "-c", editor .. ' "$@"', editor, file }, {})
  util.failIf(code ~= 0, "there was a problem with the editor '" .. editor .. "'")
end

return M
