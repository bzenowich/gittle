## `log` -- show commit history.
##
## Phase 4 landed the walk and the formatting, phase 5 the diff and the
## limiting patterns, and phase 6 the rest of docs/04 -- git's `rev-list`
## option surface, parsed in `revision.nim`.  What is left in this file is
## what a bare walk does not do: the pretty formats and the patch underneath
## each commit.
##
## ## What separates a commit from its diff
##
## One blank line, unless the format is `oneline`, in which case none
## (`log-tree.c:log_tree_diff_flush`).  And when `--stat` and `-p` are asked
## for *together*, a `---` goes on that line -- which is the only place in
## git's output where the two formats interact.
##
## **A merge commit gets no diff at all.**  The combined-diff formats (`-c`,
## `--cc`) are cut in docs/03, and `--diff-merges=off` -- what git did by
## default before 1.5 -- is the behavior that leaves.
##
## ## Telling a revision from a path
##
## `gittle log foo` is ambiguous, and git resolves it by trying: if `foo` names
## an object it is a revision, otherwise if it is a file it is a path,
## otherwise it is an error naming both possibilities.  `--` settles it, which
## is why scripts should use it and why the error message says so.

import std/strutils
import ../cli, ../commitobj, ../diffcore, ../ident, ../oid, ../pretty,
       ../repository, ../revision, ../revwalk, ../util


type Limiters = object
  ## `--grep`, `--author` and `--committer`, and how they combine.
  ##
  ## Measured against git rather than read off the manual (R8): patterns of
  ## **different kinds are AND-ed** -- `--author=A --committer=B` selects
  ## commits matching both, and matches nothing when nobody is both -- while
  ## repeated patterns of the *same* kind are OR-ed.  git's two switches over
  ## that rule, `--all-match` (AND the message group too) and `--invert-grep`,
  ## are cut: neither occurs in the tool-call logs of docs/minimize.md §2.2,
  ## and both refuse by name (docs/minimize-2.md §B4).
  ##
  ## Patterns are **fixed strings** (docs/minimize-3.md §7.4): git's are
  ## regular expressions, and for a pattern with no operator in it the two
  ## select the same commits.  A pattern that has one is refused unless `-F`
  ## says it is meant literally -- matching it as a string would quietly
  ## answer a different question than git does.
  grep, author, committer: seq[string]
  icase: bool

proc fixedPattern(pat: string, literal: bool): string =
  ## Check one pattern: without `-F`, a regex operator means the user wanted a
  ## regular expression, which gittle no longer has.
  ## A `.` is let through and matched literally: it is in every e-mail
  ## address, and git's `.` matches a superset of what a literal one does.
  failIf(not literal and pat.contains({'[', ']', '(', ')', '*', '+', '?',
                                       '{', '}', '|', '^', '$', '\\'}),
         "'" & pat & "' contains a regular-expression operator; gittle matches " &
         "fixed strings only (docs/minimize-3.md), so add -F to search for it literally")
  pat

proc anyMatch(l: Limiters, pats: seq[string], s: string): bool =
  ## Does any pattern occur in `s` (ASCII case folded under `-i`)?
  let hay = if l.icase: s.toLowerAscii else: s
  for p in pats:
    if hay.contains(if l.icase: p.toLowerAscii else: p): return true
  false

proc selects(l: Limiters, c: Commit): bool =
  ## The identity a pattern is matched against is `Name <email>`, which is the
  ## `author` header with its timestamp removed (`grep.c:strip_timestamp`).
  if l.author.len > 0 and
     not l.anyMatch(l.author, c.author.name & " <" & c.author.email & ">"):
    return false
  if l.committer.len > 0 and
     not l.anyMatch(l.committer, c.committer.name & " <" & c.committer.email & ">"):
    return false
  if l.grep.len > 0 and not l.anyMatch(l.grep, c.message): return false
  true

