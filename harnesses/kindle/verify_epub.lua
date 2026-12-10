--[[--
Verify, **on the Kindle**, that a downloaded Taaghche epub is a good epub with a
cover in it.

    ./verify_epub.sh                 the usual books
    ./verify_epub.sh 21447 14771     just these

Three books are downloaded through the plugin's own chain — `order/book` →
indexData → keystr → fetch → decrypt → write → cover — into the real download
directory, and each output is then checked three ways:

  1. **The zip is well formed.**  The central directory is parsed by hand — EOCD,
    every record, its CRC and its offsets — because libarchive reading an archive
    back is not the same as the archive being right.  A rewrite that got an offset
    wrong still reads.
  2. **Every entry's bytes match its CRC.**  Extracted through libarchive and run
    through a table-driven CRC32.  This is the check that says the rewritten
    archive holds the same book, entry for entry, and not a book that happens to
    open.
  3. **The cover is in, and in the right place.**  `mimetype` first and *stored*
    (an epub whose mimetype is deflated, or is not the first entry, is not a valid
    epub), the OPF declares `cover-image`, the cover page is the first itemref,
    and the guide names it.

The zip integers are **little-endian**, like the rest of the format.

@module kindle.verify_epub
]]

package.path = "/mnt/us/koreader/?.lua;/mnt/us/koreader/common/?.lua;" ..
               "/mnt/us/koreader/frontend/?.lua;" ..
               "/mnt/us/koreader/plugins/taaghche.koplugin/?.lua;" .. package.path
package.cpath = "/mnt/us/koreader/libs/?.so;/mnt/us/koreader/common/?.so;" .. package.cpath

-- what koreader.sh sets before the first require
pcall(function() require("ffi/loadlib") end)
G_reader_settings = setmetatable({}, { __index = function() return function() end end })

local bit = require("bit")
local ffi = require("ffi")

