-- `gc` -- housekeeping, with the packing done by the server.
--
-- `gittle gc [--full] [-q]`.  Everything else git's `gc` takes
-- (`--prune=<date>`, `--auto`, `--aggressive`, `--cruft`, ...) is refused.
--
-- Why a fetch, and not a packer: R2 says gittle never searches for a delta,
-- so it cannot repack -- a pack it wrote itself would hold every object at
-- full size.  But the remote always runs full git, and **the haves of a
-- fetch do not have to be honest**: offer only the commits whose objects
-- already sit in the pack worth keeping, and the server's `pack-objects`
-- sends everything newer -- including what is here loose or in small packs
-- -- deltified the way git would.  So `gc` calls the fetch engine
-- (`remotes.receivePack`) with wants and haves of its own choosing, and no
-- ref moves at all (docs/minimize.md §3.4; src/cmd/gc.nim has the long form).
--
-- The wants are every advertised branch and tag whose object is already
-- here.  The haves come from a walk back from each want to the first commit
-- found in the **largest existing pack**; `--full` offers none and gets the
-- whole history, as a clone would.  The pack is asked for **non-thin**, so
-- it stands on its own and older packs can be shown redundant.
--
-- The one safety rule: a loose object, or a pack other than the new one and
-- the largest kept one, is deleted only when **every object in it exists in
-- a kept pack**.  Unpushed work stays loose; nothing unreachable is pruned;
-- `extensions.preciousObjects` skips the delete pass entirely; a `.keep`
-- file protects its pack; alternates are never touched.
--
-- It runs on its own at the end of a successful `push` once git's loose
-- object estimate (`objects/17` times 256) passes `gc.auto` (cmd/push.lua).

local cli, config, oid = require "cli", require "config", require "oid"
local packfile, path, remotes = require "packfile", require "path", require "remotes"
local repository, revwalk, str = require "repository", require "revwalk", require "str"
local sys, transport, util = require "sys", require "transport", require "util"
local worktrees = require "worktrees"

local sub = string.sub

local M = {}