const
  synopsis = "[<options>] [<commit>…] [[--] <path>…]"
  options = [
    opt("--full-diff|--follow|--graph|--min-parents|--max-parents|--ancestry-path|--cherry-pick|--cherry-mark|--boundary|--simplify-by-decoration|--simplify-merges|--objects|--walk-reflogs|--author-date-order|--topo-order|--date-order|--parents|--no-walk|--do-walk|--children|--source", okRefused, help = "docs/04, docs/07, docs/minimize-3.md"),
    opt("--oneline", help = "one line per commit: abbreviated ID and subject"),
    opt("--abbrev-commit|--no-abbrev-commit|--all-match|--invert-grep",
        okRefused, help = "docs/minimize-2.md §B4"),
    opt("--relative-date", okRefused, help = "docs/minimize.md §3"),
    opt("--decorate", okOptValue, arg = "[=short|no|auto]", help = "show the refs at each commit"),
    opt("--no-decorate"),
    opt("--abbrev", okValue, arg = "<n>", help = "abbreviate object IDs to <n> digits"),
    opt("--date", okValue, arg = "<format>", help = "the date format"),
    opt("--pretty|--format", okOptValue, key = "format", arg = "[=<format>]",
        noValue = "medium",
        help = "the commit format: oneline, medium, full, fuller, raw, format:<fmt>"),
    opt("--grep", okValue, arg = "<string>", help = "commits whose message contains it; repeatable"),
    opt("--author", okValue, arg = "<string>", help = "commits whose author contains it"),
    opt("--committer", okValue, arg = "<string>", help = "commits whose committer contains it"),
    opt("-i|--regexp-ignore-case", help = "match case-insensitively"),
    opt("-F|--fixed-strings", help = "take a pattern with regex operators literally"),
    opt("-E|--extended-regexp|-G|--basic-regexp|-P|--perl-regexp", okRefused,
        help = "patterns are fixed strings (docs/minimize-3.md)"),
  ]

