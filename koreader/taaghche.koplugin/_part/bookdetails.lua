--[[--
The book screen.

A port of `zlibrary.koplugin/zlibrary/bookdetails_*.lua` — the same dialog, the
same geometry, the same cover treatment — with Taaghche's fields and Taaghche's
buttons.  zlibrary splits it over five files that `require` each other back and
forth to hang methods on one class; collapsed into one file here, that
back-referencing disappears and nothing else changes.

**Why a `ButtonDialog` inside an `InputContainer`.**  The content is not a
scrollable page: it is a fixed header (cover beside title, author, metadata,
ISBN) over a section that fills whatever room the buttons leave.  `ButtonDialog`
sizes itself to what it holds, so the trick that keeps the dialog **one height
across every view** is to build the buttons first, measure them, and hand the
remainder to the content (`_contentBudget`).  A view with fewer buttons simply
gets more reading room.  Without that the dialog visibly jumps every time
«توضیحات» is pressed.

**The buttons are the book's, not ours.**  Taaghche's book page offers a
different set per title — subscription, purchase, sample — and `_core.offer`
works that out from the details response.  The order types they map to
(`PreviewBook = 0, FullBook = 1, Borrow = 2`) are the app's own enum, so a
button and the request it sends are the same number.

**The cover is painted out of its own slot** by a few pixels with a drop shadow
under it, which is why `getRefreshRegion` grows upward and `header_widget`
overrides `getSize`.

@module taaghche.part.bookdetails
]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Screen = Device.screen
local Font = require("ui/font")
local Geom = require("ui/geometry")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local Event = require("ui/event")
local util = require("util")

local InputContainer = require("ui/widget/container/inputcontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local CenterContainer = require("ui/widget/container/centercontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local TextWidget = require("ui/widget/textwidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local LineWidget = require("ui/widget/linewidget")
local IconButton = require("ui/widget/iconbutton")
local OverlapGroup = require("ui/widget/overlapgroup")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local ButtonDialog = require("ui/widget/buttondialog")
local ButtonTable = require("ui/widget/buttontable")
local FocusManager = require("ui/widget/focusmanager")
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local GestureRange = require("ui/gesturerange")

local Config = require("_core.config")
local Store = require("_core.store")
local Api = require("_core.api")
local UI = require("_core.ui")
local List = require("_core.list")
local Offer = require("_core.offer")
local Download = require("_core.download")
local Async = require("_core.async")
local logger = require("_core.log")

local M = {}

-- Without a touchscreen these lines are reached by moving focus onto them
-- (_addKeyFocusRows), so they need a focus mark.  The border is there all along
-- and white until focused, so taking focus never shifts the text.
local KEY_FOCUS_BORDER = Device:hasDPad() and Size.border.thick or 0

--------------------------------------------------------------- helpers

local function makeClickable(content_widget, callback)
    if KEY_FOCUS_BORDER > 0 then
        content_widget = FrameContainer:new{
            focusable = true,
            padding = 0, margin = 0,
            bordersize = KEY_FOCUS_BORDER, focus_border_size = KEY_FOCUS_BORDER,
            color = Blitbuffer.COLOR_WHITE, focus_border_color = Blitbuffer.COLOR_BLACK,
            content_widget,
        }
    end
    local container = InputContainer:new{
        ges_events = { TapCustom = { GestureRange:new{ ges = "tap" } } },
        content_widget,
    }
    if content_widget.getRefreshRegion then
        container.getRefreshRegion = function(self)
            return content_widget:getRefreshRegion()
        end
    end
    function container:onTapCustom(_, ges)
        local target_dimen = self.dimen or (self[1] and self[1].dimen)
        local hit_box = (type(self.getRefreshRegion) == "function" and self:getRefreshRegion()) or target_dimen
        if hit_box and hit_box.contains and ges and ges.pos and hit_box:contains(ges.pos) then
            return callback(self, ges)
        end
        return false
    end
    return container
end

--- Rounded corners on the cover: white over the frame's corners, black inside
--- the border arc.  Done by wrapping `paintTo`, because a FrameContainer has no
--- radius that follows an image.
local function applyRoundedCorners(frame_widget, border_size)
    local r = math.floor(Screen:scaleBySize(6))
    if r < 1 then return end
    local r_inner = r - border_size
    local orig_pt = frame_widget.paintTo

    local cut_table = {}
    for j = 0, r - 1 do
        local inner = math.sqrt(r * r - (r - j) * (r - j))
        cut_table[j] = math.ceil(r - inner)
    end
    local border_pixels = {}
    for j = 0, r - 1 do
        border_pixels[j] = {}
        for c = 0, r - 1 do
            local dx, dy = r - c - 0.5, r - j - 0.5
            local dist = math.sqrt(dx * dx + dy * dy)
            border_pixels[j][c] = (dist >= r_inner and dist <= r)
        end
    end
    frame_widget.paintTo = function(self, bb, x, y)
        orig_pt(self, bb, x, y)
        if not (self.dimen and self.dimen.x) then return end
        local tx, ty, tw, th = self.dimen.x, self.dimen.y, self.dimen.w, self.dimen.h
        local wh, blk = Blitbuffer.COLOR_WHITE, Blitbuffer.COLOR_BLACK
        for j = 0, r - 1 do
            local cut = cut_table[j]
            if cut > 0 then
                bb:paintRect(tx, ty + j, cut, 1, wh)
                bb:paintRect(tx + tw - cut, ty + j, cut, 1, wh)
                bb:paintRect(tx, ty + th - 1 - j, cut, 1, wh)
                bb:paintRect(tx + tw - cut, ty + th - 1 - j, cut, 1, wh)
            end
            for c = 0, r - 1 do
                if border_pixels[j][c] then
                    bb:paintRect(tx + c, ty + j, 1, 1, blk)
                    bb:paintRect(tx + tw - 1 - c, ty + j, 1, 1, blk)
                    bb:paintRect(tx + c, ty + th - 1 - j, 1, 1, blk)
                    bb:paintRect(tx + tw - 1 - c, ty + th - 1 - j, 1, 1, blk)
                end
            end
        end
    end
end

--------------------------------------------------------------- the class

local BookDetailsDialog = InputContainer:extend{
    title = nil,
    title_align = "center",
    view_state = "menu",
    _is_closed = nil,
}

BookDetailsDialog._key_focus_rows = nil

function BookDetailsDialog:init()
    self.api_book = self:_rawBook(self.raw_details)
    self.book = self:_sanitizeBookData(self.raw_details or {}, self.item or {})
    self.raw_details = nil
    self._is_closed = nil
    self.full_title = util.htmlEntitiesToUtf8(self.book.title)
    self.full_author = util.htmlEntitiesToUtf8(self.book.author)
    self.show_parent = (self.plugin and self.plugin.ui) or self
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.fonts = {
        title = Font:getFace("cfont", 22),
        author = Font:getFace("cfont", 17),
        meta = Font:getFace("cfont", 15),
        cover = Font:getFace("cfont", 16),
    }
    self:_buildInnerDialog()
end

--------------------------------------------------------------- the record

--- The `book` object out of a details response.
---
--- Kept alongside the flat record below, and not merged into it, because
--- `_core.offer` reads the **API's** field names — `subscriptionAvailable`,
--- `type`, `hasEpub`, `files[]` — and the flat record is a different vocabulary
--- (`subscription`, `audio`, `has_sample`).  Feeding one to the other is silent:
--- every book comes out as «خرید کتاب», because a missing `subscriptionAvailable`
--- is falsy and a missing `type` is not `"Audio"`.  This is why the offer list is
--- handed the raw book and the renderer the flat one.
function BookDetailsDialog:_rawBook(details)
    local d = details or {}
    return (type(d.book) == "table") and d.book or d
end

--- The details response → the flat record this dialog renders.  The list row is
--- the fallback for every field, because a row already carries title, author,
--- publisher, cover and price and the details call can fail.
function BookDetailsDialog:_sanitizeBookData(raw, item)
    item = item or {}
    raw = raw or {}
    local book = raw.book or raw

    local audio = Offer.isAudio(book)
    local author = List.authors(book.authors, 4)
    if author == "" then author = item.author or "" end

    local b = {
        id = book.id or item.id,
        hash = tostring(book.id or item.id),
        title = book.title or item.title or "",
        subtitle = book.subtitle,
        author = author,
        publisher = book.publisher or item.publisher or "",
        description = (type(book.description) == "string") and book.description or "",
        cover = book.coverUri or item.cover,
        pages = tonumber(book.numberOfPages) or item.pages or 0,
        rating = tonumber(book.rating) or item.rating,
        rate_counts = tonumber(book.rateCounts),
        year = book.persianShortDate or book.publishDate,
        isbn = book.ISBN,
        lang = "فارسی",
        audio = audio,
        format = Offer.format(book),
        size = self:_fileSize(book),
        duration = book.sumDurationSeconds,
        price = tonumber(book.price),
        before_off = tonumber(book.beforeOffPrice),
        off_text = book.offText,
        subscription = book.subscriptionAvailable,
        has_sample = Offer.hasSample(book),
        files = book.files,
        corresponding_book_id = book.correspondingBookId,
        corresponding_books = book.correspondingBooks,
    }
    return b
end

--- The plaintext size of the rendition we would download, formatted.
function BookDetailsDialog:_fileSize(book)
    local ftype, size = Offer.fullFile(book)
    if not size then return nil end
    if size >= 1024 * 1024 then
        return UI.faDigits(("%.1f"):format(size / (1024 * 1024))) .. " مگابایت"
    end
    return UI.faDigits(math.floor(size / 1024)) .. " کیلوبایت"
end

--- The metadata lines under the author, in the order they appear.
function BookDetailsDialog:_generateMetaLines()
    local meta_lines = {}
    local book = self.book

    local pub_parts = {}
    if book.publisher ~= "" then pub_parts[#pub_parts + 1] = book.publisher end
    if book.year and tostring(book.year) ~= "0" then
        pub_parts[#pub_parts + 1] = tostring(book.year)
    end
    if #pub_parts > 0 then meta_lines[#meta_lines + 1] = table.concat(pub_parts, " · ") end

    local LRI, RLI, FSI, PDI = "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}"
    local tech = {}
    if book.pages and book.pages ~= 0 then
        tech[#tech + 1] = FSI .. UI.faDigits(book.pages) .. " صفحه" .. PDI
    end
    if type(book.rating) == "number" and book.rating > 0 then
        local counts = book.rate_counts
        tech[#tech + 1] = LRI .. "\u{2605}\u{00A0}" .. UI.faDigits(("%.1f"):format(book.rating))
            .. (counts and counts > 0 and (" (" .. UI.faDigits(counts) .. ")") or "") .. PDI
    end
    if book.audio then
        local d = tonumber(book.duration)
        if d and d > 0 then
            tech[#tech + 1] = LRI .. ("%d:%02d:%02d"):format(math.floor(d / 3600),
                math.floor((d % 3600) / 60), d % 60) .. PDI
        end
    end
    if book.size then tech[#tech + 1] = FSI .. book.size .. PDI end
    if book.format and book.format ~= "" then tech[#tech + 1] = LRI .. book.format .. PDI end
    -- RLI/PDI + per-chunk isolates keep mixed Persian/Latin tokens in clean
    -- RTL order even when KOReader's UI language is LTR (English).
    if #tech > 0 then meta_lines[#meta_lines + 1] = RLI .. table.concat(tech, " · ") .. PDI end

    return meta_lines
end

--------------------------------------------------------------- geometry

function BookDetailsDialog:_calculateDimensions()
    self.border = Size.border.thin
    self.gap = math.floor(Screen:scaleBySize(16))
    self.left_padding = math.floor(Screen:scaleBySize(16))
    self.right_padding = math.floor(Screen:scaleBySize(20))
    -- The dialog fills the screen, so a cover floating above it would be cut off
    -- by the screen edge.
    self.pop_out_offset = 0
    -- This span is taken out of the content budget in _contentBudget, so adding
    -- it cannot change the dialog's overall height.
    self.cover_top_margin = math.floor(Screen:scaleBySize(12))

    self.dlg_w = math.min(Screen:getWidth(), Screen:getHeight())
    self.avail_w = math.floor(self.dlg_w - 2 * (Size.border.window + Size.padding.button)
                              - 2 * (Size.padding.default + Size.margin.default))

    self.cover_max_w = math.floor(Screen:scaleBySize(160))
    -- scaleBySize keys off the SHORTER screen edge, so an uncapped cover is
    -- exactly as tall in landscape as in portrait — about 40% of a short screen.
    -- Together with the button stack that leaves nothing for the text.  Cap
    -- against the real screen height; in portrait this is not binding.
    self.cover_max_h = math.min(math.floor(Screen:scaleBySize(240)),
                                math.floor(Screen:getHeight() * 0.30))
    self.framed_h = self.cover_max_h + 2 * self.border
    self.cover_total_w = self.cover_max_w + 2 * self.border

    self.text_col_w = math.floor(math.max(
        self.avail_w - self.cover_total_w - self.left_padding - self.gap - self.right_padding,
        Screen:scaleBySize(100)))
end

--- How much vertical room the content may use in the current view.
---
--- The dialog has to be the same height in every view, otherwise it visibly
--- jumps when «توضیحات» is pressed.  `ButtonDialog` sizes itself to what it
--- holds, so keeping (content + buttons) constant keeps the whole dialog
--- constant: measure the real button block for this view — the full stack in the
--- menu, a single «بازگشت» row in the others — and hand the remainder over.  A
--- view with fewer buttons gets more reading room, at the same overall size.
function BookDetailsDialog:_contentBudget(buttons)
    local probe = ButtonTable:new{
        buttons = buttons,
        width = self.dlg_w - 2 * Size.border.window - 2 * Size.padding.button,
        show_parent = self,
    }
    local buttons_h = probe:getSize().h
    if type(probe.free) == "function" then probe:free() end

    -- ButtonDialog's own paddings/margins, plus the frame it wraps our content in.
    local chrome_h = 2 * Size.padding.buttontable + 2 * Size.margin.default
                   + 2 * Size.padding.large + 2 * Size.margin.title
                   + Size.line.medium

    local target_h = Screen:getHeight()
    -- The margin above the cover comes out of the same budget, so it shifts the
    -- content down without making the dialog taller.
    return math.max(target_h - buttons_h - chrome_h - (self.cover_top_margin or 0),
                    Screen:scaleBySize(120))
end

function BookDetailsDialog:_buildInnerDialog()
    self:_calculateDimensions()
    -- Buttons first: their height decides how much is left for the content, and
    -- it differs per view.
    local dialog_buttons = self:_buildButtons()
    self._content_h = self:_contentBudget(dialog_buttons)
    local content = self:_buildContent()

    self.inner_dialog = ButtonDialog:new{
        title = self.title,
        title_align = self.title_align,
        buttons = dialog_buttons,
        width = self.dlg_w,
        _added_widgets = { content },
        show_parent = self,
    }
    -- ButtonDialog wraps itself in a MovableContainer, so the dialog can be
    -- dragged by hold-and-pan — across the WHOLE screen, which also puts it in
    -- competition with the description's own swipe-to-scroll.  MovableContainer
    -- has an `unmovable` flag for this but ButtonDialog does not forward it, and
    -- the gestures are registered during init, so clear them here.  The container
    -- itself has to stay: ButtonDialog uses self.movable.dimen for its refresh
    -- region and tap-outside handling.
    if self.inner_dialog.movable then
        self.inner_dialog.movable.unmovable = true
        self.inner_dialog.movable.ges_events = {}
    end
    if Device:hasDPad() then
        self:_addKeyFocusRows()
    end

    local wrapper = self
    self.inner_dialog.onClose = function()
        if wrapper.view_state == "menu" then
            UIManager:close(wrapper)
        else
            wrapper:switchState("menu")
        end
    end
    if self.scrollable_html then
        self.scrollable_html.dialog = self
    end
    self[1] = self.inner_dialog
end

--------------------------------------------------------------- the buttons

--- Taaghche's own set for this book, then the plugin's.
function BookDetailsDialog:_buildButtons()
    local dialog_buttons = {}

    if self.view_state ~= "menu" then
        table.insert(dialog_buttons, {{
            text = "\u{21A9}  بازگشت",
            preselect = true,
            callback = function() self:switchState("menu") end,
        }})
        return dialog_buttons
    end

    local offers = Offer.offers(self.api_book)

    -- The primary offer gets a row of its own at the top and the key focus; the
    -- rest share rows two apiece, which leaves more of the screen for the text.
    for i, offer in ipairs(offers) do
        if i == 1 then
            table.insert(dialog_buttons, {{
                text = offer.icon .. "  " .. offer.label,
                preselect = true,
                callback = function() self:onOfferClick(offer) end,
            }})
        end
    end

    local secondary = {}

    for i = 2, #offers do
        local offer = offers[i]
        table.insert(secondary, {
            text = offer.icon .. "  " .. offer.label,
            callback = function() self:onOfferClick(offer) end,
        })
    end

    -- The same title in the other format: an audio book's page carries the
    -- electronic edition and vice versa, and the app links them.
    local other = self:_otherEdition()
    if other then
        table.insert(secondary, {
            text = "\u{F0EC}  " .. other,
            callback = function()
                UIManager:close(self)
                self.plugin:onOpenBook({
                    id = self.book.corresponding_book_id,
                    title = self.book.title,
                    cover = Api.coverURL(self.book.corresponding_book_id, not self.book.audio),
                }, self.ctx)
            end,
        })
    end

    if self.book.description ~= "" then
        table.insert(secondary, {
            text = "\u{F02D}  توضیحات",
            callback = function() self:switchState("description") end,
        })
    end

    table.insert(secondary, {
        text = "\u{F021}  بروزرسانی",
        callback = function()
            UIManager:close(self)
            self.plugin:onOpenBook(self.item, self.ctx, true)
        end,
    })

    table.insert(secondary, {
        text = "\u{21A9}  بازگشت",
        callback = function() UIManager:close(self) end,
    })

    -- Two per row.  With an odd number, بازگشت ends up alone on the last row.
    for i = 1, #secondary, 2 do
        table.insert(dialog_buttons, { secondary[i], secondary[i + 1] })
    end

    return dialog_buttons
end

--- The linked edition's button label, or nil.
function BookDetailsDialog:_otherEdition()
    if not self.book.corresponding_book_id
            or self.book.corresponding_book_id == 0 then
        return nil
    end
    for _, c in ipairs(self.book.corresponding_books or {}) do
        if type(c.title) == "string" and c.title ~= "" then return c.title end
    end
    return self.book.audio and "نسخهٔ الکترونیکی" or "نسخهٔ صوتی"
end

--- What a button does.  Everything routes through the downloader, with the
--- order type the offer carries; the reply's own `type` still decides the
--- rendition, so a book whose epub is missing simply comes back as a pdf.
function BookDetailsDialog:onOfferClick(offer)
    if not Config.getSession() then
        local resume = function() self:onOfferClick(offer) end
        self.plugin:onNeedLogin(resume)
        return
    end
    -- Which file in `files[]` this order comes back as, so the size check has
    -- something to check against and the progress bar has a total.
    local want_type
    if offer.kind == "preview" then
        want_type = Offer.sampleFileType(self.api_book)
    else
        want_type = select(1, Offer.fullFile(self.api_book))
    end

    UIManager:close(self)
    local dl_item = {
        id = self.book.id,
        title = self.book.title,
        author = self.book.author,
        cover = self.book.cover,
        has_epub = (self.api_book and self.api_book.hasEpub) or (self.item and self.item.has_epub),
        has_pdf = (self.api_book and self.api_book.hasPdf) or (self.item and self.item.has_pdf),
        raw = self.api_book or (self.item and self.item.raw),
    }
    Download.run(self.plugin, dl_item, {
        order_type = offer.order_type,
        files = self.book.files,
        want_type = want_type,
        -- A sample is a few pages, not a book: no "open it?" prompt, and no cover
        -- page in front of it.
        ask_before_open = (offer.kind == "preview") and false or nil,
        no_cover = (offer.kind == "preview") and true or nil,
    })
end

--------------------------------------------------------------- switching views

function BookDetailsDialog:switchState(new_state)
    local orig_dimen = self.inner_dialog and self.inner_dialog.dimen
                        and self.inner_dialog.dimen:copy()
    -- Leaving the button list: note which button had focus, so coming back lands
    -- on it rather than on the first one.
    if self.view_state == "menu" and self.inner_dialog and self.inner_dialog.selected then
        local focused = self.inner_dialog:getFocusItem()
        self._menu_focus = { text = focused and focused.text, y = self.inner_dialog.selected.y }
    end
    self.view_state = new_state
    if self.inner_dialog then
        if type(self.inner_dialog.onCloseWidget) == "function" then
            self.inner_dialog:onCloseWidget()
        end
        if type(self.inner_dialog.free) == "function" then self.inner_dialog:free() end
    end
    self[1] = nil
    self.inner_dialog = nil
    self.scrollable_html = nil
    self.cover_frame = nil
    self:_buildInnerDialog()
    UIManager:setDirty("all", function()
        local current_region = self:getRefreshRegion()
        local refresh_dimen = current_region
        if orig_dimen and type(orig_dimen.combine) == "function" then
            refresh_dimen = orig_dimen:combine(current_region)
        end
        return "ui", refresh_dimen
    end)
end

--- Focus for a reader without a touchscreen.
---
--- The author and ISBN lines act on a tap, and a tap is all they listened for:
--- with keys, focus went from button to button and never reached them.  Put them
--- above the buttons in the focus order, so Up from the first button lands on
--- them; Press sends them a tap like any button.
function BookDetailsDialog:_addKeyFocusRows()
    local dialog = self.inner_dialog
    if not (dialog.layout and dialog.selected) then return end
    local rows = self._key_focus_rows or {}
    for i, widget in ipairs(rows) do
        table.insert(dialog.layout, i, { widget })
    end
    local y = #rows + 1
    local remembered = self.view_state == "menu" and self._menu_focus
    if remembered then
        local found
        for row = #rows + 1, #dialog.layout do
            local widget = dialog.layout[row][1]
            if remembered.text and widget and widget.text == remembered.text then
                found = row
                break
            end
        end
        y = found or math.max(1, math.min(remembered.y, #dialog.layout))
    end
    dialog:moveFocusTo(1, y, FocusManager.FOCUS_ONLY_ON_NT)
end

function BookDetailsDialog:getRefreshRegion()
    local inner = self.inner_dialog or self[1]
    if inner then
        local inner_region = inner.getRefreshRegion and inner:getRefreshRegion() or inner.dimen
        if inner_region then
            local offset = self.pop_out_offset or 0
            local shadow_thickness = math.floor(Screen:scaleBySize(5))
            return Geom:new{
                x = inner_region.x,
                y = math.max(0, inner_region.y - offset),
                w = inner_region.w,
                h = inner_region.h + offset + shadow_thickness,
            }
        end
    end
    return self.dimen
end

function BookDetailsDialog:onCloseWidget()
    self._is_closed = true
    if self.inner_dialog and type(self.inner_dialog.onCloseWidget) == "function" then
        self.inner_dialog:onCloseWidget()
    end
    UIManager:setDirty(self.inner_dialog, function()
        return "flashui", self:getRefreshRegion()
    end)
    -- The list this was opened from may be showing a blank slot for a cover
    -- fetched while the dialog was open.  Next tick, so the dialog is off the
    -- window stack before the list redraws.
    UIManager:nextTick(function()
        UIManager:broadcastEvent(Event:new("TaaghcheCoverCached"))
    end)
end

--------------------------------------------------------------- the cover

function BookDetailsDialog:_buildCoverComponent()
    local id = self.book.id
    local cover_url = self.book.cover
    local cached = id and Store.getCachedCover(id)
    local cover_inner

    if cached and util.fileExists(cached) then
        local fw, fh = Store.fitSize(cached, self.cover_max_w, self.cover_max_h)
        cover_inner = CenterContainer:new{
            dimen = Geom:new{ w = self.cover_max_w, h = self.cover_max_h },
            ImageWidget:new{
                file = cached, width = fw, height = fh,
                scale_factor = nil, file_do_cache = true, alpha = false,
            },
        }
    else
        cover_inner = CenterContainer:new{
            dimen = Geom:new{ w = self.cover_max_w, h = self.cover_max_h },
            TextWidget:new{
                text = "\u{23F3}\n\nجلد",
                face = self.fonts.cover, align = "center",
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            },
        }
        if cover_url and cover_url ~= "" and id then
            -- Fetched in a child: it is a plain file write, and the parent is busy
            -- painting the dialog.  The path comes back by re-reading the cache.
            local dialog = self
            Async.cancellable(
                function() return Store.fetchCover(id, cover_url) end,
                function(path)
                    if dialog._is_closed == true then
                        UIManager:broadcastEvent(Event:new("TaaghcheCoverCached"))
                    elseif UIManager:isWidgetShown(dialog) then
                        dialog:refreshCoverImage(path)
                    end
                end,
                nil, nil, nil)
        end
    end

    local cover_frame = FrameContainer:new{
        radius = Size.radius.default, color = Blitbuffer.COLOR_GRAY_3,
        margin = 0, padding = 0, bordersize = self.border,
        background = Blitbuffer.COLOR_GRAY_D,
        width = self.cover_total_w, height = self.framed_h,
        cover_inner,
    }
    applyRoundedCorners(cover_inner, self.border)
    return cover_frame
end

function BookDetailsDialog:_applyCoverPaintShadow(cover_component)
    local orig_cover_paintTo = cover_component.paintTo
    local offset = self.pop_out_offset
    local shadow_thickness = math.floor(Screen:scaleBySize(5))
    local shadow_color = Blitbuffer.COLOR_GRAY_D
    cover_component.paintTo = function(widget, bb, x, y)
        local target_y = y and (y - offset) or nil
        if widget.dimen and x and target_y then
            local w, h = widget.dimen.w, widget.dimen.h
            bb:paintRect(x + w, target_y + shadow_thickness, shadow_thickness,
                         h - shadow_thickness, shadow_color)
            bb:paintRect(x + shadow_thickness, target_y + h, w, shadow_thickness, shadow_color)
        end
        orig_cover_paintTo(widget, bb, x, target_y)
    end
end

--- The cover, full screen.  Tapping it used to build an `InfoMessage` with
--- `image = path` and took KOReader down:
---
---     imagewidget.lua:297: attempt to call method 'getWidth' (a nil value)
---       infomessage.lua:192: in function 'init'
---       bookdetails.lua: in function 'handleEvent'
---
--- `InfoMessage.image` is **not a path** — it goes straight into
--- `ImageWidget:new{ image = self.image }`, which wants a decoded image object
--- (a blitbuffer, the way filemanagersearch hands it one).  A string renders
--- nothing and `_render` calls `getWidth()` on nil.  KOReader's own comment above
--- that branch says to remove the field; zlibrary therefore does not use it, and
--- shows the cover in `ui/widget/imageviewer` instead — `file = path`, modal, no
--- title bar, no buttons.
---
--- The fetch is async too.  `Store.fetchCover` blocks, and this runs inside a tap
--- handler on the main loop.
function BookDetailsDialog:onCoverClick()
    local id, url = self.book.id, self.book.cover
    if not (id and url and url ~= "") then return end

    local cached = Store.getCachedCover(id)
    if cached then return self:showCover(cached) end

    logger.dbg("book: fetching the cover for the viewer", tostring(id))
    local dialog = self
    Async.cancellable(
        function() return Store.fetchCover(id, url) end,
        function(path)
            if path then
                dialog:showCover(path)
            elseif not dialog._is_closed and UIManager:isWidgetShown(dialog) then
                UI.err("دریافت جلد ناموفق بود.")
            end
        end,
        nil, nil, "در حال دریافت جلد…")
end

function BookDetailsDialog:showCover(path)
    local ImageViewer = require("ui/widget/imageviewer")
    local w, h = Store.coverPixels(path)
    -- If the cover is larger than ~1.5 Mpx, pre-scale to screen size so
    -- ImageViewer's internal ImageWidget never overflows the 8 MiB ImageCache.
    if w and h and (w * h > 1500000) then
        local ok, RenderImage = pcall(require, "ui/renderimage")
        if ok and RenderImage then
            local sw, sh = Store.fitSize(path, Screen:getWidth(), Screen:getHeight())
            local bb = RenderImage:renderImageFile(path, false, sw, sh)
            if bb then
                UIManager:show(ImageViewer:new{
                    image = bb,
                    image_disposable = true,
                    modal = true,
                    with_title_bar = false,
                    buttons_visible = false,
                    scale_factor = 0,
                })
                return
            end
        end
    end
    UIManager:show(ImageViewer:new{
        file = path,
        modal = true,
        with_title_bar = false,
        buttons_visible = false,
        scale_factor = 0,
    })
end

function BookDetailsDialog:refreshCoverImage(new_image_path)
    if not (new_image_path and util.fileExists(new_image_path)) then return end
    if self.cover_frame then
        local fw, fh = Store.fitSize(new_image_path, self.cover_max_w, self.cover_max_h)
        local new_cover = CenterContainer:new{
            dimen = Geom:new{ w = self.cover_max_w, h = self.cover_max_h },
            ImageWidget:new{
                file = new_image_path, width = fw, height = fh,
                scale_factor = nil, file_do_cache = true, alpha = false,
            },
        }
        if self.cover_frame[1] and type(self.cover_frame[1].free) == "function" then
            self.cover_frame[1]:free()
        end
        self.cover_frame[1] = new_cover
        new_cover.parent = self.cover_frame
        applyRoundedCorners(new_cover, self.border)
        UIManager:setDirty(self, "ui")
    end
end

--------------------------------------------------------------- the content

--- Everything above the buttons: the header, then the section that fills what
--- the buttons leave.  Rows that act on a tap register themselves in
--- `_key_focus_rows`, in screen order.
function BookDetailsDialog:_buildContent()
    self._key_focus_rows = {}
    -- Key-only readers have Back and nothing to tap an X with.
    self.close_icon_size = Device:isTouchDevice() and Screen:scaleBySize(24) or nil

    local header_widget = self:_buildHeader(self:_buildTextColumn())

    local content_group = VerticalGroup:new{ not_focusable = true }
    if self.cover_top_margin and self.cover_top_margin > 0 then
        table.insert(content_group, VerticalSpan:new{ width = self.cover_top_margin })
    end
    table.insert(content_group, self:_withCloseButton(header_widget))
    local text_section = self:_buildTextSection()
    if text_section then
        table.insert(content_group, text_section)
    end
    return content_group
end

--- The column beside the cover: title, author, price, metadata, ISBN.
function BookDetailsDialog:_buildTextColumn()
    local vstack = VerticalGroup:new{ align = "left", not_focusable = true }
    table.insert(vstack, self:_buildTitle())

    local author_line = self:_buildAuthorLine()
    if author_line then
        table.insert(vstack, VerticalSpan:new{ width = math.floor(Screen:scaleBySize(8)) })
        table.insert(vstack, author_line)
    end

    local price_line = self:_buildPriceLine()
    if price_line then
        table.insert(vstack, VerticalSpan:new{ width = math.floor(Screen:scaleBySize(8)) })
        table.insert(vstack, price_line)
    end

    local meta_lines = self:_generateMetaLines()
    if #meta_lines > 0 then
        table.insert(vstack, VerticalSpan:new{ width = math.floor(Screen:scaleBySize(10)) })
        for i, line_text in ipairs(meta_lines) do
            table.insert(vstack, TextWidget:new{
                text = line_text, face = self.fonts.meta,
                fgcolor = Blitbuffer.COLOR_GRAY_3, max_width = self.text_col_w,
            })
            if i < #meta_lines then
                table.insert(vstack, VerticalSpan:new{ width = math.floor(Screen:scaleBySize(4)) })
            end
        end
    end

    -- The ISBN sits apart because it is the only line here nobody reads on the
    -- device: it exists to be carried to a desktop, where it identifies an
    -- edition exactly and a title does not.  Tappable, so it can be copied
    -- without transcribing thirteen digits by eye.
    local isbn_line = self:_buildIsbnLine()
    if isbn_line then
        table.insert(vstack, VerticalSpan:new{
            width = math.floor(Screen:scaleBySize(#meta_lines > 0 and 4 or 10)) })
        table.insert(vstack, isbn_line)
    end
    return vstack
end

--- Up to three lines of title, beside the close X when there is one.
function BookDetailsDialog:_buildTitle()
    local title_face = self.fonts.title
    local face_height = title_face.ftsize:getHeightAndAscender()
    local title_max_h = math.floor(face_height * 3.2)
    local title_w = self.text_col_w - (self.close_icon_size or 0)

    local title_widget = TextBoxWidget:new{
        text = self.full_title, face = title_face, bold = true,
        alignment = "left", width = title_w,
    }
    if title_widget:getSize().h <= title_max_h then return title_widget end

    -- A title this long would otherwise never be readable in full anywhere.
    title_widget:free()
    local clickable = makeClickable(TextBoxWidget:new{
        text = self.full_title, face = title_face, bold = true,
        alignment = "left", width = title_w, height = title_max_h,
        height_adjust = true, height_overflow_show_ellipsis = true,
    }, function()
        UIManager:show(InfoMessage:new{ text = self.full_title })
        return true
    end)
    table.insert(self._key_focus_rows, clickable)
    return clickable
end

--- The author, tappable to search for them.  nil when there is none.
function BookDetailsDialog:_buildAuthorLine()
    if self.full_author == "" then return nil end
    -- U+F002 is a search glyph KOReader's symbols.ttf actually carries; the
    -- Material-Design codepoints in U+F0000-F1FFF draw as a box.
    local author_text = "\u{F002} " .. self.full_author
    local author_max_w = math.floor(self.text_col_w - Screen:scaleBySize(25)) - 2 * KEY_FOCUS_BORDER
    local author_widget = TextWidget:new{ text = author_text, face = self.fonts.author }
    if author_widget:getSize().w > author_max_w then
        author_widget:free()
        author_widget = TextBoxWidget:new{
            text = author_text, face = self.fonts.author, alignment = "left",
            width = author_max_w,
            height = math.floor(self.fonts.author.ftsize:getHeightAndAscender() * 3.2),
            height_adjust = true, height_overflow_show_ellipsis = true,
        }
    end
    local group = HorizontalGroup:new{
        author_widget,
        TextWidget:new{ text = " \u{25B8}", face = self.fonts.author },
    }
    local clickable = makeClickable(group, function()
        UIManager:close(self)
        local Search = require("_part.search")
        Search.run(self.plugin, self.full_author)
        return true
    end)
    table.insert(self._key_focus_rows, clickable)
    return clickable
end

--- The price, the way Taaghche prints it: the old figure struck through and the
--- discount beside it, then what it costs.  nil for a book on no offer.
function BookDetailsDialog:_buildPriceLine()
    local line = Offer.priceLine(self.book)
    if not line then return nil end

    if line.free then
        return TextWidget:new{
            text = "رایگان", face = self.fonts.meta,
            fgcolor = Blitbuffer.COLOR_GRAY_3, max_width = self.text_col_w,
        }
    end

    -- The old figure and the discount on one line above the price.  A
    -- TextBoxWidget cannot strike a number through, so the old price is simply
    -- the greyed one, which is what it reads as anyway.
    local parts = {}
    if line.before then
        parts[#parts + 1] = UI.faDigits(UI.groupDigits(line.before))
    end
    if line.off and line.off ~= "" then
        parts[#parts + 1] = line.off
    end

    local row = VerticalGroup:new{ align = "left" }
    if #parts > 0 then
        table.insert(row, TextWidget:new{
            text = table.concat(parts, "  ·  "), face = self.fonts.meta,
            fgcolor = Blitbuffer.COLOR_GRAY_3, max_width = self.text_col_w,
        })
        table.insert(row, VerticalSpan:new{ width = math.floor(Screen:scaleBySize(2)) })
    end
    table.insert(row, TextWidget:new{
        text = "قیمت: " .. Offer.toman(line.price), face = self.fonts.meta,
        fgcolor = Blitbuffer.COLOR_GRAY_3, max_width = self.text_col_w,
    })
    return row
end

--- The cover (tap to fetch it large) beside the text column.  Sets
--- `self._header_h`, which the text section below is sized from.
function BookDetailsDialog:_buildHeader(text_column)
    self.cover_frame = self:_buildCoverComponent()
    self:_applyCoverPaintShadow(self.cover_frame)
    local clickable_cover = makeClickable(self.cover_frame, function()
        self:onCoverClick()
        return true
    end)

    -- The row must be tall enough for whichever column is taller.  The cover used
    -- to decide this on its own, which held while it was always the tallest thing
    -- here — but now that it is capped against a short landscape screen, the
    -- metadata column can outgrow it, and a row sized to the cover alone lets
    -- whatever follows be drawn straight through the text.
    local text_col_h = text_column:getSize().h
    local header_box_h = math.max(self.framed_h, text_col_h)
    local header_widget = LeftContainer:new{
        dimen = Geom:new{ w = self.avail_w, h = header_box_h },
        HorizontalGroup:new{
            align = "center",
            HorizontalSpan:new{ width = self.left_padding },
            clickable_cover,
            HorizontalSpan:new{ width = self.gap },
            text_column,
        },
    }

    local orig_header_getSize = header_widget.getSize
    local offset = self.pop_out_offset
    header_widget.getSize = function(widget)
        local size = orig_header_getSize(widget)
        -- The cover is painted `offset` above its slot, so the slot may end that
        -- much sooner.  The text column is not popped out, though, so never report
        -- less than it actually occupies.
        local popped_h = math.floor(size.h - offset + Screen:scaleBySize(5))
        return Geom:new{ w = size.w, h = math.max(popped_h, text_col_h) }
    end

    self._header_h = header_widget:getSize().h
    return header_widget
end

--- The header with the close X over its top right corner, on a touch screen.
function BookDetailsDialog:_withCloseButton(header_widget)
    if not self.close_icon_size then return header_widget end
    -- The same corner and size as the X on the list screens.  The extra padding
    -- widens the tap zone towards the screen, the same way TitleBar does.
    local close_button = IconButton:new{
        icon = "close",
        width = self.close_icon_size,
        height = self.close_icon_size,
        padding_left = self.close_icon_size,
        padding_bottom = self.close_icon_size,
        show_parent = self,
        callback = function() UIManager:close(self) end,
    }
    close_button.overlap_align = "right"
    return OverlapGroup:new{
        dimen = Geom:new{ w = self.avail_w, h = self._header_h },
        header_widget,
        close_button,
    }
end

--- What fills the rest of the budget under the header.  nil when there is
--- nothing to pad.
function BookDetailsDialog:_buildTextSection()
    -- Is there room at all?  On a short landscape screen the cover and the full
    -- button stack nearly fill the height on their own, and forcing a section in
    -- anyway pushes the dialog past the screen — at which point ButtonDialog
    -- wraps the buttons in a scroll container and the reader fights two nested
    -- scrolling areas.  Then the menu view pads instead and «توضیحات» stays the
    -- way in.  The other views only ever carry one button, so they always have
    -- room.
    local header_h = self._header_h or self.framed_h
    local text_room = (self._content_h or 0) - header_h - Screen:scaleBySize(45)
    local has_room = self.view_state ~= "menu" or text_room >= Screen:scaleBySize(80)
    local has_description = self.book.description ~= ""

    if has_description and has_room then
        -- The menu view shows the description as well, not just the description
        -- view.  That is what keeps the dialog one size: every view fills the
        -- same content budget, and pressing «توضیحات» only trades the button
        -- stack for more reading room rather than resizing the dialog.
        local section = self:_buildHtmlSection("  توضیحات  ", self.book.description)
        -- In the menu view the description is a preview, so tapping it opens the
        -- full view.  ScrollHtmlWidget claims taps for scrolling and only reports
        -- handled when it actually scrolled, so wrapping this in a tap container
        -- would expand only once the preview hit its end; repurpose the widget's
        -- own tap handler instead.
        if self.view_state == "menu" and self.scrollable_html then
            self.scrollable_html.onTapScrollText = function()
                self:switchState("description")
                return true
            end
        end
        return section
    elseif not has_description and has_room then
        -- Say so rather than leaving a blank region, which reads like something
        -- failed to load.
        return self:_buildHtmlSection("  توضیحات  ", "<div>توضیحاتی موجود نیست.</div>")
    end

    -- No room for any text section.  Pad to the budget so the dialog keeps one
    -- size across views, and leave the height to the buttons.
    local pad_h = (self._content_h or 0) - header_h
    if pad_h > 0 then
        return VerticalSpan:new{ width = math.floor(pad_h) }
    end
    return nil
end

function BookDetailsDialog:_buildHtmlSection(divider_text, raw_html)
    local section_group = VerticalGroup:new{ align = "left" }
    -- MuPDF quirk: `direction: rtl` alone aligns right with proper RTL
    -- punctuation, while adding `text-align: right` flips alignment to left.
    local engine_css = [[
        @page { margin: 0; }
        body { margin: 0; padding: 0 12px 0 0; font-family: sans-serif; direction: rtl; line-height: 1.5; }
        p, div { margin: 0; margin-bottom: 0.5em; }
        b, strong, h1, h2, h3, h4, h5, h6 { font-weight: normal; }
        a { text-decoration: none; }
        img, iframe { display: none !important; }
    ]]

    -- Build the divider first so its real height can be measured before sizing
    -- the text area.
    local top_span_h = math.floor(Screen:scaleBySize(15))
    local bottom_span_h = math.floor(Screen:scaleBySize(10))
    local label = TextWidget:new{
        text = divider_text, face = self.fonts.meta, fgcolor = Blitbuffer.COLOR_GRAY_3,
    }
    local text_size = label:getSize()
    local line_h = math.max(1, math.floor(Screen:scaleBySize(1)))
    local left_line_w = math.max(0, math.floor((self.avail_w - text_size.w) / 2))
    local right_line_w = math.max(0, self.avail_w - left_line_w - text_size.w)
    local divider_block_h = top_span_h + math.max(text_size.h, line_h) + bottom_span_h

    -- Fill the budget _contentBudget worked out: whatever is left after the
    -- measured header and this divider.
    local header_h = self._header_h or self.framed_h
    local available_h = (self._content_h or Screen:getHeight()) - header_h - divider_block_h
    -- Guard degenerate geometry only.  Do not clamp up to a large scaled floor:
    -- scaleBySize keys off the SHORTER screen edge, so in landscape such a floor
    -- can exceed the height actually left and push the dialog off-screen.
    local safe_h = math.floor(math.max(available_h, Screen:scaleBySize(120)))

    self.scrollable_html = ScrollHtmlWidget:new{
        html_body = raw_html,
        width = self.avail_w,
        scroll_bar_width = Screen:scaleBySize(2),
        text_scroll_span = Screen:scaleBySize(3),
        css = engine_css,
        height = safe_h,
    }

    table.insert(section_group, VerticalSpan:new{ width = top_span_h })
    table.insert(section_group, HorizontalGroup:new{
        align = "center",
        LineWidget:new{ dimen = Geom:new{ w = left_line_w, h = line_h },
                        background = Blitbuffer.COLOR_GRAY_3, style = "solid" },
        label,
        LineWidget:new{ dimen = Geom:new{ w = right_line_w, h = line_h },
                        background = Blitbuffer.COLOR_GRAY_3, style = "solid" },
    })
    table.insert(section_group, VerticalSpan:new{ width = bottom_span_h })
    table.insert(section_group, FrameContainer:new{ padding = 0, bordersize = 0,
                                                   self.scrollable_html })
    return section_group
end

--- nil when the record carried no ISBN, which is common enough that an
--- «ISBN: N/A» row would be noise on a screen this crowded.
function BookDetailsDialog:_buildIsbnLine()
    if not self.book.isbn then return nil end
    local can_copy = Device:hasClipboard()
    -- U+25B8 is this dialog's own mark for "tapping this does something"; the
    -- author line uses it too.  Omitted without a clipboard, where the tap would
    -- do nothing and the mark would lie.
    local widget = TextWidget:new{
        text = can_copy and ("ISBN " .. self.book.isbn .. " \u{25B8}")
                       or ("ISBN " .. self.book.isbn),
        face = self.fonts.meta,
        fgcolor = Blitbuffer.COLOR_GRAY_3,
        max_width = can_copy and (self.text_col_w - 2 * KEY_FOCUS_BORDER) or self.text_col_w,
    }
    if not can_copy then return widget end
    local self_ref = self
    local clickable = makeClickable(widget, function()
        Device.input.setClipboardText(self_ref.book.isbn)
        UIManager:show(InfoMessage:new{ text = "در کلیپ‌بورد کپی شد." })
        return true
    end)
    table.insert(self._key_focus_rows, clickable)
    return clickable
end

--------------------------------------------------------------- opening

--- Show the dialog now if the details are cached, otherwise fetch first.
--@param ctx table passed through to the download
function M.open(plugin, item, ctx, force)
    ctx = ctx or {}
    if not force then
        local cached = Store.getDetails(item.id)
        if cached then
            return M.show(plugin, item, cached, ctx)
        end
    end

    logger.dbg("book: fetching details", tostring(item.id))
    Async.cancellable(function()
        return Store.details(item.id, true)
    end, function(o)
        M.show(plugin, item, o or {}, ctx)
    end, function(err)
        UI.err("دریافت مشخصات ناموفق: " .. tostring(err))
    end, nil, "در حال دریافت مشخصات…")
end

--- Paint it.  Cover fetching stays asynchronous inside `_buildCoverComponent`
--- so opening the dialog never blocks the UI loop.
function M.show(plugin, item, details, ctx)
    local dialog = BookDetailsDialog:new{
        item = item,
        raw_details = details,
        plugin = plugin,
        ctx = ctx or {},
    }
    UIManager:show(dialog)
    logger.dbg("book: opened", tostring(item.id))
    return dialog
end

--- Test seam: the dialog class, so a test can build it without a network.
M.BookDetailsDialog = BookDetailsDialog

return M