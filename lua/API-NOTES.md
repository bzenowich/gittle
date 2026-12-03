# Engine API notes for porting commands

What the engine modules' Lua APIs look like where they differ from a literal
reading of the Nim. Read with DESIGN.md. When in doubt, read the module.

## refs / repository / config / ident / refname / worktrees / color
- `refs.readRef(s, name)` always returns a Ref table `{name, oid, symTarget, peeled, hasPeeled, packed}`; absent ref has `name == ""`. Use `refs.found(r)`, `refs.isSymbolic(r)`.
- `resolveRef` / `dwimRef` return `found, finalName|full, oid`. `allRefs(s, prefix?)` → array.
- Transactions: `tx = refs.newTransaction(s)`, `refs.add(tx, {kind="set"|"delete"|"setSymbolic", name=, newOid=, ...})` (omitted fields default), `refs.prepare(tx)`, `refs.commit(tx)`, `refs.abort(tx)`.
- `refs.updateRef(s, name, oid, ...)` / `deleteRef(s, name, ...)` take Nim defaulted args positionally or as one options table `{msg=, checkOld=, noDeref=, ...}`. `writeSymRef(s, name, target, msg | {msg=, noLog=})`.
- `repository.refs(r)`; `upstreamRef`, `headerField`, `peelTags`, `indexPath`, `headRefName`, `objectsMatching(r, hexPrefix)`, `uniqueAbbrev`, `autoAbbrev`, `minAbbrev`, `fallbackAbbrev`. `readObject` → `kind, data`; `objectInfo` → `kind, size`; `findPacked` → `pack, offset`; `peelTo(r, o, want)` → `oid, kind, data`.
- `ident.format(id)` is Nim's `$ident` (Ident tables also have `__tostring`/`__concat`). Roles `"AUTHOR"|"COMMITTER"`. `parseDate` → `when0, tzOffset`. `ident.newIdent(...)`.
- `config.getAll` / `withPrefix` return arrays (also callable as iterators). `config.newConfig()`.
- `refname.isValidRefname(name, flags)` accepts `{allowOneLevel=true}` or `true`.
- `worktrees.readHeadFile` → `refName, oid`. `color.cReset/cBold/cRed/cGreen/cCyan`.

## index / trees / glob / pathspec / ignore / dir / worktree / status
- `index.find(idx, path, stage?)` → **1-based position or nil** (never test `>= 0`).
- `index.newEntry(path, mode?, oid?)`, `newIndex(path?, version?)`, `copyEntry(e)`, `entryLess` (for sortStable), `cmpEntries`; `stage(e)`, `setStage(e, s)`, `skipWorktree(e)` are functions. `statPath(p)` → stat table or nil.
- `for e in trees.walkTree(r, root, prefix?, descend?) do` with `e = {mode, name, oid}`.
- Pathspec `{items, prefix}`; `literalPaths(ps)` closure iterator; `itemRaw(ps, i)` 1-based; match kinds `"none"|"recursive"|"fnmatch"|"exact"` ranked by `matchRank`.
- Ignore: nil Ignore excludes nothing; `decide` may return a shared not-found Decision (don't mutate).
- `dir.walkWorkTree(r, idx, ig, ps, want?)` with `want = {untracked=true, ignored=true}`.
- worktree: Version `{mode, oid}`, `sameVersion`, `noVersion`; TreeMap = path → Version; Plan has 5 sorted path arrays; `checkoutPaths` → `matched, written`.
- status formats `"long"|"short"|"porcelainV1"|"porcelainV2"`, untracked `"no"|"normal"|"all"`; Entry x/y one-char strings; `stageModes`/`stageOids` 1-based arrays of 3.

## commitobj / revwalk / revision / sequencer
- `w = revwalk.newRevWalk(repo)`; set fields (`order = "default"|"topo"|"date"`, `firstParent`, `noWalk`, `minParents`, `maxParents`, `maxAge`, `minAge`, ...); `revwalk.start(w, oid, uninteresting, left)`; `for e in revwalk.walk(w) do`. RevEntry `{oid, commit, left, show, parents}`.
- `walkObjects(repo, root, path, seen, emit?)` (seen = `{oid=true}`), `edgeTrees`, `treesDiffer`, `changesPaths`, `objectsBetween`, `isAncestor`, `mergeBases`, `mergeBase` (oid.null if none), `ancestry` (set), `countRange`, `readCommit`, `headLine`.
- `ri = revision.initRevInput()` (fields points, specs, seenDashDash, maxCount, skip, reverse, leftRight, count, objects); `revision.applyWalkOpt(w, ri, key, value)` → consumed?; `addRevisionArg(w, ri, arg)`; `finishRevInput(w, ri, defaultHead?)`; `revision.walkOptions` is the option table.
- RevPoint `{oid, uninteresting, left, name}`; `addRevArg(repo, arg, notMode, dest)` → bool.
- `tryResolveRev(repo, spec)` → oid or nil; `resolveRevish`/`resolveCommittish`/`resolveTree` fail; `looksLikeRev` → bool.
- Refused rev spellings raise a GittleError with `refused = true` (`revision.isRefused(e)`); util.catch still catches it.
- `readReflog(store, name)` → array of `{oldOid, newOid, who, message}`.
- `sequencer.currentOp` → `"none"|"merge"|"cherryPick"|"revert"|"rebase"`; `removeState(repo, ...names)`.
- `commitobj.parseMeta(data)` → tree, parents, date (cheap).

## diff / diffcore / mergefile / mergetree / regex / pretty
- `diff.diffText(old, new, ctxLen=3, ws="exact")` → `{hunks, added, deleted}`; Hunk `{s1,c1,s2,c2,funcName,lines}` (1-based like `@@`); line `{kind="context"|"delete"|"add", text, noNewline}`.
- `diff.diffRecords` → `{a, b, edits}`; a/b 1-based line arrays; edits `{i1,i2,c1,c2}` with 0-based line numbers.
- `regex.matchLine(re, data, start, stop)` takes a 1-based inclusive slice → `hit, so, eo` (0-based offsets from start).
- `mergefile.mergeText(base, ours, theirs, labelOurs, labelTheirs, markerSize?, level?)` → `text, conflicts`.
- `pretty.parseDateMode` → `{kind, ["local"]=bool}` (write `mode["local"]`).
- `diffcore.newDiffPair(t)` constructor. Enums as strings: formats set `{patch=true,...}`, ws `"exact"|"ignoreCr"|"ignoreAll"`.
- `Merged.stages` is a 1-based array of three Versions.
- `sys.localOffset(t)` → seconds east of UTC for local time.

## packfile / packwrite / indexpack / transport / remotes
- Pack fields `packPath, idxPath, nObjects`; `openPack`, `close`, `find(p, o)` (0-based index, -1 absent), `oidAt`, `offsetAt`, `contains`, `matching(p, hexPrefix)` iterator, `readAt(p, off, ext)` → kind, data; `typeAndSizeAt` → kind, size. Resolver `ext(oid)` → kind, data or nil.
- `readEntryAt(pack, len, off, name)` → kind, size, dataAt, baseOffset, baseOid.
- Conn `{pid, toFd, fromFd, caps, adverts, url}`; `connect(url, program)`, `handshake`, `fetchPack(c, wants, haves, thin, includeTag, quiet, sink)`, `sendPack(c, cmds, pack, quiet)` → `{name, ok, reason}[]`, `finish` (idempotent), `haveLimit`.
- `remotes.fetchFrom` → `refs, head, failed`. RefReport `{header, url, shown}` / `newRefReport(header, url)`. Mapped's `local` field is `localName`.
- pkt-line read returns payload string, nil for flush.
