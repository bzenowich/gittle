## The configuration file subset: a flat INI parser.
##
## Sections and variable names are case-insensitive and are folded to lower
## case; a subsection name keeps its case.  Keys are therefore stored as
## `section.subsection.variable`, which is exactly the name `git config` takes.
## Not supported: `include.path` / `includeIf` (v1 has no use for them).

import std/[strutils, os, sequtils]
import util

type
  ConfigEntry* = object
    key*: string
    value*: string
    isBool*: bool  ## the variable appeared with no `=`, meaning true

  Config* = object
    entries*: seq[ConfigEntry]

func isNameChar(c: char): bool =
  ## May the character appear in a variable name?  (`config.c:iskeychar`)
  c.isAlphaNumeric or c == '-'

# ---------------------------------------------------------------------------
# One pass over the lines, two consumers
# ---------------------------------------------------------------------------
#
# Reading a configuration file and *editing* one need the same thing: which
# line is a section header, which is a variable, and which section is in force.
# The reader then parses values; the editor replaces a line.  Scanning once and
# sharing the result keeps the two from drifting apart -- a variable the reader
# sees and the editor does not is a `config set` that silently adds a duplicate.

type
  LineKind = enum
    lkOther, lkSection, lkVariable,
    lkContinuation  ## a line a backslash-continued value runs onto

  ScannedLine = object
    kind: LineKind
    section: string     ## the section in force here, lowercased
    subsection: string  ## its subsection, case preserved -- git treats
                        ## `[remote "Origin"]` and `[remote "origin"]` as two
    hasSub: bool
    name: string        ## for lkVariable, the lowercased variable name
    indent: string      ## whatever whitespace the author used
    keyText: string     ## the name exactly as written, so an edit can keep it
    valueAt: int        ## where the value starts, or -1 for an implicit true
    value: string       ## for lkVariable with a value, the value parsed
    lastLine: int       ## the last line the variable occupies (continuations)

proc parseValue(lines: openArray[string], lineNo, start: int, path: string,
                lastLine: var int): string

proc scanLines(lines: openArray[string], path: string): seq[ScannedLine] =
  ## Classify every line -- section header, variable, or other -- and carry
  ## the current section along, so an edit knows where it stands.
  var section = ""
  var subsection = ""
  var hasSub = false
  var continuedTo = -1  # a value continues onto lines up to here
  for lineNo, line in lines.pairs:
    var sl = ScannedLine(kind: lkOther, section: section,
                         subsection: subsection, hasSub: hasSub, valueAt: -1,
                         lastLine: lineNo)
    # A continuation line is part of the value above it, whatever it looks
    # like -- `two` after `x = one \` is not a variable named `two`.
    if lineNo <= continuedTo:
      sl.kind = lkContinuation
      result.add sl
      continue
    var i = 0
    while i < line.len and line[i] in {' ', '\t'}: inc i

    if i < line.len and line[i] notin {'#', ';'}:
      if line[i] == '[':
        inc i
        let nameStart = i
        while i < line.len and (isNameChar(line[i]) or line[i] == '.'): inc i
        section = line[nameStart ..< i].toLowerAscii
        subsection = ""
        hasSub = false
        while i < line.len and line[i] in {' ', '\t'}: inc i
        if i < line.len and line[i] == '"':
          inc i
          while i < line.len and line[i] != '"':
            if line[i] == '\\' and i + 1 < line.len: inc i
            subsection.add line[i]
            inc i
          failIf(i >= line.len,
                 path & ":" & $(lineNo + 1) & ": unterminated subsection")
          inc i
          hasSub = true
          while i < line.len and line[i] in {' ', '\t'}: inc i
        failIf(i >= line.len or line[i] != ']',
               path & ":" & $(lineNo + 1) & ": bad section header")
        sl = ScannedLine(kind: lkSection, section: section,
                         subsection: subsection, hasSub: hasSub, valueAt: -1,
                         lastLine: lineNo)
      else:
        let nameStart = i
        while i < line.len and isNameChar(line[i]): inc i
        if i > nameStart:
          sl.kind = lkVariable
          sl.name = line[nameStart ..< i].toLowerAscii
          sl.indent = line[0 ..< nameStart]
          sl.keyText = line[nameStart ..< i]
          while i < line.len and line[i] in {' ', '\t'}: inc i
          # No `=` at all is an implicit true; anything else here is malformed.
          if i < line.len:
            failIf(line[i] != '=',
                   path & ":" & $(lineNo + 1) & ": bad config line")
            inc i
            sl.valueAt = i
            sl.value = parseValue(lines, lineNo, i, path, sl.lastLine)
            continuedTo = sl.lastLine
    result.add sl

