-- Profile one gittle command with LuaJIT's sampling profiler:
--   luajit tools/prof.lua <jp-options> <outfile> <gittle args...>
-- e.g. luajit tools/prof.lua Fl2 /tmp/p.txt log -p -n 100
-- `main` leaves through os.exit, so the profiler is stopped (and its report
-- written) from a wrapped exit rather than at the end of the chunk.
local dir = arg[0]:match("^(.*)/tools/[^/]*$") or "."
package.path = dir .. "/src/?.lua;" .. package.path
local opts, out = arg[1], arg[2]
local args = {}
for i = 3, #arg do args[#args + 1] = arg[i] end
local prof = require "jit.p"
local exit = os.exit
---@diagnostic disable-next-line: duplicate-set-field
os.exit = function(...) prof.stop(); io.stdout:flush(); exit(...) end
prof.start(opts, out)
require("gittle").main("gittle", args)
