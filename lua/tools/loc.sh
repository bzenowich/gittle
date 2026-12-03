#!/bin/sh
# Lines of code, counted the way the Nim tree counts them (docs/minimize.md):
# non-blank lines that are not comments.  For Nim that is `#` (doc comments
# `##` included); for Lua it is `--` (LuaLS `---@` annotations included,
# since they are comments to the VM).  Prints engine / commands / total for
# both trees.
cd "$(dirname "$0")/../.."
nim()  { cat "$@" | grep -cvE '^\s*(#|$)'; }
lua()  { cat "$@" | grep -cvE '^\s*(--|$)'; }
all()  { cat "$@" | wc -l; }
printf '%-10s %8s %8s %8s %8s\n' "" engine commands total "raw lines"
printf '%-10s %8s %8s %8s %8s\n' nim "$(nim src/*.nim)" "$(nim src/cmd/*.nim)" \
  "$(nim src/*.nim src/cmd/*.nim)" "$(all src/*.nim src/cmd/*.nim)"
printf '%-10s %8s %8s %8s %8s\n' lua "$(lua lua/src/*.lua)" "$(ls lua/src/cmd/*.lua >/dev/null 2>&1 && lua lua/src/cmd/*.lua || echo 0)" \
  "$(lua lua/src/*.lua lua/src/cmd/*.lua 2>/dev/null)" "$(all lua/src/*.lua lua/src/cmd/*.lua 2>/dev/null)"
