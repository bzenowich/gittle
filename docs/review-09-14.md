# Reliability review, 2026-09-14

Status: **findings only, nothing fixed.** A review of v1 as it stands at
`e07c944`, for reliability: what can corrupt or lose a repository, what
hostile or malformed input does, and what `tests/oracle.sh` cannot see.

How it was done: three reviews in parallel (write durability, untrusted
input, test coverage) against a release build, with system git 2.43 as the
comparison. `oracle.sh` itself could **not** be run: the reference checkout
and `../git` were absent from the environment. Each finding says how it is
known:

- **reproduced** — seen with `build/gittle` in a scratch repository;
- **re-checked** — reproduced a second time, independently of the review that found it;
- **from the code** — read, not run.

Probes used git 2.43, not the 2.55 the oracle is built from; a behaviour
difference listed in §2 should be confirmed against `../git` before it is
treated as a bug.

---

## 1. What to fix

### 1.1 Critical

**C1. No path validation on checkout: a hostile repository writes outside
the work tree, or into `.git`.** *Re-checked.*

`objects.nim:225` (`treeEntries`) accepts any entry name — `..`, `.git`,
`.GIT`, names containing `/`. `repository.nim:382` joins it onto the work
tree and `worktree.nim:164` (`writeWorkingPath`) writes it with no check
that the result stays inside the tree or out of the gitdir. git rejects all
of these in `read-cache.c:verify_path` and `fsck.c`.

- A tree with `.git/hooks/pre-commit` (mode 100755): `gittle clone -b evil
  file://…` installed the hook, and the next `gittle commit` ran it. Real
  git refuses the checkout. The same write happens through `reset --hard`,
  `checkout`, `switch`, `merge` and `pull` — it is not clone-only.
- An entry named `..` holding a file: `gittle checkout` wrote the file
  above the repository and exited 0.
- `.GIT` is written as-is; on a case-insensitive filesystem that is the
  gitdir. NTFS/HFS spellings (`git~1`, `.git ` , `.gi‌t`) are unchecked.
- A symlink `a` and a tree `a/` in the same commit: uncaught
  `OSError: File exists`, a Nim traceback rather than a `fatal:`. There is
  no defence against writing *through* a symlink created earlier in the
  same checkout (CVE-2021-21300 class).

Fix: a `verifyPath` mirroring `verify_path` (reject `.`, `..`, `.git` in any
case and its NTFS/HFS variants, absolute paths, control characters), called
(a) in `indexpack.nim` for every tree, so a bad pack is refused at fetch time
the way git's fsck refuses it, and (b) before every working-tree write.
`writeWorkingPath` should also refuse a symlinked leading directory (git's
`has_symlink_leading_path`) and turn `OSError` into a `fail`.

**C2. A full disk truncates files and reports success.** *Re-checked.*

Nim 2.2's `close` discards `fclose`'s error unless built with
`-d:nimPreviewCheckedClose` (`lib/std/syncio.nim`). A file smaller than the
~4 KB stdio buffer fails only at `fclose`, so `writeFile` never raises.

- Re-checked: under `trap '' XFSZ; ulimit -f 2`, `gittle config set` cut a
  2,382-byte config to 2,048 bytes, **deleting 7 of its 100 keys, and exited
  0**. With a 4,882-byte config it exited 128 — but the file was already
  truncated, because config is rewritten in place (`config.nim:348,392`),
  not through a lock and rename.
- Reproduced: `gittle add` replaced a good index with 1,024 bytes and left
  a corrupt loose object, exit 0. `writeLoose` skips an object that already
  exists, so the corrupt one is never rewritten.
- Reproduced: `gittle merge-file -p` dropped "theirs" and reported a clean
  merge, because the temp files for `diff(1)` (`diff.nim:152`) were
  truncated. With a full `$TMPDIR`, `merge` would commit the wrong content.
- Also unchecked: `util.nim:202` (`writeFileAtomic`: loose objects, `.idx`),
  `index.nim:337`, `refs.nim:593` (packed-refs), `sequencer.nim:65`,
  `stash.nim:120`, `worktree.nim:185`. Ref locks already check
  (`refs.nim:556-557`).

