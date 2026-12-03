-- Talking to a remote: the framing, the URL, the child process, the protocol.
--
-- **One transport** (R4): every remote is a program with a pipe on each
-- end.  `ssh://host/path` runs `ssh host "git-upload-pack '/path'"`; a local
-- path runs `git-upload-pack /path` directly -- git's own arrangement
-- (`connect.c:git_connect`), so `clone file:///…` exercises every line of
-- the protocol with no server.  `git://` and `http(s)://` are refused.
--
-- **One protocol version, v0.**  `GIT_PROTOCOL` is unset, so the server
-- opens by stating every ref (capabilities after a NUL on the first line);
-- fetch sends `want` lines carrying the capabilities, `have` lines and
-- `done`, and gets `ACK`/`NAK` then the pack down side band 1; push sends
-- `<old> <new> <ref>` lines and a pack, and reads `unpack ok` and `ok`/`ng`
-- per ref.  Negotiation is one round of up to `haveLimit` haves.
-- `src/transport.nim` has the long-form reasoning; references are
-- `Documentation/gitprotocol-pack.adoc`, `gitprotocol-common.adoc`,
-- `pkt-line.c`, `fetch-pack.c`, `send-pack.c`.
--
-- **pkt-line**: four hex digits giving the total length including
-- themselves, then the payload; `0000` is the flush-pkt; 1..3 are v2-only
-- and refused; at most 65516 bytes of payload.
--
-- Lua shape: a `Conn` is a table holding the child's pid and two raw pipe
-- descriptors.  Reads are buffered here -- 64 KiB `read(2)`s into a Lua
-- string and a cursor -- rather than a syscall per packet; writes are
-- collected as pieces and sent at each flush point.  A packet is returned
-- as its payload string, the flush-pkt as nil.

local sys, util, oidm, str = require "sys", require "util", require "oid", require "str"

local byte, sub, find, concat = string.byte, string.sub, string.find, table.concat
local fail, failIf = util.fail, util.failIf

local M = {}

local agent = "gittle/0.1.0"

---How many commits one negotiation round offers.
M.haveLimit = 256

local MAX_PAYLOAD = 65516 -- LARGE_PACKET_MAX (65520) less the header

---@class RemoteRef
---@field oid Oid
---@field name string
---@field symTarget string  HEAD's branch, from the `symref=` capability
---@field peeled Oid        an annotated tag's commit, from its `^{}` line

---@class Conn
---@field pid integer
---@field toFd integer?      write end, to the child's stdin
---@field fromFd integer?    read end, from the child's stdout
---@field rbuf string        bytes read and not yet consumed start at `rpos`
---@field rpos integer
---@field wbuf string[]      pieces waiting for the next flush
---@field caps table<string, string>
---@field adverts RemoteRef[]  every ref the server has; see `handshake`
---@field url string
---@field done boolean

-- -- reading -------------------------------------------------------------------

