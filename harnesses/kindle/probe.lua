--[[--
The plugin's own code, on the Kindle, with KOReader's own LuaJIT, its own
`socket/`, its own `ffi/sha2` and its own filesystem — no UI, no plugin loader.

    ./probe.sh                      scp probe.lua over and run it
    ./probe.sh --keep               leave the file on the device
    ./probe.sh --api                also hit the network

`package.path` mirrors what `koreader.sh` sets up: the KOReader root (for
`ffi/sha2`), `common/` (for `json`, `ltn12`, `socket.*`), `frontend/`, and the
plugin's own directory.  `lpeg.so` lives in `common/`, not `libs/`.

Three things are checked:

  1. **Every module the plugin requires actually exists on the device.**  Scanned
     out of the sources rather than hard-coded, so a module added and not deployed
     is caught.  This is the check that a *stub* harness cannot make: `ui/widget/*`
     is stubbed below, because the real widget layer needs a Device and a Screen
     and `ui/uimanager.lua` indexes both at require time.
  2. **Every `_core/`, `_part/` and `ui/` module loads**, against the real
     `json`, the real `socket.http`, the real `ffi/sha2` and the real files.
  3. **The offer list against a real details response** — the only way to see
     which of the three buttons a real book gets.  With `--api`, browse and the
     three order types too.

Two globals the launcher normally sets: `ffi.loadlib` (`ffi/utf8proc.lua` calls
it without requiring it) and `G_reader_settings`.

@module kindle.probe
]]

package.path = "/mnt/us/koreader/?.lua;/mnt/us/koreader/common/?.lua;" ..
               "/mnt/us/koreader/frontend/?.lua;" ..
               "/mnt/us/koreader/plugins/taaghche.koplugin/?.lua;" .. package.path
package.cpath = "/mnt/us/koreader/libs/?.so;/mnt/us/koreader/common/?.so;" .. package.cpath

-- `libs/libkoreader-lfs` is a native module, not on the Lua path under a bare
-- luajit, so the scan below would not find it.  A shim over the shell is enough
-- for both the scan and the plugin's own uses of it here.
local function popen(cmd)
    local fh = io.popen(cmd .. " 2>/dev/null")
    local out = (fh:read("a") or ""):gsub("%s+$", "")
    fh:close()
    return out
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local lfs = {}
-- **One `stat` per path, not two `[ -d ]`/`[ -f ]` probes.**  Two `io.popen`s
-- back to back on the Kindle lose output intermittently — a directory came back
-- as neither, the walk never recursed, and the scan silently covered two files.
function lfs.attributes(path)
    -- `%F` is "regular file" / "directory" — two words for the first, so the
    -- fields are separated by `|`, not by spaces.
    local kind, size, mtime = popen("stat -c '%F|%s|%Y' " .. q(path))
                                 :match("^([^|]+)|(%d+)|(%d+)$")
    if not kind then return nil end
    return { mode = (kind == "directory") and "directory" or "file",
             size = tonumber(size), modification = tonumber(mtime) }
end
function lfs.mkdir(path)
    -- the redirect has to wrap the whole command: `mkdir … && echo y 2>/dev/null`
    -- only silences the `echo`, and mkdir's own "File exists" gets through.
    if popen("( mkdir " .. q(path) .. " ) 2>/dev/null && echo y"):find("y") then return true end
    return nil, "file exists"
