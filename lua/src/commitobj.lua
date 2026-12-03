-- The commit object, and the commit message pipeline.
--
--     tree <40 hex>\n
--     parent <40 hex>\n         zero or more, in the order they were given
--     author <ident>\n
--     committer <ident>\n
--     <further headers>\n       gpgsig, encoding, mergetag -- read, never written
--     \n
--     <message bytes, verbatim>
--
-- R1 is the whole of this file: a commit is named by the hash of exactly
-- these bytes, so a message tidied slightly differently is a valid commit
-- with a different ID.  Compare IDs against git's, not text.
--
-- Message cleanup is `strbuf.c:strbuf_stripspace`, reproduced rather than
-- reinvented (src/commitobj.nim has the long form): *whitespace* mode when no
-- editor was involved, *strip* (also drop `#` lines) when one was
-- (`sequencer.c:get_cleanup_mode`).
--
-- Lua-specific: a Commit is a table with the Nim field names.  `parseMeta`
-- is an addition the Nim does not have -- the revision walk's three fields
-- (tree, parents, committer date) read without building identities or
-- copying the message, which is most of the cost of a walk over 80k commits.

local oid, util, str = require "oid", require "util", require "str"
local byte, sub, find, concat = string.byte, string.sub, string.find,
  table.concat
local failIf = util.failIf

local M = {}

---@class Commit
---@field tree Oid
---@field parents Oid[]
---@field author Ident         parsed; `authorLine` keeps the bytes as stored
---@field committer Ident
---@field authorLine string
---@field committerLine string
---@field headers string       every header line verbatim (gpgsig, mergetag, ...)
---@field message string

---`core.commentChar`'s default; configuring it is out of scope.
M.commentChar = "#"

local function ident() return require "ident" end

-- ---------------------------------------------------------------------------
-- Parsing
-- ---------------------------------------------------------------------------

