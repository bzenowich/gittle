# gittle: Nim vs LuaJIT

The LuaJIT port in this directory is a module-for-module translation of the
Nim tree in `../src` (DESIGN.md has the conventions and the data-structure
choices). This file records how the two compare: correctness, lines of code,
speed and memory. Measured 2026-12-02 on x86-64 Linux 6.17, LuaJIT 2.1,
Nim build `-d:release`, git 2.98.0-rc0 built from the reference tree.

## Correctness

`tests/oracle.sh` run against each build, on the same reference repository:

| build | passed | failed |
|---|---|---|
| Nim (`build/gittle`) | 172 | 0 |
| LuaJIT (`lua/gittle`) | 172 | 0 |

The two reports are identical line for line. That is after the third
minimisation pass (docs/minimize-3.md), whose cut commands took their checks
with them; before it both builds passed 190. The first measurement was 178
passed and 2 failed on both builds. Both failures were `--parents` under a
pathspec, and the twelve new checks come from the bug-fix round below.

### Bugs found by the port, and fixed in both trees

Porting a program line by line is a close reading, and a second reading
compared against git finds what the first one missed. Each bug below was
confirmed against git, fixed in the Nim and the Lua alike, and given an oracle
check:

- **Uncommitted edits lost.** `merge`, `cherry-pick`, `revert` and `rebase`
  overwrote locally modified files that the merge did not touch.
  `mergetree.applyMerge` asked `upToDate`, which also requires the working file
  to match the index. It now skips paths left at ours. It also refuses up front
  where git does (`stagedChanges`, `requireCleanWorkTree`), with git's exit
  codes 2, 128 and 1.
- **Rev-walk.**
  - `--parents` with a pathspec went wrong in three separate ways.
  - `--branches`, `--tags` and `--remotes` ignored their globs.
  - `log` with every revision excluded fell back to HEAD.
  - `--decorate` skipped `origin/HEAD` and used the wrong order.
- **Paths and the work tree.**
  - Bracket classes in wildmatch failed 80 of git's own test patterns.
  - A nested repository did not show in `status` as `?? nested/`.
  - A file replaced by a directory did not show as ` D`.
  - Removing a working path is no longer recursive, and warns as git does.
- **Config, dates and options.**
  - Continuation lines in config values.
  - A relative `core.hooksPath`.
  - ISO dates with offsets.
  - git's messages and exit code 128 for a bad integer option.
- **Transport.**
  - A thin pack whose bases were themselves deltas.
  - `[::1]` in a URL.
- **Output.**
  - An empty `--format=` printed a header.
  - `stash push <path>` stashed everything.
  - `commit --amend` with an empty message went ahead.
  - The "Cherry-pick currently in progress" status was missing.

### Every command in `docs/git-cmds.txt`

That file lists 3,361 distinct git command lines. They were replayed through
git and gittle, 6,367 runs in all, on a fixture repository built to have the
refs and paths each line names. For commands that write, each tool ran in its
own fresh copy and the two states were compared. Both builds give the same
result on every line.