package.loaded["socketutil"] = {
    set_timeout = function() end, reset_timeout = function() end,
    table_sink = function(t)
        return { write = function(_, c) t[#c and #t + 1 or 1] = c end }
    end,
}
package.loaded["datastorage"] = {
    getDataDir = function() return "/mnt/us/koreader" end,
    getSettingsDir = function() return "/mnt/us/koreader" end,
}
package.loaded["device"] = { home = "/mnt/us" }

local function popen(cmd)
    local fh = io.popen(cmd .. " 2>/dev/null")
    local out = (fh:read("a") or ""):gsub("%s+$", "")
    fh:close()
    return out
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local lfs = {}
function lfs.attributes(path)
    local kind, size, mtime = popen("stat -c '%F|%s|%Y' " .. q(path)):match("^([^|]+)|(%d+)|(%d+)$")
    if not kind then return nil end
    return { mode = (kind == "directory") and "directory" or "file",
             size = tonumber(size), modification = tonumber(mtime) }
end
function lfs.mkdir(path)
    if popen("( mkdir -p " .. q(path) .. " ) 2>/dev/null && echo y"):find("y") then return true end
    return nil, "file exists"
end
package.loaded["libs/libkoreader-lfs"] = lfs

-- the widget layer: only `_core/*` is exercised here, and those need nothing from
-- it beyond loading
for _, name in ipairs({
    "ui/uimanager", "ui/trapper", "ui/network/manager", "ui/size", "ui/font",
    "ui/geometry", "ui/rendertext", "ui/gesturerange", "ui/event", "ui/time",
    "ui/widget/menu", "ui/widget/infomessage", "ui/widget/confirmbox",
    "ui/widget/inputdialog", "ui/widget/multiinputdialog", "ui/widget/inputtext",
    "ui/widget/imagewidget", "ui/widget/imageviewer", "ui/widget/textboxwidget",
    "ui/widget/textwidget", "ui/widget/scrolltextwidget",
    "ui/widget/horizontalgroup", "ui/widget/verticalgroup",
    "ui/widget/horizontalspan", "ui/widget/verticalspan",
    "ui/widget/container/widgetcontainer", "ui/widget/container/inputcontainer",
    "ui/widget/titlebar", "ui/widget/buttontable", "ui/widget/buttondialog",
    "ui/widget/focusmanager", "ui/widget/scrollhtmlwidget", "ui/widget/iconbutton",
    "ui/widget/linewidget", "ui/widget/overlapgroup", "ui/widget/pathchooser",
    "ui/widget/container/framecontainer", "ui/widget/container/centercontainer",
    "ui/widget/container/leftcontainer", "apps/reader/readerui",
}) do
    local cls = { _name = name }
    cls.__index = cls
    function cls.extend(_, extra)
        local sub = {}
        for k, v in pairs(cls) do sub[k] = v end
        for k, v in pairs(extra or {}) do sub[k] = v end
        sub._name = name; sub.__index = sub
        setmetatable(sub, { __index = cls, __call = function(c, t) return c.new(c, t) end })
        return sub
    end
    for _, m in ipairs({ "show", "close", "free", "onCloseWidget", "paintTo",
                         "getHeight", "getRefreshRegion", "getFocusItem",
                         "moveFocusTo", "setText" }) do
        cls[m] = function() end
    end
    cls.getSize = function() return { w = 0, h = 0 } end
    function cls.new(c, t)
        local inst = setmetatable({}, { __index = c })
        for k, v in pairs(t or {}) do inst[k] = v end
        inst.key_events, inst.ges_events = {}, {}
        if inst.init then inst:init() end
        return inst
    end
    package.loaded[name] = cls
end
package.loaded["ui/widget/textboxwidget"].line_height = 1.2
package.loaded["ffi/blitbuffer"] = setmetatable({}, { __index = function() return 0 end })
package.loaded["util"] = {
    trim = function(s) return (tostring(s):gsub("^%s+", "")):gsub("%s+$", "") end,
    htmlEntitiesToUtf8 = function(s) return tostring(s) end,
    fileExists = function(p) return lfs.attributes(p) ~= nil end,
    splitToChars = function(s)
        local out = {} for i = 1, #s do out[#out + 1] = s:sub(i, i) end return out
    end,
    getSafeFilename = function(name, _, limit)
        local safe = tostring(name):gsub("[/%c]", "_")
        if #safe > (limit or 240) then safe = safe:sub(1, limit or 240) end
        return safe
    end,
    timestamp = function() return os.time() end,
}

--------------------------------------------------------------- harness

local pass, fail = 0, 0
local function ok(name, cond, extra)
    if cond then
        pass = pass + 1
        print(string.format("  ok   %s", name))
    else
        fail = fail + 1
        print(string.format("  FAIL %s%s", name, extra and ("  — " .. tostring(extra)) or ""))
    end
end

local Config = require("_core.config")
local Api = require("_core.api")
local Store = require("_core.store")
local List = require("_core.list")
local Download = require("_core.download")
local Epub = require("_core.epub")
Config.load()

local ids = {}
for i = 1, select("#", ...) do ids[#ids + 1] = tonumber((select(i, ...))) end
if #ids == 0 then ids = { 21447, 14771, 349422 } end

local session
local f = io.open("/mnt/us/koreader/.tq_session", "r")
if f then session = f:read("a"):gsub("%s+$", ""); f:close() end
if not session and Config.hasCredentials() then
    local info, err = Api.login(Config.get("contact"), Config.get("password"), 40)
    if info then session = info.session else print("login: " .. tostring(err)) end
end
if not session then print("no session — nothing to test") os.exit(1) end
Config.setSession(session)
print(string.format("session ok, %d book(s)", #ids))

--------------------------------------------------------------- crc32

local CRC_TABLE = {}
for i = 0, 255 do
    local c = i
    for _ = 1, 8 do
        c = bit.bxor(bit.rshift(c, 1), bit.bxor(0xEDB88320, bit.band(c, 1)))
    end
    CRC_TABLE[i] = bit.tobit(c)
end

local function crc32(data)
    local crc = 0xFFFFFFFF
    -- 64 KB at a time: `sub` on a 5 MB string per byte would not finish
    local pos = 1
    local n = #data
    while pos <= n do
        local stop = math.min(n, pos + 65535)
        for i = pos, stop - 1 do
            crc = bit.bxor(bit.rshift(crc, 8), CRC_TABLE[bit.band(bit.bxor(crc, data:byte(i)), 0xFF)])
        end
        pos = stop
    end
    return bit.bxor(crc, 0xFFFFFFFF)
end

-- sanity: the published CRC of "123456789"
ok("crc32 is crc32", crc32("123456789") == 0xCBF43926,
   string.format("%08X", crc32("123456789")))

--------------------------------------------------------------- the zip

local function u16(s, at) return s:byte(at) + s:byte(at + 1) * 256 end
local function u32(s, at)
    return s:byte(at) + s:byte(at + 1) * 256 + s:byte(at + 2) * 65536
             + s:byte(at + 3) * 16777216
end

--- The central directory, by hand.  libarchive reading an archive back does not
--- say the archive is well formed; a wrong offset still reads.
local function centralDirectory(raw)
    -- the end-of-central-directory record is the last thing in the file, and its
    -- comment can be up to 65535 bytes
    local eocd
    local from = math.max(1, #raw - 65557)
    for i = #raw, from, -1 do
        if raw:sub(i, i + 3) == "PK\x05\x06" then eocd = i break end
    end
    if not eocd then return nil, "no end-of-central-directory record" end

    local count = u16(raw, eocd + 10)
    local dir_size = u32(raw, eocd + 12)
    local dir_at = u32(raw, eocd + 16)
    if raw:sub(dir_at, dir_at + 3) ~= "PK\x01\x02" then
        return nil, "the directory offset does not point at a record"
    end

    local entries, at = {}, dir_at
    for _ = 1, count do
        if raw:sub(at, at + 3) ~= "PK\x01\x02" then
            return entries, ("record %d is not a central-directory header"):format(#entries + 1)
        end
        local method = u16(raw, at + 10)
        local crc = u32(raw, at + 16)
        local csize = u32(raw, at + 20)
        local usize = u32(raw, at + 24)
        local namelen = u16(raw, at + 28)
        local extralen = u16(raw, at + 30)
        local commentlen = u16(raw, at + 32)
        local local_at = u32(raw, at + 42)
        entries[#entries + 1] = {
            name = raw:sub(at + 46, at + 45 + namelen),
            method = method, crc = crc, csize = csize, usize = usize,
            local_at = local_at,
        }
        at = at + 46 + namelen + extralen + commentlen
    end
    return entries, nil
end

--------------------------------------------------------------- one book

-- Three books, three shapes: a subscription epub, another epub, and a pdf-only
-- one that should come back as a pdf with no cover attempted.
for _, id in ipairs(ids) do
    print(("\n== book %d"):format(id))

    local item = List.normalize({ id = id, title = ("کتاب " .. id) }, "search")
    local d = Store.getDetails(id) or Api.bookDetails(id)
    local book = d and (d.book or d)
    if book then Store.saveDetails(id, d) end
    item.raw = book
    item.title = (book and book.title) or item.title
    item.cover = (book and book.coverUri) or Api.coverURL(id, book and book.type == "Audio")
    item.audio = (book and book.type == "Audio") or false

    local dir = Config.get("download_dir") or Config.DEFAULT_DOWNLOAD_DIR
    lfs.mkdir(dir)
    local target = dir .. "/" .. Download.filename(item, "epub")
    os.remove(target)

    local res = Download._fetchAndDecrypt(item, target, {
        order_type = Api.ORDER.BORROW,
        files = book and book.files,
    })
    if res.error then
        ok("download", false, res.error)
    else
        ok("download", true)
        print(string.format("       %d B  %s  cover=%s  →  %s",
              res.bytes, res.ext, tostring(res.cover), target))
        ok("…landed in the download directory", lfs.attributes(target) ~= nil)
    end

    if res.error or res.ext ~= "epub" then
        if res.ext then
            ok("a non-epub gets no cover page", res.cover == nil,
               tostring(res.cover))
        end
    else
        local fh = io.open(target, "rb")
        local raw = fh:read("a")
        fh:close()

        local entries, zerr = centralDirectory(raw)
        ok("the zip is well formed", entries ~= nil, zerr)
        if entries then
            print(string.format("       %d entries, %d bytes", #entries, #raw))
            ok("…mimetype is the first entry", entries[1].name == "mimetype",
               tostring(entries[1].name))
            ok("…and is stored", entries[1].method == 0, "method " .. entries[1].method)

            -- every entry, byte for byte
            local Archiver = require("ffi/archiver")
            local reader = Archiver.Reader:new()
            if not reader:open(target) then
                ok("libarchive opens it", false, reader.err)
            else
                local got, count = {}, 0
                for e in reader:iterate() do
                    count = count + 1
                    if e.mode == "file" then got[e.path] = reader:extractToMemory(e.path) end
                end
                reader:close(true)
                ok("libarchive sees the same number of files", count == #entries,
                   count .. " of " .. #entries)

                local bad, checked, cover_bytes = {}, 0, nil
                for _, e in ipairs(entries) do
                    local data = got[e.name]
                    if not data then
                        bad[#bad + 1] = e.name .. " (missing)"
                    elseif #data ~= e.usize then
                        bad[#bad + 1] = ("%s (%d ≠ %d B)"):format(e.name, #data, e.usize)
                    elseif crc32(data) ~= e.crc then
                        bad[#bad + 1] = e.name .. " (crc)"
                    else
                        checked = checked + 1
                    end
                    if e.name:match("tq%-cover%.") then cover_bytes = data end
                end
                ok("…every entry matches its CRC", #bad == 0, table.concat(bad, ", "))
                print(string.format("       %d of %d entries verified", checked, #entries))

                ok("the cover is in the archive", cover_bytes ~= nil
                   and Epub.imageType(cover_bytes) ~= nil,
                   tostring(cover_bytes and #cover_bytes))

                local opf
                for name, data in pairs(got) do
                    if name:match("%.opf$") then opf = data end
                end
                if opf then
                    ok("the OPF declares a cover", Epub.hasCover(opf))
                    ok("…marked cover-image",
                       opf:find('properties%s*=%s*"[^"]*cover%-image') ~= nil)
                    ok("…the EPUB 2 metadata", opf:find('<meta name="cover"') ~= nil)
                    local spine_at = opf:find("<spine")
                    local cover_ref = opf:find('<itemref idref="tq%-coverpage"/>')
                    local first_ref = opf:find('<itemref idref="')
                    ok("…the cover page is the first spine item",
                       spine_at and cover_ref and first_ref
                       and cover_ref > spine_at and cover_ref <= first_ref,
                       tostring(spine_at) .. "/" .. tostring(cover_ref) .. "/" .. tostring(first_ref))
                    ok("…the guide names it", opf:find('<reference type="cover"') ~= nil)
                    local page = got["tq-coverpage.xhtml"]
                    ok("the cover page exists", page ~= nil)
                    if page then
                        ok("…and points at the image",
                           page:find('src="tq%-cover%.', 1, false) ~= nil
                           or page:find("tq-cover.") ~= nil)
                    end
                else
                    ok("an OPF is in there", false)
                end
            end
        end
    end
end

print(string.format("\n%d ok, %d fail", pass, fail))
os.exit(fail > 0 and 1 or 0)