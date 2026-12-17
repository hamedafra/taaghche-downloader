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

--- **Pixel sanity.**  Thumbnails and book-details covers decode directly at
--- their display size (`scale_factor = nil` via `Store.fitSize`), so normal
--- high-res covers only put ~30–150 KB in KOReader's 8 MiB ImageCache instead
--- of the full decoded bitmap.  Keep a generous bomb ceiling (40 Mpx) only
--- against corrupted/malicious decompression bombs.
local MAX_COVER_PIXELS = 40000000

local dims_cache = {}

--- Width and height straight out of a JPEG, PNG or WebP header — markers only,
--- no decoding.  nil when the shape is unknown or truncated.
--@return number|nil w, number|nil h
function M.coverPixels(path)
    local attr = lfs.attributes(path)
    if not attr or attr.mode ~= "file" then return nil end
    local seen = dims_cache[path]
    if seen and seen.mtime == attr.modification and seen.size == attr.size then
        return seen[1], seen[2]
    end
    local f = io.open(path, "rb")
    if not f then return nil end
    local head = f:read(131072) or ""
    f:close()
    local function be16(s, o) return s:byte(o) * 256 + s:byte(o + 1) end
    local function be32(s, o)
        return s:byte(o) * 16777216 + s:byte(o + 1) * 65536
             + s:byte(o + 2) * 256 + s:byte(o + 3)
    end
    local function le16(s, o) return s:byte(o) + s:byte(o + 1) * 256 end
    local function le24(s, o) return s:byte(o) + s:byte(o + 1) * 256 + s:byte(o + 2) * 65536 end
    local w, h
    if #head >= 24 and head:sub(1, 8) == "\137PNG\r\n\026\n" and head:sub(13, 16) == "IHDR" then
        w, h = be32(head, 17), be32(head, 21)
    elseif #head >= 4 and head:sub(1, 2) == "\255\216" then
        local i, n = 3, #head
        while i + 1 <= n do
            while i <= n and head:byte(i) ~= 0xFF do i = i + 1 end
            while i <= n and head:byte(i) == 0xFF do i = i + 1 end
            if i > n then break end
            local m = head:byte(i)
            i = i + 1
            if m == 0xD9 or m == 0xDA then break end
            if m == 0x01 or (m >= 0xD0 and m <= 0xD8) then
                -- standalone marker, no payload
            else
                if i + 1 > n then break end
                local seg_len = be16(head, i)
                if seg_len < 2 then break end
                local is_sof = (m >= 0xC0 and m <= 0xCF)
                    and m ~= 0xC4 and m ~= 0xC8 and m ~= 0xCC
                if is_sof and seg_len >= 7 and i + 6 <= n then
                    h = be16(head, i + 3)
                    w = be16(head, i + 5)
                    break
                end
                if i + seg_len - 1 > n then break end
                i = i + seg_len
            end
        end
    elseif #head >= 30 and head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" then
        local chunk = head:sub(13, 16)
        if chunk == "VP8X" and #head >= 30 then
            w = le24(head, 25) + 1
            h = le24(head, 28) + 1
        elseif chunk == "VP8 " and #head >= 30 and head:sub(24, 26) == "\157\001\042" then
            w = le16(head, 27) % 16384
            h = le16(head, 29) % 16384
        elseif chunk == "VP8L" and #head >= 25 and head:byte(21) == 0x2F then
            local b0, b1, b2, b3 = head:byte(22, 25)
            local bits = b0 + b1 * 256 + b2 * 65536 + b3 * 16777216
            w = (bits % 16384) + 1
            h = (math.floor(bits / 16384) % 16384) + 1
        end
    end
    if w and h and w > 0 and h > 0 then
        dims_cache[path] = { w, h, mtime = attr.modification, size = attr.size }
    end
    return w, h
end

--- Over the bomb ceiling?  Unknown shapes pass.
function M.coverTooBig(path)
    local w, h = M.coverPixels(path)
    if not (w and h) then return false end
    return w * h > MAX_COVER_PIXELS
end

--- Aspect-ratio-preserving target dimensions inside (max_w, max_h).
--- Passing these to ImageWidget with `scale_factor = nil` makes KOReader decode
--- and cache the cover directly at thumbnail size instead of full resolution.
function M.fitSize(path, max_w, max_h)
    local w, h = M.coverPixels(path)
    if not (w and h and w > 0 and h > 0) then
        return max_w, max_h
    end
    local scale = math.min(max_w / w, max_h / h)
    return math.max(1, math.floor(w * scale + 0.5)),
           math.max(1, math.floor(h * scale + 0.5))
end

function M.coverPath(id)
    return ("%s/%s.jpg"):format(M.COVER_DIR, tostring(id))
end

--- The cached cover, or nil.  A zero-byte file is treated as a miss: a download
--- that was dismissed mid-write leaves one behind.
function M.getCachedCover(id)
    local path = M.coverPath(id)
    local attr = lfs.attributes(path)
    if attr and attr.mode == "file" and attr.size and attr.size > 0
            and not M.coverTooBig(path) then
        return path
    end
    return nil
end

--- Blocking fetch.  Returns the path, or nil.
function M.fetchCover(id, url)
    if not url then return nil end
    mkdir(M.COVER_DIR)
    local path = M.coverPath(id)
    local skip = path .. ".skip"
    if lfs.attributes(skip, "mode") == "file" then return nil end
    local tmp = path .. ".part"
    local r = Api.downloadTo(url, tmp, 30)
    if r.error or not r.bytes or r.bytes == 0 then
        logger.warn("store: cover fetch failed", tostring(id), tostring(r.error))
        os.remove(tmp)
        return nil
    end
    local too_big = M.coverTooBig(tmp)
    dims_cache[tmp] = nil
    if too_big then
        logger.dbg("store: cover skipped — bigger than the image cache can hold")
        os.remove(tmp)
        local g = io.open(skip, "wb")
        if g then g:close() end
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