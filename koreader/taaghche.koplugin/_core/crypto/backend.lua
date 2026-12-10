--[[--
Which crypto actually runs: libcrypto if it loads, pure Lua if it does not.

Both backends expose the same three tables, so `taaghche.crypto.taaghche` never
knows which one it got:

    backend.aes     ecb_decrypt / ecb_encrypt / cbc_decrypt / cbc_encrypt / pkcs7_*
    backend.chacha  xor(key32, nonce8, data)
    backend.b64     decode / encode

`backend.name` says what was picked and why — worth printing in the plugin's
debug log, and it is what the test harness asserts on.

**Why a floor at all.**  `ffi/crypto.lua` in koreader-base only arrived in
May 2025, and even there only `EVP_aes_*_ecb` is declared; nothing in
koreader-base calls any of it (the sole consumer, `wpa_supplicant.lua`, uses
`pbkdf2_hmac_sha1` for Wi-Fi PSKs).  An older KOReader build, a stripped device,
or a libcrypto that fails to dlopen would otherwise mean no decryption at all.
The pure-Lua path has no version gate and is checked against pycryptodome on
every run, so it stays the default answer and libcrypto is the bonus.

`TQ_BACKEND=pure` forces the floor — that is how the harness proves the two
backends agree byte for byte rather than merely that one of them works.

@module taaghche.crypto.backend
]]

local M = {}

local pure_aes = require("_core.crypto.aes")
local pure_chacha = require("_core.crypto.chacha20")
local b64 = require("_core.crypto.base64")

M.b64 = b64
M.pure = { aes = pure_aes, chacha = pure_chacha, b64 = b64, name = "pure-lua" }

local forced = os and os.getenv and os.getenv("TQ_BACKEND")

local ossl, why
if forced ~= "pure" then
    -- require() returns only the module's first value, so the loader reports
    -- where it found libcrypto on the table, not as a second return.
    local ok, mod = pcall(require, "_core.crypto.openssl")
    if ok and type(mod) == "table" and mod.available then
        ossl, why = mod, mod.lib
    elseif not ok then
        why = "load error: " .. tostring(mod):match("^[^\n]*")
    else
        why = (type(mod) == "table" and mod.error) or "libcrypto not found"
    end
end

if ossl then
    -- PKCS#7 and base64 are a handful of lines each; there is nothing to win by
    -- doing them in C, and keeping one implementation means one thing to test.
    ossl.aes.pkcs7_unpad = pure_aes.pkcs7_unpad
    ossl.aes.pkcs7_pad = pure_aes.pkcs7_pad
    ossl.aes.expand_key = pure_aes.expand_key
    M.active = ossl
    M.name = "openssl via " .. tostring(why)
else
    M.active = M.pure
    M.name = "pure-lua" .. (forced == "pure" and " (forced)" or (" (" .. tostring(why) .. ")"))
end

M.aes = M.active.aes
M.chacha = M.active.chacha or pure_chacha

return M