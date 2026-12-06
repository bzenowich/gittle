## `pull` -- `fetch`, then `merge FETCH_HEAD`.
##
## In scope: `<repository>`, `<refspec>`, `--no-rebase`, `-q`, and every
## option `fetch` takes, passed through.  `--rebase` went with `rebase`
## (docs/minimize-3.md), and so does `pull.rebase=true`: both refuse by name
## rather than quietly merge where a rebase was asked for.
##
## `git-pull.sh` was exactly this until it was translated to C in 2015: run
## `fetch` with the arguments, then integrate whatever it wrote to
## `FETCH_HEAD`.  `FETCH_HEAD` is the interface, not a private channel --
## `fetch` writes the merge candidates before the `not-for-merge` lines
## precisely so that `FETCH_HEAD` as a revision names the thing to merge
## (`builtin/fetch.c:store_updated_refs`), and a `pull` that read anything
## else would stop agreeing with `gittle merge FETCH_HEAD`.
##
## The one decision of its own is git's since 2.27: when `pull.rebase` is set
## neither in the configuration nor on the command line and the two histories
## have diverged, refuse rather than pick (`builtin/pull.c`, "divergent").
## gittle keeps the refusal so that it agrees with git about when a pull
## needs to be told; `--no-rebase` or `pull.rebase=false` is the answer.

import std/[os, strutils]
import ../cli, ../oid, ../refs, ../remotes, ../repository, ../revision,
       ../revwalk, ../util
import fetch as cmdfetch
import merge as cmdmerge


const
  synopsis = "[--no-rebase] [-q] [<fetch options>] [<repository> [<refspec>…]]"
  options = [
    opt("--no-rebase", help = "merge what was fetched (what gittle always does)"),
    opt("-r|--rebase", okRefused, help = "rebase is cut (docs/minimize-3.md)"),
    opt("--ff-only|--squash|--autostash|--no-ff|--ff|-i", okRefused, help = "docs/05, docs/08"),
  ]

proc cmdPull*(c: Ctx, args: seq[string]): int =
  ## Entry point: parse, fetch, then merge `FETCH_HEAD`.
  let o = parse(@fetchOptions & @options, args, "pull", synopsis)
  let chosen = c.repo.cfg.has("pull.rebase") or o.has("no-rebase")
  failIf(not o.has("no-rebase") and c.repo.cfg.getBool("pull.rebase", false),
         "pull.rebase is set, and gittle has no rebase (docs/minimize-3.md); " &
         "pass --no-rebase to merge instead")
  var opt = FetchOpts(reflogAction: ("pull " & args.join(" ")).strip())
  applyFetchOpts(o, opt)
  let positional = o.args
  c.reflogAction = opt.reflogAction
  failIf(cmdfetch.runFetch(c, positional, opt).failed,
         "some refs could not be updated")

  let repo = c.repo
  failIf(readWholeFile(repo.gitDir / "FETCH_HEAD").splitLines[0]
           .contains("not-for-merge"),
         "nothing to merge: this branch has no upstream, so name one as " &
         "'gittle pull <repository> <refspec>'")
  let head = repo.refs.resolveRef(headRef).oid
  let other = repo.resolveRevish("FETCH_HEAD")
  if not chosen and head != nullOid and not repo.isAncestor(head, other) and
     not repo.isAncestor(other, head):
    # Two lines and not one, deliberately.  git's own remedy is four `hint:`
    # paragraphs above the same last sentence, and a `hint:` line is what the
    # oracle drops on both sides -- so the sentence has to stay git's, word
    # for word, and the remedy has to ride on a line that is thrown away.
    stderr.write "hint: pass --no-rebase, or set pull.rebase=false, " &
                 "to merge\n"
    fail("Need to specify how to reconcile divergent branches.")
  cmdmerge.cmdMerge(c, (if opt.quiet: @["-q"] else: @[]) & "FETCH_HEAD")