proc cmdLog*(c: Ctx, args: seq[string]): int =
  ## Entry point: parse, replay the walk options and revisions in order,
  ## then walk and print each commit that the limiters admit.
  let repo = c.repo
  let p = parse(@options & @walkOptions & @diffOptions, args, "log", synopsis,
                numeric = true, abbrev = false)
  let w = newRevWalk(repo)
  var ri = initRevInput()
  var opts = PrettyOpts(kind: pkMedium, now: dateNow())
  var decorateMode = "auto"
  var abbrevLen = 0
  var dopts = defaultDiffOpts()
  dopts.color = isTty()   # git's `color.ui=auto`; `--color`/`--no-color` below can override
  applyDiffOpts(p, dopts)
  var lim = Limiters()
  var greps, authors, committers: seq[string]
  var fixed = false
  # In order: a revision, a walk option and `--not` all depend on what came
  # before them.
  for (k, v) in p.occurrences:
    if k == "": w.addRevisionArg(ri, v)
    elif k == "--": ri.seenDashDash = true
    elif w.applyWalkOpt(ri, k, v): discard
    else:
      case k
      of "parents": opts.showParents = true
      of "oneline": (opts.kind = pkOneline; opts.abbrevCommit = true)
      of "no-decorate": decorateMode = "no"
      of "decorate": decorateMode = if v.len == 0: "short" else: v
      of "abbrev": abbrevLen = abbrevArg(v)
      of "date": opts.dateMode = parseDateMode(v)
      of "format": parsePretty(v, opts)
      of "grep": greps.add v
      of "author": authors.add v
      of "committer": committers.add v
      of "regexp-ignore-case": lim.icase = true
      of "fixed-strings": fixed = true
      else: discard
  for g in greps: lim.grep.add fixedPattern(g, fixed)
  for g in authors: lim.author.add fixedPattern(g, fixed)
  for g in committers: lim.committer.add fixedPattern(g, fixed)

  failIf(decorateMode notin ["short", "full", "auto", "no"],
         "invalid --decorate argument: " & decorateMode)
  failIf(decorateMode == "full",
         "--decorate=full is out of scope for gittle v1 (docs/07)")
  opts.decorate = decorateMode == "short" or (decorateMode == "auto" and isTty())

  # An abbreviation is a *minimum* that `uniqueAbbrev` lengthens until it names
  # one object, and the default minimum scales with the repository -- seven in
  # a small one, ten in the git repository next door.
  opts.abbrev = if abbrevLen > 0: abbrevLen else: repo.autoAbbrev
  # git has one `--abbrev`, shared by the commit header and the diff's `index`
  # line, so the value has to reach both option sets.
  if abbrevLen > 0: dopts.abbrev = abbrevLen

  w.finishRevInput(ri)
  let ps = w.paths

  # `--no-walk` shows the named commits and stops; it is how `rev-list` is used
  # to format a list of commits somebody already has.
  # `log` shows no diff unless one was asked for, which is the one place it
  # differs from `show`.  Tracked separately from `-s`, because `-s --stat`
  # *is* a request for a diff -- and `-s` alone is not: it prints nothing,
  # not even the blank line that would introduce a diff.
  let wantDiff = dopts.formats.card > 0 and dopts.formats != {dfNone}
  checkDiffOpts(dopts)
  opts.nulTerminate = dopts.nulTerminate

  # `-S` and `--diff-filter` limit the *commits*, not only the pairs under
  # them: a commit none of whose pairs survive is not shown at all
  # (`log-tree.c:log_tree_commit` prints the header only once the diff has
  # something in it, unless `always_show_header`, which only `show` sets).
  # A merge has no diff here, so it never survives either.
  let diffLimits = dopts.pickaxe.len > 0 or
                   (dopts.filter.len > 0 and dopts.filter != "*")

  proc diffOf(commit: Commit): tuple[text: string, changed: bool] =
    ## The commit's diff against its parent, after the filters.
    ##
    ## A merge has none: the combined formats are cut (docs/03), so there is
    ## nothing to show against several parents at once.  A root commit is
    ## diffed against the empty tree, which is what the null object ID means
    ## to `pairsTreeTree`.
    if commit.parents.len > 1: return
    let old = if commit.parents.len == 1:
                repo.peelTo(commit.parents[0], otTree).oid
              else: nullOid
    renderDiff(repo, pairsTreeTree(repo, old, commit.tree, ps), dopts)

  proc render(o: Oid, commit: Commit, parents: seq[Oid], left: bool,
              d: tuple[text: string, changed: bool]): string =
    ## One commit, and the diff `d` under it if any format was asked for.
    # The parents handed in are the *pruned* ones under a pathspec (revwalk.nim
    # says why they are not rewritten), which is what `%P` and `Merge:` print.
    var c = commit
    c.parents = parents
    # The `<`/`>` mark has a space after it, and sits immediately before the
    # object name (`log-tree.c:put_revision_mark`).
    result = formatOne(repo, o, c, opts,
                       mark = if not ri.leftRight: ""
                              elif left: "< " else: "> ")
    if not wantDiff or not d.changed: return
    # One blank line between the message and the diff, and none after a
    # `oneline` header or an empty format (`log-tree.c:log_tree_diff_flush`).
    # `---` goes on that line when a stat and a patch were both asked for --
    # the only place the two formats interact.
    if opts.kind != pkOneline and not opts.emptyFormat:
      if dfStat in dopts.formats and dfPatch in dopts.formats: result.add "---"
      result.add "\n"
    result.add d.text

  var entries: seq[string]
  var shown = 0
  var skipped = 0
  for e in w.walk:
    if not lim.selects(e.commit): continue
    # The two counts differ under `-S`, and git is the measure (R8).
    # `--skip` is spent in the walk, before any diff, so it counts commits the
    # pickaxe goes on to hide; `-n` counts only what is shown, because
    # `builtin/log.c:cmd_log_walk` gives the walk one more commit each time
    # `log_tree_commit` shows nothing.  Except under `--reverse`: there the
    # walk has already handed over its `-n` commits, reversed, before any of
    # them is diffed, so `--reverse -n2 -S x` can show none at all.
    if skipped < ri.skip:
      inc skipped
      continue
    if ri.maxCount >= 0 and shown >= ri.maxCount: break
    let d = if wantDiff or diffLimits: diffOf(e.commit) else: ("", false)
    if diffLimits and not d.changed:
      if ri.reverse: inc shown
      continue
    inc shown
    entries.add render(e.oid, e.commit, e.parents, e.left, d)

  if ri.reverse:
    for k in 0 ..< entries.len div 2:
      swap(entries[k], entries[entries.high - k])

  let sep = entrySeparator(opts.kind, dopts.nulTerminate)
  for k, e in entries:
    if k > 0: stdout.write sep
    stdout.write e
  stdout.flushFile()
  0
