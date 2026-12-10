--[[--
The Taaghche container scheme, in Lua.

This is the direct port of `harnesses/android/taaghche_decode.py` — same four
stages, same constants, byte-for-byte.  Everything below is AES-128, ChaCha20,
PKCS#7 and base64: **no custom hash, no native code**, which is why the whole
thing can live in a KOReader plugin directory.

    Stage 1  record material, per book
        raw    = b64dec(indexData)                                  -- 112 bytes
        record = AES-128-CBC-Dec(raw, RECKEY, RECIV) + PKCS7        -- 108 bytes
                 struct28[0:28] | key2[28:44] | X(48)[44:92] | data1[92:108]

    Stage 2  keystr, per book
        cand1  = AES-128-CBC-Dec(data1, H1[0:16], IV1504)
        keystr = AES-128-CBC-Dec(cand1, key2,     IV1504)           -- 16 bytes

    Stage 3  container — two forms, and which one depends on the source
        wire  (order/book's downloadUrl)      : AES-ECB-Dec, PKCS7
        cache (<id>_3.epub in the app's own store)
                                             : ChaCha20(KS[0:32], KS[40:48], ctr=0) XOR,
                                               then AES-ECB-Dec, PKCS7

    Stage 4  order / license check (optional)
        K16   = b64dec(dbkey after "!!"/"!"/"")
        order = AES-128-ECB-Dec(K16, T)                             -- NoPadding

The build constants are **not** user secrets — KS/H1/IV1504/RECKEY/RECIV/T are
per-*app-build* values lifted out of libnative_libs.so v10.1.5 arm64.  The only
per-user input is the contact + password the user types, and the only per-book
input is `indexData` from `order/book`.

**Stage 3 was wrong for a long time**, and the smoke test is what caught it.  The
reverse engineering was done against `<id>_3.epub` files pulled off the device, so
the ChaCha pass looked like part of the wire format.  It is not:

    21447   wire 93163e88…   cache 8107f8bd…   xor(ks, wire) == cache
    14771   wire dcc6e289…   cache 678e07c7…   xor(ks, wire) == cache
    349422  wire cbd503bf…   cache cbd503bf…   identical

Both epubs differ from their cached copy by exactly one ChaCha pass over the whole
file, and ECB on the *wire* bytes yields the PK-zip at the size `book.files[]`
promises.  PDFs are identical either way, so the extra layer belongs to the app's
epub cache and not to the transport.  The plugin downloads from the wire, so it
needs ECB alone; `decode_container` tries that first and falls back to the cached
form, which is also why `ctype` is a form and not a rendition.

@module taaghche.crypto.taaghche
]]

local M = {}

-- The scheme does not know or care which backend is underneath: libcrypto when
-- it loads, the pure-Lua floor when it does not.  See taaghche.crypto.backend.
local backend = require("_core.crypto.backend")
local aes = backend.aes
local chacha = backend.chacha
local b64 = backend.b64

M.backend = backend

--------------------------------------------------------------- build constants

--- Hex string -> bytes.
local function unhex(h)
    return (h:gsub("%x%x", function(p) return string.char(tonumber(p, 16)) end))
end

M.BUILDS = {
    ["10.1.5-arm64"] = {
        -- KS = hash64("KS"): the ChaCha state.  Universal across books.
        ks = unhex("6db77e1243aaa628428b08fc0c0981fe2"
                .. "0ccf3a803815ed371d1ab1374d78434b"
                .. "9e493f5b2b02862a2ac8ff3bb083266"
                .. "653067b520be1cb69db9f27b2bf33510"),
        -- H1: only the first 16 bytes are used, as the first CBC key.
        h1 = unhex("dbb6f452f4f9d382916188d852d33431"),
        iv1504 = unhex("62e02cac036c656e767ef545a577725d"),
        reckey = unhex("e414a44ca793726dea18f79d1c90844e"),
        reciv = unhex("e681f1980b0038f38a1b1aa3811dbeb5"),
        t = {
            ["!!"]   = unhex("e1e5c0d20e243effaed28353b79a1776"),
            ["!"]    = unhex("9e06870900ca6da9199bea747f5f1ab2"),  -- EPUB single-!
            ["!pdf"] = unhex("24fd23d8b333eb2f0c0d509133dcb244"),  -- PDF single-! (0xdcccc @ 0x63d)
            [""]     = unhex("21402324255e262a5157455254595549"),  -- un-prefixed
        },
    },
}

M.DEFAULT_BUILD = "10.1.5-arm64"

--------------------------------------------------------------- stages

local function hexs(s)
    return (s:gsub(".", function(c) return ("%02x"):format(c:byte()) end))
end
M.hex = hexs

--- Stage 1: indexData (152-char base64) -> 108-byte record material.
function M.record_from_blob(blob, build)
    build = build or M.BUILDS[M.DEFAULT_BUILD]
    if type(blob) ~= "string" then return nil, "blob must be a string" end
    local raw = b64.decode(blob:gsub("%s", ""))
    if #raw == 0 or #raw % 16 ~= 0 then
        return nil, ("blob decodes to %d bytes (not a multiple of 16)"):format(#raw)
    end
    local dec, err = aes.cbc_decrypt(build.reckey, build.reciv, raw)
    if not dec then return nil, err or "CBC decrypt failed" end
    return aes.pkcs7_unpad(dec)
end

--- Split the record into struct28 | key2 | data1.
function M.keyparts(record)
    if type(record) ~= "string" or #record < 108 then
        return nil, ("record is %s bytes, expected >= 108"):format(
            tostring(type(record) == "string" and #record or type(record)))
    end
    return record:sub(1, 28), record:sub(29, 44), record:sub(93, 108)
end

--- Stage 2: record material -> the 16-byte keystr (the container's AES key).
function M.keystr_from_record(record, build)
    build = build or M.BUILDS[M.DEFAULT_BUILD]
    local struct28, key2, data1 = M.keyparts(record)
    if not struct28 then return nil, key2 end
    local iv = build.iv1504
    local cand1, err1 = aes.cbc_decrypt(build.h1:sub(1, 16), iv, data1)
    if not cand1 then return nil, err1 or "stage 2a CBC decrypt failed" end
    return aes.cbc_decrypt(key2, iv, cand1)
end

--- Stage 3a: the **wire** container — what `order/book`'s downloadUrl serves.
--- AES-128-ECB-Dec then PKCS#7, and nothing else.  Epubs and PDFs alike.
function M.decode_wire(data, keystr)
    if type(data) ~= "string" or #data == 0 or #data % 16 ~= 0 then
        return nil, ("wire container length %s is not a multiple of 16"):format(
            tostring(type(data) == "string" and #data or type(data)))
    end
    local dec, err = aes.ecb_decrypt(keystr, data)
    if not dec then return nil, err or "ECB decrypt failed" end
    return aes.pkcs7_unpad(dec)
end

--- Stage 3b: the **app-cache** container — `<id>_3.epub` as the app stores it.
--- The same bytes XOR'd with the ChaCha20 keystream, then the same ECB pass.
--- XOR is an involution, so one keystream pass goes both ways.
function M.decode_cache(data, keystr, build)
    if type(data) ~= "string" or #data == 0 or #data % 16 ~= 0 then
        return nil, ("cache container length %s is not a multiple of 16"):format(
            tostring(type(data) == "string" and #data or type(data)))
    end
    build = build or M.BUILDS[M.DEFAULT_BUILD]
    local ks = build.ks
    local mid, cerr = chacha.xor(ks:sub(1, 32), ks:sub(41, 48), data)
    if not mid then return nil, cerr or "ChaCha20 failed" end
    local dec, derr = aes.ecb_decrypt(keystr, mid)
    if not dec then return nil, derr or "ECB decrypt failed" end
    return aes.pkcs7_unpad(dec)
end

--- Names kept for the harnesses, which have always called them by rendition.
M.decode_epub = M.decode_cache
M.decode_pdf = M.decode_wire

--- Try both forms and keep whichever produces a real magic.
--@param ctype string|nil "wire" | "cache" | anything else (default) = try both
--@return string, string?  plaintext, error
function M.decode_container(data, keystr, build, ctype)
    build = build or M.BUILDS[M.DEFAULT_BUILD]
    local function magic_ok(s)
        return type(s) == "string"
            and (s:sub(1, 4) == "PK\x03\x04" or s:sub(1, 5) == "%PDF-")
    end
    local function attempt(fn)
        local ok, out = pcall(fn)
        if ok and magic_ok(out) then return out end
    end

    if ctype == "wire" then
        local out = M.decode_wire(data, keystr)
        if magic_ok(out) then return out end
        return nil, "ECB did not produce a valid magic"
    elseif ctype == "cache" then
        local out = M.decode_cache(data, keystr, build)
        if magic_ok(out) then return out end
        return nil, "ChaCha+ECB did not produce a valid magic"
    end

    -- auto: the wire form first, because that is what the plugin downloads and
    -- it is the cheaper of the two by a full ChaCha pass.
    local out = attempt(function() return M.decode_wire(data, keystr) end)
        or attempt(function() return M.decode_cache(data, keystr, build) end)
    if out then return out end
    return nil, "neither ECB nor ChaCha+ECB produced a valid magic"
end

--- Unwrap `order.key` into candidate 16-byte container AES keys.
--- Free books, purchased books and free samples arrive without `indexData` and
--- carry their AES key wrapped in `order.key`:
---   - `"!<b64>"`  -> EPUB uses `build.t["!"]`, PDF uses `build.t["!pdf"]`
---   - `"<b64>"`   -> legacy un-prefixed uses `build.t[""]`
---   - `"!!<b64>"` -> subscription file-id (not a container key; uses `indexData`)
--@return table list of 16-byte candidate keys
function M.keys_from_order_key(order_key, build)
    build = build or M.BUILDS[M.DEFAULT_BUILD]
    if type(order_key) ~= "string" or order_key == "" then return {} end
    if order_key:sub(1, 2) == "!!" then return {} end

    local keys = {}
    if order_key:sub(1, 1) == "!" then
        local k16 = b64.decode(order_key:sub(2):gsub("%s", ""))
        if #k16 ~= 16 then return {} end
        local k_epub = aes.ecb_decrypt(build.t["!"], k16)
        if k_epub and #k_epub == 16 then keys[#keys + 1] = k_epub end
        local k_pdf = aes.ecb_decrypt(build.t["!pdf"], k16)
        if k_pdf and #k_pdf == 16 then keys[#keys + 1] = k_pdf end
    else
        local k16 = b64.decode(order_key:gsub("%s", ""))
        if #k16 ~= 16 then return {} end
        local k_plain = aes.ecb_decrypt(build.t[""], k16)
        if k_plain and #k_plain == 16 then keys[#keys + 1] = k_plain end
    end
    return keys
end

--- Stage 4: "<id>:<wrappers><b64>" -> order text (license check only).
function M.order_from_dbkey(dbkey, build)
    build = build or M.BUILDS[M.DEFAULT_BUILD]
    local id, rest = dbkey:match("^([^:]*):(.*)$")
    if not rest then return nil, "dbkey has no ':'" end
    local t
    if rest:sub(1, 2) == "!!" then
        t, rest = build.t["!!"], rest:sub(3)
    elseif rest:sub(1, 1) == "!" then
        t, rest = build.t["!"], rest:sub(2)
    else
        t, rest = build.t[""], rest
    end
    local k16 = b64.decode(rest)
    if #k16 ~= 16 then return nil, ("K16 is %d bytes, expected 16"):format(#k16) end
    return aes.ecb_decrypt(t, k16)
end

return M