func fullSection(sl: ScannedLine): string =
  ## `section` or `section.subsection`, lower-cased as git compares them.
  if sl.hasSub: sl.section & "." & sl.subsection else: sl.section

# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------

proc parseValue(lines: openArray[string], lineNo, start: int, path: string,
                lastLine: var int): string =
  ## Read the value that starts on line `lineNo` just after its `=`, and set
  ## `lastLine` to the line it ends on.
  ##
  ## A transcription of `config.c:parse_value`, whose rules are all in how
  ## it treats one character at a time, so the port keeps its shape:
  ## whitespace outside quotes is dropped before the value starts and
  ## trimmed after it ends, but kept in between; `#` or `;` outside quotes
  ## starts a comment that runs to the end of the line (a backslash there
  ## continues nothing); a backslash at the end of a line joins the next
  ## one, whose leading whitespace is kept if the value has begun; and a
  ## quote may stay open across such a join, but not across a plain newline.
  var quote, comment = false
  var trimLen = 0  # where trailing whitespace began, 0 for none
  var n = lineNo
  var i = start
  while true:
    if i >= lines[n].len:  # the newline
      failIf(quote, path & ":" & $(n + 1) & ": unterminated quote")
      if trimLen > 0: result.setLen(trimLen)
      lastLine = n
      return
    var c = lines[n][i]
    inc i
    if comment: continue
    if c in {' ', '\t', '\r'} and not quote:
      if trimLen == 0: trimLen = result.len
      if result.len > 0: result.add c
      continue
    if not quote and c in {'#', ';'}:
      comment = true
      continue
    trimLen = 0
    if c == '\\':
      if i >= lines[n].len:  # backslash-newline: carry on with the next line
        if n + 1 >= lines.len:  # ...unless there is none (end of file)
          lastLine = n
          return
        inc n
        i = 0
        continue
      let e = lines[n][i]
      inc i
      case e
      of 'n': c = '\n'
      of 't': c = '\t'
      of 'b': c = '\b'
      of '\\', '"': c = e
      else: fail(path & ":" & $(n + 1) & ": bad escape '\\" & e & "'")
      result.add c
      continue
    if c == '"':
      quote = not quote
      continue
    result.add c

proc parseConfig*(text, path: string): Config =
  ## The whole parse: `scanLines`, which has already read each value
  ## (continuation lines joined), then each variable line into an entry.
  let scanned = scanLines(text.splitLines, path)
  for i, sl in scanned:
    if sl.kind != lkVariable: continue
    failIf(sl.section.len == 0,
           path & ":" & $(i + 1) & ": variable outside a section")
    let key = fullSection(sl) & "." & sl.name
    if sl.valueAt < 0:
      result.entries.add ConfigEntry(key: key, value: "true", isBool: true)
    else:
      result.entries.add ConfigEntry(key: key, value: sl.value)

proc globalConfigPath*(): string =
  ## The user's own configuration file.
  ##
  ## `~/.gitconfig` if it exists, otherwise the XDG location; if neither
  ## exists, `~/.gitconfig`, because that is where a new one should go.
  ## `GIT_CONFIG_GLOBAL` overrides both, which is what lets a test run against
  ## a controlled configuration instead of the developer's own.
  let env = getEnv("GIT_CONFIG_GLOBAL")
  if env.len > 0: return env
  let home = getHomeDir()
  let classic = home / ".gitconfig"
  if fileExists(classic): return classic
  let xdg = getEnv("XDG_CONFIG_HOME", home / ".config") / "git" / "config"
  if fileExists(xdg): return xdg
  classic

proc loadConfig*(path: string): Config =
  ## Parse a file, or nothing when it does not exist -- an absent config
  ## file is an empty one.
  parseConfig(readIfExists(path), path)

proc add*(c: var Config, other: Config) =
  ## Later entries win, which is git's own last-one-wins rule.
  c.entries.add other.entries

