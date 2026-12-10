--[[--
Searching.

One request per page: `/v3/search` answers with everything a row needs — id,
title, cover, authors, publisher, rating, price — so a page of results costs one
call, not one per book.  That is the whole reason the search screen is cheap
enough to feel instant next to browse.

Sort ids come from the response's own `sortOptions`, and the plugin reuses them
rather than hardcoding: 0 مرتبط‌ترین · 1 پرفروش‌ترین · 2 کوتاه‌ترین · 3
ارزان‌ترین · 4 جدیدترین · 5 محبوب‌ترین.

@module taaghche.part.search
]]

local MultiInputDialog = require("ui/widget/multiinputdialog")
local UIManager = require("ui/uimanager")

local Config = require("_core.config")
local Api = require("_core.api")
local List = require("_core.list")
local Async = require("_core.async")
local UI = require("_core.ui")
local ListScreen = require("_part.listscreen")
local logger = require("_core.log")

local M = {}

--- Remembered so the sort picker can preselect and "next page" keeps it.
local state = { term = nil, sort = 0 }

function M.term() return state.term end
function M.sort() return state.sort end

--------------------------------------------------------------- the dialog

function M.dialog(plugin)
    local dialog
    dialog = MultiInputDialog:new{
        title = "جستجو در طاقچه",
        fields = {
            {
                text = state.term or "",
                hint = "عنوان، نویسنده یا موضوع",
                lang = "fa",
                para_direction_rtl = true,
                alignment = "right",
                enter_callback = function()
                    local t = (dialog:getFields()[1] or ""):gsub("^%s+", ""):gsub("%s+$", "")
                    if t == "" then return end
                    state.term = t
                    UIManager:close(dialog)
                    M.run(plugin, t, state.sort)
                end,
            },
        },
        buttons = {
            {
                { text = "بی‌خیال", id = "close",
                  callback = function() UIManager:close(dialog) end },
                { text = "جستجو", is_enter_default = true,
                  callback = function()
                      local t = (dialog:getFields()[1] or ""):gsub("^%s+", ""):gsub("%s+$", "")
                      if t == "" then UI.info("چیزی بنویسید.") return end
                      state.term = t
                      UIManager:close(dialog)
                      M.run(plugin, t, state.sort)
                  end },
            },
        },
        input_face = require("ui/font"):getFace("smallinfofont"),
        width = math.floor(require("device").screen:getWidth() * 0.9),
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
    return dialog
end

--------------------------------------------------------------- fetching

--- Fetch one page and show it.  `offset` is the search API's own nextOffset.
function M.run(plugin, term, sort, offset)
    term = term or state.term
    if not term then return M.dialog(plugin) end
    state.term, state.sort = term, sort or state.sort

    -- Gate and fetch are separate functions: `M.run` gating from inside its own
    -- deferred body is a stack overflow, not a retry.
    plugin:whenOnline(function()
        M.fetchPage(plugin, term, state.sort, offset, function(page)
            ListScreen.show(page, {
                plugin = plugin,
                title = ("«%s»"):format(term),
                -- The list's own paging hook: it calls back with the next
                -- offset and hands over the appended page.
                fetch = function(next_offset, on_page, on_error)
                    M.fetchPage(plugin, term, state.sort, next_offset, on_page, on_error)
                end,
                empty_text = ("چیزی برای «%s» پیدا نشد."):format(term),
                on_close = function() M.dialog(plugin) end,
            })
        end)
    end)
end

--- One request, one page.  Split out of `M.run` so the list screen can call it
--- for a later page without reopening a screen.
function M.fetchPage(plugin, term, sort, offset, on_page, on_error)
    Async.cancellable(function()
        return Api.search(term, sort, offset, 40)
    end, function(o)
        local page = List.fromSearch(o)
        logger.dbg("search:", #page.items, "items for", term)
        on_page(page)
    end, on_error or function(err)
        UI.err("جستجو ناموفق: " .. tostring(err))
    end, nil, "در حال جستجو…")
end

--------------------------------------------------------------- sort menu

--- The picker.  These ids are the search API's own sort order, and the labels
--- are the site's.
function M.sortMenu(plugin, touch_menu)
    local rows = {}
    local ids = {}
    for id in pairs(Api.SEARCH_SORT) do ids[#ids + 1] = id end
    table.sort(ids)
    for _, id in ipairs(ids) do
        rows[#rows + 1] = {
            text = Api.SEARCH_SORT[id],
            checked_func = function() return state.sort == id end,
            callback = function()
                state.sort = id
                if touch_menu then touch_menu:closeCallback() end
                M.run(plugin, state.term, id)
            end,
        }
    end
    return rows
end


return M