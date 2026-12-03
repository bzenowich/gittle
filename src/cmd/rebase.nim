## `rebase` -- replay a branch onto a different base.
##
## In scope (docs/08): `<upstream>`, `<branch>`, `--onto`, `-q`/`-v`, and
## `--continue`/`--skip`/`--abort`/`--quit`.
##
## ## It is cherry-pick in a loop, with a branch label moved at the end
##
## | | |
## |---|---|
## | 1 | work out which commits to replay: `<upstream>..<branch>`, oldest first, merges dropped |
## | 2 | detach HEAD at `<onto>` -- so a rebase that dies leaves the branch untouched |
## | 3 | replay each commit, exactly as `cherry-pick` does |
## | 4 | point `<branch>` at the result and re-attach HEAD to it |
##
## Step 2 is why `rebase --abort` can always work: until step 4, the branch
## still names the original commits, and aborting is `checkout <branch>`.  It
## is also why `status` says `HEAD detached` in the middle of one, and why the
## `rebase-merge` directory exists at all -- HEAD alone does not record which
## branch is being moved.
##
## ## The state directory
##
## `$GIT_DIR/rebase-merge/`, with git's file names, so that a rebase either
## tool started can be continued by the other:
##
## | | |
## |---|---|
## | `head-name` | the branch being moved, or `detached HEAD` |
## | `onto`, `orig-head` | where it is going, and where it started |
## | `git-rebase-todo` | the picks not yet done |
## | `done` | the picks already done |
## | `msgnum`, `end` | which one and how many, for `Rebasing (2/5)` |
## | `interactive` | present, and empty -- see below |
## | `message`, `author-script`, `stopped-sha` | the pick that stopped |
##
## The `interactive` file is written for a *non*-interactive rebase too, and
## that is not a mistake: since git 2.26 the merge backend runs every rebase
## through the interactive machinery, and `status` keys its report off that
## file (`wt-status.c:show_rebase_information`).  Writing it is what makes
## `status` say `interactive rebase in progress` for a plain `gittle rebase`,
## the way it does for a plain `git rebase`.
##
## ## What is cut, and the one place it shows
##
## `-i`, `--exec`, `--autosquash`, `--rebase-merges`, `--autostash`,
## `--keep-base`, `--root`, `--fork-point`, `--apply` and the strategy options
## (docs/08).  And **patch-id equivalence**: git's todo list drops commits
## whose change is already upstream by comparing patch IDs
## (`--cherry-mark`, cut in docs/04), and gittle's does not.  The consequence
## is smaller than it sounds, because such a commit replays to a tree
## identical to the one it is being replayed onto, and is dropped *then* --
## with the same message git prints.  What differs is the count in
## `Rebasing (n/m)` and the todo list `status` shows.

import std/[os, strutils]
import ../cli, ../commitobj, ../diffcore, ../ident, ../index, ../objects,
       ../oid, ../pathspec, ../refs, ../repository, ../revision, ../revwalk,
       ../sequencer, ../trees, ../util, ../worktree


const heads = refsPrefix & "heads/"

type State = object
  ## `rebase-merge/`, read back.
  headName: string        ## `refs/heads/topic`, or `detached HEAD`
  onto, origHead: Oid
  todo, done: seq[string] ## whole todo lines, current pick first in `todo`
  quiet: bool

proc todoLine(repo: Repository, oid: Oid, msg: string): string =
  ## git's own instruction format: the *full* object ID, and the subject
  ## behind a `#` because `rebase.instructionFormat` defaults to `%s` and the
  ## todo parser prefixes one (`sequencer.c:sequencer_make_script`).
  "pick " & $oid & " # " & subject(msg)

func todoOid(line: string): string =
  ## The object ID field of a `git-rebase-todo` line.
  let f = line.splitWhitespace
  if f.len >= 2: f[1] else: ""

func todoRest(line: string): string =
  ## Everything after the object ID -- `# t1` -- which is what git quotes back
  ## in `Could not apply <abbrev>... # t1`.
  let f = line.splitWhitespace
  if f.len >= 3: f[2 .. ^1].join(" ") else: ""