---Read a commit object.  Headers run to the first blank line; continuation
---lines (leading space, as `gpgsig` uses) are skipped, not read as headers.
---@param data string
---@return Commit
function M.parseCommit(data)
  local id = ident()
  local c = { tree = oid.null, parents = {}, authorLine = "", committerLine = "",
              headers = "", message = "" }
  c.author, c.committer = id.newIdent(), id.newIdent()
  local i, n = 1, #data
  local headerEnd = 1        -- 1-based start of the last line examined
  local sawTree = false
  while i <= n do
    headerEnd = i
    local eol = find(data, "\n", i, true)
    local line = eol and sub(data, i, eol - 1) or sub(data, i)
    if line == "" then
      i = eol + 1
      break
    end
    if byte(line, 1) ~= 32 then
      local sp = find(line, " ", 1, true)
      if sp and sp > 1 then
        local name, value = sub(line, 1, sp - 1), sub(line, sp + 1)
        if name == "tree" then
          c.tree = oid.parse(value); sawTree = true
        elseif name == "parent" then
          c.parents[#c.parents + 1] = oid.parse(value)
        elseif name == "author" then
          c.authorLine = value; c.author = id.parseIdentLine(value)
        elseif name == "committer" then
          c.committerLine = value; c.committer = id.parseIdentLine(value)
        end
      end
    end
    if not eol then i = n + 1; break end
    i = eol + 1
  end
  failIf(not sawTree, "invalid commit object: no tree header")
  -- As the Nim does: `headers` stops before the last line examined, which
  -- is the blank separator in every well-formed commit.
  c.headers = sub(data, 1, headerEnd - 1)
  c.message = sub(data, i)
  return c
end

---The committer timestamp from an ident line's value, read the way
---`ident.parseIdentLine` reads it: the first whitespace-separated token after
---the `>`, if it is all digits, else 0.
local function identDate(line)
  local lt = find(line, "<", 1, true)
  local gt = lt and find(line, ">", lt + 1, true)
  if not gt then return 0 end
  local tok = line:match("^%s*(%S+)", gt + 1)
  if tok and tok:match("^%d+$") then return tonumber(tok) end
  return 0
end

---Just what a revision walk needs: tree, parents, committer date.  Same
---header rules as `parseCommit`, but nothing else is built.
---@param data string
---@return Oid tree, Oid[] parents, integer date
function M.parseMeta(data)
  local tree, parents, date = nil, {}, 0
  local i, n = 1, #data
  local parse = oid.parse
  while i <= n do
    local eol = find(data, "\n", i, true) or n + 1
    if eol == i then break end
    local b = byte(data, i)
    if b == 116 and sub(data, i, i + 4) == "tree " then           -- t
      tree = parse(sub(data, i + 5, eol - 1))
    elseif b == 112 and sub(data, i, i + 6) == "parent " then     -- p
      parents[#parents + 1] = parse(sub(data, i + 7, eol - 1))
    elseif b == 99 and sub(data, i, i + 9) == "committer " then   -- c
      date = identDate(sub(data, i + 10, eol - 1))
    end
    i = eol + 1
  end
  failIf(not tree, "invalid commit object: no tree header")
  return tree --[[@as Oid]], parents, date
end

---One line of a message: where it ends once trailing whitespace is dropped
---(exclusive, 1-based), and where the next one begins.  `trimmed == at`
---means the line was blank.  git's `get_one_line` plus `is_blank_line`.
local function lineEnd(msg, at)
  local eol = find(msg, "\n", at, true)
  local stop = eol or #msg + 1
  local k = stop
  while k > at do
    local c = byte(msg, k - 1)
    if c == 32 or (c >= 9 and c <= 13) then k = k - 1 else break end
  end
  return k, eol and eol + 1 or #msg + 1
end

---The 1-based start of the first non-blank line at or after `at`, or the end.
local function skipBlankLines(msg, at)
  local r = at
  while r <= #msg do
    local trimmed, nxt = lineEnd(msg, r)
    if trimmed > r then return r end
    r = nxt
  end
  return r
end

---`gpg-interface.c:parse_signed_buffer`: where a tag's signature begins.
M.signatureMarkers = { "-----BEGIN PGP SIGNATURE-----",
                       "-----BEGIN PGP MESSAGE-----",
                       "-----BEGIN SIGNED MESSAGE-----",
                       "-----BEGIN SSH SIGNATURE-----" }

---The message without a trailing signature block.
---@param msg string
---@return string
function M.stripSignature(msg)
  local at = 1
  while at <= #msg do
    for _, m in ipairs(M.signatureMarkers) do
      if sub(msg, at, at + #m - 1) == m then return sub(msg, 1, at - 1) end
    end
    local eol = find(msg, "\n", at, true)
    if not eol then break end
    at = eol + 1
  end
  return msg
end

---The first paragraph folded onto one line (`pretty.c:format_subject`):
---what `--oneline`, `%s` and a reflog entry show.
---@param message string
---@return string
function M.subject(message)
  local out = {}
  local i = skipBlankLines(message, 1)
  while i <= #message do
    local trimmed, nxt = lineEnd(message, i)
    if trimmed == i then break end
    out[#out + 1] = sub(message, i, trimmed - 1)
    i = nxt
  end
  return concat(out, " ")
end

---Everything after the subject and the blank lines under it, verbatim.
---@param message string
---@return string
function M.body(message)
  local i = skipBlankLines(message, 1)
  while i <= #message do
    local trimmed, nxt = lineEnd(message, i)
    local blank = trimmed == i
    i = nxt
    if blank then break end
  end
  return sub(message, skipBlankLines(message, i))
end

-- ---------------------------------------------------------------------------
-- The message pipeline
-- ---------------------------------------------------------------------------

---`strbuf.c:strbuf_stripspace`.  A blank line is emitted only before a
---following non-blank one, and only once something has been emitted.
---@param msg string
---@param dropComments boolean
---@return string
function M.cleanupMessage(msg, dropComments)
  local out = {}
  local empties = 0
  for _, raw in ipairs(str.split(msg, "\n")) do
    if not (dropComments and byte(raw, 1) == 35) then
      local line = raw:gsub("%s+$", "")
      if line == "" then
        empties = empties + 1
      else
        if empties > 0 and #out > 0 then out[#out + 1] = "\n" end
        empties = 0
        out[#out + 1] = line
        out[#out + 1] = "\n"
      end
    end
  end
  return concat(out)
end

---How `-m` and `-F` accumulate: each piece separated from what is there by
---a newline and completed to a whole line.
---@param parts string[]
---@return string
function M.joinMessages(parts)
  local r = ""
  for _, p in ipairs(parts) do
    if #r > 0 then r = r .. "\n" end
    r = r .. p
    if #r > 0 and sub(r, -1) ~= "\n" then r = r .. "\n" end
  end
  return r
end

---`Signed-off-by: Name <email>`, separated from the message by a blank line
---unless the last paragraph is already trailers.
---@param msg string
---@param id Ident
---@return string
function M.appendSignoff(msg, id)
  local line = "Signed-off-by: " .. id.name .. " <" .. id.email .. ">"
  if #msg == 0 then return line .. "\n" end
  local r = msg
  if not str.endsWith(r, "\n") then r = r .. "\n" end
  local lastPara = {}
  for _, l in ipairs(str.splitLines(str.rstrip(r))) do
    if str.strip(l) == "" then lastPara = {} else lastPara[#lastPara + 1] = l end
  end
  local allTrailers = #lastPara > 0
  for _, l in ipairs(lastPara) do
    if l ~= "" then
      local colon = find(l, ": ", 1, true)
      if not colon or colon == 1 then allTrailers = false end
    end
  end
  if not allTrailers then r = r .. "\n" end
  return r .. line .. "\n"
end

-- ---------------------------------------------------------------------------
-- Writing
-- ---------------------------------------------------------------------------

---The bytes of a commit object, in git's order (`commit.c:write_commit_tree`).
---The message goes in verbatim; a NUL in it is refused, as git refuses it.
---@param tree Oid
---@param parents Oid[]
---@param author Ident
---@param committer Ident
---@param message string
---@return string
function M.buildCommit(tree, parents, author, committer, message)
  failIf(find(message, "\0", 1, true), "a NUL byte in a commit message is not allowed")
  local out = { "tree ", oid.hex(tree), "\n" }
  for _, p in ipairs(parents) do out[#out + 1] = "parent " .. oid.hex(p) .. "\n" end
  out[#out + 1] = "author " .. ident().format(author) .. "\n"
  out[#out + 1] = "committer " .. ident().format(committer) .. "\n"
  out[#out + 1] = "\n"
  out[#out + 1] = message
  return concat(out)
end

return M