Fix: `-d:nimPreviewCheckedClose` in `nim.cfg`, or one checked write-and-close
helper used everywhere; and config, packed-refs and the stash reflog written
through `<file>.lock` and a rename.

### 1.2 High

**H1. The index is locked only while it is written, not while it is read
for modification.** *Reproduced.* `index.nim:329` takes `index.lock` inside
`writeIndex`; `readIndex` (`reset.nim:78`, `merge.nim:155`, …) takes none.

- Lost update: a `git add g` run from `GIT_EDITOR` during `gittle commit -a`
  is undone when gittle writes back its stale index. git refuses, holding
  the lock.
- Work before the lock: with a stale `index.lock`, `gittle checkout one`
  rewrote `a`, deleted `b`, then failed on the lock (128) with HEAD
  unmoved; `status` shows ` M a` / ` D b`. git fails before touching anything.

Fix: take the lock when reading the index for writing
(`repo_hold_locked_index`), commit it in `writeIndex`, roll back on any
exception.

**H2. Changes staged by `pre-commit` are ignored, and under `-a` lost.**
*Reproduced.* The tree is written at `commit.nim:218`, the hook runs at
`:246`, and `:293` overwrites the index. With a hook doing
`echo fixed > f; git add f`, git commits `fixed`; gittle commits `dirty`.
Fix: re-read the index after the hook and build the tree then
(`builtin/commit.c:prepare_to_commit`).

**H3. Deleting a ref can resurrect its packed value.** *Reproduced.*
`refs.nim:800-814` unlinks the loose ref, then rewrites `packed-refs`. With
`topic` packed at A, loose at B, and `packed-refs.lock` held,
`gittle branch -D topic` exits 128 and `topic` now points at **A**. git leaves
B. `fetch --prune` and push deletes share the path. Fix: lock packed-refs in
`prepare`, rewrite it first, unlink loose refs last — git's order.

**H4. `stash drop` can lose every stash.** *Reproduced.* `stash.nim:109-120`
deletes `logs/refs/stash` before `updateRef`, then rewrites it unlocked. With
3 stashes and `refs/stash.lock` present, `stash drop stash@{1}` exits 128 and
`stash list` is empty. Fix: write the new log to a lock file, update the ref,
rename the log into place; delete nothing before the update succeeds.

### 1.3 Medium

**M1. Checkout fails halfway when an untracked file is in the way.**
*Reproduced.* `planTwoWay` (`worktree.nim:99-118`) checks only the exact
path. Target has `a2` and `d/f`, work tree has an untracked file `d`: gittle
writes `a2`, then fails (128). The reverse (untracked `d/work.txt` where `d`
becomes a file) also fails mid-way rather than refusing. git refuses both
before writing.

**M2. A multi-ref transaction can end half-applied.** *From the code.* Lock
contents are written in `commit` (`refs.nim:807`), not `prepare`, so a write
error on the Nth ref leaves refs 1..N-1 renamed. Write the locks in
`prepare`; make `commit` only rename.

**M3. Nothing is fsynced, and `gc` deletes right after an unsynced pack
lands.** *From the code.* No `fsync` anywhere in `src/`; `gc.nim:185-199`
unlinks loose objects and old packs straight after `installPack`. Power loss
at that moment can lose history. At minimum fsync the pack, the idx and
`objects/pack/` before unlinking. (Not checked against git's `core.fsync`
defaults.)

**M4. `rebase` detaches HEAD before recording the rebase.** *From the
code.* `rebase.nim:351-362` detaches; `head-name`, `onto`, `orig-head` are
written at `:366-368`. A failure between leaves a detached HEAD with nothing
for `--abort` to use. Write the state first.

**M5. A corrupt `.idx` crashes with SIGSEGV.** *Reproduced by byte-flip
fuzzing*, in `status`, `log` and `cat-file`. `openPack`
(`packfile.nim:123-165`) does not check that the fanout is monotonic, the idx
checksum, or that offsets are in range.

**M6. Declared object sizes are unbounded.** *From the code; no crafted
pack was served.* `packfile.nim:244-250` decodes the size varint with no
bound; `zlib.nim:139,142` then does `newString(<declared size>)`, and
`packfile.nim:329` (`applyDelta`) does the same for a delta's result size.
`indexpack.nim:161` inflates every fetched object before any hash check, so a
checksum-valid pack declaring ~2^60 bytes is an `OutOfMemDefect` — uncaught,
since `main` catches only `GittleError` and `IOError`. Clamp against remaining
pack bytes, or inflate into a growing buffer.

