# gittle

A minimal git in Nim. It has enough of git to cover the common needs of
everyday code development, is small enough to read in an afternoon, and
stays compatible enough to share a repository with real git.

- **On-disk compatible.** A gittle repository *is* a git repository. Real git
  and gittle can work on the same working tree, in any order, and neither
  notices the other.
- **29 commands** for the daily loop, whether a person or an agent is typing:
  from `init` and `add` through `merge`, `cherry-pick` and `stash` to `clone`,
  `fetch` and `push`.
- **A transport client, not a server.** gittle clones from, fetches from and
  pushes to an ordinary git host over ssh. It does not host one.
- **One static binary**, about 2.8 MB, with busybox-style `argv[0]` dispatch.
- **9,863 lines of Nim** in 65 files, with every function documented. The
  6,233 comment lines are not counted, because being readable is the point.
- **Two runtime dependencies**: zlib, which is linked in, and `diff(1)` on
  `PATH`. The edit script comes from the `diff` every Unix has; gittle does
  the rest.

## The goal

gittle implements enough of git that the most common needs during code
development are covered. It does not need every subcommand or every option.
Plenty of people have used git very effectively knowing about thirty
incantations, and gittle is built around that working set.

So when a command could be avoided by using a more basic one that gives
enough information, the basic one is what gittle has. A `log` covers what
`rev-list` would answer, `status --short` then `rm` covers `clean`, and `mv(1)`
then `add -A` covers `mv`. The set was chosen by going through 6,367 recorded
git invocations (`docs/git-cmds.txt`) and asking, for each command, whether it
was vital to development or only a different route to the same answer. The
aim is to stay under 10,000 lines of Nim while still giving enough source code
management for most basic tasks.

## Why it can be this small

git is about 313,000 lines of C, and where that bulk sits is the argument for
this project. A third of it is the command layer: options and output
formatting. Most of the rest is caches, accelerators and twenty years of
backward compatibility. The algorithms that cannot be cut are small: applying
a delta takes 94 lines, a file-level three-way merge 526, and the Myers diff
core 1,123.

A git that reads and writes the same bytes over the same wire is therefore not
a 313,000-line problem. It is a scope problem, and gittle chooses its scope
deliberately and writes down every cut:

1. **Cover typical development work, for people and for agents.** gittle is
   not a teaching toy, and its subset was not chosen for implementation
   convenience. The scope is measured against real invocations: the recorded
   sessions above, and 509 `git` calls from two projects' agent tool-call logs
   (`docs/git-tool-calls-*.md`).
2. **Small enough to read in an afternoon.** The line count is a
   *measurement*, not a cap. The point is that the whole scope fits in one
   person's head, and the count is how that gets checked.
3. **Full on-disk compatibility.** Object IDs are hashes of exact bytes, so
   "read liberally, write byte-exactly" is the one place where the cutting
   stops. A merge that gittle stopped can be concluded by `git commit`, and a
   cherry-pick that git stopped can be continued by
   `gittle cherry-pick --continue`.
4. **One of everything.** One hash (SHA-1), one ref backend (`files`), one
   diff algorithm, one merge strategy, one transport and one wire protocol
   version. When a second one is tempting, that is new scope, not a refactor.
5. **A single static binary** for a small or embedded system, with no runtime
   interpreter and no package manager.

The design rules that follow from these goals, with their reasoning, are in
[`docs/plan.md`](docs/plan.md) §3. The scope chosen for each command is in
`docs/01`–`docs/15`, and [`docs/minimize-3.md`](docs/minimize-3.md) has the
command-by-command decisions against the recorded invocations.

## Status

All 29 commands are implemented and `tests/oracle.sh` passes: **173 checks
passed, 0 failed**. The checks are differential. The same input goes through
real git and through gittle, and the comparison covers more than stdout: every
ref, reflog, config entry, index entry, object, in-progress marker and
working-tree file that either tool wrote. A `checkout` that prints the right
thing but leaves the wrong index is the failure most worth catching.

| | |
|---|---:|
| commands | 29 |
| lines of code (non-blank, non-comment) | 9,863 |
| of which engine (`src/*.nim`, 39 files) | 6,916 |
| of which commands (`src/cmd/*.nim`, 26 files) | 2,947 |
| oracle checks | 173 |
| binary, dynamic / static | 1.9 MB / 2.8 MB |

