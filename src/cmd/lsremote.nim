## `ls-remote` -- what a remote says it has, without fetching any of it.
##
## In scope: `[<repository> [<patterns>…]]`, `-b`/`--branches`, `-t`/`--tags`,
## `--refs`, `--upload-pack`, `-q` and `--exit-code`.  `--symref`, `--sort`,
## `--get-url` and `-o` are refused: v0 names the target of `HEAD` and of no
## other symbolic ref, so `--symref` could only ever be half of git's answer.
##
## Cut in the minimisation pass (docs/minimize.md §3, tier 1) and brought back when
## docs/review-10-03.md §2 found it typed: it is the advertisement every fetch
## already reads (`transport.handshake`), printed.  Which is also what makes it
## the command to reach for when a remote is not behaving -- it runs the URL
## parsing, the child process and the handshake, and stops before anything
## can be written.
##
## ## What is printed, in what order
##
## `<oid> TAB <name>`, one ref per line, **sorted by name** -- git sorts the
## list itself (`builtin/ls-remote.c`, `ref_array_sort` with the default
## `refname` key) rather than trusting the order it arrived in.  An annotated
## tag has a second line, `<name>^{}`, holding the commit it points at, and it
## is sorted as a name like any other: `refs/tags/v1.0` comes before
## `refs/tags/v1^{}`, because `.` is less than `^`.
##
## A pattern matches the *tail* of a name at a `/` boundary, as a glob: git
## matches `*/<pattern>` against `/<name>` without pathname rules
## (`builtin/ls-remote.c:tail_match`), so `main` finds `refs/heads/main`,
## `v1*` finds every tag starting so, and `ain` finds nothing.
##
## `-b`, `-t` and `--refs` keep only names under `refs/`, so each of them also
## drops `HEAD` (`connect.c:check_ref`), and `--refs` drops the `^{}` lines.

import std/[algorithm, strutils]
import ../cli, ../glob, ../oid, ../remotes, ../repository, ../transport,
       ../util

const
  synopsis = "[--branches] [--tags] [--refs] [--upload-pack=<exec>] [-q] [--exit-code] [<repository> [<patterns>…]]"
  options = [
    opt("-b|--branches|-h|--heads", key = "branches", help = "show only refs/heads/"),
    opt("-t|--tags", help = "show only refs/tags/"),
    opt("--refs", help = "only refs: no HEAD, no peeled ^{} lines"),
    opt("--upload-pack|--exec", okValue, key = "upload-pack", arg = "<exec>",
        help = "the command to run on the far end"),
    opt("-q|--quiet", help = "do not print the remote's URL on standard error"),
    opt("--exit-code", help = "exit 2 when nothing matched"),
    opt("--symref|--sort|--get-url|-o|--server-option", okRefused,
        help = "docs/review-10-03.md §2"),
  ]

proc cmdLsRemote*(c: Ctx, args: seq[string]): int =
  ## Entry point: name the remote, connect, read the advertisement, print
  ## the part of it the options and patterns keep.
  let o = parse(options, args, "ls-remote", synopsis)
  let dest = if o.args.len > 0: o.args[0] else: ""
  var patterns: seq[string]
  for p in o.args[min(1, o.args.len) .. ^1]: patterns.add "*/" & p

  # A URL needs no repository, and git does not demand one: `ls-remote` is
  # the command you reach for when there is nothing local yet.  A *name* has
  # to be looked up somewhere, and so does the default remote.
  var rem: Remote
  var program = o.val "upload-pack"
  try:
    let repo = c.repo
    rem = repo.lookupRemote(if dest.len > 0: dest else: repo.defaultRemote())
    if program.len == 0:
      program = repo.cfg.get("remote." & rem.name & ".uploadpack")
  except GittleError:
    if dest.len == 0: raise
    rem = Remote(url: dest)
  # The URL is echoed only when it was *not* given: the point is to say which
  # remote the default turned out to be.
  if dest.len == 0 and not o.has "quiet": stderr.write "From " & rem.url & "\n"

  let conn = connect(rem.url, if program.len > 0: program else: "git-upload-pack")
  defer: conn.finish()
  conn.handshake()

  let branches = o.has "branches"
  let tags = o.has "tags"
  let refsOnly = o.has "refs"
  proc keep(name: string, peeled: bool): bool =
    ## `connect.c:check_ref`, then `tail_match`.
    if branches or tags or refsOnly:
      if not name.startsWith("refs/"): return false
      if refsOnly and peeled: return false
      if (branches or tags) and
         not ((branches and name.startsWith("refs/heads/")) or
              (tags and name.startsWith("refs/tags/"))): return false
    if patterns.len == 0: return true
    for p in patterns:
      if globMatch(p, "/" & name): return true
    false

  var lines: seq[tuple[name: string, oid: Oid]]
  for r in conn.adverts:
    if keep(r.name, false): lines.add (r.name, r.oid)
    if not r.peeled.isNull and keep(r.name & "^{}", true):
      lines.add (r.name & "^{}", r.peeled)
  lines.sort(proc (a, b: tuple[name: string, oid: Oid]): int = cmp(a.name, b.name))
  for l in lines: echo $l.oid & "\t" & l.name
  if lines.len == 0 and o.has "exit-code": 2 else: 0
