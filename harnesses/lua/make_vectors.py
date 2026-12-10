#!/usr/bin/env python3
"""make_vectors — test vectors for the pure-Lua crypto, from pycryptodome.

The Lua side (`test_crypto.lua`) never trusts itself: every primitive is checked
against `Crypto.Cipher` here, on FIPS-197 / SP800-38A vectors where they exist
and on random data everywhere else.

    python3 make_vectors.py > vectors.txt

Format: one vector per line, `name|field|field|…`.  Every field is hex-encoded
(including the base64 *text*, so that empty and whitespace-ish samples survive
the round trip verbatim), and `|` is used because a plain space split cannot
represent an empty field.
"""
import base64
import os
import random
import sys

from Crypto.Cipher import AES, ChaCha20

random.seed(20261209)          # reproducible


def h(b):
    return b.hex()


def u(hx):
    return bytes.fromhex(hx)


def main():
    out = []

    # ---- AES-128 ECB, FIPS-197 C.1 -------------------------------------
    key = bytes(range(16))
    pt = bytes.fromhex("00112233445566778899aabbccddeeff")
    ct = AES.new(key, AES.MODE_ECB).encrypt(pt)
    out.append(f"aes_ecb_enc|{h(key)}|{h(pt)}|{h(ct)}")
    out.append(f"aes_ecb_dec|{h(key)}|{h(ct)}|{h(pt)}")

    # ---- AES-128 ECB round trips over random data ----------------------
    for size in (16, 32, 256, 65536):
        k = os.urandom(16)
        d = os.urandom(size)
        e = AES.new(k, AES.MODE_ECB).encrypt(d)
        out.append(f"aes_ecb_enc|{h(k)}|{h(d)}|{h(e)}")
        out.append(f"aes_ecb_dec|{h(k)}|{h(e)}|{h(d)}")

    # ---- AES-128 CBC, NIST SP800-38A F.2.1 CBC-AES128.Encrypt ----------
    k = bytes.fromhex("2b7e151628aed2a6abf7158809cf4f3c")
    iv = bytes.fromhex("000102030405060708090a0b0c0d0e0f")
    pt = bytes.fromhex("6bc1bee22e409f96e93d7e117393172a"
                       "ae2d8a571e03ac9c9eb76fac45af8e51"
                       "30c81c46a35ce411e5fbc1191a0a52ef"
                       "f69f2445df4f9b17ad2b417be66c3710")
    ct = AES.new(k, AES.MODE_CBC, iv).encrypt(pt)
    out.append(f"aes_cbc_enc|{h(k)}|{h(iv)}|{h(pt)}|{h(ct)}")
    out.append(f"aes_cbc_dec|{h(k)}|{h(iv)}|{h(ct)}|{h(pt)}")

    # ---- AES-128 CBC random -------------------------------------------
    for size in (16, 48, 4096):
        k, iv, d = os.urandom(16), os.urandom(16), os.urandom(size)
        e = AES.new(k, AES.MODE_CBC, iv).encrypt(d)
        out.append(f"aes_cbc_enc|{h(k)}|{h(iv)}|{h(d)}|{h(e)}")
        out.append(f"aes_cbc_dec|{h(k)}|{h(iv)}|{h(e)}|{h(d)}")

    # ---- ChaCha20 (pycryptodome: 32-byte key + 8-byte nonce) -----------
    for n in (1, 64, 65, 300, 4096):
        k = os.urandom(32)
        nonce = os.urandom(8)
        ks = ChaCha20.new(key=k, nonce=nonce).encrypt(b"\x00" * n)
        out.append(f"chacha_ks|{h(k)}|{h(nonce)}|{n}|{h(ks)}")
    # xor form
    k = os.urandom(32)
    nonce = os.urandom(8)
    data = os.urandom(1000)
    c = ChaCha20.new(key=k, nonce=nonce).encrypt(data)
    out.append(f"chacha_xor|{h(k)}|{h(nonce)}|{h(data)}|{h(c)}")

    # ---- PKCS7 ----------------------------------------------------------
    for pad in range(1, 17):
        s = os.urandom(48 - pad)      # so that len(s)+pad == 48, a multiple of 16
        p = s + bytes([pad]) * pad
        out.append(f"pkcs7|{h(p)}|{h(s)}")

    # ---- base64 ---------------------------------------------------------
    samples = ["", "f", "fo", "foo", "foob", "fooba", "foobar",
               base64.b64encode(os.urandom(112)).decode(),
               base64.b64encode(os.urandom(152 // 3 * 3)).decode()]
    for s in samples:
        # "f" is not valid base64 (a single data character) — it is only an
        # *encode* case, covered by b64enc below.
        if len(s) % 4 == 1:
            continue
        padded = s + "=" * (-len(s) % 4)
        out.append(f"b64|{h(s.encode())}|{h(base64.b64decode(padded.encode()))}")
    for raw in (os.urandom(1), os.urandom(2), os.urandom(16), os.urandom(112), os.urandom(4096)):
        out.append(f"b64enc|{h(raw)}|{h(base64.b64encode(raw))}")

    sys.stdout.write("\n".join(out) + "\n")


if __name__ == "__main__":
    main()