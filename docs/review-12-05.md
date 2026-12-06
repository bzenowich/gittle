# Command replay review, 2026-12-05

Status: **findings only.** The bugs this replay found on its first pass are
already fixed, in `eaee285` (§6). What remains is listed in §1–§2 and has not
been fixed.

**Update, the same day:** [`minimize-3.md`](minimize-3.md) answered part of
this review by cutting rather than fixing. With `grep` gone and `log --grep`
matching fixed strings, **C2** no longer applies: a BRE operator is refused
by name, with `-F` as the way through. **C5** is down to its one `diff` run,
since the eleven `grep` runs went with `grep`. In **C7**, the `worktree prune`
and `rev-list --count` rows went with their commands. §3's list of missing
commands is longer now, by design: §3 of `minimize-3.md` gives the basic
command that replaces each one.

This review takes every git command line in `docs/git-cmds.txt`, the commands
Claude ran in the p4gui project between 2026-10-20 and 2026-12-02. It runs each
one through git and through gittle, and compares what comes back.
[`review-10-03.md`](review-10-03.md) did the same for an earlier set of
transcripts, and it only replayed read-only commands. This one also replays
the commands that write.

How it was done:

1. **Extraction.** The file holds 6,367 git invocations. They reduce to
   **3,361 distinct command lines**. Before running, each line was normalised:
   a leading `-C <dir>` dropped, shell redirections and anything after a pipe
   removed, and `-c key=value` kept.
2. **Fixture.** A scratch repository built to suit the commands. Every branch,
   tag, remote branch and path that a command names was created. It has a bare
   `origin` and 38 commits. Hex object IDs in the commands
   were mapped, stably, onto fixture commits of the same prefix length. Author and
   committer dates were fixed at `1800000000 +0000`.
3. **Replay.** Each line was run through the oracle git (2.98.0-rc0, built from
   the reference tree) and through `build/gittle`. Read-only commands shared
   one copy of the fixture per tool. A command that writes ran in a fresh copy
   per tool, and the two copies were then compared whole, except for
   `objects/` and the index. The run compared exit status, stdout, and that
   state hash.
4. **Triage.** Every class below was read by hand. Where a finding cites git's
   behavior, it was run against the oracle binary; where it cites git's
   source, the citation is to the reference tree.

The verdicts, for the current tree (`cbf8197`):

| verdict | distinct | runs | meaning |
|---|---|---|---|
| same | 1,757 | 4,325 (68%) | exit status, stdout and state all match |
| both fail | 990 | 1,275 | both exit non-zero, mostly because the fixture lacks what the line needs (§5) |
| refused | 187 | 275 | gittle names the command or option as cut (§3, §4) |
| output differs | 111 | 137 | |
| state differs | 298 | 332 | almost all artifacts (§5) |
| gittle fails | 11 | 16 | git exits 0, gittle does not |
| gittle accepts | 7 | 7 | git refuses, gittle exits 0 |

"Both fail" is not all agreement. In **277 of those lines (280 runs)**, the
two exit codes differ, and those differences are §1's C2 to C5.

The replay was then run a second time, against the LuaJIT port (`lua/gittle`),
and the per-line results were compared with the Nim build's (§7).

---

## 1. Bugs

### C1. `--stat` does not fit 80 columns — 134 runs

`show --stat`, `diff --stat` and `log --stat`: **108 of the 111 "output
differs" lines.** gittle pads every name to the longest name and then gives
the bar at least ten columns (`src/diffcore.nim:615`). With a long path in the
diff, every line runs past 80 columns.

git budgets the line (`diff.c:show_stats`). The total width is
`--stat=<width>`, or `term_columns()`, which is 80 when stdout is not a
terminal. If the names and the bar do not both fit, the name part gets at most
5/8 of the width. A name longer than that is cut from the left to the next
`/` and prefixed `...`. The fix is a port of that allocation, about twenty
lines in each tree.

### C2. Basic regular expressions — 70 runs

91 of the 191 `grep` and `log --grep` runs use a BRE operator, most often
`\|`. gittle takes only extended syntax. After U6 (`review-10-03.md`) it
refuses a BRE-only operator rather than misreading it.

- `grep` with `\|`: 62 runs. git exits 1 (no match in the fixture), gittle
  exits 128 with the refusal. Every one of them is classed as "both fail",
  which hides it.
