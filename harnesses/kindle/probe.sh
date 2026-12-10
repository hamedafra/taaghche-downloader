#!/bin/sh
# Run harnesses/kindle/probe.lua on the Kindle, with KOReader's own interpreter.
#   ./probe.sh          push, run, remove
#   ./probe.sh --keep   leave it there
set -eu
cd "$(dirname "$0")"
HOST="${TQ_KINDLE_HOST:-192.168.0.151}"
PORT="${TQ_KINDLE_PORT:-2222}"
REMOTE=/mnt/us/tq_probe.lua
KEEP=0
ARGS=""
for a in "$@"; do
    if [ "$a" = "--keep" ]; then KEEP=1; else ARGS="$ARGS $a"; fi
done

scp -P "$PORT" -q -o StrictHostKeyChecking=no probe.lua "root@$HOST:$REMOTE"
ssh -p "$PORT" -o StrictHostKeyChecking=no "root@$HOST" "/mnt/us/koreader/luajit $REMOTE$ARGS"
[ "$KEEP" = 1 ] || ssh -p "$PORT" -o StrictHostKeyChecking=no "root@$HOST" "rm -f $REMOTE"