proc readState(repo: Repository): State =
  ## Read `rebase-merge/` back: which branch is being moved, onto what,
  ## and what is done and still to do.
  result.headName = repo.readState(rebaseDir / "head-name").strip()
  result.onto = repo.stateOid(rebaseDir / "onto")
  result.origHead = repo.stateOid(rebaseDir / "orig-head")
  result.quiet = fileExists(repo.statePath(rebaseDir / "quiet"))
  for line in repo.readState(rebaseDir / "git-rebase-todo").splitLines:
    if line.strip().len > 0: result.todo.add line
  for line in repo.readState(rebaseDir / "done").splitLines:
    if line.strip().len > 0: result.done.add line

proc writeProgress(repo: Repository, st: State, quiet, verbose: bool) =
  ## `Rebasing (2/5)`, ending in a carriage return so the next one overwrites
  ## it -- `-v` makes it a newline instead and keeps every line.
  repo.writeState(rebaseDir / "msgnum", $(st.done.len) & "\n")
  if quiet: return
  stderr.write "Rebasing (" & $st.done.len & "/" &
               $(st.done.len + st.todo.len) & ")" & (if verbose: "\n" else: "\r")

proc finish(repo: Repository, st: State, quiet: bool): int =
  ## Point the branch at what was replayed, and re-attach HEAD to it.
  let head = repo.refs.resolveRef(headRef)
  if st.headName.startsWith(heads):
    repo.refs.updateRef(st.headName, head.oid,
                        msg = "rebase (finish): " & st.headName & " onto " &
                              $st.onto)
    repo.refs.writeSymRef(headRef, st.headName,
                          msg = "rebase (finish): returning to " & st.headName)
  repo.removeState(rebaseDir)
  if not quiet:
    stderr.write "Successfully rebased and updated " &
                 (if st.headName.len > 0: st.headName else: "HEAD") & ".\n"
  0

proc writeTodo(repo: Repository, st: State) =
  ## `git-rebase-todo` and what is already `done`.  One shape twice: whole
  ## lines, newline-terminated, and an *empty* file rather than a missing one
  ## when the list is empty -- `status` distinguishes the two.
  for (name, lines) in [("git-rebase-todo", st.todo), ("done", st.done)]:
    repo.writeState(rebaseDir / name,
                    lines.join("\n") & (if lines.len > 0: "\n" else: ""))

proc stopHere(repo: Repository, st: State, pick: Oid, line: string,
              msg: string, author: Ident) =
  ## Record everything `--continue` will need, and say so.
  ##
  ## Two lines announce the same failure, and both are git's: the `error:`
  ## comes from the pick machinery, which does not know it is inside a rebase,
  ## and the `Could not apply` from the rebase loop, which quotes the todo
  ## line rather than the subject.
  repo.writeTodo(st)
  repo.writeState(rebaseDir / "message", msg)
  # And in `MERGE_MSG` as well: a user who resolves the conflict and runs
  # `commit` rather than `rebase --continue` gets the same message.
  repo.writeState("MERGE_MSG", msg)
  repo.writeState(rebaseDir / "stopped-sha", $pick & "\n")
  # The author is kept as shell assignments because git's `am` backend sourced
  # this file; the merge backend only parses it, but the format is the format.
  repo.writeState(rebaseDir / "author-script",
    "GIT_AUTHOR_NAME='" & author.name & "'\n" &
    "GIT_AUTHOR_EMAIL='" & author.email & "'\n" &
    "GIT_AUTHOR_DATE='@" & $author.when0 & " " & formatTz(author.tzOffset) & "'\n")
  repo.writeState("REBASE_HEAD", $pick & "\n")
  stderr.write "error: could not apply " &
               repo.uniqueAbbrev(pick, repo.autoAbbrev) & "... " &
               subject(msg) & "\n"
  repo.conflictAdvice("rebase")
  stderr.write "Could not apply " & repo.uniqueAbbrev(pick, repo.autoAbbrev) &
               "... " & line.todoRest & "\n"

