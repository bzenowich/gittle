## Shell-style glob matching -- **the** pattern matcher, for all of gittle.
##
## `.gitignore` rules, command-line pathspecs and `for-each-ref` patterns look
## like three pattern languages, and they are one matcher with three thin
## adapters in front of it.  This module is the matcher: git's `wildmatch.c`
## cut down to the syntax git's own documentation promises.
##
##   `?`        one character
##   `*`        any run of characters
##   `**`       any run of characters *including* `/`, in pathname mode,
##              when it is a whole component: `**/x`, `a/**/b`, `a/**`
##   `[abc]`    one of a set; `[a-z]` ranges, `[[:alpha:]]` POSIX classes,
##              `[!abc]` or `[^abc]` negated
##   `\x`       a literal `x`
##
## Two flags, and nothing else, distinguish the callers' dialects:
##
## | flag | what it changes |
## |---|---|
## | `gfPathname` | `*` and `?` refuse to cross a `/`; `**` is the opt-out |
## | `gfIgnoreCase` | ASCII case folding on every literal comparison |
##
## Pathname mode is the whole subtlety.  With it, `refs/*` names the refs
## directly under `refs/` and not every ref in the repository, and `*.c` in a
## pathspec means a `.c` file in *this* directory.  Without it every wildcard
## reaches everywhere, which is what a `.gitignore` pattern containing no
## slash wants, and what a bare `ls-files '*.c'` wants -- see `pathspec.nim`
## on why that surprises people.
##
## What each adapter adds on top, so this file can stay this small:
##
## | adapter | adds |
## |---|---|
## | `ignore.nim` | `!` negation, `/` anchoring, the basename rule, precedence |
## | `pathspec.nim` | the `:(magic)` words, the cwd prefix, the subtree rule |
## | `reffilter.nim` | matching the short name or the full name as a path |
##
## Matching is recursive with a backtracking `*`.  The pathological input for
## that shape is a pattern of many consecutive stars, which no ref name or
## ignore rule in practice contains; git's own matcher backtracks the same way.

import std/strutils

type
  GlobFlag* = enum
    gfPathname   ## `*` and `?` do not match `/`
    gfIgnoreCase

func foldIf(c: char, fold: bool): char {.inline.} =
  ## The character lower-cased when matching case-insensitively.
  if fold and c >= 'A' and c <= 'Z': char(ord(c) + 32) else: c

func posixClass(name: string, t: char, fold: bool): int =
  ## Does `t` belong to the `[:name:]` class?  1 or 0, and -1 for a name git
  ## does not know, which makes the whole pattern match nothing.  The classes
  ## are git's locale-free ASCII ones (`sane-ctype.h`): `space` is
  ## `\t \n \r` and the space, without `\v` and `\f`, and nothing at or above
  ## 0x80 is in any class.  Under case folding the text arrives folded, so
  ## `lower` takes any letter, and `upper` is made to (`wildmatch.c:dowild`).
  let hit = case name
    of "alnum": t in {'0'..'9', 'a'..'z', 'A'..'Z'}
    of "alpha": t in {'a'..'z', 'A'..'Z'}
    of "blank": t in {' ', '\t'}
    of "cntrl": t in {'\0'..'\x1f', '\x7f'}
    of "digit": t in {'0'..'9'}
    of "graph": t in {'!'..'~'}
    of "lower": t in {'a'..'z'}
    of "print": t in {' '..'~'}
    of "punct": t in {'!'..'/', ':'..'@', '['..'`', '{'..'~'}
    of "space": t in {'\t', '\n', '\r', ' '}
    of "upper": t in {'A'..'Z'} or (fold and t in {'a'..'z'})
    of "xdigit": t in {'0'..'9', 'a'..'f', 'A'..'F'}
    else: return -1
  ord(hit)

