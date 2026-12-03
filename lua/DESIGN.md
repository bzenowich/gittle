# gittle in LuaJIT — design and porting conventions

`lua/` is a port of gittle (the Nim tree in `../src`) to LuaJIT 2.1. It is
the same program: the same 45 commands, the same on-disk and on-wire bytes,
judged by the same differential oracle (`GITTLE=lua/gittle tests/oracle.sh`).
What changes is the representation of every data structure, which is the
interesting part of the exercise, and is what this file records.

Layout:

| path | what |
|---|---|
| `lua/gittle` | the launcher (`#!/usr/bin/env luajit`); finds `src/` through symlinks, so `git` / `git-<verb>` links work |
| `lua/src/<m>.lua` | one module per Nim module `src/<m>.nim` |
| `lua/src/cmd/<m>.lua` | one per `src/cmd/<m>.nim` |
| `lua/src/sys.lua`, `str.lua`, `path.lua` | what Nim's stdlib gave for free: the OS through the FFI, `strutils`, `os` path algebra |
| `lua/check.sh` | LuaLS type check (`lua-language-server --check`); must print nothing |
| `lua/.luarc.json` | LuaLS config: runtime LuaJIT, `src/?.lua` on the path |

Runtime dependencies are the Nim build's two: `libz` (through `ffi.load`)
and `diff(1)` on `PATH` — plus `luajit` itself, which is the honest cost of
the port: it is no longer one static binary.

---

## 1. The data structures

git's C structures, gittle's Nim objects, and what each became. The rule
applied throughout: **use what the Lua VM already does well** — interned
strings, hash tables, multiple return values, closures — and drop to the FFI
only where the data is bulk binary that should never become Lua values.

### Object IDs — `struct object_id` → `Oid = object b: array[20, byte]` → **a 20-byte Lua string**

The decision with the widest reach. Lua interns every string, so an ID held
as its 20 raw bytes gets, for nothing:

- equality as a pointer compare (`a == b`);
- hashing — it is a table key as it stands, so `Table[Oid, T]` and
  `HashSet[Oid]` are plain tables (`seen[o] = true`);
- byte order with `<` (LuaJIT compares strings bytewise, not via `strcoll`),
  which is the order pack indexes and `packed-refs` use;
- free passage through the FFI as `const char *`, so the pack index binary
  search `memcmp`s the ID against mapped memory without copying either side.

Hex is only at the edges: `oid.hex(o)`, `oid.parse(hex)`. `oid.null` is
twenty NULs. git's `struct object_id` carries an algorithm tag; R4 (one hash)
makes that unnecessary in both ports.

An **abbreviation** (`OidPrefix`, which in Nim carried a nybble count so odd
lengths could compare half a byte) is just its **lowercase hex string**:
comparing hex makes odd lengths trivial, and `oid.lowerBound(p)` gives the
pack search its start.

### Object types — `enum object_type` → Nim enum + `$` → **the type's name as a string**

`"commit"`, `"tree"`, `"blob"`, `"tag"`, and the pack-only `"ofs-delta"`,
`"ref-delta"`, plus `"bad"`. An interned string is the enum and its `$` at
once and compares by pointer. `objects.packTypes[n]` maps the pack header's
three-bit number.

### Objects — `struct object` + buffer → `GitObject(kind, data)` → **two return values, `kind, data`**

Almost every object read is consumed at once (parse a commit, list a tree),
so the "object" never needs to exist: a multiple return is free where a
`{kind=, data=}` table is an allocation per object. Where Nim returned a
tuple containing an object (`peelTo` → `(oid, obj)`), the Lua returns the
flattened values (`oid, kind, data`).

### Trees — `struct tree_desc` / `tree_entry` → `iterator treeEntries` → **a stateless generic-`for` iterator**

`for _, mode, name, o in objects.treeEntries(data) do`. The control variable
is the byte position, so the iterator keeps no closure state; each step
allocates only the name and the ID string. Modes are plain numbers.

