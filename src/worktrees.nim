## Linked working trees: one repository, several checkouts -- read, not made.
##
## ## What is on disk
##
## A linked worktree is two directories that point at each other.  Under the
## repository, one administrative directory per worktree:
##
## ```
## .git/worktrees/<id>/
##     gitdir      /abs/path/to/<worktree>/.git    <- and a trailing newline
##     commondir   ../..                           <- back to the real .git
##     HEAD        ref: refs/heads/topic
##     index                                       <- its own, always
##     refs/                                       <- for its private refs
##     logs/HEAD
##     locked                                      <- while it is being made
## ```
##
## and in the worktree itself a `.git` **file**, not a directory:
##
## ```
## gitdir: /abs/path/to/.git/worktrees/<id>
## ```
##
## `<id>` is the basename of the worktree's path, made into a legal refname
## component and suffixed with a number if that is taken.  It is a label and
## nothing more -- `move` does not change it, so an id and a path agree only
## by coincidence after the first rename.
##
## ## Why the split is where it is
##
## Everything that is *about the history* -- objects, `refs/heads`, `refs/tags`
## -- is shared, and everything that is *about a checkout* -- HEAD, the index,
## the in-progress markers, `logs/HEAD` -- is per worktree.  That division is
## already built into [refs.nim](refs.nim) (`isPerWorktreeRef`) and
## [repository.nim](repository.nim) (`commonDir` beside `gitDir`), which is how
## gittle *runs* inside a linked worktree.
##
## gittle no longer *makes* them: the `worktree` command was cut in the third
## minimisation pass (docs/minimize-3.md), and a second checkout is a second
## `clone file://`.  But git makes them -- so do the tools that drive git --
## and a repository gittle works in may have several.
##
## ## The one invariant worth naming
##
## **A branch is checked out in at most one worktree.**  Two worktrees on one
## branch would let a commit in either move the ref under the other, and the
## second would find its own HEAD describing a tree it does not have.  So
## `checkedOutAt` is consulted by `checkout` and `switch`, and by `branch -d`
## and `branch -f` -- one question, asked wherever a branch could move under
## another worktree.

import std/[os, strutils]
import repository, util

proc headRefIn(gitDir: string): string =
  ## The branch some worktree's HEAD names, or "" when it is detached.
  let text = readIfExists(gitDir / "HEAD").strip()
  if text.startsWith("ref:"): text[4 .. ^1].strip() else: ""

proc checkedOutAt*(repo: Repository, refName: string): string =
  ## Which worktree has this branch checked out, or "".  Includes the current
  ## one: `branch -d` refuses the branch you are standing on for the same
  ## reason it refuses one another worktree is standing on
  ## (`branch.c:branch_checked_out`).
  ##
  ## The main worktree first, then the linked ones in the order `walkDir`
  ## gives -- the order does not matter, since at most one can match.  A bare
  ## repository's HEAD names no checkout, and a linked worktree's path is
  ## its `gitdir` file less the trailing `/.git` (`worktree.c:get_worktrees`).
  if not repo.cfg.getBool("core.bare", false) and
     headRefIn(repo.commonDir) == refName:
    var p = repo.commonDir.absolutePath.normalizedPath
    if p.endsWith("/.git"): p.setLen(p.len - 5)
    return p
  for kind, dir in walkDir(repo.commonDir / "worktrees", checkDir = false):
    if kind notin {pcDir, pcLinkToDir} or headRefIn(dir) != refName: continue
    var target = readIfExists(dir / "gitdir").strip()
    if target.len == 0: continue
    if not isAbsolute(target): target = (dir / target).normalizedPath
    if target.endsWith("/.git"): target.setLen(target.len - 5)
    return target
  ""