`lua/` holds a module-for-module port to LuaJIT. It has the same 29 commands
and writes the same bytes, and the same oracle judges it
(`GITTLE=lua/gittle tests/oracle.sh`). [`lua/DESIGN.md`](lua/DESIGN.md) records
how each data structure changed in the port.

## Installing

To build you need Nim 2.x and the system zlib. At run time you need a `diff`
on `PATH`; busybox's is enough. There is no package manager and no other
dependency.

```sh
git clone <this repository>
cd gittle

nim c -d:release --out:build/gittle src/gittle.nim            # links libz
nim c -d:release -d:static --out:build/gittle src/gittle.nim  # one static binary
```

`nim c` is used directly rather than `nimble`. `gittle.nimble` is metadata
only; `nim.cfg` carries the build settings (`--path:src`, `-lz`, and `-static`
under `-d:static`).

To install, copy the binary anywhere on `PATH`:

```sh
install -m 755 build/gittle ~/.local/bin/gittle
```

`main` looks at `basename(argv[0])` first, busybox-style, so two other
spellings work:

```sh
ln -s gittle ~/.local/bin/git         # a drop-in `git` on PATH
ln -s gittle ~/.local/bin/git-log     # `git-<verb>` dispatches straight to <verb>
```

### Testing

```sh
tests/oracle.sh          # differential tests against real git, sampled
tests/oracle.sh --full   # adds every object, commit and tag in the reference repository
```

The tests want a `git` **built from the git checkout that contains this
directory**, because the installed one may be years older than the tree it is
being asked to explain. `oracle.sh` finds that build and puts it on `PATH`,
which is also how `git-upload-pack` and `git-receive-pack` are found for the
transport tests. No test touches the network.

The tests also give git the options that select behavior gittle deliberately
leaves out: `--no-renames`, `--minimal`, `--diff-merges=off`,
`--no-use-mailmap`, `--diff-algorithm=minimal` and `advice.statusHints=false`.
That way each difference listed below is *tested*, not just absent.

## What is supported

There are 29 commands. `gittle <command> -h` lists every option a command
takes. The list is generated from the same table the parser reads, so a
command cannot document an option it does not have.

| Area | Commands | Notes |
|---|---|---|
| Repository | `init`, `clone`, `config` | `--bare`, `-b <branch>`. `config` works in `list`/`get`/`set`/`unset` form or the `--get`/`--unset`/`-l`/`<key> [<value>]` spelling, on the local file, the global file or a named file |
| Staging | `add` (also `stage`), `rm`, `restore`, `reset` | pathspecs with `literal`, `glob`, `icase`, `top` and `exclude` magic; `reset --soft/--mixed/--hard` |
| Inspection | `status`, `diff`, `log`, `show`, `reflog` | `status` in long, `-s` and `--porcelain` (v1) forms, plus `-z`. `diff` as a patch, `--stat`, `--numstat`, `--name-only`, `--name-status`, `-U<n>`, `-S` and `--diff-filter`, which also limit `log`. `--color` on all of them |
| History | `rev-parse`, `merge-base`, `cat-file`, `ls-files` | `log` with `--reverse`, `--first-parent`, `--left-right`, `--merges`, `--grep`/`--author` (fixed strings), `--since`/`--until` (ISO dates) and `--pretty=<format>` including `format:<fmt>`; `merge-base --is-ancestor`; `cat-file -p`/`-t`/`-s`/`-e`/`--batch` |
| Branches | `branch`, `checkout`, `switch`, `tag` | create, delete, rename, list, `--contains`; `checkout -` and `switch -` go back to the previous branch, and `merge -` merges it; upstream tracking through `-t`, shown by `branch -vv` and `status` |
| Merging | `merge`, `cherry-pick`, `revert`, `stash` | one three-way strategy, recursive over multiple merge bases, with byte-identical conflict markers. `merge`, `cherry-pick` and `revert` stop, resume and abort through the same on-disk sequencer state as git, so either tool can continue the other's. `status` recognises a rebase that git left in progress |
| Remotes | `remote`, `fetch`, `pull`, `push` | ssh and local-path URLs, protocol v0; refspecs, `--force`, `--force-with-lease`, `--prune`, `--tags`, `-u`, `--dry-run`, and deleting with a refspec |
| Working trees | — | gittle runs inside a linked worktree that git made. `checkout`, `switch` and `branch` refuse to move a branch that is checked out in another worktree. Making worktrees is left to git |

