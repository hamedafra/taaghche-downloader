#!/usr/bin/env bash
# Everything the plugin's crypto needs, end to end.
#
#   ./run.sh              vectors only, on LuaJIT
#   ./run.sh --books      vectors + the three real books (needs a session)
#   ./run.sh --all        both, on every interpreter and both backends
#
# The point of this harness is that the Lua side never trusts itself: every
# primitive is checked against pycryptodome, both backends are checked against
# each other, and the book stage is md5-compared against the Python decoder.
set -euo pipefail
cd "$(dirname "$0")"

MODE="${1:-vectors}"

# On macOS the system /usr/lib/libcrypto.dylib aborts the process when dlopened
# (LibreSSL's "loading libcrypto in an unsafe way" check) and LibreSSL 3.3.6 has
# no EVP_chacha20 at all, so experiments point at Homebrew's OpenSSL 3.
BREW_CRYPTO="$(brew --prefix openssl@3 2>/dev/null)/lib/libcrypto.dylib"
[ -f "$BREW_CRYPTO" ] && export TQ_CRYPTO_LIB="$BREW_CRYPTO"

python3 make_vectors.py > vectors.txt

md5of() { command -v md5 >/dev/null && md5 -q "$1" || md5sum "$1" | cut -d' ' -f1; }

run_vectors() {           # $1 = interpreter
    echo "--- vectors [$1]"
    "$1" test_crypto.lua vectors.txt | sed -n '1,2p;$p'
}

run_books() {             # $1 = interpreter, $2 = label
    echo "--- books [$2]"
    "$1" test_crypto.lua vectors.txt --books | grep -E '^book|^ +plaintext|ALL|FAIL'
    for p in "/tmp/tqlua_21447.epub /tmp/tq21447.epub" \
             "/tmp/tqlua_14771.epub /tmp/d14771.epub" \
             "/tmp/tqlua_349422.pdf /tmp/d349422.pdf"; do
        set -- $p
        a=$(md5of "$1"); b=$(md5of "$2")
        [ "$a" = "$b" ] && echo "  OK   $(basename "$1")  $a" \
                        || echo "  DIFF $(basename "$1")  $a != $b"
    done
}

run_vectors luajit

if [ "$MODE" = "--books" ] || [ "$MODE" = "--all" ]; then
    python3 fetch_blobs.py 21447 14771 349422
    run_books luajit "openssl"
    TQ_BACKEND=pure run_books luajit "pure-lua"
fi

if [ "$MODE" = "--all" ]; then
    for lua_bin in lua lua5.4 lua5.3 lua5.1; do
        command -v "$lua_bin" >/dev/null || continue
        run_vectors "$lua_bin"
        TQ_BITOPS=arith run_vectors "$lua_bin"
    done
fi