| outcome | runs |
|---|---|
| same exit status, output and state | 4,325 (68%) |
| both fail: the fixture lacks something the command needs | 1,275 |
| gittle refuses a command or option it does not have | 275 |
| output differs | 137 |
| state differs (almost all git's auto-gc or absolute paths) | 332 |
| gittle fails where git succeeds | 16 |
| gittle accepts what git rejects | 7 |

Most refusals are scope cuts: `submodule`, `describe`, `archive`, `apply`,
`tag --contains`, `log --graph` and `grep -A`. The largest everyday gap is
regular expressions: 93 of the 143 `grep` and `log --grep` runs use basic
regex syntax (`\|`, a literal `(`), and gittle takes extended syntax only.
`docs/review-12-05.md` has the findings in full.
This replay predates the third minimisation pass (docs/minimize-3.md), which
cut `grep` and fifteen other commands and made `log --grep` match fixed
strings, so a pattern with a regular-expression operator now refuses unless
`-F` is given.

Beyond the oracle, the porting agents compared the two builds directly on
roughly 1,500 more cases, every one byte-identical:

- the plumbing: about 230 cases;
- log, show, diff and grep: about 150 forms;
- 400 random three-way merges;
- the index and branch commands: 476 runs comparing full repository state;
- merge, pick, rebase and stash: 176 oracle cases plus about 100 more, including
  a conflict stopped by one build and continued by the other;
- clone, fetch, push and gc: 11 scenarios, each with two servers and two clients.

The LuaLS type check (`check.sh`, lua-language-server 3.13.5, `--checklevel=Warning`)
is clean over all 83 files, before and after the line-count pass below, and
over the 68 left after the third minimisation pass.

## Lines of code

Non-blank, non-comment lines, the way the Nim tree counts them
(`tools/loc.sh`; LuaLS `---@` annotations count as comments, as they are to
the VM):

| | engine | commands | total | raw lines |
|---|---|---|---|---|
| Nim | 6,919 | 2,922 | **9,841** | 17,481 |
| LuaJIT | 8,414 | 3,297 | **11,711** | 18,671 |

That is after the third minimisation pass (docs/minimize-3.md), which cut
sixteen commands from both trees and left 29; before it the two stood at Nim
11,636 and Lua 13,813 (below). The Lua is 19% longer, the same ratio as before
the cut. Two causes explain all of it:

- **1,853 lines are a bare `end`.** Lua closes every block with a keyword; Nim
  uses indentation. That is 16% of the Lua total and carries no logic.
- **496 lines replace Nim's standard library.** `sys.lua` (335) declares and
  wraps the libc calls through the FFI: stat, directories, mmap, posix_spawn and
  pipes. `str.lua` (91) and `path.lua` (70) cover `strutils` and `os`.

Without those two, the Lua is 9,362 lines against Nim's 9,841, about 5%
shorter. Measured in statements, the two languages are about equally dense for
this program. Per module the ratio runs from 0.69 (`objects`, whose tree
iterator is shorter as a stateless generic-`for`) to 1.8 (`util`, which
reimplements pieces of `times` and `strutils`).

On top of the code are 1,916 lines of LuaLS type annotations: the price of type
checking a dynamically typed language. Nim's types are part of the code it
counts.

### The line-count pass

The bug-fix round grew the trees to Nim 11,636 and Lua 14,435. A pass over the
Lua then took it to 13,813, 622 lines (4%) shorter, without changing what any
line does:

| change | lines |
|---|---|
| several `require`s on one `local` line | 407 |
| a block with one short statement on one line | 120 |
| 17 exported functions nothing called, and 6 exports only used inside their own module | 50 |
| helpers written twice, now once (`headOid`, `be32`, `pathField`, splitting at `--`, `uniqueAbbrev`'s default length) | 28 |
| two loops that are one Lua pattern (`config` value quoting, the `^N`/`~N` suffix) | 17 |

Changes that were considered and left out:

- turning `if`/`elseif` chains into tables, and `goto continue`, which read
  worse;
- packing more statements per line;
- rewriting `config.scanLines`, which had just been made to match git;
- `util.sortStable`, whose length is a performance fix;
- `pretty.breakDown`, which has to handle dates that `os.date` refuses.

The first two changes are layout, which Nim's indentation already avoids.
The rest would apply to the Nim tree too; it has not been surveyed for them.

| | Nim | LuaJIT |
|---|---|---|
| What ships | one 2.2 MiB static binary | 828 KB of source, plus `luajit` and `libz` |
| Build step | `nim c` (~30 s) | none |

## Speed and memory

`tools/bench.sh -n 3` (plus `--heavy` for the clone) on git.git: about 82k
commits and 425k objects in one 330 MiB pack. Each figure is the best of three
runs as wall time, and the peak RSS of that run. Both gittles mmap the pack the
same way. The `rev-list`, `ls-tree`, `grep` and `hash-object` rows were measured
before the third minimisation pass (docs/minimize-3.md) cut those commands;
they are kept because they still measure the engines underneath.

| workload | git | gittle (Nim) | gittle (LuaJIT) | Lua/Nim time | Lua/Nim RAM |
|---|---|---|---|---|---|
| startup (`version`) | 0.00s / 4.1 MiB | 0.00s / 2.2 MiB | 0.00s / 2.8 MiB | ~ | 1.31x |
| `rev-parse HEAD` | 0.00s / 4.5 MiB | 0.00s / 2.7 MiB | 0.00s / 3.6 MiB | ~ | 1.33x |
| `cat-file -p HEAD` | 0.00s / 5.1 MiB | 0.00s / 2.9 MiB | 0.00s / 3.9 MiB | ~ | 1.35x |
| `cat-file --batch`, 20k objects | 0.21s / 24.4 MiB | 0.33s / 23.3 MiB | 0.45s / 24.7 MiB | 1.36x | 1.06x |
| `cat-file --batch-check`, 20k | 0.02s / 23.9 MiB | 0.15s / 22.0 MiB | 0.25s / 23.8 MiB | 1.67x | 1.08x |
| `log -n 2000` | 0.03s / 18.0 MiB | 0.15s / 21.8 MiB | 0.28s / 22.7 MiB | 1.87x | 1.04x |
| `log --format=%H`, all commits | 0.90s / 66.6 MiB | 4.20s / 76.4 MiB | 5.15s / 134.4 MiB | 1.23x | 1.76x |
| `log -p -n 200` | 0.10s / 42.4 MiB | 1.23s / 52.0 MiB | 2.14s / 78.4 MiB | 1.74x | 1.51x |
| `rev-list --all` (before the cut) | 0.85s / 67.2 MiB | 4.35s / 80.1 MiB | 5.18s / 138.8 MiB | 1.19x | 1.73x |
| `rev-list --objects HEAD` (before the cut) | 5.25s / 392.8 MiB | 21.19s / 396.7 MiB | 32.47s / 532.7 MiB | 1.53x | 1.34x |
| `ls-tree -r HEAD` (before the cut) | 0.00s / 19.4 MiB | 0.00s / 17.6 MiB | 0.02s / 19.4 MiB | ~ | 1.10x |
| `ls-files` | 0.00s / 5.4 MiB | 0.00s / 4.6 MiB | 0.02s / 7.4 MiB | ~ | 1.59x |
| `status` | 0.01s / 6.9 MiB | 3.17s / 65.0 MiB | 3.70s / 84.7 MiB | 1.17x | 1.30x |
| `diff --stat v2.40.0 v2.45.0` | 0.46s / 90.3 MiB | 4.38s / 95.7 MiB | 4.37s / 133.9 MiB | 1.00x | 1.40x |
| `grep -n strbuf_addf` (before the cut) | 0.08s / 9.8 MiB | 0.42s / 56.6 MiB | 0.40s / 59.0 MiB | 0.95x | 1.04x |
| `hash-object`, 100 MB (before the cut) | 0.35s / 99.5 MiB | 0.77s / 97.6 MiB | 0.24s / 98.5 MiB | **0.31x** | 1.01x |
| `clone file://`, full | 32.6s / 518 MiB | 104.3s / 518 MiB | 72.9s / 621 MiB | **0.70x** | 1.20x |

### Reading the numbers

- **Startup is a wash.** LuaJIT starts in a few milliseconds and loads only the
  modules a verb needs: commands are `require`d lazily from the dispatch table.
  The fixed cost is about 0.7 MiB more resident memory than the static Nim
  binary.
- **Walking history is 1.2–1.9x slower.** `log`, `rev-list` and `cat-file`
  allocate a Lua table or string per commit, tree entry or object, where Nim
  fills an `object` in a `seq`. The JIT compiles the loops well, so what is
  left is mostly allocation and GC.
- **Memory is 1.0–1.8x.** Where the data is a mapped pack or a file, the two
  are within 10%. Where it is a table per commit (`rev-list --all`, `log` over
  every commit), LuaJIT's ~140 MiB against Nim's ~80 MiB is the cost of hash
  tables keyed by 20-byte strings, against Nim's packed objects. DESIGN.md
  records the places where this was reduced with parallel arrays and bitmasks.
- **The LuaJIT build is faster where the work is SHA-1.** Its SHA-1 is
  generated as unrolled source and JIT-compiled at 420 MB/s, against the Nim
  build's ~130 MB/s. `hash-object` is 3.2x faster, and a full clone, which
  hashes every byte it indexes, is 1.4x faster. The Nim build would get the
  same from the same unrolling; this is a difference between two SHA-1
  implementations, not between the two languages.
- **git is 3–40x faster than either.** That is the measure of what both
  gittles cut: commit-graph files, bitmaps, a tree diff that skips equal
  subtrees, an in-process diff, threads.

### Performance bugs found by comparing

Three were found by profiling the port (`tools/prof.lua`, LuaJIT's sampling
profiler). Each is fixed and recorded in DESIGN.md:

1. **`fork()` per `diff(1)`.** Forking copies the page tables of the whole
   process, and with a mapped 330 MiB pack that is expensive. `diff --stat`
   across a release spent 9 s in the kernel. Switching `sys.spawn` to
   `posix_spawn` (glibc's `clone(CLONE_VFORK)`) took it from 11.6 s to 4.4 s,
   level with Nim. Nim's `execCmdEx` had always used `posix_spawn`: `strace`
   shows `clone3(CLONE_VM|CLONE_VFORK)` and then `/bin/sh -c diff ...`. The Lua
   port now uses the same mechanism and skips the shell, since it passes an
   argument vector.
2. **Reading a file holds it twice.** `f:read("*a")` grows a buffer and then
   copies it into a string, so `hash-object` peaked at 194 MiB for a 100 MB file.
   It now hashes from an `mmap` and peaks at 98 MiB.
3. **Hot paths that defeat the JIT.**
   - A `pairs` copy in every diff pair: `next` is not compiled.
   - A `gsub`-based `oid.hex`: an FFI buffer is 11x faster.
   - A `require` inside `canonMode`.
   - A stable sort that did a full merge on already-sorted input.

   Together these took `log -p` from 3.5x Nim to 1.7x Nim.

### What is left on the table

Deliberately so, to keep this a comparison of one design in two languages:

- **The tree diff flattens both whole trees for every commit**, about 4,700
  entries a side on git.git, in both builds. Skipping subtrees whose IDs match
  would speed up `log -p` and `diff` in both by an order of magnitude.
- **Loose-before-packed lookup** stats a loose path for every object read, in
  both builds (git's order, `repository.readObject`).
- **Per-commit tables in the walk** could become FFI structs indexed by a
  commit number. That would bring `rev-list --all` memory to Nim's level, at a
  real cost in readability.

## Tools

| | |
|---|---|
| `gittle` | the launcher: `lua/gittle <verb> ...`, or symlink it as `git-<verb>` |
| `check.sh` | the LuaLS type check; prints `file:line: [code] message`, exits 1 on any problem |
| `tools/loc.sh` | the line counts above |
| `tools/bench.sh [-n RUNS] [--heavy] [regex]` | the speed and memory table |
| `tools/prof.lua <jp-opts> <out> <args>` | one command under LuaJIT's profiler |
| `GITTLE=$PWD/lua/gittle tests/oracle.sh` | the oracle, against the port |
