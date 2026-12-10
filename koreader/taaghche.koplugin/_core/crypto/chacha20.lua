--[[--
ChaCha20 (Bernstein / DJB variant: 32-byte key, **8-byte** nonce, 64-bit counter)
in pure Lua.

Taaghche's EPUB container is `ChaCha20(key = KS[0:32], nonce = KS[40:48], ctr = 0)`
XORed over the whole file, so the only thing we ever need is the keystream — the
module exposes `xor` directly and never materialises it.

This matches pycryptodome's `ChaCha20.new(key=<32 bytes>, nonce=<8 bytes>)`: the
counter occupies words 12–13 as a 64-bit little-endian integer starting at 0, and
the nonce words 14–15.  Taaghche's streams are far below 2^32 blocks, so the high
counter word stays 0, but it is carried anyway.

Same portability story as `taaghche.crypto.bitops`: no `ffi`, no `.so`, no C.

Verified against `Crypto.Cipher.ChaCha20` by `harnesses/lua/test_crypto.lua`.

@module taaghche.crypto.chacha20
]]

local bitops = require("_core.crypto.bitops")

local bxor, rotl, band = bitops.bxor, bitops.rotl, bitops.band
local byte, char, concat = string.byte, string.char, table.concat

local M = {}

local CONST = { 0x61707865, 0x3320646e, 0x79622d32, 0x6b206574 }
local bor = bitops.bor

--- Little-endian u32 from four bytes.
local function le_word(s, i)
    return band(bor(bor(bor(byte(s, i), byte(s, i + 1) * 0x100),
                        byte(s, i + 2) * 0x10000),
                    byte(s, i + 3) * 0x1000000), 0xffffffff)
end

local function qr(x, a, b, c, d)
    x[a] = bitops.add(x[a], x[b]); x[d] = rotl(bxor(x[d], x[a]), 16)
    x[c] = bitops.add(x[c], x[d]); x[b] = rotl(bxor(x[b], x[c]), 12)
    x[a] = bitops.add(x[a], x[b]); x[d] = rotl(bxor(x[d], x[a]), 8)
    x[c] = bitops.add(x[c], x[d]); x[b] = rotl(bxor(x[b], x[c]), 7)
end

--- Build the 16-word initial state.
--@param key string 32 bytes
--@param nonce string 8 bytes
--@param ctr_lo number
--@param ctr_hi number
local function init_state(key, nonce, ctr_lo, ctr_hi)
    local x = { CONST[1], CONST[2], CONST[3], CONST[4] }
    for i = 0, 7 do
        x[5 + i] = le_word(key, 4 * i + 1)
    end
    x[13] = ctr_lo
    x[14] = ctr_hi
    x[15] = le_word(nonce, 1)
    x[16] = le_word(nonce, 5)
    return x
end

--- Produce one 64-byte keystream block.  Mutates and returns `x`.
local function block(x)
    local w = { x[1], x[2], x[3], x[4], x[5], x[6], x[7], x[8],
                x[9], x[10], x[11], x[12], x[13], x[14], x[15], x[16] }
    for _ = 1, 10 do
        -- column rounds
        qr(w, 1, 5, 9, 13); qr(w, 2, 6, 10, 14); qr(w, 3, 7, 11, 15); qr(w, 4, 8, 12, 16)
        -- diagonal rounds (1-based: 0-based (0,5,10,15) (1,6,11,12) (2,7,8,13) (3,4,9,14))
        qr(w, 1, 6, 11, 16); qr(w, 2, 7, 12, 13); qr(w, 3, 8, 9, 14); qr(w, 4, 5, 10, 15)
    end
    for i = 1, 16 do
        w[i] = bitops.add(w[i], x[i])
    end
    return w
end

local function emit(t, w)
    for i = 1, 16 do
        local v = w[i]
        t[#t + 1] = char(band(v, 0xff), band(bitops.rshift(v, 8), 0xff),
                         band(bitops.rshift(v, 16), 0xff), bitops.rshift(v, 24))
    end
end

local function bump(x)
    local lo = x[13] + 1
    if lo >= 0x100000000 then lo = 0; x[14] = (x[14] + 1) % 0x100000000 end
    x[13] = lo
end

--- Raw keystream of `n` bytes (mostly for tests).
--@return string
function M.keystream(key, nonce, n, ctr_lo, ctr_hi)
    assert(#key == 32 and #nonce == 8, "ChaCha20 needs a 32-byte key and an 8-byte nonce")
    local x = init_state(key, nonce, ctr_lo or 0, ctr_hi or 0)
    local out = {}
    local blocks = math.ceil(n / 64)
    for _ = 1, blocks do
        emit(out, block(x))
        bump(x)
    end
    local s = concat(out)
    return n >= #s and s or s:sub(1, n)
end

--- `data` XOR keystream.  Length need not be a multiple of 64.
--@return string
function M.xor(key, nonce, data, ctr_lo, ctr_hi)
    assert(#key == 32 and #nonce == 8, "ChaCha20 needs a 32-byte key and an 8-byte nonce")
    local x = init_state(key, nonce, ctr_lo or 0, ctr_hi or 0)
    local n = #data
    local out = {}
    local i = 1
    while i <= n do
        local w = block(x)
        bump(x)
        local stop = i + 63
        if stop > n then stop = n end
        local chunk = {}
        local ci = 1
        for j = i, stop do
            local kv = w[math.floor((ci - 1) / 4) + 1]
            local shift = (ci - 1) % 4 * 8
            chunk[#chunk + 1] = char(bxor(byte(data, j), band(bitops.rshift(kv, shift), 0xff)))
            ci = ci + 1
        end
        out[#out + 1] = concat(chunk)
        i = stop + 1
    end
    return concat(out)
end

--- Exposed for the test harness: one raw block from an initial state.
M._block = block
M._init_state = init_state

return M