And the engine underneath them:

| | |
|---|---|
| Objects | loose and packed; packfile v2 read and write, thin packs completed, OFS and REF deltas. A received pack is fully checked: first the pack checksum, then every object's own hash, then connectivity. No ref moves until all three pass |
| Packing | deltas are **reused, never searched for**. On git's own repository, copying the existing deltas through gives a 309 MiB pack where git's search gives 304 MiB ([`docs/plan.md`](docs/plan.md) R2) |
| Index | reads v2, v3 and v4. Writes v2, or v3 when an entry needs extended flags, which is git's own rule. Handles racily-clean entries and the zeroed checksum `index.skipHash` writes |
| Refs | the `files` backend: loose refs, `packed-refs`, symrefs, reflogs, and `HEAD` in a linked worktree |
| Revisions | `HEAD~3`, `A^2`, `v1.0^{}`, `A..B`, `A...B`, `tree:path`, `:0:path`, `@{upstream}`, `@{-1}`, `HEAD@{1}`, `stash@{2}` |
| Ignore | `.gitignore` at every level, `info/exclude` and `core.excludesFile`, with git's rules for negation, anchoring, basenames and precedence |
| Hooks | `pre-commit` and `commit-msg`, honoring `core.hooksPath`. `--no-verify` skips both |
| Config | the `.gitconfig` format, multi-valued keys included (`include.path` and `includeIf` are not). Keys it reads: `core.bare`, `core.editor`, `core.excludesFile`, `core.hooksPath`, `core.logAllRefUpdates`, `user.name`, `user.email`, `init.defaultBranch`, `branch.autoSetupMerge`, `remote.pushDefault`, `status.relativePaths` and `advice.*` |
| Extensions | a general check: an unknown `extensions.*` key, or a value gittle cannot honor, makes it refuse the repository by name rather than risk corrupting it. The format specification requires exactly that |

## What is not supported

These are the large omissions, each a deliberate decision with its reasoning
written down. An option that is not supported **is refused by name** rather
than silently ignored, and the oracle checks that it is.

