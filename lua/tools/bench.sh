#!/usr/bin/env bash
# Time and memory, git vs gittle (Nim) vs gittle (LuaJIT), on the reference
# repository (git.git: ~82k commits, 425k objects, one 330 MiB pack).
#
#   tools/bench.sh [-n RUNS] [--heavy] [filter-regex]
#
# Each workload runs RUNS times per tool (default 3) under GNU time; the table
# shows the best wall-clock time and the peak resident set size of that run.
# Peak RSS is `ru_maxrss`: the largest single process, so a command that
# spawns diff(1) or upload-pack reports whichever of them peaked highest.
# Both gittles mmap the pack and its index, so pack pages they touch count
# toward RSS the same way in both; git mmaps them too.
#
# Read-only workloads run on $REFREPO directly; anything that might write
# (status refreshes the index) runs in a scratch clone.  --heavy adds a full
# `clone file://` of the reference repository (~minutes each).
#
# Output: a Markdown table on stdout, and the raw numbers as TSV in
# $OUT (default bench.tsv in the scratch directory).
set -u
RUNS=3 HEAVY=0 FILTER=.
while [ $# -gt 0 ]; do
  case $1 in
    -n) RUNS=$2; shift ;;
    --heavy) HEAVY=1 ;;
    *) FILTER=$1 ;;
  esac
  shift
done

HERE=$(cd "$(dirname "$0")/../.." && pwd)
REFREPO=${REFREPO:-$HOME/.cache/claude/refgit}
GIT=$REFREPO/git
export GIT_EXEC_PATH=$REFREPO PATH=$REFREPO:$PATH
NIM=$HERE/build/gittle
LUA=$HERE/lua/gittle
SCRATCH=${SCRATCH:-${TMPDIR:-/tmp}/gittle-bench}
OUT=${OUT:-$SCRATCH/bench.tsv}
mkdir -p "$SCRATCH"

# A scratch clone for workloads that may write, and fixed inputs.
WORK=$SCRATCH/work
[ -d "$WORK/.git" ] || "$GIT" clone -q "$REFREPO" "$WORK"
[ -f "$SCRATCH/oids20k" ] ||
  "$GIT" -C "$REFREPO" rev-list --objects --all | cut -c1-40 | head -20000 >"$SCRATCH/oids20k"
[ -f "$SCRATCH/big.bin" ] || head -c 100000000 /dev/urandom >"$SCRATCH/big.bin"

# name | directory | stdin file | arguments (after the tool)
WORKLOADS=(
  "startup (version)|$REFREPO|/dev/null|version"
  "rev-parse HEAD|$REFREPO|/dev/null|rev-parse HEAD"
  "cat-file -p HEAD|$REFREPO|/dev/null|cat-file -p HEAD"
  "cat-file --batch (20k objects)|$REFREPO|$SCRATCH/oids20k|cat-file --batch"
  "cat-file --batch-check (20k)|$REFREPO|$SCRATCH/oids20k|cat-file --batch-check"
  "log -n 2000|$REFREPO|/dev/null|-c log.mailmap=false log -n 2000"
  "log --format=%H (all)|$REFREPO|/dev/null|log --format=%H"
  "log -p -n 200|$REFREPO|/dev/null|-c log.mailmap=false log -p -n 200"
  "rev-list --all|$REFREPO|/dev/null|rev-list --all"
  "rev-list --objects HEAD|$REFREPO|/dev/null|rev-list --objects HEAD"
  "ls-tree -r HEAD|$REFREPO|/dev/null|ls-tree -r HEAD"
  "ls-files|$WORK|/dev/null|ls-files"
  "status|$WORK|/dev/null|status --porcelain"
  "diff --stat v2.40.0 v2.45.0|$REFREPO|/dev/null|diff --stat v2.40.0 v2.45.0"
  "grep -n strbuf_addf|$WORK|/dev/null|grep -n strbuf_addf"
  "hash-object 100 MB|$SCRATCH|/dev/null|hash-object big.bin"
)
[ $HEAVY = 1 ] && WORKLOADS+=("clone file:// (full)|$SCRATCH|/dev/null|clone -q file://$REFREPO clone-TOOL")

# run TOOL-BINARY DIR STDIN ARGS... -> "seconds kib status", best of RUNS
measure() {
  local bin=$1 dir=$2 in=$3; shift 3
  local best="" line t m s
  for _ in $(seq "$RUNS"); do
    rm -rf "$SCRATCH"/clone-TOOL
    line=$(cd "$dir" && /usr/bin/time -f "%e %M %x" -o "$SCRATCH/t" \
             "$bin" "$@" <"$in" >/dev/null 2>"$SCRATCH/err"; tail -1 "$SCRATCH/t")
    read -r t m s <<<"$line"
    if [ -z "$best" ] || awk "BEGIN{exit !($t < ${best%% *})}"; then best="$t $m $s"; fi
  done
  rm -rf "$SCRATCH"/clone-TOOL
  echo "$best"
}

fmt() { # "seconds kib status" -> cell
  local t m s; read -r t m s <<<"$1"
  [ "$s" = 0 ] || { echo "exit $s"; return; }
  awk -v t="$t" -v m="$m" 'BEGIN{printf "%.2fs / %.1f MiB", t, m/1024}'
}

: >"$OUT"
echo "| workload | git | gittle (Nim) | gittle (LuaJIT) | Lua/Nim time | Lua/Nim RAM |"
echo "|---|---|---|---|---|---|"
for w in "${WORKLOADS[@]}"; do
  IFS='|' read -r name dir in args <<<"$w"
  [[ $name =~ $FILTER ]] || continue
  # shellcheck disable=SC2086
  g=$(measure "$GIT" "$dir" "$in" $args)
  n=$(measure "$NIM" "$dir" "$in" $args)
  l=$(measure "$LUA" "$dir" "$in" $args)
  printf '%s\t%s\t%s\t%s\n' "$name" "$g" "$n" "$l" >>"$OUT"
  read -r nt nm ns <<<"$n"; read -r lt lm ls <<<"$l"
  ratio=$(awk -v a="$lt" -v b="$nt" -v c="$lm" -v d="$nm" -v s1="$ns" -v s2="$ls" 'BEGIN{
    if (s1 != 0 || s2 != 0) { print "- | -"; exit }
    printf "%s | %.2fx", (b > 0.005 ? sprintf("%.2fx", a/b) : "~"), c/d }')
  echo "| $name | $(fmt "$g") | $(fmt "$n") | $(fmt "$l") | $ratio |"
done
