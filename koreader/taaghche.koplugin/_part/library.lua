--[[--
«کتاب‌های من».

One endpoint, four tabs — and the tabs are **not** four values of one field.  The
site's own bundle posts

    { start, size, type, bookmarked, borrowed }

to `/mybook/PostSslService.svc/v2/GetMyLibrary`, and its four links are:

    کتاب الکترونیکی    type = "text"
    کتاب صوتی          type = "audio"
    نشان‌شده‌ها        bookmarked = true
    اشتراک بی‌نهایت     borrowed  = true

`type` is a **string**.  It used to be sent as the number 0 with neither flag, and
the endpoint answered with nothing at all — a library that had books looked empty.
Verified live: `borrowed` answered 4 books for the test account where the other
three tabs answered 0.

The reply is **ids and a status and nothing else**:

    { books = { { book = 21447, status = "ToBeRead" }, … }, … }

so there is a second call.  It used to be `GET /v2/book/<id>` per book, in one
forked batch — the heavy one, 536 KB each.  `Api.bookList` replaces it:
`POST /v2/book/list` on the *site* base, a bare JSON array of ids, answering the
same full book object for the whole page in one request and needing no session.
Page size is the site's own 24, and a full page is what says there is more.

@module taaghche.part.library
]]

local Config = require("_core.config")
local Api = require("_core.api")
local List = require("_core.list")
local Async = require("_core.async")
local UI = require("_core.ui")
local ListScreen = require("_part.listscreen")
local logger = require("_core.log")

local M = {}

local PAGE = Api.MYLIB_PAGE

--- The tab the screen is on.  Remembered, because the menu's check marks and the
--- paging both need it and there is no other place it lives.  Declared **above**
--- `M.current`, which reads it: a local is visible only from its own line
--- onwards, so one below leaves `current` reading a nil global.
local state = { tab = "text" }

function M.tabs() return Api.MYLIB_TABS end

function M.tabByKey(key)
    for _, t in ipairs(Api.MYLIB_TABS) do
        if t.key == key then return t end
    end
    return nil
end

function M.current() return state.tab end

--- One page of one tab.  Ids, then the books behind them.
--@param tab table one of Api.MYLIB_TABS
--@param start number the GetMyLibrary offset
--@param on_page function(page)
--@param on_error function(err)|nil
function M.fetchPage(plugin, tab, start, on_page, on_error)
    local session = Config.getSession()
    if not session then
        plugin:onNeedLogin(function() M.fetchPage(plugin, tab, start, on_page, on_error) end)
        return
    end

    Async.cancellable(function()
        local o, err = Api.myLibrary(session, start, PAGE, tab, 60)
        if not o then return { error = err } end
        return o
    end, function(o)
        if o.error then
            if on_error then on_error(o.error) else UI.err("کتابخانه: " .. tostring(o.error)) end
            return
        end

        local rows = o.books or {}
        local ids = {}
        for _, row in ipairs(rows) do ids[#ids + 1] = row.book or row.id or row.bookId end
        logger.dbg("library:", tab.key, #ids, "books from", start)

        if #ids == 0 then
            return on_page({ items = {}, hasMore = false })
        end

        -- one request for the whole page, not one per book
        local books, err = Api.bookList(ids, 60)
        if not books then
            if on_error then on_error(err) else UI.err("کتابخانه: " .. tostring(err)) end
            return
        end

        local items = {}
        for i, raw in ipairs(books) do
            local it = List.normalize(raw, "library")
            if it then
                -- the status lives on the library row, not on the book
                local row = rows[i]
                if row and row.status then it.status = row.status end
                items[#items + 1] = it
            end
        end
        on_page({ items = items, hasMore = #ids >= PAGE,
                  nextOffset = (#ids >= PAGE) and (start + PAGE) or nil })
    end, on_error or function(err)
        UI.err("کتابخانه ناموفق: " .. tostring(err))
    end, nil, "در حال دریافت کتابخانه…")
end

--- Load a tab and show it.
function M.run(plugin, key, start)
    local tab = M.tabByKey(key) or Api.MYLIB_TABS[1]
    state.tab = tab.key
    start = start or 0

    plugin:whenOnline(function()
        M.fetchPage(plugin, tab, start, function(page)
            ListScreen.show(page, {
                plugin = plugin,
                title = tab.title,
                fetch = function(next_offset, on_page, on_error)
                    M.fetchPage(plugin, tab, next_offset, on_page, on_error)
                end,
                empty_text = ("«%s» خالی است."):format(tab.title),
            })
        end)
    end)
end

--------------------------------------------------------------- the menu

--- The four tabs, in the site's own order.
---
--- **No `checked_func`.**  It looks like the way to mark the current one, and in a
--- TouchMenu it is: `touchmenu.lua:79` sets `item_checkable = true` from it and
--- draws a `CheckMark` beside the row, reserving a column for the tick.  Four rows
--- with a tick column between them are a checklist, not a menu — and these are not
--- settings that can be on or off, they are four different lists.  The current one
--- is named in the parent entry's `help_text` instead, which costs no column.
function M.tabMenu(plugin)
    local rows = {}
    for _, tab in ipairs(Api.MYLIB_TABS) do
        rows[#rows + 1] = {
            text = tab.title,
            keep_menu_open = false,
            callback = function() M.run(plugin, tab.key) end,
        }
    end
    return rows
end

return M