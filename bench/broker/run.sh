#!/bin/sh
# Run the load generator against each broker in turn, on Linux:
#   sh bench/broker/run.sh BROKER [CONNS [TOPICS [CHURN]]]
# BROKER is the UVStack broker packed for this machine:
#   uvstack pack --runtime uvstack-vm-x86_64-linux-musl examples/broker.uvs -o broker
# Needs go and node on the PATH. Prints one JSON line per broker at the end.
set -e
cd "$(dirname "$0")"
BROKER=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
CONNS=${2:-10000}; TOPICS=${3:-100}; CHURN=${4:-30s}
ulimit -n "$(ulimit -Hn)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
go build -o "$work/loadgen" loadgen.go
go build -o "$work/server-go" server.go
port=9100
for kind in uvstack go node; do
  case $kind in
    uvstack) "$BROKER" $port & ;;
    go) "$work/server-go" $port & ;;
    node) node server.mjs $port & ;;
  esac
  server=$!
  sleep 1
  echo "== $kind"
  LOADGEN_CHURN_SOURCES=1 "$work/loadgen" -pid $server -addr 127.0.0.1:$port -conns "$CONNS" -topics "$TOPICS" -churn "$CHURN" -label $kind | tee "$work/$kind.out" | grep -v '^{'
  kill $server; wait $server 2>/dev/null || true
  port=$((port + 1))
  sleep 2
done
for kind in uvstack go node; do tail -1 "$work/$kind.out"; done