---Exactly `n` bytes from the remote.  A packet split across reads is not
---an error -- treating it as one makes a transport that works on a fast
---link and not a slow one.
---@param c Conn
---@param n integer
---@return string
local function readExactly(c, n)
  local buf, pos = c.rbuf, c.rpos
  local avail = #buf - pos + 1
  if avail >= n then
    c.rpos = pos + n
    return sub(buf, pos, pos + n - 1)
  end
  local parts, got = { sub(buf, pos) }, avail
  while true do
    local s = sys.read(c.fromFd, 65536)
    if not s or s == "" then
      c.rbuf, c.rpos = "", 1
      fail("the remote end hung up unexpectedly")
    end
    ---@cast s string
    if got + #s >= n then
      local need = n - got
      parts[#parts + 1] = sub(s, 1, need)
      c.rbuf, c.rpos = s, need + 1
      return concat(parts)
    end
    parts[#parts + 1] = s
    got = got + #s
  end
end

---One packet's payload, or nil for the flush-pkt.
---@param c Conn
---@return string?
local function readPkt(c)
  local head = readExactly(c, 4)
  failIf(not find(head, "^%x%x%x%x$"),
         "protocol error: bad line length character: " .. head)
  local n = tonumber(head, 16) --[[@as integer]]
  if n == 0 then return nil end
  failIf(n < 4, "protocol error: bad line length " .. n)
  failIf(n - 4 > MAX_PAYLOAD, "protocol error: line too long (" .. n .. ")")
  return readExactly(c, n - 4)
end

---A data packet with its trailing newline removed (`packet_read_line`).
---@param c Conn
---@return string?
local function readPktLine(c)
  local p = readPkt(c)
  if p and byte(p, -1) == 10 then p = sub(p, 1, -2) end
  return p
end

-- -- writing -------------------------------------------------------------------

---The four hex digits of a packet length.
local function pktHeader(n) return string.format("%04x", n) end

---Queue one data packet, splitting a payload over the maximum.
---@param c Conn
local function writePkt(c, data)
  local w = c.wbuf
  local at, len = 1, #data
  while at <= len do
    local n = math.min(MAX_PAYLOAD, len - at + 1)
    w[#w + 1] = pktHeader(n + 4)
    w[#w + 1] = sub(data, at, at + n - 1)
    at = at + n
  end
  if len == 0 then w[#w + 1] = "0004" end
end

---A textual packet; git terminates these with a newline and some servers
---require it.
local function writePktLine(c, line) writePkt(c, line .. "\n") end

---Queue the flush-pkt.
local function writeFlush(c) c.wbuf[#c.wbuf + 1] = "0000" end

---Send everything queued.
---@param c Conn
local function flush(c)
  if #c.wbuf == 0 then return end
  local s = concat(c.wbuf)
  c.wbuf = {}
  failIf(not c.toFd or not sys.write(c.toFd, s), "the remote end hung up unexpectedly")
end

-- -- the side band ---------------------------------------------------------------
--
-- The pack is multiplexed with the server's progress: each packet's first
-- byte is a channel -- 1 pack data, 2 progress for the terminal, 3 a fatal
-- error.

---One side-band packet, dispatched by its first byte.  Progress is shown
---as `remote: <line>`, without the carriage-return redrawing
---(`sideband.c:demultiplex_sideband`, minus the terminal handling).
local function sidebandPacket(p, sink, quiet)
  failIf(#p == 0, "protocol error: empty side-band packet")
  local band = byte(p, 1)
  local body = sub(p, 2)
  if band == 1 then
    sink(body)
  elseif band == 2 then
    if not quiet then
      for _, line in ipairs(str.split(body, "\n")) do
        if #line > 0 then io.stderr:write("remote: ", (line:gsub("\r+$", "")), "\n") end
      end
    end
  elseif band == 3 then
    fail("remote error: " .. str.strip(body))
  else
    fail("protocol error: unknown side band " .. band)
  end
end

---Read side-band-64k packets until the flush that ends the section.
---@param c Conn
local function demuxSideband(c, sink, quiet)
  while true do
    local p = readPkt(c)
    if not p then return end
    sidebandPacket(p, sink, quiet)
  end
end

-- -- URLs ------------------------------------------------------------------------

---@class RemoteUrl
---@field kind "local"|"ssh"|"unsupported"
---@field host string  `user@host` whole, as ssh is given it
---@field port string
---@field path string
---@field scheme string  only for the unsupported ones, to name it in the error

---Where the host part of `s` (from `start`) stops being bracketed: the `]`
---closing a `[` that opens it -- or follows the first `@[` anywhere in `s`,
---so `user@[::1]` counts -- else `start` (`connect.c:host_end`).  Colons
---inside the brackets are the host's, not separators.
---@param s string
---@param start integer
---@return integer
local function hostEnd(s, start)
  local at = find(s, "@[", start, true)
  local open = at and at + 1 or start
  if byte(s, open) == 91 then -- '['
    local close = find(s, "]", open + 1, true)
    if close then return close end
  end
  return start
end

---`strtol` took all of `s` and it fits in 16 bits: what
---`connect.c:get_host_and_port` and `get_port` ask.  Leading blanks and a
---sign are `strtol`'s, so `+22` is a port as far as git is concerned.
---@param s string
local function isPort(s)
  local sign, digits = s:match("^[ \t\n\v\f\r]*([+-]?)(%d+)$")
  if not digits then return false end
  local n = tonumber(digits) --[[@as number]]
  return n < 65536 and (n == 0 or sign ~= "-")
end

---`connect.c:get_host_and_port`, then `get_port`.  A bracketed host loses its
---brackets and a port is looked for only *after* the `]`; whatever else
---follows the bracket is dropped, as git drops it.  An unbracketed one is
---split at its first colon when a valid port follows, and loses a bare
---trailing colon.  Failing both, a `host:port` *inside* the brackets is
---split too, so `[host:22]:repo` is port 22.
---@param hp string
---@return string host, string port
local function splitHostPort(hp)
  local h, tail, port = hp, hp, ""
  local close = hostEnd(hp, 1)
  local bracketed = close > 1
  if bracketed then
    local at = find(hp, "@[", 1, true)
    local open = at and at + 1 or 1
    tail = sub(hp, close + 1)
    h = sub(hp, 1, open - 1) .. sub(hp, open + 1, close - 1)
  end
  local colon = find(tail, ":", 1, true)
  if colon then
    if isPort(sub(tail, colon + 1)) then
      port = sub(tail, colon + 1)
      if not bracketed then h = sub(h, 1, colon - 1) end
    elseif colon == #tail and not bracketed then
      h = sub(h, 1, colon - 1)
    end
  end
  if port == "" then
    local c = find(h, ":", 1, true)
    if c and isPort(sub(h, c + 1)) then port, h = sub(h, c + 1), sub(h, 1, c - 1) end
  end
  return h, port
end

---The forms git accepts for an ssh-or-local remote, and the ones it accepts
---that gittle does not: `connect.c:parse_connect_url`.  The scp-like
---`host:path` is recognised only when a colon comes before any slash
---(`url.c:url_is_local_not_ssh`).  That colon may be inside an IPv6
---literal, as in `[::1]:repo`, so in both forms the separator is looked for
---only after a bracketed host (`hostEnd`).
---@param url string
---@return RemoteUrl
local function parseUrl(url)
  local u = { kind = "local", host = "", port = "", path = "", scheme = "" }
  for _, scheme in ipairs { "git://", "http://", "https://", "ftp://", "ftps://" } do
    if str.startsWith(url, scheme) then
      u.kind, u.scheme = "unsupported", sub(scheme, 1, -4)
      return u
    end
  end
  if str.startsWith(url, "file://") then
    u.path = sub(url, 8)
    return u
  end
  local start, sepChar = 1, ":"
  if str.startsWith(url, "ssh://") then
    start, sepChar = 7, "/"
  else
    local colon = find(url, ":", 1, true)
    local slash = find(url, "/", 1, true)
    if not colon or colon == 1 or (slash and slash < colon) then
      u.path = url
      return u
    end
  end
  local sep = find(url, sepChar, hostEnd(url, start), true)
  failIf(not sep, "no path in remote '" .. url .. "'")
  ---@cast sep integer
  u.kind = "ssh"
  u.host, u.port = splitHostPort(sub(url, start, sep - 1))
  u.path = sub(url, sepChar == ":" and sep + 1 or sep)
  -- `ssh://host/~user/repo`: the character before the `~` is syntax, not
  -- path.  git tests the second character whatever the first, in both forms.
  if byte(u.path, 2) == 126 then u.path = sub(u.path, 2) end -- '~'
  return u
end

---Single-quote for the remote's shell, as `sq_quote` does.
local function sqQuote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

-- -- the connection ----------------------------------------------------------------

---Start `program` (`git-upload-pack` or `git-receive-pack`) on the far end.
---`GIT_PROTOCOL` is removed from the environment: it is how a client asks
---for v2, and this process may have been started by a git that set it.
---stderr is inherited, so the remote's messages reach the user.
---@param url string
---@param program string
---@return Conn
function M.connect(url, program)
  local u = parseUrl(url)
  if u.kind == "unsupported" then
    fail("gittle speaks ssh and local paths only, so '" .. u.scheme ..
         "' cannot be reached: " .. url)
  elseif u.kind == "local" then
    failIf(#u.path == 0, "no path in remote '" .. url .. "'")
  else
    failIf(#u.host == 0, "no host in remote '" .. url .. "'")
  end
  sys.setenv("GIT_PROTOCOL", nil)
  local argv
  if u.kind == "local" then
    argv = { program, u.path }
  else
    argv = { "ssh" }
    if #u.port > 0 then argv[#argv + 1] = "-p"; argv[#argv + 1] = u.port end
    argv[#argv + 1] = u.host
    argv[#argv + 1] = program .. " " .. sqQuote(u.path)
  end
  local pid, toFd, fromFd, err = sys.spawn(argv, { stdin = true, stdout = true, path = true })
  -- The Nim build forks and its child says this when `execvp` fails, then
  -- exits 127; the parent goes on to read end-of-file and says it could not
  -- read from the remote.  `posix_spawn` reports the failure here instead,
  -- so say the same thing here, and let the read fail the same way.
  if pid == -1 then
    io.stderr:write("gittle: cannot run ", argv[1], ": ", sys.strerror(err), "\n")
  end
  -- From here a hang-up is a write error, not a fatal signal; `finish`
  -- restores the default.  The child was forked first and keeps it.
  sys.ignoreSigpipe(true)
  return { pid = pid, toFd = toFd, fromFd = fromFd, rbuf = "", rpos = 1, wbuf = {},
           caps = {}, adverts = {}, url = url, done = false }
end

---Say goodbye (a flush-pkt: an `upload-pack` waiting for wants treats EOF
---as a crash, `transport.c:disconnect_git`), close the pipes, reap the child.
---Safe to call twice.
---@param c Conn
function M.finish(c)
  if c.done then return end
  c.done = true
  if c.toFd then
    c.wbuf = { "0000" }
    pcall(flush, c)
    sys.close(c.toFd)
    c.toFd = nil
  end
  if c.fromFd then sys.close(c.fromFd); c.fromFd = nil end
  sys.wait(c.pid)
  sys.ignoreSigpipe(false)
end

-- -- the handshake: the whole ref advertisement -------------------------------------

---`<oid> <name>`; v0 has no per-ref attributes.
---@return RemoteRef
local function parseAdvertisedRef(line)
  local parts = str.split(line, " ")
  failIf(#parts < 2, "protocol error: bad ref line: " .. line)
  return { oid = oidm.parse(parts[1]), name = parts[2], symTarget = "", peeled = oidm.null }
end

---Read the advertisement the server sends unprompted, filling `c.adverts`
---and `c.caps`.  Capabilities hang off the first line after a NUL;
---`symref=HEAD:refs/heads/main` is attached to the named ref as `symTarget`;
---a tag's `<tag>^{}` line becomes its `peeled`; an empty repository's
---`capabilities^{}` pseudo-ref is dropped, so it yields no adverts at all.
---@param c Conn
function M.handshake(c)
  local symrefs = {}
  local first = true
  while true do
    local ok, p = util.catch(readPktLine, c)
    if not ok then
      -- Nothing came back: over ssh, a bad host, key or path, which ssh has
      -- already explained on stderr.  git's wording (`connect.c`).
      if first then
        fail("could not read from the remote repository '" .. c.url ..
             "': check the access rights, and that the repository is there")
      end
      fail(p)
    end
    if not p then break end
    local line = p
    local skip = false
    if first then
      first = false
      failIf(str.startsWith(line, "version "),
             "the remote answered protocol '" .. sub(line, 9) ..
             "' and gittle speaks v0 only: " .. c.url)
      local nul = find(line, "\0", 1, true)
      if nul then
        for _, cap in ipairs(str.split(sub(line, nul + 1), " ")) do
          if #cap > 0 then
            if str.startsWith(cap, "symref=") then symrefs[#symrefs + 1] = sub(cap, 8) end
            local eq = find(cap, "=", 1, true)
            if eq and eq > 1 then c.caps[sub(cap, 1, eq - 1)] = sub(cap, eq + 1)
            else c.caps[cap] = "" end
          end
        end
        line = sub(line, 1, nul - 1)
      end
      skip = str.endsWith(line, " capabilities^{}")
    end
    if skip then
      -- the empty repository's pseudo-ref
    elseif str.endsWith(line, "^{}") then
      local r = parseAdvertisedRef(line)
      local bare = sub(r.name, 1, -4)
      for i = #c.adverts, 1, -1 do
        if c.adverts[i].name == bare then c.adverts[i].peeled = r.oid; break end
      end
    else
      c.adverts[#c.adverts + 1] = parseAdvertisedRef(line)
    end
  end
  for _, spec in ipairs(symrefs) do
    local colon = find(spec, ":", 1, true)
    if colon and colon > 1 then
      local name, target = sub(spec, 1, colon - 1), sub(spec, colon + 1)
      for _, r in ipairs(c.adverts) do
        if r.name == name then r.symTarget = target end
      end
    end
  end
  -- SHA-1 only (plan.md decision 5); an old server without the capability
  -- is sha1 by definition.
  local fmt = c.caps["object-format"] or "sha1"
  failIf(fmt ~= "sha1", "the remote's object format is '" .. fmt ..
         "' and gittle implements SHA-1 only: " .. c.url)
end

-- -- fetch ---------------------------------------------------------------------------

---Ask for everything reachable from `wants` and not from `haves`, and hand
---the packfile to `sink(data)` as it arrives.  Capabilities ride on the
---first `want`, each only if the server advertised it.  `includeTag` asks
---for annotated tags pointing into the history being sent.
---@param c Conn
---@param wants Oid[]
---@param haves Oid[]
---@param thin boolean
---@param includeTag boolean
---@param quiet boolean
---@param sink fun(data: string)
function M.fetchPack(c, wants, haves, thin, includeTag, quiet, sink)
  failIf(#wants == 0, "nothing to fetch")
  local caps = "side-band-64k ofs-delta agent=" .. agent
  if thin and c.caps["thin-pack"] then caps = "thin-pack " .. caps end
  if includeTag and c.caps["include-tag"] then caps = "include-tag " .. caps end
  if quiet and c.caps["no-progress"] then caps = "no-progress " .. caps end
  writePktLine(c, "want " .. oidm.hex(wants[1]) .. " " .. caps)
  for i = 2, #wants do writePktLine(c, "want " .. oidm.hex(wants[i])) end
  writeFlush(c)
  -- Without `multi_ack` the server stops reading at the first common
  -- commit, so the offer has to fit a pipe buffer unread.
  for _, h in ipairs(haves) do writePktLine(c, "have " .. oidm.hex(h)) end
  writePktLine(c, "done")
  flush(c)
  -- Any number of `ACK <oid>` / `NAK`, then -- with no marker -- side-band
  -- data, so the first packet that is neither is already the pack.
  while true do
    local p = readPkt(c)
    failIf(not p, "protocol error: no packfile after 'done'")
    ---@cast p string
    local line = str.strip(p, "\n")
    if not (line == "NAK" or str.startsWith(line, "ACK ")) then
      sidebandPacket(p, sink, quiet)
      break
    end
  end
  demuxSideband(c, sink, quiet)
end

-- -- push ----------------------------------------------------------------------------

---@class PushCommand
---@field name string
---@field oldOid Oid
---@field newOid Oid

---@class PushResult
---@field name string
---@field ok boolean
---@field reason string

---`<old> <new> <ref>` for every ref to move, then the pack, then the
---server's verdict on each.  `side-band-64k` is deliberately not asked for:
---progress already reaches the terminal down the child's own stderr.
---@param c Conn
---@param commands PushCommand[]
---@param pack string
---@param quiet boolean
---@return PushResult[]
function M.sendPack(c, commands, pack, quiet)
  local caps = "report-status ofs-delta agent=" .. agent
  if quiet and c.caps["quiet"] then caps = "quiet " .. caps end
  for i, cmd in ipairs(commands) do
    local line = oidm.hex(cmd.oldOid) .. " " .. oidm.hex(cmd.newOid) .. " " .. cmd.name
    if i == 1 then line = line .. "\0" .. caps end
    writePkt(c, line .. "\n")
  end
  writeFlush(c)
  flush(c)
  -- Deletions alone need no objects.
  if #pack > 0 then
    failIf(not sys.write(c.toFd, pack), "the remote end hung up unexpectedly")
  end

  local results = {}
  if not c.caps["report-status"] then return results end
  local unpack = readPktLine(c)
  failIf(not unpack or not str.startsWith(unpack, "unpack "),
         "protocol error: no unpack status from the remote")
  failIf(unpack ~= "unpack ok", "remote " .. tostring(unpack))
  while true do
    local p = readPktLine(c)
    if not p then break end
    local sp = find(p, " ", 1, true)
    failIf(not sp, "protocol error: bad status line: " .. p)
    ---@cast sp integer
    local verb, rest = sub(p, 1, sp - 1), sub(p, sp + 1)
    if verb == "ok" then
      results[#results + 1] = { name = rest, ok = true, reason = "" }
    elseif verb == "ng" then
      local sp2 = find(rest, " ", 1, true)
      if not sp2 then
        results[#results + 1] = { name = rest, ok = false, reason = "" }
      else
        results[#results + 1] = { name = sub(rest, 1, sp2 - 1), ok = false,
                                  reason = sub(rest, sp2 + 1) }
      end
    end
  end
  return results
end

return M