### Packs — `struct packed_git` + mmap → `Pack` ref object over `MemFile` → **FFI pointers into `mmap`ed files**

The pack and its `.idx` are mapped with `sys.mmap` and read as
`const uint8_t *`. Nothing in the 330 MiB pack becomes a Lua string unless it
is an object being returned. The fan-out table and the sorted ID table are
searched in place with `memcmp`; big-endian fields are assembled with `bit`.

### Index entries — `struct cache_entry` → `IndexEntry` object → **a Lua table per entry**

A table with the Nim field names. The stat fields are plain numbers (a double
holds a `uint32` exactly). An FFI struct array was considered and rejected:
each entry carries a path, which must be a Lua string to be compared and
hashed, so the record would be split across two worlds for no gain.

### Commits, refs, config entries, remotes, diff pairs… → **tables with the Nim field names**

Records that persist (are stored in arrays, passed around, mutated) are
tables, with a LuaLS `---@class` describing them. Every field Nim would
zero-initialise is initialised explicitly (`""`, `0`, `false`, `{}`,
`oid.null`): in Lua an absent field is `nil`, and `nil` is not `""`.

### Sets of enum values → **a table `{flag = true}`, or a bitmask where hot**

The revision walk's per-commit flags (`Table[Oid, set[WalkFlag]]`) are a
table from ID to a small integer combined with `bit.bor` — one number per
commit instead of a set object per commit.

### `seq[T]` → **a Lua array** · `Table[K, V]` → **a Lua table** · `HashSet` → **`{k = true}`**

Arrays are 1-based and must have no holes (`nil` ends them); use `false` as
a placeholder. Nim's `sort` is a stable merge sort and gittle's output often
depends on that, so `util.sortStable(t, lt)` replaces it — `table.sort` is
not stable and must only be used where all keys are distinct.

### Strings being built → **an array of pieces and one `table.concat`**

Lua strings are immutable; `s = s .. x` in a loop is quadratic.

### `HeapQueue`, `Deque` → **small array-based structures in the module that needs them**

---

### What the module ports chose, and why

Decisions made while porting each engine module, collected from the ports.
The rule throughout: **where the Nim allocates an object per item on a path
that touches every object in the repository, the Lua uses parallel arrays or
plain numbers instead** -- a LuaJIT table costs a GC allocation that a Nim
`object` in a `seq` does not.

| Nim type (module) | Lua | Why |
|---|---|---|
| `Table[Oid, set[WalkFlag]]` (revwalk) | `oid -> integer` bitmask, `bit.bor`/`band` | one number per commit instead of a set object |
| `Table[Oid, CommitMeta]` (revwalk) | three parallel tables `tree[oid]`, `parents[oid]`, `date[oid]` | caching a commit allocates only its parents list |
| `HeapQueue[...]` (revwalk) | binary heap over three parallel arrays (date, insertion order, oid) | a push allocates nothing |
| `Commit` (commitobj) | table with the Nim fields, plus `parseMeta(data) -> tree, parents, date` | the walk never builds identities or copies messages |
| index-pack's per-object entries | parallel arrays (offset, crc, oid, ...) | a clone indexes 425k objects |
| `.idx` writer | one FFI buffer, `ffi.string` once | no per-entry string pieces |
| delta application (packfile) | reused FFI output buffer, one `ffi.string` | no concatenation; `zlib.inflateExactBuf` inflates in place |
| delta base cache (packfile) | two offset-keyed tables + FIFO array, 64 MiB cap | the Nim's `Table` + `Deque` |
| `PackEntry` (packfile) | five return values `kind, size, dataAt, baseOffset, baseOid` | no table per header read |
| index file (index) | read once, decoded through an FFI pointer cast of the string | no substring per field; git.git's 4.9k entries parse in 8 ms |
| `IndexEntry` (index) | table with Nim fields; stat fields truncated `% 2^32` | `stage`/`skipWorktree` are functions over `flags` |
| `Index.find` (index) | 1-based position or nil | Lua arrays are 1-based; no `-1` sentinel to mistest |
| status's path lookup (status) | a path -> entry map | the Nim scanned linearly |
| `RefStore` (refs) | table; `identFn`/`objectKindFn` plain closures | |
| `LogRefsPolicy`, transaction state (refs) | strings | enums are strings throughout |
| `Ident` (ident) | table with a metatable (`__tostring`, `__concat`) | `"tagger " .. id` reads like Nim's `&` |
| `Config` (config) | `{entries = {{key, value, isBool}}}`; `getAll` arrays callable as iterators | |
| `Regex` (regex) | `{re = cdata}` from POSIX `regcomp` via FFI, freed by `ffi.gc` | the Nim leaked it |
| `DiffPair` (diffcore) | one table constructor per path, all fields written | no `pairs` copy (`next` is not JIT-compiled) |
| `Hunk`, `DiffLine` (diff) | tables; line kinds `"context"|"delete"|"add"` | |
| pkt-lines (transport) | payload string, nil for flush; 64 KiB buffered reads | no read(2) per packet |
| `Mapped` (remotes) | table with `local` renamed `localName` | `local` is a keyword |

