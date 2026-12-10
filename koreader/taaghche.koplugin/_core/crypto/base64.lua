--[[--
Base64 decode (and encode), pure Lua.

Taaghche hands us three base64 strings — the `indexData` record blob (152 chars),
the order key after the `!!`/`!` wrapper, and the DB key's payload — so decoding
is the only direction that matters, but encode is here for the test vectors.

Standard alphabet, `+` and `/`, `=` padding.  Whitespace and newlines are skipped.

@module taaghche.crypto.base64
]]

local byte, char, concat, floor = string.byte, string.char, table.concat, math.floor

local M = {}

local REV = {}
do
    local A = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    for i = 1, 64 do REV[byte(A, i)] = i - 1 end
end
local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

--- Decode.  Unknown characters and stray `=` are ignored; a trailing group of 2
--- or 3 characters yields 1 or 2 bytes.
--@return string
function M.decode(s)
    local out = {}
    local acc, bits = 0, 0
    for i = 1, #s do
        local c = byte(s, i)
        local v = REV[c]
        if v then
            acc = acc * 64 + v
            bits = bits + 6
            if bits >= 8 then
                bits = bits - 8
                out[#out + 1] = char(floor(acc / 2 ^ bits) % 256)
                acc = acc % 2 ^ bits
            end
        end
    end
    return concat(out)
end

local AC = {}
for i = 1, 64 do AC[i] = ALPHABET:sub(i, i) end

--- Encode.
--@return string
function M.encode(s)
    local out = {}
    local n, i = #s, 1
    while i + 2 <= n do
        local a, b, c = byte(s, i), byte(s, i + 1), byte(s, i + 2)
        out[#out + 1] = AC[floor(a / 4) + 1]
            .. AC[(a % 4) * 16 + floor(b / 16) + 1]
            .. AC[(b % 16) * 4 + floor(c / 64) + 1]
            .. AC[c % 64 + 1]
        i = i + 3
    end
    local left = n - i + 1
    if left == 1 then
        local a = byte(s, i)
        out[#out + 1] = AC[floor(a / 4) + 1] .. AC[(a % 4) * 16 + 1] .. "=="
    elseif left == 2 then
        local a, b = byte(s, i), byte(s, i + 1)
        out[#out + 1] = AC[floor(a / 4) + 1]
            .. AC[(a % 4) * 16 + floor(b / 16) + 1]
            .. AC[(b % 16) * 4 + 1] .. "="
    end
    return concat(out)
end

return M