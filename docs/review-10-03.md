# Usage review, 2026-10-03

Status: **findings only, nothing fixed.** A review of v1 at `f1b7c6e` against
how git is actually used: every git command Claude ran, in every project on
this machine, checked against what gittle accepts and what it answers.

How it was done:

1. **Extraction.** Every Bash tool call in the Claude Code chat logs
   (`~/.claude/projects/*/…jsonl`: 17 projects, 216 sessions) was split into
   shell segments, and each `git …` in command position was taken apart into
   global options, subcommand and arguments. After de-duplication that is
   **4,723 invocations**, 97% of them from four projects: arm6309 (3,585),
   flynas (388), quant (370) and gittle itself (194).
2. **Static check.** Each invocation's options were checked against the
   option tables (the `opt(...)` rows in `src/cmd/*.nim`, plus `diffOptions`
   from `diffcore.nim`, `walkOptions` from `revision.nim` and `fetchOptions`
   from `fetch.nim`), noting both unknown options and `okRefused` rows.
3. **Replay.** The 1,200 read-only invocations without shell variables
   (`log`, `show`, `diff`, `status`, `ls-files`, `grep`, `rev-parse`,
   `check-ignore`, the listing forms of `branch`/`tag`/`remote`/`stash`/
   `worktree`/`config`, …) were run through both system git and
   `build/gittle`, in throwaway copies of the repositories they were first run
   in. 719 matched exactly; **92 succeeded in git and failed in gittle**; 56
   succeeded in both with different output, and those were triaged by hand.

Each finding says how it is known:

- **reproduced**: seen with `build/gittle` against a repository copy or a
  scratch repository;
- **from the code**: read, not run.

System git was 2.43, not the 2.55 the oracle is built from. Confirm any
behavior difference against `../git` before treating it as a bug.

The headline is that almost everything works. The volume is `log` (915),
`status` (860), `diff` (704), `add` (634), `commit` (542) and `show` (234),
and those mostly pass. What does not falls into four groups, in §1–§4.

---

## 1. Bugs: gittle answers wrongly or refuses what it should take

**U1. `log -S` and `log --diff-filter` do not limit commits.** *Reproduced.*
27 uses (20 `-S`, 7 `--diff-filter`), all in arm6309, all of them history
searches.

`diffcore.nim:403` (`applyFilters`) correctly drops the file pairs that the
pickaxe or filter rejects. `cmd/log.nim` still prints every commit the walk
yields, though: the header is formatted before the diff is computed
(`render`, line 171), and nothing drops a commit whose filtered diff came back
empty. In git the pickaxe and filter limit the commit list
(`log-tree.c:log_tree_commit`; a commit with no surviving pairs is not shown
unless `always_show_header`, which only `show` sets).

- arm6309, `log --oneline -S"Polly wants a copyrect"`: git 2 commits, gittle
  335 (all of them).
- arm6309, `log --diff-filter=D --format=%h`: git 8, gittle 335.
- With a pathspec, `log --oneline -S"95 claims" -- hardware/video3/docs/plan.md`:
  git none, gittle 2.

This is the worst kind of failure: the output looks like an answer. The fix
is in the walk loop (line 189). When a pickaxe or filter is set, compute the
filtered pairs first and skip the commit if none survive. `-n`/`--skip` must
count only the commits that are shown. `rev-list` takes neither option, so
it is unaffected.

**U2. A leading `**/` does not match zero directories.** *Reproduced.*
11 uses (`check-ignore -v`), and it reaches `status` and `add`.

arm6309's `.gitignore` has `**/reference/**/*.pdf`. git ignores
`reference/datasheets/x.pdf` and gittle does not: `check-ignore` exits 1,
`status --short -uall` lists the file as untracked, and `add -n -A` reports
`add 'reference/datasheets/zz.pdf'`. The patterns' own comment puts these
files at ~93 MB, so a `gittle add -A; gittle commit` in that repository would
commit them.

`glob.nim:101-115` treats `**` as "a star that may cross `/`", which is
right, and then requires the following `/` literally. `wildmatch.c` has a
special case: `**/` at the start of the pattern, or after a `/`, matches
**zero or more** whole directories, so it can match the empty string
together with its slash. A probe matrix over five patterns found only this
case. The middle form, `a/**/b` against `a/b`, takes the same code path and
was not probed; test it alongside the fix.

**U3. `show <commit> -- <path>` is refused.** *Reproduced.* **35 uses**, the
most common single failure (arm6309 32, flynas 2, quant 1).

`cmd/show.nim:90` takes every positional as an object name, including the ones
after `--`, so `show ba57e14 -- hardware/gal/aseq.micro.ts` fails with
"not a valid object name: hardware/gal/aseq.micro.ts". The diff machinery
already takes a pathspec (`log … -- path` works), so this is plumbing:
split `p.args` at `p.dashDashAt` and pass the paths to `pairsTreeTree`. Also
check the unseparated form, `show <commit> <path>`, which git accepts when the
path exists in the working tree.

