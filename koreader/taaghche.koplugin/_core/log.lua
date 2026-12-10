--[[--
The plugin's own log.

KOReader's `logger` writes to stdout, which on a device goes nowhere unless you
happened to start it from a terminal.  This appends to `taaghche.log` inside the
plugin's data directory instead, and stays silent unless verbose logging is on —
the same split zlibrary.koplugin uses, for the same reason: a bug report needs
what was requested and what came back, and the user should not have to pay for
it on every search.

@module taaghche.log
]]

local M = {}

local path = nil
local verbose = false

function M.setPath(p) path = p end
function M.setVerbose(v) verbose = v end
function M.isVerbose() return verbose end

local function write(level, ...)
    if not path then return end
    -- `...` belongs to *this* function; a nested closure cannot see it, so the
    -- arguments are collected before pcall swallows them.
    local parts = {}
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        parts[#parts + 1] = (type(v) == "string") and v or tostring(v)
    end
    local ok = pcall(function()
        local f = io.open(path, "a")
        if not f then return end
        f:write(string.format("%s [%s] %s\n",
            os.date("!%Y-%m-%dT%H:%M:%S"), level, table.concat(parts, "\t")))
        f:close()
    end)
    if not ok then path = nil end        -- a bad path must not kill the caller
end

--- Everything: request URLs, response shapes, timings.
function M.dbg(...)
    if verbose then write("dbg", ...) end
end

--- Warnings and errors — always kept.
function M.warn(...) write("warn", ...) end
function M.err(...) write("err", ...) end

--- Truncate at load, so the log is this session's.
function M.reset()
    if not path then return end
    local f = io.open(path, "w")
    if f then f:close() end
end

--- Last `n` lines, for the "copy the log" dialog.
function M.tail(n)
    if not path then return "" end
    local f = io.open(path, "r")
    if not f then return "" end
    local lines = {}
    for line in f:lines() do lines[#lines + 1] = line end
    f:close()
    local from = math.max(1, #lines - n + 1)
    local out = {}
    for i = from, #lines do out[#out + 1] = lines[i] end
    return table.concat(out, "\n")
end

return M