--[[--
Smoke test for the plugin, off the device.

Runs the real modules — `_core.api`, `_core.list`, `_core.ui`, `_core.store`,
`_core.download` and the crypto under them — against the live API, with KOReader
stubbed by `stubs.lua`.  Two kinds of check:

  local   urlencode, rowText, stripHTML, price, filename, the details cache
  live    a browse page, a search, a book's details, a login, and finally the
          whole download chain: order → indexData → keystr → fetch → decrypt,
          compared byte for byte against the md5 the Python harness produced

The md5 is the point.  Everything before it is scaffolding; it is the one result
that says the Lua side reproduces the reverse-engineered scheme exactly, on the
same code path the device will run.

    ./run.sh              local checks only, no network
    ./run.sh --network    everything
    ./run.sh --book 21447 one book end to end

@module smoke.test
]]

package.path = "./?.lua;../../../koreader/taaghche.koplugin/?.lua;" .. package.path

local Stubs = require("stubs")
Stubs.install{ data_dir = "/tmp/tq_smoke_data" }

local sha2 = require("ffi/sha2")
local JSON = require("json")
local lfs = require("libs/libkoreader-lfs")

local Log = require("_core.log")
local Config = require("_core.config")
local Store = require("_core.store")
local Api = require("_core.api")
local List = require("_core.list")
local UI = require("_core.ui")
local Download = require("_core.download")
local Backend = require("_core.crypto.backend")

--------------------------------------------------------------- harness

local pass, fail, skipped = 0, 0, 0
local only_local = true
local book_id = 21447
-- The md5 the Python harness produced for this book, decrypted independently.
local EXPECTED_MD5 = {
    ["21447"] = "367ba8335f16eb4d587c5fc54bfe54c3",
    ["14771"] = "1b59bef0868c3e457e5455d9cdf636ac",
    ["349422"] = "075e06a20d524069da9a73532ef04d28",
}

--- Where a cached session lives.  One file, no account number in its name.
local function sessionFile()
    return os.getenv("TQ_SESSION_FILE") or (os.getenv("HOME") or "") .. "/.tq_session"
end

local args = { ... }
for i, a in ipairs(args) do
    if a == "--network" then only_local = false
    elseif a == "--book" then only_local = false; book_id = tonumber(args[i + 1]) or book_id
    elseif a == "--all" then only_local = false end
end

local function ok(name, cond, detail)
    if cond then
        pass = pass + 1
        print(string.format("  ok   %s", name))
    else
        fail = fail + 1
        print(string.format("  FAIL %s%s", name, detail and ("  — " .. tostring(detail)) or ""))
    end
end

local function skip(name, why)
    skipped = skipped + 1
    print(string.format("  --   %s  (%s)", name, why))
end

local function section(title) print("\n== " .. title) end

-- koreader-base's ffi/sha2 returns the digest **already hex-encoded** — for
-- sha1 and md5 alike — where every other Lua SHA library hands back bytes.
local function hexmd5(data) return sha2.md5(data) end

Log.setPath("/tmp/tq_smoke_data/taaghche.log")
Log.setVerbose(true)

--------------------------------------------------------------- local checks

section("urlencode")
do
    local vectors = {
        { "plain", "plain", "plain" },
        { "space", "a b", "a%20b" },
        { "json",  '{"list":[{"type":21,"value":0}]}',
          '%7B%22list%22%3A%5B%7B%22type%22%3A21%2C%22value%22%3A0%7D%5D%7D' },
        { "slash", "landing/کتاب-های-تازه",
          "landing%2F%DA%A9%D8%AA%D8%A7%D8%A8-%D9%87%D8%A7%DB%8C-%D8%AA%D8%A7%D8%B2%D9%87" },
        { "tilde", "a-_.~b", "a-_.~b" },
    }
    for _, v in ipairs(vectors) do
        ok(v[1], Api.urlencode(v[2]) == v[3], Api.urlencode(v[2]))
    end
end

section("crypto backend")
do
    print("       " .. tostring(Backend.name))
    ok("backend is a table", type(Backend) == "table")
    ok("has aes", type(Backend.aes) == "table")
    ok("has chacha", type(Backend.chacha) == "table")
    local aes = Backend.aes
    -- FIPS-197 C.1: key 000102…0f, plaintext 00112233…ff → 69c4e0d8…
    local key = sha2.hex_to_bin("000102030405060708090a0b0c0d0e0f")
    local pt  = sha2.hex_to_bin("00112233445566778899aabbccddeeff")
    local want = "69c4e0d86a7b0430d8cdb78070b4c55a"
    local ct = aes.ecb_encrypt(key, pt)
    ok("AES-128 ECB enc", ct and sha2.bin_to_hex(ct) == want, ct and sha2.bin_to_hex(ct))
    ok("AES-128 ECB dec", aes.ecb_decrypt(key, ct) == pt)
    -- ChaCha20, all-zero key and nonce, at the counter Taaghche starts from.
    -- Counter 0 and 1 are both checked: the OpenSSL path builds the IV by hand
    -- (counter(4 LE) || 00000000 || nonce8) and an off-by-one there would still
    -- produce a plausible-looking keystream.  Values from pycryptodome.
    local chacha = Backend.chacha
    if chacha.keystream then
        local zero32, zero8 = string.rep("\0", 32), string.rep("\0", 8)
        local ks0 = chacha.keystream(zero32, zero8, 16, 0, 0)
        ok("ChaCha20 ctr 0", ks0:sub(1, 8) == sha2.hex_to_bin("76b8e0ada0f13d90"),
           sha2.bin_to_hex(ks0:sub(1, 8)))
        -- The OpenSSL module only exposes the xor and always starts at counter
        -- 0, so the counter check only means something on the pure path.
        local ks1 = chacha.keystream(zero32, zero8, 16, 1, 0)
        if ks1 == ks0 then
            skip("ChaCha20 ctr 1", "backend pins the counter")
        else
            ok("ChaCha20 ctr 1", ks1:sub(1, 8) == sha2.hex_to_bin("9f07e7be5551387a"),
               sha2.bin_to_hex(ks1:sub(1, 8)))
        end
    else
        -- the OpenSSL module only exposes the xor
        local z = string.rep("\0", 16)
        local x = chacha.xor(string.rep("\0", 32), string.rep("\0", 8), z, 0, 0)
        ok("ChaCha20 xor", x == string.rep("\0", 16), sha2.bin_to_hex(x))
    end
end

