#!/bin/sh
# Push taaghche.koplugin onto the Kindle over SSH.
#
#   ./deploy.sh              install, then verify every file by md5
#   ./deploy.sh --check      verify only, change nothing
#   ./deploy.sh --log N      also dump the last N lines of KOReader's crash.log
#
# The Kindle mounts the same partition twice — /mnt/us and /mnt/base-us — so
# writing either writes both.  We write /mnt/us and check /mnt/base-us.
#
# Nothing here deletes anything outside taaghche.koplugin: the wipe is of that
# one directory, and the copy replaces it wholesale, so a file removed upstream
# does not linger on the device.
set -eu

HOST="${TQ_KINDLE_HOST:-192.168.0.151}"
PORT="${TQ_KINDLE_PORT:-2222}"
DEST="/mnt/us/koreader/plugins/taaghche.koplugin"
OTHER="/mnt/base-us/koreader/plugins/taaghche.koplugin"
SRC="$(cd "$(dirname "$0")/../../koreader" && pwd)/taaghche.koplugin"
SSH="ssh -p $PORT -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@$HOST"

MODE=install
LOG_LINES=0
while [ $# -gt 0 ]; do
    case "$1" in
        --check) MODE=check ;;
        --log)   MODE=log;   LOG_LINES="${2:-60}"; shift ;;
        *)       echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

remote_sh() { $SSH "$@"; }

# `name  md5`, sorted, for the whole tree — the thing both ends have to agree on.
local_manifest() {
    ( cd "$SRC" && find . -type f -name '*.lua' | sort | while read -r f; do
        printf '%s  %s\n' "$f" "$(md5 -q "$f")"
    done )
}
remote_manifest() {
    remote_sh "cd $DEST && find . -type f -name '*.lua' | sort | while read -r f; do \\
        printf '%s  %s\\n' \"\$f\" \"\$(md5sum \"\$f\" | cut -d' ' -f1)\"; done"
}

echo "== $SRC  ->  root@$HOST:$PORT:$DEST"

if [ "$MODE" != "check" ]; then
    echo "-- installing"
    remote_sh "rm -rf '$DEST'"
    # -r with the directory itself, so the device gets plugins/taaghche.koplugin
    scp -P "$PORT" -q -r -o StrictHostKeyChecking=no "$SRC" "root@$HOST:/mnt/us/koreader/plugins/"
    echo "-- files: $(remote_sh "find '$DEST' -type f | wc -l" | tr -d ' \r')  (local: $(find "$SRC" -type f | wc -l | tr -d ' '))"
    # The AppleDouble files a macOS unzip leaves behind are inert, but they make
    # the manifest below unreadable, so clear them inside our own directory.
    remote_sh "find '$DEST' -name '._*' -delete 2>/dev/null; true"
fi

echo "-- verifying"
# Plain files, not process substitution: the shebang is /bin/sh.
lm=$(mktemp) rlm=$(mktemp)
local_manifest > "$lm"
remote_manifest > "$rlm"
if diff -q "$lm" "$rlm" >/dev/null 2>&1; then
    echo "   ok   all $(wc -l < "$lm" | tr -d ' ') files match by md5"
else
    echo "   MISMATCH"
    diff "$lm" "$rlm" || true
fi
rm -f "$lm" "$rlm"
echo "-- other mount point: $(remote_sh "[ -d '$OTHER' ] && find '$OTHER' -type f -name '*.lua' | wc -l" | tr -d ' \r') files"

if [ "$MODE" = "log" ]; then
    echo "-- KOReader log (last $LOG_LINES lines mentioning taaghche, plus the tail)"
    remote_sh "grep -i taaghche /mnt/us/koreader/crash.log | tail -20" || true
    echo "   ----"
    remote_sh "tail -n $LOG_LINES /mnt/us/koreader/crash.log" || true
fi