**M7. An ssh host beginning with `-` reaches `ssh` as an option.**
*Reproduced with a fake `ssh`.* `transport.nim` (`connect`, ~379-408) builds
`ssh … host cmd` with no check; `ssh://-oProxyCommand=…/x` passes
`-oProxyCommand=…` as argv (CVE-2017-1000117 class; git's `connect.c` dies on
"strange hostname"). Current OpenSSH rejects the hostname, but gittle should
not rely on that. A local path beginning with `-` likewise becomes an option
to `git-upload-pack`. Fix: `failIf` on a leading `-` in host or path.

### 1.4 Lower

- `hooks.nim:51`: the forked child calls `quit(127)`, which runs exit
  handlers and flushes stdio buffers shared with the parent; it should be
  `exitnow(127)`.
- No `/bin/sh` fallback for a hook without `#!`, which git has.
- `util.nim:203`: `doAssert chmod` raises a Defect, bypassing
  `except CatchableError` and leaving the temp file.
- Nothing removes `.lock` files on Ctrl-C or on a Defect.
- No `safe.directory` ownership check. `core.pager`, `core.sshCommand` and
  `GIT_SSH_COMMAND` are not honoured, which is safer than git; C1's fix
  closes the clone-then-hook route.

### 1.5 What held up

Loose-object, pack, index (v2–v4, extensions), config, packed-refs and
pkt-line parsing all gave clean `gittle:` fatals on every malformed input
tried. Delta handling is safe: ofs-delta bases must precede
(`packfile.nim:264`), ref-delta depth is capped at 200, copy/insert bounds
are checked. Ref locks use `O_EXCL`, refuse rather than wait, and clean up on
abort. Loose objects and packs go to a temp file and are renamed. A fetched
pack is verified before any ref moves, and a failed clone removes what it
created. `worktree remove`, `rm`, `mv` and `clean` refuse where git does;
`merge` does not overwrite untracked files; permission errors exit 128.
`refname.nim` mirrors `check_refname_format` and is enforced on fetch
destinations (`remotes.nim:223`) and transactions (`refs.nim:645`).

---

## 2. Behaviour differences no fixture reaches

Found by probing input shapes that never appear in `oracle.sh`; against git
2.43, to be confirmed against `../git`.

| shape | gittle | git |
|---|---|---|
| tracked file replaced by a directory | `diff --stat` dies (128, "cannot read …/f"); `status -s` ` M f` + `?? f/`; `diff --raw` shows 100755 | ` D f` |
| symlink replaced by a directory | ` T l` | ` D l` |
| gitlink changed in a commit | `diff`/`show` print the commit object as a blob | `+Subproject commit <oid>` |
| intent-to-add entry (`add -N`) | `write-tree` includes an empty blob — **a different tree, an R1 violation**; `status` `AM` | ` A` |
| `core.fileMode=false` | ignored: ` M` after a chmod; not recorded as a cut | clean |
| unborn HEAD, `diff --cached` | exit 128 | exit 0 |
| index with REUC | dropped on write (`index.nim:315`), though REUC is not a cache | kept |
| `log -p --color` | `commit` header uncoloured | coloured |

---

## 3. The test suite

### 3.1 Harness bugs that can hide a failure

1. **`oracle.sh:2697` is dead.** "A lease that does not hold" assigns `PREP`
   and never calls `p8mut`. *Re-checked.*
2. **`gate` (383-390) never uses `st`.** Every `gate 0` case passes if gittle
   crashes. *Re-checked.*
3. **472-474:** any refusal other than "invalid ref name" is read as "the name
   is valid".
4. **Trailing newlines are never compared.** `ro1`, `p6mut`, `p8mut`, `p10`
   capture with `$(…)` (1654, 1735, 2559, 2588, 3041).
5. **No `pipefail`.** Pipes into `sha1sum`/`md5sum` (298, 1129, 1369, 1384)
   drop both tools' exit statuses. The hunkless filter `grep -v '^[@+ -]'`
   (1368, 1383) also removes indented commit bodies, `---`/`+++` headers and
   `--stat` lines from every `-p` comparison.
