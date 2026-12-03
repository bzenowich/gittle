-- Print lua-language-server's check.json as `file:line: [code] message`
-- lines; exit 1 if there were any.
local f = io.open(arg[1] .. "/check.json")
if not f then print("no problems"); os.exit(0) end
local s = f:read("*a"); f:close()
local n = 0
for file, body in s:gmatch('"file://([^"]+)"%s*:%s*(%b[])') do
  for diag in body:gmatch("%b{}") do
    if diag:match('"code"') then
      local code = diag:match('"code"%s*:%s*"([^"]+)"') or "?"
      local msg = diag:match('"message"%s*:%s*"(.-[^\\])"') or "?"
      local line = diag:match('"start"%s*:%s*(%b{})')
      line = line and line:match('"line"%s*:%s*(%d+)') or "-1"
      print(string.format("%s:%d: [%s] %s", (file:gsub("^.*/lua/", "")), tonumber(line) + 1,
        code, (msg:gsub("\\n", " "))))
      n = n + 1
    end
  end
end
os.exit(n == 0 and 0 or 1)