---Every pack in this repository's own object directory, largest first --
---which is the one that is kept.
---@param repo Repository
---@return Pack[]
local function ownPacks(repo)
  local dir = path.join(repo.objDirs[1], "pack")
  local result, size = {}, {}
  local names, kinds = sys.listDir(dir)
  for i, n in ipairs(names) do
    if (kinds[i] == "file" or kinds[i] == "link") and str.endsWith(n, ".idx") then
      local p = packfile.openPack(path.join(dir, n))
      local st = sys.stat(p.packPath)
      size[p] = st and st.size or 0
      result[#result + 1] = p
    end
  end
  util.sortStable(result, function(a, b) return size[a] > size[b] end)
  return result
end

local synopsis = "[--full] [-q]"
local options = {
  cli.opt { "--full", help = "repack the whole history into one pack, as a clone would" },
  cli.opt { "-q|--quiet", help = "say nothing" },
  cli.opt { "--prune|--no-prune|--auto|--aggressive|--cruft|--keep-largest-pack|--force",
            "refused", help = "the server packs; gittle neither prunes nor repacks (docs/minimize.md §3.4)" },
}

---git's own guess at how many loose objects there are: the files in
---`objects/17`, times 256 (`builtin/gc.c:too_many_loose_objects`).
---@param repo Repository
---@return integer
function M.looseObjectEstimate(repo) return #sys.listDir(path.join(repo.objDirs[1], "17")) * 256 end

---The whole of `gc`: prune stale worktrees, fetch the pack the module
---comment describes from `remote`, then the delete pass under the safety
---rule.  `push` calls this too, when the estimate crosses `gc.auto`.
---@param c Ctx
---@param remote string
---@param full boolean
---@param quiet boolean
function M.gcRepository(c, remote, full, quiet)
  local repo = cli.repo(c)
  worktrees.pruneWorktrees(repo, false, false)
  local packs = ownPacks(repo)
  local largest = (not full and #packs > 0) and packs[1] or nil
  local rem = remotes.lookupRemote(repo, remote)
  local program = config.get(repo.cfg, "remote." .. rem.name .. ".uploadpack")
  local conn = transport.connect(rem.url, #program > 0 and program or "git-upload-pack")
  local kept = {}
  util.finally(function()
    transport.handshake(conn)
    -- Wants and haves.  A tip the walk from an earlier tip already passed is
    -- walked no further, and is still wanted.  `HEAD` would only repeat a
    -- branch, and anything else under `refs/` is not history worth packing.
    local wants, haves, stack, seen, wanted = {}, {}, {}, {}, {}
    for _, r in ipairs(conn.adverts) do
      if (str.startsWith(r.name, "refs/heads/") or str.startsWith(r.name, "refs/tags/"))
         and repository.hasObject(repo, r.oid) and not wanted[r.oid] then
        wanted[r.oid] = true
        wants[#wants + 1] = r.oid
        if largest then
          -- A tag of a tree or a blob has no history.
          local ok, c0 = util.catch(repository.peelTo, repo, r.oid, "commit")
          if ok then
            stack[#stack + 1] = c0
            while #stack > 0 do
              local o = stack[#stack]
              stack[#stack] = nil
              if not seen[o] then
                seen[o] = true
                if packfile.contains(largest, o) then haves[#haves + 1] = o
                else
                  for _, p in ipairs(revwalk.readCommit(repo, o).parents) do
                    stack[#stack + 1] = p
                  end
                end
              end
            end
          end
        end
      end
    end
    if largest then kept[#kept + 1] = largest end
    if #wants > 0 then
      local newPack = remotes.receivePack(repo, conn, wants, haves, false,
                                          quiet or not sys.isatty(2), false)
      if not oid.isNull(newPack) then
        kept[#kept + 1] = packfile.openPack(path.join(path.join(repo.objDirs[1], "pack"),
                                                      "pack-" .. oid.hex(newPack) .. ".idx"))
      end
    end
  end, function() transport.finish(conn) end)

  if config.getBool(repo.cfg, "extensions.preciousObjects", false) then return end
  ---Is the object in one of the packs being kept?
  local function covered(o)
    for _, k in ipairs(kept) do
      if packfile.contains(k, o) then return true end
    end
    return false
  end
  -- A kept pack is known by its *path*: a second `gc` with nothing new
  -- receives the very same file it made last time, installed over the old
  -- one, which must then not be found "covered" by itself and deleted.
  for _, p in ipairs(packs) do
    local base = sub(p.packPath, 1, -6)
    local isKept = sys.fileExists(base .. ".keep")
    for _, k in ipairs(kept) do
      if k.packPath == p.packPath then isKept = true end
    end
    if not isKept then
      local all = true
      for i = 0, p.nObjects - 1 do
        if not covered(packfile.oidAt(p, i)) then all = false; break end
      end
      if all then
        packfile.close(p)
        for _, ext in ipairs { ".pack", ".idx", ".rev", ".bitmap", ".mtimes", ".promisor" } do
          sys.unlink(base .. ext)
        end
      end
    end
  end
  -- The loose objects, in this repository's own object directory only, and
  -- then the fan-out directories that emptied: git's `prune` removes those
  -- too.
  local objDir = repo.objDirs[1]
  local names, kinds = sys.listDir(objDir)
  for i, d in ipairs(names) do
    if kinds[i] == "dir" and #d == 2 then
      local subdir = path.join(objDir, d)
      for _, f in ipairs((sys.listDir(subdir))) do
        local o = oid.tryParse(d .. f)
        if o and covered(o) then sys.unlink(path.join(subdir, f)) end
      end
      if #sys.listDir(subdir) == 0 then sys.rmdir(subdir) end
    end
  end
end

---Entry point: parse, then `gcRepository` against the default remote,
---exactly the one `fetch` with no argument would open.
---@param c Ctx
---@param args string[]
---@return integer
function M.cmdGc(c, args)
  local o = cli.parse(options, args, "gc", synopsis)
  M.gcRepository(c, remotes.defaultRemote(cli.repo(c)), o:has("full"), o:has("quiet"))
  return 0
end

return M
