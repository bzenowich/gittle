## Who is writing, and when.
##
## Every reflog entry and (from phase 4) every commit and tag carries an
## identity line in git's `ident` format:
##
##     Alice Example <alice@example.com> 1788281927 -0400
##      \______ name ______/ \___ email ___/ \__ epoch __/ \tz/
##
## The timestamp is seconds since the epoch in UTC, followed by the writer's
## local offset from UTC, which is display information only -- it never changes
## what instant the entry refers to.  The offset is written the way a human
## would read it, so a writer four hours behind UTC records `-0400`.
##
## Where the name and email come from, in order (`ident.c`):
##
##   1. `GIT_COMMITTER_NAME` / `GIT_COMMITTER_EMAIL` (or the `AUTHOR` pair),
##   2. `user.name` / `user.email` from the configuration,
##   3. nothing -- and gittle refuses rather than inventing a plausible
##      identity, because an identity is written permanently into objects that
##      are named by their own hash.  git guesses from the hostname and marks
##      the result as implicit; that is a compatibility nicety v1 does without.
##
## `GIT_COMMITTER_DATE` / `GIT_AUTHOR_DATE` override the clock.  gittle
## accepts the three forms git documents for them (git-commit(1), "DATE
## FORMATS") -- the raw `<epoch> <±hhmm>`, RFC 2822 and ISO 8601 -- which is
## the cut from `docs/05`: git's free-form "approxidate" parser (`yesterday`,
## `3 weeks ago`) is several hundred lines on its own and buys nothing a
## script needs.

import std/[os, posix, strutils, times]
import config, util

type
  IdentRole* = enum
    ## Which set of environment variables to consult.  A commit records both;
    ## a reflog entry records only the committer.
    irAuthor = "AUTHOR"
    irCommitter = "COMMITTER"

  Ident* = object
    name*: string
    email*: string
    when0*: int64   ## seconds since the epoch, UTC
    tzOffset*: int  ## minutes east of UTC, so -240 prints as `-0400`

func formatTz*(minutesEast: int): string =
  ## `-240` -> `-0400`.  Always four digits and always signed, which is what
  ## makes the ident line fixed-width enough to parse by splitting on spaces.
  let sign = if minutesEast < 0: '-' else: '+'
  let m = abs(minutesEast)
  sign & align($(m div 60), 2, '0') & align($(m mod 60), 2, '0')

func `$`*(id: Ident): string =
  ## The ident line as it is written into a reflog, a commit or a tag.
  id.name & " <" & id.email & "> " & $id.when0 & " " & formatTz(id.tzOffset)

proc parseTzOffset(s: string): int =
  ## `+0530` / `-0400` -> minutes east of UTC.
  failIf(s.len != 5 or s[0] notin {'+', '-'}, "bad timezone offset: " & s)
  for i in 1 .. 4:
    failIf(s[i] notin Digits, "bad timezone offset: " & s)
  let mag = parseInt(s[1 .. 2]) * 60 + parseInt(s[3 .. 4])
  if s[0] == '-': -mag else: mag

func daysFromCivil(y, m, d: int): int64 =
  ## Days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's
  ## `days_from_civil`).  A day past the month's end simply runs on into the
  ## next month, as `date.c:tm_to_time_t` lets it: git takes `02-30`.
  let y = if m <= 2: y - 1 else: y
  let era = (if y >= 0: y else: y - 399) div 400
  let yoe = y - era * 400
  let doy = (153 * ((m + 9) mod 12) + 2) div 5 + d - 1
  int64(era) * 146097 + int64(yoe * 365 + yoe div 4 - yoe div 100 + doy) - 719468

const monthNames = ["jan", "feb", "mar", "apr", "may", "jun",
                    "jul", "aug", "sep", "oct", "nov", "dec"]

