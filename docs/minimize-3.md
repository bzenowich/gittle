# Minimising gittle, third pass — under 10,000

Status: **done 2026-12-05 — 9,841 lines, from 11,636.** §1–§7 are the plan as
it was written; §8 is what landed, including where Tier C departed from its
list and why.

Lines are counted as everywhere else in this project: non-blank lines that
are not comments (`grep -vE '^\s*(#|$)'`).

---

## 1. Why a third pass, and why it is different

The first two passes asked which commands and options **nobody used**. This
pass asks a different question: **which ones a more basic command could have
replaced, giving enough information to carry on.** Someone can use git well for
years knowing about thirty commands. gittle exists to cover that working set:
the commands a developer needs to keep, share and recover their work. It does
not need to cover every way of asking the same question.

The arithmetic:

| | lines |
|---|---:|
| v1, before the first pass | 13,872 |
| after the first pass (2026-09-02) | 11,724 |
| after the second pass, Package A rounds one and two | 11,061 |
| now, after three reviews' bug fixes (09-14, 10-03, 12-05) | 11,636 |
| target | **under 10,000** |
| **to find** | **at least −1,637 (−14%)** |

The tree grew back by 575 lines: correct behavior added since the second pass,
not new surface. That is worth recording because it will happen again. A
budget with no margin is overrun by the next review.

## 2. The evidence

`docs/git-cmds.txt` holds 6,367 git invocations from the p4gui project. They
were replayed through git and gittle in `review-12-05.md`.

- **27 everyday commands account for 87% of the runs**:
  - `log`, `status`, `show`, `commit`, `diff`, `add`
  - `branch`, `checkout`, `switch`, `restore`, `reset`, `merge`
  - `cherry-pick`, `revert`, `stash`, `tag`
  - `fetch`, `pull`, `push`, `remote`, `clone`, `init`, `config`
  - `rm`, `mv`, `clean`, `reflog`
- **9%** use plumbing and search commands, where a basic command gives enough
  information (§3).
- **4%** use features gittle does not have or that were rarely needed:
  - `worktree` 115, `submodule` 84, `archive` 15, `merge-tree` 12;
  - `cherry` 9, `apply` 8, `rebase` 3, and a handful of others.

One caveat. The log is from agent sessions, which read far more history than a
person does, and it contains **no `push`**, because the user pushed by hand.
`push`, `pull` and `clone` are therefore kept on judgment, not on the counts.

## 3. Commands that had a basic alternative

| recorded | runs | the basic command that answers it |
|---|---:|---|
| `grep -n <pattern> [<rev>]` | 176 | `grep`/`rg` on the working tree; `show <rev>:<path> \| grep` for history |
| `ls-tree -r --name-only <rev>` | 69 | `ls-files` for HEAD; `show <rev>:<dir>/` lists a directory |
| `rev-list --count A..B` | 33 | `log --oneline A..B \| wc -l` |
| `check-ignore -v <path>` | 27 | `status` (is it listed?), then read `.gitignore` |
| `for-each-ref --format=…` | 13 | `branch -a`, `tag -l` |
| `log --grep=<pattern>` | 13 | `log --oneline \| grep -i <pattern>` |
| `ls-remote` | 12 | `fetch`, then `branch -r` / `tag -l` |
| `merge-tree --write-tree` | 12 | (absent already) `merge --no-commit`, then `merge --abort` |
| `rebase` | 3 | `merge`, or `cherry-pick` each commit |
| `worktree add` | 115 | a second `clone file:///<path>` |

Each alternative prints more, or needs a pipe. That is the point of the
exercise: the alternative is good enough, and it is one command fewer to
build, test and keep matching git.

## 4. The cuts

### Tier A — plumbing and search: −721 counted, plus the engine they free

Every line counted here is in the command's own file, so these figures are
exact. The engine code each command frees is not counted and will be measured
when it comes out.