- `log --grep` with `\|`: 5 runs, "gittle fails".
- A literal `(` in a BRE pattern, such as `grep -n "confirm("`: 3 runs. ERE
  reads the `(` as a group, and gittle fails with `Unmatched ( or \(`.

This is the most common breakage in the file, ahead of any missing command.
Refusing is honest, but it does not help someone who types git's default
syntax. Translating BRE to ERE before compiling is a small table, and it would
not be a second regex engine (R4):

- BRE's `\|`, `\(`, `\)`, `\{`, `\}`, `\+` and `\?` drop their backslash;
- BRE's plain `(`, `)`, `{`, `}`, `+`, `?` and `|`, which are literal there,
  gain one.

### C3. `commit <pathspec>` that matches nothing exits 128, git exits 1 — 187 runs

git's message and gittle's agree. Only the exit status differs. For a partial
commit (`commit <paths>`), git's `builtin/commit.c:prepare_index` calls
`exit(1)` when `list_paths` reports an unmatched pathspec. With `-i` it exits
128 instead (same function, line 460). gittle's `failIf` in
`src/cmd/commit.nim:91` always gives 128.

The run count overstates how often this happens by hand. Most of the 187 are
`commit -F - <<'EOF'` lines, where the replay passed the message's words as
arguments. The behavior is real all the same, and a script that checks for
exit 1 sees the difference.

### C4. Usage errors exit 128, git exits 129 — 15 runs

git's `parse-options` exits 129 for an unknown option or a usage error
(`usage_with_options`). gittle exits 128 for both.

- 11 runs are an unknown option, such as `commit -O`. These are again mostly
  heredoc words.
- 4 runs are usage errors: `merge-base --is-ancestor` with no arguments, and
  `branch --contains` with an invalid name.

The fix is one exit status for usage errors, in `cli`.

### C5. Words before an explicit `--` are taken as paths — 13 runs

With `--` present, everything before it must be a revision.
`grep -n Gainfactor release-v1.2.0 -- '*.py'` fails in git with "unable to
resolve revision" (exit 128). The same goes for `diff A B -- <paths>` ("bad
revision"). In the fixture, `release-v1.2.0` is a file, and gittle searches
or diffs it as a path:

- `grep` in this form exits 1 (11 runs);
- `diff` exits 0 with no output (1 run);
- `grep $B --`, with the variable unexpanded, also exits 0 (1 run).

### C6. `diff --diff-filter=U` is refused — 6 runs

gittle refuses `U` because it detects no renames (`--diff-filter` takes only
`A`, `D` and `M`). But `U` (unmerged) has nothing to do with renames. In the
replay git printed nothing and exited 0; in a conflicted merge it lists the
conflicted paths. gittle already knows which pairs are unmerged.

### C7. Smaller ones

| | runs | git | gittle |
|---|---|---|---|
| `checkout -q` with no arguments | 2 | exits 0, does nothing | prints usage, exits 128 |
| `worktree prune -v` | 1 | prunes | not a subcommand: prints usage, exits 128 |
| `config -f <missing> -l` | 2 | "unable to read config file", exits 128 | exits 0 |
| `rev-list --count` with no revision | 1 | usage, exits 129 | prints 0, exits 0 |

### Not counted as bugs

- **Options after non-option arguments**, as in `diff A B --stat` and
  `show X --stat` (3 runs). git refuses them when the arguments are paths
  ("option '--stat' must come before non-option arguments"). gittle accepts
  them. Being more lenient does no harm; leave it.
- **`status` hint lines** (3 runs): gittle leaves out `(use "git …")` advice
  by design. The oracle compares against `-c advice.statusHints=false`.

---

## 2. Order of work

1. **C1**, `--stat` width. Fixing one routine clears 134 runs and nearly all
   the output differences.
2. **C2**, BRE translation. This is the most frequent failure people will
   actually hit.
3. **C3 and C4**, exit statuses. Cheap, and the oracle can enumerate them.
4. **C5 and C6**, then the C7 table.

Each fix goes into both trees: `src/` and its port in `lua/src/`.

---

## 3. Commands gittle does not have — 160 runs

| command | runs | | command | runs |
|---|---|---|---|---|
| `submodule` | 84 | | `apply` | 8 |
| `describe` | 22 | | `patch-id` | 4 |
| `archive` | 15 | | `show-ref` | 2 |
| `merge-tree` | 12 | | `update-index` | 2 |
| `cherry` | 9 | | `count-objects`, `symbolic-ref` | 1 each |

