--[[--
The OpenSSL/libcrypto accelerator: the same surface as
`taaghche.crypto.aes` + `taaghche.crypto.chacha20`, but the work happens in C.

KOReader already bundles libcrypto (`crypto` is in the **monolibtic** redirect
list in `ffi/loadlib.lua`, so on current builds it lives inside
`libkoreader-monolibtic.so`), and `ffi/crypto.lua` in koreader-base already
wraps part of it — but only `EVP_aes_*_ecb`, and the only thing KOReader itself
calls from it is `pbkdf2_hmac_sha1` (Wi-Fi PSK in `wpa_supplicant.lua`).  There
is **no ChaCha20** anywhere in koreader-base.

So this module declares what we actually need and nothing more:

    EVP_aes_128_ecb / EVP_aes_128_cbc      AES, both directions
    EVP_chacha20                           the ChaCha layer
    EVP_CipherInit_ex / Update / Final     one streaming call each

Nothing is prebuilt: LuaJIT's FFI is JIT-compiled per architecture at run time,
so one source file covers armv7, aarch64, x86_64 and arm64 alike.  The only
requirement is that libcrypto is loadable — which is why `taaghche.crypto.backend`
falls back to the pure-Lua implementation when it is not.

**The ChaCha nonce trick.**  Taaghche uses the *Bernstein* ChaCha20 — a 32-byte
key, a **64-bit** nonce and a 64-bit counter — which pycryptodome expresses as
`ChaCha20.new(key=<32 bytes>, nonce=<8 bytes>)`.  OpenSSL's `EVP_chacha20` is
the RFC 8439 *IETF* variant: a 32-bit counter and a 96-bit nonce.  The two state
layouts coincide exactly when the nonce is zero-padded:

    Bernstein : x12,x13 = counter (64 LE)   x14,x15 = nonce
    IETF      : x12     = counter (32 LE)   x13,x14,x15 = nonce

    =>  IV = counter(4 LE) || `00000000` || nonce8

gives a byte-identical keystream for any counter below 2^32 (64 GB of stream,
against a 4 MB book).  Verified against the RFC 8439 §2.3.2 vector and against
the pure-Lua implementation on real books.

@module taaghche.crypto.openssl
]]

local ffi = require("ffi")

local M = {}

--------------------------------------------------------------- loading

ffi.cdef[[
typedef struct evp_cipher_st EVP_CIPHER;
typedef struct evp_cipher_ctx_st EVP_CIPHER_CTX;
const EVP_CIPHER *EVP_aes_128_ecb(void);
const EVP_CIPHER *EVP_aes_128_cbc(void);
const EVP_CIPHER *EVP_chacha20(void);
EVP_CIPHER_CTX *EVP_CIPHER_CTX_new(void);
void EVP_CIPHER_CTX_free(EVP_CIPHER_CTX *);
int EVP_CIPHER_CTX_set_padding(EVP_CIPHER_CTX *, int);
int EVP_CipherInit_ex(EVP_CIPHER_CTX *, const EVP_CIPHER *, void *,
                      const unsigned char *, const unsigned char *, int);
int EVP_CipherUpdate(EVP_CIPHER_CTX *, unsigned char *, int *,
                     const unsigned char *, int);
int EVP_CipherFinal_ex(EVP_CIPHER_CTX *, unsigned char *, int *);
]]

--- Versioned sonames, newest first.  KOReader's `ffi.loadlib` knows how to find
--- these (libs/, the monolibtic .so, and on macOS the Homebrew prefix); outside
--- KOReader we try a short list by hand.
local CANDIDATES = { "crypto", 57, "crypto", 3, "crypto", "1.1", "crypto", "1.0.0" }

local function load_crypto()
    -- 1. an explicit override (the test harness uses this on macOS, where the
    --    system /usr/lib/libcrypto.dylib aborts the process on dlopen)
    local forced = os and os.getenv and os.getenv("TQ_CRYPTO_LIB")
    if forced and forced ~= "" then
        local ok, h = pcall(ffi.load, forced)
        if ok then return h, forced end
    end

    -- 2. KOReader's own loader — this is the path that matters on a device
    if not ffi.loadlib then pcall(require, "ffi.loadlib") end
    if ffi.loadlib then
        local ok, h = pcall(ffi.loadlib, unpack(CANDIDATES))
        if ok and h then return h, "ffi.loadlib" end
    end

    -- 3. plain LuaJIT, by name
    for _, n in ipairs{ "libcrypto.so.3", "libcrypto.so.1.1", "libcrypto.so",
                        "libcrypto.57.dylib", "libcrypto.3.dylib" } do
        local ok, h = pcall(ffi.load, n)
        if ok and h then return h, n end
    end
    return nil
end

local C, whence = load_crypto()

M.name = "openssl"
M.lib = whence
M.available = (C ~= nil)