| command | lines | replacement (§3) | oracle impact |
|---|---:|---|---|
| `grep` | 160 | `grep(1)`, `show <rev>:<path>` | its section goes |
| `for-each-ref` | 134 | `branch`, `tag` | its section goes |
| `rev-list` | 92 | `log` | its section goes; `p6state` already uses git's |
| `gc` | 74 | `git gc`: a gittle repository is a git repository | the R2a check goes |
| `ls-tree` | 62 | `ls-files`, `show <rev>:<dir>/` | its section goes |
| `ls-remote` | 57 | `fetch`, `branch -r` | its section goes |
| `check-ignore` | 41 | `status` | the ignore rules stay tested through `status` and `add` |
| `merge-file` | 36 | — (the engine stays: `merge` needs it) | the engine test drives `merge` instead |
| `update-ref` | 30 | `branch -f`, `tag -f` | `PREP` lines use git on both copies |
| `hash-object` | 28 | — | `PREP` lines use git on both copies |
| `write-tree` | 7 | — | `PREP` lines use git on both copies |
| **subtotal** | **721** | | |
| `log --grep`, and with it `regex.nim` | 73 | `log \| grep` | the `--grep` cases go |
| **Tier A** | **794** | | |

Two things are **kept**:

- **`cat-file`** (97 lines). The oracle checks the object reader by running
  every object in the reference repository through `cat-file --batch` and
  `--batch-check`. It is the strongest test in the suite, and doing the same
  through `show` would take one process per object. `cat-file -p` is also
  the plainest way to look at an object.
- **`merge-base`** (24 lines). 48 runs of `--is-ancestor`, and no basic
  command answers it.

Removing `update-ref`, `hash-object` and `write-tree` costs one thing:
fixture setup lines that used the tool under test (`$GITX`) must use git on
both copies. Those setups then no longer exercise gittle's own writing. The
commands under test still do.

### Tier B — `rebase` and `worktree`: about −600, estimated

**`rebase`** (decided). This removes:

- `cmd/rebase.nim` (247 lines);
- the rebase half of `sequencer` (the todo list, `rebase-merge/`, `--skip`);
- `pull --rebase`;
- the oracle's rebase sections, including the strongest test of resuming a
  state git made (phase 7).

Estimated at **about −300**. This reverses the 2026-09-02 decision to keep
rebase, which rested on `pull --rebase` being the daily loop. The logs show
three uses. `merge` and `cherry-pick` cover the need: one commit at a time,
in a state gittle already writes and resumes.

`status` **keeps detecting** a rebase that git left in progress (a few lines),
so that gittle never reports a clean tree in the middle of git's rebase.

**`worktree`** (decided). This removes:

- `cmd/worktree.nim` (262 lines);
- the parts of `worktrees.nim` that only `add`, `prune`, `lock` and `remove`
  use;
- the oracle's `p10` section.

Estimated at **about −300**.

**Running inside a linked worktree that git created is kept.** That means
repository discovery through a `.git` file, `commondir`, and per-worktree
`HEAD` and index. Claude Code creates such worktrees itself, and a gittle that
refused to run in one would fail at the first command. For the same reason,
the **one-branch-per-worktree check** (`checkedOutAt`) stays in `branch`,
`checkout` and `switch`. git can still create a worktree in a gittle user's
repository, and moving a branch checked out elsewhere corrupts that worktree.
Both are reading, not writing, and cheap.

### Tier C — only as far as needed, cheapest loss first

Tier A + B is estimated at **−1,400 to −1,500**, which leaves the tree at
**10,150–10,250**. Both earlier passes landed at a third to a half of their
estimates for engine shares (`minimize-2.md` §12), so expect the low end.
Tier C makes up the difference. It is listed in the order to take it, and
each item is taken only if the count after Tier B still needs it:

| item | lines | what replaces it |
|---|---:|---|
| `cat-file` trimmed to `-p`, `--batch`, `--batch-check` | ~30 | `show` for `-t`/`-s`/`-e` |
| `stash` trimmed to `push`, `pop`, `apply`, `list`, `drop` | ~60 | `stash show` → `diff stash@{0}^ stash@{0}` |
| `mv` | 42 | `mv(1)` then `add -A`. gittle detects no renames, so the result is the same delete and add |
| `clean` | 59 | `status --short`, then `rm` |
| `config`'s older spellings (`-l`, `--get`, `--unset`, …) | ~30 | the `list`/`get`/`set`/`unset` subcommands |
| hooks | 45 | none: a project with a `pre-commit` hook loses it, so this goes last |

**Not on the list**, whatever the count says:

- `push`, `pull`, `clone`, `remote`: without them there is no collaboration.
- `reflog`: it is how a mistake is undone.
- `ls-files`, `rev-parse` (`--show-toplevel`, `--short`, `--abbrev-ref`):
  scripts depend on them.
- `--color`: restored deliberately in `a644c96`.
- The option rows of the commands that stay. `minimize-2.md` §13 measured
  them at about one line each, and a row only costs more when it brings
  branches inside the writer.

## 5. What gittle is after this pass

**Twenty-nine commands** (thirty names with `stage`; the plan said thirty
with `mv` and `clean`, and Tier C took both — §8):

- **Repository:** `init`, `clone`, `config`.
- **Working tree and index:** `status`, `add`/`stage`, `rm`, `restore`,
  `reset`.
- **Recording:** `commit`, `stash`.
- **History:** `log`, `show`, `diff`, `reflog`.
- **Branches and merging:** `branch`, `checkout`, `switch`, `merge`,
  `cherry-pick`, `revert`, `tag`.
- **Remotes:** `fetch`, `pull`, `push`, `remote`.
- **Plumbing, kept on evidence:** `ls-files`, `rev-parse`, `merge-base`,
  `cat-file`.

`mv` and `clean` were cut in Tier C (§8).

## 6. Order of work

Each step ends with `tests/oracle.sh` green and the count recorded in §8.

1. **Tier A**, all of it: the command files, their dispatch and option rows,
   any engine they alone used, and their oracle sections. Commit it.
2. **`rebase`**, then **`worktree`**, as two commits, each with its oracle
   sections and the documents that describe the command.
3. **Measure.** Take Tier C items in order until the count is under 10,000,
   with a margin of at least 150 lines for the next review's fixes (§1).
4. **The LuaJIT port** gets the same cuts. Its oracle report must match the
   Nim build's line for line, as it does now.
5. **Documents:**
   - `CLAUDE.md`: the command count, the line count, the `worktree`
     invariant paragraph;
   - `plan.md` §5: record the count;
   - `README.md`: the command list;
   - `lua/COMPARISON.md`;
   - `review-12-05.md`: C5 and part of C7 are gone with `grep` and
     `rev-list`, and C2 with `grep` and `log --grep`.
6. `tests/oracle.sh --full` once at the end.

## 7. Decisions

1. **Cut `rebase`.** Decided 2026-12-05. This reverses 2026-09-02's
   decision 2; see Tier B.
2. **Cut the `worktree` command.** Decided 2026-12-05. Running inside a
   linked worktree, and the one-branch-per-worktree check, are kept (Tier B).
3. **Keep `cat-file`**, as the oracle's window on the object store (Tier A).
   This is reversible, and its options are first in Tier C.
4. **Cut `grep`, and with it `regex.nim`.** As landed, `log --grep` and
   `--author` were *kept*, matching a fixed string instead of a regular
   expression (13 recorded uses between them, all plain words); a pattern
   with a regex operator in it is refused unless `-F` says it is meant
   literally, rather than silently read as a string (`cmd/log.nim`,
   `fixedPattern`).
   `log -S` is the other way to search history.
5. **A target with a margin.** Under 10,000 means at most 9,850 at the end of
   this pass, so the next review's fixes do not push it back over.

## 8. What landed