proc parseDate*(s: string): tuple[when0: int64, tzOffset: int] =
  ## The date spellings gittle accepts, each the way `date.c:parse_date_basic`
  ## reads it:
  ##
  ## * git's raw form, `<epoch> <±hhmm>`, also `@`-prefixed
  ##   (`match_object_header_date`) -- what git itself writes, and what a
  ##   script that wants a reproducible commit passes in;
  ## * RFC 2822, `Thu, 07 Apr 2005 22:13:13 +0200` (the weekday optional);
  ## * ISO 8601, `2005-04-07T22:13:13+02:00` -- a space for the `T`, a
  ##   fraction after the seconds, the seconds themselves, and the zone may
  ##   all be left out or varied; the zone may be `Z`, `±hh`, `±hhmm` or
  ##   `±hh:mm`, with or without a space before it.
  ##
  ## R1: the offset written is the offset *recorded*.  `+0200` is part of the
  ## commit's bytes, not just a way of naming the instant, so converting it
  ## to the local zone (as an earlier version did) forked the object.  Only
  ## a date with no zone at all takes the local one, at that date -- which
  ## is git's `mktime` fallback.  A bare `<epoch>` is the same.
  let t = s.strip()
  failIf(t.len == 0, "empty date")
  var i = 0
  proc skipWs() =
    while i < t.len and t[i] in Whitespace: inc i
  proc number(lo, hi: int): int =
    ## `lo` to `hi` digits, or -1 with nothing consumed.
    var j = i
    while j < t.len and t[j] in Digits and j - i < hi: inc j
    if j - i < lo: return -1
    result = parseInt(t[i ..< j])
    i = j
  proc lit(c: char): bool =
    result = i < t.len and t[i] == c
    if result: inc i
  const noZone = low(int)
  proc zone(): int =
    ## `Z`, `UTC`, `GMT`, `±hh`, `±hhmm`, `±hh:mm` -> minutes east; else
    ## `noZone` (`date.c:match_tz`, and the zone names it knows).
    let save = i
    skipWs()
    if lit('Z'): return 0
    if i + 3 <= t.len and t[i ..< i + 3].toLowerAscii in ["utc", "gmt"]:
      i += 3
      return 0
    if i < t.len and t[i] in {'+', '-'}:
      let neg = t[i] == '-'
      inc i
      let h = number(2, 2)
      var m = 0
      if h >= 0:
        discard lit(':')
        if i < t.len and t[i] in Digits: m = number(2, 2)
        if m >= 0: return (if neg: -(h * 60 + m) else: h * 60 + m)
    i = save
    noZone

  # The raw form.  `number` stops at 18 digits so that `parseInt` cannot
  # overflow; an epoch that long is not a date anyone means.
  discard lit('@')
  let epoch = if i < t.len and t[i] in Digits: number(1, 18) else: -1
  if epoch >= 0 and (i == t.len or t[i] in Whitespace):
    let z = zone()
    if i == t.len:
      if z != noZone: return (int64(epoch), z)
      var tm: Tm
      var tt = posix.Time(epoch)
      discard localtime_r(tt, tm)
      return (int64(epoch), int(tm.tm_gmtoff div 60))

  var y, mo, d, h, mi, sec = 0
  i = 0
  if t.len >= 5 and t[4] == '-':  # ISO 8601: yyyy-mm-dd
    y = number(4, 4)
    if not lit('-'): fail("cannot parse date: " & s)
    mo = number(1, 2)
    if not lit('-'): fail("cannot parse date: " & s)
    d = number(1, 2)
    if i < t.len and (t[i] == 'T' or t[i] in Whitespace): inc i
  else:  # RFC 2822: [Thu,] 7 Apr 2005
    while i < t.len and t[i] in Letters: inc i
    discard lit(',')
    skipWs()
    d = number(1, 2)
    skipWs()
    mo = if i + 3 <= t.len: monthNames.find(t[i ..< i + 3].toLowerAscii) + 1 else: 0
    i += 3
    while i < t.len and t[i] in Letters: inc i  # `April` as well as `Apr`
    skipWs()
    y = number(4, 4)
    skipWs()
  if i < t.len:  # hh:mm[:ss[.fraction]]; ISO may stop at the date
    h = number(1, 2)
    if not lit(':'): fail("cannot parse date: " & s)
    mi = number(2, 2)
    if lit(':'):
      sec = number(2, 2)
      if lit('.'):
        while i < t.len and t[i] in Digits: inc i
  let z = zone()
  failIf(i != t.len or y < 0 or mo < 1 or mo > 12 or d < 1 or d > 31 or
         h notin 0 .. 23 or mi notin 0 .. 59 or sec notin 0 .. 60,
         "cannot parse date: " & s)
  let asUtc = daysFromCivil(y, mo, d) * 86400 + h * 3600 + mi * 60 + sec
  if z != noZone: return (asUtc - z * 60, z)
  # No zone written: the wall-clock time is local, at that date.
  var tm = Tm(tm_year: cint(y - 1900), tm_mon: cint(mo - 1), tm_mday: cint(d),
              tm_hour: cint(h), tm_min: cint(mi), tm_sec: cint(sec),
              tm_isdst: -1)
  let local = int64(mktime(tm))
  (local, int((asUtc - local) div 60))