### Performance decisions in the foundation

- **SHA-1** is generated as source and `load`ed: 80 unrolled rounds, the
  schedule in 16 rolling locals. 422 MB/s, against 158 MB/s for the looped
  version -- and faster than the Nim build's SHA-1, which is why a Lua clone
  beats a Nim clone.
- **`oid.hex`** writes into a reused FFI buffer: 11x a `gsub` over a lookup
  table.
- **`util.sortStable`** returns after one pass on input already in order -- the
  common case for a tree walked depth first, or an index.
- **Reading a whole file into a string** holds it twice at the peak (`io`'s
  buffer and the string). `hash-object` hashes from an `mmap` instead.
- **stdout** stays block-buffered; a write to stderr flushes it only when the
  buffer ends in `echo`ed text, reproducing the Nim build's interleaving
  (`gittle.lua`).

## 2. Porting conventions

These are what keep forty modules written in parallel compatible.

1. **One file per Nim module**, `local M = {} … return M`, required by bare
   name: `require "repository"`, `require "cmd.foreachref"`. If two modules
   would require each other at load time, require lazily inside the function.
2. **Exported procs keep their Nim name** as `M.name`; private procs become
   `local function`. Same camelCase. The only renames are in the table in §3.
3. **Plain functions, object first**: `repository.readObject(r, o)`, never
   `r:readObject(o)`. Nim's method-call sugar `r.refs.readRef(x)` becomes
   `refs.readRef(repository.refs(r), x)`. The exceptions are `Opts`
   (`o:has`, `o:val`, `o:vals`, `o:count`, `o:occurrences()`, `o:splitArgs()`)
   and the SHA-1
   context (`c:update(s)`, `c:finish()`).
4. **Record fields keep their Nim names.** A Nim `object` becomes a table
   with the same fields, documented with `---@class`.
5. **Enums become strings**: the identifier with its lowercase prefix removed
   and the first letter lowercased — `okFlag` → `"flag"`, `rpAll` → `"all"`,
   `opCherryPick` → `"cherryPick"`, `lrNone` → `"none"`. An enum whose values
   have explicit strings (`irAuthor = "AUTHOR"`) uses those strings.
   `ObjectType` uses git's names (above). Where Nim compares enums by order,
   use an explicit rank table.
6. **Tuples returned become multiple return values**, in declaration order:
   `let (p, off) = r.findPacked(o)` → `local p, off = repository.findPacked(r, o)`.
   A tuple that contains a `GitObject` is flattened (`oid, kind, data`).
   Tuples *stored* in arrays or fields become tables with the field names.
7. **`var` out-parameters become return values.** A `bool` + `var x` "try"
   function returns `x` or `nil`. Otherwise return the result, then the outs.
