--[[--
A KOReader Menu with a cover column, built to match zlibrary's row-for-row.

This file is the port of `zlibrary.koplugin/zlibrary/menu.lua`.  Every function
below that shares a name with it does the same arithmetic and the same clamps,
because the request was that the list look *exactly* like zlibrary's — and the
things that make it look that way are not cosmetic:

  * `getCoverItemsPerPage` — how many books fit, derived from the row height
    rather than from a setting.  A cover list wants ~120 px a row; a text list
    wants whatever `items_per_page` says.
  * `_fitFontToBookRows` — one smaller font for the whole list, so a title gets
    two lines instead of being cut off after one.
  * `_fitBookRows` — wraps each row itself and truncates whatever still does not
    fit, title first.  `MenuItem` wraps at one font size and **chops the bottom
    off**, so without this a long title hides the author.
  * `_recalculateDimen` — where `state_w`, the cover column's width, comes from.
  * `_focusedRow` — a redraw in place must not throw a buttonless device back to
    the top of the page.

Covers go in `item.state`, the slot `MenuItem` already renders beside a row, so
there is no custom row widget at all.  The one trap is that `Menu:updateItems`
frees the widgets embedded in the rows while `item.state` lives on `item_table`,
which outlives them: anything left in a state after a redraw is a *freed* widget
KOReader will happily re-embed, and painting it dies with `attempt to index
field '_bb' (a nil value)`.  Rebuilding only the visible page is not enough.  So
**every** state is dropped first, then just this page is rebuilt.

Missing covers are fetched in one forked child after a short debounce, and the
page is redrawn when they land.  Until then the row shows the title's first
letter, which is also what an offline reader gets.

@module taaghche.ui.menu
]]

