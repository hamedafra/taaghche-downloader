--[[--
AES-128 in pure Lua: ECB and CBC, encrypt and decrypt.

Same portability story as `taaghche.crypto.bitops` — no `ffi`, no `.so`, no C,
no 5.3-only features.  Everything goes through the bit-ops shim, so it runs on
LuaJIT (every KOReader device) and on plain Lua 5.1+ too.

Speed comes from the four classic T-tables: one lookup plus four xors per column
per round instead of sixteen S-box lookups and a MixColumns.  The tables are
built once at `require` time.

The decryption tables fold InvMixColumns in, which is why `dec_block` indexes the
state words in the rotated order (s0, s3, s2, s1) — InvShiftRows takes row *r* of
column *c* from column *(c-r) mod 4*.

Tables are Lua arrays of u32.  8 × 256 numbers is ~32 KB of Lua memory, which
nothing on a Kindle notices; packing them into strings instead costs four
`string.byte` calls per lookup and is about twice as slow.

Verified block-for-block against `Crypto.Cipher.AES` (FIPS-197 vectors plus the
real Taaghche containers) by `harnesses/lua/test_crypto.lua`.

@module taaghche.crypto.aes
]]

local bitops = require("_core.crypto.bitops")

local band, bxor, rshift, lshift, bor =
    bitops.band, bitops.bxor, bitops.rshift, bitops.lshift, bitops.bor, bitops.rotl
local byte, char, concat, floor = string.byte, string.char, table.concat, math.floor

local M = {}

--------------------------------------------------------------- GF(2^8)

--- Multiply by x in GF(2^8) / (x^8+x^4+x^3+x+1).  The reduction is 0x11b, not
--- 0x1b: xoring only 0x1b would leave the 0x100 bit set and every product would
--- drift out of the field.
local function xtime(a)
    local t = lshift(a, 1)
    if t >= 256 then t = bxor(t, 0x11b) end
    return t
end

--- Multiply by n in GF(2^8).  Only used at table-build time.
local function mul(a, n)
    local r = 0
    for _ = 1, 8 do
        if n % 2 == 1 then r = bxor(r, a) end
        n = floor(n / 2)
        a = xtime(a)
    end
    return r
end
M._mul = mul

--------------------------------------------------------------- S-boxes

local S, Si = {}, {}
do
    -- log/antilog over the generator 3, then the FIPS-197 affine map.
    -- NOTE: the step is "multiply by 3" (= xtime(x) ^ x), not "xtime" — walking
    -- with xtime alone only visits the 51 powers of two.
    local logt, antilog = {}, {}
    local x = 1
    for i = 0, 254 do
        antilog[i] = x
        logt[x] = i
        x = bxor(xtime(x), x)
        if x == 1 then break end
    end
    -- FIPS-197 §4.1.2: s = y ^ rotl8(y,1) ^ rotl8(y,2) ^ rotl8(y,3) ^ rotl8(y,4) ^ 0x63.
    -- The rotation is inside **8 bits**, not 32.
    local function rot8(y, n)
        return band(bor(lshift(y, n), rshift(y, 8 - n)), 0xff)
    end
    local function affine(y)
        local s = y
        for k = 1, 4 do s = bxor(s, rot8(y, k)) end
        return bxor(s, 0x63)
    end
    for i = 0, 255 do
        local y = (i == 0) and 0 or antilog[(255 - logt[i]) % 255]
        local v = affine(y)
        S[i] = v
        Si[v] = i
    end
end

-- the S-box is checked against FIPS-197 rather than trusted
assert(S[0x00] == 0x63 and S[0x01] == 0x7c and S[0x53] == 0xed)
assert(Si[0x63] == 0x00 and Si[0x7c] == 0x01 and Si[0xed] == 0x53)

--------------------------------------------------------------- T-tables

local Te0, Te1, Te2, Te3 = {}, {}, {}, {}
local Td0, Td1, Td2, Td3 = {}, {}, {}, {}

