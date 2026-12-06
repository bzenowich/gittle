## The ref listing `branch` and `tag` share: every ref under some prefixes,
## narrowed by name patterns and by `--contains`.
##
## git's `ref-filter.c` is around three thousand lines because one engine
## serves `for-each-ref`, `branch`, `tag` and `ls-remote`, with a format
## vocabulary of its own.  gittle had a `for-each-ref` over a slice of it until
## the third minimisation pass (docs/minimize-3.md), which cut the command:
## `branch -a` and `tag -l` answer what it was used for.  What is left is the
## selection those two still print.
##
## ## `--contains`
##
## `--contains X` keeps refs whose history includes X.  There is no one walk
## that yields "the commits that reach X", so it is a walk per ref, over a
## memo shared by the whole listing (`Reach`, below).
##
## That memo is not an optimisation to be traded away.  Every ref in one
## listing asks the same question about the same X, so a commit proved not to
## reach X for one ref is proved for all of them: with the memo a thousand refs
## cost about one walk over the history, and without it a thousand.  git keeps
## exactly this cache and for exactly this reason
## (`ref-filter.c:contains_tag_algo`).

import std/sets
import glob, objects, oid, refname, refs, repository, revwalk, util

type
  RefRow* = object
    ## One ref of a listing, and the object it finally names.  A symbolic ref
    ## reports the object at the end of the chain -- which is what both
    ## commands print -- while `rf.symTarget` still says what it pointed at.
    rf*: Ref
    oid*: Oid

  RefFilter* = object
    ## What `branch` and `tag` narrow a listing with.
    patterns*: seq[string]
    contains*: seq[Oid]   ## `--contains`

proc matchesPattern(refname: string, patterns: seq[string]): bool =
  ## `branch` and `tag` match the **short** name with an ordinary glob, which
  ## is why `tag -l 'v*'` works and `tag -l 'refs/tags/v*'` does not
  ## (`ref-filter.c:filter_pattern_match`).
  if patterns.len == 0: return true
  let short = shortenRefname(refname)
  for p in patterns:
    if globMatch(p, short, {}): return true
  false

type Reach = object
  ## One `--contains <commit>…`, answered for a whole listing.
  ##
  ## `no` is every commit some earlier ref proved cannot reach a wanted one and
  ## `yes` every ref tip that could; both survive from ref to ref, which is the
  ## amortisation.  `cutoff` is the oldest wanted commit's date: nothing older
  ## can reach it, so the walk stops there instead of at the root
  ## (`ref-filter.c:contains_tag_algo` computes the same cutoff the same way).
  ## Clock skew can therefore make gittle and git both answer "no" where a full
  ## walk would say yes; agreeing with git is the point (R8).
  wanted: HashSet[Oid]
  cutoff: int64
  yes, no: HashSet[Oid]

proc newReach(repo: Repository, wanted: seq[Oid]): Reach =
  ## The wanted commits and the oldest of their dates.
  result.cutoff = high(int64)
  for o in wanted:
    result.wanted.incl o
    result.cutoff = min(result.cutoff, repo.readCommit(o).committer.when0)

proc reaches(repo: Repository, r: var Reach, tip: Oid): bool =
  ## Does `tip`'s history include a wanted commit?
  ##
  ## Depth first with an explicit stack, because git.git's history is deeper
  ## than a recursion may go.  Two memo rules, and the second is what makes the
  ## listing cheap:
  ##
  ## * a walk that **finds** one stops at once, and only the tip is recorded --
  ##   the commits it passed through are undecided, since it stopped early;
  ## * a walk that **finishes** without finding one has proved every commit it
  ##   touched cannot reach a wanted commit, so all of them are recorded.
  ##
  ## Refs are listed in name order and release tags are mostly each other's
  ## ancestors, so the `yes` set is usually hit within a few commits of the tip.
  var stack = @[tip]
  var walked: HashSet[Oid]
  while stack.len > 0:
    let o = stack.pop()
    if o in r.no or o in walked: continue
    if o in r.wanted or o in r.yes:
      r.yes.incl tip
      return true
    let c = repo.readCommit(o)
    if c.committer.when0 < r.cutoff: r.no.incl o; continue
    walked.incl o
    for p in c.parents: stack.add p
  for o in walked: r.no.incl o
  false

proc collectRefs*(repo: Repository, prefixes: openArray[string],
                  f: RefFilter): seq[RefRow] =
  ## Every ref under one of `prefixes` that survives the filters, in name
  ## order.
  ##
  ## `prefixes` is a list because `branch -a` lists two namespaces at once and
  ## must not read the whole of `refs/` to do it.  No sort of its own is
  ## needed: `allRefs` returns each prefix sorted, and the only caller with two
  ## passes `refs/heads/` before `refs/remotes/`, which is already their order.
  var reach = if f.contains.len > 0: newReach(repo, f.contains) else: Reach()
  for prefix in prefixes:
    for rf in repo.refs.allRefs(prefix):
      if not matchesPattern(rf.name, f.patterns): continue
      var oid = rf.oid
      if rf.isSymbolic:
        let r = repo.refs.resolveRef(rf.name)
        if not r.found: continue
        oid = r.oid
      if f.contains.len > 0:
        # A ref that does not lead to a commit -- a tag of a blob -- cannot be
        # an ancestor of anything, so it fails the filter.
        var tip: Oid
        try: tip = repo.peelTo(oid, otCommit).oid
        except GittleError: continue
        if not repo.reaches(reach, tip): continue
      result.add RefRow(rf: rf, oid: oid)
