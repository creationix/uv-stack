#!/bin/sh
# UVBox, with its machine code and without, against BusyBox and the system's own tools, on Linux.
# Usage: bench/uvbox/run.sh UVBOX [BUSYBOX]. Prints a Markdown table: median time and peak memory.
set -e
here=$(cd "$(dirname "$0")" && pwd)
box=$(realpath "$1")
busybox=${2:-$(command -v busybox || true)}
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cc -O2 -static -o "$dir/measure" "$here/measure.c"

# 256 MB of text: this repository's specifications, over and over.
cat "$here"/../../docs/*.md > "$dir/once"
while [ "$(wc -c < "$dir/once")" -lt 16777216 ]; do cat "$dir/once" "$dir/once" > "$dir/twice"; mv "$dir/twice" "$dir/once"; done
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do head -c 16777216 "$dir/once"; done > "$dir/text"

export LC_ALL=C # so that the system's wc reads bytes too
cell() {
  if got=$("$dir/measure" "$@" 2>/dev/null); then printf ' %s ms, %s MB |' ${got}; else printf ' – |'; fi
}
row() { # NAME RUNS INPUT APPLET [ARG...]
  name=$1 runs=$2 input=$3
  shift 3
  printf '| %s |' "$name"
  UVSTACK_JIT=1 cell "$runs" "$input" "$box" "$@"
  UVSTACK_JIT=0 cell "$runs" "$input" "$box" "$@"
  if [ -n "$busybox" ]; then cell "$runs" "$input" "$busybox" "$@"; else printf ' – |'; fi
  cell "$runs" "$input" "$@"
  echo
}
echo '| | UVBox | UVBox, interpreted | BusyBox | System |'
echo '|---|---|---|---|---|'
row '`true`: start and exit' 200 - true
row '`echo hello`' 200 - echo hello
row '`cat` a 256 MB file' 5 - cat "$dir/text"
row '`cat` standard input' 5 "$dir/text" cat
row '`wc -c`' 5 "$dir/text" wc -c
row '`wc -l`' 5 "$dir/text" wc -l
row '`wc -w`' 3 "$dir/text" wc -w
row '`tail -n 10`, standard input' 5 "$dir/text" tail -n 10
row '`head -n 100000`' 5 "$dir/text" head -n 100000