proc replay(c: Ctx, st0: State, quiet, verbose: bool): int =
  ## Run the todo list until it is empty or something stops it.
  let repo = c.repo
  var st = st0
  let idx = readIndex(repo.indexPath)
  while st.todo.len > 0:
    let line = st.todo[0]
    st.todo = st.todo[1 .. ^1]
    st.done.add line
    let pick = repo.resolveCommittish(line.todoOid)
    let cm = repo.readCommit(pick)
    repo.writeProgress(st, quiet, verbose)

    let parentTree = if cm.parents.len == 1:
                       repo.peelTo(cm.parents[0], otTree).oid
                     else: nullOid
    let res = repo.applyThreeWay(idx, parentTree, cm.tree,
                repo.uniqueAbbrev(pick, repo.autoAbbrev) & " (" &
                subject(cm.message) & ")")
    if res.refused:
      # Only an untracked file in the way can get here -- the tree was clean
      # when the rebase started.  git stops the rebase at this pick; gittle
      # still gives up the way `merge` does (recorded as not yet matched).
      stderr.write "Merge with strategy ort failed.\n"
      return 2
    reportMerge(res)
    idx.writeIndex()
    if res.conflicts > 0:
      repo.stopHere(st, pick, line, cm.message & res.conflictComments, cm.author)
      return 1

    let head = repo.refs.resolveRef(headRef)
    # A commit whose change was already upstream replays to the tree it was
    # replayed onto.  git drops it rather than recording an empty commit, and
    # says which one it dropped (`sequencer.c:allow_empty`).
    if repo.writeTree(idx) == repo.peelTo(head.oid, otTree).oid:
      stderr.write "dropping " & $pick & " " & subject(cm.message) &
                   " -- patch contents already upstream\n"
      continue
    discard repo.commitOnHead(idx, @[head.oid], cm.author, cm.message,
                              "rebase (pick): " & subject(cm.message))
  repo.finish(st, quiet)

const
  synopsis = "[--onto <newbase>] [-q|-v] [<upstream>] [<branch>]\n--continue | --skip | --abort | --quit"
  options = [
    opt("--onto", okValue, arg = "<newbase>", help = "replay onto this commit rather than <upstream>"),
    opt("-q|--quiet", help = "say nothing"),
    opt("-v|--verbose", help = "report each step"),
    opt("--continue", help = "go on after resolving conflicts"),
    opt("--skip", help = "drop the current commit and go on"),
    opt("--abort", help = "undo the rebase entirely"),
    opt("--quit", help = "forget the rebase, keeping the tree as it is"),
    opt("-i|--interactive|-r|--rebase-merges|-x|--exec|--autosquash|--no-autosquash|" &
        "--autostash|--no-autostash|--update-refs|--no-update-refs|--keep-base|--root|" &
        "--fork-point|--no-fork-point|-m|--merge|--apply|-s|--strategy|-X|--strategy-option|" &
        "--ignore-whitespace|--whitespace|--empty|--keep-empty|--no-keep-empty|" &
        "--reapply-cherry-picks|--no-reapply-cherry-picks|--no-ff|--force-rebase|-f|" &
        "--edit-todo|--show-current-patch|--committer-date-is-author-date|--ignore-date|" &
        "--reset-author-date|--signoff|--trailer|-S|--gpg-sign|--no-gpg-sign|--verify|" &
        "--no-verify|--stat|-n|--no-stat|--rerere-autoupdate|--no-rerere-autoupdate",
        okRefused, help = "docs/08"),
  ]