8. **Iterators become generic-`for` iterators** (a closure or a stateless
   function), or return an array when the caller always collects anyway.
9. **Indices.** Positions *into Lua strings* are 1-based. Offsets that are
   *data* — a pack offset, a byte position stored in a file — stay 0-based
   numbers, and conversion happens at the point of use with a comment.
   This is the single largest source of porting bugs; be explicit.
10. **Searches are plain**: `str.find(s, x)` or `s:find(x, 1, true)`. A path,
    ref name or user string is never used as a Lua pattern. When a pattern is
    wanted, write it as one and escape what needs escaping.
11. **Numbers.** Lua numbers are doubles, exact to 2^53: sizes, offsets and
    timestamps are fine. 32-bit wrap-around uses `bit` (whose results are
    *signed* int32 — normalise with `% 4294967296` if the value is printed or
    compared). `div` → `math.floor(a / b)`, `mod` → `%` (sign differs for
    negatives: Nim's `mod` truncates; use `math.fmod` where that matters).
12. **Errors.** `fail`/`failIf` from `util` for everything user-facing;
    never `error("…")` with a string for those. Nim's
    `try … except GittleError` is `util.catch(fn, …)`, which returns
    `false, msg` for a GittleError and rethrows anything else. `defer` and
    `finally` are `util.finally(fn, cleanup)`.
13. **Output.** `util.echo(...)` is Nim's `echo` (adds `"\n"`); without the
    newline it is `io.stdout:write`, and stderr is `io.stderr:write`. Commands
    return their exit status as an integer.
14. **Stdlib.** `str` stands in for `strutils`, `path` for `os` paths, `sys`
    for `os`/`posix` file and process calls (`sys.fileExists`, `sys.dirExists`,
    `sys.listDir`, `sys.lstat`, `sys.mkdirAll`, `sys.removeAll`, `sys.rename`,
    `sys.spawn`/`sys.wait`/`sys.run`/`sys.capture`, `sys.mmap`, `sys.setenv`).
    Environment variables are `os.getenv(name)` (nil when unset — Nim's
    `getEnv` returned "", so write `os.getenv(x) or ""`).
15. **Types.** Every exported function has `---@param`/`---@return`, every
    record a `---@class`. `./check.sh` (LuaLS) must be clean. LuaLS
    annotations are comments and are not counted as code.
16. **Comments.** Each module opens with what it is and why it is shaped the
    way it is — shorter than the Nim's, which remains the long-form
    reference; keep the `git-source.c:function` citations. Each function keeps
    a one-or-two line `---` summary. Say so where the Lua differs on purpose.
17. **Hot loops.** Localise library functions (`local byte = string.byte`),
    avoid creating closures per iteration, and keep bulk binary data (packs,
    the index file) in FFI memory or in one string read with `string.byte`.
18. **No globals.** LuaLS flags them.
19. **Layout** (applied by the line-count pass of 2026-12-02, which took the
    tree from 14,435 to 13,813 lines without touching what a line does):
    - the `require`s go several to a `local` line, up to 100 columns, in the
      order they were written;
    - a block whose body is one short statement goes on one line:
      `if not o then return nil end`, `function M.header(k, n) return … end`,
      when the result fits in 100 columns;
    - a helper two modules need lives once, in the lower one
      (`sequencer.headOid`, `util.be32`, `util.pathField`, `Opts:splitArgs`);
    - and `repository.uniqueAbbrev(repo, o)` without a length means
      `core.abbrev=auto`, so callers do not pass `autoAbbrev` themselves.

---

## 3. Names that changed in the foundation modules

| Nim | Lua |
|---|---|
| `$oid` | `oid.hex(o)` |
| `parseOid(s)` / `tryParseOid(s, o)` | `oid.parse(s)` / `oid.tryParse(s)` → oid or nil |
| `nullOid`, `isNull`, `OidLen`, `OidHexLen` | `oid.null`, `oid.isNull`, `oid.len`, `oid.hexLen` |
| `tryParsePrefix(s, p)`, `matches(p, o)`, `lowerBound(p)` | `oid.tryParsePrefix(s)` → lowercase hex or nil, `oid.matches(p, o)`, `oid.lowerBound(p)` |
| `cmp(a, b)` on Oids, `a < b` | `oid.cmp(a, b)`, `a < b` |
| `toOid(digest)` | the digest *is* the Oid (20-byte string) |
| `ObjectType`, `$kind`, `otCommit` … | `"commit"` … ; the string is its own `$` |
| `parseObjectType`, `packTypeFromInt`, `objectHeader` | `objects.parseType`, `objects.packType`, `objects.header` |
| `hashObject(kind, data)` | `objects.hash(kind, data)` |
| `GitObject` | two values `kind, data` |
| `readLooseAt(p)`, `readLooseHeaderAt(p)` | → `kind, data`; → `kind, size` |
| `parseLooseHeader(buf)` | → `kind, size, bodyAt` (bodyAt 1-based) |
| `TreeEntry`, `treeEntries(data)` | `for _, mode, name, o in objects.treeEntries(data)` |
| `modeRegular` … `modeTree` | `objects.modeRegular` … numbers |
| `initSha1()`, `c.update(s)`, `c.finish()`, `sha1(s)` | `sha1.new()`, `c:update(s)`, `c:updatePtr(p, n)`, `c:finish()` → 20-byte string, `sha1.digest(s)` |
| `inflateExact(p, n, out)`, `inflatePrefix`, `inflateAll` | same names; `p` may be an FFI pointer or a Lua string; `inflateExact` → `data, consumed` |
| `deflateAll(p, n, level)`, `ZBestSpeed` | `zlib.deflate(s, level)`, `zlib.BEST_SPEED` |
| `crc32(p, n)` | `zlib.crc32(p, n, crc?)` |
| `Inflater`/`openInflater`/`pump` | not ported yet: add to `zlib.lua` if a streaming caller needs it |
| `c.repo` (Ctx) | `cli.repo(c)` |
| `opt("-m|--message", okValue, arg = "<m>", help = "…")` | `cli.opt{"-m|--message", "value", arg = "<m>", help = "…"}` |
| `parse(spec, argv, cmd, synopsis, numeric, abbrev)` | `cli.parse(…)` same order → `Opts` |
| `o.has "x"`, `o.val("x", d)`, `o.vals`, `o.count`, `occurrences` | `o:has("x")`, `o:val("x", d)`, `o:vals`, `o:count`, `for k, v in o:occurrences()` |
| `echo x` | `util.echo(x)` |
| `exitWith`, `fail`, `failIf`, `quotePath`, `pathField`, `interpolate`, `dateNow`, `readWholeFile`, `readIfExists`, `writeFileAtomic` | same names in `util` |
| `algorithm.sort(t, cmp)` | `util.sortStable(t, lt)` |
| `startsWith`, `endsWith`, `strip`, `split`, `splitLines`, `splitWhitespace`, `replace`, `toLowerAscii`, `alignLeft`, `align`, `spaces`, `parseInt` | `str.*` (`str.lower`; `str.parseInt` → number or nil) |
| `a / b`, `parentDir`, `lastPathPart`, `isAbsolute`, `absolutePath(p, base).normalizedPath`, `normalizedPath`, `relativePath` | `path.join(a, b)`, `path.parentDir`, `path.lastPart`, `path.isAbsolute`, `path.absNorm(p, base)`, `path.normalize`, `path.relative(p, base)` |
| `fileExists`, `dirExists`, `symlinkExists`, `walkDir`, `createDir`, `removeDir`, `removeFile`, `moveFile` | `sys.fileExists`, `sys.dirExists`, `sys.isSymlink`, `sys.listDir` → names, kinds, `sys.mkdirAll`, `sys.removeAll`, `sys.unlink`, `sys.rename` |