proc parseIdentLine*(line: string): Ident =
  ## The inverse of `$`, over bytes some other tool wrote.
  ##
  ## Deliberately tolerant (R1: read liberally).  Real repositories contain
  ## ident lines with no email, with a stray `>` in the name, and -- from
  ## importers -- with no timestamp at all.  Anything unreadable degrades to a
  ## zero timestamp rather than failing a `log` over history nobody can change
  ## now; `split_ident_line` in git is tolerant for the same reason.
  let lt = line.find('<')
  let gt = if lt >= 0: line.find('>', lt + 1) else: -1
  if lt >= 0 and gt > lt:
    result.name = line[0 ..< lt].strip()
    result.email = line[lt + 1 ..< gt]
    let rest = line[gt + 1 .. ^1].splitWhitespace()
    if rest.len >= 1 and rest[0].len > 0 and rest[0].allCharsInSet(Digits):
      result.when0 = parseBiggestInt(rest[0]).int64
    if rest.len >= 2 and rest[1].len == 5 and rest[1][0] in {'+', '-'}:
      try: result.tzOffset = parseTzOffset(rest[1]) except GittleError: discard
  else:
    result.name = line.strip()

var cachedNow: tuple[when0: int64, tzOffset: int]

proc nowStamp(): tuple[when0: int64, tzOffset: int] =
  ## The clock is read **once per process**, and every identity written
  ## afterwards gets that instant.
  ##
  ## This is not a cache for speed.  A commit records an author and a
  ## committer, and reading the clock separately for each lets one commit
  ## straddle a second boundary -- so the same command run twice produces
  ## objects that differ only in a timestamp nobody chose.  git does the same
  ## thing (`ident.c:ident_default_date`).
  if cachedNow.when0 == 0:
    let n = now()
    # Nim reports the offset in seconds *west* of UTC; git writes east.
    cachedNow = (n.toTime().toUnix(), -(n.utcOffset div 60))
  cachedNow

proc getIdent*(cfg: Config, role: IdentRole): Ident =
  ## Resolve the identity to record, or explain what the user has to set.
  let prefix = "GIT_" & $role & "_"
  result.name = getEnv(prefix & "NAME", cfg.get("user.name"))
  result.email = getEnv(prefix & "EMAIL", cfg.get("user.email"))

  if result.name.len == 0 or result.email.len == 0:
    fail("unable to auto-detect an identity\n" &
         "  Set them explicitly:\n" &
         "    gittle config set --global user.name \"Your Name\"\n" &
         "    gittle config set --global user.email you@example.com")

  # An email is written between angle brackets and a name is written before
  # them, so neither may contain one; git strips these characters rather than
  # refusing, and so do we.
  result.name = result.name.multiReplace(("<", ""), (">", ""), ("\n", " "))
  result.email = result.email.multiReplace(("<", ""), (">", ""), ("\n", ""))

  let dateEnv = getEnv(prefix & "DATE")
  let stamp = if dateEnv.len > 0: parseDate(dateEnv) else: nowStamp()
  result.when0 = stamp.when0
  result.tzOffset = stamp.tzOffset