proc get*(c: Config, key: string): string =
  ## The last value set for `key`, or "" if unset.
  let k = key.toLowerAscii
  for i in countdown(c.entries.high, 0):
    if c.entries[i].key.toLowerAscii == k: return c.entries[i].value
  ""

iterator getAll*(c: Config, key: string): string =
  ## Every value set for `key`, in file order.  Most variables are
  ## last-one-wins, but a few are genuinely lists -- a remote may have several
  ## `fetch` refspecs, and taking only the last would silently stop tracking
  ## most of them.
  let k = key.toLowerAscii
  for e in c.entries:
    if e.key.toLowerAscii == k: yield e.value

proc has*(c: Config, key: string): bool =
  ## Is the key set at all?  Distinct from `get`, since an empty value is
  ## legal.
  let k = key.toLowerAscii
  for e in c.entries:
    if e.key.toLowerAscii == k: return true
  false

proc getBool*(c: Config, key: string, default: bool): bool =
  ## A boolean the way git reads one: `true`/`yes`/`on`/`1` and the bare
  ## key, `false`/`no`/`off`/`0`; anything else is the default.
  if not c.has(key): return default
  case c.get(key).toLowerAscii
  of "true", "yes", "on", "1", "": true
  of "false", "no", "off", "0": false
  else: default

proc getInt*(c: Config, key: string, default: int): int =
  ## An integer, or the default when unset or malformed.
  if not c.has(key): return default
  try: parseInt(c.get(key).strip()) except ValueError: default

iterator withPrefix*(c: Config, prefix: string): ConfigEntry =
  ## Every entry whose key starts with `prefix.` -- how the extension gate
  ## walks `extensions.*`.
  let p = prefix.toLowerAscii & "."
  for e in c.entries:
    if e.key.toLowerAscii.startsWith(p): yield e

# ---------------------------------------------------------------------------
# Writing
# ---------------------------------------------------------------------------
#
# Setting a variable is a *line edit*, not a re-serialization.  A configuration
# file is written by hand as often as by a tool: it carries comments, chosen
# indentation, section ordering and blank lines that mean something to whoever
# wrote them.  Parsing it into a table and printing the table back out would be
# far less code and would quietly destroy all of that, so instead the file is
# read as lines, the one line that matters is replaced, and everything else is
# handed back untouched.

type
  SplitKey* = object
    ## `remote.origin.url` -> section `remote`, subsection `origin`, name `url`.
    ##
    ## The split is by *first* and *last* dot, not by every dot: a subsection is
    ## usually a remote or branch name and may contain dots of its own, as
    ## `branch.release.2.x.merge` does.
    section*: string
    subsection*: string
    hasSub*: bool
    name*: string

proc splitKey*(key: string): SplitKey =
  ## `section.subsection.name` taken apart, with git's rule that the
  ## subsection is everything between the first and last dot, case kept.
  let first = key.find('.')
  failIf(first <= 0, "key does not contain a section: " & key)
  let last = key.rfind('.')
  failIf(last == key.len - 1, "key does not contain a variable name: " & key)
  result.section = key[0 ..< first].toLowerAscii
  result.name = key[last + 1 .. ^1].toLowerAscii
  if last > first:
    result.subsection = key[first + 1 ..< last]
    result.hasSub = true

func quoteValue(v: string): string =
  ## Render a value so the parser reads back exactly what was stored.
  ##
  ## Quoting is only applied where it is needed -- a value with edge whitespace,
  ## a comment character, or a quote of its own -- so ordinary values stay
  ## readable in the file.
  var needsQuotes = v.len == 0 or v[0] in {' ', '\t'} or v[^1] in {' ', '\t'}
  var body = ""
  for c in v:
    case c
    of '\\': body.add "\\\\"
    of '"': body.add "\\\""; needsQuotes = true
    of '\n': body.add "\\n"; needsQuotes = true
    of '\t': body.add "\\t"
    of '#', ';': body.add c; needsQuotes = true
    else: body.add c
  if needsQuotes: "\"" & body & "\"" else: body

func sectionHeader(k: SplitKey): string =
  ## The header line for a section, with the subsection quoted as git
  ## writes it.
  if k.hasSub: "[" & k.section & " \"" & k.subsection.replace("\\", "\\\\")
                                                    .replace("\"", "\\\"") & "\"]"
  else: "[" & k.section & "]"

