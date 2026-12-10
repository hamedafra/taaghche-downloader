--[[--
Browsing: the four preset pages, and the filter that produces any other.

`/v2/everything` is the site's own browse endpoint, and it answers `null` unless
two things are right — see `Api.browse`.  Given that, the four screens the menu
offers are just four filter objects:

    کتاب‌های تازه                {"slug":"landing/کتاب-های-تازه"}
    کتاب‌های الکترونیکی          {"list":[{"type":21,"value":0},{"type":50,"value":0}]}
    بی‌نهایت به پیشنهاد سردبیر   {"list":[{"type":20,"value":7769},{"type":50,"value":2}]}
    کتاب‌های رایگان              {"slug":"category/کتاب-رایگان"}

`slug` pages (landing and category) answer with `boxes[]`; `list` pages answer
with `bookList.books[]`.  Both come out of the same call and `List.fromBrowse`
handles both, so the screen code does not care which it got.

Paging is the API's own `nextOffset` string (`0-0-16-16` → `0-0-32-16`) fed
straight back.  Pages are 16 books, not the configured per-page count — that is
the endpoint's granularity, and the menu paginates over what arrives.

@module taaghche.part.browse
]]

local UIManager = require("ui/uimanager")

local Config = require("_core.config")
local Api = require("_core.api")
local List = require("_core.list")
local Async = require("_core.async")
local UI = require("_core.ui")
local ListScreen = require("_part.listscreen")
local logger = require("_core.log")

local M = {}

local state = { preset = nil }

local function currentOrder()
    return Config.get("browse_order")
end

function M.presets() return Api.BROWSE_PRESETS end

function M.presetByKey(key)
    for _, p in ipairs(Api.BROWSE_PRESETS) do
        if p.key == key then return p end
    end
    return nil
end

--- Run a preset.  `offset` nil starts from the first page.
function M.run(plugin, key, offset)
    local preset = M.presetByKey(key)
    if not preset then
        UI.err("دسته‌ی ناشناخته: " .. tostring(key))
        return
    end
    state.preset = key

    plugin:whenOnline(function()
        M.fetchPage(plugin, key, offset, function(page)
            ListScreen.show(page, {
                plugin = plugin,
                title = preset.title,
                fetch = function(next_offset, on_page, on_error)
                    M.fetchPage(plugin, key, next_offset, on_page, on_error)
                end,
                empty_text = ("«%s» خالی است."):format(preset.title),
            })
        end)
    end)
end

--- One request, one page — also what the list screen calls for a later page.
function M.fetchPage(plugin, key, offset, on_page, on_error)
    local preset = M.presetByKey(key)
    if not preset then
        UI.err("دسته‌ی ناشناخته: " .. tostring(key))
        return
    end
    local order = currentOrder()
    Async.cancellable(function()
        return Api.browse(preset.filters, offset, order, 60)
    end, function(o)
        local page = List.fromBrowse(o)
        logger.dbg("browse:", key, #page.items, "items,",
                   page.boxes and #page.boxes or 0, "boxes")
        on_page(page)
    end, on_error or function(err)
        UI.err("دریافت دسته ناموفق: " .. tostring(err))
    end, nil, "در حال دریافت…")
end

--------------------------------------------------------------- order menu

--- Browse sorting.  Persisted in Config and applied immediately when a preset
--- is already active.
function M.orderMenu(plugin, touch_menu)
    local sub = {}
    for id, label in pairs(Api.BROWSE_ORDER) do
        sub[#sub + 1] = { _id = id, _label = label }
    end
    table.sort(sub, function(a, b) return a._id < b._id end)

    local function apply(order_id, label)
        Config.set("browse_order", order_id)
        if touch_menu and touch_menu.updateItems then touch_menu:updateItems() end
        if state.preset then
            M.run(plugin, state.preset)
        else
            UI.info("ترتیب دسته‌ها: " .. label, 2)
        end
    end

    local rows = {}
    rows[#rows + 1] = {
        text = "بدون ترتیب",
        checked_func = function() return currentOrder() == nil end,
        callback = function() apply(nil, "بدون ترتیب") end,
    }
    for _, e in ipairs(sub) do
        rows[#rows + 1] = {
            text = e._label,
            checked_func = function() return currentOrder() == e._id end,
            callback = function() apply(e._id, e._label) end,
        }
    end
    return rows
end

return M