Today's alternative, `gittle log -1 -p <commit> -- <path>`, works.

**U4. ISO-8601 without seconds is refused.** *Reproduced.* 2 uses.
`--since=2026-09-29T12:00` and `--since='2026-09-29 12:00'` fail with "gittle
takes an ISO-8601 date". That is a valid ISO-8601 date, so the message is
wrong about its own input. `ident.parseDate` should accept `hh:mm`. This is
a separate question from approxidate, which stays cut (`revision.nim:610`).

**U5. `rev-parse` echoes an unknown option.** *Reproduced.* 1 use.
`rev-parse --is-shallow-repository` prints `--is-shallow-repository` and
exits 0; git prints `false`. git also passes unknown `--flags` through, but
only after it has failed to recognise them as its own. gittle should either
refuse options it does not know or, for this one, print `false`: gittle
cannot make a shallow repository.

**U6. `--grep='a\|b'` silently matches nothing.** *Reproduced.* 1 use.
gittle always uses ERE (plan.md §6.4), where `\|` is a literal `|`. git's
default is BRE with the GNU `\|` extension. In arm6309,
`log --oneline -i --grep='font\|glyph\|…'` found 36 commits in git and 0 in
gittle. `-E --grep='a|b'` works in both. The ERE decision stands, but
`\|` in a pattern should get a warning, or should be refused. An empty
result that looks like an answer is the same failure as U1.

---

## 2. Worth adding: cheap, and asked for by habit

| Invocation | Uses | Notes |
|---|---|---|
| `config <key>`, `config <key> <value>`, `config --get <key>`, `config -l`, `config --global <key>` | 16 | The `git` on `PATH` is 2.43, which predates `config get/set/list`, so the old forms are what an agent types. They map one-to-one onto the existing subcommands (`cmd/config.nim:121`). |
| `grep -I` | 10 | Do not search binary files. The current alternative is to drop `-I`. |
| `grep -c` | 5 | Refused since the minimisation pass (`cmd/grep.nim:125`). Equivalent: `grep -n … \| cut -d: -f1 \| uniq -c`. Cheap to restore. |
| `ls-remote` | 2 | The transport already reads the ref advertisement; this is printing it. Equivalent: `fetch`, then `for-each-ref refs/remotes`. |
| `status --untracked=all` | 1 | git accepts any unique prefix of a long option (`parse-options.c`); gittle accepts none. Equivalent: `-uall`. Prefix matching in `cli.nim` `parse` would fix this whole class at once. |

---

## 3. Keep cut: an easy equivalent exists

| Invocation | Uses | Equivalent in gittle |
|---|---|---|
| `status --ignored`, `ls-files -i -o --exclude-standard` | 15 | `comm -13 <(gittle ls-files -o --exclude-standard) <(gittle ls-files -o)`, or `check-ignore -v <paths>` |
| `--since="60 days ago"`, `yesterday`, `14 hours ago` | 3 | `--since=$(date -d '60 days ago' -I)` |
| `rev-list --max-parents=0 HEAD` | 3 | `rev-list --reverse HEAD \| head -1`, when there is one root |
| `show A..B` | 2 | `log -p A..B` |
| `diff --shortstat` | 1 | `diff --stat \| tail -1` |
| `log --date=format:%m-%d %H:%M` | 1 | `--date=iso` and `cut` |
| `update-index --chmod=-x f` | 1 | `chmod -x f && gittle add f` |
| `update-index --cacheinfo`, `read-tree -u --reset X` | 4 | `checkout X -- .` (which leaves extra files in place), or a scratch `worktree add` |
| `symbolic-ref refs/remotes/origin/HEAD` | 1 | `rev-parse --abbrev-ref origin/HEAD` |
| `branch --unset-upstream` | 1 | `config unset branch.<b>.remote` and `branch.<b>.merge` |
| `remote set-url --push`, `remote rename` | 2 | Edit the config; too rare to carry |
| `apply`, `apply --cached`, `apply -3` | 9 | `patch -p1 < x && gittle add …`. `-3` has no equivalent, but `patch(1)` is the counterpart of using `diff(1)` as the engine (minimize.md §5). |
| `log -L`, `log --follow` | 5 | `log -p -- <file>`. Both are large to build. |
| `archive HEAD` | 5 | `ls-files -z \| tar --null -T - -cf …`; note that this archives the working tree, not HEAD |

---

## 4. Out of scope by design

**Shallow and partial clones.** `clone --depth 1` (15 uses, usually with
`--filter=blob:none --sparse`) and `sparse-checkout` (33) were nearly all
flynas, pulling the DragonFly, FreeBSD, OpenBSD and Linux trees to read
them. A GitHub tarball (`…/archive/HEAD.tar.gz`) does that job. Plain
`--depth 1` is the one gap here with real demand. It is protocol work
(`shallow`/`deepen` in the upload-pack conversation), so it belongs on the
plan.md §8 v2 list if anything from this section does. `--filter` and
sparse checkout do not.