func sameSection(sl: ScannedLine, k: SplitKey): bool =
  ## Section names are case-insensitive; subsection names are not.  That
  ## asymmetry is git's, and it matters: `[remote "Origin"]` and
  ## `[remote "origin"]` are two different remotes.
  sl.section == k.section and sl.hasSub == k.hasSub and
    (not k.hasSub or sl.subsection == k.subsection)

proc setConfigValue*(path, key, value: string) =
  ## Set `key` to `value` in the file at `path`, creating the file, the section
  ## or the variable as needed.  An existing variable keeps its line's
  ## indentation and the spelling of its name.
  let k = splitKey(key)
  var text = readIfExists(path)
  # `splitLines` on a trailing newline yields a final empty element; drop it
  # so the file does not gain a blank line every time it is written.
  if text.len > 0 and text[^1] == '\n': text.setLen(text.len - 1)
  var lines = if text.len > 0: text.splitLines else: @[]
  let scanned = scanLines(lines, path)

  var lastMatch = -1
  var matches = 0
  var sectionEnd = -1
  for i, sl in scanned:
    if sl.kind == lkVariable and sameSection(sl, k) and sl.name == k.name:
      lastMatch = i
      inc matches
    if sameSection(sl, k) and sl.kind != lkOther:
      sectionEnd = i
    elif sl.kind == lkSection and sectionEnd >= 0 and not sameSection(sl, k):
      discard  # a later section; sectionEnd already points inside ours

  # Which of several values to replace is a guess, and git refuses to make
  # it (`builtin/config.c:cmd_config_set`, "cannot overwrite
  # multiple values with a single value") -- as `unsetConfigValue` does below.
  failIf(matches > 1, key & " has multiple values")
  if lastMatch >= 0:
    # The new value replaces the old one's continuation lines too.
    let sl = scanned[lastMatch]
    lines[lastMatch] = sl.indent & sl.keyText & " = " & quoteValue(value)
    if sl.lastLine > lastMatch: lines.delete(lastMatch + 1 .. sl.lastLine)
  elif sectionEnd >= 0:
    lines.insert("\t" & k.name & " = " & quoteValue(value), sectionEnd + 1)
  else:
    lines.add sectionHeader(k)
    lines.add "\t" & k.name & " = " & quoteValue(value)

  createDir(parentDir(path))
  writeFile(path, lines.join("\n") & "\n")

proc unsetConfigValue*(path, key: string, all: bool): int =
  ## Remove `key`.  Returns the number of lines removed.
  ##
  ## Refusing to guess which of several values to drop is git's behavior too:
  ## without `--all`, a multi-valued key is an error rather than a coin toss.
  let k = splitKey(key)
  if not fileExists(path): return 0
  var text = readWholeFile(path)
  if text.len > 0 and text[^1] == '\n': text.setLen(text.len - 1)
  var lines = text.splitLines
  let scanned = scanLines(lines, path)

  var matches: seq[int]
  for i, sl in scanned:
    if sl.kind == lkVariable and sameSection(sl, k) and sl.name == k.name:
      matches.add i
  if matches.len == 0: return 0
  failIf(matches.len > 1 and not all,
         key & " has multiple values")

  for i in countdown(matches.high, 0):
    lines.delete(matches[i] .. scanned[matches[i]].lastLine)

  # Removing the last variable in a section removes the section header too.
  # git does this, and leaving a bare `[new]` behind would be more than
  # untidy: the next `set` would then append into a section that reads as
  # though someone meant to put something there.  Only a block that is now
  # entirely empty goes -- a comment inside it is somebody's note, and stays.
  let after = scanLines(lines, path)
  var drop: seq[int]
  for i, sl in after:
    if sl.kind != lkSection or not sameSection(sl, k): continue
    var empty = true
    for j in i + 1 ..< after.len:
      if after[j].kind == lkSection: break
      if after[j].kind == lkVariable or lines[j].strip().len > 0:
        empty = false
        break
    if empty: drop.add i
  for i in countdown(drop.high, 0):
    lines.delete(drop[i])

  writeFile(path, lines.join("\n") & "\n")
  matches.len
