#!/bin/sh
# Type-check the Lua sources with lua-language-server (LuaLS); prints one
# `file:line: [code] message` per problem and exits non-zero if there are any.
LUALS=${LUALS:-$HOME/.cache/claude/luals/bin/lua-language-server}
cd "$(dirname "$0")"
out=$(mktemp -d)
"$LUALS" --check . --checklevel=${LEVEL:-Warning} --logpath="$out" >/dev/null 2>&1
luajit tools/luals-report.lua "$out"
rc=$?; rm -rf "$out"; exit $rc
