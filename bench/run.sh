#!/bin/sh
# Time each benchmark on a release build of uvstack-vm: sh bench/run.sh [vm-binary]
set -e
cd "$(dirname "$0")/.."
VM=${1:-native/zig-out/bin/uvstack-vm}
for f in bench/*.uvs; do
  out=$(mktemp)
  UVSTACK_VM_BIN=$VM node bin/uvstack.js build "$f" -o "$out" 2>/dev/null
  best=""
  for i in 1 2 3; do
    s=$(date +%s%N); "$VM" "$out" >/dev/null; e=$(date +%s%N)
    t=$(( (e - s) / 1000000 ))
    if [ -z "$best" ] || [ "$t" -lt "$best" ]; then best=$t; fi
  done
  printf '%-10s %6s ms\n' "$(basename "$f" .uvs)" "$best"
  rm -f "$out"
done
