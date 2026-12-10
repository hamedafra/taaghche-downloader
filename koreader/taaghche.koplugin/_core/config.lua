--[[--
Settings, credentials and the session — one flat table, one file.

Everything the user types lives here and nowhere else: the contact and password
for signing in, the session JWT that signing in produced, the download folder,
and the list/view preferences.  Kept in a single Lua file under
`<data>/taaghche.koplugin/config.lua` rather than KOReader's DataStorage, because
the session has to survive a plugin reload without going through a settings
round-trip, and because the credentials are needed in *plaintext* to re-login —
Taaghche's login body carries `password` (SHA-1 hex) **and** `plainPassword`.

@module taaghche.config
]]

local DataStorage = require("datastorage")
local logger = require("_core.log")
local lfs = require("libs/libkoreader-lfs")

local M = {}

M.PLUGIN_NAME = "Taaghche"
M.DATA_DIR = DataStorage:getDataDir() .. "/taaghche.koplugin"
M.CONFIG_FILE = M.DATA_DIR .. "/config.lua"
M.COVER_DIR = M.DATA_DIR .. "/covers"
M.CACHE_DIR = M.DATA_DIR .. "/cache"
M.DEFAULT_DOWNLOAD_DIR = (require("device").home or "/mnt/us") .. "/downloads/taaghche"

local defaults = {
    contact = nil,
    password = nil,          -- plaintext; the SHA-1 is derived per request
    session = nil,
    account_id = nil,
    download_dir = M.DEFAULT_DOWNLOAD_DIR,
    per_page = 20,
    show_cover = true,
    browse_order = nil,      -- nil = whatever the endpoint defaults to
    ask_before_open = true,
    verbose_log = false,
    -- Put the cover inside the epub.  A Taaghche epub carries no images at all, so
    -- without this a downloaded book has none in any reader — see _core/epub.lua.
    cover_in_epub = true,
}

local data = nil

--- One setting as source.  `%q` on its own quotes **everything**, so a number
--- came back as the string "20" and — worse — a boolean came back as "true" or
--- "false", and `"false"` is truthy in Lua: `show_cover` could never be turned
--- off and `verbose_log` was on whenever it was written at all.
local function literal(v)
    local ty = type(v)
    if ty == "number" or ty == "boolean" then return tostring(v) end
    return string.format("%q", v)
end

local function serialize(t, indent)
    indent = indent or ""
    local out = {}
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
        local v = t[k]
        if v ~= nil then
            out[#out + 1] = string.format("%s  %s = %s,", indent, k, literal(v))
        end
    end
    return table.concat(out, "\n")
end

function M.load()
    if data then return data end
    data = {}
    for k, v in pairs(defaults) do data[k] = v end
    local f = io.open(M.CONFIG_FILE, "r")
    if f then
        local src = f:read("a")
        f:close()
        local chunk = load(src, "taaghche-config")
        if chunk then
            local ok, loaded = pcall(chunk)
            if ok and type(loaded) == "table" then
                for k, v in pairs(loaded) do data[k] = v end
            else
                logger.warn("config: could not parse", tostring(loaded))
            end
        end
    end
    logger.setVerbose(data.verbose_log)
    return data
end

--- Write the file.  Two things are defended against, both of which took KOReader
--- down with it on a real device:
---
---   * `os.mkdir` does not exist.  KOReader extends `os` with `rename` and
---     `remove` but *not* `mkdir`; the only mkdir is `lfs.mkdir`.  Calling it
---     raised "attempt to call field 'mkdir' (a nil value)" inside a button
---     callback, i.e. outside any coroutine, and nothing caught it.
---   * a settings write is never worth a crash.  The whole body is a pcall and
---     reports false, because every caller here is a UI callback and the value is
---     already in memory — the worst case is that it does not survive a restart.
function M.save()
    M.load()
    if lfs.attributes(M.DATA_DIR, "mode") ~= "directory" then
        local ok, err = lfs.mkdir(M.DATA_DIR)
        if not ok then
            logger.warn("config: mkdir failed", M.DATA_DIR, tostring(err))
        end
    end

    local ok, err = pcall(function()
        local f = io.open(M.CONFIG_FILE, "w")
        if not f then error("cannot open " .. M.CONFIG_FILE) end
        f:write("-- Taaghche plugin settings.  Written by _core/config.lua.\n")
        f:write("return {\n", serialize(data), "\n}\n")
        f:close()
    end)
    if not ok then
        logger.err("config: save failed —", tostring(err))
        return false
    end
    return true
end

--- Read/write one key.
function M.get(key) return (M.load())[key] end
function M.set(key, value)
    M.load()
    data[key] = value
    M.save()
end

function M.defaults() return defaults end

--------------------------------------------------------------- credentials

function M.hasCredentials()
    local d = M.load()
    return d.contact ~= nil and d.contact ~= "" and d.password ~= nil and d.password ~= ""
end

function M.setCredentials(contact, password)
    M.set("contact", contact)
    M.set("password", password)
    M.set("session", nil)
    M.set("account_id", nil)
end

function M.clearCredentials()
    M.set("contact", nil)
    M.set("password", nil)
    M.set("session", nil)
    M.set("account_id", nil)
end

--------------------------------------------------------------- session

--- The session JWT, or nil.  A stale one is still returned — the server is the
--- authority on whether it is good, and the caller re-logins on the first 401.
function M.getSession() return (M.load()).session end
function M.setSession(session, account_id)
    if session == nil then
        -- A nil here means the caller had nothing to store, not that the session
        -- was revoked.  Wiping it turns "the login failed" into "we are logged
        -- out", which is what let the library screen re-login forever.
        logger.warn("config: setSession(nil) — ignored")
        return false
    end
    M.set("session", session)
    M.set("account_id", account_id)
    return true
end
function M.clearSession()
    M.set("session", nil)
    M.set("account_id", nil)
end

--- Is the session known *without* asking the server?
function M.isSignedIn()
    local d = M.load()
    return d.contact ~= nil and d.session ~= nil
end

return M