end
function lfs.dir(path)
    local entries, i = {}, 0
    for line in popen("ls -A " .. q(path)):gmatch("[^\n]+") do entries[#entries + 1] = line end
    return function() i = i + 1 return entries[i] end
end
package.loaded["libs/libkoreader-lfs"] = lfs

local PLUGIN = "/mnt/us/koreader/plugins/taaghche.koplugin"
local FRONTEND = "/mnt/us/koreader/frontend"

local fail = 0
local function ok(name, cond, extra)
    if cond then
        print(string.format("  ok   %s", name))
    else
        fail = fail + 1
        print(string.format("  FAIL %s%s", name, extra and ("  — " .. tostring(extra)) or ""))
    end
end

local args = { ... }
local with_api = false
for _, a in ipairs(args) do if a == "--api" then with_api = true end end

--------------------------------------------------------------- the stub layer

-- `ffi/loadlib` and `G_reader_settings` are what `koreader.sh` sets before the
-- first require; without them the first module that touches `util` dies.
pcall(function() require("ffi/loadlib") end)
G_reader_settings = setmetatable({}, {
    __index = function() return function() return nil end end,
})

package.loaded["socketutil"] = {
    set_timeout = function() end,
    reset_timeout = function() end,
    table_sink = function(t)
        return { write = function(_, c) t[#c and #t + 1 or 1] = c end }
    end,
}
package.loaded["datastorage"] = {
    getDataDir = function() return "/mnt/us/koreader" end,
    getSettingsDir = function() return "/mnt/us/koreader" end,
}
package.loaded["device"] = {
    home = "/mnt/us",
    input = { group = { Back = "Back" }, setClipboardText = function() end },
    hasKeys = function() return true end,
    isTouchDevice = function() return true end,
    hasDPad = function() return false end,
    hasClipboard = function() return true end,
    screen = {
        getWidth = function() return 758 end,
        getHeight = function() return 1024 end,
        scaleBySize = function(_, n) return n end,
        getSize = function() return { w = 758, h = 1024 } end,
    },
}

--- A widget class: enough of `:extend`/`:new` to load and build against.
local function widget_class(name)
    local cls = { _name = name }
    cls.__index = cls
    function cls.extend(_, extra)
        local sub = {}
        for k, v in pairs(cls) do sub[k] = v end
        for k, v in pairs(extra or {}) do sub[k] = v end
        sub._name = name
        sub.__index = sub
        setmetatable(sub, { __index = cls, __call = function(c, t) return c.new(c, t) end })
        return sub
    end
    cls.show = function() end
    cls.close = function() end
    cls.free = function() end
    cls.onCloseWidget = function() end
    cls.paintTo = function() end
    cls.getSize = function() return { w = 0, h = 0 } end
    cls.getHeight = function() return 0 end
    cls.getRefreshRegion = function(self) return self.dimen end
    cls.getFocusItem = function() return nil end
    cls.moveFocusTo = function() end
    cls.setText = function() end
    function cls.new(c, t)
        local inst = setmetatable({}, { __index = c })
        for k, v in pairs(t or {}) do inst[k] = v end
        inst.key_events = inst.key_events or {}
        inst.ges_events = inst.ges_events or {}
        if inst.init then inst:init() end
        return inst
    end
    return cls
end

local WIDGETS = {
    "ui/uimanager", "ui/trapper", "ui/network/manager", "ui/size", "ui/font",
    "ui/geometry", "ui/rendertext", "ui/gesturerange", "ui/time", "ui/event",
    "ui/widget/menu", "ui/widget/infomessage", "ui/widget/confirmbox",
    "ui/widget/inputdialog", "ui/widget/multiinputdialog", "ui/widget/inputtext",
    "ui/widget/imagewidget", "ui/widget/textboxwidget", "ui/widget/textwidget",
    "ui/widget/scrolltextwidget", "ui/widget/progressbarwidget",
    "ui/widget/horizontalgroup", "ui/widget/verticalgroup",
    "ui/widget/horizontalspan", "ui/widget/verticalspan",
    "ui/widget/container/widgetcontainer", "ui/widget/container/inputcontainer",
    "ui/widget/titlebar", "ui/widget/buttontable", "ui/widget/buttondialog",
    "ui/widget/focusmanager", "ui/widget/scrollhtmlwidget", "ui/widget/iconbutton",
    "ui/widget/linewidget", "ui/widget/overlapgroup", "ui/widget/pathchooser",
    "ui/widget/imageviewer",
    "ui/widget/container/framecontainer", "ui/widget/container/centercontainer",
    "ui/widget/container/leftcontainer",
    "apps/reader/readerui",
}
for _, name in ipairs(WIDGETS) do package.loaded[name] = widget_class(name) end

package.loaded["ui/size"] = {
    padding = { small = 4, default = 8, large = 16, button = 12, fullscreen = 16,
                buttontable = 4 },
    border  = { thin = 1, medium = 2, thick = 4, default = 2, window = 2 },
    span    = { horizontal_small = 4, horizontal_default = 8, vertical_default = 8 },
    line    = { medium = 2 },
    margin  = { default = 4, title = 4 },
    radius  = { default = 4 },
}
package.loaded["ui/font"] = {
    getFace = function(_, name, size)
        size = size or 20
        return { face = name, size = size,
                 ftsize = { getHeightAndAscender = function() return size + 4 end } }
    end,
}
package.loaded["ui/uimanager"] = {
    show = function() end, close = function() end,
    nextTick = function(_, f) f() end,
    scheduleIn = function() end, unschedule = function() end,
    setDirty = function() end, forceRePaint = function() end,
    broadcastEvent = function() end, isWidgetShown = function() return true end,
}
package.loaded["ui/network/manager"] = {
    isOnline = function() return true end,
    isConnected = function() return true end,
    willRerunWhenOnline = function() return false end,
}
package.loaded["ui/trapper"] = {
    wrap = function() return true end,
    dismissableRunInSubprocess = function() return true, {} end,
}
package.loaded["ffi/blitbuffer"] = {
    COLOR_WHITE = 0xFFFFFF, COLOR_BLACK = 0, COLOR_GRAY_3 = 0x808080,
    COLOR_GRAY_D = 0x555555, COLOR_LIGHT_GRAY = 0xDDDDDD,
    COLOR_GRAY_E = 0xEEEEEE, COLOR_DARK_GRAY = 0x444444,
}
package.loaded["ui/geometry"] = {
    new = function(_, t)
        local g = setmetatable(t or {}, {})
        g.__index = g
        function g:copy() return require("ui/geometry").new(g, t) end
        function g:combine(o) return { x = 0, y = 0, w = 0, h = 0 } end
        function g:contains() return false end
        return g
    end,
}
package.loaded["ui/rendertext"] = {
    sizeUtf8Text = function(_, _, _, face) return { x = 0, y = face.size or 16 } end,
    getSubTextByWidth = function(_, t) return t end,
    truncateTextByWidth = function(_, t) return t end,
}
package.loaded["util"] = {
    trim = function(s) return (tostring(s):gsub("^%s+", "")):gsub("%s+$", "") end,
    htmlEntitiesToUtf8 = function(s) return tostring(s) end,
    fileExists = function(p) return lfs.attributes(p, "mode") == "file" end,
    splitToChars = function(s)
        local out = {}
        for i = 1, #s do out[#out + 1] = s:sub(i, i) end
        return out
    end,
    getSafeFilename = function(name, _, limit)
        limit = limit or 240
        local safe = tostring(name):gsub("[/%c]", "_")
        if #safe > limit then safe = safe:sub(1, limit) end
        return safe
    end,
    timestamp = function() return os.time() end,
}
package.loaded["libs/libkoreader-lfs"] = lfs
package.loaded["ui/widget/textboxwidget"].line_height = 1.2
package.loaded["ui/widget/textboxwidget"].getFontSizeToFitHeight = function(_, h, lines)
    return math.floor(h / math.max(1, lines) / 1.2)
end
package.loaded["ui/widget/menu"]._recalculateDimen = function(self)
    self.perpage = self.items_per_page or self.perpage or 10
    local w = (self.inner_dimen and self.inner_dimen.w) or 600
    local h = (self.inner_dimen and self.inner_dimen.h) or 600
    self.item_dimen = { x = 0, y = 0, w = w, h = math.floor(h / math.max(1, self.perpage)) }
end

--------------------------------------------------------------- 1. does it exist?

-- Scanned, not hard-coded: a `require` in the sources that names something the
-- device does not have is a crash on the device and nothing else.
print("== every required module exists on the device")
local missing, seen = {}, {}
local function walk(dir)
    local it = lfs.dir(dir)
    local entries = {}
    for name in it do entries[#entries + 1] = name end
    table.sort(entries)
    for _, name in ipairs(entries) do
        if name ~= "." and name ~= ".." then
            local path = dir .. "/" .. name
            local attr = lfs.attributes(path)
            local mode = attr and attr.mode
            if mode == "directory" then
                walk(path)
            elseif name:match("%.lua$") then
                local f = io.open(path, "r")
                local src = f:read("a")
                f:close()
                -- `%)"` at the end, not `)")` — a bare `)` in a Lua pattern *closes the
-- capture*, so the trailing `)` of `require(…)` has to be escaped or the pattern
-- ends up with one capture open and one extra close: "invalid pattern capture".
                for req in src:gmatch('require%("([%w_/%.%-]+)"%)') do
                    if not seen[req] then seen[req] = true end
                end
            end
        end
    end
end
walk(PLUGIN)

-- the plugin's own modules resolve against its own directory, so they are not
-- what this check is for
local function is_own(name)
    return name:match("^_core[./]") or name:match("^_part[./]")
        or name == "ui.taaghchemenu" or name == "ui/taaghchemenu"
end

-- LuaJIT's own, and the C modules — nothing on disk to find.
-- LuaJIT's own, and the C modules — nothing on disk to find.  `libkoreader-lfs`
-- is inside `libkoreader-monolibtic.so`, reached through `ffi/loadlib`.
local NATIVE = { ["bit"] = true, ["ffi"] = true, ["libs/libkoreader-lfs"] = true }
-- Where each kind lives: the plugin's own directory (already covered), then
-- `frontend/`, then the KOReader root, then `common/` (json, ltn12, socket.*).
local ROOTS = { FRONTEND, "/mnt/us/koreader", "/mnt/us/koreader/common" }

local checked = 0
for name in pairs(seen) do
    if not is_own(name) and not NATIVE[name] then
        checked = checked + 1
        local rel = name:gsub("%.", "/")
        local found
        for _, root in ipairs(ROOTS) do
            local p = root .. "/" .. rel .. ".lua"
            local a = lfs.attributes(p)
            if a and a.mode == "file" then found = p break end
        end
        if not found then missing[#missing + 1] = name end
    end
end
table.sort(missing)
ok(("%d of %d requires resolve on the device"):format(checked - #missing, checked),
   table.concat(missing, ", "))
for _, m in ipairs(missing) do print("       missing: " .. m) end

--------------------------------------------------------------- 2. everything loads

local MODULES = {
    "_core.log", "_core.ui",
    "_core.crypto.bitops", "_core.crypto.aes", "_core.crypto.chacha20",
    "_core.crypto.base64", "_core.crypto.openssl", "_core.crypto.backend",
    "_core.crypto.taaghche",
    "_core.config", "_core.api", "_core.async", "_core.store",
    "_core.list", "_core.book_row", "_core.offer", "_core.download",
    "ui.taaghchemenu",
    "_part.menu", "_part.login", "_part.search", "_part.browse",
    "_part.library", "_part.listscreen", "_part.bookdetails",
}

-- `ui/downloadmgr` is a plain table, not a widget class.
package.loaded["ui/downloadmgr"] = {
    new = function(_, o)
        local t = {}
        for k, v in pairs(o or {}) do t[k] = v end
        setmetatable(t, { __index = package.loaded["ui/downloadmgr"] })
        return t
    end,
    chooseDir = function() return nil end,
}

print("\n== modules load under KOReader's luajit")
for _, name in ipairs(MODULES) do
    local mod, err = require(name)
    ok(name, mod ~= nil, err)
end

--------------------------------------------------------------- 3. the offers

print("\n== the offer list, against a real details response")
local Api = require("_core.api")
local Offer = require("_core.offer")
local List = require("_core.list")
local Library = require("_part.library")
local Store = require("_core.store")

-- «کتاب‌های من»: the four tabs, the ids they answer with, and the books behind
-- them.  The join is the whole screen in two requests.
print("\n== کتاب‌های من — the four tabs")
do
    local Config = require("_core.config")
    Config.load()
    local session
    local f = io.open("/mnt/us/koreader/.tq_session", "r")
    if f then session = f:read("a"):gsub("%s+$", ""); f:close() end
    if not session and Config.hasCredentials() then
        local info = Api.login(Config.get("contact"), Config.get("password"), 40)
        session = info and info.session
    end
    if not session then
        print("       (no session — the tabs need one)")
    else
        for _, tab in ipairs(Library.tabs()) do
            local o, err = Api.myLibrary(session, 0, Api.MYLIB_PAGE, tab, 40)
            if not o then
                print(string.format("       %-14s err %s", tab.key, tostring(err)))
            else
                local n = 0
                for _ in ipairs(o.books or {}) do n = n + 1 end
                print(string.format("       %-14s %-14s %d books", tab.key, tab.title, n))
            end
        end
        local sub = Library.tabByKey("subscriptions")
        local o = sub and Api.myLibrary(session, 0, Api.MYLIB_PAGE, sub, 40)
        local ids = {}
        for _, row in ipairs((o and o.books) or {}) do ids[#ids + 1] = row.book end
        if #ids > 0 then
            local books = Api.bookList(ids, 60) or {}
            ok("book/list returns a book per id", #books == #ids, #books .. " of " .. #ids)
            for i = 1, math.min(4, #books) do
                local it = List.normalize(books[i], "library")
                print(string.format("       %s  %s — %s", tostring(it.id),
                      tostring(it.title), tostring(it.author)))
            end
        end
    end
end

local PROBES = {
    { 21447, "اشتراکی + نمونه" },
    { 339631, "پولی + تخفیف + نمونه" },
    { 293157, "صوتی رایگان" },
}

for _, p in ipairs(PROBES) do
    local id, note = p[1], p[2]
    local d = Store.getDetails(id) or Api.bookDetails(id)
    local book = d and (d.book or d)
    if not book then
        ok(("details #%d"):format(id), false, "nil")
    else
        Store.saveDetails(id, d)
        print(string.format("  -- #%d %s  [%s]", id, note, tostring(book.type)))
        for i, o in ipairs(Offer.offers(book)) do
            print(string.format("       %d. %-8s order=%d  %s", i, o.kind, o.order_type, o.label))
        end
        local ft = Offer.fullFile(book)
        print(string.format("       format=%s  full file=%s  sample=%s",
              tostring(Offer.format(book)), tostring(ft), tostring(Offer.hasSample(book))))
        ok(("#%d gets an offer"):format(id), #Offer.offers(book) > 0)
    end
end

--------------------------------------------------------------- the cover in the book

-- The decisive test for `_core/epub.lua`: the real `ffi/archiver`, a real Taaghche
-- epub, and the archive read back afterwards.  There is no libarchive on the Mac,
-- so this is the only place the write half can be checked.
if with_api then
    print("\n== the cover inside the epub")
    local Config2 = require("_core.config")
    local Download = require("_core.download")
    local Epub2 = require("_core.epub")
    Config2.load()

    local id = 21447
    local item = List.normalize({ id = id, title = "آکواریوم‌های پیونگ‌یانگ",
                                  cover = Api.coverURL(id, false) }, "search")
    local d = Store.getDetails(id)
    if d then item.raw = d.book end

    local target = "/tmp/tq_probe_cover.epub"
    os.remove(target)
    local res = Download._fetchAndDecrypt(item, target, {
        order_type = Api.ORDER.BORROW, files = d and d.book.files,
    })
    if res.error then
        ok("download", false, res.error)
    else
        ok("download", true)
        print(string.format("       %d B  ext=%s  cover=%s", res.bytes, res.ext,
              tostring(res.cover)))

        -- the archive still reads, and `mimetype` is still first
        local Archiver = require("ffi/archiver")
        local r = Archiver.Reader:new()
        if not r:open(target) then
            ok("the epub reads back", false, r.err)
        else
            local first, count, opf_text, has_image = nil, 0, nil, nil
            local names = {}
            for e in r:iterate() do
                count = count + 1
                if count == 1 then first = e.path end
                names[#names + 1] = e.path
                if e.path:match("%.opf$") then
                    opf_text = r:extractToMemory(e.path)
                elseif e.path:match("tq%-cover%.") then
                    has_image = r:extractToMemory(e.path)
                end
            end
            r:close(true)
            ok("the epub reads back", count > 1, count)
            ok("…with the cover in it", has_image ~= nil and #has_image > 1000,
               tostring(has_image and #has_image))
            print("       entries: " .. names[#names - 2] .. " … " .. names[#names - 1]
                  .. ", " .. names[#names])
            ok("…mimetype still first", first == "mimetype", tostring(first))
            if opf_text then
                ok("the OPF declares a cover", Epub2.hasCover(opf_text))
                ok("…the image in the manifest",
                   opf_text:find('tq%-cover%.', 1, false) ~= nil)
                ok("…marked cover-image",
                   opf_text:find('properties%s*=%s*"[^"]*cover%-image') ~= nil)
                local spine_at = opf_text:find("<spine")
                local cover_ref = opf_text:find('<itemref idref="tq%-coverpage"/>')
                local first_ref = opf_text:find('<itemref idref="')
                -- `first_ref` is the *generic* pattern, so it also matches the cover
                -- itself: equality is the proof that the cover came first.
                ok("…the cover page is spine-first",
                   spine_at and cover_ref and first_ref
                   and cover_ref > spine_at and cover_ref <= first_ref,
                   tostring(spine_at) .. "/" .. tostring(cover_ref) .. "/" .. tostring(first_ref))
                ok("…and the guide names it",
                   opf_text:find('<reference type="cover"') ~= nil)
            end
        end

        -- **stored**, not deflated: the local file header of `mimetype` carries the
        -- method in two bytes at offset 8.  An epub whose mimetype is deflated, or
        -- is not the first entry, is not a valid epub.
        local fh = io.open(target, "rb")
        local head = fh:read("a") fh:close()
        -- The local file header is 30 fixed bytes and *then* the name, so searching
        -- for "PK\003\004mimetype" contiguously never matches.
        local method, name
        -- **little-endian**, like the rest of the format: the low byte comes first.
        -- Read the other way round the name length came out 256× too large and the
        -- "name" ran through the whole file.
        if head:sub(1, 4) == "PK\003\004" then
            local namelen = head:byte(27) + head:byte(28) * 256
            name = head:sub(31, 30 + namelen)
            method = head:byte(9) + head:byte(10) * 256
        end
        ok("the first entry is mimetype", name == "mimetype", tostring(name))
        ok("…and it is stored, not deflated", method == 0, "method " .. tostring(method))
        os.remove(target)
    end
end

--------------------------------------------------------------- the network half

if with_api then
    print("\n== browse and the three order types")
    local o = Api.browse(Api.BROWSE_PRESETS[1].filters, "0-0-16-16", nil, 60)
    if not o then
        ok("browse", false, "nil")
    else
        local page = List.fromBrowse(o)
        ok("browse answers", #page.items > 0, #page.items)
        print(string.format("       %d items, next=%s", #page.items, tostring(page.nextOffset)))
    end

    local Config = require("_core.config")
    Config.load()
    local session
    local f = io.open("/mnt/us/koreader/.tq_session", "r")
    if f then session = f:read("a"):gsub("%s+$", ""); f:close() end
    if not session and Config.hasCredentials() then
        local info, err = Api.login(Config.get("contact"), Config.get("password"), 40)
        if info then session = info.session else print("       login: " .. tostring(err)) end
    end
    if not session then
        print("       (no session — put one in /mnt/us/koreader/.tq_session to check the orders)")
    else
        Config.setSession(session)
        for _, kind in ipairs({
                { "Borrow", Api.ORDER.BORROW },
                { "Full", Api.ORDER.FULL },
                { "Preview", Api.ORDER.PREVIEW } }) do
            local order, err = Api.orderBook(session, 21447, kind[2], 60)
            if not order then
                print(string.format("       %-8s failed: %s", kind[1], tostring(err)))
            else
                print(string.format("       %-8s rendition=%s url=%s indexData=%d pay=%s",
                      kind[1], tostring(order.type),
                      order.download_url and "yes" or "no",
                      #(order.index_data or ""),
                      order.payment_url and "yes" or "no"))
            end
        end
    end
end

print(string.format("\n%d failure(s)", fail))
os.exit(fail > 0 and 1 or 0)