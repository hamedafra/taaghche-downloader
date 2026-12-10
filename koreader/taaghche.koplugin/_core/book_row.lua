--[[--
What a book's row in a list says: the title on top, then the author and whatever
short details there are.

Ported from `zlibrary.koplugin/zlibrary/book_row.lua` so the two lists are built
by the same code and — more to the point — so `TaaghcheMenu:_fitBookRows` can
re-flow a row through the same three functions that produced it.  The bold
markers are KOReader's own (`\u{FFF1}\u{FFF2}` opens, `\u{FFF3}` closes), which is
why this module knows nothing about widgets.

Taaghche keeps `details` **empty** on purpose.  Every row already carries
publisher, price, page count and rating, and a row that shows them all pushes the
title onto two lines and leaves the author off the bottom — the call zlibrary
makes from the other direction, and the same one Hamed made: at most the title
and the author.  `details` stays in the struct because `_fitBookRows` needs the
slot to measure, and because a row that has something genuinely to say (an
edition, a duration) should be able to say it.

@module taaghche.book_row
]]

local BookRow = {}

BookRow.SEPARATOR = " · "

BookRow.BOLD_HEADER = "\u{FFF1}\u{FFF2}"
BookRow.BOLD_END = "\u{FFF3}"

local function usable(value)
    if value == nil then return nil end
    local text = tostring(value)
    if text == "" or text == "0" or text == "N/A" then return nil end
    return text
end

--- A byte count means nothing to a reader; only a size that already says "MB" does.
local function size(value)
    local text = usable(value)
    if text and text:match("%a") then return text end
    return nil
end

--- The second line's tail.  Empty for a Taaghche list row.
--@param book table { year, format, size, duration }
function BookRow.details(book, hide_format)
    book = book or {}
    local parts = {}
    local function add(part)
        if part then parts[#parts + 1] = part end
    end
    add(usable(book.year))
    if not hide_format then add(usable(book.format)) end
    add(size(book.size))
    add(usable(book.duration))
    return table.concat(parts, BookRow.SEPARATOR)
end

function BookRow.new(title, author, book, hide_format)
    return { title = title, author = author, details = BookRow.details(book, hide_format) }
end

function BookRow.format(title, second_line)
    if not second_line or second_line == "" then
        return BookRow.BOLD_HEADER .. title .. BookRow.BOLD_END
    end
    return BookRow.BOLD_HEADER .. title .. BookRow.BOLD_END .. "\n" .. second_line
end

function BookRow.secondLine(author, details)
    if not details or details == "" then return author end
    if not author or author == "" then return details end
    return author .. BookRow.SEPARATOR .. details
end

function BookRow.text(row)
    return BookRow.format(row.title, BookRow.secondLine(row.author, row.details))
end

return BookRow