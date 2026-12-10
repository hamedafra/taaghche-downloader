#!/bin/sh
# Download through the plugin's own chain, on the Kindle, and verify every output.
#
#   ./verify_epub.sh                 21447 14771 349422
#   ./verify_epub.sh 21447           just one
#
# See verify_epub.lua for what "verified" means here.
set -eu
cd "$(dirname "$0")"
HOST="${TQ_KINDLE_HOST:-192.168.0.151}"
PORT="${TQ_KINDLE_PORT:-2222}"
REMOTE=/mnt/us/tq_verify_epub.lua
ARGS=""
for a in "$@"; do ARGS="$ARGS $a"; done

scp -P "$PORT" -q -o StrictHostKeyChecking=no verify_epub.lua "root@$HOST:$REMOTE"
ssh -p "$PORT" -o StrictHostKeyChecking=no "root@$HOST" \
    "/mnt/us/koreader/luajit $REMOTE$ARGS; rm -f $REMOTE"
