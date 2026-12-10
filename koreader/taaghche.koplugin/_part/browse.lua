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

local state = { preset = nil, order = nil, next_offset = nil, last = nil }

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
    if not offset then state.next_offset = nil end

    plugin:whenOnline(function()
        M.fetchPage(plugin, key, offset, function(page)
            if page.nextOffset then state.next_offset = page.nextOffset end
            ListScreen.show(page, {
                plugin = plugin,
                title = preset.title,
                fetch = function(next_offset, on_page, on_error)
                    M.fetchPage(plugin, key, next_offset, on_page, on_error)
                end,
                empty_text = ("«%s» خالی است."):format(preset.title),
                on_close = function() M.orderMenu(plugin) end,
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
    Async.cancellable(function()
        return Api.browse(preset.filters, offset or state.next_offset,
                          Config.get("browse_order") or state.order, 60)
    end, function(o)
        local page = List.fromBrowse(o)
        if page.nextOffset then state.next_offset = page.nextOffset end
        logger.dbg("browse:", key, #page.items, "items,",
                   page.boxes and #page.boxes or 0, "boxes")
        on_page(page)
    end, on_error or function(err)
        UI.err("دریافت دسته ناموفق: " .. tostring(err))
    end, nil, "در حال دریافت…")
end

--------------------------------------------------------------- order menu

--- Browse sorting.  Applied to the current preset and re-fetched from page one.
function M.orderMenu(plugin)
    local sub = {}
    for id, label in pairs(Api.BROWSE_ORDER) do
        sub[#sub + 1] = { _id = id, _label = label }
    end
    table.sort(sub, function(a, b) return a._id < b._id end)

    local rows = {}
    rows[#rows + 1] = {
        text = "بدون ترتیب",
        checked_func = function() return state.order == nil end,
        callback = function()
            state.order = nil
            Config.set("browse_order", nil)
            M.run(plugin, state.preset)
        end,
    }
    for _, e in ipairs(sub) do
        rows[#rows + 1] = {
            text = e._label,
            checked_func = function() return state.order == e._id end,
            callback = function()
                state.order = e._id
                Config.set("browse_order", e._id)
                M.run(plugin, state.preset)
            end,
        }
    end
    return rows
end

return M