`submodule` is half of this table: p4gui is a superproject. `describe --tags`
is the next most used. Both are scope questions for plan.md §8, not bugs.

## 4. Options gittle refuses — about 115 runs

All of these are cuts already recorded in `minimize.md`, `minimize-2.md` or
the phase documents, and gittle names the document in its refusal.

- **`tag`:**
  - `--contains`: 21 runs, the most used cut option;
  - `--format`, `--sort`, `--points-at`.
- **`grep`:** context lines `-A`/`-B` (12 runs), and `-h`.
- **`log`:**
  - `-L` (6);
  - `-G` (5, see C2);
  - `--graph`, `--date=format:`, `--find-object`, `--all-match`,
    `--cherry-pick`.
- **`for-each-ref`, `branch`:** `--sort`, and date atoms such as
  `%(committerdate:short)`.
- **`diff`:** `--submodule`, `-M`, `--summary`, `--shortstat`, `--dirstat`.
- **`status`:** `--ignored`, `--ignore-submodules`.
- **One or two runs each:**
  - `rev-parse --git-common-dir`
  - `config --get-regexp`
  - `rev-list --max-parents`
  - `branch -u`
  - `fetch --all`
  - `stash push --keep-index`
  - `stash show --stat`
  - `worktree list --porcelain`
  - `clean -e`
  - `merge -s ours`
  - `reflog --date`
  - `cherry-pick -q`
  - `show -1`

## 5. Not failures

- **`commit` state differs (283 runs).** Committing in the fixture triggers
  git's automatic gc, which packs refs. Running with `gc.auto=0` makes the
  states equal.
- **`worktree` state differs (11).** Only the absolute paths in `.git` files
  and `gitdir` differ.
- **`branch -d` state differs (3).** gittle rewrites `packed-refs` with the
  header `# pack-refs with: sorted`, without `peeled fully-peeled`. This is
  deliberate: gittle copies peel lines through but never computes one, so it
  does not claim them (`src/refs.nim:609`).
- **`init -q` state differs (1).** Not reproducible outside the harness.
- **`fetch -q` (2) and most "both fail".** The fixture cannot satisfy many
  lines:
  - shell variables (`$B`, `$r`) are unexpanded;
  - some paths are outside the fixture (`~/code/p4gui/p4core`);
  - `@{u}` has no upstream;
  - `grep` finds no match.

  Of the 1,275 "both fail" runs, 645 are a missing revision or path and 261
  are `grep` with no match. The 280 runs where the exit codes differ are in §1.

## 6. Fixed during this review (`eaee285`)

The first pass ran against the build from before `eaee285`. These findings
came from it, were fixed in both trees and in `tests/oracle.sh`, and are now
"same" in the replay:

- **Uncommitted edits lost.** `merge`, `cherry-pick`, `revert` and `rebase`
  overwrote locally modified files that the merge did not touch.
  `mergetree.applyMerge` asked `upToDate`, which also compares the working
  file.
- **Empty `--format=`, `--pretty=` and `--pretty=format:`** printed the
  default header.
- **`stash push <path>`** stashed everything.
- **`commit --amend` with an empty message** went ahead. It now aborts, and
  `--allow-empty-message` exists.
- **The status line** "Cherry-pick currently in progress" was missing.
- **`--decorate`** skipped `origin/HEAD` and used the wrong order.

Thirteen lines moved from "output differs" or "state differs" to "same", and
three from "gittle accepts" to "both fail". No line got worse.

## 7. The LuaJIT port

The same replay against `lua/gittle` gives the same verdict, exit status and
stdout as the Nim build **on all 3,361 lines**. The verdict counts are
identical too. So every finding in §1 applies to both trees, and every fix
has to go into both. stderr was not compared, beyond the refusal test the
verdicts use.

## 8. Reproducing

The harness is `run.py`, a 200-line script. It was run from a session
scratchpad, which is not kept, and it is not in the tree. It reads the file,
builds the fixture and runs both tools. It takes `python3 run.py <gittle>`
and about 16 minutes with six workers. Two things in it are worth keeping if
it is ever revived:

- **The test of whether a command writes** has to skip `-c` and `-C` before
  finding the verb. Otherwise `git -c user.name=x commit` runs in the shared
  read-only copy and contaminates every later line.
- **"Both fail" has to compare the two exit codes.** It did not in this pass,
  which is how C2 to C5 hid there.
