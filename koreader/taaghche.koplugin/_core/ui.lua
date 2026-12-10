--[[--
The few dialogs the plugin raises, and a bit of text cleanup.

@module taaghche.ui
]]

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local logger = require("_core.log")

local M = {}

function M.info(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 4 })
end

function M.err(text)
    logger.warn("ui:", text)
    UIManager:show(InfoMessage:new{ text = text, timeout = 8 })
end

function M.confirm(text, ok_text, cancel_text, on_ok)
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = ok_text or "باشه",
        cancel_text = cancel_text or "بی‌خیال",
        ok_callback = on_ok,
    })
end

--------------------------------------------------------------- text

--- Taaghche's `book.description` is HTML: `<p>`, `<b>`, `&nbsp;`, and the odd
--- `<br/>`.  There is no HTML parser here and none needed — the reader shows it
--- as prose, so tags go and the handful of entities that appear come back.

--- A code point back to UTF-8, for the numeric entities (`&#8204;` is ZWNJ, and
--- Persian text is full of them).
local function utf8_char(cp)
    cp = tonumber(cp)
    if not cp or cp < 0 or cp > 0x10FFFF then return "" end
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
                           0x80 + math.floor(cp / 0x40) % 0x40,
                           0x80 + cp % 0x40)
    end
    return string.char(0xF0 + math.floor(cp / 0x40000),
                       0x80 + math.floor(cp / 0x1000) % 0x40,
                       0x80 + math.floor(cp / 0x40) % 0x40,
                       0x80 + cp % 0x40)
end

local ENTITIES = {
    nbsp = " ", amp = "&", lt = "<", gt = ">", quot = '"', apos = "'",
    shy = "", zwnj = "\u{200C}", zwsp = " ", lrm = "", rlm = "",
}

function M.stripHTML(s)
    if type(s) ~= "string" or s == "" then return "" end
    -- No `(?i)` flags anywhere below: LuaJIT's Lua 5.1 patterns do not have
    -- them, and an unknown `(` is not an error — it simply never matches, so
    -- stripHTML would quietly become the identity on every device but 5.2+.
    -- The case classes do the same job.
    s = s:gsub("<%s*[bB][rR]%s*/?>", "\n")
    s = s:gsub("</[pP]>%s*", "\n\n")
    s = s:gsub("<[^>]+>", "")
    s = s:gsub("&#[xX]([%da-fA-F]+);", function(h) return utf8_char(tonumber(h, 16)) end)
    s = s:gsub("&#(%d+);", function(d) return utf8_char(d) end)
    s = s:gsub("&(%a%w-);", function(name)
        return ENTITIES[name] or ENTITIES[name:lower()] or ("&" .. name .. ";")
    end)
    s = s:gsub("[\r\t]", " ")
    s = s:gsub(" *\n *", "\n")
    s = s:gsub("\n\n\n+", "\n\n")
    return s:gsub("^%s+", ""):gsub("%s+$", "")
end

--- Persian digits.  The site prints prices with ۰-۹ and U+066C, and so do we.
local FA_DIGITS = { "۰", "۱", "۲", "۳", "۴", "۵", "۶", "۷", "۸", "۹" }

function M.faDigits(s)
    return (tostring(s):gsub("%d", function(d) return FA_DIGITS[tonumber(d) + 1] end))
end

--- Thousands separator, most significant group first.
local function group(n)
    if n < 0 then return "-" .. group(-n) end
    local s = tostring(math.floor(n))
    local parts = {}
    local i = #s
    while i > 0 do
        local from = math.max(1, i - 2)
        parts[#parts + 1] = s:sub(from, i)
        i = from - 1
    end
    local out = {}
    for j = #parts, 1, -1 do out[#out + 1] = parts[j] end
    return table.concat(out, "٬")
end
M.groupDigits = group

function M.price(n)
    if type(n) ~= "number" then return nil end
    if n == 0 then return "رایگان" end
    return M.faDigits(group(n)) .. " تومان"
end

return M