**Renames.** `-M`/`--find-renames` was asked for explicitly 13 times, and
it is a deliberate cut (R4, docs/03). The cost is larger than the count
suggests, because 301 invocations used `--stat`, `--name-only`,
`--name-status` or `--numstat`, and those read differently across a move.
On arm6309's reorganisation commit `a9a63d4`, `--name-only` lists 790 paths in
git and 1,450 in gittle. Over `log --all --name-only` the totals are 4,766
lines and 19,045. Nothing to fix, but worth knowing when comparing output
from a repository that has been restructured. The same applies to `diff
--diff-filter=R`, which gittle rightly refuses.

**Everything else.** `commit-tree`, `mktree`, `hash-object --literally`,
`add -N`, `checkout --orphan`, `symbolic-ref HEAD <ref>`, `show-ref`,
`pack-refs`, `repack` and `fsck` were git building fixtures for gittle's own
oracle tests, which is git's job there. `bundle` and `filter-repo` were a
one-off history purge in arm6309. Nothing to add.

---

## 5. Order of work

1. **U1** (`log -S`/`--diff-filter`) and **U2** (`**/`): both silent, and
   U2 can commit files the user ignored. Each needs an oracle case: a pickaxe
   over a history where most commits do not match, and the `**/x/**/*.ext`
   pattern against a path at the top level.
2. **U3** (`show … -- path`): the most frequent refusal.
3. The legacy `config` forms (§2): the most frequent habit.
4. U4–U6 and the rest of §2, as convenient.

---

## 6. Status, 2026-10-03

U1 through U6 and all of §2 are done. Each one has oracle forms in
`tests/oracle.sh` that fail with the previous binary and pass with this one.
The line count went from 11,124 to **11,290 (+166)**. `ls-remote` accounts for
57 of those, and the rest is spread across the fixes. None of it is a new
engine.

`tests/oracle.sh` passes all 180 checks. The previous binary fails 10: the
nine sections this work added or extended, and stash.

| | Where | Oracle |
|---|---|---|
| U1 | `cmd/log.nim`: a commit whose filtered diff is empty is not shown | "log -S, --diff-filter", 10 forms |
| U2 | `glob.nim`: `**/` tries zero directories first; `**` crosses `/` only as a whole component | 10 selftest cases checked against `test-tool wildmatch`; 4 new check-ignore paths |
| U3 | `cmd/show.nim` splits names from paths and prunes with `revwalk.changesPaths` | "show <commit> -- <path>", 8 forms, the unseparated one included |
| U4 | `ident.parseDate` takes `hh:mm`, with and without a zone | in "dates, prefixes, BRE" |
| U5 | `--is-shallow-repository` answers; other unknown `--is-`/`--show-`/`--git-` options are refused by name | rev-parse |
| U6 | `regex.compileRegex` refuses a BRE-only backslash operator unless `-E` or `-F` is given | in "dates, prefixes, BRE" |
| §2 config | `-l`, `--get`, `--get-all`, `--unset`, `--unset-all`, `<key>`, `<key> <value>`, each translated into a subcommand | "config, older spelling" |
| §2 grep | `-c` and `-I` | 8 grep forms |
| §2 ls-remote | `cmd/lsremote.nim` | "ls-remote", 16 forms |
| §2 prefixes | `cli.parse` takes a unique prefix of a long option. `log`, `show`, `diff`, `rev-list` and `reflog` opt out, because git's revision parser does too | in "dates, prefixes, BRE" |

**Where the advice in U1 was wrong.** The oracle shows that git does not
count `--skip` "only for the commits that are shown". `--skip` counts commits
**before** the diff filter, and `-n` counts them **after** it
(`builtin/log.c:cmd_log_walk` gives a hidden commit back to `max_count`).
Under `--reverse`, `-n` takes its commits before they are diffed. gittle now
does all three.

**Found on the way.** Three bugs that this review did not list:

- `grep` with no pathspec, run in a subdirectory, searched the whole
  repository. git searches the current directory (`PATHSPEC_PREFER_CWD`).
  Fixed, and covered by the subdirectory forms.
- `config set` on a key with several values overwrote one of them without
  saying so. git refuses and exits 5 (`builtin/config.c`). Fixed in
  `config.setConfigValue`.
- `stash pop`/`apply`/`drop` with no entries: the oracle binary now exits
  128 where gittle exited 1. This is an upstream change made after 2.55
  (786fc39046, "stash: reserve exit status 1 for conflicts"), not a gittle
  regression. gittle now follows it, so 1 means only that an apply or pop
  stopped on conflicts.
