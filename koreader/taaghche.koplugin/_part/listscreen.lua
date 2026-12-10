--[[--
The list screen every source shares: search results, a browse page, the library.

One function turns a `List.from*` page into a TaaghcheMenu.  The sources differ
in *how the next page is fetched*, not in what is on screen, so the screen only
needs a `fetch(offset, on_page)` and does the rest.

**Paging is the menu's, not a row's.**  The first version appended a
«صفحه‌ی بعد ‹» row to the item table, which meant it scrolled away with the rest
of the books and sat *inside* the list rather than under it.  zlibrary does it
the way KOReader does it: it replaces `Menu:onGotoPage` with its own handler,
which sets the page itself and, when the reader has landed on the last page it
has, fetches the next API page and appends to `item_table` —
`plugin_search.lua:180` and `ui_search.lua:405`.  `switchItemTable(…, -1, …)`
then leaves the page alone (`-1` is neither nil nor `>= 0`, so menu.lua:1213
takes neither branch) and redraws with the geometry recomputed, which is what
makes the new rows get fitted.

`browse` pages that answer with `boxes[]` (the landing and category pages) get a
flat list of their books plus a section per box title — the boxes are how the
site groups them, and flattening them without the titles would lose the order.

@module taaghche.part.listscreen
]]

local BookRow = require("_core.book_row")
local TaaghcheMenu = require("ui/taaghchemenu")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen

local Config = require("_core.config")
local UI = require("_core.ui")
local logger = require("_core.log")

local M = {}

local BOLD = BookRow.BOLD_HEADER
local BOLD_END = BookRow.BOLD_END

--- One API item → the menu row shape.  `book_row` and `hash`/`book_id` are what
--- the cover column and `_fitBookRows` read; `keep_menu_open` is what keeps the
--- list where it is when the book screen opens over it.
local function makeItem(item, plugin, ctx)
    local row = BookRow.new(item.title, item.author)
    return {
        text = BookRow.text(row),
        book_row = row,
        book_id = item.id,
        book_data = item,
        hash = tostring(item.id),
        cover = item.cover,
        keep_menu_open = true,
        callback = function()
            plugin:onOpenBook(item, ctx)
        end,
    }
end

--- Append one API page's rows, box headers and all.
local function pushPage(state, page, plugin, ctx)
    local function push(items)
        for _, it in ipairs(items) do
            state.rows[#state.rows + 1] = makeItem(it, plugin, ctx)
        end
    end

    if page.boxes and #page.boxes > 0 then
        local any = false
        for _, box in ipairs(page.boxes) do
            if #box.items > 0 then
                -- A bare `separator = true` row is a text-less bar in a Menu;
                -- `widget/menu.lua` has no separator handling at all, so the
                -- header is bold text instead.
                state.rows[#state.rows + 1] = { text = BOLD .. box.title .. BOLD_END }
                push(box.items)
                any = true
            end
        end
        if not any then push(page.items) end
    else
        push(page.items)
    end
end

--- Test seam: the row builder on its own.
M.makeItem = makeItem
M.pushPage = pushPage

--- Show (or replace) a list screen.
--@param page table { items, boxes?, hasMore, nextOffset }
--@param ctx table { plugin, title, subtitle?, fetch(offset, on_page), empty_text? }
function M.show(page, ctx)
    ctx = ctx or {}
    local plugin = ctx.plugin

    local state = {
        rows = {},
        has_more = page.hasMore == true,
        next = page.nextOffset,
        loading = false,
    }
    pushPage(state, page, plugin, ctx)

    if #state.rows == 0 then
        if ctx.empty then ctx.empty()
        else UI.info(ctx.empty_text or "چیزی پیدا نشد.") end
        return nil
    end

    local show_cover = Config.get("show_cover") ~= false
    local per_page = Config.get("per_page") or 10

    local menu
    menu = TaaghcheMenu:new{
        title = ctx.title or "طاقچه",
        subtitle = ctx.subtitle,
        item_table = state.rows,
        -- zlibrary's own numbers: when covers are on, `_recalculateDimen`
        -- replaces `items_per_page` with `getCoverItemsPerPage()`.  When covers
        -- are off, the user's «کتاب در هر صفحه» setting applies.
        items_per_page = per_page,
        show_captions = true,
        show_cover = show_cover,
        is_popout = false,
        is_borderless = true,
        title_bar_fm_style = true,
        multilines_forced = true,
        multilines_show_more_text = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),

        -- **No `close_callback`, on purpose.**  It is the tempting way to run
        -- something when the list is dismissed, and `Menu` honours it in two
        -- places, not one: `onCloseAllMenus` (menu.lua:1471), where it does mean
        -- "this menu is gone" — and `onMenuSelect` (menu.lua:1375), which runs it
        -- after `onMenuChoice` for **every leaf row** with the menu still on the
        -- stack.  A search results list that reopened the term box from there put
        -- the search box on top of every book you tapped.
        --
        -- Nothing needs it now: the list is pushed over the Taaghche menu it came
        -- from, so closing the results lands there by itself.

        --- **Replaces `Menu:onGotoPage`.**  Every internal caller does
        --- `self:onGotoPage(page)`, which finds this field before the method, so
        --- the whole page-turn path — keys, gestures, the page-number box, the
        --- return arrow — comes through here.  It sets `page` itself because the
        --- method it replaced would have.
        onGotoPage = function(menu_instance, new_page_number)
            menu_instance.prev_itemnumber = nil
            menu_instance.page = new_page_number

            local last_loaded_page = (new_page_number == menu_instance.page_num)
            if last_loaded_page and state.has_more and state.next and not state.loading then
                logger.dbg("list: reached page", new_page_number, "— loading more")
                state.loading = true
                local offset = state.next
                ctx.fetch(offset, function(next_page)
                    state.loading = false
                    if not next_page or not next_page.items
                            or (#next_page.items == 0 and not (next_page.boxes and #next_page.boxes > 0)) then
                        state.has_more = false
                        UI.info("نتیجه‌ی بیشتری پیدا نشد.")
                        menu_instance:updateItems(1, true)
                        return
                    end
                    if next_page.nextOffset then state.next = next_page.nextOffset end
                    state.has_more = next_page.hasMore == true
                    pushPage(state, next_page, plugin, ctx)
                    -- `-1` keeps the page the handler just set; see the docstring.
                    menu_instance:switchItemTable(menu_instance.title, menu_instance.item_table,
                                                  -1, nil, menu_instance.subtitle)
                end, function(err)
                    state.loading = false
                    UI.err("دریافت صفحه‌ی بعد ناموفق: " .. tostring(err))
                    menu_instance:updateItems(1, true)
                end)
                return true
            end

            menu_instance:updateItems(1, true)
            return true
        end,
    }

    UIManager:show(menu)
    M.current = menu
    return menu
end

return M