--[[--
Caches: covers and book details.

Both live under `<data>/taaghche.koplugin/`.  Covers are files named by book id —
`covers/21447.jpg` — because the menu can hand the path straight to an
ImageWidget with no parsing.  Details are one JSON file per id, because a
`/v2/book/<id>` reply is ~536 KB uncompressed and the same book gets asked for
over and over (list row → details → download → library).

A week is the details TTL: nothing about a book's title, author or page count
changes inside it, and `book.files[].size` — which we use to check a decryption —
changes only when Taaghche re-encodes, which is rarer than that.

@module taaghche.store
]]

local JSON = require("json")
local Config = require("_core.config")
local Api = require("_core.api")
local logger = require("_core.log")
local lfs = require("libs/libkoreader-lfs")

local M = {}

M.COVER_DIR = Config.COVER_DIR
M.CACHE_DIR = Config.CACHE_DIR
M.DETAIL_TTL = 7 * 24 * 3600
M.CATEGORIES_TTL = 24 * 3600

local function mkdir(path)
    if lfs.attributes(path, "mode") == "directory" then return true end
    local ok, err, code = lfs.mkdir(path)
    if not ok and code ~= "file exists" then
        logger.warn("store: mkdir", path, tostring(err))
        return false
    end
    return true
end

function M.ensureDirs()
    mkdir(M.DATA_DIR or Config.DATA_DIR)
    mkdir(M.COVER_DIR)
    mkdir(M.CACHE_DIR)
end

--------------------------------------------------------------- covers

function M.coverPath(id)
    return ("%s/%s.jpg"):format(M.COVER_DIR, tostring(id))
end

--- The cached cover, or nil.  A zero-byte file is treated as a miss: a download
--- that was dismissed mid-write leaves one behind.
function M.getCachedCover(id)
    local path = M.coverPath(id)
    local attr = lfs.attributes(path)
    if attr and attr.mode == "file" and attr.size and attr.size > 0 then
        return path
    end
    return nil
end

--- Blocking fetch.  Returns the path, or nil.
function M.fetchCover(id, url)
    if not url then return nil end
    mkdir(M.COVER_DIR)
    local path = M.coverPath(id)
    local tmp = path .. ".part"
    local r = Api.downloadTo(url, tmp, 30)
    if r.error or not r.bytes or r.bytes == 0 then
        logger.warn("store: cover fetch failed", tostring(id), tostring(r.error))
        os.remove(tmp)
        return nil
    end
    os.rename(tmp, path)
    return path
end

--- Cache-then-network.  `url` is only used when the cache misses.
function M.cover(id, url)
    local cached = M.getCachedCover(id)
    if cached then return cached end
    return M.fetchCover(id, url)
end

--------------------------------------------------------------- details

local function detailsPath(id)
    return ("%s/book_%s.json"):format(M.CACHE_DIR, tostring(id))
end

--- Cached details, or nil when missing or older than the TTL.
--@param force boolean ignore the cache
function M.getDetails(id, force)
    if force then return nil end
    local path = detailsPath(id)
    local attr = lfs.attributes(path)
    if not attr or attr.mode ~= "file" then return nil end
    if M.DETAIL_TTL > 0 and (os.time() - attr.modification) > M.DETAIL_TTL then
        return nil
    end
    local f = io.open(path, "r")
    if not f then return nil end
    local text = f:read("a")
    f:close()
    local ok, decoded = pcall(JSON.decode, text)
    if ok and type(decoded) == "table" then return decoded end
    logger.warn("store: corrupt details cache for", tostring(id))
    return nil
end

function M.saveDetails(id, tbl)
    mkdir(M.CACHE_DIR)
    local f = io.open(detailsPath(id), "w")
    if not f then return false end
    f:write(JSON.encode(tbl))
    f:close()
    return true
end

--- Details with the network as a fallback.  Returns the table, or nil + error.
function M.details(id, force)
    if not force then
        local cached = M.getDetails(id)
        if cached then return cached end
    end
    local o, err = Api.bookDetails(id)
    if not o then return nil, err end
    M.saveDetails(id, o)
    return o
end

--------------------------------------------------------------- categories

local function categoriesPath()
    return M.CACHE_DIR .. "/categories.json"
end

--- Cached category response (`{ categories = { ... } }`), or nil.
--@param allow_stale boolean return cached data even past CATEGORIES_TTL
function M.getCategories(allow_stale)
    local path = categoriesPath()
    local attr = lfs.attributes(path)
    if not attr or attr.mode ~= "file" then return nil end
    if not allow_stale and M.CATEGORIES_TTL > 0
            and (os.time() - attr.modification) > M.CATEGORIES_TTL then
        return nil
    end
    local f = io.open(path, "r")
    if not f then return nil end
    local text = f:read("a")
    f:close()
    local ok, decoded = pcall(JSON.decode, text)
    if ok and type(decoded) == "table" and type(decoded.categories) == "table" then
        return decoded
    end
    logger.warn("store: corrupt categories cache")
    return nil
end

function M.saveCategories(tbl)
    mkdir(M.CACHE_DIR)
    local f = io.open(categoriesPath(), "w")
    if not f then return false end
    f:write(JSON.encode(tbl))
    f:close()
    return true
end

--- Categories from cache (24h TTL) or live from Taaghche.
--- Falls back to stale cache if the network fetch fails.
function M.categories(force)
    if not force then
        local cached = M.getCategories(false)
        if cached then return cached end
    end
    local o, err = Api.categories(15)
    if o and type(o.categories) == "table" then
        M.saveCategories(o)
        return o
    end
    local stale = M.getCategories(true)
    if stale then
        logger.warn("store: using stale categories cache —", tostring(err))
        return stale
    end
    return nil, err or "دریافت دسته‌بندی‌ها ناموفق بود"
end

--------------------------------------------------------------- clearing

function M.clearAll(what)
    local removed, bytes = 0, 0
    local dirs = {}
    if not what or what == "cover" then dirs[#dirs + 1] = M.COVER_DIR end
    if not what or what == "details" then dirs[#dirs + 1] = M.CACHE_DIR end
    for _, dir in ipairs(dirs) do
        if lfs.attributes(dir, "mode") == "directory" then
            for entry in lfs.dir(dir) do
                if entry ~= "." and entry ~= ".." then
                    local p = dir .. "/" .. entry
                    local attr = lfs.attributes(p)
                    if attr and attr.mode == "file" then
                        bytes = bytes + (attr.size or 0)
                        os.remove(p)
                        removed = removed + 1
                    end
                end
            end
        end
    end
    return removed, bytes
end

return M