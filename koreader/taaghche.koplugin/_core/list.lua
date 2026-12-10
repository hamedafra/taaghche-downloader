--[[--
API rows → the one item shape the rest of the plugin uses.

Search, browse and the library all answer with a different envelope but nearly
the same book fields, and the menu, the details dialog and the downloader all
want the same thing out of them.  This is the only place that knows the
difference.

    search   tabItems.items[]            already complete — no second call
    browse   bookList.books[] or boxes[].bookData.books[]
    library  books[] = {book = <id>, status = "ToBeRead"}   ids only

A library row is just an id, so the caller fills the title from the details
cache; that is why `normalize` tolerates a raw row with nothing but an id.

`authors[].type` is 1 نویسنده, 2 مترجم, 3 ویراستار, 4 گوینده — a list of ten
names is not a subtitle, so a row shows at most three and says «+n».

@module taaghche.list
]]

local UI = require("_core.ui")

local M = {}

local SEPARATOR = " · "
local BOLD_OPEN, BOLD_CLOSE = "\u{FFF1}\u{FFF2}", "\u{FFF3}"
local MAX_AUTHORS = 3

local AUTHOR_ROLE = { [2] = "مترجم", [3] = "ویراستار", [4] = "گوینده" }

--- Join authors, tagging the non-author roles.
function M.authors(authors, limit)
    if type(authors) ~= "table" then return "" end
    limit = limit or MAX_AUTHORS
    local out = {}
    for i, a in ipairs(authors) do
        if i > limit then
            out[#out + 1] = string.format("+%d", #authors - limit)
            break
        end
        local name = ((a.firstName or "") .. " " .. (a.lastName or "")):gsub("%s+", " ")
        name = name:gsub("^ ", ""):gsub(" $", "")
        local role = AUTHOR_ROLE[a.type]
        if name ~= "" then out[#out + 1] = role and (name .. " (" .. role .. ")") or name end
    end
    return table.concat(out, SEPARATOR)
end

local function num_or_nil(v)
    if type(v) == "number" then return v end
    if type(v) == "string" and (v:match("^%-?%d+$") or v:match("^%-?%d+%.%d+$")) then
        return tonumber(v)
    end
    return nil
end

--- One API book row → an item.  `kind` is "search", "browse" or "library".
function M.normalize(raw, kind)
    if type(raw) ~= "table" then return nil end
    -- a library row carries the id under `book`
    local id = raw.id or raw.bookId or raw.book
    if not id then return nil end

    local audio = (raw.type == "Audio") or (raw.bookType == "Audio")
    local cover = raw.coverUri
    if not cover and id then
        cover = require("_core.api").coverURL(id, audio)
    end

    local item = {
        id = id,
        kind = kind or "search",
        title = raw.title or raw.name or ("کتاب " .. tostring(id)),
        subtitle = raw.subtitle,
        author = M.authors(raw.authors),
        authors = raw.authors,
        publisher = raw.publisher,
        cover = cover,
        price = num_or_nil(raw.price),
        rating = num_or_nil(raw.rating),
        rate_counts = num_or_nil(raw.rateCounts),
        pages = num_or_nil(raw.numberOfPages),
        subscription = raw.subscriptionAvailable,
        has_epub = raw.hasEpub,
        has_pdf = raw.hasPdf,
        audio = audio,
        status = raw.status,
        raw = raw,
    }
    return item
end

--------------------------------------------------------------- text

--- Two lines: the title in bold, then the author.
--
-- Nothing else.  The first version also printed publisher · price · page count,
-- which is a paragraph on a 6-inch screen and pushed the title to two lines — and
-- zlibrary's `BookRow` makes the same call from the other direction: it drops the
-- rating entirely (*«nearly every book scores 5.0, so it does not help tell
-- results apart»*) and keeps only what separates one row from the next.  Price,
-- publisher and page count are on the book screen, where there is room for them.
function M.rowText(item)
    local author = item.author
    if type(author) ~= "string" or author == "" then
        return BOLD_OPEN .. item.title .. BOLD_CLOSE
    end
    return BOLD_OPEN .. item.title .. BOLD_CLOSE .. "\n" .. author
end

--------------------------------------------------------------- envelopes

local function hasMore(o)
    return o and o.hasMore == true
end

--- `/v3/search` → `{items, hasMore, nextOffset}`
function M.fromSearch(o)
    local ti = (o and o.tabItems) or {}
    local items = {}
    for _, raw in ipairs(ti.items or {}) do
        local it = M.normalize(raw, "search")
        if it then items[#items + 1] = it end
    end
    return { items = items, hasMore = hasMore(ti), nextOffset = ti.nextOffset }
end

--- `/v2/everything` → list pages and box pages come out of the same call.
function M.fromBrowse(o)
    if type(o) ~= "table" then return { items = {}, boxes = {} } end
    local items = {}
    local bl = o.bookList
    if bl and bl.books then
        for _, raw in ipairs(bl.books) do
            local it = M.normalize(raw, "browse")
            if it then items[#items + 1] = it end
        end
    end
    local boxes = {}
    for _, box in ipairs(o.boxes or {}) do
        local bbooks = (box.bookData or {}).books
        if bbooks then
            local list = {}
            for _, raw in ipairs(bbooks) do
                local it = M.normalize(raw, "browse")
                if it then list[#list + 1] = it end
            end
            boxes[#boxes + 1] = { title = box.title, items = list }
        end
    end
    return { items = items, boxes = boxes, hasMore = hasMore(o),
             nextOffset = o.nextOffset, title = o.title }
end

--- GetMyLibrary → ids only; the caller decorates from the details cache.
function M.fromLibrary(o)
    local items = {}
    for _, raw in ipairs((o and o.books) or {}) do
        local it = M.normalize(raw, "library")
        if it then items[#items + 1] = it end
    end
    return { items = items }
end

return M