func matchClass(pat: string, pi: var int, ch: char, fold: bool): bool =
  ## Match one `[...]` bracket expression against `ch`, leaving `pi` just past
  ## the closing `]`.  A transcription of the `case '['` arm of
  ## `wildmatch.c:dowild`, quirks included, because a class is where the
  ## matchers people know disagree:
  ##
  ## - `]` first in the set (after any `!` or `^`) is a literal, and so is a
  ##   `-` that starts the set, ends it, or follows a range (`[a-c-e]`).
  ## - `[:name:]` is a POSIX class (`posixClass`); a `[:` with no `:]` before
  ##   the next `]` is a literal `[`, and an unknown name matches nothing.
  ## - Case folding folds the *text* and not the set: under it `[a]` matches
  ##   `A`, and `[A]` matches neither `a` nor `A`.  A range also tries the
  ##   text's upper case, which is what keeps `[A-Z]` matching `a` and `A`.
  ## - An unterminated class (or a trailing `\`) matches nothing, rather than
  ##   being read past the end of the pattern.
  template at(k: int): char = (if k < pat.len: pat[k] else: '\0')
  let t = foldIf(ch, fold)
  var i = pi + 1
  let negated = at(i) in {'!', '^'}
  if negated: inc i
  var matched = false
  var prev = '\0'               # the last literal member, a range's low end
  var c = at(i)
  while true:
    if c == '\0': return false
    if c == '\\':
      inc i
      c = at(i)
      if c == '\0': return false
      if t == c: matched = true
    elif c == '-' and prev != '\0' and at(i + 1) notin {'\0', ']'}:
      inc i
      c = at(i)
      if c == '\\':
        inc i
        c = at(i)
        if c == '\0': return false
      if prev <= t and t <= c: matched = true
      elif fold and t in {'a'..'z'}:
        let u = char(ord(t) - 32)
        if prev <= u and u <= c: matched = true
      c = '\0'                  # a range cannot be the low end of another
    elif c == '[' and at(i + 1) == ':':
      var e = i + 2
      while at(e) notin {'\0', ']'}: inc e
      if at(e) == '\0': return false
      if e - (i + 2) - 1 < 0 or pat[e - 1] != ':':
        if t == '[': matched = true       # no `:]`: a literal `[`
      else:
        case posixClass(pat[i + 2 ..< e - 1], t, fold)
        of -1: return false
        of 1: matched = true
        else: discard
        i = e
        c = '\0'
    elif t == c: matched = true
    prev = c
    inc i
    c = at(i)
    if c == ']': break
  pi = i + 1
  matched != negated

func matchFrom(pat: string, pi: int, s: string, si: int,
               flags: set[GlobFlag]): bool =
  ## Match `pat[pi..]` against the whole of `s[si..]`.
  ##
  ## Three atoms and one wildcard: a run of `*`, a single-character wildcard
  ## (`?` or a `[...]` class), and everything else, which is a literal -- with
  ## `\x` the way a literal `*`, `?` or `[` is written.
  let pathname = gfPathname in flags
  let fold = gfIgnoreCase in flags
  var p = pi
  var i = si
  while p < pat.len:
    case pat[p]
    of '*':
      # A run of stars is one wildcard, and two or more of them (`**`) is the
      # opt-out from pathname mode -- only that form may cross a `/`, and only
      # when it is a whole path component: at the start or after a `/`, and at
      # the end or before one.  Anywhere else, `a**b`, it is a plain `*`.  So
      # `***` behaves like `**`, which is what collapsing the run buys.
      let star = p
      while p < pat.len and pat[p] == '*': inc p
      let component = (star == 0 or pat[star - 1] == '/') and
                      (p >= pat.len or pat[p] == '/' or
                       (pat[p] == '\\' and p + 1 < pat.len and pat[p + 1] == '/'))
      let crossSlash = not pathname or (p - star >= 2 and component)
      # `**/` is "zero or more directories", and zero has to be tried apart:
      # the `/` after the stars is a literal the run of characters cannot
      # supply, so `**/x` would never match a top-level `x`, nor `a/**/b` the
      # path `a/b` (`wildmatch.c:dowild`, the `<star star slash>` comment).
      if pathname and crossSlash and p < pat.len and pat[p] == '/' and
         matchFrom(pat, p + 1, s, i, flags):
        return true
      # A trailing star takes the whole rest, provided it is allowed to.
      if p >= pat.len: return crossSlash or s.find('/', i) < 0
      var j = i
      while true:
        if matchFrom(pat, p, s, j, flags): return true
        if j >= s.len: return false
        if not crossSlash and s[j] == '/': return false
        inc j
    of '?', '[':
      # Both consume exactly one character, and in pathname mode neither may
      # consume a `/`; only the class then has to say *which* characters.
      if i >= s.len or (pathname and s[i] == '/'): return false
      if pat[p] == '?': inc p
      elif not matchClass(pat, p, s[i], fold): return false
      inc i
    else:
      var c = pat[p]
      if c == '\\':
        inc p
        if p >= pat.len: return false     # a trailing backslash matches nothing
        c = pat[p]
      if i >= s.len or foldIf(c, fold) != foldIf(s[i], fold): return false
      inc p
      inc i
  i == s.len

func globMatch*(pattern, s: string, flags: set[GlobFlag] = {}): bool =
  ## Does the whole of `s` match `pattern`?
  matchFrom(pattern, 0, s, 0, flags)