--- Pack four bytes into a u32.  Nested pairs on purpose: `bitops.bor` is a
--- two-argument wrapper, so a four-argument `bor(a,b,c,d)` would silently drop
--- the last two.
local function word(a, b, c, d)
    return bor(bor(lshift(a, 24), lshift(b, 16)), bor(lshift(c, 8), d))
end

for i = 0, 255 do
    local s = S[i]
    local s2 = xtime(s)
    local s3 = bxor(s2, s)
    -- Te_k holds the MixColumns coefficients of w_k across (b0,b1,b2,b3)
    Te0[i + 1] = word(s2, s, s, s3)      -- 02,01,01,03
    Te1[i + 1] = word(s3, s2, s, s)      -- 03,02,01,01
    Te2[i + 1] = word(s, s3, s2, s)      -- 01,03,02,01
    Te3[i + 1] = word(s, s, s3, s2)      -- 01,01,03,02

    local f = Si[i]
    -- Td_k holds **column k** of the InvMixColumns matrix, not row k:
    --     out[r] = Σ_k IM[r][k]·in[k]   =>   Td_k[r] = IM[r][k]·f
    -- (writing the rows here instead is the one mistake that is easy to make
    -- and hard to see — it only corrupts decryption, never encryption.)
    Td0[i + 1] = word(mul(f, 14), mul(f, 9), mul(f, 13), mul(f, 11))
    Td1[i + 1] = word(mul(f, 11), mul(f, 14), mul(f, 9), mul(f, 13))
    Td2[i + 1] = word(mul(f, 13), mul(f, 11), mul(f, 14), mul(f, 9))
    Td3[i + 1] = word(mul(f, 9), mul(f, 13), mul(f, 11), mul(f, 14))
end

local function b0(w) return band(rshift(w, 24), 0xff) end
local function b1(w) return band(rshift(w, 16), 0xff) end
local function b2(w) return band(rshift(w, 8), 0xff) end
local function b3(w) return band(w, 0xff) end

--------------------------------------------------------------- key expansion