| step | lines | change |
|---|---:|---:|
| start | 11,636 | |
| Tier A: eleven commands, `regex.nim`, the engine they alone used | 10,839 | −797 |
| `rebase`, the rebase half of `sequencer`, `pull --rebase` | 10,532 | −307 |
| `worktree`; `worktrees.nim` down to `checkedOutAt` | 10,197 | −335 |
| `isValidShortName` (a bug fix, below) | ~10,200 | +3 |
| Tier C, as taken (next table) | **9,841** | −359 |
| **total** | | **−1,795 (−15%)** |

Tier A and B together came to −1,439, the low end of the −1,400 to −1,500
estimate, as §4 predicted. The engine shares came out this time because they
were looked for with an orphan finder after each cut: a proc with no caller
left is listed and goes in the same step.

### Tier C, as taken

The list in §4 was a guess at what was cheapest to lose. Checked against
`docs/git-cmds.txt` before taking each item, it was wrong in both directions:
`cat-file -t/-s/-e` had 22 recorded uses and `config --get` and friends 10, so
those stayed; and several things the list did not name had **no** uses at
all and brought real code behind them. What was taken, in order:

| item | recorded uses | lines | what replaces it |
|---|---:|---:|---|
| `status --porcelain=v2` | 0 | −40 | v1, which says the same things |
| `A^@`, `A^!`, `A^-<n>` | 0 | −24 | the range written out; refused by name |
| `log --topo-order`, `--date-order` | 0 / 2 | −45 | the default order |
| `clean` | 3 | −61 | `status --short`, then `rm` |
| `log --parents` | 0 | −52 | `--format='%H %P'` |
| `-z` in `diff`/`log`/`show`, `diff --raw`, `diff --no-index`, `log --no-walk` | 0 / 2 / 2 / 2 | −63 | `--name-status`; `diff -u a b`; `show A B C` |
| `mv` | 16 | −46 | `mv(1)` then `add -A` — gittle detects no renames, so the result is the same delete and add |
| `merge-base --all` | 0 | −2 | the one base `merge` uses anyway |
| `commit`/`cherry-pick`/`revert -s` | 0 | −27 | the trailer written into the message |

`status -z`, `ls-files -z`, `stash clear`, hooks and `config`'s older
spellings were **kept**: the first two are what a script uses to read paths
safely, and the rest either had uses or would lose a project something
(a `pre-commit` hook) with no replacement.

Every cut option is an `okRefused` row, so `gittle log --no-walk` says what it
does not do rather than doing something else; the oracle's trims block now
checks the third pass's refusals by name as it does the second's.

### What cutting found

- **`branch HEAD` and `branch -- -dash` were accepted**, and so were the same
  names for `checkout -b` and `tag`. git refuses both (`refs.c`
  `check_branch_ref`/`check_tag_ref`): a branch called `HEAD` makes every
  later revision lookup ambiguous. Found when the Tier A oracle run compared
  a case that had always been in the suite against a freshly built binary;
  fixed with one `isValidShortName` used by all four.
- **The engine test had been driving `diff --no-index`.** It now runs each
  file pair through a scratch repository, with the old side as an index entry
  with no stat data and the new side in the working tree. That route goes
  through more of gittle than `--no-index` did: the index, the racy-stat
  check and the blob reader.
- `p6own`, the state comparison that matters most, read `status
  --porcelain=v2`; it reads v1 now. Cutting an output format the oracle
  itself depended on is the kind of cut that has to be made with the oracle
  open.

### The oracle, as a consequence

Sections went with their commands. Two were turned around rather than
dropped, because the property they tested outlives the command:

- **"git's rebase, read"** — git leaves a rebase stopped in a conflict and
  gittle's `status` must say so rather than report a clean tree.
- **"git's worktrees, read"** — git makes linked worktrees, and gittle's
  `branch`, `checkout` and `switch` must refuse to move a branch checked out
  in one.

`PREP` lines that used `$GITX update-ref`/`hash-object`/`write-tree` use git
on both copies now, as §4 said they would.

## 9. Follow-up, 2026-12-06: the leftovers, and the usage text