proc cmdRebase*(c: Ctx, argv: seq[string]): int =
  ## Entry point: parse, then continue/skip/abort/quit a stopped rebase,
  ## or start one: detach at `onto`, pick each commit, put the branch
  ## back.
  let o = parse(options, argv, "rebase", synopsis)
  var quiet, verbose = false
  for (k, _) in o.occurrences:
    if k == "quiet": (quiet = true; verbose = false)
    elif k == "verbose": (verbose = true; quiet = false)
  let onto = o.val "onto"
  let cont = o.has "continue"
  let skip = o.has "skip"
  let abort = o.has "abort"
  let quit0 = o.has "quit"
  let rest = o.args
  let repo = c.repo
  failIf(repo.workTree.len == 0, "rebase is not possible in a bare repository")
  let idx = readIndex(repo.indexPath)

  # ---- the four state verbs
  if cont or skip or abort or quit0:
    failIf(not dirExists(repo.statePath(rebaseDir)), "no rebase in progress")
    var st = repo.readState()
    if quit0:
      # `REBASE_HEAD` survives: git forgets the rebase without forgetting
      # which commit it had stopped on.
      repo.removeState(rebaseDir, "AUTO_MERGE")
      return 0
    if abort:
      # Back to where the branch was, and back onto the branch: until `finish`
      # ran, the branch never moved, so this really is a checkout.  ORIG_HEAD
      # is left alone -- it already names the tip this rebase started from,
      # which is the thing worth being able to get back to.
      repo.restoreTo(idx, st.origHead)
      if st.headName.startsWith(heads):
        repo.refs.updateRef(st.headName, st.origHead)
        repo.refs.writeSymRef(headRef, st.headName,
                              msg = "rebase (abort): returning to " & st.headName)
      else:
        repo.refs.updateRef(headRef, st.origHead, noDeref = true,
                            msg = "rebase (abort): returning to " & $st.origHead)
      repo.removeState(rebaseDir, "REBASE_HEAD", "AUTO_MERGE", "MERGE_MSG")
      return 0

    if cont:
      # Not the `add/rm` advice the other commands give: rebase checks by
      # *refreshing the index*, and what it reports is that refresh's own
      # complaint, on standard output (`builtin/rebase.c`, ACTION_CONTINUE).
      var unmerged = false
      var last = ""
      for e in idx.entries:
        if e.stage != 0 and e.path != last:
          last = e.path
          unmerged = true
          echo e.path & ": needs merge"
      if unmerged:
        echo "You must edit all merge conflicts and then\nmark them as " &
             "resolved using gittle add"
        return 1
      # Nothing staged means the user committed the resolution by hand before
      # running `--continue`, and committing again would record an empty
      # commit (`sequencer.c:commit_staged_changes` asks the same question).
      let stopped = repo.stateOid("REBASE_HEAD")
      if not stopped.isNull and
         repo.writeTree(idx) != repo.peelTo(repo.refs.resolveRef(headRef).oid,
                                            otTree).oid:
        let cm = repo.readCommit(stopped)
        let head = repo.refs.resolveRef(headRef)
        let newOid = repo.commitOnHead(idx, @[head.oid], cm.author,
          cleanupMessage(repo.readState(rebaseDir / "message"),
                         dropComments = true),
          "rebase (continue): " & subject(cm.message))
        repo.summarizeCommit(newOid)
    else:
      # `--skip`: throw away the half-applied pick and go on to the next.
      repo.restoreTo(idx, repo.refs.resolveRef(headRef).oid)
    repo.removeState("REBASE_HEAD", "AUTO_MERGE", "MERGE_MSG")
    return c.replay(st, quiet or st.quiet, verbose)

  repo.refuseIfInProgress(idx, "rebase")

  # ---- a fresh rebase
  # `<branch>` names a branch to move, and it becomes HEAD for the duration:
  # the ref is expanded now so that `head-name` can record it in full.
  var branchName = repo.headRefName
  if rest.len > 1:
    let d = repo.refs.dwimRef(rest[1])
    branchName = if d.found: d.full else: rest[1]
  let branchTip = if rest.len > 1: repo.resolveCommittish(rest[1])
                  else: repo.refs.resolveRef(headRef).oid
  var upstreamName = if rest.len > 0: rest[0] else: ""
  if upstreamName.len == 0:
    let up = repo.upstreamRef(repo.headRefName)
    failIf(up.len == 0, "there is no tracking information for the current " &
           "branch: name the <upstream> to rebase against")
    upstreamName = up
  let upstream = repo.resolveCommittish(upstreamName)
  let ontoName = if onto.len > 0: onto else: upstreamName
  let ontoOid = repo.resolveCommittish(ontoName)
  # Before "is up to date", as git checks it (`builtin/rebase.c`, after the
  # upstream is resolved and before `can_fast_forward`).
  let head0 = repo.refs.resolveRef(headRef)
  if repo.requireCleanWorkTree(idx, (if head0.found:
       repo.flatten(repo.peelTo(head0.oid, otTree).oid) else: TreeMap()),
       "rebase"):
    return 1

  # Nothing to do: the branch already contains everything `onto` does, so
  # replaying would put every commit back where it is
  # (`builtin/rebase.c:can_fast_forward`).
  if repo.isAncestor(ontoOid, branchTip):
    if not quiet:
      if branchName.startsWith(heads):
        echo "Current branch " & branchName[heads.len .. ^1] & " is up to date."
      else:
        echo "HEAD is up to date."
    return 0

  # The commits to replay: what the branch has that upstream does not, oldest
  # first, merges dropped -- a merge has no single parent to diff against.
  let w = newRevWalk(repo)
  w.order = roTopo
  w.maxParents = 1
  w.push(branchTip)
  w.push(upstream, uninteresting = true)
  var picks: seq[Oid]
  for e in w.walk: picks.add e.oid

  var st = State(headName: (if branchName.startsWith(heads): branchName
                            else: "detached HEAD"),
                 onto: ontoOid, origHead: branchTip, quiet: quiet)
  for k in countdown(picks.high, 0):
    st.todo.add repo.todoLine(picks[k], repo.readCommit(picks[k]).message)

  # Detach at `onto` before anything is replayed.  Everything after this can
  # be undone by putting the branch back, which is exactly what `--abort` does.
  let head = repo.refs.resolveRef(headRef)
  let plan = repo.planTwoWay(idx, repo.flatten(repo.peelTo(head.oid, otTree).oid),
                             repo.flatten(repo.peelTo(ontoOid, otTree).oid),
                             force = false)
  if plan.refused("checkout"):
    # The detach is a checkout, and git's refusal says so
    # (`builtin/rebase.c`, `reset_head` with `RESET_HEAD_DETACH`).
    stderr.write "error: could not detach HEAD\n"
    return 1
  repo.writeState("ORIG_HEAD", $branchTip & "\n")
  repo.applyPlan(idx, plan, repo.flatten(repo.peelTo(ontoOid, otTree).oid))
  idx.writeIndex()
  if verbose:
    # `-v` implies `--stat`: what the new base brings that the old one did
    # not, so the user can see what they are rebasing onto.
    let mb = repo.mergeBase(ontoOid, branchTip)
    echo "Changes from " & $mb & " to " & $ontoOid & ":"
    stdout.write repo.mergeSummary(pairsTreeTree(repo,
      repo.peelTo(mb, otTree).oid, repo.peelTo(ontoOid, otTree).oid,
      parsePathspec(@[])))
    stdout.flushFile()
  repo.refs.updateRef(headRef, ontoOid, noDeref = true,
                      msg = (if c.reflogAction.len > 0: c.reflogAction else: "rebase") &
                            " (start): checkout " & ontoName)

  repo.writeState(rebaseDir / "head-name", st.headName & "\n")
  repo.writeState(rebaseDir / "onto", $ontoOid & "\n")
  repo.writeState(rebaseDir / "orig-head", $branchTip & "\n")
  repo.writeState(rebaseDir / "interactive", "")
  repo.writeState(rebaseDir / "end", $st.todo.len & "\n")
  repo.writeState(rebaseDir / "msgnum", "0\n")
  repo.writeTodo(st)
  if quiet: repo.writeState(rebaseDir / "quiet", "")
  c.replay(st, quiet, verbose)