6. **`PREP` is silenced (1733, 2586)** and nothing asserts the prepared state
   exists. If both tools fail `PREP` the same way, the test is quietly a
   different test.
7. **Counts are printed, never asserted.** The heredoc loops (858, 2089, 2709)
   share stdin with gittle; a command that starts reading stdin would swallow
   the rest of the list.
8. **Refusal greps match only the option name** (1195, 2031, 2094); `-s`,
   `-e`, `-v` match almost any usage text. git's exit code 129 is never checked.
9. **`p6state` (1679) misses** empty directories, permission bits other than
   `x`, index flags and the cache tree, `AUTO_MERGE` and `sequencer/opts`, and
   runs `git fsck` on none of the `p6mut` copies (only 7 `fsck_after` runs).
10. **The environment is not isolated.** No `HOME`, `GIT_CONFIG_NOSYSTEM`,
    `GIT_CONFIG_GLOBAL`, `XDG_CONFIG_HOME`, `LC_ALL`, `TZ`, `umask`,
    `GIT_EDITOR`, `</dev/null`. Both tools read the developer's `~/.gitconfig`.
    `revert HEAD` (2383) opens an editor in git only on a tty, in gittle always.
    `GIT_EDITOR=:` is refused by gittle (`hooks.nim:90`), so pin `true`.
    `--date=local` is effectively untested under one `TZ`. The ERE `regerror`
    text (1618) will differ between a musl static build and glibc git.
11. **CI.** Line 114 exits without `../.git` — there is no fixture-only mode.
    Line 31 silently falls back to whatever git is on `PATH`. No `timeout`, so
    a transport deadlock hangs the suite. The static build and busybox `diff`
    are never tested.
12. **`selftest.nim:7`** documents `-b` and `--ignore-space-at-eol`, which the
    parser takes as file names; `selftest diff` is never called.
13. **`build_history` (1022)** does `cd "$1"` in the main shell — the hazard
    the comment at 1537-1540 warns about.

### 3.2 Coverage

**Zero coverage:** `stage`; the global options `--git-dir`, `--work-tree`,
`--bare`, `-P` and `GIT_DIR`; `version`, `help`; `git-<verb>` argv[0]
dispatch; `config --global`; `--color` on diff, status, branch and `log -p`;
`--decorate`; `commit -e`/`--no-edit`; `merge -e`/`--no-edit`;
`cherry-pick --skip`; `push --receive-pack`; `pull --no-rebase`;
`rev-list --stdin`; `cat-file --batch=<fmt>`.

**Refused options:** ~285 `okRefused` spellings declared, ~85 tested. Every
one was run by hand and does refuse; nothing asserts it.

**Thin:** `diff` has ~0 direct forms of 67 options (about 20 only through
`log`); `grep` 0/21 refused spellings; `init` 6 forms; `pull` 7; `switch` 7;
`reflog` 7; `write-tree` 5; `mv` and `clean` compare state but not output;
`update-ref` and `commit` check only that the exit status is non-zero.

**Input shapes never in a fixture:** file↔directory and symlink↔directory
type changes; gitlinks; `add -N`, assume-unchanged, UNTR, REUC; a v4 index
*written* by gittle; `core.quotePath` and `core.autocrlf` (documented cuts,
unasserted); NFD, non-UTF-8, and names with newline, tab or a leading `-`;
very deep paths and anything over 2 GiB; the pack large-offset table,
ref-deltas, deep delta chains, commit-graph, midx, bitmaps; shallow
repositories; dangling symrefs, `refs/remotes/origin/HEAD`, `a` vs `a/b`
ref conflicts; octopus merges outside the reference repository; timezones
beyond +0000/+0100/+0200; commit `encoding` headers; racy-git timestamps.

**Categories missing entirely:** fault injection (held locks, SIGKILL
mid-command, ENOSPC, a corrupt pack from the server), concurrency, parser
fuzzing, sanitizer or debug-build runs, performance, and cross-tool resume
(`$GITX` is always the tool under test).

### 3.3 What to add, by value per effort