| Not supported | Why, and where it is written down |
|---|---|
| **Serving**: `upload-pack`, `receive-pack`, `git-shell` | Serving well needs whole-pack reuse; without it, a clone from a gittle host is about 10× the bytes. That is one piece of work, done whole or not at all. plan.md §6 decision 2 |
| **`http://`, `https://`, `git://`** | There is one transport: a program with a pipe on each end. ssh and a local path are the same code with the prefix removed. The other schemes are refused by name |
| **Commands a basic one covers**: `rebase`, `worktree`, `mv`, `clean`, `grep`, `gc`, `rev-list`, `ls-tree`, `for-each-ref`, `ls-remote`, `check-ignore`, `merge-file`, `update-ref`, `hash-object`, `write-tree` | Each has a replacement: `merge` or `cherry-pick` for `rebase`, a second `clone` for `worktree`, `mv(1)` then `add -A` for `mv`, `status --short` then `rm` for `clean`, `grep(1)` for `grep`, `log` for `rev-list`, and `git gc` itself, since a gittle repository is a git repository. [`docs/minimize-3.md`](docs/minimize-3.md) §3 |
| **Other plumbing**: `update-index`, `read-tree`, `symbolic-ref`, `commit-tree`, `pack-objects`, `index-pack`, `fsck`, `repack`, `prune`, `count-objects`, `show-ref`, `name-rev`, `verify-pack` | The engines behind the first six are part of gittle, but nothing a developer types needs them as commands. `rev-parse`, `cat-file` and `ls-files` cover what the logs actually show |
| **Shallow and partial clone**: `--depth`, `--filter`, promisor remotes | Every object must be present. `extensions.partialClone` makes gittle refuse the repository |
| **SHA-256 and the `reftable` backend** | One hash, one ref backend (plan.md R4). Both are refused at the extension check, `reftable` with the `git refs migrate` command that converts it |
| **Submodules** | Refused at the extension check; they are a whole second repository model |
| **Rename and copy detection**: `-M`, `-C` | That is about 2,000 lines of C for a similarity matrix. A rename shows as a delete and an add, and the tests pass git `--no-renames` so the difference is compared, not hidden |
| **Patch workflows**: `apply`, `am`, `format-patch`, `send-email` | First on the backlog, because `apply` unlocks the rest |
| **`blame`, `bisect`, `describe`, `shortlog`, `log --graph`** | Each one is a separate engine behind a single command. On the backlog |
| **Rarely used options**: `status --porcelain=v2`, `log --topo-order`/`--date-order`/`--parents`/`--no-walk`, `-z` in `diff`/`log`/`show`, `diff --raw`/`--no-index`, `merge-base --all`, `-s`/`--signoff`, regex patterns in `log --grep` | Each had few or no uses in the recorded invocations, and the same answer is available another way. [`docs/minimize-3.md`](docs/minimize-3.md) §8 |
| **Interactive anything**: `add -p`/`-i`, `rebase -i`, `difftool`, `mergetool`, GUIs | R6: no subsystem that exists to serve one option |
| **Combined diffs for merges**: `-c`, `--cc` | `log` and `show` print a merge with no diff, as `--diff-merges=off` does |
| **Other merge strategies**: octopus, `resolve`, `-X` options | One strategy, which refuses rather than guesses whenever the structure is ambiguous (plan.md R5) |
| **gitattributes**: textconv, clean/smudge filters, merge drivers, `eol`/`autocrlf` | Bytes go in and come out unchanged |
| **Signing and verification**: GPG, ssh signatures | Out of scope; the signing options are refused |
| **Sparse checkout, sparse index** | These speed up repositories larger than gittle targets |
| **All caches**: commit-graph, multi-pack-index, bitmaps, `.rev`, untracked cache, fsmonitor, split index | R3: every one of them is optional. gittle never reads or writes them, and their presence must not confuse it. That costs nothing, because they live in files gittle never opens |
| **Delta search**: the window/depth machinery | R2: reuse the deltas that already exist and never search for new ones. See the measurement above |
| **Most hooks** | Only `pre-commit` and `commit-msg` run. A hook that never runs is safer than one that runs at the wrong moment |
| **Approxidate**: `--since="2 weeks ago"`, `main@{2 weeks ago}`, `--date=relative` | That would be a parser of English for one spelling. Only ISO 8601 dates are accepted |
| **Revision spellings** `:/text`, `^{/regex}`, `@{push}`, `A^@`, `A^!`, `A^-<n>` | None of them appears in the logged invocations, and each needs a second walk or a second model. They are refused loudly rather than misread as a path |
| **Notes, replace, bundle, archive, filter-branch, maintenance** | Not part of the daily loop |
| **Foreign SCM bridges**: `svn`, `p4`, `cvs*` | Not in scope |
| **A pager, and credential helpers** | gittle never pages output, and ssh does the authentication |

### Three things that are deliberately not byte-identical

Everything a script reads is byte-exact: `--short`, `--porcelain`,
`--name-only`, `--numstat`, `--format`. Three things meant for people are not:

1. **On a few percent of files, diff hunks may be placed differently from
   git's.** The edit script comes from `diff(1)` and is minimal, while git also
   applies an indent heuristic that moves an ambiguous hunk. Both are correct
   patches for the same change, so the oracle compares them by *applying* them
   and by their `--numstat` counts, not byte for byte.
2. **`status` prints no `(use "git …")` advice**, and gittle prints no
   `hint:` paragraphs anywhere.
3. **gittle says `gittle`** where git says `git`.

## Layout

```
docs/     the scope inventory (01-15), the plan, the design and decision
          records, and the recorded invocations the scope was drawn from
src/      the engine (39 modules)
src/cmd/  one module per command (26)
lua/      the LuaJIT port, module for module
tests/    oracle.sh, the differential suite; selftest.nim for the pure engines
```

Start with [`docs/plan.md`](docs/plan.md). It has the goals, the eight design
rules with their reasoning, the scope and why it was chosen, the line budget,
and a decision record. [`docs/README.md`](docs/README.md) indexes the rest.

## What is next

Fixes, not scope: the command set is meant to stay at the working set above.
If scope does return, the backlog in plan.md §8 gives the order. It starts
with `apply`, which unlocks patch workflows and `am`, followed by `blame`,
`log --graph`, `bisect`, `add -p`, rename detection, `describe`, `shortlog` and
read support for reftable. Separately there is **serving** (`upload-pack`,
`receive-pack` and `git-shell` with whole-pack reuse), which would come back
as a single piece.

## License

MIT, as declared in `gittle.nimble`.
