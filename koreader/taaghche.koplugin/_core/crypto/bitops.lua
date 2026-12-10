--[[--
32-bit bitwise helpers that work on **every** Lua KOReader can run on.

KOReader ships LuaJIT 2.0/2.1 on every device (Kindle arm, Kobo arm, PocketBook,
Android arm64/x86, desktop x86_64/arm64), so `require("bit")` is the normal
path.  But the crypto here is the *floor* of the plugin — it has to keep working
if that ever changes — so this module resolves the operators in this order:

    1. `bit`     LuaJIT, or Lua 5.1 + the C `bit` library
    2. `bit32`   Lua 5.2 / 5.3
    3. `load()`  Lua 5.3+ native `& | ~ << >>` operators, compiled at load time
    4. arithmetic per-nibble fallback (any Lua 5.1+, no C library at all)

Every function takes and returns a value in `[0, 2^32)` — unsigned.  LuaJIT's
`bit` returns signed int32 results when both operands fit, and the C `bit`
library is signed all the way down, so `u32()` normalises after every op.

No `ffi`, no `.so`, no C: this is the reason the plugin can be one directory
you drop into `koreader/plugins/`.

@module taaghche.crypto.bitops
]]

local M = {}

local floor = math.floor
local M32 = 4294967296          -- 2^32

--- Normalise to unsigned 32 bits.  `%` already yields a non-negative result
--- for a positive modulus, so this also fixes the signed returns.
local function u32(x)
    return x % M32
end
M.u32 = u32

local function tryrequire(name)
    local ok, m = pcall(require, name)
    if ok and type(m) == "table" and type(m.band) == "function" then
        return m
    end
    return nil
end

--- Lua 5.3+ has `& | ~ << >>` built in.  Detect them by *compiling* a chunk
--- rather than by sniffing `_VERSION` — 5.5 exists, and so do future ones.
local function native_ops()
    local f = load([[
        local function band(a,b) return a & b end
        local function bor(a,b)  return a | b end
        local function bxor(a,b) return a ~ b end
        local function bnot(a)   return ~a end
        local function lshift(a,n) return a << n end
        local function rshift(a,n) return a >> n end
        return {band=band,bor=bor,bxor=bxor,bnot=bnot,lshift=lshift,rshift=rshift}
    ]])
    if not f then return nil end
    local ok, ops = pcall(f)
    if ok and type(ops) == "table" then return ops end
    return nil
end

-- `TQ_BITOPS=arith` forces the last-resort path; the test harness uses it to
-- prove the fallback actually works rather than merely being written.
local force_arith = (os and os.getenv and os.getenv("TQ_BITOPS")) == "arith"
local mod, ops
if not force_arith then
    mod = tryrequire("bit")
    ops = mod or native_ops()
end

if mod then
    --------------------------------------------------------------- 1 & 2
    local band, bor, bxor, bnot = mod.band, mod.bor, mod.bxor, mod.bnot
    local lshift, rshift = mod.lshift, mod.rshift

    M.band = function(a, b) return u32(band(a, b)) end
    M.bor = function(a, b) return u32(bor(a, b)) end
    M.bxor = function(a, b) return u32(bxor(a, b)) end
    M.bnot = function(a) return u32(bnot(a)) end
    M.lshift = function(a, n) return u32(lshift(a, n)) end
    M.rshift = function(a, n) return u32(rshift(a, n)) end
    M.source = "bitlib:" .. (mod.arshift and "bit" or "bit32")
elseif ops then
    --------------------------------------------------------------- 3
    for k, v in pairs(ops) do M[k] = function(a, n) return u32(v(a, n)) end end
    M.source = "native-operators (" .. _VERSION .. ")"
else
    --------------------------------------------------------------- 4
    -- Nibble tables: xor/and/or over 0..15, then 8 nibbles per word.
    local XT, AT, OT = {}, {}, {}
    for i = 0, 15 do
        for j = 0, 15 do
            local vx, va, vo, p = 0, 0, 0, 1
            for b = 0, 3 do
                local bi = floor(i / p) % 2
                local bj = floor(j / p) % 2
                if bi ~= bj then vx = vx + p end
                if bi == 1 and bj == 1 then va = va + p end
                if bi == 1 or bj == 1 then vo = vo + p end
                p = p * 2
            end
            local k = i * 16 + j + 1
            XT[k], AT[k], OT[k] = vx, va, vo
        end
    end

    local function nibbles(a, b, T)
        local out, p = 0, 1
        for _ = 1, 8 do
            local lo = a % 16
            local hi = b % 16
            out = out + T[lo * 16 + hi + 1] * p
            a = floor(a / 16)
            b = floor(b / 16)
            p = p * 16
        end
        return out
    end

    M.band = function(a, b) return nibbles(a, b, AT) end
    M.bor = function(a, b) return nibbles(a, b, OT) end
    M.bxor = function(a, b) return nibbles(a, b, XT) end
    M.bnot = function(a) return u32(4294967295 - a) end
    -- (a << n) mod 2^32 == (a mod 2^(32-n)) * 2^n.  Reducing *first* keeps both
    -- operands under 2^32, so the product is exact in a double; shifting the two
    -- 16-bit halves separately instead lets the high half wrap into the low bits.
    M.lshift = function(a, n)
        return (a % 2 ^ (32 - n)) * 2 ^ n
    end
    M.rshift = function(a, n) return floor(a / 2 ^ n) end
    M.source = "arithmetic (no bit library, no native operators)"
end

--------------------------------------------------------------- shared helpers

--- Rotate left within 32 bits.
function M.rotl(a, n)
    if n == 0 then return u32(a) end
    return M.bor(M.lshift(a, n), M.rshift(a, 32 - n))
end

--- Rotate right within 32 bits.
function M.rotr(a, n)
    if n == 0 then return u32(a) end
    return M.bor(M.rshift(a, n), M.lshift(a, 32 - n))
end

--- 32-bit add, wrapping.  Plain arithmetic: exact in a double (< 2^33).
function M.add(a, b)
    return (u32(a) + u32(b)) % M32
end

return M