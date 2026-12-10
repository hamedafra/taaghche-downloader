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
local NetworkMgr = require("ui/network/manager")

local Config = require("_core.config")
local Api = require("_core.api")
local Store = require("_core.store")
local List = require("_core.list")
local Async = require("_core.async")
local UI = require("_core.ui")
local ListScreen = require("_part.listscreen")
local logger = require("_core.log")

local M = {}

local state = { active = nil }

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

--- Browse any filters object with a screen title.
local function runFilters(plugin, filters, title, offset)
    plugin:whenOnline(function()
        M.fetchFilters(plugin, filters, title, offset, function(page)
            ListScreen.show(page, {
                plugin = plugin,
                title = title,
                fetch = function(next_offset, on_page, on_error)
                    M.fetchFilters(plugin, filters, title, next_offset, on_page, on_error)
                end,
                empty_text = ("«%s» خالی است."):format(title),
            })
        end)
    end)
end

--- One request, one page — shared by presets and dynamic categories.
function M.fetchFilters(plugin, filters, title, offset, on_page, on_error)
    local order = currentOrder()
    Async.cancellable(function()
        return Api.browse(filters, offset, order, 60)
    end, function(o)
        local page = List.fromBrowse(o)
        logger.dbg("browse:", title, #page.items, "items,",
                   page.boxes and #page.boxes or 0, "boxes")
        on_page(page)
    end, on_error or function(err)
        UI.err("دریافت دسته ناموفق: " .. tostring(err))
    end, nil, "در حال دریافت…")
end

--- Run a preset.  `offset` nil starts from the first page.
function M.run(plugin, key, offset)
    local preset = M.presetByKey(key)
    if not preset then
        UI.err("دسته‌ی ناشناخته: " .. tostring(key))
        return
    end
    state.active = { kind = "preset", key = key }
    runFilters(plugin, preset.filters, preset.title, offset)
end

--- One request, one page — kept for callers referencing presets by key.
function M.fetchPage(plugin, key, offset, on_page, on_error)
    local preset = M.presetByKey(key)
    if not preset then
        UI.err("دسته‌ی ناشناخته: " .. tostring(key))
        return
    end
    M.fetchFilters(plugin, preset.filters, preset.title, offset, on_page, on_error)
end

--- Filters for a dynamic category from `/v2/categories`.
--- Including `bookType = 0` (e-books) and `target = 0` yields a paginated
--- `bookList` instead of a fixed 2-box landing summary.
function M.categoryFilters(cat_id)
    return {
        list = {
            { type = Api.FILTER_TYPE.category, value = cat_id },
            { type = Api.FILTER_TYPE.bookType, value = 0 },
            { type = Api.FILTER_TYPE.target, value = 0 },
        },
    }
end

--- Browse a dynamic category (or subcategory) by its `{ id, title }`.
function M.runCategory(plugin, cat, offset)
    if not (cat and cat.id) then
        UI.err("دسته‌بندی نامعتبر است.")
        return
    end
    state.active = { kind = "category", cat = cat }
    local title = cat.title or ("دسته " .. tostring(cat.id))
    runFilters(plugin, M.categoryFilters(cat.id), title, offset)
end

--------------------------------------------------------------- categories tree

-- Exact Persian alphabetical order (UTF-8 codepoints place پ چ ژ ک گ ی out of order).
local FA_ORDER = {}
do
    local alphabet = {
        "آ", "ا", "أ", "إ", "ب", "پ", "ت", "ث", "ج", "چ", "ح", "خ",
        "د", "ذ", "ر", "ز", "ژ", "س", "ش", "ص", "ض", "ط", "ظ", "ع",
        "غ", "ف", "ق", "ک", "ك", "گ", "ل", "م", "ن", "و", "ؤ", "ه",
        "ة", "ی", "ي", "ئ",
    }
    for i, ch in ipairs(alphabet) do
        FA_ORDER[ch] = string.char(64 + i)
    end
    FA_ORDER["\u{200C}"] = " "   -- treat ZWNJ like space for sorting
end

local function faSortKey(s)
    local out = {}
    local i, n = 1, #s
    while i <= n do
        local b = s:byte(i)
        local len = 1
        if b >= 0xF0 then len = 4 elseif b >= 0xE0 then len = 3 elseif b >= 0xC0 then len = 2 end
        local ch = s:sub(i, i + len - 1)
        out[#out + 1] = FA_ORDER[ch] or ch
        i = i + len
    end
    return table.concat(out)
end

--- Turn Taaghche's flat `categories[]` list into a sorted tree of text/book
--- categories (`parent == 0` at top level, skipping audio-only `slug == nil`
--- entries and `shouldUnlink == true` entries).
function M.buildCategoryTree(raw_categories)
    if type(raw_categories) ~= "table" then return {} end

    local by_parent = {}
    for _, c in ipairs(raw_categories) do
        if type(c) == "table" and c.id and c.title and c.title ~= ""
                and c.slug and c.slug ~= "" and c.shouldUnlink ~= true
                and c.parent ~= nil then
            local p = c.parent
            by_parent[p] = by_parent[p] or {}
            by_parent[p][#by_parent[p] + 1] = c
        end
    end

    local function build(parent_id, seen)
        local list = by_parent[parent_id]
        if not list then return {} end
        local nodes = {}
        for _, c in ipairs(list) do
            if not seen[c.id] then
                seen[c.id] = true
                local kids = build(c.id, seen)
                nodes[#nodes + 1] = {
                    id = c.id,
                    title = c.title,
                    slug = c.slug,
                    children = kids,
                    _sort = faSortKey(c.title),
                }
            end
        end
        table.sort(nodes, function(a, b)
            if a._sort == b._sort then return a.id < b.id end
            return a._sort < b._sort
        end)
        return nodes
    end

    return build(0, {})
end

--- Recursively turn a category tree into KOReader TouchMenu rows.
local function buildMenuNodes(plugin, nodes)
    local rows = {}
    for _, node in ipairs(nodes) do
        if node.children and #node.children > 0 then
            local sub = {}
            sub[#sub + 1] = {
                text = "همه‌ی کتاب‌های " .. node.title,
                keep_menu_open = false,
                separator = true,
                callback = function() M.runCategory(plugin, node) end,
            }
            for _, child_row in ipairs(buildMenuNodes(plugin, node.children)) do
                sub[#sub + 1] = child_row
            end
            rows[#rows + 1] = {
                text = node.title,
                keep_menu_open = false,
                sub_item_table = sub,
            }
        else
            rows[#rows + 1] = {
                text = node.title,
                keep_menu_open = false,
                callback = function() M.runCategory(plugin, node) end,
            }
        end
    end
    return rows
end

--- Dynamic «دسته‌بندی‌ها» submenu, fetched from `/v2/categories` and cached 24h.
function M.categoryMenu(plugin, touch_menu)
    local data = Store.getCategories(false)
    if not data then
        if NetworkMgr:isConnected() then
            data = Store.categories(false)
        else
            data = Store.getCategories(true)
        end
    end

    local tree = M.buildCategoryTree(data and data.categories)
    if #tree == 0 then
        return {
            {
                text = "دریافت دسته‌بندی‌ها",
                keep_menu_open = false,
                callback = function()
                    plugin:whenOnline(function()
                        Async.cancellable(function()
                            local o, err = Store.categories(true)
                            if not o then return { error = err } end
                            return o
                        end, function(o)
                            local t = M.buildCategoryTree(o and o.categories)
                            UI.info(("دسته‌بندی‌ها دریافت شد (%s دسته). دوباره منوی «دسته‌بندی‌ها» را باز کنید.")
                                :format(UI.faDigits(#t)), 4)
                        end, function(err)
                            UI.err("دریافت دسته‌بندی‌ها ناموفق: " .. tostring(err))
                        end, nil, "در حال دریافت دسته‌بندی‌ها…")
                    end)
                end,
            },
        }
    end

    local rows = buildMenuNodes(plugin, tree)
    rows[#rows].separator = true
    rows[#rows + 1] = {
        text = "بروزرسانی دسته‌بندی‌ها",
        keep_menu_open = false,
        callback = function()
            plugin:whenOnline(function()
                Async.cancellable(function()
                    local o, err = Store.categories(true)
                    if not o then return { error = err } end
                    return o
                end, function(o)
                    local t = M.buildCategoryTree(o and o.categories)
                    UI.info(("دسته‌بندی‌ها بروزرسانی شد (%s دسته)."):format(UI.faDigits(#t)), 3)
                end, function(err)
                    UI.err("بروزرسانی دسته‌بندی‌ها ناموفق: " .. tostring(err))
                end, nil, "در حال بروزرسانی دسته‌بندی‌ها…")
            end)
        end,
    }
    return rows
end

--------------------------------------------------------------- order menu

--- Browse sorting.  Persisted in Config and applied immediately when a preset
--- or category is already active.
function M.orderMenu(plugin, touch_menu)
    local sub = {}
    for id, label in pairs(Api.BROWSE_ORDER) do
        sub[#sub + 1] = { _id = id, _label = label }
    end
    table.sort(sub, function(a, b) return a._id < b._id end)

    local function apply(order_id, label)
        Config.set("browse_order", order_id)
        if touch_menu and touch_menu.updateItems then touch_menu:updateItems() end
        if state.active and state.active.kind == "preset" then
            M.run(plugin, state.active.key)
        elseif state.active and state.active.kind == "category" then
            M.runCategory(plugin, state.active.cat)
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