-- Always return the table, never nil: in Lua 5.1/LuaJIT a loader that returns
-- nil makes `require` hand back **true**, which is a nasty thing for the caller
-- to have to guess about.
if not C then
    M.error = "libcrypto not found"
    return M
end

local aes_ecb, aes_cbc, chacha20
local has_aes = pcall(function()
    aes_ecb = C.EVP_aes_128_ecb()
    aes_cbc = C.EVP_aes_128_cbc()
end)
if not has_aes or aes_ecb == nil or aes_cbc == nil then
    M.available = false
    M.error = "EVP_aes_128_* unavailable"
    return M
end

local has_chacha = pcall(function()
    chacha20 = C.EVP_chacha20()
end)
if not has_chacha or chacha20 == nil then
    chacha20 = nil
end

--------------------------------------------------------------- helpers

local function check16(data, what)
    if type(data) ~= "string" or #data % 16 ~= 0 then
        return ("%s must be a multiple of 16 bytes, got %s"):format(what, tostring(type(data) == "string" and #data or type(data)))
    end
    return nil
end

local function check_key(key, iv)
    if type(key) ~= "string" or #key ~= 16 then
        return ("AES-128 key must be 16 bytes, got %s"):format(tostring(type(key) == "string" and #key or type(key)))
    end
    if iv ~= nil and (type(iv) ~= "string" or #iv ~= 16) then
        return ("AES-128 IV must be 16 bytes, got %s"):format(tostring(type(iv) == "string" and #iv or type(iv)))
    end
    return nil
end

local function evp(cipher, key, iv, data, enc)
    local ctx = C.EVP_CIPHER_CTX_new()
    if ctx == nil then return nil, "EVP_CIPHER_CTX_new" end
    if C.EVP_CipherInit_ex(ctx, cipher, nil, key, iv, enc) ~= 1 then
        C.EVP_CIPHER_CTX_free(ctx); return nil, "CipherInit"
    end
    C.EVP_CIPHER_CTX_set_padding(ctx, 0)

    local n = #data
    local out = ffi.new("unsigned char[?]", n + 32)
    local ul, fl = ffi.new("int[1]"), ffi.new("int[1]")
    if C.EVP_CipherUpdate(ctx, out, ul, data, n) ~= 1 then
        C.EVP_CIPHER_CTX_free(ctx); return nil, "CipherUpdate"
    end
    local o = ul[0]
    if C.EVP_CipherFinal_ex(ctx, out + o, fl) ~= 1 then
        C.EVP_CIPHER_CTX_free(ctx); return nil, "CipherFinal"
    end
    o = o + fl[0]
    C.EVP_CIPHER_CTX_free(ctx)
    return ffi.string(out, o)
end

--------------------------------------------------------------- the surface

M.aes = {}

function M.aes.ecb_decrypt(key, data)
    local bad = check_key(key) or check16(data, "ECB input")
    if bad then return nil, bad end
    return evp(aes_ecb, key, nil, data, 0)
end

function M.aes.ecb_encrypt(key, data)
    local bad = check_key(key) or check16(data, "ECB input")
    if bad then return nil, bad end
    return evp(aes_ecb, key, nil, data, 1)
end

function M.aes.cbc_decrypt(key, iv, data)
    local bad = check_key(key, iv) or check16(data, "CBC input")
    if bad then return nil, bad end
    return evp(aes_cbc, key, iv, data, 0)
end

function M.aes.cbc_encrypt(key, iv, data)
    local bad = check_key(key, iv) or check16(data, "CBC input")
    if bad then return nil, bad end
    return evp(aes_cbc, key, iv, data, 1)
end

if chacha20 ~= nil then
    M.chacha = {}

    --- ChaCha20 keystream XOR.  IV = counter(4 LE) || 00000000 || nonce8.
    function M.chacha.xor(key, nonce, data)
        assert(#key == 32 and #nonce == 8, "ChaCha20 needs a 32-byte key and an 8-byte nonce")
        local iv = ffi.new("unsigned char[16]")       -- counter 0, nonce 00000000||nonce8
        ffi.copy(iv + 8, nonce, 8)
        local ctx = C.EVP_CIPHER_CTX_new()
        if ctx == nil then return nil, "ctx" end
        if C.EVP_CipherInit_ex(ctx, chacha20, nil, key, iv, 1) ~= 1 then
            C.EVP_CIPHER_CTX_free(ctx); return nil, "init"
        end
        local n = #data
        local out = ffi.new("unsigned char[?]", math.max(n, 1))
        local ul = ffi.new("int[1]")
        local rc = C.EVP_CipherUpdate(ctx, out, ul, data, n)
        C.EVP_CIPHER_CTX_free(ctx)
        if rc ~= 1 then return nil, "update" end
        return ffi.string(out, ul[0])
    end

    --- Raw keystream (tests only).
    function M.chacha.keystream(key, nonce, n)
        return M.chacha.xor(key, nonce, string.rep("\0", n))
    end
end

return M, whence