1. **A hostile-repository fixture.** Trees built with
   `hash-object -t tree --literally` holding `.git`, `.GIT`, `..`, `a/b` as one
   name, a symlink beside a same-named tree, an absolute name. For `clone`,
   `checkout` and `reset --hard`: gittle exits non-zero, nothing is written
   above a sentinel directory, `.git/hooks` is unchanged — and git refuses the
   same input. Plus `selftest verifyPath` over a table of names. Catches C1.
2. **A hermetic preamble and the §3.1 fixes.** `HOME=$WORK/home`,
   `GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL`, `LC_ALL=C`, `TZ=UTC`,
   `umask 022`, `GIT_EDITOR=true`, `exec </dev/null`, `timeout` around each
   tool call; call `p8mut` at 2697; check `st` in `gate`; `set -o pipefail`;
   capture with a sentinel (`$(…; echo .)`); an optional `PREPCHECK`.
3. **Fault injection through `p6mut`.** A pre-created `.lock` for index, HEAD,
   packed-refs, config and `refs/stash`, and `ulimit -f` for a full disk,
   across checkout, reset, merge, add, stash, rebase, `branch -D`,
   `config set`, `merge-file`. Assert `p6state` is unchanged and
   `git fsck --strict` is clean. Catches C2, H1, H3, H4.
4. **Transport faults** through the existing `--upload-pack` wrapper (line
   2535): the server dies mid-pack, a pack byte flipped, a bad trailer, an
   enormous declared size. No ref moves, fsck clean. Tests the index-pack
   claim nothing tests today, and M6.
5. **Type changes** in `status_all` and `p6mut`: file↔dir, symlink↔dir,
   file↔symlink, through status, diff, `add -A`, `commit -a`, checkout,
   `reset --hard`, stash. Catches §2's first rows and M1.
6. **Gitlinks and git-made index shapes.** Reuse `$GL` (line 2632) for add,
   change, remove of a gitlink under `ro1` and `p6mut`; `PREP`s that create
   `add -N`, assume-unchanged, v4, `core.untrackedCache` and REUC, then write
   with gittle and compare trees — and check `git checkout -m <path>` still
   works afterwards.
7. **Cross-tool resume.** A `P6CROSS=1` mode in which `PREP` runs with the
   *other* tool, over the merge, cherry-pick, revert, rebase and stash `PREP`s
   already in the file. The claim is that the two states are interchangeable.
8. **Hooks:** a `pre-commit` that stages a change, with and without `-a`.
   Catches H2.
9. **A generated refusal sweep.** Extract `opt(…, okRefused)` rows from `src`;
   for each, assert non-zero exit, the out-of-scope message, and `p6state`
   unchanged. A lint that every accepted spelling appears in `oracle.sh`.
10. **Parser fuzzing through `selftest` subcommands** — index, idx, pkt-line,
    config, commit/tag headers, refspec — mutating real inputs under
    `-d:debug` or a sanitizer build; fail on a signal or a Defect. Catches M5.
    Random `rev-parse` expressions compared through `p6ro`.
11. **A filename and content fixture:** NFD, `\xff`, newline, tab, leading
    `-`, 100-deep paths, CRLF, empty files, through `status_all`, grep, add,
    clean, mv, rm; assert the documented cuts behave as documented.
12. **Ref and pack shapes:** unborn HEAD across every command, dangling
    symref, `origin/HEAD`, a loose ref shadowing a packed one, `a` vs `a/b`;
    `index-pack --index-version=2,0x10`, `repack -adf --depth=250`,
    `pack.useDeltaBaseOffset=false`, commit-graph/midx/bitmaps present, read
    with `cat-file --batch`.
13. **Kill injection:** `timeout -s KILL` at varying delays over mutating
    commands; afterwards `git fsck` passes and `gittle status` works.
14. **A CI matrix:** a fixture-only mode when `REFREPO` is absent; the
    `-d:static` build with busybox `diff` on `PATH`; `SECONDS` per section
    as a performance canary.

---

## 4. Order of work

C1 first: it is small, bounded, and the only finding that runs code on
someone else's say-so; §3.3 item 1 lands with it. Then C2 (checked close,
config and packed-refs through lock files) with item 3, which also covers
H1, H3 and H4. The §3.1 harness bugs next, before any new section is
trusted to pass.