local Menu = require("ui/widget/menu")
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local ImageWidget = require("ui/widget/imagewidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local RenderText = require("ui/rendertext")
local Geom = require("ui/geometry")
local Size = require("ui/size")
local Font = require("ui/font")
local Screen = require("device").screen
local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")
local util = require("util")

local BookRow = require("_core.book_row")
local Config = require("_core.config")
local Store = require("_core.store")
local Async = require("_core.async")
local logger = require("_core.log")

local M = Menu:extend{
    _is_closed = nil,
    list_per_page = nil,
    show_cover = nil,

    --- The rule under the title bar.  `Menu` forwards `with_bottom_line`,
    --- `bottom_line_color` and `bottom_line_h_padding` straight to its `TitleBar`
    --- (menu.lua:716), and the TitleBar then draws a full-width `LineWidget` of
    --- `Size.line.thick` beneath the title (titlebar.lua:282).  Default black,
    --- which is the "پر رنگ" one: without it the list runs straight from the title
    --- into the first row.
    with_bottom_line = true,
    bottom_line_color = Blitbuffer.COLOR_BLACK,
}

-- `Menu:mergeTitleBarIntoLayout` divides by the title bar's height even when
-- there is none, which crashes a menu built with `no_title = true`.  zlibrary
-- carries the same guard; it costs nothing.
function M:mergeTitleBarIntoLayout()
    if self.no_title then return end
    return Menu.mergeTitleBarIntoLayout(self)
end

--------------------------------------------------------------- covers

--- Punctuation that opens a title.  «» and “ ” and ( should not decide the
--- letter a book is filed under.
local LEADING_PUNCTUATION = {
    ["«"] = true, ["»"] = true, ["《"] = true, ["〈"] = true, ["「"] = true, ["『"] = true,
    ["【"] = true, ["（"] = true, ["“"] = true, ["”"] = true, ["‘"] = true, ["'"] = true,
    ["\""] = true, ["("] = true, [")"] = true, ["["] = true, ["]"] = true,
    ["—"] = true, ["–"] = true, [" "] = true, ["،"] = true, [","] = true, ["°"] = true,
}

--- The first UTF-8 character of a string.
local function first_char(s)
    if type(s) ~= "string" or s == "" then return nil end
    local b = s:byte(1)
    local n = 1
    if b >= 0xF0 then n = 4 elseif b >= 0xE0 then n = 3 elseif b >= 0xC0 then n = 2 end
    if #s < n then return nil end
    return s:sub(1, n)
end

--- The letter a placeholder shows: the title's first real character.
local function coverLetter(item)
    local title = item.book_row and item.book_row.title
    if type(title) ~= "string" then return nil end
    for _, char in ipairs(util.splitToChars(title)) do
        if not LEADING_PUNCTUATION[char] then
            return #char == 1 and char:upper() or char
        end
    end
    return nil
end

--- Build this row's cover widget.  Returns the cache path when one was there,
--- nil for the placeholder.
local function buildCoverUI(item, cover_w, cover_h)
    if not (item and item.book_id) then return nil end

    local path = item._is_cover_loaded or Store.getCachedCover(item.book_id)
    if path then
        item.state = CenterContainer:new{
            dimen = Geom:new{ w = cover_w, h = cover_h },
            ImageWidget:new{
                file = path,
                width = cover_w,
                height = cover_h,
                scale_factor = 0,
                file_do_cache = true,
                alpha = false,
                use_legacy_image_scaling = true,
            },
        }
        return path
    end

    local border = Size.border.thin
    local in_w, in_h = cover_w - 2 * border, cover_h - 2 * border
    local letter = coverLetter(item)
    item.state = FrameContainer:new{
        width = cover_w, height = cover_h,
        bordersize = border, margin = 0, padding = 0,
        CenterContainer:new{
            dimen = Geom:new{ w = in_w, h = in_h },
            TextBoxWidget:new{
                text = letter or "؟",
                -- Sized from the width as well: a tall, narrow slot must still fit a wide glyph.
                face = Font:getFace("cfont",
                    letter and math.floor(math.min(in_w * 0.6, in_h * 0.45))
                          or math.floor(in_h * 0.2)),
                bold = letter ~= nil,
                width = in_w, alignment = "center",
            },
        },
    }
    return nil
end

--- How many rows a cover list fits.  A row is ~120 px of screen units; the
--- clamp is zlibrary's, and so is the fallback when there is no geometry yet.
function M:getCoverItemsPerPage()
    if not self.inner_dimen then return 10 end
    local scale_by_size = Screen:scaleBySize(1000000) / 1000000
    local top_height = (self.title_bar and not self.no_title) and self.title_bar:getHeight() or 0
    local bottom_height = 0
    if self.page_return_arrow and self.page_info_text then
        bottom_height = math.max(self.page_return_arrow:getSize().h,
                                 self.page_info_text:getSize().h) + Size.padding.button
    end
    local available_height = self.inner_dimen.h - top_height - bottom_height
    local items_per_page = math.floor(available_height / scale_by_size / 120)
    return math.max(3, math.min(14, items_per_page))
end

--- Drop every state, rebuild this page, then fetch what is missing.
function M:_updateCoverItems()
    if not (self.show_cover and self.item_table) then return end

    -- 1. every reference, not just this page's — see the module docstring
    for _, item in ipairs(self.item_table) do
        item.state = nil
    end

    if self.items_max_lines then return end

    local perpage = self.perpage
    local current_page = self.page
    if not (perpage and current_page) then return end
    local cover_h, cover_w = self._cached_cover_h, self._cached_cover_w
    if not (cover_h and cover_w) then return end
    local idx_offset = (current_page - 1) * perpage

    -- A page on a box/landing screen can start with a section header row (no
    -- `book_id`), so scan the whole visible page instead of bailing on row 1.
    local first_book_id = nil
    for idx = 1, perpage do
        local item = self.item_table[idx_offset + idx]
        if item and item.book_id then
            first_book_id = first_book_id or item.book_id
            item._is_cover_loaded = buildCoverUI(item, cover_w, cover_h)
        end
    end
    if not first_book_id then return end

    -- 2. a digest of the page, so a redraw in place does not re-fetch
    local digest = tostring(first_book_id) .. "_" .. tostring(perpage) .. "_" .. tostring(current_page)
    if digest == self._last_page_summary then return end

    if not NetworkMgr:isConnected() then
        -- Leave the digest untouched: the first updateItems after the link comes
        -- back still sees the change and schedules this page's covers.
        return
    end
    self._last_page_summary = digest

    -- 3. debounce.  A page of covers arrives as a stream of redraws; fetching on
    -- each one would fork a child per keystroke of scrolling.
    if self._debounce then UIManager:unschedule(self._debounce) self._debounce = nil end
    local menu = self
    self._debounce = function()
        menu._debounce = nil
        if menu._is_closed or menu.page ~= current_page then return end

        local missing, seen = {}, {}
        for idx = 1, perpage do
            local item = menu.item_table[idx_offset + idx]
            if item and item.book_id and not item._is_cover_loaded and item.cover
                    and not seen[item.book_id] then
                missing[#missing + 1] = item
                seen[item.book_id] = true
            end
        end
        if #missing == 0 then return end

        logger.dbg("menu: fetching", #missing, "covers")
        local tasks = {}
        for _, item in ipairs(missing) do
            tasks[#tasks + 1] = function()
                return Store.fetchCover(item.book_id, item.cover)
            end
        end
        -- No loading message: this is background work on a page the reader is
        -- already looking at, and zlibrary runs it the same way.
        Async.cancellableBatch(tasks, function()
            if menu._is_closed or menu.page ~= current_page then return end
            menu:updateItems(nil, true)
        end)
    end
    UIManager:scheduleIn(0.6, self._debounce)
end

--------------------------------------------------------------- row fitting

local function fitToWidth(text, face, max_width, bold)
    if RenderText:getSubTextByWidth(text, face, max_width, true, bold) == text then
        return text
    end
    return RenderText:truncateTextByWidth(text, face, max_width, true, bold)
end

--- With many rows per page the normal font leaves room for two lines, and a
--- title plus an author needs three.  One smaller size for the whole list buys
--- the title a line of its own.
function M:_fitFontToBookRows()
    if not (self.item_table and self.item_dimen and self.font_size) then
        return
    end
    local has_book_row = false
    for _, item in ipairs(self.item_table) do
        if item.book_row then has_book_row = true; break end
    end
    if not has_book_row then return end
    local three_lines = TextBoxWidget:getFontSizeToFitHeight(self.item_dimen.h - 2 * self.linesize, 3)
    if three_lines < self.font_size then
        self.font_size = math.max(three_lines, 12, self.font_size - 8)
    end
end

--- Wrap each row ourselves and truncate what still does not fit.  `MenuItem`
--- wraps at one font size and cuts whatever falls off the bottom, so a long
--- title pushes the author out of sight.  The title gets every line but the
--- last, which stays for the author; when the details line is too long, the
--- author gives way.  Wrapping breaks lines early, hence the 0.9 margins.
function M:_fitBookRows()
    if not (self.item_table and self.item_dimen and self.perpage and self.font_size) then
        return
    end
    local face = Font:getFace("smallinfofont", self.font_size)
    local content_w = self.item_dimen.w - 2 * Size.padding.fullscreen
                      - (self.show_cover and self.state_w or 0)
    local line_h = math.floor((1 + TextBoxWidget.line_height) * face.size + 0.5)
    local lines = math.floor((self.item_dimen.h - 2 * self.linesize) / line_h)
    local first = ((self.page or 1) - 1) * self.perpage + 1

    for idx = first, first + self.perpage - 1 do
        local item = self.item_table[idx]
        local row = item and item.book_row
        if row then
            -- MenuItem replaces every newline with a space, then calls this hook
            -- on the result.  It is the one way to keep the title on its own line.
            item.bidi_wrap_func = item.bidi_wrap_func or function() return item.text end
            local width = content_w
            if item.mandatory then
                local mandatory = TextWidget:new{
                    text = tostring(item.mandatory),
                    face = Font:getFace("infont", self.items_mandatory_font_size or (self.font_size - 4)),
                }
                width = width - mandatory:getSize().w - Size.span.horizontal_default
                mandatory:free()
            end

            -- Recompute only when the geometry that produced the text changed,
            -- or every redraw re-measures the whole page.
            local fit_key = table.concat({ width, lines, self.font_size }, "_")
            if item._book_row_fit ~= fit_key then
                item._book_row_fit = fit_key
                if lines < 2 then
                    item.text = BookRow.format(fitToWidth(row.title, face, width, true))
                else
                    local title = fitToWidth(row.title, face, width * (lines - 1) * 0.9, true)
                    -- Whatever lines a short title leaves over go to the author.
                    local title_w = RenderText:sizeUtf8Text(0, width * lines * 2, face, title, true, true).x
                    local title_lines = math.min(lines - 1, math.max(1, math.ceil(title_w / (width * 0.9))))
                    local second_lines = lines - title_lines
                    local second_w = second_lines > 1 and width * second_lines * 0.9 or width
                    local second_line = fitToWidth(row.details or "", face, width, false)
                    local room = second_w
                        - RenderText:sizeUtf8Text(0, width, face, second_line .. BookRow.SEPARATOR, true, false).x
                        - face.size * 1.5
                    if second_line == "" then
                        second_line = fitToWidth(row.author, face, second_w, false)
                    elseif room > face.size * 3 then
                        second_line = BookRow.secondLine(
                            fitToWidth(row.author, face, room, false), second_line)
                    end
                    item.text = BookRow.format(title, second_line)
                end
            end
        end
    end
end

--- **`state_w` is the whole cover column.**  `MenuItem` computes
--- `state_width = state_indent + (self.state_w or 0)` (menu.lua:161) and `Menu`
--- hands it `state_w = self.state_w` when it builds the rows (menu.lua:1101).
--- Left nil, the ImageWidget is embedded into a **zero-width** slot and the cover
--- is drawn nowhere — the widget is there, cached on disk, and invisible.  That
--- is how it shipped, with an empty `covers/` directory to prove no fetch had run.
function M:_recalculateDimen()
    if not self.list_per_page then
        self.list_per_page = self.show_cover and self:getCoverItemsPerPage()
            or self.items_per_page or Config.get("per_page")
            or G_reader_settings:readSetting("items_per_page") or 10
    end
    if tonumber(self.perpage) ~= self.list_per_page then
        self.items_per_page = self.list_per_page
    end
    Menu._recalculateDimen(self)
    if self.show_cover and self.item_dimen then
        self._cached_cover_h = self.item_dimen.h - 2 * Size.line.medium
        self._cached_cover_w = math.floor(self._cached_cover_h * 2 / 3)
        self.state_w = self._cached_cover_w + 8 * Size.padding.small
    end
    self:_fitFontToBookRows()
    self:_fitBookRows()
end

--------------------------------------------------------------- focus and redraw

--- The row on this page that has focus, or nil when focus is not on a book.
function M:_focusedRow()
    if not (self.layout and self.selected and self.page and self.perpage) then return nil end
    local focused = self:getFocusItem()
    local index = focused and focused.entry and focused.entry.idx
    if not index then return nil end
    if self.items_max_lines then
        for row, page_index in ipairs(self.page_items and self.page_items[self.page] or {}) do
            if page_index == index then return row end
        end
        return nil
    end
    local row = index - (self.page - 1) * self.perpage
    if row >= 1 and row <= self.perpage then return row end
end

--- KOReader's own calls always name the row to focus; a nil comes from us
--- redrawing in place, and Menu would read it as "focus the first row" — on a
--- device without a touchscreen, the top of the page, every time a cover lands.
function M:updateItems(select_number, no_recalculate_dimen)
    if select_number == nil then select_number = self:_focusedRow() end
    self:_fitBookRows()
    if self.show_cover then self:_updateCoverItems() end
    return Menu.updateItems(self, select_number, no_recalculate_dimen)
end

--- A details dialog fetches a cover into the cache.  When it closes — or the
--- fetch lands after it did — redraw this page if a cover it is missing is there
--- now.  Returns nothing, so the event still reaches every other widget.
function M:onTaaghcheCoverCached()
    if self._is_closed or not (self.show_cover and self.item_table and self.perpage and self.page) then
        return
    end
    local idx_offset = (self.page - 1) * self.perpage
    for idx = 1, self.perpage do
        local item = self.item_table[idx_offset + idx]
        if item and item.book_id and not item._is_cover_loaded
                and Store.getCachedCover(item.book_id) then
            self:updateItems(nil, true)
            return
        end
    end
end

function M:onCloseWidget()
    self._last_page_summary = nil
    self._is_closed = true
    self.list_per_page = nil
    if self._debounce then
        UIManager:unschedule(self._debounce)
        self._debounce = nil
    end
    return Menu.onCloseWidget(self)
end

return M