The comment sweep in §8 listed code that only cut features had called. It
is gone now:

- **Thin-pack switch.** `fetchPack(thin)`, `receivePack(thin)`,
  `installPack(fixThin)` and `indexpack`'s "this is a thin pack" refusal.
  `gc` was the only caller that wanted a pack standing on its own; a fetch
  always asks for `thin-pack` and always completes it.
- **`merge-file`'s knobs.** `MergeLevel` (`XDL_MERGE_ZEALOUS_ALNUM`) and the
  `markerSize` parameter: `merge` and its friends use neither.
- **`update-ref --stdin`'s delete spelling.** A transaction turned an update
  to the null ID into a delete; no caller writes one now.
- **`revwalk`'s `ADDED` flag.** git needs it because `process_parents` has
  two callers; with `--parents`' rewriting cut, gittle's walk is the only one
  and pops each commit once.
- **`cli`'s "unless the table claims `-h`".** No table does any more.
- `index`'s `extFlagSkipWorktree`, whose reader went in Tier A.

Reading every command's `-h` against git's found the usage text was not
always lying alone -- the parser agreed with it:

- **`checkout`, `switch` and `restore` shared one table**, so each took the
  others' options: `restore -b x f` was accepted and the `-b` ignored,
  `checkout -c` and `switch -b` worked, and all three printed the same nine
  rows. Each has its own table now, holding what git gives that command.
- **`revert -x` was accepted.** git's `revert` rejects it (`-x` is added only
  for a pick, `builtin/revert.c`); it is `cherry-pick`'s row alone now.
- `log` and `show` listed `--abbrev` twice (their own row and the diff
  options'), and the diff options called the patch "the default" in `log`,
  where it is not.

The oracle has a new section, "options per command", in which git and
gittle both refuse the twelve spellings the shared tables used to accept.
**9,837 lines**, −4: the dead code was −22, the separate tables for
`checkout`/`switch`/`restore` and `cherry-pick`/`revert` +20, and the two
duplicate `--abbrev` rows −2.

## 10. Follow-up, 2026-12-06: `checkout -`, `switch -` and `merge -` come back

`checkout -` and `switch -` -- back to the branch you were on before -- are
part of the everyday working set the goal names, and their absence was worse
than a refusal: `@{-1}` was refused, so `checkout -` fell through to being a
pathspec and failed with "pathspec '-' did not match".  `priorCheckout`
(`revision.nim`) reads the answer back from HEAD's reflog, the <n>-th newest
`checkout: moving from <a> to <b>` naming <a>
(`object-name.c:interpret_nth_prior_checkout`); `checkout` and `switch` put
the name in place of the expression, and `rev-parse` resolves `@{-<n>}` and
prints it under `--abbrev-ref`/`--symbolic-full-name`.  `merge -` is
`@{-1}` too, and follows git in naming the branch only in the commit message:
the conflict labels and the reflog keep `@{-1}` as typed
(`builtin/merge.c:merge_name`).

Testing it found three things git does that gittle did not:

- a detached HEAD is recorded in the reflog as the **full** object ID, not
  an abbreviation (`builtin/checkout.c:update_refs_for_switch`) -- a byte
  difference in a file git reads, and the one `checkout -` reads back;
- `checkout --detach` and `switch --detach` with no commit detach at HEAD;
- a reflog entry that switched to `HEAD` is relative, and `status` shows the
  commit it moved to (`wt-status.c:grab_1st_switch`);
- `HEAD@{<n>}` read the current branch's reflog rather than HEAD's own, so
  after a checkout `reset --hard HEAD@{1}` went somewhere else than git's;
  `@{<n>}` alone is the branch's, and stays so.

The oracle compares `checkout -`/`switch -` from a reflog each tool wrote,
from one git wrote, across a detached HEAD, and with a path after `--`;
`merge -` conflicting, fast-forwarding and with `--no-ff`; and `HEAD@{<n>}`
against `@{<n>}` after a checkout.  **9,863 lines**, +26.