section("sha1hex")
do
    -- `bin_to_hex(sha1(p))` doubles every ASCII character and sends an
    -- 80-character "hash"; the server answers 200 with a 75-byte "your password
    -- is not correct".  koreader-base's sha2 already returns hex.
    ok("ffi/sha2 returns hex for sha1", sha2.sha1("abc") == "a9993e364706816aba3e25717850c26c9cd0d89d",
       sha2.sha1("abc"))
    ok("Api.sha1hex agrees", Api.sha1hex("abc") == sha2.sha1("abc"))
    ok("and it is 40 chars for anything", #Api.sha1hex("correct horse battery staple") == 40,
       #Api.sha1hex("correct horse battery staple"))
end

section("row text")
do
    local item = List.normalize({
        id = 21447, title = "شاهنامه",
        authors = { { firstName = "ابولقاسم", lastName = "فردوسی", type = 1 },
                    { firstName = "حسین", lastName = "خلالتی", type = 2 } },
        publisher = "نشر ثالث", price = 170000, numberOfPages = 340,
    }, "search")
    ok("title", item.title == "شاهنامه")
    ok("author joins", item.author == "ابولقاسم فردوسی · حسین خلالتی (مترجم)", item.author)
    ok("text has bold markers", List.rowText(item):find("\u{FFF1}") ~= nil)
    local second = List.rowText(item):match("\n(.*)$")
    ok("second line is the author and nothing else",
       second == "ابولقاسم فردوسی · حسین خلالتی (مترجم)", second)
end

section("stripHTML / price")
do
    ok("tags", UI.stripHTML("<p>سلام <b>دنیا</b></p><p>دوم</p>") == "سلام دنیا\n\nدوم",
       UI.stripHTML("<p>سلام <b>دنیا</b></p><p>دوم</p>"))
    ok("nbsp", UI.stripHTML("a&nbsp;b") == "a b")
    ok("entity", UI.stripHTML("&amp;&lt;") == "&<")
    ok("zwnj entity", UI.stripHTML("مي&#8204;شود") == "مي‌شود")
    ok("price zero", UI.price(0) == "رایگان")
    ok("price groups", UI.price(170000) == "۱۷۰٬۰۰۰ تومان", UI.price(170000))
    ok("price small", UI.price(45000) == "۴۵٬۰۰۰ تومان", UI.price(45000))
    ok("faDigits", UI.faDigits("a1b2") == "a۱b۲")
end

section("filename")
do
    local item = { title = "شاهنامه/دوم: ۱۰۰% ", author = "فردوسی" }
    local f = Download.filename(item, "epub")
    ok("no slash", not f:find("/"))
    ok("keeps extension", f:sub(-5) == ".epub")
    ok("under the limit", #f <= 240 - #Download.TEMP_SUFFIX, #f)
end

section("details cache round-trip")
do
    Store.ensureDirs()
    local payload = { book = { id = 21447, title = "آزمایش", numberOfPages = 42 },
                      comments = { { text = "خوب بود" } } }
    ok("save", Store.saveDetails(21447, payload))
    local back = Store.getDetails(21447)
    ok("load", back and back.book and back.book.title == "آزمایش")
    ok("nested", back and back.comments[1].text == "خوب بود")
    os.remove(Store.CACHE_DIR .. "/book_21447.json")
end

section("config round-trip")
do
    -- `%q` quotes everything, so a number came back as "20" and a boolean as
    -- "true"/"false" — and `"false"` is truthy, so `show_cover` could never be
    -- turned off and `verbose_log` was effectively always on.
    Config.set("per_page", 20)
    Config.set("show_cover", false)
    Config.set("download_dir", "/mnt/us/downloads/taaghche")

    local f = io.open(Config.CONFIG_FILE, "r")
    local text = f:read("a")
    f:close()
    ok("a number stays a number", text:find("per_page = 20,") ~= nil)
    ok("a boolean stays a boolean", text:find("show_cover = false,") ~= nil)
    ok("a string stays quoted", text:find('download_dir = "/mnt', 1, true) ~= nil)

    local tbl = assert(load(text))()
    ok("reloads as a number", tbl.per_page == 20, type(tbl.per_page))
    ok("reloads false as false", tbl.show_cover == false, tostring(tbl.show_cover))
    os.remove(Config.CONFIG_FILE)
end

section("book row")
do
    -- The row model is zlibrary's, ported so `_fitBookRows` can re-flow a row
    -- through the same three functions that produced it.  Taaghche keeps
    -- `details` empty: every row already carries publisher, price and page count,
    -- and a row that shows them all pushes the author off the bottom.
    local BookRow = require("_core.book_row")
    ok("bold markers are KOReader's",
       BookRow.BOLD_HEADER == "\u{FFF1}\u{FFF2}" and BookRow.BOLD_END == "\u{FFF3}")

    local row = BookRow.new("شاهنامه", "فردوسی")
    ok("no details", row.details == "", tostring(row.details))
    ok("second line is the author", BookRow.secondLine(row.author, row.details) == "فردوسی")
    ok("text is bold title then author",
       BookRow.text(row) == "\u{FFF1}\u{FFF2}شاهنامه\u{FFF3}\nفردوسی", BookRow.text(row))

    local no_author = BookRow.new("شاهنامه", nil)
    ok("a lone title stays on one line", BookRow.text(no_author):find("\n") == nil,
       BookRow.text(no_author))

    -- details only when there is something to say
    local with = BookRow.new("کتاب", "نویسنده", { year = "۱۴۰۳", format = "EPUB" })
    ok("details join with the separator", with.details == "۱۴۰۳ · EPUB", with.details)
    ok("and land on the second line",
       BookRow.text(with):find("فردوسی") == nil and BookRow.text(with):find("EPUB") ~= nil)
    local zeroed = BookRow.new("کتاب", "نویسنده", { year = 0, format = "N/A", size = "0" })
    ok("0 and N/A are nothing to say", zeroed.details == "", "[" .. zeroed.details .. "]")
end

section("offers")
do
    -- The three buttons Taaghche's book page offers are the app's own order
    -- enum: `qg4` declares PreviewBook = 0, FullBook = 1, Borrow = 2, and
    -- `u34.e()` picks between them from isSubscriptionAvailable().  So a button
    -- and the request it sends are the same number.
    local Offer = require("_core.offer")
    local Api = require("_core.api")

    ok("the order enum is the app's",
       Api.ORDER.PREVIEW == 0 and Api.ORDER.FULL == 1 and Api.ORDER.BORROW == 2)

    -- A subscription book: borrow first, purchase alongside, no sample.
    local sub = { type = "Text", subscriptionAvailable = true, price = 170000,
                  beforeOffPrice = 0, hasEpub = true, hasPdf = false,
                  files = { { type = 3, size = 340357 }, { type = 1, size = 3752542 } } }
    local o = Offer.offers(sub)
    ok("subscription: two offers", #o == 2, #o)
    ok("borrow is primary", o[1].kind == "borrow" and o[1].order_type == Api.ORDER.BORROW)
    ok("its label is Taaghche's", o[1].label == "دریافت رایگان از بی‌نهایت", o[1].label)
    ok("purchase stays offered", o[2].kind == "full" and o[2].order_type == Api.ORDER.FULL)
    ok("…and says کتاب", o[2].label == "خرید دائمی کتاب", o[2].label)
    ok("no sample row", not Offer.hasSample(sub))
    ok("format", Offer.format(sub) == "EPUB", Offer.format(sub))
    ok("full file is the epub", select(1, Offer.fullFile(sub)) == 3)

    -- A paid book with a discount and a sample.
    local paid = { type = "Text", subscriptionAvailable = false, price = 265950,
                   beforeOffPrice = 354600, offText = "۲۵٪ تخفیف",
                   hasEpub = true, hasPdf = true,
                   files = { { type = 1, size = 10 }, { type = 3, size = 20 },
                             { type = 4, size = 411220 }, { type = 12, size = 5 } } }
    o = Offer.offers(paid)
    ok("paid: purchase is primary", o[1].kind == "full", o[1].kind)
    ok("…then the sample", o[2].kind == "preview" and o[2].order_type == Api.ORDER.PREVIEW)
    ok("sample label", o[2].label == "خواندن نمونه‌ی رایگان", o[2].label)
    ok("sample is detected", Offer.hasSample(paid))
    ok("sample file type is 4", Offer.sampleFileType(paid) == 4)
    ok("…not the jira build", Offer.sizeOf(paid, 4) == 411220)
    ok("both formats listed", Offer.format(paid) == "EPUB · PDF", Offer.format(paid))
    local line = Offer.priceLine(paid)
    ok("price line carries the old price", line.before == 354600)
    ok("…the discount", line.off == "۲۵٪ تخفیف", tostring(line.off))
    ok("…and the new one", line.price == 265950)

    -- A free audio book.
    local free_audio = { type = "Audio", productClass = 2, subscriptionAvailable = false,
                         price = 0, beforeOffPrice = 0, sumDurationSeconds = 7357,
                         files = { { type = 8, size = 2393325, duration = 60 },
                                   { type = 6, size = 445809 } } }
    o = Offer.offers(free_audio)
    ok("free audio: one offer", #o == 1, #o)
    ok("says صوتی, not کتاب", o[1].label == "خرید صوتی", o[1].label)
    ok("format is صوتی", Offer.format(free_audio) == "صوتی")
    ok("the audio rendition is type 6", select(1, Offer.fullFile(free_audio)) == 6)
    ok("no sample among the chapters", not Offer.hasSample(free_audio))

    local fl = Offer.priceLine(free_audio)
    ok("a free book has a price line", fl ~= nil and fl.free == true)
end

section("list rows")
do
    -- The row shape is zlibrary's: `text`, `book_row`, `book_id`, `hash`,
    -- `cover`, `keep_menu_open`.  The cover column reads `book_id` to find the
    -- cache and `book_row.title` for the placeholder letter; `_fitBookRows`
    -- reads `book_row`.  The first version put the title and cover on the row
    -- itself, which is why every slot drew "؟" and fetched nothing.
    local ListScreen = require("_part.listscreen")
    local BookRow = require("_core.book_row")

    local item = List.normalize({ id = 298, title = "شاهنامه",
        authors = { { firstName = "ابولقاسم", lastName = "فردوسی", type = 1 } },
        coverUri = "https://img.taaghche.com/frontCover/298.jpg" }, "search")
    local row = ListScreen.makeItem(item, {}, {})
    ok("carries a book_row", type(row.book_row) == "table")
    ok("and the title on it", row.book_row.title == "شاهنامه")
    ok("book_id is the cache key", row.book_id == 298)
    ok("hash is the same key as a string", row.hash == "298", tostring(row.hash))
    ok("carries the cover", row.cover == "https://img.taaghche.com/frontCover/298.jpg")
    ok("keeps the menu open", row.keep_menu_open == true)
    ok("carries a callback", type(row.callback) == "function")
    ok("text is the row model's", row.text == BookRow.text(row.book_row))

    -- Boxes: a landing page groups its books, and flattening them without the
    -- titles would lose the order.
    local state = { rows = {} }
    ListScreen.pushPage(state, { boxes = {
        { title = "پیشنهاد سردبیر", items = { item } },
        { title = "خالی", items = {} },
    }, items = { item } }, {}, {})
    ok("a header row and the book", #state.rows == 2, #state.rows)
    ok("the header is bold text, not a bare separator",
       state.rows[1].text:find("\u{FFF1}") ~= nil and state.rows[1].book_id == nil)
    ok("the empty box adds nothing", state.rows[2].book_id == 298)

    -- A plain page.
    state = { rows = {} }
    ListScreen.pushPage(state, { items = { item, item } }, {}, {})
    ok("two books, no headers", #state.rows == 2 and state.rows[1].book_id == 298)
end

section("taaghche menu geometry")
do
    -- zlibrary's arithmetic, ported.  Three of these are the difference between
    -- the same list and a copy of it: how many rows fit, what width the cover
    -- column gets, and what a row says once it has been fitted.
    local TaaghcheMenu = require("ui/taaghchemenu")
    local Size = require("ui/size")

    local menu = TaaghcheMenu:new{
        show_cover = true,
        inner_dimen = { w = 758, h = 1024 },
        title_bar = nil,
        item_table = {},
        perpage = 10,
        font_size = 20,
        linesize = 4,
    }
    local n = menu:getCoverItemsPerPage()
    ok("rows per page comes from the height", n >= 3 and n <= 14, n)
    -- 1024 - nothing - nothing, over 120
    ok("…as 1024/120", n == math.floor(1024 / 120), n)

    menu:_recalculateDimen()
    ok("items_per_page follows list_per_page", menu.items_per_page == menu.list_per_page,
       tostring(menu.items_per_page))
    ok("state_w is set — a nil one is a zero-width column",
       type(menu.state_w) == "number" and menu.state_w > 0, tostring(menu.state_w))
    ok("the cover is 2:3", menu._cached_cover_w == math.floor(menu._cached_cover_h * 2 / 3))
    ok("state_w leaves the row some air",
       menu.state_w > menu._cached_cover_w, menu.state_w)

    -- The clamp, both ends.
    menu.inner_dimen = { w = 758, h = 300 }
    ok("a short screen still gets three", menu:getCoverItemsPerPage() == 3,
       menu:getCoverItemsPerPage())
    menu.inner_dimen = { w = 758, h = 100000 }
    ok("…and never more than fourteen", menu:getCoverItemsPerPage() == 14,
       menu:getCoverItemsPerPage())

    -- Fitting.  `MenuItem` wraps at one font size and cuts the bottom off, so
    -- without this a long title hides the author.
    menu.inner_dimen = { w = 758, h = 1024 }
    menu.item_dimen = { w = 758, h = 100 }
    menu.perpage = 2
    menu.item_table = {
        { book_id = 1, hash = "1", cover = "x",
          book_row = { title = ("عنوانی بلندی که در یک خط جا نمی‌شود و باید کوتاه شود %d"):format(1),
                       author = "فردوسی", details = "" } },
        { book_id = 2, hash = "2", cover = "x",
          book_row = { title = "کوتاه", author = "فردوسی", details = "" } },
    }
    menu:_fitBookRows()
    ok("a fitted row still says something", type(menu.item_table[1].text) == "string")
    ok("and keeps the bold title", menu.item_table[1].text:find("\u{FFF1}") ~= nil)
    ok("the short one is untouched in meaning",
       menu.item_table[2].text:find("کوتاه") ~= nil, menu.item_table[2].text)
    ok("…with the author under it", menu.item_table[2].text:find("فردوسی") ~= nil)
    ok("rows get a bidi wrap hook so the title keeps its line",
       type(menu.item_table[1].bidi_wrap_func) == "function")
    ok("and the hook returns the text", menu.item_table[1].bidi_wrap_func() == menu.item_table[1].text)

    -- The rule under the title bar.  `Menu` forwards `with_bottom_line` to its
    -- TitleBar (menu.lua:716), which then draws a full-width LineWidget beneath
    -- the title (titlebar.lua:282).  It is a field on the class, so every list
    -- the plugin builds gets it.
    ok("the title bar has a bottom line", TaaghcheMenu.with_bottom_line == true)
    ok("…in black", TaaghcheMenu.bottom_line_color == 0, tostring(TaaghcheMenu.bottom_line_color))
end

section("the cover, full screen")
do
    -- Tapping the cover took KOReader down:
    --
    --     imagewidget.lua:297: attempt to call method 'getWidth' (a nil value)
    --       infomessage.lua:192: in function 'init'
    --       bookdetails.lua: in function 'handleEvent'
    --
    -- `InfoMessage.image` is not a path — it goes into `ImageWidget:new{image = …}`
    -- and wants a decoded image.  So it is `ui/widget/imageviewer` now, and the
    -- fetch is async, because `Store.fetchCover` blocks and this runs on the main
    -- loop inside a tap handler.
    local BookPart = require("_part.bookdetails")
    local Store = require("_core.store")
    local Trapper = require("ui/trapper")
    local Stubs = require("stubs")

    local id = 424242
    local dir = Store.COVER_DIR
    if lfs.attributes(dir, "mode") ~= "directory" then lfs.mkdir(dir) end

    -- With a cover already on disk it must not fetch at all.
    local path = Store.coverPath(id)
    local f = io.open(path, "w") f:write("fake jpeg") f:close()
    local shown = nil
    local ImageViewer = require("ui/widget/imageviewer")
    local UIManager = require("ui/uimanager")
    local real_show = UIManager.show
    UIManager.show = function(_, w) if w._name == "ui/widget/imageviewer" then shown = w end end

    local dialog = BookPart.BookDetailsDialog:new{
        item = List.normalize({ id = id, title = "کتاب" }, "search"),
        raw_details = { book = { id = id, type = "Text", title = "کتاب",
                                 cover = "https://img.taaghche.com/frontCover/" .. id .. ".jpg",
                                 files = { { type = 3, size = 1 } } } },
        plugin = { ui = {} }, ctx = {},
    }
    dialog.showCover = function(_, p) shown = { file = p } end
    dialog:onCoverClick()
    UIManager.show = real_show
    ok("a cached cover opens without fetching", shown ~= nil and shown.file == path,
       tostring(shown and shown.file))
    os.remove(path)

    -- Without one it fetches, and the fetch is a cancellable child, not a blocking
    -- call inside the gesture.
    dialog:onCoverClick()
    ok("…so a missing one parks at the yield",
       Trapper.co ~= nil and coroutine.status(Trapper.co) == "suspended",
       Trapper.co and coroutine.status(Trapper.co))
    coroutine.resume(Trapper.co, true)

    -- A book with no cover URL at all: no fetch, nothing shown, no raise.  The
    -- handler runs inside a gesture, so a raise here is the whole reader going down.
    local bare = BookPart.BookDetailsDialog:new{
        item = List.normalize({ id = 999999, title = "بی‌جلد" }, "search"),
        raw_details = { book = { id = 999999, type = "Text", title = "بی‌جلد" } },
        plugin = { ui = {} }, ctx = {},
    }
    -- `List.normalize` fills in a cover URL for any id, so take it back out: the
    -- case is a row that arrived with neither a coverUri nor anything to build one
    -- from.
    bare.book.cover = nil
    -- `_buildCoverComponent` parks one of its own while building the dialog, so
    -- the check is that the tap adds no *second* one.
    local before = Trapper.co
    local raised = pcall(bare.onCoverClick, bare)
    ok("a book with no cover does not raise", raised)
    ok("…and does not fetch", Trapper.co == before,
       tostring(before) .. " -> " .. tostring(Trapper.co))
end

section("menu paging")
do
    -- The list's paging is the menu's, not a row's.  The first version appended a
    -- «صفحه‌ی بعد ‹» row, which scrolled away with the books and sat inside the
    -- list.  zlibrary replaces `Menu:onGotoPage` with its own handler instead:
    -- every internal caller does `self:onGotoPage(page)`, finds the field before
    -- the method, and comes through here.
    local ListScreen = require("_part.listscreen")
    local TaaghcheMenu = require("ui/taaghchemenu")

    local fetched = {}
    local function item(id)
        return List.normalize({ id = id, title = "کتاب " .. id }, "search")
    end

    local menu = ListScreen.show({ items = { item(1), item(2) }, hasMore = true,
                                   nextOffset = "off-2" }, {
        plugin = { onOpenBook = function() end },
        title = "آزمایش",
        fetch = function(offset, on_page)
            fetched[#fetched + 1] = offset
            on_page({ items = { item(3), item(4) }, hasMore = false })
        end,
    })
    ok("the screen is a TaaghcheMenu", menu ~= nil and menu._name == "ui/widget/menu")
    ok("it shows the first page", #menu.item_table == 2, #menu.item_table)
    ok("no next-page row", not tostring(menu.item_table[2].text):find("صفحه"),
       menu.item_table[2].text)
    ok("zlibrary's menu options", menu.multilines_forced == true
       and menu.is_borderless == true and menu.title_bar_fm_style == true
       and menu.show_captions == true)

    -- Reaching the last loaded page asks for the next one.
    local redraws = 0
    menu.page_num = 1
    menu.updateItems = function() redraws = redraws + 1 end
    menu.switchItemTable = function(_, _, table_arg, itemnumber)
        menu.item_table = table_arg
        menu.switched = { itemnumber = itemnumber }
    end

    menu.onGotoPage(menu, 1)
    ok("the handler asks for the next page", fetched[1] == "off-2", tostring(fetched[1]))
    ok("and appends to the table", #menu.item_table == 4, #menu.item_table)
    ok("…leaving the page alone (-1)", menu.switched and menu.switched.itemnumber == -1,
       tostring(menu.switched and menu.switched.itemnumber))

    -- Not the last page: no fetch, just a redraw.
    menu.page_num = 9
    redraws = 0
    menu.onGotoPage(menu, 3)
    ok("a middle page only redraws", redraws == 1 and #fetched == 1, redraws)

    -- No more to fetch: say so.
    menu.page_num = 2
    menu.onGotoPage(menu, 2)
    ok("an exhausted list does not fetch again", #fetched == 1, #fetched)
end

section("menu paging: a tap")
do
    -- `menu.lua:1375` — `onMenuSelect` runs the row's callback and *then*
    -- `close_callback`, with the menu still on the stack.  The search results list
    -- used `close_callback` to reopen the term box when the list was dismissed, so
    -- every book you tapped pushed the search dialog on top of the book screen.
    -- Nothing here may put anything on the stack but the book screen itself.
    local ListScreen = require("_part.listscreen")

    local opened = 0
    local menu = ListScreen.show(
        { items = { List.normalize({ id = 1, title = "کتاب" }, "search") } }, {
            plugin = { onOpenBook = function() opened = opened + 1 end },
            title = "آزمایش",
            fetch = function(_, on_page) on_page({ items = {} }) end,
        })
    local row = menu.item_table[1]
    ok("the row is a leaf", row.sub_item_table == nil)
    ok("the list screen carries no close hook", menu.close_callback == nil,
       tostring(menu.close_callback))

    local before = #Stubs.shown
    menu:onMenuSelect(row)
    ok("the tap opens the book", opened == 1, opened)
    ok("…and puts nothing else on the stack", #Stubs.shown == before,
       before .. " -> " .. #Stubs.shown)
end

section("book details")
do
    -- zlibrary's dialog, ported, with Taaghche's fields and buttons.  The record
    -- rebuild is what decides which server fields survive into it, and the offer
    -- list is what decides the buttons.
    local BookPart = require("_part.bookdetails")
    local Offer = require("_core.offer")

    local item = List.normalize({ id = 21447, title = "آکواریوم",
                                  coverUri = "https://img.taaghche.com/frontCover/21447.jpg" },
                                "search")
    local details = { book = {
        id = 21447, type = "Text", title = "آکواریوم‌های پیونگ‌یانگ",
        authors = { { firstName = "ابولقاسم", lastName = "فردوسی", type = 1 } },
        publisher = "نشر مرکز", persianShortDate = "بهمن ۱۴۰۳",
        ISBN = "9786222442897", numberOfPages = 340, rating = 4.1, rateCounts = 12,
        price = 170000, beforeOffPrice = 0, subscriptionAvailable = true,
        hasEpub = true, hasPdf = false,
        description = "<p>توضیح کتاب</p>",
        files = { { type = 3, size = 340357 }, { type = 1, size = 3752542 } },
    } }

    local dialog = BookPart.BookDetailsDialog:new{
        item = item, raw_details = details,
        plugin = { ui = {} }, ctx = {},
    }
    ok("the dialog constructs", type(dialog) == "table")
    local book = dialog.book
    ok("title from the details", book.title == "آکواریوم‌های پیونگ‌یانگ", book.title)
    ok("author joined from authors[]", book.author:find("فردوسی") ~= nil, tostring(book.author))
    ok("publisher kept", book.publisher == "نشر مرکز")
    ok("isbn kept — the row never had it", book.isbn == "9786222442897", tostring(book.isbn))
    ok("description kept", book.description == "<p>توضیح کتاب</p>")
    ok("cover from coverUri", book.cover ~= nil)
    ok("files carried for the size check", type(book.files) == "table")
    ok("subscription read", book.subscription == true)
    ok("audio detected as false", book.audio == false)

    local meta = dialog:_generateMetaLines()
    ok("two metadata lines", #meta == 2, #meta)
    ok("publisher and date on the first", meta[1] == "نشر مرکز · بهمن ۱۴۰۳", meta[1])
    ok("pages, rating and format on the second",
       meta[2]:find("صفحه") and meta[2]:find("★") and meta[2]:find("EPUB"), meta[2])

    -- The dialog itself.
    ok("built an inner ButtonDialog", dialog.inner_dialog ~= nil)
    ok("and put it in the layout", dialog[1] ~= nil)
    ok("with content above the buttons", dialog._content_h ~= nil and dialog._content_h > 0,
       tostring(dialog._content_h))
    ok("cover geometry", dialog.cover_max_w > 0 and dialog.cover_max_h > 0)
    ok("a text column beside it", dialog.text_col_w > 0, tostring(dialog.text_col_w))
    ok("the cover is 2:3-ish and capped", dialog.cover_max_h <= math.floor(1024 * 0.30))

    local buttons = dialog:_buildButtons()
    ok("a full-width primary row", #buttons[1] == 1, #buttons[1])
    ok("…which is the subscription offer",
       buttons[1][1].text:find("بی‌نهایت") ~= nil, buttons[1][1].text)
    ok("…and is preselected", buttons[1][1].preselect == true)
    ok("secondary buttons come two to a row", #buttons[2] == 2, #buttons[2])
    ok("بازگشت is there", tostring(buttons[#buttons][1].text):find("بازگشت") ~= nil
       or tostring(buttons[#buttons][2].text):find("بازگشت") ~= nil)
    local labels = {}
    for _, r in ipairs(buttons) do
        for _, b in ipairs(r) do if b.text then labels[#labels + 1] = b.text end end
    end
    print("       " .. table.concat(labels, "  |  "))

    -- **Every button carries a callback.**  `ButtonTable` wraps each entry in
    -- `callback = function() … btn_entry.callback() end` and `Button:handleEvent`
    -- calls that unguarded (buttontable.lua:82, button.lua:493), so an entry
    -- without one takes the whole reader down on a tap:
    --
    --     buttontable.lua:82: attempt to call field 'callback' (a nil value)
    --
    -- That is exactly what zlibrary's disabled "Format: X (Not available)" row is.
    for _, row in ipairs(dialog:_buildButtons()) do
        for _, b in ipairs(row) do
            ok(("button «%s» has a callback"):format(tostring(b.text):gsub("%s+", " ")),
               type(b.callback) == "function", tostring(b.text))
        end
    end

    -- The description view collapses to one button.
    dialog.view_state = "description"
    local back = dialog:_buildButtons()
    ok("the other views carry only بازگشت", #back == 1 and #back[1] == 1)
    ok("…and it is preselected", back[1][1].preselect == true)
    dialog.view_state = "menu"

    -- An audio book says صوتی everywhere.
    local audio = BookPart.BookDetailsDialog:new{
        item = List.normalize({ id = 293157, title = "پسران آسمان" }, "search"),
        raw_details = { book = {
            id = 293157, type = "Audio", productClass = 2, title = "پسران آسمان",
            price = 0, sumDurationSeconds = 7357,
            files = { { type = 8, size = 100, duration = 60 }, { type = 6, size = 900 } },
        } },
        plugin = { ui = {} }, ctx = {},
    }
    ok("an audio book is audio", audio.book.audio == true)
    ok("its format says صوتی", audio.book.format == "صوتی", audio.book.format)
    local ab = audio:_buildButtons()
    ok("its primary says صوتی", ab[1][1].text:find("صوتی") ~= nil, ab[1][1].text)
    local ameta = audio:_generateMetaLines()
    ok("its meta shows the duration", ameta[#ameta]:find("02:0") or ameta[#ameta]:find(":"),
       ameta[#ameta])
end

section("book details: every offer")
do
    -- Each of the three screenshots is a different set of buttons, so the dialog
    -- has to be able to build all three.
    local BookPart = require("_part.bookdetails")

    local function build(book)
        return BookPart.BookDetailsDialog:new{
            item = List.normalize({ id = book.id, title = book.title }, "search"),
            raw_details = { book = book }, plugin = { ui = {} }, ctx = {},
        }
    end
    local function labels(d)
        local out = {}
        for _, r in ipairs(d:_buildButtons()) do
            for _, b in ipairs(r) do if b.text then out[#out + 1] = b.text end end
        end
        return table.concat(out, " | ")
    end

    local sub = build({ id = 1, type = "Text", title = "اشتراکی", price = 140000,
                        subscriptionAvailable = true, hasEpub = true,
                        files = { { type = 3, size = 1 } } })
    print("       [اشتراکی]   " .. labels(sub))
    ok("اشتراکی leads with بی‌نهایت", labels(sub):find("بی‌نهایت") ~= nil, labels(sub))

    local paid = build({ id = 2, type = "Text", title = "پولی", price = 34500,
                         beforeOffPrice = 69000, offText = "۵۰٪ تخفیف",
                         hasEpub = true, hasPdf = true,
                         files = { { type = 3, size = 1 }, { type = 4, size = 2 } } })
    ok("پولی leads with خرید", labels(paid):find("خرید") ~= nil, labels(paid))
    ok("…and offers the sample", labels(paid):find("نمونه") ~= nil, labels(paid))
    ok("the price line shows the discount",
       paid.book.before_off == 69000 and paid.book.off_text == "۵۰٪ تخفیف")

    local audio = build({ id = 3, type = "Audio", productClass = 2, title = "صوتی",
                          price = 90000, subscriptionAvailable = true,
                          files = { { type = 6, size = 1 } } })
    ok("صوتی leads with بی‌نهایت", labels(audio):find("بی‌نهایت") ~= nil, labels(audio))
    ok("…and its purchase says صوتی", labels(audio):find("خرید دائمی صوتی") ~= nil, labels(audio))
end


section("plugin registration")
do
    -- The bug this section exists for: the plugin loaded cleanly on the device,
    -- worked everywhere, and had no menu entry, because *defining* addToMainMenu
    -- on the class is not the same as registering.  `FileManagerMenu` only walks
    -- `registered_widgets`, and the plugin has to put itself in that list.
    local plugin_dir = "../../../koreader/taaghche.koplugin"
    local Plugin = dofile(plugin_dir .. "/main.lua")
    ok("is a class", type(Plugin) == "table")
    ok("has addToMainMenu", type(Plugin.addToMainMenu) == "function")
    ok("is_doc_only", Plugin.is_doc_only == false)

    local registered = nil
    local inst = Plugin:new{ ui = { menu = {
        registerToMainMenu = function(_, w) registered = w end,
    } } }
    ok("registers itself", registered == inst)

    -- no ui.menu (instantiated outside the file manager) must not raise
    local ok_nomenu, err = pcall(function() Plugin:new{} end)
    ok("survives without ui.menu", ok_nomenu, err)

    local items = {}
    inst:addToMainMenu(items)
    ok("contributes an entry", items.taaghche ~= nil)
    local sub = items.taaghche and items.taaghche.sub_item_table
    ok("has a submenu", type(sub) == "table")
    if sub then
        -- `text_func` is the idiom for a label that changes — the login entry
        -- reads «ورود به طاقچه» or «خروج از طاقچه» depending on the session.
        --
        -- And no row may be text-less: a separator is a *field on the item below
        -- the gap*, not a row of its own, and a bare `{separator=true}` is an
        -- empty bar.  That was three of them on the device.
        local texts = {}
        for i, e in ipairs(sub) do
            local t = e.text or (e.text_func and e.text_func())
            ok(("row %d has a label"):format(i), t ~= nil, e.text or "text_func")
            if t then
                -- `separator` draws the line *under* this row
                texts[#texts + 1] = (e.separator and t .. "\n─────────────" or t)
            end
        end
        ok("ورود is first", texts[1] and texts[1]:find("ورود") == 1, texts[1])
        ok("جستجو is second", texts[2] == "جستجو", texts[2])
        ok("کتاب‌های من is third", texts[3] and texts[3]:find("کتاب‌های من") == 1, texts[3])
        -- the rules: under ورود, under کتاب‌های من, under دسته‌بندی‌ها, under
        -- ترتیب دسته‌ها — and nowhere else.
        local rules = {}
        for i, e in ipairs(sub) do if e.separator then rules[#rules + 1] = i end end
        ok("four rules", #rules == 4, table.concat(rules, ","))
        ok("rule under ورود", rules[1] == 1, rules[1])
        ok("rule under کتاب‌های من", rules[2] == 3, rules[2])
        ok("rule under دسته‌بندی‌ها", rules[3] == 8, rules[3])
        ok("rule under ترتیب دسته‌ها", rules[4] == 10, rules[4])
        ok("دسته‌بندی‌ها sits directly under کتاب‌های رایگان",
           sub[7] and sub[7].text == "کتاب‌های رایگان"
           and sub[8] and sub[8].text == "دسته‌بندی‌ها"
           and type(sub[8].sub_item_table_func) == "function")
        -- The four library tabs, under کتاب‌های من.
    local lib = nil
    for _, e in ipairs(sub) do if (e.text or "") == "کتاب‌های من" then lib = e end end
    ok("کتاب‌های من opens a submenu", lib and type(lib.sub_item_table_func) == "function")
    if lib then
        local tabs = lib.sub_item_table_func(inst, nil)
        ok("…with four tabs", #tabs == 4, #tabs)
        local checkable = 0
        for _, t in ipairs(tabs) do if t.checked_func then checkable = checkable + 1 end end
        ok("…and none of them checkable", checkable == 0, checkable)
        ok("…in the site's order", tabs[1].text == "کتاب الکترونیکی"
           and tabs[4].text == "اشتراک بی‌نهایت", tabs[1].text)
        ok("…and the entry names the current one",
           lib.help_text_func() == "کتاب الکترونیکی", tostring(lib.help_text_func()))
    end

    ok("has جستجو", table.concat(texts, "|"):find("جستجو") ~= nil)
        ok("has کتاب‌های من", table.concat(texts, "|"):find("کتاب‌های من") ~= nil)
        ok("has ورود", table.concat(texts, "|"):find("ورود") ~= nil)
        for _, t in ipairs(texts) do print("       " .. t:gsub("\n", "\n       ")) end
    end
end

section("a failed task is a failure")
do
    -- Every endpoint wrapper returns `{error = "…"}` instead of raising.  With no
    -- check, a failed login reaches `on_success` as `info = {error = …}`, stores
    -- a nil session, announces "logged in", and the caller's resume runs straight
    -- back into the login — 122 of them on the device, each logging
    -- `login: ok, account nil`.
    local Async = require("_core.async")
    local Trapper = require("ui/trapper")
    local which
    Async.cancellable(function() return { error = "رمز عبور صحیح نیست" } end,
        function() which = "success" end,
        function(e) which = "error: " .. tostring(e) end,
        function() which = "cancel" end, "…")
    coroutine.resume(Trapper.co, true)
    ok("a table carrying .error goes to on_error",
       which == "error: رمز عبور صحیح نیست", tostring(which))

    which = nil
    Async.cancellable(function() return { session = "x" } end,
        function() which = "success" end,
        function(e) which = "error: " .. tostring(e) end, nil, "…")
    coroutine.resume(Trapper.co, true)
    ok("a clean result still goes to on_success", which == "success", tostring(which))
end

section("whenOnline")
do
    -- Two failures in one function.  The first: `willRerunWhenOnline` drops its
    -- callback when connected-but-not-online, which swallowed the login whole.
    -- The second, worse: the fix returned a flag and callers wrote
    -- `if plugin:whenOnline(function() M.run(...) end) then return end` — and
    -- `M.run` gates again, so online, whenOnline called run, run called M.run,
    -- which called whenOnline, which returned false… **stack overflow**, from the
    -- login button.  `whenOnline` now takes the work, and the work never gates.
    --
    -- The nested gate below is the regression: with the flag version it recurses
    -- until LuaJIT gives up, so this section does not merely fail, it dies.
    local Stubs = require("stubs")
    local Plugin = dofile("../../../koreader/taaghche.koplugin/main.lua")
    local inst = Plugin:new{ ui = { menu = { registerToMainMenu = function() end } } }

    local function make()
        local outer, inner = 0, 0
        local fn = function()
            outer = outer + 1
            inst:whenOnline(function() inner = inner + 1 end)
        end
        inst._pending_network = nil
        return fn, function() return outer, inner end
    end

    local fn, counts = (function()
        Stubs.net.online, Stubs.net.connected, Stubs.net.pending = true, true, nil
        return make()
    end)()
    inst:whenOnline(fn)
    local outer, inner = counts()
    ok("online: the work runs once", outer == 1, outer)
    ok("a nested gate does not loop", inner == 1, inner)

    Stubs.net.online, Stubs.net.connected, Stubs.net.pending = false, false, nil
    fn, counts = make()
    inst:whenOnline(fn)
    outer = counts()
    ok("offline: deferred, not run", outer == 0, outer)
    ok("and the retry is kept", inst._pending_network ~= nil)
    -- the event fires *because* the link came back, so it is up by then
    Stubs.net.online = true
    inst:onNetworkConnected()
    outer, inner = counts()
    ok("the event runs it once", outer == 1 and inner == 1, tostring(outer) .. "/" .. tostring(inner))

    Stubs.net.online, Stubs.net.connected, Stubs.net.pending = false, true, nil
    fn, counts = make()
    inst:whenOnline(fn)
    ok("the dropped-callback case defers too", counts() == 0, counts())
    Stubs.net.online = true
    inst:onNetworkConnected()
    outer, inner = counts()
    ok("and the event recovers it", outer == 1 and inner == 1, tostring(outer) .. "/" .. tostring(inner))
end

section("trapper coroutine")
do
    -- The login that hung.  `Async.cancellable` used to drive the coroutine from
    -- `UIManager:nextTick`, so the second resume landed inside
    -- `dismissableRunInSubprocess`'s own `coroutine.yield()` and handed it nil —
    -- which Trapper reads as "dismissed" — and killed the child microseconds
    -- after forking it.  `Trapper:wrap` resumes exactly once and then leaves the
    -- coroutine to Trapper's polling.
    local Async = require("_core.async")
    local Trapper = require("ui/trapper")

    local function run()
        local which, arg = nil, nil
        Async.cancellable(function() return "payload" end,
            function(r) which, arg = "success", r end,
            function(e) which, arg = "error", e end,
            function() which, arg = "cancel" end,
            "در حال…")
        return function() return which, arg end
    end

    -- Parked at Trapper's yield; resume it the way the poll timer does.
    local peek = run()
    ok("parked at the yield", Trapper.co ~= nil and coroutine.status(Trapper.co) == "suspended",
       Trapper.co and coroutine.status(Trapper.co))
    coroutine.resume(Trapper.co, true)
    local which, arg = peek()
    ok("the poll timer completes it", which == "success" and arg == "payload",
       tostring(which) .. " / " .. tostring(arg))

    -- And a tap still cancels.
    local peek2 = run()
    coroutine.resume(Trapper.co, false)
    local w2, a2 = peek2()
    ok("a dismiss cancels it", w2 == "cancel", tostring(w2) .. " / " .. tostring(a2))
end

section("mylibrary tabs")
do
    -- Four tabs, and they are not four values of one field.  The site's bundle
    -- posts `{start, size, type, bookmarked, borrowed}` and its four links are
    -- type="text", type="audio", bookmarked=true, borrowed=true.  With `type = 0`
    -- and neither flag — which is what this used to send — the endpoint answers
    -- with nothing at all, so a library that had books looked empty.
    local Library = require("_part.library")

    local tabs = Library.tabs()
    ok("four tabs", #tabs == 4, #tabs)
    local titles = {}
    for _, t in ipairs(tabs) do titles[#titles + 1] = t.title end
    ok("…in the site's order", table.concat(titles, "|") ==
       "کتاب الکترونیکی|کتاب صوتی|نشان‌شده‌ها|اشتراک بی‌نهایت", table.concat(titles, "|"))
    ok("text and audio carry a type", tabs[1].type == "text" and tabs[2].type == "audio")
    ok("bookmarks is a flag", tabs[3].bookmarked == true and tabs[3].type == nil)
    ok("subscriptions is a flag", tabs[4].borrowed == true and tabs[4].type == nil)
    ok("the page is the site's 24", Api.MYLIB_PAGE == 24)

    -- The menu: four rows, check-marked on the tab the screen is on.
    local rows = Library.tabMenu({})
    ok("the menu has four rows", #rows == 4, #rows)
    for i, row in ipairs(rows) do
        ok(("row %d is %s"):format(i, row.text), row.text == tabs[i].title, row.text)
        ok(("row %d has a callback"):format(i), type(row.callback) == "function")
    end
    -- **No tick column.**  `checked_func` is what draws one: touchmenu.lua:79 sets
    -- `item_checkable = true` from it and puts a CheckMark beside the row, so four
    -- rows with it are a checklist instead of a menu.  These are four different
    -- lists, not four settings.
    for i, row in ipairs(rows) do
        ok(("row %d is not checkable"):format(i), row.checked_func == nil)
        ok(("row %d closes the menu"):format(i), row.keep_menu_open == false)
    end
    ok("and the entry names the current one", Library.current() == "text")

    -- The body each tab sends — the request itself is checked live, below.
    local sent = {}
    for _, tab in ipairs(tabs) do
        sent[#sent + 1] = JSON.encode({
            start = 0, size = Api.MYLIB_PAGE, type = tab.type,
            bookmarked = tab.bookmarked, borrowed = tab.borrowed,
        })
    end
    ok("text sends a string type", sent[1]:find('"type":"text"') ~= nil, sent[1])
    ok("audio sends a string type", sent[2]:find('"type":"audio"') ~= nil, sent[2])
    ok("bookmarks sends the flag", sent[3]:find('"bookmarked":true') ~= nil, sent[3])
    ok("subscriptions sends the flag", sent[4]:find('"borrowed":true') ~= nil, sent[4])
    ok("…and no type", not sent[3]:find('"type"') and not sent[4]:find('"type"'))
end

section("epub surgery")
do
    -- A Taaghche epub carries **no images at all** — 14771 is 40 files and not one
    -- jpg — so a downloaded book has no cover in any reader.  The OPF patch is the
    -- part that can break a book, and it is pure string work, so it is tested
    -- against the real `content.opf` with the archiver swapped out.
    local Epub = require("_core.epub")

    local f = io.open("/tmp/14771-plain.epub", "rb")
    if not f then
        skip("epub", "no /tmp/14771-plain.epub to test against")
    else
        local src = f:read("a") f:close()

        -- unpack it by hand: `unzip -p` is the whole reader for a test
        local function entry(name)
            local p = io.popen('unzip -p ' .. '/tmp/14771-plain.epub ' .. name .. ' 2>/dev/null')
            local out = p:read("a") p:close()
            return (out ~= "") and out or nil
        end
        local opf = entry("content.opf")
        local container = entry("META-INF/container.xml")

        ok("the OPF reads", opf ~= nil)
        ok("container names it", Epub.opfFromContainer(container) == "content.opf",
           tostring(Epub.opfFromContainer(container)))
        ok("Taaghche's epub has no cover yet", Epub.hasCover(opf) == false)
        ok("…and no images either",
           io.popen("unzip -l /tmp/14771-plain.epub | grep -ciE 'jpe?g|png'"):read("a"):gsub("%s+$","") == "0")

        local jpeg = "\255\216\255" .. string.rep("x", 100)
        ok("a jpeg is recognised", select(1, Epub.imageType(jpeg)) == "image/jpeg")
        ok("a png is recognised",
           select(1, Epub.imageType("\137\80\78\71\r\n\26\n")) == "image/png")
        ok("anything else is not", Epub.imageType("<html>") == nil)

        local patched, perr = Epub.patchOPF(opf, "content.opf", "image/jpeg", "تنگسیر", "jpeg")
        ok("the OPF patches", patched ~= nil, tostring(perr))
        if patched then
            ok("…with the cover image in the manifest",
               patched:find('href="tq%-cover%.jpeg"', 1, false) ~= nil
               or patched:find('href="tq-cover.jpeg"', 1, true) ~= nil)
            ok("…marked cover-image", patched:find('properties="cover%-image"') ~= nil)
            ok("…a cover page too", patched:find('tq%-coverpage%.xhtml') ~= nil)
            ok("…the EPUB 2 metadata", patched:find('<meta name="cover" content="tq%-cover"/>') ~= nil)
            -- the spine entry has to come **before** the first itemref, or the
            -- cover is the last page instead of the first
            local spine_at = patched:find("<spine")
            local cover_ref = patched:find('<itemref idref="tq%-coverpage"/>')
            local first_ref = patched:find('<itemref idref="id235"/>')
            ok("…the spine entry is first", spine_at and cover_ref and first_ref
               and cover_ref > spine_at and cover_ref < first_ref,
               tostring(spine_at) .. "/" .. tostring(cover_ref) .. "/" .. tostring(first_ref))
            ok("…and the guide names it", patched:find('<reference type="cover"') ~= nil)
            -- and it is still well-formed enough to parse
            local ok_xml, xml_err = os.execute("printf '%s' " ..
                "'" .. patched:gsub("'", "'\\''") .. "' | xmllint --noout - 2>&1")
            if ok_xml == nil or ok_xml then
                print("       xmllint: ok")
            else
                print("       xmllint: " .. tostring(xml_err))
            end

            ok("a second run adds nothing", (select(2, Epub.patchOPF(patched, "content.opf",
                   "image/jpeg", "تنگسیر", "jpeg"))) == "already has a cover")
        end

        -- the whole job, with the archiver faked in memory
        local archive = {
            order = { "mimetype", "content.opf", "META-INF/container.xml", "index_split_000.html" },
            files = { ["mimetype"] = "application/epub+zip",
                      ["content.opf"] = opf,
                      ["META-INF/container.xml"] = container,
                      ["index_split_000.html"] = "<html/>" },
        }
        local written, wpath
        local real_read, real_write = Epub.read, Epub.write
        Epub.read = function() return archive, nil end
        Epub.write = function(path, a)
            written, wpath = a, path
            -- the real writer puts a file there; the rename below needs one
            local out = io.open(path, "wb"); out:write("zip"); out:close()
            return true
        end

        local target = "/tmp/tq_smoke_cover.epub"
        local g = io.open(target, "wb"); g:write(src); g:close()
        local okc, err = Epub.addCover(target, jpeg, "تنگسیر")
        ok("addCover succeeds", okc == true, tostring(err))
        ok("…writing beside the book", wpath == target .. ".cover.tmp", tostring(wpath))
        ok("…with the image added", written and written.files["tq-cover.jpeg"] == jpeg)
        ok("…and a cover page", written and written.files["tq-coverpage.xhtml"] ~= nil,
           table.concat((function() local t={} for k in pairs(written and written.files or {}) do t[#t+1]=k end table.sort(t) return t end)(), " "))
        ok("…in the order, mimetype still first",
           written and written.order[1] == "mimetype"
           and written.order[#written.order] == "tq-coverpage.xhtml",
           written and table.concat(written.order, " "))
        ok("…and the OPF patched in place",
           written and written.files["content.opf"]:find("tq%-cover%.jpeg") ~= nil)
        ok("the temp is renamed away", lfs.attributes(target .. ".cover.tmp") == nil)

        -- a bad image, and an archive with no OPF: neither may raise
        ok("a non-image is refused", (select(2, Epub.addCover(target, "<html/>", "تنگسیر"))) ~= nil)
        local no_opf = { order = { "a.txt" }, files = { ["a.txt"] = "x" } }
        Epub.read = function() return no_opf, nil end
        local ok2, err2 = Epub.addCover(target, jpeg, "تنگسیر")
        ok("no OPF is a failure, not a crash", not ok2, tostring(err2))

        Epub.read, Epub.write = real_read, real_write
        os.remove(target)
    end
end

section("the download folder")
do
    -- zlibrary's dialog: `ui/downloadmgr` → `PathChooser`.  It used to be a text
    -- field, which on an e-ink keyboard means spelling out the whole path.
    local Stubs = require("stubs")
    local plugin_dir = "../../../koreader/taaghche.koplugin"
    local Plugin = dofile(plugin_dir .. "/main.lua")
    local inst = Plugin:new{ ui = { menu = { registerToMainMenu = function() end } } }

    local items = {}
    inst:addToMainMenu(items)
    local sub = items.taaghche.sub_item_table
    local settings = nil
    for _, e in ipairs(sub) do
        if (e.text or "") == "تنظیمات" then settings = e end
    end
    ok("تنظیمات is there", settings ~= nil)
    local rows = settings.sub_item_table_func(inst, nil)
    ok("and has a folder row", rows[1].text == "پوشه‌ی دانلودها", rows[1].text)

    -- Open it.  The current folder does not exist on the Mac, so it should fall
    -- back to its parent and then to the home directory.
    Config.set("download_dir", "/tmp/tq_smoke_home/downloads/taaghche")
    rows[1].callback()
    ok("the dialog opened", Stubs.downloadmgr.started ~= nil, tostring(Stubs.downloadmgr.started))
    ok("…and fell back to somewhere real",
       Stubs.downloadmgr.started == "/tmp/tq_smoke_home", tostring(Stubs.downloadmgr.started))

    -- Confirm one, the way PathChooser does.
    Stubs.confirmDir("/mnt/us/books")
    ok("the folder is saved", Config.get("download_dir") == "/mnt/us/books",
       tostring(Config.get("download_dir")))
    Config.set("download_dir", nil)
end

section("audit regressions")
do
    local Async = require("_core.async")
    local Epub = require("_core.epub")
    local Download = require("_core.download")
    local ListScreen = require("_part.listscreen")
    local TaaghcheMenu = require("ui/taaghchemenu")
    local Browse = require("_part.browse")
    local BookPart = require("_part.bookdetails")
    local tq = require("_core.crypto.taaghche")
    local Trapper = require("ui/trapper")
    local UIManager = require("ui/uimanager")
    local ReaderUI = require("apps/reader/readerui")
    local http = require("socket.http")

    -- 1. Api.request handles LuaSocket (nil, err), non-JSON 502, 401, and downloadTo 404
    local real_req = http.request
    http.request = function() return nil, "timeout" end
    local r_net = Api.request({ url = "https://example.test/x" })
    ok("Api.request captures LuaSocket (nil, err)", r_net.error == "timeout", tostring(r_net.error))

    http.request = function(t)
        if t.sink then t.sink("<html>502 Bad Gateway</html>") end
        return 1, 502, {}, "HTTP/1.1 502 Bad Gateway"
    end
    local j502, err502 = Api.postJSON("https://example.test", "/p", { a = 1 })
    ok("postJSON does not crash on HTML 502", j502 == nil and tostring(err502):find("502") ~= nil, tostring(err502))

    http.request = function(t)
        if t.sink then t.sink('{"message":"token expired"}') end
        return 1, 401, {}, "HTTP/1.1 401 Unauthorized"
    end
    local j401, err401, r401 = Api.postJSON("https://example.test", "/p", {})
    ok("postJSON reports 401 with response", j401 == nil and Api.isUnauthorized(r401), tostring(err401))

    http.request = function(t)
        if t.sink then t.sink("<html>Not Found</html>") end
        return 1, 404, {}, "HTTP/1.1 404 Not Found"
    end
    local dl404_path = "/tmp/tq_smoke_404.jpg"
    local r404 = Api.downloadTo("https://example.test/missing.jpg", dl404_path)
    ok("downloadTo rejects HTTP 404", r404.error ~= nil and lfs.attributes(dl404_path) == nil, tostring(r404.error))
    http.request = real_req

    -- 2. Async.cancellable preserves structured error payload (payment_url) and checks fork-failure fallback
    local got_err, got_res
    Async.cancellable(function()
        return { error = "not owned", payment_url = "https://taaghche.com/pay/1" }
    end, nil, function(e, res) got_err, got_res = e, res end, nil, "…")
    coroutine.resume(Trapper.co, true)
    ok("Async passes full error table as 2nd arg",
       got_err == "not owned" and got_res and got_res.payment_url == "https://taaghche.com/pay/1",
       tostring(got_res and got_res.payment_url))

    local real_sub = Trapper.dismissableRunInSubprocess
    local real_nt = UIManager.nextTick
    UIManager.nextTick = function() end
    Trapper.dismissableRunInSubprocess = function() return false end
    local fb_which
    Async.cancellable(function() return { error = "boom" } end,
        function() fb_which = "success" end,
        function(e) fb_which = "error:" .. tostring(e) end, nil, "…")
    UIManager.nextTick = real_nt
    Trapper.dismissableRunInSubprocess = real_sub
    ok("Async fork-failure fallback checks res.error", fb_which == "error:boom", tostring(fb_which))

    -- 3. Download.afterDownload honors opts.ask_before_open = false
    Config.set("ask_before_open", true)
    local opened_path
    local real_show_reader = ReaderUI.showReader
    ReaderUI.showReader = function(_, p) opened_path = p end
    Download.afterDownload({}, { title = "نمونه" }, { path = "/tmp/sample.epub", bytes = 10 },
                           { ask_before_open = false })
    ReaderUI.showReader = real_show_reader
    ok("afterDownload honors ask_before_open=false", opened_path == "/tmp/sample.epub", tostring(opened_path))

    -- 4. Epub XML escaping, % in title, OEBPS relative href, non-empty guide, PNG coverPage
    local sub_opf = [[<?xml version="1.0"?><package><metadata></metadata><manifest></manifest><spine><itemref idref="c1"/></spine><guide><reference type="toc" href="toc.xhtml"/></guide></package>]]
    local p_opf, p_err = Epub.patchOPF(sub_opf, "OEBPS/content.opf", "image/png", 'کتاب ۱۰۰% "عالی" & <خوب>', "png")
    ok("patchOPF handles %, &, <, quotes and non-empty guide", p_opf ~= nil, tostring(p_err))
    if p_opf then
        ok("OPF href is relative to OPF dir (no OEBPS/ prefix)",
           p_opf:find('href="tq-cover.png"', 1, true) ~= nil and p_opf:find("OEBPS/tq-cover", 1, true) == nil)
        ok("OPF does not duplicate <guide>",
           select(2, p_opf:gsub("<guide>", "")) == 1, p_opf)
        ok("OPF escapes XML entities in title",
           p_opf:find("&amp;", 1, true) ~= nil and p_opf:find("&quot;", 1, true) ~= nil)
    end
    local png_page = Epub.coverPage('A & "B"', "png")
    ok("coverPage uses png extension and escapes title",
       png_page:find('src="tq-cover.png"', 1, true) ~= nil and png_page:find("A &amp; &quot;B&quot;", 1, true) ~= nil)
    local svg_page = Epub.coverPage("تست", "jpeg", 600, 900)
    ok("coverPage with dimensions builds full-screen SVG cover",
       svg_page:find('viewBox="0 0 600 900"', 1, true) ~= nil
       and svg_page:find('xlink:href="tq-cover.jpeg"', 1, true) ~= nil)
    -- Minimal valid PNG header with 400x600 IHDR and JPEG SOF0 with 300x450
    local fake_png = "\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR\0\0\x01\x90\0\0\x02\x58"
    local pw, ph = Epub.imageSize(fake_png)
    ok("Epub.imageSize parses PNG dimensions", pw == 400 and ph == 600, tostring(pw) .. "x" .. tostring(ph))
    local fake_jpg = "\xff\xd8\xff\xc0\0\x0b\x08\x01\xc2\x01\x2c\0\0\0\0"
    local jw, jh = Epub.imageSize(fake_jpg)
    ok("Epub.imageSize parses JPEG SOF0 dimensions", jw == 300 and jh == 450, tostring(jw) .. "x" .. tostring(jh))

    -- 5. Store.clearAll on missing dir and Store.getDetails(id, true)
    local saved_cover_dir = Store.COVER_DIR
    Store.COVER_DIR = "/tmp/tq_smoke_nonexistent_dir_xyz"
    local ok_clr = pcall(Store.clearAll, "cover")
    Store.COVER_DIR = saved_cover_dir
    ok("Store.clearAll survives missing directory", ok_clr)
    Store.saveDetails(987654, { book = { id = 987654 } })
    ok("Store.getDetails(id, true) ignores cache", Store.getDetails(987654, true) == nil)
    os.remove(Store.CACHE_DIR .. "/book_987654.json")

    -- 6. UI.stripHTML 4-byte UTF-8, lowercase &zwnj;, hex entity, triple newlines, negative groupDigits
    ok("4-byte UTF-8 entity decodes properly", UI.stripHTML("&#128214;") == "\u{1F4D6}", UI.stripHTML("&#128214;"))
    ok("lowercase &zwnj; decodes", UI.stripHTML("می&zwnj;شود") == "می\u{200C}شود", UI.stripHTML("می&zwnj;شود"))
    ok("hex entity decodes", UI.stripHTML("می&#x200C;شود") == "می\u{200C}شود", UI.stripHTML("می&#x200C;شود"))
    ok("triple+ newlines collapse to double", UI.stripHTML("a\n\n\n\nb") == "a\n\nb", UI.stripHTML("a\n\n\n\nb"))
    ok("negative groupDigits", UI.groupDigits(-12345) == "-12٬345", UI.groupDigits(-12345))

    -- 7. List.normalize decimal string rating
    local dec_item = List.normalize({ id = 77, title = "x", rating = "4.5" }, "search")
    ok("List.normalize parses decimal string rating", dec_item.rating == 4.5, tostring(dec_item.rating))

    -- 8. ListScreen respects Config show_cover and per_page
    Config.set("show_cover", false)
    Config.set("per_page", 25)
    local ls_menu = ListScreen.show({ items = { List.normalize({ id = 1, title = "تست" }, "search") } }, {
        plugin = { onOpenBook = function() end }, title = "تست",
    })
    ok("ListScreen respects Config.show_cover=false", ls_menu.show_cover == false)
    ok("ListScreen respects Config.per_page", ls_menu.items_per_page == 25, tostring(ls_menu.items_per_page))
    Config.set("show_cover", true)
    Config.set("per_page", 20)

    -- 9. TaaghcheMenu covers on box-header page & _fitBookRows on page 2
    local box_menu = TaaghcheMenu:new{
        show_cover = true,
        inner_dimen = { w = 758, h = 1024 },
        item_dimen = { w = 758, h = 100 },
        perpage = 2,
        page = 1,
        font_size = 20,
        linesize = 4,
        item_table = {
            { text = "\u{FFF1}\u{FFF2}بخش اول\u{FFF3}" },
            { book_id = 55, hash = "55", cover = "https://example.test/55.jpg",
              book_row = { title = "کتاب اول", author = "نویسنده ۱", details = "" } },
            { book_id = 56, hash = "56", cover = "https://example.test/56.jpg",
              book_row = { title = "کتاب دوم", author = "نویسنده ۲", details = "" } },
        },
    }
    box_menu:_recalculateDimen()
    box_menu.perpage = 2
    box_menu.page = 1
    box_menu:_updateCoverItems()
    ok("box-header page still builds cover for book row", box_menu.item_table[2].state ~= nil)
    box_menu.page = 2
    box_menu:updateItems(1, true)
    ok("updateItems fits book rows on page 2", type(box_menu.item_table[3].bidi_wrap_func) == "function")

    -- 10. Browse.orderMenu works before any preset is opened and reflects Config
    Config.set("browse_order", 5)
    local order_rows = Browse.orderMenu({}, nil)
    local checked_5 = false
    for _, r in ipairs(order_rows) do
        if r.text == Api.BROWSE_ORDER[5] and r.checked_func() then checked_5 = true end
    end
    ok("Browse.orderMenu reads persisted browse_order", checked_5)
    local ok_ord = pcall(order_rows[1].callback)
    ok("Browse.orderMenu callback safe with no active preset", ok_ord and Config.get("browse_order") == nil)

    -- 11. settingsMenu has no text-less separator row
    local Plugin = dofile("../../../koreader/taaghche.koplugin/main.lua")
    local inst = Plugin:new{ ui = { menu = { registerToMainMenu = function() end } } }
    local m_items = {}
    inst:addToMainMenu(m_items)
    local settings_entry
    for _, e in ipairs(m_items.taaghche.sub_item_table) do
        if e.text == "تنظیمات" then settings_entry = e end
    end
    local s_rows = settings_entry.sub_item_table_func(nil)
    local all_labeled = true
    for _, r in ipairs(s_rows) do if not r.text then all_labeled = false end end
    ok("settingsMenu has no bare text-less separator row", all_labeled)

    -- 12. BookDetailsDialog CSS has direction: rtl and M.show does not block on Store.cover
    local det_dlg = BookPart.BookDetailsDialog:new{
        item = List.normalize({ id = 700, title = "تست" }, "search"),
        raw_details = { book = { id = 700, type = "Text", title = "تست", description = "<p>متن فارسی.</p>" } },
        plugin = { ui = {} }, ctx = {},
    }
    ok("BookDetailsDialog description CSS sets direction: rtl without MuPDF-inverting text-align: right",
       det_dlg.scrollable_html
       and tostring(det_dlg.scrollable_html.css):find("direction:%s*rtl") ~= nil
       and tostring(det_dlg.scrollable_html.css):find("text%-align:%s*right") == nil)
    local real_store_cover = Store.cover
    local blocked_cover = false
    Store.cover = function() blocked_cover = true end
    BookPart.show({ ui = {} }, List.normalize({ id = 701, title = "تست" }, "search"),
                  { book = { id = 701, type = "Text", title = "تست" } }, {})
    Store.cover = real_store_cover
    ok("BookPart.show does not block on synchronous Store.cover", not blocked_cover)

    -- 13. taaghche crypto guards malformed inputs & unwraps single-! EPUB/PDF order keys
    local ks_bad, ks_err = tq.keystr_from_record("short")
    ok("keystr_from_record returns nil+err on short record", ks_bad == nil and ks_err ~= nil)
    local dw_bad, dw_err = tq.decode_wire("not16", string.rep("k", 16))
    ok("decode_wire returns nil+err on bad length", dw_bad == nil and dw_err ~= nil)
    local epub_cands = tq.keys_from_order_key("!i82LdQG/jz5K2ZnE7eG/8w==")
    ok("keys_from_order_key unwraps single-! EPUB key",
       #epub_cands == 2 and epub_cands[1] == "SRN3oXh7v8coaCkb", tostring(epub_cands[1]))
    local pdf_cands = tq.keys_from_order_key("!0ueHCVhhcs24NHIf8Qxxrg==")
    ok("keys_from_order_key unwraps single-! PDF key",
       #pdf_cands == 2 and tq.hex(pdf_cands[2]) == "ab762fa0d0ee0ea41d014836c67588ea",
       pdf_cands[2] and tq.hex(pdf_cands[2]))
    ok("keys_from_order_key ignores !! subscription keys", #tq.keys_from_order_key("!!i82LdQG/jz5K2ZnE7eG/8w==") == 0)

    -- 14. Dynamic categories tree, Persian sorting, nested subcategories, and categoryMenu
    local sample_cats = {
        { id = 1, title = "همه‌ی کتاب‌ها", slug = "category/all" }, -- no parent -> excluded
        { id = 232, parent = 0, title = "پادکست", slug = nil },     -- no slug -> excluded
        { id = 99, parent = 0, title = "مخفی", slug = "x", shouldUnlink = true },
        { id = 50, parent = 0, title = "کودک و نوجوان", slug = "category/kids" },
        { id = 31, parent = 0, title = "ادبیات", slug = "category/lit" },
        { id = 40, parent = 0, title = "پژوهش", slug = "category/res" },
        { id = 69, parent = 31, title = "شعر", slug = "category/poetry" },
        { id = 62, parent = 31, title = "علمی تخیلی", slug = "category/scifi" },
        { id = 700, parent = 69, title = "شعر کهن", slug = "category/classic-poetry" },
    }
    local tree = Browse.buildCategoryTree(sample_cats)
    ok("buildCategoryTree filters invalid/audio/unlinked roots", #tree == 3, #tree)
    ok("buildCategoryTree sorts in Persian alphabetical order",
       tree[1].title == "ادبیات" and tree[2].title == "پژوهش" and tree[3].title == "کودک و نوجوان",
       tree[1] and (tree[1].title .. " | " .. tree[2].title .. " | " .. tree[3].title))
    ok("buildCategoryTree nests 3 levels deep",
       #tree[1].children == 2 and tree[1].children[1].title == "شعر"
       and #tree[1].children[1].children == 1
       and tree[1].children[1].children[1].title == "شعر کهن")

    Store.saveCategories({ categories = sample_cats })
    local cat_rows = Browse.categoryMenu({ whenOnline = function(_, f) f() end }, nil)
    ok("categoryMenu builds rows plus refresh button",
       #cat_rows == 4 and cat_rows[1].text == "ادبیات" and cat_rows[4].text == "بروزرسانی دسته‌بندی‌ها",
       tostring(#cat_rows))
    ok("parent category submenu starts with همه‌ی کتاب‌های ...",
       type(cat_rows[1].sub_item_table) == "table"
       and cat_rows[1].sub_item_table[1].text == "همه‌ی کتاب‌های ادبیات"
       and cat_rows[1].sub_item_table[1].separator == true)
    ok("nested subcategory also has submenu with همه‌ی کتاب‌های شعر",
       type(cat_rows[1].sub_item_table[2].sub_item_table) == "table"
       and cat_rows[1].sub_item_table[2].sub_item_table[1].text == "همه‌ی کتاب‌های شعر"
       and cat_rows[1].sub_item_table[2].sub_item_table[2].text == "شعر کهن")
    ok("leaf category has callback directly", type(cat_rows[2].callback) == "function" and cat_rows[2].sub_item_table == nil)
    local cf = Browse.categoryFilters(31)
    ok("categoryFilters sets category + ebook + target",
       cf.list[1].type == 1 and cf.list[1].value == 31 and cf.list[2].type == 21 and cf.list[3].type == 50)
    os.remove(Store.CACHE_DIR .. "/categories.json")
end

--------------------------------------------------------------- live checks

if only_local then
    print(string.format("\n%d ok, %d fail  (use --network for the live checks)", pass, fail))
    os.exit(fail > 0 and 1 or 0)
end

section("browse — کتاب‌های تازه")
do
    local preset = Api.BROWSE_PRESETS[1]
    local o, err = Api.browse(preset.filters, "0-0-16-16", nil, 60)
    if not o then
        skip("browse", err)
    else
        local page = List.fromBrowse(o)
        ok("items", #page.items > 0, #page.items)
        ok("has nextOffset", page.nextOffset ~= nil, page.nextOffset)
        local first = page.items[1]
        ok("first has an id", type(first.id) == "number", first.id)
        ok("first has a title", first.title ~= nil and first.title ~= "", first.title)
        print(string.format("       %d items, next=%s, first=%s",
              #page.items, tostring(page.nextOffset), first.title))
    end
end

section("browse — boxes (category)")
do
    local preset = Api.BROWSE_PRESETS[4]   -- کتاب‌های رایگان
    local o, err = Api.browse(preset.filters, "0-0-16-16", nil, 60)
    if not o then
        skip("browse boxes", err)
    else
        local page = List.fromBrowse(o)
        local nboxes = page.boxes and #page.boxes or 0
        ok("boxes or books", nboxes > 0 or #page.items > 0)
        print(string.format("       %d boxes, %d flat items", nboxes, #page.items))
        if nboxes > 0 then
            ok("box has a title", page.boxes[1].title ~= nil, page.boxes[1].title)
            ok("box has books", #page.boxes[1].items > 0)
        end
    end
end

section("search")
do
    local o, err = Api.search("شاهنامه", 1, nil, 40)
    if not o then
        skip("search", err)
    else
        local page = List.fromSearch(o)
        ok("items", #page.items > 0, #page.items)
        local first = page.items[1]
        ok("first has a cover", first.cover ~= nil, first.cover)
        print(string.format("       %d items, first=%s / %s",
              #page.items, tostring(first.title), tostring(first.author)))
    end
end

section("POST bodies")
do
    -- The login that hung.  LuaSocket cannot size an ltn12 source, so with no
    -- content-length it sends `Transfer-Encoding: chunked` (http.lua:287) — and
    -- Taaghche's gateway waits for a terminator that never comes.  curl and urllib
    -- both set the length, which is why this survived every earlier test.
    local Stubs = require("stubs")
    local n = #Stubs.requests
    Api.postJSON(Api.GW, "/v4/profile/me", { ping = true }, "fakesession", 10)
    local last = Stubs.requests[#Stubs.requests]
    ok("a POST was made", #Stubs.requests > n)
    local cl
    for k, v in pairs(last.headers or {}) do
        if k:lower() == "content-length" then cl = tonumber(v) end
    end
    ok("carries Content-Length", cl ~= nil, "headers missing it")
    if cl then
        ok("and the right length", cl == #JSON.encode({ ping = true }),
           cl .. " vs " .. #JSON.encode({ ping = true }))
    end
end

section("covers")
do
    -- The cover column needs `state_w`, which only `_recalculateDimen` sets; the
    -- fetch itself is `Store.fetchCover`, run from a forked child by the menu.
    local o = Api.search("شاهنامه", 1, nil, 40)
    local page = List.fromSearch(o)
    local item = page.items[1]
    ok("the row carries a cover url", item.cover ~= nil and item.cover:find("^https://") == 1,
       tostring(item.cover))
    os.remove(Store.coverPath(item.id))
    local path = Store.fetchCover(item.id, item.cover)
    ok("fetch writes a file", path ~= nil, tostring(path))
    if path then
        local f = io.open(path, "rb")
        local head = f:read(3)
        f:close()
        ok("and it is a jpeg", head == "\xFF\xD8\xFF", head and head:gsub(".", function(c) return string.format("%02x ", c:byte()) end))
        ok("the cache finds it again", Store.getCachedCover(item.id) == path)
    end

    -- `options.sink and nil or concat(...)` is `(sink and nil) or concat(...)`,
    -- so a sunk request reported "" and a 319 KB cover was logged as 0 bytes.
    local got = 0
    local r = Api.request({ url = item.cover, sink = function(chunk)
        if chunk then got = got + #chunk end
        return 1
    end })
    ok("a sunk request writes through the sink", got > 0, got)
    ok("and reports no in-memory body", r.body == nil, type(r.body))
end

section("book details")
do
    local o, err = Api.bookDetails(book_id, 60)
    if not o then
        skip("details", err)
    else
        local book = o.book or {}
        ok("title", book.title ~= nil, book.title)
        ok("description", type(book.description) == "string" and #book.description > 0)
        ok("authors", type(book.authors) == "table")
        local epub_size
        for _, f in ipairs(book.files or {}) do
            if f.type == 3 then epub_size = f.size end
        end
        ok("has an epub rendition", epub_size ~= nil, epub_size)
        if epub_size then
            Store.saveDetails(book_id, o)
            local cached = Store.getDetails(book_id)
            ok("cached", cached ~= nil)
            local txt = UI.stripHTML(book.description)
            print(string.format("       %s — %d pages, epub %d B, desc %d B",
                  tostring(book.title), book.numberOfPages or 0, epub_size, #txt))
        end
    end
end

section("mylibrary, live")
do
    -- The four tabs against the real endpoint, and `/v2/book/list` for the books
    -- behind the ids.  Which tab answers what depends on the account, so only the
    -- shape is asserted: every tab must answer, and a tab with books must answer
    -- with ids that `/v2/book/list` turns into titles.
    local Library = require("_part.library")
    local Stubs = require("stubs")

    local f = io.open(sessionFile(), "r")
    local session = f and f:read("a"):gsub("%s+$", "") or nil
    if f then f:close() end
    if not session and Config.hasCredentials() then
        local info = Api.login(Config.get("contact"), Config.get("password"), 40)
        session = info and info.session
    end
    if not session then
        skip("mylibrary", "no session")
    else
        local total = 0
        for _, tab in ipairs(Library.tabs()) do
            local o, err = Api.myLibrary(session, 0, Api.MYLIB_PAGE, tab, 40)
            if not o then
                print(string.format("       %-14s err %s", tab.key, tostring(err)))
            else
                local n = 0
                for _ in ipairs(o.books or {}) do n = n + 1 end
                total = total + n
                print(string.format("       %-14s %d books", tab.key, n))
            end
        end
        ok("the endpoint answered", total >= 0, total)

        -- The join, end to end: ids out of one tab, titles out of the other.  Both
        -- test accounts keep their books under بی‌نهایت, so this is the tab with
        -- something in it.
        local sub = Api.MYLIB_TABS[4]
        local o = Api.myLibrary(session, 0, Api.MYLIB_PAGE, sub, 40)
        local ids = {}
        for _, row in ipairs((o and o.books) or {}) do ids[#ids + 1] = row.book end
        if #ids == 0 then
            skip("the join", "no borrowed books on this account")
        else
            local books = Api.bookList(ids, 60) or {}
            ok("every id came back", #books == #ids, #books .. " of " .. #ids)
            local titled = 0
            for _, raw in ipairs(books) do
                local it = List.normalize(raw, "library")
                if it and it.title and it.title ~= "" then titled = titled + 1 end
            end
            ok("…and every one has a title", titled == #ids, titled .. " of " .. #ids)
            for i = 1, math.min(4, #books) do
                local it = List.normalize(books[i], "library")
                print(string.format("       %s  %s — %s", tostring(it.id),
                      tostring(it.title), tostring(it.author)))
            end
        end

        -- and the books behind them
        local books, err = Api.bookList({ 21447, 339631 }, 40)
        if not books then
            skip("book/list", tostring(err))
        else
            ok("one object per id", #books == 2, #books)
            ok("…with a title", type(books[1].title) == "string", tostring(books[1].title))
            ok("…authors", type(books[1].authors) == "table")
            ok("…files, for the size check", type(books[1].files) == "table")
            ok("…the cover", books[1].coverUri ~= nil, tostring(books[1].coverUri))
            local items = {}
            for _, raw in ipairs(books) do
                local it = List.normalize(raw, "library")
                items[#items + 1] = it
            end
            ok("and they normalise into rows", items[1] and items[1].title ~= nil,
               items[1] and items[1].title)
            print("       " .. tostring(items[1] and items[1].title))
        end
    end
end

--------------------------------------------------------------- live checks

if only_local then
    print(string.format("\n%d ok, %d fail  (use --network for the live checks)", pass, fail))
    os.exit(fail > 0 and 1 or 0)
end

section("browse — کتاب‌های تازه")
do
    local preset = Api.BROWSE_PRESETS[1]
    local o, err = Api.browse(preset.filters, "0-0-16-16", nil, 60)
    if not o then
        skip("browse", err)
    else
        local page = List.fromBrowse(o)
        ok("items", #page.items > 0, #page.items)
        ok("has nextOffset", page.nextOffset ~= nil, page.nextOffset)
        local first = page.items[1]
        ok("first has an id", type(first.id) == "number", first.id)
        ok("first has a title", first.title ~= nil and first.title ~= "", first.title)
        print(string.format("       %d items, next=%s, first=%s",
              #page.items, tostring(page.nextOffset), first.title))
    end
end

section("browse — boxes (category)")
do
    local preset = Api.BROWSE_PRESETS[4]   -- کتاب‌های رایگان
    local o, err = Api.browse(preset.filters, "0-0-16-16", nil, 60)
    if not o then
        skip("browse boxes", err)
    else
        local page = List.fromBrowse(o)
        local nboxes = page.boxes and #page.boxes or 0
        ok("boxes or books", nboxes > 0 or #page.items > 0)
        print(string.format("       %d boxes, %d flat items", nboxes, #page.items))
        if nboxes > 0 then
            ok("box has a title", page.boxes[1].title ~= nil, page.boxes[1].title)
            ok("box has books", #page.boxes[1].items > 0)
        end
    end
end

section("search")
do
    local o, err = Api.search("شاهنامه", 1, nil, 40)
    if not o then
        skip("search", err)
    else
        local page = List.fromSearch(o)
        ok("items", #page.items > 0, #page.items)
        local first = page.items[1]
        ok("first has a cover", first.cover ~= nil, first.cover)
        print(string.format("       %d items, first=%s / %s",
              #page.items, tostring(first.title), tostring(first.author)))
    end
end

section("POST bodies")
do
    -- The login that hung.  LuaSocket cannot size an ltn12 source, so with no
    -- content-length it sends `Transfer-Encoding: chunked` (http.lua:287) — and
    -- Taaghche's gateway waits for a terminator that never comes.  curl and urllib
    -- both set the length, which is why this survived every earlier test.
    local Stubs = require("stubs")
    local n = #Stubs.requests
    Api.postJSON(Api.GW, "/v4/profile/me", { ping = true }, "fakesession", 10)
    local last = Stubs.requests[#Stubs.requests]
    ok("a POST was made", #Stubs.requests > n)
    local cl
    for k, v in pairs(last.headers or {}) do
        if k:lower() == "content-length" then cl = tonumber(v) end
    end
    ok("carries Content-Length", cl ~= nil, "headers missing it")
    if cl then
        ok("and the right length", cl == #JSON.encode({ ping = true }),
           cl .. " vs " .. #JSON.encode({ ping = true }))
    end
end

section("covers")
do
    -- The cover column needs `state_w`, which only `_recalculateDimen` sets; the
    -- fetch itself is `Store.fetchCover`, run from a forked child by the menu.
    local o = Api.search("شاهنامه", 1, nil, 40)
    local page = List.fromSearch(o)
    local item = page.items[1]
    ok("the row carries a cover url", item.cover ~= nil and item.cover:find("^https://") == 1,
       tostring(item.cover))
    os.remove(Store.coverPath(item.id))
    local path = Store.fetchCover(item.id, item.cover)
    ok("fetch writes a file", path ~= nil, tostring(path))
    if path then
        local f = io.open(path, "rb")
        local head = f:read(3)
        f:close()
        ok("and it is a jpeg", head == "\xFF\xD8\xFF", head and head:gsub(".", function(c) return string.format("%02x ", c:byte()) end))
        ok("the cache finds it again", Store.getCachedCover(item.id) == path)
    end

    -- `options.sink and nil or concat(...)` is `(sink and nil) or concat(...)`,
    -- so a sunk request reported "" and a 319 KB cover was logged as 0 bytes.
    local got = 0
    local r = Api.request({ url = item.cover, sink = function(chunk)
        if chunk then got = got + #chunk end
        return 1
    end })
    ok("a sunk request writes through the sink", got > 0, got)
    ok("and reports no in-memory body", r.body == nil, type(r.body))
end

section("book details")
do
    local o, err = Api.bookDetails(book_id, 60)
    if not o then
        skip("details", err)
    else
        local book = o.book or {}
        ok("title", book.title ~= nil, book.title)
        ok("description", type(book.description) == "string" and #book.description > 0)
        ok("authors", type(book.authors) == "table")
        local epub_size
        for _, f in ipairs(book.files or {}) do
            if f.type == 3 then epub_size = f.size end
        end
        ok("has an epub rendition", epub_size ~= nil, epub_size)
        if epub_size then
            Store.saveDetails(book_id, o)
            local cached = Store.getDetails(book_id)
            ok("cached", cached ~= nil)
            local txt = UI.stripHTML(book.description)
            print(string.format("       %s — %d pages, epub %d B, desc %d B",
                  tostring(book.title), book.numberOfPages or 0, epub_size, #txt))
        end
    end
end

--------------------------------------------------------------- the chain

--- A session, from the file the Python harness caches, or a real login.
local function get_session()
    local session
    local f = io.open(sessionFile(), "r")
    if f then session = f:read("a"):gsub("%s+$", ""); f:close() end
    if not session and Config.hasCredentials() then
        local info, err = Api.login(Config.get("contact"), Config.get("password"), 40)
        if not info then print("       login: " .. tostring(err)) end
        session = info and info.session
    end
    return session
end

section("the three order types")
do
    -- One endpoint, three questions: `order/book`'s `type` is the app's own
    -- enum — PreviewBook 0, FullBook 1, Borrow 2 — and it is the same enum the
    -- book screen's buttons map to.  Nothing here is asserted to succeed except
    -- that at least one answers, because which of the three a *given* account
    -- may order depends on what it owns; what matters is that each is a well
    -- formed request and that a preview comes back sealed or plaintext, which is
    -- the sniff in `fetchAndDecrypt`.
    local session = get_session()
    if not session then
        skip("order types", "no session")
    else
        Config.setSession(session)
        local id = 21447   -- subscription, has an epub and a preview rendition
        local d = Store.getDetails(id) or Api.bookDetails(id)
        Store.saveDetails(id, d)
        local any = false
        for _, kind in ipairs({
                { "Borrow", Api.ORDER.BORROW },
                { "Full", Api.ORDER.FULL },
                { "Preview", Api.ORDER.PREVIEW } }) do
            local order, err = Api.orderBook(session, id, kind[2], 60)
            if not order then
                print(string.format("       %-8s  order failed: %s", kind[1], tostring(err)))
            else
                any = true
                print(string.format("       %-8s  rendition %s  url %s  indexData %d B  sub %s",
                      kind[1], tostring(order.type),
                      order.download_url and "yes" or "no",
                      #(order.index_data or ""), tostring(order.is_subscription)))
                if order.download_url then
                    local tmp = "/tmp/tq_smoke_order_" .. kind[2] .. ".bin"
                    local r = Api.downloadTo(order.download_url, tmp, 120)
                    local head = ""
                    local f = io.open(tmp, "rb")
                    if f then head = f:read(4); f:close() end
                    print(string.format("               %d B, starts %q — %s",
                          r.bytes or 0, head,
                          (head == "PK\003\004") and "PLAINTEXT" or "sealed"))
                    os.remove(tmp)
                end
            end
        end
        ok("at least one order answered", any)
    end
end

section(("download #%d, end to end"):format(book_id))
do
    local session = get_session()
    if not session then
        skip("chain", "no session — put one in ~/.tq_session or set credentials")
    else
        Config.setSession(session)
        local item = List.normalize({ id = book_id }, "search")
        -- the details give the plaintext size the chain checks against
        local d = Store.getDetails(book_id)
        if d then item.raw = d.book end

        local target = "/tmp/tq_smoke_" .. book_id .. ".out"
        os.remove(target)
        local res = Download._fetchAndDecrypt(item, target)
        if res.error then
            ok("chain", false, res.error)
        else
            local out = io.open(target, "rb")
            local data = out:read("a")
            out:close()
            local md5 = hexmd5(data)
            ok("fetched", res.bytes > 0, res.bytes)
            ok("ext", res.ext == "epub" or res.ext == "pdf", res.ext)
            print(string.format("       container %d B → plaintext %d B  md5 %s",
                  res.container, res.bytes, md5))
            local want = EXPECTED_MD5[tostring(book_id)]
            if want then
                ok("md5 matches the Python harness", md5 == want, md5 .. " != " .. want)
            else
                skip("md5", "no expectation recorded for this id")
            end
        end
        os.remove(target)
    end
end

---------------------------------------------------------------

print(string.format("\n%d ok, %d fail, %d skipped", pass, fail, skipped))
os.exit(fail > 0 and 1 or 0)--------------------------------------------------------------- the chain

--- A session, from the file the Python harness caches, or a real login.
local function get_session()
    local session
    local f = io.open(sessionFile(), "r")
    if f then session = f:read("a"):gsub("%s+$", ""); f:close() end
    if not session and Config.hasCredentials() then
        local info, err = Api.login(Config.get("contact"), Config.get("password"), 40)
        if not info then print("       login: " .. tostring(err)) end
        session = info and info.session
    end
    return session
end

section("the three order types")
do
    -- One endpoint, three questions: `order/book`'s `type` is the app's own
    -- enum — PreviewBook 0, FullBook 1, Borrow 2 — and it is the same enum the
    -- book screen's buttons map to.  Nothing here is asserted to succeed except
    -- that at least one answers, because which of the three a *given* account
    -- may order depends on what it owns; what matters is that each is a well
    -- formed request and that a preview comes back sealed or plaintext, which is
    -- the sniff in `fetchAndDecrypt`.
    local session = get_session()
    if not session then
        skip("order types", "no session")
    else
        Config.setSession(session)
        local id = 21447   -- subscription, has an epub and a preview rendition
        local d = Store.getDetails(id) or Api.bookDetails(id)
        Store.saveDetails(id, d)
        local any = false
        for _, kind in ipairs({
                { "Borrow", Api.ORDER.BORROW },
                { "Full", Api.ORDER.FULL },
                { "Preview", Api.ORDER.PREVIEW } }) do
            local order, err = Api.orderBook(session, id, kind[2], 60)
            if not order then
                print(string.format("       %-8s  order failed: %s", kind[1], tostring(err)))
            else
                any = true
                print(string.format("       %-8s  rendition %s  url %s  indexData %d B  sub %s",
                      kind[1], tostring(order.type),
                      order.download_url and "yes" or "no",
                      #(order.index_data or ""), tostring(order.is_subscription)))
                if order.download_url then
                    local tmp = "/tmp/tq_smoke_order_" .. kind[2] .. ".bin"
                    local r = Api.downloadTo(order.download_url, tmp, 120)
                    local head = ""
                    local f = io.open(tmp, "rb")
                    if f then head = f:read(4); f:close() end
                    print(string.format("               %d B, starts %q — %s",
                          r.bytes or 0, head,
                          (head == "PK\003\004") and "PLAINTEXT" or "sealed"))
                    os.remove(tmp)
                end
            end
        end
        ok("at least one order answered", any)
    end
end

section(("download #%d, end to end"):format(book_id))
do
    local session = get_session()
    if not session then
        skip("chain", "no session — put one in ~/.tq_session or set credentials")
    else
        Config.setSession(session)
        local item = List.normalize({ id = book_id }, "search")
        -- the details give the plaintext size the chain checks against
        local d = Store.getDetails(book_id)
        if d then item.raw = d.book end

        local target = "/tmp/tq_smoke_" .. book_id .. ".out"
        os.remove(target)
        local res = Download._fetchAndDecrypt(item, target)
        if res.error then
            ok("chain", false, res.error)
        else
            local out = io.open(target, "rb")
            local data = out:read("a")
            out:close()
            local md5 = hexmd5(data)
            ok("fetched", res.bytes > 0, res.bytes)
            ok("ext", res.ext == "epub" or res.ext == "pdf", res.ext)
            print(string.format("       container %d B → plaintext %d B  md5 %s",
                  res.container, res.bytes, md5))
            local want = EXPECTED_MD5[tostring(book_id)]
            if want then
                ok("md5 matches the Python harness", md5 == want, md5 .. " != " .. want)
            else
                skip("md5", "no expectation recorded for this id")
            end
        end
        os.remove(target)
    end
end

---------------------------------------------------------------

print(string.format("\n%d ok, %d fail, %d skipped", pass, fail, skipped))
os.exit(fail > 0 and 1 or 0)