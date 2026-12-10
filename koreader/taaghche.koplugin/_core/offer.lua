--[[--
What Taaghche offers for **this** book, and what each of those offers costs.

A book page is not one screen of buttons.  It is a different set depending on
what the book is, and the app says so with three different offers:

    دریافت رایگان از بی‌نهایت     subscription — order type 2 (Borrow)
    خرید دائمی کتاب / صوتی        a purchase  — order type 1 (FullBook)
    خواندن / شنیدن نمونه‌ی رایگان  a sample    — order type 0 (PreviewBook)

Those three are not invented here.  The app's order request model, `qg4`,
declares exactly `PreviewBook = 0, FullBook = 1, Borrow = 2`, and `u34.e()`
picks between them from `BookWrapper.isSubscriptionAvailable()`.  So the list
below and `Api.ORDER` are the same enum read from two directions, and a button
here maps to an order type with no translation in between.

Which of the three a book gets comes from the details response:

    subscriptionAvailable   → Borrow.  Also carries the بی‌نهایت sticker.
    price / beforeOffPrice  → FullBook, plus the struck-through price line.
    files[] type 2 or 4     → PreviewBook.  2 is `auto-sample-<id>`, which the
                              app generates; 4 is the preview rendition.  Both
                              were checked against the site's own PDP: the three
                              books with one of them render the «نمونۀ رایگان»
                              button and the one without it does not.

@module taaghche.offer
]]

local Api = require("_core.api")
local UI = require("_core.ui")

local M = {}

local SAMPLE_TYPES = { [2] = true, [4] = true }

function M.isAudio(book)
    return book and (book.type == "Audio" or book.productClass == 2)
end

--- A sample exists when the rendition list carries one.
function M.hasSample(book)
    for _, f in ipairs((book or {}).files or {}) do
        if f.type and SAMPLE_TYPES[f.type] then return true end
    end
    return false
end

--- The sample's own file type, for the size check after the download.
function M.sampleFileType(book)
    for _, f in ipairs((book or {}).files or {}) do
        if f.type and SAMPLE_TYPES[f.type] then return f.type end
    end
    return nil
end

--- The plaintext size of one rendition, by its `files[]` type.
function M.sizeOf(book, file_type)
    for _, f in ipairs((book or {}).files or {}) do
        if f.type == file_type then return f.size end
    end
    return nil
end

--- The rendition the full order comes back as, and its plaintext size.
--@return number|nil file type, number|nil size
function M.fullFile(book)
    local wanted = book and (M.isAudio(book) and 6 or (book.hasEpub and 3 or 1))
    for _, f in ipairs((book or {}).files or {}) do
        if f.type == wanted then return f.type, f.size end
    end
    -- no exact match: the first rendition that is not a sample or a jira build
    for _, f in ipairs((book or {}).files or {}) do
        if not SAMPLE_TYPES[f.type] and f.type ~= 12 then return f.type, f.size end
    end
    return nil
end

--- The plaintext size of the rendition we would download.
function M.fullFileSize(book)
    return select(2, M.fullFile(book))
end

--- «EPUB», «PDF», «EPUB · PDF» or «صوتی» — what the format slot says.
function M.format(book)
    if M.isAudio(book) then return "صوتی" end
    local parts = {}
    if book and book.hasEpub then parts[#parts + 1] = "EPUB" end
    if book and book.hasPdf then parts[#parts + 1] = "PDF" end
    if #parts == 0 then return "کتاب" end
    return table.concat(parts, " · ")
end

--- The purchase line: the old price struck through, the discount, the new one.
-- nil when the book is not on offer at a price.
function M.priceLine(book)
    local price = tonumber(book and book.price)
    local before = tonumber(book and book.beforeOffPrice)
    if not price then return nil end
    if price <= 0 then
        return { price = 0, before = nil, off = nil, free = true }
    end
    if before and before > price then
        return { price = price, before = before, off = book.offText }
    end
    return { price = price }
end

--- The buttons, in the order they are shown.  The first is the primary one: it
--- gets its own full-width row at the top and the key focus, exactly as
--- zlibrary gives Download.
--@return table of { kind, label, order_type, icon }
function M.offers(book)
    book = book or {}
    local offers = {}
    local audio = M.isAudio(book)
    local price = tonumber(book.price) or 0
    local fmt = M.format(book)

    if book.subscriptionAvailable then
        offers[#offers + 1] = {
            kind = "borrow",
            label = "دریافت رایگان از بی‌نهایت",
            order_type = Api.ORDER.BORROW,
            icon = "\u{F019}",
        }
    end

    -- A purchase row even alongside بی‌نهایت: the app shows the price either
    -- way, and a subscription lapses.
    offers[#offers + 1] = {
        kind = "full",
        label = (price > 0)
            and (audio and "خرید دائمی صوتی" or "خرید دائمی کتاب")
            or  (audio and "خرید صوتی" or "خرید کتاب"),
        order_type = Api.ORDER.FULL,
        icon = "\u{F019}",
        format = fmt,
    }

    if M.hasSample(book) then
        offers[#offers + 1] = {
            kind = "preview",
            label = audio and "شنیدن نمونه‌ی رایگان" or "خواندن نمونه‌ی رایگان",
            order_type = Api.ORDER.PREVIEW,
            icon = "\u{F0DA}",
        }
    end

    return offers
end

--- «۲۶۵٬۹۵۰ تومان» — `UI.price` already groups, converts the digits and says
--- «تومان», or «رایگان» for a book with no price.
function M.toman(n)
    return UI.price(n) or ""
end

return M