--- Expand a 16-byte key into 44 round-key words (1-based flat array).
function M.expand_key(key)
    assert(#key == 16, "AES-128 key must be 16 bytes, got " .. #key)
    local w = {}                            -- 0-based, 44 entries
    for i = 0, 3 do
        w[i] = word(byte(key, 4 * i + 1), byte(key, 4 * i + 2),
                    byte(key, 4 * i + 3), byte(key, 4 * i + 4))
    end
    local rcon = 1
    for i = 4, 43 do
        local t
        if i % 4 == 0 then
            local p = w[i - 1]
            -- RotWord (b0,b1,b2,b3) -> (b1,b2,b3,b0), SubBytes, ^ Rcon
            t = word(bxor(S[band(rshift(p, 16), 0xff)], rcon),
                     S[band(rshift(p, 8), 0xff)],
                     S[band(p, 0xff)],
                     S[band(rshift(p, 24), 0xff)])
            rcon = xtime(rcon)
        else
            t = w[i - 1]
        end
        w[i] = bxor(w[i - 4], t)
    end
    local out = {}
    for i = 0, 43 do out[i + 1] = w[i] end
    return out
end

--------------------------------------------------------------- round-key tables

-- The Td tables fold InvMixColumns into the round, so the round key XORed at the
-- end of a Td round has to be the *InvMixColumns'd* one:
--     InvMixColumns(col ^ RK) == InvMixColumns(col) ^ InvMixColumns(RK)
-- because AddRoundKey touches one column and InvMixColumns acts within a column.
-- Round key 0 is the exception — the last decryption round has no InvMixColumns
-- — so `wi` keeps key 0 raw and mixes keys 1..10.
--
-- Return BOTH: `w` for the initial AddRoundKey(10) and the final round, `wi` for
-- every round inside the Td loop.
local IMC = {
    { 14, 11, 13, 9 },
    { 9, 14, 11, 13 },
    { 13, 9, 14, 11 },
    { 11, 13, 9, 14 },
}

local function gmul(a, n)
    local r = 0
    for _ = 1, 8 do
        if n % 2 == 1 then r = bxor(r, a) end
        n = floor(n / 2)
        a = xtime(a)
    end
    return r
end

local function imc_word(x)
    local b = { b0(x), b1(x), b2(x), b3(x) }
    local o = {}
    for r = 0, 3 do
        local m = IMC[r + 1]
        o[r + 1] = bxor(bxor(gmul(b[1], m[1]), gmul(b[2], m[2])),
                        bxor(gmul(b[3], m[3]), gmul(b[4], m[4])))
    end
    return word(o[1], o[2], o[3], o[4])
end

--- Raw schedule plus the InvMixColumns'd one (rounds 1..10).
--@return table, table
function M.expand_key_both(key)
    local w = M.expand_key(key)
    local wi = {}
    for i = 1, 44 do
        -- round r = (i-1) // 4; key 0 (i <= 4) stays raw
        wi[i] = (i <= 4) and w[i] or imc_word(w[i])
    end
    return w, wi
end

--------------------------------------------------------------- block helpers

local function load_block(s, i)
    return byte(s, i), byte(s, i + 1), byte(s, i + 2), byte(s, i + 3)
end

--- Four state words -> 16 bytes, appended to `t`.
local function put4(t, a, b, c, d)
    t[#t + 1] = char(b0(a), b1(a), b2(a), b3(a),
                     b0(b), b1(b), b2(b), b3(b),
                     b0(c), b1(c), b2(c), b3(c),
                     b0(d), b1(d), b2(d), b3(d))
end

--- Encrypt one block given as four state words.  Returns 4 words.
local function enc_words(w, s0, s1, s2, s3)
    s0 = bxor(s0, w[1])
    s1 = bxor(s1, w[2])
    s2 = bxor(s2, w[3])
    s3 = bxor(s3, w[4])
    for r = 1, 9 do
        local k = r * 4        -- round key r, i.e. words w[4r..4r+3]
        local t0 = bxor(bxor(Te0[b0(s0) + 1], Te1[b1(s1) + 1]),
                        bxor(Te2[b2(s2) + 1], Te3[b3(s3) + 1]))
        local t1 = bxor(bxor(Te0[b0(s1) + 1], Te1[b1(s2) + 1]),
                        bxor(Te2[b2(s3) + 1], Te3[b3(s0) + 1]))
        local t2 = bxor(bxor(Te0[b0(s2) + 1], Te1[b1(s3) + 1]),
                        bxor(Te2[b2(s0) + 1], Te3[b3(s1) + 1]))
        local t3 = bxor(bxor(Te0[b0(s3) + 1], Te1[b1(s0) + 1]),
                        bxor(Te2[b2(s1) + 1], Te3[b3(s2) + 1]))
        s0 = bxor(t0, w[k + 1])
        s1 = bxor(t1, w[k + 2])
        s2 = bxor(t2, w[k + 3])
        s3 = bxor(t3, w[k + 4])
    end
    -- round 10: SubBytes + ShiftRows + AddRoundKey, no MixColumns
    local k = 40
    return bxor(word(S[b0(s0)], S[b1(s1)], S[b2(s2)], S[b3(s3)]), w[k + 1]),
           bxor(word(S[b0(s1)], S[b1(s2)], S[b2(s3)], S[b3(s0)]), w[k + 2]),
           bxor(word(S[b0(s2)], S[b1(s3)], S[b2(s0)], S[b3(s1)]), w[k + 3]),
           bxor(word(S[b0(s3)], S[b1(s0)], S[b2(s1)], S[b3(s2)]), w[k + 4])
end

--- Decrypt one block given as four state words.  Returns 4 words.
local function dec_words(w, wi, s0, s1, s2, s3)
    s0 = bxor(s0, w[41])
    s1 = bxor(s1, w[42])
    s2 = bxor(s2, w[43])
    s3 = bxor(s3, w[44])
    -- X10 = ct ^ RK10, then nine rounds using RK9..RK1, then the last round
    -- (no InvMixColumns) with RK0.
    for r = 9, 1, -1 do
        local k = r * 4        -- round key r, i.e. words w[4r..4r+3]
        local t0 = bxor(bxor(Td0[b0(s0) + 1], Td1[b1(s3) + 1]),
                        bxor(Td2[b2(s2) + 1], Td3[b3(s1) + 1]))
        local t1 = bxor(bxor(Td0[b0(s1) + 1], Td1[b1(s0) + 1]),
                        bxor(Td2[b2(s3) + 1], Td3[b3(s2) + 1]))
        local t2 = bxor(bxor(Td0[b0(s2) + 1], Td1[b1(s1) + 1]),
                        bxor(Td2[b2(s0) + 1], Td3[b3(s3) + 1]))
        local t3 = bxor(bxor(Td0[b0(s3) + 1], Td1[b1(s2) + 1]),
                        bxor(Td2[b2(s1) + 1], Td3[b3(s0) + 1]))
        s0 = bxor(t0, wi[k + 1])
        s1 = bxor(t1, wi[k + 2])
        s2 = bxor(t2, wi[k + 3])
        s3 = bxor(t3, wi[k + 4])
    end
    -- round 1: InvShiftRows + InvSubBytes + AddRoundKey(0), no InvMixColumns
    return bxor(word(Si[b0(s0)], Si[b1(s3)], Si[b2(s2)], Si[b3(s1)]), w[1]),
           bxor(word(Si[b0(s1)], Si[b1(s0)], Si[b2(s3)], Si[b3(s2)]), w[2]),
           bxor(word(Si[b0(s2)], Si[b1(s1)], Si[b2(s0)], Si[b3(s3)]), w[3]),
           bxor(word(Si[b0(s3)], Si[b1(s2)], Si[b2(s1)], Si[b3(s0)]), w[4])
end

--------------------------------------------------------------- block wrappers

--- Encrypt one 16-byte block of `s` at 1-based offset `i`.  Returns 4 words.
function M.enc_block(w, s, i)
    return enc_words(w, word(load_block(s, i)), word(load_block(s, i + 4)),
                     word(load_block(s, i + 8)), word(load_block(s, i + 12)))
end

--- Decrypt one 16-byte block of `s` at 1-based offset `i`.  `w` is the raw
--- schedule (AddRoundKey(10) and the final round), `wi` the InvMixColumns'd one
--- (every round inside the Td loop).  Returns 4 words.
function M.dec_block(w, wi, s, i)
    return dec_words(w, wi, word(load_block(s, i)), word(load_block(s, i + 4)),
                     word(load_block(s, i + 8)), word(load_block(s, i + 12)))
end

--------------------------------------------------------------- modes

-- Blocks land in `out` and are flushed every FLUSH blocks, so the char table
-- never holds more than a couple of thousand entries (a 4 MB PDF would
-- otherwise be 260 000 small strings on a device with 512 MB total).
local FLUSH = 2048

local function check16(data, what)
    local n = #data
    assert(n % 16 == 0, what .. " must be a multiple of 16 bytes, got " .. n)
    return n
end

--- ECB decrypt.  @return string
function M.ecb_decrypt(key, data)
    local w, wi = M.expand_key_both(key)
    check16(data, "ECB input")
    local sink, out = {}, {}
    for b = 1, #data / 16 do
        local a, c, d, e = M.dec_block(w, wi, data, (b - 1) * 16 + 1)
        put4(out, a, c, d, e)
        if #out >= FLUSH then sink[#sink + 1] = concat(out); out = {} end
    end
    sink[#sink + 1] = concat(out)
    return concat(sink)
end

--- ECB encrypt.  @return string
function M.ecb_encrypt(key, data)
    local w = M.expand_key(key)
    check16(data, "ECB input")
    local sink, out = {}, {}
    for b = 1, #data / 16 do
        local a, c, d, e = M.enc_block(w, data, (b - 1) * 16 + 1)
        put4(out, a, c, d, e)
        if #out >= FLUSH then sink[#sink + 1] = concat(out); out = {} end
    end
    sink[#sink + 1] = concat(out)
    return concat(sink)
end

--- CBC decrypt.  `iv` is 16 bytes.  @return string
function M.cbc_decrypt(key, iv, data)
    local w, wi = M.expand_key_both(key)
    check16(data, "CBC input")
    local sink, out = {}, {}
    -- the previous block, as the four *words* enc/dec_block work in
    local p0 = word(load_block(iv, 1))
    local p1 = word(load_block(iv, 5))
    local p2 = word(load_block(iv, 9))
    local p3 = word(load_block(iv, 13))
    for b = 1, #data / 16 do
        local i = (b - 1) * 16 + 1
        local d0, d1, d2, d3 = dec_words(w, wi,
            word(load_block(data, i)), word(load_block(data, i + 4)),
            word(load_block(data, i + 8)), word(load_block(data, i + 12)))
        put4(out, bxor(d0, p0), bxor(d1, p1), bxor(d2, p2), bxor(d3, p3))
        p0 = word(load_block(data, i))
        p1 = word(load_block(data, i + 4))
        p2 = word(load_block(data, i + 8))
        p3 = word(load_block(data, i + 12))
        if #out >= FLUSH then sink[#sink + 1] = concat(out); out = {} end
    end
    sink[#sink + 1] = concat(out)
    return concat(sink)
end

--- CBC encrypt.  `iv` is 16 bytes.  @return string
function M.cbc_encrypt(key, iv, data)
    local w = M.expand_key(key)
    check16(data, "CBC input")
    local sink, out = {}, {}
    local p0 = word(load_block(iv, 1))
    local p1 = word(load_block(iv, 5))
    local p2 = word(load_block(iv, 9))
    local p3 = word(load_block(iv, 13))
    for b = 1, #data / 16 do
        local i = (b - 1) * 16 + 1
        -- CBC encrypts E(P xor C_prev) — the xor goes in *before* the cipher.
        local e0, e1, e2, e3 = enc_words(w,
            bxor(word(load_block(data, i)), p0),
            bxor(word(load_block(data, i + 4)), p1),
            bxor(word(load_block(data, i + 8)), p2),
            bxor(word(load_block(data, i + 12)), p3))
        put4(out, e0, e1, e2, e3)
        p0, p1, p2, p3 = e0, e1, e2, e3
        if #out >= FLUSH then sink[#sink + 1] = concat(out); out = {} end
    end
    sink[#sink + 1] = concat(out)
    return concat(sink)
end

--- Strip PKCS#7 padding.  Returns nil when the padding is not valid.
function M.pkcs7_unpad(s)
    local n = #s
    if n == 0 or n % 16 ~= 0 then return nil end
    local pad = byte(s, n)
    if pad < 1 or pad > 16 or pad > n then return nil end
    for i = n - pad + 1, n do
        if byte(s, i) ~= pad then return nil end
    end
    return s:sub(1, n - pad)
end

--- PKCS#7 pad to a multiple of 16.
function M.pkcs7_pad(s)
    local pad = 16 - (#s % 16)
    return s .. char(pad):rep(pad)
end

--- Exposed for the test harness: the S-box and the four table families.
M._tables = { S = S, Si = Si, Te = { Te0, Te1, Te2, Te3 }, Td = { Td0, Td1, Td2, Td3 } }

return M